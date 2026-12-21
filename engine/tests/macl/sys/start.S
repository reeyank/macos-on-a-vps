/* MACL difftest system-mode harness: boot, vectors, case entry/exit. */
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
2:  mov x0, #(3 << 20)
    msr cpacr_el1, x0              /* FP/SIMD at EL0 and EL1 */
    isb
    ldr x0, =vectors
    msr vbar_el1, x0
    isb
    bl sys_main
    /* PSCI SYSTEM_OFF */
3:  ldr x0, =0x84000008
    hvc #0
    b 3b

    .text
/* Save area layout (struct Save in sysrunner.c): x0..x30 at 0, sp at 248, elr 256, spsr 264, esr 272, far 280, kind 288 */
.macro SYNC_STUB kind
    msr tpidr_el1, x0
    ldr x0, =fault_save
    stp x1, x2, [x0, #8]
    mov x2, #\kind
    b sync_common
.endm
.macro IRQ_STUB kind
    msr tpidr_el1, x0
    b irq_common
.endm
.macro BAD_STUB n
    mov x0, #\n
    b bad_vector
.endm

    .balign 2048
vectors:
    .balign 0x80; SYNC_STUB 3         /* EL1t sync (fault in an EL1 case that set SPSel to 0) */
    .balign 0x80; IRQ_STUB 3          /* EL1t irq (same, timer IRQ) */
    .balign 0x80; BAD_STUB 2
    .balign 0x80; BAD_STUB 3
    .balign 0x80; SYNC_STUB 1         /* EL1h sync (fault in an EL1 case) */
    .balign 0x80; IRQ_STUB 1          /* EL1h irq */
    .balign 0x80; BAD_STUB 6
    .balign 0x80; BAD_STUB 7
    .balign 0x80; SYNC_STUB 2         /* EL0 A64 sync (fault, or SVC end-of-case) */
    .balign 0x80; IRQ_STUB 2          /* EL0 A64 irq */
    .balign 0x80; BAD_STUB 10
    .balign 0x80; BAD_STUB 11
    .balign 0x80; BAD_STUB 12
    .balign 0x80; BAD_STUB 13
    .balign 0x80; BAD_STUB 14
    .balign 0x80; BAD_STUB 15

sync_common:
    stp x3, x4, [x0, #24]
    stp x5, x6, [x0, #40]
    stp x7, x8, [x0, #56]
    stp x9, x10, [x0, #72]
    stp x11, x12, [x0, #88]
    stp x13, x14, [x0, #104]
    stp x15, x16, [x0, #120]
    stp x17, x18, [x0, #136]
    stp x19, x20, [x0, #152]
    stp x21, x22, [x0, #168]
    stp x23, x24, [x0, #184]
    stp x25, x26, [x0, #200]
    stp x27, x28, [x0, #216]
    stp x29, x30, [x0, #232]
    mrs x1, tpidr_el1
    str x1, [x0, #0]
    mov x1, sp
    cmp x2, #1                     /* EL1h: the case's SP is the current SP; EL0 / EL1t: SP_EL0 */
    b.eq 1f
    mrs x1, sp_el0
1:  str x1, [x0, #248]
    mrs x1, elr_el1
    str x1, [x0, #256]
    mrs x1, spsr_el1
    str x1, [x0, #264]
    mrs x1, esr_el1
    str x1, [x0, #272]
    mrs x1, far_el1
    str x1, [x0, #280]
    str x2, [x0, #288]
    ldr x1, =__trap_stack_top
    mov sp, x1
    bl case_trap                   /* does not return: ends in dt_recover */
    b .

irq_common:
    ldr x0, =irq_save
    stp x1, x2, [x0, #8]
    stp x3, x4, [x0, #24]
    stp x5, x6, [x0, #40]
    stp x7, x8, [x0, #56]
    stp x9, x10, [x0, #72]
    stp x11, x12, [x0, #88]
    stp x13, x14, [x0, #104]
    stp x15, x16, [x0, #120]
    stp x17, x18, [x0, #136]
    stp x29, x30, [x0, #232]
    mrs x1, tpidr_el1
    str x1, [x0, #0]
    mov x1, sp
    str x1, [x0, #248]
    ldr x1, =__irq_stack_top
    mov sp, x1
    bl irq_handler
    ldr x0, =irq_save
    ldr x1, [x0, #248]
    mov sp, x1
    ldp x29, x30, [x0, #232]
    ldp x17, x18, [x0, #136]
    ldp x15, x16, [x0, #120]
    ldp x13, x14, [x0, #104]
    ldp x11, x12, [x0, #88]
    ldp x9, x10, [x0, #72]
    ldp x7, x8, [x0, #56]
    ldp x5, x6, [x0, #40]
    ldp x3, x4, [x0, #24]
    ldp x1, x2, [x0, #8]
    ldr x0, [x0, #0]
    eret

/* secondary vCPUs (PSCI CPU_ON, x0 = index): own stack, all-bad vectors, sec_main(x0) */
    .global sec_entry
sec_entry:
    ldr x1, =__sec_stack_top
    lsl x2, x0, #14
    sub x1, x1, x2
    mov sp, x1
    ldr x1, =sec_vectors
    msr vbar_el1, x1
    isb
    bl sec_main
1:  wfe
    b 1b

    .balign 2048
sec_vectors:
    .irp n, 0x100,0x101,0x102,0x103,0x104,0x105,0x106,0x107,0x108,0x109,0x10a,0x10b,0x10c,0x10d,0x10e,0x10f
    .balign 0x80; mov x0, #\n; b bad_vector
    .endr

bad_vector:
    ldr x1, =__trap_stack_top
    mov sp, x1
    bl bad_vector_c
    b .

/* int dt_enter(void *state, void *entry, int el0): returns 0 on normal end, 1 after a trap */
    .global dt_enter
dt_enter:
    stp x29, x30, [sp, #-112]!
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    stp x25, x26, [sp, #64]
    stp x27, x28, [sp, #80]
    ldr x3, =dt_saved_sp
    mov x4, sp
    str x4, [x3]
    mov x28, x0
    cbnz x2, 1f
    msr daifclr, #2                /* EL1 case: IRQs on while it runs */
    ret x1
1:  msr elr_el1, x1
    msr spsr_el1, xzr              /* EL0t, DAIF clear */
    eret

    .global dt_return_el1
dt_return_el1:                     /* epilogue of an EL1 case returns here */
    msr daifset, #2
    mov x0, #0
    b dt_restore
    .global dt_recover
dt_recover:                        /* x0 = return value; called from exception context */
dt_restore:
    /* an EL1 case may have changed PSTATE fields the harness depends on (MSR_i_trap at EL1 executes):
     * SPSel back to SP_EL1 before restoring sp, PAN and UAO off (PAN would fault the harness's own
     * accesses to the EL0-accessible state page) */
    .inst 0xd50041bf               /* msr spsel, #1 */
    .inst 0xd500409f               /* msr pan, #0 */
    .inst 0xd500407f               /* msr uao, #0 */
    ldr x3, =dt_saved_sp
    ldr x4, [x3]
    mov sp, x4
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x23, x24, [sp, #48]
    ldp x25, x26, [sp, #64]
    ldp x27, x28, [sp, #80]
    ldp x29, x30, [sp], #112
    ret

    .global read_vregs
read_vregs:                        /* x0 = 512-byte buffer */
    stp q0, q1, [x0, #0]
    stp q2, q3, [x0, #32]
    stp q4, q5, [x0, #64]
    stp q6, q7, [x0, #96]
    stp q8, q9, [x0, #128]
    stp q10, q11, [x0, #160]
    stp q12, q13, [x0, #192]
    stp q14, q15, [x0, #224]
    stp q16, q17, [x0, #256]
    stp q18, q19, [x0, #288]
    stp q20, q21, [x0, #320]
    stp q22, q23, [x0, #352]
    stp q24, q25, [x0, #384]
    stp q26, q27, [x0, #416]
    stp q28, q29, [x0, #448]
    stp q30, q31, [x0, #480]
    ret
