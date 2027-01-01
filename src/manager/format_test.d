module manager.format_test;

import urt.log;
import urt.mem.temp : tformat;
import urt.time : getTime;

import manager.console.session : Session;

nothrow @nogc:

__gshared int seed = 1;

enum Small : byte { low = -1, high = 1 }

void format_test(Session session)
{
    int one = *cast(shared int*)&seed;
    show(session, cast(byte)(-127 - one), cast(short)(-9 - one), -69_999 - one, -4L - one, cast(ubyte)(199 + one), cast(ushort)(48_878 + one), 4_294_967_294u + one, 18_446_744_073_709_551_614UL + one, one == 1);
    time(session, cast(ubyte)(199 + one), cast(short)(-9 - one), 69_999 + one, "text");
}

void null_sink(void* context, scope ref const LogMessage message)
{
}

// Filtered calls run first. The extra sink then makes the same calls format their message.
void time(Session s, ubyte a, short b, uint c, const(char)[] t)
{
    enum uint count = 2000;
    foreach (pass; 0 .. 2)
    {
        LogSinkHandle sink;
        if (pass)
            sink = register_log_sink(&null_sink, null, LogFilter(Severity.debug_));
        uint[3] us = void;
        static foreach (i, call; [ "probe_log1(a, b, c, t)", "probe_log2(a, b, c, t)", "probe_log4(a, b, c, t)" ])
        {{
            auto start = getTime();
            foreach (n; 0 .. count)
                mixin(call ~ ";");
            us[i] = cast(uint)(getTime() - start).as!"usecs";
        }}
        if (pass)
            unregister_log_sink(sink);
        s.write_line("TIME ", pass ? "formatted" : "filtered", " us per ", count, " calls with 1, 2 and 4 arguments: ", us[0], " ", us[1], " ", us[2]);
    }
}

extern(C) pragma(inline, false)
{
    void probe_log1(ubyte a, short b, uint c, const(char)[] t) { log_debugf("probe", "l1 {0}", b); }
    void probe_log2(ubyte a, short b, uint c, const(char)[] t) { log_debugf("probe", "l2 {0} {1}", a, b); }
    void probe_log4(ubyte a, short b, uint c, const(char)[] t) { log_debugf("probe", "l4 {0} {1} {2} {3}", t, b, a, c); }
    void probe_writef1(Session s, short b) { s.writef("f1 {0}\n", b); }
    void probe_writef2(Session s, ubyte a, short b) { s.writef("f2 {0} {1}\n", a, b); }
}

pragma(inline, false)
void show(Session s, byte i8, short i16, int i32, long i64, ubyte u8, ushort u16, uint u32, ulong u64, bool yes)
{
    const(char)[] text = yes ? "text" : "other";
    Small e = yes ? Small.low : Small.high;
    ubyte[3] bytes = [ 1, u8, 255 ];
    void* p = cast(void*)size_t(0x1234ABCD);

    s.writef("T01 signed {0} {1} {2} {3}\n", i8, i16, i32, i64);
    s.writef("T02 unsigned {0} {1} {2} {3}\n", u8, u16, u32, u64);
    s.writef("T03 hex {0,x} {1,X} {2,08x} {3,x}\n", u8, u16, u32, u64);
    s.writef("T04 negative hex {0,x} {1,X} {2,x}\n", i8, i16, i32);
    s.writef("T05 padding [{0,8}] [{1,-8}] [{2,08}] [{3,+}]\n", i16, u8, i16, u8);
    s.writef("T06 binary {0,b} octal {1,o}\n", u8, u16);
    s.writef("T07 others {0} {1} {2} {3} {4}\n", yes, 'c', e, text, bytes);
    s.writef("T08 pointer {0}\n", p);
    s.writef("T09 widths [{0,*1}] [{2,-*1}]\n", i16, cast(ubyte)(u8 / 25), text);
    s.writef("T10 conditions {'yes',?0}{'no',!0} {'yes',?1}{'no',!1}\n", u8, cast(byte)(i8 + 128));
    s.writef("T11 long negatives {0} {1}\n", i64 * 2_000_000_000L, long.min + yes);
    s.writef("T12 fifteen {0}{1}{2}{3}{4}{5}{6}{7}{8}{9}{10}{11}{12}{13,*14}\n", 0, 1, 2, 3, 4, 5, 6, 7, text, 'b', yes, u8, i8, "c", 3);
    s.write_line("T13 tformat ", tformat("{0} {1,04x} {2}", i8, u16, text));

    probe_writef1(s, i16);
    probe_writef2(s, u8, i16);

    log_infof("format", "T21 signed {0} {1} {2} {3}", i8, i16, i32, i64);
    log_infof("format", "T22 unsigned {0} {1} {2} {3}", u8, u16, u32, u64);
    log_infof("format", "T23 hex {0,x} {1,X} {2,08x} {3,x}", u8, u16, u32, u64);
    log_warningf("format", "T24 padding [{0,8}] [{1,-8}] [{2,08}] [{3,+}]", i16, u8, i16, u8);
    log_errorf("format", "T25 others {0} {1} {2} {3} {4}", yes, 'c', e, text, bytes);
    log_debugf("format", "T26 debug {0} {1}", i16, text);
}
