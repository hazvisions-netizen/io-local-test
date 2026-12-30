ENTRY(_start)

MEMORY
{
    ITCM (rwx) : ORIGIN = 0x00100000, LENGTH = 0x10000
    RAM  (rwx) : ORIGIN = 0x20100500, LENGTH = 0x001CFB00
}

/* As io-local: the stack ends below the guard word at 0x202E00F0. */
_stack_top   = 0x202E0000;
_stack_limit = 0x202D0000;

SECTIONS
{
    .header : ALIGN(4) { KEEP(*(.header)) } > FLASH
    .vectors : ALIGN(1024) { __vectors = .; KEEP(*(.vectors)) } > FLASH
    .text : ALIGN(4) { *(.text .text.*) *(.rodata .rodata.*) . = ALIGN(4); } > FLASH

    __siitcm = LOADADDR(.itcm);
    .itcm : ALIGN(4) { __sitcm = .; *(.itcm .itcm.*) . = ALIGN(4); __eitcm = .; } > ITCM AT > FLASH

    __sidata = LOADADDR(.data);
    .data : ALIGN(4) { __sdata = .; *(.data .data.*) . = ALIGN(4); __edata = .; } > RAM AT > FLASH
    .bss (NOLOAD) : ALIGN(4) { __sbss = .; *(.bss .bss.*) . = ALIGN(4); __ebss = .; } > RAM

    /DISCARD/ : { *(.ARM.exidx .ARM.exidx.* .ARM.extab .ARM.extab.* .comment .ARM.attributes) }
}
ASSERT(__ebss <= _stack_limit, "the variables reach the stack")
