module apps.ui.widgets;

version (ui):

import driver.display;
import driver.font.render : draw_glyph, text_width;
import driver.font.small;
import urt.string.uni : next_dchar;

nothrow @nogc:

enum WidgetKind : ubyte { spacer, row, column, stack, label, button, toggle, slider, scroll, when, icon, rule, at, ink }
enum UIIcon : ubyte { plug, bolt, warning, sun, grid, check, temperature }

// Children are in paint order. In a row or column a nonzero extent requests
// pixels on the flow axis; zero shares the space left by fixed-size children.
struct Widget
{
    WidgetKind kind;
    const(char)[] text, id;
    Widget[] children;
    uint extent;
    DisplayRect bounds;
    bool checked;
    uint value;    // slider percentage or marquee pixel offset
    bool held;
    const(char)[] element_path;
    const(char)[] match;
    ubyte font_scale;
    UIIcon icon;
    bool hidden;
    bool inverse;
    bool numeric_caption;
    CaptionAlign caption_align;
    DisplayRect placement;

    bool interactive() const pure nothrow @nogc
        => kind == WidgetKind.button || kind == WidgetKind.toggle || kind == WidgetKind.slider;
}

void layout(ref Widget widget, DisplayRect bounds)
{
    if (widget.kind == WidgetKind.at)
    {
        auto p = widget.placement;
        uint x = p.x < bounds.width ? p.x : bounds.width;
        uint y = p.y < bounds.height ? p.y : bounds.height;
        uint width = bounds.width - x;
        uint height = bounds.height - y;
        bounds = DisplayRect(bounds.x + x, bounds.y + y,
            p.width < width ? p.width : width, p.height < height ? p.height : height);
    }
    widget.bounds = bounds;
    if (widget.kind == WidgetKind.stack || widget.kind == WidgetKind.at)
    {
        foreach (ref child; widget.children)
            layout(child, bounds);
        return;
    }
    bool horizontal = widget.kind == WidgetKind.row;
    if (!horizontal && widget.kind != WidgetKind.column && widget.kind != WidgetKind.when)
        return;
    uint remaining = horizontal ? bounds.width : bounds.height;
    uint gap = 0;
    if (widget.children.length > 1)
    {
        uint gaps = cast(uint)widget.children.length - 1;
        gap = ui_skin.gap < remaining / gaps ? ui_skin.gap : remaining / gaps;
        remaining -= gap * gaps;
    }
    uint flexible;
    foreach (ref child; widget.children)
        if (child.extent)
            remaining -= child.extent < remaining ? child.extent : remaining;
        else
            ++flexible;
    uint offset;
    foreach (i, ref child; widget.children)
    {
        uint span = child.extent;
        if (!span)
        {
            span = remaining / flexible;
            --flexible;
            remaining -= span;
        }
        uint available = (horizontal ? bounds.width : bounds.height) - offset;
        available -= gap * cast(uint)(widget.children.length - i - 1);
        if (span > available)
            span = available;
        auto box = bounds;
        if (horizontal)
        {
            box.x += offset;
            box.width = span;
        }
        else
        {
            box.y += offset;
            box.height = span;
        }
        layout(child, box);
        offset += span + gap;
    }
}

// Finds the widget painted at a point; empty space passes through.
// False when the target sits inside a hidden group.
bool shown(ref const Widget within, const(Widget)* target)
{
    if (within.hidden)
        return false;
    if (&within is target)
        return true;
    foreach (ref child; within.children)
        if (shown(child, target))
            return true;
    return false;
}

Widget* hit(ref Widget widget, uint x, uint y)
{
    if (widget.hidden)
        return null;
    auto b = widget.bounds;
    if (x < b.x || y < b.y || x - b.x >= b.width || y - b.y >= b.height)
        return null;
    if (widget.kind == WidgetKind.rule)
        return y == b.y + b.height / 2 ? &widget : null;
    if (widget.kind == WidgetKind.label || widget.kind == WidgetKind.scroll ||
        widget.kind == WidgetKind.ink || widget.kind == WidgetKind.icon || widget.interactive)
        return &widget;
    foreach_reverse (ref child; widget.children)
        if (auto found = hit(child, x, y))
            return found;
    return null;
}

enum CaptionAlign : ubyte { left, center, right }

struct Skin
{
    ushort background = 0, foreground = 0xffff, accent = 0xffff, surface;
    ubyte scale = 1, gap, margin, radius;
    CaptionAlign button_align = CaptionAlign.center;
}

__gshared Skin ui_skin;

// Change only visible mark pixels. A stacked sibling can cover part of the mark.
void update_toggle(ref Widget root, ref Widget toggle, DisplaySurface s)
{
    auto mark = toggle_mark(toggle.bounds);
    bool visible;
    foreach (y; mark.y .. mark.y + mark.height)
        foreach (x; mark.x .. mark.x + mark.width)
            if (hit(root, x, y) is &toggle)
            {
                fill(s, DisplayRect(x, y, 1, 1), toggle.checked, true, true);
                visible = true;
            }
    if (visible)
        s.present(mark);
}

// Only the short strip under the caption changes when a finger enters or leaves.
void paint_press(ref Widget w, DisplaySurface s, Widget* root = null)
{
    auto b = w.bounds;
    if (!b.width || !b.height)
        return;
    uint inset = 1 + ui_skin.radius;
    if (inset > (b.width - 1) / 2)
        inset = (b.width - 1) / 2;
    uint h = 2 * ui_skin.scale;
    bool border = b.height < font_small_height * ui_skin.scale + 2 * (h + 1);
    auto strip = DisplayRect(b.x + inset, b.y + b.height - (border ? 1 : h + 1),
        b.width - 2 * inset, border ? 1 : h);
    foreach (x; strip.x .. strip.x + strip.width)
        foreach (y; strip.y .. strip.y + strip.height)
            if (!root || hit(*root, x, y) is &w)
            {
                bool ink = border ? !w.held || ((x - strip.x) / 2) % 2 != 0 : w.held;
                fill(s, DisplayRect(x, y, 1, 1), ink, true, true);
            }
    if (root)
        s.present(strip);
}

void update_slider(ref Widget root, ref Widget slider, DisplaySurface s, uint previous)
{
    paint_strip(slider, s, &root, previous);
}

void update_label(ref Widget root, ref Widget label, DisplaySurface s)
{
    paint_strip(label, s, &root);
}

bool marquee_frame(ref Widget root, ref Widget w, bool advance)
{
    if (w.hidden)
        return false;
    bool active;
    if (w.kind == WidgetKind.scroll && w.bounds.width && w.bounds.height >= font_small_height * ui_skin.scale)
    {
        uint width = text_width(w.text) * ui_skin.scale;
        if (width > w.bounds.width)
        {
            if (advance)
            {
                w.value = w.value >= width ? 0 : w.value + 1;
                paint_strip(w, primary_display.surface(), &root);
            }
            active = true;
        }
    }
    foreach (ref child; w.children)
        if (marquee_frame(root, child, advance))
            active = true;
    return active;
}

void draw(ref Widget root, DisplaySurface s)
{
    uint margin = ui_skin.margin;
    if (margin > s.width / 2)
        margin = s.width / 2;
    if (margin > s.height / 2)
        margin = s.height / 2;
    layout(root, DisplayRect(margin, margin, s.width - margin * 2, s.height - margin * 2));
    fill(s, DisplayRect(0, 0, s.width, s.height), false);
    paint_widget(root, s);
    s.present();
}

private:

uint caption_offset(CaptionAlign alignment, const(char)[] text, uint available, uint scale)
{
    if (alignment == CaptionAlign.left)
        return 0;
    foreach (i, c; text)
        if (c == '\n')
        {
            text = text[0 .. i];
            break;
        }
    uint width = text_width(text) * scale;
    if (width >= available)
        return 0;
    return (available - width) / (alignment == CaptionAlign.center ? 2 : 1);
}

void fill(DisplaySurface s, DisplayRect r, bool lit, bool accent = false, bool surface = false)
{
    if (!r.width || !r.height)
        return;
    final switch (s.format)
    {
        case PixelFormat.rgb565_le:
            foreach (y; r.y .. r.y + r.height)
            {
                size_t start = y * s.stride + 2 * r.x;
                ushort color = !lit ? (surface ? ui_skin.surface : ui_skin.background) : accent ? ui_skin.accent : ui_skin.foreground;
                auto row = s.pixels[start .. start + r.width * 2];
                if (cast(ubyte)color == color >> 8)
                    row[] = cast(ubyte)color;
                else
                    foreach (i; 0 .. r.width)
                    {
                        row[i * 2] = cast(ubyte)color;
                        row[i * 2 + 1] = cast(ubyte)(color >> 8);
                    }
            }
            break;
        case PixelFormat.mono_page_lsb:
            uint end = r.y + r.height;
            foreach (page; r.y / 8 .. (end + 7) / 8)
            {
                uint top = page * 8;
                uint lo = r.y > top ? r.y - top : 0;
                uint hi = end - top < 8 ? end - top : 8;
                ubyte mask = cast(ubyte)((1U << hi) - (1U << lo));
                size_t start = page * s.stride + r.x;
                auto dst = s.pixels[start .. start + r.width];
                if (mask == 0xff)
                    dst[] = lit ? 0xff : 0;
                else
                    foreach (ref value; dst)
                        value = lit ? cast(ubyte)(value | mask) : cast(ubyte)(value & ~mask);
            }
            break;
    }
}

void rounded_fill(DisplaySurface s, DisplayRect b, uint radius, bool border)
{
    if (radius > b.width / 2)
        radius = b.width / 2;
    if (radius > b.height / 2)
        radius = b.height / 2;
    if (!radius)
    {
        fill(s, b, border, true, true);
        return;
    }
    fill(s, DisplayRect(b.x, b.y + radius, b.width, b.height - 2 * radius), border, true, true);
    uint dx = 0;
    foreach (y; 0 .. radius)
    {
        uint dy = radius - y - 1;
        while (dx < radius && (dx + 1) * (dx + 1) + dy * dy <= radius * radius)
            ++dx;
        uint inset = radius - dx;
        auto row = DisplayRect(b.x + inset, b.y + y, b.width - inset * 2, 1);
        fill(s, row, border, true, true);
        row.y = b.y + b.height - 1 - y;
        fill(s, row, border, true, true);
    }
}

uint control_pad()
    => 1 + ui_skin.radius / 2;

DisplayRect toggle_mark(DisplayRect b)
{
    uint scale = ui_skin.scale, pad = control_pad();
    if (b.width < 2 * pad + 9 * scale || b.height < font_small_height * scale + 2 * pad)
        return DisplayRect.init;
    return DisplayRect(b.x + pad + 2 * scale, b.y + (b.height - font_small_height * scale) / 2 + 2 * scale, 3 * scale, 3 * scale);
}

void paint_icon(DisplaySurface s, DisplayRect bounds, UIIcon icon, bool foreground)
{
    struct Graphic
    {
        uint width, height;
        ushort[13] rows;
    }

    static immutable Graphic[7] graphics = [
        Graphic(14, 13, [0x208, 0x208, 0x208, 0xfff, 0x801, 0x801, 0x801, 0x801, 0x402, 0x3fc, 0x60, 0x60, 0x60]),
        Graphic(14, 13, [0x60, 0xe0, 0x1c0, 0x380, 0x700, 0xff0, 0xe0, 0x1c0, 0x380, 0x700, 0xe00, 0xc00, 0x800]),
        Graphic(14, 13, [0xc0, 0x120, 0x120, 0x2d0, 0x2d0, 0x4c8, 0x4c8, 0x8c4, 0x804, 0x10c2, 0x10c2, 0x3fff, 0x0]),
        Graphic(9, 9, [0x10, 0x101, 0x38, 0x44, 0x145, 0x44, 0x38, 0x101, 0x10, 0x0, 0x0, 0x0, 0x0]),
        Graphic(9, 9, [0x10, 0x28, 0x1ff, 0xaa, 0x7c, 0x54, 0xc6, 0xba, 0x101, 0x0, 0x0, 0x0, 0x0]),
        Graphic(14, 13, [0x2, 0x6, 0xc, 0x18, 0x30, 0x1060, 0x18c0, 0xd80, 0x700, 0x200, 0x0, 0x0, 0x0]),
        Graphic(7, 9, [0x1c, 0x14, 0x14, 0x14, 0x1c, 0x1c, 0x22, 0x2a, 0x1c, 0x0, 0x0, 0x0, 0x0]),
    ];
    const Graphic* graphic = &graphics[icon];
    if (bounds.width < graphic.width || bounds.height < graphic.height)
        return;
    uint left = bounds.x + (bounds.width - graphic.width) / 2;
    uint top = bounds.y + (bounds.height - graphic.height) / 2;
    foreach (y; 0 .. graphic.height)
        foreach (x; 0 .. graphic.width)
            if (graphic.rows[y] & (1 << (graphic.width - 1 - x)))
                fill(s, DisplayRect(left + x, top + y, 1, 1), foreground);
}

void paint_widget(ref Widget widget, DisplaySurface s)
{
    if (widget.hidden)
        return;
    auto b = widget.bounds;
    if (widget.kind == WidgetKind.ink)
    {
        fill(s, b, true);
        return;
    }
    if (widget.kind == WidgetKind.icon)
    {
        fill(s, b, widget.inverse);
        paint_icon(s, b, widget.icon, !widget.inverse);
        return;
    }
    if (widget.kind == WidgetKind.rule)
    {
        if (b.height)
            fill(s, DisplayRect(b.x, b.y + b.height / 2, b.width, 1), true);
        return;
    }
    if (widget.kind == WidgetKind.slider || widget.kind == WidgetKind.scroll || widget.kind == WidgetKind.label)
    {
        fill(s, b, widget.inverse);
        paint_strip(widget, s, null);
        return;
    }
    if (!widget.interactive)
    {
        foreach (ref child; widget.children)
            paint_widget(child, s);
        return;
    }
    fill(s, b, false);
    rounded_fill(s, b, ui_skin.radius, true);
    if (b.width > 2 && b.height > 2)
        rounded_fill(s, DisplayRect(b.x + 1, b.y + 1, b.width - 2, b.height - 2),
            ui_skin.radius ? ui_skin.radius - 1 : 0, false);
    if (widget.held)
        paint_press(widget, s);
    uint pad = control_pad();
    uint scale = ui_skin.scale;
    if (b.width <= pad * 2 || b.height < font_small_height * scale + pad * 2)
        return;
    uint x = b.x + pad, y = b.y + (b.height - font_small_height * scale) / 2;
    uint end = b.x + b.width - pad;
    if (widget.kind == WidgetKind.toggle)
    {
        if (end - x < 9 * scale)
            return;
        fill(s, DisplayRect(x, y, 7 * scale, 7 * scale), true);
        fill(s, DisplayRect(x + scale, y + scale, 5 * scale, 5 * scale), false, false, true);
        if (widget.checked)
            fill(s, toggle_mark(b), true, true);
        x += 9 * scale;
    }
    auto text = widget.text;
    x += caption_offset(ui_skin.button_align, text, end - x, scale);
    while (text.length)
    {
        size_t bytes;
        auto ch = next_dchar(text, bytes);
        if (!bytes || ch == '\n')
            break;
        text = text[bytes .. $];
        if (ch > wchar.max)
            continue;
        auto glyph = cast(wchar)ch;
        uint width = font_small_width_of(glyph);
        if (!width)
            continue;
        if (width * scale > end - x)
            break;
        if (s.format == PixelFormat.mono_page_lsb && scale == 1)
            draw_glyph(s.pixels, s.stride, (s.height + 7) / 8, x, y, glyph);
        else
        {
            ubyte[font_small_max_width] columns = void;
            font_small_glyph(glyph, columns[]);
            foreach (col; 0 .. width)
                foreach (bit; 0 .. font_small_height)
                    if (columns[col] & (1 << bit))
                        fill(s, DisplayRect(x + col * scale, y + bit * scale, scale, scale), true);
        }
        x += width * scale;
        if (end - x < font_small_gap * scale)
            break;
        x += font_small_gap * scale;
    }
}

// A dynamic widget changes only its central strip. Compose final pixels directly
// into scanout memory and preserve any opaque sibling above it.
void paint_strip(ref Widget w, DisplaySurface s, Widget* root, uint previous = uint.max)
{
    auto b = w.bounds;
    bool slider = w.kind == WidgetKind.slider;
    uint scale = w.font_scale ? w.font_scale : ui_skin.scale;
    uint height = (slider ? 5 : font_small_height) * scale;
    if (!b.width || b.height < height)
        return;
    uint top = b.y + (b.height - height) / 2;
    auto text = w.text;
    ubyte[font_small_max_width] columns;
    uint col, count;
    void next_column(out ubyte bits)
    {
        while (col >= count && text.length)
        {
            size_t n;
            auto ch = next_dchar(text, n);
            if (!n || ch == '\n')
            {
                text = null;
                break;
            }
            text = text[n .. $];
            count = ch <= wchar.max ? font_small_glyph(cast(wchar)ch, columns[]) : 0;
            if (count)
                count += font_small_gap;
            col = 0;
        }
        bits = col + font_small_gap < count ? columns[col] : 0;
        if (col < count)
            ++col;
    }
    ubyte bits;
    if (!slider)
        foreach (i; 0 .. w.value / scale)
            next_column(bits);
    uint thumb = cast(uint)(cast(ulong)(b.width - 1) * w.value / 100);
    uint old_thumb = cast(uint)(cast(ulong)(b.width - 1) * previous / 100);
    uint left = b.width, right, first = height, last;
    uint start, end = b.width;
    if (previous != uint.max)
    {
        uint low = old_thumb < thumb ? old_thumb : thumb;
        uint high = old_thumb > thumb ? old_thumb : thumb;
        start = low >= scale ? low - scale + 1 : 0;
        if (high + scale < end)
            end = high + scale;
    }
    uint caption_start = caption_offset(w.caption_align, w.text, b.width, scale);
    foreach (x; start .. end)
    {
        if (!slider && x >= caption_start && (x == caption_start || (x - caption_start + w.value) % scale == 0))
            next_column(bits);
        bool accent = slider && x <= thumb;
        bool knob = slider && thumb_covers(x, thumb, scale);
        bool old_knob = previous != uint.max && thumb_covers(x, old_thumb, scale);
        foreach (y; 0 .. height)
        {
            bool track = y / scale == 2;
            bool lit = slider ? track || knob : (bits & (1 << (y / scale))) != 0;
            if (previous != uint.max)
            {
                bool was_lit = track || old_knob;
                if (lit == was_lit && (!lit || accent == (x <= old_thumb)))
                    continue;
            }
            if (root && hit(*root, b.x + x, top + y) !is &w)
                continue;
            fill(s, DisplayRect(b.x + x, top + y, 1, 1), lit != w.inverse, accent);
            if (x < left)
                left = x;
            if (y < first)
                first = y;
            if (x >= right)
                right = x + 1;
            if (y >= last)
                last = y + 1;
        }
    }
    if (root && right)
        s.present(DisplayRect(b.x + left, top + first, right - left, last - first));
}

bool thumb_covers(uint x, uint thumb, uint scale) pure
{
    return (x < thumb ? thumb - x : x - thumb) < scale;
}

unittest
{
    static struct Probe
    {
        DisplayRect damage;
        void submit(DisplayRect rect) nothrow @nogc { damage = rect; }
    }
    Probe probe;
    Widget slider = Widget(WidgetKind.slider);
    ubyte[100 * 8 * 2] live, expected;
    auto surface = DisplaySurface(live[], 100, 8, 200, PixelFormat.rgb565_le, &probe.submit);
    slider.value = 50;
    draw(slider, surface);
    slider.value = 52;
    update_slider(slider, slider, surface, 50);
    assert(probe.damage == DisplayRect(49, 1, 3, 5));
    surface.pixels = expected[];
    draw(slider, surface);
    assert(live == expected);
}

unittest
{
    Widget[2] cells = [Widget(WidgetKind.label, "A"), Widget(WidgetKind.button, "B", "start")];
    cells[0].extent = 16;
    Widget[2] layers = [Widget(WidgetKind.row, null, null, cells[]), Widget(WidgetKind.spacer)];
    Widget root = Widget(WidgetKind.stack, null, null, layers[]);
    ubyte[64] mono;
    ubyte[32 * 16 * 2] rgb;
    static struct Probe
    {
        uint submits;
        void present(DisplayRect r) nothrow @nogc
        {
            assert(r == DisplayRect(0, 0, 32, 16));
            ++submits;
        }
    }
    Probe probe;
    draw(root, DisplaySurface(mono[], 32, 16, 32, PixelFormat.mono_page_lsb, &probe.present));
    assert(hit(root, 15, 8) is &cells[0] && hit(root, 16, 8) is &cells[1]);
    assert(hit(root, 32, 8) is null);
    draw(root, DisplaySurface(rgb[], 32, 16, 64, PixelFormat.rgb565_le, &probe.present));
    assert(probe.submits == 2);
    uint glyph_width = font_small_width_of('B');
    uint glyph_x = 16 + (16 - glyph_width) / 2;
    ubyte[font_small_max_width] columns;
    font_small_glyph('B', columns[]);
    foreach (y; 0 .. 16)
        foreach (x; 0 .. 32)
        {
            uint offset = (y * 32 + x) * 2;
            bool lit = (mono[(y / 8) * 32 + x] & (1 << (y % 8))) != 0;
            assert(rgb[offset] == (lit ? 255 : 0) && rgb[offset+1] == rgb[offset]);
            if (x > 16 && x < 31 && y > 0 && y < 15)
            {
                bool ink = x >= glyph_x && x - glyph_x < glyph_width &&
                    y >= 4 && y < 12 && (columns[x - glyph_x] & (1 << (y - 4))) != 0;
                assert(lit == ink);
            }
        }
    assert(rgb[16 * 2] == 255 && rgb[(1 * 32 + 17) * 2] == 0);
    layers[1].kind = WidgetKind.label;
    assert(hit(root, 16, 8) is &layers[1]);
    root.kind = WidgetKind.column;
    layers[0].extent = 99;
    layout(root, DisplayRect(0, 0, 13, 9));
    assert(layers[0].bounds.height == 9 && layers[1].bounds.height == 0);
}

unittest
{
    // The label covers the first column of the checkbox's three-pixel mark.
    Widget[2] overlay = [Widget(WidgetKind.label, null, null, null, 4), Widget(WidgetKind.spacer)];
    Widget[2] layers = [Widget(WidgetKind.toggle, "Grid"), Widget(WidgetKind.row, null, null, overlay[])];
    Widget root = Widget(WidgetKind.stack, null, null, layers[]);
    ubyte[32 * 16 * 2] live, reference;
    void submit(DisplayRect) nothrow @nogc {}
    foreach (format; [PixelFormat.rgb565_le, PixelFormat.mono_page_lsb])
    {
        auto surface = DisplaySurface(live[], 32, 16, format == PixelFormat.rgb565_le ? 64 : 32, format, &submit);
        auto expected = surface;
        expected.pixels = reference[];
        draw(root, surface);
        foreach (checked; [true, false])
        {
            layers[0].checked = checked;
            update_toggle(root, layers[0], surface);
            draw(root, expected);
            assert(live == reference);
        }
    }
}

unittest
{
    auto saved = ui_skin;
    scope (exit) ui_skin = saved;
    ui_skin.scale = 2;
    ui_skin.surface = 0x3800;
    ui_skin.radius = 4;
    ui_skin.gap = 3;
    ui_skin.margin = 2;
    Widget[2] cells = [Widget(WidgetKind.toggle, "A"), Widget(WidgetKind.button, "B")];
    Widget root = Widget(WidgetKind.row, null, null, cells[]);
    void submit(DisplayRect) nothrow @nogc {}
    ubyte[96 * 32 * 2] pixels, expected;
    foreach (format; [PixelFormat.rgb565_le, PixelFormat.mono_page_lsb])
    {
        auto s = DisplaySurface(pixels[], 96, 32, format == PixelFormat.rgb565_le ? 192 : 96, format, &submit);
        draw(root, s);
        assert(cells[0].bounds == DisplayRect(2, 2, 44, 28));
        assert(cells[1].bounds == DisplayRect(49, 2, 45, 28));
        assert(hit(root, 47, 10) is null);
        foreach (checked; [true, false])
        {
            cells[0].checked = checked;
            update_toggle(root, cells[0], s);
            auto reference = s;
            reference.pixels = expected[];
            draw(root, reference);
            assert(pixels == expected);
        }
    }
}

unittest
{
    Widget[2] layers = [Widget(WidgetKind.label, "A long caption"), Widget(WidgetKind.rule)];
    Widget root = Widget(WidgetKind.stack, null, null, layers[]);
    ubyte[32 * 16] live, expected;
    void submit(DisplayRect) nothrow @nogc {}
    auto s = DisplaySurface(live[], 32, 16, 32, PixelFormat.mono_page_lsb, &submit);
    draw(root, s);
    layers[0].text = "Another long one";
    update_label(root, layers[0], s);
    s.pixels = expected[];
    draw(root, s);
    assert(live == expected);

    layers[1] = Widget(WidgetKind.icon);
    draw(root, s);
    live = expected;
    layers[0].text = "Changed";
    s.pixels = live[];
    update_label(root, layers[0], s);
    s.pixels = expected[];
    draw(root, s);
    assert(live == expected);
}
