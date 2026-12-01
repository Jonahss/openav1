// The on-chip frame memory with ports 16 samples wide (K60-139): four frame_mem_uram_pc memories, one per column
// phase. The aligned group of four samples at x lives in bank x[3:2] at the bank's x = {x[FBX-1:4], x[1:0]}, so the
// four groups of an aligned run of 16 samples are one word in each bank, read or written in the same clock. The
// same picture in the same bits as one frame_mem_uram_pc (words per row and lines unchanged, a quarter in each
// bank); the double-pumped UltraRAM module inside is untouched, and so are its timing and its read / write order.
//
// Ports and timing are frame_mem_uram_pc's (two reads answered two cycles after the request, four write ports, the
// host read). On top of them:
//   r16[k]   read port k asks for the 16 samples of r_x's aligned run: rdata16, with rdata / rdata4 as always
//   w16[p]   write port p writes the aligned run of 16 at w_x: w_data16 with one enable a sample (w_be16); w_be and
//            w_data of that port are ignored
// A port without its flag behaves exactly as before and touches one bank.
// (Until 2026-11-30 every stream through the reconstruction stage was four samples a clock because this port was:
// the residual add took 357.6 M of the stage's clocks on the inter frames of the five 4K clips, docs/recon-whatif.md.)
module frame_mem_uram_w #(
    parameter int FBX = 9,
    parameter int FBY = 9,
    parameter int PW = 12,
    parameter int FRAME_WIN = 0,
    parameter int SB128 = 0
) (
    input  logic                clk,
    input  logic                clk2x,
    input  logic                phase,
    input  logic                sb128,
    input  logic [1:0]          re,
    input  logic [1:0]          r16,
    input  logic [3:0]          r_plane,
    input  logic [2*FBX-1:0]    r_x,
    input  logic [2*FBY-1:0]    r_y,
    output logic [2*PW-1:0]     rdata,
    output logic [2*4*PW-1:0]   rdata4,
    output logic [2*16*PW-1:0]  rdata16,
    input  logic [3:0]          we,
    input  logic [3:0]          w16,
    input  logic [15:0]         w_be,
    input  logic [4*16-1:0]     w_be16,
    input  logic [7:0]          w_plane,
    input  logic [4*FBX-1:0]    w_x,
    input  logic [4*FBY-1:0]    w_y,
    input  logic [4*4*PW-1:0]   w_data,
    input  logic [4*16*PW-1:0]  w_data16,
    input  logic [1:0]          h_plane,
    input  logic [FBX-1:0]      h_x,
    input  logic [FBY-1:0]      h_y,
    output logic [PW-1:0]       h_rdata,
    output logic [4*PW-1:0]     h_rdata4,
    output logic                h_ok
);
    localparam int BX = FBX - 2;                             // a bank's x bits
    function automatic logic [BX-1:0] bx(input logic [FBX-1:0] x);
        bx = {x[FBX-1:4], x[1:0]};
    endfunction

    logic [2*PW-1:0]   b_rdata [4];
    logic [2*4*PW-1:0] b_rdata4 [4];
    logic [PW-1:0]     b_h_rdata [4];
    logic [4*PW-1:0]   b_h_rdata4 [4];
    logic              b_h_ok [4];
    for (genvar b = 0; b < 4; b++) begin : g_bank
        logic [1:0]        b_re;
        logic [2*BX-1:0]   b_rx;
        logic [3:0]        b_we;
        logic [15:0]       b_be;
        logic [4*BX-1:0]   b_wx;
        logic [4*4*PW-1:0] b_wd;
        always_comb begin
            for (int k = 0; k < 2; k++) begin
                logic [FBX-1:0] x;
                x = r_x[k*FBX +: FBX];
                b_re[k] = re[k] && (r16[k] || x[3:2] == 2'(b));
                b_rx[k*BX +: BX] = bx(x);
            end
            for (int p = 0; p < 4; p++) begin
                logic [FBX-1:0] x;
                x = w_x[p*FBX +: FBX];
                b_wx[p*BX +: BX] = bx(x);
                if (w16[p]) begin
                    b_be[p*4 +: 4]       = w_be16[p*16 + b*4 +: 4];
                    b_we[p]              = we[p] && (w_be16[p*16 + b*4 +: 4] != 4'd0);
                    b_wd[p*4*PW +: 4*PW] = w_data16[(p*16 + b*4)*PW +: 4*PW];
                end else begin
                    b_be[p*4 +: 4]       = w_be[p*4 +: 4];
                    b_we[p]              = we[p] && (x[3:2] == 2'(b));
                    b_wd[p*4*PW +: 4*PW] = w_data[p*4*PW +: 4*PW];
                end
            end
        end
        frame_mem_uram_pc #(.FBX(BX), .FBY(FBY), .PW(PW), .FRAME_WIN(FRAME_WIN), .SB128(SB128)) u_m (.clk, .clk2x, .phase, .sb128,
            .re(b_re), .r_plane, .r_x(b_rx), .r_y, .rdata(b_rdata[b]), .rdata4(b_rdata4[b]),
            .we(b_we), .w_be(b_be), .w_plane, .w_x(b_wx), .w_y, .w_data(b_wd),
            .h_plane, .h_x(bx(h_x)), .h_y, .h_rdata(b_h_rdata[b]), .h_rdata4(b_h_rdata4[b]), .h_ok(b_h_ok[b]));
    end

    // the data comes two cycles after the request, from the bank of the request's column phase
    logic [1:0] r_b1 [2], r_b2 [2], h_b1, h_b2;
    always_ff @(posedge clk) begin
        for (int k = 0; k < 2; k++) begin r_b1[k] <= r_x[k*FBX + 2 +: 2]; r_b2[k] <= r_b1[k]; end
        h_b1 <= h_x[3:2]; h_b2 <= h_b1;
    end
    always_comb begin
        for (int k = 0; k < 2; k++) begin
            rdata[k*PW +: PW]      = b_rdata[r_b2[k]][k*PW +: PW];
            rdata4[k*4*PW +: 4*PW] = b_rdata4[r_b2[k]][k*4*PW +: 4*PW];
            for (int b = 0; b < 4; b++) rdata16[(k*16 + b*4)*PW +: 4*PW] = b_rdata4[b][k*4*PW +: 4*PW];
        end
        h_rdata  = b_h_rdata[h_b2];
        h_rdata4 = b_h_rdata4[h_b2];
    end
    // the host read is served when read-port 1 is idle, as in one memory (a bank whose read-port 1 is idle because the
    // read went to another bank serves it too, which is not promised)
    logic h_ok1;
    always_ff @(posedge clk) begin h_ok1 <= !re[1]; h_ok <= h_ok1; end
endmodule
