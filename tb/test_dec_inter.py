"""Inter streams through the whole decoder (dec_top) against the model, frame by frame (stage 2a).

The frame sequence follows tb/seq_model.py (inherited CDFs, segmentation map, motion field: loaded into the DUT's
header / band ports as the host will program them). The reference pictures are the model's own reconstructed
frames (STAGE deep: TS_STAGE=recon compares and references the pre-filter pictures, upscaled when super-res so the reference geometry is the stream's, lr the final ones): they are
written into the AXI memory model that ref_fetch reads, at one base per (slot, plane), and the slot table
registers point the RTL at them. So a motion compensation bug cannot hide in a filter bug and vice versa.
Env: TS_IVF=a.obu,b.obu (required), TS_STAGE (recon | lr), TS_FRAMES, TD_DEBUG.
"""
import os
from pathlib import Path
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge, Timer

import test_dec_top as TD
import test_tile_syntax as TT
import seq_model as sm
import superres_model as srm
import cdf_map as M
import obu_parser as op
from axi_mem import AxiMem, ReadRate

SLOT_BASE = 1 << 32                 # slot s, plane p at SLOT_BASE + s * SLOT_STRIDE + p * PLANE_STRIDE (40-bit addresses)
# A plane must fit its window: the largest picture a build stores is (1 << FBX) x (1 << FBY) samples of 2 bytes, 512 MB
# at fb14x14. With 16 MB planes (until 2026-10-22) an 8192 x 1088 10-bit luma plane (17 MB; test10505's super-res
# reference) ran into its own chroma plane, so the RTL read chroma for luma rows 1024 and up: 18% of the frame wrong.
PLANE_STRIDE = 0x2000_0000
SLOT_STRIDE = 3 * PLANE_STRIDE
assert 8 * SLOT_STRIDE + SLOT_BASE < (1 << 40)


def ref_planes_of(hdr, planes):
    """The picture a frame leaves in the reference store. Below the lr stage a super-res frame's pictures are still
    FrameWidth wide, but the stream's headers (RefUpscaledWidth, so is_scaled in the model, ref_scaled in the RTL and
    the warped-motion syntax that depends on it) describe UpscaledWidth-wide references: upscale the stage's picture
    (7.16) so the geometry both sides see matches the stream. (test11 frame 7: 989-wide frame, 719-wide pre-upscale
    references under affine global motion; the RTL took the unscaled path, the model the scaled one, both 'right'.)"""
    if TD.STAGE == "lr" or not hdr.use_superres:          # at lr finish_frame already upscaled the picture (7.16)
        return planes
    return srm.upscale(hdr, planes)


PK10 = int(os.environ.get("PK10", "0"))      # the build reads packed 10-bit references (ref_fetch PK10, docs/packed-ref.md)
PK_SAMPLES = 51                              # 10-bit samples a 64-byte beat of a packed picture


def packed(hdr):
    """This picture is stored packed: a PK10 build and 10 bits a sample (8-bit pictures stay bytes, 12-bit ones 16-bit)."""
    return bool(PK10) and hdr.BitDepth == 10


def pack_row(row):
    """A picture row as packed beats: sample k of a beat at bits [10 k +: 10] of its 64 bytes (little-endian), 51 a
    beat, the last beat's missing samples zero."""
    out = bytearray()
    for i in range(0, len(row), PK_SAMPLES):
        v = 0
        for k, s in enumerate(row[i:i + PK_SAMPLES]):
            v |= int(s) << (10 * k)
        out += v.to_bytes(64, "little")
    return bytes(out)


def plane_geometry(hdr, planes):
    """(width, height, stride bytes) per plane of a stored picture, in the DMA flush layout (packed pictures: whole
    beats of 51 samples a row)."""
    bps = 2 if hdr.BitDepth > 8 else 1
    out = []
    for p in range(hdr.NumPlanes):
        w, h = len(planes[p][0]), len(planes[p])
        out.append((w, h, -(-w // PK_SAMPLES) * 64 if packed(hdr) else ((w * bps + 7) // 8) * 8))
    return out


def load_slot(mem, hdr, slot, planes):
    """Write a reference picture into the AXI memory at its slot's bases."""
    bps = 2 if hdr.BitDepth > 8 else 1
    for p, (w, h, stride) in enumerate(plane_geometry(hdr, planes)):
        base = SLOT_BASE + slot * SLOT_STRIDE + p * PLANE_STRIDE
        assert h * stride <= PLANE_STRIDE, f"slot {slot} plane {p}: {w}x{h} ({h * stride} bytes) overruns its {PLANE_STRIDE}-byte window"
        for y in range(h):
            row = planes[p][y]
            if packed(hdr):
                data = pack_row(row)
            elif bps == 1:
                data = bytes(row)
            else:
                data = b"".join(v.to_bytes(2, "little") for v in row)
            mem.load(base + y * stride, data)


async def mc_trace(dut, rc):
    """TD_MCTRACE: every motion-compensation launch of the reconstruction (rc = the recon_top instance)."""
    # every motion-compensation run the reconstruction launches: the strip's geometry and reference position
    while True:
        await RisingEdge(dut.clk)
        if int(rc.mc_start.value):
            bb = TT.unpack(TT.BLK_FIELDS, int(rc.b.value))
            dut._log.info(f"MC pl{int(rc.mc_pl.value)} l{int(rc.mc_l.value)} at ({int(rc.mc_px.value)},{int(rc.mc_py.value)}) "
                          f"{int(rc.mc_sw.value)}x{int(rc.mc_sh.value)} mode {int(rc.mc_mode.value)} warp {int(rc.mc_warp.value)} "
                          f"ref x0 {int(rc.rf_x0.value.signed_integer)} y0 {int(rc.rf_y0.value.signed_integer)} "
                          f"w {int(rc.rf_w.value)} h {int(rc.rf_h.value)} steps {int(rc.sc_xs.value)},{int(rc.sc_ys.value)} "
                          f"frac {int(rc.mc_xf0.value)},{int(rc.mc_yf0.value)} unit ({int(rc.mc_ux.value)},{int(rc.mc_uy.value)}) "
                          f"{int(rc.mc_uw.value)}x{int(rc.mc_uh.value)} strips {int(rc.mc_nsc.value)}x{int(rc.mc_nsr.value)} "
                          f"blk r{bb['r']} c{bb['c']} bs{bb['bsize']} mm{bb['motion_mode']} "
                          f"ob {int(rc.ob_active.value)}/{int(rc.ob_pass.value)}/{int(rc.ob_k.value)} comp {int(rc.mc_comp.value)} "
                          f"cmv {int(rc.mc_cmv.value)} uw_warp {int(rc.unit_warp.value)} "
                          f"blkmv ({TT.to_signed(bb['mv_row'], 18)},{TT.to_signed(bb['mv_col'], 18)}) ref {bb['ref0']}/{bb['ref1']} "
                          f"umv0 ({int(rc.u_mv0r.value.signed_integer)},{int(rc.u_mv0c.value.signed_integer)}) umv1 ({int(rc.u_mv1r.value.signed_integer)},{int(rc.u_mv1c.value.signed_integer)}) "
                          f"uref {int(rc.u_ref0.value)}/{int(rc.u_ref1.value)} wt {int(rc.mc_wt0.value)},{int(rc.mc_wt1.value)}")



MC_TL = ("bst rs pq_n rf_req_valid ast wr_busy rows_alloc rows_ready buf_busy hst vst pend alive f_stall f_empty run_v rec_held "
         "out_drained mc_start rf_done mc_done blk_take ev_valid ev_kind nb_valid ready0 ready1 q_count tx_inflight tx_done tx_ack blk_info").split()
# the chroma lane (rtl/mc_lane.sv), when the build has one: its request, strip FIFO, run queue, filter sides, hold and pulses
MC_TL_LB = "tx_quiet lb_req_valid lb_sq_n lb_pq_n lb_hst lb_vst lb_pend lb_v_hold lb_v_active lb_start lb_done".split()


async def mc_timeline(dut, rc, path):
    """TD_MCTL=<file>: the motion-compensation pipeline clock by clock, run-length coded: a line '<cycle> <values>'
    (columns MC_TL, first line) whenever any of them changes. recon_top's block and transform FSMs and run queue, the
    fetch engine's address side, ring and writer, the filter's two sides and output FIFO, the hand-over pulses, and
    engine 0's event queue (what reconstruction is offered, whether a next block record can be taken, what the syntax
    decoder pushes).
    tools/mc_timeline.py reads it: what each strip's fetch, write, horizontal and vertical pass waited for
    (2026-11-21: totals said 'ring full half the frame', a four times deeper ring changed nothing)."""
    rf, mc = rc.g_inter.u_rf, rc.g_inter.u_mc
    q = (dut.u_dec if hasattr(dut, "u_dec") else dut).u_ts.g_e[0].u_q     # dec_host (the card form) wraps dec_top
    sig = [rc.bst, rc.rs, rc.pq_n, rc.rf_req_valid, rf.ast, rf.wr_busy, rf.rows_alloc, rf.rows_ready, rc.g_inter.mc_buf_busy, mc.hst, mc.vst, mc.pend,
           mc.alive, mc.f_stall, mc.f_empty, rc.run_v, rc.rec_held, rc.out_drained, rc.mc_start, rc.rf_done, rc.mc_done, rc.blk_take,
           rc.ev_valid, rc.ev_kind, rc.nb_valid, rc.blk_ready_q[0], rc.blk_ready_q[1], q.count, q.tx_inflight, q.tx_done, q.tx_ack, q.blk_info]
    cols = list(MC_TL)
    if hasattr(rc.g_inter, "u_lb"):
        lb = rc.g_inter.u_lb
        sig += [rc.tx_quiet, rc.lb_req_valid, lb.sq_n, lb.pq_n, lb.u_mc.hst, lb.u_mc.vst, lb.u_mc.pend, rc.lb_v_hold, rc.lb_v_active, rc.lb_start, rc.lb_done]
        cols += MC_TL_LB
    prev, n = None, 0
    with open(path, "w") as f:
        f.write("cycle " + " ".join(cols) + "\n")
        while True:
            await RisingEdge(dut.clk)
            cur = tuple(int(x.value) for x in sig)
            if cur != prev:
                f.write(f"{n} " + " ".join(map(str, cur)) + "\n")
                prev = cur
            n += 1
            if n & 0xFFFF == 0:
                f.flush()


async def ar_trace(dut):
    """TD_ARTRACE: every AXI read address handshake of the decoder (address, beats), to compare the reference reads of two harnesses."""
    while True:
        await RisingEdge(dut.clk)
        if int(dut.m_rf_axi_arvalid.value) and int(dut.m_rf_axi_arready.value):
            dut._log.info(f"AR 0x{int(dut.m_rf_axi_araddr.value):x} len {int(dut.m_rf_axi_arlen.value) + 1}")


async def fb_trace(dut, rc, plane=None):
    """TD_FBTRACE[=plane]: every prediction write of the reconstruction into the frame buffer (fb4 port: plane, x, y,
    byte enables, data) plus the run starts and busy edges of the motion-compensation filter, to see which run wrote
    (or failed to write) a sample. 2026-11-07, the census-7 narrow-chroma diff."""
    busy = 0
    while True:
        await RisingEdge(dut.clk)
        b = int(rc.mc_busy.value)
        if b != busy:
            dut._log.info(f"FB busy {b} bst {int(rc.bst.value)}")
            busy = b
        if int(rc.mc_start.value):
            dut._log.info(f"FB start pl{int(rc.mc_pl.value)} at ({int(rc.mc_px.value)},{int(rc.mc_py.value)}) {int(rc.mc_sw.value)}x{int(rc.mc_sh.value)}")
        if int(rc.fb4_we.value) and (plane is None or int(rc.fb4_plane.value) == plane):
            dut._log.info(f"FB4 pl{int(rc.fb4_plane.value)} ({int(rc.fb4_x.value)},{int(rc.fb4_y.value)}) be 0x{int(rc.fb4_be.value):x} data 0x{int(rc.fb4_wdata.value):x} live pl{int(rc.mc_pl.value)} bst {int(rc.bst.value)} mcv {int(rc.mc_out_valid.value)} obw {int(rc.ob_wr_v.value)} mbb {int(rc.mb_b_v.value)}")


async def take_trace(dut, rc):
    """TD_TAKETRACE: the event order of the reconstruction: block takes (position, parity, early or at the head), transform
    takes (the parity of the event), the inter-intra request / done, and the edge reads of an inter-intra intra
    prediction (which samples it saw). 2026-11-09, the early block take: which block an FSM was working for, and when."""
    cyc = 0
    while True:
        await RisingEdge(dut.clk)
        cyc += 1
        if int(rc.blk_take.value):
            bb = TT.unpack(TT.BLK_FIELDS, int(rc.nb_blk.value))
            dut._log.info(f"TK {cyc} blk r{bb['r']} c{bb['c']} bs{bb['bsize']} par {int(rc.nb_par.value)} head {int(rc.nb_at_head.value)} "
                          f"ii {bb['interintra']} skip {bb['skip']} inter {bb['is_inter']} rs {int(rc.rs.value)} "
                          f"ready {int(rc.blk_ready_q[0].value)}{int(rc.blk_ready_q[1].value)}")
        if int(rc.tx_take.value):
            dut._log.info(f"TK {cyc} tx par {int(rc.ev_par.value)} bst {int(rc.bst.value)} cur_par {int(rc.cur_par.value)}")
        if int(rc.ii_req.value):
            dut._log.info(f"TK {cyc} ii_req pl{int(rc.ii_pl.value)} ({int(rc.ii_x.value)},{int(rc.ii_y.value)}) cur_par {int(rc.cur_par.value)} "
                          f"rs {int(rc.rs.value)} tx_take {int(rc.tx_take.value)} ev_valid {int(rc.ev_valid.value)} kind {int(rc.ev_kind.value)}")
        if int(rc.mc_start.value):
            dut._log.info(f"TK {cyc} mc_start par {int(rc.mc_tag_par.value)} pred_done {int(rc.pred_done[0].value)}{int(rc.pred_done[1].value)}")
        if int(rc.run_go.value):
            dut._log.info(f"TK {cyc} run_go pred_done {int(rc.pred_done[0].value)}{int(rc.pred_done[1].value)}")
        if int(rc.bst.value) == 29 and not int(rc.mk_hold.value) and int(rc.mk_x.value) == 0 and int(rc.mk_y.value) == 0:
            dut._log.info(f"TK {cyc} mask fill starts cur_par {int(rc.cur_par.value)} pred_done {int(rc.pred_done[0].value)}{int(rc.pred_done[1].value)}")
        if int(rc.ii_done.value):
            dut._log.info(f"TK {cyc} ii_done")
        if int(rc.ii_run.value) and int(rc.fb_re.value):
            dut._log.info(f"TK {cyc} ii edge read ({int(rc.fb_x.value)},{int(rc.fb_y.value)}) have_a {int(rc.have_a_r.value)} "
                          f"have_l {int(rc.have_l_r.value)} tx_par {int(rc.tx_par.value)} rs {int(rc.rs.value)}")


@cocotb.test()
async def dec_inter_vs_model(dut):
    debug = bool(os.environ.get("TD_DEBUG"))
    if os.environ.get("TD_MCTRACE"):
        cocotb.start_soon(mc_trace(dut, dut.u_rc))
    if os.environ.get("TD_MCTL"):
        cocotb.start_soon(mc_timeline(dut, dut.u_rc, os.environ["TD_MCTL"]))
    if os.environ.get("TD_ARTRACE"):
        cocotb.start_soon(ar_trace(dut))
    if os.environ.get("TD_TAKETRACE"):
        cocotb.start_soon(take_trace(dut, dut.u_rc))
    if os.environ.get("TD_FBTRACE"):
        _pl = os.environ["TD_FBTRACE"]; cocotb.start_soon(fb_trace(dut, dut.u_rc, int(_pl) if _pl.isdigit() else None))
    if os.environ.get("TD_MVTRACE"):
        async def mv_trace():
            # every find_mv_stack result of the syntax block: position, refs, NumMvFound, RefStackMv[0..1], GlobalMvs
            blk = dut.u_ts.g_e[0].u_ts.u_blk; mvs = blk.u_mvs   # tile_engines wrapper (engine 0)
            def arr(name, i):
                try:
                    return int(getattr(mvs, name)[i].value.signed_integer)
                except Exception:
                    return None
            while True:
                await RisingEdge(dut.clk)
                if int(mvs.done.value):
                    dut._log.info(f"MVS blk r{int(blk.br.value)} c{int(blk.bc.value)} bs{int(blk.bs.value)} ref {int(blk.rf0.value)}/{int(blk.rf1.value)} "
                                  f"n_found {int(mvs.n_found.value)} st0 ({arr('st0_row', 0)},{arr('st0_col', 0)}) ({arr('st0_row', 1)},{arr('st0_col', 1)}) "
                                  f"st1 ({arr('st1_row', 0)},{arr('st1_col', 0)}) gmv ({arr('gmv_row', 0)},{arr('gmv_col', 0)}) "
                                  f"pred ({int(mvs.pred_row.value.signed_integer)},{int(mvs.pred_col.value.signed_integer)}) "
                                  f"ctx new {int(mvs.new_mv_ctx.value)} ref {int(mvs.ref_mv_ctx.value)} zero {int(mvs.zero_mv_ctx.value)}")
        cocotb.start_soon(mv_trace())
    if os.environ.get("TD_TXTRACE"):
        async def tx_trace():
            # every transform-block record the syntax layer hands the reconstruction (at the tx_done / tx_ack handshake):
            # plane, position, size, type, eob. TD_TXTRACE=<plane>[,<ymax>] narrows it to a plane (and rows below ymax).
            sel = os.environ["TD_TXTRACE"].split(",")
            pl_sel = int(sel[0]) if sel[0] not in ("", "all") else None
            ymax = int(sel[1]) if len(sel) > 1 else None
            while True:
                await RisingEdge(dut.clk)
                if int(dut.tx_done.value) and int(dut.tx_ack.value):
                    t = TT.unpack(TT.TX_FIELDS, int(dut.tx_rec.value))
                    if (pl_sel is None or t["plane"] == pl_sel) and (ymax is None or t["y"] < ymax):
                        dut._log.info(f"TX pl{t['plane']} at ({t['x']},{t['y']}) txsz {t['txsz']} txtype {t['txtype']} eob {t['eob']} "
                                      f"skip {t['skip']} lossless {t['lossless']} slot {t['slot']}")
        cocotb.start_soon(tx_trace())
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    if hasattr(dut, "clk2x"):
        cocotb.start_soon(Clock(dut.clk2x, 5, unit="ns").start())

        async def phase_gen():
            while True:
                await RisingEdge(dut.clk)
                await Timer(2.5, "ns")
                dut.phase.value = 1
                await Timer(5, "ns")
                dut.phase.value = 0
        dut.phase.value = 0
        cocotb.start_soon(phase_gen())
    for s in ("in_valid", "in_eos", "def_we", "tile_start", "hdr", "ihdr", "rh", "lh", "ch",
              "frame_start", "n_tile_cols", "h_buf", "fl_re", "h_plane", "h_x", "h_y", "mf_we", "sp_we",
              "ref_slot", "ref_planes", "ref_dims", "ref_scales", "ref_fmt16", "ref_pk10", "cur_pk10"):
        if hasattr(dut, s):
            getattr(dut, s).value = 0
    # TS_AXI_STALL: the chance that the memory model holds an address or a beat back for a clock (0.2 as always; 0 for a
    # what-if that asks what the design does when the memory keeps up: at 0.2 the model hands ref_fetch a row every
    # ~5.5 clocks whatever TS_AXI_LAT says, which hid the wider lane on 2026-11-28, K60-114)
    mem = AxiMem(dut, dut.clk, seed=1, stall=float(os.environ.get("TS_AXI_STALL", "0.2")))
    cocotb.start_soon(mem.run_read())
    # reference fetch's channel; with RCH2=1 (K60-162) the chroma lane's fetch has its own, and TS_AXI_RATE=<beats a
    # clock> puts the controller's rate behind them (tb/axi_mem.py ReadRate)
    rf_readers = [mem.reader("m_rf_axi_")] + ([mem.reader("m_rf2_axi_", seed=4)] if int(os.environ.get("RCH2", "0")) else [])
    ReadRate.share(rf_readers)
    for r_ in rf_readers:
        cocotb.start_soon(r_.run_read())
    dut.rst.value = 1
    TD.run_tile._perf_prev = None
    TD.perf_report._perf_prev = None
    TD.perf_report._perf_prev_syn = None
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)
    stats = dict(frames=0, inter_frames=0, tiles=0, blocks=0, txblocks=0, pixels=0, cycles=0,
                 stage=TD.STAGE, ref_loads=0)
    ivfs = [p for p in os.environ.get("TS_IVF", "").split(",") if p]
    assert ivfs, "TS_IVF=<stream.obu>[,...] is required"
    frames_sel = {int(x) for x in os.environ.get("TS_FRAMES", "").split(",") if x}
    for path in ivfs:
        d = op.Decoder()
        with open(path, "rb") as fh:
            raw = fh.read()
        if path.endswith(".obu"):
            d.feed_annexb(raw)
        else:
            d.feed_ivf(raw)
        name = Path(path).name
        seq = sm.SequenceState()
        store = {}                              # slot -> dict(planes, upscaled_width, frame_height, hdr)
        loaded = {}                             # slot -> gen (decoded-frame index) of the picture written into the AXI memory at the slot's address
        hdr_iter = iter(d.frame_headers)
        for fi, tile_idx in enumerate(d.frames):
            if frames_sel and fi > max(frames_sel):          # nothing after the last selected frame is compared: stop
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
            if frames_sel and fi not in frames_sel:
                # keep the sequence state and the reference store in step without running the RTL
                frame = {"refs": store}
                summaries = []
                for k, ti in enumerate(tile_idx):
                    th, data = d.tiles[ti]
                    dec = TD.RecFrame(th, data, frame, ctx=ctx)
                    dec.decode_tile()
                    summaries.append(sm.TileSummary(dec, keep_cdf=(k == ph.context_update_tile_id)))
                    del dec
                planes = srm.upscale(th0, frame["planes"]) if ph.use_superres else frame["planes"]   # model-only frame: pre-filter, stream geometry
                seq.end_frame(ph, summaries, frame_cdfs=ctx.cdfs)
                for i in range(8):
                    if (ph.refresh_frame_flags >> i) & 1:
                        store[i] = dict(planes=planes, upscaled_width=ph.UpscaledWidth, frame_height=ph.FrameHeight, hdr=th0, gen=fi)
                continue
            tag = f"{name} frame {fi}"
            # ---- the frame-level state into the DUT: inter header, bands, and the references
            dut.ihdr.value = TT.pack(TT.IHDR_FIELDS, TT.ihdr_vals(th0))
            await TT.load_frame_state(dut, ph, ctx)
            if not ph.FrameIsIntra:
                ref_slot = 0
                ref_planes = 0
                ref_dims = 0
                ref_scales = 0
                for i in range(7):
                    slot = ph.ref_frame_idx[i]
                    ref_slot |= slot << (3 * i)
                    assert slot in store, f"{tag}: reference {i + 1} points at empty slot {slot}"
                    st = store[slot]
                    if loaded.get(slot) != st["gen"]:       # not id(planes): CPython reuses ids of freed lists
                        load_slot(mem, st["hdr"], slot, st["planes"])
                        loaded[slot] = st["gen"]
                        stats["ref_loads"] += 1
                    for p, (w, h, stride) in enumerate(plane_geometry(st["hdr"], st["planes"])):
                        base = SLOT_BASE + slot * SLOT_STRIDE + p * PLANE_STRIDE
                        ref_planes |= (base | (stride << 40)) << (72 * (3 * slot + p))
                    ref_dims |= (st["upscaled_width"] | (st["frame_height"] << 16)) << (32 * slot)
                    # 7.11.3.3 scale factors of this reference for the current frame (REF_SCALE_SHIFT 14)
                    xsc = ((st["upscaled_width"] << 14) + ph.FrameWidth // 2) // ph.FrameWidth
                    ysc = ((st["frame_height"] << 14) + ph.FrameHeight // 2) // ph.FrameHeight
                    ref_scales |= (xsc | (ysc << 16)) << (32 * slot)
                dut.ref_slot.value = ref_slot
                dut.ref_planes.value = ref_planes
                dut.ref_dims.value = ref_dims
                dut.ref_scales.value = ref_scales
                dut.ref_fmt16.value = 1 if th0.BitDepth > 8 else 0
                dut.ref_pk10.value = int(packed(th0))        # the model's pictures were loaded packed (load_slot)
                stats["inter_frames"] += 1
            rows = M.rows_of(ctx.cdfs) if ctx.cdfs is not None else M.default_rows(th0.base_q_idx)
            # ---- tiles: the model decodes each, the RTL follows, records compared
            frame = {"refs": store}
            events, blocks_all, decs, summaries = [], [], [], []
            await TD.pipe_start(dut, th0, len({d.tiles[ti][0].MiColStart for ti in tile_idx}))
            for k, ti in enumerate(tile_idx):
                th, data = d.tiles[ti]
                ttag = f"{tag} tile ({th.MiColStart},{th.MiRowStart})"
                dec = TD.RecFrame(th, data, frame, ctx=ctx)
                dec.decode_tile()
                decs.append(dec)
                summaries.append(sm.TileSummary(dec, keep_cdf=(k == ph.context_update_tile_id)))
                events.extend(dec.pred_events)
                events.extend(dec.recon_events)
                blocks_all.extend(dec.blocks)
                stats["blocks"] += len(dec.blocks)
                await TD.run_tile(dut, th, dec, data, ttag, stats, debug, fi, rows=rows)
                await ClockCycles(dut.clk, 4)
                assert not int(dut.unsupported.value), f"{ttag}: RTL flagged an unsupported feature (inter beyond stage 2a?)"
            planes_cmp, buf = await TD.finish_frame(dut, th0, decs, frame["planes"], tag, stats)
            dut.h_buf.value = buf
            await TD.compare_frame(dut, th0, planes_cmp, tag, stats, events, blocks_all)
            stats["frames"] += 1
            dut._log.info(f"{tag}: identical ({len(tile_idx)} tiles, {th0.MiCols * 4}x{th0.MiRows * 4} MI area, bd{th0.BitDepth}, "
                          f"{'inter' if not ph.FrameIsIntra else 'intra'}, {sum(1 for b in blocks_all if b.get('inter'))} inter blocks)")
            # ---- the frame becomes a reference (the stage's pictures: the RTL reads the same ones)
            seq.end_frame(ph, summaries, frame_cdfs=ctx.cdfs)
            if debug:
                dut._log.info(f"{tag}: stored picture {len(planes_cmp[0][0])}x{len(planes_cmp[0])} (upscaled {ph.UpscaledWidth}, frame {ph.FrameWidth}x{ph.FrameHeight}, "
                              f"MI {th0.MiCols * 4}x{th0.MiRows * 4}, superres {ph.use_superres}) -> slots {[i for i in range(8) if (ph.refresh_frame_flags >> i) & 1]}")
            planes_ref = ref_planes_of(th0, planes_cmp)
            for i in range(8):
                if (ph.refresh_frame_flags >> i) & 1:
                    store[i] = dict(planes=planes_ref, upscaled_width=ph.UpscaledWidth, frame_height=ph.FrameHeight, hdr=th0, gen=fi)
            del decs
    assert not mem.errors, f"AXI errors: {mem.errors[:4]}"
    dut._log.info(f"OK: {stats}")
