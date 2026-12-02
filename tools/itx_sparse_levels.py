#!/usr/bin/env python3
"""itx_sparse_levels.py: how many levels and pair operations a 1D inverse transform needs when only its first k inputs
are non-zero (K60-135, docs/itx-fast.md: can the column pass of a block with few coefficient rows skip levels?).

Takes the spec's pair operations as tools/gen_itx_lvl.py records them, drops every operation whose two inputs are both
zero (a rotation or a Hadamard of two zeros is zero), and schedules what is left as the generator does (an operation
follows the last one that touched either of its lanes). Prints one line a program: the operations and levels of the
whole network, and for k = 1, 2, 3, 4, 8 the levels (operations) that remain.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gen_itx_lvl as g  # noqa: E402


def main():
    ks = (1, 2, 3, 4, 8)
    print("| program | N | operations (rotations + Hadamards) | levels | " + " | ".join(f"k = {k}" for k in ks) + " |")
    print("|---|---:|---:|---:|" + "---:|" * len(ks))
    for name, n, cls in g.PROGRAMS:
        N = 1 << n
        ops = g.record(n, cls)
        ip = g.in_perm(n, cls)
        rot = sum(1 for o in ops if o[0] == g.OP_B)
        cells = []
        for k in ks:
            nz = {lane for lane in range(N) if ip[lane] < k}
            act = []
            for op in ops:
                _, a, b, _, _ = op
                if a in nz or b in nz:
                    act.append(op); nz.add(a); nz.add(b)
            cells.append(f"{len(g.asap_levels(act))} ({len(act)})")
        print(f"| {name} | {N} | {len(ops)} ({rot} + {len(ops) - rot}) | {len(g.asap_levels(ops))} | " + " | ".join(cells) + " |")


if __name__ == "__main__":
    main()
