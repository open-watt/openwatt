module manager.const_table;

nothrow @nogc:


// The compiler stores the contents of an `immutable T[]` in RAM. A fixed-size array stays in flash,
// and a slice of one must be made at runtime, or its contents are copied back to RAM.

T[N] fixed_array(T, size_t N)(T[N] items) pure
    => items;

enum const_table(alias array) = ConstTable!(typeof(*array.ptr))(array.ptr, array.length);

struct ConstTable(T)
{
    T* ptr;
    size_t length;

    const(T)[] opSlice() const pure
        => ptr[0 .. length];
}
