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
    adr x0, vectors
    cmp x9, #4
    b.eq vectors_el1
    msr vbar_el2, x0
    b vectors_ready
vectors_el1:
    msr vbar_el1, x0
vectors_ready:
    isb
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

    .section .text.vectors, "ax", %progbits
    .balign 2048
vectors:
    .macro vector target
    b \target
    .balign 128
    .endm
    .rept 4
    vector halt
    .endr
    vector halt
    vector irq_entry
    .rept 10
    vector halt
    .endr

    .type irq_entry, %function
irq_entry:
    /* D follows AAPCS64. Save caller-clobbered registers across the IRQ. */
    stp x0, x1, [sp, #-160]!
    stp x2, x3, [sp, #16]
    stp x4, x5, [sp, #32]
    stp x6, x7, [sp, #48]
    stp x8, x9, [sp, #64]
    stp x10, x11, [sp, #80]
    stp x12, x13, [sp, #96]
    stp x14, x15, [sp, #112]
    stp x16, x17, [sp, #128]
    stp x18, x30, [sp, #144]
    bl ipq6010_irq
    ldp x18, x30, [sp, #144]
    ldp x16, x17, [sp, #128]
    ldp x14, x15, [sp, #112]
    ldp x12, x13, [sp, #96]
    ldp x10, x11, [sp, #80]
    ldp x8, x9, [sp, #64]
    ldp x6, x7, [sp, #48]
    ldp x4, x5, [sp, #32]
    ldp x2, x3, [sp, #16]
    ldp x0, x1, [sp], #160
    eret
    .size irq_entry, . - irq_entry

    .section .probe_stack, "aw", %progbits
    .balign 16
    /* RouterBOOT copies file bytes only. Keep the stack inside that range. */
    .space 2048
stack_top:

    .section .note.GNU-stack,"",%progbits
