/*
 * z80-core - the interpreter in portable C
 *
 * Copyright (c) 2026 Mikhail Matveev <xtreme@rh1.tech>
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * Opcodes are decoded by their bit fields, as the Zilog manual lays them
 * out: x = op[7:6], y = op[5:3], z = op[2:0]. One function executes the
 * unprefixed and the DD/FD-prefixed sets; it is inlined twice, so that the
 * unprefixed copy has no trace of the index registers.
 */
#include "z80_core.h"

#ifdef Z80_LOCKSTEP          /* tests/test_diff.c links both cores */
#define Z80_RUN_NAME z80_core_run_c
int z80_core_run_c(z80_t *z, int cycles);
#else
#define Z80_RUN_NAME z80_core_run
#endif
#ifndef Z80_FAST            /* e.g. __attribute__((section(".time_critical"))) */
#define Z80_FAST
#endif
#if defined(__GNUC__)
#define ALWAYS_INLINE static inline __attribute__((always_inline))
#else
#define ALWAYS_INLINE static inline
#endif

#define CF Z80_CF
#define NF Z80_NF
#define PF Z80_PF
#define XF Z80_XF
#define HF Z80_HF
#define YF Z80_YF
#define ZF Z80_ZF
#define SF Z80_SF

#define rA z->af.hi
#define rF z->af.lo
#define rB z->bc.hi
#define rC z->bc.lo
#define rBC z->bc.w
#define rDE z->de.w
#define rHL z->hl.w
#define rSP z->sp.w
#define rPC z->pc.w
#define rWZ z->wz.w

/* the same z in the eight values of y */
#define CASEY(n) case (n): case (n)+8: case (n)+16: case (n)+24: \
                 case (n)+32: case (n)+40: case (n)+48: case (n)+56

/* ---- Bus --------------------------------------------------------------- */

#ifdef Z80_PAGE_TABLE
extern uint8_t *Z80_PAGE_TABLE[];
#define FETCH(a) (Z80_PAGE_TABLE[(a) >> Z80_PAGE_SHIFT][(a) & ((1u << Z80_PAGE_SHIFT) - 1)])
#else
#define FETCH(a) Z80_READ(a)
#endif

ALWAYS_INLINE uint8_t imm8(z80_t *z)
{
    const uint16_t a = rPC++;
    return FETCH(a);
}

ALWAYS_INLINE uint16_t imm16(z80_t *z)
{
    const uint8_t lo = imm8(z);
    return (uint16_t)(lo | (imm8(z) << 8));
}

ALWAYS_INLINE void swap(z80_pair *a, z80_pair *b)
{
    const uint16_t t = a->w;
    a->w = b->w;
    b->w = t;
}

ALWAYS_INLINE void bump_r(z80_t *z, int n)
{
    z->r ^= (uint8_t)((z->r ^ (z->r + n)) & 0x7F);      /* bit 7 does not count */
}

ALWAYS_INLINE uint8_t opcode(z80_t *z)
{
    bump_r(z, 1);
    return imm8(z);
}

static Z80_FAST uint16_t read16(uint16_t a)
{
    const uint8_t lo = Z80_READ(a);
    return (uint16_t)(lo | (Z80_READ((uint16_t)(a + 1)) << 8));
}

static Z80_FAST void write16(uint16_t a, uint16_t v)
{
    Z80_WRITE(a, (uint8_t)v);
    Z80_WRITE((uint16_t)(a + 1), (uint8_t)(v >> 8));
}

/* the high byte goes first, to the higher address */
static Z80_FAST void push(z80_t *z, uint16_t v)
{
    const uint16_t top = rSP;
    Z80_WRITE((uint16_t)(top - 1), (uint8_t)(v >> 8));
    Z80_WRITE((uint16_t)(top - 2), (uint8_t)v);
    rSP = (uint16_t)(top - 2);
}

static Z80_FAST uint16_t pop(z80_t *z)
{
    const uint16_t v = read16(rSP);
    rSP = (uint16_t)(rSP + 2);
    return v;
}

/* ---- Arithmetic --------------------------------------------------------- */

/*
 * Q: the CPU remembers whether an instruction has written F; SCF and CCF of
 * the next one depend on it. Bit 0 of z->q is this instruction, bit 1 the
 * one before. POP AF and EX AF,AF' are no writes of flags.
 */
ALWAYS_INLINE void set_f(z80_t *z, unsigned f)
{
    z->af.lo = (uint8_t)f;
    z->q |= 1;
}

ALWAYS_INLINE unsigned even_parity(unsigned v)     /* PF if even */
{
    v ^= v >> 4;
    return ((0x9669u >> (v & 15)) & 1) << 2;
}

/* S, Z, Y, X from the value and P from its parity */
ALWAYS_INLINE uint8_t szp(uint8_t v)
{
    return (uint8_t)((v & (SF | YF | XF)) | (v ? 0 : ZF) | even_parity(v));
}

/*
 * a ^ b ^ result has the carry into each bit: bit 4 is H, bit 8 the carry
 * out, and overflow is the carry into bit 7 differing from the carry out.
 */
ALWAYS_INLINE uint8_t add_flags(unsigned a, unsigned b, unsigned r)
{
    const unsigned c = a ^ b ^ r;
    return (uint8_t)((r & (SF | YF | XF)) | ((r & 0xFF) ? 0 : ZF) | (c & HF)
                     | (((c + 0x80) >> 6) & PF) | ((r >> 8) & CF));
}

ALWAYS_INLINE void alu(z80_t *z, unsigned op, uint8_t b)
{
    const unsigned a = rA;
    unsigned r;

    switch (op) {
    case 0: r = a + b;              set_f(z, add_flags(a, b, r)); break;
    case 1: r = a + b + (rF & CF);  set_f(z, add_flags(a, b, r)); break;
    case 2: r = a - b;              set_f(z, add_flags(a, b, r) | NF); break;
    case 3: r = a - b - (rF & CF);  set_f(z, add_flags(a, b, r) | NF); break;
    case 4: r = a & b;              set_f(z, szp((uint8_t)r) | HF); break;
    case 5: r = a ^ b;              set_f(z, szp((uint8_t)r)); break;
    case 6: r = a | b;              set_f(z, szp((uint8_t)r)); break;
    default:                        /* CP: X and Y are the operand's */
        set_f(z, (add_flags(a, b, a - b) & ~(YF | XF)) | (b & (YF | XF)) | NF);
        return;
    }
    rA = (uint8_t)r;
}

/* INC and DEC are an addition and a subtraction of 1 that spare the carry */
ALWAYS_INLINE uint8_t inc8(z80_t *z, uint8_t v)
{
    const unsigned r = v + 1u;
    set_f(z, (add_flags(v, 1, r) & ~CF) | (rF & CF));
    return (uint8_t)r;
}

ALWAYS_INLINE uint8_t dec8(z80_t *z, uint8_t v)
{
    const unsigned r = v - 1u;
    set_f(z, (add_flags(v, 1, r) & ~CF) | NF | (rF & CF));
    return (uint8_t)r;
}

ALWAYS_INLINE uint16_t add16(z80_t *z, uint16_t a, uint16_t b)
{
    const uint32_t r = (uint32_t)a + b;
    rWZ = (uint16_t)(a + 1);
    set_f(z, (rF & (SF | ZF | PF)) | ((r >> 8) & (YF | XF))
                   | (((a ^ b ^ r) >> 8) & HF) | (r >> 16));
    return (uint16_t)r;
}

static Z80_FAST void adc_sbc16(z80_t *z, uint16_t b, int subtract)
{
    const uint32_t a = rHL, c = rF & CF;
    const uint32_t r = subtract ? a - b - c : a + b + c;
    const uint32_t x = a ^ b ^ r;

    rWZ = (uint16_t)(a + 1);
    set_f(z, ((r >> 8) & (SF | YF | XF)) | ((r & 0xFFFF) ? 0 : ZF)
                   | ((x >> 8) & HF) | (((x + 0x8000) >> 14) & PF)
                   | ((r >> 16) & CF) | (subtract ? NF : 0));
    rHL = (uint16_t)r;
}

static Z80_FAST void daa(z80_t *z)
{
    const uint8_t a = rA;
    uint8_t fix = 0, carry = rF & CF, r;

    if ((rF & HF) || (a & 15) > 9) fix = 0x06;
    if (carry || a > 0x99) { fix |= 0x60; carry = CF; }
    r = (uint8_t)((rF & NF) ? a - fix : a + fix);
    set_f(z, szp(r) | (rF & NF) | carry | ((a ^ r) & HF));
    rA = r;
}

ALWAYS_INLINE int condition(const z80_t *z, unsigned y)
{
    static const uint8_t mask[4] = { ZF, CF, PF, SF };
    return ((rF & mask[y >> 1]) != 0) == (y & 1);
}

/* ---- CB: rotates, shifts and bits ---------------------------------------- */

static Z80_FAST uint8_t rotate(z80_t *z, unsigned y, uint8_t v)
{
    unsigned r, c;

    switch (y) {
    case 0:  c = v >> 7; r = (v << 1) | c; break;                /* RLC */
    case 1:  c = v & 1;  r = (v >> 1) | (c << 7); break;         /* RRC */
    case 2:  c = v >> 7; r = (v << 1) | (rF & CF); break;        /* RL  */
    case 3:  c = v & 1;  r = (v >> 1) | ((rF & CF) << 7); break; /* RR  */
    case 4:  c = v >> 7; r = v << 1; break;                      /* SLA */
    case 5:  c = v & 1;  r = (v >> 1) | (v & 0x80); break;       /* SRA */
    case 6:  c = v >> 7; r = (v << 1) | 1; break;                /* SLL */
    default: c = v & 1;  r = v >> 1; break;                      /* SRL */
    }
    set_f(z, szp((uint8_t)r) | c);
    return (uint8_t)r;
}

/* BIT: X and Y come from `xy`, not from the bit tested */
ALWAYS_INLINE void bit_test(z80_t *z, unsigned y, uint8_t v, uint8_t xy)
{
    const unsigned r = v & (1u << y);
    set_f(z, (rF & CF) | HF | (r & SF) | (r ? 0 : ZF | PF) | (xy & (YF | XF)));
}

ALWAYS_INLINE uint8_t cb_result(z80_t *z, unsigned op, uint8_t v)
{
    const unsigned y = (op >> 3) & 7;
    if (op < 0x40) return rotate(z, y, v);
    if (op < 0xC0) return (uint8_t)(v & ~(1u << y));
    return (uint8_t)(v | (1u << y));
}

ALWAYS_INLINE uint8_t *reg8(z80_t *z, unsigned n)
{
    switch (n) {
    case 0:  return &z->bc.hi;
    case 1:  return &z->bc.lo;
    case 2:  return &z->de.hi;
    case 3:  return &z->de.lo;
    case 4:  return &z->hl.hi;
    case 5:  return &z->hl.lo;
    default: return &z->af.hi;
    }
}

static Z80_FAST int exec_cb(z80_t *z)
{
    const uint8_t op = opcode(z);

    if ((op & 7) != 6) {
        uint8_t *r = reg8(z, op & 7);
        if ((op >> 6) == 1) bit_test(z, (op >> 3) & 7, *r, *r);
        else *r = cb_result(z, op, *r);
        return 8 + Z80_M1_WAIT;
    }
    if ((op >> 6) == 1) {
        bit_test(z, (op >> 3) & 7, Z80_READ(rHL), z->wz.hi);
        return 12 + Z80_M1_WAIT;
    }
    Z80_WRITE(rHL, cb_result(z, op, Z80_READ(rHL)));
    return 15 + Z80_M1_WAIT;
}

/* DD CB d op: always on (IX+d), the result also goes to a register */
static Z80_FAST int exec_index_cb(z80_t *z, uint16_t index)
{
    const uint16_t a = (uint16_t)(index + (int8_t)imm8(z));
    const uint8_t op = imm8(z);     /* not an M1 cycle: R stays */
    const uint8_t v = Z80_READ(a);
    uint8_t r;

    rWZ = a;
    if ((op >> 6) == 1) {
        bit_test(z, (op >> 3) & 7, v, (uint8_t)(a >> 8));
        return 16;
    }
    r = cb_result(z, op, v);
    Z80_WRITE(a, r);
    if ((op & 7) != 6) *reg8(z, op & 7) = r;
    return 19;
}

/* ---- ED ----------------------------------------------------------------- */

/*
 * A block instruction that repeats goes back to its own opcode; the CPU
 * leaves traces of that address in WZ and in the X and Y flags.
 */
ALWAYS_INLINE int repeat(z80_t *z)
{
    rPC = (uint16_t)(rPC - 2);
    rWZ = (uint16_t)(rPC + 1);
    set_f(z, (rF & ~(YF | XF)) | (z->pc.hi & (YF | XF)));
    return 5;
}

/* INxx/OTxx repeating: H and P are disturbed by the counting of B as well */
static Z80_FAST int repeat_io(z80_t *z, uint8_t v)
{
    unsigned p, h = 0;

    if (rF & CF) {
        if (v & 0x80) { p = rB - 1u; h = (rB & 15) == 0; }
        else          { p = rB + 1u; h = (rB & 15) == 15; }
    } else {
        p = rB;
    }
    set_f(z, (rF & ~HF) ^ (even_parity(p & 7) ^ PF));
    if (h) set_f(z, rF | HF);
    return repeat(z);
}

static Z80_FAST void block_io_flags(z80_t *z, uint8_t v, unsigned k)
{
    k += v;
    set_f(z, (rB & (SF | YF | XF)) | (rB ? 0 : ZF) | ((v >> 6) & NF)
                   | (k > 255 ? HF | CF : 0) | even_parity((k & 7) ^ rB));
}

static Z80_FAST int exec_block(z80_t *z, uint8_t op)
{
    const int step = (op & 8) ? -1 : 1;
    const int repeats = op & 0x10;
    uint8_t v;
    unsigned n;

    switch (op & 3) {
    case 0:                                         /* LDI LDD LDIR LDDR */
        v = Z80_READ(rHL);
        Z80_WRITE(rDE, v);
        rHL = (uint16_t)(rHL + step);
        rDE = (uint16_t)(rDE + step);
        rBC--;
        n = (unsigned)(rA + v);
        set_f(z, (rF & (SF | ZF | CF)) | (n & XF) | ((n << 4) & YF) | (rBC ? PF : 0));
        if (repeats && rBC) return 16 + repeat(z);
        return 16;
    case 1: {                                       /* CPI CPD CPIR CPDR */
        uint8_t r, half;
        v = Z80_READ(rHL);
        r = (uint8_t)(rA - v);
        half = (rA ^ v ^ r) & HF;
        rHL = (uint16_t)(rHL + step);
        rWZ = (uint16_t)(rWZ + step);
        rBC--;
        n = (unsigned)(r - (half >> 4));
        set_f(z, (rF & CF) | NF | half | (r & SF) | (r ? 0 : ZF)
                       | (n & XF) | ((n << 4) & YF) | (rBC ? PF : 0));
        if (repeats && rBC && r) return 16 + repeat(z);
        return 16;
    }
    case 2:                                         /* INI IND INIR INDR */
        v = Z80_IN(rBC);
        rWZ = (uint16_t)(rBC + step);
        Z80_WRITE(rHL, v);
        rB--;
        rHL = (uint16_t)(rHL + step);
        block_io_flags(z, v, (uint8_t)(rC + step));
        break;
    default:                                        /* OUTI OUTD OTIR OTDR */
        v = Z80_READ(rHL);
        rB--;
        rWZ = (uint16_t)(rBC + step);
        Z80_OUT(rBC, v);
        rHL = (uint16_t)(rHL + step);
        block_io_flags(z, v, z->hl.lo);
        break;
    }
    if (repeats && rB) return 16 + repeat_io(z, v);
    return 16;
}

static Z80_FAST int exec_ed(z80_t *z)
{
    static const uint8_t modes[8] = { 0, 0, 1, 2, 0, 0, 1, 2 };
    const uint8_t op = opcode(z);
    const unsigned y = (op >> 3) & 7;
    z80_pair *const pairs[4] = { &z->bc, &z->de, &z->hl, &z->sp };
    uint8_t v;
    uint16_t a;

    if ((op & 0xE4) == 0xA0) return exec_block(z, op) + Z80_M1_WAIT;
#ifdef Z80_HOOK_OPCODE
    if (op == Z80_HOOK_OPCODE) {
        z->q = 0;
        Z80_HOOK(z);
        return 8 + Z80_M1_WAIT;
    }
#endif
    if ((op >> 6) != 1) return 8 + Z80_M1_WAIT;     /* no operation */

    switch (op & 7) {
    case 0:                                         /* IN r,(C) */
        rWZ = (uint16_t)(rBC + 1);
        v = Z80_IN(rBC);
        set_f(z, (rF & CF) | szp(v));
        if (y != 6) *reg8(z, y) = v;                /* y = 6: flags only */
        return 12 + Z80_M1_WAIT;
    case 1:                                         /* OUT (C),r */
        rWZ = (uint16_t)(rBC + 1);
        Z80_OUT(rBC, y == 6 ? 0 : *reg8(z, y));
        return 12 + Z80_M1_WAIT;
    case 2:                                         /* SBC/ADC HL,rr */
        adc_sbc16(z, pairs[y >> 1]->w, !(y & 1));
        return 15 + Z80_M1_WAIT;
    case 3:                                         /* LD (nn),rr / LD rr,(nn) */
        a = imm16(z);
        rWZ = (uint16_t)(a + 1);
        if (y & 1) pairs[y >> 1]->w = read16(a);
        else write16(a, pairs[y >> 1]->w);
        return 20 + Z80_M1_WAIT;
    case 4: {                                       /* NEG */
        const uint8_t b = rA;
        rA = 0;
        alu(z, 2, b);
        return 8 + Z80_M1_WAIT;
    }
    case 5:                                         /* RETN, RETI */
        rPC = rWZ = pop(z);
        z->state = (uint8_t)((z->state & ~Z80_IFF1) | ((z->state & Z80_IFF2) ? Z80_IFF1 : 0));
        return 14 + Z80_M1_WAIT;
    case 6:
        z->im = modes[y];
        return 8 + Z80_M1_WAIT;
    default:
        break;
    }

    switch (y) {
    case 0: z->i = rA; return 9 + Z80_M1_WAIT;
    case 1: z->r = rA; return 9 + Z80_M1_WAIT;
    case 2:
    case 3:
        rA = (y == 2) ? z->i : z->r;
        set_f(z, (rF & CF) | (szp(rA) & ~PF) | ((z->state & Z80_IFF2) ? PF : 0));
        return 9 + Z80_M1_WAIT;
    case 4:                                         /* RRD */
    case 5:                                         /* RLD */
        v = Z80_READ(rHL);
        rWZ = (uint16_t)(rHL + 1);
        if (y == 4) {
            Z80_WRITE(rHL, (uint8_t)((rA << 4) | (v >> 4)));
            rA = (uint8_t)((rA & 0xF0) | (v & 15));
        } else {
            Z80_WRITE(rHL, (uint8_t)((v << 4) | (rA & 15)));
            rA = (uint8_t)((rA & 0xF0) | (v >> 4));
        }
        set_f(z, (rF & CF) | szp(rA));
        return 18 + Z80_M1_WAIT;
    default:
        return 8 + Z80_M1_WAIT;
    }
}

/* ---- The unprefixed and the DD/FD sets ------------------------------------ */

/*
 * xy is HL, or IX/IY when `indexed`; `indexed` is a constant in each copy.
 * Returns the T-states without those of the prefix and of the first M1's
 * wait, which the callers count.
 */
ALWAYS_INLINE int exec_op(z80_t *z, const uint8_t op, z80_pair *xy, const int indexed)
{
    const unsigned y = (op >> 3) & 7;
    uint16_t a;
    uint8_t v;

/* the operand of (HL), or (IX+d) and its 8 T-states */
#define EA() (indexed ? (rWZ = (uint16_t)(xy->w + (int8_t)imm8(z))) : rHL)
#define EA_CYCLES (indexed ? 8 : 0)

    switch (op) {
    /* ---- x = 0 ---- */
    case 0x00: return 4;
    case 0x08: swap(&z->af, &z->af_alt); return 4;
    case 0x10:                                      /* DJNZ */
        v = imm8(z);
        if (--rB == 0) return 8;
        rPC = rWZ = (uint16_t)(rPC + (int8_t)v);
        return 13;
    case 0x18:
        v = imm8(z);
        rPC = rWZ = (uint16_t)(rPC + (int8_t)v);
        return 12;
    case 0x20: case 0x28: case 0x30: case 0x38:
        v = imm8(z);
        if (!condition(z, y & 3)) return 7;
        rPC = rWZ = (uint16_t)(rPC + (int8_t)v);
        return 12;

    case 0x01: rBC = imm16(z); return 10;
    case 0x11: rDE = imm16(z); return 10;
    case 0x21: xy->w = imm16(z); return 10;
    case 0x31: rSP = imm16(z); return 10;
    case 0x09: xy->w = add16(z, xy->w, rBC); return 11;
    case 0x19: xy->w = add16(z, xy->w, rDE); return 11;
    case 0x29: xy->w = add16(z, xy->w, xy->w); return 11;
    case 0x39: xy->w = add16(z, xy->w, rSP); return 11;

    case 0x02: case 0x12:                           /* LD (BC),A / LD (DE),A */
        a = (op == 0x02) ? rBC : rDE;
        Z80_WRITE(a, rA);
        rWZ = (uint16_t)((rA << 8) | ((a + 1) & 0xFF));
        return 7;
    case 0x0A: case 0x1A:
        a = (op == 0x0A) ? rBC : rDE;
        rA = Z80_READ(a);
        rWZ = (uint16_t)(a + 1);
        return 7;
    case 0x22: a = imm16(z); write16(a, xy->w); rWZ = (uint16_t)(a + 1); return 16;
    case 0x2A: a = imm16(z); xy->w = read16(a); rWZ = (uint16_t)(a + 1); return 16;
    case 0x32:
        a = imm16(z);
        Z80_WRITE(a, rA);
        rWZ = (uint16_t)((rA << 8) | ((a + 1) & 0xFF));
        return 13;
    case 0x3A: a = imm16(z); rA = Z80_READ(a); rWZ = (uint16_t)(a + 1); return 13;

    case 0x03: rBC++; return 6;
    case 0x13: rDE++; return 6;
    case 0x23: xy->w++; return 6;
    case 0x33: rSP++; return 6;
    case 0x0B: rBC--; return 6;
    case 0x1B: rDE--; return 6;
    case 0x2B: xy->w--; return 6;
    case 0x3B: rSP--; return 6;

#define INC_DEC_LD(base, reg) \
    case (base) + 4: reg = inc8(z, reg); return 4; \
    case (base) + 5: reg = dec8(z, reg); return 4; \
    case (base) + 6: reg = imm8(z); return 7;
    INC_DEC_LD(0x00, z->bc.hi)
    INC_DEC_LD(0x08, z->bc.lo)
    INC_DEC_LD(0x10, z->de.hi)
    INC_DEC_LD(0x18, z->de.lo)
    INC_DEC_LD(0x20, xy->hi)
    INC_DEC_LD(0x28, xy->lo)
    INC_DEC_LD(0x38, rA)
#undef INC_DEC_LD
    case 0x34: a = EA(); Z80_WRITE(a, inc8(z, Z80_READ(a))); return 11 + EA_CYCLES;
    case 0x35: a = EA(); Z80_WRITE(a, dec8(z, Z80_READ(a))); return 11 + EA_CYCLES;
    case 0x36:                                      /* d is before n */
        a = EA();
        Z80_WRITE(a, imm8(z));
        return indexed ? 15 : 10;

    case 0x07:                                      /* RLCA */
        rA = (uint8_t)((rA << 1) | (rA >> 7));
        set_f(z, (rF & (SF | ZF | PF)) | (rA & (YF | XF | CF)));
        return 4;
    case 0x0F:                                      /* RRCA */
        v = rA & CF;
        rA = (uint8_t)((rA >> 1) | (v << 7));
        set_f(z, (rF & (SF | ZF | PF)) | (rA & (YF | XF)) | v);
        return 4;
    case 0x17:                                      /* RLA */
        v = rA >> 7;
        rA = (uint8_t)((rA << 1) | (rF & CF));
        set_f(z, (rF & (SF | ZF | PF)) | (rA & (YF | XF)) | v);
        return 4;
    case 0x1F:                                      /* RRA */
        v = rA & CF;
        rA = (uint8_t)((rA >> 1) | (rF << 7));
        set_f(z, (rF & (SF | ZF | PF)) | (rA & (YF | XF)) | v);
        return 4;
    case 0x27: daa(z); return 4;
    case 0x2F:                                      /* CPL */
        rA = (uint8_t)~rA;
        set_f(z, (rF & (SF | ZF | PF | CF)) | HF | NF | (rA & (YF | XF)));
        return 4;
    case 0x37:                                      /* SCF */
        v = (z->q & 2) ? rA : (uint8_t)(rA | rF);
        set_f(z, (rF & (SF | ZF | PF)) | (v & (YF | XF)) | CF);
        return 4;
    case 0x3F:                                      /* CCF: H is the old carry */
        v = (z->q & 2) ? rA : (uint8_t)(rA | rF);
        set_f(z, (rF & (SF | ZF | PF)) | (v & (YF | XF)) | ((rF & CF) ? HF : CF));
        return 4;

    /* ---- x = 1: LD r,r' ---- */
#define LD_FROM(reg, n) \
    case 0x40 + (n): z->bc.hi = reg; return 4; \
    case 0x48 + (n): z->bc.lo = reg; return 4; \
    case 0x50 + (n): z->de.hi = reg; return 4; \
    case 0x58 + (n): z->de.lo = reg; return 4; \
    case 0x60 + (n): xy->hi = reg; return 4; \
    case 0x68 + (n): xy->lo = reg; return 4; \
    case 0x78 + (n): rA = reg; return 4;
    LD_FROM(z->bc.hi, 0)
    LD_FROM(z->bc.lo, 1)
    LD_FROM(z->de.hi, 2)
    LD_FROM(z->de.lo, 3)
    LD_FROM(xy->hi, 4)
    LD_FROM(xy->lo, 5)
    LD_FROM(rA, 7)
#undef LD_FROM
    /* with a memory operand H and L are the real ones, prefixed or not */
    case 0x46: case 0x4E: case 0x56: case 0x5E: case 0x66: case 0x6E: case 0x7E:
        v = Z80_READ(EA());
        *reg8(z, y) = v;
        return 7 + EA_CYCLES;
    case 0x70: case 0x71: case 0x72: case 0x73: case 0x74: case 0x75: case 0x77:
        a = EA();
        Z80_WRITE(a, *reg8(z, op & 7));
        return 7 + EA_CYCLES;
    case 0x76: z->state |= Z80_HALTED; return 4;

    /* ---- x = 2: ALU on A ---- */
#define ALU(base, n) \
    case (base) + 0: alu(z, n, z->bc.hi); return 4; \
    case (base) + 1: alu(z, n, z->bc.lo); return 4; \
    case (base) + 2: alu(z, n, z->de.hi); return 4; \
    case (base) + 3: alu(z, n, z->de.lo); return 4; \
    case (base) + 4: alu(z, n, xy->hi); return 4; \
    case (base) + 5: alu(z, n, xy->lo); return 4; \
    case (base) + 6: alu(z, n, Z80_READ(EA())); return 7 + EA_CYCLES; \
    case (base) + 7: alu(z, n, rA); return 4; \
    case (base) + 0x46: alu(z, n, imm8(z)); return 7;   /* ALU A,n */
    ALU(0x80, 0)
    ALU(0x88, 1)
    ALU(0x90, 2)
    ALU(0x98, 3)
    ALU(0xA0, 4)
    ALU(0xA8, 5)
    ALU(0xB0, 6)
    ALU(0xB8, 7)
#undef ALU

    /* ---- x = 3 ---- */
    CASEY(0xC0):                                    /* RET cc */
        if (!condition(z, y)) return 5;
        rPC = rWZ = pop(z);
        return 11;
    CASEY(0xC2):                                    /* JP cc,nn */
        rWZ = imm16(z);
        if (condition(z, y)) rPC = rWZ;
        return 10;
    CASEY(0xC4):                                    /* CALL cc,nn */
        rWZ = imm16(z);
        if (!condition(z, y)) return 10;
        push(z, rPC);
        rPC = rWZ;
        return 17;
    CASEY(0xC7):                                    /* RST */
        push(z, rPC);
        rPC = rWZ = op & 0x38;
        return 11;

    case 0xC1: rBC = pop(z); return 10;
    case 0xD1: rDE = pop(z); return 10;
    case 0xE1: xy->w = pop(z); return 10;
    case 0xF1: z->af.w = pop(z); return 10;
    case 0xC5: push(z, rBC); return 11;
    case 0xD5: push(z, rDE); return 11;
    case 0xE5: push(z, xy->w); return 11;
    case 0xF5: push(z, z->af.w); return 11;

    case 0xC3: rPC = rWZ = imm16(z); return 10;
    case 0xC9: rPC = rWZ = pop(z); return 10;
    case 0xCD:
        rWZ = imm16(z);
        push(z, rPC);
        rPC = rWZ;
        return 17;
    case 0xE9: rPC = xy->w; return 4;
    case 0xF9: rSP = xy->w; return 6;

    case 0xD9:                                      /* EXX */
        swap(&z->bc, &z->bc_alt);
        swap(&z->de, &z->de_alt);
        swap(&z->hl, &z->hl_alt);
        return 4;
    case 0xEB: swap(&z->de, &z->hl); return 4;   /* HL even if prefixed */
    case 0xE3:                                      /* EX (SP),HL */
        a = read16(rSP);
        Z80_WRITE((uint16_t)(rSP + 1), xy->hi);
        Z80_WRITE(rSP, xy->lo);
        xy->w = rWZ = a;
        return 19;

    case 0xD3:                                      /* OUT (n),A */
        v = imm8(z);
        Z80_OUT((uint16_t)((rA << 8) | v), rA);
        rWZ = (uint16_t)((rA << 8) | ((v + 1) & 0xFF));
        return 11;
    case 0xDB:                                      /* IN A,(n) */
        a = (uint16_t)((rA << 8) | imm8(z));
        rA = Z80_IN(a);
        rWZ = (uint16_t)(a + 1);
        return 11;

    case 0xF3: z->state &= (uint8_t)~(Z80_IFF1 | Z80_IFF2); return 4;
    case 0xFB: z->state |= Z80_IFF1 | Z80_IFF2 | Z80_SHIELD; return 4;

    case 0xCB: return indexed ? exec_index_cb(z, xy->w) : exec_cb(z);
    case 0xED: return exec_ed(z);
    default:   return 0;                            /* DD, FD: see exec_index() */
    }
#undef EA
#undef EA_CYCLES
}

static Z80_FAST int exec_index(z80_t *z, uint8_t op, const int cycles)
{
    int spent = 0;

    z->q = 0;                       /* a prefix hides the last write of F */
    for (;;) {
        z80_pair *const xy = (op == 0xDD) ? &z->ix : &z->iy;

        op = opcode(z);
        spent += 4;
        if (op != 0xDD && op != 0xFD) return spent + Z80_M1_WAIT + exec_op(z, op, xy, 1);
        /* Only the last prefix counts, the others are NOPs that hold off
         * interrupts. A chain may be endless: leave it when time is up. */
        if (spent >= cycles) {
            rPC--;
            bump_r(z, -1);
            z->state |= Z80_SHIELD;
            return spent;
        }
        spent += Z80_M1_WAIT;
    }
}

Z80_FAST int Z80_RUN_NAME(z80_t *z, int cycles)
{
    while (cycles > 0) {
        uint8_t op;

        if (z->state & Z80_SHIELD) {
            z->state &= (uint8_t)~Z80_SHIELD;
        } else if (z->irq != Z80_IRQ_NONE) {
            const uint16_t request = z->irq;
            const int spent = z80_core_accept(z, request);
            if (spent) {
                if (z->irq_once || (request & Z80_IRQ_NMI)) z->irq = Z80_IRQ_NONE;
                cycles -= spent;
                continue;
            }
        }
        if (z->state & Z80_HALTED) {
            /* NOPs until the end: only the host can end the HALT */
            const int nop = 4 + Z80_M1_WAIT, n = (cycles + nop - 1) / nop;
            bump_r(z, n);
            z->q = 0;
            return cycles - n * nop;
        }

        z->q <<= 1;
        op = opcode(z);
        cycles -= Z80_M1_WAIT;
        if (op == 0xDD || op == 0xFD) cycles -= exec_index(z, op, cycles);
        else                          cycles -= exec_op(z, op, &z->hl, 0);
        z->q &= 1;
    }
    return cycles;
}
