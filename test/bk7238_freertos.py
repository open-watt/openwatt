"""Check that the serial XH-WB3S boots from one packed .data/.tdata image."""

import subprocess
import tempfile
import zlib
from pathlib import Path


def check(native):
    suffix = '_freertos' if native else ''
    root = Path(f'bin/bk7238{suffix}_xh-wb3s_release')
    elf = root / 'openwatt'
    raw = (root / 'fw.bin').read_bytes()
    rows = subprocess.check_output(['arm-none-eabi-nm', '--defined-only', elf], text=True)
    sym = {f[2]: int(f[0], 16) for line in rows.splitlines() if len(f := line.split()) == 3}
    for name in ('bk_port_irq', 'bk_start_tick', 'vPortYieldProcessor', 'vTaskStartScheduler'):
        assert (name in sym) == native, name
    base = sym['_image_start']
    assert raw[256:264] == b'BK7238\0\0'
    assert len(raw) <= sym['_image_limit'] - base
    assert raw[sym['_ram_image_deflated'] - base] == 1
    start = sym['_ram_image_load']
    data = zlib.decompress(raw[start - base:], -15)
    assert len(data) == sym['_ram_image_end'] - sym['_ram_image_start']
    assert len(raw) - (start - base) <= sym['_image_limit'] - start
    with tempfile.TemporaryDirectory() as tmp:
        for name in ('data', 'tdata'):
            section = Path(tmp) / name
            subprocess.run(['arm-none-eabi-objcopy', '-O', 'binary', '-j', '.' + name,
                            elf, section], check=True)
            first = sym['_' + name + '_start'] - sym['_ram_image_start']
            last = sym['_' + name + '_end'] - sym['_ram_image_start']
            assert data[first:last] == section.read_bytes(), name
    assert sym['_data_end'] <= sym['_tdata_start'] <= sym['_ram_image_end']
    assert sym['_ram_image_end'] <= sym['_bootstrap_zero_start'] == sym['_tbss_start']
    assert sym['_tbss_start'] < sym['_tbss_end'] <= sym['_bss_start']
    assert sym['_bss_start'] <= sym['_bss_end'] <= sym['_persist_start']
    assert (sym['_bootstrap_zero_start'] | sym['_bss_end']) % 4 == 0
    heap = sym['__heap_end'] - sym['__heap_start']
    tls = sym['_tbss_end'] - sym['_tls_base']
    if native:
        assert tls <= sym['__urt_task_tls_capacity']
    print(f'{root.name}: {len(raw)} packed bytes, {heap} heap bytes, {tls} TLS bytes')


check(False)
check(True)
