"""Inter streams through dec_host: the register map, the frame sequencer and the row flush, against the model
(tb/test_dec_inter.py is the same check through dec_top's ports). Every frame is decoded pipelined under the
sequencer, its final picture (after CDEF / super-res / loop restoration) is flushed row by row into the AXI
memory, and the references of later frames are read by ref_fetch from THOSE flushed pictures: the slot table
points at the flush targets, exactly as the board software will do (docs/picture-memory.md, step A). With
FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 this is the U200 inter build's memory system in simulation.

The frame sequence follows tb/seq_model.py (inherited CDFs through the DEF window, segmentation map and motion
field through the band registers, slot table and ref_frame_idx through 0x400 / 0x600). Frames the window build
cannot take (sb128, 4:4:4 / 4:2:2, several tile columns, intra block copy) and frames outside TS_FRAMES are
decoded by the model only; a reference the RTL did not produce is loaded into the AXI memory at a slot address.
Env: TS_IVF=a.obu[,b.obu] and / or TS_SEEDS=n[,n] with TS_W, TS_H (generated one-frame streams), TS_FRAMES, TD_DEBUG.
"""
import json
import os
import random
import time
from pathlib import Path
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, Timer
from cocotb.utils import get_sim_time
CLK_NS = 10                                                  # Clock(dut.clk, 10, unit="ns") below

import dec_host_tb as TH                                     # noqa: E402
import test_dec_top as TD                                    # noqa: E402
import test_dec_inter as TI                                  # noqa: E402
import test_tile_syntax as TT                                # noqa: E402
import seq_model as sm                                       # noqa: E402
import cdf_map as M                                          # noqa: E402
import obu_parser as op                                      # noqa: E402
import host_regs as HR                                       # noqa: E402
from host_regs import (R_START, HostDecoder, R_ID, R_CTRL, R_CFG, R_DMA_STATUS, CTRL_RST, DMA_FLUSH_BUSY, DMA_ERR, dma_regs, unpack_dma, plane_size)   # noqa: E402
from axil import AxiLite                                     # noqa: E402
from axi_mem import AxiMem, ReadRate                                   # noqa: E402

FLUSH_BASE = 0x80_0000_0000                                  # frame fi's picture at FLUSH_BASE + fi * FLUSH_STRIDE (40-bit space), or buffer k of TS_POOL
FLUSH_STRIDE = TI.SLOT_STRIDE
DEF_BASE = 0x7F_F000_0000                                    # the default CDF rows, one area per M.default_class (below the flush region, above the slots)
MF_SLOW = int(os.environ.get("TS_MF_SLOW", "0"))             # extra cycles on every read burst of a state area (MV words, segment
                                                             # map, CDF rows): the band projection then falls behind the tile engines
SEG_SLOW = int(os.environ.get("TS_SEG_SLOW", "0"))           # extra cycles on every read burst of a segment-id area alone: the map's
                                                             # bands then fall behind the engines without the CDF load paying for it
MODEL_FS_BASE = 0xC0_0000_0000                               # the state areas of frames only the model decoded: frame fi's at
MODEL_FS_STRIDE = 0x0400_0000                                # MODEL_FS_BASE + fi * MODEL_FS_STRIDE (outside the picture pool)


async def write_seq(ax, seq):
    for a, v in seq:
        await ax.write(a, v)


def store_entry(hdr, ph, planes, layout, gen):
    """What a slot holds: the model's picture (for the frames the model decodes alone) and where the RTL finds it.
    mem = the flushed picture's (base, stride) per plane, or None for a picture the RTL never produced: that one is
    loaded at the referencing SLOT's own address (slot_mem below), never cached here, because one entry sits in every
    slot the frame refreshed (test10316_84 frame 12: the key frame's entry, cached at slot 0's address, kept pointing
    there after the next model-only frame was loaded into slot 0). gen = the decoded-frame index that made the entry."""
    return dict(planes=planes, upscaled_width=ph.UpscaledWidth, frame_height=ph.FrameHeight, hdr=hdr, gen=gen,
                mem=[(b, stride) for b, stride, _, _ in layout] if layout else None)


def block_at(blocks, hdr, plane, x, y):
    """The model block holding sample (x, y) of a plane, as xcheck_frame reports it."""
    import av1_tables as T
    sx = hdr.subsampling_x if plane else 0
    sy = hdr.subsampling_y if plane else 0
    for b in blocks:
        if (b["c"] * 4) >> sx <= x < ((b["c"] * 4) + T.Block_Width[b["size"]]) >> sx and (b["r"] * 4) >> sy <= y < ((b["r"] * 4) + T.Block_Height[b["size"]]) >> sy:
            return (f"block r{b['r']} c{b['c']} size {b['size']} skip {b['skip']} inter {b.get('inter')} ymode {b['ymode']} ref {b.get('ref')} "
                    f"mvs {b.get('mvs')} mm {b.get('motion_mode')} ct {b.get('compound_type')} interp {b.get('interp')} seg {b['seg']}")
    return "no block"


async def cdf_save(ax, dut, cdf_area, engine, tag, stats):
    """Stage B: engine `engine`'s CDF rows to cdf_area (START_SAVE), right after the context tile's row."""
    await write_seq(ax, HR.sv_regs(cdf_area, engine))
    await ax.write(R_START, HR.START_SAVE)
    for _ in range(20000):
        stv = await ax.read(HR.R_FS_STATUS)
        if stv & HR.FS_SV_DONE:
            break
        await ClockCycles(dut.clk, 20)
    else:
        raise AssertionError(f"{tag}: the CDF save never finished (FS_STATUS 0x{stv:08x})")
    assert not (stv & HR.FS_SV_ERR), f"{tag}: the CDF save reported a write error"
    stats["sv_frames"] = stats.get("sv_frames", 0) + 1


async def flush_compare(ax, mem, hdr, base, planes, tag, stats, pre=None, deblocked=None, blocks=None, visible=True):
    """After frame_done: wait for the row flush, then the memory image against the model's final picture (the visible
    picture; an intrabc frame's flush holds the whole decoded MI area, its own copy source, visible=False)."""
    seq, layout, total = dma_regs(hdr, base, visible=visible)
    st = await ax.poll(R_DMA_STATUS, DMA_FLUSH_BUSY, 0, 40_000_000, tag)
    assert not (st & DMA_ERR), f"{tag}: DMA error flag (DMA_STATUS 0x{st:08x})"
    assert not mem.errors, f"{tag}: AXI protocol errors: {mem.errors[:4]}"
    got = unpack_dma(hdr, mem.read(base, total), layout)
    bad = []
    for plane in range(hdr.NumPlanes):
        W, H = plane_size(hdr, plane, True)                              # compared: the visible picture
        assert len(planes[plane]) >= H and len(planes[plane][0]) >= W, f"{tag}: model picture {len(planes[plane][0])}x{len(planes[plane])} smaller than the picture {W}x{H}"
        for y in range(H):
            if got[plane][y] != planes[plane][y][:W]:
                bad += [(plane, y, x, got[plane][y][x], planes[plane][y][x]) for x in range(W) if got[plane][y][x] != planes[plane][y][x]]
        stats["pixels"] += W * H
    if bad:
        st2 = await ax.read(R_DMA_STATUS)
        ax.dut._log.info(f"{tag}: DMA_STATUS 0x{st2:08x} (rows flushed {st2 >> 16 & 0xFF}), {len(bad)} samples differ")
        # the pictures themselves, for a look offline (tools/mismatch.py): the flush, the model's final picture and, when
        # the caller has them, its pre-filter and deblocked pictures, cropped to the flush
        dpath = os.path.join(os.environ.get("TS_TEST_DIR") or ".", "mismatch_" + "".join(c if c.isalnum() else "_" for c in tag) + ".json")
        def crop(pic):
            return None if pic is None else [[list(map(int, pic[p_][y_][:layout[p_][2]])) for y_ in range(min(layout[p_][3], len(pic[p_])))]
                                             for p_ in range(hdr.NumPlanes)]
        with open(dpath, "w") as fh:
            json.dump({"tag": tag, "wh": [[int(layout[p_][2]), int(layout[p_][3])] for p_ in range(hdr.NumPlanes)],
                       "rtl": [[list(map(int, r_)) for r_ in got[p_]] for p_ in range(hdr.NumPlanes)], "model": crop(planes),
                       "pre": crop(pre), "deblocked": crop(deblocked), "bad": [list(map(int, b_)) for b_ in bad]}, fh)
        ax.dut._log.info(f"{tag}: mismatch dump {dpath}")
        # where: per (plane, superblock row, line within the row) counts, and what every frame buffer holds at the first ones
        hist = {}
        for plane, y, x, _, _ in bad:
            k = (plane, (y << (hdr.subsampling_y if plane else 0)) >> 6)
            hist[k] = hist.get(k, 0) + 1
        ax.dut._log.info(f"{tag}: differing samples per (plane, superblock row): {sorted(hist.items())}")
        lines = {}
        for plane, y, x, _, _ in bad:
            if plane == 0:
                lines[y] = lines.get(y, 0) + 1
        ax.dut._log.info(f"{tag}: plane 0 lines hit (y: count), first 24: {sorted(lines.items())[:24]}")
        if blocks:
            seen = set()
            for plane, y, x, got_v, exp_v in bad:
                blk = block_at(blocks, hdr, plane, x, y)
                if blk in seen:
                    continue
                seen.add(blk)
                ax.dut._log.info(f"{tag}: plane {plane} ({x},{y}) rtl {got_v} model {exp_v} pre {pre[plane][y][x] if pre is not None else None}: {blk}")
                if len(seen) >= 10:
                    break
        if pre is not None:
            ax.dut._log.info(f"{tag}: model pre-filter {[pre[p_][y_][x_] if y_ < len(pre[p_]) and x_ < len(pre[p_][0]) else None for p_, y_, x_, _, _ in bad[:6]]}, "
                             f"deblocked {[deblocked[p_][y_][x_] if y_ < len(deblocked[p_]) and x_ < len(deblocked[p_][0]) else None for p_, y_, x_, _, _ in bad[:6]]}, "
                             f"final {[e for _, _, _, _, e in bad[:6]]}")
    assert not bad, f"{tag}: flushed picture: {len(bad)} samples differ, first (plane, y, x, rtl, model): {bad[:8]}"
    return layout


# The ILA probe set of the ila-u200 debug build (fpga/u200/pre_opt_ila.tcl): hierarchical name under dec_host -> how to read it.
# Struct columns (ev_tx / t) are the tx_rec_t fields (TT.TX_FIELDS); the ILA exports them as <bus>[<field>].
ILA_PROBES = [
    "start", "u_dec/ev_kind", "u_dec/ev_pop", "u_dec/ev_sb_c", "u_dec/ev_sb_r", "u_dec/ev_tx", "u_dec/ev_blk", "u_dec/ev_valid", "u_dec/tx_inflight",
    "u_dec/u_rc/a_valid", "u_dec/u_rc/aadd_x_r", "u_dec/u_rc/aadd_y_r", "u_dec/u_rc/add_r", "u_dec/u_rc/ci", "u_dec/u_rc/cj",
    "u_dec/u_rc/dq_ci2", "u_dec/u_rc/dq_cj2", "u_dec/u_rc/dq_out", "u_dec/u_rc/dq_v2", "u_dec/u_rc/fb4_q", "u_dec/u_rc/itx_addr",
    "u_dec/u_rc/itx_clr", "u_dec/u_rc/itx_data", "u_dec/u_rc/itx_done", "u_dec/u_rc/itx_start", "u_dec/u_rc/itx_we", "u_dec/u_rc/p_valid",
    "u_dec/u_rc/pci", "u_dec/u_rc/pcj", "u_dec/u_rc/q_valid", "u_dec/u_rc/res_addr", "u_dec/u_rc/res_data4", "u_dec/u_rc/rs",
    "u_dec/u_rc/sd_k", "u_dec/u_rc/sd_valid", "u_dec/u_rc/sk", "u_dec/u_rc/t",
    "u_dec/u_ts/u_coef/c", "u_dec/u_ts/u_coef/cul", "u_dec/u_ts/u_coef/eob", "u_dec/u_ts/u_coef/glen", "u_dec/u_ts/u_coef/gx",
    "u_dec/u_ts/u_coef/level", "u_dec/u_ts/u_coef/nz_we", "u_dec/u_ts/u_coef/pos", "u_dec/u_ts/u_coef/q_nz", "u_dec/u_ts/u_coef/q_raw",
    "u_dec/u_ts/u_coef/sign", "u_dec/u_ts/u_coef/st",
]
ILA_STRUCTS = {"u_dec/ev_tx": TT.TX_FIELDS, "u_dec/u_rc/t": TT.TX_FIELDS, "u_dec/ev_blk": TT.BLK_FIELDS}   # struct -> fields (twin-only columns are fine: the diff skips them)


async def ila_log(dut, path):
    """TS_ILA_LOG=<file>: the ILA probe set of the ila-u200 debug build, sampled every clk from the first ev_pop of the
    RTL-decoded frame for TS_ILA_N cycles (default 8192, the ILA depth), one hex value per column, so a capture off
    the card (the ILA CSV export) can be diffed against the twin cycle by cycle: tools/ila_diff.py <ila.csv> <this>."""
    n_max = int(os.environ.get("TS_ILA_N", "8192"))
    handles = []
    for name in ILA_PROBES:
        h = dut
        try:
            for part in name.split("/"):
                h = getattr(h, part)
            int(h.value)
        except Exception as e:                                   # not reachable through VPI: logged as NA
            dut._log.warning(f"ila_log: {name} unavailable ({e})")
            h = None
        handles.append((name, h))
    cols = []
    for name, h in handles:
        if name in ILA_STRUCTS:
            cols += [f"{name}[{f}]" for f, _ in ILA_STRUCTS[name]]
        else:
            cols.append(name)
    out = open(path, "w")
    out.write(",".join(cols) + "\n")
    armed = False
    n = 0
    while n < n_max:
        await cocotb.triggers.RisingEdge(dut.clk)
        if not armed:
            if int(dut.u_dec.ev_pop.value) != 1:
                continue
            armed = True
        row = []
        for name, h in handles:
            if h is None:
                row.append("NA" if name not in ILA_STRUCTS else ",".join(["NA"] * len(ILA_STRUCTS[name])))
                continue
            v = int(h.value)
            if name in ILA_STRUCTS:
                d = TT.unpack(ILA_STRUCTS[name], v)
                row += [f"{d[f]:x}" for f, _ in ILA_STRUCTS[name]]
            else:
                row.append(f"{v:x}")
        out.write(",".join(row) + "\n")
        n += 1
    out.close()
    dut._log.info(f"ila_log: {n} cycles -> {path}")


async def win_trace(dut, rc, spec):
    from cocotb.triggers import RisingEdge
    """TD_WINTRACE=<araddr hex>[,<min cycle>[,<before>[,<after>]]]: a ring of per-cycle snapshots of the reconstruction's
    scheduling state, dumped when the decoder issues a reference read at that address (after <min cycle>), with <after>
    more cycles. For a netlist replay that diverges in time at a known AR: what the RTL was waiting for just before it.
    2026-11-09, the mc-take gate rung (shard q2a: one fetch 36 cycles earlier in the netlist)."""
    import collections
    parts = spec.split(",")
    target = int(parts[0], 16); cmin = int(parts[1]) if len(parts) > 1 else 0
    before = int(parts[2]) if len(parts) > 2 else 120; after = int(parts[3]) if len(parts) > 3 else 60
    names = ["bst", "rs", "cur_par", "t_par", "ii_run", "blk_take", "tx_take", "ev_valid", "ev_kind", "ev_par", "ev_taken", "nb_valid", "nb_par",
             "nb_at_head", "pq_n", "run_go", "mc_start", "mc_busy", "mc_h_ready", "mc_v_active", "mc_done", "out_drained", "filt_free",
             "mk_hold", "tx_pending_other", "rf_req_valid", "rf_req_ready", "rf_done", "acc_cnt", "done_cnt", "run_v", "mc_out_valid"]
    sigs = [(n, getattr(rc, n)) for n in names if hasattr(rc, n)]
    arrs = [(n, getattr(rc, n)) for n in ("blk_ready_q", "pred_done", "blk_last_started", "runs_started", "runs_done") if hasattr(rc, n)]
    ring = collections.deque(maxlen=before); cyc = 0; left = -1
    try:
        q = dut.u_dec.u_ts.g_e[0].u_q                    # the event queue of engine 0 (rec_fifo)
    except Exception:
        q = None
    qn = ["sb_start", "blk_info", "tx_ack", "ev_valid", "ev_kind", "ev_pop", "ev_par", "ev_taken", "nb_valid", "nb_par", "nb_at_head",
          "nb_pop", "count", "nb_idx", "nb_q_valid", "flush", "rst"]
    qs = [(n, getattr(q, n)) for n in qn] if q is not None else []
    def snap():
        v = " ".join(f"{n} {int(h.value)}" for n, h in sigs)
        a = " ".join(f"{n} {int(h[0].value)}/{int(h[1].value)}" for n, h in arrs)
        qq = " ".join(f"{n}={int(h.value):x}" for n, h in qs)        # the netlist harness's TP format (vector n = cycle - 1)
        return f"WT {cyc} ar {int(dut.m_axi_arvalid.value)}{int(dut.m_axi_arready.value)} 0x{int(dut.m_axi_araddr.value):x} | {v} | {a} | TPQ n={cyc - 1} {qq}"
    while True:
        await RisingEdge(dut.clk)
        cyc += 1
        line = snap()
        if left > 0:
            dut._log.info(line); left -= 1
            continue
        ring.append(line)
        if left < 0 and cyc >= cmin and int(dut.m_axi_arvalid.value) and int(dut.m_axi_araddr.value) == target:
            for l in ring: dut._log.info(l)
            ring.clear(); left = after


async def read_perf(ax):
    """Reconstruction's counters as the host reads them (PERF_SEL / PERF_VAL; HR.HostDecoder.read_recon_hist's sequence):
    {name: count since the decoder's last reset}."""
    out = {}
    sel = [(b + i, n) for b, names in ((0, HR.RECON_RS), (32, HR.RECON_BST), (64, HR.RECON_MC)) for i, n in enumerate(names)] + list(HR.RECON_WHY.items())
    for i, n in sel:
        await ax.write(HR.R_PERF_SEL, i)
        await ax.read(HR.R_PERF_VAL); await ax.read(HR.R_PERF_VAL)
        out[n] = await ax.read(HR.R_PERF_VAL)
    return out


def check_perf(p, tag):
    """What must hold between the counters whatever the stream: a wrong index or name on either side breaks one of these."""
    clocks = sum(v for n, v in p.items() if n.startswith("B_"))
    slack = 20000                                    # the counters keep running while they are read one by one
    assert clocks > 0 and abs(clocks - sum(v for n, v in p.items() if n.startswith("R_"))) <= slack, f"{tag}: the two FSM histograms differ in total"
    assert p["M_idle_pipeline_busy"] + p["M_idle_pipeline_empty"] == p["W_no_block_record"], f"{tag}: idle split {p['M_idle_pipeline_busy']} + {p['M_idle_pipeline_empty']} != {p['W_no_block_record']}"
    assert p["M_strip_waits_run_queue"] + p["M_strip_waits_fetch_engine"] <= p["B_MC_FETCH"] + 2, f"{tag}: strip waits exceed B_MC_FETCH"
    assert p["M_fetch_and_filter"] + p["M_fetch_only"] + p["M_rf_engine_idle"] in range(clocks - slack, clocks + slack), f"{tag}: fetch engine busy + idle != clocks"
    assert p["M_fetch_and_filter"] + p["M_filter_only"] + p["M_filt_idle"] in range(clocks - slack, clocks + slack), f"{tag}: filter busy + idle != clocks"
    assert p["M_filt_h_and_v"] <= min(p["M_filt_h_busy"], p["M_filt_v_busy"]), f"{tag}: both sides busy more than either"
    assert p["M_patch_multi_writes"] <= p["M_patch_writes"], f"{tag}: more writes of several words than writes"
    if p["B_MC_STRIP2"]:
        assert p["M_rf_reads"] and p["M_rf_beats"] >= p["M_rf_reads"] and p["M_patch_writes"] and p["M_filt_h_busy"] and p["M_filt_v_busy"] and p["M_filt_out_clocks"], \
            f"{tag}: an inter frame with idle motion-compensation counters: { {n: v for n, v in p.items() if n.startswith('M_')} }"


# TS_PERF_CSV=<prefix>: the card's per-frame counter files from the simulation, in decode.py's formats, so
# tools/perf_compare.py can set a simulated frame beside the card's same frame: <prefix>perf.csv (one line a tile row:
# bytes, clocks from the row's start to tile done, PERF_SYN, PERF_REC) and <prefix>recon.csv (one line a frame: the
# reconstruction counters read after its last tile row, as HostDecoder.perf_note reads them on the card)
PERF_CSV = os.environ.get("TS_PERF_CSV", "")
PERF_COLS = list(HR.RECON_RS) + list(HR.RECON_BST) + list(HR.RECON_WHY.values()) + list(HR.RECON_MC)   # decode.py's column order


# TS_PERF_SYN=1 (with TS_PERF_CSV): each tile engine's syntax FSMs (tile_syntax, blk_syntax, coef_rd perf_st, the
# simulation-only state histograms, read through the hierarchy) over each tile row, as deltas from the row's start, into
# <prefix>syntax.csv (tag, engine, fsm, state, clocks; nonzero only), and one line per engine in the log: what the card
# cannot read (PERF_SYN is one counter for all engines). Written 2026-11-30 for K60-130: on the card a key frame's
# reconstruction is busy 79-92 % of the frame; whether the syntax engines would be the next bound needs each
# engine's own busy time.
PERF_SYN = os.environ.get("TS_PERF_SYN") == "1"
SYN_FSMS = (("tile", "tile_syntax.sv", "t_t"), ("blk", "blk_syntax.sv", "st_t"), ("coef", "coef_rd.sv", "st_t"))
_syn_names = {}


def syn_enum(fname, tname):
    if (fname, tname) not in _syn_names:
        import re as _re
        src = (Path(__file__).resolve().parent.parent / "rtl" / fname).read_text()
        m = _re.search(r"typedef enum[^{]*\{([^}]*)\}\s*" + tname + r"\s*;", src, _re.S)
        _syn_names[(fname, tname)] = [x.strip() for x in _re.sub(r"//[^\n]*", "", m.group(1)).replace("\n", " ").split(",") if x.strip()]
    return _syn_names[(fname, tname)]


def syn_read(dut):
    """{(engine, fsm, state): clocks since the decoder's reset} for every tile engine."""
    out = {}
    for e in range(int(os.environ.get("TE", "1"))):
        ts = dut.u_dec.u_ts.g_e[e].u_ts
        for fsm, fname, tname in SYN_FSMS:
            inst = ts if fsm == "tile" else (ts.u_blk if fsm == "blk" else ts.u_coef)
            for i, n_ in enumerate(syn_enum(fname, tname)):
                out[(e, fsm, n_)] = int(inst.perf_st[i].value)
    return out


def syn_write(tag, base, cur, log=True):
    d = {k: cur[k] - base.get(k, 0) for k in cur}
    pth = PERF_CSV + "syntax.csv"
    new = not os.path.exists(pth)
    with open(pth, "a") as fh:
        if new:
            fh.write("tag,engine,fsm,state,clocks\n")
        for (e, fsm, n_), v in sorted(d.items()):
            if v:
                fh.write(f"{tag},{e},{fsm},{n_},{v}\n")
    for e in sorted({k[0] for k in d}) if log else ():
        t = {n_: v for (ee, f_, n_), v in d.items() if ee == e and f_ == "tile"}
        b = {n_: v for (ee, f_, n_), v in d.items() if ee == e and f_ == "blk"}
        tot = sum(t.values()) or 1
        top = sorted(b.items(), key=lambda kv: -kv[1])[:6]
        cocotb.log.info(f"{tag}: engine {e} tile-FSM {tot} clocks: T_IDLE+T_DONE {t.get('T_IDLE', 0) + t.get('T_DONE', 0)}, "
                        f"T_BLK_W {t.get('T_BLK_W', 0)}, T_SB {t.get('T_SB', 0)}; blk S_TX_EMIT {b.get('S_TX_EMIT', 0)}, S_HOLD {b.get('S_HOLD', 0)}; "
                        f"blk top " + ", ".join(f"{n_} {v}" for n_, v in top))


# TS_PERF_SYN_EVERY (default 400000 clocks, 5 ms at the card's 80 MHz): while a tile row runs, a snapshot that often
# into syntax.csv, tagged "<row tag> @<clocks>" (deltas from the row's start, like the row's own line). A 4K key frame
# is one tile row of 16-22 M clocks on the card and 7-11 h of simulation: without snapshots a run that fails or is
# stopped before the row ends leaves nothing (2026-11-30, two 3.2 h runs). tools/syn_engines.py --windows takes the
# differences between successive snapshots. 0 turns them off.
PERF_SYN_EVERY = int(os.environ.get("TS_PERF_SYN_EVERY", "400000"))


async def syn_snapshots(dut, clk, tag, base):
    n = 0
    while True:
        n += 1
        await ClockCycles(clk, PERF_SYN_EVERY)
        syn_write(f"{tag} @{n * PERF_SYN_EVERY}", base, syn_read(dut), log=False)


async def perf_note(ax, tag, nbytes, clocks):
    """What the card reads after a tile row (HostDecoder.perf_note): PERF_SYN, PERF_REC, then the counters."""
    rec = dict(tag=tag, bytes=nbytes, clocks=clocks, syn=await ax.read(HR.R_PERF_SYN), rec=await ax.read(HR.R_PERF_REC))
    rec["recon"] = await read_perf(ax)
    check_perf(rec["recon"], tag)
    return rec


def perf_write(frame_tag, rows_):
    """Append a frame's tile rows and its last reading to the two files (headers on first use)."""
    pt, pr = PERF_CSV + "perf.csv", PERF_CSV + "recon.csv"
    new = not os.path.exists(pt)
    with open(pt, "a") as fh:
        if new:
            fh.write("tag,bytes,tile_clocks,syn_stall_cycles,rec_idle_cycles\n")
        for r_ in rows_:
            fh.write(f"{r_['tag']},{r_['bytes']},{r_['clocks']},{r_['syn']},{r_['rec']}\n")
    new = not os.path.exists(pr)
    with open(pr, "a") as fh:
        if new:
            fh.write("frame," + ",".join(PERF_COLS) + "\n")
        fh.write(frame_tag + "," + ",".join(str(rows_[-1]["recon"][n_]) for n_ in PERF_COLS) + "\n")
    cocotb.log.info(f"{frame_tag}: perf {rows_[-1]['clocks']} clocks to the last tile done, "
                    f"{sum(v for n_, v in rows_[-1]['recon'].items() if n_.startswith('B_'))} block-FSM clocks -> {pr}")


@cocotb.test()
async def dec_host_inter_vs_model(dut):
    debug = bool(os.environ.get("TD_DEBUG"))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    if os.environ.get("TD_MCTRACE"):
        cocotb.start_soon(TI.mc_trace(dut, dut.u_dec.u_rc))      # the same MC launch trace as test_dec_inter
    if os.environ.get("TD_ARTRACE"):
        cocotb.start_soon(TI.ar_trace(dut))
    if os.environ.get("TD_WINTRACE"):
        cocotb.start_soon(win_trace(dut, dut.u_dec.u_rc, os.environ["TD_WINTRACE"]))
    if os.environ.get("TD_MCTL"):                            # the MC pipeline clock by clock (tools/mc_timeline.py), as in test_dec_inter
        cocotb.start_soon(TI.mc_timeline(dut, dut.u_dec.u_rc, os.environ["TD_MCTL"]))
    if os.environ.get("TD_FBTRACE"):
        _pl = os.environ["TD_FBTRACE"]; cocotb.start_soon(TI.fb_trace(dut, dut.u_dec.u_rc, int(_pl) if _pl.isdigit() else None))
    if os.environ.get("TS_ILA_LOG"):
        cocotb.start_soon(ila_log(dut, os.environ["TS_ILA_LOG"]))
    if hasattr(dut, "clk2x"):
        cocotb.start_soon(Clock(dut.clk2x, 5, unit="ns").start())

        async def phase_gen():
            while True:
                await cocotb.triggers.RisingEdge(dut.clk)
                await Timer(2.5, "ns")
                dut.phase.value = 1
                await Timer(5, "ns")
                dut.phase.value = 0
        dut.phase.value = 0
        cocotb.start_soon(phase_gen())
    ax = AxiLite(dut, dut.clk)
    # TS_AXI_STALL: the chance that the memory model holds an address or a beat back for a clock (0.2 as always; 0 is
    # the nearest to the card since rf_ddr_bridge, with TS_AXI_LAT / TS_AXI_OUT for its latency: tools/perf_compare.py)
    mem = AxiMem(dut, dut.clk, seed=1, stall=float(os.environ.get("TS_AXI_STALL", "0.2")))
    seg_ranges = []                                          # the segment-id areas the loads read, as [first, past the last) addresses
    if MF_SLOW or SEG_SLOW:
        def slow(adr):
            n = MF_SLOW if (adr >= MODEL_FS_BASE or (adr >= FLUSH_BASE and (adr - FLUSH_BASE) % FLUSH_STRIDE >= 0x1800_0000)) else 0
            if SEG_SLOW and any(lo <= adr < hi for lo, hi in seg_ranges):
                n = max(n, SEG_SLOW)
            return n
        mem.slow = slow
    cocotb.start_soon(mem.run())
    cocotb.start_soon(mem.run_read())
    # reference fetch's channel; with RCH2=1 (K60-162) the chroma lane's fetch has its own, and TS_AXI_RATE=<beats a
    # clock> puts the controller's rate behind them (tb/axi_mem.py ReadRate)
    global RF_READERS
    RF_READERS = [mem.reader("m_rf_axi_")] + ([mem.reader("m_rf2_axi_", seed=4)] if int(os.environ.get("RCH2", "0")) else [])
    ReadRate.share(RF_READERS)
    for r_ in RF_READERS:
        cocotb.start_soon(r_.run_read())
    flush_w = mem.writer("m_rf_axi_")                        # the picture flush's 64-byte write channel (K60-101)
    cocotb.start_soon(flush_w.run())
    dut.aresetn.value = 0
    await ClockCycles(dut.clk, 4)
    dut.aresetn.value = 1
    await ClockCycles(dut.clk, 2)
    ident = await ax.read(R_ID, expect=0xA71D0001)
    assert ident == 0xA71D0001, f"ID register reads 0x{ident:08x}"
    cfg = await ax.read(R_CFG)
    dut._log.info(f"dec_host ID 0x{ident:08x} CFG 0x{cfg:08x}: FBX {cfg >> 16 & 0xFF} FBY {cfg >> 8 & 0xFF} lanes {cfg >> 4 & 0xF} uram {cfg & 1}")
    stats = dict(frames=0, inter_frames=0, model_only=0, tiles=0, bytes=0, pixels=0, ref_loads=0, stage="lr")
    ivfs = [p for p in os.environ.get("TS_IVF", "").split(",") if p]
    # generated one-frame streams (tools/gen_stream.py through test_tile_syntax.gen, the format drawn from the seed as
    # test_dec_host did): TS_SEEDS=7,8 with TS_W / TS_H. They came through the whole-picture host test until 2026-11-21.
    gen_raw = {}
    for seed in [int(x) for x in os.environ.get("TS_SEEDS", "").split(",") if x]:
        gw, gh = int(os.environ.get("TS_W", "128")), int(os.environ.get("TS_H", "96"))
        fmt = os.environ.get("TS_FMT") or random.Random(seed * 7).choice(["420", "444", "mono", "422"])
        gd, gargs = TT.gen(seed, gw, gh, fmt)
        gname = f"seed{seed}_{fmt}_bd{gargs['bd']}_{gw}x{gh}.gen"
        gen_raw[gname] = gd
        ivfs.append(gname)
    assert ivfs, "TS_IVF=<stream.obu>[,...] or TS_SEEDS=<n>[,...] is required"
    frames_sel = {int(x) for x in os.environ.get("TS_FRAMES", "").split(",") if x}
    fi_global = 0                                            # flush regions are per decoded frame across streams
    for path in ivfs:
        if path in gen_raw:
            d = gen_raw[path]                                # parsed by the generator's wrapper
        else:
            d = op.Decoder()
            with open(path, "rb") as fh:
                raw = fh.read()
            if path.endswith(".obu"):
                d.feed_annexb(raw)
            else:
                d.feed_ivf(raw)
        name = Path(path).name
        seq = sm.SequenceState()
        store = {}                                           # slot -> store_entry
        ts_pool = int(os.environ.get("TS_POOL", "0"))         # N: pictures in a pool of N frame buffers with the host's recycling rule
        slot_areas = {}                                      # slot -> dict(seg=(base, rowb) | None, cdf=base | None)
        def_loaded = set()                                   # the default-rows areas placed in the AXI memory so far
        slot_mem = {}                                        # slot -> (gen, [(base, stride) per plane]) of the model picture loaded at the slot's own address
        hdr_iter = iter(d.frame_headers)
        for fi, tile_idx in enumerate(d.frames):
            if frames_sel and fi > max(frames_sel):          # nothing after the last selected frame is compared: stop (as test_dec_inter)
                dut._log.info(f"{name}: frames after {max(frames_sel)} not run (TS_FRAMES)")
                break
            ph = None
            for ph in hdr_iter:
                if ph.show_existing_frame:
                    seq.show_existing(ph)
                    if ph.frame_type == 0 and ph.frame_to_show_map_idx in store:
                        for i in range(8):
                            store[i] = store[ph.frame_to_show_map_idx]
                    continue
                break
            assert ph is not None and not ph.show_existing_frame, f"{name}: frame {fi} has no parsed header"
            ctx = seq.start_frame(ph)
            th0 = d.tiles[tile_idx[0]][0]
            n_tile_cols = len({d.tiles[ti][0].MiColStart for ti in tile_idx})
            tag = f"{name} frame {fi}"
            dut._log.info(f"{tag}: {th0.FrameWidth}x{th0.FrameHeight} (upscaled {th0.UpscaledWidth}) bd{th0.BitDepth} {'intra' if ph.FrameIsIntra else 'inter'}, "
                          f"refs {list(ph.ref_frame_idx) if not ph.FrameIsIntra else []}, refresh 0x{ph.refresh_frame_flags:02x}, cdef {HR.cdef_on(th0)} sr {th0.use_superres} "
                          f"lr {[t for t in th0.FrameRestorationType[:th0.NumPlanes]]}")
            model_only = (frames_sel and fi not in frames_sel) or not HostDecoder.window_ok(th0, n_tile_cols, sb128=bool(int(os.environ.get("SB128", "0"))), fbx=int(os.environ.get("FBX", "9")), fby=int(os.environ.get("FBY", "9")), te=int(os.environ.get("TE", "1")))
            if model_only and not frames_sel:
                dut._log.info(f"{tag}: outside the window build's limits (sb128 / non-4:2:0 / tile columns): model only")
            # ---- the model decodes the frame (the RTL follows tile by tile unless model_only)
            frame = {"refs": store}
            decs, summaries = [], []
            loaded_cdf = False
            cdf_area = None
            if not model_only:
                await ax.write(R_CTRL, CTRL_RST)
                await ClockCycles(dut.clk, 4)
                await ax.write(R_CTRL, 0)
                fmt16 = th0.BitDepth > 8
                # the card loads the frame's state itself (docs/frame-state.md): the loader reads the primary slot's areas (written by the card in earlier frames)
                prim = slot_areas.get(ph.ref_frame_idx[ph.primary_ref_frame]) if ph.primary_ref_frame != sm.PRIMARY_REF_NONE else None
                seg_ld = prim["seg"] if (ctx.prev_segment_ids is not None and prim and prim.get("seg")) else None
                mf_tab = None
                if ctx.motion_field is not None:
                    mf_tab = HR.mf_table(ph, seq.slots, lambda sl: slot_areas.get(getattr(sl, "slot_index", -1), {}).get("mv"),
                                         lambda a, b: sm.SequenceState.relative_dist(ph, a, b))
                cdf_ld = prim["cdf"] if (ctx.cdfs is not None and prim and prim.get("cdf") is not None) else None
                if ctx.cdfs is None or isinstance(cdf_ld, tuple):
                    # the defaults (no primary slot, or ("defaults", base_q_idx): a slot that kept its frame's starting
                    # defaults): from the default-rows area of their class, as the host does (HostDecoder.decode_frames_inter)
                    q_def = cdf_ld[1] if isinstance(cdf_ld, tuple) else th0.base_q_idx
                    cdf_ld = DEF_BASE + M.default_class(q_def) * HR.DEF_AREA_BYTES
                    if cdf_ld not in def_loaded:
                        mem.load(cdf_ld, HR.fs_pack_cdf(M.default_rows(q_def)))
                        def_loaded.add(cdf_ld)
                    stats["def_ld_frames"] = stats.get("def_ld_frames", 0) + 1
                assert (ctx.prev_segment_ids is None) == (seg_ld is None), f"{tag}: the model has a previous segment map but no slot area holds one"
                assert ctx.cdfs is None or cdf_ld is not None or (prim and isinstance(prim.get("cdf"), tuple)), f"{tag}: the model inherits CDFs but no slot area holds them"
                # the frame's header, the loader's registers and START_LOAD, as the host writes them (HR.load_seq)
                seq_ld = HR.load_seq(th0, seg=seg_ld, cdf_base=cdf_ld, zero_seg=(seg_ld is None and not ph.FrameIsIntra), mf=mf_tab)
                if seg_ld is not None and (seg_ld[0], seg_ld[0] + seg_ld[1] * th0.MiRows) not in seg_ranges:
                    seg_ranges.append((seg_ld[0], seg_ld[0] + seg_ld[1] * th0.MiRows))
                # which way the frame's segment map came: from a slot's area in DDR, as zeros, or not at all
                k_seg = "seg_ld_frames" if seg_ld is not None else ("seg_zero_frames" if not ph.FrameIsIntra else "seg_none_frames")
                stats[k_seg] = stats.get(k_seg, 0) + 1
                await write_seq(ax, seq_ld[:-1])
                t_ld = get_sim_time("ns")
                await ax.write(*seq_ld[-1])
                for _ in range(400000):          # a 1080p frame: zero map + CDF rows + motion-field projection ran past 460k cycles (2026-11-02)
                    stv = await ax.read(HR.R_FS_STATUS)
                    if stv & HR.FS_LD_DONE:
                        break
                    await ClockCycles(dut.clk, 20)
                else:
                    raise AssertionError(f"{tag}: the frame-state loader never finished (FS_STATUS 0x{stv:08x})")
                stats["ld_cycles"] = stats.get("ld_cycles", 0) + int((get_sim_time("ns") - t_ld) / CLK_NS)   # the loader group's wait, polled every ~20 cycles
                assert not (stv & HR.FS_LD_ERR), f"{tag}: the frame-state loader reported a read error"
                loaded_cdf = cdf_ld is not None
                stats["ld_frames"] = stats.get("ld_frames", 0) + 1
                if not ph.FrameIsIntra:
                    # the slot table before the frame; references the RTL never flushed go in at a slot address
                    if mf_tab is not None:
                        stats["mf_frames"] = stats.get("mf_frames", 0) + 1
                        # how much the engine really did: sources read (a frame whose table is empty only runs the clear pass)
                        stats["mf_srcs"] = stats.get("mf_srcs", 0) + len(mf_tab["src"])
                        stats["mf_srcs_fwd"] = stats.get("mf_srcs_fwd", 0) + sum(1 for sd in mf_tab["src"] if sd["sign"] > 0)
                    ref_store = {}
                    for i in range(7):
                        slot = ph.ref_frame_idx[i]
                        assert slot in store, f"{tag}: reference {i + 1} points at empty slot {slot}"
                        st = store[slot]
                        if st["mem"] is None or TI.packed(st["hdr"]):
                            # a picture the RTL never flushed: in the AXI memory at this slot's own address (once per entry per slot).
                            # PK10=1, before the flush packs (K60-164 stage 1, the what-if): the flush still writes 16-bit
                            # samples, so a 10-bit reference the RTL did flush is loaded here too, packed, from the model's
                            # picture (which flush_compare found equal to the flush)
                            if slot_mem.get(slot, (None,))[0] != st["gen"]:
                                TI.load_slot(mem, st["hdr"], slot, st["planes"])
                                slot_mem[slot] = (st["gen"], [(TI.SLOT_BASE + slot * TI.SLOT_STRIDE + p * TI.PLANE_STRIDE, stride)
                                                              for p, (w, h, stride) in enumerate(TI.plane_geometry(st["hdr"], st["planes"]))])
                                stats["ref_loads"] += 1
                            planes_at = slot_mem[slot][1]
                        else:
                            planes_at = st["mem"]
                        ref_store[slot] = dict(planes=planes_at, upscaled_width=st["upscaled_width"], frame_height=st["frame_height"])
                    await write_seq(ax, HR.ref_seq(ph, ref_store, fmt16, pk10=TI.packed(th0)))
                    stats["inter_frames"] += 1
                elif ctx.prev_segment_ids is not None or True:
                    pass                                     # intra frames read neither band
                if ts_pool:
                    # the host's frame-buffer pool and recycling rule (HR.pool_target: a buffer stays live while any slot
                    # names a picture or state areas in it), so a buffer reused too early fails here, not on the card
                    flush_base = HR.pool_target(FLUSH_BASE, FLUSH_STRIDE, ts_pool, store, slot_areas.values(), tag)
                else:
                    flush_base = FLUSH_BASE + fi_global * FLUSH_STRIDE
                # the frame-state sideband areas (docs/frame-state.md) in the frame's own region, past any picture
                fs_seq, fsL = HR.fs_regs(th0, flush_base + 0x1800_0000)
                await write_seq(ax, fs_seq)
                await TH.pipe_start(ax, th0, n_tile_cols, flush_base, mem, clear=False, visible=not th0.allow_intrabc)
            rows = False if loaded_cdf else (M.rows_of(ctx.cdfs) if ctx.cdfs is not None else None)   # False: the loader wrote them
            cdf_area = flush_base + 0x1C00_0000 if not model_only else None      # this frame's saved CDF rows
            pending_k = []
            pending = []                                      # the tiles of a tile row go to the engines together
            perf_rows = []                                    # TS_PERF_CSV: the card's reading after each tile row

            async def tile_row(rows_, tag_):
                t_row = get_sim_time("ns")
                syn0 = syn_read(dut) if (PERF_CSV and PERF_SYN) else None
                snap = cocotb.start_soon(syn_snapshots(dut, ax.clk, tag_, syn0)) if (syn0 is not None and PERF_SYN_EVERY > 0) else None
                try:
                    await TH.run_tile_row(ax, rows_, tag_, stats, rows=rows)
                finally:
                    if snap is not None:
                        snap.cancel()
                if PERF_CSV:
                    perf_rows.append(await perf_note(ax, tag_, sum(len(dd_) for _, _, dd_ in rows_), int((get_sim_time("ns") - t_row) / CLK_NS)))
                    if syn0 is not None:
                        syn_write(tag_, syn0, syn_read(dut))
            for k, ti in enumerate(tile_idx):
                th, data = d.tiles[ti]
                dec = TD.RecFrame(th, data, frame, ctx=ctx)
                dec.decode_tile()
                decs.append(dec)
                summaries.append(sm.TileSummary(dec, keep_cdf=(k == ph.context_update_tile_id)))
                if not model_only:
                    if pending and th.MiRowStart != pending[0][0].MiRowStart:
                        await tile_row(pending, f"{tag} tile row {pending[0][0].MiRowStart}")
                        if ph.context_update_tile_id in pending_k and not getattr(ph, "disable_frame_end_update_cdf", 0):
                            await cdf_save(ax, dut, cdf_area, pending_k.index(ph.context_update_tile_id), tag, stats)
                        pending, pending_k = [], []
                    pending.append((th, dec, data)); pending_k.append(k)
                    if k == len(tile_idx) - 1:
                        await tile_row(pending, f"{tag} tile row {pending[0][0].MiRowStart}")
                        if os.environ.get("TS_RB") == "1" and len(pending) == 1 and stats.get("rb_checks", 0) < 2 and not th.disable_cdf_update:
                            await TH.check_cdf_readback(ax, dec, f"{tag} tile {k}", stats)      # the working store through DEF_ADDR bit 31
                        if ph.context_update_tile_id in pending_k and not getattr(ph, "disable_frame_end_update_cdf", 0):
                            await cdf_save(ax, dut, cdf_area, pending_k.index(ph.context_update_tile_id), tag, stats)
                        pending, pending_k = [], []
            # ---- the in-loop filters: the sequencer runs them, the model follows (LF in place: frame["planes"] = deblocked)
            pre = [[row[:] for row in p_] for p_ in frame["planes"]] if not model_only else None
            t_mf = time.monotonic()                       # pure-Python LF/CDEF/SR/LR: minutes at 1080p, hours with LR on every plane
            planes = TH.model_filters(th0, decs, frame["planes"])
            dut._log.info(f"{tag}: model filters done in {time.monotonic() - t_mf:.0f} s (simulated time stood still)")
            layout = None
            if not model_only:
                await TH.pipe_finish(ax, tag)
                layout = await flush_compare(ax, mem, th0, flush_base, planes, tag, stats, pre=pre, deblocked=frame["planes"],
                                             blocks=[b for dd in decs for b in dd.blocks], visible=not th0.allow_intrabc)
                fi_global += 1
                stats["frames"] += 1
                if PERF_CSV:
                    perf_write(tag, perf_rows)
                dut._log.info(f"{tag}: identical ({len(tile_idx)} tiles, {th0.UpscaledWidth}x{th0.FrameHeight} bd{th0.BitDepth}, "
                              f"{'inter' if not ph.FrameIsIntra else 'intra'}, {sum(1 for dd in decs for b in dd.blocks if b.get('inter'))} inter blocks)")
            else:
                stats["model_only"] += 1
            # ---- the frame becomes a reference (model picture + where the flush put it)
            seq.end_frame(ph, summaries, frame_cdfs=ctx.cdfs)
            for i in range(8):                                # the slots know their index (the projection table looks areas up by it)
                seq.slots[i].slot_index = i
            if not model_only and ph.refresh_frame_flags:
                # the card's frame-state sideband against the model's saved motion field and segmentation map (7.19 / 7.20)
                for _ in range(2000):
                    if not (await ax.read(HR.R_FS_STATUS)) & 1:
                        break
                    await ClockCycles(dut.clk, 50)
                else:
                    raise AssertionError(f"{tag}: the frame-state sideband DMA never went idle")
                saved = seq.slots[next(i for i in range(8) if (ph.refresh_frame_flags >> i) & 1)]
                c_refs, c_mvs = HR.fs_unpack_mv(th0, mem.read(fsL["mv_base"], fsL["mv_bytes"]), fsL["mv_rowb"])
                bad = []
                for y8 in range(th0.MiRows >> 1):
                    for x8 in range(th0.MiCols >> 1):
                        mr = saved.ref_frames[2 * y8 + 1][2 * x8 + 1]
                        mm = saved.mvs[2 * y8 + 1][2 * x8 + 1] if mr > 0 else (0, 0)
                        cr, cm = c_refs[y8][x8], c_mvs[y8][x8]
                        if (cr != (mr if mr > 0 else 0)) or (cr and tuple(cm) != tuple(mm)):
                            bad.append((y8, x8, (cr, cm), (mr, mm)))
                assert not bad, f"{tag}: {len(bad)} MV sideband cells differ (y8, x8, card, model): {bad[:6]}"
                if not (getattr(ph, "segmentation_enabled", 0) and not getattr(ph, "segmentation_update_map", 1)):
                    c_seg = HR.fs_unpack_seg(th0, mem.read(fsL["seg_base"], fsL["seg_bytes"]), fsL["seg_rowb"])
                    badseg = [(r, c, c_seg[r][c], saved.segment_ids[r][c]) for r in range(th0.MiRows) for c in range(th0.MiCols)
                              if c_seg[r][c] != saved.segment_ids[r][c]]
                    assert not badseg, f"{tag}: {len(badseg)} segment-id sideband cells differ (row, col, card, model): {badseg[:6]}"
                stats["fs_frames"] = stats.get("fs_frames", 0) + 1
                if saved.cdfs is not None and not getattr(ph, "disable_frame_end_update_cdf", 0):
                    c_cdf = mem.read(cdf_area, HR.CDF_AREA_BYTES)
                    m_cdf = HR.fs_pack_cdf(M.rows_of(saved.cdfs))
                    badrows = [i for i in range(M.ROWS) if c_cdf[32 * i: 32 * i + 32] != m_cdf[32 * i: 32 * i + 32]]
                    stats["cdf_area_frames"] = stats.get("cdf_area_frames", 0) + 1
                    i = badrows[0] if badrows else 0
                    assert not badrows, (f"{tag}: saved CDF area: {len(badrows)} of {M.ROWS} rows differ from the model's saved rows; first row {i}: "
                                         f"card {int.from_bytes(c_cdf[32 * i: 32 * i + 32], 'little'):062x} model {int.from_bytes(m_cdf[32 * i: 32 * i + 32], 'little'):062x}")
            planes_ref = TI.ref_planes_of(th0, planes)
            entry = store_entry(th0, ph, planes_ref, None if os.environ.get("TS_REFS_FROM_MODEL") == "1" else layout, fi)
            if not model_only:
                # the slot's areas for later frames (7.20): the map is this frame's unless it kept the previous one verbatim;
                # the CDF rows are the saved ones unless the frame-end update was disabled (then the ones it started with)
                primA = slot_areas.get(ph.ref_frame_idx[ph.primary_ref_frame]) if ph.primary_ref_frame != sm.PRIMARY_REF_NONE else None
                seg_a = (primA["seg"] if primA else None) if (getattr(ph, "segmentation_enabled", 0) and not getattr(ph, "segmentation_update_map", 1)) else (fsL["seg_base"], fsL["seg_rowb"])
                cdf_a = ((primA["cdf"] if primA else ("defaults", th0.base_q_idx)) if getattr(ph, "disable_frame_end_update_cdf", 0) else cdf_area)
                areas = dict(seg=seg_a, cdf=cdf_a, mv=(fsL["mv_base"], fsL["mv_rowb"]))
            if model_only and ph.refresh_frame_flags:
                # the frame never ran on the RTL: what the card would have left in its areas comes from the model
                saved = seq.slots[next(i for i in range(8) if (ph.refresh_frame_flags >> i) & 1)]
                mL = HR.fs_layout(th0, MODEL_FS_BASE + fi * MODEL_FS_STRIDE)
                assert mL["total"] <= MODEL_FS_STRIDE, f"{tag}: the state areas ({mL['total']} bytes) do not fit the model region's stride"
                mem.load(mL["mv_base"], HR.fs_pack_mv(th0, saved.ref_frames, saved.mvs, mL["mv_rowb"]))
                mem.load(mL["seg_base"], HR.fs_pack_seg(th0, saved.segment_ids, mL["seg_rowb"]))
                cdf_m = None
                if saved.cdfs is not None:
                    mem.load(mL["cdf_base"], HR.fs_pack_cdf(M.rows_of(saved.cdfs)))
                    cdf_m = mL["cdf_base"]
                areas = dict(seg=(mL["seg_base"], mL["seg_rowb"]), cdf=cdf_m, mv=(mL["mv_base"], mL["mv_rowb"]))
                stats["model_state_frames"] = stats.get("model_state_frames", 0) + 1
            for i in range(8):
                if (ph.refresh_frame_flags >> i) & 1:
                    store[i] = entry
                    if not model_only or ph.refresh_frame_flags:
                        slot_areas[i] = areas
            if debug:
                dut._log.info(f"{tag}: picture {len(planes_ref[0][0])}x{len(planes_ref[0])} -> slots {[i for i in range(8) if (ph.refresh_frame_flags >> i) & 1]}"
                              f"{' at ' + hex(layout[0][0]) if layout else ' (model only)'}")
            if os.environ.get("TS_PERF_RECON") == "1" and not model_only:
                pf = await read_perf(ax)
                check_perf(pf, tag)
                stats["perf_frames"] = stats.get("perf_frames", 0) + 1
                stats["perf_mc_frames"] = stats.get("perf_mc_frames", 0) + (1 if pf["B_MC_STRIP2"] else 0)
                if debug or os.environ.get("TS_PERF_PRINT") == "1":
                    dut._log.info(f"{tag}: perf " + ", ".join(f"{n} {v}" for n, v in pf.items() if v and n[:2] in ("M_", "W_", "T_")) + f", B_MC_FETCH {pf['B_MC_FETCH']}, B_IDLE {pf['B_IDLE']}")
            del decs
    assert not mem.errors, f"AXI errors: {mem.errors[:4]}"
    # a run in which no frame reached the RTL is not a pass (2026-11-19: a two-tile-column clip on a TE=1 build
    # reported OK with frames 0, model_only 9)
    assert stats["frames"] > 0, f"no frame was decoded by the RTL ({stats['model_only']} model only): the build does not take these streams"
    # the 64-byte read channels as the memory model saw them (K60-162): beats and reads a channel, clocks a beat waited
    # for the controller's rate (TS_AXI_RATE; 0 with one channel and a rate of 1 or more)
    dut._log.info("[rch] " + "; ".join(f"{r_.p} reads {r_.read_bursts} beats {r_.read_beats} rate_waits {r_.rate_waits}" for r_ in RF_READERS)
                  + f"; TS_AXI_RATE {os.environ.get('TS_AXI_RATE', 'none')} RCH2 {os.environ.get('RCH2', '0')} PK10 {os.environ.get('PK10', '0')}")
    dut._log.info(f"OK: {stats}")
