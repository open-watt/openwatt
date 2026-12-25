// Adds a device by its setup code. A node that lives only until then does the pairing.
module protocol.matter.adoption;

version (matter):
version (adoption):

import urt.inet;
import urt.mem : free;
import urt.mem.temp : tconcat, tformat;
import urt.string;

import manager.adoption;
import manager.base;
import manager.collection;
import manager.secret : Secret;

import protocol.matter.controller;
import protocol.matter.failure;

nothrow @nogc:


immutable AdoptionBackend matter_adoption = {
    name: "matter",
    needs: 1 << AdoptArg.code,
    accepts: 1 << AdoptArg.network | 1 << AdoptArg.address | 1 << AdoptArg.via,
    limit: 300,
    script: "/protocol/matter/node/add name=%0 controller=%1 node-id=%2\n/binding/matter/add name=%0 device=%0 node=%0\n",
    steps: [ "looking", "pairing", "network", "joining", "connecting" ],
    connect: &connect,
    drop: &drop,
};


private:

struct Pairing
{
nothrow @nogc:

    ObjectRef!MatterNode node;

    void on_progress()
    {
        const Progress progress = node.progress;
        if (progress == Progress.failed)
            adopt_failed(errors[node.last_failure]);
        else if (progress < Progress.connected)
            adopt_step(progress);
    }

    void on_state(ActiveObject, StateSignal signal)
    {
        if (signal != StateSignal.online)
            return;
        const ulong id = node.node_id;
        MatterController controller = node.controller;
        drop();
        adopt_connected(tformat("matter_{0,08x}", cast(uint)(id >> 32)), controller.name[], tconcat(id));
    }
}

__gshared Pairing pairing;

static assert(Progress.looking == 1 && Progress.connecting == matter_adoption.steps.length);

immutable AdoptError[Failure.max + 1] errors = () {
    AdoptError[Failure.max + 1] r = AdoptError.failed;
    r[Failure.none] = AdoptError.none;
    r[Failure.controller_stopped .. Failure.bluetooth_busy + 1] = AdoptError.not_ready;
    r[Failure.not_found .. Failure.not_on_network + 1] = AdoptError.not_found;
    r[Failure.did_not_join] = r[Failure.refused_network] = AdoptError.join_failed;
    r[Failure.wrong_code] = r[Failure.code_not_proven] = AdoptError.wrong_code;
    r[Failure.refused_pairing] = r[Failure.refused_fabric] = r[Failure.refused_session] = AdoptError.refused;
    r[Failure.no_answer] = AdoptError.no_answer;
    return r;
}();

AdoptError connect(ref const AdoptArgs args)
{
    MatterController controller;
    if (args[AdoptArg.via])
        controller = Collection!MatterController().get(args[AdoptArg.via]);
    else foreach (c; Collection!MatterController().values)
    {
        if (controller)
            return AdoptError.missing_argument;
        controller = c;
    }
    // the saved node is found again through the controller's interface
    if (!controller || !controller.iface)
        return AdoptError.not_ready;

    Secret network;
    InetAddress address;
    if (args[AdoptArg.network])
    {
        network = Collection!Secret().get(args[AdoptArg.network]);
        if (!network)
            return AdoptError.bad_argument;
    }
    if (args[AdoptArg.address] && address.fromString(args[AdoptArg.address]) != args[AdoptArg.address].length)
        return AdoptError.bad_argument;

    auto nodes = Collection!MatterNode();
    MatterNode node = nodes.alloc(nodes.generate_name("adopting"), cast(ObjectFlags)(ObjectFlags.dynamic | ObjectFlags.temporary));
    node.controller = controller;
    node.network = network;
    if (node.code(args[AdoptArg.code].make_string()) || (args[AdoptArg.address] && node.address(address)))
    {
        free(node);
        return AdoptError.bad_argument;
    }
    pairing.node = node;
    node.on_progress(&pairing.on_progress);
    node.subscribe(&pairing.on_state);
    nodes.add(node);
    return AdoptError.none;
}

void drop()
{
    MatterNode node = pairing.node;
    pairing.node = null;
    if (!node)
        return;
    node.on_progress(null);
    node.unsubscribe(&pairing.on_state);
    node.destroy();
}
