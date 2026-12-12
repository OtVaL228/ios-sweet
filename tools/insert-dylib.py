#!/usr/bin/env python3
"""
insert-dylib.py BINARY DYLIB_PATH [--weak] [--check] [--make-room]

Adds an LC_LOAD_DYLIB (or LC_LOAD_WEAK_DYLIB) of DYLIB_PATH to an arm64 Mach-O executable, in place (thin or fat;
only the arm64 slices are changed). Used to make an OpenGL ES app load /usr/lib/libsweet-gl.dylib (userland/gpu
eagl.c, 0190). The new load command goes into the free space after the existing ones; the binary's code signature
is invalid afterwards: re-sign ad hoc (codesign -f -s - BINARY, or ldid -S BINARY). --check only reports.
--make-room: when the free space is too small (SpringBoard, iOS 27.2: 16 bytes), drop load commands that only tools read,
in this order until the new one fits: LC_SOURCE_VERSION, LC_DATA_IN_CODE, LC_FUNCTION_STARTS (their __LINKEDIT data
stays where it is, unreferenced). dyld does not use them to load or run the binary.
ios-sweet, MIT.
"""
import struct, sys

MH_MAGIC_64 = 0xfeedfacf
FAT_MAGIC = 0xcafebabe
FAT_MAGIC_64 = 0xcafebabf
CPU_TYPE_ARM64 = 0x0100000c
LC_LOAD_DYLIB = 0xc
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_SEGMENT_64 = 0x19
DROPPABLE = (0x2a, 0x29, 0x26)  # LC_SOURCE_VERSION, LC_DATA_IN_CODE, LC_FUNCTION_STARTS
DYLIB_CMDS = (0xc, 0x80000018, 0x8000001f, 0x80000023)  # load, weak, reexport, lazy (upward 0x80000023)


def drop_command(data, base, want):
    """Remove the first load command of type want, moving the later ones down; returns the bytes freed."""
    ncmds, sizeofcmds = struct.unpack_from('<II', data, base + 16)
    off = base + 32
    end = base + 32 + sizeofcmds
    for _ in range(ncmds):
        cmd, size = struct.unpack_from('<II', data, off)
        if cmd == want:
            data[off:end - size] = data[off + size:end]
            data[end - size:end] = b'\0' * size
            struct.pack_into('<II', data, base + 16, ncmds - 1, sizeofcmds - size)
            print('slice %#x: dropped load command %#x (%d bytes)' % (base, want, size))
            return size
        off += size
    return 0


def patch_slice(data, base, path, weak, check, make_room=False):
    magic, cpu, sub, ftype, ncmds, sizeofcmds, flags, reserved = struct.unpack_from('<IiiIIIII', data, base)
    if magic != MH_MAGIC_64:
        raise SystemExit('not a 64-bit Mach-O slice at %#x' % base)
    off = base + 32
    first_data = None
    for _ in range(ncmds):
        cmd, size = struct.unpack_from('<II', data, off)
        if cmd in DYLIB_CMDS:
            name_off = struct.unpack_from('<I', data, off + 8)[0]
            name = bytes(data[off + name_off:off + size]).split(b'\0')[0].decode()
            if name == path:
                print('slice %#x: already loads %s' % (base, path))
                return False
        if cmd == LC_SEGMENT_64:
            nsects = struct.unpack_from('<I', data, off + 64)[0]
            for i in range(nsects):
                s = off + 72 + i * 80
                sect_size, sect_off = struct.unpack_from('<QI', data, s + 40)
                stype = struct.unpack_from('<I', data, s + 64)[0] & 0xff
                if sect_off and sect_size and stype not in (0x1, 0xc, 0x12):  # not zerofill
                    first_data = sect_off if first_data is None else min(first_data, sect_off)
        off += size
    end = base + 32 + sizeofcmds
    name = path.encode() + b'\0'
    cmdsize = (24 + len(name) + 7) & ~7
    room = (base + first_data) - end if first_data is not None else 0
    print('slice %#x: %d load commands, %d bytes of them, %d bytes free before the first section; need %d'
          % (base, ncmds, sizeofcmds, room, cmdsize))
    if check:
        return False
    if room < cmdsize and make_room:
        for want in DROPPABLE:
            if room >= cmdsize:
                break
            freed = drop_command(data, base, want)
            room += freed
            if freed:
                ncmds, sizeofcmds = struct.unpack_from('<II', data, base + 16)
                end = base + 32 + sizeofcmds
    if room < cmdsize:
        raise SystemExit('not enough room for the load command (%d free, need %d)%s' %
                         (room, cmdsize, '' if make_room else '; try --make-room'))
    if any(data[end:end + cmdsize]):
        raise SystemExit('the space after the load commands is not empty')
    cmd = struct.pack('<IIIIII', LC_LOAD_WEAK_DYLIB if weak else LC_LOAD_DYLIB, cmdsize, 24, 2, 0x10000, 0x10000)
    cmd += name + b'\0' * (cmdsize - 24 - len(name))
    data[end:end + cmdsize] = cmd
    struct.pack_into('<II', data, base + 16, ncmds + 1, sizeofcmds + cmdsize)
    print('slice %#x: added %s' % (base, path))
    return True


def main():
    args = [a for a in sys.argv[1:] if not a.startswith('--')]
    if len(args) != 2:
        raise SystemExit(__doc__)
    binary, path = args
    weak, check, make_room = '--weak' in sys.argv, '--check' in sys.argv, '--make-room' in sys.argv
    data = bytearray(open(binary, 'rb').read())
    magic = struct.unpack_from('>I', data, 0)[0]
    changed = False
    if magic in (FAT_MAGIC, FAT_MAGIC_64):
        n = struct.unpack_from('>I', data, 4)[0]
        for i in range(n):
            if magic == FAT_MAGIC:
                cpu, sub, off, size, align = struct.unpack_from('>iiIII', data, 8 + i * 20)
            else:
                cpu, sub, off, size, align, _ = struct.unpack_from('>iiQQII', data, 8 + i * 32)
            if cpu == CPU_TYPE_ARM64:
                changed |= patch_slice(data, off, path, weak, check, make_room)
    else:
        changed = patch_slice(data, 0, path, weak, check, make_room)
    if changed:
        open(binary, 'wb').write(data)
        print('written; now re-sign: codesign -f -s - %s   (or: ldid -S %s)' % (binary, binary))


if __name__ == '__main__':
    main()
