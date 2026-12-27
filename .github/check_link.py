"""Check the packaged application and section layout without uploading firmware."""
from pathlib import Path
import json
import sys
import subprocess
import re
from layout import check, fixtures

fixtures()
from elftools.elf.elffile import ELFFile

build = Path(sys.argv[1])
chip = sys.argv[3]
lld = sys.argv[2].startswith("lld")
config = (build / "sdkconfig").read_text()
assert ("CONFIG_COMPILER_USE_LLD=y" in config) == lld
ninja = subprocess.check_output(["ninja", "-C", str(build), "-t", "commands", "openwatt.elf"], text=True).splitlines()[-1]
print("flags", re.findall(r"-(?:fuse-ld|Wl,)[^ ]+", ninja)[:30])
assert ("-fuse-ld=lld" in ninja) == lld
option = "-Wl,--no-relax" if sys.argv[2].endswith("-base") else "-Wl,--relax"
assert (sys.argv[2] in ("gnu-stock", "gnu-shipping") or option in ninja) and "link_seconds=" in ninja
mapping = (build / "openwatt.map").read_text(errors="replace")
for name in (".fini_array", ".flash.tdata", ".flash.text", ".iram0.text"):
    hits = [line for line in mapping.splitlines() if name in line]
    print(name, len(hits), [line[:160] for line in hits[:2]])
assert ".flash.text" in mapping
with (build / "openwatt.elf").open("rb") as src:
    elf = ELFFile(src)
    assert elf["e_machine"] == "EM_RISCV"
    sections = []
    for section in elf.iter_sections():
        if not section["sh_flags"] & 2 or not section["sh_size"]:
            continue
        start = section["sh_addr"]
        end = start + section["sh_size"]
        print(section.name, hex(start), hex(end), section["sh_type"], section["sh_flags"])
        sections.append((section.name, start, section["sh_size"], section["sh_flags"], section["sh_type"] == "SHT_NOBITS"))
    segments = []
    for segment in elf.iter_segments():
        entry = tuple(segment[k] for k in ("p_type", "p_vaddr", "p_paddr", "p_filesz", "p_memsz"))
        print("segment", entry)
        segments.append(entry)
    page = re.search(r"^CONFIG_MMU_PAGE_SIZE=(\w+)$", config, re.M)
    print("LAYOUT", json.dumps([segments, sections, page[1] if page else None]))
    assert page, "missing MMU page size"
    check(segments, sections, int(page[1], 0), chip)
    symtab = elf.get_section_by_name('.symtab')
    vectors = [s for s in symtab.iter_symbols() if s.name in ('_vector_table', '_mtvt_table', '_vector_table_start')]
    print('vectors', [(s.name, hex(s['st_value']), s['st_size']) for s in vectors])
    assert vectors and all(s['st_value'] % 64 == 0 for s in vectors)
    print('helpers', [s.name for s in symtab.iter_symbols() if s.name.startswith(('__riscv_save_', '__riscv_restore_'))])
    from layout import verify_image
    expected = [(s.name, s["sh_addr"], s.data()) for s in elf.iter_sections()
                if s["sh_flags"] & 2 and s["sh_size"] and s["sh_type"] != "SHT_NOBITS"]
    image = (build / "openwatt.bin").read_bytes()
    verify_image(image, expected, int(page[1], 0), chip)
    import hashlib
    assert image[32+144:32+176] == hashlib.sha256((build / 'openwatt.elf').read_bytes()).digest()
    print('application ELF digest verified')

import subprocess
for filename in ('bootloader/bootloader.bin','openwatt.bin'):
    subprocess.run(['esptool','--chip',chip,'image-info',str(build / filename)],check=True)
boot = (build / 'bootloader/bootloader.bin').read_bytes()
def cfg(key):
    return int(re.search(r'^CONFIG_'+key+r'=(\w+)$', config, re.M)[1],0)
assert 0 < len(boot) <= cfg('PARTITION_TABLE_OFFSET') - cfg('BOOTLOADER_OFFSET_IN_FLASH')
verify_image(boot, [], int(page[1],0), chip)
