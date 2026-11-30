#!/usr/bin/env bash
set -euo pipefail

# Match the picolibc and compiler-rt sources used for the RB760iGS bring-up.
mkdir -p "$RUNNER_TEMP/mipsel-build"
cd "$RUNNER_TEMP/mipsel-build"
git init -q picolibc
git -C picolibc fetch -q --depth=1 https://github.com/picolibc/picolibc b333b3787ad3cdbdd6a7e32ca623985d4614c05f
git -C picolibc checkout -q FETCH_HEAD
git init -q llvm
git -C llvm remote add origin https://github.com/llvm/llvm-project
git -C llvm sparse-checkout set compiler-rt/lib/builtins
git -C llvm fetch -q --depth=1 --filter=blob:none origin b15daae148e77f1ad2e20990094ddbeb8cc598ac
git -C llvm checkout -q FETCH_HEAD

gcc_include=$("$MIPSEL_GCC" -print-file-name=include)
flags=(-nostdlib -nostdinc -isystem "$gcc_include" -ffreestanding -march=mips32r2 -mtune=1004kc -msoft-float -EL -G0 -fno-pic -mno-abicalls)
cat > cross.txt <<EOF
[binaries]
c = ['$MIPSEL_GCC', $(printf "'%s', " "${flags[@]}")]
ar = '${MIPSEL_GCC%-gcc}-ar'
strip = '${MIPSEL_GCC%-gcc}-strip'
[host_machine]
system = 'none'
cpu_family = 'mips'
cpu = 'mips'
endian = 'little'
[properties]
skip_sanity_check = true
EOF
meson setup build picolibc --cross-file cross.txt --prefix "$MIPSEL_SYSROOT" --libdir lib \
    -Dmultilib=false -Dpicocrt=false -Dsemihost=false -Dtests=false -Dspecsdir=none -Dthread-local-storage=false
ninja -C build install

# Match the generic builtins in the working soft-float archive. The excluded
# files implement hosted runtime services or unsupported floating-point types.
mkdir objects
for src in llvm/compiler-rt/lib/builtins/*.c; do
    name=$(basename "$src" .c)
    case "$name" in
        atomic|atomic_flag_*|clear_cache|emutls|enable_execute_stack|eprintf|gcc_personality_v0|os_version_check|trampoline_setup|*xc3|*xf*|*bf2) continue ;;
    esac
    "$MIPSEL_GCC" "${flags[@]}" -isystem "$MIPSEL_SYSROOT/include" -O2 -fno-builtin -c "$src" -o "objects/$name.o"
done
"${MIPSEL_GCC%-gcc}-ar" rcs "$MIPSEL_SYSROOT/lib/libclang_rt.builtins.a" objects/*.o
