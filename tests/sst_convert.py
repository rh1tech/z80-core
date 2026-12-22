#!/usr/bin/env python3
# z80-core - pack SingleStepTests/z80 JSON files for test_sst.c
#
# Copyright (c) 2026 Mikhail Matveev <xtreme@rh1.tech>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# sst_convert.py V1_DIR OUT_DIR SHARDS [TESTS_PER_OPCODE]
import json, os, struct, sys
from multiprocessing import Pool

PAIRS = ("ix", "iy", "pc", "sp", "af_", "bc_", "de_", "hl_", "wz")

def state(s):
    regs = [(s[h] << 8) | s[l] for h, l in ("af", "bc", "de", "hl")]
    regs += [s[p] for p in PAIRS]
    out = struct.pack("<13H6B", *regs, s["i"], s["r"], s["iff1"], s["iff2"], s["im"], s["q"])
    out += struct.pack("<B", len(s["ram"]))
    return out + b"".join(struct.pack("<HB", a, v) for a, v in s["ram"])

def pack(path, limit):
    name = os.path.basename(path)[:-5].encode()
    tests = json.load(open(path))[:limit]
    out = struct.pack("<16sI", name, len(tests))
    for t in tests:
        ports = t.get("ports", [])
        out += state(t["initial"]) + state(t["final"])
        out += struct.pack("<BB", len(t["cycles"]), len(ports))
        out += b"".join(struct.pack("<HBB", p, v, d == "w") for p, v, d in ports)
    return out

def shard(job):
    out, paths, limit = job
    with open(out, "wb") as f:
        for p in paths:
            f.write(pack(p, limit))

if __name__ == "__main__":
    src, dst, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
    limit = int(sys.argv[4]) if len(sys.argv) > 4 else None
    files = sorted(os.path.join(src, f) for f in os.listdir(src) if f.endswith(".json"))
    os.makedirs(dst, exist_ok=True)
    with Pool(min(n, os.cpu_count())) as pool:
        pool.map(shard, [(f"{dst}/sst{i:02d}.bin", files[i::n], limit) for i in range(n)], 1)
