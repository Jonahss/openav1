// CDEF stage of the streaming filter chain (docs/filter-chain.md) for one plane, one superblock row (band) at a time.
// The description below is for luma (a CDEF block = 2 x 2 blocks of 4x4); a subsampled chroma plane's CDEF block is
// one 4x4 block wide and / or high and steps by its own size. A chroma plane reads nothing from mi_store: whether a
// block is filtered, its cdef_idx and its direction are those of the luma 8x8 block over it, which the luma stage
// gives on dw_* as it decides them and the chroma stage reads back on the yd port (one read a block).
// First cut: correct and simple, not yet at the planned rate (see "Rate" below).
//
// In: the deblock stage's output as lf_stream sends it: 4x4 blocks of the band column by column, rows -2 .. n_blk - 3
// counted from the band's first block row (the band comes shifted up by 8 lines; the picture's first band starts at
// row 0, its last band runs through row n_blk - 1). The shift is one 8x8 row, so the blocks are aligned to CDEF's grid.
// Per band the stage filters the 8x8 block rows that cover 4x4 rows -4 .. n_blk - 5 (from 0 in the first band, through
// n_blk - 1 in the last): a block row reads two lines below itself, which arrive with the next band. Of the band above
// it keeps, per column, the three blocks of rows -5, -4, -3 (the last 8x8 row and the two lines above it).
// The 8x8 block column C is the 4x4 columns 2C and 2C + 1 and reads columns 2C - 1 .. 2C + 2; it is filtered top to
// bottom when column 2C + 2 has arrived (or the band's columns have ended). Six column buffers rotate: the four of
// the window and two that fill meanwhile.
// Per 8x8 block: the skip flags of its four 4x4 units and its cdef_idx from mi_store decide whether it is filtered;
// cdef_dir gives the direction and variance, cdef_str the parameters, and the block's eight lines go through
// cdef_row (8 lanes), one a clock. A block that is not filtered goes through cdef_row with both strengths 0, which
// returns the samples unchanged.
// Out: line segments of 8 samples: 8x8 block column, line counted from the band's first line (negative above it).
// The output cannot be held line by line; col_hold keeps the next block column from starting instead (a column sends
// at most 4 (n_blk + 4) lines, and up to four lines of the column before may still be on their way out).
// Rate: eight clocks an 8x8 block inside a column (the next block's rows, direction search, skip flags and parameters
// are prepared during the current block's lines), four clocks a block one 4x4 row high (vertically subsampled chroma:
// the next block's row and its yd read during the four lines); the first block of a column takes the steps in
// sequence, about 18 clocks in luma and 9 in chroma.
// Lanes (NL, K60-146): the line filter is NL samples wide. NL = 8 filters a whole 8-wide line a clock. NL = 4 (the
// chroma planes' build) is enough for every block 4 wide (4:2:0 and 4:2:2 chroma: the same rate as NL = 8) and takes
// an 8-wide block's line (4:4:4 chroma) in two halves, left then right, on two clocks: every step of the block
// sequence (p_l, the look-ahead's actions) moves on the second clock only, and the left half waits in a register so
// that the line still leaves as one 8-sample segment. Only 4:4:4 chroma runs at half rate. A plane whose blocks are
// 8 wide (luma) needs NL = 8.
module cdef_stream
  import syn_pkg::*;
#(
    parameter int NBMAX = 32,                // most 4x4 block rows in a band
    parameter int CW = 10,                   // log2 of the most 4x4 block columns
    parameter int NL = 8                     // lanes of the line filter: 8, or 4 for a chroma plane (see "Lanes")
) (
    input  logic            clk,
    input  logic            rst,
    input  logic [3:0]      bit_depth,
    input  cdef_hdr_t       ch,
    input  logic            luma,            // the plane is luma: the direction is searched here; chroma takes it from yd
    input  logic            ssx, ssy,        // chroma subsampling (0 for luma): a CDEF block is (2 >> ssx) x (2 >> ssy) 4x4 blocks
    input  logic [MIW-1:0]  mi_rows, mi_cols,   // the picture in 4x4 luma units (skip flags are read there)
    input  logic            band_start,      // pulse while idle
    input  logic [MIW-1:0]  row0,            // the band's first 4x4 row in the plane
    input  logic [MIW-1:0]  pic_rows,        // the plane's 4x4 rows
    input  logic [5:0]      n_blk,           // the plane's 4x4 block rows in the band
    input  logic [CW:0]     n_col,           // the plane's 4x4 block columns
    input  logic            first_band,
    input  logic            last_band,
    output logic            busy,
    output logic            band_done,
    input  logic            in_valid,
    output logic            in_ready,
    input  logic [191:0]    in_blk,
    // mode info: skip flag of a 4x4 unit and cdef_idx of its 64x64 unit, both one clock after the address
    output logic [MIW-1:0]  rd_row, rd_col,
    input  logic            rd_skip,
    output logic [SBW-1:0]  cdr_row64, cdr_col64,
    input  logic [3:0]      cdr_val,         // {valid, idx}
    // chroma: the luma direction of the 8x8 block at 4x4 luma unit (yd_row, yd_col), one clock after the address
    output logic [MIW-1:0]  yd_row, yd_col,
    input  logic [6:0]      yd,              // {filtered, cdef_idx, direction} as the luma stage gave it
    // luma: the direction found for the block at (dw_row, dw_col), for the chroma stages
    output logic            dw_we,
    output logic [MIW-1:0]  dw_row, dw_col,
    output logic [6:0]      dw_info,         // {the block is filtered (cdef_idx coded, not all skipped), cdef_idx, direction}
    input  logic            col_hold,        // do not start a block column (the taker has no room for a column's lines)
    output logic [CW:0]     col_next,        // first 4x4 column of the block column filtered next: every column before it is done
    output logic            out_valid,
    output logic [95:0]     out_line,        // out_n4 groups of four samples from bit 0
    output logic [1:0]      out_n4,          // 1 or 2
    output logic [CW-1:0]   out_col,         // the segment's first 4x4 column
    output logic signed [8:0] out_y
);
    localparam int AW = $clog2(NBMAX + 4);
    logic [3:0] cs;
    assign cs = bit_depth - 4'd8;
    logic [1:0] bw4, bh4;                    // the plane's CDEF block in 4x4 blocks
    assign bw4 = ssx ? 2'd1 : 2'd2;
    assign bh4 = ssy ? 2'd1 : 2'd2;
    // ---------------------------------------------------------------- column buffers (entry = block row + 2) and carried rows
    // The buffers are memories with a registered read (sram_1r1w: a compiled SRAM on a chip, K60-184). The loader's
    // row counter ld_r is the read address, and the address goes out a clock ahead (cb_ra is the row ld_r will be,
    // ld_r_n), so cb_rd is entry ld_r + 2 in the clock ld_r names it, as it was when the read had no register.
    // A buffer is read only while a block column is being filtered (pst != P_IDLE) and only if it holds one of the
    // window columns the block column needs (cb_re). Those columns are complete before the block column starts
    // (p_can) and the columns still arriving are further right, so a buffer is never read and written in the same
    // clock: COLLIDE = 0, which the memory checks in simulation.
    logic [5:0]      cb_we, cb_re;
    logic [AW-1:0]   cb_wa, cb_ra;
    logic [191:0]    cb_rd [6];
    generate for (genvar k = 0; k < 6; k++) begin : g_cb
        sram_1r1w #(.DW(192), .AW(AW)) u_c (.clk, .we(cb_we[k]), .wa(cb_wa), .wd(in_blk), .re(cb_re[k]), .ra(cb_ra), .rd(cb_rd[k]));
    end endgenerate
    logic [575:0]    ctx_mem [1 << CW];      // per 4x4 column: rows -5, -4, -3 of the band above ({row -3, row -4, row -5})
    logic [575:0]    ctx_q;
    logic            ctx_we;
    logic [CW-1:0]   ctx_a;
    logic [575:0]    ctx_wd;
    always_ff @(posedge clk) begin
        if (ctx_we) ctx_mem[ctx_a] <= ctx_wd;
        ctx_q <= ctx_mem[ctx_a];
    end

    // ---------------------------------------------------------------- arrival
    logic            a_act;
    logic [CW:0]     a_col;                  // 4x4 column arriving (n_col: all in)
    logic signed [6:0] a_row;                // its next block row
    logic [2:0]      a_slot;                 // buffer of the arriving column (a_col mod 6)
    logic [CW:0]     p_c2;                   // first 4x4 column of the block column filtered next
    logic signed [6:0] a_first, a_last;      // first and last block row that arrives
    assign a_first = first_band ? 7'sd0 : -7'sd2;
    assign a_last  = last_band ? 7'(n_blk) - 7'sd1 : 7'(n_blk) - 7'sd3;
    // a column may arrive while its buffer is not one of the window's: columns up to 2C + 4
    assign in_ready = a_act && (a_col < n_col) && (a_col <= p_c2 + (CW+1)'(4));
    logic a_step;
    assign a_step = in_valid && in_ready;
    always_comb begin
        cb_we = '0;
        cb_wa = AW'(a_row + 7'sd2);
        if (a_step) cb_we[a_slot] = 1'b1;
    end

    // ---------------------------------------------------------------- filtering one 8x8 block column
    typedef enum logic [3:0] {P_IDLE, P_CTX, P_CTXW, P_ROW, P_SKIP, P_DIRW, P_STR, P_PIX, P_NEXT, P_SAVE_RD, P_SAVE_WR, P_DONE} pst_t;
    pst_t            pst;
    logic [2:0]      p_base;                 // buffer of column 2C - 1; the window's column k is in buffer (p_base + k) mod 6
    logic [1:0]      k_cnt;                  // window column being loaded / saved
    logic [575:0]    ctxw [4];               // the window columns' carried rows
    logic [575:0]    sv [4];                 // the rows the window columns carry to the next band, on their way to ctx_mem
    logic signed [6:0] p_r;                  // first 4x4 row of the 8x8 block (even)
    logic signed [6:0] p_first, p_last;      // first and last 8x8 row (as its first 4x4 row)
    // a block row needs two lines of the row below it: a band's own block rows end three 4x4 rows before its last
    // arriving row (rounded down to the block height), and the band starts where the band above stopped
    assign p_first = first_band ? 7'sd0 : -(7'sd2 + 7'(bh4));
    assign p_last  = last_band ? 7'(n_blk) - 7'(bh4) : (ssy ? 7'(n_blk) - 7'sd4 : 7'(n_blk) - 7'sd6);
    logic signed [6:0] ld_r, ld_r_n;         // the block row being loaded into the window; the row it is next clock
    logic [2:0]      ld_n;                   // rows still to load before the block can be filtered
    logic [191:0]    win [4][4];             // [row r - 1 .. r + 2][column 2C - 1 .. 2C + 2]
    // Look-ahead (blocks two 4x4 rows high): while a block's eight lines go out, the two rows the next block adds are
    // read (nx3, nx4), its direction is searched, its skip flags and cdef_idx are read and its parameters formed, so
    // that its lines follow without a gap: eight clocks a block inside a column.
    logic [191:0]    nx3 [4], nx4 [4];
    logic            la;                     // the block's lines are running with a next block being prepared
    logic            la_blk;                 // addresses and the direction search are the next block's
    logic            n_sk_all;
    logic [2:0]      n_cidx;
    logic            n_cidx_v;
    function automatic logic [2:0] slot_k(input logic [2:0] base, input logic [1:0] k);
        logic [3:0] t;
        t = 4'(base) + 4'(k);
        slot_k = (t >= 4'd6) ? 3'(t - 4'd6) : 3'(t);
    endfunction
    // a column of the window exists in the picture
    function automatic logic col_ok(input logic [1:0] k);
        logic signed [CW+2:0] c;
        c = $signed({2'b0, p_c2}) + $signed({{(CW+1){1'b0}}, k}) - (CW+3)'(1);
        col_ok = (c >= 0) && (c < $signed({2'b0, n_col}));
    endfunction
    // A window column the block column reads: the block's own columns and one on each side. A plane whose CDEF
    // block is one 4x4 column wide has no use for the window's fourth column (the line filter reaches two samples
    // past the block); that column may still be arriving, so it is not read at all and loads as nothing.
    function automatic logic col_need(input logic [1:0] k);
        col_need = (3'(k) < 3'(bw4) + 3'd2);
    endfunction
    // block (row ld_r, window column k): from the carried rows, the column's buffer, or nothing
    logic [191:0] ld_blk [4];
    assign cb_ra = AW'(ld_r_n + 7'sd2);
    always_comb begin
        cb_re = '0;
        for (int k = 0; k < 4; k++) if (pst != P_IDLE && col_need(2'(k))) cb_re[slot_k(p_base, 2'(k))] = 1'b1;
    end
    always_comb begin
        for (int k = 0; k < 4; k++) begin
            ld_blk[k] = '0;
            if (col_ok(2'(k)) && col_need(2'(k))) begin
                if (ld_r <= -7'sd3) begin
                    if (ld_r >= -7'sd5) ld_blk[k] = ctxw[k][192 * 3'(ld_r + 7'sd5) +: 192];
                end else if (ld_r <= a_last) ld_blk[k] = cb_rd[slot_k(p_base, 2'(k))];
            end
        end
    end
    // the 8x8 block's samples for the direction search: window rows 1, 2 x columns 1, 2
    logic [767:0] dir_px;
    always_comb begin
        for (int i = 0; i < 8; i++)
            for (int j = 0; j < 8; j++)
                dir_px[(8 * i + j) * 12 +: 12] = la_blk ? ((i < 4) ? win[3][1 + j / 4][((i % 4) * 4 + (j % 4)) * 12 +: 12]
                                                                   : nx3[1 + j / 4][((i % 4) * 4 + (j % 4)) * 12 +: 12])
                                                        : win[1 + i / 4][1 + j / 4][((i % 4) * 4 + (j % 4)) * 12 +: 12];
    end
    logic        dir_go, dir_v;
    logic [2:0]  dir_d;
    logic [31:0] dir_var;
    cdef_dir u_dir (.clk, .rst, .v_in(dir_go), .px(dir_px), .cs, .v_out(dir_v), .dir(dir_d), .var_o(dir_var));
    // skip flags and cdef_idx
    logic [1:0]  sk_cnt;
    logic        sk_all;                     // all four units skipped so far
    logic [2:0]  cidx;
    logic        cidx_v;
    logic [MIW-1:0] b_mr, b_mc, b_mr1, b_mc1;    // the block's first 4x4 unit and the next (clamped to the picture)
    always_comb begin
        b_mr = MIW'($signed({1'b0, row0}) + (MIW+1)'(p_r) + (la_blk ? (MIW+1)'(bh4) : (MIW+1)'(0))) << ssy;
        b_mc = MIW'(p_c2) << ssx;
        b_mr1 = (b_mr + MIW'(1) < mi_rows) ? b_mr + MIW'(1) : mi_rows - MIW'(1);
        b_mc1 = (b_mc + MIW'(1) < mi_cols) ? b_mc + MIW'(1) : mi_cols - MIW'(1);
        yd_row = b_mr; yd_col = b_mc;
        rd_row = sk_cnt[0] ? b_mr1 : b_mr;
        rd_col = sk_cnt[1] ? b_mc1 : b_mc;
        cdr_row64 = SBW'(b_mr >> 4); cdr_col64 = SBW'(b_mc >> 4);
    end
    logic [2:0]  s_dr; logic [11:0] s_pri, s_sec; logic [4:0] s_adjp, s_adjs; logic s_odd;
    logic [2:0]  dr_r; logic [11:0] pri_r, sec_r; logic [4:0] adjp_r, adjs_r; logic odd_r;
    logic [6:0]  yd_q;                       // chroma: the luma block's record as read
    logic        f_cur, f_nxt;               // the block is filtered: the one whose flags were read in sequence / the look-ahead's
    assign f_cur = luma ? (cidx_v && !sk_all) : yd_q[6];
    assign f_nxt = luma ? (n_cidx_v && !n_sk_all) : yd_q[6];
    cdef_str u_str (.ch, .cs, .ssx, .ssy, .idx(!luma ? yd_q[5:3] : la_blk ? n_cidx : cidx), .luma, .ydir(luma ? dir_d : yd_q[2:0]), .var_i(dir_var),
                    .dr(s_dr), .pri(s_pri), .sec(s_sec), .adjp(s_adjp), .adjs(s_adjs), .priodd(s_odd));
    // the line's neighbourhood: 5 lines x (NL + 4) columns out of the window (16 lines x 16 columns; the block starts
    // at 4, 4); with NL = 4 the right half of an 8-wide line (p_h) starts four columns further right
    localparam int NC = NL + 4;
    logic [2:0]  p_l;                        // line of the block
    logic        p_h;                        // NL = 4, an 8-wide block: the line's right half is the one in cdef_row now
                                             // (its register is the 4-lane build's only, below the sequencing)
    logic        hm;                         // NL = 4 and the plane's blocks are 8 wide: two clocks a line
    assign hm = (NL == 4) && (bw4 == 2'd2);
    logic [5*NC*12-1:0] nb;
    logic [5*NC-1:0]    nbok;
    logic signed [MIW+3:0] y_top;            // the block's first line in the picture
    assign y_top = ((MIW+4)'($signed({2'b0, row0})) + (MIW+4)'(p_r)) <<< 2;
    always_comb begin
        for (int rr = 0; rr < 5; rr++)
            for (int cc = 0; cc < NC; cc++) begin
                int wl, wc;
                logic signed [MIW+3:0] ya;
                logic signed [CW+4:0]  xa;
                wl = int'(p_l) + rr + 2;                 // window line (0 .. 15)
                wc = cc + 2 + ((NL == 4 && p_h) ? 4 : 0);  // window sample column (0 .. 15)
                nb[(rr * NC + cc) * 12 +: 12] = win[wl / 4][wc / 4][((wl % 4) * 4 + (wc % 4)) * 12 +: 12];
                ya = y_top + (MIW+4)'(p_l) + (MIW+4)'(rr) - (MIW+4)'(2);
                xa = ($signed({4'b0, p_c2}) <<< 2) + (CW+5)'(wc) - (CW+5)'(4);
                nbok[rr * NC + cc] = (ya >= 0) && (ya < ($signed({4'b0, pic_rows}) <<< 2)) && (xa >= 0) && (xa < ($signed({4'b0, n_col}) <<< 2));
            end
    end
    logic        row_v, row_vo;
    logic [NL*12-1:0] row_out;
    cdef_row #(.N(NL)) u_row (.clk, .rst, .v_in(row_v), .nb, .nbok, .dr(dr_r), .pri(pri_r), .sec(sec_r), .adjp(adjp_r), .adjs(adjs_r),
                              .priodd(odd_r), .v_out(row_vo), .out(row_out));
    assign row_v = (pst == P_PIX);
    // the line's position travels beside cdef_row (four clocks)
    logic [CW-1:0]      tg_c [4];
    logic signed [8:0]  tg_y [4];
    always_ff @(posedge clk) begin
        tg_c[0] <= CW'(p_c2); tg_y[0] <= 9'((p_r <<< 2)) + 9'(p_l);
        for (int i = 1; i < 4; i++) begin tg_c[i] <= tg_c[i - 1]; tg_y[i] <= tg_y[i - 1]; end
    end
    assign out_col = tg_c[3]; assign out_y = tg_y[3];
    assign out_n4 = bw4;
    generate if (NL == 8) begin : g_out8
        assign out_valid = row_vo; assign out_line = row_out;
    end else begin : g_out4
        // an 8-wide line: the left half waits for the right one and the two leave together; a 4-wide line leaves alone
        // (out_n4 = 1: the upper four samples are not part of the segment)
        logic [47:0] lft;
        logic        tg_h [4];               // the half beside the line's position (four clocks)
        always_ff @(posedge clk) begin
            tg_h[0] <= p_h;
            for (int i = 1; i < 4; i++) tg_h[i] <= tg_h[i - 1];
            if (row_vo && hm && !tg_h[3]) lft <= row_out;
        end
        assign out_valid = row_vo && !(hm && !tg_h[3]);
        assign out_line  = hm ? {row_out, lft} : {48'd0, row_out};
    end endgenerate
    assign col_next = p_c2;
    // luma: the block's direction for the chroma stages, as cdef_dir delivers it
    assign dw_we = luma && ((pst == P_STR) || (pst == P_PIX && la && p_l == 3'd7)); assign dw_row = b_mr; assign dw_col = b_mc;
    assign dw_info = (pst == P_PIX) ? {f_nxt, n_cidx, dir_d} : {f_cur, cidx, dir_d};

    // ---------------------------------------------------------------- sequencing
    logic done_pend;
    logic [1:0] tail;                        // lines still inside cdef_row after the last block
    logic [2:0] wait_n;
    logic       p_can;                       // the block column's window is complete
    assign p_can = a_act && (p_c2 < n_col) && ((a_col > p_c2 + (CW+1)'(bw4)) || (a_col == n_col));   // (with !col_hold)
    assign busy = a_act || (pst != P_IDLE) || done_pend;
    // The loader's row in the next clock: where the sequencing below moves it. It is the column buffers' read address,
    // so it is formed here, ahead of the register, and the sequencing only says when rows are taken.
    always_comb begin
        ld_r_n = ld_r;
        case (pst)
            P_CTXW: if (k_cnt == 2'd3) ld_r_n = (p_first > p_last) ? 7'(n_blk) - 7'sd5 : p_first - 7'sd1;
            P_ROW: ld_r_n = ld_r + 7'sd1;
            // the next block's rows beside this block's lines: one row (a block one 4x4 row high), or two
            P_PIX: if (!(hm && !p_h) && la && (p_l == 3'd0 || (p_l == 3'd1 && bh4 != 2'd1))) ld_r_n = ld_r + 7'sd1;
            P_NEXT: if (p_r >= p_last) ld_r_n = 7'(n_blk) - 7'sd5;
            P_SAVE_RD: if (!last_band && ld_r != 7'(n_blk) - 7'sd3) ld_r_n = ld_r + 7'sd1;
            default: ;
        endcase
    end
    always_ff @(posedge clk) begin
        band_done <= 1'b0; dir_go <= 1'b0; ctx_we <= 1'b0;
        if (rst) begin
            a_act <= 1'b0; a_col <= '0; a_row <= '0; a_slot <= '0; p_c2 <= '0; p_base <= 3'd5; pst <= P_IDLE; done_pend <= 1'b0;
            k_cnt <= '0; p_r <= '0; ld_r <= '0; ld_n <= '0; sk_cnt <= '0; sk_all <= 1'b0; cidx <= '0; cidx_v <= 1'b0;
            p_l <= '0; wait_n <= '0; tail <= '0; ctx_a <= '0; ctx_wd <= '0; la <= 1'b0; la_blk <= 1'b0; n_sk_all <= 1'b0; n_cidx <= '0; n_cidx_v <= 1'b0;
            dr_r <= '0; pri_r <= '0; sec_r <= '0; adjp_r <= '0; adjs_r <= '0; odd_r <= 1'b0;
        end else begin
            ld_r <= ld_r_n;
            if (band_start && !busy) begin
                a_act <= 1'b1; a_col <= '0; a_row <= a_first; a_slot <= 3'd0; p_c2 <= '0; p_base <= 3'd5; done_pend <= 1'b1;
            end
            // ---- arrival
            if (a_step) begin
                if (a_row == a_last) begin
                    a_row <= a_first; a_col <= a_col + 1'b1; a_slot <= (a_slot == 3'd5) ? 3'd0 : a_slot + 3'd1;
                end else a_row <= a_row + 7'sd1;
            end
            // ---- one 8x8 block column
            case (pst)
                // The window moves on by one block column, so of its four columns' carried rows only the new ones are
                // read: the others were read for the block column before and nothing has written them since (a block
                // column saves the columns that leave the window). The band's first block column reads all four.
                // (K60-31: 8 clocks a block column became 4 in luma, 2 in a horizontally subsampled plane.)
                P_IDLE: if (p_can && !col_hold) begin
                    if (p_c2 == '0) begin k_cnt <= 2'd0; ctx_a <= CW'(p_c2 - (CW+1)'(1)); end
                    else begin
                        for (int k = 0; k < 4; k++) if (k + int'(bw4) < 4) ctxw[k] <= ctxw[k + int'(bw4)];
                        k_cnt <= 2'd0 - bw4;                       // 4 - bw4: the first new column of the window
                        ctx_a <= CW'(p_c2 + (CW+1)'(3) - (CW+1)'(bw4));     // column 2C - 1 + (4 - bw4)
                    end
                    pst <= P_CTX;
                end
                // the carried rows of a window column: address out, a clock for the memory, then the data
                P_CTX: pst <= P_CTXW;
                P_CTXW: begin
                    ctxw[k_cnt] <= ctx_q;
                    k_cnt <= k_cnt + 2'd1;
                    ctx_a <= CW'(p_c2 + (CW+1)'(k_cnt));        // column 2C - 1 + (k_cnt + 1)
                    if (k_cnt == 2'd3) begin
                        p_r <= p_first; ld_n <= 3'd4; k_cnt <= 2'd0;
                        if (p_first > p_last) pst <= P_SAVE_RD;                 // a band too short to hold an 8x8 row of its own
                        else pst <= P_ROW;                                      // (ld_r: see ld_r_n)
                    end else pst <= P_CTX;
                end
                // rows into the window: four before the column's first block, two before every other
                P_ROW: begin
                    for (int k = 0; k < 4; k++) begin
                        win[0][k] <= win[1][k]; win[1][k] <= win[2][k]; win[2][k] <= win[3][k]; win[3][k] <= ld_blk[k];
                    end
                    ld_n <= ld_n - 3'd1;
                    if (ld_n == 3'd1) begin sk_cnt <= 2'd0; sk_all <= 1'b1; wait_n <= 3'd0; pst <= luma ? P_SKIP : P_DIRW; dir_go <= 1'b1; end
                end
                // the four skip flags (address now, flag next clock) and cdef_idx; the direction search runs meanwhile
                P_SKIP: begin
                    if (sk_cnt != 2'd0) sk_all <= sk_all && rd_skip;
                    if (sk_cnt == 2'd1) begin cidx_v <= cdr_val[3]; cidx <= cdr_val[2:0]; end
                    sk_cnt <= sk_cnt + 2'd1;
                    if (sk_cnt == 2'd3) begin wait_n <= 3'd0; pst <= P_DIRW; end
                end
                P_DIRW: begin
                    if (wait_n == 3'd0) sk_all <= sk_all && rd_skip;      // the fourth flag
                    wait_n <= wait_n + 3'd1;
                    yd_q <= yd;
                    if (luma ? dir_v : (wait_n != 3'd0)) pst <= P_STR;
                end
                P_STR: begin
                    dr_r <= s_dr; adjp_r <= s_adjp; adjs_r <= s_adjs; odd_r <= s_odd;
                    pri_r <= f_cur ? s_pri : 12'd0;
                    sec_r <= f_cur ? s_sec : 12'd0;
                    p_l <= 3'd0; pst <= P_PIX;
                    la <= (p_r < p_last);
                end
                // NL = 4 with an 8-wide block: the line's left half (p_h 0) takes a clock of its own, and everything below
                // happens on the right half's clock, as it does on a line's one clock otherwise
                P_PIX: if (!(hm && !p_h)) begin
                    p_l <= p_l + 3'd1;
                    if (la && bh4 == 2'd1) begin
                        // a block one 4x4 row high (chroma): the next block's row and its record during the four lines
                        case (p_l)
                            3'd0: begin for (int k = 0; k < 4; k++) nx3[k] <= ld_blk[k]; la_blk <= 1'b1; end
                            3'd1: ;                                                 // the yd address is the next block's
                            3'd2: yd_q <= yd;
                            default: begin                                          // line 3: the next block takes over
                                for (int k = 0; k < 4; k++) begin
                                    win[0][k] <= win[1][k]; win[1][k] <= win[2][k]; win[2][k] <= win[3][k]; win[3][k] <= nx3[k];
                                end
                                dr_r <= s_dr; adjp_r <= s_adjp; adjs_r <= s_adjs; odd_r <= s_odd;
                                pri_r <= f_nxt ? s_pri : 12'd0;
                                sec_r <= f_nxt ? s_sec : 12'd0;
                                p_r <= p_r + 7'sd1; p_l <= 3'd0; la_blk <= 1'b0;
                                la <= (p_r + 7'sd1 < p_last);
                            end
                        endcase
                    end else if (la) begin
                        // the next block alongside this block's lines
                        case (p_l)
                            3'd0: for (int k = 0; k < 4; k++) nx3[k] <= ld_blk[k];
                            3'd1: begin
                                for (int k = 0; k < 4; k++) nx4[k] <= ld_blk[k];
                                la_blk <= 1'b1; dir_go <= 1'b1; sk_cnt <= 2'd0; n_sk_all <= 1'b1;
                            end
                            3'd2: sk_cnt <= 2'd1;                                   // first skip address out
                            3'd3: begin n_sk_all <= n_sk_all && rd_skip; n_cidx_v <= cdr_val[3]; n_cidx <= cdr_val[2:0]; sk_cnt <= 2'd2; yd_q <= yd; end
                            3'd4: begin n_sk_all <= n_sk_all && rd_skip; sk_cnt <= 2'd3; end
                            3'd5: n_sk_all <= n_sk_all && rd_skip;
                            3'd6: n_sk_all <= n_sk_all && rd_skip;                  // the fourth flag; the direction arrives
                            default: begin                                          // line 7: the next block takes over
                                for (int k = 0; k < 4; k++) begin
                                    win[0][k] <= win[2][k]; win[1][k] <= win[3][k]; win[2][k] <= nx3[k]; win[3][k] <= nx4[k];
                                end
                                cidx <= n_cidx; cidx_v <= n_cidx_v; sk_all <= n_sk_all;
                                dr_r <= s_dr; adjp_r <= s_adjp; adjs_r <= s_adjs; odd_r <= s_odd;
                                pri_r <= f_nxt ? s_pri : 12'd0;
                                sec_r <= f_nxt ? s_sec : 12'd0;
                                p_r <= p_r + 7'sd2; p_l <= 3'd0; la_blk <= 1'b0;
                                la <= (p_r + 7'sd2 < p_last);                       // and a block after that one?
                            end
                        endcase
                    end else if (p_l == ((bh4 == 2'd2) ? 3'd7 : 3'd3)) pst <= P_NEXT;
                end
                P_NEXT: begin
                    if (p_r >= p_last) begin k_cnt <= 2'd0; pst <= P_SAVE_RD; end
                    else begin p_r <= p_r + 7'(bh4); ld_n <= 3'(bh4); pst <= P_ROW; end
                end
                // the next band's carried rows (n_blk - 5 .. n_blk - 3) of the two columns leaving the window (all four
                // after the band's last block column); nothing to keep after the picture's last band
                // (the three rows of all four window columns are read together, three clocks, then one write a column
                // that leaves: 3 + 2 clocks a luma block column where a column at a time took 8; K60-31)
                P_SAVE_RD: begin
                    if (last_band) pst <= P_DONE;
                    else begin
                        for (int k = 0; k < 4; k++) sv[k][192 * 3'(ld_r - (7'(n_blk) - 7'sd5)) +: 192] <= ld_blk[k];
                        if (ld_r == 7'(n_blk) - 7'sd3) pst <= P_SAVE_WR;
                    end
                end
                P_SAVE_WR: begin
                    if (col_ok(k_cnt)) begin ctx_we <= 1'b1; ctx_a <= CW'(p_c2 + (CW+1)'(k_cnt) - (CW+1)'(1)); ctx_wd <= sv[k_cnt]; end
                    k_cnt <= k_cnt + 2'd1;
                    if ((k_cnt == bw4 - 2'd1 && (p_c2 + (CW+1)'(bw4) < n_col)) || k_cnt == 2'd3) pst <= P_DONE;
                end
                P_DONE: begin
                    p_c2 <= p_c2 + (CW+1)'(bw4);
                    p_base <= slot_k(p_base, bw4);
                    tail <= 2'd3;
                    pst <= P_IDLE;
                end
                default: pst <= P_IDLE;
            endcase
            if (a_act && a_col == n_col && p_c2 >= n_col && pst == P_IDLE) a_act <= 1'b0;
            if (tail != 2'd0 && pst == P_IDLE) tail <= tail - 2'd1;
            if (done_pend && !a_act && pst == P_IDLE && tail == 2'd0 && !row_vo && !(band_start && !busy)) begin
                done_pend <= 1'b0; band_done <= 1'b1;
            end
        end
    end
    // p_h: 0 from a block's first line (P_STR); in P_PIX it flips every clock of an 8-wide block, so the sequence above
    // moves on the right half's clock. A 4-wide block (and the 8-lane build) has no halves.
    generate if (NL == 4) begin : g_half
        always_ff @(posedge clk)
            if (rst || pst == P_STR) p_h <= 1'b0;
            else if (pst == P_PIX && hm) p_h <= !p_h;
    end else begin : g_nohalf
        assign p_h = 1'b0;
    end endgenerate
`ifndef SYNTHESIS
    initial if (NL != 8 && NL != 4) $fatal(1, "cdef_stream: NL must be 8 or 4");
    always_ff @(posedge clk)
        if (!rst && NL == 4 && luma && band_start) $fatal(1, "cdef_stream: the 4-lane build (NL = 4) filters chroma planes only");
`endif
endmodule
