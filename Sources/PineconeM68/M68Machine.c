#include "Private.h"
#include "bringup_os1.h"
#ifdef M68_AOT
#include "pc32_system_aot.h"
#endif
#ifdef M68_PROFILE
#include "Probe.h"
#endif

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static bool in_ram(const s5l8900_t *m, uint32_t pa, size_t count) {
    return pa >= m->ram_base && count <= m->ram_size &&
           pa - m->ram_base <= m->ram_size - count;
}

#include "Video.inc"
#include "Camera.inc"
#include "Accelerometer.inc"

// The SoC itself decodes aligned data (including its open-bus behavior).
// Restrict instruction, descriptor and split-byte probes to ordinary DRAM.
// In particular a preflight never consumes UART input or acknowledges a VIC.
static bool can_access(void *ctx, uint32_t pa, unsigned width, pc32_bus_access access) {
    m68_instance *i = ctx;
    if (width != 1 && width != 2 && width != 4) return false;
    return access == pc32_bus_load || access == pc32_bus_store || in_ram(&i->board, pa, width);
}

static void clock_drain(m68_instance *i);

static inline void count_read(m68_instance *i, pc32_bus_access access) {
    if (access == pc32_bus_fetch) ++i->fetches;
    else if (access == pc32_bus_table) ++i->walks;
    else ++i->loads;
}

// A device sees all preceding CPU time. Only the board's MMIO logger
// needs a live TTBR0 here. The md0 adapter snapshots its own MMU state.
static inline void prepare_device_access(m68_instance *i) {
    if (i->clock.pending) clock_drain(i);
    if (i->board.mmio_watch_page) i->board.cpu.cp15.ttbr0 = pc32_ttbr0(i->engine);
}

static uint32_t read_bus(void *ctx, uint32_t pa, unsigned width, pc32_bus_access access) {
    m68_instance *i = ctx;
    arm_bus_t *bus = &i->board.bus;
    if (i->read_ram && in_ram(&i->board, pa, width)) {
        const uint8_t *p = i->read_ram + (pa - i->board.ram_base);
        count_read(i, access);
        if (width == 4) { uint32_t w; memcpy(&w, p, 4); return w; }
        if (width == 2) { uint16_t h; memcpy(&h, p, 2); return h; }
        return *p;
    }
    prepare_device_access(i);
    if (i->video && video_mmio(pa)) return video_read(i, pa, width);
    if (i->camera && camera_mmio(pa)) return camera_read(i, pa, width);
    count_read(i, access);
    uint32_t value = width == 1 ? bus->read8(bus->ctx, pa) :
                     width == 2 ? bus->read16(bus->ctx, pa) : bus->read32(bus->ctx, pa);
#ifdef M68_PROFILE
    if (i->profile) {
        if (access == pc32_bus_fetch) {
            i->profile->physical = pa;
            i->profile->word = value;
        } else if (!in_ram(&i->board, pa, width)) {
            ++i->profile->deviceAccesses;
        }
    }
#endif
    return value;
}

static void write_bus(void *ctx, uint32_t pa, unsigned width, uint32_t value) {
    m68_instance *i = ctx;
    arm_bus_t *bus = &i->board.bus;
    // Use the board's separate store grant. Preserve every post-write
    // invalidation (including the display) and keep MMIO on the bus.
    if (bus->host_ram_write) {
        uint8_t *p = bus->host_ram_write(bus->ctx, pa, width);
        if (p) {
            ++i->stores;
            if (width == 4) memcpy(p, &value, 4);
            else if (width == 2) { uint16_t h = (uint16_t)value; memcpy(p, &h, 2); }
            else *p = (uint8_t)value;
            if (bus->ram_written) bus->ram_written(bus->ctx, p, width);
            return;
        }
    }
    prepare_device_access(i);
    if (i->video && video_mmio(pa)) { video_write(i, pa, width, value); return; }
    if (i->camera && camera_mmio(pa)) { camera_write(i, pa, width, value); return; }
    ++i->stores;
#ifdef M68_PROFILE
    if (i->profile && !in_ram(&i->board, pa, width)) ++i->profile->deviceAccesses;
#endif
    if (width == 1) bus->write8(bus->ctx, pa, (uint8_t)value);
    else if (width == 2) bus->write16(bus->ctx, pa, (uint16_t)value);
    else bus->write32(bus->ctx, pa, value);
}

#include "UARTLink.inc"
#include "Clock.inc"

static bool wait_board(void *ctx) {
    m68_instance *i = ctx;
    ++i->waits;
    clock_drain(i);
    if (i->clock.active) {
        return clock_wait(i);
    }
#ifdef M68_PROFILE
    uint64_t start = mach_absolute_time(), ticks = i->board.timer.ticks;
#endif
    bool result = i->board_wait && i->board_wait(ctx);
#ifdef M68_PROFILE
    if (i->profile) {
        i->profile->idleHost += mach_absolute_time() - start;
        i->profile->idleGuest += i->board.timer.ticks - ticks;
    }
#endif
    return result;
}

static void wait_bus(void *ctx) {
    m68_instance *i = ctx;
    arm_bus_t *bus = &i->board.bus;
    if (bus->wait_for_interrupt) (void)bus->wait_for_interrupt(bus->ctx);
}

#include "Scanout.inc"

static void ram_written(void *ctx, const uint8_t *host, uint32_t length) {
    m68_instance *i = ctx;
    if (i->scanout && length) mark_scanout(i->scanout, (uintptr_t)host, length);
    if (i->engine && length) {
        uintptr_t offset = (uintptr_t)host - (uintptr_t)i->board.ram;
        if (offset < i->board.ram_size && length <= i->board.ram_size - offset)
            pc32_notify_ram_write(i->engine, i->board.ram_base + (uint32_t)offset, length);
        else pc32_notify_write(i->engine);
    }
    if (i->previous_write) i->previous_write(ctx, host, length);
}

void m68_set_rasterizer(m68_machine *machine, m68_raster_fn render, void *context) {
    machine->active->raster = render;
    machine->active->raster_context = context;
}

// The pinned board keeps its bus context at the start of our instance.
// Only our own bus carries this callback. Probes and foreign boards stay CPU-only.
bool m68_render_jobs(const arm_bus_t *bus, const m68_raster_job *jobs, unsigned count) {
    if (!bus || bus->ram_written != ram_written || !bus->ctx) return false;
    m68_instance *i = bus->ctx;
    if (!i->raster) return false;
    return !count || i->raster(i->raster_context, jobs, count);
}

static void serial_out(void *ctx, uint8_t byte) {
    m68_instance *i = ctx;
    if (i->serial) i->serial(i->serial_context, i->board.cpu.r[15], byte);
}

#include "Storage114.inc"

static void release_instance(m68_instance *i) {
    if (!i) return;
#ifdef M68_PROFILE
    m6_release(i);
#endif
    i->board.bus.ram_written = i->previous_write;
    i->board.bus.wait_for_interrupt = i->board_wait;
    if (i->volume) {
        disk_sync(i->volume);
        close(i->volume->fd);
        free(i->volume);
    }
    free(i->link);
    free(i->camera);
    free(i->video);
    free(i->scanout);
    pc32_destroy(i->engine);
    s5l8900_free(&i->board);
    free(i);
}

static bool install_table(pc32_engine *engine) {
#ifdef M68_AOT
    size_t count = 0;
    const pc32_system_region *table = pc32_system_aot(&count);
    return engine && count && pc32_register_system(engine, table, count);
#else
    (void)engine;
    return false;
#endif
}

bool m68_set_aot(m68_machine *machine, bool enable) {
    if (enable && machine->os_114) return false;
    if (machine->accelerate == enable) return true;
    pc32_engine *engine = machine->active->engine;
    if (enable ? !install_table(engine) : !pc32_register_system(engine, NULL, 0)) return false;
    machine->accelerate = enable;
    return true;
}

m68_aot_stats m68_aot_status(const m68_machine *machine) {
    const pc32_engine *e = machine->active->engine;
    if (!e) return (m68_aot_stats){0};
    pc32_counters c = pc32_get_counters(e);
    return (m68_aot_stats){c.compiled_instructions, c.interpreted_instructions,
                           c.rejected_entries, machine->accelerate,
                           c.compiled_loads, c.compiled_stores, c.memory_exits};
}

static bool cache_ram(m68_instance *i, bool enable) {
    if (!i->engine) return !enable;
    if (!enable) {
        if (!pc32_set_ram_window(i->engine, 0, NULL, 0)) return false;
        i->read_ram = NULL;
        s5l8900_set_direct_ram_writes(&i->board, false);
        return true;
    }
#ifdef M68_PROFILE
    return false; // capture and profiling need every instruction fetch
#else
    s5l8900_t *m = &i->board;
    // Ask the board to certify its whole DRAM aperture. Device windows and
    // open-bus addresses can never acquire a host pointer through this API.
    const uint8_t *ram = m->bus.host_ram ?
        m->bus.host_ram(m->bus.ctx, m->ram_base, m->ram_size) : NULL;
    if (!ram || !pc32_set_ram_window(i->engine, m->ram_base, ram, m->ram_size)) return false;
    // M68 DRAM writes and MBX DMA publish through ram_written. No MMIO
    // address is part of this aperture. Board writes still use write_bus.
    pc32_set_tracked_ram(i->engine, true);
    i->read_ram = ram;
    s5l8900_set_direct_ram_writes(m, true);
    return true;
#endif
}

bool m68_set_ram_cache(m68_machine *machine, bool enable) {
    if (machine->cache_ram == enable) return true;
    if (!cache_ram(machine->active, enable)) return false;
    machine->cache_ram = enable;
    return true;
}

static bool configure(pc32_engine *engine, m68_pipeline mode) {
    if (!engine) return false;
    switch (mode) {
        case m68_scalar: return pc32_set_pipeline(engine, pc32_scalar);
        case m68_decoded: return pc32_set_pipeline(engine, pc32_decoded_blocks);
        case m68_ace: return pc32_set_pipeline(engine, pc32_ace);
        default: return false;
    }
}

bool m68_set_pipeline(m68_machine *machine, m68_pipeline mode) {
    if (!configure(machine->active->engine, mode)) return false;
    machine->pipeline = mode;
    return true;
}

bool m68_set_optimizations(m68_machine *machine, bool superblocks, bool feedback) {
    pc32_engine *engine = machine->active->engine;
    if (!engine) return false;
    machine->disable_traces = !superblocks;
    machine->disable_feedback = !feedback;
    pc32_set_superblocks(engine, superblocks);
    pc32_set_ace_feedback(engine, feedback);
    return true;
}

bool m68_save_ace_plans(const m68_machine *machine, const char *path) {
    return pc32_save_ace_plans(machine->active->engine, path);
}

bool m68_load_ace_plans(m68_machine *machine, const char *path) {
    return pc32_load_ace_plans(machine->active->engine, path);
}

m68_memory_stats m68_memory_status(const m68_machine *machine) {
    m68_instance *i = machine->active;
    pc32_memory_stats c = i->engine ? pc32_memory_counters(i->engine) : (pc32_memory_stats){0};
    pc32_pipeline_stats p = i->engine ? pc32_pipeline_counters(i->engine) : (pc32_pipeline_stats){0};
    return (m68_memory_stats){
        .aot_control_hits = p.aot_control_hits, .aot_code_hits = p.aot_code_hits,
        .arithmetic_branches = p.arithmetic_branches,
        .aot_thumb_instructions = p.aot_thumb_instructions, .aot_link_hits = p.aot_link_hits,
        .aot_linked_instructions = p.aot_linked_instructions, .aot_long_groups = p.aot_long_groups,
        .block_loads = p.block_loads, .load_fallbacks = p.load_fallbacks,
        .hot_stores = p.hot_stores, .multiple_hits = p.multiple_hits,
        .load_pairs = p.load_pairs, .load_compares = p.load_compares,
        .update_branches = p.update_branches, .folded_pairs = p.folded_pairs,
        .trace_reuses = p.trace_reuses, .trace_span_hits = p.trace_span_hits,
        .thumb_alu = p.thumb_alu, .extended_alu = p.extended_alu,
        .grouped_stores = p.grouped_stores, .extra_transfers = p.extra_transfers,
        .calls = p.calls, .returns = p.returns,
        .generation_hits = p.generation_hits, .page_invalidations = p.page_invalidations,
        .trace_pairs = p.trace_pairs, .plain_traces = p.plain_traces,
        .ace_traces = p.ace_traces, .copy_elements = p.copy_elements,
        .fill_elements = p.fill_elements, .compare_elements = p.compare_elements,
        .superblocks = p.superblocks, .superblock_hits = p.superblock_hits,
        .trace_instructions = p.trace_instructions, .trace_exits = p.trace_exits,
        .alternate_trace_hits = p.alternate_trace_hits, .trace_rejects = p.trace_rejects,
        .promotions = p.promotions, .demotions = p.demotions, .timing_demotions = p.timing_demotions,
        .scalar_samples = p.scalar_samples, .fused_samples = p.fused_samples, .cost_updates = p.cost_updates,
        .scalar_ns = p.scalar_ns, .fused_ns = p.fused_ns, .rejected_samples = p.rejected_samples,
        .plan_hits = p.plan_hits, .loaded_plans = p.loaded_plans,
        .restored_hits = p.restored_hits, .active_plans = p.active_plans,
        .block_hits = p.block_hits, .block_misses = p.block_misses, .links = p.link_hits,
        .block_instructions = p.block_instructions, .plans = p.plans,
        .fused_dispatches = p.fused_dispatches, .fused_instructions = p.fused_instructions,
        .fetch_hits = c.fetch_hits, .load_hits = c.load_hits,
        .store_hits = c.store_hits, .stale = c.stale,
        .fetches = i->fetches + c.fetch_hits, .walks = i->walks,
        .loads = i->loads + c.load_hits, .stores = i->stores, .enabled = machine->cache_ram
    };
}

// AppleMultitouchSPI in 4A102 alternates 0x64 and 0x65 to query the
// next frame. It clocks eight bytes: AA, three pad bytes, the big-endian
// length and its 16-bit sum. Keep the Z1's existing 5-byte reply for
// 0x46, and let it track every byte and consume frames only on data reads.
static uint8_t z1_transfer_114(void *context, uint8_t out) {
    m68_instance *i = context;
    const s5l_mtz1_t *z = &i->board.mtz1;
    const unsigned pos = z->rx_len;
    const uint8_t in = i->z1.transfer(i->z1.ctx, out);
    if (!z->firmware || pos == 0 || pos >= 8 ||
        (z->rx[0] != 0x64 && z->rx[0] != 0x65)) return in;
    // Delay the original four reply bytes by three SPI clocks. Each
    // transaction overwrites all four before their respective reads.
    if (pos <= 4) i->z1_length[pos - 1] = in;
    return pos < 4 ? 0 : i->z1_length[pos - 4];
}

bool m68_reset(m68_machine *machine) {
    const s5l_board_t *model = s5l_board_find("m68");
    m68_instance *i = calloc(1, sizeof(*i));
    if (!i || !model || !s5l_board_init(model, &i->board, machine->ram_size)) {
        free(i);
        return false;
    }
    s5l8900_t *m = &i->board;
    if (machine->os_114) {
        s5l_spi_slave_t *touch = &m->spi[2].slaves[0];
        if (touch->ctx != &m->mtz1 || !touch->transfer) {
            release_instance(i);
            return false;
        }
        i->z1 = *touch;
        *touch = (s5l_spi_slave_t){ .ctx = i, .transfer = z1_transfer_114 };
    }
    // The larger 1A543a PPP and 4A102 profiles use the host clock. The
    // deterministic offline fixtures retain the board's 2010 power-on time.
    if (machine->ram_size == (m68_network_ram_mib << 20)) {
        time_t now = time(NULL);
        if (now >= (time_t)PCF50635_MIN_TIME && now <= (time_t)PCF50635_MAX_TIME)
            s5l_pcf50635_set_time(&m->pmu, (uint64_t)now);
    }
    i->previous_write = m->bus.ram_written;
    i->board_wait = m->bus.wait_for_interrupt;
    m->bus.wait_for_interrupt = wait_board;
    if (m->bus.ctx != m || !s5l8900_set_uart0_host(m, serial_out, i) || !accelerometer_attach(i)) {
        release_instance(i);
        return false;
    }
    if (machine->backend == m68_pinecone32) {
        pc32_physical_bus bus = {
            .context = i, .probe = can_access, .read = read_bus, .write = write_bus,
            .wait_for_interrupt = wait_bus
        };
        i->engine = pc32_create_with_bus(&bus);
        if (!configure(i->engine, machine->pipeline) || (machine->accelerate && !install_table(i->engine))) {
            release_instance(i);
            return false;
        }
        m->bus.ram_written = ram_written;
        pc32_set_superblocks(i->engine, !machine->disable_traces);
        pc32_set_ace_feedback(i->engine, !machine->disable_feedback);
        if (machine->cache_ram && !cache_ram(i, true)) machine->cache_ram = false;
    }
    if (machine->active) {
        i->scanout = machine->active->scanout;
        machine->active->scanout = NULL;
        if (i->scanout) i->scanout->end = 0;
        i->raster = machine->active->raster;
        i->raster_context = machine->active->raster_context;
        i->serial = machine->active->serial;
        i->serial_context = machine->active->serial_context;
    }
    release_instance(machine->active);
    machine->active = i;
    return true;
}

static m68_machine *create(m68_backend backend, uint32_t ram_size, bool os_114) {
    if (backend != m68_reference && backend != m68_pinecone32) return NULL;
    m68_machine *machine = calloc(1, sizeof(*machine));
    if (!machine) return NULL;
    machine->backend = backend;
    machine->ram_size = ram_size;
    machine->os_114 = os_114;
#ifndef M68_PROFILE
    machine->cache_ram = backend == m68_pinecone32;
    machine->pipeline = m68_ace;
    const char *eager = getenv("S5LBOX_TICK_EAGER");
    machine->eager = eager && *eager && *eager != '0';
#endif
    if (!m68_reset(machine)) {
        free(machine);
        return NULL;
    }
    return machine;
}

m68_machine *m68_create(m68_backend backend) { return create(backend, 0, false); }
m68_machine *m68_create_os(m68_backend backend) { return create(backend, 256u << 20, false); }
m68_machine *m68_create_network_os(m68_backend backend) {
    return create(backend, m68_network_ram_mib << 20, false);
}

m68_machine *m68_create_os_114(m68_backend backend) {
    return create(backend, m68_os_114_ram_mib << 20, true);
}

void m68_destroy(m68_machine *machine) {
    if (!machine) return;
    release_instance(machine->active);
    free(machine);
}

void m68_on_serial(m68_machine *machine, m68_serial_fn fn, void *context) {
    machine->active->serial = fn;
    machine->active->serial_context = context;
}

unsigned m68_audio_rate(const m68_machine *machine) {
    return machine ? s5l8900_audio_rate(&machine->active->board) : 0;
}

size_t m68_audio_available(const m68_machine *machine) {
    return machine ? s5l8900_audio_available(&machine->active->board) : 0;
}

size_t m68_audio_read(m68_machine *machine, int16_t *samples, size_t frame_capacity) {
    return machine ? s5l8900_audio_read(&machine->active->board, samples, frame_capacity) : 0;
}

bool m68_load_ram(m68_machine *machine, uint32_t pa, const void *source, size_t count) {
    s5l8900_t *m = &machine->active->board;
    if ((count && !source) || !in_ram(m, pa, count)) return false;
    if (count) s5l8900_load(m, pa, source, count);
    return true;
}

bool m68_read_ram(const m68_machine *machine, uint32_t pa, void *out, size_t count) {
    const s5l8900_t *m = &machine->active->board;
    if ((count && !out) || !in_ram(m, pa, count)) return false;
    if (count) memcpy(out, m->ram + (pa - m->ram_base), count);
    return true;
}

bool m68_set_entry(m68_machine *machine, uint32_t pc, uint32_t r0) {
    s5l8900_t *m = &machine->active->board;
    if (m->cpu.cycles || (pc & 3) || !in_ram(m, pc, 4)) return false;
    m->cpu.r[15] = pc;
    m->cpu.r[0] = r0;
    return true;
}

static bool load(m68_machine *machine, const uint8_t *image, size_t image_size,
                 const uint8_t *tree, size_t tree_size, const uint8_t *disk,
                 size_t disk_size, const uint8_t *bgra, size_t bgra_size,
                 char *error, size_t capacity) {
    s5l8900_t *m = &machine->active->board;
    const s5l_board_t *board = s5l_board_find("m68");
    if (m->cpu.cycles || !image || !image_size) {
        if (error && capacity) snprintf(error, capacity, "Need a fresh board and a nonempty image");
        return false;
    }
    if (!s5l_board_check_devicetree(board, tree, tree_size, error, capacity)) return false;
    // The 4A102 FMC driver requires a physical NAND/ADM device. This
    // board boots exclusively from md0. Only change the loaded tree.
    static const char *const ramdisk_only[] = { "arm-io/flash-controller0" };
    bool os114 = machine->os_114 && disk;
    if (bgra ? (!os114 || bgra_size != (size_t)board->lcd_width * board->lcd_height * 4u)
             : bgra_size != 0) {
        if (error && capacity) snprintf(error, capacity, "Expected a 320 x 480 BGRA boot screen for 4A102");
        return false;
    }
    s5l_os1_request_t req = {
        .unmatch = os114 ? ramdisk_only : NULL, .unmatch_count = os114 ? 1u : 0u,
        .kernel = image, .kernel_size = image_size,
        .devicetree = tree, .devicetree_size = tree_size,
        .ramdisk = disk, .ramdisk_size = disk_size, .debug_enabled = disk != NULL,
        // Keep UART0 live for diagnostics and boot milestones in either mode.
        .cmdline = bgra ? "debug=0x8 serial=3 rd=md0" : (disk ? "debug=0x8 serial=3 rd=md0 -v" : NULL),
        .v_display = bgra ? 1u : 0u,
        .framebuffer = true, .fb_width = board->lcd_width, .fb_height = board->lcd_height
    };
    s5l_os1_result_t result = {0};
    if (!s5l_os1_boot(m, &req, &result)) {
        if (error && capacity) snprintf(error, capacity, "%s", result.detail);
        return false;
    }
    if (bgra && (bgra_size > result.vram_bytes ||
                 !m68_load_ram(machine, result.framebuffer_pa, bgra, bgra_size))) {
        if (error && capacity) snprintf(error, capacity, "Cannot initialize boot framebuffer");
        return false;
    }
    if (os114) {
        machine->active->staging_pa = result.ramdisk_pa;
        machine->active->staging_va = result.ramdisk_va;
        machine->active->staging_size = result.ramdisk_size;
        // The stock direct loader writes boot_args revision 1, version 1.
        // XNU 933.0.0.211 expects version 4 at offset 2. Preserve revision.
        const uint8_t version[] = {4, 0};
        if (!m68_load_ram(machine, result.boot_args_pa + 2, version, sizeof version)) {
            if (error && capacity) snprintf(error, capacity, "Missing 4A102 boot arguments");
            return false;
        }
    }
    return true;
}

bool m68_load_image(m68_machine *machine, const uint8_t *image, size_t image_size,
                    const uint8_t *tree, size_t tree_size, char *error, size_t capacity) {
    return load(machine, image, image_size, tree, tree_size, NULL, 0, NULL, 0, error, capacity);
}

bool m68_load_os(m68_machine *machine, const uint8_t *kernel, size_t kernel_size,
                 const uint8_t *tree, size_t tree_size, const uint8_t *disk,
                 size_t disk_size, char *error, size_t capacity) {
    return m68_load_os_with_screen(machine, kernel, kernel_size, tree, tree_size, disk,
                                   disk_size, NULL, 0, error, capacity);
}

bool m68_load_os_with_screen(m68_machine *machine, const uint8_t *kernel, size_t kernel_size,
                             const uint8_t *tree, size_t tree_size, const uint8_t *disk,
                             size_t disk_size, const uint8_t *bgra, size_t bgra_size,
                             char *error, size_t capacity) {
    if (!machine || !disk || !disk_size ||
        (machine->ram_size != (256u << 20) && machine->ram_size != (m68_network_ram_mib << 20))) {
        if (error && capacity) snprintf(error, capacity, "Need OS profile and nonempty working ramdisk");
        return false;
    }
    return load(machine, kernel, kernel_size, tree, tree_size, disk, disk_size, bgra, bgra_size, error, capacity);
}

m68_result m68_run(m68_machine *machine, uint32_t max_boundaries) {
    return m68_slice(machine, max_boundaries, NULL);
}

// Match the pinned board's retirement_batch_limit and ext_inputs. No
// side-effect-free run may cross the next timebase edge or hide host input.
static inline bool settled(const s5l8900_t *m) {
    uint32_t inputs = (uint32_t)m->uart4.rx_count | ((uint32_t)m->buttons.pressed << 8) |
                      ((uint32_t)(m->mtz2.atn ? 1u : 0u) << 16);
    return !m->level_dirty && !m->active_host_now && inputs == m->ext_seen;
}

static uint32_t allowance(const s5l8900_t *m, uint32_t remaining) {
    if (!settled(m) ||
        !m->tb_hz || m->tb_hz > m->cpu_hz || m->tb_accum >= m->cpu_hz) return 1;
    uint64_t ticks = ((uint64_t)m->cpu_hz - m->tb_accum + m->tb_hz - 1) / m->tb_hz;
    return ticks < remaining ? (uint32_t)ticks : remaining;
}

m68_result m68_slice(m68_machine *machine, uint32_t max_boundaries, bool *waited) {
    m68_instance *i = machine->active;
    s5l8900_t *m = &i->board;
    arm_cpu_t *cpu = &m->cpu;
    m68_result out = { .stop = m68_limit };
    if (i->camera && max_boundaries) camera_tick(i);
    uint64_t before_waits = i->waits;
    bool blocks = machine->cache_ram && machine->pipeline != m68_scalar &&
                  !machine->eager;
    uint32_t window = 0;
    bool defer_ticks = false;
    if (blocks) pc32_begin_slice(i->engine);
    if (waited) *waited = false;
    while (out.boundaries < max_boundaries) {
        uint32_t completed = 1;
        if (m->level_dirty) s5l8900_tick(m, 0);
        if (i->engine) {
            // Share the live GPR array, fetch PC and status with the board.
            // Its embedded decoder never runs while Pinecone32 is attached.
            if (i->volume && (cpu->r[15] >> 12) == 0xc006a && !disk_service(i)) {
                out.stop = m68_storage_error;
                out.detail = (uint32_t)i->volume->io_error;
                break;
            }
            ++cpu->cycles; // the board exposes the current boundary during MMIO
#ifdef M68_PROFILE
            struct m6_probe *p = i->profile;
            uint64_t start = p && !--p->countdown ? mach_absolute_time() : 0;
#endif
            if (!window) {
                // Any change in the board's interrupt levels ends the window.
                pc32_set_interrupts(i->engine, cpu->irq_line, cpu->fiq_line);
                uint32_t remaining = max_boundaries - out.boundaries;
                if (blocks && (machine->os_114 || i->clock.active) && settled(m))
                    window = clock_allowance(m, remaining);
                defer_ticks = window != 0;
                if (!window) window = blocks ? allowance(m, remaining) : 1;
            }
            uint32_t budget = window;
            pc32_result r = pc32_run_boundary(i->engine, cpu->r, cpu->r[15], cpu->cpsr,
                                              budget, machine->accelerate);
#ifdef M68_PROFILE
            uint64_t elapsed = start ? mach_absolute_time() - start : 0;
            if (p) m6_observe(i, r, elapsed);
#endif
            if (r.stop != pc32_exception_taken && !(r.stop == pc32_limit && r.steps && r.steps <= budget)) {
                --cpu->cycles;
                out.stop = r.stop == pc32_unknown ? m68_unsupported : m68_halted;
                out.detail = r.detail;
                break;
            }
            cpu->r[15] = r.pc;
            cpu->cpsr = r.cpsr;
            // An interrupt/abort entry costs one board boundary. Any WFI idle
            // interval was already advanced by the board's wait callback.
            if (r.steps > 1) {
                completed = (uint32_t)r.steps;
                cpu->cycles += completed - 1;
            }
            // Within this serialized slice the board clocks are fixed. Mirror
            // the pinned tick's no-event case while preserving the remainder
            // immediately for MMIO. WFI can move the timebase independently.
            if (completed < window && i->waits == before_waits && settled(m)) {
                if (defer_ticks) i->clock.pending += completed;
                else m->tb_accum += (uint64_t)completed * m->tb_hz;
                window -= completed;
            } else {
                window = 0;
                uint32_t elapsed = completed + i->clock.pending;
                i->clock.pending = 0;
                s5l8900_tick(m, elapsed);
            }
        } else {
            arm_status_t status = ARM_HALT;
            uint64_t before = cpu->cycles;
            if (s5l8900_run(m, 1, &status) != 1 || status != ARM_OK) {
                cpu->cycles = before;
                out.stop = status == ARM_UNDEFINED ? m68_unsupported : m68_halted;
                out.detail = status;
                break;
            }
        }
        out.boundaries += completed;
        if (waited && before_waits != i->waits) {
            *waited = true;
            break;
        }
    }
    if (i->clock.pending) clock_drain(i);
    // The upstream run loop services its own cable. Pinecone32 owns the
    // corresponding safe handoff after an entire serialized CPU slice.
    if (i->engine && i->link && out.boundaries) uart4_service(i, out.boundaries);
    if (i->engine && out.boundaries) cpu->cp15.ttbr0 = pc32_ttbr0(i->engine);
    out.pc = cpu->r[15];
    return out;
}

m68_state m68_inspect(const m68_machine *machine) {
    const m68_instance *i = machine->active;
    const s5l8900_t *m = &i->board;
    m68_state s = {
        .cpsr = m->cpu.cpsr, .boundaries = m->cpu.cycles,
        .timebase = m->timer.ticks, .remainder = m->tb_accum,
        .irq = m->cpu.irq_line, .fiq = m->cpu.fiq_line,
        .touch_reports = m->mtz1.frames_queued,
        .home_pending = s5l_gpioic_pending(&m->gpioic, s5l_button_line(S5L_BUTTON_MENU)),
        .unmapped_reads = m->unmapped_reads, .unmapped_writes = m->unmapped_writes
    };
    memcpy(s.r, m->cpu.r, sizeof(s.r));
    if (i->engine) {
        pc32_system_info info = pc32_system_status(i->engine);
        s.sctlr = info.sctlr;
        s.ttbr0 = info.ttbr0;
        s.dacr = info.dacr;
        s.dfar = info.dfar;
        s.dfsr = info.dfsr;
        s.ifar = info.ifar;
        s.ifsr = info.ifsr;
        s.fpscr = info.fpscr;
        s.fpexc = info.fpexc;
    } else {
        const arm_cp15_t *cp = &m->cpu.cp15;
        s.sctlr = cp->sctlr;
        s.ttbr0 = cp->ttbr0;
        s.dacr = cp->dacr;
        s.dfar = cp->dfar;
        s.dfsr = cp->dfsr;
        s.ifar = cp->ifar;
        s.ifsr = cp->ifsr;
        s.fpscr = m->cpu.vfp_fpscr;
        s.fpexc = m->cpu.vfp_fpexc;
    }
    return s;
}

bool m68_home(m68_machine *machine, bool pressed) {
    return s5l8900_set_button(&machine->active->board, S5L_BUTTON_MENU, pressed);
}

static unsigned board_button(m68_button key) {
    switch (key) {
    case m68_lock_key:      return S5L_BUTTON_HOLD;
    case m68_home_key:      return S5L_BUTTON_MENU;
    case m68_volume_up:     return S5L_BUTTON_VOLUP;
    case m68_volume_down:   return S5L_BUTTON_VOLDOWN;
    case m68_silent_switch: return S5L_BUTTON_RINGERAB;
    }
    return S5L_BUTTON_COUNT;
}

bool m68_button_armed(const m68_machine *machine, m68_button key) {
    unsigned index = board_button(key);
    if (!machine || index >= S5L_BUTTON_COUNT) return false;
    unsigned line = s5l_button_line(index);
    return (machine->active->board.gpioic.en[line >> 5] & (1u << (line & 31))) != 0;
}

bool m68_button_pending(const m68_machine *machine, m68_button key) {
    unsigned index = board_button(key);
    return machine && index < S5L_BUTTON_COUNT &&
        s5l_gpioic_pending(&machine->active->board.gpioic, s5l_button_line(index));
}

bool m68_button_held(const m68_machine *machine, m68_button key) {
    return machine && s5l_buttons_held(&machine->active->board.buttons, board_button(key));
}

m68_input_result m68_button_event(m68_machine *machine, m68_button key, bool pressed) {
    unsigned index = board_button(key);
    if (!machine || index >= S5L_BUTTON_COUNT) return m68_invalid;
    if (s5l8900_set_button(&machine->active->board, index, pressed)) return m68_delivered;
    return m68_button_armed(machine, key) ? m68_busy : m68_unarmed;
}

m68_input_result m68_home_event(m68_machine *machine, bool pressed) {
    return m68_button_event(machine, m68_home_key, pressed);
}

m68_input_result m68_touch(m68_machine *machine, const m68_point *points, unsigned count) {
    s5l8900_t *m = &machine->active->board;
    if (count > MTZ2_CONTACT_MAX || (count && !points)) return m68_invalid;
    s5l_mt_contact_t active[MTZ2_CONTACT_MAX];
    unsigned ids = 0;
    for (unsigned n = 0; n < count; ++n) {
        m68_point p = points[n];
        if (!p.id || p.id > MTZ2_CONTACT_MAX || (ids & (1u << p.id)) ||
            p.x >= S5L_MT_PANEL_W || p.y >= S5L_MT_PANEL_H) return m68_invalid;
        ids |= 1u << p.id;
        active[n] = (s5l_mt_contact_t){ p.id, MTZ2_PHASE_TOUCHING, p.x, p.y, 255, 8, 8 };
    }
    if (!m->mtz1.present || !m->mtz1.firmware) return m68_unarmed;
    // Let the host coalesce moves to the newest coordinates while the
    // guest is servicing the previous report. Press, lift and contact-set
    // changes bypass this limit.
    const s5l_mtz1_t *z = &m->mtz1;
    m68_clock *clock = &machine->active->clock;
    bool move = false;
    if (clock->active && count && count == z->held_n) {
        unsigned held = 0;
        for (unsigned n = 0; n < count; ++n) held |= 1u << z->held[n].id;
        move = held == ids;
        bool waiting = clock->moved && clock->move_update == m->clcd.updates;
        uint32_t interval = waiting ? held_move_ms : interactive_move_ms;
        if (move && z->uptime_ms - z->frame_ms < interval) return m68_busy;
    }
    if (!s5l8900_set_touch(m, count ? active : NULL, count)) return m68_busy;
    clock->moved = move;
    clock->move_update = m->clcd.updates;
    return m68_delivered;
}

bool m68_capture(m68_machine *machine, uint8_t *rgb, size_t capacity,
                 uint32_t *width, uint32_t *height) {
    if (!rgb || !width || !height) return false;
    s5l8900_t *m = &machine->active->board;
    unsigned window = s5l_clcd_active_window(&m->clcd);
#ifdef M68_PROFILE
    uint64_t start = mach_absolute_time();
#endif
    bool result = s5l_clcd_scanout(&m->clcd, window, m->ram, m->ram_base, m->ram_size,
                                   rgb, capacity, width, height);
#ifdef M68_PROFILE
    if (machine->active->profile) {
        machine->active->profile->scanoutHost += mach_absolute_time() - start;
        ++machine->active->profile->captures;
    }
#endif
    return result;
}
