"""cocotb 2.x runner: python tb/runner.py [top] [test_module]  (defaults: smoke / test_smoke)
Set WAVES=1 to record an FST trace in the build dir (slow and large for long replays); WAVE_FMT=vcd for a VCD; WAVE_DEPTH=1 traces only the top's ports (small, fast).
TS_BUILD_ONLY=1 builds and exits; TS_TEST_DIR=<dir> runs the test there instead of the build dir, so several
runs can share one build (keep it two levels below the repo, like build/<x>/, for the relative paths)."""
import os, sys
from pathlib import Path
from cocotb_tools.runner import get_runner

ROOT = Path(__file__).resolve().parent.parent
# The repo's own Verilator (toolchain/oss-cad-suite, 5.053 = atium / sexica) ahead of a system one: the Pi's apt 5.032
# miscompares pixels from the second 32-row band on (2026-10-19: "seed 1 mono" failed on every commit back to the
# pre-inter main under 5.032 and was identical under 5.053; the 2026-10-18 dec_host "row 32+" failure was the same)
_tc = ROOT / "toolchain" / "oss-cad-suite" / "bin"
if (_tc / "verilator").exists():
    os.environ["PATH"] = str(_tc) + os.pathsep + os.environ.get("PATH", "")
top = sys.argv[1] if len(sys.argv) > 1 else "smoke"
mod = sys.argv[2] if len(sys.argv) > 2 else f"test_{top}"
waves = os.environ.get("WAVES", "0") == "1"
waves_fmt = os.environ.get("WAVE_FMT", "fst")      # fst, or vcd (needs neither lz4 nor a working FST writer)
sys.path.insert(0, str(ROOT / "tb"))
r = get_runner("verilator")
EXTRA = {"fc_lfifo": [], "frame_mem_uram_pc": ["frame_mem_uram.sv"], "frame_mem_uram_w": ["frame_mem_uram.sv", "frame_mem_uram_pc.sv"], "sr_stream": ["cdf_map_pkg.sv", "tx_tables_pkg.sv", "blk_tables_pkg.sv", "syn_pkg.sv"], "fc_out": ["fc_lfifo.sv"], "fc_rstore": ["blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv"], "fc_top_tb_top": ["blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv", "cdef_pkg.sv", "lr_pkg.sv", "mi_store.sv", "sram_1r1w.sv", "lf_cbuf.sv", "lf_filt.sv", "lf_edge.sv", "lf_feed.sv", "lf_stream.sv", "cdef_dir.sv", "cdef_str.sv", "cdef_row.sv", "cdef_stream.sv", "lr_wiener_pkg.sv", "lr_wiener_h.sv", "lr_wiener_v.sv", "lr_sgr_ab.sv", "lr_sgr_f.sv", "lr_stream.sv", "lr_bconv.sv", "lr_bstore.sv", "sr_stream.sv", "fc_lfifo.sv", "fc_plane.sv", "fc_top.sv"], "fc_plane_tb_top": ["blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv", "cdef_pkg.sv", "lr_pkg.sv", "mi_store.sv", "sram_1r1w.sv", "lf_cbuf.sv", "lf_filt.sv", "lf_edge.sv", "lf_feed.sv", "lf_stream.sv", "cdef_dir.sv", "cdef_str.sv", "cdef_row.sv", "cdef_stream.sv", "lr_wiener_pkg.sv", "lr_wiener_h.sv", "lr_wiener_v.sv", "lr_sgr_ab.sv", "lr_sgr_f.sv", "lr_stream.sv", "lr_bconv.sv", "lr_bstore.sv", "sr_stream.sv", "fc_lfifo.sv", "fc_plane.sv"], "lr_sgr_ab": ["lr_pkg.sv"], "lr_bstore": ["blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv"], "lr_stage_tb_top": ["blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv", "lr_pkg.sv", "lr_wiener_pkg.sv", "lr_wiener_h.sv", "lr_wiener_v.sv", "lr_sgr_ab.sv", "lr_sgr_f.sv", "lr_stream.sv", "lr_bconv.sv", "lr_bstore.sv"], "lr_stream": ["blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv", "lr_pkg.sv", "lr_wiener_pkg.sv", "lr_wiener_h.sv", "lr_wiener_v.sv", "lr_sgr_ab.sv", "lr_sgr_f.sv"], "lr_wiener_tb_top": ["lr_wiener_pkg.sv", "lr_wiener_h.sv", "lr_wiener_v.sv"], "cdef_stream": ["cdef_pkg.sv", "blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv", "sram_1r1w.sv", "lf_cbuf.sv", "cdef_dir.sv", "cdef_str.sv", "cdef_row.sv"], "cdef_row": ["cdef_pkg.sv"], "cdef_dir": ["cdef_pkg.sv"], "cdef_str": ["cdef_pkg.sv", "blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv"], "lf_stream": ["sram_1r1w.sv", "lf_cbuf.sv", "lf_filt.sv"], "lf_stage_tb_top": ["blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv", "mi_store.sv", "sram_1r1w.sv", "lf_cbuf.sv", "lf_filt.sv", "lf_edge.sv", "lf_feed.sv", "lf_stream.sv"], "lf_edge": ["blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv"], "itx_lvl": ["itx_pair.sv"], "itx_unr": [], "mc_filt": ["mc_tables_pkg.sv"], "mc_lane": ["mc_tables_pkg.sv", "mc_filt.sv", "ref_fetch.sv"], "warp_setup": ["mc_tables_pkg.sv"], "ref_fetch": [], "frame_mem_uram": [], "itx2d": ["itx_pair.sv", "itx_lvl.sv", "itx_unr.sv", "itx_row.sv"],
         "coef_top": ["cdf_map_pkg.sv", "tx_tables_pkg.sv", "scan_rom.sv", "cdf_store.sv", "msac.sv", "sym_seq.sv", "sram_1r1w.sv", "coef_rd.sv"],
         "tile_syntax": ["cdf_map_pkg.sv", "tx_tables_pkg.sv", "blk_tables_pkg.sv", "syn_pkg.sv", "scan_rom.sv", "cdf_store.sv", "msac.sv",
                         "sym_seq.sv", "coef_rd.sv", "blk_ctx.sv", "pal_ctx.sv", "pal_syntax.sv", "sram_1r1w.sv", "mv_mem.sv", "mf_band.sv", "seg_band.sv", "mv_stack.sv", "blk_syntax.sv", "lr_syntax.sv"],
         "dec_top": ["cdf_map_pkg.sv", "tx_tables_pkg.sv", "blk_tables_pkg.sv", "q_tables_pkg.sv", "syn_pkg.sv", "scan_rom.sv", "cdf_store.sv", "msac.sv",
                     "sym_seq.sv", "coef_rd.sv", "blk_ctx.sv", "pal_ctx.sv", "pal_syntax.sv", "sram_1r1w.sv", "mv_mem.sv", "mf_band.sv", "seg_band.sv", "mv_stack.sv", "blk_syntax.sv", "lr_syntax.sv", "tile_syntax.sv",
                     "itx_pair.sv", "itx_lvl.sv", "itx_unr.sv", "itx_row.sv", "itx2d.sv", "ipred.sv", "cfl.sv", "qm_rom.sv", "mc_tables_pkg.sv", "mc_filt.sv", "fb_fetch.sv", "ref_fetch.sv", "rf_axi_mux.sv", "mc_lane.sv", "warp_setup.sv", "frame_mem.sv", "frame_mem_w.sv", "edge_line.sv", "frame_mem_uram.sv", "frame_mem_uram_pc.sv", "frame_mem_uram_w.sv", "recon_top.sv",
                     "cdef_pkg.sv", "lr_pkg.sv", "mi_store.sv", "frame_state_w.sv", "fs_load.sv", "mf_project.sv", "ev_store.sv", "rec_fifo.sv", "tile_engines.sv",
                     # the streaming filter chain
                     "lf_cbuf.sv", "lf_filt.sv", "lf_edge.sv", "lf_feed.sv", "lf_stream.sv", "cdef_dir.sv", "cdef_str.sv", "cdef_row.sv", "cdef_stream.sv",
                     "lr_wiener_pkg.sv", "lr_wiener_h.sv", "lr_wiener_v.sv", "lr_sgr_ab.sv", "lr_sgr_f.sv", "lr_stream.sv", "lr_bconv.sv", "lr_bstore.sv",
                     "sr_stream.sv", "fc_lfifo.sv", "fc_plane.sv", "fc_top.sv", "fc_rstore.sv", "fc_out.sv"],
         "ev_store": ["blk_tables_pkg.sv", "syn_pkg.sv", "sram_1r1w.sv"],
         "mv_mem": ["blk_tables_pkg.sv", "syn_pkg.sv", "sram_1r1w.sv"], "mv_stack_tb": ["blk_tables_pkg.sv", "syn_pkg.sv", "sram_1r1w.sv", "mv_mem.sv", "mf_band.sv", "mv_stack.sv"]}
EXTRA["dec_host"] = EXTRA["dec_top"] + ["dec_top.sv"]          # the AXI-Lite host interface around the decoder
sources = [ROOT / "rtl" / f for f in EXTRA.get(top, [])] + [ROOT / "rtl" / f"{top}.sv"]
# frame-buffer / per-4x4 state capacity for the frame-level tops (dec_top, *_tb_top): FBX/FBY = log2 pixels,
# ML2 = log2 4x4 units (FBX-2 / FBY-2 covers the same picture). Defaults fit 1024x512; Argon needs more.
params = {}
# the simulation frame memory under its unit fuzz (test_frame_mem_uram): the port counts the UltraRAM versions have
if top == "frame_mem":
    params["NRD"] = 2; params["NWR"] = 4
if top in ("dec_top", "dec_host") and os.environ.get("FBX"):
    params = {"FBX": int(os.environ["FBX"]), "FBY": int(os.environ.get("FBY", os.environ["FBX"]))}
# tile_syntax alone: FBX/FBY size its motion-info memory and the inter bands like dec_top does for a frame of that size
# mv_mem alone (test_mv_mem): a small entry store and a 32-column bitmap unless MVM_ML2R / MVM_ML2C say otherwise
if top == "mv_mem":
    params = {"ML2R": int(os.environ.get("MVM_ML2R", "6")), "ML2C": int(os.environ.get("MVM_ML2C", "5"))}
if top == "tile_syntax":
    if os.environ.get("FBX"):
        fbx, fby = int(os.environ["FBX"]), int(os.environ.get("FBY", os.environ["FBX"]))
        params = {"ML2R": fby - 2, "ML2C": fbx - 2, "MFL2R": fby - 3, "MFL2C": fbx - 3, "SPL2R": fby - 2, "SPL2W": fbx - 6}
    else:
        # whole-frame bands for any Argon frame (up to 8192 x 8192): the RTL defaults are board-sized (2026-10-19:
        # test10147, 4352 px tall, aliased its previous segmentation map in a 512-row band)
        params = {"MFL2R": 10, "MFL2C": 10, "SPL2R": 11, "SPL2W": 7}
# ITX_LANES=2 builds the K26 configuration (two transform engines); vectors for a 2-lane netlist replay must be
# recorded from this build, since the lane count changes the cycle cadence (2026-10-12: a 4-lane recording
# replayed against the 2-lane netlist mismatched from the first transform block on).
if top in ("dec_top", "dec_host", "recon_top") and os.environ.get("ITX_LANES"):
    params["ITX_LANES"] = int(os.environ["ITX_LANES"])
# FRAME_URAM=1 builds dec_top with the on-chip UltraRAM frame memories (fb0 and fb2)
if top in ("dec_top", "dec_host") and os.environ.get("FRAME_URAM"):
    params["FRAME_URAM"] = int(os.environ["FRAME_URAM"])
# FIFO_LW=N: dec_host's tile-byte FIFO depth (log2 words); 16 holds a whole tile, to tell starvation effects from decoder bugs
if top == "dec_host" and os.environ.get("FIFO_LW"):
    params["FIFO_LW"] = int(os.environ["FIFO_LW"])
# FRAME_WIN=N (with FRAME_URAM=1): the frame memory as a window of N superblock rows, rows flushed to DDR (docs/frame-memory.md)
if top in ("dec_top", "dec_host") and os.environ.get("FRAME_WIN"):
    params["FRAME_WIN"] = int(os.environ["FRAME_WIN"])
# TE=N: N tile engines (the tile columns of a tile row decoded at once, rtl/tile_engines.sv)
if top in ("dec_top", "dec_host") and os.environ.get("TE"):
    params["TE"] = int(os.environ["TE"])
if top in ("lf_filt", "lf_stream") and os.environ.get("LF_CHROMA_ONLY") == "1":   # the chroma-only build of the deblock filter / stage
    params["LUMA"] = 0
if top == "lr_wiener_tb_top" and os.environ.get("LW_N"):       # lanes of the Wiener line modules
    params["N"] = int(os.environ["LW_N"])
if top == "cdef_row" and os.environ.get("CR_N"):                # lanes of the CDEF line filter
    params["N"] = int(os.environ["CR_N"])
if top == "cdef_stream" and os.environ.get("CDEF_NL"):           # lanes of the CDEF stage's line filter (4: the chroma planes' build)
    params["NL"] = int(os.environ["CDEF_NL"])
if top == "lf_filt" and os.environ.get("LFF_PIPE") == "1":      # the deblocking sample filter in its two-stage form
    params["PIPE"] = 1
# REF_RING=N: ref_fetch line buffers (reference rows in flight ahead of the writer; the U200 image's U200_REF_RING)
if top in ("dec_top", "dec_host") and os.environ.get("REF_RING"):
    params["REF_RING"] = int(os.environ["REF_RING"])
# HW8=1: reference patches eight words a cycle (ref_fetch's writer, mc_filt's patch store and horizontal pass; K60-153)
if top in ("dec_top", "dec_host", "recon_top", "mc_filt", "ref_fetch", "mc_lane") and os.environ.get("HW8"):
    params["HW8"] = int(os.environ["HW8"])
# PK10=1: the reference fetches read packed 10-bit pictures (ref_fetch PK10, docs/packed-ref.md; K60-164)
if top in ("dec_top", "dec_host", "recon_top", "ref_fetch", "mc_lane") and os.environ.get("PK10"):
    params["PK10"] = int(os.environ["PK10"])
# RCH2=1: a read channel per reference fetcher (recon_top without rf_axi_mux; K60-162)
if top in ("dec_top", "dec_host", "recon_top") and os.environ.get("RCH2"):
    params["RCH2"] = int(os.environ["RCH2"])
# ITX_UNROLL=1: the inverse transform's unrolled engine, one vector a clock (rtl/itx_unr.sv in itx2d; K60-165)
if top in ("dec_top", "dec_host", "recon_top", "itx2d") and os.environ.get("ITX_UNROLL"):
    params["ITX_UNROLL"] = int(os.environ["ITX_UNROLL"])
# IP_LANES=8: the intra predictor with eight pixel lanes (rtl/ipred.sv NL; 4 without it; docs/intra-throughput.md, K60-172)
if top in ("dec_top", "dec_host", "recon_top") and os.environ.get("IP_LANES"):
    params["IP_LANES"] = int(os.environ["IP_LANES"])
if top == "cfl" and os.environ.get("CFL_LANES"):                # pixels a clock out of the CfL block (rtl/cfl.sv EL, K60-174)
    params["EL"] = int(os.environ["CFL_LANES"])
if top == "ipred" and os.environ.get("IP_LANES"):
    params["NL"] = int(os.environ["IP_LANES"])
# ITX_TW=N: the transform benches at the decoder's word width (recon_top builds itx2d with TW = 22; the benches read ITX_TW too)
if top in ("itx2d", "itx_unr", "itx_lvl") and os.environ.get("ITX_TW"):
    params["TW"] = int(os.environ["ITX_TW"])
# SB128=1: the window build takes 128x128 superblocks (128-line window rows, deeper mode-info rings)
# the per-engine stores between syntax and reconstruction (K60-201 / K60-202): CQ_DEPTH coefficients, EVQ_DEPTH events,
# BRQ_DEPTH block records, each a power of two. Not in the build directory's name: give a sweep its TS_BUILD_TAG.
for _p in ("CQ_DEPTH", "EVQ_DEPTH", "BRQ_DEPTH"):
    if os.environ.get(_p) and (top in ("dec_top", "dec_host") or (top == "tile_syntax" and _p == "CQ_DEPTH")):
        params[_p] = int(os.environ[_p])
if top == "ev_store":                                            # the unit bench: small, so that it fills and wraps
    params = {"EVQ_DEPTH": int(os.environ.get("ES_EVQ", "16")), "BRQ_DEPTH": int(os.environ.get("ES_BRQ", "4"))}
if top in ("dec_top", "dec_host") and os.environ.get("SB128"):
    params["SB128"] = int(os.environ["SB128"])
# FRAME_WIN2=N (with FRAME_URAM=1): fb2 (the final picture) as an UltraRAM ring of N superblock rows (docs/picture-memory.md)
if top in ("dec_top", "dec_host") and os.environ.get("FRAME_WIN2"):
    params["FRAME_WIN2"] = int(os.environ["FRAME_WIN2"])
# SIM_FAST=1: optimise for simulation speed (Verilator -O3, compiler -O2, N threads); default is Verilator's -Os,
# which compiles fastest. SIM_THREADS overrides the thread count (default: all cores).
build_args = ["-Wall", "-Wno-UNUSEDPARAM", "-Wno-UNUSEDSIGNAL", "-Wno-PINCONNECTEMPTY"] + (["--trace-fst"] if waves and waves_fmt == "fst" else []) \
             + (["--trace-depth", os.environ["WAVE_DEPTH"]] if waves and os.environ.get("WAVE_DEPTH") else [])
if os.environ.get("SIM_FAST", "0") == "1":
    threads = int(os.environ.get("SIM_THREADS", str(os.cpu_count() or 1)))
    build_args += ["-O3", "--x-assign", "fast", "--x-initial", ("unique" if os.environ.get("TS_XINIT") else "fast"), "-CFLAGS", "-O2", "--threads", str(threads), "-Wno-UNOPTTHREADS"]
# One build dir per configuration (build/<top> or build/<top>_fb<X>x<Y>), so Argon classes with different
# frame-buffer sizes build and run side by side instead of rebuilding one dir in turn.
build_dir = ROOT / "build" / (top + (f"_fb{params['FBX']}x{params['FBY']}" if "FBX" in params else "")
                              + (f"_l{params['ITX_LANES']}" if "ITX_LANES" in params else "")
                              + (f"_w{params['FRAME_WIN']}" if "FRAME_WIN" in params else "")
                              + (f"_q{params['FIFO_LW']}" if "FIFO_LW" in params else "")
                              + ("_uram" if params.get("FRAME_URAM") else "") + ("_hw8" if params.get("HW8") else "") + ("_rch2" if params.get("RCH2") else "") + ("_pk10" if params.get("PK10") else "") + ("_unr" if params.get("ITX_UNROLL") else "") + (f"_ip{params['IP_LANES']}" if "IP_LANES" in params else "") + (f"_nl{params['NL']}" if "NL" in params else "") + (f"_el{params['EL']}" if "EL" in params else "") + (f"_tw{params['TW']}" if "TW" in params else ""))
# TS_BUILD_TAG: a build directory of its own (build/<the usual name>_<tag>), so suites that run at the same time never
# share one: the usual name leaves out TE, REF_RING, SB128 ..., and two builds in one directory collide
# (tools/nightly.sh with NIGHTLY_PAR sets it to the suite's name)
if os.environ.get("TS_BUILD_TAG"):
    build_dir = build_dir.parent / (build_dir.name + "_" + os.environ["TS_BUILD_TAG"])
r.build(sources=sources, hdl_toplevel=top, parameters=params,
        build_dir=build_dir, build_args=build_args, waves=waves)
if os.environ.get("TS_BUILD_ONLY") == "1":
    sys.exit(0)
# TS_TEST_DIR: run two levels below it with an rtl link beside, so qm_rom's "../../rtl/qm_rom.hex" (relative to
# the run directory, build/<top>/ by default) still resolves there (2026-10-19: $readmemh silently found nothing)
if os.environ.get("TS_TEST_DIR"):
    tdir = Path(os.environ["TS_TEST_DIR"]).resolve()
    test_dir = tdir / "sim" / "run"; test_dir.mkdir(parents=True, exist_ok=True)
    if not (tdir / "rtl").exists():
        (tdir / "rtl").symlink_to(ROOT / "rtl")
else:
    test_dir = build_dir
plusargs = [f"+vis={os.environ['TS_VIS']}"] if os.environ.get("TS_VIS") else []
# TS_XINIT=<seed>: every register and memory starts random instead of zero (Verilator --x-initial unique +
# +verilator+rand+reset+2), to catch state the RTL reads before writing; hardware starts from whatever the last decode left
if os.environ.get("TS_XINIT"):
    plusargs += ["+verilator+rand+reset+2", f"+verilator+seed+{int(os.environ['TS_XINIT'])}"]   # decode-progress trace (docs/vis-trace.md)
# TS_PLUSARGS="+a +b": extra plusargs for the simulation (e.g. +fm_poison: frame_mem_uram's idle read ports return random data)
plusargs += os.environ.get("TS_PLUSARGS", "").split()
r.test(hdl_toplevel=top, test_module=mod, build_dir=build_dir, test_dir=test_dir, waves=waves, plusargs=plusargs)
