# Chip clock: the three long paths (K60-183)

docs/chip-figures.md found that the decoder RTL closes at 143 MHz in Nangate45 (208 MHz in ASAP7) where 4K60 needs
300-320 MHz, and that only 199 of about 1.5 million endpoints miss 300 MHz, in three blocks: palette syntax, the
CDEF direction search, and block syntax. This file records what each long path was, what replaced it, and what was
measured before and after. The bar for each block is 330 MHz in Nangate45 before layout (3.03 ns).

| block | Nangate45 before | Nangate45 after | ASAP7 before | ASAP7 after | clocks added |
|---|---:|---:|---:|---:|---:|
| palette syntax (`pal_syntax`) | 5.803 ns, 172 MHz | 2.067 ns, 484 MHz | 4.231 ns, 236 MHz | 1.316 ns, 760 MHz | 0 |

(Block-level figures, see "How it was measured". The palette path inside a whole tile engine, the way the decoder
run saw it: 7.019 ns, 142 MHz before; 2.203 ns, 454 MHz after.)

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

### Seen on the way, not changed

`pal_syntax`'s two colour-index maps (`cmap_y`, `cmap_uv`, 4096 x 3 bits each) are **24,576 flip-flops with read
multiplexers** in the chip netlist, 95 % of the block's flip-flops and most of its 283 k NAND2-equivalents, four
times over for four tile engines. The read is registered, but one register sits behind a multiplexer of the two
arrays (`pm_idx <= pm_plane ? cmap_uv[..] : cmap_y[..]`), so yosys does not see a synchronous read and
`chip_mems` lists both arrays as `flops-async`. A register per array and the multiplexer after them would make them
two SRAM macros. That is chip-figures.md's to-do item 4 (asynchronous arrays), not a timing path, and it is not
done here.
