ENTRY(_start)

PHDRS
{
    image PT_LOAD FLAGS(7);
}

SECTIONS
{
    . = runtime_load_address;
    .text : { KEEP(*(.text.start)) *(.text .text.* .rodata .rodata.*) KEEP(*(.payload)) . = ALIGN(64); } :image
    image_size = . - runtime_load_address;
    /DISCARD/ : { *(.note*) *(.comment) *(.eh_frame*) }
    .unexpected : { *(.data .data.* .bss .bss.* .got .got.* COMMON) }
}

runtime_base = runtime_load_address + runtime_load_bias;
target_window = runtime_base & ~(2M - 1);
/* Ordinary heap once the runtime starts. */
scratch_base = 0x60000000;

ASSERT(image_size + 1M <= scratch_size, "image does not fit in the scratch window")
ASSERT((runtime_load_address & 0xfff) == 0, "the stub addresses its data by page")
ASSERT(target_window >= 0x40000000 && target_window + window_size <= scratch_base, "the runtime overlaps the scratch window")
ASSERT(SIZEOF(.unexpected) == 0, "the stub cannot relocate writable data")
