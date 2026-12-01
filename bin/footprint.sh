#!/usr/bin/env bash
# footprint.sh <image|routed.dcp> [out dir]: the footprint census of a routed U200 image (fpga/u200/footprint.tcl),
# read-only, through ramq (ad hoc kind: one Vivado holding the opened checkpoint). Then: tools/footprint.py <out dir>,
# tools/footprint_mem.py <out dir>/cells.tsv.
# <image> is a name under ~/openav1-synth; out dir defaults to ~/openav1-synth/<image>/footprint.
set -uo pipefail
[ $# -ge 1 ] || { echo "usage: footprint.sh <image|routed.dcp> [out dir] (NAME=sf-footprint-<image>)" >&2; exit 2; }
here=$(cd "$(dirname "$0")/.." && pwd)
case "$1" in
  *.dcp) dcp=$(readlink -f "$1"); img=$(basename "$(dirname "$(dirname "$(dirname "$(dirname "$dcp")")")")");;
  *) img=$1; dcp=$HOME/openav1-synth/$img/proj/u200.runs/impl_1/sys_wrapper_routed.dcp;;
esac
[ -f "$dcp" ] || { echo "no routed checkpoint: $dcp" >&2; exit 2; }
out=${2:-$HOME/openav1-synth/$img/footprint}
mkdir -p "$out"
source /opt/Xilinx/2025.2.1/Vivado/settings64.sh >/dev/null
export DCP=$dcp OUT=$out
cd "$out" && $HOME/ramq/bin/ramq run - --name "${NAME:-sf-footprint-$img}" --base-gb 40 --max-width 1 -- \
  vivado -mode batch -nojournal -log "$out/footprint.log" -source "$here/fpga/u200/footprint.tcl" > "$out/footprint.out" 2>&1
rc=$?
grep -hE "^ramq:|^FOOTPRINT_|^ERROR" "$out/footprint.out"
grep -q "^FOOTPRINT_DONE" "$out/footprint.out" || { echo "footprint census failed (rc=$rc), see $out/footprint.out" >&2; exit 1; }
