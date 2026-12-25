module protocol.dns.server_hosts;

version (dns_server):
version (fs):

import urt.array;
import urt.hash : fnv1a64;
import urt.inet;
import urt.mem;
import urt.string;

import manager.base;
import manager.collection;
import manager.fs;

import protocol.dns.message;
import protocol.dns.server_names : host_name, max_local_answers;

nothrow @nogc:


final class DNSHosts : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("file", file),
                                 Prop!("subdomains", subdomains),
                                 Prop!("names", names));
nothrow @nogc:

    ~this() {}

    enum type_name = "dns-hosts";
    enum path = "/protocol/dns/hosts";
    enum collection_id = CollectionType.dns_hosts;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!DNSHosts, id, flags);
    }

    ref const(String) file() const pure
        => _path;
    void file(String value)
    {
        _path = value.move;
        mark_set!(typeof(this), "file")();
        restart();
    }

    bool subdomains() const pure
        => _subdomains;
    void subdomains(bool value)
    {
        _subdomains = value;
        mark_set!(typeof(this), "subdomains")();
    }

    uint names() const pure
        => _names;

protected:

    override bool validate() const pure
        => _path.length != 0;

    override CompletionStatus startup()
    {
        if (!_reading)
        {
            _buffer = alloc(4096);
            if (!_buffer.length)
            {
                _fail_reason = "Not enough memory";
                return CompletionStatus.error;
            }
            _reading = true;
            _request.callback = &advance;
            _opened = _path;
            open(_request, _file, _opened[], FileOpenMode.ReadExisting, FileOpenFlags.Sequential);
        }
        if (_text.length)
            parse_more();
        if (_fail_reason)
            return CompletionStatus.error;
        if (_request.pending() || _text.length)
            return CompletionStatus.continue_;
        mark_set!(typeof(this), "names")();
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        _request.callback = null;
        _text = null;
        if (_request.pending())
            return CompletionStatus.continue_;
        if (_file.is_open)
        {
            close(_request, _file);
            return CompletionStatus.continue_;
        }
        free(_buffer);
        _buffer = null;
        _names = 0;
        if (!drop_pages())
            return CompletionStatus.continue_;
        _opened = null;
        _word_length = 0;
        _line = Line.start;
        _reading = false;
        return CompletionStatus.complete;
    }

private:
    enum Line : ubyte { start, address, blocked, comment }

    // How many names, addresses and table entries are handled before the rest of the device gets a turn.
    enum uint max_work = 2048;
    enum size_t max_pages = 16384; // enough for over two million names

    struct Host
    {
        Host* next;
        ulong key;
        InetAddress address;
    }

    struct Page
    {
        enum uint slots = 256;
        enum uint max_names = slots / 8 * 7;
        enum uint max_hosts = 1024;

        Host*[16] hosts;
        ushort count;
        ushort num_hosts;
        ubyte depth; // how many low bits all its keys share
        ulong[slots] keys;

    nothrow @nogc:
        // Where `key` is, or would go.
        ulong* slot(ulong key) pure
        {
            size_t i = cast(size_t)(key >> 32) % slots;
            while (keys[i] && keys[i] != key)
                i = (i + 1) % slots;
            return &keys[i];
        }

        // The list that has the addresses for `key`.
        ref inout(Host*) chain(ulong key) inout pure
            => hosts[(key >> 40) % hosts.length];
    }

    String _path;
    String _opened; // the request borrows it
    File _file;
    FileRequest _request;
    void[] _buffer;
    const(char)[] _text; // the part of the buffer still to parse
    Page*[] _pages; // by the low bits of the key; several entries can share a page
    size_t _dropped;
    uint _work;
    InetAddress _address;
    uint _names;
    ushort _word_length;
    Line _line;
    bool _subdomains;
    bool _reading;
    char[max_name] _word;

    void advance(ref FileRequest request)
    {
        if (!_file.is_open)
        {
            if (!request.result)
                _fail_reason = "Can't open the file";
            return;
        }
        if (!request.result)
            _fail_reason = "Can't read the file";
        else if (request.bytes)
        {
            _text = cast(const(char)[])_buffer[0 .. request.bytes];
            return parse_more();
        }
        else if (request.command().kind == CommandKind.read)
        {
            parse("\n");
            free(_buffer);
            _buffer = null;
            request.callback = null;
            return close(request, _file);
        }
        if (!_fail_reason)
            read(request, _file, _buffer);
    }

    void parse_more()
    {
        _text = _text[parse(_text) .. $];
        if (!_text.length && !_fail_reason)
            read(_request, _file, _buffer);
    }

    // Pieces may end anywhere, even inside a word. Returns how much it parsed.
    size_t parse(const(char)[] text)
    {
        _work = 0;
        foreach (i, c; text)
        {
            if (_work >= max_work)
                return i;
            if (c > ' ' && c != '#')
            {
                if (_line != Line.comment && _word_length <= _word.length)
                {
                    if (_word_length < _word.length)
                        _word[_word_length] = c;
                    ++_word_length;
                }
                continue;
            }
            if (_word_length && !word())
            {
                _fail_reason = _pages.length < max_pages ? "Not enough memory" : "Too many names";
                return text.length;
            }
            if (c == '\n')
                _line = Line.start;
            else if (c == '#')
                _line = Line.comment;
        }
        return text.length;
    }

    bool word()
    {
        const(char)[] text = _word[0 .. _word_length <= _word.length ? _word_length : 0];
        _word_length = 0;
        if (_line == Line.start)
        {
            IPAddr v4;
            IPv6Addr v6;
            if (v4.fromString(text) == text.length)
            {
                _address = InetAddress(v4, 0);
                _line = v4 == IPAddr.any || v4.is_loopback ? Line.blocked : Line.address;
                return true;
            }
            if (v6.fromString(text) == text.length)
            {
                _address = InetAddress(v6, 0);
                _line = v6 == IPv6Addr.any || v6 == IPv6Addr.loopback ? Line.blocked : Line.address;
                return true;
            }
            _line = Line.blocked;
        }
        foreach (c; text)
        {
            if (!c.is_alpha_numeric && c != '-' && c != '.' && c != '_')
            {
                _line = Line.comment;
                return true;
            }
        }
        ubyte[max_name] wire = void;
        const(ubyte)[] name = host_name(text, null, wire);
        if (!name.length)
            return true;
        ulong key = name_key(name);
        Page* page = add(key);
        return page && (_line == Line.blocked || add_address(*page, key));
    }

    // Null when there is no memory for it.
    Page* add(ulong key)
    {
        ++_work;
        while (true)
        {
            Page* page = page_of(key);
            if (page && page.num_hosts < Page.max_hosts)
            {
                ulong* s = page.slot(key);
                if (*s)
                    return page;
                if (page.count < Page.max_names)
                {
                    *s = key;
                    ++page.count;
                    ++_names;
                    return page;
                }
            }
            if (!(page ? split(key) : start_pages()))
                return null;
        }
    }

    bool add_address(ref Page page, ulong key)
    {
        Host** end = &page.chain(key);
        uint others;
        for (; *end; end = &(*end).next)
        {
            Host* h = *end;
            if (h.key != key || h.address.family != _address.family)
                continue;
            if (h.address == _address || ++others == max_local_answers)
                return true;
        }
        Host* host = cast(Host*)alloc(Host.sizeof).ptr;
        if (!host)
            return false;
        *host = Host(null, key, _address);
        *end = host;
        ++page.num_hosts;
        return true;
    }

    bool start_pages()
    {
        void[] first = alloc_zeroed(Page.sizeof);
        _pages = cast(Page*[])alloc((Page*).sizeof);
        if (!first.length || !_pages.length)
        {
            free(first);
            free(_pages);
            _pages = null;
            return false;
        }
        _pages[0] = cast(Page*)first.ptr;
        return true;
    }

    // Share the names of one full page between two, so that the table never moves as a whole.
    bool split(ulong key)
    {
        Page* full = page_of(key);
        size_t bit = size_t(1) << full.depth;
        if (bit == _pages.length)
        {
            if (bit == max_pages)
                return false;
            Page*[] larger = cast(Page*[])alloc(_pages.length * 2 * (Page*).sizeof);
            if (!larger.length)
                return false;
            _work += larger.length;
            larger[0 .. bit] = _pages[];
            larger[bit .. $] = _pages[];
            free(_pages);
            _pages = larger;
        }
        void[] room = alloc_zeroed(Page.sizeof), more = alloc_zeroed(Page.sizeof);
        if (!room.length || !more.length)
        {
            free(room);
            free(more);
            return false;
        }
        Page*[2] halves = [ cast(Page*)room.ptr, cast(Page*)more.ptr ];
        foreach (k; full.keys)
        {
            if (!k)
                continue;
            Page* half = halves[(k & bit) != 0];
            *half.slot(k) = k;
            ++half.count;
        }
        foreach (c, first; full.hosts)
        {
            Host**[2] ends = [ &halves[0].hosts[c], &halves[1].hosts[c] ];
            for (Host* h = first; h; h = h.next)
            {
                size_t i = (h.key & bit) != 0;
                *ends[i] = h;
                ends[i] = &h.next;
                ++halves[i].num_hosts;
            }
            *ends[0] = null;
            *ends[1] = null;
        }
        foreach (half; halves)
            half.depth = cast(ubyte)(full.depth + 1);
        for (size_t i = cast(size_t)key & (bit - 1); i < _pages.length; i += bit)
            _pages[i] = halves[(i & bit) != 0];
        _work += Page.slots + full.num_hosts;
        free((cast(void*)full)[0 .. Page.sizeof]);
        return true;
    }

    // Frees what `max_work` allows. True when nothing is left.
    bool drop_pages()
    {
        uint work = max_work;
        for (; _dropped < _pages.length; ++_dropped)
        {
            if (!work--)
                return false;
            size_t i = _pages.length - 1 - _dropped;
            Page* page = _pages[i];
            if (i >> page.depth)
                continue; // an earlier entry has it too
            foreach (ref h; page.hosts)
            {
                while (h)
                {
                    if (!work--)
                        return false;
                    Host* next = h.next;
                    free((cast(void*)h)[0 .. Host.sizeof]);
                    h = next;
                }
            }
            free((cast(void*)page)[0 .. Page.sizeof]);
        }
        free(_pages);
        _pages = null;
        _dropped = 0;
        return true;
    }

    Page* page_of(ulong key) pure
        => _pages.length ? _pages[cast(size_t)key & (_pages.length - 1)] : null;

    bool holds(ulong key) pure
        => _names && *page_of(key).slot(key) == key;
}


package(protocol.dns):

struct HostsMatch
{
nothrow @nogc:
    size_t length; // how much of the name an entry covers

    bool blocked() const pure
    {
        for (const(DNSHosts.Host)* h = _hosts; h; h = h.next)
            if (h.key == _key)
                return false;
        return true;
    }

    void addresses(scope void delegate(ref const InetAddress address) nothrow @nogc sink) const
    {
        for (const(DNSHosts.Host)* h = _hosts; h; h = h.next)
            if (h.key == _key)
                sink(h.address);
    }

private:
    const(DNSHosts.Host)* _hosts;
    ulong _key;
}

HostsMatch find_in_hosts(const(ubyte)[] name, const(char)[] domain)
{
    HostsMatch match;
    ubyte[max_name] own = void;
    const(ubyte)[] suffix = domain.length ? host_name(domain, null, own) : null;
    foreach (list; Collection!DNSHosts().values)
    {
        if (!list.running)
            continue;
        void look(const(ubyte)[] text, size_t length)
        {
            ulong key = name_key(text);
            if (length > match.length && list.holds(key))
                match = HostsMatch(length, list.page_of(key).chain(key), key);
        }
        for (size_t i = 0; name[i] != 0 && (i == 0 || list._subdomains); i += 1 + name[i])
        {
            look(name[i .. $], name.length - i);
            size_t next = i + 1 + name[i];
            if (suffix.length && wire_equal(name[next .. $], suffix))
            {
                ubyte[65] bare = void;
                bare[0 .. next - i] = name[i .. next];
                bare[next - i] = 0;
                look(bare[0 .. next - i + 1], name.length - i);
            }
        }
    }
    return match;
}


private:

// The hash stands for the name. Among a million names, the odds that any two share one are 1 in 40 million.
ulong name_key(const(ubyte)[] name)
{
    ubyte[max_name] lower = void;
    foreach (i, c; name)
        lower[i] = cast(ubyte)(c >= 'A' && c <= 'Z' ? c | 0x20 : c); // a label's length is below 'A'
    ulong key = fnv1a64(lower[0 .. name.length]);
    return key ? key : 1;
}

version (unittest)
{
    // These hide uRT's, to let the test run out of memory.
    __gshared uint allocations_left = uint.max;

    void[] alloc(size_t size)
        => allocations_left && allocations_left-- ? urt.mem.alloc.alloc(size) : null;
    void[] alloc_zeroed(size_t size)
        => allocations_left && allocations_left-- ? urt.mem.alloc.alloc_zeroed(size) : null;
}

version (FreeStanding) {} else
unittest
{
    import urt.file : create_directory, remove_directory;
    import urt.mem.temp : tconcat;
    import urt.result : InternalResult;
    import driver.fs : FileBackendOps;
    import driver.fs.host : host_backend;
    import protocol.dns.server_names : answer_locally, DNSStatic, LocalAnswer, max_local_reply;

    enum root = "dnshosts_test.tmp";
    assert(create_directory(root));
    scope (exit) remove_directory(root);
    assert(mount_filesystem("dh", host_backend(root)));

    static void save(const(char)[] text)
    {
        FileTransfer transfer;
        save_file(transfer, "dh/list", text);
        process_file_completions(() => !transfer.pending);
        assert(transfer.result);
    }
    static void load(DNSHosts list)
    {
        process_file_completions(() {
            Collection!DNSHosts().update_all();
            return list.running;
        });
    }
    // what a question for the A record of `name` gets: null to ask elsewhere, "-" for a blocked name, or the addresses
    static const(ubyte)[] ask(string name, ref ubyte[max_local_reply] room, DNSType type = DNSType.A)
    {
        ubyte[max_name] wire = void;
        const(ubyte)[] full = host_name(name, null, wire);
        LocalAnswer result;
        DNSWriter w = DNSWriter(room[], 0, DNSFlags.QR);
        w.question(full, type, DNSClass.IN);
        size_t answers = w.length;
        if (!answer_locally(full, type, "lan", null, w, result))
            return null;
        return result.code == DNSRCode.name_error ? cast(const(ubyte)[])"-" : w.message()[answers .. $];
    }

    save("# a hosts file\r\n127.0.0.1 localhost\r\n0.0.0.0\tads.example  TRACK.example# note\r\n::  six.example\r\n"
         ~ "10.0.0.9 nas nas.example\nfd00::9 nas\nfe80::9%lan scoped.example\n10.0.0.10 nas\n\nplain.example\n||rule.example^\n10.0.0.11 ads.example\nlast.example");
    DNSHosts list = Collection!DNSHosts().create("dns-hosts-test", ObjectFlags.none, NamedArgument("file", "dh/list"));
    ubyte[max_local_reply] room = void;
    assert(!ask("ads.example", room), "not loaded yet");
    load(list);
    assert(list.names == 8);
    foreach (name; [ "Track.Example", "six.example", "plain.example", "last.example" ])
        assert(ask(name, room) == cast(const(ubyte)[])"-");
    foreach (name; [ "example", "x.track.example", "rule.example", "scoped.example", "note" ])
        assert(ask(name, room) is null);
    assert(ask("nas.example", room)[$ - 4 .. $] == [ 10, 0, 0, 9 ]);
    foreach (name; [ "nas", "nas.lan" ])
    {
        const(ubyte)[] both = ask(name, room);
        assert(both.length == 32 && both[12 .. 16] == [ 10, 0, 0, 9 ] && both[28 .. 32] == [ 10, 0, 0, 10 ]);
        assert(ask(name, room, DNSType.AAAA).length == 28 && ask(name, room, DNSType.TXT) !is null);
    }
    assert(ask("localhost", room)[$ - 4 .. $] == IPAddr.loopback.b, "the list can't take this name away");

    list.subdomains = true;
    assert(ask("a.b.track.example", room) == cast(const(ubyte)[])"-" && ask("example", room) is null);
    DNSStatic allow = Collection!DNSStatic().create("dns-hosts-test", ObjectFlags.none, NamedArgument("hostname", "example"), NamedArgument("subdomains", true), NamedArgument("server", InetAddress(IPAddrLit!"192.0.2.1", 0)));
    assert(ask("track.example", room) is null && ask("nas", room) !is null, "the entry decides");
    allow.destroy();

    // more than one piece, with words across the seams
    Array!char many;
    foreach (i; 0 .. 1000)
    {
        many ~= "h";
        many ~= tconcat(i);
        many ~= ".many.example\n";
    }
    foreach (_; 0 .. 300)
        many ~= 'x';
    many ~= "\nend.example\n";
    save(many[]);
    list.restart();
    assert(!ask("track.example", room));
    load(list);
    assert(list.names == 1001 && ask("end.example", room) == cast(const(ubyte)[])"-");
    foreach (i; 0 .. 1000)
        assert(ask(cast(string)tconcat("h", i, ".many.example"), room) == cast(const(ubyte)[])"-");

    // the same with addresses, and with every allocation failing in turn
    many.clear();
    foreach (i; 0 .. 600)
        many ~= tconcat("10.1.", i / 256, ".", i % 256, " h", i, ".addr.example both.example\n");
    save(many[]);
    uint failures;
    for (;; ++failures)
    {
        allocations_left = failures;
        list.restart();
        process_file_completions(() {
            Collection!DNSHosts().update_all();
            return list.running || (!list._reading && list.status_message() == "Not enough memory");
        });
        if (list.running)
            break;
        assert(!list.names && !list._pages.length && ask("h0.addr.example", room) is null);
    }
    allocations_left = uint.max;
    assert(failures > 600 && list.names == 601);
    foreach (i; 0 .. 600)
        assert(ask(cast(string)tconcat("h", i, ".addr.example"), room)[$ - 2 .. $] == [ cast(ubyte)(i / 256), cast(ubyte)i ]);
    const(ubyte)[] first = ask("both.example", room);
    assert(first.length == 16 * 16 && first[15] == 0 && first[$ - 1] == 15, "as many as fit, in order");

    // no step does more than its share, however many addresses the names have
    many.clear();
    foreach (i; 0 .. 12_000)
        many ~= tconcat("10.2.", i % 3000 / 256, ".", i / 3000, " d", i % 3000, ".dense.example\n");
    DNSHosts dense = Collection!DNSHosts().create("dns-hosts-dense");
    uint steps;
    for (const(char)[] text = many[]; text.length; ++steps)
    {
        text = text[dense.parse(text) .. $];
        assert(dense._work < DNSHosts.max_work + DNSHosts.Page.slots + DNSHosts.Page.max_hosts + dense._pages.length);
    }
    assert(steps > 6 && dense._names == 3000);
    foreach (i, page; dense._pages)
        assert(page.num_hosts <= DNSHosts.Page.max_hosts && page.count <= DNSHosts.Page.max_names);
    for (steps = 1; !dense.drop_pages(); ++steps) {}
    assert(steps >= 12_000 / DNSHosts.max_work && !dense._pages.length);
    dense._names = 0;
    dense.destroy();

    // the file changes while it is being opened
    static struct Slow
    {
        FileRequest* request;
        static void execute(void* context, ref FileRequest request) nothrow @nogc
        {
            (cast(Slow*)context).request = &request;
        }
    }
    static immutable FileBackendOps slow_ops = { execute: &Slow.execute };
    Slow slow;
    assert(mount_filesystem("slow", FileBackend(&slow, &slow_ops)));
    list.file = "slow/first".make_string();
    process_file_completions(() {
        Collection!DNSHosts().update_all();
        return slow.request !is null;
    });
    list.file = "slow/other".make_string();
    String[64] reuse;
    foreach (ref r; reuse)
        r = "slow/wrong".make_string();
    Collection!DNSHosts().update_all();
    assert(slow.request.command().path == "first");
    slow.request.complete(InternalResult.failed);
    slow.request = null;
    process_file_completions(() {
        Collection!DNSHosts().update_all();
        return slow.request !is null;
    });
    assert(slow.request.command().path == "other");
    slow.request.complete(InternalResult.failed);

    list.file = StringLit!"dh/none";
    process_file_completions(() {
        Collection!DNSHosts().update_all();
        return list.status_message() == "Can't open the file";
    });
    list.destroy();
    process_file_completions(() {
        Collection!DNSHosts().update_all();
        return !Collection!DNSHosts().get("dns-hosts-test");
    });
    FileRequest erase;
    delete_file(erase, "dh/list");
    process_file_completions(() => !erase.pending);
    assert(unmount_filesystem("dh") && unmount_filesystem("slow"));
}
