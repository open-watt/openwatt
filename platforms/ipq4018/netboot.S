    .syntax unified
    .arm

    .section .text.start, "ax", %progbits
    .global _start
    .type _start, %function
_start:
    cpsid aif
    adr r0, payload
    ldr r1, payload_size
    ldr r2, =runtime_base
    ldr r3, =runtime_scratch       /* Last usable DDR page, reclaimed by the IRQ stack after relocation. */

    /* Copy the relocation routine outside both the source and destination. */
    add r4, r0, r1
    cmp r3, r4
    bhs safe_scratch
    add r4, r3, #4096
    cmp r4, r0
    bhi halt
safe_scratch:
    add r4, r2, r1
    cmp r4, r3
    bhi halt
    adr r4, relocate
    adr r5, relocate_end
    mov r6, r3
1:
    ldr r7, [r4], #4
    str r7, [r6], #4
    cmp r4, r5
    blo 1b
    mov r4, r3
2:
    mcr p15, 0, r4, c7, c10, 1
    add r4, r4, #32
    cmp r4, r6
    blo 2b
    dsb sy
    mcr p15, 0, r4, c7, c5, 0
    dsb sy
    isb
    bx r3

halt:
    wfe
    b halt

    /* This code runs from scratch; its branches stay within the copied block. */
relocate:
    mov r3, r2
    add r4, r0, r1
    add r5, r2, r1
    cmp r2, r0
    bls forward
backward:
    cmp r4, r0
    ldrbhi r6, [r4, #-1]!
    strbhi r6, [r5, #-1]!
    bhi backward
    b sync_image
forward:
    cmp r0, r4
    ldrblo r6, [r0], #1
    strblo r6, [r2], #1
    blo forward
sync_image:
    mov r4, r3
    add r5, r3, r1
3:
    mcr p15, 0, r4, c7, c10, 1
    add r4, r4, #32
    cmp r4, r5
    blo 3b
    dsb sy
    mcr p15, 0, r4, c7, c5, 0
    dsb sy
    isb
    bx r3
relocate_end:
    .size _start, . - _start
payload_size:
    .word payload_end - payload
    .ltorg

    .balign 4
payload:
    .incbin PAYLOAD
payload_end:
    .section .note.GNU-stack, "", %progbits
