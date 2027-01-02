#ifndef M68_PRIVATE_H
#define M68_PRIVATE_H
#include "M68.h"
#include "CPinecone32.h"
#include "board.h"

typedef struct {
    m68_clock_stats stats;
    uint64_t host_ns, guest_ticks, boundaries, fraction, waits;
    int64_t debt;
    uint32_t pending;
    uint64_t move_update;
    bool active, moved;
} m68_clock;

typedef struct {
    uint8_t reg[64], address, pending, overrun;
    bool expect_address, increment;
    int16_t mg[3], anchor[3];
    uint64_t next_sample, changed_at;
} m68_accelerometer;

// The board bus context is the address of the first field. Keep it stable
// even across a reset by allocating an entirely new instance.
typedef struct {
    s5l8900_t board;
    pc32_engine *engine;
    const uint8_t *read_ram; // Certified DRAM aperture, valid only while the RAM cache is enabled.
    struct m68_scanout *scanout;
    m68_raster_fn raster;
    void *raster_context;
    m68_serial_fn serial;
    void *serial_context;
    bool (*board_wait)(void *);
    void (*previous_write)(void *, const uint8_t *, uint32_t);
    uint64_t fetches, walks, loads, stores, waits;
    m68_clock clock;
    s5l_spi_slave_t z1;
    uint8_t z1_length[4];
    struct m68_uart_link *link;
    struct m68_camera *camera;
    struct m68_video *video;
    m68_accelerometer accelerometer;
    struct disk114 *volume;
    uint32_t staging_pa, staging_va, staging_size;
#ifdef M68_PROFILE
    struct m6_probe *profile;
#endif
} m68_instance;

struct m68_machine {
    m68_backend backend;
    uint32_t ram_size;
    m68_instance *active;
    bool accelerate, cache_ram, eager, os_114;
    bool disable_traces, disable_feedback;
    m68_pipeline pipeline;
};

#endif
