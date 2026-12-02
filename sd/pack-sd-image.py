#!/usr/bin/env python3
"""Pack the NRadio C2000-MAX SD-card image.

Card layout (inherited from the known-good vendor GPT, 34 sectors stored in
sd/gpt-prefix.bin):

    p1 bl2         LBA   1024    3.5 MiB   zeros
    p2 u-boot-env  LBA   8192  512 KiB     zeros
    p3 factory     LBA   9216    4 MiB     optional, vendor Factory dump
    p4 fip         LBA  17408    2 MiB     zeros
    p5 kernel      LBA  21504   32 MiB     FIT: kernel + SD dtb   (this script)
    p6 rootfs      LBA  87040  200 MiB     squashfs (+ f2fs overlay on first boot)

p6 is a single partition of 200 MiB (the minimum: the card may be much
larger) holding:

    [0, len(squashfs))                  squashfs (mounts as /)
    [align64k(len(squashfs)), ...)      f2fs labelled rootfs_data, created by
                                        libfstools on the first boot

The kernel mounts PARTLABEL=rootfs read-only; fstools ("rootdisk" driver)
then computes the squashfs size, aligns it up to 64 KiB and attaches the
writable overlay behind it.

The image written here therefore ends exactly where the overlay starts
(align64k(bytes_used) inside p6): only the squashfs is stored, nothing else.
On the first boot src/c2000-growfs grows p6 to the end of the card, wipes
whatever the previous content of the card was at the overlay offset (unless it
is a sysupgrade config archive) and libfstools formats the f2fs over the whole
card.  That keeps the image at ~64 MiB instead of ~250 MiB and still gives a
full-card overlay.

There is deliberately no option to pre-format the overlay here: the first boot
always re-creates it at the size of the (grown) card.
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
    ap.add_argument("--out", required=True)
    ap.add_argument("--factory", help="optional vendor Factory dump for p3")
    a = ap.parse_args()

    gpt = open(a.gpt_source, "rb").read(GPT_PREFIX_LEN)
    if len(gpt) != GPT_PREFIX_LEN or gpt[512:520] != b"EFI PART":
        raise SystemExit("bad GPT source: %s" % a.gpt_source)

    sq = os.path.getsize(a.squashfs)
    off = align(sq)

    if os.path.getsize(a.kernel) > P5_SIZE:
        raise SystemExit("kernel FIT does not fit the 32 MiB p5 partition")
    if off + 8 * 1024 * 1024 > P6_SIZE:
        raise SystemExit("squashfs (%d bytes) leaves no room for the overlay "
                         "in p6 (%d bytes)" % (sq, P6_SIZE))

    # The image stops where the overlay begins; the GPT still describes the
    # 200 MiB p6 (grown to the card on first boot by src/c2000-growfs.c).
    print("squashfs %d bytes, image ends at +%d (overlay created on first boot)"
          % (sq, off))
    write_image(a.out, gpt, a.factory, a.kernel, a.squashfs, P6_OFF + sq)


if __name__ == "__main__":
    main()
