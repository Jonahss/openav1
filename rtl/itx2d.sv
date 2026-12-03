// openav1 — 2D inverse transform block (AV1 spec 7.13.3) around the itx1d engine.
//
// Load the dequantized coefficients through the write port (only the top-left 32x32 can be
// non-zero, per spec), pulse start with the transform size / type / bit depth / lossless flag,
// wait for done, then read the h x w Residual through the read port.
//
// Sequence, exactly as the spec orders it:
//   rows i = 0..h-1 : T[j] = Dequant[i][j] (0 for i or j >= 32)
//                     if |log2W - log2H| == 1: T[j] = Round2(T[j] * 2896, 12)
//                     1D row transform (WHT shift 2 if lossless), r = BitDepth + 8
//                     Residual[i][j] = Round2(T[j], rowShift)   then clamp to colClampRange bits
//   cols j = 0..w-1 : T[i] = Residual[i][j]; 1D column transform (WHT shift 0), r = colClampRange
//                     Residual[i][j] = Round2(T[i], colShift)   (colShift = 4, or 0 if lossless)
// Rows i >= 32 are all-zero and every 1D transform maps zero to zero, so they are skipped. So is every row below
// the last one that was written a coefficient (nzr, counted at the write port): the row pass runs rows 0 .. nzr-1
// only, nothing is stored for the others, and the column pass reads them as zero (its load masks rows >= nzr).
// (2026-11-30: until then every row below 32 got a transform, whatever it held; over the five 4K clips 73-78 % of
// the blocks with a residual have 16 coefficients or fewer, docs/tx-census.md, docs/recon-whatif.md candidate C.)
//
// Dequant and Residual share one transpose memory (below): 64 x 64 x TW in 64 banks of distributed RAM, skewed
// so that any whole row or whole column is one access. Flips (FLIPADST) are applied by the reconstruction
// stage, not here.
//
// v2 (throughput): NLANES 1D engines run NLANES rows (then NLANES columns) at once. A group of rows is
// loaded into the lanes one row per cycle, transformed (DCT4 5 cycles .. DCT64 65), and stored one row per
// cycle; the next group follows.
// Cost per block ~ ceil(h/NLANES) x (rowprog + 2 NLANES + 1) + ceil(w/NLANES) x (colprog + 2 NLANES + 1) + 2.
//
// v4 (level engine, 2026-10-13): the NLANES microcoded itx1d engines are replaced by one itx_lvl engine that
// executes a spec level per clock on 32 fixed pair units and packs 64/N rows of an N-point transform into its
// 64 lanes. Rows of a group shift into pk_in one per clock (row g ends in slot g from the top), the engine
// runs (DCT4 2 .. DCT64 10 cycles for the whole group), the results shift out of pk_out one row per clock
// (top slot first, so rows store in reverse order). ADST4, identity and WHT rows stream through itx_row
// instead (load one cycle, store the next). NLANES is kept for interface compatibility and ignored.
//
// v5 (timing, 2026-10-26): the transpose memory's read vector and write port are registered. The read side (bank
// address, distributed RAM, 6-stage rotator) lands in rd_r and everything after it (valid-bit mask, rectangular
// x2896 pre-scale, the engine's pk_in shift, the stream unit, the residual port) reads the register; the write
// side (slot select, Round2, clamp, or the coefficient port) lands in wr_*_r and the rotator + bank write follow
// from there. The residual port therefore answers one cycle after res_addr. Routed at 100 MHz the unregistered
// paths were 21-25 logic levels (-0.5 .. -0.66 ns): dequant DSP -> clamp -> rotator -> bank, bank -> rotator ->
// x2896 DSP -> pk_in, bank -> rotator -> recon add.
//
// v6 (throughput, 2026-12-02, K60-135, docs/itx-fast.md): an engine pass is a pipeline. The loader (read a vector, shift
// it into pk_in), the engine and the store (shift pk_out out, one vector a clock) each hold a different group: the next
// group loads while this one is in the engine and the one before is stored. The engine starts a group every
// max(G, levels) clocks (G vectors a group; before: G + levels + 3 + G with nothing overlapping), so a pass of m groups
// takes s_0 + 3 + (m - 1) max(G, levels) + levels + s_last clocks (s: vectors of the first / last group); a pass of one
// group costs what it did. The memory has a read and a write port and a pass never stores the vector it loads, so the
// overlap needs no bypass; S_GSZ still separates the row pass's last store from the column pass's first load.
// Two shortcuts for blocks whose coefficients are few, both exact (every output of an inverse DCT whose only non-zero
// input is T[0] is clamp(Round2(2896 T[0], 12)): the first butterfly rotates by 32 and every later one adds zero):
//   * only (0, 0) written, DCT both ways (S_DC): the whole block is one value, computed by a scalar chain in 4 clocks
//     (5 if rectangular: the pre-scale; then row pass, row rounding + clamp, column pass, rounding) and written to row 0;
//   * only row 0 written, DCT columns, w <= 32 (S_FLAT): the column pass is Round2(2896 x, 12) of row 0 through the
//     pre-scale multipliers, written back to row 0 in 4 clocks.
// In both cases every row of the Residual equals row 0; vflat makes the residual port read row 0 whatever row is asked.
// The clocks of every block are held to the cost rule of tools/recon_whatif.py by tb/test_itx2d.py
// (tools/recon_candidates/itx/c2_rtl_itx2d.json).
//
// v7 (throughput, 2026-12-03, K60-165, docs/itx-fast.md section 9): ITX_UNROLL = 1 replaces the level engine by the
// unrolled engine (rtl/itx_unr.sv): every level its own hardware and register, one vector a clock. A DCT / ADST8 / ADST16
// pass then runs like a streamed pass (S_STRM), with the engine's levels as the pipeline between the load register and
// the store instead of the one stage of itx_row: a pass of v vectors takes v + 4 + levels clocks (S_GSZ, read, load, the
// levels, the store's register) against s_0 + 3 + (m - 1) max(G, levels) + levels + s_last. A valid bit and the
// vector's index travel beside the data (st_v / st_i, then g_uq's shift register); pk_in, pk_out, the loader / engine /
// store controllers and itx_lvl are not built. S_DC, S_FLAT, the memory and the ports are unchanged, and so is
// ITX_UNROLL = 0. Cost rule: tools/recon_candidates/itx/f1_rtl_itx2d_unroll.json, held by tb/test_itx2d.py.
//
// v3 (mappable): the transpose memory replaces the two register arrays (coef[32][32], res[64][64]) whose
// random multi-row reads were a 64:1 mux per element and synthesised to several hundred thousand LUTs.
// Element (i, j) lives in bank (i + j) mod 64 at address i, so row i is "all banks, address i" and column j
// is "bank b, address (b - j) mod 64", each followed by a rotate by i or j. Coefficients are written in
// place (one element per cycle while idle) and the row pass overwrites each row with its residual, so
// no second array is needed; a 32x32 valid bitmap stands in for clearing the coefficient array.
module itx2d #(
    parameter int TW = 20,
    parameter int NLANES = 4,             // power of two, 1..32 (row groups must not straddle row 32)
    parameter int ITX_UNROLL = 0          // 1: DCT / ADST8 / ADST16 passes through the unrolled engine (itx_unr), one vector a
                                          //    clock (v7); 0: the level engine (itx_lvl)
) (
    input  logic          clk,
    input  logic          rst,

    // coefficient write port (valid while idle): addr = i*32 + j, i,j < 32; coef_clr zeroes the whole array
    input  logic          coef_clr,
    input  logic          coef_we,
    input  logic [9:0]    coef_addr,
    input  logic [TW-1:0] coef_data,

    // control
    input  logic          start,
    input  logic [4:0]    tx_sz,          // TX_4X4 .. TX_64X16 (spec order)
    input  logic [3:0]    tx_type,        // DCT_DCT .. H_FLIPADST (spec order)
    input  logic [3:0]    bit_depth,      // 8, 10 or 12
    input  logic          lossless,
    output logic          busy,
    output logic          done,

    // residual read port (valid after done): addr = i*64 + j; the data answer one cycle after the address
    input  logic [11:0]   res_addr,
    output logic [TW-1:0] res_data,
    output logic [4*TW-1:0] res_data4,      // the aligned group of 4 columns containing res_addr
    // A run of 16 columns of row res_addr[11:6] (K60-139), for a residual add that walks the picture in aligned runs of
    // 16 samples: lane m is column c = res_off + m of the block (res_off: the run's first sample minus the block's,
    // -12 .. res_tw - 4 in steps of 4), or column res_tw - 1 - c with res_flip (the horizontally flipped transforms);
    // res_be16[m] says that c lies inside the block (0 .. res_tw - 1). Answered the cycle after, like res_data.
    input  logic signed [7:0] res_off = '0,
    input  logic          res_flip = 1'b0,
    input  logic [6:0]    res_tw = 7'd4,
    output logic [16*TW-1:0] res_data16,
    output logic [15:0]   res_be16
);
    // ---------------------------------------------------------------- tables (spec)
    logic [2:0] log2w, log2h;
    logic [1:0] row_shift_tab;
    always_comb begin
        case (tx_sz)
            5'd0:  begin log2w = 2; log2h = 2; row_shift_tab = 0; end   // 4x4
            5'd1:  begin log2w = 3; log2h = 3; row_shift_tab = 1; end   // 8x8
            5'd2:  begin log2w = 4; log2h = 4; row_shift_tab = 2; end   // 16x16
            5'd3:  begin log2w = 5; log2h = 5; row_shift_tab = 2; end   // 32x32
            5'd4:  begin log2w = 6; log2h = 6; row_shift_tab = 2; end   // 64x64
            5'd5:  begin log2w = 2; log2h = 3; row_shift_tab = 0; end   // 4x8
            5'd6:  begin log2w = 3; log2h = 2; row_shift_tab = 0; end   // 8x4
            5'd7:  begin log2w = 3; log2h = 4; row_shift_tab = 1; end   // 8x16
            5'd8:  begin log2w = 4; log2h = 3; row_shift_tab = 1; end   // 16x8
            5'd9:  begin log2w = 4; log2h = 5; row_shift_tab = 1; end   // 16x32
            5'd10: begin log2w = 5; log2h = 4; row_shift_tab = 1; end   // 32x16
            5'd11: begin log2w = 5; log2h = 6; row_shift_tab = 1; end   // 32x64
            5'd12: begin log2w = 6; log2h = 5; row_shift_tab = 1; end   // 64x32
            5'd13: begin log2w = 2; log2h = 4; row_shift_tab = 1; end   // 4x16
            5'd14: begin log2w = 4; log2h = 2; row_shift_tab = 1; end   // 16x4
            5'd15: begin log2w = 3; log2h = 5; row_shift_tab = 2; end   // 8x32
            5'd16: begin log2w = 5; log2h = 3; row_shift_tab = 2; end   // 32x8
            5'd17: begin log2w = 4; log2h = 6; row_shift_tab = 2; end   // 16x64
            default: begin log2w = 6; log2h = 4; row_shift_tab = 2; end // 64x16
        endcase
    end

    // 1D class per direction: 0 DCT, 1 ADST, 2 identity  (spec 7.13.3 lists)
    logic [1:0] row_cls, col_cls;
    always_comb begin
        case (tx_type)
            4'd0, 4'd1, 4'd4, 4'd11:                              row_cls = 2'd0; // DCT_DCT ADST_DCT FLIPADST_DCT H_DCT
            4'd2, 4'd3, 4'd5, 4'd6, 4'd7, 4'd8, 4'd13, 4'd15:     row_cls = 2'd1; // *ADST rows
            default:                                              row_cls = 2'd2; // IDTX V_DCT V_ADST V_FLIPADST
        endcase
        case (tx_type)
            4'd0, 4'd2, 4'd5, 4'd10:                              col_cls = 2'd0; // DCT_DCT DCT_ADST DCT_FLIPADST V_DCT
            4'd1, 4'd3, 4'd4, 4'd6, 4'd7, 4'd8, 4'd12, 4'd14:     col_cls = 2'd1; // *ADST cols
            default:                                              col_cls = 2'd2; // IDTX H_DCT H_ADST H_FLIPADST
        endcase
    end

    function automatic logic [3:0] prog_id(input logic [1:0] cls, input logic [2:0] nn, input logic ll);
        if (ll) return 4'd12;
        case (cls)
            2'd0:    return 4'(nn - 3'd2);
            2'd1:    return 4'd5 + 4'(nn - 3'd2);
            default: return 4'd8 + 4'(nn - 3'd2);
        endcase
    endfunction

    // ---------------------------------------------------------------- transpose memory
    // 64 banks x 64 entries x TW. Row/column access: element k of the vector is bank (k + s) mod 64, where s is
    // the row index (row mode: every bank at address s) or the column index (column mode: bank b at address
    // (b - s) mod 64). Distributed RAM: synchronous write, asynchronous read, so the residual read port below
    // stays combinational as before.
    typedef logic [TW-1:0] vec_t [64];
    logic          tm_we [64];
    logic [5:0]    tm_waddr [64], tm_raddr [64];
    logic [TW-1:0] tm_wdata [64], tm_rdata [64];
    genvar gb;
    generate
        for (gb = 0; gb < 64; gb++) begin : g_bank
            (* ram_style = "distributed" *) logic [TW-1:0] mem [0:63];
            always_ff @(posedge clk) if (tm_we[gb]) mem[tm_waddr[gb]] <= tm_wdata[gb];
            assign tm_rdata[gb] = mem[tm_raddr[gb]];
        end
    endgenerate
    // read side: mode/index chosen by the sequencer (loading a group) or the residual port (otherwise)
    logic       rd_col;                 // 0: row s, 1: column s
    logic [5:0] rd_s;
    vec_t       rd_vec;                 // element k (column j = k in row mode, row i = k in column mode)
    // The rotations by s are explicit 6-stage log rotators (2:1 muxes, 2^st words per stage): written as
    // indexed lookups, Vivado built 64 independent 64:1 muxes per bit (~10k LUTs each way, 2026-10-13).
    function automatic vec_t rot_left(input vec_t v, input logic [5:0] s);   // out[k] = in[(k + s) mod 64]
        vec_t t;
        t = v;
        for (int st = 0; st < 6; st++) if (s[st]) begin
            vec_t u;
            for (int k = 0; k < 64; k++) u[k] = t[(k + (1 << st)) % 64];
            t = u;
        end
        return t;
    endfunction
    function automatic vec_t rot_right(input vec_t v, input logic [5:0] s);  // out[b] = in[(b - s) mod 64]
        vec_t t;
        t = v;
        for (int st = 0; st < 6; st++) if (s[st]) begin
            vec_t u;
            for (int k = 0; k < 64; k++) u[k] = t[(k + 64 - (1 << st)) % 64];
            t = u;
        end
        return t;
    endfunction
    always_comb begin
        vec_t rdat;
        for (int b = 0; b < 64; b++) tm_raddr[b] = rd_col ? 6'(b - 32'(rd_s)) : rd_s;
        for (int b = 0; b < 64; b++) rdat[b] = tm_rdata[b];
        rd_vec = rot_left(rdat, rd_s);                                      // rotate left by s
    end
    // write side: a vector (row or column s) with per-element enables, from the store states or the coefficient
    // port, registered (wr_*_r) before the rotator and the bank write. Nothing reads a row / column in the cycle
    // its write lands: the passes read other rows / columns than they store, S_GSZ separates the row pass from
    // the column pass and S_DONE separates the last store from the residual reads.
    logic        wr_col, wr_col_r;
    logic [5:0]  wr_s, wr_s_r;
    logic [63:0] wr_en, wr_en_r;
    vec_t        wr_vec, wr_vec_r;
    always_ff @(posedge clk) begin
        wr_col_r <= wr_col;
        wr_s_r   <= wr_s;
        wr_en_r  <= rst ? '0 : wr_en;
        wr_vec_r <= wr_vec;
    end
    always_comb begin
        vec_t wdat;
        wdat = rot_right(wr_vec_r, wr_s_r);                                 // element b - s lands in bank b
        for (int b = 0; b < 64; b++) begin
            logic [5:0] k;
            k = 6'(b - 32'(wr_s_r));
            tm_we[b]    = wr_en_r[k];
            tm_waddr[b] = wr_col_r ? k : wr_s_r;
            tm_wdata[b] = wdat[b];
        end
    end

    // coefficient valid bitmap (the array is never cleared; a row read masks with its valid bits)
    logic [31:0] cv [0:31];
    logic [5:0]  nzr;                  // rows 0 .. nzr-1 are the ones written since the last clear (0 .. 32)
    logic signed [TW-1:0] dc_x;        // coefficient (0, 0) as written since the last clear (0 if it was not)
    logic        dc_multi;             // a coefficient other than (0, 0) was written since the last clear
    always_ff @(posedge clk) begin
        if (coef_clr && !busy) begin for (int i = 0; i < 32; i++) cv[i] <= '0; nzr <= '0; dc_x <= '0; dc_multi <= 1'b0; end
        else if (coef_we && !busy) begin
            cv[coef_addr[9:5]][coef_addr[4:0]] <= 1'b1;
            if ({1'b0, coef_addr[9:5]} >= nzr) nzr <= {1'b0, coef_addr[9:5]} + 6'd1;
            if (coef_addr == 10'd0) dc_x <= coef_data; else dc_multi <= 1'b1;
        end
    end

    // ---------------------------------------------------------------- latched parameters
    logic [3:0] l_bd;
    logic       l_lossless;
    logic [2:0] l_log2w, l_log2h;
    logic [6:0] w, h;
    logic [6:0] rrows;                 // rows the row pass runs: min(h, nzr at start, at least 1)
    logic       rect;                  // |log2W - log2H| == 1
    logic [1:0] l_rowshift;
    logic [1:0] row_cls_l, col_cls_l;   // latched 1D classes
    logic [4:0] row_clamp, col_clamp;
    assign w = 7'd1 << l_log2w;
    assign h = 7'd1 << l_log2h;
    assign row_clamp = 5'(l_bd) + 5'd8;
    assign col_clamp = (5'(l_bd) + 5'd6 > 5'd16) ? 5'(l_bd) + 5'd6 : 5'd16;

    // ---------------------------------------------------------------- level engine + row unit
    // The pass being executed: N = row length (w for rows, h for columns), G = rows per engine vector.
    logic       col;                    // 0: row pass, 1: column pass
    logic [2:0] n_l;                    // log2 N for this pass
    logic [1:0] cls_l;                  // 0 DCT, 1 ADST, 2 identity
    logic       stream;                 // rows go through itx_row (ADST4 / identity / WHT), not the engine
    logic [6:0] gmax;                   // 64 >> n_l
    logic [6:0] count;                  // vectors in this pass: h (rows) or w (columns)
    logic [6:0] real_cnt;               // vectors that get a transform: the rows that hold a coefficient (columns: all)
    assign n_l      = col ? l_log2h : l_log2w;
    assign cls_l    = col ? col_cls_l : row_cls_l;
    assign stream   = l_lossless || cls_l == 2'd2 || (cls_l == 2'd1 && n_l == 3'd2);
    assign gmax     = stream ? 7'd1 : (7'd64 >> n_l);
    assign count    = col ? w : h;
    assign real_cnt = col ? w : rrows;

    typedef enum logic [2:0] { S_IDLE, S_GSZ, S_ENG, S_STRM, S_FLAT, S_DC, S_DONE } state_t;
    state_t     state;
    localparam bit UNR = (ITX_UNROLL != 0);   // no engine pass (S_ENG): the engine's passes stream through itx_unr
    // An engine pass (S_ENG): three groups in flight, one being read into pk_in, one in the engine, one being stored
    // from pk_out. Vectors are numbered 0 .. r_cnt-1 in the order they are read; groups are r_gmax vectors, the last
    // one what is left.
    logic [6:0] r_cnt, r_gmax;          // real_cnt and gmax of this pass (registered in S_GSZ)
    logic [3:0] lv;                     // levels of this pass's program (nlvl of itx_lvl)
    assign lv = (cls_l == 2'd0) ? {n_l - 3'd1, 1'b0} : (n_l == 3'd3) ? 4'd5 : 4'd7;   // DCT4..64 2/4/6/8/10, ADST8 5, ADST16 7
    // loader
    logic [6:0] l_idx;                  // the vector the read port addresses: the next one to load
    logic       l_on;                   // the vector at l_idx is read this cycle (a group is being read)
    logic [4:0] l_left;                 // vectors of that group still to read, this one included
    logic [4:0] l_gsz;                  // size of the group last begun: the one in pk_in when pk_in is whole
    logic       ldp_v, ldp_last;        // the vector in rd_r shifts into pk_in this cycle / and is the last of its group
    logic       in_full;                // pk_in holds a whole group that has not started
    logic [6:0] l_rem;                  // vectors not yet read
    logic [4:0] l_ngsz;                 // size of the next group to read
    assign l_rem  = r_cnt - l_idx;
    assign l_ngsz = (l_rem < r_gmax) ? 5'(l_rem) : 5'(r_gmax);
    // engine: a group starts when pk_in is whole (or its last vector is shifting in) and e_per has run out. e_per is
    // max(levels, size of the group started): after `levels` clocks the engine is free (it takes a start in its done
    // cycle), after `size` clocks the store of the group before has left pk_out for this group's result.
    logic [4:0] e_per;                  // clocks until the engine may start again, this one included (0: idle)
    logic       go;                     // the group in pk_in starts next cycle
    assign go = !UNR && (state == S_ENG) && (in_full || (ldp_v && ldp_last)) && (e_per <= 5'd1);
    // store: groups leave the engine in the order they were read
    logic       s_on;                   // a vector of pk_out is stored this cycle
    logic [4:0] s_g, s_gsz;             // vectors stored so far / size of the group in pk_out
    logic [5:0] s_idx;                  // first vector of the group in pk_out
    logic       s_fin;                  // ... and it is the pass's last group
    logic [6:0] s_nidx;                 // first vector of the next group to arrive
    logic [6:0] s_rem;
    logic [4:0] s_ngsz;
    assign s_rem  = r_cnt - s_nidx;
    assign s_ngsz = (s_rem < r_gmax) ? 5'(s_rem) : 5'(r_gmax);
    logic [5:0] st_cur;                 // the vector stored this cycle: the top slot of pk_out, the group's last first
    assign st_cur = s_idx + 6'(s_gsz) - 6'd1 - 6'(s_g);
    // the shortcuts
    logic [2:0] fcnt;                   // step of S_FLAT / S_DC
    logic       vflat;                  // every row of the Residual equals row 0 (set by S_FLAT / S_DC, until the next start)
    logic       fl;                     // the read port and the pre-scale multipliers serve S_FLAT
    assign fl = (state == S_FLAT);

    logic [64*TW-1:0] pk_in, pk_out;    // packed engine input (shift-in from the top) / output (shift-out)
    logic             e_start, e_done;
    logic [2:0]       e_prog;
    logic [4:0]       e_r;
    logic [64*TW-1:0] e_out;
    always_comb begin
        e_prog = (cls_l == 2'd0) ? 3'(n_l - 3'd2) : 3'(n_l + 3'd2);     // DCT n -> 0..4, ADST8 -> 5, ADST16 -> 6
        e_r    = col ? col_clamp : row_clamp;
    end
    logic [64*TW-1:0] ld_vec_f;         // the loaded row as a flat vector
    logic [64*TW-1:0] u_out;            // ITX_UNROLL: the unrolled engine's result for the vector loaded `lv` + 1 clocks before
    if (!UNR) begin : g_lvl
        itx_lvl #(.TW(TW)) u_lvl (.clk, .rst, .start(e_start), .prog(e_prog), .r(e_r), .in_vec(pk_in),
                                  .busy(), .done(e_done), .out_vec(e_out));
        assign u_out = '0;
    end else begin : g_unr
        // its input register is the stage of ld_row (ld_v); elements 32 .. 63 of a loaded vector are zero in both passes
        itx_unr #(.TW(TW)) u_unr (.clk, .prog(e_prog), .r(e_r), .in_vec(ld_vec_f[32*TW-1:0]), .out_vec(u_out));
        assign e_done = 1'b0;
        assign e_out  = '0;
    end
    // streamed rows (ADST4 / identity / WHT): a 4-stage pipeline, one row per clock —
    //   1 read row ri -> rd_r   2 rd_r -> mask / pre-scale -> ld_row   3 ld_row -> itx_row -> st_row
    //   4 st_row -> round/clamp -> write row st_i (which lands a cycle later through wr_*_r)
    logic [1:0]       rk;               // row unit kind: 0 ADST4, 1 identity, 2 WHT
    logic [32*TW-1:0] rw_out;
    logic [32*TW-1:0] ld_row, st_row;
    logic             rd_v, ld_v, st_v;
    logic [6:0]       ri, ld_i, st_i;
    assign rk = l_lossless ? 2'd2 : (cls_l == 2'd2) ? 2'd1 : 2'd0;
    // The store of a pass in S_STRM: after the one stage of itx_row (st_v / st_i), or with ITX_UNROLL, for a pass of the
    // unrolled engine (netp), after its `lv` levels: st_v is then the valid bit of the engine's level 0 and uq_v[j] that
    // of level j + 1, the index beside it.
    logic       netp;                   // this pass runs through the unrolled engine
    logic       sto_v;                  // a vector is stored this cycle
    logic [5:0] sto_i;                  // ... this one
    logic       uq_busy;                // vectors are inside the engine beyond level 0
    assign netp = UNR && !stream;
    if (UNR) begin : g_uq
        logic [8:0] uq_v;
        logic [5:0] uq_i [9];
        always_ff @(posedge clk) begin
            if (rst || state != S_STRM) uq_v <= '0;        // S_GSZ comes before every pass
            else                        uq_v <= {uq_v[7:0], st_v};
            uq_i[0] <= st_i[5:0];
            for (int k = 1; k < 9; k++) uq_i[k] <= uq_i[k-1];
        end
        assign sto_v   = netp ? uq_v[lv - 4'd2] : st_v;
        assign sto_i   = netp ? uq_i[lv - 4'd2] : st_i[5:0];
        assign uq_busy = netp && ((uq_v & (9'h1FF >> (4'd10 - lv))) != 9'd0);   // levels 1 .. lv - 1
    end else begin : g_nuq
        assign sto_v   = st_v;
        assign sto_i   = st_i[5:0];
        assign uq_busy = 1'b0;
    end
    itx_row #(.TW(TW)) u_row (.kind(rk), .n(n_l), .wht_shift(col ? 2'd0 : 2'd2), .in_vec(ld_row), .out_vec(rw_out));

    // Round2 helper with a variable shift (0..4)
    function automatic logic signed [TW-1:0] round2v(input logic signed [TW-1:0] x, input logic [2:0] sh);
        logic signed [TW:0] t;
        if (sh == 3'd0) return x;
        t = (TW+1)'(x) + (TW+1)'(1 <<< (sh - 3'd1));
        return TW'(t >>> sh);
    endfunction

    logic signed [TW-1:0] clip_lo, clip_hi;
    assign clip_lo = -(TW'(1) <<< (col_clamp - 5'd1));
    assign clip_hi =  (TW'(1) <<< (col_clamp - 5'd1)) - TW'(1);

    // read stage register: the rotated vector read this cycle, with its index, its row's valid bits and the
    // residual port's column; everything downstream reads these
    logic [6:0] ld_idx;                 // the row / column being read: the stream index or the group's cur
    assign ld_idx = (state == S_STRM) ? ri : fl ? 7'd0 : l_idx;
    vec_t        rd_r;
    logic [6:0]  rd_idx_r;
    logic [31:0] cv_row_r;
    logic [5:0]  res_lo_r;
    logic signed [7:0] res_off_r;
    logic        res_flip_r;
    logic [6:0]  res_tw_r;
    always_ff @(posedge clk) begin
        res_off_r <= res_off; res_flip_r <= res_flip; res_tw_r <= res_tw;
        rd_r     <= rd_vec;
        rd_idx_r <= ld_idx;
        cv_row_r <= cv[ld_idx[4:0]];
        res_lo_r <= res_addr[5:0];
    end
    // loaded vector for the row / column in rd_r: a coefficient row (valid bits, size, rectangular pre-scale), a
    // residual column (rows below h), or in S_FLAT row 0 of the row pass's output times 2896 (the column pass of a
    // block with nothing below row 0, through the pre-scale multipliers)
    vec_t ld_vec;
    always_comb begin
        for (int k = 0; k < 64; k++) begin
            logic signed [TW-1:0]  c;
            logic signed [TW+12:0] p;
            c = '0; p = '0;
            if (!col || fl) begin
                if (fl) c = (k < 32 && k < 32'(w)) ? signed'(rd_r[k]) : '0;
                else    c = (rd_idx_r < 7'd32 && rd_idx_r < h && k < 32 && k < 32'(w) && cv_row_r[k[4:0]]) ? signed'(rd_r[k]) : '0;
                p = c * 13'sd2896;
                ld_vec[k] = (rect || fl) ? TW'((p + (TW+13)'(2048)) >>> 12) : TW'(c);
            end else begin
                ld_vec[k] = (k < 32'(rrows) && rd_idx_r < w) ? rd_r[k] : '0;   // rows >= rrows were not stored: zero
            end
            ld_vec_f[k*TW +: TW] = ld_vec[k];
        end
    end
    // read port select: the sequencer during a pass (in S_ENG always the next vector to load: a read has no effect
    // until ldp_v shifts it in), the residual port otherwise (row 0 for every row when the block is flat)
    always_comb begin
        if (state == S_ENG) begin rd_col = col; rd_s = l_idx[5:0]; end
        else if (state == S_STRM) begin rd_col = col; rd_s = ri[5:0]; end
        else if (fl) begin rd_col = 1'b0; rd_s = 6'd0; end
        else begin rd_col = 1'b0; rd_s = vflat ? 6'd0 : res_addr[11:6]; end
    end
    assign res_data = rd_r[res_lo_r];
    always_comb for (int l = 0; l < 4; l++) res_data4[l*TW +: TW] = rd_r[{res_lo_r[5:2], 2'(l)}];
    always_comb begin
        for (int m = 0; m < 16; m++) begin
            logic signed [8:0] c, cf;
            c  = 9'(res_off_r) + 9'sd0 + 9'(m);
            cf = res_flip_r ? (9'({2'b00, res_tw_r}) - 9'sd1 - c) : c;
            res_be16[m] = (c >= 0) && (c < $signed({2'b00, res_tw_r}));
            res_data16[m*TW +: TW] = res_be16[m] ? rd_r[cf[5:0]] : '0;
        end
    end

    // engine load: a vector read by the loader lands in rd_r; the cycle after (ldp_v), it shifts into pk_in from the
    // top. The engine reads pk_in in its start cycle only, so the next group's first vector may shift in that cycle.
    always_ff @(posedge clk) begin
        if (ldp_v && !UNR) begin
            case (n_l)
                3'd2:    pk_in <= {ld_vec_f[4*TW-1:0],  pk_in[64*TW-1:4*TW]};
                3'd3:    pk_in <= {ld_vec_f[8*TW-1:0],  pk_in[64*TW-1:8*TW]};
                3'd4:    pk_in <= {ld_vec_f[16*TW-1:0], pk_in[64*TW-1:16*TW]};
                3'd5:    pk_in <= {ld_vec_f[32*TW-1:0], pk_in[64*TW-1:32*TW]};
                default: pk_in <= ld_vec_f;
            endcase
        end
    end

    // the row being stored: the top slot of pk_out (lanes 64-N .. 63), the streamed row, or the unrolled engine's result
    logic [TW-1:0] st_vec [64];
    always_comb begin
        for (int j = 0; j < 64; j++) st_vec[j] = '0;
        if (netp && !fl) begin
            for (int j = 0; j < 64; j++) st_vec[j] = u_out[j*TW +: TW];
        end else if (state == S_STRM || fl) begin                           // S_FLAT stores straight from ld_row
            for (int j = 0; j < 32; j++) st_vec[j] = fl ? ld_row[j*TW +: TW] : st_row[j*TW +: TW];
        end else if (!UNR) begin
            case (n_l)
                3'd2:    for (int j = 0; j < 4;  j++) st_vec[j] = pk_out[(60 + j)*TW +: TW];
                3'd3:    for (int j = 0; j < 8;  j++) st_vec[j] = pk_out[(56 + j)*TW +: TW];
                3'd4:    for (int j = 0; j < 16; j++) st_vec[j] = pk_out[(48 + j)*TW +: TW];
                3'd5:    for (int j = 0; j < 32; j++) st_vec[j] = pk_out[(32 + j)*TW +: TW];
                default: for (int j = 0; j < 64; j++) st_vec[j] = pk_out[j*TW +: TW];
            endcase
        end
    end

    // S_DC: the block whose only coefficient is (0, 0), DCT both ways. One multiplier, a multiply or a round-and-clamp
    // a step (2026-12-02: with the row pass in one step the chain was the block's longest path out of context):
    //   (start: dc_v = the coefficient; a block that is not rectangular starts at step 1)
    //   0  dc_v = Round2(2896 dc_v, 12): the pre-scale of a rectangular block
    //   1  dc_v = Round2(2896 dc_v, 12): the row pass's rotation
    //   2  dc_v clamped as the network's Hadamards clamp it (row range), the row store's Round2 by rowShift and clamp
    //      to the column range
    //   3  dc_v = Round2(2896 dc_v, 12): the column pass's rotation
    //   4  dc_w = dc_v clamped (column range), Round2 by 4: written to every lane of row 0
    logic signed [TW-1:0] dc_v, dc_r12, dc_row, dc_w;
    logic signed [TW-1:0] rclip_lo, rclip_hi;
    assign rclip_lo = -(TW'(1) <<< (row_clamp - 5'd1));
    assign rclip_hi =  (TW'(1) <<< (row_clamp - 5'd1)) - TW'(1);
    always_comb begin
        logic signed [TW-1:0]  t;
        logic signed [TW+12:0] pp;
        pp     = dc_v * 13'sd2896;
        dc_r12 = TW'((pp + (TW+13)'(2048)) >>> 12);
        t      = (dc_v < rclip_lo) ? rclip_lo : (dc_v > rclip_hi) ? rclip_hi : dc_v;
        t      = round2v(t, 3'(l_rowshift));
        dc_row = (t < clip_lo) ? clip_lo : (t > clip_hi) ? clip_hi : t;
        t      = (dc_v < clip_lo) ? clip_lo : (dc_v > clip_hi) ? clip_hi : dc_v;
        dc_w   = round2v(t, 3'd4);
    end

    // write port: the stored row / column (rounded, and clamped after the row pass) or one coefficient while idle.
    // One shared round2v/clamp datapath for both passes: the row store rounds by l_rowshift and clamps to the
    // column range, the column store rounds by 4 (0 when lossless) without clamp.
    // S_FLAT writes row 0 (the column pass's rounding, no clamp); S_DC writes its one value to every lane of row 0.
    always_comb begin
        logic [2:0] st_sh;
        wr_col = col; wr_s = (state == S_STRM || UNR) ? sto_i : st_cur; wr_en = '0;
        if (fl || state == S_DC) begin wr_col = 1'b0; wr_s = 6'd0; end
        st_sh  = col ? (l_lossless ? 3'd0 : 3'd4) : 3'(l_rowshift);
        for (int k = 0; k < 64; k++) begin
            logic signed [TW-1:0] v;
            v = round2v(signed'(st_vec[k]), st_sh);
            if (!col) v = (v < clip_lo) ? clip_lo : (v > clip_hi) ? clip_hi : v;
            wr_vec[k] = (state == S_DC) ? dc_w : (state == S_ENG || state == S_STRM || fl) ? v : '0;
        end
        case (state)
            S_ENG:  wr_en = s_on ? '1 : '0;
            S_STRM: wr_en = sto_v ? '1 : '0;
            S_FLAT: wr_en = (fcnt == 3'd2) ? '1 : '0;
            S_DC:   wr_en = (fcnt == 3'd4) ? '1 : '0;
            S_IDLE: if (coef_we && !busy) begin
                wr_col = 1'b0;
                wr_s = {1'b0, coef_addr[9:5]};
                wr_en[6'(coef_addr[4:0])] = 1'b1;
                wr_vec[6'(coef_addr[4:0])] = coef_data;
            end
            default: ;
        endcase
    end

    // ---------------------------------------------------------------- sequencer
    logic [4:0] gsz0;                   // size of a pass's first group
    assign gsz0 = (real_cnt < gmax) ? 5'(real_cnt) : 5'(gmax);
    logic dc_ok, flat_ok, rect_c;
    assign rect_c  = (log2w > log2h) ? (log2w - log2h == 3'd1) : (log2h - log2w == 3'd1);
    assign dc_ok   = !dc_multi && !lossless && row_cls == 2'd0 && col_cls == 2'd0;          // at start, from the inputs
    assign flat_ok = col && rrows == 7'd1 && !l_lossless && col_cls_l == 2'd0 && l_log2w != 3'd6;   // in the column pass's S_GSZ

    always_ff @(posedge clk) begin
        done    <= 1'b0;
        e_start <= 1'b0;
        ldp_v   <= 1'b0;
        if (rst) begin
            state   <= S_IDLE;
            busy    <= 1'b0;
            col     <= 1'b0;
            l_on    <= 1'b0;
            in_full <= 1'b0;
            e_per   <= '0;
            s_on    <= 1'b0;
            vflat   <= 1'b0;
            fcnt    <= '0;
        end else begin
            case (state)
                S_IDLE: if (start) begin
                    l_bd       <= bit_depth;
                    l_lossless <= lossless;
                    l_log2w    <= log2w;
                    l_log2h    <= log2h;
                    rrows      <= (nzr == 6'd0) ? 7'd1 : (7'(nzr) > (7'd1 << log2h)) ? (7'd1 << log2h) : 7'(nzr);
                    rect       <= rect_c;
                    l_rowshift <= lossless ? 2'd0 : row_shift_tab;
                    row_cls_l  <= row_cls;
                    col_cls_l  <= col_cls;
                    col        <= 1'b0;
                    busy       <= 1'b1;
                    vflat      <= 1'b0;
                    fcnt       <= (dc_ok && !rect_c) ? 3'd1 : 3'd0;
                    dc_v       <= dc_x;
                    state      <= dc_ok ? S_DC : S_GSZ;
                end
                S_GSZ: begin                       // a pass begins: its counts from the latched parameters (one cycle)
                    r_cnt   <= real_cnt;
                    r_gmax  <= gmax;
                    l_idx   <= '0;
                    l_left  <= gsz0;
                    l_gsz   <= gsz0;
                    l_on    <= 1'b1;
                    in_full <= 1'b0;
                    e_per   <= '0;
                    s_on    <= 1'b0;
                    s_nidx  <= '0;
                    fcnt    <= '0;
                    state   <= flat_ok ? S_FLAT : (stream || UNR) ? S_STRM : S_ENG;
                    ri <= '0; rd_v <= 1'b0; ld_v <= 1'b0; st_v <= 1'b0;
                end
                // ---- streamed rows: the whole pass, one row per clock through the 3-stage pipeline
                S_STRM: begin
                    rd_v    <= (ri < real_cnt);
                    ri      <= ri + 7'd1;
                    ld_row  <= ld_vec_f[32*TW-1:0];
                    ld_v    <= rd_v;
                    ld_i    <= rd_idx_r;
                    st_row  <= rw_out;
                    st_v    <= ld_v;
                    st_i    <= ld_i;
                    if (ri >= real_cnt && !rd_v && !ld_v && !st_v && !uq_busy) begin   // all rows read, pipeline drained
                        if (col) state <= S_DONE;
                        else begin col <= 1'b1; state <= S_GSZ; end
                    end
                end
                // ---- an engine pass
                S_ENG: if (!UNR) begin
                    // loader: the vectors of a group one a clock; the next group begins in the cycle the one before
                    // is handed to the engine (its first vector shifts into pk_in in the engine's start cycle)
                    if (l_on) begin
                        ldp_v    <= 1'b1;
                        ldp_last <= (l_left == 5'd1);
                        l_idx    <= l_idx + 7'd1;
                        l_left   <= l_left - 5'd1;
                        if (l_left == 5'd1) l_on <= 1'b0;
                    end else if (go && l_rem != 7'd0) begin
                        ldp_v    <= 1'b1;
                        ldp_last <= (l_ngsz == 5'd1);
                        l_idx    <= l_idx + 7'd1;
                        l_left   <= l_ngsz - 5'd1;
                        l_gsz    <= l_ngsz;
                        l_on     <= (l_ngsz != 5'd1);
                    end
                    if (ldp_v && ldp_last) in_full <= 1'b1;
                    // engine
                    if (e_per != 5'd0) e_per <= e_per - 5'd1;
                    if (go) begin
                        e_start <= 1'b1;
                        in_full <= 1'b0;
                        e_per   <= (5'(lv) > l_gsz) ? 5'(lv) : l_gsz;
                    end
                    // store: the vectors of the group in pk_out, top slot first
                    if (s_on) begin
                        case (n_l)
                            3'd2:    pk_out <= {pk_out[60*TW-1:0], {(4*TW){1'b0}}};
                            3'd3:    pk_out <= {pk_out[56*TW-1:0], {(8*TW){1'b0}}};
                            3'd4:    pk_out <= {pk_out[48*TW-1:0], {(16*TW){1'b0}}};
                            3'd5:    pk_out <= {pk_out[32*TW-1:0], {(32*TW){1'b0}}};
                            default: pk_out <= '0;
                        endcase
                        if (s_g + 5'd1 == s_gsz) begin
                            s_on <= 1'b0;
                            if (s_fin) begin
                                if (col) state <= S_DONE;
                                else begin col <= 1'b1; state <= S_GSZ; end
                            end
                        end else s_g <= s_g + 5'd1;
                    end
                    if (e_done) begin                          // a group leaves the engine (e_per: never while one is mid-store)
                        pk_out <= e_out;
                        s_on   <= 1'b1;
                        s_g    <= '0;
                        s_idx  <= s_nidx[5:0];
                        s_gsz  <= s_ngsz;
                        s_nidx <= s_nidx + 7'(s_ngsz);
                        s_fin  <= (s_rem <= r_gmax);
                    end
                end
                // ---- the column pass of a block with nothing below row 0: read row 0, x 2896, write row 0
                S_FLAT: begin
                    fcnt <= fcnt + 3'd1;
                    if (fcnt == 3'd1) ld_row <= ld_vec_f[32*TW-1:0];
                    if (fcnt == 3'd2) begin vflat <= 1'b1; state <= S_DONE; end
                end
                // ---- the block of one coefficient (the chain above)
                S_DC: begin
                    fcnt <= fcnt + 3'd1;
                    if (fcnt == 3'd0 || fcnt == 3'd1 || fcnt == 3'd3) dc_v <= dc_r12;
                    if (fcnt == 3'd2) dc_v <= dc_row;
                    if (fcnt == 3'd4) begin vflat <= 1'b1; state <= S_DONE; end
                end
                S_DONE: begin
                    done  <= 1'b1;
                    busy  <= 1'b0;
                    state <= S_IDLE;
                end
                default: state <= S_IDLE;
            endcase
        end
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk)
        if (!rst && state == S_ENG && e_done && s_on && s_g + 5'd1 != s_gsz)
            $fatal(1, "itx2d: a group left the engine while vector %0d of %0d of the one before was being stored", s_g, s_gsz);
    // ITX_UNROLL: there is no engine pass, and a streamed pass never stores a vector it has not read (the store is
    // `lv` + 2 stages behind the read of the same vector; a store at or ahead of the read index would overwrite a row /
    // column of the memory before the pass has loaded it)
    always_ff @(posedge clk) begin
        if (!rst && UNR && state == S_ENG)
            $fatal(1, "itx2d: ITX_UNROLL and an engine pass (S_ENG)");
        if (!rst && UNR && state == S_STRM && netp && (e_r < 5'd16 || 32'(e_r) > TW))
            $fatal(1, "itx2d: clamp range %0d outside 16 .. TW (itx_unr's clamp)", e_r);
        if (!rst && UNR && state == S_STRM && sto_v && {1'b0, sto_i} >= ri)
            $fatal(1, "itx2d: vector %0d stored while the read is at %0d", sto_i, ri);
    end
`endif
endmodule
