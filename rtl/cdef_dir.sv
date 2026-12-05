// CDEF direction search (spec 7.15.2) for one 8x8 luma block: a four-stage search, a module of its own for the
// streaming CDEF stage (docs/filter-chain.md). A block may enter every clock.
//   px  : the block's 64 deblocked samples, sample (line i, column j) at bits (8 i + j) * 12
//   cs  : bit_depth - 8
//   dir, var : the direction and the variance (as the specification's yDir and var), four clocks after v_in
// Stages: partial sums; their squares (in DSPs: only the sums the costs use); the eight costs (the squares that share
// the weight 105 are summed first); the best direction and the variance.
// Widths (K60-146 run 17): a sample >> cs is 8 bits, so s is -128 .. 127, a partial sum of at most 8 of them is
// -1024 .. 1016 (12 bits signed), its square at most 2^20 (22 bits signed), and a cost at most
// 14 * 840 * 2^20 + 105 * 2^20 < 2^34 (36 bits signed with room). Samples over the bit depth stop the simulation.
module cdef_dir
  import cdef_pkg::*;
(
    input  logic            clk,
    input  logic            rst,
    input  logic            v_in,
    input  logic [64*12-1:0] px,
    input  logic [3:0]      cs,
    output logic            v_out,
    output logic [2:0]      dir,
    output logic [31:0]     var_o
);
    logic signed [11:0] part [0:7][0:14];
    always_comb begin
        for (int d = 0; d < 8; d++) for (int k = 0; k < 15; k++) part[d][k] = 12'sd0;
        for (int i = 0; i < 8; i++)
            for (int j = 0; j < 8; j++) begin
                logic signed [11:0] s;
                logic [11:0] sh;
                sh = px[(8 * i + j) * 12 +: 12] >> cs;
                s = 12'(signed'({4'b0, sh[7:0]})) - 12'sd128;
                part[0][i + j] = part[0][i + j] + s;
                part[1][i + (j >> 1)] = part[1][i + (j >> 1)] + s;
                part[2][i] = part[2][i] + s;
                part[3][3 + i - (j >> 1)] = part[3][3 + i - (j >> 1)] + s;
                part[4][7 + i - j] = part[4][7 + i - j] + s;
                part[5][3 - (i >> 1) + j] = part[5][3 - (i >> 1) + j] + s;
                part[6][j] = part[6][j] + s;
                part[7][(i >> 1) + j] = part[7][(i >> 1) + j] + s;
            end
    end
    logic v1, v2, v3;
    logic signed [11:0] part_r [0:7][0:14];
    always_ff @(posedge clk) for (int d = 0; d < 8; d++) for (int k = 0; k < 15; k++) part_r[d][k] <= part[d][k];
    (* use_dsp = "yes" *) logic signed [21:0] sq_r [0:7][0:14];     // |part| <= 1024, so the square fits 22 bits signed
    // only the partial sums the costs use are squared: d = 0, 4 all 15; d = 2, 6 the first 8; odd d the first 11
    always_ff @(posedge clk) for (int d = 0; d < 8; d++) for (int k = 0; k < 15; k++)
        if (d % 4 == 0 || (d % 2 == 0 && k < 8) || (d % 2 == 1 && k < 11)) sq_r[d][k] <= part_r[d][k] * part_r[d][k];
    function automatic logic signed [35:0] sq(input logic signed [21:0] q);
        sq = 36'(q);
    endfunction
    logic signed [35:0] cost [0:7];
    always_comb begin
        logic signed [35:0] s105 [0:7];
        for (int d = 0; d < 8; d++) begin cost[d] = 36'sd0; s105[d] = 36'sd0; end
        for (int i = 0; i < 8; i++) begin
            s105[2] = s105[2] + sq(sq_r[2][i]);
            s105[6] = s105[6] + sq(sq_r[6][i]);
        end
        for (int i = 0; i < 7; i++) begin
            cost[0] = cost[0] + (sq(sq_r[0][i]) + sq(sq_r[0][14 - i])) * 36'(signed'({26'b0, div_table(4'(i + 1))}));
            cost[4] = cost[4] + (sq(sq_r[4][i]) + sq(sq_r[4][14 - i])) * 36'(signed'({26'b0, div_table(4'(i + 1))}));
        end
        s105[0] = sq(sq_r[0][7]);
        s105[4] = sq(sq_r[4][7]);
        for (int o = 0; o < 4; o++) begin
            int d;
            d = 2 * o + 1;
            for (int j = 0; j < 5; j++) s105[d] = s105[d] + sq(sq_r[d][3 + j]);
            for (int j = 0; j < 3; j++) cost[d] = cost[d] + (sq(sq_r[d][j]) + sq(sq_r[d][10 - j])) * 36'(signed'({26'b0, div_table(4'(2 * j + 2))}));
        end
        for (int d = 0; d < 8; d++) cost[d] = cost[d] + s105[d] * 36'sd105;
    end
    logic signed [35:0] cost_r [0:7];
    always_ff @(posedge clk) for (int d = 0; d < 8; d++) cost_r[d] <= cost[d];
    logic [2:0]  best_dir_w;
    logic signed [35:0] best_cost_w;
    logic [31:0] var_w;
    // The best direction is the first d whose cost is greater than every cost before it and than 0, and the variance is
    // its cost less the opposite direction's (d + 4). Found as a tree three compares deep (K60-183, docs/chip-clock.md;
    // as a loop over d it was eight 36-bit compares in series, then a multiplexer for the opposite cost and the
    // subtraction: 3.9 ns in Nangate45, the second longest path of the decoder as a chip):
    //   level 1: each pair of opposite directions (d, d + 4): the greater cost, its direction (d when equal), and the
    //            difference greater - smaller, which is the variance should this pair hold the best direction;
    //   levels 2, 3: the greater of two, the lower direction when equal, the difference carried along;
    //   then the comparison with 0 that the loop started from (no cost above 0: direction 0, variance 0 - cost[4]).
    // The same values as the loop for every input: tools/equiv_rtl.sh cdef_dir <the commit before> proves it.
    function automatic logic take(input logic signed [35:0] ca, input logic [2:0] da, input logic signed [35:0] cb, input logic [2:0] db);
        take = (cb > ca) || (cb == ca && db < da);                  // b instead of a
    endfunction
    always_comb begin
        logic signed [35:0] wc1 [4], wv1 [4], wc2 [2], wv2 [2], wv3;
        logic [2:0] wd1 [4], wd2 [2];
        for (int p = 0; p < 4; p++) begin
            logic hi;
            hi = cost_r[p + 4] > cost_r[p];
            wc1[p] = hi ? cost_r[p + 4] : cost_r[p];
            wd1[p] = hi ? 3'(p + 4) : 3'(p);
            wv1[p] = hi ? cost_r[p + 4] - cost_r[p] : cost_r[p] - cost_r[p + 4];
        end
        for (int q = 0; q < 2; q++) begin
            logic t;
            t = take(wc1[2 * q], wd1[2 * q], wc1[2 * q + 1], wd1[2 * q + 1]);
            wc2[q] = t ? wc1[2 * q + 1] : wc1[2 * q];
            wd2[q] = t ? wd1[2 * q + 1] : wd1[2 * q];
            wv2[q] = t ? wv1[2 * q + 1] : wv1[2 * q];
        end
        begin
            logic t;
            t = take(wc2[0], wd2[0], wc2[1], wd2[1]);
            best_cost_w = t ? wc2[1] : wc2[0];
            best_dir_w  = t ? wd2[1] : wd2[0];
            wv3         = t ? wv2[1] : wv2[0];
        end
        if (!(best_cost_w > 36'sd0)) begin best_cost_w = 36'sd0; best_dir_w = 3'd0; wv3 = 36'sd0 - cost_r[4]; end
        var_w = 32'(wv3 >>> 10);
    end
    always_ff @(posedge clk) begin
        v1 <= v_in && !rst; v2 <= v1 && !rst; v3 <= v2 && !rst; v_out <= v3 && !rst;
        dir <= best_dir_w; var_o <= var_w;
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk)
        if (v_in && !rst)
            for (int k = 0; k < 64; k++)
                if ((px[k * 12 +: 12] >> cs) > 12'd255) $fatal(1, "cdef_dir: sample %0d = %0d over the bit depth (cs %0d)", k, px[k * 12 +: 12], cs);
`endif
endmodule
