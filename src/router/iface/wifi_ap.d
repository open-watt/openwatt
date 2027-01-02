module router.iface.wifi_ap;

version (wifi_ap):

import urt.driver.wifi : WifiClientCount, wifi_default_ap_clients, wifi_min_ap_clients, wifi_max_ap_clients;

import manager;
import manager.base;
import manager.collection;
import manager.plugin;

import router.iface;
import router.iface.wifi;

nothrow @nogc:


enum WifiAuth : byte
{
    open,
    wpa2,
    wpa3,
    wpa2_wpa3,
    wpa2_enterprise,
    wpa3_enterprise,
}

enum WifiInstallation : byte
{
    any,
    indoor,
    outdoor,
}


abstract class APInterface : WLANBaseInterface
{
    alias Properties = AliasSeq!(Prop!("auth",             auth,             "configuration"),
                                 Prop!("client-isolation", client_isolation, "configuration"),
                                 Elem!("max-clients", WifiClientCount, Default!wifi_default_ap_clients, Min!wifi_min_ap_clients, Max!wifi_max_ap_clients, OnChange!max_clients_changed, Category!"configuration"),
                                 Prop!("hidden",           hidden,           "configuration"),
                                 Prop!("installation",     installation,     "configuration"));
nothrow @nogc:

    ~this() {}

    protected this(const CollectionTypeInfo* typeInfo, CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(typeInfo, id, flags, true);
    }

    // Properties

    final WifiAuth auth() const pure
        => _auth;
    final void auth(WifiAuth value)
    {
        if (_auth == value)
            return;
        _auth = value;
        mark_set!(typeof(this), "auth")();
        restart();
    }

    final bool client_isolation() const pure
        => _client_isolation;
    final void client_isolation(bool value)
    {
        if (_client_isolation == value)
            return;
        _client_isolation = value;
        mark_set!(typeof(this), "client-isolation")();
        restart();
    }

    final WifiClientCount max_clients() const
        => prop_read!(APInterface, "max-clients");
    final void max_clients(WifiClientCount value)
        => prop_write!(APInterface, "max-clients")(value);
    final void max_clients_changed()
        => on_max_clients_changed(max_clients);

    final bool hidden() const pure
        => _hidden;
    final void hidden(bool value)
    {
        if (_hidden == value)
            return;
        _hidden = value;
        mark_set!(typeof(this), "hidden")();
        restart();
    }

    final WifiInstallation installation() const pure
        => _installation;
    final void installation(WifiInstallation value)
    {
        _installation = value;
        mark_set!(typeof(this), "installation")();
    }

protected:
    void on_max_clients_changed(WifiClientCount value) {}

    // Starting can take many attempts, and the password may be taken away after the first.
    override CompletionStatus startup()
        => password_missing() ? CompletionStatus.error : super.startup();

private:
    WifiAuth _auth;
    bool _client_isolation;
    bool _hidden;
    WifiInstallation _installation;
}


struct WifiApModule
{
    mixin DeclareStaticModule!"interface.wifi.ap";
nothrow @nogc:

    static void init()
    {
        g_app.register_enum!WifiAuth();
        g_app.register_enum!WifiInstallation();
    }
}


unittest
{
    final class TestAp : APInterface
    {
        enum type_name = "wifi-test-ap";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!TestAp, id, flags);
        }

        override bool validate() const
            => true;

        override int wire_send(const(ubyte)[] frame)
            => -1;

        override CompletionStatus startup()
        {
            ++starts;
            return CompletionStatus.complete;
        }

        uint starts;
    }

    auto ap = Collection!TestAp().create("wifi-test-ap");
    scope(exit)
    {
        ap.destroy();
        Collection!BaseInterface().update_all();
    }

    void settle()
    {
        foreach (i; 0 .. 8)
            Collection!BaseInterface().update_all();
    }

    settle();
    assert(ap.running && ap.starts == 1);

    // A running access point only takes up new settings by starting again.
    ap.auth = WifiAuth.wpa2;
    settle();
    assert(ap.running && ap.starts == 2);
    ap.hidden = true;
    settle();
    assert(ap.running && ap.starts == 3);
    ap.client_isolation = true;
    settle();
    assert(ap.running && ap.starts == 4);

    ap.auth = WifiAuth.wpa2;
    ap.hidden = true;
    ap.client_isolation = true;
    settle();
    assert(ap.running && ap.starts == 4);
}
