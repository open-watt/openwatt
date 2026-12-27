"""Summarize static storage without emitting object contents."""
from elftools.elf.elffile import ELFFile
from pathlib import Path
import json,sys,hashlib
build=Path(sys.argv[1])
with (build/'openwatt.elf').open('rb') as f:
    elf=ELFFile(f)
    secs=list(elf.iter_sections())
    for i,s in enumerate(secs):
        if s['sh_flags'] & 2:
            print('RAMSEC',i,s.name,hex(s['sh_addr']),s['sh_size'],s['sh_flags'],s['sh_type'])
    for sym in elf.get_section_by_name('.symtab').iter_symbols():
        idx=sym['st_shndx']
        if sym.name in ('_heap_start','_heap_end','_bss_start','_bss_end','_data_start','_data_end','_iram_start','_iram_end','_noinit_end','_dram0_start'):
            print('RAMBOUND',sym.name,hex(sym['st_value']))
        if not isinstance(idx,int) or not sym['st_size'] or not secs[idx].name.startswith(('.dram','.iram0.data','.noinit','.rtc','.flash.rodata_noload')):
            continue
        name=sym.name
        if len(name)>105:
            name=name[:82]+'_'+hashlib.sha256(name.encode()).hexdigest()[:16]
        print('RAMSYM',idx,sym['st_value'],sym['st_size'],name)
for text in (build/'openwatt.map').read_text(errors='replace').splitlines():
    if '*fill*' in text and '0x408' in text:
        print('RAMFILL',text.strip()[:115])
