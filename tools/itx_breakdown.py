#!/usr/bin/env python3
"""itx_breakdown.py: where the clocks of R_ITX_W go, and what candidate designs of the inverse transform save, over
whole clips (K60-135, docs/itx-fast.md). Built on tools/recon_whatif.py: the same census, the same cost rules.

  itx_breakdown.py <prefix>... --recon-csv-dir DIR --image TAG --base FILE [--cand-dir DIR] [--cand FILE...]
                   [--split NAME,NAME,...]

<prefix>            census of a clip (tools/tx_census.py blocks), named <clip> or census_<clip>
--base FILE         candidate file of the design on the card (tools/recon_candidates/T_landed.json for
                    u200-k4b490-5e4978b); its R_ITX_W is compared with the card's counter on every frame first
--cand-dir / --cand candidates to rank (tools/recon_candidates/itx/*.json)
--split             candidate names whose saving is split by the card's R_IDLE share of the frame

Prints markdown:
  1. per clip, R_ITX_W of the base design by transform size x pass x part (load, levels, store, pass overhead), by
     eob class, by row extent, by size x row extent, by the 1D class of each pass
  2. per clip, every candidate: R_ITX_W, the DQ tail states, stage clocks (all R_ states but R_IDLE), the frame with
     the most stage clocks, and the card's longest frame
  3. per clip, for the --split candidates: frames classed by the card's R_IDLE share (< 20 %, 20-50 %, > 50 %), the
     modelled stage clocks saved in each class

Parts of a pass (rules in recon_whatif.py's header):
  engine pass   load = vectors shifted in (one a clock), levels = clocks the level engine computes, store = vectors
                shifted out, overhead = S_GSZ + S_GO + the engine's done register, a group (3)
  stream pass   load = vectors (one a clock through the row unit), overhead = 5 (S_GSZ + four pipeline stages)
  block         3 clocks outside the passes: start seen, S_DONE, done seen by the transform FSM
"""
import argparse
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import recon_whatif as rw  # noqa: E402

PARTS = ["load", "levels", "store", "pfix"]
EOB_CLASSES = [("1", 1, 1), ("2-4", 2, 4), ("5-16", 5, 16), ("17-64", 17, 64), ("65-256", 65, 256), ("257+", 257, 1 << 20)]
REXT_CLASSES = [("1", 1, 1), ("2", 2, 2), ("3-4", 3, 4), ("5-8", 5, 8), ("9-16", 9, 16), ("17-32", 17, 32)]
IDLE_CLASSES = [("< 20 %", 0.0, 0.2), ("20-50 %", 0.2, 0.5), ("> 50 %", 0.5, 1.01)]
ITX_TAIL = ["R_DQ_LAST2", "R_ITX_START"]


def m_(x):
    return f"{x / 1e6:.2f}"


def pc(a, b):
    return f"{100.0 * a / b:.1f}" if b else "-"


def breakdown(out, clip, blk, rules):
    p = out.append
    res = blk["resid"] == 1
    parts = rw.itx_block(blk, rules, parts=True)
    tot_b = sum(parts.values())
    T = tot_b.sum()
    sz = blk["txsz"]; w = rw.TX_W[sz]; h = rw.TX_H[sz]
    eob = blk["eob"]; rext = np.maximum(blk["rext"], 1)
    tt = np.where(res, blk["txtype"], 0)
    rcls = rw.ROW_CLS[tt]; ccls = rw.COL_CLS[tt]
    row_b = sum(parts["r_" + k] for k in PARTS); col_b = sum(parts["c_" + k] for k in PARTS)
    nres = int(res.sum())
    p(f"\n### {clip}: R_ITX_W by transform size, pass and part\n")
    p(f"{nres:,} blocks with a residual of {len(res):,} transform blocks; R_ITX_W {T:,.0f} clocks, {T / nres:.1f} a block. "
      "Cells: % of the clip's R_ITX_W.\n")
    p("| size | blocks % | clocks a block | R_ITX_W % | row: load | levels | store | overhead | col: load | levels | store | overhead | block (3) |")
    p("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
    order = sorted(range(19), key=lambda s: -tot_b[res & (sz == s)].sum())
    for s in order:
        m = res & (sz == s)
        if not m.any():
            continue
        cells = [pc(parts[d + k][m].sum(), T) for d in ("r_", "c_") for k in PARTS]
        p(f"| {rw.TX_W[s]}x{rw.TX_H[s]} | {pc(m.sum(), nres)} | {tot_b[m].mean():.1f} | {pc(tot_b[m].sum(), T)} | " + " | ".join(cells) +
          f" | {pc(parts['fixed'][m].sum(), T)} |")
    cells = [pc(parts[d + k].sum(), T) for d in ("r_", "c_") for k in PARTS]
    p(f"| **all** | 100.0 | {T / nres:.1f} | 100.0 | " + " | ".join(cells) + f" | {pc(parts['fixed'].sum(), T)} |")
    p(f"\nRow pass {pc(row_b.sum(), T)} %, column pass {pc(col_b.sum(), T)} %, outside the passes {pc(parts['fixed'].sum(), T)} %.")

    def class_table(title, key, classes, label):
        p(f"\n### {clip}: R_ITX_W by {title}\n")
        p(f"| {label} | blocks % | clocks a block | R_ITX_W % | row pass % | column pass % | of the column pass: levels % | load + store % |")
        p("|---|---:|---:|---:|---:|---:|---:|---:|")
        for name, lo, hi in classes:
            m = res & (key >= lo) & (key <= hi)
            if not m.any():
                continue
            p(f"| {name} | {pc(m.sum(), nres)} | {tot_b[m].mean():.1f} | {pc(tot_b[m].sum(), T)} | {pc(row_b[m].sum(), T)} | "
              f"{pc(col_b[m].sum(), T)} | {pc(parts['c_levels'][m].sum(), T)} | {pc((parts['c_load'] + parts['c_store'])[m].sum(), T)} |")
    class_table("eob class", eob, EOB_CLASSES, "eob")
    class_table("row extent (rext: rows of the coefficient matrix that hold a scan position below eob)", rext, REXT_CLASSES, "rext")

    p(f"\n### {clip}: R_ITX_W by size and row extent\n")
    p("Cells: % of the clip's R_ITX_W (blocks of that size and extent, both passes); in brackets the share of the size's blocks.\n")
    p("| size | " + " | ".join("rext " + n for n, _, _ in REXT_CLASSES) + " |")
    p("|---|" + "---:|" * len(REXT_CLASSES))
    for s in order[:8]:
        m = res & (sz == s)
        if not m.any():
            continue
        cells = []
        for _, lo, hi in REXT_CLASSES:
            mm = m & (rext >= lo) & (rext <= hi)
            cells.append(f"{pc(tot_b[mm].sum(), T)} ({pc(mm.sum(), m.sum())})")
        p(f"| {rw.TX_W[s]}x{rw.TX_H[s]} | " + " | ".join(cells) + " |")

    p(f"\n### {clip}: R_ITX_W by the 1D transform of each pass\n")
    p("| pass | DCT % | ADST8 / ADST16 % | stream (identity, ADST4, WHT) % |")
    p("|---|---:|---:|---:|")
    for name, cls, n_pts, v in (("row", rcls, w, row_b), ("column", ccls, h, col_b)):
        stream = (cls >= 2) | ((cls == 1) & (n_pts == 4))
        p(f"| {name} | {pc(v[res & ~stream & (cls == 0)].sum(), T)} | {pc(v[res & ~stream & (cls == 1)].sum(), T)} | {pc(v[res & stream].sum(), T)} |")
    flat = res & (np.minimum(rext, np.minimum(h, 32)) == 1) & (ccls == 0)
    dc = res & (eob == 1) & (rcls == 0) & (ccls == 0)
    p(f"\nBlocks with rext = 1 and a DCT column pass: {pc(flat.sum(), nres)} % of the blocks, their column passes "
      f"{pc(col_b[flat].sum(), T)} % of R_ITX_W. Blocks with eob = 1 and DCT both ways: {pc(dc.sum(), nres)} % of the blocks, "
      f"{pc(tot_b[dc].sum(), T)} % of R_ITX_W.")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("prefix", nargs="+")
    ap.add_argument("--recon-csv-dir", required=True)
    ap.add_argument("--image", required=True)
    ap.add_argument("--base", required=True)
    ap.add_argument("--cand", action="append")
    ap.add_argument("--cand-dir")
    ap.add_argument("--split", default="")
    a = ap.parse_args()
    base = rw.load_candidate(a.base)
    files = list(a.cand or [])
    if a.cand_dir:
        files += sorted(str(x) for x in Path(a.cand_dir).glob("*.json"))
    cands = [dict(base, name="T (on the card)")] + [rw.load_candidate(f) for f in files]
    clips = [rw.clip_name(x) for x in a.prefix]
    cards = {c: rw.read_card(Path(a.recon_csv_dir) / f"recon_{c}_{a.image}.csv") for c in clips}
    out = []
    p = out.append

    # ---- 0. the base design against the card
    p(f"## The base design against the card ({a.image})\n")
    p("| clip | frames | blocks | R_ITX_W card | R_ITX_W model | frames equal | R_ADD frames equal | R_DQ.. R_ITX_START frames equal |")
    p("|---|---:|---:|---:|---:|---:|---:|---:|")
    results = {}
    overlap = None
    for cand in cands:
        results[cand["name"]], overlap = rw.run_candidate(a.prefix, cand["rules"], cards, overlap)
        print(f"[itx_breakdown] {cand['name']} done", file=sys.stderr, flush=True)
    bres = results[cands[0]["name"]]
    for clip in clips:
        frames, per = bres[clip]
        nums = [f["frame"] for f in frames]
        card = cards[clip]
        def eq(names):
            mdl = sum(per[s] for s in names); crd = np.array([sum(card[x][s] for s in names) for x in nums], dtype=float)
            return int((mdl == crd).sum()), crd.sum(), mdl.sum()
        e_itx, c_itx, m_itx = eq(["R_ITX_W"])
        e_add, _, _ = eq(["R_ADD"])
        e_dq, _, _ = eq(["R_DQ", "R_DQ_LAST", "R_DQ_LAST2", "R_ITX_START"])
        p(f"| {clip} | {len(nums)} | {sum(f['n'] for f in frames):,} | {c_itx:,.0f} | {m_itx:,.0f} | {e_itx} / {len(nums)} | "
          f"{e_add} / {len(nums)} | {e_dq} / {len(nums)} |")

    # ---- 1. breakdown
    p("\n## 1. Where the clocks of R_ITX_W are (base design, cost model)\n")
    for prefix, clip in zip(a.prefix, clips):
        _, blk = rw.load_census(prefix)
        breakdown(out, clip, blk, base["rules"])

    # ---- 2. candidates
    p("\n## 2. Candidates\n")
    p("| name | file | rules beyond T | what |")
    p("|---|---|---|---|")
    import json
    for cand in cands[1:]:
        extra = {k: v for k, v in cand["rules"].items() if base["rules"].get(k) != v}
        p(f"| {cand['name']} | {Path(cand['file']).name} | `{json.dumps(extra, sort_keys=True)}` | {cand['desc']} |")
    stage_names = [s for s in rw.STATES]
    for clip in clips:
        frames, bper = bres[clip]
        nums = [f["frame"] for f in frames]
        card = cards[clip]
        ctot = np.array([sum(card[x][s] for s in rw.STATES + ["R_IDLE"]) for x in nums], dtype=float)
        longest = int(np.argmax(ctot))
        bstage = sum(bper[s] for s in stage_names)
        p(f"\n### {clip}\n")
        p(f"Clocks in millions (cost model). Stage = every R_ state but R_IDLE. DQ tail = R_DQ_LAST2 + R_ITX_START. Worst frame = "
          f"the frame with the most stage clocks under the candidate. The card's longest frame is frame {nums[longest]} "
          f"({ctot[longest] / 1e6:.2f} M clocks, R_IDLE {pc(card[nums[longest]]['R_IDLE'], ctot[longest])} %).\n")
        p("| candidate | R_ITX_W | of T % | DQ tail | stage | of T % | saved | worst frame | its stage clocks | of T % | longest frame's stage clocks | of T % |")
        p("|---|---:|---:|---:|---:|---:|---:|---|---:|---:|---:|---:|")
        for cand in cands:
            _, per = results[cand["name"]][clip]
            stage = sum(per[s] for s in stage_names)
            i = int(np.argmax(stage))
            tail = sum(per[s] for s in ITX_TAIL).sum()
            p(f"| {cand['name']} | {m_(per['R_ITX_W'].sum())} | {pc(per['R_ITX_W'].sum(), bper['R_ITX_W'].sum())} | {m_(tail)} | "
              f"{m_(stage.sum())} | {pc(stage.sum(), bstage.sum())} | {m_(bstage.sum() - stage.sum())} | f{nums[i]} | {m_(stage[i])} | "
              f"{pc(stage[i], bstage[i])} | {m_(stage[longest])} | {pc(stage[longest], bstage[longest])} |")

    # ---- 3. the saving by the card's idle share
    split = [x for x in a.split.split(",") if x]
    if split:
        p("\n## 3. The saving by how much of the frame the stage idles on the card\n")
        p("Frames classed by the card's R_IDLE share of the frame's clocks (all R_ states). Frame clocks: the card. Stage "
          "clocks and savings: the cost model. A saving is frame time only where the stage sets the pace; in a frame that "
          "idles half its clocks most of it turns into more idle.\n")
        for clip in clips:
            frames, bper = bres[clip]
            nums = [f["frame"] for f in frames]
            card = cards[clip]
            ctot = np.array([sum(card[x][s] for s in rw.STATES + ["R_IDLE"]) for x in nums], dtype=float)
            idle = np.array([card[x]["R_IDLE"] for x in nums], dtype=float)
            share = idle / ctot
            bstage = sum(bper[s] for s in stage_names)
            p(f"\n### {clip}\n")
            p("| R_IDLE share | frames | frame clocks (card), M | % of the clip | stage clocks T, M | " +
              " | ".join(f"{n}: saved, M | % of the class's frame clocks" for n in split) + " |")
            p("|---|---:|---:|---:|---:|" + "---:|---:|" * len(split))
            for name, lo, hi in IDLE_CLASSES + [("all", 0.0, 1.01)]:
                m = (share >= lo) & (share < hi)
                cells = []
                for n in split:
                    _, per = results[n][clip]
                    st = sum(per[s] for s in stage_names)
                    sv = (bstage - st)[m].sum()
                    cells.append(f"{m_(sv)} | {pc(sv, ctot[m].sum())}")
                p(f"| {name} | {int(m.sum())} | {m_(ctot[m].sum())} | {pc(ctot[m].sum(), ctot.sum())} | {m_(bstage[m].sum())} | " + " | ".join(cells) + " |")
    print("\n".join(out))


if __name__ == "__main__":
    main()
