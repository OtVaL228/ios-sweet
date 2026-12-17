#!/usr/bin/env python3
"""The per-process nmb_* dispatch for SweetMetal2: relish-metal (librelish_nmb.dylib, Mesa gallium freedreno) or our
metal2vulkan bridge (its nmb_* renamed m2v_nmb_*), chosen once per process by RELISH_METAL=1/0 or
/var/local/relish-metal-clients (a name a line, "*", "@apps", "-NAME"). docs/native-metal.md, step 4.

  mknmbdispatch.py RELISH_GPU bridge/NativeMetalObjects.h out.c out.syms

Runs Project Relish's tools/nmbdispatch.py (MIT) on our header, then fixes what differs between our bridge's interface
and relish-metal's:
 - nmb_render_encoder_new: relish-metal's NmbPassAttachment has resolve fields (and its NmbRenderPassDescriptor tile
   fields) after ours, so the descriptor is copied into its layout (zeros for what we do not have).
 - functions relish-metal lacks (ours only), or has with another signature (INCOMPATIBLE): in a relish-metal process
   they answer "none" instead of aborting or being called wrongly.
"""
import re, subprocess, sys

relish, hdr, out_c, out_syms = sys.argv[1:5]
subprocess.run([sys.executable, relish + '/tools/nmbdispatch.py', hdr, out_c, out_syms], check=True)
c = open(out_c).read()

# ios-sweet (2026-12-17, Metal for every app on relish-metal): "@apps" in /var/local/relish-metal-clients lists every
# process whose executable is inside an .app bundle (apps, their extensions), not the system's daemons
APPS_OLD = '        if (!strcmp(line, "*") || !strcmp(line, me)) on = 1;'
assert APPS_OLD in c, 'nmbdispatch.py listed() changed'
c = c.replace(APPS_OLD, '        if (!strcmp(line, "*") || !strcmp(line, me) || (!strcmp(line, "@apps") && sweet_is_app())) on = 1;')
c = c.replace('static int listed(void) {', """#include <mach-o/dyld.h>
static int sweet_is_app(void) {
    char exe[PATH_MAX]; uint32_t size = sizeof exe;
    return _NSGetExecutablePath(exe, &size) == 0 && strstr(exe, ".app/") != NULL;
}
static int listed(void) {""", 1)

# relish-metal's own nmb_ exports decide which functions are missing there
nm = subprocess.run(['nm', '-gU', relish + '/out/librelish_nmb.dylib'], capture_output=True, text=True, check=True).stdout
have = {l.split()[-1][1:] for l in nm.splitlines() if ' _nmb_' in l}
declared = re.findall(r'native\("(nmb_\w+)"\)', c)
# exported there with another signature than ours: answered "none" in a relish-metal process, never called there
# (nmb_texture_new_on_surface: relish-metal's takes the device first and has no YCbCr support yet)
INCOMPATIBLE = ['nmb_texture_new_on_surface']
missing = [n for n in declared if n not in have or n in INCOMPATIBLE]
FAIL = {'NmbTexture *': 'NULL', 'int32_t': '-1', 'bool': 'false', 'size_t': '0'}

helper = '''
/* ios-sweet: a function relish-metal does not have (ours only): NULL, also in a relish-metal process */
static void *native_opt(const char *name) {
    pthread_once(&decided, decide);
    return relish ? dlsym(relish, name) : NULL;
}

/* ios-sweet: relish-metal's render pass layout (metal/src/nmb.rs NmbPassAttachment / NmbRenderPassDescriptor) */
struct RelishPassAttachment {
    NmbTexture *texture; uint64_t level, slice, depth_plane, load, store; double clear[4];
    NmbTexture *resolve_texture; uint64_t resolve_level, resolve_slice, resolve_depth_plane, resolve_filter;
};
struct RelishRenderPassDescriptor {
    struct RelishPassAttachment colors[8], depth, stencil;
    uint64_t width, height, array_length, samples;
    NmbBuffer *visibility;
    uint64_t tile_width, tile_height, imageblock_sample_length, threadgroup_memory_length;
};
static void relish_attachment(struct RelishPassAttachment *to, const struct NmbPassAttachment *from) {
    memset(to, 0, sizeof *to);
    to->texture = from->texture; to->level = from->level; to->slice = from->slice; to->depth_plane = from->depth_plane;
    to->load = from->load; to->store = from->store; memcpy(to->clear, from->clear, sizeof to->clear);
    to->resolve_texture = from->resolve_texture; to->resolve_level = from->resolve_level;
    to->resolve_slice = from->resolve_slice; to->resolve_depth_plane = from->resolve_depth_plane;
    to->resolve_filter = from->resolve_filter;
}
'''
anchor = 'const char * m2v_nmb_last_error(void);'
assert anchor in c
c = c.replace(anchor, helper + '\n' + anchor, 1)

for n in missing:
    m = re.search(r'\n([^\n]*?)\b' + n + r'\(([^)]*)\) \{\n(.*?)\n\}\n', c, re.S)
    assert m, n
    ret = m.group(1).strip()
    body = m.group(3).replace('native("%s")' % n, 'NULL /* %s: not called in relish-metal */' % n if n in INCOMPATIBLE else 'native_opt("%s")' % n)
    fail = FAIL.get(ret)
    assert fail, (n, ret)
    body = body.replace('\n    return m2v_', '\n    if (relish) return %s;\n    return m2v_' % fail, 1)
    c = c[:m.start(3)] + body + c[m.end(3):]

old = '    if (f) { return f(a0, a1); }\n    return m2v_nmb_render_encoder_new(a0, a1);'
assert old in c
c = c.replace(old, '''    if (f) {
        struct RelishRenderPassDescriptor d;
        memset(&d, 0, sizeof d);
        for (int i = 0; i < 8; i++) relish_attachment(&d.colors[i], &a1->colors[i]);
        relish_attachment(&d.depth, &a1->depth);
        relish_attachment(&d.stencil, &a1->stencil);
        d.width = a1->width; d.height = a1->height; d.array_length = a1->array_length; d.samples = a1->samples;
        d.visibility = a1->visibility;
        return ((NmbEncoder * (*)(NmbCommandBuffer *, const struct RelishRenderPassDescriptor *))f)(a0, &d);
    }
    return m2v_nmb_render_encoder_new(a0, a1);''', 1)
# Structs relish-metal's Rust (metal/src/nmb.rs, repr(C)) extends at the end beyond ours, same prefix: a relish-metal
# call gets a zero-padded copy (and a struct it writes, e.g. nmb_texture_describe's, is copied back in our size), so
# it neither reads past ours nor writes past it. NmbTextureDescriptor 10 -> 15 fields, the pipeline descriptors
# +tessellation/linked functions (render) and +4 (compute).
EXTENDED = ['NmbTextureDescriptor', 'NmbRenderPipelineDescriptor', 'NmbComputePipelineDescriptor']
for m in list(re.finditer(r'\n([^\n(]*?)\b(nmb_\w+)\(([^)]*)\) \{\n', c)):
    pass
def fix(match):
    head, ret, name, params, body = match.group(0), match.group(1).strip(), match.group(2), match.group(3), match.group(4)
    ps = [x.strip() for x in params.split(',')] if params.strip() else []
    ext = []
    for p in ps:
        mm = re.match(r'(const )?struct (\w+) \*(a\d+)$', p)
        if mm and mm.group(2) in EXTENDED:
            ext.append((bool(mm.group(1)), mm.group(2), mm.group(3)))
    if not ext:
        return head
    call = re.search(r'    if \(f\) \{ (return )?f\(([^)]*)\);( return;)? \}\n', body)
    assert call, name
    args = call.group(2)
    pre, post = [], []
    for const, st, a in ext:
        pre.append('struct { struct %s v; uint64_t pad[64]; } p_%s; memset(&p_%s, 0, sizeof p_%s); if (%s) p_%s.v = *%s;' % (st, a, a, a, a, a, a))
        args = re.sub(r'\b%s\b' % a, '(%s ? (void *)&p_%s.v : NULL)' % (a, a), args)
        if not const:
            post.append('if (%s) *%s = p_%s.v;' % (a, a, a))
    void = ret == 'void'
    if void:
        new = '    if (f) { %s ((void (*)())f)(%s); %s return; }\n' % (' '.join(pre), args, ' '.join(post))
        new = '    if (f) { %s f(%s); %s return; }\n' % (' '.join(pre), args, ' '.join(post))
    else:
        new = '    if (f) { %s %s r = f(%s); %s return r; }\n' % (' '.join(pre), ret, args, ' '.join(post))
    return head.replace(call.group(0), new, 1)
c = re.sub(r'\n([^\n(]*?)\b(nmb_\w+)\(([^)]*)\) \{\n(.*?)\n\}\n', lambda m: fix(m) if not m.group(2).startswith('m2v_') else m.group(0), c, flags=re.S)
# Device facts (supportsFamily:, limits, format queries) come from the bridge in every process: relish-metal answers
# none yet (Minecraft crashed in Apple's own -[_MTLDevice supportsFamily:]), and they describe the GPU, not the
# driver. In a relish-metal process nmb_device_open also opens a bridge device (Turnip) used only for them.
OPEN_OLD = '    if (f) { return f(a0, a1); }\n    return m2v_nmb_device_open(a0, a1);'
OPEN_NEW = (
    '    if (f) {\n'
    '        NmbDevice *d = f(a0, a1);\n'
    '        if (d && !answers_device) {\n'
    '            answers_device = m2v_nmb_device_open(a0, a1);\n'
    '            say(answers_device ? "device facts from the bridge\'s device" : "no bridge device for the device facts");\n'
    '        }\n'
    '        return d;\n'
    '    }\n'
    '    return m2v_nmb_device_open(a0, a1);')
assert OPEN_OLD in c
c = c.replace(OPEN_OLD, OPEN_NEW, 1)
c = c.replace('static void *native_opt(const char *name) {',
              'static NmbDevice *answers_device;   /* relish-metal process: the bridge device for device facts */\n'
              'NmbDevice * m2v_nmb_device_open(const char *a0, const char *a1);\n'
              'static void *native_opt(const char *name) {', 1)
for fn, rest, fail in (('nmb_device_answer', 'a1, a2, a3', 'false'), ('nmb_device_family_waivers', 'a1, a2', '0')):
    m = re.search(r'\n[^\n]*\b' + fn + r'\(([^)]*)\) \{\n(.*?)\n\}\n', c, re.S)
    assert m, fn
    body = ('    pthread_once(&decided, decide);\n'
            '    if (relish) { if (!answers_device) return %s; return m2v_%s(answers_device, %s); }\n'
            '    return m2v_%s(a0, %s);') % (fail, fn, rest, fn, rest)
    c = c[:m.start(2)] + body + c[m.end(2):]
m = re.search(r'\n[^\n]*\bnmb_device_answer_selector\(([^)]*)\) \{\n(.*?)\n\}\n', c, re.S)
assert m
c = c[:m.start(2)] + '    return m2v_nmb_device_answer_selector(a0, a1);' + c[m.end(2):]
# Visibility results (occlusion queries) under relish-metal, which has none yet ("visibility result buffers are not
# supported yet" refused every Minecraft frame): its pass gets no visibility buffer, and each
# setVisibilityResultMode that turns a query on writes "visible" at that offset (Boolean 1, Counting 1<<20) from the
# CPU. The app then draws whatever it asked about: nothing disappears, only the occlusion culling is lost.
VIS_HELPER = (
    '/* ios-sweet: the visibility buffer of each relish-metal render encoder (see mknmbdispatch.py) */\n'
    'static struct { NmbEncoder *enc; NmbBuffer *buf; } vis_map[64];\n'
    'static pthread_mutex_t vis_lock = PTHREAD_MUTEX_INITIALIZER;\n'
    'static void vis_set(NmbEncoder *enc, NmbBuffer *buf) {\n'
    '    pthread_mutex_lock(&vis_lock);\n'
    '    int free_slot = -1;\n'
    '    for (int i = 0; i < 64; i++) {\n'
    '        if (vis_map[i].enc == enc) { vis_map[i].buf = buf; if (!buf) vis_map[i].enc = NULL; pthread_mutex_unlock(&vis_lock); return; }\n'
    '        if (!vis_map[i].enc && free_slot < 0) free_slot = i;\n'
    '    }\n'
    '    if (buf && free_slot >= 0) { vis_map[free_slot].enc = enc; vis_map[free_slot].buf = buf; }\n'
    '    pthread_mutex_unlock(&vis_lock);\n'
    '}\n'
    'static NmbBuffer *vis_get(NmbEncoder *enc) {\n'
    '    NmbBuffer *b = NULL;\n'
    '    pthread_mutex_lock(&vis_lock);\n'
    '    for (int i = 0; i < 64; i++) if (vis_map[i].enc == enc) { b = vis_map[i].buf; break; }\n'
    '    pthread_mutex_unlock(&vis_lock);\n'
    '    return b;\n'
    '}\n')
c = c.replace('static NmbDevice *answers_device;', VIS_HELPER + 'static NmbDevice *answers_device;', 1)
ENC_OLD = '        d.visibility = a1->visibility;\n        return ((NmbEncoder * (*)(NmbCommandBuffer *, const struct RelishRenderPassDescriptor *))f)(a0, &d);'
assert ENC_OLD in c
c = c.replace(ENC_OLD, '        d.visibility = NULL;   /* visibility results: see vis_set */\n'
              '        NmbEncoder *e = ((NmbEncoder * (*)(NmbCommandBuffer *, const struct RelishRenderPassDescriptor *))f)(a0, &d);\n'
              '        if (e && a1->visibility) vis_set(e, a1->visibility);\n'
              '        return e;', 1)
VM_OLD = '    if (f) { return f(a0, a1, a2); }\n    return m2v_nmb_render_set_visibility_mode(a0, a1, a2);'
assert VM_OLD in c
c = c.replace(VM_OLD,
              '    pthread_once(&decided, decide);\n'
              '    if (relish) {\n'
              '        NmbBuffer *b = vis_get(a0);\n'
              '        if (!b) return a1 == 0;   /* no visibility buffer: only "disabled" is right */\n'
              '        if (a1 != 0) {\n'
              '            static void *(*contents)(const NmbBuffer *);\n'
              '            if (!contents) contents = (void *(*)(const NmbBuffer *))native("nmb_buffer_contents");\n'
              '            uint8_t *p = contents ? (uint8_t *)contents(b) : NULL;\n'
              '            if (p) { uint64_t v = a1 == 1 ? 1 : (1ull << 20); memcpy(p + a2, &v, sizeof v); }\n'
              '        }\n'
              '        return true;\n'
              '    }\n'
              '    (void)f;\n'
              '    return m2v_nmb_render_set_visibility_mode(a0, a1, a2);', 1)
for fn, ret in (('nmb_encoder_end', 'return f(a0);'), ('nmb_encoder_discard', 'f(a0); return;')):
    old = '    if (f) { %s }' % ret
    m = re.search(r'\n[^\n]*\b' + fn + r'\(([^)]*)\) \{\n(.*?)\n\}\n', c, re.S)
    assert m and old in m.group(2), fn
    body = m.group(2).replace(old, '    if (f) { vis_set(a0, NULL); %s }' % ret, 1)
    c = c[:m.start(2)] + body + c[m.end(2):]
# relish-metal processes rendered every pass in sysmem (no GMEM tiles) for exact writes into IOSurfaces whose height is
# not a multiple of 4 (Mesa patch 0016, userland/metal2/relish-mesa-0016-*.patch). Since Mesa patch 0017 only passes into
# imported buffers do (relish-mesa-0017-*.patch); /var/local/relish-metal-sysmem brings back sysmem for every pass.
DL_OLD = '    relish = dlopen(path, RTLD_NOW | RTLD_LOCAL);'
assert DL_OLD in c
c = c.replace(DL_OLD, '    if (access("/var/local/relish-metal-sysmem", F_OK) == 0) setenv("FD_MESA_DEBUG", "sysmem", 0);\n' + DL_OLD, 1)
# 2026-12-17 (the astronomy wallpaper twice as slow on the GPU as on the bridge): /var/local/relish-fd-debug-<proc> holds
# FD_MESA_DEBUG for that process (freedreno's debug flags, e.g. "sysmem", "gmem", "noubwc", "nolrz")
FD_PER_PROC = r"""    {
        char fdp[256], fdv[128] = {0};
        snprintf(fdp, sizeof fdp, "/var/local/relish-fd-debug-%s", getprogname());
        FILE *fdf = fopen(fdp, "r");
        if (fdf) {
            if (fgets(fdv, sizeof fdv, fdf)) { fdv[strcspn(fdv, "\r\n")] = 0; if (fdv[0]) setenv("FD_MESA_DEBUG", fdv, 1); }
            fclose(fdf);
        }
    }
"""
c = c.replace(DL_OLD, FD_PER_PROC + DL_OLD, 1)
# 2026-12-17 (backboardd on relish-metal waited on shader compiles every start, ir3_get_shader in its render thread):
# Mesa's disk cache of compiled shaders (relish-gpu built with -Dshader-cache=enabled) in the process's own place: SweetMetal2's
# /var/local/m2v-cache/<proc> when writable (it makes it), else the app's caches directory.
CACHE = r"""    {
        char dir[PATH_MAX];
        snprintf(dir, sizeof dir, "/var/local/m2v-cache/%s", getprogname());
        if (access(dir, W_OK) != 0) {
            char base[PATH_MAX - 16];
            if (confstr(_CS_DARWIN_USER_CACHE_DIR, base, sizeof base)) snprintf(dir, sizeof dir, "%sm2v", base);
        }
        strlcat(dir, "/mesa", sizeof dir);
        mkdir(dir, 0700);
        setenv("MESA_SHADER_CACHE_DIR", dir, 0);
    }
"""
c = c.replace(DL_OLD, CACHE + DL_OLD, 1)
# ios-sweet (2026-12-16, backboardd on relish-metal): a crash guard, for backboardd only. It counts each start on relish-metal
# (the rest of this note); the
# start in /var/local/relish-guard/<name>; one that has run 60 s on it sets the count back to 0. After three starts that
# did not last (a crash loop of the window server would leave the phone without a screen), it starts on the bridge
# until the file is removed.
GUARD_OLD = 'static void decide(void) {\n    if (!listed()) return;'
assert GUARD_OLD in c
c = c.replace(GUARD_OLD, r"""static void guard_path(char *out, size_t n) { snprintf(out, n, "/var/local/relish-guard/%s", getprogname()); }
static void guard_write(int count) {
    char path[300]; guard_path(path, sizeof path);
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0666);
    if (fd >= 0) { char b[16]; int k = snprintf(b, sizeof b, "%d\n", count); (void)!write(fd, b, (size_t)k); fchmod(fd, 0666); close(fd); }
}
static void *guard_healthy(void *arg) {
    (void)arg;
    sleep(60);
    guard_write(0);
    say("relish-metal ran 60 s: crash guard reset");
    return NULL;
}
/* 1: start on relish-metal (counted), 0: three short runs in a row, the bridge */
static int guard_allows(void) {
    /* only the window server, chosen by the list: tests (RELISH_METAL=1) and apps end within 60 s as a rule */
    if (strcmp(getprogname(), "backboardd") || (getenv("RELISH_METAL") && *getenv("RELISH_METAL"))) return 1;
    mkdir("/var/local/relish-guard", 0777);
    chmod("/var/local/relish-guard", 0777);
    char path[300]; guard_path(path, sizeof path);
    int count = 0;
    FILE *f = fopen(path, "r");
    if (f) { if (fscanf(f, "%d", &count) != 1) count = 0; fclose(f); }
    if (count >= 3) {
        char msg[400];
        snprintf(msg, sizeof msg, "relish-metal did not last %d starts in a row: metal2vulkan bridge (rm %s to try again)", count, path);
        say(msg);
        return 0;
    }
    guard_write(count + 1);
    pthread_t t;
    if (pthread_create(&t, NULL, guard_healthy, NULL) == 0) pthread_detach(t);
    return 1;
}
static void decide(void) {
    if (!listed()) return;
    if (!guard_allows()) return;""", 1)
if '#include <sys/stat.h>' not in c:
    c = c.replace('#include "bridge/NativeMetalObjects.h"', '#include <sys/stat.h>\n#include "bridge/NativeMetalObjects.h"', 1)
c = c.replace('/* Generated by relish-gpu tools/nmbdispatch.py', '/* Generated by userland/metal2/mknmbdispatch.py (relish-gpu tools/nmbdispatch.py + our fixes)', 1)
open(out_c, 'w').write(c)
print('mknmbdispatch: %d functions, answered none under relish-metal: %s' % (len(declared), ', '.join(missing) or 'none'))
