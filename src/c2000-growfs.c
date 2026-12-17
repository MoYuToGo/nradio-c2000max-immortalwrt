// SPDX-License-Identifier: GPL-2.0-only
/*
 * c2000-growfs - grow the SD card's rootfs GPT partition to the card end
 *
 * The card image is written with a 3-partition GPT (34 sectors, rootfs = 200 MiB) no
 * matter how large the card is, because the image is built before the card is
 * known.  On the first boot the running system therefore only sees 200 MiB of
 * rootfs, of which ~22 MiB is squashfs and the rest is the f2fs overlay.
 *
 * This helper rewrites the on-disk GPT (primary + backup) so that the
 * partition labelled "rootfs" ends 34 sectors before the end of the card, and
 * then tells the running kernel about the new size with BLKPG, so libfstools
 * creates the overlay over the whole card on this very boot.
 *
 * Safety rules:
 *   - only the last partition of the disk is ever grown, and only if its GPT
 *     name is exactly "rootfs";
 *   - the partition is never shrunk: a card that is not larger than the
 *     current table is left untouched (the stock table even overstates the
 *     image by 33 sectors);
 *   - the backup GPT is written before the primary one, so a power cut while
 *     the helper runs leaves a bootable (old) table behind;
 *   - nothing but the GPT sectors and the protective MBR size field is
 *     written; the kernel partition table is updated with BLKPG instead of a
 *     BLKRRPART re-read (a mounted partition may not be re-read).
 *
 * Usage:
 *   c2000-growfs            # grow the partition that holds / (the SD card)
 *   c2000-growfs -n         # dry-run: print the plan, write nothing
 *   c2000-growfs /dev/sdX   # explicit whole disk (or a file, for testing)
 *
 * The program is called from /lib/preinit/79-c2000-growfs, i.e. before
 * mount_root starts libfstools, and is idempotent: once rootfs reaches the end of
 * the card it prints "already" and exits 0.
 */
#define _GNU_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <sys/types.h>
#include <unistd.h>

#include <linux/blkpg.h>
#include <linux/fs.h>
#include <endian.h>

#define GPT_SIGNATURE		"EFI PART"
#define GPT_HEADER_MIN		92
#define GPT_ENTRY_MIN		128
#define GPT_MAX_ENTRIES		1024
#define GPT_MAX_ENTRIES_SIZE	(1024 * 1024)

#define MB(x)			((uint64_t)(x) * 1024ULL * 1024ULL)

struct gpt_header {
	uint8_t		signature[8];
	uint32_t	revision;
	uint32_t	header_size;
	uint32_t	header_crc;
	uint32_t	reserved;
	uint64_t	current_lba;
	uint64_t	backup_lba;
	uint64_t	first_usable_lba;
	uint64_t	last_usable_lba;
	uint8_t		disk_guid[16];
	uint64_t	entries_lba;
	uint32_t	num_entries;
	uint32_t	entry_size;
	uint32_t	entries_crc;
} __attribute__((packed));

struct gpt_entry {
	uint8_t		type_guid[16];
	uint8_t		part_guid[16];
	uint64_t	first_lba;
	uint64_t	last_lba;
	uint64_t	attributes;
	uint16_t	name[36];
} __attribute__((packed));

static int verbose;

static void log_info(const char *fmt, ...)
{
	va_list ap;

	va_start(ap, fmt);
	vfprintf(stdout, fmt, ap);
	va_end(ap);
	fputc('\n', stdout);
	fflush(stdout);
}

static void log_warn(const char *fmt, ...)
{
	va_list ap;

	fputs("c2000-growfs: ", stderr);
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
	fflush(stderr);
}

/* ------------------------------------------------------------------ crc32 */

static uint32_t crc32_table[256];

static void crc32_init(void)
{
	uint32_t i, k, c;

	for (i = 0; i < 256; i++) {
		c = i;
		for (k = 0; k < 8; k++)
			c = (c & 1) ? (0xedb88320U ^ (c >> 1)) : (c >> 1);
		crc32_table[i] = c;
	}
}

static uint32_t crc32_buf(const void *buf, size_t len)
{
	const uint8_t *p = buf;
	uint32_t crc = 0xffffffffU;

	while (len--)
		crc = crc32_table[(crc ^ *p++) & 0xff] ^ (crc >> 8);

	return crc ^ 0xffffffffU;
}

/* ---------------------------------------------------------------- io glue */

static int read_at(int fd, void *buf, size_t len, off_t off)
{
	uint8_t *p = buf;
	size_t done = 0;
	ssize_t n;

	while (done < len) {
		n = pread(fd, p + done, len - done, off + (off_t)done);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		if (n == 0) {
			errno = EIO;
			return -1;
		}
		done += (size_t)n;
	}

	return 0;
}

static int write_at(int fd, const void *buf, size_t len, off_t off)
{
	const uint8_t *p = buf;
	size_t done = 0;
	ssize_t n;

	while (done < len) {
		n = pwrite(fd, p + done, len - done, off + (off_t)done);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		if (n == 0) {
			errno = EIO;
			return -1;
		}
		done += (size_t)n;
	}

	return 0;
}

/* ----------------------------------------------------------------- device */

static char *dev_name_from_realpath(const char *real)
{
	const char *base = strrchr(real, '/');

	return base ? strdup(base + 1) : NULL;
}

/*
 * Resolve the block device behind dir (e.g. "/rom" while / is the squashfs,
 * "/" before libfstools moves the squashfs to /rom) to the whole disk.
 *
 * Returns 0 and fills disk (path of the whole-disk device), start_lba and
 * partno (of the partition, or 0 when dir is already the whole disk).
 */
static int root_disk(char *disk, size_t disklen, uint64_t *start_lba,
		     int *partno, const char *from)
{
	static const char *candidates[] = { "/rom", "/" };
	struct stat st;
	char sysfs[64], real[PATH_MAX], tmp[PATH_MAX + 32];
	uint64_t start = 0;
	int pno = 0;
	ssize_t n;
	const char *f;
	char *base;

	for (size_t i = 0; !from && i < sizeof(candidates) / sizeof(*candidates); i++) {
		if (stat(candidates[i], &st) == 0)
			from = candidates[i];
	}
	if (!from) {
		log_warn("cannot find the running root filesystem");
		return -1;
	}

	if (stat(from, &st) != 0) {
		log_warn("cannot stat %s: %m", from);
		return -1;
	}

	dev_t dev = S_ISBLK(st.st_mode) ? st.st_rdev : (dev_t)st.st_dev;

	snprintf(sysfs, sizeof(sysfs), "/sys/dev/block/%u:%u",
		 major(dev), minor(dev));
	if (!realpath(sysfs, real)) {
		log_warn("%s is not a block device (%s: %m)", from, sysfs);
		return -1;
	}

	base = dev_name_from_realpath(real);
	if (!base) {
		log_warn("cannot parse %s", real);
		return -1;
	}

	snprintf(tmp, sizeof(tmp), "%s/partition", real);
	f = tmp;
	if (access(f, F_OK) == 0) {
		char buf[32];
		FILE *fp = fopen(f, "r");

		if (!fp) {
			log_warn("cannot read %s: %m", f);
			free(base);
			return -1;
		}
		if (!fgets(buf, sizeof(buf), fp)) {
			fclose(fp);
			log_warn("cannot read %s", f);
			free(base);
			return -1;
		}
		fclose(fp);
		pno = atoi(buf);

		snprintf(tmp, sizeof(tmp), "%s/start", real);
		fp = fopen(tmp, "r");
		if (!fp || !fgets(buf, sizeof(buf), fp)) {
			if (fp)
				fclose(fp);
			log_warn("cannot read %s", tmp);
			free(base);
			return -1;
		}
		fclose(fp);
		start = strtoull(buf, NULL, 10);

		/* strip the partition suffix: parent directory is the disk */
		char *slash = strrchr(real, '/');

		if (!slash) {
			free(base);
			return -1;
		}
		*slash = '\0';
		base = dev_name_from_realpath(real);
		if (!base) {
			log_warn("cannot parse the disk of %s", from);
			return -1;
		}
	}

	n = snprintf(disk, disklen, "/dev/%s", base);
	free(base);
	if (n < 0 || (size_t)n >= disklen) {
		log_warn("device path too long");
		return -1;
	}

	*start_lba = start;
	*partno = pno;
	return 0;
}

/* -------------------------------------------------------------------- gpt */

static int gpt_load(int fd, uint64_t sectors, unsigned int ssz,
		    struct gpt_header *hdr, uint8_t **entries, size_t *entries_len)
{
	uint8_t *raw;
	uint32_t crc, num, esz;
	size_t len, hsz;
	uint64_t elba;

	raw = malloc(ssz);
	if (!raw)
		return -1;

	if (read_at(fd, raw, ssz, (off_t)ssz) != 0) {
		log_warn("cannot read the GPT header: %m");
		free(raw);
		return -1;
	}

	memcpy(hdr, raw, sizeof(*hdr));
	if (memcmp(hdr->signature, GPT_SIGNATURE, 8) != 0) {
		log_warn("no GPT on this disk");
		free(raw);
		return -1;
	}

	hsz = le32toh(hdr->header_size);
	if (hsz < GPT_HEADER_MIN || hsz > ssz) {
		log_warn("implausible GPT header size %zu", hsz);
		free(raw);
		return -1;
	}

	crc = le32toh(hdr->header_crc);
	memset(raw + 16, 0, 4);
	if (crc32_buf(raw, hsz) != crc) {
		log_warn("GPT header CRC mismatch");
		free(raw);
		return -1;
	}

	num = le32toh(hdr->num_entries);
	esz = le32toh(hdr->entry_size);
	if (!num || num > GPT_MAX_ENTRIES || esz < GPT_ENTRY_MIN ||
	    (esz % 8) != 0) {
		log_warn("implausible GPT entry table (%u x %u)", num, esz);
		free(raw);
		return -1;
	}

	len = (size_t)num * esz;
	if (len > GPT_MAX_ENTRIES_SIZE) {
		log_warn("GPT entry table too large (%zu)", len);
		free(raw);
		return -1;
	}

	elba = le64toh(hdr->entries_lba);
	if (elba == 0 || elba * ssz + len > sectors * ssz) {
		log_warn("GPT entry table outside the disk");
		free(raw);
		return -1;
	}

	*entries = malloc(len);
	if (!*entries) {
		free(raw);
		return -1;
	}
	if (read_at(fd, *entries, len, (off_t)(elba * ssz)) != 0) {
		log_warn("cannot read the GPT entries: %m");
		free(raw);
		free(*entries);
		*entries = NULL;
		return -1;
	}
	if (crc32_buf(*entries, len) != le32toh(hdr->entries_crc)) {
		log_warn("GPT entry CRC mismatch");
		free(raw);
		free(*entries);
		*entries = NULL;
		return -1;
	}

	free(raw);
	*entries_len = len;
	return 0;
}

static int entry_name_is(const struct gpt_entry *e, const char *name)
{
	size_t n = strlen(name);

	for (size_t i = 0; i < sizeof(e->name) / sizeof(e->name[0]); i++) {
		uint16_t c = le16toh(e->name[i]);
		char want = i < n ? name[i] : '\0';

		if (c != (uint16_t)(unsigned char)want)
			return 0;
		if (!want)
			return 1;
	}

	return 0;
}

static int gpt_find_rootfs(const uint8_t *entries, size_t len, unsigned int esz,
			   int *idx, struct gpt_entry *out)
{
	int found = -1;
	uint64_t found_start = 0;

	for (size_t i = 0; i + esz <= len; i += esz) {
		const struct gpt_entry *e = (const struct gpt_entry *)(entries + i);
		int used = 0;

		for (int b = 0; b < 16; b++)
			used |= e->type_guid[b];
		if (!used)
			continue;

		if (entry_name_is(e, "rootfs")) {
			if (found >= 0) {
				log_warn("more than one GPT partition is named rootfs");
				return -1;
			}
			found = (int)(i / esz);
			found_start = le64toh(e->first_lba);
			*out = *e;
		}
	}

	if (found < 0) {
		log_warn("no GPT partition named rootfs");
		return -1;
	}

	/* a partition named rootfs after ours would be overwritten by growing */
	for (size_t i = 0; i + esz <= len; i += esz) {
		const struct gpt_entry *e = (const struct gpt_entry *)(entries + i);

		if ((int)(i / esz) == found)
			continue;
		for (int b = 0; b < 16; b++) {
			if (e->type_guid[b]) {
				if (le64toh(e->first_lba) > found_start) {
					log_warn("rootfs is not the last partition; refusing");
					return -1;
				}
				break;
			}
		}
	}

	*idx = found;
	return 0;
}

/*
 * Where libfstools puts the overlay: align64k(squashfs bytes_used) inside rootfs.
 * The image is truncated exactly there, so everything after it comes from
 * whatever the card held before.  Returns 0 if the superblock does not look
 * like our squashfs.
 */
static uint64_t squashfs_overlay_offset(int fd, uint64_t p6_off, uint64_t p6_size)
{
	uint8_t sb[48];
	uint64_t used;

	if (p6_size < sizeof(sb))
		return 0;
	if (read_at(fd, sb, sizeof(sb), (off_t)p6_off) != 0)
		return 0;
	if (memcmp(sb, "hsqs", 4) != 0)
		return 0;

	memcpy(&used, sb + 40, 8);
	used = le64toh(used);
	if (!used || used > p6_size)
		return 0;

	return (used + 65535) & ~(uint64_t)65535;
}

/* ------------------------------------------------------------------- main */

int main(int argc, char **argv)
{
	const char *device = NULL;
	int dry_run = 0, rc = 1;
	int fd = -1, p6 = -1, is_blockdev = 0;
	uint8_t *entries = NULL;
	size_t entries_len = 0;
	struct gpt_header hdr;
	struct gpt_entry ent;
	unsigned int ssz = 512;
	uint64_t bytes, sectors, new_last, last_usable, entries_blocks;
	uint64_t p6_off, p6_size, ovl_off = 0;
	int wipe_overlay = 0, keep_backup = 0;
	char disk[PATH_MAX] = "";
	uint64_t part_start = 0;
	int partno = 0;

	while (argc > 1) {
		if (!strcmp(argv[1], "-n") || !strcmp(argv[1], "--dry-run")) {
			dry_run = 1;
		} else if (!strcmp(argv[1], "-v") || !strcmp(argv[1], "--verbose")) {
			verbose = 1;
		} else if (!strcmp(argv[1], "-h") || !strcmp(argv[1], "--help")) {
			printf("usage: %s [-n] [DEVICE]\n", argv[0]);
			return 0;
		} else if (argv[1][0] == '-') {
			log_warn("unknown option %s", argv[1]);
			return 1;
		} else if (!device) {
			device = argv[1];
		} else {
			log_warn("unexpected argument %s", argv[1]);
			return 1;
		}
		argv++;
		argc--;
	}

	crc32_init();

	if (device) {
		struct stat st;

		if (stat(device, &st) != 0) {
			log_warn("cannot stat %s: %m", device);
			return 1;
		}
		if (S_ISBLK(st.st_mode)) {
			int ret;

			is_blockdev = 1;

			ret = root_disk(disk, sizeof(disk), &part_start, &partno,
					device);
			if (ret) {
				/* the device may be the whole disk itself */
				if (strlen(device) < sizeof(disk)) {
					snprintf(disk, sizeof(disk), "%s", device);
					part_start = 0;
					partno = 0;
				} else {
					return 1;
				}
			}
		} else if (S_ISREG(st.st_mode)) {
			if (strlen(device) >= sizeof(disk)) {
				log_warn("device path too long");
				return 1;
			}
			snprintf(disk, sizeof(disk), "%s", device);
		} else {
			log_warn("%s is neither a block device nor a regular file", device);
			return 1;
		}
	} else {
		struct stat st;

		if (root_disk(disk, sizeof(disk), &part_start, &partno, NULL) != 0)
			return 1;
		if (stat(disk, &st) == 0 && S_ISBLK(st.st_mode))
			is_blockdev = 1;
	}

	fd = open(disk, dry_run ? O_RDONLY : O_RDWR);
	if (fd < 0) {
		log_warn("cannot open %s: %m", disk);
		return 1;
	}

	if (ioctl(fd, BLKSSZGET, &ssz) != 0) {
		struct stat st;

		if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
			log_warn("cannot read the sector size of %s: %m", disk);
			goto out;
		}
		ssz = 512;
	}
	if (ssz != 512 && ssz != 1024 && ssz != 2048 && ssz != 4096) {
		log_warn("unsupported sector size %u", ssz);
		goto out;
	}

	if (ioctl(fd, BLKGETSIZE64, &bytes) != 0) {
		struct stat st;

		if (fstat(fd, &st) != 0) {
			log_warn("cannot get the size of %s: %m", disk);
			goto out;
		}
		bytes = (uint64_t)st.st_size;
	}
	sectors = bytes / ssz;
	if (sectors < 2048) {
		log_warn("%s is too small (%" PRIu64 " sectors)", disk, sectors);
		goto out;
	}

	if (gpt_load(fd, sectors, ssz, &hdr, &entries, &entries_len) != 0)
		goto out;

	if (gpt_find_rootfs(entries, entries_len, le32toh(hdr.entry_size),
			    &p6, &ent) != 0)
		goto out;

	if (partno && partno != p6 + 1) {
		log_warn("the GPT says rootfs is partition %d but the running system is on %d",
			 p6 + 1, partno);
		goto out;
	}
	if (part_start && le64toh(ent.first_lba) != part_start) {
		log_warn("the rootfs entry starts at LBA %" PRIu64
			 " but the running partition at %" PRIu64,
			 le64toh(ent.first_lba), part_start);
		goto out;
	}

	entries_blocks = (entries_len + ssz - 1) / ssz;
	if (sectors < 2 * entries_blocks + 2) {
		log_warn("disk too small for a GPT");
		goto out;
	}
	last_usable = sectors - 2 - entries_blocks;
	new_last = last_usable;

	if (new_last <= le64toh(ent.last_lba)) {
		if (verbose || dry_run)
			log_info("rootfs already ends at LBA %" PRIu64
				 " (card has %" PRIu64 " sectors); nothing to do",
				 le64toh(ent.last_lba), sectors);
		rc = 0;
		goto out;
	}
	if (new_last - le64toh(ent.first_lba) < MB(16) / ssz) {
		log_warn("the free space after the table is too small to bother");
		goto out;
	}

	p6_off = le64toh(ent.first_lba) * ssz;
	p6_size = (new_last - le64toh(ent.first_lba) + 1) * ssz;
	ovl_off = squashfs_overlay_offset(fd, p6_off, p6_size);
	if (ovl_off && ovl_off + 4096 <= p6_size) {
		uint32_t magic = 0;

		if (read_at(fd, &magic, 4, (off_t)(p6_off + ovl_off)) != 0) {
			log_warn("cannot read the overlay area at +%" PRIu64 ": %m", ovl_off);
			goto out;
		}
		/*
		 * A gzip header means "sysupgrade config archive": emmc_copy_config
		 * writes it at this very offset and preinit must leave it alone.
		 * Anything else is a leftover from the card's previous content (the
		 * image ends here, it does not zero the rest of rootfs).
		 */
		if (magic == htole32(0x00088b1f))
			keep_backup = 1;
		else
			wipe_overlay = 1;
	}

	if (verbose || dry_run) {
		log_info("%s: %" PRIu64 " sectors (%" PRIu64 " MiB), sector size %u",
			 disk, sectors, bytes / MB(1), ssz);
		log_info("rootfs p%d: LBA %" PRIu64 "..%" PRIu64 " -> %" PRIu64
			 " (%.1f MiB -> %.1f MiB)", p6 + 1,
			 le64toh(ent.first_lba), le64toh(ent.last_lba), new_last,
			 (double)(le64toh(ent.last_lba) - le64toh(ent.first_lba) + 1) * ssz / MB(1),
			 (double)(p6_size) / MB(1));
		if (keep_backup)
			log_info("overlay at +%" PRIu64 " holds a config archive; keeping it",
				 ovl_off);
		else if (wipe_overlay)
			log_info("overlay at +%" PRIu64 " will be re-created (stale data wiped)",
				 ovl_off);
	}

	if (dry_run) {
		rc = 0;
		goto out;
	}

	/*
	 * Invalidate a stale overlay *before* the new GPT becomes durable: if the
	 * power fails in between, the next boot still sees the old table and simply
	 * grows (and wipes) again instead of mounting leftovers from another system.
	 */
	if (wipe_overlay) {
		uint8_t zeros[4096] = { 0 };

		if (write_at(fd, zeros, sizeof(zeros), (off_t)(p6_off + ovl_off)) != 0) {
			log_warn("cannot wipe the stale overlay at +%" PRIu64 ": %m", ovl_off);
			goto out;
		}
		if (fsync(fd) != 0) {
			log_warn("fsync: %m");
			goto out;
		}
		log_info("stale overlay at +%" PRIu64 " wiped; a full-size f2fs will be created",
			 ovl_off);
	} else if (keep_backup) {
		log_info("keeping the sysupgrade config archive at +%" PRIu64, ovl_off);
	}

	/* --- new entry + entry table CRC */
	{
		struct gpt_entry *e = (struct gpt_entry *)(entries +
							  (size_t)p6 * le32toh(hdr.entry_size));

		e->last_lba = htole64(new_last);
	}

	/* primary header (entries_lba stays where it is) */
	hdr.current_lba = htole64(1);
	hdr.entries_crc = htole32(crc32_buf(entries, entries_len));
	hdr.last_usable_lba = htole64(last_usable);
	hdr.backup_lba = htole64(sectors - 1);
	/* always emit the minimal 92-byte header, zero-padded to one sector */
	hdr.header_size = htole32(sizeof(struct gpt_header));

	/* backup header: mirror image of the primary one at the end of the card */
	struct gpt_header backup = hdr;

	backup.current_lba = htole64(sectors - 1);
	backup.backup_lba = htole64(1);
	backup.entries_lba = htole64(sectors - 1 - entries_blocks);

	/*
	 * The on-disk header block is one sector; the struct covers the first
	 * 92 bytes, the rest is reserved and must be zero.  hdr/backup must
	 * already have header_crc == 0 when they are copied in.
	 */
	uint8_t hblk[4096], bblk[4096];
	uint32_t crc;

	memset(hblk, 0, sizeof(hblk));
	memset(bblk, 0, sizeof(bblk));
	hdr.header_crc = 0;
	backup.header_crc = 0;
	memcpy(hblk, &hdr, sizeof(hdr));
	memcpy(bblk, &backup, sizeof(backup));

	crc = htole32(crc32_buf(hblk, le32toh(hdr.header_size)));
	memcpy(hblk + 16, &crc, 4);
	crc = htole32(crc32_buf(bblk, le32toh(backup.header_size)));
	memcpy(bblk + 16, &crc, 4);

	/* 1. backup entry table + header (harmless until the primary is done) */
	if (write_at(fd, entries, entries_len,
		     (off_t)((sectors - 1 - entries_blocks) * ssz)) != 0 ||
	    write_at(fd, bblk, ssz, (off_t)((sectors - 1) * ssz)) != 0) {
		log_warn("cannot write the backup GPT: %m");
		goto out;
	}

	/* 2. protective MBR size (cosmetic, but keeps tools from complaining) */
	{
		uint8_t mbr[512];
		uint32_t size = (sectors - 1) > 0xffffffffULL ? 0xffffffffU
							      : (uint32_t)(sectors - 1);

		if (read_at(fd, mbr, sizeof(mbr), 0) == 0 &&
		    mbr[0x1be + 4] == 0xee) {
			uint32_t old, le = htole32(size);

			memcpy(&old, mbr + 0x1be + 12, 4);
			if (le32toh(old) != size) {
				memcpy(mbr + 0x1be + 12, &le, 4);
				if (write_at(fd, mbr, sizeof(mbr), 0) != 0)
					log_warn("cannot update the protective MBR: %m");
			}
		}
	}

	/* 3. primary entry table, then the header that seals it */
	if (write_at(fd, entries, entries_len,
		     (off_t)(le64toh(hdr.entries_lba) * ssz)) != 0 ||
	    write_at(fd, hblk, ssz, (off_t)ssz) != 0) {
		log_warn("cannot write the primary GPT: %m");
		goto out;
	}
	if (fsync(fd) != 0)
		log_warn("fsync: %m");

	/* 4. let the running kernel see the new size (no BLKRRPART: rootfs is /) */
	if (is_blockdev) {
		struct blkpg_partition bp;
		struct blkpg_ioctl_arg arg;

		memset(&bp, 0, sizeof(bp));
		bp.start = (int64_t)(le64toh(ent.first_lba) * ssz);
		bp.length = (int64_t)((new_last - le64toh(ent.first_lba) + 1) * ssz);
		bp.pno = p6 + 1;

		memset(&arg, 0, sizeof(arg));
		arg.op = BLKPG_RESIZE_PARTITION;
		arg.datalen = sizeof(bp);
		arg.data = &bp;

		if (ioctl(fd, BLKPG, &arg) != 0) {
			log_warn("partition table updated but BLKPG resize failed: %m");
			log_warn("the overlay will stay small until the next boot");
		} else if (verbose) {
			log_info("rootfs partition %d now ends at LBA %" PRIu64,
				 p6 + 1, new_last);
		}
	}

	log_info("rootfs grown to LBA %" PRIu64 " (%.1f MiB of %" PRIu64 " MiB card)",
		 new_last, (double)(new_last - le64toh(ent.first_lba) + 1) * ssz / MB(1),
		 bytes / MB(1));
	rc = 0;

out:
	free(entries);
	if (fd >= 0)
		close(fd);
	return rc;
}
