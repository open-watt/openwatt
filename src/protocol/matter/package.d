module protocol.matter;

import manager.plugin;

public import protocol.matter.tlv;

nothrow @nogc:


struct MatterModule
{
    mixin DeclareStaticModule!"protocol.matter";
}
