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
| memory | 4 x 16 GB DDR4-2400 RDIMM, 72 bits with ECC | the same | board files' preset; not read from a card |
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
bin/card_arrival.sh u200 restore                       # the standing image back: the one ~/measure1080/card_image.txt names
bin/card_arrival.sh u250 jtag watch                    # 1: is it the right chip, is it cool while idle (5 min)
bin/card_arrival.sh u250 load-memtest pcie board ddr4  # 2: test image; link, board health, 64 GB twice
bin/card_arrival.sh u250 decoder                       # 3: the decoder image, 1080p + six 4K clips bit-exact
bin/card_arrival.sh u250 soak                          # 4: two hours of 4K decoding under the temperature watch
```

`bin/card_arrival.sh u250` with no stage runs 1 to 4 in one go (without `watch`). Every stage prints `read:` lines
(what it read) and one `STAGE <name>: PASS | FAIL | SKIP` line; the run is appended to
`~/logs/arrival-u250-<date>.txt`, the temperature samples go to `~/logs/arrival-u250-<date>-<time>-soak.csv`.
The first hour is steps 1 to 3; the soak is the second and third hour.

Both JTAG cables hang off one `hw_server`; a card is found by its device name (`xcu250_0`), not by the order of the
cables, and on PCIe by the subsystem id our images carry (`fpga/u200/cards.txt`: U200 decoder 0001, U200 test image
0002, U250 decoder 0250, U250 test image 0252; every image is `10ee:a710`). `fpga/u200/card.sh u250 xdma` says
which `/dev/xdmaN_*` is the U250's: with two cards the numbers follow the order the driver found them.

## The stages, and what a failure means

**jtag** reads the chain: the device's IDCODE (must be x4B57093: an xcu250), the DNA of each SLR (the chip's serial
number, written to the log: the record that it is this card), FPGA temperature and VCCINT / VCCAUX / VCCBRAM from
the system monitor. Needs nothing programmed.
- No device on the cable: cable, the card's USB-JTAG bridge, or a card that is not powered (look at the LEDs). With
  no JTAG we cannot load anything; the Vitis flash route is not ours. Likely a return.
- A different IDCODE: it is not a U250 (a U200 or U280 sold as one). The flow has no line for it in `cards.txt`.
- A rail outside its range, or a temperature that is not plausible while idle (above about 60 C with the fans on):
  regulator or thermal-interface trouble. Stop before loading anything heavy.

**watch** (five minutes of readings with nothing loaded) is the cooling check: the idle temperature should settle,
not climb.

**load-memtest** programs the test image (`build.sh --card u250 --design memtest`: no decoder; XDMA, all four DDR4
banks, AMD's card management subsystem). After the load the script removes the card's old PCIe function and rescans.
- Programming fails (`DONE` does not go high): configuration logic or a damaged device. Return.
- Programmed but no PCIe function appears: the slot's port did not train with what the flash held at power-up. The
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

**ddr4** is the stage only this image can do (`tools/host/memtest.py`): the four calibration bits, then three 256 MB
windows of each bank, then every byte of the 64 GB written with a pattern made from its address and read back, and
again with the complement; the ECC counters before and after, because one stuck data bit is corrected by the
72-bit code and would pass the compare. The last lines name the sound banks.
- A bank does not calibrate: a DIMM, its socket, or the FPGA's I/O bank. The DIMMs are ordinary RDIMMs in sockets
  (from memory): swap two and run again; if the fault moves with the stick it is a 16 GB RDIMM to replace.
- Bad words or corrected errors on one bank: the same swap test.
- For us: the decoder uses bank 1 only. A card with bank 1 sound and another bank bad still runs today's decoder;
  a card with bank 1 bad needs the decoder moved to another bank (`build.tcl`: `set bank`), which also moves it out
  of the PCIe block's SLR, and the price should reflect it.

**decoder** loads the U250's decoder image through `bin/card_measure.sh` (the same script that measures every U200
image): two 1080p clips and the six 4K clips, checked picture by picture against dav1d and run unchecked for the
frame rate. PASS means every picture identical and the image kept on the card.
- Differences on a card that passed ddr4: logic or routing resources of the FPGA itself. One more build with
  another placement tells a build problem from a device problem.

**soak** loops the two heaviest 4K clips against their reference pictures for two hours, FPGA temperature and
rails every 10 s. It stops the decoding by itself above 85 C; that leaves the design idle but the card powered.
PASS: every picture of every loop identical, no stop, no PCIe error counted.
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

## Proving the memory test on the U200 first (needs Claw's say)

The test image is built for the U200 as well (four banks there too). Loading it stops the decoder on the U200 until
the standing image is put back:

```
bin/card_arrival.sh u200 load-memtest pcie board ddr4
bin/card_arrival.sh u200 restore                       # the standing image back: the one ~/measure1080/card_image.txt names
```

(`~/measure1080/card_image.txt` is not touched by `load-memtest`: it keeps naming the decoder image that goes back.) A reason to do it beyond the proof: the U200's
bank 1 reads ECC status 3 and a corrected-error count of 255 (saturated) under the standing image (read 2026-12-03).
Reads of memory that was never written do that, and the decoder does read such memory, so it is probably not a
fault; the memory test clears the counters and settles it.

## The images

(The build results of the U250's decoder image and of the two test images are added here when they are routed.)
