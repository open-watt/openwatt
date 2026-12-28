from pathlib import Path

app = Path('build/gatt_fixture.bin').read_bytes()
cfg = Path('sdkconfig').read_text().splitlines()
assert app[0] == 0xe9 and app[2:4] == bytes([2, 0x20])
assert int.from_bytes(app[12:14], 'little') == 13
assert 0 < len(app) <= 0x1e0000
for key in ['BT_NIMBLE_NVS_PERSIST', 'ESP_PHY_CALIBRATION_AND_DATA_STORAGE',
            'ESP_PHY_INIT_DATA_IN_PARTITION', 'ESP_COREDUMP_ENABLE_TO_FLASH', 'PM_ENABLE', 'BT_LE_SLEEP_ENABLE',
            'BT_NIMBLE_ENABLE_CONN_REATTEMPT']:
    assert 'CONFIG_' + key + '=y' not in cfg, key
for key in ['BT_NIMBLE_ENABLED', 'ESP_CONSOLE_USB_SERIAL_JTAG', 'BT_NIMBLE_GATT_SERVER']:
    assert 'CONFIG_' + key + '=y' in cfg, key
assert 'CONFIG_PARTITION_TABLE_OFFSET=0xc000' in cfg
assert 'CONFIG_BT_NIMBLE_MAX_CONNECTIONS=1' in cfg
for i in range(4):
    assert bytes.fromhex('01001eab570e7a9d0e4c1e5a0%df0e10b' % i) in app
print('App and volatile configuration checks passed', len(app))

import subprocess
symbols = subprocess.check_output(['riscv32-esp-elf-nm', '-C', 'build/gatt_fixture.elf'], text=True)
Path('build/symbols.txt').write_text(symbols)
linked = {line.split()[-1] for line in symbols.splitlines() if line.split()}
for name in ['esp_wifi_init', 'esp_wifi_start', 'nvs_flash_init', 'nvs_flash_init_partition',
             'esp_deep_sleep_start', 'esp_light_sleep_start', 'esp_pm_configure']:
    assert name not in linked, name
print('No Wi-Fi startup, NVS init or sleep entry points')
