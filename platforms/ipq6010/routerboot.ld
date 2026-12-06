ENTRY(_start)

/* Match the single load segment used by the IPQ6010 RouterBOOT loader. */
PHDRS
{
    image PT_LOAD FLAGS(7);
}

SECTIONS
{
    . = routerboot_load_address;
    .text : { KEEP(*(.text.start)) *(.text .text.*) } :image
    .rodata : { *(.rodata .rodata.*) } :image
    .probe_stack : { *(.probe_stack) } :image
    /DISCARD/ : { *(.note.GNU-stack) *(.eh_frame*) *(.comment) }
}
