"""Measure one C6 libgcc block. Refuse any unexplained incoming dependency."""
from pathlib import Path
from elftools.elf.elffile import ELFFile
from collections import Counter
import os, re, struct, subprocess, sys

out = Path(sys.argv[2]).resolve()
os.chdir(sys.argv[1])
mode = sys.argv[2]
tool = 'riscv32-esp-elf-'
run = subprocess.check_output
mapping = Path('openwatt.map').read_text()
def contents(path):
    with open(path, 'rb') as f:
        return [(s.name, s['sh_addr'], s['sh_size'], s.data() if s['sh_type']!='SHT_NOBITS' else None)
                for s in ELFFile(f).iter_sections() if s['sh_flags'] & 2]

matches = re.findall(r'^([0-9a-f]+) +\w+ +(\w+) +\d+ +.*libgcc.a\(save-restore.o\):\(\.text\)$',mapping,re.M)
assert len(matches)==1,matches
base,size = [int(v,16) for v in matches[0]]
print('helper',hex(base),size)
assert size==104 and not re.search('thunk|veneer',mapping,re.I)
cmd = run(['ninja','-t','commands','openwatt.elf'],text=True).splitlines()[-1]
assert cmd.count(' -o openwatt.elf')==1
subprocess.run(cmd.replace(' -o openwatt.elf',' -Wl,--emit-relocs -o refs.elf'),shell=True,check=True,stdout=subprocess.DEVNULL)
assert contents('refs.elf')==contents('openwatt.elf')
counts = Counter()
with open('refs.elf','rb') as f, (out/'edges.tsv').open('w') as dst:
    elf = ELFFile(f)
    syms = [(s.name,s['st_value']) for s in elf.get_section_by_name('.symtab').iter_symbols()]
    helpers = {n:v for n,v in syms if n.startswith(('__riscv_save_', '__riscv_restore_'))}
    assert len(helpers)==26 and all(base<=v<base+size for v in helpers.values())
    for section in elf.iter_sections():
        if section['sh_type']!='SHT_RELA':continue
        src = elf.get_section(section['sh_info'])
        if not src['sh_flags']&2:continue
        for pc,info,add in struct.iter_unpack('<IIi',section.data()):
            name,value = syms[info>>8]
            if name not in helpers and not base<=value+add<base+size:continue
            if base<=pc<base+size:continue
            print(src.name,hex(pc),info&255,name,hex(value),add,file=dst)
            assert name in helpers and not add and (info&255) in (17,18,19,45),(src.name,hex(pc),name,info&255,add)
            counts[src.name]+=1
print('linked references',counts)
assert counts['.flash.text']>10000
assert any(n==".flash.text" and a<=base and base+size<=a+b for n,a,b,_ in contents("openwatt.elf")) and set(counts)=={'.flash.text'}
print('resident helper references zero')

# Hold all objects fixed and change only the input section order.
xip = Path('xip').resolve()
alt = Path('alternate').resolve()
alt.mkdir(exist_ok=True)
ld = (xip/'sections.ld').read_text()
pair = '*libmain.a:openwatt(.text._D7manager*)\n    *libmain.a:openwatt(.text._D3urt*)'
assert ld.count(pair)==1
(alt/'sections.ld').write_text(ld.replace(pair,'*libmain.a:openwatt(.text._D3urt* .text._D7manager*)'))
assert cmd.count('-L'+str(xip))==1 and cmd.count('openwatt.map')==1
link = cmd.replace('-L'+str(xip),'-L'+str(alt)).replace('openwatt.map','alternate.map').replace(' -o openwatt.elf',' -o alternate.elf')
subprocess.run(link,shell=True,check=True,stdout=subprocess.DEVNULL)
with (out/'ordering.txt').open('w') as dst:
    for f in ['alternate.elf','openwatt.elf']:
        print(f,[(s,hex(a),b) for s,a,b,_ in contents(f) if s in ('.flash.text','.iram0.text','.dram0.bss','.dram0.data')],file=dst)
        print([l for l in run([tool+'nm',f],text=True).splitlines() if l.endswith((' _heap_start',' __riscv_save_0'))],file=dst)
with (out/'alternate.asm').open('w') as dst:
    previous=''
    for line in run([tool+'objdump','-d','alternate.elf'],text=True).splitlines():
        if '<_D3urt' in line and re.match('^[0-9a-f]+:',line):
            print(previous,line,sep=chr(10),file=dst)
        previous=line
