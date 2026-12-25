module driver.boards.guition_4848s040;

version (Guition4848S040):
version (display_guition_rgb):

import urt.driver.gpio;
import urt.driver.pwm;
import urt.time : MonoTime, getTime, msecs, usecs;

import manager : g_app, register_doorbell, ring_from_isr, EventPriority;
import manager.plugin;

import driver.display;
version (touch_gt911)
{
    import driver.touch;
    import driver.boards.guition_touch : GuitionTouch;
}

nothrow @nogc:

struct GuitionDisplay
{
    mixin DeclareStaticModule!"board.guition4848s040";
    static __gshared GuitionDisplay module_state;
nothrow @nogc:

    void init()
    {
        vblank_doorbell = register_doorbell(&dispatch_vblank, EventPriority.control);
        gpio_output_init(backlight, false);
        gpio_output_init(cs, true);
        gpio_output_init(clock, true);
        gpio_output_init(data, false);
        write_word(0x01);
        g_app.schedule(getTime() + 120.msecs, &configure);
    }

    void deinit()
    {
        g_app.cancel(&configure);
        g_app.cancel(&enable);
        g_app.cancel(&report_refresh);
        primary_display = DisplayBackend.init;
        frame_handler = null;
        version (touch_gt911)
        {
            GuitionTouch.module_state.sample_deadline = null;
            primary_touch.fallback = null;
        }
        pwm_close(lamp_pwm);
        gpio_output_init(backlight, false);
        lamp_level = 0;
        if (panel)
            esp_lcd_panel_del(panel);
        panel = null;
        pixels = null;
        version (touch_gt911)
            marker_count = 0;
        foreach (pin; [cs, clock, data, backlight])
            gpio_release(pin);
    }

    DisplaySurface surface() return
    {
        assert(pixels);
        return DisplaySurface(pixels[0 .. 480 * 480 * 2], 480, 480, 960, PixelFormat.rgb565_le, &present);
    }

    // Main-thread callback after the next VSYNC. Repeated requests coalesce.
    void next_vblank(FrameCallback handler)
    {
        frame_handler = handler;
        request_frame = ow_4848_frame_count();
        ow_4848_arm_vblank();
    }

private:
    static __gshared Pwm lamp_pwm;
    uint lamp_level;

    uint read_backlight() { return lamp_level; }

    enum uint lamp_period = 4096;

    bool write_backlight(uint level)
    {
        if (lamp_pwm.is_open)
        {
            if (!pwm_set_duty(lamp_pwm, perceptual_backlight_duty(level, 0, lamp_period)))
                return false;
        }
        else
            gpio_output_set(backlight, level != 0);
        lamp_level = level;
        return true;
    }

    void* panel;
    ubyte* pixels;
    version (touch_gt911)
    {
        TouchContact[5] markers;
        size_t marker_count;
    }
    ubyte vblank_doorbell;
    FrameCallback frame_handler;
    uint request_frame;
    uint first_frame;
    MonoTime sample_start;

    void configure(MonoTime)
    {
        write_word(0x36);
        write_word(0x100);
        write_word(0x3A);
        write_word(0x166);
        for (size_t i; i < panel_init.length;)
        {
            write_word(panel_init[i++]);
            uint length = panel_init[i++];
            foreach (value; panel_init[i .. i + length])
                write_word(0x100 | value);
            i += length;
        }
        write_word(0x11);
        g_app.schedule(getTime() + 120.msecs, &enable);
    }

    void enable(MonoTime)
    {
        write_word(0x29);
        int error = ow_4848_rgb_open(panel, pixels);
        if (error)
        {
            log.error("RGB panel initialization failed: ", error);
            return;
        }
        // Keep on/off control available if every hardware PWM channel is reserved.
        bool dimmable = !!pwm_acquire(lamp_pwm, PwmConfig(GpioLine(0, backlight), 4000, lamp_period, 0, false, true));
        uint maximum = dimmable ? 100 : 1;
        primary_display = DisplayBackend(&surface,
            DisplayBacklight(maximum, &read_backlight, &write_backlight), &next_vblank);
        show_test_card(surface());
        log.info("480x480 display test card presented");
        if (!primary_display.backlight.set(maximum))
            log.error("Could not enable panel backlight");
        sample_start = getTime();
        first_frame = ow_4848_frame_count();
        g_app.schedule(sample_start + 2000.msecs, &report_refresh);
        version (touch_gt911)
        {
            primary_touch.fallback = &touch_report;
            GuitionTouch.module_state.sample_deadline = &next_touch_sample;
        }
    }

    version (touch_gt911)
    MonoTime next_touch_sample(uint top, bool touching)
    {
        // Sample ahead of the topmost cursor so all contacts share one report.
        uint row = top > marker_radius ? top - marker_radius : 0;
        uint delay = ow_4848_scan_delay_us(row, 3000);
        uint max_gap = touching ? 5000 : 20000;
        if (delay > max_gap)
            delay /= (delay + max_gap - 1) / max_gap;
        return getTime() + delay.usecs;
    }

    void report_refresh(MonoTime)
    {
        uint frames = ow_4848_frame_count() - first_frame;
        log.info("LCD VSYNC: ", frames, " frames in ", (getTime() - sample_start).as!"usecs", " us");
    }

    static void dispatch_vblank(MonoTime)
    {
        auto handler = module_state.frame_handler;
        if (!handler || ow_4848_frame_count() == module_state.request_frame)
            return;
        module_state.frame_handler = null;
        handler();
    }

    version (touch_gt911)
    void touch_report(scope const(TouchContact)[] contacts)
    {
        static bool contains(scope const(TouchContact)[] points, TouchContact point)
        {
            foreach (other; points)
                if (point == other)
                    return true;
            return false;
        }

        auto previous = markers[0 .. marker_count];
        foreach (point; previous)
            if (!contains(contacts, point))
                toggle_marker(surface(), point);
        foreach (point; contacts)
            if (point.x < 480 && point.y < 480 && !contains(previous, point))
                toggle_marker(surface(), point);

        size_t count;
        foreach (point; contacts)
            if (point.x < 480 && point.y < 480)
                markers[count++] = point;
        if (count != marker_count)
            log.info("Touch contacts: ", count);
        marker_count = count;
    }

    void present(DisplayRect rect)
    {
        int error = esp_lcd_panel_draw_bitmap(panel, rect.x, rect.y, rect.x + rect.width, rect.y + rect.height, pixels);
        if (error)
            log.error("RGB panel presentation failed: ", error);
    }
}

private:

enum marker_radius = 12;

version (touch_gt911)
void toggle_marker(DisplaySurface surface, TouchContact point)
{
    import urt.util : min, max;
    enum radius = marker_radius;
    int left = max(0, int(point.x) - radius);
    int top = max(0, int(point.y) - radius);
    int right = min(int(surface.width), int(point.x) + radius + 1);
    int bottom = min(int(surface.height), int(point.y) + radius + 1);
    foreach (y; top .. bottom)
    {
        auto row = cast(ushort[])surface.pixels[y * surface.stride .. (y + 1) * surface.stride];
        foreach (x; left .. right)
        {
            int dx = x - point.x, dy = y - point.y;
            int d2 = dx * dx + dy * dy;
            if (d2 <= 4 || (d2 >= 81 && d2 <= radius * radius))
                row[x] ^= 0xFFFF;
        }
    }
    surface.present(DisplayRect(left, top, right - left, bottom - top));
}

void show_test_card(DisplaySurface surface)
{
    import driver.font.small : font_small_glyph, font_small_height, font_small_max_width;

    immutable ushort[4] colours = [0xF800, 0x07E0, 0x001F, 0xFFFF];
    foreach (index, label; "RGBW")
    {
        uint left = cast(uint)(index % 2) * surface.width / 2;
        uint top = cast(uint)(index / 2) * surface.height / 2;
        ubyte[font_small_max_width] glyph;
        uint width = font_small_glyph(label, glyph[]);
        enum scale = 8;
        uint label_x = (surface.width / 2 - width * scale) / 2;
        uint label_y = (surface.height / 2 - font_small_height * scale) / 2;
        foreach (y; 0 .. surface.height / 2)
        {
            auto row = cast(ushort[])surface.pixels[(top + y) * surface.stride .. (top + y + 1) * surface.stride];
            row[left .. left + surface.width / 2] = colours[index];
            if (y < label_y || y >= label_y + font_small_height * scale)
                continue;
            foreach (x; 0 .. width)
            {
                if (glyph[x] & (1 << ((y - label_y) / scale)))
                    row[left + label_x + x * scale .. left + label_x + (x + 1) * scale] = 0;
            }
        }
    }
    surface.present();
}

enum uint cs = 39, clock = 48, data = 47, backlight = 38;

void write_word(uint word)
{
    gpio_output_set(cs, false);
    for (uint mask = 0x100; mask; mask >>= 1)
    {
        gpio_output_set(clock, false);
        gpio_output_set(data, (word & mask) != 0);
        gpio_output_set(clock, true);
    }
    gpio_output_set(cs, true);
}

extern(C) int ow_4848_rgb_open(out void* panel, out ubyte* pixels);
extern(C) void ow_4848_arm_vblank();
extern(C) uint ow_4848_frame_count();
extern(C) uint ow_4848_scan_delay_us(uint row, uint lead_us);
extern(C) bool ow_4848_vblank_from_isr() => ring_from_isr(GuitionDisplay.module_state.vblank_doorbell);
extern(C) int esp_lcd_panel_draw_bitmap(void* panel, int x0, int y0, int x1, int y1, const(void)* pixels);
extern(C) int esp_lcd_panel_del(void* panel);

// ST7701 command, payload length, then payload in wire order.
immutable ubyte[] panel_init = [
    0xFF, 5, 0x77, 0x01, 0x00, 0x00, 0x10,
    0xC0, 2, 0x3B, 0x00,
    0xC1, 2, 0x0D, 0x02,
    0xC2, 2, 0x31, 0x05,
    0xCD, 1, 0x00,
    0xB0, 16, 0x00, 0x11, 0x18, 0x0E, 0x11, 0x06, 0x07, 0x08, 0x07, 0x22, 0x04, 0x12, 0x0F, 0xAA, 0x31, 0x18,
    0xB1, 16, 0x00, 0x11, 0x19, 0x0E, 0x12, 0x07, 0x08, 0x08, 0x08, 0x22, 0x04, 0x11, 0x11, 0xA9, 0x32, 0x18,
    0xFF, 5, 0x77, 0x01, 0x00, 0x00, 0x11,
    0xB0, 1, 0x60,
    0xB1, 1, 0x32,
    0xB2, 1, 0x07,
    0xB3, 1, 0x80,
    0xB5, 1, 0x49,
    0xB7, 1, 0x85,
    0xB8, 1, 0x21,
    0xC1, 1, 0x78,
    0xC2, 1, 0x78,
    0xE0, 3, 0x00, 0x1B, 0x02,
    0xE1, 11, 0x08, 0xA0, 0x00, 0x00, 0x07, 0xA0, 0x00, 0x00, 0x00, 0x44, 0x44,
    0xE2, 12, 0x11, 0x11, 0x44, 0x44, 0xED, 0xA0, 0x00, 0x00, 0xEC, 0xA0, 0x00, 0x00,
    0xE3, 4, 0x00, 0x00, 0x11, 0x11,
    0xE4, 2, 0x44, 0x44,
    0xE5, 16, 0x0A, 0xE9, 0xD8, 0xA0, 0x0C, 0xEB, 0xD8, 0xA0, 0x0E, 0xED, 0xD8, 0xA0, 0x10, 0xEF, 0xD8, 0xA0,
    0xE6, 4, 0x00, 0x00, 0x11, 0x11,
    0xE7, 2, 0x44, 0x44,
    0xE8, 16, 0x09, 0xE8, 0xD8, 0xA0, 0x0B, 0xEA, 0xD8, 0xA0, 0x0D, 0xEC, 0xD8, 0xA0, 0x0F, 0xEE, 0xD8, 0xA0,
    0xEB, 7, 0x02, 0x00, 0xE4, 0xE4, 0x88, 0x00, 0x40,
    0xEC, 2, 0x3C, 0x00,
    0xED, 16, 0xAB, 0x89, 0x76, 0x54, 0x02, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x20, 0x45, 0x67, 0x98, 0xBA,
    0xFF, 5, 0x77, 0x01, 0x00, 0x00, 0x13,
    0xE5, 1, 0xE4,
    0xFF, 5, 0x77, 0x01, 0x00, 0x00, 0x00,
];
