# Near-critical paths across the U200 images (K60-163, 2026-12-03)

Every decoder-clock endpoint (path groups o0 = clk, o1 = clk2x) within 0.1 ns of failing, or failing, at each image's
own clock, from the routed checkpoints opened read-only: `tools/timing/near_crit.tcl <dcp> <out> 0.10`, grouped by
`tools/timing/nc_families.py` (start register -> destination module / cell type / pin, engine, plane, UltraRAM and bit
indices stripped). Files: atium `~/fork/run22/cen/*.txt`, `~/fork/run22/families.tsv`.

| image | clock | endpoints < 0.1 ns | failing |
|---|---|---|---|
| u200-k4b480-5e4978b | 80 | 1 | 0 |
| u200-k4b490-5e4978b | 90 | 3 | 0 |
| u200-k4b580-2fdcb8e | 80 | 0 | 0 |
| u200-k4b590-2fdcb8e | 90 | 127 | 39 |
| u200-k4b590q-2fdcb8e (post-route repair of k4b590) | 90 | 80 | 0 |
| u200-k4bx80-3a22c6e | 80 | 17 | 0 |
| u200-sfp90-a2b2789 (floorplan) | 90 | 34 | 0 |
| u200-sfp100-a2b2789 (floorplan) | 100 | 789 | 329 |

Repeat offenders. "builds" counts k4b590q with k4b590; slack range over all endpoints of the family; fo = fan-out of
the net leaving the start register / the largest on the path.

| builds / images | endpoints | slack (ns) | levels | fo | start -> destination | fixed by |
|---|---|---|---|---|---|---|
| 5 / 6 | 54 | 0.005 .. 0.100 | 1 | 66-144 | fb2 `rq_addr` -> UltraRAM ADDR_A (ADDR_B: 3 / 3) | per-group request copies, then the per-group port register |
| 2 / 3 | 345 (7 families) | -0.171 .. 0.099 | 20-24 | 175 | `u_blk/rf0` -> `u_mvs` weight / st_row0 / st_col0 / st_row1 CE | not fixed: ent_q -> candidate -> 8-way hit -> CE in one state (M_PROC); needs a cycle or a restructure |
| 2 / 3 | 115 (+60 from kind_q, sfp100 only) | -0.151 .. 0.099 | 35 | 115-163 | `u_q/rd` (rec_fifo) -> nb_idx / nb_sbi | rec_fifo one-hot scan (17 levels OOC) |
| 2 / 3 | 41 | -0.130 .. 0.096 | 18-23 | 56 / 240 | `u_blk/p_txsz` -> `u_cdf` address / fwd_next (K60-5) | not fixed: the coefficient context into the CDF address |
| 3 / 4 | 27 (5 families) | -0.066 .. 0.099 | 18-25 | 24 / 156 | `eng_mask_r` -> `u_cdf` address, fwd_next, fwd_v, lossless; u_rc above_lim | per-engine registered column copies |
| 2 / 3 | 6 | 0.014 .. 0.071 | 0 | 117-296 | `sys_i/pg` phase -> per-UltraRAM ph1 (fb0 u_l banks, fb2) | per-URAM phase from the group pair |
| 2 / 3 | 14 | 0.012 .. 0.096 | 30-35 | 6 / 73 | `g_ws` det -> dfac (warp setup) | not fixed |
| 2 / 2 | 6 | -0.177 .. 0.095 | 11 | 124 | `u_rc/t_reg[plane]` -> `u_pal/pm_idx` (three module crossings) | not fixed |
| 2 / 2 | 2 | -0.055 .. 0.090 | 13-14 | 161-194 | `u_ts/cur` -> `u_rs/wx_r` | rc_col registered from cur's next value |
| 2 / 2 | 19 | -0.033 .. 0.090 | 0 | 22-392 | `u_feed/i_row` -> fc_rstore block RAM address (floorplanned builds only) | not fixed |
| 1 / 2 | 40 | -0.484 .. 0.078 | 21-26 | 55 / 363 | `u_rc/cur_par` -> fb0 bank wq_addr / rq_addr (k4b590 only; the -0.484 of that image) | not fixed (recon_top / ipred) |
| 1 / 2 | 53 | -0.074 .. 0.099 | 0 | 144 | fb2 `wq_d` -> DIN_A / DIN_B (one net, 10.06 ns of wire) | per-group request copies |
