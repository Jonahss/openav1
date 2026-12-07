# Chip figures after layout: the blocks placed (K60-185)

docs/chip-figures.md gives the decoder's clock **before layout**: 370 MHz in Nangate45 at commit 9a5a3ff (2.703 ns,
synthesis and OpenSTA with pin loads only: no wires, no clock tree). This file measures what placement, a clock tree
and global routing take from that, block by block, on the same commit. It does not contain a placed decoder (see
"The whole decoder"), and the memories have no size in it.

All figures are Nangate45, typical corner, OpenROAD 2026-02-17 (the LibreLane 3.0.14 container), commit 9a5a3ff.
Run directories: atium `~/chip/k185/<module>/` (synthesis, and the placement for wire length), `tdc-<module>/`,
`tdn-<module>/`, `td-<module>/` (timing-driven placement: with a clock tree, without, and without
`--keep-nets`), and the experiments named in the text.

## Findings

1. **Placed with timing-driven placement, the blocks keep their pre-layout clock: 0.95 to 1.09 times the
   pre-layout period on eighteen blocks (4 k to 560 k gates), seventeen of them at 1.045 or below.** The worst is
   the deblocking filter `lf_stream` (1.09); the tile engine `tile_syntax` is 1.036, `ipred` 1.043, `coef_rd` 1.037,
   `cfl` 0.977, `msac` 1.014. A clock tree moves that by a percent, global routing by one to two more where it
   was run (`msac`, `cfl`).
2. **The slowest placed block is the tile engine, `tile_syntax`: 2.342 ns (427 MHz) before layout, 2.425 ns
   (412 MHz) placed, 2.402 ns (416 MHz) with its clock tree.** That is faster than the decoder's own pre-layout
   figure, 2.703 ns (370 MHz), which is set by a path from a top-level register into a tile engine. So no
   measured block lowers the decoder below 370 MHz; **what the decoder loses in layout is decided at the top
   level, which is not measured here.** The range is in "The decoder's clock after placement".
3. **The flow as it stood would have given a much worse and wrong answer: 0.99 to 1.38 times** on the same
   blocks (`cfl` 1.38, `coef_rd` 1.29, `tile_syntax` 1.23, 347 MHz). Its global placement ignored timing, on
   netlists whose high-fanout nets are buffered as chains before placement. Those figures are in the table
   beside the timing-driven ones, because they are what the question "what does placement cost" returned first
   and what the earlier "6 to 15 %" in docs/chip-figures.md was measured with. They are a property of the flow,
   not of the RTL.
4. **Two more things in the flow were wrong** (section below): the wire capacitance was half of
   OpenROAD-flow-scripts' value, and the repair at a 1 ns target worked on one endpoint, often a port path. Both
   are corrected in `place.tcl`; the first makes every figure here more pessimistic than the old flow's, the
   second makes before and after comparable.
5. **The two largest blocks are not closed.** `itx2d` (1.8 M gates): 1.998 ns before layout, 2.216 ns (451 MHz)
   timing-driven placed with `repair_design`, 4,186 endpoints still over the 1.817 ns target; the timing repair
   that would bring it down printed no progress in an hour and was stopped, so 1.11 is an upper bound for it.
   `recon_top` (4.1 M gates): 2.212 ns before layout; placed for wire length it is 5.541 ns after
   `repair_design` with 52,491 endpoints open, which is not a clock; timing-driven placement ended twice in an
   internal error of OpenROAD, two hours into each run. **It has no after-placement figure.** Its sub-blocks
   `ipred`, `cfl`, `mc_filt`, `warp_setup`, `ref_fetch`, `itx2d` are in the table.
6. **Memories have no size in any of these figures.** With an assumed size (0.6 um2 a bit) and a crude floorplan
   `lr_stream` goes from 2.219 ns to 2.982 ns (1.33), on a path out of a 663 kbit memory with 0.9 ns of wire.
   That is a floorplan nobody would keep, but it says the memories are where layout can still cost tens of
   percent, and 270 Mbit of them is most of the die.
7. **No placed decoder.** A flat placement fits in memory (about 45 GB) and was started, then stopped after 20
   minutes: it was the old wire-length-only method, `recon_top` had just shown what that returns at this size
   (5.5 ns, not a clock), and its 60 GB reservation was holding another job in ramq's queue. Timing-driven,
   `recon_top`, 37 % of the decoder, does not get through this OpenROAD build (finding 5), so a flat decoder
   was not tried that way. What a whole-decoder figure takes is in "The whole decoder".

## What was run

`bin/chip_synth.sh <module> --lib nangate45` (synthesis, repair, OpenSTA as in docs/chip-figures.md), then
`bin/chip_synth.sh <module> --from place --retarget 0.9 --timing-driven --keep-nets @macros --cts [--route]`
(`synth/chip/place.tcl`); the same without `--timing-driven` for the wire-length-only columns. (Since the merge
review of 2026-12-07 timing-driven placement is the default and the switch is gone; `--wire-length` gives the
wire-length-only placement. The commands quoted in this note are as they were run.) The modules are
the ones behind the worst rows of the decoder's block table, with the decoder's parameters where they differ from
the module's defaults (`tile_syntax` ML2R 6, ML2C 10, MFL2R 5, MFL2C 9, SPL2R 6, SPL2W 6; `itx2d` TW 22, NLANES 2,
ITX_UNROLL 1; `ref_fetch` PK10 1; `recon_top` the decoder's FBX, FBY, ML2R 7, ML2C 10, ITX_LANES 2, ITX_UNROLL 1,
FRAME_WIN 5, REF_RING 16, PK10 1, RCH2 1).

The instance names of the decoder table map to modules as follows: `u_ts/g_e[*].u_ts` is `tile_syntax` (one per
tile engine), in it `u_msac` `msac`, `u_cdf` `cdf_store`, `u_lr` `lr_syntax` (the loop-restoration **syntax**),
`u_blk` `blk_syntax`, `u_coef` `coef_rd`; `u_fc/g_p[*].u_pl/u_lr` is `lr_stream` (the loop-restoration filter), in
it `u_ab0` / `u_ab1` `lr_sgr_ab`, `u_f` `lr_sgr_f`, `u_v` `lr_wiener_v`; `u_feed` is `lf_feed`; `u_rc` is
`recon_top`, in it `g_ws.u_ws` `warp_setup`, `u_ip` `ipred`, `u_itx` `itx2d`, `u_cfl` `cfl`, `u_mc` `mc_filt`,
`u_rf` `ref_fetch`.

### What the figure is

- **The clock of a module is its worst internal path**: neither end at a port; flip-flops and memory macros at
  both ends. A module's ports are registers or logic of its neighbours in the decoder, and where the ports sit on
  the edge of this run's die says nothing about the decoder's. The paths from and to ports are listed beside it
  in the second table (inputs at the clock edge, outputs due at the next), for the unplaced stages only.
- **Before layout, repaired**: the netlist of the block run, re-timed at 0.9 x the clock its worst internal path
  needs as synthesised, with OpenROAD's `repair_timing` run on every endpoint that misses that clock, pin loads
  only. **Placed**, **+ clock tree**, **+ global route**: the same netlist after each stage, repaired the same way at
  the same clock. So before and after are the same repair effort without and with wires, and the ratio is what
  the wires cost. Needed ns = that clock less the worst slack.
- A module run as its own top sees a path that starts in another module only from the port inwards. The
  decoder's worst path (2.703 ns) starts at a register of `dec_host` itself and ends in `lr_syntax` of a tile
  engine, 2.55 ns of it inside `lr_syntax`: in the block run of `tile_syntax` it is a port path (2.346 ns with
  `repair_timing`, which the decoder run did not have).

### What the placement step includes

| step | in the flow | how |
|---|---|---|
| floorplan | yes | square die, 50 % utilisation of the core by cell area, 2 um margin |
| pins | yes | on the die edge, placed by OpenROAD (`place_pins`, metal2 / metal3); not the decoder's positions |
| global placement | yes | `global_placement -density 0.6`; with `--timing-driven` also `-timing_driven` (the resizer re-buffers and the nets of the worst paths are weighted, twice during placement), as OpenROAD-flow-scripts does by default; without it wire length only, which is how the flow stood. **Not** routability-driven in either |
| detailed placement | yes | `detailed_placement` (legal, on rows) |
| wire parasitics after placement | **estimated** | `estimate_parasitics -placement`: a Steiner tree per net over the placed pins, metal3 RC for signals and metal5 for the clock, OpenROAD-flow-scripts' per-layer values (`setRC.tcl`); nothing is extracted |
| repair after placement | yes | `repair_design` (slew, capacitance, fanout 16: buffers), `repair_timing -setup` (sizing, buffering, pin swaps, cloning), detailed placement again |
| clock tree (`--cts`) | yes, as an option | `clock_tree_synthesis` (BUF_X4, sinks clustered), `repair_clock_nets`, the clock **propagated** from there on (insertion delay and skew are in the figures), `repair_timing -setup` again. **No hold repair**: the worst flip-flop to flip-flop hold slack is reported |
| global routing (`--route`) | yes, as an option | `global_route` on metal2-metal10 (clock metal4-metal10) with OpenROAD-flow-scripts' track reductions (half of metal2 / metal3, a quarter above), 10 congestion iterations, congestion allowed; `estimate_parasitics -global_routing` (each net's RC from its routed guide, layer by layer), `repair_timing` with incremental re-routing |
| detailed routing, extraction | **no** | no DRC-clean wires, no coupling capacitance |
| power grid, tap cells, fill | **no** | the tracks a power grid takes are only the global router's flat reductions |
| memory macros | **points** | each memory is a 10 x 10 um abstract with every pin at one corner, placed by the global placer like a large cell; no macro placement, no halo, no real size or timing (`--macro-um2` gives them an assumed size for one experiment, below) |
| IO constraints | none real | input and output delay 0 on an ideal clock; the port paths are left out of the repair and of the figure |
| variation | **no** | one corner (typical), no on-chip variation, no clock uncertainty, no margins |

`place.tcl` writes `place_summary.txt` (a line a stage), `place_path_<stage>.txt` (the worst internal path in full),
`place_resources.txt` (run time and peak memory to each stage; docker runs outside ramq's control group),
`place_skew.txt`; `tools/chip_place.py <dir> ... --paths` prints the tables below.

Warnings in `place.log`, all read, none acted on: `RSZ-0075 makeBufferedNet failed for driver ...` (up to the
message limit of 1,000, all in the repair before placement: the resizer cannot build a buffered net for cells
that have no position yet; it sizes instead); `RSZ-0062 Unable to repair all setup violations` (once a repair
pass: by construction, the clock is set 10 % below what the netlist needs so that every pass has work to do);
`EST-0027 no estimated parasitics` (the first, unplaced, timing: intended); `IFP-0028` (the core corner snapped
to the row grid); `PPL-0015 Macro ... is not placed` (pin placement runs before the point macros are placed with
the cells); `CTS-0179 No paths found for pin .../W0_CLK` (a memory write-clock pin with no timing arc from it in
the placeholder model). The one error is the tool's own, RSZ-2007 / RSZ-2008, below.

## The table

Two printouts of `tools/chip_place.py` put side by side: the runs placed with `--timing-driven` and the runs
placed for wire length only, from the same synthesis and the same pre-layout repair. ns / MHz of the worst
internal path; "/ before" is against the repaired pre-layout figure; the last column says whether the worst path
after timing-driven placement is the one from before layout, and how much of it is buffers.

| module (instance) | kNAND2-eq | flip-flops | memory bits (macros) | before layout: as synthesised, repaired ns / MHz | placed, timing-driven ns / MHz | / before | + clock tree | + global route | placed, wire length only ns / MHz | / before | + clock tree | + global route | core mm2 (utilisation) | worst path, timing-driven placed, against the one before layout |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| tile_syntax (`u_ts/g_e[*].u_ts`) | 467 | 23944 | 12024668 (35) | 2.346, 2.342 / 427 | 2.425 / 412 | 1.036 | 2.402 / 416 |  | 2.885 / 347 | 1.232 | 2.819 / 355 |  | 0.843 (0.506) | another; 11 of 53 cells buffers (0.41 ns of 2.40) |
| msac (`u_msac`) | 29 | 832 | 0 (0) | 1.498, 1.495 / 669 | 1.516 / 660 | 1.014 | 1.505 / 665 | 1.527 / 655 | 1.652 / 605 | 1.105 | 1.623 / 616 | 1.620 / 617 | 0.053 (0.535) | same end, other start; 4 of 35 cells buffers (0.12 ns of 1.49) |
| cdf_store (`u_cdf`) | 4 | 272 | 738492 (2) | 0.492, 0.465 / 2151 | 0.477 / 2094 | 1.027 | 0.490 / 2041 | 0.505 / 1980 | 0.490 / 2039 | 1.055 | 0.508 / 1970 | 0.507 / 1973 | 0.007 (0.546) | another; 0 of 3 cells buffers (0.00 ns of 0.45) |
| lr_syntax (`u_lr` (syntax)) | 10 | 520 | 0 (0) | 2.371, 2.345 / 426 | 2.268 / 441 | 0.967 | 2.269 / 441 |  | 2.369 / 422 | 1.010 | 2.351 / 425 | 2.370 / 422 | 0.018 (0.518) | another; 1 of 45 cells buffers (0.03 ns of 2.24) |
| blk_syntax (`u_blk`) | 162 | 7578 | 24576 (1) | 2.073, 2.055 / 487 | 2.056 / 486 | 1.000 |  |  | 2.206 / 453 | 1.073 | 2.165 / 462 | 2.249 / 445 | 0.294 (0.508) | same end, other start; 7 of 41 cells buffers (0.25 ns of 2.02) |
| coef_rd (`u_coef`) | 125 | 5554 | 221856 (4) | 1.617, 1.514 / 660 | 1.571 / 637 | 1.037 | 1.564 / 639 |  | 1.947 / 514 | 1.286 | 1.908 / 524 |  | 0.223 (0.512) | the same; 6 of 35 cells buffers (0.21 ns of 1.54) |
| lr_stream (`u_pl/u_lr` (filter)) | 367 | 8606 | 765952 (7) | 2.245, 2.241 / 446 | 2.219 / 451 | 0.990 | 2.211 / 452 |  | 2.532 / 395 | 1.130 | 2.523 / 396 |  | 0.635 (0.504) | same end, other start; 6 of 43 cells buffers (0.19 ns of 2.19) |
| lr_sgr_ab (`u_ab0/1`) | 13 | 188 | 2048 (1) | 1.991, 1.832 / 546 | 1.791 / 558 | 0.978 | 1.786 / 560 |  | 1.804 / 554 | 0.985 | 1.792 / 558 | 1.816 / 551 | 0.024 (0.511) | another; 1 of 37 cells buffers (0.03 ns of 1.76) |
| lr_sgr_f (`u_f`) | 112 | 1368 | 0 (0) | 2.264, 2.264 / 442 | 2.216 / 451 | 0.979 | 2.207 / 453 |  | 2.361 / 423 | 1.043 | 2.355 / 425 | 2.385 / 419 | 0.192 (0.515) | another; 9 of 45 cells buffers (0.30 ns of 2.19) |
| lr_wiener_v (`u_v`) | 96 | 586 | 0 (0) | 1.239, 1.128 / 887 | 1.148 / 871 | 1.018 | 1.154 / 867 |  | 1.221 / 819 | 1.083 | 1.202 / 832 | 1.208 / 828 | 0.166 (0.507) | another; 0 of 30 cells buffers (0.00 ns of 1.12) |
| lf_feed (`u_feed`) | 31 | 2413 | 47104 (1) | 2.394, 2.325 / 430 | 2.207 / 453 | 0.949 | 2.195 / 456 |  | 2.435 / 411 | 1.047 | 2.407 / 415 | 2.454 / 408 | 0.052 (0.516) | the same; 7 of 50 cells buffers (0.23 ns of 2.18) |
| lf_stream (deblock) | 306 | 9750 | 423936 (6) | 2.231, 2.199 / 455 | 2.400 / 417 | 1.091 | 2.384 / 419 |  | 2.572 / 389 | 1.169 |  |  | 0.537 (0.502) | another; 9 of 45 cells buffers (0.34 ns of 2.37) |
| cdef_stream (CDEF) | 441 | 14081 | 665856 (8) | 1.999, 1.991 / 502 | 1.950 / 513 | 0.979 | 1.952 / 512 |  | 2.142 / 467 | 1.076 | 2.127 / 470 |  | 0.787 (0.506) | another; 7 of 39 cells buffers (0.28 ns of 1.92) |
| recon_top (`u_rc`) | 4059 | 211391 | 3763104 (80) | 2.212, 2.212 / 452 | no figure: the tool's error, twice |  |  |  | not closed (5.541 after `repair_design`, 52,491 endpoints open; `repair_timing` not run) |  |  |  | 7.095 (0.5) |  |
| warp_setup (`g_ws.u_ws`) | 46 | 1196 | 0 (0) | 2.198, 2.185 / 458 | 2.146 / 466 | 0.982 | 2.146 / 466 |  | 2.230 / 448 | 1.021 | 2.177 / 459 | 2.215 / 451 | 0.081 (0.509) | the same; 1 of 63 cells buffers (0.03 ns of 2.12) |
| cfl (`u_cfl`) | 185 | 16242 | 0 (0) | 1.598, 1.595 / 627 | 1.558 / 642 | 0.977 | 1.546 / 647 | 1.577 / 634 | 2.203 / 454 | 1.382 | 2.209 / 453 |  | 0.322 (0.507) | another; 6 of 33 cells buffers (0.21 ns of 1.53) |
| ipred (`u_ip`) | 412 | 20863 | 0 (0) | 2.162, 2.149 / 465 | 2.240 / 446 | 1.043 |  |  | 2.589 / 386 | 1.205 | 2.577 / 388 |  | 0.740 (0.508) | same end, other start; 10 of 45 cells buffers (0.31 ns of 2.21) |
| itx2d (`u_itx`) | 1817 | 113262 | 1024 (1) | 2.018, 1.998 / 500 | at most 2.216 / 451 (placed with `repair_design`; `repair_timing` stopped unfinished) | at most 1.109 |  |  | not closed (4.383 after `repair_design`; `repair_timing` stopped unfinished) |  |  |  | 3.128 (0.5) | another (`_767607_` to `_857792_`) |
| mc_filt (`u_mc`) | 559 | 19317 | 833280 (29) | 2.098, 2.083 / 480 | 2.049 / 488 | 0.984 |  |  | 2.299 / 435 | 1.104 | 2.283 / 438 |  | 0.984 (0.505) | another; 8 of 41 cells buffers (0.32 ns of 2.01) |
| ref_fetch (`u_rf`) | 106 | 2265 | 32768 (4) | 1.577, 1.461 / 684 | 1.467 / 682 | 1.004 | 1.465 / 682 |  | 1.518 / 659 | 1.039 | 1.503 / 665 | 1.537 / 650 | 0.200 (0.511) | another; 4 of 32 cells buffers (0.11 ns of 1.44) |

The worst internal path of each module, before layout and placed (start and end: the instance and the net its flip-flop drives):

| module | stage | needed ns | start | end | cells | of them buffers | buffers and their wires ns |
|---|---|---:|---|---|---:|---:|---:|
| tile_syntax | before layout, repaired | 2.342 | `_10055_` (DFF_X1 sb_c_o[5]) | `u_lr/_10733_` (DFF_X1 u_lr/st [4]) | 45 | 2 | 0.053 |
| tile_syntax | placed, timing-driven | 2.425 | `u_coef/_123899_` (DFF_X1 u_coef/bwl [0]) | `u_cdf/_2091_` (DFF_X1 u_cdf/fwd_v) | 53 | 11 | 0.413 |
| tile_syntax | placed, wire length only | 2.885 | `u_blk/_87035_` (DFF_X1 cf_tx_type[0]) | `u_cdf/_2362_` (DFF_X1 u_cdf/fwd_next) | 59 | 17 | 0.788 |
| msac | before layout, repaired | 1.495 | `_33528_` (DFF_X1 r8[2]) | `_33454_` (DFF_X1 resp_sym[0]) | 40 | 9 | 0.241 |
| msac | placed, timing-driven | 1.516 | `_33530_` (DFF_X1 r8[4]) | `_33454_` (DFF_X1 resp_sym[0]) | 35 | 4 | 0.122 |
| msac | placed, wire length only | 1.652 | `_33533_` (DFF_X1 r8[7]) | `_33454_` (DFF_X1 resp_sym[0]) | 34 | 3 | 0.102 |
| cdf_store | before layout, repaired | 0.465 | `_2086_` (SRAM cdf_store def_mem 246x1501) | `_2089_` (DFF_X1 fwd_d[0]) | 3 | 0 | 0.000 |
| cdf_store | placed, timing-driven | 0.477 | `_2086_` (SRAM cdf_store def_mem 246x1501) | `_2150_` (DFF_X1 fwd_d[61]) | 3 | 0 | 0.000 |
| cdf_store | placed, wire length only | 0.490 | `_2346_` (DFF_X1 cp_wr) | `_2088_` (DFF_X1 fwd_v) | 7 | 1 | 0.036 |
| lr_syntax | before layout, repaired | 2.345 | `_10786_` (DFF_X1 plane[1]) | `_10785_` (DFF_X1 plane[0]) | 50 | 6 | 0.151 |
| lr_syntax | placed, timing-driven | 2.268 | `_10786_` (DFF_X1 plane[1]) | `_10836_` (DFF_X1 _00004_[0]) | 45 | 1 | 0.029 |
| lr_syntax | placed, wire length only | 2.369 | `_10785_` (DFF_X1 plane[0]) | `_10836_` (DFF_X1 _00004_[0]) | 48 | 4 | 0.104 |
| blk_syntax | before layout, repaired | 2.055 | `u_mvs/_64890_` (DFF_X1 u_mvs/g_p1 [6]) | `u_mvs/_63388_` (DFF_X1 mvs_gmv_col[16]) | 39 | 5 | 0.131 |
| blk_syntax | placed, timing-driven | 2.056 | `u_mvs/_64892_` (DFF_X1 u_mvs/g_p1 [8]) | `u_mvs/_63388_` (DFF_X1 mvs_gmv_col[16]) | 41 | 7 | 0.245 |
| blk_syntax | placed, wire length only | 2.206 | `u_mvs/_64890_` (DFF_X1 u_mvs/g_p1 [6]) | `u_mvs/_63388_` (DFF_X1 mvs_gmv_col[16]) | 43 | 9 | 0.255 |
| coef_rd | before layout, repaired | 1.514 | `_121733_` (DFF_X1 nb_r[25]) | `_121755_` (DFF_X1 ctx_br[1]) | 43 | 15 | 0.352 |
| coef_rd | placed, timing-driven | 1.571 | `_121733_` (DFF_X1 nb_r[25]) | `_121755_` (DFF_X1 ctx_br[1]) | 35 | 6 | 0.207 |
| coef_rd | placed, wire length only | 1.947 | `_121727_` (DFF_X1 col[0]) | `_121756_` (DFF_X1 ctx_br[2]) | 40 | 15 | 0.705 |
| lr_stream | before layout, repaired | 2.241 | `u_f/_141573_` (DFF_X1 u_f/w0_2 [4]) | `u_f/_141316_` (DFF_X1 f_out[95]) | 46 | 10 | 0.276 |
| lr_stream | placed, timing-driven | 2.219 | `u_f/_141581_` (DFF_X1 u_f/w1_2 [4]) | `u_f/_141316_` (DFF_X1 f_out[95]) | 43 | 6 | 0.193 |
| lr_stream | placed, wire length only | 2.532 | `u_f/_141551_` (DFF_X1 u_f/en0_2) | `u_f/_141349_` (DFF_X1 f_out[8]) | 48 | 14 | 0.541 |
| lr_sgr_ab | before layout, repaired | 1.832 | `_16032_` (DFF_X1 q1_s[3]) | `_16105_` (DFF_X1 q2_z[28]) | 41 | 5 | 0.135 |
| lr_sgr_ab | placed, timing-driven | 1.791 | `_16031_` (DFF_X1 q1_s[2]) | `_16104_` (DFF_X1 q2_z[27]) | 37 | 1 | 0.029 |
| lr_sgr_ab | placed, wire length only | 1.804 | `_16030_` (DFF_X1 q1_s[1]) | `_16104_` (DFF_X1 q2_z[27]) | 39 | 6 | 0.168 |
| lr_sgr_f | before layout, repaired | 2.264 | `_141025_` (DFF_X1 w1_2[5]) | `_140712_` (DFF_X1 out[72]) | 41 | 5 | 0.177 |
| lr_sgr_f | placed, timing-driven | 2.216 | `_140994_` (DFF_X1 en0_2) | `_140737_` (DFF_X1 out[49]) | 45 | 9 | 0.298 |
| lr_sgr_f | placed, wire length only | 2.361 | `_141014_` (DFF_X1 w0_2[2]) | `_140736_` (DFF_X1 out[48]) | 54 | 19 | 0.653 |
| lr_wiener_v | before layout, repaired | 1.128 | `_122895_` (DFF_X1 pb[1] [34]) | `_122666_` (DFF_X1 out[60]) | 30 | 0 | 0.000 |
| lr_wiener_v | placed, timing-driven | 1.148 | `_122895_` (DFF_X1 pb[1] [34]) | `_122667_` (DFF_X1 out[61]) | 30 | 0 | 0.000 |
| lr_wiener_v | placed, wire length only | 1.221 | `_123013_` (DFF_X1 pb[0] [32]) | `_122719_` (DFF_X1 out[17]) | 34 | 3 | 0.092 |
| lf_feed | before layout, repaired | 2.325 | `_14792_` (DFF_X1 _00003_) | `_15525_` (DFF_X1 in_vpar[14]) | 54 | 13 | 0.323 |
| lf_feed | placed, timing-driven | 2.207 | `_14792_` (DFF_X1 _00003_) | `_15525_` (DFF_X1 in_vpar[14]) | 50 | 7 | 0.231 |
| lf_feed | placed, wire length only | 2.435 | `_14792_` (DFF_X1 _00003_) | `_15525_` (DFF_X1 in_vpar[14]) | 58 | 18 | 0.519 |
| lf_stream | before layout, repaired | 2.199 | `_42816_` (DFF_X1 b_r[0]) | `g_bh[1].u_f/_32785_` (DFF_X1 g_bh[1].u_f/filt [7]) | 48 | 11 | 0.284 |
| lf_stream | placed, timing-driven | 2.400 | `_42816_` (DFF_X1 b_r[0]) | `g_bh[3].u_f/_32787_` (DFF_X1 g_bh[3].u_f/filt [9]) | 45 | 9 | 0.341 |
| lf_stream | placed, wire length only | 2.572 | `_42816_` (DFF_X1 b_r[0]) | `g_bh[3].u_f/_32787_` (DFF_X1 g_bh[3].u_f/filt [9]) | 55 | 17 | 0.557 |
| cdef_stream | before layout, repaired | 1.991 | `u_dir/_211563_` (DFF_X1 u_dir/sq_r[2] [578]) | `u_dir/_213355_` (DFF_X1 u_dir/cost_r[1] [69]) | 37 | 2 | 0.054 |
| cdef_stream | placed, timing-driven | 1.950 | `_128942_` (DFF_X1 la_blk) | `_128901_` (DFF_X1 adjp_r[3]) | 39 | 7 | 0.276 |
| cdef_stream | placed, wire length only | 2.142 | `u_dir/_211671_` (DFF_X1 u_dir/sq_r[0] [26]) | `u_dir/_213465_` (DFF_X1 u_dir/cost_r[0] [35]) | 43 | 8 | 0.262 |
| recon_top | before layout, repaired | 2.212 | `_225537_` (SRAM recon_top g_mk[1].mem 7x2048) | `_236384_` (DFF_X1 mb_b_pix[25]) | 39 | 4 | 0.100 |
| warp_setup | before layout, repaired | 2.185 | `_53703_` (DFF_X1 dsh[2]) | `_52761_` (DFF_X1 q[2] [0]) | 64 | 3 | 0.083 |
| warp_setup | placed, timing-driven | 2.146 | `_53703_` (DFF_X1 dsh[2]) | `_52761_` (DFF_X1 q[2] [0]) | 63 | 1 | 0.032 |
| warp_setup | placed, wire length only | 2.230 | `_53703_` (DFF_X1 dsh[2]) | `_52788_` (DFF_X1 q[2] [27]) | 62 | 3 | 0.086 |
| cfl | before layout, repaired | 1.595 | `_146609_` (DFF_X1 e_d[2] [1]) | `_147320_` (DFF_X1 out_pix16[25]) | 32 | 4 | 0.107 |
| cfl | placed, timing-driven | 1.558 | `_146595_` (DFF_X1 e_d[0] [3]) | `_147303_` (DFF_X1 out_pix16[8]) | 33 | 6 | 0.208 |
| cfl | placed, wire length only | 2.203 | `_146464_` (DFF_X1 py[0]) | `_146621_` (DFF_X1 e_d[2] [13]) | 43 | 32 | 1.588 |
| ipred | before layout, repaired | 2.149 | `_419500_` (DFF_X1 i2[1]) | `_418707_` (DFF_X1 fi_m_r[1] [431]) | 44 | 8 | 0.241 |
| ipred | placed, timing-driven | 2.240 | `_419499_` (DFF_X1 i2[0]) | `_418707_` (DFF_X1 fi_m_r[1] [431]) | 45 | 10 | 0.311 |
| ipred | placed, wire length only | 2.589 | `_426196_` (DFF_X1 l_fi) | `_425887_` (DFF_X1 s_prep[3] [56]) | 57 | 26 | 1.013 |
| itx2d | before layout, repaired | 1.998 | `_857830_` (DFF_X1 ld_row[56]) | `_858564_` (DFF_X1 st_row[86]) | 40 | 6 | 0.178 |
| mc_filt | before layout, repaired | 2.083 | `_622758_` (DFF_X1 v4_pred[2] [23]) | `_626278_` (DFF_X1 f_d[663]) | 44 | 11 | 0.360 |
| mc_filt | placed, timing-driven | 2.049 | `_626441_` (DFF_X1 v_wt1[4]) | `_626309_` (DFF_X1 f_d[694]) | 41 | 8 | 0.322 |
| mc_filt | placed, wire length only | 2.299 | `_626441_` (DFF_X1 v_wt1[4]) | `_626245_` (DFF_X1 f_d[630]) | 47 | 14 | 0.530 |
| ref_fetch | before layout, repaired | 1.461 | `_124464_` (DFF_X1 q_stride[1]) | `_124392_` (DFF_X1 mul[38]) | 33 | 5 | 0.111 |
| ref_fetch | placed, timing-driven | 1.467 | `_124471_` (DFF_X1 q_stride[8]) | `_124393_` (DFF_X1 mul[39]) | 32 | 4 | 0.114 |
| ref_fetch | placed, wire length only | 1.518 | `_124475_` (DFF_X1 q_stride[12]) | `_124392_` (DFF_X1 mul[38]) | 30 | 4 | 0.128 |

## Three things wrong with the flow as it stood, and what each changes

**1. Wire capacitance.** `place.tcl` took the wire RC from `set_wire_rc -layer metal3` with nothing else set, so
OpenROAD derived it from the technology LEF: metal3 3.57 ohm/um and **0.052 fF/um**. OpenROAD-flow-scripts' platform
file (`flow/platforms/nangate45/setRC.tcl`, read from the repository on 2026-12-06; the sparse clone on atium does
not hold it) sets 3.57 ohm/um and **0.104 fF/um** for metal3. `place.tcl` now sets that file's per-layer values.
Same netlists, same repair, the two wire models:

| module | before layout ns | placed, LEF-derived RC | placed, ORFS RC |
|---|---:|---:|---:|
| msac | 1.495 | 1.546 (1.034) | 1.652 (1.105) |
| lr_wiener_v | 1.128 | 1.157 (1.026) | 1.221 (1.083) |
| cfl | 1.595 | 1.887 (1.184) | 2.203 (1.382) |

(`~/chip/k185/lef-rc/`.) The wire model is the largest single lever on these figures, and it is still a model:
nothing is extracted.

**2. The repair target.** Every run repaired at a 1 ns clock, which no path meets. `repair_timing -repair_tns 0`
then works on the single worst endpoint, and where the worst path of the block run is a port path, the internal
paths get no repair at all. `lr_wiener_v` as the flow stood: 1.239 ns before, 1.383 ns placed with its internal
path untouched (the repair went to an input path), 1.258 ns after the clock-tree stage's second pass. `--retarget
0.9` sets the clock at 0.9 x the worst internal path as synthesised, takes the port paths out, and repairs every
endpoint over that clock, before placement and after. The flow as it stood, for comparison (LEF-derived RC,
`~/chip/k185/old-method/`): `msac` 1.498 -> 1.554 (1.037), `lr_wiener_v` 1.239 -> 1.383 (1.117), `lr_syntax` 2.371 ->
2.341 (0.987), `cfl` 1.598 -> 2.235 (1.398). The option off reproduces the old script's numbers to the last digit
(`msac`: -0.498121 / -0.641992 / -0.553515 in `~/chip/k185/val-msac-old/` and in `old-method/msac/`), and the
scripts as committed, with the later options off (`--timing-driven`, `--keep-nets`, `--macro-um2`, `--place-raw`),
reproduce the `msac` row's nine summary lines exactly (`val-msac-final/` against `msac/`). After the merge review
(timing-driven the default, `--place-raw` and `--no-abc-buffer` removed) the same check was made both ways: see
"Merge review" at the end.

The pre-layout figures of single modules move too: with every endpoint repaired `lr_wiener_v` is 1.128 ns, not
1.239, `lr_sgr_ab` 1.832, not 1.991, `coef_rd` 1.514, not 1.617. The decoder run has no `repair_timing` at all, so
its 370 MHz is the unrepaired figure.

**3. Placement that does not look at timing, on a netlist full of buffer chains.** This is the large one. ABC's
`buffer -N 16` (`synth/chip/abc.script`) and OpenROAD's `repair_design -pre_placement -buffer_gain 4`
(`synth/chip/repair.tcl`) both buffer a high-fanout net as a **chain**: a buffer drives 15 loads and the next
buffer. A net of a few hundred loads becomes ten to twenty buffers in series. Before placement a link costs
0.03 ns. `global_placement` as `place.tcl` called it minimises wire length only, so the links of a chain land
wherever their loads are, and placed, each link is also a wire across the block (`cfl`'s worst placed path: 32 of
its 43 cells are buffers, 1.59 of 2.18 ns; `ipred` 26 of 57, 1.01 ns; `coef_rd` 15 of 40, 0.71 ns). The repair
after placement sizes and re-buffers endpoint by endpoint and does not undo it.

`--timing-driven` calls `global_placement -timing_driven`, which is what OpenROAD-flow-scripts does by default:
twice during placement the resizer removes the buffers, re-buffers the nets from the cells' current positions, and
the placer weights the nets of the worst paths. Same netlists, same clock, same repair afterwards:

| module | before layout ns | placed, wire length only ns (ratio) | placed, timing-driven ns (ratio) | buffers on the worst placed path: wire length only / timing-driven |
|---|---:|---:|---:|---|
| tile_syntax | 2.342 | 2.885 (1.232) | 2.425 (1.036) | 17 of 59 cells buffers (0.79 ns of 2.85) / 11 of 53 cells buffers (0.41 ns of 2.40) |
| msac | 1.495 | 1.652 (1.105) | 1.516 (1.014) | 3 of 34 cells buffers (0.10 ns of 1.62) / 4 of 35 cells buffers (0.12 ns of 1.49) |
| cdf_store | 0.465 | 0.490 (1.055) | 0.477 (1.027) | 1 of 7 cells buffers (0.04 ns of 0.46) / 0 of 3 cells buffers (0.00 ns of 0.45) |
| lr_syntax | 2.345 | 2.369 (1.010) | 2.268 (0.967) | 4 of 48 cells buffers (0.10 ns of 2.34) / 1 of 45 cells buffers (0.03 ns of 2.24) |
| blk_syntax | 2.055 | 2.206 (1.073) | 2.056 (1.000) | 9 of 43 cells buffers (0.26 ns of 2.17) / 7 of 41 cells buffers (0.25 ns of 2.02) |
| coef_rd | 1.514 | 1.947 (1.286) | 1.571 (1.037) | 15 of 40 cells buffers (0.71 ns of 1.92) / 6 of 35 cells buffers (0.21 ns of 1.54) |
| lr_stream | 2.241 | 2.532 (1.130) | 2.219 (0.990) | 14 of 48 cells buffers (0.54 ns of 2.50) / 6 of 43 cells buffers (0.19 ns of 2.19) |
| lr_sgr_ab | 1.832 | 1.804 (0.985) | 1.791 (0.978) | 6 of 39 cells buffers (0.17 ns of 1.77) / 1 of 37 cells buffers (0.03 ns of 1.76) |
| lr_sgr_f | 2.264 | 2.361 (1.043) | 2.216 (0.979) | 19 of 54 cells buffers (0.65 ns of 2.33) / 9 of 45 cells buffers (0.30 ns of 2.19) |
| lr_wiener_v | 1.128 | 1.221 (1.083) | 1.148 (1.018) | 3 of 34 cells buffers (0.09 ns of 1.19) / 0 of 30 cells buffers (0.00 ns of 1.12) |
| lf_feed | 2.325 | 2.435 (1.047) | 2.207 (0.949) | 18 of 58 cells buffers (0.52 ns of 2.41) / 7 of 50 cells buffers (0.23 ns of 2.18) |
| lf_stream | 2.199 | 2.572 (1.169) | 2.400 (1.091) | 17 of 55 cells buffers (0.56 ns of 2.55) / 9 of 45 cells buffers (0.34 ns of 2.37) |
| cdef_stream | 1.991 | 2.142 (1.076) | 1.950 (0.979) | 8 of 43 cells buffers (0.26 ns of 2.11) / 7 of 39 cells buffers (0.28 ns of 1.92) |
| warp_setup | 2.185 | 2.230 (1.021) | 2.146 (0.982) | 3 of 62 cells buffers (0.09 ns of 2.21) / 1 of 63 cells buffers (0.03 ns of 2.12) |
| cfl | 1.595 | 2.203 (1.382) | 1.558 (0.977) | 32 of 43 cells buffers (1.59 ns of 2.18) / 6 of 33 cells buffers (0.21 ns of 1.53) |
| ipred | 2.149 | 2.589 (1.205) | 2.240 (1.043) | 26 of 57 cells buffers (1.01 ns of 2.56) / 10 of 45 cells buffers (0.31 ns of 2.21) |
| mc_filt | 2.083 | 2.299 (1.104) | 2.049 (0.984) | 14 of 47 cells buffers (0.53 ns of 2.26) / 8 of 41 cells buffers (0.32 ns of 2.01) |
| ref_fetch | 1.461 | 1.518 (1.039) | 1.467 (1.004) | 4 of 30 cells buffers (0.13 ns of 1.49) / 4 of 32 cells buffers (0.11 ns of 1.44) |

What I tried before finding this, and what it showed (all `tile_syntax` / `coef_rd`, placed ns):

| run | tile_syntax | coef_rd |
|---|---:|---:|
| the flow as it stood, with points 1 and 2 corrected | 2.885 | 1.947 |
| `--no-abc-buffer` (no ABC buffering; OpenROAD's before placement only) | 2.891 | 2.007 |
| `--place-raw` (the synthesis netlist of the row above, no buffer at all before placement, everything after) | 2.795 | not run |
| `--timing-driven` | 2.425 | 1.565 |

Leaving ABC's buffering out changes nothing, because OpenROAD's makes the same chains; buffering only after an
untimed placement gains 3 %. The placement has to see timing while the buffers are rebuilt. `--place-raw` and
`--no-abc-buffer` were the switches of these experiments; they were removed in the merge review (2026-12-07) and
are in commit 418f892 (branch k60-lay) for anyone who wants to repeat them.

**4. OpenROAD ends in an internal error during timing-driven placement with the point macros.** With timing-driven placement,
`tile_syntax`, `lr_stream` and `itx2d` ended with `[CRITICAL RSZ-2008] buffering pin <a gate's output>: wire step
options empty` in the first timing pass (the same message, RSZ-2007, ended `cfl`'s global-route repair). Options
did not help (`-keep_resize_below_overflow 0`, `-timing_driven_net_reweight_overflow 30`: the same pin), keeping
the named net out moved the error to the next one. The nets named each drive two or three large buffers at the
head of a buffer tree (`cy_we`, a memory's write enable, in `lr_stream`). Two things make the error go away: the
memories with a size and spread pins (`--macro-um2`, tried on `lr_stream`), or `--keep-nets @macros`, which marks
the nets on memory inputs `dont_touch` for the global placement only (every timing-driven row of the table
except `blk_syntax`, `ipred` and `mc_filt`, which were run without it and did not need it). So
the trigger is the 10 um memory abstracts with every pin on one point; how, I did not establish. `coef_rd`,
`mc_filt` and `blk_syntax` have memories and ran without it. `--keep-nets @macros` is a way round a tool error,
not a fix: the nets into memories are then the one thing the timing passes do not re-buffer (the repair after
placement does).

## Clock tree and global routing

The clock tree is OpenROAD's (TritonCTS: BUF_X4, sink clustering), built after the placed repair, with the clock
then propagated. On the timing-driven placements it changes the period by -1.0 % to +0.5 % (+2.7 % on `cdf_store`,
whose whole path is 0.5 ns; the improvements are the extra repair pass after it). Reported latency of the worst
path's two ends and their difference (`place_skew.txt`), timing-driven runs:

| module | launch / capture latency ns | skew ns | worst hold slack, flip-flop to flip-flop ns |
|---|---:|---:|---:|
| msac | 0.16 / 0.15 | 0.01 | 0.104 |
| lr_syntax | 0.13 / 0.12 | 0.01 | 0.095 |
| warp_setup | 0.19 / 0.16 | 0.03 | 0.102 |
| cfl | 0.29 / 0.25 | 0.03 | 0.081 |
| lr_sgr_f | 0.22 / 0.19 | 0.03 | 0.079 |
| ref_fetch | 0.21 / 0.25 | -0.04 | 0.085 |
| coef_rd | 0.29 (a memory's clock pin) / 0.27 | 0.03 | 0.073 |
| lf_stream | 0.38 (a memory) / 0.31 | 0.08 | 0.095 |
| lr_stream | 0.39 (a memory) / 0.31 | 0.08 | 0.063 |
| tile_syntax | 0.37 / 0.58 (a memory's clock pin) | -0.21 | 0.085 |

Hold is met on every block without repair (flip-flop to flip-flop; the memories' hold is not modelled). The
largest skews are between flip-flops and memory clock pins, which the tool balances as separate trees; with real
macros that insertion delay is the macro's own and this number means little.

Global routing, on the timing-driven placements of three of the four blocks asked for (the fourth, the loop
restoration filter `lr_stream`, has seven memories: see below) and on the wire-length-only placements of ten:

| module | placement | routing usage | overflow (tracks) | routed ns | routed / placed |
|---|---|---:|---:|---:|---:|
| msac | timing-driven | 30 % | 0 | 1.527 | 1.007 |
| cfl | timing-driven | 39 % | 0 | 1.577 | 1.012 |
| cdf_store | timing-driven | 24 % | 3,020 (the two memories' pins) | 0.505 | 1.059 |
| lr_syntax | wire length only | 21 % | 0 | 2.370 | 1.000 |
| lr_sgr_ab | wire length only | 20 % | 0 | 1.816 | 1.007 |
| warp_setup | wire length only | 29 % | 0 | 2.215 | 0.993 |
| lf_feed | wire length only | 32 % | 0 | 2.454 | 1.008 |
| msac | wire length only | 35 % | 0 | 1.620 | 0.981 |
| lr_wiener_v | wire length only | 42 % | 0 | 1.208 | 0.989 |
| lr_sgr_f | wire length only | 45 % | 0 | 2.385 | 1.010 |
| blk_syntax | wire length only | 60 % | 14 | 2.249 | 1.019 |
| ref_fetch | wire length only | 127 % | 549,612 | 1.537 | 1.013 (not a routable result) |
| cfl | wire length only | 72 % | 1,872 | 2.587 before repair | 1.17; then `[CRITICAL RSZ-2007] buffering pin ...: wire step options empty` |
| ipred | wire length only | not finished | 17 extra iterations in 40 minutes, overflow left, stopped | - | - |

`cfl` is the instructive row: the same netlist asks for 72 % of the tracks and overflows when placed for wire
length with its buffer chains, and 39 % with none over when placed timing-driven. `ref_fetch`'s wire-length-only
placement asks for more tracks than the die has at 50 % utilisation; it was not routed again timing-driven. With
point macros every pin of a memory is in one routing cell, which congests by construction (`cdf_store`'s overflow;
`coef_rd`'s wire-length-only routing was stopped after 26 minutes and 15 extra iterations), so blocks with
memories were not routed: a routed figure for them needs the memories' real pins.

Run time: a clock tree adds 10 to 40 % to a placement run; global routing adds little where it is clean and tens
of minutes where it is congested. Both options are sensible up to a few hundred thousand cells.

## Memories with a size

One experiment, not part of the table. `--macro-um2 0.6` gives every memory an area of 0.6 um2 a bit plus 1,000
um2 (an **assumed** figure for a 45 nm compiled memory; no memory compiler was run), a 2:1 shape, pins spread on its
top and bottom edges on metal4, and routing blockage on metal1 to metal4. The macros are packed in shelves at the
bottom of the die and fixed, the rows under them cut with a 4 um halo, and the cells placed in what is left.
OpenROAD's own macro placer (`rtl_macro_placer`) ends with a segmentation fault on these flat netlists (signal 11 in
`par::ILPPartitionInst`), which is why the packing is `place.tcl`'s own and crude.

| module | memories | placement | core mm2, points / sized | placed ns, points | placed ns, sized |
|---|---|---|---:|---:|---:|
| coef_rd | 4, 221,856 bits | wire length only | 0.223 / 0.497 | 1.947 | 1.951 |
| lr_stream | 7, 765,952 bits | timing-driven | 0.635 / 1.568 | 2.219 | 2.982 |
| tile_syntax | 35, 12,024,668 bits | wire length only | 0.843 / 15.4 | 2.885 | not reached: 71.9 ns placed before repair; `repair_design` had not finished its first pass after 10 minutes, stopped |

`coef_rd`'s clock does not move when its four memories take half the die: its worst path is logic to logic.
`lr_stream`'s does: its worst path becomes one out of the 1,296 x 512 column memory (`cy_mem`, 0.4 mm2 under this
assumption) with 0.92 ns of wire in it, 2.982 ns against 2.219 ns. `tile_syntax` is the extreme: its 12 Mbit
(the CDF stores and the above-row context) are 7.2 mm2 of the 7.7 mm2 placed, on a die almost 4 mm on a side at
50 % utilisation; the wire-length placement spreads the logic over it, and the result before repair is a wire-length figure, not a clock.

The shelf packing is not a floorplan anyone would keep, and the 0.6 um2 a bit is a guess. What the experiment
shows is the direction and the size of what is missing: a sensible answer needs a floorplan made by hand or by a
working macro placer (memories in a ring or a block, logic in a compact region, the memory's pins facing its
logic), and a memory model with real access times. That is step 1 of the hierarchical flow below, and it is
**not done**. Every figure in the table is therefore **logic placed as if the memories had no area**.

## The decoder's clock after placement: a range

What is measured, in the order it bounds the decoder:

1. **Before layout the decoder needs 2.703 ns (370 MHz)**, on a path that starts at a register of `dec_host` and
   ends in `lr_syntax` of a tile engine (docs/chip-figures.md; no `repair_timing` in that run).
2. **No placed block is slower than that.** With timing-driven placement the slowest placed block is
   `tile_syntax` at 2.425 ns (412 MHz), 2.402 ns (416 MHz) with its clock tree; `itx2d` is at most 2.216 ns;
   `recon_top` has no figure. So the blocks do not pull the bound below the pre-layout figure: **the bound from
   above stays 370 MHz**, set by a path that is not inside any block of the table.
3. **Blocks placed with timing-driven placement keep their pre-layout clock within -5 % to +9 %** (eighteen
   blocks, 4 k to 560 k gates; seventeen of them at +4.5 % or better, `lf_stream` the one at +9 %), a clock
   tree changes that by about a percent either way, and global routing costs 1 to 2 % where it was run on such
   a placement (`msac`, `cfl`).
4. **Two things measured here cost 30 to 40 % when done badly**: placement that ignores timing (1.38 on `cfl`,
   1.29 on `coef_rd`, 1.23 on `tile_syntax`), and memories with a size on a crude floorplan (1.33 on `lr_stream`).

From that, for the decoder after placement, clock tree and global routing, typical corner (all three lines are
estimates; none is a measurement of the decoder):

- **If the top level behaves as the blocks do** under timing-driven placement on its own worst path (0 to 6 %
  with routing): **350 to 370 MHz**. At the worst block's 9 % plus routing it is 333 MHz. This extrapolates
  from blocks of up to 560 k gates to a top level whose wires cross a die that also holds 270 Mbit of memory;
  nothing here measures a top-level wire.
- **If the top level is floorplanned badly**, the block evidence says what that looks like: 1.3 to 1.4 times,
  **265 to 285 MHz**.
- So the range this file supports is **about 270 to 370 MHz**. 370 MHz is the pre-layout figure: some blocks came out up
  to 5 % faster placed than before layout (more repair passes), so it is not a hard ceiling, but it takes RTL or
  a timing repair of that top-level path to move it, not layout. 270 MHz is not a floor, only the worst that
  was seen happen to a block. Where in the range the decoder lands is decided by the top-level floorplan and
  the real memories, which is exactly the part not run.

Two things could move the ceiling itself. Downwards: a block not in the table, or `recon_top`'s glue between its
sub-blocks, which has no figure. Upwards: the decoder run has no `repair_timing`, and the
block runs gain 0 to 9 % from it before layout (`lr_syntax`, where that path ends: 2.371 to 2.345 ns), so the
2.703 ns is probably not final either. That is a pre-layout question for docs/chip-figures.md, not a layout one.

## The whole decoder

The decoder's netlist is 5,994,058 cells and 1,125 memory macros (10.75 M NAND2-equivalents of logic, 270 Mbit).

**What the block runs say about a flat run** (`place_resources.txt` of each run; OpenROAD's peak resident memory and
the seconds from the start of `place.tcl`):

| run | cells | placement | netlist read | placed, before timing repair | placed and repaired | + clock tree |
|---|---:|---|---|---|---|---|
| tile_syntax | 266 k | wire length only | 1.0 GB | 603 s, 2.1 GB | 2,018 s, 2.2 GB | 2,851 s, 2.2 GB |
| tile_syntax | 266 k | timing-driven | 1.0 GB | 1,062 s, 2.6 GB | 1,630 s, 2.6 GB | 2,391 s, 2.6 GB |
| itx2d | 906 k | wire length only | 3.1 GB | 3,894 s, 6.3 GB | stopped 45 min into `repair_timing`, 7,452 endpoints open | - |
| itx2d | 906 k | timing-driven | 3.1 GB | 5,638 s, 8.1 GB | stopped 63 min into `repair_timing`, 4,186 endpoints open | - |
| recon_top | 2,221 k | wire length only | 7.4 GB | 3,535 s, 15.6 GB | stopped at the first line of `repair_timing`, 52,491 endpoints open | - |
| recon_top | 2,221 k | timing-driven | 7.4 GB | `[CRITICAL RSZ-2008]` at 6,994 s in the first timing pass; again (RSZ-2007, another net) at 7,258 s with the first net kept out | - | - |
| decoder | 5,994 k | wire length only | 21.5 GB (measured) | est. 42 to 45 GB, 1.5 to 3 h | not estimable | - |

(Of the seconds to "placed, before timing repair", 3,350 for `itx2d` and 2,050 for `recon_top` are the repair
before placement.) Memory is 7 to 9 kB a cell through placement and a clock tree (17 to 20 kB with global
routing), so memory is not the obstacle: a flat decoder placement fits in 100 GB. The obstacles are these:

- **Placed for wire length, the figure is not a clock.** `tile_syntax` is 3.646 ns placed before repair and
  2.885 ns after; `itx2d` 5.465 ns before (4.383 after `repair_design` alone), `recon_top` 12.321 ns before (5.541
  after `repair_design`). Those measure buffer chains laid out by a placer that does not see them. A decoder run
  of this kind would print a number of that kind.
- **Timing-driven, the placement itself is good and the tool does not get through.** `itx2d` comes out of
  timing-driven placement at 2.216 ns against 1.998 ns before layout, with no timing repair at all. `recon_top`
  ended twice in the first timing pass with the internal error of point 4 above, two hours into each run and
  on a different net each time (`--keep-nets @macros`, then that and the net named): no result. The decoder is 2.7 times `recon_top`.
- **`repair_timing` does not end at this size.** `tile_syntax` (266 k cells) takes 24 minutes of it with 1,051
  endpoints over the clock (placed for wire length) and 9 minutes with 351 (timing-driven); `itx2d` (906 k cells, 4,186 endpoints after timing-driven
  placement) printed nothing in an hour, twice. It is single-threaded and works endpoint by endpoint. The
  blocks' figures in the table are after this repair; a decoder figure without it is not comparable to them.
- **The memories.** 270 Mbit at an assumed 0.6 um2 a bit is about 160 mm2 of memory beside 9.5 mm2 of cells. A
  flat placement with 10 um point macros places the logic as if the memories were not there; every path between
  logic and a memory, and every path between blocks that the memories would push apart, comes out short. The
  frame store and the line buffers would not sit on this die in this form in a real floorplan either.

A flat run was started all the same (`k185-decoder`, 60 GB reserved, the old method: 1 ns clock, wire-length
placement, `repair_design`, one-endpoint `repair_timing`), on the estimate that it fits. It read the netlist
(21.5 GB) and was 20 minutes into the initial placement when I stopped it, for two reasons: `recon_top` had by
then shown that the line it would reach means little, and its 60 GB reservation was keeping another job (a
whole-decoder synthesis, 80 GB) waiting in ramq. **No whole-decoder placement result exists**, and by the above I
do not think a flat one is worth another attempt with this tool build.

**The hierarchical alternative, and what it would measure.**

1. Give the memories a size and pins: real abstracts (OpenROAD-flow-scripts ships `fakeram45` LEF / lib for
   Nangate45; a memory compiler's if there is one) for the 1,125 macros, or the 51 distinct shapes among them.
   `--macro-um2` here is the stand-in for this step and already shows what breaks (next section).
2. Harden each block of the table on its own floorplan with its pins placed where its neighbours are: placement,
   clock tree, repair, global route, as in this file, with the memories as placed macros. Write each block's
   timing model (`write_timing_model`) and abstract (`write_abstract_lef`). `itx2d` and `recon_top` need to be cut
   below the size where `repair_timing` ends in an hour: by this file, about 500 k cells (`mc_filt`, 344 k cells,
   is placed and repaired in 31 minutes).
3. Place the top with the hardened blocks and the big memories as macros, and time it with the blocks' models.

That measures what nothing here does: **the wires between blocks** (the decoder's own worst path before layout
starts at a top-level register and fans out to `lr_syntax` in four tile engines), the top-level clock tree's skew
between blocks, and the area the die really has. It costs the pin placement and floorplan of some twenty blocks:
days of flow work, not a run. It is also how such a chip would be built.

## Not covered, not proven

- **The decoder's clock after layout is not measured.** The table bounds it from above by one block and says how
  much blocks of each kind lose; it does not contain the top level.
- **`itx2d` has an upper bound only and `recon_top` no figure** (finding 5), and `recon_top`'s own glue (the
  paths between `ipred`, `itx2d`, `cfl`, `mc_filt`) is therefore not covered either.
- **Top-level wires**: any path that crosses between the blocks of the table, including the decoder's worst
  path before layout.
- **Memories**: placeholder timing (0.305 ns clock to output, 0.050 ns setup) and no size. With an assumed size
  the flow does not yet give a comparable figure (section above).
- **Routing**: no detailed routing and no extraction anywhere; the wire model is a Steiner tree (or a global-route
  guide) with one RC a layer. Three of the blocks do not route cleanly at 50 % utilisation and would need a larger
  floorplan, with longer wires.
- **Placement**: one seed, one density (0.6), one utilisation (50 %), a square die. Timing-driven placement is
  not routability-driven here; `ref_fetch` and `ipred` were congested when placed for wire length and were not
  routed again.
- **A tool error stands behind the timing-driven figures of blocks with memories** (`--keep-nets @macros`), and
  stopped `recon_top` altogether.
- **Clock**: block-level trees only; no hold repair (none was needed between flip-flops; memories' hold is not
  modelled); no uncertainty, no jitter.
- **Corners and margins**: typical corner only. Sign-off at the slow corner with on-chip variation is commonly
  quoted as 20 to 30 % below typical; nothing here measures it.
- **Power grid, tap cells, fill, antenna, DRC**: none.

## Re-running

```
# on atium, in a checkout with toolchain/ (bin/wt_setup.sh); every run through ramq
ramq run - --base-gb 6 --per-worker-gb 0 --max-width 1 --label chip-synth --name syn-cfl --detach --log cfl.log -- \
    bin/chip_synth.sh cfl --lib nangate45 --out ~/chip/k185/cfl
ramq run - --base-gb 6 --per-worker-gb 0 --max-width 1 --label chip-synth --name pl-cfl --detach --log cfl-pl.log -- \
    bin/chip_synth.sh cfl --lib nangate45 --out ~/chip/k185/cfl --from place --retarget 0.9 \
        --keep-nets @macros --cts --route            # timing-driven; --wire-length for the placement that is not
python3 tools/chip_place.py ~/chip/k185/cfl ~/chip/k185/msac --paths
```

Run time on atium (one thread each; OpenROAD's placement and repair are not parallel here): a block under 100 k
gates is placed and repaired in 2 to 10 minutes, 200 k to 500 k gates in 15 to 50 minutes, with a clock tree about
a quarter more. Memory is 7 to 9 kB a cell (20 kB with global routing); docker runs outside ramq's accounting, so
ramq's own "peak" line reads 0.0 GB and `place_resources.txt` holds the real figure.
