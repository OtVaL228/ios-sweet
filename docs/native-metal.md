# Native Metal on the Adreno 640 (plan, 2026-12-12)

Today every Metal call goes UniXNU's ObjC frontend (userland/metal2/NativeBridgeMetalFrontend.mm) -> the nmb_* bridge
(metal2vulkan, Rust) -> Vulkan -> Turnip -> our kernel's NativeAdreno user client (xnu 0144). Project Relish measured
3-6x less CPU per Metal call without Vulkan in between, and games here are CPU-bound (their Minecraft: GPU 13 % busy).

## Choice: Project Relish's relish-gpu (MIT), not hakios-metal

- relish-gpu (github.com/project-relish/relish-gpu): Metal on Mesa's gallium freedreno a6xx, written for this very GPU
  (Adreno 640, SM8150), shaders through metal2vulkan's AIR -> SPIR-V -> spirv_to_nir -> ir3. Its `relish-metal` (Rust)
  implements the same nmb_* interface our frontend already calls (111 of 234 functions, the rest stubs), so it can
  replace the bridge under an unchanged frontend, per process. Its darwin drm backend speaks NativeAdreno ABI 1 (our
  0144) and 2. Its Mesa base is 85fda3b, the same commit our Turnip is built from (../metal-work/turnip/mesa).
  State 2026-12-11 (macOS 27 on hotdogg): M1-M4 pass, M5 render self-tests 27/27, UniXNU frontend on it 6/6.
- hakios-metal (oosexgang/hakios-xnu-kernel, MIT; running at ios-redfin on iOS 16): writes PM4 itself, but has chip
  tables for A635/A620 only and its own transport; more to adapt for the A640.

## Steps (the current stack keeps running throughout; each step has its own test)

1. M1 on iOS: relish-gpu's freedreno drm darwin backend + `m1test`, built with our iOS Mesa build
   (MESA_BUILD=../metal-work/turnip/build-ios, ABI_DIR=userland/turnip). Phone: CP_MEM_WRITE of 16 words, PASS.
2. M2/M3 on iOS: gallium freedreno (FD640) on that backend for iOS arm64; `relish-m2test` (NIR compute) and m3run
   (metal2vulkan kernels).
3. relish-metal + librelish_nmb.dylib for iOS arm64 (their build is arm64e for macOS's WindowServer; iOS apps and our
   bundle are arm64, so no PAC trampolines). `relish-mtlnative`: our frontend linked to it, 6/6.
4. Per-process switch in SweetMetal2: a list file like mtl2-clients (e.g. /var/local/relish-metal-clients) chooses
   librelish_nmb or the metal2vulkan bridge; backboardd stays on the bridge until the end.
5. A game on it: Minecraft runs on relish-metal since 2026-12-13 (log below); next measure against the bridge (frame
   rate, CPU per command buffer) and fill the stubbed nmb_* other games need.

## Log

- 2026-12-12: relish-gpu cloned to ../metal-work/relish-gpu (b995450). Its build-m1.sh is stale (darwin_device.c needs
  patch 0013's fd_device_funcs.bo_from_user_memory), so straight to M2, which makes a private Mesa copy with all its
  patches. iOS build:
  `MESA_SRC=../metal-work/turnip/mesa MESON=../metal-work/turnip/venv/bin/meson CROSS=../metal-work/turnip/ios16.cross
  ABI_DIR=$PWD/userland/turnip TOOLS=/opt/homebrew/opt/bison/bin TARGETS=relish-m2test sh build-m2.sh` (in relish-gpu).
  Phone: `relish-m2test`: "screen FD640 / freedreno", NIR compute 4096/4096 in 10.4 ms, PASS. So gallium freedreno and
  the darwin backend work on iOS 16 with our kernel's NativeAdreno ABI 1, beside the running Turnip stack.

- M3 (same day): build-m3.sh with the same variables; its m3prep needs `cargo build --release` once without
  --offline (a crate missing from the cache). Phone: `relish-m3run /var/local/m3 fill|saxpy|reverse64`: all PASS
  (Metal kernels through our metal2vulkan -> SPIR-V -> NIR -> ir3 -> gallium).
- M4/M5 for iOS arm64: userland/metal2/relish-build-ios-m4.sh (copy it into relish-gpu as build-ios-m4.sh): Rust's
  prebuilt aarch64-apple-ios std instead of arm64e -Z build-std, no pac-rewrite; relish_pac.c's trampolines need
  userland/metal2/relish-pac-arm64.patch (xpaci only on arm64e). librelish_nmb.dylib exports 234 nmb_* (111 real).
  Phone: `relish-metalbench /var/local/m3/kernels.air`: 30/30 self-tests PASS (compute, blits, textures, render
  passes incl. blending/depth/MRT/indirect/4x MSAA, IOSurface read/draw/blit, the nmb_* draw/blit/completion); 2000
  dispatches in 20 command buffers: 1.36 us CPU per dispatch encode, 7.3 us per commit, 101k dispatches/s.

- Step 4: SweetMetal2 with both drivers. `RELISH_GPU=../metal-work/relish-gpu sh userland/metal2/build.sh`:
  userland/metal2/mknmbdispatch.py (Relish's tools/nmbdispatch.py + our fixes) writes one nmb_* per function of our
  bridge header, calling relish-metal (librelish_nmb.dylib in the bundle) or the bridge (its nmb_* renamed m2v_nmb_*),
  once per process: RELISH_METAL=1/0, else /var/local/relish-metal-clients (name a line, "*", "-NAME"); log
  /var/local/relish-metal.log. Our header vs relish-metal's Rust: NmbTextureDescriptor, the pipeline descriptors and
  the render pass (attachments) are longer there with the same prefix, so relish-metal gets zero-padded copies
  (copied back for nmb_texture_describe); nmb_texture_new_on_surface has another signature there (device first, no
  YCbCr): answered NULL under relish-metal. relish-metal's nmb_function_attribute_count/_at were stubs: implemented
  (now in userland/metal2/relish-sweet.patch). The frontend now also declares MTLFunction,
  MTLLibrary, the pipeline/sampler/depth-stencil states, MTLHeap, events, fence, queue, command buffer
  ("vertexFunction is not a MTLFunction." from Apple's descriptor setters).
  Phone: Relish's relish_mtltest.m built for iOS as /var/local/bin/mtltest (system Metal.framework, our plugin):
  RELISH_METAL=0 (bridge) and =1 (relish-metal, "device FD640") both PASS draw/blit/completed/surface; 200 command
  buffers of one draw: 357 us each on the bridge, 131 us on relish-metal.

- Step 5 (Minecraft on relish-metal, /var/local/relish-metal-clients = minecraftpe): first a crash in Apple's
  -[_MTLDevice supportsFamily:] (relish-metal answers no device queries). The dispatch now opens a bridge device beside
  relish-metal's and takes every device fact (nmb_device_answer_selector/_answer/_family_waivers) from it. Then
  Minecraft runs, and relish-metal says what it lacks (mtl2.log, one minute): 3320 command buffers refused
  "renderCommandEncoder: visibility result buffers are not supported yet" (occlusion queries, every frame); 140
  "no linear 2436x1125 texture of format 80 at 0, rows 9984 bytes apart" (its CAMetalLayer drawables' IOSurfaces);
  5 "texture type 5 is not supported yet" (cube); 3 "missing or foreign blit texture". These are the work list.

- Same day, later: (1) the drawables' textures: freedreno pads a linear layout's height to 4 rows (GMEM 16x4 stores),
  so 2436x1125 needed 1128 rows > the IOSurface; Mesa patch 0016 (userland/metal2/relish-mesa-0016-*.patch, also in
  relish-gpu/patches/mesa) takes it when the real rows fit and the padding is <= 3 rows, and relish-metal processes
  render in sysmem (the dispatch sets FD_MESA_DEBUG=sysmem). (2) Visibility results: the dispatch strips the pass's
  buffer and writes "visible" at each enabled query offset (no occlusion culling, nothing hidden). Next refusal (every
  frame): "setDepthBias: depth bias is not supported yet" (nmb_render_set_depth_bias, a stub); then cube textures
  (type 5). Also: while Minecraft runs, SweetSurface refuses its 11 MB drawables with kIOReturnNoMemory (0xe00002bd)
  after a while: look for a surface leak. relish-metal at this point: Minecraft runs, every drawable dropped.

- 2026-12-13: relish-metal changes, all in userland/metal2/relish-sweet.patch (`git apply` in relish-gpu; the arm64
  trampolines stay in relish-pac-arm64.patch, Mesa in relish-mesa-0016-*.patch): vertex attributes; depth bias
  (rg_set_depth_bias: gallium polygon offset, biased rasterizer states cached by settings and bias, reset per pass;
  RenderCmd::DepthBias); copyFromBuffer:toTexture: / copyFromTexture:toBuffer: (BlitCmd::BufferToTexture /
  TextureToBuffer, replayed through Texture::replace_region / get_bytes with the buffer's CPU bytes). relish-metalbench
  still 30/30, relish-mtltest PASS on relish-metal.
  Minecraft on relish-metal: drawables shown 2996, dropped 3 in a minute (was every one dropped). Left: "texture type
  5 is not supported yet" (cube textures), whose blits then fail ("missing or foreign blit texture").

- 2026-12-13, later: Minecraft on relish-metal (/var/local/relish-metal-clients = minecraftpe, render scale 2).
  (1) Pipeline reflection: relish-metal's Library::reflection_text + nmb_library_reflection_text, the bridge's text
  format, so the frontend's MTLRenderPipelineReflection works on both (bgfx remade its pipelines forever without it).
  (2) "the vertex descriptor has attributes the shader would fetch itself": the refusal now lists them: UShort2 read as
  float (R16G16_USCALED) and Char4Normalized. The Vulkan 1.2 floor profile relish-metal describes its device with gives
  R16G16_UINT no VERTEX_BUFFER and has no scaled formats: add_a6xx_formats adds VERTEX_BUFFER to every vertex format
  relish_gallium.c maps, which now maps the scaled ones too. Char4Normalized was pulled on every device: metal2vulkan's
  "a signed integer feeds a uint variable" rule caught signed normalized formats as well; bridge patch 0106 narrows it
  to unnormalized ones (the bridge picks it up at its next build). (3) Cube textures (MTLTextureTypeCube, gallium
  PIPE_TEXTURE_CUBE, faces as layers). All in relish-sweet.patch. Phone: no refusal left; in a world 1665-1948
  command buffers a window, 17-19 ms mean commit to complete (sysmem, FD_MESA_DEBUG), GPU 60 % busy, no hang;
  user: picture right, smoother than on the bridge.

- 2026-12-15: GMEM for relish-metal. Mesa patch 0017 (userland/metal2/relish-mesa-0017-*.patch, relish-gpu
  patches/mesa): a pass whose color or depth target is an imported buffer (is_shared: the IOSurfaces of CAMetalLayer
  drawables, clamped to their own rows by 0016) renders in sysmem; every other pass keeps freedreno's GMEM/autotune
  choice. The dispatch no longer sets FD_MESA_DEBUG=sysmem for relish processes, unless /var/local/relish-metal-sysmem
  exists. Phone, Minecraft in a world: picture right, no hang or refusal, GPU 45-64 % busy at level 5;
  telemetry's mean commit to complete since launch 21 ms (17-19 ms with sysmem; it includes queueing);
  user: smoother.

- 2026-12-15, system-wide relish-metal, step 1 (IOSurfaces). Plain surface textures already go through
  nmb_texture_new_on_buffer, which relish-metal makes (mtltest surface 3072/3072 on both drivers, 132 us a command buffer
  against 707 on the bridge). Video is the gap: QuartzCore samples a decoded '420v'/'420f' frame as one
  MTLPixelFormatYCBCR8_420_2P (500) texture, which relish-metal does not make. The frontend now answers it itself when
  the driver refuses (convertedYCbCrTexture): an RGB texture of its own (BGRA8, private) plus R8 luma and RG8 chroma
  textures over the surface; every command buffer that binds the RGB texture first sends, on its queue, one pass
  (ycbcr.metal, precompiled into ycbcr_metallib.h) that fills it from the planes, so in-place changes of the frame show
  in the next command buffer. Range from the OSType, matrix from IOSurfaceYCbCrMatrix (601 when unnamed). That pass,
  like many shaders, uses a constexpr sampler, which relish-metal refused ("sampler: Immutable ... not handled yet"):
  plan_bindings now makes a gallium sampler state from the layout binding's immutable sampler (Source::CombinedFixed;
  relish-sweet.patch). Test: userland/metal2/test/ycctest (a '420v' surface, red then blue written in place): same pixels
  on both drivers (233,0,2 and 3,0,245; BT.601 because our IOSurface keeps no matrix value), PASS. relish-metalbench and
  mtltest still PASS, Minecraft unchanged. Next: apps one by one on relish-metal (Telegram, WebKit), then backboardd with
  a fallback to the bridge.

- 2026-12-15/16, system-wide relish-metal, step 2 (apps). Safari's WebKit (WebContent, WebKit.GPU) on relish-metal:
  - refused pipelines for IndependentBlending and blending into R32_SFLOAT: relish-metal's profile (the Vulkan 1.2
    floor) now has independentBlend, depthClamp and COLOR_ATTACHMENT_BLEND on every non-integer color format, as
    Turnip reports the a6xx (gallium already blends each attachment its own way);
  - WebContent aborted ("Metal failed to build render pipeline") on framebuffer fetch (path_blit, fixed_frag_*_cph):
    the profile now names rasterizationOrderColorAttachmentAccess (+ VK_EXT_rasterization_order_attachment_access),
    metal2vulkan then reads a color as an input attachment, relish_gallium.c lower_subpass_load turns that read into
    a read of the fragment output of the plan's color (RG_BIND_ATTACHMENT carries it), marked fb_fetch_output,
    which ir3 lowers to a framebuffer read; Mesa patch 0018 renders a batch with framebuffer reads in sysmem (in GMEM
    the second of two draws read the clear color). userland/metal2/test/fbtest (two draws reading [[color(0)]]):
    PASS on both drivers;
  - pixel formats: A8Unorm (held as R8, read through metal2vulkan's (0, 0, 0, r) view: relish-metal now applies that
    one component mapping; applying every mapping broke BGRA surfaces) and ~30 more of Metal's ordinary formats;
    nmb_buffer/texture_set_purgeable_state answered (never volatile);
  - frontend, for any driver: a texture over a buffer whose rows the driver refuses (freedreno wants 64-byte rows;
    WebKit's masks and '420f' planes: 208, 560, 5872 bytes) and a 2D linear texture (relish-metal has none) become a
    private texture filled by a blit before each command buffer that binds it.
  Sites open on relish-metal, but shapes come out cut (the "Shop gifts" button a wedge, icons in part). Its paths:
  path_cubic accumulates coverage into an R32Float attachment 2 (instanced strips, blend one + one), path_blit reads
  it by framebuffer fetch. userland/metal2/test/fbtest2 reproduces it: the accumulation alone is right (1.0), the
  fetch of attachment 2 reads 0 on relish-metal (RGBA8 too, and with the function writing attachment 2 too); the
  plan's color index (2) reaches the lowering.
- 2026-12-16: fixed. (1) A fetching draw did not see what an earlier draw that did not fetch had written: relish
  now issues gallium's texture_barrier(PIPE_TEXTURE_BARRIER_FRAMEBUFFER) before each draw of a fragment shader that
  reads the framebuffer (rg_shader.fbfetch). (2) Mesa patch 0019: fd6's sysmem fb-read patching returned at the
  first hole in the color attachments (attachments 0 and 2), leaving the later descriptors zero; it now skips the
  hole (and the GMEM one too). fbtest2: PASS in all three forms; fbtest, ycctest, mtltest, relish-metalbench PASS.
  WebKit back on relish-metal: Google's logo, icons and image grid right, apple.com's buttons and icons right
  (user: "уже лучше"); apple.com's large iPhone picture first showed only its lower edges and loaded after a scroll
  (the page's own lazy loading). Safari stays on relish-metal (relish-metal-clients: minecraftpe,
  com.apple.WebKit.GPU, com.apple.WebKit.WebContent).

- 2026-12-16, Apple Maps on relish-metal (relish-metal-clients adds Maps): GlowAlpha's framebuffer fetch of a 4x
  MSAA color needs per-sample shading: the profile names SampleRateShading (freedreno a6xx caps sample_shading).
  Then old frames and other tiles showed through in a repeated pattern: Maps' passes load depth, stencil and its
  multisampled color DontCare; its MSAA pass runs in GMEM (only the resolve target is an IOSurface), so each tile
  started with what the tile before left, and the sysmem ones with the last frame's depth. relish-metal now clears a
  depth or stencil attachment, and a multisampled color one, loaded DontCare (free in GMEM). User: the map draws
  (roads, blocks, areas), no refusal logged for the running process.
- Same day, later: the map was light and had no labels while the bridge showed Maps' dark style with labels and
  POIs. The frontend now logs failed command buffers (Maps presents its drawables itself, so a failed command buffer
  left no trace): every one failed on relish-metal, in turn "ColorWriteTable (not handled yet)" (metal2vulkan's sRGB
  color table that a fragment function writing an sRGB attachment reads: relish-metal binds
  metal2vulkan::bind::color_write_table()'s bytes inline, uniform or storage as the write says), SamplerAnisotropy
  (profile: the feature, maxSamplerAnisotropy 16) and R32_SFLOAT SampledImageFilterLinear (profile: linear filtering
  for every non-integer sampled format, as Turnip on the a640). Also: a pixel-coordinate sampler was made unnormalized
  in gallium although metal2vulkan lowers pixel coordinates in the shader (vttest: texel 1 read as 0); relish's stubs
  now log their calls in /var/local/relish-metal.log. Tests added (userland/metal2/test): fctest (vector function
  constants, by index and name, also into an sRGB target), vttest (texture reads in the vertex stage), mbtest (16
  constant buffers: refused on relish-metal, its profile allows 12; cube in the vertex stage), fbtest FB_SRGB/FB_ID.
  User: dark style, colors, labels and POIs as on the bridge. Left: the water's edge glow comes out dark; fbtest
  FB_ID=1 FB_SRGB=1 shows a framebuffer fetch of an sRGB target reading 0 on relish-metal (137 0 188 on the bridge),
  with or without the fetch view made linear.
- Fixed: metal2vulkan decodes a fetched sRGB color through a Private array with a constant initializer (Metal's
  twelve-bit decode table); relish's compile_nir initialized only function_temp variables, so the table read zeros
  and the color came out black. nir_lower_variable_initializers now also runs for shader_temp after the entry point
  is the only function. fbtest FB_SRGB (with and without FB_ID): the bridge's bytes exactly (137 0 188, 136 255 188);
  every other test PASS. Apple Maps on relish-metal now looks as on the bridge (user: water edges right, screenshot:
  dark style, water, parks, labels, POIs). Any shader with such a constant table had read zeros on relish-metal.

- 2026-12-16, step 3, backboardd on relish-metal (relish-metal-clients adds backboardd). Crash guard first
  (mknmbdispatch.py, backboardd only, chosen by the list): each start on relish-metal counts in
  /var/local/relish-guard/backboardd (the directory 0777: backboardd is not root), 60 s on it resets the count,
  after three short runs it starts on the bridge ("rm /var/local/relish-guard/backboardd to try again"). It worked:
  one crash loop ended on the bridge by itself. Crashes found: (1) dispatch_group_leave from
  nmb_command_buffer_commit: a scheduled event delivered twice (or after finish delivered it) left the group once too
  often; didSchedule now delivers once ("scheduled again (ignored)" seen 5 times). (2) After the frontend stopped
  waiting for the GPU in waitUntilScheduled (added for Maps on 2026-12-15, not what fixed Maps, and it made every
  backboardd frame wait for the GPU: ~11 frames a second), relish-metal's completion thread flushed imported memory
  backboardd had already let go (SIGSEGV in rg_cpu_cache_flush): it now flushes only what vm_region_64 finds mapped.
  Now: backboardd runs on relish-metal, no crash; 29-36 swaps/s while used, gaps up to ~0.5 s, ~130 % CPU, GPU ~55 %
  (CPU-bound; pipeline variants compiled at draw time likely make the gaps). Missing (refused): 1D textures,
  pixel formats 43 (BGR5A1Unorm) and 204 (ASTC), generateMipmaps (stub); screenshots come out black; user: Control
  Center shows artifacts while opening, the keyboard glitched.

- 2026-12-17: relish-metal gained 1D textures (RG_TEX_1D, PIPE_TEXTURE_1D), pixel formats 40 (B5G6R5Unorm), 43
  (BGR5A1Unorm, A1R5G5B5 as metal2vulkan maps it) and ASTC 4x4 (186, 204; profile: sampled/filtered/transfer), uploads
  and readbacks measured in the format's blocks, and generateMipmapsForTexture (BlitCmd::GenerateMipmaps, gallium
  util_gen_mipmap). userland/metal2/test/textest (1D texel, mip level 3 after generateMipmaps, a BGR5A1 texel): the
  bridge's values on relish-metal. Every other test still PASS.
  backboardd on relish-metal again: slower still (user: very slow), and SpringBoard crashed (SIGSEGV in malloc'd
  memory, then Safe Mode). One refusal: backboardd's 1125x2436 BGRA surface with rows 4512 bytes apart (1128 texels,
  not the 64-byte rows freedreno lays linear textures out with) as a texture over its buffer, a render target, which
  the frontend's staging (shader-read textures only) does not cover. backboardd back on the bridge
  (relish-metal-clients: minecraftpe, WebKit's two, Maps). Before trying it again: render targets over buffers whose
  rows freedreno refuses (render into a texture of ours, copy back), the CPU cost per frame (pipeline variants made
  while drawing), and why SpringBoard died.

- 2026-12-17, backboardd on relish-metal, performance and capture:
  - render targets over surface rows freedreno refuses (backboardd's 1125x2436 capture surface, rows 4512 bytes): the
    frontend stages them too (stagedTextureOnBuffer: a texture of ours, the surface copied in for a pass that loads
    it, a stage_copy kernel writing it back at the surface's rows when the command buffer commits; stagecopy.metal,
    threadgroups 8x8 within relish-metal's 128). userland/metal2/test/rttest (rows of 432 bytes): right on both
    drivers. Screenshots now come out (they were black).
  - Mesa's disk cache of compiled shaders: relish-gpu builds with -Dshader-cache=enabled (build-m2.sh; an existing
    build dir: meson configure -Dshader-cache=enabled, with the venv's python first in PATH), the dispatch sets
    MESA_SHADER_CACHE_DIR to /var/local/m2v-cache/<proc>/mesa (the app's caches directory when that is not writable).
    It caches ir3 only: metal2vulkan's translation and the NIR passes still run at every pipeline's first use
    (backboardd's start: compile_stage 39 % of its render thread).
  - relish-metal flushed every imported range at each command buffer, the 11 MB surfaces too (12 % of backboardd's
    render thread): a texture over an IOSurface (nmb_texture_new_on_buffer's flag) is now left to the frontend, which
    flushes a surface when its seed changed.
  - setVertexBytes / setBytes made a GPU buffer (a kernel call) each: their bytes now go into suballocations of one
    streaming buffer (u_upload_mgr, rg_device.upload).
  User: "much smoother, as if 60 fps"; the kernel's 5 s lines: 40-59 swaps/s while used. Left: the keyboard's keys show
  a second plate offset up and right (bridge: right); compile hitches on first use of an effect.

- 2026-12-17, backboardd on relish-metal, the keyboard's keys drawn with a second plate ~50 px to the right (bridge right):
  - the keyboard is two 1125x699 images CoreAnimation draws over the screen: the keys' plate mask (A8, a texture over a
    buffer at offset 4146, rows 1152) and the letters with their shadows (RG8). Dumped (/var/local/mtl2-dump-wide: the
    bytes behind wide textures over buffers, to /var/local/m2v-cache/dump-*.raw) they were right; the screenshot's rows
    showed the plates shifted right with the previous row's end at the left edge.
  - a6xx's texture base address is in 64-byte units: relish-metal made the texture at the offset rounded down. A texture
    over a buffer at an offset that is not 64-byte aligned is now refused (rg_texture_over_buffer), so the frontend
    stages it. test/a8test (A8_OFF=4146, A8_RG=1 for RG8): failed on relish-metal, passes on both now.
  - on the way: a vertex attribute the shader reads but the descriptor leaves out (CoreAnimation's fixed_vert_lph_spc
    with position and color only) now reads zeros as on Apple's GPUs (rg_velems_create, one element per shader input in
    location order, missing ones from never-bound slot 31); before, the later attributes slid into the wrong inputs.
    test/matest: drew nothing on relish-metal, right on both now.
  - tests that agreed on both drivers: sotest (sample offsets), uotest (buffer offsets between draws), rgtest (partial
    texture updates at origins).
  - diagnostics: /var/local/mtl2-trace-win (while it exists, up to 60000 lines: passes, viewports, scissors, textures,
    bytes, draws with their vertices, mvp, texture matrix), /var/local/mtl2-trace-new (first draw of each pipeline).
  User: the keyboard is right, Control Center without artifacts.

- 2026-12-17, Metal for every app on relish-metal: "@apps" in /var/local/mtl2-clients and /var/local/relish-metal-clients
  lists every process whose executable is inside an .app bundle (apps and their extensions, not the daemons);
  "-NAME" still wins. On the phone now: mtl2-clients "... @apps -SpringBoard", relish-metal-clients "... @apps -Telegram
  -SpringBoard" (SpringBoard.app matches @apps too; kept out until tried on its own). User: Photos, Weather, Music,
  Notes, Settings, Calculator, Clock, Files, Camera, Stocks all open and work; Photos (MobileSlideShow), Notes,
  Spotlight and Maps made relish-metal devices, the others none (CoreAnimation only, drawn by backboardd).

- 2026-12-17, SpringBoard on relish-metal too ("-SpringBoard" dropped from both lists): home screen, lock screen,
  wallpapers, app switcher, Notification Center, Control Center, folders and search work, no artifacts (user). Left
  in the logs: AegirPoster (the astronomy wallpaper) asks for ASTC 6x6/10x10 sRGB and 6x6 (190, 198, 208: relish-metal
  has 4x4 only) and has command buffers failing on "this binding shape needs a render pipeline variant"; PosterBoard
  "surface texture refused: plane 0 of 0"; SpringBoard's 788x1706 RGBA16F ('RGhA') surface, rows 6304 bytes, refused;
  SpringBoard asks for a heap (nmb_heap_new missing).

- 2026-12-17, ASTC: relish-metal takes every LDR block size, 4x4 to 12x12, sRGB too (mtl_format, the profile's
  format list; freedreno's fd6 table has them all). test/astctest (void-extent blocks of four colors per format, read
  and sampled): the same on both drivers. The astronomy wallpaper's Earth draws, no artifacts (user); its texture
  refusals are gone. Left: AegirPoster's "this binding shape needs a render pipeline variant", PosterBoard's
  "surface texture refused: plane 0 of 0".

- 2026-12-17, render pipeline variants in relish-metal: a binding shape whose metal2vulkan plan asks for a variant
  (AegirPoster: srgb_textures, a fragment texture whose sRGB decode the shader does itself) no longer fails the command
  buffer. RenderPipelineState::resolve compiles it with compile_render_variant (the pipeline's descriptor is kept), keeps
  variants by key and the shapes each draws (routes), and the draw runs with the variant's shaders, state and vertex
  elements. A variant asking for yet another one is still refused. AegirPoster: no failed command buffers; the Earth
  draws (user), with some stutter when waking.

- 2026-12-17, compute pipeline variants too (AegirPoster: one command buffer failed on "this binding shape needs a
  pipeline variant"): ComputePipelineState::resolve compiles the kernel under the key's lowering inputs
  (VariantKey::lowering_inputs(Kernel), compile_function, then compile_compute_pipeline of the compiled stage, as
  metal2vulkan-runtime's Variant::compile), cached by key and shape; the dispatch runs the variant. No AegirPoster
  failures since. Waking to the astronomy wallpaper still stutters (kernel FB log: 0.5-1.2 s gaps, 20-28 swaps/s in the
  animation); backboardd's render thread is ~3/4 waiting then (tsample), AegirPoster uses little CPU: not CPU-bound.

- 2026-12-17, the astronomy wallpaper's wake stutter: with backboardd, SpringBoard and the wallpaper on the bridge it was
  "much smoother"; the wallpaper alone back on relish-metal stuttered again. /var/local/mtl2-trace-time (every 2 s while
  it exists: command buffers, mean and longest commit-to-complete) for AegirPoster, 3 passes / 5 draws a frame:
  bridge ~47 per 2 s, 78 ms; relish-metal ~27, 165 ms; relish-metal all-sysmem (new /var/local/relish-fd-debug-<proc>,
  FD_MESA_DEBUG for one process) the same 170 ms, so not GMEM. relish-metal's profile had no ShaderFloat16, so
  metal2vulkan widened Metal's half math to 32 bits; with it (ir3 runs 16-bit ALU, Turnip's shaderFloat16): ~40 per
  2 s, 110 ms, "smoother" (user). Tests unchanged.

- 2026-12-17, 16-bit uniform and push-constant loads (UniformAndStorageBuffer16BitAccess, StoragePushConstant16) tried
  on top of ShaderFloat16: test/h16test agreed with the bridge, the system ran, but AegirPoster stayed at 110-135 ms a
  frame and the user saw no difference: reverted (the float16-only build is installed). The rest of the gap to the
  bridge (~78 ms) is elsewhere.

- 2026-12-17, compute on relish-metal:
  - AegirPoster's previews dispatch 1024 threads a group ("MaxComputeWorkGroupInvocations required 1024, available
    128"): the profile now has Turnip's Adreno 640 compute limits (1024 invocations, 1024x1024x64, 32 KiB shared).
  - test/cstest (256/512/1024-thread groups, a threadgroup-memory reduction) then hung relish-metal's process in ir3's
    compile: ir3_context_error ends in UNREACHABLE, undefined in a release build, and spun. Mesa patch 0020
    (relish-mesa-0020-*.patch) prints the error and aborts: "Unhandled intrinsic type: load_local_invocation_index". Any
    kernel reading thread_index_in_threadgroup hung so, at any size: relish_gallium ran nir_lower_compute_system_values
    before nir_lower_system_values (which makes the intrinsics); now in Turnip's order, local index lowered to the id.
    cstest: the same as the bridge at every size.
  - The wallpaper gallery's previews stay gray (PosterBoard: "surface texture refused ... surface 0x0"): the same on the
    bridge and with no Metal at all for PosterBoard and the poster extensions, so not a Metal problem (their snapshot
    IOSurfaces never arrive).

- 2026-12-17, heaps in relish-metal (SpringBoard: "heap refused: nmb_heap_new is not implemented yet"): nmb_heap_* make
  each buffer and texture placed in a heap a resource of its own; the heap keeps its size, what was placed, and its
  purgeable state (setPurgeableState answers the state before; KeepCurrent only asks). Metal's aliasing is left out (an
  optimisation; no memory is saved). test/heaptest (heap buffers, a private heap texture through a buffer round trip,
  sizes, purgeable state): PASS on both drivers. SpringBoard makes its heap; the system works (user). backboardd still
  calls two stubs: nmb_texture_new_linear (the frontend falls back) and nmb_device_work_stats (statistics only).

- 2026-12-17, no relish-metal stubs left in backboardd and SpringBoard: nmb_texture_new_linear makes a 2D linear
  texture over its buffer (what the frontend fell back to; other types refused, the frontend's fallback and staging
  still apply), nmb_device_work_stats answers false without the stub's warning (relish-metal keeps no counters).
  Safari and Maps work (user).

## Licences

relish-gpu: MIT (our new code), Mesa parts MIT. metal2vulkan (AIR reader, translator) is GPL-2.0-or-later OR
LGPL-3.0-or-later: fine in userland, the linked driver is then LGPL-3.0. Nothing of it goes into the kernel.
