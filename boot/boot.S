/*
 * Minimal 16-bit real-mode boot image: prints a greeting to COM1 (serial
 * port 0x3F8) and halts.
 *
 * Build (done automatically by dune):
 *   as --32 -o boot.o boot.S
 *   objcopy -O binary -j .text boot.o boot.bin
 *
 * The .org directive places the code at offset 0x7C00 inside the section,
 * so the resulting binary can be loaded at guest physical address 0 and the
 * vCPU started at 0x7C00 (see Kvm.boot_real).  No 0x55AA signature is
 * needed: KVM has no firmware, we jump straight into the code.
 *
 * KVM delivers every port access to userspace synchronously (KVM_EXIT_IO),
 * so no UART/THRE polling is required here.
 */

    .code16
    .section .text
    .globl  start

    .org    0x7C00
start:
    cld
    xorw  %ax, %ax
    movw  %ax, %ds           /* DS = 0: DS:SI addresses guest physical mem */
    movw  $msg, %si          /* SI = absolute address of the message       */
next:
    lodsb                   /* AL <- DS:SI, SI++                           */
    testb %al, %al
    jz    halted
    movw  $0x3F8, %dx
    outb  %al, %dx           /* COM1 transmit holding register             */
    jmp   next
halted:
    hlt
    jmp   halted

msg:
    .ascii "Hello from OCaml KVM!\r\n"
    .byte 0
