module driver.switches;

struct ForwardingDomain
{
nothrow @nogc:

    this(uint members, uint unknown_unicast, uint unknown_multicast, uint broadcast, bool learning) pure
    {
        this.members = members;
        this.unknown_unicast = unknown_unicast;
        this.unknown_multicast = unknown_multicast;
        this.broadcast = broadcast;
        this.learning = learning;
    }

    uint members;
    uint unknown_unicast;
    uint unknown_multicast;
    uint broadcast;
    bool learning;
}

struct SwitchDriver
{
nothrow @nogc:

    alias Configure = bool function(scope const(ForwardingDomain)[] domains) nothrow @nogc;

    uint ports;
    ubyte cpu_port;

    this(uint ports, ubyte cpu_port, Configure configure)
    {
        this.ports = ports;
        this.cpu_port = cpu_port;
        _configure = configure;
    }

    // Apply a complete partition of the hardware ports. Backends reject
    // unsupported configurations before touching hardware.
    bool configure(scope const(ForwardingDomain)[] domains) const
    {
        uint remaining = ports;
        foreach (ref domain; domains)
        {
            if (!domain.members || (domain.members & ~remaining) || ((domain.unknown_unicast | domain.unknown_multicast | domain.broadcast) & ~domain.members))
                return false;
            remaining &= ~domain.members;
        }
        return !remaining && _configure && _configure(domains);
    }

private:
    Configure _configure;
}
