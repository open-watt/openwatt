module driver.touch;

version (touch):

import urt.array : Array;

nothrow @nogc:

struct TouchContact
{
    ubyte id;
    ushort x, y;
}

alias TouchReport = void delegate(scope const(TouchContact)[]) nothrow @nogc;

// Main-thread reports contain all active contacts. The slice is borrowed
// for the callback; an empty report releases all contacts.
struct TouchBackend
{
nothrow @nogc:
    ubyte max_contacts; // zero while no controller is online
    // Board bring-up screens can handle otherwise unclaimed input.
    TouchReport fallback;

    void subscribe(TouchReport handler)
    {
        assert(handler);
        foreach (listener; listeners[])
            assert(listener !is handler);
        bool first = !listeners.length;
        listeners ~= handler;
        if (first && fallback)
            fallback(null);
    }

    void unsubscribe(TouchReport handler)
    {
        foreach (i, listener; listeners[])
            if (listener is handler)
            {
                if (dispatch_depth)
                    listeners[][i] = null;
                else
                    listeners.remove(i);
                return;
            }
    }

    void publish(scope const(TouchContact)[] contacts)
    {
        if (!listeners.length && fallback)
        {
            fallback(contacts);
            return;
        }
        ++dispatch_depth;
        foreach (i; 0 .. listeners.length)
            if (auto listener = listeners[i])
                listener(contacts);
        --dispatch_depth;
        if (!dispatch_depth)
            for (size_t i = listeners.length; i > 0; --i)
                if (!listeners[i - 1])
                    listeners.remove(i - 1);
    }

private:
    Array!TouchReport listeners;
    uint dispatch_depth;
}

__gshared TouchBackend primary_touch;

unittest
{
    static struct Receiver
    {
        TouchBackend* input;
        size_t first_count, later_count;

        void first(scope const(TouchContact)[] report) nothrow @nogc
        {
            first_count = report.length;
            input.unsubscribe(&first);
            input.subscribe(&later);
        }

        void later(scope const(TouchContact)[] report) nothrow @nogc { ++later_count; }
    }
    TouchBackend input;
    Receiver receiver = Receiver(&input);
    input.subscribe(&receiver.first);
    TouchContact[2] contacts = [TouchContact(1, 2, 3), TouchContact(5, 8, 13)];
    input.publish(contacts[]);
    assert(receiver.first_count == 2 && receiver.later_count == 0);
    input.publish(null);
    assert(receiver.later_count == 1);
    input.unsubscribe(&receiver.later);
}
