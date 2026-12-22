/*
 * z80-core - runs the packed SingleStepTests (sst_convert.py)
 *
 * Copyright (c) 2026 Mikhail Matveev <xtreme@rh1.tech>
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * test_sst FILE. Compares the registers with WZ and Q, memory, ports and
 * T-states after one instruction.
 */
#include <stdio.h>
#include <string.h>
#include "z80_core.h"

typedef struct { uint16_t r[13]; uint8_t i, rr, iff1, iff2, im, q, nram; uint8_t ram[64][3]; } state_t;

static uint8_t mem[65536];
static struct { uint16_t port; uint8_t value, write; } ports[8];
static int nports, port_pos, port_bad;

uint8_t z80_read(uint16_t a) { return mem[a]; }
void z80_write(uint16_t a, uint8_t v) { mem[a] = v; }
uint8_t z80_in(uint16_t p)
{
    if (port_pos >= nports || ports[port_pos].write || ports[port_pos].port != p) { port_bad = 1; return 0; }
    return ports[port_pos++].value;
}
void z80_out(uint16_t p, uint8_t v)
{
    if (port_pos >= nports || !ports[port_pos].write || ports[port_pos].port != p
        || ports[port_pos].value != v) { port_bad = 1; return; }
    port_pos++;
}

static void get(FILE *f, void *p, size_t n)
{
    if (fread(p, 1, n, f) != n) { printf("short read\n"); }
}

static void get_state(FILE *f, state_t *s)
{
    get(f, s->r, 26);
    get(f, &s->i, 7);
    if (s->nram) get(f, s->ram, 3u * s->nram);
}

static uint16_t *reg(z80_t *z, int n)
{
    z80_pair *const p[13] = { &z->af, &z->bc, &z->de, &z->hl, &z->ix, &z->iy, &z->pc, &z->sp,
                              &z->af_alt, &z->bc_alt, &z->de_alt, &z->hl_alt, &z->wz };
    return &p[n]->w;
}

int main(int argc, char **argv)
{
    static const char *const names[13] = { "AF", "BC", "DE", "HL", "IX", "IY", "PC", "SP",
                                           "AF'", "BC'", "DE'", "HL'", "WZ" };
    static char filebuf[65536];
    char name[17] = "";
    uint32_t count;
    long total = 0, failed = 0, bad_files = 0;
    FILE *f = fopen(argc > 1 ? argv[1] : "sst.bin", "rb");

    if (!f) { printf("FAIL: no test file\n"); return 1; }
    setvbuf(f, filebuf, _IOFBF, sizeof filebuf);
    while (fread(name, 1, 16, f) == 16) {
        long bad = 0;
        get(f, &count, 4);
        for (uint32_t t = 0; t < count; t++) {
            static state_t a, b;
            uint8_t n[2];
            char why[160] = "";
            z80_t z;
            int used;

            get_state(f, &a);
            get_state(f, &b);
            get(f, n, 2);
            nports = n[1];
            for (int i = 0; i < nports; i++) get(f, &ports[i], 4);
            port_pos = port_bad = 0;

            memset(&z, 0, sizeof z);
            for (int i = 0; i < 13; i++) *reg(&z, i) = a.r[i];
            z.i = a.i; z.r = a.rr; z.im = a.im;
            z.state = (uint8_t)((a.iff1 ? Z80_IFF1 : 0) | (a.iff2 ? Z80_IFF2 : 0));
            z.q = a.q != 0;
            for (int i = 0; i < a.nram; i++) mem[a.ram[i][0] | (a.ram[i][1] << 8)] = a.ram[i][2];

            used = 1 - z80_core_run(&z, 1);

            for (int i = 0; i < 13 && strlen(why) < 100; i++)
                if (*reg(&z, i) != b.r[i])
                    sprintf(why + strlen(why), " %s=%04X/%04X", names[i], *reg(&z, i), b.r[i]);
            if ((z.q ? z.af.lo : 0) != b.q) strcat(why, " Q");
            if (z.i != b.i || z.r != b.rr || z.im != b.im) strcat(why, " I/R/IM");
            if (!(z.state & Z80_IFF1) != !b.iff1 || !(z.state & Z80_IFF2) != !b.iff2) strcat(why, " IFF");
            for (int i = 0; i < b.nram; i++)
                if (mem[b.ram[i][0] | (b.ram[i][1] << 8)] != b.ram[i][2]) { strcat(why, " RAM"); break; }
            if (port_bad || port_pos != nports) strcat(why, " PORT");
            if (used != n[0]) sprintf(why + strlen(why), " T=%d/%d", used, n[0]);
            if (why[0]) {
                if (bad++ == 0) printf("%s #%lu:%s\n", name, (unsigned long)t, why);
            }
            total++;
        }
        if (bad) { failed += bad; bad_files++; printf("%s: %ld of %lu failed\n", name, bad, (unsigned long)count); }
    }
    printf("%s: %ld tests, %ld failed in %ld opcodes\n", failed || !total ? "FAIL" : "PASS", total, failed, bad_files);
    return failed || !total;
}
