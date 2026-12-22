/*
 * z80-core - interrupts, HALT and the budget, against the Zilog manual
 *
 * Copyright (c) 2026 Mikhail Matveev <xtreme@rh1.tech>
 * SPDX-License-Identifier: GPL-3.0-or-later
 */
#include <stdio.h>
#include <string.h>
#include "z80_core.h"

static uint8_t mem[65536];
#ifdef Z80_PAGE_TABLE
uint8_t *Z80_PAGE_TABLE[65536 >> Z80_PAGE_SHIFT];
#endif
static z80_t z;
static int failures, checks;

uint8_t z80_read(uint16_t a) { return mem[a]; }
void z80_write(uint16_t a, uint8_t v) { mem[a] = v; }
/* reading port 1 raises the line, writing it lets go */
uint8_t z80_in(uint16_t p) { if ((p & 0xFF) == 1) z.irq = Z80_IRQ(0xFF); return 0; }
void z80_out(uint16_t p, uint8_t v) { (void)v; if ((p & 0xFF) == 1) z.irq = Z80_IRQ_NONE; }

#define CHECK(x) do { checks++; if (!(x)) { printf("FAIL: line %d: %s\n", __LINE__, #x); failures++; } } while (0)

static void program(const char *code, unsigned size)
{
    memset(mem, 0, sizeof mem);
    memcpy(mem + 0x100, code, size);
    memset(&z, 0, sizeof z);
    z80_core_reset(&z);
    z.pc.w = 0x100;
    z.sp.w = 0x8000;
}
#define PROGRAM(s) program(s, sizeof(s) - 1)

/* T-states of one step */
static int step(void) { return 1 - z80_core_run(&z, 1); }

int main(void)
{
#ifdef Z80_PAGE_TABLE
    for (unsigned i = 0; i < (65536u >> Z80_PAGE_SHIFT); i++) Z80_PAGE_TABLE[i] = mem + (i << Z80_PAGE_SHIFT);
#endif
    /* the three modes: where to, how long, what is on the stack */
    PROGRAM("");
    z.state = Z80_IFF1 | Z80_IFF2; z.im = 1; z.irq = Z80_IRQ(0x55);
    CHECK(step() == 13 && z.pc.w == 0x38 && z.sp.w == 0x7FFE && mem[0x7FFE] == 0x00 && mem[0x7FFF] == 0x01);
    CHECK(z.state == 0 && z.r == 1 && z.irq == Z80_IRQ(0x55));
    CHECK(step() == 4 && z.pc.w == 0x39);               /* still asked for, masked */

    PROGRAM("");
    z.state = Z80_IFF1 | Z80_IFF2; z.im = 0; z.irq = Z80_IRQ(0xD7);     /* RST 10h */
    CHECK(step() == 13 && z.pc.w == 0x10);

    PROGRAM("");
    z.state = Z80_IFF1 | Z80_IFF2; z.im = 2; z.i = 0x40; z.irq = Z80_IRQ(0xFF);
    mem[0x40FF] = 0x34; mem[0x4100] = 0x12;             /* the vector crosses the page */
    CHECK(step() == 19 && z.pc.w == 0x1234);

    /* NMI: not maskable, IFF2 stays for RETN, taken once */
    PROGRAM("");
    z.state = Z80_IFF1 | Z80_IFF2; z.irq = Z80_IRQ_NMI;
    mem[0x66] = 0xED; mem[0x67] = 0x45;
    CHECK(step() == 11 && z.pc.w == 0x66 && z.state == Z80_IFF2 && z.irq == Z80_IRQ_NONE);
    CHECK(step() == 14 && z.pc.w == 0x100 && z.state == (Z80_IFF1 | Z80_IFF2));

    /* irq_once */
    PROGRAM("");
    z.state = Z80_IFF1; z.im = 1; z.irq = Z80_IRQ(0xFF); z.irq_once = 1;
    CHECK(step() == 13 && z.irq == Z80_IRQ_NONE);

    /* EI: the next instruction comes first, also when the budget ends between */
    PROGRAM("\xFB\x00\x00");
    z.im = 1; z.irq = Z80_IRQ(0xFF);
    CHECK(step() == 4 && z.pc.w == 0x101);
    CHECK(step() == 4 && z.pc.w == 0x102);
    CHECK(step() == 13 && z.pc.w == 0x38 && mem[0x7FFE] == 0x02);
    PROGRAM("\xFB\xFB\xFB\x00\x00");                    /* a row of EIs holds it off */
    z.im = 1; z.irq = Z80_IRQ(0xFF);
    CHECK(z80_core_run(&z, 16) == 0 && z.pc.w == 0x104);
    CHECK(step() == 13);
    PROGRAM("\xFB\xF3\x00\x00");                        /* EI, DI: never taken */
    z.im = 1; z.irq = Z80_IRQ(0xFF);
    CHECK(z80_core_run(&z, 16) == 0 && z.pc.w == 0x104);

    /* HALT burns the budget in NOPs, and an interrupt returns behind it */
    PROGRAM("\x76");
    CHECK(z80_core_run(&z, 103) == -1 && z.pc.w == 0x101 && (z.state & Z80_HALTED) && z.r == 26);
    z.irq = Z80_IRQ(0xFF);
    CHECK(z80_core_run(&z, 8) == 0 && z.pc.w == 0x101);      /* masked: goes on halting */
    z.state |= Z80_IFF1; z.im = 1;
    CHECK(step() == 13 && !(z.state & Z80_HALTED) && mem[0x7FFE] == 0x01 && mem[0x7FFF] == 0x01);
    PROGRAM("\x76");
    CHECK(z80_core_run(&z, 4) == 0 && (z.state & Z80_HALTED));
    z.irq = Z80_IRQ_NMI;
    CHECK(step() == 11 && z.pc.w == 0x66 && z.state == 0);

    /* prefixes: no interrupt inside, an endless chain keeps to the budget */
    PROGRAM("\xDD\xDD\xFD\x21\x34\x12");
    z.state = Z80_IFF1; z.im = 1;
    CHECK(step() == 4 && z.pc.w == 0x101 && z.r == 1);
    z.irq = Z80_IRQ(0xFF);
    CHECK(step() == 4 && z.pc.w == 0x102 && z.sp.w == 0x8000);
    CHECK(step() == 14 && z.iy.w == 0x1234 && z.ix.w == 0 && z.r == 4);
    CHECK(step() == 13);
    PROGRAM("");
    memset(mem, 0xDD, sizeof mem);
    CHECK(z80_core_run(&z, 1000000) == 0);

    /* a request made in a callback comes before the next instruction */
    PROGRAM("\xDB\x01\x00");
    z.state = Z80_IFF1; z.im = 1;
    CHECK(step() == 11 && z.pc.w == 0x102);
    CHECK(step() == 13 && z.pc.w == 0x38 && mem[0x7FFE] == 0x02);
    mem[0x38] = 0xD3; mem[0x39] = 0x01;                 /* the handler lets go of it */
    CHECK(step() == 11 && z.irq == Z80_IRQ_NONE);

    /* no budget, no step; reset */
    PROGRAM("\x3C");
    CHECK(z80_core_run(&z, 0) == 0 && z80_core_run(&z, -5) == -5 && z.pc.w == 0x100);
    z.irq_once = 1; z.user = mem; z.ix.w = 5; z.state = 0xF;
    z80_core_reset(&z);
    CHECK(z.pc.w == 0 && z.af.w == 0xFFFF && z.sp.w == 0xFFFF && z.ix.w == 0 && z.state == 0 && z.im == 0);
    CHECK(z.irq_once == 1 && z.user == mem);

    printf("%s: %d checks, %d failed\n", failures ? "FAIL" : "PASS", checks, failures);
    return failures != 0;
}
