/* z80-core - QEMU's mps2-an505 (Cortex-M33), for the tests
 * SPDX-License-Identifier: GPL-3.0-or-later */
MEMORY {
    CODE (rx)  : ORIGIN = 0x10000000, LENGTH = 4M
    RAM  (rwx) : ORIGIN = 0x38000000, LENGTH = 4M
}
ENTRY(reset_handler)
SECTIONS {
    .text : { KEEP(*(.vectors)) *(.text* .time_critical* .rodata*) . = ALIGN(4); } > CODE
    .ARM.exidx : { *(.ARM.exidx* .ARM.extab*) } > CODE
    .init_array : { __init_array_start = .; KEEP(*(.init_array*)) __init_array_end = .;
                    __preinit_array_start = .; __preinit_array_end = .;
                    __fini_array_start = .; __fini_array_end = .; } > CODE
    .data : { __data_start = .; *(.data*) . = ALIGN(4); __data_end = .; } > RAM AT > CODE
    __data_load = LOADADDR(.data);
    .bss (NOLOAD) : { __bss_start__ = .; *(.bss* COMMON) . = ALIGN(8); __bss_end__ = .; end = .; } > RAM
    __stack = ORIGIN(RAM) + LENGTH(RAM);
}
