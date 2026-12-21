ENTRY(_start)
SECTIONS {
  . = 0x40100000;
  .text : { *(.text.boot) *(.text*) }
  . = ALIGN(4096);
  .rodata : { *(.rodata*) }
  .data : { *(.data*) }
  . = ALIGN(16);
  .bss : { __bss_start = .; *(.bss*) *(COMMON) __bss_end = .; }
  . = ALIGN(16);
  . = . + 0x10000;
  __stack_top = .;
}
