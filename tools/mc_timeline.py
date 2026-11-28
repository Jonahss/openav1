#!/usr/bin/env python3
"""tools/mc_timeline.py: read a TD_MCTL timeline (tb/test_dec_inter.py mc_timeline: the motion-compensation pipeline and
engine 0's event queue clock by clock, run-length coded) and say what waited for what.

  mc_timeline.py <file> summary              shares of the span, the joint states, events
  mc_timeline.py <file> runs                 per run: request -> accepted -> patch complete -> start -> done, and
                                             which of run_go's conditions each start waited for last
  mc_timeline.py <file> patches            per patch: where the clocks go before it is accepted and while it is
                                             fetched (writer writing, rows there but no buffer, no rows yet)
  mc_timeline.py <file> waits                per clock: what keeps the next run from starting (patch, sides, runs alive)
  mc_timeline.py <file> blocks               per block: issue of its strips, idle until the next take, why
  mc_timeline.py <file> print <lo> <hi> [col ...]   the state changes between two clocks (relative to the first
                                             accepted request); default columns: the queue and both FSMs

Why it exists (2026-11-21): the card's counters said the fetch engine's ring was full half of a 4K frame; a ring four
times deeper changed nothing. Totals name a stage that waits, the timeline shows the one it waits for. First finding:
rec_fifo's next-block scan stops at a superblock start, so on a stream of one 64x64 block per superblock the block
FSM never takes a block early and idles from its last strip until the block's transform events are consumed."""
import collections
import sys
import numpy as np


def load(path):
    with open(path) as f:
        cols = f.readline().split()[1:]
        a = np.array([list(map(int, l.split())) for l in f])
    return cols, a[:, 0], a[:, 1:]


def per_clock(cols, cyc, v):
    n = cyc[-1] + 1
    idx = np.searchsorted(cyc, np.arange(n), side="right") - 1
    return {c: v[idx, i] for i, c in enumerate(cols)}


def rise(m):
    return np.flatnonzero(m[1:] & ~m[:-1]) + 1


def fall(m):
    return np.flatnonzero(~m[1:] & m[:-1]) + 1


def first_accept(X):
    return fall(X["rf_req_valid"] == 1)[0]


def summary(cols, cyc, v):
    C = {n: i for i, n in enumerate(cols)}
    g = lambda n: v[:, C[n]]
    dur = np.diff(np.append(cyc, cyc[-1] + 1))
    act = (g("bst") != 0) | (g("hst") != 0) | (g("vst") != 0) | (g("wr_busy") != 0)
    i0, i1 = np.argmax(act), len(act) - np.argmax(act[::-1])
    v, dur = v[i0:i1], dur[i0:i1]
    g = lambda n: v[:, C[n]]
    T = dur.sum()
    print(f"span {T} clocks, {len(v)} state changes")
    H, V = g("hst") != 0, g("vst") != 0
    rows = [("block FSM idle", g("bst") == 0), ("block FSM in B_MC_FETCH", g("bst") == 16), ("transform FSM busy", g("rs") != 0),
            ("H busy", H), ("V busy", V), ("H and V", H & V), ("V busy, stalled by the output FIFO", V & (g("f_stall") == 1)),
            ("a run waits between the sides (pend)", g("pend") == 1), ("four runs alive in the filter (the limit)", g("alive") == 4),
            ("writer busy", g("wr_busy") == 1), ("rows ready, writer waits for its buffer", (g("wr_busy") == 0) & (g("rows_ready") > 0)),
            ("run queue full", g("pq_n") == 2), ("run queue empty", g("pq_n") == 0), ("rec_held", g("rec_held") == 1)]
    if "nb_valid" in C:
        rows += [("block FSM idle, event offered, no block record to take", (g("bst") == 0) & (g("ev_valid") == 1) & (g("nb_valid") == 0)),
                 ("syntax holds a transform block (tx_done, no ack)", (g("tx_done") == 1) & (g("tx_ack") == 0))]
    if "lb_hst" in C:                                        # a build with the chroma lane
        LH, LV = g("lb_hst") != 0, g("lb_vst") != 0
        rows += [("chroma lane: H busy", LH), ("chroma lane: V busy", LV), ("chroma lane: both idle, nothing queued", ~LH & ~LV & (g("lb_pq_n") == 0) & (g("lb_sq_n") == 0)),
                 ("chroma lane: a strip waits to be taken", g("lb_req_valid") == 1), ("chroma lane: strips waiting for its fetch engine", g("lb_sq_n") != 0),
                 ("chroma lane: a run waits between the sides, lane held", (g("lb_pend") == 1) & (g("lb_v_hold") == 1)),
                 ("chroma lane held (v_hold)", g("lb_v_hold") == 1), ("luma H busy and chroma H busy", H & LH), ("luma V busy and chroma V busy", V & LV),
                 ("transform FSM busy on a block that writes nothing", (g("rs") != 0) & (g("tx_quiet") == 1)),
                 ("a transform block waits: its block not ready", (g("rs") == 0) & (g("ev_valid") == 1) & (g("ev_kind") == 0) & (g("ready0") == 0) & (g("ready1") == 0))]
    for name, m in rows:
        print(f"  {name:56s} {dur[m].sum():9d} {100 * dur[m].sum() / T:5.1f} %")
    print("  events: " + ", ".join(f"{n} {int((g(n) * dur).sum())}" for n in ("mc_start", "rf_done", "mc_done", "blk_take")))


def runs(cols, cyc, v):
    X = per_clock(cols, cyc, v)
    start, rfd, done = (np.flatnonzero(X[n] == 1) for n in ("mc_start", "rf_done", "mc_done"))
    acc, req = fall(X["rf_req_valid"] == 1), rise(X["rf_req_valid"] == 1)
    n = min(len(acc), len(rfd), len(start), len(done), len(req))
    acc, rfd, start, done, req = acc[:n], rfd[:n], start[:n], done[:n], req[:n]
    m = lambda x: f"{np.mean(x):8.1f} (median {np.median(x):7.1f})"
    print(f"{n} runs, clocks:")
    for name, d in (("request raised -> accepted", acc - req), ("accepted -> patch complete", rfd - acc), ("patch complete -> run start", start - rfd),
                    ("run start -> run done", done - start), ("start -> next start", np.diff(start))):
        print(f"  {name:32s} {m(d)}")

    def true_since(mask, at):                             # first clock of the run of trues ending just before `at`
        f0 = np.flatnonzero(~mask)
        out = np.empty(len(at), dtype=int)
        for i, x in enumerate(at):
            k = np.searchsorted(f0, x - 1, side="right") - 1
            out[i] = x if not mask[x - 1] else (f0[k] + 1 if k >= 0 else 0)
        return out
    conds = {"its patch": rfd, "the filter (h side idle, not pend, fewer than 4 alive)": true_since((X["hst"] == 0) & (X["pend"] == 0) & (X["alive"] < 4), start),
             "its run record (rec_held)": true_since(X["rec_held"] == 0, start)}
    cause, wait = collections.Counter(), collections.defaultdict(list)
    for i in range(n):
        c = {k: a[i] for k, a in conds.items()}
        k = max(c, key=c.get)
        cause[k] += 1
        wait[k].append(c[k] - sorted(c.values())[-2])
    print("  what a run's start waited for last (runs, mean clocks after the next-latest condition):")
    for k, c in cause.most_common():
        print(f"    {k:58s} {c:5d} {np.mean(wait[k]):8.1f}")


def patches(cols, cyc, v):
    """Where a patch's clocks go (K60-94, 2026-11-28: with a perfect memory a patch still took 473 clocks for 355
    written words after waiting 190 to be accepted). Two intervals per patch, each split by what the fetch engine does
    in every clock: the writer writes a word (wr_busy), rows are there and the writer has no buffer (rows_ready, not
    wr_busy), no row is ready (the address side or the memory), by the address FSM's state."""
    X = per_clock(cols, cyc, v)
    rfd = np.flatnonzero(X["rf_done"] == 1)
    acc, req = fall(X["rf_req_valid"] == 1), rise(X["rf_req_valid"] == 1)
    n = min(len(acc), len(rfd), len(req))
    wr = X["wr_busy"] == 1
    rows = X["rows_ready"] > 0
    kinds = [("writer writes a word", wr), ("rows ready, writer has no buffer", ~wr & rows)]
    names = ("A_IDLE", "A_PREP", "A_ADDR", "A_ROW", "A_AR")          # ref_fetch's ast_t
    for a in sorted(set(int(x) for x in np.unique(X["ast"]))):
        nm = names[a] if a < len(names) else str(a)
        for what, m in (("rows issued, their data not in", X["rows_alloc"] > 0), ("no row issued", X["rows_alloc"] == 0)):
            kinds.append((f"no row ready ({what}), address FSM {nm}", ~wr & ~rows & (X["ast"] == a) & m))
    for title, lo, hi in (("request raised -> accepted", req[:n], acc[:n]), ("accepted -> patch complete", acc[:n], rfd[:n])):
        tot = int((hi - lo).sum())
        print(f"{title}: {n} patches, {tot / n:.1f} clocks a patch")
        for name, mask in kinds:
            c = np.concatenate(([0], np.cumsum(mask)))
            k = int((c[hi] - c[lo]).sum())
            if k:
                print(f"  {name:66s} {k / n:8.1f}  {100.0 * k / max(tot, 1):5.1f} %")
    words = int(wr.sum())
    print(f"written words: {words}, {words / n:.1f} a patch; patches with a second one accepted before the first is complete: "
          f"{int((acc[1:n] < rfd[:n - 1]).sum())}")


def blocks(cols, cyc, v):
    X = per_clock(cols, cyc, v)
    take = np.flatnonzero(X["blk_take"] == 1)
    idle_from = rise(X["bst"] == 0)                         # the block FSM returns to idle: its strips are issued
    done = np.flatnonzero(X["mc_done"] == 1)
    per, idl, tail, why = [], [], [], collections.Counter()
    gap = 4 * np.median(np.diff(take)) if len(take) > 2 else 0     # a longer take-to-take span is the pause between two frames
    for i in range(len(take) - 1):
        t0, t1 = take[i], take[i + 1]
        if gap and t1 - t0 > gap:
            continue
        k = idle_from[(idle_from > t0) & (idle_from < t1)]
        if not len(k):
            continue
        per.append(t1 - t0); idl.append(t1 - k[-1])
        d = done[(done > t0) & (done <= t1)]
        tail.append(t1 - d[-1] if len(d) else 0)
        if "nb_valid" in X:
            seg = slice(k[-1], t1)
            kinds = X["ev_kind"][seg][(X["ev_valid"][seg] == 1) & (X["nb_valid"][seg] == 0)]
            why["event offered, no block record to take"] += len(kinds)
            why["nothing offered"] += int((X["ev_valid"][seg] == 0).sum())
    print(f"{len(per)} blocks (inside frames): period {np.mean(per):.0f} clocks, block FSM idle before the next take {np.mean(idl):.0f}, median {np.median(idl):.0f} ({100 * np.sum(idl) / np.sum(per):.1f} %), "
          f"of which after the block's last run was done {np.mean(tail):.0f}")
    for k, c in why.items():
        print(f"  while idle: {k} {c} clocks")
    if "blk_info" in X:
        # the next block's record: how long it sat in the queue before it was taken
        info = np.flatnonzero(X["blk_info"] == 1)
        sat = [t - info[info < t][-1] for t in take[1:] if len(info[info < t])]
        print(f"  a block record sits in the queue {np.mean(sat):.0f} clocks before it is taken (median {np.median(sat):.0f})")


def waits(cols, cyc, v):
    """Per clock: what keeps the next run from starting. The 'runs' table names the LAST condition a start waited for
    and misled once (2026-11-23: 'its patch' for a third of the starts read as a slow fetch, while a patch was ready
    96 % of the frame and the filter held back for the output of the runs alive)."""
    X = per_clock(cols, cyc, v)
    t0 = first_accept(X)
    n = len(X["bst"]) - t0
    lim = int(X["alive"].max())
    h0, pq, np_ = X["hst"] == 0, X["pq_n"] > 0, X["pend"] == 0
    print(f"span {n} clocks; most runs alive at once: {lim}")
    for name, m in (("a patch is queued, horizontal side busy", pq & ~h0),
                    ("a patch is queued, horizontal side idle, a run waits between the sides", pq & h0 & ~np_),
                    (f"a patch is queued, filter free, {lim} runs alive (their output is leaving)", pq & h0 & np_ & (X["alive"] == lim)),
                    (f"a patch is queued, filter free, fewer than {lim} alive (the patch is not complete, or its record is held)", pq & h0 & np_ & (X["alive"] < lim)),
                    ("no patch queued, horizontal side busy", ~pq & ~h0),
                    ("no patch queued, horizontal side idle", ~pq & h0),
                    ("output FIFO not empty (one word a cycle leaves)", X["f_empty"] == 0),
                    ("vertical side stalled by the output FIFO", X["f_stall"] == 1)):
        c = int(m[t0:].sum())
        print(f"  {name:<100} {c:8d} {100.0 * c / n:5.1f} %")


def show(cols, cyc, v, lo, hi, names):
    X = per_clock(cols, cyc, v)
    t0 = first_accept(X)
    names = names or [n for n in ("bst", "rs", "pq_n", "hst", "vst", "ev_valid", "ev_kind", "nb_valid", "ready0", "ready1", "q_count", "tx_inflight") if n in X]
    pulses = [n for n in ("blk_take", "mc_start", "mc_done", "rf_done", "blk_info", "tx_ack") if n in X]
    last = None
    for t in range(max(0, t0 + lo), min(len(X["bst"]), t0 + hi + 1)):
        key = tuple(int(X[n][t]) for n in names + pulses)
        if key != last:
            print(t - t0, " ".join(f"{n}={x}" for n, x in zip(names, key)), " ".join(p.upper() for p, x in zip(pulses, key[len(names):]) if x))
            last = key


if __name__ == "__main__":
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    cols, cyc, v = load(sys.argv[1])
    cmd = sys.argv[2]
    if cmd == "summary":
        summary(cols, cyc, v)
    elif cmd == "runs":
        runs(cols, cyc, v)
    elif cmd == "blocks":
        blocks(cols, cyc, v)
    elif cmd == "patches":
        patches(cols, cyc, v)
    elif cmd == "waits":
        waits(cols, cyc, v)
    elif cmd == "print":
        show(cols, cyc, v, int(sys.argv[3]), int(sys.argv[4]), sys.argv[5:])
    else:
        sys.exit(__doc__)
