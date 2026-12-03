#!/usr/bin/env bash
# postroute.sh <source image> <tag>: a new image <card>-<tag>-<sha> from the ROUTED CHECKPOINT of <source image>
# (<card>-<x>-<sha> in ~/openav1-synth; the new image is for the source's card), repaired by Vivado's post-route phys_opt_design (postroute.tcl). For an image
# that missed timing by a few hundredths of a ns outside the decoder; anything more wants a new build. Same output
# layout as build.sh (impl_*.rpt, sys_wrapper.bit, proj/u200.runs/impl_1/sys_wrapper.bit for bin/card_measure.sh) and
# the same line in ~/logs/u200-builds.log, its configuration marked "postroute of <source image>".
# An image made this way is written by Vivado from start to finish and is an ordinary image: loaded and kept when its
# report says timing met and it decodes bit-exact. (Until 2026-12-01 this header said that loading one had to be asked of
# Jonah per case: that was my caution, not his rule; his rule is about bitstreams from tools other than Vivado.)
set -euo pipefail
[ $# -eq 2 ] || { echo "usage: postroute.sh <source image> <tag>" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/../.." && pwd)
src=$1; sha=${src##*-}; img=${src%%-*}-$2-$sha; out=$HOME/openav1-synth/$img
dcp=$HOME/openav1-synth/$src/proj/u200.runs/impl_1/sys_wrapper_routed.dcp
# a post-route image as the source (a repair that needs another pass): its checkpoint is postroute.dcp
[ -f "$dcp" ] || dcp=$HOME/openav1-synth/$src/postroute.dcp
[ -f "$dcp" ] || { echo "postroute.sh: no routed checkpoint $dcp" >&2; exit 1; }
[ ! -e "$out" ] || { echo "postroute.sh: $out exists" >&2; exit 1; }
# Vivado on the PATH here, as bin/image.sh does: launched through ramq twice without it (2026-12-01 06:41 and 21:05 UTC),
# each time the job ended in under a second with "vivado: command not found" and an rc=1 line in u200-builds.log
command -v vivado > /dev/null || source /opt/Xilinx/2025.2.1/Vivado/settings64.sh > /dev/null
mkdir -p "$out/work"; cd "$out/work"
export U200_ROOT=$root U200_OUT=$out U200_SRC_DCP=$dcp
rc=0
vivado -mode batch -nojournal -log "$out/vivado.log" -source "$here/postroute.tcl" > ~/logs/$img.log 2>&1 || rc=$?
grep -q BUILD_DONE "$out/vivado.log" || rc=1
{ grep -hE "^decoder: FBX|^memtest: " ~/logs/$src.log || true; } | tail -1 >> ~/logs/$img.log      # the configuration is the source image's
[ $rc = 0 ] && cp "$out/proj/u200.runs/impl_1/sys_wrapper.bit" "$out/"
cfg=$(grep " $src rc=" ~/logs/u200-builds.log | tail -1 | sed -E 's/.*\[(.*)\]$/\1/')
echo "$(date -Is) $img rc=$rc $(grep -A6 "Design Timing Summary" $out/impl_timing.rpt 2>/dev/null | tail -1 | awk '{print "WNS",$1,"TNS",$2,"failing",$3,"WHS",$5,"WPWS",$9}') $(grep -q "All user specified timing constraints are met" $out/impl_timing.rpt 2>/dev/null && echo MET || echo NOT-MET) [postroute of $src: $cfg]" >> ~/logs/u200-builds.log
tail -1 ~/logs/u200-builds.log
exit $rc
