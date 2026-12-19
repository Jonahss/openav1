# 4K60 budget: the clock the clips need against the clock the RTL reaches (2026-12-07; standing figures and the need table of 2026-12-15, image u200-bcc90-b75c15e)

The goal is 4K at 60 pictures a second on the chip this RTL describes (2026-12-04). The FPGA card is the test bench:
it runs whole clips bit-exact and counts the clocks every frame takes. This document says what the budget is, where
it stands, and what sets it. It replaces the budget of 2026-11-13, which was written in samples a clock at the
card's 100 MHz; that text, with its FPGA resource counts, is in git at 7654384.

Every figure names where it was read. "Measured" is the card or a synthesis run; "bound" and "model" are not.

## The budget: two numbers and their ratio

- **Need**: the chip clock at which no picture of a clip is late, when the display starts k pictures after the
  decoder (`tools/chip_buffer.py`). A frame's clocks are the card's counters; the decoder runs flat out; coded frame
  i must be done by (i + 1 + k) x T. With k = 0 the need is the worst frame x 60; with a large k it is the mean frame
  x 60.
- **Reach**: the clock the whole decoder closes at in a process (`bin/chip_synth.sh decoder`, read by
  `tools/chip_scoreboard.py`).
- **Margin** = reach / need at k = 4. Proposed target (K60-28, 2026-12-05): 30 % to spare after layout.

One command writes the row: `tools/chip_scoreboard.py --image <image> --append docs/checkpoints/chip.csv`.

## Where it stands (main a9ccca1, image u200-bfa90-a9ccca1, Nangate45; read 2026-12-18)

| | k = 0 | k = 2 | k = 4 | k = 8 | mean frame | worst frame |
|---|---:|---:|---:|---:|---:|---:|
| 4thTTlsnjFo needs, MHz | 475 | 216 | 175 | 171 | 2.73 M clocks | 7.42 M |
| taras-YGehldC-PA needs, MHz | 321 | 195 | 181 | 177 | 2.91 M | 5.13 M |

(`docs/checkpoints/chip.csv`, row a9ccca1; both clips identical to the reference on the card, 240 and 250 pictures.
The row before it, 13cd8b1, read 619 / 260 / 184 / 179 and 412 / 238 / 197 / 193, mean frames 2.88 M and 3.17 M, worst
9.67 M and 6.57 M: between the two is the residual path of a transform block (dequantisation and inverse transform)
run beside its prediction instead of after it, K60-206, `docs/recon-two-paths.md`; the tile-row counter fix BUG-57
changes no clocks.)

- Reach, before layout: **370 MHz**, set by the tile engine (`u_dec/u_ts/g_e[*].u_ts/u_lr`, unchanged);
  247 endpoints miss 400 MHz; clk2x worst path 2.672 ns. Margin at k = 4 on these two clips: **2.049** (1.874 on
  13cd8b1).
- Size: 10.702 M NAND2-eq, 531,956 flip-flops, SRAM 273.9 Mbit.
- **The two YouTube clips no longer set the need.** The AOM test set's 4K class (AV1-17: eight A1 sources encoded
  here with libaom 3.15.3 and SVT-AV1 4.3.0, 48 streams of 130 frames, each identical to dav1d on the card) needs
  more: worst at k = 4 **294 MHz** (NocturneDance at 45 Mbit/s with 64x64 superblocks, and FoodMarket2 at libaom's
  low-delay setting, 12 Mbit/s), 331 MHz on the image before (FoodMarket2 at 39 Mbit/s, now 267). 17 of the 48 need
  more than 197 MHz. Margin on that worst stream: **1.26** (1.12 before). Tables: atium `~/ctc/need-130-bfa90.txt`,
  `~/ctc/grid-130-bfa90.txt`; on those counters the prediction wait halved leaves 252 MHz, gone 234, the
  reconstruction work halved 266, both halved 184.
- Not in any figure: the 16 test-set streams with 8 x 4 tiles (refused by four tile engines; K60-179,
  `docs/eight-columns.md`), intra block copy, and layout.

## What sets the need

`tools/chip_budget.py --image u200-bcc90-b75c15e` (output kept in atium `~/logs/chip-budget-bcc90-b75c15e.txt`). It
splits every frame's clocks into the buckets of `tools/host/perf_budget.py` and gives the need with one bucket
removed from every frame. These are bounds: they assume no other wait grows in the bucket's place.

| need at k = 4 / k = 8, MHz | 4thTTlsnjFo | taras-YGehldC-PA | share of the clip's clocks |
|---|---|---|---|
| today | 282 / 234 | 224 / 218 | |
| reconstruction's own work gone | 157 / 151 | 106 / 103 | 43.4 % / 59.3 % |
| waits for inter prediction gone | 262 / 166 | 185 / 151 | 39.7 % / 30.1 % |
| waits for the syntax engines gone | 230 / 214 | 215 / 209 | 6.4 % / 3.0 % |
| idle clocks no counter names gone | 256 / 214 | 212 / 206 | 7.1 % / 4.5 % |
| mode-info writer, outside holds, tail (each) | 280 to 282 | 221 to 222 | under 1.5 % each |

Which frames set it (the frame where cum clocks / ((i + 1 + k) T) is largest):

- **4thTT at k = 4 is its first three frames**: 30.8 M clocks (work 64 %, syntax 18 %; 35.3 M on 7654384, where
  syntax was 28 %: the sign pass). The clip opens with its
  heaviest frames, and a display that starts four pictures late has to absorb them. At k = 8 the need is set at
  frame 117 by the average load (prediction waits 41 %, work 39 %).
- **taras at k = 4 and k = 8 is the average of its first 138 frames** (work 53 %, prediction waits 34 %).

So there are two different things to shorten:

1. **The mean frame**, which is what a long clip needs whatever the buffer. Light frames are not cheap, for two
   different reasons (`~/measure4k/recon_<clip>_u200-bac90-7654384.csv`, all six clips; read on that image, not redone on b75c15e):
   - **A hard floor of 1.50 M clocks, set by the filter chain.** The smallest frame of every clip is 1,500,679 to
     1,520,463 clocks, whatever the clip, and on those frames reconstruction is held by the chain's row store
     (`H_row_store` 27 to 32 % of the frame). Luma CDEF paces the chain (K60-31). 4thTT and taras touch this floor
     on 15 and 18 frames; the four lighter clips live on it (their mean frames are 1.61 to 1.98 M clocks, 149 to
     235 of about 250 frames under 1.6 M), so for such streams the chain's pace IS the need: about 100 to 120 MHz.
   - **Above the floor, light frames wait for inter prediction.** A 6.7 kB frame of 4thTT takes 2.04 M clocks with
     the transform side waiting for a prediction in 78 % of them and no hold; the smallest tenth of frames average
     1.65 M and 1.82 M. A block's prediction is a serial chain with two blocks in flight (`docs/mc-floor.md`).
2. **The heavy frames at a clip's start**, which are reconstruction work and syntax. Over 4thTT's first three
   frames the transform side's states are dequantisation 15.2 %, inverse transform 11.8 %, intra prediction 11.5 %,
   edge preparation 6.1 %, residual add 5.3 % of the clocks; over taras's first five, intra prediction 24.5 %,
   inverse transform 17.0 %, edge 12.4 %, add 11.2 %.

## The levers, in the order the table gives

| lever | what it shortens | state |
|---|---|---|
| sign pass over the non-zero coefficients (K60-195) | syntax: 4thTT frame 1 15.05 M -> 12.98 M clocks in the whole decoder, simulation, bit-exact | on `next`, not yet on the card |
| the vertical sides not held while the transform side works (K60-194) | prediction waits: the model said 172 k / 176 k clocks a frame; measured 13 k / 11 k (0.4 %) on two whole frames | built on a branch, not merged: not worth it |
| per-block overhead off the block's path | prediction waits: 100 k / 59 k a frame by the same model, unconfirmed | needs a whole-frame simulation before it is believed |
| three or four blocks in flight | prediction waits: 252 k to 308 k a frame by the same model, unconfirmed | a redesign of the block and transform FSMs; needs a measured bound first |
| the filter chain's pace: luma CDEF, 11.5 clocks an 8x8 block as built (K60-31, K60-120) | the 1.50 M floor: the need of light streams, 15 to 18 frames of the two heavy clips | measured, no design |
| engines side by side (K60-176) | syntax on the heavy frames: the four engines take turns today | sized (`docs/entropy-floor.md`, D), not designed |
| block syntax: the MV stack wait, the clocks around `all_zero` (entropy-floor F) | syntax | measured states, no design |
| dequantisation, inverse transform, intra prediction (K60-43, K60-135) | work on the heavy frames | candidates priced in `docs/batch8-ranking.md` in the old terms |

Reach has its own list: the tile engine's `u_lr` and `u_msac` (370, 386 MHz), `u_rc` (389), the filter planes'
`u_ab0` (392): K60-193.

## Memory traffic (arithmetic; carries over from the old budget)

4K60 4:2:0 is 746.5 M samples a second (3840 x 2160 x 1.5 x 60). The picture is written once: 0.75 GB a second at
8 bits, 0.94 GB a second as packed 10-bit (51 samples in 64 bytes, `docs/packed-ref.md`). Reference reads are 2 to
3.4 times the samples written (the filters' margins and compound prediction): 1.5 to 2.5 GB a second at 8 bits, 1.9
to 3.2 GB a second packed 10-bit. This does not depend on the decoder's clock; it sizes the DRAM interface.

## What the need figure leaves out

- A frame's clocks end when its last tile is done. The filter chain's tail behind the last block is not counted;
  its back-pressure is (the "held from outside" bucket: 0.6 % of the clocks of 4thTT and taras, but the whole
  floor of a light frame, above).
- The clocks are the card's, at 90 MHz with its DDR4 controller. A chip's memory has its own latency in clocks,
  which grows with the chip clock (`docs/chip-figures.md`).
- Two clips. The other four 4K clips run on the card bit-exact but are not in the ledger's need columns.
- The Annex E decoder model (K60-181) would state k properly; k = 4 is a working assumption.

## What real 4K streams look like (measured, small sample)

Headers of the first ~250 frames of nine YouTube 2160p AV1 videos, seven of them 60 fps
(`~/projects/openav1-4k60/` on the Pi: `yt_sample.sh`, `hdr_census.py`, the samples):

| tile columns x rows | superblock | videos |
|---|---|---|
| 4 x 1 | 64 | 5 |
| 8 x 1 | 64 | 1 |
| 8 x 4 | 128 | 3 |

- None is a single tile. The fewest tile columns is 4.
- The loop filter is on in nearly every frame for seven of the nine (0 of 255 and 66 of 255 frames in the other two).
- None of the nine uses loop restoration or super-res; six use CDEF in every frame (see the next section).
- Our 1080p scoreboard clip (`in_to_tree-aom.ivf`) has the loop filter **off in 428 of 548 frames** and is a single
  tile: it under-weights the filters and cannot show a tile-engine gain.
- Limits of this sample: one service, nine videos. libaom's default is one tile, so a single-tile 4K stream must
  decode correctly; it need not reach 60 fps.

## Which filters and how many tiles: more streams and the encoders themselves (measured 2026-11-13 evening)

Frame headers read with `~/projects/openav1-4k60/hdr_census2.py` (on the Pi; samples in `other/`, encodes in `enc2/`).

Real streams:

| source | samples | tiles | loop restoration | CDEF | super-res |
|---|---|---|---|---|---|
| YouTube 4K / 8K / 1080p, family A (sb64) | 9 | 2x1 (1080p), 4x1, 8x1 | never | allowed in all, non-zero in most frames of 8 | never |
| YouTube 4K / 8K, family B (sb128) | 8 | 8x4 | never | switched off for the whole stream | never |
| Bilibili (only 852x480 AV1 without a login) | 5 | 1x1 | in 12, 47, 63, 185 and 198 of 204 frames, Wiener and self-guided | non-zero in most frames | never |

What the software encoders write by default and at their speed settings (Debian 13 packages through ffmpeg: libaom
3.12.1, SVT-AV1 2.3.0, rav1e 0.7.1; 24 frames of an 8K sample scaled down to 4K and to 1080p, constant quality):

| encoder, setting | tiles at 4K | loop restoration at 4K (frames) | at 1080p | CDEF non-zero at 4K |
|---|---|---|---|---|
| libaom good, cpu-used 1 (ffmpeg default; 7 frames) | 1x1 | 1 of 7, Wiener | 1 of 7 | 6 of 7 |
| libaom good, cpu-used 4 | 1x1 | 6 of 26, Wiener and self-guided | 8 of 26 | 15 of 26 |
| libaom good, cpu-used 6 and 8 | 1x1 | none | none | 18 of 25 |
| libaom realtime, cpu-used 8 | 1x1 | none | none | 24 of 24 |
| SVT-AV1 presets 4, 6, 8 | 1x1 | 7, 10, 11 of 24, Wiener only | 10 of 24 | 17 to 20 of 24 |
| SVT-AV1 presets 10, 13 and ffmpeg's default | 1x1 | none | none | 0 of 24 |
| rav1e default, speed 4, speed 6 | 1x1 | 24 of 24 (switchable) | 24 of 24 | 24 of 24 |
| rav1e speed 10 | 1x1 | none | none | 24 of 24 |

Documented: SVT-AV1's parameter table lists restoration, CDEF and the deblocking filter as enabled by default and
the tile defaults as 0 ("default changes per resolution"); libaom's speed features switch both restoration filters
off in realtime mode and the self-guided one from speed 5 in good mode; the aomenc manual says restoration is on by
default except in realtime mode.

Readings:

- **Restoration is not used by YouTube at any resolution sampled, and it is used elsewhere**: by another service at
  low resolution, and at 4K by the slower settings of all three software encoders (a third of the frames with libaom
  and SVT-AV1, every frame with rav1e). SVT-AV1, the most used of them, wrote Wiener only.
- **Every software encoder writes a single tile at 4K unless told otherwise.** Tile engines multiply YouTube's
  streams; a 4K file someone encoded themselves is one tile and needs the whole rate from one engine.
- Super-res did not appear anywhere.
- Limits: 22 real streams from two services, one 24-frame clip per encoder setting, one version of each encoder.
  No data on Netflix, Meta or hardware encoders: a web search found no primary source that lists the tools they use.
