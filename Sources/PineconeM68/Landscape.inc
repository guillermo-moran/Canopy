// Rotated MBX2D layers and projected album covers in the 320x480 framebuffer.
// The producer has already divided the screen positions by W. Its four
// reciprocal depths interpolate linearly across the two strip triangles.
#include <math.h>

typedef struct { float x, y, w, u, v; } m68_vertex;
typedef struct { uint32_t left, top, width, height; } m68_viewport;

static bool m68_landscape_clip(s5l_mbx_t *m, const arm_bus_t *bus, const char **why,
                                float x0, float y0, float x1, float y1, m68_viewport *out);

static float m68_area(m68_vertex a, m68_vertex b, float x, float y) {
    return (b.x - a.x) * (y - a.y) - (b.y - a.y) * (x - a.x);
}

static bool m68_interpolate(m68_vertex a, m68_vertex b, m68_vertex c,
                            float x, float y, float *u, float *v) {
    float s = m68_area(b,c,x,y), t = m68_area(c,a,x,y), r = m68_area(a,b,x,y);
    if ((s < 0 || t < 0 || r < 0) && (s > 0 || t > 0 || r > 0)) return false;
    s *= a.w; t *= b.w; r *= c.w;
    float total = s + t + r;
    if (!total) return false;
    *u = (s * a.u + t * b.u + r * c.u) / total;
    *v = (s * a.v + t * b.v + r * c.v) / total;
    return true;
}

// During a rotation Safari draws its separator as a narrow solid strip.
// Require a rectangular transform, then let the regular solid decoder
// check the scissor, normalized coordinates, parameters and tile records.
static bool m68_rotated_solid(const uint32_t *record, m68_vertex p[4],
                              float *left, float *top, float *right, float *bottom) {
    *left = *top = 4096;
    *right = *bottom = -4096;
    for (unsigned i = 0; i < 4; i++) {
        p[i] = (m68_vertex){ .w = 1 };
        if (!mbx_3d_word_to_finite_float(record[5+2*i], &p[i].x) ||
            !mbx_3d_word_to_finite_float(record[6+2*i], &p[i].y) ||
            fabsf(p[i].x) > 4096 || fabsf(p[i].y) > 4096) return false;
        *left = fminf(*left, p[i].x); *right = fmaxf(*right, p[i].x);
        *top = fminf(*top, p[i].y); *bottom = fmaxf(*bottom, p[i].y);
    }
    float dx = p[1].x - p[0].x, dy = p[1].y - p[0].y;
    float ex = p[2].x - p[0].x, ey = p[2].y - p[0].y;
    float area = dx * ey - dy * ex;
    return area > 0 && fabsf(dx * ex + dy * ey) < 0.001f * area &&
        fabsf(p[3].x - p[2].x - dx) < 0.001f && fabsf(p[3].y - p[2].y - dy) < 0.001f;
}

// Match the square, twiddled iPod thumbnails written by GuestMediaArtwork.
static unsigned m68_interleave(unsigned x) {
    x = (x | (x << 4)) & 0x0f0fu;
    x = (x | (x << 2)) & 0x3333u;
    return (x | (x << 1)) & 0x5555u;
}

static uint32_t m68_texel(const uint8_t *src, unsigned pitch, unsigned x, unsigned y,
                          bool packed, bool twiddled) {
    unsigned index = twiddled ? (m68_interleave(x) << 1) | m68_interleave(y) : y * pitch + x;
    if (!packed) return mbx_load_le32(src + index * 4);
    uint16_t p = mbx_load_le16(src + index * 2);
    return 0xff000000u | mbx_expand_5_to_8(p) |
           (uint32_t)mbx_expand_5_to_8(p >> 5) << 8 | (uint32_t)mbx_expand_5_to_8(p >> 10) << 16;
}

extern void m68_video_texture(const arm_bus_t *, uint8_t *, unsigned, unsigned);

static unsigned m68_video_byte(int v) {
    return v < 0 ? 0 : v > 255 * 256 ? 255 : (unsigned)v >> 8;
}

// iPod's compact movie sampler takes 4:2:2 UYVY, with limited-range
// BT.601 levels. Expand backwards in the staged buffer before filtering.
static void m68_unpack_movie(uint8_t *src, unsigned pixels) {
    while (pixels) {
        pixels -= 2;
        uint8_t *pair = src + pixels * 2;
        int u = pair[0] - 128, v = pair[2] - 128;
        int y[] = { pair[1] - 16, pair[3] - 16 };
        for (unsigned k = 0; k < 2; ++k) {
            int l = 298 * y[k] + 128;
            uint8_t *dst = src + (pixels + k) * 4;
            dst[0] = m68_video_byte(l + 516 * u);
            dst[1] = m68_video_byte(l - 100 * u - 208 * v);
            dst[2] = m68_video_byte(l + 409 * v);
            dst[3] = 255;
        }
    }
}

static bool m68_landscape_draw(s5l_mbx_t *m, const arm_bus_t *bus, const uint32_t *q,
                               bool compact, bool tile_edge, const char **why, uint32_t *count) {
    if (why) *why = "invalid landscape texture";
    unsigned tw = 8u << ((q[1] >> 24) & 7), th = 8u << ((q[1] >> 20) & 15);
    unsigned pitch = (((q[2] >> 16) & 0xfc) | ((q[1] & 1) << 1)) * 4;
    uint32_t header = q[1] & ~0x07f00001u;
    bool movie = compact && header == 0xa0030000u && (q[2] >> 24) == 0x8e;
    if (!pitch || (q[2] & 0x7f000000u) != 0x0e000000u ||
        (movie ? (pitch > 640 || tw > 1024 || th > 1024 || q[24] != 0xff000000u)
               : (pitch > 512 || tw > 512 || th > 512))) return false;
    bool twiddled = !compact && q[3] == 0xcd206c40u &&
        (tw == 128 || tw == 256) && th == tw && pitch * 2 == tw && header == 0xa0018000u;
    // During the transition to Now Playing the 320px portrait artwork
    // replaces the gallery thumbnail while the cover is still turning.
    bool portrait = !compact && q[3] == 0xcd206c40u && q[1] == 0xa6600000u &&
        (q[2] & ~MBX_3D_ADDRESS_MASK) == 0x8e500000u;
    bool packed = twiddled || portrait || (compact && header == 0xa0000000u &&
        ((tw == 512 && th == 512 && pitch == 304) || (tw == 64 && th == 64 && pitch == 56)));
    if (!movie && !packed && header != 0xa0018000u) return false;
    if (twiddled) pitch = tw;
    uint32_t source = mbx_3d_decode_address(q[2]), target = m->reg[S5L_MBX_FBSTART / 4];
    if (!source) return false;
    if (tile_edge) {
        if (q[25] || q[30] || q[35] != q[40] || q[26] != q[36] || q[31] != q[41] ||
            q[26] != mbx_3d_float_to_word(96.f / 128) || q[8] != q[10] || q[12] != q[14] ||
            q[9] != q[13] || q[11] != q[15]) return false;
    } else if (q[25] != q[35] || q[30] != q[40] || q[26] != q[31] || q[36] != q[41]) {
        return false;
    }
    m68_vertex p[4];
    float x0 = 4096, y0 = 4096, x1 = -4096, y1 = -4096;
    for (unsigned i = 0; i < 4; ++i) {
        unsigned n = 24 + 5*i;
        // Safari's edge tiles list the two left vertices first.
        unsigned index = tile_edge ? ((i & 1) << 1) | (i >> 1) : i;
        m68_vertex *a = &p[index];
        if (q[n] != q[24] || (q[n] & 0xffffff) ||
            !mbx_3d_word_to_finite_float(q[8+2*i], &a->x) ||
            !mbx_3d_word_to_finite_float(q[9+2*i], &a->y) ||
            !mbx_3d_word_to_nonnegative_float(q[20+i], &a->w) ||
            !mbx_3d_word_to_nonnegative_float(q[n+1], &a->u) ||
            !mbx_3d_word_to_nonnegative_float(q[n+2], &a->v) ||
            a->w < 0.25f || a->w > 4 || (!packed && a->w != 1) ||
            fabsf(a->x) > 2048 || fabsf(a->y) > 2048 || a->u > 1 || a->v > 1 ||
            (!compact && (q[n+3] != mbx_3d_float_to_word(a->x / 1024) ||
                          q[n+4] != mbx_3d_float_to_word(a->y / 1024)))) return false;
        a->u *= tw;
        a->v *= th;
        // Filtering clamps the extra covered column to the last mapped
        // texel. Never sample the following row as part of this one.
        if (a->u > pitch + (unsigned)tile_edge) return false;
        x0 = fminf(x0, a->x); x1 = fmaxf(x1, a->x);
        y0 = fminf(y0, a->y); y1 = fmaxf(y1, a->y);
    }
    if (tile_edge && (x1 - x0 != 97 || p[2].v >= 96 || y1 - y0 != 96 - p[2].v))
        return false;
    if (q[20] != q[22] || q[21] != q[23] ||
        (p[1].u == p[0].u && p[2].v == p[0].v) ||
        (portrait && (p[0].u != 0.5f || p[0].v != 0.5f ||
                      p[1].u != 319.5f || p[2].v != 319.5f)) ||
        (twiddled && (p[0].u != 0.5f || p[0].v != 0.5f ||
                       p[1].u != tw - 0.5f || p[2].v != th - 0.5f))) return false;
    // Reflection reverses winding. Folded or degenerate strips are invalid.
    float area = m68_area(p[0],p[1],p[2].x,p[2].y);
    if (area * m68_area(p[2],p[1],p[3].x,p[3].y) <= 0 ||
        area * m68_area(p[0],p[1],p[3].x,p[3].y) <= 0 ||
        area * m68_area(p[0],p[3],p[2].x,p[2].y) <= 0) return false;
    m68_viewport box;
    if (!m68_landscape_clip(m, bus, why, x0, y0, x1, y1, &box)) return false;
    // Snapshot every sampled source row and every destination row before
    // committing. A source and framebuffer may share GART mappings.
    // The opposite Home-button orientation reverses both UV axes.
    unsigned rows = (unsigned)ceilf(fmaxf(p[0].v, p[2].v));
    if (movie) {
        float columns = fmaxf(p[0].u, p[1].u) + 0.5f;
        if (!rows || rows > 640 || rows * pitch > 640 * 480 ||
            fminf(p[0].u, p[1].u) != 0.5f || fminf(p[0].v, p[2].v) != 0.5f ||
            columns != floorf(columns) || columns < 2 || columns + 15 < pitch ||
            fmaxf(p[0].v, p[2].v) != rows - 0.5f) return false;
    }
    if (!rows) rows = 1;
    unsigned stride = pitch * (packed ? 2u : 4u), bytes = stride * rows;
    unsigned row_bytes = box.width * 4;
    uint64_t first = (uint64_t)target + box.top * MBX_3D_TARGET_STRIDE + box.left * 4;
    if (first + box.height * MBX_3D_TARGET_STRIDE > UINT32_MAX ||
        (uint64_t)source + bytes > UINT32_MAX) return false;
    uint8_t *src = malloc(bytes + row_bytes * box.height);
    if (!src) return false;
    uint8_t *dst = src + bytes;
    bool ok = mbx_gart_read(m, bus, source, src, movie ? bytes / 2 : bytes, why);
    for (unsigned y = 0; ok && y < box.height; y++)
        ok = mbx_gart_read(m, bus, (uint32_t)first + y * MBX_3D_TARGET_STRIDE,
                           dst + y * row_bytes, row_bytes, why);
    if (ok && movie) {
        m68_video_texture(bus, src, pitch, rows);
        m68_unpack_movie(src, pitch * rows);
    }
    uint32_t drawn = 0;
    for (unsigned y = 0; ok && y < box.height; y++) {
        float cy = box.top + y + 0.5f;
        for (unsigned x = 0; x < box.width; x++) {
            float cx = box.left + x + 0.5f, u, v;
            // Evaluate the shared edge in the same order in both triangles
            // so single-precision rounding cannot leave a crack.
            if (!m68_interpolate(p[0],p[1],p[2],cx,cy,&u,&v) &&
                !m68_interpolate(p[1],p[2],p[3],cx,cy,&u,&v)) continue;
            struct mbx_bilinear_axis a, b;
            if (!mbx_bilinear_coordinate(u, pitch, &a) || !mbx_bilinear_coordinate(v, rows, &b)) {
                ok = false;
                break;
            }
            uint32_t l = mbx_linear_bgra8(m68_texel(src,pitch,a.first,b.first,packed,twiddled),
                                           m68_texel(src,pitch,a.first,b.second,packed,twiddled), b.weight);
            uint32_t r = mbx_linear_bgra8(m68_texel(src,pitch,a.second,b.first,packed,twiddled),
                                           m68_texel(src,pitch,a.second,b.second,packed,twiddled), b.weight);
            uint32_t colour = mbx_linear_bgra8(l, r, a.weight);
            uint8_t *dest = dst + y * row_bytes + 4*x;
            if (!compact) {
                colour = mbx_modulate_vertex_alpha(colour, q[24] >> 24);
                colour = mbx_source_over_clamped(mbx_load_le32(dest), colour);
            }
            memcpy(dest, &colour, 4);
            ++drawn;
        }
    }
    for (unsigned y = 0; ok && y < box.height; ++y)
        ok = mbx_gart_write(m, bus, (uint32_t)first + y * MBX_3D_TARGET_STRIDE,
                            dst + y * row_bytes, row_bytes, why);
    free(src);
    if (ok && count) *count = drawn;
    return ok;
}
