// 1A543a and 4A102 AppleMicron2020 on IIC1 and the AppleH1CamIn video path.
// Per-board state. All transfers and IRQ changes happen between guest slices
// or during that board's MMIO access, never on an AVFoundation callback.
enum { camera_base = 0x39700000, camera_irq = 15, camera_enable = 1u << 25 };

typedef struct m68_camera {
    uint16_t sensor[65536];
    uint16_t index, data;
    unsigned phase;
    uint32_t regs[1024], jpeg[1024];
    uint8_t sram[0x140000];
    size_t written;
    // BGRA scratch for sensor conversion and ImageIO. Allocated only on
    // boards with this device. The emulated DMA buffers stay two bytes/pixel.
    uint8_t pixels[1600 * 1200 * 4];
    unsigned command, drain;
    uint32_t shutter;
    bool resize, decoded;
    void *context;
    m68_camera_fn provider;
    unsigned slot;
    uint64_t deadline;
    bool irq;
    m68_camera_stats stats;
} m68_camera;

static bool sensor_start(void *opaque, bool read) {
    m68_camera *c = opaque;
    (void)read;
    c->phase = 0;
    return true;
}

static bool sensor_write(void *opaque, uint8_t value) {
    m68_camera *c = opaque;
    switch (c->phase++) {
        case 0: c->index = value << 8; break;
        case 1: c->index |= value; break;
        case 2: c->data = value << 8; break;
        default:
            c->sensor[c->index] = c->data | value;
            c->index += 2;
            c->phase = 2;
    }
    return true;
}

static uint8_t sensor_read(void *opaque) {
    m68_camera *c = opaque;
    uint16_t v = c->sensor[c->index];
    if (c->index == 0x3000) v = 0x1580; // model ID
    if (c->index == 0x3204) v = 3;      // standby and initialization complete
    if (!(c->phase++ & 1)) return v >> 8;
    c->index += 2;
    return v & 255;
}

bool m68_camera_connect(m68_machine *machine, m68_camera_fn provider, void *context) {
    if (!machine || !provider || !machine->active->engine) return false;
    m68_instance *i = machine->active;
    if (i->camera) return false;
    m68_camera *c = calloc(1, sizeof(*c));
    if (!c) return false;
    s5l_i2c_slave_t sensor = {.addr = 0x3c, .ctx = c, .start = sensor_start,
                             .write = sensor_write, .read = sensor_read};
    if (!s5l_i2c_attach(&i->board.i2c[1], &sensor)) { free(c); return false; }
    c->provider = provider;
    c->context = context;
    i->camera = c;
    return true;
}

m68_camera_stats m68_camera_status(const m68_machine *m) {
    return m && m->active->camera ? m->active->camera->stats : (m68_camera_stats){0};
}

static void camera_line(m68_instance *i, bool asserted) {
    s5l_vic_set_line(&i->board.vic[0], camera_irq, asserted);
    i->board.level_dirty = true;
    i->camera->irq = asserted;
}

// The real video SRAM would overlap the expanded guest RAM. The staged
// device tree moves its 1280 KiB window into the gap before the boot ROM.
enum { jpeg_base = 0x39000000, camera_sram = 0x1f000000, camera_sram_size = 0x140000 };

static bool camera_mmio(uint32_t pa) {
    return pa - camera_base < 0x1000 || pa - jpeg_base < 0x1000 ||
           pa - camera_sram < camera_sram_size;
}

static uint32_t camera_read(m68_instance *i, uint32_t pa, unsigned width) {
    m68_camera *c = i->camera;
    if (pa - camera_sram < camera_sram_size) {
        uint32_t value = 0;
        if (width <= 4 && pa - camera_sram <= camera_sram_size - width)
            memcpy(&value, c->sram + (pa - camera_sram), width);
        return value;
    }
    if (width != 4 || (pa & 3)) return 0;
    if (pa - camera_base < 0x1000) return c->regs[(pa - camera_base) / 4];
    uint32_t result = c->jpeg[(pa - jpeg_base) / 4];
    if (pa == jpeg_base + 0x20) {
        c->jpeg[0x20/4] = 0;
        s5l_vic_set_line(&i->board.vic[1], 18, false);
        i->board.level_dirty = true;
    }
    return result;
}

static void jpeg_done(m68_instance *i, bool success) {
    m68_camera *c = i->camera;
    if (!success) ++c->stats.rejected;
    c->jpeg[0x20/4] = success ? 0x40 : 0x08;
    s5l_vic_set_line(&i->board.vic[1], 18, true);
    i->board.level_dirty = true;
}

// The sensor and codec exchange packed 4:2:2 data in guest RAM. Use
// full-range BT.601 for the conversion and share chroma between neighbours.
enum { still_bytes = 1600 * 1200 * 2 };
static uint8_t clamp_byte(int x) { return x < 0 ? 0 : x > 255 ? 255 : (uint8_t)x; }

static void camera_pack(const uint8_t *p, uint8_t *dst) {
    for (unsigned offset = 0; offset < still_bytes; offset += 4, p += 8, dst += 4) {
        int r = p[2] + p[6], g = p[1] + p[5], b = p[0] + p[4];
        dst[0] = clamp_byte(128 + ((-43*r - 85*g + 128*b) >> 9));
        dst[1] = (77*p[2] + 150*p[1] + 29*p[0]) >> 8;
        dst[2] = clamp_byte(128 + ((128*r - 107*g - 21*b) >> 9));
        dst[3] = (77*p[6] + 150*p[5] + 29*p[4]) >> 8;
    }
}

static void camera_unpack(const uint8_t *src, uint8_t *dst, unsigned w, unsigned h) {
    for (unsigned y = 0; y < h; ++y) {
        const uint8_t *row = src + (y * 1200 / h) * 3200;
        for (unsigned x = 0; x < w; ++x, dst += 4) {
            unsigned col = x * 1600 / w;
            const uint8_t *p = row + (col / 2) * 4;
            int luma = p[1 + (col & 1)*2], u = p[0] - 128, v = p[2] - 128;
            dst[0] = clamp_byte(luma + ((454 * u) >> 8));
            dst[1] = clamp_byte(luma - ((88 * u + 183 * v) >> 8));
            dst[2] = clamp_byte(luma + ((359 * v) >> 8));
            dst[3] = 255;
        }
    }
}

static void camera_dirty(s5l8900_t *m, uint8_t *dst, uint32_t bytes) {
    if (m->bus.ram_written) m->bus.ram_written(m->bus.ctx, dst, bytes);
}

static void jpeg_command(m68_instance *i, unsigned command) {
    m68_camera *c = i->camera;
    bool decode = (c->jpeg[0] & 8) != 0;
    if (c->jpeg[0x58/4] != camera_sram) { jpeg_done(i, false); return; }
    uint32_t address = c->jpeg[0x50/4];
    s5l8900_t *m = &i->board;
    bool valid = !(address & 3) && in_ram(m, address, still_bytes);
    if (!decode) {
        size_t bytes = 0;
        if (command == 0x70 && c->shutter && c->jpeg[0x14/4] == 1600 &&
            c->jpeg[0x10/4] == 1200 && valid && address == c->shutter) {
            camera_unpack(m->ram + (address - m->ram_base), c->pixels, 1600, 1200);
            bytes = c->provider(c->context, m68_camera_encode, c->sram, sizeof(c->sram),
                                c->pixels, sizeof(c->pixels));
        }
        if (bytes > sizeof(c->sram)) bytes = 0;
        c->jpeg[0x18/4] = (uint32_t)bytes;
        if (bytes) ++c->stats.captures;
        jpeg_done(i, bytes > 0);
        return;
    }
    // The driver asks for dimensions before allocating the output buffer.
    // Only the original sensor resolution is supported by this profile.
    if (command == 0x70) {
        c->decoded = c->written >= 4 && c->sram[0] == 0xff && c->sram[1] == 0xd8 &&
            c->provider(c->context, m68_camera_decode, c->pixels, sizeof(c->pixels),
                        c->sram, c->written) == sizeof(c->pixels);
        c->jpeg[0x14/4] = c->decoded ? 1600 : 0;
        c->jpeg[0x10/4] = c->decoded ? 1200 : 0;
        jpeg_done(i, c->decoded);
    } else if (c->decoded && valid) {
        c->decoded = false;
        uint8_t *dst = m->ram + (address - m->ram_base);
        camera_pack(c->pixels, dst);
        camera_dirty(m, dst, still_bytes);
        ++c->stats.decoded;
        jpeg_done(i, true);
    } else {
        jpeg_done(i, false);
    }
}

static void camera_write(m68_instance *i, uint32_t pa, unsigned width, uint32_t value) {
    m68_camera *c = i->camera;
    if (pa - camera_sram < camera_sram_size) {
        unsigned offset = pa - camera_sram;
        if (width <= 4 && offset <= camera_sram_size - width) {
            memcpy(c->sram + offset, &value, width);
            if (!offset || offset + width > c->written) c->written = offset + width;
        }
        return;
    }
    if (width != 4 || (pa & 3)) return;
    if (pa - jpeg_base < 0x1000) {
        unsigned off = pa - jpeg_base;
        c->jpeg[off/4] = value;
        if (off == 0x78 && value == 1) {
            c->decoded = false;
            c->command = 0;
        }
        if ((off == 0x70 || off == 0x74) && value == 1) c->command = off;
        return;
    }
    unsigned off = pa - camera_base;
    uint32_t previous = c->regs[off/4];
    c->regs[off/4] = value;
    if (off == 8 && (value & 0xc0000)) {
        c->regs[0x64/4] = 0;
        camera_line(i, false);
    }
    if (off == 0xc0) {
        // The driver disables the producer first, then drains the FIFO.
        c->stats.streaming = false;
        c->slot = 0;
        if ((value & 0x82000000) == 0x82000000) {
            c->drain = 0;
            c->stats.streaming = c->regs[0x54/4] == 0x01900130;
            c->deadline = i->board.timer.ticks + 200000;
        } else if (value & camera_enable) {
            if (previous & 0x80000000) c->drain = 2;
        } else {
            c->drain = 0;
            camera_line(i, false);
        }
    }
    if (off == 0xfc && value == 0x20b9) c->resize = true;
}

static void camera_frame_done(m68_instance *i) {
    m68_camera *c = i->camera;
    c->slot = (c->slot + 1) & 3;
    c->regs[0x64/4] = (c->slot << 26) | 0x2000;
    camera_line(i, true);
}

static void camera_tick(m68_instance *i) {
    m68_camera *c = i->camera;
    s5l8900_t *m = &i->board;
    if (c->command) {
        unsigned command = c->command;
        c->command = 0;
        jpeg_command(i, command);
    }
    if (c->irq) return;
    uint32_t control = c->regs[0xc0/4];
    bool resize = c->resize;
    if (!resize) {
        if (!(control & camera_enable) || m->timer.ticks < c->deadline) return;
        if (!(control & 0x80000000)) {
            if (!c->drain) return;
            // Signal the pending FIFO completions without writing to buffers
            // the guest may already have unmapped or returned to the allocator.
            --c->drain;
            c->deadline = m->timer.ticks + 400000;
            camera_frame_done(i);
            return;
        }
    }
    c->deadline = m->timer.ticks + 400000; // 15 Hz at 6 MHz
    c->resize = false;
    uint32_t geometry = c->regs[0x54/4];
    uint32_t address = c->regs[6 + c->slot];
    uint32_t bytes = 0;
    unsigned w = (c->regs[0x48/4] >> 16) & 0x1fff, h = c->regs[0x48/4] & 0x1fff;
    uint32_t src = c->regs[0xd4/4];
    if (resize) {
        if (w <= 1600 && h <= 1200 && w * h == c->regs[0x5c/4] &&
            in_ram(m, src, still_bytes) && (address >= src + still_bytes ||
                                           src >= address + w*h*4))
            bytes = w*h*4;
    } else if (geometry == 0x01900130) {
        bytes = 304 * 400 * 4;
        c->shutter = 0;
    } else if (geometry == 0x064004b0) {
        bytes = still_bytes;
    }
    if (!bytes || (address & 3) || !in_ram(m, address, bytes)) {
        ++c->stats.rejected;
        return;
    }
    uint8_t *dst = m->ram + (address - m->ram_base);
    if (resize) {
        camera_unpack(m->ram + (src - m->ram_base), dst, w, h);
        camera_dirty(m, dst, bytes);
    } else if (bytes == still_bytes) {
        if (!c->shutter) {
            if (c->provider(c->context, m68_camera_shutter, c->pixels, sizeof(c->pixels),
                            NULL, 0) != sizeof(c->pixels)) {
                ++c->stats.rejected;
                return;
            }
            camera_pack(c->pixels, dst);
            camera_dirty(m, dst, bytes);
            c->shutter = address;
        }
    } else {
        if (c->provider(c->context, m68_camera_preview, dst, bytes, NULL, 0) != bytes) {
            ++c->stats.rejected;
            return;
        }
        camera_dirty(m, dst, bytes);
        ++c->stats.frames;
    }
    camera_frame_done(i);
}
