module protocol.thread;

version (thread):

import urt.crypto.random;
import urt.encoding : hex_encode;
import urt.meta.nullable;

import manager;
import manager.collection;
import manager.console.session;
import manager.expression : NamedArgument;
import manager.features : has;
import manager.plugin;
import manager.secret;

import protocol.thread.mle;

public import protocol.thread.iface;

nothrow @nogc:


struct ThreadModule
{
    mixin DeclareStaticModule!"protocol.thread";
nothrow @nogc:

    static void init()
    {
        g_app.console.register_collection!ThreadInterface();
        static if (has!"thread_leader")
            g_app.console.register_command!(new_network, "new-network")("/interface/thread", cast(void*)null);
    }
}

// Adds a secret that holds the dataset of a network that nobody has started yet.
void new_network(Session session, const(char)[] secret, Nullable!(const(char)[]) network_name, Nullable!ubyte channel)
{
    const(char)[] title = network_name ? network_name.value : "OpenWatt";
    ubyte on = channel ? channel.value : 15;
    if (title.length == 0 || title.length > 16 || on < 11 || on > 26)
        return session.write_line("network-name takes 1 to 16 bytes, and channel 11 to 26");
    ubyte[128] dataset = void;
    char[2 * dataset.length] text = void;
    size_t length = make_dataset(dataset, title, on);
    if (!length)
        return session.write_line("no random numbers to make the network from");
    ptrdiff_t digits = hex_encode(dataset[0 .. length], text[]);
    if (!Collection!Secret().create(secret, ObjectFlags.none, NamedArgument("password", text[0 .. digits]), NamedArgument("services", "thread")))
        session.write_line("could not add secret '", secret, "'");
}


private:

size_t make_dataset(ref ubyte[128] dataset, const(char)[] network_name, ubyte channel)
{
    ubyte[47] random = void;
    if (crypto_random_bytes(random[]).failed)
        return 0;
    size_t length;
    void put(DatasetTlv type, scope const(ubyte)[] value...)
    {
        dataset[length] = type;
        dataset[length + 1] = cast(ubyte)value.length;
        dataset[length + 2 .. length + 2 + value.length] = value[];
        length += 2 + value.length;
    }
    put(DatasetTlv.active_timestamp, 0, 0, 0, 0, 0, 1, 0, 0);
    put(DatasetTlv.channel, 0, 0, channel);
    put(DatasetTlv.channel_mask, 0, 4, 0x00, 0x1F, 0xFF, 0xE0);
    put(DatasetTlv.pan_id, random[45] & 0x7F, random[46]);      // never the broadcast PAN
    put(DatasetTlv.extended_pan_id, random[0 .. 8]);
    put(DatasetTlv.network_name, cast(const(ubyte)[])network_name);
    put(DatasetTlv.mesh_local_prefix, 0xFD, random[8], random[9], random[10], random[11], random[12], 0, 0);
    put(DatasetTlv.network_key, random[13 .. 29]);
    put(DatasetTlv.pskc, random[29 .. 45]);
    put(DatasetTlv.security_policy, 0x02, 0xA0, 0xF7, 0xF8);    // a new key every 672 hours
    return length;
}


unittest
{
    ubyte[128] dataset = void;
    size_t length = make_dataset(dataset, "sixteen letters!", 26);
    assert(length == 107);
    const(ubyte)[] tlvs = dataset[0 .. length];
    assert(mle_find(tlvs, DatasetTlv.channel)[2] == 26 && mle_find(tlvs, DatasetTlv.network_name) == cast(const(ubyte)[])"sixteen letters!");
    assert(mle_find(tlvs, DatasetTlv.network_key).length == 16 && mle_find(tlvs, DatasetTlv.mesh_local_prefix).length == 8);
    assert(mle_find(tlvs, DatasetTlv.active_timestamp).length == 8 && mle_find(tlvs, DatasetTlv.security_policy).length == 4);
}
