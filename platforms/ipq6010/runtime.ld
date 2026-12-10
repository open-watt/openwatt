ENTRY(_start)
PHDRS { image PT_LOAD FLAGS(7); }
SECTIONS
{
    . = runtime_load_address;
    .text : {
        _text_start = .;
        KEEP(*(.text.start))
        *(.text.vectors) *(.text .text.*)
    } :image
    .rodata : {
        *(.rodata .rodata.*)
        . = ALIGN(8);
        routerboot_hard_config = .;
        QUAD(runtime_readonly_block + routerboot_hard_config_offset)
        QUAD(routerboot_hard_config_size)
    } :image
    .data : { *(.data .data.*) *(.got .got.*) } :image
    .tcb : ALIGN(16) { __tls_tcb = .; QUAD(0); QUAD(0); } :image
    .tdata : { *(.tdata .tdata.*) } :image
    .tbss : { *(.tbss .tbss.*) } :image
    . = ADDR(.tbss) + SIZEOF(.tbss);
    .bss : { *(.bss .bss.*) *(COMMON) } :image
    .probe_stack : { KEEP(*(.probe_stack)) } :image
    .arena : {
        . = ALIGN(4096);
        _translation_tables = .;
        /* L1, two L2s, two image boundaries at each alias, one firmware boundary. */
        . += 8 * 4096;
        _stack_low = .;
        . += 64K;
        _stack_top = .;
        /* Keep the zero-initialized state inside the file-backed segment. */
        BYTE(0)
        _image_end = .;
    } :image
    .persist (runtime_load_address - 4K) (NOLOAD) : {
        _persist_start = .;
        *(.persist .persist.*)
        _persist_end = .;
    } :NONE
    __reset_record = runtime_load_address - 16;
    /* IPQ6018 default DDR profile: bootloader, SBL, TZ, SMEM, Q6 and dump areas. */
    __firmware_start = 0x4a100000;
    __firmware_end = 0x50200000;
    __heap_start = __firmware_end;
    __heap_end = 0x40000000 + ddr_size;
    __low_ram_start = 0x41000000; /* NSS occupies the first 16 MiB of DDR. */
    __low_ram_end = runtime_load_address + runtime_load_bias - 4K;
    __image_ram_start = ALIGN(_image_end + runtime_load_bias, 4096);
    __image_ram_end = runtime_readonly_block;
    __snapshot_ram_start = runtime_readonly_block + 2M;
    __snapshot_ram_end = __firmware_start;
    ASSERT(__low_ram_end >= __low_ram_start && __image_ram_end >= __image_ram_start &&
           __snapshot_ram_end > __snapshot_ram_start && __heap_end > __heap_start,
           "Invalid board DDR reservations")
    /DISCARD/ : { *(.note*) *(.eh_frame*) *(.comment) }
}

ASSERT(_persist_end <= __reset_record, "IPQ6010 @persist overflows the page below the runtime")

ASSERT((runtime_load_address & 0xfff) == 0 && _text_start == runtime_load_address,
       "Runtime load address must match the page-aligned image start")
ASSERT(_image_end <= 0x40000000, "Runtime link image exceeds the lower GiB")
ASSERT((runtime_load_bias & 0x1fffff) == 0 &&
       runtime_load_bias < 0x80000000 &&
       (runtime_load_bias == 0 ||
        (runtime_load_address + runtime_load_bias >= 0x40000000 &&
         _image_end + runtime_load_bias <= 0x80000000)),
       "Runtime relocation must keep the full image in the upper GiB")
ASSERT(runtime_readonly_block == 0 ||
       ((runtime_readonly_block & 0x1fffff) == 0 &&
        runtime_readonly_block >= 0x40000000 && runtime_readonly_block < 0x80000000 &&
        (runtime_readonly_block + 0x200000 <= runtime_load_address + runtime_load_bias ||
         runtime_readonly_block >= _image_end + runtime_load_bias)),
       "Runtime read-only block must be aligned and outside the image")
ASSERT(routerboot_hard_config_size == 0 ||
       (runtime_readonly_block != 0 && routerboot_hard_config_size >= 4 &&
        routerboot_hard_config_offset < 0x200000 &&
        routerboot_hard_config_size <= 0x200000 - routerboot_hard_config_offset),
       "RouterBOOT hard-config does not fit in the read-only block")
