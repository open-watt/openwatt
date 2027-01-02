# What a Linux bridge with STP off does with port states and BPDUs. Needs root; uses throwaway namespaces.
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
print('1 BPDU into q1: our socket, passed on to far2:', sent(far[1], bpdu, near[1], far[2]))
sh('tc qdisc add dev q1 clsact; tc filter add dev q1 ingress protocol all flower dst_mac 01:80:c2:00:00:00 action drop')
print('2 the same with a drop filter on q1:', sent(far[1], bpdu, near[1], far[2]))
for state in 'blocking', 'listening':
    sh(f'bridge link set dev q1 state {names.index(state)}'); print(f'3 q1 set to {state}:', states())
    print('  data q1 to far2, far2 to far1:', sent(far[1], data, far[2]), sent(far[2], data, far[1]))
    print('  BPDU heard on q1, BPDU sent out of q1 reaches far1:', sent(far[1], bpdu, near[1]), sent(near[1], bpdu, far[1]))
    sh('ip -n n3 link set far3 down'); time.sleep(.5); print('  q3 loses its link:', states())
    sh('ip -n n3 link set far3 up'); time.sleep(.5); print('  q3 gets it back:', states())
    sh('ip link set br0 type bridge priority 4096'); print('  bridge priority changed:', states())
    sh('ip link add q9 type dummy; ip link set q9 master br0 up; ip link del q9'); print('  port added and removed:', states())
    sh('bridge link set dev q1 state 1'); sh('ip -n n1 link set far1 down'); time.sleep(.3); before = states()
    watch = subprocess.Popen('timeout 1 ip -ts -d monitor link dev q1', shell=True, stdout=subprocess.PIPE, text=True); time.sleep(.3)
    sh('ip -n n1 link set far1 up'); text = watch.communicate()[0]
    print('  q1 loses its own link and gets it back:', before, states(), re.findall(r'state (\w+) priority', text))
sh('bridge link set dev q1 state 3'); sent(far[1], data, far[2]); print('4 address learned on q1:', '02:00:00:00:00:0a' in sh('bridge fdb show dev q1'))
sh('bridge link set dev q1 fdb_flush 2>/dev/null || ip link set q1 type bridge_slave fdb_flush'); print('  after a flush of q1:', '02:00:00:00:00:0a' in sh('bridge fdb show dev q1'))
