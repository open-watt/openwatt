"""Break one behaviour at a time and check that a unit test notices."""
import os, subprocess, sys, time

P = "src/tools/protobuf/package.d"
T = "src/protocol/tesla/"
A = "src/apps/energy/"
MUTATIONS = {
    "baseline": None,
    "allocator-guard": (A + "allocator.d", "if (!ctl.can_drive)\n        {\n            record_decision", "if (false)\n        {\n            record_decision"),
    "write-bit": (A + "control.d", "(setpoint_e.access & Access.write) != 0", "setpoint_e.access != Access.read"),
    "history": (T + "vehicle_current.d", "ulong sent = _recent | _older;", "ulong sent = _recent;"),
    "single-command": (T + "vehicle_current.d", "_recent |= bit(amps);", "_recent = bit(amps);"),
    "energy-restart": (T + "vehicle_current.d", "if (_ended || energy < _energy)", "if (_ended)"),
    "limit-move": (T + "vehicle_current.d", "&& !limit_moved && amps", "&& amps"),
    "clamp": (T + "vehicle_current.d", "if (_has_limit && amps == _limit)", "if (false)"),
    "unknown-limit": (T + "vehicle_current.d", "if (_has_limit && amps == _limit)", "if (amps == _limit)"),
    "first-limit": (T + "vehicle_current.d", "bool limit_moved = _has_limit && limit", "bool limit_moved = limit"),
    "late-expiry": (T + "vehicle_current.d", "        expire(now);\n\n        bool limit_moved", "        scope(exit) expire(now);\n\n        bool limit_moved"),
    "revival": (T + "vehicle_current.d", "bool keep = age < echo_window + echo_window;", "bool keep = true;"),
    "one-query": (T + "vehicle_session.d", "return charge_reply_deadline() <= now && retry", "return retry"),
    "query-wakeup": (T + "vehicle_session.d", "max(charge_reply_deadline(), retry_time(VehicleCommandKind.get_charge_state))", "retry_time(VehicleCommandKind.get_charge_state)"),
    "endless-poll": (T + "vehicle_current.d", "return age < echo_window ? (_recent | _older) != 0 : age < echo_window + echo_window && _recent != 0;", "return (_recent | _older) != 0;"),
    # the tracker's own assertion is removed too, so that only the scheduler test can notice
    "endless-poll-scheduler": (T + "vehicle_current.d",
                               "return age < echo_window ? (_recent | _older) != 0 : age < echo_window + echo_window && _recent != 0;", "return (_recent | _older) != 0;",
                               "    assert(c.echo_pending(now + 19.seconds) && !c.echo_pending(now + 40.seconds));\n", ""),
    "echo-poll": (T + "vehicle_session.d", "if (current && current.echo_pending(now))", "if (false)"),
    "send-gate": (T + "vehicle_session.d", "        if (!owns_charge_current)\n            return false;\n        if (!send", "        if (!send"),
    "partial-reply": (T + "vehicle_session.d", "            current.track_charge(state,", "            if (cs.charging_amps.present) current.track_charge(state,"),
    "refresh-guard": (T + "vehicle_session.d", "=> charge_reply_deadline() <= getTime() && send_command(", "=> send_command("),
    "whole-reply": (T + "vehicle_session.d", " || !read_vehicle_data(payload, false))", ")"),
    "defrost-offset": (T + "vehicle_telemetry.d", '"unknown", "off", "normal", "max",', '"unknown", "unknown", "off", "normal",'),
    "source-unit": (T + "vehicle_telemetry.d", "? vehicle_element_unit(row.element) :", "? element.data_format.unit :"),
    "charge-unit": (T + "vehicle_session.d", "Quantity!int(field.value, vehicle_element_unit(index))", "Quantity!int(field.value, element.data_format.unit)"),
    "every-charge-state": (T + "vehicle_session.d", "if (proto_merge(reader.bytes, charge) < 0)\n                return false;\n",
                           "if (proto_merge(reader.bytes, charge) < 0)\n                return false;\n            if (publish)\n                publish_charge_state(charge);\n"),
    "earlier-part-cut": (T + "vehicle_codec.d", "            if (_data.failed)\n                return false;\n", ""),
    "unknown-opaque": (T + "vehicle_codec.d", "if (_data.id == _group && _data.wire == WireType.length_delimited)\n                    return true;",
                       "if (_data.wire == WireType.length_delimited && (_data.id == _group || (_group == 4 && _data.id > 19)))\n                    return true;"),
    "part-reset": (T + "vehicle_session.d", "if (proto_merge(reader.bytes, charge) < 0)", "if (proto_deserialise(reader.bytes, charge) < 0)"),
    "nested-reset": (P, "proto_merge(block, msg.tupleof[i].value) < 0", "proto_deserialise(block, msg.tupleof[i].value) < 0"),
    "oneof-keeps-both": (P, "static if (info.oneof)\n", "static if (false)\n"),
    "outgoing-amps-unit": (T + "vehicle_session.d", ".adjust_scale(ScaledUnits.ampere)", ""),
    "outgoing-amps-rounding": (T + "vehicle_session.d", ".value + 0.5)", ".value)"),
    "outgoing-celsius": (T + "vehicle_session.d", ".adjust_scale(ScaledUnits.celsius)", ""),
}


def run(name):
    edit = MUTATIONS[name]
    if edit:
        path, *pairs = edit
        original = open(path, newline="").read()
        text = original.replace("\r\n", "\n")
        for old, new in zip(pairs[::2], pairs[1::2]):
            assert text.count(old) == 1, (name, text.count(old))
            text = text.replace(old, new)
        open(path, "w", newline="").write(text)
    try:
        start = time.time()
        build = subprocess.run(["make", "CONFIG=unittest", "COMPILER=dmd", "MODULES=tesla_vehicle tesla_twc energy"],
                               capture_output=True, text=True, errors="replace")
        if build.returncode:
            print(f"{name}: BUILD FAILED\n{(build.stdout + build.stderr)[-1500:]}")
            return False
        test = subprocess.run(["./bin/x86_64_linux_unittest/openwatt_test"], capture_output=True, text=True, errors="replace")
        out = test.stdout + test.stderr
        why = [l.strip() for l in out.splitlines() if "ASSERT" in l or "__unittest" in l][:2]
        print(f"{name}: {'pass' if test.returncode == 0 else 'TEST FAILED'} in {time.time() - start:.0f}s {why}", flush=True)
        return (test.returncode == 0) == (edit is None)
    finally:
        if edit:
            open(path, "w", newline="").write(original)


if __name__ == "__main__":
    part, parts = map(int, sys.argv[1:3])
    bad = [name for i, name in enumerate(MUTATIONS) if (not i or i % parts == part) and not run(name)]
    sys.exit(f"unexpected result: {bad}" if bad else 0)
