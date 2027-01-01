module manager.profile.device;

version (profile):

import urt.array;
import urt.lifetime;
import urt.log;
import urt.mem;
import urt.si.unit : ScaledUnit;
import urt.string;
import urt.time;
import urt.variant;

import manager;
import manager.component;
import manager.device;
import manager.element;
import manager.expression;
import manager.profile;

nothrow @nogc:


alias CreateElementHandler = FormatId delegate(Device device, Element* e, ref const ElementDesc desc, ubyte index) nothrow @nogc;

Device create_device_from_profile(ref Profile profile, const(char)[] model, const(char)[] id, const(char)[] name, scope CreateElementHandler create_element_handler, ulong peer_id = 0, bool private_ = false)
{
    DeviceTemplate* device_template = profile.get_model_template(model);
    if (!device_template)
    {
        writeWarning("No device template for model '", model, "'");
        return null;
    }

    ModelMask model_bit;
    if (model)
    {
        foreach (i; 0 .. device_template.num_models)
        {
            if (device_template.get_model(i, profile).wildcard_match_i(model))
            {
                model_bit = cast(ModelMask)(1 << i);
                break;
            }
        }
    }
    else
        model_bit = ModelMask.max;

    DeviceBuilder builder = g_app.devices.open(id, peer_id, private_);
    Device device = builder.device;
    assert(device.private_ == private_, "device visibility conflict");
    if (!device.name && name)
        device.name = name.make_string();

    bool has_computation(Element* target, ComputationKind kind)
    {
        foreach (ref computation; device.computations)
            if (computation.target is target && computation.kind == kind)
                return true;
        return false;
    }

    Component find_or_create_component(Component parent, ref ComponentTemplate ct)
    {
        const(char)[] comp_id = ct.get_id(profile);

        Component c = builder.component(parent, comp_id, ct.get_template(profile));
        if (ct.is_hidden())
            c.hidden = true;

        foreach (ref child; ct.components(profile))
        {
            if ((child._model_mask & model_bit) == 0)
                continue;
            find_or_create_component(c, child);
        }

        foreach (ref el; ct.elements(profile))
        {
            if ((el._model_mask & model_bit) == 0)
                continue;

            const(char)[] el_id = el.get_id(profile);

            Element* e;
            foreach (Element* existing; c.elements)
            {
                if (existing.id[] == el_id)
                {
                    e = existing;
                    break;
                }
            }
            bool is_new_element = (e is null);
            if (is_new_element)
            {
                e = alloc_element();
                e.parent = c;
                e.id = el_id.make_string();
                e.name = el.get_name(profile).make_string();
                e.desc = el.get_desc(profile).make_string();
                e.display_unit = el.get_display_units(profile).make_string();
                if (el.type != ElementTemplate.Type.map)
                    e.access = cast(manager.element.Access)el.access;
            }
            else
            {
                if (el.type != ElementTemplate.Type.map)
                    e.access = cast(manager.element.Access)(e.access | cast(manager.element.Access)el.access);
                if (!e.name)
                    e.name = el.get_name(profile).make_string();
                if (!e.desc)
                    e.desc = el.get_desc(profile).make_string();
                if (!e.display_unit)
                    e.display_unit = el.get_display_units(profile).make_string();
            }
            e.sampling_mode = el.update_frequency.freq_to_element_mode;
            if (!e.name || !e.desc || !e.display_unit)
            {
                if (const KnownElementTemplate* et = find_known_element(c.template_[], e.id[]))
                {
                    if (!e.display_unit)
                        e.display_unit = et.units.make_string();
                    if (!e.name)
                        e.name = et.name.make_string();
                    if (!e.desc)
                        e.desc = et.desc.make_string();
                }
            }

            final switch (el.type) with (ElementTemplate.Type)
            {
                case expression:
                    if (has_computation(e, ComputationKind.expression))
                        break;
                    const(char)[] expr_str = el.get_expression(profile);
                    Expression* expr = parse_expression(expr_str);
                    if (!expr)
                    {
                        writeWarning("Failed to parse expression: ", expr_str);
                        if (is_new_element)
                            free(e);
                        continue;
                    }

                    bool have_var_refs;
                    Array!(const(char)[]) refs = expr.get_element_refs(have_var_refs);
                    if (have_var_refs)
                    {
                        writeWarning("Element expressions can't have variable references: ", expr_str);
                        expr.free_expression();
                        if (is_new_element)
                            free(e);
                        continue;
                    }

                    if (refs.empty)
                    {
                        EvalContext ctx;
                        Variant value = expr.evaluate(ctx);
                        FormatId expression_format = expr.infer_format(ctx);
                        if (!expression_format.valid || value.isNull)
                        {
                            writeWarning("Element expression has no stable format: ", expr_str);
                            expr.free_expression();
                            if (is_new_element)
                                free(e);
                            continue;
                        }
                        if (is_new_element)
                            e.format = expression_format;
                        else
                            assert(e.format == expression_format || value_compatible(*format_info(expression_format), *e.data_format), "element path reused with an incompatible format");
                        if (e.record_update() == SysTime())
                            e.value = value.move;
                        e.sampling_mode = SamplingMode.constant;
                        expr.free_expression();
                    }
                    else
                    {
                        Computation comp;
                        comp.kind = ComputationKind.expression;
                        comp.device = device;
                        comp.target = e;
                        comp.expression = expr;
                        device.computations ~= comp;
                        e.sampling_mode = SamplingMode.dependent;
                    }
                    break;

                case map:
                    FormatId mapped_format;
                    foreach (ai; profile.element_aliases(el.element_index))
                    {
                        ref const(ElementDesc) alias_desc = profile.element_desc(ai);
                        const(char)[] alias_units = alias_desc.get_display_units(profile);
                        if (is_new_element && !(el.explicit & ElementTemplate.Explicit.units) && alias_units.length)
                            e.display_unit = alias_units.make_string();
                        if (!(el.explicit & ElementTemplate.Explicit.frequency))
                            e.sampling_mode = alias_desc.update_frequency.freq_to_element_mode;
                        mapped_format = create_element_handler(device, e, alias_desc, el.index);
                        if (mapped_format.valid)
                            break;
                    }
                    if (mapped_format.valid)
                    {
                        if (is_new_element)
                            e.format = mapped_format;
                        else
                            assert(e.format == mapped_format || value_compatible(*format_info(mapped_format), *e.data_format), "element path reused with an incompatible format");
                    }
                    else if (is_new_element)
                    {
                        free(e);
                        continue;
                    }
                    break;

                case sum:
                    if (has_computation(e, ComputationKind.accumulator))
                        break;
                    Computation comp;
                    comp.kind = ComputationKind.accumulator;
                    comp.device = device;
                    comp.target = e;
                    comp.source = cast(Element*)el.get_source(profile);  // path string until try_bind_pending resolves
                    comp.sum_type = cast(SumType)el.index;
                    device.computations ~= comp;
                    e.sampling_mode = SamplingMode.dependent;
                    break;

                case alias_:
                    if (has_computation(e, ComputationKind.alias_))
                        break;
                    Computation comp;
                    comp.kind = ComputationKind.alias_;
                    comp.device = device;
                    comp.target = e;
                    comp.alias_source = el.get_source(profile);
                    device.computations ~= comp;
                    e.sampling_mode = SamplingMode.dependent;
                    break;
            }

            if (is_new_element && e.format.valid)
                builder.adopt(c, e);
        }

        return c;
    }

    foreach (ref ct; device_template.components(profile))
    {
        if ((ct._model_mask & model_bit) == 0)
            continue;
        find_or_create_component(device, ct);
    }

    apply_default_retention(device);

    g_app.request_rebind();

    builder.commit();
    device.notify(ComponentEvent.tree_changed);
    device.notify(ComponentEvent.materialised);

    return device;
}
