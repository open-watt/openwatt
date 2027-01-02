module manager.profile.binding;

version (profile):

import urt.log;
import urt.map;
import urt.mem;
import urt.mem.temp : tconcat;
import urt.result;
import urt.string;
import urt.variant;

import manager;
import manager.base;
import manager.binding;
import manager.device;
import manager.element;
import manager.profile;
import manager.profile.registry;

nothrow @nogc:


abstract class ProfileBinding : ProtocolBinding
{
nothrow @nogc:

    ~this() {}

    this(const CollectionTypeInfo* type_info, CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(type_info, id, flags);
    }

    final const(char)[] get_param(const(char)[] name) const pure
    {
        if (auto p = name in _params)
            return (*p)[];
        return null;
    }

protected:
    Profile* _profile_data;
    Map!(String, String) _params;

    abstract const(char)[] profile_name() const pure;
    abstract const(char)[] model_name() const pure;
    abstract FormatId add_handler(Device device, Element* e, ref const ElementDesc desc, ubyte index);

    final FormatId attach_element(Device device, Element* element, ref const ElementDesc desc, ubyte index)
    {
        FormatId format = add_handler(device, element, desc, index);
        if (format.valid)
        {
            if (_bound_device && _bound_device !is device)
                detach_device();
            _bound_device = device;
            device.attach_binding(this, element, cast(manager.element.Access)desc.access);
        }
        return format;
    }

    final override StringResult set_unknown_property(scope const(char)[] property, ref const Variant value)
    {
        if (!value.isString)
            return StringResult(tconcat("Profile parameter '", property, "' must be a string"));
        String key = property.make_string();
        String val = value.asString().make_string();
        _params[key.move] = val.move;
        restart();
        return StringResult.success;
    }

    override CompletionStatus materialise()
    {
        // set only on full success; startup() may poll materialise() while
        // waiting on dependencies, and must not repeat the work
        if (_profile_data)
            return CompletionStatus.complete;

        const(char)[] pname = profile_name();
        if (!pname)
        {
            writeWarning(name, ": no profile specified");
            return CompletionStatus.error;
        }

        Profile* profile;
        CompletionStatus status = get_module!ProfileModule.acquire_profile(pname, profile);
        if (status == CompletionStatus.continue_)
            return status;
        if (status == CompletionStatus.error)
        {
            writeWarning(name, ": failed to load profile '", pname, "'");
            return status;
        }

        bool bad = false;
        foreach (k; _params.keys)
        {
            bool declared = false;
            foreach (d; profile.get_parameters())
            {
                if (d[] == k[])
                {
                    declared = true;
                    break;
                }
            }
            if (!declared)
            {
                writeWarning(name, ": unknown parameter '", k[], "' for profile '", pname, "'");
                bad = true;
            }
        }
        if (bad)
        {
            get_module!ProfileModule.release_profile(profile);
            return CompletionStatus.error;
        }

        // add_handler reads _profile_data during device creation
        _profile_data = profile;
        Device device = create_device_from_profile(*_profile_data, model_name(), _device[], null, &attach_element);
        if (!device)
        {
            writeWarning(name, ": failed to materialise device '", _device, "'");
            detach_device();
            get_module!ProfileModule.release_profile(_profile_data);
            _profile_data = null;
            return CompletionStatus.error;
        }

        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        detach_device();
        // release, don't free: the registry retains the parse (element descs and
        // expressions on surviving devices borrow its strings), and the next startup
        // re-acquires the live copy and re-materialises subclass element state
        if (_profile_data)
        {
            get_module!ProfileModule.release_profile(_profile_data);
            _profile_data = null;
        }
        return super.shutdown();
    }
}
