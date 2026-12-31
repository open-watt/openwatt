module protocol.tesla.vehicle_current;

import urt.time;
import urt.util : min;

nothrow @nogc:


enum minimum_charge_amps = 5;


// Tells a charge current set at the car from the echo of our own commands. The car reports only
// the value, so a reading is ours if it matches the last one or a command that could still show.
struct ChargeCurrent
{
nothrow @nogc:

    bool overridden;

    void command(int amps, MonoTime now) pure
    {
        expire(now);
        _recent |= bit(amps);
    }

    // a command's echo may still be on its way
    bool echo_pending(MonoTime now) const pure
    {
        Duration age = now - _rotated_at;
        return age < echo_window ? (_recent | _older) != 0 : age < echo_window + echo_window && _recent != 0;
    }

    // `state` is a charging_state_kind, 0 when unreported; `energy` is the car's count since plug-in, NaN when unreported
    void track_charge(int state, float energy) pure
    {
        if (state)
            _ended = state == 2 || state == 6;
        if (_ended || energy < _energy)
        {
            overridden = false;
            _settled = false;
        }
        if (energy == energy)
            _energy = energy;
    }

    // `limit` is the supply's, negative when unreported
    void observe(int amps, int limit, MonoTime now) pure
    {
        expire(now);

        bool limit_moved = _has_limit && limit >= 0 && limit != _limit;
        if (limit >= 0)
        {
            _limit = limit;
            _has_limit = true;
        }

        // the car moves its own current when a charge begins or the supply limit moves
        if (!overridden && _settled && !limit_moved && amps != _seen && !commanded(amps))
            overridden = true;

        if (overridden)
            _recent = _older = 0;
        _seen = amps;
        _settled = !_ended;
    }

private:
    // the car refuses a command 5s after it was sent, and we drop a reply 15s after asking
    enum Duration echo_window = 20.seconds;

    // one bit per amp; a command stays for one to two windows
    ulong _recent;
    ulong _older;
    MonoTime _rotated_at;
    int _seen;
    int _limit;
    float _energy = 0;
    bool _has_limit;
    bool _settled;
    bool _ended;

    void expire(MonoTime now) pure
    {
        Duration age = now - _rotated_at;
        if (age < echo_window)
            return;
        bool keep = age < echo_window + echo_window;
        _older = keep ? _recent : 0;
        _recent = 0;
        _rotated_at = keep ? _rotated_at + echo_window : now;
    }

    static ulong bit(int amps) pure
        => 1UL << min(cast(uint)amps, 63);

    // the car may hold a command to the supply limit or to its own minimum
    bool commanded(int amps) const pure
    {
        ulong sent = _recent | _older;
        ulong echoes = bit(amps);
        if (_has_limit && amps == _limit)
            echoes |= ~(bit(amps) - 1);
        if (amps == minimum_charge_amps)
            echoes |= bit(amps) - 1;
        return (sent & echoes) != 0;
    }
}

// any other default stores an image of the whole VIN entry in flash, once for each place that builds one
static assert(__traits(isZeroInit, ChargeCurrent));


unittest
{
    ChargeCurrent c;
    MonoTime now = MonoTime() + 100.seconds;

    void send(int amps)
    {
        now += 1.seconds;
        c.command(amps, now);
    }
    void see(int amps, bool expect, int limit = 32)
    {
        now += 1.seconds;
        c.observe(amps, limit, now);
        assert(c.overridden == expect);
    }
    void next_charge(int amps)
    {
        c.track_charge(2, float.nan);
        c.track_charge(5, float.nan);
        see(amps, false);
    }

    // late and superseded commands, in either order
    see(32, false);
    send(5);
    see(32, false);
    see(5, false);
    send(10);
    send(7);
    see(10, false);
    see(7, false);
    see(10, false);
    see(7, false);
    now += 13.seconds;
    see(10, false);
    see(7, false);

    // an echo is ours for a full window after the command
    send(9);
    now += 18.seconds;
    see(9, false);
    assert(c.echo_pending(now));

    // after two it is the user's, whether or not we ever commanded it
    send(12);
    assert(c.echo_pending(now + 19.seconds) && !c.echo_pending(now + 40.seconds));
    now += 40.seconds;
    see(9, false);
    see(12, true);
    next_charge(9);
    send(12);
    now += 39.seconds;
    see(12, true);

    // a later command does not revive an expired one
    next_charge(9);
    send(12);
    now += 60.seconds;
    send(20);
    see(12, true);
    next_charge(9);

    // commands held to the car's minimum and the supply limit
    send(0);
    see(5, false);
    send(40);
    see(32, false);

    // the supply limit moves the car's current, and a missing limit is no move
    now += 40.seconds;
    see(16, false, 16);
    see(16, false, -1);
    see(32, false, 32);

    // the user picks a value between ours while we keep commanding
    foreach (amps; 10 .. 20)
        send(amps);
    see(19, false);
    send(24);
    see(22, true);
    see(5, true);

    // held until the charge ends, even when that reply has no current
    c.track_charge(5, 3);
    see(6, true);
    c.track_charge(2, 3);
    assert(!c.overridden);
    c.track_charge(5, 3);
    see(32, false);
    see(16, true, -1);

    // a missed unplug shows as the energy count restarting
    c.track_charge(5, float.nan);
    assert(c.overridden);
    c.track_charge(5, 0.5f);
    assert(!c.overridden);
    see(20, false);

    // an override does not mistake the user's next choice for an old command
    send(8);
    see(30, true);
    c.track_charge(2, 1);
    see(30, false);
    c.track_charge(0, 1);
    see(24, false);
    c.track_charge(5, 1);
    see(30, false);
    see(8, true);

    // only a reported limit can hold a command, even one of zero, and the first report is no move
    c = ChargeCurrent.init;
    see(16, false, -1);
    send(10);
    see(0, true, -1);
    c = ChargeCurrent.init;
    see(16, false, 0);
    send(10);
    see(0, false, 0);
    c = ChargeCurrent.init;
    see(16, false, -1);
    see(20, true, 32);
}
