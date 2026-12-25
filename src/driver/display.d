module driver.display;

version (display):

nothrow @nogc:

enum PixelFormat : ubyte
{
    mono_page_lsb,  // eight vertical pixels per byte, top pixel in bit 0
    rgb565_le,      // row-major, red in bits 15..11, low byte first
}

alias FrameCallback = void delegate() nothrow @nogc;

enum BacklightCapability : ubyte { unavailable, on_off, dimmable }

// Levels range from 0 (off) to maximum (fully on). Zero maximum means
// unavailable, one is a switch, and larger values allow intermediate levels.
struct DisplayBacklight
{
nothrow @nogc:
    uint maximum;

    BacklightCapability capability() const pure
    {
        if (!maximum)
            return BacklightCapability.unavailable;
        return maximum == 1 ? BacklightCapability.on_off : BacklightCapability.dimmable;
    }

    this(uint maximum, typeof(read) read, typeof(write) write)
    {
        this.maximum = maximum;
        this.read = read;
        this.write = write;
    }

    uint level() const
        => maximum ? read() : 0;

    bool set(uint value)
        => maximum && value <= maximum && write(value);

private:
    uint delegate() nothrow @nogc read;
    bool delegate(uint) nothrow @nogc write;
}

// Approximate a seven-stop brightness curve over the usable PWM duty range.
uint perceptual_backlight_duty(uint percent, uint minimum, uint maximum) pure
{
    static immutable ushort[11] intensity = [0, 20, 53, 106, 192, 333, 561, 932, 1535, 2514, 4096];
    if (!percent)
        return 0;
    if (percent >= 100)
        return maximum;
    uint step = percent / 10;
    uint value = intensity[step] + ((intensity[step + 1] - intensity[step]) * (percent % 10) + 5) / 10;
    return minimum + ((maximum - minimum) * value + 2048) / 4096;
}

// Main-thread access. Borrow a surface while the panel is open. next_vblank is
// null without a sync signal; otherwise it calls back once, for the latest handler.
struct DisplayBackend
{
    DisplaySurface delegate() nothrow @nogc return surface;
    DisplayBacklight backlight;
    void delegate(FrameCallback) nothrow @nogc next_vblank;
}

// An empty surface delegate means no on-board display is currently open.
__gshared DisplayBackend primary_display;

// Called each time a panel opens, once it can be drawn on.
__gshared void delegate() nothrow @nogc display_opened;

void open_display(DisplayBackend backend)
{
    primary_display = backend;
    if (display_opened)
        display_opened();
}

struct DisplayRect
{
    uint x, y, width, height;
}

// The view expires on present or close.
struct DisplaySurface
{
nothrow @nogc:
    ubyte[] pixels;
    uint width, height;
    uint stride;    // bytes between successive rows (RGB) or eight-row pages (mono)
    PixelFormat format;
    void delegate(DisplayRect) nothrow @nogc submit;

    // Queue the changed pixels for refresh. Drivers may coalesce successive submissions.
    void present(DisplayRect rect)
    {
        if (rect.x >= width || rect.y >= height || !rect.width || !rect.height)
            return;
        if (rect.width > width - rect.x)
            rect.width = width - rect.x;
        if (rect.height > height - rect.y)
            rect.height = height - rect.y;
        submit(rect);
    }

    void present()
    {
        present(DisplayRect(0, 0, width, height));
    }
}

unittest
{
    DisplayRect last;
    uint count;
    void capture(DisplayRect rect) nothrow @nogc
    {
        last = rect;
        ++count;
    }
    ubyte[16] pixels;
    auto surface = DisplaySurface(pixels[], 4, 2, 8, PixelFormat.rgb565_le, &capture);
    surface.present(DisplayRect(3, 1, uint.max, uint.max));
    assert(last == DisplayRect(3, 1, 1, 1));
    surface.present(DisplayRect(uint.max, 0, 1, 1));
    surface.present(DisplayRect(0, 0, 0, 2));
    assert(count == 1);
    surface.present();
    assert(last == DisplayRect(0, 0, 4, 2) && count == 2);
}

unittest
{
    static struct Probe
    {
        uint current;
        uint read() nothrow @nogc { return current; }
        bool write(uint value) nothrow @nogc { current = value; return true; }
    }
    Probe probe;
    DisplayBacklight lamp;
    assert(lamp.capability == BacklightCapability.unavailable && !lamp.set(0));
    lamp = DisplayBacklight(1, &probe.read, &probe.write);
    assert(lamp.set(1) && !lamp.set(2) && lamp.level() == 1);
    assert(lamp.set(0) && lamp.level() == 0);
    assert(lamp.capability == BacklightCapability.on_off);
    lamp = DisplayBacklight(100, &probe.read, &probe.write);
    assert(lamp.capability == BacklightCapability.dimmable && lamp.set(50) && lamp.level() == 50);
}

unittest
{
    assert(perceptual_backlight_duty(0, 475, 1023) == 0);
    assert(perceptual_backlight_duty(100, 475, 1023) == 1023);
    assert(perceptual_backlight_duty(50, 0, 4096) == 333);
    uint last;
    foreach (percent; 1 .. 101)
    {
        uint duty = perceptual_backlight_duty(percent, 475, 1023);
        assert(duty >= 475 && duty >= last);
        last = duty;
    }
}
