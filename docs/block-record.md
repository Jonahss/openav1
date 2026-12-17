# The block record `blk_rec_t`: where its bits go, and a union of the exclusive fields (design note, K60-146)

Status: **built** (5e4978b, 2026-12-02, "syn_pkg: the block record's four exclusive field groups in one 408-bit
shared space, 1,454 -> 638 bits"). `$bits(blk_rec_t)` is **638** at `MIW` = 13: the palette colours, the chroma unit
motion, the OBMC neighbours and the warp sums are the views of one packed union `rec_sh_t` (`blk_rec_t.sh`,
`syn_pkg.sv`). Read on 2026-12-17 in the chip flow's memory lists: the event window's `blk_q` is 32 x 638
(`rec_fifo`), the deep store's block memory 512 x 638 = 326,656 bits an engine (`ev_store` `u_br`, K60-202).

The rest of this note is the design note as written on 2026-12-01 (Ossipago run 18, worker A), before the union:
its counts, its 1,454 and its line numbers (branch `sf-swA`, base `5237f04`) describe the record as it was then
and are the reasoning for the change, not the present state.

## What the record is and what it costs

One record per block, written by the syntax engine (`blk_syntax`) when the block's syntax is complete, carried through
the engine's event queue (`rec_fifo`) and the engine arbiter (`tile_engines`) to reconstruction (`recon_top`) and to the
frame-state writer (`frame_state_w`). Before the union `$bits(blk_rec_t)` was 1,454 at `MIW` = 13 (`syn_pkg.sv:146-208`
of that base); it is 638 now.

Copies of it on the standing image `u200-k4bx80-3a22c6e` (TE 4), as read on 2026-12-01:

| copy | where | storage | count (as read) | source |
|---|---|---|---|---|
| `blk_rec` (output register) | `blk_syntax.sv:814`, `:1586-1601`, per engine | flip-flops | 1,453 FF and 951 LUT cells named `blk_rec` in engine 0 | routed `cells.tsv` of the image (`~/fork/footprint/k4bx80/`), grouped by name stem (`~/fork/swarm/A/lutstem.py`, `e0stems.txt`) |
| `blk_q` (queue) | `rec_fifo.sv:63`, per engine | LUT RAM, 32 deep | synthesis: `32 x 1454 \| RAM32M16 x 208` per engine; routed: 964 LUT RAM per `u_q` | `sys_host_0_synth_1/runme.log:9500` (Distributed RAM Final Mapping Report); `docs/footprint.md` census rows `g_e[*].u_q` |
| `b` (block FSM's block) | `recon_top.sv:199` | flip-flops | 1,111 FF named `b` | `cells.tsv`, stems of `u_rc` |
| `bq[0..1]` (by block parity) | `recon_top.sv:204` | flip-flops | 742 FF named `bq` (two copies; fewer than 2 x 1,454, so Vivado kept only the fields read through `bq` / `bt`; not broken down by field) | same |
| `e_blk_rec`, `h_blk`, `h_nb_blk` (TE-way choices) | `tile_engines.sv:116`, `:128`, `:135`, `:281`, `:286`, `:311` | LUTs | in `tile_engines` own logic (1,812 LUT in the census; not separable by name: the record mux nets are absorbed into the registers they feed) | `docs/footprint.md` |

`docs/footprint.md` (ranked reductions, item 2) gives 1,808 LUTs for `blk_q`; re-read on 2026-12-01 the image's
synthesis report gives 208 RAM32M16 (8 LUT sites each: 1,664) a queue and the routed census 964 LUT RAM a queue (the
head port's unused bits trimmed: only `frame_state_w` reads `ev_blk`). The source of 1,808 was not found.

## The fields

Bit positions are of the packed struct, MSB first (`syn_pkg.sv:146-208`, the order of `BLK_FIELDS` in
`tb/test_tile_syntax.py:34-43`):

| field | bits | position | set for |
|---|---|---|---|
| `r`, `c` | 13 + 13 | [1453:1428] | every block |
| `bsize`, `skip`, `seg`, `lossless`, `has_chroma` | 5, 1, 3, 1, 1 | [1427:1417] | every block |
| `ymode`, `uvmode` | 5, 4 | [1416:1408] | every block |
| `angle_y`, `angle_uv`, `cfl_u`, `cfl_v`, `use_fi`, `fi_mode` | 3, 3, 6, 6, 1, 3 | [1407:1386] | intra blocks |
| `txsz`, `qidx`, `delta_lf` | 5, 8, 28 | [1385:1345] | every block |
| `cdef_valid`, `cdef_idx`, `cdef_units` | 1, 3, 4 | [1344:1337] | first block of a 64x64 with CDEF read |
| `pal_y`, `pal_uv` | 4, 4 | [1336:1329] | palette sizes (0: none) |
| **`col_y`, `col_u`, `col_v`** | **96 x 3 = 288** | [1328:1041] | **palette blocks only** |
| `is_inter`, `intrabc`, `mv_row`, `mv_col` | 1, 1, 18, 18 | [1040:1003] | inter / block copy |
| `skip_mode`, `ref0`, `ref1`, `mv1_row`, `mv1_col` | 1, 4, 4, 18, 18 | [1002:958] | inter |
| `motion_mode`, `compound_type`, `interintra`, `interintra_mode`, `wedge_interintra`, `wedge_index`, `wedge_sign`, `mask_type`, `comp_group_idx`, `compound_idx`, `interp0`, `interp1` | 2, 3, 1, 2, 1, 4, 1, 1, 1, 1, 2, 2 | [957:937] | inter |
| `cmv_intra` | 1 | [936] | chroma of a sub-8x8 luma block |
| **`cmv`** | **304** (4 units x 76) | [935:632] | **inter, not block copy, 4 wide with ssx or 4 high with ssy, not someUseIntra** |
| **`obmc`** | **408** (8 entries x 51) | [631:224] | **`motion_mode` == OBMC** |
| **`ls`** | **224** (7 x 32) | [223:0] | **`motion_mode` == LOCALWARP** |

## Which fields exclude each other (by the spec)

- Palette colours (`col_y/u/v`): a palette is read only for an intra block that is not block copy (5.11.46
  palette_mode_info is reached from intra_frame_mode_info / intra_block_mode_info only, and not with use_intrabc).
- `cmv`: an inter block that is not block copy (`blk_syntax.sv` S_RBC0, the condition into S_CMV:
  `is_inter_b && !use_ibc && hc && ((bw4 == 1 && ssx) || (bh4 == 1 && ssy))`), so a block 4 samples wide or high.
- `obmc` and `ls`: `motion_mode` OBMC and LOCALWARP; read_motion_mode (5.11.27) allows either only when
  Min(Block_Width, Block_Height) >= 8, so never together with `cmv`; one `motion_mode` value, so never together.
- So at most one of the four is non-zero in any record. One shared space of max(288, 304, 408, 224) = 408 bits instead
  of 1,224 makes the record 1,454 - 1,224 + 408 = 638 bits; the selector is already in the record (`pal_y | pal_uv`,
  the `cmv` condition from `bsize` / `is_inter` / `intrabc` / `cmv_intra`, `motion_mode`).

Smaller exclusions exist (intra-only `angle_*`, `cfl_*`, `use_fi`, `fi_mode`: 22 bits; the inter-only mode bits:
about 70) but are not worth a second selector.

## Every writer and reader, and what each would change

Writers:

- `blk_syntax.sv:1586-1601` (S_RBC): writes every field; `:1592-1594` zero `cmv` / `obmc` / `ls` when not in use
  (`syn_pkg.sv:193-206`: "zero otherwise"). A union writes one of the four (or zero) into the shared space by the same
  conditions. The zeroing muxes become one 4-way choice of 408 bits.
- `blk_syntax.sv:814`: `blk_rec <= '0` at reset (unchanged).

Carriers (no field knowledge; only `BW = $bits(blk_rec_t)` changes):

- `rec_fifo.sv:62-63`, `:88`, `:132`, `:136`: the queue is 32 x BW of LUT RAM with two read ports (`ev_blk` at the head,
  `nb_blk` at the look-ahead). 638 instead of 1,454 bits.
- `tile_engines.sv:116`, `:128`, `:135`, `:281`, `:286`, `:311`: the TE-way choices of `ev_blk` / `nb_blk` / `blk_rec`.
- `dec_top.sv:294-295`, `:520`: wires.

Readers that would change:

- `recon_top.sv:884` (B_MC_UNIT): `u = b.cmv[76 * k +: 76]`, used only when `mc_cmv` (`:857`: plane > 0, the 4-wide /
  4-high condition, `!b.cmv_intra && !b.intrabc`). Reads the union at the same offsets.
- `recon_top.sv:1117` (B_MC_OB): `e = b.obmc[51 * (...) +: 51]`; B_MC_OB is entered only from `:1099` with
  `b.motion_mode == 2'd1 && !b.intrabc` (and `:1093`, inside an OBMC pass). Reads the union; `e[0]` (valid) keeps its
  meaning since only an OBMC record reaches it.
- `recon_top.sv:1192-1193`: `warp_setup` takes `b.ls` on every block; `ws_mode` (`:826`) is 0 (LOCALWARP) only for
  `wl == 0 && b.motion_mode == 2'd2`. To check before building: that `warp_setup` in its other mode never looks at the
  `ls_*` inputs (with a union they carry palette / cmv / obmc bits of other blocks instead of zeros).
- `recon_top.sv:1467`: `pal_cols` from `bt.col_y/u/v`, used at `:1856` for palette pixels (`is_pal`, `:1460`). Note
  these are read through `bt` = `bq[tx_par]` (`:213`), the transform side's copy: with a union, `bq[0..1]` must keep the
  shared space (today Vivado keeps only the palette colours there), so the `bq` copies grow from 288 to 408 bits of
  that space (which of today's 742 `bq` flip-flops are palette colours was not read) while `b` shrinks by 816.
- `frame_state_w.sv:96`, `:99-110`, `:127-129` (via `ev_blk`): reads `r`, `c`, `bsize`, `seg`, `is_inter`, `intrabc`,
  `ref0/1`, `mv*`: none of the four fields; unaffected beyond the struct.

Test benches and models that pack or unpack the record (every one changes with the layout):

- `tb/test_tile_syntax.py:34-43` (`BLK_FIELDS`, shared as `TT.BLK_FIELDS`), `:51-87` (`pack_cmv`, `pack_ls`,
  `pack_obmc`), `:531`, `:570`, `:577-604` (the record compare: model values packed field by field, absent fields as 0),
  `:639-640`.
- `tb/test_dec_top.py:177`, `:191`; `tb/test_dec_inter.py:75`, `:163`; `tb/test_dec_host_inter.py:162` (ILA struct
  map for the twin: `u_dec/ev_blk`).
- `tb/tile_model.py:652`, `:676` (the model's record: `cmv`, `obmc`, `ls`), `:1340`, `:2354`, `:2390` (their producers):
  the model can stay field-wise if the bench packs the union.
- The gate-level replay compares records only through these benches' recordings (no separate packer found by grep of
  `tb/`, `tools/`, `bin/` for `BLK_FIELDS` / `blk_rec`).

## Measured now / to measure

Measured (above): per engine 1,453 FF + 951 LUT cells in `blk_rec`, 32 x 1,454 LUT RAM in `blk_q` (208 RAM32M16
synthesised, 964 LUT RAM routed); in recon_top `b` 1,111 FF and `bq` 742 FF. Not measured: what the union saves. The
before / after belongs to the change itself: OOC of `blk_syntax`, `rec_fifo` (DEPTH 32) and `recon_top` at the card's
parameters, and the suites `tile_syntax_plain`, `tile_syntax_screen`, `tile_syntax_inter`, `dec_host_inter`
(`inter_obmc_8bit.ivf`), `dec_inter_argon`, `dec_host_inter_argon` and one TE > 1 suite (`dec_host_census15`), with
the benches above moved to the new layout in the same commit.
