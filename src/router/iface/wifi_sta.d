module router.iface.wifi_sta;

version (wifi_sta):

import urt.driver.wifi : wifi_has_four_address;

import manager.base;
import manager.collection;

import router.iface.mac;
import router.iface.wifi;

nothrow @nogc:


abstract class WLANInterface : WLANBaseInterface
{
    static if (wifi_has_four_address)
    {
        alias FourAddressProperties = Prop!("four-address", four_address, "configuration");

        final bool four_address() const pure nothrow @nogc
            => _four_address;
        final void four_address(bool value) nothrow @nogc
        {
            if (_four_address == value)
                return;
            _four_address = value;
            mark_set!(typeof(this), "four-address")();
            restart();
        }
    }
    else
        alias FourAddressProperties = AliasSeq!();

    alias Properties = AliasSeq!(Prop!("bssid-filter",   bssid_filter,   "configuration"),
                                 Prop!("bssid",          bssid,          "configuration"),
                                 Prop!("rssi",           rssi,           "configuration"),
                                 Prop!("signal-quality", signal_quality, "configuration"),
                                 FourAddressProperties);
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
    static if (wifi_has_four_address)
        bool _four_address;
}
