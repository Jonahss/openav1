# Reference prefetch: taking DDR latency off the inter critical path (design note, 2026-11-02)

Why now: the U200 decodes 1080p inter content at 3.5 fps end to end (in_to_tree-aom.ivf, 548 coded frames, image
`u200-fm2s100p-0fd3b46`, host 771f8f6: 158.3 s, of which the tile stage is 148.2 s = 94 %). The intra frame of the
same clip takes 0.13 s (13 M cycles at 100 MHz, 6.3 cycles per luma pixel, in line with the 2026-10-27 intra census);
the inter frames take 0.18-0.49 s (median 0.24 s). The difference is the reference fetch, and the reason is structural,
not bandwidth: `ref_fetch` reads a prediction unit's patch one row at a time with one AXI read in flight, and
`recon_top` waits for the whole patch before the filter starts. Every patch row pays a DDR round trip through the
card's AXI interconnect and the DDR4 controller, serially. This note measures that and lays out the fix in steps
that keep the decoder bit-exact at every commit. The TE=2 census of the same day (301 of 764 Argon profile-0 streams
fully on the card, 0 differ) does not change any of it: the fetch path is shared by both engines. Companion notes: `docs/picture-memory.md` (the memory plan;
its §4 is the bandwidth half of this), `docs/throughput-budget.md`, the inter note §7.

## 1. What the fetch engine does today (rtl/ref_fetch.sv, recon_top B_MC_FETCH)

Per prediction unit and list, the patch is rows `[y0 - 3, y0 + h + 4)` and columns `[x0 - 3, x0 - 3 + 4 (ngrp + 2))`,
`ngrp = ceil(w / 4)`. The engine walks the rows: F_ROW (clamp) → F_ADDR → F_AR (one AR, ≤ 16 beats of 8 bytes, never
across 4 KB) → F_R (beats into the line buffer) → F_WR (patch words to `mc_filt`) → F_NEXT, next row. Nothing is in
flight while a row's data is on its way back, and the next row's address is not issued until this row is written.
Rows that clamp to the same picture row are read again. `recon_top` issues the luma patch, then each chroma patch,
and starts `mc_filt` only when `rf_done` says the last patch is complete; the filter (four output columns per
clock) then runs with the fetch engine idle. Chroma for sub-8 blocks and OBMC neighbours add further patches of the
same shape. So per block the fetch costs `rows × (L + beats)` cycles, with `L` the read latency the card's AXI
path shows the decoder and `beats` the row's burst length, and the filter cost is added, not overlapped.

The simulation twins hide this: `tb/axi_mem.py` answers a read within a few cycles (random stalls at 30 %), so the
cycle counts the nightly reports for inter streams are a lower bound for the card. The card is the only place the
latency term shows, which is why the inter frames' cost was a surprise on 2026-11-01.

## 2. Measured: what the frames ask of DDR

Syntax-model census of in_to_tree-aom.ivf (1920x1080 4:2:0 8-bit, libaom, cq30-class), frames 1-13, counting what
`ref_fetch` as built issues (one AXI read per patch row, 8-byte beats; chroma blocks below 8 samples count as 8;
OBMC neighbours as half a block extra): `~/measure1080/rb/fetch_census.txt`, script `tools/fetch_census.py`.

| frame | inter blocks | lists | typical sizes | patch rows (= AXI reads) | 8-byte beats | DDR 64 B words: linear / tiled / 128-tile cache | card tile time |
|---|---|---|---|---|---|---|---|
| 1 | 7,718 | 7,718 | 16x16, 8x8, 16x8 | 404,354 | 1,456,036 | 531k / 48k / 113k | 0.34 s |
| 2 | 2,361 | 3,645 | 32x32, 16x16, 64x64 | 268,193 | 1,333,200 | 407k / 85k / 175k | 0.24 s |
| 3 | 1,556 | 2,292 | 32x32, 16x16, 64x64 | 197,580 | 1,137,311 | 346k / 85k / 156k | 0.20 s |
| 4 | 945 | 1,023 | 64x64, 32x32 | 112,123 | 751,408 | 228k / 60k / 102k | 0.21 s |
| 8 | 1,468 | 2,569 | 32x32, 64x64, 16x16 | 222,037 | 1,278,945 | 387k / 94k / 181k | 0.19 s |
| 13 | 510 | 510 | 64x64 only | 75,990 | 600,780 | 181k / 49k / 83k | 0.36 s |
| 5-12 (range) | 612-867 | 1,043-1,413 | 64x64, 32x32 | 132k-156k | 0.95-1.06 M | 287k-324k / 84k-96k / 141k-160k | 0.18-0.23 s |

Three readings. Bandwidth is not the wall at 1080p: the linear rows touch 180k-531k 64-byte DDR words per frame
(12-34 MB; 0.7-2 GB/s at 60 fps against a 19.2 GB/s bank, 14 usable), and a tiled layout would touch 48k-96k distinct
64-byte tiles (3-6 MB, 4-6x less: the compulsory traffic), a 128-tile direct-mapped cache per list about 1.7x that
(these are the §4 numbers `docs/picture-memory.md` asked for before building either). The count of reads is the
problem: 76k-404k serial round trips per frame. And frame 13 (the fewest rows, 64x64 blocks everywhere)
is the slowest inter frame: its cost is syntax and residual, not fetch, so the per-row latency has to be
separated from the rest before the fix is sized. §3 does that with the simulation twin on the same frames.

## 3. Measured: the latency term

The same frames through the simulation twin (`tb/test_dec_host_inter.py`, FBX = FBY = 11, WIN 5/3/3, stage B with the
10-buffer pool, i.e. the card's configuration) against the card (`~/measure1080/rb/raw.log`, image
`u200-fm2s100p-0fd3b46`). Simulated cycles are the sequencer's own count (the Python model's time does not advance the
clock) from a frame's `frame started` line to its `identical` line; the card's are the tile-stage wall time at 100 MHz
(two digits: ±0.5 M cycles, i.e. ±1-3 cycles per read). The twin's own frame-state load between frames is left out
on both sides: it is 0.24 M cycles with stage B (frame 1) and 1.4 M through the register path (frames 2-3, which ran
with stage B off after the first run stopped on the loader wait bound), and it is host time, not tile time.

| frame | kind | reads | simulation | card | card − sim | per read |
|---|---|---|---|---|---|---|
| 0 | intra | 0 | 12.79 M cycles | 13 M (0.13 s) | ~0 | — |
| 1 | inter, 7,718 blocks (16x16 / 8x8), no compound | 404,354 | 14.8 M | 34 M (0.34 s) | 19.2 M | **48 cycles** |
| 2 | inter, 2,361 blocks (32x32 / 16x16 / 64x64), 1,284 compound | 268,193 | 11.2 M | 24 M (0.24 s) | 12.8 M | **48 cycles** |
| 3 | inter, 1,556 blocks (32x32 / 16x16 / 64x64), 736 compound | 197,580 | 10.1 M | 20 M (0.20 s) | 9.9 M | **50 cycles** |

The intra frame agrees to 2 %: everything the testbench models (syntax, reconstruction, the filters under the
sequencer, the register traffic) costs on the card what it costs in simulation. The inter frame does not, and the
whole of the difference sits in the one thing the testbench answers in a few cycles and the card does not: 404k
reference reads at about 48 cycles each, 480 ns per round trip through the XDMA interconnect and the DDR4 controller.
Frames 2 and 3 say the same: 48 and 50 cycles per read with half the reads, larger blocks (fewer, longer rows) and
a third to a half of the blocks compound (two references per block, so two patches). The term is a per-row round trip
that does not depend on block size or on the compound share, which is what a serial fetch predicts, and the design
below is sized against ~48 cycles. The Argon inter streams (small pictures) remain to be measured. A side finding from the same run: at 1080p the stage B
frame-state loader (zero segment map, CDF rows, motion-field projection) ran past 460k cycles on frame 2, where the twin's
wait bound stopped it (raised); on the card that is ~5 ms a frame, hidden inside the host's timeout today but 15 % of a
33 ms frame at 30 fps, so the projection engine joins the throughput list. The number is also what makes
frame 13 the slowest inter frame despite the fewest reads: with 64x64 blocks its cost is syntax and residual, which
the simulation reproduces, so a fix that removes the latency term alone leaves the 64x64 frames where they are.

## 4. The design, in steps

**A. Pipelined rows in `ref_fetch` (the fix that matters).** Split the engine into an address side and a data
side joined by a row descriptor FIFO: the address side walks the rows as now (clamp, address, burst length) and
issues an AR per row as fast as the interconnect accepts them, up to `N_OUT` outstanding (8-16: the row FIFO depth);
the data side consumes R beats in order (one AXI ID, in-order responses, which the XDMA/MIG path and the KV260's
HP ports both give) into a line buffer ring (two or three rows of 80 samples, as today's one) and writes patch words
as each row completes. The patch then costs `L + rows × (beats + 1)` instead of `rows × (L + beats)`: at `L` of
several tens of cycles and 17 rows per patch, 5-10x fewer fetch cycles per block. Nothing outside the module
changes: same request, same `done`, same patch write port, same clamping; the twin suites (`dec_host_inter`,
`dec_host_inter_argon`, `dec_host_cardload`, `dec_inter*`) and a netlist replay of a recording prove it, and the
U200 1080p clip measures it. Risk: AXI responses interleaving (none on a single ID), 4 KB boundary bursts (the
address side splits them as today). Cost: one small FIFO and a second state machine, ~500 LUT.

**B. Block-ahead fetch.** `recon_top` issues block n+1's patches while `mc_filt` filters block n: a second patch
buffer in `mc_filt` (ping-pong; the patch is 72 rows × 20 words × 4 × 12 bits ≈ 8.6 KB, so two fit in BRAM as
today's one does), `B_MC_FETCH` split into "issue" and "wait", the block record pipeline one deeper. The remaining
`L` per block hides behind the previous block's filter whenever the filter takes longer than one round trip
(it does for 16x16 and up). Touches the recon sequencer; verified by the same suites. Do after A has been measured
on the card; A may already leave the filter as the limit.

**C. Bandwidth: tiled layout and a tile cache** (`docs/picture-memory.md` §4). Not needed at 1080p (§2: 0.7-2 GB/s
linear); at 4K60 the linear figure is 3-8 GB/s on this kind of content and more on 8x8-heavy frames, so the tiled
layout (4-6x less, measured above) and a cache (a 128-tile direct-mapped one already halves the tiled traffic's
misses on frame 1's 8x8/16x16 content: 113k misses for 48k tiles) go in with the 4K memory. Sequence it with the 4K memory
(step C of picture-memory.md), not before.

**D. Reference rows on chip (the FPGA-only option).** A ring of reference rows per slot around the current
superblock row (±64 lines + taps), filled ahead by a prefetcher from the slot table, with DDR as the fallback for
motion vectors reaching outside. At 1080p: 7 slots × 3 planes × ~140 lines × 1920 × 2 B ≈ 11 MB, ~310 of the U200's
960 UltraRAMs; at 4K four times that, which does not fit. It is the one step that removes DDR from the inter path
entirely, and the one that does not carry to silicon unchanged (a tile cache does). Only if A-C leave the fetch as
the wall at 4K, and only on the measurement.

## 5. Order and what to expect

A first (this week, after the symposium), measured on the 1080p clip and on the Argon inter streams; B if the card
still shows fetch idle time in the filter; C with the 4K memory. The expectation from §2-3: the inter frames drop
toward the intra frame's cost plus the filter time, which for this clip is 2-3x on the tile stage, i.e. 1080p
inter from 3.5 fps to 7-9 fps at 100 MHz with nothing else changed. The further steps on the roadmap (second tile
engine on real content, four pixels per clock in the tile stage, 200 MHz) multiply from there.

## 6. Measured (2026-11-03)

**Step A on the card.** Image `u200-fm2pfs100p-91c481f` (fm2 + the pipelined `ref_fetch` + per-UltraRAM phase copies,
TE=1, sb128, 100 MHz, lr_pblock, ExtraTimingOpt; WNS +0.013 ns, 0 failing): `in_to_tree-aom.ivf`, 548 coded frames, 500
pictures, all identical to dav1d:

| image | clock | fetch | 548 frames | fps | frame 1 tiles | frame 2 | frame 3 | frame 13 |
|---|---|---|---|---|---|---|---|---|
| fm2s100p-0fd3b46 | 100 MHz | serial | 158.3 s | 3.5 | 0.34 s | 0.24 | 0.20 | 0.36 |
| fm2s80p-0fd3b46 | 80 MHz | serial | 181.3 s | 3.0 | 0.39 | 0.27 | 0.23 | 0.41 |
| fm2pfs100p-91c481f | 100 MHz | rows in flight (A) | 78.9 s | **6.9** | 0.19 | 0.12 | 0.09 | 0.15 |
| fm2pfs80p-91c481f | 80 MHz | rows in flight (A) | 92.2 s | 5.9 | 0.19 | 0.14 | 0.11 | 0.17 |
| fm2pfbte2s100p-fc34a84 | 100 MHz | A + block-ahead (B), two tile engines | 59.6 s | **9.2** | 0.13 | 0.09 | 0.07 | 0.10 |
| fm2mfs100p-0890cc6 | 100 MHz | A + B + loader group + burst CDF save | 54.8 s | **10.0** | 0.13 | 0.08 | 0.06 | 0.09 |

The 80 MHz serial row says the same thing as §3 from the other side: 15 % slower at 80 % of the clock, because the DDR
round trip is fixed in nanoseconds. With A the prefetch gains the same 2.0x at both clocks and 80 vs 100 MHz costs 17 %:
the frame time now scales with the clock, i.e. the tile stage, not the memory, is what is left. With A the inter frames sit at 0.09-0.19 s = 9-19 M cycles against the 12.8 M of the
intra frame and the 14.8 M the testbench predicts for frame 1 at zero latency: a few million cycles of latency are left
per frame, which is step B's target (block-ahead fetch, bit-exact in the twin on the fm2 line; netlist rung and image
pending). The §5 expectation for A alone was 7-9 fps.

**Step B on the card** (same evening, image `u200-fm2pfbte2s100p-fc34a84`, TE=2 sb128 100 MHz, WNS +0.023, netlist
rung green): 59.6 s = 9.2 fps on the single-tile clip (the second tile engine idles there), 500/500 identical; frame 1
0.34 -> 0.19 -> 0.13 s. The two-column clip `in_to_tree_1080p50_20.ivf` (22 frames): 2.2 s = 9.9 fps, 20/20 identical. The
host's wait on the loader group is now 9.5 % of the wall (5.68 s of 59.6): the loader-group rewrite's image is next.

**The first prefetch image missed timing** (-0.981 ns, 3,104 failing endpoints) on `phase -> LUT3 -> URAM288 ADDR/EN`:
one phase register plus one request mux drove 120 UltraRAMs across the die; earlier images had closed the same path at
+0.001. The fix (`frame_mem_uram.sv`, synthesis branch): two clk2x stages of `phase` per UltraRAM (the copy equals
`phase` exactly since it alternates every cycle) and a request mux per UltraRAM; the netlist replay checks the
behavioural branch still matches. An incremental implementation from the previous routed checkpoint failed outright
(Place 46-13: the changed fetch engine moved too much), and a provisional run of the timing-failing image corrupted
every frame including the intra one: the +0.001 images really were at the edge.

**The loader group** (§3's side finding): the host's waits measured on the card with the TE=2 serial image, same clip:
loads 5.69 s = **10.4 ms a frame** (zero segment map + CDF rows + motion-field projection before every frame), CDF saves
0.32 s = 0.6 ms a frame. Rewritten the same day (`docs/frame-state.md` §6): the band one memory per reference, the clear
one position a cycle and overlapped with the CDF load, cells one a cycle, both loaders and the save with bursts in
flight; the stage B twin at 48-cycle latency goes from 267,909 to 71,972 cycles over 20 small frames (3.7x). On the card
(image `u200-fm2mfs100p-0890cc6`, TE=1, WNS +0.021, same evening): 54.8 s = 10.0 fps, 500/500 identical; the host's wait on
the loads 5.68 s -> 0.64 s over the clip (8.9x), on the saves 0.32 -> 0.24 s (what remains is the host's register traffic
and poll latency, not the card). Netlist rung pending at the time of writing.

## 7. The tile stage, profiled (2026-11-04)

With the fetch latency and the loader gone, the frame time scales with the clock (§6: 80 vs 100 MHz costs the full
17 %), so the tile stage itself is the wall. The twin counts cycles per FSM state (`TS_PERF`; `perf_syn_stall` /
`perf_rec_idle` in `dec_top`, per-state counters in `recon_top`, `tile_syntax`, `blk_syntax`, `coef_rd`, `mc_filt`),
`in_to_tree-aom.ivf` at the card's memory timing (TS_AXI_LAT=48 OUT=16), one tile per frame, branch ref-prefetch (A + B):

| frame | cycles | cycles/px | syntax stalled on recon | recon idle | 
|---|---|---|---|---|
| 0, intra | 11.31 M | 5.5 | 2.14 M (19 %) | 1.72 M (15 %) |
| 1, inter, 7,718 inter blocks | 12.81 M | 6.2 | 8.52 M (67 %) | 540 |

**Intra (frame 0): the two sides are balanced**, each waiting on the other about a sixth of the time. The reconstruction
FSM's cycles: CfL 35 % (`CFL_L` 20 %, the luma gather, `CFL_W` 10 %, `CFL_D` 5 %), inverse transforms 25 % (`ITX_W` 14 %,
`DQ` 6 %, `ADD` 5 %), intra prediction 16 % (`IP_W` 10 %, `EDGE` 6 %), idle 17 %. 33,895 transform blocks, mostly uv 8x8 /
4x4 DCT. The lever on intra is therefore CfL's luma gather and the prediction/transform overlap, not one block.

**Inter (frame 1): reconstruction is the wall.** The syntax decoder sits stalled behind it two thirds of the time and
reconstruction is never idle; its transform FSM is idle 90 % of the cycles, so the time is in the motion-compensation
path (the `B_MC_*` states of the block FSM and `mc_filt`): ~1,660 cycles per inter block on this 16x16 / 8x8 frame. The
first profile printed nothing for those states (the testbench's state list predated them); the breakdown by MC state
and by `mc_filt` phase (prefilter, horizontal, vertical, drain) is the rerun in progress, and it decides the next step:
the filter's cycles per block (pixels per cycle through the 8-tap passes) against the per-strip overhead of the
sequencer (`B_MC_STRIP`/`B_MC_UNIT`/`B_MC_NEXT`).

**The rerun (2026-11-04 morning), by MC state and `mc_filt` phase, RING=4, LAT=48 OUT=16:**

| frame | tile cycles | `B_MC_FETCH` | `mc_filt` H + V | `mc_filt` idle |
|---|---|---|---|---|
| 1, inter, 7,718 inter blocks | 12.81 M | 10.15 M (79 %) | 3.77 M (28 %) | 68 % |
| 2, inter, 2,361 inter blocks (mostly 64x64 / 32x32 skip) | 7.87 M | 7.03 M (89 %) | 3.98 M (51 %) | 48 % |

The filter is not the wall; the block FSM waits for the reference fetch four fifths of the frame. Counters added to
`ref_fetch` (per address-side state, plus the flags *ring full*, *writer busy*, *waiting for data*, *busy*; printed by
`TS_PERF` as the `ref_fetch addr-FSM` histogram) say why, frame 2: the address side sat in `A_ROW` waiting for a free line
buffer 43 % of the time (`RING_FULL`), the engine waited for data 43 %, the writer was busy 28 %. Step A's ring of four
rows releases a row only when the writer has produced it, so four rows cover ~16 of the 48 latency cycles on narrow units.

**RING=16 (one parameter), same frames, pixels identical:** frame 2 7,865,972 → 5,804,865 cycles (−26 %; `MC_FETCH`
7.03 M → 4.97 M; ring full 7 %, data wait 16 %, writer busy 38 %); frame 1 12,808,180 → 8,499,239 (−34 %; `MC_FETCH`
5.79 M = 68 %; ring full 1 %, data wait 24 %, writer busy 28 %, address-side states 35 % of the tile). RING=8: frame 2
6,067,977 (−23 %). Cost: the OOC `dec_host` synthesis grows from 260,422 to 326,146 LUTs (the 16 x 80 x 12-bit ring is
flip-flops with four dynamically indexed read lanes). On the card (`u200-fm2rf16s100p-b98724d`, TE=1 sb128 100 MHz, WNS
+0.010): the 548-frame 1080p clip in 47.2 s = **11.6 fps** (10.0 the day before), 500 / 500 pictures identical.

**Address side pipelined (c756ca3 on ref-prefetch):** the ROW → MUL → ADDR → AR → NEXT walk, five cycles a row, became
three register stages feeding the AR issuer (one AR cycle per single-burst row). Pixels identical; the Argon inter test
515,598 → 515,036 cycles only: those five cycles were hidden behind the fill and the writer. Worth keeping, not a lever.

**What is left in the engine at RING=16 (frame 1):** the per-strip *fill*. `req_ready` needs the engine drained (address
side idle, no rows allocated, writer idle), so every strip begins with the full DDR round trip: 38,626 strips x ~56
cycles = 2.16 M of the frame's 8.5 M (24 %). Then the writer at one 4-sample word a cycle (28 %). That order is the
next two steps.

## 8. Step C: the sequencer hands over strip n + 1 while strip n lands (design, 2026-11-04)

Today's handoff, per strip: `B_MC_STRIP` (geometry) → `B_MC_STRIP2` (request) → `B_MC_FETCH` (wait `done`; when `filt_free`,
start the run on this patch buffer, give the other buffer to the next fetch) → `B_MC_NEXT` → `B_MC_STRIP`. The fetch of
strip n + 1 cannot start before `done` of strip n, so the 48-cycle fill is paid once per strip and the engine idles
through it. The filter (the other half of step B's overlap) is faster than the fetch, so the strip period is the fetch's:
fill + rows + handoff, ~110–120 cycles on frame 1's narrow strips, against ~70 for the filter.

**The change, two halves, no new memory:**

*`ref_fetch`:* accept a request as soon as the address side is idle (`ast == A_IDLE`), writer and ring regardless. The
writer and the data side then need the request's geometry per row rather than one `q_*` copy: at the pop each row's
slot takes `fmt16`, `nsamp`, `cx_lo`, `x0`, `lastx`, `nw`, `lst`, its patch row, its patch *buffer* and a last-row flag
(~70 bits x RING, flip-flops). `done` pulses at the writer's last word of a row flagged last; `patch_row` / `patch_list`
/ `patch_buf` come from the slot. New ports: `req_buf` in (the buffer the sequencer assigned to the request),
`patch_buf` out (replaces the sequencer's live `pbuf` on `mc_filt`'s write port), `buf_busy[1:0]` in. The writer takes a
row (`wr_take`) only if its buffer is not busy: rows of strip n + 1 wait in the ring (RING=16 holds a strip) until the
run that last read that buffer (strip n − 1) has finished. No deadlock: that run does not depend on the fetch.

*`recon_top`:* `B_MC_FETCH` splits into two threads. The *issue* thread runs `B_MC_STRIP` / `B_MC_STRIP2` for the next
strip as soon as the engine accepted the previous request and advances the strip iteration (`B_MC_NEXT`'s logic) on
acceptance, not on the run start; it stops when the one-deep run-record queue is full. The *run* thread waits for the
oldest pending patch's `done` and `filt_free`, copies the queued run record (today's `r_*` fields plus the `mc_start`
parameters: `mc_sw`, `mc_sh`, `u_i1`, `u_i0`, `mc_l`, the buffer) into the output path and starts the run. `buf_busy`
is `run_v` on `run_buf` (and the OBMC / masked blend pipelines while they read). The intra-block-copy path (`ff_*`, the
ring loader sharing the patch write port) stays on the serial handoff: `mc_ibc` disables the lookahead.

**Expected:** the strip period becomes max(filter, rows + writer) ≈ 70 cycles on frame 1 instead of ~115: `MC_FETCH`
from 68 % to roughly 45 % of the frame, the frame −20–25 %, i.e. ~14 fps at 100 MHz from today's 11.6. After it the
writer's word rate (two patch words a cycle needs a wider `mc_filt` patch port) is the last fetch lever before the
filter itself.

**Verification:** the same twin suites at LAT=48 OUT=16 (the Argon inter tests cover OBMC, compound, masks, scaled
references), then a gate rung with fresh recordings, since the `ref_fetch` ↔ `mc_filt` interface and the AXI timing
change. Risks, in order: the run-record queue (thirty fields; a missed one shows as a wrong blend on the first OBMC or
masked block), the buffer-busy gate (a write into a buffer still being read shows as a one-strip-late reference), and
the strip iteration advancing past a unit boundary before its run started (the `B_MC_PLEND` / plane change).

## 9. Eight words a cycle (HW8, 2026-12-02, K60-153)

**Measured before.** Frame 12 of `4thTTlsnjFo` (4K, compound) in the card's form (`bin/whatif_frame.sh --card`,
`TD_MCTL`, `tools/mc_timeline.py`): 7,328 of 7,372 filter runs waited last for their patch; a patch took 308.8 clocks
from accept to complete and the writer was writing in 209.5 of them (67.8 %), at its full rate of four words a
clock. A row of a unit `w` wide is `ceil(w / 4) + 2` words: 2 writer clocks at 16, 3 at 32, 5 at 64, and 61 % of that
clip's inter samples are in units 64 wide or more. The memory beat is 512 bits, 32 samples at 16 bits, so a beat
already carries eight words.

**The change** (`HW8 = 1` on `ref_fetch`, `mc_filt`, `mc_lane`, passed down `dec_host` / `dec_top` / `recon_top`,
`HW8=1` in `tb/runner.py`, `--hw8 1` in `fpga/u200/build.sh`; the default 0 is the quad path, unchanged):

- *`ref_fetch`'s writer* delivers eight words a clock (words `w4 .. w4 + patch_n`, `w4` a multiple of 8): 1, 2, 3
  clocks a row at 16, 32, 64. The four-word writer picks each of its 16 lanes from the 192-sample line buffer by its
  own clamped column. The eight-word writer does not do that 32 times: lane `L` of a row (0 .. 71) is sample
  `lead + clamp(L - nl, 0, nsamp - 1)`, with `nl = max(0, 3 - x0)` the lanes left of the picture and `nsamp` the
  samples read, both constant over a request. So the lanes of an octet that do not clamp are 32 consecutive samples:
  one shifter of four 4:1 levels (64s, 16s, 4s, 1s; the shift is `lead + 32 - nl + 32 o` into the line buffer with 32
  samples put before it, never negative where a lane uses it), and the lanes that clamp take the row's first or last
  sample.
- *`mc_filt`'s patch store* is word octets: eight lane memories, one address an octet, 3 octets a row (5 quads
  before). The patch port takes one to eight words: a single word goes to the lane of its octet (the ring loader
  `fb_fetch`, the bench), up to four from a multiple of 4, up to eight from a multiple of 8. The scaled pass reads
  one word at a time from the same store, as before.
- *`mc_filt`'s horizontal pass* of an unscaled or warp run reads an octet a clock on eight lane sets (256 products):
  octet `k` completes groups `8k - 2 .. 8k + 5` from the 40-sample window {the last two words of the octet before,
  the octet}. A chasing run follows the writer octet by octet (`nx_q` counts octets). A warp run is one octet a row,
  its two groups on lane sets 2 and 3; only those two look up warp taps.
- *The strip* is group octets in eight lane memories (2 addresses a row): lanes 0 .. 5 of octet `k` and lanes 6, 7 of
  octet `k - 1` are written together, as lanes 0, 1 of quad `k` and 2, 3 of quad `k - 1` were. This is the only
  change on the way to the vertical pass: it still reads a quad a clock, now the half of the octet at `vg[4:3]` that
  `vg[2]` names (a 2:1 select between the memory and the `sl_q1` register). The windows, the products, the blend,
  the parked prediction and the output FIFO are untouched.

The horizontal side is now faster than the vertical one on wide units (a 64 x 64 unit: 213 clocks against 284), so
the next wall inside the filter is the vertical pass and the one-word-a-clock output of runs that are not direct.

**Simulation, HW8 = 1** (atium `~/openav1-wt-mc8/logs/mc8-*.log`; suites of `tools/nightly.sh` with `HW8=1` added to
their line):

| run | result as read |
|---|---|
| `mc_filt` (model fuzz, back-to-back runs, chasing runs incl. warp) | TESTS=3 PASS=3 FAIL=0; 52252 + 50936 + 32100 samples |
| `ref_fetch` (regions, pipelined requests), and with `RF_FAR=1` | TESTS=2 PASS=2 FAIL=0 each; every write from a multiple of 8 with all the row has left |
| `mc_lane` (new bench), and with `TS_AXI_LAT=32 TS_AXI_OUT=16` | TESTS=1 PASS=1 FAIL=0 each; 562 strips, 125348 samples; 103246 clocks against 106500 at HW8 = 0 with the late memory |
| `dec_host` on `mf_small` in the gate's configuration (smoke) | PASS, 8 frames, 7 inter |
| `dec_host_gen` | PASS, 4 frames |
| `dec_host_inter` (`inter2a`, `inter_obmc`) | PASS, 10 frames, 8 inter |
| `dec_host_bd10` | PASS, 2 frames (both intra: the suite has no 10-bit inter frame; the 4K frame below is one) |
| `dec_top_small` | PASS, 12 frames |
| `dec_host_census15` (TE = 2, ring 8, sb128; `test5530`, `test6687`) | PASS, 15 frames, 6 inter |
| `dec_top` `test_dec_inter`, `inter_scaled`, `inter_scaled2`, `inter_warp` (scaled references; 368 LOCALWARP blocks, OBMC, compound, masks) | PASS, 24 frames, 21 inter, every frame identical |
| Argon `test4592` model-free (intra block copy: the ring loader's single words into the octet store) | PASS |

**The frame that produced the trace, again** (`bin/whatif_frame.sh --card 4thTTlsnjFo 12 .. --image u200-k4b280-111a216
TD_MCTL=.. HW8=1`; the test passes, the frame is the model's sample for sample; `logs/whatif-mc8-4tt12.log`,
`logs/mctl-mc8-4tt12.txt`). `tools/mc_timeline.py runs` / `patches` / `summary`, clocks a patch or a run:

| | four words (0821935) | HW8 = 1 |
|---|---:|---:|
| request raised -> accepted | 133.2 | 126.4 |
| accepted -> patch complete | 308.8 | 302.4 |
| ... the writer writes | 209.5 (67.8 %) | 127.4 (42.1 %) |
| ... rows ready, the writer has no buffer | 38.0 | 51.2 |
| ... no row ready, address side in A_AR | 45.0 | 76.6 |
| ... no row ready, address side in A_ROW | 9.7 | 36.4 |
| run start -> run done | 503.5 | 498.9 |
| start -> next start | 374.7 | 370.9 |
| writer busy, clocks of the span | 1,363,676 (49.4 %) | 830,596 (30.4 %) |
| span | 2,762,590 | 2,734,638 |
| frame clocks (sum of the block FSM's states) | 2,781,932 | 2,753,960 |

The writer's clocks fell by 39 % and the patch by 2 %: the span is 1.0 % shorter. The clocks the writer no longer
spends are spent waiting for rows: with the writer faster, a patch waits for the read path, which in this simulation
is the memory model taking read addresses (`T_ref_fetch_ar_waits_memory` 1,141,881 clocks before, 1,150,774 after: 41 %
of the frame in both).

**The memory model decides whether the run speaks for the card, so it was run twice more.** The counters the result
hangs on are the ones `perf_compare` marks OFF against the card's own file for this frame at `TS_AXI_OUT=16`, before
the change as well (62 of 73 judged counters within 15 %): the card's fetch waits for the memory to take an address
in 14,317 clocks where that simulation waits 1.14 million, and the card's ring is full in 964,056 clocks where the
simulation's is in 102,634. With `TS_AXI_OUT=32` (two fetchers of 16 rows each can have 32 reads in flight) the
four-word decoder reads 71 of 73 within 15 %: ring full 995,707 (card 964,056), waiting for data 394,402 (356,741),
address waits 5,069 (14,317). Both forms under that memory (`logs/whatif-mc8-4tt12-o32b.log` four words,
`logs/whatif-mc8-4tt12-o32.log` HW8 = 1, and the `mctl-` files of the same names; both tests pass):

| `TS_AXI_OUT=32` | four words | HW8 = 1 |
|---|---:|---:|
| request raised -> accepted | 117.1 | 110.1 |
| accepted -> patch complete | 312.0 | 303.9 |
| ... the writer writes | 218.0 (69.9 %) | 132.6 (43.6 %) |
| ... rows ready, the writer has no buffer | 32.8 | 52.4 |
| ... no row ready, address side in A_ROW (the ring is full, its rows' data not in) | 41.3 | 76.0 |
| ... no row ready, address side in A_AR | 12.5 | 28.5 |
| start -> next start | 372.0 | 367.9 |
| `B_MC_FETCH` | 884,709 | 834,456 |
| ring full (`M_rf_ring_full`) | 995,707 | 973,287 |
| fetch waits for data (`M_rf_waits_data`) | 394,402 | 769,888 |
| span | 2,742,737 | 2,712,279 |
| frame clocks | 2,762,248 | 2,731,686 |

The same answer under the memory that matches the card: the writer's clocks fall by 39 %, the patch by 2.6 %, the
frame by 1.1 %. The ring is full as often as before, but of rows whose data has not arrived instead of rows the
writer has not taken: 16 rows in flight a fetcher, two fetchers on one read channel, 32 clocks from address to data.
The writer was the pace of a patch only by a small margin over the read path, and the read path is the pace now.
These are simulations of one frame; the card has not run this path.

**HW8 = 0 is unchanged.** Shown three ways. (1) A digest of every output port in every clock (`tb/port_trace.py`,
`MC_TRACE` / `RF_TRACE` / `ML_TRACE`), this tree at `HW8 = 0` against 0821935 under the same stimulus: `mc_filt`'s
three tests 116370 / 85374 / 21782 clocks, `ref_fetch`'s two 26824 / 73703 (and 23605 / 76182 with `RF_FAR`),
`mc_lane` 131032 (106500 with `TS_AXI_LAT=32 TS_AXI_OUT=16`): the same clock counts and the same digests. (2) `ref_fetch`
out of context: 12440 LUTs and 1006 registers before; 12469 and 1033 after, the 27 registers being copies of `slot_wr`
that Vivado makes for fan-out (36 where it made 9), no register of ours. (3) `recon_top` out of context (below): the two
fetchers have the cell counts of the tree before, and the two filters differ from it by less than the same filter
source differs between two runs of this tree (and than untouched blocks moved: `u_itx` +2181 LUTs, `u_ip` -328).
`mc_filt` alone out of context reads 22586 LUTs at `HW8 = 0` against 20178 for 0821935: all of it in the input
selects of lane set 0's products (6796 against 4503 LUTs named `hp_reg[0]*`, the other lane sets within 50), with 11
fewer DSPs. The same source inside `recon_top` gives 19807 against 20671, so this is how Vivado split and mapped the
module alone, not logic that was added.

**Out of context, U200 part, 10 ns clock, post-synthesis estimates (not a routed image)**; atium `~/mc8-ooc/<run>/util.rpt`,
`util_hier.rpt`, `timing.rpt`, `paths.txt`:

| run | CLB LUTs | registers | block RAM tiles | DSPs | WNS |
|---|---:|---:|---:|---:|---:|
| `mc_filt` 0821935 | 20178 | 5850 | 39 | 385 | 3.298 |
| `mc_filt` HW8 = 0 | 22586 | 5915 | 39 | 374 | 3.298 |
| `mc_filt` HW8 = 1 | 22337 | 6458 | 39.5 | 466 | 3.298 |
| `ref_fetch` 0821935 (`~/openav1-synth/ref_fetch-bg`) | 12440 | 1006 | 0 | 2 | 7.368 |
| `ref_fetch` HW8 = 0 | 12469 | 1033 | 0 | 2 | 7.242 |
| `ref_fetch` HW8 = 1 | 8582 | 1020 | 0 | 2 | 7.496 |
| `recon_top` 0821935 (FBX / FBY 12, ML2R 7, ML2C 10, ITX_LANES 2, FRAME_WIN 5, REF_RING 16) | 156540 | 37102 | 140 | 1000 | 2.514 |
| `recon_top` HW8 = 0, 74bfc93 | 157248 | 37055 | 141 | 1018 | 2.103 |
| `recon_top` HW8 = 1, 74bfc93 | 154535 | 38147 | 141 | 1234 | 2.467 |
| `recon_top` HW8 = 0, 2a30efd | 160203 | 37074 | 140 | 976 | 2.545 |
| `recon_top` HW8 = 1, 2a30efd | 154540 | 38149 | 141 | 1234 | 2.467 |

(74bfc93 is the tree before `ref_fetch`'s four-word state moved into its generate branch, 2a30efd after; `mc_filt.sv`
is the same file in both.) At HW8 = 0 that same `mc_filt.sv` came out as 19807 LUTs and 359 DSPs in one `recon_top`
run and 22479 LUTs and 338 DSPs in the other (0821935's: 20671 and 350): Vivado moves some twenty of the filter's
products between DSP blocks and LUTs from run to run, about 2,700 LUTs a filter, so a difference of that size
between two HW8 = 0 runs is not a difference in the design. At HW8 = 1 both runs agree to 5 LUTs.
Inside `recon_top` (74bfc93), HW8 = 0 -> 1: `u_mc` 19807 -> 22082 LUTs, 359 -> 467 DSPs; `u_lb.u_mc` 19716 -> 22005, 359 -> 467;
`u_rf` 12458 -> 8920; `u_lb.u_rf` 12422 -> 8905. A filter is 1.11 times its LUTs (0.98 times against the other HW8 = 0 run) and 108 to 129 DSPs more (128 more
products; the warp taps of two lane sets instead of four pay part of it); a fetcher loses 28 % (one shifter
instead of 16 selects of 192). The worst paths of the three `recon_top` runs are outside the three modules (the mask
blend, `warp_setup`). Into the patch memories: 5.742 ns of slack and 13 levels from `u_rf/w_x0` at HW8 = 0, 6.271 ns and
12 levels at HW8 = 1 (now from the ring loader; the lane's fetch writer 7.144 ns, 8 levels). Into the horizontal
products: 4.215 ns, 17 levels -> 4.637 ns, 18 levels (the warp taps).

**Not done here.** No image was built and nothing ran on the card. `fpga/u200/build.sh --hw8 1` carries the parameter
into an image but has only been run with `--print`. What the two what-ifs point at next is the read path (rows in
flight: `REF_RING`, the latency, the two lanes sharing a channel), which a what-if of this same frame with `HW8=1
REF_RING=32` would measure before any RTL.

## 10. The read channel (2026-12-02, K60-162)

**Why.** On the card (`u200-k4b490-5e4978b`, 90 MHz, `~/measure4k/recon_<clip>_u200-k4b490-5e4978b.csv`) the
reference read channel carries a beat in 45.8 % of the clocks of `4thTTlsnjFo` frames 2-40 (80,941,015 beats in
176,667,951 clocks; frame 13: 84.0 %) and in 75.7 % of `a-KVphGrfgQ`'s (82,071,936 in 108,461,298; frame 17: 91.6 %).
Section 9 found the read path to be the pace of a patch once the writer was fast. Three questions, all answered with
measurements; nothing below is an estimate. Scripts: `bin/memtwin.sh` (with `bridge2`, `tools/memtwin/README.md`),
`tools/memtwin/readch_patterns.py`, `tools/readch_census.py`. Run files: atium `~/fork/run20/q*.res`, `cen-*.log`.

**The traffic the twin plays.** `tools/readch_census.py` replays recon_top's strip loop and ref_fetch's row and burst
rules over the syntax model (no reconstruction). Its beat count equals the card's `M_rf_beats` on every one of frames
2-40 of both clips (39 + 39 frames, integer equality); its read count is 1.0006 and 1.0035 times `M_rf_reads` (the
picture bases are assumed 4 KB aligned, so a few more or fewer rows split at 4 KB). The twin's census patterns are
6,000 consecutive bursts of frame 12 (`rows_4tt12`: bursts 400,000 on, 19,859 beats, 3.31 a burst, 3,122 of them
the chroma lane's; `rows_akv12`: bursts 300,000 on, 19,918 beats), and `rlc10`: 60 synthetic 64-wide patches,
luma and chroma rows interleaved (6,716 reads, 18,883 beats). Every run below offers addresses back to back
(`+B2B=1`); "clocks" are decoder clocks unless said; beats a clock = beats / clocks from the first address taken to
the last beat (`RESULT ... throughput` line).

### 10.1 One read channel as built (`memtwin.sh bridge`: rf_ddr_bridge, the controller, its DDR4 model)

| pattern | reads outstanding | 80 MHz | 90 MHz | latency a read (80 MHz, luma / chroma lane) |
|---|---:|---:|---:|---|
| `rlc10` | 16 | 0.979 | 0.947 | 48.8 / 37.7 |
| `rlc10` | 32 | 0.999 | 0.998 | 93.2 / 80.9 |
| `rlc10` | 64 | 0.999 | 0.999 | 159.6 / 154.0 (address waits 1.47 / 1.80 a read) |
| `rows_4tt12` | 16 | 0.995 | | 57.9 / 46.8 |
| `rows_4tt12` | 32 | 0.999 | 0.999 | 114.8 / 95.3 |
| `rows_akv12` | 32 | 0.999 | 0.997 | 116.4 / 94.4 |

The controller alone (`memtwin.sh direct`, the player in the controller's 300 MHz clock, 64 outstanding) takes the
same traffic at 0.434 beats a controller clock (`rows_4tt12`: 19,859 beats in 45,733 clocks) and 0.428 (`rlc10`),
which is 1.63 beats a decoder clock at 80 MHz and 1.45 at 90.

So: **yes, one beat a decoder clock is reached** (0.999 from 32 reads outstanding on; the card's fetchers can have 2
x 16 rows in flight). The limit is the decoder side of the bridge: its data FIFO hands the 512-bit port one beat a
decoder clock, and the controller has more to give (1.63 / 1.45 a decoder clock). The clock crossing costs latency,
not rate: with more reads in flight the beats wait in the data FIFO (latency 49 -> 93 -> 160 clocks from 16 to 32 to
64 outstanding at the same rate). At 64 outstanding the bridge's credit (128 beats) holds addresses back, at no cost.
The card's 91.6 % (a-KVphGrfgQ frame 17) is that same ceiling seen through a whole frame.

### 10.2 Two read channels (`memtwin.sh bridge2`: a channel per fetcher)

What has to exist (built for the bench as `tools/memtwin/rf_ddr_bridge2.sv`, not decoder RTL): a second address FIFO
(decoder -> controller clock) and a second 128-beat data FIFO (controller -> decoder clock, 513 bits wide, block
RAM) with its own credit; three sources taking turns for the controller's address register (channel 0, channel 1,
the smartconnect); and an owner FIFO (256 x 1 bit, controller clock) because both channels use AXI ID 1: the
controller answers one ID in order, so the owner of the burst at the head says which data FIFO a beat goes to. No
change to the controller IP (ID width stays 1, ordering "Normal" answers one ID in order). Decoder side: recon_top's
`rf_axi_mux` goes, and its two fetchers' read masters (u_rf, u_lb/u_rf) each get a port up through dec_top and
dec_host to the shell. A wider ID (2 bits) would let the controller route without the owner FIFO but means
regenerating the controller IP; not needed.

Checked both ways: `memtwin.sh bridge2 chk` with every beat checked (`CHECK=1 CHECKB=1 CHECKC=1`): "read check: 0
bad beats" of 5,703 (channel 0, also writing as the flush does), 3,000 (channel 1) and 7,624 (XDMA's place)
(`q2-chk.res`); the mutant that sends one burst's beats to the other channel: 10 BAD beat lines and channel 1 stuck
(`q2-mutant.res`).

`rows_4tt12` split by lane (channel 0: luma lane, 2,878 bursts, 10,733 beats; channel 1: chroma lane, 3,122,
9,126):

| reads outstanding a channel | 80 MHz: ch 0 / ch 1 / both | 90 MHz: ch 0 / ch 1 / both |
|---|---|---|
| 16 | 0.788 / 0.636 / 1.384 | 0.699 / 0.567 / 1.234 |
| 32 | 0.788 / 0.636 / 1.384 | 0.699 / 0.567 / 1.234 |

("both" = all 19,859 beats over the longer channel's span: 14,346 clocks at 80 MHz, 16,087 at 90.) Against one
channel's 0.999: 1.39 times at 80 MHz, 1.24 times at 90. Doubling the reads in flight changes nothing (at 32 the
addresses wait 3.5 to 4.3 clocks a read instead): the two channels together run into the controller, whose rate on
these short bursts is the 1.63 / 1.45 beats a decoder clock above; two channels get 85 % of it. A second channel buys
at most that remaining headroom, and less at a faster decoder clock.

### 10.3 Fewer beats a read

Census over frames 2-40 (both clips are 10-bit, stored at 16 bits a sample; `cen-4thTTlsnjFo.log`,
`cen-a-KVphGrfgQ.log`):

| beats, frames 2-40 | 4thTTlsnjFo | a-KVphGrfgQ |
|---|---:|---:|
| as built (= card `M_rf_beats`) | 80,941,015 (2.37 a read) | 82,071,936 (3.08 a read) |
| (a) 10-bit packed, 51 samples a beat, picture rows on a beat | 56,188,012 (0.694) | 50,327,459 (0.613) |
| (a') 12-bit slots, 42 a beat | 60,874,855 (0.752) | 55,703,735 (0.679) |
| (b) the same bytes read from a beat boundary (no lead) | 56,055,598 (0.693) | 58,353,298 (0.711) |
| (a) and (b) | 38,959,205 (0.481) | 36,003,976 (0.439) |

(a) is a storage format: the flush writes 51 samples a beat and ref_fetch (and the host's read-back) unpacks them;
8-bit pictures are not touched by it (three of the six card clips are 8-bit, among them G6aI1-vYHxM at 67.8 %).
(b) is not something a layout can give: where a row starts in its beat is set by the motion vector. It measures what
the lead costs (29-31 % of the beats); getting part of it back needs another layout of the picture (2-D tiles, as
`tools/fetch_census.py` counted for docs/picture-memory.md) or reads that start earlier and serve two rows, neither
measured here. The number of reads (addresses) stays as it is under (a) and (b), and the controller's cost is partly
per address (section 10.2's direct runs: 4 to 9 controller clocks of address wait a read), so fewer beats a read do
not lower the controller's load in proportion; that was not measured.

### 10.4 What this says

- One channel: at its ceiling of one beat a decoder clock whenever 32 reads are in flight; the card is there on its
  busiest frames.
- A channel per fetcher: measured 1.38 beats a clock at 80 MHz, 1.23 at 90, on frame 12 of 4thTTlsnjFo; the DDR4
  controller (short bursts at 43 % of its peak) is then the limit. No controller IP change; one more data FIFO, an
  owner FIFO, a port per fetcher.
- Packed 10-bit: 31 % (4thTT) and 39 % (a-KV) fewer beats on 10-bit pictures, nothing on 8-bit ones.

Recommendation: the channel per fetcher first, since it applies to every clip and its bench bridge already passes the
data check; then the packed 10-bit format if the 10-bit clips still sit on the controller. A what-if of the decoder
with two channels needs `tb/axi_mem.py` to model the controller's rate (not done here), so the frame-level effect is
not measured. Not done: the twin with packed patterns; the twin with `rows_akv12` on two channels; any decoder RTL.

## 11. A read channel per fetcher: the frame, and the shell (2026-12-02 / 03, K60-162)

**Who shares the read master.** Not the tile engines: `tile_engines` is TE copies of tile_syntax in front of one
recon_top ("one recon_top consumes their events in raster order", rtl/tile_engines.sv), so TE = 4 changes nothing on
the reference read channel. The two masters are recon_top's two prediction lanes: its own fetch (`u_rf`: luma, and
whatever the chroma lane does not take) and the chroma lane's (`u_lb`), joined by `rf_axi_mux` into `m_rf_axi`.

**RCH2 = 1** (recon_top / dec_top / dec_host / dec_host_v; default 0 = as before, the mux built and `m_rf2_axi_*`
idle): no mux; `u_rf` reads on `m_rf_axi_*`, `u_lb` on `m_rf2_axi_*`. `M_rf_reads`, `M_rf_beats` and
`T_ref_fetch_ar_waits_memory` then count clocks with a read / a beat / a waiting address on either channel (so
`M_rf_beats` is below the beat count; the bench prints the beats a channel, "[rch]").

**The bench memory.** `tb/axi_mem.py` `ReadRate` (`TS_AXI_RATE=<beats a clock>`): the controller as a rate behind the
64-byte read channel(s). Bursts of both channels are served in the order their addresses were accepted (one AXI ID),
at most `rate` beats a clock together; a channel still hands over one beat a clock at most. Rates from section 10.2:
1.23 (two channels at 90 MHz), 1.38 (80 MHz); 2.0 = no controller limit. Check of the model with one channel:
4thTTlsnjFo frame 12 with RCH2 = 0 is 2,736,607 frame clocks without the model (`whatif-rc2-t12-r0.log`, and again
`whatif-rc2m-t12-r0.log`), with `TS_AXI_RATE=1.23` (`whatif-rc2-t12-r0c123.log`, "rate_waits 0"), and on the tree
before the change (28ca2bb, `~/rc2-run/base-logs/whatif-rc2m-t12-base.log`): the same number and the same
counters four times.

**The what-if** (`bin/whatif_frame.sh --card <clip> <frame> <tag> --image u200-k4b490-5e4978b TS_AXI_OUT=32 ...`,
branch rc2 = next 2fdcb8e + this; every run "identical" and TESTS=1 PASS=1; figures = the "frame clocks (sum B_)"
line of `logs/whatif-<tag>.log` on atium `~/openav1-wt-rc2`; tags `rc2-` / `rc2m-` + `t12` / `a17` + `-r0[h]`,
`-r1c123[h]`, `-r1c138[h]`, `-r1c20[h]`):

| frame clocks | 4thTT f12 | HW8=1 | a-KV f17 | HW8=1 |
|---|---:|---:|---:|---:|
| card (image k4b490, 90 MHz) | 2,788,645 | | 2,262,640 | |
| RCH2=0 (VERDICT "total within": 66 of 73, 62 of 73, 52 of 56, 47 of 56 counters) | 2,736,607 | 2,707,081 | 2,229,992 | 2,207,200 |
| RCH2=1, rate 1.23 | 2,518,529 (-8.0 %) | 2,470,614 (-8.7 %) | 1,933,437 (-13.3 %) | 1,900,026 (-13.9 %) |
| RCH2=1, rate 1.38 | 2,429,433 (-11.2 %) | 2,372,712 (-12.4 %) | 1,793,836 (-19.6 %) | 1,755,763 (-20.5 %) |
| RCH2=1, rate 2.0 | 2,386,957 (-12.8 %) | 2,220,679 (-18.0 %) | 1,730,899 (-22.4 %) | 1,511,526 (-31.5 %) |

(percentages against the RCH2=0 run of the same column.) Beats: 2,058,020 a frame on 4thTT f12 (channel 0
1,121,844, channel 1 936,176) and 2,062,622 on a-KV f17 (1,132,342 / 930,280) in every run, the card's `M_rf_beats`.

What moved, a-KV f17 at HW8=0, RCH2=0 -> rate 1.23 -> 2.0: `B_MC_FETCH` 1,038,728 -> 879,583 -> 753,561;
`M_rf_ring_full` 1,210,582 -> 982,340 -> 776,522; `M_rf_waits_data` 346,005 -> 126,568 -> 25,016; `R_IDLE`
2,135,588 -> 1,839,033 -> 1,636,495; `PERF_SYN` 1,554,717 -> 1,260,418 -> 1,058,171; `M_rf_writer_busy` stays
1,426,566 (the four-word writer: 64 % of the frame at RCH2=0, 82 % at rate 2.0, which is why HW8 adds 9 points
there and under 1 at rate 1.23, where its 856,188 leaves `M_rf_waits_data` at 499,375). 4thTT f12, same order:
`B_MC_FETCH` 884,292 -> 758,047 -> 657,792; `M_rf_ring_full` 995,724 -> 807,162 -> 641,666; `M_rf_waits_data`
394,510 -> 209,813 -> 135,720. At rate 1.23 the model held beats back for 486,730 + 710,404 clocks on a-KV f17 and
407,816 + 584,305 on 4thTT f12 (`rate_waits` a channel): the controller, not the channels, is then the limit, as
on the twin.

Not card numbers: the rate model is one figure for the controller (measured on 6,000 bursts of one frame), and the
RCH2=0 runs are 1.9 % and 1.4 % under the card's frames to begin with.

**The shell.** `fpga/u200/rf_ddr_bridge.sv` RCH2 (default 0: the bridge as it was, in its own generate branch): the
read side section 10.2 measured as the bench bridge, which is retired (`memtwin.sh bridge2` now builds the shell's
bridge with RCH2 = 1). `build.sh --rch2 1`; the block design connects `host/m_rf2_axi` to `rfb/s_rf1_axi` in every
build. Checks (atium `~/rc2-run/s2/`): `memtwin.sh check` on the shell's bridge, "bridge: 2 of 2 players read back
clean; mutant: 5 bad beats reported; write-side mutant: 10; RCH2 = 1: 3 of 3 players clean, its mutant: 10",
MEMTWIN_CHECK PASS (7,624 + 3,000 + 5,703 beats checked with RCH2 = 1); the twin's rates through it equal section
10.2's to the clock (`twin-2ch-4tt-o16-80.res`: 10,733 beats in 13,625 clocks = 0.788, 9,126 in 14,346 = 0.636; at
90 MHz 0.699 / 0.567; one channel 0.999). Out of context for the U200 part: the bridge 910 LUT / 1,656 registers /
16 block RAM tiles at RCH2 = 0 (the same as before the change) and 1,229 / 2,085 / 23.5 at 1 (WNS 0.718 -> 0.527 ns
at 300 MHz); recon_top (FB 11) 161,952 LUT / 36,635 registers at 0 (the same as before) and 161,896 / 36,528 at 1.
`build.sh --bd-only` validates at both values with the standing image's block-design warnings. No image was built:
the next step is an image pair with `--rch2 1` (and `--hw8 1`), and the card's own frames.
