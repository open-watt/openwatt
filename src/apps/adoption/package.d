// The console's side of manager.adoption.
module apps.adoption;

version (adoption_cli):

import urt.mem.temp : tconcat;
import urt.meta.enuminfo : enum_key_from_value;
import urt.meta.nullable;
import urt.string;

import manager.adoption;
import manager.console;
import manager.plugin;

nothrow @nogc:


struct AdoptionCommands
{
    mixin DeclareStaticModule!"adoption-cli";
nothrow @nogc:

    static void init()
    {
        g_app.console.register_command!add("/apps/adoption", cast(void*)null);
        g_app.console.register_command!stop("/apps/adoption", cast(void*)null);
        g_app.console.register_command!print("/apps/adoption", cast(void*)null);
        g_app.console.register_command!kinds("/apps/adoption", cast(void*)null);
    }

    static void add(Session session, const(char)[] kind, Nullable!(const(char)[]) code, Nullable!(const(char)[]) network, Nullable!(const(char)[]) address,
                    Nullable!(const(char)[]) via, Nullable!(const(char)[]) device)
    {
        AdoptArgs args;
        if (code)
            args.values[AdoptArg.code] = code.value;
        if (network)
            args.values[AdoptArg.network] = network.value;
        if (address)
            args.values[AdoptArg.address] = address.value;
        if (via)
            args.values[AdoptArg.via] = via.value;
        if (device)
            args.device = device.value;
        if (const error = AdoptionModule.module_state.add(kind, args))
            session.write_line("error: ", enum_key_from_value!AdoptError(error));
    }

    static void stop(Session)
        => AdoptionModule.module_state.stop();

    static void print(Session session)
    {
        with (AdoptionModule.module_state)
        {
            if (!backend)
                return;
            session.write_line("kind=", backend.name, " device=", device, " state=", enum_key_from_value!AdoptState(state), " step=",
                               current_step ? backend.steps[current_step - 1] : "", " error=", enum_key_from_value!AdoptError(last_error));
        }
    }

    static void kinds(Session session)
    {
        foreach (b; AdoptionModule.module_state.backends[])
        {
            session.write_output(b.name, false);
            foreach (arg; 0 .. AdoptArg.max + 1)
            {
                if ((b.needs | b.accepts) & 1 << arg)
                    session.write_output(tconcat(b.needs & 1 << arg ? " " : " [", enum_key_from_value!AdoptArg(cast(AdoptArg)arg), b.needs & 1 << arg ? "" : "]"), false);
            }
            session.write_line("");
        }
    }
}
