ENTRY(_start)

PHDRS
{
    image PT_LOAD FLAGS(7);
}

SECTIONS
{
    . = 0x80c00000;
    .text : { KEEP(*(.text.start)) *(.text .text.* .rodata .rodata.*) KEEP(*(.payload)) . = ALIGN(32); } :image
    image_end = .;
    /DISCARD/ : { *(.note*) *(.comment) *(.eh_frame*) *(.pdr) *(.reginfo) *(.MIPS.*) *(.gnu.attributes) }
    .unexpected : { *(.data .data.* .sdata .sdata.* .bss .bss.* .sbss .sbss.* .got .got.* COMMON) }
}

runtime_base = 0x80001000;
stack_top = 0x81000000;

ASSERT(image_end + 1M <= stack_top, "image does not fit below the stub's stack")
ASSERT(SIZEOF(.unexpected) == 0, "the stub must not need writable data")
