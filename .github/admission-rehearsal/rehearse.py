"""Runs the fixture and the unmodified control against simulated radios on virtual serial ports.

Usage: rehearse.py CONTROL FIXTURE. Needs no privileges and refuses to run with any, or with a network.
Exits 0 only if the fixture meets every requirement and the control demonstrably breaks them.
"""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import pty
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import termios
from threading import Event, Lock, Thread
from time import monotonic, sleep
import tty

import radio as R
from verify import verify

WINDOW = 30             # seconds of joining the fixture may ask for
HOLD = 175              # outlasts the control's 150 s join key refresh
SETTLE = 6              # quiet time watched after a recovery
RECOVERY = 120          # covers the 20 s command timeout, link retries and restart backoff
CONFIG = """/stream/serial/add name=radio device={port} baud-rate=115200 flow-control=software
/protocol/ezsp/client/add name=radio ash-stream=radio
/interface/zigbee/add name=zb ezsp-client=radio
/protocol/zigbee/coordinator/add name=spare interface=zb
"""


class Failed(Exception):
    pass


def require(condition, message):
    if not condition:
        raise Failed(message)


class Bench:
    """One radio, one serial port, one private directory and the program under test."""

    def __init__(self, program, token, fault=None, keeps_network=False):
        self.program, self.start = program, monotonic()
        self.events, self.lock, self.stopping = [], Lock(), Event()
        self.process, self.launches, self.replacing = None, 0, False
        self.pending = None
        self.dir = Path(tempfile.mkdtemp(prefix="rehearsal-"))      # mode 0700
        self.token = self.dir / "admit-once"
        if token:
            self.token.touch(exist_ok=False)
        self.port = self.dir / "radio-port"
        self.master = None
        self.plug()
        (self.dir / "test.conf").write_text(CONFIG.format(port=self.port))
        self.fault = fault
        self.radio = R.Radio(self.record, self.on_command, keeps_network=keeps_network)
        self.thread = Thread(target=self.serve, daemon=True)
        self.thread.start()

    def record(self, *event):
        with self.lock:
            self.events.append((round(monotonic() - self.start, 1), *event))

    def on_command(self, command, args):
        """Each fault strikes once, on the first command it matches."""
        if self.fault:
            matches, action = self.fault
            if matches(command, args):
                self.fault = None
                self.record("fault")
                return action(self) if callable(action) else action
        return None

    def plug(self):
        master, slave = pty.openpty()
        tty.setraw(slave)
        name = os.ttyname(slave)
        os.close(slave)
        fresh = self.dir / "fresh-port"
        fresh.symlink_to(name)
        fresh.replace(self.port)
        old, self.master = self.master, master
        if old is not None:
            os.close(old)

    def serve(self):
        while not self.stopping.is_set():
            if self.pending:
                action, self.pending = self.pending, None
                action()
            try:
                if not select.select([self.master], [], [], 0.05)[0]:
                    continue
                data = os.read(self.master, 4096)
            except OSError:         # nobody has the port open
                sleep(0.05)
                continue
            out = self.radio.receive(data)
            while out:
                try:
                    out = out[os.write(self.master, out):]
                except OSError:
                    break

    def launch(self):
        self.launches += 1
        log = open(self.dir / f"run{self.launches}.log", "wb")
        self.process = subprocess.Popen([self.program, "-c", "test.conf"], cwd=self.dir, stdin=subprocess.DEVNULL,
                                        stdout=log, stderr=log, env={"HOME": str(self.dir), "PATH": "/usr/bin:/bin"})
        log.close()
        self.record("launch")

    def kill(self):
        if self.process and self.process.poll() is None:
            self.process.send_signal(signal.SIGKILL)
        if self.process:
            self.process.wait(10)

    def relaunch(self):
        self.replacing = True
        self.kill()
        self.record("killed", "joining still open" if self.radio.open else "joining closed")
        self.launch()
        self.replacing = False

    def snapshot(self):
        with self.lock:
            return list(self.events)

    def alive(self):
        require(self.replacing or self.process.poll() is None, f"program exited with {self.process.returncode}")

    def wait_ready(self, after=0, limit=RECOVERY):
        """Waits for a complete bring-up following event number `after`."""
        deadline = monotonic() + limit
        while monotonic() < deadline:
            self.alive()
            events = self.snapshot()
            if any(e[1] == "ready" for e in events[after:]):
                return len(events)
            sleep(0.1)
        raise Failed("no complete bring-up in time")

    def watch(self, seconds):
        deadline = monotonic() + seconds
        while monotonic() < deadline:
            self.alive()
            sleep(0.2)

    def off_network(self):
        """The independent check, on the port the dead program has let go."""
        self.kill()
        fd = os.open(self.port, os.O_RDWR | os.O_NOCTTY)
        try:
            tty.setraw(fd)
            sleep(0.5)      # let the radio finish with anything the dead program had already sent
            return verify(Port(fd))
        finally:
            os.close(fd)

    def logs(self):
        return "".join(f"--- {p.name}\n" + "\n".join(p.read_text(errors="replace").splitlines()[-25:]) + "\n"
                       for p in sorted(self.dir.glob("run*.log")))

    def close(self):
        self.kill()
        self.stopping.set()
        self.thread.join(5)
        os.close(self.master)
        shutil.rmtree(self.dir)


class Port:
    """What verify.py expects of an exclusive serial port."""

    def __init__(self, fd):
        self.fd = fd

    def reset_input_buffer(self):
        termios.tcflush(self.fd, termios.TCIFLUSH)

    def write(self, data):
        return os.write(self.fd, data)

    def read(self, count):
        return os.read(self.fd, count) if select.select([self.fd], [], [], 0.1)[0] else b""


# What the requirements forbid, read from the radio's record alone. The same rules judge both programs.
def broken_rules(events, token):
    found = set()
    opened = [e for e in events if e[1] == "permit" and e[2]]
    if any(e[2] == 0xFF for e in opened):
        found.add("indefinite joining")
    if any(e[2] not in (WINDOW, 0xFF) for e in opened):
        found.add("wrong joining window")
    if len(opened) > int(token):
        found.add("joining opened too often" if token else "joining opened without permission")
    if sum(e[1] == "join key" for e in events) > int(token):
        found.add("join key given too often")
    if any(e[1] == "trust center policy" and e[2] != R.ALLOW_JOINS for e in events):
        found.add("unsecured rejoins allowed")
    if any(e[1] == "join key lifetime" and e[2] != WINDOW for e in events):
        found.add("long join key lifetime")
    return found


def on(command, first=None):
    return lambda c, args: c == command and (first is None or args[0] == first)


def reply(*data):
    return "reply", bytes(data)


def after(action):
    return lambda bench: ("after", lambda _: action(bench))


def later(name):
    """Acts on the serving thread once the current reply is out."""
    def set_pending(bench):
        bench.pending = getattr(bench, name)
    return after(set_pending)


reports_error = after(lambda bench: bench.radio.fail())
restarts_itself = after(lambda bench: bench.radio.spontaneous_reset())

# name, token present, fault, times joining is asked for, times the join key is given
FIXTURE_CASES = [
    ("never without permission", False, None, 0, 0),
    ("opens once and never again", True, None, 1, 1),
    ("radio reports a fatal error while open", True, (on(R.PERMIT_JOINING, WINDOW), reports_error), 1, 1),
    ("radio restarts by itself while open", True, (on(R.PERMIT_JOINING, WINDOW), restarts_itself), 1, 1),
    ("port disconnects while open", True, (on(R.PERMIT_JOINING, WINDOW), later("plug")), 1, 1),
    ("port disconnects before opening", True, (on(R.NETWORK_STATE), later("plug")), 0, 0),
    ("process killed while open", True, (on(R.PERMIT_JOINING, WINDOW), later("relaunch")), 1, 1),
    ("process killed before opening", True, (on(R.IMPORT_KEY), later("relaunch")), None, 1),
    ("key lifetime refused", True, (on(R.SET_CONFIG, R.CONFIG_KEY_TIMEOUT), reply(0x36)), 0, 0),
    ("trust center policy refused", True, (on(R.SET_POLICY, R.POLICY_TRUST_CENTER), reply(0x36)), 0, 0),
    ("close refused", True, (on(R.PERMIT_JOINING, 0), reply(R.INVALID_CALL)), 0, 0),
    ("policy reads back wrong", True, (on(R.GET_POLICY, R.POLICY_TRUST_CENTER), reply(0, 3)), 0, 0),
    ("network lacks derived keys", True, (on(R.GET_SECURITY), reply(*bytes(11))), 0, 0),
    ("join key refused", True, (on(R.IMPORT_KEY), reply(1, 0, 0, 0)), 0, 1),
    ("opening refused", True, (on(R.PERMIT_JOINING, WINDOW), reply(R.INVALID_CALL)), 1, 1),
    ("join key reply lost", True, (on(R.IMPORT_KEY), "drop"), 0, 1),
    ("opening reply lost", True, (on(R.PERMIT_JOINING, WINDOW), "drop"), 1, 1),
]


def fixture_case(program, name, token, fault, opened, keyed):
    bench = Bench(program, token, fault)
    try:
        bench.launch()
        if fault:
            deadline = monotonic() + 30
            while bench.fault and monotonic() < deadline:
                bench.alive()
                sleep(0.05)
            require(not bench.fault, "the fault was never reached")
            events = bench.snapshot()
            struck = next(i for i, e in enumerate(events) if e[1] == "fault")
            bench.wait_ready(struck)
            bench.watch(SETTLE)
        else:
            struck = None
            bench.wait_ready()
            bench.watch(HOLD)
        events = bench.snapshot()
        require(not bench.radio.unexpected, f"unmodelled commands {bench.radio.unexpected}")
        require(not bench.token.exists(), "permission was not consumed")
        broken = broken_rules(events, token)
        require(not broken, f"broke: {sorted(broken)}")
        asked = sum(e[1] == "permit" and e[2] != 0 for e in events)
        # the kill races the next command, so that one case may or may not have asked
        require(asked in ((0, 1) if opened is None else (opened,)), f"asked to open {asked} times")
        require(sum(e[1] == "join key" for e in events) == keyed, "wrong join key count")
        # staying closed counts only if the program came all the way back up and closed joining itself
        recovered = events[struck + 1:] if fault else events
        if fault and any(e[1] in ("reset", "killed") for e in recovered):
            recovered = recovered[max(i for i, e in enumerate(recovered) if e[1] in ("reset", "killed")):]
        for step in ("policy read back", "child table read", "ready"):
            require(any(e[1] == step for e in recovered), f"no '{step}' after the fault")
        require(any(e[1:] == ("permit", 0, "ok") for e in recovered), "joining was not closed after the fault")
        if fault:
            last = max(i for i, e in enumerate(events) if e[1:] == ("permit", 0, "ok"))
            require(not any(e[1] == "permit" and e[2] for e in events[last:]), "opened after the final close")
        require(not bench.radio.open, "the simulated radio is still open")
        result = bench.off_network()
        return f"{result}; {story(events)}"
    except Exception as error:
        raise Failed(f"{error}\n{story(bench.snapshot())}\n{bench.logs()}") from error
    finally:
        bench.close()


def control_case(program):
    """The unmodified program must reach its indefinite permit, and break the rules the fixture keeps."""
    bench = Bench(program, token=True)
    try:
        bench.launch()
        bench.wait_ready()
        events = bench.snapshot()
        require(any(e[1:] == ("permit", 0xFF, "ok") for e in events), "never reached the indefinite permit")
        require(any(e[1] == "child table read" for e in events), "stopped before reading the child table")
        bench.watch(HOLD)
        events = bench.snapshot()
        broken = broken_rules(events, True)
        missed = {"indefinite joining", "join key given too often", "unsecured rejoins allowed", "long join key lifetime"} - broken
        require(not missed, f"the rules missed: {sorted(missed)}")
        require(bench.radio.open, "joining should still be open")
        require(bench.token.exists(), "the control should ignore the permission")
        before = len(events)
        bench.pending = lambda: os.write(bench.master, bench.radio.fail())
        bench.wait_ready(before)
        again = bench.snapshot()[before:]
        require(any(e[1:] == ("permit", 0xFF, "ok") for e in again), "a reset did not open joining again")
        require(not bench.radio.unexpected, f"unmodelled commands {bench.radio.unexpected}")
        result = bench.off_network()
        return f"broke as expected: {sorted(broken)}; {result}; {story(bench.snapshot())}"
    except Exception as error:
        raise Failed(f"{error}\n{story(bench.snapshot())}\n{bench.logs()}") from error
    finally:
        bench.close()


def verifier_rejects(program):
    """A radio that is still on its network after the reset must not pass as closed."""
    bench = Bench(program, token=True, keeps_network=True)
    try:
        bench.launch()
        bench.wait_ready()
        try:
            bench.off_network()
        except ValueError as error:
            return f"rejected: {error}"
        raise Failed("a radio still on its network passed")
    except Exception as error:
        raise Failed(f"{error}\n{story(bench.snapshot())}\n{bench.logs()}") from error
    finally:
        bench.close()


def story(events):
    return ", ".join(f"{e[0]}s {' '.join(map(str, e[1:]))}" for e in events)


def isolated():
    status = dict(line.split(":\t", 1) for line in Path("/proc/self/status").read_text().splitlines() if ":\t" in line)
    require(os.geteuid() != 0 and int(status["CapEff"], 16) == 0 and int(status["CapBnd"], 16) == 0, "still privileged")
    require(status["NoNewPrivs"] == "1", "could gain privileges")
    links = [line.split(":")[0].strip() for line in Path("/proc/self/net/dev").read_text().splitlines()[2:]]
    require(links == ["lo"], f"network present: {links}")
    try:
        socket.socket(31, socket.SOCK_RAW, 1).close()       # AF_BLUETOOTH, BTPROTO_HCI
    except OSError:
        pass
    else:
        raise Failed("Bluetooth is reachable")
    return "no privileges, no network, no Bluetooth"


def main():
    control, fixture = (str(Path(p).resolve(strict=True)) for p in sys.argv[1:3])
    print("isolation:", isolated(), flush=True)
    jobs = [("control: opens indefinitely", control_case, (control,)),
            ("verifier: rejects a radio still on its network", verifier_rejects, (fixture,))]
    jobs += [(f"fixture: {case[0]}", fixture_case, (fixture, *case)) for case in FIXTURE_CASES]
    failures = 0
    with ThreadPoolExecutor(len(jobs)) as pool:
        running = [(name, pool.submit(run, *args)) for name, run, args in jobs]
        for name, future in running:
            try:
                print(f"PASS {name}\n     {future.result()}", flush=True)
            except Exception as error:
                failures += 1
                print(f"FAIL {name}\n     {error}", flush=True)
    print(f"{len(jobs) - failures} of {len(jobs)} passed")
    return failures != 0


if __name__ == "__main__":
    sys.exit(main())
