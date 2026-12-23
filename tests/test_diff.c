/*
 * z80-core - the C and the assembly cores in lockstep on random programs
 *
 * Copyright (c) 2026 Mikhail Matveev <xtreme@rh1.tech>
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * test_diff SEED ROUNDS. After every slice the whole z80_t, the order and
 * the contents of all bus accesses and the T-states must be the same.
 * Interrupts are requested between slices and from inside the callbacks.
 * With a page table, writes now and then map other memory into it, and with
 * Z80_PAGE_HOLES some pages are not there. With Z80_LIVE and Z80_ALIGN4 the
 * times inside the callbacks are compared as well.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "z80_core.h"

int z80_core_run_c(z80_t *z, int cycles);
int z80_core_run_asm(z80_t *z, int cycles);

static uint8_t mem[2][65536];
static uint8_t *m;
static z80_t *cpu;
static uint32_t trace, accesses, irq_at;
static uint16_t irq_value;
static uint32_t holes;
#ifdef Z80_PAGE_TABLE
#define PAGES (65536u >> Z80_PAGE_SHIFT)
uint8_t *Z80_PAGE_TABLE[PAGES];
#endif

static uint32_t seed;
static uint32_t rnd(void)
{
    seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5;
    return seed;
}

static void note(uint32_t v)
{
    trace = (trace ^ v) * 16777619u;
    trace ^= trace >> 15;
    if (++accesses == irq_at) cpu->irq = irq_value;
}

/* with Z80_LIVE every callback notes the time, and now and then changes it */
#if Z80_LIVE
static void live(void)
{
    note((uint32_t)(cpu->left + cpu->hold) ^ 0x50000u);
    switch (trace >> 26) {
    case 0: cpu->left = cpu->hold = 0; break;           /* the end */
    case 1: cpu->left -= 4; break;                      /* a wait */
    case 2: cpu->left -= 40; break;
    }
}
uint8_t z80_fetch(uint16_t a) { live(); note(a | 0x60000u); return m[a]; }
uint8_t z80_operand(uint16_t a) { live(); note(a | 0x70000u); return m[a]; }
void z80_iff(z80_t *z) { live(); note((z->state & (Z80_IFF1 | Z80_IFF2)) | 0x80000u); }
int accept_here(z80_t *z, uint16_t request)
{
    live();
    note(request | 0x90000u);
#if Z80_ALIGN4 == 2
    note(cpu->tail == cpu->left);
#endif
    return z80_core_accept(z, request);
}
#else
#define live() ((void)0)
#endif
#if Z80_ALIGN4 == 2
#define AT , int at
#define NOTE_AT() note((uint32_t)at | 0xA0000u)
#else
#define AT
#define NOTE_AT() ((void)0)
#endif

uint8_t z80_read(uint16_t a) { live(); note(a | 0x10000u); return m[a]; }
void z80_write(uint16_t a, uint8_t v)
{
    live();
    note(a | ((uint32_t)v << 20));
    m[a] = v;
#ifdef Z80_PAGE_TABLE
    if (!(trace & 0x1FF)) {
        const uint32_t to = (trace >> 9) % PAGES, from = (trace >> 17) % PAGES;
        Z80_PAGE_TABLE[to] = m + (from << Z80_PAGE_SHIFT);
        if (Z80_PAGE_HOLES && (trace >> 30) == 0) Z80_PAGE_TABLE[to] = NULL;
    }
#endif
}
uint8_t z80_in(uint16_t p AT) { live(); NOTE_AT(); note(p | 0x20000u); return (uint8_t)(trace >> 7); }
void z80_out(uint16_t p, uint8_t v AT) { live(); NOTE_AT(); note(p | 0x30000u | ((uint32_t)v << 20)); }
#ifdef Z80_HOOK_OPCODE
void z80_hook(z80_t *z)
{
    note(z->pc.w ^ z->af.w ^ z->hl.w ^ ((uint32_t)z->r << 16) ^ 0x40000u);
    z->af.w ^= z->bc.w;
    z->de.w++;
    z->state |= Z80_IFF1;
}
#endif

static void select_memory(int n)
{
    m = mem[n];
#ifdef Z80_PAGE_TABLE
    for (unsigned i = 0; i < PAGES; i++)
        Z80_PAGE_TABLE[i] = Z80_PAGE_HOLES && (holes >> (i & 31) & 1) ? NULL : m + (i << Z80_PAGE_SHIFT);
#endif
}

int main(int argc, char **argv)
{
    const uint32_t first = argc > 1 ? (uint32_t)atoi(argv[1]) : 1;
    const uint32_t rounds = argc > 2 ? (uint32_t)atoi(argv[2]) : 100;
    unsigned long slices = 0, accesses_all = 0, taken = 0;

    for (uint32_t round = 0; round < rounds; round++) {
        static z80_t start, z[2];
        seed = (first * 100000u + round) * 2654435761u | 1;
        for (unsigned i = 0; i < 65536; i += 4) { const uint32_t v = rnd(); memcpy(&mem[0][i], &v, 4); }
        /* plenty of prefixes and block instructions, few HALTs */
        for (unsigned i = 0; i < 9000; i++) {
            static const uint8_t common[] = { 0xDD, 0xFD, 0xED, 0xCB, 0xFB, 0xED };
            const uint32_t v = rnd();
            mem[0][v & 0xFFFF] = common[(v >> 16) % 6];
            if ((v >> 24) < 100) mem[0][(v + 1) & 0xFFFF] = (uint8_t)(0xA0 | ((v >> 20) & 0x1B));
        }
        for (unsigned i = 0; i < 65536; i++) if (mem[0][i] == 0x76 && (rnd() & 7)) mem[0][i] = 0;
        memcpy(mem[1], mem[0], 65536);

        memset(&start, 0, sizeof start);
        {
            z80_pair *const p[13] = { &start.pc, &start.sp, &start.wz, &start.ix, &start.iy, &start.af, &start.bc,
                                      &start.de, &start.hl, &start.af_alt, &start.bc_alt, &start.de_alt,
                                      &start.hl_alt };
            for (unsigned i = 0; i < 13; i++) p[i]->w = (uint16_t)rnd();
        }
        start.q = (uint8_t)(rnd() & 1);
        start.i = (uint8_t)rnd(); start.r = (uint8_t)rnd(); start.im = (uint8_t)(rnd() % 3);
        start.state = (uint8_t)(rnd() & (Z80_IFF1 | Z80_IFF2 | Z80_SHIELD));
        start.tail = INT32_MIN;
        start.irq_once = (uint8_t)(rnd() & 1);
        z[0] = z[1] = start;

        for (unsigned slice = 0; slice < 60; slice++) {
            static const uint16_t kinds[] = { Z80_IRQ_NONE, Z80_IRQ_NMI, Z80_IRQ(0xFF), Z80_IRQ(0xCF), Z80_IRQ(0x12) };
            const int cycles = (int)(rnd() % ((slice & 3) ? 3000 : 30));
            const uint16_t request = kinds[rnd() % 5];
            const uint32_t at = rnd() % 400;
            const uint32_t copy = rnd();
            uint32_t traces[2], counts[2];
            int left[2];

            holes = rnd() & rnd();
            if ((copy & 7) == 0) {          /* LDIR or LDDR, often over itself */
                const uint16_t pc = (uint16_t)rnd(), length = (uint16_t)(rnd() % 100);
                const uint16_t to = (uint16_t)(pc + rnd() % 64 - 32);
                for (int i = 0; i < 2; i++) {
                    mem[i][pc] = 0xED;
                    mem[i][(uint16_t)(pc + 1)] = copy & 8 ? 0xB0 : 0xB8;
                    if (copy & 16) mem[i][z[i].hl.w] = 0xED;
                    z[i].pc.w = pc;
                    if (copy & 32) z[i].de.w = to;
                    if (copy & 64) z[i].bc.w = length;
                }
            }
            for (int i = 0; i < 2; i++) {
                cpu = &z[i];
                select_memory(i);
                trace = 2166136261u;
                accesses = 0;
                irq_at = at;
                irq_value = request;
                if (at < 60) cpu->irq = request;
                left[i] = i ? z80_core_run_asm(cpu, cycles) : z80_core_run_c(cpu, cycles);
#if Z80_ALIGN4 == 2
                note(cpu->tail == left[i]);
#endif
                cpu->left = cpu->hold = 0;
                cpu->tail = INT32_MIN;
                traces[i] = trace;
                counts[i] = accesses;
            }
            slices++;
            accesses_all += counts[0];
            taken += request != Z80_IRQ_NONE;
            if (left[0] != left[1] || traces[0] != traces[1] || counts[0] != counts[1]
                || memcmp(&z[0], &z[1], sizeof z[0])) {
                const uint8_t *a = (const uint8_t *)&z[0], *b = (const uint8_t *)&z[1];
                printf("FAIL: round %lu slice %u: T %d/%d, accesses %lu/%lu, trace %s\n", (unsigned long)round, slice,
                       left[0], left[1], (unsigned long)counts[0], (unsigned long)counts[1],
                       traces[0] == traces[1] ? "same" : "differs");
                for (unsigned i = 0; i < sizeof z[0]; i++)
                    if (a[i] != b[i]) printf("  z80_t byte %u: C %02X, asm %02X\n", i, a[i], b[i]);
                return 1;
            }
            if (z[0].state & Z80_HALTED) { z[0].state &= 0x7F; z[1].state &= 0x7F; }
        }
        if (memcmp(mem[0], mem[1], 65536)) { printf("FAIL: round %lu: memory\n", (unsigned long)round); return 1; }
    }
    printf("PASS: %lu slices, %lu bus accesses, %lu with an interrupt\n", slices, accesses_all, taken);
    return 0;
}
