ENTRY(_start)

PHDRS
{
    image PT_LOAD FLAGS(7);
}

SECTIONS
{
    . = 0;
    .text : { KEEP(*(.text.start)) *(.text .text.* .rodata .rodata.*) KEEP(*(.payload)) . = ALIGN(32); } :image
    image_size = .;
    /DISCARD/ : { *(.note.GNU-stack) *(.comment) *(.ARM.*) }
    .unexpected : { *(.data .data.* .bss .bss.* .got .got.* COMMON) }
}

ASSERT(image_size + 1M <= scratch_size, "image does not fit in the scratch window")
ASSERT(SIZEOF(.unexpected) == 0, "the stub cannot relocate writable data")
