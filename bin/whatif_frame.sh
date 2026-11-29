#!/usr/bin/env bash
# whatif_frame.sh: one frame in simulation with the per-state profile, in this checkout. Two forms:
#
#   whatif_frame.sh --card <clip> <frame> <tag> [--image <image>] [VAR=value ...]
#     The card's configuration and the card's counters: dec_host (tb/test_dec_host_inter.py, the card's register path,
#     frame-state loader, fb2 ring and row flush) built with the decoder line of the image's build log
#     (~/logs/<image>.log, "decoder: FBX .. REF_RING .."), frame <frame> of ~/measure4k/<clip>.ivf on the RTL and
#     every earlier frame by the model only; the counters read after each tile row as the card reads them
#     (TS_PERF_CSV), then tools/perf_compare.py against the card's ~/measure4k/recon_<clip>_<image>.csv for the same
#     frame. Memory model: TS_AXI_STALL=0 TS_AXI_LAT=32 TS_AXI_OUT=16 unless given (rf_ddr_bridge on the memory twin:
#     30.6-41.3 decoder clocks a read under 16 outstanding, ~/memtwin/br_all.txt, 2026-11-27). Default image
#     u200-k4rb80-3bc7c9a. A frame is fit for a what-if only when the VERDICT line says its counters match
#     (2026-11-28: a crop frame gave 9.4 %, the card 0.7 %). Output: logs/whatif-<tag>.log, the comparison at its end.
#
#   whatif_frame.sh <frame> <tag> <axi_lat> <ring> [VAR=value ...]
#     dec_top at FBX=11 FBY=11 TE=2 (test_dec_inter) on the 1080p clip or TS_IVF=<clip> (e.g. from bin/crop_clip.sh),
#     at a given AXI read latency and reference ring depth; TD_MCTL=<file> for tools/mc_timeline.py. No card
#     counterpart: what it prints has not been shown to match any frame the card decodes.
set -u
W=$(cd "$(dirname "$0")/.." && pwd); cd $W && source env.sh >/dev/null 2>&1
mkdir -p logs
if [ "${1:-}" = "--card" ]; then
    shift
    [ $# -ge 3 ] || { echo "usage: whatif_frame.sh --card <clip> <frame> <tag> [--image <image>] [VAR=value ...]" >&2; exit 2; }
    clip=$1; f=$2; tag=$3; shift 3
    image=u200-k4rb80-3bc7c9a
    if [ "${1:-}" = "--image" ]; then image=$2; shift 2; fi
    ivf=$HOME/measure4k/$clip.ivf; card=$HOME/measure4k/recon_${clip}_$image.csv; blog=$HOME/logs/$image.log
    for x in "$ivf" "$card" "$blog"; do [ -f "$x" ] || { echo "whatif_frame: $x missing" >&2; exit 2; }; done
    dl=$(grep -m1 "^decoder: FBX" "$blog") || { echo "whatif_frame: no 'decoder:' line in $blog" >&2; exit 2; }
    # decoder: FBX 12 FBY 12 FRAME_WIN 5 fb2 3 SB128 1 TE 4 REF_RING 16
    set -- $(echo "$dl" | awk '{print "FBX="$3, "FBY="$5, "FRAME_WIN="$7, "FRAME_WIN2="$9, "SB128="$11, "TE="$13, "REF_RING="$15}') "$@"
    mhz=$(grep -m1 "^MMCM: .* clk = VCO" "$blog" | sed -E 's/.*clk = VCO\/[0-9.]+ = ([0-9]+) Hz.*/\1/')
    mhz=$(( ${mhz:-80000000} / 1000000 ))
    out=/tmp/whatif_$tag; rm -rf $out; mkdir -p $out
    echo "launch $(date -Is) $tag: card form, $clip frame $f, image $image ($dl, clk $mhz MHz), $* $(git log --oneline -1 | cut -c1-50)" > logs/whatif-$tag.log
    env ITX_LANES=2 FRAME_URAM=1 TS_POOL=10 TS_AXI_STALL=0 TS_AXI_LAT=32 TS_AXI_OUT=16 "$@" \
        TS_FRAMES=$f TS_IVF=$ivf TS_PERF_CSV=$out/ TS_TEST_DIR=$out/run TS_BUILD_TAG=${TS_BUILD_TAG:-whatif-card} \
        timeout 86400 python tb/runner.py dec_host test_dec_host_inter >> logs/whatif-$tag.log 2>&1
    rc=$?
    echo "whatif_frame: simulation rc=$rc" >> logs/whatif-$tag.log
    [ -f $out/recon.csv ] || { echo "whatif_frame: no $out/recon.csv (simulation rc=$rc)" | tee -a logs/whatif-$tag.log >&2; exit 1; }
    python tools/perf_compare.py $out/ "$card" "$f" --clock $mhz | tee -a logs/whatif-$tag.log
    exit $rc
fi
[ $# -ge 4 ] || { echo "usage: whatif_frame.sh <frame> <tag> <axi_lat> <ring> [VAR=value ...] | --card <clip> <frame> <tag> [--image <image>] [VAR=value ...]" >&2; exit 2; }
f=$1; tag=$2; lat=$3; ring=$4; shift 4
echo "launch $(date -Is) $tag: frame $f, AXI latency $lat, ring $ring, $* $(git log --oneline -1 | cut -c1-50)" > logs/whatif-$tag.log
exec env FBX=11 FBY=11 TS_FRAMES=$f TS_IVF=$HOME/measure1080/in_to_tree-aom.ivf TS_AXI_OUT=16 TS_AXI_LAT=$lat TS_PERF=1 TS_STAGE=lr \
    TS_TEST_DIR=/tmp/whatif_$tag TE=2 REF_RING=$ring TS_BUILD_TAG=whatif-$tag "$@" timeout 43200 python tb/runner.py dec_top test_dec_inter >> logs/whatif-$tag.log 2>&1
