    .syntax unified
    .arm

    .global scratch_size
    .equ scratch_size, 0x1000000

    .section .text.start, "ax", %progbits
    .global _start
    .type _start, %function
    /* The image runs wherever RouterBOOT put it, so it moves itself clear of the runtime before unpacking it. */
_start:
    cpsid aif
    mrs r0, cpsr
    and r0, r0, #0x1f
    cmp r0, #0x1a
    bne 1f
    mov r0, #0
    mov r1, #0
    mcrr p15, 4, r0, r1, c14       /* No virtual timer offset or traps once Hyp mode is left. */
    mcr p15, 4, r0, c1, c1, 0
    adr r0, 1f
    msr elr_hyp, r0
    mov r0, #0x1d3
    msr spsr_cxsf, r0
    eret
1:
    adr r0, _start
    ldr r1, =image_size
    ldr r3, =runtime_end
    sub r2, r3, #scratch_size
    add r4, r0, r1
    cmp r4, r2
    bls relocate
    cmp r0, r3
    bhs relocate
    /* An image inside the last window cannot reach the one two below it. */
    sub r2, r2, #(2 * scratch_size)
relocate:
    mov r3, r2
    add r5, r2, r1
1:
    ldr r6, [r0], #4
    str r6, [r3], #4
    cmp r3, r5
    blo 1b
    mov r0, r2
    mov r1, r5
    bl sync_code
    ldr r3, =unpack
    add pc, r2, r3

unpack:
    /* With DDR uncached, unpacking takes seconds and the board resets before it is done. */
    ldr r3, =0x70000005            /* TEX remap, access flag, Thumb exceptions, C and M */
    mrc p15, 0, r0, c1, c0, 0
    bic r0, r0, r3
    mcr p15, 0, r0, c1, c0, 0
    isb
    add r5, r2, #scratch_size
    sub r5, r5, #0x4000
    mov r0, r5
    add r1, r5, #0x4000
1:
    mcr p15, 0, r0, c7, c14, 1     /* A line the bootloader left behind must not cover the table. */
    add r0, r0, #32
    cmp r0, r1
    blo 1b
    dsb sy
    mov r0, r5
    mov r1, #0
    ldr r6, =runtime_end
    ldr r3, =0x1140e               /* 1 MiB section, read-write, write-back */
2:
    lsl r4, r1, #20
    orr r4, r4, r3
    cmp r1, #0x800
    movlo r4, #0
    cmp r4, r6
    movhs r4, #0
    str r4, [r0], #4
    add r1, r1, #1
    cmp r1, #0x1000
    blo 2b
    dsb sy
    mov r0, #0
    mcr p15, 0, r0, c2, c0, 2      /* short descriptors, TTBR0 only */
    mcr p15, 0, r5, c2, c0, 0
    mcr p15, 0, r0, c8, c7, 0
    mcr p15, 0, r0, c7, c5, 6
    mov r0, #1
    mcr p15, 0, r0, c3, c0, 0      /* domain zero client */
    mrc p15, 0, r0, c1, c0, 1
    orr r0, r0, #0x40              /* The Cortex-A7 only caches data with SMP set. */
    mcr p15, 0, r0, c1, c0, 1
    dsb sy
    isb
    mrc p15, 0, r0, c1, c0, 0
    ldr r3, =0x1805                /* I, Z, C and M */
    orr r0, r0, r3
    mcr p15, 0, r0, c1, c0, 0
    isb
    mov sp, r5
    ldr r4, =payload
    add r4, r4, r2
    ldr r5, [r4], #4
    ldr r6, =runtime_base
    add r5, r5, r6
    ldr r3, =image_size
    add r3, r3, r2
    push {r3, r4}                  /* The tables follow the image. */
    mov r0, r6
    mov r1, r2
    ldr r3, =payload_end
    add r3, r3, r2
    mov r2, r4
    bl inflate
    cmp r0, r5
    bne halt
    mov r1, r0
    mov r0, r6
    bl sync_code
    bx r6                          /* The runtime turns translation off and cleans the caches itself. */

halt:
    wfe
    b halt

    /* Write back and drop cached copies of [r0, r1), then drop stale instructions. */
sync_code:
    mcr p15, 0, r0, c7, c14, 1
    add r0, r0, #32
    cmp r0, r1
    blo sync_code
    dsb sy
    mcr p15, 0, r0, c7, c5, 0
    dsb sy
    isb
    bx lr
    .size _start, . - _start
    .ltorg

    .section .payload, "a", %progbits
    .balign 4
payload:
    .incbin PAYLOAD
payload_end:
    .section .note.GNU-stack, "", %progbits
