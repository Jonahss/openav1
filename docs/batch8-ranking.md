# Batch 8 ranking: what limits 4thTTlsnjFo and taras-YGehldC-PA on u200-k4b790-5de5f28 (task 622, K60-166)

Written 2026-12-04/05 by a sub-instance of Claw, from the card's own per-frame counters of the standing image
(`~/measure4k/{perf,recon}_<clip>_u200-k4b790-5de5f28.csv`, the run in `~/measure4k/clips4k_u200-k4b790-5de5f28.txt`)
and from simulations of single frames in the card's configuration. Every clock figure is at **90 MHz** (the image's
`MMCM: VCO 900 MHz, clk = VCO/10 = 90000000 Hz`, `~/logs/u200-k4b790-5de5f28.log` line 98). The clips4k summary
printed its ms "at 80 MHz" and read 12.5 % high; `bin/clips4k.sh` is fixed on this branch.

## Short answer

1. **Reconstruction's own work is the largest bucket of time**: 41 % of 4thTT's clocks and 62 % of taras's, and on
   taras's worst frames 85-97 %. Most of it is **intra prediction** (IP_W + EDGE + CfL: 36 % of all taras clocks,
   55-72 % of its 20 worst frames), because taras's worst frames are inter frames coded almost entirely intra
   (77-95 % of the area). The transform is the smaller part (14 % of the clocks in both clips).
2. **Waiting for inter prediction** (the transform FSM idle with a block whose motion compensation has not landed) is
   the second bucket: 38 % of 4thTT's clocks, 28 % of taras's, 75-90 % of every frame under 5 kB. It sets a **floor
   of 17.1-18.5 ms on a nearly empty 4K frame**, above the 16.7 ms budget. Inside MC the filter is the busy part
   (80-94 % of an empty frame's clocks), the reference fetch is never busy alone and the filter never waits for a
   patch: the fetch is not the pace on this image.
3. **Starvation by the symbol decoders** is 10 % of 4thTT's clocks and 4 % of taras's, but 22-45 % of 4thTT's worst
   frames (frames 1, 18, 52, 35, 65: 174-213 ms). The cause is structural: the four tile engines **take turns**
   instead of working side by side. Reconstruction takes the four tile columns in raster order per superblock row
   and each engine can run only a few transform blocks ahead (`rec_fifo`: 32 events, 8 coefficient slots), so the
   engines' busy shares add up to 89-96 % of the clock in every window simulated so far on 4thTT frame 1: about one
   engine's worth of work at a time.
4. Everything else is small: mode-info writer 0.6-0.8 %, holds 0-0.2 %, host gap between frames 1.1-1.2 %.

Recommended order for batch 8: (1) intra prediction throughput, (2) the MC filter path, (3) letting the four engines
run side by side, (4) transform. Evidence and limits below.

## 1. Time budget as a partition (tools/host/perf_budget.py)

Frame clocks C = the block FSM's states summed (B_*); the transform FSM's states (R_*) sum to the same within one
readout (largest difference 11,397 clocks on any frame of either clip). Buckets, each clock in exactly one:

| bucket | counters | meaning |
|---|---|---|
| work | every R_ state but R_IDLE, R_MIW | reconstruction doing a block (edge, intra, CfL, dequant, transform, add) |
| miw | R_MIW | waiting for the mode-info writer |
| pred | W_tx_waits_prediction + W_tx_waits_mc_drain | R_IDLE: the block's inter prediction not landed / MC output not drained |
| syn | PERF_REC | R_IDLE: tile busy, the current engine's queue empty, reconstruction not busy |
| hold | H_frame_state + H_fb0_window + H_row_store | held from outside |
| tail | C - T_tile_busy | outside the tile (host register writes, the readout) |
| rest | R_IDLE - the four above | idle with no counter naming it (queue empty while the block FSM predicts; a superblock start at the head) |

All four wait counters are conditioned on R_IDLE or (PERF_REC) on reconstruction not busy, so they do not overlap
`work`; `rest` came out non-negative on all 517 frames (the script stops otherwise). Unattributed: `rest`,
8.5 % (4thTT) and 4.2 % (taras) of the clips' clocks; it is at most the syntax wait plus the superblock-start waits
(`W_nothing_offered` minus tail, i.e. queue empty whatever the FSMs do, is 19.9 % / 9.8 %, an upper bound for syn +
that part of rest).

4thTTlsnjFo, 256 frames, 19.5 fps from the counters (18.9 fps measured end to end), mean 51.3 ms, worst 212.7 ms:

| class | frames | time % | ms | work | miw | pred | syn | hold | tail | rest | (ip) | (itx) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| < 500 B | 8 | 1.0 | 17.1 | 5.6 | 1.1 | 75.2 | 0.2 | 13.4 | 3.6 | 0.9 | 0.1 | 0.2 |
| 500-5k | 10 | 1.5 | 19.8 | 10.8 | 1.0 | 79.4 | 0.8 | 3.3 | 3.1 | 1.6 | 0.3 | 2.8 |
| 5k-20k | 56 | 12.6 | 29.5 | 14.3 | 1.0 | 74.3 | 3.7 | 0.0 | 2.1 | 4.6 | 1.7 | 5.0 |
| 20k-50k | 98 | 32.6 | 43.7 | 33.4 | 0.9 | 50.2 | 5.8 | 0.0 | 1.4 | 8.4 | 10.3 | 11.9 |
| 50k-100k | 57 | 27.1 | 62.3 | 50.3 | 0.8 | 29.1 | 8.7 | 0.0 | 1.0 | 10.2 | 22.1 | 16.2 |
| >= 100k | 27 | 25.2 | 122.4 | 58.1 | 0.6 | 9.5 | 21.7 | 0.0 | 0.5 | 9.6 | 28.1 | 20.4 |
| worst 20 | 20 | 20.8 | 136.3 | 58.7 | 0.6 | 7.2 | 23.7 | 0.0 | 0.4 | 9.4 | 28.5 | 20.9 |
| all | 256 | 100 | 51.3 | 41.1 | 0.8 | 38.0 | 10.2 | 0.2 | 1.2 | 8.5 | 16.6 | 14.1 |

taras-YGehldC-PA, 261 frames, 17.7 fps from the counters (17.3 measured), mean 56.4 ms, worst 138.0 ms:

| class | frames | time % | ms | work | miw | pred | syn | hold | tail | rest | (ip) | (itx) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| < 500 B | 3 | 0.4 | 18.5 | 5.0 | 1.0 | 89.5 | 0.1 | 0.0 | 3.5 | 0.8 | 0.0 | 0.1 |
| 500-5k | 15 | 1.9 | 18.5 | 14.6 | 1.0 | 77.6 | 0.7 | 1.5 | 3.4 | 1.2 | 3.3 | 2.4 |
| 5k-20k | 11 | 2.8 | 37.5 | 43.3 | 0.7 | 48.9 | 2.1 | 0.0 | 1.7 | 3.3 | 20.7 | 8.5 |
| 20k-50k | 137 | 45.0 | 48.3 | 50.2 | 0.7 | 38.0 | 4.7 | 0.0 | 1.3 | 5.2 | 25.0 | 12.2 |
| 50k-100k | 72 | 32.9 | 67.3 | 69.1 | 0.6 | 20.5 | 4.6 | 0.0 | 1.0 | 4.3 | 40.7 | 15.5 |
| >= 100k | 23 | 17.0 | 108.6 | 89.0 | 0.5 | 4.2 | 3.7 | 0.0 | 0.6 | 2.1 | 60.2 | 17.5 |
| worst 20 | 20 | 15.3 | 112.6 | 91.4 | 0.5 | 2.5 | 3.3 | 0.0 | 0.6 | 1.7 | 63.1 | 17.3 |
| all | 261 | 100 | 56.4 | 62.0 | 0.6 | 27.7 | 4.3 | 0.0 | 1.1 | 4.2 | 35.5 | 13.9 |

(ip = IP_W + IP_START + EDGE + CfL + palette; itx = ITX_W + ITX_START + DQ*; both are parts of work.) Per-frame rows of
the 20 worst frames: `python3 tools/host/perf_budget.py <perf> <recon> --clock 90` (section 6).

How to read Claw's first reading against this: "no block record with the MC pipeline empty" (24-68 %) is the **block
FSM's** view (it idles waiting for the next block record) and overlaps reconstruction's work, so it is not a wait of
the stage; "transform at work" and "starved by syntax" are both true of the same frame because they alternate block
by block (section 2).

**What the worst frames are made of** (`tools/tx_census.py` census; intra share of the transform-block area):
4thTT frames 1, 18, 52, 65, 199 are mixed (32-48 % intra) with many coefficients (mean eob 28-48 a residual block)
and are syntax-starved (syn 30-45 %); frames 0, 80, 97, 212, 240 are 76-100 % intra and reconstruction-bound (work
75-94 %). taras's worst frames 1, 20, 51, 74, 118, 234, 250 are 87-95 % intra (frame 0 is the key frame), with CfL on
5-9 % of the chroma area costing 15-21 % of the frame's clocks (CfL is about 3 clocks a sample: R_CFL_W = 2 w h + 3).

## 2. Per engine: the four tile engines take turns (simulation, interim)

Both clips have **4 tile columns x 1 tile row, 64x64 superblocks, on every frame** (`tb/obu_parser.py`), so eight
engines cannot help them.

`rtl/tile_engines.sv`: one reconstruction stage takes the engines' events "in raster order per superblock row: column
0's events until its superblock start for the next row shows at the head of its queue, then column 1's"; the arbiter
switches only while reconstruction is idle. Each engine's queue (`rtl/rec_fifo.sv`) holds 32 events and accepts a
transform block only while one of its 8 coefficient slots is free. A tile's superblock row holds hundreds of transform
blocks (4thTT frame 1: 82,410 in 34 rows x 4 columns, about 600 a tile row), so an engine that is not the current one
fills its queue in a few blocks and then waits (S_TX_EMIT). PERF_SYN and PERF_REC (dec_top) are read from the
**current** engine only (`tx_done = e_tx_done[cur]`).

Card-form simulations (`bin/whatif_frame.sh --card ... --image u200-k4b790-5de5f28 TS_PERF_SYN=1`, the image's
decoder line `FBX 12 FBY 12 FRAME_WIN 5 fb2 3 SB128 1 TE 4 REF_RING 16 HW8 0 RCH2 1 PK10 1 ITX_UNROLL 1`). Busy = an
engine's states other than done and emit (`tools/syn_engines.py`'s definition), per 400,000-clock window, from
`tools/syn_busysum.py`. **Interim: the frames are not finished, so no VERDICT yet; these windows are not yet shown to
match the card.**

| frame | card: work / syn | window | busy e0 e1 e2 e3 | sum | emit e0 e1 e2 e3 |
|---|---|---|---|---:|---|
| 4thTT 1 (485 kB, worst) | 41.6 / 44.5 % | 0-0.4 M | 31.7 20.6 14.7 22.1 | 89.1 | 68 79 85 78 |
| | | 0.4-0.8 M | 15.6 39.2 27.5 9.1 | 91.5 | 84 61 73 91 |
| | | 0.8-1.2 M | 30.8 43.6 12.2 9.8 | 96.4 | 69 56 88 90 |
| taras 1 (189 kB, recon-bound) | 93.9 / 3.6 % | 0-0.4 M | 28.7 5.0 12.9 14.7 | 61.3 | 71 95 87 85 |
| | | 0.4-0.8 M | 12.1 10.4 20.0 11.3 | 53.8 | 88 90 80 89 |
| 4thTT 3 (26 kB, mid) | 34 % class | 0-0.4 M | 23.9 22.6 11.2 23.9 | 81.5 | 76 77 89 76 |
| | | 0.4-0.8 M | 17.6 19.0 10.9 31.9 | 79.4 | 82 81 89 68 |

Reading: on the syntax-starved frame the four engines' busy shares add to 89-96 % of the clock while each one spends
56-91 % waiting with a full queue: about one engine works at a time. No engine is flat out (at most 44 %) and no engine
is idle because its tile ended (done 0 %). So the engines are neither individually too slow nor unbalanced: they are
serialized by the hand-off to the single reconstruction stage. On the reconstruction-bound taras frame the sum is
54-61 % (the engines wait for reconstruction, as the card's work 94 % says).

So "starved by symbol decoding" and "transform busy" interleave **block by block**: while reconstruction works the
current engine's blocks it is busy; when it drains them it waits for that same engine (syn), while the other three
engines sit full. With the engines side by side, the syntax side of 4thTT frame 1 would need about the busiest
engine's share (44 % in the worst window) instead of the sum (96 %).

## 3. What-if ranking over the whole clips

Method A, bucket bounds (`perf_budget.py --whatif`): each frame's clocks less the bucket (or half of it). This is the
**most** removing a limit can give: it assumes no other wait grows in its place, which is false where two limits
interleave.

| bucket | 4thTT gone: fps / worst ms | halved | taras gone | halved |
|---|---|---|---|---|
| today | 19.5 / 212.7 | | 17.7 / 138.0 | |
| work (reconstruction) | 33.1 / 124.3 | 24.6 / 168.5 | 46.6 / 35.0 | 25.7 / 74.5 |
| pred (inter prediction) | 31.4 / 207.2 | 24.1 / 209.9 | 24.5 / 136.5 | 20.6 / 137.3 |
| syn (symbol decode) | 21.7 / 154.3 | 20.6 / 176.7 | 18.5 / 131.9 | 18.1 / 135.0 |
| rest (unnamed idle) | 21.3 / 196.5 | 20.4 / 201.4 | 18.5 / 135.9 | 18.1 / 137.0 |
| miw / hold / tail | <= 19.7 | | <= 17.9 | |

Frames still over 16.7 ms with one bucket gone: work 229 of 256 / 180 of 261, pred 159 / 230, syn 256 / 261, hold
243 / 258, tail 245 / 256 (the last two only on near-empty frames that sit just over the budget). No single lever
reaches 60 fps; reconstruction work and prediction waits together are what most frames need.

Method B, reconstruction designs priced block by block (`tools/recon_whatif.py`, base = the image's own design
`tools/recon_candidates/itx/f1_rtl_itx2d_unroll.json`: T_landed + ITX_UNROLL). **Baseline gate passed on both clips:
every state but R_MIW equals the card on every frame** ("equal to the card on every frame: SETUP, PAL, PAL_LAST, EDGE,
IP_START, IP_W, CFL_L, ... ADD_LAST4, FIN"); R_MIW 108.8 % / 105.7 % of the card with no idle gap, set to the card by
the documented overlap rule. Frame times = card frame clocks less the stage clocks saved (`perf_budget.py --stage`,
which checks the model's today against the card's work + miw: 0.00 % on every frame). Same bound caveat as method A.

| candidate (on top of the image's design) | 4thTT stage saved | fps / worst ms | taras stage saved | fps / worst ms |
|---|---:|---|---:|---|
| today | | 19.5 / 212.7 | | 17.7 / 138.0 |
| A2: DC / CfL-DC / H a row a clock | 11.3 % | 20.5 / 206.9 | 19.1 % | 20.2 / 118.6 |
| B: every intra mode 8 px a clock | 10.7 % | 20.4 / 207.2 | 14.4 % | 19.5 / 122.1 |
| B16: 16 px a clock | 15.7 % | 20.9 / 205.0 | 21.3 % | 20.5 / 114.9 |
| AB: 8 px + DC/H a row | 14.8 % | 20.8 / 205.3 | 21.9 % | 20.6 / 115.0 |
| F: edge preparation halved (sensitivity) | 6.5 % | 20.1 / 208.4 | 7.3 % | 18.6 / 128.0 |
| L: CfL at a quarter of the clocks (sensitivity) | 0.2 % | 19.5 / 212.6 | 6.3 % | 18.5 / 116.8 |
| ABFL: all four intra changes | 21.5 % | 21.4 / 200.9 | 35.5 % | 22.8 / 83.7 |
| RH: transform row pass free (bound of a second transform engine) | 6.5 % | 20.1 / 205.4 | 4.5 % | 18.3 / 132.9 |
| ALL: ABFL + RH | 28.0 % | 22.1 / 193.5 | 40.0 % | 23.7 / 78.5 |

(a) **Symbol decode twice as fast per engine / eight engines.** Eight engines: not possible on these streams (4 tile
columns). Faster engines: the card's syn bucket bounds it (4thTT 21.7 fps / 154 ms if syn is gone, 20.6 / 177 halved;
taras 18.5 / 132). Section 2 says the syntax wait comes from the engines taking turns, so **letting the engines run
side by side** reaches toward the "syn gone" row without making any engine faster, and a 2x engine without it reaches
at most the "halved" row. No cost model of a deeper per-engine buffer exists; what it needs is at most a tile's
superblock row of coefficients and records per engine (not sized here).

(b) **Reconstruction work halved**: bound 24.6 / 168.5 (4thTT) and 25.7 / 74.5 (taras). The designs that exist as
candidates reach 21.4-22.1 (4thTT) and 22.8-23.7 (taras) fps; on taras ABFL takes the worst frame from 138 to 84 ms.
A second reconstruction stage is a "work halved" bound only where the two stages' halves are balanced (the bytes split
of the worst frames is 50-62 % in the busier half: `perf_worst.py` "half"); not modelled further.

(c) **Prediction waits gone**: bound 31.4 / 207 (4thTT) and 24.5 / 137 (taras); it moves the frame-count, not the
worst frame. The counters say the fetch side is not the pace on this image (table below), so **wide fetch (HW8) and a
second fetch path (K60-161) are not expected to recover this bucket**; the filter is the busy unit. HW8 also widens the
filter's horizontal pass; a card-form simulation of 4thTT frame 3 with HW8=1 is queued (`rank-t3h`) against the
HW8=0 run of the same frame (`rank-t3`).

| frames (4thTT / taras) | filter busy | fetch busy | fetch without filter | strip waits fetch engine | run waits patch | pred |
|---|---:|---:|---:|---:|---:|---:|
| < 500 B | 80.1 / 94.0 | 52.5 / 75.4 | 0.1 / 0.0 | 3.3 / 32.7 | 0.0 / 0.0 | 75.2 / 89.5 |
| 5k-20k | 79.9 / 60.2 | 55.6 / 37.7 | 0.2 / 0.2 | 19.7 / 15.0 | 0.0 / 0.0 | 74.3 / 48.9 |
| all | 48.6 / 36.7 | 30.0 / 21.9 | 0.2 / 0.1 | 8.0 / 7.3 | 0.0 / 0.0 | 38.0 / 27.7 |

(% of the frame clocks; filter busy = M_fetch_and_filter + M_filter_only, fetch busy = M_fetch_and_filter +
M_fetch_only, M_run_waits_patch, M_strip_waits_fetch_engine; B_MC_FETCH 8.7 / 7.7 % over the clips.)

(d) **Intra prediction**: the worst frames of taras and half of 4thTT's worst are intra-coded (section 1); the
intra candidates are the rows A2 / B / AB / F / L / ABFL above. IP_W alone is the largest single state of both clips
(4thTT 131 M of 495 M stage clocks, taras 279 M of 829 M).

## 4. Recommended order for batch 8

1. **Intra prediction throughput** (DC / H a row a clock, other modes 8+ px a clock, edge preparation, CfL).
   Evidence: ip = 35.5 % of taras's clocks and 55-72 % of its 20 worst frames; ABFL bound taras 17.7 -> 22.8 fps,
   worst 138 -> 84 ms; 4thTT 19.5 -> 21.4, worst 213 -> 201; model exact against the card on every state of every
   frame of both clips. CfL alone is cheap to model and worth 6 % of taras's stage and 21 ms of its worst frame.
2. **The MC filter path** (inter prediction). Evidence: pred = 38 % / 28 % of the clips and 75-90 % of near-empty
   frames, which take 17.1-18.5 ms today: no frame of either clip can reach 16.7 ms until this floor moves. The filter
   is busy 80-94 % of an empty frame, the fetch never busy alone, runs never wait for a patch. No candidate is priced
   yet (only the bound 31.4 / 24.5 fps); `rank-t3h` (HW8=1) is the first measurement.
3. **Engines side by side** (decouple the four tile engines from the single reconstruction stage's turn order).
   Evidence: on 4thTT frame 1 the engines' busy shares sum to 89-96 % per window with 56-91 % of each engine's time
   waiting with a full queue; syn = 22-45 % of 4thTT's six worst frames; bound 4thTT worst 213 -> 154 ms (syn gone),
   with rest it could be lower. Needs a sizing of the per-engine buffer before it is a design.
4. **Transform**: row pass hidden is a 4.5-6.5 % stage bound (20.1 / 18.3 fps): last.
Not worth batch-8 time: mode-info writer (0.6-0.8 %), outside holds (0-0.2 %), the reference fetch (fetch-only 0.1-0.2 %).

## 5. What could NOT be determined (yet)

- **No VERDICT for any simulated frame yet.** The six card-form runs (4thTT 1, 3, 20; taras 1, 4, 6) and the HW8 run
  were still running or queued when this was written (4thTT frame 1 simulated 1.27 M clocks in its first ~50 minutes
  of RTL; the frame is 19.1 M clocks on the card, so that run needs many hours; frame 3 is 3.7 M). Section 2's windows are interim; the engines-take-turns reading
  rests on them plus the arbiter's RTL, and must be re-read against the finished runs' VERDICT lines.
- All what-ifs are bounds: when reconstruction gets faster, its waits for syntax and prediction can grow. On taras's
  worst frames the current engine already waits for reconstruction 40-60 % of the time (PERF_SYN), so syntax has
  headroom there; on 4thTT's syntax-starved frames intra speedups mostly turn into more syn.
- No model of the MC filter's throughput per design, so (c) has only the bound.
- No sizing of decoupled engine buffers; whether it fits next to the frame memory is open.
- Host push: frames whose tiles fit the FIFOs show the host at 10.3 kB/ms (4thTT) and 8.8 kB/ms (taras), i.e. 172 /
  148 kB in 16.7 ms; 12 and 7 frames of these clips are larger. A host-side limit for later, not batch 8.

## 6. Reproduce (atium, `~/openav1-wt-rank`, branch k60-rank)

    M=~/measure4k; I=u200-k4b790-5de5f28
    python3 tools/host/perf_budget.py $M/perf_4thTTlsnjFo_$I.csv $M/recon_4thTTlsnjFo_$I.csv --clock 90 --whatif
    python3 tools/recon_whatif.py check ~/fork/rank/taras-YGehldC-PA --recon-csv-dir $M --image $I --base tools/recon_candidates/itx/f1_rtl_itx2d_unroll.json
    python3 tools/recon_whatif.py whatif ~/fork/run15/4thTTlsnjFo --recon-csv-dir $M --image $I \
        --base tools/recon_candidates/itx/f1_rtl_itx2d_unroll.json --cand-dir tools/recon_candidates/b8 --frames-csv ~/fork/rank/stage_4tt.csv
    python3 tools/host/perf_budget.py $M/perf_4thTTlsnjFo_$I.csv $M/recon_4thTTlsnjFo_$I.csv --clock 90 --stage ~/fork/rank/stage_4tt.csv
    python3 tools/syn_busysum.py logs/whatif-rank-t1-syntax.csv     # after the run; /tmp/whatif_rank-t1/syntax.csv while it runs
    grep VERDICT logs/whatif-rank-*.log

Censuses: 4thTT `~/fork/run15/4thTTlsnjFo.{bin,jsonl}` (2026-11-30), taras `~/fork/rank/taras-YGehldC-PA.{bin,jsonl}`
(ramq rank-cen-taras, rc=0 in 4068 s).
