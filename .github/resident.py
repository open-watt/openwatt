"""Verify final resident relocation targets against an identical diagnostic link."""
import os, re, struct, sys, subprocess
from pathlib import Path
from elftools.elf.elffile import ELFFile

out = Path('evidence').resolve()
os.chdir(sys.argv[1])
stage = sys.argv[2]
def image(path):
    with open(path,'rb') as f:
        return [(s.name,s['sh_addr'],s['sh_size'],s.data() if s['sh_type']!='SHT_NOBITS' else None)
                for s in ELFFile(f).iter_sections() if s['sh_flags']&2]
cmd = subprocess.check_output(['ninja','-t','commands','openwatt.elf'],text=True).splitlines()[-1]
assert cmd.count(' -o openwatt.elf')==1
subprocess.run(cmd.replace(' -o openwatt.elf',' -Wl,--emit-relocs -o audit.elf'),shell=True,check=True,stdout=subprocess.DEVNULL)
assert image('audit.elf')==image('openwatt.elf')
roots=[]
with open('audit.elf','rb') as f,(out/(stage+'.tsv')).open('w') as log:
    elf=ELFFile(f)
    syms=list(elf.get_section_by_name('.symtab').iter_symbols())
    for s in syms:
        if s['st_info']['type']=='STT_FUNC' and 0x40800000<=s['st_value']<0x40880000 and s.name.startswith(('_D','ow_')):
            roots.append((s['st_value'],s['st_value']+s['st_size'],s.name))
    print('resident functions',len(roots))
    assert len(roots)>=15
    for sec in elf.iter_sections():
        if sec['sh_type']!='SHT_RELA':continue
        src=elf.get_section(sec['sh_info'])
        if not src.name.startswith('.iram'):continue
        for addr,info,add in struct.iter_unpack('<IIi',sec.data()):
            for lo,hi,fn in roots:
                if lo<=addr<hi:
                    t=syms[info>>8]
                    target=t['st_value']+add
                    print(hex(addr),fn,info&255,t.name,hex(target),file=log)
                    assert not 0x42000000<=target<0x43000000 and not t.name.startswith(('__riscv_save_','__riscv_restore_','_d_assert')),(hex(addr),fn,t.name,hex(target))
assert (out/(stage+'.tsv')).stat().st_size>0
