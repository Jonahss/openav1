// Intra reconstruction stage: consumes the syntax decoder's block records (blk_info / blk_rec), transform-block
// records (tx_rec, with the block's non-zero coefficients popped from the engine's coefficient store: cq_pop /
// cq_data) and palette colour maps
// (pm_*), and produces the pre-loop-filter picture in the frame buffer (fb_*), following spec 7.11 / 7.12:
//   per transform block, in order:  prediction  ->  dequant -> inverse transform -> add  ->  BlockDecoded update
//     prediction = palette (7.11.4) | edge preparation (7.11.2.1, reads the frame buffer) + ipred (7.11.2)
//                  [+ CfL (7.11.5): load the reconstructed luma region and the DC prediction, run cfl]
// Slow-and-correct first version: one pixel (or one coefficient) per cycle or two, no overlap between stages.
// Events arrive through rec_fifo in decode order (superblock start, block record, transform blocks); a
// transform block's record is popped when it is taken, and its coefficients are popped as they are dequantised.
//
// State kept here: BlockDecoded flags per plane for the current superblock (cleared on sb_start, 5.11.3),
// MaxLumaW/H, and a per-4x4 map of {uvmode, ymode} for the tile (get_filter_type needs the neighbours'
// modes with the chroma position adjustments of 7.11.2.8; a frame-wide map is the simple, obviously right
// choice — the loop filter will need per-4x4 frame state anyway).
module recon_top
  import blk_tables_pkg::*;
  import tx_tables_pkg::*;
  import q_tables_pkg::*;
  import syn_pkg::*;
  import mc_tables_pkg::*;
#(
    parameter int FBX = 9,                   // frame buffer x address bits
    parameter int ITX_LANES = 4,             // 1-D transform engines (rows, then columns, at once): 4 for throughput, 2 fits the K26
    parameter int ITX_UNROLL = 0,            // 1: the inverse transform's unrolled engine, one vector a clock (itx2d ITX_UNROLL, K60-165)
    parameter int IP_LANES = 4,              // the intra predictor's pixel lanes, 4 or 8 (ipred NL; docs/intra-throughput.md, K60-172)
    parameter int FBY = 9,
    parameter int ML2R = 8,                  // mode map capacity: log2(MI rows), log2(MI cols)
    parameter int ML2C = 8,
    parameter int FRAME_WIN = 0,              // window build: superblock rows of the fb0 ring (0 = the whole picture); an intra
                                             //    block copy source row still in the ring is read from fb0, an older one from DDR
    parameter int REF_RING = 16,             // ref_fetch line buffers: reference rows in flight ahead of the writer (16 for
                                             //    speed on one engine; 8 closes two engines at 100 MHz on the U200, 2026-11-08)
    parameter int HW8 = 0,                   // 1: the reference patches are written and filtered horizontally eight words a
                                             //    cycle (ref_fetch / mc_filt / mc_lane HW8, K60-153); 0: four
    parameter int PK10 = 0,                  // 1: both reference fetches read packed 10-bit pictures too (ref_pk10 / cur_pk10,
                                             //    ref_fetch PK10, docs/packed-ref.md, K60-164); 0: the two inputs are ignored
    parameter int RCH2 = 0                   // 1: a read channel per fetcher (K60-162): this module's reference fetch on m_axi_*,
                                             //    the chroma lane's on m_axi2_*, no rf_axi_mux; 0: both through the mux on
                                             //    m_axi_* (m_axi2_* idle)
) (
    input  logic        clk,
    input  logic        rst,
    input  hdr_t        hdr,
    input  rec_hdr_t    rh,
    // from the event queue (rec_fifo): head event, popped when consumed
    input  logic        ev_valid,
    input  logic [1:0]  ev_kind,              // 0 transform block, 1 block record, 2 superblock start
    input  logic [MIW-1:0] ev_sb_r, ev_sb_c,
    input  tx_rec_t     ev_tx,
    output logic        ev_pop,
    // early block take (rec_fifo, 2026-11-09): the head's block parity, a taken head, the next untaken block record
    input  logic        ev_par,
    input  logic        ev_taken,
    input  logic        nb_valid,
    input  blk_rec_t    nb_blk,
    input  logic        nb_par,
    input  logic        nb_at_head,
    output logic        nb_pop,
    input  logic        nb_sb,                // the record offered is behind a superblock start (same row) whose cdef_idx clear is owed
    input  logic [MIW-1:0] nb_sb_r, nb_sb_c,
    output logic        nb_sb_ack,            // the clear is done in this cycle; the take follows
    input  logic        ev_sb_early,          // the head superblock start had its clear done early
    // the current engine's coefficient store (coef_rd): a transform block's ev_tx.nnz entries, popped in R_DQ
    output logic        cq_pop,               // take the oldest entry: on cq_data in the next clock
    input  logic [30:0] cq_data,              // {position[9:0] = (row << log2 coefficient width) + column, value[20:0]}
    output logic        pm_plane,
    output logic [5:0]  pm_x, pm_y,
    input  logic [2:0]  pm_idx,
    output logic        busy,
    // per-4x4 state for the in-loop filters (mi_store write ports)
    output logic        mi_blk_we,
    output logic [MIW-1:0] mi_blk_r, mi_blk_c,
    output logic [5:0]  mi_blk_bw4, mi_blk_bh4,
    output mi_lf_t      mi_blk_data,
    input  logic        mi_blk_busy,
    output logic        mi_tx_we,
    output logic [1:0]  mi_tx_plane,
    output logic [MIW-1:0] mi_tx_row, mi_tx_col,
    output logic [4:0]  mi_tx_w4, mi_tx_h4,
    output logic [4:0]  mi_tx_sz,
    input  logic        mi_tx_busy,
    output logic        mi_cd_clr,             // superblock start: clear the superblock's cdef_idx unit(s)
    output logic        mi_cd_we,              // block with a coded cdef_idx: set the covered unit(s)
    output logic [SBW-1:0]  mi_cd_row64, mi_cd_col64,
    output logic [3:0]  mi_cd_mask,
    output logic [2:0]  mi_cd_idx,
    // frame buffer (single port, registered read)
    output logic        fb_re,
    output logic        fb_we,
    output logic [1:0]  fb_plane,
    output logic [FBX-1:0] fb_x,
    output logic [FBY-1:0] fb_y,
    output logic [11:0] fb_wdata,
    input  logic [11:0] fb_rdata,
    input  logic [47:0] fb_rdata4,            // aligned group of 4 samples containing fb_x (with fb_re)
    output logic        fb_r16,               // the read also asks for the aligned run of 16 samples containing fb_x (K60-139)
    input  logic [191:0] fb_rdata16,
    // intra edge reads: fb_edge marks one; a read of a superblock row's last line is answered from the unfiltered
    // copy (edge_line: el_sel with the data, two cycles after the request like fb_rdata), 2026-11-13
    output logic        fb_edge,
    input  logic        el_sel,
    input  logic [11:0] el_rdata,
    input  logic [47:0] el_rdata4,
    // frame buffer write port (all of this stage's writes; fb_we stays 0)
    output logic        fb2_we,
    output logic [1:0]  fb2_plane,
    output logic [FBX-1:0] fb2_x,
    output logic [FBY-1:0] fb2_y,
    output logic [11:0] fb2_wdata,
    // frame buffer 4-wide write port (prediction and residual-add output, aligned groups of 4)
    output logic        fb4_we,
    output logic [1:0]  fb4_plane,
    output logic [FBX-1:0] fb4_x,
    output logic [FBY-1:0] fb4_y,
    output logic [47:0] fb4_wdata,
    output logic [3:0]  fb4_be,               // lane enables of the 4-wide write (inter prediction units 2 samples wide)
    // the residual add's write: the aligned run of 16 samples at fb16_x, one enable a sample (K60-139); never in a
    // cycle with a 4-wide write above
    output logic        fb16_we,
    output logic [1:0]  fb16_plane,
    output logic [FBX-1:0] fb16_x,
    output logic [FBY-1:0] fb16_y,
    output logic [191:0] fb16_wdata,
    output logic [15:0] fb16_be,
    // a second 4-wide write in the same cycle (2026-11-23, K60-92): the next group of the row, for motion-compensation
    // words that go straight to the frame memory (its second write port; all four lanes)
    output logic        fb4b_we,
    output logic [1:0]  fb4b_plane,
    output logic [FBX-1:0] fb4b_x,
    output logic [FBY-1:0] fb4b_y,
    output logic [47:0] fb4b_wdata,
    // the chroma lane's two write streams (K60-105: direct chroma runs on a lane of their own, rtl/mc_lane.sv): 4-wide,
    // the second the next group of the row (same plane and line). Never in a cycle in which fb4 / fb4b write a chroma plane.
    output logic        fb4c_we,
    output logic [1:0]  fb4c_plane,
    output logic [FBX-1:0] fb4c_x,
    output logic [FBY-1:0] fb4c_y,
    output logic [47:0] fb4c_wdata,
    output logic [3:0]  fb4c_be,
    output logic        fb4d_we,
    output logic [FBX-1:0] fb4d_x,
    output logic [47:0] fb4d_wdata,
    // ---- inter prediction (stage 2a, docs/inter-syntax.md / the design note §8): the inter header, the reference
    //      slot table (software: REF_SLOT, the slots' plane bases / strides / sizes) and the AXI read master of ref_fetch
    input  ihdr_t       ihdr,
    input  logic [20:0] ref_slot,             // slot of LAST_FRAME + i at [3i +: 3]
    input  logic [1727:0] ref_planes,         // slot s, plane p: {stride[31:0], base[39:0]} at [72 (3s + p) +: 72]
    input  logic [255:0] ref_dims,            // slot s: {frame height[15:0], upscaled width[15:0]} at [32s +: 32]
    input  logic [255:0] ref_scales,          // slot s: {yScale[15:0], xScale[15:0]} of 7.11.3.3 (REF_SCALE_SHIFT 14; 16384 = unscaled) at [32s +: 32]
    input  logic        ref_fmt16,            // reference samples are 16-bit LE (else one byte each)
    input  logic        ref_pk10,             // with ref_fmt16: the references are stored packed, 51 10-bit samples a beat (PK10 builds)
    input  logic [215:0] cur_planes,          // the current picture's flush layout, plane p: {stride[31:0], base[39:0]} at [72p +: 72]
    input  logic        cur_fmt16,            //    (intra block copy sources the window has already flushed)
    input  logic        cur_pk10,             //    and whether its flush is packed (PK10 builds)
    output logic        mc_unsup,             // sticky: an inter block used a feature beyond stage 2a (masks, OBMC, warp, scaled references)
    output logic          mem_err,              // sticky: a reference read answered with an AXI error (ref_fetch err); the picture is not trustworthy
    input  logic [6:0]    perf_sel,             // the cycle counter to read: [6] = 1 a motion-compensation counter [4:0]; else [5] = 1 a block-FSM state, 0 a transform-FSM state; [4:0] the state
    output logic [31:0]   perf_val,             // its count since the last reset (registered; valid two clocks after perf_sel settles)
    output logic [39:0] m_axi_araddr,
    output logic [7:0]  m_axi_arlen,
    output logic [2:0]  m_axi_arsize,
    output logic [1:0]  m_axi_arburst,
    output logic [3:0]  m_axi_arcache,
    output logic [2:0]  m_axi_arprot,
    output logic        m_axi_arvalid,
    input  logic        m_axi_arready,
    input  logic [511:0] m_axi_rdata,          // reference fetch's channel: 64 bytes a beat
    input  logic [1:0]  m_axi_rresp,
    input  logic        m_axi_rlast,
    input  logic        m_axi_rvalid,
    output logic        m_axi_rready,
    // the chroma lane's fetch on a read channel of its own (RCH2 = 1; with 0 the outputs are zero and the inputs unused)
    output logic [39:0] m_axi2_araddr,
    output logic [7:0]  m_axi2_arlen,
    output logic [2:0]  m_axi2_arsize,
    output logic [1:0]  m_axi2_arburst,
    output logic [3:0]  m_axi2_arcache,
    output logic [2:0]  m_axi2_arprot,
    output logic        m_axi2_arvalid,
    input  logic        m_axi2_arready,
    input  logic [511:0] m_axi2_rdata,
    input  logic [1:0]  m_axi2_rresp,
    input  logic        m_axi2_rlast,
    input  logic        m_axi2_rvalid,
    output logic        m_axi2_rready
);
    localparam logic [3:0] DC_PRED = 4'd0, UV_CFL_PRED = 4'd13, SMOOTH_PRED = 4'd9, SMOOTH_H_PRED = 4'd11;
    localparam logic [3:0] IDTX = 4'd9;
    localparam int TW = 22;

    // Round2Signed(v, 8) of 7.11.3.3 (symmetric rounding of a signed value)
    function automatic logic signed [31:0] round2s8(input logic signed [38:0] v);
        if (v >= 39'sd0) return 32'((v + 39'sd128) >>> 8);
        else return -32'((-v + 39'sd128) >>> 8);
    endfunction
    function automatic logic is_inside(input logic [MIW-1:0] r, input logic [MIW-1:0] c);
        is_inside = ($signed({1'b0, c}) >= $signed({1'b0, hdr.mi_col_start})) && (c < hdr.mi_col_end) &&
                    ($signed({1'b0, r}) >= $signed({1'b0, hdr.mi_row_start})) && (r < hdr.mi_row_end);
    endfunction
    function automatic logic is_smooth(input logic [3:0] m);
        is_smooth = (m >= SMOOTH_PRED) && (m <= SMOOTH_H_PRED);
    endfunction
    function automatic logic is_dir(input logic [3:0] m);
        is_dir = (m >= 4'd1) && (m <= 4'd8);
    endfunction
    function automatic logic [7:0] clip255(input logic signed [10:0] v);
        clip255 = (v < 0) ? 8'd0 : (v > 11'sd255) ? 8'd255 : 8'(v);
    endfunction

    // declared ahead of their first use: Vivado makes an implicit 1-bit net of an identifier used before its declaration
    typedef enum logic [4:0] {
        R_IDLE, R_SETUP,
        R_PAL, R_PAL_LAST,
        R_EDGE, R_IP_START, R_IP_W,
        R_CFL_L, R_CFL_D, R_CFL_D2, R_CFL_START, R_CFL_W,
        R_RESID, R_DQ, R_DQ_LAST, R_DQ_LAST2, R_ITX_START, R_ITX_W, R_ADD, R_ADD_LAST, R_ADD_LAST2, R_ADD_LAST3, R_ADD_LAST4,
        R_FIN, R_MIW
    } rst_t;
    rst_t rs;
    // the residual FSM (K60-206): the block's dequantisation and inverse transform, beside the prediction states of rs
    typedef enum logic [2:0] {X_IDLE, X_CLR, X_DQ, X_DQ_LAST, X_DQ_LAST2, X_START, X_W, X_RDY} xst_t;
    xst_t xs;
    logic xs_pal;                                          // a palette block: its colour map read comes first (R_PAL)
    logic sb_start, blk_take;
    logic ii_run;                                            // the transform FSM runs an inter-intra intra prediction
    // ================================================================ block state (latched on blk_info)
    blk_rec_t    b;                                          // the block FSM's block (latched at blk_take)
    // Block-ahead MC step 1 (2026-11-08): transform events are popped when taken, so the block FSM can take the next
    // block while the transform FSM still works on the previous one. Two copies of the record, by block parity: the
    // block FSM reads b (= bq[cur_par]); the transform FSM reads bt = bq[t_par], t_par latched when it takes an event
    // (the most recently taken block is the event's block: the next block record sits behind the event in the queue).
    blk_rec_t    bq [0:1];
    logic        cur_par, t_par;
    blk_rec_t    bt;
    logic        tx_par;                                     // the block the transform side works for: its event's block, or the
    assign tx_par = ii_run ? cur_par : t_par;
    // a transform event of an earlier block still queued at the head (early block take, 2026-11-09): the block FSM's
    // paths that read the reconstructed picture (inter-intra prediction, block copy) wait for it to be processed
    logic        tx_pending_other;
    assign tx_pending_other = ev_valid && (ev_kind == 2'd0) && (ev_par != cur_par);                //   block FSM's block during an inter-intra intra prediction (ii_run)
    assign bt = bq[tx_par];
    // A transform block of a motion-compensated (or block-copied) block without coefficients writes no sample: the
    // transform FSM only marks its area (R_FIN) and its transform sizes (R_MIW, which waits for the previous block's
    // area write: 99 clocks a transform block on the 64x64 crop frame). Such a block needs no turn on the frame
    // memory's write port: it is taken while the filter's vertical side runs, and the vertical side is not held for
    // it (K60-107; before, three such blocks waited up to 530 clocks for a gap and held the filter ~300 more).
    logic        tx_nowr;                                    // the transform event at the head is one of those
    logic        tx_quiet;                                   // the transform FSM is on one
    assign tx_nowr = (bq[ev_par].is_inter || bq[ev_par].intrabc) && (ev_tx.skip || (ev_tx.nnz == 11'd0));
    // Block-ahead MC step 2 (2026-11-08): the block FSM leaves a block once its last run has STARTED; the block is ready
    // for its transform events when every run of its parity has finished (mc_filt done, counted per parity through the
    // run record) and the blend pipelines have drained. An intra block (or a block copy / inter-intra, which read the
    // current frame) waits for the previous block to have landed. At most one block ahead: a block is taken only when
    // the block two back (same parity) is ready.
    logic [7:0]  runs_started [0:1], runs_done [0:1];
    logic        blk_last_started [0:1];                     // the block of this parity has issued its last run
    logic        blk_ready_q [0:1];                          // its prediction is complete: transform events may be taken
    logic        pred_done [0:1];
    logic        out_drained;
    logic        blk_ready;                                  // = blk_ready_q[cur_par] (the block FSM's current block)
    assign blk_ready = blk_ready_q[cur_par];
    logic [5:0]  bw4, bh4;
    logic        av_u, av_l, av_uc, av_lc;
    logic        ftq_y [0:1], ftq_uv [0:1];                 // intra filter type per plane class, per block parity (step 1)
    logic        ft_y, ft_uv;                              // the transform FSM's view: its block's
    assign ft_y = ftq_y[tx_par]; assign ft_uv = ftq_uv[tx_par];
    // the transform FSM's neighbour availability, from its block (the block FSM may already hold the next block)
    // Computed for both parities' records and selected by tx_par last (timing, K60-163 run 23): bt = bq[tx_par] at the
    // front put the select bit (tx_par, fan-out 349) at the head of a 22-level path cur_par -> is_inside -> have_l /
    // have_a -> the frame memory's request address, within 0.1 ns at 90 MHz in u200-sfq90-9b791f3 (0.079 ns). The
    // same values: tav_* of bq[p] for p = 0, 1, then the tx_par select.
    logic        tav_u, tav_l, tav_uc, tav_lc;
    logic        tavp_u [0:1], tavp_l [0:1], tavp_uc [0:1], tavp_lc [0:1];
    always_comb begin
        for (int p = 0; p < 2; p++) begin
            logic [5:0] w4, h4;
            w4 = num4x4w(bq[p].bsize); h4 = num4x4h(bq[p].bsize);
            tavp_u[p] = is_inside(bq[p].r - MIW'(1), bq[p].c);
            tavp_l[p] = is_inside(bq[p].r, bq[p].c - MIW'(1));
            tavp_uc[p] = 1'b0; tavp_lc[p] = 1'b0;
            if (bq[p].has_chroma) begin
                tavp_uc[p] = tavp_u[p]; tavp_lc[p] = tavp_l[p];
                if (hdr.ssy && h4 == 6'd1) tavp_uc[p] = is_inside(bq[p].r - MIW'(2), bq[p].c);
                if (hdr.ssx && w4 == 6'd1) tavp_lc[p] = is_inside(bq[p].r, bq[p].c - MIW'(2));
            end
        end
        tav_u = tavp_u[tx_par]; tav_l = tavp_l[tx_par]; tav_uc = tavp_uc[tx_par]; tav_lc = tavp_lc[tx_par];
    end
    always_comb begin
        bw4 = num4x4w(b.bsize); bh4 = num4x4h(b.bsize);
        av_u = is_inside(b.r - MIW'(1), b.c);
        av_l = is_inside(b.r, b.c - MIW'(1));
        av_uc = 1'b0; av_lc = 1'b0;
        if (b.has_chroma) begin
            av_uc = av_u; av_lc = av_l;
            if (hdr.ssy && bh4 == 6'd1) av_uc = is_inside(b.r - MIW'(2), b.c);
            if (hdr.ssx && bw4 == 6'd1) av_lc = is_inside(b.r, b.c - MIW'(2));
        end
    end

    // ---------------------------------------------------------------- mode map (per 4x4: {uvmode, ymode})
    localparam int MWORDS = (1 << ML2R) * (1 << (ML2C - 4));
    logic [127:0] mi_map [0:MWORDS-1];
    logic [ML2R+ML2C-5:0] mm_addr, mm_waddr;             // read address (combinational per state), write address
    logic [127:0] mm_rdata;                                // = mi_map[mm_addr of the previous cycle]
    logic         mm_we;
    logic [127:0] mm_wdata;
    always_ff @(posedge clk) begin
        if (mm_we) mi_map[mm_waddr] <= mm_wdata;
        mm_rdata <= mi_map[mm_addr];
    end
    function automatic logic [ML2R+ML2C-5:0] mm_index(input logic [MIW-1:0] row, input logic [MIW-1:0] col);
        mm_index = {ML2R'(row), (ML2C - 4)'(col >> 4)};
    endfunction
    function automatic logic [127:0] mm_merge(input logic [127:0] w, input logic [3:0] start, input logic [5:0] n, input logic [7:0] e);
        mm_merge = w;
        for (int k = 0; k < 16; k++)
            if (6'(k) >= 6'(start) && 6'(k) < 6'(start) + n) mm_merge[8 * k +: 8] = e;
    endfunction

    typedef enum logic [4:0] {B_IDLE, B_FT0, B_FT1, B_FT2, B_FT3, B_FT4, B_WR, B_WR_W,
                              B_MC_INIT, B_MC_WSET, B_MC_WSET_W, B_MC_PL, B_MC_UNIT, B_MC_STRIP, B_MC_STRIPM, B_MC_STRIP2, B_MC_FETCH, B_MC_NEXT, B_MC_DRAIN, B_MC_PLEND, B_MC_OB, B_MC_MASK, B_MC_II} bst_t;
    bst_t bst;
    // event queue consumption: a superblock start is applied when both FSMs are idle, a block record is taken by
    // the block FSM when idle, a transform block is taken by the transform FSM (and popped when acknowledged)
    // ---- inter prediction (7.11.3, stage 2a: translational, unscaled; single / AVERAGE / DISTANCE): the block is
    // predicted whole, plane by plane, unit by unit (one unit per plane, or the per-luma-4x4 chroma units of a sub-8x8
    // block from b.cmv), in strips of at most 64 x 64, list by list: ref_fetch brings the clamped reference region into
    // mc_filt's patch, mc_filt filters (and blends list 1 with the parked list 0) and its output goes to the frame
    // memory through the fb4 port; the transform flow then adds residuals (R_SETUP -> R_RESID, like intrabc).
    logic [1:0]  mc_pl;
    logic        mc_sx, mc_sy;
    logic [7:0]  mc_pw, mc_ph;                               // plane block size
    logic [PXW-1:0] mc_bx, mc_by;                            // plane block origin
    logic [7:0]  mc_uw, mc_uh;                               // unit size
    logic [1:0]  mc_ur, mc_uc, mc_ui, mc_uj;                 // unit grid and index
    logic        mc_cmv;                                     // units take their motion from b.cmv
    logic [PXW-1:0] mc_ux, mc_uy;                            // unit origin
    logic [4:0]  mc_nsr, mc_nsc, mc_sr, mc_sc;               // 64 x 64 strips of the unit (32 x 32 in frames with a scaled reference, 8 x 8 when warped)
    // warped motion (stage 2c.2): per list, whether the block warps and its parameters / shear (warp_setup per block)
    logic        w_use [2];
    logic signed [23:0] w_p [2][6];
    logic signed [15:0] w_al [2], w_be [2], w_ga [2], w_de [2];
    logic [1:0]  w_cand;                                     // lists that may warp (setup decides the validity)
    logic        wl;                                         // the list being set up
    logic        ws_start, ws_mode, ws_done, ws_valid;
    logic [143:0] ws_p, ws_gm;
    logic signed [15:0] ws_alpha, ws_beta, ws_gamma, ws_delta;
    logic [15:0] ws_midx, ws_midy;
    logic [3:0]  ws_ref;
    logic        unit_warp;                                  // the unit is predicted in 8 x 8 strips (some list warps)
    bst_t        after_wset;                                 // where B_MC_INIT continues after the warp setup
    logic        mc_warp;                                    // the strip being run is a warp (this list)
    logic [15:0] mc_wsx, mc_wsy;                             // sx4 / sy4 of the strip
    logic        frame_scl;                                  // the frame references a scaled picture: 32 x 32 strips, 7.11.3.3 positions
    assign frame_scl = |ihdr.ref_scaled;
    logic        mc_ibc;                                     // the block in the MC path is an intra block copy (the current picture
                                             // is its reference: unscaled, BILINEAR, single list, no OBMC / masks / warps)
    logic        mc_scl;                                     // scaled-reference handling applies (never to an intra block copy)
    assign mc_scl = frame_scl && !mc_ibc;
    // the ring loader (fb_fetch) and the split of an intra block copy patch between it and ref_fetch
    logic        ff_req_valid, ff_req_ready, ff_done, ff_pend, rf_wait, ff_wait;
    logic [6:0]  rf_r_lo, rf_r_hi, ff_r_lo, ff_r_hi;
    logic        ff_fb_re; logic [1:0] ff_fb_plane; logic [FBX-1:0] ff_fb_x; logic [FBY-1:0] ff_fb_y;
    logic [6:0]  rf_w, rf_h;                                 // ref_fetch request: unit size in reference samples (strip size unscaled)
    logic signed [38:0] sc_bx, sc_by;                        // 7.11.3.3: origX * xScale, origY * yScale (strip 1 of 2)
    // The products of a warp or scaled strip take a clock of their own (B_MC_STRIPM): from the header registers through
    // the motion vector, the multiply and the add into sc_bx / sc_by was 19 levels and failed the routed 100 MHz image
    // (2026-11-17: ih_w -> sc_by, -0.128 ns). B_MC_STRIP registers the operands: x = ma0 n0 + ma1 n1 + cx, y = mb0 n0 + mb1 n1 + cy.
    logic signed [23:0] sc_ma0, sc_ma1, sc_mb0, sc_mb1;
    logic signed [21:0] sc_n0, sc_n1;
    logic signed [38:0] sc_cx, sc_cy;
    logic [11:0] sc_xs, sc_ys;                               // xStep / yStep
    logic [6:0]  sc_sw, sc_sh;
    logic [PXW-1:0] mc_px, mc_py;                            // strip origin
    logic [6:0]  mc_sw, mc_sh;                               // strip size
    logic        mc_l, mc_comp;
    logic [1:0]  mc_bmode;                                   // list-1 blend mode: 2 average, 3 distance
    logic [4:0]  mc_wt0, mc_wt1;
    logic [4:0]  dw_d0, dw_d1;                               // the two references' distances, the cycle before the weights
    always_ff @(posedge clk) {mc_wt1, mc_wt0} <= dist_weights(dw_d0, dw_d1);
    logic [3:0]  u_ref0, u_ref1;                             // the unit's motion
    logic signed [15:0] u_mv0r, u_mv0c, u_mv1r, u_mv1c;
    logic [1:0]  u_i0, u_i1;
    // ref_fetch request / mc_filt run
    logic        rf_req_valid, rf_req_ready, rf_done, rf_err, rf_lst;
    logic        lb_err;                                     // the chroma lane's (below): a failed reference read
    always_ff @(posedge clk) if (rst) mem_err <= 1'b0; else if (rf_err || lb_err) mem_err <= 1'b1;   // 2026-10-30 audit: a failed reference read was collected as pixels and never reported
    logic        blk_inter;
    assign blk_inter = b.is_inter;
    logic [39:0] rf_base; logic [31:0] rf_stride; logic [15:0] rf_lastx, rf_lasty; logic signed [16:0] rf_x0, rf_y0;
    logic        mc_start, mc_busy, mc_done, mc_v_active, mc_out_valid;
    logic        mc_direct;                                  // the run being started writes its words straight to the frame memory (no OBMC, inter-intra or mask)
    logic        mc_out_valid_b; logic [47:0] mc_out_pix4_b; // its second word of a cycle (the group at mc_out_x + 4)
    // A direct run whose FIFO entries each lie in one aligned run of 16 samples is wide (K60-175, docs/mc-floor.md):
    // its entries (up to four words) leave whole, one a clock, through the 16-sample write fb16 instead of two words a
    // clock through fb4 / fb4b. The entry of groups g .. g + n (g a multiple of 4) starts at the strip's x + 4 g.
    logic        mc_wide, mc_out_wide; logic [1:0] mc_out_n; logic [191:0] mc_out_pix16;
    logic [1:0]  mc_done_tag;
    logic        mc_h_ready;                                 // mc_filt can take the next run (its horizontal side is free)
    logic [3:0]  mc_pf; logic [5:0] rf_pf;                   // mc_filt's and ref_fetch's flags for the counters (perf_mc)
    logic [1:0]  mc_out_tag;                                 // the run record the outputs belong to
    logic [1:0]  srun;                                       // run record written by the next start (the next of four per run)
    logic [1:0]  mc_tag;                                     // the record of the run being started (registered with mc_start, as run_buf is)
    // Block-ahead fetch (docs/reference-prefetch.md step B, 2026-11-03): a strip's reference patch is fetched into one of
    // mc_filt's two patch buffers while the filter still runs the previous strip from the other, so a fetch's round trip
    // hides behind a run. The sequencer moves on as soon as a run starts: the registers the output path reads during a
    // run are copied into the run record (r_*) at the start, and a block ends only after its last run has drained.
    logic        pbuf;                                       // patch buffer of the strip being fetched (then run)
    logic        run_buf;                                    // patch buffer of the run being started (sampled by mc_filt with start)
    logic        run_v;                                      // a run was started and mc_busy has not risen yet (it does the cycle after start)
    // Fetch handover, step C2 (2026-11-09, docs/reference-prefetch.md section 8): the block FSM issues the next strip's fetch
    // as soon as the engine accepted the previous one (ref_fetch takes a request once its address side is idle, step C1)
    // and queues the run, two deep: everything mc_filt samples at start plus the output path's record. The run thread (in
    // the FSM's always block, every state) starts the oldest queued run once its patch is in (ref_fetch done, counted by
    // request sequence: acc_cnt at the accept, done_cnt at the done pulse, at most three apart) and the filter's horizontal
    // side is free. Patch buffers alternate per accepted request (pbuf). A queued run counts as not landed for the block's
    // readiness (pq_pend in pred_done) and for the inter-intra request (pq_empty). The intra block copy keeps the serial
    // handoff (ref_fetch, then the ring loader on the shared patch write port, then the run is queued).
    logic [2:0]  acc_cnt, done_cnt;
    logic [1:0]  pq_h, pq_t;                                 // queue head / tail (mod 4; the entry is bit 0)
    logic [1:0]  pq_n;
    logic [2:0]  pq_seq [0:1]; logic pq_has_rf [0:1], pq_last [0:1], pq_buf [0:1], pq_par [0:1];
    logic        pq_chase [0:1];                             // the run may start with its request: its horizontal pass follows the patch writer (K60-94; unscaled and warp runs, not the intra block copy)
    // Trimmed strips (K60-175, docs/mc-floor.md): an unscaled strip whose motion vector is a whole sample in x (in y)
    // is fetched and filtered without the filter's margin in that direction: [0] x, [1] y (mc_filt trim, ref_fetch
    // req_trim_x and the row range [3, h + 3)). Not the intra block copy (its rows come from two loaders), not warp.
    logic [1:0]  mc_trim, st_trim; logic [1:0] pq_trim [0:1];
    logic        st_chase; logic [2:0] st_seq; logic mc_h_chase; logic [2:0] mc_h_seq, rf_pw_seq;
    logic        pq_l [0:1], pq_warp [0:1], pq_sx [0:1], pq_sy [0:1];
    logic [6:0]  pq_sw [0:1], pq_sh [0:1];
    logic [1:0]  pq_i0 [0:1], pq_i1 [0:1], pq_pl [0:1];
    logic [9:0]  pq_xf0 [0:1], pq_yf0 [0:1];
    logic [11:0] pq_xs [0:1], pq_ys [0:1];
    logic signed [15:0] pq_wa [0:1], pq_wb [0:1], pq_wg [0:1], pq_wd [0:1];
    logic [15:0] pq_wsx [0:1], pq_wsy [0:1];
    logic [2:0]  pq_mode [0:1]; logic [4:0] pq_wt0 [0:1], pq_wt1 [0:1];
    logic [PXW-1:0] pq_px [0:1], pq_py [0:1], pq_bx [0:1], pq_by [0:1];
    logic        pq_ob_active [0:1], pq_ob_pass [0:1]; logic [5:0] pq_ob_mlen [0:1];
    logic        pq_ii_active [0:1], pq_ii_wedge [0:1]; logic [3:0] pq_ii_mode [0:1]; logic [2:0] pq_ii_lsh [0:1];
    logic        pq_mb_active [0:1], pq_mb_diff [0:1]; logic [3:0] pq_post [0:1]; logic pq_mask_type [0:1];
    // the run being started: mc_filt samples these with mc_start, the cycle after run_go
    logic        st_l, st_warp;
    logic [6:0]  st_sw, st_sh; logic [1:0] st_i0, st_i1; logic [9:0] st_xf0, st_yf0; logic [11:0] st_xs, st_ys;
    logic signed [15:0] st_wa, st_wb, st_wg, st_wd; logic [15:0] st_wsx, st_wsy; logic [2:0] st_mode; logic [4:0] st_wt0, st_wt1;
    logic        pq_empty, pq_full, qh_ready, run_go;
    logic [2:0]  qh_d;
    logic        pq_pend [0:1];                              // a queued (not started) run of that block parity
    logic        ibc_buf, ibc_has_rf, ibc_acc; logic [2:0] ibc_seq;   // the intra block copy's strip: buffer, DDR part, its accept and sequence
    logic        blk_last_run_q, blk_last_par_q;            // the run thread started a block's last run (with its parity)
    // The chroma lane (K60-105, rtl/mc_lane.sv): the strips of a chroma plane go to a second fetch + filter with its own
    // run queue and write streams when the block has no overlapped-block pass, no inter-intra and no mask (those
    // read-modify-write what the plane's own prediction wrote, or blend outside the filter: such a block stays whole on
    // this lane) and is not an intra block copy. lb_ok is the block's rule, lb_req_valid the strip's request.
    logic        lb_ok, lb_req_valid, lb_acc, lb_start, lb_start_par, lb_done, lb_done_par, lb_v_active, lb_v_hold;
    logic [1:0]  lb_pend;
    logic [3:0]  lb_mc_pf; logic [5:0] lb_rf_pf;
    // The chroma write streams have one user at a time. This lane writes a chroma plane with a chroma run of its own
    // (ach_n: such runs started and not finished; their blend pipelines: out_drained) and with the transform FSM
    // (rs != R_IDLE); the chroma lane takes no run into its vertical side then (lb_v_hold), and a chroma run of this
    // lane and a transform block start only when the chroma lane's vertical side is empty (lb_v_active), as the
    // transform FSM and this lane's filter have always done with each other. A chroma run waiting at the head of this
    // lane's queue also holds the chroma lane, so that it gets its turn; it then waits only for the words the chroma
    // lane's vertical side has already taken (lb_v_writing), not for a run that waits between that filter's sides:
    // the hold keeps such a run where it is, and waiting for it stopped both lanes (nightly 2026-11-26,
    // mf_tall1c frame 2: an 8x8 chroma strip at the head of this lane, a held run pending in the chroma lane).
    logic [2:0]  ach_n;
    logic        ach_head;                                   // the head of this lane's queue is a chroma run
    logic        lb_v_writing;                               // the chroma lane's vertical side is on a run or its output FIFO holds words
    assign pq_n = pq_t - pq_h;
    assign pq_empty = (pq_n == 2'd0); assign pq_full = (pq_n == 2'd2);
    assign qh_d = done_cnt - pq_seq[pq_h[0]];
    assign qh_ready = !pq_has_rf[pq_h[0]] || pq_chase[pq_h[0]] || (qh_d == 3'd1) || (qh_d == 3'd2);
    // A run record is reused by the run after next (the one-bit tag), and the blend pipelines (OBMC, inter-intra, masked)
    // read the record of their words for a few cycles after the run's last word and its done. mc_filt's done comes one
    // cycle after the last word since the output FIFO (rung B), so a start right behind it took the record while those
    // words were still in the pipelines and they were written with the next run's plane and origin (2026-11-10, card
    // census 15: 30 Argon streams; test211 frame 1, the last two words of an inter-intra chroma run landed in the other
    // chroma plane). The start waits while words of the record it would take are still on their way.
    logic        rec_held;
    assign rec_held = (mc_out_valid || !out_drained) && (mc_out_tag == srun);
    assign run_go = !pq_empty && qh_ready && mc_h_ready && !run_v && !rec_held && !(ach_head && lb_v_writing);
    assign pq_pend[0] = (pq_n != 2'd0 && pq_par[pq_h[0]] == 1'b0) || (pq_n == 2'd2 && pq_par[!pq_h[0]] == 1'b0);
    assign pq_pend[1] = (pq_n != 2'd0 && pq_par[pq_h[0]] == 1'b1) || (pq_n == 2'd2 && pq_par[!pq_h[0]] == 1'b1);
    // Four run records (two from 2026-11-08 to 2026-11-23; mc_filt allows four runs alive): mc_filt overlaps the horizontal pass of run n + 1 with the vertical pass of run n, so a
    // start may come while the previous run still outputs. The record of a start goes to rq_*[srun]; the output path reads
    // r_* = the record of the run whose outputs arrive (mc_out_tag, which mc_filt returns with every output word).
    // Between runs the tag keeps the last run's value, so the blend pipelines draining after its last word still see it
    // (the next run's first word comes at least 13 cycles later: the vertical drain and pipeline fill).
    logic [PXW-1:0] rq_px [0:3], rq_py [0:3], rq_bx [0:3], rq_by [0:3];
    logic [1:0]  rq_pl [0:3]; logic rq_sx [0:3], rq_sy [0:3], rq_l [0:3];
    logic        rq_ob_active [0:3], rq_ob_pass [0:3]; logic [5:0] rq_ob_mlen [0:3];
    logic        rq_ii_active [0:3], rq_ii_wedge [0:3]; logic [3:0] rq_ii_mode [0:3]; logic [2:0] rq_ii_lsh [0:3];
    logic        rq_mb_active [0:3], rq_mb_diff [0:3]; logic [3:0] rq_post [0:3]; logic rq_mask_type [0:3]; logic rq_par [0:3];
    logic [PXW-1:0] r_px, r_py, r_bx, r_by;                  // run record of the outputs: strip origin, plane block origin
    logic [1:0]  r_pl; logic r_sx, r_sy, r_l;
    logic        r_ob_active, r_ob_pass; logic [5:0] r_ob_mlen;
    logic        r_ii_active, r_ii_wedge; logic [3:0] r_ii_mode; logic [2:0] r_ii_lsh;
    logic        r_mb_active, r_mb_diff; logic [3:0] r_post;
    assign r_px = rq_px[mc_out_tag]; assign r_py = rq_py[mc_out_tag]; assign r_bx = rq_bx[mc_out_tag]; assign r_by = rq_by[mc_out_tag];
    assign r_pl = rq_pl[mc_out_tag]; assign r_sx = rq_sx[mc_out_tag]; assign r_sy = rq_sy[mc_out_tag]; assign r_l = rq_l[mc_out_tag];
    assign r_ob_active = rq_ob_active[mc_out_tag]; assign r_ob_pass = rq_ob_pass[mc_out_tag]; assign r_ob_mlen = rq_ob_mlen[mc_out_tag];
    assign r_ii_active = rq_ii_active[mc_out_tag]; assign r_ii_wedge = rq_ii_wedge[mc_out_tag]; assign r_ii_mode = rq_ii_mode[mc_out_tag]; assign r_ii_lsh = rq_ii_lsh[mc_out_tag];
    assign r_mb_active = rq_mb_active[mc_out_tag]; assign r_mb_diff = rq_mb_diff[mc_out_tag]; assign r_post = rq_post[mc_out_tag];
    logic r_mask_type; assign r_mask_type = rq_mask_type[mc_out_tag];
    logic [9:0]  mc_xf0, mc_yf0;                             // startX & 1023, startY & 1023 of the strip
    logic [2:0]  mc_mode;
    logic [135:0] mc_out_pair;                               // 2 lists x 4 lanes x 17-bit signed
    logic [6:0]  mc_out_x, mc_out_y; logic [47:0] mc_out_pix4; logic [3:0] mc_out_mask;
    logic [PXW-1:0] mc_ox; logic [1:0] mc_osh;              // output sample x, and its lane shift within the 4-group
    // OBMC (7.11.3.10, stage 2b.1): after a plane's own prediction, each overlap neighbour of b.obmc predicts a
    // (predW x predH) region with its own motion (single, through the same fetch / filter) and the frame memory is
    // read-modify-written: fb = Round2(m fb + (64 - m) pred, 6) with Obmc_Mask[predH][row] (above) / [predW][col] (left)
    logic        ob_active, ob_done, ob_pass;               // in an overlap prediction; both passes done for this plane; 0 above, 1 left
    logic [2:0]  ob_k;                                       // entry index within the pass
    logic [4:0]  mc_psz;                                     // the plane's block size (the above pass needs >= BLOCK_8X8)
    logic [5:0]  ob_mlen;                                    // mask length (predH above, predW left)
    logic        ob_rd_v, ob_rd2_v, ob_rd3_v, ob_wr_v;       // read-modify-write pipeline: A (read issued), A2, A3 (data lands: two-cycle read), B (write)
    logic [47:0] ob_a2_pix; logic [PXW-1:0] ob_a2_x, ob_a2_y; logic [3:0] ob_a2_be; logic [6:0] ob_a2_m [4];
    logic [PXW-1:0] ob_a3_x, ob_a3_y; logic [3:0] ob_a3_be; logic [6:0] ob_a3_m [4];
    logic [19:0] ob_a3_e [4];                                // (64 - m) a + 32 of the A3 group, formed a clock before the blend
    logic [47:0] ob_a_pix, ob_b_pix;
    logic [PXW-1:0] ob_a_x, ob_a_y, ob_b_x, ob_b_y;
    logic [3:0]  ob_a_be, ob_b_be;
    logic [6:0]  ob_a_m [4];                                 // per-lane mask values
    // Masked compound (7.11.3.12 - 7.11.3.14, stage 2b.2): the block's luma mask in 8 banks (row parity, x & 3) of 7 bits,
    // entry (y >> 1) * 32 + (x >> 2): luma reads one value per lane, 4:2:0 chroma averages the four luma values of its
    // 2x2 (two reads per bank), 4:2:2 the two of its row. WEDGE is filled from the master masks before the prediction,
    // DIFFWTD from the luma pair output as it is blended; list 1 of a masked block runs mc_filt in mode 4 (pair) and the
    // blend fb = clip(Round2(m p0 + (64 - m) p1, 6 + post)) happens here.
    // block RAM by attribute (K60-146): Vivado chose LUT RAM in one OOC and 16 RAMB18 in the next; OOC at the card's
    // generics: block 156,540 LUT, 140 tiles; distributed 162,393 LUT, 132 tiles (5,853 LUT for 8 tiles)
    logic        mk_we [8];
    logic [10:0] mk_waddr [8];
    logic [6:0]  mk_wdata [8];
    logic [10:0] mk_ra0 [8], mk_ra1 [8];                    // two read ports per bank
    logic [6:0]  mk_q0 [8], mk_q1 [8];
    logic        mb_active;                                  // the block is a masked compound (WEDGE / DIFFWTD)
    logic        mb_diff;                                    // DIFFWTD (else WEDGE)
    logic [6:0]  mk_x, mk_y;                                 // wedge fill position (luma, block-relative)
    logic [2:0]  mk_d;                                       // wedge master direction
    logic [5:0]  mk_xoff, mk_yoff;
    logic        mk_inv;
    logic        mk_hold;                                    // the fill's first write waits for the previous block's masked outputs
    assign mk_hold = (mk_x == 7'd0) && (mk_y == 7'd0) && !pred_done[!cur_par];
    logic        filt_free;                                  // no run in flight and the blend pipelines drained
    logic        mb_a_v, mb_b_v;                             // masked blend pipeline: A (the mask data lands, blend), B (write)
    assign out_drained = !ob_rd_v && !ob_rd2_v && !ob_rd3_v && !ob_wr_v && !mb_a_v && !mb_b_v;   // fm2: three read stages
    assign filt_free = !mc_busy && !run_v && out_drained;
    logic mc_tag_par;                                        // the block parity of the run being started (declared before its use:
    assign mc_tag_par = rq_par[mc_tag];                      // Vivado binds an identifier used before its declaration to an implicit net, Synth 8-6901)
    assign ach_head = !pq_empty && (pq_pl[pq_h[0]] != 2'd0);
    assign lb_v_writing = lb_mc_pf[1] || lb_mc_pf[3];
    assign lb_v_hold = ((rs != R_IDLE) && !tx_quiet) || (ach_n != 3'd0) || !out_drained || ach_head;
    // a run in its start cycle has left the queue (pq_pend) but is not counted yet (runs_started follows mc_start): without
    // the mc_start term the block read as landed for that one cycle, and the next block's wedge mask fill, which only
    // holds its first write, started under a queued inter-intra run of the previous block and overwrote its mask
    // (2026-11-09, Argon test6641 frame 1: the early block take puts the next block in B_MC_MASK at that moment)
    // (the chroma lane's runs count the same way: queued, starting, started and finished)
    assign pred_done[0] = (runs_started[0] == runs_done[0]) && out_drained && !pq_pend[0] && !(mc_start && (mc_tag_par == 1'b0)) && !lb_pend[0] && !(lb_start && (lb_start_par == 1'b0));
    assign pred_done[1] = (runs_started[1] == runs_done[1]) && out_drained && !pq_pend[1] && !(mc_start && (mc_tag_par == 1'b1)) && !lb_pend[1] && !(lb_start && (lb_start_par == 1'b1));
    logic blk_last_run, blk_ready_set;
    // the tracker: runs started per parity (with the start pulse), runs finished per parity (mc_filt done, the run's
    // record says which block); the block is ready once its last run has started and all of its runs are done
    always_ff @(posedge clk) begin
        if (rst) begin
            runs_started <= '{default: 8'd0}; runs_done <= '{default: 8'd0}; blk_last_started <= '{default: 1'b0}; blk_ready_q <= '{default: 1'b1};
        end else begin
            for (int p = 0; p < 2; p++) begin               // both lanes may start or finish a run of one parity in a cycle
                runs_started[p] <= runs_started[p] + 8'(mc_start && (mc_tag_par == 1'(p))) + 8'(lb_start && (lb_start_par == 1'(p)));
                runs_done[p] <= runs_done[p] + 8'(mc_done && (rq_par[mc_done_tag] == 1'(p))) + 8'(lb_done && (lb_done_par == 1'(p)));
            end
            if (blk_take) begin blk_ready_q[nb_par] <= 1'b0; blk_last_started[nb_par] <= 1'b0; end
            if (blk_last_run) blk_last_started[cur_par] <= 1'b1;
            if (blk_last_run_q) blk_last_started[blk_last_par_q] <= 1'b1;
            if (blk_ready_set) blk_ready_q[cur_par] <= 1'b1;
            for (int p = 0; p < 2; p++)
                if (blk_last_started[p] && pred_done[p] && !(blk_take && (1'(p) == nb_par))) blk_ready_q[p] <= 1'b1;
        end
    end
    logic [67:0] mb_a_p1;                                    // the A group's second predictions
    logic signed [17:0] mb_a_d [4];                          // and first - second of each lane, formed with the A register
    logic [PXW-1:0] mb_a_x, mb_a_y, mb_b_x, mb_b_y;
    logic [3:0]  mb_a_be, mb_b_be;
    logic [47:0] mb_b_pix;
    logic [3:0]  mc_post;                                    // InterPostRound of the block's compound prediction
    // One array per bank, each in its own generate scope (K60-184): as one two-dimensional array written and read in a
    // loop, the chip flow's front end took the eight banks for a 2 x 57,344-bit array read without a register
    // (114,688 flip-flops and their multiplexers); Vivado made block RAM of either form.
    generate for (genvar gk = 0; gk < 8; gk++) begin : g_mk
        (* ram_style = "block" *) logic [6:0] mem [0:2047];
        always_ff @(posedge clk) begin
            if (mk_we[gk]) mem[mk_waddr[gk]] <= mk_wdata[gk];
            mk_q0[gk] <= mem[mk_ra0[gk]];
            mk_q1[gk] <= mem[mk_ra1[gk]];
        end
    end endgenerate
    // Inter-intra (7.11.3.1 / 7.11.3.13, stage 2b.3): the plane's intra prediction (ipred through the transform flow with
    // a virtual transform record of the block size, written into the frame memory first), then the single inter
    // prediction blended in through the OBMC read-modify-write path: fb = Round2(m intra + (64 - m) inter, 6), m from
    // Ii_Weights_1d (sizeScale = 128 / max(w, h) of the plane block) or the wedge buffer (wedge_interintra)
    logic        ii_active, ii_wedge, ii_req, ii_done;
    logic [1:0]  ii_pl;
    logic [PXW-1:0] ii_x, ii_y;
    logic [4:0]  ii_txsz;
    logic [3:0]  ii_mode;                                    // ipred mode: DC 0, V 1, H 2, SMOOTH 9
    logic [2:0]  ii_lsh;                                     // log2(sizeScale)
    function automatic logic [2:0] ii_scale_shift(input logic [7:0] w, input logic [7:0] h);   // log2(128 / max(w, h))
        logic [7:0] m;
        m = (w > h) ? w : h;
        if (m >= 8'd128) return 3'd0;
        if (m >= 8'd64) return 3'd1;
        if (m >= 8'd32) return 3'd2;
        if (m >= 8'd16) return 3'd3;
        if (m >= 8'd8) return 3'd4;
        if (m >= 8'd4) return 3'd5;
        return 3'd6;
    endfunction
    function automatic logic [6:0] diff_mask(input logic signed [16:0] p0, input logic signed [16:0] p1, input logic [3:0] bd,
                                             input logic [3:0] post, input logic mtype);
        logic signed [17:0] d;
        logic [17:0] a;
        logic [6:0] m;
        d = 18'(p0) - 18'(p1);
        a = (d < 0) ? 18'(-d) : 18'(d);
        a = (a + (18'd1 << (bd - 4'd8 + post - 4'd1))) >> (bd - 4'd8 + post);         // Round2(diff, bd - 8 + post)
        m = (a[17:4] + 14'd38 > 14'd64) ? 7'd64 : 7'(a[17:4] + 14'd38);                // clip3(0, 64, 38 + diff / 16)
        return mtype ? 7'd64 - m : m;
    endfunction
    function automatic logic [6:0] obmc_mask(input logic [5:0] len, input logic [5:0] i);
        case (len)
            6'd2:  return (i == 0) ? 7'd45 : 7'd64;
            6'd4:  case (i) 6'd0: return 7'd39; 6'd1: return 7'd50; 6'd2: return 7'd59; default: return 7'd64; endcase
            6'd8:  case (i) 6'd0: return 7'd36; 6'd1: return 7'd42; 6'd2: return 7'd48; 6'd3: return 7'd53; 6'd4: return 7'd57; 6'd5: return 7'd61; default: return 7'd64; endcase
            6'd16: case (i) 6'd0: return 7'd34; 6'd1: return 7'd37; 6'd2: return 7'd40; 6'd3: return 7'd43; 6'd4: return 7'd46; 6'd5: return 7'd49;
                            6'd6: return 7'd52; 6'd7: return 7'd54; 6'd8: return 7'd56; 6'd9: return 7'd58; 6'd10: return 7'd60; 6'd11: return 7'd61; default: return 7'd64; endcase
            default: case (i) 6'd0: return 7'd33; 6'd1: return 7'd35; 6'd2: return 7'd36; 6'd3: return 7'd38; 6'd4: return 7'd40; 6'd5: return 7'd41; 6'd6: return 7'd43;
                              6'd7: return 7'd44; 6'd8: return 7'd45; 6'd9: return 7'd47; 6'd10: return 7'd48; 6'd11: return 7'd50; 6'd12: return 7'd51; 6'd13: return 7'd52;
                              6'd14: return 7'd53; 6'd15: return 7'd55; 6'd16: return 7'd56; 6'd17: return 7'd57; 6'd18: return 7'd58; 6'd19: return 7'd59;
                              6'd20: return 7'd60; 6'd21: return 7'd60; 6'd22: return 7'd61; 6'd23: return 7'd62; default: return 7'd64; endcase
        endcase
    endfunction
    logic        pw_we, pw_buf, pw_list; logic [6:0] pw_row; logic [4:0] pw_w4;
    logic [((HW8 != 0) ? 3 : 2)-1:0] pw_n, rf_pw_n; logic [((HW8 != 0) ? 32 : 16)*12-1:0] pw_dq, rf_pw_dq;   // ref_fetch writes up to four words a cycle (2026-11-23; HW8: eight); the ring loader single words

`ifndef SYNTHESIS
    // sim only: runs started on each lane (the test prints the last line: is the chroma lane in use?)
    int lane_runs [2];
    always_ff @(posedge clk) begin
        if (rst) lane_runs <= '{default: 0};
        else begin
            if (mc_start) lane_runs[0] <= lane_runs[0] + 1;
            if (lb_start) lane_runs[1] <= lane_runs[1] + 1;
            if (lb_start && (lane_runs[1] % 1000) == 0) $display("[lane] t=%0t runs started: lane A %0d, chroma lane %0d", $time, lane_runs[0], lane_runs[1]);
        end
    end
`endif
    assign lb_ok = (mc_pl != 2'd0) && !mc_ibc && (b.motion_mode != 2'd1) && !ii_active && !mb_active && !ob_active;
    generate if (1) begin : g_inter
    // the two lanes' reference fetches share the read master (rtl/rf_axi_mux.sv): lane 0 this module's, lane 1 the chroma lane's;
    // with RCH2 each has its own (K60-162): lane 0 m_axi_*, lane 1 m_axi2_*, no mux and no register stage between
    logic [39:0] la_araddr [2]; logic [7:0] la_arlen [2]; logic [1:0] la_arvalid, la_arready, la_rvalid;
    logic [2:0] lb_arsize; logic [1:0] lb_arburst; logic [3:0] lb_arcache; logic [2:0] lb_arprot; logic lb_rready;   // as lane 0's (constants)
    logic [511:0] lb_rdata; logic [1:0] lb_rresp; logic lb_rlast;                                                    // lane 1's read data
    if (RCH2 == 0) begin : g_rmux
        rf_axi_mux u_rmux (.clk, .rst, .s_araddr(la_araddr), .s_arlen(la_arlen), .s_arvalid(la_arvalid), .s_arready(la_arready), .s_rvalid(la_rvalid),
            .m_araddr(m_axi_araddr), .m_arlen(m_axi_arlen), .m_arvalid(m_axi_arvalid), .m_arready(m_axi_arready), .m_rlast(m_axi_rlast), .m_rvalid(m_axi_rvalid));
        assign lb_rdata = m_axi_rdata; assign lb_rresp = m_axi_rresp; assign lb_rlast = m_axi_rlast;
        assign m_axi2_araddr = '0; assign m_axi2_arlen = '0; assign m_axi2_arsize = '0; assign m_axi2_arburst = '0;
        assign m_axi2_arcache = '0; assign m_axi2_arprot = '0; assign m_axi2_arvalid = 1'b0; assign m_axi2_rready = 1'b0;
    end else begin : g_rch2
        assign m_axi_araddr = la_araddr[0]; assign m_axi_arlen = la_arlen[0]; assign m_axi_arvalid = la_arvalid[0];
        assign la_arready[0] = m_axi_arready; assign la_rvalid[0] = m_axi_rvalid;
        assign m_axi2_araddr = la_araddr[1]; assign m_axi2_arlen = la_arlen[1]; assign m_axi2_arvalid = la_arvalid[1];
        assign la_arready[1] = m_axi2_arready; assign la_rvalid[1] = m_axi2_rvalid;
        assign m_axi2_arsize = lb_arsize; assign m_axi2_arburst = lb_arburst; assign m_axi2_arcache = lb_arcache; assign m_axi2_arprot = lb_arprot;
        assign m_axi2_rready = lb_rready;
        assign lb_rdata = m_axi2_rdata; assign lb_rresp = m_axi2_rresp; assign lb_rlast = m_axi2_rlast;
    end
    mc_lane #(.PW(12), .PXW(PXW), .FBX(FBX), .FBY(FBY), .RING(REF_RING), .HW8(HW8), .PK10(PK10)) u_lb (.clk, .rst, .bit_depth(hdr.bit_depth),
        .req_valid(lb_req_valid), .req_acc(lb_acc), .req_lst(rf_lst), .req_fmt16(ref_fmt16), .req_pk10(ref_pk10), .req_base(rf_base), .req_stride(rf_stride), .req_lastx(rf_lastx), .req_lasty(rf_lasty),
        .req_x0(rf_x0), .req_y0(rf_y0), .req_w(rf_w), .req_h(rf_h), .req_r_lo(rf_r_lo), .req_r_hi(rf_r_hi),
        .q_chase(mc_warp || ((sc_xs == 12'd1024) && (sc_ys == 12'd1024))), .q_trim(mc_trim), .q_warp(mc_warp), .q_sw(mc_sw), .q_sh(mc_sh), .q_i0(u_i0), .q_i1(u_i1),
        .q_xf0(mc_xf0), .q_yf0(mc_yf0), .q_xs(sc_xs), .q_ys(sc_ys), .q_wa(w_al[mc_l]), .q_wb(w_be[mc_l]), .q_wg(w_ga[mc_l]), .q_wd(w_de[mc_l]), .q_wsx(mc_wsx), .q_wsy(mc_wsy),
        .q_mode(mc_mode), .q_wt0(mc_wt0), .q_wt1(mc_wt1), .q_px(mc_px), .q_py(mc_py), .q_pl(mc_pl), .q_par(cur_par),
        .start(lb_start), .start_par(lb_start_par), .done(lb_done), .done_par(lb_done_par), .pend(lb_pend), .v_hold(lb_v_hold), .v_active(lb_v_active), .err(lb_err),
        .mc_pf(lb_mc_pf), .rf_pf(lb_rf_pf),
        .w_we(fb4c_we), .w_plane(fb4c_plane), .w_x(fb4c_x), .w_y(fb4c_y), .w_data(fb4c_wdata), .w_be(fb4c_be), .wb_we(fb4d_we), .wb_x(fb4d_x), .wb_data(fb4d_wdata),
        .m_axi_araddr(la_araddr[1]), .m_axi_arlen(la_arlen[1]), .m_axi_arsize(lb_arsize), .m_axi_arburst(lb_arburst), .m_axi_arcache(lb_arcache), .m_axi_arprot(lb_arprot),
        .m_axi_arvalid(la_arvalid[1]), .m_axi_arready(la_arready[1]), .m_axi_rdata(lb_rdata), .m_axi_rresp(lb_rresp), .m_axi_rlast(lb_rlast), .m_axi_rvalid(la_rvalid[1]), .m_axi_rready(lb_rready));
    logic rf_pw_we, ff_pw_we, rf_pw_list, ff_pw_list; logic [6:0] rf_pw_row, ff_pw_row; logic [4:0] rf_pw_w4, ff_pw_w4; logic [47:0] ff_pw_d4;
    logic rf_pw_buf; logic [1:0] mc_buf_busy;
    assign pw_we = rf_pw_we || ff_pw_we;
    assign pw_buf = ff_pw_we ? ibc_buf : rf_pw_buf;                 // ref_fetch names its buffer per request; the ring loader writes the copy's
    assign pw_list = ff_pw_we ? ff_pw_list : rf_pw_list; assign pw_row = ff_pw_we ? ff_pw_row : rf_pw_row;
    assign pw_w4 = ff_pw_we ? ff_pw_w4 : rf_pw_w4; assign pw_dq = ff_pw_we ? (((HW8 != 0) ? 32 : 16)*12)'(ff_pw_d4) : rf_pw_dq;
    assign pw_n = ff_pw_we ? '0 : rf_pw_n;
    ref_fetch #(.PW(12), .RING(REF_RING), .HW8(HW8), .PK10(PK10)) u_rf (.clk, .rst,
        .req_valid(rf_req_valid && !pq_full), .req_ready(rf_req_ready), .req_lst(rf_lst), .req_fmt16(mc_ibc ? cur_fmt16 : ref_fmt16),
        .req_pk10(mc_ibc ? cur_pk10 : ref_pk10), .req_base(rf_base),
        .req_stride(rf_stride), .req_lastx(rf_lastx), .req_lasty(rf_lasty), .req_x0(rf_x0), .req_y0(rf_y0),
        .req_w(rf_w), .req_h(rf_h), .req_r_lo(rf_r_lo), .req_r_hi(rf_r_hi), .req_trim_x(mc_trim[0]), .req_buf(pbuf), .req_seq(acc_cnt), .chase_v(mc_h_chase), .chase_seq(mc_h_seq),
        .buf_busy(mc_buf_busy), .done(rf_done), .err(rf_err), .perf_flags(rf_pf),
        .m_axi_araddr(la_araddr[0]), .m_axi_arlen(la_arlen[0]), .m_axi_arsize, .m_axi_arburst, .m_axi_arcache, .m_axi_arprot, .m_axi_arvalid(la_arvalid[0]), .m_axi_arready(la_arready[0]),
        .m_axi_rdata, .m_axi_rresp, .m_axi_rlast, .m_axi_rvalid(la_rvalid[0]), .m_axi_rready,
        .patch_we(rf_pw_we), .patch_buf(rf_pw_buf), .patch_list(rf_pw_list), .patch_seq(rf_pw_seq), .patch_row(rf_pw_row), .patch_w4(rf_pw_w4), .patch_n(rf_pw_n), .patch_dq(rf_pw_dq));
    fb_fetch #(.PW(12), .FBX(FBX), .FBY(FBY)) u_ff (.clk, .rst,
        .req_valid(ff_req_valid), .req_ready(ff_req_ready), .req_lst(rf_lst), .req_plane(mc_pl), .req_lastx(rf_lastx), .req_lasty(rf_lasty),
        .req_x0(rf_x0), .req_y0(rf_y0), .req_w(rf_w), .req_r_lo(ff_r_lo), .req_r_hi(ff_r_hi), .done(ff_done),
        .fb_re(ff_fb_re), .fb_plane(ff_fb_plane), .fb_x(ff_fb_x), .fb_y(ff_fb_y), .fb_rdata4,
        .patch_we(ff_pw_we), .patch_list(ff_pw_list), .patch_row(ff_pw_row), .patch_w4(ff_pw_w4), .patch_d4(ff_pw_d4));
    mc_filt #(.PW(12), .HW8(HW8)) u_mc (.clk, .rst,
        .patch_we(pw_we), .patch_buf(pw_buf), .patch_list(pw_list), .patch_seq(rf_pw_seq), .patch_row(pw_row), .patch_w4(pw_w4), .patch_n(pw_n), .patch_dq(pw_dq),
        .start(mc_start), .run_tag(mc_tag), .lst(st_l), .rbuf(run_buf), .chase(st_chase), .run_seq(st_seq), .trim(st_trim), .h_chase(mc_h_chase), .h_seq(mc_h_seq),
        .w(st_sw), .h(st_sh), .interp_x(st_i1), .interp_y(st_i0),
        .x_frac0(st_xf0), .y_frac0(st_yf0), .x_step(st_xs), .y_step(st_ys),
        .warp(st_warp), .w_alpha(st_wa), .w_beta(st_wb), .w_gamma(st_wg), .w_delta(st_wd), .w_sx4(st_wsx), .w_sy4(st_wsy),
        .bit_depth(hdr.bit_depth), .mode(st_mode), .wt0(st_wt0), .wt1(st_wt1), .busy(mc_busy), .h_ready(mc_h_ready), .h_buf_busy(mc_buf_busy), .done(mc_done), .done_tag(mc_done_tag), .v_active(mc_v_active), .perf_flags(mc_pf), .v_hold((rs != R_IDLE) && !tx_quiet),
        .out_wait(!out_drained), .out_valid(mc_out_valid), .out_tag(mc_out_tag), .out_x(mc_out_x), .out_y(mc_out_y), .out_pix4(mc_out_pix4), .out_mask(mc_out_mask), .out_pair(mc_out_pair),
        .direct(mc_direct), .out_valid_b(mc_out_valid_b), .out_pix4_b(mc_out_pix4_b),
        .wide(mc_wide), .out_wide(mc_out_wide), .out_n(mc_out_n), .out_pix16(mc_out_pix16));
    end else begin : g_nointer
        assign rf_req_ready = 1'b1; assign rf_done = 1'b0; assign rf_err = 1'b0;
        assign ff_req_ready = 1'b1; assign ff_done = 1'b0; assign ff_fb_re = 1'b0; assign ff_fb_plane = 2'd0; assign ff_fb_x = '0; assign ff_fb_y = '0;
        assign m_axi_araddr = '0; assign m_axi_arlen = '0; assign m_axi_arsize = '0; assign m_axi_arburst = '0;
        assign m_axi_arcache = '0; assign m_axi_arprot = '0; assign m_axi_arvalid = 1'b0; assign m_axi_rready = 1'b0;
        assign m_axi2_araddr = '0; assign m_axi2_arlen = '0; assign m_axi2_arsize = '0; assign m_axi2_arburst = '0;
        assign m_axi2_arcache = '0; assign m_axi2_arprot = '0; assign m_axi2_arvalid = 1'b0; assign m_axi2_rready = 1'b0;
        assign pw_we = 1'b0; assign pw_buf = 1'b0; assign pw_list = 1'b0; assign pw_row = '0; assign pw_w4 = '0; assign pw_n = '0; assign pw_dq = '0;
        assign lb_acc = 1'b0; assign lb_start = 1'b0; assign lb_start_par = 1'b0; assign lb_done = 1'b0; assign lb_done_par = 1'b0; assign lb_v_active = 1'b0; assign lb_err = 1'b0;
        assign lb_pend = '0; assign lb_mc_pf = '0; assign lb_rf_pf = '0; assign fb4c_we = 1'b0; assign fb4c_plane = '0; assign fb4c_x = '0; assign fb4c_y = '0; assign fb4c_wdata = '0; assign fb4c_be = '0;
        assign fb4d_we = 1'b0; assign fb4d_x = '0; assign fb4d_wdata = '0;
        assign mc_busy = 1'b0; assign mc_h_ready = 1'b1; assign mc_done = 1'b0; assign mc_done_tag = 2'd0; assign mc_v_active = 1'b0; assign mc_out_valid = 1'b0; assign mc_out_valid_b = 1'b0; assign mc_out_pix4_b = '0; assign mc_out_wide = 1'b0; assign mc_out_n = '0; assign mc_out_pix16 = '0; assign mc_out_tag = 2'd0; assign mc_out_x = '0; assign mc_out_y = '0;
        assign mc_out_pix4 = '0; assign mc_out_mask = '0; assign mc_out_pair = '0; assign mc_pf = '0; assign rf_pf = '0;
    end endgenerate

    // 7.11.3.15 distance weights: {BckWeight (list 1), FwdWeight (list 0)} from the order-hint distances
    function automatic int rel_dist(input ihdr_t ih, input logic [7:0] oa, input logic [7:0] ob);
        int diff, m;
        if (!ih.enable_order_hint) return 0;
        diff = int'(oa) - int'(ob);
        m = 1 << (int'(ih.order_hint_bits) - 1);
        return (diff & (m - 1)) - (diff & m);
    endfunction
    // The distance weights (7.11.3.15) in two cycles: dist_abs (the relative distance of each reference, absolute,
    // clamped) is registered at B_MC_INIT, dist_weights (the ordered compares and the table) the cycle after; the
    // filter latches the weights at its start, many cycles later. In one cycle, from the block record's ref0 through
    // the order-hint pick, the differences, the products and the compares into the filter's weight register was 31
    // logic levels (-0.68 ns at 100 MHz routed).
    function automatic logic [4:0] dist_abs(input ihdr_t ih, input logic [3:0] r);
        int dd;
        dd = rel_dist(ih, ih.order_hints[8 * (int'(r) - 1) +: 8], ih.order_hint);
        if (dd < 0) dd = -dd;
        if (dd > 31) dd = 31;
        return 5'(dd);
    endfunction
    function automatic logic [9:0] dist_weights(input logic [4:0] dist0, input logic [4:0] dist1);
        int d0, d1, i, c0, c1;
        logic order, found;
        logic [4:0] qdw [4][2];
        logic [4:0] qdl [4][2];
        qdw = '{'{5'd2, 5'd3}, '{5'd2, 5'd5}, '{5'd2, 5'd7}, '{5'd1, 5'd31}};
        qdl = '{'{5'd9, 5'd7}, '{5'd11, 5'd5}, '{5'd12, 5'd4}, '{5'd13, 5'd3}};
        d0 = int'(dist1); d1 = int'(dist0);
        order = (d0 <= d1);
        i = 3; found = 1'b0;
        if (d0 != 0 && d1 != 0)
            for (int k = 0; k < 3; k++)
                if (!found) begin
                    c0 = int'(qdw[k][order]); c1 = int'(qdw[k][!order]);
                    if (order ? (d0 * c0 > d1 * c1) : (d0 * c0 < d1 * c1)) begin i = k; found = 1'b1; end
                end
        return {qdl[i][!order], qdl[i][order]};
    endfunction
    function automatic logic [1:0] gm_type_of(input ihdr_t ih, input logic [3:0] r);
        return ih.gm_type[2 * (int'(r) - 1) +: 2];
    endfunction

    logic [MIW-1:0] sb_r, sb_c;
    logic [5:0] sb_size4;
    logic [11:0] pix_max;
    logic [7:0]  nb_ay, nb_ly, nb_auv, nb_luv;
    logic [5:0]  wr_i;                                     // row counter for the map write
    logic        wr_j;                                     // word half
    logic [MIW-1:0] a_r_uv, a_c_uv, l_r_uv, l_c_uv;           // 7.11.2.8 chroma neighbour positions
    always_comb begin
        a_r_uv = b.r - MIW'(1); a_c_uv = b.c;
        if (hdr.ssx && !b.c[0]) a_c_uv = b.c + MIW'(1);
        if (hdr.ssy && b.r[0]) a_r_uv = b.r - MIW'(2);
        l_r_uv = b.r; l_c_uv = b.c - MIW'(1);
        if (hdr.ssx && b.c[0]) l_c_uv = b.c - MIW'(2);
        if (hdr.ssy && !b.r[0]) l_r_uv = b.r + MIW'(1);
    end
    logic [5:0] wr_n;
    assign wr_n = (bw4 > 6'd16) ? 6'd16 : bw4;
    // read address by state: each state's read lands in mm_rdata during the next state
    always_comb begin
        case (bst)
            B_FT0: mm_addr = mm_index(b.r - MIW'(1), b.c);
            B_FT1: mm_addr = mm_index(b.r, b.c - MIW'(1));
            B_FT2: mm_addr = mm_index(a_r_uv, a_c_uv);
            B_FT3: mm_addr = mm_index(l_r_uv, l_c_uv);
            B_FT4: mm_addr = mm_index(b.r, b.c);
            B_WR_W: mm_addr = (bw4 > 6'd16 && !wr_j) ? mm_index(b.r + MIW'(wr_i), b.c + MIW'(16)) : mm_index(b.r + MIW'(wr_i) + MIW'(1), b.c);
            default: mm_addr = mm_index(b.r + MIW'(wr_i), b.c + (wr_j ? MIW'(16) : MIW'(0)));   // B_WR: the word being merged
        endcase
    end

    assign mi_blk_r = b.r; assign mi_blk_c = b.c; assign mi_blk_bw4 = bw4; assign mi_blk_bh4 = bh4;
    // cdef_idx bookkeeping: clear on sb_start (uses sb_r/sb_c), set with the block record (superblock-relative units)
    logic [MIW-1:0] sb_mask;
    assign sb_mask = hdr.sb128 ? ~MIW'(31) : ~MIW'(15);
    // A superblock start has two halves. The cdef_idx clear belongs to the block FSM's side (the block record sets
    // the units after it) and is done early when the next block is taken across the start (nb_sb_ack); the BlockDecoded
    // reset belongs to the transform FSM and stays with the event at the head (sb_start), where it then no longer waits
    // for the block FSM.
    logic sb_clr;
    assign sb_clr = sb_start && !ev_sb_early;
    assign mi_cd_clr = sb_clr || nb_sb_ack;
    assign mi_cd_row64 = nb_sb_ack ? SBW'(nb_sb_r >> 4) : sb_clr ? SBW'(sb_r >> 4) : SBW'((b.r & sb_mask) >> 4);
    assign mi_cd_col64 = nb_sb_ack ? SBW'(nb_sb_c >> 4) : sb_clr ? SBW'(sb_c >> 4) : SBW'((b.c & sb_mask) >> 4);
    assign mi_cd_mask = hdr.sb128 ? b.cdef_units : 4'b0001;
    assign mi_cd_idx = b.cdef_idx;
    assign mi_blk_data = '{bsize: b.bsize, skip: b.skip, seg: b.seg, delta_lf: b.delta_lf, ref0: 3'(b.ref0),
                           mode_type: (b.ymode >= 5'd13 && b.ymode != 5'd15 && b.ymode != 5'd23)};   // 7.14.4 modeType
    always_ff @(posedge clk) begin
        mm_we <= 1'b0; mi_blk_we <= 1'b0; mi_cd_we <= 1'b0; mc_start <= 1'b0; ii_req <= 1'b0; blk_last_run <= 1'b0; blk_ready_set <= 1'b0; blk_last_run_q <= 1'b0;
        if (mc_busy) run_v <= 1'b0;
        if (rf_done) done_cnt <= done_cnt + 3'd1;
        ach_n <= ach_n + 3'(run_go && ach_head) - 3'(mc_done && (rq_pl[mc_done_tag] != 2'd0));
        if (!rst && run_go) begin
            // the run thread: the oldest queued run's patch is in and the horizontal side is free; mc_filt samples st_* with
            // mc_start next cycle, the output path reads the record rq_*[srun] (as before)
            mc_start <= 1'b1; run_v <= 1'b1; mc_tag <= srun; srun <= srun + 2'd1;
            mc_direct <= !pq_ob_active[pq_h[0]] && !pq_ii_active[pq_h[0]] && !pq_mb_active[pq_h[0]]; run_buf <= pq_buf[pq_h[0]];
            // wide: the strip starts on a group and its widest entry (four words, or all of a strip under 16 wide) ends
            // inside the aligned run of 16 it starts in
            mc_wide <= (pq_px[pq_h[0]][1:0] == 2'd0)
                       && ((pq_sw[pq_h[0]] >= 7'd13) ? (pq_px[pq_h[0]][3:2] == 2'd0) : (3'(pq_px[pq_h[0]][3:2]) + 3'((pq_sw[pq_h[0]] + 7'd3) >> 2) <= 3'd4));
            st_chase <= pq_chase[pq_h[0]]; st_seq <= pq_seq[pq_h[0]]; st_trim <= pq_trim[pq_h[0]];
            st_l <= pq_l[pq_h[0]]; st_warp <= pq_warp[pq_h[0]]; st_sw <= pq_sw[pq_h[0]]; st_sh <= pq_sh[pq_h[0]];
            st_i0 <= pq_i0[pq_h[0]]; st_i1 <= pq_i1[pq_h[0]]; st_xf0 <= pq_xf0[pq_h[0]]; st_yf0 <= pq_yf0[pq_h[0]]; st_xs <= pq_xs[pq_h[0]]; st_ys <= pq_ys[pq_h[0]];
            st_wa <= pq_wa[pq_h[0]]; st_wb <= pq_wb[pq_h[0]]; st_wg <= pq_wg[pq_h[0]]; st_wd <= pq_wd[pq_h[0]]; st_wsx <= pq_wsx[pq_h[0]]; st_wsy <= pq_wsy[pq_h[0]];
            st_mode <= pq_mode[pq_h[0]]; st_wt0 <= pq_wt0[pq_h[0]]; st_wt1 <= pq_wt1[pq_h[0]];
            rq_px[srun] <= pq_px[pq_h[0]]; rq_py[srun] <= pq_py[pq_h[0]]; rq_bx[srun] <= pq_bx[pq_h[0]]; rq_by[srun] <= pq_by[pq_h[0]]; rq_pl[srun] <= pq_pl[pq_h[0]];
            rq_sx[srun] <= pq_sx[pq_h[0]]; rq_sy[srun] <= pq_sy[pq_h[0]]; rq_l[srun] <= pq_l[pq_h[0]];
            rq_ob_active[srun] <= pq_ob_active[pq_h[0]]; rq_ob_pass[srun] <= pq_ob_pass[pq_h[0]]; rq_ob_mlen[srun] <= pq_ob_mlen[pq_h[0]];
            rq_ii_active[srun] <= pq_ii_active[pq_h[0]]; rq_ii_wedge[srun] <= pq_ii_wedge[pq_h[0]]; rq_ii_mode[srun] <= pq_ii_mode[pq_h[0]]; rq_ii_lsh[srun] <= pq_ii_lsh[pq_h[0]];
            rq_mb_active[srun] <= pq_mb_active[pq_h[0]]; rq_mb_diff[srun] <= pq_mb_diff[pq_h[0]]; rq_post[srun] <= pq_post[pq_h[0]]; rq_mask_type[srun] <= pq_mask_type[pq_h[0]]; rq_par[srun] <= pq_par[pq_h[0]];
            if (pq_last[pq_h[0]]) begin blk_last_run_q <= 1'b1; blk_last_par_q <= pq_par[pq_h[0]]; end
            pq_h <= pq_h + 2'd1;
        end
        if (rst) begin
            bst <= B_IDLE; mc_unsup <= 1'b0; rf_req_valid <= 1'b0; run_v <= 1'b0; pbuf <= 1'b0; srun <= 2'd0; mc_tag <= 2'd0; cur_par <= 1'b0;
            ff_req_valid <= 1'b0; ff_pend <= 1'b0; rf_wait <= 1'b0; ff_wait <= 1'b0; mc_ibc <= 1'b0;
            acc_cnt <= 3'd0; done_cnt <= 3'd0; pq_h <= 2'd0; pq_t <= 2'd0; ibc_acc <= 1'b0; ibc_has_rf <= 1'b0; pq_last <= '{default: 1'b0};
            lb_req_valid <= 1'b0; ach_n <= 3'd0;
            ws_start <= 1'b0;                                // a reset between the start and its clear left warp_setup a stale start (2026-10-30 audit)
        end else if (int'(bst) >= int'(B_MC_INIT)) begin
            // motion compensation states (inter blocks)
            case (bst)
                // ---- inter prediction (stage 2a): see the declarations above
                B_MC_INIT: if (!b.intrabc || (rs == R_IDLE && pred_done[!cur_par] && !tx_pending_other)) begin   // a block copy reads the current frame
                    logic comp;
                    comp = !b.intrabc && (b.ref1 >= 4'd1) && (b.ref1 <= 4'd7);
                    mc_comp <= comp; mc_ibc <= b.intrabc;
                    mc_bmode <= (b.compound_type == 3'd4) ? 2'd3 : 2'd2;
                    dw_d0 <= dist_abs(ihdr, b.ref0); dw_d1 <= dist_abs(ihdr, b.ref1);   // mc_wt0 / mc_wt1 follow a cycle later
                    if (comp && b.compound_type == 3'd3) mc_unsup <= 1'b1;
                    // warp candidates (7.11.3.1): LOCALWARP (list 0), or GLOBALMV / GLOBAL_GLOBALMV with a non-translational
                    // gm_type and an unscaled reference; never with force_integer_mv. warp_setup settles the validity.
                    w_cand[0] <= !b.intrabc && !ihdr.force_integer_mv && (b.motion_mode == 2'd2
                                 || ((b.ymode == 5'd15 || b.ymode == 5'd23) && gm_type_of(ihdr, b.ref0) > 2'd1 && !ihdr.ref_scaled[int'(b.ref0) - 1]));
                    w_cand[1] <= !ihdr.force_integer_mv && comp
                                 && (b.ymode == 5'd15 || b.ymode == 5'd23) && gm_type_of(ihdr, b.ref1) > 2'd1 && !ihdr.ref_scaled[int'(b.ref1) - 1];
                    wl <= 1'b0; w_use[0] <= 1'b0; w_use[1] <= 1'b0;
                    mc_pl <= 2'd0; ob_active <= 1'b0; ob_done <= 1'b0; mb_active <= 1'b0;
                    ii_active <= b.interintra && !b.intrabc; ii_wedge <= b.interintra && !b.intrabc && b.wedge_interintra;
                    ii_mode <= (b.interintra_mode == 2'd0) ? 4'd0 : (b.interintra_mode == 2'd1) ? 4'd1 : (b.interintra_mode == 2'd2) ? 4'd2 : 4'd9;
                    mc_post <= 4'd14 - ((hdr.bit_depth == 4'd12) ? 4'd5 : 4'd3) - 4'd7;        // compound: InterRound1 = 7
                    if ((comp && (b.compound_type == 3'd0 || b.compound_type == 3'd1)) || (b.interintra && !b.intrabc && b.wedge_interintra)) begin
                        logic [10:0] cb;
                        logic [1:0] shape;
                        logic [7:0] bw, bh;
                        mb_active <= comp; mb_diff <= comp && (b.compound_type == 3'd1);
                        bw = 8'(num4x4w(b.bsize)) << 2; bh = 8'(num4x4h(b.bsize)) << 2;
                        shape = (bh4 > bw4) ? 2'd0 : (bh4 < bw4) ? 2'd1 : 2'd2;
                        cb = wedge_codebook(shape, b.wedge_index);
                        mk_d <= cb[10:8];
                        mk_xoff <= 6'(8'd32 - ((8'(cb[7:4]) * bw) >> 3)); mk_yoff <= 6'(8'd32 - ((8'(cb[3:0]) * bh) >> 3));
                        mk_inv <= (b.wedge_sign != wedge_flip(b.bsize, b.wedge_index));
                        mk_x <= 7'd0; mk_y <= 7'd0;
                        after_wset <= ((comp && b.compound_type == 3'd0) || (b.interintra && !b.intrabc && b.wedge_interintra)) ? B_MC_MASK : B_MC_PL;
                    end else after_wset <= B_MC_PL;
                    bst <= B_MC_WSET;
                end
                B_MC_WSET: begin                                                     // warp parameters of list wl, if a candidate
                    if (w_cand[wl]) begin
                        ws_start <= 1'b1; ws_mode <= !(wl == 1'b0 && b.motion_mode == 2'd2);
                        bst <= B_MC_WSET_W;
                    end else if (wl) bst <= after_wset;
                    else wl <= 1'b1;
                end
                B_MC_WSET_W: begin
                    ws_start <= 1'b0;
                    if (ws_done) begin
                        w_use[wl] <= ws_valid;
                        for (int j = 0; j < 6; j++) w_p[wl][j] <= 24'(signed'(ws_p[24 * j +: 24]));
                        w_al[wl] <= ws_alpha; w_be[wl] <= ws_beta; w_ga[wl] <= ws_gamma; w_de[wl] <= ws_delta;
                        if (wl) bst <= after_wset;
                        else begin wl <= 1'b1; bst <= B_MC_WSET; end
                    end
                end
                B_MC_MASK: if (!mk_hold) begin
                    // the wedge mask of the block, four luma samples a cycle (wedge blocks are at most 32 x 32); the first write
                    // waits for the previous block's masked outputs (mk_hold: the bank addresses are block-relative)
                    if (mk_x + 7'd4 < (8'(num4x4w(b.bsize)) << 2)) mk_x <= mk_x + 7'd4;
                    else begin mk_x <= 7'd0; if (mk_y + 7'd1 < (8'(num4x4h(b.bsize)) << 2)) mk_y <= mk_y + 7'd1; else bst <= B_MC_PL; end
                end
                B_MC_PL: begin
                    logic sx, sy;
                    logic [4:0] psz;
                    logic cmv_units;
                    sx = (mc_pl != 2'd0) && hdr.ssx; sy = (mc_pl != 2'd0) && hdr.ssy;
                    psz = subsampled_size(b.bsize, sx, sy);
                    mc_sx <= sx; mc_sy <= sy; mc_psz <= psz;
                    mc_pw <= 8'(num4x4w(psz)) << 2; mc_ph <= 8'(num4x4h(psz)) << 2;
                    mc_bx <= PXW'((PXW'(b.c) >> sx) << 2); mc_by <= PXW'((PXW'(b.r) >> sy) << 2);
                    // chroma of a sub-8x8 luma block: per-luma-4x4 units from b.cmv unless someUseIntra
                    cmv_units = (mc_pl != 2'd0) && ((bw4 == 6'd1 && hdr.ssx) || (bh4 == 6'd1 && hdr.ssy)) && !b.cmv_intra && !b.intrabc;
                    mc_cmv <= cmv_units;
                    if (cmv_units) begin
                        mc_uw <= (8'(num4x4w(b.bsize)) << 2) >> sx; mc_uh <= (8'(num4x4h(b.bsize)) << 2) >> sy;
                        mc_uc <= (bw4 == 6'd1 && hdr.ssx) ? 2'd2 : 2'd1; mc_ur <= (bh4 == 6'd1 && hdr.ssy) ? 2'd2 : 2'd1;
                    end else begin
                        mc_uw <= 8'(num4x4w(psz)) << 2; mc_uh <= 8'(num4x4h(psz)) << 2;
                        mc_uc <= 2'd1; mc_ur <= 2'd1;
                    end
                    mc_ui <= 2'd0; mc_uj <= 2'd0;
                    if (b.interintra && !b.intrabc) begin
                        ii_pl <= mc_pl; ii_x <= PXW'((PXW'(b.c) >> sx) << 2); ii_y <= PXW'((PXW'(b.r) >> sy) << 2);
                        ii_txsz <= max_tx_size_rect(psz);
                        ii_lsh <= ii_scale_shift(8'(num4x4w(psz)) << 2, 8'(num4x4h(psz)) << 2);
                        // The intra prediction writes the frame memory on fb4, the port the previous plane's run and its
                        // blend pipelines (ob_wr_v / mb_b_v, which take the port) may still be writing: since the block-ahead
                        // fetch (fc34a84) the sequencer gets here while that run is in flight, and an intra write that lost
                        // the port was dropped (Argon test7588_6663 frame 8, plane 2 (0,79): the census-7 narrow-chroma
                        // diffs, 2026-11-07). The request waits for the filter and its blends to drain.
                        if (filt_free && pq_empty && rs == R_IDLE && pred_done[!cur_par] && !tx_pending_other && !lb_v_active) begin ii_req <= 1'b1; bst <= B_MC_II; end
                    end else bst <= B_MC_UNIT;
                end
                B_MC_II: if (ii_done) bst <= B_MC_UNIT;                              // the intra prediction is in the frame memory
                B_MC_UNIT: begin
                    int k;
                    logic [75:0] u;
                    k = int'(mc_ui) * int'(mc_uc) + int'(mc_uj);
                    u = b.sh.cmv.units[76 * k[1:0] +: 76];
                    if (mc_cmv) begin
                        u_ref0 <= u[3:0]; u_ref1 <= u[7:4]; u_mv0r <= u[23:8]; u_mv0c <= u[39:24]; u_mv1r <= u[55:40]; u_mv1c <= u[71:56];
                        u_i0 <= u[73:72]; u_i1 <= u[75:74];
                    end else begin
                        u_ref0 <= b.ref0; u_ref1 <= b.ref1; u_mv0r <= 16'(b.mv_row); u_mv0c <= 16'(b.mv_col);
                        u_mv1r <= 16'(b.mv1_row); u_mv1c <= 16'(b.mv1_col); u_i0 <= b.intrabc ? 2'd3 : b.interp0; u_i1 <= b.intrabc ? 2'd3 : b.interp1;
                    end
                    mc_ux <= mc_bx + PXW'(mc_uj) * PXW'(mc_uw); mc_uy <= mc_by + PXW'(mc_ui) * PXW'(mc_uh);
                    begin
                        logic uw;
                        // warp needs a plane block of at least 8 x 8 (sub-8x8 chroma units never warp)
                        uw = (w_use[0] || (mc_comp && w_use[1])) && !mc_cmv && mc_uw >= 8'd8 && mc_uh >= 8'd8;
                        unit_warp <= uw;
                        mc_nsc <= uw ? 5'(mc_uw >> 3) : mc_scl ? 5'((mc_uw + 8'd31) >> 5) : 5'((mc_uw + 8'd63) >> 6);
                        mc_nsr <= uw ? 5'(mc_uh >> 3) : mc_scl ? 5'((mc_uh + 8'd31) >> 5) : 5'((mc_uh + 8'd63) >> 6);
                    end
                    mc_sr <= 5'd0; mc_sc <= 5'd0; mc_l <= 1'b0;
                    bst <= B_MC_STRIP;
                end
                B_MC_STRIP: begin
                    // the strip's geometry and this list's reference position. Unscaled reference (7.11.3.3 with
                    // xScale = yScale = 1 << 14): integer part x + ((2 mv) >> subX) >> 4, phase its low 4 bits, step 1024.
                    // Frames with a scaled reference take the general path: strips of 32, startX / startY of the UNIT from
                    // origX * xScale (this cycle), rounded and offset by the strip's columns in steps in B_MC_STRIP2.
                    logic [7:0] rem_w, rem_h;
                    logic signed [19:0] mvx2, mvy2;
                    logic [3:0] rref;
                    logic [2:0] slot;
                    logic [15:0] dw, dh, xsc, ysc;
                    logic [PXW-1:0] px, py;
                    logic [6:0] sw, sh;
                    logic signed [21:0] ox, oy;
                    logic [2:0] ss;
                    logic [7:0] smax;
                    logic signed [21:0] srcx, srcy;
                    ss = unit_warp ? 3'd3 : mc_scl ? 3'd5 : 3'd6;                  // strip size: 8, 32 or 64
                    smax = 8'd1 << ss;
                    rem_w = mc_uw - (8'(mc_sc) << ss); rem_h = mc_uh - (8'(mc_sr) << ss);
                    sw = (rem_w > smax) ? 7'(smax) : 7'(rem_w); sh = (rem_h > smax) ? 7'(smax) : 7'(rem_h);
                    px = mc_ux + (PXW'(mc_sc) << ss); py = mc_uy + (PXW'(mc_sr) << ss);
                    mc_sw <= sw; mc_sh <= sh; sc_sw <= sw; sc_sh <= sh;
                    mc_px <= px; mc_py <= py;
                    mvx2 = (20'(mc_l ? u_mv1c : u_mv0c) * 20'sd2) >>> mc_sx;
                    mvy2 = (20'(mc_l ? u_mv1r : u_mv0r) * 20'sd2) >>> mc_sy;
                    rref = mc_l ? u_ref1 : u_ref0;
                    slot = (rref == 4'd0) ? 3'd0 : ref_slot[3 * (int'(rref) - 1) +: 3];
                    rf_base <= ref_planes[72 * (3 * int'(slot) + int'(mc_pl)) +: 40];
                    rf_stride <= ref_planes[72 * (3 * int'(slot) + int'(mc_pl)) + 40 +: 32];
                    dw = ref_dims[32 * int'(slot) +: 16]; dh = ref_dims[32 * int'(slot) + 16 +: 16];
                    if (mc_ibc) begin
                        // intra block copy (7.11.3.2, refIdx -1): the current picture's own flush layout; RefUpscaledWidth[-1]
                        // = MiCols * MI_SIZE, the height likewise (the decoded area, not the visible picture)
                        rf_base <= cur_planes[72 * int'(mc_pl) +: 40];
                        rf_stride <= cur_planes[72 * int'(mc_pl) + 40 +: 32];
                        dw = 16'(hdr.mi_cols) << 2; dh = 16'(hdr.mi_rows) << 2;
                    end
                    rf_lastx <= ((dw + 16'(mc_sx)) >> mc_sx) - 16'd1; rf_lasty <= ((dh + 16'(mc_sy)) >> mc_sy) - 16'd1;
                    rf_lst <= mc_l;
                    // every request: all rows from ref_fetch (the intra block copy split below overrides). These were set only on
                    // the unscaled path, so a scaled-reference or warp strip kept the row range of the last intra block copy:
                    // after a copy from the picture's top edge (kk = 3) the next scaled strip fetched a three-row patch
                    // (2026-10-31: test5466 frame 4 after test5366's 2048-wide copy frames on the card; random-init sims too).
                    rf_r_lo <= 7'd0; rf_r_hi <= 7'd0; ff_r_lo <= 7'd0; ff_r_hi <= 7'd0;
                    mc_trim <= 2'b00;
                    mc_mode <= ob_active ? 3'd0 : mc_l ? (mb_active ? 3'd4 : 3'(mc_bmode)) : (mc_comp ? 3'd1 : 3'd0);
                    mc_warp <= unit_warp && w_use[mc_l];
                    if (unit_warp && w_use[mc_l]) begin
                        // block_warp (7.11.3.5): the 8x8's centre in luma units through the affine model (16.16);
                        // the integer / fractional parts and the 15 x 15 region come in B_MC_STRIP2
                        srcx = 22'((22'(px) + 22'd4) << mc_sx); srcy = 22'((22'(py) + 22'd4) << mc_sy);
                        sc_ma0 <= w_p[mc_l][2]; sc_ma1 <= w_p[mc_l][3]; sc_cx <= 39'(w_p[mc_l][0]);
                        sc_mb0 <= w_p[mc_l][4]; sc_mb1 <= w_p[mc_l][5]; sc_cy <= 39'(w_p[mc_l][1]);
                        sc_n0 <= srcx; sc_n1 <= srcy;
                        sc_xs <= 12'd1024; sc_ys <= 12'd1024; mc_xf0 <= 10'd32; mc_yf0 <= 10'd32;
                        rf_w <= 7'd8; rf_h <= 7'd8;
                    end else if (!mc_scl) begin
                        mc_xf0 <= {mvx2[3:0], 6'b100000}; mc_yf0 <= {mvy2[3:0], 6'b100000}; sc_xs <= 12'd1024; sc_ys <= 12'd1024;
                        rf_x0 <= 17'(signed'({2'b0, px})) + 17'(mvx2 >>> 4);
                        rf_y0 <= 17'(signed'({2'b0, py})) + 17'(mvy2 >>> 4);
                        rf_w <= sw; rf_h <= sh;
                        if (mc_ibc) begin
                            // the patch rows [0, k) lie above the fb0 ring (flushed: DDR through ref_fetch), [k, h + 7) are still
                            // in it (the ring loader). Row q of the ring is reused only once flushed, so every row is in one of
                            // the two; the spec's 256-sample delay keeps the ring rows already reconstructed.
                            logic [15:0] sbr, yb;
                            logic signed [17:0] y0m3, kk;
                            logic [6:0] nrow;
                            sbr = 16'(b.r) >> (hdr.sb128 ? 5 : 4);                                 // this block's superblock row
                            yb = (FRAME_WIN == 0 || sbr + 16'd1 <= 16'(FRAME_WIN)) ? 16'd0
                               : 16'((sbr + 16'd1 - 16'(FRAME_WIN)) << (hdr.sb128 ? 7 : 6)) >> mc_sy;  // first line still in the ring
                            y0m3 = 18'(signed'({1'b0, py})) + 18'(mvy2 >>> 4) - 18'sd3;
                            nrow = sh + 7'd7;
                            kk = 18'(signed'({2'b0, yb})) - y0m3;
                            if (kk < 18'sd0) kk = 18'sd0;
                            if (kk > 18'(signed'({11'd0, nrow}))) kk = 18'(signed'({11'd0, nrow}));
                            // Nothing flushed yet (yb == 0: the whole-picture build, or the first FRAME_WIN superblock rows): every
                            // patch row is in fb0, including the rows above the picture, which clamp to line 0 and line 0 is in
                            // the ring. The difference alone gave kk = -y0m3 > 0 for a source at the top edge and sent ref_fetch
                            // to DDR for rows the picture has not flushed (2026-10-31: test4592, a 969x128 intrabc frame, hung the
                            // nightly's whole-picture harness, which has no AXI slave, 10.5 h in B_MC_FETCH; the inter harness
                            // passed because the copy never reads the 3 margin rows). With rows flushed (yb > 0) line 0 is in DDR
                            // and the difference counts the clamped rows correctly.
                            if (yb == 16'd0) kk = 18'sd0;
                            rf_r_lo <= 7'd0; rf_r_hi <= 7'(kk); ff_r_lo <= 7'(kk); ff_r_hi <= nrow;
                        end else begin
                            // a whole-sample vector part: no margin in that direction (phase 0 copies the centre sample);
                            // in y the unit's own rows 3 .. h + 2 of the patch, else all rows
                            mc_trim <= {mvy2[3:0] == 4'd0, mvx2[3:0] == 4'd0};
                            rf_r_lo <= (mvy2[3:0] == 4'd0) ? 7'd3 : 7'd0; rf_r_hi <= (mvy2[3:0] == 4'd0) ? sh + 7'd3 : 7'd0;
                        end
                    end else begin
                        // origX = (x << 4) + ((2 mv) >> subX) + 8 for the unit; baseX = origX * xScale - (8 << 14)
                        xsc = ref_scales[32 * int'(slot) +: 16]; ysc = ref_scales[32 * int'(slot) + 16 +: 16];
                        ox = (22'(signed'({7'b0, mc_ux})) <<< 4) + 22'(mvx2) + 22'sd8;
                        oy = (22'(signed'({7'b0, mc_uy})) <<< 4) + 22'(mvy2) + 22'sd8;
                        sc_ma0 <= 24'(signed'({1'b0, xsc})); sc_ma1 <= 24'sd0; sc_cx <= -39'sd131072;
                        sc_mb0 <= 24'sd0; sc_mb1 <= 24'(signed'({1'b0, ysc})); sc_cy <= -39'sd131072;
                        sc_n0 <= ox; sc_n1 <= oy;
                        sc_xs <= 12'((xsc + 16'd8) >> 4); sc_ys <= 12'((ysc + 16'd8) >> 4);         // Round2Signed(xScale, 4)
                    end
                    bst <= ((unit_warp && w_use[mc_l]) || mc_scl) ? B_MC_STRIPM : B_MC_STRIP2;
                end
                B_MC_STRIPM: begin
                    sc_bx <= 39'(sc_ma0) * 39'(sc_n0) + 39'(sc_ma1) * 39'(sc_n1) + sc_cx;
                    sc_by <= 39'(sc_mb0) * 39'(sc_n0) + 39'(sc_mb1) * 39'(sc_n1) + sc_cy;
                    bst <= B_MC_STRIP2;
                end
                B_MC_STRIP2: begin
                    if (mc_warp) begin
                        logic signed [38:0] x4, y4;
                        x4 = sc_bx >>> mc_sx; y4 = sc_by >>> mc_sy;
                        rf_x0 <= 17'(x4 >>> 16) - 17'sd4; rf_y0 <= 17'(y4 >>> 16) - 17'sd4;    // the patch starts at ix4 - 7
                        mc_wsx <= x4[15:0]; mc_wsy <= y4[15:0];
                    end else if (mc_scl) begin
                        // startX = Round2Signed(baseX, 8) + 32, then the strip's offset in steps; the patch covers
                        // (((w - 1) xStep + 1023) >> 10) + 8 reference columns (rows likewise): ref_fetch's w + 7
                        logic signed [31:0] stx, sty;
                        logic [18:0] cw, ch;
                        // the strip's offset in steps: strips are 32 wide in a frame with scaled references, but 8 wide when
                        // the unit's other list warps (unit_warp): test10310 frame 2, GLOBAL_GLOBALMV compound of a global
                        // warp (list 0) and a 5.5x scaled reference (list 1), read 32 px too far from the second strip on
                        stx = round2s8(sc_bx) + 32'sd32 + 32'(signed'({20'b0, sc_xs})) * 32'(signed'(32'(mc_sc) << (unit_warp ? 3 : 5)));
                        sty = round2s8(sc_by) + 32'sd32 + 32'(signed'({20'b0, sc_ys})) * 32'(signed'(32'(mc_sr) << (unit_warp ? 3 : 5)));
                        rf_x0 <= 17'(stx >>> 10); rf_y0 <= 17'(sty >>> 10);
                        mc_xf0 <= stx[9:0]; mc_yf0 <= sty[9:0];
                        cw = 19'(sc_sw - 7'd1) * 19'(sc_xs) + 19'd1023; ch = 19'(sc_sh - 7'd1) * 19'(sc_ys) + 19'd1023;
                        rf_w <= 7'(cw[18:10] + 9'd1); rf_h <= 7'(ch[18:10] + 9'd1);
                    end
                    rf_req_valid <= !lb_ok && (!mc_ibc || (rf_r_hi != 7'd0));
                    rf_wait <= !lb_ok && (!mc_ibc || (rf_r_hi != 7'd0));
                    lb_req_valid <= lb_ok;
                    ff_pend <= mc_ibc && (ff_r_lo != ff_r_hi); ff_wait <= mc_ibc && (ff_r_lo != ff_r_hi);
                    ibc_buf <= pbuf; ibc_has_rf <= (rf_r_hi != 7'd0); ibc_acc <= 1'b0;
                    bst <= B_MC_FETCH;
                end
                B_MC_FETCH: begin
                    // Issue thread (step C2): the engine accepts the request once its address side is idle and the run queue has
                    // room; the run is queued (the run thread starts it when its patch is in) and the strip iteration moves on.
                    // The intra block copy keeps the serial handoff: ref_fetch first, the ring loader after it (they share
                    // mc_filt's patch write port), the run queued once both are in.
                    if (lb_acc) begin lb_req_valid <= 1'b0; bst <= B_MC_NEXT; end      // the chroma lane has the strip and its run
                    if (rf_req_valid && rf_req_ready && !pq_full) begin
                        rf_req_valid <= 1'b0; rf_wait <= 1'b0; acc_cnt <= acc_cnt + 3'd1; pbuf <= !pbuf;
                        if (mc_ibc) begin ibc_acc <= 1'b1; ibc_seq <= acc_cnt; end
                        else begin
                            pq_has_rf[pq_t[0]] <= 1'b1; pq_seq[pq_t[0]] <= acc_cnt; pq_buf[pq_t[0]] <= pbuf; pq_last[pq_t[0]] <= 1'b0; pq_par[pq_t[0]] <= cur_par;
                            pq_chase[pq_t[0]] <= mc_warp || ((sc_xs == 12'd1024) && (sc_ys == 12'd1024)); pq_trim[pq_t[0]] <= mc_trim;
                            pq_l[pq_t[0]] <= mc_l; pq_warp[pq_t[0]] <= mc_warp; pq_sw[pq_t[0]] <= mc_sw; pq_sh[pq_t[0]] <= mc_sh;
                            pq_i0[pq_t[0]] <= u_i0; pq_i1[pq_t[0]] <= u_i1; pq_xf0[pq_t[0]] <= mc_xf0; pq_yf0[pq_t[0]] <= mc_yf0; pq_xs[pq_t[0]] <= sc_xs; pq_ys[pq_t[0]] <= sc_ys;
                            pq_wa[pq_t[0]] <= w_al[mc_l]; pq_wb[pq_t[0]] <= w_be[mc_l]; pq_wg[pq_t[0]] <= w_ga[mc_l]; pq_wd[pq_t[0]] <= w_de[mc_l]; pq_wsx[pq_t[0]] <= mc_wsx; pq_wsy[pq_t[0]] <= mc_wsy;
                            pq_mode[pq_t[0]] <= mc_mode; pq_wt0[pq_t[0]] <= mc_wt0; pq_wt1[pq_t[0]] <= mc_wt1;
                            pq_px[pq_t[0]] <= mc_px; pq_py[pq_t[0]] <= mc_py; pq_bx[pq_t[0]] <= mc_bx; pq_by[pq_t[0]] <= mc_by; pq_pl[pq_t[0]] <= mc_pl;
                            pq_sx[pq_t[0]] <= mc_sx; pq_sy[pq_t[0]] <= mc_sy;
                            pq_ob_active[pq_t[0]] <= ob_active; pq_ob_pass[pq_t[0]] <= ob_pass; pq_ob_mlen[pq_t[0]] <= ob_mlen;
                            pq_ii_active[pq_t[0]] <= ii_active; pq_ii_wedge[pq_t[0]] <= ii_wedge; pq_ii_mode[pq_t[0]] <= ii_mode; pq_ii_lsh[pq_t[0]] <= ii_lsh;
                            pq_mb_active[pq_t[0]] <= mb_active; pq_mb_diff[pq_t[0]] <= mb_diff; pq_post[pq_t[0]] <= mc_post; pq_mask_type[pq_t[0]] <= b.mask_type;
                            pq_t <= pq_t + 2'd1;
                            bst <= B_MC_NEXT;
                        end
                    end
                    if (mc_ibc) begin
                        logic rf_in;
                        logic [2:0] d;
                        d = done_cnt - ibc_seq;
                        rf_in = !ibc_has_rf || (ibc_acc && (d == 3'd1 || d == 3'd2));       // the DDR rows are written (the writer is idle)
                        if (ff_done) ff_wait <= 1'b0;
                        if (ff_req_valid && ff_req_ready) ff_req_valid <= 1'b0;
                        if (ff_pend && rf_in) begin ff_req_valid <= 1'b1; ff_pend <= 1'b0; end
                        if (rf_in && !ff_pend && !ff_req_valid && !(ff_wait && !ff_done) && !pq_full) begin
                            pq_has_rf[pq_t[0]] <= ibc_has_rf; pq_seq[pq_t[0]] <= ibc_seq; pq_buf[pq_t[0]] <= ibc_buf; pq_last[pq_t[0]] <= 1'b0; pq_par[pq_t[0]] <= cur_par;
                            pq_chase[pq_t[0]] <= 1'b0; pq_trim[pq_t[0]] <= 2'b00;
                            pq_l[pq_t[0]] <= mc_l; pq_warp[pq_t[0]] <= mc_warp; pq_sw[pq_t[0]] <= mc_sw; pq_sh[pq_t[0]] <= mc_sh;
                            pq_i0[pq_t[0]] <= u_i0; pq_i1[pq_t[0]] <= u_i1; pq_xf0[pq_t[0]] <= mc_xf0; pq_yf0[pq_t[0]] <= mc_yf0; pq_xs[pq_t[0]] <= sc_xs; pq_ys[pq_t[0]] <= sc_ys;
                            pq_wa[pq_t[0]] <= w_al[mc_l]; pq_wb[pq_t[0]] <= w_be[mc_l]; pq_wg[pq_t[0]] <= w_ga[mc_l]; pq_wd[pq_t[0]] <= w_de[mc_l]; pq_wsx[pq_t[0]] <= mc_wsx; pq_wsy[pq_t[0]] <= mc_wsy;
                            pq_mode[pq_t[0]] <= mc_mode; pq_wt0[pq_t[0]] <= mc_wt0; pq_wt1[pq_t[0]] <= mc_wt1;
                            pq_px[pq_t[0]] <= mc_px; pq_py[pq_t[0]] <= mc_py; pq_bx[pq_t[0]] <= mc_bx; pq_by[pq_t[0]] <= mc_by; pq_pl[pq_t[0]] <= mc_pl;
                            pq_sx[pq_t[0]] <= mc_sx; pq_sy[pq_t[0]] <= mc_sy;
                            pq_ob_active[pq_t[0]] <= ob_active; pq_ob_pass[pq_t[0]] <= ob_pass; pq_ob_mlen[pq_t[0]] <= ob_mlen;
                            pq_ii_active[pq_t[0]] <= ii_active; pq_ii_wedge[pq_t[0]] <= ii_wedge; pq_ii_mode[pq_t[0]] <= ii_mode; pq_ii_lsh[pq_t[0]] <= ii_lsh;
                            pq_mb_active[pq_t[0]] <= mb_active; pq_mb_diff[pq_t[0]] <= mb_diff; pq_post[pq_t[0]] <= mc_post; pq_mask_type[pq_t[0]] <= b.mask_type;
                            pq_t <= pq_t + 2'd1;
                            if (!ibc_has_rf) pbuf <= !pbuf;
                            bst <= B_MC_NEXT;
                        end
                    end
                end
                B_MC_NEXT: begin
                    // all strips of the unit first (an OBMC neighbour unit is up to 64 tall / wide: two strips in a frame
                    // with scaled references), then the other list, the next OBMC neighbour, the next unit
                    if (mc_comp && !mc_l) begin mc_l <= 1'b1; bst <= B_MC_STRIP; end
                    else if (mc_sc + 5'd1 < mc_nsc) begin mc_sc <= mc_sc + 5'd1; mc_l <= 1'b0; bst <= B_MC_STRIP; end
                    else if (mc_sr + 5'd1 < mc_nsr) begin mc_sc <= 5'd0; mc_sr <= mc_sr + 5'd1; mc_l <= 1'b0; bst <= B_MC_STRIP; end
                    else if (ob_active) begin ob_k <= ob_k + 3'd1; bst <= B_MC_OB; end
                    else if (mc_uj + 2'd1 < mc_uc) begin mc_uj <= mc_uj + 2'd1; bst <= B_MC_UNIT; end
                    else if (mc_ui + 2'd1 < mc_ur) begin mc_uj <= 2'd0; mc_ui <= mc_ui + 2'd1; bst <= B_MC_UNIT; end
                    else bst <= B_MC_PLEND;
                end
                B_MC_PLEND: begin
                    if (b.motion_mode == 2'd1 && !b.intrabc && !ob_done) begin ob_done <= 1'b1; ob_pass <= 1'b0; ob_k <= 3'd0; bst <= B_MC_OB; end
                    else begin
                        ob_done <= 1'b0; ob_active <= 1'b0;
                        if (mc_pl < (b.has_chroma ? 2'd2 : 2'd0)) begin mc_pl <= mc_pl + 2'd1; bst <= B_MC_PL; end
                        else bst <= B_MC_DRAIN;
                    end
                end
                B_MC_DRAIN: begin
                    // the block's last run: still queued (the newest entry is this block's and not starting now: its start pulses
                    // blk_last_run_q with the block's parity), else started already or starting this cycle
                    if (!pq_empty && pq_par[!pq_t[0]] == cur_par && !(pq_n == 2'd1 && run_go)) pq_last[!pq_t[0]] <= 1'b1;
                    else blk_last_run <= 1'b1;
                    bst <= B_IDLE;
                end
                B_MC_OB: begin
                    // the next overlap neighbour of this pass (above: entries 0 .. 3, needs the plane block >= BLOCK_8X8; left: 4 .. 7)
                    logic [50:0] e;
                    logic [7:0] pw, ph, sw4;
                    e = b.sh.obmc[51 * (int'(ob_pass) * 4 + int'(ob_k)) +: 51];
                    ob_active <= 1'b1;
                    if (ob_k == 3'd4 || !e[0] || (!ob_pass && mc_psz < 5'd3)) begin
                        if (!ob_pass) begin ob_pass <= 1'b1; ob_k <= 3'd0; end
                        else begin ob_active <= 1'b0; bst <= B_MC_PLEND; end
                    end else begin
                        sw4 = 8'(e[10:6]) << 2;                                         // step4 * MI_SIZE
                        if (!ob_pass) begin
                            pw = (sw4 >> mc_sx); if (pw > mc_pw) pw = mc_pw;             // min(w, (step4 * 4) >> subX)
                            ph = (8'd32 >> mc_sy); if (ph > (mc_ph >> 1)) ph = mc_ph >> 1; // min(h >> 1, 32 >> subY)
                            mc_ux <= mc_bx + PXW'((PXW'(e[5:1]) << 2) >> mc_sx); mc_uy <= mc_by;
                            ob_mlen <= 6'(ph);
                        end else begin
                            pw = (8'd32 >> mc_sx); if (pw > (mc_pw >> 1)) pw = mc_pw >> 1;
                            ph = (sw4 >> mc_sy); if (ph > mc_ph) ph = mc_ph;
                            mc_ux <= mc_bx; mc_uy <= mc_by + PXW'((PXW'(e[5:1]) << 2) >> mc_sy);
                            ob_mlen <= 6'(pw);
                        end
                        mc_uw <= pw; mc_uh <= ph;
                        u_ref0 <= e[14:11]; u_mv0r <= e[30:15]; u_mv0c <= e[46:31]; u_i0 <= e[48:47]; u_i1 <= e[50:49];
                        unit_warp <= 1'b0;                                           // OBMC neighbour predictions never warp
                        mc_nsc <= mc_scl ? 5'((pw + 8'd31) >> 5) : 5'd1; mc_nsr <= mc_scl ? 5'((ph + 8'd31) >> 5) : 5'd1;
                        mc_sr <= 5'd0; mc_sc <= 5'd0; mc_l <= 1'b0;
                        bst <= B_MC_STRIP;
                    end
                end
                default: bst <= B_IDLE;
            endcase
        end else case (bst)
            B_IDLE: if (blk_take) begin
                b <= nb_blk; bq[nb_par] <= nb_blk; cur_par <= nb_par; bst <= B_FT0;
            end
            // four neighbour-mode reads (issued by the combinational mm_addr; captured in the following state):
            // above Y, left Y, above UV, left UV
            B_FT0: if (!mi_blk_busy && !mi_blk_we) begin mi_blk_we <= 1'b1; mi_cd_we <= b.cdef_valid; bst <= B_FT1; end   // per-4x4 LF state + cdef_idx
            B_FT1: begin nb_ay <= mm_rdata[8 * b.c[3:0] +: 8]; bst <= B_FT2; end
            B_FT2: begin nb_ly <= mm_rdata[8 * 4'(b.c - MIW'(1)) +: 8]; bst <= B_FT3; end
            B_FT3: begin nb_auv <= mm_rdata[8 * a_c_uv[3:0] +: 8]; bst <= B_FT4; end
            B_FT4: begin
                nb_luv <= mm_rdata[8 * l_c_uv[3:0] +: 8];
                ftq_y[cur_par] <= (av_u && is_smooth(nb_ay[3:0])) || (av_l && is_smooth(nb_ly[3:0]));
                wr_i <= 6'd0; wr_j <= 1'b0;
                bst <= B_WR;                             // mm_addr = first word to merge into; read lands in B_WR
            end
            B_WR: begin
                if (wr_i == 6'd0 && !wr_j) ftq_uv[cur_par] <= (av_uc && is_smooth(nb_auv[7:4])) || (av_lc && is_smooth(nb_luv[7:4]));
                mm_we <= 1'b1; mm_waddr <= mm_addr;
                mm_wdata <= mm_merge(mm_rdata, wr_j ? 4'd0 : b.c[3:0], wr_n, {b.uvmode, b.ymode[3:0]});
                bst <= B_WR_W;
            end
            B_WR_W: begin
                // advance: second word of a >16-wide block, next row, or done (the next word's read is in flight)
                if (bw4 > 6'd16 && !wr_j) begin
                    wr_j <= 1'b1; bst <= B_WR;
                end else if (wr_i + 6'd1 < bh4) begin
                    wr_j <= 1'b0; wr_i <= wr_i + 6'd1; bst <= B_WR;
                end else if (b.intrabc || blk_inter) begin
                    bst <= B_MC_INIT;                                    // intra block copy goes through the MC path too (patch loaders)
                end else if (pred_done[!cur_par]) begin         // intra: its edge reads need the previous block landed
                    blk_ready_set <= 1'b1; bst <= B_IDLE;
                end
            end
            default: bst <= B_IDLE;
        endcase
    end

    // warp_setup: the affine parameters and shear of the list being set up (B_MC_WSET); local from the record's
    // least-squares sums (list 0, LOCALWARP), global from ihdr.gm_params of the list's reference
    assign ws_ref = wl ? b.ref1 : b.ref0;
    assign ws_midx = 16'({b.c, 2'b00}) + 16'({bw4, 1'b0}) - 16'd1;
    assign ws_midy = 16'({b.r, 2'b00}) + 16'({bh4, 1'b0}) - 16'd1;
    assign ws_gm = ihdr.gm_params[144 * (int'(ws_ref) - 1) +: 144];
    generate if (1) begin : g_ws
    warp_setup u_ws (
        .clk, .rst, .start(ws_start), .mode(ws_mode),
        .ls_a00(b.sh.ls.sums[0 +: 32]), .ls_a01(b.sh.ls.sums[32 +: 32]), .ls_a11(b.sh.ls.sums[64 +: 32]), .ls_bx0(b.sh.ls.sums[96 +: 32]),
        .ls_bx1(b.sh.ls.sums[128 +: 32]), .ls_by0(b.sh.ls.sums[160 +: 32]), .ls_by1(b.sh.ls.sums[192 +: 32]),
        .mv_row(16'(b.mv_row)), .mv_col(16'(b.mv_col)), .mid_x(ws_midx), .mid_y(ws_midy), .gm_p(ws_gm),
        .busy(), .done(ws_done), .valid(ws_valid), .p(ws_p),
        .alpha(ws_alpha), .beta(ws_beta), .gamma(ws_gamma), .delta(ws_delta));
    end else begin : g_nows
        assign ws_done = 1'b0; assign ws_valid = 1'b0; assign ws_p = '0;
        assign ws_alpha = '0; assign ws_beta = '0; assign ws_gamma = '0; assign ws_delta = '0;
    end endgenerate

    // OBMC read-modify-write pipeline: A = the prediction group and its mask values (the frame memory read is issued
    // from these registers), B = the blended group to write. One group per cycle.
    logic [PXW-1:0] mb_bx, mb_by;                            // block-relative position of the output group (plane samples)
    assign mb_bx = r_px - r_bx + PXW'(mc_out_x);
    assign mb_by = r_py - r_by + PXW'(mc_out_y);
    logic [6:0]  mb_wm [4];                                  // the mask values of the A group's lanes, from the banks
    always_ff @(posedge clk) begin
        ob_rd_v <= 1'b0; ob_rd2_v <= 1'b0; ob_rd3_v <= 1'b0; ob_wr_v <= 1'b0;
        if (!rst) begin
            if (mc_out_valid && (r_ob_active || r_ii_active)) begin
                ob_rd_v <= 1'b1;
                ob_a_pix <= mc_out_pix4 << (12 * mc_osh);
                ob_a_be <= mc_out_mask << mc_osh;
                ob_a_x <= {mc_ox[PXW-1:2], 2'b00}; ob_a_y <= r_py + PXW'(mc_out_y);
                for (int l = 0; l < 4; l++) begin
                    logic [6:0] i, j;
                    i = 7'(mb_by); j = 7'(mb_bx) + 7'(l) - 7'(mc_osh);                     // block-relative position (plane samples)
                    if (r_ob_active) ob_a_m[l] <= r_ob_pass ? obmc_mask(r_ob_mlen, 6'(mc_out_x + 7'(l) - 7'(mc_osh))) : obmc_mask(r_ob_mlen, 6'(mc_out_y));
                    else if (r_ii_wedge) ob_a_m[l] <= 7'd0;                                  // from the wedge buffer, in the A cycle
                    else case (r_ii_mode)
                        4'd1: ob_a_m[l] <= ii_weight(i << r_ii_lsh);                          // II_V_PRED
                        4'd2: ob_a_m[l] <= ii_weight(j << r_ii_lsh);                          // II_H_PRED
                        4'd9: ob_a_m[l] <= ii_weight(((i < j) ? i : j) << r_ii_lsh);          // II_SMOOTH_PRED
                        default: ob_a_m[l] <= 7'd32;                                        // II_DC_PRED
                    endcase
                end
            end
            // the frame memory read issued from the A registers lands two cycles later (two-cycle read since 2026-10-31):
            // A2 and A3 hold the group meanwhile, and the blend uses fb_rdata4 in the A3 cycle
            ob_rd2_v <= ob_rd_v; ob_a2_pix <= ob_a_pix; ob_a2_x <= ob_a_x; ob_a2_y <= ob_a_y; ob_a2_be <= ob_a_be;
            if (r_ii_active && r_ii_wedge) ob_a2_m <= mb_wm;                                   // the wedge buffer's values for the A group
            else ob_a2_m <= ob_a_m;
            ob_rd3_v <= ob_rd2_v; ob_a3_x <= ob_a2_x; ob_a3_y <= ob_a2_y; ob_a3_be <= ob_a2_be; ob_a3_m <= ob_a2_m;
            // The blend is m f + (64 - m) a + 32 with f the frame memory's read data, which lands late in the A3 clock.
            // (64 - m) a + 32 needs only the group and its mask, which are registered a clock earlier: it is formed in
            // the A2 clock (K60-183), and the A3 clock has one product with the late operand and one addition. (It was
            // both products, their sum and the rounding behind the read data: 2.59 ns in the decoder's Nangate45 run.)
            for (int l = 0; l < 4; l++) ob_a3_e[l] <= (20'd64 - 20'(ob_a2_m[l])) * 20'(ob_a2_pix[l*12 +: 12]) + 20'd32;
            if (ob_rd3_v) begin
                ob_wr_v <= 1'b1; ob_b_x <= ob_a3_x; ob_b_y <= ob_a3_y; ob_b_be <= ob_a3_be;
                for (int l = 0; l < 4; l++) begin
                    ob_b_pix[l*12 +: 12] <= 12'((20'(ob_a3_m[l]) * 20'(fb_rdata4[l*12 +: 12]) + ob_a3_e[l]) >> 6);
                end
            end
        end
    end

    // mask bank ports: the wedge fill (B_MC_MASK) writes four luma samples a cycle; a masked block's pair output reads
    // the mask of its group in the same cycle (luma: one value per lane; 4:2:0 chroma: the four luma values of each
    // lane's 2x2 -> both row-parity banks, two column words per x bank; 4:2:2: the two of its row) and, for DIFFWTD
    // luma, writes the mask it computes from the pair. The data lands with the A stage, which blends; B writes.
    logic [6:0] mb_dm [4];                                   // DIFFWTD luma: the mask of the current group
    logic [6:0] wv [4];                                      // the wedge fill's four master values
    always_comb begin
        logic [10:0] rowbase, colw;
        rowbase = 11'd0; colw = 11'd0;
        for (int k = 0; k < 8; k++) begin mk_we[k] = 1'b0; mk_waddr[k] = 11'd0; mk_wdata[k] = 7'd0; mk_ra0[k] = 11'd0; mk_ra1[k] = 11'd0; end
        for (int l = 0; l < 4; l++) mb_dm[l] = 7'd0;
        for (int l = 0; l < 4; l++) wv[l] = wedge_master(mk_d, 6'(mk_yoff + 6'(mk_y)), 6'(mk_xoff + 6'(mk_x) + 6'(l)));
        if (bst == B_MC_MASK && !mk_hold) begin
            for (int l = 0; l < 4; l++) begin
                mk_we[(mk_y[0] ? 4 : 0) + l] = 1'b1;
                mk_waddr[(mk_y[0] ? 4 : 0) + l] = 11'(mk_y[6:1]) * 11'd32 + 11'(mk_x[6:2]);
                mk_wdata[(mk_y[0] ? 4 : 0) + l] = mk_inv ? 7'd64 - wv[l] : wv[l];
            end
        end
        if (mc_out_valid && (r_mb_active || (r_ii_active && r_ii_wedge))) begin
            if (r_pl == 2'd0 || !(r_sx || r_sy)) begin
                // luma (or 4:4:4 chroma): the row's parity banks, one lane per x bank
                rowbase = 11'(mb_by[PXW-1:1]) * 11'd32 + 11'(mb_bx[PXW-1:2]);
                for (int l = 0; l < 4; l++) begin
                    mk_ra0[(mb_by[0] ? 4 : 0) + l] = rowbase;
                    if (r_pl == 2'd0 && r_mb_active && r_mb_diff) begin
                        mb_dm[l] = diff_mask(signed'(mc_out_pair[17*l +: 17]), signed'(mc_out_pair[68 + 17*l +: 17]), hdr.bit_depth, r_post, r_mask_type);
                        mk_we[(mb_by[0] ? 4 : 0) + l] = 1'b1; mk_waddr[(mb_by[0] ? 4 : 0) + l] = rowbase; mk_wdata[(mb_by[0] ? 4 : 0) + l] = mb_dm[l];
                    end
                end
            end else begin
                // subsampled chroma: luma columns 2x .. 2x + 7 = column words 2k and 2k + 1 of every x bank (k = x >> 2)
                colw = 11'(mb_bx[PXW-1:2]) << 1;
                if (r_sy) begin                                   // 4:2:0: luma rows 2y and 2y + 1 = row word y, both parities
                    rowbase = 11'(mb_by) * 11'd32;
                    for (int k = 0; k < 8; k++) begin mk_ra0[k] = rowbase + colw; mk_ra1[k] = rowbase + colw + 11'd1; end
                end else begin                                     // 4:2:2: luma row y, its parity's banks
                    rowbase = 11'(mb_by[PXW-1:1]) * 11'd32;
                    for (int k = 0; k < 4; k++) begin mk_ra0[(mb_by[0] ? 4 : 0) + k] = rowbase + colw; mk_ra1[(mb_by[0] ? 4 : 0) + k] = rowbase + colw + 11'd1; end
                end
            end
        end
    end
    // the masked blend pipeline: A (the mask data of the group lands, blend), B (write)
    logic        mb_a_sub, mb_a_sy, mb_a_p;                  // the A group's plane kind: subsampled, 4:2:0, row parity
    logic [8:0] mb_sum4 [4], mb_sum2 [4];                    // the 4:2:0 / 4:2:2 luma sums of each lane's group
    always_comb begin
        int hi;
        hi = mb_a_p ? 4 : 0;
        for (int l = 0; l < 4; l++) begin
            int lo;
            lo = ((l & 1) != 0) ? 2 : 0;                          // lanes 0, 2 use x banks 0 / 1; lanes 1, 3 use 2 / 3
            mb_sum4[l] = (l < 2) ? 9'(mk_q0[lo]) + 9'(mk_q0[lo + 1]) + 9'(mk_q0[4 + lo]) + 9'(mk_q0[5 + lo])
                                 : 9'(mk_q1[lo]) + 9'(mk_q1[lo + 1]) + 9'(mk_q1[4 + lo]) + 9'(mk_q1[5 + lo]);
            mb_sum2[l] = (l < 2) ? 9'(mk_q0[hi + lo]) + 9'(mk_q0[hi + lo + 1]) : 9'(mk_q1[hi + lo]) + 9'(mk_q1[hi + lo + 1]);
            if (!mb_a_sub) mb_wm[l] = mk_q0[hi + l];
            else if (mb_a_sy) mb_wm[l] = 7'((mb_sum4[l] + 9'd2) >> 2);   // 4:2:0: four values, column word by lane >> 1
            else mb_wm[l] = 7'((mb_sum2[l] + 9'd1) >> 1);                 // 4:2:2: two values of the row's parity
        end
    end
    logic [6:0]  mb_a_dm [4];
    always_ff @(posedge clk) begin
        mb_a_v <= 1'b0; mb_b_v <= 1'b0;
        if (!rst) begin
            if (mc_out_valid && (r_ii_active && r_ii_wedge)) begin                  // flags only: the RMW path blends
                mb_a_sub <= (r_pl != 2'd0) && (r_sx || r_sy); mb_a_sy <= r_sy; mb_a_p <= mb_by[0];
            end
            if (mc_out_valid && r_mb_active) begin
                mb_a_v <= 1'b1; mb_a_p1 <= mc_out_pair[135:68];
                for (int l = 0; l < 4; l++) mb_a_d[l] <= 18'(signed'(mc_out_pair[17*l +: 17])) - 18'(signed'(mc_out_pair[68 + 17*l +: 17]));
                mb_a_x <= {mc_ox[PXW-1:2], 2'b00}; mb_a_y <= r_py + PXW'(mc_out_y); mb_a_be <= mc_out_mask << mc_osh;
                mb_a_sub <= (r_pl != 2'd0) && (r_sx || r_sy); mb_a_sy <= r_sy; mb_a_p <= mb_by[0];
                mb_a_dm <= mb_dm;
            end
            if (mb_a_v) begin
                mb_b_v <= 1'b1; mb_b_x <= mb_a_x; mb_b_y <= mb_a_y; mb_b_be <= mb_a_be;
                for (int l = 0; l < 4; l++) begin
                    logic [6:0] m;
                    logic signed [23:0] v, s;
                    logic signed [16:0] p1;
                    m = (r_pl == 2'd0 && r_mb_diff) ? mb_a_dm[l] : mb_wm[l];
                    p1 = signed'(mb_a_p1[17*l +: 17]);
                    // m p0 + (64 - m) p1 is m (p0 - p1) + 64 p1 (K60-183; modulo 2^24, in which the sum fits). The mask
                    // value m is the late operand (the mask banks' read data and the 4:2:0 average behind it); the
                    // difference is formed a clock earlier, with the A register (mb_a_d), and the product is written as
                    // its seven rows, one for each bit of m, so that they, 64 p1 and the rounding are one carry-save
                    // sum behind a single AND with the late bit. (The same sum written with `*` measured 0.35 ns
                    // longer, 2.41 ns against 2.06 for the path alone in Nangate45.)
                    s = (24'(p1) <<< 6) + (24'sd1 <<< (r_post + 4'd5));
                    for (int k = 0; k < 7; k++) s = s + ((24'(mb_a_d[l]) <<< k) & {24{m[k]}});
                    v = s >>> (r_post + 4'd6);
                    mb_b_pix[l*12 +: 12] <= (v < 24'sd0) ? 12'd0 : (v > 24'(pix_max)) ? pix_max : 12'(v);
                end
            end
        end
    end

    // ================================================================ BlockDecoded flags + MaxLuma
    // [plane][y+1] is a 34-bit row, bit x+1, for y,x in -1..32. Rows, not bits, are the unit of update: a
    // transform block marks its area with up to 16 row ORs of a shifted mask. (Per-bit writes with computed
    // indices were 256 decoders over 3,468 cells and synthesis never finished.)
    // [plane][y+1] is a 34-bit row, bit x+1, for y,x in -1..32: 102 rows (plane*34 + y+1) in a dual-read
    // distributed RAM. A row not written since the superblock start reads as its 5.11.3 initial value
    // (bdf_wr tracks that), so sb_start clears 102 bits, not 102 rows. A transform block marks its area in
    // R_FIN with one read-modify-write per row (step_y clocks). Was 3,468 flip-flops of OR/mux logic (5k LUTs,
    // 2026-10-13); before that, per-bit writes with computed indices never finished synthesis.
    (* ram_style = "distributed" *) logic [33:0] bdf_m [0:127];
    logic [101:0] bdf_wr;
    logic [6:0]   bdf_a_rd, bdf_a_bl, bdf_a_fin;      // row addresses: read port A (above-right / FIN rmw), below-left, FIN write
    logic [5:0]   bdf_y_rd;
    logic [33:0]  bdf_row_a, bdf_row_bl;
    logic [4:0]   fy;                                  // FIN row counter
    logic [MIW-1:0] l_sb_r, l_sb_c;                    // the superblock's position, latched at sb_start (sb_r/sb_c are the event head's)
    assign sb_size4 = hdr.sb128 ? 6'd32 : 6'd16;
    // 5.11.3 clear_block_decoded_flags: the row a superblock starts with (above row decoded up to the frame
    // edge; left column available where the frame extends, the corner below the superblock's last row cleared)
    function automatic logic [33:0] bdf_init_row(input logic [1:0] p, input logic [5:0] yy1);   // yy1 = y+1
        logic sx, sy;
        logic [MIW-1:0] sbw4, sbh4;
        logic [5:0] lim_x, lim_y;
        logic [33:0] v;
        int yy;
        sx = (p != 0) && hdr.ssx; sy = (p != 0) && hdr.ssy;
        sbw4 = (hdr.mi_col_end - l_sb_c) >> sx;
        sbh4 = (hdr.mi_row_end - l_sb_r) >> sy;
        lim_x = sb_size4 >> sx; lim_y = sb_size4 >> sy;
        yy = int'(yy1) - 1;
        v = '0;
        if (yy <= int'(lim_y)) begin
            if (yy < 0) begin
                for (int xx = -1; xx <= 32; xx++) if (xx <= int'(lim_x) && (xx < 0 || xx < int'(sbw4))) v[xx + 1] = 1'b1;
            end else if (yy < int'(sbh4) && yy != int'(lim_y)) v[0] = 1'b1;
        end
        return v;
    endfunction
    logic [PXW-1:0] max_luma_w, max_luma_h;

    // ================================================================ transform-block state
    tx_rec_t     t;
    logic        sub_x, sub_y;
    logic [6:0]  tw_px, th_px;                             // transform width / height in pixels
    logic [2:0]  l2w, l2h;
    logic [5:0]  tw_c;                                     // coefficient width: min(32, w)
    logic [2:0]  tw_cl2;                                   // log2(tw_c): the coefficient row stride is a power of two
    // the quantizer-matrix level base as a table (qm_lvl 0..14 x 6688): written as a product it was a multiplier in
    // front of the ROM address; with the row stride as a shift the scan ROM -> address -> qm ROM path drops its DSP
    // (18 levels, -0.32 ns on the K26 at 100 MHz)
    function automatic logic [16:0] qm_lvl_base(input logic [3:0] lvl);
        case (lvl)
            4'd0: return 17'd0;
            4'd1: return 17'(1 * QM_LEVEL_STRIDE);
            4'd2: return 17'(2 * QM_LEVEL_STRIDE);
            4'd3: return 17'(3 * QM_LEVEL_STRIDE);
            4'd4: return 17'(4 * QM_LEVEL_STRIDE);
            4'd5: return 17'(5 * QM_LEVEL_STRIDE);
            4'd6: return 17'(6 * QM_LEVEL_STRIDE);
            4'd7: return 17'(7 * QM_LEVEL_STRIDE);
            4'd8: return 17'(8 * QM_LEVEL_STRIDE);
            4'd9: return 17'(9 * QM_LEVEL_STRIDE);
            4'd10: return 17'(10 * QM_LEVEL_STRIDE);
            4'd11: return 17'(11 * QM_LEVEL_STRIDE);
            4'd12: return 17'(12 * QM_LEVEL_STRIDE);
            4'd13: return 17'(13 * QM_LEVEL_STRIDE);
            4'd14: return 17'(14 * QM_LEVEL_STRIDE);
            default: return 17'(15 * QM_LEVEL_STRIDE);
        endcase
    endfunction
    logic [4:0]  step_x, step_y;                           // in 4x4 units
    logic [MIW-1:0] mi_row, mi_col;                           // luma MI position of the tx block
    logic [5:0]  sb_row_p, sb_col_p;                       // (row & sbMask) >> sub, plane units
    logic [33:0] fin_mask;                                 // the transform block's columns as bdf bits (x+1): one shifter
    assign fin_mask = ((34'd1 << step_x) - 34'd1) << (sb_col_p + 6'd1);
    logic [PXW-1:0] max_x, max_y;                             // last valid pixel index in the plane
    logic [PXW-1:0] base_x, base_y;                           // block origin in plane pixels
    logic        is_pal, is_cfl;
    logic [3:0]  mode;
    // The edge samples a block's prediction reads (K60-173): the above row to w, and on to w + h only for a
    // directional mode below 90 degrees; the left column to h, and on to h + w only above 180 degrees. Until then
    // every block loaded w + h of each.
    logic        need_ar, need_bl;
    logic        have_l, have_a, have_ar, have_bl;
    logic        have_l_r, have_a_r;                       // the flags a cycle late, for the edge read addresses (the block
                                                           // record is loaded at R_SETUP, R_EDGE comes cycles later): the
                                                           // availability compares into the frame memory's address was 19 levels
    always_ff @(posedge clk) begin have_l_r <= have_l; have_a_r <= have_a; end
    logic [PXW-1:0] above_lim, left_lim;
    // The limits are constant over a transform block (geometry, the flag rows, the picture edge) and are only used
    // by the edge gather: registered in R_SETUP, so the per-cycle read coordinate is an add and a compare on
    // registers. Computed in front of the frame memory's address every cycle, the chain transform-size register ->
    // availability flag -> limit -> clamp -> window line -> UltraRAM address was the 80 MHz window build's worst
    // path (-1.03 ns, 2026-10-17).
    logic [PXW-1:0] above_lim_r, left_lim_r;
    always_comb begin
        bdf_y_rd  = (rs == R_FIN) ? 6'(sb_row_p + 6'd1 + 6'(fy)) : sb_row_p;
        bdf_a_rd  = 7'(t.plane) * 7'd34 + 7'(bdf_y_rd);
        bdf_a_bl  = 7'(t.plane) * 7'd34 + 7'(sb_row_p) + 7'(step_y) + 7'd1;
        bdf_a_fin = bdf_a_rd;
        bdf_row_a  = bdf_wr[bdf_a_rd] ? bdf_m[bdf_a_rd] : bdf_init_row(t.plane, bdf_y_rd);
        bdf_row_bl = bdf_wr[bdf_a_bl] ? bdf_m[bdf_a_bl] : bdf_init_row(t.plane, 6'(sb_row_p + 6'(step_y) + 6'd1));
    end
    always_ff @(posedge clk) if (rs == R_FIN) bdf_m[bdf_a_fin] <= bdf_row_a | fin_mask;
    // availability beyond the block (above-right, below-left) from the flags, and the sample limits
    // (its own block: geometry -> flag rows -> availability, no scheduling cycle)
    always_comb begin
        have_ar = bdf_row_a[sb_col_p + 6'(step_x) + 6'd1];     // read port A shows row sb_row_p outside R_FIN
        have_bl = bdf_row_bl[sb_col_p];
        above_lim = t.x + (have_ar ? PXW'(tw_px) * 2 : PXW'(tw_px)) - PXW'(1);
        if (above_lim > max_x) above_lim = max_x;
        left_lim = t.y + (have_bl ? PXW'(th_px) * 2 : PXW'(th_px)) - PXW'(1);
        if (left_lim > max_y) left_lim = max_y;
    end
    logic [6:0]  above_px, left_px;
    logic [95:0] pal_cols;
    always_comb begin
        sub_x = (t.plane != 2'd0) && hdr.ssx;
        sub_y = (t.plane != 2'd0) && hdr.ssy;
        tw_px = tx_width(t.txsz); th_px = tx_height(t.txsz);
        l2w = tx_w_log2(t.txsz); l2h = tx_h_log2(t.txsz);
        tw_c = (tw_px > 7'd32) ? 6'd32 : 6'(tw_px);
        tw_cl2 = (tw_c == 6'd4) ? 3'd2 : (tw_c == 6'd8) ? 3'd3 : (tw_c == 6'd16) ? 3'd4 : 3'd5;
        step_x = 5'(tw_px >> 2); step_y = 5'(th_px >> 2);
        mi_row = MIW'((t.y << sub_y) >> 2); mi_col = MIW'((t.x << sub_x) >> 2);
        sb_row_p = 6'((mi_row & MIW'(hdr.sb128 ? 31 : 15)) >> sub_y);
        sb_col_p = 6'((mi_col & MIW'(hdr.sb128 ? 31 : 15)) >> sub_x);
        max_x = PXW'(((PXW'(hdr.mi_cols) << 2) >> sub_x) - PXW'(1));
        max_y = PXW'(((PXW'(hdr.mi_rows) << 2) >> sub_y) - PXW'(1));
        base_x = PXW'((PXW'(bt.c) >> sub_x) << 2); base_y = PXW'((PXW'(bt.r) >> sub_y) << 2);
        is_pal = !ii_run && ((t.plane == 2'd0) ? (bt.pal_y != 4'd0) : (bt.pal_uv != 4'd0));
        xs_pal = !(bt.intrabc || bt.is_inter) && is_pal;
        is_cfl = !ii_run && (t.plane != 2'd0) && (bt.uvmode == UV_CFL_PRED);
        mode = ii_run ? ii_mode : (t.plane == 2'd0) ? bt.ymode[3:0] : (is_cfl ? DC_PRED : bt.uvmode);
        begin
            logic signed [2:0] ad;
            logic dirm;
            ad = ii_run ? 3'sd0 : (t.plane == 2'd0) ? bt.angle_y : bt.angle_uv;
            dirm = is_dir(mode) && !(!ii_run && (t.plane == 2'd0) && bt.use_fi);
            need_ar = dirm && (mode == 4'd3 || mode == 4'd8 || (mode == 4'd1 && ad < 3'sd0));     // D45, D67, V - n
            need_bl = dirm && (mode == 4'd7 || (mode == 4'd2 && ad > 3'sd0));                     // D203, H + n
        end
        have_l = ((t.plane == 2'd0) ? tav_l : tav_lc) || (t.x > base_x);
        have_a = ((t.plane == 2'd0) ? tav_u : tav_uc) || (t.y > base_y);
        above_px = (PXW'(tw_px) < max_x - t.x + PXW'(1)) ? tw_px : 7'(max_x - t.x + PXW'(1));
        left_px  = (PXW'(th_px) < max_y - t.y + PXW'(1)) ? th_px : 7'(max_y - t.y + PXW'(1));
        pal_cols = (t.plane == 2'd0) ? bt.sh.pal.col_y : (t.plane == 2'd1) ? bt.sh.pal.col_u : bt.sh.pal.col_v;
    end

    // ---------------------------------------------------------------- dequant parameters (per tx block)
    logic [7:0]  qindex, dc_qi, ac_qi;
    logic [14:0] dc_q, ac_q, dc_q_r, ac_q_r;
    logic [3:0]  qm_lvl;
    logic        use_qm, use_qm_r;
    logic [1:0]  bd_idx;
    logic [1:0]  dq_shift;
    logic signed [10:0] q_base;
    logic signed [6:0] d_dc, d_ac;
    always_comb begin
        q_base = 11'(signed'({3'b0, hdr.delta_q_present ? bt.qidx : hdr.base_q_idx}));
        if (hdr.seg_enabled && rh.seg_altq_en[bt.seg]) qindex = clip255(q_base + 11'(signed'(rh.seg_altq[9 * bt.seg +: 9])));
        else qindex = 8'(q_base);
        case (t.plane)
            2'd0: begin d_dc = rh.dq_ydc; d_ac = 7'sd0; end
            2'd1: begin d_dc = rh.dq_udc; d_ac = rh.dq_uac; end
            default: begin d_dc = rh.dq_vdc; d_ac = rh.dq_vac; end
        endcase
        dc_qi = clip255(11'(signed'({3'b0, qindex})) + 11'(d_dc));
        ac_qi = clip255(11'(signed'({3'b0, qindex})) + 11'(d_ac));
        bd_idx = 2'((hdr.bit_depth - 4'd8) >> 1);
        dc_q = dc_qlookup(bd_idx, dc_qi);
        ac_q = ac_qlookup(bd_idx, ac_qi);
        qm_lvl = rh.qm_level[(int'(t.plane) * 8 + int'(bt.seg)) * 4 +: 4];
        use_qm = rh.using_qmatrix && (t.txtype < IDTX) && (qm_lvl < 4'd15);
        case (t.txsz)
            5'd3, 5'd9, 5'd10, 5'd17, 5'd18: dq_shift = 2'd1;    // TX_32X32, 16X32, 32X16, 16X64, 64X16
            5'd4, 5'd11, 5'd12: dq_shift = 2'd2;                 // TX_64X64, 32X64, 64X32
            default: dq_shift = 2'd0;
        endcase
    end
    logic flip_ud, flip_lr;
    always_comb begin
        flip_ud = (t.txtype == 4'd4) || (t.txtype == 4'd6) || (t.txtype == 4'd8) || (t.txtype == 4'd14);   // FLIPADST_DCT, FLIPADST_FLIPADST, FLIPADST_ADST, V_FLIPADST
        flip_lr = (t.txtype == 4'd5) || (t.txtype == 4'd6) || (t.txtype == 4'd7) || (t.txtype == 4'd15);   // DCT_FLIPADST, FLIPADST_FLIPADST, ADST_FLIPADST, H_FLIPADST
    end

    // ================================================================ sub-blocks
    // itx2d
    logic itx_we, itx_clr, itx_start, itx_done; logic [9:0] itx_addr; logic [TW-1:0] itx_data; logic [11:0] res_addr; logic [4*TW-1:0] res_data4;
    logic signed [7:0] res_off; logic [16*TW-1:0] res_data16; logic [15:0] res_be16;   // the residual of a run of 16 picture samples (K60-139)
    itx2d #(.TW(TW), .NLANES(ITX_LANES), .ITX_UNROLL(ITX_UNROLL)) u_itx (.clk, .rst, .coef_clr(itx_clr), .coef_we(itx_we), .coef_addr(itx_addr), .coef_data(itx_data),
                            .start(itx_start), .tx_sz(t.txsz), .tx_type(t.lossless ? 4'd0 : t.txtype), .bit_depth(hdr.bit_depth), .lossless(t.lossless),
                            .busy(), .done(itx_done), .res_addr, .res_data(), .res_data4,
                            .res_off, .res_flip(flip_lr), .res_tw(tw_px), .res_data16, .res_be16);
    // ipred
    logic edge_we, edge_we4, ip_start, ip_done, ip_ov; logic [1:0] edge_side; logic [7:0] edge_idx; logic [11:0] edge_data; logic [47:0] edge_data4; logic [191:0] ip_pix16; logic [15:0] ip_be16; logic [5:0] ip_ox, ip_oy; logic [11:0] ip_dc;
    logic ft_sel;
    assign ft_sel = (is_dir(mode) && !((t.plane == 2'd0) && bt.use_fi)) ? ((t.plane == 2'd0) ? ft_y : ft_uv) : 1'b0;
    ipred #(.PW(12), .NL(IP_LANES)) u_ip (.clk, .rst, .edge_we, .edge_side, .edge_idx, .edge_data, .edge_we4, .edge_data4,
                           .start(ip_start), .mode, .dc_only(is_cfl), .use_filter_intra(!ii_run && (t.plane == 2'd0) && bt.use_fi), .filter_intra_mode(bt.fi_mode),
                           .angle_delta(ii_run ? 3'sd0 : (t.plane == 2'd0) ? bt.angle_y : bt.angle_uv), .log2w(l2w), .log2h(l2h), .run_off(t.x[3:2]), .bit_depth(hdr.bit_depth),
                           .have_left(have_l), .have_above(have_a), .filter_type(ft_sel), .edge_filter_en(rh.enable_intra_edge_filter),
                           .above_px, .left_px, .busy(), .done(ip_done), .dc_out(ip_dc),
                           .out_valid(ip_ov), .out_x(ip_ox), .out_y(ip_oy), .out_pix16(ip_pix16), .out_be16(ip_be16));
    // cfl
    // The luma under the chroma block is read in aligned runs of 16 samples (the residual add's read) and handed to
    // the block as it arrives; the DC prediction is the predictor's value (dc_only), not read back (K60-174).
    logic cl_lwe, cl_start, cl_done, cl_ov; logic [191:0] cl_pix16; logic [15:0] cl_be16; logic [4:0] cl_ox, cl_oy;
    logic        cq_v, cq2_v, cq_dy, cq2_dy, cl_dy, cl_end;      // a luma run read: issued, a cycle on (two-cycle read)
    logic [4:0]  cq_i, cq2_i;
    logic [1:0]  cq_k, cq2_k, cl_k, cl_nrun;
    logic [PXW-1:0] lx0, ly0;
    assign lx0 = PXW'(t.x << sub_x); assign ly0 = PXW'(t.y << sub_y);
    logic [6:0] l_av_w, l_av_h;
    assign l_av_w = 7'(max_luma_w - lx0); assign l_av_h = 7'(max_luma_h - ly0);
    assign cl_nrun = (7'(tw_px << sub_x) <= 7'd16) ? 2'd0 : 2'((7'(tw_px << sub_x) >> 4) - 7'd1);   // the region's runs of 16, less one
    cfl #(.PW(12), .EL(4)) u_cfl (.clk, .rst, .luma_we(cl_lwe), .luma_data16(fb_rdata16), .luma_row(cq2_i), .luma_run(cq2_k), .luma_second(cq2_dy),
                          .luma_off((7'(tw_px << sub_x) < 7'd16) ? lx0[3:2] : 2'd0),
                          .start(cl_start), .log2w(l2w), .log2h(l2h), .sub_x, .sub_y, .alpha((t.plane == 2'd1) ? bt.cfl_u : bt.cfl_v),
                          .bit_depth(hdr.bit_depth), .luma_avail_w(l_av_w), .dc(ip_dc), .run_off(t.x[3:2]), .busy(), .done(cl_done),
                          .out_valid(cl_ov), .out_x(cl_ox), .out_y(cl_oy), .out_pix16(cl_pix16), .out_be16(cl_be16));
    // quantizer matrix ROM
    logic [16:0] qm_addr; logic [7:0] qm_data;
    qm_rom u_qm (.clk, .addr(qm_addr), .data(qm_data));

    // ================================================================ per-transform-block FSM
    logic tx_ack;                                          // registered: the transform block was fully written (R_MIW)
    // cycle counters per transform-FSM state and per block-FSM state: where reconstruction's clocks go. Never reset
    // except by rst (the host resets the decoder before every frame, so a read after the frame is the frame's
    // histogram). The testbench reads them through the hierarchy; the host reads one at a time through perf_sel /
    // perf_val (dec_host PERF_SEL / PERF_VAL, 2026-11-20: at the 4K size four engines wait on reconstruction for 91 %
    // of a frame, and which state that is could only be seen in simulation). The states are counted a clock late, from
    // registers, so the counters hang off nothing that is timing-critical.
    logic [31:0] perf_rs [0:31];
    logic [31:0] perf_bst [0:31];
    logic [4:0]  perf_rs_q, perf_bst_q;
    logic [31:0] perf_why [0:7];
    logic [31:0] perf_mc [0:31];                             // inside motion compensation (below)
    logic [7:1]  perf_c;
    logic        perf_run;
    always_ff @(posedge clk) begin
        perf_rs_q <= 5'(rs); perf_bst_q <= 5'(bst); perf_run <= !rst;
        if (rst) begin
            for (int i = 0; i < 32; i++) perf_rs[i] <= 32'd0;
            for (int i = 0; i < 32; i++) perf_bst[i] <= 32'd0;
        end else if (perf_run) begin
            perf_rs[perf_rs_q] <= perf_rs[perf_rs_q] + 32'd1;
            perf_bst[perf_bst_q] <= perf_bst[perf_bst_q] + 32'd1;
        end
        perf_val <= perf_sel[6] ? perf_mc[perf_sel[4:0]] : perf_sel[5] ? perf_bst[perf_sel[4:0]] : (perf_sel[4:0] >= 5'd25) ? perf_why[perf_sel[2:0]] : perf_rs[perf_sel[4:0]];
        // why an FSM sits idle with work queued (the transform FSM's unused indices 25 .. 31), from registered conditions
        perf_c <= {ev_valid && (ev_kind == 2'd2),                                                       // 31: a superblock start waits for both FSMs
                   !ev_valid,                                                                           // 30: nothing offered (empty, or held outside: dec_top's counters)
                   (rs == R_IDLE) && ev_valid && (ev_kind == 2'd0) && !blk_ready_q[ev_par],             // 29: a transform block waits for its block's prediction
                   (rs == R_IDLE) && ev_valid && (ev_kind == 2'd0) && blk_ready_q[ev_par] && !tx_nowr && (mc_v_active || !out_drained),   // 28: ... for the MC output to drain
                   (bst == B_IDLE) && nb_valid && blk_ready_q[nb_par] && (rs != R_IDLE) && (tx_par == nb_par),                // 27: the next block waits for the transform FSM on its parity
                   (bst == B_IDLE) && ev_valid && nb_valid && !blk_ready_q[nb_par],                     // 26: the next block waits for the block before it to land
                   (bst == B_IDLE) && ev_valid && !nb_valid};                                           // 25: no block record to take
        if (rst) for (int i = 0; i < 8; i++) perf_why[i] <= 32'd0;
        else for (int i = 1; i < 8; i++) if (perf_c[i]) perf_why[i] <= perf_why[i] + 32'd1;
    end
    // Inside motion compensation (PERF_SEL 64 + 0 .. 27; 2026-11-21): B_MC_FETCH waits for the fetch engine to take the
    // strip AND for room in the run queue, so its 59 % of a 4K frame did not say whether the reference fetch or the
    // filter sets the pace. Conditions registered first, counted a clock late, since the decoder's reset.
    logic [31:0] perf_m;
    logic        perf_pipe;                                  // something is in the fetch engine, the run queue or the filter
    assign perf_pipe = mc_busy || !pq_empty || !rf_pf[5];
    always_ff @(posedge clk) begin
        perf_m <= {lb_mc_pf[2] && lb_v_hold,                                           // 31: a chroma-lane run waits between its filter's sides while the lane is held (the transform FSM or a chroma run of this lane has the chroma write streams)
                   lb_mc_pf[1],                                                      // 30: the chroma lane's vertical side busy
                   lb_mc_pf[0],                                                      // 29: its horizontal side busy
                   lb_req_valid && !lb_acc,                                          // 28: a strip waits for the chroma lane to take it
                   rf_pf[5] && mc_busy,                                             // 27: the filter works, the fetch engine is idle
                   !rf_pf[5] && !mc_busy,                                            // 26: the fetch engine works, the filter is idle
                   !rf_pf[5] && mc_busy,                                             // 25: both work
                   (bst == B_IDLE) && ev_valid && !nb_valid && !perf_pipe,           // 24: no block record to take, nothing in the MC pipeline
                   (bst == B_IDLE) && ev_valid && !nb_valid && perf_pipe,            // 23: no block record to take, the MC pipeline still at work
                   mc_out_valid,                                                     // 22: clocks with a filter output word
                   pw_we && (pw_n != '0),                                            // 21: patch writes of more than one word
                   pw_we,                                                            // 20: patch writes (one to four 4-sample words each, HW8: to eight; the intra block copy's included)
                   (m_axi_rvalid && m_axi_rready) || (m_axi2_rvalid && m_axi2_rready),       // 19: the reference fetch's own read beats (RCH2: clocks with a beat on either channel)
                   (m_axi_arvalid && m_axi_arready) || (m_axi2_arvalid && m_axi2_arready),   // 18: its reads (a patch row or part of one each; RCH2: clocks with a read taken on either channel)
                   rf_pf[5],                                                         // 17: fetch engine idle (nothing outstanding)
                   rf_pf[4],                                                         // 16: its writer waits for the patch buffer the filter reads
                   rf_pf[3],                                                         // 15: rows on their way, none complete: waiting for data
                   rf_pf[2],                                                         // 14: its writer busy
                   rf_pf[1],                                                         // 13: its address side waits for a line buffer (ring full)
                   rf_pf[0],                                                         // 12: its address side idle
                   !out_drained,                                                     // 11: the output and blend pipelines hold words
                   !mc_busy,                                                         // 10: the filter idle
                   mc_pf[3],                                                         //  9: the filter's output FIFO not empty
                   mc_pf[2],                                                         //  8: a run waits between the filter's two sides
                   mc_pf[1] && mc_pf[0],                                             //  7: both sides of the filter busy
                   mc_pf[1],                                                         //  6: the vertical side busy
                   mc_pf[0],                                                         //  5: the horizontal side busy
                   !pq_empty && qh_ready && mc_h_ready && (run_v || rec_held),       //  4: a queued run waits for the blend pipelines / the start handshake
                   !pq_empty && qh_ready && !mc_h_ready,                             //  3: a queued run waits for the filter's horizontal side
                   !pq_empty && !qh_ready,                                           //  2: a queued run waits for its patch
                   (bst == B_MC_FETCH) && rf_req_valid && !pq_full && !rf_req_ready, //  1: the strip waits for the fetch engine
                   (bst == B_MC_FETCH) && rf_req_valid && pq_full};                  //  0: the strip waits for room in the run queue
        if (rst) for (int i = 0; i < 32; i++) perf_mc[i] <= 32'd0;
        else for (int i = 0; i < 32; i++) if (perf_m[i]) perf_mc[i] <= perf_mc[i] + 32'd1;
    end
    logic tx_take, tx_pop;
    assign sb_start = ev_valid && (ev_kind == 2'd2) && (rs == R_IDLE) && ((bst == B_IDLE) || ev_sb_early);
    assign sb_r = ev_sb_r; assign sb_c = ev_sb_c;
    // the block FSM takes the next untaken block record, past the transform events still queued for the current block
    // (early block take, 2026-11-09); one block ahead at most: the parity it reuses must have landed. A transform event
    // waits for ITS block's prediction (the record's parity), not the block FSM's current block.
    // and never into the record slot the transform FSM is still reading: with the early take the next-but-one block (same
    // parity) becomes visible as soon as the current block's last transform event is popped, while that event is still in
    // progress on bq[par] (2026-11-09: the left-column availability flipped mid-edge-preparation, dec_top seed 3 444)
    // across a superblock start (rec_fifo nb_sb): one cycle for that superblock's cdef_idx clear, then the take
    logic blk_take_ok;
    assign blk_take_ok = ev_valid && nb_valid && (bst == B_IDLE) && blk_ready_q[nb_par] && !((rs != R_IDLE) && (tx_par == nb_par));
    assign nb_sb_ack = blk_take_ok && nb_sb;
    assign blk_take = blk_take_ok && !nb_sb;
    assign nb_pop = blk_take && !nb_at_head;
    assign tx_take = ev_valid && (ev_kind == 2'd0) && (rs == R_IDLE) && blk_ready_q[ev_par] && !tx_ack && (tx_nowr || (!mc_v_active && out_drained && !lb_v_active));
    assign tx_pop = tx_take;                                 // popped at take since 2026-11-08 (was at R_MIW: it kept the next block behind the adds)
    assign ev_pop = sb_start || (blk_take && nb_at_head) || tx_pop || (ev_valid && ev_taken);   // a taken block record at the head pops as a no-op
    logic [6:0]  ci, cj;                                   // generic pixel / coefficient counters (row, col)
    logic [8:0]  ek, n_edges;                              // edge entry counter: 0 .. n_edges (the corner)
    logic        ep_valid, ep_const;                       // edge pipeline register
    // above-row groups: entries 0 .. w+h-1 are gathered 4 per read (aligned at t.x); entries past AboveRow's last
    // available sample (above_lim) replicate it, which may lie in an earlier group (last_above)
    logic        ep_grp, ep_rep;                           // landing is a group; group replicates the left neighbour (no above)
    logic [PXW-1:0] ep_xb;                                    // x of the group's first sample
    logic [11:0] last_above;
    logic [11:0] e_rd;                                     // an edge read's answer: the frame memory's, or the unfiltered
    logic [47:0] e_rd4;                                    // last-line copy's for the line above a superblock row
    assign e_rd  = el_sel ? el_rdata  : fb_rdata;
    assign e_rd4 = el_sel ? el_rdata4 : fb_rdata4;
    logic [8:0]  n_above;                                  // above entries, n_edges - n_above left ones: registered in R_SETUP
    logic [1:0]  ep_side; logic [7:0] ep_idx; logic [11:0] ep_val;
    logic        ep2_valid, ep2_const, ep2_grp, ep2_rep;   // the edge pipeline's second stage: the read lands two cycles after
    logic [PXW-1:0] ep2_xb; logic [1:0] ep2_side; logic [7:0] ep2_idx; logic [11:0] ep2_val;   // its issue (2026-10-31)
    logic        px_valid;                                 // generic 1-deep read pipeline
    logic [6:0]  px_i, px_j;
    logic        p_valid;                                  // dequant / add pipelines: previous position issued
    logic [6:0]  pci, pcj;
    logic        d_valid;                                  // dequant pipeline of the residual FSM: previous position issued
    logic [6:0]  dci, dcj;
    logic        p2_valid; logic [6:0] p2ci;               // the add pipeline's extra stage (two-cycle read)
    // The residual add walks a transform block's rows in aligned runs of 16 picture samples (K60-139): aro is the
    // run's first sample minus the block's (a multiple of 4 from -12; aro0 for the row's first run), p_ro / p2_ro
    // the same for the runs in the pipeline. Until 2026-12-01 it walked groups of 4 (cj), 4 samples a clock.
    logic signed [7:0] aro, aro0, p_ro, p2_ro;
    assign aro0 = 8'sd0 - $signed({4'b0000, t.x[3:0]});
    // dequant visits the block's non-zero coefficients only (K60-201): its t.nnz entries of the engine's coefficient
    // store, popped one a clock (registered read) -> position -> quantiser-matrix read -> dequant -> itx coefficient
    // write at that position. The transform engine's array is cleared per block (itx_clr in R_RESID), so positions
    // never written are zero. (Until then: the scan index 0 .. eob - 1 through a scan ROM here, each position read
    // from coef_rd's positional slots, a clock for every zero.)
    logic [10:0] dq_n;                                     // entries popped so far
    logic        sd_valid;                                 // an entry was popped last cycle (it is on cq_data now)
    logic [6:0]  sc_ci, sc_cj;                             // its coefficient row / column
    logic signed [20:0] pq;                                // its value, beside (pci, pcj)
    assign cq_pop = (xs == X_DQ) && (dq_n < t.nnz);
    always_comb begin
        sc_ci = 7'(cq_data[30:21] >> tw_cl2);
        sc_cj = 7'(cq_data[30:21] & ((10'd1 << tw_cl2) - 10'd1));
    end
    logic [11:0] mid_m1, mid_p1, mid;
    assign mid = 12'(13'd1 << (hdr.bit_depth - 4'd1));
    assign mid_m1 = mid - 12'd1;
    assign mid_p1 = mid + 12'd1;
    assign pix_max = 12'((13'd1 << hdr.bit_depth) - 13'd1);

    // edge entry k -> (side, idx, is_const, const value, read coordinates)
    logic        e_const;
    logic [1:0]  e_side;
    logic [7:0]  e_idx;
    logic [11:0] e_val;
    logic [PXW-1:0] e_rx, e_ry;
    always_comb begin
        e_const = 1'b0; e_side = 2'd0; e_idx = 8'd0; e_val = 12'd0; e_rx = t.x; e_ry = t.y;
        if (ek < n_above) begin
            e_side = 2'd0; e_idx = 8'(ek);
            if (have_a) begin
                e_rx = (t.x + PXW'(ek) > above_lim_r) ? above_lim_r : t.x + PXW'(ek); e_ry = t.y - PXW'(1);
            end else if (have_l) begin
                e_rx = t.x - PXW'(1); e_ry = t.y;
            end else begin e_const = 1'b1; e_val = mid_m1; end
        end else if (ek < n_edges) begin
            e_side = 2'd1; e_idx = 8'(ek - n_above);
            if (have_l) begin
                e_rx = t.x - PXW'(1); e_ry = (t.y + PXW'(e_idx) > left_lim_r) ? left_lim_r : t.y + PXW'(e_idx);
            end else if (have_a) begin
                e_rx = t.x; e_ry = t.y - PXW'(1);
            end else begin e_const = 1'b1; e_val = mid_p1; end
        end else begin
            e_side = 2'd2; e_idx = 8'd0;
            if (have_a && have_l) begin e_rx = t.x - PXW'(1); e_ry = t.y - PXW'(1); end
            else if (have_a) begin e_rx = t.x; e_ry = t.y - PXW'(1); end
            else if (have_l) begin e_rx = t.x - PXW'(1); e_ry = t.y; end
            else begin e_const = 1'b1; e_val = mid; end
        end
    end

    // dequant datapath, two stages behind the qm read: pq (the entry's value, registered beside its position) and
    // qm_data are valid for the position issued the cycle before; stage 1 forms the effective quantiser (qm multiply)
    // and registers it with the coefficient and position, stage 2 multiplies, shifts, clamps and writes the itx bank.
    // (In one cycle the two chained
    // multiplies into the bank RAM were the decoder's worst path, -3.8 ns at 100 MHz.)
    // Stage 3 (2026-11-17): the product is registered (dq_full_r, the multiplier's own output register) and the
    // absolute value, shift, clamp and the bank write follow the clock after; q_eff_r -> the 40-bit multiply -> clamp ->
    // the transform engine's write vector was 18 levels and 249 near-critical endpoints of the routed 100 MHz image.
    // R_DQ_LAST2 is the extra clock the last coefficient needs to land.
    logic        dq_v3;
    logic [6:0]  dq_ci3, dq_cj3;
    logic signed [39:0] dq_full_r;
    logic [17:0] q_eff, q_eff_r;
    logic signed [20:0] q_data_r;
    logic        dq_v2;                                     // stage 2 holds a coefficient to write
    logic [6:0]  dq_ci2, dq_cj2;
    logic signed [39:0] dq_full;
    logic [23:0] dq_abs;
    logic [23:0] dq_sh;
    logic signed [TW-1:0] dq_out;
    logic signed [20:0] lim_pos;
    always_comb begin
        begin
            logic [14:0] qv;
            logic [22:0] prod;
            qv = (dci == 7'd0 && dcj == 7'd0) ? dc_q_r : ac_q_r;  // dequant of the position issued last cycle
            prod = 23'(qv) * 23'(qm_data);
            q_eff = use_qm_r ? 18'((prod + 23'd16) >> 5) : 18'(qv);
        end
        dq_full = 40'(q_data_r) * 40'(signed'({1'b0, q_eff_r}));
        dq_abs = (dq_full_r < 0) ? 24'(-dq_full_r) : 24'(dq_full_r);       // & 0xFFFFFF
        dq_sh = dq_abs >> dq_shift;
        lim_pos = 21'sd1 <<< (5'(hdr.bit_depth) + 5'd7);          // 1 << (7 + BitDepth), up to 2^19
        begin
            logic signed [24:0] v;
            v = (dq_full_r < 0) ? -$signed({1'b0, dq_sh}) : $signed({1'b0, dq_sh});
            if (v < -25'(lim_pos)) dq_out = TW'(-25'(lim_pos));
            else if (v > 25'(lim_pos) - 25'sd1) dq_out = TW'(25'(lim_pos) - 25'sd1);
            else dq_out = TW'(v);
        end
    end
    // The transform block's quantisers are registered (K60-183): dc_q / ac_q follow from the block's record and the
    // tile's header through the segment's quantiser index, two clamps and the 256-entry tables, and stood in front
    // of the quantiser-matrix multiply in every dequant clock (2.86 ns in the decoder to q_eff_r). They are constant
    // over the transform block, which is taken (t, tx_par) at least three clocks before its first coefficient is
    // dequantised (R_SETUP, R_RESID, R_DQ's first position), so a register loaded every clock holds them by then.
    always_ff @(posedge clk) begin
        dc_q_r <= dc_q; ac_q_r <= ac_q; use_qm_r <= use_qm;
`ifndef SYNTHESIS
        if (!rst && d_valid && (xs == X_DQ || xs == X_DQ_LAST) && {dc_q_r, ac_q_r, use_qm_r} !== {dc_q, ac_q, use_qm})
            $fatal(1, "recon_top: the registered quantisers (%0d, %0d, qm %b) are not the transform block's (%0d, %0d, qm %b)", dc_q_r, ac_q_r, use_qm_r, dc_q, ac_q, use_qm);
`endif
    end
    always_ff @(posedge clk) begin                            // dequant stage 1 -> 2
        dq_v2 <= d_valid && (xs == X_DQ || xs == X_DQ_LAST) && !rst;
        dq_ci2 <= dci; dq_cj2 <= dcj; q_eff_r <= q_eff; q_data_r <= pq;
        dq_v3 <= dq_v2 && !rst; dq_ci3 <= dq_ci2; dq_cj3 <= dq_cj2; dq_full_r <= dq_full;
    end
    // recon add datapath: residual columns cj .. cj+3 of row ci map to the aligned picture group starting at
    // row ci and the run at offset aro are being read, (pci, p_ro) is the run being added and written; a horizontally
    // flipped transform is mirrored inside itx2d's residual port (res_flip), so the picture is walked left to right
    logic [6:0]  add_yy;
    // The written group's picture position, registered with (pci, pcj): the flip arithmetic and the block offset
    // then sit a cycle ahead of the frame memory's write address (31 logic levels from the transform-size register
    // to the UltraRAM address pin was the core build's worst clock-crossing path at 100 MHz).
    logic [FBX-1:0] padd_x_r;
    logic [FBY-1:0] padd_y_r;
    logic [FBX-1:0] p2add_x_r; logic [FBY-1:0] p2add_y_r;
    // The sum is registered too and written the cycle after: the residual read out of the transform engine's
    // banks, the add, the clamp and the frame memory's write-port mux and capture were one path (0.00 ns at 80 MHz,
    // 2026-10-18). Groups of a block are each written once and read (for the prediction) before their own add, so
    // the later landing changes nothing; R_ADD_LAST2 .. R_ADD_LAST4 drain the last write before R_FIN.
    // Stages: R_ADD issues the read of row ci, run aro -> p: (pci, p_ro) issued -> p2: res_addr / res_off out,
    // prediction fb_rdata16 in -> q: prediction held in fb16_q, residual res_data16 / res_be16 in, sum -> a: add_r
    // written with abe_r (the samples of the run that lie inside the block).
    logic           q_valid;
    logic [191:0]   fb16_q;
    logic [FBX-1:0] qadd_x_r;
    logic [FBY-1:0] qadd_y_r;
    logic           a_valid;
    logic [191:0]   add_r;
    logic [15:0]    abe_r;
    logic [FBX-1:0] aadd_x_r;
    logic [FBY-1:0] aadd_y_r;
    assign add_yy = flip_ud ? 7'(th_px - 7'd1 - ci) : ci;
    logic [191:0] add_out16;
    always_comb begin
        for (int m = 0; m < 16; m++) begin
            logic signed [TW:0] sum;
            logic [TW-1:0] r;
            r = res_data16[m * TW +: TW];
            sum = $signed({1'b0, (TW - 12)'(0), fb16_q[m*12 +: 12]}) + $signed({r[TW-1], r});
            add_out16[m*12 +: 12] = (sum < 0) ? 12'd0 : (sum > $signed({1'b0, (TW - 12)'(0), pix_max})) ? pix_max : 12'(sum);
        end
    end
    always_ff @(posedge clk) begin                            // residual stage: the prediction group read last cycle waits
        p2_valid <= p_valid && (rs == R_ADD || rs == R_ADD_LAST) && !rst;  // the prediction read lands two cycles after the
        p2add_x_r <= padd_x_r; p2add_y_r <= padd_y_r; p2ci <= pci; p2_ro <= p_ro;   // issue (2026-10-31): one more stage, res_addr from p2
        q_valid <= p2_valid && (rs == R_ADD || rs == R_ADD_LAST || rs == R_ADD_LAST2) && !rst;   // for the residual (itx2d answers a cycle
        fb16_q <= fb_rdata16; qadd_x_r <= p2add_x_r; qadd_y_r <= p2add_y_r;   // after res_addr since 2026-10-26)
    end
    always_ff @(posedge clk) begin                            // add stage: the sum, written the cycle after
        a_valid <= q_valid && !rst;
        add_r <= add_out16; abe_r <= res_be16; aadd_x_r <= qadd_x_r; aadd_y_r <= qadd_y_r;
    end

    // the luma row of chroma row ci: the last available row (pair) again below the available luma (the spec's
    // Min(lumaY, MaxLumaH - (1 << subY)))
    logic [6:0] cl_ly, cl_ly_lim;
    always_comb begin
        cl_ly_lim = l_av_h - (7'd1 << sub_y);
        cl_ly = 7'(ci << sub_y);
        if (cl_ly > cl_ly_lim) cl_ly = cl_ly_lim;
    end
    logic [PXW-1:0] ip_wx, cl_wx;                             // the picture x of the predictor's group, of CfL's
    assign ip_wx = t.x + PXW'(ip_ox);
    assign cl_wx = t.x + PXW'(cl_ox);
`ifndef SYNTHESIS
    // the predictor's group lies in one run of 16: a block narrower than 16 sits at a multiple of its width
    always_ff @(posedge clk)
        if (!rst && rs == R_IP_W && ip_ov && (ip_be16 == 16'd0 || (ip_be16[15] && ip_be16[0] && ip_be16 != 16'hFFFF)
                                              || 32'(ip_wx[3:0]) + 32'($countones(ip_be16)) > 32'd16 || !ip_be16[ip_wx[3:0]]))
            $fatal(1, "recon_top: intra group at x %0d (block x %0d, w %0d) does not fit its run of 16: be %h", ip_wx, t.x, tw_px, ip_be16);
`endif
`ifndef SYNTHESIS
    // CfL: a group lies in one run of 16, and the luma region starts at a multiple of its width (of 16 if wider)
    always_ff @(posedge clk) if (!rst) begin
        if (rs == R_CFL_W && cl_ov && (32'(cl_wx[3:0]) + 32'($countones(cl_be16)) > 32'd16 || !cl_be16[cl_wx[3:0]]))
            $fatal(1, "recon_top: CfL group at x %0d (block x %0d, w %0d) does not fit its run of 16: be %h", cl_wx, t.x, tw_px, cl_be16);
        if (rs == R_CFL_L && ((7'(tw_px << sub_x) >= 7'd16) ? (lx0[3:0] != 4'd0) : (32'(lx0[3:0]) + 32'(tw_px << sub_x) > 32'd16)))
            $fatal(1, "recon_top: CfL luma region at x %0d, %0d wide, is not in one run of 16 / not aligned", lx0, tw_px << sub_x);
    end
`endif
    // ---------------------------------------------------------------- combinational outputs
    always_comb begin
        fb_re = 1'b0; fb_we = 1'b0; fb_plane = t.plane; fb_x = '0; fb_y = '0; fb_wdata = 12'd0; fb_edge = 1'b0;
        fb2_we = 1'b0; fb2_plane = t.plane; fb2_x = '0; fb2_y = '0; fb2_wdata = 12'd0;
        fb4_we = 1'b0; fb4_plane = t.plane; fb4_x = '0; fb4_y = '0; fb4_wdata = 48'd0; fb4_be = 4'hF;
        fb_r16 = 1'b0; fb16_we = 1'b0; fb16_plane = t.plane; fb16_x = '0; fb16_y = '0; fb16_wdata = '0; fb16_be = '0;
        fb4b_we = 1'b0; fb4b_plane = r_pl; fb4b_x = '0; fb4b_y = '0; fb4b_wdata = 48'd0;
        edge_we = 1'b0; edge_side = ep2_side; edge_idx = ep2_idx; edge_data = ep2_const ? ep2_val : e_rd;
        edge_we4 = 1'b0;
        for (int l = 0; l < 4; l++) begin                                    // group lanes with the clamp to above_lim
            logic [PXW-1:0] gx;
            gx = ep2_xb + PXW'(l);
            if (ep2_const) edge_data4[l * 12 +: 12] = ep2_val;
            else if (ep2_rep) edge_data4[l * 12 +: 12] = e_rd;
            else if (gx <= above_lim_r) edge_data4[l * 12 +: 12] = e_rd4[l * 12 +: 12];
            else if (above_lim_r >= ep2_xb) edge_data4[l * 12 +: 12] = e_rd4[(above_lim_r - ep2_xb) * 12 +: 12];
            else edge_data4[l * 12 +: 12] = last_above;
        end
        itx_we = 1'b0; itx_addr = 10'd0; itx_data = '0;
        cl_lwe = cq2_v;                                   // a CfL luma run lands two cycles after its read
        res_addr = 12'({p2ci[5:0], 6'd0}); res_off = p2_ro;   // residual of the run whose prediction lands this cycle (two-cycle read)
        pm_plane = (t.plane != 2'd0); pm_x = 6'(t.x - base_x + PXW'(cj)); pm_y = 6'(t.y - base_y + PXW'(ci));
        qm_addr = qm_lvl_base(qm_lvl) + ((t.plane != 2'd0) ? 17'(QM_PLANE_STRIDE) : 17'd0) + 17'(qm_offset(t.txsz)) + (17'(sc_ci) << tw_cl2) + 17'(sc_cj);
        itx_clr = (xs == X_CLR);
        // dequant: one non-zero coefficient per clock, by the residual FSM (K60-206)
        if (dq_v3 && (xs == X_DQ || xs == X_DQ_LAST || xs == X_DQ_LAST2 || xs == X_START)) begin itx_we = 1'b1; itx_addr = {dq_ci3[4:0], dq_cj3[4:0]}; itx_data = dq_out; end
        case (rs)
            R_PAL, R_PAL_LAST: begin
                // pm_idx holds the index for (px_i, px_j) issued last cycle
                if (px_valid) begin
                    fb2_we = 1'b1; fb2_x = FBX'(t.x + PXW'(px_j)); fb2_y = FBY'(t.y + PXW'(px_i));
                    fb2_wdata = pal_cols[12 * pm_idx +: 12];
                end
            end
            R_EDGE: begin
                if (ek < n_above) begin                                      // above row: one aligned group of 4 per read
                    if (have_a_r) begin fb_re = 1'b1; fb_x = FBX'(t.x + PXW'(ek)); fb_y = FBY'(t.y - PXW'(1)); end
                    else if (have_l_r) begin fb_re = 1'b1; fb_x = FBX'(t.x - PXW'(1)); fb_y = FBY'(t.y); end
                end else if (ek <= n_edges && !e_const) begin fb_re = 1'b1; fb_x = FBX'(e_rx); fb_y = FBY'(e_ry); end
                fb_edge = fb_re;
                if (ep2_valid && !ep2_grp) edge_we = 1'b1;
                if (ep2_valid && ep2_grp) edge_we4 = 1'b1;
            end
            // the intra prediction: a group of a row in its aligned run of 16 samples, as the predictor positions it
            // (K60-172; until then four samples a clock through fb4)
            R_IP_W: if (ip_ov) begin
                fb16_we = 1'b1; fb16_x = FBX'({ip_wx[PXW-1:4], 4'd0}); fb16_y = FBY'(t.y + PXW'(ip_oy)); fb16_wdata = ip_pix16; fb16_be = ip_be16;
            end
            R_CFL_L: if (!cl_end) begin
                // the luma (plane 0) under chroma row ci: run cl_k of the region, the upper or the lower row of the pair
                fb_plane = 2'd0; fb_re = 1'b1; fb_r16 = 1'b1;
                fb_x = FBX'({lx0[PXW-1:4], 4'd0}) + FBX'({cl_k, 4'd0}); fb_y = FBY'(ly0 + PXW'(cl_ly) + PXW'(cl_dy));
            end
            R_CFL_W: if (cl_ov) begin
                fb16_we = 1'b1; fb16_x = FBX'({cl_wx[PXW-1:4], 4'd0}); fb16_y = FBY'(t.y + PXW'(cl_oy)); fb16_wdata = cl_pix16; fb16_be = cl_be16;
            end
            // dequant: one non-zero coefficient per clock
            // residual add: read the run of 16 at (row ci, offset aro), write the run added three cycles before
            R_ADD, R_ADD_LAST, R_ADD_LAST2, R_ADD_LAST3, R_ADD_LAST4: begin
                if (rs == R_ADD) begin fb_re = 1'b1; fb_r16 = 1'b1; fb_x = FBX'(t.x + PXW'(aro)); fb_y = FBY'(t.y + PXW'(add_yy)); end
                if (a_valid) begin fb16_we = 1'b1; fb16_x = aadd_x_r; fb16_y = aadd_y_r; fb16_wdata = add_r; fb16_be = abe_r; end
            end
            default: ;
        endcase
        // intra block copy: the ring loader's reads on the MC path own the read port while the transform FSM is idle
        if (ff_fb_re) begin fb_edge = 1'b0; fb_re = 1'b1; fb_r16 = 1'b0; fb_plane = ff_fb_plane; fb_x = ff_fb_x; fb_y = ff_fb_y; end
        // motion compensation output: 4 samples at (strip origin + out_x, + out_y); a 2-wide unit at an x offset of 2
        // within its 4-group is lane-shifted (the frame memory's 4-wide port is aligned)
        mc_ox = r_px + PXW'(mc_out_x);
        mc_osh = mc_ox[1:0];
        if (mc_out_valid && mc_out_wide) begin
            // a wide run's entry: its words in the aligned run of 16 they start in (pc_fb4 below: never with another write of port 0)
            fb16_we = 1'b1; fb16_plane = r_pl; fb16_x = FBX'({mc_ox[PXW-1:4], 4'd0}); fb16_y = FBY'(r_py + PXW'(mc_out_y));
            fb16_wdata = 192'(mc_out_pix16) << (48 * mc_ox[3:2]);
            fb16_be = 16'((mc_out_n == 2'd3) ? 16'hFFFF : (mc_out_n == 2'd2) ? 16'h0FFF : (mc_out_n == 2'd1) ? 16'h00FF : 16'h000F) << (4 * mc_ox[3:2]);
        end else if (mc_out_valid && !r_ob_active && !r_ii_active && !(r_mb_active && r_l)) begin
            fb4_we = 1'b1; fb4_plane = r_pl;
            fb4_x = FBX'({mc_ox[PXW-1:2], 2'b00}); fb4_y = FBY'(r_py + PXW'(mc_out_y));
            fb4_wdata = mc_out_pix4 << (12 * mc_osh); fb4_be = mc_out_mask << mc_osh;
            if (mc_out_valid_b) begin                        // the next group of the row through the second stream
                fb4b_we = 1'b1; fb4b_x = FBX'({mc_ox[PXW-1:2], 2'b00}) + FBX'(4); fb4b_y = FBY'(r_py + PXW'(mc_out_y)); fb4b_wdata = mc_out_pix4_b;
            end
        end
        // OBMC: read the group to blend (stage A), write the blended group (stage B)
        if (ob_rd_v) begin fb_edge = 1'b0; fb_re = 1'b1; fb_r16 = 1'b0; fb_plane = r_pl; fb_x = FBX'(ob_a_x); fb_y = FBY'(ob_a_y); end
        if (ob_wr_v) begin fb4_we = 1'b1; fb4_plane = r_pl; fb4_x = FBX'(ob_b_x); fb4_y = FBY'(ob_b_y); fb4_wdata = ob_b_pix; fb4_be = ob_b_be; end
        if (mb_b_v) begin fb4_we = 1'b1; fb4_plane = r_pl; fb4_x = FBX'(mb_b_x); fb4_y = FBY'(mb_b_y); fb4_wdata = mb_b_pix; fb4_be = mb_b_be; end
    end
    assign busy = (rs != R_IDLE) || (bst != B_IDLE) || !blk_ready_q[0] || !blk_ready_q[1] || mi_blk_busy || mi_tx_busy;
`ifndef SYNTHESIS
    // a second word comes only with a first one that is written directly, at an aligned group
    always_ff @(posedge clk)
        if (!rst && mc_out_valid_b && !(mc_out_valid && !r_ob_active && !r_ii_active && !r_mb_active && mc_osh == 2'd0))
            $fatal(1, "recon_top: a second motion-compensation word without a direct, aligned first one");
    // a wide entry belongs to a direct run and ends inside its aligned run of 16
    always_ff @(posedge clk)
        if (!rst && mc_out_valid && mc_out_wide && (r_ob_active || r_ii_active || r_mb_active || mc_osh != 2'd0 || (3'(mc_ox[3:2]) + 3'(mc_out_n) > 3'd3)))
            $fatal(1, "recon_top: a wide motion-compensation entry that is not direct or leaves its run of 16 (x %0d, %0d words)", mc_ox, mc_out_n + 1);
`endif
`ifndef SYNTHESIS
    // Shared-port claims (simulation only). The frame-memory ports fb4 / fb2 (writes) and fb (reads) are driven from
    // several places in the combinational block above, last assignment wins, so two claims in one cycle are one access
    // silently dropped. 2026-11-07: since the block-ahead fetch (fc34a84) the next plane's inter-intra intra write (R_IP_W)
    // could meet the previous plane's blend write (ob_wr_v) on fb4; Argon test7588_6663 frame 8 lost chroma (0,79) that
    // way (fixed in B_MC_PL). Fatal, so a twin or the nightly fails on the first collision whatever the pixels do.
    logic [4:0] pc_fb4; logic [1:0] pc_fb2; logic [5:0] pc_fb;
    always_comb begin
        pc_fb4 = {((rs == R_IP_W) && ip_ov) || ((rs == R_CFL_W) && cl_ov),
                  (rs == R_ADD || rs == R_ADD_LAST || rs == R_ADD_LAST2 || rs == R_ADD_LAST3 || rs == R_ADD_LAST4) && a_valid,
                  mc_out_valid && !r_ob_active && !r_ii_active && !(r_mb_active && r_l),
                  ob_wr_v, mb_b_v};
        pc_fb2 = {(rs == R_PAL || rs == R_PAL_LAST) && px_valid, 1'b0};
        pc_fb  = {(rs == R_EDGE) && ((ek < n_above) ? (have_a_r || have_l_r) : (ek <= n_edges && !e_const)),
                  (rs == R_CFL_L) && !cl_end, 1'b0, rs == R_ADD,
                  ff_fb_re, ob_rd_v};
    end
    always_ff @(posedge clk) if (!rst) begin
        if ($countones(pc_fb4) > 1) $fatal(1, "[rc] t=%0t fb4 write port claimed twice: ip %0d add %0d mc %0d ob %0d mb %0d (rs %0d bst %0d)", $time, pc_fb4[4], pc_fb4[3], pc_fb4[2], pc_fb4[1], pc_fb4[0], rs, bst);
        if ($countones(pc_fb2) > 1) $fatal(1, "[rc] t=%0t fb2 write port claimed twice: pal %0d cfl %0d (rs %0d bst %0d)", $time, pc_fb2[1], pc_fb2[0], rs, bst);
        if ($countones(pc_fb) > 1)  $fatal(1, "[rc] t=%0t fb read port claimed twice: claims %b (edge cfl_l cfl_d add ff ob_rd; rs %0d bst %0d)", $time, pc_fb, rs, bst);
    end
    // heartbeat (simulation only): where reconstruction stands every 2^18 cycles while busy, for a twin that stalls silently
    int rc_hb;
    always_ff @(posedge clk) begin
        rc_hb <= rst ? 0 : rc_hb + 1;
        if (sb_start)
            $display("[rc] t=%0t sb_start (%0d,%0d) hdr cols %0d..%0d rows %0d..%0d", $time, ev_sb_r, ev_sb_c, hdr.mi_col_start, hdr.mi_col_end, hdr.mi_row_start, hdr.mi_row_end);
        if (busy && rc_hb[17:0] == 18'd0) begin
            $display("[rc] t=%0t hb: rs %0d bst %0d blk_ready %0d mi_blk_busy %0d mi_tx_busy %0d | sb (%0d,%0d) hdr cols %0d..%0d rows %0d..%0d sb128 %0d | ev valid %0d kind %0d",
                     $time, rs, bst, blk_ready, mi_blk_busy, mi_tx_busy, l_sb_r, l_sb_c, hdr.mi_col_start, hdr.mi_col_end, hdr.mi_row_start, hdr.mi_row_end, hdr.sb128, ev_valid, ev_kind);
        end
    end
    // the MC fetch wait, for a heartbeat stuck in B_MC_FETCH (2026-10-31: test4592, the nightly's whole-picture intrabc
    // hang): which loader is waited for, its state and the patch rows each was asked for. The loaders only exist in the
    // inter build (g_inter), so the display lives in a generate: the intra-only build (K26) has no g_inter to name.
    generate if (1) begin : g_hb_mc
        always_ff @(posedge clk)
            if (busy && rc_hb[17:0] == 18'd0 && bst == B_MC_FETCH)
                $display("[rc]   mc_fetch: ibc %0d | rf req_valid %0d ready %0d wait %0d done %0d st %0d rows [%0d,%0d) x0 %0d y0 %0d w %0d h %0d | ff req_valid %0d ready %0d pend %0d wait %0d done %0d st %0d rows [%0d,%0d)",
                         mc_ibc, rf_req_valid, rf_req_ready, rf_wait, rf_done, g_inter.u_rf.st, rf_r_lo, rf_r_hi, rf_x0, rf_y0, rf_w, rf_h,
                         ff_req_valid, ff_req_ready, ff_pend, ff_wait, ff_done, g_inter.u_ff.st, ff_r_lo, ff_r_hi);
    end endgenerate
`endif
    assign mi_tx_plane = t.plane; assign mi_tx_sz = t.txsz;
    assign mi_tx_row = MIW'(t.y >> 2); assign mi_tx_col = MIW'(t.x >> 2);          // plane 4x4 units
    assign mi_tx_w4 = step_x; assign mi_tx_h4 = step_y;

    // ---------------------------------------------------------------- sequential
    always_ff @(posedge clk) begin
        tx_ack <= 1'b0; itx_start <= 1'b0; ip_start <= 1'b0; cl_start <= 1'b0; mi_tx_we <= 1'b0; ii_done <= 1'b0;
        ep2_valid <= ep_valid && !rst; ep2_const <= ep_const; ep2_grp <= ep_grp; ep2_rep <= ep_rep;   // second stages (two-cycle read)
        ep2_xb <= ep_xb; ep2_side <= ep_side; ep2_idx <= ep_idx; ep2_val <= ep_val;
        cq2_v <= cq_v && !rst; cq2_i <= cq_i; cq2_k <= cq_k; cq2_dy <= cq_dy;
        if (rst) begin
            rs <= R_IDLE; xs <= X_IDLE; d_valid <= 1'b0; max_luma_w <= PXW'(0); max_luma_h <= PXW'(0); ii_run <= 1'b0; tx_quiet <= 1'b0; cq_v <= 1'b0;
            bdf_wr <= '0; fy <= '0; l_sb_r <= '0; l_sb_c <= '0;
        end else begin
            // 5.11.3 clear_block_decoded_flags at each superblock start
            if (sb_start) begin bdf_wr <= '0; l_sb_r <= sb_r; l_sb_c <= sb_c; end
            case (rs)
                R_IDLE: if (tx_take) begin
                    t <= ev_tx; t_par <= ev_par; rs <= R_SETUP; tx_quiet <= tx_nowr;
                end else if (ii_req) begin
                    tx_quiet <= 1'b0;
                    // inter-intra: the intra prediction of the plane block through the edge / ipred flow
                    t <= '{plane: ii_pl, x: ii_x, y: ii_y, txsz: ii_txsz, txtype: 4'd0, skip: 1'b1, lossless: 1'b0, nnz: 11'd0};
                    ii_run <= 1'b1; rs <= R_SETUP;
                end
                R_SETUP: begin
                    ci <= 7'd0; cj <= 7'd0; px_valid <= 1'b0; ek <= 9'd0; ep_valid <= 1'b0;
                    cl_k <= 2'd0; cl_dy <= 1'b0; cl_end <= 1'b0;
                    n_above <= 9'(tw_px) + (need_ar ? 9'(th_px) : 9'd0);
                    n_edges <= 9'(tw_px) + 9'(th_px) + (need_ar ? 9'(th_px) : 9'd0) + (need_bl ? 9'(tw_px) : 9'd0);
                    above_lim_r <= above_lim; left_lim_r <= left_lim;
                    if (ii_run) rs <= R_EDGE;                           // inter-intra: the intra prediction of the block
                    else if (bt.intrabc || bt.is_inter) rs <= R_RESID;  // predicted whole by the block copy / motion compensation (this event's block)
                    else if (is_pal) rs <= R_PAL;
                    else rs <= R_EDGE;
                end
                // ---- palette prediction: issue map read for (ci, cj), write the previous pixel
                R_PAL: begin
                    px_valid <= 1'b1; px_i <= ci; px_j <= cj;
                    if (cj + 7'd1 < tw_px) cj <= cj + 7'd1;
                    else begin
                        cj <= 7'd0;
                        if (ci + 7'd1 < th_px) ci <= ci + 7'd1;
                        else rs <= R_PAL_LAST;
                    end
                end
                R_PAL_LAST: begin px_valid <= 1'b0; ci <= 7'd0; cj <= 7'd0; rs <= R_RESID; end
                // ---- edge preparation (7.11.2.1), pipelined: issue entry ek, write entry ek-1
                R_EDGE: begin
                    if (ep2_valid && ep2_grp && !ep2_const && !ep2_rep && above_lim_r >= ep2_xb && above_lim_r <= ep2_xb + PXW'(3))
                        last_above <= e_rd4[(above_lim_r - ep2_xb) * 12 +: 12];
                    if (ek < n_above) begin                                  // above row, groups of 4
                        ep_valid <= 1'b1; ep_grp <= 1'b1; ep_side <= 2'd0; ep_idx <= 8'(ek); ep_xb <= t.x + PXW'(ek);
                        ep_const <= !have_a && !have_l; ep_val <= mid_m1; ep_rep <= !have_a && have_l;
                        ek <= ek + 9'd4;
                    end else if (ek <= n_edges) begin
                        ep_valid <= 1'b1; ep_grp <= 1'b0; ep_side <= e_side; ep_idx <= e_idx; ep_const <= e_const; ep_val <= e_val;
                        ek <= ek + 9'd1;
                    end else begin
                        ep_valid <= 1'b0;
                        if (!ep_valid && !ep2_valid) begin ip_start <= 1'b1; rs <= R_IP_W; end   // the last edge write has landed
                    end
                end
                R_IP_W: if (ip_done) begin
                    ci <= 7'd0; cj <= 7'd0; px_valid <= 1'b0;
                    if (ii_run) begin ii_run <= 1'b0; ii_done <= 1'b1; rs <= R_IDLE; end
                    else rs <= is_cfl ? R_CFL_L : R_RESID;
                end
                // ---- CfL: load the luma region, then the DC prediction, run, write back
                // (R_CFL_D / R_CFL_D2, the DC prediction read back a sample a clock, are not entered since K60-174; the
                // names stay because the host reads the state counters by index)
                R_CFL_L: begin
                    cq_v <= !cl_end; cq_i <= ci[4:0]; cq_k <= cl_k; cq_dy <= cl_dy;
                    if (!cl_end) begin
                        if (sub_y && !cl_dy) cl_dy <= 1'b1;
                        else begin
                            cl_dy <= 1'b0;
                            if (cl_k != cl_nrun) cl_k <= cl_k + 2'd1;
                            else begin
                                cl_k <= 2'd0;
                                if (ci + 7'd1 < th_px) ci <= ci + 7'd1;
                                else cl_end <= 1'b1;
                            end
                        end
                    end else if (!cq_v && !cq2_v) begin                  // the last run has been handed over
                        cl_start <= 1'b1; cl_end <= 1'b0; ci <= 7'd0; rs <= R_CFL_W;
                    end
                end
                R_CFL_W: if (cl_done) begin ci <= 7'd0; cj <= 7'd0; rs <= R_RESID; end
                // ---- residual: dequantised and transformed by the residual FSM xs beside the prediction states (K60-206);
                // here the block waits for it (R_DQ .. R_ITX_W are no longer entered: the names stay because the host
                // reads the state counters by index)
                R_RESID: begin
                    ci <= 7'd0; cj <= 7'd0; p_valid <= 1'b0;
                    if (t.skip || t.nnz == 11'd0) rs <= R_FIN;
                    else if (xs == X_RDY) begin aro <= aro0; rs <= R_ADD; end
                end
                R_ADD: begin                             // read the run at (row ci, offset aro); an earlier run is added and written this cycle
                    p_valid <= 1'b1; pci <= ci; p_ro <= aro;
                    padd_x_r <= FBX'(t.x + PXW'(aro));
                    padd_y_r <= FBY'(t.y + PXW'(flip_ud ? 7'(th_px - 7'd1 - ci) : ci));
                    if (aro + 8'sd16 < $signed({1'b0, tw_px})) aro <= aro + 8'sd16;
                    else if (ci + 7'd1 < th_px) begin aro <= aro0; ci <= ci + 7'd1; end
                    else rs <= R_ADD_LAST;
                end
                R_ADD_LAST: begin p_valid <= 1'b0; rs <= R_ADD_LAST2; end
                R_ADD_LAST2: begin rs <= R_ADD_LAST3; end
                R_ADD_LAST3: begin rs <= R_ADD_LAST4; end
                R_ADD_LAST4: begin rs <= R_FIN; end          // one more drain state: the last prediction lands a cycle later
                // ---- bookkeeping + ack
                R_FIN: begin
                    // mark the block's area: one row per clock, rows sb_row_p+1 .. sb_row_p+step_y (the RAM write
                    // and the row read on port A follow fy above)
                    bdf_wr[bdf_a_fin] <= 1'b1;
                    if (t.plane == 2'd0) begin max_luma_w <= t.x + PXW'(tw_px); max_luma_h <= t.y + PXW'(th_px); end
                    if (fy + 5'd1 >= step_y) begin fy <= '0; rs <= R_MIW; end
                    else fy <= fy + 5'd1;
                end
                R_MIW: if (!mi_tx_busy && !mi_tx_we) begin       // LoopfilterTxSizes over the transform block's area
                    mi_tx_we <= 1'b1; tx_ack <= 1'b1; rs <= R_IDLE;
                end
                default: rs <= R_IDLE;
            endcase
            // ---- the residual path of the transform block in t, beside the block FSM's prediction states (K60-206):
            // clear the transform's array, pop and dequantise the block's non-zero coefficients, run the transform,
            // hold the result until the add has read it (R_FIN). It reads nothing of the picture or the prediction.
            case (xs)
                X_IDLE: if (!t.skip && t.nnz != 11'd0 && ((rs == R_SETUP && !ii_run && !xs_pal) || rs == R_PAL_LAST)) xs <= X_CLR;
                X_CLR: begin d_valid <= 1'b0; sd_valid <= 1'b0; dq_n <= 11'd0; xs <= X_DQ; end   // itx coefficient array cleared this cycle (itx_clr)
                X_DQ: begin                              // pop an entry (cq_pop); the entry popped before is on cq_data: its position reads qm; the one before that is dequantised
                    sd_valid <= cq_pop;
                    if (cq_pop) dq_n <= dq_n + 11'd1;
                    d_valid <= sd_valid; dci <= sc_ci; dcj <= sc_cj; pq <= $signed(cq_data[20:0]);
                    if (!cq_pop && !sd_valid) xs <= X_DQ_LAST;
                end
                X_DQ_LAST: begin d_valid <= 1'b0; xs <= X_DQ_LAST2; end
                X_DQ_LAST2: xs <= X_START;
                X_START: begin itx_start <= 1'b1; xs <= X_W; end   // the last coefficient lands this cycle
                X_W: if (itx_done) xs <= X_RDY;
                X_RDY: if (rs == R_FIN) xs <= X_IDLE;
                default: xs <= X_IDLE;
            endcase
        end
    end
endmodule
