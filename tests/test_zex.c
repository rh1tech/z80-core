/*
 * z80-core - runs Frank Cringle's zexall/zexdoc, CP/M programs
 *
 * Copyright (c) 2026 Mikhail Matveev <xtreme@rh1.tech>
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * test_zex FILE [N]: every test, or number N alone (to run them in parallel).
 * Build with Z80_HOOK_OPCODE=0xFE: the BDOS is an ED FE.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "z80_core.h"

static uint8_t mem[65536];
#ifdef Z80_PAGE_TABLE
uint8_t *Z80_PAGE_TABLE[65536 >> Z80_PAGE_SHIFT];
#endif
static char text[8192];
static unsigned length;

static void emit(char c)
{
    if (length < sizeof text - 1) text[length++] = c;
}

uint8_t z80_read(uint16_t a) { return mem[a]; }
void z80_write(uint16_t a, uint8_t v) { mem[a] = v; }
uint8_t z80_in(uint16_t p) { (void)p; return 0xFF; }
void z80_out(uint16_t p, uint8_t v) { (void)p; (void)v; }

void z80_hook(z80_t *z)
{
    if (z->bc.lo == 2) emit((char)z->de.lo);
    if (z->bc.lo == 9)
        for (uint16_t a = z->de.w; mem[a] != '$'; a++) emit((char)mem[a]);
}

int main(int argc, char **argv)
{
    static const uint8_t list_code[] = { 0x7E, 0x23, 0xB6 };    /* LD A,(HL); INC HL; OR (HL) */
    FILE *f = argc > 1 ? fopen(argv[1], "rb") : NULL;
    unsigned list = 0, count = 0, ok = 0;
    z80_t z;

    if (!f || !fread(mem + 0x100, 1, 0xE000, f)) { printf("FAIL: no program\n"); return 1; }
    /* the list of tests: LD HL,list just before list_code */
    for (unsigned i = 0x103; i < 0x200 && !list; i++)
        if (mem[i - 3] == 0x21 && !memcmp(mem + i, list_code, 3)) list = mem[i - 2] | (mem[i - 1] << 8);
    if (!list) { printf("FAIL: not zexall\n"); return 1; }
    while (mem[list + 2 * count] | mem[list + 2 * count + 1]) count++;
    if (argc > 2) {
        const unsigned n = (unsigned)atoi(argv[2]);
        if (n >= count) { printf("NONE\n"); return 0; }
        memmove(mem + list, mem + list + 2 * n, 2);
        mem[list + 2] = mem[list + 3] = 0;
        count = 1;
    }
    mem[0] = 0x76;                                              /* warm start: HALT */
    mem[5] = 0xC3; mem[6] = 0x00; mem[7] = 0xF0;                /* BDOS and top of memory */
    mem[0xF000] = 0xED; mem[0xF001] = 0xFE; mem[0xF002] = 0xC9;

#ifdef Z80_PAGE_TABLE
    for (unsigned i = 0; i < (65536u >> Z80_PAGE_SHIFT); i++) Z80_PAGE_TABLE[i] = mem + (i << Z80_PAGE_SHIFT);
#endif
    memset(&z, 0, sizeof z);
    z80_core_reset(&z);
    z.pc.w = 0x100;
    z.sp.w = 0xF000;
    while (!(z.state & Z80_HALTED)) z80_core_run(&z, 1000000);

    text[length] = 0;
    for (char *p = text; (p = strstr(p, "OK")); p += 2) ok++;
    for (char *p = text; *p; p++) if (*p == '\r') *p = ' ';
    if (ok != count) printf("%s\n", text);
    printf("%s: %u of %u\n", ok == count ? "PASS" : "FAIL", ok, count);
    return ok != count;
}
