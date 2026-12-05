// openav1 — chroma-from-luma prediction (AV1 spec 7.11.5), docs/intra-throughput.md (K60-174).
//
// The caller reads the reconstructed luma under the chroma block from the frame memory in aligned runs of 16
// samples and hands each run over as it arrives (luma_we): for chroma row luma_row, the run luma_run of the region
// (region column 16 luma_run .. + 15; a region narrower than 16 sits at 4 luma_off inside its run), and with
// vertical subsampling the two luma rows of a chroma row one after the other (luma_second on the lower one). Rows
// below the available luma are the caller's to clamp (it reads the last available row pair again); columns right of
// it are clamped here (luma_avail_w, the spec's Min(lumaX, MaxLumaW - (1 << subX))). The block subsamples the run as
// it comes (pair sums along the row, the row pair added, << 3 - subX - subY), stores the chroma row's values eight
// to a word and adds them up, so nothing of the luma is kept and no pass over it follows.
//
// start (after the last run has been handed over): the average is taken once the load has drained, then the block
// emits Clip1(dc + Round2Signed(alpha * (L - avg), 6)) in raster order, EL pixels a clock, positioned in the picture's
// aligned run of 16 samples (out_pix16 / out_be16; run_off = the chroma block's x within its run, in groups of 4),
// with (x, y) of the group's first pixel alongside. dc is the block's DC prediction, one value (the intra
// predictor's dc_out); done is raised with the last group.
//
// log2w, sub_x, sub_y, luma_off and luma_avail_w are read while the runs are handed over, the rest at start.
// (Until K60-174 the block held the luma region, the DC prediction read back from the frame memory and the
// subsampled values in three 1024-entry stores and took one sample a clock in each of four passes.)
module cfl #(
    parameter int PW = 12,
    parameter int EL = 4                     // pixels a clock out: 4 or 8 (one multiplier each)
) (
    input  logic          clk,
    input  logic          rst,

    input  logic          luma_we,
    input  logic [16*PW-1:0] luma_data16,
    input  logic [4:0]    luma_row,         // chroma row
    input  logic [1:0]    luma_run,
    input  logic          luma_second,      // sub_y: the lower luma row of the chroma row (the upper one came just before)
    input  logic [1:0]    luma_off,         // the region's x within its run of 16, / 4 (0 for a region 16 wide or more)

    input  logic          start,
    input  logic [2:0]    log2w,            // chroma block, 2..5
    input  logic [2:0]    log2h,
    input  logic          sub_x,
    input  logic          sub_y,
    input  logic signed [5:0] alpha,        // CflAlpha: -16..16
    input  logic [3:0]    bit_depth,
    input  logic [6:0]    luma_avail_w,     // 1..64: valid luma columns from the region's first (MaxLumaW - lumaX0)
    input  logic [PW-1:0] dc,
    input  logic [1:0]    run_off,          // the chroma block's x within its run of 16, / 4 (0 for w >= 16)
    output logic          busy,
    output logic          done,

    output logic          out_valid,
    output logic [4:0]    out_x,
    output logic [4:0]    out_y,
    output logic [16*PW-1:0] out_pix16,     // the run of 16 samples that holds the group: sample m at [m*PW +: PW],
    output logic [15:0]   out_be16          // valid where out_be16[m]
);
    localparam int LW = PW + 3;              // an L value: up to 4 samples summed, << up to 3

    // ------------------------------------------------------------------ load
    // stage 0: the run as it comes from the frame memory's read mux, registered
    logic               q_we, q_second;
    logic [16*PW-1:0]   q_data;
    logic [4:0]         q_row;
    logic [1:0]         q_run;
    always_ff @(posedge clk) begin
        q_we <= luma_we && !rst; q_data <= luma_data16; q_row <= luma_row; q_run <= luma_run; q_second <= luma_second;
    end
    // stage 1: the region's columns to lane 0, pair sums along the row, the row pair added, the scale
    logic [16*PW-1:0]   rot;
    assign rot = q_data >> (4 * PW * int'(luma_off));
    logic [PW:0]        hs [16];
    logic [PW:0]        hold [8];            // the upper luma row's pair sums (sub_y implies sub_x: 8 a run)
    logic [PW+1:0]      vs [16];
    always_comb begin
        for (int j = 0; j < 16; j++) begin
            if (sub_x) hs[j] = (j < 8) ? (PW+1)'(rot[(2 * (j % 8)) * PW +: PW]) + (PW+1)'(rot[(2 * (j % 8) + 1) * PW +: PW]) : '0;
            else       hs[j] = (PW+1)'(rot[j * PW +: PW]);
            vs[j] = (sub_y && j < 8) ? (PW+2)'(hold[j % 8]) + (PW+2)'(hs[j]) : (PW+2)'(hs[j]);
        end
    end
    logic               r1_v;
    logic [LW-1:0]      r1_val [16];
    logic [4:0]         r1_row;
    logic [1:0]         r1_run;
    always_ff @(posedge clk) begin
        r1_v <= q_we && (!sub_y || q_second) && !rst;
        r1_row <= q_row; r1_run <= q_run;
        if (q_we && !q_second) for (int j = 0; j < 8; j++) hold[j] <= hs[j];
        for (int j = 0; j < 16; j++) r1_val[j] <= LW'(vs[j]) << (2'd3 - 2'(sub_x) - 2'(sub_y));
    end
    // stage 2: the clamp at the last available column, the store, the sum of the row's values inside the block.
    // The chroma row's values in words of eight: word (row, column >> 4) of half column[3] (two halves, so that a run
    // of 16 chroma values, 4:4:4, is stored in one clock).
    logic [5:0]         jmax, cb;            // the last available chroma column; the run's first chroma column
    logic               pick_here;
    logic [LW-1:0]      pick, lastv, lastsel;
    logic [LW-1:0]      cv [16];
    logic [LW+3:0]      s2_c, s2;
    logic               s2_v, s2_first;
    always_comb begin
        jmax = 6'((luma_avail_w >> sub_x) - 7'd1);
        cb   = sub_x ? {1'b0, r1_run, 3'b000} : {r1_run, 4'b0000};
        pick_here = (jmax >= cb) && (jmax - cb < (sub_x ? 6'd8 : 6'd16));
        pick = r1_val[4'(jmax - cb)];
        lastsel = (jmax >= cb) ? pick : lastv;
        s2_c = '0;
        for (int c = 0; c < 16; c++) begin
            cv[c] = (cb + 6'(c) <= jmax) ? r1_val[c] : lastsel;
            if ((c < 8 || !sub_x) && (7'(cb) + 7'(c) < (7'd1 << log2w))) s2_c += (LW+4)'(cv[c]);
        end
    end
    (* ram_style = "distributed" *) logic [8*LW-1:0] H0 [64];
    (* ram_style = "distributed" *) logic [8*LW-1:0] H1 [64];
    logic [8*LW-1:0]    cv_lo, cv_hi;
    always_comb for (int c = 0; c < 8; c++) begin cv_lo[c * LW +: LW] = cv[c]; cv_hi[c * LW +: LW] = cv[c + 8]; end
    logic [LW+9:0]      lsum;                // up to 1024 values
    always_ff @(posedge clk) begin
        s2_v <= r1_v && !rst; s2 <= s2_c; s2_first <= (r1_row == 5'd0) && (r1_run == 2'd0);
        if (r1_v && pick_here) lastv <= pick;
        if (r1_v) begin
            if (sub_x) begin
                if (!r1_run[0]) H0[{r1_row, r1_run[1]}] <= cv_lo;
                else            H1[{r1_row, r1_run[1]}] <= cv_lo;
            end else begin
                H0[{r1_row, r1_run[0]}] <= cv_lo;
                H1[{r1_row, r1_run[0]}] <= cv_hi;
            end
        end
        // the sum restarts with the block's first run, so nothing is carried from one block to the next
        if (s2_v) lsum <= (s2_first ? '0 : lsum) + (LW+10)'(s2);
    end

    // ------------------------------------------------------------------ emit
    typedef enum logic [1:0] { S_IDLE, S_AVG, S_OUT, S_DRAIN } state_t;
    state_t state;
    logic [5:0]  w, h;
    logic signed [5:0] l_alpha;
    logic [3:0]  l_bd;
    logic [PW-1:0] l_dc;
    logic [1:0]  l_roff;
    logic [3:0]  lsz;                        // log2w + log2h (up to 10)
    logic [LW-1:0] avg;
    logic [4:0]  px, py;

    // the word of the position, and each lane's value in it: lane l is column px + l, or with eight lanes in a
    // 4-wide block column px + (l & 3) (so that every sample of the run of 16 is one lane's output wherever the
    // block lies in it)
    logic [8*LW-1:0] word;
    assign word = px[3] ? H1[{py, px[4]}] : H0[{py, px[4]}];
    logic [15:0] be_c;
    always_comb begin
        logic [3:0] lo;
        logic [4:0] n;
        lo = {l_roff, 2'b00} + px[3:0];
        n  = (w < 6'(EL)) ? 5'(w) : 5'(EL);
        be_c = 16'((32'd1 << n) - 32'd1) << lo;
    end
    logic                 e_valid;
    logic [4:0]           e_x, e_y;
    logic [15:0]          e_be;
    logic signed [LW:0]   e_d [EL];          // L - avg
    logic [PW-1:0]        o_c [EL];
    always_comb begin
        for (int l = 0; l < EL; l++) begin
            logic signed [LW+6:0] sc;        // 6 x (LW + 1) bits, signed
            logic signed [LW+6:0] r;
            sc = l_alpha * e_d[l];
            if (sc >= 0) r = (sc + (LW+7)'(32)) >>> 6; else r = -((-sc + (LW+7)'(32)) >>> 6);      // Round2Signed(sc, 6)
            r = r + $signed({1'b0, (LW + 6 - PW)'(0), l_dc});
            if (r < 0) o_c[l] = '0;
            else if (r > $signed((LW+7)'((32'd1 << l_bd) - 32'd1))) o_c[l] = PW'((32'd1 << l_bd) - 32'd1);
            else o_c[l] = PW'(r);
        end
    end
    always_ff @(posedge clk) begin                // the output register: sample m of the run is lane m mod EL
        out_valid <= e_valid && !rst;
        out_x <= e_x; out_y <= e_y; out_be16 <= e_be;
        for (int m = 0; m < 16; m++) out_pix16[m * PW +: PW] <= o_c[m % EL];
    end

    always_ff @(posedge clk) begin
        done <= 1'b0;
        e_valid <= 1'b0;
        if (rst) begin
            state <= S_IDLE; busy <= 1'b0;
        end else begin
            case (state)
            S_IDLE: begin
                if (start) begin
                    w <= 6'd1 << log2w; h <= 6'd1 << log2h; lsz <= 4'(log2w) + 4'(log2h);
                    l_alpha <= alpha; l_bd <= bit_depth; l_dc <= dc; l_roff <= run_off;
                    px <= '0; py <= '0;
                    busy <= 1'b1; state <= S_AVG;
                end
            end
            S_AVG: if (!q_we && !r1_v && !s2_v) begin              // the load has drained: avg = Round2(sum, log2w + log2h)
                avg <= LW'((lsum + ((LW+10)'(1) << (lsz - 4'd1))) >> lsz);
                state <= S_OUT;
            end
            S_OUT: begin
                for (int l = 0; l < EL; l++) begin
                    logic [2:0] vi;
                    vi = (EL == 8) ? ((w == 6'd4) ? 3'(l & 3) : 3'(l)) : {px[2], 2'(l)};
                    e_d[l] <= $signed({1'b0, word[32'(vi) * LW +: LW]}) - $signed({1'b0, avg});
                end
                e_valid <= 1'b1; e_x <= px; e_y <= py; e_be <= be_c;
                if (6'(px) + 6'(EL) >= w) begin
                    px <= '0;
                    if (6'(py) + 6'd1 == h) state <= S_DRAIN;
                    else py <= py + 5'd1;
                end else px <= px + 5'(EL);
            end
            S_DRAIN: begin                                          // the last group leaves the output register this cycle
                done <= 1'b1; busy <= 1'b0; state <= S_IDLE;
            end
            default: state <= S_IDLE;
            endcase
        end
    end
endmodule
