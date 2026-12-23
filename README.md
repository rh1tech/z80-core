# z80-core

Z80 CPU emulation for RP2350 emulators, in two implementations with one
interface and the same behaviour:

- `src/z80_run_m33.S`: Thumb-2 assembly for the Cortex-M33, every opcode,
  17 to 23 KB of code and tables, or 13 to 14 KB with `Z80_SMALL`;
- `src/z80_run.c`: portable C (C11), for everything else and as the reference
  the assembly is tested against.

Both do all documented and undocumented opcodes with exact T-states, the
undocumented flags (X, Y, and the Q latch behind `SCF` and `CCF`), WZ (MEMPTR),
R, the three interrupt modes, NMI, the delay after `EI`, and what the block
instructions leave behind when they repeat.

## Use

With CMake (on an RP2350 the assembly is chosen by itself; `Z80_CORE_ASM`
overrides it):

```cmake
add_subdirectory(z80-core)
target_link_libraries(app z80_core)
```

Without: compile `src/z80.c` and one of `src/z80_run_m33.S` and `src/z80_run.c`,
with `include/` in the path.

```c
#include "z80_core.h"

static uint8_t ram[65536];

uint8_t z80_read(uint16_t addr)                 { return ram[addr]; }
void    z80_write(uint16_t addr, uint8_t value) { ram[addr] = value; }
uint8_t z80_in(uint16_t port)                   { return 0xFF; }
void    z80_out(uint16_t port, uint8_t value)   { }

static z80_t cpu;

void run_frame(void)
{
    static int left;

    cpu.irq = Z80_IRQ(0xFF);            /* the INT line goes low... */
    left = z80_core_run(&cpu, left + 32);
    cpu.irq = Z80_IRQ_NONE;             /* ...for 32 T-states */
    left = z80_core_run(&cpu, left + 69888 - 32);
}
```

Call `z80_core_reset()` on a zeroed `z80_t` first. `z80_core_run()` runs for at
least the T-states asked for and returns what is left of them, zero or less;
adding that to the next call keeps the time exact.

- **Interrupts.** `cpu.irq` is the state of the INT line, with the byte the
  device puts on the bus; it stays until the host clears it, or set
  `cpu.irq_once` to have it cleared when accepted. `Z80_IRQ_NMI` is taken once.
  It may be set from the callbacks. With `Z80_PAGE_TABLE`, a change from
  elsewhere, such as an interrupt handler of the host, is seen after the next
  instruction that uses memory or a port, or in the next `z80_core_run()`.
- **Registers.** `cpu.af.w`, `cpu.af.hi`, `cpu.af.lo` and so on. They are valid
  between calls of `z80_core_run()`, not inside the bus callbacks: the
  assembly has them in ARM registers.
- **One bus.** The callbacks are plain functions linked by name, so all the
  CPUs of a program share them. r9 is never touched.

## Configuration

Preprocessor definitions, for all the sources alike. They can also be in a
header named by `Z80_CONFIG_H`.

| Definition | |
|---|---|
| `Z80_READ`, `Z80_WRITE`, `Z80_IN`, `Z80_OUT` | other names for the callbacks |
| `Z80_PAGE_TABLE`, `Z80_PAGE_SHIFT` | an array of pointers to pages of `1 << Z80_PAGE_SHIFT` bytes; opcodes and their operands are read through it instead of `z80_read()`: faster if that has more to do than read an array |
| `Z80_PAGE_HOLES` | 1: pointers in the table may be `NULL`, for pages to be read with `z80_read()` |
| `Z80_READ_TABLE`, `Z80_WRITE_TABLE` | the same for data, also with pages of `Z80_PAGE_SHIFT`; `NULL` calls `z80_read()` or `z80_write()`. All three can be one array |
| `Z80_M1_WAIT` | T-states added to every opcode fetch: 1 on the MSX, 0 by default |
| `Z80_LIVE` | 1: the callbacks know the time, in `cpu.left + cpu.hold`, and can end the run or add waits; the host is told of opcode fetches, `EI`/`DI`/`RETN` and interrupts. Needs `Z80_PAGE_TABLE`; see `include/z80_layout.h` |
| `Z80_ALIGN4` | 1: every machine cycle starts at a multiple of 4 T-states, as on the Vector-06C; 2: as on the Amstrad CPC, whose ports also get the time of the access |
| `Z80_RUN_NAME` | another name for `z80_core_run()`: to have the core twice in a program, built with different options |
| `Z80_SMALL` | 1: the smaller assembly core, some 5 to 10% slower |
| `Z80_HOOK_OPCODE` | `ED` followed by this byte calls `z80_hook(z80_t *)`, where the registers may be read and changed: for ROM routines replaced by the host's |
| `Z80_ASM_SECTION` | the section of the assembly, `.time_critical.z80_core` by default: SRAM with the Pico SDK |
| `Z80_FAST` | an attribute for the C functions, e.g. to put them in SRAM |

For speed, give it the tables: a call of the host for each byte of plain RAM can
cost more than the instruction. With them, pages that are not plain memory
(registers, bank switches, ROM for writes) are `NULL`, and still get their calls.

```c
/* 8 KB of RAM, seen twice, and hardware above it */
uint8_t *pages[8] = { ram, ram };
/* -DZ80_PAGE_TABLE=pages -DZ80_READ_TABLE=pages -DZ80_WRITE_TABLE=pages
   -DZ80_PAGE_SHIFT=13 -DZ80_PAGE_HOLES=1 */
```

## Not emulated

- when in an instruction a bus access falls: a callback sees the accesses in
  the right order, and with `Z80_LIVE` the time the instruction began, but not
  that of the access (`Z80_ALIGN4` 2 gives it for the ports);
- in interrupt mode 0, anything on the bus but the `RST` opcodes (it is taken
  as `RST 38h`);
- the NMOS fault that `LD A,I` and `LD A,R` lose P/V when an interrupt comes
  right after them.

## Tests

`tests/run.sh DATA` builds and runs everything on the C core and, in QEMU's
Cortex-M33 (`mps2-an505`), on the assembly. It needs a C compiler and Python 3,
and for the assembly `arm-none-eabi-gcc` with newlib and `qemu-system-arm`. The
test sets of others are not in this repository; put them in `DATA`:

| `DATA/` | From | What it checks |
|---|---|---|
| `sst/` | [SingleStepTests/z80](https://github.com/SingleStepTests/z80) (MIT) | 1604 opcodes, 1000 random states each: all registers with WZ and Q, memory, ports, T-states |
| `rak/*.tap` | [raxoft/z80test](https://github.com/raxoft/z80test) 1.2a (MIT) | six programs with results from a real Zilog Z80: flags, MEMPTR, `SCF`/`CCF` |
| `fuse/tests.in`, `fuse/tests.expected` | [FUSE](https://github.com/fuse-emulator/fuse), `z80/tests` (GPL) | 1356 cases with the order of all bus accesses |
| `zex/zexall.com` | Frank Cringle's exerciser (GPL) | 67 groups of instructions by checksum |

Of its own the repository has a test of interrupts, `HALT` and the budget, and
one that runs both cores in lockstep on random programs, interrupts included,
and compares every register, bus access and T-state, for all the options above.

Both cores pass all of them. In 11 of the FUSE cases a part of the comparison is
left out, because the file is older than what is known of the CPU today or
records something else; `tests/test_fuse.c` lists them with the reasons.

## Contributing

Run `tools/install-hooks.sh` once in a clone: the history names people only, and
the hooks and the CI check commit messages for that.

## License

Copyright (c) 2026 Mikhail Matveev <xtreme@rh1.tech>

GNU General Public License, version 3 or (at your option) any later version; see
[LICENSE](LICENSE).
