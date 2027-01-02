"""variant.py NAME COMMITS: prepare src for one throwaway test variant."""
import re,subprocess,sys
name,commits=sys.argv[1],sys.argv[2].split()
D='src/router/iface/'
if name.startswith('step'):
    subprocess.check_call(['git','checkout',commits[int(name[4:])],'--','src'])
elif name=='seeds':
    subprocess.check_call([sys.executable,'.github/seeds.py',D+'rdp.d','12000'])
elif name.startswith('compat'):
    s=open(D+'rdp.d').read()
    def cut(a,b):
        global s
        assert s.count(a)==1,a; s=s.replace(a,b)
    if 'O' in name: cut('        if (!_answering)\n            send_control(type_open, now);\n','        send_control(type_open, now);\n')
    if 'R' in name: cut('type == type_data && _phase == Phase.closed','type == type_data')
    open(D+'rdp.d','w').write(s)
    prev=subprocess.check_output(['git','show',commits[0]+':'+D+'rdp.d'],text=True)
    prev=prev[:re.search(r'(?m)^unittest',prev).start()].replace('\nmodule router.iface.rdp;','\nmodule router.iface.rdp_prev;') if '\nmodule router' in prev else prev[:re.search(r'(?m)^unittest',prev).start()].replace('module router.iface.rdp;','module router.iface.rdp_prev;',1)
    pub=lambda s: re.sub(r'(?m)^( *)private:',r'\1public:',s)
    open(D+'rdp_prev.d','w').write(pub(prev))
    s=open(D+'rdp.d').read(); open(D+'rdp.d','w').write(pub(s))
    subprocess.check_call(['cp','.github/compat.d',D+'rdp_compat.d'])
elif name=='ownopen':
    s=open(D+'rdp.d').read(); a='        if (!_answering)\n            send_control(type_open, now);\n'
    assert s.count(a)==1; open(D+'rdp.d','w').write(s.replace(a,'        send_control(type_open, now);\n'))
