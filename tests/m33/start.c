/*
 * z80-core - start-up for the tests on QEMU's Cortex-M33, with semihosting
 *
 * Copyright (c) 2026 Mikhail Matveev <xtreme@rh1.tech>
 * SPDX-License-Identifier: GPL-3.0-or-later
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern uint32_t __data_start[], __data_end[], __data_load[], __stack[];
extern char __bss_start__[], __bss_end__[];
extern void initialise_monitor_handles(void);
extern int main(int argc, char **argv);

static int semihost(int op, void *arg)
{
    register int r0 __asm__("r0") = op;
    register void *r1 __asm__("r1") = arg;
    __asm__ volatile("bkpt 0xAB" : "+r"(r0) : "r"(r1) : "memory");
    return r0;
}

void _init(void) {}
void _fini(void) {}

void reset_handler(void)
{
    static char line[256];
    static char *argv[8];
    struct { char *text; int length; } cmd = { line, sizeof line };
    int argc = 0;

    memcpy(__data_start, __data_load, (size_t)((char *)__data_end - (char *)__data_start));
    memset(__bss_start__, 0, (size_t)(__bss_end__ - __bss_start__));
    initialise_monitor_handles();
    semihost(0x15, &cmd);           /* SYS_GET_CMDLINE */
    for (char *p = strtok(line, " "); p && argc < 8; p = strtok(NULL, " ")) argv[argc++] = p;
    exit(main(argc, argv));
}

static void fault(void)
{
    printf("FAIL: fault\n");
    exit(1);
}

__attribute__((section(".vectors"), used))
static void *const vectors[16] = {
    __stack, (void *)reset_handler, (void *)fault, (void *)fault, (void *)fault, (void *)fault, (void *)fault,
};
