# Packed 10-bit pictures in DDR (PK10, K60-164, 2026-12-03)

Decoded pictures go to DDR4 through the flush (dec_host's picture DMA) and come back through the two reference
fetchers. A 10-bit picture is written as 16-bit samples, 32 to a 64-byte beat. docs/reference-prefetch.md sections
10.5-10.9 (branch sf-readch) found the reference read channel to be the limit on several 4K clips and the same rows
packed to take 0.57-0.62 of the clocks on the memory twin. This note is the format, who has to change, the what-if on
two 4K frames, and the checks of the RTL. Parameter `PK10` (default 0 = nothing built) on dec_host / dec_top /
recon_top / mc_lane / ref_fetch; `fpga/u200/build.sh --pk10 0|1`.

## 1. The format

- A 10-bit picture row is whole 64-byte beats of **51 samples**: sample k of a beat is bits `[10 k +: 10]` of its 512
  bits (little-endian bytes, as the bus carries them), bits 510 and 511 are zero. Column x of a row is sample
  `x mod 51` of beat `floor(x / 51)`.
- **Every row starts on a beat.** A row is `ceil(W / 51)` beats; the samples of its last beat past the width are
  written as zeros. The stride is `ceil(W / 51) * 64` bytes, then rotated as before (`STRIDE_ROT`: + 64 modulo 256):
  3840 wide luma 76 beats, stride 4,928 (as built 7,744); 1920 wide chroma 38 beats, stride 2,624 (as built 3,904).
  Plane bases stay multiples of 64.
- 8-bit pictures are unchanged (a byte a sample). **12-bit pictures keep 16-bit samples** in a PK10 build
  (`host_regs.packed(hdr)`: PK10 build and BitDepth == 10).
- The host says which: `CFG` bit 3 = the build has PK10; `DMA_CFG` bit 1 (with bit 0, fmt16) = this picture is flushed
  packed; `REF_CFG` bit 1 (with bit 0) = the references are stored packed. In a build without PK10 both bits are
  ignored. One bit covers all references: the bit depth is the sequence's.

## 2. Why this one

Beats the fetchers read, from the census of the card's own frames (`tools/readch_census.py counts`, with a 48-sample
column added for this note; the as-built count equals the card's `M_rf_beats` on both frames):

| layout | 4thTTlsnjFo frame 12 | a-KVphGrfgQ frame 17 |
|---|---:|---:|
| as built (16-bit samples, 32 a beat) | 2,058,020 | 2,062,622 |
| 51 x 10 bits, rows on beats (this note) | 1,333,662 (0.648) | 1,235,040 (0.599) |
| 48 x 10 bits (a divide by 48 = shift and divide by 3) | 1,462,665 (0.711) | 1,368,794 (0.664) |
| 42 x 12 bits (would hold 12-bit pictures too) | 1,455,951 (0.707) | 1,372,944 (0.666) |
| 51 a beat, each read starting on its first sample (lower bound, not a layout) | 935,822 (0.455) | 884,510 (0.429) |

- 51 is the most a beat holds (510 of 512 bits). 48 a beat or 12-bit slots cost 9-11 % more beats than 51 for a
  cheaper divide; the divide by 51 is one constant multiply in a state that already exists (section 3), so the
  cheaper divide buys nothing.
- 12-bit pictures stay 16-bit: no 12-bit clip is among the 4K clips being measured, and one packed format keeps one
  unpack path a fetcher.
- Rows on whole beats: the lead (samples before the first wanted one in the first beat) is then the same for every row
  of a request, the row address is still `base + y * stride + 64 * beat`, and the flush still writes a row as one run
  of beats. Packing across row ends would save at most one beat a picture row (76 -> 75.3) and need the bit offset of
  every row.
- Not chosen: a format that starts each read on its own first sample (the last line of the table) does not exist as
  a picture layout; it only says what the lead costs (a third of the packed beats).

## 3. Column to beat and sample (the divide by 51)

`ref_fetch` computes, per request, `q = floor(cx_lo / 51)` and `lead = cx_lo - 51 q` (cx_lo: the first column read,
after clamping into the picture):

- `q = (cx_lo * 41,121) >> 21`, exact for every 16-bit cx_lo (51 x 41,121 = 2^21 + 19, so the error is below 1 / 51
  while 19 x < 2^21, x < 110,376). It is registered in `A_PREP` (rtl/ref_fetch.sv:411), the state that already holds
  the row address multiply `src_y * stride`, so the request takes no extra clock and the multiply is not on a path
  with anything else. One DSP.
- `lead` in `A_ADDR` (ref_fetch.sv:417): `cx_lo - q * 51` from the registered q, 6 bits; the row address is
  `base + y * stride + (q << 6)` (ref_fetch.sv:416).
- Beats of a row: lead + samples <= 50 + 76, so 1, 2 or 3 beats by two comparisons (ref_fetch.sv:238-241). As built a
  16-bit row is up to 4 beats.
- The bench checks the multiply against `x // 51` for all 65,536 values (tb/test_ref_fetch.py).

The flush needs `ceil(W / 51)` once a line: `((W + 50) * 41,121) >> 21` (rtl/dec_host.sv:484), from the plane's
width register.

## 4. The writer: the flush (rtl/dec_host.sv, the picture DMA)

The only writer of pictures into DDR. It reads the final picture's rows from the decoder as pairs of 4-sample groups
(8 samples a pair) and assembles beats. Packed (`pk10` = PK10 build and DMA_CFG bits 1 and 0, dec_host.sv:462):

- `asm` holds `pk_n` samples (0 .. 50) from bit 0; a pair's eight go in behind them (`pk_ext`, up to 58 samples).
  With 51 or more the first 51 are written as a beat and the 0 .. 7 left over start the next one
  (dec_host.sv:498-520, 625-639).
- The line's last pair always ends a beat; samples of that pair past the width are zeroed; if samples inside the
  width are left over they go out as one more beat (`pk_tail`) as soon as the write register is free. `pk_beats`
  counts the line's beats so the leftover is written exactly when the line has a beat left.
- Every beat is written whole (`beat_strb` all ones, dec_host.sv:478), so a packed row leaves no unwritten bytes
  inside its beats. Bytes between the row's last beat and the next row (the stride's rotation) are still never
  written; the host zeroes the region once as before (tools/host/xdma.py:54).
- Addresses, the 16-beat and 4 KB burst rules and the auto-flush per superblock row are the engine's own, unchanged:
  only `line_beats` differs.

## 5. The readers

| reader | where | packed |
|---|---|---|
| luma / general reference fetch `u_rf` | rtl/recon_top.sv (ref_fetch instance), rtl/ref_fetch.sv | `req_pk10`: address and beats as in section 3; the line buffer keeps raw beats as before; the writer's row is cut at 10 bits a sample (ref_fetch.sv:367), the lead counted in samples (ref_fetch.sv:494) |
| chroma lane `u_lb` | rtl/mc_lane.sv: its own ref_fetch | the request FIFO carries `pk10` with `fmt16`; the same ref_fetch |
| intra block copy, rows the window has flushed | the same `u_rf`, with the current picture's layout (`cur_planes`, `cur_fmt16`) | `req_pk10 = mc_ibc ? cur_pk10 : ref_pk10` (recon_top.sv, the u_rf instance); dec_host drives `cur_pk10` with the flush's own `pk10` |
| intra block copy, rows still in the window | rtl/fb_fetch.sv reads the frame memory (fb0), not DDR (fb_fetch.sv:1-8) | nothing to change |
| frame-state loader, motion-field projection | rtl/fs_load.sv, rtl/mf_project.sv on the 64-bit channel (dec_top.sv:191-214): segment maps, CDF rows, motion fields | not pictures: nothing to change |
| scaled references, superres | no reader of their own: the stored picture is the upscaled one (`plane_size`: UpscaledWidth, tb/host_regs.py) and a scaled reference is the same ref_fetch request with another position and step | nothing to change; the stride is the stored picture's own, from its slot registers |
| host read-back | `host_regs.unpack_dma` (the only caller of the layout: tb/host_regs.py; decode.py and the benches go through HostDecoder) | `dma_layout` gives the packed stride, `unpack_rows` returns the same `array("H")` rows (numpy on the card's host, one vectorised pass a plane) |
| display (`decode.py --show`, bin/dec.sh) | tools/host/fbshow.py takes the unpacked plane rows (fbshow.py:46) | nothing to change |
| film grain | none: no film grain in rtl/ or tools/host/ (grep) | when it comes as an output-stage block it reads what the host read-back reads |
| bench loaders | tb/test_dec_inter.py `load_slot` (a reference the RTL never flushed) | packs with `host_regs.pack_row` when `packed(hdr)` |

`HostDecoder.identify()` reads CFG bit 3 and sets `host_regs.PK10_BUILD`, so the layout, both format bits and the
read-back follow the image on the card; `decode.py` prints `pk10 0|1` in its decoder line. The benches take
`PK10=1` from the environment (tb/runner.py passes it to the build).

## 6. What the unpack costs

Out-of-context synthesis for xcu200-fsgd2104-2-e (`synth/vivado/run.sh -t <top> -g ...`, FB 11; util.rpt "CLB LUTs" /
"CLB Registers", timing.rpt WNS at the 10 ns clock; no CRITICAL WARNING in any of the logs; ref_fetch at PK10 0 / 1 by the earlier instance on the same file):

| module (generics) | before (d4e12c4) | PK10 = 0 | PK10 = 1 | PK10 = 1 over before |
|---|---|---|---|---|
| ref_fetch, four words (HW8=0) | 12,469 LUT / 1,033 reg / 2 DSP, WNS 7.242 | 12,465 / 1,033 / 2, 7.240 | 13,384 / 1,067 / 3, 7.249 | +915 LUT, +34 reg, +1 DSP |
| ref_fetch, eight words (HW8=1) | 8,582 / 1,020 / 2, 7.496 | 8,582 / 1,020 / 2, 7.496 | 9,072 / 1,020 / 3, 7.496 | +490 LUT, +1 DSP |
| mc_lane (HW8=1; its ref_fetch inside) | 31,971 / 8,430 / 469, 3.298 | 31,971 / 8,430 / 469, 3.298 | 32,460 / 8,431 / 470, 3.298 | +489 LUT, +1 reg, +1 DSP |
| recon_top (FB 11, HW8=1, RCH2=1; both fetchers) | 153,524 / 37,589 / 1,235, 2.467 | 153,596 / 37,607 / 1,235, 2.333 | 154,591 / 37,611 / 1,237, 2.333 | +1,067 LUT, +22 reg, +2 DSP |
| dec_host with dec_top a black box (the register file and the flush) | 7,255 / 9,997 / 0, 7.789 | 7,362 / 9,996 / 0, 7.678 | 9,487 / 10,045 / 1, 6.511 | +2,232 LUT, +48 reg, +1 DSP |

So a fetcher pays about 490 LUT at eight words and 915 at four, plus the divide's DSP; the flush about 2,100 LUT
(the 590-bit packer: 51 + 7 samples behind a variable position) and 1.2 ns of its own slack, still 6.5 ns clear at
10 ns out of context. PK10 = 0 is the netlist of before for ref_fetch at eight words and mc_lane (the same counts
and WNS); ref_fetch at four words differs by 4 LUT, recon_top by 72 LUT / 18 registers and dec_host's shell by
107 LUT / 1 register. Those three were not traced to a cause: the ports are the same and the default build's
behaviour is (section 8), but "identical default netlist" holds only for the first two. Reports were in atium
`~/pk10-synth/` (scratch, removed after this note).

The unpack itself is a constant re-wiring of the raw beats (sample i of a row is bits `[512 (i / 51) + 10 (i mod
51) +: 10]`, constants) and one more input of the row's sample mux; the shifter that picks the patch words from the
row is the one that was there, at four or eight words a clock.

## 7. The what-if (stage 1)

**What was done.** Not a model of the pattern: the read side itself. `ref_fetch` / `mc_lane` were given PK10 first
(commit 6c7497c: the flush still wrote 16-bit samples, `cur_pk10` tied off), and the benches load every 10-bit
reference packed from the model's picture (`test_dec_inter.load_slot`) and set REF_CFG bit 1. The simulated decoder
then issues the packed reads and the frame must still come out "identical". The beats it read equal the census's
packed count on both frames: 1,333,662 (4thTT f12) and 1,235,040 (a-KV f17), the `[rch]` line of every packed log.

**Runs.** `bin/whatif_frame.sh --ramq <tag> --card <clip> <frame> <tag> --image u200-k4b490-5e4978b TS_AXI_OUT=32
[PK10=1] [RCH2=1 TS_AXI_RATE=<cap>] [HW8=1]` on atium `~/openav1-wt-pk10`, logs `logs/whatif-pk10-*.log`; every run
"identical", "TESTS=1 PASS=1", ramq rc=0 and no kill in `ramq events`. The as-built RCH2=1 runs are section 11's of
docs/reference-prefetch.md (`~/openav1-wt-rc2/logs/whatif-rc2m-t12-r1c123.log`, `whatif-rc2-*-r1c123[h].log`), the
as-built RCH2=0 HW8=1 runs `whatif-rc2m-*-r0h.log`. Figures are the "frame clocks (sum B_)" line.

**The caps.** With two channels the bench memory's rate model (`TS_AXI_RATE`, beats a clock for both channels
together) stands for the DDR4 controller. As built 1.23 (section 10.2, 90 MHz). Packed: the twin's two-channel
figure for the packed slice of the same clip at 90 MHz, section 10.7 / `docs/readch_cap.json` on sf-readch: 4thTT
frame 12 packed 9,750 clocks for 11,292 beats = 1.158 -> **1.16**; a-KV frame 12 packed 10,048 for 11,934 = 1.188
-> **1.19** (a-KV frame 17 has no packed slice; frame 12's is used). With one channel no rate model: the twin runs
the packed slices at 0.993-0.995 beats a clock on one channel (section 10.7), and the bench channel hands over one
beat a clock.

**Stop rule.** The as-built RCH2=0 runs, on this branch with PK10 unset: 2,736,607 (`whatif-pk10-t12-r0.log`) and
2,229,992 (`whatif-pk10-a17-r0.log`): reproduced to the clock.

| frame clocks | 4thTT f12 | HW8=1 | a-KV f17 | HW8=1 |
|---|---:|---:|---:|---:|
| card (image k4b490, 90 MHz) | 2,788,645 | | 2,262,640 | |
| RCH2=0 as built | 2,736,607 | 2,707,081 | 2,229,992 | 2,207,200 |
| RCH2=0 packed (`-p-r0`, `-p-r0h`) | 2,398,094 (-12.4 %) | 2,236,996 (-17.4 %) | 1,730,899 (-22.4 %) | 1,528,879 (-30.7 %) |
| RCH2=1 as built, rate 1.23 | 2,518,529 | 2,470,614 | 1,933,437 | 1,900,026 |
| RCH2=1 packed, rate 1.16 / 1.19 (`-p-r1c116[h]`, `-p-r1c119[h]`) | 2,389,547 (-5.1 %) | 2,188,822 (-11.4 %) | 1,730,381 (-10.5 %) | 1,505,051 (-20.8 %) |

(percentages against the as-built run of the same RCH2 and column.) Stage 2's rule, 3 % fewer frame clocks on either
frame with RCH2 = 1, holds on both.

**Two numbers that looked too good, and why they are what they are.**
- a-KV f17 packed RCH2=0 is 1,730,899, the same count as the as-built RCH2=1 run at rate 2.0
  (`whatif-rc2m-a17-r1c20.log`). Both runs end at 1,723,984 tile clocks (their `-perf.csv`) with `M_rf_writer_busy`
  1,426,566: at HW8=0 the four-word patch writer is busy 82 % of the frame and sets the frame once memory keeps the
  line buffers fed; the two runs differ inside (`B_MC_FETCH` 758,712 / 753,561, `M_rf_ring_full` 775,689 / 776,522).
  It is a floor, not a copy: reads 609,908 on one channel in one, 302,723 + 314,132 on two in the other.
- Packed with one channel is as good as packed with two on these frames (HW8=0: 2,398,094 / 2,389,547 and
  1,730,899 / 1,730,381): the packed beats (0.60-0.65 of as built) fit one channel's beat a clock, and the cap of
  1.16-1.19 leaves the second channel little to add until HW8 raises the demand (HW8=1: 2,236,996 / 2,188,822 and
  1,528,879 / 1,505,051; `rate_waits` 216,123 + 289,263 and 215,712 + 298,505 clocks there).

What moved, RCH2=1 as built -> packed: a-KV f17 HW8=0 `B_MC_FETCH` 879,583 -> 752,131, `M_rf_ring_full` 982,340 ->
785,765, `M_rf_waits_data` 126,568 -> 23,802; HW8=1 `B_MC_FETCH` 816,329 -> 512,698, `M_rf_waits_data` 499,375 ->
109,168. 4thTT f12 HW8=1 `B_MC_FETCH` 688,767 -> 458,578, `M_rf_waits_data` 497,504 -> 241,346.

**What this does not model.**
- The controller is one rate figure a layout, measured on 6,000-burst slices of frame 12 of each clip; what the
  packed layout does to DRAM page locality (section 10.7: 3.0 controller clocks a read instead of 7.6 on the
  controller alone) is in that figure only as the slice's average, and the stride the card will use (4,928 with the
  rotation, the twin's slices 4,864) was not on the twin.
- The one-channel packed runs have no controller model at all. Section 10.5 found one channel already below a beat
  a clock on 4thTT's short-burst frames 13 and 25 as built (0.92 / 0.87 at 90 MHz); packed rows are shorter still
  (1.9-2.0 beats a read). The twin's packed one-channel figure (0.993-0.995) is from the frame 12 slices only.
- The flush: in the what-if the references came from the bench, so the write side's fewer beats (76 instead of 120 a
  4K luma row) and its share of the controller are not in these numbers. The bench memory does not make reads wait
  for writes in either layout.
- As in section 11: the as-built RCH2=0 runs are 1.9 % and 1.4 % under the card's own frames. These are not card
  numbers.

## 8. Checks of the RTL (stage 2)

All on atium `~/openav1-wt-pk10` at the flush commit's tree (8169cc1), through ramq, every job rc=0 and no kill in
`ramq events`. Suites are the nightly's own lines, run by `NIGHTLY_ONLY=<regex> NIGHTLY_PAR=2 tools/nightly.sh
pk10-{a,b,c}`; results `logs/nightly-pk10-{a,b,c}.txt`, each ending "DONE rc=0".

| check | line read |
|---|---|
| PK10=1, the fetch alone, four and eight words | "PASS ref_fetch_pk10", "PASS ref_fetch_pk10_hw8" ('units': 400), "PASS mc_lane_pk10", "PASS mc_lane_pk10_hw8" ('scaled': 63, 'warp': 80, 'bd10': 17) |
| PK10=1, 10-bit intra: packed flush read back by the host | "PASS dec_host_bd10_pk10" ('frames': 2) |
| PK10=1, 10-bit inter: flushed packed, fetched back as references | "PASS dec_host_inter_bd10_pk10" ('frames': 8, 'inter_frames': 7, 'ref_loads': 0: no reference came from the bench) |
| the same with RCH2=1, HW8=1, rate 1.16 | "PASS dec_host_inter_bd10_pk10_rate" |
| PK10=1 build on 8 / 10 / 12-bit one-frame streams, and on the 8-bit inter streams | "PASS dec_host_gen_pk10" ('frames': 4), "PASS dec_host_inter_pk10" ('frames': 10, 'inter_frames': 8) |
| PK10=1, intra block copy reading packed rows from DDR (Argon test1583 + test373, 10-bit intra-only, SB128=1; `logs/pk10-i-intra.log`) | "2 identical; TESTS=1 PASS=1 FAIL=0; m_rf_axi_ reads 1398 beats 2009" |
| PK10=1, Argon test4108 (10-bit, intra block copy and inter; `logs/pk10-i-mixed.log`) | "7 identical; TESTS=1 PASS=1 FAIL=0; m_rf_axi_ reads 5301 beats 5301" |
| PK10=1, line ends: widths 17 43 51 52 56 59 97 102 103 110 153 160 at 8 / 10 / 12 bits (the earlier instance's run of the same flush code, 13:00 UTC) | "wfuzz rc=0" |
| host read-back, numpy and plain paths, 13 widths x 2 heights | "unpack_rows: 26 cases, both paths equal pack_row's input" |
| PK10 unset, changed modules | "PASS ref_fetch_unit", "PASS ref_fetch_hw8", "PASS mc_lane_unit", "PASS mc_lane_hw8", "PASS dec_top_small", "PASS dec_host_gen", "PASS dec_host_inter", "PASS dec_host_inter_hw8", "PASS dec_host_inter_rch2", "PASS dec_host_bd10", "PASS dec_host_inter_bd10" |
| PK10 unset, port traces of ref_fetch and mc_lane clock by clock, against d4e12c4 | the same digests: ref_fetch "cycles 73703 digest cae06aee7369ecf3f607ec2106035938" (HW8=1 "70348 ... 476c4038aac45027072d7209040566f5"), mc_lane "131032 ... 3987aec3372171df7782f5a319ec9d1c" ("130630 ... 4a8802f946cec0cb28c0bd7a1039385f") |
| PK10 unset, the two 4K frames | 2,736,607 and 2,229,992 frame clocks, section 7 |
| `tools/check_decl_order.py` on dec_host, dec_top, recon_top, mc_lane, ref_fetch | no output, rc 0 |
| out-of-context synthesis, utilisation before / after | section 6; "CRITICAL WARNING" count 0 in all 15 logs |
| the U200 block design, `build.sh --bd-only --size 4k --te 4 --mhz 90 --hw8 1 --rch2 1 --pk10 0 / 1` | "bd-only pk10=1 rc=0 BD_ONLY_DONE 2 \| decoder: FBX 12 FBY 12 FRAME_WIN 5 fb2 3 SB128 1 TE 4 REF_RING 16 HW8 1 RCH2 1 PK10 1 \| critical warnings 0", and the same with 0 |

Not run: the whole nightly (dec_inter, the corpus, the band suites: the nightly on `next` runs them at merge), the
gate (no port of dec_host changed, so `tools/gate_in_list.txt` on next needs no edit; a PK10=1 netlist replay was
not made), any image. Argon test2542 (10-bit intra block copy) stops in the dec_host bench with "the model has a
previous segment map but no slot area holds one" with PK10 unset as well (`logs/pk10-i-t2542-pk0.log`): the
bench's own limit on that stream, not a packing fault.

## 9. Read in the code, and assumed

Read (file:line above): the flush is the only writer; the two ref_fetch instances and the host are the only readers
of picture samples in DDR; fb_fetch reads the frame memory; fs_load / mf_project read frame state on the other
channel; no film grain exists; fbshow takes unpacked rows; a row a request reads is at most 76 samples
(ref_fetch.sv:57, 239); the stored picture is the upscaled one.

Assumed, not tested here:
- A 10-bit stream with scaled references or superres through a whole PK10 decoder (by the code they are ordinary
  requests, and the mc_lane unit suite runs scaled and warp strips on packed planes; no such stream is in the
  dec_host suites).
- The card: nothing here ran on hardware, and no image was built. The host's numpy read-back of a packed 4K picture
  was not timed on the card's host.
- The caps of section 7 for other clips and frames, and one channel's rate with packed rows on short-burst frames.
- A sequence that changes bit depth between pictures still held as references: one REF_CFG bit covers all slots
  (a new sequence starts with a key frame, so the old slots are not read).
