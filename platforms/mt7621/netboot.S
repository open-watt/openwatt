    .set    noreorder
    .set    mips32r2

    .section .text.start, "ax"
    .global _start
    .type   _start, @function
    /* RouterBOOT loads this image where it is linked, above the runtime, with KSEG0 cached. An image linked at 0x82000000 does not start. */
_start:
    mfc0    $t0, $12
    ins     $t0, $zero, 0, 1        /* IE */
    mtc0    $t0, $12
    ehb
    la      $sp, stack_top - 24
    la      $a0, runtime_base
    la      $a1, _start
    la      $a2, payload + 4
    la      $a3, payload_end
    la      $t0, image_end          /* The tables follow the image. */
    jal     inflate
    sw      $t0, 16($sp)
    la      $t0, payload
    lw      $t0, 0($t0)
    la      $a0, runtime_base
    addu    $a1, $a0, $t0
    bne     $v0, $a1, halt
    nop
1:
    synci   0($a0)
    addiu   $a0, $a0, 32
    sltu    $t0, $a0, $a1
    bnez    $t0, 1b
    nop
    sync
    la      $t0, runtime_entry
    jr.hb   $t0
    nop

halt:
    wait
    b       halt
    nop
    .size   _start, . - _start

    .section .payload, "a"
    .balign 4
payload:
    .incbin PAYLOAD
payload_end:
    .section .note.GNU-stack, "", %progbits
