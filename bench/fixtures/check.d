import four;
extern(C) int main() @nogc nothrow
{
    ubyte[6] ra = [2,1,2,3,4,5], ta = [4,1,2,3,4,5];
    ubyte[18] f = [255,255,255,255,255,255,6,1,2,3,4,5,0x88,0xb5,1,2,3,4];
    ubyte[42] b;
    foreach (k; 0 .. 2)
    {
        bool secure = k != 0;
        assert(encode(b[],f[],ra[],ta[],secure) == 42);
        assert(b[30] == 0xaa && b[35] == 0 && b[36 .. $] == f[12 .. $]);
        assert(matches(b[0 .. 30],f[],ra[],ta[],secure));
        assert(!matches(b[],f[],ra[],ta[],!secure));
        foreach (i; 0 .. 30)
            assert(!matches(b[0 .. i],f[],ra[],ta[],secure));
        foreach (i; 0 .. 42)
            assert(!encode(b[0 .. i],f[],ra[],ta[],secure));
        foreach (i; 4 .. 30)
        {
            if (i == 22 || i == 23) continue;
            b[i] ^= 2;
            assert(!matches(b[],f[],ra[],ta[],secure));
            b[i] ^= 2;
        }
        b[0] = 0x88;
        b[30] = 5;
        assert(matches(b[],f[],ra[],ta[],secure));
        b[30] |= 128;
        assert(!matches(b[],f[],ra[],ta[],secure));
    }
    f[13] = 0x8e;
    assert(!encode(b[],f[],ra[],ta[],true));
    f[12] = 8;
    f[13] = 0;
    f[0 .. 6] = ta[];
    assert(encode(b[],f[],ra[],ta[],true) == 42);
    assert(matches(b[],f[],ra[],ta[],true));
    f[6] = 1;
    assert(!encode(b[],f[],ra[],ta[],true));
    return 0;
}
