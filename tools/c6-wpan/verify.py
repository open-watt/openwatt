from pathlib import Path
import subprocess

app = Path('build/wpan_fixture.bin').read_bytes()
cfg = Path('sdkconfig').read_text().splitlines()
assert app[0] == 0xe9 and app[2:4] == bytes([2, 0x20])
assert int.from_bytes(app[12:14], 'little') == 13
assert 0 < len(app) <= 0x1e0000
for key in ['ESP_PHY_CALIBRATION_AND_DATA_STORAGE', 'ESP_PHY_INIT_DATA_IN_PARTITION', 'ESP_COREDUMP_ENABLE_TO_FLASH', 'PM_ENABLE', 'BT_ENABLED']:
    assert 'CONFIG_' + key + '=y' not in cfg, key
for key in ['IEEE802154_ENABLED', 'ESP_CONSOLE_USB_SERIAL_JTAG']:
    assert 'CONFIG_' + key + '=y' in cfg, key
assert 'CONFIG_PARTITION_TABLE_OFFSET=0xc000' in cfg
linked = {l.split()[-1] for l in subprocess.check_output(['riscv32-esp-elf-nm', 'build/wpan_fixture.elf'], text=True).splitlines() if l.split()}
for name in ['esp_wifi_init', 'nvs_flash_init', 'nvs_flash_init_partition', 'esp_deep_sleep_start', 'esp_pm_configure']:
    assert name not in linked, name
print('App checks passed', len(app))
