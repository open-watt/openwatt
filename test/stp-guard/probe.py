# Can a tc filter hold a Linux bridge port closed, with STP off, across a loss of its own link? Needs root; uses throwaway namespaces.
import ctypes, os, re, socket, subprocess, time
def sh(c):
    r = subprocess.run(c, shell=True, capture_output=True, text=True)
    if r.returncode: print('FAILED', c, r.stderr.strip()[:300])
    return r.stdout
print(os.uname().release, sh('ip -V').strip())
sh('ip link add br0 type bridge stp_state 0; ip link set br0 up')
for i in 1, 2, 3:
    sh(f'ip netns add n{i}; ip link add q{i} type veth peer name far{i} netns n{i}; ip -n n{i} link set far{i} up; ip link set q{i} master br0 up')
libc = ctypes.CDLL(None)
def sock(name, ns=None):
    here = os.open('/proc/self/ns/net', os.O_RDONLY)
    if ns: libc.setns(os.open(f'/run/netns/{ns}', os.O_RDONLY), 0)
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(3)); s.bind((name, 0)); s.settimeout(.3)
    libc.setns(here, 0); return s
near = {i: sock(f'q{i}') for i in (1, 2, 3)}; far = {i: sock(f'far{i}', f'n{i}') for i in (1, 2, 3)}
bpdu = bytes.fromhex('0180c2000000') + bytes.fromhex('02000000000900274242030000020e') + bytes(50)
data = b'\xff' * 6 + bytes.fromhex('02000000000a88b6') + bytes(50)
def heard(s, frame):
    end = time.time() + .4
    while time.time() < end:
        try: got, a = s.recvfrom(2000)
        except TimeoutError: return False
        if a[2] != socket.PACKET_OUTGOING and got[:14] == frame[:14]: return True
    return False
def drain():
    for s in [*near.values(), *far.values()]:
        s.setblocking(False)
        while True:
            try: s.recv(2000)
            except BlockingIOError: break
            except OSError: pass    # a link went down since
        s.settimeout(.3)
def sent(source, frame, *to):
    drain(); source.send(frame); return [heard(s, frame) for s in to]
names = ['disabled', 'listening', 'learning', 'forwarding', 'blocking']
def states(): return [names[int(open(f'/sys/class/net/q{i}/brport/state').read())] for i in (1, 2, 3)]
def learned(mac): return mac in sh('bridge fdb show br br0 dynamic; bridge fdb show br br0')
time.sleep(1)
print('start', states())
import threading
modules = lambda: sorted(m.split()[0] for m in open('/proc/modules') if re.match(r'(sch_|cls_|act_)', m))
DST = 'dst_mac 01:80:c2:00:00:00'
def guard(dev, on):
    # pref 1 stays: it keeps BPDUs from being passed on, and lets ours out. pref 2 closes the port.
    for way in 'ingress', 'egress':
        sh(f'tc filter add dev {dev} {way} pref 2 protocol all matchall action drop' if on else f'tc filter del dev {dev} {way} pref 2')
for d in 'q1', 'q2':
    sh(f'tc qdisc add dev {d} clsact')
    sh(f'tc filter add dev {d} ingress pref 1 protocol all flower {DST} action drop')
    sh(f'tc filter add dev {d} egress pref 1 protocol all flower {DST} action pass')
host = near['br'] = sock('br0')
def paths():
    return ('data q1 to far2, far2 to far1, bridge itself to far1, far1 to the bridge: '
            + str(sent(far[1], data, far[2]) + sent(far[2], data, far[1]) + sent(host, data, far[1]) + sent(far[1], data, host))
            + ', BPDU far1 to our socket, passed on to far2, ours out to far1: '
            + str(sent(far[1], bpdu, near[1], far[2]) + sent(near[1], bpdu, far[1])))
print('A open  ', paths())
guard('q1', True)
print('B closed', paths(), states())
# Data floods from both sides while q1's own link drops and returns. Count what crosses.
def flood_during(what):
    drain(); stop = threading.Event()
    marks = {1: bytes.fromhex('0200000000a1'), 2: bytes.fromhex('0200000000a2')}
    def pump(i):
        n = 0
        while not stop.is_set():
            try: far[i].send(b'\xff' * 6 + marks[i] + b'\x88\xb6' + n.to_bytes(4, 'big') + bytes(46))
            except OSError: pass
            n += 1; time.sleep(.0005)
    got = {1: 0, 2: 0}; first = {}
    def count(i, other):
        while not stop.is_set():
            try: f, a = far[i].recvfrom(2000)
            except (TimeoutError, OSError): continue
            if f[6:12] == marks[other] and a[2] != socket.PACKET_OUTGOING: got[i] += 1; first.setdefault(i, time.time())
    ts = [threading.Thread(target=pump, args=(i,)) for i in (1, 2)] + [threading.Thread(target=count, args=a) for a in ((1, 2), (2, 1))]
    for t in ts: t.start()
    what(); stop.set()
    for t in ts: t.join()
    return got
def bounce():
    for _ in range(10):
        sh('ip -n n1 link set far1 down'); time.sleep(.15); sh('ip -n n1 link set far1 up'); time.sleep(.25)
print('C closed, link bounced 10 times, frames that crossed to far1 and far2:', flood_during(bounce), states())
guard('q1', False); sh('bridge link set dev q1 state 1')
print('D control, no guard, state listening, one bounce:', flood_during(lambda: (time.sleep(.2), sh('ip -n n1 link set far1 down'), time.sleep(.15), sh('ip -n n1 link set far1 up'), time.sleep(.3))), states())
# Guard added only when the link loss is reported: does it win against the return?
sh('bridge link set dev q1 state 3')
def late():
    watch = subprocess.Popen(['ip', 'monitor', 'link', 'dev', 'q1'], stdout=subprocess.PIPE, text=True); time.sleep(.3)
    sh('ip -n n1 link set far1 down'); t = time.time(); watch.stdout.readline(); seen = time.time(); guard('q1', True); done = time.time()
    print('   link loss reported after %.1f ms, guard in place %.1f ms later' % ((seen - t) * 1e3, (done - seen) * 1e3))
    sh('ip -n n1 link set far1 up'); time.sleep(.3); watch.kill()
late(); print('E guard added at link loss, after the link returned:', paths())
guard('q1', False)
t = time.time(); guard('q1', True); guard('q1', False); print('   on and off, through the tc program: %.1f ms' % ((time.time() - t) * 1e3))
# Learning: the kernel learns only from what passes the filter.
guard('q1', True); sh('ip link set q1 type bridge_slave fdb_flush; ip link set q2 type bridge_slave fdb_flush'); sent(far[1], data, far[2])
print('F closed, address learned on q1:', '02:00:00:00:00:0a' in sh('bridge fdb show dev q1'))
sh('tc filter del dev q1 ingress pref 2; bridge link set dev q1 state 2')
print('G learning (ingress open, state learning, egress closed):', paths(), 'learned:', '02:00:00:00:00:0a' in sh('bridge fdb show dev q1'))
sh('bridge link set dev q1 state 3; tc filter del dev q1 egress pref 2')
print('H open again', paths(), states())
print('modules', modules())
