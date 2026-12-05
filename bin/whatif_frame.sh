#!/usr/bin/env bash
# whatif_frame.sh: one frame in simulation with the per-state profile, in this checkout. Two forms:
#
#   whatif_frame.sh --card <clip> <frame> <tag> [--image <image>] [VAR=value ...]
#     The card's configuration and the card's counters: dec_host (tb/test_dec_host_inter.py, the card's register path,
#     frame-state loader, fb2 ring and row flush) built with the decoder line of the image's build log
#     (~/logs/<image>.log, "decoder: FBX .. REF_RING .. [HW8 .. [RCH2 .. [PK10 ..]]] [ITX_UNROLL ..]"; HW8=1 (or ITX_UNROLL=1, K60-165) as a VAR=value builds the wide patch path
#     against an image without it: a what-if, K60-153), frame <frame> of ~/measure4k/<clip>.ivf on the RTL and
#     every earlier frame by the model only; the counters read after each tile row as the card reads them
#     (TS_PERF_CSV), then tools/perf_compare.py against the card's ~/measure4k/recon_<clip>_<image>.csv for the same
#     frame. Memory model: TS_AXI_STALL=0 TS_AXI_LAT=32 TS_AXI_OUT=16 unless given (rf_ddr_bridge on the memory twin:
#     30.6-41.3 decoder clocks a read under 16 outstanding, ~/memtwin/br_all.txt, 2026-11-27; on 4thTTlsnjFo frame 12
#     against u200-k4b280-111a216, TS_AXI_OUT=32 read 71 of 73 judged counters within 15 % where 16 read 62: the
#     ring-full and address-wait counters of the fetch, 2026-12-02, docs/reference-prefetch.md section 9). Default image
#     u200-k4rb80-3bc7c9a. A frame is fit for a what-if only when the VERDICT line says its counters match
#     (2026-11-28: a crop frame gave 9.4 %, the card 0.7 %). Output: logs/whatif-<tag>.log, the comparison at its end.
#
#     Before the simulation: the clip, the card's file with a row for <frame>, the image's build log and a writable
#     output directory, or it stops at once. After it: the test's verdict from cocotb's results.xml (the runner exits 0
#     on a failed test: 2026-11-30, two 3.2 h runs ended "simulation rc=0" on a failed assertion), the failure message
#     printed, and whatever the run left (TS_PERF_SYN snapshots in syntax.csv) named. TS_WALL=<s> bounds the wall time
#     (default 86400); a run stopped by it still leaves its snapshots.
#
#   whatif_frame.sh --ramq <name> <any form above>
#     The same through ramq (kind sim, width 1, 16 GB reserved: a 4K inter frame deep in a clip grows to 14-16 GB once
#     the RTL frame starts, 4thTTlsnjFo frame 12 and a-KVphGrfgQ frame 17, 2026-12-02; at the 4 GB reserved before,
#     eighteen runs started together and ramq killed seven at their ceilings, K60-162), detached, output in
#     logs/<name>.ramq.log; then `ramq wait <name>`, and `ramq events` for a kill and retry before trusting a result.
#
#   whatif_frame.sh <frame> <tag> <axi_lat> <ring> [VAR=value ...]
#     dec_top at FBX=11 FBY=11 TE=2 (test_dec_inter) on the 1080p clip or TS_IVF=<clip> (e.g. from bin/crop_clip.sh),
#     at a given AXI read latency and reference ring depth; TD_MCTL=<file> for tools/mc_timeline.py. No card
#     counterpart: what it prints has not been shown to match any frame the card decodes.
set -u
W=$(cd "$(dirname "$0")/.." && pwd); cd $W && source env.sh >/dev/null 2>&1
mkdir -p logs
if [ "${1:-}" = "--ramq" ]; then
    [ $# -ge 3 ] || { echo "usage: whatif_frame.sh --ramq <name> <form> ..." >&2; exit 2; }
    name=$2; shift 2
    exec bash -lc "ramq run sim --name $(printf %q "$name") --width 1 --base-gb 16 --per-worker-gb 0 --detach \
        --log $(printf %q "$W/logs/$name.ramq.log") -- $(printf '%q ' "$W/bin/whatif_frame.sh" "$@")"
fi
if [ "${1:-}" = "--card" ]; then
    shift
    [ $# -ge 3 ] || { echo "usage: whatif_frame.sh --card <clip> <frame> <tag> [--image <image>] [VAR=value ...]" >&2; exit 2; }
    clip=$1; f=$2; tag=$3; shift 3
    image=u200-k4rb80-3bc7c9a
    if [ "${1:-}" = "--image" ]; then image=$2; shift 2; fi
    ivf=$HOME/measure4k/$clip.ivf; card=$HOME/measure4k/recon_${clip}_$image.csv; blog=$HOME/logs/$image.log
    for x in "$ivf" "$card" "$blog"; do [ -f "$x" ] || { echo "whatif_frame: $x missing" >&2; exit 2; }; done
    # perf_compare.py reads the card's row of this frame at the end: check it is there before hours of simulation
    grep -q "^[^,]* frame $f\(,\| tile row\)" "$card" || { echo "whatif_frame: no row for frame $f in $card" >&2; exit 2; }
    dl=$(grep -m1 "^decoder: FBX" "$blog") || { echo "whatif_frame: no 'decoder:' line in $blog" >&2; exit 2; }
    # decoder: FBX 12 FBY 12 FRAME_WIN 5 fb2 3 SB128 1 TE 4 REF_RING 16 [HW8 1 [RCH2 1 [PK10 1]]] [ITX_UNROLL 1]: the options after
    # REF_RING are read by name, whichever of them the image's log has
    set -- $(echo "$dl" | awk '{s = "FBX="$3" FBY="$5" FRAME_WIN="$7" FRAME_WIN2="$9" SB128="$11" TE="$13" REF_RING="$15; for (i = 16; i < NF; i += 2) if ($i == "HW8" || $i == "RCH2" || $i == "PK10" || $i == "ITX_UNROLL" || $i == "IP_LANES") s = s" "$i"="$(i+1); print s}') "$@"
    mhz=$(grep -m1 "^MMCM: .* clk = VCO" "$blog" | sed -E 's/.*clk = VCO\/[0-9.]+ = ([0-9]+) Hz.*/\1/')
    mhz=$(( ${mhz:-80000000} / 1000000 ))
    out=/tmp/whatif_$tag; rm -rf $out; mkdir -p $out && touch $out/.w || { echo "whatif_frame: cannot write $out" >&2; exit 2; }
    echo "launch $(date -Is) $tag: card form, $clip frame $f, image $image ($dl, clk $mhz MHz), $* $(git log --oneline -1 | cut -c1-50)" > logs/whatif-$tag.log
    wall=${TS_WALL:-86400}                    # TS_WALL as an argument (VAR=value) too: the shell's timeout needs it
    for a in "$@"; do case $a in TS_WALL=*) wall=${a#TS_WALL=} ;; esac; done
    # TS_BUILD_TAG before "$@": one given as VAR=value wins (it came after and was overridden until 2026-12-02, K60-162:
    # 18 runs launched together built in four directories and seven died of each other's builds)
    env ITX_LANES=2 FRAME_URAM=1 TS_POOL=10 TS_AXI_STALL=0 TS_AXI_LAT=32 TS_AXI_OUT=16 TS_BUILD_TAG=${TS_BUILD_TAG:-whatif-card} "$@" \
        TS_FRAMES=$f TS_IVF=$ivf TS_PERF_CSV=$out/ TS_TEST_DIR=$out/run \
        timeout $wall python tb/runner.py dec_host test_dec_host_inter >> logs/whatif-$tag.log 2>&1
    rc=$?
    echo "whatif_frame: simulation rc=$rc" >> logs/whatif-$tag.log
    res=$out/run/sim/run/results.xml
    left=$(cd $out && ls syntax.csv perf.csv recon.csv 2>/dev/null | tr '\n' ' ')
    for x in $left; do cp $out/$x logs/whatif-$tag-$x; done        # /tmp is not kept: the outputs beside the log
    if [ ! -f $res ] || ! grep -q 'failures="0"' $res || grep -q 'errors="[1-9]' $res; then
        why=$( [ -f $res ] && grep -o '<failure message="[^"]*"' $res | head -1 | sed 's/<failure message=//; s/&#10;/ | /g; s/&lt;/</g; s/&gt;/>/g' || echo "no results.xml (rc=$rc: 124 = TS_WALL of $wall s ran out, 143 = killed)")
        echo "whatif_frame: TEST FAILED: $why; left in $out: ${left:-nothing}" | tee -a logs/whatif-$tag.log >&2
        exit 1
    fi
    [ -f $out/recon.csv ] || { echo "whatif_frame: test passed but no $out/recon.csv (left: ${left:-nothing})" | tee -a logs/whatif-$tag.log >&2; exit 1; }
    python tools/perf_compare.py $out/ "$card" "$f" --clock $mhz | tee -a logs/whatif-$tag.log
    exit $rc
fi
[ $# -ge 4 ] || { echo "usage: whatif_frame.sh <frame> <tag> <axi_lat> <ring> [VAR=value ...] | --card <clip> <frame> <tag> [--image <image>] [VAR=value ...]" >&2; exit 2; }
f=$1; tag=$2; lat=$3; ring=$4; shift 4
echo "launch $(date -Is) $tag: frame $f, AXI latency $lat, ring $ring, $* $(git log --oneline -1 | cut -c1-50)" > logs/whatif-$tag.log
exec env FBX=11 FBY=11 TS_FRAMES=$f TS_IVF=$HOME/measure1080/in_to_tree-aom.ivf TS_AXI_OUT=16 TS_AXI_LAT=$lat TS_PERF=1 TS_STAGE=lr \
    TS_TEST_DIR=/tmp/whatif_$tag TE=2 REF_RING=$ring TS_BUILD_TAG=whatif-$tag "$@" timeout 43200 python tb/runner.py dec_top test_dec_inter >> logs/whatif-$tag.log 2>&1
