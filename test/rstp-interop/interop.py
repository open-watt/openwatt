# usage: interop.py <openwatt> <stp|rstp> <ow|peer>   env FRAME=88b5 sends malformed frames of OpenWatt's own protocol
# OpenWatt (ports p1 p2 to the peer, p3 to host A) and a Linux bridge (q1 q2 to OpenWatt, q3 to host B) are cabled in a
# loop. Both hosts broadcast numbered frames. A lost link shows as a gap and a loop as copies.
import ctypes, os, re, socket, struct, subprocess, sys, threading, time
binary, kind, root = sys.argv[1:]
tag = kind[0] + root[0] + os.environ.get('FRAME', '')[-1:]
ethertype = int(os.environ.get('FRAME', '88b6'), 16)
def sh(c, check=True):
    r = subprocess.run(c, shell=True, capture_output=True, text=True)
    if check and r.returncode: print('FAILED', c, r.stderr.strip()[:300])
    return r.stdout
libc = ctypes.CDLL(None, use_errno=True)
home = os.open('/proc/self/ns/net', os.O_RDONLY)
def enter(ns): assert libc.setns(os.open(f'/run/netns/{ns}', os.O_RDONLY) if ns else home, 0) == 0
ow, br = f'ow-{tag}', f'br-{tag}'
q = [f'q{i}-{tag}' for i in (1, 2, 3)]
for ns in ow, f'a-{tag}', f'b-{tag}':
    sh(f'ip netns add {ns}; ip netns exec {ns} sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1; ip -n {ns} link set lo up')
sh(f'ip link add {br} type bridge stp_state 0; sysctl -qw net.ipv6.conf.{br}.disable_ipv6=1')
for i in 0, 1: sh(f'ip link add {q[i]} type veth peer name p{i+1} netns {ow}; ip -n {ow} link set p{i+1} up')
sh(f'ip -n {ow} link add p3 type veth peer name host0 netns a-{tag}; ip -n {ow} link set p3 up; ip -n a-{tag} link set host0 up')
sh(f'ip link add {q[2]} type veth peer name host0 netns b-{tag}; ip -n b-{tag} link set host0 up')
for p in q: sh(f'ip link set {p} master {br}; sysctl -qw net.ipv6.conf.{p}.disable_ipv6=1')
priority = 4096 if root == 'peer' else 40960
sh(f'ip link set {br} type bridge priority {priority}; ip link set {br} type bridge stp_state 1')
if kind == 'rstp':
    sh(f'mstpctl addbridge {br}; mstpctl setforcevers {br} rstp; mstpctl settreeprio {br} 0 {priority // 4096}')
for p in q + [br]: sh(f'ip link set {p} up')
print(tag, 'kernel stp_state', open(f'/sys/class/net/{br}/bridge/stp_state').read().strip(), '(1 kernel, 2 userspace)')

socks = {}
for side in 'a', 'b':
    enter(f'{side}-{tag}')
    socks[side] = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(ethertype)); socks[side].bind(('host0', 0))
    enter(None)
got, sent = {'a': [], 'b': []}, [0]
def rx(side):
    while True:
        f = socks[side].recv(2000)
        if f[14:15] != side.encode(): got[side].append((struct.unpack('!I', f[15:19])[0], time.time()))
def tx():
    while True:
        sent[0] += 1
        for side in 'a', 'b':
            socks[side].send(b'\xff' * 6 + socks[side].getsockname()[4] + struct.pack('!H', ethertype) + side.encode() + struct.pack('!I', sent[0]) + bytes(50))
        time.sleep(.01)
work = f'work-{tag}'; os.makedirs(f'{work}/conf', exist_ok=True)
open(f'{work}/conf/startup.conf', 'w').write(f'''/stream/console/add name=pipes input=stdin output=stdout
/console/session/add name=rig stream=pipes profile=dumb
/interface/ethernet/add name=e1 adapter=p1
/interface/ethernet/add name=e2 adapter=p2
/interface/ethernet/add name=e3 adapter=p3
/interface/bridge/add name=lan rstp=true priority={4096 if root == 'ow' else 40960}
/interface/bridge/port/add name=l1 bridge=lan interface=e1
/interface/bridge/port/add name=l2 bridge=lan interface=e2
/interface/bridge/port/add name=l3 bridge=lan interface=e3
''')
dump = subprocess.Popen(f'ip netns exec {ow} timeout 200 tcpdump -lnevvi p1 -Q out ether dst 01:80:c2:00:00:00 > {work}/bpdus 2>&1', shell=True)
links = subprocess.Popen(f'ip netns exec {ow} ip -ts monitor link > {work}/links', shell=True)
process = subprocess.Popen(['ip', 'netns', 'exec', ow, binary], cwd=work, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open(f'{work}/ow.log', 'w'), bufsize=0)
out, early = [], []
def console():
    while True:
        text = process.stdout.read(4096).decode(errors='replace')
        if not text: return
        out.append(text)
        if len(early) < 40: early.append(text)
begin = time.time()
for t in (console, ()), (rx, 'a'), (rx, 'b'), (tx, ()): threading.Thread(target=t[0], args=t[1], daemon=True).start()
def run(c):
    out.clear(); process.stdin.write((c + '\n').encode()); time.sleep(1.5)
    return re.sub(r'\x1b\[[0-9;?]*[A-Za-z]', '', ''.join(out)).replace('\r', '').strip()
def get(obj, prop): return run(f'/interface/bridge/{obj} {prop}').splitlines()
states = ['disabled', 'listening', 'learning', 'forwarding', 'blocking']
def peer(): return [states[int(open(f'/sys/class/net/{p}/brport/state').read())] for p in q[:2]]
bad = 0
def expect(what, ok):
    global bad
    bad += not ok; print(tag, 'ok  ' if ok else 'FAIL', what, flush=True)
# until both directions have carried frames for a second, and then for how long they had not
def alive(): return process.poll() is None
def settle(what, since, limit):
    end = since + limit + 5
    while time.time() < end and alive():
        time.sleep(.5); now = time.time()
        if all(len([1 for _, t in got[s][-200:] if t > now - 1]) > 50 for s in got): break
    seen = [[t for _, t in got[s] if t >= since] for s in got]
    back = [max([y for x, y in zip([since] + l, l) if y - x > .2], default=since) - since if l else 999 for l in seen]
    expect(f'{what}: frames flow after {back[0]:.1f} s (to A) and {back[1]:.1f} s (to B), at most {limit}', max(back) <= limit)
def copies():
    worst = 0
    for s in got:
        n = {}
        for seq, _ in got[s]: n[seq] = n.get(seq, 0) + 1
        worst = max(worst, max(n.values(), default=0))
    return worst
def show():
    print(tag, 'peer ports', peer()); print(run('/interface/bridge/print')); print(run('/interface/bridge/port/print'), flush=True)
def blocked():
    text = run('/interface/bridge/port/print')
    return text
def finish():
    expect('OpenWatt still runs', alive())
    log = open(f'{work}/ow.log', errors='replace').read()
    if not alive(): print('exit status', process.returncode, '\nconsole:', repr(''.join(early))[:3000], '\nlog:', log[:3000], '...', log[-2500:])
    else: print(''.join(l + '\n' for l in log.splitlines() if re.search('bridge|error|assert', l, re.I))[:2500])
    sys.stdout.flush(); os._exit(bad != 0)
# STP: 3 s to notice an STP neighbour, up to 2 s to the next hello and 30 s of listening and learning
slow = 37 if kind == 'stp' else 5
settle('start', begin, 45 if kind == 'stp' else 15)
if not alive() or 'FRAME' in os.environ: finish()
show(); expect(f'no copies ({copies()})', copies() <= 1)
# The root forwards on both links and the other bridge blocks one. Only the peer's state shows which when OpenWatt is root.
def carried():
    if root == 'ow':
        now = peer()
        return now.index('forwarding') if 'forwarding' in now else 0, now, now.count('forwarding') == 1
    def count(): return [int(open(f'/sys/class/net/{p}/statistics/rx_packets').read()) for p in q[:2]]
    x = count(); time.sleep(1); y = count(); d = [b - a for a, b in zip(x, y)]
    return d.index(max(d)), d, min(d) < 10 and max(d) > 50
used, seen, single = carried(); expect(f'one link carries the frames {seen}', single)
t = time.time(); sh(f'ip link set {q[used]} down'); settle(f'link {used + 1} lost', t, slow)
for stamp in re.findall(r'\[([0-9T:.-]+)\] \d+: p%d\S* <NO-CARRIER' % (used + 1), open(f'{work}/links').read()):
    late = __import__('datetime').datetime.fromisoformat(stamp).timestamp() - t
    if late > -0.1: print(tag, f'ok   kernel reports the lost carrier after {late:.2f} s')
show()
expect(f'no copies ({copies()})', copies() <= 1)
t = time.time(); sh(f'ip link set {q[used]} up'); time.sleep(3 if kind == 'rstp' else 33); settle(f'link {used + 1} back', t, slow); show()
used, seen, single = carried(); expect(f'one link carries the frames {seen}', single)
expect(f'no copies ({copies()})', copies() <= 1)
if kind == 'rstp': print(sh(f'mstpctl showport {br}; mstpctl showbridge {br}'))
dump.kill()
text = open(f'{work}/bpdus').read(); print(tag, 'sent by OpenWatt:', text[:900], '...', text[-900:])
expect('tcpdump finds no fault in the BPDUs', 'STP' in text and 'invalid' not in text and '[|stp]' not in text)
finish()
