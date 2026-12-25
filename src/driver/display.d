module driver.display;

version (display):

nothrow @nogc:

enum PixelFormat : ubyte
{
    mono_page_lsb,  // eight vertical pixels per byte, top pixel in bit 0
    rgb565_le,      // row-major, red in bits 15..11, low byte first
}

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

// Main-thread access. Borrow a surface while the panel is open.
struct DisplayBackend
{
    DisplaySurface delegate() nothrow @nogc return surface;
    DisplayBacklight backlight;
}

// An empty surface delegate means no on-board display is currently open.
__gshared DisplayBackend primary_display;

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
