
enum ubyte wifi_max_ap_clients=4;
alias MonoTime = long;
enum ClientState { free, keying, open }
enum Station { idle, keying, connected }
enum WifiVif { sta, ap }
enum Encapsulation { native, ethernet }
enum ap_link=1;
enum station_link=0;
alias Wifi=int;
struct Ability {bool wmm;}
struct Client {ubyte[6] mac; Ability ability; ClientState state;}
struct Bss {ubyte[6] bssid; Ability ability;}
struct Keys {
 @nogc nothrow:
 void handle_eapol(ubyte[6], const(ubyte)[]){}
 void receive_eapol(const(ubyte)[]){}
}
struct Radio {
 uint ordinary, extended;
 ubyte[6] last;
 bool full; size_t size; ubyte[84] packet;
 int transmit(uint vdev,scope const(ubyte)[] f,Encapsulation type,bool plain=false,uint tid=16) @nogc nothrow {
    if(full)return -1;
    if(type==Encapsulation.native) { ++extended; size=f.length; if(size==84)packet[]=f;last[]=f[4..10]; }
    else ++ordinary;
    return 0;
 }
}
struct Port {
 @nogc nothrow:
 Radio radio;
 Client[4] clients;
 ubyte[6][2] macs;
 Bss bss;
 Keys authenticator,supplicant;
 ulong password_length;
 bool ap_secured,ap_isolated,running=true,beacons_due=true;
 int index;
 Station station;
 long last_heard,now;
 void function(int,WifiVif,const(ubyte)[]) @nogc nothrow on_receive;
 uint traffic_class(scope const(ubyte)[] f){return 0;}
 bool is_key_frame(scope const(ubyte)[] f){return f[12]==0x88&&f[13]==0x8e;}
 long getTime(){return now;}
 long msecs(int n){return n;}
 uint number_of(ref Client c){return cast(uint)(&c-clients.ptr)+1;}
 Client* find_client(scope const(ubyte)[] a){
    foreach(ref c;clients)if(c.state==ClientState.open&&c.mac[]==a)return &c;
    return null;
 }
    bool station_four;
    ubyte[32] original;

    // Only the current MPDU may supply a four-address path. The receive
    // descriptor survives until radio.unpack returns.
    bool four_frame() const => (original[1] & 3) == 3;

    bool send_four(uint link, scope const(ubyte)[] receiver, scope const(ubyte)[] frame, bool wmm)
    {
        import four : encode;
        ubyte[1952] packet = void;
        const size = encode(packet[], frame, receiver, macs[link][],
                            link == ap_link ? ap_secured : password_length != 0);
        return size && radio.transmit(link, packet[0 .. size], Encapsulation.native, false,
            wmm ? traffic_class(frame) : 16) >= 0;
    }

    import urt.driver.four_address : FourAddress, Route, announcement, is_announcement;
    alias Table = FourAddress!wifi_max_ap_clients;
    Table routes;
    bool confirmed;
    ubyte announcements;
    MonoTime announce_at;

    ubyte slot(ref Client client) => cast(ubyte)(number_of(client) - 1);

    void end_four()
    {
        confirmed = false;
        announcements = 0;
    }

    void begin_four(MonoTime now)
    {
        end_four();
        if (station_four)
        {
            announcements = 4;
            announce_at = now;
            step_four(now);
        }
    }

    void step_four(MonoTime now)
    {
        if (!announcements || now < announce_at)
            return;
        --announcements;
        announce_at = now + msecs(300);
        auto frame = announcement(bss.bssid, macs[station_link]);
        send_four(station_link, bss.bssid[], frame[], bss.ability.wmm);
    }

    bool forward_air(scope const(ubyte)[] frame, Route path, ubyte from)
    {
        bool sent = true;
        foreach (i, ref client; clients)
            if (routes.sends(path, 0, from, cast(ubyte)i))
                sent &= send_four(ap_link, client.mac[], frame, client.ability.wmm);
        if (!path.air)
            return sent;
        if (frame[0] & 1)
        {
            foreach (i, ref client; clients)
                if (i != from && client.state == ClientState.open && !routes.bridges(cast(ubyte)i))
                    return radio.transmit(ap_link, frame, Encapsulation.ethernet) >= 0 && sent;
            return sent;
        }
        // Do not queue an Ethernet unicast without an associated destination.
        auto direct = find_client(frame[0 .. 6]);
        if (!direct || direct.state != ClientState.open)
            return sent;
        return radio.transmit(ap_link, frame, Encapsulation.ethernet, false,
                              direct.ability.wmm ? traffic_class(frame) : 16) >= 0 && sent;
    }

    void receive_client(const(ubyte)[] frame, ref Client client)
    {
        import four : matches;
        if (client.state < ClientState.keying || client.state > ClientState.open)
            return;
        const from = slot(client);
        ubyte[6] dest = frame[0 .. 6];
        if (four_frame())
        {
            if (client.state != ClientState.open ||
                !matches(original[], frame, macs[ap_link][], client.mac[], ap_secured))
                return;
            ubyte[6] source = frame[6 .. 12];
            if (source != client.mac && (find_client(source[]) || source == macs[station_link]))
                return;
            routes.bridging(from);
            if (is_announcement(frame))
            {
                if (dest == macs[ap_link] && source == client.mac)
                {
                    auto reply = announcement(client.mac, macs[ap_link]);
                    send_four(ap_link, client.mac[], reply[], client.ability.wmm);
                }
                return;
            }
            routes.learn(0, from, source);
        }
        else
        {
            // A peer can still be waiting for our reply.
            if (frame[6 .. 12] != client.mac)
                return;
            if (ap_secured && is_key_frame(frame))
            {
                if (dest == macs[ap_link])
                    authenticator.handle_eapol(client.mac, frame[14 .. $]);
                return;
            }
            if (client.state != ClientState.open)
                return;
        }
        if (dest != macs[ap_link])
        {
            const path = routes.route(0, from, dest);
            if (!ap_isolated)
                forward_air(frame, path, from);
            if (!path.host)
                return;
        }
        if (on_receive)
            on_receive(Wifi(index), WifiVif.ap, frame);
    }

    void receive_station(const(ubyte)[] frame)
    {
        import four : matches;
        if (station != Station.keying && station != Station.connected)
            return;
        const group = (frame[0] & 1) != 0, secured = password_length != 0;
        if (four_frame())
        {
            if (!station_four || station != Station.connected ||
                !matches(original[], frame, macs[station_link][], bss.bssid[], secured))
                return;
            confirmed = true;
            announcements = 0;
            last_heard = getTime();
            if (is_announcement(frame))
                return;
        }
        else
        {
            if (frame[6 .. 12] == macs[station_link] || (!group && frame[0 .. 6] != macs[station_link]))
                return;
            last_heard = getTime();
            if (secured && is_key_frame(frame))
            {
                if (!group)
                    supplicant.receive_eapol(frame[14 .. $]);
                return;
            }
            if (group && confirmed)
                return;
        }
        if (station == Station.connected && on_receive)
            on_receive(Wifi(index), WifiVif.sta, frame);
    }

    bool send(WifiVif vif, scope const(ubyte)[] frame)
    {
        if (!running || frame.length < 14)
            return false;
        if (vif == WifiVif.sta)
        {
            if (station != Station.connected)
                return false;
            if (station_four && !is_key_frame(frame) && (confirmed || frame[6 .. 12] != macs[station_link]))
                return send_four(station_link, bss.bssid[], frame, bss.ability.wmm);
            return radio.transmit(station_link, frame, Encapsulation.ethernet, false,
                                  bss.ability.wmm ? traffic_class(frame) : 16) >= 0;
        }
        if (!beacons_due)
            return false;
        if (is_key_frame(frame))
            return forward_air(frame, Route(air: true), Table.host);
        ubyte[6] source = frame[6 .. 12], dest = frame[0 .. 6];
        routes.learn(0, Table.host, source);
        return forward_air(frame, routes.route(0, Table.host, dest), Table.host);
    }

}
__gshared uint delivered;
void received(int, WifiVif, const(ubyte)[]) nothrow @nogc { ++delivered; }
extern(C) int main() @nogc nothrow {
    import urt.driver.four_address : announcement;
    Port ap, sta;
    ap.macs[1]=[2,0,0,0,0,1];
    ap.ap_secured=true;
    ap.on_receive=&received;
    foreach(i, ref c;ap.clients) {
        c.state=ClientState.open;
        c.mac=[2,0,0,0,0,cast(ubyte)(i+2)];
        ap.routes.join(cast(ubyte)i,0,c.mac);
    }
    sta.station=Station.connected;
    sta.macs[0]=ap.clients[0].mac;
    sta.bss.bssid=ap.macs[1];
    sta.password_length=8;
    sta.on_receive=&received;
    sta.begin_four(0);
    assert(!sta.announcements && !sta.radio.extended);
    sta.station_four=true;
    sta.begin_four(0);
    assert(sta.radio.extended==1 && sta.radio.size==84 && sta.radio.packet[1]==0x43);
    auto hello=announcement(ap.macs[1],sta.macs[0]);
    assert(sta.radio.packet[36..84]==hello[12..60]);
    ap.original[]=sta.radio.packet[0..32];
    ap.receive_client(hello[],ap.clients[1]);
    assert(!ap.routes.active);
    ap.original[1]=3;
    ap.receive_client(hello[],ap.clients[0]);
    assert(!ap.routes.active);
    ap.original[1]=0x43;
    ap.receive_client(hello[],ap.clients[0]);
    ap.receive_client(hello[],ap.clients[0]);
    assert(ap.routes.bridges(0) && ap.radio.extended==2 && !delivered);
    auto answer=announcement(sta.macs[0],ap.macs[1]);
    assert(ap.radio.size==84 && ap.radio.packet[36..84]==answer[12..60]);
    sta.step_four(299);
    assert(sta.radio.extended==1);
    foreach (t; [300,600,900,1200]) sta.step_four(t);
    assert(sta.radio.extended==4 && !sta.confirmed && !sta.announcements);
    ubyte[14] frame=[255,255,255,255,255,255,4,1,2,3,4,5,8,0];
    assert(sta.send(WifiVif.sta,frame[]) && sta.radio.extended==5);
    auto own=frame;
    own[6..12]=sta.macs[0][];
    assert(sta.send(WifiVif.sta,own[]) && sta.radio.ordinary==1);
    ap.original[1]=1;
    ap.receive_client(own[],ap.clients[0]);
    assert(delivered==1 && ap.radio.ordinary==1);
    sta.receive_station(frame[]);
    assert(delivered==2);
    sta.begin_four(2000);
    sta.original[]=ap.radio.packet[0..32];
    sta.original[1]=3;
    sta.receive_station(answer[]);
    assert(!sta.confirmed && sta.announcements==3);
    sta.original[1]=0x43;
    sta.receive_station(answer[]);
    assert(sta.confirmed && !sta.announcements && delivered==2);
    sta.step_four(2300);
    assert(sta.send(WifiVif.sta,own[]) && sta.radio.extended==7);
    own[12]=0x88; own[13]=0x8e;
    assert(sta.send(WifiVif.sta,own[]) && sta.radio.ordinary==2);
    sta.original[1]=2;
    sta.receive_station(frame[]);
    assert(delivered==2);
    sta.end_four();
    sta.begin_four(3000);
    assert(!sta.confirmed && sta.announcements==3);
    sta.original[]=ap.radio.packet[0..32];
    sta.original[16..22]=frame[0..6];
    sta.original[24..30]=frame[6..12];
    sta.receive_station(frame[]);
    assert(sta.confirmed && delivered==3);
    ap.radio=Radio.init;
    ap.original[]=sta.radio.packet[0..32];
    ap.original[16..22]=frame[0..6];
    ap.original[24..30]=frame[6..12];
    ap.routes.bridging(2);
    ap.receive_client(frame[],ap.clients[0]);
    assert(ap.radio.extended==1 && ap.radio.last==ap.clients[2].mac && ap.radio.ordinary==1);
    ap.ap_isolated=true;
    ap.receive_client(frame[],ap.clients[0]);
    assert(ap.radio.extended==1 && ap.radio.ordinary==1);
    assert(ap.send(WifiVif.ap,frame[]) && ap.radio.extended==3 && ap.radio.ordinary==2);
    // Learn a downstream source again after the host moved it.
    ap.receive_client(frame[],ap.clients[0]);
    frame[0..6]=frame[6..12];
    frame[6..12]=ap.macs[1][];
    assert(ap.send(WifiVif.ap,frame[]) && ap.radio.extended==4 && ap.radio.last==sta.macs[0]);
    ap.radio.full=true;
    assert(!ap.send(WifiVif.ap,frame[]));
    ap.radio.full=false;
    ap.routes.join(0,0,ap.clients[0].mac);
    assert(!ap.routes.bridges(0));
    assert(ap.send(WifiVif.ap,frame[]) && ap.radio.last==ap.clients[2].mac);
    return 0;
}
