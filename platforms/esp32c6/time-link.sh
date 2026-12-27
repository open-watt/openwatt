set -eu
obj=$1
shift
riscv32-esp-elf-ld --version
riscv32-esp-elf-readelf -Wr "$obj" | awk '/R_RISCV_/ { n[$3]++ } END {for(k in n) print k,n[k]}'
riscv32-esp-elf-readelf -Ws "$obj" | awk '/Symbol table/ {print}'
sha256sum "$obj"
for mode in --no-relax --relax; do
    echo "Link $mode"
    rc=0
    /usr/bin/time -v timeout -k 3 75 "$@" -Wl,"$mode",--stats || rc=$?
    echo "$mode exit $rc"
    sha256sum "$obj"
    if [ "$rc" = 0 ]; then
        riscv32-esp-elf-size openwatt.elf
    else
        exit "$rc"
    fi
done
