#!/usr/bin/env bash
# clips4k.sh [--card u200|u250] [--host <dir>] [clip id ...]: the 4K clips through the image that is on the card (no programming; the
# card, default u200, by name: its image from fpga/u200/card.sh image-file, its xdma device from its PCIe function): for each clip two
# unchecked passes (the fps that counts), one pass with the per-frame counters and their table by frame size class
# (tools/host/perf_classes.py), and one checked pass against dav1d's pictures (film grain off; the reference is made
# on first use, 3 or 6 GB a clip). Clips are ~/measure4k/<id>.ivf; without arguments the five YouTube 2160p samples
# with 4 tile columns and 64-pixel superblocks from the census of 2026-11-13, lightest to heaviest. Summary:
# ~/measure4k/clips4k_<image>.txt (CLIPS4K_DONE), raw logs ~/measure4k/c4k_<image>_<clip>_*.log.
#
# Why five (2026-11-29): G6aI1-vYHxM alone was the 4K scoreboard for nine days and its median frame is 181 bytes, so
# its fps is the cost of an empty 8-bit frame. 4thTTlsnjFo (10-bit, 55 kB a frame) is the one at a streaming bitrate
# and is the headline; the others show the empty 10-bit frame and the mix.
# Sixth (2026-12-01, Jonah chose it as the next line of the chart): taras-YGehldC-PA, 250 frames from 0:32 of a music
# video (youtube -YGehldC-PA, 8-bit, 60 fps, 51 kB a frame, median 43 kB): camera footage of people in motion, the
# hardest of the candidates in ~/measure4k/cand. The first five are the opening seconds of whatever a search returned.
# The host software is this checkout's (run it from a checkout of the image's commit), or with --host <dir> the tools/
# and tb/ under <dir>: bin/card_measure.sh passes the image's own, and runs this for every 4K image it measures.
set -u
W=$(cd "$(dirname "$0")/.." && pwd); M=~/measure4k
cd $W && source env.sh >/dev/null 2>&1
HS=$W; hsname="$(git log --oneline -1 | cut -c1-60)"
card=u200; if [ "${1:-}" = "--card" ]; then card=$2; shift 2; fi
CI=$(fpga/u200/card.sh "$card" image-file) || exit 2
if [ "${1:-}" = "--host" ]; then
    HS=$2; shift 2; hsname="given: $HS"; export PYTHONPATH=$HS/tools:$HS/tb:$HS/tools/host
    [ -f $HS/tools/host/decode.py ] || { echo "clips4k: no tools/host/decode.py under $HS" >&2; exit 2; }
fi
[ $# -gt 0 ] || set -- G6aI1-vYHxM SwSsKM61Bi4 UEQSkaqrMZA a-KVphGrfgQ 4thTTlsnjFo taras-YGehldC-PA
img=$(cat $CI 2>/dev/null); [ -n "$img" ] || { echo "clips4k: $CI names no image on the $card" >&2; exit 2; }
L=$M/clips4k_$img.txt
# the image's clock from its build log (the line bin/whatif_frame.sh reads): perf_classes.py turns clocks into ms and
# fps with it, and its default of 80 MHz read 12.5 % high on the 90 MHz images (2026-12-04, task 622)
mhz=$(grep -m1 "^MMCM: .* clk = VCO" ~/logs/$img.log 2>/dev/null | sed -E 's/.*clk = VCO\/[0-9.]+ = ([0-9]+) Hz.*/\1/')
[[ "$mhz" =~ ^[0-9]+$ ]] || { echo "clips4k: no 'MMCM: ... clk = VCO/n = <Hz> Hz' line in ~/logs/$img.log: the image's clock is unknown" >&2; exit 2; }
mhz=$((mhz / 1000000))
# decode.py --card N for the card's xdma device; with one card in the machine N is 0 and nothing is passed, as before
xn=$(fpga/u200/card.sh "$card" xdma decoder) || exit 2
xc=""; [ "$xn" = 0 ] || xc="--card $xn"
echo "image $img at $mhz MHz; host software $hsname; load $(cut -d' ' -f1-3 /proc/loadavg); $(date -Is)" > $L
[ -f $HS/tools/host/libhostregs.so ] || bash $HS/tools/host/build_hostlib.sh >/dev/null 2>&1
for c in "$@"; do
    ivf=$M/$c.ivf; ref=$M/ref/$c.yuv; raw=$M/c4k_${img}_$c
    [ -f $ivf ] || { echo "== $c: no $ivf" >> $L; continue; }
    pgrep -f "tools/host/decode.p[y]|fpga/u200/program.s[h]" > /dev/null && { echo "card busy" >> $L; echo CLIPS4K_ABORT >> $L; exit 1; }
    echo "== $c ($(stat -c %s $ivf) bytes)" >> $L
    for i in 1 2; do
        timeout 600 python $HS/tools/host/decode.py $ivf $xc > ${raw}_u.log 2>&1
        echo "unchecked $i rc=$? $(grep -oE 'in [0-9.]+s \([0-9.]+ fps\); [0-9]+ of [0-9]+ pictures output' ${raw}_u.log)" >> $L
    done
    grep -m1 -oE "^frame 0: [^,]*" ${raw}_u.log >> $L
    timeout 900 python $HS/tools/host/decode.py $ivf $xc --perf-tiles $M/perf_${c}_$img.csv --perf-recon $M/recon_${c}_$img.csv > ${raw}_perf.log 2>&1
    echo "counters rc=$?" >> $L
    python $HS/tools/host/perf_classes.py $M/perf_${c}_$img.csv $M/recon_${c}_$img.csv --clock $mhz >> $L 2>&1
    [ -f $ref ] || prefix-trace/bin/dav1d -q -i $ivf -o $ref --threads 1 --filmgrain 0 > ${raw}_dav1d.log 2>&1
    timeout 1800 python $HS/tools/host/decode.py $ivf $xc --max-bad 3 --ref $ref > ${raw}_ref.log 2>&1
    echo "checked rc=$? identical $(grep -c 'identical to the reference' ${raw}_ref.log) other $(grep -E 'shown #' ${raw}_ref.log | grep -vc 'identical to the reference') $(grep -oE '\([0-9.]+ fps\); [0-9]+ of [0-9]+ pictures output' ${raw}_ref.log)" >> $L
done
echo CLIPS4K_DONE >> $L
cat $L
