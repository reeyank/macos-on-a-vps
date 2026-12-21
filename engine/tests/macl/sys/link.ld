ENTRY(_start)
SECTIONS {
  . = 0x40080000;
  .text : { *(.text.boot) *(.text*) }
  .rodata : { *(.rodata*) }
  .data : { *(.data*) }
  . = ALIGN(16);
  .bss : { __bss_start = .; *(.bss*) *(COMMON) __bss_end = .; }
  . = ALIGN(16);
  . = . + 0x10000; __stack_top = .;
  . = . + 0x4000; __irq_stack_top = .;
  . = . + 0x4000; __trap_stack_top = .;
  . = . + 0x10000; __sec_stack_top = .;
}
