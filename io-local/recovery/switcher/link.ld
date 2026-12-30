/* Entered at its first byte, from the word at 0x10190064 (0x10A98001). */
ENTRY(_start)

MEMORY
{
    FLASH (rx)  : ORIGIN = 0x10A98000, LENGTH = 0x2000
    ITCM  (rwx) : ORIGIN = 0x00100000, LENGTH = 0x1000
}

SECTIONS
{
    .text 0x10A98000 : ALIGN(4)
    {
        KEEP(*(.start))
        *(.text .text.*)
        *(.rodata .rodata.*)
        . = ALIGN(4);
    } > FLASH

    __siitcm = LOADADDR(.itcm);
    .itcm : ALIGN(4)
    {
        __sitcm = .;
        *(.itcm .itcm.*)
        . = ALIGN(4);
        __eitcm = .;
    } > ITCM AT > FLASH

    /* No variables: nothing would set them up. */
    .none (NOLOAD) : { *(.data .data.* .bss .bss.*) } > ITCM
    ASSERT(SIZEOF(.none) == 0, "the switcher must not have variables")

    /DISCARD/ : { *(.ARM.exidx .ARM.exidx.* .ARM.extab .ARM.extab.* .comment .ARM.attributes) }
}
