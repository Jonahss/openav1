# Reconstruction-stage what-if over whole clips (K60-136)

Measurement for K60-132 / K60-136: which design of the reconstruction stage (inverse transform `rtl/itx2d.sv` +
`rtl/itx_lvl.sv`, intra predictor `rtl/ipred.sv`, FSM `rtl/recon_top.sv`) saves the most clocks, ranked over every
frame of the five 4K clips, not one frame. Today's design = the standing image u200-k4rb80-3bc7c9a.

## Method

1. **Per-block census.** `tools/tx_census.py blocks <clip.ivf> <prefix>` walks the syntax model (`tb/tile_model.py`)
   over every frame and writes one record per transform block in the order the reconstruction FSM takes them: size,
   kind (intra / inter / intrabc), residual flag, transform type, exact eob, the rows / columns of the coefficient
   matrix that scan positions 0..eob-1 touch, the ipred mode the RTL runs, CfL / palette / filter-intra flags,
   prediction angle, have-above / have-left, intra filter type, above_px / left_px, plus enable_intra_edge_filter
   per frame. Five clips, 1,267 frames, 18,201,920 transform blocks (= the card's R_SETUP on every frame), 52-61 min a clip
   at width 1 (ramq `sf-rw15-<clip>`, rc=0 for all five). Data on atium: `~/fork/run15/<clip>.{bin,jsonl}`.
2. **Cost rule per state, read from the RTL** (written out in the docstring of `tools/recon_whatif.py`). The rules
   that matter most:
   - `R_EDGE` = (w+h)/4 + (w+h) + 4 (above row 4 a clock, left column + corner 1 a clock, 3 clocks of drain).
   - `R_IP_W` = 6 + setup + w*h/4; setup = DC edge sum ceil(n/8)+1, or for a directional mode with the edge filter
     on and an angle other than 90/180: corner 1, + 1, per side numPx clocks if its strength > 0 (else 1),
     upsampling up_n+1 (above) / up_n+2 (left) or 1 each; filter intra adds w*h/8.
   - `R_ITX_W` = itx2d + 2. itx2d = 1 + row pass + column pass; a stream pass (identity, ADST4, WHT) is count + 5,
     an engine pass is ceil(real/g)*(2+L) + 2*real + ceil((count-real)/g) + (count-real), g = 64/N,
     L = DCT4..64 3/5/7/9/11, ADST8 6, ADST16 8. This formula gives all 120 (size, row class, column class)
     combinations of run 14's `test_itx2d` logs (seeds 14 + 15) exactly, with no remainder.
   - `R_DQ` = eob + 2, `R_ADD` = w*h/4, the `_LAST*` / `R_ITX_START` / `R_SETUP` / `R_RESID` states 1 each,
     `R_FIN` = h/4, CfL `R_CFL_L` = (h<<ssy)(w<<ssx)+1, `R_CFL_D` = w*h+1, `R_CFL_D2` = 1, `R_CFL_W` = 2*w*h+3,
     palette `R_PAL` = w*h, `R_PAL_LAST` = 1.
   - `R_MIW`: the mode-info writer (`rtl/mi_store.sv`) writes the previous transform block's area one 4x4 unit a
     clock, starting the clock after that block left `R_MIW`; this block waits max(1, A_prev - W - g + 1) clocks,
     W = its own clocks from `R_SETUP` to `R_FIN`, g = its idle clocks beyond the one every block spends in `R_IDLE`.
   - `R_IDLE` is not modelled (the stage waits for a block record, an inter block's prediction, MC drain): the
     card's clocks are carried through unchanged.
3. **Baseline check (the gate):** `recon_whatif.py check` compares every state with the card's counters
   (`~/measure4k/recon_<clip>_u200-k4rb80-3bc7c9a.csv`) frame by frame.
4. **R_MIW in the what-if.** The idle gap g of each block is not known (the card counts frames, not blocks), so
   the recurrence is run with g = 0, which can only over-count. The excess over the card on today's design is, per
   frame, the overlap of idle clocks with writer clocks; the what-if subtracts that measured overlap from every
   candidate's recurrence (at least one clock a block). This makes today's `R_MIW` equal the card by construction,
   and it is an **estimate** for candidates: a candidate that shortens W can only overlap more idle, so the
   estimate leans towards too many `R_MIW` clocks (the savings it reports are, on this count, low rather than high).
5. **Candidates** are JSON files in `tools/recon_candidates/` (rule names in the docstring); `recon_whatif.py
   whatif` evaluates each per frame and prints the tables below.

Regenerate (atium, `~/openav1-wt-simfork`, through ramq, ~1 h a clip for the census, 3 min for the rest):

    python3 tools/tx_census.py blocks ~/measure4k/<clip>.ivf ~/fork/run15/<clip>          # per clip, width 1
    python3 tools/recon_whatif.py check  ~/fork/run15/<clip>... --recon-csv-dir ~/measure4k
    python3 tools/recon_whatif.py whatif ~/fork/run15/<clip>... --recon-csv-dir ~/measure4k --cand-dir tools/recon_candidates

## Findings

Figures are read from the tables below ("Baseline check", the what-if tables). Ratio = candidate / today's modelled
stage clocks (every R_ state but R_IDLE, R_MIW included); key = the 9 key frames, other = the 1,258 others.

1. **Every state but R_MIW reproduces the card exactly.** On all 1,267 frames of all five clips, the modelled clocks
   of SETUP, RESID, PAL, PAL_LAST, EDGE, IP_START, IP_W, CFL_L, CFL_D, CFL_D2, CFL_START, CFL_W, DQ, DQ_LAST,
   DQ_LAST2, ITX_START, ITX_W, ADD, ADD_LAST..ADD_LAST4 and FIN equal the card's counters (check output, per clip:
   "equal to the card on every frame: ..."). Run 14's fitted prediction overhead is replaced by a rule: IP_W is no
   longer an estimate, and the itx2d formula has no remainder on 120 combinations.
2. **R_MIW is the one state the model cannot pin per frame, and it is why the sum misses 3 % on four clips.** The
   no-gap recurrence gives 110.3 % (4thTT), 114.9 % (SwSs), 115.7 % (G6), 115.5 % (UEQ), 115.5 % (aKV) of the card's
   R_MIW, and the sum over all states (R_IDLE excluded) 101.0 / 104.3 / 110.8 / 109.7 / 109.6 % of the card. The
   excess has the expected sign and size: on no frame is the model below the card, and on no frame does the excess
   exceed the card's idle clocks beyond one a block (excess = 2.2 / 5.7 / 6.8 / 3.4 / 3.4 % of those idle clocks).
   The writer's wait overlaps R_IDLE and the census cannot say which block's idle it was. Gate result: exact for the
   22 states the stage controls; R_MIW consistent with the card but carried through with its measured idle overlap
   (method point 4) and an **estimate in every candidate row**. The strict gate (sum within 3 % per clip on the
   recurrence) passes for 4thTT only; read the R_MIW-dependent rows (G1, G2, X3, X4 and the G6 / UEQ / aKV "other"
   ratios) with that in mind.
3. **How much of the frame is the stage's own work (card):** all frames 67.8 % (4thTT), 56.7 % (SwSs), 38.5 % (G6),
   25.7 % (UEQ), 26.0 % (aKV); of that R_MIW 6.9 / 16.2 / 26.4 / 16.0 / 16.0 % of the frame. Key frames 87.9 / 81.8 /
   86.9 / 80.2 / 69.4 %. The rest is R_IDLE (waiting on something outside the stage). A stage saving shortens a frame
   only where the stage is the bound; on UEQ / aKV / G6 inter frames the stage works 24.6-36.0 % of the frame, so a
   stage ratio there is not a frame ratio.
4. **Ranking, all clips together, all frames (ratio):** G1 mode-info writer a row a clock 0.706; H add 16 px 0.892;
   C transform row pass over the eob extent 0.900; D 32/64-point passes at 2x 0.920; E DC-only fixed 0.945; A2 DC/H
   row a clock 0.953; A1 DC/H 16 px 0.958; B all intra 8 px 0.962; F edge/2 0.978. Key frames only: A2 0.797, A1
   0.825, B 0.847, F 0.918, H 0.923, C 0.927, D 0.945, E 0.957, G1 1.000.
5. **The biggest lever on inter frames is the mode-info writer, not the transform or the predictor.** R_MIW is
   712.3 M of the 2,273.1 M stage clocks on other frames (31.3 %). One row of 4x4 units a clock (G1) takes it to
   17.8 M; G2 (writer free) gives the same, because a row a clock always finishes inside the next block's R_FIN (h/4
   clocks). Per clip, all frames: G6 0.324, UEQ 0.389, aKV 0.394, SwSs 0.720, 4thTT 0.906 (estimate, finding 2).
   Nothing on key frames (1.000).
6. **Best single candidate per clip (all frames):** 4thTT H 0.849, then C 0.864, D 0.889, G1 0.906; SwSs G1 0.720,
   H 0.874, C 0.881; G6 / UEQ / aKV G1 0.324 / 0.389 / 0.394, every other single candidate 0.951-0.989.
7. **On flat key frames the constant fill is the lever.** UEQ key frames: A2 0.491, A1 0.577, B 0.700; aKV frame 0:
   A2 0.345, A1 0.458, B 0.621. After A2 the largest key-frame state there is R_EDGE (37.5 % UEQ, 49.0 % aKV).
8. **What today's itx2d already skips (so C is the increment):** only rows 32..63 of 64-high transforms (stored as
   zeros, one clock a row plus one a group, no transform). Nothing depends on eob: the cost is a function of size and
   the two 1D classes only. With C, R_ITX_W falls 22.45 -> 15.90 M (key) and 692.6 -> 463.7 M (other), -33 %.
   D: 17.51 / 509.3 M; E: 18.59 / 565.3 M. C leaves the column pass alone: in spec order the row output is dense.
9. **Worst frame.** Today's worst over all clips is 4thTT frame 0 (key), 18,940,109 stage clocks (237 ms at 80 MHz).
   It stays the worst under every candidate: A2 17,756,645 (93.8 % of today), B 17,389,725 (91.8 %), C 17,803,867
   (94.0 %), D 17,950,097 (94.8 %), E 17,989,763 (95.0 %), H 17,326,477 (91.5 %), G1 18,939,990 (100.0 %); X1
   14,486,414 (76.5 %), X3 12,868,534 (67.9 %), X4 11,470,484 (60.6 %). No single candidate takes it below 91 %.
10. **Together.** X1 (A2+B+C+D+E): key 0.635, other 0.770, all 0.765; X2 (+F) 0.744; X3 (X1+G1+H): key 0.547, other
    0.354, all 0.362; X4 (X3+F) 0.340. After X1 the largest state is R_MIW on other frames (40.8 %) and R_EDGE on key
    frames (25.7 %); after X3, R_ITX_W on other frames (34.8 %) and R_EDGE on key frames (29.9 %).
11. **R_ADD is bigger than the candidate list assumed:** 357.6 M on other frames (15.7 % of stage clocks), 10.84 M on
    key frames; H (16 px a clock) takes it to 108.3 / 3.86 M and is the best single candidate on 4thTT.
12. **Not covered / estimates:** R_MIW in every candidate (finding 2); A assumes the frame-buffer write side takes
    16 pixels / a row a clock (today's port takes 4); B halves filter-intra patch clocks with the pixel rate; D is as
    specified (pass cost x 0.5), not a design; area and timing of candidates are not estimated (K60-136's OOC step);
    no inter-intra in these clips (the tool refuses a clip that has it); 1080p clips not run.

## Baseline check

<!-- generated by tools/recon_whatif.py check; edit the tool, not these tables -->

| clip | frames | group | SETUP+RESID | PAL | EDGE | IP_W | CFL | DQ | ITX_W | ADD | FIN | MIW | sum (no IDLE) | frames within 1 % / 3 % | worst frame dev. % |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4thTTlsnjFo | 2 | key | 100.0 (299,526) | 100.0 (7,806) | 100.0 (4,528,918) | 100.0 (8,326,529) | 100.0 (753,336) | 100.0 (2,663,985) | 100.0 (10,485,983) | 100.0 (5,155,732) | 100.0 (392,258) | 100.0 (149,917) | 100.0 (32,763,990) | 2 / 2 | +0.0 (frame 0) |
| 4thTTlsnjFo | 254 | other | 100.0 (15,657,534) | 100.0 (904) | 100.0 (59,683,956) | 100.0 (122,842,076) | 100.0 (398,864) | 100.0 (65,803,953) | 100.0 (474,448,805) | 100.0 (243,995,080) | 100.0 (32,967,016) | 110.3 (117,654,169) | 101.1 (1,133,452,357) | 104 / 177 | +14.0 (frame 34) |
| 4thTTlsnjFo | 256 | all | 100.0 (15,957,060) | 100.0 (8,710) | 100.0 (64,212,874) | 100.0 (131,168,605) | 100.0 (1,152,200) | 100.0 (68,467,938) | 100.0 (484,934,788) | 100.0 (249,150,812) | 100.0 (33,359,274) | 110.3 (117,804,086) | 101.0 (1,166,216,347) | 106 / 179 | +14.0 (frame 34) |

4thTTlsnjFo: equal to the card on every frame: SETUP, PAL, PAL_LAST, EDGE, IP_START, IP_W, CFL_L, CFL_D, CFL_D2, CFL_START, CFL_W, RESID, DQ, DQ_LAST, DQ_LAST2, ITX_START, ITX_W, ADD, ADD_LAST, ADD_LAST2, ADD_LAST3, ADD_LAST4, FIN

4thTTlsnjFo: R_MIW with no idle gap 129,975,831 vs card 117,804,086 (110.3 %); the excess 12,171,745 = 2.2 % of the card's idle clocks beyond one a block (544,903,635); frames below the card: 0, frames whose excess exceeds that idle: 0
| SwSsKM61Bi4 | 1 | key | 100.0 (107,996) | 100.0 (18,233) | 100.0 (1,908,264) | 100.0 (3,775,589) | 100.0 (5,684) | 100.0 (719,195) | 100.0 (4,792,531) | 100.0 (2,413,192) | 100.0 (171,562) | 100.1 (54,101) | 100.0 (13,966,347) | 1 / 1 | +0.0 (frame 0) |
| SwSsKM61Bi4 | 250 | other | 100.0 (5,604,318) | 100.0 (2,339) | 100.0 (15,447,608) | 100.0 (40,857,712) | 100.0 (8,632) | 100.0 (13,459,210) | 100.0 (153,139,390) | 100.0 (83,163,464) | 100.0 (19,599,414) | 114.9 (138,423,320) | 104.4 (469,705,407) | 19 / 43 | +14.1 (frame 87) |
| SwSsKM61Bi4 | 251 | all | 100.0 (5,712,314) | 100.0 (20,572) | 100.0 (17,355,872) | 100.0 (44,633,301) | 100.0 (14,316) | 100.0 (14,178,405) | 100.0 (157,931,921) | 100.0 (85,576,656) | 100.0 (19,770,976) | 114.9 (138,477,421) | 104.3 (483,671,754) | 20 / 44 | +14.1 (frame 87) |

SwSsKM61Bi4: equal to the card on every frame: SETUP, PAL, PAL_LAST, EDGE, IP_START, IP_W, CFL_L, CFL_D, CFL_D2, CFL_START, CFL_W, RESID, DQ, DQ_LAST, DQ_LAST2, ITX_START, ITX_W, ADD, ADD_LAST, ADD_LAST2, ADD_LAST3, ADD_LAST4, FIN

SwSsKM61Bi4: R_MIW with no idle gap 159,163,293 vs card 138,477,421 (114.9 %); the excess 20,685,872 = 5.7 % of the card's idle clocks beyond one a block (366,046,602); frames below the card: 0, frames whose excess exceeds that idle: 0
| G6aI1-vYHxM | 2 | key | 100.0 (328,024) | 100.0 (4,078) | 100.0 (4,856,578) | 100.0 (7,838,077) | 100.0 (416,924) | 100.0 (1,258,724) | 100.0 (6,215,898) | 100.0 (2,903,972) | 100.0 (420,662) | 100.3 (164,953) | 100.0 (24,407,890) | 2 / 2 | +0.0 (frame 217) |
| G6aI1-vYHxM | 246 | other | 100.0 (3,568,288) | 100.0 (14,868) | 100.0 (1,513,690) | 100.0 (3,508,699) | 100.0 (84,876) | 100.0 (2,463,741) | 100.0 (11,449,618) | 100.0 (5,574,660) | 100.0 (16,618,560) | 115.7 (149,888,764) | 112.1 (194,685,764) | 1 / 5 | +14.2 (frame 24) |
| G6aI1-vYHxM | 248 | all | 100.0 (3,896,312) | 100.0 (18,946) | 100.0 (6,370,268) | 100.0 (11,346,776) | 100.0 (501,800) | 100.0 (3,722,465) | 100.0 (17,665,516) | 100.0 (8,478,632) | 100.0 (17,039,222) | 115.7 (150,053,717) | 110.8 (219,093,654) | 3 / 7 | +14.2 (frame 24) |

G6aI1-vYHxM: equal to the card on every frame: SETUP, PAL, PAL_LAST, EDGE, IP_START, IP_W, CFL_L, CFL_D, CFL_D2, CFL_START, CFL_W, RESID, DQ, DQ_LAST, DQ_LAST2, ITX_START, ITX_W, ADD, ADD_LAST, ADD_LAST2, ADD_LAST3, ADD_LAST4, FIN

G6aI1-vYHxM: R_MIW with no idle gap 173,657,787 vs card 150,053,717 (115.7 %); the excess 23,604,070 = 6.8 % of the card's idle clocks beyond one a block (347,301,827); frames below the card: 0, frames whose excess exceeds that idle: 0
| UEQSkaqrMZA | 3 | key | 100.0 (126,420) | 0 (0) | 100.0 (2,777,810) | 100.0 (10,167,590) | 100.0 (65,088) | 100.0 (334,610) | 100.0 (945,208) | 100.0 (355,996) | 100.0 (254,238) | 100.1 (63,288) | 100.0 (15,090,248) | 3 / 3 | +0.0 (frame 32) |
| UEQSkaqrMZA | 254 | other | 100.0 (5,231,412) | 0 (0) | 100.0 (4,473,596) | 100.0 (8,616,238) | 100.0 (208,328) | 100.0 (6,290,406) | 100.0 (23,229,919) | 100.0 (11,103,496) | 100.0 (18,698,082) | 115.5 (152,976,290) | 110.3 (230,827,767) | 1 / 1 | +14.2 (frame 27) |
| UEQSkaqrMZA | 257 | all | 100.0 (5,357,832) | 0 (0) | 100.0 (7,251,406) | 100.0 (18,783,828) | 100.0 (273,416) | 100.0 (6,625,016) | 100.0 (24,175,127) | 100.0 (11,459,492) | 100.0 (18,952,320) | 115.5 (153,039,578) | 109.7 (245,918,015) | 4 / 4 | +14.2 (frame 27) |

UEQSkaqrMZA: equal to the card on every frame: SETUP, PAL, PAL_LAST, EDGE, IP_START, IP_W, CFL_L, CFL_D, CFL_D2, CFL_START, CFL_W, RESID, DQ, DQ_LAST, DQ_LAST2, ITX_START, ITX_W, ADD, ADD_LAST, ADD_LAST2, ADD_LAST3, ADD_LAST4, FIN

UEQSkaqrMZA: R_MIW with no idle gap 176,822,976 vs card 153,039,578 (115.5 %); the excess 23,783,398 = 3.4 % of the card's idle clocks beyond one a block (707,359,441); frames below the card: 0, frames whose excess exceeds that idle: 0
| a-KVphGrfgQ | 1 | key | 100.0 (12,454) | 0 (0) | 100.0 (680,268) | 100.0 (3,239,419) | 0 (0) | 100.0 (121) | 100.0 (13,389) | 100.0 (8,296) | 100.0 (65,544) | 100.0 (6,236) | 100.0 (4,025,727) | 1 / 1 | +0.0 (frame 0) |
| a-KVphGrfgQ | 254 | other | 100.0 (5,467,868) | 0 (0) | 100.0 (5,788,364) | 100.0 (8,937,132) | 100.0 (276,992) | 100.0 (7,833,163) | 100.0 (30,304,405) | 100.0 (13,716,552) | 100.0 (18,764,902) | 115.5 (153,327,685) | 109.7 (244,417,063) | 0 / 2 | +14.1 (frame 221) |
| a-KVphGrfgQ | 255 | all | 100.0 (5,480,322) | 0 (0) | 100.0 (6,468,632) | 100.0 (12,176,551) | 100.0 (276,992) | 100.0 (7,833,284) | 100.0 (30,317,794) | 100.0 (13,724,848) | 100.0 (18,830,446) | 115.5 (153,333,921) | 109.6 (248,442,790) | 1 / 3 | +14.1 (frame 221) |

a-KVphGrfgQ: equal to the card on every frame: SETUP, PAL, PAL_LAST, EDGE, IP_START, IP_W, CFL_L, CFL_D, CFL_D2, CFL_START, CFL_W, RESID, DQ, DQ_LAST, DQ_LAST2, ITX_START, ITX_W, ADD, ADD_LAST, ADD_LAST2, ADD_LAST3, ADD_LAST4, FIN

a-KVphGrfgQ: R_MIW with no idle gap 177,084,636 vs card 153,333,921 (115.5 %); the excess 23,750,715 = 3.4 % of the card's idle clocks beyond one a block (704,544,424); frames below the card: 0, frames whose excess exceeds that idle: 0

(cells: modelled / card in %, card clocks in brackets; R_IDLE is not modelled; R_MIW modelled with no idle gap)

<!-- generated by tools/recon_whatif.py whatif -->

## Candidates

| name | file | rules | what |
|---|---|---|---|
| today | - | `{}` | today's design (u200-k4rb80-3bc7c9a) |
| A1 dc16 | A1_dc16.json | `{"ip_const_px": 16}` | DC (incl. CfL DC) and H_PRED fill 16 pixels a clock; other modes 4 |
| A2 dcrow | A2_dcrow.json | `{"ip_const_px": "row"}` | DC (incl. CfL DC) and H_PRED fill a whole row a clock; other modes 4 |
| B ip8 | B_ip8.json | `{"ip_px": 8}` | every intra mode 8 pixels a clock (filter-intra patch clocks halved with it) |
| C extent | C_extent.json | `{"itx_rows": "extent"}` | itx2d row pass only over rows 0..rext-1 (rows a scan position < eob touches), rows below masked; column pass unchanged |
| D fast32 | D_fast32.json | `{"itx_pass_scale": {"32": 0.5, "64": 0.5}}` | itx2d passes of 32- and 64-point vectors at half today's clocks; smaller passes unchanged |
| E dconly | E_dconly.json | `{"itx_dc_only": 4}` | eob = 1 blocks: R_ITX_W a fixed 4 clocks (the add unchanged) |
| F edge/2 | F_edge_half.json | `{"edge_scale": 0.5}` | R_EDGE at half today's clocks (sensitivity, not a design) |
| G1 miw row | G1_miw_row.json | `{"miw": "row"}` | extra: the mode-info writer takes one row of 4x4 units a clock (h/4 clocks a block) |
| G2 miw free | G2_miw_free.json | `{"miw": "free"}` | extra, a bound: the mode-info writer never holds the FSM (R_MIW 1 a block) |
| H add16 | H_add16.json | `{"add_px": 16}` | extra: residual add 16 pixels a clock |
| X1 A2+B+C+D+E | X1_ABCDE.json | `{"ip_const_px": "row", "ip_px": 8, "itx_dc_only": 4, "itx_pass_scale": {"32": 0.5, "64": 0.5}, "itx_rows": "extent"}` | all of A (row a clock), B, C, D, E together |
| X2 X1+F | X2_ABCDEF.json | `{"edge_scale": 0.5, "ip_const_px": "row", "ip_px": 8, "itx_dc_only": 4, "itx_pass_scale": {"32": 0.5, "64": 0.5}, "itx_rows": "extent"}` | X1 with R_EDGE halved |
| X3 X1+G1+H | X3_ABCDE_GH.json | `{"add_px": 16, "ip_const_px": "row", "ip_px": 8, "itx_dc_only": 4, "itx_pass_scale": {"32": 0.5, "64": 0.5}, "itx_rows": "extent", "miw": "row"}` | X1 with the row-a-clock mode-info writer and the 16-pixel add |
| X4 X3+F | X4_ALL.json | `{"add_px": 16, "edge_scale": 0.5, "ip_const_px": "row", "ip_px": 8, "itx_dc_only": 4, "itx_pass_scale": {"32": 0.5, "64": 0.5}, "itx_rows": "extent", "miw": "row"}` | X3 with R_EDGE halved |

## What share of the frame the stage's own work is (card, u200-k4rb80-3bc7c9a)

Frame clocks = the sum of all R_ states of the frame (the transform FSM is in exactly one state a clock; equal to the block FSM's sum within 0.1 %). Stage work = every R_ state but R_IDLE; R_MIW shown apart.

| clip | group | frames | frame clocks | stage work % | of it R_MIW % of frame | R_IDLE % |
|---|---|---:|---:|---:|---:|---:|
| 4thTTlsnjFo | key | 2 | 37,255,797 | 87.9 | 0.4 | 12.1 |
| 4thTTlsnjFo | other | 254 | 1,681,842,715 | 67.4 | 7.0 | 32.6 |
| 4thTTlsnjFo | all | 256 | 1,719,098,512 | 67.8 | 6.9 | 32.2 |
| SwSsKM61Bi4 | key | 1 | 17,068,835 | 81.8 | 0.3 | 18.2 |
| SwSsKM61Bi4 | other | 250 | 835,505,678 | 56.2 | 16.6 | 43.8 |
| SwSsKM61Bi4 | all | 251 | 852,574,513 | 56.7 | 16.2 | 43.3 |
| G6aI1-vYHxM | key | 2 | 28,085,841 | 86.9 | 0.6 | 13.1 |
| G6aI1-vYHxM | other | 246 | 540,257,796 | 36.0 | 27.7 | 64.0 |
| G6aI1-vYHxM | all | 248 | 568,343,637 | 38.5 | 26.4 | 61.5 |
| UEQSkaqrMZA | key | 3 | 18,808,567 | 80.2 | 0.3 | 19.8 |
| UEQSkaqrMZA | other | 254 | 937,147,805 | 24.6 | 16.3 | 75.4 |
| UEQSkaqrMZA | all | 257 | 955,956,372 | 25.7 | 16.0 | 74.3 |
| a-KVphGrfgQ | key | 1 | 5,800,726 | 69.4 | 0.1 | 30.6 |
| a-KVphGrfgQ | other | 254 | 949,926,649 | 25.7 | 16.1 | 74.3 |
| a-KVphGrfgQ | all | 255 | 955,727,375 | 26.0 | 16.0 | 74.0 |

## 4thTTlsnjFo

Stage clocks = modelled clocks of every R_ state but R_IDLE (R_MIW included). Ratio = candidate / today's modelled clocks. Worst frame = the frame with the most stage clocks under the candidate; 'of today' = its clocks over the same frame's today. Largest state after the change: over the group.

| candidate | key clocks | key ratio | other clocks | other ratio | all ratio | worst frame | worst clocks | of today % | largest state (key / other) |
|---|---:|---:|---:|---:|---:|---|---:|---:|---|
| today | 32,763,990 | 1.000 | 1,133,452,357 | 1.000 | 1.000 | f0 | 18,940,109 | 100.0 | ITX_W 32.0 % / ITX_W 41.9 % |
| A1 dc16 | 30,537,482 | 0.932 | 1,083,888,142 | 0.956 | 0.956 | f0 | 17,849,781 | 94.2 | ITX_W 34.3 % / ITX_W 43.8 % |
| A2 dcrow | 30,320,922 | 0.925 | 1,080,084,910 | 0.953 | 0.952 | f0 | 17,756,645 | 93.8 | ITX_W 34.6 % / ITX_W 43.9 % |
| B ip8 | 29,611,754 | 0.904 | 1,083,400,930 | 0.956 | 0.954 | f0 | 17,389,725 | 91.8 | ITX_W 35.4 % / ITX_W 43.8 % |
| C extent | 29,837,393 | 0.911 | 977,227,322 | 0.862 | 0.864 | f0 | 17,803,867 | 94.0 | IP_W 27.9 % / ITX_W 32.6 % |
| D fast32 | 30,213,818 | 0.922 | 1,007,089,393 | 0.889 | 0.889 | f0 | 17,950,097 | 94.8 | IP_W 27.6 % / ITX_W 34.6 % |
| E dconly | 31,064,189 | 0.948 | 1,063,239,880 | 0.938 | 0.938 | f0 | 17,989,763 | 95.0 | ITX_W 28.3 % / ITX_W 38.0 % |
| F edge/2 | 30,499,700 | 0.931 | 1,103,610,705 | 0.974 | 0.972 | f0 | 17,542,164 | 92.6 | ITX_W 34.4 % / ITX_W 43.0 % |
| G1 miw row | 32,763,836 | 1.000 | 1,023,626,955 | 0.903 | 0.906 | f0 | 18,939,990 | 100.0 | ITX_W 32.0 % / ITX_W 46.3 % |
| G2 miw free | 32,763,836 | 1.000 | 1,023,626,955 | 0.903 | 0.906 | f0 | 18,939,990 | 100.0 | ITX_W 32.0 % / ITX_W 46.3 % |
| H add16 | 29,356,382 | 0.896 | 961,276,253 | 0.848 | 0.849 | f0 | 17,326,477 | 91.5 | ITX_W 35.7 % / ITX_W 49.4 % |
| X1 A2+B+C+D+E | 23,086,654 | 0.705 | 788,331,581 | 0.696 | 0.696 | f0 | 14,486,414 | 76.5 | ADD 22.3 % / ADD 31.0 % |
| X2 X1+F | 20,844,386 | 0.636 | 759,232,168 | 0.670 | 0.669 | f0 | 13,097,322 | 69.2 | ADD 24.7 % / ADD 32.1 % |
| X3 X1+G1+H | 19,668,000 | 0.600 | 506,200,409 | 0.447 | 0.451 | f0 | 12,868,534 | 67.9 | ITX_W 24.6 % / ITX_W 39.2 % |
| X4 X3+F | 17,403,542 | 0.531 | 476,358,431 | 0.420 | 0.423 | f0 | 11,470,484 | 60.6 | ITX_W 27.8 % / ITX_W 41.7 % |

## SwSsKM61Bi4

Stage clocks = modelled clocks of every R_ state but R_IDLE (R_MIW included). Ratio = candidate / today's modelled clocks. Worst frame = the frame with the most stage clocks under the candidate; 'of today' = its clocks over the same frame's today. Largest state after the change: over the group.

| candidate | key clocks | key ratio | other clocks | other ratio | all ratio | worst frame | worst clocks | of today % | largest state (key / other) |
|---|---:|---:|---:|---:|---:|---|---:|---:|---|
| today | 13,966,347 | 1.000 | 469,705,407 | 1.000 | 1.000 | f0 | 13,966,347 | 100.0 | ITX_W 34.3 % / ITX_W 32.6 % |
| A1 dc16 | 12,242,305 | 0.877 | 444,073,684 | 0.945 | 0.943 | f0 | 12,242,305 | 87.7 | ITX_W 39.1 % / ITX_W 34.5 % |
| A2 dcrow | 12,049,041 | 0.863 | 440,363,716 | 0.938 | 0.935 | f0 | 12,049,041 | 86.3 | ITX_W 39.8 % / ITX_W 34.8 % |
| B ip8 | 12,407,429 | 0.888 | 451,276,728 | 0.961 | 0.959 | f0 | 12,407,429 | 88.8 | ITX_W 38.6 % / ITX_W 33.9 % |
| C extent | 12,323,989 | 0.882 | 413,914,904 | 0.881 | 0.881 | f0 | 12,323,989 | 88.2 | IP_W 30.6 % / MIW 33.4 % |
| D fast32 | 12,582,219 | 0.901 | 421,341,902 | 0.897 | 0.897 | f0 | 12,582,219 | 90.1 | IP_W 30.0 % / MIW 32.9 % |
| E dconly | 13,477,691 | 0.965 | 429,543,085 | 0.914 | 0.916 | f0 | 13,477,691 | 96.5 | ITX_W 31.9 % / MIW 32.2 % |
| F edge/2 | 13,012,357 | 0.932 | 461,981,742 | 0.984 | 0.982 | f0 | 13,012,357 | 93.2 | ITX_W 36.8 % / ITX_W 33.1 % |
| G1 miw row | 13,966,244 | 1.000 | 334,084,246 | 0.711 | 0.720 | f0 | 13,966,244 | 100.0 | ITX_W 34.3 % / ITX_W 45.8 % |
| G2 miw free | 13,966,244 | 1.000 | 334,084,246 | 0.711 | 0.720 | f0 | 13,966,244 | 100.0 | ITX_W 34.3 % / ITX_W 45.8 % |
| H add16 | 12,305,339 | 0.881 | 410,447,867 | 0.874 | 0.874 | f0 | 12,305,339 | 88.1 | ITX_W 38.9 % / ITX_W 37.3 % |
| X1 A2+B+C+D+E | 8,903,258 | 0.637 | 334,760,384 | 0.713 | 0.711 | f0 | 8,903,258 | 63.7 | ADD 27.1 % / MIW 41.5 % |
| X2 X1+F | 7,962,806 | 0.570 | 327,341,371 | 0.697 | 0.693 | f0 | 7,962,806 | 57.0 | ADD 30.3 % / MIW 42.5 % |
| X3 X1+G1+H | 7,238,788 | 0.518 | 139,493,586 | 0.297 | 0.303 | f0 | 7,238,788 | 51.8 | ITX_W 27.9 % / ITX_W 34.9 % |
| X4 X3+F | 6,284,656 | 0.450 | 131,769,782 | 0.281 | 0.285 | f0 | 6,284,656 | 45.0 | ITX_W 32.1 % / ITX_W 36.9 % |

## G6aI1-vYHxM

Stage clocks = modelled clocks of every R_ state but R_IDLE (R_MIW included). Ratio = candidate / today's modelled clocks. Worst frame = the frame with the most stage clocks under the candidate; 'of today' = its clocks over the same frame's today. Largest state after the change: over the group.

| candidate | key clocks | key ratio | other clocks | other ratio | all ratio | worst frame | worst clocks | of today % | largest state (key / other) |
|---|---:|---:|---:|---:|---:|---|---:|---:|---|
| today | 24,407,890 | 1.000 | 194,685,764 | 1.000 | 1.000 | f0 | 13,468,182 | 100.0 | IP_W 32.1 % / MIW 77.0 % |
| A1 dc16 | 21,100,313 | 0.864 | 192,807,016 | 0.990 | 0.976 | f0 | 11,887,037 | 88.3 | ITX_W 29.5 % / MIW 77.8 % |
| A2 dcrow | 20,798,585 | 0.852 | 192,541,288 | 0.989 | 0.974 | f0 | 11,742,749 | 87.2 | ITX_W 29.9 % / MIW 77.9 % |
| B ip8 | 21,333,273 | 0.874 | 193,170,452 | 0.992 | 0.979 | f0 | 11,951,169 | 88.7 | ITX_W 29.1 % / MIW 77.6 % |
| C extent | 22,612,216 | 0.926 | 191,553,197 | 0.984 | 0.978 | f0 | 12,474,834 | 92.6 | IP_W 34.7 % / MIW 78.2 % |
| D fast32 | 23,452,282 | 0.961 | 192,667,637 | 0.990 | 0.986 | f0 | 12,842,314 | 95.4 | IP_W 33.4 % / MIW 77.8 % |
| E dconly | 23,027,500 | 0.943 | 191,867,606 | 0.986 | 0.981 | f0 | 12,701,083 | 94.3 | IP_W 34.0 % / MIW 78.1 % |
| F edge/2 | 21,980,947 | 0.901 | 193,929,046 | 0.996 | 0.985 | f0 | 12,172,453 | 90.4 | IP_W 35.7 % / MIW 77.3 % |
| G1 miw row | 24,406,949 | 1.000 | 46,581,144 | 0.239 | 0.324 | f0 | 13,467,773 | 100.0 | IP_W 32.1 % / FIN 35.7 % |
| G2 miw free | 24,406,949 | 1.000 | 46,581,144 | 0.239 | 0.324 | f0 | 13,467,773 | 100.0 | IP_W 32.1 % / FIN 35.7 % |
| H add16 | 22,617,674 | 0.927 | 191,233,288 | 0.982 | 0.976 | f0 | 12,508,978 | 92.9 | IP_W 34.7 % / MIW 78.4 % |
| X1 A2+B+C+D+E | 16,946,650 | 0.694 | 186,428,902 | 0.958 | 0.928 | f0 | 9,565,028 | 71.0 | EDGE 28.7 % / MIW 80.4 % |
| X2 X1+F | 14,563,294 | 0.597 | 185,710,892 | 0.954 | 0.914 | f0 | 8,287,073 | 61.5 | IP_W 24.0 % / MIW 80.8 % |
| X3 X1+G1+H | 15,094,062 | 0.618 | 34,795,312 | 0.179 | 0.228 | f0 | 8,592,528 | 63.8 | EDGE 32.2 % / FIN 47.8 % |
| X4 X3+F | 12,665,773 | 0.519 | 34,038,467 | 0.175 | 0.213 | f0 | 7,296,247 | 54.2 | IP_W 27.5 % / FIN 48.8 % |

## UEQSkaqrMZA

Stage clocks = modelled clocks of every R_ state but R_IDLE (R_MIW included). Ratio = candidate / today's modelled clocks. Worst frame = the frame with the most stage clocks under the candidate; 'of today' = its clocks over the same frame's today. Largest state after the change: over the group.

| candidate | key clocks | key ratio | other clocks | other ratio | all ratio | worst frame | worst clocks | of today % | largest state (key / other) |
|---|---:|---:|---:|---:|---:|---|---:|---:|---|
| today | 15,090,248 | 1.000 | 230,827,767 | 1.000 | 1.000 | f80 | 5,675,484 | 100.0 | IP_W 67.4 % / MIW 66.3 % |
| A1 dc16 | 8,714,019 | 0.577 | 226,972,376 | 0.983 | 0.958 | f80 | 3,581,343 | 63.1 | IP_W 38.0 % / MIW 67.5 % |
| A2 dcrow | 7,413,011 | 0.491 | 226,385,400 | 0.981 | 0.951 | f80 | 3,159,807 | 55.7 | EDGE 37.5 % / MIW 67.7 % |
| B ip8 | 10,569,639 | 0.700 | 227,641,988 | 0.986 | 0.969 | f80 | 4,180,459 | 73.7 | IP_W 52.4 % / MIW 67.2 % |
| C extent | 14,911,353 | 0.988 | 224,758,892 | 0.974 | 0.975 | f80 | 5,583,125 | 98.4 | IP_W 68.2 % / MIW 68.1 % |
| D fast32 | 15,047,216 | 0.997 | 227,330,977 | 0.985 | 0.986 | f80 | 5,656,160 | 99.7 | IP_W 67.6 % / MIW 67.3 % |
| E dconly | 14,810,223 | 0.981 | 223,459,152 | 0.968 | 0.969 | f80 | 5,533,321 | 97.5 | IP_W 68.7 % / MIW 68.5 % |
| F edge/2 | 13,701,470 | 0.908 | 228,591,104 | 0.990 | 0.985 | f80 | 5,143,707 | 90.6 | IP_W 74.2 % / MIW 66.9 % |
| G1 miw row | 15,090,170 | 1.000 | 80,467,183 | 0.349 | 0.389 | f80 | 5,675,424 | 100.0 | IP_W 67.4 % / ITX_W 28.9 % |
| G2 miw free | 15,090,170 | 1.000 | 80,467,183 | 0.349 | 0.389 | f80 | 5,675,424 | 100.0 | IP_W 67.4 % / ITX_W 28.9 % |
| H add16 | 14,979,104 | 0.993 | 224,298,887 | 0.972 | 0.973 | f80 | 5,617,992 | 99.0 | IP_W 67.9 % / MIW 68.2 % |
| X1 A2+B+C+D+E | 6,991,797 | 0.463 | 213,899,086 | 0.927 | 0.898 | f80 | 2,943,844 | 51.9 | EDGE 39.7 % / MIW 71.6 % |
| X2 X1+F | 5,846,881 | 0.387 | 211,766,447 | 0.917 | 0.885 | f80 | 2,490,982 | 43.9 | IP_W 30.6 % / MIW 72.4 % |
| X3 X1+G1+H | 6,215,187 | 0.412 | 56,761,653 | 0.246 | 0.256 | f80 | 2,671,376 | 47.1 | EDGE 44.7 % / FIN 32.9 % |
| X4 X3+F | 4,826,282 | 0.320 | 54,524,855 | 0.236 | 0.241 | f80 | 2,139,532 | 37.7 | IP_W 37.1 % / FIN 34.3 % |

## a-KVphGrfgQ

Stage clocks = modelled clocks of every R_ state but R_IDLE (R_MIW included). Ratio = candidate / today's modelled clocks. Worst frame = the frame with the most stage clocks under the candidate; 'of today' = its clocks over the same frame's today. Largest state after the change: over the group.

| candidate | key clocks | key ratio | other clocks | other ratio | all ratio | worst frame | worst clocks | of today % | largest state (key / other) |
|---|---:|---:|---:|---:|---:|---|---:|---:|---|
| today | 4,025,727 | 1.000 | 244,417,063 | 1.000 | 1.000 | f0 | 4,025,727 | 100.0 | IP_W 80.5 % / MIW 62.7 % |
| A1 dc16 | 1,845,581 | 0.458 | 241,404,342 | 0.988 | 0.979 | f52 | 2,834,181 | 97.7 | IP_W 48.2 % / MIW 63.5 % |
| A2 dcrow | 1,389,133 | 0.345 | 241,132,534 | 0.987 | 0.976 | f52 | 2,830,549 | 97.6 | EDGE 49.0 % / MIW 63.6 % |
| B ip8 | 2,498,429 | 0.621 | 241,408,398 | 0.988 | 0.982 | f52 | 2,821,765 | 97.2 | IP_W 67.0 % / MIW 63.5 % |
| C extent | 4,020,373 | 0.999 | 236,743,945 | 0.969 | 0.969 | f0 | 4,020,373 | 99.9 | IP_W 80.6 % / MIW 64.8 % |
| D fast32 | 4,019,087 | 0.998 | 241,339,323 | 0.987 | 0.988 | f0 | 4,019,087 | 99.8 | IP_W 80.6 % / MIW 63.5 % |
| E dconly | 4,015,470 | 0.997 | 237,749,111 | 0.973 | 0.973 | f0 | 4,015,470 | 99.7 | IP_W 80.7 % / MIW 64.5 % |
| F edge/2 | 3,685,605 | 0.916 | 241,523,206 | 0.988 | 0.987 | f0 | 3,685,605 | 91.6 | IP_W 87.9 % / MIW 63.5 % |
| G1 miw row | 4,025,718 | 1.000 | 93,823,312 | 0.384 | 0.394 | f0 | 4,025,718 | 100.0 | IP_W 80.5 % / ITX_W 32.3 % |
| G2 miw free | 4,025,718 | 1.000 | 93,823,312 | 0.384 | 0.394 | f0 | 4,025,718 | 100.0 | IP_W 80.5 % / ITX_W 32.3 % |
| H add16 | 4,019,567 | 0.998 | 236,532,767 | 0.968 | 0.968 | f0 | 4,019,567 | 99.8 | IP_W 80.6 % / MIW 64.8 % |
| X1 A2+B+C+D+E | 1,376,843 | 0.342 | 226,465,360 | 0.927 | 0.917 | f52 | 2,577,470 | 88.8 | EDGE 49.4 % / MIW 67.7 % |
| X2 X1+F | 1,122,176 | 0.279 | 223,602,442 | 0.915 | 0.905 | f52 | 2,423,608 | 83.5 | IP_W 32.8 % / MIW 68.6 % |
| X3 X1+G1+H | 1,136,004 | 0.282 | 67,962,094 | 0.278 | 0.278 | f52 | 1,920,522 | 66.2 | EDGE 59.9 % / FIN 27.6 % |
| X4 X3+F | 795,870 | 0.198 | 65,067,912 | 0.266 | 0.265 | f52 | 1,766,210 | 60.9 | IP_W 46.3 % / FIN 28.8 % |

## All clips together

Stage clocks = modelled clocks of every R_ state but R_IDLE (R_MIW included). Ratio = candidate / today's modelled clocks. Worst frame = the frame with the most stage clocks under the candidate; 'of today' = its clocks over the same frame's today. Largest state after the change: over the group.

| candidate | key clocks | key ratio | other clocks | other ratio | all ratio | worst frame | worst clocks | of today % | largest state (key / other) |
|---|---:|---:|---:|---:|---:|---|---:|---:|---|
| today | 90,254,202 | 1.000 | 2,273,088,358 | 1.000 | 1.000 | 4thTTlsnjFo f0 | 18,940,109 | 100.0 | IP_W 36.9 % / MIW 31.3 % |
| A1 dc16 | 74,439,700 | 0.825 | 2,189,145,560 | 0.963 | 0.958 | 4thTTlsnjFo f0 | 17,849,781 | 94.2 | ITX_W 30.2 % / MIW 32.6 % |
| A2 dcrow | 71,970,692 | 0.797 | 2,180,507,848 | 0.959 | 0.953 | 4thTTlsnjFo f0 | 17,756,645 | 93.8 | ITX_W 31.2 % / MIW 32.7 % |
| B ip8 | 76,420,524 | 0.847 | 2,196,898,496 | 0.966 | 0.962 | 4thTTlsnjFo f0 | 17,389,725 | 91.8 | ITX_W 29.4 % / MIW 32.4 % |
| C extent | 83,705,324 | 0.927 | 2,044,198,260 | 0.899 | 0.900 | 4thTTlsnjFo f0 | 17,803,867 | 94.0 | IP_W 39.8 % / MIW 34.8 % |
| D fast32 | 85,314,622 | 0.945 | 2,089,769,232 | 0.919 | 0.920 | 4thTTlsnjFo f0 | 17,950,097 | 94.8 | IP_W 39.1 % / MIW 34.1 % |
| E dconly | 86,395,073 | 0.957 | 2,145,858,834 | 0.944 | 0.945 | 4thTTlsnjFo f0 | 17,989,763 | 95.0 | IP_W 38.6 % / MIW 33.2 % |
| F edge/2 | 82,880,079 | 0.918 | 2,229,635,803 | 0.981 | 0.978 | 4thTTlsnjFo f0 | 17,542,164 | 92.6 | IP_W 40.2 % / MIW 31.9 % |
| G1 miw row | 90,252,917 | 1.000 | 1,578,582,840 | 0.694 | 0.706 | 4thTTlsnjFo f0 | 18,939,990 | 100.0 | IP_W 36.9 % / ITX_W 43.9 % |
| G2 miw free | 90,252,917 | 1.000 | 1,578,582,840 | 0.694 | 0.706 | 4thTTlsnjFo f0 | 18,939,990 | 100.0 | IP_W 36.9 % / ITX_W 43.9 % |
| H add16 | 83,278,066 | 0.923 | 2,023,789,062 | 0.890 | 0.892 | 4thTTlsnjFo f0 | 17,326,477 | 91.5 | IP_W 40.0 % / MIW 35.2 % |
| X1 A2+B+C+D+E | 57,305,202 | 0.635 | 1,749,885,312 | 0.770 | 0.765 | 4thTTlsnjFo f0 | 14,486,414 | 76.5 | EDGE 25.7 % / MIW 40.8 % |
| X2 X1+F | 50,339,543 | 0.558 | 1,707,653,320 | 0.751 | 0.744 | 4thTTlsnjFo f0 | 13,097,322 | 69.2 | IP_W 22.7 % / MIW 41.8 % |
| X3 X1+G1+H | 49,352,042 | 0.547 | 805,213,054 | 0.354 | 0.362 | 4thTTlsnjFo f0 | 12,868,534 | 67.9 | EDGE 29.9 % / ITX_W 34.8 % |
| X4 X3+F | 41,976,123 | 0.465 | 761,759,448 | 0.335 | 0.340 | 4thTTlsnjFo f0 | 11,470,484 | 60.6 | IP_W 27.2 % / ITX_W 36.8 % |

## Stage clocks by state, all clips (millions; key | other)

| candidate | SETUP+RESID | PAL | EDGE | IP_W | CFL | DQ | ITX_W | ADD | FIN | MIW |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| today | 0.87 \| 35.5 | 0.03 \| 0.0 | 14.75 \| 86.9 | 33.35 \| 184.8 | 1.24 \| 1.0 | 4.98 \| 95.9 | 22.45 \| 692.6 | 10.84 \| 357.6 | 1.30 \| 106.6 | 0.44 \| 712.3 |
| A1 dc16 | 0.87 \| 35.5 | 0.03 \| 0.0 | 14.75 \| 86.9 | 16.83 \| 100.2 | 1.24 \| 1.0 | 4.98 \| 95.9 | 22.45 \| 692.6 | 10.84 \| 357.6 | 1.30 \| 106.6 | 1.14 \| 712.9 |
| A2 dcrow | 0.87 \| 35.5 | 0.03 \| 0.0 | 14.75 \| 86.9 | 14.09 \| 91.3 | 1.24 \| 1.0 | 4.98 \| 95.9 | 22.45 \| 692.6 | 10.84 \| 357.6 | 1.30 \| 106.6 | 1.41 \| 713.1 |
| B ip8 | 0.87 \| 35.5 | 0.03 \| 0.0 | 14.75 \| 86.9 | 19.35 \| 108.4 | 1.24 \| 1.0 | 4.98 \| 95.9 | 22.45 \| 692.6 | 10.84 \| 357.6 | 1.30 \| 106.6 | 0.60 \| 712.4 |
| C extent | 0.87 \| 35.5 | 0.03 \| 0.0 | 14.75 \| 86.9 | 33.35 \| 184.8 | 1.24 \| 1.0 | 4.98 \| 95.9 | 15.90 \| 463.7 | 10.84 \| 357.6 | 1.30 \| 106.6 | 0.44 \| 712.3 |
| D fast32 | 0.87 \| 35.5 | 0.03 \| 0.0 | 14.75 \| 86.9 | 33.35 \| 184.8 | 1.24 \| 1.0 | 4.98 \| 95.9 | 17.51 \| 509.3 | 10.84 \| 357.6 | 1.30 \| 106.6 | 0.44 \| 712.3 |
| E dconly | 0.87 \| 35.5 | 0.03 \| 0.0 | 14.75 \| 86.9 | 33.35 \| 184.8 | 1.24 \| 1.0 | 4.98 \| 95.9 | 18.59 \| 565.3 | 10.84 \| 357.6 | 1.30 \| 106.6 | 0.44 \| 712.3 |
| F edge/2 | 0.87 \| 35.5 | 0.03 \| 0.0 | 7.38 \| 43.5 | 33.35 \| 184.8 | 1.24 \| 1.0 | 4.98 \| 95.9 | 22.45 \| 692.6 | 10.84 \| 357.6 | 1.30 \| 106.6 | 0.44 \| 712.3 |
| G1 miw row | 0.87 \| 35.5 | 0.03 \| 0.0 | 14.75 \| 86.9 | 33.35 \| 184.8 | 1.24 \| 1.0 | 4.98 \| 95.9 | 22.45 \| 692.6 | 10.84 \| 357.6 | 1.30 \| 106.6 | 0.44 \| 17.8 |
| G2 miw free | 0.87 \| 35.5 | 0.03 \| 0.0 | 14.75 \| 86.9 | 33.35 \| 184.8 | 1.24 \| 1.0 | 4.98 \| 95.9 | 22.45 \| 692.6 | 10.84 \| 357.6 | 1.30 \| 106.6 | 0.44 \| 17.8 |
| H add16 | 0.87 \| 35.5 | 0.03 \| 0.0 | 14.75 \| 86.9 | 33.35 \| 184.8 | 1.24 \| 1.0 | 4.98 \| 95.9 | 22.45 \| 692.6 | 3.86 \| 108.3 | 1.30 \| 106.6 | 0.44 \| 712.3 |
| X1 A2+B+C+D+E | 0.87 \| 35.5 | 0.03 \| 0.0 | 14.75 \| 86.9 | 11.42 \| 72.8 | 1.24 \| 1.0 | 4.98 \| 95.9 | 10.46 \| 280.4 | 10.84 \| 357.6 | 1.30 \| 106.6 | 1.41 \| 713.1 |
| X2 X1+F | 0.87 \| 35.5 | 0.03 \| 0.0 | 7.38 \| 43.5 | 11.42 \| 72.8 | 1.24 \| 1.0 | 4.98 \| 95.9 | 10.46 \| 280.4 | 10.84 \| 357.6 | 1.30 \| 106.6 | 1.82 \| 714.4 |
| X3 X1+G1+H | 0.87 \| 35.5 | 0.03 \| 0.0 | 14.75 \| 86.9 | 11.42 \| 72.8 | 1.24 \| 1.0 | 4.98 \| 95.9 | 10.46 \| 280.4 | 3.86 \| 108.3 | 1.30 \| 106.6 | 0.44 \| 17.8 |
| X4 X3+F | 0.87 \| 35.5 | 0.03 \| 0.0 | 7.38 \| 43.5 | 11.42 \| 72.8 | 1.24 \| 1.0 | 4.98 \| 95.9 | 10.46 \| 280.4 | 3.86 \| 108.3 | 1.30 \| 106.6 | 0.44 \| 17.8 |

## Later: the transform alone (K60-135, 2026-12-02)

`recon_whatif.py` takes `--base FILE` (the candidate file of the design on the card: `T_landed.json` for
u200-k4b490-5e4978b) and has rules for transform designs (pipelined engine pass, shortcuts for one coefficient and
for one row, more engines, unrolled networks). The breakdown of R_ITX_W, the ranking on 4thTTlsnjFo,
taras-YGehldC-PA and SwSsKM61Bi4 and what was built are in docs/itx-fast.md; candidates in
`tools/recon_candidates/itx/`.
