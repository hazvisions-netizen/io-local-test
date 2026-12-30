/* io-local's own link-mux-10822.ld; a.ld and b.ld give FLASH, the place of the copy. */


ENTRY(_bes_header_entry)

PROVIDE(io_local_irq_systick = _io_local_default_irq);
PROVIDE(io_local_irq_pin_router = _io_local_default_irq);
PROVIDE(io_local_irq_watchdog = _io_local_watchdog_irq);
PROVIDE(io_local_irq_display = _io_local_default_irq);
PROVIDE(io_local_irq_gpu = _io_local_default_irq);
PROVIDE(io_local_irq_i2c0 = _io_local_default_irq);
PROVIDE(io_local_irq_i2c1 = _io_local_default_irq);
PROVIDE(io_local_irq_i2c2 = _io_local_default_irq);
PROVIDE(io_local_irq_uart0 = _io_local_default_irq);
PROVIDE(io_local_irq_slow_timer1 = _io_local_default_irq);
PROVIDE(io_local_irq_fast_timer1 = _io_local_default_irq);
PROVIDE(io_local_irq_audio_rx = _io_local_default_irq);
PROVIDE(io_local_irq_audio_done = _io_local_default_irq);
PROVIDE(io_local_irq_bt_tx_done = _io_local_default_irq);
PROVIDE(io_local_irq_bt_aux_tx_done = _io_local_default_irq);
PROVIDE(io_local_irq_bt_rx_ready = _io_local_default_irq);

MEMORY
{
    ITCM  (rwx) : ORIGIN = 0x00100000, LENGTH = 0x00100000
    DTCM  (rwx) : ORIGIN = 0x20100500, LENGTH = 0x001DFB00
    PSRAM (rw)  : ORIGIN = 0x1A100000, LENGTH = 0x01500000
}

_stack_top   = 0x202E0000;
_stack_limit = 0x202D0000; /* 64 KiB MSP stack */

SECTIONS
{
    .bes_header : ALIGN(4)
    {
        KEEP(*(.bes_header))
        KEEP(*(.bes_header.*))
    } > FLASH

    .vector_table : ALIGN(1024)
    {
        __vector_table = .;
        KEEP(*(.vector_table))
        KEEP(*(.vector_table.*))
    } > FLASH

    .text : ALIGN(4)
    {
        *(.text .text.*)
        *(.rodata .rodata.*)
        . = ALIGN(4);
    } > FLASH

    .build_info : ALIGN(4)
    {
        __build_info_xip = .;
        KEEP(*(.build_info))
        . = ALIGN(4);
    } > FLASH

    __build_info_uncached = __build_info_xip + 0x20000000;

    .ARM.exidx : ALIGN(4)
    {
        *(.ARM.exidx* .gnu.linkonce.armexidx.*)
    } > FLASH

    . = ALIGN(4);
    __siitcm = LOADADDR(.itcm);

    .itcm : ALIGN(4)
    {
        __sitcm = .;
        *(.itcm .itcm.*)
        . = ALIGN(4);
        __eitcm = .;
    } > ITCM AT > FLASH

    . = ALIGN(4);
    __sidata = LOADADDR(.data);

    .data : ALIGN(4)
    {
        __sdata = .;
        *(.data .data.*)
        . = ALIGN(4);
        __edata = .;
    } > DTCM AT > FLASH

    .bss (NOLOAD) : ALIGN(4)
    {
        __sbss = .;
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(4);
        __ebss = .;
    } > DTCM

    .psram (NOLOAD) : ALIGN(16)
    {
        __spsram = .;
        *(.psram .psram.*)
        . = ALIGN(16);
        __epsram = .;
    } > PSRAM

    /* The words of the log's lines (feature log-codes): in the ELF for tools/log_words.py, and
       not in the image. Where a line's words lie here is its code. */
    .logtext 0 (INFO) :
    {
        KEEP(*(.logtext.id))
        *(.logtext)
    }

    /DISCARD/ :
    {
        *(.ARM.extab*)
        *(.eh_frame*)
    }
}

ASSERT(__ebss <= _stack_limit, "DTCM .bss overlaps 64 KiB MSP stack!");
