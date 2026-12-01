// Row store of the streaming filter chain (docs/filter-chain.md): the pre-filter samples of the superblock rows being
// reconstructed, organised so that the chain reads a whole 4x4 block in a clock. It is a mirror: every write of the
// reconstruction stage to the frame memory (frame_mem_w's output: an aligned group of four samples with lane
// enables) is repeated here, as edge_line repeats the last lines. The frame memory stays what reconstruction reads.
// Per plane four memories, one per line of a block (y mod 4), each addressed by {4x4 row, 4x4 column}: a group write
// goes to one of them, a block read takes the same address from all four.
// The 4x4 rows are a ring: a plane keeps its last 1 << RBY (luma) or 1 << RBC (chroma) block rows. A row must be read
// by the chain before reconstruction comes round to its place again (the decoder's sequencer holds reconstruction
// back as it does for the frame memory's ring).
// Read: block (row0 of the band + bk_row, bk_col) of plane p, 192 bits the clock after bk_re, held until the next
// read; sample (line l, column c) at bits (4 l + c) * 12, as lf_feed takes it.
// Words are 72 bits: a sample in the low 12 bits of an 18-bit lane (two 9-bit bytes), so that the lane enables are
// byte-write enables of block RAM.
// The write port goes through a register (a write lands in the memory one clock later than frame_mem_w issues it):
// its sources are the reconstruction stage's write logic and its sinks block RAM pins all over the store, a net that
// was the longest of the decoder in the routed 100 MHz image (2026-11-17: 9.4 ns of route in a 10 ns path). The chain
// reads a band only after the band's reconstruction is over, so the clock goes unseen.
// Since K60-139 a reconstruction write may be an aligned run of 16 samples (we16): a line's memories are four by
// column phase x[3:2] (address {4x4 row, 4x4 column quad}), as the frame memory's banks are, so the run's four
// groups go to one word of each. Until then they were two by x[2]; the block RAM count is the same.
module fc_rstore
  import syn_pkg::*;
#(
    parameter int FBX = 11,                  // log2 of the frame memory's sample columns / lines
    parameter int FBY = 11,
    parameter int CW = 10,                   // log2 of the most 4x4 columns of a plane (>= FBX - 2)
    parameter int CWC = CW,                  // the same for a chroma plane's memories (CW - 1 when chroma is always subsampled)
    parameter int RBY = 6,                   // log2 of the 4x4 rows kept: luma, chroma
    parameter int RBC = 5
) (
    input  logic                clk,
    input  logic                ssy,         // chroma is vertically subsampled (the band's first chroma row is row0 >> 1)
    // the reconstruction stage's writes (frame_mem_w's output)
    input  logic                we,
    input  logic [3:0]          be,
    input  logic [1:0]          wplane,
    input  logic [FBX-1:0]      wx,
    input  logic [FBY-1:0]      wy,
    input  logic [47:0]         wdata,
    // its second 4-wide write of a cycle (the next group of the row, all four lanes)
    input  logic                we_b,
    input  logic [1:0]          wplane_b,
    input  logic [FBX-1:0]      wx_b,
    input  logic [FBY-1:0]      wy_b,
    input  logic [47:0]         wdata_b,
    // the chroma lane's two 4-wide writes (K60-105; a chroma plane, neighbouring groups of one line; never in a cycle
    // in which the writes above are to a chroma plane)
    input  logic                we_c,
    input  logic [3:0]          be_c,
    input  logic [1:0]          wplane_c,
    input  logic [FBX-1:0]      wx_c,
    input  logic [FBY-1:0]      wy_c,
    input  logic [47:0]         wdata_c,
    input  logic                we_d,
    input  logic [FBX-1:0]      wx_d,
    input  logic [47:0]         wdata_d,
    // a write of the aligned run of 16 samples at wx16, one enable a sample (never in a cycle with a write above to
    // the same plane)
    input  logic                we16 = 1'b0,
    input  logic [15:0]         be16 = '0,
    input  logic [1:0]          wplane16 = '0,
    input  logic [FBX-1:0]      wx16 = '0,
    input  logic [FBY-1:0]      wy16 = '0,
    input  logic [16*12-1:0]    wdata16 = '0,
    // the chain's reads, per plane
    input  logic [MIW-1:0]      row0,        // the band's first 4x4 luma row
    input  logic [2:0]          bk_re,
    input  logic [2:0][5:0]     bk_row,
    input  logic [2:0][CW-1:0]  bk_col,
    output logic [2:0][191:0]   bk_data
);
    logic            we_r, we_b_r;
    logic [3:0]      be_r;
    logic [1:0]      wplane_r, wplane_b_r;
    logic [FBX-1:0]  wx_r, wx_b_r;
    logic [FBY-1:0]  wy_r, wy_b_r;
    logic [71:0]     wd72, wd72_b;
    logic            we_c_r, we_d_r;
    logic [3:0]      be_c_r;
    logic [1:0]      wplane_c_r;
    logic [FBX-1:0]  wx_c_r, wx_d_r;
    logic [FBY-1:0]  wy_c_r;
    logic [71:0]     wd72_c, wd72_d;
    always_ff @(posedge clk) begin
        we_c_r <= we_c; be_c_r <= be_c; wplane_c_r <= wplane_c; wx_c_r <= wx_c; wy_c_r <= wy_c; we_d_r <= we_d; wx_d_r <= wx_d;
        wd72_c <= '0; wd72_d <= '0;
        for (int i = 0; i < 4; i++) begin wd72_c[18 * i +: 12] <= wdata_c[12 * i +: 12]; wd72_d[18 * i +: 12] <= wdata_d[12 * i +: 12]; end
    end
    always_ff @(posedge clk) begin
        we_r <= we; be_r <= be; wplane_r <= wplane; wx_r <= wx; wy_r <= wy;
        we_b_r <= we_b; wplane_b_r <= wplane_b; wx_b_r <= wx_b; wy_b_r <= wy_b;
        wd72 <= '0; wd72_b <= '0;
        for (int i = 0; i < 4; i++) begin wd72[18 * i +: 12] <= wdata[12 * i +: 12]; wd72_b[18 * i +: 12] <= wdata_b[12 * i +: 12]; end
    end
    logic            we16_r;
    logic [15:0]     be16_r;
    logic [1:0]      wplane16_r;
    logic [FBX-1:0]  wx16_r;
    logic [FBY-1:0]  wy16_r;
    logic [71:0]     wd72_w [4];
    always_ff @(posedge clk) begin
        we16_r <= we16; be16_r <= be16; wplane16_r <= wplane16; wx16_r <= wx16; wy16_r <= wy16;
        for (int g = 0; g < 4; g++) begin
            wd72_w[g] <= '0;
            for (int i = 0; i < 4; i++) wd72_w[g][18 * i +: 12] <= wdata16[12 * (4 * g + i) +: 12];
        end
    end
    generate for (genvar p = 0; p < 3; p++) begin : g_p
        localparam int RB = (p == 0) ? RBY : RBC;
        localparam int CWP = (p == 0) ? CW : CWC;
        localparam int AW = RB + CWP - 2;                    // {4x4 row, 4x4 column quad}
        logic [AW-1:0]  wa_a, wa_b, wa_c, wa_d, wa_w, ra;
        logic [MIW-1:0] rrow;
        logic [1:0]     rpar_q;                              // column phase of the block last read
        always_comb begin
            wa_a = {RB'(wy_r >> 2), (CWP-2)'(wx_r >> 4)};
            wa_b = {RB'(wy_b_r >> 2), (CWP-2)'(wx_b_r >> 4)};
            wa_c = {RB'(wy_c_r >> 2), (CWP-2)'(wx_c_r >> 4)};
            wa_d = {RB'(wy_c_r >> 2), (CWP-2)'(wx_d_r >> 4)};
            wa_w = {RB'(wy16_r >> 2), (CWP-2)'(wx16_r >> 4)};
            rrow = ((p != 0 && ssy) ? (row0 >> 1) : row0) + MIW'(bk_row[p]);
            ra = {RB'(rrow), (CWP-2)'(bk_col[p] >> 2)};
        end
        always_ff @(posedge clk) if (bk_re[p]) rpar_q <= bk_col[p][1:0];
        for (genvar l = 0; l < 4; l++) begin : g_l
            logic [71:0] q [0:3];
            // one memory per column phase: the two 4-wide writes of a cycle are neighbouring groups of one line, so each
            // memory sees at most one of them (2026-11-23, K60-92), and a 16-wide write puts one group in each
            for (genvar c = 0; c < 4; c++) begin : g_c
                (* ram_style = "block" *) logic [71:0] mem [1 << AW];
                logic hit_a, hit_b, hit_c, hit_d, hit_w;
                logic [AW-1:0] wa;
                logic [71:0] wd;
                logic [3:0]  wbe;
                always_comb begin
                    hit_a = we_r && wplane_r == 2'(p) && wy_r[1:0] == 2'(l) && wx_r[3:2] == 2'(c);
                    hit_b = we_b_r && wplane_b_r == 2'(p) && wy_b_r[1:0] == 2'(l) && wx_b_r[3:2] == 2'(c);
                    hit_c = (p != 0) && we_c_r && wplane_c_r == 2'(p) && wy_c_r[1:0] == 2'(l) && wx_c_r[3:2] == 2'(c);
                    hit_d = (p != 0) && we_d_r && wplane_c_r == 2'(p) && wy_c_r[1:0] == 2'(l) && wx_d_r[3:2] == 2'(c);
                    hit_w = we16_r && wplane16_r == 2'(p) && wy16_r[1:0] == 2'(l);
                    wa  = hit_w ? wa_w : hit_a ? wa_a : hit_b ? wa_b : hit_c ? wa_c : wa_d;
                    wd  = hit_w ? wd72_w[c] : hit_a ? wd72 : hit_b ? wd72_b : hit_c ? wd72_c : wd72_d;
                    wbe = hit_w ? be16_r[4 * c +: 4] : hit_a ? be_r : hit_b ? 4'hF : hit_c ? be_c_r : {4{hit_d}};
                end
                always_ff @(posedge clk) begin
                    for (int b = 0; b < 8; b++)
                        if (wbe[b / 2]) mem[wa][9 * b +: 9] <= wd[9 * b +: 9];
                    if (bk_re[p]) q[c] <= mem[ra];
                end
`ifndef SYNTHESIS
                always_ff @(posedge clk) begin
                    if (32'(hit_a) + 32'(hit_b) + 32'(hit_c) + 32'(hit_d) + 32'(hit_w) > 1) $fatal(1, "fc_rstore: plane %0d line %0d: two writes of a cycle in column phase %0d", p, l, c);
                    // the write register is unseen only if no read asks for a word whose write is still in it
                    if (bk_re[p] && (hit_a || hit_b || hit_c || hit_d || hit_w) && bk_col[p][1:0] == 2'(c) && ra == wa)
                        $fatal(1, "fc_rstore: plane %0d line %0d read of a word still in the write register", p, l);
                end
`endif
            end
            for (genvar i = 0; i < 4; i++) begin : g_i
                assign bk_data[p][(4 * l + i) * 12 +: 12] = q[rpar_q][18 * i +: 12];
            end
        end
    end endgenerate
endmodule
