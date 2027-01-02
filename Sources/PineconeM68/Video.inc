// 4A102 AppleH264BPD. The guest owns playback, demuxing, timing and
// presentation. DMA descriptors point just past each slice's header.
enum { h264_base = 0x39800000, h264_edge = 0x38e02000, h264_irq = 3,
       h264_max_bytes = 1 << 20, h264_max_pixels = 640 * 480, h264_depth = 2 };
typedef struct m68_video {
    m68_video_fn decode;
    void *context;
    uint32_t regs[72], edge[4];
    uint8_t config[1024];
    unsigned config_length;
    uint8_t coded[h264_max_bytes], planar[h264_max_pixels * 3/2];
    uint8_t queue[h264_depth][h264_max_pixels * 3/2];
    unsigned width, height, tail, pending;
    uint64_t last_decode;
    m68_video_stats stats;
} m68_video;

static void ram_written(void *ctx, const uint8_t *host, uint32_t length);
bool m68_video_connect(m68_machine *m, m68_video_fn fn, void *ctx) {
    if (!m || !fn || !m->os_114 || !m->active->engine || m->active->video) return false;
    m68_video *v = calloc(1,sizeof(*v));
    if (!v) return false;
    v->decode = fn;
    v->context = ctx;
    m->active->video = v;
    return true;
}
m68_video_stats m68_video_status(const m68_machine *m) {
    return m && m->active->video ? m->active->video->stats : (m68_video_stats){0};
}
static bool video_mmio(uint32_t pa) {
    return pa - h264_base < 0x1000 || pa - h264_edge < 0x10;
}
static uint32_t video_read(m68_instance *i, uint32_t pa, unsigned size) {
    m68_video *v = i->video;
    if (size != 4 || (pa & 3)) return 0;
    if (pa - h264_edge < 16) return v->edge[(pa-h264_edge)/4];
    if (pa - h264_base < sizeof v->regs) return v->regs[(pa-h264_base)/4];
    return 0;
}
static void video_irq(m68_instance *i) {
    m68_video *v = i->video;
    s5l_vic_set_line(&i->board.vic[1], h264_irq, (v->edge[1] & v->edge[3] & (1u << h264_irq)) != 0);
    i->board.level_dirty = true;
}
static uint8_t *video_ram(m68_instance *i, uint32_t pa, unsigned size) {
    if (!in_ram(&i->board,pa,size)) return NULL;
    return i->board.ram + (pa-i->board.ram_base);
}
// 4A102 presents packed YUV surfaces through MBX after decoding planar
// reference frames. The guest can queue several frames before STARTRENDER.
// Keep the staging FIFO bounded and skip late pictures if the guest falls behind.
static void video_enqueue(m68_instance *i, unsigned w, unsigned h) {
    m68_video *v = i->video;
    if (v->width != w || v->height != h) v->pending = 0;
    v->last_decode = i->board.timer.ticks;
    v->width = w;
    v->height = h;
    memcpy(v->queue[v->tail], v->planar, w*h*3/2);
    v->tail = (v->tail + 1) % h264_depth;
    if (v->pending < h264_depth) ++v->pending;
}

void m68_video_texture(const arm_bus_t *bus, uint8_t *out, unsigned pitch, unsigned rows) {
    if (!bus || bus->ram_written != ram_written || !bus->ctx) return;
    m68_instance *i = bus->ctx;
    m68_video *v = i->video;
    if (!v || !v->width || pitch != v->width || !rows || rows > v->height ||
        rows + 15 < v->height) return;
    // The guest reuses uninitialised surfaces, including other movies'
    // old reference planes. While decoding, stage the entire transfer every
    // time. Leave unrelated YUV draws alone after one second of idle time.
    if (i->board.timer.ticks - v->last_decode > 6000000) return;
    unsigned index = (v->tail + h264_depth - (v->pending ? v->pending : 1)) % h264_depth;
    const uint8_t *y = v->queue[index], *u = y + pitch * v->height, *cr = u + pitch * v->height / 4;
    for (unsigned row = 0; row < rows; ++row) {
        unsigned c = row / 2 * (pitch / 2);
        for (unsigned x = 0; x < pitch; x += 2) {
            *out++ = u[c];
            *out++ = *y++;
            *out++ = cr[c++];
            *out++ = *y++;
        }
    }
    if (v->pending) {
        --v->pending;
        ++v->stats.transferred;
    }
}

static bool video_decode(m68_instance *i) {
    m68_video *v = i->video;
    uint32_t *r = v->regs;
    unsigned word = r[0xe8/4];
    unsigned count = (word >> 16) & 0x7ff;
    unsigned w = (r[0xe0/4] & 63) * 16, h = (r[0xe0/4] >> 8 & 63) * 16;
    unsigned y_stride = r[0xe4/4] & 1023, c_stride = r[0xe4/4] >> 16 & 511;
    if (!count || count > 10 || !w || !h || w*h > h264_max_pixels ||
        w > y_stride || w/2 > c_stride || (word >> 1 & 2047) != w*h/256) return false;
    uint8_t *y = video_ram(i,r[0xcc/4],y_stride*h);
    uint8_t *u = video_ram(i,r[0xd0/4],c_stride*h/2);
    uint8_t *cr = video_ram(i,r[0xd4/4],c_stride*h/2);
    uint8_t *table = video_ram(i,r[0xdc/4],32*count);
    if (!y || !u || !cr || !table || !v->config_length) return false;
    unsigned used = 0;
    for (unsigned n=0;n<count;++n) {
        uint32_t d[8];
        memcpy(d,table+n*32,sizeof d);
        if (d[4] > 31 || !d[6] || d[6] > h264_max_bytes || d[5] > UINT32_MAX-3) return false;
        uint32_t payload = d[5] + (d[4]>>3), size = d[6];
        // BPD starts at a word-aligned bit offset in an AVC slice. The
        // guest skipped the NAL length, type and slice header. Reconstruct
        // the AVCC sample only when its original size and type both match.
        unsigned prefix = (v->config[4] & 3) + 1;
        uint8_t *p = video_ram(i,payload,size);
        if (!p) return false;
        unsigned header;
        for (header=1;header<=128;++header) {
            if (payload < header+prefix || !video_ram(i,payload-header-prefix,header+prefix)) return false;
            unsigned nal = p[-(int)header] & 0x9f;
            if (nal != 1 && nal != 5) continue;
            unsigned len = 0;
            for (unsigned j=prefix;j>0;--j) len = len*256 + p[-(int)(header+j)];
            if (len == size + header) break;
        }
        if (header > 128 || size+header+4 > h264_max_bytes-used) return false;
        uint32_t bytes = size+header;
        v->coded[used] = bytes >> 24;
        v->coded[used+1] = bytes >> 16;
        v->coded[used+2] = bytes >> 8;
        v->coded[used+3] = bytes;
        memcpy(v->coded+used+4,p-header,bytes);
        used += bytes+4;
    }
    if (!v->decode(v->context,v->config,v->config_length,v->coded,used,v->planar,w,h)) return false;
    for (unsigned row=0;row<h;++row) memcpy(y+row*y_stride,v->planar+row*w,w);
    const uint8_t *chroma = v->planar + w*h;
    for (unsigned row=0;row<h/2;++row) {
        memcpy(u+row*c_stride,chroma+row*(w/2),w/2);
        memcpy(cr+row*c_stride,chroma+(w*h/4)+row*(w/2),w/2);
    }
    video_enqueue(i,w,h);
    ram_written(i,y,y_stride*h); ram_written(i,u,c_stride*h/2); ram_written(i,cr,c_stride*h/2);
    return true;
}
static void video_write(m68_instance *i,uint32_t pa,unsigned size,uint32_t value) {
    if (size != 4 || (pa & 3)) return;
    m68_video *v = i->video;
    if (pa - h264_edge < 16) {
        unsigned index = (pa-h264_edge)/4;
        if (index<2) v->edge[index] = value;
        else v->edge[index] &= ~value;
        video_irq(i);
        return;
    }
    if (pa-h264_base >= sizeof v->regs) return;
    unsigned off = pa-h264_base;
    v->regs[off/4] = value;
    if (off == 0xec && (value & 1)) {
        v->pending = v->width = v->height = 0;
        memset(v->regs,0,sizeof v->regs);
        v->edge[3] &= ~(1u << h264_irq);
        video_irq(i);
    }
    if (off == 0xe8 && (value & 1)) {
        bool ok = video_decode(i);
        v->regs[0xe8/4] &= ~1u;
        v->regs[0xf0/4] = ok ? 1 : 0;
        v->regs[0xf4/4] = ok ? 0 : 1u << 28;
        if (ok) ++v->stats.frames;
        else ++v->stats.rejected;
        if (value & (1u<<31)) v->edge[3] |= 1u << h264_irq;
        video_irq(i);
    }
}
