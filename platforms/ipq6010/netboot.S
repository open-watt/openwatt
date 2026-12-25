    .global window_size, scratch_size
    .equ window_size, 0x1000000
    .equ scratch_size, window_size

    .section .text.start, "ax", %progbits
    .global _start
    .type _start, %function
    /* The image starts where the runtime belongs, so it moves itself to spare DDR before unpacking it. */
_start:
    msr daifset, #0xf
    adr x20, _start
    ldr x21, =image_size
    /* RouterBOOT may hand over with this image still in the data cache. */
    mov x0, x20
    add x1, x20, x21
    bl sync_code
    mrs x19, CurrentEL
    cmp x19, #4
    b.eq 1f
    mrs x0, sctlr_el2
    bic x0, x0, #1                 /* M */
    bic x0, x0, #4                 /* C */
    msr sctlr_el2, x0
    b 2f
1:
    mrs x0, sctlr_el1
    bic x0, x0, #1
    bic x0, x0, #4
    msr sctlr_el1, x0
2:
    isb
    ic iallu
    dsb sy
    isb
    /* Lines the bootloader left behind must not be written back over the copy or the tables. */
    ldr x22, =scratch_base
    mov x23, #scratch_size
    mov x0, x22
    add x1, x22, x23
    bl sync_code
    mov x0, x20
    mov x1, x22
    add x2, x22, x21
3:
    ldp x3, x4, [x0], #16
    stp x3, x4, [x1], #16
    cmp x1, x2
    b.lo 3b
    mov x0, x22
    mov x1, x2
    bl sync_code
    adr x0, unpack
    sub x0, x0, x20
    add x0, x0, x22
    br x0

unpack:
    /* Map only the blocks in use: speculative reads of the firmware's DDR would fault. */
    add x24, x22, x23
    sub x24, x24, #0x2000          /* level 1 table, then level 2 */
    mov x0, x24
    add x1, x24, #0x2000
4:
    stp xzr, xzr, [x0], #16
    cmp x0, x1
    b.lo 4b
    add x0, x24, #0x1000
    orr x1, x0, #3
    str x1, [x24, #8]              /* 0x40000000 */
    ldr x1, =target_window
    bl map_window
    mov x1, x22
    bl map_window
    dsb sy
    mov x1, #0x4400
    movk x1, #0xff, lsl #16
    cmp x19, #4
    b.eq 5f
    msr mair_el2, x1
    ldr x1, =0x80803519
    msr tcr_el2, x1
    msr ttbr0_el2, x24
    isb
    tlbi alle2
    dsb sy
    isb
    mrs x0, sctlr_el2
    bic x0, x0, #0x80000           /* WXN */
    ldr x1, =0x1005                /* I, C and M */
    orr x0, x0, x1
    msr sctlr_el2, x0
    b 6f
5:
    msr mair_el1, x1
    ldr x1, =0x80993519
    msr tcr_el1, x1
    msr ttbr0_el1, x24
    isb
    tlbi vmalle1
    dsb sy
    isb
    mrs x0, sctlr_el1
    bic x0, x0, #0x80000
    ldr x1, =0x1005
    orr x0, x0, x1
    msr sctlr_el1, x0
6:
    isb
    msr spsel, #1
    mov sp, x24
    ldr x20, =runtime_base
    adrp x2, payload
    add x2, x2, :lo12:payload
    ldr w25, [x2], #4
    add x25, x25, x20
    mov x0, x20
    ldr x1, =target_window + window_size
    adrp x3, payload_end
    add x3, x3, :lo12:payload_end
    add x4, x22, x21               /* The tables follow the image. */
    bl inflate
    cmp x0, x25
    b.ne halt
    mov x0, x20
    mov x1, x25
    bl sync_code
    br x20                         /* The runtime turns translation off and cleans the caches itself. */

halt:
    wfe
    b halt

    /* Map the window at x1 as write-back memory in the level 2 table at x0. */
map_window:
    ubfx x2, x1, #21, #9
    add x2, x0, x2, lsl #3
    mov x3, #0x709
    orr x3, x1, x3
    add x4, x2, #(8 * window_size / 0x200000)
7:
    str x3, [x2], #8
    add x3, x3, #0x200000
    cmp x2, x4
    b.lo 7b
    ret

    /* Write back and drop cached copies of [x0, x1), then drop stale instructions. */
sync_code:
    dc civac, x0
    add x0, x0, #64
    cmp x0, x1
    b.lo sync_code
    dsb sy
    ic iallu
    dsb sy
    isb
    ret
    .size _start, . - _start
    .ltorg

    .section .payload, "a", %progbits
    .balign 4
payload:
    .incbin PAYLOAD
payload_end:
    .section .note.GNU-stack, "", %progbits
