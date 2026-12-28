// What can go wrong with a node, as a code for other modules and in words for people.
module protocol.matter.failure;

version (matter):

nothrow @nogc:


enum Failure : ubyte
{
    none,

    // ours to fix
    controller_stopped,
    no_interface,
    bad_dataset,
    no_random,
    bluetooth_down,
    bluetooth_busy,

    // the device was not found
    not_found,
    not_found_again,        // others with this code were not the device
    not_on_network,
    did_not_join,

    // the device was reached
    wrong_code,
    code_not_proven,
    refused_pairing,
    refused_fabric,
    refused_network,
    refused_session,
    closed_session,
    no_answer,
    bad_answer,
    unexpected_answer,
    no_public_key,
    bluetooth_no_connection,
    bluetooth_lost,
    bluetooth_no_service,
    bluetooth_garbled,
}

string message(Failure failure) pure
{
    final switch (failure)
    {
        case Failure.none:                      return null;
        case Failure.controller_stopped:        return "The controller has stopped";
        case Failure.no_interface:              return "The controller has no interface to look on";
        case Failure.bad_dataset:               return "The network's secret is not the dataset of a Thread network";
        case Failure.no_random:                 return "No random numbers";
        case Failure.bluetooth_down:            return "The Bluetooth interface is not running";
        case Failure.bluetooth_busy:            return "The Bluetooth interface has too many users";
        case Failure.not_found:                 return "No device with this setup code is in pairing mode";
        case Failure.not_found_again:           return "The setup code is wrong, or the device is not in pairing mode";
        case Failure.not_on_network:            return "The device is not on the network";
        case Failure.did_not_join:              return "The device did not join the network";
        case Failure.wrong_code:                return "The setup code is wrong";
        case Failure.code_not_proven:           return "The device did not prove the setup code";
        case Failure.refused_pairing:           return "The device refused to pair";
        case Failure.refused_fabric:            return "The device refused to join the fabric";
        case Failure.refused_network:           return "The device could not join the network";
        case Failure.refused_session:           return "The device refused the session";
        case Failure.closed_session:            return "The device closed the session";
        case Failure.no_answer:                 return "The device does not answer";
        case Failure.bad_answer:                return "The device gave an answer we cannot use";
        case Failure.unexpected_answer:         return "The device gave an answer we did not ask for";
        case Failure.no_public_key:             return "The device did not give its public key";
        case Failure.bluetooth_no_connection:   return "The Bluetooth connection could not be made";
        case Failure.bluetooth_lost:            return "The Bluetooth connection was lost";
        case Failure.bluetooth_no_service:      return "The device does not speak Matter over Bluetooth";
        case Failure.bluetooth_garbled:         return "The device sent something wrong over Bluetooth";
    }
}
