#!/usr/bin/env bash
# card.sh <card> <what>: what the host scripts need to know about an Alveo card of fpga/u200/cards.txt, so that none of
# them names a card by position (two cards may sit in the machine at once):
#   card.sh u250 field part|board|idcode|decoder|memtest|place|bankgb|flash|usb   a column of the card's line in cards.txt
#   card.sh u250 pci [decoder|memtest]    the PCI address (0000:61:00.0) of the card's function: vendor 10ee, device a710,
#                                         the subsystem id our images give that card (either design, or the one named).
#                                         Fails when there is none, or more than one
#   card.sh u250 design                   decoder or memtest: which of our images the card's function says is on it
#   card.sh u250 xdma [decoder|memtest]   N of /dev/xdmaN_user, _h2c_0, _c2h_0: the xdma driver's number for that function
#   card.sh u250 image-file               the file that names the image on the card (~/measure1080/card_image.txt for the
#                                         U200, as before there were two; card_image_<card>.txt for another)
# Everything is read from sysfs; nothing is written and nothing needs root.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
[ $# -ge 2 ] || { echo "usage: card.sh <card> field <name> | pci [design] | design | xdma [design] | image-file" >&2; exit 2; }
card=$1; what=$2; arg=${3:-}
line=$(grep "^$card " "$here/cards.txt") || { echo "card.sh: no card $card in $here/cards.txt" >&2; exit 2; }
read -r _ part board idcode sub_decoder sub_memtest place bankgb flash usb _ <<< "$line"
functions() {    # "<pci address> <design>" for every function that carries one of this card's subsystem ids
    local d s
    for d in /sys/bus/pci/devices/*; do
        [ "$(cat "$d/vendor" 2>/dev/null)" = 0x10ee ] && [ "$(cat "$d/device" 2>/dev/null)" = 0xa710 ] || continue
        s=$(cat "$d/subsystem_device"); s=${s#0x}
        [ "$s" = "$sub_decoder" ] && echo "$(basename "$d") decoder"
        [ "$s" = "$sub_memtest" ] && echo "$(basename "$d") memtest"
    done
    return 0
}
one() {          # the one function of the card (of design $1 when given)
    local f; f=$(functions | { [ -n "$1" ] && grep " $1\$" || cat; })
    [ -n "$f" ] || { echo "card.sh: no PCIe function 10ee:a710 with the $card's subsystem id (${1:-$sub_decoder or $sub_memtest}): not programmed with ${1:-one} of our images, or not enumerated" >&2; return 1; }
    [ "$(echo "$f" | wc -l)" = 1 ] || { echo "card.sh: more than one function for the $card: $(echo $f)" >&2; return 1; }
    echo "$f"
}
case "$what" in
    field) case "$arg" in part) echo "$part";; board) echo "$board";; idcode) echo "$idcode";; decoder) echo "$sub_decoder";; memtest) echo "$sub_memtest";; place) echo "$place";;
           bankgb) echo "$bankgb";; flash) echo "$flash";; usb) echo "$usb";;
           *) echo "card.sh: field is part, board, idcode, decoder, memtest, place, bankgb, flash or usb" >&2; exit 2;; esac;;
    pci) f=$(one "$arg"); echo "${f% *}";;
    design) f=$(one ""); echo "${f#* }";;
    xdma) f=$(one "$arg"); n=$(ls "/sys/bus/pci/devices/${f% *}/xdma" 2>/dev/null | sed -nE 's/^xdma([0-9]+)_user$/\1/p')
          [ -n "$n" ] || { echo "card.sh: the xdma driver is not bound to ${f% *} (no xdma<N>_user under it)" >&2; exit 1; }
          echo "$n";;
    image-file) [ "$card" = u200 ] && echo "$HOME/measure1080/card_image.txt" || echo "$HOME/measure1080/card_image_$card.txt";;
    *) echo "card.sh: unknown request $what" >&2; exit 2;;
esac
