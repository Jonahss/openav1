// Motion information of the frame being decoded, per 4x4 luma unit (spec IsInters / RefFrames / Mvs / MiSizes
// as the MV stack needs them): written per block by the syntax stage as soon as the block's mode info is
// complete (area fill, `busy` while in flight), read one position per cycle by mv_stack: the read is registered
// twice, rd_ent / rd_written answer TWO cycles after rd_row / rd_col (2026-10-26: the second register is the
// UltraRAM's output register; with one, the cascaded URAM read ran straight into the stack's candidate compare,
// 23 logic levels and -0.45 ns at 100 MHz routed). mv_stack's issue / wait / process steps already span two
// cycles; blk_syntax's own reads have a second wait state.
// A 64-row bitmap of "written" bits (per 4x4 column) says whether a position has been written in this
// frame; the tile decoder clears the bitmap rows of a superblock row when it starts one (the MV stack looks
// at most one superblock row up), so no state depends on memory initialisation.
module mv_mem
  import syn_pkg::*;
#(
    parameter int ML2R = 9,
    parameter int ML2C = 10
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        we,
    input  logic [MIW-1:0] w_r, w_c,
    input  logic [5:0]  w_bw4, w_bh4,
    input  mv_ent_t     w_data,
    output logic        busy,
    input  logic        clr,                  // clear the written bits of rows clr_row .. clr_row + clr_n - 1
    input  logic [MIW-1:0] clr_row,
    input  logic [5:0]  clr_n,
    input  logic [MIW-1:0] rd_row, rd_col,
    output mv_ent_t     rd_ent,
    output logic        rd_written
);
    localparam int N = 1 << (ML2R + ML2C);
    localparam int WC = 1 << ML2C;
    // The entry store is written in the canonical RAM shape synthesis recognises (Vivado: one always_ff holding
    // only the write and the registered read of a flat vector array, addresses and data as plain signals, the
    // struct cast on outside). Anything fancier and the 2^(ML2R+ML2C) x $bits(mv_ent_t) array becomes flops.
    localparam int EW = $bits(mv_ent_t);
    (* ram_style = "ultra" *) logic [EW-1:0] mem [0:N-1];       // 2^14 x 85 in the 1080p window build (32-row ring): 8 UltraRAMs
    logic           m_we;
    logic [ML2R+ML2C-1:0] m_waddr, m_raddr;
    logic [EW-1:0]  m_wdata, m_rdata;
    logic [EW-1:0]  m_rdata2;                              // the URAM output register
    logic           rd_written1;
    always_ff @(posedge clk) begin
        if (m_we) mem[m_waddr] <= m_wdata;
        m_rdata <= mem[m_raddr];
    end
    always_ff @(posedge clk) begin
        m_rdata2 <= m_rdata;
        rd_written <= rd_written1;
    end
    assign rd_ent = mv_ent_t'(m_rdata2);
    // "written" bitmap: 64 row words of WC bits (one write port: a row clear writes zeros, a bit set writes the row
    // word with the bit merged in, so both land in the same cycle the flop version did). As flops it grew with the
    // frame width: 16k at 1024 wide, 32k at 1080p.
    // Two copies with registered reads (sram_1r1w, K60-184; until then one distributed RAM read without a register
    // twice, which a chip builds as 65,536 flip-flops), written alike:
    //   u_wl  the lookup: the row word of rd_row, rd_col registered beside it, the bit picked behind the memory.
    //         rd_written1 is what the register behind the unregistered read held, in the same clock. A lookup of
    //         the row being written in that clock takes the OLD word, as before (COLLIDE = 1).
    //   u_wm  the fill's own row word. The row the fill stores into next clock is known now (wm_ra), so its word
    //         is read a clock ahead; that read cannot see the word written in the clock between, which wm_pd
    //         brings round when it went to the same row (the fill's bit of the clock before, or a clear of the
    //         row). Whenever u_wm reads and writes one row in a clock the bypass replaces what it read, so this
    //         copy does not need the old word then (COLLIDE = 1 only switches the simulation check off).
    logic          wb_we;
    logic [5:0]    wb_addr;
    logic [WC-1:0] wb_data, wb_cur;
    logic [WC-1:0] wl_q, wm_q, wm_pd;  // the two copies' read words; the word written in the clock before
    logic [5:0]    wm_ra, wm_pa;
    logic          wm_pv;
    logic [ML2C-1:0] rd_col_q;
    logic [MIW-1:0] w_rr, w_cc;        // position the area-fill writer stores this cycle
    logic        c_busy, w_busy;
    logic [MIW-1:0] c_row;
    logic [5:0]  c_n;
    assign busy = c_busy || w_busy;
    always_ff @(posedge clk) begin
        if (rst) c_busy <= 1'b0;
        else if (!c_busy) begin
            if (clr) begin c_busy <= 1'b1; c_row <= clr_row; c_n <= clr_n; end
        end else begin
            c_row <= c_row + MIW'(1);
            if (c_n == 6'd1) c_busy <= 1'b0;
            c_n <= c_n - 6'd1;
        end
    end
    function automatic logic [ML2R+ML2C-1:0] idx(input logic [MIW-1:0] row, input logic [MIW-1:0] col);
        idx = {ML2R'(row), ML2C'(col)};
    endfunction
    logic [5:0]  wi, wj;
    logic [MIW-1:0] b_r, b_c;
    logic [5:0]  b_w, b_h;
    mv_ent_t     b_d;
    always_ff @(posedge clk) begin
        if (rst) w_busy <= 1'b0;
        else if (!w_busy) begin
            if (we) begin
                w_busy <= 1'b1; b_r <= w_r; b_c <= w_c; b_w <= w_bw4; b_h <= w_bh4; b_d <= w_data; wi <= 6'd0; wj <= 6'd0;
            end
        end else if (!c_busy) begin             // the fill pauses while the clear engine holds the bitmap's write port
            if (wj + 6'd1 < b_w) wj <= wj + 6'd1;
            else begin
                wj <= 6'd0;
                if (wi + 6'd1 < b_h) wi <= wi + 6'd1;
                else w_busy <= 1'b0;
            end
        end
        rd_col_q <= rd_col[ML2C-1:0];
    end
    assign rd_written1 = wl_q[rd_col_q];             // the lookup word's bit (+ the output stage above)
    // the area-fill writer stores one entry per cycle while busy (the FSM above steps wi/wj over the block)
    assign w_rr = b_r + MIW'(wi); assign w_cc = b_c + MIW'(wj);
    assign m_we = w_busy && !c_busy && !rst;
    assign m_waddr = idx(w_rr, w_cc);
    // The clear engine zeroes a row, the area-fill sets a bit. The bitmap has one write port, so the fill pauses
    // while a clear runs: a clear starting during a fill took the port and the fill's bits for those cycles were
    // lost (2026-10-11, tall Argon streams: the clear and the fill do overlap, busy covers both).
    // the row the fill stores into in the next clock: the new block's first row; the next row after a row's last
    // bit; the same row otherwise (also while a clear holds the port: the fill stands still)
    always_comb begin
        if (!w_busy) wm_ra = w_r[5:0];
        else if (!c_busy && !(wj + 6'd1 < b_w)) wm_ra = b_r[5:0] + wi + 6'd1;
        else wm_ra = w_rr[5:0];
    end
    sram_1r1w #(.DW(WC), .AW(6), .COLLIDE(1'b1)) u_wl (.clk, .we(wb_we), .wa(wb_addr), .wd(wb_data), .re(1'b1), .ra(rd_row[5:0]), .rd(wl_q));
    sram_1r1w #(.DW(WC), .AW(6), .COLLIDE(1'b1)) u_wm (.clk, .we(wb_we), .wa(wb_addr), .wd(wb_data), .re(1'b1), .ra(wm_ra), .rd(wm_q));
    always_ff @(posedge clk) begin
        wm_pv <= wb_we; wm_pa <= wb_addr;
        if (wb_we) wm_pd <= wb_data;
    end
    always_comb begin
        wb_cur  = (wm_pv && wm_pa == w_rr[5:0]) ? wm_pd : wm_q;
        wb_we   = !rst && (c_busy || w_busy);
        wb_addr = c_busy ? c_row[5:0] : w_rr[5:0];
        wb_data = c_busy ? '0 : (wb_cur | (WC'(1) << w_cc[ML2C-1:0]));
    end
    assign m_wdata = b_d;
    assign m_raddr = idx(rd_row, rd_col);
endmodule
