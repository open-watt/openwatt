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
/interface/bridge/add name=lan igmp-snooping=true
/interface/bridge/port/add bridge=lan interface=e1 trusted=true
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
    print(c, '\n     console:', re.sub(r'\x1b\[[0-9;?]*[A-Za-z]', '', ''.join(out)).replace('\r', '').strip().replace('\n', '\n     '))
def rogue(first): return [s for s, _ in got[3] if s > first]
def legit(first): return [s for s, _ in got[1] if s > first]
time.sleep(5)
if proc.poll() is not None:
    print('OpenWatt ended early:', proc.returncode, '\nconsole:', ''.join(out)[-3000:], '\nlog:', open('ow.log', errors='replace').read()[-6000:])
    sys.exit(2)
print('start, dhcp-snooping off'); expect(f'kernel switches {ports()}', ports() == ['p1', 'p2', 'p3'])
expect('CPU port open', cpu_port())
a = sent[0]; time.sleep(1); expect(f'untrusted offers pass ({len(rogue(a))})', len(rogue(a)) > 100)
open('/tmp/faildel', 'w').close(); a = sent[0]
run('/interface/bridge/set lan dhcp-snooping=true')
expect(f'delete refused: kernel still switches {ports()}', ports() == ['p1', 'p2', 'p3'])
r, l = rogue(a), legit(a)
expect(f'forwarding unbroken: {len(l)} trusted, {len(r)} untrusted, longest gap {max((y - x for x, y in zip(l, l[1:])), default=0) - 1}', len(l) > 100 and l == list(range(l[0], l[-1] + 1)))
expect('CPU port still open', cpu_port())
run('/interface/bridge/print')
os.remove('/tmp/faildel'); a = sent[0]
run('/interface/bridge/set lan dhcp-snooping=true')
expect(f'released: {ports()}, br-lan {"present" if "br-lan" in sh("ip -o link") else "gone"}', ports() == [] and 'br-lan' not in sh('ip -o link'))
r, l = rogue(a), legit(a); m = max(r, default=a)
expect(f'untrusted offers stop for good at {m - a} of {sent[0] - a}, none missing before', r == list(range(a + 1, m + 1)) and m < sent[0] - 200)
expect(f'trusted offers resume ({len(l)}, {sent[0] - a - len(l)} lost)', len(l) > 400)
run('/interface/bridge/print')
run('/interface/bridge/set lan dhcp-snooping=false')
expect(f'back in the kernel {ports()}', ports() == ['p1', 'p2', 'p3'])
expect('CPU port open again', cpu_port())
open('/tmp/faildel', 'w').close()
run('/interface/bridge/set lan disabled=true')
expect(f'disabled while delete is refused: kernel still holds {ports()}', ports() == ['p1', 'p2', 'p3'] and cpu_port())
run('/interface/bridge/remove lan')
expect(f'then removed: ports {ports()}', ports() == [])
expect('the refused kernel bridge is left behind, with its CPU port closed', present() and not cpu_port())
run('/interface/bridge/add name=lan2 dhcp-snooping=true')
a = sent[0]
for p in 'bridge-port', 'bridge-port1', 'bridge-port2': run(f'/interface/bridge/port/set {p} bridge=lan2')
b = sent[0]; time.sleep(1)
expect(f'the members receive in software again: {len(legit(b))} trusted, {len(rogue(b))} untrusted', len(legit(b)) > 100 and not rogue(b) and not ports('br-lan2'))
os.remove('/tmp/faildel')
run('/interface/bridge/set lan2 dhcp-snooping=false')
expect(f'and go back to the kernel {ports("br-lan2")}', ports('br-lan2') == ['p1', 'p2', 'p3'] and cpu_port('br-lan2'))
open('/tmp/faildel', 'w').close()
run('/interface/bridge/remove lan2')
expect(f'removed while running and delete is refused: {ports("br-lan2")}', ports('br-lan2') == [] and present('br-lan2') and not cpu_port('br-lan2'))
print(''.join(l for l in open('ow.log', errors='replace') if 'errno=1' not in l and 'dropped DHCP' not in l)[-5000:])
expect('OpenWatt still running', proc.poll() is None)
sys.exit(bad != 0)
