/*
 * z80-core - runs the Z80 tests of the FUSE emulator (z80/tests in its source)
 *
 * Copyright (c) 2026 Mikhail Matveev <xtreme@rh1.tech>
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * test_fuse TESTS.IN TESTS.EXPECTED. Compares registers, memory, T-states and
 * the order, address and data of every bus access. When in an instruction an
 * access falls is not modelled and not compared.
 *
 * known[] has the tests where FUSE's file and the core differ on purpose, and
 * what is left out of the comparison there.
 */
#include <stdio.h>
#include <string.h>
#include "z80_core.h"

typedef struct { char kind[3]; unsigned addr, data; } event_t;

enum { SKIP_READS = 1, SKIP_PC = 2, SKIP_F_WZ = 4 };
static const struct { const char *name; int skip; } known[] = {
    /* FUSE has the offset of a jump not taken as a delay, not as a read */
    { "10", SKIP_READS }, { "20_2", SKIP_READS }, { "28_1", SKIP_READS },
    { "30_2", SKIP_READS }, { "38_1", SKIP_READS },
    /* FUSE leaves PC at the HALT; the CPU has it past the opcode */
    { "76", SKIP_PC },
    /* a repeating block instruction shows its address in WZ, X and Y, and
     * INxR/OTxR disturb H and P: found after these tests were made, and
     * checked by z80test (against real CPUs) and by SingleStepTests */
    { "edb2_1", SKIP_F_WZ }, { "edb3_1", SKIP_F_WZ }, { "edb9_2", SKIP_F_WZ },
    { "edba_1", SKIP_F_WZ }, { "edbb_1", SKIP_F_WZ },
};

static uint8_t mem[65536];
static event_t seen[4096], want[4096];
static int nseen;

static void event(const char *kind, unsigned addr, unsigned data)
{
    if (nseen < 4096) {
        strcpy(seen[nseen].kind, kind);
        seen[nseen].addr = addr;
        seen[nseen++].data = data;
    }
}
uint8_t z80_read(uint16_t a) { event("MR", a, mem[a]); return mem[a]; }
void z80_write(uint16_t a, uint8_t v) { event("MW", a, v); mem[a] = v; }
uint8_t z80_in(uint16_t p) { event("PR", p, p >> 8); return (uint8_t)(p >> 8); }
void z80_out(uint16_t p, uint8_t v) { event("PW", p, v); }

static int next_line(FILE *f, char *line)       /* skips the empty ones */
{
    while (fgets(line, 256, f)) {
        line[strcspn(line, "\r\n")] = 0;
        if (line[strspn(line, " ")]) return 1;
    }
    return 0;
}

static unsigned *order(z80_t *z, unsigned *v, int store)
{
    z80_pair *const p[13] = { &z->af, &z->bc, &z->de, &z->hl, &z->af_alt, &z->bc_alt, &z->de_alt,
                              &z->hl_alt, &z->ix, &z->iy, &z->sp, &z->pc, &z->wz };
    for (int i = 0; i < 13; i++) {
        if (store) p[i]->w = (uint16_t)v[i];
        else v[i] = p[i]->w;
    }
    return v;
}

static int registers(const char *a, const char *b, unsigned *v)
{
    return sscanf(a, "%x %x %x %x %x %x %x %x %x %x %x %x %x", v, v + 1, v + 2, v + 3, v + 4, v + 5, v + 6,
                  v + 7, v + 8, v + 9, v + 10, v + 11, v + 12) == 13
        && sscanf(b, "%x %x %u %u %u %u %u", v + 13, v + 14, v + 15, v + 16, v + 17, v + 18, v + 19) == 7;
}

static int memory(const char *line, int store)  /* "addr b b b -1"; 1 if as expected */
{
    unsigned a, b;
    int n, same = 1;
    sscanf(line, "%x%n", &a, &n);
    for (line += n; sscanf(line, "%x%n", &b, &n) == 1 && b <= 0xFF; line += n, a++) {
        if (store) mem[a & 0xFFFF] = (uint8_t)b;
        else if (mem[a & 0xFFFF] != b) same = 0;
    }
    return same;
}

int main(int argc, char **argv)
{
    char name[256], line[256], line2[256];
    int total = 0, failed = 0;
    FILE *in = argc > 2 ? fopen(argv[1], "r") : NULL, *ex = argc > 2 ? fopen(argv[2], "r") : NULL;

    if (!in || !ex) { printf("FAIL: no test files\n"); return 1; }
    while (next_line(in, name)) {
        unsigned v[20], w[20], got[20];
        int nwant = 0, bad = 0, used, skip = 0;
        z80_t z;

        for (unsigned i = 0; i < sizeof known / sizeof known[0]; i++)
            if (!strcmp(name, known[i].name)) skip = known[i].skip;
        for (unsigned i = 0; i < 65536; i += 4) memcpy(mem + i, "\xDE\xAD\xBE\xEF", 4);
        memset(&z, 0, sizeof z);
        next_line(in, line); next_line(in, line2);
        if (!registers(line, line2, v)) { printf("FAIL: bad input at %s\n", name); return 1; }
        order(&z, v, 1);
        z.i = (uint8_t)v[13]; z.r = (uint8_t)v[14]; z.im = (uint8_t)v[17];
        z.state = (uint8_t)((v[15] ? Z80_IFF1 : 0) | (v[16] ? Z80_IFF2 : 0) | (v[18] ? Z80_HALTED : 0));
        while (next_line(in, line) && strcmp(line, "-1")) memory(line, 1);

        nseen = 0;
        used = (int)v[19] - z80_core_run(&z, (int)v[19]);

        next_line(ex, line);
        if (strcmp(line, name)) { printf("FAIL: %s against %s\n", name, line); return 1; }
        while (next_line(ex, line) && line[0] == ' ') {
            event_t e;
            unsigned t;
            if (sscanf(line, "%u %2s %x %x", &t, e.kind, &e.addr, &e.data) == 4) want[nwant++] = e;
        }
        next_line(ex, line2);
        if (!registers(line, line2, w)) { printf("FAIL: bad result at %s\n", name); return 1; }
        order(&z, got, 0);
        got[13] = z.i; got[14] = z.r; got[15] = !!(z.state & Z80_IFF1); got[16] = !!(z.state & Z80_IFF2);
        got[17] = z.im; got[18] = !!(z.state & Z80_HALTED); got[19] = (unsigned)used;
        if (skip & SKIP_PC) got[11] = w[11];
        if (skip & SKIP_F_WZ) { got[0] = (got[0] & 0xFF00) | (w[0] & 0xFF); got[12] = w[12]; }
        for (int i = 0; i < 20; i++)
            if (got[i] != w[i]) { printf("%s: value %d is %X, not %X\n", name, i, got[i], w[i]); bad = 1; }
        /* the changed memory, up to the empty line */
        while (fgets(line, sizeof line, ex) && line[0] > ' ')
            if (!memory(line, 0)) { printf("%s: memory\n", name); bad = 1; }
        if (skip & SKIP_READS) nseen = nwant = 0;
        if (nseen != nwant) { printf("%s: %d accesses, not %d\n", name, nseen, nwant); bad = 1; }
        for (int i = 0; i < nseen && i < nwant; i++)
            if (strcmp(seen[i].kind, want[i].kind) || seen[i].addr != want[i].addr || seen[i].data != want[i].data) {
                printf("%s: access %d is %s %04X %02X, not %s %04X %02X\n", name, i, seen[i].kind, seen[i].addr,
                       seen[i].data, want[i].kind, want[i].addr, want[i].data);
                bad = 1;
                break;
            }
        total++;
        failed += bad;
    }
    printf("%s: %d tests, %d failed\n", failed || !total ? "FAIL" : "PASS", total, failed);
    return failed || !total;
}
