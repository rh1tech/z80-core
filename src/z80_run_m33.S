/*
 * z80-core - the interpreter in Thumb-2 assembly (Cortex-M33, RP2350)
 *
 * Copyright (c) 2026 Mikhail Matveev <xtreme@rh1.tech>
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * All opcodes, documented or not; behaves exactly as z80_run.c.
 *
 *   r4   T-states left
 *   r5   PC in the low half; the high half is junk
 *   r6   z80_t *
 *   r7   AF in the low half, the count of R in the high half
 *   r8   BC
 *   r9   never touched: some hosts keep their globals' base there
 *   r10  DE
 *   r11  HL
 *
 * SP, IX, IY, WZ and the alternate set stay in z80_t. BC, DE and HL always
 * have a clear high half. r0-r3, r12 and lr are scratch, and lost in every
 * bus access. Position-dependent: a few tables are addressed absolutely.
 */
#include "z80_layout.h"

#ifdef Z80_LOCKSTEP          /* tests/test_diff.c links both cores */
#define Z80_RUN_NAME z80_core_run_asm
#else
#define Z80_RUN_NAME z80_core_run
#endif
#ifndef Z80_ASM_SECTION
#define Z80_ASM_SECTION .time_critical.z80_core
#endif

    .syntax unified
    .cpu    cortex-m33
    .thumb
    .section Z80_ASM_SECTION, "ax", %progbits

/* the frame below the saved registers */
    .equ    S_XY,   0       /* &z->IX or &z->IY of the current DD/FD opcode */
    .equ    S_OP,   4
    .equ    S_VAL,  8
    .equ    S_Q,    12      /* r7 when an instruction last wrote F */
    .equ    S_HOLD, 16      /* T-states held back by .Lhold */
    .equ    S_AF,   20      /* r7, r5 and r8 during LDIR and LDDR */
    .equ    S_PC,   24
    .equ    S_CNT,  28
    .equ    S_LR,   32
    .equ    S_SIZE, 36      /* + 9 registers: a multiple of 8 */

/* ---- Macros -------------------------------------------------------------- */

/* end of a handler. An instruction has at least one M1 cycle, and its wait is
 * counted here; a prefix counts its own. */
    .macro  TAKE    cycles
    subs    r4, r4, #(\cycles + Z80_M1_WAIT)
    .endm
    .macro  NEXT    cycles
    TAKE    \cycles
    bgt     .Lgo
    b       .Lout
    .endm
/* the same if TAKE has been before */
    .macro  END
    cmp     r4, #0
    bgt     .Lgo
    b       .Lout
    .endm
/* The end of one that has called nobody: irq is what it was, and need not be
 * looked at. Where that is not enough, .Lhold has seen to it. */
    .macro  NEXTQ   cycles
#ifdef Z80_PAGE_TABLE
    TAKE    \cycles
    bgt     .Lquick
    b       .Lout
#else
    NEXT    \cycles
#endif
    .endm

#ifdef Z80_PAGE_TABLE
/* r1 = the page of PC, r0 = the offset in it; uses r2 */
    .macro  PAGE
    ubfx    r2, r5, #Z80_PAGE_SHIFT, #(16 - Z80_PAGE_SHIFT)
    movw    r1, #:lower16:Z80_PAGE_TABLE
    movt    r1, #:upper16:Z80_PAGE_TABLE
    ldr     r1, [r1, r2, lsl #2]
    ubfx    r0, r5, #0, #Z80_PAGE_SHIFT
    .endm
#endif

/* r0 = the byte at PC, PC++ */
    .macro  IMM8_INLINE
#ifdef Z80_PAGE_TABLE
    PAGE
#if Z80_PAGE_HOLES
    cmp     r1, #0
    itte    ne
    ldrbne  r0, [r1, r0]
    addne   r5, r5, #1
    bleq    .Lhole
#else
    adds    r5, r5, #1
    ldrb    r0, [r1, r0]
#endif
#else
    uxth    r0, r5
    adds    r5, r5, #1
    bl      Z80_READ
#endif
    .endm
    .macro  IMM8
#if Z80_SMALL && defined(Z80_PAGE_TABLE)
    bl      .Limm8
#else
    IMM8_INLINE
#endif
    .endm

/* r0 = the word at PC, PC += 2; uses S_VAL */
    .macro  IMM16
#if Z80_SMALL && defined(Z80_PAGE_TABLE)
    bl      .Limm16_fast
#elif defined(Z80_PAGE_TABLE)
    PAGE
    adds    r3, r0, #1
    lsrs    r3, r3, #Z80_PAGE_SHIFT     /* not 0: the word crosses pages */
#if Z80_PAGE_HOLES
    clz     r2, r1
    orrs    r3, r3, r2, lsr #5
#endif
    itte    eq
    ldrheq  r0, [r1, r0]
    addeq   r5, r5, #2
    blne    .Limm16
#else
    IMM8
    str     r0, [sp, #S_VAL]
    IMM8
    ldr     r1, [sp, #S_VAL]
    orr     r0, r1, r0, lsl #8
#endif
    .endm

/* an opcode fetch */
    .macro  M1
    IMM8
    add     r7, r7, #0x10000
    .endm
/* the one behind a prefix, which has a wait of its own */
    .macro  M1_MORE
    M1
#if Z80_M1_WAIT
    sub     r4, r4, #Z80_M1_WAIT
#endif
    .endm

/* r0 = the byte at r0, and the byte r1 to r0: data, not opcodes. As a call,
 * they lose r0-r3, r12 and lr. */
    .macro  DREAD
#if Z80_SMALL && defined(Z80_READ_TABLE)
    bl      .Lread
#elif defined(Z80_READ_TABLE)
    lsrs    r2, r0, #Z80_PAGE_SHIFT
    movw    r1, #:lower16:Z80_READ_TABLE
    movt    r1, #:upper16:Z80_READ_TABLE
    ldr     r1, [r1, r2, lsl #2]
    ubfx    r3, r0, #0, #Z80_PAGE_SHIFT
    cmp     r1, #0
    ite     ne
    ldrbne  r0, [r1, r3]
    bleq    Z80_READ
#else
    bl      Z80_READ
#endif
    .endm
    .macro  DWRITE
#if Z80_SMALL && defined(Z80_WRITE_TABLE)
    bl      .Lwrite
#elif defined(Z80_WRITE_TABLE)
    lsrs    r3, r0, #Z80_PAGE_SHIFT
    movw    r2, #:lower16:Z80_WRITE_TABLE
    movt    r2, #:upper16:Z80_WRITE_TABLE
    ldr     r2, [r2, r3, lsl #2]
    ubfx    r3, r0, #0, #Z80_PAGE_SHIFT
    cmp     r2, #0
    ite     ne
    strbne  r1, [r2, r3]
    bleq    Z80_WRITE
#else
    bl      Z80_WRITE
#endif
    .endm

/* memory: the word at r0, its second half's address goes to WZ */
    .macro  READ16_WZ
    adds    r1, r0, #1
    strh    r1, [r6, #Z80_AT_WZ]
    DREAD
    str     r0, [sp, #S_VAL]
    ldrh    r0, [r6, #Z80_AT_WZ]
    DREAD
    ldr     r1, [sp, #S_VAL]
    orr     r0, r1, r0, lsl #8
    .endm
    .macro  WRITE16_WZ reg, stacked=0   /* stacked: also in S_OP */
    adds    r1, r0, #1
    strh    r1, [r6, #Z80_AT_WZ]
    uxtb    r1, \reg
    DWRITE
    ldrh    r0, [r6, #Z80_AT_WZ]
    .if     \stacked
    ldr     \reg, [sp, #S_OP]
    .endif
    ubfx    r1, \reg, #8, #8
    DWRITE
    .endm
    .macro  PUSH16  reg, stacked=0
    ldrh    r0, [r6, #Z80_AT_SP]
    subs    r0, r0, #1
    uxth    r0, r0
    ubfx    r1, \reg, #8, #8
    DWRITE
    ldrh    r0, [r6, #Z80_AT_SP]
    subs    r0, r0, #2
    strh    r0, [r6, #Z80_AT_SP]
    uxth    r0, r0
    .if     \stacked
    ldr     \reg, [sp, #S_OP]
    .endif
    uxtb    r1, \reg
    DWRITE
    .endm
/* to r0 */
    .macro  POP16
    ldrh    r0, [r6, #Z80_AT_SP]
    DREAD
    str     r0, [sp, #S_VAL]
    ldrh    r0, [r6, #Z80_AT_SP]
    adds    r0, r0, #1
    uxth    r0, r0
    DREAD
    ldrh    r1, [r6, #Z80_AT_SP]
    adds    r1, r1, #2
    strh    r1, [r6, #Z80_AT_SP]
    ldr     r1, [sp, #S_VAL]
    orr     r0, r1, r0, lsl #8
    .endm

    .macro  GET8    rd, r
    .ifc    \r, b
    ubfx    \rd, r8, #8, #8
    .endif
    .ifc    \r, c
    uxtb    \rd, r8
    .endif
    .ifc    \r, d
    ubfx    \rd, r10, #8, #8
    .endif
    .ifc    \r, e
    uxtb    \rd, r10
    .endif
    .ifc    \r, h
    ubfx    \rd, r11, #8, #8
    .endif
    .ifc    \r, l
    uxtb    \rd, r11
    .endif
    .ifc    \r, a
    ubfx    \rd, r7, #8, #8
    .endif
    .endm

    .macro  SET8    r, rs
    .ifc    \r, b
    bfi     r8, \rs, #8, #8
    .endif
    .ifc    \r, c
    bfi     r8, \rs, #0, #8
    .endif
    .ifc    \r, d
    bfi     r10, \rs, #8, #8
    .endif
    .ifc    \r, e
    bfi     r10, \rs, #0, #8
    .endif
    .ifc    \r, h
    bfi     r11, \rs, #8, #8
    .endif
    .ifc    \r, l
    bfi     r11, \rs, #0, #8
    .endif
    .ifc    \r, a
    bfi     r7, \rs, #8, #8
    .endif
    .endm

/*
 * Q: SCF and CCF depend on whether the instruction before has written F.
 * Each one that does leaves r7 in S_Q; as the count of R in it goes up with
 * every opcode, a count one behind means "the instruction before", without a
 * prefix since: as in the CPU, a DD or FD makes SCF forget it. The count
 * has 16 bits: only a multiple of 65536 opcodes without flags would fool it.
 */
    .macro  MARKQ   frame=0
    str     r7, [sp, #(S_Q + \frame)]
    .endm
/* the instruction before has not written F, whatever the count */
    .macro  CLEARQ  tmp
    eor     \tmp, r7, #0x80000000
    str     \tmp, [sp, #S_Q]
    .endm

    .macro  SETF    rs, frame=0
    bfi     r7, \rs, #0, #8
    MARKQ   \frame
    .endm

/* AF from \rs, the count of R stays */
    .macro  SETAF   rs
    pkhbt   r7, \rs, r7
    MARKQ
    .endm

/* rd = S Z Y X P of the byte rs */
    .macro  SZP     rd, rs
    adr.w   \rd, .Lszp_table
    ldrb    \rd, [\rd, \rs]
    .endm
/* the same from further away than the 4 KB of ADR */
    .macro  SZP_FAR rd, rs
    movw    \rd, #:lower16:.Lszp_table
    movt    \rd, #:upper16:.Lszp_table
    ldrb    \rd, [\rd, \rs]
    .endm

/* r1 = +1 or -1 as bit 3 of the block opcode has it */
    .macro  STEP
    ldr     r1, [sp, #S_OP]
    tst     r1, #8
    ite     eq
    moveq   r1, #1
    movne   r1, #-1
    .endm

/* a table of 16-bit branch offsets, op \prefix\()00 to \prefix\()ff */
    .macro  ROW     base, prefix, hi
    .irpc   lo, 0123456789abcdef
    .hword  (\prefix\()_\hi\lo - \base) / 2
    .endr
    .endm

/* ---- Entry, exit, interrupts ------------------------------------------------ */

    .global Z80_RUN_NAME
    .type   Z80_RUN_NAME, %function
    .thumb_func
Z80_RUN_NAME:
    cmp     r1, #0
    bgt     1f
    mov     r0, r1
    bx      lr
1:  push    {r4-r11, lr}
    sub     sp, sp, #S_SIZE
    mov     r6, r0
    mov     r4, r1
    movs    r0, #0
    str     r0, [sp, #S_HOLD]
    bl      .Lload
    ldrb    r0, [r6, #Z80_AT_STATE]
    tst     r0, #(Z80_SHIELD | Z80_HALTED)
    beq     .Lend
    tst     r0, #Z80_SHIELD
    beq     .Lhalted
    bic     r0, r0, #Z80_SHIELD
    strb    r0, [r6, #Z80_AT_STATE]
    tst     r0, #Z80_HALTED
    bne     .Lburn
    b       .Lhold

/* no T-states left: but some may be held back */
.Lout:
    ldr     r0, [sp, #S_HOLD]
    cmp     r0, #0
    beq     .Lexit
    adds    r4, r4, r0
    movs    r0, #0
    str     r0, [sp, #S_HOLD]
    cmp     r4, #0
    ble     .Lexit
    ldrb    r0, [r6, #Z80_AT_STATE]
    tst     r0, #Z80_HALTED
    bne     .Lhalted
    b       .Lgo
.Lexit:
    bl      .Lsave
    mov     r0, r4
    add     sp, sp, #S_SIZE
    pop     {r4-r11, pc}

/* z80_t -> registers and S_Q; uses r0. Not to be called with a frame. */
.Lload:
    ldrh    r7, [r6, #Z80_AT_AF]
    ldrb    r0, [r6, #Z80_AT_R]
    ldrh    r5, [r6, #Z80_AT_PC]
    orr     r7, r7, r0, lsl #16
    ldrh    r8, [r6, #Z80_AT_BC]
    ldrh    r10, [r6, #Z80_AT_DE]
    ldrh    r11, [r6, #Z80_AT_HL]
    ldrb    r0, [r6, #Z80_AT_Q]
    cmp     r0, #0
    ite     ne
    movne   r0, r7
    eoreq   r0, r7, #0x80000000
    str     r0, [sp, #S_Q]
    bx      lr

/* registers -> z80_t; uses r0-r2. Bit 7 of R does not count. */
.Lsave:
    ldrb    r1, [r6, #Z80_AT_R]
    ubfx    r0, r7, #16, #7
    strh    r7, [r6, #Z80_AT_AF]
    bfi     r1, r0, #0, #7
    strh    r5, [r6, #Z80_AT_PC]
    strb    r1, [r6, #Z80_AT_R]
    strh    r8, [r6, #Z80_AT_BC]
    strh    r10, [r6, #Z80_AT_DE]
    strh    r11, [r6, #Z80_AT_HL]
    ldr     r0, [sp, #S_Q]
    eors    r0, r7
    lsrs    r0, r0, #16
    ite     eq
    moveq   r0, #1
    movne   r0, #0
    strb    r0, [r6, #Z80_AT_Q]
    bx      lr

/* irq (r0) is not Z80_IRQ_NONE */
.Lrequest:
    tst     r0, #Z80_IRQ_NMI
    bne     .Laccept
    ldrb    r1, [r6, #Z80_AT_STATE]
    tst     r1, #Z80_IFF1
    beq     .Lquick
.Laccept:
    str     r0, [sp, #S_VAL]
    bl      .Lsave
    ldr     r1, [sp, #S_VAL]
    mov     r0, r6
    bl      z80_core_accept
    cbz     r0, 2f
    subs    r4, r4, r0
    ldrb    r1, [r6, #Z80_AT_IRQ_ONCE]
    ldr     r0, [sp, #S_VAL]
    and     r0, r0, #Z80_IRQ_NMI
    orrs    r1, r1, r0
    beq     1f
    movs    r0, #Z80_IRQ_NONE
    strh    r0, [r6, #Z80_AT_IRQ]
1:  bl      .Lload
    b       .Lend
2:  ldrb    r0, [r6, #Z80_AT_STATE]        /* not a request the CPU knows */
    tst     r0, #Z80_HALTED
    bne     .Lburn
    b       .Lquick

/* in HALT, with T-states left */
.Lhalted:
    ldrh    r0, [r6, #Z80_AT_IRQ]
    cbz     r0, .Lburn
    tst     r0, #Z80_IRQ_NMI
    bne     .Laccept
    ldrb    r1, [r6, #Z80_AT_STATE]
    tst     r1, #Z80_IFF1
    bne     .Laccept
.Lburn:                                 /* NOPs to the end */
    movs    r1, #(4 + Z80_M1_WAIT)
    adds    r0, r4, #(3 + Z80_M1_WAIT)
    udiv    r0, r0, r1
    add     r7, r7, r0, lsl #16
    mls     r4, r0, r1, r4
    CLEARQ  r0
    b       .Lexit

/* the next opcode comes before any interrupt */
.Lnext_delayed:
    ldr     r0, [sp, #S_HOLD]
    adds    r4, r4, r0
    movs    r0, #0
    str     r0, [sp, #S_HOLD]
    cmp     r4, #0
    bgt     .Lhold
    ldrb    r0, [r6, #Z80_AT_STATE]
    orr     r0, r0, #Z80_SHIELD
    strb    r0, [r6, #Z80_AT_STATE]
    b       .Lexit
/* One instruction, and then a look at irq, even if it ends in NEXTQ: with a
 * request waiting, hold all T-states back but one, so that it ends in .Lout. */
.Lhold:
    ldrh    r0, [r6, #Z80_AT_IRQ]
    cmp     r0, #Z80_IRQ_NONE
    beq     .Lquick
    subs    r0, r4, #1
    str     r0, [sp, #S_HOLD]
    movs    r4, #1
    b       .Lquick

/* ---- The loop ---------------------------------------------------------------- */

    .balign 4
.Lend:
    cmp     r4, #0
    ble     .Lout
.Lgo:                                   /* r4 > 0 */
    ldrh    r0, [r6, #Z80_AT_IRQ]
    cmp     r0, #Z80_IRQ_NONE
    bne     .Lrequest
.Lquick:
    IMM8_INLINE
    add     r7, r7, #0x10000
.Ldispatch:
    tbh     [pc, r0, lsl #1]
.Lops:
    .irpc   hi, 0123456789abcdef
    ROW     .Lops, op, \hi
    .endr

/* ---- Subroutines ----------------------------------------------------------------- */

#if Z80_SMALL && defined(Z80_READ_TABLE)
.Lread:
    lsrs    r2, r0, #Z80_PAGE_SHIFT
    movw    r1, #:lower16:Z80_READ_TABLE
    movt    r1, #:upper16:Z80_READ_TABLE
    ldr     r1, [r1, r2, lsl #2]
    ubfx    r3, r0, #0, #Z80_PAGE_SHIFT
    cbz     r1, 1f
    ldrb    r0, [r1, r3]
    bx      lr
1:  b       Z80_READ
#endif
#if Z80_SMALL && defined(Z80_WRITE_TABLE)
.Lwrite:
    lsrs    r3, r0, #Z80_PAGE_SHIFT
    movw    r2, #:lower16:Z80_WRITE_TABLE
    movt    r2, #:upper16:Z80_WRITE_TABLE
    ldr     r2, [r2, r3, lsl #2]
    ubfx    r3, r0, #0, #Z80_PAGE_SHIFT
    cbz     r2, 1f
    strb    r1, [r2, r3]
    bx      lr
1:  b       Z80_WRITE
#endif
#ifdef Z80_PAGE_TABLE
#if Z80_PAGE_HOLES
/* r0 = the byte at PC, PC++, from a page that the table does not have. The callback
 * may change irq: have it looked at after this instruction. */
.Lhole:
    push    {r4, lr}
    uxth    r0, r5
    bl      Z80_READ
    pop     {r4, lr}
    adds    r5, r5, #1
    ldrh    r1, [r6, #Z80_AT_IRQ]
    cmp     r1, #Z80_IRQ_NONE
    it      eq
    bxeq    lr
    ldr     r1, [sp, #S_HOLD]
    adds    r4, r4, r1
    subs    r4, r4, #1
    str     r4, [sp, #S_HOLD]
    movs    r4, #1
    bx      lr
#endif
#if Z80_SMALL
.Limm8:
    PAGE
#if Z80_PAGE_HOLES
    cmp     r1, #0
    beq     .Lhole
#endif
    adds    r5, r5, #1
    ldrb    r0, [r1, r0]
    bx      lr
.Limm16_fast:
    PAGE
    adds    r3, r0, #1
    lsrs    r3, r3, #Z80_PAGE_SHIFT
#if Z80_PAGE_HOLES
    clz     r2, r1
    orrs    r3, r3, r2, lsr #5
#endif
    bne     .Limm16
    ldrh    r0, [r1, r0]
    adds    r5, r5, #2
    bx      lr
#endif
/* IMM16, byte by byte */
.Limm16:
    str     lr, [sp, #S_LR]
    IMM8
    str     r0, [sp, #S_VAL]
    IMM8
    ldr     r1, [sp, #S_VAL]
    ldr     lr, [sp, #S_LR]
    orr     r0, r1, r0, lsl #8
    bx      lr
#endif

/* r0 = WZ = IX+d or IY+d */
    .macro  EA
    IMM8
    ldr     r1, [sp, #S_XY]
    ldrh    r1, [r1]
    sxtab   r0, r1, r0
    uxth    r0, r0
    strh    r0, [r6, #Z80_AT_WZ]
    .endm

/* r0 += r1 with the flags of ADD HL,rr */
    .macro  ADD16
    adds    r2, r0, #1
    strh    r2, [r6, #Z80_AT_WZ]
    adds    r2, r0, r1
    eors    r1, r0
    eors    r1, r2
    and     r3, r7, #(Z80_SF | Z80_ZF | Z80_PF)
    lsrs    r0, r2, #8
    and     r0, r0, #(Z80_YF | Z80_XF)
    orrs    r3, r0
    ubfx    r1, r1, #12, #1
    orr     r3, r3, r1, lsl #4
    orr     r3, r3, r2, lsr #16
    SETF    r3
    uxth    r0, r2
    .endm

/* ---- ALU: A with r1 --------------------------------------------------------------- */

/* F of a sum: S Z Y X C by its 9 bits; .Lsub_table has N as well */
    .macro  SUM_TABLE n
    .set    v, 0
    .rept   512
    .set    f, (v & (Z80_SF | Z80_YF | Z80_XF)) | (v >> 8) | \n
    .if     (v & 255) == 0
    .set    f, f | Z80_ZF
    .endif
    .byte   f
    .set    v, v + 1
    .endr
    .endm

/* r0, r1: the operands, r3: the sum or difference with its carry */
    .macro  SUM_FLAGS table, store
    eors    r0, r1                      /* the carry into each bit */
    eors    r0, r3
    adds    r0, r0, #0x80               /* bit 8: carry into 7 ^ carry out */
    and     r0, r0, #0x110
    orr     r0, r0, r0, lsr #6
    adr.w   r2, \table
    ubfx    r12, r3, #0, #9
    ldrb    r2, [r2, r12]
    .if     \store
    orrs    r2, r0
    bfi     r2, r3, #8, #8
    SETAF   r2
    .else                               /* CP: X and Y are the operand's */
    bic     r2, r2, #(Z80_YF | Z80_XF)
    and     r1, r1, #(Z80_YF | Z80_XF)
    orrs    r2, r0
    orrs    r2, r1
    SETF    r2
    .endif
    .endm
    .macro  DO_add
    ubfx    r0, r7, #8, #8
    adds    r3, r0, r1
    SUM_FLAGS .Ladd_table, 1
    .endm
    .macro  DO_adc
    ubfx    r0, r7, #8, #8
    and     r2, r7, #Z80_CF
    adds    r3, r0, r1
    adds    r3, r3, r2
    SUM_FLAGS .Ladd_table, 1
    .endm
    .macro  DO_sub
    ubfx    r0, r7, #8, #8
    subs    r3, r0, r1
    SUM_FLAGS .Lsub_table, 1
    .endm
    .macro  DO_sbc
    ubfx    r0, r7, #8, #8
    and     r2, r7, #Z80_CF
    subs    r3, r0, r1
    subs    r3, r3, r2
    SUM_FLAGS .Lsub_table, 1
    .endm
    .macro  DO_cp
    ubfx    r0, r7, #8, #8
    subs    r3, r0, r1
    SUM_FLAGS .Lsub_table, 0
    .endm
    .macro  LOGIC   h                   /* r0: the result */
    SZP     r2, r0
    .if     \h
    orr     r2, r2, #Z80_HF
    .endif
    orr     r2, r2, r0, lsl #8
    SETAF   r2
    .endm
    .macro  DO_and
    and     r0, r1, r7, lsr #8
    LOGIC   1
    .endm
    .macro  DO_xor
    ubfx    r0, r7, #8, #8
    eors    r0, r1
    LOGIC   0
    .endm
    .macro  DO_or
    ubfx    r0, r7, #8, #8
    orrs    r0, r1
    LOGIC   0
    .endm

/* INC and DEC. F but C, by the byte before */
    .balign 4
.Linc_table:
    .set    v, 0
    .rept   256
    .set    n, (v + 1) & 255
    .set    f, n & (Z80_SF | Z80_YF | Z80_XF)
    .if     n == 0
    .set    f, f | Z80_ZF
    .endif
    .if     (n & 15) == 0
    .set    f, f | Z80_HF
    .endif
    .if     n == 0x80
    .set    f, f | Z80_PF
    .endif
    .byte   f
    .set    v, v + 1
    .endr
.Ldec_table:
    .set    v, 0
    .rept   256
    .set    n, (v - 1) & 255
    .set    f, (n & (Z80_SF | Z80_YF | Z80_XF)) | Z80_NF
    .if     n == 0
    .set    f, f | Z80_ZF
    .endif
    .if     (v & 15) == 0
    .set    f, f | Z80_HF
    .endif
    .if     v == 0x80
    .set    f, f | Z80_PF
    .endif
    .byte   f
    .set    v, v + 1
    .endr
    .macro  STEP_FLAGS table            /* r0: the byte before */
    adr.w   r1, \table
    ldrb    r1, [r1, r0]
    and     r2, r7, #Z80_CF
    orrs    r1, r2
    SETF    r1
    .endm
.Linc_flags:
    STEP_FLAGS .Linc_table
    END
.Ldec_flags:
    STEP_FLAGS .Ldec_table
    END

/* ---- x = 0 ------------------------------------------------------------------------ */

op_00:
    NEXTQ   4

    .macro  LD_RR_NN n, reg
op_\n:
    IMM16
    mov     \reg, r0
    NEXTQ   10
    .endm
    LD_RR_NN 01, r8
    LD_RR_NN 11, r10
    LD_RR_NN 21, r11
op_31:
    IMM16
    strh    r0, [r6, #Z80_AT_SP]
    NEXTQ   10

    .macro  INCDEC16 inc, dec, reg
op_\inc:
    add     \reg, \reg, #1
    uxth    \reg, \reg
    NEXTQ   6
op_\dec:
    sub     \reg, \reg, #1
    uxth    \reg, \reg
    NEXTQ   6
    .endm
    INCDEC16 03, 0b, r8
    INCDEC16 13, 1b, r10
    INCDEC16 23, 2b, r11
op_33:
    ldrh    r0, [r6, #Z80_AT_SP]
    adds    r0, r0, #1
    strh    r0, [r6, #Z80_AT_SP]
    NEXTQ   6
op_3b:
    ldrh    r0, [r6, #Z80_AT_SP]
    subs    r0, r0, #1
    strh    r0, [r6, #Z80_AT_SP]
    NEXTQ   6

op_09:
    mov     r1, r8
    b       .Ladd_hl
op_19:
    mov     r1, r10
    b       .Ladd_hl
op_29:
    mov     r1, r11
    b       .Ladd_hl
op_39:
    ldrh    r1, [r6, #Z80_AT_SP]
.Ladd_hl:
    mov     r0, r11
    ADD16
    mov     r11, r0
    NEXTQ   11

/* LD (BC),A and LD (DE),A: WZ is A:(address + 1) */
op_02:
    mov     r0, r8
    b       1f
op_12:
    mov     r0, r10
1:  TAKE    7
.Lstore_a:
    ubfx    r1, r7, #8, #8
    adds    r2, r0, #1
    strb    r2, [r6, #Z80_AT_WZ]
    strb    r1, [r6, #(Z80_AT_WZ + 1)]
    DWRITE
    END
op_32:
    IMM16
    TAKE    13
    b       .Lstore_a
op_0a:
    mov     r0, r8
    b       1f
op_1a:
    mov     r0, r10
1:  TAKE    7
.Lload_a:
    adds    r1, r0, #1
    strh    r1, [r6, #Z80_AT_WZ]
    DREAD
    SET8    a, r0
    END
op_3a:
    IMM16
    TAKE    13
    b       .Lload_a

op_22:
    IMM16
    WRITE16_WZ r11
    NEXT    16
op_2a:
    IMM16
    READ16_WZ
    mov     r11, r0
    NEXT    16

    .macro  INCDECLD inc, dec, ld, r
op_\inc:
    GET8    r0, \r
    adds    r1, r0, #1
    SET8    \r, r1
#if Z80_SMALL
    TAKE    4
    b       .Linc_flags
#else
    STEP_FLAGS .Linc_table
    NEXTQ   4
#endif
op_\dec:
    GET8    r0, \r
    subs    r1, r0, #1
    SET8    \r, r1
#if Z80_SMALL
    TAKE    4
    b       .Ldec_flags
#else
    STEP_FLAGS .Ldec_table
    NEXTQ   4
#endif
op_\ld:
    IMM8
    SET8    \r, r0
    NEXTQ   7
    .endm
    INCDECLD 04, 05, 06, b
    INCDECLD 0c, 0d, 0e, c
    INCDECLD 14, 15, 16, d
    INCDECLD 1c, 1d, 1e, e
    INCDECLD 24, 25, 26, h
    INCDECLD 2c, 2d, 2e, l
    INCDECLD 3c, 3d, 3e, a
op_34:
    mov     r0, r11
    DREAD
    str     r0, [sp, #S_VAL]
    adds    r1, r0, #1
    uxtb    r1, r1
    mov     r0, r11
    DWRITE
    ldr     r0, [sp, #S_VAL]
    TAKE    11
    b       .Linc_flags
op_35:
    mov     r0, r11
    DREAD
    str     r0, [sp, #S_VAL]
    subs    r1, r0, #1
    uxtb    r1, r1
    mov     r0, r11
    DWRITE
    ldr     r0, [sp, #S_VAL]
    TAKE    11
    b       .Ldec_flags
op_36:
    IMM8
    mov     r1, r0
    mov     r0, r11
    DWRITE
    NEXT    10

op_08:
    ldrh    r0, [r6, #Z80_AT_AF_ALT]
    strh    r7, [r6, #Z80_AT_AF_ALT]
    pkhbt   r7, r0, r7
    NEXTQ   4

/* the accumulator's rotates: r0 = result, r2 = carry */
op_07:
    ubfx    r0, r7, #8, #8
    lsrs    r2, r0, #7
    orr     r0, r2, r0, lsl #1
    b       .Lrot_a
op_0f:
    ubfx    r0, r7, #8, #8
    and     r2, r0, #1
    lsrs    r0, r0, #1
    orr     r0, r0, r2, lsl #7
    b       .Lrot_a
op_17:
    ubfx    r0, r7, #8, #8
    lsrs    r2, r0, #7
    and     r1, r7, #Z80_CF
    orr     r0, r1, r0, lsl #1
    b       .Lrot_a
op_1f:
    ubfx    r0, r7, #8, #8
    and     r2, r0, #1
    and     r1, r7, #Z80_CF
    lsrs    r0, r0, #1
    orr     r0, r0, r1, lsl #7
.Lrot_a:
    and     r1, r7, #(Z80_SF | Z80_ZF | Z80_PF)
    orrs    r2, r1
    and     r1, r0, #(Z80_YF | Z80_XF)
    orrs    r2, r1
    SETF    r2
    SET8    a, r0
    NEXTQ   4

op_27:                                      /* DAA */
    ubfx    r0, r7, #8, #8
    and     r2, r7, #Z80_CF
    movs    r1, #0
    and     r3, r0, #15
    cmp     r3, #9
    it      hi
    movhi   r1, #6
    tst     r7, #Z80_HF
    it      ne
    movne   r1, #6
    cmp     r0, #0x99
    it      hi
    movhi   r2, #Z80_CF
    cmp     r2, #0
    it      ne
    orrne   r1, r1, #0x60
    tst     r7, #Z80_NF
    ite     eq
    addeq   r3, r0, r1
    subne   r3, r0, r1
    uxtb    r3, r3
    eors    r0, r3
    and     r0, r0, #Z80_HF
    orrs    r2, r0
    and     r0, r7, #Z80_NF
    orrs    r2, r0
    SZP_FAR r1, r3
    orrs    r2, r1
    orr     r2, r2, r3, lsl #8
    SETAF   r2
    NEXTQ   4
op_2f:                                      /* CPL */
    eor     r7, r7, #0xFF00
    ubfx    r0, r7, #8, #8
    and     r0, r0, #(Z80_YF | Z80_XF)
    bic     r7, r7, #(Z80_YF | Z80_XF)
    orr     r0, r0, #(Z80_HF | Z80_NF)
    orrs    r7, r0
    MARKQ
    NEXTQ   4
/* X and Y of SCF and CCF: A's, together with F's own if F is an old one */
    .macro  XY_BY_Q
    ldr     r1, [sp, #S_Q]
    lsrs    r1, r1, #16
    adds    r1, r1, #1
    uxth    r1, r1
    cmp     r1, r7, lsr #16
    it      eq
    biceq   r7, r7, #(Z80_YF | Z80_XF)
    ubfx    r0, r7, #8, #8
    and     r0, r0, #(Z80_YF | Z80_XF)
    .endm
op_37:                                      /* SCF */
    XY_BY_Q
    bic     r7, r7, #(Z80_HF | Z80_NF)
    orr     r0, r0, #Z80_CF
    orrs    r7, r0
    MARKQ
    NEXTQ   4
op_3f:                                      /* CCF: H is the old carry */
    XY_BY_Q
    and     r1, r7, #Z80_CF
    bic     r7, r7, #(Z80_HF | Z80_NF)
    orr     r0, r0, r1, lsl #4
    orrs    r7, r0
    eor     r7, r7, #Z80_CF
    MARKQ
    NEXTQ   4

/* relative jumps; the offset is read even if the jump is not taken */
op_10:
    IMM8
    sub     r8, r8, #0x100
    uxth    r8, r8
    cmp     r8, #0x100
    blo     1f
    sxtab   r5, r5, r0
    strh    r5, [r6, #Z80_AT_WZ]
    NEXTQ   13
1:  NEXTQ   8
op_18:
    IMM8
    sxtab   r5, r5, r0
    strh    r5, [r6, #Z80_AT_WZ]
    NEXTQ   12
    .macro  JR_CC   n, flag, not
op_\n:
    IMM8
    tst     r7, #\flag
    \not   1f
    sxtab   r5, r5, r0
    strh    r5, [r6, #Z80_AT_WZ]
    NEXTQ   12
1:  NEXTQ   7
    .endm
    JR_CC   20, Z80_ZF, bne
    JR_CC   28, Z80_ZF, beq
    JR_CC   30, Z80_CF, bne
    JR_CC   38, Z80_CF, beq

/* ---- x = 1: LD ---------------------------------------------------------------------- */

    .macro  LD8     n, rd, rs
op_\n:
    .ifnc   \rd, \rs
    GET8    r0, \rs
    SET8    \rd, r0
    .endif
    NEXTQ   4
    .endm
    .macro  LD8_HL  n, rd
op_\n:
    mov     r0, r11
    DREAD
    SET8    \rd, r0
    NEXT    7
    .endm
    .macro  LD8_ROW rd, n0, n1, n2, n3, n4, n5, n6, n7
    LD8     \n0, \rd, b
    LD8     \n1, \rd, c
    LD8     \n2, \rd, d
    LD8     \n3, \rd, e
    LD8     \n4, \rd, h
    LD8     \n5, \rd, l
    LD8_HL  \n6, \rd
    LD8     \n7, \rd, a
    .endm
    LD8_ROW b, 40, 41, 42, 43, 44, 45, 46, 47
    LD8_ROW c, 48, 49, 4a, 4b, 4c, 4d, 4e, 4f
    LD8_ROW d, 50, 51, 52, 53, 54, 55, 56, 57
    LD8_ROW e, 58, 59, 5a, 5b, 5c, 5d, 5e, 5f
    LD8_ROW h, 60, 61, 62, 63, 64, 65, 66, 67
    LD8_ROW l, 68, 69, 6a, 6b, 6c, 6d, 6e, 6f
    LD8_ROW a, 78, 79, 7a, 7b, 7c, 7d, 7e, 7f

    .macro  ST8     n, rs
op_\n:
    GET8    r1, \rs
    mov     r0, r11
    DWRITE
    NEXT    7
    .endm
    ST8     70, b
    ST8     71, c
    ST8     72, d
    ST8     73, e
    ST8     74, h
    ST8     75, l
    ST8     77, a

op_76:
    ldrb    r0, [r6, #Z80_AT_STATE]
    orr     r0, r0, #Z80_HALTED
    strb    r0, [r6, #Z80_AT_STATE]
    TAKE    4
    bgt     .Lhalted
    b       .Lout

/* ---- x = 2: ALU ------------------------------------------------------------------------ */

    .macro  ALU_R   n, r, what
op_\n:
    GET8    r1, \r
#if Z80_SMALL
    TAKE    4
    b       .L\what
#else
    DO_\what
    NEXTQ   4
#endif
    .endm
    .macro  ALU_ROW what, n0, n1, n2, n3, n4, n5, n6, n7, imm
    ALU_R   \n0, b, \what
    ALU_R   \n1, c, \what
    ALU_R   \n2, d, \what
    ALU_R   \n3, e, \what
    ALU_R   \n4, h, \what
    ALU_R   \n5, l, \what
    ALU_R   \n7, a, \what
op_\imm:
    IMM8
    mov     r1, r0
#if Z80_SMALL
    TAKE    7
    b       .L\what
#else
    DO_\what
    NEXTQ   7
#endif
op_\n6:
    mov     r0, r11
    DREAD
    mov     r1, r0
    TAKE    7
.L\what:                                /* TAKE has been before */
    DO_\what
    END
    .endm
    ALU_ROW add, 80, 81, 82, 83, 84, 85, 86, 87, c6
    ALU_ROW adc, 88, 89, 8a, 8b, 8c, 8d, 8e, 8f, ce
    ALU_ROW sub, 90, 91, 92, 93, 94, 95, 96, 97, d6
    .balign 4
.Ladd_table:
    SUM_TABLE 0
.Lsub_table:
    SUM_TABLE Z80_NF
    ALU_ROW sbc, 98, 99, 9a, 9b, 9c, 9d, 9e, 9f, de
    ALU_ROW cp,  b8, b9, ba, bb, bc, bd, be, bf, fe
    ALU_ROW and, a0, a1, a2, a3, a4, a5, a6, a7, e6
    ALU_ROW xor, a8, a9, aa, ab, ac, ad, ae, af, ee
    ALU_ROW or,  b0, b1, b2, b3, b4, b5, b6, b7, f6

/* S Z Y X P of every byte */
    .balign 4
.Lszp_table:
    .set    v, 0
    .rept   256
    .set    p, v ^ (v >> 4)
    .set    p, p ^ (p >> 2)
    .set    p, (p ^ (p >> 1)) & 1
    .set    f, (v & (Z80_SF | Z80_YF | Z80_XF)) | ((1 - p) << 2)
    .if     v == 0
    .set    f, f | Z80_ZF
    .endif
    .byte   f
    .set    v, v + 1
    .endr

/* ---- x = 3 -------------------------------------------------------------------------------- */

op_cd:
    IMM16
    strh    r0, [r6, #Z80_AT_WZ]
.Lcall_taken:
    PUSH16  r5
    ldrh    r5, [r6, #Z80_AT_WZ]
    NEXT    17

    .macro  CC      ret, jp, call, flag, taken, yes
op_\ret:
    tst     r7, #\flag
    \taken  1f
    NEXTQ   5
1:  POP16
    mov     r5, r0
    strh    r0, [r6, #Z80_AT_WZ]
    NEXT    11
op_\jp:
    IMM16
    strh    r0, [r6, #Z80_AT_WZ]
    tst     r7, #\flag
    it      \yes
    mov\yes r5, r0
    NEXTQ   10
op_\call:
    IMM16
    strh    r0, [r6, #Z80_AT_WZ]
    tst     r7, #\flag
    \taken  .Lcall_taken
    NEXTQ   10
    .endm
    CC      c0, c2, c4, Z80_ZF, beq, eq
    CC      c8, ca, cc, Z80_ZF, bne, ne
    CC      d0, d2, d4, Z80_CF, beq, eq
    CC      d8, da, dc, Z80_CF, bne, ne
    CC      e0, e2, e4, Z80_PF, beq, eq
    CC      e8, ea, ec, Z80_PF, bne, ne
    CC      f0, f2, f4, Z80_SF, beq, eq
    CC      f8, fa, fc, Z80_SF, bne, ne

op_c3:
    IMM16
    mov     r5, r0
    strh    r0, [r6, #Z80_AT_WZ]
    NEXTQ   10
op_c9:
    POP16
    mov     r5, r0
    strh    r0, [r6, #Z80_AT_WZ]
    NEXT    10
op_e9:
    mov     r5, r11
    NEXTQ   4
op_f9:
    strh    r11, [r6, #Z80_AT_SP]
    NEXTQ   6

    .macro  RST     n, target
op_\n:
    movs    r0, #\target
    b       .Lrst
    .endm
    RST     c7, 0x00
    RST     cf, 0x08
    RST     d7, 0x10
    RST     df, 0x18
    RST     e7, 0x20
    RST     ef, 0x28
    RST     f7, 0x30
    RST     ff, 0x38
.Lrst:
    strh    r0, [r6, #Z80_AT_WZ]
    PUSH16  r5
    ldrh    r5, [r6, #Z80_AT_WZ]
    NEXT    11

    .macro  PUSHPOP pop, push, reg
op_\pop:
    POP16
    mov     \reg, r0
    NEXT    10
op_\push:
    PUSH16  \reg
    NEXT    11
    .endm
    PUSHPOP c1, c5, r8
    PUSHPOP d1, d5, r10
    PUSHPOP e1, e5, r11
op_f1:
    POP16
    pkhbt   r7, r0, r7
    NEXT    10
op_f5:
    PUSH16  r7
    NEXT    11

op_d9:                                      /* EXX */
    ldrh    r0, [r6, #Z80_AT_BC_ALT]
    ldrh    r1, [r6, #Z80_AT_DE_ALT]
    ldrh    r2, [r6, #Z80_AT_HL_ALT]
    strh    r8, [r6, #Z80_AT_BC_ALT]
    strh    r10, [r6, #Z80_AT_DE_ALT]
    strh    r11, [r6, #Z80_AT_HL_ALT]
    mov     r8, r0
    mov     r10, r1
    mov     r11, r2
    NEXTQ   4
op_eb:                                      /* EX DE,HL */
    mov     r0, r10
    mov     r10, r11
    mov     r11, r0
    NEXTQ   4
op_e3:                                      /* EX (SP),HL */
    mov     r0, r11
    bl      .Lex_sp
    mov     r11, r0
    NEXT    19

/* the word on the stack to r0 and WZ, r0 to the stack */
.Lex_sp:
    push    {r4, r5, r6, lr}
    mov     r4, r0
    ldrh    r5, [r6, #Z80_AT_SP]
    mov     r0, r5
    DREAD
    strb    r0, [r6, #Z80_AT_WZ]
    adds    r0, r5, #1
    uxth    r0, r0
    DREAD
    strb    r0, [r6, #(Z80_AT_WZ + 1)]
    adds    r0, r5, #1
    uxth    r0, r0
    ubfx    r1, r4, #8, #8
    DWRITE
    mov     r0, r5
    uxtb    r1, r4
    DWRITE
    ldrh    r0, [r6, #Z80_AT_WZ]
    pop     {r4, r5, r6, pc}

op_d3:                                      /* OUT (n),A */
    IMM8
    ubfx    r1, r7, #8, #8
    adds    r2, r0, #1
    strb    r2, [r6, #Z80_AT_WZ]
    strb    r1, [r6, #(Z80_AT_WZ + 1)]
    orr     r0, r0, r1, lsl #8
    bl      Z80_OUT
    NEXT    11
op_db:                                      /* IN A,(n) */
    IMM8
    ubfx    r1, r7, #8, #8
    orr     r0, r0, r1, lsl #8
    adds    r1, r0, #1
    strh    r1, [r6, #Z80_AT_WZ]
    bl      Z80_IN
    SET8    a, r0
    NEXT    11

op_f3:
    ldrb    r0, [r6, #Z80_AT_STATE]
    bic     r0, r0, #(Z80_IFF1 | Z80_IFF2)
    strb    r0, [r6, #Z80_AT_STATE]
    NEXTQ   4
op_fb:
    ldrb    r0, [r6, #Z80_AT_STATE]
    orr     r0, r0, #(Z80_IFF1 | Z80_IFF2)
    strb    r0, [r6, #Z80_AT_STATE]
    TAKE    4
    b       .Lnext_delayed

/* ---- CB ------------------------------------------------------------------------------------- */

op_cb:
    M1_MORE
    and     r1, r0, #7
    mov     r3, r0
    tbb     [pc, r1]
.Lcb_regs:
    .byte   (.Lcb_b - .Lcb_regs) / 2, (.Lcb_c - .Lcb_regs) / 2
    .byte   (.Lcb_d - .Lcb_regs) / 2, (.Lcb_e - .Lcb_regs) / 2
    .byte   (.Lcb_h - .Lcb_regs) / 2, (.Lcb_l - .Lcb_regs) / 2
    .byte   (.Lcb_m - .Lcb_regs) / 2, (.Lcb_a - .Lcb_regs) / 2
    .irpc   r, bcdehla
.Lcb_\r:
    GET8    r0, \r
    bl      .Lcb_do
    SET8    \r, r0
    NEXTQ   8
    .endr
.Lcb_m:
    str     r3, [sp, #S_OP]
    mov     r0, r11
    DREAD
    ldr     r3, [sp, #S_OP]
    ubfx    r1, r3, #6, #2
    cmp     r1, #1
    beq     1f
    bl      .Lcb_do
    mov     r1, r0
    mov     r0, r11
    DWRITE
    NEXT    15
1:  ldrb    r12, [r6, #(Z80_AT_WZ + 1)]
    bl      .Lbit
    NEXT    12

/* r0: the operand and the result, r3: the opcode; keeps r0 for BIT */
.Lcb_do:
    lsrs    r2, r3, #6
    beq     .Lrotate
    cmp     r2, #2
    itt     lo
    movlo   r12, r0
    blo     .Lbit
    ubfx    r1, r3, #3, #3
    mov     r2, #1
    lsl     r2, r2, r1
    ite     eq
    biceq   r0, r0, r2
    orrne   r0, r0, r2
    bx      lr

/* BIT: r0 is tested, X and Y are from r12 */
.Lbit:
    ubfx    r1, r3, #3, #3
    movs    r2, #1
    lsls    r2, r1
    ands    r2, r0
    and     r1, r7, #Z80_CF
    orr     r1, r1, #Z80_HF
    and     r3, r2, #Z80_SF
    orrs    r1, r3
    and     r12, r12, #(Z80_YF | Z80_XF)
    orr     r1, r1, r12
    cmp     r2, #0
    it      eq
    orreq   r1, r1, #(Z80_ZF | Z80_PF)
    SETF    r1
    bx      lr

.Lrotate:                                   /* r2 = the carry out */
    lsrs    r3, r3, #3
    lsrs    r2, r0, #7                      /* what the left ones shift out */
    tbb     [pc, r3]
.Lrots:
    .byte   (.Lrlc - .Lrots) / 2, (.Lrrc - .Lrots) / 2
    .byte   (.Lrl - .Lrots) / 2,  (.Lrr - .Lrots) / 2
    .byte   (.Lsla - .Lrots) / 2, (.Lsra - .Lrots) / 2
    .byte   (.Lsll - .Lrots) / 2, (.Lsrl - .Lrots) / 2
.Lrlc:
    orr     r0, r2, r0, lsl #1
    b       1f
.Lrl:
    and     r1, r7, #Z80_CF
    orr     r0, r1, r0, lsl #1
    b       1f
.Lsla:
    lsls    r0, r0, #1
    b       1f
.Lsll:
    lsls    r0, r0, #1
    orr     r0, r0, #1
    b       1f
.Lrrc:
    and     r2, r0, #1
    lsrs    r0, r0, #1
    orr     r0, r0, r2, lsl #7
    b       1f
.Lrr:
    and     r2, r0, #1
    and     r1, r7, #Z80_CF
    lsrs    r0, r0, #1
    orr     r0, r0, r1, lsl #7
    b       1f
.Lsra:
    and     r2, r0, #1
    sxtb    r0, r0
    asrs    r0, r0, #1
    b       1f
.Lsrl:
    and     r2, r0, #1
    lsrs    r0, r0, #1
1:  uxtb    r0, r0
    SZP_FAR r1, r0
    orrs    r2, r1
    SETF    r2
    bx      lr

/* ---- ED --------------------------------------------------------------------------------------- */

op_ed:
    M1_MORE
.Led_dispatch:
    subs    r1, r0, #0x40
    cmp     r1, #0x40
    bhs     .Led_high
    tbh     [pc, r1, lsl #1]
.Leds:
    .irpc   hi, 4567
    ROW     .Leds, ed, \hi
    .endr
.Led_high:
    cmp     r0, #0xB0
    beq     .Lldir
    cmp     r0, #0xB8
    beq     .Llddr
    and     r1, r0, #0xE4
    cmp     r1, #0xA0
    beq     .Lblock
#ifdef Z80_HOOK_OPCODE
    cmp     r0, #Z80_HOOK_OPCODE
    bne     .Led_nop
    bl      .Lsave
    mov     r0, r6
    bl      Z80_HOOK
    bl      .Lload
#endif
.Led_nop:
    NEXT    8
    .irp    n, 77, 7f
    .set    ed_\n, .Led_nop
    .endr

/* IN r,(C) */
.Lin_c:
    push    {r4, lr}
    add     r1, r8, #1
    strh    r1, [r6, #Z80_AT_WZ]
    mov     r0, r8
    bl      Z80_IN
    SZP_FAR r1, r0
    and     r2, r7, #Z80_CF
    orrs    r1, r2
    SETF    r1, 8                           /* 8: r4 and lr are on the stack */
    pop     {r4, pc}
    .macro  IN_OUT  in, out, r
ed_\in:
    bl      .Lin_c
    SET8    \r, r0
    NEXT    12
ed_\out:
    GET8    r1, \r
    b       .Lout_c
    .endm
    IN_OUT  40, 41, b
    IN_OUT  48, 49, c
    IN_OUT  50, 51, d
    IN_OUT  58, 59, e
    IN_OUT  60, 61, h
    IN_OUT  68, 69, l
    IN_OUT  78, 79, a
ed_70:                                      /* the flags only */
    bl      .Lin_c
    NEXT    12
ed_71:                                      /* OUT (C),0 */
    movs    r1, #0
.Lout_c:
    add     r2, r8, #1
    strh    r2, [r6, #Z80_AT_WZ]
    mov     r0, r8
    bl      Z80_OUT
    NEXT    12

    .macro  ADC_SBC sbc, adc, reg
ed_\sbc:
    .ifc    \reg, sp
    ldrh    r1, [r6, #Z80_AT_SP]
    .else
    mov     r1, \reg
    .endif
    b       .Lsbc16
ed_\adc:
    .ifc    \reg, sp
    ldrh    r1, [r6, #Z80_AT_SP]
    .else
    mov     r1, \reg
    .endif
    b       .Ladc16
    .endm
    ADC_SBC 42, 4a, r8
    ADC_SBC 52, 5a, r10
    ADC_SBC 62, 6a, r11
    ADC_SBC 72, 7a, sp
.Lsbc16:
    and     r3, r7, #Z80_CF
    sub     r2, r11, r1
    subs    r2, r2, r3
    movs    r3, #Z80_NF
    b       1f
.Ladc16:
    and     r3, r7, #Z80_CF
    add     r2, r11, r1
    adds    r2, r2, r3
    movs    r3, #0
1:  add     r0, r11, #1
    strh    r0, [r6, #Z80_AT_WZ]
    eor     r1, r1, r11                     /* the carry into each bit */
    eors    r1, r2
    ubfx    r0, r1, #12, #1
    orr     r3, r3, r0, lsl #4
    add     r1, r1, #0x8000                 /* as ALU_FLAGS, 8 bits up */
    ubfx    r0, r1, #16, #1
    orr     r3, r3, r0, lsl #2
    ubfx    r0, r2, #16, #1
    orrs    r3, r0
    ubfx    r0, r2, #8, #8
    and     r0, r0, #(Z80_SF | Z80_YF | Z80_XF)
    orrs    r3, r0
    uxth    r11, r2
    cmp     r11, #0
    it      eq
    orreq   r3, r3, #Z80_ZF
    SETF    r3
    NEXT    15

    .macro  LD16    store, load, reg
ed_\store:
    IMM16
    WRITE16_WZ \reg
    NEXT    20
ed_\load:
    IMM16
    READ16_WZ
    mov     \reg, r0
    NEXT    20
    .endm
    LD16    43, 4b, r8
    LD16    53, 5b, r10
    LD16    63, 6b, r11
ed_73:
    IMM16
    ldrh    r2, [r6, #Z80_AT_SP]
    str     r2, [sp, #S_OP]
    WRITE16_WZ r2, 1
    NEXT    20
ed_7b:
    IMM16
    READ16_WZ
    strh    r0, [r6, #Z80_AT_SP]
    NEXT    20

    .irp    n, 44, 4c, 54, 5c, 64, 6c, 74, 7c
    .set    ed_\n, .Lneg
    .endr
.Lneg:
    ubfx    r1, r7, #8, #8
    bic     r7, r7, #0xFF00                 /* 0 - A */
    TAKE    8
    b       .Lsub

    .irp    n, 45, 4d, 55, 5d, 65, 6d, 75, 7d
    .set    ed_\n, .Lretn
    .endr
.Lretn:
    POP16
    mov     r5, r0
    strh    r0, [r6, #Z80_AT_WZ]
    ldrb    r0, [r6, #Z80_AT_STATE]            /* IFF1 = IFF2 */
    ubfx    r1, r0, #1, #1                  /* Z80_IFF2 is bit 1 */
    bfi     r0, r1, #0, #1
    strb    r0, [r6, #Z80_AT_STATE]
    NEXT    14

    .macro  IM_N    mode, n0, n1, n2, n3
    .irp    n, \n0, \n1, \n2, \n3
    .ifnb   \n
    .set    ed_\n, .Lim_\mode
    .endif
    .endr
.Lim_\mode:
    movs    r0, #\mode
    strb    r0, [r6, #Z80_AT_IM]
    NEXT    8
    .endm
    IM_N    0, 46, 4e, 66, 6e
    IM_N    1, 56, 76
    IM_N    2, 5e, 7e

ed_47:                                      /* LD I,A */
    ubfx    r0, r7, #8, #8
    strb    r0, [r6, #Z80_AT_I]
    NEXT    9
ed_4f:                                      /* LD R,A */
    ubfx    r0, r7, #8, #8
    strb    r0, [r6, #Z80_AT_R]
    pkhbt   r7, r7, r0, lsl #16
    CLEARQ  r0
    NEXT    9
ed_57:                                      /* LD A,I */
    ldrb    r0, [r6, #Z80_AT_I]
    b       1f
ed_5f:                                      /* LD A,R */
    ldrb    r0, [r6, #Z80_AT_R]
    ubfx    r1, r7, #16, #7
    bfi     r0, r1, #0, #7
1:  and     r2, r7, #Z80_CF
    and     r1, r0, #(Z80_SF | Z80_YF | Z80_XF)
    orrs    r2, r1
    cmp     r0, #0
    it      eq
    orreq   r2, r2, #Z80_ZF
    ldrb    r1, [r6, #Z80_AT_STATE]            /* P is IFF2 */
    ubfx    r1, r1, #1, #1
    orr     r2, r2, r1, lsl #2
    orr     r2, r2, r0, lsl #8
    SETAF   r2
    NEXT    9

ed_67:                                      /* RRD */
    mov     r0, r11
    DREAD
    ubfx    r1, r7, #8, #8
    orr     r1, r0, r1, lsl #8              /* A:(HL) */
    bfi     r7, r0, #8, #4
    ubfx    r1, r1, #4, #8
    b       1f
ed_6f:                                      /* RLD */
    mov     r0, r11
    DREAD
    ubfx    r1, r7, #8, #4
    orr     r1, r1, r0, lsl #4
    lsrs    r0, r0, #4
    bfi     r7, r0, #8, #4
    uxtb    r1, r1
1:  add     r0, r11, #1
    strh    r0, [r6, #Z80_AT_WZ]
    mov     r0, r11
    DWRITE
    ubfx    r0, r7, #8, #8
    SZP_FAR r1, r0
    and     r2, r7, #Z80_CF
    orrs    r1, r2
    SETF    r1
    NEXT    18

/* F of LDI and its like, from S_VAL and BC; Z of the CPU: BC is 0 */
    .macro  COPY_FLAGS
    ldr     r0, [sp, #S_VAL]                /* X, Y: bits 3, 1 of A + value */
    add     r0, r0, r7, lsr #8
    and     r3, r7, #(Z80_SF | Z80_ZF | Z80_CF)
    and     r2, r0, #Z80_XF
    orrs    r3, r2
    ubfx    r2, r0, #1, #1
    orr     r3, r3, r2, lsl #5
    cmp     r8, #0
    it      ne
    orrne   r3, r3, #Z80_PF
    SETF    r3
    .endm

/* ---- Block instructions --------------------------------------------------------------------------- */

.Lblock:
    str     r0, [sp, #S_OP]
    ands    r1, r0, #3
    beq     .Lblock_ld
    cmp     r1, #2
    blo     .Lblock_cp
    beq     .Lblock_in

/* OUTI OUTD OTIR OTDR: B counts before the output */
    mov     r0, r11
    DREAD
    str     r0, [sp, #S_VAL]
    mov     r2, r0
    STEP
    sub     r8, r8, #0x100
    uxth    r8, r8
    add     r3, r8, r1
    strh    r3, [r6, #Z80_AT_WZ]
    add     r11, r11, r1
    uxth    r11, r11
    mov     r0, r8
    mov     r1, r2
    bl      Z80_OUT
    uxtb    r2, r11
    b       .Lblock_io_flags

.Lblock_in:                                 /* INI IND INIR INDR */
    mov     r0, r8
    bl      Z80_IN
    str     r0, [sp, #S_VAL]
    mov     r2, r0
    STEP
    add     r3, r8, r1
    strh    r3, [r6, #Z80_AT_WZ]
    mov     r0, r11
    add     r11, r11, r1
    uxth    r11, r11
    mov     r1, r2
    DWRITE
    sub     r8, r8, #0x100
    uxth    r8, r8
    ldrh    r2, [r6, #Z80_AT_WZ]             /* C + step */
    uxtb    r2, r2

.Lblock_io_flags:                           /* r2: C + step or L */
    ldr     r0, [sp, #S_VAL]
    adds    r2, r2, r0
    lsrs    r3, r0, #6
    and     r3, r3, #Z80_NF
    cmp     r2, #0xFF
    it      hi
    orrhi   r3, r3, #(Z80_HF | Z80_CF)
    lsr     r1, r8, #8                      /* B */
    and     r12, r1, #(Z80_SF | Z80_YF | Z80_XF)
    orr     r3, r3, r12
    cmp     r1, #0
    it      eq
    orreq   r3, r3, #Z80_ZF
    and     r2, r2, #7
    eors    r2, r1
    SZP_FAR r12, r2
    and     r12, r12, #Z80_PF
    orr     r3, r3, r12
    SETF    r3
    ldr     r2, [sp, #S_OP]
    tst     r2, #0x10
    beq     .Lblock_done
    cbz     r1, .Lblock_done
    /* repeating: H and P are disturbed by the counting of B */
    mov     r2, r1
    lsls    r3, r3, #31                     /* C */
    beq     3f
    bic     r7, r7, #Z80_HF
    tst     r0, #0x80
    beq     1f
    subs    r2, r1, #1
    tst     r1, #15
    b       2f
1:  adds    r2, r1, #1
    tst     r2, #15
2:  it      eq
    orreq   r7, r7, #Z80_HF
3:  and     r2, r2, #7
    SZP_FAR r3, r2
    and     r3, r3, #Z80_PF
    eor     r3, r3, #Z80_PF
    eors    r7, r3

/* back to the opcode, whose address shows in WZ, X and Y */
    .macro  BACK
    subs    r5, r5, #2
    adds    r1, r5, #1
    strh    r1, [r6, #Z80_AT_WZ]
    ubfx    r1, r5, #8, #8
    and     r1, r1, #(Z80_YF | Z80_XF)
    bic     r7, r7, #(Z80_YF | Z80_XF)
    orrs    r7, r1
    .endm
.Lrepeat:
    BACK
    NEXT    21
.Lblock_done:
    NEXT    16

.Lblock_ld:                                 /* LDI LDD LDIR LDDR */
    mov     r0, r11
    DREAD
    str     r0, [sp, #S_VAL]
    mov     r1, r0
    mov     r0, r10
    DWRITE
    STEP
    add     r11, r11, r1
    uxth    r11, r11
    add     r10, r10, r1
    uxth    r10, r10
    sub     r8, r8, #1
    uxth    r8, r8
    COPY_FLAGS
    beq     .Lblock_done
    ldr     r2, [sp, #S_OP]
    tst     r2, #0x10
    bne     .Lrepeat
    b       .Lblock_done
.Lblock_cp:                                 /* CPI CPD CPIR CPDR */
    mov     r0, r11
    DREAD
    ubfx    r2, r7, #8, #8
    subs    r3, r2, r0
    eors    r2, r0
    eors    r2, r3
    and     r2, r2, #Z80_HF
    uxtb    r3, r3                          /* A - value */
    STEP
    add     r11, r11, r1
    uxth    r11, r11
    ldrh    r0, [r6, #Z80_AT_WZ]
    add     r0, r0, r1
    strh    r0, [r6, #Z80_AT_WZ]
    sub     r8, r8, #1
    uxth    r8, r8
    sub     r0, r3, r2, lsr #4              /* X, Y: bits 3, 1 of this - H */
    and     r1, r7, #Z80_CF
    orrs    r2, r1
    orr     r2, r2, #Z80_NF
    and     r1, r3, #Z80_SF
    orrs    r2, r1
    and     r1, r0, #Z80_XF
    orrs    r2, r1
    ubfx    r1, r0, #1, #1
    orr     r2, r2, r1, lsl #5
    cmp     r3, #0
    it      eq
    orreq   r2, r2, #Z80_ZF
    cmp     r8, #0
    it      ne
    orrne   r2, r2, #Z80_PF
    SETF    r2
    beq     .Lblock_done
    cmp     r3, #0
    beq     .Lblock_done
    ldr     r2, [sp, #S_OP]
    tst     r2, #0x10
    bne     .Lrepeat
    b       .Lblock_done

/* LDIR and LDDR stay here for as long as they repeat. The CPU fetches both
 * opcodes again for each byte, and what it copies may have changed them. */
    .macro  COPY    name, op, step
.L\name:
#ifdef Z80_PAGE_TABLE
    subs    r5, r5, #2
    PAGE
    adds    r5, r5, #2
    adds    r3, r0, #1
    lsrs    r3, r3, #Z80_PAGE_SHIFT
#if Z80_PAGE_HOLES
    clz     r1, r1
    orrs    r3, r3, r1, lsr #5
#endif
    itt     ne                              /* not two bytes of one page */
    movne   r0, #\op
    bne     .Lblock
    str     r7, [sp, #S_AF]
    str     r5, [sp, #S_PC]
    str     r8, [sp, #S_CNT]
    mov     r5, r0                          /* r5: the offset of the opcode */
    movw    r7, #:lower16:Z80_PAGE_TABLE    /* r7: where its page is */
    movt    r7, #:upper16:Z80_PAGE_TABLE
    add     r7, r7, r2, lsl #2
#endif
1:  mov     r0, r11
    DREAD
    str     r0, [sp, #S_VAL]
    mov     r1, r0
    mov     r0, r10
    DWRITE
    add     r11, r11, #\step
    add     r10, r10, #\step
    uxth    r11, r11
    uxth    r10, r10
    subs    r8, r8, #1
    it      mi
    uxthmi  r8, r8
    beq     .Lcopied
    TAKE    21
    ble     .Lcopy_break
    ldrh    r0, [r6, #Z80_AT_IRQ]
    cmp     r0, #Z80_IRQ_NONE
    bne     .Lcopy_break
#ifdef Z80_PAGE_TABLE
    ldr     r0, [r7]
#if Z80_PAGE_HOLES
    cmp     r0, #0
    beq     .Lcopy_break
#endif
    movw    r1, #(0xED + (\op << 8))
    ldrh    r0, [r0, r5]
    cmp     r0, r1
    bne     .Lcopy_break
#else
    subs    r0, r5, #2
    uxth    r0, r0
    bl      Z80_READ
    cmp     r0, #0xED
    bne     .Lcopy_other
    subs    r0, r5, #1
    uxth    r0, r0
    bl      Z80_READ
    cmp     r0, #\op
    bne     .Lcopy_other_ed
    add     r7, r7, #0x20000
    subs    r0, r5, #1
    strh    r0, [r6, #Z80_AT_WZ]
#endif
#if Z80_M1_WAIT
    sub     r4, r4, #Z80_M1_WAIT
#endif
    b       1b
    .endm
    COPY    ldir, 0xB0, 1
    COPY    lddr, 0xB8, -1

/* AF and PC again, and R for the opcodes fetched meanwhile */
    .macro  COPY_LEAVE
#ifdef Z80_PAGE_TABLE
    ldr     r7, [sp, #S_AF]
    ldr     r1, [sp, #S_CNT]
    ldr     r5, [sp, #S_PC]
    sub     r1, r1, r8
    subs    r1, r1, #1
    uxth    r1, r1
    add     r7, r7, r1, lsl #17
#endif
    COPY_FLAGS
    .endm
.Lcopied:
    COPY_LEAVE
#ifdef Z80_PAGE_TABLE
    ldr     r0, [sp, #S_CNT]                /* WZ is from the last repeat */
    subs    r0, r0, #1
    uxth    r0, r0
    cmp     r0, r8
    itt     ne
    subne   r0, r5, #1
    strhne  r0, [r6, #Z80_AT_WZ]
#endif
    NEXT    16
.Lcopy_break:
    COPY_LEAVE
    BACK
    END
#ifndef Z80_PAGE_TABLE
/* another opcode there now, r0 */
.Lcopy_other:
    str     r0, [sp, #S_OP]
    COPY_LEAVE
    BACK
    ldr     r0, [sp, #S_OP]
    adds    r5, r5, #1
    add     r7, r7, #0x10000
    b       .Ldispatch
.Lcopy_other_ed:
    str     r0, [sp, #S_OP]
    COPY_LEAVE
    BACK
    ldr     r0, [sp, #S_OP]
    adds    r5, r5, #2
    add     r7, r7, #0x20000
#if Z80_M1_WAIT
    sub     r4, r4, #Z80_M1_WAIT
#endif
    b       .Led_dispatch
#endif

/* ---- DD and FD -------------------------------------------------------------------------------------- */

op_dd:
    add     r0, r6, #Z80_AT_IX
    b       1f
op_fd:
    add     r0, r6, #Z80_AT_IY
1:  str     r0, [sp, #S_XY]
    M1_MORE
    subs    r4, r4, #4
/* the opcodes that use HL, H, L or (HL); the others are those without prefix */
    .irp    n, 09, 19, 29, 39, 21, 22, 23, 2a, 2b, 24, 25, 26, 2c, 2d, 2e, 34, 35, 36
    .set    XY_\n, 1
    .endr
    .irp    n, 44, 45, 46, 4c, 4d, 4e, 54, 55, 56, 5c, 5d, 5e, 7c, 7d, 7e
    .set    XY_\n, 1
    .endr
    .irp    n, 60, 61, 62, 63, 65, 66, 67, 68, 69, 6a, 6b, 6c, 6e, 6f
    .set    XY_\n, 1
    .endr
    .irp    n, 70, 71, 72, 73, 74, 75, 77
    .set    XY_\n, 1
    .endr
    .irp    n, 84, 85, 86, 8c, 8d, 8e, 94, 95, 96, 9c, 9d, 9e
    .set    XY_\n, 1
    .endr
    .irp    n, a4, a5, a6, ac, ad, ae, b4, b5, b6, bc, bd, be
    .set    XY_\n, 1
    .endr
    .irp    n, cb, dd, e1, e3, e5, e9, f9, fd
    .set    XY_\n, 1
    .endr
    tbh     [pc, r0, lsl #1]
.Lxys:
    .macro  XY_ROW  hi
    .irpc   lo, 0123456789abcdef
    .ifdef  XY_\hi\lo
    .hword  (xy_\hi\lo - .Lxys) / 2
    .else
    .hword  (.Lxy_plain - .Lxys) / 2
    .endif
    .endr
    .endm
    .irpc   hi, 0123456789abcdef
    XY_ROW  \hi
    .endr
.Lxy_plain:
    b       .Ldispatch

/* Only the last prefix counts, the others are NOPs that hold off interrupts.
 * A chain may be endless: leave it when time is up, before this prefix. */
xy_dd:
    cmp     r4, #Z80_M1_WAIT                /* TAKE has not been yet */
    bgt     op_dd
    bl      .Lchain
    b       op_dd
xy_fd:
    cmp     r4, #Z80_M1_WAIT
    bgt     op_fd
    bl      .Lchain
    b       op_fd
.Lchain:                                    /* comes back if .Lhold is why */
    ldr     r0, [sp, #S_HOLD]
    adds    r4, r4, r0
    movs    r1, #0
    str     r1, [sp, #S_HOLD]
    cmp     r4, #Z80_M1_WAIT
    ble     1f
    subs    r4, r4, #1
    str     r4, [sp, #S_HOLD]
    movs    r4, #1
    bx      lr
1:  subs    r5, r5, #1
    sub     r7, r7, #0x10000
    b       .Lnext_delayed

    .macro  LDXY    rd
    ldr     \rd, [sp, #S_XY]
    ldrh    \rd, [\rd]
    .endm
    .macro  STXY    rs, tmp
    ldr     \tmp, [sp, #S_XY]
    strh    \rs, [\tmp]
    .endm

xy_21:
    IMM16
    STXY    r0, r1
    NEXTQ   10
xy_23:
    LDXY    r0
    adds    r0, r0, #1
    STXY    r0, r1
    NEXTQ   6
xy_2b:
    LDXY    r0
    subs    r0, r0, #1
    STXY    r0, r1
    NEXTQ   6
xy_09:
    mov     r1, r8
    b       1f
xy_19:
    mov     r1, r10
    b       1f
xy_29:
    LDXY    r1
    b       1f
xy_39:
    ldrh    r1, [r6, #Z80_AT_SP]
1:  LDXY    r0
    ADD16
    STXY    r0, r1
    NEXTQ   11
xy_22:
    IMM16
    LDXY    r2
    str     r2, [sp, #S_OP]
    WRITE16_WZ r2, 1
    NEXT    16
xy_2a:
    IMM16
    READ16_WZ
    STXY    r0, r1
    NEXT    16
xy_e1:
    POP16
    STXY    r0, r1
    NEXT    10
xy_e5:
    LDXY    r2
    str     r2, [sp, #S_OP]
    PUSH16  r2, 1
    NEXT    11
xy_e3:
    LDXY    r0
    bl      .Lex_sp
    STXY    r0, r1
    NEXT    19
xy_e9:
    LDXY    r5
    NEXTQ   4
xy_f9:
    LDXY    r0
    strh    r0, [r6, #Z80_AT_SP]
    NEXTQ   6

/* IXH is byte 1 of the pair, IXL byte 0 */
    .macro  XY_INCDECLD inc, dec, ld, byte
xy_\inc:
    ldr     r1, [sp, #S_XY]
    ldrb    r0, [r1, #\byte]
    adds    r2, r0, #1
    strb    r2, [r1, #\byte]
    TAKE    4
    b       .Linc_flags
xy_\dec:
    ldr     r1, [sp, #S_XY]
    ldrb    r0, [r1, #\byte]
    subs    r2, r0, #1
    strb    r2, [r1, #\byte]
    TAKE    4
    b       .Ldec_flags
xy_\ld:
    IMM8
    ldr     r1, [sp, #S_XY]
    strb    r0, [r1, #\byte]
    NEXTQ   7
    .endm
    XY_INCDECLD 24, 25, 26, 1
    XY_INCDECLD 2c, 2d, 2e, 0

    .macro  XY_LDFROM n, rd, byte
xy_\n:
    ldr     r1, [sp, #S_XY]
    ldrb    r0, [r1, #\byte]
    SET8    \rd, r0
    NEXTQ   4
    .endm
    XY_LDFROM 44, b, 1
    XY_LDFROM 45, b, 0
    XY_LDFROM 4c, c, 1
    XY_LDFROM 4d, c, 0
    XY_LDFROM 54, d, 1
    XY_LDFROM 55, d, 0
    XY_LDFROM 5c, e, 1
    XY_LDFROM 5d, e, 0
    XY_LDFROM 7c, a, 1
    XY_LDFROM 7d, a, 0

    .macro  XY_LDTO n, byte, rs
xy_\n:
    GET8    r0, \rs
    ldr     r1, [sp, #S_XY]
    strb    r0, [r1, #\byte]
    NEXTQ   4
    .endm
    XY_LDTO 60, 1, b
    XY_LDTO 61, 1, c
    XY_LDTO 62, 1, d
    XY_LDTO 63, 1, e
    XY_LDTO 67, 1, a
    XY_LDTO 68, 0, b
    XY_LDTO 69, 0, c
    XY_LDTO 6a, 0, d
    XY_LDTO 6b, 0, e
    XY_LDTO 6f, 0, a
xy_65:
    ldr     r1, [sp, #S_XY]
    ldrb    r0, [r1]
    strb    r0, [r1, #1]
    NEXTQ   4
xy_6c:
    ldr     r1, [sp, #S_XY]
    ldrb    r0, [r1, #1]
    strb    r0, [r1]
    NEXTQ   4

/* with (IX+d), H and L are the real ones */
    .macro  XY_LDMEM n, rd
xy_\n:
    EA
    DREAD
    SET8    \rd, r0
    NEXT    15
    .endm
    XY_LDMEM 46, b
    XY_LDMEM 4e, c
    XY_LDMEM 56, d
    XY_LDMEM 5e, e
    XY_LDMEM 66, h
    XY_LDMEM 6e, l
    XY_LDMEM 7e, a
    .macro  XY_STMEM n, rs
xy_\n:
    EA
    GET8    r1, \rs
    DWRITE
    NEXT    15
    .endm
    XY_STMEM 70, b
    XY_STMEM 71, c
    XY_STMEM 72, d
    XY_STMEM 73, e
    XY_STMEM 74, h
    XY_STMEM 75, l
    XY_STMEM 77, a
xy_36:
    EA
    IMM8
    mov     r1, r0
    ldrh    r0, [r6, #Z80_AT_WZ]
    DWRITE
    NEXT    15
xy_34:
    EA
    DREAD
    str     r0, [sp, #S_VAL]
    adds    r1, r0, #1
    uxtb    r1, r1
    ldrh    r0, [r6, #Z80_AT_WZ]
    DWRITE
    ldr     r0, [sp, #S_VAL]
    TAKE    19
    b       .Linc_flags
xy_35:
    EA
    DREAD
    str     r0, [sp, #S_VAL]
    subs    r1, r0, #1
    uxtb    r1, r1
    ldrh    r0, [r6, #Z80_AT_WZ]
    DWRITE
    ldr     r0, [sp, #S_VAL]
    TAKE    19
    b       .Ldec_flags

    .macro  XY_ALU  target, hi, lo, mem
xy_\hi:
    ldr     r1, [sp, #S_XY]
    ldrb    r1, [r1, #1]
    TAKE    4
    b       \target
xy_\lo:
    ldr     r1, [sp, #S_XY]
    ldrb    r1, [r1]
    TAKE    4
    b       \target
xy_\mem:
    EA
    DREAD
    mov     r1, r0
    TAKE    15
    b       \target
    .endm
    XY_ALU  .Ladd, 84, 85, 86
    XY_ALU  .Ladc, 8c, 8d, 8e
    XY_ALU  .Lsub, 94, 95, 96
    XY_ALU  .Lsbc, 9c, 9d, 9e
    XY_ALU  .Land, a4, a5, a6
    XY_ALU  .Lxor, ac, ad, ae
    XY_ALU  .Lor,  b4, b5, b6
    XY_ALU  .Lcp,  bc, bd, be

/* DD CB d op: neither d nor op is an M1 cycle; the result also goes to a
 * register, unless its field is 6 */
xy_cb:
    EA
    IMM8
    str     r0, [sp, #S_OP]
    ldrh    r0, [r6, #Z80_AT_WZ]
    DREAD
    ldr     r3, [sp, #S_OP]
    ubfx    r1, r3, #6, #2
    cmp     r1, #1
    beq     1f
    bl      .Lcb_do
    str     r0, [sp, #S_VAL]
    mov     r1, r0
    ldrh    r0, [r6, #Z80_AT_WZ]
    DWRITE
    ldr     r3, [sp, #S_OP]
    ldr     r0, [sp, #S_VAL]
    and     r3, r3, #7
    tbb     [pc, r3]
.Lxycb:
    .byte   (.Lxycb_b - .Lxycb) / 2, (.Lxycb_c - .Lxycb) / 2
    .byte   (.Lxycb_d - .Lxycb) / 2, (.Lxycb_e - .Lxycb) / 2
    .byte   (.Lxycb_h - .Lxycb) / 2, (.Lxycb_l - .Lxycb) / 2
    .byte   (.Lxycb_m - .Lxycb) / 2, (.Lxycb_a - .Lxycb) / 2
    .irpc   r, bcdehla
.Lxycb_\r:
    SET8    \r, r0
    NEXT    19
    .endr
.Lxycb_m:
    NEXT    19
1:  ldrb    r12, [r6, #(Z80_AT_WZ + 1)]
    bl      .Lbit
    NEXT    16

    .size   Z80_RUN_NAME, . - Z80_RUN_NAME
