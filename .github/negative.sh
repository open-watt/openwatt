set -eo pipefail
chip=${1/esp32/ESP32_}
chip=${chip^^}
dest=$2
cat > "$dest/probe.d" <<'D'
module probe;
import urt.attribute : critical;
extern(C) int next(int) nothrow @nogc;
extern(C) int ordinary(int n) nothrow @nogc { return next(n) + n; }
@critical extern(C) int resident(int n) nothrow @nogc { return next(n) - n; }
D
for case in unsafe safe; do
  flags=()
  if [ "$case" = safe ]; then flags=(-d-version=ESP_XIP_SAVE_RESTORE); fi
  ldc2 -c -Oz -release -mtriple=riscv32-unknown-elf -mattr=+m,+a,+c,+relax,+save-restore -mabi=ilp32 -defaultlib= -Ithird_party/urt/src -Ithird_party/urt/config -d-version=Espressif -d-version="$chip" "${flags[@]}" "$dest/probe.d" -of="$dest/$case.o"
  riscv32-esp-elf-objdump -dr "$dest/$case.o" > "$dest/$case.txt"
  riscv32-esp-elf-objdump -r -j .iram1 "$dest/$case.o" > "$dest/$case.ram"
  grep -q 'next' "$dest/$case.ram"
  grep -q '__riscv_save_' "$dest/$case.txt"
  grep -q '__riscv_restore_' "$dest/$case.txt"
done
grep -q '__riscv_save_' "$dest/unsafe.ram"
grep -q '__riscv_restore_' "$dest/unsafe.ram"
! grep -Eq '__riscv_(save|restore)_' "$dest/safe.ram" || exit 1
rm "$dest/"*.o
echo "rejected unsafe resident control, safe probe retains ordinary helpers"
