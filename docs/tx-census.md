# What the 4K clips ask of the inverse transform and intra prediction (K60-135)

Measurement for K60-132 (make the reconstruction stage small and fast enough to repeat four times). The inverse
transform (`rtl/itx2d.sv` + `rtl/itx_lvl.sv`) and the intra predictor (`rtl/ipred.sv`) are built around 64x64. This
census says which transform sizes, types and eob counts, and which prediction sizes and modes, the five 4K clips in
`~/measure4k/` actually use, and which of them own the clocks the card spends in `R_ITX_W` and `R_IP_W`.

## Source and checks

- **Counts: the syntax model**, `tb/tile_model.py`, walked by `tools/tx_census.py count` over every frame of every clip
  (no sampling: 1,200 frames, the model takes 5-48 s a 4K frame). The model calls the spec's `transform_block()` once
  per transform block that passes the frame-edge check, in every plane, exactly the unit the card's reconstruction FSM
  takes one at a time (`rtl/recon_top.sv`: `R_SETUP` once per transform block, `R_ITX_START` once per block with
  skip = 0 and eob > 0).
- **Second route: the card's own counters.** For every frame the model's transform blocks (+ inter-intra events) are
  compared with `R_SETUP`, and its blocks with a residual with `R_ITX_START`, from
  `~/measure4k/recon_<clip>_u200-k4rb80-3bc7c9a.csv` (the standing image's five-clip scoreboard run). The result of
  the comparison is in each section and in the headline table (column "= R_SETUP").
- **Transform clocks: measured per block, then summed.** `tb/test_itx2d.py` (fuzz against the spec model, 1,130
  blocks, two runs, seeds 14 and 15: `~/fork/run14/logs/itx_cycles*.log` on atium) prints the clocks from start to
  done of every block it checks. The cost depends only on (size, row class, column class): every one of the 120
  combinations gave a single value. Census count x that cost is the "estimated ITX_W". Against the card's `R_ITX_W`
  it is an estimate in name only: the column "est. / card" shows how close it comes (the remainder is the FSM's own
  two clocks a block around `itx2d`).
- **Prediction clocks: an estimate.** `rtl/ipred.sv` emits four pixels a clock, so a block costs at least w*h/4. The
  rest of the card's `R_IP_W` per group of frames is spread evenly over the edge-predicted blocks as a fixed overhead
  (DC sums, the directional / smooth setup, start latency); it is fitted, not measured per mode, and printed beside
  each table.
- Not counted: `R_EDGE` (edge preparation, 11-19 % of key-frame reconstruction clocks in run 13), `R_DQ`, `R_ADD`;
  their cost follows block size and eob (DQ one clock a coefficient up to eob, ADD w*h/4) and can be derived from the
  same tables.

Regenerate (atium, `~/openav1-wt-simfork`, through ramq):

    python3 tools/tx_census.py count ~/measure4k/<clip>.ivf census_<clip>.jsonl          # per clip, width 1, ~1-2 h
    python3 tools/tx_census.py report census_*.jsonl --itx-cycles itx_cycles.log --itx-cycles itx_cycles2.log \
        --recon-csv-dir ~/measure4k --image u200-k4rb80-3bc7c9a > tables.md
    # itx_cycles*.log: TS_BUILD_TAG=sf_tx14 ITX2D_ITERS=30 ITX2D_SEED=14 python3 tb/runner.py itx2d test_itx2d
    #                  (and ITX2D_ITERS=80 ITX2D_SEED=15 ITX2D_SIZES=1,5,6,13,14,7,8 for the combinations seed 14 missed)

Size names are width x height (`4x8` = 4 wide, 8 high). "Key frames" = the model's FrameIsIntra frames (all nine are
KEY_FRAME, frame_type 0: 4thTT 0 and 239, SwSs 0, G6 0 and 217, UEQ 0, 32 and 80, aKV 0); "other" = every inter frame,
shown or not (1,258 frames).

## Findings

All figures below are read from the tables further down (the "All clips together" sections unless a clip is named);
"key" / "other" = key frames (9) / other frames (1,258).

1. **The census is the card's own block stream.** On every one of the 1,267 frames, the model's transform blocks equal
   the card's `R_SETUP` and its blocks with a residual equal `R_ITX_START` (no frame differs, all five clips). The
   unit-test clocks per block, summed over the census, fall short of the card's `R_ITX_W` by 2.00 clocks a block in
   every clip and group (98.1 % key, 98.8 % other): the per-class shares of transform clocks below are measured costs
   per block, not guesses. (The card's clocks per block with a residual read here are 107.6 key / 168.3 other over the
   five clips, 38.2 to 213.9 per clip and group, not 37-43.)
2. **Eleven of the 19 sizes occur.** 4x16, 16x4, 8x32, 32x8, 16x64, 64x16, 32x64 and 64x32 never appear in any of the
   five clips. 64x64 is luma only and rarely has a residual (235 of 208,736 key-frame blocks with a residual; 41,208 of
   4,114,069 on other frames, 1.0 %), but at 1,505 clocks each it is 9.1 % of the other frames' transform clocks.
3. **The transform clocks are in the large DCTs, not in the many small blocks.** 32x32 alone: 39.0 % (key) / 40.0 %
   (other) of the transform clocks from 8.6 % / 13.8 % of the blocks with a residual (481 clocks each). 16x16 next:
   23.8 % / 29.5 %. Every size with a side of 32 or 64 together: 49.8 % / 59.0 %. DCT_DCT: 78.6 % / 89.5 % of the
   clocks; ADST/flip 20.6 % / 9.8 %; identity under 1 %; no WHT (no lossless blocks).
4. **Fast-path coverage** (blocks with a residual / transform clocks, key | other):
   - (a) 4x4..8x8: 60.5 % / 19.6 % | 35.9 % / 8.2 %
   - (b) both sides <= 16: 87.6 % / 50.2 % | 78.7 % / 41.0 %
   - (c) DC only (eob 1), any size: 27.2 % / 18.0 % | 27.7 % / 18.9 %
   - (b) or (c): 88.5 % / 54.1 % | 80.7 % / 46.8 %
   - (d) eob <= 16, any size (not asked; the eob tables pointed at it): 78.0 % / 60.5 % | 73.3 % / 58.9 %
   A path that only takes small blocks removes most block counts but at most half the clocks; the other half is the
   32-and-up DCTs, which (b) by construction never sees. Of the 32x32 blocks with a residual, 47.5 % (key) /
   46.4 % (other) have eob <= 16 and 23.2 % / 21.1 % have eob > 64.
5. **On key frames prediction costs more than the transform.** Key frames, all clips: `R_IP_W` 33,347,204 against
   `R_ITX_W` 22,453,009. Other frames: 184,761,857 against 692,572,137. w*h/4 explains 84.2 % / 81.9 % of `R_IP_W`;
   the rest fits 12.1 / 14.4 clocks a block of fixed overhead (an estimate).
6. **Prediction clocks are DC prediction in large blocks.** Of the estimated prediction clocks, DC mode owns 75.7 %
   (key) / 74.6 % (other); DC in blocks of 32x32 and larger alone 52.5 % / 34.6 %. On the flat 10-bit key frames it is
   nearly all of it: UEQ key frames DC 96.4 % (89.8 % in 32x32 and up, 64x64 58.8 % of the clocks by size), aKV frame
   0 DC 100.0 % (99.9 %). Blocks with both sides <= 16 hold 37.9 % / 47.8 % of the prediction clocks, up to 8x8
   19.2 % / 13.9 %. CfL and palette are negligible (CfL 0.2 % / 0.0 % of the prediction clocks, palette 0.2 % of key-frame prediction blocks); no intrabc,
   no inter-intra in any clip.
7. **What is an estimate here:** the prediction shares (per-block overhead spread evenly, not measured per mode or
   size); everything about the transform is measured per block. Not covered: `R_EDGE`, `R_DQ`, `R_ADD` (11-19 %,
   3-10 %, 10-17 % of key-frame reconstruction clocks in run 13), the encoder behind these clips (one encoder's habits
   can explain the missing 1:4 sizes; other streams may use them), and 1080p clips.

## Tables

<!-- generated by tools/tx_census.py report; edit the tool, not these tables -->

itx2d clocks per block (start to done) read from `/home/jonahss/fork/run14/logs/itx_cycles.log`, `/home/jonahss/fork/run14/logs/itx_cycles2.log`: 120 (size, row class, column class) combinations measured, one value each.

## Headline

Per clip and frame group: transform blocks (model), how they check against the card, the card's clocks, and what each fast path would cover (% of blocks with a residual / % of the estimated ITX_W clocks; prediction: % of the estimated IP_W clocks in blocks of that size).

| clip | frames | tx blocks | = R_SETUP | w/ resid | = R_ITX_START | card ITX_W | est. / card % (card - est. a blk) | card ITX_W per resid blk | (a) blk / clk | (b) blk / clk | (c) blk / clk | (b)or(c) blk / clk | (d) blk / clk | card IP_W | IP (a) / (b) / DC clk |
|---|---|---:|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4thTTlsnjFo | key 2 | 149,763 | yes | 85,033 | yes | 10,485,983 | 98.4 (+2.0) | 123.3 | 54.4 / 16.1 | 84.5 / 45.3 | 27.7 / 16.9 | 85.5 / 49.1 | 73.5 / 53.8 | 8,326,529 | 27.7 / 58.2 / 48.0 |
| 4thTTlsnjFo | other 254 | 7,828,767 | yes | 2,537,550 | yes | 474,448,805 | 98.9 (+2.0) | 187.0 | 25.8 / 5.8 | 73.8 / 39.4 | 24.5 / 15.2 | 75.5 / 43.4 | 67.6 / 51.1 | 122,842,076 | 13.9 / 54.9 / 70.6 |
| SwSsKM61Bi4 | key 1 | 53,998 | yes | 30,000 | yes | 4,792,531 | 98.7 (+2.0) | 159.8 | 43.3 / 10.5 | 78.6 / 38.5 | 24.0 / 10.6 | 79.1 / 40.0 | 72.4 / 63.2 | 3,775,589 | 18.4 / 49.1 / 73.8 |
| SwSsKM61Bi4 | other 250 | 2,802,159 | yes | 716,037 | yes | 153,139,390 | 99.1 (+2.0) | 213.9 | 28.9 / 5.4 | 77.1 / 35.1 | 38.8 / 26.8 | 81.0 / 45.2 | 81.4 / 77.1 | 40,857,712 | 5.0 / 25.1 / 92.1 |
| G6aI1-vYHxM | key 2 | 164,012 | yes | 68,915 | yes | 6,215,898 | 97.8 (+2.0) | 90.2 | 63.7 / 24.7 | 91.3 / 62.2 | 27.3 / 23.3 | 92.6 / 68.1 | 80.1 / 65.9 | 7,838,077 | 32.5 / 62.4 / 69.0 |
| G6aI1-vYHxM | other 246 | 1,784,144 | yes | 127,738 | yes | 11,449,618 | 97.8 (+2.0) | 89.6 | 69.0 / 28.1 | 93.8 / 61.1 | 25.1 / 25.8 | 95.2 / 70.7 | 81.9 / 73.9 | 3,508,699 | 10.5 / 31.5 / 61.5 |
| UEQSkaqrMZA | key 3 | 63,210 | yes | 24,770 | yes | 945,208 | 94.8 (+2.0) | 38.2 | 93.7 / 73.4 | 98.8 / 87.6 | 29.1 / 32.9 | 99.1 / 91.7 | 94.2 / 87.7 | 10,167,590 | 8.1 / 9.8 / 96.4 |
| UEQSkaqrMZA | other 254 | 2,615,706 | yes | 305,521 | yes | 23,229,919 | 97.4 (+2.0) | 76.0 | 72.7 / 32.0 | 94.7 / 64.3 | 27.5 / 33.3 | 96.6 / 76.4 | 81.4 / 72.4 | 8,616,238 | 29.0 / 45.0 / 75.2 |
| a-KVphGrfgQ | key 1 | 6,227 | yes | 18 | yes | 13,389 | 99.7 (+2.0) | 743.8 | 0.0 / 0.0 | 5.6 / 0.4 | 83.3 / 77.0 | 88.9 / 77.5 | 100.0 / 100.0 | 3,239,419 | 0.1 / 0.1 / 100.0 |
| a-KVphGrfgQ | other 254 | 2,733,934 | yes | 427,223 | yes | 30,304,405 | 97.2 (+2.0) | 70.9 | 71.7 / 33.9 | 94.8 / 72.8 | 29.2 / 23.5 | 95.4 / 75.8 | 84.5 / 72.6 | 8,937,132 | 36.0 / 62.6 / 57.8 |
| all | key 9 | 437,210 | yes | 208,736 | yes | 22,453,009 | 98.1 (+2.0) | 107.6 | 60.5 / 19.6 | 87.6 / 50.2 | 27.2 / 18.0 | 88.5 / 54.1 | 78.0 / 60.5 | 33,347,204 | 19.2 / 37.9 / 75.7 |
| all | other 1258 | 17,764,710 | yes | 4,114,069 | yes | 692,572,137 | 98.8 (+2.0) | 168.3 | 35.9 / 8.2 | 78.7 / 41.0 | 27.7 / 18.9 | 80.7 / 46.8 | 73.3 / 58.9 | 184,761,857 | 13.9 / 47.8 / 74.6 |

## 4thTTlsnjFo

256 frames decoded by the model (frames 0..255, decode order), 2 of them intra frames: [0, 239]; bit depth 10, 3840x2160, 4 tiles a frame; model time 3360 s. Card counters: `recon_4thTTlsnjFo_u200-k4rb80-3bc7c9a.csv` (256 frames matched).

### 4thTTlsnjFo: key frames (2)

Transform blocks 149,763 (with a residual 85,033 = 56.8 %), samples 24,905,728 (in blocks with a residual 77.3 %); inter-intra prediction events 0.

Check against the card, frame by frame (2 of 2 frames have card counters): model transform blocks + inter-intra events 149,763 vs R_SETUP 149,763; model blocks with a residual 85,033 vs R_ITX_START 85,033; frames that differ: 0.

| size | Y blocks | Y % blk | Y % smp | Y w/ resid | C blocks | C % blk | C % smp | C w/ resid |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 26,268 | 17.5 | 1.7 | 15,877 | 13,040 | 8.7 | 0.8 | 2,801 |
| 8x8 | 21,587 | 14.4 | 5.5 | 15,163 | 18,996 | 12.7 | 4.9 | 6,926 |
| 16x16 | 11,105 | 7.4 | 11.4 | 10,409 | 13,002 | 8.7 | 13.4 | 5,899 |
| 32x32 | 8,449 | 5.6 | 34.7 | 8,283 | 1,682 | 1.1 | 6.9 | 873 |
| 64x64 | 179 | 0.1 | 2.9 | 161 | 0 | 0.0 | 0.0 | 0 |
| 4x8 | 0 | 0.0 | 0.0 | 0 | 8,708 | 5.8 | 1.1 | 2,765 |
| 8x4 | 0 | 0.0 | 0.0 | 0 | 8,428 | 5.6 | 1.1 | 2,744 |
| 8x16 | 2,135 | 1.4 | 1.1 | 2,081 | 4,764 | 3.2 | 2.4 | 2,622 |
| 16x8 | 2,242 | 1.5 | 1.2 | 2,176 | 5,252 | 3.5 | 2.7 | 2,392 |
| 16x32 | 1,828 | 1.2 | 3.8 | 1,799 | 0 | 0.0 | 0.0 | 0 |
| 32x16 | 2,098 | 1.4 | 4.3 | 2,062 | 0 | 0.0 | 0.0 | 0 |

(% blk, % smp: of all transform blocks / samples of the group, luma and chroma together; w/ resid: skip = 0 and eob > 0. Sizes absent from the table do not occur.)

Blocks with a residual, per size: transform type class and eob (spec eob: 1 = DC only), % of that size's blocks with a residual.

| size | w/ resid | DCT_DCT | ADST/flip | identity | WHT | eob 1 | 2..4 | 5..16 | 17..64 | >64 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 18,678 | 26.6 | 73.4 | 0.0 | 0.0 | 30.5 | 26.6 | 42.9 | 0.0 | 0.0 |
| 8x8 | 22,089 | 48.9 | 43.1 | 8.0 | 0.0 | 29.5 | 15.4 | 30.6 | 24.5 | 0.0 |
| 16x16 | 16,308 | 57.5 | 42.4 | 0.1 | 0.0 | 24.4 | 16.8 | 22.9 | 22.0 | 13.9 |
| 32x32 | 9,156 | 100.0 | 0.0 | 0.0 | 0.0 | 7.8 | 8.4 | 21.7 | 29.7 | 32.3 |
| 64x64 | 161 | 100.0 | 0.0 | 0.0 | 0.0 | 9.9 | 30.4 | 49.1 | 10.6 | 0.0 |
| 4x8 | 2,765 | 59.1 | 40.9 | 0.0 | 0.0 | 69.1 | 22.2 | 8.6 | 0.1 | 0.0 |
| 8x4 | 2,744 | 55.9 | 44.1 | 0.0 | 0.0 | 68.7 | 22.2 | 9.0 | 0.1 | 0.0 |
| 8x16 | 4,703 | 52.4 | 44.6 | 3.0 | 0.0 | 29.7 | 19.0 | 24.2 | 23.7 | 3.4 |
| 16x8 | 4,568 | 50.7 | 45.9 | 3.4 | 0.0 | 30.2 | 18.2 | 21.1 | 26.1 | 4.4 |
| 16x32 | 1,799 | 100.0 | 0.0 | 0.0 | 0.0 | 1.8 | 6.1 | 22.5 | 27.8 | 41.9 |
| 32x16 | 2,062 | 100.0 | 0.0 | 0.0 | 0.0 | 2.5 | 3.7 | 15.7 | 32.1 | 46.0 |
| all | 85,033 | 54.4 | 43.1 | 2.5 | 0.0 | 27.7 | 17.7 | 28.1 | 17.9 | 8.6 |

Intra prediction (one per transform block of an intra block, luma and chroma): 149,763 blocks, 24,905,728 samples. Intrabc: 0 transform blocks (copied, no intra prediction).

| size | blocks | % smp | dc | directional | smooth | paeth | filter | cfl | palette |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 39,308 | 2.5 | 14,410 | 11,718 | 6,072 | 1,158 | 5,812 | 74 | 64 |
| 8x8 | 40,583 | 10.4 | 18,264 | 9,845 | 6,432 | 1,414 | 4,256 | 324 | 48 |
| 16x16 | 24,107 | 24.8 | 11,709 | 3,894 | 5,297 | 597 | 2,426 | 170 | 14 |
| 32x32 | 10,131 | 41.7 | 5,294 | 1,378 | 2,296 | 137 | 1,026 | 0 | 0 |
| 64x64 | 179 | 2.9 | 140 | 4 | 34 | 1 | 0 | 0 | 0 |
| 4x8 | 8,708 | 1.1 | 5,812 | 540 | 1,766 | 454 | 0 | 136 | 0 |
| 8x4 | 8,428 | 1.1 | 5,294 | 552 | 2,012 | 394 | 0 | 176 | 0 |
| 8x16 | 6,899 | 3.5 | 3,065 | 1,203 | 1,725 | 257 | 521 | 128 | 0 |
| 16x8 | 7,494 | 3.9 | 3,467 | 1,209 | 1,798 | 310 | 594 | 116 | 0 |
| 16x32 | 1,828 | 3.8 | 497 | 437 | 515 | 36 | 343 | 0 | 0 |
| 32x16 | 2,098 | 4.3 | 593 | 486 | 542 | 32 | 445 | 0 | 0 |
| all, % blocks | 149,763 | | 45.8 | 20.9 | 19.0 | 3.2 | 10.3 | 0.8 | 0.1 |
| all, % samples | | | 48.7 | 16.3 | 22.0 | 2.2 | 10.4 | 0.4 | 0.0 |
| luma, % blocks | 75,891 | | 26.6 | 33.7 | 17.2 | 2.1 | 20.3 | 0.0 | 0.2 |
| luma, % samples | | | 41.1 | 19.8 | 22.0 | 1.5 | 15.6 | 0.0 | 0.0 |
| chroma, % blocks | 73,872 | | 65.5 | 7.8 | 20.9 | 4.4 | 0.0 | 1.5 | 0.0 |
| chroma, % samples | | | 64.1 | 9.2 | 21.9 | 3.5 | 0.0 | 1.3 | 0.0 |

ITX_W: estimated 10,315,917 clocks = census counts x itx2d's unit-test clocks per (size, row class, column class), 121.3 a block with a residual; the card's R_ITX_W 10,485,983 = 123.3 a block (R_ITX_START 85,033): the estimate is 98.4 % of the measured clocks, 2.00 clocks a block short.

| class | w/ resid | % of them | est. ITX_W clocks | % of est. | clocks a block |
|---|---:|---:|---:|---:|---:|
| 32x32 | 9,156 | 10.8 | 4,404,036 | 42.7 | 481.0 |
| 16x16 | 16,308 | 19.2 | 2,266,706 | 22.0 | 139.0 |
| 8x8 | 22,089 | 26.0 | 1,031,506 | 10.0 | 46.7 |
| 32x16 | 2,062 | 2.4 | 529,934 | 5.1 | 257.0 |
| 16x32 | 1,799 | 2.1 | 462,343 | 4.5 | 257.0 |
| 4x4 | 18,678 | 22.0 | 434,106 | 4.2 | 23.2 |
| 8x16 | 4,703 | 5.5 | 383,060 | 3.7 | 81.5 |
| 16x8 | 4,568 | 5.4 | 371,792 | 3.6 | 81.4 |
| 64x64 | 161 | 0.2 | 242,305 | 2.3 | 1505.0 |
| 4x8 | 2,765 | 3.3 | 95,751 | 0.9 | 34.6 |
| 8x4 | 2,744 | 3.2 | 94,378 | 0.9 | 34.4 |
| type dct | 46,280 | 54.4 | 8,069,952 | 78.2 | 174.4 |
| type adst | 36,666 | 43.1 | 2,163,401 | 21.0 | 59.0 |
| type identity | 2,087 | 2.5 | 82,564 | 0.8 | 39.6 |

| fast path | blocks | % of blocks w/ resid | % of est. ITX_W clocks |
|---|---:|---:|---:|
| (a) 4x4..8x8 | 46,276 | 54.4 | 16.1 |
| (b) both sides <= 16 | 71,855 | 84.5 | 45.3 |
| (c) DC only (eob 1), any size | 23,583 | 27.7 | 16.9 |
| (b) or (c) | 72,668 | 85.5 | 49.1 |
| (d) eob <= 16, any size | 62,535 | 73.5 | 53.8 |

IP_W (an estimate): the card's R_IP_W 8,326,529 clocks over 149,637 edge-predicted blocks (palette excluded, inter-intra 0 included); w*h/4 (four pixels a clock, rtl/ipred.sv) accounts for 6,224,512 = 74.8 %, leaving 14.0 clocks a block, taken as a fixed overhead per block. Shares by size with w*h/4 + 14.0:

| size | blocks | est. IP_W clocks | % |
|---|---:|---:|---:|
| 32x32 | 10,131 | 2,735,851 | 32.9 |
| 16x16 | 24,093 | 1,880,397 | 22.6 |
| 8x8 | 40,535 | 1,217,973 | 14.6 |
| 4x4 | 39,244 | 708,254 | 8.5 |
| 16x8 | 7,494 | 345,080 | 4.1 |
| 8x16 | 6,899 | 317,681 | 3.8 |
| 32x16 | 2,098 | 298,016 | 3.6 |
| 16x32 | 1,828 | 259,663 | 3.1 |
| 4x8 | 8,708 | 191,989 | 2.3 |
| 8x4 | 8,428 | 185,816 | 2.2 |
| 64x64 | 179 | 185,810 | 2.2 |

Prediction clocks in blocks (a) up to 8x8: 27.7 %, (b) both sides <= 16: 58.2 % (estimate). By mode class (% of est. IP_W clocks; in brackets: in blocks of 32x32 and larger): dc 48.0 (18.9), directional 17.5 (4.5), smooth 21.2 (7.9), paeth 2.4 (0.5), filter 10.4 (3.3), cfl 0.5 (0.0).

### 4thTTlsnjFo: other frames (254)

Transform blocks 7,828,767 (with a residual 2,537,550 = 32.4 %), samples 3,166,006,784 (in blocks with a residual 29.5 %); inter-intra prediction events 0.

Check against the card, frame by frame (254 of 254 frames have card counters): model transform blocks + inter-intra events 7,828,767 vs R_SETUP 7,828,767; model blocks with a residual 2,537,550 vs R_ITX_START 2,537,550; frames that differ: 0.

| size | Y blocks | Y % blk | Y % smp | Y w/ resid | C blocks | C % blk | C % smp | C w/ resid |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 254,020 | 3.2 | 0.1 | 121,381 | 271,756 | 3.5 | 0.1 | 26,229 |
| 8x8 | 597,677 | 7.6 | 1.2 | 378,187 | 798,940 | 10.2 | 1.6 | 102,835 |
| 16x16 | 1,221,456 | 15.6 | 9.9 | 811,260 | 1,683,370 | 21.5 | 13.6 | 230,394 |
| 32x32 | 734,338 | 9.4 | 23.8 | 413,721 | 432,784 | 5.5 | 14.0 | 5,321 |
| 64x64 | 197,420 | 2.5 | 25.5 | 16,002 | 0 | 0.0 | 0.0 | 0 |
| 4x8 | 0 | 0.0 | 0.0 | 0 | 128,596 | 1.6 | 0.1 | 12,665 |
| 8x4 | 0 | 0.0 | 0.0 | 0 | 133,422 | 1.7 | 0.1 | 12,944 |
| 8x16 | 47,391 | 0.6 | 0.2 | 30,161 | 449,944 | 5.7 | 1.8 | 62,184 |
| 16x8 | 50,078 | 0.6 | 0.2 | 32,186 | 472,296 | 6.0 | 1.9 | 52,757 |
| 16x32 | 171,797 | 2.2 | 2.8 | 107,056 | 0 | 0.0 | 0.0 | 0 |
| 32x16 | 183,482 | 2.3 | 3.0 | 122,267 | 0 | 0.0 | 0.0 | 0 |

(% blk, % smp: of all transform blocks / samples of the group, luma and chroma together; w/ resid: skip = 0 and eob > 0. Sizes absent from the table do not occur.)

Blocks with a residual, per size: transform type class and eob (spec eob: 1 = DC only), % of that size's blocks with a residual.

| size | w/ resid | DCT_DCT | ADST/flip | identity | WHT | eob 1 | 2..4 | 5..16 | 17..64 | >64 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 147,610 | 73.2 | 26.8 | 0.0 | 0.0 | 45.7 | 27.3 | 27.0 | 0.0 | 0.0 |
| 8x8 | 481,022 | 90.4 | 8.3 | 1.3 | 0.0 | 31.1 | 19.3 | 35.6 | 14.0 | 0.0 |
| 16x16 | 1,041,654 | 64.9 | 33.0 | 2.2 | 0.0 | 25.6 | 18.3 | 28.9 | 23.6 | 3.6 |
| 32x32 | 419,042 | 100.0 | 0.0 | 0.0 | 0.0 | 6.9 | 7.9 | 20.8 | 38.1 | 26.3 |
| 64x64 | 16,002 | 100.0 | 0.0 | 0.0 | 0.0 | 7.2 | 12.5 | 15.4 | 20.9 | 44.0 |
| 4x8 | 12,665 | 96.5 | 3.5 | 0.0 | 0.0 | 82.9 | 15.4 | 1.6 | 0.0 | 0.0 |
| 8x4 | 12,944 | 96.1 | 3.9 | 0.0 | 0.0 | 83.4 | 14.5 | 2.1 | 0.0 | 0.0 |
| 8x16 | 92,345 | 88.7 | 10.7 | 0.6 | 0.0 | 42.1 | 23.3 | 15.6 | 15.6 | 3.4 |
| 16x8 | 84,943 | 89.1 | 10.2 | 0.7 | 0.0 | 41.3 | 19.7 | 15.6 | 19.4 | 4.0 |
| 16x32 | 107,056 | 100.0 | 0.0 | 0.0 | 0.0 | 7.0 | 7.5 | 23.8 | 45.0 | 16.7 |
| 32x16 | 122,267 | 100.0 | 0.0 | 0.0 | 0.0 | 4.6 | 4.8 | 19.5 | 53.1 | 18.0 |
| all | 2,537,550 | 81.4 | 17.4 | 1.2 | 0.0 | 24.5 | 16.4 | 26.8 | 24.4 | 7.9 |

Intra prediction (one per transform block of an intra block, luma and chroma): 1,563,237 blocks, 391,812,384 samples. Intrabc: 0 transform blocks (copied, no intra prediction).

| size | blocks | % smp | dc | directional | smooth | paeth | filter | cfl | palette |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 264,206 | 1.1 | 192,118 | 50,002 | 3,970 | 4,146 | 13,960 | 10 | 0 |
| 8x8 | 347,798 | 5.7 | 288,385 | 39,862 | 6,752 | 3,461 | 9,230 | 102 | 6 |
| 16x16 | 539,969 | 35.3 | 433,241 | 59,790 | 21,533 | 5,247 | 20,006 | 150 | 2 |
| 32x32 | 161,018 | 42.1 | 98,737 | 28,316 | 15,021 | 3,378 | 15,566 | 0 | 0 |
| 64x64 | 1,657 | 1.7 | 1,436 | 44 | 73 | 104 | 0 | 0 | 0 |
| 4x8 | 13,992 | 0.1 | 12,794 | 776 | 198 | 220 | 0 | 4 | 0 |
| 8x4 | 14,530 | 0.1 | 13,422 | 832 | 170 | 100 | 0 | 6 | 0 |
| 8x16 | 68,202 | 2.2 | 52,276 | 11,018 | 1,849 | 1,553 | 1,454 | 52 | 0 |
| 16x8 | 83,263 | 2.7 | 70,569 | 8,661 | 1,210 | 1,037 | 1,750 | 36 | 0 |
| 16x32 | 30,603 | 4.0 | 11,880 | 11,519 | 1,795 | 1,024 | 4,385 | 0 | 0 |
| 32x16 | 37,999 | 5.0 | 17,695 | 12,695 | 1,982 | 526 | 5,101 | 0 | 0 |
| all, % blocks | 1,563,237 | | 76.3 | 14.3 | 3.5 | 1.3 | 4.6 | 0.0 | 0.0 |
| all, % samples | | | 69.2 | 16.0 | 6.1 | 1.7 | 6.9 | 0.0 | 0.0 |
| luma, % blocks | 645,155 | | 54.3 | 26.7 | 6.0 | 1.9 | 11.1 | 0.0 | 0.0 |
| luma, % samples | | | 58.9 | 20.6 | 8.1 | 2.0 | 10.4 | 0.0 | 0.0 |
| chroma, % blocks | 918,082 | | 91.7 | 5.6 | 1.7 | 1.0 | 0.0 | 0.0 | 0.0 |
| chroma, % samples | | | 89.8 | 6.9 | 2.2 | 1.0 | 0.0 | 0.0 | 0.0 |

ITX_W: estimated 469,373,705 clocks = census counts x itx2d's unit-test clocks per (size, row class, column class), 185.0 a block with a residual; the card's R_ITX_W 474,448,805 = 187.0 a block (R_ITX_START 2,537,550): the estimate is 98.9 % of the measured clocks, 2.00 clocks a block short.

| class | w/ resid | % of them | est. ITX_W clocks | % of est. | clocks a block |
|---|---:|---:|---:|---:|---:|
| 32x32 | 419,042 | 16.5 | 201,559,202 | 42.9 | 481.0 |
| 16x16 | 1,041,654 | 41.0 | 143,090,463 | 30.5 | 137.4 |
| 32x16 | 122,267 | 4.8 | 31,422,619 | 6.7 | 257.0 |
| 16x32 | 107,056 | 4.2 | 27,513,392 | 5.9 | 257.0 |
| 64x64 | 16,002 | 0.6 | 24,083,010 | 5.1 | 1505.0 |
| 8x8 | 481,022 | 19.0 | 22,587,024 | 4.8 | 47.0 |
| 8x16 | 92,345 | 3.6 | 7,489,537 | 1.6 | 81.1 |
| 16x8 | 84,943 | 3.3 | 6,884,439 | 1.5 | 81.0 |
| 4x4 | 147,610 | 5.8 | 3,798,862 | 0.8 | 25.7 |
| 8x4 | 12,944 | 0.5 | 477,836 | 0.1 | 36.9 |
| 4x8 | 12,665 | 0.5 | 467,321 | 0.1 | 36.9 |
| type dct | 2,065,188 | 81.4 | 414,190,780 | 88.2 | 200.6 |
| type adst | 442,388 | 17.4 | 52,887,250 | 11.3 | 119.5 |
| type identity | 29,974 | 1.2 | 2,295,675 | 0.5 | 76.6 |

| fast path | blocks | % of blocks w/ resid | % of est. ITX_W clocks |
|---|---:|---:|---:|
| (a) 4x4..8x8 | 654,241 | 25.8 | 5.8 |
| (b) both sides <= 16 | 1,873,183 | 73.8 | 39.4 |
| (c) DC only (eob 1), any size | 621,919 | 24.5 | 15.2 |
| (b) or (c) | 1,916,597 | 75.5 | 43.4 |
| (d) eob <= 16, any size | 1,716,285 | 67.6 | 51.1 |

IP_W (an estimate): the card's R_IP_W 122,842,076 clocks over 1,563,229 edge-predicted blocks (palette excluded, inter-intra 0 included); w*h/4 (four pixels a clock, rtl/ipred.sv) accounts for 97,952,872 = 79.7 %, leaving 15.9 clocks a block, taken as a fixed overhead per block. Shares by size with w*h/4 + 15.9:

| size | blocks | est. IP_W clocks | % |
|---|---:|---:|---:|
| 32x32 | 161,018 | 43,784,282 | 35.6 |
| 16x16 | 539,967 | 43,155,060 | 35.1 |
| 8x8 | 347,792 | 11,102,099 | 9.0 |
| 32x16 | 37,999 | 5,468,879 | 4.5 |
| 4x4 | 264,206 | 5,263,423 | 4.3 |
| 16x32 | 30,603 | 4,404,435 | 3.6 |
| 16x8 | 83,263 | 3,990,101 | 3.2 |
| 8x16 | 68,202 | 3,268,353 | 2.7 |
| 64x64 | 1,657 | 1,723,150 | 1.4 |
| 8x4 | 14,530 | 347,582 | 0.3 |
| 4x8 | 13,992 | 334,712 | 0.3 |

Prediction clocks in blocks (a) up to 8x8: 13.9 %, (b) both sides <= 16: 54.9 % (estimate). By mode class (% of est. IP_W clocks; in brackets: in blocks of 32x32 and larger): dc 70.6 (23.1), directional 15.7 (6.3), smooth 5.6 (3.4), paeth 1.6 (0.8), filter 6.4 (3.4), cfl 0.0 (0.0).

## SwSsKM61Bi4

251 frames decoded by the model (frames 0..250, decode order), 1 of them intra frames: [0]; bit depth 8, 3840x2160, 4 tiles a frame; model time 2331 s. Card counters: `recon_SwSsKM61Bi4_u200-k4rb80-3bc7c9a.csv` (251 frames matched).

### SwSsKM61Bi4: key frames (1)

Transform blocks 53,998 (with a residual 30,000 = 55.6 %), samples 12,442,112 (in blocks with a residual 73.7 %); inter-intra prediction events 0.

Check against the card, frame by frame (1 of 1 frames have card counters): model transform blocks + inter-intra events 53,998 vs R_SETUP 53,998; model blocks with a residual 30,000 vs R_ITX_START 30,000; frames that differ: 0.

| size | Y blocks | Y % blk | Y % smp | Y w/ resid | C blocks | C % blk | C % smp | C w/ resid |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 4,332 | 8.0 | 0.6 | 3,525 | 3,760 | 7.0 | 0.5 | 773 |
| 8x8 | 6,181 | 11.4 | 3.2 | 4,007 | 10,140 | 18.8 | 5.2 | 3,272 |
| 16x16 | 6,366 | 11.8 | 13.1 | 5,567 | 6,388 | 11.8 | 13.1 | 2,588 |
| 32x32 | 5,153 | 9.5 | 42.4 | 4,824 | 1,254 | 2.3 | 10.3 | 571 |
| 64x64 | 49 | 0.1 | 1.6 | 39 | 0 | 0.0 | 0.0 | 0 |
| 4x8 | 0 | 0.0 | 0.0 | 0 | 2,748 | 5.1 | 0.7 | 790 |
| 8x4 | 0 | 0.0 | 0.0 | 0 | 2,460 | 4.6 | 0.6 | 632 |
| 8x16 | 672 | 1.2 | 0.7 | 636 | 1,644 | 3.0 | 1.7 | 723 |
| 16x8 | 664 | 1.2 | 0.7 | 636 | 1,110 | 2.1 | 1.1 | 417 |
| 16x32 | 674 | 1.2 | 2.8 | 626 | 0 | 0.0 | 0.0 | 0 |
| 32x16 | 403 | 0.7 | 1.7 | 374 | 0 | 0.0 | 0.0 | 0 |

(% blk, % smp: of all transform blocks / samples of the group, luma and chroma together; w/ resid: skip = 0 and eob > 0. Sizes absent from the table do not occur.)

Blocks with a residual, per size: transform type class and eob (spec eob: 1 = DC only), % of that size's blocks with a residual.

| size | w/ resid | DCT_DCT | ADST/flip | identity | WHT | eob 1 | 2..4 | 5..16 | 17..64 | >64 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 4,298 | 34.4 | 65.6 | 0.0 | 0.0 | 26.1 | 12.6 | 61.3 | 0.0 | 0.0 |
| 8x8 | 7,279 | 64.2 | 33.4 | 2.4 | 0.0 | 40.5 | 14.8 | 15.5 | 29.2 | 0.0 |
| 16x16 | 8,155 | 67.8 | 32.1 | 0.0 | 0.0 | 15.4 | 22.8 | 27.7 | 23.2 | 10.9 |
| 32x32 | 5,395 | 100.0 | 0.0 | 0.0 | 0.0 | 2.6 | 11.4 | 44.8 | 31.2 | 10.0 |
| 64x64 | 39 | 100.0 | 0.0 | 0.0 | 0.0 | 0.0 | 10.3 | 76.9 | 12.8 | 0.0 |
| 4x8 | 790 | 62.7 | 37.3 | 0.0 | 0.0 | 75.3 | 20.8 | 3.8 | 0.1 | 0.0 |
| 8x4 | 632 | 68.5 | 31.5 | 0.0 | 0.0 | 76.6 | 18.0 | 5.4 | 0.0 | 0.0 |
| 8x16 | 1,359 | 63.1 | 36.5 | 0.4 | 0.0 | 30.9 | 25.8 | 21.3 | 19.1 | 2.9 |
| 16x8 | 1,053 | 59.7 | 39.5 | 0.8 | 0.0 | 21.0 | 23.9 | 20.5 | 30.0 | 4.6 |
| 16x32 | 626 | 100.0 | 0.0 | 0.0 | 0.0 | 2.2 | 7.5 | 38.0 | 35.3 | 16.9 |
| 32x16 | 374 | 100.0 | 0.0 | 0.0 | 0.0 | 1.6 | 8.8 | 45.7 | 29.7 | 14.2 |
| all | 30,000 | 68.5 | 30.9 | 0.6 | 0.0 | 24.0 | 16.8 | 31.5 | 22.1 | 5.6 |

Intra prediction (one per transform block of an intra block, luma and chroma): 53,998 blocks, 12,442,112 samples. Intrabc: 0 transform blocks (copied, no intra prediction).

| size | blocks | % smp | dc | directional | smooth | paeth | filter | cfl | palette |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 8,092 | 1.0 | 3,436 | 1,670 | 918 | 490 | 1,004 | 6 | 568 |
| 8x8 | 16,321 | 8.4 | 9,984 | 2,037 | 1,778 | 1,105 | 1,289 | 0 | 128 |
| 16x16 | 12,754 | 26.2 | 8,112 | 1,701 | 1,609 | 371 | 958 | 2 | 1 |
| 32x32 | 6,407 | 52.7 | 5,621 | 285 | 375 | 32 | 94 | 0 | 0 |
| 64x64 | 49 | 1.6 | 44 | 2 | 1 | 2 | 0 | 0 | 0 |
| 4x8 | 2,748 | 0.7 | 1,874 | 64 | 604 | 206 | 0 | 0 | 0 |
| 8x4 | 2,460 | 0.6 | 1,750 | 72 | 464 | 168 | 0 | 6 | 0 |
| 8x16 | 2,316 | 2.4 | 1,420 | 251 | 326 | 114 | 205 | 0 | 0 |
| 16x8 | 1,774 | 1.8 | 1,002 | 237 | 247 | 88 | 200 | 0 | 0 |
| 16x32 | 674 | 2.8 | 353 | 106 | 143 | 13 | 59 | 0 | 0 |
| 32x16 | 403 | 1.7 | 246 | 55 | 63 | 4 | 35 | 0 | 0 |
| all, % blocks | 53,998 | | 62.7 | 12.0 | 12.1 | 4.8 | 7.1 | 0.0 | 1.3 |
| all, % samples | | | 75.9 | 8.4 | 9.2 | 2.1 | 4.3 | 0.0 | 0.1 |
| luma, % blocks | 24,494 | | 48.3 | 19.4 | 12.2 | 1.6 | 15.7 | 0.0 | 2.8 |
| luma, % samples | | | 74.7 | 9.4 | 8.6 | 0.6 | 6.5 | 0.0 | 0.2 |
| chroma, % blocks | 29,504 | | 74.6 | 5.9 | 12.0 | 7.4 | 0.0 | 0.0 | 0.0 |
| chroma, % samples | | | 78.2 | 6.3 | 10.4 | 5.1 | 0.0 | 0.0 | 0.0 |

ITX_W: estimated 4,732,531 clocks = census counts x itx2d's unit-test clocks per (size, row class, column class), 157.8 a block with a residual; the card's R_ITX_W 4,792,531 = 159.8 a block (R_ITX_START 30,000): the estimate is 98.7 % of the measured clocks, 2.00 clocks a block short.

| class | w/ resid | % of them | est. ITX_W clocks | % of est. | clocks a block |
|---|---:|---:|---:|---:|---:|
| 32x32 | 5,395 | 18.0 | 2,594,995 | 54.8 | 481.0 |
| 16x16 | 8,155 | 27.2 | 1,129,469 | 23.9 | 138.5 |
| 8x8 | 7,279 | 24.3 | 343,446 | 7.3 | 47.2 |
| 16x32 | 626 | 2.1 | 160,882 | 3.4 | 257.0 |
| 8x16 | 1,359 | 4.5 | 111,262 | 2.4 | 81.9 |
| 4x4 | 4,298 | 14.3 | 101,838 | 2.2 | 23.7 |
| 32x16 | 374 | 1.2 | 96,118 | 2.0 | 257.0 |
| 16x8 | 1,053 | 3.5 | 86,141 | 1.8 | 81.8 |
| 64x64 | 39 | 0.1 | 58,695 | 1.2 | 1505.0 |
| 4x8 | 790 | 2.6 | 27,539 | 0.6 | 34.9 |
| 8x4 | 632 | 2.1 | 22,146 | 0.5 | 35.0 |
| type dct | 20,535 | 68.5 | 4,083,085 | 86.3 | 198.8 |
| type adst | 9,277 | 30.9 | 642,311 | 13.6 | 69.2 |
| type identity | 188 | 0.6 | 7,135 | 0.2 | 38.0 |

| fast path | blocks | % of blocks w/ resid | % of est. ITX_W clocks |
|---|---:|---:|---:|
| (a) 4x4..8x8 | 12,999 | 43.3 | 10.5 |
| (b) both sides <= 16 | 23,566 | 78.6 | 38.5 |
| (c) DC only (eob 1), any size | 7,205 | 24.0 | 10.6 |
| (b) or (c) | 23,724 | 79.1 | 40.0 |
| (d) eob <= 16, any size | 21,709 | 72.4 | 63.2 |

IP_W (an estimate): the card's R_IP_W 3,775,589 clocks over 53,301 edge-predicted blocks (palette excluded, inter-intra 0 included); w*h/4 (four pixels a clock, rtl/ipred.sv) accounts for 3,106,144 = 82.3 %, leaving 12.6 clocks a block, taken as a fixed overhead per block. Shares by size with w*h/4 + 12.6:

| size | blocks | est. IP_W clocks | % |
|---|---:|---:|---:|
| 32x32 | 6,407 | 1,720,662 | 45.6 |
| 16x16 | 12,753 | 976,366 | 25.9 |
| 8x8 | 16,193 | 462,467 | 12.2 |
| 4x4 | 7,524 | 124,595 | 3.3 |
| 8x16 | 2,316 | 103,200 | 2.7 |
| 16x32 | 674 | 94,737 | 2.5 |
| 16x8 | 1,774 | 79,049 | 2.1 |
| 32x16 | 403 | 56,646 | 1.5 |
| 4x8 | 2,748 | 56,498 | 1.5 |
| 64x64 | 49 | 50,791 | 1.3 |
| 8x4 | 2,460 | 50,577 | 1.3 |

Prediction clocks in blocks (a) up to 8x8: 18.4 %, (b) both sides <= 16: 49.1 % (estimate). By mode class (% of est. IP_W clocks; in brackets: in blocks of 32x32 and larger): dc 73.8 (41.2), directional 9.1 (2.1), smooth 9.7 (2.7), paeth 2.6 (0.3), filter 4.9 (0.7), cfl 0.0 (0.0).

### SwSsKM61Bi4: other frames (250)

Transform blocks 2,802,159 (with a residual 716,037 = 25.6 %), samples 3,128,409,600 (in blocks with a residual 10.3 %); inter-intra prediction events 0.

Check against the card, frame by frame (250 of 250 frames have card counters): model transform blocks + inter-intra events 2,802,159 vs R_SETUP 2,802,159; model blocks with a residual 716,037 vs R_ITX_START 716,037; frames that differ: 0.

| size | Y blocks | Y % blk | Y % smp | Y w/ resid | C blocks | C % blk | C % smp | C w/ resid |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 61,868 | 2.2 | 0.0 | 44,139 | 94,284 | 3.4 | 0.0 | 16,314 |
| 8x8 | 122,539 | 4.4 | 0.3 | 90,563 | 142,284 | 5.1 | 0.3 | 32,409 |
| 16x16 | 427,209 | 15.2 | 3.5 | 259,724 | 179,468 | 6.4 | 1.5 | 41,468 |
| 32x32 | 152,761 | 5.5 | 5.0 | 87,863 | 950,834 | 33.9 | 31.1 | 42,053 |
| 64x64 | 437,746 | 15.6 | 57.3 | 21,894 | 0 | 0.0 | 0.0 | 0 |
| 4x8 | 0 | 0.0 | 0.0 | 0 | 52,348 | 1.9 | 0.1 | 12,733 |
| 8x4 | 0 | 0.0 | 0.0 | 0 | 42,838 | 1.5 | 0.0 | 10,731 |
| 8x16 | 18,838 | 0.7 | 0.1 | 14,543 | 42,918 | 1.5 | 0.2 | 9,937 |
| 16x8 | 15,285 | 0.5 | 0.1 | 11,932 | 35,270 | 1.3 | 0.1 | 7,741 |
| 16x32 | 13,967 | 0.5 | 0.2 | 6,930 | 0 | 0.0 | 0.0 | 0 |
| 32x16 | 11,702 | 0.4 | 0.2 | 5,063 | 0 | 0.0 | 0.0 | 0 |

(% blk, % smp: of all transform blocks / samples of the group, luma and chroma together; w/ resid: skip = 0 and eob > 0. Sizes absent from the table do not occur.)

Blocks with a residual, per size: transform type class and eob (spec eob: 1 = DC only), % of that size's blocks with a residual.

| size | w/ resid | DCT_DCT | ADST/flip | identity | WHT | eob 1 | 2..4 | 5..16 | 17..64 | >64 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 60,453 | 90.4 | 9.6 | 0.0 | 0.0 | 41.4 | 15.9 | 42.7 | 0.0 | 0.0 |
| 8x8 | 122,972 | 92.6 | 7.0 | 0.4 | 0.0 | 30.4 | 18.2 | 24.0 | 27.4 | 0.0 |
| 16x16 | 301,192 | 86.6 | 12.9 | 0.5 | 0.0 | 51.1 | 16.6 | 19.7 | 9.0 | 3.6 |
| 32x32 | 129,916 | 100.0 | 0.0 | 0.0 | 0.0 | 19.8 | 19.1 | 38.1 | 17.9 | 5.2 |
| 64x64 | 21,894 | 100.0 | 0.0 | 0.0 | 0.0 | 8.9 | 22.2 | 37.8 | 22.0 | 9.1 |
| 4x8 | 12,733 | 93.3 | 6.7 | 0.0 | 0.0 | 88.4 | 9.8 | 1.4 | 0.4 | 0.0 |
| 8x4 | 10,731 | 93.0 | 7.0 | 0.0 | 0.0 | 88.5 | 9.6 | 1.4 | 0.5 | 0.0 |
| 8x16 | 24,480 | 91.4 | 8.4 | 0.2 | 0.0 | 29.5 | 15.3 | 18.0 | 19.6 | 17.6 |
| 16x8 | 19,673 | 88.9 | 10.6 | 0.5 | 0.0 | 26.9 | 16.1 | 18.8 | 19.1 | 19.2 |
| 16x32 | 6,930 | 100.0 | 0.0 | 0.0 | 0.0 | 3.3 | 6.2 | 24.1 | 42.2 | 24.2 |
| 32x16 | 5,063 | 100.0 | 0.0 | 0.0 | 0.0 | 3.8 | 6.6 | 27.7 | 35.0 | 26.9 |
| all | 716,037 | 91.4 | 8.2 | 0.3 | 0.0 | 38.8 | 17.0 | 25.7 | 14.3 | 4.3 |

Intra prediction (one per transform block of an intra block, luma and chroma): 305,772 blocks, 148,244,736 samples. Intrabc: 0 transform blocks (copied, no intra prediction).

| size | blocks | % smp | dc | directional | smooth | paeth | filter | cfl | palette |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 34,340 | 0.4 | 21,930 | 7,796 | 1,366 | 1,548 | 1,676 | 8 | 16 |
| 8x8 | 43,948 | 1.9 | 34,073 | 6,048 | 1,150 | 1,134 | 1,523 | 8 | 12 |
| 16x16 | 97,133 | 16.8 | 85,954 | 7,055 | 2,082 | 623 | 1,414 | 2 | 3 |
| 32x32 | 90,463 | 62.5 | 86,050 | 1,997 | 1,815 | 389 | 212 | 0 | 0 |
| 64x64 | 5,370 | 14.8 | 5,192 | 58 | 35 | 85 | 0 | 0 | 0 |
| 4x8 | 6,510 | 0.1 | 4,468 | 1,562 | 228 | 250 | 0 | 2 | 0 |
| 8x4 | 5,468 | 0.1 | 3,642 | 1,442 | 180 | 204 | 0 | 0 | 0 |
| 8x16 | 9,027 | 0.8 | 6,773 | 1,366 | 209 | 144 | 534 | 0 | 1 |
| 16x8 | 7,996 | 0.7 | 5,561 | 1,478 | 130 | 277 | 547 | 0 | 3 |
| 16x32 | 2,886 | 1.0 | 2,063 | 455 | 163 | 42 | 163 | 0 | 0 |
| 32x16 | 2,631 | 0.9 | 1,720 | 533 | 116 | 59 | 203 | 0 | 0 |
| all, % blocks | 305,772 | | 84.2 | 9.7 | 2.4 | 1.6 | 2.1 | 0.0 | 0.0 |
| all, % samples | | | 92.9 | 3.8 | 1.9 | 0.8 | 0.7 | 0.0 | 0.0 |
| luma, % blocks | 133,858 | | 82.2 | 8.6 | 3.1 | 1.4 | 4.7 | 0.0 | 0.0 |
| luma, % samples | | | 93.0 | 3.2 | 1.9 | 0.9 | 1.0 | 0.0 | 0.0 |
| chroma, % blocks | 171,914 | | 85.8 | 10.6 | 2.0 | 1.7 | 0.0 | 0.0 | 0.0 |
| chroma, % samples | | | 92.7 | 4.9 | 1.8 | 0.6 | 0.0 | 0.0 | 0.0 |

ITX_W: estimated 151,707,316 clocks = census counts x itx2d's unit-test clocks per (size, row class, column class), 211.9 a block with a residual; the card's R_ITX_W 153,139,390 = 213.9 a block (R_ITX_START 716,037): the estimate is 99.1 % of the measured clocks, 2.00 clocks a block short.

| class | w/ resid | % of them | est. ITX_W clocks | % of est. | clocks a block |
|---|---:|---:|---:|---:|---:|
| 32x32 | 129,916 | 18.1 | 62,489,190 | 41.2 | 481.0 |
| 16x16 | 301,192 | 42.1 | 41,352,445 | 27.3 | 137.3 |
| 64x64 | 21,894 | 3.1 | 32,950,470 | 21.7 | 1505.0 |
| 8x8 | 122,972 | 17.2 | 5,784,234 | 3.8 | 47.0 |
| 8x16 | 24,480 | 3.4 | 1,986,191 | 1.3 | 81.1 |
| 16x32 | 6,930 | 1.0 | 1,781,010 | 1.2 | 257.0 |
| 4x4 | 60,453 | 8.4 | 1,604,227 | 1.1 | 26.5 |
| 16x8 | 19,673 | 2.7 | 1,595,676 | 1.1 | 81.1 |
| 32x16 | 5,063 | 0.7 | 1,301,191 | 0.9 | 257.0 |
| 4x8 | 12,733 | 1.8 | 467,628 | 0.3 | 36.7 |
| 8x4 | 10,731 | 1.5 | 395,054 | 0.3 | 36.8 |
| type dct | 654,756 | 91.4 | 145,106,974 | 95.6 | 221.6 |
| type adst | 59,061 | 8.2 | 6,439,421 | 4.2 | 109.0 |
| type identity | 2,220 | 0.3 | 160,921 | 0.1 | 72.5 |

| fast path | blocks | % of blocks w/ resid | % of est. ITX_W clocks |
|---|---:|---:|---:|
| (a) 4x4..8x8 | 206,889 | 28.9 | 5.4 |
| (b) both sides <= 16 | 552,234 | 77.1 | 35.1 |
| (c) DC only (eob 1), any size | 277,684 | 38.8 | 26.8 |
| (b) or (c) | 580,264 | 81.0 | 45.2 |
| (d) eob <= 16, any size | 583,064 | 81.4 | 77.1 |

IP_W (an estimate): the card's R_IP_W 40,857,712 clocks over 305,737 edge-predicted blocks (palette excluded, inter-intra 0 included); w*h/4 (four pixels a clock, rtl/ipred.sv) accounts for 37,060,608 = 90.7 %, leaving 12.4 clocks a block, taken as a fixed overhead per block. Shares by size with w*h/4 + 12.4:

| size | blocks | est. IP_W clocks | % |
|---|---:|---:|---:|
| 32x32 | 90,463 | 24,282,034 | 59.4 |
| 16x16 | 97,130 | 7,422,627 | 18.2 |
| 64x64 | 5,370 | 5,565,573 | 13.6 |
| 8x8 | 43,936 | 1,248,640 | 3.1 |
| 4x4 | 34,324 | 563,583 | 1.4 |
| 16x32 | 2,886 | 405,251 | 1.0 |
| 8x16 | 9,026 | 400,931 | 1.0 |
| 32x16 | 2,631 | 369,444 | 0.9 |
| 16x8 | 7,993 | 355,045 | 0.9 |
| 4x8 | 6,510 | 132,931 | 0.3 |
| 8x4 | 5,468 | 111,654 | 0.3 |

Prediction clocks in blocks (a) up to 8x8: 5.0 %, (b) both sides <= 16: 25.1 % (estimate). By mode class (% of est. IP_W clocks; in brackets: in blocks of 32x32 and larger): dc 92.1 (69.7), directional 4.3 (1.5), smooth 2.0 (1.3), paeth 0.8 (0.5), filter 0.8 (0.1), cfl 0.0 (0.0).

## G6aI1-vYHxM

248 frames decoded by the model (frames 0..247, decode order), 2 of them intra frames: [0, 217]; bit depth 8, 3840x2160, 4 tiles a frame; model time 2078 s. Card counters: `recon_G6aI1-vYHxM_u200-k4rb80-3bc7c9a.csv` (248 frames matched).

### G6aI1-vYHxM: key frames (2)

Transform blocks 164,012 (with a residual 68,915 = 42.0 %), samples 24,883,200 (in blocks with a residual 42.3 %); inter-intra prediction events 0.

Check against the card, frame by frame (2 of 2 frames have card counters): model transform blocks + inter-intra events 164,012 vs R_SETUP 164,012; model blocks with a residual 68,915 vs R_ITX_START 68,915; frames that differ: 0.

| size | Y blocks | Y % blk | Y % smp | Y w/ resid | C blocks | C % blk | C % smp | C w/ resid |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 22,448 | 13.7 | 1.4 | 16,614 | 5,512 | 3.4 | 0.4 | 3,480 |
| 8x8 | 50,026 | 30.5 | 12.9 | 8,378 | 24,606 | 15.0 | 6.3 | 8,257 |
| 16x16 | 13,364 | 8.1 | 13.7 | 10,597 | 11,158 | 6.8 | 11.5 | 2,298 |
| 32x32 | 4,917 | 3.0 | 20.2 | 2,716 | 2,024 | 1.2 | 8.3 | 491 |
| 64x64 | 553 | 0.3 | 9.1 | 24 | 0 | 0.0 | 0.0 | 0 |
| 4x8 | 0 | 0.0 | 0.0 | 0 | 6,112 | 3.7 | 0.8 | 3,196 |
| 8x4 | 0 | 0.0 | 0.0 | 0 | 6,656 | 4.1 | 0.9 | 3,954 |
| 8x16 | 1,252 | 0.8 | 0.6 | 1,136 | 5,436 | 3.3 | 2.8 | 2,253 |
| 16x8 | 1,445 | 0.9 | 0.7 | 1,359 | 4,672 | 2.8 | 2.4 | 1,364 |
| 16x32 | 1,946 | 1.2 | 4.0 | 1,485 | 0 | 0.0 | 0.0 | 0 |
| 32x16 | 1,885 | 1.1 | 3.9 | 1,313 | 0 | 0.0 | 0.0 | 0 |

(% blk, % smp: of all transform blocks / samples of the group, luma and chroma together; w/ resid: skip = 0 and eob > 0. Sizes absent from the table do not occur.)

Blocks with a residual, per size: transform type class and eob (spec eob: 1 = DC only), % of that size's blocks with a residual.

| size | w/ resid | DCT_DCT | ADST/flip | identity | WHT | eob 1 | 2..4 | 5..16 | 17..64 | >64 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 20,094 | 31.0 | 69.0 | 0.0 | 0.0 | 16.4 | 20.6 | 63.0 | 0.0 | 0.0 |
| 8x8 | 16,635 | 64.2 | 29.9 | 5.9 | 0.0 | 39.0 | 16.4 | 23.0 | 21.7 | 0.0 |
| 16x16 | 12,895 | 66.3 | 33.7 | 0.0 | 0.0 | 22.2 | 14.6 | 24.3 | 33.5 | 5.4 |
| 32x32 | 3,207 | 100.0 | 0.0 | 0.0 | 0.0 | 15.4 | 6.6 | 32.7 | 25.4 | 19.9 |
| 64x64 | 24 | 100.0 | 0.0 | 0.0 | 0.0 | 41.7 | 4.2 | 41.7 | 12.5 | 0.0 |
| 4x8 | 3,196 | 57.7 | 42.3 | 0.0 | 0.0 | 46.7 | 14.9 | 22.7 | 15.7 | 0.0 |
| 8x4 | 3,954 | 55.5 | 44.5 | 0.0 | 0.0 | 42.6 | 24.7 | 25.0 | 7.7 | 0.0 |
| 8x16 | 3,389 | 68.7 | 27.5 | 3.8 | 0.0 | 37.3 | 22.7 | 21.7 | 15.8 | 2.5 |
| 16x8 | 2,723 | 56.2 | 35.3 | 8.5 | 0.0 | 29.9 | 20.5 | 21.4 | 22.7 | 5.4 |
| 16x32 | 1,485 | 100.0 | 0.0 | 0.0 | 0.0 | 12.4 | 9.8 | 21.8 | 41.1 | 14.9 |
| 32x16 | 1,313 | 100.0 | 0.0 | 0.0 | 0.0 | 16.8 | 10.0 | 27.6 | 28.6 | 17.1 |
| all | 68,915 | 57.1 | 40.9 | 2.0 | 0.0 | 27.3 | 17.4 | 35.4 | 17.0 | 2.9 |

Intra prediction (one per transform block of an intra block, luma and chroma): 164,012 blocks, 24,883,200 samples. Intrabc: 0 transform blocks (copied, no intra prediction).

| size | blocks | % smp | dc | directional | smooth | paeth | filter | cfl | palette |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 27,960 | 1.8 | 6,170 | 9,038 | 2,102 | 3,244 | 6,968 | 350 | 88 |
| 8x8 | 74,632 | 19.2 | 45,519 | 11,978 | 2,742 | 10,435 | 3,750 | 192 | 16 |
| 16x16 | 24,522 | 25.2 | 17,100 | 2,769 | 1,716 | 1,838 | 1,053 | 40 | 6 |
| 32x32 | 6,941 | 28.6 | 5,583 | 702 | 188 | 306 | 162 | 0 | 0 |
| 64x64 | 553 | 9.1 | 545 | 6 | 1 | 1 | 0 | 0 | 0 |
| 4x8 | 6,112 | 0.8 | 3,472 | 640 | 704 | 1,006 | 0 | 290 | 0 |
| 8x4 | 6,656 | 0.9 | 3,436 | 1,038 | 766 | 992 | 0 | 424 | 0 |
| 8x16 | 6,688 | 3.4 | 4,640 | 683 | 520 | 606 | 201 | 38 | 0 |
| 16x8 | 6,117 | 3.1 | 3,805 | 806 | 550 | 682 | 254 | 20 | 0 |
| 16x32 | 1,946 | 4.0 | 1,337 | 225 | 154 | 86 | 144 | 0 | 0 |
| 32x16 | 1,885 | 3.9 | 1,230 | 243 | 109 | 123 | 180 | 0 | 0 |
| all, % blocks | 164,012 | | 56.6 | 17.1 | 5.8 | 11.8 | 7.8 | 0.8 | 0.1 |
| all, % samples | | | 72.2 | 11.4 | 4.7 | 7.4 | 4.1 | 0.2 | 0.0 |
| luma, % blocks | 97,836 | | 49.3 | 22.0 | 4.7 | 10.9 | 13.0 | 0.0 | 0.1 |
| luma, % samples | | | 71.1 | 12.6 | 4.1 | 6.2 | 6.1 | 0.0 | 0.0 |
| chroma, % blocks | 66,176 | | 67.4 | 10.0 | 7.5 | 13.1 | 0.0 | 2.0 | 0.0 |
| chroma, % samples | | | 74.3 | 9.2 | 5.9 | 9.9 | 0.0 | 0.7 | 0.0 |

ITX_W: estimated 6,078,068 clocks = census counts x itx2d's unit-test clocks per (size, row class, column class), 88.2 a block with a residual; the card's R_ITX_W 6,215,898 = 90.2 a block (R_ITX_START 68,915): the estimate is 97.8 % of the measured clocks, 2.00 clocks a block short.

| class | w/ resid | % of them | est. ITX_W clocks | % of est. | clocks a block |
|---|---:|---:|---:|---:|---:|
| 16x16 | 12,895 | 18.7 | 1,786,565 | 29.4 | 138.5 |
| 32x32 | 3,207 | 4.7 | 1,542,567 | 25.4 | 481.0 |
| 8x8 | 16,635 | 24.1 | 778,565 | 12.8 | 46.8 |
| 4x4 | 20,094 | 29.2 | 474,282 | 7.8 | 23.6 |
| 16x32 | 1,485 | 2.2 | 381,645 | 6.3 | 257.0 |
| 32x16 | 1,313 | 1.9 | 337,441 | 5.6 | 257.0 |
| 8x16 | 3,389 | 4.9 | 274,156 | 4.5 | 80.9 |
| 16x8 | 2,723 | 4.0 | 217,304 | 3.6 | 79.8 |
| 8x4 | 3,954 | 5.7 | 140,073 | 2.3 | 35.4 |
| 4x8 | 3,196 | 4.6 | 109,350 | 1.8 | 34.2 |
| 64x64 | 24 | 0.0 | 36,120 | 0.6 | 1505.0 |
| type dct | 39,372 | 57.1 | 4,599,990 | 75.7 | 116.8 |
| type adst | 28,198 | 40.9 | 1,421,119 | 23.4 | 50.4 |
| type identity | 1,345 | 2.0 | 56,959 | 0.9 | 42.3 |

| fast path | blocks | % of blocks w/ resid | % of est. ITX_W clocks |
|---|---:|---:|---:|
| (a) 4x4..8x8 | 43,879 | 63.7 | 24.7 |
| (b) both sides <= 16 | 62,886 | 91.3 | 62.2 |
| (c) DC only (eob 1), any size | 18,793 | 27.3 | 23.3 |
| (b) or (c) | 63,795 | 92.6 | 68.1 |
| (d) eob <= 16, any size | 55,209 | 80.1 | 65.9 |

IP_W (an estimate): the card's R_IP_W 7,838,077 clocks over 163,902 edge-predicted blocks (palette excluded, inter-intra 0 included); w*h/4 (four pixels a clock, rtl/ipred.sv) accounts for 6,219,808 = 79.4 %, leaving 9.9 clocks a block, taken as a fixed overhead per block. Shares by size with w*h/4 + 9.9:

| size | blocks | est. IP_W clocks | % |
|---|---:|---:|---:|
| 8x8 | 74,616 | 1,930,569 | 24.6 |
| 32x32 | 6,941 | 1,845,427 | 23.5 |
| 16x16 | 24,516 | 1,811,080 | 23.1 |
| 64x64 | 553 | 571,732 | 7.3 |
| 4x4 | 27,872 | 386,679 | 4.9 |
| 8x16 | 6,688 | 280,049 | 3.6 |
| 16x32 | 1,946 | 268,302 | 3.4 |
| 32x16 | 1,885 | 259,891 | 3.3 |
| 16x8 | 6,117 | 256,140 | 3.3 |
| 8x4 | 6,656 | 118,965 | 1.5 |
| 4x8 | 6,112 | 109,242 | 1.4 |

Prediction clocks in blocks (a) up to 8x8: 32.5 %, (b) both sides <= 16: 62.4 % (estimate). By mode class (% of est. IP_W clocks; in brackets: in blocks of 32x32 and larger): dc 69.0 (26.1), directional 12.6 (2.5), smooth 4.9 (0.7), paeth 8.3 (1.1), filter 4.8 (0.5), cfl 0.4 (0.0).

### G6aI1-vYHxM: other frames (246)

Transform blocks 1,784,144 (with a residual 127,738 = 7.2 %), samples 3,083,266,560 (in blocks with a residual 0.7 %); inter-intra prediction events 0.

Check against the card, frame by frame (246 of 246 frames have card counters): model transform blocks + inter-intra events 1,784,144 vs R_SETUP 1,784,144; model blocks with a residual 127,738 vs R_ITX_START 127,738; frames that differ: 0.

| size | Y blocks | Y % blk | Y % smp | Y w/ resid | C blocks | C % blk | C % smp | C w/ resid |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 50,768 | 2.8 | 0.0 | 35,660 | 27,220 | 1.5 | 0.0 | 7,621 |
| 8x8 | 41,244 | 2.3 | 0.1 | 27,636 | 27,844 | 1.6 | 0.1 | 6,854 |
| 16x16 | 38,016 | 2.1 | 0.3 | 19,184 | 28,702 | 1.6 | 0.2 | 2,861 |
| 32x32 | 17,631 | 1.0 | 0.6 | 2,458 | 991,036 | 55.5 | 32.9 | 2,078 |
| 64x64 | 492,997 | 27.6 | 65.5 | 1,053 | 0 | 0.0 | 0.0 | 0 |
| 4x8 | 0 | 0.0 | 0.0 | 0 | 17,828 | 1.0 | 0.0 | 4,606 |
| 8x4 | 0 | 0.0 | 0.0 | 0 | 15,514 | 0.9 | 0.0 | 5,705 |
| 8x16 | 5,483 | 0.3 | 0.0 | 3,116 | 8,934 | 0.5 | 0.0 | 1,691 |
| 16x8 | 4,749 | 0.3 | 0.0 | 3,006 | 9,054 | 0.5 | 0.0 | 1,905 |
| 16x32 | 3,324 | 0.2 | 0.1 | 960 | 0 | 0.0 | 0.0 | 0 |
| 32x16 | 3,800 | 0.2 | 0.1 | 1,344 | 0 | 0.0 | 0.0 | 0 |

(% blk, % smp: of all transform blocks / samples of the group, luma and chroma together; w/ resid: skip = 0 and eob > 0. Sizes absent from the table do not occur.)

Blocks with a residual, per size: transform type class and eob (spec eob: 1 = DC only), % of that size's blocks with a residual.

| size | w/ resid | DCT_DCT | ADST/flip | identity | WHT | eob 1 | 2..4 | 5..16 | 17..64 | >64 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 43,281 | 90.8 | 9.2 | 0.0 | 0.0 | 21.3 | 20.0 | 58.7 | 0.0 | 0.0 |
| 8x8 | 34,490 | 93.3 | 4.2 | 2.4 | 0.0 | 21.4 | 14.6 | 33.1 | 30.8 | 0.0 |
| 16x16 | 22,045 | 79.0 | 10.0 | 11.0 | 0.0 | 26.5 | 26.4 | 26.0 | 15.2 | 6.0 |
| 32x32 | 4,536 | 99.9 | 0.0 | 0.1 | 0.0 | 23.5 | 8.6 | 29.2 | 12.4 | 26.3 |
| 64x64 | 1,053 | 100.0 | 0.0 | 0.0 | 0.0 | 29.7 | 7.1 | 45.0 | 6.6 | 11.5 |
| 4x8 | 4,606 | 94.4 | 5.6 | 0.0 | 0.0 | 55.1 | 20.2 | 18.8 | 5.9 | 0.0 |
| 8x4 | 5,705 | 93.4 | 6.6 | 0.0 | 0.0 | 45.7 | 26.8 | 23.6 | 3.9 | 0.0 |
| 8x16 | 4,807 | 89.1 | 8.5 | 2.4 | 0.0 | 28.1 | 10.7 | 16.8 | 32.3 | 12.0 |
| 16x8 | 4,911 | 85.0 | 11.5 | 3.6 | 0.0 | 27.2 | 14.7 | 18.9 | 29.6 | 9.6 |
| 16x32 | 960 | 100.0 | 0.0 | 0.0 | 0.0 | 19.7 | 10.5 | 15.3 | 25.9 | 28.5 |
| 32x16 | 1,344 | 100.0 | 0.0 | 0.0 | 0.0 | 14.5 | 8.1 | 17.3 | 28.3 | 31.7 |
| all | 127,738 | 90.0 | 7.2 | 2.8 | 0.0 | 25.1 | 18.7 | 38.1 | 14.7 | 3.4 |

Intra prediction (one per transform block of an intra block, luma and chroma): 39,630 blocks, 12,420,000 samples. Intrabc: 0 transform blocks (copied, no intra prediction).

| size | blocks | % smp | dc | directional | smooth | paeth | filter | cfl | palette |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 9,562 | 1.2 | 3,666 | 2,980 | 554 | 568 | 1,328 | 238 | 228 |
| 8x8 | 6,982 | 3.6 | 4,240 | 1,716 | 133 | 355 | 402 | 48 | 88 |
| 16x16 | 6,620 | 13.6 | 5,150 | 1,198 | 74 | 127 | 50 | 4 | 17 |
| 32x32 | 4,841 | 39.9 | 3,052 | 1,416 | 44 | 319 | 10 | 0 | 0 |
| 64x64 | 783 | 25.8 | 407 | 328 | 1 | 47 | 0 | 0 | 0 |
| 4x8 | 1,368 | 0.4 | 814 | 366 | 72 | 72 | 0 | 44 | 0 |
| 8x4 | 1,460 | 0.4 | 806 | 470 | 42 | 120 | 0 | 22 | 0 |
| 8x16 | 2,378 | 2.5 | 1,582 | 597 | 41 | 66 | 85 | 2 | 5 |
| 16x8 | 3,436 | 3.5 | 2,099 | 978 | 28 | 237 | 80 | 12 | 2 |
| 16x32 | 847 | 3.5 | 611 | 188 | 18 | 20 | 10 | 0 | 0 |
| 32x16 | 1,353 | 5.6 | 768 | 528 | 16 | 30 | 11 | 0 | 0 |
| all, % blocks | 39,630 | | 58.5 | 27.2 | 2.6 | 4.9 | 5.0 | 0.9 | 0.9 |
| all, % samples | | | 61.8 | 31.0 | 0.9 | 5.3 | 0.8 | 0.1 | 0.1 |
| luma, % blocks | 18,676 | | 52.3 | 27.8 | 2.8 | 4.7 | 10.6 | 0.0 | 1.8 |
| luma, % samples | | | 61.3 | 30.9 | 0.8 | 5.6 | 1.2 | 0.0 | 0.2 |
| chroma, % blocks | 20,954 | | 64.1 | 26.6 | 2.4 | 5.1 | 0.0 | 1.8 | 0.0 |
| chroma, % samples | | | 62.7 | 31.2 | 1.2 | 4.6 | 0.0 | 0.3 | 0.0 |

ITX_W: estimated 11,194,142 clocks = census counts x itx2d's unit-test clocks per (size, row class, column class), 87.6 a block with a residual; the card's R_ITX_W 11,449,618 = 89.6 a block (R_ITX_START 127,738): the estimate is 97.8 % of the measured clocks, 2.00 clocks a block short.

| class | w/ resid | % of them | est. ITX_W clocks | % of est. | clocks a block |
|---|---:|---:|---:|---:|---:|
| 16x16 | 22,045 | 17.3 | 2,910,847 | 26.0 | 132.0 |
| 32x32 | 4,536 | 3.6 | 2,180,598 | 19.5 | 480.7 |
| 8x8 | 34,490 | 27.0 | 1,614,041 | 14.4 | 46.8 |
| 64x64 | 1,053 | 0.8 | 1,584,765 | 14.2 | 1505.0 |
| 4x4 | 43,281 | 33.9 | 1,150,027 | 10.3 | 26.6 |
| 16x8 | 4,911 | 3.8 | 394,721 | 3.5 | 80.4 |
| 8x16 | 4,807 | 3.8 | 387,531 | 3.5 | 80.6 |
| 32x16 | 1,344 | 1.1 | 345,408 | 3.1 | 257.0 |
| 16x32 | 960 | 0.8 | 246,720 | 2.2 | 257.0 |
| 8x4 | 5,705 | 4.5 | 209,979 | 1.9 | 36.8 |
| 4x8 | 4,606 | 3.6 | 169,505 | 1.5 | 36.8 |
| type dct | 114,927 | 90.0 | 10,360,121 | 92.5 | 90.1 |
| type adst | 9,252 | 7.2 | 572,614 | 5.1 | 61.9 |
| type identity | 3,559 | 2.8 | 261,407 | 2.3 | 73.4 |

| fast path | blocks | % of blocks w/ resid | % of est. ITX_W clocks |
|---|---:|---:|---:|
| (a) 4x4..8x8 | 88,082 | 69.0 | 28.1 |
| (b) both sides <= 16 | 119,845 | 93.8 | 61.1 |
| (c) DC only (eob 1), any size | 32,045 | 25.1 | 25.8 |
| (b) or (c) | 121,608 | 95.2 | 70.7 |
| (d) eob <= 16, any size | 104,621 | 81.9 | 73.9 |

IP_W (an estimate): the card's R_IP_W 3,508,699 clocks over 39,290 edge-predicted blocks (palette excluded, inter-intra 0 included); w*h/4 (four pixels a clock, rtl/ipred.sv) accounts for 3,101,368 = 88.4 %, leaving 10.4 clocks a block, taken as a fixed overhead per block. Shares by size with w*h/4 + 10.4:

| size | blocks | est. IP_W clocks | % |
|---|---:|---:|---:|
| 32x32 | 4,841 | 1,289,484 | 36.8 |
| 64x64 | 783 | 809,910 | 23.1 |
| 16x16 | 6,603 | 491,047 | 14.0 |
| 32x16 | 1,353 | 187,211 | 5.3 |
| 8x8 | 6,894 | 181,776 | 5.2 |
| 16x8 | 3,434 | 145,489 | 4.1 |
| 4x4 | 9,334 | 134,104 | 3.8 |
| 16x32 | 847 | 117,197 | 3.3 |
| 8x16 | 2,373 | 100,538 | 2.9 |
| 8x4 | 1,460 | 26,816 | 0.8 |
| 4x8 | 1,368 | 25,126 | 0.7 |

Prediction clocks in blocks (a) up to 8x8: 10.5 %, (b) both sides <= 16: 31.5 % (estimate). By mode class (% of est. IP_W clocks; in brackets: in blocks of 32x32 and larger): dc 61.5 (35.2), directional 30.6 (20.4), smooth 1.1 (0.4), paeth 5.2 (3.8), filter 1.3 (0.1), cfl 0.2 (0.0).

## UEQSkaqrMZA

257 frames decoded by the model (frames 0..256, decode order), 3 of them intra frames: [0, 32, 80]; bit depth 10, 3840x2160, 4 tiles a frame; model time 2047 s. Card counters: `recon_UEQSkaqrMZA_u200-k4rb80-3bc7c9a.csv` (257 frames matched).

### UEQSkaqrMZA: key frames (3)

Transform blocks 63,210 (with a residual 24,770 = 39.2 %), samples 37,601,280 (in blocks with a residual 2.7 %); inter-intra prediction events 0.

Check against the card, frame by frame (3 of 3 frames have card counters): model transform blocks + inter-intra events 63,210 vs R_SETUP 63,210; model blocks with a residual 24,770 vs R_ITX_START 24,770; frames that differ: 0.

| size | Y blocks | Y % blk | Y % smp | Y w/ resid | C blocks | C % blk | C % smp | C w/ resid |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 17,512 | 27.7 | 0.7 | 11,355 | 11,304 | 17.9 | 0.5 | 6,394 |
| 8x8 | 7,664 | 12.1 | 1.3 | 2,728 | 2,520 | 4.0 | 0.4 | 716 |
| 16x16 | 780 | 1.2 | 0.5 | 370 | 642 | 1.0 | 0.4 | 119 |
| 32x32 | 257 | 0.4 | 0.7 | 107 | 11,548 | 18.3 | 31.4 | 8 |
| 64x64 | 5,769 | 9.1 | 62.8 | 6 | 0 | 0.0 | 0.0 | 0 |
| 4x8 | 0 | 0.0 | 0.0 | 0 | 2,808 | 4.4 | 0.2 | 1,538 |
| 8x4 | 0 | 0.0 | 0.0 | 0 | 820 | 1.3 | 0.1 | 482 |
| 8x16 | 550 | 0.9 | 0.2 | 403 | 432 | 0.7 | 0.1 | 138 |
| 16x8 | 137 | 0.2 | 0.0 | 106 | 240 | 0.4 | 0.1 | 118 |
| 16x32 | 149 | 0.2 | 0.2 | 112 | 0 | 0.0 | 0.0 | 0 |
| 32x16 | 78 | 0.1 | 0.1 | 70 | 0 | 0.0 | 0.0 | 0 |

(% blk, % smp: of all transform blocks / samples of the group, luma and chroma together; w/ resid: skip = 0 and eob > 0. Sizes absent from the table do not occur.)

Blocks with a residual, per size: transform type class and eob (spec eob: 1 = DC only), % of that size's blocks with a residual.

| size | w/ resid | DCT_DCT | ADST/flip | identity | WHT | eob 1 | 2..4 | 5..16 | 17..64 | >64 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 17,749 | 42.8 | 57.2 | 0.0 | 0.0 | 24.8 | 17.6 | 57.6 | 0.0 | 0.0 |
| 8x8 | 3,444 | 64.4 | 19.5 | 16.2 | 0.0 | 45.4 | 14.2 | 14.8 | 25.5 | 0.0 |
| 16x16 | 489 | 75.5 | 24.1 | 0.4 | 0.0 | 37.4 | 17.2 | 28.8 | 9.6 | 7.0 |
| 32x32 | 115 | 100.0 | 0.0 | 0.0 | 0.0 | 41.7 | 8.7 | 15.7 | 25.2 | 8.7 |
| 64x64 | 6 | 100.0 | 0.0 | 0.0 | 0.0 | 50.0 | 16.7 | 0.0 | 16.7 | 16.7 |
| 4x8 | 1,538 | 73.3 | 26.7 | 0.0 | 0.0 | 39.1 | 22.6 | 28.9 | 9.5 | 0.0 |
| 8x4 | 482 | 67.2 | 32.8 | 0.0 | 0.0 | 28.0 | 23.9 | 31.3 | 16.8 | 0.0 |
| 8x16 | 541 | 68.6 | 22.2 | 9.2 | 0.0 | 33.5 | 20.5 | 28.7 | 11.8 | 5.5 |
| 16x8 | 224 | 50.9 | 30.4 | 18.8 | 0.0 | 28.1 | 18.8 | 33.9 | 16.5 | 2.7 |
| 16x32 | 112 | 100.0 | 0.0 | 0.0 | 0.0 | 25.9 | 24.1 | 12.5 | 20.5 | 17.0 |
| 32x16 | 70 | 100.0 | 0.0 | 0.0 | 0.0 | 7.1 | 15.7 | 21.4 | 22.9 | 32.9 |
| all | 24,770 | 50.2 | 47.2 | 2.6 | 0.0 | 29.1 | 17.6 | 47.5 | 5.3 | 0.5 |

Intra prediction (one per transform block of an intra block, luma and chroma): 63,210 blocks, 37,601,280 samples. Intrabc: 0 transform blocks (copied, no intra prediction).

| size | blocks | % smp | dc | directional | smooth | paeth | filter | cfl | palette |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 28,816 | 1.2 | 14,504 | 6,880 | 3,528 | 1,576 | 2,116 | 212 | 0 |
| 8x8 | 10,184 | 1.7 | 8,088 | 1,078 | 330 | 549 | 121 | 18 | 0 |
| 16x16 | 1,422 | 1.0 | 1,129 | 123 | 34 | 118 | 16 | 2 | 0 |
| 32x32 | 11,805 | 32.1 | 11,772 | 10 | 0 | 23 | 0 | 0 | 0 |
| 64x64 | 5,769 | 62.8 | 5,769 | 0 | 0 | 0 | 0 | 0 | 0 |
| 4x8 | 2,808 | 0.2 | 2,150 | 108 | 334 | 172 | 0 | 44 | 0 |
| 8x4 | 820 | 0.1 | 546 | 64 | 86 | 92 | 0 | 32 | 0 |
| 8x16 | 982 | 0.3 | 763 | 73 | 44 | 81 | 13 | 8 | 0 |
| 16x8 | 377 | 0.1 | 221 | 61 | 15 | 70 | 6 | 4 | 0 |
| 16x32 | 149 | 0.2 | 113 | 17 | 4 | 12 | 3 | 0 | 0 |
| 32x16 | 78 | 0.1 | 34 | 20 | 2 | 17 | 5 | 0 | 0 |
| all, % blocks | 63,210 | | 71.3 | 13.3 | 6.9 | 4.3 | 3.6 | 0.5 | 0.0 |
| all, % samples | | | 98.4 | 0.7 | 0.3 | 0.4 | 0.1 | 0.0 | 0.0 |
| luma, % blocks | 32,896 | | 56.4 | 24.3 | 8.1 | 4.3 | 6.9 | 0.0 | 0.0 |
| luma, % samples | | | 98.2 | 0.9 | 0.3 | 0.4 | 0.2 | 0.0 | 0.0 |
| chroma, % blocks | 30,314 | | 87.6 | 1.5 | 5.7 | 4.2 | 0.0 | 1.1 | 0.0 |
| chroma, % samples | | | 98.9 | 0.2 | 0.3 | 0.5 | 0.0 | 0.1 | 0.0 |

ITX_W: estimated 895,668 clocks = census counts x itx2d's unit-test clocks per (size, row class, column class), 36.2 a block with a residual; the card's R_ITX_W 945,208 = 38.2 a block (R_ITX_START 24,770): the estimate is 94.8 % of the measured clocks, 2.00 clocks a block short.

| class | w/ resid | % of them | est. ITX_W clocks | % of est. | clocks a block |
|---|---:|---:|---:|---:|---:|
| 4x4 | 17,749 | 71.7 | 428,775 | 47.9 | 24.2 |
| 8x8 | 3,444 | 13.9 | 156,475 | 17.5 | 45.4 |
| 16x16 | 489 | 2.0 | 67,357 | 7.5 | 137.7 |
| 32x32 | 115 | 0.5 | 55,315 | 6.2 | 481.0 |
| 4x8 | 1,538 | 6.2 | 54,874 | 6.1 | 35.7 |
| 8x16 | 541 | 2.2 | 42,831 | 4.8 | 79.2 |
| 16x32 | 112 | 0.5 | 28,784 | 3.2 | 257.0 |
| 32x16 | 70 | 0.3 | 17,990 | 2.0 | 257.0 |
| 16x8 | 224 | 0.9 | 17,275 | 1.9 | 77.1 |
| 8x4 | 482 | 1.9 | 16,962 | 1.9 | 35.2 |
| 64x64 | 6 | 0.0 | 9,030 | 1.0 | 1505.0 |
| type dct | 12,430 | 50.2 | 564,188 | 63.0 | 45.4 |
| type adst | 11,689 | 47.2 | 306,342 | 34.2 | 26.2 |
| type identity | 651 | 2.6 | 25,138 | 2.8 | 38.6 |

| fast path | blocks | % of blocks w/ resid | % of est. ITX_W clocks |
|---|---:|---:|---:|
| (a) 4x4..8x8 | 23,213 | 93.7 | 73.4 |
| (b) both sides <= 16 | 24,467 | 98.8 | 87.6 |
| (c) DC only (eob 1), any size | 7,210 | 29.1 | 32.9 |
| (b) or (c) | 24,552 | 99.1 | 91.7 |
| (d) eob <= 16, any size | 23,324 | 94.2 | 87.7 |

IP_W (an estimate): the card's R_IP_W 10,167,590 clocks over 63,210 edge-predicted blocks (palette excluded, inter-intra 0 included); w*h/4 (four pixels a clock, rtl/ipred.sv) accounts for 9,400,320 = 92.5 %, leaving 12.1 clocks a block, taken as a fixed overhead per block. Shares by size with w*h/4 + 12.1:

| size | blocks | est. IP_W clocks | % |
|---|---:|---:|---:|
| 64x64 | 5,769 | 5,977,483 | 58.8 |
| 32x32 | 11,805 | 3,165,374 | 31.1 |
| 4x4 | 28,816 | 465,045 | 4.6 |
| 8x8 | 10,184 | 286,562 | 2.8 |
| 16x16 | 1,422 | 108,269 | 1.1 |
| 4x8 | 2,808 | 56,549 | 0.6 |
| 8x16 | 982 | 43,344 | 0.4 |
| 16x32 | 149 | 20,881 | 0.2 |
| 16x8 | 377 | 16,640 | 0.2 |
| 8x4 | 820 | 16,514 | 0.2 |
| 32x16 | 78 | 10,931 | 0.1 |

Prediction clocks in blocks (a) up to 8x8: 8.1 %, (b) both sides <= 16: 9.8 % (estimate). By mode class (% of est. IP_W clocks; in brackets: in blocks of 32x32 and larger): dc 96.4 (89.8), directional 1.7 (0.0), smooth 0.8 (0.0), paeth 0.7 (0.1), filter 0.4 (0.0), cfl 0.1 (0.0).

### UEQSkaqrMZA: other frames (254)

Transform blocks 2,615,706 (with a residual 305,521 = 11.7 %), samples 3,183,575,040 (in blocks with a residual 1.2 %); inter-intra prediction events 0.

Check against the card, frame by frame (254 of 254 frames have card counters): model transform blocks + inter-intra events 2,615,706 vs R_SETUP 2,615,706; model blocks with a residual 305,521 vs R_ITX_START 305,521; frames that differ: 0.

| size | Y blocks | Y % blk | Y % smp | Y w/ resid | C blocks | C % blk | C % smp | C w/ resid |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 155,684 | 6.0 | 0.1 | 94,182 | 142,572 | 5.5 | 0.1 | 43,603 |
| 8x8 | 111,621 | 4.3 | 0.2 | 45,108 | 149,532 | 5.7 | 0.3 | 13,654 |
| 16x16 | 125,158 | 4.8 | 1.0 | 39,713 | 93,916 | 3.6 | 0.8 | 3,664 |
| 32x32 | 49,494 | 1.9 | 1.6 | 4,010 | 985,736 | 37.7 | 31.7 | 2,646 |
| 64x64 | 488,964 | 18.7 | 62.9 | 1,909 | 0 | 0.0 | 0.0 | 0 |
| 4x8 | 0 | 0.0 | 0.0 | 0 | 77,572 | 3.0 | 0.1 | 16,284 |
| 8x4 | 0 | 0.0 | 0.0 | 0 | 51,606 | 2.0 | 0.1 | 9,292 |
| 8x16 | 30,548 | 1.2 | 0.1 | 10,536 | 48,210 | 1.8 | 0.2 | 4,150 |
| 16x8 | 21,065 | 0.8 | 0.1 | 6,212 | 43,748 | 1.7 | 0.2 | 2,808 |
| 16x32 | 20,858 | 0.8 | 0.3 | 4,546 | 0 | 0.0 | 0.0 | 0 |
| 32x16 | 19,422 | 0.7 | 0.3 | 3,204 | 0 | 0.0 | 0.0 | 0 |

(% blk, % smp: of all transform blocks / samples of the group, luma and chroma together; w/ resid: skip = 0 and eob > 0. Sizes absent from the table do not occur.)

Blocks with a residual, per size: transform type class and eob (spec eob: 1 = DC only), % of that size's blocks with a residual.

| size | w/ resid | DCT_DCT | ADST/flip | identity | WHT | eob 1 | 2..4 | 5..16 | 17..64 | >64 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 137,785 | 78.1 | 21.9 | 0.0 | 0.0 | 23.4 | 14.1 | 62.5 | 0.0 | 0.0 |
| 8x8 | 58,762 | 80.0 | 11.8 | 8.2 | 0.0 | 23.7 | 10.6 | 21.7 | 43.9 | 0.0 |
| 16x16 | 43,377 | 59.2 | 16.8 | 23.9 | 0.0 | 44.1 | 15.1 | 17.4 | 11.9 | 11.5 |
| 32x32 | 6,656 | 99.9 | 0.0 | 0.1 | 0.0 | 59.9 | 12.5 | 14.1 | 6.3 | 7.2 |
| 64x64 | 1,909 | 100.0 | 0.0 | 0.0 | 0.0 | 14.9 | 8.0 | 28.5 | 33.9 | 14.7 |
| 4x8 | 16,284 | 89.0 | 11.0 | 0.0 | 0.0 | 34.0 | 18.6 | 34.1 | 13.2 | 0.0 |
| 8x4 | 9,292 | 83.4 | 16.6 | 0.0 | 0.0 | 30.8 | 22.9 | 34.7 | 11.5 | 0.0 |
| 8x16 | 14,686 | 80.8 | 11.6 | 7.6 | 0.0 | 21.2 | 10.6 | 18.6 | 33.6 | 16.0 |
| 16x8 | 9,020 | 75.5 | 13.3 | 11.3 | 0.0 | 17.6 | 13.1 | 25.0 | 34.8 | 9.5 |
| 16x32 | 4,546 | 100.0 | 0.0 | 0.0 | 0.0 | 22.0 | 12.9 | 8.8 | 17.7 | 38.5 |
| 32x16 | 3,204 | 100.0 | 0.0 | 0.0 | 0.0 | 15.9 | 9.6 | 14.3 | 28.5 | 31.7 |
| all | 305,521 | 77.7 | 16.6 | 5.7 | 0.0 | 27.5 | 13.8 | 40.1 | 14.8 | 3.8 |

Intra prediction (one per transform block of an intra block, luma and chroma): 168,909 blocks, 27,262,464 samples. Intrabc: 0 transform blocks (copied, no intra prediction).

| size | blocks | % smp | dc | directional | smooth | paeth | filter | cfl | palette |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 76,408 | 4.5 | 32,674 | 33,352 | 1,880 | 5,956 | 1,656 | 890 | 0 |
| 8x8 | 43,134 | 10.1 | 28,639 | 10,964 | 600 | 2,575 | 296 | 60 | 0 |
| 16x16 | 11,193 | 10.5 | 7,901 | 2,429 | 152 | 645 | 56 | 10 | 0 |
| 32x32 | 7,721 | 29.0 | 7,067 | 385 | 11 | 252 | 6 | 0 | 0 |
| 64x64 | 2,154 | 32.4 | 2,148 | 5 | 0 | 1 | 0 | 0 | 0 |
| 4x8 | 7,926 | 0.9 | 4,664 | 2,288 | 176 | 756 | 0 | 42 | 0 |
| 8x4 | 4,434 | 0.5 | 1,714 | 2,002 | 74 | 606 | 0 | 38 | 0 |
| 8x16 | 7,791 | 3.7 | 4,068 | 2,392 | 111 | 1,138 | 52 | 30 | 0 |
| 16x8 | 4,895 | 2.3 | 1,795 | 1,860 | 34 | 1,111 | 81 | 14 | 0 |
| 16x32 | 1,914 | 3.6 | 812 | 536 | 26 | 514 | 26 | 0 | 0 |
| 32x16 | 1,339 | 2.5 | 410 | 277 | 3 | 634 | 15 | 0 | 0 |
| all, % blocks | 168,909 | | 54.4 | 33.4 | 1.8 | 8.4 | 1.3 | 0.6 | 0.0 |
| all, % samples | | | 80.7 | 12.4 | 0.6 | 5.9 | 0.4 | 0.1 | 0.0 |
| luma, % blocks | 85,419 | | 52.3 | 35.5 | 1.5 | 8.1 | 2.6 | 0.0 | 0.0 |
| luma, % samples | | | 80.8 | 11.7 | 0.5 | 6.4 | 0.6 | 0.0 | 0.0 |
| chroma, % blocks | 83,490 | | 56.5 | 31.3 | 2.2 | 8.7 | 0.0 | 1.3 | 0.0 |
| chroma, % samples | | | 80.4 | 13.7 | 0.7 | 5.0 | 0.0 | 0.3 | 0.0 |

ITX_W: estimated 22,618,877 clocks = census counts x itx2d's unit-test clocks per (size, row class, column class), 74.0 a block with a residual; the card's R_ITX_W 23,229,919 = 76.0 a block (R_ITX_START 305,521): the estimate is 97.4 % of the measured clocks, 2.00 clocks a block short.

| class | w/ resid | % of them | est. ITX_W clocks | % of est. | clocks a block |
|---|---:|---:|---:|---:|---:|
| 16x16 | 43,377 | 14.2 | 5,449,324 | 24.1 | 125.6 |
| 4x4 | 137,785 | 45.1 | 3,578,143 | 15.8 | 26.0 |
| 32x32 | 6,656 | 2.2 | 3,199,100 | 14.1 | 480.6 |
| 64x64 | 1,909 | 0.6 | 2,873,045 | 12.7 | 1505.0 |
| 8x8 | 58,762 | 19.2 | 2,716,003 | 12.0 | 46.2 |
| 16x32 | 4,546 | 1.5 | 1,168,322 | 5.2 | 257.0 |
| 8x16 | 14,686 | 4.8 | 1,164,317 | 5.1 | 79.3 |
| 32x16 | 3,204 | 1.0 | 823,428 | 3.6 | 257.0 |
| 16x8 | 9,020 | 3.0 | 707,710 | 3.1 | 78.5 |
| 4x8 | 16,284 | 5.3 | 599,158 | 2.6 | 36.8 |
| 8x4 | 9,292 | 3.0 | 340,327 | 1.5 | 36.6 |
| type dct | 237,489 | 77.7 | 19,031,965 | 84.1 | 80.1 |
| type adst | 50,708 | 16.6 | 2,399,858 | 10.6 | 47.3 |
| type identity | 17,324 | 5.7 | 1,187,054 | 5.2 | 68.5 |

| fast path | blocks | % of blocks w/ resid | % of est. ITX_W clocks |
|---|---:|---:|---:|
| (a) 4x4..8x8 | 222,123 | 72.7 | 32.0 |
| (b) both sides <= 16 | 289,206 | 94.7 | 64.3 |
| (c) DC only (eob 1), any size | 84,152 | 27.5 | 33.3 |
| (b) or (c) | 294,989 | 96.6 | 76.4 |
| (d) eob <= 16, any size | 248,747 | 81.4 | 72.4 |

IP_W (an estimate): the card's R_IP_W 8,616,238 clocks over 168,909 edge-predicted blocks (palette excluded, inter-intra 0 included); w*h/4 (four pixels a clock, rtl/ipred.sv) accounts for 6,815,616 = 79.1 %, leaving 10.7 clocks a block, taken as a fixed overhead per block. Shares by size with w*h/4 + 10.7:

| size | blocks | est. IP_W clocks | % |
|---|---:|---:|---:|
| 64x64 | 2,154 | 2,228,658 | 25.9 |
| 32x32 | 7,721 | 2,058,884 | 23.9 |
| 8x8 | 43,134 | 1,149,966 | 13.3 |
| 4x4 | 76,408 | 1,120,165 | 13.0 |
| 16x16 | 11,193 | 835,673 | 9.7 |
| 8x16 | 7,791 | 332,366 | 3.9 |
| 16x32 | 1,914 | 265,396 | 3.1 |
| 16x8 | 4,895 | 208,822 | 2.4 |
| 32x16 | 1,339 | 185,666 | 2.2 |
| 4x8 | 7,926 | 147,902 | 1.7 |
| 8x4 | 4,434 | 82,740 | 1.0 |

Prediction clocks in blocks (a) up to 8x8: 29.0 %, (b) both sides <= 16: 45.0 % (estimate). By mode class (% of est. IP_W clocks; in brackets: in blocks of 32x32 and larger): dc 75.2 (47.7), directional 16.8 (1.3), smooth 0.8 (0.0), paeth 6.4 (0.8), filter 0.6 (0.0), cfl 0.2 (0.0).

## a-KVphGrfgQ

255 frames decoded by the model (frames 0..254, decode order), 1 of them intra frames: [0]; bit depth 10, 3840x2160, 4 tiles a frame; model time 2162 s. Card counters: `recon_a-KVphGrfgQ_u200-k4rb80-3bc7c9a.csv` (255 frames matched).

### a-KVphGrfgQ: key frames (1)

Transform blocks 6,227 (with a residual 18 = 0.3 %), samples 12,533,760 (in blocks with a residual 0.3 %); inter-intra prediction events 0.

Check against the card, frame by frame (1 of 1 frames have card counters): model transform blocks + inter-intra events 6,227 vs R_SETUP 6,227; model blocks with a residual 18 vs R_ITX_START 18; frames that differ: 0.

| size | Y blocks | Y % blk | Y % smp | Y w/ resid | C blocks | C % blk | C % smp | C w/ resid |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 8x8 | 64 | 1.0 | 0.0 | 0 | 6 | 0.1 | 0.0 | 0 |
| 16x16 | 3 | 0.0 | 0.0 | 0 | 10 | 0.2 | 0.0 | 0 |
| 32x32 | 18 | 0.3 | 0.1 | 12 | 4,076 | 65.5 | 33.3 | 0 |
| 64x64 | 2,034 | 32.7 | 66.5 | 5 | 0 | 0.0 | 0.0 | 0 |
| 4x8 | 0 | 0.0 | 0.0 | 0 | 4 | 0.1 | 0.0 | 0 |
| 8x16 | 2 | 0.0 | 0.0 | 1 | 4 | 0.1 | 0.0 | 0 |
| 16x8 | 0 | 0.0 | 0.0 | 0 | 4 | 0.1 | 0.0 | 0 |
| 16x32 | 2 | 0.0 | 0.0 | 0 | 0 | 0.0 | 0.0 | 0 |

(% blk, % smp: of all transform blocks / samples of the group, luma and chroma together; w/ resid: skip = 0 and eob > 0. Sizes absent from the table do not occur.)

Blocks with a residual, per size: transform type class and eob (spec eob: 1 = DC only), % of that size's blocks with a residual.

| size | w/ resid | DCT_DCT | ADST/flip | identity | WHT | eob 1 | 2..4 | 5..16 | 17..64 | >64 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 32x32 | 12 | 100.0 | 0.0 | 0.0 | 0.0 | 100.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| 64x64 | 5 | 100.0 | 0.0 | 0.0 | 0.0 | 60.0 | 20.0 | 20.0 | 0.0 | 0.0 |
| 8x16 | 1 | 0.0 | 0.0 | 100.0 | 0.0 | 0.0 | 0.0 | 100.0 | 0.0 | 0.0 |
| all | 18 | 94.4 | 0.0 | 5.6 | 0.0 | 83.3 | 5.6 | 11.1 | 0.0 | 0.0 |

Intra prediction (one per transform block of an intra block, luma and chroma): 6,227 blocks, 12,533,760 samples. Intrabc: 0 transform blocks (copied, no intra prediction).

| size | blocks | % smp | dc | directional | smooth | paeth | filter | cfl | palette |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 8x8 | 70 | 0.0 | 70 | 0 | 0 | 0 | 0 | 0 | 0 |
| 16x16 | 13 | 0.0 | 13 | 0 | 0 | 0 | 0 | 0 | 0 |
| 32x32 | 4,094 | 33.4 | 4,094 | 0 | 0 | 0 | 0 | 0 | 0 |
| 64x64 | 2,034 | 66.5 | 2,034 | 0 | 0 | 0 | 0 | 0 | 0 |
| 4x8 | 4 | 0.0 | 4 | 0 | 0 | 0 | 0 | 0 | 0 |
| 8x16 | 6 | 0.0 | 6 | 0 | 0 | 0 | 0 | 0 | 0 |
| 16x8 | 4 | 0.0 | 4 | 0 | 0 | 0 | 0 | 0 | 0 |
| 16x32 | 2 | 0.0 | 2 | 0 | 0 | 0 | 0 | 0 | 0 |
| all, % blocks | 6,227 | | 100.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| all, % samples | | | 100.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| luma, % blocks | 2,123 | | 100.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| luma, % samples | | | 100.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| chroma, % blocks | 4,104 | | 100.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| chroma, % samples | | | 100.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |

ITX_W: estimated 13,353 clocks = census counts x itx2d's unit-test clocks per (size, row class, column class), 741.8 a block with a residual; the card's R_ITX_W 13,389 = 743.8 a block (R_ITX_START 18): the estimate is 99.7 % of the measured clocks, 2.00 clocks a block short.

| class | w/ resid | % of them | est. ITX_W clocks | % of est. | clocks a block |
|---|---:|---:|---:|---:|---:|
| 64x64 | 5 | 27.8 | 7,525 | 56.4 | 1505.0 |
| 32x32 | 12 | 66.7 | 5,772 | 43.2 | 481.0 |
| 8x16 | 1 | 5.6 | 56 | 0.4 | 56.0 |
| type dct | 17 | 94.4 | 13,297 | 99.6 | 782.2 |
| type identity | 1 | 5.6 | 56 | 0.4 | 56.0 |

| fast path | blocks | % of blocks w/ resid | % of est. ITX_W clocks |
|---|---:|---:|---:|
| (a) 4x4..8x8 | 0 | 0.0 | 0.0 |
| (b) both sides <= 16 | 1 | 5.6 | 0.4 |
| (c) DC only (eob 1), any size | 15 | 83.3 | 77.0 |
| (b) or (c) | 16 | 88.9 | 77.5 |
| (d) eob <= 16, any size | 18 | 100.0 | 100.0 |

IP_W (an estimate): the card's R_IP_W 3,239,419 clocks over 6,227 edge-predicted blocks (palette excluded, inter-intra 0 included); w*h/4 (four pixels a clock, rtl/ipred.sv) accounts for 3,133,440 = 96.7 %, leaving 17.0 clocks a block, taken as a fixed overhead per block. Shares by size with w*h/4 + 17.0:

| size | blocks | est. IP_W clocks | % |
|---|---:|---:|---:|
| 64x64 | 2,034 | 2,117,433 | 65.4 |
| 32x32 | 4,094 | 1,117,741 | 34.5 |
| 8x8 | 70 | 2,311 | 0.1 |
| 16x16 | 13 | 1,053 | 0.0 |
| 8x16 | 6 | 294 | 0.0 |
| 16x32 | 2 | 290 | 0.0 |
| 16x8 | 4 | 196 | 0.0 |
| 4x8 | 4 | 100 | 0.0 |

Prediction clocks in blocks (a) up to 8x8: 0.1 %, (b) both sides <= 16: 0.1 % (estimate). By mode class (% of est. IP_W clocks; in brackets: in blocks of 32x32 and larger): dc 100.0 (99.9), directional 0.0 (0.0), smooth 0.0 (0.0), paeth 0.0 (0.0), filter 0.0 (0.0), cfl 0.0 (0.0).

### a-KVphGrfgQ: other frames (254)

Transform blocks 2,733,934 (with a residual 427,223 = 15.6 %), samples 3,183,575,040 (in blocks with a residual 1.5 %); inter-intra prediction events 0.

Check against the card, frame by frame (254 of 254 frames have card counters): model transform blocks + inter-intra events 2,733,934 vs R_SETUP 2,733,934; model blocks with a residual 427,223 vs R_ITX_START 427,223; frames that differ: 0.

| size | Y blocks | Y % blk | Y % smp | Y w/ resid | C blocks | C % blk | C % smp | C w/ resid |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 198,556 | 7.3 | 0.1 | 144,002 | 177,080 | 6.5 | 0.1 | 50,343 |
| 8x8 | 131,395 | 4.8 | 0.3 | 67,500 | 168,576 | 6.2 | 0.3 | 21,669 |
| 16x16 | 131,521 | 4.8 | 1.1 | 64,183 | 83,232 | 3.0 | 0.7 | 5,798 |
| 32x32 | 41,378 | 1.5 | 1.3 | 7,109 | 982,614 | 35.9 | 31.6 | 1,272 |
| 64x64 | 488,641 | 17.9 | 62.9 | 350 | 0 | 0.0 | 0.0 | 0 |
| 4x8 | 0 | 0.0 | 0.0 | 0 | 49,434 | 1.8 | 0.0 | 10,135 |
| 8x4 | 0 | 0.0 | 0.0 | 0 | 56,994 | 2.1 | 0.1 | 12,532 |
| 8x16 | 18,012 | 0.7 | 0.1 | 7,931 | 47,164 | 1.7 | 0.2 | 4,052 |
| 16x8 | 21,125 | 0.8 | 0.1 | 10,244 | 82,990 | 3.0 | 0.3 | 6,718 |
| 16x32 | 18,609 | 0.7 | 0.3 | 6,089 | 0 | 0.0 | 0.0 | 0 |
| 32x16 | 36,613 | 1.3 | 0.6 | 7,296 | 0 | 0.0 | 0.0 | 0 |

(% blk, % smp: of all transform blocks / samples of the group, luma and chroma together; w/ resid: skip = 0 and eob > 0. Sizes absent from the table do not occur.)

Blocks with a residual, per size: transform type class and eob (spec eob: 1 = DC only), % of that size's blocks with a residual.

| size | w/ resid | DCT_DCT | ADST/flip | identity | WHT | eob 1 | 2..4 | 5..16 | 17..64 | >64 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 194,345 | 76.2 | 23.8 | 0.0 | 0.0 | 32.8 | 20.4 | 46.7 | 0.0 | 0.0 |
| 8x8 | 89,169 | 81.2 | 13.4 | 5.4 | 0.0 | 24.6 | 21.9 | 25.6 | 27.9 | 0.0 |
| 16x16 | 69,981 | 58.9 | 26.2 | 14.9 | 0.0 | 23.9 | 18.4 | 26.1 | 21.2 | 10.3 |
| 32x32 | 8,381 | 100.0 | 0.0 | 0.0 | 0.0 | 12.5 | 27.0 | 29.5 | 14.5 | 16.5 |
| 64x64 | 350 | 100.0 | 0.0 | 0.0 | 0.0 | 5.7 | 8.0 | 20.0 | 27.4 | 38.9 |
| 4x8 | 10,135 | 89.8 | 10.2 | 0.0 | 0.0 | 55.4 | 27.5 | 15.5 | 1.5 | 0.0 |
| 8x4 | 12,532 | 90.0 | 10.0 | 0.0 | 0.0 | 57.4 | 27.7 | 13.9 | 1.0 | 0.0 |
| 8x16 | 11,983 | 81.1 | 13.4 | 5.5 | 0.0 | 22.9 | 18.6 | 24.7 | 23.9 | 9.9 |
| 16x8 | 16,962 | 79.9 | 13.4 | 6.7 | 0.0 | 25.0 | 20.9 | 25.7 | 22.6 | 5.8 |
| 16x32 | 6,089 | 100.0 | 0.0 | 0.0 | 0.0 | 7.7 | 9.2 | 20.2 | 27.2 | 35.6 |
| 32x16 | 7,296 | 100.0 | 0.0 | 0.0 | 0.0 | 12.2 | 22.0 | 21.2 | 19.8 | 24.7 |
| all | 427,223 | 76.7 | 19.3 | 4.0 | 0.0 | 29.2 | 20.7 | 34.6 | 12.0 | 3.5 |

Intra prediction (one per transform block of an intra block, luma and chroma): 233,151 blocks, 25,869,984 samples. Intrabc: 0 transform blocks (copied, no intra prediction).

| size | blocks | % smp | dc | directional | smooth | paeth | filter | cfl | palette |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 115,550 | 7.1 | 48,340 | 47,766 | 4,864 | 9,018 | 4,516 | 1,046 | 0 |
| 8x8 | 49,382 | 12.2 | 28,873 | 14,737 | 1,311 | 3,173 | 1,130 | 158 | 0 |
| 16x16 | 19,778 | 19.6 | 12,531 | 4,929 | 441 | 1,390 | 471 | 16 | 0 |
| 32x32 | 7,611 | 30.1 | 5,453 | 1,117 | 113 | 824 | 104 | 0 | 0 |
| 64x64 | 234 | 3.7 | 214 | 10 | 3 | 7 | 0 | 0 | 0 |
| 4x8 | 5,108 | 0.6 | 3,128 | 1,482 | 210 | 270 | 0 | 18 | 0 |
| 8x4 | 6,514 | 0.8 | 3,942 | 1,910 | 282 | 332 | 0 | 48 | 0 |
| 8x16 | 8,970 | 4.4 | 5,433 | 2,343 | 161 | 904 | 109 | 20 | 0 |
| 16x8 | 12,283 | 6.1 | 6,939 | 3,547 | 235 | 1,391 | 149 | 22 | 0 |
| 16x32 | 3,208 | 6.3 | 910 | 723 | 21 | 1,377 | 177 | 0 | 0 |
| 32x16 | 4,513 | 8.9 | 2,144 | 1,008 | 59 | 1,168 | 134 | 0 | 0 |
| all, % blocks | 233,151 | | 50.6 | 34.1 | 3.3 | 8.5 | 2.9 | 0.6 | 0.0 |
| all, % samples | | | 60.5 | 22.8 | 2.0 | 12.3 | 2.2 | 0.1 | 0.0 |
| luma, % blocks | 121,547 | | 41.7 | 39.8 | 2.2 | 10.7 | 5.6 | 0.0 | 0.0 |
| luma, % samples | | | 56.6 | 23.4 | 1.5 | 15.1 | 3.3 | 0.0 | 0.0 |
| chroma, % blocks | 111,604 | | 60.2 | 28.0 | 4.5 | 6.1 | 0.0 | 1.2 | 0.0 |
| chroma, % samples | | | 68.4 | 21.6 | 2.8 | 6.8 | 0.0 | 0.4 | 0.0 |

ITX_W: estimated 29,449,959 clocks = census counts x itx2d's unit-test clocks per (size, row class, column class), 68.9 a block with a residual; the card's R_ITX_W 30,304,405 = 70.9 a block (R_ITX_START 427,223): the estimate is 97.2 % of the measured clocks, 2.00 clocks a block short.

| class | w/ resid | % of them | est. ITX_W clocks | % of est. | clocks a block |
|---|---:|---:|---:|---:|---:|
| 16x16 | 69,981 | 16.4 | 9,147,307 | 31.1 | 130.7 |
| 4x4 | 194,345 | 45.5 | 5,010,711 | 17.0 | 25.8 |
| 8x8 | 89,169 | 20.9 | 4,152,391 | 14.1 | 46.6 |
| 32x32 | 8,381 | 2.0 | 4,031,261 | 13.7 | 481.0 |
| 32x16 | 7,296 | 1.7 | 1,875,072 | 6.4 | 257.0 |
| 16x32 | 6,089 | 1.4 | 1,564,873 | 5.3 | 257.0 |
| 16x8 | 16,962 | 4.0 | 1,350,670 | 4.6 | 79.6 |
| 8x16 | 11,983 | 2.8 | 958,118 | 3.3 | 80.0 |
| 64x64 | 350 | 0.1 | 526,750 | 1.8 | 1505.0 |
| 8x4 | 12,532 | 2.9 | 461,087 | 1.6 | 36.8 |
| 4x8 | 10,135 | 2.4 | 371,719 | 1.3 | 36.7 |
| type dct | 327,594 | 76.7 | 23,688,596 | 80.4 | 72.3 |
| type adst | 82,573 | 19.3 | 4,575,934 | 15.5 | 55.4 |
| type identity | 17,056 | 4.0 | 1,185,429 | 4.0 | 69.5 |

| fast path | blocks | % of blocks w/ resid | % of est. ITX_W clocks |
|---|---:|---:|---:|
| (a) 4x4..8x8 | 306,181 | 71.7 | 33.9 |
| (b) both sides <= 16 | 405,107 | 94.8 | 72.8 |
| (c) DC only (eob 1), any size | 124,699 | 29.2 | 23.5 |
| (b) or (c) | 407,535 | 95.4 | 75.8 |
| (d) eob <= 16, any size | 361,165 | 84.5 | 72.6 |

IP_W (an estimate): the card's R_IP_W 8,937,132 clocks over 233,151 edge-predicted blocks (palette excluded, inter-intra 0 included); w*h/4 (four pixels a clock, rtl/ipred.sv) accounts for 6,467,496 = 72.4 %, leaving 10.6 clocks a block, taken as a fixed overhead per block. Shares by size with w*h/4 + 10.6:

| size | blocks | est. IP_W clocks | % |
|---|---:|---:|---:|
| 32x32 | 7,611 | 2,029,035 | 22.7 |
| 4x4 | 115,550 | 1,686,155 | 18.9 |
| 16x16 | 19,778 | 1,475,289 | 16.5 |
| 8x8 | 49,382 | 1,313,187 | 14.7 |
| 32x16 | 4,513 | 625,468 | 7.0 |
| 16x8 | 12,283 | 523,163 | 5.9 |
| 16x32 | 3,208 | 444,605 | 5.0 |
| 8x16 | 8,970 | 382,054 | 4.3 |
| 64x64 | 234 | 242,095 | 2.7 |
| 8x4 | 6,514 | 121,111 | 1.4 |
| 4x8 | 5,108 | 94,970 | 1.1 |

Prediction clocks in blocks (a) up to 8x8: 36.0 %, (b) both sides <= 16: 62.6 % (estimate). By mode class (% of est. IP_W clocks; in brackets: in blocks of 32x32 and larger): dc 57.8 (18.7), directional 25.9 (3.4), smooth 2.3 (0.4), paeth 11.3 (2.5), filter 2.4 (0.3), cfl 0.3 (0.0).

## All clips together: key frames (9)

Transform blocks 437,210 (with a residual 208,736 = 47.7 %), samples 112,366,080 (in blocks with a residual 35.6 %); inter-intra prediction events 0.

Check against the card, frame by frame (9 of 9 frames have card counters): model transform blocks + inter-intra events 437,210 vs R_SETUP 437,210; model blocks with a residual 208,736 vs R_ITX_START 208,736; frames that differ: 0.

| size | Y blocks | Y % blk | Y % smp | Y w/ resid | C blocks | C % blk | C % smp | C w/ resid |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 70,560 | 16.1 | 1.0 | 47,371 | 33,616 | 7.7 | 0.5 | 13,448 |
| 8x8 | 85,522 | 19.6 | 4.9 | 30,276 | 56,268 | 12.9 | 3.2 | 19,171 |
| 16x16 | 31,618 | 7.2 | 7.2 | 26,943 | 31,200 | 7.1 | 7.1 | 10,904 |
| 32x32 | 18,794 | 4.3 | 17.1 | 15,942 | 20,584 | 4.7 | 18.8 | 1,943 |
| 64x64 | 8,584 | 2.0 | 31.3 | 235 | 0 | 0.0 | 0.0 | 0 |
| 4x8 | 0 | 0.0 | 0.0 | 0 | 20,380 | 4.7 | 0.6 | 8,289 |
| 8x4 | 0 | 0.0 | 0.0 | 0 | 18,364 | 4.2 | 0.5 | 7,812 |
| 8x16 | 4,611 | 1.1 | 0.5 | 4,257 | 12,280 | 2.8 | 1.4 | 5,736 |
| 16x8 | 4,488 | 1.0 | 0.5 | 4,277 | 11,278 | 2.6 | 1.3 | 4,291 |
| 16x32 | 4,599 | 1.1 | 2.1 | 4,022 | 0 | 0.0 | 0.0 | 0 |
| 32x16 | 4,464 | 1.0 | 2.0 | 3,819 | 0 | 0.0 | 0.0 | 0 |

(% blk, % smp: of all transform blocks / samples of the group, luma and chroma together; w/ resid: skip = 0 and eob > 0. Sizes absent from the table do not occur.)

Blocks with a residual, per size: transform type class and eob (spec eob: 1 = DC only), % of that size's blocks with a residual.

| size | w/ resid | DCT_DCT | ADST/flip | identity | WHT | eob 1 | 2..4 | 5..16 | 17..64 | >64 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 60,819 | 33.4 | 66.6 | 0.0 | 0.0 | 23.9 | 21.0 | 55.1 | 0.0 | 0.0 |
| 8x8 | 49,447 | 57.4 | 35.6 | 7.0 | 0.0 | 35.4 | 15.5 | 24.7 | 24.3 | 0.0 |
| 16x16 | 37,847 | 63.0 | 37.0 | 0.1 | 0.0 | 21.9 | 17.4 | 24.5 | 26.0 | 10.2 |
| 32x32 | 17,885 | 100.0 | 0.0 | 0.0 | 0.0 | 7.9 | 9.0 | 30.6 | 29.4 | 23.2 |
| 64x64 | 235 | 100.0 | 0.0 | 0.0 | 0.0 | 13.6 | 23.8 | 51.1 | 11.1 | 0.4 |
| 4x8 | 8,289 | 61.6 | 38.4 | 0.0 | 0.0 | 55.5 | 19.3 | 17.3 | 7.9 | 0.0 |
| 8x4 | 7,812 | 57.4 | 42.6 | 0.0 | 0.0 | 53.6 | 23.2 | 18.2 | 5.0 | 0.0 |
| 8x16 | 9,993 | 60.3 | 36.5 | 3.2 | 0.0 | 32.6 | 21.3 | 23.2 | 19.8 | 3.2 |
| 16x8 | 8,568 | 53.6 | 41.3 | 5.1 | 0.0 | 28.9 | 19.6 | 21.5 | 25.3 | 4.7 |
| 16x32 | 4,022 | 100.0 | 0.0 | 0.0 | 0.0 | 6.4 | 8.2 | 24.3 | 33.7 | 27.4 |
| 32x16 | 3,819 | 100.0 | 0.0 | 0.0 | 0.0 | 7.4 | 6.6 | 22.8 | 30.5 | 32.7 |
| all | 208,736 | 56.8 | 41.1 | 2.0 | 0.0 | 27.2 | 17.5 | 33.3 | 16.7 | 5.3 |

Intra prediction (one per transform block of an intra block, luma and chroma): 437,210 blocks, 112,366,080 samples. Intrabc: 0 transform blocks (copied, no intra prediction).

| size | blocks | % smp | dc | directional | smooth | paeth | filter | cfl | palette |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 104,176 | 1.5 | 38,520 | 29,306 | 12,620 | 6,468 | 15,900 | 642 | 720 |
| 8x8 | 141,790 | 8.1 | 81,925 | 24,938 | 11,282 | 13,503 | 9,416 | 534 | 192 |
| 16x16 | 62,818 | 14.3 | 38,063 | 8,487 | 8,656 | 2,924 | 4,453 | 214 | 21 |
| 32x32 | 39,378 | 35.9 | 32,364 | 2,375 | 2,859 | 498 | 1,282 | 0 | 0 |
| 64x64 | 8,584 | 31.3 | 8,532 | 12 | 36 | 4 | 0 | 0 | 0 |
| 4x8 | 20,380 | 0.6 | 13,312 | 1,352 | 3,408 | 1,838 | 0 | 470 | 0 |
| 8x4 | 18,364 | 0.5 | 11,026 | 1,726 | 3,328 | 1,646 | 0 | 638 | 0 |
| 8x16 | 16,891 | 1.9 | 9,894 | 2,210 | 2,615 | 1,058 | 940 | 174 | 0 |
| 16x8 | 15,766 | 1.8 | 8,499 | 2,313 | 2,610 | 1,150 | 1,054 | 140 | 0 |
| 16x32 | 4,599 | 2.1 | 2,302 | 785 | 816 | 147 | 549 | 0 | 0 |
| 32x16 | 4,464 | 2.0 | 2,103 | 804 | 716 | 176 | 665 | 0 | 0 |
| all, % blocks | 437,210 | | 56.4 | 17.0 | 11.2 | 6.7 | 7.8 | 0.6 | 0.2 |
| all, % samples | | | 79.3 | 7.3 | 7.0 | 2.5 | 3.7 | 0.2 | 0.0 |
| luma, % blocks | 233,240 | | 43.3 | 25.6 | 10.0 | 6.0 | 14.7 | 0.0 | 0.4 |
| luma, % samples | | | 77.1 | 8.5 | 6.8 | 1.9 | 5.6 | 0.0 | 0.0 |
| chroma, % blocks | 203,970 | | 71.4 | 7.1 | 12.6 | 7.5 | 0.0 | 1.4 | 0.0 |
| chroma, % samples | | | 83.6 | 4.9 | 7.4 | 3.7 | 0.0 | 0.5 | 0.0 |

ITX_W: estimated 22,035,537 clocks = census counts x itx2d's unit-test clocks per (size, row class, column class), 105.6 a block with a residual; the card's R_ITX_W 22,453,009 = 107.6 a block (R_ITX_START 208,736): the estimate is 98.1 % of the measured clocks, 2.00 clocks a block short.

| class | w/ resid | % of them | est. ITX_W clocks | % of est. | clocks a block |
|---|---:|---:|---:|---:|---:|
| 32x32 | 17,885 | 8.6 | 8,602,685 | 39.0 | 481.0 |
| 16x16 | 37,847 | 18.1 | 5,250,097 | 23.8 | 138.7 |
| 8x8 | 49,447 | 23.7 | 2,309,992 | 10.5 | 46.7 |
| 4x4 | 60,819 | 29.1 | 1,439,001 | 6.5 | 23.7 |
| 16x32 | 4,022 | 1.9 | 1,033,654 | 4.7 | 257.0 |
| 32x16 | 3,819 | 1.8 | 981,483 | 4.5 | 257.0 |
| 8x16 | 9,993 | 4.8 | 811,365 | 3.7 | 81.2 |
| 16x8 | 8,568 | 4.1 | 692,512 | 3.1 | 80.8 |
| 64x64 | 235 | 0.1 | 353,675 | 1.6 | 1505.0 |
| 4x8 | 8,289 | 4.0 | 287,514 | 1.3 | 34.7 |
| 8x4 | 7,812 | 3.7 | 273,559 | 1.2 | 35.0 |
| type dct | 118,634 | 56.8 | 17,330,512 | 78.6 | 146.1 |
| type adst | 85,830 | 41.1 | 4,533,173 | 20.6 | 52.8 |
| type identity | 4,272 | 2.0 | 171,852 | 0.8 | 40.2 |

| fast path | blocks | % of blocks w/ resid | % of est. ITX_W clocks |
|---|---:|---:|---:|
| (a) 4x4..8x8 | 126,367 | 60.5 | 19.6 |
| (b) both sides <= 16 | 182,775 | 87.6 | 50.2 |
| (c) DC only (eob 1), any size | 56,806 | 27.2 | 18.0 |
| (b) or (c) | 184,755 | 88.5 | 54.1 |
| (d) eob <= 16, any size | 162,795 | 78.0 | 60.5 |

IP_W (an estimate): the card's R_IP_W 33,347,204 clocks over 436,277 edge-predicted blocks (palette excluded, inter-intra 0 included); w*h/4 (four pixels a clock, rtl/ipred.sv) accounts for 28,084,224 = 84.2 %, leaving 12.1 clocks a block, taken as a fixed overhead per block. Shares by size with w*h/4 + 12.1:

| size | blocks | est. IP_W clocks | % |
|---|---:|---:|---:|
| 32x32 | 39,378 | 10,555,800 | 31.7 |
| 64x64 | 8,584 | 8,893,568 | 26.7 |
| 16x16 | 62,797 | 4,776,553 | 14.3 |
| 8x8 | 141,598 | 3,973,720 | 11.9 |
| 4x4 | 103,456 | 1,661,854 | 5.0 |
| 8x16 | 16,891 | 744,275 | 2.2 |
| 16x8 | 15,766 | 694,703 | 2.1 |
| 16x32 | 4,599 | 644,152 | 1.9 |
| 32x16 | 4,464 | 625,243 | 1.9 |
| 4x8 | 20,380 | 408,892 | 1.2 |
| 8x4 | 18,364 | 368,444 | 1.1 |

Prediction clocks in blocks (a) up to 8x8: 19.2 %, (b) both sides <= 16: 37.9 % (estimate). By mode class (% of est. IP_W clocks; in brackets: in blocks of 32x32 and larger): dc 75.7 (52.5), directional 8.8 (1.9), smooth 7.7 (2.4), paeth 3.2 (0.4), filter 4.4 (1.0), cfl 0.2 (0.0).

## All clips together: other frames (1258)

Transform blocks 17,764,710 (with a residual 4,114,069 = 23.2 %), samples 15,744,833,024 (in blocks with a residual 8.7 %); inter-intra prediction events 0.

Check against the card, frame by frame (1258 of 1258 frames have card counters): model transform blocks + inter-intra events 17,764,710 vs R_SETUP 17,764,710; model blocks with a residual 4,114,069 vs R_ITX_START 4,114,069; frames that differ: 0.

| size | Y blocks | Y % blk | Y % smp | Y w/ resid | C blocks | C % blk | C % smp | C w/ resid |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 720,896 | 4.1 | 0.1 | 439,364 | 712,912 | 4.0 | 0.1 | 144,110 |
| 8x8 | 1,004,476 | 5.7 | 0.4 | 608,994 | 1,287,176 | 7.2 | 0.5 | 177,421 |
| 16x16 | 1,943,360 | 10.9 | 3.2 | 1,194,064 | 2,068,688 | 11.6 | 3.4 | 284,185 |
| 32x32 | 995,602 | 5.6 | 6.5 | 515,161 | 4,343,004 | 24.4 | 28.2 | 53,370 |
| 64x64 | 2,105,768 | 11.9 | 54.8 | 41,208 | 0 | 0.0 | 0.0 | 0 |
| 4x8 | 0 | 0.0 | 0.0 | 0 | 325,778 | 1.8 | 0.1 | 56,423 |
| 8x4 | 0 | 0.0 | 0.0 | 0 | 300,374 | 1.7 | 0.1 | 51,204 |
| 8x16 | 120,272 | 0.7 | 0.1 | 66,287 | 597,170 | 3.4 | 0.5 | 82,014 |
| 16x8 | 112,302 | 0.6 | 0.1 | 63,580 | 643,358 | 3.6 | 0.5 | 71,929 |
| 16x32 | 228,555 | 1.3 | 0.7 | 125,581 | 0 | 0.0 | 0.0 | 0 |
| 32x16 | 255,019 | 1.4 | 0.8 | 139,174 | 0 | 0.0 | 0.0 | 0 |

(% blk, % smp: of all transform blocks / samples of the group, luma and chroma together; w/ resid: skip = 0 and eob > 0. Sizes absent from the table do not occur.)

Blocks with a residual, per size: transform type class and eob (spec eob: 1 = DC only), % of that size's blocks with a residual.

| size | w/ resid | DCT_DCT | ADST/flip | identity | WHT | eob 1 | 2..4 | 5..16 | 17..64 | >64 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 583,474 | 78.5 | 21.5 | 0.0 | 0.0 | 33.9 | 20.2 | 45.9 | 0.0 | 0.0 |
| 8x8 | 786,415 | 89.0 | 8.8 | 2.2 | 0.0 | 29.3 | 18.6 | 31.5 | 20.7 | 0.0 |
| 16x16 | 1,478,249 | 69.1 | 27.7 | 3.2 | 0.0 | 31.3 | 18.0 | 26.5 | 20.1 | 4.2 |
| 32x32 | 568,531 | 100.0 | 0.0 | 0.0 | 0.0 | 10.7 | 10.8 | 24.9 | 32.5 | 21.1 |
| 64x64 | 41,208 | 100.0 | 0.0 | 0.0 | 0.0 | 9.0 | 17.3 | 28.7 | 21.8 | 23.2 |
| 4x8 | 56,423 | 92.2 | 7.8 | 0.0 | 0.0 | 62.8 | 17.7 | 14.9 | 4.7 | 0.0 |
| 8x4 | 51,204 | 91.4 | 8.6 | 0.0 | 0.0 | 64.3 | 19.6 | 13.2 | 2.9 | 0.0 |
| 8x16 | 148,301 | 87.8 | 10.6 | 1.7 | 0.0 | 36.0 | 19.9 | 17.1 | 19.3 | 7.8 |
| 16x8 | 135,509 | 86.9 | 10.9 | 2.3 | 0.0 | 35.1 | 18.7 | 18.1 | 21.2 | 7.0 |
| 16x32 | 125,581 | 100.0 | 0.0 | 0.0 | 0.0 | 7.5 | 7.7 | 23.0 | 42.8 | 18.9 |
| 32x16 | 139,174 | 100.0 | 0.0 | 0.0 | 0.0 | 5.3 | 5.9 | 19.8 | 49.9 | 19.1 |
| all | 4,114,069 | 82.6 | 15.7 | 1.7 | 0.0 | 27.7 | 16.8 | 28.7 | 20.4 | 6.4 |

Intra prediction (one per transform block of an intra block, luma and chroma): 2,310,699 blocks, 605,609,568 samples. Intrabc: 0 transform blocks (copied, no intra prediction).

| size | blocks | % smp | dc | directional | smooth | paeth | filter | cfl | palette |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4x4 | 500,066 | 1.3 | 298,728 | 141,896 | 12,634 | 21,236 | 23,136 | 2,192 | 244 |
| 8x8 | 491,244 | 5.2 | 384,210 | 73,327 | 9,946 | 10,698 | 12,581 | 376 | 106 |
| 16x16 | 674,693 | 28.5 | 544,777 | 75,401 | 24,282 | 8,032 | 21,997 | 182 | 22 |
| 32x32 | 271,654 | 45.9 | 200,359 | 33,231 | 17,004 | 5,162 | 15,898 | 0 | 0 |
| 64x64 | 10,198 | 6.9 | 9,397 | 445 | 112 | 244 | 0 | 0 | 0 |
| 4x8 | 34,904 | 0.2 | 25,868 | 6,474 | 884 | 1,568 | 0 | 110 | 0 |
| 8x4 | 32,406 | 0.2 | 23,526 | 6,656 | 748 | 1,362 | 0 | 114 | 0 |
| 8x16 | 96,368 | 2.0 | 70,132 | 17,716 | 2,371 | 3,805 | 2,234 | 104 | 6 |
| 16x8 | 111,873 | 2.4 | 86,963 | 16,524 | 1,637 | 4,053 | 2,607 | 84 | 5 |
| 16x32 | 39,458 | 3.3 | 16,276 | 13,421 | 2,023 | 2,977 | 4,761 | 0 | 0 |
| 32x16 | 47,835 | 4.0 | 22,737 | 15,041 | 2,176 | 2,417 | 5,464 | 0 | 0 |
| all, % blocks | 2,310,699 | | 72.8 | 17.3 | 3.2 | 2.7 | 3.8 | 0.1 | 0.0 |
| all, % samples | | | 75.0 | 13.5 | 4.6 | 2.2 | 4.8 | 0.0 | 0.0 |
| luma, % blocks | 1,004,655 | | 56.3 | 26.7 | 4.7 | 3.5 | 8.8 | 0.0 | 0.0 |
| luma, % samples | | | 68.2 | 16.3 | 5.8 | 2.6 | 7.2 | 0.0 | 0.0 |
| chroma, % blocks | 1,306,044 | | 85.5 | 10.1 | 2.0 | 2.1 | 0.0 | 0.2 | 0.0 |
| chroma, % samples | | | 88.6 | 7.9 | 2.1 | 1.4 | 0.0 | 0.1 | 0.0 |

ITX_W: estimated 684,343,999 clocks = census counts x itx2d's unit-test clocks per (size, row class, column class), 166.3 a block with a residual; the card's R_ITX_W 692,572,137 = 168.3 a block (R_ITX_START 4,114,069): the estimate is 98.8 % of the measured clocks, 2.00 clocks a block short.

| class | w/ resid | % of them | est. ITX_W clocks | % of est. | clocks a block |
|---|---:|---:|---:|---:|---:|
| 32x32 | 568,531 | 13.8 | 273,459,351 | 40.0 | 481.0 |
| 16x16 | 1,478,249 | 35.9 | 201,950,386 | 29.5 | 136.6 |
| 64x64 | 41,208 | 1.0 | 62,018,040 | 9.1 | 1505.0 |
| 8x8 | 786,415 | 19.1 | 36,853,693 | 5.4 | 46.9 |
| 32x16 | 139,174 | 3.4 | 35,767,718 | 5.2 | 257.0 |
| 16x32 | 125,581 | 3.1 | 32,274,317 | 4.7 | 257.0 |
| 4x4 | 583,474 | 14.2 | 15,141,970 | 2.2 | 26.0 |
| 8x16 | 148,301 | 3.6 | 11,985,694 | 1.8 | 80.8 |
| 16x8 | 135,509 | 3.3 | 10,933,216 | 1.6 | 80.7 |
| 4x8 | 56,423 | 1.4 | 2,075,331 | 0.3 | 36.8 |
| 8x4 | 51,204 | 1.2 | 1,884,283 | 0.3 | 36.8 |
| type dct | 3,399,954 | 82.6 | 612,378,436 | 89.5 | 180.1 |
| type adst | 643,982 | 15.7 | 66,875,077 | 9.8 | 103.8 |
| type identity | 70,133 | 1.7 | 5,090,486 | 0.7 | 72.6 |

| fast path | blocks | % of blocks w/ resid | % of est. ITX_W clocks |
|---|---:|---:|---:|
| (a) 4x4..8x8 | 1,477,516 | 35.9 | 8.2 |
| (b) both sides <= 16 | 3,239,575 | 78.7 | 41.0 |
| (c) DC only (eob 1), any size | 1,140,499 | 27.7 | 18.9 |
| (b) or (c) | 3,320,993 | 80.7 | 46.8 |
| (d) eob <= 16, any size | 3,013,882 | 73.3 | 58.9 |

IP_W (an estimate): the card's R_IP_W 184,761,857 clocks over 2,310,316 edge-predicted blocks (palette excluded, inter-intra 0 included); w*h/4 (four pixels a clock, rtl/ipred.sv) accounts for 151,397,960 = 81.9 %, leaving 14.4 clocks a block, taken as a fixed overhead per block. Shares by size with w*h/4 + 14.4:

| size | blocks | est. IP_W clocks | % |
|---|---:|---:|---:|
| 32x32 | 271,654 | 73,466,453 | 39.8 |
| 16x16 | 674,671 | 52,922,050 | 28.6 |
| 8x8 | 491,138 | 14,950,864 | 8.1 |
| 64x64 | 10,198 | 10,590,024 | 5.7 |
| 4x4 | 499,822 | 9,217,352 | 5.0 |
| 32x16 | 47,835 | 6,813,678 | 3.7 |
| 16x32 | 39,458 | 5,620,448 | 3.0 |
| 16x8 | 111,868 | 5,195,292 | 2.8 |
| 8x16 | 96,362 | 4,475,174 | 2.4 |
| 4x8 | 34,904 | 783,290 | 0.4 |
| 8x4 | 32,406 | 727,232 | 0.4 |

Prediction clocks in blocks (a) up to 8x8: 13.9 %, (b) both sides <= 16: 47.8 % (estimate). By mode class (% of est. IP_W clocks; in brackets: in blocks of 32x32 and larger): dc 74.6 (34.6), directional 14.2 (5.1), smooth 4.3 (2.6), paeth 2.3 (0.9), filter 4.6 (2.3), cfl 0.0 (0.0).
