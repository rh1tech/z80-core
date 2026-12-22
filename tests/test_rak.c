/*
 * z80-core - runs Patrik Rak's z80test, ZX Spectrum programs on .tap files
 *
 * Copyright (c) 2026 Mikhail Matveev <xtreme@rh1.tech>
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * test_rak FILE.TAP. Build with Z80_HOOK_OPCODE=0xFE: of the Spectrum there
 * are only the RAM and the two ROM routines the program prints with.
 */
#include <stdio.h>
#include <string.h>
#include "z80_core.h"

static uint8_t mem[65536];
#ifdef Z80_PAGE_TABLE
uint8_t *Z80_PAGE_TABLE[65536 >> Z80_PAGE_SHIFT];
#endif
static char text[32768];
static unsigned length;

uint8_t z80_read(uint16_t a) { return mem[a]; }
void z80_write(uint16_t a, uint8_t v) { if (a >= 0x4000) mem[a] = v; }
uint8_t z80_in(uint16_t p) { (void)p; return 0xBF; }    /* no key, no tape */
void z80_out(uint16_t p, uint8_t v) { (void)p; (void)v; }

void z80_hook(z80_t *z)                                 /* RST 10h prints A */
{
    const char c = z->af.hi == 13 ? '\n' : (char)z->af.hi;
    if (length < sizeof text - 1 && (c == '\n' || (c >= ' ' && c < 127))) text[length++] = c;
}

int main(int argc, char **argv)
{
    FILE *f = argc > 1 ? fopen(argv[1], "rb") : NULL;
    uint8_t head[2], header[19];
    unsigned start = 0;
    long long cycles = 0;
    z80_t z;

    if (!f) { printf("FAIL: no program\n"); return 1; }
    while (fread(head, 1, 2, f) == 2) {                 /* blocks: size, flag, data, sum */
        const unsigned size = head[0] | (head[1] << 8);
        if (size == 19) {
            if (fread(header, 1, 19, f) != 19) break;
            start = header[1] == 3 ? (unsigned)(header[14] | (header[15] << 8)) : 0;
        } else if (start) {
            fgetc(f);
            if (fread(mem + start, 1, size - 2, f) != size - 2) break;
            fgetc(f);
            break;
        } else {
            fseek(f, (long)size, SEEK_CUR);
        }
    }
    if (!start) { printf("FAIL: no code on the tape\n"); return 1; }
    mem[0x0000] = 0x76;                                 /* HALT when it returns */
    mem[0x0010] = 0xED; mem[0x0011] = 0xFE; mem[0x0012] = 0xC9;
    mem[0x1601] = 0xC9;                                 /* CHAN-OPEN */

#ifdef Z80_PAGE_TABLE
    for (unsigned i = 0; i < (65536u >> Z80_PAGE_SHIFT); i++) Z80_PAGE_TABLE[i] = mem + (i << Z80_PAGE_SHIFT);
#endif
    memset(&z, 0, sizeof z);
    z80_core_reset(&z);
    z.pc.w = (uint16_t)start;
    z.sp.w = 0x7FF0;                                    /* there: 0, the way out */
    while (!(z.state & Z80_HALTED) && cycles < 20000000000LL) {
        z80_core_run(&z, 1000000);
        cycles += 1000000;
    }
    {
        const char *const verdict = strstr(text, "Result:");
        const int pass = verdict && strstr(verdict, "all tests passed");
        if (!pass) printf("%s\n", text);
        printf("%s: %s\n", pass ? "PASS" : "FAIL", verdict ? verdict : "not finished");
        return !pass;
    }
}
