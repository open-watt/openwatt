module apps.ui.layout;

version (ui):

import apps.ui.widgets;
import urt.array : Array;
import urt.mem : alloc_array, free;
import urt.string : MaxStringLen, String, make_string;

nothrow @nogc:

// Source owns every text and identifier slice. Only file-created nodes own children.
struct ScreenFile
{
nothrow @nogc:
    @disable this(this);
    Widget root;
    String source;
    uint line_number;
    enum max_widgets = 512;

    ~this()
    {
        release(root);
    }

    bool parse(const(char)[] data)
    {
        release(root);
        if (data.length > MaxStringLen)
            return false;
        source = data.make_string();
        auto rest = cast(const(char)[])source[];
        root = Widget(WidgetKind.column);
        line_number = 0;
        widgets = 0;
        return children(root, rest, 0) && root.children.length != 0;
    }

private:
    uint widgets;

    bool children(ref Widget parent, ref const(char)[] rest, uint depth)
    {
        Array!Widget nodes;
        bool complete = false;
        scope (exit)
            if (!complete)
                foreach (ref node; nodes[])
                    release(node);
        while (rest.length)
        {
            auto row = line(rest);
            ++line_number;
            if (!row.length || row[0] == '#')
                continue;
            auto kind = token(row);
            if (kind == "end")
            {
                if (!depth || row.length)
                    return false;
                complete = true;
                break;
            }
            if (++widgets > max_widgets)
                return false;
            Widget node;
            if (kind[0] >= '0' && kind[0] <= '9')
            {
                if (!number(kind, node.extent))
                    return false;
                kind = token(row);
            }
            if (kind == "reverse")
            {
                node.inverse = true;
                kind = token(row);
            }
            if (kind == "right" || kind == "center")
            {
                node.caption_align = kind == "right" ? CaptionAlign.right : CaptionAlign.center;
                kind = token(row);
                if (kind != "text" && kind != "large" && kind != "large-number")
                    return false;
            }
            if (node.inverse && kind != "text" && kind != "large" && kind != "icon")
                return false;
            switch (kind)
            {
                case "row": node.kind = WidgetKind.row; break;
                case "column": node.kind = WidgetKind.column; break;
                case "stack": node.kind = WidgetKind.stack; break;
                case "space": node.kind = WidgetKind.spacer; break;
                case "text": node.kind = WidgetKind.label; break;
                case "large": node.kind = WidgetKind.label; node.font_scale = 2; break;
                case "large-number":
                    node.kind = WidgetKind.label;
                    node.font_scale = 2;
                    node.numeric_caption = true;
                    break;
                case "rule": node.kind = WidgetKind.rule; break;
                case "ink": node.kind = WidgetKind.ink; break;
                case "at":
                    node.kind = WidgetKind.at;
                    if (parent.kind != WidgetKind.stack ||
                        !number(token(row), node.placement.x) || !number(token(row), node.placement.y) ||
                        !number(token(row), node.placement.width) || !number(token(row), node.placement.height) ||
                        !node.placement.width || !node.placement.height)
                        return false;
                    break;
                case "icon":
                    node.kind = WidgetKind.icon;
                    switch (row)
                    {
                        case "plug": node.icon = UIIcon.plug; break;
                        case "bolt": node.icon = UIIcon.bolt; break;
                        case "warning": node.icon = UIIcon.warning; break;
                        case "sun": node.icon = UIIcon.sun; break;
                        case "grid": node.icon = UIIcon.grid; break;
                        case "check": node.icon = UIIcon.check; break;
                        case "temperature": node.icon = UIIcon.temperature; break;
                        default: return false;
                    }
                    row = null;
                    break;
                case "when":
                    node.kind = WidgetKind.when;
                    node.hidden = true;
                    if (!row.length || row[0] != '@')
                        return false;
                    node.element_path = token(row)[1 .. $];
                    node.match = token(row);
                    if (!node.element_path.length || !node.match.length)
                        return false;
                    break;
                case "scroll": node.kind = WidgetKind.scroll; break;
                case "button": node.kind = WidgetKind.button; break;
                case "toggle": node.kind = WidgetKind.toggle; break;
                case "slider": node.kind = WidgetKind.slider; break;
                default: return false;
            }
            if (node.interactive)
            {
                node.id = token(row);
                if (!node.id.length)
                    return false;
                foreach (c; node.id)
                    if (c == '/' || c == '?')
                        return false;
            }
            if ((node.interactive || node.kind == WidgetKind.label) && row.length && row[0] == '@')
            {
                node.element_path = token(row)[1 .. $];
                if (!node.element_path.length)
                    return false;
            }
            if (node.kind == WidgetKind.slider)
            {
                if (row.length && (!number(row, node.value) || node.value > 100))
                    return false;
            }
            else if (node.kind == WidgetKind.spacer || node.kind == WidgetKind.rule || node.kind == WidgetKind.ink)
            {
                if (row.length)
                    return false;
            }
            else if (node.kind == WidgetKind.row || node.kind == WidgetKind.column ||
                     node.kind == WidgetKind.stack || node.kind == WidgetKind.when || node.kind == WidgetKind.at)
            {
                if (row.length || depth >= 16 || !children(node, rest, depth+1))
                    return false;
            }
            else
                node.text = row;
            nodes ~= node;
        }
        if (depth && !complete)
            return false;
        parent.children = alloc_array!Widget(nodes.length);
        parent.children[] = nodes[];
        complete = true;
        return true;
    }
}

bool parse_skin(const(char)[] data, out Skin skin)
{
    bool any, has_surface;
    while (data.length)
    {
        auto row = line(data);
        if (!row.length || row[0] == '#')
            continue;
        auto key = token(row);
        any = true;
        if (key == "button-align")
        {
            switch (row)
            {
                case "left": skin.button_align = CaptionAlign.left; break;
                case "center": skin.button_align = CaptionAlign.center; break;
                case "right": skin.button_align = CaptionAlign.right; break;
                default: return false;
            }
            continue;
        }
        if (key == "scale" || key == "gap" || key == "margin" || key == "radius")
        {
            uint value;
            if (!number(row, value) || value > 32)
                return false;
            if (key == "scale")
            {
                if (!value || value > 4)
                    return false;
                skin.scale = cast(ubyte)value;
            }
            else if (key == "gap")
                skin.gap = cast(ubyte)value;
            else if (key == "margin")
                skin.margin = cast(ubyte)value;
            else
                skin.radius = cast(ubyte)value;
            continue;
        }
        if (row.length != 7 || row[0] != '#')
            return false;
        uint rgb;
        foreach (c; row[1 .. $])
        {
            if (c >= '0' && c <= '9')
                rgb = rgb * 16 + c-'0';
            else if ((c | 32) >= 'a' && (c | 32) <= 'f')
                rgb = rgb * 16 + (c | 32)-'a'+10;
            else
                return false;
        }
        ushort color = cast(ushort)(((rgb >> 8) & 0xf800) | ((rgb >> 5) & 0x7e0) | ((rgb >> 3) & 31));
        switch (key)
        {
            case "background": skin.background = color; break;
            case "foreground": skin.foreground = color; break;
            case "accent": skin.accent = color; break;
            case "surface": skin.surface = color; has_surface = true; break;
            default: return false;
        }
    }
    if (!has_surface)
        skin.surface = skin.background;
    return any;
}

private:

const(char)[] trim(const(char)[] s)
{
    while (s.length && s[0] <= ' ')
        s = s[1 .. $];
    while (s.length && s[$-1] <= ' ')
        s = s[0 .. $-1];
    return s;
}

const(char)[] token(ref const(char)[] s)
{
    size_t i;
    while (i < s.length && s[i] > ' ')
        ++i;
    auto word = s[0 .. i];
    s = trim(s[i .. $]);
    return word;
}

const(char)[] line(ref const(char)[] s)
{
    size_t i;
    while (i < s.length && s[i] != '\n')
        ++i;
    auto row = trim(s[0 .. i]);
    s = i < s.length ? s[i+1 .. $] : null;
    return row;
}

bool number(const(char)[] s, out uint n)
{
    if (!s.length)
        return false;
    foreach (c; s)
    {
        if (c < '0' || c > '9' || n > (uint.max - (c-'0')) / 10)
            return false;
        n = n * 10 + c-'0';
    }
    return true;
}

void release(ref Widget w)
{
    foreach (ref child; w.children)
        release(child);
    free(w.children);
    w.children = null;
}

unittest
{
    ScreenFile screen;
    assert(screen.parse("row\n  12 text Hello world\n  slider gain 50\nend"));
    auto kids = screen.root.children[0].children;
    assert(kids[0].extent == 12 && kids[0].text == "Hello world");
    assert(kids[1].id == "gain" && kids[1].value == 50);
    assert(!screen.parse("row\nrow\nend"));
    assert(!screen.parse("slider gain 101"));
    assert(!screen.parse("button a/click Go") && !screen.parse("toggle a?b Go"));
    char[4 * (ScreenFile.max_widgets + 1)] many;
    foreach (i, ref c; many)
        c = "ink\n"[i % 4];
    assert(screen.parse(many[0 .. $ - 4]) && screen.root.children.length == ScreenFile.max_widgets);
    assert(!screen.parse(many[]) && screen.line_number == ScreenFile.max_widgets + 1);
    assert(screen.parse("text @evse.state State\ntoggle enabled @evse.enable Enable"));
    assert(screen.root.children[0].element_path == "evse.state");
    assert(screen.root.children[1].element_path == "evse.enable" && screen.root.children[1].text == "Enable");
    assert(screen.parse("stack\nwhen @evse.state ready\nlarge READY\nicon plug\nend\nend\n1 rule"));
    auto conditional = &screen.root.children[0].children[0];
    assert(conditional.hidden && conditional.element_path == "evse.state" && conditional.match == "ready");
    assert(conditional.children[0].font_scale == 2 && conditional.children[1].icon == UIIcon.plug);
    assert(!screen.parse("when evse.state ready\ntext Ready\nend"));
    assert(screen.parse("stack\nat 0 55 128 9\nink\nend\nat 79 56 45 8\nreverse right text A\nend\nend"));
    import driver.display : DisplayRect, DisplaySurface, PixelFormat;
    ubyte[1024] lcd;
    void submit(DisplayRect) nothrow @nogc {}
    draw(screen.root, DisplaySurface(lcd[], 128, 64, 128, PixelFormat.mono_page_lsb, &submit));
    foreach (pixel; lcd[6 * 128 .. 7 * 128])
        assert(pixel == 0x80);
    assert(lcd[896] == 0xff && lcd[$ - 1] == 0xff);
    assert(lcd[896 + 120] == cast(ubyte)~0x7e && lcd[896 + 124] == 0xff);
    assert(!screen.parse("at 3 56 49 8\ntext A\nend"));
    Skin palette;
    assert(parse_skin("accent #ff0000", palette) && palette.accent == 0xf800);
    assert(!parse_skin("accent #qq0000", palette));
    assert(parse_skin("background #0000ff\ngap 6\nbutton-align right\nscale 2", palette));
    assert(palette.surface == palette.background && palette.gap == 6 &&
        palette.button_align == CaptionAlign.right && palette.scale == 2);
    assert(!parse_skin("scale 0", palette) && !parse_skin("button-align middle", palette));
}
