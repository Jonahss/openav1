// Coefficient reader: spec 5.11.39 coeffs( ) for one transform block, minus what the block level owns.
//
// Phase A (start_a): decodes all_zero with the caller-supplied context (all_zero_ctx needs the above/left
//   level contexts and the residual block size, which live at block level).
// Phase B (start_b, after the caller has read/derived PlaneTxType): eob, levels (with the coefficient
//   context engine), signs, Golomb escapes. Produces the block's non-zero coefficients of Quant (pushed into the
//   coefficient store below), their count, eob, culLevel and dcCategory for the caller's context-array update.
//
// Storage: lev[1024] 4-bit saturated levels for the context neighbourhood reads (distributed RAM behind a valid bit
// per coefficient), the stack of the block's non-zero levels, and the coefficient store (K60-201): a first-in
// first-out memory of CQ_DEPTH entries {position, value}, one per non-zero coefficient, written by the sign pass
// in scan order and popped by reconstruction, the blocks in decode order. The caller starts phase B only while
// cq_room says the store can take the block's largest possible count, so a push never waits.
module coef_rd
  import cdf_map_pkg::*;
  import tx_tables_pkg::*;
#(
    parameter int CQ_DEPTH = 16384           // entries of the coefficient store: a power of two, at least 1024 (one block)
) (
    input  logic              clk,
    input  logic              rst,
    // block configuration (stable from start_a to the end of phase B)
    input  logic [4:0]        cfg_tx,        // txSz
    input  logic              cfg_ptype,     // plane > 0
    // phase A
    input  logic              start_a,
    input  logic [3:0]        az_ctx,        // all_zero context 0..12
    output logic              done_a,
    output logic              all_zero,
    // phase B
    input  logic              start_b,
    input  logic [3:0]        tx_type,       // PlaneTxType
    input  logic [1:0]        dcs_ctx,       // dc_sign context 0..2
    output logic              done_b,
    output logic [10:0]       eob_o,
    output logic [5:0]        cul_level,
    output logic [1:0]        dc_category,
    output logic              nonconformant, // Golomb length overflow (sticky until next start)
    output logic [10:0]       nnz_o,         // the block's non-zero coefficients = its entries in the store (valid with done_b, until the next start_b)
    // the coefficient store
    input  logic              flush,         // tile start: the store is emptied
    output logic              cq_room,       // the store has room for a block of cfg_tx's size (valid after start_a; see below)
    input  logic              cq_pop,        // reconstruction takes the oldest entry: on cq_data in the next clock
    output logic [30:0]       cq_data,       // {position[9:0] (row << log2 width + column, adjusted size), value[20:0] signed}
    output logic [$clog2(CQ_DEPTH):0] cq_count,   // entries held
    // symbol sequencer master port
    output logic              sq_go,
    output logic [CDF_AW-1:0] sq_addr,
    output logic [3:0]        sq_n,
    output logic [1:0]        sq_kind,
    input  logic              sq_done,
    input  logic [3:0]        sq_sym
);
    localparam logic [1:0] CLS_2D = 2'd0, CLS_H = 2'd1, CLS_V = 2'd2;

    // ---------------------------------------------------------------- derived block parameters
    // Registered at start_a from cfg_tx (timing, K60-163): blk_syntax's p_txsz (fan-out 55 to 240, about 3 ns of wire
    // out of the block level) went through bwl / hlog / tx_sz_ctx and the context engine into the CDF memory's address,
    // 18 to 23 levels, -0.130 ns in u200-k4b590-2fdcb8e. cfg_tx holds from start_a to the end of phase B (the port's
    // contract; blk_syntax sets p_txsz before S_RES_TX), so every state after S_IDLE sees the start's values. Only the
    // all_zero request of the start cycle itself (a_txb_skip) reads cfg_tx directly, through tx_sz_ctx_now.
    logic [4:0] adj_now, txq;
    logic [2:0] tx_sz_ctx_now;
    logic [2:0] bwl, hlog, tx_sz_ctx, eob_ms;
    logic [3:0] cq_l2;                       // log2 of the block's largest coefficient count (the adjusted size's area), for cq_room
    logic [1:0] cls;
    logic [10:0] area;                       // height << bwl (adjusted)
    always_comb begin
        adj_now = tx_adj(cfg_tx);
        tx_sz_ctx_now = 3'((4'(tx_sqr(cfg_tx)) + 4'(tx_sqr_up(cfg_tx)) + 4'd1) >> 1);
        cls = (tx_type == 4'd10 || tx_type == 4'd12 || tx_type == 4'd14) ? CLS_V :
              (tx_type == 4'd11 || tx_type == 4'd13 || tx_type == 4'd15) ? CLS_H : CLS_2D;
        area = 11'd1 << (4'(bwl) + 4'(hlog));
    end

    // ---------------------------------------------------------------- state
    typedef enum logic [4:0] {
        S_IDLE, A_W, B_EOBPT, B_EOBPT_W, B_EXTRA_W, B_XBIT_W,
        L_SCAN, L_POS, L_POS2, L_CTX, L_BASE_W, L_BR_W, L_STORE,
        P_SCAN, P_CHK, P_SIGN_W, P_GLEN_W, P_GDATA_W, P_STORE, S_DONE
    } st_t;
    st_t st;
    always_ff @(posedge clk)
        if (st == S_IDLE && start_a) begin
            txq <= cfg_tx;
            bwl <= tx_w_log2(adj_now);
            hlog <= tx_h_log2(adj_now);
            tx_sz_ctx <= tx_sz_ctx_now;
            eob_ms <= 3'(4'(tx_w_log2(cfg_tx) > 3'd5 ? 3'd5 : tx_w_log2(cfg_tx)) +
                         4'(tx_h_log2(cfg_tx) > 3'd5 ? 3'd5 : tx_h_log2(cfg_tx)) - 4'd4);
            cq_l2 <= 4'(tx_w_log2(adj_now)) + 4'(tx_h_log2(adj_now));
        end
`ifndef SYNTHESIS
    // the condition the registered copies rest on (phase B follows phase A of the same block with cfg_tx held)
    always_ff @(posedge clk)
        if (!rst && st != S_IDLE && cfg_tx != txq) $fatal(1, "coef_rd: cfg_tx changed from %0d to %0d in state %0d", txq, cfg_tx, st);
`endif
    // cycle counter per state (simulation profiling; read through the hierarchy by the testbench)
    logic [31:0] perf_st [0:31];
    always_ff @(posedge clk) begin
        if (rst) perf_st <= '{default: 32'd0};
        else perf_st[st] <= perf_st[st] + 32'd1;
    end

    logic [10:0] eob, c;                     // eob 0..1024; c: coefficient index
    logic [3:0]  eob_pt;
    logic [3:0]  xbit_i;                     // eob_extra_bit loop index
    logic [9:0]  pos;
    logic [3:0]  level;
    logic [4:0]  ctx_br;                     // 0..20
    logic [1:0]  br_i;
    logic        sign;
    logic [5:0]  glen;
    logic [31:0] gx;
    logic [5:0]  gi;
    logic [5:0]  cul;
    logic [1:0]  dccat;

    // ---------------------------------------------------------------- level scratch and outputs
    // lev: the block's level map. Distributed RAM (one write per clock, several asynchronous reads for the
    // neighbourhood) behind a valid bit per position that stands in for clearing the map at each block.
    (* ram_style = "distributed" *) logic [3:0] lev [0:1023];
    logic [1023:0] lev_ok;
    function automatic logic [3:0] levv(input logic [9:0] a); levv = lev_ok[a] ? lev[a] : 4'd0; endfunction
    // the coefficient store's write side (the memory and its pointers are at the end of the module)
    localparam int CQ_AW = $clog2(CQ_DEPTH);
    logic            cq_we;
    logic [30:0]     cq_wd;
    logic [CQ_AW:0]  cq_wp, cq_rp, cq_free;

    // scan ROM (default zig-zag scans); Mrow/Mcol are arithmetic
    logic [SCAN_ROM_AW-1:0] scan_addr;
    logic [9:0] scan_data;
    // The scan ROM serves the level pass only. Its position is read one coefficient ahead: while coefficient c is
    // being worked on the ROM is addressed with c - 1, so that position is at the ROM output when c is finished and
    // the next coefficient starts without the two lookup cycles. Only the first coefficient of the pass goes through
    // L_POS (address c) and L_POS2. sidx_q is the index the ROM output belongs to (the arithmetic Mrow / Mcol scans
    // are computed from it).
    //
    // Level pass (K60-186): a coefficient whose base symbol ends it (level 0..2) takes two clocks, the next base
    // symbol being requested in the clock this one arrives (fast). The context of a coefficient is therefore worked
    // out a clock before its request, from the ROM output (the context engine below), and the visit reads two
    // positions ahead: in the first clock after a base request (lfirst) the ROM output is the position of c - 1,
    // which goes to q0, and from that clock on the ROM is addressed with c - 2; the range symbols (L_BR_W, at least
    // two clocks) address c - 1 again, so L_STORE finds the position of c - 1 at the ROM output.
    //
    // Sign pass (K60-195): only the coefficients that are not zero are visited. The level pass meets every one of
    // them, in reverse scan order, and pushes its position and level on a stack (u_stk, 1024 x 14 with a registered
    // read; the entry pushed last is also kept in flip-flops, tos); the sign pass pops them, which is scan order, the
    // order the signs are coded in. (Until then the pass walked the scan from 0 to eob - 1 with one clock for every
    // zero and a sign behind another only when no zero lay between: 2.17 M of 4thTT frame 1's clocks.)
    // A coefficient without a Golomb part (level under 15) is stored in the clock its sign arrives (fin), with the
    // sign straight from the sequencer, and the sign of the next coefficient is requested in that same clock: two
    // clocks a coefficient. The stack is read two entries ahead and nothing in its address depends on the sequencer's
    // answer: in the visit's first clock after the request (sgn_first) the memory's output is the entry after this
    // one; it goes to nxt and the read pointer steps on. A visit that ends takes position and level from nxt.
    // The coefficient at scan index 0 is the one at position 0, in every scan: its sign is dc_sign.
    logic        in_l, p_last, lfirst;
    logic [3:0]  lv;                         // sign pass: the level of the coefficient at pos (from the stack, never 0)
    logic [10:0] sidx, sidx_q;
    logic        fin, sgn_first;
    logic [9:0]  q0;
    // the stack of the block's non-zero coefficients
    logic        sk_we;
    logic [13:0] sk_wd, sk_q, tos, nxt;      // {position, level}
    logic [10:0] sp;                         // entries pushed (0..1024)
    logic [9:0]  sk_ptr;                     // the entry the memory is read at: the one after nxt
    logic [10:0] rem;                        // sign pass: entries after the one being visited
    logic [3:0] base_lv;                     // level after the base symbol (the eob coefficient's symbol is level - 1)
    always_comb base_lv = (c == eob - 11'd1) ? 4'(sq_sym) + 4'd1 : 4'(sq_sym);
    always_comb begin
        in_l   = (st == L_SCAN || st == L_POS || st == L_POS2 || st == L_CTX || st == L_BASE_W || st == L_BR_W || st == L_STORE);
        p_last = (rem == 11'd0);
        fin    = (st == P_SIGN_W) && sq_done && (lv != 4'd15);
        if (st == L_POS) sidx = c;
        else if (st == L_BASE_W || st == L_STORE) sidx = (c <= 11'd1) ? 11'd0 : c - 11'd2;
        else sidx = (c == 11'd0) ? 11'd0 : c - 11'd1;
        // a level that is not zero is pushed in the clock it is written to the level map
        sk_we = (st == L_STORE) || (st == L_BASE_W && sq_done && base_lv <= 4'd2 && base_lv != 4'd0);
        sk_wd = {pos, (st == L_STORE) ? level : base_lv};
    end
    sram_1r1w #(.DW(14), .AW(10), .COLLIDE(1'b0)) u_stk (.clk, .we(sk_we), .wa(sp[9:0]), .wd(sk_wd), .re(!in_l), .ra(sk_ptr), .rd(sk_q));
    always_ff @(posedge clk) sidx_q <= sidx;
    assign scan_addr = scan_base(txq) + SCAN_ROM_AW'(sidx);
    scan_rom u_scan (.clk(clk), .addr(scan_addr), .data(scan_data));
    logic [9:0] pos_now;
    always_comb begin
        case (cls)
            CLS_V:   pos_now = sidx_q[9:0];                                             // Mrow: row-major
            CLS_H:   pos_now = ((sidx_q[9:0] & ((10'd1 << hlog) - 10'd1)) << bwl) | (sidx_q[9:0] >> hlog);   // Mcol
            default: pos_now = scan_data;
        endcase
        if (tx_type == 4'd9) pos_now = scan_data;                                       // IDTX: default scan
    end
    always_ff @(posedge clk) begin
        sgn_first <= (st == P_CHK) || (fin && !p_last);                      // a sign is requested in this clock
        if (st == L_BASE_W && lfirst) q0 <= pos_now;
        if (st == S_IDLE && start_b) sp <= 11'd0;
        else if (sk_we) begin sp <= sp + 11'd1; tos <= sk_wd; end
        if (st == P_SCAN) begin sk_ptr <= sp[9:0] - 10'd2; rem <= sp - 11'd1; end   // the first visit is tos (entry sp - 1)
        else begin
            if (sgn_first) begin nxt <= sk_q; sk_ptr <= sk_ptr - 10'd1; end
            if ((st == P_STORE || fin) && !p_last) rem <= rem - 11'd1;
        end
    end

    // ---------------------------------------------------------------- context engine (combinational on lev)
    // The contexts of the coefficient at the ROM output (pos_now), over two clocks. The clock before its base symbol
    // is requested reads the five neighbours' levels and sums them (mag3, mag15, with the position's parts of the two
    // contexts) into registers; the clock of the request adds what the level map did not hold yet and forms the row.
    // One earlier coefficient may not be in the level map in the first clock: the one at pos, whose base symbol is
    // in flight or whose level is written at the end of that clock (L_STORE). Its position reads as 0 (lev_ok), so
    // where it is the neighbour to the right or the one below (hit) its level is added in the request's clock: the
    // level register's value of L_STORE (r_fwd), and otherwise the level the base symbol arriving in that clock ends
    // its coefficient with, 0, 1 or 2. The coefficient decoded before this one is the next in scan order, and in
    // every scan table that is the position to the right, the one below, or no neighbour at all
    // (tools/scan_next_neighbour.py), so only neighbours 0 and 1 are compared. For a pass's first coefficient
    // (L_POS2) pos is the block before's and no coefficient is in flight: no hit.
    // A neighbour's address is pos_now plus the offset as a position ((d_r << bwl) + d_c): equal to row and column
    // put together whenever the neighbour is inside the block (nb_ok), and the value is not used otherwise; the
    // address then does not wait for the split of pos_now into row and column.
    // Sig_Ref_Diff_Offset[cls][0..4] and Mag_Ref_Offset_With_Tx_Class[cls][0..2] (the first 3 sig offsets
    // are the mag offsets for every class).
    logic [2:0] d_r [5];
    logic [2:0] d_c [5];
    always_comb begin
        d_r[0] = 3'd0; d_c[0] = 3'd1;
        d_r[1] = 3'd1; d_c[1] = 3'd0;
        case (cls)
            CLS_H:   begin d_r[2] = 3'd0; d_c[2] = 3'd2; d_r[3] = 3'd0; d_c[3] = 3'd3; d_r[4] = 3'd0; d_c[4] = 3'd4; end
            CLS_V:   begin d_r[2] = 3'd2; d_c[2] = 3'd0; d_r[3] = 3'd3; d_c[3] = 3'd0; d_r[4] = 3'd4; d_c[4] = 3'd0; end
            default: begin d_r[2] = 3'd1; d_c[2] = 3'd1; d_r[3] = 3'd0; d_c[3] = 3'd2; d_r[4] = 3'd2; d_c[4] = 3'd0; end
        endcase
    end
    logic [4:0] nrow, ncol;                  // pos_now >> bwl, pos_now & (width-1)  (adjusted, < 32)
    logic [5:0] nb_r [5];
    logic [5:0] nb_c [5];
    logic       nb_ok [5];
    logic [9:0] nb_a [5];
    logic [3:0] nb_v [5];
    logic       hit;
    logic [4:0] mag3;                        // sum of min(lev,3) over 5 (<= 15)
    logic [6:0] mag15;                       // sum of min(lev,15) over 3 (<= 45)
    logic [2:0] pos_idx;
    logic [5:0] pos_off;                     // the position's part of the base context
    logic       pos_dc;
    logic [4:0] br_off;
    always_comb begin
        nrow = 5'(pos_now >> bwl);
        ncol = 5'(pos_now & ((10'd1 << bwl) - 10'd1));
        mag3 = '0; mag15 = '0; hit = 1'b0;
        for (int i = 0; i < 5; i++) begin
            nb_r[i]  = 6'(nrow) + 6'(d_r[i]);
            nb_c[i]  = 6'(ncol) + 6'(d_c[i]);
            nb_ok[i] = (nb_r[i] < (6'd1 << hlog)) && (nb_c[i] < (6'd1 << bwl));
            nb_a[i]  = pos_now + ((10'(d_r[i]) << bwl) + 10'(d_c[i]));
            nb_v[i]  = nb_ok[i] ? levv(nb_a[i]) : 4'd0;
            if (i < 2 && nb_ok[i] && nb_a[i] == pos) hit = 1'b1;
            mag3 += 5'(nb_v[i] > 4'd3 ? 4'd3 : nb_v[i]);
            if (i < 3) mag15 += 7'(nb_v[i]);
        end
        pos_idx = 3'd0;
        pos_dc  = (cls == CLS_2D) && (nrow == 5'd0) && (ncol == 5'd0);
        if (cls == CLS_2D) pos_off = coeff_base_ctx_offset(txq, nrow > 5'd4 ? 3'd4 : nrow[2:0], ncol > 5'd4 ? 3'd4 : ncol[2:0]);
        else begin
            pos_idx = (cls == CLS_V) ? (nrow > 5'd2 ? 3'd2 : nrow[2:0]) : (ncol > 5'd2 ? 3'd2 : ncol[2:0]);
            pos_off = (pos_idx == 3'd0 ? 6'd26 : pos_idx == 3'd1 ? 6'd31 : 6'd36);
        end
        if (pos_now == 10'd0) br_off = 5'd0;
        else if (cls == CLS_2D) br_off = (nrow < 5'd2 && ncol < 5'd2) ? 5'd7 : 5'd14;
        else if (cls == CLS_H) br_off = (ncol == 5'd0) ? 5'd7 : 5'd14;
        else br_off = (nrow == 5'd0) ? 5'd7 : 5'd14;
    end
    // the first clock's results (captured in the clock before a base request: L_POS2, L_STORE, the first clock of
    // L_BASE_W) and the request clock's sums
    logic [4:0] r_mag3;
    logic [6:0] r_mag15;
    logic [5:0] r_pos_off;
    logic [4:0] r_br_off;
    logic       r_pos_dc, r_hit, r_fix;      // r_fix: the level to add is r_fwd (after L_STORE), not the arriving symbol's
    logic [3:0] r_fwd;
    logic [3:0] fwd;                         // the level of the coefficient at pos that the level map did not hold
    logic [4:0] m3;
    logic [6:0] m15;
    logic [2:0] ctx_m, ctx_b;
    logic [5:0] ctx_base_rq;
    logic [4:0] ctx_br_rq;
    always_comb begin
        fwd     = !r_hit ? 4'd0 : r_fix ? r_fwd : base_lv;
        m3      = r_mag3 + 5'(fwd > 4'd3 ? 4'd3 : fwd);
        m15     = r_mag15 + 7'(fwd);
        ctx_m   = 3'((5'(m3 + 5'd1) >> 1) > 5'd4 ? 5'd4 : (5'(m3 + 5'd1) >> 1));
        ctx_base_rq = r_pos_dc ? 6'd0 : 6'(ctx_m) + r_pos_off;
        ctx_b   = 3'((7'(m15 + 7'd1) >> 1) > 7'd6 ? 7'd6 : (7'(m15 + 7'd1) >> 1));
        ctx_br_rq = 5'(ctx_b) + r_br_off;
    end
    // eob-position context for the first (last-in-scan) coefficient: Coeff_Base_Eob ctx 0..3
    logic [1:0] ctx_eob;
    always_comb begin
        if (c == 11'd0) ctx_eob = 2'd0;
        else if (c <= (area >> 3)) ctx_eob = 2'd1;
        else if (c <= (area >> 2)) ctx_eob = 2'd2;
        else ctx_eob = 2'd3;
    end

    // ---------------------------------------------------------------- CDF addresses
    // The size-class strides as a table rather than a product (k is 0..4): written as int'(k) * S, Vivado built the
    // address through a DSP (three DSP stages in the path from the transform-size register to the CDF memory's
    // address, 23 logic levels and -0.49 ns at 100 MHz routed).
    function automatic int mul5(input logic [2:0] k, input int s);
        case (k)
            3'd0:    return 0;
            3'd1:    return s;
            3'd2:    return 2 * s;
            3'd3:    return 3 * s;
            default: return 4 * s;
        endcase
    endfunction
    logic [CDF_AW-1:0] a_txb_skip, a_eob_pt, a_base_eob, a_br, a_dc_sign;
    logic [CDF_AW-1:0] a_base_rq;            // the base symbol's row, in the clock of its request
    logic [3:0] n_eob_pt;
    logic [2:0] br_ctx_sz;
    always_comb begin
        a_txb_skip = CDF_AW'(CDF_TXB_SKIP + mul5(tx_sz_ctx_now, CDF_TXB_SKIP_S0) + int'(az_ctx));
        case (eob_ms)
            3'd0: begin a_eob_pt = CDF_AW'(CDF_EOB_PT_16  + (cfg_ptype ? 2 : 0) + int'(cls != CLS_2D)); n_eob_pt = 4'(CDF_EOB_PT_16_N - 1); end
            3'd1: begin a_eob_pt = CDF_AW'(CDF_EOB_PT_32  + (cfg_ptype ? 2 : 0) + int'(cls != CLS_2D)); n_eob_pt = 4'(CDF_EOB_PT_32_N - 1); end
            3'd2: begin a_eob_pt = CDF_AW'(CDF_EOB_PT_64  + (cfg_ptype ? 2 : 0) + int'(cls != CLS_2D)); n_eob_pt = 4'(CDF_EOB_PT_64_N - 1); end
            3'd3: begin a_eob_pt = CDF_AW'(CDF_EOB_PT_128 + (cfg_ptype ? 2 : 0) + int'(cls != CLS_2D)); n_eob_pt = 4'(CDF_EOB_PT_128_N - 1); end
            3'd4: begin a_eob_pt = CDF_AW'(CDF_EOB_PT_256 + (cfg_ptype ? 2 : 0) + int'(cls != CLS_2D)); n_eob_pt = 4'(CDF_EOB_PT_256_N - 1); end
            3'd5: begin a_eob_pt = CDF_AW'(CDF_EOB_PT_512 + int'(cfg_ptype));                          n_eob_pt = 4'(CDF_EOB_PT_512_N - 1); end
            default: begin a_eob_pt = CDF_AW'(CDF_EOB_PT_1024 + int'(cfg_ptype));                     n_eob_pt = 4'(CDF_EOB_PT_1024_N - 1); end
        endcase
        a_base_eob  = CDF_AW'(CDF_COEFF_BASE_EOB + mul5(tx_sz_ctx, CDF_COEFF_BASE_EOB_S0) + (cfg_ptype ? CDF_COEFF_BASE_EOB_S1 : 0) + int'(ctx_eob));
        a_base_rq   = CDF_AW'(CDF_COEFF_BASE + mul5(tx_sz_ctx, CDF_COEFF_BASE_S0) + (cfg_ptype ? CDF_COEFF_BASE_S1 : 0) + int'(ctx_base_rq));
        br_ctx_sz   = tx_sz_ctx > 3'd3 ? 3'd3 : tx_sz_ctx;
        a_br        = CDF_AW'(CDF_COEFF_BR + mul5(br_ctx_sz, CDF_COEFF_BR_S0) + (cfg_ptype ? CDF_COEFF_BR_S1 : 0) + int'(ctx_br));
        a_dc_sign   = CDF_AW'(CDF_DC_SIGN + (cfg_ptype ? CDF_DC_SIGN_S0 : 0) + int'(dcs_ctx));
    end

    logic fast;                              // the base symbol ends its coefficient and another follows: requested in this clock
    always_comb fast = (st == L_BASE_W) && sq_done && (base_lv <= 4'd2) && (c != 11'd0);
    always_ff @(posedge clk) begin
        lfirst <= (st == L_CTX) || fast;
        if (st == L_POS2 || st == L_STORE || (st == L_BASE_W && lfirst)) begin
            r_mag3 <= mag3; r_mag15 <= mag15; r_pos_off <= pos_off; r_br_off <= br_off; r_pos_dc <= pos_dc;
            r_hit <= hit && (st != L_POS2); r_fix <= (st == L_STORE); r_fwd <= level;
        end
    end
`ifndef SYNTHESIS
    // the kind of symbol requested in this clock (simulation profiling, K60-186: tile_syntax's entropy profile reads it
    // through the hierarchy): 0 all_zero, 1 eob_pt, 2 eob_extra, 3 eob bit, 4 base (eob coefficient), 5 base, 6 range,
    // 7 dc_sign, 8 sign, 9 Golomb length bit, 10 Golomb data bit
    logic [3:0] prof_cls;
    always_comb begin
        case (st)
            B_EOBPT:   prof_cls = 4'd1;
            B_EOBPT_W: prof_cls = 4'd2;
            B_EXTRA_W, B_XBIT_W: prof_cls = 4'd3;
            L_CTX:     prof_cls = (c == eob - 11'd1) ? 4'd4 : 4'd5;
            L_BASE_W:  prof_cls = fast ? 4'd5 : 4'd6;
            L_BR_W:    prof_cls = 4'd6;
            P_CHK:     prof_cls = (pos == 10'd0) ? 4'd7 : 4'd8;
            P_SIGN_W:  prof_cls = (lv == 4'd15) ? 4'd9 : 4'd8;
            P_GLEN_W:  prof_cls = sq_sym[0] ? 4'd10 : 4'd9;
            P_GDATA_W: prof_cls = 4'd10;
            default:   prof_cls = 4'd0;
        endcase
    end
`endif

    // ---------------------------------------------------------------- sequencer requests (combinational)
    always_comb begin
        sq_go = 1'b0; sq_addr = '0; sq_n = 4'd1; sq_kind = 2'd0;
        case (st)
            S_IDLE:  if (start_a) begin sq_go = 1'b1; sq_addr = a_txb_skip; sq_n = 4'd1; end
            B_EOBPT: begin sq_go = 1'b1; sq_addr = a_eob_pt; sq_n = n_eob_pt; end
            L_CTX:   begin sq_go = 1'b1; sq_addr = (c == eob - 11'd1) ? a_base_eob : a_base_rq; sq_n = (c == eob - 11'd1) ? 4'd2 : 4'd3; end
            P_CHK:   begin sq_go = 1'b1; if (pos == 10'd0) begin sq_addr = a_dc_sign; sq_n = 4'd1; end else sq_kind = 2'd2; end
            default: ;
        endcase
        // Equiprobable bits are requested in the clock the symbol before them arrives (K60-186; each had a request
        // state of its own, one clock more a bit): the eob bits behind eob_extra and behind each other, the first
        // Golomb length bit behind the sign, the length and data bits behind each other, and the sign of the
        // coefficient after one finished here (never the first of the pass, so never dc_sign).
        if (fast) begin sq_go = 1'b1; sq_addr = a_base_rq; sq_n = 4'd3; end   // never the eob coefficient
        // a range symbol in the clock the symbol before it arrives (the base symbol, or a range symbol of 3)
        if (sq_done && ((st == L_BASE_W && base_lv > 4'd2) || (st == L_BR_W && sq_sym == 4'd3 && br_i != 2'd3))) begin
            sq_go = 1'b1; sq_addr = a_br; sq_n = 4'd3;
        end
        if (sq_done) case (st)
            B_EXTRA_W: if (eob_pt - 4'd2 > 4'd1) begin sq_go = 1'b1; sq_kind = 2'd2; end
            B_XBIT_W:  if (xbit_i + 4'd1 < eob_pt - 4'd2) begin sq_go = 1'b1; sq_kind = 2'd2; end
            P_SIGN_W:  if (lv == 4'd15 || !p_last) begin sq_go = 1'b1; sq_kind = 2'd2; end
            P_GLEN_W:  if (sq_sym[0] ? (glen >= 6'd2) : (glen < 6'd32)) begin sq_go = 1'b1; sq_kind = 2'd2; end
            P_GDATA_W: if (gi != 6'd0) begin sq_go = 1'b1; sq_kind = 2'd2; end
            default: ;
        endcase
        // eob_extra: issued from B_EOBPT_W on the response (see FSM); modelled as its own request cycle below
        if (st == B_EOBPT_W && sq_done && (4'(sq_sym) + 4'd1) >= 4'd3) begin
            sq_go = 1'b1; sq_kind = 2'd0; sq_n = 4'd1;
            sq_addr = CDF_AW'(CDF_EOB_EXTRA + mul5(tx_sz_ctx, CDF_EOB_EXTRA_S0) + (cfg_ptype ? CDF_EOB_EXTRA_S1 : 0) + int'(sq_sym) + 1 - 3);
        end
    end

    // ---------------------------------------------------------------- main FSM
    logic [10:0] eob_from_pt;
    always_comb begin
        // eobPt = sym + 1; eob = eobPt < 2 ? eobPt : (1 << (eobPt - 2)) + 1
        eob_from_pt = (4'(sq_sym) + 4'd1) < 4'd2 ? 11'(4'(sq_sym) + 4'd1) : (11'd1 << (4'(sq_sym) + 4'd1 - 4'd2)) + 11'd1;
    end
    logic [19:0] val20;
    always_comb val20 = (lv == 4'd15) ? 20'(gx + 32'd14) : 20'(lv);
    logic [6:0] cul_sum;
    always_comb cul_sum = 7'(cul) + 7'(val20 > 20'd63 ? 20'd63 : val20);
    logic sign_w;                            // the sign of the coefficient being stored
    always_comb sign_w = fin ? sq_sym[0] : sign;

    always_ff @(posedge clk) begin
        done_a <= 1'b0; done_b <= 1'b0;
        if (rst) begin
            st <= S_IDLE; nonconformant <= 1'b0;
        end else begin
            case (st)
                S_IDLE: begin
                    if (start_a) begin
                        st <= A_W;
                        nonconformant <= 1'b0;
                    end else if (start_b) begin
                        st <= B_EOBPT;
                        lev_ok <= '0;
                        cul <= 6'd0; dccat <= 2'd0; eob <= 11'd0;
                    end
                end
                A_W: if (sq_done) begin
                    all_zero <= sq_sym[0]; done_a <= 1'b1; st <= S_IDLE;
                end
                // ---- eob
                B_EOBPT: st <= B_EOBPT_W;
                B_EOBPT_W: if (sq_done) begin
                    eob_pt <= 4'(sq_sym) + 4'd1;
                    eob <= eob_from_pt;
                    if ((4'(sq_sym) + 4'd1) >= 4'd3) st <= B_EXTRA_W;       // eob_extra requested this cycle
                    else st <= L_SCAN;
                end
                B_EXTRA_W: if (sq_done) begin
                    if (sq_sym[0]) eob <= eob + (11'd1 << (eob_pt - 4'd3));
                    xbit_i <= 4'd1;
                    st <= (eob_pt - 4'd2 > 4'd1) ? B_XBIT_W : L_SCAN;       // bits for i in 1 .. eobPt-3 (the first requested this cycle)
                end
                B_XBIT_W: if (sq_done) begin
                    // eobShift = (eobPt - 2) - 1 - i
                    if (sq_sym[0]) eob <= eob + (11'd1 << (eob_pt - 4'd3 - xbit_i));
                    xbit_i <= xbit_i + 4'd1;
                    st <= (xbit_i + 4'd1 < eob_pt - 4'd2) ? B_XBIT_W : L_SCAN;   // the next bit requested this cycle
                end
                // ---- level pass, c = eob-1 .. 0  (eob >= 1 here since all_zero == 0)
                L_SCAN: begin c <= eob - 11'd1; st <= L_POS; end
                L_POS:  st <= L_POS2;                              // scan ROM addressed with c; data valid in L_POS2
                L_POS2: st <= L_CTX;                               // pos captured at this edge, and the contexts of its coefficient
                L_CTX: begin                                       // the request
                    ctx_br <= ctx_br_rq; st <= L_BASE_W;
                end
                L_BASE_W: if (sq_done) begin
                    level <= base_lv;
                    br_i <= 2'd0;
                    if (base_lv > 4'd2) st <= L_BR_W;              // the first range symbol requested this cycle
                    else begin                                     // no range symbols: the level is stored here
                        lev[pos] <= base_lv; lev_ok[pos] <= 1'b1;
                        if (c == 11'd0) st <= P_SCAN;
                        else begin c <= c - 11'd1; ctx_br <= ctx_br_rq; end   // fast: the next base symbol requested this cycle
                    end
                end
                L_BR_W: if (sq_done) begin
                    level <= level + 4'(sq_sym);
                    br_i <= br_i + 2'd1;
                    if (sq_sym < 4'd3 || br_i == 2'd3) st <= L_STORE;   // else the next range symbol requested this cycle
                end
                L_STORE: begin
                    lev[pos] <= level; lev_ok[pos] <= 1'b1;
                    if (c == 11'd0) st <= P_SCAN;
                    else begin c <= c - 11'd1; st <= L_CTX; end    // the next position is at the ROM output, its neighbour sums are captured here
                end
                // ---- sign / escape pass over the stack: the non-zero coefficients in scan order
                P_SCAN: st <= P_CHK;                               // pos, lv from tos; the read pointer set (below)
                P_CHK: begin                                       // the request of a visit's sign that is not behind another
                    sign <= 1'b0; gx <= 32'd1; glen <= 6'd0;
                    st <= P_SIGN_W;
                end
                P_SIGN_W: if (sq_done) begin
                    sign <= sq_sym[0];
                    if (lv == 4'd15) begin glen <= 6'd1; st <= P_GLEN_W; end     // the first length bit requested this cycle (glen is 0 here)
                    else if (p_last) st <= S_DONE;                               // fin: stored below
                    // else the next sign is requested this cycle and the state stays
                end
                P_GLEN_W: if (sq_done) begin                       // glen: the length bits read, this one included
                    if (sq_sym[0]) begin
                        // length-1 data bits follow (i = length-2 .. 0), the first requested this cycle
                        if (glen >= 6'd2) begin gi <= glen - 6'd2; st <= P_GDATA_W; end
                        else st <= P_STORE;
                    end else if (glen >= 6'd32) begin
                        nonconformant <= 1'b1; st <= P_STORE;
                    end else glen <= glen + 6'd1;                  // the next length bit requested this cycle
                end
                P_GDATA_W: if (sq_done) begin
                    gx <= (gx << 1) | 32'(sq_sym[0]);
                    if (gi == 6'd0) st <= P_STORE;
                    else gi <= gi - 6'd1;                          // the next data bit requested this cycle
                end
                P_STORE: begin                                     // a coefficient with a Golomb part: stored below
                    if (p_last) st <= S_DONE;
                    else st <= P_CHK;
                end
                S_DONE: begin done_b <= 1'b1; st <= S_IDLE; end
                default: st <= S_IDLE;
            endcase
            // the coefficient's store (the push itself: cq_we below): in P_STORE, or in the clock the sign arrives (fin)
            if ((st == P_STORE || fin) && lv != 4'd0) begin
                cul <= cul_sum > 7'd63 ? 6'd63 : cul_sum[5:0];
                if (pos == 10'd0) dccat <= sign_w ? 2'd1 : 2'd2;      // from the level before the 20-bit mask (spec 5.11.39): a golomb value of 2^20 wraps to 0 but keeps its category
            end
        end
    end

    // pos: in the level pass the scan result, captured when leaving L_POS2 (the pass's first coefficient) and whenever
    // the pass moves to its next coefficient. In the sign pass pos and lv are a stack entry: the one pushed last for
    // the first visit (P_SCAN), then nxt at the end of each visit.
    always_ff @(posedge clk)
        if (st == P_SCAN) {pos, lv} <= tos;
        else if ((st == P_STORE || fin) && !p_last) {pos, lv} <= nxt;
        else if (st == L_BASE_W && sq_done && base_lv <= 4'd2) pos <= q0;   // level pass, two positions read ahead
        else if (st == L_POS2 || st == L_STORE) pos <= pos_now;

    assign eob_o = eob;
    assign cul_level = cul;
    assign dc_category = dccat;

    // ---------------------------------------------------------------- the coefficient store
    // One push per stored coefficient (the condition of the store above; a stack entry's level is never 0, so the
    // block's pushes are sp, the entries its level pass put on the stack: nnz_o). A value may still be 0: a Golomb
    // value of 2^20 wraps to 0 in the 20-bit mask and keeps its entry, as it kept its non-zero flag.
    // Pointers of CQ_AW + 1 bits; the memory has a registered read (sram_1r1w), addressed by the read pointer in the
    // clock of cq_pop. A read and a write never meet at one address: that would be a pop of an empty store or a push
    // into a full one (COLLIDE = 0; both are fatal in simulation).
    // Room: cq_free is the free entries a clock late (a register, so the block level's start does not hang off the
    // pointers' subtraction); late only makes it smaller than it is, unless a push fell in the clock before, and the
    // last push of a block lies several clocks before the next block's start_a. cq_room compares it with the block's
    // largest count, which is the adjusted size's area (1024, 512 for 16x64 / 64x16, w * h below), a power of two:
    // its log2 is registered at start_a (cq_l2, a register of its own: the comparison is no load on bwl / hlog, the
    // start of the context engine's paths), so cq_room is the answer for this block from the clock after start_a on.
    always_comb begin
        cq_we = !rst && (st == P_STORE || fin) && (lv != 4'd0);
        cq_wd = {pos, sign_w ? -21'(val20) : 21'(val20)};
    end
    sram_1r1w #(.DW(31), .AW(CQ_AW), .BLOCK(1'b1), .COLLIDE(1'b0)) u_cq (.clk, .we(cq_we), .wa(cq_wp[CQ_AW-1:0]), .wd(cq_wd),
                                                                       .re(cq_pop), .ra(cq_rp[CQ_AW-1:0]), .rd(cq_data));
    assign cq_count = cq_wp - cq_rp;
    always_ff @(posedge clk) begin
        if (rst || flush) begin cq_wp <= '0; cq_rp <= '0; end
        else begin
            if (cq_we) cq_wp <= cq_wp + 1'b1;
            if (cq_pop) cq_rp <= cq_rp + 1'b1;
        end
        cq_free <= (CQ_AW + 1)'(CQ_DEPTH) - cq_count;
    end
    assign cq_room = (cq_free >> cq_l2) != '0;
    assign nnz_o = sp;
`ifndef SYNTHESIS
    initial if (CQ_DEPTH < 1024 || (1 << CQ_AW) != CQ_DEPTH) $fatal(1, "coef_rd: CQ_DEPTH %0d is not a power of two of at least 1024", CQ_DEPTH);
    logic [10:0] cq_blk;                     // pushes of the block being decoded
    always_ff @(posedge clk) if (!rst) begin
        if (cq_we && cq_count == (CQ_AW + 1)'(CQ_DEPTH)) $fatal(1, "coef_rd %m: push into a full coefficient store");
        if (cq_pop && cq_count == '0) $fatal(1, "coef_rd %m: pop from an empty coefficient store");
        if (st == S_IDLE && start_b && !cq_room) $fatal(1, "coef_rd %m: phase B started without room in the coefficient store (%0d held)", cq_count);
        if (st == S_IDLE && start_b) cq_blk <= 11'd0; else if (cq_we) cq_blk <= cq_blk + 11'd1;
        if (st == S_DONE && cq_blk != sp) $fatal(1, "coef_rd %m: %0d pushes for a block of %0d non-zero coefficients", cq_blk, sp);
    end
`endif
endmodule
