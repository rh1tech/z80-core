#!/bin/sh
# z80-core - build and run the tests, everything in parallel
#
# Copyright (c) 2026 Mikhail Matveev <xtreme@rh1.tech>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# tests/run.sh DATA [--full]
#
# DATA has the test sets, which are not part of this repository (README.md):
#   sst/      SingleStepTests/z80: its v1/*.json
#   fuse/     tests.in and tests.expected of FUSE's z80/tests
#   rak/      the .tap files of raxoft/z80test
#   zex/      zexall.com
# A missing one is skipped, and said so; with none, DATA can be any directory,
# and the tests of interrupts and the two cores in lockstep still run. --full adds
# zexall on the assembly core, which takes QEMU some minutes.
set -eu
cd "$(dirname "$0")/.."
data=${1:?usage: tests/run.sh DATA [--full]}
full=${2:-}
out=${OUT:-build-tests}
jobs=${JOBS:-$(getconf _NPROCESSORS_ONLN)}
hook=-DZ80_HOOK_OPCODE=0xFE
both="-DZ80_LOCKSTEP"
mkdir -p "$out/log"
rm -f "$out"/log/*.txt

host() { o=$1; shift; ${CC:-cc} -std=gnu11 -O2 -Wall -Wextra -Iinclude "$@" src/z80.c src/z80_run.c -o "$out/$o"; }
m33() {
    o=$1; shift
    arm-none-eabi-gcc -mcpu=cortex-m33 -mthumb -mfloat-abi=soft -std=gnu11 -O2 -Wall -Wextra -Iinclude "$@" \
        src/z80.c src/z80_run_m33.S tests/m33/start.c -T tests/m33/an505.ld -nostartfiles --specs=rdimon.specs \
        -Wl,--no-warn-rwx-segments -Wl,-z,noexecstack -o "$out/$o"
}
echo "Building"
for t in irq sst fuse; do host $t.c tests/test_$t.c; done
for t in rak zex; do host $t.c tests/test_$t.c $hook; done
cores="c"
if command -v arm-none-eabi-gcc >/dev/null && command -v qemu-system-arm >/dev/null; then
    cores="c m33"
    for t in irq sst fuse; do m33 $t.m33 tests/test_$t.c; done
    # the bus tests above see every access; these go through tables, as in an emulator
    tables="-DZ80_PAGE_TABLE=pages -DZ80_READ_TABLE=pages -DZ80_WRITE_TABLE=pages -DZ80_PAGE_SHIFT=13"
    m33 irq-pages.m33 tests/test_irq.c $tables
    for t in rak zex; do m33 $t.m33 tests/test_$t.c $hook $tables; done
    m33 diff.m33 $both tests/test_diff.c src/z80_run.c
    m33 diff-all.m33 $both $hook -DZ80_M1_WAIT=1 -DZ80_PAGE_TABLE=pages -DZ80_PAGE_SHIFT=13 \
        tests/test_diff.c src/z80_run.c
    m33 diff-data.m33 $both $hook -DZ80_PAGE_TABLE=pages -DZ80_PAGE_SHIFT=10 -DZ80_PAGE_HOLES=1 \
        -DZ80_READ_TABLE=pages -DZ80_WRITE_TABLE=pages tests/test_diff.c src/z80_run.c
    m33 diff-small.m33 $both $hook -DZ80_SMALL=1 -DZ80_PAGE_TABLE=pages -DZ80_PAGE_SHIFT=10 -DZ80_PAGE_HOLES=1 \
        -DZ80_READ_TABLE=pages -DZ80_WRITE_TABLE=pages tests/test_diff.c src/z80_run.c
    m33 diff-small1.m33 $both -DZ80_SMALL=1 -DZ80_M1_WAIT=1 -DZ80_PAGE_TABLE=pages -DZ80_PAGE_SHIFT=13 \
        tests/test_diff.c src/z80_run.c
    live="-DZ80_LIVE=1 -DZ80_ACCEPT=accept_here -DZ80_PAGE_TABLE=pages -DZ80_PAGE_HOLES=1"
    m33 diff-align.m33 $both -DZ80_ALIGN4=1 -DZ80_PAGE_TABLE=pages -DZ80_PAGE_SHIFT=13 tests/test_diff.c src/z80_run.c
    m33 diff-align2.m33 $both -DZ80_ALIGN4=2 tests/test_diff.c src/z80_run.c
    m33 diff-live.m33 $both $hook $live -DZ80_PAGE_SHIFT=9 -DZ80_READ_TABLE=pages -DZ80_WRITE_TABLE=pages \
        tests/test_diff.c src/z80_run.c
    m33 diff-live1.m33 $both $live -DZ80_ALIGN4=1 -DZ80_PAGE_SHIFT=11 tests/test_diff.c src/z80_run.c
    m33 diff-live2.m33 $both $live -DZ80_ALIGN4=2 -DZ80_PAGE_SHIFT=13 -DZ80_READ_TABLE=pages \
        -DZ80_WRITE_TABLE=pages tests/test_diff.c src/z80_run.c
    m33 diff-live-small.m33 $both $live -DZ80_SMALL=1 -DZ80_M1_WAIT=1 -DZ80_PAGE_SHIFT=11 tests/test_diff.c src/z80_run.c
    m33 rak-small.m33 tests/test_rak.c $hook $tables -DZ80_SMALL=1
    m33 sst-small.m33 tests/test_sst.c -DZ80_SMALL=1
    m33 diff-holes.m33 $both -DZ80_PAGE_TABLE=pages -DZ80_PAGE_SHIFT=11 -DZ80_PAGE_HOLES=1 \
        tests/test_diff.c src/z80_run.c
else
    echo "SKIP: the assembly core (needs arm-none-eabi-gcc and qemu-system-arm)"
fi

# a job is a line: LOG PROGRAM ARGUMENTS...
cat > "$out/one.sh" <<'X'
log=$1; program=$2; shift 2
case $program in
*.m33)
    a=arg=x; for i; do a="$a,arg=$i"; done
    qemu-system-arm -M mps2-an505 -display none -serial none -monitor none \
        -semihosting-config enable=on,target=native,$a -kernel "$program" > "$log" 2>&1 ;;
*)  "$program" "$@" > "$log" 2>&1 ;;
esac || echo "FAILED: exit status of $program $*" >> "$log"
X
list=$out/jobs
: > "$list"
job() { l=$1; shift; echo "$out/log/$l.txt $*" >> "$list"; }

for c in $cores; do job "irq-$c" "$out/irq.$c"; done
[ "$cores" = c ] || job irq-pages "$out/irq-pages.m33"
if [ -d "$data/sst/v1" ]; then
    [ -f "$out/sst/sst11.bin" ] || python3 tests/sst_convert.py "$data/sst/v1" "$out/sst" 12
    for c in $cores; do for f in "$out"/sst/*.bin; do job "sst-$c-$(basename "$f" .bin)" "$out/sst.$c" "$f"; done; done
    [ "$cores" = c ] || for f in "$out"/sst/*.bin; do job "sst-small-$(basename "$f" .bin)" "$out/sst-small.m33" "$f"; done
else echo "SKIP: SingleStepTests"; fi
if [ -f "$data/fuse/tests.in" ]; then
    for c in $cores; do job "fuse-$c" "$out/fuse.$c" "$data/fuse/tests.in" "$data/fuse/tests.expected"; done
else echo "SKIP: FUSE"; fi
if [ -f "$data/rak/z80full.tap" ]; then
    for c in $cores; do for t in z80full z80doc z80flags z80docflags z80memptr z80ccf; do
        job "rak-$c-$t" "$out/rak.$c" "$data/rak/$t.tap"; done; done
    [ "$cores" = c ] || for t in z80full z80memptr z80ccf; do job "rak-small-$t" "$out/rak-small.m33" "$data/rak/$t.tap"; done
else echo "SKIP: z80test"; fi
case $cores in *m33*)
    for s in 1 2 3 4 5 6 7 8 9 10 11 12; do for d in diff diff-all diff-holes diff-data diff-small diff-small1 \
        diff-align diff-align2 diff-live diff-live1 diff-live2 diff-live-small; do job "$d-$s" "$out/$d.m33" $s 1500; done; done ;;
esac
if [ -f "$data/zex/zexall.com" ]; then
    zex=c; [ "$full" = --full ] && zex=$cores
    for c in $zex; do n=0; while [ $n -lt 67 ]; do job "zexall-$c-$n" "$out/zex.$c" "$data/zex/zexall.com" $n; n=$((n + 1)); done; done
else echo "SKIP: zexall"; fi

echo "Running $(wc -l < "$list" | tr -d ' ') jobs"
xargs -P "$jobs" -L 1 sh "$out/one.sh" < "$list" || true

bad=0
for g in irq-c irq-m33 irq-pages sst-c sst-m33 sst-small fuse-c fuse-m33 rak-c rak-m33 rak-small diff zexall-c zexall-m33; do
    n=$(grep -c "/$g-\|/$g\.txt" "$list" || true)
    [ "$n" -gt 0 ] || continue
    ok=$(cat "$out"/log/$g*.txt | grep -c '^PASS' || true)
    echo "$g: $ok of $n passed"
    [ "$ok" = "$n" ] || { bad=1; cat "$out"/log/$g*.txt | grep -v '^PASS' | head -n 40; }
done
[ $bad = 0 ] && echo "ALL PASSED" || { echo "FAILURES (logs: $out/log)"; exit 1; }
