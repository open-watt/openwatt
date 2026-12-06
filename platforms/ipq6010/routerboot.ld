ENTRY(_start)

/* Match the single load segment used by the IPQ6010 RouterBOOT loader. */
PHDRS
{
    image PT_LOAD FLAGS(7);
}

SECTIONS
{
    . = routerboot_load_address;
    .text : { KEEP(*(.text.start)) *(.text.vectors) *(.text .text.*) } :image
    .rodata : { *(.rodata .rodata.*) } :image
    .data : { *(.data .data.*) } :image
    .bss : { *(.bss .bss.*) *(COMMON) } :image
    /* Occupying file bytes after BSS makes RouterBOOT copy the zero fill. */
    .probe_stack : { KEEP(*(.probe_stack)) } :image
    /DISCARD/ : { *(.note.GNU-stack) *(.eh_frame*) *(.comment) }
}
