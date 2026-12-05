#!/usr/bin/env bash
# equiv_rtl.sh <module> <git ref> [package.sv ...]: prove that rtl/<module>.sv of this checkout computes what the same
# file at <git ref> computed, with yosys (K60-183). For a change that restructures logic between registers and keeps the
# registers and ports: every output port and every register that has the same name in both versions is a comparison
# point, each is proven from the others by SAT (equiv_simple), the rest by induction over the clock (equiv_induct, at
# most EQUIV_TIMEOUT seconds, default 600: it does not end on a point that differs). Prints the count of proven and
# unproven points, names the unproven ones, and exits non-zero unless all are proven. A change that adds, drops or
# retimes a register is outside what this proves: the points that depend on it stay unproven.
#   tools/equiv_rtl.sh cdef_dir HEAD~1 cdef_pkg.sv
# EQUIV_ONLY="name ..." proves only the points of those wires / registers / outputs, each from the other points: for a
# big module where the change is one piece of logic and all points would take hours (blk_syntax: 34,227 points, and
# those behind a memory's read port cannot be proven this way at all, the memories of the two versions not being
# comparison points). NAME THE WIRE THE CHANGED LOGIC DRIVES, not only the register behind it: every wire with the
# same name in both versions is a point, and a register is proven from the point in front of it, whatever that
# point's own state (with sp_wm_q alone, three wrong variants of sp_word_min were "proven"; with sp_word_min named
# they are not). The line printed says how many points were left out; that the rest of the file is the same text is
# for `git diff` to show.
#   EQUIV_ONLY="sp_word_min sp_wm_q" tools/equiv_rtl.sh blk_syntax HEAD cdf_map_pkg.sv ... mv_stack.sv
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/.." && pwd)
[ $# -ge 2 ] || { echo "usage: equiv_rtl.sh <module> <git ref> [package.sv ...]" >&2; exit 2; }
top=$1; ref=$2; shift 2
tc=$root/toolchain/oss-cad-suite/bin; [ -x "$tc/yosys" ] || tc=$HOME/openav1/toolchain/oss-cad-suite/bin
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
git -C "$root" show "$ref:rtl/$top.sv" > "$tmp/$top.sv" || { echo "equiv_rtl.sh: no rtl/$top.sv at $ref" >&2; exit 2; }
if cmp -s "$tmp/$top.sv" "$root/rtl/$top.sv"; then echo "equiv_rtl.sh: rtl/$top.sv is the same file as at $ref" >&2; exit 2; fi
pk=; for f in "$@"; do pk="$pk $root/rtl/$f"; done
# the selection: every cell that is not a comparison point (the logic: a pass sees selected cells only) and the $equiv
# cells that drive the named wires
sel=; [ -z "${EQUIV_ONLY:-}" ] || { sel="t:\$equiv %n"; for n in $EQUIV_ONLY; do sel="$sel w:$n %ci1 t:\$equiv %i %u"; done; }
cat > "$tmp/eq.ys" <<YS
read_slang -D SYNTHESIS --top $top $pk $tmp/$top.sv
proc; memory; opt_clean; flatten; opt_clean
rename $top gold
design -stash gold
read_slang -D SYNTHESIS --top $top $pk $root/rtl/$top.sv
proc; memory; opt_clean; flatten; opt_clean
rename $top gate
design -stash gate
design -copy-from gold -as gold gold
design -copy-from gate -as gate gate
equiv_make gold gate equiv
hierarchy -top equiv
opt_clean
equiv_struct
tee -o $tmp/all.txt equiv_status
equiv_simple $sel
equiv_status $sel
write_rtlil $tmp/eq.il
YS
printf 'read_rtlil %s/eq.il\nequiv_induct %s\nequiv_status %s\n' "$tmp" "$sel" "$sel" > "$tmp/ind.ys"
status() {   # the last equiv_status of a log: "<found> <proven> <unproven>"
    local f p
    f=$(grep -oE "Found [0-9]+ .equiv cells" "$1" | tail -1 | grep -oE "[0-9]+")
    p=$(grep -oE "Of those cells [0-9]+ are proven and [0-9]+ are unproven" "$1" | tail -1 | grep -oE "[0-9]+" | paste -sd" ")
    echo "${f:-0} ${p:-0 0}"
}
"$tc/yosys" -m slang -q -l "$tmp/eq.log" "$tmp/eq.ys" > /dev/null || { tail -20 "$tmp/eq.log" >&2; exit 1; }
read -r found proven unproven <<< "$(status "$tmp/eq.log")"
how="by SAT on each point"
if [ "$unproven" != 0 ]; then
    # what SAT on each point alone leaves is tried by induction, which does not end on a point that differs: bounded
    rc=0; timeout "${EQUIV_TIMEOUT:-600}" "$tc/yosys" -q -l "$tmp/ind.log" "$tmp/ind.ys" > /dev/null || rc=$?
    if [ $rc = 0 ]; then read -r found proven unproven <<< "$(status "$tmp/ind.log")"; how="by SAT on each point, then induction"
    else how="induction on the rest stopped (rc $rc) after ${EQUIV_TIMEOUT:-600} s"; fi
fi
if [ -n "$sel" ]; then
    read -r all _ <<< "$(status "$tmp/all.txt")"
    how="$how; only ${EQUIV_ONLY}: $((all - found)) of $all points not tried"
fi
echo "equiv_rtl $top vs $ref: $found comparison points, $proven proven, $unproven unproven ($how)"
if [ "$unproven" != 0 ] || [ "$found" = 0 ]; then
    # the unproven points of the last equiv_status in the log (the one over the selection)
    awk '/Found [0-9]+ .equiv cells/ { n = 0 } /^ *Unproven .equiv/ { l[n++] = $0 } END { for (i = 0; i < n && i < 40; i++) { sub(/^ */, "  ", l[i]); print l[i] } }' "$tmp/eq.log"
    exit 1
fi
