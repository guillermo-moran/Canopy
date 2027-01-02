// Included at the validated rectangle stage of the pinned MBX renderer.
// Keep every original packet, GART and commit check. Only staged pixels
// are passed to the optional renderer. A failed batch replays on the CPU.
extern bool m68_render_jobs(const arm_bus_t *, const m68_raster_job *, unsigned);

static void m7_cpu(const m68_raster_job *job) {
    uint32_t count = job->width * job->height;
    uint8_t *dst = job->destination;
    if (job->operation == m68_copy) {
        memcpy(dst, job->source, (size_t)count * 4);
        return;
    }
    for (uint32_t i = 0; i < count; ++i, dst += 4) {
        uint32_t value = job->colour;
        if (job->operation == m68_unpack1555) {
            uint16_t p = mbx_load_le16(job->source + i * 2);
            value = mbx_expand_5_to_8(p) | ((uint32_t)mbx_expand_5_to_8(p >> 5) << 8) |
                    ((uint32_t)mbx_expand_5_to_8(p >> 10) << 16) | ((p & 0x8000u) ? 0xff000000u : 0);
        } else if (job->operation != m68_fill) {
            value = mbx_load_le32(job->source + i * 4);
            if (job->operation == m68_global_over)
                value = mbx_modulate_vertex_alpha(value | 0xff000000u, job->colour);
            value = mbx_source_over_clamped(mbx_load_le32(dst), value);
        }
        for (unsigned k = 0; k < 4; ++k) dst[k] = (uint8_t)(value >> (k * 8));
    }
}

// Sources are snapshots. Overlapping writes still have independent output
// buffers. A blend that reads a previous rectangle flushes before staging it.
static void m7_flush(const arm_bus_t *bus, struct mbx_2d_job *jobs, unsigned count) {
    m68_raster_job work[16];
    unsigned used = 0, pixels = 0;
    for (unsigned i = 0; i < count; ++i) {
        struct mbx_2d_job *p = jobs + i;
        if (p->metal_op) {
            work[used++] = (m68_raster_job){
                .operation = p->metal_op, .width = p->width, .height = p->height,
                .src_width = p->width, .src_height = p->height, .colour = p->metal_colour,
                .source = p->metal_source, .destination = p->pixels
            };
            pixels += p->width * p->height;
            p->metal_op = 0;
        }
        if (used && (used == 16 || pixels >= 320 * 480 || i + 1 == count)) {
            if (!m68_render_jobs(bus, work, used))
                for (unsigned k = 0; k < used; ++k) m7_cpu(work + k);
            used = pixels = 0;
        }
    }
}

static bool m7_copy(s5l_mbx_t *m, const arm_bus_t *bus, struct mbx_2d_job *job,
                    uint32_t start, uint32_t stride, uint32_t bytes, uint32_t height,
                    bool bgra, const char **why) {
    job->metal_source = malloc((size_t)bytes * height);
    if (!job->metal_source) return false;
    for (unsigned y = 0; y < height; ++y) {
        if (!mbx_gart_read(m, bus, start + y * stride, job->metal_source + bytes * y, bytes, why)) {
            free(job->metal_source);
            job->metal_source = NULL;
            return false;
        }
    }
    job->metal_op = bgra ? m68_copy : m68_unpack1555;
    return true;
}
