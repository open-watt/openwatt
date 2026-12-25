set -euo pipefail

yaffs=$1/direct
out=$2
shift 2
mkdir -p "$out"
flags=(-std=gnu11 -Os -g0 -ffunction-sections -fdata-sections -fno-stack-protector -U_FORTIFY_SOURCE -D_GNU_SOURCE
    -DCONFIG_YAFFS_DEFINES_TYPES -DCONFIG_YAFFS_DIRECT -DCONFIG_YAFFS_PROVIDE_DEFS
    -DY_LOFF_T=off_t -ffile-prefix-map="${yaffs%/direct}"=yaffs -I"$yaffs" -I"$yaffs/..")
sources=(yaffs_allocator yaffs_attribs yaffs_bitmap yaffs_cache yaffs_checkptrw yaffs_ecc
    yaffs_endian yaffs_error yaffsfs yaffs_guts yaffs_hweight yaffs_nameval yaffs_nand
    yaffs_packedtags1 yaffs_packedtags2 yaffs_summary yaffs_tagscompat yaffs_tagsmarshall
    yaffs_verify yaffs_yaffs1 yaffs_yaffs2)
objects=()
for name in "${sources[@]}"; do
    "${CC:-cc}" "${flags[@]}" "$@" -c "$yaffs/$name.c" -o "$out/$name.o"
    objects+=("$out/$name.o")
done
"${CC:-cc}" "${flags[@]}" "$@" -c platforms/routerboot-common/yaffs.c -o "$out/glue.o"
"${AR:-ar}" rcs "$out/libyaffs.a" "${objects[@]}" "$out/glue.o"
