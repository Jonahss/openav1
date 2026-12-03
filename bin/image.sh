#!/usr/bin/env bash
# image.sh <worktree> <tag> [build.sh options]: one Alveo image (U200, or --card u250) of the worktree's commit (fpga/u200/build.sh: the one
# decoder configuration; --te, --mhz, --ring, --strategy choose the rest, defaults = the standing image's), through
# ramq (kind u200-image, protected: waits for its memory, first in the queue, own ceiling), with its ticket on the
# Builds board and the usual line in ~/logs/u200-builds.log (the one build log of every card). Image name:
# <card>-<tag>-<commit>, so a line names its card; --design memtest builds the card's test image the same way.
set -uo pipefail
[ $# -ge 2 ] || { echo "usage: image.sh <worktree> <tag> [build.sh options]" >&2; exit 2; }
W=$1; tag=$2; shift 2
# the card (build.sh --card, default u200): images, their directories and their logs are named after it
P=u200; prev=; for a in "$@"; do [ "$prev" = --card ] && P=$a; prev=$a; done
cfg=$($W/fpga/u200/build.sh --print "$@") || exit 2
# its ticket on the Builds board (vk never fails the build; CHG=CHG-n links the change under test)
BLD=$($(dirname "$0")/vk build-open image "image $P-$tag-$(git -C $W rev-parse --short HEAD)" --commit "$(git -C $W rev-parse --short HEAD)" --config "asked for: $cfg" --output "atium ~/openav1-synth/$P-$tag-$(git -C $W rev-parse --short HEAD)" --changes "${CHG:-}")
cd $W && h=$(git rev-parse --short HEAD)
source /opt/Xilinx/2025.2.1/Vivado/settings64.sh >/dev/null && source env.sh
N=$tag-$h; [ $P = u200 ] || N=$P-$tag-$h       # the job's name in ramq: as before for the U200, the card in front otherwise
# The job's size in ramq. A decoder image is the kind u200-image (about 49 GB). The test image (--design memtest) is a
# small design and reserves less: 30 GB, a guess until `ramq log` has a run of it (ramq raises a ceiling that proves
# too low while the machine has room). Protected like any image. (2026-12-03: queued as u200-image, the first test
# image sat at the head of the queue waiting for 49 GB and held every job behind it.)
K=u200-image; prev=; for a in "$@"; do [ "$prev" = --design ] && [ "$a" = memtest ] && K="- --label memtest-image --base-gb 30 --max-width 1 --protected"; prev=$a; done
$HOME/ramq/bin/ramq run $K --name $N -- fpga/u200/build.sh $tag-$h "$@" > ~/logs/$P-$tag-$h.log 2>&1
rc=$?
echo "$(date -Is) $P-$tag-$h rc=$rc $(grep -A6 "Design Timing Summary" ~/openav1-synth/$P-$tag-$h/impl_timing.rpt 2>/dev/null | tail -1 | awk "{print \"WNS\",\$1,\"TNS\",\$2,\"failing\",\$3,\"WHS\",\$5,\"WPWS\",\$9}") $(grep -q "All user specified timing constraints are met" ~/openav1-synth/$P-$tag-$h/impl_timing.rpt 2>/dev/null && echo MET || echo NOT-MET) [$W $cfg]" >> ~/logs/u200-builds.log
line=$(tail -1 ~/logs/u200-builds.log); built=$(grep -hE "^decoder: FBX|^memtest: " ~/logs/$P-$tag-$h.log | tail -1)
if [ -n "$BLD" ]; then
  echo "$BLD" > ~/openav1-synth/$P-$tag-$h/.bld 2>/dev/null
  $(dirname "$0")/vk comment "$BLD" "built: ${built:-no decoder line in the log}"
  # timing is clean when the report says so: setup, hold AND pulse width (2026-11-23: ten images since October had
  # WNS >= 0 and a pulse-width / skew check failing inside the DDR4 PHY, and were all called clean from the WNS)
  case "$line" in *" MET ["*) $(dirname "$0")/vk label "$BLD" timing:clean;; *) $(dirname "$0")/vk label "$BLD" timing:miss;; esac
  [ "$rc" = 0 ] && [ -f ~/openav1-synth/$P-$tag-$h/proj/u200.runs/impl_1/sys_wrapper.bit ] && st=Passed || st=Failed
  $(dirname "$0")/vk build-close "$BLD" $st "$line" > /dev/null
fi
