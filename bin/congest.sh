#!/usr/bin/env bash
# congest.sh <image|routed.dcp> [out dir]: the congestion / placement census of a routed U200 image
# (fpga/u200/congest.tcl), read-only, through ramq (ad hoc kind: one Vivado holding the opened checkpoint).
# <image> is a name under ~/openav1-synth (u200-k4rb90-3bc7c9a); out dir defaults to ~/openav1-synth/<image>/congest.
# Prints the ramq line and the census's CENSUS_* lines; the reports are in the out dir (see congest.tcl's header).
set -uo pipefail
[ $# -ge 1 ] || { echo "usage: congest.sh <image|routed.dcp> [out dir] (NPATHS=50, NAME=sf-congest-<image>)" >&2; exit 2; }
here=$(cd "$(dirname "$0")/.." && pwd)
case "$1" in
  *.dcp) dcp=$(readlink -f "$1"); img=$(basename "$(dirname "$(dirname "$(dirname "$(dirname "$dcp")")")")");;
  *) img=$1; dcp=$HOME/openav1-synth/$img/proj/u200.runs/impl_1/sys_wrapper_routed.dcp;;
esac
[ -f "$dcp" ] || { echo "no routed checkpoint: $dcp" >&2; exit 2; }
out=${2:-$HOME/openav1-synth/$img/congest}
mkdir -p "$out"
source /opt/Xilinx/2025.2.1/Vivado/settings64.sh >/dev/null
export DCP=$dcp OUT=$out NPATHS=${NPATHS:-50}
cd "$out" && $HOME/ramq/bin/ramq run - --name "${NAME:-sf-congest-$img}" --base-gb 40 --max-width 1 -- \
  vivado -mode batch -nojournal -log "$out/congest.log" -source "$here/fpga/u200/congest.tcl" > "$out/congest.out" 2>&1
rc=$?
grep -hE "^ramq:|^CENSUS_|^COMPLEXITY|^ERROR" "$out/congest.out"
grep -q "^CENSUS_DONE" "$out/congest.out" || { echo "census failed (rc=$rc), see $out/congest.out" >&2; exit 1; }
