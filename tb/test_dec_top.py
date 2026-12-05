"""End-to-end decoder test: dec_top vs the Python model on generated streams. Every frame runs under the frame
sequencer (frame_start, the tiles, frame_done): every tile is decoded by both, the streaming filter chain filters
behind the tiles, and a picture is read back through the host port and compared. TS_STAGE picks the picture: recon
(the default) is the reconstruction the chain leaves in fb0, against the model's CurrFrame before the loop filter
over the MI-aligned area; lr is the final picture in fb2, against the model after deblocking, CDEF, super-resolution
and loop restoration. With TS_NOMODEL=1 and TS_IVF the RTL alone decodes real streams and the final picture is
compared with dav1d's (refout/, or the Argon md5).

Env: TS_SEEDS (as in test_tile_syntax), TS_W / TS_H (frame size, default 128x96), TS_FMT, TS_SCREEN (1/0/rand),
TS_NOLR, TD_DEBUG=1 (per-tile record counting + hang dump), TS_FRAMES=2,5 (model-compare mode with TS_IVF: only these
decoded-frame indices; frames with primary_ref_frame = NONE are independent; model-free mode: a frame range of a stream
of intra frames, compared with dav1d's pictures, see rtl_only_stream).
"""
import copy
import os
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge, Timer

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "tools"))
import cdf_map as M                     # noqa: E402
import cdef_model as cdm                # noqa: E402
import lf_model as lfm                  # noqa: E402
import filter_chain_model as fcm       # noqa: E402
import lf_edge_vec as lev              # noqa: E402
import cdef_vec as cdv                  # noqa: E402
import lr_model as lrm
import superres_model as srm                  # noqa: E402
import recon_model as rm                # noqa: E402
import host_regs as HR                 # noqa: E402
import test_tile_syntax as TT           # noqa: E402
import xcheck_frame as xf               # noqa: E402

STAGE = os.environ.get("TS_STAGE", "recon")      # recon | lr: the picture compared (the reconstruction in fb0, the final picture in fb2)
assert STAGE in ("recon", "lr"), f"TS_STAGE={STAGE}: recon (the reconstruction) or lr (the final picture)"

from host_regs import REC_FIELDS, rec_vals   # noqa: E402,F401


rtl_pal = {}
ft_seen = set()


class RecFrame(rm.FrameRecon):
    """FrameRecon that also records each block's palette colours / maps for mismatch diagnostics."""

    ft_log = {}      # (r, c, plane) -> filter type the model used

    def get_filter_type(self, plane):
        ft = super().get_filter_type(plane)
        RecFrame.ft_log[(self.MiRow, self.MiCol, plane)] = ft
        return ft

    def decode_block(self, r, c, subSize):
        super().decode_block(r, c, subSize)
        b = self.blocks[-1]
        b["col_y"] = list(self.palette_colors_y[:self.PaletteSizeY])
        b["col_u"] = list(self.palette_colors_u[:self.PaletteSizeUV])
        b["col_v"] = list(self.palette_colors_v[:self.PaletteSizeUV])
        b["cmap_y"], b["cmap_uv"] = self.ColorMapY, self.ColorMapUV
        b["qidx"] = self.CurrentQIndex



_feed_task = [None]


def start_feed(dut, coro):
    """Start a byte feeder for a tile, cancelling the previous tile's feeder first: a tile may carry trailing
    bytes the decoder never fetches (Argon streams do), which would leave the old feeder blocked and its bytes
    interleaving with the next tile's."""
    if _feed_task[0] is not None and not _feed_task[0].done():
        _feed_task[0].cancel()
    dut.in_valid.value = 0
    _feed_task[0] = cocotb.start_soon(coro)
    return _feed_task[0]


def perf_report(dut, tag, stats, cycles):
    """After a tile: the syntax-stalled / reconstruction-idle counters and, with TS_PERF, the per-state cycle histograms
    of the reconstruction and syntax FSMs plus the transform histogram (deltas since the previous tile). Both tile-run paths
    (the held-done poll and the cycle-accurate loop) call it; before 2026-11-03 only the first printed it."""
    dut._log.info(f"{tag}: tile done in ~{cycles} cycles (syntax stalled on recon {int(dut.perf_syn_stall.value)}, recon idle {int(dut.perf_rec_idle.value)})")
    if os.environ.get("TS_PERF"):
        import re as _re
        def enum_names(fname, tname):
            src = (HERE.parent / "rtl" / fname).read_text()
            m = _re.search(r"typedef enum[^{]*\{([^}]*)\}\s*" + tname + r"\s*;", src, _re.S)
            return [x.strip() for x in _re.sub(r"//[^\n]*", "", m.group(1)).replace("\n", " ").split(",") if x.strip()]
        rs_names = [n[2:] for n in enum_names("recon_top.sv", "rst_t")]      # R_IDLE -> IDLE
        bst_names = [n[2:] for n in enum_names("recon_top.sv", "bst_t")]     # B_MC_FETCH -> MC_FETCH
        prev = getattr(perf_report, "_perf_prev", None) or ({}, {})
        cur_rs = {n: int(dut.u_rc.perf_rs[i].value) for i, n in enumerate(rs_names)}
        cur_b = {n: int(dut.u_rc.perf_bst[i].value) for i, n in enumerate(bst_names)}
        d_rs = {n: cur_rs[n] - prev[0].get(n, 0) for n in rs_names}
        d_b = {n: cur_b[n] - prev[1].get(n, 0) for n in bst_names}
        perf_report._perf_prev = (cur_rs, cur_b)
        tot = sum(d_rs.values()) or 1
        dut._log.info(f"{tag}: recon tx-FSM cycles " + ", ".join(f"{n} {v} ({100 * v // tot}%)" for n, v in d_rs.items() if v))
        dut._log.info(f"{tag}: recon blk-FSM cycles " + ", ".join(f"{n} {v}" for n, v in d_b.items() if v))
        if hasattr(dut.u_rc, "perf_mc"):                                     # inside motion compensation (host_regs.RECON_MC)
            import host_regs as _HR
            cur_m = {n[2:]: int(dut.u_rc.perf_mc[i].value) for i, n in enumerate(_HR.RECON_MC)}
            prev_m = getattr(perf_report, "_perf_prev_mc", None) or {}
            perf_report._perf_prev_mc = cur_m
            dut._log.info(f"{tag}: recon mc counters " + ", ".join(f"{n} {v - prev_m.get(n, 0)}" for n, v in cur_m.items()))
        if stats.get("tx_hist"):
            names_sz = ["4x4","8x8","16x16","32x32","64x64","4x8","8x4","8x16","16x8","16x32","32x16","32x64","64x32","4x16","16x4","8x32","32x8","16x64","64x16"]
            names_ty = ["DCT_DCT","ADST_DCT","DCT_ADST","ADST_ADST","FLIPADST_DCT","DCT_FLIPADST","FLIPADST_FLIPADST","ADST_FLIPADST","FLIPADST_ADST","IDTX","V_DCT","H_DCT","V_ADST","H_ADST","V_FLIPADST","H_FLIPADST"]
            h = stats.pop("tx_hist")
            top = sorted(h.items(), key=lambda kv: -kv[1])[:16]
            dut._log.info(f"{tag}: tx blocks {sum(h.values())} by (chroma, size, type, no-residual): " +
                          ", ".join(f"{'uv' if c else 'y'} {names_sz[sz]} {names_ty[ty]}{' skip' if sk else ''} {n}" for (c, sz, ty, sk), n in top))
        # syntax side: tile FSM, block FSM and coefficient reader, state names parsed from the RTL enums
        prev_s = getattr(perf_report, "_perf_prev_syn", None) or {}
        cur_s = {}
        ts0 = dut.u_ts.g_e[0].u_ts if hasattr(dut.u_ts, "g_e") else dut.u_ts    # engine 0 (tile_engines since 2026-10-27)
        groups = [("tile", ts0, "tile_syntax.sv", "t_t"), ("blk", ts0.u_blk, "blk_syntax.sv", "st_t"), ("coef", ts0.u_coef, "coef_rd.sv", "st_t")]
        if hasattr(dut.u_rc, "g_inter"):
            groups.append(("mc", dut.u_rc.g_inter.u_mc, "mc_filt.sv", "st_t"))    # the motion-compensation filter's states
        for label, inst, fname, tname in groups:
            names = enum_names(fname, tname)
            cur_s[label] = {n: int(inst.perf_st[i].value) for i, n in enumerate(names)}
            d = {n: cur_s[label][n] - prev_s.get(label, {}).get(n, 0) for n in names}
            tot = sum(d.values()) or 1
            top = sorted(d.items(), key=lambda kv: -kv[1])[:14]
            dut._log.info(f"{tag}: syntax {label}-FSM cycles (total {tot}) " + ", ".join(f"{n} {v} ({100 * v // tot}%)" for n, v in top if v))
        perf_report._perf_prev_syn = cur_s

async def run_tile(dut, th, dec, data, tag, stats, debug, frame_parity=0, rows=None):
    """rows: the tile's starting CDF rows (an inter frame's inherited CDFs); default: the defaults for base_q_idx."""
    dut.hdr.value = TT.pack(TT.HDR_FIELDS, TT.hdr_vals(th, dec, frame_parity))
    dut.rh.value = TT.pack(REC_FIELDS, rec_vals(th))
    for i, row in enumerate(rows if rows is not None else M.default_rows(th.base_q_idx)):
        dut.def_we.value = 1
        dut.def_addr.value = i
        dut.def_data.value = row
        await RisingEdge(dut.clk)
    dut.def_we.value = 0
    dut.tile_start.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, "ns")
    dut.tile_start.value = 0
    feeder = start_feed(dut, TT.feed_bytes(dut, data))
    cycles = 0
    idle = 0
    blocks = txb = 0
    if os.environ.get("TS_NOMODEL"):
        # coarse wait: the records are not compared, so poll the held tile_done every 128 cycles
        while True:
            await ClockCycles(dut.clk, 128)
            cycles += 128
            await ReadOnly()
            if int(dut.tile_done_lvl.value):
                break
            assert not int(dut.unsupported.value), f"{tag}: RTL flagged unsupported syntax"
            assert cycles < 400_000_000, f"{tag}: tile did not finish"
        await Timer(1, "ns")
        stats["tiles"] += 1
        stats["cycles"] += cycles
        perf_report(dut, tag, stats, cycles)
        return
    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        cycles += 1
        idle += 1
        if int(dut.blk_done.value):
            blocks += 1
            idle = 0
            got = TT.blk_views(TT.unpack(TT.BLK_FIELDS, int(dut.blk_rec.value)))
            if got["pal_y"] or got["pal_uv"]:
                stats["palblocks"] = stats.get("palblocks", 0) + 1     # blocks the RTL decoded with a palette
                rtl_pal[(got["r"], got["c"])] = ([(got["col_y"] >> (12 * k)) & 0xFFF for k in range(got["pal_y"])],
                                                 [(got["col_u"] >> (12 * k)) & 0xFFF for k in range(got["pal_uv"])],
                                                 [(got["col_v"] >> (12 * k)) & 0xFFF for k in range(got["pal_uv"])])
        if int(dut.tx_done.value) and int(dut.u_ts.g_e[0].u_q.tx_ack.value):   # engine 0's event queue (tile_engines since the tiles merge)
            txb += 1
            idle = 0
            if os.environ.get("TS_PERF"):                  # transform size x type histogram (what the profile's ITX_W state ran)
                tr = TT.unpack(TT.TX_FIELDS, int(dut.tx_rec.value))
                h = stats.setdefault("tx_hist", {})
                k = (tr["plane"] != 0, tr["txsz"], tr["txtype"], bool(tr["skip"]) or tr["eob"] == 0)
                h[k] = h.get(k, 0) + 1
            if debug:
                bb = TT.unpack(TT.BLK_FIELDS, int(dut.u_rc.b.value))
                key = (bb["r"], bb["c"])
                if key not in ft_seen:
                    ft_seen.add(key)
                    rtl_fty, rtl_ftuv = int(dut.u_rc.ft_y.value), int(dut.u_rc.ft_uv.value)
                    m_fty = RecFrame.ft_log.get((bb["r"], bb["c"], 0))
                    m_ftuv = RecFrame.ft_log.get((bb["r"], bb["c"], 1))
                    if (m_fty is not None and m_fty != rtl_fty) or (m_ftuv is not None and m_ftuv != rtl_ftuv):
                        dut._log.info(f"FT MISMATCH block ({bb['r']},{bb['c']}) size {bb['bsize']} ymode {bb['ymode']} uvmode {bb['uvmode']}: "
                                      f"rtl y/uv {rtl_fty}/{rtl_ftuv} model {m_fty}/{m_ftuv}")
        if int(dut.unsupported.value):
            raise AssertionError(f"{tag}: RTL flagged unsupported syntax")
        if idle > int(os.environ.get("TD_IDLE_LIMIT", "2000000")):   # a 128x128 compound scaled 4:4:4 block predicts for ~500k cycles (test20017 frame 35)
            # What stands where, read by name: a signal that no longer exists prints as '?'. (Until 2026-11-26 this was
            # one f-string of fixed paths; the tile engines moved the syntax decoder, the report raised AttributeError
            # and a hang read as a test error with no state.)
            def rd(path):
                h = dut
                try:
                    for part in path.split("."):
                        if "[" in part:
                            name, idx = part[:-1].split("[")
                            h = getattr(h, name)[int(idx)]
                        else:
                            h = getattr(h, part)
                    return str(int(h.value))
                except Exception:
                    return "?"
            ts0 = "u_ts.g_e[0].u_ts" if hasattr(dut.u_ts, "g_e") else "u_ts"
            names = [("ts st", f"{ts0}.st"), ("blk st", f"{ts0}.u_blk.st"), ("rs", "u_rc.rs"), ("bst", "u_rc.bst"), ("blk_ready0", "u_rc.blk_ready_q[0]"),
                     ("blk_ready1", "u_rc.blk_ready_q[1]"), ("tx_done", "tx_done"), ("ev_valid", "u_rc.ev_valid"), ("ev_kind", "u_rc.ev_kind"), ("nb_valid", "u_rc.nb_valid"),
                     ("ip_busy", "u_rc.u_ip.busy"), ("itx_busy", "u_rc.u_itx.busy"), ("cfl_busy", "u_rc.u_cfl.busy")]
            if hasattr(dut.u_rc, "g_inter"):
                g = "u_rc.g_inter"
                names += [("rf_req_valid", "u_rc.rf_req_valid"), ("rf_req_ready", "u_rc.rf_req_ready"), ("pq_n", "u_rc.pq_n"), ("pq_pl head", "u_rc.pq_pl[0]"), ("run_go", "u_rc.run_go"),
                          ("qh_ready", "u_rc.qh_ready"), ("mc_h_ready", "u_rc.mc_h_ready"), ("run_v", "u_rc.run_v"), ("rec_held", "u_rc.rec_held"), ("out_drained", "u_rc.out_drained"),
                          ("mc hst", f"{g}.u_mc.hst"), ("mc vst", f"{g}.u_mc.vst"), ("mc pend", f"{g}.u_mc.pend"), ("mc busy", f"{g}.u_mc.busy"), ("rf ast", f"{g}.u_rf.ast"),
                          ("mc_sw", "u_rc.mc_sw"), ("mc_sh", "u_rc.mc_sh"), ("mc_pl", "u_rc.mc_pl"), ("rf_w", "u_rc.rf_w"), ("rf_h", "u_rc.rf_h"), ("rf_x0", "u_rc.rf_x0"), ("rf_y0", "u_rc.rf_y0"),
                          ("rf arvalid", "m_rf_axi_arvalid"), ("rf arready", "m_rf_axi_arready"), ("rf rvalid", "m_rf_axi_rvalid"),
                          # the chroma lane (rtl/mc_lane.sv), when the build has one
                          ("lb_req_valid", "u_rc.lb_req_valid"), ("lb sq_n", f"{g}.u_lb.sq_n"), ("lb pq_n", f"{g}.u_lb.pq_n"), ("lb hst", f"{g}.u_lb.u_mc.hst"), ("lb vst", f"{g}.u_lb.u_mc.vst"),
                          ("lb pend", f"{g}.u_lb.u_mc.pend"), ("lb_v_hold", "u_rc.lb_v_hold"), ("lb_v_active", "u_rc.lb_v_active"), ("ach_head", "u_rc.ach_head"), ("ach_n", "u_rc.ach_n"),
                          ("tx_quiet", "u_rc.tx_quiet")]
            state = " ".join(f"{n}={rd(p_)}" for n, p_ in names)
            raise AssertionError(f"{tag}: hang after {blocks} blocks / {txb} tx blocks (model {len(dec.recon_events) + len(dec.pred_events)} events); {state}")
        if int(dut.tile_done.value):
            break
    stats["tiles"] += 1
    stats["blocks"] += blocks
    stats["txblocks"] += txb
    stats["cycles"] += cycles
    if debug:
        dut._log.info(f"{tag}: tile done, {blocks} blocks, {txb} tx blocks, {cycles} cycles")
    perf_report(dut, tag, stats, cycles)


async def pipe_start(dut, th0, n_tile_cols):
    """Start a frame: the sequencer needs the filter headers before the first row completes, and the tile-column
    count."""
    dut.lh.value = TT.pack(HR.LF_FIELDS, HR.lf_vals(th0))
    dut.ch.value = TT.pack(HR.CDEF_FIELDS, HR.cdef_vals(th0))
    dut.n_tile_cols.value = n_tile_cols
    dut.frame_start.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, "ns")
    dut.frame_start.value = 0


async def pipe_wait(dut, hdr, tag, stats):
    """After the last tile of a frame: wait for frame done (the chain's last bands)."""
    cycles = 0
    while not int(dut.frame_done_lvl.value):
        await ClockCycles(dut.clk, 64)
        cycles += 64
        assert cycles < 120_000_000, f"{tag}: frame did not finish (band {int(dut.fc_next.value)} of {int(dut.n_rows.value)} rows)"
    await Timer(1, "ns")
    stats["pipe_tail_cycles"] = stats.get("pipe_tail_cycles", 0) + cycles
    dut._log.info(f"{tag}: the filter chain finished ~{cycles} cycles after the last tile")


async def finish_frame(dut, hdr, decs, planes, tag, stats):
    """After all tiles: the model's in-loop filters (STAGE lr), and the RTL's frame done. Returns the planes to compare
    and the host port's buffer that holds the RTL's (0 = fb0, the reconstruction; 1 = fb2, the final picture)."""
    if STAGE == "lr":
        state = xf.FrameState(hdr)
        for d in decs:
            state.add(d)
        pre_chain = copy.deepcopy(planes) if fcm.ENABLED else None
        lev.dump(hdr, state, decs[0], tag)                   # TS_LF_VEC_OUT: this frame's edge-decision vectors for test_lf_edge
        lfm.LoopFilter(hdr, state, planes).apply()
        deblocked = planes
        deblocked_chain = planes; cdef_chain = None; final_chain = None
        cdef_on = hdr.enable_cdef and not hdr.CodedLossless and not hdr.allow_intrabc
        if cdef_on:
            planes = cdm.Cdef(hdr, state, planes).apply()
            cdef_chain = planes
            cdv.dump(hdr, state, deblocked, planes, tag)     # TS_CDEF_VEC_OUT: this frame for test_cdef_stream
        if hdr.use_superres:
            # 7.16: both LR inputs are upscaled (the deblocked frame, and the CDEF frame when there is one); from here
            # on the pictures are UpscaledWidth wide (compare_frame and the reference store follow)
            deblocked = srm.upscale(hdr, deblocked)
            planes = srm.upscale(hdr, planes) if cdef_on else deblocked
        if any(t != 0 for t in hdr.FrameRestorationType[:hdr.NumPlanes]):
            # CDEF off: CdefFrame == deblocked frame
            planes_cdef = planes if cdef_on else [[row[:] for row in p] for p in planes]
            planes = lrm.LoopRestoration(hdr, state, deblocked, planes_cdef).apply()
            final_chain = planes
        if fcm.ENABLED:                                      # the streaming chain's models against the pictures above
            fcm.check_frame(hdr, state, pre_chain, deblocked_chain, cdef_chain, final_chain, tag)
            stats["chain_checked"] = dict(fcm.stats)
    await pipe_wait(dut, hdr, tag, stats)
    return planes, (1 if STAGE == "lr" else 0)


def dump_yuv(path, hdr, get_pixel):
    """Write the visible picture (FrameWidth x FrameHeight, planar, 8-bit or 16-bit LE) using get_pixel(plane, x, y)."""
    import struct
    with open(path, "wb") as fh:
        for plane in range(hdr.NumPlanes):
            sx = hdr.subsampling_x if plane else 0
            sy = hdr.subsampling_y if plane else 0
            W = (hdr.FrameWidth + sx) >> sx
            H = (hdr.FrameHeight + sy) >> sy
            for y in range(H):
                row = [get_pixel(plane, x, y) for x in range(W)]
                fh.write(bytes(row) if hdr.BitDepth == 8 else struct.pack("<%dH" % W, *row))


def ref_frame(path, hdr, fi, offset=None):
    """Frame fi of a dav1d raw-yuv output (planar, visible size, 8-bit bytes or 16-bit LE) as plane arrays.
    offset: byte offset of this frame (frames may differ in size); defaults to fi * this frame's size."""
    import struct
    sizes = []
    for plane in range(hdr.NumPlanes):
        sx = hdr.subsampling_x if plane else 0
        sy = hdr.subsampling_y if plane else 0
        sizes.append(((hdr.UpscaledWidth + sx) >> sx, (hdr.FrameHeight + sy) >> sy))
    bps = 1 if hdr.BitDepth == 8 else 2
    frame_bytes = sum(w * h for w, h in sizes) * bps
    with open(path, "rb") as fh:
        fh.seek(frame_bytes * fi if offset is None else offset)
        data = fh.read(frame_bytes)
    assert len(data) == frame_bytes, f"{path}: frame {fi} missing (file too short)"
    planes = []
    pos = 0
    for (w, h) in sizes:
        n = w * h
        vals = list(data[pos:pos + n]) if bps == 1 else list(struct.unpack("<%dH" % n, data[pos:pos + n * 2]))
        pos += n * bps
        planes.append([vals[y * w:(y + 1) * w] for y in range(h)])
    return planes, sizes


async def rtl_only(dut, ivfs, stats):
    """Every stream is attempted; failures are collected and reported at the end (one bad stream must not hide
    the others' results in a conformance batch)."""
    failures = []
    for path in ivfs:
        # every stream starts from reset (a real decoder gets one per sequence too)
        await Timer(1, "ns")
        dut.rst.value = 1
        run_tile._perf_prev = None  # counters reset with the DUT
        await ClockCycles(dut.clk, 4)
        dut.rst.value = 0
        await RisingEdge(dut.clk)
        try:
            await rtl_only_stream(dut, path, stats)
        except AssertionError as e:
            failures.append(str(e)[:300])
            stats["failed"] = stats.get("failed", 0) + 1
            dut._log.error(f"FAIL {Path(path).name}: {str(e)[:300]}")
            # the assertion may fire in the ReadOnly phase: move to a writable phase before touching signals;
            # the per-stream reset at the top of the loop cleans the decoder up
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
            if _feed_task[0] is not None and not _feed_task[0].done():
                _feed_task[0].cancel()
            dut.in_valid.value = 0
    dut._log.info(f"streams: {len(ivfs)}, failed: {len(failures)}")
    assert not failures, f"{len(failures)} / {len(ivfs)} streams failed: " + " | ".join(failures)


async def rtl_only_stream(dut, path, stats):
    import obu_parser as op
    import tile_model as tm
    ref_dir = os.environ.get("TS_REF_DIR", str(HERE.parent / "refout"))
    if True:
        d = op.Decoder()
        with open(path, "rb") as fh:
            raw = fh.read()
        if path.endswith(".obu"):
            d.feed_annexb(raw)                 # Argon conformance streams (Annex B)
        else:
            d.feed_ivf(raw)
        ref_path = os.path.join(ref_dir, Path(path).stem + ".yuv")
        # Argon layout: <set>/streams/<name>.obu with <set>/md5_ref/<name>.md5 (and md5_no_film_grain); no yuv
        md5_ref = None
        if not os.path.exists(ref_path):
            import hashlib
            setdir = Path(path).resolve().parent.parent
            for sub in ("md5_no_film_grain", "md5_ref"):
                mf = setdir / sub / (Path(path).stem + ".md5")
                if mf.exists():
                    md5_ref = mf.read_text().split()[0]
                    break
            assert md5_ref, f"{path}: no reference yuv ({ref_path}) and no md5 file"
            md5 = hashlib.md5()
        # dav1d writes one picture per shown frame: hidden frames appear only when a later show_existing_frame
        # shows them (7.18 / 7.21), so map decoded frames to output pictures and their byte offsets (sizes vary)
        shown = d.shown_frames()
        pic_offset = []
        off = 0
        for k in shown:
            h_k = d.tiles[d.frames[k][0]][0]
            pic_offset.append(off)
            off += sum(((h_k.UpscaledWidth + (h_k.subsampling_x if p_ else 0)) >> (h_k.subsampling_x if p_ else 0)) *
                       ((h_k.FrameHeight + (h_k.subsampling_y if p_ else 0)) >> (h_k.subsampling_y if p_ else 0))
                       for p_ in range(h_k.NumPlanes)) * (1 if h_k.BitDepth == 8 else 2)
        pictures = {}                                      # decoded frame -> read-back planes (md5 mode)
        # TS_FRAMES (a frame range, tools/nightly.sh runsh "stream@a-b"): without a model the frames before the range are
        # not decoded at all, so the range may only hold frames that need nothing from an earlier frame (intra frames:
        # primary_ref_frame NONE, no references), each compared with dav1d's own picture (the md5 covers the whole stream)
        frames_sel = {int(x) for x in os.environ.get("TS_FRAMES", "").split(",") if x}
        assert not (frames_sel and md5_ref is not None), f"{Path(path).name}: TS_FRAMES needs dav1d's pictures ({ref_path}), not the stream's md5"
        for fi, tile_idx in enumerate(d.frames):
            if frames_sel and fi > max(frames_sel):
                dut._log.info(f"{Path(path).name}: frames after {max(frames_sel)} not run (TS_FRAMES)")
                break
            if frames_sel and fi not in frames_sel:
                continue
            assert not frames_sel or d.tiles[tile_idx[0]][0].FrameIsIntra, \
                f"{Path(path).name} frame {fi}: an inter frame in a model-free frame range (TS_FRAMES): it would reference frames the RTL never decoded"
            hdr0 = None
            await pipe_start(dut, d.tiles[tile_idx[0]][0], len({d.tiles[ti][0].MiColStart for ti in tile_idx}))
            for ti in tile_idx:
                th, data = d.tiles[ti]
                dec = tm.TileDecoder(th, data, None)          # header helper only (get_qindex); nothing is decoded
                dec.recon_events = []
                dec.pred_events = []
                hdr0 = th
                await run_tile(dut, th, dec, data, f"{Path(path).name} frame {fi} tile ({th.MiColStart},{th.MiRowStart})", stats, False, fi)
                await ClockCycles(dut.clk, 4)
            hdr = hdr0
            tag = f"{Path(path).name} frame {fi}"
            await pipe_wait(dut, hdr, tag, stats)         # the chain has been running behind the tiles
            dut.h_buf.value = 1                           # fb2: the final picture
            await Timer(1, "ns")
            outs = [o for o, k in enumerate(shown) if k == fi]
            sizes = [(((hdr.UpscaledWidth + (hdr.subsampling_x if p_ else 0)) >> (hdr.subsampling_x if p_ else 0)),
                      ((hdr.FrameHeight + (hdr.subsampling_y if p_ else 0)) >> (hdr.subsampling_y if p_ else 0))) for p_ in range(hdr.NumPlanes)]
            if md5_ref is None and outs:
                ref, _ = ref_frame(ref_path, hdr, fi, pic_offset[outs[0]])
            else:
                ref = None
            import struct
            planes_rb = []
            for plane in range(hdr.NumPlanes):
                W, H = sizes[plane]
                bad = []
                rows = []
                for y in range(H):
                    row = []
                    # four samples a read: h_rdata4 is the aligned group of h_x (x & ~3 .. +3, lane 0 lowest), from the
                    # same memory, registered like h_rdata with the same two-cycle latency (frame_mem.sv). One sample a
                    # read was 2 clocks a sample: 37 % of test5297's simulated time (WF-18, 2026-11-27)
                    for x in range(0, W, 4):
                        dut.h_plane.value = plane
                        dut.h_x.value = x
                        dut.h_y.value = y
                        await RisingEdge(dut.clk)
                        await RisingEdge(dut.clk)   # two-cycle frame-memory read (2026-10-31)
                        await ReadOnly()
                        g = int(dut.h_rdata4.value)
                        for l in range(min(4, W - x)):
                            v = (g >> (12 * l)) & 0xFFF
                            row.append(v)
                            if ref is not None and v != ref[plane][y][x + l]:
                                bad.append((y, x + l, v, ref[plane][y][x + l]))
                        await Timer(1, "ns")
                    rows.append(bytes(row) if hdr.BitDepth == 8 else struct.pack("<%dH" % W, *row))
                planes_rb.append(rows)
                stats["pixels"] += W * H
                if not bad and os.environ.get("TS_DUMP") and plane == hdr.NumPlanes - 1:
                    # TS_DUMP with an identical frame: keep the RTL's output picture (planar, dav1d's layout)
                    # so tools/demo.sh can show it next to dav1d's
                    ddir = os.environ["TS_DUMP"]
                    os.makedirs(ddir, exist_ok=True)
                    with open(os.path.join(ddir, f"{Path(path).name}_frame_{fi}.rtl.yuv"), "wb") as dfh:   # name tools/cmp_dump_refout.py expects
                        for rows_ in planes_rb:
                            for row_ in rows_:
                                dfh.write(row_)
                if bad and os.environ.get("TS_DUMP"):
                    # both frame buffers (fb0 the reconstruction, fb2 the final picture) for comparison with
                    # tools/model_stages.py
                    ddir = os.environ["TS_DUMP"]
                    os.makedirs(ddir, exist_ok=True)
                    for fb, hb in ((0, 0), (2, 1)):
                        dut.h_buf.value = hb
                        await Timer(1, "ns")
                        with open(os.path.join(ddir, f"{Path(path).stem}_frame{fi}_fb{fb}.yuv"), "wb") as dfh:
                            for p_ in range(hdr.NumPlanes):
                                Wp, Hp = sizes[p_]
                                for yy in range(Hp):
                                    rowv = []
                                    for xx in range(Wp):
                                        dut.h_plane.value = p_
                                        dut.h_x.value = xx
                                        dut.h_y.value = yy
                                        await RisingEdge(dut.clk)
                                        await RisingEdge(dut.clk)   # two-cycle frame-memory read (2026-10-31)
                                        await ReadOnly()
                                        rowv.append(int(dut.h_rdata.value))
                                        await Timer(1, "ns")
                                    dfh.write(bytes(rowv) if hdr.BitDepth == 8 else struct.pack("<%dH" % Wp, *rowv))
                    dut.h_buf.value = 1
                    dut._log.info(f"{tag}: frame buffers dumped to {ddir}")
                assert not bad, f"{tag} plane {plane}: {len(bad)} / {W * H} pixels differ from dav1d (y, x, rtl, dav1d), first {bad[:10]}"
            stats["frames"] += 1
            if md5_ref is not None:
                pictures[fi] = planes_rb
            shown_txt = f"shown as picture(s) {outs}" if outs else "hidden (never shown)"
            if md5_ref is None and outs:
                dut._log.info(f"{tag}: identical to dav1d ({hdr.FrameWidth}x{hdr.FrameHeight} bd{hdr.BitDepth}, {shown_txt})")
            elif md5_ref is None:
                dut._log.info(f"{tag}: decoded ({hdr.FrameWidth}x{hdr.FrameHeight} bd{hdr.BitDepth}), {shown_txt}: nothing to compare")
            else:
                dut._log.info(f"{tag}: decoded ({hdr.FrameWidth}x{hdr.FrameHeight} bd{hdr.BitDepth}); md5 pending")
        if md5_ref is not None:
            for k in shown:
                for rows in pictures[k]:
                    for row in rows:
                        md5.update(row)
            got = md5.hexdigest()
            assert got == md5_ref, f"{Path(path).name}: md5 {got} != reference {md5_ref}"
            stats["md5_ok"] = stats.get("md5_ok", 0) + 1
            dut._log.info(f"{Path(path).name}: all {len(d.frames)} frames, md5 == reference")


async def compare_frame(dut, hdr, planes, tag, stats, decs_events=(), blocks_all=()):
    await Timer(1, "ns")
    dump_dir = os.environ.get("TS_DUMP")
    rtl_planes = []
    for plane in range(hdr.NumPlanes):
        sx = hdr.subsampling_x if plane else 0
        sy = hdr.subsampling_y if plane else 0
        W = (hdr.MiCols * 4) >> sx
        H = (hdr.MiRows * 4) >> sy
        if STAGE == "lr":
            # the output picture: UpscaledWidth x FrameHeight (finish_frame upscaled super-res frames). CDEF and loop
            # restoration define nothing beyond the frame, so the MI-area margin columns are not compared here
            W = (hdr.UpscaledWidth + sx) >> sx
            H = (hdr.FrameHeight + sy) >> sy
        bad = []
        got = [[0] * W for _ in range(H)]
        for y in range(H):
            for x in range(W):
                dut.h_plane.value = plane
                dut.h_x.value = x
                dut.h_y.value = y
                await RisingEdge(dut.clk)
                await RisingEdge(dut.clk)   # two-cycle frame-memory read (2026-10-31)
                await ReadOnly()
                v = int(dut.h_rdata.value)
                got[y][x] = v
                if v != planes[plane][y][x]:
                    bad.append((y, x, v, planes[plane][y][x]))
                await Timer(1, "ns")
        rtl_planes.append(got)
        if dump_dir and bad:
            # a mismatching plane: dump what exists so far (this plane and the ones before it) before the assert
            os.makedirs(dump_dir, exist_ok=True)
            base = tag.replace(" ", "_").replace("/", "_") + f".plane{plane}_mismatch"
            with open(os.path.join(dump_dir, f"{base}.txt"), "w") as fh:
                fh.write(f"{hdr.FrameWidth} {hdr.FrameHeight} {hdr.BitDepth} {hdr.subsampling_x} {hdr.subsampling_y} {plane + 1}\n")
            import struct as _st
            fmt = "<H" if hdr.BitDepth > 8 else "<B"
            for name, src in (("rtl", rtl_planes), ("model", planes)):
                with open(os.path.join(dump_dir, f"{base}.{name}.yuv"), "wb") as fh:
                    for p in range(plane + 1):
                        pw = (hdr.FrameWidth + (hdr.subsampling_x if p else 0)) >> (hdr.subsampling_x if p else 0)
                        ph_ = (hdr.FrameHeight + (hdr.subsampling_y if p else 0)) >> (hdr.subsampling_y if p else 0)
                        for y in range(ph_):
                            fh.write(_st.pack(f"<{pw}{'H' if hdr.BitDepth > 8 else 'B'}", *src[p][y][:pw]))
        if dump_dir and plane == hdr.NumPlanes - 1:
            os.makedirs(dump_dir, exist_ok=True)
            base = tag.replace(" ", "_").replace("/", "_")
            dump_yuv(os.path.join(dump_dir, f"{base}.rtl.yuv"), hdr, lambda p, x, y: rtl_planes[p][y][x])
            dump_yuv(os.path.join(dump_dir, f"{base}.model.yuv"), hdr, lambda p, x, y: planes[p][y][x])
            with open(os.path.join(dump_dir, f"{base}.txt"), "w") as fh:
                fh.write(f"{hdr.FrameWidth} {hdr.FrameHeight} {hdr.BitDepth} {hdr.subsampling_x} {hdr.subsampling_y} {hdr.NumPlanes}\n")
        stats["pixels"] += W * H
        if bad:
            # locate the first mismatches in the model's per-block events: prediction value vs final value
            for (y, x, v, mv) in bad[:4]:
                for blk in blocks_all:
                    bw = TT.T.Block_Width[blk["size"]] >> sx
                    bh = TT.T.Block_Height[blk["size"]] >> sy
                    bx = (blk["c"] * 4) >> sx
                    by = (blk["r"] * 4) >> sy
                    if bx <= x < bx + bw and by <= y < by + bh:
                        dut._log.info(f"  ({y},{x}) block r={blk['r']} c={blk['c']} size={blk['size']} skip={blk['skip']} ymode={blk['ymode']} uvmode={blk['uvmode']} "
                                      f"pal={blk['pal']} cfl={blk['cfl']} fi={blk['fi']} tx={blk['tx']} seg={blk['seg']} qidx={blk.get('qidx')}")
                        if os.environ.get("TD_DEBUG"):
                            dut._log.info(f"     block record {blk}")
                        if blk["pal"][plane > 0]:
                            cm = blk["cmap_y"] if plane == 0 else blk["cmap_uv"]
                            cols = blk["col_y"] if plane == 0 else (blk["col_u"] if plane == 1 else blk["col_v"])
                            dut._log.info(f"     model colours {cols}; map row {y - by}: {cm[y - by][:16]}; rtl colours {rtl_pal.get((blk['r'], blk['c']))}")
                for ev in decs_events:
                    kind, pl, x4, y4, w, h, pix = ev
                    if pl == plane and x4 * 4 <= x < x4 * 4 + w and y4 * 4 <= y < y4 * 4 + h:
                        dut._log.info(f"  ({y},{x}) rtl {v} model {mv}: in {kind} event block at ({y4 * 4},{x4 * 4}) {w}x{h}, value {pix[(y - y4 * 4) * w + (x - x4 * 4)]}")
        assert not bad, f"{tag} plane {plane}: {len(bad)} / {W * H} pixel mismatches (y, x, rtl, model), first {bad[:10]}"


@cocotb.test()
async def dec_vs_model(dut):
    seeds_env = os.environ.get("TS_SEEDS", "1,2,3")
    seeds = [int(x) for x in seeds_env.split(",") if x] if "," in seeds_env else list(range(1, int(seeds_env) + 1))
    W = int(os.environ.get("TS_W", "128"))
    H = int(os.environ.get("TS_H", "96"))
    debug = bool(os.environ.get("TD_DEBUG"))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    if hasattr(dut, "clk2x"):                                # FRAME_URAM: the double-pumped frame memory's 2x clock
        cocotb.start_soon(Clock(dut.clk2x, 5, unit="ns").start())
        async def phase_gen():                               # 1 at the mid-cycle clk2x edge, 0 at the clk-aligned one
            while True:
                await RisingEdge(dut.clk)
                await Timer(2.5, "ns")
                dut.phase.value = 1
                await Timer(5, "ns")
                dut.phase.value = 0
        dut.phase.value = 0
        cocotb.start_soon(phase_gen())
    for s in ("in_valid", "in_eos", "def_we", "tile_start", "hdr", "rh", "lh", "ch", "frame_start", "n_tile_cols", "h_buf", "fl_re", "h_plane", "h_x", "h_y"):
        getattr(dut, s).value = 0
    dut.rst.value = 1
    run_tile._perf_prev = None  # counters reset with the DUT
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)
    stats = dict(frames=0, tiles=0, blocks=0, txblocks=0, pixels=0, cycles=0, stage=STAGE)
    ivfs = [p for p in os.environ.get("TS_IVF", "").split(",") if p]
    if ivfs and os.environ.get("TS_NOMODEL"):
        # model-free: the RTL runs every stage on its own and the output picture is compared with dav1d's decoded
        # frames (refout/<stream>.yuv, or TS_REF_DIR), so this scales to the conformance sets
        await rtl_only(dut, ivfs, stats)
        dut._log.info(f"OK: {stats}")
        return
    if ivfs:
        # real streams (aomenc / dav1d-verified corpus): every frame, every tile
        import obu_parser as op
        for path in ivfs:
            d = op.Decoder()
            with open(path, "rb") as fh:
                raw = fh.read()
            if path.endswith(".obu"):
                d.feed_annexb(raw)
            else:
                if path.endswith(".obu"):
                    d.feed_annexb(raw)
                else:
                    d.feed_ivf(raw)
            frames_sel = {int(x) for x in os.environ.get("TS_FRAMES", "").split(",") if x}   # decoded-frame indices to run (default all)
            for fi, tile_idx in enumerate(d.frames):
                if frames_sel and fi not in frames_sel:
                    continue
                frame = {}
                events = []
                blocks_all = []
                hdr0 = None
                decs = []
                await pipe_start(dut, d.tiles[tile_idx[0]][0], len({d.tiles[ti][0].MiColStart for ti in tile_idx}))
                for ti in tile_idx:
                    th, data = d.tiles[ti]
                    tag = f"{Path(path).name} frame {fi} tile ({th.MiColStart},{th.MiRowStart})"
                    dec = RecFrame(th, data, frame)
                    dec.decode_tile()
                    decs.append(dec)
                    hdr0 = th
                    events.extend(dec.pred_events)
                    events.extend(dec.recon_events)
                    blocks_all.extend(dec.blocks)
                    await run_tile(dut, th, dec, data, tag, stats, debug, fi)
                    await ClockCycles(dut.clk, 4)
                planes_cmp, buf = await finish_frame(dut, hdr0, decs, frame["planes"], f"{Path(path).name} frame {fi}", stats)
                dut.h_buf.value = buf
                await compare_frame(dut, hdr0, planes_cmp, f"{Path(path).name} frame {fi}", stats, events, blocks_all)
                stats["frames"] += 1
                if stats.get("tx_hist"):
                    names_sz = ["4x4","8x8","16x16","32x32","64x64","4x8","8x4","8x16","16x8","16x32","32x16","32x64","64x32","4x16","16x4","8x32","32x8","16x64","64x16"]
                    names_ty = ["DCT_DCT","ADST_DCT","DCT_ADST","ADST_ADST","FLIPADST_DCT","DCT_FLIPADST","FLIPADST_FLIPADST","ADST_FLIPADST","FLIPADST_ADST","IDTX","V_DCT","H_DCT","V_ADST","H_ADST","V_FLIPADST","H_FLIPADST"]
                    h = stats.pop("tx_hist")
                    top = sorted(h.items(), key=lambda kv: -kv[1])[:16]
                    dut._log.info(f"{Path(path).name} frame {fi}: tx blocks {sum(h.values())} by (chroma, size, type, no-residual): " +
                                  ", ".join(f"{'uv' if c else 'y'} {names_sz[sz]} {names_ty[ty]}{' skip' if sk else ''} {n}" for (c, sz, ty, sk), n in top))
                dut._log.info(f"{Path(path).name} frame {fi}: identical ({len(tile_idx)} tiles, {hdr0.MiCols * 4}x{hdr0.MiRows * 4} MI area, bd{hdr0.BitDepth})")
        dut._log.info(f"OK: {stats}")
        return
    for seed in seeds:
        fmt = os.environ.get("TS_FMT") or random.Random(seed * 7).choice(["420", "444", "mono", "422"])
        d, args = TT.gen(seed, W, H, fmt)
        frame = {}
        hdr0 = None
        events = []
        blocks_all = []
        decs = []
        await pipe_start(dut, d.tiles[0][0], len({th_.MiColStart for th_, _ in d.tiles}))
        for ti, (th, data) in enumerate(d.tiles):
            tag = f"seed {seed} {fmt} bd{args['bd']} tile {ti} ({th.MiColStart},{th.MiRowStart})"
            dec = RecFrame(th, data, frame)
            dec.decode_tile()
            decs.append(dec)
            hdr0 = th
            events.extend(dec.pred_events)
            events.extend(dec.recon_events)
            blocks_all.extend(dec.blocks)
            await run_tile(dut, th, dec, data, tag, stats, debug)
            await ClockCycles(dut.clk, 4)
        if debug:
            for blk in blocks_all:
                if blk["pal"] != (0, 0):
                    dut._log.info(f"PAL block r={blk['r']} c={blk['c']} size={blk['size']} model Y {blk['col_y']} U {blk['col_u']} | rtl {rtl_pal.get((blk['r'], blk['c']))}")
        planes_cmp, buf = await finish_frame(dut, hdr0, decs, frame["planes"], f"seed {seed} {fmt} bd{args['bd']}", stats)
        dut.h_buf.value = buf
        await compare_frame(dut, hdr0, planes_cmp, f"seed {seed} {fmt} bd{args['bd']}", stats, events, blocks_all)
        stats["frames"] += 1
        dut._log.info(f"seed {seed} {fmt} bd{args['bd']} {W}x{H}: frame identical ({len(d.tiles)} tiles)")
    dut._log.info(f"OK: {stats}")
