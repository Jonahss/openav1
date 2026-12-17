#!/usr/bin/env bash
# Nightly regression (run from cron on the batch host): RTL syntax decoder on generated streams, the full decoder
# on generated frames, and the corpus through the whole RTL pipeline compared with dav1d's pictures (model-free).
# Writes logs/nightly-<date>.txt with one line per suite and exits non-zero on any failure.
# Two decoder forms are in here on purpose (2026-11-22): the dec_top suites (corpus, Argon features, dec_inter*) use the
# plain whole-picture frame memory (FRAME_URAM = 0), a test harness that simulates fast and is never built for the card;
# the dec_host suites use the card's form (UltraRAM windows, DDR areas), which the gate and the card runs check further.
# Usage: [NIGHTLY_ONLY=regex] tools/nightly.sh [tag]   (needs bootstrap.sh done and refout/ populated by tools/regress.sh once)
set -uo pipefail
cd "$(dirname "$0")/.."
source env.sh
tag="${1:-$(date +%Y-%m-%d)}"
out="logs/nightly-$tag.txt"
mkdir -p logs
: > "$out"
rc=0
# NIGHTLY_PAR=<n> (default 1: one suite after another, as before): up to n suites at the same time, each with its own
# build directory (TS_BUILD_TAG = the suite's name). The lines of the result file then come in the order the suites
# finish; rc is counted from the FAIL lines at the end. The suites were sequential from habit and from the days the
# CPU ran hot; 22 of them took 3.4 h on a 64-thread machine (2026-11-11).
PAR=${NIGHTLY_PAR:-1}
slot() { [[ $PAR -gt 1 ]] || return 0; while (( $(jobs -rp | wc -l) >= PAR )); do sleep 2; done; }
# NIGHTLY_PAR is also the number of simulator processes at a time (2026-11-26, WF-18 / WF-28). runsh starts a process per
# shard inside its one suite slot (dec_inter: 17), so with only the suites counted a run could hold many more processes
# than NIGHTLY_PAR and than the width ramq gave it. Each process (a run suite, a runsh build, a runsh shard) takes a token
# from a pool of NIGHTLY_PAR before it starts and puts it back when it ends. A process never holds more than one token,
# so the pool cannot deadlock. (A build still runs make -j4.) Since 2026-11-27 the waiter expecting the longest run takes
# the next token (tools/nightly_pool.sh), from the process times of earlier runs, which every run records in
# logs/nightly-<tag>-times.txt (passed processes only, keyed by what they run: 2026-11-28, WF-31).
source tools/nightly_pool.sh
pool_init "$PAR" "logs/nightly-$tag-times.txt"
run() {
  [[ -n "${NIGHTLY_ONLY:-}" && ! "$1" =~ ${NIGHTLY_ONLY} ]] && return 0
  if [[ $PAR -gt 1 ]]; then slot; local n="$1"; shift; ( run_one "$n" TS_BUILD_TAG="$n" "$@" ) & sleep 1
  else run_one "$@"; fi
}
runsh() {
  [[ -n "${NIGHTLY_ONLY:-}" && ! "$1" =~ ${NIGHTLY_ONLY} ]] && return 0
  if [[ $PAR -gt 1 ]]; then slot; local n="$1"; shift; ( runsh_one "$n" TS_BUILD_TAG="$n" "$@" ) & sleep 1
  else runsh_one "$@"; fi
}
run_one() {  # name, env..., -- command  (NIGHTLY_ONLY=<regex> runs just the suites whose name matches: reruns after a fix)
  local name="$1"; shift
  [[ -n "${NIGHTLY_ONLY:-}" && ! "$name" =~ ${NIGHTLY_ONLY} ]] && return 0
  local t0=$(date +%s)
  local log="logs/nightly-$tag-$name.log"
  # Every step is capped (NIGHTLY_STEP_TIMEOUT seconds, default 4 h; the longest step, dec_inter, takes ~2.7 h): on
  # 2026-10-31 a hung simulation (test4592, intrabc at the top edge) held argon_features for 10.5 h and the rest of
  # the night with it. SIGINT lets cocotb print what it had; the FAIL line says it was a timeout.
  local step_rc=0 t1
  tok_get "$(expect "$name" -)"; t1=$(date +%s)
  timeout --signal=INT --kill-after=60 "${NIGHTLY_STEP_TIMEOUT:-14400}" env "$@" > "$log" 2>&1 || step_rc=$?
  # a bench of several tests exits 0 and prints an OK line for each test that passed: cocotb's summary line is what
  # says none failed (BUG-43, 2026-12-02: TESTS=3 PASS=2 FAIL=1 with two OK lines was counted PASS)
  grep -qE "TESTS=[0-9]+ PASS=[0-9]+ FAIL=[1-9]" "$log" && step_rc=1
  local rec_rc=$step_rc; grep -q "OK:" "$log" || rec_rc=1
  tok_put; record "$name" - $(( $(date +%s) - t1 )) $rec_rc
  if [[ $step_rc -eq 0 ]] && grep -q "OK:" "$log"; then
    printf "PASS %-22s %5ss  %s\n" "$name" "$(( $(date +%s) - t0 ))" "$(grep -o 'OK: {.*}' "$log" | tail -1 | cut -c1-140)" >> "$out"
  else
    local why
    if [[ $step_rc -eq 124 || $step_rc -eq 137 ]]; then why="TIMEOUT after ${NIGHTLY_STEP_TIMEOUT:-14400}s: $(grep -E '^\[rc\]' "$log" | tail -1 | cut -c1-120)"
    else why=$(grep -m1 'AssertionError\|%Error' "$log" | cut -c1-160); [[ -n "$why" ]] || why=$(grep -oE 'TESTS=[0-9]+ PASS=[0-9]+ FAIL=[1-9][0-9]*' "$log" | tail -1); fi
    printf "FAIL %-22s %5ss  %s\n" "$name" "$(( $(date +%s) - t0 ))" "$why" >> "$out"
    rc=1
  fi
}
# runsh: like run, but the streams of TS_IVF are split round-robin over NIGHTLY_SHARDS processes (default 4) after one
# build (TS_BUILD_ONLY=1), each shard in its own run directory (TS_TEST_DIR). The suites that loop over many streams
# (dec_inter 3 h, corpus_full_rtl 2 h, argon_features 1 h) were the nightly's wall; 2026-11-07. PASS needs every shard OK.
#   runsh name [SHARDS=n] env... TS_IVF="a,b,c" python tb/runner.py top [test]
# SHARDS=n: this suite's number of round-robin shards (default NIGHTLY_SHARDS, 4). A stream written "path@a-b" or "path@a-"
# runs in a process of its own with TS_FRAMES=a..b (a- = from a to the stream's end); the other frames of that process are
# decoded by the model only, so a long stream is cut into frame ranges (2026-11-20, WF-18: dec_inter's and dec_host_band's
# longest streams were each over an hour in one process). The model-compare tests take TS_FRAMES (test_dec_inter,
# test_dec_host_inter), and test_dec_top's model-free mode for streams of intra frames only; the ranges of a stream must start at 0, each start at the frame where the one before it ends
# (they overlap by one frame) and end open: checked before the build. The overlap (2026-11-26, WF-18): the first RTL frame
# of a process runs on what the model left (reference pictures and the motion-field / segment-map / CDF areas packed by
# the testbench, a decoder fresh from reset), not on what the RTL's previous frame left, so the hand-over k-1 -> k is
# exercised only where frame k-1 runs on the RTL in the same process; with the overlap every consecutive pair does.
runsh_one() {
  local name="$1"; shift
  [[ -n "${NIGHTLY_ONLY:-}" && ! "$name" =~ ${NIGHTLY_ONLY} ]] && return 0
  local t0=$(date +%s) n=${NIGHTLY_SHARDS:-4} envs=() ivf="" cmd=()
  while [[ $# -gt 0 ]]; do case "$1" in SHARDS=*) n="${1#SHARDS=}";; TS_IVF=*) ivf="${1#TS_IVF=}";; python) cmd=("$@"); break;; *) envs+=("$1");; esac; shift; done
  IFS=, read -r -a all <<< "$ivf"
  local e p r a b bad="" k
  declare -A nextf=()
  for e in "${all[@]}"; do
    if [[ "$e" == *@* ]]; then
      p=${e%@*}; r=${e##*@}; a=${r%-*}; b=${r#*-}
      [[ "$r" =~ ^[0-9]+-[0-9]*$ && "${nextf[$p]:-0}" == "$a" && ( -z "$b" || "$b" -gt "$a" || "$a" -eq 0 ) ]] || bad="$bad $e"
      [[ -n "$b" ]] && nextf[$p]=$b || nextf[$p]=open
    fi
  done
  for k in "${!nextf[@]}"; do [[ "${nextf[$k]}" == open ]] || bad="$bad $k(not open-ended)"; done
  if [[ -n "$bad" ]]; then printf "FAIL %-22s %5ss  frame ranges: %s\n" "$name" 0 "$bad" >> "$out"; rc=1; return; fi
  pool_plan "$n" "${all[@]}"                                       # plan_ivf / plan_frames / plan_key, one per process
  local log="logs/nightly-$tag-$name.log" step_rc=0 first="${all[0]%@*}" t1
  tok_get "$(expect_build "$name" "${plan_key[@]}")"; t1=$(date +%s)
  env "${envs[@]}" TS_IVF="$first" TS_BUILD_ONLY=1 "${cmd[@]}" > "$log" 2>&1 || step_rc=$?
  tok_put; record "$name" b $(( $(date +%s) - t1 )) $step_rc
  if [[ $step_rc -ne 0 ]]; then printf "FAIL %-22s %5ss  build: %s\n" "$name" "$(( $(date +%s) - t0 ))" "$(grep -m1 '%Error' "$log" | cut -c1-140)" >> "$out"; rc=1; return; fi
  local i pids=()
  n=${#plan_ivf[@]}
  for ((i = 0; i < n; i++)); do
    mkdir -p "logs/shards/$tag-$name-$i"
    ( tok_get "$(expect "$name" "${plan_key[i]}")"; t1=$(date +%s)
      timeout --signal=INT --kill-after=60 "${NIGHTLY_STEP_TIMEOUT:-14400}" env "${envs[@]}" TS_IVF="${plan_ivf[i]}" ${plan_frames[i]:+TS_FRAMES=${plan_frames[i]}} TS_TEST_DIR="$PWD/logs/shards/$tag-$name-$i" "${cmd[@]}" > "$log.$i" 2>&1; r=$?
      rec_rc=$r; grep -q "OK:" "$log.$i" || rec_rc=1
      tok_put; record "$name" "${plan_key[i]}" $(( $(date +%s) - t1 )) $rec_rc; exit $r ) &
    pids+=($!); sleep 2
  done
  local fails=0 oks="" nf total=0 bad failed=""
  for ((i = 0; i < n; i++)); do
    bad=0
    wait "${pids[i]}" || bad=1
    grep -q "OK:" "$log.$i" || bad=1
    nf=$(grep -o 'OK: {.*}' "$log.$i" | tail -1 | grep -oE "'frames': [0-9]+" | grep -oE '[0-9]+')
    [[ -n "${plan_frames[i]}" && "${nf:-0}" -eq 0 ]] && bad=1     # a frame range that ran no frame on the RTL is not a pass
    fails=$((fails + bad))                                         # a shard counts once ("29 of 17 shards failed", 2026-11-26)
    [[ $bad -eq 1 ]] && failed="$failed,$i${plan_frames[i]:+@${plan_frames[i]%%,*}-${plan_frames[i]##*,}}"
    oks="$oks $i:${nf:-FAIL}"; total=$((total + ${nf:-0}))
  done
  if [[ $fails -eq 0 ]]; then printf "PASS %-22s %5ss  OK: %d shards, frames per shard:%s (%d frames)\n" "$name" "$(( $(date +%s) - t0 ))" "$n" "$oks" "$total" >> "$out"
  else local why; why=$(grep -h -m1 'AssertionError\|%Error\|fatal' "$log".[0-9]* | head -1 | cut -c1-150); printf "FAIL %-22s %5ss  %d of %d shards failed (%s): %s\n" "$name" "$(( $(date +%s) - t0 ))" "$fails" "$n" "${failed#,}" "$why" >> "$out"; rc=1; fi
}
# identifiers used before their declaration: Verilator accepts them, Vivado makes implicit 1-bit nets (2026-11-09: mc_filt's
# v_hold was tied to 0 in three netlists while every suite and gate rung passed)
run decl_order         bash -c 'python3 tools/check_decl_order.py rtl/*.sv && echo "OK: {decl_order: clean}" || { echo "%Error: identifiers used before their declaration"; exit 1; }'
run perf_names         bash -c 'python3 tools/check_perf_names.py && echo "OK: {perf_names: match}" || { echo "%Error: host_regs state names differ from recon_top enums"; exit 1; }'
# the intra predictor vs tb/intra_model.py: every mode, size, angle, 8/10 bit, edge filter / upsampling, groups placed in
# the run of 16 samples, each block held to the R_IP_W rule of tools/recon_candidates/ip/built_ip<lanes>.json (K60-172;
# the bench was in no suite until 2026-12-05). _ip8: the eight-lane build (IP_LANES = 8)
run ipred_unit         IPRED_ITERS=3000 python tb/runner.py ipred
run ipred_unit_ip8     IP_LANES=8 IPRED_ITERS=3000 IPRED_SEED=2 python tb/runner.py ipred
run warp_setup_unit   WS_ITERS=3000 python tb/runner.py warp_setup   # warp parameters and shear vs tb/recon_model.py, local and global (the bench was in no suite until K60-183)
run cfl_unit           CFL_ITERS=400 python tb/runner.py cfl   # chroma from luma vs tb/intra_model.py
run cfl_unit_el8       CFL_LANES=8 CFL_ITERS=400 python tb/runner.py cfl   # the 8-pixel emit (rtl/cfl.sv EL = 8; the decoder builds 4)
run itx2d_unit         ITX2D_ITERS=12 python tb/runner.py itx2d   # the 2D inverse transform vs the spec model, all 19 sizes; every block's clocks vs the cost rule of tools/recon_whatif.py (K60-135; the bench was in no suite before)
# ITX_UNROLL = 1 (K60-165): the unrolled engine (rtl/itx_unr.sv, generated by tools/gen_itx_unr.py), a vector a clock.
# itx_unr_gen: the generator's own check and the file in git against its output; itx_unr_unit: the engine alone, back-to-back
# vectors; itx2d_unit_unroll: the 2D block with it, clocks vs tools/recon_candidates/itx/f1_rtl_itx2d_unroll.json;
# _tw22: both at the decoder's word width (recon_top's TW; the 12-bit depths need it, the benches' default is 20)
run itx_unr_gen        bash -c 'python3 tools/gen_itx_unr.py --check && python3 tools/gen_itx_unr.py | cmp - rtl/itx_unr.sv && echo "OK: {itx_unr: generated file matches}" || { echo "%Error: rtl/itx_unr.sv is not what tools/gen_itx_unr.py emits, or its check failed"; exit 1; }'
run itx_unr_unit       python tb/runner.py itx_unr
run itx_unr_unit_tw22  ITX_TW=22 ITX_FUZZ_SEED=2 python tb/runner.py itx_unr
run itx2d_unit_unroll  ITX_UNROLL=1 ITX2D_ITERS=12 python tb/runner.py itx2d
run itx2d_unit_unroll_tw22 ITX_UNROLL=1 ITX_TW=22 ITX2D_ITERS=12 ITX2D_SEED=2 python tb/runner.py itx2d
run itx2d_unit_tw22    ITX_TW=22 ITX2D_ITERS=12 ITX2D_SEED=2 python tb/runner.py itx2d
run lf_edge_unit       TS_SEEDS=2,3,7,8,20,47,70 TS_W=192 TS_H=160 python tb/runner.py lf_edge   # the deblocking edge decision (apply, size, strength) vs lf_model, every position of every plane
run lf_edge_inter      TS_LF_VEC="$PWD/tb/vectors/lf_edge_inter" python tb/runner.py lf_edge   # six inter frames of Argon test47 / test6491 / test11 dumped by dec_inter_lr (TS_LF_VEC_OUT): reference and mode deltas, the skip-and-inter rule
run lf_filt_chroma     LFF_PIPE=1 LF_CHROMA_ONLY=1 python tb/runner.py lf_filt   # the chroma-only build (LUMA = 0)
run lf_stream_chroma   LF_CHROMA_ONLY=1 TS_SEEDS=2,3,7,20,47,70 TS_W=192 TS_H=160 python tb/runner.py lf_stream   # the chroma-only stage on the chroma planes
run lf_stream_short    TS_SEEDS=2,3,7,20,47 TS_W=192 TS_H=136 python tb/runner.py lf_stream   # a last band of two luma block rows (one chroma row in 4:2:0): bands shorter than the stage's pipeline
run lf_stage_short     TS_SEEDS=2,3,7,20 TS_W=176 TS_H=136 python tb/runner.py lf_stage_tb_top test_lf_stage
run lf_stage_unit      TS_SEEDS=2,3,7,20,47,70 TS_W=192 TS_H=160 python tb/runner.py lf_stage_tb_top test_lf_stage   # mi_store + lf_feed + lf_edge + lf_stream vs lf_model: the deblock stage with nothing supplied but what the decoder has
run cdef_dir_unit      python tb/runner.py cdef_dir         # the CDEF direction search of the streaming chain vs cdef_model
# the frame memories against a Python picture (tb/test_frame_mem_uram.py): the double-pumped UltraRAM with the chroma lane's ports,
# the same in four column-phase banks with ports 16 samples wide (K60-139), and the simulation model with the same wide ports
run frame_mem_pc_unit  FBX=9 FBY=9 FM_ITERS=20000 FM_SEED=1 python tb/runner.py frame_mem_uram_pc test_frame_mem_uram
run frame_mem_w_unit   FBX=9 FBY=9 FM_ITERS=20000 FM_SEED=2 python tb/runner.py frame_mem_uram_w test_frame_mem_uram
run frame_mem_model    FBX=9 FBY=9 FM_ITERS=20000 FM_SEED=3 python tb/runner.py frame_mem test_frame_mem_uram
run cdef_stream_unit   TS_IVF="$PWD/streams/synth/natural_lf_cdef_8bit.ivf,$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf,$PWD/streams/synth/screen_8bit.ivf,$PWD/streams/synth/synth_8bit.ivf" python tb/runner.py cdef_stream   # the streaming CDEF stage (luma) vs cdef_model, band by band
run cdef_stream_inter  TS_CDEF_VEC="$PWD/tb/vectors/cdef_stream_inter" python tb/runner.py cdef_stream   # six inter frames dumped by dec_inter_lr (TS_CDEF_VEC_OUT): unfiltered blocks
run cdef_stream_fmt    TS_SEEDS=3,23,25,43,35 TS_W=128 TS_H=96 python tb/runner.py cdef_stream   # generated 4:4:4 and 4:2:2 frames where CDEF changes the chroma planes (8 / 10 / 12 bit)
run cdef_stream_nl4  CDEF_NL=4 TS_SEEDS=3,23,25,43,35 TS_W=128 TS_H=96 python tb/runner.py cdef_stream   # the chroma planes' 4-lane build (K60-146): 4:2:2 at full rate, 4:4:4 lines in two halves
run cdef_stream_444   CDEF_NL=4 TS_FMT=444 TS_SEEDS=3,5,8,11,23 TS_W=132 TS_H=100 python tb/runner.py cdef_stream   # the same on 4:4:4 frames only (33 4x4 columns: a right half outside the plane)
run cdef_stream_real4 CDEF_NL=4 TS_IVF="$PWD/streams/synth/natural_lf_cdef_8bit.ivf,$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf,$PWD/streams/synth/screen_8bit.ivf" python tb/runner.py cdef_stream   # 4:2:0 chroma of real streams
run cdef_str_unit      python tb/runner.py cdef_str         # the CDEF block parameters (direction, strengths, shifts) vs cdef_model
run cdef_row_unit      python tb/runner.py cdef_row         # the CDEF line filter (8 lanes) of the streaming chain vs cdef_model
run cdef_row_4         CR_N=4 python tb/runner.py cdef_row   # the 4-lane build (4:2:0 chroma lines)
run fc_rstore_unit     python tb/runner.py fc_rstore        # the chain's row store (block-organised mirror of reconstruction's writes) vs a plain picture: lane writes, the ring, three readers
run fc_out_unit        python tb/runner.py fc_out           # the chain's line segments into two frame-memory write ports vs a plain picture: every group once, the hold against overflow
run sr_stream_unit     SR_BANDS=200 python tb/runner.py sr_stream   # super-resolution for the chain (line segments upscaled column by column) vs superres_model: every denominator, both segment widths, back-pressure
run fc_plane_sr        FC_SR=1 TS_SEEDS=3,5,7,9,11,13,41,42 python tb/runner.py fc_plane_tb_top test_fc_plane   # one plane of the chain on frames taken as super-resolution frames (a denominator and fresh restoration units drawn per frame)
run fc_top_sr          FC_SR=1 TS_SEEDS=2,3,4,5,6,7,8,9 python tb/runner.py fc_top_tb_top test_fc_top
run fc_top_sr_odd      FC_SR=1 TS_SEEDS=41,42,43,44,45,46 TS_W=133 TS_H=99 python tb/runner.py fc_top_tb_top test_fc_top
run fc_plane_unit      TS_SEEDS=3,5,7,9,11,13 python tb/runner.py fc_plane_tb_top test_fc_plane   # one plane of the chain (deblock -> CDEF -> restoration, mi_store + block memory) vs the three models, and with deblocking and CDEF switched off
run fc_plane_odd       TS_SEEDS=41,42,43,44,45,46,47,48 TS_W=133 TS_H=99 python tb/runner.py fc_plane_tb_top test_fc_plane   # odd picture sizes: plane and unit rounding, 4:2:0 chroma restoration
run fc_plane_real      TS_IVF="$PWD/streams/synth/natural_lf_cdef_lr_8bit.ivf,$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf,$PWD/streams/synth/screen_8bit.ivf,$PWD/streams/synth/synth_8bit.ivf" python tb/runner.py fc_plane_tb_top test_fc_plane
run fc_top_unit        TS_SEEDS=2,3,4,5,6,7,8,9,10,11,12,13 python tb/runner.py fc_top_tb_top test_fc_top   # the chain for all planes at once (luma's CDEF directions handed to chroma inside) vs the three models
run fc_top_odd         TS_SEEDS=41,42,43,44,45,46,47,48 TS_W=133 TS_H=99 python tb/runner.py fc_top_tb_top test_fc_top
run fc_top_real        TS_IVF="$PWD/streams/synth/natural_lf_cdef_lr_8bit.ivf,$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf,$PWD/streams/synth/natural_lf_cdef_8bit.ivf,$PWD/streams/synth/screen_8bit.ivf,$PWD/streams/synth/synth_8bit.ivf,$PWD/streams/synth/natural_lf_only_8bit.ivf" python tb/runner.py fc_top_tb_top test_fc_top
run lr_wiener_unit     python tb/runner.py lr_wiener_tb_top test_lr_wiener   # the Wiener line modules (8 lanes) of the streaming chain vs lr_model
run lr_wiener_4        LW_N=4 python tb/runner.py lr_wiener_tb_top test_lr_wiener
run lr_sgr_ab_unit     python tb/runner.py lr_sgr_ab        # a2 / b2 of a self-guided box position vs lr_model (20,000 fuzzed boxes)
run lr_stage_unit      LS_ITERS=40 LS_SEED=3 python tb/runner.py lr_stage_tb_top test_lr_stream   # the same stage with its boundary line store (lr_bstore) fed the deblock stage's blocks
run lr_stream_unit     LS_ITERS=40 python tb/runner.py lr_stream   # the streaming restoration stage (Wiener, self-guided and no-restoration units) vs lr_model on made-up pictures: stripes, units, borders, bands
run lf_filt_unit       python tb/runner.py lf_filt          # the deblocking sample filter of the streaming chain vs lf_model (one line across an edge)
run lf_filt_pipe       LFF_PIPE=1 python tb/runner.py lf_filt   # the same filter in its two-stage form (PIPE = 1): outputs from the stage registers alone
run lf_stream_unit     TS_SEEDS=2,3,7,8,9,10,20,47,70 TS_W=192 TS_H=160 python tb/runner.py lf_stream   # the streaming deblock stage vs lf_model, band by band (seeds 7, 20, 47, 70: samples that depend on the last column's vertical edge)
run edge_line_unit     python tb/runner.py edge_line        # the unfiltered last-line copy (intra edge reads; LF a row earlier) vs a model
run ref_fetch_unit     python tb/runner.py ref_fetch        # the reference fetch engine vs the model: requests, rows, patch words (in no suite until 2026-11-28)
run mc_filt_unit       python tb/runner.py mc_filt          # the motion-compensation filter vs the model: fuzz + back-to-back (overlapped) runs
# a prediction lane (its own fetch + filter, strip FIFO, run queue, writer) vs the model with the picture in the AXI memory:
# chasing runs behind the real fetch writer, warp and scaled runs, 8-bit and 16-bit samples (K60-153; the lane had no bench)
run mc_lane_unit       python tb/runner.py mc_lane
# HW8 = 1 (K60-153): eight patch words a cycle from the fetch writer, through the patch store and the horizontal pass.
# _far: fetch windows far outside the picture (every lane clamps); _lat: a memory that answers 32 clocks late with 16 reads
# in flight, so the writer runs at its full rate and the filter chases it; dec_host_inter_hw8: the card's form with the
# parameter passed down (inter streams, OBMC: the shared patch port of recon_top's own lane)
run ref_fetch_hw8      HW8=1 python tb/runner.py ref_fetch
run ref_fetch_hw8_far  HW8=1 RF_FAR=1 python tb/runner.py ref_fetch
run mc_filt_hw8        HW8=1 python tb/runner.py mc_filt
run mc_lane_hw8        HW8=1 python tb/runner.py mc_lane
run mc_lane_hw8_lat    HW8=1 TS_AXI_LAT=32 TS_AXI_OUT=16 python tb/runner.py mc_lane
run pal_ctx_unit       python tb/runner.py pal_ctx          # the palette colour context (a case analysis since K60-183) vs the specification's procedure, all 2048 inputs
run ev_store_unit      python tb/runner.py ev_store         # the deep event / block-record store: filled, wrapped, every event out in order (K60-202)
run coef_top_unit      python tb/runner.py coef_top         # coef_rd with its sequencer and CDF store vs the model's coeffs(), and its coefficient store popped beside the pushes (K60-201; K60-184's reads beside writes until then)
run mv_mem_unit        python tb/runner.py mv_mem           # the motion-info memory vs a clock-by-clock model: the written bitmap's registered reads (K60-184), lookups beside writes, clears beside fills, resets
run tile_syntax_plain  TS_SCREEN=0 TS_SEEDS=12 python tb/runner.py tile_syntax
run tile_syntax_screen TS_SCREEN=1 TS_SEEDS=24 python tb/runner.py tile_syntax
# the whole decoder: every frame under the frame sequencer, the streaming filter chain behind the tiles (docs/filter-chain.md)
run dec_top_small      TS_SEEDS=12 python tb/runner.py dec_top
run dec_top_large      TS_SEEDS=101,102,103,104,105,106 TS_W=256 TS_H=160 python tb/runner.py dec_top
run dec_top_small_unroll ITX_UNROLL=1 TS_SEEDS=12 python tb/runner.py dec_top   # ITX_UNROLL = 1 (K60-165): the generated frames through the unrolled transform engine
# IP_LANES = 8 (K60-172): the generated frames, and below the card's form on the generated one-frame streams and the
# 10-bit stream, with the eight-lane intra predictor
run dec_top_small_ip8  IP_LANES=8 TS_SEEDS=12 python tb/runner.py dec_top
# generated one-frame streams through the card's configuration and host path (registers, sequencer, UltraRAM rings, row
# flush; tb/test_dec_host_inter.py): seeds 7 / 17 / 20 have CDEF + LR, 8 neither, 17 is monochrome; 5 rows at 320 wrap the
# rings; TS_RB: the working CDF store read back through the registers after the tile
run dec_host_gen       FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_RB=1 TS_SEEDS=7,8,17,20 TS_W=128 TS_H=96 python tb/runner.py dec_host test_dec_host_inter
run dec_host_gen_ip8   IP_LANES=8 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_RB=1 TS_SEEDS=7,8,17,20 TS_W=128 TS_H=96 python tb/runner.py dec_host test_dec_host_inter
run dec_host_gen_tall  FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_SEEDS=28,32 TS_W=128 TS_H=320 python tb/runner.py dec_host test_dec_host_inter
# inter streams through dec_host (registers, sequencer, flush; references = the flushed pictures, as on the board): tb/test_dec_host_inter.py
run dec_host_inter     FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_inter_hw8 HW8=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
# ITX_UNROLL = 1 (K60-165): the card's form with the unrolled transform engine, on the generated one-frame streams, the
# two inter streams and (below) the 10-bit stream and three Argon streams
run dec_host_gen_unroll   ITX_UNROLL=1 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_RB=1 TS_SEEDS=7,8,17,20 TS_W=128 TS_H=96 python tb/runner.py dec_host test_dec_host_inter
run dec_host_inter_unroll ITX_UNROLL=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
# RCH2 = 1 (K60-162): a read channel per reference fetcher (recon_top without rf_axi_mux, the chroma lane's fetch on
# m_rf2_axi). _rch2: the suite's memory (addresses and beats held back at random on both channels); _rch2_rate: with HW8
# and the controller's measured rate of two channels at 90 MHz behind them (tb/axi_mem.py ReadRate: 1.23 beats a clock,
# a memory that answers 32 clocks late), where the two channels do run into each other
run dec_host_inter_rch2 RCH2=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_inter_rch2_rate RCH2=1 HW8=1 TS_AXI_STALL=0 TS_AXI_LAT=32 TS_AXI_OUT=32 TS_AXI_RATE=1.23 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_bd10      FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter   # 16-bit samples through the flush (2026-11-24: no host suite had them)
run dec_host_bd10_ip8 IP_LANES=8      FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_bd10_unroll ITX_UNROLL=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter
# 10-bit inter through the card's form (K60-164): until 2026-12-03 no host suite fetched references of 16-bit samples
# (inter_10bit.ivf: eight 384x256 frames, seven inter)
run dec_host_inter_bd10 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter
# PK10 = 1 (K60-164, docs/packed-ref.md): 10-bit pictures packed in DDR, 51 samples a 64-byte beat. The fetch alone
# (packed planes, the beats of every packed request counted) at four and eight words; the lane; then the card's form:
# _bd10_pk10 the packed flush read back by the host (intra), _inter_bd10_pk10 flushed packed and fetched back as
# references, _pk10_rate the same with a channel per fetcher, HW8 and the controller's packed rate (1.16 beats a clock
# at 90 MHz), _gen_pk10 one-frame streams of 8 / 10 / 12 bits in a PK10 build (seed 7: 10-bit, 17: 12-bit, which stays
# 16-bit samples), _inter_pk10 the 8-bit inter streams in a PK10 build (nothing packed)
run ref_fetch_pk10     PK10=1 RF_ITERS=600 python tb/runner.py ref_fetch
run ref_fetch_pk10_hw8 PK10=1 HW8=1 RF_ITERS=600 python tb/runner.py ref_fetch
run mc_lane_pk10       PK10=1 python tb/runner.py mc_lane
run mc_lane_pk10_hw8   PK10=1 HW8=1 python tb/runner.py mc_lane
run dec_host_bd10_pk10 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_inter_bd10_pk10 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_inter_bd10_pk10_rate PK10=1 RCH2=1 HW8=1 TS_AXI_STALL=0 TS_AXI_LAT=32 TS_AXI_OUT=32 TS_AXI_RATE=1.16 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_gen_pk10  PK10=1 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_RB=1 TS_SEEDS=7,8,17,20 TS_W=128 TS_H=96 python tb/runner.py dec_host test_dec_host_inter
# the options of one image together (batch 7, 2026-12-03): packed 10-bit, a read channel per fetcher and the unrolled
# transform were each proven alone on their branches; this is the first run of all three in one decoder
run dec_host_inter_bd10_pk10_rch2_unroll PK10=1 RCH2=1 ITX_UNROLL=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_inter_pk10 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
IVFS=$(ls "$PWD"/streams/synth/*.ivf "$PWD"/streams/synth2/*.ivf | paste -sd,)
# the corpus, model-free: the RTL alone decodes every stream and its final picture (fb2) is compared with dav1d's
runsh corpus_full_rtl  SHARDS=8 TS_NOMODEL=1 TS_IVF="$IVFS" python tb/runner.py dec_top
# Argon feature streams (intra block copy, super-resolution, re-shown frames) when the Argon set is present
ARGON=$PWD/streams/argon/profile0_core/streams
if [ -d "$ARGON" ]; then
  # test5297 (eight intra frames, 2048 x 72 bd10) took 6,057 s in one process (2026-11-26): four frame ranges.
  # test8304 (seven intra frames) and test5366 (five) took 3,241 s and 3,153 s (nightly-main-dacf14a, 2026-11-27): two
  # ranges each, cut where the shared frame is cheap (test8304 frame 3: 44 s; test5366 frame 2: 731 s, the even split)
  AIVFS=$(for s in 4592 60 5644 6617 7463; do echo -n "$ARGON/test$s.obu,"; done
          echo -n "$ARGON/test5297.obu@0-2,$ARGON/test5297.obu@2-4,$ARGON/test5297.obu@4-6,$ARGON/test5297.obu@6-,"
          echo -n "$ARGON/test8304.obu@0-3,$ARGON/test8304.obu@3-,$ARGON/test5366.obu@0-2,$ARGON/test5366.obu@2-")
  runsh argon_features   SHARDS=8 TS_NOMODEL=1 FBX=12 FBY=9 TS_IVF="$AIVFS" python tb/runner.py dec_top
  # inter frames through the RTL tile syntax vs the model (the frame sequence: inherited CDFs, segmentation map, motion field)
  # test8854: the one suite stream with a far warp sample (blk_syntax ls_z; tools/warp_census.py, K60-192): the record's
  # least-squares sums show a wrong ls_z here, the pictures of dec_inter do not. inter_wedge: ls_first and ls_ok.
  IIVFS=$(for s in 10046 10001 10041 8854; do echo -n "$ARGON/test$s.obu,"; done; echo -n "$PWD/streams/inter/inter_wedge_8bit.ivf")
  run tile_syntax_inter  TS_IVF="$IIVFS" python tb/runner.py tile_syntax
  # inter frames through the whole decoder (stage 2a: translational MC, average / distance compound), references =
  # the model's pictures in the AXI memory model (tb/test_dec_inter.py); test10046 is the stage-2a-clean Argon stream
  run lf_edge_argon      TS_IVF="$ARGON/test10963.obu,$ARGON/test1057_6368.obu,$ARGON/test10446_512_421.obu" python tb/runner.py lf_edge   # frame 0s where the level fallback to the neighbour changes the picture (delta LF / segment features)
  run dec_inter_argon    FBX=12 FBY=9 TS_STAGE=recon TS_IVF="$ARGON/test10046.obu" python tb/runner.py dec_top test_dec_inter
  # inter frames through the WHOLE pipeline (deblocking with the inter ref / mode deltas and the skipped-inter edge rule,
  # CDEF, super-resolution, loop restoration): the corpus runs stop at recon, which hid two gaps in the deblocking filter until 2026-10-20
  run dec_inter_lr       FBX=12 FBY=12 TS_STAGE=lr TS_IVF="$ARGON/test47.obu,$ARGON/test6491.obu,$ARGON/test11.obu" python tb/runner.py dec_top test_dec_inter
  # Argon inter streams through dec_host's RING build: test47 multi-tile rows + super-res, test6641 / test8854 super-res + CDEF + LR (test11 is sb128: model only there)
  run dec_host_inter_argon FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$ARGON/test47.obu,$ARGON/test6641.obu,$ARGON/test8854.obu" python tb/runner.py dec_host test_dec_host_inter
  run dec_host_inter_argon_unroll ITX_UNROLL=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$ARGON/test47.obu,$ARGON/test6641.obu,$ARGON/test8854.obu" python tb/runner.py dec_host test_dec_host_inter
  # stage B (docs/frame-state.md: the card loads / saves the frame state itself) with the host's 10-buffer pool and recycling rule
  # (TS_POOL): test5439 is the stream whose state areas aliased on the card (2026-11-01), test47 the multi-tile-row one
  run dec_host_cardload  FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_PERF_RECON=1 TS_IVF="$ARGON/test5439.obu,$ARGON/test47.obu" python tb/runner.py dec_host test_dec_host_inter
  # the card's own configuration (two tile engines, an 8-deep reference ring, sb128, FBX 11) on two streams of card census 15
  # (2026-11-10): the run-record reuse under the blend pipelines (rung B) passed every suite above and the gate rung and
  # showed only on the card, in 30 Argon streams; test5530 fails on 86c2847 only with TE=2, test6687 with one engine as well
  run dec_host_census15  FBX=11 FBY=11 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 REF_RING=8 TS_IVF="$ARGON/test5530.obu,$ARGON/test6687.obu" python tb/runner.py dec_host test_dec_host_inter
  # the five streams the gate replays, with the gate's own settings (bin/gate.sh: one engine, FBX/FBY 9, the card-like
  # memory with 16 reads in flight). Until 2026-11-19 they ran only as the gate's recordings: test7588_6663 (the picture
  # changes height between frames) hung on the band's engine hold there and in no suite (BUG-11).
  runsh dec_host_gatecfg  REF_RING=8 TE=1 SB128=0 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_AXI_LAT=48 TS_AXI_OUT=16 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf,$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf,$ARGON/test47.obu,$ARGON/test7588_6663.obu" python tb/runner.py dec_host test_dec_host_inter
else
  # a worktree without the Argon set skipped these nine suites without a word and the nightly read 55 PASS, 0 FAIL
  # (2026-11-30, two worktrees made by hand instead of bin/wt_setup.sh)
  run argon_streams_missing bash -c 'echo "%Error: streams/argon is missing (bin/wt_setup.sh links it): the Argon suites did not run"; exit 1'
fi
# The motion field as a band (docs/motion-field-band.md): clips taller than the four bands the store keeps (crowd_run,
# 704 and 768 lines), so bands are overwritten and an engine waits past the third. dec_host_band: two tile columns on
# two engines, 64- and 128-pixel superblocks. The engine hold itself is only tested when the projection falls behind
# the engines, which TS_MF_SLOW does (extra cycles on the reads of the state areas): a decoder without the hold passes
# every other suite and fails these two at frame 4 (mutant runs of 2026-11-19, 300 and 1000 cycles; 300 is enough).
# The four band suites run as frame ranges, one a process (runsh, WF-18): in one process dec_host_band took 11,155 s and
# the other two 4,484 / 4,132 s (2026-11-19). The ranges of _slow and _te1 start with frames 0-4 in one process, the frame
# at which a decoder without the hold fails. Consecutive ranges share a frame (see runsh): 0-3 / 3-, 0-1 / 1-3 / 3-.
BANDS=$PWD/streams/inter
runsh dec_host_band      FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 TS_IVF="$BANDS/mf_tall_8bit.ivf@0-3,$BANDS/mf_tall_8bit.ivf@3-,$BANDS/mf_tall128_8bit.ivf@0-1,$BANDS/mf_tall128_8bit.ivf@1-3,$BANDS/mf_tall128_8bit.ivf@3-" python tb/runner.py dec_host test_dec_host_inter
runsh dec_host_band_slow FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TE=2 TS_MF_SLOW=300 TS_IVF="$BANDS/mf_tall_8bit.ivf@0-4,$BANDS/mf_tall_8bit.ivf@4-" python tb/runner.py dec_host test_dec_host_inter
runsh dec_host_band_te1  FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_MF_SLOW=300 TS_IVF="$BANDS/mf_tall1c_8bit.ivf@0-4,$BANDS/mf_tall1c_8bit.ivf@4-" python tb/runner.py dec_host test_dec_host_inter
# The segment map as a band (docs/segment-map-band.md): the same tall pictures encoded with aomenc --aq-mode=3 (cyclic
# refresh: segmentation with temporal update, six of eight frames read the previous frame's map; headers checked with
# tb/obu_parser.py, 2026-11-20). dec_host_segband: both superblock sizes on two engines, a clip a process (in one
# process it took 13,854 s alone and ran into the 4 h step limit beside an image build). _slow: the loads behind the
# engines, on the same picture encoded with --enable-ref-frame-mvs=0: the engines' wait for the segment map is only its
# own when no motion field is projected (the loader goes first on the read port, so with a projection the field's
# band is never in before the map's; a decoder without the wait on the map passed the clip that has both). TS_SEG_SLOW
# delays the segment-id area's reads alone (a band is 16 one-burst lines here: 300 cycles a burst left the map ahead of
# the engines and the same broken decoder passed again; 4000 puts a band at 64k cycles).
# Frame ranges, one a process (WF-18, 2026-11-26): in one process a clip took up to 8,696 s (segband's 256 x 768 clip),
# _slow 6,796 s, te4 below 9,528 s (nightly-sf-shardproof). The intra frame 0 of a 256 x 768 clip is about 22 M simulated
# ns (about 2,400 s); since the ranges overlap by one frame (see runsh) it runs with frame 1, so the hand-over from the
# intra frame runs on the RTL too.
SEGS=$PWD/streams/inter
runsh dec_host_segband    FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 TS_IVF="$SEGS/seg_tall_8bit.ivf@0-3,$SEGS/seg_tall_8bit.ivf@3-,$SEGS/seg_tall128_8bit.ivf@0-1,$SEGS/seg_tall128_8bit.ivf@1-3,$SEGS/seg_tall128_8bit.ivf@3-5,$SEGS/seg_tall128_8bit.ivf@5-" python tb/runner.py dec_host test_dec_host_inter
runsh dec_host_segband_slow FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TE=2 TS_SEG_SLOW=4000 TS_IVF="$SEGS/seg_tall_nomf_8bit.ivf@0-2,$SEGS/seg_tall_nomf_8bit.ivf@2-4,$SEGS/seg_tall_nomf_8bit.ivf@4-6,$SEGS/seg_tall_nomf_8bit.ivf@6-" python tb/runner.py dec_host test_dec_host_inter
# Four tile engines (2026-11-20; nothing above runs more than two): the 256 x 768 picture in four tile columns of one
# 64-pixel superblock (aomenc --tile-columns=2 --aq-mode=3: a motion field and a segment map, both as bands).
# The last entry is the whole clip in one process: a shard starts from the model's state, so every frame before it is
# decoded by the model alone, and a fault that needs the hardware's own history stays hidden (BUG-35, 2026-11-29).
runsh dec_host_te4        FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TE=4 REF_RING=8 TS_IVF="$SEGS/te4_tall_8bit.ivf@0-1,$SEGS/te4_tall_8bit.ivf@1-3,$SEGS/te4_tall_8bit.ivf@3-5,$SEGS/te4_tall_8bit.ivf@5-,$SEGS/te4_tall_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
# the stage-2a / 2b / 2c.1 streams (OBMC, wedge + DIFFWTD masks, inter-intra, scaled references via aomenc --resize-mode) encoded from streams/gen/motion_8bit.y4m (tools/gen_y4m_motion.py + aomenc, features restricted)
# WF-18 (2026-11-20): the eight-frame streams of ~40 M simulated ns (inter2b/c/d, OBMC, the masks, inter-intra) as frames
# 0-3 and 3-7 in processes of their own (overlapping by one frame, see runsh), the three short ones round-robin over three; in four shards it took 10,367 s
GIVFS=$(for s in inter2a_8bit inter_scaled_8bit inter_scaled2_8bit; do echo -n "$PWD/streams/inter/$s.ivf,"; done
        for s in inter2b_8bit inter2c_8bit inter2d_8bit inter_obmc_8bit inter_mask_8bit inter_mask2_8bit inter_ii_8bit; do echo -n "$PWD/streams/inter/$s.ivf@0-3,$PWD/streams/inter/$s.ivf@3-,"; done
        echo -n "$PWD/streams/inter/inter_wedge_8bit.ivf@0-3,$PWD/streams/inter/inter_wedge_8bit.ivf@3-6,$PWD/streams/inter/inter_wedge_8bit.ivf@6-")
# K60-191: the streams that stand for the blend masks hold blocks of each kind (inter_mask has one DIFFWTD block and
# inter_mask2 nine wedge blocks; inter_wedge was made for the wedge and inter-intra masks, the mf_tall streams of
# dec_host_band carry the difference-weighted ones). A re-encoded stream that lost them fails here, not silently.
run mask_census        bash -c 'python3 tools/mask_census.py --min wedge=100,ii_smooth=200,ii_wedge=200 streams/inter/inter_wedge_8bit.ivf && python3 tools/mask_census.py --min diff0=200,diff1=150 streams/inter/mf_tall_8bit.ivf streams/inter/mf_tall128_8bit.ivf streams/inter/mf_tall1c_8bit.ivf && echo "OK: {mask_census: the mask streams hold their blocks}" || { echo "%Error: a mask stream has too few masked blocks"; exit 1; }'
runsh dec_inter          SHARDS=3 TS_STAGE=recon TS_IVF="$GIVFS" python tb/runner.py dec_top test_dec_inter
wait
[[ $PAR -gt 1 ]] && rc=$(( $(grep -c '^FAIL' "$out") > 0 ? 1 : 0 ))
echo "DONE rc=$rc $(date -Is)" >> "$out"
cat "$out"
exit $rc
