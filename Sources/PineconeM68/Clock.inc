// Host-controlled clock for interactive M68 sessions only. The deterministic
// instruction clock is always in charge within a slice. Between slices we
// advance devices toward monotonic time, never advancing CPU retirement.
// Leave about one new motion report per 30 Hz frame. Repeated
// unchanged contacts can follow once another hardware scan has elapsed.
enum { clock_slice_ticks = S5L8900_TB_HZ / 125, interactive_move_ms = 32 };

static s5l_wake_kind_t clock_wake(const s5l8900_t *m, uint32_t *ticks) {
    const s5l_wake_source_t *sources;
    unsigned count = s5l8900_wake_sources(&sources);
    s5l_wake_kind_t result = s5l8900_next_wake(m, sources, count, ticks);
    // The board wake table models the unscheduled Z2 controller. Z1 in
    // iPhone OS 1 also posts a periodic make or break report on its own.
    const s5l_mtz1_t *z = &m->mtz1;
    if (result != S5L_WAKE_UNKNOWN && z->present && z->firmware &&
        (z->held_n || z->lift_pending)) {
        uint32_t until = z->tick_acc < MTZ1_FRAME_TICKS ? MTZ1_FRAME_TICKS - z->tick_acc : 1;
        if (result != S5L_WAKE_AT || until < *ticks) *ticks = until;
        result = S5L_WAKE_AT;
    }
    // The RTC can assert a second interrupt through the GPIO cascade.
    if (result != S5L_WAKE_UNKNOWN && m->pmu.tick_hz) {
        uint32_t hz = m->pmu.tick_hz;
        uint32_t until = hz - (uint32_t)(m->pmu.tick_accum % hz);
        if (result != S5L_WAKE_AT || until < *ticks) *ticks = until;
        result = S5L_WAKE_AT;
    }
    return result;
}

// Convert a bounded number of 6 MHz ticks back to CPU clocks, accounting
// for the fractional cycle already paid. A single tick() reaches the edge
// exactly and recomputes all device levels, including the VIC cascade.
static void clock_advance(s5l8900_t *m, uint32_t ticks) {
    uint64_t needed = (uint64_t)ticks * m->cpu_hz - m->tb_accum;
    s5l8900_tick(m, (uint32_t)((needed + m->tb_hz - 1) / m->tb_hz));
}

// An interactive machine can defer device refreshes during plain RAM
// execution. Always drain through the board clock before MMIO, WFI or a
// slice exit. Stop exactly at the earliest device event.
static void clock_drain(m68_instance *i) {
    uint32_t pending = i->clock.pending;
    if (!pending) return;
    i->clock.pending = 0;
    s5l8900_tick(&i->board, pending);
}

static uint32_t clock_allowance(const s5l8900_t *m, uint32_t remaining) {
    if (m->cpu.irq_line || m->cpu.fiq_line || remaining <= 64) return 0;
    // A masked DMA channel can still move memory. A running audio
    // stream can change the device lines while instructions execute.
    for (unsigned n = 0; n < S5L8900_DMAC_COUNT; ++n)
        if (m->dmac[n].config & 1)
            for (unsigned k = 0; k < S5L_PL080_CHANNELS; ++k) {
                const s5l_pl080_chan_t *ch = &m->dmac[n].ch[k];
                if (!(ch->cfg & PL080_CFG_EN)) continue;
                // The networking driver leaves RX armed indefinitely.
                // No bytes can arrive inside a CPU slice. Resume normal
                // device timing on data, MMIO or another enabled channel.
                if (m->uart4_host_service && !m->uart4.rx_count &&
                    ch->src == S5L8900_UART4_BASE + UART_URXH &&
                    !(ch->ctrl & PL080_CTRL_SI) && (ch->ctrl & PL080_CTRL_SIZE_MASK)) continue;
                return 0;
            }
    for (unsigned n = 0; n < S5L8900_I2S_COUNT; ++n)
        if (s5l_i2s_frame_sync(&m->i2s[n]) || s5l_i2s_tx_running(&m->i2s[n])) return 0;
    // Avoid walking the entire wake table on every short instruction
    // window when an active channel already requires normal ticking.
    uint32_t edge = 0;
    if (clock_wake(m, &edge) != S5L_WAKE_AT) return 0;
    if (remaining > 2048) remaining = 2048;
    uint64_t cycles = ((uint64_t)edge * m->cpu_hz - m->tb_accum + m->tb_hz - 1) / m->tb_hz;
    return cycles < remaining ? (uint32_t)cycles : remaining;
}

// A WFI advances to at most one bounded wake edge, then yields the queue.
// The host paces only the lead left after accounting for active execution.
// This lets new input preempt a pending host delay without stalling the CPU.
static bool clock_wait(m68_instance *i) {
    s5l8900_t *m = &i->board;
    if (m->cpu.irq_line || m->cpu.fiq_line) return true;
    s5l8900_tick(m, 0);
    if (m->cpu.irq_line || m->cpu.fiq_line) return true;
    uint32_t edge = 0;
    if (clock_wake(m, &edge) != S5L_WAKE_AT) return false;
    int64_t room = clock_slice_ticks + (i->clock.debt < 0 ? i->clock.debt : 0);
    // Keep DMA and IRQ delivery at the existing serialized slice exit.
    // A ready cable requires no speculative advance of the guest clock.
    edge = uart4_wait_limit(i, edge);
    if (room > 0 && edge) clock_advance(m, edge < room ? edge : (uint32_t)room);
    return m->cpu.irq_line || m->cpu.fiq_line;
}

void m68_reset_clock(m68_machine *machine) {
    if (!machine) return;
    if (machine->active->clock.active)
        s5l8900_set_direct_ram_writes(&machine->active->board, false);
    machine->active->clock = (m68_clock){0};
}

m68_clock_stats m68_sync_clock(m68_machine *machine, uint64_t host_ns, uint32_t max_ratio) {
    if (!machine || machine->backend != m68_pinecone32) return (m68_clock_stats){0};
    m68_instance *i = machine->active;
    m68_clock *c = &i->clock;
    s5l8900_t *m = &i->board;
    if (max_ratio <= 1 || m->tb_hz != S5L8900_TB_HZ || m->cpu_hz < m->tb_hz ||
        m->tb_accum >= m->cpu_hz || m->active_host_now) {
        m68_reset_clock(machine);
        return c->stats;
    }
    if (max_ratio > 32) max_ratio = 32;
    // After the make and one scan, let the next host move replace a
    // duplicate held-contact report. Never delay a pending break, or
    // touch firmware time, report numbers or the pending packet.
    s5l_mtz1_t *z = &m->mtz1;
    if (z->held_n && !z->lift_pending && z->last_n &&
        z->last_contacts[0].phase == MTZ2_PHASE_TOUCHING &&
        z->uptime_ms - z->frame_ms <= interactive_move_ms)
        z->tick_acc = 0;
    c->stats.idle_ns = 0;
    uint64_t elapsed = host_ns - c->host_ns;
    uint64_t observed = m->timer.ticks - c->guest_ticks;
    uint64_t work = m->cpu.cycles - c->boundaries;
    // A suspended process or a backwards clock is a new anchor. Never
    // replay a debugger pause, background interval or reset as guest work.
    if (!c->active || elapsed > 250000000 || observed > S5L8900_TB_HZ ||
        work > S5L8900_CPU_HZ) {
        if (c->active) ++c->stats.clamps;
        else if (machine->cache_ram) s5l8900_set_direct_ram_writes(m, true);
        c->active = true;
        c->debt = 0;
        c->fraction = 0;
    } else {
        ++c->stats.syncs;
        uint64_t scaled = elapsed * m->tb_hz + c->fraction;
        c->fraction = scaled % 1000000000u;
        c->debt += (int64_t)(scaled / 1000000000u) - (int64_t)observed;
        if (c->debt > clock_slice_ticks) {
            c->debt = clock_slice_ticks;
            ++c->stats.clamps;
        }
        if (c->debt < -clock_slice_ticks) c->debt = -clock_slice_ticks;
        if (work && c->debt > 0) {
            uint64_t limit = work * (max_ratio - 1) * m->tb_hz / m->cpu_hz;
            uint32_t due = (uint32_t)c->debt;
            if (limit < due) {
                due = (uint32_t)limit;
                ++c->stats.clamps;
            }
            if (m->level_dirty) s5l8900_tick(m, 0);
            uint32_t edge = 0;
            unsigned mode = m->cpu.cpsr & 31;
            if (m->cpu.irq_line || m->cpu.fiq_line || mode == 0x11 || mode == 0x12) {
                // Service the current interrupt before issuing more elapsed
                // time. Otherwise a short decrementer can starve user code.
                due = 0;
                ++c->stats.wake_limits;
            } else {
                s5l_wake_kind_t wake = clock_wake(m, &edge);
                if (wake == S5L_WAKE_UNKNOWN || (wake == S5L_WAKE_AT && edge < due)) {
                    due = wake == S5L_WAKE_UNKNOWN ? 0 : edge;
                    ++c->stats.wake_limits;
                }
            }
            if (due) {
                clock_advance(m, due);
                c->debt -= due;
                c->stats.added_ticks += due;
            }
        }
        if (c->waits != i->waits && c->debt < 0)
            c->stats.idle_ns = ((uint64_t)-c->debt * 1000000000u + m->tb_hz - 1) / m->tb_hz;
    }
    c->host_ns = host_ns;
    c->guest_ticks = m->timer.ticks;
    c->boundaries = m->cpu.cycles;
    c->waits = i->waits;
    return c->stats;
}
