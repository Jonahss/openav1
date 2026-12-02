// Frame buffer model: three planes of (1 << FBY) x (1 << FBX) PW-bit pixels with NRD independent read ports
// and NWR independent write ports, so that pipelined stages (reconstruction, deblocking, CDEF, super-resolution,
// loop restoration) access the picture concurrently; plus a host read port for the testbench.
//   read port i:  re[i] with (r_plane, r_x, r_y) -> rdata[i] (the sample at x) and rdata4[i] (the aligned group
//                 of 4 samples containing x: lane l = sample at {x[FBX-1:2], l}), registered twice, 2-cycle latency (as the UltraRAM version since 2026-10-31)
//   write port i: we[i] with w_be[i] lane enables writes lane l of w_data[i] to {w_x[FBX-1:2], l}; a single-sample
//                 write is one enabled lane (the frame_mem_w1 helper below builds be/data from x and a sample)
// Ports 16 samples wide (K60-139), as frame_mem_uram_w has them: read port i with r16[i] also answers rdata16[i],
// the 16 samples of r_x's aligned run (lane l = sample at {x[FBX-1:4], l}); write port i with w16[i] writes the
// aligned run of 16 at w_x from w_data16[i] with one enable a sample (w_be16[i]) and ignores its w_be / w_data.
// The three inputs default to 0: an instance that does not name them is the memory it always was.
// Ports are packed vectors (port i at [i*W +: W]). Two write ports never target the same sample in one cycle
// by construction of the stage schedule (rows in flight are disjoint).
// A real design puts this in DRAM behind a cache with the picture banked by x mod 4; this module is the
// sim/FPGA-BRAM stand-in.
module frame_mem #(
    parameter int FBX = 9,
    parameter int FBY = 9,
    parameter int PW = 12,
    parameter int NRD = 1,
    parameter int NWR = 1
) (
    input  logic                clk,
    // read ports
    input  logic [NRD-1:0]      re,
    input  logic [NRD*2-1:0]    r_plane,
    input  logic [NRD*FBX-1:0]  r_x,
    input  logic [NRD*FBY-1:0]  r_y,
    output logic [NRD*PW-1:0]   rdata,
    output logic [NRD*4*PW-1:0] rdata4,
    input  logic [NRD-1:0]      r16 = '0,
    output logic [NRD*16*PW-1:0] rdata16,
    // write ports
    input  logic [NWR-1:0]      we,
    input  logic [NWR*4-1:0]    w_be,
    input  logic [NWR*2-1:0]    w_plane,
    input  logic [NWR*FBX-1:0]  w_x,
    input  logic [NWR*FBY-1:0]  w_y,
    input  logic [NWR*4*PW-1:0] w_data,
    input  logic [NWR-1:0]      w16 = '0,
    input  logic [NWR*16-1:0]   w_be16 = '0,
    input  logic [NWR*16*PW-1:0] w_data16 = '0,
    // host read port
    input  logic [1:0]          h_plane,
    input  logic [FBX-1:0]      h_x,
    input  logic [FBY-1:0]      h_y,
    output logic [PW-1:0]       h_rdata,
    output logic [4*PW-1:0]     h_rdata4,        // the four samples of h_x's aligned group (x & ~3 .. +3), lane 0 lowest
    output logic                h_ok             // always: the host port is independent here
);
    assign h_ok = 1'b1;
    localparam int N = 1 << (FBX + FBY);
    logic [PW-1:0] mem0 [0:N-1];
    logic [PW-1:0] mem1 [0:N-1];
    logic [PW-1:0] mem2 [0:N-1];
    logic [NRD-1:0]      r1_v;                                  // first stage: the read of the cycle before
    logic [NRD*PW-1:0]   rdata_1;
    logic [NRD*4*PW-1:0] rdata4_1;
    logic [NRD-1:0]      r1_16;
    logic [NRD*16*PW-1:0] rdata16_1;
    logic [PW-1:0]       h_rdata_1;
    logic [4*PW-1:0]     h_rdata4_1;
    always_ff @(posedge clk) begin                            // second stage: the two-cycle latency
        for (int i = 0; i < NRD; i++) begin
            r1_v[i] <= re[i]; r1_16[i] <= re[i] && r16[i];
            if (r1_v[i]) begin rdata[i*PW +: PW] <= rdata_1[i*PW +: PW]; rdata4[i*4*PW +: 4*PW] <= rdata4_1[i*4*PW +: 4*PW]; end
            if (r1_16[i]) rdata16[i*16*PW +: 16*PW] <= rdata16_1[i*16*PW +: 16*PW];
        end
        h_rdata <= h_rdata_1; h_rdata4 <= h_rdata4_1;
    end

    always_ff @(posedge clk) begin
        for (int i = 0; i < NWR; i++) begin
            if (we[i] && w16[i]) begin
                for (int l = 0; l < 16; l++) begin
                    if (w_be16[i*16 + l]) begin
                        logic [FBX+FBY-1:0] a;
                        a = {w_y[i*FBY +: FBY], w_x[i*FBX + 4 +: FBX-4], 4'(l)};
                        case (w_plane[i*2 +: 2])
                            2'd0: mem0[a] <= w_data16[(i*16 + l)*PW +: PW];
                            2'd1: mem1[a] <= w_data16[(i*16 + l)*PW +: PW];
                            default: mem2[a] <= w_data16[(i*16 + l)*PW +: PW];
                        endcase
                    end
                end
            end else if (we[i]) begin
                for (int l = 0; l < 4; l++) begin
                    if (w_be[i*4 + l]) begin
                        logic [FBX+FBY-1:0] a;
                        a = {w_y[i*FBY +: FBY], w_x[i*FBX + 2 +: FBX-2], 2'(l)};
                        case (w_plane[i*2 +: 2])
                            2'd0: mem0[a] <= w_data[(i*4 + l)*PW +: PW];
                            2'd1: mem1[a] <= w_data[(i*4 + l)*PW +: PW];
                            default: mem2[a] <= w_data[(i*4 + l)*PW +: PW];
                        endcase
                    end
                end
            end
        end
        for (int i = 0; i < NRD; i++) begin
            if (re[i]) begin
                logic [FBX+FBY-1:0] a;
                a = {r_y[i*FBY +: FBY], r_x[i*FBX +: FBX]};
                case (r_plane[i*2 +: 2])
                    2'd0: rdata_1[i*PW +: PW] <= mem0[a];
                    2'd1: rdata_1[i*PW +: PW] <= mem1[a];
                    default: rdata_1[i*PW +: PW] <= mem2[a];
                endcase
                for (int l = 0; l < 4; l++) begin
                    logic [FBX+FBY-1:0] g;
                    g = {r_y[i*FBY +: FBY], r_x[i*FBX + 2 +: FBX-2], 2'(l)};
                    case (r_plane[i*2 +: 2])
                        2'd0: rdata4_1[(i*4 + l)*PW +: PW] <= mem0[g];
                        2'd1: rdata4_1[(i*4 + l)*PW +: PW] <= mem1[g];
                        default: rdata4_1[(i*4 + l)*PW +: PW] <= mem2[g];
                    endcase
                end
            end
        end
        for (int i = 0; i < NRD; i++) begin
            if (re[i] && r16[i]) begin
                for (int l = 0; l < 16; l++) begin
                    logic [FBX+FBY-1:0] g;
                    g = {r_y[i*FBY +: FBY], r_x[i*FBX + 4 +: FBX-4], 4'(l)};
                    case (r_plane[i*2 +: 2])
                        2'd0: rdata16_1[(i*16 + l)*PW +: PW] <= mem0[g];
                        2'd1: rdata16_1[(i*16 + l)*PW +: PW] <= mem1[g];
                        default: rdata16_1[(i*16 + l)*PW +: PW] <= mem2[g];
                    endcase
                end
            end
        end
        case (h_plane)
            2'd0: h_rdata_1 <= mem0[{h_y, h_x}];
            2'd1: h_rdata_1 <= mem1[{h_y, h_x}];
            default: h_rdata_1 <= mem2[{h_y, h_x}];
        endcase
        for (int l = 0; l < 4; l++) begin
            logic [FBX+FBY-1:0] hg;
            hg = {h_y, h_x[FBX-1:2], 2'(l)};
            case (h_plane)
                2'd0: h_rdata4_1[l*PW +: PW] <= mem0[hg];
                2'd1: h_rdata4_1[l*PW +: PW] <= mem1[hg];
                default: h_rdata4_1[l*PW +: PW] <= mem2[hg];
            endcase
        end
    end
endmodule
