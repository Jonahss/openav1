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
| u200-sfq80-9b791f3 (fixes of sf-paths3) | 80 | 12 | 0 |
| u200-sfq90-9b791f3 (fixes of sf-paths3) | 90 | 1 | 0 |
| u200-k4r290-574fe11 (two read channels) | 90 | 13 | 0 (its misses were in the bridge's clocks, outside o0 / o1) |
| u200-k4r290q-574fe11 (post-route repair) | 90 | 12 | 0 |

Repeat offenders. "builds" counts k4b590q with k4b590; slack range over all endpoints of the family; fo = fan-out of
the net leaving the start register / the largest on the path.

| builds / images | endpoints | slack (ns) | levels | fo | start -> destination | fixed by |
|---|---|---|---|---|---|---|
| 5 / 6 | 54 | 0.005 .. 0.100 | 1 | 66-144 | fb2 `rq_addr` -> UltraRAM ADDR_A (ADDR_B: 3 / 3) | per-group request copies, then the per-group port register |
| 2 / 3 | 345 (7 families) | -0.171 .. 0.099 | 20-24 | 175 | `u_blk/rf0` -> `u_mvs` weight / st_row0 / st_col0 / st_row1 CE | sf-paths4 47bdf78: refs / compound / header bits registered at start (the in-module CE path stays 22 levels OOC; the inter-module rf0 / ih_w wire goes); not yet in an image |
| 2 / 3 | 115 (+60 from kind_q, sfp100 only) | -0.151 .. 0.099 | 35 | 115-163 | `u_q/rd` (rec_fifo) -> nb_idx / nb_sbi | rec_fifo one-hot scan (17 levels OOC) |
| 2 / 3 | 41 | -0.130 .. 0.096 | 18-23 | 56 / 240 | `u_blk/p_txsz` -> `u_cdf` address / fwd_next (K60-5) | sf-paths4 6e56fd2: txSz and bwl / hlog / tx_sz_ctx / eob_ms registered at start_a; not yet in an image |
| 3 / 4 | 27 (5 families) | -0.066 .. 0.099 | 18-25 | 24 / 156 | `eng_mask_r` -> `u_cdf` address, fwd_next, fwd_v, lossless; u_rc above_lim | per-engine registered column copies |
| 2 / 3 | 6 | 0.014 .. 0.071 | 0 | 117-296 | `sys_i/pg` phase -> per-UltraRAM ph1 (fb0 u_l banks, fb2) | per-URAM phase from the group pair |
| 2 / 3 | 14 | 0.012 .. 0.096 | 30-35 | 6 / 73 | `g_ws` det -> dfac (warp setup) | not fixed |
| 2 / 2 | 6 | -0.177 .. 0.095 | 11 | 124 | `u_rc/t_reg[plane]` -> `u_pal/pm_idx` (three module crossings) | not fixed |
| 2 / 2 | 2 | -0.055 .. 0.090 | 13-14 | 161-194 | `u_ts/cur` -> `u_rs/wx_r` | rc_col registered from cur's next value |
| 2 / 2 | 19 | -0.033 .. 0.090 | 0 | 22-392 | `u_feed/i_row` -> fc_rstore block RAM address (floorplanned builds only) | not fixed |
| 1 / 2 | 40 | -0.484 .. 0.078 | 21-26 | 55 / 363 | `u_rc/cur_par` -> fb0 bank wq_addr / rq_addr (k4b590 only; the -0.484 of that image) | not fixed (recon_top / ipred) |
| 1 / 2 | 53 | -0.074 .. 0.099 | 0 | 144 | fb2 `wq_d` -> DIN_A / DIN_B (one net, 10.06 ns of wire) | per-group request copies |

## The fixes in an image (u200-sfq80 / sfq90-9b791f3, 2026-12-03)

Both images of sf-paths3 (20ea85b, 40a9221, cfe9460, 9462e55, cf555bf on next 2fdcb8e) met timing: builds.log
`u200-sfq80-9b791f3 ... WNS 0.002 TNS 0.000 failing 0 WHS 0.010 WPWS 0.000 MET` and `u200-sfq90-9b791f3 ... WNS 0.001
TNS 0.000 failing 0 WHS 0.007 WPWS 0.000 MET`, decoder `FBX 12 FBY 12 FRAME_WIN 5 fb2 3 SB128 1 TE 4 REF_RING 16 HW8 0`.
The same configuration without the fixes: `u200-k4b580-2fdcb8e WNS 0.015 MET` and `u200-k4b590-2fdcb8e WNS -0.484
NOT-MET` (39 failing; met only after the post-route repair k4b590q, WNS 0.002).

Endpoints within 0.1 ns, same census (`~/fork/run22/cen/sfq*.txt`): sfq90 one, `u_rc/cur_par -> fb0 g_grp[1].wq_addr_g`
(0.079 ns, 22 levels: the k4b590-only recon_top family, not fixed here); sfq80 twelve, all one new family `u_ts/cur ->
u_fsw q_reg[4][*] CE` (0.034 .. 0.086 ns, 21 levels, fan-out 51 / 127: the engine select into frame_state_w's queue
write). None of the families fixed on sf-paths3 is within 0.1 ns in either image. That is one placement at each clock
and says nothing about a margin beyond 0.1 ns.

Utilisation, sfq90 against k4b590q (`impl_util.rpt`, hierarchy from `report_utilization -hierarchical_depth 12` on the
routed checkpoints, `~/fork/run22/cen/*.hier.rpt`): LUT 671,841 -> 663,920, FF 288,191 -> 292,293, CLB 122,293 ->
118,804, DSP 2,183 -> 2,347. By block: fb0 7,540 -> 4,877 LUT (FF 1,738 -> 4,432), fb2 6,455 -> 4,537 (FF 449 ->
2,194), u_ts 170,835 -> 169,727. The 164 DSPs more are all in reconstruction's motion compensation (u_mc and u_lb/u_mc,
303 -> 385 each), which no commit here touches: Vivado's own mapping of unchanged RTL.

The two read-channel images k4r290 / k4r290q (574fe11, without these fixes) show `u_q/rd -> nb_idx` (0.057 ..
0.086), fb2 `wq_d -> DIN` (0.017 .. 0.100) and one more family, `hdr_w -> u_fc hdr_reg[bit_depth]` (0 levels,
fan-out 221; three images in all, worst -0.067), the frame header's register in dec_host into the filter chain's copy:
a header value written before the frame, not fixed here.
