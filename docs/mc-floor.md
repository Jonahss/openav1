# Where inter prediction's clocks go, and what sets the floor (K60-175)

The yardstick is the chip: clocks a frame on real 4K clips (restated as the chip clock 4K60 needs,
`tools/chip_buffer.py`), the clock the RTL reaches in a standard-cell library, and gates. The card is the test bench;
its fps is not the figure. Everything here is `next` at fdc1b33 (card image u200-b8c90-fdc1b33) unless a line says
otherwise; the card's counters are the files `~/measure4k/recon_<clip>_u200-b8c90-fdc1b33.csv` on atium, read, not
re-measured. Branch `k60-mc`. Measured 2026-12-05.

Words used below. A **run** is one fetch request and one pass through a filter: one strip (at most 64 x 64) of one
plane of one list. **Lane A** is recon_top's own fetcher and filter (`u_rf`, `u_mc`: luma, and the chroma of blocks
blended outside the filter); the **chroma lane** is `u_lb` (`mc_lane`). The **transform side** is the FSM that adds the
residual (states `R_`); the **block FSM** (states `B_`) sets a block's prediction up.

## 1. Headline

- Inter prediction is where the two clips' clocks go: the transform side waits for a prediction in 38.9 % of the frame
  clocks of 4thTTlsnjFo and 30.9 % of taras-YGehldC-PA (card, whole clips).
- No single stage sets the floor. Taking any one term out of the model entirely (the horizontal pass, the output, the
  fetch latency, the fixed per-block clocks) saves 2 to 9 % of the frame. What sets it is that a block's prediction is
  a serial chain (set-up, fetch, horizontal pass, vertical pass, output) and that only two blocks are in flight:
  with unlimited blocks in flight the model saves 18.4 % and 19.6 %.
- Two changes are built, both bit-exact, both nearly free in gates:
  1. **trim**: a whole-sample vector part is fetched and filtered without the filter's margin (7 rows, 2 words a row);
  2. **wide**: a luma run that needs no blend leaves its output FIFO a whole entry (up to 16 samples) a clock through
     the frame memory's existing 16-sample write, instead of 8 samples a clock.
  Together, in simulation, one whole 4K frame of each clip takes 5.7 % and 7.6 % fewer clocks (trim alone: 1.2 % and
  2.6 %), and two frames of a 1080p crop 17.8 % and 13.8 % fewer. Over the whole clips the model gives 5.6 % and
  6.0 % of the frame clocks, which is 280 -> 264 MHz and 258 -> 243 MHz at the average rate (a model's figure: on the
  two 4K frames it was 1.33 and 1.00 times what the simulation then measured). Gates: +4.2 thousand NAND2 equivalents
  in a `mc_filt`, +0.3 in a `ref_fetch`; block clock 479 -> 477 MHz and 590 -> 601 MHz in Nangate45.
- The 4-picture-buffer figure of 4thTTlsnjFo (388 MHz) is NOT set by inter prediction: it moves to 385 MHz. It is set
  by the clip's worst frame (18.7 M clocks, 4.3 times the mean). With 8 pictures of head start: 289 -> 274 MHz.

## 2. Where the clocks go (the card, whole clips)

Per frame, means over the clip; percentages are of the frame's clocks (the transform side's states summed:
4,358,948 and 4,110,444). The lanes run in parallel with each other and with the transform side, so the rows are
not a partition and do not add up to 100 %.

| | 4thTTlsnjFo (256 frames) | | taras-YGehldC-PA (261 frames) | |
|---|---:|---:|---:|---:|
| transform side waits for a prediction (`W_tx_waits_prediction`) | 1,694,758 | 38.9 % | 1,268,280 | 30.9 % |
| ... waits for the output to drain (`W_tx_waits_mc_drain`) | 63,414 | 1.5 % | 148,991 | 3.6 % |
| **reference fetch**, lane A: read beats (`M_rf_beats`) | 995,795 | 22.8 % | 813,194 | 19.8 % |
| ... all 16 line buffers in use (`M_rf_ring_full`) | 366,330 | 8.4 % | 366,760 | 8.9 % |
| ... writer waits for data (`M_rf_waits_data`) | 191,415 | 4.4 % | 123,789 | 3.0 % |
| ... a strip waits for the fetch engine (`M_strip_waits_fetch_engine`) | 369,951 | 8.5 % | 370,256 | 9.0 % |
| **patch write**, lane A (`M_patch_writes`) | 1,148,862 | 26.4 % | 956,884 | 23.3 % |
| **horizontal filter** busy, lane A (`M_filt_h_busy`) | 1,416,965 | 32.5 % | 1,133,024 | 27.6 % |
| ... chroma lane (`M_lb_h_busy`) | 1,273,641 | 29.2 % | 989,531 | 24.1 % |
| **vertical filter** busy, lane A (`M_filt_v_busy`) | 890,041 | 20.4 % | 755,886 | 18.4 % |
| ... chroma lane (`M_lb_v_busy`) | 699,860 | 16.1 % | 559,042 | 13.6 % |
| **output** clocks, lane A (`M_filt_out_clocks`) | 903,731 | 20.7 % | 736,435 | 17.9 % |
| a run waits for the horizontal side (`M_run_waits_filter_h`) | 235,772 | 5.4 % | 217,408 | 5.3 % |
| **blend** outside the filter (`M_run_waits_blend`, `B_MC_OB/MASK/II`) | 5 | 0.0 % | 4 | 0.0 % |
| **waiting on a full buffer**: output not drained (`M_out_not_drained`) | 0 | 0.0 % | 0 | 0.0 % |
| ... chroma run held (`M_lb_run_held`) | 61,988 | 1.4 % | 76,750 | 1.9 % |
| **per-block overhead**: block FSM states other than idle and `B_MC_FETCH` | 381,913 | 8.7 % | 329,434 | 8.0 % |
| block FSM waits in `B_MC_FETCH` | 399,190 | 9.2 % | 390,646 | 9.5 % |
| lane A idle with the pipeline busy elsewhere (`M_idle_pipeline_busy`) | 1,369,758 | 31.4 % | 1,095,138 | 26.6 % |

The compound average and the distance weights are inside the filter's vertical pass, so "blend" is only OBMC, masks
and inter-intra, and these two clips have none of them (census: 0.0 % of the picture samples; no warp, no block copy,
no scaled reference either). The numbers above say nothing about those tools.

The seven ranking simulations (`~/openav1-wt-rank/logs/`) agree with the card on the counters used here. Their
VERDICT lines, as read:

- rank-t1: "70 of 74 judged counters within 15 %"; rank-r1: "67 of 69"; rank-t20: "69 of 72"; rank-r4: "73 of 75";
  rank-r6: "72 of 75"; rank-t3: "69 of 72"
- rank-t3h (HW8 = 1 against the card's HW8 = 0, so the differences are the point): "60 of 72 judged counters within
  15 %; off: B_MC_FETCH 0.82, ... M_strip_waits_fetch_engine 0.80, M_filt_h_busy 0.84, M_filt_h_and_v 0.79, ..."

A clock-by-clock timeline of lane A (`TD_MCTL`, `tools/mc_gantt.py`) says why its horizontal side is idle. On the
first 525,117 clocks of 4thTTlsnjFo frame 3 (1,131 blocks, one every 426 clocks) it is busy 54.0 %; idle with no block
to take because the vertical side is busy 14.5 %, because the output FIFO is draining 7.5 %, because the transform
side is working 7.4 %, because of the chroma lane 2.4 %; block FSM issuing 5.5 %; other 6.8 %. On a crop frame of 143
compound 64 x 64 blocks it is busy 88.3 % (822 clocks a block).

### Whole-sample vectors (the census of K60-145, folded in)

`tools/mc_census.py` writes every inter block of a clip (size, vectors, flags); `tools/mc_whatif.py shares`:

| share of | 4thTTlsnjFo | taras-YGehldC-PA |
|---|---:|---:|
| picture samples that are inter | 87.2 % | 71.0 % |
| ... single reference | 45.3 % | 27.8 % |
| ... compound | 41.9 % | 43.2 % |
| ... OBMC, warp, inter-intra, masked, block copy | 0.0 % | 0.0 % |
| single reference, x whole | 17.7 % | 17.4 % |
| single reference, y whole | 18.9 % | 17.0 % |
| single reference, both whole (the copy case) | 11.4 % | 14.7 % |
| ... both whole in chroma too | 8.6 % | 13.6 % |
| ... zero vector | 7.7 % | 13.2 % |
| compound, both lists whole | 4.7 % | 17.0 % |
| predictions (luma samples per list): x whole | 36.5 % | 56.3 % |
| predictions: y whole | 38.8 % | 55.1 % |
| predictions: both whole | 21.0 % | 46.2 % |
| predictions: neither whole | 45.7 % | 34.8 % |

All references are unscaled. The pure copy case (single, both whole, chroma too) is 8.6 % and 13.6 % of the picture:
a copy path that only serves it is a small lever. A vector whole in one direction is far more common (a third to a
half of the predictions each way), which is why the built change works per direction and per list.

## 3. The floor: clocks of a run, of a block, of a frame

### A run (exact)

A run of w x h samples, unscaled, ngrp = ceil(w / 4), at fdc1b33:

| | clocks | with trim |
|---|---|---|
| rows fetched, written, filtered | R = h + 7 | y whole: R = h |
| patch writer (four words a clock) | R x Qh, Qh = ceil((ngrp + 2) / 4) | x whole: Qh = ceil(ngrp / 4) |
| horizontal pass | R x max(Qh, 2.45) + 5 | |
| vertical pass | R x ceil(ngrp / 4) + 9 | |
| output | h x ceil(ngrp / 2) when direct (two words a clock), h x ngrp otherwise, none for the parked list 0 of a compound block | wide: h x ceil(ngrp / 4) |

2.45 clocks a row is the fetch's pace when the row is one quad (measured, `tb/test_mc_rate.py`); 45 clocks pass
between a request and its first patch row.

Checked against the card on every frame of both clips (`tools/mc_whatif.py check`), as read:

    4thTTlsnjFo: 256 frames; blocks with OBMC / warp / block copy (not modelled): 0
      blocks  vs B_MC_INIT            model      1,726,513 card      1,726,513 ratio 1.00000  equal on 256 of 256 frames
      A_wr    vs M_patch_writes       model    294,108,690 card    294,108,690 ratio 1.00000  equal on 256 of 256 frames
      A_V     vs M_filt_v_busy        model    227,850,621 card    227,850,621 ratio 1.00000  equal on 256 of 256 frames
      C_V     vs M_lb_v_busy          model    179,164,162 card    179,164,162 ratio 1.00000  equal on 256 of 256 frames
      A_out   vs M_filt_out_clocks    model    231,355,240 card    231,355,240 ratio 1.00000  equal on 256 of 256 frames
    taras-YGehldC-PA: 261 frames; ... equal on 261 of 261 frames on the same five counters

### A block alone (the lane bench, `tb/test_mc_rate.py`, the chroma lane's RTL)

Clocks from the strip offered to its last output word (first), and per strip back to back (period); "whole" is with
the trim:

| strip | fractional: first / period | whole: first / period |
|---|---:|---:|
| 4 x 4 single | 95 / 27.6 | 72 / 17.7 |
| 8 x 8 single | 106 / 36.4 | 85 / 20.7 |
| 16 x 16 single | 150 / 57.1 | 122 / 38.9 |
| 32 x 32 single | 311 / 129 | 259 / 129 |
| 64 x 64 single | 933 / 513 | 828 / 513 |
| 64 x 64 compound | 1,296 / 726 | 1,093 / 532 |
| 16 x 16 compound | - / 115 | - / 77.6 |

From 32 x 32 up the period is the output (h x ngrp / 2 = 512 for 64 x 64): two words a clock. A small block is all
latency: a 4 x 4 strip is 16 samples and takes 95 clocks alone.

### A frame (the event model, validated)

`tools/mc_whatif.py events` plays every block of a frame through the two lanes, one event per run (the header of
the tool lists the rules): a block is taken when the block FSM is free and the block two before it is done; fixed
54 + 2 bh4 clocks of mode-info writes and set-up; 4 clocks to issue a run; the horizontal pass behind the fetch (45
clocks of latency, then the writer's pace); the vertical pass, held while the transform side writes; the output
through a 256-entry FIFO; the transform side's work per block after its prediction. One constant is fitted: 60 clocks
between two takes (the syntax decoder's pace); every other is read from the RTL or measured on a bench.

Against the card's frame clocks, every frame of both clips (`events`, as read):

    4thTTlsnjFo: 256 frames; today: card 4,369,555 a frame, model 4,301,162 (-1.6 %); per frame: mean -2.9 %, rms 4.0 %, worst 11.5 %
    taras-YGehldC-PA: 261 frames; today: card 4,120,876 a frame, model 3,986,167 (-3.3 %); per frame: mean -3.8 %, rms 4.5 %, worst 10.4 %

Against changes that were then simulated (the test a what-if model has to pass):

| change | frame | model's saving | simulation |
|---|---|---:|---:|
| HW8 = 1 | 4thTTlsnjFo frame 3 (4K) | 115,815 | 113,100 (rank-t3 3,699,880 -> rank-t3h 3,586,780) |
| trim | crop frame 4 | 13,923 | 20,547 (189,018 -> 168,471) |
| trim | crop frame 2 | 11,198 | 14,134 (188,476 -> 174,342) |
| trim + wide | crop frame 4 | 33,770 | 33,739 (189,018 -> 155,279) |
| trim + wide | crop frame 2 | 31,003 | 25,923 (188,476 -> 162,553) |
| trim | 4thTTlsnjFo frame 3 (4K) | 73,360 | 45,606 (3,673,006 -> 3,627,400) |
| trim | taras-YGehldC-PA frame 6 (4K) | 99,881 | 94,009 (3,661,052 -> 3,567,043) |
| trim + wide | 4thTTlsnjFo frame 3 (4K) | 277,357 | 208,433 (3,673,006 -> 3,464,573) |
| trim + wide | taras-YGehldC-PA frame 6 (4K) | 277,464 | 278,772 (3,661,052 -> 3,382,280) |

So a saving the model gives was between 0.7 and 1.6 times the simulated one on a single frame, and high on the two
4K frames of 4thTTlsnjFo: the whole-clip figures below are the model's, not measurements, and for the built pair
they are more likely high than low. (An earlier model, the sum of every block's chain times one factor, gave 283,000 for HW8 against the
113,100 measured and was dropped; a regression of frame clocks on the counters gave coefficients with no cause behind
them and was dropped too.)

### What sets it

Each line removes ONE term from the model of today's design; the saving is per frame, whole clip:

| removed | 4thTTlsnjFo | taras-YGehldC-PA |
|---|---:|---:|
| the limit of two blocks in flight | 790,024 (18.4 %) | 782,444 (19.6 %) |
| the whole horizontal pass | 391,702 (9.1 %) | 289,633 (7.3 %) |
| the vertical pass and the output (the tail) | 320,743 (7.5 %) | 266,850 (6.7 %) |
| the hold of the vertical side while the transform side writes | 192,436 (4.5 %) | 201,718 (5.1 %) |
| the fixed clocks of a block and the issue of its runs | 164,103 (3.8 %) | 112,894 (2.8 %) |
| the syntax pace (60 clocks between takes) | 137,677 (3.2 %) | 95,994 (2.4 %) |
| the fetch latency (45 clocks) | 101,548 (2.4 %) | 72,704 (1.8 %) |
| the fetch's row pace (rows at the writer's pace) | 77,033 (1.8 %) | 55,674 (1.4 %) |

None of the stages is the floor by itself: removing a whole stage, which no design can do, buys under a tenth. The
floor is the chain's length times the rule that a third block cannot start: blocks wait for each other
(`W_tx_waits_prediction`), not for a busy filter (lane A's horizontal side is busy 32.5 % of the frame).

## 4. Candidates, priced

Clocks are the event model's, per frame over the whole clip, each row's saving measured from the row named in
"on top of". MHz is `tools/chip_buffer.py` on the card's per-frame clocks less the model's saving: the chip clock for
4K60 with 8 pictures of head start, and at the average rate alone (4 pictures: see the note below the table). Today:
4thTTlsnjFo 289 / 280, taras-YGehldC-PA 260 / 258. Gates are thousands of NAND2 equivalents in Nangate45
(`bin/chip_synth.sh`, block level); "est." is an estimate from the measured size of the blocks involved, not a
synthesis.

| candidate | on top of | clocks saved a frame, 4thTT / taras | MHz after, k=8 / avg, 4thTT; taras | gates | clocks a frame per gate | block clock | state |
|---|---|---:|---|---:|---:|---|---|
| trim, y only | today | 46,429 / 52,442 | 286 / 277; 257 / 255 | | | | built (part of trim) |
| trim, x only | today | 30,816 / 50,961 | 287 / 278; 257 / 255 | | | | built (part of trim) |
| **trim** (whole-sample parts skip the margin) | today | 72,188 / 89,430 | 284 / 275; 254 / 253 | +6.6 (two lanes: mc_filt +3.0, ref_fetch +0.3 each) | 11 / 14 | 479 -> 482 MHz (mc_filt), 590 -> 601 (ref_fetch) | **built** |
| **wide** (16 samples a clock out of a direct luma run) | trim | 168,310 / 149,470 | 274 / 264; 245 / 243 | +1.2 (mc_filt of lane A) + about 2 est. in recon_top | about 50 | 482 -> 477 MHz (mc_filt) | **built** |
| no hold of the vertical side while the transform side writes | built | 172,324 / 175,501 | 265 / 253; 234 / 232 | 1 to 3 est. (see below) | about 80 | none expected | design, next |
| per-block overhead: mode-info writes and set-up states off the block's path (54 -> 20 clocks) | built | 99,545 / 59,274 | 267 / 258; 241 / 239 | under 1 est. | over 60 | none expected | design |
| HW8 (eight patch words a clock) | built | 81,652 / 65,154 | 269 / 259; 240 / 239 | +279 (mc_filt +139.5 and +3,359 flip-flops, +55 kbit SRAM, a lane) | 0.3 / 0.2 | 479 -> 487 MHz (mc_filt) | not worth its gates |
| second fetch engine and horizontal side on lane A (a compound block's two lists overlap) | built | 75,552 / 57,301 | 269 / 259; 241 / 240 | 300 to 400 est. (ref_fetch 100, half of mc_filt) | 0.2 | none | not worth its gates |
| vertical pass follows the horizontal pass (overlapped separable stages) in runs of one column quad | built | 5,014 / 4,546 | 274 / 264; 244 / 243 | small | - | - | nothing to gain |
| three blocks in flight | built | 252,552 / 182,353 | 256 / 248; 232 / 232 | large redesign (see below) | | | priced design |
| four blocks in flight | built | 308,246 / 240,443 | 253 / 245; 229 / 228 | large redesign | | | priced design |
| four in flight + HW8 + overhead + no hold | built | 836,905 / 677,197 | 229 / 211; 199 / 201 | | | | the model's reach |

The built pair by itself: 240,498 / 238,900 clocks a frame (5.6 % / 6.0 %).

Chip clock by pictures of head start, model (k = 0, 2, 4, 8, average):

| | 4thTTlsnjFo | taras-YGehldC-PA |
|---|---|---|
| today | 1119, 560, 388, 289, 280 | 460, 287, 267, 260, 258 |
| trim | 1117, 559, 387, 284, 275 | 459, 286, 262, 254, 253 |
| trim + wide (built) | 1114, 557, 385, 274, 264 | 459, 284, 252, 245, 243 |
| + no hold | 1098, 549, 377, 265, 253 | 458, 276, 241, 234, 232 |
| + four in flight, HW8, overhead, no hold | 1073, 536, 360, 229, 211 | 457, 271, 209, 199, 201 |

4thTTlsnjFo's figures at k = 0 to 4 are set by one group of frames around its worst (18,700,776 clocks); inter
prediction's changes move them by under 1 % at k = 4 until blocks in flight change. That frame is the next thing to
look at for this clip, and it is not an inter-prediction question.

**The no-hold row is wrong: measured 2026-12-07 (K60-194), it is worth 0.4 % of a frame, not 4 %.** Built on
branch `k60-nohold` (98adec2: a transform block of a whole-predicted block is taken while the vertical sides run and
meets them only at its residual add; bit-exact on `dec_host_inter` 8-bit + OBMC and 10-bit, `recon_top` 372 -> 372 MHz
and 3,934 -> 3,935 thousand NAND2 equivalents as its own top). Whole 4K frames in the card's form against `next`
5475f34, both sides "TESTS=1 PASS=1 FAIL=0": 4thTTlsnjFo frame 3 3,264,556 -> 3,251,087 clocks (-13,469), taras-YGehldC-PA
frame 6 3,207,851 -> 3,196,399 (-11,452). The model gave 172,324 and 175,501 a frame. What the counters say: runs
waited between the filter's sides (`M_filt_run_between_sides`) for 100,808 and 106,526 clocks in the base, held or
not, so the hold could never have cost 170 thousand; with the change 83,871 and 87,775. The transform side's wait
for a prediction did not move (`W_tx_waits_prediction` 1,870,661 -> 1,870,642 and 1,682,138 -> 1,688,254): on
these frames it waits for the chain of the block's own prediction, not for a held vertical side. The event model's
hold term (`tools/mc_whatif.py`, "V ... is held while the transform FSM writes") delays a run by the whole
transform interval whenever its start falls inside one, and the model spreads the frame's transform work evenly over
the blocks; neither is what the RTL does. The rows of this table that come from the same model without a
simulation behind them (per-block overhead, three and four blocks in flight) are to be read with that in mind:
a candidate here is priced only when a whole-frame simulation has confirmed it. Not merged: 0.4 % does not pay for
a second handshake between the transform FSM and the filters.

**What the transform side waited for, measured 2026-12-07 (K60-198), and the first change it gave.** A clock-by-clock
timeline of the two frames (`TD_MCTL`, `tools/mc_timeline.py`) on 5475f34: on 4thTTlsnjFo frame 3 the syntax engine
held a finished transform block without an acknowledge for 74.6 % of the frame's clocks, and in every one of those
clocks seven transform blocks were in flight: `rec_fifo`'s coefficient-slot limit (`NSLOT` 8, seven in flight). Lane
A's run queue was empty 92.4 % of the time; the filters were not the limit. Every transform block took a slot, also
one with no coefficients (skipped, or eob 0), which reconstruction never reads from the coefficient buffer. With
those taking no slot (`rec_fifo` accepts them whatever is in flight, `recon_top` does not release for them), whole
4K frames in the card's form, both sides "TESTS=1 PASS=1 FAIL=0": 4thTTlsnjFo frame 3 3,264,556 -> 3,026,934 clocks
(-7.3 %), taras-YGehldC-PA frame 6 3,207,851 -> 3,013,018 (-6.1 %). No memory and no state added. After it the
syntax engine still holds for 72.7 % and 82.0 % of the two frames, now with the event queue full (30 to 32 of 32):
the next block record is not offered while the first block record in the queue is one taken early, and a block is
taken at most one ahead of the events being consumed (two parities). The limit is now that one-block lookahead of
the prediction side itself, which is the "blocks in flight" row below; a deeper event queue would not help.

Notes on the rows.

**Copy path for whole-sample vectors.** Built as the trim rather than as a separate path: a whole part's filter row
is {0, 0, 0, 128, 0, 0, 0, 0}, so the run keeps the datapath and drops the margin (the 7 extra rows when y is whole,
the 2 extra words a row when x is whole). A bypass around the filters for the both-whole case would save the passes'
clocks for 21 % and 46 % of the predictions but not the chain's latency, and the output is the bound from 32 x 32 up;
it was not priced further because the model's "no horizontal pass at all" bound is 9.1 % for every run of the clip.

**Skip work on discarded samples.** The trim is this candidate: the margin of a whole-sample part was fetched,
written and filtered and then multiplied by zero. No other discarded work was found in the unscaled path: the passes
produce only the strip's groups, and list 0 of a compound block is parked, not written.

**HW8, what it saved.** Measured in simulation on 4thTTlsnjFo frame 3 (rank-t3 against rank-t3h): frame clocks
3,699,880 -> 3,586,780 (-113,100, 3.1 %); `M_filt_h_busy` 1,586,802 -> 1,284,595; `M_patch_writes` 1,207,415 ->
738,367; `W_tx_waits_prediction` 2,102,652 -> 1,972,848. It costs 139.5 thousand NAND2 equivalents a filter (554.9 ->
694.4; flip-flops 19,077 -> 22,436; SRAM 685,568 -> 740,864 bits), two filters. `ref_fetch` with HW8 = 1 synthesised
smaller (100.2 -> 44.1), which I did not explain and do not use. At a third of a clock a frame per gate it is two
orders of magnitude worse than the built changes: the card's default of HW8 = 0 is right for the chip.

**No hold.** Lane A's direct output and the transform side's writes share frame-memory write port 0, and today the
whole vertical side stops (`v_hold`) for as long as the transform side works on a block. With the output a 16-sample
write a clock, the output could instead lose only the clocks in which the transform side really writes (an output
enable into `mc_filt`'s FIFO stage, a few hundred gates), or have a write port of its own (a fifth port on the frame
memory: a memory question, not a logic one). It touches the transform FSM's start condition (`!mc_v_active &&
out_drained`), which is non-inter logic in `recon_top.sv` that branch `k60-clk2` is editing, so it is not built here.
It is the best next step: the model's largest single saving after blocks in flight, at almost no gates.

**Per-block overhead.** 381,913 and 329,434 block-FSM clocks a frame outside the fetch wait (8.7 %, 8.0 %): the
mode-info writes (`B_WR`, `B_WR_W`: 150,386 and 160,098) and the one-clock set-up states. They are on the block's path
only because one FSM does both; a second small FSM for the mode-info writes takes them off it. Also in
`recon_top.sv`'s block FSM; not built.

**Blocks in flight.** Two parity slots: patch buffers, run records, the event queue's lookahead and the transform
side's order all assume two. A third and fourth slot need a patch-buffer set each in both lanes (mc_filt's SRAM is
685,568 bits today for two), a run queue per slot, and the transform FSM taking predictions by tag. That is a
redesign of `recon_top.sv`'s block and transform FSMs and of `mc_filt`'s buffer scheme, several days with the gate
rung, and it is where the remaining 7 to 13 % is. Priced only as far as the model goes; the gate count needs the
design.

## 5. What is built

Commits on `k60-mc`: e0b4874 (trim), f2c7819 (wide), with the tools in cf31de8 and 6ec37f1.

**Trim.** `recon_top` sets `mc_trim = {y whole, x whole}` for an unscaled, non-warp, non-block-copy strip.
y whole: `ref_fetch` gets rows 3 .. h + 2 only, the horizontal pass runs those rows, the vertical pass takes its tap
128 at the first row. x whole: `ref_fetch` (`req_trim_x`) starts at the strip's own column with ngrp words, the
horizontal pass takes tap 128 at the first sample. `mc_filt` fatals in simulation on a trimmed run with a non-zero
phase, a warp or a scaled reference.

**Wide.** `mc_filt`'s output FIFO entry already holds up to four words (16 samples). A direct run that starts on a
group and whose entries each lie in one aligned run of 16 (`mc_wide` in `recon_top`) emits the entry in one clock
(`out_wide`, `out_n`, `out_pix16`), and `recon_top` writes it through `fb16`, the frame memory's 16-sample write on
port 0 that the residual add and intra prediction already use (already mirrored into the edge lines and the frame
store, already under the simulation check that fatals when two writers claim port 0 in one clock). The chroma lane
keeps its two 4-sample streams (`wide` tied to 0).

`recon_top.sv` hunks (the file other branches are editing; all in the inter writer and the run queue):
`mc_trim` / `st_trim` / `pq_trim` and the three port connections (e0b4874); `mc_wide` and its three outputs, the
`fb16` branch ahead of the `fb4` write of a direct run, one simulation check (f2c7819).

### Evidence

Bit-exact:

- Unit benches (each against the Python model, phases drawn whole four times in ten): `mc_filt` "TESTS=3 PASS=3
  FAIL=0", "runs by trim (none, x, y, both) [756, 98, 96, 52]", "922 wide entries, 758 two-word cycles"; with
  HW8 = 1 "TESTS=3 PASS=3"; `mc_lane` (PK10) "TESTS=1 PASS=1", "strips by trim (none, x, y, both) [284, 81, 72, 69]";
  `ref_fetch` "TESTS=2 PASS=2", "'trim': [65, 33, 26, 26]", also with PK10, HW8 and HW8 + PK10.
- Suites, trim (`tools/nightly.sh` at e0b4874, `logs/nightly-k60mc-e0b4874.txt`): 54 lines, 54 PASS, "DONE rc=0" (the unit benches, every `dec_` suite, the Argon and corpus suites). Among them, as read:
  "PASS dec_inter 13624s OK: 17 shards ... (81 frames)" (inter2a to 2d, OBMC, both masks, inter-intra, the two
  scaled-reference streams), "PASS dec_host_inter", "PASS dec_host_inter_argon ... 'frames': 23, 'inter_frames': 13",
  "PASS dec_inter_argon ... 'blocks': 7832", "PASS dec_inter_lr", "PASS dec_host_inter_hw8", "PASS corpus_full_rtl",
  "PASS argon_features".
- Suites, trim + wide (at f2c7819, `logs/wide/nightly-k60mc-f2c7819.txt`): 54 lines, 54 PASS,
  "DONE rc=0"; "PASS dec_inter 14211s OK: 17 shards ... (81 frames)" (5,758 wide runs over its shards), "PASS
  dec_host_inter", "PASS dec_host_inter_argon", "PASS dec_inter_argon", "PASS dec_inter_lr", "PASS dec_host_inter_hw8",
  "PASS dec_host_te4 ... 5 shards ... (19 frames)", "PASS corpus_full_rtl ... (44 frames)", "PASS argon_features ...
  (30 frames)".
- The warp stream is in no suite of `tools/nightly.sh`; run by hand at f2c7819 (`test_dec_inter`,
  inter_warp_8bit.ivf): "OK: {'frames': 8, 'inter_frames': 7, ... 'blocks': 4642 ...}", "TESTS=1 PASS=1 FAIL=0", lane
  A "runs by trim: none 11761, x 572, y 343, both 119; wide runs 9665".
- The new paths were taken. Decoder, `dec_host_inter` streams: lane A "runs by trim: none 19, x 10, y 11, both 201",
  chroma lane "none 58, x 12, y 22, both 388". 4K frame 3 of 4thTTlsnjFo: lane A "none 5451, x 2812, y 1245, both
  1472; wide runs 10980" (every one of its 10,980 runs), chroma lane "none 12168, x 5286, y 1954, both 2552".
- Deliberately wrong variants, all caught. Trim: the vertical tap one row early (`mc_filt` TESTS=3 FAIL=3, `mc_lane`
  FAIL=1); the x-whole lane select one group off (`mc_filt` FAIL=3, `mc_lane` FAIL=1); the fetch two columns off
  (`ref_fetch` FAIL=2, `mc_lane` FAIL=1); one row too few (`mc_filt` FAIL=3). Wide, on Argon test10046 (57 wide
  runs): a two-word entry's byte enables one word short ("frame 2 plane 0: 1006 / 6144 pixel mismatches"); a
  four-word entry's one word short ("524 / 6144"); the entry not shifted to its place in the 16 ("1579 / 6144").
  The first two wide variants PASSED `test_dec_inter` on inter2a_8bit.ivf (24 wide runs, in which the two cases evidently
  do not occur): that stream alone does not test the wide write, the Argon stream does.

Clocks, simulation (crop of a 4K clip, `g6crop_q44.ivf`, tile cycles of the frame):

| frame | fdc1b33 | trim | trim + wide |
|---|---:|---:|---:|
| 4 (143 compound 64 x 64 blocks) | 189,018 | 168,471 (-10.9 %) | 155,279 (-17.8 %) |
| 2 | 188,476 | 174,342 (-7.5 %) | 162,553 (-13.8 %) |

Clocks, simulation, whole 4K frames in the card's form (`bin/whatif_frame.sh --card`, frame clocks = the block FSM's
states summed; every run ended "identical" against the model's picture):

| frame | fdc1b33 | trim | trim + wide | card, fdc1b33 |
|---|---:|---:|---:|---:|
| 4thTTlsnjFo frame 3 (7,694 inter blocks) | 3,673,006 | 3,627,400 (-1.2 %) | 3,464,573 (-5.7 %) | 3,708,006 |
| taras-YGehldC-PA frame 6 (5,925 inter blocks) | 3,661,052 | 3,567,043 (-2.6 %) | 3,382,280 (-7.6 %) | 3,692,694 |

In the trim + wide runs `M_filt_out_clocks` halves (4thTTlsnjFo frame 3: 512,144 against the card's 1,017,576) and
`W_tx_waits_prediction` falls from 2,112,788 to 1,838,136 (frame 3).

Clocks, whole clips, the model (section 4): trim 72,188 / 89,430 a frame (1.7 % / 2.2 %); trim + wide 240,498 /
238,900 (5.6 % / 6.0 %); chip clock k = 0, 2, 4, 8, average: 4thTTlsnjFo 1119, 560, 388, 289, 280 -> 1114, 557,
385, 274, 264 MHz; taras-YGehldC-PA 460, 287, 267, 260, 258 -> 459, 284, 252, 245, 243 MHz. On the two 4K frames
simulated the model's figure for the pair was 1.33 and 1.00 times the simulation's.

Chip, Nangate45, block level, 1,000 ps target, before layout (`~/chip/k175/` on atium):

| block | | NAND2-eq (thousands) | flip-flops | worst slack | clock |
|---|---|---:|---:|---:|---:|
| mc_filt | fdc1b33 | 554.9 | 19,077 | -1.088 ns | 479 MHz |
| mc_filt | trim | 557.9 | 19,117 | -1.075 ns | 482 MHz |
| mc_filt | trim + wide | 559.2 | 19,317 | -1.098 ns | 477 MHz |
| ref_fetch | fdc1b33 | 100.2 | 2,230 | -0.696 ns | 590 MHz |
| ref_fetch | trim | 100.5 | 2,230 | -0.663 ns | 601 MHz |

All above 400 MHz. The memory macros are unchanged but for 256 bits in mc_filt (685,568 -> 685,824: the FIFO entry's
new flag). recon_top's part of the two changes (a few registers a run record, a 4-way shift of 192 bits into `fb16`)
was not synthesised: recon_top is not a block this ticket could build alone. ASAP7 was not run.

FPGA, out-of-context Vivado synthesis for the U200 part (`bin/ooc_synth.sh`):

| block | | LUTs | registers | DSP | block RAM |
|---|---|---:|---:|---:|---:|
| mc_filt | fdc1b33 | 22,915 | 5,888 | 291 | 39 |
| mc_filt | trim + wide | 23,567 | 6,155 | 291 | 35 |
| ref_fetch | fdc1b33 | 12,465 | 1,033 | 2 | 0 |
| ref_fetch | trim | 12,485 | 1,033 | 2 | 0 |

Warning kinds before: Netlist 29-101, Synth 8-3917, 8-3936, 8-6014, 8-7129, Timing 38-242. After: the same, no new
kind (read from the runs of mc_filt, ref_fetch and mc_lane at the final commit). The first run of the wide change
showed three Synth 8-8895 ("already implicitly declared") from `mc_lane.sv`, where I had declared three unused nets
after the instance that uses them; fixed before the commit, and `tools/check_decl_order.py` is clean.

## 6. Not proven

- The whole-clip savings and every MHz figure after a change are the event model's. It matches the card's frame
  clocks to 1.6 % and 3.3 % in total and 4 to 4.5 % rms a frame, and it was between 0.7 and 1.6 times the simulation
  on the seven single-frame changes simulated. No candidate that is not built has a simulation behind it except HW8.
- Nothing was measured on the card with the changes. The frame clocks of a new image are the measurement that
  replaces the model's figures for the built pair.
- The clips have no OBMC, masked compound, inter-intra, warp, block copy or scaled reference. The changes are
  bit-exact on streams with all of them (the suites), but their clocks are not in any figure here.
- Gate figures are block level, before layout, Nangate45 only; ASAP7 was not run. recon_top's share of the two
  changes and every "est." in the candidates table were not synthesised. The fall of `ref_fetch` with HW8 = 1 from
  100.2 to 44.1 thousand NAND2 equivalents is unexplained.
- No gate-level (netlist) replay and no card image: the rungs after the suites are not done.
- "No hold" and "blocks in flight" are designs with a model's price. I did not check them against the transform
  FSM's ordering rules in the RTL beyond reading its start condition.
