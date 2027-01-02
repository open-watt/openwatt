module router.iface.address_table;

import urt.map;
import urt.mem;

nothrow @nogc:

bool is_multicast_address(ulong address) pure
{
    import router.iface.packet : is_network_multicast_address;
    return is_network_multicast_address(address);
}

struct AddressTable
{
nothrow @nogc:

    this(ubyte cache_capacity)
    {
        size_t total = cache_capacity * (ulong.sizeof + ushort.sizeof + ubyte.sizeof);
        void[] block = alloc(total, ulong.alignof);
        ubyte* p = cast(ubyte*)block.ptr;
        _keys = cast(ulong*)p;
        p += cache_capacity * ulong.sizeof;
        _values = cast(ushort*)p;
        p += cache_capacity * ushort.sizeof;
        _gen = p;
        _capacity = cache_capacity;
    }

    ~this()
    {
        if (_keys)
        {
            size_t total = _capacity * (ulong.sizeof + ushort.sizeof + ubyte.sizeof);
            free((cast(ubyte*)_keys)[0 .. total]);
        }
        _backing.destroy();
    }

    int get(ulong key)
    {
        auto idx = cache_scan(key);
        if (idx < _len)
        {
            _gen[idx] = ++_clock;
            return cast(ubyte)_values[idx];
        }
        if (ushort* p = _backing.get(key))
        {
            ushort value = *p;
            cache_promote(key, value);
            return cast(ubyte)value;
        }
        return -1;
    }

    // a learned entry never displaces a static one
    void insert(ulong key, ubyte port)
    {
        put(key, port);
    }

    void insert_static(ulong key, ubyte port)
    {
        put(key, port | static_entry);
    }

    void remove(ulong key)
    {
        auto idx = cache_scan(key);
        if (idx < _len)
            cache_remove(idx);
        else
            _backing.remove(key);
    }

    int opApply(scope int delegate(ulong address, ubyte port) nothrow @nogc dg)
    {
        foreach (i; 0 .. _len)
        {
            if (int r = dg(_keys[i], cast(ubyte)_values[i]))
                return r;
        }
        foreach (ref kvp; _backing)
        {
            if (int r = dg(kvp.key, cast(ubyte)kvp.value))
                return r;
        }
        return 0;
    }

    void remove_port(ubyte port_index, ubyte port_limit = ubyte.max)
    {
        remove_matching(port_index, 0xFF);

        foreach (ref kvp; _backing)
            if (cast(ubyte)kvp.value > port_index && cast(ubyte)kvp.value < port_limit)
                --kvp.value;

        foreach (i; 0 .. _len)
            if (cast(ubyte)_values[i] > port_index && cast(ubyte)_values[i] < port_limit)
                --_values[i];
    }

    void remove_static(ubyte port)
    {
        remove_matching(port | static_entry, 0xFFFF);
    }

private:
    enum ushort static_entry = 0x100;

    ulong* _keys;
    ushort* _values;
    ubyte* _gen;
    Map!(ulong, ushort) _backing;
    ubyte _capacity;
    ubyte _len;
    ubyte _clock;

    void put(ulong key, ushort value)
    {
        auto idx = cache_scan(key);
        if (idx < _len)
        {
            if ((value | ~_values[idx]) & static_entry)
                _values[idx] = value;
            _gen[idx] = ++_clock;
            return;
        }
        if (ushort* p = _backing.get(key))
        {
            if ((value | ~*p) & static_entry)
                *p = value;
            cache_promote(key, *p);
            return;
        }
        cache_insert(key, value);
    }

    void remove_matching(ushort value, ushort mask)
    {
        ulong[64] remove_buf = void;
        size_t remove_count;
        do
        {
            remove_count = 0;
            foreach (ref kvp; _backing)
                if ((kvp.value & mask) == value && remove_count < remove_buf.length)
                    remove_buf[remove_count++] = kvp.key;
            foreach (k; remove_buf[0 .. remove_count])
                _backing.remove(k);
        }
        while (remove_count == remove_buf.length);

        for (ubyte i = 0; i < _len;)
        {
            if ((_values[i] & mask) == value)
                cache_remove(i);
            else
                ++i;
        }
    }

    ubyte cache_scan(ulong key) const
    {
        foreach (i; 0 .. _len)
            if (_keys[i] == key)
                return cast(ubyte)i;
        return _len;
    }

    ubyte find_coldest() const
    {
        ubyte oldest = 0;
        ubyte max_age = 0;
        foreach (i; 0 .. _len)
        {
            ubyte age = cast(ubyte)(_clock - _gen[i]);
            if (age > max_age)
            {
                max_age = age;
                oldest = cast(ubyte)i;
            }
        }
        return oldest;
    }

    void cache_promote(ulong key, ushort port)
    {
        if (_len < _capacity)
        {
            cache_append(key, port);
        }
        else
        {
            ubyte slot = find_coldest();
            _backing.replace(_keys[slot], _values[slot]);
            _keys[slot] = key;
            _values[slot] = port;
            _gen[slot] = ++_clock;
        }
        _backing.remove(key);
    }

    void cache_insert(ulong key, ushort port)
    {
        if (_len < _capacity)
        {
            cache_append(key, port);
            return;
        }

        ubyte slot = find_coldest();
        _backing.replace(_keys[slot], _values[slot]);
        _keys[slot] = key;
        _values[slot] = port;
        _gen[slot] = ++_clock;
    }

    void cache_append(ulong key, ushort port)
    {
        ubyte slot = _len++;
        _keys[slot] = key;
        _values[slot] = port;
        _gen[slot] = ++_clock;
    }

    void cache_remove(ubyte idx)
    {
        ubyte last = cast(ubyte)(_len - 1);
        if (idx != last)
        {
            _keys[idx] = _keys[last];
            _values[idx] = _values[last];
            _gen[idx] = _gen[last];
        }
        --_len;
    }
}

unittest
{
    AddressTable table = AddressTable(2);
    foreach (ulong key; 1 .. 201)
        table.insert(key, key <= 100 ? 7 : 8);
    table.insert(300, 0xFC);
    table.insert(301, 0xFE);
    table.remove_port(7, 0xFC);
    foreach (ulong key; 1 .. 201)
        assert(table.get(key) == (key <= 100 ? -1 : 7));
    assert(table.get(300) == 0xFC && table.get(301) == 0xFE);

    // learning never moves a static entry, in the cache or behind it
    table.insert_static(400, 3);
    table.insert(400, 5);
    assert(table.get(400) == 3);
    foreach (ulong key; 500 .. 510)
        table.insert(key, 9);
    table.insert(400, 5);
    assert(table.get(400) == 3);
    table.insert_static(400, 4);
    assert(table.get(400) == 4);

    table.insert(401, 4);
    table.remove_static(4);
    assert(table.get(400) == -1 && table.get(401) == 4);

    table.insert_static(402, 6);
    table.remove_port(5, 0xFC);
    assert(table.get(402) == 5);
    table.insert(402, 1);
    assert(table.get(402) == 5);
    table.remove_port(5, 0xFC);
    assert(table.get(402) == -1);
}
