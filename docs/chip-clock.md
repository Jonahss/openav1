# Chip clock: the three long paths (K60-183)

docs/chip-figures.md found that the decoder RTL closes at 143 MHz in Nangate45 (208 MHz in ASAP7) where 4K60 needs
300-320 MHz, and that only 199 of about 1.5 million endpoints miss 300 MHz, in three blocks: palette syntax, the
CDEF direction search, and block syntax. This file records what each long path was, what replaced it, and what was
measured before and after. The bar for each block is 330 MHz in Nangate45 before layout (3.03 ns).

| block | Nangate45 before | Nangate45 after | ASAP7 before | ASAP7 after | clocks added |
|---|---:|---:|---:|---:|---:|
| 1. palette syntax (`pal_syntax`) | 5.803 ns, 172 MHz | 2.067 ns, 484 MHz | 4.231 ns, 236 MHz | 1.316 ns, 760 MHz | 0 |
| 2. CDEF direction search (`cdef_dir`) | 3.947 ns, 253 MHz | 1.978 ns, 506 MHz | 2.565 ns, 390 MHz | 1.321 ns, 757 MHz | 0 |
| 3. block syntax (`blk_syntax`, what was left after 1) | 3.185 ns, 314 MHz | 2.566 ns, 390 MHz | 2.179 ns, 459 MHz | 1.741 ns, 574 MHz | 0 |

(Block-level figures, see "How it was measured". The palette path inside a whole tile engine, the way the decoder
run saw it: 7.019 ns, 142 MHz before; 2.203 ns, 454 MHz after.)

After the three changes no endpoint of `blk_syntax`, `cdef_dir` or the whole tile engine (`tile_syntax`) needs more
than 3.03 ns in Nangate45 before layout; the tile engine's worst is 2.851 ns (351 MHz) without `repair_timing`. The
whole decoder was not synthesised again (60-80 GB a run), so its new worst path is not known: by the table of
docs/chip-figures.md the next blocks are `u_obmc` (3.32 ns, 301 MHz), `u_sbuf`, `u_s2` and `u_pred` (3.0 to 3.2 ns),
all measured there without `repair_timing`.

Gates: palette -1.1 k NAND2-eq a tile engine, `cdef_dir` +10.8 k each (three in the decoder), block syntax +2.9 k a
tile engine (Nangate45). No clock was added anywhere: every cycle count compared before and after is equal.

## How it was measured

- **Chip figures**: `bin/chip_synth.sh <module> --lib nangate45|asap7` (docs/chip-figures.md, "Method"), one module
  as its own top at its default parameters, through ramq. A module run includes OpenROAD's `repair_timing`; the
  whole-decoder run of chip-figures.md did not, so a module's figure is a little better than the same path's in the
  decoder table. Inputs arrive at the clock edge, so a path that starts in another module's register is seen only
  from the port inwards. For the palette path, which starts in block syntax and passes through the symbol
  sequencer, `tile_syntax` was synthesised too, with `--no-repair-timing` as the decoder was: it reproduces the
  decoder's figure (7.019 ns against the decoder table's 7.005 ns).
- "Needed ns" is the period less the slack (path delay plus setup), ideal clock, no wires: **before layout**, with
  everything chip-figures.md says about how far to trust that.
- **Before** is the branch before the change (f8b3154: `next` at 7c23b70 plus the chip flow), **after** is the
  commit named in each section. Run directories: atium `~/chip/k183/<tag>-<module>-<library>/`.
- **Bit-exactness**: the suites named in each section, on the commit. Where a change keeps every register and only
  restructures the logic between them, `tools/equiv_rtl.sh` (new) proves with yosys that every output and every
  register gets the same value as in the commit before.
- **Clocks**: the cycle counts the benches print for the same streams and seeds before and after.
- **FPGA**: out-of-context Vivado synthesis for the U200 part (`synth/vivado/run.sh -t <module> 11 11`, ramq kind
  synth-ooc), reports in atium `~/chip/k183/ooc/`.

## 1. Palette syntax

### What the long path was

Palette colour indices are decoded along anti-diagonals. Each index is one symbol whose CDF is chosen by a
context computed from three neighbours: left, above and above-left (`get_palette_color_context`, spec 5.11.51).
The same computation also gives the colour order that turns the decoded symbol into a colour index.

`pal_syntax` keeps the two previous diagonals in registers (`d1`, `d2`, 64 entries of 3 bits each) and held the
context of the current column in `cc_r` (3 bits of context, 8 x 3 bits of order). `cc_r` was loaded in one clock
from all of this:

1. which column comes next: inside a diagonal `dj - 1` when the symbol's `sq_done` arrives, at a diagonal's start
   `min(di, tw - 1)`, a compare of the diagonal number with the plane width;
2. three reads of the diagonal buffers at that column, each a 64-to-1 multiplexer;
3. the context function, written as the specification writes it: a score for each of the eight colours, three
   rounds of "find the maximum of the rest and shift the others down" over both the scores and the order, then the
   hash of the three best scores through a table.

After the split (below) the read of the neighbours, steps 1 and 2, needs 1.16 ns and the new context function
1.03 ns in Nangate45, where the single step needed 5.80 ns. By that difference most of the old path was step 3 as
written; it was not measured on its own. In the decoder the path also starts outside `pal_syntax`: at
the block FSM's state register (`u_blk/st`), through the decode of which FSM owns the symbol sequencer, through the
sequencer's done signal (`u_sq_k`, `done = resp_valid && sel_k`), and into `pal_syntax` as `sq_done` about 1.0 ns
after the clock. The synthesised path was 183 cells deep and ended at `cc_r[24]`, the context's low bit
(tile_syntax, Nangate45: `u_blk/_86602_` = `st[5]` to `u_blk/u_pal/_220846_` = `cc_r[24]`, arrival 6.991 ns).

No cell on it was slow. It was simply everything from "which pixel is next" to "which CDF does it use" in one clock.

### The new structure

Two facts make the path splittable without adding a clock:

- **A column's context does not depend on the symbol being decoded.** Its neighbours are on the two diagonals
  before its own. The one exception is at a diagonal's end, below.
- **A symbol takes at least three clocks** (`T_PIX` to request it, then at least two of `T_PIX_W`), and the context
  of the next column was only needed at the end of them.

So the work is spread over the clocks the current symbol takes anyway:

1. **Neighbours (`nb_*`), in `T_PIX`.** While the current column's symbol is requested, the next column's three
   neighbours are read out of the diagonal buffers into five small registers (two flags, three 3-bit indices).
2. **Context (`cc_r`), from `nb_*`.** `pal_ctx` (new, combinational) turns the registered neighbours into context
   and order. `cc_r` takes its result when the column becomes the current one: with `sq_done` inside a diagonal, in
   `T_DIAG` at a diagonal's start. `sq_done` is now only the load enable.

**The diagonal's end.** After a diagonal's last column, the next column is the next diagonal's first. Its buffers
are what `d1` / `d2` are about to become: the diagonal being written (`dcur`) and `d1`. So on the last column
`T_PIX` reads those instead. Its left neighbour can be the very pixel whose symbol is in flight (always in a plane
two columns wide, and before every plane's last pixel). A flag (`nb_lfix`) marks that case, and the pixel goes into
the neighbour register when its symbol arrives. Its above neighbour never is the pixel in flight: diagonal i ends
at column max(0, i - H + 1) and diagonal i + 1 starts at min(i + 1, W - 1), equal only for the last diagonal. The
first diagonal's neighbour is the plane's first index, registered where that index is decoded.

**The context function** (`rtl/pal_ctx.sv`). Only three colours can have a score, so the result is one of eight
cases of which neighbours exist and which are equal. The scored colours go to the front of the order (best first,
equal scores lower colour first), and every other colour c sits at position c plus the number of scored colours
above c. The context follows from the case. No score array, no sort. As a chip it is 0.2 thousand NAND2
equivalents.

### Measurements

After = commit 1144c1e.

**Chip, pre-layout** (`u_pal` inside `blk_syntax` as top; worst endpoint in `u_pal`):

| | before | after |
|---|---:|---:|
| Nangate45, worst needed | 5.803 ns, **172 MHz** (`cc_r`) | 2.067 ns, **484 MHz** (`pbits`) |
| Nangate45, `u_pal` endpoints over 3.03 ns | 23 (all `cc_r`) | 0 |
| ASAP7, worst needed | 4.231 ns, **236 MHz** | 1.316 ns, **760 MHz** |
| `u_pal` logic, Nangate45 | 283.8 k NAND2-eq | 282.7 k NAND2-eq |
| `u_pal` logic, ASAP7 | 232.3 k NAND2-eq | 230.7 k NAND2-eq |
| `u_pal` flip-flops | 25,744 | 25,765 (+21) |

Lines read: `base-blk_syntax-nangate45`: "u_pal cc_r[*] n= 23 worst 5.803 ns (172 MHz)"; `c1-blk_syntax-nangate45`:
"u_pal pbits[*] n= 4 worst 2.067 ns (484 MHz)" and, of the whole of blk_syntax, "3 endpoints need more than 3.03 ns
(330 MHz): (top) sp_wm_q[*] n= 3 worst 3.185 ns" (section 3's path, not palette's). ASAP7 from `chip_figures.py`:
u_pal worst slack -3.831 ns before and -0.916 ns after at the 0.4 ns target.

**The whole tile engine**, as the decoder run saw the path (`tile_syntax` as top, Nangate45, no `repair_timing`,
`tools/chip_ends.py <run>/sta_ends.txt 1.0`):

| | before | after |
|---|---:|---:|
| `u_blk/u_pal` worst needed | 7.019 ns, 142 MHz | 2.203 ns, 454 MHz |
| `u_blk/u_pal` endpoints missing 300 MHz | 25 | 0 |
| tile_syntax, endpoints missing 250 MHz | 24 | 0 |
| tile_syntax, endpoints missing 300 MHz | 28 | 3 (block syntax, section 3) |

Before: "group clk: 159447 endpoints listed; missing 200 MHz: 22, 250 MHz: 24, 300 MHz: 28, 400 MHz: 110, 500 MHz:
1233". After: "group clk: 159468 endpoints listed; missing 200 MHz: 0, 250 MHz: 0, 300 MHz: 3, 400 MHz: 119, 500
MHz: 950". The after run was made on the working tree before the commit, with the committed `pal_syntax.sv` and
`pal_ctx.sv` (compared byte for byte).

**Bit-exactness.**

| suite | what it shows | line read |
|---|---|---|
| `pal_ctx_unit` (new, in the nightly) | `pal_ctx` against the specification's procedure (`tile_model`) on all 2048 inputs | "OK: {'cases': 2048, 'contexts': [0, 1, 2, 3, 4]}" |
| `tile_syntax_screen` (24 seeds) | every block record, colour list and colour-index map against the model | "OK: {'tiles': 36, 'blocks': 325, 'txblocks': 5956, 'coefs': 3301, 'lrunits': 48, 'palblocks': 139, 'palpix': 110112, 'rb_rows': 36024}" |
| `tile_syntax_plain` (12 seeds) | the non-palette path | "OK: {'tiles': 18, 'blocks': 176, 'txblocks': 3628, 'coefs': 2319, 'lrunits': 22, 'palblocks': 0, 'palpix': 0, 'rb_rows': 18012}" |
| tile_syntax on `screen_8bit.ivf`, `screen_10bit.ivf` | real screen-content streams, the same comparison | "OK: {'tiles': 4, 'blocks': 539, 'txblocks': 2291, 'coefs': 290, 'lrunits': 0, 'palblocks': 539, 'palpix': 224128, 'rb_rows': 6004}" |
| `dec_top_small` (12 seeds) | the whole decoder's pictures against the model | "OK: {'frames': 12, 'tiles': 18, 'blocks': 119, 'txblocks': 4565, 'pixels': 221184, 'cycles': 366350, 'stage': 'recon', 'palblocks': 40, 'pipe_tail_cycles': 105024}" |
| dec_top on `screen_8bit.ivf`, `screen_10bit.ivf` | the same on the real screen streams | "OK: {'frames': 4, 'tiles': 4, 'blocks': 539, 'txblocks': 2291, 'pixels': 294912, 'cycles': 1091987, 'stage': 'recon', 'palblocks': 539, 'pipe_tail_cycles': 18432}" |

**Which streams used palette**, by counters and not by assumption: the tile bench counts a palette block each time
the RTL holds one for its colour map to be compared (`palblocks`, `palpix` = map pixels compared), and
`test_dec_top` now counts the blocks whose record carries a palette (`palblocks`, new). The generated screen seeds
have 139 palette blocks of 325; in the two real screen streams every one of the 539 blocks is a palette block (both
benches agree); `tile_syntax_plain` has none.

**Does the suite reach the new logic?** Seven single-line faults were put into the new code one at a time, each
run against `tile_syntax_screen` (6 seeds). All seven failed the suite:

| fault | result |
|---|---|
| the pixel in flight not put into the left neighbour (`nb_lfix` ignored) | FAIL, "seed 1 mono bd8 frame 0 tile 0 (0,0) tx block 322 (block 3): mismatches" |
| next diagonal's left neighbour read from `d1` instead of `dcur` | FAIL, "block 1 at (0,8) plane 0: 538 colour-map mismatches" |
| next diagonal's above neighbour read from `d1` instead of `dcur` | FAIL, "253 colour-map mismatches" |
| next diagonal's above-left neighbour read from `d2` instead of `d1` | FAIL, "202 colour-map mismatches" |
| first diagonal's neighbour not set (`T_NS_W`) | FAIL, "block 6 at (16,0) plane 0: 762 colour-map mismatches" |
| first diagonal's neighbour not set (`T_NS_X_W`) | FAIL, "seed 3 444 bd8 frame 0 tile 3 (16,16) tx block 0 (block -1): mismatches" |
| next diagonal's "has an above neighbour" computed for the old diagonal | FAIL, "538 colour-map mismatches" |

**Clocks.** None added, on any path. Cycle counts on the same streams, before and after:

| bench | before | after |
|---|---:|---:|
| `tile_syntax_screen`, 36 tiles, sum of the tiles' cycles | 544,302 | 544,302 (every tile's count equal) |
| `tile_syntax_plain`, 18 tiles | 110,596 | 110,596 (every tile's count equal) |
| tile_syntax, real screen streams, the 4 tiles | 209,035 / 209,798 / 209,538 / 209,932 | the same four |
| `dec_top_small`, `cycles` | 366,350 | 366,350 |
| dec_top, real screen streams, `cycles` | 1,091,987 | 1,091,987 |

**FPGA** (out-of-context, xcu200, `pal_syntax`):

| | before | after |
|---|---:|---:|
| CLB LUTs | 3,090 | 2,850 |
| CLB registers | 1,155 | 1,177 |

Warning kinds and counts are the same in both logs (Netlist 29-101 x1, Synth 8-3917 x1, Synth 8-3936 x3, Synth 8-6014
x4, Synth 8-7129 x100, Timing 38-242 x1). Synth 8-7129 (unused bits of the `hdr` port) is cut off by Vivado at 100 in
both runs, so its true count is not known for either; the ports did not change. A first version of the change
carried a temporary variable inside the clocked block and added a fifth Synth 8-6014 ("Unused sequential element
jx_reg was removed"); it became a combinational signal (`nb_jx`) and the warning went. Verilator with every warning
kind on: the same 309 warnings before and after for `pal_syntax` and its packages.

Inside `blk_syntax` the same change reads differently, and that is not explained: see the FPGA table of section 3.

### Seen on the way, not changed

`pal_syntax`'s two colour-index maps (`cmap_y`, `cmap_uv`, 4096 x 3 bits each) are **24,576 flip-flops with read
multiplexers** in the chip netlist, 95 % of the block's flip-flops and most of its 283 k NAND2-equivalents, four
times over for four tile engines. The read is registered, but one register sits behind a multiplexer of the two
arrays (`pm_idx <= pm_plane ? cmap_uv[..] : cmap_y[..]`), so yosys does not see a synchronous read and
`chip_mems` lists both arrays as `flops-async`. A register per array and the multiplexer after them would make them
two SRAM macros. That is chip-figures.md's to-do item 4 (asynchronous arrays), not a timing path, and it is not
done here.

## 2. CDEF direction search

### What the long path was

`cdef_dir` finds, for an 8x8 luma block, the direction with the greatest cost of eight and the "variance", the best
cost less the cost of the direction at right angles to it (d + 4). It has four stages; a block may enter every
clock. The first three (partial sums, their squares, the eight costs) were not the problem: the worst of them
needs 2.5 ns in Nangate45. The fourth was written as the specification's loop:

    best = 0, dir = 0
    for d in 0 .. 7: if cost[d] > best: best = cost[d], dir = d
    var = (best - cost[(dir + 4) & 7]) >> 10

In gates that is eight 36-bit compares **in series**, each choosing what the next compares against, then an
8-to-1 multiplexer of the costs steered by the direction just found, then a 36-bit subtraction: 92 cells from
`cost_r[0][31]` to `var_o[23]`, arrival 3.919 ns. 29 endpoints missed 3.03 ns: 26 bits of `var_o` and the 3 of `dir`.

### The new structure

The same stage, as a tree:

1. **Pairs of opposite directions** (d, d + 4), four in parallel: the greater cost, its direction (d when the two are
   equal, since the loop keeps the first), and the difference greater less smaller. That difference is the variance
   if this pair turns out to hold the best direction, because the direction at right angles to the best one is its
   pair partner. So the subtraction no longer waits for the search.
2. **Two more levels** choose the greater of two candidates, the lower direction when the costs are equal, and carry
   the difference along.
3. **The comparison with 0** that the loop started from comes last: if no cost is above 0 the result is direction 0
   and variance 0 less cost[4], as the loop gave.

Three compares deep instead of eight, and no multiplexer and subtraction behind them. The registers, the ports and
the latency (four clocks) are unchanged, so `cdef_stream`, which counts on that latency in its look-ahead, is
untouched.

### Measurements

After = commit e633979.

**Chip, pre-layout** (`cdef_dir` as top):

| | before | after |
|---|---:|---:|
| Nangate45, worst needed | 3.947 ns, **253 MHz** (`var_o`) | 1.978 ns, **506 MHz** (`cost_r`, the stage before) |
| Nangate45, endpoints over 3.03 ns | 29 | 0 |
| Nangate45, endpoints missing 300 / 400 / 500 MHz | 29 / 38 / 136 | 0 / 0 / 0 (variant read: see below) |
| ASAP7, worst needed | 2.565 ns, **390 MHz** | 1.321 ns, **757 MHz** |
| logic, Nangate45 | 163.9 k NAND2-eq | 174.7 k NAND2-eq (+6.6 %) |
| logic, ASAP7 | 131.0 k NAND2-eq | 136.9 k NAND2-eq (+4.5 %) |
| flip-flops | 3,337 | 3,337 |

Lines read: `base-cdef_dir-nangate45`: "(top) var_o[*] n= 26 worst 3.947 ns (253 MHz)", "(top) dir[*] n= 3 worst
3.535 ns (283 MHz)"; `p2-cdef_dir-nangate45`: "0 endpoints need more than 3.03 ns (330 MHz)", "(top) \cost_r[*][*]
n= 69 worst 1.978 ns (506 MHz)", "(top) var_o[*] n= 13 worst 1.902 ns (526 MHz)". ASAP7 `sta_summary.txt`:
"wns_ns -2.165" before and "wns_ns -0.921" after, at the 0.4 ns target. In the decoder run of chip-figures.md the
same block read 4.513 ns (222 MHz): that run has no `repair_timing`. The after runs were made on the working tree
before the commit, with the committed `cdef_dir.sv` (compared byte for byte).

**The area went up**, by 10.8 k NAND2-eq a `cdef_dir` in Nangate45 (the decoder has three). Part of that is the
structure: four differences are computed where one was. Part is not the change's: between the two runs yosys
grouped the `sq_r` and `part_r` arrays differently (`mems.tsv`: `sq_r` 330 x 8 before, 660 x 4 after), which
changes their read logic, and the two parts were not separated. A variant with one subtraction a pair (its sign as
the comparison, its magnitude as the difference) was proven equivalent and measured too: 173.7 k NAND2-eq and
1.950 ns in Nangate45 (the "0 / 0 / 0" row above is `chip_ends.py` on that variant's run; the committed form has 0
endpoints over 3.03 ns by the line quoted), but 8,021 LUTs on the FPGA against 7,875. It was not kept: no gain on
the chip, a loss on the test bench.

**Bit-exactness.**

| check | what it shows | line read |
|---|---|---|
| `tools/equiv_rtl.sh cdef_dir HEAD~1 cdef_pkg.sv` (new tool) | every output and register of the module gets the same value as in the commit before, for every input and state: a proof, not a sample | "equiv_rtl cdef_dir vs HEAD~1: 5516 comparison points, 5516 proven, 0 unproven (by SAT on each point)" |
| the same on a variant with the tie rule reversed | the tool can fail | 27 points unproven (bits of `var_w` and `best_dir_w`), exit 1 |
| `cdef_dir_unit` | 4000 fuzzed blocks against `cdef_model`, every direction winning | "OK: {'blocks': 4000, 'var0': 612, 'dirs': {4: 573, 1: 349, 0: 1154, 2: 375, 7: 381, 3: 387, 6: 374, 5: 407}}" |
| `cdef_stream_unit` (4 real streams with CDEF on) | the stage around it against the model | "OK: {'frames': 4, 'runs': 8, 'chroma_runs': 16, 'lines': 135168, 'changed': 186404, 'cycles': 15013, 'skipped': 0, 'hold_clocks': 24215, 'nogap_clocks': 139542, 'nogap_blocks': 18176, 'clocks_per_block': 7.68}" |
| `cdef_stream_fmt` (5 seeds, 4:4:4 / 4:2:2) | the same | "OK: {'frames': 5, 'runs': 10, 'chroma_runs': 20, 'lines': 46080, 'changed': 41018, 'cycles': 9572, 'skipped': 0, 'hold_clocks': 14068, 'nogap_clocks': 38198, 'nogap_blocks': 3648, 'clocks_per_block': 10.47}" |
| `fc_top_real` (6 real streams) | the whole filter chain against the three models | "OK: {'frames': 6, 'cdef_frames': 5, 'lr_frames': 3, 'mono': 0, 'sr_frames': 0, 'chroma_lf_off_frames': 6, 'chroma_lf_off_differs': 4, 'lines': 350208, 'by_lf': 1561, 'by_cdef': 1605, 'chroma_by_cdef': 709, 'by_lr': 877, 'in_samples': 2101248, 'cycles': 381909, 'skipped': 0, 'skipped_superres': 0, 'samples_per_clock': 5.502}" |

**Clocks.** None added: the module's registers and latency are the same, and the proof covers every register.
`cdef_stream_unit` before and after: 'cycles': 15013 and 'clocks_per_block': 7.68 in both.

**FPGA** (out-of-context, xcu200, `cdef_dir`):

| | before | after |
|---|---:|---:|
| CLB LUTs | 7,880 | 7,875 |
| CLB registers | 321 | 321 |
| DSPs | 100 | 100 |

Warning kinds and counts are the same in both logs (Netlist 29-101 x1, Synth 8-6014 x30, Timing 38-242 x1).
Verilator with every warning kind on: the same 3 warnings before and after. The first version of the change named
its temporaries `v1`, `v2`, `v3`, which hid the module's valid flags of the same names; Verilator's VARHIDDEN stopped
the build, and they were renamed.

### The tool: `tools/equiv_rtl.sh`

`tools/equiv_rtl.sh <module> <git ref> [package.sv ...]` reads `rtl/<module>.sv` as it is and as it was at the ref
(yosys with the slang front end), makes every output port and every same-named register a comparison point
(`equiv_make`), proves each from the others by SAT (`equiv_simple`) and what is left by induction
(`equiv_induct`, bounded by EQUIV_TIMEOUT because it does not end on a point that really differs). It fits a change
that keeps the registers and restructures the logic between them, which is what sections 2 and 3 are. It does not
fit section 1, which adds registers and moves work to an earlier clock.

## 3. Block syntax

### What the long path was

With the palette path gone, three endpoints of `blk_syntax` were left over 3.03 ns: the three bits of `sp_wm_q`.
A frame that predicts its segment ids reads the previous frame's segmentation map a band word at a time (16
columns, 3 bits each) and needs the minimum id over the block's columns in the word. That was a running minimum:

    m = 7
    for k in 0 .. 15: if column k of the word is inside the block and id[k] < m: m = id[k]

16 compares **in series**, each behind an 11-bit test of the column against the block's (`gcol >= bc && gcol < bc +
xmis`): 65 cells from `mvm_c[5]` (the block's column) to `sp_wm_q[0]`, 3.574 ns in the first run and 3.185 ns in
the run after the palette change (the same RTL for this path; the difference is the optimiser's).

### The new structure

An id whose column is outside the block counts as 7, and the minimum of the 16 is a tree four compares deep. The
minimum of a set does not depend on the order it is taken in, and 7 is the greatest id, so the value is the same.
Registers, states and the two clocks a band word costs are unchanged.

### Measurements

After = commit f76660f (which has sections 1 and 2 under it).

**Chip, pre-layout** (`blk_syntax` as top, `u_pal` and `u_mvs` inside):

| | before (f8b3154) | after the palette change | after this change |
|---|---:|---:|---:|
| Nangate45, worst needed | 5.803 ns, **172 MHz** (`u_pal cc_r`) | 3.185 ns, **314 MHz** (`sp_wm_q`) | 2.566 ns, **390 MHz** (`ls_v`) |
| Nangate45, endpoints over 3.03 ns | 26 | 3 | 0 |
| `sp_wm_q`, Nangate45 | 3.574 ns | 3.185 ns | 1.749 ns |
| ASAP7, worst needed | 4.231 ns, **236 MHz** | 2.179 ns, **459 MHz** | 1.741 ns, **574 MHz** (`ls_v`) |
| logic, Nangate45 | 422.6 k NAND2-eq | 421.6 k | 424.5 k |
| logic, ASAP7 | 338.6 k NAND2-eq | 337.0 k | 338.4 k |
| flip-flops | 32,077 | 32,098 | 32,097 |

Lines read: `p3-blk_syntax-nangate45`: "0 endpoints need more than 3.03 ns (330 MHz)", "(top) \ls_v[*][*] n= 66
worst 2.566 ns (390 MHz)", "(top) sp_wm_q[*] n= 3 worst 1.749 ns (572 MHz)"; `sta_summary.txt` "wns_ns -1.566";
ASAP7 "wns_ns -1.341" at the 0.4 ns target, "(top) \ls_v[*][*] n= 39 worst 1.741 ns (574 MHz)". The chip runs were
made on the working tree before the commit; the committed `blk_syntax.sv` differs from the file they read in one
comment line. The flip-flop count read one less than after the palette change although no register was added or
removed in the RTL; which one yosys merged or dropped was not looked up.

What is longest now in `blk_syntax` is `ls_v` / `ls_1` (the loop-filter level tables), then the rest below 2.3 ns.

**The whole tile engine** (`tile_syntax`, Nangate45, `--no-repair-timing` as the decoder run), `tools/chip_ends.py`:

| | missing 200 MHz | 250 | 300 | 400 | 500 | worst block |
|---|---:|---:|---:|---:|---:|---|
| before | 22 | 24 | 28 | 110 | 1233 | `u_blk/u_pal` 7.019 ns, 142 MHz |
| after the palette change | 0 | 0 | 3 | 119 | 950 | `u_blk` 3.796 ns, 263 MHz |
| after this change | 0 | 0 | 0 | 85 | 1170 | `u_blk` 2.851 ns, 351 MHz |

Line read: "group clk: 159468 endpoints listed; missing 200 MHz: 0, 250 MHz: 0, 300 MHz: 0, 400 MHz: 85, 500 MHz:
1170"; next after `u_blk`: `u_lr` 2.629 ns, `u_cdf` 2.540 ns, `u_msac` 2.536 ns. Without `repair_timing` the tile
engine is at 351 MHz before layout.

**Bit-exactness.**

| check | what it shows | line read |
|---|---|---|
| `EQUIV_ONLY="sp_word_min sp_wm_q" tools/equiv_rtl.sh blk_syntax HEAD~1 ...` | the word's minimum and its register get the same value as in the commit before, for every input and state | "equiv_rtl blk_syntax vs HEAD~1: 6 comparison points, 6 proven, 0 unproven (by SAT on each point; only sp_word_min sp_wm_q: 34221 of 34227 points not tried)" |
| the same on three wrong variants (the tree's top taking one half only; the column test off by one; the compare reversed) | the proof can fail | each "6 comparison points, 3 proven, 3 unproven", the three bits of `sp_word_min`, exit 1 |
| tile_syntax on `seg_tall_8bit.ivf`, `seg_tall_nomf_8bit.ivf` (segment ids predicted from the previous map) | the RTL tile syntax against the model on the streams that read the map | "OK: {'tiles': 32, 'blocks': 15844, 'txblocks': 44086, 'coefs': 222756, 'lrunits': 78, 'palblocks': 0, 'palpix': 0, 'rb_rows': 24016, 'inter_blocks': 11169, 'inter_frames': 14}" |
| three mutations of the tree against `seg_tall_8bit.ivf` in the tile bench | that those streams reach the changed logic | all three FAIL in frame 2 with "mismatches (rtl, model) {'seg': (7, 0)}" |
| `tile_syntax_inter` (three Argon streams) | | "OK: {'tiles': 46, 'blocks': 14236, 'txblocks': 34286, 'coefs': 34237, 'lrunits': 188, 'palblocks': 0, 'palpix': 0, 'rb_rows': 25517, 'inter_blocks': 1288, 'inter_frames': 8}" |
| `tile_syntax_screen`, `tile_syntax_plain` | | the lines of section 1, unchanged |
| `dec_top_small` | the whole decoder on the generated frames | "OK: {'frames': 12, 'tiles': 18, 'blocks': 119, 'txblocks': 4565, 'pixels': 221184, 'cycles': 366350, 'stage': 'recon', 'palblocks': 40, 'pipe_tail_cycles': 105024}" (366,350 cycles, as before the three changes) |
| dec_host on `seg_tall_8bit.ivf`, frames 3 and 5 on the RTL (two tile engines, the parameters of `dec_host_segband`; the other frames by the model) | the whole decoder with the host interface on frames that load the previous segmentation map | "OK: {'frames': 2, 'inter_frames': 2, 'model_only': 4, 'tiles': 4, 'bytes': 9672, 'pixels': 270336, 'ref_loads': 4, 'stage': 'lr', 'model_state_frames': 4, 'seg_ld_frames': 2, 'ld_cycles': 17515, 'ld_frames': 2, 'mf_frames': 2, 'mf_srcs': 3, 'mf_srcs_fwd': 0, 'sv_frames': 2, 'fs_frames': 2, 'cdf_area_frames': 2}" |

Not run: the nightly's full `dec_host_segband`, `dec_host_segband_slow` and `dec_host_te4` (hours each), and no
nightly as a whole on any of the three commits.

The whole module was not proven: its 34,227 points would take hours, and the points behind a memory's read port
cannot be proven by this method at all. The 34,221 points left out stand on the file comparison: `git diff
e633979 f76660f -- rtl/blk_syntax.sv` is the one hunk that defines `sp_word_min`.

**Clocks.** None added. The tiles' cycle counts on the segmentation streams, before and after: 32 tiles, sum
6,793,974 in both, every tile's count equal; on the three Argon inter streams: 46 tiles, sum 1,943,126 in both,
every tile's count equal.

**FPGA** (out-of-context, xcu200, `blk_syntax` with `u_pal` and `u_mvs` inside):

| | before (f8b3154) | after sections 1, 2 (e633979) | after this change |
|---|---:|---:|---:|
| CLB LUTs | 16,984 | 17,620 | 17,793 |
| of them `blk_syntax`'s own logic | 7,797 | 8,644 | 8,811 |
| of them `u_pal` | 3,055 | 2,844 | 2,834 |
| of them `u_mvs` | 6,132 | 6,132 | 6,148 |
| CLB registers | 5,882 | 5,891 | 5,881 |

The tree costs 173 LUTs here. **Not explained:** the palette change of section 1, which made `pal_syntax` alone 240
LUTs smaller, shows as 847 LUTs more in `blk_syntax`'s own logic when synthesised inside it (636 more in total),
although no line of `blk_syntax.sv` changed between those two runs. Vivado partitions a module of this size for
synthesis and optimises across the instance boundary, so the split by instance is not exact, but that is a guess
and was not tested. The figure to trust for the FPGA is the image build's utilisation, which this work did not run.

Warnings: the same kinds in the three logs; Synth 8-3917 ("port driven by constant", on Vivado's own partitions
`blk_syntax__GBn`) 10, 4 and 3 times; Synth 8-3936 x5, Timing 38-242 x1, Synth 8-6014 and Synth 8-7129 cut off at
100 in all three. No new kind. Verilator with every warning kind on: the same 246 warnings before and after.

### The tool's option

`EQUIV_ONLY="name ..."` makes `tools/equiv_rtl.sh` prove only the named points. It has a trap, found by running it
on wrong variants before trusting it: every wire that has the same name in both versions is a comparison point,
and a register is proven from the point in front of it. With `EQUIV_ONLY=sp_wm_q` (the register alone) the three
wrong variants above were reported "3 proven, 0 unproven", because `sp_wm_q` follows from `sp_word_min`, a point
that was not tried. The wire the changed logic drives has to be named. The tool's header says so.

# Second round: the blocks between 225 and 400 MHz (K60-183)

With sections 1 to 3 merged the whole decoder was synthesised again (commit 36f8a3d, Nangate45, no
`repair_timing`, atium `~/chip/decoder-nangate45-36f8a3d`): 225 MHz, the worst path now in `cfl`. The goal is
4K60 on the chip RTL with margin, so this round takes every block of the reconstruction and syntax stages that
needed more than 2.5 ns in that run to at least 400 MHz as a block: chroma from luma, the warp setup, the warp
samples' sums in block syntax, intra prediction, and three groups of `recon_top`'s own registers. (`msac` is
K60-186; `lf_feed`, `lf_stream`, `nz_mem`, `cdef_stream` and `coef_rd` are on branch k60-mem.) Before = `next` at
fdc1b33, whose RTL is that of 36f8a3d. Branch `k60-clk2`.

| block | decoder run, arrival | Nangate45 before | Nangate45 after | ASAP7 before | ASAP7 after | clocks added |
|---|---:|---:|---:|---:|---:|---:|
| 4. chroma from luma (`cfl`) | 4.406 ns | 3.357 ns, 298 MHz | 1.598 ns, 626 MHz | 2.345 ns, 426 MHz | 1.074 ns, 931 MHz | 0 |
| 5. warp setup (`warp_setup`) | 3.14 ns | 2.910 ns, 344 MHz | 2.106 ns, 475 MHz | 1.971 ns, 507 MHz | 1.556 ns, 643 MHz | 0 |
| 6. warp samples' sums (`blk_syntax`) | 2.865 ns | 2.566 ns, 390 MHz | 2.043 ns, 489 MHz | 1.741 ns, 574 MHz | 1.365 ns, 733 MHz | 0 |
| 7. intra prediction (`ipred`) | 2.95 ns | 2.806 ns, 356 MHz | 2.162 ns, 463 MHz | 1.803 ns, 555 MHz | 1.390 ns, 719 MHz | 0 |
| 8. `recon_top`'s own registers (no `repair_timing`) | 2.856 ns | 2.826 ns, 354 MHz | 2.279 ns, 439 MHz | 1.819 ns, 550 MHz | 1.451 ns, 689 MHz | 0 |

No clock was added anywhere: every cycle count compared before and after is equal. FPGA: `cfl` 12 DSPs to 4 (one
a lane); LUTs down in `cfl`, `warp_setup`, `blk_syntax` and `ipred`. `recon_top` as a whole: 16 DSPs fewer, 275
LUTs and two RAMB18 more (the
quantiser tables, which both tools now build as ROMs: section 8).

**How it was measured**: as in the first round ("How it was measured" above), with these differences. Run
directories are atium `~/chip/k183b/<tag>-<module>-<library>/` and `~/chip/k183b/ooc/`. The block runs of sections
4 to 7 include `repair_timing`; `recon_top` (section 8) is 2.6 million cells as a block and was run with
`--no-repair-timing`, as the decoder was, so its row is the stricter measurement. `tools/chip_ends.py
<run>/sta_ends.txt 1.0` gives each table's line.
For arithmetic that `tools/equiv_rtl.sh` cannot decide in reasonable time (64-bit shifters, multipliers), the
identity was checked on every input, or on every input of a narrower width plus random ones, as each section says.

**Not done in this round**: `u_lr` in the tile engine (`st` / `plane`, 2.675 ns in the decoder run) and the
self-guided filter's `q1_p` (`u_ab0` / `u_ab1`, 2.524 ns) were third in the order and were not started. `itx_lvl`
(`u_itx/g_lvl.u_lvl`), which was on no list, needs 2.831 ns
inside `recon_top` without the repair step and is the worst block there now (section 8).
The whole decoder was not synthesised again, so its new worst path is not measured.

## 4. Chroma from luma (`cfl`)

### What the long path was

Not the multiply. `cfl` (rewritten in K60-174, docs/intra-throughput.md) takes the luma under the block a run of 16
samples at a time and, in its second stage, clamps the run's values at the last available luma column, stores them
and adds up the ones inside the block. That stage did four things in one clock:

1. the last available chroma column (`jmax`) from the caller's `luma_avail_w`, which recon_top forms in the same
   clock from the transform block's position (`max_luma_w - (t.x << sub_x)`: the decoder's path starts at a
   register of recon_top and spends 0.82 ns there before it enters `cfl`);
2. for each of the 16 lanes a compare of its column with `jmax`, and a 16-to-1 choice of the value at `jmax`;
3. the lane's value or the clamped one;
4. the sum, written as the loop `if (lane is inside the block) s += value`: sixteen additions **in series**, each
   behind a multiplexer, which no synthesis tool turns into an adder tree.

19 endpoints, the 19 bits of the row sum `s2`: 4.406 ns arrival in the decoder (`u_dec/u_rc/_1487388_` to
`u_dec/u_rc/u_cfl/s2[18]`), 3.321 ns in the block alone (from the `sub_x` port). Every other endpoint of `cfl`
needs less than 2.5 ns in both; the multiply path (`e_d` to `out_pix16`) read 2.366 ns in the decoder.

### The new structure

No clock is added; the stages and what each register means are as before.

- **The lane flags are formed in stage 1**, beside the lane values and registered with them: which lanes hold an
  available column (`r1_av`), which are inside the block and summed (`r1_in`), which lane holds the last available
  column (`r1_pidx`) and whether it is in this run or a later one (`r1_ph`, `r1_jge`). They follow from the run's
  number and from inputs that hold still for the whole load (`luma_avail_w`, `sub_x`, `log2w`: the module's header
  already said these are read while the runs are handed over, and stage 2 read them a clock after stage 1 did). So
  stage 2 starts at registers and the caller's subtraction is no longer in front of the sum. 39 flip-flops.
- **The sum is one sum of sixteen masked terms** (`s2_c = sum of cv[c] & {r1_in[c]}`), which the tool builds as a
  carry-save tree and one carry chain.
- **The emit is one product and one addition.** `dc + Round2Signed(alpha * d, 6)` was the product, a negation, an
  addition of 32, a shift, a second negation, the addition of `dc` and the clip. Round2Signed(x, 6) is
  `(x + 32) >> 6` for x >= 0 and `(x + 31) >> 6` (arithmetic) for x < 0, and `dc` can be added above the six bits
  shifted out, so the value is `(alpha * d + {dc, 31 or 32}) >>> 6`, with 31 or 32 chosen by the operands' signs (a
  product of 0 rounds to 0 with either). This is the form of one DSP block (A * B + C), and it is what cuts the
  FPGA's count: Vivado had built three DSPs a lane from the old form.

### Measurements

After = commit ab65e58. Before = `next` at fdc1b33. Run directories: atium `~/chip/k183b/<tag>-<module>-<library>/`
(tags `base`, `c1`), FPGA `~/chip/k183b/ooc/cfl-base`, `cfl-c1`.

**Chip, pre-layout** (`cfl` as top, EL = 4):

| | before | after |
|---|---:|---:|
| Nangate45, worst needed | 3.357 ns, **298 MHz** (`s2`) | 1.598 ns, **626 MHz** (`out_pix16`) |
| Nangate45, endpoints missing 300 / 400 / 500 MHz | 1 / 17 / 66 | 0 / 0 / 0 |
| ASAP7, worst needed | 2.345 ns, **426 MHz** | 1.074 ns, **931 MHz** |
| logic, Nangate45 | 185.1 k NAND2-eq | 184.6 k NAND2-eq |
| logic, ASAP7 | 144.1 k NAND2-eq | 144.2 k NAND2-eq |
| flip-flops | 16,205 | 16,242 (+37) |

Lines read: `base-cfl-nangate45`: "| (top) | 3.357 | 298 | 0 | 0 | 1 | 17 | 66 | 16400 |", worst endpoints `s2[17]`
3.321 ns arrival, `s2[18]` 3.297; `c1-cfl-nangate45`: "| (top) | 1.598 | 626 | 0 | 0 | 0 | 0 | 0 | 16437 |", worst
`out_pix16[34]` 1.572 ns arrival. ASAP7 `sta_summary.txt`: "wns_ns -1.945" before, "wns_ns -0.674" after, at the
0.4 ns target. 39 flip-flops were added in the RTL and the netlist has 37 more; which two yosys merged was not
looked up. (Most of the block's gates and flip-flops are its two 64-word stores, which the chip netlist builds from
flip-flops because they are read asynchronously: chip-figures.md's to-do item 4, not touched here.)

**Bit-exactness.**

| check | what it shows | line read |
|---|---|---|
| `EQUIV_ONLY="o_c out_pix16" tools/equiv_rtl.sh cfl HEAD` (before the commit) | the emit arithmetic gives the same pixel for every difference, alpha, dc and bit depth: a proof | "equiv_rtl cfl vs HEAD: 240 comparison points, 240 proven, 0 unproven (by SAT on each point; only o_c out_pix16: 17110 of 17350 points not tried)" |
| the same on two wrong variants (always 32; the sign taken from one operand) | the proof can fail | each "240 comparison points, 192 proven, 48 unproven" (the 48 bits of `o_c`) |
| `cfl` unit bench, 1500 cases, EL 4 and EL 8 | the block against `intra_model` (8 / 10 bit, 4:2:0, 4:2:2, 4:4:4, luma cut at the frame edge), every block's clocks against the rule | "OK: 1330 CfL blocks match the model, each in the clocks of the rule (EL 4, R_CFL_W 87242 in all); subsampling: {(1, 1): 663, (1, 0): 320, (0, 0): 347}"; EL 8: "... (EL 8, R_CFL_W 48134 in all) ..."; the same two lines before the change |
| Argon test60, test7463 (CfL blocks), model-free against the reference pictures | the decoder's pictures | "OK: {'frames': 1, 'tiles': 1, 'blocks': 0, 'txblocks': 0, 'pixels': 9023, 'cycles': 20992, 'stage': 'recon', 'pipe_tail_cycles': 2048}", "OK: {'frames': 1, 'tiles': 3, 'blocks': 0, 'txblocks': 0, 'pixels': 65536, 'cycles': 61696, 'stage': 'recon', 'pipe_tail_cycles': 87680}" |
| a 4K picture's crop with CfL (`g6crop_q44.ivf`, frame 0, 1024 x 576), against the model | the decoder's blocks and pictures on real content | "OK: {'frames': 1, 'tiles': 1, 'blocks': 2126, 'txblocks': 8178, 'pixels': 884736, 'cycles': 746064, 'stage': 'recon', 'palblocks': 4, 'pipe_tail_cycles': 152576}" |
| `dec_top_small` (12 seeds), natural_lf_only 8 bit frames 0, 1 and 10 bit frame 0, Argon test6617, `dec_host_gen` | nothing else moved | the lines under Clocks |

**Which runs used CfL**, by the reconstruction FSM's state counters (`TS_PERF`): test60 "CFL_L 208, CFL_W 160";
test7463's three tiles "CFL_L 196 / 120 / 92, CFL_W 172 / 120 / 60"; the 4K crop "CFL_L 4498, CFL_W 4798" (the
same before). The generated frames, the natural
streams' first frames and test6617 have no CfL block (no CFL counter in their logs).

**Does the bench reach the new registers?** Seven single-line faults in the stage-1 flags, each against the unit
bench (600 cases):

| fault | result |
|---|---|
| `r1_pidx` one lane off | FAIL |
| the block-width test `<=` for `<` (`r1_in`) | FAIL |
| the flags formed from the run number a stage late (`r1_run` for `q_run`) | FAIL |
| the sum masked by `r1_av` instead of `r1_in` | FAIL |
| the availability test `<` for `<=` (`r1_av`) | passes: the lane at the last available column then takes the clamp value, which is that lane's own value |
| `r1_ph` set whenever the last available column is in this run or a later one | passes: `lastv` then takes a value in an earlier run of the row, and the run that holds the column overwrites it before any lane reads it |
| `r1_jge` set only when the column is in this run | passes: it differs only for lanes that are neither stored nor summed |

The three that pass are the same function on every input the block can get, for the reasons given; they are not
gaps in the bench. The stage-2 change is not covered by a proof (it adds registers), only by the bench and these
faults.

**Clocks.** None added. `R_CFL_W` of the unit bench: 87,242 (EL 4) and 48,134 (EL 8) in all, before and after, and
every block is held to the rule. Decoder cycle counts, before and after:

| run | before | after |
|---|---:|---:|
| Argon test60, `cycles` | 20,992 | 20,992 |
| Argon test7463 | 61,696 | 61,696 |
| Argon test6617 | 133,376 | 133,376 |
| the 4K crop, frame 0 | 746,064 | 746,064 |
| `dec_top_small` | 366,350 | 366,350 |
| natural_lf_only_8bit frames 0, 1 | 138,514 | 138,514 |
| natural_lf_only_10bit frame 0 | 71,569 | 71,569 |
| `dec_host_gen`, `ld_cycles` | 35,099 | 35,099 |

**FPGA** (out-of-context, xcu200, `cfl`, EL = 4):

| | before | after |
|---|---:|---:|
| CLB LUTs | 2,472 (1,920 logic, 552 memory) | 2,438 (1,886 logic, 552 memory) |
| CLB registers | 770 | 802 |
| DSPs | **12** | **4** |

One DSP a lane, which is what a 6 x 16 multiply with an addition needs. Warning kinds and counts are the same in
both logs (Netlist 29-101 x1, Timing 38-242 x1).

## 5. Warp setup (`warp_setup`)

### What the long paths were

`warp_setup` turns a warped block's least-squares sums (or the frame's global motion parameters) into the affine
parameters and the shear, about 20 to 38 clocks a warped block, with one shared 64 x 32 multiplier. Three of its
states did too much in a clock (block alone, Nangate45: 2.910 ns, 116 endpoints over 2.5 ns; in the decoder 3.165
ns, 138 endpoints):

1. **`dfac`, `m_b` (the divisor factor), 2.88 ns.** `resolve_divisor` of the shear (of p2) was done whole in
   `W_SH0`: the magnitude, its floor log2, then the spec's `f = Round2(a - 2^n, n - 8)` (or `(a - 2^n) << (8 - n)`),
   written as a 64-bit subtraction, a 64-bit addition and two 64-bit shifts in series, the 257-entry table, the
   negation. The local divisor (of the determinant) already had its first half in a clock of its own (K60-163) but
   shared the same second half, with a 32-bit left shift behind it.
2. **`d0` (delta before rounding), 2.86 ns.** `W_SD2` rounded the 64-bit product by the divisor's shift
   (Round2Signed: the magnitude, an addition, a 64-bit shift, a negation), subtracted it from p5 over 64 bits and
   clamped.
3. **`q[2..5]` and `g0`, 2.5 ns.** The same Round2Signed and a clamp.

### The new structure

No clock added; the states and their order are as before.

- **The divisor's index from one shift.** With the divisor's top bit at n, `f` is the eight bits of `a` below the
  top bit plus the next bit as rounding. So `a` is shifted up until its top bit is bit 63, and `f` is bits 62..55
  plus bit 54: one 64-bit shift and a 9-bit increment in place of four 64-bit operations. (`a = 0`, which is no
  divisor, keeps the index the long form gave it, 256.)
- **The shear's divisor in two halves**, as the local one: the magnitude of p2 and its floor log2 are registered a
  clock before `W_SH0` (`sh_a`, `sh_n`, `sh_neg`): from `gm_p` in the clock of `start` in the global case (where
  `W_SH0` is the next clock), in `W_V` in the local case (q[2] is final since `W_Q2`).
- **Round2Signed as one addition and an arithmetic shift**: for v < 0 the spec's `-((-v + h) >> s)` is
  `floor((v + h - 1) / 2^s)`, so the half is added, less one for a negative v, and the shift keeps the sign. No
  magnitude before and no negation after.
- **Delta over two clocks.** `W_SD2` registers the rounded product clamped to 26 bits (`d_r`) and `d0 = clip16(p5 -
  d_r - 2^16)` is formed in `W_FIN`, in front of the rounding to delta and the validity test, which are short. The
  26-bit clamp does not change `d0`: p5 - 2^16 lies within +-(2^23 + 2^16), so a rounded product beyond +-2^25 puts
  `d0` at the same end of its range either way.

**A tool matter found on the way.** yosys's `fsm` pass takes a register that is loaded from a priority encoder's
constants for a state register: in the base run it recoded `dv_n` (the determinant's floor log2) as a 64-state
machine, and on the new `sh_n`, which has two such sources, it did not finish (86 MB of transition table in 13
minutes, job stopped). Both registers now carry `(* fsm_encoding = "none" *)`. Any register of that shape in
another block is exposed to the same; the flow (`synth/chip`, the `fsm` step of `flow.ys`) was not changed here.

### Measurements

After = commits 9dc7a51 and f4bb8e2 (the second narrows one function variable for the lint; the chip runs are of
the first). Run directories `~/chip/k183b/base-warp_setup-*`, `w3-warp_setup-*`; FPGA
`~/chip/k183b/ooc/warp_setup-base`, `-w4`.

**Chip, pre-layout** (`warp_setup` as top):

| | before | after |
|---|---:|---:|
| Nangate45, worst needed | 2.910 ns, **344 MHz** (`dfac`) | 2.106 ns, **475 MHz** (`q`) |
| Nangate45, endpoints missing 400 / 500 MHz | 116 / 161 | 0 / 83 |
| ASAP7, worst needed | 1.971 ns, **507 MHz** | 1.556 ns, **643 MHz** |
| logic, Nangate45 | 51.2 k NAND2-eq | 46.2 k NAND2-eq |
| logic, ASAP7 | 40.1 k NAND2-eq | 37.0 k NAND2-eq |
| flip-flops | 1,161 | 1,196 |

Lines read: `base-warp_setup-nangate45`: "| (top) | 2.910 | 344 | 0 | 0 | 0 | 116 | 161 | 1348 |", worst arrivals
`dfac` 2.884, `d0` 2.861, `m_b` 2.803, `q` 2.528, `g0` 2.462; `w3-warp_setup-nangate45`: "| (top) | 2.106 | 475 | 0 |
0 | 0 | 0 | 83 | 1383 |", worst arrivals `q` 2.080, `prod` 2.052 (the 64 x 32 multiplier), `g0` 2.017, `d_r` 1.978.
ASAP7 `sta_summary.txt`: "wns_ns -1.571" before, "wns_ns -1.156" after, at the 0.4 ns target.

Two intermediate forms were measured and are not what is committed: with the shear's halves and the new rounding
but the old index arithmetic, 2.866 ns (`dfac` 2.841, from the state register through the shared index
arithmetic); with a third form of Round2Signed (the shift first, then a carry from the bits shifted out), 3.028 ns
(`q` 2.917 against 1.989): slower, so the add-first form stayed.

**Bit-exactness.**

| check | what it shows | line read |
|---|---|---|
| `warp_setup` unit bench, 6000 cases (seed 3) and 3000 (seed 1) | parameters, shear and validity against `recon_model` (`warp_estimation`, `setup_shear`), local and global | "OK: {'local': 3644, 'local_valid': 2992, 'global': 2356, 'global_valid': 2245, 'cycles_max': 38}", "OK: {'local': 1794, 'local_valid': 1454, 'global': 1206, 'global_valid': 1150, 'cycles_max': 38}"; the same two lines before the change |
| the two formulas against the specification's, in Python | Round2Signed: every 10-bit v and shift, 2,000,000 random 64-bit cases, the extremes; the divisor index: every a below 2^16, 2,000,000 random up to 64 bits, powers of two and their neighbours | "formulas agree" |
| `inter_warp_8bit.ivf` through the decoder (`test_dec_inter`, 7 inter frames) | the pictures; the block FSM spent 1,966 clocks in `B_MC_WSET` and 15,088 in `B_MC_WSET_W` (waiting on `warp_setup`), the same before and after | "OK: {'frames': 8, 'inter_frames': 7, 'tiles': 8, 'blocks': 4642, 'txblocks': 6396, 'pixels': 1179648, 'cycles': 1973589, 'stage': 'recon', 'ref_loads': 7, ..."; 1,973,589 cycles before as well |

The bench was in no suite; it is in the nightly now (`warp_setup_unit`). **No proof by `tools/equiv_rtl.sh`**: the
attempt on the Round2Signed rewrite alone (64-bit adders and shifters, SAT on each point) had not ended on its
first wrong variant after 38 minutes and was stopped; the index rewrite is equal only for n = floor log2 of a,
which a register-by-register proof does not know; the rest adds registers.

**Does the bench reach the changes?** Single-line faults, each against the unit bench (1500 cases):

| fault | result |
|---|---|
| the global case does not load the shear's half (`sh_*` stale) | FAIL, "iter 4 global: shear (1344, 1920, 896, 1344) vs model (1344, 1920, 832, 1344)" |
| the local case does not load it | FAIL, "iter 0 local: valid 0 vs model 1" |
| the half taken from q[5] / from gm_p[5] | FAIL, FAIL |
| Round2Signed without the "less one for a negative v" | FAIL, "iter 207 local: shear (-1984, 1408, -1600, 3392) vs model (-1984, 1408, -1664, 3392)" |
| Round2Signed's half as 2^s | FAIL |
| `d0` from q[4] | FAIL |
| the index without its rounding bit; the shift one short | FAIL, FAIL |
| the shear's divisor always positive (`sh_neg` = 0) | passes: p2 is never negative (the local one is clamped to 57345..73727, a global one is 2^16 plus a bounded difference) |
| `d_r` clamped at 2^20 instead of 2^25 | passes: for the p5 the bench and the syntax produce, 2^20 saturates `d0` as well |

**Clocks.** None added: the decoder's cycle count on the warp stream is the same (above), and the bench's runs end
at the same simulated time before and after (826,171 ns for the 3000
cases, 1,669,671 ns for the 6000; 10 ns a clock), 'cycles_max': 38 in both.

**FPGA** (out-of-context, xcu200, `warp_setup`):

| | before | after |
|---|---:|---:|
| CLB LUTs | 3,235 | 2,982 |
| CLB registers | 868 | 913 |
| DSPs | 11 | 11 |

Warning kinds and counts are the same in both logs (Netlist 29-101 x1, Synth 8-3332 x97, Synth 8-6014 x12, Timing
38-242 x1).

## 6. The warp samples' least-squares sums (`blk_syntax`, `ls_v` / `ls_1`)

Round one's table calls these the loop-filter level tables. They are not: `ls_v` (7 x 32 bits) holds the sums A00,
A01, A11, Bx0, Bx1, By0, By1 of a warped block's samples (spec 7.11.3.8), which the syntax stage accumulates while
it scans the neighbours and hands to `warp_setup` in the block record; `ls_1` is the first sample's terms, kept for
the case that only one sample is valid.

### What the long path was

`S_WS_P` handles one sample. In one clock it went from the registered neighbour entry (`cj`, the candidate's motion
vector and position) through the block centre and the two differences (four additions and the +-`LS_MV_MAX`
validity compares), seven 16 x 16-bit `ls_product` terms and the seven 32-bit accumulators: 2.566 ns in the block
alone (worst of the block, with `sp_wm_q`'s neighbours fixed in round one), 2.865 ns in the decoder, 339 endpoints
over 2.5 ns there (257 of `ls_v`, 82 of `ls_1`).

### The new structure

`S_WS_P` registers what the products need, the sample's `(sx, sy, dx, dy)` and three flags (first sample, valid,
the zero case), and raises `ls_go`. The products and the additions are done in the next clock, whatever state the
FSM is in by then. No clock is added: the next sample's `S_WS_P` is at least four clocks later (the scan reads the
next neighbour first), and the sums are read into the block record after the scan has ended.

### Measurements

After = commit 76f325d. Before = round one's runs of the same RTL (`git diff 36f8a3d fdc1b33 -- rtl` is empty):
`~/chip/k183/p3-blk_syntax-*`, `~/chip/k183/ooc/blk_syntax-p3`. After: `~/chip/k183b/b1-blk_syntax-*`,
`~/chip/k183b/ooc/blk_syntax-b1`.

**Chip, pre-layout** (`blk_syntax` as top, with `u_pal` and `u_mvs` inside):

| | before | after |
|---|---:|---:|
| Nangate45, worst needed | 2.566 ns, **390 MHz** | 2.043 ns, **489 MHz** (in `u_mvs`; `blk_syntax`'s own 2.018 ns) |
| Nangate45, endpoints missing 400 / 500 MHz | 16 / 953 | 0 / 118 |
| ASAP7, worst needed | 1.741 ns, **574 MHz** | 1.365 ns, **733 MHz** |
| logic, Nangate45 | 424.5 k NAND2-eq | 426.0 k NAND2-eq |
| logic, ASAP7 | 338 k NAND2-eq | 340 k NAND2-eq |
| flip-flops | 32,097 | 32,157 (+60) |

Lines read: before "| (top) | 2.566 | 390 | 0 | 0 | 0 | 16 | 251 | 6027 |"; after "| u_mvs | 2.043 | 489 | 0 | 0 |
0 | 0 |
117 | 1824 |" and "| (top) | 2.018 | 496 | 0 | 0 | 0 | 0 | 1 | 6087 |", worst own endpoint `ls_v` at 1.987 ns arrival.
ASAP7 `sta_summary.txt`: "wns_ns -1.341" before, "wns_ns -0.965" after.

**Bit-exactness and clocks.** `test_tile_syntax` compares every block record (the seven sums among its fields)
with the model and prints each tile's clocks.

| run | what it has | line read | tile clocks, before = after |
|---|---|---|---|
| `inter_warp_8bit.ivf` (7 inter frames, 8 tiles) | 368 LOCALWARP blocks | "OK: {'tiles': 8, 'blocks': 2321, 'txblocks': 6396, 'coefs': 42762, 'lrunits': 0, 'palblocks': 0, 'palpix': 0, 'rb_rows': 12008, 'inter_blocks': 983, 'inter_frames': 7}" | 1,020,752 in all, the eight lines equal |
| the inter set (46 tiles; Argon and generated) | 1288 inter blocks | "OK: {'tiles': 46, 'blocks': 14236, ... 'inter_blocks': 1288, 'inter_frames': 8}" | 1,943,126 in all, the 46 lines equal |

**Does the bench reach the new registers?** Single-line faults against `inter_warp_8bit.ivf`:

| fault | result |
|---|---|
| `ls_sx` and `ls_sy` swapped into the products | FAIL, "mismatches (rtl, model)" |
| `ls_go` held a second clock | passes: `ls_ok` and `ls_first` are consumed with it, so a second clock adds nothing (checked by reading, the flags are cleared with `ls_go`) |
| `ls_first` never set; `ls_ok` always set; the zero case dropped | **pass**, on this stream and on the three Argon inter streams of the set |

The last line is a gap in the tests, older than this change: no stream at hand has a warped block whose first
sample is the only one, an invalid sample, or the zero case, so those three branches are covered by reading the
code only (they are the same expressions as before, moved a clock). The Argon inter-warp streams of the full
suite (card-load) would be the place to look for one.

**FPGA** (out-of-context, xcu200, `blk_syntax`):

| | before | after |
|---|---:|---:|
| CLB LUTs | 17,793 | 16,818 (16,214 logic, 604 memory) |
| CLB registers | 5,881 | 5,963 |
| DSPs | 11 | 11 |

Warning kinds are the same (Synth 8-3917, 8-3936, 8-6014, 8-7129, Timing 38-242).

## 7. Intra prediction (`ipred`): the computed edge values

### What the long path was

Before a directional block is predicted, the sequencer filters or upsamples its edges and fixes the corner
(spec 7.11.2.4 with 7.11.2.9, 7.11.2.11, 7.11.2.12). Each computed value went, in one clock, from the stage's
state (`l_fi`) through the choice of the read address, the read of the 65-entry edge store, the five-term edge
filter (or the upsampler's four terms and its clip, or the corner's three-term filter), and then through the merge
of the write requests into the registers in front of the edge banks (`bwdA_r`, `bwdL_r`): 2.78 ns in the block
alone, 96 endpoints (48 + 48); 2.95 ns in the decoder. Behind them `fi_m_r` (2.51) and `s_prep` (2.48).

### The new structure

A computed value is no longer posted as a write request. Its operands are registered instead (`aw_*`: which
side, the edge index, the five samples read, the strength or the upsampler's flag) and the value is formed in the
clock in which its write lands, directly in front of the bank's write data, where it shares the multiplexer with
the registered request. The corner is the same filter at strength 2 on (left[0], above[-1], above[0]) and goes
the same way. The write lands in the clock it landed in before, so nothing in the sequencer moves and no clock is
added. A pipeline stage inside the filter was the alternative; it would have cost up to four clocks a
directional block and was not taken.

### Measurements

After = commits d7de6b2 and f4bb8e2. Runs `~/chip/k183b/base-ipred-*`, `i1-ipred-*`; FPGA
`~/chip/k183b/ooc/ipred-base`, `-i2`.

**Chip, pre-layout** (`ipred` as top, NL = 4):

| | before | after |
|---|---:|---:|
| Nangate45, worst needed | 2.806 ns, **356 MHz** (`bwdL_r`) | 2.162 ns, **463 MHz** (`fi_m_r`) |
| Nangate45, endpoints missing 400 MHz | 103 | 0 |
| ASAP7, worst needed | 1.803 ns, **555 MHz** | 1.390 ns, **719 MHz** |
| logic, Nangate45 | 410.0 k NAND2-eq | 412.0 k NAND2-eq |
| logic, ASAP7 | 325 k NAND2-eq | 332 k NAND2-eq |
| flip-flops | 20,789 | 20,863 (+74) |

Lines read: before "| (top) | 2.806 | 356 | 0 | 0 | 0 | 103 | 955 | 21024 |", worst arrivals `bwdL_r` 2.778, `bwdA_r`
2.776, `fi_m_r` 2.510, `s_prep` 2.475; after "| (top) | 2.162 | 463 | 0 | 0 | 0 | 0 | 6479 | 21098 |", worst arrivals
`fi_m_r` 2.136, `s_prep` 2.134, the edge banks 2.033. ASAP7 `sta_summary.txt`: "wns_ns -1.403" before, "wns_ns
-0.990" after. More endpoints miss 500 MHz after than before (6,479 against 955), nearly all of them the edge
banks at 2.03 ns.
`repair_timing` is run on the worst path only (`-repair_tns 0`), so what it leaves below the worst differs from run
to run; that this explains the count was not tested. `fi_m_r` and `s_prep` were not changed in the RTL and read
2.14 ns after, 2.5 before.

**Bit-exactness and clocks.**

| check | line read (the same before and after) |
|---|---|
| `ipred` unit bench, 3000 blocks, NL 4 | "OK: 3000 blocks match the model, each in the clocks of the rule (NL 4, R_IP_W 608346 in all)" |
| the same, NL 8 | "OK: 3000 blocks match the model, each in the clocks of the rule (NL 8, R_IP_W 354106 in all)" |
| the decoder suites of section 9; of them the 4K crop spends 122,534 clocks in `R_EDGE` and 171,977 in `R_IP_W`, the same before and after | "OK: {'frames': 1, 'tiles': 1, 'blocks': 2126, 'txblocks': 8178, 'pixels': 884736, 'cycles': 746064, 'stage': 'recon', 'palblocks': 4, 'pipe_tail_cycles': 152576}" |

The unit bench holds every block to the clock rule, and `R_IP_W` in all is the same number before and after:
no clock added.

**Does the bench reach the new registers?** Eight single-line faults, each against the unit bench; all eight
FAIL (for example "AssertionError: case 16 m4/+3 8x16 bd10 hl1 ha1 ft1 efe1 apx8 lpx16: 24 bad"): the write to
both sides dropped, the corner's strength, the edge index one off, the upsampler's flag, the side of an upsample
and of a filter, the value formed a clock late, the strength taken unregistered.

**FPGA** (out-of-context, xcu200, `ipred`):

| | before | after |
|---|---:|---:|
| CLB LUTs | 12,187 (9,659 logic, 2,528 memory) | 12,103 (9,575 logic, 2,528 memory) |
| CLB registers | 1,345 | 1,431 |
| DSPs | 63 | 63 |

Warning kinds and counts are the same in both logs (Netlist 29-101 x1, Synth 8-3936 x25, Timing 38-242 x1). The
first form (d7de6b2) had one more Synth 8-3936, "Found unconnected internal register 'aw_e_r_reg' and it is
trimmed from '10' to '9' bits": the register is 9 bits since f4bb8e2.

## 8. Reconstruction's own paths (`recon_top`: dequantisation and the two blends)

### What the long paths were

Three groups of registers of `recon_top` itself (not of a block inside it) needed more than 2.5 ns in the decoder
run:

1. **`q_eff_r`, the effective quantiser (15 endpoints, 2.856 ns).** Every dequantisation clock started at the
   transform block's record and the tile header and went through the segment's quantiser index (an addition and a
   clamp), the plane's delta (a second addition and clamp), the two 256-entry quantiser tables (`dc_qlookup`,
   `ac_qlookup`, three bit depths each), the choice between them, and then the quantiser-matrix product with its
   rounding. Everything in front of the product is the same for the whole transform block.
2. **`mb_b_pix`, the masked compound blend (48 endpoints, 2.706 ns).** From the mask banks' read data through the
   4:2:0 sum of four mask values, two 7 x 17 products (`m p0`, `(64 - m) p1`), their sum, the rounding, a variable
   shift and the clip.
3. **`ob_b_pix`, the OBMC / inter-intra blend (13 endpoints over 2.5 ns, 2.593 ns).** From the frame memory's
   read data through two 7 x 12 products, their sum and the rounding.

### The new structure

No clock added in any of the three.

- **The quantisers are registered** (`dc_q_r`, `ac_q_r`, `use_qm_r`, 31 flip-flops). The register is loaded every
  clock from the same expressions as before; the transform block's record is taken at least three clocks before
  its first coefficient is dequantised (`R_SETUP`, `R_RESID`, the first position of `R_DQ`), and does not change
  until the next block is taken, so by the first dequantisation the register holds the block's values. In
  simulation a check stops the run if a dequantisation clock ever sees the register differ from the expression.
- **The masked blend is one sum behind the mask value.** `m p0 + (64 - m) p1` is `m (p0 - p1) + 64 p1`. The
  difference is formed with the A register, a clock before the blend (`mb_a_d`; the first predictions are no
  longer kept), and the product is written as its seven rows, one for each bit of `m`, summed with `64 p1` and
  the rounding in one carry-save sum. The shift and the clip behind it are unchanged.
- **The OBMC blend's early term is formed a clock ahead.** In `m f + (64 - m) a + 32` only `f`, the frame
  memory's read data, is late. `(64 - m) a + 32` is registered in the A2 clock (`ob_a3_e`, in place of the copy
  of `a`), and the A3 clock has one product with the late operand and one addition.

Two forms were tried on the way and are not what is committed. 185d569 wrote both blends as `m (x - y) + 64 y`
with the `*` operator. For OBMC that was a mistake: it put the subtraction in front of the product on the late
operand, and from `recon_top`'s port to `ob_b_pix` it read 1.74 ns where the two products had 1.46 (found when
the block run was read endpoint by endpoint; a48b1d8 replaced it). For the masked blend the `*` form left 4
endpoints at 2.534 ns; the path was then synthesised alone between registers, with the repair step (`mb_probe`,
a module of about 350 flip-flops kept at atium `~/logs/k183b/mb_probe.sv`, not in the repository; runs
`~/chip/k183b/probe-0` to `probe-3`):

| form of the masked blend | needed ns |
|---|---:|
| two products (fdc1b33) | 2.637 |
| one product, the subtraction in the same clock (185d569) | 2.506 |
| one product, the difference registered (1f5a4cf) | 2.408 |
| the seven rows written out, the difference registered (e0aee0d) | 2.055 |

Why the `*` form is slower was not looked up in the netlist (presumably the multiplier is built on its own and the
other terms are added behind it); the
rows written out become one sum with the other terms, as the row sum of `cfl` did (section 4).

### Measurements

After = commit 9d9c10c (185d569, a48b1d8, 1f5a4cf, e0aee0d and 9d9c10c are this section's). `recon_top` as its own
top is 2.6 million cells (it holds `ipred`, `cfl`, the inverse transform, motion compensation and the warp
setup), so it was run without `repair_timing`, as the decoder was: the figures compare with the decoder table's,
not with sections 4 to 7. Runs `~/chip/k183b/base-recon_top-*`, `r4-recon_top-*` (and `r1-recon_top-nangate45`,
of 185d569). The first base run, with `repair_timing`, was stopped after 69 minutes: that step repairs the worst
path only (`-repair_tns 0`), which is in `cfl`, and had not ended.

**Chip, pre-layout, no `repair_timing`** (`recon_top` as top; "own" = registers of `recon_top` itself):

| | before | after |
|---|---:|---:|
| Nangate45, own registers, worst needed | 2.826 ns, **354 MHz** (`q_eff_r`) | 2.279 ns, **439 MHz** (`above_lim_r`, not changed) |
| Nangate45, own endpoints missing 400 MHz | 62 | 0 |
| `q_eff_r`, worst arrival | 2.801 ns | 1.620 ns |
| `mb_b_pix`, worst arrival | 2.725 ns | 2.195 ns |
| `ob_b_pix`, worst arrival, from the port | 1.460 ns | 1.357 ns |
| ASAP7, own registers, worst needed | 1.819 ns, **550 MHz** | 1.451 ns, **689 MHz** |
| ASAP7, `q_eff_r` / `mb_b_pix` / `ob_b_pix` (port), worst arrival | 1.822 / 1.665 / 1.053 ns | 1.112 / 1.402 / 0.866 ns |
| whole block, Nangate45, worst needed | 4.501 ns (`u_cfl`) | 2.831 ns (`u_itx/g_lvl.u_lvl`) |
| whole block, endpoints missing 400 MHz | 574 | 197, all in `u_itx/g_lvl.u_lvl` |
| logic, Nangate45 | 5.306 M NAND2-eq | 5.289 M NAND2-eq |
| ROM macros | 34 | 36: the two quantiser tables, 1024 x 15 bits each |
| flip-flops | 312,188 | 312,363 (+175) |

Lines read (Nangate45), before: "| (top) | 2.826 | 354 | 0 | 0 | 0 | 62 | 100199 | 129091 |", "| u_cfl | 4.501 | 222 |
0 | 10 | 18 | 19 | 68 | 16181 |", "| g_ws.u_ws | 3.233 | 309 | 0 | 0 | 0 | 138 | 216 | 1161 |", "| u_ip | 2.904 |
344 | 0 |
0 | 0 | 162 | 971 | 20789 |", "| u_itx/g_lvl.u_lvl | 2.831 | 353 | 0 | 0 | 0 | 193 | 1408 | 2642 |"; after: "| (top) |
2.279 | 439 | 0 | 0 | 0 | 0 | 88419 | 129140 |", "| u_cfl | 1.956 | 511 | 0 | 0 | 0 | 0 | 0 | 16218 |", "| g_ws.u_ws |
2.477 | 404 | 0 | 0 | 0 | 0 | 160 | 1196 |", "| u_ip | 2.423 | 413 | 0 | 0 | 0 | 0 | 3460 | 20863 |", "|
u_itx/g_lvl.u_lvl | 2.831 | 353 | 0 | 0 | 0 | 197 | 1408 | 2642 |". So inside `recon_top`, without the repair
step, the
blocks of sections 4, 5 and 7 are under 2.5 ns as well. ASAP7 (0.4 ns target), before: "| (top) |
1.819 | 550 | 0 | 0 | 0 | 0 | 0 | 129091 |" and "| u_cfl | 2.745 | 364 | 0 | 0 | 0 | 11 | 18 | 16181 |"; after: "|
(top) | 1.451 | 689 |
0 | 0 | 0 | 0 | 0 | 129140 |", and no endpoint of the block misses 500 MHz (worst "| u_itx/g_lvl.u_lvl | 1.752 |
571 |").

**The quantiser tables become memories.** With a register behind them, both tools take the two 768-entry tables
for ROMs: the chip flow makes two 1024 x 15-bit ROM macros of them (they were logic), Vivado two RAMB18. Their
address (the quantiser index after its two clamps) arrives at 1.39 ns in Nangate45. If a ROM macro is not wanted
there, the
tables can be kept as logic with an attribute; that was not tried.

**Traced before the change** (`~/logs/k183b/paths-rcb.txt`): `q_eff_r[14]` from `cur_par` (which block record the
stage reads) through the tables and the product, 2.801 ns; `mb_b_pix[42]` from `mk_q1[3][2]` (mask read data),
2.725 ns. `ob_b_pix` starts at the frame memory's read data, which is an input port of `recon_top`: the block run
sees it from the port only, and the 2.593 ns of the decoder run has no block-level counterpart. What can be said
is that the path from the port is 0.10 ns shorter than it was; whether the decoder's 13 endpoints are under
2.5 ns now is **not measured**.

**Seen, not changed: `u_itx/g_lvl.u_lvl`** (`itx_lvl`, the inverse transform's level unit) needs 2.831 ns in this
flow, 193 endpoints over 2.5 ns before and 197 after. It was not on this round's list and is now the worst block
inside `recon_top`.

**Bit-exactness.**

| check | what it shows | line read |
|---|---|---|
| every input of the OBMC blend, in C (`~/logs/k183b/lemma/ob2.c`) | all 2^31 (m, f, a): the old text against the registered early term and one product | "OB2 W=0: 2147483648 cases, 0 differ" |
| the masked sum before the shift, modulo 2^24 (`lemma/brute.c`) | m p0 + (64 - m) p1 against m (p0 - p1) + 64 p1 for every mask value 0..64 and every pair of 17-bit operands | "BRUTE W=0: ... masked blend sum 1116691496960 cases, 0 differ" |
| the registered difference and the rows (`lemma/mb4.c`) | the 18-bit register extended to 24 bits is p0 - p1 for every pair; the seven rows are m d for every m and every 18-bit d | "MB4 W=0: difference register 17179869184 cases, 0 differ; rows 33554432 cases, 0 differ" |
| the same three on wrong variants | each check can fail | "OB2 W=1: 2147483648 cases, 100663296 differ", "BRUTE W=1: ... masked blend sum 1116691496960 cases, 1116682977280 differ", "MB4 W=1: difference register 17179869184 cases, 4294967296 differ; rows 33554432 cases, 16777152 differ" |
| the registered quantisers: a simulation check in every suite of section 9 | no dequantisation clock saw the register differ from the expression | no `$fatal` in any run |
| the suites of section 9 on the head | pictures and block records | there |

The masked identity needs a mask value of at most 64 (the old text formed `64 - m` in 7 bits); the mask sources
(wedge tables, DIFFWTD's clip3(0, 64), the rounded averages of those) give no other. A proof with yosys on the
blends alone did not end for OBMC in 25 minutes and was stopped; the exhaustive checks replaced it.
`tools/equiv_rtl.sh` on `recon_top` was not tried: flattened it is the 2.6 million cells above.
The committed masked sum as one text against fdc1b33's (`lemma/mb3.c`): "MB3 W=0: 1116691496960 cases, 0 differ"
(wrong variant: "MB3 W=1: 1116691496960 cases, 549751619584 differ").

**Does the bench reach the changes?** Single-line faults; the quantiser check is taken out of each, so that the
pictures decide:

| fault | stream | result |
|---|---|---|
| `dc_q_r` loaded from `ac_q` | Argon test5644 (quantiser matrices on) | FAIL, "330 / 17880 pixels differ from dav1d" |
| `use_qm_r` held at 0 | test5644 | FAIL, "7171 / 17880 pixels differ from dav1d" |
| the registers loaded only in `R_ADD` (the previous transform block's values) | test5644 | FAIL, "11045 / 17880 pixels differ from dav1d" |
| the registers not loaded in `R_SETUP`, `R_RESID`, `R_DQ` | test5644 | passes: an intra block is predicted between `R_SETUP` and `R_RESID`, and the register loads then; this fault is harmless there by design, and the three clocks an inter block has are held by the simulation check |
| the masked difference reversed (`mb_a_d` = p1 - p0) | `inter_mask_8bit.ivf`, frames 0 to 3 | FAIL, "mismatches (y, x, rtl, model)" |
| the masked blend's `64 p1` as `32 p1` (on 185d569's form) | the same | FAIL, "inter_mask_8bit.ivf frame 3 plane 0: 64 / 98304 pixel mismatches" |
| OBMC's early term taken a stage early (from `ob_a_*`) | `inter_obmc_8bit.ivf`, frames 0 to 2 | FAIL, "cdef_dir: sample 4 = 258 over the bit depth" (an assertion downstream) |
| OBMC's rounding 31 for 32 in `ob_a3_e` | `inter_obmc_8bit.ivf`, all 8 frames | FAIL, "inter_obmc_8bit.ivf frame 3 plane 0: 3 / 98304 pixel mismatches" |
| the same | the same stream, frames 0 to 2 | **passes**: those frames do not show it |

The masked faults are caught in one 8 x 8 block of frame 3 only (64 pixels), and the same fault passes on Argon
test10046: the streams at hand reach the masked blend thinly. The OBMC rounding fault shows in 3 pixels of
frame 3 and in none of frames 0 to 2, so the three-frame OBMC run of section 9 says little about the blend's
arithmetic; the eight-frame run is the one that counts. The exhaustive checks above do not depend on the
streams; the registers' timing (which clock `mb_a_d` and `ob_a3_e` belong to) rests on these few blocks, on the
OBMC stream and on the inter-intra stream.

**Clocks.** None added: section 9's table (the OBMC, mask, inter-intra and Argon inter streams read the same
cycle counts before and after).

**FPGA** (out-of-context, xcu200, `recon_top` with everything inside it, `~/chip/k183b/ooc/recon_top-base`, `-r4`):

| | before | after |
|---|---:|---:|
| CLB LUTs | 164,510 | 164,785 |
| CLB registers | 37,265 | 37,482 |
| DSPs | 893 | 877 |
| RAMB36 / RAMB18 | 152 / 33 | 152 / 35 |

16 DSPs fewer; section 4's count for `cfl` alone is 8 of them, the rest was not attributed by instance. The two
RAMB18 are the
quantiser tables (`dc_q_r_reg`, `ac_q_r_reg` in `ram.rpt`). Warning kinds and counts are the same in both logs
(Synth 8-3332 x97, 8-4767 x2, Timing 38-242 x1; 8-3917, 8-3936, 8-6014, 8-7129, 8-7186 cut off at 100).

## 9. The branch as a whole: suites, clocks, lint

RTL head of `k60-clk2` = 9d9c10c (the commit after it adds this text). Before = fdc1b33. Logs: atium
`~/logs/k183b/<tag>-<suite>.log`, one line a suite in
`~/logs/k183b/<tag>-results.txt` (tags: `base`, `hb`, `rb`, `rb2`, `mb`, `iwb`, `g6b` before; `fin3`, `fin4`, `g6f` on the
head; the others on the commit named).

Every run below is "TESTS=1 PASS=1 FAIL=0" before and after, and the cycle count the bench prints is the same
number:

| run | what it is | cycles, before = after | after measured on |
|---|---|---:|---|
| `dec_top_small` (12 seeds) | generated intra frames against the model | 366,350 | head |
| natural_lf_only_8bit, frames 0, 1 | natural content, 8 bit | 138,514 | head |
| natural_lf_only_10bit, frame 0 | 10 bit | 71,569 | 185d569 less the blends |
| `dec_top` 256 x 160 (6 seeds) | larger generated frames | 273,653 | 185d569 less the blends |
| Argon test60 | CfL | 20,992 | head |
| Argon test7463 | CfL, quantiser matrices | 61,696 | 185d569 |
| Argon test6617 | | 133,376 | 185d569 less the blends |
| Argon test5644 | quantiser matrices | 20,224 | head |
| the 4K crop, frame 0 (1024 x 576) | real content: 171,977 clocks of intra prediction, 62,573 of dequantisation, CfL | 746,064 | head |
| `dec_host_gen` (4 seeds), `ld_cycles` | the whole decoder with the filters | 35,099 | head |
| `dec_host` inter2a + inter_obmc, `ld_cycles` | the whole decoder, inter | 87,483 | head |
| inter2a_8bit | translational inter | 98,691 | head |
| inter_obmc_8bit, 8 frames | OBMC | 881,415 | head (tag `fin4`) |
| inter_obmc_8bit, frames 0 to 2 | OBMC | 614,883 (not run before) | head |
| inter_mask_8bit, frames 0 to 3 | masks: one DIFFWTD block (frame 3), no wedge (`tools/mask_census.py`, K60-191) | 666,096 | head |
| inter_mask2_8bit, frames 0 to 3 | masks: none in these frames (its nine wedge blocks are in frames 5 and 7) | 650,406 | head |
| inter_ii_8bit, frames 0 to 3 | inter-intra: one block (frame 3; the other seven are in frames 4, 6 and 7) | 667,195 | head |
| inter_warp_8bit, 8 frames | local and global warp | 1,973,589 | head |
| Argon test10046, test10001, test10041 (17 frames) | Argon inter | 2,253,062 | 185d569 |
| `tile_syntax` on the three Argon inter streams (46 tiles) | block records against the model | 1,943,126 | 185d569 |
| `tile_syntax` on inter_warp_8bit (8 tiles) | the warp samples' sums | 1,020,752 | 185d569 |
| `cfl`, `ipred`, `warp_setup` unit benches | sections 4, 5, 7 | the lines there | 185d569 |

"185d569 less the blends" is the working tree those suites ran on: every change of this branch except the two
blends of section 8, which these intra streams do not reach. After 185d569 only `rtl/recon_top.sv` changed (the
blends), which the syntax bench and the unit benches do not contain.

**Not run**: the nightly (`tools/nightly.sh`) and the gate rung on this branch; the full Argon suite on the
card; any suite at 4:2:2 or 4:4:4 beyond what the unit benches of `cfl` and `ipred` generate.

**Lint.** `tools/lint_all.sh` (Verilator, every warning kind, the two configurations): 44 PINCONNECTEMPTY, 193
UNUSEDPARAM and 187 / 170 UNUSEDSIGNAL before; the same counts on the head, and the two lists do not differ in any
line (compared with line numbers removed). On the way three new UNUSEDSIGNAL warnings appeared
and were removed (f4bb8e2: an unused bit of `aw_e_r` in `ipred`, 54 unused bits of a function variable in
`warp_setup`; 9d9c10c: the unused low bits of the OBMC sum).

**Vivado warnings**: the same kinds and counts before and after in each block's out-of-context log, as each
section lists.
