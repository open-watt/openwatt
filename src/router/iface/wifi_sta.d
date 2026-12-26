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
                                 Prop!("bssid",          bssid,          "configuration"),
                                 Prop!("rssi",           rssi,           "configuration"),
                                 Prop!("signal-quality", signal_quality, "configuration", null, NoDefault));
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

    MACAddress bssid() const
        => MACAddress();

    int rssi() const
        => 0; // dBm; 0 == not connected / unknown

    ubyte signal_quality() const
        => 0; // 0..100

private:
    MACAddress _bssid_filter;
}
