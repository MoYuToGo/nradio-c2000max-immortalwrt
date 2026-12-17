#!/usr/bin/env python3
"""Pack the NRadio C2000-MAX SD-card image.

Layout written to the card:

    p1 u-boot-env  LBA   1024  512 KiB     zeros (entry required by SPI U-Boot)
    p2 kernel      LBA   2048  (see below) FIT: kernel + SD dtb   (this script)
    p3 rootfs      LBA  derived 200 MiB    squashfs (+ f2fs overlay on first boot)

The kernel partition is 32 MiB by default.  `--kernel-partition-size` can set
it to a fixed size (e.g. 32M), size it exactly to the built FIT (dynamic), or
add a margin to that (e.g. dynamic+8M).  The rootfs start LBA follows the
kernel partition, so the image shrinks accordingly.  Dynamic sizes are computed
at pack time from the FIT; a later, larger kernel can outgrow the partition
already written to the card, which limits sysupgrade.

`sd/gpt-prefix.bin` is the vendor image's first 34 sectors.  It supplies the
disk GUID and the u-boot-env/kernel/rootfs entries (names, type GUIDs and
partition GUIDs); this script rewrites the table to the 3-entry layout above
and recomputes the GPT CRCs.  SPI U-Boot looks up `kernel` and `u-boot-env` by
name, and the kernel looks up `rootfs` by PARTLABEL, so the LBA values live in
one place here.

The rootfs partition is 200 MiB (the minimum: the card may be much larger)
holding:

    [0, len(squashfs))                  squashfs (mounts as /)
    [align64k(len(squashfs)), ...)      f2fs labelled rootfs_data, created by
                                        libfstools on the first boot

The kernel mounts PARTLABEL=rootfs read-only; fstools ("rootdisk" driver)
then computes the squashfs size, aligns it up to 64 KiB and attaches the
writable overlay behind it.

The image written here therefore ends exactly where the overlay starts
(align64k(bytes_used) inside rootfs): only the squashfs is stored, nothing else.
On the first boot src/c2000-growfs grows rootfs to the end of the card, wipes
whatever the previous content of the card was at the overlay offset (unless it
is a sysupgrade config archive) and libfstools formats the f2fs over the whole
card.  That keeps the image at ~54 MiB instead of ~250 MiB and still gives a
full-card overlay.

There is deliberately no option to pre-format the overlay here: the first boot
always re-creates it at the size of the (grown) card.
"""
import argparse
import os
import struct
import zlib

SECTOR = 512
GPT_PREFIX_LEN = 34 * SECTOR
GPT_HEADER_LBA = 1
GPT_ENTRIES_LBA = 2
NUM_ENTRIES = 128
ENTRY_SIZE = 128
FIRST_USABLE_LBA = 34
OVERLAY_ALIGN = 65536

# The SD GPT layout is defined here.  The constants below pin the GPT entries
# and this script writes the data at the same LBAs.  The kernel partition size
# and therefore the rootfs start LBA are derived at pack time from
# --kernel-partition-size; the default (32 MiB) leaves headroom for larger
# kernels and sysupgrade, while "dynamic" minimizes the image at the cost of
# that headroom.
UBOOT_ENV_START_LBA = 1024
UBOOT_ENV_SIZE = 512 * 1024
KERNEL_START_LBA = 2048
KERNEL_OFF = KERNEL_START_LBA * SECTOR
ROOTFS_SIZE = 200 * 1024 * 1024

SIZE_UNITS = {"": 1, "k": 1024, "m": 1024 * 1024, "g": 1024 * 1024 * 1024}


def align(n, a=OVERLAY_ALIGN):
    return (n + a - 1) // a * a


def align_sector(n):
    return (n + SECTOR - 1) // SECTOR * SECTOR


def parse_size(text):
    """Parse a byte count with an optional K/M/G (1024-based) suffix."""
    text = text.strip()
    if not text:
        raise ValueError("empty size")
    suffix = text[-1].lower()
    if suffix in SIZE_UNITS and not suffix.isdigit():
        number = text[:-1]
        multiplier = SIZE_UNITS[suffix]
    else:
        number = text
        multiplier = 1
    if not number.isdigit():
        raise ValueError("invalid size %r (use bytes or a K/M/G suffix)" % text)
    return int(number) * multiplier


def parse_kernel_partition_size(text):
    """Return (is_dynamic, extra_bytes) for an --kernel-partition-size value."""
    text = text.strip()
    if text == "dynamic":
        return True, 0
    if text.startswith("dynamic+"):
        return True, parse_size(text[len("dynamic+"):])
    return False, parse_size(text)


def resolve_kernel_size(text, kernel_fit_size):
    """Return the sector-aligned kernel partition size in bytes."""
    dynamic, value = parse_kernel_partition_size(text)
    if dynamic:
        return align_sector(align_sector(kernel_fit_size) + value)
    if value <= 0:
        raise ValueError("kernel partition size must be positive")
    return align_sector(value)


def crc32(data):
    return zlib.crc32(data) & 0xffffffff


def parse_vendor_gpt(blob):
    """Return the vendor header and the entries the new layout reuses."""
    if len(blob) != GPT_PREFIX_LEN or blob[512:520] != b"EFI PART":
        raise SystemExit("bad GPT source: expected 34 sectors of a GPT image")
    hdr = blob[GPT_HEADER_LBA * SECTOR:(GPT_HEADER_LBA + 1) * SECTOR]
    header_size = struct.unpack_from("<I", hdr, 12)[0]
    stored = struct.unpack_from("<I", hdr, 16)[0]
    check = bytearray(hdr)
    check[16:20] = b"\0\0\0\0"
    if crc32(bytes(check[:header_size])) != stored:
        raise SystemExit("vendor GPT header CRC mismatch")

    n, esz = struct.unpack_from("<II", hdr, 80)
    entries_lba = struct.unpack_from("<Q", hdr, 72)[0]
    entries_crc = struct.unpack_from("<I", hdr, 88)[0]
    table = blob[entries_lba * SECTOR:entries_lba * SECTOR + n * esz]
    if crc32(table) != entries_crc:
        raise SystemExit("vendor GPT entries CRC mismatch")

    entries = {}
    for i in range(n):
        e = table[i * esz:(i + 1) * esz]
        if e[:16] == b"\0" * 16:
            continue
        name = e[56:128].decode("utf-16le").split("\0", 1)[0]
        entries[name] = e
    for name in ("u-boot-env", "kernel", "rootfs"):
        if name not in entries:
            raise SystemExit("vendor GPT template is missing the %r entry" % name)
    return hdr, entries


def entry_with_geometry(raw, start_lba, size):
    e = bytearray(raw)
    struct.pack_into("<QQ", e, 32, start_lba, start_lba + size // SECTOR - 1)
    return bytes(e)


def build_gpt(hdr, entries, kernel_size, rootfs_start_lba, rootfs_last_lba):
    table = bytearray(NUM_ENTRIES * ENTRY_SIZE)
    layout = (
        ("u-boot-env", UBOOT_ENV_START_LBA, UBOOT_ENV_SIZE),
        ("kernel", KERNEL_START_LBA, kernel_size),
        ("rootfs", rootfs_start_lba, ROOTFS_SIZE),
    )
    for i, (name, start, size) in enumerate(layout):
        table[i * ENTRY_SIZE:(i + 1) * ENTRY_SIZE] = entry_with_geometry(
            entries[name], start, size)

    h = bytearray(hdr)
    # A partial image has no backup GPT at the end of the file; keep the
    # vendor prefix's backup_lba=1 and let c2000-growfs write the real backup
    # on first boot.  last_usable follows the rootfs entry.
    struct.pack_into("<QQQQ", h, 24, GPT_HEADER_LBA, GPT_HEADER_LBA,
                     FIRST_USABLE_LBA, rootfs_last_lba)
    struct.pack_into("<Q", h, 72, GPT_ENTRIES_LBA)
    struct.pack_into("<II", h, 80, NUM_ENTRIES, ENTRY_SIZE)
    struct.pack_into("<I", h, 88, crc32(bytes(table)))
    struct.pack_into("<I", h, 16, 0)
    struct.pack_into("<I", h, 16, crc32(bytes(h[:92])))
    return bytes(h) + bytes(table)


def write_image(out, gpt, kernel_path, squashfs_path, size, kernel_size,
                rootfs_off):
    mbr = bytearray(gpt[:SECTOR])
    # patch the MBR "total sectors" field so tools see the real image size
    struct.pack_into("<I", mbr, 0x1BE + 12, (size + SECTOR - 1) // SECTOR - 1)
    gpt = bytes(mbr) + gpt[SECTOR:]
    with open(out, "wb") as f:
        f.truncate(size)
        f.seek(0)
        f.write(gpt)
        for path, off, limit in ((kernel_path, KERNEL_OFF, kernel_size),
                                 (squashfs_path, rootfs_off, ROOTFS_SIZE)):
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
                    help="file holding the first 34 sectors of the vendor GPT image")
    ap.add_argument("--kernel", required=True, help="kernel FIT (kernel + dtb)")
    ap.add_argument("--squashfs", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--kernel-partition-size", default="32M",
                    help="kernel partition size: <size> (default 32M), dynamic, "
                         "or dynamic+<size> (e.g. dynamic+8M)")
    ap.add_argument("--kernel-partition-size-file",
                    help="write the resolved kernel partition size (bytes) here")
    a = ap.parse_args()

    ksize = os.path.getsize(a.kernel)
    try:
        kernel_size = resolve_kernel_size(a.kernel_partition_size, ksize)
    except ValueError as e:
        raise SystemExit("bad --kernel-partition-size %r: %s" % (a.kernel_partition_size, e))
    if ksize > kernel_size:
        raise SystemExit("kernel FIT (%d bytes) does not fit the kernel "
                         "partition (%d bytes, --kernel-partition-size=%s)"
                         % (ksize, kernel_size, a.kernel_partition_size))

    rootfs_start_lba = KERNEL_START_LBA + kernel_size // SECTOR
    rootfs_last_lba = rootfs_start_lba + ROOTFS_SIZE // SECTOR - 1
    rootfs_off = rootfs_start_lba * SECTOR

    blob = open(a.gpt_source, "rb").read(GPT_PREFIX_LEN)
    hdr, entries = parse_vendor_gpt(blob)
    gpt = blob[:SECTOR] + build_gpt(hdr, entries, kernel_size,
                                    rootfs_start_lba, rootfs_last_lba)

    sq = os.path.getsize(a.squashfs)
    off = align(sq)
    if off + 8 * 1024 * 1024 > ROOTFS_SIZE:
        raise SystemExit("squashfs (%d bytes) leaves no room for the overlay "
                         "in rootfs (%d bytes)" % (sq, ROOTFS_SIZE))

    # The image stops where the overlay begins; the GPT still describes the
    # 200 MiB rootfs (grown to the card on first boot by src/c2000-growfs.c).
    print("kernel partition %d bytes (%s, --kernel-partition-size=%s), rootfs starts at LBA %d"
          % (kernel_size, "%.1f MiB" % (kernel_size / 1048576),
             a.kernel_partition_size, rootfs_start_lba))
    print("squashfs %d bytes, image ends at +%d (overlay created on first boot)"
          % (sq, off))
    write_image(a.out, gpt, a.kernel, a.squashfs, rootfs_off + sq,
                kernel_size, rootfs_off)
    if a.kernel_partition_size_file:
        with open(a.kernel_partition_size_file, "w") as f:
            f.write("%d\n" % kernel_size)


if __name__ == "__main__":
    main()
