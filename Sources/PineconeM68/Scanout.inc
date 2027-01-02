// One shadow image per displayed board. Reusable output slots can be several
// generations apart, so each tile remembers its most recent actual change.
enum { panel_w = 320, panel_h = 480, tile = 16, cols = panel_w / tile, rows = panel_h / tile };
typedef struct m68_scanout {
    uintptr_t start, end;
    uint32_t stride, bpp, window, format, order;
    uint32_t dirty[rows];
    uint64_t generation, changed[rows][cols];
    uint32_t bgra[panel_h][panel_w];
} m68_scanout;

static inline void mark_scanout(m68_scanout *s, uintptr_t address, uint32_t len) {
    if (address >= s->end || (address < s->start && s->start - address >= len)) return;
    uintptr_t first = address > s->start ? address - s->start : 0;
    uintptr_t last = len >= s->end - address ? s->end - s->start - 1 :
                     (address + len - 1) - s->start;
    unsigned y0 = (unsigned)(first / s->stride), y1 = (unsigned)(last / s->stride);
    if (y0 == y1) {
        unsigned left = (unsigned)(first % s->stride) / (tile * s->bpp);
        unsigned right = (unsigned)(last % s->stride) / (tile * s->bpp);
        if (left >= cols) return;
        if (right >= cols) right = cols - 1;
        s->dirty[y0 / tile] |= ((1u << (right + 1)) - 1) & (~0u << left);
    } else {
        for (unsigned y = y0 / tile; y <= y1 / tile; ++y) s->dirty[y] = (1u << cols) - 1;
    }
}

static bool read_tile(m68_scanout *s, unsigned x, unsigned y) {
    uint32_t diff = 0;
    for (unsigned r = y; r < y + tile; ++r) {
        const uint8_t *p = (const uint8_t *)s->start + r * s->stride + x * s->bpp;
        uint32_t *out = s->bgra[r] + x;
        if (s->bpp == 4) {
            for (unsigned k = 0; k < tile; ++k) {
                uint32_t bgra;
                memcpy(&bgra, p + 4 * k, sizeof bgra);
                bgra |= 0xff000000u;
                diff |= out[k] ^ bgra;
                out[k] = bgra;
            }
        } else {
            for (unsigned k = 0; k < tile; ++k) {
                uint32_t v = p[2*k] | (p[2*k+1] << 8);
                unsigned red = v >> 11, green = v >> 5 & 63, blue = v & 31;
                uint32_t bgra = 0xff000000u | (red << 19) | ((red >> 2) << 16) |
                    (green << 10) | ((green >> 4) << 8) | (blue << 3) | (blue >> 2);
                diff |= out[k] ^ bgra;
                out[k] = bgra;
            }
        }
    }
    return diff != 0;
}

m68_display_events m68_read_display_events(const m68_machine *machine) {
    const s5l_clcd_t *c = &machine->active->board.clcd;
    const s5l_mbx_telemetry_t *gpu = &machine->active->board.mbx_telemetry;
    return (m68_display_events){ c->updates, c->frames, gpu->completed_3d, gpu->rejected_3d };
}

bool m68_update_bgra(m68_machine *machine, void *slot, size_t capacity,
                     uint64_t previous, m68_frame_update *update) {
    if (!machine || !slot || !update || capacity < panel_w * panel_h * 4) return false;
    m68_instance *i = machine->active;
    s5l8900_t *m = &i->board;
    if (!i->scanout && !(i->scanout = calloc(1, sizeof(m68_scanout)))) return false;
    m68_scanout *s = i->scanout;
    uint32_t fb, w, h, stride, fmt, order;
    unsigned window = s5l_clcd_active_window(&m->clcd);
    if (!s5l_clcd_window(&m->clcd, window, &fb, &w, &h, &stride, &fmt, &order) ||
        w != panel_w || h != panel_h) {
        s->end = 0;
        // 4A102 switches off both the touch controller and the LCD on sleep.
        // A retained Metal drawable would keep showing an unresponsive slider.
        // Publish black once. A transient window change alone is not sleep.
        if (!machine->os_114 || m->mtz1.powered || window != CLCD_WIN_NONE ||
            !s->generation || s->window == CLCD_WIN_NONE) return false;
        s->window = CLCD_WIN_NONE;
        ++s->generation;
        for (unsigned y = 0; y < panel_h; ++y)
            for (unsigned x = 0; x < panel_w; ++x) s->bgra[y][x] = 0xff000000u;
        // All reusable slots must drop their pre-sleep pixels on next use.
        for (unsigned y = 0; y < rows; ++y)
            for (unsigned x = 0; x < cols; ++x) s->changed[y][x] = s->generation;
        memcpy(slot, s->bgra, sizeof s->bgra);
        *update = (m68_frame_update){
            .generation = s->generation, .changed_tiles = rows * cols,
            .copied_bytes = sizeof s->bgra, .width = panel_w, .height = panel_h, .full = true
        };
        return true;
    }
    uint32_t bpp = CLCD_FMT_IS_32BPP(fmt) ? 4 : 2;
    uint64_t need = (uint64_t)(panel_h - 1) * stride + panel_w * bpp;
    if (stride < panel_w * bpp || need > m->ram_size || !in_ram(m, fb, (size_t)need)) {
        s->end = 0;
        return false;
    }
    uintptr_t start = (uintptr_t)(m->ram + (fb - m->ram_base));
    bool layout = !s->end || start != s->start || stride != s->stride ||
                  window != s->window || fmt != s->format || order != s->order;
    s->window = window;
    s->format = fmt;
    s->order = order;
    s->stride = stride;
    s->bpp = bpp;
    s->start = start;
    s->end = start + need;
    unsigned changes = 0;
    uint64_t next = s->generation + 1;
    for (unsigned y = 0; y < rows; ++y) {
        uint32_t bits = layout || !i->engine ? (1u << cols) - 1 : s->dirty[y];
        s->dirty[y] = 0;
        while (bits) {
            unsigned x = __builtin_ctz(bits);
            bits &= bits - 1;
            if (read_tile(s, x * tile, y * tile)) {
                s->changed[y][x] = next;
                ++changes;
            }
        }
    }
    if (!changes) return false;
    // Flips require a complete comparison, but the shadow and every slot
    // are always in the same 320x480 opaque BGRA coordinate system.
    if (!previous || previous > s->generation) previous = 0;
    s->generation = next;
    unsigned copied = 0, x0 = cols, x1 = 0, y0 = rows, y1 = 0;
    if (!previous || changes == rows * cols) {
        memcpy(slot, s->bgra, sizeof s->bgra);
        copied = sizeof s->bgra;
        x0 = y0 = 0;
        x1 = cols;
        y1 = rows;
    } else {
        for (unsigned y = 0; y < rows; ++y) {
            for (unsigned x = 0; x < cols; ) {
                if (s->changed[y][x] <= previous) { ++x; continue; }
                unsigned left = x++;
                while (x < cols && s->changed[y][x] > previous) ++x;
                if (left < x0) x0 = left;
                if (x > x1) x1 = x;
                if (y < y0) y0 = y;
                y1 = y + 1;
                unsigned bytes = (x - left) * tile * 4;
                for (unsigned r = y * tile; r < (y + 1) * tile; ++r)
                    memcpy((uint8_t *)slot + (r * panel_w + left * tile) * 4,
                           &s->bgra[r][left * tile], bytes);
                copied += bytes * tile;
            }
        }
    }
    *update = (m68_frame_update){
        .generation = next, .changed_tiles = changes, .copied_bytes = copied,
        .x = x0 * tile, .y = y0 * tile, .width = (x1 - x0) * tile, .height = (y1 - y0) * tile,
        .full = copied == sizeof s->bgra
    };
    return true;
}
