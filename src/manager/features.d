module manager.features;

nothrow @nogc:

template has(string key)
{
    mixin("version (" ~ key ~ ") enum has = true; else enum has = false;");
}

version (Tiny) enum is_tiny = true; else enum is_tiny = false;
