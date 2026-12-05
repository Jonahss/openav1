# The U250's first hour

A used Alveo U250 is on its way ("suspiciously cheap"). This is what happens on the day it arrives: what Jonah does
with his hands, what `bin/card_arrival.sh u250` then reads, and what each failure would mean for the project. The
flow that builds for it is `fpga/u200/build.sh --card u250` (the directory keeps its name: one flow, the card an
argument, `fpga/u200/cards.txt`).

Where a fact comes from is said beside it. "Read" means read from Vivado 2025.2.1 or from the U200 on 2026-12-03;
"from memory" and "data sheet, as noted on 2026-11-29" mean nobody has checked it against the card.

## What the card is

| | U200 (in atium) | U250 | source |
|---|---|---|---|
| part | xcu200-fsgd2104-2-e | xcu250-figd2104-2L-e | read: `get_parts`, board files au200 / au250 1.3 |
| LUT / block RAM / UltraRAM / DSP | 1,182,240 / 2,160 / 960 / 6,840 | 1,728,000 / 2,688 / 1,280 / 12,288 | read: part properties |
| SLRs, clock regions | 3 SLRs, 6 x 15 regions (five rows an SLR) | 4 SLRs, 8 x 16 regions (four rows an SLR) | read: `get_slrs`, `get_clock_regions` |
| JTAG IDCODE | x4B37093 (the card reads 14B37093) | x4B57093 | read: part property; the U200's from its chain |
| PCIe hard block of the edge connector | PCIE40E4_X1Y2, region X5Y5, SLR1 | PCIE40E4_X0Y1, region X7Y4, SLR1 | read: AMD's example design for the CMS IP, `get_sites` |
| PCIe transceivers (banks 224..227) | X5Y5 .. X5Y8, SLR1 | X7Y4 .. X7Y7, SLR1 | read: package pins of the board file |
| DDR4 bank 0 / 1 / 2 / 3 | SLR0 / SLR1 / SLR1 / SLR2 (I/O columns X2 and X4) | SLR0 / SLR1 / SLR2 / SLR3 (I/O column X4) | read: package pins of the board file |
| memory in the sockets | 4 x 8 GB RDIMM (MTA18ASF1G72PZ-2G6F1QI, 8 GB 1Rx4), 72 bits with ECC: a factory 32 GB card | 4 x 16 GB RDIMM (one read: MTA18ASF2G72PZ-2G9E1VI, 16 GB 1Rx4, PC4-2933Y, date 2145) | labels read by eye, 2026-12-04; `memtest.py` found 8 GB and 16 GB a bank (2026-12-04, 12-05) |
| memory the images are built for | 4 x 16 GB DDR4-2400, the board files' preset | the same | board files; on the U200 the top address bit of a bank has no effect |
| JTAG adapter on USB (manufacturer Xilinx) | product `A-U200-A32G`, serial 22100106600J | product `A-U250-P64G`, serial 21330834408C | read 2026-12-05 (kernel log / `lsusb`; Claw's journal for the U250's); in `cards.txt`, checked by stage `jtag` |
| labels | regulatory `A-U200-A`, no memory code | regulatory `A-U250-P64G` | Jonah's photos, 2026-12-04 |
| cooling | its own fan | passive: needs our two 40 mm fans and the printed duct | Jonah, 2026-11-29 |
| temperature limits | | warning 88 C, critical 97 C, the satellite controller cuts power at 107 C | data sheet, as noted on 2026-11-29 |

On both cards the decoder's DDR4 bank (bank 1) and the PCIe block are in SLR1, so the decoder's shell is the same
design. Each card has its own placement boxes, in its own clock regions (`cards.txt`): the U200's
are `pcie_pblock.xdc`; the U250's, `pcie_pblock_u250.xdc`, were drawn from its first routed image, which was placed
freely, put most of XDMA in SLR0 and missed by 0.062 ns on three paths into the PCIe block across the SLR boundary.

## Before the card arrives (done, 2026-12-03)

- `build.sh --card u250`, the decoder image and the test image routed for the U250 (results at the end of this file).
- The test image built for the U200 too, so the memory test can be proven on real hardware first (commands below).
- `bin/card_arrival.sh` run against the U200 for the stages that only read (`jtag`, `pcie`, `watch`).

## The physical steps (Jonah)

atium is shut down for this, so everything running on it is lost: tell Claw first, it parks the jobs. Power-ups of
this machine have hung before (POST code B253, 2026-11-06: memory initialisation with the mixed DIMM set, fixed by
running the four 64 GB sticks alone); if the front display stops at a code, read it out before touching anything.

1. `sudo shutdown -h now`, wait for the fans to stop, switch the supply off at the back, wait for the board LEDs to go
   dark. Touch the case before touching a card.
2. Look at the card before it goes in. Things worth a photo: the gold fingers of the edge connector (scratches,
   a lifted or burnt finger: PCIe lanes), the 8-pin power socket (browned plastic), bent heatsink fins, a missing
   bracket screw, any component that looks reworked, the micro-USB socket on the bracket.
3. A free x16 slot with a free slot's width beside it (the card is two slots wide and full length). From the board's
   own table (`dmidecode -t slot`, read 2026-12-03) the x16 slots are J6009 (in use: the display card), J3601 (in use:
   the U200), and J3603, J6001, J6002, J6000 (free). Whether the U200 stays in or comes out is your call on the day:
   the scripts name the cards (`--card`), so both may sit in the machine. Seat the card until the retention latch
   closes, screw the bracket down: a card hanging on its connector is how a link trains at x8.
4. Auxiliary power: one of the P620's graphics-card leads (the 6+2-pin ones) into the card's 8-pin socket, all
   eight pins. NEVER a CPU / EPS 8-pin lead: it fits badly, the polarity is opposite, and it kills the card (AMD's
   installation guide warns of exactly this; from memory). The data sheet's power figure for the card with 8 pins
   connected is 225 W; with only six it limits itself to less (from memory). The brief for this work says "two
   auxiliary leads": if the card has two sockets, both get a graphics-card lead; I expect one (from memory).
5. The two 40 mm fans and the printed duct on the card's tail, blowing ALONG the card towards the bracket (the
   heatsink's fins run lengthwise; the card has no fan of its own and will reach its limits in minutes under load
   without them). Fans on their own lead, running whenever the machine is on.
6. The second slim micro-USB cable from the bracket's JTAG socket to a USB port of atium itself.
7. Close up enough that the air path is the real one, power on. What you should see: the machine POSTs as usual;
   the card's status LEDs near the bracket light (which and what colour: not known to me, say what you see); the
   two fans turn; nothing smells hot. If the machine does not POST with the card in and does without it, stop
   there: that is a short on the card's 12 V or 3.3 V input, and the card goes back.

Tell Claw when it is up. From here it is `ssh`.

## What Claw runs

After a cold start neither card carries one of our images (they come up from their flash: the U200 as PCIe
`10ee:d000`; what the U250's flash holds is the previous owner's). First the usual start, then the U200 back to
work, then the newcomer:

```
source /opt/Xilinx/2025.2.1/Vivado/settings64.sh; nohup hw_server -s tcp::3121 > /dev/null 2>&1 &
lspci -d 10ee: -nn                                     # what the two cards say before anything is loaded
cat ~/measure1080/card_image.txt                       # READ it: restore programs whatever this names
bin/card_arrival.sh u200 restore pcie                  # the standing image back (the one that file names), and its link
bin/card_arrival.sh u250 jtag                          # 1: is it the right chip; then, WITH NO FANS, at once:
bin/card_arrival.sh u250 cool watch                    #    the near-empty helper image instead of what the flash loaded
bin/card_arrival.sh u250 load-memtest pcie board ddr4  # 2: test image; link, board health, 64 GB twice
bin/card_arrival.sh u250 decoder                       # 3: the decoder image, 1080p + six 4K clips bit-exact
bin/card_arrival.sh u250 soak                          # 4: two hours of 4K decoding under the temperature watch
```

The U250 loads the previous owner's image from its flash at EVERY power-on, and that image heats a card without
fans from 29 to 45 C in six minutes without levelling (2026-12-05). `cool` replaces it over JTAG with Vivado's
flash-access helper, a near-empty design: the card rested at 42 C under it and fell from 54 C within a minute. With
fans and duct on, `jtag watch` is the first step instead and `cool` is not needed.

`bin/card_arrival.sh u250` with no stage runs 1 to 4 in one go (without `cool` and `watch`). Every stage prints `read:` lines
(what it read) and one `STAGE <name>: PASS | FAIL | SKIP` line; the run is appended to
`~/logs/arrival-u250-<date>.txt`, the temperature samples of a stage go to
`~/logs/arrival-u250-<date>-<time>-<stage>.csv` (`watch`, `ddr4`, `decoder`, `soak`).
The first hour is steps 1 to 3; the soak is the second and third hour.

A FAIL ends the run: the stages after it are not run (the script says which). A card whose rails read wrong is not
programmed; a card whose memory fails is not soaked. A stage named on its own is run whatever an earlier run said.
Nothing waits without a limit: the JTAG reading 3 minutes, a programming run 5 (it takes about 35 s), `board` 2,
`ddr4` 11 minutes quick and 2 h 13 min in full, the temperature sampler its stage's time plus a margin. A programming
run that does not end is left behind and the run ends there: see the incident below before doing anything else.
Stage `decoder` is `bin/card_measure.sh`, whose own programming run has no such limit.

Stage `decoder` loads the U250's NEWEST decoder image that met timing (`~/logs/u200-builds.log`), or `--decoder-bit`.
That is right for a card that has no standing image yet. On the U200 it is not the way back to the standing image
(the newest image there is whatever was built last): that is `restore`.

Both JTAG cables hang off one `hw_server`; a card is found by its device name (`xcu250_0`), not by the order of the
cables, and on PCIe by the subsystem id our images carry (`fpga/u200/cards.txt`: U200 decoder 0001, U200 test image
0002, U250 decoder 0250, U250 test image 0252; every image is `10ee:a710`). `fpga/u200/card.sh u250 xdma` says
which `/dev/xdmaN_*` is the U250's: with two cards the numbers follow the order the driver found them.

## Which stages watch the temperature

The U250 has no fan of its own. No stage puts work on it without the temperature being read while it works:

| stage | what the card does | watched |
|---|---|---|
| `jtag` | nothing | one reading; FAIL above `--stop-c` |
| `watch` | nothing (whatever image it carries, idle) | the sampler, 5 minutes |
| `cool` | is programmed with the flash-access helper, about 35 s | no while programming; three readings 20 s apart after it, FAIL above `--stop-c` |
| `load-memtest`, `restore` | is programmed, about 35 s | no: the JTAG cable is programming |
| `pcie` | nothing (sysfs, one register) | no |
| `board` | nothing (register reads, 2 minutes at most) | no; it prints the satellite controller's temperatures once and fails at 85 C FPGA / 80 C elsewhere |
| `ddr4` | all four DDR4 controllers busy: about a minute with `--quick`, up to 2 h 13 min without | the sampler; and, when `board` has passed on this image, `memtest.py`'s own reading of the DIMMs |
| `decoder` | programmed by `bin/card_measure.sh`, then decodes | the sampler (silent while the programming runs) |
| `soak` | decodes 4K for two hours | the sampler |

The sampler is one piece of code for all three (`watch_begin`, `watch_run`, `watch_end` in the script; `soak` was
the first to have it): `fpga/u200/temp.sh` reads the FPGA's system monitor over JTAG every 10 s into the stage's CSV.
- The stage's tool is not started before the first sample is in. No sample within 90 s, or a first sample above
  `--stop-c`: `NOTHING WAS STARTED on the card`, FAIL.
- A sample above `--stop-c` (default 85; the card's own warning is at 88): the tool is stopped (asked, and after 30 s
  no longer asked), FAIL `stopped itself: FPGA above 85 C during ...` with the CSV's extremes and its name.
- No sample for 90 s (Vivado, `hw_server`, the cable): the tool is stopped the same way, FAIL `the temperature watch
  stopped (no temperature sample for N s ...)`. A passive card is not left working unwatched.
- A PASS line carries the CSV's extremes: `N samples, FPGA lo..hi C, VCCINT lo..hi V` and the CSV's name.
- While a `fpga/u200/program.sh` is alive (the one inside `card_measure.sh`; also anyone's on the other card) the
  sampler makes no reading (`temp.sh --hold-file`: one JTAG client at a time), nothing is stopped, and those seconds
  are not counted as silence. A programming run that never ends is therefore not ended by the watch either
  (`card_measure.sh`'s has no limit of its own): the FPGA is not configured for most of it.
- A stop takes the LOAD away. The card stays powered and configured, and no stage can take its power away: if the
  idle temperature itself climbs (`watch` says), the remedy is air or shutting atium down. Below that there is only
  the satellite controller's own cut at 107 C.

The DIMMs have no sensor on JTAG. Their temperatures are in the card management subsystem, which only the test
image carries. `memtest.py --dimm-stop-c 80 --fpga-stop-c <stop-c>` reads them itself, between its own transfers,
through the register mapping it already has (reads only, the very registers `cms.py` reads), and stops with
`TOO HOT: DIMM_TEMPn reads ...`; stage `ddr4` gives it those options when stage `board` has passed on the image now
on the card, and says `DIMM temperatures are NOT watched` when it has not. A second process (`cms.py` in a loop
beside `memtest.py`) was NOT used: two openers of one xdma device with DMA under way is nothing we have ever run.
During `decoder` and `soak` only the FPGA's temperature is watched: the decoder image has no management subsystem.

Seen on the U250 on 2026-12-05 (`~/logs/arrival-u250-2026-12-05.txt`): the sampler beside `memtest.py`, and
`memtest.py`'s own temperature readings (`ddr4 --quick` PASS, peak FPGA 56 C, DIMM 49 C). Not yet seen on a card:
the sampler beside `card_measure.sh`, and `temp.sh --hold-file` under a real Vivado (stage `decoder`); proven on
stand-ins only (a copy of the script with every tool replaced).

### No duct yet

If the card is here before the duct is printed, only what the card can do nearly idle, each step read before the next:

```
bin/card_arrival.sh u250 jtag --stop-c 70                          # the chip. Do not wait here: the flash's image is heating it
bin/card_arrival.sh u250 cool watch --stop-c 70                    # the helper image; five minutes idle under it (it should FALL)
bin/card_arrival.sh u250 load-memtest pcie board watch --stop-c 70 # test image; link; board; five minutes idle WITH our image
bin/card_arrival.sh u250 ddr4 --quick --stop-c 70                  # about a minute of memory traffic, watched
bin/card_arrival.sh u250 cool watch --stop-c 70                    # and back to the helper image: nothing else rests the card
```

What this order did on 2026-12-05 with no fans at all: 29 C at `jtag`; 42 C after five minutes of the flash's image;
under the test image 47.4 -> 53.8 C in three minutes and still rising (33.3 W on the board's own meter, idle);
`ddr4 --quick` peaked at 56 C. About 2 C a minute under any real image: a card with no fans gets minutes, not a
stage like the full `ddr4`, and it goes back under `cool` (or out of the machine) between steps.

- `--stop-c 70` is my margin for a card with no air, not a figure of AMD's: samples are 10 s apart and a stop only
  removes the load.
- `load-memtest` comes BEFORE `pcie`: `pcie` looks for a PCIe function of one of our images and fails without one
  (the previous owner's flash image is not ours), and a FAIL ends the run.
- `load-memtest`, `pcie` and `board` are not watched themselves (table above); the `watch` after them is: it is the
  idle temperature of the image `ddr4` will leave on the card. If either `watch` shows the temperature still climbing
  at the end of its five minutes (the last two samples are printed, the CSV has all), stop there: `ddr4` adds heat.
- `board` before `ddr4`, so the DIMM temperatures are watched too.
- Waiting for air: `ddr4` without `--quick` (up to two hours), `decoder`, `soak`.
- Between steps, with nothing running, nothing watches: `bin/card_arrival.sh u250 watch --watch-minutes N` is the
  way to keep reading. An idle card that is too hot can only be helped by air or by shutting atium down.

## The stages, and what a failure means

**jtag** reads the chain: the device's IDCODE (must be x4B57093: an xcu250), the DNA of each SLR (the chip's serial
number, written to the log: the record that it is this card), FPGA temperature and VCCINT / VCCAUX / VCCBRAM from
the system monitor. Needs nothing programmed. It also prints what the Xilinx JTAG adapters announce on USB (product
string and serial number, from sysfs, no JTAG): the card's own string of `cards.txt` (`A-U250-P64G`) must be among
them. The string carries the memory the card was built with (`A32G` on our U200: 4 x 8 GB; `64G`: 4 x 16 GB).
- No adapter announces the card's string: another card than the one `cards.txt` describes is on the cable.
- No device on the cable: cable, the card's USB-JTAG bridge, or a card that is not powered (look at the LEDs). With
  no JTAG we cannot load anything; the Vitis flash route is not ours. Likely a return.
- A different IDCODE: it is not a U250 (a U200 or U280 sold as one). The flow has no line for it in `cards.txt`.
- A rail outside its range, or a temperature that is not plausible while idle (above about 60 C with the fans on):
  regulator or thermal-interface trouble. Stop before loading anything heavy.

**watch** (five minutes of readings with nothing loaded) is the cooling check: the idle temperature should settle,
not climb.

**cool** loads Vivado's flash-access helper image through `fpga/u200/program.sh --card u250 --cool`: the small
design Vivado itself puts on the FPGA before it reads or writes the configuration flash (the flash part is in
`cards.txt`). Here it is only loaded; the flash is neither read nor written. The card's PCIe function goes away (its
record is removed), so every stage that needs an image fails until `load-memtest`, `decoder` or `restore` has run.
After a power cycle the flash's image is back: `cool` again.
- Not programmed / `no cfgmem part`: Vivado has no helper for that flash part; nothing changed on the card.
- `still reads N C`: even a near-empty FPGA is too hot: air, or shut atium down.
- On the U200 it has not been run (its flash part in `cards.txt` is taken to be the U250's); `restore` undoes it.

**load-memtest** programs the test image (`build.sh --card u250 --design memtest`: no decoder; XDMA, all four DDR4
banks, AMD's card management subsystem). After the load the script removes the card's old PCIe function and rescans.
- Programming fails (`DONE` does not go high): configuration logic or a damaged device. Return.
- Programmed but no PCIe function appears, first cause, FIXED 2026-12-05: the record of what the slot held before
  was still there and the rescan did not look behind it. That night the U250's slot held `1c9d:0103` (the previous
  owner's image, loaded from flash at power-on) at `0000:61:00.0`; `program.sh` only looked for Xilinx's vendor id,
  left the record, and our image appeared only after `echo 1 > /sys/bus/pci/devices/0000:61:00.0/remove` and a
  rescan by hand. `program.sh` now asks `fpga/u200/pci_stale.py` which records to drop: the card's own function,
  and any function without a driver whose record no longer matches what its configuration space answers (another
  vendor or device id, no answer, or a base address register back at zero). It never names a function with another
  card's subsystem id, a device with a driver of its own, or a bridge; its lines `removing ...` / `leaving ...` say
  why. Unit test: `fpga/u200/test_pci_stale.py` (stand-in sysfs trees, that night's among them); read against
  atium's 66 other PCI functions it names none. Not yet seen on a card.
- Programmed but no PCIe function appears, second cause: the slot's port did not train with what the flash held at power-up. The
  FPGA keeps its configuration over a WARM reboot, so reboot atium with Jonah at the machine, start `hw_server`
  again, and go on with `pcie`. If it still does not appear, the PCIe side of the card is dead (see pcie).

**pcie** reads the link from sysfs (`current_link_width`, `current_link_speed` against the maxima, the slot's port
too), `lspci`'s LnkCap / LnkSta, the AER error totals, whether the xdma driver is bound, and one register.
- x8 or x4 instead of x16: lanes are missing. Reseat once (a card not fully home does this). If it stays: damaged
  gold fingers or a dead transceiver quad. The decoder moves little data over PCIe and would run at x8, so the
  card is usable but not what was paid for; it is a reason to claim.
- 2.5 or 5 GT/s instead of 8: the link fell back, a marginal lane. Same judgement.
- Correctable errors counting up (the NOTE line): a marginal lane that still works; watch it over the soak, which
  fails if any PCIe error is counted during it.

**board** reads the satellite controller through the card management subsystem (`tools/host/cms.py`): the board's
12 V inputs and their currents, 3.3 V, the 1.2 / 1.8 / 0.85 / 0.9 V rails, DDR4 VPP, board, DIMM and cage
temperatures, fan, serial number, MAC addresses, the controller's firmware version.
- This is the least certain stage: the tool has never met a card (its register offsets are those of AMD's own driver;
  the subsystem's position in our image is from memory). "The subsystem does not answer" on the U250 while the same
  image answers on the U200 means the U250's satellite controller is dead or in its bootloader: the card may still
  work, but nothing then cuts its power at 107 C, and the soak's own stop at 85 C is the only guard.
- A 12 V input more than 8 % off: the lead or the supply, not the card. A core rail more than 5 % off: the card.
- What cannot be had this way at all: the fan's speed (ours are not the card's), anything about the regulators
  beyond voltage and current, the flash contents.

**ddr4** is the stage only this image can do (`tools/host/memtest.py`): the four calibration bits, each bank's size
as its addresses decode, then three 256 MB windows of each bank, then every byte written with a pattern made from its
address and read back, and again with the complement; the ECC counters, because one stuck data bit is corrected by
the 72-bit code and would pass the compare. The last lines name the sound banks. It runs under the temperature watch
(above), and with `board` passed it watches the DIMMs itself.
- `stopped itself: FPGA above ...` or `memtest.py stopped itself: ... TOO HOT ...`: the cooling does not hold four
  busy memory controllers. Nothing is known about the memory; the test image is idle on the card.
- The size a bank must have is the card's in `cards.txt` (U250: 16 GB, U200: 8 GB; `--bank-gb` overrides). A smaller
  bank on the U250 (`bank n size: 8192 MB ... address bit 33 has no effect`): the DIMM in that socket is not the
  16 GB part the card was sold with. The memory there is tested and may be sound; the card has less memory than
  sold. The decoder uses 2 GB at 0x1000_0000 of bank 1 and does not notice. (The U200 is such a card by build: a
  factory 32 GB card with 8 GB DIMMs under images configured for 16 GB; found 2026-12-04, below.)
- The counters after the first pass's writes are printed and not judged (`ECC after the first writes (not judged)`):
  the controller reads a cell before writing it and checks that read, and a cell nothing wrote since power-up fails
  the check. What counts is what is counted after that.
- A bank does not calibrate: a DIMM, its socket, or the FPGA's I/O bank. The DIMMs are ordinary RDIMMs in sockets
  (from memory): swap two and run again; if the fault moves with the stick it is a 16 GB RDIMM to replace.
- Bad words or corrected errors on one bank: the same swap test.
- For us: the decoder uses bank 1 only. A card with bank 1 sound and another bank bad still runs today's decoder;
  a card with bank 1 bad needs the decoder moved to another bank (`build.tcl`: `set bank`), which also moves it out
  of the PCIe block's SLR, and the price should reflect it.

**decoder** loads the U250's decoder image through `bin/card_measure.sh` (the same script that measures every U200
image): two 1080p clips and the six 4K clips, checked picture by picture against dav1d and run unchecked for the
frame rate. PASS means every picture identical and the image kept on the card. It runs under the temperature watch.
- `stopped itself` / `the temperature watch stopped`: `card_measure.sh` was ended where it was. The image it had
  loaded is on the card, idle; nothing was put back and no result was kept. On the U200 the way back is `restore`.
- Differences on a card that passed ddr4: logic or routing resources of the FPGA itself. One more build with
  another placement tells a build problem from a device problem.

**soak** loops the two heaviest 4K clips against their reference pictures for two hours, FPGA temperature and
rails every 10 s. It stops the decoding by itself above 85 C; that leaves the design idle but the card powered.
It stops the decoding the same way when the watch itself stops (no sample for 90 s: Vivado, `hw_server` or the cable):
a passive card is not left decoding unwatched.
PASS: every picture of every loop identical, no stop, no PCIe error counted.
- The temperature watch stopped: nothing is known about the card; look at `hw_server` and the cable, run `jtag`.
- Stopped itself: the cooling does not hold the load. Duct, fan direction, or the heatsink's contact.
- A mismatch after an hour that was not there at the start: marginal timing when hot, or memory; the log says which
  loop and which clip.

## The incident of 2026-12-03/04: only pread and pwrite on an xdma device

The first rehearsal of the memory test on the U200 ended with the card off the PCIe bus until a reboot. The first
version of `tools/host/memtest.py` read with `os.preadv`. The xdma driver (2025.2.0) serves vectored calls (`preadv`,
`readv`, `pwritev`, `writev`) through its asynchronous path, and for a synchronous call that is a kernel BUG
(`kernel BUG at fs/read_write.c:732!`, `do_iter_readv_writev`): the reading thread is killed inside the kernel, the
driver's worker then faults too (`engine_service_work`, `async_io_handler`), later transfers time out
(`xdma_xfer_submit ... timed out`), and a `program.sh` after that hung for good in the removal of the PCIe function.
The tool's unit test ran on ordinary files, where `preadv` works.

The rules since:
- Host tools reach an xdma device with `os.pread` / `os.pwrite` only (`tools/host/xdma.py` always did). A test in
  `tools/host/test_memtest.py` fails if any file under `tools/host` calls a vectored one.
- After ANY kernel fault in the driver, atium is rebooted (with Jonah there) before another card run: no rescan, no
  driver reload, no programming in between. `bin/card_arrival.sh` reads the kernel log before the first stage and
  after every stage, ends the run at the first new fault line, and does not start on a kernel that has had a fault.
- `memtest.py` cannot hang whatever the cause: 30 s a transfer, 600 s (quick) or 7200 s a run.
- A `program.sh` that has not ended after 5 minutes is left where it is (in that incident it sat in the kernel's
  removal of the PCIe function, where nothing can end it): `load-memtest` / `restore` FAIL and the run ends. Read
  where it is (`ps`, `sudo cat /proc/<pid>/stack`) before anything else; no second programming run beside it.

- Trying `card_arrival.sh` without a card (stub tools in a copy): the stubs must not be NAMED like the card tools.
  `card_measure.sh`, `clips4k.sh` and `idle_measure.sh` decide "card busy" from process names (`tools/host/decode.py`,
  `fpga/u200/program.sh`); on 2026-12-04 a stub `decode.py` that only slept, started by a sandbox copy of the soak
  stage, made a real measurement of the U200 abort with "card busy" and two more refuse to start. The stage functions
  cannot be run one by one outside the script today; a trial copy takes its tool paths from stubs with other names.

## What the U200 rehearsal of 2026-12-04 found

`ddr4 --quick` failed in 15 s on all four banks, with no hang and no kernel fault. What was read, and what it was:
- `33554432 bad words` a pass a bank, `first at 0x0 ... expected 0x0000000000000000, read 0x5fd29f05ffa53e0a`. That
  word is the pattern of address 0x2_0000_0000: on every bank an address and the address 8 GB above it are one place.
  The same numbers come out of `memtest.py` on a sparse file when address bit 33 is given no effect, and none when
  it has (`test_memtest.py`). In simulation the controller as built, with AMD's model of the 16 GB part, keeps 0,
  4, 8 and 12 GB apart (`bin/memtwin.sh direct`, `read check: 0 bad beats of 6`). The bit is the row address's top
  one (A16; `ddr4_v2_2_ui_cmd.sv`, address order ROW_COLUMN_BANK_INTLV). So the U200's DIMMs answer as 8 GB, and
  they are: read by eye the same day, MTA18ASF1G72PZ-2G6F1QI, 8 GB 1Rx4, and the card's JTAG adapter announces
  `A-U200-A32G`: a factory 32 GB card, not a 64 GB one with sticks swapped (its regulatory label, `A-U200-A`, has no
  memory code). The earlier guess here, "an 8 GB part or a two-rank one", is settled: 8 GB single-rank parts. The
  interconnect of the test image was not simulated; its ports carry all 34 address bits.
- `ECC after: status 0x3, corrected-error count 255 (first at controller address 0xff0010000000280f)`. The register
  map was right (read from the controller's source in the build). Bit 44 of that address is the controller's
  read-modify-write flag: the errors were counted on the reads it makes before writing, of cells never written. The
  standing decoder image's `status 3, count 255` on bank 1 has this cause or the one given below (reads of memory
  never written); either way it is not a fault of the memory.
`memtest.py` now finds each bank's size first and tests that, and clears the counters after the first writes. The
size a card's banks should have is in `cards.txt` (U200 8, U250 16) and is `ddr4`'s default. On the U250, 2026-12-05:
four banks of 16384 MB, 0 bad words, 0 corrected errors after the passes (`ddr4 --quick`).

## Proving the memory test on the U200 first (needs Claw's say)

The test image is built for the U200 as well (four banks there too). Loading it stops the decoder on the U200 until
the standing image is put back:

```
cat ~/measure1080/card_image.txt                                # READ it: this is what restore will put back
bin/card_arrival.sh u200 load-memtest pcie board ddr4 --quick   # the one-minute answer first (8 GB a bank: cards.txt)
bin/card_arrival.sh u200 ddr4                                   # then every byte twice (the test image is still on the card)
bin/card_arrival.sh u200 restore pcie                           # the image that file names back, and its link
```

After every one of them: `sudo dmesg | tail` (the script reads the kernel log itself and ends the run on a fault
line; read it all the same the first time a tool meets a card). If `load-memtest` or a later stage FAILS the test image
stays on the card: `restore` is run by hand, unless the FAIL was a kernel fault or a programming run that did not end.

(`~/measure1080/card_image.txt` is not touched by `load-memtest`: it keeps naming the decoder image that goes back.) A reason to do it beyond the proof: the U200's
bank 1 reads ECC status 3 and a corrected-error count of 255 (saturated) under the standing image (read 2026-12-03).
Reads of memory that was never written do that, and the decoder does read such memory, so it is probably not a
fault; the memory test clears the counters and settles it.

## The U250's flash as found (2026-12-05)

The card came with a previous owner's design in its configuration flash; it loads at every power-on (PCIe
`1c9d:0103`, a vendor id not in the public lists Claw searched). A copy was taken before anything else, read-only:

- The copy: atium `~/u250-flash/u250_flash_asfound.bin`, 134217728 bytes (the whole 1 Gbit flash), file mode
  read-only, sha256 beginning `0d05bff2acb22bfa9a1a` (Claw's journal, 2026-12-05).
- How (`~/u250-flash/flashread.sh`, Claw's script of that night, not in this repository): Vivado's hardware manager
  finds the `xcu250` device, `create_hw_cfgmem` with the part `mt25qu01g-spi-x1_x2_x4`, the flash-access helper is
  loaded (`create_hw_bitstream ... PROGRAM.HW_CFGMEM_BITFILE`, `program_hw_devices`), the temperature is read three
  times over a minute (the script stops if it is above 60 C or rose more than 6 C), then
  `readback_hw_cfgmem -file u250_flash_asfound.bin -format BIN -all`. Read that night: flash id `20 bb 21`, the
  readback took 6 min 40 s, the FPGA went from 45.4 to 42.4 C during it (it was under the helper image).
- What the copy holds (Claw's reading of it): two configuration images, one at 0x50 (not encrypted, IDCODE 04b57093,
  warm-boot address 0x04000000) and one at 0x4000050 (AES-encrypted).
- The procedure only READS. The flash is NEVER WRITTEN OR ERASED WITHOUT JONAH: no `program_hw_cfgmem`, no Vitis /
  `xbflash`. The previous owner's image is the only thing known to bring this card up from power-on, and the copy is
  the way back to it if the flash is ever rewritten. `cool` (above) uses the same helper image and touches the flash
  not at all.

## The images

Lines of `~/logs/u200-builds.log` (read 2026-12-04; an image is used only when its line says `rc=0` and `MET`):

| image | what | line |
|---|---|---|
| `u250-mt-9a84dec` | U250 test image | `rc=0 WNS -0.009 TNS -0.009 failing 1 WHS 0.009 WPWS 0.000 NOT-MET` |
| `u250-mtq-9a84dec` | its post-route repair: the U250 test image `load-memtest` picks | `rc=0 WNS 0.055 TNS 0.000 failing 0 WHS 0.009 WPWS 0.000 MET` |
| `u200-mt-29e9807` | U200 test image (loaded on the U200 on 2026-12-03: `pcie`, `board` PASS) | `rc=0 WNS 0.019 TNS 0.000 failing 0 WHS 0.010 WPWS 0.000 MET` |
| `u250-k4r90-29e9807` | U250 decoder, no placement boxes | `rc=0 WNS -0.062 TNS -0.158 failing 3 WHS 0.010 WPWS 0.000 NOT-MET` |
| `u250-k4rb90-519f3b7` | U250 decoder with the boxes, 4K, 4 tile engines, 90 MHz, before packed 10-bit pictures and the unrolled transform | `rc=0 WNS 0.007 TNS 0.000 failing 0 WHS 0.010 WPWS 0.000 MET` |

The U250 decoder image with the U200 standing image's options of 2026-12-04 (`--pk10 1 --itxu 1` added) is
`u250-k4b790-<commit>`; its line is in the build log when it is routed. The images above were built from commits of
this branch before it was rebased onto main (2026-12-04); those commits are kept by the branch `u250-pre-rebase`,
which `card_measure.sh` and the soak need for an image's host software: it stays until those images are retired.
