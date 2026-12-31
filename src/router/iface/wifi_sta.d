module router.iface.wifi_sta;

version (wifi_sta):

import manager.base;
import manager.collection;

import router.iface.mac;
import router.iface.wifi;

nothrow @nogc:


abstract class WLANInterface : WLANBaseInterface
{
    alias Properties = AliasSeq!(Prop!("bssid-filter",   bssid_filter,   "configuration"),
                                 Prop!("four-address",   four_address,   "configuration"),
                                 Prop!("bssid",          bssid,          "configuration"),
                                 Prop!("rssi",           rssi,           "configuration"),
                                 Prop!("signal-quality", signal_quality, "configuration"));
nothrow @nogc:

    ~this() {}

    protected this(const CollectionTypeInfo* typeInfo, CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(typeInfo, id, flags);
    }

    // Properties

    final MACAddress bssid_filter() const pure
        => _bssid_filter;
    final void bssid_filter(MACAddress value)
    {
        if (_bssid_filter == value)
            return;
        _bssid_filter = value;
        mark_set!(typeof(this), "bssid-filter")();
        restart();
    }

    final bool four_address() const pure
        => _four_address;
    final const(char)[] four_address(bool value)
    {
        if (value && !supports_four_address)
            return "this radio can't send four-address frames";
        if (_four_address == value)
            return null;
        _four_address = value;
        mark_set!(typeof(this), "four-address")();
        restart();
        return null;
    }

    MACAddress bssid() const
        => MACAddress();

    int rssi() const
        => 0; // dBm; 0 == not connected / unknown

    ubyte signal_quality() const
        => 0; // 0..100

protected:
    bool supports_four_address() const pure
        => false;

private:
    MACAddress _bssid_filter;
    bool _four_address;
}
