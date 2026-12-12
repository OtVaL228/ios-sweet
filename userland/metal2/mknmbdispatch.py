#!/usr/bin/env python3
"""The per-process nmb_* dispatch for SweetMetal2: relish-metal (librelish_nmb.dylib, Mesa gallium freedreno) or our
metal2vulkan bridge (its nmb_* renamed m2v_nmb_*), chosen once per process by RELISH_METAL=1/0 or
/var/local/relish-metal-clients (a name a line, "*", "-NAME"). docs/native-metal.md, step 4.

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

# relish-metal's own nmb_ exports decide which functions are missing there
nm = subprocess.run(['nm', '-gU', relish + '/out/librelish_nmb.dylib'], capture_output=True, text=True, check=True).stdout
have = {l.split()[-1][1:] for l in nm.splitlines() if ' _nmb_' in l}
declared = re.findall(r'native\("(nmb_\w+)"\)', c)
# exported there with another signature than ours: answered "none" in a relish-metal process, never called there
# (nmb_texture_new_on_surface: relish-metal's takes the device first and has no YCbCr support yet)
INCOMPATIBLE = ['nmb_texture_new_on_surface']
missing = [n for n in declared if n not in have or n in INCOMPATIBLE]
FAIL = {'NmbTexture *': 'NULL', 'int32_t': '-1', 'bool': 'false'}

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
c = c.replace('/* Generated by relish-gpu tools/nmbdispatch.py', '/* Generated by userland/metal2/mknmbdispatch.py (relish-gpu tools/nmbdispatch.py + our fixes)', 1)
open(out_c, 'w').write(c)
print('mknmbdispatch: %d functions, answered none under relish-metal: %s' % (len(declared), ', '.join(missing) or 'none'))
