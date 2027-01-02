#!/bin/bash
# Build OpenWatt with uRT before and after the AES key change, and compare the linked symbols.
set -euo pipefail
diag="$RUNNER_TEMP/diag"; mkdir -p "$diag"
if [ -n "${TIMING:-}" ]; then git apply .github/aes/timing.patch; fi
{ echo "openwatt: $(git rev-parse HEAD)"; ldc2 --version | head -1; } > "$diag/revisions.txt"
case $PLATFORM in
  bk7239n) sh third_party/urt/tools/fetch_beken_idk.sh third_party/urt/.bk-idk/bk7239n bk7239n ;;
esac
sed -i '0,/^nothrow @nogc:/s//nothrow @nogc:\npragma(msg, "SIZES node ", __traits(classInstanceSize, MatterNode), " controller ", __traits(classInstanceSize, MatterController), " channel ", Channel.sizeof, " pase ", Pase.sizeof, " case ", Case.sizeof);/' src/protocol/matter/controller.d
for side in base candidate; do
  without=WITHOUT=matter; [ $side = base ] || without=
  rm -rf bin obj
  make -j"$(nproc)" CONFIG=release $MAKE_ARGS $without > "$diag/$side.log" 2>&1 || { tail -80 "$diag/$side.log"; exit 1; }
  ls -l bin/* > "$diag/$side.files"
  : > "$diag/$side.sections"; : > "$diag/$side.symbols"
  case $PLATFORM in esp32*) image=openwatt.elf ;; *) image=openwatt ;; esac
  mapfile -t elfs < <(find bin obj platforms -type f -name $image -newer "$diag/revisions.txt")
  test ${#elfs[@]} -gt 0
  printf '%s\n' "$side" "${elfs[@]}" >> "$diag/revisions.txt"
  n=0
  for elf in "${elfs[@]}"; do
    nm=$(command -v "$TRIPLE-nm" || find ~/.espressif -type f -name "$TRIPLE-nm" -print -quit); objdump=${nm%nm}objdump
    "$objdump" -h "$elf" | awk -v n=$n '$1 ~ /^[0-9]+$/ { $2 = n ":" $2 } { print }' >> "$diag/$side.sections"
    "$nm" -S --size-sort --defined-only "$elf" >> "$diag/$side.symbols"
    "$objdump" -d --no-show-raw-insn "$elf" | awk 'BEGIN { RS = ""; ORS = "\n\n" } /^[0-9a-f]+ <[^>]*(matter)[^>]*>:/' > "$diag/$side.$n.aes.s"
    n=$((n + 1))
  done
  mkdir -p "$RUNNER_TEMP/fw/$side"
  find bin -type f \( -name '*.bin' -o -name '*.uf2' \) -exec cp {} "$RUNNER_TEMP/fw/$side/" \;
done
grep -h "^SIZES" "$diag"/candidate.log | sort -u >> "$diag/revisions.txt" || true
python3 .github/aes/size_diag.py "$diag"
