# real-use scenarios on the native stack: scen.py <binary> restart|cable|move|two|wrong|soak     light found by setup code, seen through its binding
import os,re,signal,socket,subprocess,sys,time
H=os.path.dirname(os.path.dirname(os.path.abspath(__file__))); BIN,WHAT=sys.argv[1:3]; W='/run/out'; os.makedirs(W+'/conf'); T0=time.time()
def sh(c): subprocess.run(c,shell=True,check=True)
def say(*a): print(f'{time.time()-T0:6.1f}',*a,flush=True)
sh('''ip link set lo up; sysctl -qw net.ipv6.conf.default.accept_dad=0 net.ipv6.conf.all.accept_dad=0
ip netns add dev; ip link add ow1 type veth peer name cl1 netns dev; ip -n dev link set lo up; ip netns exec dev sysctl -qw net.ipv6.conf.cl1.accept_dad=0 net.ipv6.conf.cl1.keep_addr_on_down=1
ip link set ow1 up; ip -n dev link set cl1 up; ip -n dev addr add 10.9.0.1/24 dev cl1; ip -n dev addr add fd00:1::1/64 dev cl1 nodad''')
def start(cmd,log,cwd='/run/mj',**env): return subprocess.Popen(cmd,stdin=subprocess.PIPE,stdout=open(f'{W}/{log}','a'),stderr=subprocess.STDOUT,cwd=cwd,env={**os.environ,'HOME':W,'MATTER_LOG_FORMAT':'plain','MATTER_LOG_LEVEL':'debug',**env})
text=lambda f:open(f'{W}/{f}',errors='replace').read()
def until(what,f,t=30):
    s=time.time()
    while time.time()<s+t:
        if f(): say('ok  ',what,f'({time.time()-s:.1f} s)'); return True
        time.sleep(.1)
    say('FAIL',what,f'(waited {t} s)'); return False
def lamp(n,port,disc): return start(['ip','netns','exec','dev','./node','light2.mjs',f'--storage-path={W}/{n}'],n+'.log',LIGHT_ID=n,LIGHT_PORT=str(port),LIGHT_DISC=str(disc))
code=lambda n:re.search(r'manual pairing code: (\d+)',text(n+'.log'))[1]
def verhoeff(s):
    c=0; p=[1,5,7,6,2,8,3,0,9,4]
    d=lambda a,b:(a+b)%5 if a<5 and b<5 else 5+(a+b-5)%5 if a<5 else 5+(a-5-b)%5 if b<5 else (a-b)%5
    def perm(i,x):
        for _ in range(i%8): x=p[x]
        return x
    for i,x in enumerate(reversed(s+'0')): c=d(c,perm(i,int(x)))
    return next(str(k) for k in range(10) if d(c,k)==0)
def manual(disc,pw): s=f'{disc>>10}{((disc&0x300)<<6)|(pw&0x3fff):05d}{pw>>14:04d}'; return s+verhoeff(s)
class Console:
    def __init__(s): s.c=socket.create_connection(('127.0.0.1',2323),3); s.c.settimeout(.4); s('',1)
    def __call__(s,line,wait=1.2):
        s.c.sendall(line.encode()+b'\r\n'); out=b''; e=time.time()+wait
        while time.time()<e:
            try: out+=s.c.recv(65536)
            except OSError: pass
        t=re.sub(r'\x1b\[[0-9;?]*[A-Za-z]','',out.decode('utf8','replace')); open(W+'/console.log','a').write(f'--- {time.time()-T0:.1f}\n'+t); return t
def value(con,dev): # (online, switch) as the device tree shows them
    t=con('/device/print'); m=re.search(rf'(?m)^{dev}\s*$.*?online\s+(\w+).*?switch\s+(\w+)',t,re.S); return m.groups() if m else None
last=lambda n:(re.findall(r'(?m)^LIGHT (on|off)$',text(n+'.log')) or ['off'])[-1]
def agree(con,n,t=30): return until(f'{n}: OpenWatt shows what the light is',lambda:value(con,n)==('true','true' if last(n)=='on' else 'false'),t)
def press(con,n,p): b=last(n); os.kill(child(p),signal.SIGUSR2); until(f'{n}: toggled at the light',lambda:last(n)!=b,5); return agree(con,n)
def order(con,n,v,t=5): con(f'/element/set element={n}.light.switch value={"true" if v else "false"}',.3); return until(f'{n}: obeys {"on" if v else "off"}',lambda:last(n)==('on' if v else 'off'),t)
def child(p): return p.pid # ip netns exec replaces itself
cap=start(['ip','netns','exec','dev','tcpdump','-U','-i','cl1','-w',f'{W}/wire.pcap','ip6'],'tcpdump.log')
base='/system/log-level severity=debug\n/interface/ethernet/add name=lan1 adapter=ow1\n/protocol/ip/address6/add address=fd00:1::2/64 interface=lan1\n/protocol/ip/address6/add address=fe80::1:2/64 interface=lan1\n/protocol/telnet/server/add name=console port=2323\n/secret/add name=fabric password="an example secret for testing"\n/protocol/mdns/server/add name=local\n/protocol/matter/controller/add name=home secret=fabric interface=lan1\n'
def node(n,c): return f'/protocol/matter/node/add name={n} controller=home code="{c}"\n/binding/matter/add name={n} node={n} device={n}\n'
def openwatt(cfg=None):
    if cfg: open(W+'/ow.conf','w').write(cfg)
    return start([BIN]+(['--config','ow.conf'] if cfg else []),'ow.log',W)
procs=[cap]
try:
    l1=lamp('light1',5540,3840); procs.append(l1)
    if WHAT=='two': l2=lamp('light2',5541,0x212); procs.append(l2); until('light2 ready',lambda:'LIGHT ready' in text('light2.log'))
    if not until('light1 ready',lambda:'LIGHT ready' in text('light1.log')): sys.exit(1)
    if WHAT=='wrong': ow=openwatt(base+node('light1',manual(3840,20202022)))
    else: ow=openwatt(base+node('light1',code('light1'))+(node('light2',code('light2')) if WHAT=='two' else ''))
    procs.append(ow); time.sleep(3)
    if WHAT!='wrong': until('light1 online',lambda:"'light1': online" in text('ow.log'))
    con=Console()
    if WHAT=='wrong':
        time.sleep(20); say('status:',con('/protocol/matter/node/print detail')[-900:]); say('requests at the light',text('light1.log').count('Received pairing request'))
        con('/protocol/matter/node/set light1 code="'+code('light1')+'"'); until('light1 online with the right code',lambda:"node 'light1': online" in text('ow.log'),120); order(con,'light1',1)
    else:
        agree(con,'light1'); order(con,'light1',1); press(con,'light1',l1); press(con,'light1',l1)
    if WHAT=='two': until('light2 online',lambda:"node 'light2': online" in text('ow.log')); agree(con,'light2'); a=last('light1'); order(con,'light2',1); say('light1 left alone',last('light1')==a); press(con,'light2',l2); order(con,'light1',0); order(con,'light1',1); l2.terminate(); l2.wait(); say('light2 switched off at the wall'); until('light2 goes offline',lambda:"node 'light2': offline" in text('ow.log'),150); order(con,'light1',0); order(con,'light1',1)
    if WHAT=='restart':
        say('save:',con('/system/config/save')); ow.send_signal(signal.SIGTERM); 
        try: ow.wait(10)
        except subprocess.TimeoutExpired: say('did not stop on SIGTERM'); ow.kill(); ow.wait()
        say('files',subprocess.run(f'ls {W}/conf; cat {W}/conf/*conf* | grep -a matter',shell=True,capture_output=True,text=True).stdout); n=text('ow.log').count("node 'light1': online"); os.kill(l1.pid,signal.SIGUSR2)
        ow=openwatt(); procs.append(ow); until('light1 online again after OpenWatt restarted',lambda:text('ow.log').count("node 'light1': online")>n,60); con=Console(); agree(con,'light1'); order(con,'light1',0); order(con,'light1',1); press(con,'light1',l1); say('pairings at the light',text('light1.log').count('Received pairing request'))
    if WHAT=='cable':
        for gap in (8,75):
            sh('ip -n dev link set cl1 down'); say(f'cable out for {gap} s'); time.sleep(2); os.kill(l1.pid,signal.SIGUSR2); time.sleep(gap-2); say('shown while out',value(con,'light1')); sh('ip -n dev link set cl1 up; ip -n dev addr show dev cl1 | grep inet6'); say('cable in'); agree(con,'light1',120); order(con,'light1',0); order(con,'light1',1); press(con,'light1',l1)
    if WHAT=='move': # the light changes address while connected, and reports from the new one
        a=re.search(r"found at \[(fe80::[^%]+)",text('ow.log'))[1]; sh(f'ip -n dev addr add fe80::7:7/64 dev cl1 nodad; ip -n dev addr del {a}/64 dev cl1'); say(a,'became fe80::7:7'); time.sleep(1)
        press(con,'light1',l1); order(con,'light1',last('light1')=='off'); agree(con,'light1',120); order(con,'light1',0); order(con,'light1',1)
        say('times offline',text('ow.log').count("node 'light1': offline"))
    if WHAT=='soak':
        for i in range(6): time.sleep(90); press(con,'light1',l1); order(con,'light1',i%2)
        say('times offline',text('ow.log').count("node 'light1': offline"))
    say('openwatt alive',ow.poll() is None); con('/protocol/matter/node/print')
finally:
    for p in procs[::-1]: p.terminate()
    time.sleep(.5); print(re.sub(r'(?m)^.*(console|log-sink|ether|ipv6-address|ble|system:).*\n','',text('ow.log'))[-2500:])
    O=f'{H}/matter-out/scen-'+WHAT; os.makedirs(O,exist_ok=True); sh(f'cp {W}/*.log {W}/*.pcap {W}/ow.conf {O}/')
