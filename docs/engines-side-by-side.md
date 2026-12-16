# Tile engines a superblock row ahead: the store they need (design note, K60-176)

Status 2026-12-16: measured as a what-if and sized from the streams; no RTL of the real store yet. The what-if
(branch `k60-sbs`, `-DSBS_WHATIF`) is simulation only: it makes the existing event queue 2,048 deep and gives every
engine 1,024 positional coefficient slots, 22 Mbit an engine.

## 1. Why

Reconstruction takes the tile columns in raster order per superblock row. An engine may run 32 events and 8
coefficient slots ahead of it (`rec_fifo`), so it decodes its part of a row and then waits for the other three: the
engines take turns, and a heavy frame costs about the sum of their clocks (docs/entropy-floor.md, D). On the frames
that set the chip clock 4K60 needs, reconstruction then sits with nothing offered.

Measured, 4thTTlsnjFo frame 1 (the clip's worst frame), whole decoder in card form, picture identical in both
(`whatif-k176-f1-base.log`, `whatif-k176-f1-deep.log` in atium `~/openav1-wt-sbs/logs`, both `TESTS=1 PASS=1 FAIL=0`):

| | as built (32 / 8) | a row ahead (2,048 / 1,024) |
|---|---:|---:|
| clocks to the last tile done | 12,830,724 | 8,227,972 (-35.9 %) |
| reconstruction has nothing offered (`W_nothing_offered`) | 6,207,287 | 39,193 |
| transform FSM idle (`R_IDLE`) | 5,701,928 | 1,099,176 |
| dequant (`R_DQ`) | 2,600,377 | 2,600,377 |
| inverse transform (`R_ITX_W`) | 1,708,726 | 1,708,726 |

The card decodes the same frame on the same RTL in 12,887,870 clocks (u200-bcc90-b75c15e), so the base run is the
card's frame to 0.4 %. With the engines ahead, reconstruction works 87 % of the frame and dequant, one scan position
a clock, is its largest state (31.6 %).

## 2. What a tile row holds

`tools/row_census.py` (the syntax model, every frame): six 4K clips, 1,528 frames, 207,808 tile rows of 64 lines.

| a tile row holds | largest of any clip | 99.9 % row, by clip |
|---|---:|---:|
| events (block + transform records) | 2,944 (481 + 2,463) | 1,333 to 2,030 |
| block records | 481 | |
| transform blocks with coefficients | 1,543 | 717 to 1,007 |
| scan positions (eob sum) | 33,408 | 10,878 to 26,832 |
| non-zero coefficients | 17,962 | 4,404 to 10,544 |

A store of 16,384 non-zero coefficients holds every row whole on five clips and 99.99 % of the rows of the sixth;
8,192 holds 99.76 to 100 %. Half the rows of the four light clips hold 60 events and no coefficient. These are six
clips; what a level allows is far more (every position of every block non-zero), so the store is sized for the
content and an engine whose store is full waits, as it does today at 8 slots: slower on such a row, never wrong.

## 3. The store

Per engine, three first-in first-out memories written by the syntax side and read by reconstruction, in place of
`coef_rd`'s positional slots and in front of the 32-entry `rec_fifo`, which stays as the window reconstruction scans
(early block take, the superblock start clear):

| memory | entry | depth | bits |
|---|---|---:|---:|
| events: kind + transform record (with the block's non-zero count in place of the slot number) | about 67 bit | 4,096 | 274 k |
| block records (`blk_rec_t`) | 1,454 bit | 512 | 744 k |
| non-zero coefficients: position in the block, value | 10 + 21 bit | 16,384 | 508 k |

About 1.5 Mbit an engine, 6 Mbit for four, against 48 Mbit of engine memory today (K60-39); the 8 positional slots
(172 kbit an engine) and their non-zero bitmap go. The block records are half of it: docs/block-record.md's union of
the exclusive fields is the way to shrink that memory, as its own step.

What makes this fit the RTL as it is:

- **The syntax side already produces the compact form.** `coef_rd`'s sign pass visits the non-zero coefficients in
  scan order and stores one a clock with its position (K60-195). The store's write becomes a push.
- **Dequant then visits non-zeros only.** `itx2d` clears its coefficient array per block (`coef_clr` in `R_RESID`),
  so reconstruction pops a block's entries, dequantises each and writes it at its position: `R_DQ` = non-zero + 2
  clocks where it is eob + 2. Frame 1: 2,495,905 scan positions, 762,945 non-zero, so 2,600,377 to about 867,000
  clocks (a model until built). The scan-index lookup in `recon_top` is no longer needed. This is K60-199, folded in.
- **Order.** Transform records are consumed in the order they were pushed, so one read pointer serves the
  coefficient memory; a block's entries are freed as they are popped.
- **Flow control.** A transform block starts its coefficients only when the coefficient memory has room for the
  block's largest possible count (1,024, or 512), so a push never has to stall in the middle of the sign pass; events
  and block records are accepted while their memories have room.

Open points:

- A palette block holds its engine until reconstruction has taken it (the colour map lives in the syntax stage,
  `pal_hold`): it ends the run-ahead. Camera content hardly uses palette; screen content does and needs a colour-map
  memory of its own to gain anything.
- How deep the gain needs the store to be: the sweep of section 4.
- The chip clock of the paths that change (`coef_rd` store, `recon_top` dequant) is checked per module before merge.

## 4. Depth sweep

(results to be added: 4thTTlsnjFo frame 1 at 32 / 64 / 128 / 256 slots with a queue of 128 / 256 / 512 / 1,024.)
