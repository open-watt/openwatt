import os, re, socket, struct, subprocess, sys, threading, time
def sh(c): return subprocess.run(c, shell=True, capture_output=True, text=True).stdout
sh('sysctl -w net.ipv6.conf.default.disable_ipv6=1; ip link set lo up')
socks = {}
libc = __import__('ctypes').CDLL(None, use_errno=True)
home = os.open('/proc/self/ns/net', os.O_RDONLY)
for n in 1, 2, 3:
    sh(f'ip netns add n{n}; ip link add p{n} type veth peer name h{n} netns n{n}; ip link set p{n} up; ip -n n{n} link set h{n} up')
    fd = os.open(f'/run/netns/n{n}', os.O_RDONLY); assert libc.setns(fd, 0) == 0
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x800)); s.bind((f'h{n}', 0)); socks[n] = s
    assert libc.setns(home, 0) == 0
def offer(n, seq):
    u = struct.pack('!HHHH', 67, 68, 12, 0) + struct.pack('!I', seq)
    ip = struct.pack('!BBHHHBBH4s4s', 0x45, 0, 32, 0, 0, 8, 17, 0, bytes([10, 9, 0, n]), b'\xff' * 4)
    c = sum(struct.unpack('!10H', ip)); c = (c >> 16) + (c & 65535); ip = ip[:10] + struct.pack('!H', ~(c + (c >> 16)) & 65535) + ip[12:]
    return b'\xff' * 6 + socks[n].getsockname()[4] + b'\x08\0' + ip + u
got = {1: [], 3: []}
def rx():
    while True:
        f = socks[2].recv(2000)
        if len(f) >= 46 and f[34:36] == b'\0\x43' and f[29] in got: got[f[29]].append((struct.unpack('!I', f[42:46])[0], time.time()))
sent = [0]
def tx():
    while True:
        sent[0] += 1
        for n in 1, 3: socks[n].send(offer(n, sent[0]))
        time.sleep(.002)
open('ow.conf', 'w').write('''/stream/console/add name=test-stdio input=stdin output=stdout
/console/session/add name=test-session stream=test-stdio profile=dumb
/system/log-level severity=debug
/interface/ethernet/add name=e1 adapter=p1
/interface/ethernet/add name=e2 adapter=p2
/interface/ethernet/add name=e3 adapter=p3
/interface/bridge/add name=lan
/interface/bridge/port/add bridge=lan interface=e1
/interface/bridge/port/add bridge=lan interface=e2
/interface/bridge/port/add bridge=lan interface=e3
''')
proc = subprocess.Popen([sys.argv[1], '--interactive', '--config', 'ow.conf'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open('ow.log', 'wb'), env=dict(os.environ, LD_PRELOAD=sys.argv[2]))
out = []
def console():
    while True:
        try: data = os.read(proc.stdout.fileno(), 4096)
        except OSError: return
        if not data: return
        out.append(data.decode(errors='replace'))
for t in console, rx, tx: threading.Thread(target=t, daemon=True).start()
bad = 0
def expect(what, ok):
    global bad
    bad += not ok; print('  ', 'ok  ' if ok else 'FAIL', what)
def ports(br='br-lan'): return sorted(re.findall(r'(p\d)@', '\n'.join(l for l in sh('ip -o link').splitlines() if f'master {br} ' in l)))
def present(br='br-lan'): return f': {br}: ' in sh('ip -o link')
def cpu_port(br='br-lan'):
    index = socket.if_nametoindex(br)
    return any(int(l.split()[4]) == index for l in open('/proc/net/packet').readlines()[1:])
def run(c):
    out.clear(); proc.stdin.write((c + '\n').encode()); proc.stdin.flush(); time.sleep(2)
    text = re.sub(r'\x1b\[[0-9;?]*[A-Za-z]', '', ''.join(out)).replace('\r', '').strip()
    print(c, '\n     console:', text.replace('\n', '\n     ')); return text.replace(c, '')
SETTING = sys.argv[3]
def heard(n, first): return [s for s, _ in got[n] if s > first]
def gaps(l): return max((y - x for x, y in zip(l, l[1:])), default=0) - 1
def value(br): return re.findall(r'\b(true|false)\b', run(f'/interface/bridge/get {br} {SETTING}'))[-1:]
def resumed(limit=10):
    end = time.time() + limit
    while time.time() < end:
        a = sent[0]; time.sleep(.5)
        if all(len(heard(n, a)) > 50 for n in (1, 3)): return True
    return False
def unique(first): return all(len(l) == len(set(l)) for l in (heard(1, first), heard(3, first)))
time.sleep(5)
if proc.poll() is not None:
    print('OpenWatt ended early:', proc.returncode, '\nconsole:', ''.join(out)[-3000:], '\nlog:', open('ow.log', errors='replace').read()[-6000:])
    sys.exit(2)
print(f'start, {SETTING} off'); expect(f'kernel switches {ports()}', ports() == ['p1', 'p2', 'p3'])
expect('CPU port open', cpu_port())
a = sent[0]; time.sleep(1); expect('frames pass', all(len(heard(n, a)) > 100 for n in (1, 3)))
open('/tmp/faildel', 'w').close(); a = sent[0]
text = run(f'/interface/bridge/set lan {SETTING}=true')
expect('delete refused: the setting returns an error', 'still switches' in text)
expect(f'the setting stays off {value("lan")}', value('lan') == ['false'])
expect(f'kernel still switches {ports()}', ports() == ['p1', 'p2', 'p3'] and cpu_port())
l = [heard(n, a) for n in (1, 3)]
expect(f'forwarding unbroken: {len(l[0])} and {len(l[1])} frames, longest gaps {gaps(l[0])} and {gaps(l[1])}', all(len(x) > 100 and gaps(x) == 0 for x in l))
os.remove('/tmp/faildel'); a = sent[0]
text = run(f'/interface/bridge/set lan {SETTING}=true')
expect('delete allowed: no error', 'still switches' not in text)
expect(f'released: {ports()}, br-lan {"present" if present() else "gone"}', ports() == [] and not present())
expect(f'the setting is on {value("lan")}', value('lan') == ['true'])
expect('frames pass again, in software', resumed() and not present())
l = [heard(n, a) for n in (1, 3)]
expect(f'longest gaps {gaps(l[0])} and {gaps(l[1])} frames, none twice', unique(a))
run('/interface/bridge/print'); run('/interface/bridge/port/print')
a = sent[0]
run(f'/interface/bridge/set lan {SETTING}=false')
expect(f'back in the kernel {ports()}', ports() == ['p1', 'p2', 'p3'])
expect(f'CPU port open again, the setting is off {value("lan")}', cpu_port() and value('lan') == ['false'])
expect('frames pass in the kernel', resumed() and unique(a))
open('/tmp/faildel', 'w').close()
run('/interface/bridge/set lan disabled=true')
expect(f'disabled while delete is refused: kernel still holds {ports()}', ports() == ['p1', 'p2', 'p3'] and cpu_port())
run('/interface/bridge/remove lan')
expect(f'then removed: ports {ports()}', ports() == [])
expect('the refused kernel bridge is left behind, with its CPU port closed', present() and not cpu_port())
run(f'/interface/bridge/add name=lan2 {SETTING}=true')
for p in 'bridge-port', 'bridge-port1', 'bridge-port2': run(f'/interface/bridge/port/set {p} bridge=lan2')
expect('the members work in software on a new bridge', resumed() and not ports('br-lan2'))
os.remove('/tmp/faildel')
run(f'/interface/bridge/set lan2 {SETTING}=false')
expect(f'and go back to the kernel {ports("br-lan2")}', ports('br-lan2') == ['p1', 'p2', 'p3'] and cpu_port('br-lan2'))
open('/tmp/faildel', 'w').close()
run('/interface/bridge/remove lan2')
expect(f'removed while running and delete is refused: {ports("br-lan2")}', ports('br-lan2') == [] and present('br-lan2') and not cpu_port('br-lan2'))
print(''.join(l for l in open('ow.log', errors='replace') if 'errno=1' not in l)[-5000:])
expect('OpenWatt still running', proc.poll() is None)
sys.exit(bad != 0)
