set -eo pipefail
ow=e01935cfd230061fab644600a48881d93eada873
urt=57bc671f318db32bcd84b7238e0a208481ac3444
test "$(git rev-parse HEAD^^)" = "$ow"
test "$(git -C third_party/urt rev-parse HEAD)" = "$urt"
test "$(git -C third_party/urt rev-parse HEAD^{tree})" = 968401d67c4f038fa6df86e9d081230b1524acd9
git diff --exit-code "$ow" -- src Makefile modules.mk platforms
cd platforms/esp32
# The test links unit tests into one application. No bootloader or partition table is distributed.
cat > bench.csv <<'EOF'
nvs,data,nvs,0x9000,0x6000,
phy_init,data,phy,0xf000,0x1000,
factory,app,factory,0x20000,0x380000,
EOF
cat > sdkconfig.unittest.defaults <<'EOF'
CONFIG_PARTITION_TABLE_CUSTOM_FILENAME="bench.csv"
CONFIG_ESP_MAIN_TASK_STACK_SIZE=49152
CONFIG_ESPTOOLPY_FLASHMODE_DIO=y
CONFIG_ESPTOOLPY_FLASHFREQ_40M=y
CONFIG_ESP_SYSTEM_PANIC_PRINT_HALT=y
CONFIG_ESP_COREDUMP_ENABLE_TO_NONE=y
EOF
cat >> main/CMakeLists.txt <<'EOF'

if(NOT CMAKE_SCRIPT_MODE_FILE)
    target_sources(${COMPONENT_LIB} PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/bench.c")
    target_link_libraries(${COMPONENT_LIB} INTERFACE "-Wl,--wrap=app_main" "-Wl,--wrap=main" "-Wl,--wrap=abort")
endif()
EOF
cat > main/bench.c <<'EOF'
#include <stddef.h>
#include "esp_err.h"
#include "esp_rom_sys.h"
#include "esp_rom_md5.h"
#include "esp_task_wdt.h"

#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

// The unit-test link also retains the uRT MD5 tests. IDF exports prefixed ROM names on ESP32.
_Static_assert(sizeof(md5_context_t) == 88, "uRT MD5Context size");
void MD5Init(md5_context_t *ctx) { esp_rom_md5_init(ctx); }
void MD5Update(md5_context_t *ctx, const void *data, uint32_t len) { esp_rom_md5_update(ctx, data, len); }
void MD5Final(uint8_t *digest, md5_context_t *ctx) { esp_rom_md5_final(digest, ctx); }

__attribute__((noreturn)) void __wrap_abort(void)
{
    esp_rom_printf("Bench halted. Check the module result above.\n");
    esp_task_wdt_delete(NULL);
    for (;;)
        vTaskSuspend(NULL);
}

extern void __real_app_main(void);
void __wrap_app_main(void)
{
    esp_rom_printf("OW_BENCH_ENTRY_57bc671f\n");
    __real_app_main();
}

extern int __real_main(int argc, char **argv);
int __wrap_main(int argc, char **argv)
{
    esp_task_wdt_config_t cfg = { .timeout_ms = 60000, .idle_core_mask = 0, .trigger_panic = true };
    ESP_ERROR_CHECK(esp_task_wdt_reconfigure(&cfg));
    esp_rom_printf("OW_BENCH_WAIT_57bc671f\n");
    vTaskDelay(pdMS_TO_TICKS(10000));
    esp_rom_printf("OW_BENCH_READY_57bc671f\n");
    esp_rom_printf("Matter ESP32 e01935cf + 57bc671f PASE CASE\n");
    char *args[] = { "openwatt_test", "--test-module", "protocol.matter.test_device", NULL };
    return __real_main(3, args);
}
EOF
cd ../..
# The stock unit-test image retains every application module and exceeds classic ESP32 DRAM.
# Link the unchanged Matter test and its imports. Only secure_zero is needed from the manager.
mkdir -p bench/manager
{
    echo 'module manager.secret;'
    echo 'nothrow @nogc:'
    sed -n '/^void secure_zero(ubyte\[\] buffer)$/,/^}/p' src/manager/secret.d
} > bench/manager/secret.d
grep -q volatileStore bench/manager/secret.d
make esp-idf-build SOURCES='$(sort $(URT_SOURCES)) bench/manager/secret.d $(addprefix src/protocol/matter/,case_.d channel.d fabric.d im.d pase.d test_device.d tlv.d)' ESPRESSIF_LLC="$ESP_IDF_LLC" PLATFORM=esp32 CONFIG=unittest MODULES='matter ble' PRESERVE_NVS=1 COREDUMP=0
. "$HOME/.espressif/v6.1/esp-idf/export.sh" >/dev/null
out=obj/esp32_unittest/esp-idf
mkdir -p handoff
cp "$out/openwatt.bin" handoff/
test "$(stat -c%s handoff/openwatt.bin)" -le $((0x380000))
cat "$out/flasher_args.json"
grep -E '^CONFIG_(ESP_CONSOLE_UART|ESP_MAIN_TASK|ESP_COREDUMP|ESP_SYSTEM_PANIC|PARTITION_TABLE|ESPTOOLPY_FLASH)' "$out/sdkconfig"
xtensa-esp-elf-nm "$out/openwatt.elf" > symbols.txt
grep -q ' __wrap_abort$' symbols.txt
grep -q ' __wrap_main$' symbols.txt
grep -q ' __wrap_app_main$' symbols.txt
grep -E ' (__wrap_(app_main|main|abort)|app_main|esp_rom_printf|esp_rom_uart_putc)$' symbols.txt > handoff/paths.txt
grep -E '^CONFIG_(ESP_CONSOLE_|ESP32_XTAL|XTAL_|ESP_DEFAULT_CPU_FREQ|ESP_SYSTEM_PANIC_|BOOTLOADER_LOG_LEVEL|LOG_DEFAULT_LEVEL)' "$out/sdkconfig" > handoff/console.txt
grep -qx 'CONFIG_ESP_CONSOLE_UART_NUM=0' handoff/console.txt
grep -qx 'CONFIG_ESP_CONSOLE_UART_BAUDRATE=115200' handoff/console.txt
xtensa-esp-elf-objdump -d "$out/openwatt.elf" | awk '/^[[:xdigit:]]+ <.*>:/ {keep = /<__wrap_(app_main|main|abort)>:/} keep || /call.*<__wrap_app_main>/' > handoff/wrappers.txt
grep -E 'psa_(raw_key_agreement|sign_hash|verify_hash)|mbedtls_(ecdh|ecdsa|ecp_mul)' symbols.txt > handoff/crypto-symbols.txt || true
grep -E '^CONFIG_MBEDTLS_.*(ECDSA|ECDH|SECP256R1)' "$out/sdkconfig" > handoff/crypto-options.txt || true
grep 'sha256_transform' symbols.txt > handoff/software-sha.txt
grep -q 'test_device' symbols.txt
grep -qx 'CONFIG_ESP_CONSOLE_UART_DEFAULT=y' "$out/sdkconfig"
grep -qx 'CONFIG_ESP_MAIN_TASK_STACK_SIZE=49152' "$out/sdkconfig"
grep -qx 'CONFIG_ESP_COREDUMP_ENABLE_TO_NONE=y' "$out/sdkconfig"
grep -qx 'CONFIG_ESP_SYSTEM_PANIC_PRINT_HALT=y' "$out/sdkconfig"
grep -qx 'CONFIG_PARTITION_TABLE_OFFSET=0x8000' "$out/sdkconfig"
grep -qx 'CONFIG_PARTITION_TABLE_CUSTOM_FILENAME="bench.csv"' "$out/sdkconfig"
grep -E '^CONFIG_(ESP_CONSOLE_UART_DEFAULT|ESP_MAIN_TASK_STACK_SIZE|ESP_COREDUMP_ENABLE_TO_NONE|ESP_SYSTEM_PANIC_PRINT_HALT|PARTITION_TABLE_OFFSET|PARTITION_TABLE_CUSTOM_FILENAME|ESPTOOLPY_FLASHMODE|ESPTOOLPY_FLASHFREQ|ESPTOOLPY_FLASHSIZE)=' "$out/sdkconfig" > handoff/settings.txt
python "$IDF_PATH/components/partition_table/gen_esp32part.py" "$out/partition_table/partition-table.bin" handoff/layout.csv
python - "$out" <<'PY'
import csv,json,sys,pathlib
p=pathlib.Path(sys.argv[1])
f=json.loads((p/'flasher_args.json').read_text())
s=f['flash_settings']
assert (s['flash_mode'],s['flash_freq'],s['flash_size'])==('dio','40m','4MB'),s
assert any(int(k,0)==0x8000 and v.endswith('partition-table.bin') for k,v in f['flash_files'].items())
def size(x):
    return int(x[:-1],0)*dict(K=1024,M=1048576)[x[-1]] if x[-1] in 'KM' else int(x,0)
rows={r[0]:(r[1],r[2],size(r[3]),size(r[4])) for r in csv.reader(open('handoff/layout.csv'),skipinitialspace=True) if r and not r[0].startswith('#')}
assert rows['factory']==('app','factory',0x20000,0x380000),rows
print(s,rows)
import struct
app = (p/'openwatt.bin').read_bytes()
at = 24
markers = [b'OW_BENCH_ENTRY_57bc671f', b'OW_BENCH_WAIT_57bc671f', b'OW_BENCH_READY_57bc671f',
           b'Matter ESP32 e01935cf + 57bc671f PASE CASE', b'Bench halted. Check the module result above.']
with open('handoff/markers.txt','w') as f:
    for _ in range(app[1]):
        addr,length = struct.unpack_from('<II',app,at)
        at += 8
        for m in markers:
            pos = app.find(m,at,at+length)
            if pos >= 0:
                print(m.decode(),hex(pos),hex(addr+pos-at),file=f)
        at += length
for m in markers:
    assert app.count(m)==1
assert len(open('handoff/markers.txt').readlines())==len(markers)
PY
esptool --chip esp32 image-info handoff/openwatt.bin > handoff/image.txt
{
    echo "OpenWatt $ow uRT $urt bench $(git rev-parse HEAD)"
    echo "ESP32 reference 4MB DIO 40MHz. App only. Reference factory offset 0x20000. Live layout unverified."
    grep -E '^CONFIG_ESP_CONSOLE_UART_(NUM|BAUDRATE)=' handoff/console.txt
    sha256sum "$out/openwatt.elf" "$out/openwatt.map" "$out/sdkconfig"
    echo "IDF $(git -C "$IDF_PATH" rev-parse HEAD)"
    ldc2 --version | sed -n '1,3p'
    stat -c '%s bytes' handoff/openwatt.bin
} > handoff/build.txt
(cd handoff && sha256sum openwatt.bin layout.csv *.txt | tee SHA256SUMS)
