# Where the syntax side's clocks go, and what sets the floor (K60-186)

The yardstick is the chip: clocks a picture on real 4K clips, the clock the RTL reaches in a standard-cell library
(Nangate45, block level, `bin/chip_synth.sh`), and gates. The card is the test bench; its fps is not the figure.
Base = `next` at 9a5a3ff. The clip is 4thTTlsnjFo (3840 x 2160, 10 bit, 4 tile columns x 1 tile row, 64 x 64
superblocks: 34 superblock rows of 15 superblocks a tile); its worst frames on the card image u200-b8c90-fdc1b33 are
frames 1, 18, 52, 35, 0, 65 (18.70, 17.04, 16.68, 16.51, 16.27, 15.30 M clocks; the clip's mean is 4.37 M), read from
`~/measure4k/recon_4thTTlsnjFo_u200-b8c90-fdc1b33.csv`, not re-measured. Branch `k60-ent`. Measured 2026-12-06.

Words used below. A tile engine (`tile_syntax`) has one symbol decoder (`msac`), one CDF memory (`cdf_store`), two
symbol sequencers (`sym_seq`: `u_sq_c` for the coefficient reader `coef_rd`, `u_sq_k` for block, partition and
loop-restoration syntax) and the block FSM (`blk_syntax`). An engine's **own clocks** are all its clocks except those
in which it waits for reconstruction to take a record, copies the CDFs at a tile's start, or sits at the tile's end.
A **symbol** is one answer of `msac`: an adaptive symbol, a bool, or one literal bit. **Measured** means counted in
simulation on the RTL; **model** means computed from the stream by `tools/ent_census.py`; **estimate** means neither.

## 1. Headline

- **No tile is the long pole, and the frame is the sum of the four.** On frame 1 the four engines' own clocks are
  4.52 / 4.10 / 4.78 / 5.13 M (24 / 22 / 26 / 28 %), on frame 18 4.05 / 3.50 / 4.38 / 4.89 M, on frame 52 3.94 / 3.65 /
  4.22 / 4.55 M. Their sums, 18.53 M, 16.82 M and 16.35 M, are 99 %, 99 % and 98 % of the frames' clocks on the card
  (18.70 M, 17.04 M, 16.68 M): the engines take turns (docs/batch8-ranking.md section 2), so on these frames the
  syntax side is the sum of the four engines, and what would help most is not in the entropy loop at all (section 4,
  D).
- **A symbol was decoded in 21.8 % of an engine's own clocks** (frame 1; 20.5 % on frame 18, 19.3 % on frame 52): 4.59 clocks a symbol
  against a floor of 2. Coefficients are 81 % of the own clocks of frame 1 (75 % of frame 18, 69 % of frame 52), block syntax the rest.
  Nothing waits: stream supply 16 clocks a frame, no clock lost to the CDF memory, the coefficient memory or a
  neighbour's state beyond what the FSMs' own states spend.
- **What sets the floor** is three recurrences that each close in exactly two clocks (section 3): the range and
  value in `msac` (`rng`, `val`), the adapted CDF row (60 % of the base symbols read the row the symbol before them
  wrote), and the context: the next symbol's row address depends on this symbol. At two clocks a symbol frame 1
  would be 8.07 M clocks; it was 18.53 M.
- **Built, bit-exact, on `k60-ent`: the coefficient reader without its idle clocks.** A base symbol that ends its
  coefficient, a range symbol, an eob bit and a Golomb bit now take 2 clocks (were 3); a sign 2 when the coefficient
  before it had one (were 4), and its coefficient is stored in the clock the sign arrives. Measured in simulation
  (tile_syntax alone, whole tiles): frame 1 18,529,525 -> 14,769,179 own clocks (**-20.3 %**), frame 18 16,815,916 ->
  13,709,177 (**-18.5 %**), frame 52 16,349,089 -> 13,701,401 (**-16.2 %**); 4.59 -> 3.66, 4.88 -> 3.98 and 5.17 -> 4.34
  clocks a symbol. Block level, Nangate45: `coef_rd` 124.6 ->
  116.3 thousand NAND2 equivalents and 527 -> 624 MHz; inside the tile engine no endpoint got worse than the
  engine's worst (2.629 ns, in `u_lr`, unchanged) and the CDF memory's address path went from 2.624 to 2.316 ns.
- **In the whole decoder, frame 1 goes from 18,640,018 to 15,053,764 clocks (-3,586,254, -19.2 %), measured**
  (`bin/whatif_frame.sh`, the card's memory model, both runs bit-exact against the model; the base run reproduces the
  card's 18,700,776 to 0.997). That is 95 % of the 3,760,346 clocks the engines lose alone: the rest went to
  reconstruction, which now has work waiting a little more often. Frames 18 and 52 were not run in the whole decoder.
- **Next, in this order** (section 4): (C) a sign pass that visits only the non-zero coefficients: 2.27 M more clocks
  of frame 1 by the model (15 % of what is left), about one small memory an engine; (F) the per-block and
  per-transform-block clocks of block syntax, 3.5 M on frame 1 with 1.0 M in the wait for the MV stack alone;
  and before either, a decision on (D) the engines side by side, which is worth more than everything else here
  together on these frames and needs an engine to hold up to 1,800 records and 33,000 coefficients of a superblock
  row.
- **Not worth it now:** two adaptive symbols a clock, or one symbol a clock (section 4, E). All three recurrences
  would have to be cut at once; it is bounded by 20 % of what is left, costs about a second `msac` an engine and
  three CDF rows read a clock, and lengthens the loop of the block that is already the tile engine's second
  slowest (2.5 ns in place).

## 2. Where the clocks go

### How it was counted

`rtl/tile_syntax.sv` carries a profile under `` `ifndef SYNTHESIS `` (nothing of it reaches a netlist; Verilator
defines nothing, `bin/chip_synth.sh` defines SYNTHESIS): every clock of the engine goes to one class, every symbol to
one of 15 kinds with the own clocks since the symbol before it, and a histogram of those gaps, of the pairs of kinds
and of the adaptive symbols that read the row the symbol before adapted. `tb/test_tile_syntax.py` writes them per tile
with `TS_PROF=<file>` (and what each superblock row holds); `tools/ent_profile.py` prints the tables. The bench is
`tile_syntax` alone at FBX=12 FBY=12 on one frame of the clip (`TS_FRAMES`), every block record, transform record and
coefficient compared with the model; reconstruction is the bench's consumer, so the wait for it is not the card's and
is left out of the own clocks. That the own clocks are the card's: the sums above, and engine 0 of the whole-decoder
simulation of frame 1 (`~/openav1-wt-rank/logs/whatif-rank-t1-syntax.csv`, busy 4.52 M).

### Per tile (measured)

| | tile 0 | tile 1 | tile 2 | tile 3 | sum | card, frame clocks |
|---|---:|---:|---:|---:|---:|---:|
| frame 1, base | 4,516,009 (24.4 %) | 4,102,479 (22.1 %) | 4,784,063 (25.8 %) | 5,126,974 (27.7 %) | 18,529,525 | 18,700,776 |
| frame 1, k60-ent | 3,643,715 (24.7 %) | 3,272,797 (22.2 %) | 3,804,466 (25.8 %) | 4,048,201 (27.4 %) | 14,769,179 | |
| frame 18, base | 4,045,520 (24.1 %) | 3,499,699 (20.8 %) | 4,380,002 (26.0 %) | 4,890,695 (29.1 %) | 16,815,916 | 17,044,821 |
| frame 18, k60-ent | 3,370,527 (24.6 %) | 2,890,625 (21.1 %) | 3,560,317 (26.0 %) | 3,887,708 (28.4 %) | 13,709,177 | |
| frame 52, base | 3,937,833 (24.1 %) | 3,646,553 (22.3 %) | 4,217,558 (25.8 %) | 4,547,145 (27.8 %) | 16,349,089 | 16,679,086 |
| frame 52, k60-ent | 3,376,880 (24.6 %) | 3,062,965 (22.4 %) | 3,523,882 (25.7 %) | 3,737,674 (27.3 %) | 13,701,401 | |

The largest tile is 1.11, 1.16 and 1.11 times the mean: balancing the tiles would not help, and one engine alone is a
quarter of the frame.

### By kind of clock (measured; own clocks of the four tiles)

| | frame 1 base | | frame 1 k60-ent | | frame 18 base | | frame 18 k60-ent | |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| a symbol decoded (`msac` stage 1) | 4,035,557 | 21.8 % | 4,035,557 | 27.3 % | 3,446,438 | 20.5 % | 3,446,438 | 25.1 % |
| `msac` stage 2 (renormalise, adapt) | 4,035,557 | 21.8 % | 4,035,557 | 27.3 % | 3,446,438 | 20.5 % | 3,446,438 | 25.1 % |
| ... of them with the next symbol's row read under way | 34,668 | | 3,039,202 | | 31,407 | | 2,478,940 | |
| the request's clock (the CDF row read), when it is not a stage 2 | 4,001,009 | 21.6 % | 996,475 | 6.7 % | 3,415,151 | 20.3 % | 967,618 | 7.1 % |
| a request waits for stream bits in `msac` | 16 | 0.0 % | 682 | 0.0 % | 17 | 0.0 % | 471 | 0.0 % |
| coefficient reader busy, no symbol in flight | 2,948,536 | 15.9 % | 2,192,058 | 14.8 % | 2,395,615 | 14.2 % | 1,735,955 | 12.7 % |
| block / partition syntax busy, no symbol in flight | 3,508,850 | 18.9 % | 3,508,850 | 23.8 % | 4,112,257 | 24.5 % | 4,112,257 | 30.0 % |
| **own clocks** | **18,529,525** | | **14,769,179** | | **16,815,916** | | **13,709,177** | |

In the base a symbol took three clocks at best (request, stage 1, stage 2) because the next request came the clock
after the answer; the sequencer and `msac` could always do two. The two rows "no symbol in flight" are the FSMs'
own bookkeeping: in the coefficient reader mostly `P_CHK`, one clock for every zero coefficient of the sign pass
(1,732,960 zeros on frame 1; base states `P_CHK` 2,495,905, `L_CTX` 2,495,905, `P_STORE` 762,945); in block syntax
the states listed under F in section 4.

What the task asked about and is not in the table because it costs nothing separate: back-pressure from
reconstruction (not own clocks; on the card it is the engines' `emit` share, 73-77 % of each engine's time on frame 1,
the other side of taking turns); bitstream supply (the row above: 16 clocks); CDF write-back (in the clock after the
answer, forwarded, never waited for); the coefficient memory and the non-zero flag words (written in the clock a
coefficient is stored); neighbour state (inside block syntax's clocks: `S_NB*`, `T_NB_W`, the MV stack).

### By kind of symbol (measured)

Clocks = the own clocks from the symbol before to this one, so each kind carries the bookkeeping that precedes it
(the columns add up to the own clocks). "Same row": the share of the kind's symbols that read the CDF row the symbol
before them adapted.

| kind | frame 1: symbols | base clocks | a symbol | k60-ent clocks | a symbol | same row | frame 18: symbols | base clocks | a symbol | k60-ent clocks | a symbol | same row |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `all_zero` | 80,181 | 1,220,769 | 15.23 | 1,177,202 | 14.68 | 9 % | 81,258 | 1,219,003 | 15.00 | 1,178,965 | 14.51 | 11 % |
| `eob_pt` | 52,236 | 241,507 | 4.62 | 241,507 | 4.62 | 0 % | 44,047 | 195,966 | 4.45 | 195,966 | 4.45 | 0 % |
| `eob_extra` | 34,668 | 69,352 | 2.00 | 69,352 | 2.00 | 0 % | 31,407 | 62,831 | 2.00 | 62,831 | 2.00 | 0 % |
| `eob_bit` (literal) | 116,674 | 350,022 | 3.00 | 233,348 | 2.00 | | 104,885 | 314,655 | 3.00 | 209,770 | 2.00 | |
| `base_eob` | 52,236 | 313,416 | 6.00 | 313,416 | 6.00 | 0 % | 44,047 | 264,282 | 6.00 | 264,282 | 6.00 | 0 % |
| `base` | 2,443,669 | 7,391,662 | 3.02 | 5,009,283 | 2.05 | 62 % | 1,931,273 | 5,894,263 | 3.05 | 4,063,865 | 2.10 | 60 % |
| `range` | 142,122 | 426,366 | 3.00 | 284,275 | 2.00 | 39 % | 162,706 | 488,118 | 3.00 | 325,435 | 2.00 | 31 % |
| `dc_sign` | 48,588 | 317,852 | 6.54 | 317,852 | 6.54 | 0 % | 35,407 | 223,964 | 6.33 | 223,964 | 6.33 | 0 % |
| `sign` (literal) | 714,357 | 4,597,684 | 6.44 | 3,563,317 | 4.99 | | 627,582 | 3,839,939 | 6.12 | 2,890,971 | 4.61 | |
| `golomb_len` (literal) | 19,572 | 58,716 | 3.00 | 39,144 | 2.00 | | 9,545 | 28,635 | 3.00 | 19,090 | 2.00 | |
| `golomb_data` (literal) | 13,105 | 39,315 | 3.00 | 26,210 | 2.00 | | 6,216 | 18,648 | 3.00 | 12,432 | 2.00 | |
| **coefficients** | 3,717,408 | 15,026,661 | 4.04 | 11,274,906 | 3.03 | | 3,078,373 | 12,550,304 | 4.08 | 9,447,571 | 3.07 | |
| `blk_adaptive` | 293,041 | 2,964,705 | 10.12 | 2,962,177 | 10.11 | 2 % | 342,839 | 3,674,377 | 10.72 | 3,673,236 | 10.71 | 2 % |
| `blk_bool` | 6,072 | 23,699 | 3.90 | 23,699 | 3.90 | | 4,798 | 18,779 | 3.91 | 18,779 | 3.91 | |
| `partition` | 19,036 | 514,443 | 27.02 | 508,380 | 26.71 | 0 % | 20,428 | 572,439 | 28.02 | 569,574 | 27.88 | 0 % |
| **block syntax** | 318,149 | 3,502,847 | 11.01 | 3,494,256 | 10.98 | | 368,065 | 4,265,595 | 11.59 | 4,261,589 | 11.57 | |

The commonest pairs on frame 1: base after base 58.1 % of all symbols, sign after sign 16.8 %, block symbol after
block symbol 5.9 %, eob bit after eob bit 2.1 %, range after base 2.1 %. Literal bits are 863,708 of the 4,035,557
symbols (21 %); the sign's 6.44 clocks were one clock for each zero coefficient passed on the way and four for the
coefficient itself.

Frames 18 and 52 read like frame 1 with more block syntax (25 % and 31 % of the base's own clocks against 19 %).
Frame 52, the same counters in short: 3,159,848 symbols, 5.17 clocks a symbol in the base and 4.34 on k60-ent;
coefficients 2,693,066 symbols and 11,312,951 -> 8,670,515 clocks (`base` 3.07 -> 2.13 clocks a symbol, `sign`
5.80 -> 4.27, `range` and the literal bits 3.00 -> 2.00); block syntax 466,782 symbols and 5,036,121 -> 5,030,869
clocks (`all_zero` 15.07 clocks a symbol, `blk_adaptive` 10.06, `partition` 26.62); stream supply 7 -> 340 clocks.

## 3. The floor

`msac` answers a request in two clocks and accepts one every other clock at most
(`req_ready = (state == S_READY) && !s1_v && (wcnt >= 15 || eos)`). The sequencer (`sym_seq`) takes a new request
in the clock the answer arrives. So two clocks a symbol is what the present structure can do, and three recurrences
each close in exactly those two clocks:

1. **Range and value** (`rtl/msac.sv`). Stage 1: `rng[15:8]` times each of up to 15 CDF entries (`prod`, `cur[k]`),
   16 compares against `val`, the priority pick (`sym`), into `s1_sym`, `s1_cur[*]`. Stage 2: the two boundaries of
   the symbol (`s1_cur_sym`, `s1_cur_prev`), `rng_new`, `val_new`, the leading-zero count (`bits`), the shifts, the
   window (`win`, `wcnt`), into `rng` and `val`. The next symbol's stage 1 needs that `rng` and `val`.
2. **CDF adaptation.** Stage 2 also adapts the row (`icdf_upd`, `resp_cdf`, `resp_cnt`); `sym_seq` writes it back the
   clock after (`wb_pend`) and forwards it to a request for the same row
   (`row_rd = wb_pend && wb_addr_r == l_addr ? {resp_cnt, resp_cdf} : cdf_rd_data`, and `cdf_store`'s `wb_pre`).
   It is live: 62 % of the base symbols of frame 1 read the row the symbol before them adapted, 39 % of the range
   symbols.
3. **Context.** `resp_sym` (a register, out of stage 1) decides the next request: in `coef_rd` whether the
   coefficient is finished and which row the next base symbol reads (its context sums the neighbours' levels, one of
   which is this symbol's coefficient: `hit`, `fwd`), then `sq_addr` -> `sym_seq` -> `cdf_store`'s read address; the
   row is the memory's output a clock later (`req_cdf`).

Clocks: answer n in clock t (stage 2 of n runs in t), the next address to the CDF memory in t, the row and stage 1
of n+1 in t+1, its answer in t+2. In the base only `eob_extra` reached that (requested in the clock `eob_pt` arrives); everything else added a
clock or more between the answer and the next request.

| frame 1, the four tiles | clocks | a symbol |
|---|---:|---:|
| base (measured) | 18,529,525 | 4.59 |
| k60-ent (measured) | 14,769,179 | 3.66 |
| ... with C, no zero visits (model) | 12,498,849 | 3.10 |
| two clocks for every symbol: the floor of this structure | 8,071,114 | 2.00 |

After the change 3,039,202 of the 4,035,557 symbols of frame 1 (75 %) are at the floor: the next request's row read
runs in their stage 2. What is above the floor on frame 1 now, 6.70 M clocks: block syntax's bookkeeping 3.51 M, the
coefficient reader's 2.19 M (2.17 M of it `P_CHK`), 1.00 M request clocks that are not a stage 2 (the first symbol
after any bookkeeping).

Under two clocks a symbol the three recurrences have to be shortened together; section 4, E.

## 4. Candidates, priced

Clocks are of frame 1, the four tiles (18,529,525 in the base, 14,769,179 on k60-ent), and what a candidate saves is
on top of the ones above it unless it says otherwise. Gates are NAND2 equivalents in Nangate45 for one engine (the
decoder has four). "Block clock" is `coef_rd` or `msac` as its own top.

| | what | clocks saved, frame 1 | how known | gates an engine | block clock | verdict |
|---|---|---:|---|---:|---|---|
| A | sign pass: store in the clock the sign arrives, the next sign requested in it; eob and Golomb bits back to back | 1,183,718 (before signs, eob bits, Golomb bits) | measured | | | **built** |
| B | level pass: the next base symbol requested in the clock this one arrives (its context prepared a clock ahead, the level in flight added in the request's clock); range symbols back to back | 2,524,470 (before base and range symbols; 52,158 more before the symbols that follow a block) | measured | | | **built** |
| A + B | | **3,760,346 (20.3 %)** | measured (model: 3,761,012) | -8.3 k (124.6 -> 116.3 k) | 527 -> 624 MHz, measured | **built** |
| C | sign pass over the non-zero coefficients only (a stack of their positions pushed by the level pass) | 2,270,330 (15.4 % of what is left) | model | about +1 k logic and a 1024 x 10 bit memory, estimate | no new path, estimate | next |
| F1 | the wait for the MV stack (`S_MVS_W`, 65 clocks an inter block on frame 1, 115 on frame 18, 110 on frame 52) | at most 1,017,408 (1,541,995 on frame 18, 1,727,168 on frame 52) | measured, the whole state | not studied | not studied | study next |
| F2 | per-transform-block clocks around `all_zero` (context fetch `S_TX_CTX_W` 5 clocks, `S_TX_A_W`, `S_RES_TX`, `S_RES_NEXT`, `S_TX_UPD`: 14.7 clocks for one symbol) | at most about 900,000 | measured states, the saving an estimate | small, estimate | not studied | after C |
| F3 | the level pass's three start clocks of a coded block (`L_SCAN`, `L_POS`, `L_POS2`; the sign pass's are inside C) | about 104,000 of 156,708 | measured states, the saving an estimate | none | none | with C |
| G | two literal bits a clock: sign pairs (needs C: the next non-zero coefficient known), eob bits, Golomb bits | at most 714,000 for signs, 150,000 for the rest | model, upper bounds | about +2 to 3 k in `msac`, estimate | in `msac`'s loop, the tile engine's second slowest block: unknown | later, small |
| E | under two clocks for adaptive symbols: one-clock `msac` with speculative rows, or two symbols a clock on the commonest pair (base after base) | at most 3,039,202 (the symbols at the floor) | model, upper bound | at least +29 k (a second `msac`), three CDF rows read a clock, estimate | stage 1 + stage 2 in one clock: about 2 x 1.47 ns at block level against 2.5 ns in place today, estimate | **no** |
| D | the four engines side by side (each runs a superblock row ahead of reconstruction) | the frame's syntax time towards the largest tile, 5.13 M of 18.53 M (4.05 of 14.77 M on k60-ent), if reconstruction keeps up | measured sums, the outcome not simulated | a buffer an engine: up to 1,800 records and 33,000 coefficients of a row (below) | none in the entropy loop | decide first |

### C: no zero visits (model, design)

The sign pass walks the scan from 0 to eob - 1 and spends one clock (`P_CHK`) on every zero: 1,732,960 clocks on
frame 1, plus 432,898 where a sign cannot be requested behind another because zeros lie between. The level pass
already meets every non-zero coefficient, in reverse scan order; pushing its position on a stack makes the sign pass
a pop loop in exactly the order the signs are coded (scan order, DC first). Two clocks for every coefficient with a
sign, back to back; the stack's read replaces the scan ROM's in that pass (the same two-ahead read as today), the
level comes from the level map as now, the zero coefficients are not written as now (the non-zero flag words).
Model (`tools/ent_census.py`, column `d_skip`: the zeros, the `P_CHK` clock of every sign not behind another, two of
the three pass-start clocks): 2,270,330 clocks of frame 1, 1,730,062 of frame 18. The model's other column was
checked against the RTL (section 5); this one's terms are the measured `P_CHK` count of the built RTL
(2,165,858 = 1,732,960 + 432,898) and 2 x 52,236 blocks. Cost: a 1024 x 10 bit memory with a registered read (or the
level beside the position: 14 bits) and a pointer, an estimate; not built because it is a new memory in every engine
and a rewrite of the pass that was just rewritten: a rung of its own.

### F: block syntax (measured states, no design)

Block syntax is 3.49 M clocks for 318,149 symbols on frame 1 (11 clocks a symbol) and 4.26 M on frame 18, 24 % and
31 % of what is left. Its states on frame 1 (22,077 blocks, 15,678 of them inter, 82,410 transform records):

| state(s) | clocks, frame 1 | frame 18 | what |
|---|---:|---:|---|
| `S_MVS_W` | 1,017,408 | 1,541,995 | wait for the MV stack (`mv_stack`'s scan of the neighbours): 65 and 115 clocks an inter block |
| `S_TX_CTX_W` | 400,905 | 406,290 | the transform block's contexts from the neighbour arrays, 5 clocks each |
| `S_TX_A_W` | 320,724 | 325,032 | the `all_zero` symbol (4 clocks) |
| `T_NB_W`, `S_NB` | 459,603 | 481,493 | neighbour state for the partition and the block |
| `S_RES_TX`, `S_RES_NEXT`, `S_TX_UPD`, `S_RES_PLANE`, `S_RES_PLANE_END` | 377,463 | 393,270 | one clock each per transform block or plane |
| about 40 states of one clock a block | about 900,000 | | the block's own sequence |

`all_zero` costs 14.7 clocks a symbol and there are 80,181: a transform block that is all zero (27,945 on frame 1)
takes as long as 7 base symbols. `partition` costs 27 clocks a symbol. None of this was changed. The MV stack is the
single largest item and belongs to a study of `mv_stack`, not to the entropy loop.

### E: under two clocks (not worth it now)

One symbol a clock needs the three recurrences of section 3 in one clock each:
- `msac`'s two stages in one: the block is at 1.47 ns as its own top (`~/chip/msac-nangate45-fad07b1`, "wns_ns -0.474"
  at 1 ns) and 2.5 ns in place (`u_msac` 2.496 ns in the tile engine's run), so one stage is near 3 ns at block level
  before anything else is added; or two copies of stage 1, the second speculating on the first's answer (four
  outcomes of a base symbol: four small multiplier sets and four renormalisations), at least one more `msac`
  (28.9 thousand NAND2 equivalents: `~/chip/final-msac-nangate45-rtno/stat.txt`, "Chip area for module '\\msac': 23022.566000");
- the row of the next symbol before this symbol is known: the rows of all its outcomes read at once (three for
  base after base: three read ports or three copies of the Coeff_Base rows), and the adapted row forwarded inside the
  clock when it is the same row (62 %);
- the context: already down to an add of the level in flight (built), so that part exists.
The bound is the 3,039,202 symbols of frame 1 that are at two clocks today (20.6 % of what is left), reached only if
every one of them pairs up. It would make `msac` the tile engine's slowest block by a wide margin (the engine's worst is 2.63 ns today, and
this clip needs 388 MHz with four pictures of head start, `tools/chip_buffer.py`), and on these frames D is worth
several times as much without touching the loop.

### G: two literal bits a clock (later, small)

A literal bit has no row and no adaptation; its only recurrence is the range, and its boundary is
`(rng[15:8] << 7) + 4`, no multiplier. Signs are 714,357 of frame 1's symbols, eob bits 116,674, Golomb bits 32,677.
Two signs in one answer need the next non-zero coefficient known in advance, which C's stack gives; the bound is
half the signs' two clocks each, 714,000 clocks, and about 150,000 for the eob and Golomb bits. It adds a second
compare and renormalise to `msac`'s loop for literals only. Not priced further.

### D: the engines side by side (sizing)

Reconstruction takes the tile columns in raster order per superblock row, and an engine may run 32 events and 8
coefficient slots ahead (`rec_fifo`, DEPTH 32, NSLOT 8), so an engine works on its part of a row and then waits for
the other three. The engines' own clocks therefore add up to the frame (section 1). For an engine to work through
its next row while reconstruction is in the other tiles, it has to hold a whole superblock row of its tile. What a
row holds (the stream's content, `tools/ent_profile.py --rows`; mean over the 34 rows / largest row):

| frame 1 | events (block + transform records) | block records | transform records | with coefficients | scan positions (eob sum) | non-zero coefficients |
|---|---:|---:|---:|---:|---:|---:|
| tile 0 | 839 / 1,148 | 180 / 247 | 660 / 905 | 444 / 685 | 16,630 / 21,530 | 5,236 / 7,276 |
| tile 1 | 742 / 1,429 | 154 / 283 | 589 / 1,146 | 388 / 789 | 15,785 / 21,447 | 5,094 / 7,968 |
| tile 2 | 739 / 1,510 | 156 / 304 | 583 / 1,206 | 384 / 869 | 19,371 / 33,408 | 5,789 / 11,010 |
| tile 3 | 752 / 1,461 | 160 / 293 | 592 / 1,190 | 320 / 633 | 21,624 / 30,649 | 6,321 / 8,843 |
| frame 18, largest row of any tile | 1,450 | 304 | 1,197 | 681 | 32,185 | 12,524 |
| frame 52, largest row of any tile | 1,806 | 365 | 1,451 | 889 | 26,766 | 11,019 |

So: 1,500 to 1,800 events where there are 32, and the coefficients of up to 889 transform blocks where there are 8
slots. Slots of 1024 coefficients each cannot be multiplied by a hundred; the store would have to be compact, either
every scan position up to the eob (about 33,000 x 21 bit = 0.7 Mbit an engine for the largest row seen) or the
non-zero ones with their positions (about 12,500 x 31 bit = 0.4 Mbit), against 172 kbit an engine today
(8 x 1024 x 21). Those are three frames of one clip; a design needs the largest row a level allows, or a buffer that
may fill (then the engine waits as today). Whether reconstruction keeps up when the syntax arrives four times as
fast was not simulated here: on frame 1 the card's reconstruction has nothing offered in 12.7 M of 18.7 M clocks
(`W_nothing_offered`), which is the room. This is the item of docs/batch8-ranking.md ("Needs a sizing of the
per-engine buffer before it is a design"); the table is that sizing for these three frames.

## 5. What is built

Branch `k60-ent`, on `next` 9a5a3ff. Only `rtl/coef_rd.sv` changes the design; `rtl/tile_syntax.sv` and
`rtl/blk_syntax.sv` gain the simulation-only profile.

1. **Sign pass.** A coefficient without a Golomb part is stored in the clock its sign arrives (`fin`, `sign_w`), and
   the sign of the next coefficient is requested in that clock when that one is not zero. The visit reads two scan
   positions ahead (`q0`, `nx_lv`, `nx_pz`), so the scan ROM's address depends on registers only. The eob bits and the
   Golomb length and data bits are requested in the clock the bit before arrives (states `B_XBIT`, `P_GLEN`, `P_GDATA`
   are gone).
2. **Level pass.** A base symbol that ends its coefficient (level 0, 1 or 2) is followed by the next base request in
   the clock it arrives (`fast`). For that the next coefficient's context is prepared over two clocks: the clock
   before reads the five neighbours from the level map at the scan ROM's output (`pos_now`) and registers their sums
   (`r_mag3`, `r_mag15`) with the position's offsets; the request's clock adds the one level the map could not hold
   yet (`r_hit`: the coefficient in flight is the neighbour to the right or below; `fwd`: its level, from the symbol
   arriving in that clock or from the level register after range symbols) and forms the row address. In every scan
   table the next position is the neighbour to the right, the one below, or no neighbour
   (`tools/scan_next_neighbour.py`: "scan steps 4880 {'2D': [770, 762, 0, 0, 0], 'H': [770, 762, 0, 0, 0], 'V':
   [770, 762, 0, 0, 0]}"), so two comparators do. Range symbols are requested in the clock the symbol before them
   arrives (state `L_BR` is gone).
3. A neighbour's address is `pos_now` plus a per-block offset instead of row and column put together, which takes
   two shifters out of the level map's address.

### Clocks (measured, tile_syntax alone, whole tiles; every record and coefficient compared with the model)

| | base | k60-ent | saved | model (`d_built`) |
|---|---:|---:|---:|---:|
| frame 1, own clocks of the four tiles | 18,529,525 | 14,769,179 | 3,760,346 (20.29 %) | 3,761,012 |
| frame 18 | 16,815,916 | 13,709,177 | 3,106,739 (18.47 %) | 3,107,193 |
| frame 52 | 16,349,089 | 13,701,401 | 2,647,688 (16.19 %) | 2,648,021 |
| frame 1, tile 0, the bench's cycle count (waits included) | 4,540,076 | 3,667,782 | 872,294 | 872,436 |
| inter_10bit.ivf (8 small frames), own clocks | 174,505 | 160,095 | 14,410 | 14,412 |

The model is `tools/ent_census.py`: it decodes the stream with the syntax model and counts, per tile, the events
the change shortens. It differs from the RTL by the clocks a request waits for stream bits (682 - 16 on frame 1).
The frame-1 and frame-18 runs are of commit 54a0896, the frame-52 run of f40ed19; the last RTL commit (f40ed19, the context over two clocks)
changes no clock: the unit bench and the small stream end at the same simulated time and the same own clocks
("inter_10bit.ivf frame 0 all tiles 43,101 43,101 0"), and the whole-decoder run below is of f40ed19.

Every tile measured takes fewer clocks than before; the change removes states and adds none.

### The whole decoder, frame 1 (measured)

`bin/whatif_frame.sh --card 4thTTlsnjFo 1` (the whole decoder against the card's memory model, the frame compared
with the model) on the base (766a1b7, the profile counters only) and on k60-ent (f40ed19). Both end
`TESTS=1 PASS=1 FAIL=0` and `whatif_frame: simulation rc=0`.

| | base | k60-ent | saved |
|---|---|---|---|
| frame clocks (sum of `B_`) | 18,640,018 | 15,053,764 | 3,586,254 (19.24 %) |
| the same on the card (u200-b8c90-fdc1b33) | 18,700,776 | | |
| ratio to the card (the script's line) | 0.997, "total within" | 0.805, "total OFF" | |
| `R_IDLE` (reconstruction has nothing to do) | 11,504,352 | 7,918,098 | 3,586,254 |
| `W_nothing_offered` | 12,741,595 | 8,808,440 | 3,933,155 |
| `W_no_block_record` | 5,520,491 | 5,828,170 | -307,679 |
| `W_tx_waits_prediction` | 254,856 | 323,350 | -68,494 |
| `W_block_waits_tx_parity` | 66,555 | 85,804 | -19,249 |
| `R_IP_W`, `R_ITX_W`, `R_DQ` (reconstruction's own work) | 781,480 / 1,708,726 / 2,600,377 | the same | 0 |

The base run reproduces the card's frame to 0.3 %, so the pair is a fair before and after. "total OFF" on the
branch's line is the script comparing the branch with the card's image of the old RTL, which is the point. The
frame loses 3,586,254 clocks where the four engines alone lose 3,760,346: 95 % arrives, and all of it comes out of
the clocks reconstruction sat idle; reconstruction's own work is unchanged to the clock. The 5 % that does not
arrive is reconstruction's side being the one waited for a little more often (the three `W_` rows that grew).

The saving grows steadily down the frame (clock at which a superblock row's first superblock is handed over):

| superblock row | base | k60-ent | saved | % |
|---|---|---|---|---|
| 3 | 1,315,309 | 1,115,019 | 200,290 | 15.2 |
| 9 | 4,401,156 | 3,662,878 | 738,278 | 16.8 |
| 15 | 8,756,837 | 7,194,344 | 1,562,493 | 17.8 |
| 21 | 11,995,394 | 9,832,384 | 2,163,010 | 18.0 |
| 27 | 15,324,310 | 12,423,847 | 2,900,463 | 18.9 |
| 33 | 18,309,412 | 14,781,455 | 3,527,957 | 19.3 |

The engines still take turns after the change (`tools/syn_busysum.py`: the four busy shares sum to 98.6 to 100 % in
the branch's last full windows), so D's argument stands as it was.

The model over the clip's worst frames (card clocks from the card's file; "saves" is what the syntax side's own
clocks lose, which reaches the frame only while reconstruction waits for syntax):

| frame | card clocks | reconstruction has nothing offered (`W_nothing_offered`) | symbols | scan positions | non-zero | A + B save (model) | % of the frame | C saves on top (model) | % |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 18,700,776 | 12,725,081 | 4,035,556 | 2,495,905 | 762,945 | 3,761,012 | 20.1 | 2,270,330 | 12.1 |
| 18 | 17,044,821 | 10,688,426 | 3,446,438 | 1,975,320 | 662,989 | 3,107,193 | 18.2 | 1,730,062 | 10.2 |
| 52 | 16,679,086 | 10,034,992 | 3,159,845 | 1,596,564 | 606,954 | 2,648,021 | 15.9 | 1,398,021 | 8.4 |
| 35 | 16,511,684 | 9,184,359 | 3,205,105 | 1,579,952 | 623,774 | 2,708,846 | 16.4 | 1,363,851 | 8.3 |
| 0 (intra) | 16,272,001 | 7,145,597 | 3,464,028 | 1,905,647 | 723,465 | 3,202,824 | 19.7 | 1,631,765 | 10.0 |
| 65 | 15,303,197 | 9,045,852 | 2,798,676 | 1,410,135 | 516,801 | 2,294,023 | 15.0 | 1,244,071 | 8.1 |
| all 256 | 1,118,606,038 | | 125,242,120 | | | 83,029,786 | 7.4 | 53,529,911 | 4.8 |

Restated as the chip clock the clip needs (`tools/chip_buffer.py`'s rule, 240 pictures
shown), under the assumption that every frame loses its model clocks but never more than the clocks in which
reconstruction had nothing offered. That is a bound, not a measurement: it is exact only for a frame whose
reconstruction never limits it.

| chip MHz so that no picture is late, by pictures of head start | 0 | 1 | 2 | 4 | 8 | average rate | worst frame, clocks |
|---|---:|---:|---:|---:|---:|---:|---:|
| today (the card's file; `chip_buffer.py`: "today: 1119 746 560 388 289 avg 280") | 1119 | 746 | 560 | 388 | 289 | 280 | 18,700,776 |
| A + B (bound) | 896 | 598 | 448 | 317 | 266 | 259 | 14,939,764 |
| A + B + C (bound) | 771 | 514 | 386 | 274 | 251 | 246 | 12,669,434 |

### Gates and clock (Nangate45, `bin/chip_synth.sh`, clock target 1 ns)

| | base (766a1b7 = next + the profile) | k60-ent (f40ed19) |
|---|---:|---:|
| `coef_rd` as top, logic | 99,460 um2 = 124.6 k NAND2-eq | 92,843 um2 = 116.3 k |
| flip-flops | 5,554 | 5,583 |
| memories | SRAM 188,416 bits, ROM 33,440 bits, 4 macros | the same |
| worst path, after `repair_timing` | 1.896 ns, **527 MHz** (a register through the level map and the context to the output `sq_addr`) | 1.602 ns, **624 MHz** (register to register) |
| `tile_syntax` as top, `--no-repair-timing`: cells / area | 277,322 / 450,658 um2 | 273,117 / 445,767 um2 |
| ... worst endpoint | 2.629 ns, 380 MHz (`u_lr`) | 2.629 ns, 380 MHz (`u_lr`) |
| ... `u_cdf` (the CDF memory's inputs) | 2.624 ns | 2.316 ns |
| ... `u_msac` | 2.517 ns | 2.496 ns |
| ... `u_sq_c` | 2.334 ns | 1.933 ns |
| ... `u_coef` | 1.840 ns | 2.015 ns |
| ... endpoints missing 400 / 500 MHz | 12 / 922 | 9 / 867 |

Lines read: `~/chip/k186-coef_rd-base`: "repair_timing: wns_ns -0.896 cells 69944 area_um2 111584.0";
`~/chip/k186-coef_rd-new2`: "repair_timing: wns_ns -0.602 cells 64434 area_um2 105425.8";
`~/chip/k186-tile_syntax-base`: "group clk: 66579 endpoints listed; missing 200 MHz: 0, 250 MHz: 0, 300 MHz: 0,
400 MHz: 12, 500 MHz: 922"; `~/chip/k186-tile_syntax-new`: "group clk: 66608 endpoints listed; missing 200 MHz: 0,
250 MHz: 0, 300 MHz: 0, 400 MHz: 9, 500 MHz: 867". (`k186-tile_syntax-new`'s config.txt says "54a0896-dirty": it was
started on the working tree a few minutes before commit f40ed19; its copy of `coef_rd.sv` is identical to the
commit's.) The step before the last commit (54a0896: three candidate rows in registers, the neighbour address from
row and column) was 125.5 k and 441 MHz as a block ("repair_timing: wns_ns -1.270", `~/chip/k186-coef_rd-new`):
the split over two clocks is what brought the clock back and the gates down. `tile_syntax.sv` and `blk_syntax.sv`
differ from `next` only inside `` `ifndef SYNTHESIS ``.

### Tests

Fifteen suites of `tools/nightly.sh` on f40ed19 (`NIGHTLY_ONLY`, `~/openav1-wt-ent/logs/nightly-k186-d.txt`: "DONE
rc=0 2026-12-06T15:02:51+00:00", 15 PASS, 0 FAIL): the ones that put coefficients through `coef_rd`, alone and in
the whole decoder. The cycle counts of the three `dec_top` suites beside those of the nightly of `next`
(`~/openav1-wt-next/logs/nightly-next-9a5a3ff.txt`, read, not run here):

| suite | line read | cycles on `next` | on k60-ent |
|---|---|---:|---:|
| `decl_order` | "OK: {decl_order: clean}" | | |
| `coef_top_unit` | "OK: {'blocks': 240, 'all_zero': 67, 'txtype': 38, 'coefs': 7044, 'syms': 25963}" | | |
| `tile_syntax_plain` (12 seeds) | "OK: {'tiles': 18, 'blocks': 176, 'txblocks': 3628, 'coefs': 2319, 'lrunits': 22, 'palblocks': 0, 'palpix': 0, 'rb_rows': 18012}" | | |
| `tile_syntax_screen` (24 seeds) | "OK: {'tiles': 36, 'blocks': 325, 'txblocks': 5956, 'coefs': 3301, 'lrunits': 48, 'palblocks': 139, 'palpix': 110112, 'rb_rows': 36024}" | | |
| `tile_syntax_inter` (three Argon streams) | "OK: {'tiles': 46, 'blocks': 14236, 'txblocks': 34286, 'coefs': 34237, 'lrunits': 188, ..." | | |
| `dec_top_small` | "OK: {'frames': 12, 'tiles': 18, 'blocks': 119, 'txblocks': 4565, 'pixels': 221184, 'cycles': 365630, ..." | 366,350 | 365,630 |
| `dec_top_large` | "OK: {'frames': 6, 'tiles': 6, 'blocks': 335, 'txblocks': 1479, 'pixels': 471040, 'cycles': 273042, ..." | 273,653 | 273,042 |
| `dec_inter_argon` | "OK: {'frames': 4, 'inter_frames': 1, 'tiles': 12, 'blocks': 7832, 'txblocks': 7954, 'pixels': 208512, 'cycles': 390993, ..." | 400,397 | 390,993 |
| `dec_host_gen`, `dec_host_inter`, `dec_host_bd10`, `dec_host_census15` | "OK: {'frames': 4, ...", "OK: {'frames': 10, 'inter_frames': 8, ...", "OK: {'frames': 2, ...", "OK: {'frames': 15, 'inter_frames': 6, ..." | | |
| `dec_host_te4` (four engines) | "OK: 5 shards, frames per shard: 0:8 1:2 2:3 3:3 4:3 (19 frames)" | | |
| `corpus_full_rtl` | "OK: 8 shards, frames per shard: 0:6 1:6 2:6 3:7 4:7 5:4 6:4 7:4 (44 frames)" | | |
| `argon_features` | "OK: 13 shards, frames per shard: 0:1 1:1 2:1 3:1 4:1 5:3 6:3 7:3 8:2 9:4 10:4 11:3 12:3 (30 frames)" | | |

The coefficient unit bench also checks every read of the coefficient memory beside the writes ("reads beside
writes: 66320 checked, 3743 in the clock of the write, 660 in the clock after, 17896 of another bit of the word read
before"); it reads the sign the store uses (`sign_w`) since the store moved into the clock the sign arrives.

**Mutants** (`~/logs/k186/mut.py`, each through the coefficient unit bench and tile_syntax on two real streams;
`~/logs/k186/mutants.txt`): 22 mutants of the changed lines (the hit comparators, the level
added in the request's clock, the capture of the sums, the neighbour address, the two-ahead reads of both passes, the
sign taken from the sequencer, the range symbols' cap, the non-zero word's read enable, the eob bits' count). 21 fail
the unit bench (`coef_top`) and 19 of those also fail tile_syntax on inter_10bit.ivf and natural_lf_cdef_lr_10bit.ivf
(`hitok`, a hit without the inside-the-block test, and `pos2hit`, a hit at a pass's first coefficient, are seen by the
unit bench only). One passes both and is equivalent: `glen` (the Golomb length counter set to `glen + 1` instead of
1 at the first bit; it is 0 there, cleared at every coefficient). Unmutated: both pass.

**Lint** (`tools/lint_all.sh`, both configurations): base and branch give the same counts ("dec_host-image rc=0 44
%Warning-PINCONNECTEMPTY; 193 %Warning-UNUSEDPARAM; 170 %Warning-UNUSEDSIGNAL", "dec_host-defaults ... 187
%Warning-UNUSEDSIGNAL") and the same 20 warnings naming `coef_rd.sv`, `tile_syntax.sv` or `blk_syntax.sv`
(`~/logs/k186/lint-ent`, `lint-ent-base`). The logs committed under docs/warnings/lint on `next` are older than
`next` (43 / 158 there) and differ in other files; they were not regenerated here. `tools/check_decl_order.py`: clean.

## 6. Not proven

- Only frame 1 was run in the whole decoder (measured, above). For frames 18 and 52 the engines alone are measured
  and the frame's figure is not; that 95 % of the engines' saving reached frame 1 is one frame's reading.
- Frames 1, 18 and 52 are one clip; frames 35, 0 and 65 have the model's figures only. The other 4K clip
  (taras-YGehldC-PA) was not looked at.
- The whole-clip effect and the chip clock it gives (`tools/chip_buffer.py`) are bounds under a stated assumption,
  not measurements: which frames are syntax-bound, and by how much, is known only from the card's
  `W_nothing_offered`.
- The block and tile-engine clocks are pre-layout, without wires; the whole decoder was not synthesised with the
  change, and no FPGA build was made (the card was not touched). The path that is new in place is
  `msac`'s `resp_sym` through `coef_rd` (`base_lv`, `fwd`, two small adders, the row address) to the CDF memory's
  address; in the tile engine's run its endpoints (`u_cdf`) are at 2.316 ns, shorter than before, but that is one
  library and no layout.
- No gate-level replay (the Vivado netlist rule) was run for the changed `coef_rd`.
- C, F, G, E and D are not built. C's clocks are a model whose terms were measured; F2's, G's and E's are upper
  bounds; every gate and clock figure for them is an estimate. D's outcome (does reconstruction keep up, what the
  frame then costs) was not simulated, and the row sizes are from three frames.
- One mutant survives and is equivalent by construction (see Tests). The nightly's other suites were not run.

## 7. Where the evidence is

atium: `~/logs/k186/` (the whole-decoder runs of frame 1 in `wf/`: `whatif-k186-wf-{base,new}.log` and their csv; profiles `prof-{base,new}-f{1,18,52}.csv` and `.txt`, the benches' logs, `census_4thTTlsnjFo.csv`,
`mutants.txt`, lint, the scripts); `~/openav1-wt-ent/logs/nightly-k186-d.txt` (suites);
`~/openav1-wt-ent/logs/whatif-k186-wf-new*`, `~/openav1-wt-ent-base/logs/whatif-k186-wf-base*` (whole-decoder runs);
`~/chip/k186-*` (synthesis). In `prof-base-f18.csv` the coefficient reader's state NAMES are wrong (the bench read the
enum from the working tree after it had changed); its classes, kinds and totals are right, and the names are not
used above.

Reproduce: `TS_PROF=out.csv TS_FRAMES=1 TS_IVF=~/measure4k/4thTTlsnjFo.ivf FBX=12 FBY=12 python tb/runner.py tile_syntax`,
`python tools/ent_profile.py out.csv [--against base.csv] [--rows]`,
`python tools/ent_census.py ~/measure4k/4thTTlsnjFo.ivf census.csv`.
