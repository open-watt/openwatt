module manager.config;

import urt.array;
import urt.log;
import urt.string;

nothrow @nogc:


enum DirectiveDelimiter = '$';
enum CommentDelimiter = '#';


struct ConfItem
{
    this(this) @disable;

    const(char)[] name;
    const(char)[] value;
    Array!ConfItem sub_items;

    this(ref typeof(this) other) nothrow @nogc
    {
        this.name = other.name;
        this.value = other.value;
        this.sub_items = other.sub_items[];
    }
}

// false when the text is indented further than it can follow
bool parse_config(const(char)[] text, out ConfItem root)
{
    struct ParseStack
    {
        ulong indent;
        ConfItem* item;
    }

    int depth = 0;
    ParseStack[16] stack;
    stack[0].item = &root;

    while (!text.empty)
    {
        const(char)[] line = text.takeLine;
        size_t width = line.length;
        ulong indent;
        line = line.strip_indentation(indent);
        width -= line.length;
        line = line.trim_comment!CommentDelimiter;
        if (line.empty)
            continue;

        if (width > max_indent_width || (indent > stack[depth].indent && depth + 1 == stack.length))
        {
            writeWarning("Config is nested too deeply at: ", line);
            return false;
        }

        const(char)[] key, value = line;
        if (line[0] == DirectiveDelimiter)
            key = value.split!' ';
        else
            key = value.split!':';

        if (indent > stack[depth].indent)
        {
            if (depth == 0 && stack[0].item.sub_items.length == 0)
                stack[0].indent = indent;
            else
            {
                stack[depth + 1].item = &stack[depth].item.sub_items[$-1];
                stack[++depth].indent = indent;
            }
        }
        else if (indent < stack[depth].indent)
        {
            while (depth > 0)
            {
                --depth;
                if (indent == stack[depth].indent)
                    break;
                if (indent > stack[depth].indent)
                    assert(0); // ?!! indent level didn't exist in outer scope
            }
        }

        if (!key.empty && key[0] == DirectiveDelimiter)
        {
            if (key[] == DirectiveDelimiter ~ "import")
            {
                assert(false);
//                ConfItem subConfig = parse_config_file(value);
//                stack[depth].item.sub_items ~= subConfig.sub_items[];
            }
        }
        else
            stack[depth].item.sub_items ~= ConfItem(key, value);
    }

    return true;
}


private:

// each character takes two bits of the indent pattern
enum max_indent_width = ulong.sizeof * 4;

const(char)[] strip_indentation(const(char)[] s, out ulong indent_pattern)
{
    ulong pattern = 0;
    size_t i = 0;
    for (; i < s.length; ++i)
    {
        if (s[i] == ' ')
            pattern = (pattern << 2) | 1;
        else if (s[i] == '\t')
            pattern = (pattern << 2) | 2;
        else
            break;
    }
    indent_pattern = pattern;
    return s[i .. $];
}

inout(char)[] trim_comment(char Delimiter)(inout(char)[] s) pure
{
    size_t i = 0;
    uint in_quotes;
    for (; i < s.length; ++i)
    {
        if (s[i] == '"' && (!in_quotes || (in_quotes == 1 && s[i-1] != '\\')))
            in_quotes ^= 1;
        else if (s[i] == '\'' && (!in_quotes || (in_quotes == 2 && s[i-1] != '\\')))
            in_quotes ^= 2;
        else if (s[i] == '`' && (!in_quotes || (in_quotes == 4 && s[i-1] != '\\')))
            in_quotes ^= 4;
        else if (s[i] == Delimiter && !in_quotes)
            break;
    }
    while(i > 0 && (s[i-1] == ' ' || s[i-1] == '\t'))
        --i;
    return s[0 .. i];
}

unittest
{
    static bool parses(size_t levels)
    {
        char[256] text = void;
        size_t length;
        foreach (i; 0 .. levels)
        {
            text[length .. length + i] = '\t';
            length += i;
            text[length .. length + 3] = "a:\n";
            length += 3;
        }
        ConfItem root;
        return parse_config(text[0 .. length], root);
    }
    assert(parses(16));
    assert(!parses(17));

    ConfItem root;
    enum string spaces = "                                ";
    static assert(spaces.length == max_indent_width);
    assert(parse_config("a:\n" ~ spaces ~ "b:\n", root));
    assert(!parse_config("a:\n" ~ spaces ~ " b:\n", root));
}
