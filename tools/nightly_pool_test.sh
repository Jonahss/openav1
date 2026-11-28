#!/usr/bin/env bash
# tools/nightly_pool_test.sh: checks tools/nightly_pool.sh without simulators (2026-11-27, WF-18). About 20 s.
# Two tokens; two holders take them; then waiters ask in a known order with known expected seconds (one of them dies
# while waiting). Checks: never more than two at once; tokens go longest expected first (unknown = first), ties in ask
# order; a dead waiter does not block the pool; expect / expect_build read the newest times file; PAR=1 hands out at once.
# Keys (2026-11-28, WF-31): a shard's expected time follows what it runs, not its index: an entry inserted in the middle
# of a suite's list leaves every other process's expected time as it was, and the new one is unknown (= first); a newer
# partial times file changes only its own keys; a failed process records nothing; old index-keyed lines are skipped.
# POOL_SH=<file> runs the test on another copy of the pool (a mutant must FAIL).
set -u
pool_sh=${POOL_SH:-"$(cd "$(dirname "$0")" && pwd)/nightly_pool.sh"}; pool_sh=$(realpath "$pool_sh")
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; cd "$d"; mkdir logs
A=$PWD/streams/a; P=streams/a   # entries as nightly.sh passes them ($PWD/...) and as keys hold them (relative)
printf 'w50 - 10\nw20a - 3\nsuite b 7\nsuite %s 40\nsuite %s 90\n' "$P/x.ivf@0-2" "$P/x.ivf@2-" > logs/nightly-old-times.txt
# the full night of a suite of four plain entries in two groups and three ranges; then an old-format (index) file
printf 'ss b 5\nss %s 40\nss %s 60\nss %s 100\nss %s 200\nss %s 300\nrs - 77\nrt - 88\n' "$P/p.ivf,$P/r.ivf" "$P/q.ivf,$P/s.ivf" \
  "$P/x.ivf@0-2" "$P/x.ivf@2-" "$P/y.ivf@0-" > logs/nightly-full-times.txt; sleep 1.1
printf 'ss 0 9\nss 3 1\nrs - 1\n' > logs/nightly-idx-times.txt; sleep 1.1   # old format: the index lines must not count
# a partial run, newer: four lines, two of its keys passed with new times (rt, y), nothing else of the night
printf 'rt - 70\nss %s 250\nperf_names - 0\ndecl_order - 1\n' "$P/y.ivf@0-" > logs/nightly-part-times.txt; sleep 1.1
printf 'w50 - 50\nw20a - 20\nw20b - 20\nw5 - 5\nw1 - 1\nwdead - 99\n' > logs/nightly-new-times.txt
fail=0; check() { if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fail=1; fi; }
source "$pool_sh"
pool_init 2 logs/nightly-test-times.txt
trap 'rm -rf "$d" "$pool"' EXIT   # pool_init set its own
check "expect, newer file wins"  "$(expect w50 -)" 50
check "expect, older file kept"  "$(expect suite "$P/x.ivf@2-")" 90
check "expect, unknown"          "$(expect nosuch -)" "$POOL_UNKNOWN"
check "expect_build = build + longest shard" "$(expect_build suite "$P/x.ivf@0-2" "$P/x.ivf@2-")" 97
check "expect_build, unknown"    "$(expect_build nosuch "$P/x.ivf@0-2")" "$POOL_UNKNOWN"
check "expect_build, a shard unknown" "$(expect_build suite "$P/x.ivf@0-2" "$P/new.ivf@0-")" "$POOL_UNKNOWN"
keys() { pool_plan "$@"; local i; for ((i = 0; i < ${#plan_key[@]}; i++)); do echo -n "${plan_key[i]}=$(expect ss "${plan_key[i]}") "; done; }
# (a) the list as it ran (keys and their times), then with an entry inserted in the middle: a range stream before x
check "plan, keys relative"  "$(pool_plan 2 "$A/p.ivf" "$A/q.ivf" "$A/x.ivf@0-2"; echo "${plan_ivf[0]} ${plan_frames[0]:-none} ${plan_key[0]} ${plan_frames[2]}")" \
  "$A/p.ivf none $P/p.ivf $(seq -s, 0 2)"
check "times, as run"        "$(keys 2 "$A/p.ivf" "$A/q.ivf" "$A/r.ivf" "$A/s.ivf" "$A/x.ivf@0-2" "$A/x.ivf@2-" "$A/y.ivf@0-")" \
  "$P/p.ivf,$P/r.ivf=40 $P/q.ivf,$P/s.ivf=60 $P/x.ivf@0-2=100 $P/x.ivf@2-=200 $P/y.ivf@0-=250 "
check "insert a range stream" "$(keys 2 "$A/p.ivf" "$A/q.ivf" "$A/r.ivf" "$A/s.ivf" "$A/n.ivf@0-" "$A/x.ivf@0-2" "$A/x.ivf@2-" "$A/y.ivf@0-")" \
  "$P/p.ivf,$P/r.ivf=40 $P/q.ivf,$P/s.ivf=60 $P/n.ivf@0-=$POOL_UNKNOWN $P/x.ivf@0-2=100 $P/x.ivf@2-=200 $P/y.ivf@0-=250 "
# a plain entry in the middle regroups the round-robin: a group of known entries takes the sum of their shares
check "insert a plain entry" "$(keys 2 "$A/p.ivf" "$A/q.ivf" "$A/n.ivf" "$A/r.ivf" "$A/s.ivf" "$A/x.ivf@0-2" "$A/x.ivf@2-" "$A/y.ivf@0-")" \
  "$P/p.ivf,$P/n.ivf,$P/s.ivf=$POOL_UNKNOWN $P/q.ivf,$P/r.ivf=50 $P/x.ivf@0-2=100 $P/x.ivf@2-=200 $P/y.ivf@0-=250 "
check "drop a plain entry"   "$(keys 2 "$A/p.ivf" "$A/r.ivf" "$A/s.ivf" "$A/x.ivf@0-2")" "$P/p.ivf,$P/s.ivf=50 $P/r.ivf=20 $P/x.ivf@0-2=100 "
# (b) the unknown default; the old format's index lines are skipped, its run lines read
check "unknown key = first"  "$(expect ss "$P/z.ivf@0-")" "$POOL_UNKNOWN"
check "index lines skipped"  "$(expect ss 0)$(expect ss 3)" "$POOL_UNKNOWN$POOL_UNKNOWN"
# item 2: the newer partial file changed rt and y only; rs (its index file is newer than the full one) is 1
check "partial file: its keys"   "$(expect rt -) $(expect ss "$P/y.ivf@0-")" "70 250"
check "partial file: other keys" "$(expect ss b) $(expect ss "$P/x.ivf@2-") $(expect w50 -)" "5 200 50"
check "old-format run line read" "$(expect rs -)" 1
job() {  # name expected hold
  tok_get "$2"; echo "get $1 $(date +%s%N)" >> events; sleep "$3"; echo "put $1 $(date +%s%N)" >> events; tok_put
  record "$1" - "$3" "$([[ $1 == w1 ]] && echo 1 || echo 0)"   # w1 fails: no record
}
: > events
job h1 1 3 & job h2 1 3 &   # both hold a token before the waiters ask (a waiter looks once a second: until 2026-11-28 the
until [[ $(grep -c '^get' events) -ge 2 ]]; do sleep 0.05; done   # test slept 0.5 s and w5 sometimes took h2's token)
for w in w5 w50 w1 wunknown wdead w20a w20b; do
  if [[ $w == wdead ]]; then ( tok_get "$(expect wdead -)"; echo "get wdead" >> events ) & dead=$!
  else job "$w" "$(expect "$w" -)" 1 & fi
  sleep 0.2
done
sleep 0.5; kill "$dead" 2>/dev/null; pkill -P "$dead" 2>/dev/null
wait
order=$(awk '$1 == "get" && $2 != "h1" && $2 != "h2" {print $2}' events | tr '\n' ' ')
check "grant order" "$order" "wunknown w50 w20a w20b w5 w1 "
max=$(sort -k3,3n events | awk '$1 == "get" {n++} $1 == "put" {n--} n > m {m = n} END {print m}')
check "at most two at once" "$max" 2
check "tokens all back" "$(cat "$pool/free")" 2
check "times recorded, passed only" "$(grep -c . logs/nightly-test-times.txt)" 7
check "a failed process is not recorded" "$(grep -c '^w1 ' logs/nightly-test-times.txt)" 0
record killed - 30 137; record failed - 30 1
check "killed / failed record nothing" "$(grep -c '^killed \|^failed ' logs/nightly-test-times.txt)" 0
check "no waiter left" "$(ls "$pool" | grep -c '^w\.')" 0
pool_par=1; t0=$(date +%s%N); tok_get 5; tok_put
check "PAR=1 does not wait" "$(( ($(date +%s%N) - t0) / 1000000000 ))" 0
[[ $fail -eq 0 ]] && echo "nightly_pool_test: PASS" || { echo "nightly_pool_test: FAIL"; exit 1; }
