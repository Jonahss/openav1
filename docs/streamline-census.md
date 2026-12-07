# Streamline census: what serves the chip goal (WF-49, Ossipago run 27, 2026-12-07)

The goal since 2026-12-04: **4K60 on the delivered chip RTL, 45 nm first**; the FPGA card is the test bench. The
scoreboard is two numbers and a size: the clock the clips **need** (`tools/chip_buffer.py` on the card's per-frame clock
counters, k = 4 pictures of head start), the clock the RTL **reaches** (`bin/chip_synth.sh` + `tools/chip_figures.py`,
Nangate45), and the gate count and SRAM bits beside them.

This table lists every file in `bin/`, `tools/` (less the what-if candidate JSONs in `tools/recon_candidates/`) and
`docs/`, every step of the batch, nightly and gate, and every open ticket on the 4K@60 board, read at main 7654384.
Who uses a file was found by `git grep` of its base name over the whole repository (not the notes), plus atium's
crontab and the Pi's `~/.local/bin`; "no user" means no other file in the repository names it.

Marks:

- **chip**: produces or feeds the scoreboard (need, reach, gates), or measures clocks per frame / per block.
- **verify**: keeps the RTL correct (suites, gate, models, generators), or keeps the test bench (the card) working. Keep.
- **proxy**: served only the FPGA-fps proxy (fps at the card's clock, U200 LUTs / timing / layout). Retire or re-point.
- **dead**: no user and its purpose has ended (a replaced flow, a one-off). Candidate for removal.

Nothing here has been changed; section 6 is the list for step E.

## 1. bin/

| file | mark | users (git grep) | note |
|---|---|---|---|
| README.md | verify | memtwin.sh, env.sh | the launchers' guide; needs the chip steps (B, C) added |
| after_build.sh | verify | README | waits for an image pair, then card_measure on each; bench upkeep |
| batch.sh | verify | README, gate.sh, nightly_run.sh | the batch workflow; no chip step yet (part C); `images` builds an 80 + 90 MHz **pair**, the two clocks are a proxy habit (one image at the bench clock tests the RTL) |
| blk_gate.sh | verify | README | netlist replay of one chain block (FPGA netlist) |
| card_measure.sh | proxy + verify | README, after_build, batch, clips4k, dec, idle_measure, postroute.sh | programs an image and checks it bit-exact (verify), then the **1080p in_to_tree fps** (proxy: the C rows of the ledger); for a 4K image it runs clips4k.sh (chip input). Re-point: bit-exactness + clips4k only |
| chip_synth.sh | chip | docs/chip-*, build.sh, synth/chip/*, chip_* tools | the reach and the gate count |
| clips4k.sh | chip + proxy | README, card_measure, batch8-ranking, checkpoints README, perf_compare | the per-frame counter pass writes `~/measure4k/recon_<clip>_<image>.csv`, the input of the need (chip); the two unchecked passes per clip are the fps (proxy, cheap); the checked pass is verify |
| congest.sh | proxy | fpga/u200/congest.tcl | U200 congestion census (WF-34); FPGA routing only |
| crop_clip.sh | chip | whatif_frame.sh | small clips with a big clip's character, for clock-per-frame simulation |
| dec.sh | verify | README, docs, host decode.py | a stream to the 7-inch panel (bench, demo) |
| footprint.sh | proxy | docs/footprint.md, footprint.tcl | U200 LUT / CLB census (K60-146); chip area now comes from chip_figures |
| gate.sh | verify | README, batch, blk_gate, gate_record, docs, nightly | the gate rung: Vivado OOC netlist **for xcu200** replayed bit-exact. It checks the FPGA synthesis, not the chip one (see 4.3) |
| gate_record.sh | verify | README, gate.sh, gate_vec_census | gate step C |
| idle_measure.sh | proxy | README, card_measure | SIGSTOPs every job so the card's **fps** is read on an idle host; the per-frame clock counters the need uses do not depend on host load except through the host's byte push, which the chip doc already names a card artefact. Re-point or retire once the ledger stops carrying fps |
| image.sh | verify | README, batch, u200-bringup, postroute.sh | one U200 image through ramq; bench |
| memtwin.sh | verify | checkpoints csv/svg, reference-prefetch, memtwin README | the card's DDR4 path in xsim (K60-108); bench shell (rf_ddr_bridge). Not a chip figure: a chip's DRAM path is its own |
| nightly_main.sh | verify | README; atium cron `17 8 * * *` | the nightly on main |
| nightly_run.sh | verify | README, batch, nightly_main, docs | every nightly with its Builds ticket |
| ooc_synth.sh | verify | README, itx-fast, mc-floor | Vivado OOC of one module: catches a RAM built from flip-flops on the **FPGA**. chip_synth does the same job for the chip (`mems.tsv` lists every array and its class) |
| vk | verify | README, after_build, batch, gate, image, nightly_run | tracker hooks |
| whatif_frame.sh | chip | clips4k, docs, test_mc_rate, recon_whatif | one frame in simulation with the per-state profile: clocks per frame of a candidate |
| wt_setup.sh | verify | .gitignore, README, bisect_twin, nightly | worktree setup |

## 2. tools/

| file | mark | users (git grep) | note |
|---|---|---|---|
| argon_index.py | verify | none | an index of the Argon set's headers (2026-10-10); no caller, a standalone tool |
| bisect_twin.sh | verify | none | bisects the dec_host twin over commits; a debugging tool with no caller, keep |
| blk_census.py | chip | none | inter blocks by width (K60-153); **its docstring calls itself `mv_census.py` and describes the K60-145 census**, not what the file name and the commit say: one of the two is wrong |
| check_decl_order.py | verify | gate.sh, nightly, docs | |
| check_filter_chain.py | verify | filter-chain.md, filter_chain_model.py | |
| check_lf_stream.py | verify | filter-chain.md | |
| check_perf_names.py | verify | host_regs, nightly, perf_compare | |
| checkpoints/chart.py | proxy | checkpoints README | the fps-over-time chart (C/K lines at the card's clock). Re-point: the chip ledger (part B) |
| checkpoints/dump_place.tcl | proxy | checkpoints README, render_place | U200 placement picture per checkpoint |
| checkpoints/render_place.py | proxy | checkpoints README, dump_place | same |
| chip_buffer.py | chip | chip-figures, entropy-floor, mc-floor, mc_whatif | the need |
| chip_ends.py | chip | chip-clock, chip-figures | endpoints missing each clock, by block (docstring calls itself `ends_by_block.py`) |
| chip_figures.py | chip | chip_synth, chip docs, sta.tcl | reach, gates, memories |
| chip_memories.py | chip | chip-memories | |
| cmp_dump_refout.py | verify | test_dec_top, demo.sh | |
| cmp_stages.py | verify | none (model_stages.py names it in a comment) | compares TS_DUMP frame dumps stage by stage; test_dec_top.py still writes TS_DUMP |
| congest_paths.py | proxy | none | U200 congestion classes (WF-34) |
| dav1d_trace_patch.py | verify | NOTICE, README, bootstrap, tile_model, trace.sh | |
| decode.py | verify | fuzz_streams.sh, README | the standalone Python intra decoder (fuzz reference) |
| demo.sh | verify | vis-trace, demo README, test_dec_top | showcase demo |
| ent_census.py, ent_profile.py | chip | entropy-floor | clocks of the syntax side (K60-186) |
| equiv_rtl.sh | chip | chip-clock, chip-memories, rtl | yosys equivalence for chip-clock restructures |
| fetch_census.py | chip | crop_clip, reference-prefetch, blk_census, mc_census | reference traffic per frame from the model (DRAM bandwidth does not scale with the chip clock, so this stays) |
| footprint.py, footprint_mem.py | proxy | footprint.sh, footprint.md | U200 LUT census (K60-146) |
| frame_sim.sh | dead (removed, step E) | none | one 1080p frame with FBX 11 and **two** tile engines (the card geometry of 2026-11-19); `bin/whatif_frame.sh --card` does the same on the card's configuration and clips |
| fuzz_streams.sh | verify | README | |
| gate_block.sh | verify | blk_gate, code-tour, gate models README | |
| gate_in_list.txt | verify | gate.sh, packed-ref | |
| gate_vec_census.py | verify | gate.sh, gate_record | |
| gen_blk_tables.py, gen_cdf_map.py, gen_itx_lvl.py, gen_itx_unr.py, gen_mc_tables.py, gen_q_tables.py, gen_scan_rom.py, gen_spec_tables.py | verify | the rtl/tb files they emit | generators (gen_itx_unr is checked in the nightly) |
| gen_replay.py | verify | blk_gate, gate.sh, gate_block, gate models | |
| gen_stream.py | verify | README, obu_writer, tb tests, fuzz | |
| gen_y4m_motion.py | verify | nightly.sh | |
| gen_y4m_warp.py | dead | none | made `streams/inter/inter_warp_8bit.ivf` once (its commit); keep only if that stream is ever remade |
| host/build_hostlib.sh, host/hostlib.c, host/hostlib.py, host/xdma.py, host/decode.py, host/fbshow.py | verify | card_measure, clips4k, dec.sh, host_regs, ... | the card's host driver (bench) |
| host/peek_state.py | verify | none | reads a saved motion field off the card (bench debug, 2026-11-20); no caller |
| host/perf_budget.py | chip | batch8-ranking, chip-figures, chip_buffer, recon_whatif | per-frame clocks as a partition (the B_ sum is the frame clocks) |
| host/perf_classes.py | chip + proxy | README, clips4k, checkpoints README, blk_census, perf_budget, perf_worst | the class table: clocks (chip) and fps at the card clock (proxy columns) |
| host/perf_worst.py | chip | batch8-ranking | worst frames by clocks |
| host/show_stream.py | verify | none | what a stream's headers say; no caller (a standalone helper) |
| ila_diff.py | verify | test_dec_host_inter | |
| itx_breakdown.py, itx_sparse_levels.py | chip | itx-fast | clocks of the transform |
| lint_all.sh | verify | chip-clock, entropy-floor | |
| lockstep.sh, ls_mask_bank.sh | chip | chip-memories, tb/lockstep | equivalence of chip-clock / memory conversions |
| mc_cases.py | verify | test_mc_case | |
| mc_census.py, mc_gantt.py, mc_timeline.py, mc_whatif.py | chip | mc-floor, whatif_frame, tb | clocks of inter prediction |
| mem_by_module.py | proxy | motion-field-band, segment-map-band, ram_by_table | Vivado memory census by module; chip_memories.py is the chip's |
| memtwin/* (README, bridge_patterns, mk_bridge_v, mk_example, mk_sc, ooc_bridge, patch_top, probe_br, readch_patterns, run, smoke, synth_patterns, trace, twin_player) | verify | memtwin.sh | bench shell (see bin/memtwin.sh); mk_bridge_v writes fpga/u200/rf_ddr_bridge_v.v |
| model_stages.py | verify | test_dec_top | |
| nightly.sh, nightly_pool.sh, nightly_pool_test.sh | verify | nightly_run, batch, docs | |
| oracle-all.sh, oracle-diff.sh | verify | each other | dav1d vs libaom; reference sanity (2026-09-27) |
| perf_compare.py | chip | whatif_frame, test_dec_host_inter | simulation counters vs the card's, per frame |
| ram_by_table.py | proxy | 4k60-budget, segment-map-band | U200 BRAM / URAM by table |
| readch_census.py | chip | packed-ref, reference-prefetch, memtwin | reference read traffic (bandwidth) |
| recon_whatif.py | chip | many | reconstruction clocks for candidates |
| ref_fetch_lanes.py | verify | none | the HW8 writer's lane rule by enumeration (K60-153); goes when HW8 goes (off in the image and the chip build) |
| regress.sh | verify | README, bootstrap, nightly, ... | |
| scan_next_neighbour.py | chip | entropy-floor, coef_rd.sv | |
| stream_sim.sh | chip | none | a whole stream through dec_top alone at FBX 12, compared with dav1d (2026-11-19); no caller, but the one tool for a whole 4K stream in simulation |
| syn_busysum.py, syn_engines.py | chip | batch8-ranking, entropy-floor, tb | syntax-engine busy share in clocks |
| timing/near_crit.tcl, timing/nc_families.py | proxy | near-critical.md | U200 near-critical census (K60-163); chip_ends.py is the chip's |
| timing_census.py, timing_census.tcl | dead (removed, step E) | each other | U200 failing-path census of 2026-11-10/13, replaced by timing/near_crit.tcl + nc_families.py (every endpoint under a threshold, not only failing ones) |
| trace.sh | verify | test_msac, demo | |
| tx_census.py | chip | itx-fast, recon_whatif, ... | what the clips ask of the transform |
| u200_fails.py | proxy | none | negative-WNS clocks per U200 image (WF-34) |
| vcd2vec.py | verify | blk_gate, gate_record, gen_replay, ... | |
| vis_render.py | verify | vis-trace, dec_top | demo animation |
| warn_census.py | verify | msg_limit.tcl | the clean-pipeline rule for U200 builds |
| xcheck_frame/hdr/mvstack/recon/tile/trace.py | verify | regress.sh, tile_model, ... | model vs dav1d |
| xcheck_segid.py | verify | none | segment-id check against a dav1d trace (2026-10-19), not in regress.sh; a debugging tool |
| yuv2png.sh | verify | none | renders a TS_DUMP picture to PNG; no caller |

## 3. docs/

| file | mark | note |
|---|---|---|
| 4k60-budget.md | proxy | the per-stage budget "7.5 samples a clock at 100 MHz" (2026-11-13): the proxy's founding document (feedback_proxy_is_not_the_goal). List of what is wrong: section 6.3 |
| FUTURE.md | verify | general ideas list (2026-11-05); not read against the goal here |
| batch8-ranking.md | chip | ranking by clocks per frame (the `@ 90 MHz` fps columns are derived) |
| block-record.md | chip | design note (record width = area) |
| checkpoints/ (README, checkpoints.csv, checkpoints_4k.csv, clips_4k.csv, fps.svg/png, C01..C17 / K01..K18 layout PNGs) | proxy | the ledger in fps at the card clock with U200 utilisation and placement pictures. Re-point: a chip ledger (part B) beside it; the old rows stay as history |
| chip-clock.md, chip-figures.md, chip-memories.md, chip-memories-notes.tsv | chip | |
| code-tour.md | verify | |
| entropy-floor.md, mc-floor.md, intra-throughput.md, itx-fast.md, itx-fast-tables.md, itx-level-engine.md, recon-whatif.md, tx-census.md | chip | clocks per frame / per block |
| filter-chain.md | verify | the chain's design; its rate targets are in samples a clock at 100 MHz (proxy framing in the intro, design still valid) |
| footprint.md | proxy | U200 LUT census (K60-146) |
| frame-memory.md | verify | "Frame memory for the FPGA builds"; the chip's frame memory is item 14 of chip-figures |
| frame-state.md, inter-syntax.md, motion-field-band.md, segment-map-band.md, picture-memory.md, packed-ref.md, reference-prefetch.md, vis-trace.md | verify | design notes of built RTL |
| intrabc-window.md | dead? | no reference; describes the window build's intra block copy (2026-10-28); history |
| kv260-bringup.md | verify (history) | the KV260 flow is gone (no fpga/kv260); README.md, frame-memory.md, u200-bringup.md and build.tcl point to it |
| near-critical.md | proxy | U200 near-critical census (K60-163) |
| results/argon-rtl-2026-09-27.md, results/oracle-argon-2026-09-27.md | verify | dated results, history |
| spec-8.2-symbol-decoder.txt | verify | spec text extract |
| throughput-budget.md | proxy | first census (2026-10-23) at the card clock; superseded by 4k60-budget and then chip-figures |
| u200-bringup.md | verify | the bench |
| warnings/ (README, waivers, lint/, census-*.md) | verify | the clean-pipeline rule (U200 builds and lint) |
| (branch k60-lay) chip-layout.md | chip | after-placement figures (part D) |

## 4. Flow steps

### 4.1 Batch (`bin/batch.sh`)

| verb | mark | note |
|---|---|---|
| status, add, nightly, stop-nightly, land, standing | verify | |
| images | proxy + verify | an image **pair** at 80 and 90 MHz. The card needs one image to test the RTL; the second clock existed to chase FPGA timing and fps |
| (missing) chip check | chip | no step synthesises the changed modules for the chip (K60-189; part C adds it) |
| (missing) scoreboard row | chip | need / reach / gates are hand-run (K60-180; part B adds it) |

### 4.2 Nightly (`tools/nightly.sh`: 114 `run`/`runsh` lines, one of them only when the Argon set is missing; `nightly-next-7654384.txt` reads 113 PASS 0 FAIL, `DONE rc=0 2026-12-07T02:57:03+00:00`)

All suites are **verify**: they keep the RTL bit-exact. What the census shows about them against the delivered
configuration (chip_synth's `decoder`: FBX/FBY 12, TE 4, SB128 1, REF_RING 16, ITX_LANES 2, **ITX_UNROLL 1**, RCH2 1,
PK10 1, HW8 0, IP_LANES 4 by default):

- Suites for options **off in both the image and the chip build**: `HW8=1` (ref_fetch_hw8, ref_fetch_hw8_far,
  mc_filt_hw8, mc_lane_hw8, mc_lane_hw8_lat, dec_host_inter_hw8, ref_fetch_pk10_hw8, mc_lane_pk10_hw8, and the two
  `_rate` suites that set HW8=1), `IP_LANES=8` (ipred_unit_ip8, dec_top_small_ip8, dec_host_gen_ip8,
  dec_host_bd10_ip8), `CFL_LANES=8` (cfl_unit_el8). They test RTL that the product does not build. Retiring them goes
  with retiring the options in the RTL, which is outside this run (no RTL): listed for main Claw.
- **The delivered transform is tested less than the retired-in-practice one.** Most dec_host / dec_top suites run
  ITX_UNROLL=0 (the parameter's default); ITX_UNROLL=1, which the image and the chip build use, has 8 of the 114 lines
  (itx2d_unit_unroll, itx2d_unit_unroll_tw22, dec_top_small_unroll, dec_host_gen_unroll, dec_host_inter_unroll, dec_host_bd10_unroll,
  dec_host_inter_argon_unroll, dec_host_inter_bd10_pk10_rch2_unroll). Not changed here; a decision for main Claw
  (flip the default, or move the long suites to the delivered form).
- The dec_top suites use FRAME_URAM 0 (a simulation-only frame memory, by design, header of nightly.sh).

### 4.3 Gate (`bin/gate.sh`)

| step | mark | note |
|---|---|---|
| decl order check | verify | |
| A. Vivado OOC synthesis for xcu200 | verify (bench) | the netlist replayed is the FPGA's |
| B-D. harness, recordings, funcsim netlist under Verilator, six shards | verify | proves Vivado's netlist equals the RTL; says nothing about the chip netlist (yosys + ABC). A replay of the chip netlist is not in any flow |

### 4.4 Card (main Claw's)

| step | mark | note |
|---|---|---|
| card_measure 1080p clips, checked | verify | bit-exactness on the card |
| card_measure 1080p clips, unchecked fps | proxy | the C rows |
| clips4k counters pass (`recon_*.csv`) | chip | the need's input |
| clips4k unchecked passes | proxy | fps at 90 MHz |
| clips4k checked pass | verify | |
| idle_measure | proxy | for an fps reading on an idle host |

## 5. Open tickets on the 4K@60 board (57, read 2026-12-07 with `veans list --status todo|in-progress|in-review`)

Read from titles (and the description for K60-64, 130, 180, 182, 189). Not changed: the board is main Claw's.

| ticket | mark | note |
|---|---|---|
| K60-9 delete lf_top / cdef_top / lr_top, CHAIN | dead (done) | rtl/ has no lf_top / cdef_top / lr_top and dec_top.sv no `CHAIN`: the work looks done, the ticket open |
| K60-22 dec_host read-back under CHAIN | dead | names the CHAIN parameter, which no longer exists |
| K60-28 4K@60 budget in chip terms | chip | the root |
| K60-29 filters as a streaming chain: 7.5 samples a clock | proxy framing | 7.5 a clock is the 100 MHz budget; re-state in chip clocks per frame |
| K60-31 luma CDEF 11.5 clocks an 8x8 | chip | clocks per block |
| K60-32 self-guided restoration at rate | chip | |
| K60-34 flush to DDR at frame-wide rate | chip | |
| K60-35 frame memory for 3840 without the double clock + 512-bit DDR port | chip + bench | the double clock is chip-figures item 14; the 512-bit port is the FPGA shell's |
| K60-37 512-bit DDR port | proxy (bench shell) | the card's DDR port width |
| K60-38 frame memory off the 2x clock | chip | |
| K60-39 tile engines: four at 1.9 samples a clock | proxy framing | samples a clock at the card's clock |
| K60-41 inside one engine: 7.5 for 4K60 in one tile | proxy framing | 7.5 a clock = 100 MHz |
| K60-42, K60-43, K60-44 MC / transform / syntax throughput | chip | clocks |
| K60-46 gaps in the budget | proxy framing | the 100 MHz budget's gaps |
| K60-48 loop filter at higher levels | verify | coverage |
| K60-49 tile layouts outside YouTube | chip | requirement |
| K60-64 cleaning pass | verify | this run continues it |
| K60-83 4K60 budget doc wording | proxy | about docs/4k60-budget.md |
| K60-94 reference fetch is the bound (B_MC_FETCH 75 % at 80 MHz) | re-point | DRAM latency grows in clocks with the chip clock: needs re-measuring in chip terms |
| K60-97 recon_top streamed run starts with its request | chip | |
| K60-101 flush writes 64-byte beats on m_rf_axi | proxy (bench shell) | |
| K60-120 empty 4K frame within 1.33 M clocks | proxy framing | 1.33 M clocks = 16.7 ms at 80 MHz; at a 323 MHz chip it is 5.4 M |
| K60-121 stream input: host pushes 4 bytes a write | proxy (bench) | chip-figures: the host's byte supply is a card artefact |
| K60-130 worst frame beside fps | re-point | the chip ledger (part B) carries the worst frame in clocks |
| K60-135 u_itx 49k LUT ... leaner and faster | proxy framing | LUT and Rent are U200 figures; re-state in gates and chip clock |
| K60-139 frame memory port 16 samples wide (URAM banks) | chip | clocks per frame; the URAM banking is FPGA wording |
| K60-142 wide flush: rf_ddr_bridge write side | proxy (bench shell) | |
| K60-145 whole-sample MV census | chip | |
| K60-146 U200 LUT / CLB footprint | proxy | |
| K60-151 what holds the 1080p clip at 40 fps | proxy | 1080p fps |
| K60-153 realistic clip at 90 MHz: transform waits for inter | chip (clocks) | the "at 90 MHz" is the bench |
| K60-159 U250: eight tile engines | bench | needed for 8-column streams on a card; the chip question is K60-179 |
| K60-161 second reference fetch path for compound | chip | |
| K60-162 one read channel per fetcher | dead (done?) | RCH2 is built and in the standing image (ledger K17) |
| K60-164 packed 10-bit | dead (done?) | PK10 is built and in the image (ledger K18) |
| K60-165 unrolled inverse transform | dead (done?) | ITX_UNROLL is built and in the image (ledger K18) |
| K60-166 batch 8 ranking | chip | |
| K60-176 engines side by side | chip | |
| K60-179 time-shared engines | chip | |
| K60-180 scoreboard in chip terms | chip | part B |
| K60-181 requirement in Annex E terms | chip | |
| K60-182 datasheet table | chip | part B's ledger is its input |
| K60-184, K60-185, K60-186, K60-193, K60-195, K60-196 | chip | |
| K60-187 1080p on 130 nm | chip | |
| K60-188 cfl.sv 12 DSP | proxy framing | DSP count is the FPGA's; re-state in gates |
| K60-189 chip clock is a merge check | chip | part C |
| K60-190 u200-b8c80 failed hold | proxy | the 80 MHz half of an image pair |
| K60-191, K60-192 coverage | verify | |
| K60-194 MC: no hold of the V side | chip | |

## 6. For step E (retire) and for main Claw

### 6.1 Retired in this run (step E, one commit each)

- tools/timing_census.py + tools/timing_census.tcl: replaced by tools/timing/near_crit.tcl + nc_families.py.
- tools/frame_sim.sh: replaced by `bin/whatif_frame.sh --card`.

The first draft of this census (commit 1fdbcff) marked eight more tools dead from "no user in the repository". Read
again before deleting, they still work and still have a purpose, so they are listed instead (6.2): a tool nobody
calls is not the same as a tool nobody needs.

### 6.2 Listed, not deleted

- No caller, still working: tools/argon_index.py, cmp_stages.py and yuv2png.sh (read TS_DUMP output, which
  test_dec_top.py still writes), xcheck_segid.py, stream_sim.sh (the one whole-4K-stream simulation),
  host/show_stream.py, host/peek_state.py, bisect_twin.sh, gen_y4m_warp.py (remakes a test stream).
- Goes with an RTL option (no RTL in this run): ref_fetch_lanes.py and the HW8 suites; the IP_LANES=8 and
  CFL_LANES=8 suites.
- FPGA bench upkeep that main Claw may still want while images are built (K60-190 is open): tools/u200_fails.py,
  congest_paths.py, bin/congest.sh, the footprint tools, timing/near_crit.tcl.
- Proxy steps of the card flow (main Claw's; I cannot test them, they program the card): the 1080p passes of
  card_measure.sh, the unchecked passes of clips4k.sh, idle_measure.sh, the 80 + 90 MHz image pair.
- docs/kv260-bringup.md, docs/intrabc-window.md, docs/throughput-budget.md: history; tools/blk_census.py's docstring
  names another tool.

### 6.3 What is wrong in docs/4k60-budget.md (for main Claw to rewrite; not rewritten here)

Read at 7654384 (283 lines, dated 2026-11-13, last changed 627fae2 2026-11-20). Line numbers are that file's.

1. **The requirement is stated in the card's clock** (l. 12: "4K60 needs **7.5 at 100 MHz**, 6.0 at 125 MHz, 3.7 at
   200 MHz") and l. 13 "A clock step gives at most its own ratio" assumes the FPGA's clock ceiling. The chip reaches
   370 MHz before layout (`~/chip/decoder-nangate45-7654384`, `tools/chip_ends.py ... 1.0`: worst block
   `u_dec/u_ts/g_e[*].u_ts/u_lr | 2.703 | 370`). The requirement is clocks per frame against the chip clock with k
   pictures of buffer (`tools/chip_buffer.py`), not samples a clock at 100 MHz.
2. **Every per-stage target is the 100 MHz one.** l. 79-81 (1.9 a clock per engine with four engines, 7.5 frame-wide)
   and the "needed at 100 MHz" column of the per-stage table (l. 100-109). Arithmetic: at the 370 MHz the RTL reaches,
   746.5 M samples a second is 2.0 samples a clock frame-wide and 0.50 per engine with four; at the 323 MHz 4thTT
   needs (k = 4) it is 2.3 and 0.58. Average rates hide the worst frame, which the buffer model handles.
3. **"Today" is 1080p C14** (21.3 fps, 0.66 samples a clock, before the chain): the table is three weeks and many
   images old; the current per-frame clocks are in `~/measure4k/recon_*_u200-bac90-7654384.csv`.
4. **Memory section (l. 167-181) counts FPGA resources**: UltraRAMs (556 of 960, "does not fit"), "runs at twice the
   clock ... the tightest timing family on the card", "64 bits at 100 MHz". On a chip the frame stores are SRAM bits
   (270 Mbit whole decoder in chip-figures) and the double clock is chip-figures' item 14. The DRAM bandwidth
   arithmetic (1.5 to 2.5 G samples a second read plus 746.5 M written) does carry over: restate it in bytes a second,
   independent of the decoder clock.
5. **Logic in LUT / block RAM / DSP** (l. 179-181, Count 1 and Count 2, l. 206-283): U200 capacity questions. The chip
   measure is NAND2-eq and SRAM bits (chip-figures).
6. **Ranking (l. 183-195)**: item 3 prices tile engines in FPGA area; item 5 "a step to 110 to 125 MHz ... 200 MHz is
   not assumed" is the FPGA's clock; the chip's clock is measured.
7. **Missing**: the worst frame and the display buffer (Jonah 2026-12-04: "no picture late with k pictures of head
   start"), the per-process table (K60-182), the Annex E requirement (K60-181).

docs/throughput-budget.md (2026-10-23) has the same framing at 1080p and is superseded twice; a pointer to
chip-figures at its top would do.
