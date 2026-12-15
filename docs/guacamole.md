# guacamole: ios-sweet on the OnePlus 7 Pro (SM8150)

Port of ios-sweet (iOS 16.7.16 userland + XNU 8796) from the Redmi Note 10 Pro
(sweet, SM7150) to the OnePlus 7 Pro (guacamole, SM8150, 8 GB, 256 GB UFS).
Branch `guacamole`. Everything here was measured on the phone unless marked
as coming from a device tree (DT) or Linux.

## Status

| Area | State |
| --- | --- |
| Boot (`fastboot boot` of a shim image, stock ABL) | works |
| Reboot to fastboot from our code | works (PMIC PON reason + PSCI) |
| Framebuffer console, kernel log on screen | works |
| XNU kernel, 8 CPUs (4x A55 + 3x A76 + 1x A76 prime) | works |
| UFS root from `userdata`, persistent log ring | works |
| iOS userland: lock screen, home screen, apps | works (CPU rendering) |
| Display 1125x2436 presented, scaled x1.28 to 1440x3120 | works (0083); 60 Hz with sweetfb_hz=60 (gl16, 0132) |
| Buttons (power, volume) | works (0084) |
| Files app, On My iPhone | works (0160, 0161, userland/jb fpwrap + libsweet-fpfs; see Files app) |
| Alert Slider as the ring/silent switch | works (0158; MobileGestalt ringer-switch answer, see Alert Slider) |
| Touch (Samsung S6SY761) | works (0085-0087) |
| GPU (Adreno 640) | kernel bring-up, RedwoodGPU (G2b), Mesa freedreno (G3), CoreAnimation in backboardd on the GPU drawing straight into IOSurfaces at 60 Hz (G4: 0117-0132, userland/gpu, userland/bbd) |
| File drop (SWEETBOX) | works: raw image in `rawdump` -> files in /private/var/tmp |
| Autorun of /private/var/tmp/autorun.sh | works (0115/0116, userland/autorun) |
| Wall clock | PM8150 RTC + offset file on the root, sweettime= (0133) |
| Battery | PM8150B fuel gauge SOC, voltage, current; charger state (0136, sweetbattery=2) |
| Stock removable apps (Calculator, Weather, Notes, ...) | installed from staged_system_apps (userland/sysapps, sweetcsoff=1 once) |
| Photos, Settings > About, Wallet | work (0135 sandbox extensions; fairplayd job removed) |
| Wallpaper picker, app extensions | work (0137 AMFI trust stand-in + ADT mac-address-*; once `lsreg -r`): all 10 poster providers |
| Wi-Fi | works: WPA2-PSK join, DHCP, internet (wifi25: HTTPS 200 from apple.com); userland/wland from ios-flame over 0138 /dev/pmem; en0 + Apple80211 for wifid/Settings (0139, from ios-flame 0123) |
| Rootless jailbreak: Procursus, SSH, Sileo, ElleKit tweaks | works: apt and Sileo install packages, tweaks load in SpringBoard and apps (see Jailbreak) |
| Bluetooth audio (A2DP) | works: AAC to headphones, volume (userland/audio SweetCodec "Codec" + "Hawking", btd at 3.2 Mbaud; see Bluetooth) |
| Speaker audio | works: iOS -> SweetCodec ring -> adspd -> ADSP ASM/ADM/AFE -> TFA9874, started at boot (com.sweet.adspd; see Audio) |
| CPU frequency | governor + touch boost (0171, sweetcpufreq=4): idle 564-580 mA vs 648-721 with sweetcpufreq=2 |
| GPS | modem GNSS (QMI LOC) -> locationd (gnss.c + sweet-gnssfeed from ios-guacamole; engine lock unlock=all; Location Services via jb/locon); Maps finds the position, its map renders blank |
| CPU parking | the A76s go offline (PSCI CPU_OFF) with the display off, back on with it (0178): locked ~264 vs ~378 mA |
| Display power | panel sleeps when iOS turns the display off (0173/0174, sweetdsi=2): locked ~318 mA with adspd's idle stop (was ~590); brightness slider works (0175) |
| Idle power | interrupt storm fixed (0170 + idle backoff in btd/adspd/wland): ~2.1k timer pops/s, A55s 4-9% busy idle (were 37.7k, 19-37%); see Power |

## Workflow

- Kernel: built on this Mac only (since 2026-12-12). GitHub Actions' `xnu.yml`
  pins macos-14, which GitHub no longer offers ("The configuration
  'macos-14-arm64-us-default' is not supported", runs cancelled at once; last
  CI success 2026-10-27).
- Kernel on this Mac: `tools/xnu-local-build.sh --full`
  once (~20 min: blacktop build.sh at the CI commit, KDK 13.5 unpacked under
  ../xnu-local without sudo), then `tools/xnu-local-build.sh` applies new
  xnu/patches and makes incrementally. It uses this Mac's Xcode (27): its iig
  needs IORPC.kernelContent, added only for local builds by
  xnu/local/0001-iorpc-kernelcontent.patch (as in xnu-12377). guac-mkboot.sh
  takes the kernel's path instead of a run id. First local kernel: same
  symbols as CI's plus 0128/0129, 3% smaller (other clang).
- Boot image (macOS or Linux, python3 + gh):
  `TOUCH=1 CPUS=8 tools/guac-mkboot.sh RUN_ID STOCK_boot.img shim-guacamole.Image out.img "boot-args"`.
  `TOUCH/KEYS/USB/CPUS` are environment variables of the script; kernel boot-args
  go in the quoted last argument. The script prints the final `boot-args:` line:
  check it before booting.
- Full iOS boot-args: `rd=ufsroot0 unentitled_ios_sim_launch=1 ignition_level=1
  wdt_test=no_user_checkin ufsrw=1 rootrw=1 launchd_unsecure_cache=1 sweetfb_hz=30
  sweetfb_noconsole=1` (+ `sweetgpu=N ufslogsecs=1` for GPU stages).
- Log: TWRP (`fastboot boot twrp.img`), then `mkdir -p logs; tools/sweet-log-pull.sh logs/x.txt`.
  Never format/wipe Data in TWRP: `userdata` holds the HFS+ iOS root.
- The shim is built with `BOARD=guacamole shim/build.sh`; `tools/mkguacboot.py`
  wraps it with the DTB and header fields of the phone's own stock `boot.img`.
- Root image: `tools/mkiosroot.sh` on Linux with a stock kernel (needs the
  `hfsplus` module), then `sweet-root-tweaks.py`, `img2simg`,
  `fastboot flash userdata ios16-root.simg`.
- GPU firmware (from the phone's `/vendor/firmware`, never committed):
  `research/gpu/fw/{a640_gmu.bin,a630_sqe.fw,a640_zap.mdt,.b00-.b02}`;
  `mkadt.py --guacamole` puts them in ADT `/sweet-gpu`.

- Kernel log over SSH on the live phone: `ssh -i ~/.ssh/ios_sweet_ed25519 root@<phone> /var/local/kmsg [PATTERN]`
  (userland/jb/kmsg.c, proc_kmsgbuf; there is no dmesg in the bootstrap). The buffer is 128 KB and SWEET AKS
  lines fill it within minutes: boot with `msgbuf=1048576` (XNU's own boot-arg, 1 MB maximum) to keep the boot.
  Never dd /dev/rufsroot0 on a running iOS (kernel down); the persistent log is read from TWRP.

## Board facts

- SoC-level addresses are identical to SM7150: GIC 0x17a00000/0x17a60000, UFS
  0x1d84000, SPMI core/obsrvr/cnfg 0xc440000/0xe600000/0xc40a000, RSC drv-2
  0x18220000 (TCS +0xd00), DWC3 0xa600000, GCC 0x100000, cmd-db locator 0xc3f000c.
- DDR: 0x80000000-0xbbb00000, hole, 0xc0000000-0x280000000. Use `--highmem`
  (0x100000000 + 0xfcc00000); the sweet low window crosses the hole.
- Splash framebuffer 0x9c000000, 1440x3120 a8r8g8b8, stride 5760, two VIG pipes
  of 720 px; DSC command-mode panel that keeps refreshing on its own.
  Never write CTL_START (corrupts the picture).
- Reboot to fastboot: PM8150 (SID0) PON_SOFT_RB_SPARE (0x88f) bits 7:1 = 2,
  then PSCI SYSTEM_RESET. ABL ignores IMEM restart_reason; writing PS_HOLD from
  EL1 is XPU-protected (QUALCOMM CrashDump Mode).
- SPMI arbiter v5: read channel obsrvr + 0x80*apid, write channel
  chnls (0xc600000) + 0x10000*apid. PON is APID 0xf9, owned by EE0.
- Keys: power = PON KPDPWR (SID0 0x810 bit0), volume up = PM8150 GPIO6, volume
  down = PM8150 GPIO7 or PON RESIN; GPIOs active low.
- Touch: S6SY761 at I2C 0x48 on QUP wrapper 2 SE0 (0xc80000, DT qupv3_se17),
  GCC vote 0x52014 (bits 0-4), RCG 0x1e148 with DFS (level 0 = XO), S_AHB branch
  0x1e008 is HW-gated (don't poll it), TLMM SOUTH tile 0x3d00000: reset GPIO54,
  IRQ GPIO122, 1.8 V switch GPIO119 (pull-up), SDA/SCL GPIO55/56 (qup17, mux 1),
  vdd = pm8150 L17A (RPMh "ldoa17") at 3.008 V. Coordinates 0..1439, 0..3119.
- Userdata: LUN0, 4 KiB blocks, metadata-encrypted under Android.
  Since 2026-11-13 it is the rest of LUN0 (GPT entry 19, LBA 1946112 -
  61409277, 226.83 GiB): the Windows on ARM partitions `esp` (20) and `win`
  (21) behind it were removed (primary and backup GPT rewritten from TWRP
  with dd, start / type / GUID / name of userdata unchanged; old GPT in
  ../dumps/backup/gpt-2026-11-13), then the HFSX root grown online from iOS
  with `userland/fsutil/hfsgrow 243561127936` (HFSIOC_RESIZE_VOLUME). It was
  16 GiB (the root image) inside a 52 GiB partition.

## GPU (Adreno 640, chip id 0x06040001, speed bin 0)

Code: `bsd/dev/sweet_gpu.c`, boot-arg `sweetgpu=N` runs stages 1..N 2 s after
the UFS probe (60 s before 0179; `sweetgpudelay=60` for a stage that may hang).
The 2.5 s checkpoint pauses happen only with `ufslogsecs=1` (since 0179), which
flushes the log before risky accesses. Register numbers: Linux v6.6 `a6xx.xml.h`, `a6xx_gmu.xml.h`.

| Stage | What | Result |
| --- | --- | --- |
| 1 | read-only state after ABL | all GPU clocks/GDSCs off, speed bin 0 |
| 2 | CX GDSC, GMU 200 MHz, ahb/cxo/cx_gmu, TCM test, SMMU dump | ok |
| 3 | GMU memory, SMMU CB0 + exact SMRs 0x4/0x5/0x404/0x405 | ok |
| 4 | RSC/PDC microcode, TCM blocks, boot regs, release GMU | `0xbabeface` in ~0.6 ms |
| 5 | HFI v2: PERF_TABLE, BW_TABLE, CORE_FW_START, START | all acked |
| 6 | GX_BW_PERF_VOTE + OOB GPU_SET, read RBBM/CP | GX on, CP halted |
| 7 | GPU SMMU CB1, SQE/ring/shadow, hw_init registers, CP halted | ok, all readbacks match |
| 8 | CP_SQE_CNTL=1, CP_ME_INIT + WHERE_AM_I | ok, ring drained in 1 ms |
| 9 | zap via SCM PAS (INIT_IMAGE/MEM_SETUP/AUTH_AND_RESET), CP_SET_SECURE_MODE 0 | ok |
| 10 | IB (CP_INDIRECT_BUFFER) + fence (CP_EVENT_WRITE CACHE_FLUSH_TS\|IRQ) | ok |
| 11 | redwood_gpu_* backend (VA allocator, L3 tables on demand, submit/fence) + self-test | ok; RedwoodGPUStart is a weak stub |
| G3 | Mesa 25.0.7 freedreno via OSMesa (userland/mesa), osmesa-triangle | ok: FD640, GL 4.6 compat; triangle 128x128 in GMEM (1 bin), UBWC -> linear blit; 2 submissions (245 + 68 words); pixels identical to softpipe (4608/11776); context 48 ms, frame 19 ms |
| G2b | RedwoodGPU.cpp user client (0117, topaz 0901 / HackiOS, APSL) on that backend; test userland/gputest | ok (CI 40230428763, with 0118-0120): GEM_NEW iova 0x1110000, SUBMIT fence 2, WAIT_FENCE 109 us, 0x5eed0640 written; second run same iova, fence 3 |

Lessons:
- MMIO to the GPU SMMU's SMR/S2CR is trapped by the hypervisor: use single
  base-only `ldr`/`str` (valid ISS syndrome); a compiler-generated
  post-indexed load in a loop caused CrashDump.
- `gcc_gpu_snoc_dvm_gfx` only reports running after the CX GDSC is on.
- a640_gmu.bin is the block format: 3 ITCM blocks (0x0-0x4000), 2 DTCM blocks
  (0x40000-0x44000), 1 icache block (GMU VA 0x4000), 1 dcache block (VA
  0x44000). icache/dcache live in DDR behind the SMMU, so the SMMU context
  must exist before the GMU leaves reset. Firmware version 0x20000105 ->
  init handshake 0xbabeface. CM3_FW_INIT_RESULT is 0x501c.
- A640 is not "legacy" for Linux: HFI v2, queue 1 type id 1, OOB GPU_SET =
  HOST2GMU bit 30 / ack bit 31.
- cmd-db ARC levels: gfx.lvl 0 16 48 64 128 192 224 256 320 384 416. GPU OPP
  levels (mainline sm8150): 257/345/427/499.2/585 MHz = LOW_SVS/SVS/SVS_L1/
  SVS_L2/NOM; GMU 200 MHz = MIN_SVS (rounds up to 64 in cx.lvl).
- The GMU's HFI memory is cacheable for us: clean after writing, invalidate
  before reading, and only talk while nothing is outstanding.
- SCM: PAS_IS_SUPPORTED(13) answers 0 but INIT_IMAGE works (Linux never asks).
  The zap region must be 1 MiB aligned; kmem_alloc_contig's mask does not
  align, so over-allocate and align by hand. Metadata (the .mdt as shipped) in
  uncached low RAM at 0xf0000000.
- Commands in the ring run privileged, IBs unprivileged: pages an IB reads or
  writes need AP[1]. FSR bit 3 is a permission fault (bit 1 is translation).
- CP_EVENT_WRITE's TIMESTAMP flag stores the CP counter; the payload fence is
  CACHE_FLUSH_TS | IRQ. RBBM_INT_0_STATUS stays 0 while RBBM_INT_0_MASK is 0.
- XNU's pmap_sync_page_attributes_phys() computes `pp << PAGE_SHIFT` in 32
  bits: any page above 4 GiB (all our RAM) whose cache mode changes (a
  write-combined IOBufferMemoryDescriptor) panics in phystokv_range with the
  truncated PA. Apple never hits it (coherent I/O: flush_dcache is a no-op).
  Fixed in 0120 with ptoa().
- Grown L3 tables are separate pages: keep their kernel VA. Client VA from
  0x1100000 shares 2 MB slot 8 with the stage-7 block: reuse its L3.

## Wi-Fi (WCN3990, firmware WLAN.HL.3.2.0.c2)

userland/wland (from ios-flame, README there) does the whole bring-up: modem
PAS boot, GLINK/QRTR, rmtfs/pd-mapper/TFTP, WLFW, then the radio over the copy
engines (WMI-TLV, HTT). What this phone's firmware needed beyond Pixel 4's
(each `guacamole:` in the source):

- MSA region: the whole pil_wlan_fw_region (0x8bc00000 + 0x180000), as
  icnss gives it (qcom,wlan-msa-fixed-region), not 1 MB.
- WLFW CAP has no board_info TLV: board id 0xff (icnss). The board file is
  then picked as the stock cnss-daemon does (OnePlus code, by
  vendor.boot.prj_version / hw_version / rf_version and
  persist.vendor.oem.wifi.chain; this phone 1 / 21 / 4 (Europe), chain 0):
  `bdwlan.b0e`, sent with bdf_type 0. regdb.bin would go first (type 4);
  the modem partition has none.
- The MAC from WMI READY.
- WLFW INI enablefwlog=1 (stock gEnablefwlog=1): only then does the
  firmware send its log, as WMI_DIAG_EVENTID (0x1d011). Records: u32
  0x07000000, u32 timestamp, u8 payload length, u8 0xf8|level, u16 id
  (a source line number; ids repeat across files), payload. 6027 = "WMI
  event sent" (payload: event id).
- **The BSS peer before VDEV_START.** wifi2-wifi24: every VDEV_START came
  back status -1, chain mask 0, at once, no log record. In wlanmdsp.mbn
  (Hexagon; WMI table entry 0x5003 -> handler 0xb0039f88): for an AP/STA
  vdev whose word at +0xc is 0 it goes straight to 0xb0039f18, which sends
  VDEV_START_RESP with status 0xffffffff. qcacld creates the AP's peer
  (PEER_CREATE with the BSSID) before VDEV_START; ath10k after. With the
  peer first (wifi25): status 0, chain mask 3, auth, assoc, 4-way, DHCP.
- The firmware keeps printf strings for some messages (`wlan_vdev.c:...`):
  descriptors of {u32 format or hash, u32 module<<16 | line, u32 flags}.

Settings: 0139 (ios-flame 0123: topaz 0900 + HackiOS) makes en0 and the
Apple80211 interface for wifid over /dev/wlan; wland's bridge.c serves it
(iOS then does DHCP on en0 itself; without /dev/wlan, or boot-arg
sweetwifid=0, wland keeps its own utun + netsvc). 0139 also has AKS
wrap/unwrap (keychain items, wifid's passwords) and drops IOKit's busy
hold for an IOKit daemon that never reports (configd's InterfaceNamer and
wifid waited for it).

Auto-join after boot (0159): wifid's auto-join threshold is the device's
RSSI_THRESHOLD (`__WiFiDeviceManagerGetAutoJoinThreshold`), which IO80211
reads with Apple80211 get 106 (RSSI bounds: version, min, max, threshold as
int32). Our ioctl did not answer it, the threshold stayed 0 dBm and every
network was "Below minimum RSSI threshold"; a join from Settings skips that
check, so only manual joins worked. 0159 answers -100 / 0 / -80 (CoreWiFi's
own auto-join minRSSI is -80). wland also restarts wifid once if the radio
scans and nothing joined for 20 s (WLAND_NO_WIFID_KICK turns it off).

## Alert Slider

0158 (bsd/dev/sweet_keys.c, keys thread, every 20 ms): TLMM gpio125 (top),
gpio134 (middle), gpio27 (bottom), active low, one pin low per position.
The bootloader leaves them pulled down (cfg 0x1, all read 0); the kernel
writes GPIO_CFG = 0 once (no pull, Android's tri_state_key_active). Top and
middle (OnePlus silent / vibrate) are silent, bottom rings; sweetslider=0
off, 2 inverted. `userland/jb/slider` reads the pins over /dev/pmem.

What iOS needs, from the disassembly: backboardd's BKButtonHIDEventProcessor
sends only Telephony page 0xB usage **0x2E** to _processRingerSwitchEvent
(0x2D is "Unknown page"), ringerState = the key's down value (0 "silent",
1 "tone1"), so SweetHID sends down while at ring. SpringBoard's
_ringerChanged: then does nothing unless SBUIHasHIDRingerSwitch(), which
is MGGetBoolAnswer("ringer-switch"): false on this phone. Fixed in the
MobileGestalt cache: `mgtool setbool ringer-switch true` (once; a rebuilt
cache needs it again), then respring.

## Metal (metal2vulkan + Turnip, sweetmtl=2)

From ios-flame's SweetMetal2: `userland/metal2` (SweetMetal2.bundle: UniXNU's
frontend + the metal2vulkan bridge, MIT) over Turnip (`userland/turnip`, Mesa
85fda3b3 + UniXNU's darwin backend) over the kernel's NativeAdreno user client
(0144). Host builds: `tools/build-m2v-bridge.sh`, `tools/build-turnip-ios.sh`
(sources fetched into ../metal-work, never stored here), then
`userland/metal2/build.sh`; install the bundle into /System/Library/Extensions.

- Who gets a device: `/var/local/mtl2-clients` (names, `*`, `-NAME`). Now
  `backboardd com.apple.WebKit.GPU com.apple.WebKit.WebContent Telegram` and
  the tests. backboardd on Metal needs the global prefs CAEnableDeepFramebuffer,
  CAEnableFramebufferCompression, CAEnableIOSurfaceCompression = NO
  (`userland/jb/prefs.c`); then CoreAnimation draws every filter itself
  (methaneos.dev's blur(130px) and backdrop-filter were streaks on eagl.c).
- Safari: WebKit2GPUProcessForDOMRendering = NO (pages drawn in WebContent,
  as ios-flame); no `sweetsurf10=3` (10-bit tiles stay one-plane BGRA; the
  bridge maps the XR formats 550-555 to BGRA8 in textures and pipelines).
- Kernel: 0144 user client + GPU pool + client VA windows (and the L2-per-GB
  fix: VA above 1 GB aliased), 0145 a swap is shown only after the GPU's
  last submit (half-drawn frames) and surfaces are always cache-flushed,
  0146 small buffers may use the compositor's reserve (Turnip writes through
  NULL when a command stream BO is refused), 0147 GPU 585 MHz
  (`sweetgpufreq`), DDR/SH0 BCM votes (`sweetddr`), pool +2 GB above XNU's
  window (`sweetgpuhigh`; 0x2_0000_0000-0x2_8000_0000 is RAM per Android's
  iomem), vsync period in the notification; 0148 64 GB of GPU VA (backboardd
  ran out of 512 MB importing every app's layers: Telegram stayed black).
- Turnip patch 0101: no dedicated allocation for host imports (no shadow copy
  per IOSurface texture, half the pool) and a refused command stream fails
  vkBeginCommandBuffer instead of crashing.
- Tests (`userland/turnip/out`, `userland/metal2/test`): v2test (kernel ABI),
  vktest (Turnip), m2vtest (bridge), mtltest/surftest/cgtest (Metal.framework,
  IOSurface textures, CGIOSurfaceContext against the CPU).
- Decrypted IPAs: re-sign every framework/dylib ad hoc (their decrypted pages
  no longer match Apple's page hashes, the kernel drops CS_VALID, and then
  entitlements, app group containers and keychain all fail), and the main
  binary with the IPA's original entitlements (Telegram 10.2.6 crashes in
  CloudKit without icloud-services, stays black without its app group).
- Frame rate (swipes, `SWEET FB: 5s:` lines of 0151/0153/0155): 25 -> 37-44
  fps. 0149 presents on the GPU's 2D engine (CP_BLIT scale, 18 us of CPU
  instead of 21 ms), 0150 at the swap (the GPU orders the blit behind the
  frame), bridge answers cached (supportsFamily: was 29% of backboardd's render
  thread) and surfaces cleaned only when their seed moved, bridge built with
  LTO and cortex-a76; 0156 puts perf threads on idle A76s (the SMP scheduler
  took the lowest idle CPU, an A55) and with `sweetcpufreq=2` asks the A76 OSM
  domains for their top row (the kernel never set CPU clocks). iOS 16's window
  server never asks for vsync notifications (0 sent, selector 72 never called):
  it clocks itself by IOMFBDisplayRefresh (0154, as hakios). vmd (visual
  voicemail) spun a whole core without CoreTelephony: `launchctl disable`
  system/ and user/501/com.apple.voicemail.vmd.
- Profiling: `userland/jb/tsample` (task_for_pid, frame-pointer samples of the
  busiest thread; symbolicate the bridge with its dSYM) and `exports` (a shared
  cache library's exports and code, read in place).
- Open: GPU now 55-82% busy in swipes (585 MHz); next: render at @2x (hakios:
  750x1624, 107-120 fps) and UniXNU/sheng's metal2vulkan per-draw patches.
  Chat videos hang: mediaserverd waits for an audio device at start
  (vaemGetVirtualAudioDeviceIDs). web.telegram.org restarts itself when its
  shared worker dies (not a GPU error).

## Video

- Decoders: iOS 16's VideoToolbox loads software ones first,
  /System/Library/VideoCodecs/H264SW.videocodec (VCPAVCRegisterDecoder) and
  VCPHEVC.videocodec; the hardware ones (AVD.videodecoder: "AppleAVDCheckPlatform()
  returned FALSE", H264H8 / AppleD5500) do not apply here. An app's
  VTDecompressionSession is remote (vtdsr): mediaserverd decodes and sends the
  frames back as IOSurfaces.
- No video played (2026-11-15, userland/jb/vtprobe on 720p H.264 and HEVC):
  every frame came back as -6661 (kCVReturnInvalidArgument), then the client
  died of EXC_GUARD DEALLOC_GAP in __vtdsr_dequeueAllPendingFrames. The
  decoded frames are 420v (two planes), and IOSurfaceGetBytesPerRowOfPlane gave
  0 for every plane, so CVPixelBufferCreateWithIOSurface refused them (BGRA,
  without planes, worked). The lock result's plane record (0x68 + plane *
  0x80) is width +0x00, height +0x04, offset +0x0c, bytes per row +0x10, size
  +0x14, bytes per element +0x18, element w/h +0x1a/+0x1b; SweetSurface wrote
  bytes per row at +0x08. 0165 moves it. (0143's WebKit plane got 0 bytes per
  row the same way; without planes IOSurface.framework already answers plane 0
  with the surface's own row bytes.)
- With 0165 (2026-11-15): 300/300 frames, H.264 720p 40 fps, 1080p 29 fps
  (just real time), HEVC 720p 136 fps. YouTube in Safari then said "playback
  error": mediaserverd died in a loop (11 times in 2 minutes) of
  -[__NSCFNumber objectForKey:] in FigGetAlignmentForIOSurfaceOutputToDisplayService
  (VideoToolbox) <- FPSupport_CopyDestinationPixelBufferAttributesWithIOSurfaceSupport
  <- itemfig_createRenderTriplesForVideo: every AVPlayer with video, and the
  players got -11819 (media services reset). It reads AppleCLCD's
  DisplayPipePlaneBaseAlignment as a dictionary { PlaneBaseAlignmentLinear }
  (and DisplayPipeStrideRequirements { StrideLinearHorizontal }, absent is
  fine) with no type check; SweetFramebuffer published a number. 0166
  publishes the dictionary (QuartzCore reads the same keys).
- With 0166 YouTube played sound over a black picture: backboardd's
  QuartzCore samples a decoded 420v frame as one MTLPixelFormatYCBCR8_420_2P
  (500) texture over plane 0 ("Failed to allocate MTLTexture from IOSurface";
  mtl2.log: "Unsupported ... MTLPixelFormatYCBCR8_420_2P"). metal2vulkan's
  runtime makes those (ycbcr.rs) only given the surface's facts
  (IoSurfacePlane::with_ycbcr: OSType, size, chroma plane, matrix); the bridge
  gave none. nmb_texture_new_on_surface passes them for formats 500-545
  (NativeBridgeMetalFrontend.mm surfaceYCbCrTexture). Video shows
  (2026-11-15). Seen while playing: backboardd ~93% CPU, AegirPoster 55%.
- Jerky playback (YouTube 360p in Safari): ~34 swaps/s with 12-20 gaps over
  50 ms per 5 s, GPU busy 92-96% of vsyncs, backboardd ~115% CPU,
  mediaserverd (decode) ~25%. tsample of backboardd's render thread: backdrop
  blur 27% (GaussianBlurFilter, capture_backdrop 22%, filter_backdrop 14%:
  Safari's bars and the page's backdrop-filter re-blur on every video frame),
  draws through the bridge 36% (draw_resident, end_pass 19%); the YCbCr
  conversion does not show. Reduce Transparency: 38 swaps/s, 1-6 long gaps,
  GPU 97-100%, blur 18%: compositing at full resolution is the limit (@2x
  rendering in Next). YouTube gives iPhone Safari 16 only the progressive
  360p mp4 (no MediaSource on iPhone before 17.1: no isTypeSupported calls,
  'src' URL, FigFilePlayer ~300-580 kbps); WebKit has
  -[WKPreferences _setMediaSourceEnabled:] (on for iPad).
- What a frame of it is (2026-11-15, removing /var/local/m2v-cache/passlog: the frontend
  logs the next 400 passes' attachments): 34 passes, 141 draws. 10 of them
  are QuartzCore's framebuffer pass (1125x2436, Load + Store) resumed after
  each backdrop blur: 10 x 2.74 Mpx = the 27 Mpx a frame of the telemetry,
  commit to complete 30-45 ms. Every pass has a second color attachment of
  its size, DontCare/DontCare (the runtime makes it a Clear). GPU at 585 MHz
  (the SD855's top) and DDR/SH0 voted to the top already.
- Tried, no gain: TU_DEBUG=sysmem (36-61 ms a frame), TU_DEBUG=gmem
  (84-127 ms), TU_AUTOTUNE_ALGO=profiled + TU_AUTOTUNE_FLAGS=tune_small
  (the queue backed up to 10 s; never again without a watch). Turnip's
  default autotune (bandwidth estimate) is the best of them.
- Bridge patch 0102 (M2V_TIGHT_RENDER_AREA=1, off by default): a pass's
  Vulkan render area bounded by its draws' scissors within viewports, where
  no Clear/resolve/stand-in reaches past them; M2V_TIGHT_RENDER_AREA_LOG=1
  plus touching /var/local/m2v-cache/area-go logs the next 400 decisions to
  /var/local/m2v-area.log. Found: QuartzCore leaves the scissor full-screen
  in 83 of 94 resumed passes (bounds 1125x2436; 11 a strip y 1244-1388), and
  the runtime's Clear of the DontCare second attachment made every pass
  ineligible. Bounds would have to come from the draws' vertices.
- Why Turnip keeps those passes in GMEM: its bandwidth autotune prices a
  pass per pixel of the render area (tu_pass.cc: GMEM = loads + stores,
  sysmem = clears + resolves). QuartzCore's second color is memoryless and
  the runtime clears it (Metal reads a memoryless color as zero): a
  full-screen clear in sysmem. Bridge patch 0103 (M2V_UNTOUCHED_MEMORYLESS=1,
  set in /var/local/mtl2-env on the phone) keeps that DontCare where no draw
  of the pass writes or reads the color: 180 of 200 passes. Frames the same
  (34 swaps/s, 28-41 ms commit to complete). With TU_DEBUG=sysmem on top: the
  GPU busy at 82-88% of vsyncs (was 92-100%), still ~33 swaps/s, backboardd's
  render thread ~90% busy: the CPU side of the bridge is the next limit.
- 2026-11-17: the frontend's pass log (above) re-armed itself every second
  for two days: backboardd (mobile) could not remove /var/local/mtl2-passlog,
  mtl2.log grew to 428 MB and sm2_logs was ~1.7% of the render thread. Its
  trigger is now /var/local/m2v-cache/passlog, armed only by a removal.
  Clean profile (sysmem + 0103, the 34-pass scene): the render thread 89%
  busy, the bridge's draws 40% of it (~70 us a draw), end_encoding 20%
  (~145 us a pass), malloc/free 15% spread over the runtime. The bridge's
  Rust heap is now mimalloc (NativeMetalBridge.rs BridgeAllocator;
  M2V_SYSTEM_MALLOC=1 in /var/local/mtl2-env goes back to the system's):
  malloc left the top of the profile; per draw ~10% cheaper by a rough
  estimate (the page's scene changed between runs). YouTube then drew 9-13
  passes a frame, 25-48 swaps/s, GPU 30-67%: smooth.
- userland/metal2/test/drawbench (copy metal-work/m2v-bridge/runtime_examples.air
  next to it as drawbench.air; list it in mtl2-clients): QuartzCore-shaped
  draws through Metal.framework without QuartzCore or the user, on a
  1125x2436 BGRA8 target (+ "second": the memoryless color), positions and
  colors by setVertexBytes, alternating textures. It reproduces
  backboardd's costs: ~60 us a draw, 120-190 us a pass end (40 draws x 4
  passes: frame CPU 10.5 ms, GPU 2.8 ms; 150 x 35: 306 ms / 81 ms). Its
  profile: draw_resident 66% of the thread, Turnip's own draw and
  descriptor work ~7%; draw_resident is 1600 lines of per-draw checks and
  steps (tessellation, mesh, capture, shadows, reroutes, stand-ins, index
  passes, heap sets...), its own time spread over hundreds of lines, plus
  settle_draw 6.6%, bind::instantiate 6.5%, Recording::record 7%,
  binding::bind 3.5%, write_sets 3%, ArgumentTable::retain 2.5%.
- Bridge patch 0104 (M2V_DRAW_PHASES=1): draw_resident's phases timed
  (mach_absolute_time; cntvct_el0 read from EL0 gave garbage), the mean per
  draw appended to /var/local/m2v-cache/phases.log every 5000 draws.
  drawbench 150 x 4 +memoryless, us a draw (of ~42 in draw_resident, ~61
  in all): 1 draw_settings 3.8, 2 settle_draw 5.0, 3 vertex reach / heap
  sets / index passes 4.8, 6 attachments, tile memory, stand-ins, the
  instance 4.9, 7 fixed state and depth 3.5, 8 the VkPipeline 3.5, 10 set
  0 allocated and written 2.8, 11 the Vulkan draws and uses 1.9, 14 the
  recording and install to the end 9.6, the rest ~2. Recording::record
  already skips state its command buffer holds (render/bound.rs). Phases
  1-8 (~26 us) give QuartzCore's next draw the same answers as its last
  (same pipeline and state, new vertex bytes and texture): the target of a
  same-state memo.
- Power (2026-11-16): on the charger iOS gets ~0.4-0.57 A into the battery
  idle (SweetBattery InstantAmperage), and with video and the GPU busy it
  drains ~0.72 A while "IsCharging" stays Yes (3.52 -> 3.39 V in minutes);
  at ~2% it rebooted itself while booting. Nothing set PM8150B's input
  current limit (Linux qcom_smb5).
- 0167 (boot-arg sweetcharge=1, with sweetbattery=2): SweetBattery sets the
  SMB5 USB input current limit once APSD is done, as smb5-lib.c's
  smblib_set_icl_current() in high-current mode: 0x1370 = mA/50, 0x1366
  bit 0 USBIN_MODE_CHG, 0x1342 bit 0 (ICL override) clear, 0x1365 bit 4
  ICL_OVERRIDE_AFTER_APSD; SDP (a computer) left at its 500 mA, Type-C Rp
  3.0 A 2000 mA, DCP/CDP/OCP or Rp 1.5 A 1500 mA, else 1000 mA; FCC (0x1061)
  raised to 2000 mA where lower; float voltage only logged ("SWEET CHARGE:"
  lines, on a change). sweet_spmi_write writes those five registers alone,
  through an EE0-owned write channel. 2026-11-16, a Type-C wall charger:
  +1290 mA into the battery right after boot, +1536 mA at 3.95 V (was
  +0.38-0.57 A).
- Charger screen (shim/charger.c): ABL boots the boot image with
  androidboot.mode=charger in /chosen/bootargs when a charger powers the
  phone on. The shim then sets the same current limits as 0167, draws the
  battery and percentage (FG monotonic SOC) on black, blanks after 15 s
  (AMOLED black is off; the core sleeps on wfe with CNTKCTL_EL1's event
  stream), shows it again on a power key press, starts iOS when the key is
  held 2 s (not below 3% / 3.6 V), and powers off when the charger is gone
  3 s: PM8150 PS_HOLD_RST_CTL2 (0x85b) bit 7 off, 1 ms, PS_HOLD_RST_CTL
  (0x85a) type 4 = SHUTDOWN (ABL leaves 1, warm reset), bit 7 on, then PSCI
  SYSTEM_OFF (qpnp_pon_reset_config). shim/spmi.c's spmi_write takes only
  those PON registers, the reboot spare and 0167's five. Tested 2026-11-16
  under fastboot boot with ABLCMD="console=null androidboot.mode=charger"
  (guac-mkboot.sh puts it in the header's cmdline); a real charger power-on
  needs the shim in the flashed boot partition. Build:
  BOARD=guacamole CROSS=aarch64-elf- shim/build.sh (Homebrew toolchain).
- /var/local/mtl2-env is read by every Metal client (backboardd runs as
  mobile: a trigger file it must delete goes in /var/local/m2v-cache).
- When osanalyticshelper says "limit of 25 logs has been reached" no crash
  report is written: move the day's .ips out of
  /var/mobile/Library/Logs/CrashReporter (old ones: /var/tmp/crash-old).
- avplay FILE (scratch tool): AVPlayer + AVPlayerItemVideoOutput on a local
  file reproduces a playback crash without Safari.
- vtprobe FILE [N] [sw]: decodes a file's video track through VTDecompressionSession
  and prints the first frame's format, errors and the decode rate.

### Video and GPU: state and plan (2026-11-17, where the session stopped)

Done: H.264/HEVC decode and display (0165 plane row bytes, 0166 display
alignment dictionary, bridge YCbCr textures), YouTube in Safari plays
smoothly at 360p (25-48 swaps/s, GPU 30-67% in its current layout).

On the phone now (not defaults of a fresh root; undo each to compare):
- /var/local/mtl2-tu-debug = sysmem (Turnip renders every pass in sysmem;
  untested on UI swipes, may be worse there than the default autotune);
- /var/local/mtl2-env = M2V_UNTOUCHED_MEMORYLESS=1 (bridge patch 0103);
- SweetMetal2.bundle with mimalloc (M2V_SYSTEM_MALLOC=1 goes back) and
  patches 0102-0104 (render area log, untouched memoryless, phase timers;
  all off by default);
- /var/jb/usr/lib/TweakInject/SweetMSE.dylib (userland/jb/msetweak.m) and
  com.apple.mobilesafari MediaSourceEnabled = true (prefs);
- the flashed boot_b: ios-flash-charger.img (0167 sweetcharge=1, the shim's
  charger screen).

MSE in Safari (for more than 360p on YouTube):
- iPhone Safari 16 has no window.MediaSource. Safari applies its own
  MediaSourceEnabled default (com.apple.mobilesafari, off on an iPhone)
  through -[WKPreferences _setMediaSourceEnabled:]: setting the default
  alone or setting the preference at -[WKWebView
  initWithFrame:configuration:] did not stick. SweetMSE makes that setter
  always set YES: window.MediaSource is then a function.
- But MediaSource.isTypeSupported answers false for every mp4 type, AAC
  audio too (H.264, HEVC, VP9 webm, AV1 also false; Opus webm, which WebKit
  parses itself, true), even with MediaContentTypesRequiringHardwareSupport
  emptied and its fallback on (also in SweetMSE). AVFoundation itself, from
  an unsandboxed process, says yes ([AVURLAsset isPlayableExtendedMIMEType:]
  1 for avc1/hvc1/mp4a; AVStreamDataParser audiovisualMIMETypes 38 types,
  no playableExtendedMIMETypeWithCodecs: on 16). So WebKit's AVFoundation
  MSE engine refuses inside WebKit: next, WebKit's Media log channel in
  WebContent and the GPU process (the engine lives there on iOS 16):
  engine registration with MediaSourceEnabled in the GPU process's
  preferences, MediaPlayerPrivateMediaSourceAVFObjC::isAvailable(), the
  sandbox. Test page: a small HTML file printing typeof MediaSource and
  isTypeSupported answers; the Mac's listening sockets are not reachable
  from the phone in this setup, so serve it through `ssh -R
  8765:127.0.0.1:8765` and open http://127.0.0.1:8765/ on the phone.
- Alternative: a YouTube IPA (AVPlayer + HLS, 720p/1080p; avplay plays
  1080p H.264 in real time here) with a version spoofer (uYouEnhanced
  "Version Spoofer", YTLite "Spoof app version") against the forced update.

GPU plan, in order:
1. Check TU_DEBUG=sysmem on UI swipes (home screen, Control Center, app
   switcher) against the default autotune: keep it only if not worse.
2. The bridge's CPU cost per draw (~60 us, drawbench; Turnip's share ~4 us):
   no single hot spot; phases 1-8 (~26 us, 0104) repeat the previous draw's
   answers for QuartzCore. Candidates by size: binding::instantiate + set 0
   writes (~8 us), settle_draw (~4 us), Recording + install (~9.6 us),
   draw_settings (~1.5 us), ArgumentTable::retain, command_uses, set_zero.
   Measure each change with drawbench (150 4 200 second) and
   M2V_DRAW_PHASES=1, and look at the screen. Expect 1.5-2x on the CPU side
   for a week of work; worth it once a scene is limited by it again.
3. GPU side of blur-heavy scenes (the 34-pass YouTube layout: ten
   full-screen framebuffer passes resumed with Load + Store, 27 Mpx a
   frame): bound resumed passes by their draws' vertices (scissors are
   full-screen in 83 of 94; 0102 logs that), UBWC for QuartzCore's
   offscreen textures (now linear), render at @2x as the last resort.

## Power (2026-11-17..28)

Measured with xnu 0168-0170's census (`sweetstat kern.sweetpower kern.sweettimers kern.sweetktop`, userland/jb/
sweetstat.c: read once to prime, again after the interval; the `sysctl` tool asks twice and its answer covers ~3 ms).

- No thermal throttling: the LMh limit (OSM +0x704) stayed at 2995 MHz on all three domains, above every
  requested row. TSENS (0x0c263000/0x0c265000, 28 sensors named from the DT) read 51-57 C idle, up to 73 C in
  the storm below. The FG's battery temperature registers 0x4150/0x4151 read 00 00 (SweetBattery's 25 C is its
  fallback): wrong address, not fixed.
- Idle on, screen on, sweetcpufreq=2: ~600 mA out of the battery (~2.4 W), the A55s 1.5-2.5 cores busy while
  processes added up to ~0.3. The rest was interrupts: up to 37.7k virtual timer pops/s (INTID 19) and 10.9k
  SGI 1 (IPIs), growing with uptime.
- Cause (0170): SweetCPU registered the CPUs with powergate_latency 0, so cpu_idle_latency stayed 0 and
  ml_delay_should_spin() answered "early boot" for good: every delay()/IODelay() blocked on a timer, a context
  switch and an IPI to wake. backboardd's GPU fence waits (sweet_gpu_wait_fence_ns, 64 x delay(20)) were 30k
  timers/s, the touch thread's I2C (touch_msg) 4.1k. 0170 gives 50 us (boot-arg sweetidlelat, us; 0 as before).
- Then our daemons' polling: btd usleep(300) 2.5k wakeups/s, adspd and wland 1 ms loops ~700 each. Now: btd
  polls 300 us for ~20 ms after traffic, then poll()s its socket up to 4 ms (BTD_IDLE_MS; the controller waits
  behind hardware RFR); adspd 1 ms for 2 ms after a GLINK message, else 5 ms (ADSPD_FAST_MS/ADSPD_IDLE_MS; its
  PCM stream always runs, a write-done every 21.3 ms, ring of 16 periods); wland 1 ms for 5 ms after GLINK, CE
  or en0 traffic, else 3 ms (WLAND_FAST_MS/WLAND_IDLE_MS; /dev/wlan has no select). Speaker, Bluetooth audio and
  Wi-Fi checked after each.
- 0169 (isb before the timer's EOI, a pop with CNTV_CTL.ISTATUS clear only EOIs) found 11-40 such pops/s: not
  the storm, kept. Its census splits pops by cause and names the busiest timers (thread, or callout function;
  kernel threads with the return addresses where they sleep).
- After (2026-11-28, on the charger): 2.1k pops/s (half are 0170's early idle pops), 556 IPIs/s, ~1.1k timer
  callouts/s (wland 287, adspd 258, btd 221, touch 205), A55s 9/9/5/4% busy, 54-57 C.
- 0171, CPU governor (sweetcpufreq=4): every 20 ms (sweetgovms) a domain's load is its busiest CPU; next clock
  1.25 x current x load, the lowest OSM row at or above it; a CPU at 90 % (sweetgovup) takes the top row; down
  after 3 periods (sweetgovdown). Without more, swipes were slower (backboardd 148 % CPU over all eight cores,
  none near 90 %, the A76s averaged 1607/1053 MHz): a touch report puts all domains on their top row until
  200 ms (sweetgovboost) after the last. Idle, screen on, off the charger, same kernel and daemons: 564-580 mA
  at 3.67 V (A55 avg 560-725 MHz, A76 731, A76+ 825) vs 648-721 mA at 3.64 V with sweetcpufreq=2.
- 0172, GPU governor (default on, sweetgpugov=0 off): GMU power counter 0 counts GPU busy (Linux
  a6xx_gmu_fw_start/a6xx_gpu_busy); every 50 ms the lowest perf level at or above 1.25 x clock x busy, 85 %
  takes level 5, down after 4 periods; HFI GX_BW_PERF_VOTE as stage 6; 0171's touch boost takes level 5. Idle:
  level 1, 0-5 % busy, 548-571 mA at 3.60 V (564-580 at a fixed 585 MHz); swipes fine.
- DDR: sweetddr=0 (the boot's vote instead of 0147's MC0/SH0 at the top) was 540-559 mA idle, within noise,
  and video lagged (GPU 99-100 % at level 5, memory-bound): 0147's vote stays.
- What is left idle (~550 mA, ~2 W, screen on) is mostly the panel: nothing sets its brightness (the boot's),
  and locked it only shows black (0079) with the panel, DSI and MDSS running.
- 0173, the panel's DSI (bsd/dev/sweet_dsi.c, sweetdsi=1 reads, 2 sends): DSI0 0x0ae94000 in command mode
  (ctrl 0x1f5), command DMA from memory in HS, software trigger; MDSS's SID 0x800 goes to SMMU CB2 with
  SCTLR.M clear, so the DMA reads physical addresses: packets (Linux dsi_cmd_dma_add layout) from the last page
  of the splash region (DMA_BASE is 32 bits). sysctl kern.sweetdsi (state), kern.sweetdsi_bright (DCS 0x51,
  0..1023; the boot leaves it near the DT default 0xc8), kern.sweetdsi_power (0x28+0x10 / 0x11+0x29). Home
  screen: ~715 mA at 1023, ~595 at 16; panel asleep ~470 against ~620 on.
- 0174: display off from iOS (RequestPowerChange 0) also sleeps the panel, on wakes it, from a thread call
  (sweetfbpanel=0 keeps 0079's black only). Locked: 341-413 mA (was ~590).
- 0175, brightness from iOS: CoreBrightness (CBDisplayContaineriOS) matches an AppleARMBacklight service with
  "backlight-control"; iokit/Kernel/arm/SweetBacklight.cpp publishes one on IOResources with IODisplayParameters
  brightness {0, 65536}. The slider sets {FadePeriod, brightness, backlight-level} (0..65536), mapped onto DCS
  0x51 sweetblmin (10)..1023 (0 -> 0 was a black panel); it also sends DisplayBrightnessSliderPosition and
  DisplayBrightness {Nits = 0}, ignored. "SweetLastSet" keeps the last four writes (ioreg). FadePeriod is not
  honoured (the level is set at once).
- adspd idle stop: the speaker stream always ran (silence too) with the AFE port's I2S clock and both TFA9874
  on. Display off: ~345 mA; amps off alone within noise; `pcm off` + `afe off` ~313. After 10 s without the
  ring's wpos moving (ADSPD_IDLE_STOP_S) adspd turns the amps off, stops the stream, then the AFE; on audio,
  AFE and the stream on silence, the amps after 2 periods, then the ring from where the sound began (it may
  lag 16 periods once). Amps up before the stream played white noise: a pop at every start. Resume takes
  ~200-245 ms, a keyboard click plays that late, not lost. Locked: 312-325 mA.
- wland: /dev/pmem costs ~3.2 us a 4-byte pread (p99 3.9, no window thrash): its polling is cheap at the A55s'
  ~350 MHz (tsample's 60 % "in pread" is the sampler stopping threads at syscall exits). The radio instead never
  dozed: the join turns station power save off and nothing turned it back on. 10 s after a join wland now sets
  the PS params as ath10k does for a STA vdev (RX_WAKE_POLICY 0, TX_WAKE_THRESHOLD 0, PSPOLL_COUNT 0,
  INACTIVITY_TIME WLAND_PS_MS=200; WMI 0x9002, TLV 0x6d) and STA_POWERSAVE_MODE 1 (WLAND_PS=0 off). Locked, no
  SSH traffic: floor ~240-265 mA with wake-ups to 350-420 (was 288-395 with PS off).
- 0176, GPU fence interrupt (after coreycusick/ios-guacamole's fence IRQ, MIT): RBBM_INT_0_MASK bit 20
  (CP_CACHE_FLUSH_TS) and SPI 300 (INTID 332, DT kgsl_3d0_irq) on, routed to the boot CPU; sleh_irq hands it to
  sweet_gpu_irq, which clears RBBM_INT_0_STATUS and wakes the fence waiters. A waiter sleeps until then, 2 ms at
  most (lost interrupt, mask reset by a recovery), only once a first interrupt has come; before, 64 x delay(20),
  which spin since 0170. sweetgpuirq=0 off; sysctl kern.sweetgpuirq counts. Scrolling: backboardd 155 % -> 50 %
  CPU, SpringBoard 41 -> 27 %, A55s 56-63 % -> 8-21 % busy; ~72 interrupts/s; just as smooth.
- 0177, MDSS autorefresh: ABL leaves INTF1 (MDSS + 0x6b800) with tear check on and INTF_TEAR_AUTOREFRESH_CONFIG
  0x80000001 (the controller refetches the splash frame every TE, ~60 Hz); the pingpongs' are 0. kern.sweetdsi_ar
  0/1 turns it off and back on safely (the screen resumes). Locked with the panel asleep: floor ~260 mA either way,
  medians within noise: not a power sink, left on. INTF_FRAME_COUNT stays 0 in command mode.
- CPU deep idle (recon): the DT's qcom,lpm-levels give CPU rail-pc (PSCI mode 4, is-reset, entry/exit/residency
  A55 355/909/3934 us, A76 241/1461/4488) and cluster llcc-off (0xc24, notify-rpm); rail-pc needs a broadcast
  timer (qcom,use-broadcast-timer). XNU's resume_idle_cpu path already fits sweet_secondary_entry. Not done.
- 0178, core parking: processor_exit/processor_start through XNU's own offline path (timers move to the boot
  CPU in ml_cpu_down; every SPI is routed there). ml_cpu_can_exit allows any CPU but the boot one (sweetpark=0
  never); SweetCPU::quiesceCPU sets cpu_sleep_token (cpu_exit_wait on the asking CPU waits for it: park1 spun
  there with cpu 7 already off) and calls PSCI CPU_OFF; startCPU waits for AFFINITY_INFO off, then CPU_ON;
  initCPU(false) only marks the CPU running (pe_init_fiq set the GIC CPU interface up again). sysctl
  kern.sweetpark: mask to park. Locked, A76s parked ~264 mA vs ~378 with all eight (both orders); cpu0 alone
  ~315 (one CPU at high clocks). The display-off thread call parks sweetparkoff (0xf0) after the panel sleeps
  and unparks before it wakes; screen on/off repeated, fine.
- Not tried: hardware scaling (coreycusick/ios-guacamole's QSEED3): our logical 1125x2436 is only x1.28 from the
  panel (theirs 828x1792), odd width split over two VIG pipes; a few mA at best. No tearing seen here.

## GPS (2026-11-29)

From coreycusick/ios-guacamole (branch ios27, MIT, Corey Cusick): userland/wland/gnss.c (unchanged) and
userland/jb/sweet-gnssfeed.m. Our qmi.h is identical to theirs.

- The modem announces QMI LOC (service 0x10) at 0:4e. wland's LOC client runs while /var/local/gnss.on exists
  (re-read every 10 s; words interval=MS, unlock, unlock=all) and writes each good fix to /var/local/gnss.fix.
- The engine was locked: GET_ENGINE_LOCK DD 0x3, DV 0x3 (own sessions and network-initiated); START failed with
  QMI error 0x2e, session status 7. "unlock" (own sessions only, 0x2) still failed; "unlock=all" (0x0, as the
  fork found) runs. The originals (dd=0x3 dv=0x3) are in /var/local/gnss.lock-orig; removing the word or the
  file makes wland write them back. Owner-approved 2026-11-29. This changes a modem setting.
- Cold start without a SIM or assistance: two session timeouts (status 3, ~4 min each) indoors, then fixes at
  944 m, 158-470 m near a window. sweet-gnssfeed (job com.sweet.gnssfeed, KeepAlive, /var/local/gnssfeed.out;
  com.apple.locationd.simulation) feeds each fresh fix to CLSimulationManager; 15 s without one ends the
  simulation (Wi-Fi location again).
- Settings has no Location Services row here, and locationd started with it off; apps had no authorization.
  userland/jb/locon (locon-ents.plist: the locationd entitlements Settings has; com.apple.locationd.preferences
  alone was not enough): `locon 1` turns Location Services on, `locon auth BUNDLE [4]` authorizes an app
  (4 while using). Both persist. Weather and Maps (com.apple.weather, com.apple.Maps) authorized: Maps finds the
  position; its map itself stays blank (VectorKit's Metal rendering, not looked at).
- Not taken: the fork's cellular stand-in (2714-line kernel diff for xnu-12377: "No SIM", the IMEI; no calls).

## From Project Relish (ex coreycusick/ios-guacamole), 2026-12-12

The fork moved to github.com/project-relish (MIT; xnu-12377, iOS 27 / macOS 27, mostly hotdogg now).
0179 takes four of its 2026-11-26/27 kernel changes, rewritten for our tree. Phone (ios-fast1/fast2,
2026-12-12): UFS at 54.3 s, GPU stage 1 done 56.4, RedwoodGPU published 57.4 (stages 2-10 in ~1 s), touch
mapped 56.4, SpringBoard exec 57.0, backboardd found RedwoodGPU "after 0 s" at 59.1, SSH ~45 s after
`fastboot boot` (the GPU used to start 60 s after UFS, plus ~40 s of checkpoint pauses). `reboot` over SSH
landed in fastboot ~9 s later. Power off and the debounce (no glitch lines yet) not yet seen.

- Fast start: GPU and touch start 2 s after the UFS probe (were 60 s / 45 s), checkpoints pause only
  with ufslogsecs. Theirs: menu to lock screen ~120 s -> 57 s. The GPU firmware comes from the ADT; the
  firmware-file listing is skipped while the root is not mounted. sweetgpudelay= / sweettouchdelay= override.
- Key debounce: a key change counts after two equal reads 20 ms apart; single-read differences are logged
  as `SWEET KEYS: glitch N ... ignored`. sweetkeydebounce=0: as before.
- GPU tables: redwood_gpu_mapped() cleaned every L3 ever made (32768 slots since 0148) after each 4 MB
  map piece; now a dirty bitmap. redwood_gpu_unmap() now cleans the entries it zeroes (they used to stay
  dirty in the CPU cache until a later map). Theirs: BoMap 3.8% -> 0.2% of backboardd.
- Power off / restart from iOS: PE_halt_restart was never set (iOS stopped at "MACH Reboot"). Now PSCI
  SYSTEM_OFF / SYSTEM_RESET (bsd/dev/sweet_rtc.c). Unlike the fork, power off first sets PS_HOLD to
  SHUTDOWN (0x85b=0, 0x85a=4, 0x85b=0x80, fixed values, as shim/charger.c), since ABL leaves warm reset.
  Restart goes to fastboot (PON spare 0x88f = 2<<1); sweetrestart=0 plain reset, sweethalt=0 off (sweetpower is the power census interval).
  sweet_spmi.c may now read/write only those three PON registers on SID 0.

0180, battery gauge (bsd/dev/sweet_gauge.c, adapted from Relish's, read only: no R_a table, which needs an
unseal): the chip at I2C 0x55 (QUP1 SE0, GPIO88/89 muxed to qup8) is a BQ27411 (DEVICE_TYPE 0x421). Phone
(ios-gauge2): full charge 2687 of 3940 mAh (68%), 34.8 C, gauge SOC 70% vs the FG's 75%, flags 0x108.
SweetBattery reads it every poll: Temperature from it (the FG's 0x4150 stand-in 25 C gone), MaxCapacity /
AppleRawMaxCapacity / NominalChargeCapacity = full charge, DesignCapacity 3940, CycleCount (0: the BQ27411
has no cycle command); percentage still the FG's. ioreg shows them; `sysctl kern.sweet_gauge` reads afresh.
- io_submap is 8 MB on arm and ml_io_map's mappings in it are permanent. ios-gauge1 panicked in GPU stage 10:
  "kmem_alloc(io_submap, 262144, 0x100021) failed with 3" (sweet_gpu.c re-mapped GPU/GMU/SMMU in every
  stage, ~3 MB, and the gauge added ~0.8 MB). 0180: sweet_gpu.c caches its mappings (gpu_io_map), the gauge
  maps from kernel_map (ml_io_map_unmappable, as /dev/pmem). New drivers: map once, or use kernel_map.

- Battery Health in Settings stayed empty: powerd (oslog) "Invalid battery serial number((null))" ->
  State -1, and "Failed to read battery weightedRa" (Apple's PowerManagement BatteryTimeRemaining.m). 0181:
  "Serial" = GUACAMOLE-BQ27411 (our label; powerd only uses it to notice a swap) and BatteryData WeightedRa +
  Ra00-Ra14 from the BQ27411's R_a table (read once at setup: unseal 0x8000 x2, data class 89 block 0, seal
  0x0020; sweetgaugera=0 skips it). Phone (ios-bh1): R_a 76 81 89 92 91 86 97 119 121 134 167 211 224 254 968,
  WeightedRa 122, powerd "State:0 MaxCapacity:104".
- 104, not 68: with CycleCount <= 20 and no stored value powerd takes a new battery (kInitialNominalCapacity-
  Percentage 104), stores it in /var/MobileSoftwareUpdate/Hardware/Battery/Library/Preferences/
  com.apple.batteryhealthdata.plist and only lowers it 1% per 5 cycles. The BQ27411 has no cycle counter,
  so it stays 104 until we have a real cycle count.

0182, /dev/pmem direct mapping (Relish's PMEM_MAP, MIT): ioctl PMEM_MAP {pa, size} maps unmanaged physical
memory into the caller as device memory (SweetPlatformExpert.cpp, IOMemoryDescriptor + createMappingInTask,
kIOMapInhibitCache); refused below 1 MB, for managed RAM and for the apps SMMU 0x15000000-0x151fffff
(hypervisor-trapped; a direct access crash-dumped Relish's phone). userland/wland/pmem.c (shared by wland,
adspd, btd): after pm_direct_on(), 2 MB windows mapped once, single base-register ldr/str; bulk >= 64 KB,
unaligned and refused ranges stay on pread/pwrite. Opt-in per boot: boot-arg sweetpmemdirect=1 (or
PMEM_DIRECT=1); only wland calls pm_direct_on (after WLFW + radio). Phone (ios-pmd1): wland mapped SMEM
0x86000000, its pool 0xe0000000, WLAN CE 0x18800000/0x18a00000, IPC 0x17c00000; wland 20% -> 2.9% CPU idle
(30 s, SSH on), 20 MB over SSH in 12.9 s (~1.55 MB/s; no earlier figure to compare). Old binary:
/var/local/bin/wland.pre0182. adspd and btd (each ~1.4-4%) not switched yet.

0183, Low Power Mode (after Relish's xnu12377-lowpower.diff, MIT): sysctl kern.sweet_lowpower; while on the CPU
governor (0171) takes no touch boost (CPU nor GPU) and aims at ~90 % busy (x1.11 instead of x1.25), and
SweetFramebuffer's SwapBegin lets a frame begin at most every 33.3 ms. userland/jb/sweet-lpm (job com.sweet.lpm,
KeepAlive, /var/local/lpm.out; added to the phone's launchd.plist with sweet-root-tweaks.py, old one
launchd.plist.pre-lpm) follows notify com.apple.system.lowpowermode (powerd's state) into the sysctl;
`sweet-lpm -q` prints both. Phone (ios-lpm1): Settings' switch reached the kernel; swaps 35/s with 72-82 gaps
under 17 ms per 5 s before, 20-25/s with 1-2 after; A76 averages while scrolling 1906/1749 -> 1672/1110 MHz
(one sample each, scrolling not controlled). Relish's QoS placement not taken: 0156 already puts every non-perf
thread (below user-initiated) on an idle A55 first.

0184, charger within 1 s (after Relish's xnu12377-charger-1s.diff, MIT): SweetBattery's timer runs every second and
reads only USBIN present (SMB5 0x1310 bit 4); a change runs the full poll at once and again 3 s later ("SWEET
BATTERY: charger attached/removed"), otherwise the full poll every 30 s as before (was: up to 30 s for the bolt).
Phone (ios-chg1): plug/unplug seen within the second, the bolt "almost at once".
- Heat right after a boot (ios-chg1, user: "very hot at idle"): battery 47-48 C at boot (charging at 2 A after
  several reboots), then for ~3 min after boot trustd 65 %, accessoryupdaterd 32 %, searchd, mobileassetd (iOS's
  post-boot work) with the A55s 40-50 % busy at 1.8 GHz. Five minutes in: A55s 7-12 %, clocks at the bottom rows,
  513-658 mA out, battery 43.8 -> 42.7 C in a minute. The gauge (0180) is what makes the battery temperature visible.

Still to take from there: direct pmem for adspd/btd,
their USB host notes (femto PHY left in charger detection, PIPE clock from UTMI, SMMU S1 bypass).

## Games: OpenGL ES on ANGLE (2026-12-12)

OpenGL ES apps get ANGLE (Google's GLES 1/2/3 on Vulkan, BSD) on our Turnip, without Metal or Apple's GL-on-Metal
renderer, as Project Relish does (their userland/gpu files, MIT, in userland/gpu/angle/; their eagl.c is newer than
userland/gpu/eagl.c, which backboardd's Mesa library keeps). Everything is in /usr/lib/angle/, backboardd untouched.
- ANGLE build (../angle-work, ~3 GB after trimming): depot_tools; `git clone --depth 1` angle at
  userland/gpu/angle/ANGLE_COMMIT; `python3 scripts/bootstrap.py; gclient sync --no-history --shallow`; delete
  third_party/{VK-GL-CTS,dawn,SwiftShader,llvm,catapult,rust-toolchain}, tools/{skia_goldctl,luci-go} (~9 GB);
  `git apply userland/gpu/angle/angle-ios-sweet.patch` (Turnip dlopened directly as libvulkan: SweetMetal2.bundle/
  libvulkan_freedreno.dylib or $ANGLE_VULKAN_LIBRARY, and no Khronos loader on iOS); args.gn from userland/gpu/angle;
  `buildtools/mac/gn gen out/ios; ninja -C out/ios libGLESv2 libEGL` (~3 min). Then userland/gpu/angle/build.sh.
- Phone: `DYLD_INSERT_LIBRARIES=/usr/lib/angle/libsweet-glapp.dylib /var/local/bin/glprobe -n`: "OpenGL ES 3.2
  (ANGLE 2.1.1)", renderer "ANGLE (Qualcomm, Vulkan 1.3.354 (Turnip Adreno (TM) 640 (0x06040001)))", read back
  255 128 64 255. Logs to /var/local/gl.log when it exists (writable by the app).
- Per app: `tools/angle-app.sh /path/NAME.app` (PHONE=addr) inserts /usr/lib/angle/libsweet-glapp.dylib, re-signs with
  the binary's own entitlements (or ENTS=), keeps EXECUTABLE.pre-angle; `--undo`. EXTRA_DYLIBS=/usr/lib/libsweet-
  skquiet.dylib answers an App Store receipt refresh as cancelled (Relish: Balatro crashed on the sign-in sheet).
- Relish's notes: a process with a Metal device cannot also open ANGLE's Vulkan device (GL games do not open Metal);
  frames are read back into the layer's IOSurface at each present (glReadPixels): correct, not zero-copy.

### Metal games (2026-12-12)

- An app gets a Metal device only when listed in /var/local/mtl2-clients ("MTL2[pid name]: not listed ... no Metal
  device" in /var/local/mtl2.log); without one Minecraft 1.26.52 threw and aborted at start. minecraftpe added
  (old list mtl2-clients.pre-mc).
- Then "MISSING NBCommandBuffer -blitCommandEncoderWithDescriptor:" (abort) and "-presentDrawable:" (CAMetalLayer
  apps). userland/metal2/NativeBridgeMetalFrontend.mm now has the descriptor forms of the blit and compute encoders
  (Relish's adrenometal-blitdesc, MIT) and presentDrawable: / atTime: / afterMinimumDuration:, presented from the
  completed handlers (after the GPU finished and the surfaces were flushed). Phone: Minecraft runs (185 % CPU).
  Bundle backup: /System/Library/Extensions/SweetMetal2.bundle.pre-blitdesc. Relish's iOS 16 frontend
  (relish-userland/ios/metal2) is ~1000 lines ahead of ours but needs three bridge functions ours lacks
  (nmb_render_set_{color,depth,stencil}_store_action).
- Landscape apps: black screen. backboardd asked for its portrait framebuffer surfaces (1125x2436, row 4608) as
  2436x1125 textures, refused ("RowPitch 4608 < 9744", ~7000 times a run). Now (Relish's 0196 rotatedSurfaceTexture,
  MIT) it gets a landscape texture of ours, and each command buffer that drew into it ends with a full-screen pass
  that turns it counter-clockwise into the surface (`touch /var/local/sweet-rotate-cw` / `sweet-norotate`, read when
  a shadow is made). The turning shader is userland/metal2/rotate.metal, precompiled into rotate_metallib.h (our
  device has no MSL source compiler; build.sh regenerates it when Xcode's Metal Toolchain is installed). Phone:
  "rotated framebuffer: turn N into surface 0x39c", Minecraft running (434 % CPU).
- Then the Mojang splash, then black: bgfx builds its vertex descriptors from MTLFunction.vertexAttributes, which we
  answered nil. The bridge (userland/metal2/bridge/NativeMetalObjects.rs) now has nmb_function_attribute_count/_at over
  metal2vulkan's Function::vertex_attributes / stage_input_attributes, and the frontend answers vertexAttributes /
  stageInputAttributes (Relish's adrenometal-vattr, MIT). Bridge rebuilt with tools/build-m2v-bridge.sh (old .a kept
  as libnative_metal_bridge.a.pre-vattr in ../metal-work).
- Still black. Bridge patch 0105 (userland/metal2/bridge/patches; Relish's bridge 0043, MIT): a vertex attribute the
  function reads and the descriptor lacks is left unfetched instead of refusing the pipeline (bgfx makes pipelines with
  an empty vertex descriptor; refused, every draw went undrawn; the refusal reached the app only, not our log).
- Minecraft's unified log: "(Metal) buffer is not a MTLBuffer." ~280/s. Found in Metal's __TEXT (exports -text, the
  string's neighbours): -[MTLRenderPassDescriptorInternal setVisibilityResultBuffer:] rejects our NBBuffer (no
  MTLBuffer conformance) and drops it, so occlusion-query passes had no buffer. The frontend now declares NBBuffer
  MTLBuffer (+ MTLBufferSPI) and NBTexture MTLTexture (class_addProtocol, as the device): 0 such lines after.
- Still black. Diagnostics: /var/local/mtl2-telemetry may now list process names (telemetry every 10 s for them too,
  backboardd always); the frontend logs drawable counts ("drawable #N ... shown/dropped") and the first 40 refusals of
  each process ("refused #N what: error"). Minecraft (2026-12-12 20:10): ~230 command buffers/s, each "rp5 dr0 bl1"
  (5 passes, 0 draws, 1 blit), every drawable shown (2436x1125 BGRA), no refusal at all, and with its shader cache
  removed still "T library n=0, pipeline n=0": it never makes a library or pipeline through us. So it is waiting before
  drawing (the Mojang splash was its blit). Open: which device call it makes instead (methods we do not override go to
  Apple's _MTLDevice and may return nil quietly).

### Minecraft draws (2026-12-13, metal2vulkan bridge)

Black with every frame shown: the frontend's diagnostics (64 points of each drawable's surface, "N/64 points not black";
telemetry D = draws) showed 0 draws and no pipeline. An opt-in trace (`touch /var/local/mtl2-trace-device`: every Apple
_MTLDevice method the frontend does not answer logs its selector once) found newLibraryWithSource:options:error: going to
Apple's implementation. Now (as Project Relish's iOS 16 frontend, MIT) the inherited call compiles with iOS's own compiler
service and the metallib it made (libraryDataContents) is reopened through the bridge; async forms of the pipeline and
library calls added. Then Minecraft recreated its render pipelines forever (~240/s, options 0x2 =
MTLPipelineOptionBufferTypeInfo): bgfx reads its uniforms from the pipeline reflection, which was nil. The bridge now
exports a function's reflection as text (nmb_library_reflection_text over metal2vulkan's FunctionReflection) and the
frontend builds MTLRenderPipelineReflection (vertex/fragment arguments and bindings, buffer struct members, arrays).
Result on the bridge: 12 pipelines, 118877 draws in the first window, drawables 59-64/64 lit with changing colours.
- User: the menu shows; creating a world hangs. Telemetry froze with 3 command buffers never completed; GPU "level 5
  busy 100%" from then on; nothing in the kernel log (no hang detection here). `TSAMPLE_ALL=1 tsample PID 1` (new mode:
  one stack of every thread with its name) showed metal2vulkan-queue-wait-0 in Turnip's IOKit fence wait and
  Minecraft's Rendering_Pool waiting on it: a GPU job that never ends, and the whole UI with it (SpringBoard watchdog
  samples). SIGABRT did not end the process (its own handler). Next: kernel GPU hang detection/recovery (Relish's
  xnu12377-gpu-recover2 is a reference) and which pipeline/pass hangs.
- 0185 (kernel): GPU hang report and recovery. A fence waiter that sees the done fence stand still with later jobs
  queued reports at 2 s (`SWEET GPU: HANG`: CP/IB1/IB2 position, status, SMMU, the jobs around it with pid and name)
  and at `sweetgpurecoverms` (default 3000, 0 = off; 500 with an SMMU fault latched) resets the GPU core and
  restarts the CP (msm a6xx_recover short of the power collapse; after Project Relish's 0176/0238, MIT): the stuck
  job and those behind it count as done. `sysctl kern.sweetgpurecover` counts. Phone: Minecraft's world hung the GPU
  6 times; every recovery ran on the first try (CP_ME_INIT, zap resume, CP_SET_SECURE_MODE(0)) and the game went on.
  The hang: a draw of Minecraft's (IB1 in its buffer, shader blocks busy, no SMMU fault: FSR 0x400 is only its
  format field).
- Frontend: a command buffer completed > 1.5 s after commit logs the pipelines it bound ("SLOW command buffer",
  pipelines tagged v<source hash>/f<source hash>) and saves their sources in the app's tmp/mtl2-hang/. First hang
  seen this way: only v2d59c5d6/fc32c01a6 was not also in the buffers queued behind it.
- Slow game: every Metal client had TU_DEBUG=sysmem (/var/local/mtl2-tu-debug, chosen for backboardd), so
  Minecraft's 3D passes rendered without GMEM: GPU 100 % at level 5, 122 ms mean commit to complete. Now
  /var/local/mtl2-tu-debug-<proc> wins when it exists (empty = Turnip's default autotune);
  /var/local/mtl2-tu-debug-minecraftpe is empty: 26-32 ms mean, 88 ms max, user: "стало плавнее".
- Render scale: /var/local/mtl2-scale-<proc> = S caps UIScreen scale/nativeScale at S in that process (SweetMetal2
  hooks them when the device opens, before the game sizes its layer); UIKit gives the layers contentsScale S, the game
  sizes its drawables from it and Core Animation scales the layer up. Every CAMetalLayer setDrawableSize is logged
  (first 8). Minecraft: 812x375 points, 2436x1125 at 3x -> 1624x750 at 2 (44 % of the pixels). In a world: 10-11 ms
  mean commit to complete (50 ms max), GPU 56-92 % busy; user: "стало намного плавнее". On the phone:
  /var/local/mtl2-scale-minecraftpe = 2 (delete it for full resolution; a game restart is enough).

### Apple Maps on Metal (2026-12-15)

Maps was added to /var/local/mtl2-clients (it had no Metal device, CPU paths). In turn:
- crashes of unrecognized selectors on our objects: -[NBRenderEncoder setDepthClipMode:] (now nmb_render_set_depth_clip_mode
  in the bridge and relish-metal) and -[NBLibrary newFunctionWithName:constantValues:pipelineLibrary:error:] (the plain
  form, no pipeline library to share; also the descriptor form with a completion handler);
- relish-metal answered nmb_fence_new with NULL (a stub) and every command buffer with a fence was refused: fences are
  now objects with nothing to do (relish-metal replays in commit order on one gallium context);
- black frames: VectorKit draws 4x MSAA and resolves into its drawable; the nmb ABI had no resolve target, so the
  drawable was never written. NmbPassAttachment now carries resolve_texture/level/slice/depth_plane/filter, the same
  layout as relish-metal's pass attachment (the dispatch copies them through);
- still black and flickering with right frames (sampled after the GPU: 64/64 points lit), while screenshots showed
  the map: CoreAnimation showed Maps' CAMetalLayer on a display layer of its own ("detached"): swaps of two layers,
  0 the drawable and 1 everything else, transparent over it (xnu 0186 logs them; `multi-layer swaps` in the 5 s
  line). SweetFramebuffer copies layers one over the other; Maps' drawables live in the GPU pool with no kernel
  mapping, so 0187's CPU alpha composition of two layers does not take them. QuartzCore's CA_DISABLE_DETACHED=1 in
  backboardd's environment keeps every layer in CoreAnimation's own composition: sweet-bbd (userland/bbd) now reads
  KEY=VALUE lines from /var/local/bbd-env. Multi-layer swaps 0, no flicker.
- slow (bridge, 4x MSAA at 1125x2436 in sysmem): /var/local/mtl2-tu-debug-Maps empty (GMEM) and
  /var/local/mtl2-scale-Maps = 2 (750x1624). User: smoother, picture right.
Not done: Maps on relish-metal shows the same frames but its GlowAlpha pipelines use framebuffer fetch, which
relish-metal's profile lacks (refused); Maps stays on the bridge.

## Files app

On My iPhone is FileProvider's LocalStorage domain on FPFS, which iOS 16
builds for APFS; our root is HFS. Four walls, each seen in the unified log:

1. fileproviderd keeps its FPFS library only on an eligible volume:
   -[FPDVolume isEligibleForFPFS:] (FileProviderDaemon) takes a statfs and
   wants f_fstypename "apfs" ("Non-eligible device /dev/ufsroot0: non-apfs"),
   so every domain stayed "url:(null) state:disabled" and Files listed
   nothing. userland/jb/fpfs.m (/var/local/lib/libsweet-fpfs.dylib) also
   accepts a local writable HFS volume; userland/jb/fpwrap.c
   (/var/local/bin/fpwrap) puts it in DYLD_INSERT_LIBRARIES and execs
   fileproviderd. The com.apple.FileProvider job's Program in
   /System/Library/xpc/launchd.plist is /var/local/bin/fpwrap (backup
   launchd.plist.pre-fpwrap; /var/local/fpwrap.off turns the library off).
2. The LocalStorage extension aborted: PlugInKit asks
   sandbox_container_path_for_pid (Sandbox op 4) and throws on failure
   ("plugin has invalid sandbox or container: error 2"). launchd spawns it
   with Sandbox spawn attributes, profile "plugin", empty container; pkd
   puts the data container in the launch overlay as HOME. 0160:
   sweet_sandbox_exec (called from exec_mach_imgact) keeps the container
   per pid (spawn attributes, else HOME under /private/var/mobile/
   Containers/), op 4 answers it.
3. FPFS marks a domain's storage as a sync root with APFS fsctls
   ("can't obtain VFSItem ... [25: Inappropriate ioctl]"). 0161 emulates
   _IOW/_IOR('J', 72) (set/get, xattr com.apple.sweet.syncroot) and
   _IOR('J', 74) (sync root id above an item) for HFS. The storage made
   before 0161 needed the mark once by hand (`xattr -w
   com.apple.sweet.syncroot 1 ".../File Provider Storage"`).
4. Directories could not be found by file id (a new folder vanished):
   fpfs_fgethandle asks fpfs_pkg_dirstat, _IOWR('J', 32, 40 bytes), and
   accepts only ENOTSUP as "not supported". 0161 answers ENOTSUP for that
   one fsctl on HFS. Not for every 'J' fsctl: launchd queries the root with
   one and panics the boot on ENOTSUP ("failed to query root device
   status: 45"); it wants ENOTTY.

0161 also logs, once per command, file system ioctls that end in ENOTTY or
ENOTSUP from the FileProvider processes ("SWEET IOCTL: ...").

- Safari downloads (fixed, xnu 0164). They never finished (2026-11-08):
  SafariServices "failed to import placeholder: NSCocoaError 256", zero-byte
  *.download placeholders left in File Provider Storage/Downloads.
  LocalStorageFileProvider issues the APFS-private _IOW('J', 2, u64) on the
  placeholder it creates in Downloads; ENOTTY on HFS failed the import. 0164
  takes it as done for regular files on HFS; downloads now land in Files.

## Jailbreak (rootless Procursus in /private/var/jb)

The bootstrap (iOS 16, suite 1900) is unpacked by userland/jb/jbstrap; sshd
runs as com.sweet.sshd. Nothing in the kernel is exploited: our AMFI stand-in
already gives what a jailbreak patches in. Measured 2026-11-14 with
probes over SSH: processes run with cs flags 0x26000001 (no CS_HARD/CS_KILL,
so pages patched after load still execute), task_for_pid(1) works for a
binary with task_for_pid-allow, and dyld takes DYLD_INSERT_LIBRARIES
everywhere (0121).

- Sileo installs through its suid helper Sileo.app/giveMeRoot, which only
  serves its parent if proc_pidpath(parent) equals
  realpath("/Applications/Sileo.app/Sileo"), a path built into it (2.5.1);
  ours is in /var/jb, so it stopped at "failed to retrieve Sileo app path"
  and apt never ran. On the root: a plain directory
  /Applications/Sileo.app with only `Sileo -> /private/var/jb/Applications/
  Sileo.app/Sileo` (no Info.plist, so LaunchServices sees no second Sileo).
- Repositories: the bootstrap brings only Procursus;
  /var/jb/etc/apt/sources.list.d/sileo.sources adds Havoc and Chariz.
- Tweaks (ElleKit 1.2): /var/jb/usr/libexec/ellekit/loader (rc.d
  ellekit-loader) writes pspawn.dylib into launchd with a remote thread;
  pspawn rebinds posix_spawn in launchd and xpcproxy (fishhook) and adds
  ellekit/libinjector.dylib to DYLD_INSERT_LIBRARIES of every new process,
  which loads /var/jb/usr/lib/TweakInject/*.dylib by their filter plists.
  Seen: VisibleIsland in SpringBoard, PreferenceLoader + libprefs in
  Settings. com.sweet.jbinit (sweet-root-tweaks.py --net) runs
  /var/jb/etc/rc.d/* once per boot; sweetnojb=1 skips it.
  /var/mobile/.ekenablelogging makes pspawn log to /var/jb/var/mobile/log.txt;
  /var/mobile/.eksafemode is ElleKit's safe mode. Processes started before the
  loader (backboardd, early daemons) get no tweaks; userland/jb/sbwrap.c
  gives SpringBoard libinjector itself either way.
- IPAs on the phone: TrollStore Lite (com.opa334.trollstorelite 2.1.1, Havoc;
  pulls ldid). Its trollstorehelper signs with ldid (entitlements kept) and
  installs into /var/containers/Bundle/Application/<uuid> (marker file
  _TrollStoreLite) as a regular app. 2026-11-14: decrypted Telegram 10.2.6
  installed in 9.5 s and launched with its widget extension. On the phone:
  an IPA downloaded in Safari (lands in Files, see Files app) or picked in
  Files -> share -> TrollStore Lite, or "Install from URL" in the app.
  Decrypted IPAs only (no FairPlay).

## Audio (recon, nothing built yet)

From the Android dumps (live.dtb, dmesg, i2c.txt, vendor_b, modem_b):

- Speakers: two NXP **TFA9874** smart amps (driver tfa98xx v6.5.3) on QUP
  SE4 I2C (`i2c@890000`, Android i2c-0), 0x34 right (reset GPIO 37) and
  0x35 left (reset GPIO 100). fsa4480 (USB-C audio switch) on the same bus
  at 0x42. Haptics: aw8697 on i2c-2 at 0x5a.
- Card `sm8150-tavil-snd-card` (WCD9340 on SLIMbus for headset/mics). The
  speakers are fed by **QUAT_MI2S_RX** (AFE port 0x1006), 2 channels,
  S24_LE (mixer_paths_tavil.xml "deep-buffer-playback quat_i2s",
  audio_platform_info: speaker backend QUAT_MI2S_RX, ACDB id 15);
  VI feedback off (QUAT_MI2S_RX_VI_FB_MUX = ZERO). Pins gpio137-142
  (qua_mi2s). OnePlus commented out the WSA speaker path.
- ADSP: APR over the GLINK channel `apr_audio_svc` on the lpass edge; audio
  buffers through apps SMMU SID 0x1b21 (mask 0xf, msm-audio-ion). Firmware
  modem_b `image/adsp.mdt` + b00-b14 (13 MB); `adspr.jsn` (root_pd) and
  `adspua.jsn` (msm/adsp/audio_pd provides avs/audio) for pd-mapper.
  Android also runs `adsprpcd audiopd` (fastrpc audio PD).
- Precedent: the sm8150-mainline Linux tree (map220v/sm8150-mainline) has
  APR q6core/q6afe/q6asm/q6adm on sm8150 without a protection-domain
  property, and Xiaomi Pad 5 (nabu, SM8150) plays through
  QUATERNARY_TDM_RX_0 to four CS35L41: same shape as ours.
- iOS side: UniXNU-sheng (BSD-2-Clause-Patent) has a working
  AudioServerPlugIn + kernel ring service (AudioReach DSP, SM8550); the DSP
  half does not apply to our APR ADSP. ios-port-marble (SM7475) and
  ios-sweet-grus (SM7150, APR, stopped at the audio PD) have no sound.
- Extracted files (not in git): ../dumps/vendor-audio/ (mixer paths,
  platform info, tfa98xx.cnt, acdbdata, adsp/).

Bring-up from userland (userland/adsp, over /dev/pmem like wland):

- `adspd` (firmware in /var/local/fw/adsp, lower-case names): PAS id 1,
  region 0x8be00000 + 0x1e00000, cx vote >= 385, AOP load_state adsp,
  SMP2P items 443 in / 429 out (IPC bit 10), GLINK on SMEM host 2 (IPC
  bit 8). Works: ready after 100 ms; the ADSP opens IPCRTR, apr_audio_svc,
  fastrpcglink-apps-dsp, apr_apps2, glink_ssr, LOOPBACK_CTL_LPASS; QRTR node
  5 asks our pd-mapper for "avs/audio" (adspr/adspua.jsn table); APR q6core:
  state 1 (ready), framework 2.9, services core 3, AFE 4 (0x260000), ASM 7,
  ADM 8, 9-0xd. No audio PD needed for these.
- `tfa`: GENI I2C on QUP wrapper 0 SE4 (GPIO51/52 mux 1; GCC vote 0x5200c
  bits 6/7/14, RCG 0x17608 DFS level 0 = XO), the touch driver's FIFO engine.
  Both amps answer: REV 0x0c74 (TFA9874, NXP "V1.14" settings), SYS_CTRL0
  0x0001 (powered down). `tfa init` = NXP tfa_dev_start for a part without
  CoolFlux (no CFE/SBSL/ACS fields): I2CR, key1/key2 unlock, the 0x0c74
  register set, the container's device items (56 with the "speaker"
  profile), MANSCONF=1, PWDN=0 -> MANSTATE 4, waiting for the I2S clock.
- AFE plan: QUAT_MI2S_RX (0x1006) on SD1 (rx-lines 2, GPIO140; SCK 137,
  WS 138), 48 kHz stereo 32-bit slots, Q6AFE clock QUAD_MI2S_IBIT (0x106)
  3.072 MHz via AFE_SVC_CMD_SET_PARAM (0x100f3) / AFE_MODULE_CLOCK_SET,
  AFE_PARAM_ID_I2S_CONFIG, DEVICE_START.
- A silent ADSP restart kills Wi-Fi: after a plain PAS shutdown and a new
  boot of the ADSP the modem went ERR-FATAL (wland.out) and the phone fell
  off the network (the kernel kept running). Linux tells the other
  processors over glink_ssr; we do not, so the ADSP boots once per phone
  boot. `adspd serve` keeps it (commands through the FIFO
  /var/local/adspd.cmd: afe on/off, status, pd PATH, open NAME RCID,
  aprch, apr SVC OPCODE WORDS, quit, stop); `quit` saves the GLINK/QRTR
  state (/var/local/adspd.state, .qrtr) so a new adspd adopts the running
  edge instead of restarting the ADSP. `stop` is graceful (force-stop,
  stop-ack, PAS shutdown).
- The audio services do not answer: AFE (clock set, even DEVICE_STOP), ASM
  and ADM never reply on apr_audio_svc (q6core does), though PDR (servreg
  notifier, QRTR 0x42 at 5:3) reports msm/adsp/audio_pd UP. apr_apps2
  (the ADSP's other APR channel, unused by Android's apr_tal_rpmsg) gives no
  intents. Android runs `adsprpcd audiopd`: FastRPC INIT_CREATE_STATIC of
  the audio PD with its remote heap; ios-sweet-grus stopped there too.
- FastRPC works (2026-11-13): every address the ADSP is given for the
  invoke buffer carries the session's context bank in bits 32+ (downstream
  adsprpc.c fastrpc_buf_alloc: phys += smmu.cb << 32, cb = iommus SID & 0xf;
  first ADSP session 0x1b23 -> cb 3). Bare physical addresses meant cb 0
  (stream 0x1b20, not set up): that was the crashdump on every invoke.
  With RPC_DSP() in adspd: `attach` -> 0, `audiopd` (CREATE_STATIC, remote
  heap 0xfd800000 physical, no hyp_assign: no remoteheap VMID in the DT)
  -> 0, PDR msm/adsp/audio_pd UP. AFE still does not answer (clock set).
- Next for AFE: Android's `adsprpcd audiopd` then registers as the default
  listener (quic/fastrpc adsp_default_listener.c, listener_android.c:
  remote_handle_open("adsp_default_listener"), register, then a loop of
  adsp_listener_next2 serving reverse calls: apps_std = file access,
  apps_mem = memory for the PD). Without it the PD's calls to the HLOS wait,
  most likely what keeps AFE/ASM/ADM down. Files it reads (vendor
  /vendor/lib/rfsa/adsp, /vendor/dsp) are not in ../dumps yet.
- AFE works, the speakers play (2026-11-13): adspd's APR header said
  message type 1, which is CMD_RSP (Linux soc/qcom/apr.h: EVENT 0, CMD_RSP
  1, SEQ_CMD 2, NSEQ_CMD 3). Our commands were taken for responses: those
  with their own RSP (q6core GET_STATE / GET_VERSIONS, AFE GET_PARAM_V2)
  answered, APR_BASIC_RSP_RESULT never came, so the clock set and every port
  command looked dead. With SEQ_CMD (2): `afe on` = QUAD_MI2S_IBIT 3.072 MHz,
  QUAT_MI2S_RX I2S config (SD1, stereo, 32-bit, 48 kHz), DEVICE_START, all
  status 0; `tfa init` then brings both TFA9874 to MANSTATE 9 (PLL locked,
  clocks stable, amp on). A DTMF tone from AFE's generator
  (`apr 4 0x10102 0x5dc 0 0x02b905c5 0x00012000 0x00001006`: 1500 ms,
  1477 + 697 Hz, gain 0x2000, one port 0x1006) is very loud: start lower.
  No audio PD, FastRPC or listener needed (mainline Linux uses none either).
- PCM plays from memory (2026-11-13), as q6asm/q6adm: ASM shared memory
  map of a 16 x 4 KiB ring at 0xfe800000 (-> mem handle), OPEN_WRITE_V3
  (session 1 stream 1, 16-bit PCM, null POPP), ADM DEVICE_OPEN_V5 on
  0x1006 (playback, NULL_COPP_TOPOLOGY, stereo 16-bit 48 kHz -> copp 0; the
  answer is { status, u16 copp_id, u16 reserved }), MATRIX_MAP_ROUTINGS_V5
  session 1 -> copp, MEDIA_FMT_UPDATE_V2, RUN_V2, then ASM_DATA_CMD_WRITE_V2
  per period, refilled on WRITE_DONE. adspd `tone MS` plays 440 Hz at
  amplitude 1000/32767: heard from the speakers.
- Audio buffer addresses carry the audio stream in bits 32+, as FastRPC's
  carry their context bank: msm_audio_ion.c smmu_sid_bits = (iommus 0x1b21
  & qcom,smmu-sid-mask 0xf) << 32 = 1 << 32 in the shared memory map and in
  every write. Without it the first map sent the SoC to crashdump.
- iOS plays through the speakers (2026-11-13). SweetCodec (48 kHz only now)
  converts the codec's WriteMix to 16-bit stereo with VirtualAudio's
  master x speaker volume / mute and appends it to /var/local/pcm.ring
  (userland/audio/sweetpcm.h, a file both map MAP_SHARED; adspd makes it
  0666). adspd `pcm on` keeps the ASM stream running on that ring: 4
  periods in flight (85 ms), silence while short, latency held near two
  periods (`pcm stats`: underruns, skips, wpos/rpos). `pcm_start` first
  closes what an earlier adspd left (ASM session, COPP 0, the ring's memory
  handle saved in /var/local/adspd.pcm): a second map of the same region
  fails (status 1).
- The speaker route needed no speaker protection: the routing settings give
  the speaker a closed-loop protection chain (clsp), which wants a "Speaker"
  device with a 4-channel telemetry input; without it activation failed
  ("Unable to find the speaker device", stream formats 'what') and the route
  fell back to Null_Device. The DSP chain factory (VirtualAudio 0x83a54)
  makes the default chain when RunTimeDefaults says
  RawModeDisablesSpeakerProcessing (0xd7920), cached in __bss 0x63f461
  (value) / 0x63f462 (computed): libsweet-vabt sets both. The speaker stream
  then gets the d22_speaker_general chain.
- At boot (2026-11-14): job com.sweet.adspd (tools/sweet-root-tweaks.py
  --net; added to the phone's launchd.plist by hand, the old one is
  /var/local/launchd.pre-adspd.plist) runs `adspd serve` with ADSPD_BOOT=30:
  stale edge / QRTR / ring handle state removed, 30 s for Wi-Fi, a fresh
  ADSP boot, then /var/local/adspd.boot (userland/adsp/adspd.boot: smmu,
  afe on, exec tfa init, pcm on). Daemons get a 6 MB jetsam limit and
  JetsamMemoryLimit in the job is not applied: the first boots killed adspd
  in the middle of the PAS load (JETSAM_REASON_MEMORY_PERPROCESSLIMIT).
  adspd raises its own limit (memorystatus_control
  SET_MEMLIMIT_PROPERTIES, 256 MB). A PAS boot left half done by such a
  kill took a second init_image fine.
- Next: the receiver, the microphones, the speaker's own volume curve.
- Tried (2026-11-13): adspd `listener` (remotectl open
  "adsp_default_listener" -> handle, register -> 0, adsp_listener init2 ->
  0, next2 held by the ADSP) works, but the audio PD makes no call in 30 s
  and AFE stays silent: not the listener. Every APR packet is logged and
  none comes from AFE; intents are queued on every channel. Vendor files
  (vendor_b and dsp_b mounted read-only in TWRP) are in
  ../dumps/vendor-adsp: dsp/adsp (AVS modules, map_AVS_SHARED_LIBS_855),
  rfsa/adsp, acdbdata, adsprpcd, libadsprpc.so.
- WoA (Project-Aloha/windows_oem_oneplus_qc8150, WOA-Project
  windows_silicon_qcom_hana) also runs the audio PD over FastRPC: SIDs
  0x1b23/24/25 (FastRPCADSPSidInfo) translated through context banks
  0x1b/0x1c/0x1f, AridBase 17 03 00 10/11/12, and ARPC depends on SCM0
  (most likely a hyp_assign of the remote heap). Our SMMU setup bypasses
  (identity), and we assign nothing: the likely reason for the crash.
  Audio waits on that.

## Bluetooth (userland/bt + xnu 0162: controller up, iOS stack running)

- Chip: the WCN3990-family BT core ("cherokee", persist.vendor.qcom.
  bluetooth.soc), EDL version: product 0xa, patch 0x6699, ROM 0x1001,
  SoC 0x40010224 = Cherokee 2.1.1. The QTI HAL picks files by SoC id:
  linux-firmware `qca/crbtfw21.tlv` + `qca/crnv21.bin` (in
  /var/local/fw/bt, not in git). After them: HCI/LMP 9 (5.0),
  manufacturer 0x1d, subversion 0x2be.
- UART: QUP wrapper 2 SE3 = qupv3_se13 at 0xc8c000 (UART fw 0x20b,
  oversampling 32), CTS gpio43, RTS 44 (pull-down), TX 45 (pull-up), RX 46,
  mux 1, east tile. GCC vote 0x52014 bit 7, CBCR 0x1e4d4, RCG 0x1e4d8 from
  GPLL0 main: 384/31250 = 7.3728 MHz (115200 = div 2, 2400 = div 96).
  Rails are WLAN's (pm8150 l7, pm8150l l2/l11), already on through wland.
- `SE_IRQ_EN` must stay 0: all ones (as Linux) routes the SE interrupt to
  the GIC, where XNU has no handler, and froze the whole SoC.
- A stuck RX command survives between processes and swallows everything
  (rx fifo status 0x30000000, s_irq 0x2 overrun): cancel is not enough,
  abort it (qcom_geni_serial stop_rx). Before that fix the controller
  seemed to ignore the power pulses every other run.
- Power: 0xC0 at 2400 baud without flow control (off), 0xFC at 115200 (on),
  then RTS/CTS on. btd waits 2 s / 1 s (Linux 10 ms / 100 ms) to be safe.
- Operating speed 3.2 Mbaud (hci_qca.c qca_set_speed for WCN3990): once the
  version answers at 115200, RTS held off and CTS ignored, EDL_SET_BAUDRATE
  (0xfc48, index 0x11), host RCG to 102.4 MHz (M/N 64/375, div 1), flow
  control back; the controller answers with vendor event 0xff at the new
  rate, then the version again. Two tries at 3.2 Mbaud (power cycle
  between), then 115200; /var/local/btd.slow forces 115200. One boot
  stalled TX (no CTS) on the first patch segment at 3.2 Mbaud, the run
  before and after did not: cause unknown. The stalled TX command survives
  the process ("uart: TX busy" for the next btd): btd cancels / aborts it
  (qcom_geni_serial stop_tx). com.sweet.btd has no KeepAlive: when btd
  exits, `launchctl kickstart system/com.sweet.btd`, then restart bluetoothd. At 115200 (~11 KB/s) A2DP AAC
  at 224 kbit/s broke up: bluetoothd "ANDP packet flushed: Audio Queue full".
- Firmware (btqca.c): the whole file in 243-byte EDL_PATCH_TLV_REQ (0x1e)
  segments of vendor command 0xfc00. The patch is download mode 3: no answer
  per segment, the last one ends with a Command Complete for opcode 0 and
  then the vendor event 0x04. The NVM is answered per segment. The NVM's
  HCI tag (17) gets the operating baud index (data[2]; the file already has
  0x11) and in-band sleep off
  (data[0] &= ~0x80), so no IBS wake bytes are needed.
- The controller sends its own log as ACL on handle 0x2edc (hci_qca
  QCA_DEBUG_HANDLE): the H4 reader skips ACL/SCO packets.
- `btd scan 15`: 301 LE advertising reports from 14 devices and 2 BR/EDR
  inquiry results. The BD address is the NVM placeholder 39:90:21:64:07:00;
  the phone's own address (Android keeps it in persist) is not set yet.
- iOS stack (bluetoothd), what it needs and what we give it:
  - Address: only from IOService `bluetooth` (or `marconi-bt`) ->
    IODeviceTree `local-mac-address`. `BT_DEVICE_ADDRESS` is parsed and then
    zeroed in the release build (and, when set, skips the device tree), so
    without the node: "No bluetooth on this device", exit 0, every 10 s.
    mkadt.py adds `/arm-io/bluetooth` with 02:53:57:45:45:02
    (mac-address-bluetooth0); btd writes the same address into the NVM.
  - Transport: `BT_HCI_TRANSPORT=TRANSPORT:DRIVER:ARG` (transports USB H4DS
    H4BC H4 H5 APPLEBT VIRT PCIE PCIESW, drivers USB POSIX APPLEBT VIRT PCIE
    PCIESW). The POSIX driver is not a tty: socket(PF_SYSTEM, SOCK_STREAM,
    SYSPROTO_CONTROL), CTLIOCGINFO by name (default Apple's Skywalk
    com.apple.uart.sk.bluetooth), getsockopt(TIOCGETA) / setsockopt(TIOCSETA)
    with a 72-byte termios, then the H4 stream. xnu 0162
    (bsd/dev/sweet_btctl.c, boot-arg `sweetbt=1`) registers
    `com.sweet.bt`, a relay: the client that sets option 0x5357 is the
    controller (btd serve), the others are hosts. bluetoothd gets
    `H4:POSIX:com.sweet.bt`.
  - Chip boot: bluetoothd asks the XPC service com.apple.BlueTool to
    RunBuiltinScript "boot" then "init" (kMsgArgs: script, btaddress).
    BlueTool knows Broadcom/Apple chips only (platform = hex ProductHash,
    override /etc/bluetool/<hash>.<seq>.script never found; then it waits
    for an AppleOLYHAL Wi-Fi vendor and times out). userland/bt/bluetoold
    answers every request with result 0; the com.apple.BlueTool job runs it.
  - HCI init (btd serve rewrites on the way):
    - Read Local Supported Commands: bluetoothd only sends listed commands;
      Write Default Erroneous Data Reporting (0x0c5b, octet 18 bit 3) is
      listed and its "unknown command" answered as done.
    - Vendor commands (OGF 0x3f) are Broadcom's (it takes the chip for
      BCM_4357 from the model) and never go to the Qualcomm firmware, whose
      own vendor range overlaps (0xfc00 = download). btd answers them:
      Unknown HCI Command plus 2 bytes, since replies parsed by
      _BCM_ByteStreamEventParser need >= 2 bytes or the command never
      completes (15 s, "timedout waiting for controller", restart). The
      "Olympic" multiplexer 0xfce2 (sub-command first: 0x15 ANTENNA_PREF_B,
      0x0d power statistics, ...) gets success, the sub-command echoed and
      34 zero bytes (0x0d asserts on a short reply, bcm_vsc.c:139).
    - LE Read Transmit Power (0x204a) is answered here as unknown: after it
      the controller refuses the legacy LE commands bluetoothd then uses
      (Set Scan Parameters, Read Advertising Channel Tx Power: 0x0c).
    - LE Set Scan / Advertising Parameters with a random own address go out
      as public: the random address is set with a Broadcom command.
  - Restarting btd under a running bluetoothd leaves the controller
    unconfigured (bluetoothd does not notice): restart bluetoothd after it.
- Audio (A2DP), with OnePlus Buds 4: pairing, ACL, AVRCP, AVDTP discover /
  get capabilities / set configuration (AAC) and open work. Right after the
  stream channel opens bluetoothd registers a Skywalk user pipe nexus (the
  audio path to mediaserverd's BTAudioHALPlugin): our MAC policy denied
  PRIV_SKYWALK_REGISTER_USER_PIPE (EPERM for non-root; root works),
  "Failed to alloc a nexus provider", SIGSEGV in os_channel_get_fd. xnu 0163
  grants the Skywalk privileges to processes whose main binary has the
  matching com.apple.private.skywalk.* entitlement, as iOS AMFI does.
- VirtualAudio.plugin is back in /Library/Audio/Plug-Ins/HAL (it had been
  moved to HAL.disabled for a mediaserverd crash with no audio device at
  all); mediaserverd stays up with it. BTAudioHALPlugin builds the
  "Unified Device" for the buds (ports -tacl A2DP, -tsco HFP), but
  VirtualAudio routes every category (RingtonePreview, MediaPlayback) to an
  aggregate over Null_Device: "Connection between ports Application
  Processor and <addr>-tacl not allowed due to property inclusion policy
  [dst: Require out of band speech input support]; [dst: Require wireless
  splitter not in use]", for the ringtone "Route change failed: nort". No
  AVDTP_Start follows. Next: where VirtualAudio gets that policy and the
  port properties. Video: see Video (planar IOSurfaces, 0165).
- Why no route: the rule is AND (Aggregate Connection Inclusion Policy,
  0xeb494), and "out of band speech input support" asks the A2DP port for
  an OOB speech input device UUID (Port_BluetoothA2DP vtable 0x62a2d8, slot
  +0x1c0 -> 0x404b9c; other ports answer no). AirPods have one, other
  headphones do not: on an iPhone ordinary playback reaches them from the
  codec's ports, and here the only source port is Application Processor.
  userland/jb/mswrap.c + vabt.c (mediaserverd through mswrap in
  launchd.plist, libsweet-vabt patching that slot for VirtualAudio LC_UUID
  3196333F-...-0146DC1177FB) remove the rejection, but the playback handler
  still builds AP -> Null_Device: with no persistent route from
  MediaExperience (picked endpoints empty) and no codec it never offers the
  A2DP port ("Redundant concrete route"). Next: make VirtualAudio see a
  codec device (DeviceFactory_Aspen sorts physical devices by transport
  type; Device_Codec_Aspen), likely a HAL plug-in of ours; the same is
  needed for the speakers.
- SweetCodec (userland/audio/sweetcodec.c + Info.plist, a HAL
  AudioServerPlugIn in /Library/Audio/Plug-Ins/HAL/SweetCodec.driver; built
  with the macOS SDK's CoreAudio headers, `-bundle`): a built-in device named
  and UID'd "Codec" (VirtualAudio's DeviceManager picks Device_Codec by that
  name, DeviceFactory 0x21ebc8). Device_Codec makes one port per HAL element
  with a mute/volume control: output element 4 -> Built-In Speaker (pspk),
  3 -> Receiver (prec), 1 + 'jack' -> wired headphones (phpw), input 0 ->
  mics. With it VirtualAudio lists pspk, pstp (speaker tap) and prec ports
  and mediaserverd stays up, but the playback route still ends on
  Null_Device (VirtualAudio's own device): pap -> pspk is a connection (it is
  culled only for ringer categories with the switch on silent), yet the
  playback handler never picks it. Likely missing: a separate "Speaker"
  device (the amp: Device_Speaker_Aspen, speaker protection / telemetry).
  /var/local/codec.trace makes the plug-in log every property query.
- Bluetooth playback works (2026-11-12, OnePlus Buds 4, AAC 224 kbit/s,
  volume works). What was still missing after the codec:
  - Every route of the default VAD needs a mandatory alternate VAD vhaw
    (Hawking, the audio-haptics device) on port types { phki, pnli }
    (RoutingManager.cpp 4383 "VAD is Mandatory"). Without a phki port the
    built routes AP -> pspk and AP -> phpB (A2DP) failed ("Recursion failed
    after skipping optional alternate VAD") and only AP -> Null_Device (no
    alternate VADs) was left. SweetCodec now also publishes a device named
    "Hawking" (input stream, volume + mute on input element 0):
    Device_Hawking_Aspen makes "Hawking Input" (phki) from it.
  - VirtualAudio's own trace says why each route fails: in
    com.apple.coreaudio (mobile, `prefs com.apple.coreaudio KEY str spew`)
    the keys traceroutingmanager, tracerouting, traceroutingutilities,
    traceportmanager, ... (one per va_* log scope; spew = 7) enable the
    level > 5 messages ("Attempting to build concrete route for abstract
    route ..."). Remove them afterwards (`prefs ... KEY del`): very chatty.
  - The product is iPhone10,3 (MGGetProductType 0x669eebc5 -> internal
    product 0x10; RoutingSettingsFactory_Aspen builds its database).
  - Never `cp` over a loaded signed file (the plug-in): the kernel keeps
    the old code signature on the vnode, the new pages fail it and the
    process loses CS_VALID (csops flags 0x26000000) without being killed.
    bluetoothd then refuses BTAudio.xpc ("unknown client pid", it allows
    clients by signing identifier) and BTAudioHALPlugin loops on
    "Connection interrupted". Install as a new inode (copy, then `mv`).
  - Choppy sound was the HCI UART (115200, see Operating speed above).
- State on the phone: SweetCodec.driver (Codec + Hawking) and
  VirtualAudio.plugin in /Library/Audio/Plug-Ins/HAL, mswrap with
  libsweet-vabt (OOB patch), btd at 3.2 Mbaud. Previous binaries:
  /var/local/SweetCodec.prev, /var/local/btd.prev.
- The built-in speaker route (AP -> pspk) is chosen and has volume, but
  SweetCodec drops the samples, and VirtualAudio's speaker protection DSP
  chain wants a separate "Speaker" device ("Unable to find the speaker
  device"). Real speaker output waits on the ADSP audio PD (see Audio).
- Result: bluetoothd stays up (STACK_READY), LE scanning delivers
  advertisements. Jobs (sweet-root-tweaks.py --net): com.sweet.btd,
  com.apple.BlueTool -> bluetoold, bluetoothd env. /var/local/btd.off
  keeps btd from starting; /var/local/btd.trace logs every command.

## USB (not working)

- sweet's USB device mode (xnu 0072-0081: DWC3, ep0, VBUS override,
  CDC-ECM ue0) relied on ABL leaving the USB30_PRIM GDSC and the USB clocks
  on. On guacamole `sweetusb=2` (image with USB=2, 2026-11-10) sends the SoC
  to crashdump right away: most likely an access to the unclocked block.
  Next: read GCC (USB30_PRIM GDSC, USB clock branches) from iOS with
  `peek`, then power and clock the block as Linux gcc-sm8150 / dwc3-qcom do,
  stage by stage behind boot-args with checkpoints, before touching DWC3.

## SWEETBOX file drop

`tools/sweet-mailbox.py pack out.img NAME SRC [NAME SRC ...]`, then in TWRP
`dd if=out.img of=/dev/block/by-name/rawdump bs=65536`; boot with
`sweetmailbox=1 sweetboxpart=rawdump`. The kernel extracts flat into
/private/var/tmp/ (no mkdir KPI) ~30 s after boot and stamps SWEETDNE.
sweet_ufs only talks to UFS LUN 0 (sda): rawdump/op2/userdata live there,
logdump does not. Reads/stamps take sweet_ufs_lock.

### Autorun

launchd here takes every system job from the cache
`/System/Library/xpc/launchd.plist` (launchd_cache_loader, unsigned because
of `launchd_unsecure_cache=1`; launchd's own strings: "system services must
be in cache"). Its bootstrap paths are all on the root volume, none under
/private/var, and the system has no `/bin/sh`. So autorun needs one change to
the root: a job in that cache, plus the program it runs. Both go in through
SWEETBOX instead of reflashing userdata:

- 0115: entries named `ROOT/<path>` are written to `/<path>` right after the
  root mounts (bsd_init, before launchd), with boot-arg `sweetboxroot=1`.
  A broken launchd.plist can be replaced the same way on the next boot.
- 0116: the kernel writes `/private/var/tmp/SWEETBOX.done` after extracting;
  `sweet-autorun` is in the default `sweetnull` list (its stdout -> log).
- 0118: the root pass empties SWEETBOX.done before launchd (whenever
  `sweetmailbox=1`), and sweet-autorun waits for it to be non-empty. There
  is no RTC: the clock starts at 0 every boot, so an mtime check took the
  last boot's marker for this boot's (GPU test run: autorun.sh not found,
  the box was extracted only afterwards).
- 0119: 0118 still did not empty it: the kernel's vnode_open() ignores
  O_TRUNC (vn_open_auth leaves it to the open syscall), so every box file
  written over a longer one kept the old tail. box_write_file truncates
  with vnode_setattr(va_data_size = 0), as kern_core.c does.
- `tools/sweet-root-tweaks.py` adds job `com.sweet.autorun`
  (`/usr/libexec/sweet-autorun`, RunAtLoad). `userland/autorun/sweet-autorun.c`
  waits for SWEETBOX.done of this boot (non-empty), renames autorun.sh to autorun.sh.ran
  and runs it line by line (no shell: words, quotes, `&`, builtins cd, sleep,
  export, echo, wait, exit). Output lines appear in the log as `SWEET RUN:`.
- The phone's launchd.plist is the IPSW one + the sweet-root-tweaks.py edits
  (checked byte for byte in ios16-root.img, offset 0x1e025f000), so it can be
  regenerated from the IPSW; keep `launchd.tweaked.plist` (without the job)
  as the rescue box.

One-time install:
```
userland/build.sh
python3 tools/sweet-root-tweaks.py --launchd-plist IPSW_OS/System/Library/xpc/launchd.plist launchd.plist
python3 tools/sweet-mailbox.py pack box.img \
  ROOT/System/Library/xpc/launchd.plist launchd.plist \
  ROOT/usr/libexec/sweet-autorun userland/out/sweet-autorun \
  autorun.sh autorun.sh
```
Boot with `sweetmailbox=1 sweetboxpart=rawdump sweetboxroot=1`. Later boxes
only carry autorun.sh and its files (no `sweetboxroot`).

First phone run (CI 40200983409): both ROOT/ files installed before
`exec launchd`, launchd took the new cache, sweet-autorun waited for
SWEETBOX.done and relayed `vm_stat` (`SWEET RUN: [vm_stat] ...`). To update
only the helper: a box with `ROOT/usr/libexec/sweet-autorun` and
`sweetboxroot=1` again.

## Next

1. Done: autorun works on the phone (CI 40200983409, see Autorun).
2. Done. G2b: 0117 adds iokit/Kernel/arm/RedwoodGPU.cpp from topaz 0901 (the msm
   DRM interface as a user client; HackiOS origin, APSL 2.0, attribution kept
   in its header). Changes: buffers from 36-bit RAM, not contiguous (this
   kernel's RAM is all above 4 GiB; topaz asked for < 4 GiB); SweetSurface
   paths (surfaceBuffer, seed/drawn in submit, topaz_surface_drawn) off with
   REDWOOD_SURFACES 0, needed for G4 (our SweetSurface has no `drawn`).
   `userland/gputest/redwood-gpu-test.c`: GET_PARAM, GEM_NEW, map, IB with
   CP_MEM_WRITE of 0x5eed0640, SUBMIT, WAIT_FENCE, prints "result: ... OK".
   Run it from autorun.sh with sweetgpu=11. Works on the phone (see table);
   the service appears ~70 s after the test starts (GPU stages begin 60 s
   after the kernel), the test waits for it.
3. Done. G3: Mesa freedreno for Darwin, offscreen triangle. `userland/mesa/`:
   topaz's Mesa patches and redwood-drm (HackiOS, MIT, README.md), our
   `mk-mesa.sh` (Mesa 25.0.7, freedreno + softpipe, OSMesa; needs Homebrew
   bison 3 for the ir3 parser). Mesa knows A640 as GPUId(640) (chip id
   0x060400ff matches 0x06040001); the msm version 1.7 we report selects the
   softpin path (no relocs), which RedwoodGPU requires.
   `userland/gputest/osmesa-triangle.c`: red triangle on blue, 128x128,
   checks pixels, prints the picture as text; softpipe first
   (OSMESA_SOFTWARE=1), then freedreno. Done: works on the phone (table).
   libOSMesa's install name is /private/var/tmp/libOSMesa.8.dylib: dyld
   refused `@executable_path` ("security policy does not allow @ path
   expansion"); our built-in AMFI does not answer dyld's policy query
   (topaz 0902 does). Fixed by 0121, see below.
4. G4 prerequisite done: xnu 0121, our MAC policy is named "AMFI" and
   answers dyld's amfi_check_dyld_policy_self (__sandbox_ms("AMFI", 90,
   {in, *out}), checked in the IPSW's dyld) with all AMFI_DYLD_OUTPUT_*
   flags but a custom shared cache. Phone (CI 40236282664): Mesa loads via
   @executable_path, DYLD_INSERT_LIBRARIES runs our constructor in vm_stat
   ("SWEET INSERT"), DYLD_PRINT_LIBRARIES lists the images. Other AMFI ops
   return ENOSYS (topaz answers 0: ExtensionKit/PosterBoard need that).
   G4 step 1 works (phone: "|backboardd| SWEET BBD: library loaded into pid
   57 (uid 501)", lock screen and touch as before): com.apple.backboardd runs
   /usr/libexec/sweet-bbd (userland/bbd), which puts
   /usr/lib/libsweet-bbd.dylib into DYLD_INSERT_LIBRARIES and execs the
   real backboardd (same pid and Mach services). Boot-arg sweetbbd=0 leaves
   the library out. Installed with a ROOT/ box; rescue box = the previous
   launchd.plist.
   G4 step 2: eagl_slots.txt (HackiOS, read off iOS 16.5 OpenGLES) checked
   against our 16.7.16 OpenGLES from the IPSW's dyld cache
   (tools/check-eagl-slots.py, dsc_extractor.bundle from Xcode): all 457
   names at the same offsets. The functions jump through [ctx + slot + 0x20],
   ctx = [TPIDRRO_EL0 + 0xf0].
   G4 step 3 (written, not yet run): userland/gpu (eagl.c, gl_osmesa.c,
   mkeagl.py; README.md for origin and MIT notices) -> /usr/lib/libsweet-gl
   .dylib on /usr/lib/libOSMesa.8.dylib (@rpath). libsweet-bbd waits in its
   constructor (before backboardd's main) for RedwoodGPU, up to sweetglwait
   (120 s), then dlopens it; sweetgl=0 keeps the software renderer.
   First run (gl1): no GL, because stage 10 failed for the first time (IB
   ran, fence read as 0 for 500 ms) and RedwoodGPU was not published; boot
   stalled 180 s in backboardd. Cause: the zeroed fence/scratch were never
   flushed before the submit and the poll did not invalidate the fence page
   (cached stale 0); the backend start had the same order bug. 0122 fixes
   both.
   Second run (gl2, 0122): stage 10 ok, RedwoodGPU after 94 s, libsweet-gl
   loaded, CoreAnimation made an OpenGL ES 3.2 context on FD640 (7/7
   EAGLContext methods ours, first shaders compiled). Then: the screen
   surface is 'b3a8' (2 planes, 10-bit wide colour), which eagl.c cannot
   attach ("not done", glDrawElements 0x506), and backboardd crashed 108
   times (SIGSEGV at 0x30): render_contents_background -> wrap_buffer ->
   iosurface_get_edr_factor -> IOSurfaceClientGetBulkAttachments reads the
   state page at client+0x70 = 0. CoreAnimation had wrapped an image with
   IOSurfaceWrapClientImage (IOSurfaceRoot selector 6), our default case
   answered success with a zeroed lock result. 0123 (topaz 0131) refuses
   such calls.
   Third run (gl3, 0123): no more crashes, CoreAnimation renders frames
   through Mesa (136 GL calls, 4 draws in frame 1) but "none into an
   IOSurface that is known here": the screen surface is 'b3a8', which
   eagl.c cannot attach, so the screen stayed black. 0124: SweetSurface
   makes 'w30r', 'l10r', 'w30R' and 'b3a8' one-plane BGRA (from topaz 0900 /
   HackiOS); sweetsurf10=1 keeps them. The display path already copies
   plane 0 as 4-byte BGRA.
   Fourth run (gl4, 0124): first UI drawn by the Adreno 640 (lock screen,
   home screen, touch), no crashes. Three faults: (1) frames take 166-195
   ms, ~155-160 of them copying the 11 MB frame out of the GPU's texture
   into the screen surface ("a copy"), plus a 10.8 MB texture refilled from
   an IOSurface each frame -> zero-copy (REDWOOD_SURFACES) next; (2) app
   icons missing: CoreAnimation wraps images with IOSurfaceWrapClientImage,
   refused since 0123 -> 0125 implements selectors 6/7 (topaz 0132);
   (3) red lock screen: the vibrantColorMatrix filter's numbers never
   reach eagl.c -> libsweet-bbd hooks GLESContext function_supported /
   function_uniform (vtable 0x1d5b2f6e8 +0x10 +0x378/+0x388, checked in our
   cache; scheme from HackiOS inject.c); sweetglfn=0 turns that off.
   gl5-gl9: red veil gone (hooks on); icons still missing. Traced: each icon
   is drawn from a 180x180 surface with no pixel format that backboardd
   makes for a CoreAnimation deferred image slot
   (DeferredImageSlotIOSurface::realize_buffer); GLESContext::
   attach_surface_texture gives it to -texImageIOSurface: all zero. Only
   backboardd touches it (sweetsurflog, 0126): create, lock for writing,
   unlock (seed 1), then eagl.c reads zeros. 0127 counts the bytes set at
   each event to tell "nothing was written" from "eagl.c reads elsewhere".
   gl10: nothing written (0 bytes after the write lock); without GL no such
   surfaces exist. gl12 (0128, user stack at the lock trap): the lock and
   unlock come from CA::Render::Image::retain_iosurface(). For an image whose
   CA format has an IOSurface pixel format it calls IOSurfaceWrapClientImage
   (selector 6, 0125); for one without (the icons) it calls IOSurfaceCreate
   with "IOSurfaceAddress" = the image's data in backboardd, then only locks
   and unlocks. SweetSurface ignored that key and made fresh zeroed memory.
   0129 wraps the caller's memory at IOSurfaceAddress instead.
   gl13 (first local kernel): "not wired": the image data is mapped
   read-only in backboardd. 0130 wires such ranges for reading only and maps
   the surface read-only. gl14: app icons are back.
   Lags: 0131 turns on REDWOOD_SURFACES (IOSurface memory as GPU buffers,
   eagl.c's "drawn in place" instead of a CPU copy of every frame), adds
   SweetSurface::drawn, and the display invalidates its cache of a surface
   the GPU drew before showing it.
   gl15 (0131): frames "1 in place, 0 copied", visibly smoother; ~22 frames
   a second with sweetfb_hz=30 (the panel is refreshed every 2nd vsync, by
   a CPU nearest-neighbour scale 1125x2436 -> 1440x3120). Settings' small
   icons sliced: surfaceBuffer() ignored wrapDelta (0132 fixes). Screen-off
   went frame by frame: the fade read back write-combined panel memory
   (0132: one black fill). 0132 also logs the cost of showing a frame
   every 300 frames, to decide between sweetfb_hz=60 and moving the
   scaling to the display hardware.
   G4: EAGL shim + backboardd hook (topaz, iOS 16), surfaces, presentation.
   Later: Metal via ry-diffusion/Chlorophyll (MIT; A630 = closest sibling).
   Bergamota has no licence file: use its notes, ask before copying code.

References used for structure (no code copied): Linux msm a6xx driver,
mxtpasontop/ios-sweet `gpu` branch (A618 on SM7150), Bergamota
`docs/GPU_A630_BRINGUP.md`, MakrSas/ios-topaz (IOAcceleratorES, GPU userland).
