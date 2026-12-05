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
