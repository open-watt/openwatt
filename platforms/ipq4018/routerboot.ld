ENTRY(_start)

PHDRS
{
    image PT_LOAD FLAGS(7);
}

SECTIONS
{
    . = 0;
    .text : { KEEP(*(.text.start)) *(.text .text.*) } :image
    /DISCARD/ : { *(.note.GNU-stack) *(.comment) *(.ARM.exidx*) *(.ARM.extab*) }
}
