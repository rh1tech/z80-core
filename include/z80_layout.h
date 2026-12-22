/*
 * z80-core - layout of z80_t, shared by the C and the assembly cores
 *
 * Copyright (c) 2026 Mikhail Matveev <xtreme@rh1.tech>
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * Preprocessor constants only, as the assembler reads it too.
 * z80.c checks every offset against the C structure at compile time.
 */
#ifndef Z80_LAYOUT_H
#define Z80_LAYOUT_H

#ifdef Z80_CONFIG_H
#include Z80_CONFIG_H
#endif

#define Z80_AT_PC        0
#define Z80_AT_SP        2
#define Z80_AT_WZ        4
#define Z80_AT_IX        6
#define Z80_AT_IY        8
#define Z80_AT_AF        10
#define Z80_AT_BC        12
#define Z80_AT_DE        14
#define Z80_AT_HL        16
#define Z80_AT_AF_ALT    18
#define Z80_AT_BC_ALT    20
#define Z80_AT_DE_ALT    22
#define Z80_AT_HL_ALT    24
#define Z80_AT_I         26
#define Z80_AT_R         27
#define Z80_AT_IM        28
#define Z80_AT_STATE     29
#define Z80_AT_Q         30
#define Z80_AT_IRQ_ONCE  31
#define Z80_AT_IRQ       32

/* Flags (F register) */
#define Z80_CF  0x01
#define Z80_NF  0x02
#define Z80_PF  0x04
#define Z80_XF  0x08
#define Z80_HF  0x10
#define Z80_YF  0x20
#define Z80_ZF  0x40
#define Z80_SF  0x80

/* z80_t.state */
#define Z80_IFF1        0x01    /* maskable interrupts enabled           */
#define Z80_IFF2        0x02    /* what RETN makes of IFF1               */
#define Z80_SHIELD      0x04    /* EI or a prefix: no interrupt before
                                 * the next instruction                  */
#define Z80_HALTED      0x08

/* z80_t.irq */
#define Z80_IRQ_NONE    0x0000
#define Z80_IRQ_LINE    0x0100  /* INT; the low byte is on the data bus  */
#define Z80_IRQ_NMI     0x0200

/* ---- Build configuration (defaults) ----------------------------------- */

/* Extra T-states added to every opcode fetch (M1). The MSX has 1. */
#ifndef Z80_M1_WAIT
#define Z80_M1_WAIT 0
#endif

/*
 * Z80_HOOK_OPCODE: if defined, ED followed by this byte calls z80_hook()
 * instead of doing nothing: a way out of the emulated program, for ROM
 * routines replaced by the host's. Any opcode that is a no-operation will do.
 */

/* 1: a smaller assembly core, a little slower. */
#ifndef Z80_SMALL
#define Z80_SMALL 0
#endif

/* Names of the host's bus functions. */
#ifndef Z80_READ
#define Z80_READ  z80_read
#endif
#ifndef Z80_WRITE
#define Z80_WRITE z80_write
#endif
#ifndef Z80_IN
#define Z80_IN    z80_in
#endif
#ifndef Z80_OUT
#define Z80_OUT   z80_out
#endif
#ifndef Z80_HOOK
#define Z80_HOOK  z80_hook
#endif

/*
 * Z80_PAGE_TABLE: optional name of a host array "uint8_t *table[]" holding
 * one pointer per (1 << Z80_PAGE_SHIFT)-byte page. Opcodes and immediate
 * operands are then read straight from it, without a call of Z80_READ.
 */
#if defined(Z80_PAGE_TABLE) && !defined(Z80_PAGE_SHIFT)
#error "Z80_PAGE_TABLE needs Z80_PAGE_SHIFT"
#endif

/* 1: pointers in the table may be NULL, and Z80_READ is called for those
 * pages. For memory that is not all plain. Costs a little on each fetch. */
#ifndef Z80_PAGE_HOLES
#define Z80_PAGE_HOLES 0
#endif

/*
 * Z80_READ_TABLE, Z80_WRITE_TABLE: the same for data, "uint8_t *table[]" of
 * pages of Z80_PAGE_SHIFT; both can be one array, or that of the opcodes.
 * NULL is always allowed: Z80_READ or Z80_WRITE is called for those pages,
 * and only for those. For plain RAM and ROM this saves most of the calls.
 */
#if (defined(Z80_READ_TABLE) || defined(Z80_WRITE_TABLE)) && !defined(Z80_PAGE_SHIFT)
#error "Z80_READ_TABLE and Z80_WRITE_TABLE need Z80_PAGE_SHIFT"
#endif

#endif /* Z80_LAYOUT_H */
