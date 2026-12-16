# Chip figures: the decoder RTL as a standard-cell chip (K60-178)

This is the first measurement of openav1's RTL as silicon rather than as an FPGA image: gate count, memory,
flip-flops and pre-layout clock, using open-source tools and open libraries. The design is `main` at fad07b1 in the
configuration of the standing card image u200-k4b790-5de5f28:

- FBX 12, FBY 12
- FRAME_WIN 5 / 3
- SB128, TE 4, REF_RING 16
- RCH2, PK10
- ITX_LANES 2, ITX_UNROLL 1
- FRAME_URAM 1

Measured 2026-12-05 on atium. The flow is on branch `k60-chip` (`bin/chip_synth.sh`).

## Headline

**As written, the RTL reaches 300-320 MHz in none of the measured libraries.** One palette-syntax path,
170-210 gates deep, limits it to **143 MHz in Nangate45 (45 nm)** and **208 MHz in ASAP7 (7 nm)**.

That path is not typical of the design. In Nangate45 only **199 of about 1.5 million endpoints** miss 300 MHz, and
they sit in three blocks:

- palette syntax: 143 MHz
- CDEF direction search: 222 MHz
- block syntax: 268 MHz

With those three pipelined:

- **Nangate45** reaches **308 MHz before layout**. After the 6-15 % that placement cost on the blocks measured, that
  is **about 267-291 MHz, 3-17 % short of the bar**.
- **ASAP7** reaches **487 MHz before layout**. That is **about 423-461 MHz after placement, 32-54 % above the bar**.
- A **28 nm figure, interpolated** between the two (no open 28 nm library exists), lands at **about 346 MHz before
  layout and 300-327 MHz after: on the bar, with no margin**.

Size as written in Nangate45:

- **21.9 M NAND2-equivalents** of logic
- **1.52 M flip-flops**
- **269 Mbit (33 MB) of SRAM**, about half of it the frame and reference stores that a chip would keep in DRAM

The logic is 8.4 M NAND2-eq once the arrays the RTL reads asynchronously (the FPGA's LUT-RAM idiom) are made
synchronous.

## How far to trust these figures

- **Gate counts are a synthesis tool's, not a chip's.** yosys and ABC map the RTL to library cells. There is no
  placement, and the 9-10 % of buffers that OpenROAD adds for fanout is not counted in the census. Read the NAND2
  equivalents as good to a few tens of percent. They also depend on the library: the same netlist is 21.9 M in
  Nangate45 and 17.3 M in ASAP7, because the cell sets differ.
- **Clock figures are pre-layout, so they are optimistic.** "Clock" here means the worst register-to-register path:
  - ideal clock with a fixed transition
  - no wires
  - high-fanout nets buffered by logical effort, without placement
  - gates sized, but no timing-driven restructuring

  Placement measured on two blocks in Nangate45 cost **+5.7 %** of period (msac) and **+15.4 %** (coef_rd). A real
  whole-chip layout adds a clock tree with skew, routing detours and congestion, and on-chip variation margins.
  Those usually cost more, and they are not measured here.

  Jonah was told "typically 20-40 %". That came from general knowledge, and I found no source to cite for it. It
  stays a **stated uncertainty**: what is measured is 6-15 % on small blocks, and the full-chip figure is likely
  larger. The "after layout" figures above apply only the measured 6-15 % and should be read as upper ends.

  Measured since on eighteen blocks (docs/chip-layout.md, K60-185): the 6-15 % was taken with a wire capacitance
  half of ORFS's and a placement that ignores timing. With both corrected the blocks keep their pre-layout clock
  within -5 % to +9 % after placement; the decoder's top level and its memories are still not measured.
- **Memories are counted, not built.** Every array of 1 kbit or more with registered reads is a macro, counted in
  bits and ports. Its area, its timing, and whether an SRAM at that clock exists come from a memory compiler, and
  none is open for these libraries. The macros carry placeholder timing so that paths through them exist.
- **No open 28 nm library exists.** The 28 nm figures are an **interpolation** between Nangate45 and ASAP7, with the
  points and the rule shown below. The two libraries are not one family: Nangate45 is an academic library and ASAP7
  a predictive one. sky130 does not sit on the same line (see Timing). Treat 28 nm as a guess with that spread.

## Where the line was drawn

**Synthesised:** `dec_host`, which is the decoder core `dec_top` plus its register shell. The register shell is
0.6 % of the logic and stays in, because a chip needs one too. The source list is the U200 build's own
(`fpga/u200/build.sh --sources`, new) less `fpga/u200/*`.

**Left out as FPGA-only:**

- the Verilog wrappers `dec_host_v.v` and `phase_gen_v.v`
- `rf_ddr_bridge.sv`, with its `xpm_fifo_async` / `xpm_cdc` crossings to the DDR4 controller
- XDMA (PCIe), the DDR4 controller, and clocking

On a chip these become its own memory system and host interface, which are not designed yet.

**Kept as storage:** the UltraRAM primitive, through a behavioural stand-in (`synth/chip/URAM288.sv`), because the
decoder needs that storage whatever builds it.

## Method

`bin/chip_synth.sh <module|decoder> [--lib nangate45|asap7|sky130] [--clock-ps N] [--async-macros] ...` (header of the
script for every option). Open-source tools only:

1. **Front end**: yosys 0.69+154 of `toolchain/oss-cad-suite` with its slang plugin (`read_slang -D SYNTHESIS
   --allow-use-before-declare`). The sources are the U200 build's own list (`fpga/u200/build.sh --sources`, new on this
   branch) less `fpga/u200/*` (the Verilog wrappers and the XPM-FIFO DDR bridge), plus `synth/chip/URAM288.sv`, an
   ordinary-array stand-in for the Xilinx UltraRAM primitive (4096 x 72, two read/write ports, byte enables, optional
   output register) and `synth/chip/sanity.sv`. slang rejects `dec_host.sv:315`'s implicit port connections to signals
   declared later (`ref_planes`, `ref_dims`, `ref_scales`), which Vivado accepts: hence the flag.
2. **Datapath as a synthesis tool builds it**: `synth -booth -arith_tree` (Booth multipliers, carry-save adder trees)
   and `-extra-map +/choices/kogge-stone.v` (parallel-prefix carries). Without these yosys builds ripple carries.
3. **Memories** (`synth/chip/chip_mems.cc`, a yosys pass of ours, compiled on first use): after `memory -nomap`, every
   array of at least 1024 bits whose read ports are all synchronous becomes a blackbox macro (`csram_<n>` / `crom_<n>`)
   and is counted in bits, never as logic. An array read **asynchronously** (the FPGA's LUT-RAM idiom; no compiled
   SRAM does that) stays logic: flip-flops and read multiplexers at their full cost (`flops-async` in the tables).
   `--async-macros` turns those into macros too, as if the RTL read them synchronously: the other bound. Every array is
   listed in `mems.tsv` either way. Constant tables indexed by a signal (`case` tables yosys turns into ROMs,
   `rom-logic`: mc_filt's filter taps are 592 of them, 9.1 Mbit of nominal contents) stay logic and are minimised as
   constants by ABC; they are not flip-flops.
   One fix to the order was needed: an array read into an *array* of output registers (`fc_rstore.sv:142`,
   `q[c][i] <= mem[ra]`) is read through a second, small memory, so yosys's `memory_dff` cannot see the read as
   registered. The small arrays (under 1024 bits) are therefore mapped to flip-flops first (`chip_mems -mark_small`,
   `memory_map a:chip_small`) and `memory_dff` runs again. Without this, 33.4 Mbit of the decoder showed as
   asynchronous-read flip-flops; with it, 1.26 Mbit (fc_rstore's 192 arrays became the SRAMs they are on the FPGA).
3a. **Passes left out, and why**: yosys `synth`'s steps are written out in the script, less its two `check` passes
   (the first ran for over 20 minutes on the decoder without finishing; `check` runs on the mapped netlist instead,
   with the library cells loaded, and must report 0 problems), `opt_mem_priority` and the SAT step of
   `memory_share` (arrays written element by element in loops have hundreds of write ports, mc_filt 1001, itx_unr
   792, and their pairwise checks ran for over an hour). Leaving those two out can only leave logic in (write
   priority multiplexers), never take it out; on coef_rd the area moved from 179,717 to 179,164 um2 for other reasons
   (the order change) with the same memories.
4. **Mapping**: `dfflibmap` then ABC (`synth/chip/abc.script`): structural hashing, `&fraig`, `scorr`, `&dch -f`,
   `&nf -D <clock>`, then ABC's own buffering (fanout 16) and sizing. ABC's input driver and output load are the
   OpenROAD-flow-scripts (ORFS) platform values (`ABC_DRIVER_CELL`, `ABC_LOAD_IN_FF`), cells excluded as ORFS
   excludes them (`DONT_USE_CELLS`). The default yosys script's `dc2` / `dretime` were dropped: they turned the
   Kogge-Stone adder back into a ripple chain (ASAP7 32-bit adder 580 ps against 217 ps, measured).
5. **Repair** (OpenROAD 2026-02-17 in the LibreLane 3.0.14 container), with no placement, so every wire has length
   0:
   - `repair_design -pre_placement -buffer_gain 4.0` buffers high-fanout nets by logical effort and sizes gates.
     OpenROAD warns that `-buffer_gain` is deprecated (RSZ-0149).
   - Without `-pre_placement`, unplaced repair can size but not buffer. It left 1,141 fanout violations on the
     decoder, and one OA21 driving 1,296 flip-flops was timed at 5.2 ns in ASAP7.
   - Single modules also get `repair_timing` (sizing and buffering against the clock). The whole decoder does not:
     it is too large, and `--no-repair-timing` is used.
6. **Timing** (OpenSTA 2.7.0, same container):
   - **Clocks** are ideal (no skew, no clock tree) and arrive with a fixed transition, a clock tree's leaf slew:
     50 ps for Nangate45, 20 ps for ASAP7, 150 ps for sky130. That is an assumption. Without it, one input port
     "driving" 1.5 M flip-flops pushes the setup lookup off the table.
   - **Inputs** arrive at the clock edge; **outputs** are due at the next.
   - **Loads are pin loads only.** The liberty's `default_wire_load` is removed from the run's copy, because OpenSTA
     was applying it silently. The explicit wire-load model (`5K_hvratio_1_1`, `*_wlm.txt`) is reported for single
     modules only, because a 5k-gate model means nothing for a 10 M-cell design.
   - **Memory macros** get a liberty model of their own (`synth/chip/sram_lib.py`), with the standard-cell library's
     measurement thresholds. With its own 20/80 % thresholds against Nangate45's 30/70, OpenSTA's slew conversion
     compounded from one macro pin to the next (x1.5 each) on the decoder's 113-load nets, reaching slews of 1e19 ns.
   - **Macro timing values** are ORFS's placeholder macros: clock-to-output / setup of 0.305 / 0.050 ns (fakeram45)
     and 0.218 / 0.050 ns (fakeram7). sky130 uses 0.53 / 0.103 ns, from the OpenRAM macro's falling-edge output in
     `sky130_sram_2kbyte_1rw1r_32x512_8_TT_1p8V_25C.lib`, read as if from the rising edge, which is optimistic by
     half a cycle for that library. These make the paths into and out of memories visible; they do not measure
     them.
7. **Placement check** (`--place`, Nangate45, one module; measured on msac and coef_rd before the last three
   fixes of the day: clock transition, macro thresholds, pre-placement buffering. Re-timed unplaced with them,
   coef_rd moved from -0.632 to -0.646 ns, so the ratios stand): floorplan at 50 % utilisation, global and detailed
   placement, parasitics estimated from the placement (metal3 signal, metal5 clock as ORFS does), repair again, STA.
   This measures how far the pre-layout clock moves once wires exist, on blocks small enough to place quickly.
   The step has since grown (repair at a reachable clock, ORFS's wire RC, timing-driven placement, clock tree,
   global route) and the two figures here are superseded: docs/chip-layout.md.

## Libraries (files and corners)

| name | files | corner | NAND2 for gate equivalents |
|---|---|---|---|
| Nangate45 (FreePDK45 Open Cell Library) | ORFS `flow/platforms/nangate45/lib/NangateOpenCellLibrary_typical.lib`, `lef/NangateOpenCellLibrary.tech.lef`, `.macro.mod.lef` | typical, 1.1 V, 25 C | `NAND2_X1` 0.798 um2 |
| ASAP7 (predictive 7 nm) | ORFS `flow/platforms/asap7/lib/NLDM/asap7sc7p5t_{AO,OA,SIMPLE}_RVT_TT_nldm_211120.lib.gz`, `asap7sc7p5t_INVBUF_RVT_TT_nldm_220122.lib.gz`, `asap7sc7p5t_SEQ_RVT_TT_nldm_220123.lib`, `lef/asap7_tech_1x_201209.lef`, `asap7sc7p5t_28_R_1x_220121a.lef` | RVT, TT, 0.7 V | `NAND2x1_ASAP7_75t_R` (the `xp` cells are excluded) |
| sky130 hd | `~/pdk/sky130A/libs.ref/sky130_fd_sc_hd/lib/sky130_fd_sc_hd__tt_025C_1v80.lib`, `techlef/sky130_fd_sc_hd__nom.tlef`, `lef/sky130_fd_sc_hd.lef` (the Tiny Tapeout PDK already on atium) | tt, 1.8 V, 25 C | `sky130_fd_sc_hd__nand2_1` 3.754 um2 |

ORFS checkout: atium `~/chiplib/orfs` (sparse: the nangate45 and asap7 platforms only), commit 0db6e2b of 2026-12-04.

## Size

### Whole decoder, Nangate45

The RTL reads 1.26 Mbit of arrays **asynchronously**, which no compiled SRAM supports. So there are two bounds:

| | as written: async arrays as flip-flops + read muxes | async arrays as macros (`--async-macros`) |
|---|---:|---:|
| logic area | 17,445,630 um2 | 6,679,767 um2 |
| **NAND2 equivalents** (NAND2_X1 0.798 um2) | **21.86 M** | **8.37 M** |
| flip-flops | 1,518,692 | 269,050 |
| SRAM macros | 269.1 Mbit (32.8 MB) | 270.4 Mbit |
| ROM macros | 1.28 Mbit | 11.4 Mbit (mc_filt's filter-tap tables become ROMs) |
| macro instances | 1,059 | 1,878 |
| buffers added by repair (pre-placement) | +9.0 % area, 925,849 buffers | not repaired (timing not reported, see below) |
| `check` on the mapped netlist | 0 problems | 0 problems |

ASAP7, as written: 1,513,028 um2 = **17.30 M NAND2-eq** (NAND2x1_ASAP7_75t_R 0.08748 um2), with the same flip-flops
and memories. Repair added 989,597 buffers, +10.4 % area.

**21.9 M is the honest figure for the RTL as written.** The 8.4 M figure is what the same logic costs once every
asynchronous read is made synchronous. That is RTL work, item 4 of the to-do list, and each conversion adds a cycle
of latency to the read.

**Front-end check.** Under `--async-macros` both sides keep their arrays out of flip-flops, so the flip-flops per
block can be compared with the FPGA census (docs/footprint.md, Vivado FF):

| block | chip flip-flops | FPGA FF |
|---|---:|---:|
| u_fc | 82,898 | 83,095 |
| u_ts | 69,893 | 63,131 |
| u_rc | 42,576 | 35,619 |

The chip has a few more because arrays under 1 kbit are flops here and LUT RAM on the FPGA. Nothing was dropped.

The frame memories add about 57k flops that the FPGA keeps inside the URAM: the stand-in's output registers. A
compiled SRAM would hold those internally, so this is a small overcount.

### By block, Nangate45, as written (timing: ideal clock, no wires, see Timing)

total: logic 17445630 um2 = 21.862 M NAND2-eq, 1518692 flip-flops, SRAM macros 269104400 bits (32850 kB), ROM macros 1276960 bits, 1059 macro instances

| block | module | logic um2 | kNAND2-eq | % | flip-flops | SRAM bits | ROM bits | worst clk slack ns | clock MHz |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| dec_host | dec_host | 17445630 | 21861.7 | 100.0 | 1518692 | 269104400 | 1276960 | -6.005 | 143 |
| &nbsp;&nbsp;u_dec | dec_top | 17338587 | 21727.6 | 99.4 | 1507362 | 268963600 | 1276960 | -6.005 | 143 |
| &nbsp;&nbsp;&nbsp;&nbsp;u_fc | fc_top | 6734471 | 8439.2 | 38.6 | 589466 | 9038848 | 12288 | -3.513 | 222 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_p[0].u_pl | fc_plane | 2310791 | 2895.7 | 13.2 | 196805 | 2860032 | 4096 | -3.513 | 222 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_p[2].u_pl | fc_plane | 2211174 | 2770.9 | 12.7 | 196205 | 2860032 | 4096 | -3.239 | 236 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_p[1].u_pl | fc_plane | 2211051 | 2770.7 | 12.7 | 196205 | 2860032 | 4096 | -3.513 | 222 |
| &nbsp;&nbsp;&nbsp;&nbsp;u_ts | tile_engines | 5373104 | 6733.2 | 30.8 | 491805 | 47365744 | 133760 | -6.005 | 143 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_e[1].u_ts | tile_syntax | 1322188 | 1656.9 | 7.6 | 121126 | 11819196 | 33440 | -5.881 | 145 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_e[2].u_ts | tile_syntax | 1322152 | 1656.8 | 7.6 | 121126 | 11819196 | 33440 | -6.005 | 143 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_e[0].u_ts | tile_syntax | 1321524 | 1656.0 | 7.6 | 121126 | 11819196 | 33440 | -5.803 | 147 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_e[3].u_ts | tile_syntax | 1320909 | 1655.3 | 7.6 | 121126 | 11819196 | 33440 | -5.951 | 144 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(4 more under 100 k) | | 50192 | 62.9 | 0.3 | | | | | |
| &nbsp;&nbsp;&nbsp;&nbsp;u_rc | recon_top | 4535093 | 5683.1 | 26.0 | 349400 | 2486272 | 1130912 | -2.248 | 308 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_itx | itx2d | 1448681 | 1815.4 | 8.3 | 113262 | 1024 | 0 | -1.277 | 439 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_inter.u_lb | mc_lane | 542719 | 680.1 | 3.1 | 23543 | 718336 | 147456 | -1.272 | 440 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_inter.u_mc | mc_filt | 445343 | 558.1 | 2.6 | 19077 | 685568 | 147456 | -1.256 | 443 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_cfl | cfl | 343076 | 429.9 | 2.0 | 40106 | 0 | 0 | -2.227 | 310 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_ip | ipred | 328834 | 412.1 | 1.9 | 20798 | 0 | 0 | -2.248 | 308 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_inter.u_rf | ref_fetch | 89650 | 112.3 | 0.5 | 2265 | 32768 | 0 | -0.557 | 642 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(4 more under 100 k) | | 56262 | 70.5 | 0.3 | | | | | |
| &nbsp;&nbsp;&nbsp;&nbsp;g_fb0_uram.u_fb | frame_mem_uram_w | 295548 | 370.4 | 1.7 | 36430 | 70778880 | 0 | -0.313 | 762 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(4 more under 100 k) | | 292757 | 366.9 | 1.7 | | | | | |
| &nbsp;&nbsp;&nbsp;&nbsp;g_fb2_uram.u_fb2 | frame_mem_uram | 164410 | 206.0 | 0.9 | 20984 | 42467328 | 0 |  |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(144 more under 100 k) | | 136975 | 171.6 | 0.8 | | | | | |
| &nbsp;&nbsp;&nbsp;&nbsp;(10 more under 100 k) | | 223794 | 280.4 | 1.3 | | | | | |

### By block, Nangate45, async arrays as macros

total: logic 6679767 um2 = 8.371 M NAND2-eq, 269050 flip-flops, SRAM macros 270361736 bits (33003 kB), ROM macros 11425440 bits, 1878 macro instances

| block | module | logic um2 | kNAND2-eq | % | flip-flops | SRAM bits | ROM bits | worst clk slack ns | clock MHz |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| dec_host | dec_host | 6679767 | 8370.6 | 100.0 | 269050 | 270361736 | 11425440 | -20342028479031004280929042734468038656.000 | 0 |
| &nbsp;&nbsp;u_dec | dec_top | 6590143 | 8258.3 | 98.7 | 259770 | 270218888 | 11425440 | -20342028479031004280929042734468038656.000 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;u_fc | fc_top | 2661207 | 3334.8 | 39.8 | 82898 | 9550456 | 12288 | -11068632.000 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_p[0].u_pl | fc_plane | 955814 | 1197.8 | 14.3 | 27949 | 3030568 | 4096 | -14.698 | 64 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_p[2].u_pl | fc_plane | 852756 | 1068.6 | 12.8 | 27349 | 3030568 | 4096 | -11068632.000 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_p[1].u_pl | fc_plane | 851182 | 1066.6 | 12.7 | 27349 | 3030568 | 4096 | -11068632.000 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;u_rc | recon_top | 2232427 | 2797.5 | 33.4 | 42576 | 2795776 | 11228192 | -20342028479031004280929042734468038656.000 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_itx | itx2d | 626657 | 785.3 | 9.4 | 9075 | 105216 | 0 | -20342028479031004280929042734468038656.000 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_inter.u_lb | mc_lane | 430412 | 539.4 | 6.4 | 9421 | 733404 | 4710400 | -13581233306267582251732835118249672704.000 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_inter.u_mc | mc_filt | 343978 | 431.1 | 5.1 | 6433 | 699136 | 4710400 | -168443431054264266262442083331604480.000 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_ip | ipred | 225958 | 283.2 | 3.4 | 7717 | 13352 | 7808 | -7045358013327955079358888300112773120.000 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_inter.u_rf | ref_fetch | 89650 | 112.3 | 1.3 | 2265 | 32768 | 0 | -10380272929998777337145991145564667904.000 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(5 more under 100 k) | | 60090 | 75.3 | 0.9 | | | | | |
| &nbsp;&nbsp;&nbsp;&nbsp;u_ts | tile_engines | 1106015 | 1386.0 | 16.6 | 69893 | 47787632 | 184960 | -13581233306267582251732835118249672704.000 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_e[0].u_ts | tile_syntax | 255052 | 319.6 | 3.8 | 15648 | 11924668 | 46240 | -13581233306267582251732835118249672704.000 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_e[3].u_ts | tile_syntax | 255025 | 319.6 | 3.8 | 15648 | 11924668 | 46240 | -13581233306267582251732835118249672704.000 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_e[2].u_ts | tile_syntax | 254811 | 319.3 | 3.8 | 15648 | 11924668 | 46240 | -13581233306267582251732835118249672704.000 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_e[1].u_ts | tile_syntax | 254796 | 319.3 | 3.8 | 15648 | 11924668 | 46240 | -13581233306267582251732835118249672704.000 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(4 more under 100 k) | | 50192 | 62.9 | 0.8 | | | | | |
| &nbsp;&nbsp;&nbsp;&nbsp;g_fb0_uram.u_fb | frame_mem_uram_w | 295773 | 370.6 | 4.4 | 36430 | 70778880 | 0 | -0.673 | 598 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(4 more under 100 k) | | 292982 | 367.1 | 4.4 | | | | | |
| &nbsp;&nbsp;&nbsp;&nbsp;g_fb2_uram.u_fb2 | frame_mem_uram | 164410 | 206.0 | 2.5 | 20984 | 42467328 | 0 | 0.319 | 1468 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(144 more under 100 k) | | 136975 | 171.6 | 2.1 | | | | | |
| &nbsp;&nbsp;&nbsp;&nbsp;(10 more under 100 k) | | 118143 | 148.0 | 1.8 | | | | | |

### By block, ASAP7, as written

total: logic 1513028 um2 = 17.296 M NAND2-eq, 1518692 flip-flops, SRAM macros 269104400 bits (32850 kB), ROM macros 1276960 bits, 1059 macro instances

| block | module | logic um2 | kNAND2-eq | % | flip-flops | SRAM bits | ROM bits | worst clk slack ns | clock MHz |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| dec_host | dec_host | 1513028 | 17295.7 | 100.0 | 1518692 | 269104400 | 1276960 | -4.400 | 208 |
| &nbsp;&nbsp;u_dec | dec_top | 1504457 | 17197.7 | 99.4 | 1507362 | 268963600 | 1276960 | -4.400 | 208 |
| &nbsp;&nbsp;&nbsp;&nbsp;u_fc | fc_top | 585782 | 6696.2 | 38.7 | 589466 | 9038848 | 12288 | -2.332 | 366 |
| &nbsp;&nbsp;&nbsp;&nbsp;u_ts | tile_engines | 464857 | 5313.9 | 30.7 | 491805 | 47365744 | 133760 | -4.400 | 208 |
| &nbsp;&nbsp;&nbsp;&nbsp;u_rc | recon_top | 394115 | 4505.2 | 26.0 | 349400 | 2486272 | 1130912 | -1.652 | 487 |
| &nbsp;&nbsp;&nbsp;&nbsp;g_fb0_uram.u_fb | frame_mem_uram_w | 25353 | 289.8 | 1.7 | 36430 | 70778880 | 0 | -0.441 | 1189 |
| &nbsp;&nbsp;&nbsp;&nbsp;g_fb2_uram.u_fb2 | frame_mem_uram | 14039 | 160.5 | 0.9 | 20984 | 42467328 | 0 |  |  |
| &nbsp;&nbsp;&nbsp;&nbsp;(10 more under 100 k) | | 19300 | 220.6 | 1.3 | | | | | |

### The ranking against the FPGA census

| block | FPGA LUT (share of u_dec) | FPGA DSP | chip as written | chip, async arrays as macros |
|---|---:|---:|---:|---:|
| u_fc filter chain | 251,262 (38 %) | 1,036 | 38.6 % | 39.8 % |
| u_ts tile engines | 196,779 (30 %) | 120 | 30.8 % | 16.6 % |
| u_rc reconstruction | 150,478 (23 %) | 960 | 26.0 % | 33.4 % |
| frame memories fb0 + fb2, logic | 31,741 (5 %) | 0 | 2.6 % | 6.9 % |

Where they disagree:

1. **u_rc grows on a chip, from 23 % to 33 %.** Its 960 DSP slices are free on the FPGA and become gate
   multipliers on a chip. The inverse transform alone is 785 k NAND2-eq (9.4 %) once arrays are macros.
2. **u_ts shrinks on a chip once its arrays are SRAM, from 30 % to 17 %.** Much of the tile engines' FPGA cost is
   25k LUTRAM and lookup tables. As written those arrays are flip-flops, and u_ts keeps its FPGA share only by
   coincidence.
3. **The chip's real cost is memory, which the FPGA census hides in URAM and BRAM.** 269 Mbit of SRAM:
   - 132 Mbit in the 448 UltraRAMs of the frame and reference memories, which a chip would keep in DRAM behind a
     cache
   - 77 Mbit in the mode-info store `mi_store`
   - 23 Mbit in `mv_mem`
   - 19 Mbit in `fc_rstore`

   The rest is under 3 Mbit per module.
4. **Timing ranks differently from area.** The slowest blocks are not the big ones: palette syntax (`u_pal`, 0.3 %
   of the logic) sets the clock. Area and clock are separate to-do lists.

### Memories (Nangate45, as written; every array: `tools/chip_figures.py <out> --mems`)

| kind | module | arrays | total bits | shapes (width x depth) | read ports |
|---|---|---:|---:|---|---|
| SRAM | URAM288 | 448 | 132,120,576 | 72 x 4096 | 2s 0a |
| SRAM | mi_store | 153 | 77,058,048 | 41 x 262144, 5 x 16384, 84 x 3072 | 1s 0a |
| SRAM | mv_mem | 4 | 23,330,816 | 89 x 65536 | 1s 0a |
| SRAM | fc_rstore | 192 | 18,874,368 | 12 x 16384, 12 x 4096 | 1s 0a |
| SRAM | cdf_store | 8 | 2,953,968 | 246 x 1501 | 1s 0a |
| SRAM | lr_bstore | 12 | 2,359,296 | 96 x 2048 | 1s 0a |
| SRAM | lr_stream | 15 | 2,285,568 | 1296 x 512, 96 x 256 | 1s 0a |
| SRAM | cdef_stream | 6 | 1,776,384 | 576 x 1024, 576 x 4 | 1s 0a |
| SRAM | mc_filt | 26 | 1,371,136 | 48 x 1440, 64 x 568, 68 x 256 ... | 1s 0a |
| SRAM | lf_stream | 3 | 1,179,648 | 384 x 1024 | 1s 0a |
| SRAM | recon_top | 1 | 1,048,576 | 128 x 8192 | 1s 0a |
| SRAM | sr_stream | 42 | 898,560 | 9 x 256, 96 x 256 | 1s 0a |
| ROM | qm_rom | 1 | 802,560 | 8 x 100320 | 1s 0a |
| SRAM | seg_band | 4 | 786,432 | 48 x 4096 | 1s 0a |
| SRAM | coef_rd | 4 | 688,128 | 21 x 8192 | 1s 0a |
| SRAM | frame_state_w | 2 | 671,744 | 48 x 4096, 58 x 8192 | 1s 0a |
| SRAM | blk_ctx | 32 | 643,072 | 128 x 192, 256 x 4, 384 x 64 ... | 1s 0a, 2s 0a |
| SRAM | fc_top | 2 | 458,752 | 7 x 32768 | 1s 0a |
| flops-async | lf_cbuf | 33 | 313,344 | 192 x 32, 192 x 64 | 0s 1a |
| ROM | mc_filt | 32 | 294,912 | 9 x 1024 | 1s 0a |
| flops-async | mv_mem | 4 | 262,144 | 1024 x 64 | 0s 2a |
| SRAM | edge_line | 32 | 196,608 | 12 x 512 | 1s 0a |
| ROM | scan_rom | 5 | 167,200 | 10 x 3344 | 1s 0a |

Totals: ROM 1,276,960 bits (0.15 MB), SRAM 269,104,400 bits (32.08 MB), flops-async 1,257,336 bits (0.15 MB). Modules under 150 kbit are not listed. Read ports: s = synchronous (registered), a = asynchronous.

## Timing

**Method.** Timing comes from OpenSTA on the repaired netlist: ideal clocks with a fixed transition, inputs at the
clock edge, pin loads only.

- **Whole decoder:** `repair_design -pre_placement` buffers and sizes, but there is no `repair_timing`.
- **Single modules:** `repair_timing` is also run, and changes the period by 1-9 % (msac, table below).

"Needed ns" is the period minus the slack, i.e. path delay plus setup. "Cells on path" is logic depth in library
cells. These are all **before layout**.

### The tag guard (WF-65)

The three constraint scripts (`synth/chip/repair.tcl`, `sta.tcl`, `place.tcl`) source `synth/chip/tag_guard.tcl`
after their constraints. It exists because the timer in the container (OpenSTA as built into OpenROAD dcf36133,
2026-02-17, LibreLane 3.0.14) is many times slower when a design's number of timing tags is exactly a power of two.
With these constraints a design has four tags for each input port with an input delay and eight for the clock.

Measured on `tile_syntax` (2026-12-16): the first full timing of `netlist_rd.v` in OpenROAD, with the input delay
left off some ports to move the count (the timer's own `sta::tag_count`):

| netlist | ports with input delay | tags | first timing |
|---|---:|---:|---:|
| 1a7a735 | 508 | 2044 | 14 s |
| 1a7a735 | 509 | 2048 | 82 s |
| 1a7a735 | 1020 | 4092 | 14 s |
| 1a7a735 | 1021 | 4096 | 154 s |
| fce633c | 2044 | 8188 | 15 s |
| fce633c | 2045 | 8192 | 283 s |
| fce633c | 2046 (all) | 8192 | 283 s |
| 1a7a735 | 2045 | 8192 | 292 s |
| 1a7a735 | 2046 | 8196 | 15 s |
| 1a7a735 | 2061 (all) | 8252 | 15 s |
| fce633c, with the guard | 2046 (all) | 8200 | 15 s |

(Ports without an input delay share four tags, which is why 2045 and 2046 ports both give 8192 on fce633c.) K60-201
left `tile_syntax` with 2046 inputs besides `clk`: 4 x 2046 + 8 = 8192. Its `repair_design` then took 30 min
instead of 2, and `repair_timing` did not end in the 3.4 hours it was given.

- **Where the time goes:** every sample (gdb) of the slow timing is in `Search::findTag ->
  UnorderedSet<Tag*>::findKey -> Tag::cmp`; 4 clock infos, about 4.0 M paths, as in the fast case.
- **Ruled out:** the netlist (both netlists are fast and slow by the count alone), the memory macros' timing model,
  combinational loops (`check_setup -loops`), latches, and the number of paths.
- **Not known:** the mechanism inside the timer. The cost doubles with the count, which fits a lookup that walks
  every tag, but the source was not read.

**What the guard does.** It works the count out as 4 x (ports given an input delay) + 8 x (clocks); the timer's own
count exists only after a full timing, which is the slow thing. When that sum is a power of two of 1024 or more, one
input gets a second, equal input delay from a virtual clock of the `clk` period (eight more tags, no arrival
changed) and the log has `TAG_GUARD <module>: <n> timing tags, neutral constraint added (WF-65)`. Otherwise nothing
is added and nothing is printed. After the first timing the real count is read; `TAG_GUARD_MISSED` in a log means
the sum was wrong for that design (eight tags a clock is measured for `clk` alone, not for `clk2x`).

Checked: the base `tile_syntax` (8252, no guard line) repairs to -1.347 ns with 760 resized / 25 cloned / 232 pin
swaps, as before; with the constraint forced on it, the same figures; `tile_syntax` of fce633c prints the line and
repairs to -1.346 ns in minutes; `coef_rd` (no guard line) gives byte-identical netlists and STA reports with and
without the change.

### Endpoints that miss each clock, by block

The decoder has about 1.5 M flip-flop and macro endpoints; the listing is capped at the worst million, which covers
every failing one. Generate copies are merged (`g_e[*]` = all four tile engines).

**Nangate45**

group clk: 1000000 endpoints listed; missing 200 MHz: 88, 250 MHz: 175, 300 MHz: 199, 400 MHz: 4533, 500 MHz: 174962

| block (generate copies merged) | worst needed ns | MHz | miss 200 | miss 250 | miss 300 | miss 400 | miss 500 | endpoints |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| u_dec/u_ts/g_e[*].u_ts/u_blk/u_pal | 7.005 | 143 | 88 | 91 | 100 | 100 | 221 | 102320 |
| u_dec/u_fc/g_p[*].u_pl/u_cdef/u_dir | 4.513 | 222 | 0 | 84 | 87 | 152 | 490 | 7627 |
| u_dec/u_ts/g_e[*].u_ts/u_blk | 3.727 | 268 | 0 | 0 | 12 | 347 | 1130 | 8228 |
| u_dec/u_rc/u_ip | 3.248 | 308 | 0 | 0 | 0 | 286 | 633 | 14115 |
| u_dec/u_rc/u_cfl | 3.227 | 310 | 0 | 0 | 0 | 3113 | 12338 | 15444 |
| u_dec/u_rc/g_ws.u_ws | 3.165 | 316 | 0 | 0 | 0 | 138 | 211 | 848 |
| u_dec/u_rc | 2.892 | 346 | 0 | 0 | 0 | 83 | 84127 | 124783 |
| u_dec/u_fc/g_p[*].u_pl/u_feed | 2.786 | 359 | 0 | 0 | 0 | 72 | 102 | 144216 |
| u_dec/u_ts/g_e[*].u_ts/u_lr | 2.702 | 370 | 0 | 0 | 0 | 36 | 131 | 360 |
| u_dec/u_ts/g_e[*].u_ts/u_msac | 2.609 | 383 | 0 | 0 | 0 | 14 | 476 | 3139 |
| u_dec/u_fc/g_p[*].u_pl/u_lr/u_ab0 | 2.550 | 392 | 0 | 0 | 0 | 96 | 105 | 351 |
| u_dec/u_fc/g_p[*].u_pl/u_lr/u_ab1 | 2.545 | 393 | 0 | 0 | 0 | 96 | 105 | 351 |
| u_dec/u_ts/g_e[*].u_ts/u_cdf | 2.463 | 406 | 0 | 0 | 0 | 0 | 48 | 1040 |
| u_dec/u_fc/g_p[*].u_pl/u_lr/u_f | 2.436 | 411 | 0 | 0 | 0 | 0 | 346 | 2950 |
| u_dec/u_fc/g_p[*].u_pl/u_lf/g_bh[*].u_f | 2.410 | 415 | 0 | 0 | 0 | 0 | 160 | 1608 |
| u_dec/u_fc/g_p[*].u_pl/u_lf/g_cb[*].u_c | 2.368 | 422 | 0 | 0 | 0 | 0 | 62688 | 92160 |
| u_dec/u_fc/g_p[*].u_pl/u_lr | 2.334 | 428 | 0 | 0 | 0 | 0 | 57 | 2277 |
| u_dec/u_fc/g_p[*].u_pl/u_lr/u_v | 2.332 | 429 | 0 | 0 | 0 | 0 | 484 | 1749 |
| u_dec/u_ts/g_e[*].u_ts/u_blk/u_mvs | 2.277 | 439 | 0 | 0 | 0 | 0 | 2908 | 5060 |
| u_dec/u_rc/u_itx | 2.277 | 439 | 0 | 0 | 0 | 0 | 2628 | 7029 |
| u_dec/u_rc/g_inter.u_lb/u_mc | 2.272 | 440 | 0 | 0 | 0 | 0 | 2406 | 7697 |
| u_dec/u_rc/g_inter.u_mc | 2.256 | 443 | 0 | 0 | 0 | 0 | 2055 | 7728 |
| u_dec/u_ts/g_e[*].u_ts/u_coef | 2.248 | 445 | 0 | 0 | 0 | 0 | 4 | 53939 |
| u_dec/u_fc/g_p[*].u_pl/u_cdef | 2.228 | 449 | 0 | 0 | 0 | 0 | 15 | 20123 |
| u_dec/u_ts/g_e[*].u_ts/u_sq_c | 2.206 | 453 | 0 | 0 | 0 | 0 | 33 | 148 |
| u_dec/u_fc/g_p[*].u_pl/u_sra | 2.198 | 455 | 0 | 0 | 0 | 0 | 579 | 12357 |
| u_dec/u_fc/g_p[*].u_pl/u_lf | 2.174 | 460 | 0 | 0 | 0 | 0 | 147 | 6086 |
| u_dec/u_ts/g_e[*].u_ts/u_sq_k | 2.154 | 464 | 0 | 0 | 0 | 0 | 16 | 148 |
| u_dec/u_rc/u_itx/g_unr.u_unr | 2.121 | 471 | 0 | 0 | 0 | 0 | 73 | 14351 |
| u_dec/u_ts/g_e[*].u_ts/u_mvm | 2.047 | 489 | 0 | 0 | 0 | 0 | 1 | 65712 |

**ASAP7**

group clk: 1000000 endpoints listed; missing 200 MHz: 0, 250 MHz: 76, 300 MHz: 88, 400 MHz: 178, 500 MHz: 223

| block (generate copies merged) | worst needed ns | MHz | miss 200 | miss 250 | miss 300 | miss 400 | miss 500 | endpoints |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| u_dec/u_ts/g_e[*].u_ts/u_blk/u_pal | 4.800 | 208 | 0 | 76 | 88 | 100 | 100 | 102312 |
| u_dec/u_fc/g_p[*].u_pl/u_cdef/u_dir | 2.732 | 366 | 0 | 0 | 0 | 78 | 87 | 6710 |
| u_dec/u_ts/g_e[*].u_ts/u_blk | 2.450 | 408 | 0 | 0 | 0 | 0 | 12 | 8023 |
| u_dec/u_rc/g_ws.u_ws | 2.052 | 487 | 0 | 0 | 0 | 0 | 24 | 666 |
| u_dec/u_rc/u_ip | 1.920 | 521 | 0 | 0 | 0 | 0 | 0 | 14213 |
| u_dec/u_rc/u_cfl | 1.832 | 546 | 0 | 0 | 0 | 0 | 0 | 15416 |
| u_dec/u_fc/g_p[*].u_pl/u_feed | 1.790 | 559 | 0 | 0 | 0 | 0 | 0 | 145400 |
| u_dec/u_rc | 1.776 | 563 | 0 | 0 | 0 | 0 | 0 | 122765 |
| u_dec/u_ts/g_e[*].u_ts/u_msac | 1.715 | 583 | 0 | 0 | 0 | 0 | 0 | 3100 |
| u_dec/u_ts/g_e[*].u_ts/u_lr | 1.683 | 594 | 0 | 0 | 0 | 0 | 0 | 359 |
| u_dec/u_fc/g_p[*].u_pl/u_sra | 1.620 | 617 | 0 | 0 | 0 | 0 | 0 | 12879 |
| u_dec/u_ts/g_e[*].u_ts/u_cdf | 1.600 | 625 | 0 | 0 | 0 | 0 | 0 | 1040 |
| u_dec/u_fc/g_p[*].u_pl/u_lr/u_f | 1.571 | 637 | 0 | 0 | 0 | 0 | 0 | 2854 |
| u_dec/u_fc/g_p[*].u_pl/u_lr/u_ab0 | 1.555 | 643 | 0 | 0 | 0 | 0 | 0 | 348 |
| u_dec/u_fc/g_p[*].u_pl/u_lr/u_ab1 | 1.550 | 645 | 0 | 0 | 0 | 0 | 0 | 348 |
| u_dec/u_fc/g_p[*].u_pl/u_lf/g_bh[*].u_f | 1.537 | 651 | 0 | 0 | 0 | 0 | 0 | 2036 |

### The ten worst decoder paths

Group `clk` is the decoder clock. Group `clk2x` is the frame memory's double-pumped clock, timed here at half the
period. On the FPGA the clk to clk2x requests carry a two-cycle setup exception (fpga/u200/sys.xdc:15), which this
STA does not apply. With a full clk period, these paths need 2.23 ns in Nangate45 and 1.43 ns in ASAP7, so they
don't bind at 300 MHz. They are listed so that the double-pumped memory's own paths stay visible.

Nangate45:

| # | group | startpoint | endpoint | cells on path | arrival ns | slack ns |
|---:|---|---|---|---:|---:|---:|
| 1 | clk | u_dec/u_ts/g_e[2].u_ts/u_blk/_87794_ | u_dec/u_ts/g_e[2].u_ts/u_blk/u_pal/_220964_ | 176 | 6.977 | -6.005 |
| 2 | clk | u_dec/u_ts/g_e[2].u_ts/u_blk/_87794_ | u_dec/u_ts/g_e[2].u_ts/u_blk/u_pal/_220965_ | 175 | 6.968 | -5.994 |
| 3 | clk | u_dec/u_ts/g_e[2].u_ts/u_blk/_87794_ | u_dec/u_ts/g_e[2].u_ts/u_blk/u_pal/_220966_ | 174 | 6.935 | -5.960 |
| 4 | clk | u_dec/u_ts/g_e[3].u_ts/u_blk/_86546_ | u_dec/u_ts/g_e[3].u_ts/u_blk/u_pal/_220652_ | 168 | 6.923 | -5.951 |
| 5 | clk | u_dec/u_ts/g_e[3].u_ts/u_blk/_86546_ | u_dec/u_ts/g_e[3].u_ts/u_blk/u_pal/_220654_ | 167 | 6.902 | -5.928 |
| 6 | clk | u_dec/u_ts/g_e[3].u_ts/u_blk/_86546_ | u_dec/u_ts/g_e[3].u_ts/u_blk/u_pal/_220653_ | 166 | 6.871 | -5.901 |
| 7 | clk | u_dec/u_ts/g_e[1].u_ts/u_blk/_87794_ | u_dec/u_ts/g_e[1].u_ts/u_blk/u_pal/_221452_ | 171 | 6.853 | -5.881 |
| 8 | clk | u_dec/u_ts/g_e[2].u_ts/u_blk/_87794_ | u_dec/u_ts/g_e[2].u_ts/u_blk/u_pal/_220951_ | 171 | 6.846 | -5.871 |
| 9 | clk | u_dec/u_ts/g_e[1].u_ts/u_blk/_87794_ | u_dec/u_ts/g_e[1].u_ts/u_blk/u_pal/_221453_ | 170 | 6.844 | -5.870 |
| 10 | clk | u_dec/u_ts/g_e[2].u_ts/u_blk/_87794_ | u_dec/u_ts/g_e[2].u_ts/u_blk/u_pal/_220956_ | 171 | 6.843 | -5.869 |
| 11 | clk2x | u_dec/u_rc/_1286398_ | u_dec/g_fb0_uram.u_fb/g_bank[3].u_m/u_c/_8551_ | 57 | 2.232 | -1.757 |
| 12 | clk2x | u_dec/u_rc/_1286398_ | u_dec/g_fb0_uram.u_fb/g_bank[0].u_m/u_c/_8432_ | 56 | 2.223 | -1.749 |
| 13 | clk2x | u_dec/u_rc/_1286398_ | u_dec/g_fb0_uram.u_fb/g_bank[1].u_m/u_c/_8432_ | 56 | 2.223 | -1.749 |
| 14 | clk2x | u_dec/u_rc/_1286398_ | u_dec/g_fb0_uram.u_fb/g_bank[2].u_m/u_c/_8432_ | 56 | 2.223 | -1.749 |
| 15 | clk2x | u_dec/u_rc/_1286398_ | u_dec/g_fb0_uram.u_fb/g_bank[3].u_m/u_c/_8553_ | 57 | 2.217 | -1.743 |
| 16 | clk2x | u_dec/u_rc/_1286398_ | u_dec/g_fb0_uram.u_fb/g_bank[3].u_m/u_c/_8552_ | 57 | 2.204 | -1.732 |
| 17 | clk2x | u_dec/u_rc/_1286398_ | u_dec/g_fb0_uram.u_fb/g_bank[0].u_m/u_c/_8433_ | 56 | 2.203 | -1.731 |
| 18 | clk2x | u_dec/u_rc/_1286398_ | u_dec/g_fb0_uram.u_fb/g_bank[1].u_m/u_c/_8433_ | 56 | 2.203 | -1.731 |
| 19 | clk2x | u_dec/u_rc/_1286398_ | u_dec/g_fb0_uram.u_fb/g_bank[2].u_m/u_c/_8433_ | 56 | 2.203 | -1.731 |
| 20 | clk2x | u_dec/u_rc/_1286398_ | u_dec/g_fb0_uram.u_fb/g_bank[3].u_m/u_c/_8554_ | 57 | 2.185 | -1.710 |

ASAP7:

| # | group | startpoint | endpoint | cells on path | arrival ns | slack ns |
|---:|---|---|---|---:|---:|---:|
| 1 | clk | u_dec/u_ts/g_e[2].u_ts/u_blk/_81246_ | u_dec/u_ts/g_e[2].u_ts/u_blk/u_pal/_254494_ | 210 | 4.803 | -4.400 |
| 2 | clk | u_dec/u_ts/g_e[2].u_ts/u_blk/_81246_ | u_dec/u_ts/g_e[2].u_ts/u_blk/u_pal/_254496_ | 208 | 4.770 | -4.379 |
| 3 | clk | u_dec/u_ts/g_e[2].u_ts/u_blk/_81246_ | u_dec/u_ts/g_e[2].u_ts/u_blk/u_pal/_254495_ | 208 | 4.781 | -4.379 |
| 4 | clk | u_dec/u_ts/g_e[3].u_ts/u_blk/_80461_ | u_dec/u_ts/g_e[3].u_ts/u_blk/u_pal/_254408_ | 206 | 4.765 | -4.374 |
| 5 | clk | u_dec/u_ts/g_e[3].u_ts/u_blk/_80461_ | u_dec/u_ts/g_e[3].u_ts/u_blk/u_pal/_254409_ | 205 | 4.740 | -4.349 |
| 6 | clk | u_dec/u_ts/g_e[3].u_ts/u_blk/_80461_ | u_dec/u_ts/g_e[3].u_ts/u_blk/u_pal/_254410_ | 205 | 4.736 | -4.345 |
| 7 | clk | u_dec/u_ts/g_e[1].u_ts/u_blk/_81246_ | u_dec/u_ts/g_e[1].u_ts/u_blk/u_pal/_254236_ | 207 | 4.729 | -4.337 |
| 8 | clk | u_dec/u_ts/g_e[1].u_ts/u_blk/_81246_ | u_dec/u_ts/g_e[1].u_ts/u_blk/u_pal/_254237_ | 206 | 4.710 | -4.318 |
| 9 | clk | u_dec/u_ts/g_e[1].u_ts/u_blk/_81246_ | u_dec/u_ts/g_e[1].u_ts/u_blk/u_pal/_254238_ | 204 | 4.707 | -4.315 |
| 10 | clk | u_dec/u_ts/g_e[2].u_ts/u_blk/_81246_ | u_dec/u_ts/g_e[2].u_ts/u_blk/u_pal/_254481_ | 206 | 4.706 | -4.315 |
| 11 | clk2x | u_dec/u_rc/_1526595_ | u_dec/g_fb0_uram.u_fb/g_bank[0].u_m/u_c/_9202_ | 57 | 1.433 | -1.243 |
| 12 | clk2x | u_dec/u_rc/_1526595_ | u_dec/g_fb0_uram.u_fb/g_bank[1].u_m/u_c/_9202_ | 57 | 1.433 | -1.243 |
| 13 | clk2x | u_dec/u_rc/_1526595_ | u_dec/g_fb0_uram.u_fb/g_bank[2].u_m/u_c/_9202_ | 57 | 1.433 | -1.243 |
| 14 | clk2x | u_dec/u_rc/_1526595_ | u_dec/g_fb0_uram.u_fb/g_bank[3].u_m/u_c/_9162_ | 57 | 1.427 | -1.237 |
| 15 | clk2x | u_dec/u_rc/_1526595_ | u_dec/g_fb0_uram.u_fb/g_bank[0].u_m/u_c/_9203_ | 57 | 1.432 | -1.230 |
| 16 | clk2x | u_dec/u_rc/_1526595_ | u_dec/g_fb0_uram.u_fb/g_bank[1].u_m/u_c/_9203_ | 57 | 1.432 | -1.230 |
| 17 | clk2x | u_dec/u_rc/_1526595_ | u_dec/g_fb0_uram.u_fb/g_bank[2].u_m/u_c/_9203_ | 57 | 1.432 | -1.230 |
| 18 | clk2x | u_dec/u_rc/_1526595_ | u_dec/g_fb0_uram.u_fb/g_bank[0].u_m/u_l/_15557_ | 55 | 1.419 | -1.229 |
| 19 | clk2x | u_dec/u_rc/_1526595_ | u_dec/g_fb0_uram.u_fb/g_bank[1].u_m/u_l/_15557_ | 55 | 1.419 | -1.229 |
| 20 | clk2x | u_dec/u_rc/_1526595_ | u_dec/g_fb0_uram.u_fb/g_bank[2].u_m/u_l/_15557_ | 55 | 1.419 | -1.229 |

The worst path is one 4-engine-wide structure. It starts at a register of block syntax (`u_blk`) and ends at the
palette registers (`u_pal`), 166-176 cells deep in Nangate45 and 204-210 in ASAP7. No single cell on it takes more
than 0.12 ns: it is logic depth, not a slow gate. On the FPGA it fits the 11.1 ns of 90 MHz. The flip-flop names are
the netlist's own (`_87794_`), so naming the RTL signal needs a trace in `rtl/pal_syntax.sv`, which is the first
item for the chip RTL.

### The entropy decoder (msac)

msac is the long path on the FPGA, and on a chip it is not the limit.

| library | msac in the decoder (as the decoder runs) | msac alone, with `repair_timing` | msac alone, without |
|---|---|---|---|
| Nangate45 | 2.609 ns, **383 MHz** | 1.498 ns, 668 MHz | 1.639 ns, 610 MHz |
| ASAP7 | 1.715 ns, **583 MHz** | 1.091 ns, 917 MHz | 1.103 ns, 907 MHz |
| sky130 | not run (whole decoder not synthesised in sky130) | 6.419 ns, 156 MHz | 6.695 ns, 149 MHz |

The figure inside the decoder is worse than msac alone because of what surrounds it: the paths that end in msac
start in its neighbours' registers.

### Clock range per library

| | as written | the three blocks pipelined (palette, CDEF direction, block syntax) | the same, after measured placement loss (+6 to +15 %) |
|---|---:|---:|---:|
| Nangate45 (45 nm) | 143 MHz | 308 MHz (next: ipred, cfl, warp setup at 308-316) | 267-291 MHz |
| **28 nm, interpolated** | ~157 MHz | ~346 MHz | ~300-327 MHz |
| ASAP7 (7 nm, predictive) | 208 MHz | 487 MHz (warp setup; then ipred 521) | 423-461 MHz |
| sky130 hd (130 nm) | decoder not run; msac alone 149-156 MHz | | |

**What must be true for the upper end:**

- the three blocks are pipelined
- everything at 400 MHz or below in the tables is pipelined, which is 4,533 endpoints in Nangate45
- every SRAM macro runs at the decoder clock, and the double-pumped frame memory's SRAM at twice it
- clock skew and routing cost no more than on the small blocks measured

**The 28 nm interpolation**, labelled as one:

- Rule: log-log in node size between the two measured points, period = P45 x (28/45)^a, with a fitted from Nangate45
  and ASAP7 on the same netlist.
- As written (palette path): 7.005 ns and 4.800 ns, a = 0.203, which gives 6.36 ns at 28 nm, ~157 MHz.
- Three blocks pipelined (the next-worst block in each library): 3.248 ns (ipred, Nangate45) and 2.052 ns (warp
  setup, ASAP7), a = 0.247, which gives 2.89 ns, ~346 MHz.
- On msac alone the same rule gives a = 0.213.
- The sky130 to Nangate45 step on msac gives a = 1.33. A node's name does not predict a library's speed, and a real
  28 nm library could sit well off this line in either direction.

## The ranking in chip terms: what clock 4K60 needs

Source: the card's per-frame clock counters for tonight's image (`~/measure4k/recon_<clip>_u200-k4b790-5de5f28.csv`, the
block FSM's states summed: the frame clocks of `tools/host/perf_budget.py`), assumed to carry over to a chip
unchanged. `tools/chip_buffer.py` (Claw's `~/logs/buf.py` made a tool) asks: if the decoder runs flat out and the
display starts k pictures behind it, what clock makes sure **no picture is late**? Hidden frames are spread evenly
over the shown ones. The ranking's stage candidates (`--stage ~/fork/rank/stage_*.csv`) give the same figure for
each batch-8 lever.

MHz needed so that no picture is late, by pictures of display buffer:

| clip | coded / shown | worst frame (clocks) | k = 0 | k = 1 | k = 2 | k = 4 | k = 8 | average rate alone |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 4thTTlsnjFo | 256 / 240 | 19,142,735 | 1186 | 791 | 593 | 408 | 298 | 295 |
| taras-YGehldC-PA | 261 / 250 | 12,421,267 | 708 | 508 | 423 | 325 | 309 | 318 |

So with a few pictures of buffer, **tonight's design needs about 300-320 MHz**, and more for a short buffer: 408 /
325 MHz at four pictures. With batch 8's levers all in (taras, "b8 ALL"), the bar drops to 248 MHz at four pictures
and 241 MHz at eight.

At the clocks measured above, assuming the frame clock counts carry over (`tools/chip_buffer.py --mhz`):

| chip clock | where it comes from | 4thTT shown fps | 4thTT worst frame | 4thTT buffer for no late picture | taras shown fps | taras worst frame | taras buffer |
|---:|---|---:|---:|---:|---:|---:|---:|
| 143 MHz | Nangate45 as written | 29.1 | 133.9 ms | > 60 pictures | 27.0 | 86.9 ms | > 60 |
| 208 MHz | ASAP7 as written | 42.3 | 92.0 ms | > 60 | 39.3 | 59.7 ms | > 60 |
| 270 MHz | Nangate45, three blocks pipelined, placed (low end) | 54.9 | 70.9 ms | 24 | 51.0 | 46.0 ms | 47 |
| 308 MHz | Nangate45, three blocks pipelined, before layout | 62.6 | 62.2 ms | 7 | 58.2 | 40.3 ms | 9 |
| 340 MHz | 28 nm interpolated, three blocks pipelined, before layout | 69.1 | 56.3 ms | 6 | 64.2 | 36.5 ms | 4 |
| 487 MHz | ASAP7, three blocks pipelined, before layout | 99.0 | 39.3 ms | 3 | 92.0 | 25.5 ms | 2 |

**Reading:**

- **As written, no library gets 4K60 at all.** At 143 / 208 MHz the clips decode at 27-42 shown fps.
- **Nangate45 with the three blocks pipelined** reaches 4K60 before layout with 7-9 pictures of buffer, but not
  after placement.
- **The 28 nm interpolation** needs 4-6 pictures before layout.
- **ASAP7** needs 2-3.

The worst single frame takes 25-134 ms at these clocks, against 16.7 ms. 4K60 only works through the display
buffer: averaging over the clip, not every frame meeting the budget.

What "frame clocks carry over" ignores, named and not modelled:

- **DDR4 read latency grows in clocks with the clock.** The FPGA waits roughly the same nanoseconds for DRAM at 90 MHz
  as a chip would at 600 MHz, so a chip waits about six times as many of its own clocks. Every stall on reference
  fetch, and on any other DRAM read, gets longer in clock terms. The counters at 90 MHz under-state that wait.
- **The host's byte supply is a card artefact.** The card is fed 10.3 / 8.8 kB per ms (4thTT / taras) over PCIe by the
  host. A chip's bitstream comes from its own memory, so the waits for bytes in the counters belong to the card, not
  the chip.
- Frames are assumed to be decoded one after another, as on the card, with the counters' own stalls.

## Replacing the from-memory guesses

- **"300-500 MHz in 28 nm":** for this RTL as written, about 157 MHz (interpolated). With three blocks pipelined,
  about 346 MHz before layout and 300-327 after. The guess was too high for the RTL as it stands.
- **"2-3x commercial cores' 1-few M gates":** the measured figure is 21.9 M NAND2-eq as written and 8.4 M with
  synchronous arrays, both in Nangate45 and excluding memories. I read no source that gives a commercial AV1
  decoder's gate count, so the comparison is left out.

  The one figure I did read: UFPel's AV1 intra-prediction block is 234.45 kgates for 4K120 at 279.93 MHz (IEEE TVLSI
  2023 abstract, https://ieeexplore.ieee.org/abstract/document/10034978). Our `ipred` is 412 k NAND2-eq as written
  and reaches 308 MHz in Nangate45. That is not like for like (different scope and library), so it is a sense of
  scale only.

## FPGA-shaped code: the to-do list for chip RTL

What in the RTL is written for the FPGA and what this measurement did with it. Each item is work before a chip
netlist; none of it was changed in `rtl/` (the measurement stubs live in `synth/chip/`).

| # | construct | where | what it does on a chip | how this measurement handled it |
|---|---|---|---|---|
| 1 | `URAM288` instantiated directly (Xilinx UltraRAM primitive: 4096 x 72, two ports, byte writes, output register with its own enable) | `rtl/frame_mem_uram.sv:224` (frame memories fb0 / fb2), `rtl/mf_band.sv:71` (motion-field band) | does not exist; an SRAM macro (or banks of them) with the same word and port shape is needed | `synth/chip/URAM288.sv`: an ordinary 4096 x 72 array with the primitive's port behaviour, which yosys infers as one memory; chip_mems turns each into a 294,912-bit, two-port macro |
| 2 | Double pumping: the frame memory runs on `clk2x` with a `phase` flag so that a two-port UltraRAM serves two reads and two writes a `clk` cycle; per-group copies of the request registers held apart by `(* KEEP *)` for FPGA routing | `rtl/frame_mem_uram.sv:133-215, 290-345` (`clk2x`, `phase`, `g_grp`, `phm1/phm2`), `rtl/frame_mem_uram_pc.sv`, `rtl/frame_mem_uram_w.sv`, `rtl/phase_gen.sv` (`negedge clk2x` sampling of `clk`) | a second clock at twice the decoder's for the memory alone; on a chip the same bandwidth comes from a four-port register file or from banking at one clock, and the duplicate registers are routing aids that cost area | kept as written: `clk2x` is timed at half the `clk` period (its own path group); `phase` is a primary input (`phase_gen` lives in the FPGA shell); the KEEP copies are counted as flip-flops |
| 3 | `` `ifdef SYNTHESIS `` selects the primitive build, `` `else `` a behavioural model with `$urandom`, `$test$plusargs` | `rtl/frame_mem_uram.sv:135`, `rtl/mf_band.sv:60` | the chip build needs its own branch (SRAM wrapper) | `-D SYNTHESIS` with the URAM288 stand-in (item 1) |
| 4 | Asynchronous-read arrays (LUT RAM idiom: `ram_style = "distributed"` or inferred): read in the same cycle as the address | see the memory table: `flops-async` rows (largest ones listed there with their read-port counts) | no compiled SRAM reads asynchronously; as written they become flip-flops plus one read multiplexer per read port (Vivado copies the LUT RAM per read port; a chip pays the multiplexers instead). Converting each to a registered read (one cycle of latency) makes it an SRAM | default: logic at full cost; `--async-macros` gives the bound with all of them as macros |
| 5 | `ram_style` / `rom_style` attributes (51 of them: `block`, `ultra`, `distributed`, `registers`) | `rtl/blk_ctx.sv:109-117`, `cdf_store.sv:35-36`, `coef_rd.sv:115,123`, `fc_lfifo.sv:19`, `fc_rstore.sv:140`, `frame_state_w.sv:55-56`, `ipred.sv:78-85,399`, `itx2d.sv:177`, `lf_cbuf.sv:14`, `lr_bstore.sv:41`, `lr_stream.sv:120,439`, `mf_project.sv:196`, `mi_store.sv:61-62,85,189,199`, `mv_mem.sv:37,55`, `qm_rom.sv:10`, `rec_fifo.sv:60-74`, `recon_top.sv:520,1394`, `ref_fetch.sv:473`, `seg_band.sv:24`, `sr_stream.sv:166`, `tile_engines.sv:371` | ignored by ASIC tools; each `block` / `ultra` array needs an SRAM macro chosen by size and ports | ignored; arrays classified by size and read style (items 4, 6) |
| 6 | ROM contents from `initial` blocks: `$readmemh` of `rtl/qm_rom.hex` (a relative path `../../rtl/`), and a 3,344-entry `initial` table | `rtl/qm_rom.sv:11` (802,560 bits), `rtl/scan_rom.sv:10` | a ROM macro from a ROM compiler, or synthesised gates; the relative path is a simulation directory's | read from a directory where `../../rtl` resolves; synchronous ROMs over 1 kbit are ROM macros (bits counted) |
| 7 | `(* use_dsp = "yes" *)` and wide multiplies sized for DSP48 slices (2,175 DSPs in the U200 image) | `rtl/cdef_dir.sv:45` and every `*` in `mc_filt`, `lr_*`, `cdef_dir`, `ipred`, `itx*` | multipliers in gates: the attribute is ignored, the area is real | Booth multipliers (`synth -booth`) |
| 8 | Implicit port connections (`.name`) to signals declared further down | `rtl/dec_host.sv:315` (`ref_planes`, `ref_dims`, `ref_scales`) | an error in strict front ends (slang); Vivado and Verilator accept it | `read_slang --allow-use-before-declare` |
| 9 | XPM macros: `xpm_fifo_async` x4, `xpm_cdc_sync_rst` | `fpga/u200/rf_ddr_bridge.sv:149-255` (the reference fetch's path to the DDR4 controller) | a clock-domain crossing FIFO of the chip's own memory system | outside the line drawn (FPGA shell), not synthesised |
| 10 | Vivado-only stand-in in the source list | `synth/vivado/frame_mem_pr.sv` (instantiated only when `FRAME_URAM = 0`) | none | read, not instantiated |

Not found: no asynchronous resets anywhere (every `always_ff` is clocked on `clk` / `clk2x`, resets synchronous),
no declaration initialisers relied on for reset state, no Xilinx primitives other than `URAM288`.

Added by the timing results:

11. **Pipeline `pal_syntax` (`u_blk` to `u_pal`).** It sets the clock at 143 / 208 MHz.
12. **Pipeline `cdef_dir` and `blk_syntax`.** They miss 300 MHz in Nangate45 (222 / 268 MHz).
13. **Look next at ipred, cfl and warp setup.** They are at 308-316 MHz in Nangate45.
14. **Replace the double-pumped frame memory.** It needs an SRAM at twice the decoder clock, 600+ MHz for a 300 MHz
    decoder. A chip would use more banks or ports at one clock instead.

## Not measured

- placement or routing of the whole decoder
- clock tree, power, and IR drop
- memory-compiler area and timing
- the sky130 whole decoder: module figures only, skipped for time and memory
- timing of the `--async-macros` bound. Its macro liberty gives the asynchronous read arcs mismatched bus widths
  (OpenSTA STA-1216), so only its area is reported.

## Re-running

```
# on atium, in a checkout of k60-chip (toolchain/ is the main checkout's oss-cad-suite: ln -s ~/openav1/toolchain)
bin/chip_synth.sh msac --lib nangate45                       # one module, minutes
bin/chip_synth.sh coef_rd --place                            # with placement (nangate45)
ramq run - --base-gb 80 --per-worker-gb 0 --max-width 1 --label chip-synth --name chip-dec -- \
    bin/chip_synth.sh decoder --lib nangate45 --no-repair-timing [--async-macros]
python3 tools/chip_figures.py ~/chip/decoder-nangate45-<sha>              # census, memories, ten worst paths
python3 tools/chip_ends.py ~/chip/decoder-nangate45-<sha>/sta_ends.txt 1.0   # endpoints missing each clock, by block
python3 tools/chip_buffer.py ~/measure4k/recon_<clip>_<image>.csv --shown N --mhz F1,F2
```

**Cost of a whole-decoder run:**

- yosys takes about two hours and peaks at **60-72 GB in step 34.4**, the `techmap` of `synth -run fine:check`,
  which maps every word-level cell with the Booth and Kogge-Stone maps at once.
- OpenROAD's repair with pre-placement buffering then takes about 80 minutes and **47 GB in docker**, outside
  ramq's control group, so reserve for it.
- OpenSTA takes about 20 minutes.
- Run whole-decoder syntheses **one at a time, or two at most with 80 GB reservations** (on 2026-12-05 three side by
  side got one killed at its ceiling).

A per-block synthesis followed by the top would need far less memory, but it is not built yet.

**What's needed on the machine:** nothing new to install. The LibreLane 3.0.14 image (OpenROAD, OpenSTA 2.7.0) and
the sky130 PDK were already on atium. ORFS's nangate45 and asap7 platform files are a sparse clone at
`~/chiplib/orfs`, commit 0db6e2b.
