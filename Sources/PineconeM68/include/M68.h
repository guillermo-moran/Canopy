#ifndef PINECONE_M68_H
#define PINECONE_M68_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* A machine and its callbacks have one serial owner. No callback may reenter
 * or free the machine. Select one backend for the lifetime of the machine. */
typedef struct m68_machine m68_machine;
typedef enum { m68_pinecone32, m68_reference } m68_backend;
typedef enum { m68_limit, m68_unsupported, m68_halted, m68_storage_error } m68_stop;
typedef struct {
    uint32_t boundaries;
    m68_stop stop;
    // For m68_storage_error, detail is the host errno for a failed file
    // transfer or zero for a rejected guest request or mapping.
    uint32_t pc, detail;
} m68_result;
typedef struct {
    uint32_t r[16], cpsr;
    uint32_t sctlr, ttbr0, dacr, dfar, dfsr, ifar, ifsr, fpscr, fpexc;
    uint64_t boundaries, timebase, remainder;
    uint64_t unmapped_reads, unmapped_writes;
    bool irq, fiq;
    uint64_t touch_reports;
    bool home_pending;
} m68_state;
typedef void (*m68_serial_fn)(void *context, uint32_t pc, uint8_t byte);

m68_machine *m68_create(m68_backend backend);
/* OS 1.0 boot profile, with 256 MiB for the working ramdisk. */
m68_machine *m68_create_os(m68_backend backend);
/* Preserve the original 320 MiB profile's working set alongside the extra
 * 32 MiB of writable space in the camera-enabled network ramdisk. */
enum { m68_network_ram_mib = 352 };
typedef struct {
    uint64_t frames, captures, decoded, rejected;
    bool streaming;
} m68_camera_stats;
/* The provider runs synchronously on the machine queue. It cannot retain
 * the borrowed pointers. A return value of zero indicates failure. */
typedef enum {
    m68_camera_preview, m68_camera_shutter, m68_camera_encode,
    m68_camera_decode
} m68_camera_operation;
typedef size_t (*m68_camera_fn)(void *context, m68_camera_operation operation,
                                uint8_t *output, size_t capacity,
                                const uint8_t *input, size_t length);
bool m68_camera_connect(m68_machine *machine, m68_camera_fn provider, void *context);
m68_camera_stats m68_camera_status(const m68_machine *machine);
/* 4A102 BPD synchronous decode. The borrowed buffers are staging memory,
 * never guest RAM. Output is planar YUV420 with macroblock-aligned geometry. */
typedef bool (*m68_video_fn)(void *, const uint8_t *, size_t, const uint8_t *, size_t,
                             uint8_t *, unsigned, unsigned);
typedef struct { uint64_t frames, rejected, transferred; } m68_video_stats;
bool m68_video_connect(m68_machine *, m68_video_fn, void *);
m68_video_stats m68_video_status(const m68_machine *);
m68_machine *m68_create_network_os(m68_backend backend);
/* 4A102 direct boot uses the larger M68 memory layout. The host may
 * attach a camera and serial cable. The 1A543a AOT table is incompatible. */
enum { m68_os_114_ram_mib = m68_network_ram_mib };
/* Optional sparse 8 GiB md0 for the Pinecone32 4A102 profile. Make requires
 * an empty private file. Load the OS with this much staging RAM from the
 * seed, then attach before execution. Attach retains its own descriptor.
 * Only the file-backed path accepts seeds larger than the guest RAM. */
enum { m68_storage_staging = 4 << 20, m68_storage_seed_mib = 384 };
bool m68_make_storage_114(int fd, const uint8_t *seed, size_t bytes);
bool m68_attach_storage_114(m68_machine *machine, int fd);
bool m68_sync_storage_114(m68_machine *machine);
m68_machine *m68_create_os_114(m68_backend backend);
void m68_destroy(m68_machine *machine);
/* Available only if the private, generated C table was linked. Normal
 * builds and the reference CPU never run compiled guest instructions. */
typedef struct {
    uint64_t translated, interpreted, rejected;
    bool enabled;
    uint64_t compiled_loads, compiled_stores, memory_exits;
} m68_aot_stats;
bool m68_set_aot(m68_machine *machine, bool enable);
m68_aot_stats m68_aot_status(const m68_machine *machine);

/* Interpreter fast memory is independent of linked system AOT. The observer
 * build retains every physical bus callback instead. */
typedef struct {
    uint64_t fetch_hits, load_hits, store_hits, stale, fetches, walks, loads, stores;
    uint64_t block_hits, block_misses, links, block_instructions, plans, fused_dispatches, fused_instructions;
    uint64_t superblocks, superblock_hits, trace_instructions, trace_exits, alternate_trace_hits, trace_rejects;
    uint64_t promotions, demotions, timing_demotions, scalar_samples, fused_samples, cost_updates;
    uint64_t scalar_ns, fused_ns, rejected_samples;
    uint64_t plan_hits, loaded_plans, restored_hits, active_plans;
    uint64_t block_loads, load_fallbacks, hot_stores, multiple_hits;
    uint64_t load_pairs, load_compares, update_branches, folded_pairs;
    uint64_t trace_reuses, trace_span_hits;
    uint64_t thumb_alu, extended_alu, grouped_stores, extra_transfers, calls, returns;
    uint64_t generation_hits, page_invalidations, trace_pairs, plain_traces, ace_traces;
    uint64_t copy_elements, fill_elements, compare_elements;
    uint64_t aot_control_hits, aot_code_hits, arithmetic_branches;
    uint64_t aot_thumb_instructions, aot_link_hits, aot_linked_instructions, aot_long_groups;
    bool enabled;
} m68_memory_stats;
bool m68_set_ram_cache(m68_machine *machine, bool enable);
typedef enum { m68_scalar, m68_decoded, m68_ace } m68_pipeline;
bool m68_set_pipeline(m68_machine *machine, m68_pipeline mode);
bool m68_set_optimizations(m68_machine *machine, bool superblocks, bool feedback);
bool m68_save_ace_plans(const m68_machine *machine, const char *path);
bool m68_load_ace_plans(m68_machine *machine, const char *path);
m68_memory_stats m68_memory_status(const m68_machine *machine);
#ifdef M68_PROFILE
// Only the separate Mac profiling executable contains these entry points.
bool m68_profile_phase(m68_machine *machine, const char *name);
#endif
/* Recreate a clean board with the same backend and serial observer. */
bool m68_reset(m68_machine *machine);
void m68_on_serial(m68_machine *machine, m68_serial_fn fn, void *context);

/* Signed milligravity in portrait device coordinates, including gravity.
 * Upright = (0, -1000, 0), face up = (0, 0, -1000). Call between slices. */
void m68_set_acceleration(m68_machine *machine, int32_t x, int32_t y, int32_t z);
bool m68_accelerometer_enabled(const m68_machine *machine);

/* Call between slices on the machine queue. The output is signed 16-bit
 * interleaved stereo. Counts and capacity are in frames (two samples). */
unsigned m68_audio_rate(const m68_machine *machine);
size_t m68_audio_available(const m68_machine *machine);
size_t m68_audio_read(m68_machine *machine, int16_t *samples, size_t frame_capacity);

/* Optional UART4 cable, called only by the machine owner between slices.
 * Reset detaches the peer. A send enqueues an entire frame or nothing. */
enum { m68_uart4_capacity = 8192 };
bool m68_uart4_connect(m68_machine *machine, bool enable);
/* True after draining both receive queues and signalling the idle line. */
bool m68_uart4_rx_idle(const m68_machine *machine);
size_t m68_uart4_read(m68_machine *machine, uint8_t *bytes, size_t capacity);
bool m68_uart4_send(m68_machine *machine, const uint8_t *bytes, size_t count);
/* Allow an idle CPU to yield to DMA during a single bulk transfer. */
bool m68_uart4_send_frame(m68_machine *machine, const uint8_t *bytes, size_t count, bool bulk);
size_t m68_uart4_space(const m68_machine *machine);
uint64_t m68_uart4_overruns(const m68_machine *machine);
bool m68_load_ram(m68_machine *machine, uint32_t pa, const void *source, size_t count);
bool m68_read_ram(const m68_machine *machine, uint32_t pa, void *out, size_t count);
/* Set initial A32 PC and R0 on a fresh machine, or use the board loader. */
bool m68_set_entry(m68_machine *machine, uint32_t pc, uint32_t r0);
bool m68_load_image(m68_machine *machine, const uint8_t *image, size_t image_size,
                    const uint8_t *tree, size_t tree_size, char *error, size_t capacity);

/* Accept already prepared inputs. The board copies all three into guest RAM. */
bool m68_load_os(m68_machine *machine, const uint8_t *kernel, size_t kernel_size,
                 const uint8_t *tree, size_t tree_size, const uint8_t *disk,
                 size_t disk_size, char *error, size_t capacity);

/* Optional 4A102 graphics console. The loader copies one 320 x 480 BGRA
 * screen into guest VRAM. NULL with zero length retains the text console. */
bool m68_load_os_with_screen(m68_machine *machine, const uint8_t *kernel, size_t kernel_size,
                             const uint8_t *tree, size_t tree_size, const uint8_t *disk,
                             size_t disk_size, const uint8_t *bgra, size_t bgra_size,
                             char *error, size_t capacity);

/* Exception entry can consume one boundary without retiring an instruction.
 * A zero budget is side-effect free. WFI advances idle time on the board. */
m68_result m68_run(m68_machine *machine, uint32_t max_boundaries);
/* Also yield on WFI to let an interactive host pace guest idle periods. */
m68_result m68_slice(m68_machine *machine, uint32_t max_boundaries, bool *waited);
m68_state m68_inspect(const m68_machine *machine);

/* Interactive Pinecone32 host only. Call after each foreground slice with a
 * monotonic timestamp. The first call anchors the clock. Every later call can
 * add time up to the next device wake, subject to a 1...32 total clock ratio
 * relative to instruction time. A ratio of 1 disables catch-up. The suggested
 * delay applies only when the slice yielded for WFI. Reset at pause/scene
 * changes to drop the host anchor and resume deterministic behavior. */
typedef struct {
    uint64_t added_ticks, syncs, clamps, wake_limits; /* cumulative, 6 MHz ticks */
    uint64_t idle_ns; /* current host delay, 0...8 ms */
} m68_clock_stats;
m68_clock_stats m68_sync_clock(m68_machine *machine, uint64_t host_ns, uint32_t max_ratio);
void m68_reset_clock(m68_machine *machine);
/* Inject between slices. A masked line or pending Home transition can
 * cause the board to refuse a change. */
bool m68_home(m68_machine *machine, bool pressed);
/* Z1 consumes the complete contact set. Pass count zero for a lift.
 * IDs are stable within a gesture and must be in 1...5. */
typedef struct { uint16_t x, y; uint8_t id; } m68_point;
typedef enum { m68_delivered, m68_busy, m68_unarmed, m68_invalid } m68_input_result;
m68_input_result m68_touch(m68_machine *machine, const m68_point *points, unsigned count);
m68_input_result m68_home_event(m68_machine *machine, bool pressed);
/* Switch positions are logical. For the latching ringer, true means silent. */
typedef enum {
    m68_lock_key, m68_home_key, m68_volume_up, m68_volume_down, m68_silent_switch
} m68_button;
m68_input_result m68_button_event(m68_machine *machine, m68_button key, bool pressed);
bool m68_button_pending(const m68_machine *machine, m68_button key);
bool m68_button_held(const m68_machine *machine, m68_button key);
bool m68_button_armed(const m68_machine *machine, m68_button key);
/* Poll on the machine owner. A slot must keep its bytes between calls and
 * pass the generation from its own last successful update, zero if new.
 * False means no new complete image. Existing RGB snapshots are independent. */
typedef struct {
    uint64_t generation;
    uint32_t changed_tiles, copied_bytes;
    uint16_t x, y, width, height;  /* bounds of all refreshed tiles in this slot */
    bool full;
} m68_frame_update;
bool m68_update_bgra(m68_machine *machine, void *slot, size_t capacity,
                     uint64_t generation, m68_frame_update *update);

typedef struct { uint64_t updates, vblanks, completed_3d, rejected_3d; } m68_display_events;
m68_display_events m68_read_display_events(const m68_machine *machine);

/* A synchronous batch of independent, validated staging rectangles.
 * No pointer is guest RAM. On failure leave ALL destinations unchanged. */
enum { m68_fill = 1, m68_copy, m68_unpack1555, m68_over, m68_global_over,
       m68_sprite, m68_scale, m68_scale_over };
typedef struct { uint32_t first, second, weight; } m68_tap;
typedef struct {
    uint32_t operation, width, height, colour;
    uint32_t src_width, src_height;
    const uint8_t *source;
    uint8_t *destination;
    const m68_tap *x, *y;
} m68_raster_job;
typedef bool (*m68_raster_fn)(void *context, const m68_raster_job *jobs, unsigned count);
void m68_set_rasterizer(m68_machine *machine, m68_raster_fn render, void *context);

/* Copies tightly packed, top-down RGB24 into the caller's buffer.
 * Returns false for an inactive window or insufficient capacity. */
bool m68_capture(m68_machine *machine, uint8_t *rgb, size_t capacity,
                 uint32_t *width, uint32_t *height);

#ifdef __cplusplus
}
#endif
#endif
