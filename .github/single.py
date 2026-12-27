"""Measure one C6 libgcc block. Refuse any unexplained incoming dependency."""
from pathlib import Path
from elftools.elf.elffile import ELFFile
from collections import Counter
import os, re, struct, subprocess, sys

out = Path('evidence').resolve()
os.chdir(sys.argv[1])
mode = sys.argv[2]
tool = 'riscv32-esp-elf-'
run = subprocess.check_output
mapping = Path('openwatt.map').read_text()
def contents(path):
    with open(path, 'rb') as f:
        return [(s.name, s['sh_addr'], s['sh_size'], s.data() if s['sh_type']!='SHT_NOBITS' else None)
                for s in ELFFile(f).iter_sections() if s['sh_flags'] & 2]

if mode == 'lld-single':
    start, size = next((addr,size) for name,addr,size,data in contents('openwatt.elf') if name=='.flash.text')
    order = []
    for line in mapping.splitlines():
        m = re.fullmatch(r'(42[0-9a-f]{6}) +\w+ +\w+ +\d+ +esp-idf/main/libmain.a\(openwatt\):\(\.text\.(\w+)\)',line)
        if m and start <= int(m[1],16) < start+size//2:
            order.append('.text.'+m[2])
    assert len(order)>100
    ld = Path('esp-idf/esp_system/ld/sections.ld')
    script = ld.read_text()
    rule = ' *libgcc.a:save-restore.*(.literal .literal.* .text .text.*)'
    assert script.count(rule)==1 and script.index(rule)<script.index('.flash.text :')
    script = script.replace(rule,'')
    pos = script.index(' *(EXCLUDE_FILE',script.index('.flash.text :'))
    ld.write_text(script[:pos]+' *libmain.a:openwatt('+' '.join(order)+')\n'+rule+'\n'+script[pos:])
    subprocess.run(['ninja','-j2'],check=True)
    mapping = Path('openwatt.map').read_text()
    (out/'single.map').write_text(mapping)
    (out/'single.ld').write_text(ld.read_text())
    (out/'single.asm').write_bytes(run([tool+'objdump','-d','openwatt.elf']))

if mode=='lld':
    assert 'libgcc.a(save-restore.o):(.text)' not in mapping
    sys.exit()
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
if mode=='lld-helper':
    assert counts['.iram0.text']==14 and base<0x42000000
    print('negative control rejects moving the block with 14 resident references')
else:
    assert any(n==".flash.text" and a<=base and base+size<=a+b for n,a,b,_ in contents("openwatt.elf")) and set(counts)=={'.flash.text'}
    print('resident helper references zero')
