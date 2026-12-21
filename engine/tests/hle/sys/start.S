/*
 * HLE seam system-mode harness (hle track): boot at EL1 on -M virt, vector table,
 * sync-exception handler, PSCI poweroff.
 */
    .section .text.boot
    .global _start
_start:
    ldr x0, =__stack_top
    mov sp, x0
    ldr x0, =__bss_start
    ldr x1, =__bss_end
1:  cmp x0, x1
    b.hs 2f
    str xzr, [x0], #8
    b 1b
2:  ldr x0, =vectors
    msr vbar_el1, x0
    isb
    bl sys_main
3:  ldr x0, =0x84000008          /* PSCI SYSTEM_OFF */
    hvc #0
    b 3b

    .global psci_off
psci_off:
    ldr x0, =0x84000008
    hvc #0
    b psci_off

    .balign 2048
vectors:
    .balign 0x80; b bad_vector        /* EL1t sync */
    .balign 0x80; b bad_vector
    .balign 0x80; b bad_vector
    .balign 0x80; b bad_vector
    .balign 0x80; b sync_el1h         /* EL1h sync (SPx): guest faults land here */
    .balign 0x80; b bad_vector        /* EL1h irq */
    .balign 0x80; b bad_vector
    .balign 0x80; b bad_vector
    .balign 0x80; b bad_vector        /* lower EL sync */
    .balign 0x80; b bad_vector
    .balign 0x80; b bad_vector
    .balign 0x80; b bad_vector
    .balign 0x80; b bad_vector
    .balign 0x80; b bad_vector
    .balign 0x80; b bad_vector
    .balign 0x80; b bad_vector

sync_el1h:
    mrs x0, esr_el1
    mrs x1, far_el1
    mrs x2, elr_el1
    bl fault_c
1:  wfe
    b 1b

bad_vector:
    mrs x0, esr_el1
    mrs x1, far_el1
    mrs x2, elr_el1
    bl bad_vector_c
2:  wfe
    b 2b
