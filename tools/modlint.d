// Run from the repository root as `dmd -run tools/modlint.d [--report]`. Checks the code against modules.mk.
module modlint;

import std.algorithm : canFind, endsWith, map, sort, startsWith;
import std.array : array, join, replace, split;
import std.file : SpanMode, dirEntries, exists, readText;
import std.regex : ctRegex, matchAll;
import std.stdio;
import std.string : indexOf, strip;

enum predefined_versions = ["all", "assert", "linux", "none", "unittest"];

struct Registry
{
    string[][string] requires;
    string[][string] owns;
}

struct Source
{
    Token[] tokens;
    string[] boxes;
    string placed;
    size_t module_end;
    bool[size_t] box_colons;
}

Registry registry;
Source[string] sources;
bool[string] tested;
string[] errors;
string[] box_reports;
string[] crossings;
string[] redundant_rows;

int main(string[] args)
{
    bool report = args.canFind("--report");
    read_registry("modules.mk");

    string[] paths = dirEntries("src", "*.d", SpanMode.depth).map!(e => e.name.replace("\\", "/")).array.sort.array;
    foreach (path; paths)
        sources[path] = read_source(path);
    foreach (ref s; sources)
        foreach (k, ref tok; s.tokens)
        {
            bool at(size_t i, char kind, string text = null) => i < s.tokens.length && s.tokens[i].kind == kind && (text is null || s.tokens[i].text == text);
            if (at(k, 'i', "version") && at(k + 1, 'p', "(") && at(k + 2, 'i') && at(k + 3, 'p', ")"))
                tested[s.tokens[k + 2].text] = true;
            else if (at(k, 'i', "has") && at(k + 1, 'p', "!"))
                tested[at(k + 2, 's') ? s.tokens[k + 2].text : at(k + 3, 's') ? s.tokens[k + 3].text : null] = true;
        }
    foreach (path; paths)
        sources[path].placed = place(path);
    if (args.canFind("--owners"))
    {
        foreach (path; paths)
            writeln(path, " ", owners_of(path).join("+"));
        return 0;
    }
    find_redundant_rows(paths);
    foreach (path; paths)
        check_source(path);

    foreach (e; errors)
        stderr.writeln(e);
    if (report)
    {
        foreach (line; redundant_rows ~ box_reports ~ crossings)
            writeln(line);
    }
    writefln("modlint: %s error(s); report: %s owns row(s) a naming convention already covers, %s file(s) not boxed as the module that owns them, %s import(s) crossing into an unrequired module%s",
             errors.length, redundant_rows.length, box_reports.length, crossings.length, report ? "" : " (--report lists them)");
    return errors.length ? 1 : 0;
}

void read_registry(string path)
{
    auto calls = ctRegex!(`^[ \t]*\$\(call (module|owns),([^\n]*)\)\s*$`, "m");
    foreach (m; readText(path).matchAll(calls))
    {
        string[] fields = top_level_split(m[2]);
        string key = fields[0].strip;
        string second = fields.length > 1 ? fields[1].strip : null;
        if (m[1] == "owns")
            registry.owns[key] = second.split;
        else
        {
            registry.requires[key] = second.split.map!(r => r.endsWith("?") || r.endsWith("!") ? r[0 .. $ - 1] : r).array;
            if (fields.length > 2)
                registry.requires[key] ~= fields[2].split;
        }
    }
    foreach (key, paths; registry.owns)
        if (!is_module(key))
            errors ~= "modules.mk: owns names '" ~ key ~ "', which is not a module";
}

string[] top_level_split(string s)
{
    string[] parts;
    int depth;
    size_t start;
    foreach (i, c; s)
    {
        if (c == '(')
            ++depth;
        else if (c == ')')
            --depth;
        else if (c == ',' && depth == 0)
        {
            parts ~= s[start .. i];
            start = i + 1;
        }
    }
    return parts ~ s[start .. $];
}

bool is_module(string key) => (key in registry.requires) !is null;

bool owns_code(string key) => is_module(key) && (registry.requires[key].length == 0 || key in tested);

string longest_key(string name, size_t past)
{
    if (owns_code(name))
        return name;
    string best;
    foreach (k, r; registry.requires)
        if (owns_code(k) && k.length > past && name.startsWith(k ~ "_") && k.length > best.length)
            best = k;
    return best;
}

string place(string path, bool[string] skipped = null)
{
    string[] segments = path["src/".length .. $ - ".d".length].split("/");
    string[] dirs = segments[0 .. $ - 1];
    foreach (i; 0 .. segments.length)
        if (string k = longest_key(segments[i .. $].join("_"), segments[i .. $ - 1].join("_").length))
            return k;
    string rel = path["src/".length .. $];
    string table_key, table_row;
    foreach (key, rows; registry.owns)
        foreach (row; rows)
            if (rel.startsWith(row) && row.length > table_row.length && (key ~ " " ~ row) !in skipped)
            {
                table_key = key;
                table_row = row;
            }
    if (table_key)
        return table_key;
    foreach_reverse (j; 1 .. dirs.length + 1)
        foreach (i; 0 .. j)
            if (owns_code(dirs[i .. j].join("_")))
                return dirs[i .. j].join("_");
    return null;
}

void find_redundant_rows(string[] paths)
{
    string[] rows;
    foreach (key, list; registry.owns)
        foreach (row; list)
            rows ~= key ~ " " ~ row;
    bool[string] skipped;
    foreach (entry; rows.sort)
    {
        string key = entry.split[0], row = entry.split[1];
        bool covers, needed;
        foreach (path; paths)
        {
            if (!path["src/".length .. $].startsWith(row) || place(path, skipped) != key)
                continue;
            covers = true;
            skipped[entry] = true;
            needed |= place(path, skipped) != key;
            skipped.remove(entry);
        }
        if (needed)
            continue;
        skipped[entry] = true;
        redundant_rows ~= "modules.mk: owns " ~ key ~ " " ~ row ~ (covers ? " is placed by naming convention; delete it" : " places no file; delete it");
    }
}

string[] owners_of(string path)
{
    Source* s = path in sources;
    if (!s)
        return null;
    return s.boxes.length ? s.boxes : s.placed ? [s.placed] : null;
}

bool[string] allowed_from(string[] keys)
{
    bool[string] seen;
    void visit(string k)
    {
        if (k in seen)
            return;
        seen[k] = true;
        foreach (r; registry.requires.get(k, null))
            visit(r);
    }
    foreach (k; keys)
        visit(k);
    return seen;
}

void check_key(string path, size_t line, string key, string how)
{
    if (key !in registry.requires)
        errors ~= format_at(path, line, how ~ " names '" ~ key ~ "', which is not in modules.mk");
}

string format_at(string path, size_t line, string message)
{
    import std.conv : to;
    return path ~ "(" ~ line.to!string ~ "): " ~ message;
}

struct Token
{
    char kind;
    string text;
    size_t line;
}

bool is_ident_char(char c) => (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';

Token[] lex(string s)
{
    Token[] tokens;
    size_t line = 1, i, token_string_line, token_string_begin;
    int token_string;
    void emit(Token token)
    {
        if (!token_string)
            tokens ~= token;
        else if (token.kind == 'p' && token.text == "{")
            ++token_string;
        else if (token.kind == 'p' && token.text == "}")
            --token_string;
    }
    while (i < s.length)
    {
        char c = s[i];
        char next = i + 1 < s.length ? s[i + 1] : 0;
        if (c == '\n')
        {
            ++line;
            ++i;
        }
        else if (c == ' ' || c == '\t' || c == '\r')
            ++i;
        else if (c == '/' && next == '/')
        {
            while (i < s.length && s[i] != '\n')
                ++i;
        }
        else if (c == '/' && next == '*')
        {
            for (i += 2; i < s.length && !(s[i] == '*' && i + 1 < s.length && s[i + 1] == '/'); ++i)
                line += s[i] == '\n';
            i += 2;
        }
        else if (c == '/' && next == '+')
        {
            int depth = 1;
            for (i += 2; i < s.length && depth; )
            {
                char a = s[i], b = i + 1 < s.length ? s[i + 1] : 0;
                if (a == '/' && b == '+')
                {
                    ++depth;
                    i += 2;
                }
                else if (a == '+' && b == '/')
                {
                    --depth;
                    i += 2;
                }
                else
                {
                    line += a == '\n';
                    ++i;
                }
            }
        }
        else if (c == '"' || c == '`' || ((c == 'r' || c == 'x') && next == '"'))
        {
            bool raw = c != '"';
            char quote = c == '`' ? '`' : '"';
            size_t start_line = line;
            i += c == 'r' || c == 'x' ? 2 : 1;
            size_t begin = i;
            for (; i < s.length && s[i] != quote; ++i)
            {
                line += s[i] == '\n';
                if (!raw && s[i] == '\\')
                    ++i;
            }
            emit(Token('s', s[begin .. i < s.length ? i : s.length], start_line));
            ++i;
            if (i < s.length && (s[i] == 'c' || s[i] == 'w' || s[i] == 'd') && !(i + 1 < s.length && is_ident_char(s[i + 1])))
                ++i;
        }
        else if (c == 'q' && next == '{')
        {
            if (!token_string)
            {
                token_string_line = line;
                token_string_begin = i + 2;
            }
            ++token_string;
            i += 2;
        }
        else if (c == 'q' && next == '"')
        {
            size_t start_line = line;
            i += 2;
            size_t begin, end;
            char open = i < s.length ? s[i] : 0;
            immutable string pairs = "([{<)]}>";
            if (auto at_pair = pairs[0 .. 4].indexOf(open) + 1)
            {
                char close = pairs[4 + at_pair - 1];
                int depth;
                begin = i + 1;
                for (; i < s.length; ++i)
                {
                    line += s[i] == '\n';
                    if (s[i] == open)
                        ++depth;
                    else if (s[i] == close && --depth == 0)
                        break;
                }
                end = i;
                i += 2;
            }
            else if (is_ident_char(open))
            {
                size_t name = i;
                while (i < s.length && is_ident_char(s[i]))
                    ++i;
                string delimiter = "\n" ~ s[name .. i] ~ "\"";
                while (i < s.length && s[i] != '\n')
                    ++i;
                begin = i;
                for (; i < s.length && !s[i .. $].startsWith(delimiter); ++i)
                    line += s[i] == '\n';
                end = i;
                i += delimiter.length;
                ++line;
            }
            else
            {
                begin = ++i;
                for (; i + 1 < s.length && !(s[i] == open && s[i + 1] == '"'); ++i)
                    line += s[i] == '\n';
                end = i;
                i += 2;
            }
            emit(Token('s', s[begin .. end < s.length ? end : s.length], start_line));
        }
        else if (c == '\'')
        {
            for (++i; i < s.length && s[i] != '\''; ++i)
                if (s[i] == '\\')
                    ++i;
            ++i;
        }
        else if (is_ident_char(c))
        {
            size_t begin = i;
            while (i < s.length && is_ident_char(s[i]))
                ++i;
            emit(Token(c >= '0' && c <= '9' ? 'n' : 'i', s[begin .. i], line));
        }
        else
        {
            if (token_string == 1 && c == '}')
            {
                token_string = 0;
                tokens ~= Token('s', s[token_string_begin .. i].strip, token_string_line);
            }
            else
                emit(Token('p', s[i .. i + 1], line));
            ++i;
        }
    }
    return tokens;
}

Source read_source(string path)
{
    Source src;
    src.tokens = lex(readText(path));
    Token[] t = src.tokens;
    bool at(size_t k, char kind, string text = null) => k < t.length && t[k].kind == kind && (text is null || t[k].text == text);
    if (!at(0, 'i', "module"))
        return src;
    size_t k = 0;
    while (k < t.length && !at(k, 'p', ";"))
        ++k;
    src.module_end = k;
    for (++k; at(k, 'i', "version") && at(k + 1, 'p', "(") && at(k + 2, 'i') && at(k + 3, 'p', ")") && at(k + 4, 'p', ":"); k += 5)
        if (is_module(t[k + 2].text))
        {
            src.boxes ~= t[k + 2].text;
            src.box_colons[k + 4] = true;
        }
    return src;
}

void check_source(string path)
{
    Source* src = &sources[path];
    Token[] t = src.tokens;
    bool at(size_t k, char kind, string text = null) => k < t.length && t[k].kind == kind && (text is null || t[k].text == text);

    string[] owners = owners_of(path);
    string owner_name = owners.length ? owners.join("+") : "core";
    bool[string] allowed = allowed_from(owners);
    if (src.placed && !src.boxes.canFind(src.placed))
        box_reports ~= path ~ ": belongs to " ~ src.placed ~ ", but does not open with version (" ~ src.placed ~ "):";

    bool gated;
    int depth;
    size_t[] parens;
    string[size_t] guard_of;

    foreach (k, tok; t)
    {
        if (at(k, 'p', "("))
            parens ~= k;
        else if (at(k, 'p', ")") && parens.length)
        {
            size_t open = parens[$ - 1];
            parens = parens[0 .. $ - 1];
            if (open > 0 && t[open - 1].kind == 'i')
                guard_of[k] = t[open - 1].text;
        }
        else if (at(k, 'p', ":") && depth == 0 && k > src.module_end && k !in src.box_colons
                 && ((at(k - 1, 'p', ")") && ["version", "if", "debug"].canFind(guard_of.get(k - 1, null))) || at(k - 1, 'i', "debug")))
            gated = true;

        if (at(k, 'i', "has") && at(k + 1, 'p', "!"))
        {
            if (at(k + 2, 's'))
                check_key(path, tok.line, t[k + 2].text, "has!");
            else if (at(k + 2, 'p', "(") && at(k + 3, 's') && at(k + 4, 'p', ")"))
                check_key(path, tok.line, t[k + 3].text, "has!");
        }
        else if (at(k, 'i', "version") && at(k + 1, 'p', "(") && at(k + 2, 'i') && at(k + 3, 'p', ")"))
        {
            string key = t[k + 2].text;
            if (key[0] >= 'a' && key[0] <= 'z' && !predefined_versions.canFind(key))
                check_key(path, tok.line, key, "version");
        }
        else if (at(k, 'p', "{"))
            ++depth;
        else if (at(k, 'p', "}"))
            --depth;
        else if (at(k, 'i', "import") && depth == 0 && !gated && !at(k + 1, 'p', "(") && !conditional(t, k))
        {
            foreach (name; import_names(t, k + 1))
            {
                string[] targets = owners_of_import(name);
                bool reachable = true;
                foreach (target; targets)
                    reachable &= owners.canFind(target) || (target in allowed) !is null;
                if (!reachable)
                    crossings ~= format_at(path, tok.line, owner_name ~ " imports " ~ name ~ ", which belongs to " ~ targets.join("+"));
            }
        }
    }
}

bool conditional(Token[] t, size_t k)
{
    while (k > 0 && t[k - 1].kind == 'i' && ["public", "private", "package", "static"].canFind(t[k - 1].text))
        --k;
    return k > 0 && ((t[k - 1].kind == 'p' && t[k - 1].text == ")") || (t[k - 1].kind == 'i' && ["else", "debug"].canFind(t[k - 1].text)));
}

string[] import_names(Token[] t, size_t k)
{
    string[] names;
    string name;
    for (; k < t.length && !(t[k].kind == 'p' && (t[k].text == ";" || t[k].text == ":")); ++k)
    {
        if (t[k].kind == 'p' && t[k].text == ",")
        {
            names ~= name;
            name = null;
        }
        else if (t[k].kind == 'p' && t[k].text == "=")
            name = null;
        else
            name ~= t[k].text;
    }
    return names ~ name;
}

string[] owners_of_import(string name)
{
    string base = "src/" ~ name.replace(".", "/");
    if (exists(base ~ ".d"))
        return owners_of(base ~ ".d");
    if (exists(base ~ "/package.d"))
        return owners_of(base ~ "/package.d");
    return null;
}
