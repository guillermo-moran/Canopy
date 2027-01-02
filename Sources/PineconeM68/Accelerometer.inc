// M68 I2C0, accelerometer,lis302dl. Model the polled register interface
// used by AppleLIS302DL. See the ST LIS302DL datasheet, register map.
enum { lis_ctrl = 0x20, lis_status = 0x27, lis_out_x = 0x29, lis_power = 0x40 };

static int16_t lis_clamp(int32_t mg) {
    return mg < -8000 ? -8000 : mg > 8000 ? 8000 : (int16_t)mg;
}

void m68_set_acceleration(m68_machine *machine, int32_t x, int32_t y, int32_t z) {
    if (!machine) return;
    m68_accelerometer *a = &machine->active->accelerometer;
    // On the M68 a positive sensor X puts the guest status bar on the
    // right edge of the portrait framebuffer (Home button on the right).
    int16_t mg[] = {-lis_clamp(x), lis_clamp(y), lis_clamp(z)};
    for (unsigned axis = 0; axis < 3; ++axis) {
        if (abs(mg[axis] - a->anchor[axis]) < 72) continue;
        memcpy(a->anchor, mg, sizeof mg);
        a->changed_at = machine->active->board.timer.ticks;
        break;
    }
    memcpy(a->mg, mg, sizeof mg);
}

bool m68_accelerometer_enabled(const m68_machine *machine) {
    return machine && (machine->active->accelerometer.reg[lis_ctrl] & lis_power);
}

// Advance lazily on read starts. The same sample is held throughout a burst,
// even if the host sends new motion between two I2C byte interrupts.
static void lis_sample(m68_instance *i) {
    m68_accelerometer *a = &i->accelerometer;
    uint8_t ctrl = a->reg[lis_ctrl];
    uint64_t now = i->board.timer.ticks;
    if (!(ctrl & lis_power) || now < a->next_sample) return;
    uint32_t period = S5L8900_TB_HZ / ((ctrl & 0x80) ? 400 : 100);
    uint64_t elapsed = (now - a->next_sample) / period;
    a->next_sample += (elapsed + 1) * period;
    const int step = (ctrl & 0x20) ? 72 : 18;
    uint8_t axes = ctrl & 7;
    a->overrun |= elapsed ? axes : a->pending & axes;
    a->pending |= axes;
    for (unsigned axis = 0; axis < 3; ++axis) {
        if (!(axes & (1u << axis))) continue;
        int value = a->mg[axis];
        int units = (value + (value < 0 ? -step/2 : step/2)) / step;
        // The HID driver coalesces identical values. SpringBoard needs
        // multiple reports over 200 ms to settle on an orientation. Model
        // one bit of sensor noise while the new reading settles.
        uint64_t age = now - a->changed_at;
        if (axis == 2 && age < S5L8900_TB_HZ / 2 &&
            ((age / (S5L8900_TB_HZ / 14)) & 1)) units += units > 0 ? -1 : 1;
        a->reg[lis_out_x + 2 * axis] = (uint8_t)(units < -128 ? -128 : units > 127 ? 127 : units);
    }
}

static bool lis_start(void *ctx, bool read) {
    m68_instance *i = ctx;
    i->accelerometer.expect_address = !read;
    if (read) lis_sample(i);
    return true;
}

static uint8_t lis_next(m68_accelerometer *a) {
    uint8_t address = a->address;
    if (a->increment) a->address = (address + 1) & 0x7f;
    return address;
}

static bool lis_write(void *ctx, uint8_t value) {
    m68_instance *i = ctx;
    m68_accelerometer *a = &i->accelerometer;
    if (a->expect_address) {
        a->expect_address = false;
        a->address = value & 0x7f;
        a->increment = (value & 0x80) != 0;
        return true;
    }
    uint8_t r = lis_next(a);
    if (r >= lis_ctrl && r <= 0x22) a->reg[r] = value;
    if (r == lis_ctrl) {
        a->changed_at = a->next_sample = i->board.timer.ticks;
        a->pending = a->overrun = 0;
    }
    return true;
}

static uint8_t lis_read(void *ctx) {
    m68_accelerometer *a = &((m68_instance *)ctx)->accelerometer;
    uint8_t r = lis_next(a);
    if (r == lis_status) {
        return a->pending | (a->pending == 7 ? 8 : 0) |
               (a->overrun << 4) | (a->overrun ? 0x80 : 0);
    }
    if (r >= lis_out_x && r <= lis_out_x + 4 && (r & 1)) {
        unsigned bit = 1u << ((r - lis_out_x) / 2);
        a->pending &= ~bit;
        a->overrun &= ~bit;
    }
    return r < sizeof a->reg ? a->reg[r] : 0;
}

static bool accelerometer_attach(m68_instance *i) {
    m68_accelerometer *a = &i->accelerometer;
    a->reg[0x0f] = 0x3b;
    a->reg[lis_ctrl] = 7;
    a->mg[1] = a->anchor[1] = -1000;
    s5l_i2c_slave_t sensor = { .addr = 0x1d, .ctx = i, .start = lis_start,
                               .write = lis_write, .read = lis_read };
    return s5l_i2c_attach(&i->board.i2c[0], &sensor);
}
