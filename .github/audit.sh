set -eo pipefail
dest=$1
build=$2
chip=$3
. "$ESP_IDF_PATH/export.sh" >/dev/null
grep '^STAMPED_FLAGS' "$build/../build.stamp" | tr ' ' '\n' | grep -E 'mattr=|^-Oz|merge-functions|^-mabi'
grep -E 'CONFIG_(IDF_TARGET=|COMPILER_USE_LLD|SPIRAM|ESP32P4_SELECTS|SECURE_FLASH_ENC_ENABLED)' "$build/sdkconfig"
for sub in openwatt bootloader/bootloader; do
  ninja -C "$(dirname "$build/$sub")" -t commands "$(basename "$sub").elf" | tail -1 > "$dest/$(basename "$sub").link"
  grep -E '(_heap_start|_heap_end|_bss_end|rom.api.ld|esprv_int_set_type)' "$build/$sub.map" | sed -n '1,25p'
done
echo "SDK $IDF_REF uRT $(git -C third_party/urt rev-parse HEAD)"
find "$build" -name idf_shim.c.obj -print | grep idf_shim

if [[ "$chip" == esp32 || "$chip" == esp32s3 ]]; then
  ! grep -q -- '-fuse-ld=lld' "$dest/openwatt.link" || exit 1
  for sub in openwatt bootloader/bootloader; do
    esptool --chip "$chip" image-info "$build/$sub.bin"
  done
else
  grep '^STAMPED_FLAGS' "$build/../build.stamp" | grep '+relax' >/dev/null
  if [[ "$chip" == esp32p4 || "$MODE" = control ]]; then
    ! grep '^STAMPED_FLAGS'  "$build/../build.stamp" | grep '+save-restore' >/dev/null || exit 1
    ! grep -Eq '__riscv_(save|restore)_' "$dest/symbols.txt" || exit 1
  else
    grep '^STAMPED_FLAGS' "$build/../build.stamp" | grep '+save-restore' >/dev/null
    cp "$build/xip/sections.ld" "$dest/single.ld"
    cp "$build/openwatt.map" "$dest/single.map"
    riscv32-esp-elf-objdump -d "$build/openwatt.elf" > "$dest/single.asm"
    python3 -u .github/edges.py "$build" "$dest"
    bash .github/negative.sh "$chip" "$dest"
  fi
  riscv32-esp-elf-size -A "$build/openwatt.elf" > "$dest/stats"
  wc -c "$build/openwatt.bin" >> "$dest/stats"
  cp "$build/sdkconfig" "$dest/fullconfig"
  sha256sum "$build/sdkconfig" >> "$dest/stats"
  python3 .github/count_relocs.py "bin/$(basename "$(dirname "$build")")/openwatt" on
  python3 .github/check_link.py "$build" lld "$chip"
fi
if [[ "$chip" == esp32p4 ]]; then
  for link in "$dest"/*.link; do
    grep -q 'p4.rom.api.ld' "$link"
    grep -q 'esp32p4.rom.eco0_4.ld' "$link"
  done
  rom="$ESP_IDF_PATH/components/esp_rom/esp32p4/ld/esp32p4.rom.eco0_4.ld"
  echo 'extern void esprv_int_set_type(int,int); void _start(void){ esprv_int_set_type(1,0); }' | riscv32-esp-elf-gcc -x c -c -march=rv32imac -mabi=ilp32 -o "$TMPDIR/probe.o" -
  count=0
  while read -r script; do
    if ld.lld -m elf32lriscv -T "$rom" -T "$script" "$TMPDIR/probe.o" -o "$TMPDIR/probe.elf" 2>"$TMPDIR/error"; then exit 1; fi
    grep -F 'undefined symbol: esprv_int_set_type' "$TMPDIR/error"
    count=$((count+1))
  done < <(find "$build" -name p4.rom.api.ld)
  test "$count" = 2
  git -C "$ESP_IDF_PATH" diff --exit-code HEAD -- components/riscv/ld/rom.api.ld
fi
