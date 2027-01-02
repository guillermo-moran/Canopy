// UART4 is independent of the UART0 boot console. All state belongs to a
// single machine queue. The MMIO callback only copies an octet.
enum { uart_link_capacity = m68_uart4_capacity, uart_rx_timeout_ticks = 2000,
       uart_timeout_enable = 1 << 7, uart_timeout_pending = 1 << 3 };
typedef struct {
    uint8_t bytes[uart_link_capacity];
    unsigned head, count;
} link_fifo;
struct m68_uart_link {
    link_fifo input, output;
    uint64_t overruns, timeout;
    unsigned rx_batches;
    bool bulk;
};

static void link_push(link_fifo *q, uint8_t byte) {
    q->bytes[(q->head + q->count) % uart_link_capacity] = byte;
    q->count++;
}

static uint8_t link_pop(link_fifo *q) {
    uint8_t byte = q->bytes[q->head];
    q->head = (q->head + 1) % uart_link_capacity;
    q->count--;
    return byte;
}

static void uart4_output(void *context, uint8_t byte) {
    struct m68_uart_link *l = ((m68_instance *)context)->link;
    if (l->output.count == uart_link_capacity) ++l->overruns;
    else link_push(&l->output, byte);
}

// On 4A102 the cable admits one IP frame at a time. An empty FIFO
// with queued input can make progress at this slice's handoff. Waiting
// until the next timer interrupt instead charges a sleep per 16 bytes.
// If the FIFO is still occupied, let the guest drain it normally.
static uint32_t uart4_wait_limit(const m68_instance *i, uint32_t ticks) {
    const struct m68_uart_link *l = i->link;
    if (!l || !l->bulk) return ticks;
    if (l->input.count) {
        if (i->board.uart4.rx_count) return ticks;
        // Catch up elapsed host time, without borrowing future time
        // and turning it into a host sleep while data is ready.
        int64_t due = i->clock.debt;
        if (due <= 0) return 0;
        return due < ticks ? (uint32_t)due : ticks;
    }
    if (!l->timeout) return ticks;
    uint64_t now = i->board.timer.ticks;
    if (l->timeout <= now) return 0;
    uint64_t left = l->timeout - now;
    return left < ticks ? (uint32_t)left : ticks;
}

static void uart4_service(void *context, unsigned retired) {
    m68_instance *i = context;
    link_fifo *q = &i->link->input;
    s5l_uart_t *u = &i->board.uart4;
    uint64_t now = i->board.timer.ticks;
    if (!q->count && i->link->timeout && now >= i->link->timeout) {
        i->link->timeout = 0;
        // A short PPP frame can end before the PL080 terminal count.
        // Signal the idle line so the driver drains that partial buffer.
        if (u->ucon & uart_timeout_enable) {
            u->utrstat_pending |= uart_timeout_pending;
            i->board.level_dirty = true;
            s5l8900_tick(&i->board, 0);
        }
    }
    if (!q->count || u->rx_count) return;
    i->link->timeout = now + uart_rx_timeout_ticks;
    // A busy 4A102 WebKit transfer can keep RX DMA armed for thousands
    // of slices. Refill only after the preceding group was consumed. Keep
    // the first enqueue short and return to the guest on terminal count.
    unsigned batches = retired ? i->link->rx_batches : 1;
    do {
        while (q->count && u->rx_count < 8)
            s5l_uart_rx_push(u, link_pop(q));
        s5l8900_tick(&i->board, 0);
        if (u->rx_count || !q->count || !--batches) break;
        for (unsigned n = 0; n < S5L8900_DMAC_COUNT; ++n) {
            const s5l_pl080_t *dma = &i->board.dmac[n];
            if (!dma->raw_tc) continue;
            for (unsigned k = 0; k < S5L_PL080_CHANNELS; ++k)
                if ((dma->raw_tc & (1u << k)) &&
                    dma->ch[k].src == S5L8900_UART4_BASE + UART_URXH) return;
        }
    } while (true);
}

bool m68_uart4_connect(m68_machine *machine, bool enable) {
    if (!machine) return false;
    m68_instance *i = machine->active;
    if (!!i->link == enable) return true;
    if (enable) {
        i->link = calloc(1, sizeof(*i->link));
        if (!i->link) return false;
        i->link->rx_batches = machine->os_114 && i->engine ? 2 : 1;
        if (s5l8900_set_uart4_host(&i->board, uart4_output, uart4_service, i)) return true;
    } else if (!s5l8900_set_uart4_host(&i->board, NULL, NULL, NULL)) return false;
    free(i->link);
    i->link = NULL;
    return !enable;
}

size_t m68_uart4_read(m68_machine *machine, uint8_t *bytes, size_t capacity) {
    if (!machine || !machine->active->link || !bytes) return 0;
    link_fifo *q = &machine->active->link->output;
    size_t n = q->count < capacity ? q->count : capacity;
    for (size_t j = 0; j < n; j++) bytes[j] = link_pop(q);
    return n;
}

bool m68_uart4_rx_idle(const m68_machine *machine) {
    const m68_instance *i = machine ? machine->active : NULL;
    return i && i->link && !i->link->input.count && !i->board.uart4.rx_count && !i->link->timeout;
}

size_t m68_uart4_space(const m68_machine *machine) {
    const struct m68_uart_link *l = machine ? machine->active->link : NULL;
    return l ? uart_link_capacity - l->input.count : 0;
}

bool m68_uart4_send_frame(m68_machine *machine, const uint8_t *bytes, size_t count, bool bulk) {
    if (!count || !bytes || count > m68_uart4_space(machine)) return false;
    m68_instance *i = machine->active;
    i->link->bulk = bulk && i->link->rx_batches > 1 && m68_uart4_rx_idle(machine);
    for (size_t j = 0; j < count; j++) link_push(&i->link->input, bytes[j]);
    uart4_service(i, 0);
    return true;
}

bool m68_uart4_send(m68_machine *machine, const uint8_t *bytes, size_t count) {
    return m68_uart4_send_frame(machine, bytes, count, false);
}

uint64_t m68_uart4_overruns(const m68_machine *machine) {
    return machine && machine->active->link ? machine->active->link->overruns : 0;
}
