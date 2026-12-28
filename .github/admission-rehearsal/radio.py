"""Simulated EZSP v13 coordinator radio behind ASH framing. Bytes in, bytes out, no hardware.

It keeps the one property that matters here: once joining is opened, only the radio's own clock,
an explicit close or a reset closes it. The host dying does not.
"""
from binascii import crc_hqx
from math import inf
from struct import pack, unpack_from
from time import monotonic

CANCEL, FLAG, ESCAPE = 0x1A, 0x7E, 0x7D
RESERVED = (0x11, 0x13, 0x18, CANCEL, FLAG, ESCAPE)

SUCCESS, NOT_JOINED, INVALID_CALL = 0x00, 0x93, 0x70
NETWORK_UP, NETWORK_OPENED, NETWORK_CLOSED = 0x90, 0x9C, 0x9D
NO_NETWORK, JOINED = 0, 2

VERSION, ADD_ENDPOINT, NETWORK_INIT, NETWORK_STATE = 0x00, 0x02, 0x17, 0x18
STACK_STATUS, FORM_NETWORK, LEAVE_NETWORK, PERMIT_JOINING = 0x19, 0x1E, 0x20, 0x22
GET_EUI64, GET_NODE_ID, GET_PARAMETERS, GET_CHILD = 0x26, 0x27, 0x28, 0x4A
GET_CONFIG, SET_CONFIG, SET_POLICY, GET_POLICY = 0x52, 0x53, 0x55, 0x56
ADDRESS_NODE_ID, READ_COUNTERS, SET_SECURITY, GET_SECURITY = 0x5F, 0x65, 0x68, 0x69
CLEAR_KEYS, IMPORT_KEY = 0xB1, 0x111

CONFIG_ADDRESS_TABLE, CONFIG_CHILDREN, CONFIG_KEY_TIMEOUT = 0x05, 0x11, 0x36
POLICY_TRUST_CENTER = 0
ALLOW_JOINS, ALLOW_UNSECURED_REJOINS = 1, 2
HASHED_LINK_KEY = 0x0084


def randomize(data):
    r = 0x42
    out = bytearray()
    for b in data:
        out.append(b ^ r)
        r = (r >> 1) ^ (0xB8 if r & 1 else 0)
    return bytes(out)


def frame(data):
    out = bytearray()
    for b in data + crc_hqx(data, 0xFFFF).to_bytes(2, "big"):
        out += bytes((ESCAPE, b ^ 0x20)) if b in RESERVED else bytes((b,))
    return bytes(out) + bytes((FLAG,))


class Radio:
    """`fault(command, args)` may return None, "drop", ("reply", bytes) or ("after", callable)."""

    def __init__(self, record, fault=lambda command, args: None, clock=monotonic, keeps_network=False):
        self.record, self.fault, self.clock, self.keeps_network = record, fault, clock, keeps_network
        self.stored = None          # survives a reset, as the network does in the radio's flash
        self.joined = False
        self.open_until = 0
        self.connected = self.awaiting_reset = False
        self.raw = bytearray()
        self.unexpected = []
        self.reset("power on")

    def reset(self, why):
        if not (self.keeps_network and self.joined):
            self.joined = False
        self.open_until = 0
        self.config = {CONFIG_ADDRESS_TABLE: 2, CONFIG_CHILDREN: 4}
        self.policy = {}
        self.security = 0
        self.rx = self.tx = 0
        self.record("reset", why)

    @property
    def open(self):
        return self.open_until > self.clock()

    def spontaneous_reset(self):
        """The radio restarts by itself and announces it."""
        self.reset("spontaneous")
        return frame(b"\xc1\x02\x02")

    def fail(self):
        """The radio reports a fatal error and ignores everything until the host resets it."""
        self.reset("fatal error")
        self.awaiting_reset = True
        return frame(b"\xc2\x02\x51")

    def receive(self, data):
        out = b""
        for b in data:
            if b == CANCEL:
                self.raw.clear()
            elif b == FLAG:
                raw, self.raw = bytes(self.raw), bytearray()
                out += self.on_frame(raw)
            elif b not in (0x11, 0x13):
                self.raw.append(b)
        return out

    def on_frame(self, raw):
        data, escaped = bytearray(), False
        for b in raw:
            if escaped:
                data.append(b ^ 0x20)
                escaped = False
            elif b == ESCAPE:
                escaped = True
            else:
                data.append(b)
        if escaped or len(data) < 3 or crc_hqx(bytes(data), 0xFFFF):
            return b""
        control, body = data[0], bytes(data[1:-2])
        if control == 0xC0:
            self.reset("host")
            self.connected, self.awaiting_reset = True, False
            return frame(b"\xc1\x02\x0b")
        if not self.connected or self.awaiting_reset or control & 0x80:
            return b""
        if control >> 4 != self.rx:
            return frame(bytes(((0x80 if control & 8 else 0xA0) | self.rx,)))
        self.rx = self.rx + 1 & 7
        return frame(bytes((0x80 | self.rx,))) + self.on_command(randomize(body))

    def send(self, body):
        data = frame(bytes((self.tx << 4 | self.rx,)) + randomize(body))
        self.tx = self.tx + 1 & 7
        return data

    def on_command(self, body):
        sequence = body[0]
        if len(body) == 4 and body[1:3] == b"\0\0":     # the version request alone is in the old format
            return self.send(bytes((sequence, 0x80, 0, 13, 2)) + pack("<H", 0x7440))
        command, args = unpack_from("<H", body, 3)[0], body[5:]
        fault = self.fault(command, args)
        callbacks = []
        if fault and fault != "drop" and fault[0] == "reply":
            reply = fault[1]
            self.note(command, args, "refused")
        else:
            reply = self.answer(command, args, callbacks)
            self.note(command, args, "lost" if fault == "drop" else "ok")
        out = b""
        if fault != "drop":
            out = self.send(bytes((sequence, 0x80, 1)) + pack("<H", command) + reply)
            for status in callbacks:
                out += self.send(bytes((sequence, 0x90, 1)) + pack("<HB", STACK_STATUS, status))
        if fault and fault != "drop" and fault[0] == "after":
            out += fault[1](self) or b""
        return out

    def note(self, command, args, outcome):
        if command == PERMIT_JOINING:
            self.record("permit", args[0], outcome)
        elif command == IMPORT_KEY:
            self.record("join key", outcome)
        elif command == SET_POLICY and args[0] == POLICY_TRUST_CENTER:
            self.record("trust center policy", args[1], outcome)
        elif command == GET_POLICY and args[0] == POLICY_TRUST_CENTER:
            self.record("policy read back", outcome)
        elif command == SET_CONFIG and args[0] == CONFIG_KEY_TIMEOUT:
            self.record("join key lifetime", unpack_from("<H", args, 1)[0], outcome)
        elif command == FORM_NETWORK:
            self.record("form", outcome)
        elif command == NETWORK_INIT:
            self.record("network init", "resumed" if self.joined else "none stored")
        elif command == GET_CHILD and args[0] == 0:
            self.record("child table read")
        elif command == ADDRESS_NODE_ID and args[0] == self.config[CONFIG_ADDRESS_TABLE] - 1:
            self.record("ready")

    def answer(self, command, args, callbacks):
        ok = bytes((SUCCESS,))
        if command == GET_EUI64:
            return bytes(range(1, 9))
        if command == NETWORK_STATE:
            return bytes((JOINED if self.joined else NO_NETWORK,))
        if command == SET_CONFIG:
            if args[0] not in (CONFIG_ADDRESS_TABLE, CONFIG_CHILDREN):      # keep the short tables above
                self.config[args[0]] = unpack_from("<H", args, 1)[0]
            return ok
        if command == GET_CONFIG:
            return ok + pack("<H", self.config.get(args[0], 0))
        if command == SET_POLICY:
            self.policy[args[0]] = args[1]
            return ok
        if command == GET_POLICY:
            return bytes((SUCCESS, self.policy.get(args[0], 0)))
        if command in (ADD_ENDPOINT, CLEAR_KEYS):
            return ok
        if command == NETWORK_INIT:
            if not self.stored:
                return bytes((NOT_JOINED,))
            self.joined = True
            callbacks.append(NETWORK_UP)
            return ok
        if command == SET_SECURITY:
            self.security = unpack_from("<H", args)[0]
            return ok
        if command == FORM_NETWORK:
            self.stored = args, self.security
            self.joined = True
            callbacks.append(NETWORK_UP)
            return ok
        if command == GET_PARAMETERS:
            return bytes((SUCCESS if self.joined else NOT_JOINED, 1)) + (self.stored[0] if self.stored else bytes(20))
        if command == GET_NODE_ID:
            return pack("<H", 0 if self.joined else 0xFFFE)
        if command == GET_SECURITY:
            return ok + pack("<H", self.stored[1] & HASHED_LINK_KEY if self.stored else 0) + bytes(range(1, 9))
        if command == IMPORT_KEY:
            return pack("<I", 0)
        if command == PERMIT_JOINING:
            if not self.joined:
                return bytes((INVALID_CALL,))
            self.open_until = {0: 0, 0xFF: inf}.get(args[0], self.clock() + args[0])
            callbacks.append(NETWORK_OPENED if args[0] else NETWORK_CLOSED)
            return ok
        if command == GET_CHILD:
            return bytes((NOT_JOINED,)) + bytes(18)
        if command == ADDRESS_NODE_ID:
            return b"\xff\xff"
        if command == READ_COUNTERS:
            return bytes(82)
        self.unexpected.append(command)
        return ok
