# A faster inverse transform (K60-135)

Written 2026-12-02 on branch `itx-fast` (from `next` e86c06e). `R_ITX_W`, the transform FSM waiting for `rtl/itx2d.sv`,
is the largest state of the reconstruction stage that is not idle on every hard 4K clip (card counters, image
u200-k4b490-5e4978b: 24.3 % of the FSM's clocks on 4thTTlsnjFo, 30.2 % on taras-YGehldC-PA, 15.3 % on SwSsKM61Bi4).
This note says where those clocks are, ranks what could remove them, describes what was built on the branch and what
the next design should be.

Three kinds of number appear. **Card**: the per-frame state counters of the image above
(`~/measure4k/recon_<clip>_u200-k4b490-5e4978b.csv`). **Model**: the cost model `tools/recon_whatif.py` over the
per-block census of the whole clip. **Simulation / synthesis**: the unit bench, the decoder suites, Vivado out of
context. Nothing here was run on the card and nothing predicts fps.

## Summary

| | R_ITX_W, % of today (4thTT / taras / SwSs) | stage clocks, % of today | what it is |
|---|---:|---:|---|
| T, on the card | 100 / 100 / 100 (325.8 / 490.5 / 100.5 M) | 100 / 100 / 100 (723.3 / 1196.0 / 231.9 M) | |
| **B, built on this branch** | **54.2 / 46.6 / 49.4** | 79.4 / 78.1 / 78.1 | `itx2d` v6: pipelined engine pass, scalar chain for one coefficient, flat column pass. Engine untouched. +1.2 % LUTs out of context, 10 ns met |
| B + handshake | 52.6 / 45.0 / 47.9 | 77.9 / 76.8 / 76.8 | three one-clock states around the block removed (needs `recon_top`) |
| B + handshake + a second engine | 38.0 / 32.4 / 32.8 | 71.4 / 71.6 / 70.3 | a second `itx_lvl` (17.7k LUTs, 128 DSPs) |
| **UA + D + F + H, the recommended next design** | **28.4 / 23.5 / 21.6** | 67.0 / 68.0 / 65.4 | the level engine replaced by unrolled networks, one vector a clock; about the LUTs of today's block, about 300 more DSPs |
| the same with a register every second level | 24.8 / 20.5 / 18.9 | 65.4 / 66.7 / 64.2 | |

(model; stage clocks = every R_ state but R_IDLE.)

1. **The column pass is the cost: 74-82 % of R_ITX_W** (model, section 2), and within it the level engine working
   through `w` columns `64 / N` at a time with a fixed 3 + 2 G clocks of overhead a group. 32x32, 16x16 and 64x64
   blocks are 76-87 % of the clocks. The row pass is 16-23 % since the extent-rows change, the three clocks outside
   the passes 2.2-2.5 %.
2. **Built (B): about half of R_ITX_W gone inside `itx2d`, engine tables untouched.** The unit bench holds every block's
   clocks to the cost rule, so the model's B row is the RTL's behaviour, not an estimate of it.
3. **The level engine itself is then the limit**: 16 column groups of a 32x32 block take 8 levels each whatever the
   wrapper does. A second engine removes about 30 % of what is left for 17.7k LUTs. An **unrolled network** (every level
   its own hardware, a register between levels, one vector a clock, which is exactly what the transpose memory can
   deliver) removes the levels from the per-vector cost altogether, and by the out-of-context numbers it is no larger
   in LUTs than the folded engine, whose area is its multiplexers: section 7. That is the design to build next.
4. **A saving in the stage is frame time only where the stage sets the pace** (section 5): of B's modelled saving,
   70 % (4thTT), 89 % (taras) and 58 % (SwSs) falls in frames that idle less than half their clocks on the card.

## 1. Method, and the check against the card

- Census: `tools/tx_census.py blocks <clip.ivf> <prefix>`, one record a transform block. 4thTTlsnjFo and SwSsKM61Bi4:
  `~/fork/run15/` (K60-136). taras-YGehldC-PA: made here, `~/itx/taras-YGehldC-PA.{bin,jsonl}`, 261 frames, 7,149,263
  blocks, ramq `itx-census-taras` rc=0 in 3216 s.
- Cost rules: the header of `tools/recon_whatif.py`. `--base tools/recon_candidates/T_landed.json` is the design of
  the image whose counters are read. New rules for this ticket: `itx_pipe`, `itx_dc` / `itx_dc_rect`, `itx_col_flat`,
  `itx_fixed`, `dq_tail`, `itx_engines`, `itx_load_k` / `itx_store_k`, `itx_unrolled`, `itx_row_hidden`.
- `tools/itx_breakdown.py` prints everything below; its whole output is `docs/itx-fast-tables.md`.

      python3 tools/itx_breakdown.py ~/fork/run15/4thTTlsnjFo ~/itx/taras-YGehldC-PA ~/fork/run15/SwSsKM61Bi4 \
        --recon-csv-dir ~/measure4k --image u200-k4b490-5e4978b --base tools/recon_candidates/T_landed.json \
        --cand-dir tools/recon_candidates/itx --split "B built (P + D + F),B + H,UA + D + F + H"

**T equals the card on every frame of all three clips** in R_ITX_W, in R_ADD and in R_DQ .. R_ITX_START:

| clip | frames | blocks | R_ITX_W card | R_ITX_W model | frames equal |
|---|---:|---:|---:|---:|---:|
| 4thTTlsnjFo | 256 | 7,978,530 | 325,783,118 | 325,783,118 | 256 / 256 |
| taras-YGehldC-PA | 261 | 7,149,263 | 490,529,183 | 490,529,183 | 261 / 261 |
| SwSsKM61Bi4 | 251 | 2,856,157 | 100,499,032 | 100,499,032 | 251 / 251 |

## 2. Where the clocks of R_ITX_W are (T, model)

The block's clocks today: 3 outside the passes (start seen, `S_DONE`, done seen), and per pass either a stream
(identity, ADST4, WHT: vectors + 5) or the engine: per group of G = 64 / N vectors, G clocks to shift them in, the
engine's levels (DCT4..64 2 / 4 / 6 / 8 / 10, ADST8 5, ADST16 7), G clocks to shift them out, and 3 of overhead
(`S_GSZ`, `S_GO`, the engine's done register).

By pass and part, % of the clip's R_ITX_W:

| clip | clocks a block | row: load | levels | store | overhead | column: load | levels | store | overhead | block (3) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4thTTlsnjFo | 124.2 | 3.7 | 11.0 | 3.6 | 5.0 | 13.7 | 33.2 | 13.5 | 13.9 | 2.4 |
| taras-YGehldC-PA | 122.4 | 2.4 | 7.6 | 2.4 | 3.6 | 13.9 | 38.4 | 13.9 | 15.4 | 2.5 |
| SwSsKM61Bi4 | 134.7 | 2.5 | 7.4 | 2.4 | 3.5 | 12.9 | 40.6 | 12.9 | 15.6 | 2.2 |

Row pass 23.3 / 16.0 / 15.8 %, column pass 74.3 / 81.6 / 82.0 %. In the column pass the engine's levels are the
largest part (33-41 % of everything), load + store 26-28 %, the per-group overhead 14-16 %.

By size (blocks with a residual; share of R_ITX_W, clocks a block):

| size | 4thTT blocks % | R_ITX_W % | clocks | taras blocks % | R_ITX_W % | clocks | SwSs blocks % | R_ITX_W % | clocks |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 32x32 | 16.3 | 40.6 | 308.5 | 17.7 | 40.0 | 277.0 | 18.1 | 37.5 | 278.5 |
| 16x16 | 40.3 | 30.2 | 92.9 | 42.3 | 30.4 | 88.1 | 41.5 | 27.2 | 88.3 |
| 64x64 | 0.6 | 5.6 | 1119.5 | 1.6 | 13.0 | 1017.1 | 2.9 | 22.6 | 1035.9 |
| 8x8 | 19.2 | 6.0 | 38.9 | 16.4 | 5.1 | 38.0 | 17.5 | 5.2 | 40.1 |
| 32x16 + 16x32 | 8.9 | 12.9 | | 3.9 | 5.4 | | 1.7 | 2.3 | |
| the rest (16x8, 8x16, 4x4, 8x4, 4x8) | 14.6 | 4.8 | | 18.3 | 6.2 | | 18.3 | 5.2 | |

By eob and by row extent (rext = rows of the coefficient matrix that hold a scan position below eob; the row pass
runs these rows only):

| | 4thTT blocks % | R_ITX_W % | taras blocks % | R_ITX_W % | SwSs blocks % | R_ITX_W % |
|---|---:|---:|---:|---:|---:|---:|
| eob 1 | 24.6 | 13.8 | 36.4 | 26.9 | 38.2 | 24.5 |
| eob 2-4 | 16.4 | 11.1 | 21.8 | 22.6 | 17.0 | 17.4 |
| eob 5-16 | 26.8 | 22.5 | 26.7 | 27.4 | 25.9 | 31.2 |
| eob 17-64 | 24.2 | 32.8 | 12.8 | 17.4 | 14.6 | 18.9 |
| eob 65+ | 8.0 | 19.7 | 2.3 | 5.7 | 4.3 | 7.9 |
| rext 1 | 30.3 | 17.3 | 43.5 | 34.6 | 43.3 | 30.1 |
| rext 2 | 8.1 | 5.6 | 12.5 | 12.6 | 9.1 | 9.0 |
| rext 3-4 | 21.0 | 16.0 | 22.7 | 22.5 | 22.4 | 25.2 |
| rext 5-8 | 25.4 | 28.1 | 15.9 | 19.1 | 18.5 | 22.2 |
| rext 9-32 | 15.3 | 33.0 | 5.3 | 11.2 | 6.7 | 13.4 |

Blocks with eob = 1 and DCT both ways: 19.6 / 32.3 / 35.1 % of the blocks, 11.2 / 24.9 / 23.2 % of R_ITX_W. Blocks
with rext = 1 and a DCT column pass: 26.6 / 40.2 / 41.3 % of the blocks, their column passes 12.6 / 28.4 / 25.1 % of
R_ITX_W. The column pass is DCT for 69.0 / 78.2 / 79.9 % of R_ITX_W, ADST8 / ADST16 for 5.1 / 3.3 / 2.0 %, streamed
for 0.1-0.2 %. Blocks whose coefficients are all in column 0 (and more than one of them) are 0.6 % of the blocks
on 4thTT and 0.2 % on SwSs (not counted on taras): nothing to gain there.

What the table says about design: the row pass is already small; a 32x32 block spends 240 of its ~300 clocks taking
32 columns through the engine two at a time, and its row extent does not matter to that (a column with one non-zero
input costs the same 8 levels). The two ways out are to not run the column pass where its result is known (eob = 1,
rext = 1) and to make a column cost less than `levels / G` clocks.

## 3. The candidates, each read against the RTL

| | rule | buildable? |
|---|---|---|
| **P** pipe | engine pass of m groups: s_0 + 3 + (m - 1) max(G, levels) + levels + s_last (today m (2 G + levels + 3)) | built. The memory has a read and a write port and a pass never stores the vector it loads; `itx_lvl` already takes a start in its done cycle |
| **D** dc | eob = 1, DCT both ways: both passes in 4 clocks (5 for a 2:1 block) | built. Exact: every output of a DCT whose only non-zero input is T[0] is clamp(Round2(2896 T[0], 12)); checked on the spec model (`tb/itx_model.py`) for 52,387 inputs over N = 4..64 and three clamp ranges (7,718 more were outside what the model accepts as conformant) |
| **F** flat column | rext = 1, DCT columns, w <= 32: the column pass in 4 clocks | built: row 0 through the 32 pre-scale multipliers of the row load, residual port reads row 0 for every row. 64-wide blocks would need 32 more multipliers |
| **H** handshake | `R_DQ_LAST2`, `R_ITX_START` gone, 1 clock outside the passes instead of 3 | needs `recon_top` (start while the last coefficient is in flight: `rrows` must then be latched a cycle later; done raised with the last store: `R_ADD`'s first read comes two stages after it). Not built |
| O1 overlap | the rule of K60-136's `TO1_overlap.json`: a group every max(G, levels + 3) | superseded by P (the 3 is not needed) |
| P + load 2 | two vectors a clock into the engine | a second read port: 1,280 more LUT RAMs and a second 64-lane rotator (~7.5k LUTs by the engine note's figure). Gains 2.2-2.6 points of R_ITX_W beyond P: not worth it |
| P + load 2 + store 2 | two a clock both ways | the store side needs a second write port, which LUT RAM does not have: a bound, not a design |
| P + 2 engines | groups in turn through two `itx_lvl` | +17.7k LUTs, +128 DSPs (out of context, below); the store then needs care (two results a period). Gains 16-19 points beyond P |
| P + small 2nd engine | a second engine for N <= 16 | gains 2-3 points beyond P: the clocks are in N = 32 and 64 |
| row pass hidden | block n + 1's dequantisation and row pass under block n's column pass and add | a bound (every row pass free): a second engine, a second transpose memory and a reordered transform FSM for at most 10-16 points beyond B. Not pursued |
| column pass skipping levels | fewer levels when few inputs are non-zero | no: with input 1 non-zero every level is needed (`tools/itx_sparse_levels.py`, below); only rext = 1 is shorter, and F covers it |
| column pass from column 0 only | when cext = 1 the columns are all equal | 0.2-0.6 % of the blocks (4thTT, SwSs) |
| **U / UA** unrolled | a DCT (U) or DCT + ADST8/16 (UA) pass like a stream pass: vectors + 4 + levels | the larger redesign, section 7 |

Levels a 1D transform needs when only its first k inputs are non-zero (operations in brackets):

| program | N | operations (rotations + Hadamards) | levels | k = 1 | k = 2 | k = 3 | k = 4 | k = 8 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| DCT4 | 4 | 4 (2 + 2) | 2 | 2 (3) | 2 (4) | 2 (4) | 2 (4) | 2 (4) |
| DCT8 | 8 | 13 (5 + 8) | 4 | 3 (7) | 4 (11) | 4 (12) | 4 (13) | 4 (13) |
| DCT16 | 16 | 37 (13 + 24) | 6 | 4 (15) | 6 (25) | 6 (29) | 6 (33) | 6 (37) |
| DCT32 | 32 | 97 (33 + 64) | 8 | 5 (31) | 8 (53) | 8 (63) | 8 (73) | 8 (89) |
| DCT64 | 64 | 241 (81 + 160) | 10 | 6 (63) | 10 (109) | 10 (131) | 10 (153) | 10 (193) |
| ADST8 | 8 | 16 (8 + 8) | 5 | 5 (10) | 5 (14) | 5 (15) | 5 (16) | 5 (16) |
| ADST16 | 16 | 44 (20 + 24) | 7 | 7 (22) | 7 (32) | 7 (36) | 7 (40) | 7 (44) |

## 4. Ranking (model; clocks in millions)

R_ITX_W:

| candidate | 4thTT | of T % | taras | of T % | SwSs | of T % |
|---|---:|---:|---:|---:|---:|---:|
| T (on the card) | 325.78 | 100.0 | 490.53 | 100.0 | 100.50 | 100.0 |
| H handshake | 320.54 | 98.4 | 482.52 | 98.4 | 99.01 | 98.5 |
| D dc | 293.10 | 90.0 | 377.45 | 76.9 | 79.07 | 78.7 |
| F flat column | 289.08 | 88.7 | 376.47 | 76.7 | 79.91 | 79.5 |
| O1 overlap (K60-136 rule) | 250.13 | 76.8 | 382.66 | 78.0 | 79.65 | 79.3 |
| P pipe | 203.64 | 62.5 | 312.92 | 63.8 | 64.84 | 64.5 |
| P + load 2 | 195.25 | 59.9 | 301.24 | 61.4 | 62.61 | 62.3 |
| P + small 2nd engine | 193.35 | 59.3 | 299.76 | 61.1 | 62.56 | 62.3 |
| P + load 2 + store 2 (bound) | 187.56 | 57.6 | 289.96 | 59.1 | 60.46 | 60.2 |
| P + D | 182.35 | 56.0 | 243.10 | 49.6 | 51.65 | 51.4 |
| **B built (P + D + F)** | **176.70** | **54.2** | **228.51** | **46.6** | **49.60** | **49.4** |
| B + H | 171.45 | 52.6 | 220.49 | 45.0 | 48.11 | 47.9 |
| P + 2 engines | 151.17 | 46.4 | 229.52 | 46.8 | 46.03 | 45.8 |
| B + row pass hidden (bound) | 126.20 | 38.7 | 177.26 | 36.1 | 39.38 | 39.2 |
| B + H + 2 engines | 123.90 | 38.0 | 159.14 | 32.4 | 33.01 | 32.8 |
| U unrolled DCT | 118.85 | 36.5 | 173.71 | 35.4 | 32.54 | 32.4 |
| UA unrolled DCT + ADST | 115.40 | 35.4 | 170.28 | 34.7 | 32.10 | 31.9 |
| UA2: UA, 2 levels a stage | 100.62 | 30.9 | 147.58 | 30.1 | 27.91 | 27.8 |
| UA + D + F | 97.89 | 30.0 | 123.24 | 25.1 | 23.18 | 23.1 |
| **UA + D + F + H** | **92.65** | **28.4** | **115.23** | **23.5** | **21.69** | **21.6** |
| UA2 + D + F + H | 80.88 | 24.8 | 100.42 | 20.5 | 19.02 | 18.9 |

Stage clocks (every R_ state but R_IDLE), and the worst frame (the frame with the most stage clocks, the same frame
under every candidate: frame 0 of 4thTT and SwSs, key frames; frame 250 of taras, which is also the card's longest
frame there, 14.74 M clocks with 4.4 % idle):

| candidate | 4thTT stage | of T % | worst frame | of T % | taras stage | of T % | worst frame | of T % | SwSs stage | of T % | worst frame | of T % |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| T (on the card) | 723.26 | 100.0 | 16.19 | 100.0 | 1196.03 | 100.0 | 14.08 | 100.0 | 231.89 | 100.0 | 10.66 | 100.0 |
| P pipe | 601.12 | 83.1 | 14.90 | 92.0 | 1018.42 | 85.2 | 12.72 | 90.3 | 196.23 | 84.6 | 9.56 | 89.7 |
| **B built** | 574.17 | 79.4 | 14.54 | 89.8 | 934.00 | 78.1 | 12.31 | 87.4 | 180.99 | 78.1 | 9.34 | 87.6 |
| B + H | 563.68 | 77.9 | 14.29 | 88.3 | 917.98 | 76.8 | 12.14 | 86.2 | 178.01 | 76.8 | 9.22 | 86.5 |
| B + H + 2 engines | 516.13 | 71.4 | 13.82 | 85.3 | 856.63 | 71.6 | 11.67 | 82.8 | 162.91 | 70.3 | 8.77 | 82.2 |
| UA unrolled | 512.88 | 70.9 | 13.85 | 85.5 | 875.78 | 73.2 | 11.78 | 83.6 | 163.50 | 70.5 | 8.72 | 81.7 |
| **UA + D + F + H** | 484.88 | 67.0 | 13.36 | 82.5 | 812.71 | 68.0 | 11.32 | 80.4 | 151.59 | 65.4 | 8.45 | 79.2 |
| UA2 + D + F + H | 473.11 | 65.4 | 13.17 | 81.3 | 797.91 | 66.7 | 11.15 | 79.2 | 148.93 | 64.2 | 8.32 | 78.1 |

The worst frames gain less than the clips (10-13 % with B, 18-21 % with UA + D + F + H) because they are key or
key-like frames where prediction states weigh more. On the card's longest frames that are not the stage's worst
(4thTT frame 1, 19.76 M clocks, 44.3 % idle; SwSs frame 57, 13.40 M, 29.6 % idle) B takes the stage's clocks to
81.6 % and 84.4 %.

With UA + D + F + H in place R_ITX_W is 92.7 M of 484.9 M modelled stage clocks on 4thTT (19 %), below R_IP_W
(9.8 % of the FSM's 1,342 M clocks on the card, about 132 M): the transform is then no longer the stage's largest
state on that clip.

## 5. The saving by how much of the frame the stage idles (card for the classes, model for the saving)

Frames classed by the card's R_IDLE share of the frame's clocks. "Saved" = modelled stage clocks T minus candidate,
in millions, and as a share of the class's frame clocks on the card.

| clip | R_IDLE share | frames | frame clocks (card), M | stage clocks T, M | B: saved | % of frame clocks | B + H: saved | % | UA + D + F + H: saved | % |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4thTTlsnjFo | < 20 % | 20 | 199.88 | 176.57 | 28.86 | 14.4 | 31.05 | 15.5 | 45.07 | 22.5 |
| | 20-50 % | 78 | 538.61 | 349.33 | 75.86 | 14.1 | 80.98 | 15.0 | 120.22 | 22.3 |
| | > 50 % | 158 | 603.90 | 197.36 | 44.36 | 7.3 | 47.55 | 7.9 | 73.09 | 12.1 |
| | all | 256 | 1342.38 | 723.26 | 149.09 | 11.1 | 159.58 | 11.9 | 238.38 | 17.8 |
| taras-YGehldC-PA | < 20 % | 75 | 707.64 | 647.34 | 114.06 | 16.1 | 121.49 | 17.2 | 169.32 | 23.9 |
| | 20-50 % | 119 | 674.92 | 448.26 | 119.80 | 17.8 | 126.47 | 18.7 | 172.53 | 25.6 |
| | > 50 % | 67 | 243.23 | 100.42 | 28.16 | 11.6 | 30.09 | 12.4 | 41.46 | 17.0 |
| | all | 261 | 1625.78 | 1196.03 | 262.02 | 16.1 | 278.05 | 17.1 | 383.31 | 23.6 |
| SwSsKM61Bi4 | < 20 % | 1 | 12.15 | 10.66 | 1.32 | 10.9 | 1.44 | 11.9 | 2.22 | 18.2 |
| | 20-50 % | 28 | 207.16 | 136.30 | 28.36 | 13.7 | 30.37 | 14.7 | 45.56 | 22.0 |
| | > 50 % | 222 | 436.88 | 84.93 | 21.22 | 4.9 | 22.07 | 5.1 | 32.53 | 7.4 |
| | all | 251 | 656.18 | 231.89 | 50.90 | 7.8 | 53.88 | 8.2 | 80.30 | 12.2 |

Reading: in the frames that idle less than 20 % the stage is the pace and the saving is frame time almost one for
one: 14-16 % of those frames' clocks with B, 22-24 % with the unrolled design. taras has 43.5 % of its clocks in
such frames, 4thTT 14.9 %, SwSs 1.9 %. In frames that idle more than half their clocks (45 % of 4thTT's clocks,
66.6 % of SwSs's) the stage waits for prediction and most of the saving becomes more idle; what part does not is
not something this model can say. The middle class is mixed: the stage is busy 50-80 % of the frame and whether
its clocks or its waits are on the frame's critical path differs block by block.

## 6. What was built: `rtl/itx2d.sv` v6

Commits on `itx-fast`: 493872a (tools, bench), 338a05c (v6), ece86c7 and 567a101 (the scalar chain's timing),
b674403 (S_FLAT's register, `s_idx`), then this note.

**Engine pass as a pipeline (`S_ENG`, replacing `S_LD` / `S_GO` / `S_RUN` / `S_ST`).** Three small controllers:

- loader: reads the vectors of a group one a clock; each lands in `rd_r` and shifts into `pk_in` the cycle after. The
  read port always addresses the next vector (a read has no effect until its shift), so the next group's first
  vector is read in the cycle the group before is handed to the engine and shifts in during the engine's start
  cycle, the only cycle in which the engine reads `pk_in`;
- engine: started when `pk_in` is whole and the counter `e_per` has run out. `e_per` = max(levels, group size):
  after `levels` clocks the engine takes a start in its done cycle; after `size` clocks the store of the group
  before has left `pk_out`. A simulation-only `$fatal` fires if a result ever arrives mid-store;
- store: takes `e_out` into `pk_out` in the done cycle and writes its vectors one a clock, with its own group
  counters.

`S_GSZ` remains, once a pass, and still separates the row pass's last store from the column pass's first load.
Rule: s_0 + 3 + (m - 1) max(G, levels) + levels + s_last. A 32x32 column pass: 135 clocks (240 before); 16x16: 35
(68); 64x64: 645 (960). A pass of one group costs what it did, so 8x8 and smaller do not change.

**`S_DC`.** The coefficient port remembers the value written to (0, 0) and whether anything else was written. If
not, and both directions are DCT, the block is one value: one multiplier, a multiply (with its Round2) or a
round-and-clamp a step: pre-scale (2:1 blocks only), row rotation, row clamp + Round2(rowShift) + column clamp,
column rotation, column clamp + Round2(4). The value is written to every lane of row 0. 4 clocks (5 for 2:1
blocks) instead of both passes: a 32x32 block with eob = 1 took 256 clocks of R_ITX_W, now 7.

**`S_FLAT`.** Only row 0 written, DCT columns, w <= 32: read row 0 of the row pass's output, Round2(2896 x, 12)
through the pre-scale multipliers into `ld_row`, Round2(4), write row 0. 4 clocks for the column pass.

After `S_DC` and `S_FLAT` the flag `vflat` makes the residual port read row 0 whatever row is asked, until the next
start. Interface and `recon_top` unchanged.

**Verification (simulation).**

- `tb/test_itx2d.py` (all 19 sizes, the allowed types, lossless): bit-exact against the spec model, and every
  block's start-to-done clocks equal `recon_whatif.itx_block()` under `tools/recon_candidates/itx/c2_rtl_itx2d.json`
  (R_ITX_W = these clocks + 2). The bench now draws partial last groups and single coefficients and counts the
  paths. On b674403: seeds 1 and 5, 25 a size, 475 blocks each: `TESTS=1 PASS=1 FAIL=0`, e.g. seed 1 "475 blocks
  ... (44444 clocks) ... paths {'dc': 35, 'flat': 58, 'several groups': 252, 'one group / stream': 130}". The same
  bench on the unchanged RTL under T's rules passed first (456 blocks), so the bench's use of the rule is sound.
  The bench was in no nightly suite; `tools/nightly.sh` now has `itx2d_unit`.
- `tools/check_decl_order.py rtl/itx2d.sv`: clean.
- Decoder suites through `bin/nightly_run.sh` (ramq kind sim): see "Suites" at the end of this section.

**Synthesis (Vivado 2025.2.1, out of context, xcu200-fsgd2104-2-e, 10 ns; `bin/ooc_synth.sh`, reports in
`~/openav1-synth/itx2d-itx-<tag>/`).**

| | LUT | FF | DSP | WNS | longest path |
|---|---:|---:|---:|---:|---|
| before (e86c06e), tag `itx-before` | 49,600 | 10,086 | 194 | +5.088 ns | `ld_row` -> row unit -> `st_row` |
| v6 at 338a05c, tag `itx-after` | 52,667 | 10,202 | 195 | +4.629 ns | the scalar chain's row step (fcnt -> multiplier -> rounds and clamps -> `dc_v`) |
| v6 at ece86c7, tag `itx-after2` | 52,677 | 10,159 | 195 | +4.567 ns | the same loop through the multiplier's input register |
| v6 at 567a101, tag `itx-after3` | 52,126 | 10,178 | 195 | +4.853 ns | `ld_row` -> row unit -> `st_row` again, one level more (S_FLAT's select in front of `st_row`) |
| **v6 at b674403, tag `itx-after4`** | **50,214** | **10,164** | **195** | **+4.990 ns** | inside `itx_lvl` (level-0 flag -> source select -> pair unit -> `rv`), untouched logic |

The branch head is +614 LUTs (+1.2 %), +78 flip-flops, +1 DSP on the block before, inside the 15 % allowed, and
meets 10 ns with the margin it had (synthesis estimates, not routed timing). The syntheses in between are why two
things are as they are: the first two versions of the chain did the row rotation, both rounds and both clamps in
one step and that step was the block's longest path, so 567a101 splits it at the cost of one clock on eob = 1
blocks; S_FLAT first registered in `st_row`, which put a 2:1 select on the row unit's path and on 640 bits, so
b674403 registers in `ld_row` (a load S_STRM already makes) and selects on the store side. The warnings of the
last run are those of the run before v6 (compared by text; [Synth 8-3936] on `s_idx`, new at 338a05c, is gone).

**Suites.** Run three times through `bin/nightly_run.sh` (ramq `itx-s1`, `itx-s2`, `itx-s3`; Builds BLD-266, BLD-267,
BLD-268), `NIGHTLY_ONLY='^(itx2d_unit|dec_top_small|dec_host_inter|dec_host_bd10|dec_host_gatecfg)$'`;
`dec_host_gatecfg` is the suite that holds `mf_small_8bit.ivf` (with inter2a, inter_obmc and two Argon streams, the
gate's settings). The run that counts is the third, on the branch head b674403, `logs/nightly-itx-s3.txt` in
the worktree:

    PASS itx2d_unit                21s
    PASS dec_host_bd10            333s  OK: {'frames': 2, 'inter_frames': 0, ...
    PASS dec_top_small           1044s  OK: {'frames': 12, 'tiles': 18, 'blocks': 119, 'txblocks': 4565, ...
    PASS dec_host_gatecfg        1766s  OK: 4 shards, frames per shard: 0:17 1:2 2:8 3:10 (37 frames)
    PASS dec_host_inter          1783s  OK: {'frames': 10, 'inter_frames': 8, ...
    DONE rc=0 2026-12-02T19:07:54+00:00

and every `TESTS=` line of its logs reads `PASS=1 FAIL=0`. The first run (338a05c) passed the same five. The second
was started on ece86c7 and passed the same five, but `rtl/itx2d.sv` was replaced in the worktree by 567a101's a few
minutes after it started, so which of the two it built is not certain: it counts for nothing. A longer run of the
unit bench on b674403 (ramq `itx-bigfuzz`, seeds 11, 12, 13, 100 a size): 3 x 1,900 blocks, `TESTS=1 PASS=1 FAIL=0`
each (`~/itx/t_big_s1[123].log`).

Not done for v6: a gate-level replay of the `itx2d` netlist and of the decoder (the project's rule before a merge),
any image, the full nightly.

## 7. The next design: unrolled networks, one vector a clock

After B a 32x32 block still spends 135 of its ~160 clocks in the column pass, 16 groups x 8 levels: the folded
engine executes one level a clock for two columns. The transpose memory delivers and takes one vector a clock, so
the natural engine is one that accepts a vector every clock: each spec level its own row of pair units with a
register after it. The wrapper then treats DCT and ADST passes as it treats identity rows today (`S_STRM`): read
a vector a clock, a valid bit and the vector's index travel beside it, store a vector a clock.

    transpose memory, read port (one row / column a clock)
      -> rd_r -> valid mask, 2:1 pre-scale                       (as today)
      -> input order for the size (DCT bit reversal / ADST permutation)
      -> DCT64 network: 10 levels, a register after each; 81 rotations with constant angles, 160 Hadamards.
           DCT-N is the sub-network on lanes below N (docs/itx-level-engine.md), its result is complete after
           level 2 log2(N) - 2: taps after levels 2, 4, 6, 8, 10
         ADST16 network: 7 levels, 20 rotations, 24 Hadamards;  ADST8 network: 5 levels, 8 + 8
         itx_row (ADST4, identity, WHT): one stage                (as today)
      -> tap select -> Round2, clamp                              (as today) -> wr_r -> write port
    S_DC and S_FLAT as built; pk_in, pk_out, their shifters and itx_lvl go away.

Cost rule (`itx_unrolled` in `recon_whatif.py`): a pass of v vectors costs v + 4 + levels (a stream pass today:
v + 5 with one stage); with a register every second level, v + 4 + ceil(levels / 2). A 32x32 block with rext = 4:
3 + (4 + 12) + (32 + 12) = 63 clocks (273 today, 161 with B); 16x16 with rext = 2: 41 (84, 51); 64x64 with
rext = 4: 99 (1023, 693); 8x8 with rext = 2: 29 (37, 37).

Area, from out-of-context synthesis for the U200 part (this branch; `~/itx/unit_est.*` for the single units, which
are `itx_pair` with its control tied to constants between registers):

| | LUT | FF | DSP |
|---|---:|---:|---:|
| `itx_lvl` today (tag `itx-lvl`) | 17,662 | 2,474 | 128 |
| of it the 32 pair units (165 LUTs, 4 DSPs each) | 5,280 | 0 | 128 |
| one rotation with a constant angle | 0 | in the DSPs | 4 |
| one Hadamard with clamp | 70 | 40 (its outputs) | 0 |
| rotation feeding a Hadamard between two registers | | | slack +6.151 ns at 10 ns |
| unrolled DCT64 + ADST16 + ADST8: 109 rotations, 192 Hadamards | ~13,400 | ~16,000 at most (64 lanes x 20 bits x 10 levels + ADST) | 436 |
| input order and tap multiplexers (estimate: 5:1 on 64 lanes in, 5:1 on 32 lanes out, 20 bits) | ~4,000 | | |

So the unrolled engine is about 17k LUTs against the folded engine's 17.7k (two thirds of which are its source and
write-back multiplexers), with 308 more DSPs (4.5 % of the device's 6,840) and up to ~13k more flip-flops; the
wrapper loses the pack / unpack shifters (~5k LUTs by the engine note). The estimate has not been built: the
multiplexer line is arithmetic, not synthesis, and the flip-flop count depends on how many levels share a stage.
The last row of single units says two levels a stage (UA2) is plausible at 10 ns before routing.

What it needs: `tools/gen_itx_lvl.py` already records the operations and their levels; a second emitter writes the
network. The wrapper's engine pass becomes the stream pass with a deeper pipeline. The same ladder as the level
engine had (generator check, `test_itx_lvl`-style fuzz, `test_itx2d` with the rule file changed, suites, gate
replay). H can go in with it since both touch the start / done timing.

A second folded engine instead (B + H + 2 engines) costs the same LUTs as the whole unrolled engine and leaves
R_ITX_W at 32-38 % instead of 22-28 %.

## 8. Open points

- The model's stage clocks include R_MIW as `recon_whatif.py` estimates it for candidates (it leans towards too
  many R_MIW clocks, docs/recon-whatif.md): the stage savings above are on that count low rather than high.
- `S_DC` relies on the decoder writing every scan position below eob (zero-valued ones too), as the card's
  agreement of T's extent rule shows it does: "nothing but (0, 0) written" is then exactly eob = 1. A block with
  eob > 1 whose other coefficients are zero simply takes the normal path.
- `S_FLAT` is 1.8-3.0 points of R_ITX_W beyond P + D (it serves rext = 1 blocks with eob > 1); it carries over to
  the unrolled design unchanged, as does `S_DC`.
- The gate recordings change cadence with v6 (as with every change to the block's timing): they must be recorded
  again before a replay.
