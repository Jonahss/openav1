#!/usr/bin/env bash
# card_arrival.sh <card> [stage ...] [options]: is a card that has just been put in the machine sound? One stage after
# another, each printing what it READ and one line "STAGE <name>: PASS | FAIL | SKIP ...". The whole run is appended to
# ~/logs/arrival-<card>-<date>.txt. The physical steps and what each failure means: docs/u250-arrival.md.
#
#   card_arrival.sh u250                      every stage, in the order below (watch excepted)
#   card_arrival.sh u250 jtag pcie            the stages named, in the order given
#
#   jtag          the JTAG chain shows the card's device (IDCODE against cards.txt), its DNA (the device's serial number),
#                 FPGA temperature and core rails from the system monitor (fpga/u200/temp.sh). Works on a card in any
#                 state: nothing has to be programmed. Also what the Xilinx JTAG adapters on USB announce (product
#                 string and serial number, from sysfs): the card's string of cards.txt must be among them
#   cool          loads Vivado's flash-access helper image (fpga/u200/program.sh --cool): a near-empty design, the
#                 card's lowest-power state short of power-off, then three temperature readings 20 s apart. For a
#                 passive card with no air: after EVERY power-on such a card loads whatever its flash holds (the
#                 U250: the previous owner's image, 29 -> 45 C in six minutes and not levelling, 2026-12-05). The
#                 flash is neither read nor written. The card has no PCIe function afterwards; load-memtest, decoder
#                 or restore bring an image back. Not part of the default run
#   load-memtest  programs the card's test image over JTAG (fpga/u200/program.sh --card; build.sh --design memtest). The
#                 decoder is off the card from here until stage decoder, or until the standing image is programmed back
#   pcie          the link trained at x16 and 8 GT/s (sysfs current against maximum, lspci's LnkSta when sudo allows; a
#                 damaged edge connector shows as x8 or x4), AER error counters, the xdma driver bound, a register read
# THE TEMPERATURE WATCH: every stage that puts work on the card (ddr4, decoder, soak) runs under one sampler: FPGA
# temperature and rails over JTAG every 10 s to ~/logs/arrival-<card>-<date>-<time>-<stage>.csv. The stage's tool is not
# started before the first sample is in; above --stop-c (default 85), or with no sample for 90 s, the tool is stopped and
# the stage FAILS. A passive card (the U250) has nothing else between it and its 107 C cut. While a programming run is
# alive the sampler makes no reading (one JTAG client at a time) and those seconds do not count as silence.
#   board         the board beyond the FPGA's own monitor, through AMD's card management subsystem in the test image
#                 (tools/host/cms.py): board rails and currents, board / DIMM temperatures, fan, serial number, MAC
#   ddr4          all four DDR4 banks through the test image (tools/host/memtest.py): calibration, each bank's size as
#                 its addresses decode (FAIL unless --bank-gb; default the card's of cards.txt: 8 on atium's U200, 16 on the U250), a quick
#                 pass, then every byte written and read back twice (pattern, complement), ECC counters. Under the
#                 watch; and when stage board has passed on this image, memtest.py itself reads the board's DIMM and
#                 FPGA temperatures from the card management subsystem between transfers and stops at 80 C / --stop-c
#   decoder       the card's decoder image (bin/card_measure.sh programs it): the 1080p clips and the six 4K clips
#                 bit-exact; then the pcie stage's link check again. Under the watch (a stop ends card_measure.sh where
#                 it is: the new image stays on the card, idle)
#   soak          the decoder looping 4K clips against their reference pictures for --soak-minutes (default 120), FPGA
#                 temperature and rails every 10 s to a CSV; stops itself above --stop-c (default 85); PASS only if
#                 every picture of every loop was identical
#   restore       programs the decoder image the card carried before the tests: the one named in the card's image file
#                 (fpga/u200/card.sh <card> image-file, written by bin/card_measure.sh when it keeps an image). Not
#                 part of the default run (there, stage decoder puts a decoder image on the card)
#   watch         temperature and rails every 10 s for --watch-minutes (default 5) with nothing started on the card: the
#                 idle baseline, or a look at the cooling. Not part of the default run
#
# Options: --memtest-bit FILE, --decoder-bit FILE (default: the card's newest image of that design in
# ~/logs/u200-builds.log whose line says rc=0 and MET), --quick (ddr4: the quick pass only), --bank-gb N (default: cards.txt), --soak-minutes N,
# --watch-minutes N, --stop-c N.
# A stage that needs an image the card does not carry says so and FAILs; nothing is programmed but by cool,
# load-memtest, decoder and restore. Every stage refuses (SKIP) while something else is using a card: a measurement, a decode, a programming run.
# Read-only stages (safe on a card in use by nobody, whatever its image): jtag, pcie, watch.
# The kernel log is read (sudo -n dmesg) before the first stage and after every stage: a new line matching
# "kernel BUG|Oops|BUG:|xdma.*timed out" FAILS that stage with the line quoted and ENDS the run: no later stage, nothing
# programmed. And nothing starts at all on a kernel that has already had a fault (the D bit, 128, of
# /proc/sys/kernel/tainted): the machine is rebooted first. (2026-12-04: a kernel BUG in the xdma driver's worker,
# brought on by this flow's own memtest.py, left the U200 off the PCIe bus and a later program.sh stuck in the kernel
# for good; docs/u250-arrival.md.)
# No stage can hang: board ends within 2 minutes, ddr4 within 11 minutes (--quick) or 2 h 13 min (the full run), by
# the tools' own limits (tools/host/memtest.py: 30 s a transfer, 600 / 7200 s a run) and a timeout around them here;
# their lines appear as they are printed (python -u). The JTAG reading of stage jtag ends within 3 minutes, the
# temperature sampler of watch / soak within its stage's time plus a margin, a programming run (cool, load-memtest, restore)
# within 5 minutes: one that has not ended by then is left behind, the stage FAILS and the run ends (on 2026-12-03 a
# program.sh sat for good in the kernel's removal of the PCIe function; nothing can kill that, it can only be left).
# Stage decoder is bin/card_measure.sh: its decodes have their own limits, its programming run has none.
# Not watched at all: cool, load-memtest, pcie, board, restore (seconds to two minutes, the design idle).
# A FAIL ends the run: the stages after it are not run (a card whose rails read wrong is not programmed, a card whose
# memory fails is not soaked). To run one all the same, name it.
set -u
W=$(cd "$(dirname "$0")/.." && pwd)
[ $# -ge 1 ] || { echo "usage: card_arrival.sh <card> [jtag|cool|load-memtest|pcie|board|ddr4|decoder|soak|restore|watch ...] [--memtest-bit F] [--decoder-bit F] [--quick] [--bank-gb N] [--soak-minutes N] [--watch-minutes N] [--stop-c N]" >&2; exit 2; }
card=$1; shift
stages=""; mbit=""; dbit=""; quick=0; bgb=""; soakmin=120; watchmin=5; stopc=85
while [ $# -gt 0 ]; do
    case "$1" in
        jtag|cool|load-memtest|pcie|board|ddr4|decoder|soak|restore|watch) stages="$stages $1"; shift;;
        --memtest-bit) mbit=$2; shift 2;; --decoder-bit) dbit=$2; shift 2;; --quick) quick=1; shift;; --bank-gb) bgb=$2; shift 2;;
        --soak-minutes) soakmin=$2; shift 2;; --watch-minutes) watchmin=$2; shift 2;; --stop-c) stopc=$2; shift 2;;
        *) echo "card_arrival.sh: unknown stage or option $1" >&2; exit 2;;
    esac
done
[ -n "$stages" ] || stages="jtag load-memtest pcie board ddr4 decoder soak"
cd "$W" || exit 2
C=fpga/u200/card.sh
CMSOK=~/logs/arrival-$card-cms-ok        # stage board passed on the image now on the card (removed by every programming run of this script)
$C "$card" field part > /dev/null || exit 2
[ -n "$bgb" ] || bgb=$($C "$card" field bankgb)       # what is in this card's sockets (cards.txt)
case "$bgb" in ''|*[!0-9]*) echo "card_arrival.sh: no GB a bank for the $card: cards.txt has none and --bank-gb was not given" >&2; exit 2;; esac
mkdir -p ~/logs
LOG=~/logs/arrival-$card-$(date +%F).txt
exec > >(tee -a "$LOG") 2>&1
source /opt/Xilinx/2025.2.1/Vivado/settings64.sh > /dev/null && source env.sh > /dev/null 2>&1
command -v vivado > /dev/null || { echo "card_arrival: no vivado on the PATH"; exit 2; }
export PYTHONPATH=$W/tools:$W/tb:$W/tools/host
echo "===== card_arrival $card:$stages   $(date -Is)   checkout $W at $(git rev-parse --short HEAD)   log $LOG"

verdicts=""; failed=0; stoprun=""     # stoprun: why no further stage may run whatever its kind (a fault, a run left behind)
verdict() {   # verdict <stage> PASS|FAIL|SKIP <text>
    echo "STAGE $1: $2 $3"; verdicts="$verdicts$1=$2 "; [ "$2" = PASS ] || [ "$2" = SKIP ] || failed=1
}
busy() {      # what is using a card now (empty: nothing)
    pgrep -u "$USER" -af "bin/card_measure.s[h]|bin/clips4k.s[h]|bin/idle_measure.s[h]|tools/host/decode.p[y]|tools/host/memtest.p[y]|fpga/u200/program.s[h]|fpga/u200/temp.s[h]|ila_capture.s[h]" | grep -v "card_arrival" | cut -c1-140
}
newest() {    # newest <design>: the bitstream of the card's newest timing-clean image of that design in the build log
    local img
    if [ "$1" = memtest ]; then img=$(grep -E " $card-[^ ]+ rc=0 .* MET \[" ~/logs/u200-builds.log | grep " memtest " | tail -1 | awk '{print $2}')
    else img=$(grep -E " $card-[^ ]+ rc=0 .* MET \[" ~/logs/u200-builds.log | grep -v " memtest " | tail -1 | awk '{print $2}'); fi
    [ -n "$img" ] && [ -f ~/openav1-synth/$img/proj/u200.runs/impl_1/sys_wrapper.bit ] && echo ~/openav1-synth/$img/proj/u200.runs/impl_1/sys_wrapper.bit
}
aer() {       # the three AER totals of the card's function: "cor N nonfatal N fatal N"
    local d=/sys/bus/pci/devices/$1
    echo "cor $(awk '/^TOTAL/ {print $2}' $d/aer_dev_correctable 2>/dev/null) nonfatal $(awk '/^TOTAL/ {print $2}' $d/aer_dev_nonfatal 2>/dev/null) fatal $(awk '/^TOTAL/ {print $2}' $d/aer_dev_fatal 2>/dev/null)"
}
between() { awk -v v="$1" -v lo="$2" -v hi="$3" 'BEGIN { exit !(v + 0 >= lo && v + 0 <= hi) }'; }

stage_jtag() {
    local out rc id rd idcode want dna t vint vaux vbram usb why=""
    out=$(timeout -k 10 180 fpga/u200/temp.sh --card "$card" --id -n 1 2>&1); rc=$?; echo "$out" | sed 's/^/read: /'
    [ $rc = 124 ] || [ $rc = 137 ] && { verdict jtag FAIL "fpga/u200/temp.sh did not end within 180 s and was stopped (hw_server or the JTAG cable does not answer)"; return; }
    id=$(echo "$out" | grep "^ID " | head -1); rd=$(echo "$out" | grep " temp " | head -1)
    [ -n "$id" ] || { verdict jtag FAIL "no $($C "$card" field part | cut -d- -f1) device on any JTAG cable (cable in the bracket's micro-USB? card powered? hw_server running?)"; return; }
    idcode=$(echo "$id" | sed -E 's/.* idcode ([0-9A-Fa-f]+) .*/\1/' | tr A-F a-f); want=$($C "$card" field idcode)
    [ "${idcode: -7}" = "$want" ] || why="$why IDCODE $idcode is not x$want;"
    dna=$(echo "$id" | sed -E 's/.* dna (.*) done .*/\1/')
    echo "read: device revision ${idcode:0:1}, DNA $dna"
    for d in $dna; do [ -n "$(echo "${d#0x}" | tr -d 0)" ] || why="$why a DNA reads zero;"; done
    [ "$(echo $dna | tr ' ' '\n' | sort -u | wc -l)" = "$(echo $dna | wc -w)" ] || why="$why two SLRs report the same DNA;"
    usb=$(usb_adapters); want=$($C "$card" field usb)
    echo "read: USB JTAG adapters (manufacturer Xilinx): $(echo "${usb:-none}" | paste -sd';' | sed 's/;/; /g')"
    if [ -n "$want" ] && [ "$want" != - ]; then
        echo "$usb" | grep -q "^$want serial " && echo "read: the $card's adapter announces $want as cards.txt has it, $(echo "$usb" | grep "^$want serial " | head -1 | cut -d' ' -f2-) (the card's own serial number)" \
            || why="$why no USB JTAG adapter announces $want (cards.txt: the $card's product string; another card, or cards.txt is to be corrected);"
    fi
    [ -n "$rd" ] || { verdict jtag FAIL "$why no system monitor reading"; return; }
    set -- $rd; t=$5; vint=$9; vaux=${11}; vbram=${13}
    # limits: the stop temperature of this script; the rails by DS923 (Virtex UltraScale+ data sheet, revision 1.20 of
    # 2024-08-09, Recommended Operating Conditions, read 2026-12-04 from docs.amd.com): VCCINT 0.825 / 0.850 / 0.876 V,
    # VCCBRAM the same, VCCAUX 1.746 / 1.800 / 1.854 V. A -2LE device may instead be run at VCCINT 0.72 V (0.698 ..
    # 0.742): not here. Vivado times the U250's part (xcu250-figd2104-2L-e) at 0.850 V, MIN/MAX_OPERATING_VOLTAGE
    # 0.825 / 0.876 (part properties, read the same day), so a card that reads about 0.72 V FAILS this stage, rightly:
    # our images are not timed for it.
    between "$t" 1 "$stopc" || why="$why FPGA temperature $t C outside 1..$stopc;"
    between "$vint" 0.825 0.876 || why="$why VCCINT $vint V outside 0.825..0.876;"
    between "$vaux" 1.746 1.854 || why="$why VCCAUX $vaux V outside 1.746..1.854;"
    between "$vbram" 0.825 0.876 || why="$why VCCBRAM $vbram V outside 0.825..0.876;"
    [ -z "$why" ] && verdict jtag PASS "IDCODE $idcode, $(echo $dna | wc -w) SLR DNAs read, $t C, VCCINT $vint VCCAUX $vaux VCCBRAM $vbram" || verdict jtag FAIL "$why"
}

usb_adapters() {   # "<product> serial <serial>" of every USB device whose manufacturer string is Xilinx (the cards' JTAG adapters): sysfs, no JTAG
    local d
    for d in /sys/bus/usb/devices/*; do
        [ "$(cat "$d/manufacturer" 2>/dev/null)" = Xilinx ] && echo "$(cat "$d/product" 2>/dev/null) serial $(cat "$d/serial" 2>/dev/null)"
    done
    return 0
}
stage_cool() {
    local out rc first last
    echo "read: the decoder image to put back afterwards: $(cat "$($C "$card" image-file)" 2>/dev/null || echo "none recorded for the $card") ($($C "$card" image-file); bin/card_arrival.sh $card restore)"
    program cool --cool || return
    if $C "$card" pci > /dev/null 2>&1; then verdict cool FAIL "the helper was loaded, but a PCIe function of one of our images is still recorded for the $card ($($C "$card" pci)): its record was not removed (program.sh's lines above)"; return; fi
    out=$(timeout -k 10 180 fpga/u200/temp.sh --card "$card" -n 3 -s 20 2>&1); rc=$?; echo "$out" | sed 's/^/read: /'
    first=$(echo "$out" | grep " temp " | head -1 | awk '{print $5}'); last=$(echo "$out" | grep " temp " | tail -1 | awk '{print $5}')
    [ -n "$last" ] || { verdict cool FAIL "the helper was loaded, but no temperature reading after it (rc=$rc; hw_server, the JTAG cable)"; return; }
    between "$last" 1 "$stopc" || { verdict cool FAIL "the helper is loaded and the FPGA still reads $last C (stop at $stopc): air, or shut atium down"; return; }
    verdict cool PASS "the flash-access helper is on the $card (no PCIe function; the flash was neither read nor written): FPGA $first -> $last C over 40 s. Stage watch reads on; load-memtest, decoder or restore bring an image back"
}
program() {      # program <stage> <bitstream | --cool>: fpga/u200/program.sh under a time bound; its output in $pout, printed. Returns 1 (verdict given) when not programmed
    local pf rc; pf=$(mktemp); rm -f "$CMSOK"
    # to a file, not a pipe: a program.sh child stuck in the kernel would hold a pipe open for good
    timeout -k 10 300 fpga/u200/program.sh --card "$card" "$2" > "$pf" 2>&1; rc=$?
    pout=$(cat "$pf"); rm -f "$pf"; echo "$pout" | sed 's/^/read: /'
    if [ $rc = 124 ] || [ $rc = 137 ]; then
        stoprun="a programming run did not end"
        verdict "$1" FAIL "fpga/u200/program.sh did not end within 300 s (it takes about 35) and was left behind. THE RUN ENDS HERE. Read where it is (ps, sudo cat /proc/<pid>/stack of its tee) before anything else; do not program, rescan or reload the driver: if it sits in the removal of the PCIe function, atium is rebooted first, with Jonah at the machine"
        return 1
    fi
    echo "$pout" | grep -q PROGRAMMED || { verdict "$1" FAIL "the card was not programmed"; return 1; }
}

stage_load_memtest() {
    local bit=${mbit:-$(newest memtest)} img
    [ -n "$bit" ] && [ -f "$bit" ] || { verdict load-memtest FAIL "no test image for the $card: none in ~/logs/u200-builds.log with rc=0 and MET, and no --memtest-bit (bin/image.sh <worktree> mt --card $card --design memtest)"; return; }
    img=$(basename $(dirname $(dirname $(dirname $(dirname $(readlink -f "$bit"))))))
    echo "read: test image $bit"; grep " $img rc=" ~/logs/u200-builds.log | tail -1 | sed 's/^/read: build log: /'
    echo "read: the decoder image to put back afterwards: $(cat "$($C "$card" image-file)" 2>/dev/null || echo "none recorded for the $card") ($($C "$card" image-file); bin/card_arrival.sh $card restore)"
    program load-memtest "$bit" || return
    # (card.sh's image-file is not rewritten: it names the DECODER image card_measure.sh last kept on the card, which is
    # what goes back after the tests)
    if [ "$($C "$card" design 2>/dev/null)" = memtest ] && $C "$card" xdma memtest > /dev/null 2>&1; then
        verdict load-memtest PASS "$img on the $card, PCIe function $($C "$card" pci memtest), /dev/xdma$($C "$card" xdma memtest)_user"
    else
        verdict load-memtest FAIL "programmed, but no PCIe function with the test image's subsystem id came up ($($C "$card" pci memtest 2>&1)). The FPGA keeps its configuration over a warm reboot: reboot atium WITH JONAH AT THE MACHINE (docs/u250-arrival.md), then run the stages after this one"
    fi
}

link_check() {   # link_check <pci address>: prints what it reads; returns 0 when x16 at 8 GT/s
    local d=/sys/bus/pci/devices/$1 w s mw ms
    w=$(cat $d/current_link_width); s=$(cat $d/current_link_speed); mw=$(cat $d/max_link_width); ms=$(cat $d/max_link_speed)
    echo "read: $1 link now x$w at $s; the function's maximum x$mw at $ms; the slot's port $(basename $(readlink -f $d/..)) now x$(cat $d/../current_link_width) at $(cat $d/../current_link_speed), its maximum x$(cat $d/../max_link_width) at $(cat $d/../max_link_speed)"
    sudo -n lspci -s "$1" -vv 2>/dev/null | grep -E "LnkCap:|LnkSta:" | sed 's/^[ \t]*/read: lspci /'
    echo "read: AER totals $(aer $1)"
    [ "$w" = 16 ] && [ "${s%% *}" = 8.0 ]
}

stage_pcie() {
    local bdf design n why="" a word
    bdf=$($C "$card" pci 2>&1) || { echo "read: $bdf"; lspci -d 10ee: 2>/dev/null | sed 's/^/read: lspci /'; verdict pcie FAIL "no PCIe function of ours for the $card (after a first JTAG load the host may need a warm reboot)"; return; }
    design=$($C "$card" design); echo "read: the $card is $bdf, subsystem id $(cat /sys/bus/pci/devices/$bdf/subsystem_device): our $design image"
    link_check "$bdf" || why="$why link is not x16 at 8 GT/s;"
    a=$(aer "$bdf"); case "$a" in *"nonfatal 0 fatal 0") ;; *) why="$why AER errors ($a);";; esac
    case "$a" in "cor 0 "*) ;; *) echo "read: NOTE correctable link errors counted since boot ($a): a marginal lane shows here first";; esac
    [ "$(basename "$(readlink -f /sys/bus/pci/devices/$bdf/driver 2>/dev/null)")" = xdma ] || why="$why the xdma driver is not bound;"
    if n=$($C "$card" xdma 2>&1); then
        word=$(python -c "from xdma import XdmaRegs; print('0x%08x' % XdmaRegs($n).rd(0))" 2>&1)
        echo "read: /dev/xdma${n}_user word 0 = $word"
        case "$design:$word" in decoder:0xa71d0001|memtest:0x4d54*) ;; *) why="$why register word 0 reads $word (decoder: 0xa71d0001, test image: 0x4d54....);";; esac
    else echo "read: $n"; why="$why no xdma device;"; fi
    [ -z "$why" ] && verdict pcie PASS "x16 at 8 GT/s, xdma bound, register read $word ($design image)" || verdict pcie FAIL "$why"
}

stage_restore() {
    local f img bit; f=$($C "$card" image-file); img=$(cat "$f" 2>/dev/null)
    [ -n "$img" ] || { verdict restore FAIL "$f names no image: nothing was kept on the $card by bin/card_measure.sh"; return; }
    bit=$HOME/openav1-synth/$img/sys_wrapper.bit
    [ -f "$bit" ] || { verdict restore FAIL "$f names $img, and $bit is not there"; return; }
    echo "read: $f names $img"; grep " $img rc=" ~/logs/u200-builds.log | tail -1 | sed 's/^/read: build log: /'
    program restore "$bit" || return
    [ "$($C "$card" design 2>/dev/null)" = decoder ] && verdict restore PASS "$img back on the $card, PCIe function $($C "$card" pci decoder) (stage pcie checks the link; bin/dec.sh or card_measure.sh a decode)" \
        || verdict restore FAIL "programmed, but no PCIe function with the decoder's subsystem id came up"
}

need_design() {  # need_design <stage> <design>: the card must carry that image
    local have; have=$($C "$card" design 2>/dev/null)
    [ "$have" = "$2" ] && return 0
    verdict "$1" FAIL "needs the $card's $2 image on the card (it carries: ${have:-none of ours}); stage $([ "$2" = memtest ] && echo load-memtest || echo decoder) puts it there"; return 1
}

stage_board() {
    need_design board memtest || return
    local n rc; n=$($C "$card" xdma memtest)
    timeout 120 python -u tools/host/cms.py --dev "$n" --check | sed -u 's/^/read: /'; rc=${PIPESTATUS[0]}
    [ "$rc" = 124 ] && { verdict board FAIL "tools/host/cms.py did not end within 120 s and was stopped"; return; }
    [ "$rc" = 0 ] && touch "$CMSOK" && verdict board PASS "the satellite controller answers; rails, temperatures and board information above" || verdict board FAIL "tools/host/cms.py --check: see the last line above (if the subsystem does not answer at all, nothing of the board's own health can be had: the FPGA monitor of stage jtag is then all there is)"
}

stage_ddr4() {
    need_design ddr4 memtest || return
    local n rc out dw="" full=0; n=$($C "$card" xdma memtest); out=~/logs/arrival-$card-$(date +%F-%H%M%S)-ddr4
    if [ -e "$CMSOK" ]; then dw="--dimm-stop-c 80 --fpga-stop-c $stopc"; echo "read: stage board passed on this image: memtest.py also reads the board's DIMM and FPGA temperatures between transfers (stop at 80 C / $stopc C)"
    else echo "read: stage board has not passed on this image: DIMM temperatures are NOT watched, the FPGA's alone (run stage board first)"; fi
    watch_begin ddr4 8400 || return
    watch_run "$out-quick.log" 1 timeout -k 10 660 python -u tools/host/memtest.py --dev "$n" --bank-gb "$bgb" $dw --quick; rc=$?
    if [ "$rc" = 0 ] && [ $quick = 0 ] && ! watch_stopped; then
        full=1; watch_run "$out-full.log" 1 timeout -k 10 7320 python -u tools/host/memtest.py --dev "$n" --bank-gb "$bgb" $dw; rc=$?
    fi
    watch_end
    watch_verdict ddr4 "the memory test ($([ $full = 1 ] && echo "the full run" || echo "the quick pass"))" "The test image is idle now; the card is still powered" && return
    if grep -hq "TOO HOT" "$out"-*.log; then verdict ddr4 FAIL "memtest.py stopped itself: $(grep -ho "TOO HOT: [^(]*" "$out"-*.log | head -1)(the card management subsystem's reading; $(csv_summary "$W_CSV"), $W_CSV). The test image is idle now; the card is still powered"; return; fi
    if [ $full = 0 ]; then
        [ "$rc" = 124 ] && { verdict ddr4 FAIL "the quick pass did not end within 660 s and was stopped (memtest.py's own limits should have ended it: say so)"; return; }
        [ "$rc" = 0 ] || { verdict ddr4 FAIL "the quick pass (three 256 MB windows a bank) already fails: the bank lines above say which banks are sound, and a 'size' line says when a bank is not $bgb GB (cards.txt has what this card should hold; --bank-gb accepts another size)"; return; }
        verdict ddr4 PASS "quick pass only (--quick): four banks calibrated, each $bgb GB, 3 x 256 MB a bank twice, no bad word, no corrected error; $(csv_summary "$W_CSV") ($W_CSV)"; return
    fi
    [ "$rc" = 124 ] && { verdict ddr4 FAIL "the full run did not end within 7320 s and was stopped"; return; }
    [ "$rc" = 0 ] && verdict ddr4 PASS "all four banks, $bgb GB each: every byte written and read back twice, no bad word, no corrected error; $(csv_summary "$W_CSV") ($W_CSV)" || verdict ddr4 FAIL "see the bank lines above: they name the sound banks, the first failing address and the differing bits (the decoder uses bank 1 alone today)"
}

stage_decoder() {
    local bit=${dbit:-$(newest decoder)} img tag L
    [ -n "$bit" ] && [ -f "$bit" ] || { verdict decoder FAIL "no decoder image for the $card: none in ~/logs/u200-builds.log with rc=0 and MET, and no --decoder-bit"; return; }
    img=$(basename $(dirname $(dirname $(dirname $(dirname $(readlink -f "$bit"))))))
    tag=arrival-$card-$(date +%F-%H%M); L=~/measure1080/pf_card_$tag.txt
    echo "read: decoder image $bit"; grep " $img rc=" ~/logs/u200-builds.log | tail -1 | sed 's/^/read: build log: /'
    rm -f "$CMSOK"
    watch_begin decoder 14400 || return
    watch_run ~/logs/arrival-$card-decoder-measure.out 0 bin/card_measure.sh "$bit" "$tag"
    watch_end
    grep -E "^card|^host software|^== |identical|UNCHECKED|^unchecked|^checked|CLIPS4K|PF_CARD|restored|kept|NOT GOOD|programming" "$L" | cut -c1-200 | sed 's/^/read: /'
    watch_verdict decoder "bin/card_measure.sh (the decoding)" "card_measure.sh was ended where it was: on the card is $(cat "$($C "$card" image-file)" 2>/dev/null || echo "what was there"), idle; nothing was put back ($L)" && return
    if grep -q "^kept $img: bit-exact on every clip" "$L"; then
        link_check "$($C "$card" pci decoder)" > /dev/null && verdict decoder PASS "$(grep "^kept $img" "$L"); link still x16 at 8 GT/s; $(csv_summary "$W_CSV") ($L, $W_CSV)" || verdict decoder FAIL "bit-exact, but the link is no longer x16 at 8 GT/s after the reload"
    else verdict decoder FAIL "not kept by bin/card_measure.sh: $(grep -E "NOT GOOD|restored|PF_CARD_ABORT" "$L" | tail -1 | cut -c1-160) ($L)"; fi
}

sample() {       # sample <csv> <stop file> <hot file> <seconds>: temp.sh every 10 s into the CSV until the stop file exists (or, a Vivado that no longer answers, until <seconds> have passed); the hot file appears above --stop-c
    echo "time,fpga_c,max_c,vccint,vccaux,vccbram" > "$1"
    { echo $BASHPID > "$2.pid"; exec timeout -k 10 "$4" fpga/u200/temp.sh --card "$card" -n 0 -s 10 --stop-file "$2" --hold-file "$2.hold"; } 2>&1 | while read -r t cable dev _ c _ mx _ vi _ va _ vb; do
        case "$c" in [0-9]*) echo "$t,$c,$mx,$vi,$va,$vb" >> "$1"; awk -v c="$c" -v s="$stopc" 'BEGIN { exit !(c + 0 > s) }' && touch "$3";; *) echo "read: sampler: $t $cable $dev $c";; esac
    done
}
end_sample() {   # end_sample <sampler's pid> <stop file>: asks the sampler to end (the stop file), waits a minute, then stops its Vivado
    local n=0; touch "$2"
    while kill -0 "$1" 2>/dev/null && [ $n -lt 30 ]; do sleep 2; n=$((n + 1)); done
    if kill -0 "$1" 2>/dev/null; then echo "read: sampler: still reading a minute after it was told to end: stopped"; kill "$(cat "$2.pid" 2>/dev/null)" 2>/dev/null; fi
    wait "$1"; rm -f "$2" "$2.pid"
}
csv_summary() {  # the CSV's extremes in one line
    awk -F, 'NR > 1 { n++; if (n == 1 || $2 < lo) lo = $2; if ($2 > hi) hi = $2; if (n == 1 || $4 < vlo) vlo = $4; if ($4 > vhi) vhi = $4 }
             END { printf "%d samples, FPGA %.1f..%.1f C, VCCINT %.3f..%.3f V", n, lo, hi, vlo, vhi }' "$1"
}

# ---- the temperature watch around a stage's tool (header: THE TEMPERATURE WATCH)
watch_begin() {  # watch_begin <stage> <seconds>: starts the sampler and waits for its first sample. Returns 1, verdict given, when there is none or it is already too hot: nothing was started
    W_CSV=~/logs/arrival-$card-$(date +%F-%H%M%S)-$1.csv; W_STOP=$(mktemp -u); W_HOT=$(mktemp -u); W_HOLD=$W_STOP.hold; W_BLIND=""; W_FRESH=$(date +%s)
    sample "$W_CSV" "$W_STOP" "$W_HOT" "$2" & W_SP=$!
    local n=0
    while [ "$(cat "$W_CSV" 2>/dev/null | wc -l)" -lt 2 ] && [ $n -lt 45 ] && kill -0 $W_SP 2>/dev/null; do sleep 2; n=$((n + 1)); done
    if [ "$(cat "$W_CSV" 2>/dev/null | wc -l)" -lt 2 ]; then
        end_sample $W_SP "$W_STOP"; rm -f "$W_HOT"
        verdict "$1" FAIL "no temperature reading within 90 s (sampler lines above; hw_server, the JTAG cable): NOTHING WAS STARTED on the card"; return 1
    fi
    if [ -e "$W_HOT" ]; then
        end_sample $W_SP "$W_STOP"; rm -f "$W_HOT"
        verdict "$1" FAIL "FPGA at $(tail -1 "$W_CSV" | cut -d, -f2) C, above $stopc C, before anything was started: NOTHING WAS STARTED on the card ($W_CSV)"; return 1
    fi
    echo "read: temperature watch: first sample FPGA $(tail -1 "$W_CSV" | cut -d, -f2) C; samples to $W_CSV; the stage's tool is stopped above $stopc C or after 90 s without a sample"
}
watch_run() {    # watch_run <output file> <show 0|1> <command ...>: the command, in a session of its own, under the running watch; with show its lines are printed as they come. Status: the command's. Stopped by the watch: $W_HOT exists, or W_BLIND says why
    local out=$1 show=$2 dp rc now age n shown=0 told=0; shift 2
    : > "$out"
    setsid "$@" >> "$out" 2>&1 & dp=$!
    while kill -0 $dp 2>/dev/null; do
        now=$(date +%s)
        # a programming run (card_measure.sh's, or anyone's on the other card): the sampler keeps off JTAG, and nothing is stopped in the middle of it
        if pgrep -u "$USER" -f "fpga/u200/program.s[h]" > /dev/null; then touch "$W_HOLD"; W_FRESH=$now; else rm -f "$W_HOLD"; fi
        if [ ! -e "$W_HOLD" ]; then
            [ -e "$W_HOT" ] && [ $told = 0 ] && { told=$now; kill -- -$dp 2>/dev/null; }
            age=$(( now - $(stat -c %Y "$W_CSV") )); [ $(( now - W_FRESH )) -lt $age ] && age=$(( now - W_FRESH ))
            if [ -z "$W_BLIND" ] && [ $age -gt 90 ]; then W_BLIND="no temperature sample for $age s"; told=$now; kill -- -$dp 2>/dev/null; fi
            # told to end 30 s ago and still there: no more asking (a process inside the kernel stays even so, and its session leader's end is what this loop waits for)
            [ $told != 0 ] && [ $(( now - told )) -gt 30 ] && kill -9 -- -$dp 2>/dev/null
        fi
        if [ $show = 1 ]; then n=$(wc -l < "$out"); [ "$n" -gt $shown ] && { sed -n "$((shown + 1)),${n}p" "$out" | sed 's/^/read: /'; shown=$n; }; fi
        sleep 2
    done
    wait $dp; rc=$?; rm -f "$W_HOLD"
    [ $show = 1 ] && sed -n "$((shown + 1)),\$p" "$out" | sed 's/^/read: /'
    return $rc
}
watch_stopped() { [ -e "$W_HOT" ] || [ -n "$W_BLIND" ]; }     # the watch stopped the tool
watch_end() {    # ends the sampler and prints the CSV's extremes
    end_sample $W_SP "$W_STOP"
    echo "read: $W_CSV: $(csv_summary "$W_CSV")"
}
watch_verdict() {  # watch_verdict <stage> <what was running> <what state that leaves>: the FAIL of a tool the watch stopped. Returns 1 when the watch stopped nothing
    if [ -e "$W_HOT" ]; then rm -f "$W_HOT"; verdict "$1" FAIL "stopped itself: FPGA above $stopc C during $2 ($(csv_summary "$W_CSV"), $W_CSV). $3"; return 0; fi
    if [ -n "$W_BLIND" ]; then verdict "$1" FAIL "the temperature watch stopped ($W_BLIND; sampler lines above, $W_CSV) and $2 was stopped with it: the card was not being watched. $3"; return 0; fi
    return 1
}

stage_watch() {
    local csv=~/logs/arrival-$card-$(date +%F-%H%M)-watch.csv stop hot; stop=$(mktemp -u); hot=$(mktemp -u)
    sample "$csv" "$stop" "$hot" $(( watchmin * 60 + 120 )) & local sp=$!
    local end=$(( $(date +%s) + watchmin * 60 ))
    while [ $(date +%s) -lt $end ] && [ ! -e "$hot" ] && kill -0 $sp 2>/dev/null; do sleep 5; done
    end_sample $sp "$stop"
    echo "read: $csv: $(csv_summary "$csv")"; tail -2 "$csv" | sed 's/^/read: /'
    if [ -e "$hot" ]; then rm -f "$hot"; verdict watch FAIL "FPGA above $stopc C with nothing running: the card is not being cooled"
    elif [ "$(wc -l < "$csv")" -lt 2 ]; then verdict watch FAIL "no reading (see the sampler lines above)"
    elif [ "$(wc -l < "$csv")" -le $(( watchmin * 3 )) ]; then verdict watch FAIL "only $(( $(wc -l < "$csv") - 1 )) samples in $watchmin min (one every 10 s is expected): the sampler stopped reading (lines above); $(csv_summary "$csv")"
    else verdict watch PASS "$(csv_summary "$csv") over $watchmin min ($csv)"; fi
}

stage_soak() {
    need_design soak decoder || return
    local img sha H xn xc csv end loops=0 bad="" clip ivf ref raw rc ni nd a0 a1 bdf
    img=$(cat "$($C "$card" image-file)" 2>/dev/null); sha=${img##*-}
    git rev-parse -q --verify "$sha^{commit}" > /dev/null || { verdict soak FAIL "$($C "$card" image-file) names '$img': its commit is not in this checkout, the image's host software cannot be taken"; return; }
    H=$(mktemp -d); git archive "$sha" tools tb | tar -x -C "$H"
    ( export PYTHONPATH=$H/tools:$H/tb:$H/tools/host; bash $H/tools/host/build_hostlib.sh > /dev/null 2>&1 )
    [ -f $H/tools/host/libhostregs.so ] || { rm -rf "$H"; verdict soak FAIL "tools/host/build_hostlib.sh of $sha failed"; return; }
    xn=$($C "$card" xdma decoder); xc=""; [ "$xn" = 0 ] || xc="--card $xn"; bdf=$($C "$card" pci decoder); a0=$(aer "$bdf")
    echo "read: image $img, host software of $sha, /dev/xdma${xn}_user, AER before: $a0"
    # the sampler's own end: the soak's time, one more clip run (1800 s) and the making of a reference, with room
    watch_begin soak $(( soakmin * 60 + 5400 )) || { rm -rf "$H"; return; }
    csv=$W_CSV; end=$(( $(date +%s) + soakmin * 60 ))
    while [ $(date +%s) -lt $end ] && [ -z "$bad" ] && ! watch_stopped; do
        for clip in 4thTTlsnjFo taras-YGehldC-PA; do
            ivf=~/measure4k/$clip.ivf; ref=~/measure4k/ref/$clip.yuv; raw=~/logs/arrival-$card-soak-$clip.log
            [ -f "$ref" ] || prefix-trace/bin/dav1d -q -i "$ivf" -o "$ref" --threads 1 --filmgrain 0 > /dev/null 2>&1
            watch_run "$raw" 0 env PYTHONPATH=$H/tools:$H/tb:$H/tools/host timeout 1800 python $H/tools/host/decode.py "$ivf" $xc --max-bad 3 --ref "$ref"; rc=$?
            ni=$(grep -c "identical to the reference" "$raw"); nd=$(grep -E "shown #" "$raw" | grep -vc "identical to the reference")
            loops=$((loops + 1))
            echo "read: $(date +%H:%M:%S) loop $loops $clip: rc=$rc identical $ni other $nd; FPGA $(tail -1 "$csv" | cut -d, -f2) C"
            watch_stopped && break
            [ "$rc" = 0 ] && [ "$ni" -gt 0 ] && [ "$nd" = 0 ] || { bad="loop $loops $clip: rc=$rc identical $ni other $nd ($raw)"; break; }
            [ $(date +%s) -lt $end ] || break
        done
    done
    watch_end; rm -rf "$H"; a1=$(aer "$bdf")
    echo "read: AER after: $a1"
    if watch_verdict soak "the decoding, after $loops clip runs" "The decoder is idle now; the card is still powered"; then :
    elif [ -n "$bad" ]; then verdict soak FAIL "not bit-exact: $bad"
    elif [ "$a0" != "$a1" ]; then verdict soak FAIL "bit-exact over $loops clip runs, but PCIe errors were counted during the soak (before: $a0; after: $a1)"
    elif [ "$(wc -l < "$csv")" -lt $(( soakmin * 3 )) ]; then verdict soak FAIL "bit-exact over $loops clip runs, but only $(( $(wc -l < "$csv") - 1 )) temperature samples in $soakmin min: the watch was not running"
    else verdict soak PASS "$loops clip runs in $soakmin min, every picture identical; $(csv_summary "$csv") ($csv)"; fi
}

KPAT='kernel BUG|Oops|BUG:|xdma.*timed out'
klog() { sudo -n dmesg 2> /dev/null | grep -E "$KPAT"; return ${PIPESTATUS[0]}; }     # the fault lines of the kernel log; status: dmesg's
taint=$(cat /proc/sys/kernel/tainted)
if [ $(( taint & 128 )) != 0 ]; then
    echo "read: /proc/sys/kernel/tainted = $taint: the D bit (128) is set, this kernel has had a fault (BUG / Oops) since it booted"
    klog | tail -3 | cut -c1-200 | sed 's/^/read: kernel log: /'
    echo "ARRIVAL $card: NOT STARTED: atium needs a reboot (with Jonah at the machine) before any card run"; exit 2
fi
K0=$(mktemp); K1=$(mktemp); trap 'rm -f "$K0" "$K1"' EXIT
klog > "$K0" || { echo "ARRIVAL $card: NOT STARTED: the kernel log cannot be read (sudo -n dmesg)"; exit 2; }
echo "read: kernel not tainted by a fault (tainted = $taint), $(wc -l < "$K0") earlier fault lines in the kernel log"
for s in $stages; do
    echo "----- stage $s   $(date -Is)"
    b=$(busy)
    if [ -n "$b" ]; then echo "read: in use: $b"; verdict "$s" SKIP "a card is in use (above): not touched; run the stage again when it is free"; continue; fi
    case "$s" in jtag) stage_jtag;; cool) stage_cool;; load-memtest) stage_load_memtest;; pcie) stage_pcie;; board) stage_board;; ddr4) stage_ddr4;; decoder) stage_decoder;; soak) stage_soak;; restore) stage_restore;; watch) stage_watch;; esac
    klog > "$K1" || { verdict "$s" FAIL "the kernel log could not be read after the stage (sudo -n dmesg)"; break; }
    new=$(grep -vxFf "$K0" "$K1")
    if [ -n "$new" ]; then
        echo "$new" | head -5 | cut -c1-220 | sed 's/^/read: kernel log: /'
        verdict "$s" FAIL "the kernel reported a fault during this stage (above, $(echo "$new" | wc -l) lines). THE RUN ENDS HERE: no further stage, nothing more programmed. Do not rescan, unload the driver or program a card: atium is rebooted first, with Jonah at the machine"
        break
    fi
    [ -z "$stoprun" ] || break
    if [ $failed = 1 ]; then
        rest=${stages#*" $s"}
        [ -z "$rest" ] || echo "read: stage $s failed: not run after it:$rest (name a stage to run it all the same)"
        break
    fi
done
echo "===== card_arrival $card: $verdicts  $(date -Is)"
[ $failed = 0 ] && case "$verdicts" in *SKIP*) echo "ARRIVAL $card: INCOMPLETE (a stage was skipped)"; exit 3;; *) echo "ARRIVAL $card: PASS (the stages run)";; esac || { echo "ARRIVAL $card: FAIL"; exit 1; }
