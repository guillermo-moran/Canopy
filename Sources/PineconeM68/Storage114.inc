// File-backed HFSX media for the 4A102 memory-disk driver. One private
// descriptor per board. The input disk and the guest kernel are read-only.
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#define DISK114_BYTES (UINT64_C(8) << 30)
enum {
    disk114_block = 4096,
    disk114_blocks = DISK114_BYTES / disk114_block,
    disk114_map = disk114_blocks / 8
};
enum { raw_slots = 4, raw_limit = m68_storage_staging / raw_slots };
typedef struct {
    uint32_t sp, uio, size;
    uint64_t offset;
    bool write;
} raw114;
typedef struct disk114 {
    int fd;
    int io_error;
    bool dirty;
    raw114 raw[raw_slots];
} disk114;

static uint32_t disk_be(const uint8_t *b) {
    return ((uint32_t)b[0] << 24) | ((uint32_t)b[1] << 16) | ((uint32_t)b[2] << 8) | b[3];
}
static void disk_put(uint8_t *b, uint32_t x) {
    b[0] = x >> 24;
    b[1] = x >> 16;
    b[2] = x >> 8;
    b[3] = x;
}
static bool disk_io(int fd, uint64_t off, uint8_t *dest, const uint8_t *src, size_t n) {
    if ((dest == NULL) == (src == NULL) || off > DISK114_BYTES || n > DISK114_BYTES - off) {
        errno = EINVAL;
        return false;
    }
    while (n) {
        ssize_t r = dest ? pread(fd, dest, n, (off_t)off) : pwrite(fd, src, n, (off_t)off);
        if (r < 0 && errno == EINTR) continue;
        if (r == 0) errno = EIO;
        if (r <= 0) return false;
        if (dest)
            dest += r;
        else
            src += r;
        n -= r;
        off += r;
    }
    return true;
}

// Only a failed backing-file transfer supplies a host errno. Guest mapping
// and request validation errors must not inherit unrelated filesystem errors.
static bool disk_transfer(disk114 *v, uint64_t off, uint8_t *dest, const uint8_t *src, size_t n) {
    if (disk_io(v->fd, off, dest, src, n)) return true;
    v->io_error = errno;
    return false;
}

static bool disk114_header(const uint8_t *vh, size_t bytes) {
    return disk_be(vh) == 0x48580005 && disk_be(vh + 40) == disk114_block &&
           (uint64_t)disk_be(vh + 44) * disk114_block == bytes && disk_be(vh + 48) <= disk_be(vh + 44) &&
           !(disk_be(vh + 4) & 0x2000) && !disk_be(vh + 12);
}

// Extend the allocation file in a second extent at the old end, leaving
// catalog, extents tree and every existing file's block numbers unchanged.
// Operate only on an empty temporary file. The caller publishes on success.
bool m68_make_storage_114(int fd, const uint8_t *seed, size_t bytes) {
    struct stat st;
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || (flags & O_APPEND) || (flags & O_ACCMODE) != O_RDWR || !seed ||
        bytes < 8 * disk114_block || bytes > ((size_t)m68_storage_seed_mib << 20) || fstat(fd, &st) || !S_ISREG(st.st_mode) ||
        st.st_size)
        return false;
    uint8_t vh[512];
    memcpy(vh, seed + 1024, sizeof vh);
    uint32_t total = disk_be(vh + 44), free_blocks = disk_be(vh + 48);
    uint8_t *fork = vh + 112;
    uint32_t first = disk_be(fork + 16), count = disk_be(fork + 20);
    if (!disk114_header(vh, bytes) || memcmp(vh, seed + bytes - 1024, 4) ||
        memcmp(vh + 40, seed + bytes - 1024 + 40, 8) || count == 0 ||
        count >= disk114_map / disk114_block || first == 0 || first >= total || count >= total - first ||
        count * disk114_block * 8 < total || disk_be(fork) ||
        disk_be(fork + 4) != count * disk114_block || disk_be(fork + 12) != count)
        return false;
    for (unsigned j = 24; j < 80; ++j)
        if (fork[j]) return false;
    const uint8_t *old = seed + first * disk114_block;
    uint32_t unused = 0;
    for (unsigned j = 0; j < total; ++j) {
        if (old[j >> 3] & (128u >> (j & 7))) continue;
        if (!j || j == total - 1 || (j >= first && j < first + count)) return false;
        ++unused;
    }
    if (unused != free_blocks) return false;
    uint8_t *map = calloc(1, disk114_map);
    if (!map) return false;
    uint32_t extra = disk114_map / disk114_block - count;
    // HFSX numbers allocation bits from the high bit. Retire the old
    // alternate header and clear the unused tail bits in the old bitmap.
    for (unsigned j = 0; j < total - 1; ++j)
        map[j >> 3] |= old[j >> 3] & (128u >> (j & 7));
    for (unsigned j = total; j < total + extra; ++j)
        map[j >> 3] |= 128u >> (j & 7);
    map[disk114_map - 1] |= 1;
    disk_put(vh + 44, disk114_blocks);
    disk_put(vh + 48, free_blocks + disk114_blocks - total - extra);
    disk_put(fork + 4, disk114_map);
    disk_put(fork + 12, disk114_map / disk114_block);
    disk_put(fork + 24, total);
    disk_put(fork + 28, extra);
    bool ok = !ftruncate(fd, DISK114_BYTES) && disk_io(fd, 0, NULL, seed, bytes - disk114_block) &&
              disk_io(fd, first * disk114_block, NULL, map, count * disk114_block) &&
              disk_io(fd, bytes, NULL, map + count * disk114_block, extra * disk114_block) &&
              disk_io(fd, 1024, NULL, vh, 512) && disk_io(fd, DISK114_BYTES - 1024, NULL, vh, 512) &&
              !fsync(fd);
    free(map);
    return ok;
}

bool m68_attach_storage_114(m68_machine *machine, int fd) {
    struct stat st;
    uint8_t vh[512];
    if (!machine || !machine->os_114 || !machine->active->engine || machine->active->volume ||
        machine->active->board.cpu.cycles || fstat(fd, &st) || !S_ISREG(st.st_mode) ||
        st.st_size != DISK114_BYTES || !disk_io(fd, 1024, vh, NULL, 512) ||
        !disk114_header(vh, DISK114_BYTES) || disk_be(vh + 112) || disk_be(vh + 116) != disk114_map ||
        disk_be(vh + 124) != disk114_map / disk114_block)
        return false;
    // The host checks the release kernel digest. Also check every Thumb
    // call return and continuation in the loaded board before enabling I/O.
    static const struct {
        uint32_t offset, word;
    } sites[] = {{0x6a9ea, 0x1c021c23}, {0x6a9f6, 0xb0026165}, {0x6aa84, 0x031b686b},
                 {0x6aab4, 0xa9051c30}, {0x6aad4, 0x42184653}, {0x6ac3a, 0xf0041c30},
                 {0x6ad3e, 0x46422100}, {0x6ad78, 0x60104642}};
    m68_instance *i = machine->active;
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || (flags & O_ACCMODE) != O_RDWR || (flags & O_APPEND) ||
        i->staging_size < m68_storage_staging || !in_ram(&i->board, i->staging_pa, m68_storage_staging))
        return false;
    for (size_t k = 0; k < sizeof sites / sizeof *sites; ++k) {
        uint32_t word;
        if (!m68_read_ram(machine, i->board.ram_base + sites[k].offset, &word, 4) ||
            word != sites[k].word)
            return false;
    }
    disk114 *disk = calloc(1, sizeof(*disk));
    if (!disk) return false;
    disk->fd = dup(fd);
    if (disk->fd < 0) {
        free(disk);
        return false;
    }
    machine->active->volume = disk;
    return true;
}

static bool disk_sync(disk114 *v) {
    if (!v || !v->dirty) return true;
    while (fsync(v->fd)) {
        if (errno != EINTR) return false;
    }
    v->dirty = false;
    return true;
}

bool m68_sync_storage_114(m68_machine *machine) { return machine && disk_sync(machine->active->volume); }

static bool disk_map(m68_instance *i, uint32_t va, bool write, uint32_t *pa) {
    return va >= 0xc0000000u &&
           !arm_mmu_translate(&i->board.cpu, va, write ? ARM_ACCESS_WRITE : ARM_ACCESS_READ, true, pa) &&
           in_ram(&i->board, *pa, 1);
}

static bool disk_word(m68_instance *i, uint32_t va, uint32_t *out) {
    uint32_t pa;
    if ((va & 3) || !disk_map(i, va, false, &pa) || !in_ram(&i->board, pa, 4)) return false;
    memcpy(out, i->board.ram + (pa - i->board.ram_base), 4);
    return true;
}

// The BPD receives only slice bodies. Recover the matching baseline AVC
// configuration from the MP4 headers the guest already requested from md0.
static void video_metadata(m68_video *v, int fd, uint64_t offset, const uint8_t *p, size_t size) {
    while (size) {
        const uint8_t *a = memchr(p, 'a', size);
        if (!a) return;
        size_t n = (size_t)(a - p);
        size -= n + 1;
        offset += n + 1;
        p = a + 1;
        if (offset < 5 || memcmp(p, "vcC", size < 3 ? size : 3)) continue;
        uint8_t box[16];
        if (!disk_io(fd, offset - 5, box, NULL, sizeof box) ||
            memcmp(box + 4, "avcC", 4) || box[8] != 1 || box[9] != 66 ||
            (box[12] & 0xfc) != 0xfc || box[13] != 0xe1) continue;
        unsigned length = disk_be(box);
        if (length < 20 || length > 8 + sizeof v->config) continue;
        uint8_t config[sizeof v->config];
        if (!disk_io(fd, offset + 3, config, NULL, length - 8)) continue;
        memcpy(v->config, config, length - 8);
        v->config_length = length - 8;
    }
}

static bool disk_move(m68_instance *i, uint32_t va, uint64_t offset, uint32_t size, bool read) {
    disk114 *v = i->volume;
    if (size > 1024 * 1024 || (uint64_t)va + size > UINT64_C(0x100000000) || offset > DISK114_BYTES ||
        size > DISK114_BYTES - offset)
        return false;
    if (!read) v->dirty = true;
    uint32_t cursor = va, left = size;
    while (left) {
        uint32_t pa, n = 1024 - (cursor & 1023);
        if (n > left) n = left;
        if (!disk_map(i, cursor, read, &pa) || !in_ram(&i->board, pa, n)) return false;
        uint8_t *ptr = i->board.ram + (pa - i->board.ram_base);
        if (!disk_transfer(v, offset, read ? ptr : NULL, read ? NULL : ptr, n)) return false;
        if (read && i->video) video_metadata(i->video, v->fd, offset, ptr, n);
        if (read) ram_written(i, ptr, n);
        left -= n;
        offset += n;
        cursor += n;
    }

    return true;
}

// The character device (/dev/rmd0) uses uiomove64 instead of buf_map.
// Keep user-memory translation, faults and residual accounting inside XNU.
// A blocked uiomove may yield to a different caller, so each outstanding
// request has a separate region inside the boot loader's reserved md0 RAM.
static bool disk_raw(m68_instance *i, bool returning) {
    uint32_t *r = i->board.cpu.r;
    uint32_t uio = r[4], sp = r[13], lo, hi;
    disk114 *v = i->volume;
    if (!disk_word(i, uio + 8, &lo) || !disk_word(i, uio + 12, &hi)) return false;
    uint64_t pos = ((uint64_t)hi << 32) | lo;
    // One stack frame can have only one uiomove in flight. Never pair a
    // later write with stale staging bytes, even if a free slot comes first.
    if (!returning) {
        for (unsigned n = 0; n < raw_slots; ++n)
            if (v->raw[n].sp == sp && v->raw[n].uio == uio) return false;
    }
    for (unsigned n = 0; n < raw_slots; ++n) {
        raw114 *op = &v->raw[n];
        uint8_t *buf = i->board.ram + (i->staging_pa - i->board.ram_base) + n * raw_limit;
        if (returning) {
            if (op->sp != sp || op->uio != uio) continue;
            op->sp = 0;
            if (r[0] || !op->write) return true;
            if (pos < op->offset || pos - op->offset > op->size ||
                !disk_transfer(v, op->offset, NULL, buf, pos - op->offset))
                return false;
            v->dirty = true;
            return true;
        }
        if (op->sp) continue;
        uint32_t rw, page, addrLo, addrHi;
        if (!disk_word(i, uio + 0x18, &rw) || rw > 1 || !disk_word(i, 0xc025f800, &page)) return false;
        uint32_t base = (r[6] & 4) ? i->staging_pa : i->staging_va;
        if (page != base >> 12 || !disk_word(i, sp, &addrLo) || !disk_word(i, sp + 4, &addrHi))
            return false;
        if ((((uint64_t)addrHi << 32) | addrLo) != pos + base) return true; // another md unit
        uint32_t size = r[0];
        if (size > raw_limit || pos > DISK114_BYTES || size > DISK114_BYTES - pos) break;
        if (!rw && size) {
            if (!disk_transfer(v, pos, buf, NULL, size)) return false;
            ram_written(i, buf, size);
        }
        *op = (raw114){sp, uio, size, pos, rw != 0};
        r[0] = base + n * raw_limit;
        r[1] = 0;
        r[2] = size;
        r[3] = uio;
        r[15] = 0xc006a9f2; // uiomove64
        return true;
    }
    if (!returning) {
        r[0] = 22; // guest EINVAL
        r[15] = 0xc006a9f6;
    }
    return true;
}

// 4A102's memory disk stores its capacity and transfer offset as 32-bit
// byte counts. Use the full block number that XNU keeps in the buffer.
static bool disk_service(m68_instance *i) {
    arm_cpu_t *cpu = &i->board.cpu;
    uint32_t *r = cpu->r, pc = r[15];
    if (pc != 0xc006aa84 && pc != 0xc006aad4 && pc != 0xc006ad3e && pc != 0xc006ad78 &&
        pc != 0xc006a9ea && pc != 0xc006a9f6)
        return true;
    // Each site follows a Thumb call. A decoded POP to its return PC can
    // train a direct link that skips the board on later visits. Discard
    // that incoming edge before executing or redirecting the continuation.
    // The disk is attached before the first instruction, so no previously
    // trained link can enter any of these six sites.
    pc32_begin_slice(i->engine);
    if ((cpu->cpsr & 0x3fu) != 0x33) return true; // Thumb supervisor only
    i->volume->io_error = 0;
    pc32_system_info info = pc32_system_status(i->engine);
    cpu->cp15.sctlr = info.sctlr;
    cpu->cp15.ttbr0 = info.ttbr0;
    cpu->cp15.ttbr1 = info.ttbr1;
    cpu->cp15.ttbcr = info.ttbcr;
    cpu->cp15.dacr = info.dacr;
    arm_mmu_tlb_flush(cpu);
    if (pc == 0xc006a9ea || pc == 0xc006a9f6) return disk_raw(i, pc == 0xc006a9f6);
    uint32_t md = 0xc025f800, bs;
    if (!disk_word(i, md + 12, &bs) || bs < 512 || bs > 65536 || (bs & (bs - 1))) return false;
    if (pc == 0xc006ad3e || pc == 0xc006ad78) {
        if (!r[5]) r[0] = (uint32_t)(DISK114_BYTES / bs);
        return true;
    }
    if (r[5] != md) return true; // leave other memory devices alone
    // XNU 933 buf.b_bcount and buf.b_blkno are at +0x30 and +0x48.
    uint32_t count, lo, hi;
    if (!disk_word(i, r[6] + 0x30, &count) || !disk_word(i, r[6] + 0x48, &lo) ||
        !disk_word(i, r[6] + 0x4c, &hi))
        return false;
    uint64_t offset = (uint64_t)lo * bs;
    if (hi || count > 1024 * 1024 || offset > DISK114_BYTES || count > DISK114_BYTES - offset) {
        if (pc != 0xc006aa84) return false;
        r[15] = 0xc006aa92; // native buf_seterror(EINVAL) + biodone
        return true;
    }
    if (pc == 0xc006aa84) {
        if ((((uint64_t)r[1] << 32) | r[0]) != offset) return false;
        r[4] = r[0];
        r[15] = 0xc006aab4; // buf_map
    } else {
        uint32_t dst;
        if (!disk_word(i, r[13] + 20, &dst) || !disk_move(i, dst, offset, count, (r[0] & 1) != 0))
            return false;
        r[15] = 0xc006ac3a; // buf_unmap, clear residual, biodone
    }
    return true;
}
