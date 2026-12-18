#!/usr/bin/env bash
# The decoder (or one module of it) synthesised for a chip standard-cell library with open-source tools, for gate
# counts, memories and a pre-layout clock estimate (K60-178, docs/chip-figures.md):
#   bin/chip_synth.sh <module|decoder> [--lib nangate45|asap7|sky130] [--clock-ps N] [--min-bits N] [--out DIR]
#                     [--async-macros] [--from synth|repair|sta|place] [--no-repair-timing] [--repair-timing-limit MIN] [--place [--cts] [--route] [--retarget F] [--wire-length] [--macro-um2 A]]
#                     [-G NAME=VALUE ...]
#   decoder     dec_host (dec_top and the register shell) with the standing image's options (FBX/FBY 12, TE 4,
#               FRAME_URAM 1, FRAME_WIN 5 / 3, SB128 1, REF_RING 16, RCH2 1, PK10 1, ITX_UNROLL 1, ITX_LANES 2: the
#               mapping of fpga/u200/build.sh's options in fpga/u200/build.tcl); -G overrides one
#   <module>    that module as its own top, at its default parameters unless -G
#   --lib       nangate45 (default; FreePDK45 Open Cell Library, typical corner), asap7 (RVT, TT), sky130 (hd, tt 25C 1.8V)
#   --clock-ps  the clock the mapper (ABC -D) and the repair aim at (default: 1000 nangate45, 400 asap7, 4000 sky130)
#   --min-bits  arrays of at least this many bits are taken out as memory macros (default 1024); smaller ones are flip-flops
#   --async-macros       arrays read asynchronously (the FPGA's LUT RAM) become macros too, as if the RTL read them
#               synchronously; without it they are flip-flops and read muxes (the RTL as written)
#   --out       default ~/chip/<target>-<lib>-<commit>[-am]
#   --from      start at a later stage of an earlier run in the same --out: repair (OpenROAD), sta (OpenSTA) or
#               place (the placement alone, on that run's repaired netlist)
#   --no-repair-timing   buffering and slew repair only (repair_design), no setup repair (repair_timing)
#   --repair-timing-limit MIN  the repair stage's repair_timing may take MIN minutes (default 60, 0: no limit), counted
#               from the repair_design line of repair_summary.txt; past it the container is stopped and the run ends
#               with exit code 3 and a "REPAIR_TIMING TIME LIMIT" line, netlist_rd.v kept (--from sta
#               --no-repair-timing times that one). The longest repair_timing of the 90 runs under ~/chip on
#               2026-12-16 was 14 min (recon_top); tile_syntax at fce633c ran for hours without ending, because
#               OpenSTA's arrival search is about 19 times slower when a design has exactly 8192 timing tags
#               (4 x 2046 input ports + 8), which that module then had (WF-65; synth/chip/tag_guard.tcl now keeps a
#               design off such a count)
#   --place     nangate45, one module: after STA, place the repaired netlist and repair again with wire parasitics
#               from the placement (synth/chip/place.tcl -> place_summary.txt): how far the pre-layout clock moves
#               (docs/chip-layout.md)
#   --cts       with --place: then a clock tree, the clock propagated through it, setup repaired again
#   --route     with --place: then global routing (no detailed routing), timed with the routes' parasitics
#               Global placement is timing-driven (the resizer re-buffers from the cells' positions and the worst
#               paths' nets are weighted, twice during placement), as OpenROAD-flow-scripts does by default: placed
#               for wire length only, the blocks of docs/chip-layout.md lost up to 38 % of their clock to buffer
#               chains laid across the block. Blocks with memory macros may need --keep-nets @macros (RSZ-2007/2008)
#   --wire-length  with --place: wire-length-only global placement instead (the flow before 2026-12-06; kept so that
#               the old figures can be reproduced and compared: docs/chip-layout.md)
#   --timing-driven-opts 'OPTS'  further global_placement options for the timing-driven placement
#   --keep-nets 'NET ...'  nets OpenROAD's resizer must not touch (set_dont_touch); @macros: every net on a memory
#               input, during the global placement only: the way round "[CRITICAL RSZ-2008] buffering pin ...: wire
#               step options empty" with the point macros
#   --macro-um2 A  with --place: the memory macros get a size for the placement, A um2 a bit + 1000 um2 (an
#               assumption, there is no memory compiler: synth/chip/sram_lib.py), and are placed before the cells;
#               without it each is a 10 x 10 um point
#   --retarget F  with --place: repair (before placement and after) at F x the clock the module's worst internal
#               path needs as synthesised, port paths left out, instead of at --clock-ps (at 1 ns the repair works
#               on one endpoint only, and on a port path where that is the worst). F = 0.9 gives the figures of
#               docs/chip-layout.md's table
# Tools: yosys and its slang front end from toolchain/oss-cad-suite; a pass of our own (synth/chip/chip_mems.cc,
# compiled on first use) that replaces each large memory by a macro and lists every array; datapath as a synthesis
# tool would build it (Booth multipliers, carry-save adder trees, Kogge-Stone carry chains); ABC for mapping (for
# delay at --clock-ps, with ABC's buffering and sizing); then from the LibreLane container (docker): OpenROAD's
# repair_design (fanout <= 16, slew, capacitance: buffers) and repair_timing (sizing and buffering against the
# clock), with pin loads only (no placement), then OpenSTA on the repaired netlist, without wires and, for nangate45,
# with the library's wire-load model. Libraries under ~/chiplib (OpenROAD-flow-scripts' platforms: nangate45,
# asap7) and ~/pdk/sky130A. The whole decoder is heavy: run it through ramq.
# Output in --out: yosys.log, mems.tsv (every array), stat.txt / stat.json (cells and area by module, hierarchical),
# netlist.v (yosys), netlist_rd.v / netlist_rt.v (after repair_design / repair_timing), area_*.txt,
# repair_summary.txt, macros.lib / macros.lef (the memory macros' timing model and abstract), sta_*.txt (paths,
# every endpoint's slack, summary; _wlm with the wire-load model); then tools/chip_figures.py <out> prints the tables.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
target=; lib=nangate45; clock=; minbits=1024; out=; from=synth; rtiming=1; rtlimit=60; am=; place=0; cts=0; route=0; retarget=0; macroum2=; td=1; tdopts=; keep=; gparams=()
while [ $# -gt 0 ]; do
  case "$1" in
    --lib) lib=$2; shift 2;; --clock-ps) clock=$2; shift 2;; --min-bits) minbits=$2; shift 2;; --out) out=$2; shift 2;;
    --from) from=$2; shift 2;; --no-repair-timing) rtiming=0; shift;; --repair-timing-limit) rtlimit=$2; shift 2;; --async-macros) am=-am; shift;; --place) place=1; shift;; --cts) place=1; cts=1; shift;; --route) place=1; route=1; shift;; --retarget) place=1; retarget=$2; shift 2;; --macro-um2) place=1; macroum2=$2; shift 2;; --wire-length) place=1; td=0; shift;; --timing-driven-opts) place=1; tdopts=$2; shift 2;; --keep-nets) keep=$2; shift 2;; -G) gparams+=("$2"); shift 2;;
    -*) echo "chip_synth.sh: unknown option $1" >&2; exit 2;;
    *) [ -z "$target" ] || { echo "chip_synth.sh: one target, got '$target' and '$1'" >&2; exit 2; }; target=$1; shift;;
  esac
done
[ -n "$target" ] || { echo "usage: chip_synth.sh <module|decoder> [--lib nangate45|asap7|sky130] [--clock-ps N] [--min-bits N] [--out DIR] [--async-macros] [--from synth|repair|sta|place] [--no-repair-timing] [--repair-timing-limit MIN] [--place [--cts] [--route] [--retarget F] [--wire-length] [--macro-um2 A]] [-G NAME=VALUE ...]" >&2; exit 2; }
case "$rtlimit" in ''|*[!0-9]*) echo "chip_synth.sh: --repair-timing-limit is whole minutes (0: no limit), not '$rtlimit'" >&2; exit 2;; esac
case "$from" in synth|repair|sta) ;; place) place=1;; *) echo "chip_synth.sh: --from is synth, repair, sta or place, not $from" >&2; exit 2;; esac
tc=$root/toolchain/oss-cad-suite/bin
[ -x "$tc/yosys" ] || tc=$HOME/openav1/toolchain/oss-cad-suite/bin
L=$HOME/chiplib/orfs/flow/platforms
S=$HOME/pdk/sky130A/libs.ref/sky130_fd_sc_hd
image=ghcr.io/librelane/librelane:3.0.14
# per library: liberty files, LEF (OpenROAD wants them to link), the NAND2 the gate count is in, cells not to use
# (OpenROAD-flow-scripts' platform config.mk DONT_USE_CELLS; sky130's list shortened by wildcards), ABC's input
# driver and output load (config.mk ABC_DRIVER_CELL / ABC_LOAD_IN_FF), the macro model (fakeram clock-to-out /
# setup, ns), a wire-load model of the library if it has one
case "$lib" in
  nangate45)
    libs="$L/nangate45/lib/NangateOpenCellLibrary_typical.lib"
    techlef=$L/nangate45/lef/NangateOpenCellLibrary.tech.lef; sclef=$L/nangate45/lef/NangateOpenCellLibrary.macro.mod.lef; layer=metal1
    nand=NAND2_X1; dontuse="TAPCELL_X1 FILLCELL_X1 AOI211_X1 OAI211_X1"; driver=BUF_X1; load=3.898
    c2q=0.305; setup=0.050; wlm=5K_hvratio_1_1; clkslew=0.05
    : "${clock:=1000}";;
  asap7)
    libs=; for g in AO OA INVBUF SIMPLE; do libs="$libs $(ls $L/asap7/lib/NLDM/asap7sc7p5t_${g}_RVT_TT_nldm_*.lib.gz)"; done
    libs="$libs $L/asap7/lib/NLDM/asap7sc7p5t_SEQ_RVT_TT_nldm_220123.lib"
    techlef=$L/asap7/lef/asap7_tech_1x_201209.lef; sclef=$L/asap7/lef/asap7sc7p5t_28_R_1x_220121a.lef; layer=M1
    nand=NAND2x1_ASAP7_75t_R; dontuse="*x1p*_ASAP7* *xp*_ASAP7* SDF* ICG*"; driver=BUFx2_ASAP7_75t_R; load=3.898
    c2q=0.218; setup=0.050; wlm=; clkslew=0.02
    : "${clock:=400}";;
  sky130)
    libs="$S/lib/sky130_fd_sc_hd__tt_025C_1v80.lib"
    techlef=$S/techlef/sky130_fd_sc_hd__nom.tlef; sclef=$S/lef/sky130_fd_sc_hd.lef; layer=met1
    nand=sky130_fd_sc_hd__nand2_1; dontuse="sky130_fd_sc_hd__probe_p_8 sky130_fd_sc_hd__probec_p_8 sky130_fd_sc_hd__lpflow_*"
    driver=sky130_fd_sc_hd__buf_1; load=17.65
    c2q=0.53; setup=0.103; wlm=; clkslew=0.15
    : "${clock:=4000}";;
  *) echo "chip_synth.sh: --lib is nangate45, asap7 or sky130, not $lib" >&2; exit 2;;
esac
for f in $libs $techlef $sclef; do [ -f "$f" ] || { echo "chip_synth.sh: no $f (see docs/chip-figures.md, 'Libraries')" >&2; exit 1; }; done
sha=$(git -C "$root" rev-parse --short HEAD)$(git -C "$root" diff --quiet HEAD -- rtl || echo -dirty)
: "${out:=$HOME/chip/$target-$lib-$sha$am}"
mkdir -p "$out"
# the decoder's sources: the U200 build's list (fpga/u200/build.sh --sources) less the FPGA shell (fpga/u200/*: the
# Verilog wrappers and the XPM-FIFO DDR bridge), plus the URAM288 stand-in and the sanity circuits (synth/chip/sanity.sv)
srcs=; for f in $("$root/fpga/u200/build.sh" --sources); do case "$f" in */fpga/u200/*) ;; *) srcs="$srcs $f";; esac; done
srcs="$srcs $root/synth/chip/URAM288.sv $root/synth/chip/sanity.sv"
if [ "$target" = decoder ]; then
  top=dec_host
  params=(FBX=12 FBY=12 ITX_LANES=2 ITX_UNROLL=1 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 SB128=1 TE=4 REF_RING=16 HW8=0 RCH2=1 PK10=1)
else
  top=$target; params=()
fi
# a -G of a standing option's name replaces it. Until 2026-12-18 both were passed and the standing one won: a run asked
# for TE=8 built four engines (config.txt "params ... TE=4 ... TE=8", 168 engine memories of g_e[0..3]; K60-179)
for g in "${gparams[@]}"; do
  kept=(); for p in "${params[@]}"; do [ "${p%%=*}" = "${g%%=*}" ] || kept+=("$p"); done
  params=("${kept[@]}" "$g")
done
gargs=; for p in "${params[@]}"; do gargs="$gargs -G $p"; done
# liberty files uncompressed into the output (yosys, OpenROAD and OpenSTA read them from there)
mkdir -p "$out/lib"; ulibs=; clibs=
for f in $libs; do
  b=$(basename "$f" .gz)
  [ -f "$out/lib/$b" ] || case "$f" in *.gz) zcat "$f" > "$out/lib/$b";; *) cp "$f" "$out/lib/$b";; esac
  # no default wire load: OpenSTA applies a library's default_wire_load silently, so the "pin loads only" report was
  # not, and on the decoder its extrapolation to fanout-100 nets gave -1e7 ns slacks (2026-12-05); the wire-load
  # report names its model explicitly (sta.tcl)
  sed -i '/^[[:space:]]*default_wire_load[[:space:]]*:/d' "$out/lib/$b"
  ulibs="$ulibs $out/lib/$b"; clibs="$clibs /w/lib/$b"
done
cp "$techlef" "$out/lib/tech.lef"; cp "$sclef" "$out/lib/cells.lef"
period=$(python3 -c "print($clock / 1000)")
dock() { docker run --rm --user "$(id -u):$(id -g)" -v "$out:/w" -v "$root/synth/chip:/s:ro" "$@"; }
if [ "$from" = synth ]; then
  # the pass of our own, rebuilt when its source changes
  plug=$HOME/chip/build/chip_mems-$(sha1sum "$root/synth/chip/chip_mems.cc" | cut -c1-8).so
  if [ ! -f "$plug" ]; then
    mkdir -p "$(dirname "$plug")"
    g++ $("$tc/yosys-config" --cxxflags) -O1 -shared -o "$plug" "$root/synth/chip/chip_mems.cc"
  fi
  lflags=; for f in $ulibs; do lflags="$lflags -liberty $f"; done
  duflags=; for d in $dontuse; do duflags="$duflags -dont_use $d"; done
  # ABC's script: mapping for delay, then fanout buffering and gate sizing ({D} = the clock; yosys does not fill
  # it in a script file); ABC's constraints: input driver and output load
  sed "s/{D}/$clock/g" "$root/synth/chip/abc.script" > "$out/abc.script"
  printf 'set_driving_cell %s\nset_load %s\n' "$driver" "$load" > "$out/abc.constr"
  {
    echo "# written by bin/chip_synth.sh $target --lib $lib --clock-ps $clock --min-bits $minbits"
    echo "plugin -i $plug"
    echo "read_slang -D SYNTHESIS --allow-use-before-declare --keep-hierarchy $gargs --top $top $srcs"
    echo "hierarchy -top $top"
    # synth's begin and coarse steps written out, less its two "check" passes: on the decoder the first of them
    # ran for over 20 minutes without finishing (2026-12-05); check runs on the mapped netlist instead (below)
    echo "hierarchy -check -top $top"
    echo "proc"
    echo "opt_expr"
    echo "opt_clean"
    echo "opt -nodffe -nosdff"
    echo "fsm"
    echo "opt"
    echo "wreduce"
    echo "peepopt"
    echo "opt_clean"
    echo "booth"
    echo "alumacc"
    echo "arith_tree"
    echo "share"
    echo "opt"
    # memory -nomap written out, less opt_mem_priority and memory_share's SAT step: arrays written element by
    # element in loops have hundreds of write ports (mc_filt 1001, itx_unr 792) and the pairwise checks of those
    # two passes ran for over an hour on the decoder (2026-12-05); the write priority logic they would remove stays
    echo "opt_mem"
    echo "opt_mem_feedback"
    echo "memory_bmux2rom"
    echo "memory_dff"
    echo "opt_clean"
    echo "memory_share -nosat"
    echo "opt_mem_widen"
    echo "opt_clean"
    echo "memory_collect"
    echo "opt_clean"
    # the small arrays to flip-flops first, then memory_dff again: a large array read into an ARRAY of registers
    # (fc_rstore.sv: q[c][i] <= mem[ra]) only becomes a synchronous read once those registers are flip-flops
    echo "chip_mems -mark_small -min_bits $minbits"
    echo "memory_map a:chip_small"
    echo "opt"
    echo "memory_dff"
    echo "opt_clean"
    echo "chip_mems -min_bits $minbits${am:+ -async_macros} -report $out/mems.tsv"
    echo "synth -top $top -extra-map +/choices/kogge-stone.v -run fine:check -noabc"
    echo "dfflibmap$lflags$duflags"
    echo "abc -D $clock -constr $out/abc.constr -script $out/abc.script$lflags$duflags"
    echo "opt_clean -purge"
    echo "tee -o $out/stat.txt stat$lflags -top $top"
    echo "tee -q -o $out/stat.json stat -json$lflags -top $top"
    echo "write_verilog -noattr -noexpr -nohex -nodec $out/netlist.v"
    # the library cells as blackboxes, so that check knows their pin directions
    for f in $ulibs; do echo "read_liberty -lib $f"; done
    echo "tee -q -o $out/check.txt check"
  } > "$out/flow.ys"
  {
    echo "target $target top $top commit $sha lib $lib clock_ps $clock min_bits $minbits async_macros ${am:-no} nand2 $nand wlm ${wlm:--}"
    echo "params ${params[*]:-(defaults)}"
    echo "liberty $libs"
    echo "lef $techlef $sclef"
    echo "dont_use $dontuse"
    echo "abc_constr driver $driver load $load"
    echo "macro_model clk_to_q_ns $c2q setup_ns $setup"
    echo "yosys $("$tc/yosys" -V)"
  } > "$out/config.txt"
  echo "chip_synth $target ($top) on $lib at $clock ps -> $out"
  # qm_rom loads rtl/qm_rom.hex by the path ../../rtl/ (a simulation build directory's): run where that resolves
  mkdir -p "$out/run/d"; ln -sfn "$root/rtl" "$out/rtl"
  (cd "$out/run/d" && "$tc/yosys" -l "$out/yosys.log" -q "$out/flow.ys" > /dev/null)
  from=repair
fi
if [ "$from" = repair ]; then
  # the macros' liberty and LEF (cheap, so --from repair remakes them with the current sram_lib.py)
  SRAM_LIKE=$(echo $ulibs | cut -d" " -f1) python3 "$root/synth/chip/sram_lib.py" "$out/mems.tsv" "$out/macros.lib" "$c2q" "$setup" "$out/macros.lef" "$layer"
  echo "repair (OpenROAD) at $period ns"
  rm -f "$out/netlist_rd.v" "$out/netlist_rt.v" "$out/repair_summary.txt" "$out/repair_timing.limit"
  rname=chip_synth-repair-$$
  dock --name "$rname" -e RP_TECH_LEF=/w/lib/tech.lef -e RP_LEFS="/w/lib/cells.lef /w/macros.lef" -e RP_LIBS="$clibs /w/macros.lib" \
    -e RP_NETLIST=/w/netlist.v -e RP_TOP="$top" -e RP_PERIOD="$period" -e RP_CLK_SLEW=$clkslew -e RP_DONT_USE="$dontuse" -e RP_OUT=/w -e RP_TIMING=$rtiming \
    $image openroad -no_init -exit /s/repair.tcl > "$out/repair.log" 2>&1 &
  rpid=$!
  # repair_timing's time limit: repair.tcl writes the repair_design line of repair_summary.txt just before it starts
  # repair_timing and the repair_timing line when that has ended; --repair-timing-limit minutes after the first
  # without the second, the container is stopped (by its name: the docker client's own death would leave it running)
  if [ $rtiming = 1 ] && [ "$rtlimit" -gt 0 ]; then
    ( t0=
      while kill -0 $rpid 2>/dev/null; do
        sleep 5
        if [ -z "$t0" ]; then
          if grep -q '^repair_design:' "$out/repair_summary.txt" 2>/dev/null; then t0=$SECONDS; fi
        elif grep -q '^repair_timing:' "$out/repair_summary.txt"; then
          break
        elif [ $((SECONDS - t0)) -ge $((rtlimit * 60)) ]; then
          date -u +%FT%TZ > "$out/repair_timing.limit"; docker kill "$rname" > /dev/null || true; break
        fi
      done ) &
  fi
  rrc=0; wait $rpid || rrc=$?
  if [ -f "$out/repair_timing.limit" ]; then
    echo "chip_synth.sh: REPAIR_TIMING TIME LIMIT: $target at $sha, repair_timing (OpenROAD, setup repair at $period ns) had not ended $rtlimit min after repair_design and was stopped; no netlist_rt.v. Last lines of $out/repair.log:" >&2
    tail -n 3 "$out/repair.log" >&2
    echo "chip_synth.sh: netlist_rd.v is whole: '--from sta --no-repair-timing' times it; --repair-timing-limit MIN sets the limit (0: none)" >&2
    exit 3
  fi
  [ $rrc = 0 ] || { echo "chip_synth.sh: OpenROAD failed (rc $rrc), see $out/repair.log" >&2; exit 1; }
fi
nl=netlist_rd.v; [ -f "$out/netlist_rt.v" ] && nl=netlist_rt.v
[ -f "$out/$nl" ] || { echo "chip_synth.sh: no $out/$nl to start --from $from" >&2; exit 1; }
if [ "$from" != place ]; then
  echo "sta (OpenSTA) on $nl at $period ns"
  dock -e STA_LIBS="$clibs /w/macros.lib" -e STA_NETLIST=/w/$nl -e STA_TOP="$top" -e STA_PERIOD="$period" -e STA_CLK_SLEW=$clkslew \
    -e STA_WLM="$wlm" -e STA_OUT=/w $image sta -no_init -exit /s/sta.tcl > "$out/sta.log" 2>&1 \
    || { echo "chip_synth.sh: OpenSTA failed, see $out/sta.log" >&2; exit 1; }
fi
if [ $place = 1 ]; then
  [ "$lib" = nangate45 ] || { echo "chip_synth.sh: --place is for nangate45 only" >&2; exit 2; }
  mlef=macros.lef
  if [ -n "$macroum2" ]; then
    mlef=macros_sized.lef
    SRAM_LIKE=$(echo $ulibs | cut -d" " -f1) python3 "$root/synth/chip/sram_lib.py" "$out/mems.tsv" "$out/macros_sized.lib" "$c2q" "$setup" "$out/$mlef" "$layer" "$macroum2"
  fi
  echo "place (OpenROAD) on $nl at $period ns, clock tree $cts, global route $route, retarget $retarget, macros ${macroum2:-points}, timing-driven $td"
  dock -e RP_TECH_LEF=/w/lib/tech.lef -e RP_LEFS="/w/lib/cells.lef /w/$mlef" -e RP_LIBS="$clibs /w/macros.lib" \
    -e PL_NETLIST=/w/$nl -e RP_TOP="$top" -e RP_PERIOD="$period" -e RP_CLK_SLEW=$clkslew -e RP_DONT_USE="$dontuse" -e RP_OUT=/w \
    -e PL_SITE=FreePDK45_38x28_10R_NP_162NW_34O -e PL_CTS=$cts -e PL_ROUTE=$route -e PL_RETARGET=$retarget -e PL_MACROS=${macroum2:+1} -e PL_TD=$td -e "PL_TDOPTS=$tdopts" -e "PL_KEEP=$keep" $image openroad -no_init -exit /s/place.tcl > "$out/place.log" 2>&1 \
    || { echo "chip_synth.sh: placement failed, see $out/place.log" >&2; exit 1; }
  cat "$out/place_summary.txt"
fi
echo "done: $out"
