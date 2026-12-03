#!/usr/bin/env bash
# card_measure.sh <bitstream> <tag> [4K clip id ...]: program an image, decode the 1080p clips against their dav1d references
# (tools/host/decode.py): the libaom single-tile clip (in_to_tree-aom.ivf, 548 frames) and the
# two-tile-column clip (in_to_tree_1080p50_20.ivf, aomenc --tile-columns=1), each checked and then unchecked.
# Log ~/measure1080/pf_card_<tag>.txt (PF_CARD_DONE / PF_CARD_ABORT), raw logs pf_card_<tag>_<clip>_raw.log.
# An image built for 4K (the size in its line of ~/logs/u200-builds.log) then runs the 4K scoreboard too: bin/clips4k.sh
# with the same host software, the five clips or the ones named after the tag (summary ~/measure4k/clips4k_<image>.txt).
# (Until 2026-11-30 that was a script in /tmp on atium handed to idle_measure.sh as an extra command, WF-30.)
#
# The host software is the image's own: tools/ and tb/ of the commit in the image's name (u200-<tag>-<sha>) are
# extracted into a temporary directory and run from there, wherever this script is started (2026-11-19: a new image
# driven by the previous day's decode.py read as "broken on the card").
#
# Afterwards (Jonah 2026-11-19, WF-21) the new image STAYS as the standing image when it is bit-exact (both clips ran,
# pictures compared, none differs; for a 4K image every 4K clip as well) and its build met timing (the routed report's own sentence, which covers setup, hold
# and pulse width; until 2026-11-23 this read WNS >= 0 only and kept images with a failing pulse-width check); otherwise the image
# that was on the card before is programmed back. ~/measure1080/card_image.txt names what is on the card.
#
# The card is the image's: u250-<tag>-<sha> is programmed into the U250 and measured there (fpga/u200/program.sh --card,
# the xdma device of that card's function: fpga/u200/card.sh), and what is on that card is named in card.sh's image-file
# for it (the U200's is the file above). A test image (build.sh --design memtest) is refused: it has no decoder.
set -u
[ $# -ge 2 ] || { echo "usage: card_measure.sh <bitstream> <tag> [4K clip id ...]" >&2; exit 2; }
bit=$1; tag=$2; shift 2; img=$(basename $(dirname $(dirname $(dirname $(dirname $bit))))); sha=${img##*-}; card=${img%%-*}
W=$(cd "$(dirname "$0")/.." && pwd); M=~/measure1080; L=$M/pf_card_$tag.txt; : > $L
H=$(mktemp -d); trap 'rm -rf "$H"' EXIT
abort() { echo "$1" >> $L; echo PF_CARD_ABORT >> $L; echo "card_measure: $1" >&2; exit 1; }
cd $W || abort "no checkout at $W"
fpga/u200/card.sh "$card" field part > /dev/null 2>&1 || abort "image $img: no card $card in fpga/u200/cards.txt"
CI=$(fpga/u200/card.sh "$card" image-file)
grep " $img rc=" ~/logs/u200-builds.log | tail -1 | grep -q "memtest" && abort "image $img is a test image (memtest), not a decoder: bin/card_arrival.sh runs those"
[ -f "$bit" ] || abort "no bitstream $bit"
git rev-parse -q --verify "$sha^{commit}" > /dev/null || abort "image $img: commit $sha is not in $W, its host software cannot be taken"
git archive "$sha" tools tb | tar -x -C "$H"; [ -f $H/tools/host/decode.py ] && [ -f $H/tb/host_regs.py ] || abort "could not extract tools/ and tb/ of $sha"
echo "host software: tools/ and tb/ of $(git log --oneline -1 "$sha" | cut -c1-60)" >> $L
source /opt/Xilinx/2025.2.1/Vivado/settings64.sh >/dev/null && source env.sh >/dev/null 2>&1
export PYTHONPATH=$H/tools:$H/tb:$H/tools/host
bash $H/tools/host/build_hostlib.sh 2>&1 | sed "s|$H/||" >> $L; [ -f $H/tools/host/libhostregs.so ] || abort "tools/host/build_hostlib.sh failed"
pgrep -f "tools/host/decode.p[y]|fpga/u200/program.s[h]" > /dev/null && abort "card busy, not programming"
prev=$(cat $CI 2>/dev/null)
fpga/u200/program.sh --card $card $bit 2>&1 | grep -E "PROGRAMMED|error|no xcu|not programmed" >> $L
grep -q PROGRAMMED $L || abort "programming failed"
echo "$img" > $CI; echo "card image: $img $(date -Is)" >> $L
# the card's xdma device (decode.py --card N; N is 0 with one card in the machine, and then nothing is passed, as before)
xn=$(fpga/u200/card.sh "$card" xdma decoder 2>> $L) || abort "no xdma device for the $card after programming"
xc=""; [ "$xn" = 0 ] || xc="--card $xn"
echo "card: $card at $(fpga/u200/card.sh "$card" pci decoder), /dev/xdma${xn}_user" >> $L
good=1
for clip in in_to_tree-aom in_to_tree_1080p50_20; do
    ivf=$M/$clip.ivf; ref=$M/refout/$clip.yuv; raw=$M/pf_card_${tag}_${clip}_raw.log
    [ -f $ref ] || prefix-trace/bin/dav1d -q -i $ivf -o $ref --threads 1 --filmgrain 0 > /dev/null 2>&1
    echo "== $clip (ref $(stat -c %s $ref) bytes)" >> $L
    t0=$(date +%s)
    timeout 1800 python $H/tools/host/decode.py $ivf $xc --max-bad 3 --ref $ref > $raw 2>&1
    rc=$?; echo "rc=$rc wall $(( $(date +%s) - t0 ))s" >> $L
    grep -vE "^\[win\]" $raw | grep -E "^decoder|identical|differ|error|Error|Traceback|HostError|refus|fps|total|tiles" | tail -4 | cut -c1-330 >> $L
    ni=$(grep -c "identical" $raw); nd=$(grep -c "samples differ" $raw)
    echo "frames: $(grep -c "^frame" $raw); identical: $ni; differ: $nd" >> $L
    [ $rc -eq 0 ] && [ $ni -gt 0 ] && [ $nd -eq 0 ] || good=0
    grep -E "^frame ([0-9]|1[0-3]):" $raw | cut -c1-120 >> $L
    # the headline number (Jonah 2026-11-10: "report the unchecked fps number. that's the performance of the real card we're
    # building. checking is just how we verify"): the same clip again without --ref, nothing read back or compared
    timeout 1800 python $H/tools/host/decode.py $ivf $xc > ${raw%.log}_unchecked.log 2>&1
    echo "UNCHECKED $clip: $(grep -oE "in [0-9.]+s \([0-9.]+ fps\)" ${raw%.log}_unchecked.log | tail -1)" >> $L
done
# (the size word follows the worktree path; a post-route image's line reads "[postroute of <image>: <path> 4k ...":
# until 2026-12-01 the pattern wanted the path right after the bracket and such an image got no 4K clips)
if grep " $img rc=" ~/logs/u200-builds.log | tail -1 | grep -qE "\[([^]]*: )?[^ ]+ 4k "; then
    C=~/measure4k/clips4k_$img.txt
    echo "== 4K clips (bin/clips4k.sh, $C)" >> $L
    $W/bin/clips4k.sh --card $card --host $H "$@" > /dev/null 2>&1
    grep -E "^== |^unchecked|^checked|^card busy|^CLIPS4K" $C | cut -c1-200 >> $L
    # every clip ran checked, pictures were compared and none differs. The count is of the clips the file names, not
    # of a default written here (BUG-44, 2026-12-02: the set grew to six, this said five, a bit-exact image was put back)
    n4=$(grep -c "^== " $C)
    grep -q CLIPS4K_DONE $C && [ "$n4" -gt 0 ] && [ "$(grep -cE "^checked rc=0 identical [1-9][0-9]* other 0 " $C)" = $n4 ] || good=0
fi
wns=$(grep " $img rc=0 WNS " ~/logs/u200-builds.log | tail -1 | sed -E "s/.* WNS ([-0-9.]+) .*/\1/")
case "$wns" in "") why="no rc=0 build line for it in u200-builds.log";; -*) why="timing not met (WNS $wns)";; *) why="";; esac
rpt=~/openav1-synth/$img/impl_timing.rpt
[ -n "$why" ] || grep -q "All user specified timing constraints are met" $rpt 2>/dev/null || why="timing not met: $(grep -A6 "Design Timing Summary" $rpt 2>/dev/null | tail -1 | awk '{print "WNS", $1, "WHS", $5, "WPWS", $9}') (pulse width / skew: read $rpt)"
[ $good -eq 1 ] || why="not bit-exact${why:+, $why}"
if [ -z "$why" ]; then
    echo "kept $img: bit-exact on every clip, timing met (WNS $wns)" >> $L
elif [ "$prev" = "$img" ]; then
    echo "NOT GOOD ($why) and it was already the standing image: $img left on the card" >> $L
else
    prevbit=$([ -n "$prev" ] && ls -d ~/openav1-synth/$prev/sys_wrapper.bit 2>/dev/null)
    if [ -n "$prevbit" ] && fpga/u200/program.sh --card $card $prevbit 2>&1 | grep -E "PROGRAMMED|error" >> $L && grep -q "PROGRAMMED $prevbit" $L; then
        echo "$prev" > $CI; echo "restored $prev ($img: $why)" >> $L
    else
        echo "NOT GOOD ($why) and the previous image ${prev:-(none recorded for the $card)} could not be put back: $img is still on the card" >> $L
    fi
fi
echo PF_CARD_DONE >> $L
