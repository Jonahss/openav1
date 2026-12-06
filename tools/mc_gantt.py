#!/usr/bin/env python3
"""mc_gantt.py <TD_MCTL timeline> [lo hi]: lane A's horizontal side clock by clock: busy, or why it is idle
(K60-175). Each clock of the span (first to last accepted fetch request) falls in exactly one class:
  H busy                     the horizontal pass runs (or drains)
  run queued                 a run waits in the queue (its start conditions: patch, the hand-over, the blend pipelines)
  strip waits for the fetch  B_MC_FETCH with a request raised: the fetch's address side still issues the rows before
  block FSM issues           the block FSM is in its prediction states on the way to the next strip (lane A's or the
                             chroma lane's), or in the mode states of a block it just took
  no block to take: ...      the block FSM idles with no block record it may take (one block ahead at most); split by
                             what the block two back still waits for: lane A's output FIFO, lane A's vertical side,
                             the chroma lane, the transform FSM, nothing of these
  block FSM idle, other      idle with a record visible (the take waits for the parity or the transform FSM), or no event
"""
import sys
import numpy as np


def main():
    path = sys.argv[1]
    with open(path) as f:
        cols = f.readline().split()[1:]
        a = np.loadtxt(f, dtype=np.int64)
    cyc, v = a[:, 0], a[:, 1:]
    c = {n: v[:, i] for i, n in enumerate(cols)}
    dur = np.diff(np.append(cyc, cyc[-1] + 1))
    acc = np.flatnonzero(c["mc_start"] == 1)
    lo, hi = cyc[acc[0]], cyc[acc[-1]]
    if len(sys.argv) > 3:
        lo, hi = int(sys.argv[2]), int(sys.argv[3])
    m = (cyc >= lo) & (cyc <= hi)
    span = dur[m].sum()
    hbusy = c["hst"] != 0
    queued = ~hbusy & (c["pq_n"] > 0)
    fwait = ~hbusy & ~queued & (c["bst"] == 16) & (c["rf_req_valid"] == 1)
    issue = ~hbusy & ~queued & ~fwait & (c["bst"] != 0)
    idle = ~hbusy & ~queued & ~fwait & (c["bst"] == 0)
    norec = idle & (c["ev_valid"] == 1) & (c["nb_valid"] == 0)
    lbbusy = (c["lb_hst"] != 0) | (c["lb_vst"] != 0) | (c["lb_pq_n"] > 0) | (c["lb_sq_n"] > 0) | (c["lb_pend"] == 1) | (c["lb_v_active"] == 1)
    out = c["f_empty"] == 0
    vb = (c["vst"] != 0) | (c["pend"] == 1)
    tx = c["rs"] != 0
    classes = [
        ("H busy", hbusy),
        ("run queued, H idle", queued),
        ("strip waits for the fetch engine", fwait),
        ("block FSM issues (mode states, strips)", issue),
        ("no block to take: lane A's vertical side busy", norec & vb),
        ("no block to take: lane A's output FIFO not empty", norec & ~vb & out),
        ("no block to take: chroma lane busy", norec & ~vb & ~out & lbbusy),
        ("no block to take: transform FSM busy", norec & ~vb & ~out & ~lbbusy & tx),
        ("no block to take: none of these", norec & ~vb & ~out & ~lbbusy & ~tx),
        ("block FSM idle, other", idle & ~norec),
    ]
    print(f"{path}: span {span:,} clocks")
    tot = 0
    for n, s in classes:
        d = dur[m & s].sum(); tot += d
        print(f"  {n:52s} {d:10,d} {100 * d / span:5.1f} %")
    assert tot == span, (tot, span)
    # the same split of the output: clocks with lane A's output FIFO empty, by what the vertical side does
    print("  --- lane A output FIFO")
    for n, s in (("not empty", out), ("empty, V busy", ~out & vb), ("empty, V idle, H busy", ~out & ~vb & hbusy), ("empty, V idle, H idle", ~out & ~vb & ~hbusy)):
        d = dur[m & s].sum()
        print(f"  {n:52s} {d:10,d} {100 * d / span:5.1f} %")
    print("  --- chroma lane")
    lh = c["lb_hst"] != 0; lv = c["lb_vst"] != 0
    for n, s in (("H busy", lh), ("V busy", lv), ("idle (nothing queued, both sides idle)", ~lbbusy), ("a run held between the sides (lb_v_hold)", (c["lb_pend"] == 1) & (c["lb_v_hold"] == 1))):
        d = dur[m & s].sum()
        print(f"  {n:52s} {d:10,d} {100 * d / span:5.1f} %")
    for n, s in (("transform FSM busy", tx), ("blk_take", c["blk_take"] == 1), ("mc_start", c["mc_start"] == 1), ("lb_start", c["lb_start"] == 1)):
        d = dur[m & s].sum()
        print(f"  {n:52s} {d:10,d} {100 * d / span:5.1f} %")


if __name__ == "__main__":
    main()
