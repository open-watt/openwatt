"""C6 only. Keep the original libgcc member for every resident or uncertain caller."""
import collections, re, struct, subprocess, sys, os
from pathlib import Path
from elftools.elf.elffile import ELFFile

out = Path('evidence').resolve()
os.chdir(sys.argv[1])
run = subprocess.check_output
tool = 'riscv32-esp-elf-'
archive = Path('esp-idf/main/libmain.a')
mapping = Path('openwatt.map').read_text()
cmd = run(['ninja','-t','commands','openwatt.elf'],text=True).splitlines()[-1]
assert cmd.count(' -o openwatt.elf') == 1
# A separate diagnostic link retains relocations. Verify all loaded contents before using its provenance.
subprocess.run(cmd.replace(' -o openwatt.elf',' -Wl,--emit-relocs -o provenance.elf'),shell=True,check=True,stdout=subprocess.DEVNULL)
def contents(path):
    with open(path,'rb') as f:
        return [(s.name,s['sh_addr'],s['sh_size'],s.data() if s['sh_type']!='SHT_NOBITS' else None)
                for s in ELFFile(f).iter_sections() if s['sh_flags'] & 2]
a,b = contents('openwatt.elf'), contents('provenance.elf')
assert a == b, [(x[:3],y[:3]) for x,y in zip(a,b) if x!=y][:6]
print('Identical allocated sections in relocation link')
# Restrict eligibility to uniquely mapped D function sections, with only direct incoming flash calls.
table = {}
ordered = []
for line in mapping.splitlines():
    m = re.fullmatch(r'(42[0-9a-f]{6}) +\w+ +(\w+) +\d+ +esp-idf/main/libmain.a\(openwatt\):\(\.text\.(_D\w+)\)',line)
    if not m: continue
    addr = int(m[1],16)
    name = m[3]
    if addr < 0x4210ed10: ordered.append('.text.'+name)
    if name in table: table[name] = None
    else: table[name] = addr
assert len(ordered)>100
refs = collections.defaultdict(set)
bad = set()
with open('provenance.elf','rb') as f:
    elf = ELFFile(f)
    symbols = elf.get_section_by_name('.symtab')
    syms = [(s.name,s['st_value']) for s in symbols.iter_symbols()]
    byaddr = {v:n for n,v in table.items() if v}
    for s in elf.iter_sections():
        if s['sh_type'] != 'SHT_RELA':continue
        src = elf.get_section(s['sh_info'])
        if not src['sh_flags'] & 2: continue
        assert s['sh_entsize']==12
        for pc,info,addend in struct.iter_unpack('<IIi',s.data()):
            name,value = syms[info>>8]
            dest = byaddr.get(value+addend)
            if name in table and addend: bad.add(name)
            if dest is None: continue
            if src.name!='.flash.text' or (info&255) not in (17,18,19,45) or dest!=name or addend:
                bad.add(dest)
            else: refs[dest].add(pc)
print('Direct flash incoming',len(refs),'uncertain',len(bad))
eligible = set(refs)-bad
assert eligible
(out/'eligible.txt').write_text('\n'.join(sorted(eligible)))
lib = Path(re.search(r'^40811e7c +40811e7c +68 +4 +(.+libgcc.a)\(save-restore.o\)',mapping,re.M)[1])
Path('save.o').write_bytes(run([tool+'ar','p',lib,'save-restore.o']))
subprocess.run([tool+'objcopy','--prefix-symbols=mid_','--rename-section','.text=.mid_helpers','save.o','mid.o'],check=True)
Path('openwatt').write_bytes(run([tool+'ar','p',archive,'openwatt']))
raw = bytearray(Path('openwatt').read_bytes())
with open('openwatt','rb') as f:
    obj = ELFFile(f)
    sym = obj.get_section_by_name('.symtab')
    strings = obj.get_section(sym['sh_link'])
    names = bytearray(strings.data())
    entries = bytearray(sym.data())
    helpers = {}
    for i,item in enumerate(sym.iter_symbols()):
        if re.fullmatch(r'__riscv_(save|restore)_\d+',item.name):
            assert item['st_shndx']=='SHN_UNDEF'
            helpers[i]=len(entries)//16
            entries += struct.pack('<I',len(names))+entries[i*16+4:i*16+16]
            names += ('mid_'+item.name).encode()+b'\0'
    count=0
    for s in obj.iter_sections():
        if s['sh_type']!='SHT_RELA' or not s.name.startswith('.rela.text.'):continue
        if s.name[len('.rela.text.'):] not in eligible:continue
        for i,(pc,info,add) in enumerate(struct.iter_unpack('<IIi',s.data())):
            if info>>8 not in helpers:continue
            assert info&255 in (18,19) and not add
            struct.pack_into('<I',raw,s['sh_offset']+12*i+4,(helpers[info>>8]<<8)|(info&255))
            count+=1
    print('direct helper relocations selected',count)
    assert count
    ext = next(s for s in obj.iter_sections() if s['sh_type']=='SHT_SYMTAB_SHNDX')
    assert ext['sh_link']==obj.get_section_index('.symtab') and ext['sh_size']==sym.num_symbols()*4
    indices = ext.data()+bytes(4*len(helpers))
    for section,data in [(strings,names),(sym,entries),(ext,indices)]:
        raw += bytes(-len(raw)%4)
        header = obj['e_shoff']+obj.get_section_index(section.name)*obj['e_shentsize']
        struct.pack_into('<II',raw,header+16,len(raw),len(data))
        raw += data
Path('openwatt').write_bytes(raw)
subprocess.run([tool+'ar','r',archive,'openwatt','mid.o'],check=True)
ld=Path('esp-idf/esp_system/ld/sections.ld')
# Rebuild the generated script with the modified archive before inserting the placement rule.
subprocess.run(['ninja','-j2',str(ld)],check=True)
script=ld.read_text()
pos=script.index(' *(EXCLUDE_FILE',script.index('.flash.text :'))
ld.write_text(script[:pos]+' *libmain.a:openwatt('+' '.join(ordered)+')\n *(.mid_helpers)\n'+script[pos:])
subprocess.run(['ninja','-j2'],check=True)
assert 'mid___riscv_save_' in Path('openwatt.map').read_text()
