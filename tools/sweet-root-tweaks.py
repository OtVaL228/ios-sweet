#!/usr/bin/env python3
"""Apply the SWEET bring-up changes to an iOS root made by tools/mkiosroot.sh.

  sudo sweet-root-tweaks.py MOUNTED_ROOT
  sweet-root-tweaks.py --launchd-plist IN OUT [--net]

The second form only applies the launchd.plist changes to a copy of the file
(IN: /System/Library/xpc/launchd.plist from the IPSW or the phone), for
installing it through SWEETBOX as ROOT/System/Library/xpc/launchd.plist
(docs/guacamole.md, "Autorun").

MOUNTED_ROOT is the HFS+ image mounted read-write (Linux: run
`fsck.hfsplus -fy` on the image, then `mount -t hfsplus -o loop,force`).
Run as root (it writes root/mobile owned files). Idempotent. This is what
turned the plain mkiosroot.sh output into the images that reach the home
screen (image versions v8-v14 in NOTES.md):

  launchd.plist   _PanicOnCrash -> _PanicOnCrasX (a crashing daemon must not
                  panic the system); CommCenter jobs removed (no baseband: it
                  crash-loops and Setup blocks on its CoreTelephony XPC);
                  com.apple.fairplayd.H2 removed (no FairPlay kext: it exits
                  and KeepAlive restarts it, while Photos' checkpointd, passd
                  and Settings wait forever for its replies; with the job gone
                  their lookups fail at once);
                  job com.sweet.autorun runs /usr/libexec/sweet-autorun
                  (userland/autorun) at boot; com.apple.backboardd runs
                  /usr/libexec/sweet-bbd (userland/bbd), which execs the real
                  backboardd with our library in DYLD_INSERT_LIBRARIES;
                  guacamole: com.sweet.wland (Wi-Fi, /var/local/bin/wland up 0)
                  com.sweet.btd (Bluetooth, /var/local/bin/btd serve; bluetoothd
                  gets BT_HCI_TRANSPORT=H4:POSIX:com.sweet.bt, com.apple.BlueTool
                  runs /var/local/bin/bluetoold), com.sweet.adspd (speaker audio:
                  /var/local/bin/adspd serve with ADSPD_BOOT and /var/local/adspd.boot)
                  com.sweet.gnssfeed (GPS: the modem's fixes from wland into locationd)
                  com.sweet.lpm (Low Power Mode into kern.sweet_lowpower, xnu 0183)
                  com.sweet.sshd (the rootless Procursus bootstrap's sshd in
                  /var/jb) and com.sweet.jbinit (/var/jb/etc/rc.d: ElleKit's
                  loader, tweaks; boot-arg sweetnojb=1 skips it), all RunAtLoad,
                  so Wi-Fi, SSH and tweaks come up on every boot without a
                  SWEETBOX autorun.sh
  containers      /private/var/containers/{Bundle,Data/System,Shared/SystemGroup,Temp}
                  (on iOS they live on the data volume)
  migration       LastSystemVersion so DataMigration does not run for an hour
                  on every boot
  audio           VirtualAudio HAL plug-in disabled (mediaserverd crash)
  MediaToolbox    StartRecorderServer=false (camera filter prewarm calls a
                  NULL OpenGL function without a GPU -> mediaserverd crash loop)
  SpringBoard     BKNoWatchdogs (one slow CPU path, no scene-create watchdog
                  kills), no cloud-configuration UI
  Setup           skipped: SetupDone, SetupFinishedAllSteps, SetupVersion 11,
                  mini-buddy flags off
  activation      mobileactivationd data ark seeded; the actual Activated state
                  comes from its Hactivation branch, selected by the /chosen
                  security-status properties in tools/mkadt.py
"""
import glob, os, plistlib, shutil, sys

BUILD, VERSION = '20H392', '16.7.16'
MOBILE = 501


def load(path):
    with open(path, 'rb') as f:
        return plistlib.load(f)


def save(path, data, uid, gid, mode, fmt=plistlib.FMT_BINARY):
    with open(path, 'wb') as f:
        plistlib.dump(data, f, fmt=fmt)
    os.chown(path, uid, gid)
    os.chmod(path, mode)


def merge_pref(root, name, values):
    """Merge keys into /var/mobile/Library/Preferences/NAME.plist (mobile, 0600)."""
    path = os.path.join(root, 'private/var/mobile/Library/Preferences', name + '.plist')
    data = load(path) if os.path.exists(path) else {}
    data.update(values)
    save(path, data, MOBILE, MOBILE, 0o600)
    print('pref', name, sorted(values))


AUTORUN_KEY = '/System/Library/LaunchDaemons/com.sweet.autorun.plist'
AUTORUN_JOB = {
    'Label': 'com.sweet.autorun',
    'ProgramArguments': ['/usr/libexec/sweet-autorun'],
    'RunAtLoad': True,
    'POSIXSpawnType': 'Interactive',
}


# guacamole: Wi-Fi (userland/wland, copied to /var/local/bin) and SSH (Procursus bootstrap in
# /var/jb) at every boot. wland keeps itself running ("up 0"); sshd is restarted if it exits.
NET_JOBS = {
    '/System/Library/LaunchDaemons/com.sweet.wland.plist': {
        'Label': 'com.sweet.wland',
        'ProgramArguments': ['/var/local/bin/wland', 'up', '0'],
        'RunAtLoad': True,
        'POSIXSpawnType': 'Interactive',
        'StandardOutPath': '/var/local/wland.out',
        'StandardErrorPath': '/var/local/wland.out',
    },
    # Bluetooth (userland/bt): btd powers the controller, loads its firmware from /var/local/fw/bt and
    # serves it to bluetoothd through the kernel control com.sweet.bt (xnu 0162, boot-arg sweetbt=1);
    # it retries until wland has the rails up.
    '/System/Library/LaunchDaemons/com.sweet.btd.plist': {
        'Label': 'com.sweet.btd',
        'ProgramArguments': ['/var/local/bin/btd', 'serve'],
        'RunAtLoad': True,
        'POSIXSpawnType': 'Interactive',
        'StandardOutPath': '/var/local/btd.out',
        'StandardErrorPath': '/var/local/btd.out',
    },
    # Speaker audio (userland/adsp): adspd boots the ADSP once per phone boot (a restart takes the modem
    # and Wi-Fi down), after ADSPD_BOOT seconds, then runs /var/local/adspd.boot (userland/adsp/adspd.boot:
    # AFE port, amps, the ASM stream on SweetCodec's ring) and keeps serving. No KeepAlive, for that reason.
    '/System/Library/LaunchDaemons/com.sweet.adspd.plist': {
        'Label': 'com.sweet.adspd',
        'ProgramArguments': ['/var/local/bin/adspd', 'serve'],
        'EnvironmentVariables': {'ADSPD_BOOT': '30'},
        # the default daemon limit (6 MB) jetsams adspd while it loads the 13 MB ADSP firmware; launchd
        # does not apply this for our job (still 6 MB), adspd raises its own limit (memorystatus_control)
        'JetsamProperties': {'JetsamMemoryLimit': 128},
        'RunAtLoad': True,
        'POSIXSpawnType': 'Interactive',
        'StandardOutPath': '/var/local/adspd.out',
        'StandardErrorPath': '/var/local/adspd.out',
    },
    # GPS (2026-11-29): wland's GNSS client (userland/wland/gnss.c, while /var/local/gnss.on exists) writes the
    # modem's fixes to /var/local/gnss.fix; sweet-gnssfeed (userland/jb) hands them to locationd's simulation
    # interface. KeepAlive: it only exits on a signal.
    '/System/Library/LaunchDaemons/com.sweet.gnssfeed.plist': {
        'Label': 'com.sweet.gnssfeed',
        'ProgramArguments': ['/var/local/bin/sweet-gnssfeed'],
        'RunAtLoad': True,
        'KeepAlive': True,
        'POSIXSpawnType': 'Interactive',
        'StandardOutPath': '/var/local/gnssfeed.out',
        'StandardErrorPath': '/var/local/gnssfeed.out',
    },
    # Low Power Mode (2026-12-12, xnu 0183): sweet-lpm (userland/jb) mirrors iOS's setting into
    # kern.sweet_lowpower (no touch boost, ~90 % busy target, UI paced to ~30 fps). KeepAlive.
    '/System/Library/LaunchDaemons/com.sweet.lpm.plist': {
        'Label': 'com.sweet.lpm',
        'ProgramArguments': ['/var/local/bin/sweet-lpm'],
        'RunAtLoad': True,
        'KeepAlive': True,
        'POSIXSpawnType': 'Interactive',
        'StandardOutPath': '/var/local/lpm.out',
        'StandardErrorPath': '/var/local/lpm.out',
    },
    '/System/Library/LaunchDaemons/com.sweet.sshd.plist': {
        'Label': 'com.sweet.sshd',
        'ProgramArguments': ['/var/jb/usr/sbin/sshd', '-D'],
        'RunAtLoad': True,
        'KeepAlive': True,
        'POSIXSpawnType': 'Interactive',
    },
    # Tweaks: the bootstrap's /var/jb/etc/rc.d scripts, once per boot, as a rootless jailbreak runs them.
    # ElleKit's is its loader: it puts pspawn.dylib into launchd (task_for_pid(1), a remote thread), which
    # adds libinjector.dylib to DYLD_INSERT_LIBRARIES of everything launchd and xpcproxy spawn from then on
    # (xnu 0121 lets dyld take it). Boot-arg sweetnojb=1 skips them.
    '/System/Library/LaunchDaemons/com.sweet.jbinit.plist': {
        'Label': 'com.sweet.jbinit',
        'ProgramArguments': ['/var/jb/bin/sh', '-c',
                             'case " $(/var/jb/usr/sbin/sysctl -n kern.bootargs) " in *" sweetnojb=1 "*) exit 0;; esac; '
                             'for f in /var/jb/etc/rc.d/*; do [ -x "$f" ] && "$f"; done; exit 0'],
        'RunAtLoad': True,
        'POSIXSpawnType': 'Interactive',
        'StandardOutPath': '/var/local/jbinit.out',
        'StandardErrorPath': '/var/local/jbinit.out',
    },
}

# bluetoothd: H4 over its "POSIX" driver, which is a kernel control socket (PF_SYSTEM) by name, not a tty:
# com.sweet.bt relays it to btd. The address comes from the ADT bluetooth node (tools/mkadt.py). BlueTool
# (Broadcom/Apple chip scripts; nothing for our ProductHash) is replaced by userland/bt/bluetoold, which
# answers bluetoothd's RunBuiltinScript requests ("boot", "init") with result 0.
BLUETOOTHD_ENV = {'BT_HCI_TRANSPORT': 'H4:POSIX:com.sweet.bt'}
BLUETOOL_STANDIN = ['/var/local/bin/bluetoold']

BBD_WRAPPER = '/usr/libexec/sweet-bbd'
REMOVED_JOBS = ('com.apple.CommCenter', 'com.apple.fairplayd.H2')


def launchd(root):
    path = os.path.join(root, 'System/Library/xpc/launchd.plist')
    launchd_plist(path, path)


def launchd_plist(src, dst):
    """launchd.plist edits; dst keeps src's owner and mode if it exists."""
    st = os.stat(dst if os.path.exists(dst) else src)
    plist = load(src)
    jobs = plist['LaunchDaemons']
    renamed = 0
    for job in jobs.values():
        if '_PanicOnCrash' in job:
            job['_PanicOnCrasX'] = job.pop('_PanicOnCrash')
            renamed += 1
    removed = [k for k, j in jobs.items() if j.get('Label') in REMOVED_JOBS]
    for k in removed:
        del jobs[k]
    jobs[AUTORUN_KEY] = dict(AUTORUN_JOB)
    if '--net' in sys.argv:
        for k, j in NET_JOBS.items():
            jobs[k] = dict(j)
        for job in jobs.values():
            if job.get('Label') == 'com.apple.bluetoothd':
                job.setdefault('EnvironmentVariables', {}).update(BLUETOOTHD_ENV)
            if job.get('Label') == 'com.apple.BlueTool':
                job['ProgramArguments'] = list(BLUETOOL_STANDIN)
    for job in jobs.values():
        if job.get('Label') == 'com.apple.backboardd':
            job['ProgramArguments'] = [BBD_WRAPPER]
    save(dst, plist, st.st_uid, st.st_gid, st.st_mode & 0o7777)
    print(f'launchd.plist: {renamed} _PanicOnCrash renamed, {len(removed)} jobs removed ({", ".join(REMOVED_JOBS)}), '
          f'{AUTORUN_JOB["Label"]} added, backboardd via {BBD_WRAPPER}')


def containers(root):
    base = os.path.join(root, 'private/var/containers')
    for sub, uid in (('Bundle', 33), ('Data/System', 0), ('Shared/SystemGroup', 0), ('Temp', 0)):
        d = os.path.join(base, sub)
        if not os.path.isdir(d):
            os.makedirs(d)
            os.chown(d, uid, uid)
            os.chmod(d, 0o755)
            print('mkdir', d)


def find_container(root, kind, identifier):
    for meta in glob.glob(os.path.join(root, 'private/var/containers', kind, '*',
                                       '.com.apple.mobile_container_manager.metadata.plist')):
        if load(meta).get('MCMMetadataIdentifier') == identifier:
            return os.path.dirname(meta)
    return None


def activation(root):
    c = find_container(root, 'Data/System', 'com.apple.mobileactivationd')
    if c is None:
        print('warning: no mobileactivationd system container in the image; skipped data ark')
        return
    d = os.path.join(c, 'Library/internal')
    os.makedirs(d, exist_ok=True)
    os.chown(d, MOBILE, MOBILE)
    os.chmod(d, 0o755)
    save(os.path.join(d, 'data_ark.plist'), {
        '-ActivationState': 'Activated', '-BrickState': False,
        '-BuildVersion': BUILD, '-ProductVersion': VERSION,
        '-DataMigrationCompleted': True, '-PreSydroDataMigrationCompleted': True,
    }, MOBILE, MOBILE, 0o600)
    print('data ark', d)


def audio(root):
    src = os.path.join(root, 'Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin')
    dst_dir = os.path.join(root, 'Library/Audio/Plug-Ins/HAL.disabled')
    if os.path.exists(src):
        os.makedirs(dst_dir, exist_ok=True)
        shutil.move(src, dst_dir)
        print('VirtualAudio.plugin disabled')
    for conf in glob.glob(os.path.join(root, 'System/Library/Frameworks/MediaToolbox.framework/*/SubServerConfiguration.plist')):
        st = os.stat(conf)
        data = load(conf)
        data['StartRecorderServer'] = False
        save(conf, data, st.st_uid, st.st_gid, st.st_mode & 0o7777, plistlib.FMT_XML)
        print('StartRecorderServer off', os.path.relpath(conf, root))


def main():
    if len(sys.argv) in (4, 5) and sys.argv[1] == '--launchd-plist':
        launchd_plist(sys.argv[2], sys.argv[3])
        return
    if len(sys.argv) != 2 or not os.path.isdir(os.path.join(sys.argv[1], 'System/Library/xpc')):
        sys.exit(__doc__)
    root = sys.argv[1]
    launchd(root)
    containers(root)
    activation(root)
    audio(root)
    merge_pref(root, 'com.apple.migration', {
        'LastSystemVersion': BUILD,
        'DMUserDataDisposition': {'SyntheticDidUpgrade': False, 'buildVersion': BUILD}})
    merge_pref(root, 'com.apple.springboard', {
        'BKNoWatchdogs': True,
        'FBLaunchWatchdogExceptions': {'com.apple.purplebuddy': 100.0},
        'MCForceShowCloudConfigurationUI': False})
    merge_pref(root, 'com.apple.purplebuddy', {
        'SetupDone': True, 'SetupFinishedAllSteps': True, 'SetupVersion': 11,
        'daemonizeNeedsToRun': False})
    merge_pref(root, 'com.apple.purplebuddy.notbackedup', {
        k: False for k in ('ShouldRunDiagnosticsMiniBuddy', 'ShouldRunHSA2MiniBuddy',
                           'ShouldRunKeychainSyncMiniBuddy', 'ShouldRunMesaMiniBuddy',
                           'ShouldRunPaymentMiniBuddy', 'ShouldRunStandardMiniBuddy',
                           'SilentICDPUpgrade')})
    merge_pref(root, 'com.apple.managedconfiguration.notbackedup', {
        'LockdownActivationIndicatesCloudConfigurationAvailable': False})


if __name__ == '__main__':
    main()
