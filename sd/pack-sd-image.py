#!/usr/bin/env python3
"""Pack the NRadio C2000-MAX SD-card image.

Card layout (inherited from the known-good vendor GPT, 34 sectors stored in
sd/gpt-prefix.bin):

    p1 bl2         LBA   1024    3.5 MiB   zeros
    p2 u-boot-env  LBA   8192  512 KiB     zeros
    p3 factory     LBA   9216    4 MiB     optional, vendor Factory dump
    p4 fip         LBA  17408    2 MiB     zeros
    p5 kernel      LBA  21504   32 MiB     FIT: kernel + SD dtb   (this script)
    p6 rootfs      LBA  87040  200 MiB     squashfs + f2fs overlay

p6 is a single 200 MiB partition holding:

    [0, len(squashfs))                  squashfs (mounts as /)
    [align64k(len(squashfs)), 200 MiB)  f2fs labelled rootfs_data

The kernel mounts PARTLABEL=rootfs read-only; fstools ("rootdisk" driver)
then computes the squashfs size, aligns it up to 64 KiB and attaches the
f2fs filesystem as the writable overlay.  The overlay offset is therefore
derived from the squashfs size at build time and must not be hardcoded.
"""
import argparse
import os
import struct

P3_OFF = 9216 * 512
P3_SIZE = 4096 * 1024
P5_OFF = 21504 * 512
P5_SIZE = 32 * 1024 * 1024
P6_OFF = 87040 * 512
P6_SIZE = 409600 * 512
FULL_SIZE = P6_OFF + P6_SIZE
GPT_PREFIX_LEN = 34 * 512
OVERLAY_ALIGN = 65536


def align(n, a=OVERLAY_ALIGN):
    return (n + a - 1) // a * a


def write_image(out, gpt, p3, p5, p6_path, size):
    mbr = bytearray(gpt[:512])
    # patch the MBR "total sectors" field so tools see the real image size
    struct.pack_into("<I", mbr, 0x1BE + 12, (size + 511) // 512 - 1)
    gpt = bytes(mbr) + gpt[512:]
    with open(out, "wb") as f:
        f.truncate(size)
        f.seek(0)
        f.write(gpt)
        for path, off, limit in ((p3, P3_OFF, P3_SIZE),
                                 (p5, P5_OFF, P5_SIZE),
                                 (p6_path, P6_OFF, P6_SIZE)):
            if not path:
                continue
            data = open(path, "rb").read()
            if len(data) > limit:
                raise SystemExit("%s: %d bytes does not fit partition (%d)"
                                 % (path, len(data), limit))
            f.seek(off)
            f.write(data)
    print("%-52s %10d bytes (%.1f MiB)" % (out, size, size / 1048576))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--gpt-source", required=True,
                    help="file holding the first 34 sectors of the vendor SD image")
    ap.add_argument("--kernel", required=True, help="p5 FIT (kernel + dtb)")
    ap.add_argument("--squashfs", required=True)
    ap.add_argument("--overlay", required=True, help="f2fs image for p6")
    ap.add_argument("--out", required=True)
    ap.add_argument("--bootonly", help="optional truncated image ending at the squashfs")
    ap.add_argument("--factory", help="optional vendor Factory dump for p3")
    a = ap.parse_args()

    gpt = open(a.gpt_source, "rb").read(GPT_PREFIX_LEN)
    if len(gpt) != GPT_PREFIX_LEN or gpt[512:520] != b"EFI PART":
        raise SystemExit("bad GPT source: %s" % a.gpt_source)

    sq = os.path.getsize(a.squashfs)
    off = align(sq)
    ov = os.path.getsize(a.overlay)
    if off + ov != P6_SIZE:
        raise SystemExit("overlay must be exactly %d bytes for a %d byte squashfs "
                         "(got %d)" % (P6_SIZE - off, sq, ov))
    if os.path.getsize(a.kernel) > P5_SIZE:
        raise SystemExit("kernel FIT does not fit the 32 MiB p5 partition")

    tmp = a.out + ".p6.tmp"
    with open(tmp, "wb") as f:
        f.truncate(P6_SIZE)
        with open(a.squashfs, "rb") as s:
            f.seek(0)
            f.write(s.read())
        with open(a.overlay, "rb") as o:
            f.seek(off)
            f.write(o.read())
        f.flush()
        os.fsync(f.fileno())

    print("squashfs %d bytes, overlay at +%d (%.1f MiB)"
          % (sq, off, ov / 1048576))
    write_image(a.out, gpt, a.factory, a.kernel, tmp, FULL_SIZE)
    if a.bootonly:
        write_image(a.bootonly, gpt, a.factory, a.kernel, a.squashfs, P6_OFF + sq)
    os.unlink(tmp)


if __name__ == "__main__":
    main()
