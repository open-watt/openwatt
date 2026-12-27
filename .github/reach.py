import subprocess,re,sys,struct
from collections import defaultdict
from elftools.elf.elffile import ELFFile
from pathlib import Path
root=Path(sys.argv[1])
app=root/'openwatt.elf'
parents=defaultdict(set)
names={}
with app.open('rb') as f:
    elf=ELFFile(f)
    for s in elf.get_section_by_name('.symtab').iter_symbols():
        if s['st_size'] and s.name:
            names[s['st_value']]=s.name
    for sec in elf.iter_sections():
        if sec.name.endswith('init_array'):
            for (addr,) in struct.iter_unpack('<I',sec.data()):
                print('INIT',sec.name,hex(addr),names.get(addr,'?'))
    for sec in elf.iter_sections():
        if not sec['sh_flags'] & 2 or sec['sh_flags'] & 4 or sec['sh_type']=='SHT_NOBITS':continue
        for i in range(0,sec['sh_size']-3,4):
            if i==0:data=sec.data()
            target=names.get(struct.unpack_from('<I',data,i)[0])
            if target and ('arc4random' in target or 'random_device' in target or target in ('raise','signal')):
                print('PTR',sec.name,hex(sec['sh_addr']+i),target)
cur=''
for line in subprocess.check_output(['riscv32-esp-elf-objdump','-d',str(app)],text=True).splitlines():
    m=re.match(r'^\w+ <([^>]+)>:',line)
    if m:cur=m[1]
    elif cur:
        for t in re.findall(r'<([^>+]+)(?:\+[^>]*)?>',line):
            if cur!=t:parents[t].add(cur)
todo=['arc4random','_arc4random_data','_sig_func','raise','signal','__wrap___cxa_allocate_exception']
seen=set()
for n in todo:
    if n in seen or len(seen)>65:continue
    seen.add(n)
    print('CALLERS',n[:135],','.join(sorted(parents[n]))[:330])
    if len(parents[n])<8:todo.extend(sorted(parents[n]))
for line in (root/'openwatt.map').read_text().splitlines():
    if re.search('random_device|_GLOBAL__sub_I_|libc_signal|libc_stdlib_abort',line):
        print('ORIGIN',line.strip()[-175:])
