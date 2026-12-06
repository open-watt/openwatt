/*
 * RouterBOOT handoff reference:
 * openwrt/target/linux/qualcommax/image/mikrotik-lzma-loader/src/start.S
 */
    .section .text.start, "ax", %progbits
    .global _start
    .type _start, %function
_start:
    msr daifset, #0xf
    mrs x9, CurrentEL
    cmp x9, #4
    b.eq read_el1
    cmp x9, #8
    b.ne halt
    mrs x10, sctlr_el2
    b handoff
read_el1:
    mrs x10, sctlr_el1
handoff:
    /* RouterBOOT's translation tables cannot be used for our data accesses. */
    tbz x10, #2, disable_translation
    bl clean_data_cache
disable_translation:
    bic x10, x10, #1
    bic x10, x10, #4
    dsb sy
    cmp x9, #4
    b.eq write_el1
    msr sctlr_el2, x10
    b translation_off
write_el1:
    msr sctlr_el1, x10
translation_off:
    isb
    ic iallu
    dsb sy
    isb
    msr spsel, #1
    adr x0, stack_top
    mov sp, x0
    bl probe_main
halt:
    dsb sy
1:
    wfe
    b 1b
    .size _start, . - _start

    /* Cortex-A53 uses the original, non-CCIDX CCSIDR layout. No stack yet. */
    .type clean_data_cache, %function
clean_data_cache:
    mrs x8, csselr_el1
    mrs x0, clidr_el1
    ubfx x1, x0, #24, #3
    mov x2, #0
cache_level:
    cmp x2, x1
    b.hs cache_done
    add x3, x2, x2, lsl #1
    lsr x3, x0, x3
    and x3, x3, #7
    cmp x3, #2
    b.lo next_level
    lsl x3, x2, #1
    msr csselr_el1, x3
    isb
    mrs x4, ccsidr_el1
    and x5, x4, #7
    add x5, x5, #4
    ubfx w6, w4, #3, #10
    clz w7, w6
    ubfx x4, x4, #13, #15
cache_set:
    mov w12, w6
cache_way:
    lsl w11, w12, w7
    lsl x13, x4, x5
    orr x11, x11, x13
    orr x11, x11, x3
    dc cisw, x11
    subs w12, w12, #1
    b.pl cache_way
    subs x4, x4, #1
    b.pl cache_set
next_level:
    add x2, x2, #1
    b cache_level
cache_done:
    msr csselr_el1, x8
    dsb sy
    isb
    ret
    .size clean_data_cache, . - clean_data_cache

    .section .probe_stack, "aw", %progbits
    .balign 16
    /* RouterBOOT copies file bytes only. Keep the stack inside that range. */
    .space 512
stack_top:

    .section .note.GNU-stack,"",%progbits
