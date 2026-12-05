# Intra prediction throughput (K60-172, K60-174, K60-173)

Batch 8, branch `k60-ip2` (which holds `k60-ip`). The ranking (docs/batch8-ranking.md) names the intra states of the
reconstruction FSM as the largest group on both 4K clips: R_IP_W 33.6 % of the stage's clocks on taras, R_EDGE 14.6 %,
the CfL states 8.3 %. This note is the design of what was built against them, the cost rules that go with it and what
each step costs in area.

The measure is **clocks saved per frame per gate added**. 4K60 is asked of the RTL as a chip; the FPGA tests it. So
the narrowest datapath that removes the clocks is the first choice, and a wider one has to pay for itself in the
table at the end.

## What bounded the old design

| state | old rule | what set it |
|---|---|---|
| R_EDGE | (w+h)/4 + (w+h) + 4 | every block loaded w + h above and w + h left, the left column one frame-memory read a sample |
| R_IP_W | 6 + setup + w h / 4 | four pixels a clock through the 4-wide write port, for every mode; DC read its edges back (ceil(n/8) + 1) |
| R_CFL_L | (h << ssy)(w << ssx) + 1 | the luma under the block read one sample a clock into a 1024-entry store |
| R_CFL_D, D2 | w h + 1, 1 | the DC prediction written to the picture by the predictor, then read back one sample a clock |
| R_CFL_W | 2 w h + 3 | a subsampling pass and an emit pass, one sample a clock each, written through the 1-pixel port |

Since K60-139 the frame memory has a write port for an aligned run of 16 samples with a per-sample enable (the
residual add's) and a read of the same shape. Everything below uses those two; no memory port was added.

## K60-172: the predictor (rtl/ipred.sv)

`NL` lanes (parameter, 4 or 8; `IP_LANES` on recon_top / dec_top / dec_host, default 4). A lane is one edge-read pair,
one blend and one clip, as before. The output is no longer a group of four but the aligned run of 16 that holds the
group (`out_pix16`, `out_be16`; `run_off` = the block's x in its run): sample m of the run is lane m mod NL, so a
constant row costs no lanes, only enables.

| mode | pixels a clock | datapath |
|---|---|---|
| DC, CfL's DC, H at 180 degrees | 16 (a row of a block up to 16 wide a clock, two clocks for 32, four for 64) | one value on every lane; H reads one left sample a row |
| V at 90 degrees | 2 NL when the block is that wide | the lane's second edge read carries the above sample NL further on, no blend |
| smooth, Paeth, directional (not 90 / 180) | NL | unchanged lane |
| filter-intra | 4 | unchanged (a 4x2 patch every other row) |

Per-block overhead removed: the DC sums are formed while the edges are written (the read-back pass of ceil(n/8) + 1
clocks is one clock, the division), and done is raised with the last group (fixed 6 becomes 5).

Rule (tools/recon_whatif.py `ip_w_clocks`, held block by block by tb/test_ipred.py):

    R_IP_W = 5 + setup + rows * ceil(w / group)      setup: DC with an edge 1; edge filter / upsampling as before

A row a clock for blocks wider than 16 would need a wider write port; it is not built (the port is the frame
memory's, 16 samples).

## K60-174: CfL (rtl/cfl.sv, rewritten)

* The luma is read in aligned runs of 16 and subsampled as it arrives (pair sums along the row, the row pair added,
  the shift). The block keeps only the subsampled values, eight to a word, and their sum. No luma store, no pass
  over it.
* The DC prediction is one value. The predictor forms it (`dc_only`, `dc_out`) and writes no pixels; nothing is read
  back. R_CFL_D and R_CFL_D2 are no longer entered (the names stay: the host reads the counters by index).
* Emit: `EL` pixels a clock (4 or 8, one 6 x 16 multiplier each) into the run of 16, through the same write port.
  The three 1024-entry stores are two 64-word ones.

Rules (`cfl_clocks`; R_CFL_W held block by block by tb/test_cfl.py):

    R_CFL_L = h * max(1, (w << ssx) / 16) * (1 + ssy) + 3
    R_CFL_W = h * ceil(w / EL) + 5
    R_CFL_D = R_CFL_D2 = 0, and the block's R_IP_W has no pixel clocks

An 8x8 chroma block at 4:2:0 took 454 clocks in the four states and takes 40.

## K60-173: edge preparation

Built: **only the samples the prediction reads are loaded** (recon_top `need_ar`, `need_bl`). The above row to w, and
on to w + h only for a directional mode below 90 degrees; the left column to h, and on to h + w only above 180
degrees. tb/test_ipred.py loads the same way and leaves the rest of the edge store stale, so a read beyond would
show. No gates to speak of (two 9-bit counts instead of one).

    R_EDGE = above / 4 + left + 4

Designed, not built: the left column in groups. What bounds it is the source: a column is one frame-memory word a
sample, and the memory is banked by column phase, not by row. The obvious answer, a left-neighbour store (per plane
one sample a picture row, the rightmost sample of every reconstruction write), is **not sound here**: recon_top keeps
two blocks in flight (`blk_ready_q[0:1]`, `pred_done`: the next block's motion compensation writes while the current
block's transform blocks are still being predicted), so the last write to a row is not always the sample at x - 1.
A store that takes only the transform FSM's own writes (prediction, CfL, palette, residual add: strictly in order)
and tags each row with its plane and x, used when the tag equals x - 1 and falling back to the frame memory
otherwise, is sound by construction: a position gets no other write after the FSM's last one until deblocking.
It would give four left samples a clock for neighbours inside the same block and for intra neighbours. It is not
built: R_EDGE would then depend on who wrote the neighbour, which the census does not record, so there is no rule
to hold it to yet. First step if it is wanted: add the left neighbour's writer to tools/tx_census.py and price it.

## Clocks saved per frame against area added

Model (tools/recon_whatif.py on the censuses of both clips, card image u200-k4b790-5de5f28 as "today"), whole clip,
mean per frame of the reconstruction stage; each row on top of the one above it unless it says otherwise.

| step | taras: stage clocks a frame | saved a frame | 4thTT: stage clocks a frame | saved a frame | area added (OOC below) |
|---|---:|---:|---:|---:|---|
| today | 3,175,244 | | 1,935,023 | | |
| predictor, 4 lanes (built_ip4) | 2,578,621 | 596,622 | 1,705,930 | 229,094 | -751 LUT, -19 FF, +1 DSP |
| CfL, 4 pixels a clock (built_cfl4) | 2,330,805 | 247,816 | 1,701,742 | 4,188 | +299 LUT, +590 FF, +9 DSP |
| edges: needed samples only (built_edge) | 2,124,082 | 206,723 | 1,592,047 | 109,695 | not synthesised (two 9-bit counts) |
| alternative: predictor 8 lanes instead of 4 (built_ip8 against built_ip4) | | 69,677 | | 44,557 | +31,907 LUT, +6,902 FF, +35 DSP as written (store fell out of RAM) |
| alternative: CfL 8 pixels a clock (built_cfl8 against built_cfl4) | | 4,590 | | 77 | +235 LUT, +50 FF, +12 DSP |

Directional modes, 8 pixels a clock against 4 with the overhead removed (stage clocks against today, taras / 4thTT):
8 lanes alone 0.861 / 0.904; 4 lanes with the constant rows, V and the overhead removed 0.812 / 0.882; both 0.790 /
0.859. The narrow changes are worth more than the doubling, and the doubling on top of them adds 2.2 % of the stage
for four more lanes. So `IP_LANES` stays 4 and CfL's `EL` stays 4. 16 lanes were not built or priced as a design.

## OOC synthesis (xcu200, 10 ns clock; slack at 90 MHz = WNS + 1.111 ns)

Read from `~/openav1-synth/<top>-<tag>/util.rpt` and `timing.rpt` (all six jobs rc=0, 2026-12-05):

| module | tag | what | LUT logic | LUT memory | FF | DSP | WNS at 10 ns | slack at 90 MHz |
|---|---|---|---:|---:|---:|---:|---:|---:|
| ipred | ip-base | next 5de5f28 | 10,410 | 2,528 | 1,364 | 62 | 3.169 | 4.280 |
| ipred | ip-n4 | this branch, NL = 4 | 9,659 | 2,528 | 1,345 | 63 | 2.285 | 3.396 |
| ipred | ip-n8 | this branch, NL = 8 | 43,614 | 480 | 8,247 | 98 | 2.074 | 3.185 |
| cfl | ip-base | next 5de5f28 | 669 | 1,504 | 180 | 3 | 4.771 | 5.882 |
| cfl | ip-el4 | this branch, EL = 4 | 1,920 | 552 | 770 | 12 | 5.999 | 7.110 |
| cfl | ip-el8 | this branch, EL = 8 | 2,155 | 552 | 820 | 24 | 5.966 | 7.077 |

* The 4-lane predictor is smaller than the one it replaces (751 fewer logic LUTs, one more DSP) and loses 0.9 ns of
  slack, still 3.4 ns clear at 90 MHz. Its clocks are saved for no area.
* The 8-lane predictor as written is not a design to use: 43,614 logic LUTs and 8,247 flip-flops, with the memory
  LUTs down from 2,528 to 480. Part of the edge store has left distributed RAM for flip-flops and muxes (the 2 NL
  read addresses a clock). It passes every simulation. Before NL = 8 is considered again the store has to be
  written so that it stays a RAM, and synthesised again; its 69,677 clocks a frame are not worth this.
* CfL at 4 pixels: 299 more LUTs in all (1,251 more logic, 952 fewer memory), 590 more flip-flops, 9 more DSPs.
  Twelve DSPs for four 6 x 16 multiplies is three each, more than the arithmetic needs: the multiply-round-add-clip
  is being packed into DSPs. Open point for the chip view: write the multiply so it is one multiplier a lane.
* recon_top itself has no before / after job: its change is the predictor's and CfL's write moving to the 16-sample
  port (the 1-pixel port keeps the palette) and two edge counts.

## What is proven, and how to repeat it

| what | how | result read |
|---|---|---|
| predictor against tb/intra_model.py, every block's clocks against the rule, groups inside their run, no pixel twice | `IP_LANES=4\|8 IPRED_ITERS=3000 IPRED_SEED=7 python tb/runner.py ipred` | "OK: 3000 blocks match the model, each in the clocks of the rule (NL 4, R_IP_W 608346 in all)", NL 8: "354106 in all"; TESTS=1 PASS=1 FAIL=0 both |
| CfL against the model (8 / 10 bit, 4:2:0, 4:2:2, 4:4:4, luma cut at the frame edge), clocks against the rule | `CFL_LANES=4\|8 CFL_ITERS=1500 python tb/runner.py cfl` | "OK: 1316 CfL blocks match the model, each in the clocks of the rule (EL 4, R_CFL_W 82716 in all)", EL 8: "1306 ... 45966"; PASS both |
| declaration order, lint | `tools/check_decl_order.py rtl/*.sv`; Verilator lint of dec_top at IP_LANES 4 and 8 | rc=0; "warnings=0 errors=0" both |
| decoder, generated frames (mono, 4:2:0, 4:4:4, 8 / 12 bit) | `TS_SEEDS=4 TS_PERF=1 python tb/runner.py dec_top` | "OK: {'frames': 4, 'tiles': 7, 'blocks': 56, 'txblocks': 2088 ...}" PASS (no CfL block in these) |
| a real frame's states against the model: natural_lf_only_8bit frames 0, 1 | dec_top with TS_PERF, `tools/recon_whatif.py frame <census> <n> --cand tools/recon_candidates/ip/built_edge.json` | EDGE 4436 / 4452 and IP_W 31525 / 32402 in the simulation, the same four numbers from the model; pictures PASS |
| the same on a 1024x576 window of a 4K stream (g6crop_q44 frame 0, 8,178 transform blocks, CfL present) | as above, FBX=11 FBY=10 TS_FRAMES=0 | simulation EDGE 122534, IP_W 171977, CFL_L 4498, CFL_W 4798, no CFL_D; model 122,534 / 171,977 / 4,498 / 4,798 / 0. Pictures: "OK: {frames: 1, tiles: 1, blocks: 2126, txblocks: 8178, pixels: 884736 ...}" TESTS=1 PASS=1 FAIL=0 |
| Argon streams against the reference pictures, model-free (test60 and test7463 with CfL blocks, test6617) | `TS_NOMODEL=1 TS_PERF=1 FBX=12 FBY=9 TS_IVF=<stream> python tb/runner.py dec_top` | TESTS=1 PASS=1 FAIL=0 each; CFL_L counters 208 (test60) and 196 / 120 / 92 (the tiles of test7463) |

Not proven yet (queued behind the image builds): the intra suites on this head (`ip-s2`: the unit benches, dec_top
small / large, dec_host gen / tall / bd10 / inter / inter_argon / cardload, argon_features; log
`logs/nightly-ip-s2.txt`), the card-form 4K frame (`ip-w1`, taras frame 1; then
`python3 tools/recon_whatif.py frame ~/fork/rank/taras-YGehldC-PA 1 --cand tools/recon_candidates/ip/built_edge.json --sim-csv logs/whatif-ip-w1-recon.csv`,
which prints FRAME VERDICT), the nightly and the gate.
