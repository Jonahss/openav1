#!/usr/bin/env bash
# lockstep.sh <module> <git ref> [--seed N] [--clocks N] [--src FILE] [dep.sv ...]: rtl/<module>.sv of this checkout
# (or FILE: a variant to try) beside the same module as it was at <git ref> (renamed <module>_ref, taken from git, never
# kept in the tree), both driven by the random stimulus of tb/lockstep/ls_<module>.sv, every output compared every clock
# (K60-184: the evidence that moving an array to a registered read changed neither a bit nor a clock at the module's
# ports). The dependencies are files of rtl/ in compile order (packages first); the reference uses this checkout's.
# LOCKSTEP_DEFS="+define+X" reaches the bench, LOCKSTEP_TAG names the build directory (several at once).
# Prints the bench's summary line; exits non-zero on the first difference.
#   tools/lockstep.sh lf_feed 36f8a3d blk_tables_pkg.sv tx_tables_pkg.sv cdf_map_pkg.sv syn_pkg.sv sram_1r1w.sv lf_edge.sv
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/.." && pwd)
[ $# -ge 2 ] || { echo "usage: lockstep.sh <module> <git ref> [--seed N] [--clocks N] [--src FILE] [dep.sv ...]" >&2; exit 2; }
top=$1; ref=$2; shift 2
seed=1; clocks=2000000; src=$root/rtl/$top.sv; deps=
while [ $# -gt 0 ]; do
  case "$1" in --seed) seed=$2; shift 2;; --clocks) clocks=$2; shift 2;; --src) src=$2; shift 2;; *) deps="$deps $root/rtl/$1"; shift;; esac
done
tc=$root/toolchain/oss-cad-suite/bin; [ -x "$tc/verilator" ] || tc=$HOME/openav1/toolchain/oss-cad-suite/bin
d=$root/build/lockstep/$top-${LOCKSTEP_TAG:-run}; rm -rf "$d"; mkdir -p "$d"
git -C "$root" show "$ref:rtl/$top.sv" | sed -E "s/^module $top\b/module ${top}_ref/" > "$d/${top}_ref.sv"
grep -q "^module ${top}_ref" "$d/${top}_ref.sv" || { echo "lockstep.sh: no module $top in rtl/$top.sv at $ref" >&2; exit 2; }
"$tc/verilator" ${LOCKSTEP_DEFS:-} --binary --timing --assert -Wno-fatal -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-UNOPTFLAT --top-module "ls_$top" -Mdir "$d/obj" -j 4 \
    $deps "$src" "$d/${top}_ref.sv" "$root/tb/lockstep/ls_$top.sv" > "$d/build.log" 2>&1 || { tail -20 "$d/build.log" >&2; exit 2; }
"$d/obj/Vls_$top" +seed="$seed" +clocks="$clocks" > "$d/run.log" 2>&1 && rc=0 || rc=$?
grep -E "^LOCKSTEP|%Error|Assertion" "$d/run.log" | head -5
grep -q "^LOCKSTEP OK" "$d/run.log" && [ $rc -eq 0 ]
