// rf_ddr_bridge (K60-108): reference fetch's read port taken to the DDR4 controller past the smartconnect.
//
// Why: the smartconnect's slave-side converter takes one read address every 4 decoder clocks whatever is declared on
// the port (measured on the memory twin and on the card, 2026-11-27: 2,000 two-beat reads = 8,040 clocks at any stride;
// narrow-burst support off, 32 reads outstanding, burst length 16: no change; its source is encrypted). Reference
// fetch issues one short burst per patch row, 530,145 a 4K frame, and waited 1.51 M of a frame's 2.71 M clocks there.
// The controller itself takes such reads 4 to 13 times faster (7 to 33 ns each, depending on the stride).
//
// What: sits between the smartconnect's master port and the controller's AXI slave port, in the controller's clock
// (uclk). Read addresses come from two sources: the smartconnect (XDMA and the
// decoder's 64-bit master, ID 0) and reference fetch (ID 1), whose addresses cross from the decoder clock (dclk) in
// an asynchronous FIFO. The controller answers in the order it took the addresses and returns the ID with every
// beat: beats with ID 1 go into an asynchronous data FIFO back to dclk, the others to the smartconnect.
//
// The data FIFO can never overflow: a reference-fetch address is issued only when the FIFO has room for all its
// beats on top of the beats already issued and not yet arrived (`owed`), counted with the FIFO's own write-side
// fill, which errs high. So the controller is never held by reference fetch (rready = 1 for its beats) and a slow
// decoder cannot block the smartconnect's reads behind its own.
//
// Reference fetch must accept every beat it is offered within a bounded time (it does: rready = 1). Bursts are
// INCR, 64 bytes a beat, at most 16 beats (ref_fetch's rule); MAXB is the bound the credit uses.
//
// Writes (K60-142, 2026-12-01) come from two sources as well: the smartconnect (XDMA and the decoder's 64-bit master:
// frame state, ID 0) and the decoder's picture flush (ID 1), 64-byte beats in INCR bursts of at most 64. A flush
// burst crosses whole: its beats go into an asynchronous data FIFO as they come, and its address enters the address
// FIFO only with its last beat, so a burst that has started towards the controller is never waiting for the
// decoder. One burst at a time goes to the controller (address, then all its beats, through one register stage);
// the source that did not go last wins a tie. The controller returns the ID with the response: ID 1 goes back to
// the decoder clock in a small FIFO that cannot fill (the flush has at most 8 bursts unanswered, the FIFO holds 16).
// A smartconnect burst that stalls in the middle holds the flush for that long, as it did inside the smartconnect.
//
// RCH2 = 1 (K60-162): reference fetch has two read ports (s_rf_* = channel 0, recon_top's own fetch; s_rf1_* = channel
// 1, the chroma lane's), each with its own address FIFO (dclk -> uclk), data FIFO (uclk -> dclk, 128 beats) and credit,
// so each channel can hand the decoder a beat in every decoder clock (one channel is at that ceiling on the busiest
// frames; docs/reference-prefetch.md section 10). In the controller clock three sources take turns for the address
// register (channel 0, channel 1, the smartconnect; the one after the last winner first). Both channels use AXI ID 1:
// the controller answers one ID in order, so a FIFO of owners (one bit a burst, in the order the addresses went) says
// which channel the beats at its head belong to; the controller's ID width stays 1 (no change to its IP). The write
// path and the smartconnect side are the same. RCH2 = 0 (the default) is the bridge as it was: s_rf1_* idle.
`timescale 1ps/1ps
module rf_ddr_bridge #(
    parameter int AW    = 34,
    parameter int LGD   = 7,                     // log2 of the data FIFO's depth in beats (128)
    parameter int LGA   = 4,                     // log2 of the address FIFOs' depth (16)
    parameter int LGW   = 7,                     // log2 of the flush's data FIFO depth in beats (128: two bursts of 64)
    parameter int RCH2  = 0                      // 1: a second reference read channel, s_rf1_* (K60-162); 0: as before
) (
    // ---- decoder clock: reference fetch's read master
    input  wire             dclk,
    input  wire [AW-1:0]    s_rf_araddr,
    input  wire [7:0]       s_rf_arlen,
    input  wire             s_rf_arvalid,
    output wire             s_rf_arready,
    output wire [511:0]     s_rf_rdata,
    output wire [1:0]       s_rf_rresp,
    output wire             s_rf_rlast,
    output wire             s_rf_rvalid,
    input  wire             s_rf_rready,
    // ---- decoder clock: the second reference read channel (RCH2 = 1; with 0 never ready, never valid)
    input  wire [AW-1:0]    s_rf1_araddr,
    input  wire [7:0]       s_rf1_arlen,
    input  wire             s_rf1_arvalid,
    output wire             s_rf1_arready,
    output wire [511:0]     s_rf1_rdata,
    output wire [1:0]       s_rf1_rresp,
    output wire             s_rf1_rlast,
    output wire             s_rf1_rvalid,
    input  wire             s_rf1_rready,
    // ---- decoder clock: the picture flush's write master (INCR, 64 bytes a beat, at most 64 beats)
    input  wire [AW-1:0]    s_rf_awaddr,
    input  wire [7:0]       s_rf_awlen,
    input  wire             s_rf_awvalid,
    output wire             s_rf_awready,
    input  wire [511:0]     s_rf_wdata,
    input  wire [63:0]      s_rf_wstrb,
    input  wire             s_rf_wlast,
    input  wire             s_rf_wvalid,
    output wire             s_rf_wready,
    output wire [1:0]       s_rf_bresp,
    output wire             s_rf_bvalid,
    input  wire             s_rf_bready,
    // ---- controller clock
    input  wire             uclk,
    input  wire             urst,                // synchronous to uclk, active high (the controller's ui_clk_sync_rst)
    // the smartconnect's master port
    input  wire [AW-1:0]    s_sc_awaddr,
    input  wire [7:0]       s_sc_awlen,
    input  wire [2:0]       s_sc_awsize,
    input  wire [1:0]       s_sc_awburst,
    input  wire [3:0]       s_sc_awcache,
    input  wire [2:0]       s_sc_awprot,
    input  wire             s_sc_awvalid,
    output wire             s_sc_awready,
    input  wire [511:0]     s_sc_wdata,
    input  wire [63:0]      s_sc_wstrb,
    input  wire             s_sc_wlast,
    input  wire             s_sc_wvalid,
    output wire             s_sc_wready,
    output wire [1:0]       s_sc_bresp,
    output wire             s_sc_bvalid,
    input  wire             s_sc_bready,
    input  wire [AW-1:0]    s_sc_araddr,
    input  wire [7:0]       s_sc_arlen,
    input  wire [2:0]       s_sc_arsize,
    input  wire [1:0]       s_sc_arburst,
    input  wire [3:0]       s_sc_arcache,
    input  wire             s_sc_arvalid,
    output wire             s_sc_arready,
    output wire [511:0]     s_sc_rdata,
    output wire [1:0]       s_sc_rresp,
    output wire             s_sc_rlast,
    output wire             s_sc_rvalid,
    input  wire             s_sc_rready,
    // the controller's AXI slave port
    output reg  [0:0]       m_awid,
    output reg  [AW-1:0]    m_awaddr,
    output reg  [7:0]       m_awlen,
    output reg  [2:0]       m_awsize,
    output reg  [1:0]       m_awburst,
    output reg  [3:0]       m_awcache,
    output reg  [2:0]       m_awprot,
    output reg              m_awvalid,
    input  wire             m_awready,
    output reg  [511:0]     m_wdata,
    output reg  [63:0]      m_wstrb,
    output reg              m_wlast,
    output reg              m_wvalid,
    input  wire             m_wready,
    input  wire [0:0]       m_bid,
    input  wire [1:0]       m_bresp,
    input  wire             m_bvalid,
    output wire             m_bready,
    output reg  [0:0]       m_arid,
    output reg  [AW-1:0]    m_araddr,
    output reg  [7:0]       m_arlen,
    output reg  [2:0]       m_arsize,
    output reg  [1:0]       m_arburst,
    output reg  [3:0]       m_arcache,
    output reg              m_arvalid,
    input  wire             m_arready,
    input  wire [0:0]       m_rid,
    input  wire [511:0]     m_rdata,
    input  wire [1:0]       m_rresp,
    input  wire             m_rlast,
    input  wire             m_rvalid,
    output wire             m_rready
);
    wire            drst;                                // FIFOs written in dclk are reset from that side: urst seen in dclk
    xpm_cdc_sync_rst #(.DEST_SYNC_FF(4), .INIT(1), .INIT_SYNC_FF(0), .SIM_ASSERT_CHK(0)) u_drst (.src_rst(urst), .dest_clk(dclk), .dest_rst(drst));

    // ---- the flush's bursts: dclk -> uclk. The address waits in a register until the burst's last beat is in the
    // data FIFO, then enters the address FIFO in the same cycle as that beat.
    reg             fa_held;                             // an accepted address whose burst is still arriving
    reg  [AW+7:0]   fa_reg;
    wire            wa_full, wa_empty, wa_wr_busy, wa_rd_busy, wa_pop;
    wire [AW+7:0]   wa_dout;
    wire            wd_full, wd_empty, wd_wr_busy, wd_rd_busy, wd_pop;
    wire [576:0]    wd_dout;                             // {last, strobes, data}
    wire            fl_w = s_rf_wvalid && s_rf_wready;
    assign s_rf_awready = !fa_held && !drst;
    assign s_rf_wready  = fa_held && !wd_full && !wd_wr_busy && (!s_rf_wlast || (!wa_full && !wa_wr_busy));
    always @(posedge dclk) begin
        if (drst) fa_held <= 1'b0;
        else if (s_rf_awvalid && s_rf_awready) begin fa_held <= 1'b1; fa_reg <= {s_rf_awlen, s_rf_awaddr}; end
        else if (fl_w && s_rf_wlast) fa_held <= 1'b0;
    end
    xpm_fifo_async #(
        .FIFO_MEMORY_TYPE("distributed"), .FIFO_WRITE_DEPTH(1 << LGA), .WRITE_DATA_WIDTH(AW + 8), .READ_DATA_WIDTH(AW + 8),
        .READ_MODE("fwft"), .FIFO_READ_LATENCY(0), .CDC_SYNC_STAGES(2), .RELATED_CLOCKS(0), .USE_ADV_FEATURES("0000"),
        .FULL_RESET_VALUE(1), .DOUT_RESET_VALUE("0"), .ECC_MODE("no_ecc"), .SIM_ASSERT_CHK(0), .WAKEUP_TIME(0),
        .RD_DATA_COUNT_WIDTH(LGA + 1), .WR_DATA_COUNT_WIDTH(LGA + 1), .PROG_EMPTY_THRESH(5), .PROG_FULL_THRESH(5)
    ) u_wa (
        .rst(drst), .wr_clk(dclk), .wr_en(fl_w && s_rf_wlast), .din(fa_reg), .full(wa_full), .wr_rst_busy(wa_wr_busy),
        .rd_clk(uclk), .rd_en(wa_pop), .dout(wa_dout), .empty(wa_empty), .rd_rst_busy(wa_rd_busy),
        .sleep(1'b0), .injectsbiterr(1'b0), .injectdbiterr(1'b0),
        .almost_empty(), .almost_full(), .data_valid(), .dbiterr(), .sbiterr(), .overflow(), .underflow(), .prog_empty(), .prog_full(),
        .rd_data_count(), .wr_data_count(), .wr_ack());
    xpm_fifo_async #(
        .FIFO_MEMORY_TYPE("block"), .FIFO_WRITE_DEPTH(1 << LGW), .WRITE_DATA_WIDTH(577), .READ_DATA_WIDTH(577),
        .READ_MODE("fwft"), .FIFO_READ_LATENCY(0), .CDC_SYNC_STAGES(2), .RELATED_CLOCKS(0), .USE_ADV_FEATURES("0000"),
        .FULL_RESET_VALUE(1), .DOUT_RESET_VALUE("0"), .ECC_MODE("no_ecc"), .SIM_ASSERT_CHK(0), .WAKEUP_TIME(0),
        .RD_DATA_COUNT_WIDTH(LGW + 1), .WR_DATA_COUNT_WIDTH(LGW + 1), .PROG_EMPTY_THRESH(5), .PROG_FULL_THRESH(5)
    ) u_wd (
        .rst(drst), .wr_clk(dclk), .wr_en(fl_w), .din({s_rf_wlast, s_rf_wstrb, s_rf_wdata}), .full(wd_full), .wr_rst_busy(wd_wr_busy),
        .rd_clk(uclk), .rd_en(wd_pop), .dout(wd_dout), .empty(wd_empty), .rd_rst_busy(wd_rd_busy),
        .sleep(1'b0), .injectsbiterr(1'b0), .injectdbiterr(1'b0),
        .almost_empty(), .almost_full(), .data_valid(), .dbiterr(), .sbiterr(), .overflow(), .underflow(), .prog_empty(), .prog_full(),
        .rd_data_count(), .wr_data_count(), .wr_ack());

    // ---- write bursts to the controller: one at a time, address and beats through one register stage each
    localparam [1:0] W_IDLE = 2'd0, W_SC = 2'd1, W_FL = 2'd2;
    reg  [1:0]      wst;
    reg             wlast_fl;                            // the last burst granted was the flush's
    wire            aw_can   = !m_awvalid || m_awready;
    wire            w_can    = !m_wvalid || m_wready;
    wire            fl_ready = !wa_empty && !wa_rd_busy;
    wire            wpick_fl = (wst == W_IDLE) && aw_can && fl_ready && (!s_sc_awvalid || !wlast_fl);
    wire            wpick_sc = (wst == W_IDLE) && aw_can && s_sc_awvalid && !wpick_fl;
    wire            fl_beat  = (wst == W_FL) && w_can && !wd_empty && !wd_rd_busy;
    wire            sc_beat  = (wst == W_SC) && w_can && s_sc_wvalid;
    assign wa_pop       = wpick_fl;
    assign s_sc_awready = wpick_sc;
    assign wd_pop       = fl_beat;
    assign s_sc_wready  = (wst == W_SC) && w_can;
    always @(posedge uclk) begin
        if (urst) begin m_awvalid <= 1'b0; m_wvalid <= 1'b0; wst <= W_IDLE; wlast_fl <= 1'b0; end
        else begin
            if (aw_can) begin
                m_awvalid <= wpick_fl || wpick_sc;
                if (wpick_fl) begin
                    m_awid <= 1'b1; m_awaddr <= wa_dout[AW-1:0]; m_awlen <= wa_dout[AW+7:AW];
                    m_awsize <= 3'd6; m_awburst <= 2'b01; m_awcache <= 4'b0011; m_awprot <= 3'b000;
                    wst <= W_FL; wlast_fl <= 1'b1;
                end else if (wpick_sc) begin
                    m_awid <= 1'b0; m_awaddr <= s_sc_awaddr; m_awlen <= s_sc_awlen;
                    m_awsize <= s_sc_awsize; m_awburst <= s_sc_awburst; m_awcache <= s_sc_awcache; m_awprot <= s_sc_awprot;
                    wst <= W_SC; wlast_fl <= 1'b0;
                end
            end
            if (w_can) begin
                m_wvalid <= fl_beat || sc_beat;
                if (fl_beat) begin {m_wlast, m_wstrb, m_wdata} <= wd_dout; if (wd_dout[576]) wst <= W_IDLE; end
                else if (sc_beat) begin m_wlast <= s_sc_wlast; m_wstrb <= s_sc_wstrb; m_wdata <= s_sc_wdata; if (s_sc_wlast) wst <= W_IDLE; end
            end
        end
    end

    // ---- write responses: by the ID the controller returns; the flush's go back to dclk
    wire            bf_full, bf_empty, bf_wr_busy, bf_rd_busy;
    wire            bf_wr = m_bvalid && m_bid[0];
    assign s_sc_bresp  = m_bresp;
    assign s_sc_bvalid = m_bvalid && !m_bid[0];
    assign m_bready    = m_bid[0] ? 1'b1 : s_sc_bready;
    xpm_fifo_async #(
        .FIFO_MEMORY_TYPE("distributed"), .FIFO_WRITE_DEPTH(1 << LGA), .WRITE_DATA_WIDTH(2), .READ_DATA_WIDTH(2),
        .READ_MODE("fwft"), .FIFO_READ_LATENCY(0), .CDC_SYNC_STAGES(2), .RELATED_CLOCKS(0), .USE_ADV_FEATURES("0000"),
        .FULL_RESET_VALUE(1), .DOUT_RESET_VALUE("0"), .ECC_MODE("no_ecc"), .SIM_ASSERT_CHK(0), .WAKEUP_TIME(0),
        .RD_DATA_COUNT_WIDTH(LGA + 1), .WR_DATA_COUNT_WIDTH(LGA + 1), .PROG_EMPTY_THRESH(5), .PROG_FULL_THRESH(5)
    ) u_bf (
        .rst(urst), .wr_clk(uclk), .wr_en(bf_wr), .din(m_bresp), .full(bf_full), .wr_rst_busy(bf_wr_busy),
        .rd_clk(dclk), .rd_en(s_rf_bvalid && s_rf_bready), .dout(s_rf_bresp), .empty(bf_empty), .rd_rst_busy(bf_rd_busy),
        .sleep(1'b0), .injectsbiterr(1'b0), .injectdbiterr(1'b0),
        .almost_empty(), .almost_full(), .data_valid(), .dbiterr(), .sbiterr(), .overflow(), .underflow(), .prog_empty(), .prog_full(),
        .rd_data_count(), .wr_data_count(), .wr_ack());
    assign s_rf_bvalid = !bf_empty && !bf_rd_busy;

    generate if (RCH2 == 0) begin : g_one
        // ======== one reference read channel (the bridge as built since K60-108)
        assign s_rf1_arready = 1'b0; assign s_rf1_rvalid = 1'b0; assign s_rf1_rdata = '0; assign s_rf1_rlast = 1'b0; assign s_rf1_rresp = 2'b00;
        // ---- reference fetch's addresses: dclk -> uclk
        wire            af_full, af_empty, af_wr_busy, af_rd_busy;
        wire [AW+7:0]   af_dout;
        wire            af_pop;
        assign s_rf_arready = !af_full && !af_wr_busy;
        xpm_fifo_async #(
            .FIFO_MEMORY_TYPE("distributed"), .FIFO_WRITE_DEPTH(1 << LGA), .WRITE_DATA_WIDTH(AW + 8), .READ_DATA_WIDTH(AW + 8),
            .READ_MODE("fwft"), .FIFO_READ_LATENCY(0), .CDC_SYNC_STAGES(2), .RELATED_CLOCKS(0), .USE_ADV_FEATURES("0000"),
            .FULL_RESET_VALUE(1), .DOUT_RESET_VALUE("0"), .ECC_MODE("no_ecc"), .SIM_ASSERT_CHK(0), .WAKEUP_TIME(0),
            .RD_DATA_COUNT_WIDTH(LGA + 1), .WR_DATA_COUNT_WIDTH(LGA + 1), .PROG_EMPTY_THRESH(5), .PROG_FULL_THRESH(5)
        ) u_af (
            .rst(drst), .wr_clk(dclk), .wr_en(s_rf_arvalid && s_rf_arready), .din({s_rf_arlen, s_rf_araddr}), .full(af_full), .wr_rst_busy(af_wr_busy),
            .rd_clk(uclk), .rd_en(af_pop), .dout(af_dout), .empty(af_empty), .rd_rst_busy(af_rd_busy),
            .sleep(1'b0), .injectsbiterr(1'b0), .injectdbiterr(1'b0),
            .almost_empty(), .almost_full(), .data_valid(), .dbiterr(), .sbiterr(), .overflow(), .underflow(), .prog_empty(), .prog_full(),
            .rd_data_count(), .wr_data_count(), .wr_ack());

        // ---- reference fetch's data: uclk -> dclk
        wire            df_full, df_empty, df_wr_busy, df_rd_busy, df_wr;
        wire [LGD:0]    df_fill;                             // write-side fill: never below the true fill
        wire [512:0]    df_dout;
        assign df_wr = m_rvalid && m_rid[0];
        xpm_fifo_async #(
            .FIFO_MEMORY_TYPE("block"), .FIFO_WRITE_DEPTH(1 << LGD), .WRITE_DATA_WIDTH(513), .READ_DATA_WIDTH(513),
            .READ_MODE("fwft"), .FIFO_READ_LATENCY(0), .CDC_SYNC_STAGES(2), .RELATED_CLOCKS(0), .USE_ADV_FEATURES("0004"),
            .FULL_RESET_VALUE(1), .DOUT_RESET_VALUE("0"), .ECC_MODE("no_ecc"), .SIM_ASSERT_CHK(0), .WAKEUP_TIME(0),
            .RD_DATA_COUNT_WIDTH(LGD + 1), .WR_DATA_COUNT_WIDTH(LGD + 1), .PROG_EMPTY_THRESH(5), .PROG_FULL_THRESH(5)
        ) u_df (
            .rst(urst), .wr_clk(uclk), .wr_en(df_wr), .din({m_rlast, m_rdata}), .full(df_full), .wr_rst_busy(df_wr_busy), .wr_data_count(df_fill),
            .rd_clk(dclk), .rd_en(s_rf_rvalid && s_rf_rready), .dout(df_dout), .empty(df_empty), .rd_rst_busy(df_rd_busy),
            .sleep(1'b0), .injectsbiterr(1'b0), .injectdbiterr(1'b0),
            .almost_empty(), .almost_full(), .data_valid(), .dbiterr(), .sbiterr(), .overflow(), .underflow(), .prog_empty(), .prog_full(),
            .rd_data_count(), .wr_ack());
        assign s_rf_rvalid = !df_empty && !df_rd_busy;
        assign s_rf_rdata  = df_dout[511:0];
        assign s_rf_rlast  = df_dout[512];
        assign s_rf_rresp  = 2'b00;

        // ---- the credit: beats issued for reference fetch that have not arrived yet
        reg  [LGD+1:0]  owed;
        wire [8:0]      rf_beats = {1'b0, af_dout[AW+7:AW]} + 9'd1;
        wire [LGD+2:0]  need = (LGD+3)'(owed) + (LGD+3)'(df_fill) + (LGD+3)'(rf_beats) + (LGD+3)'(4);   // 4: the fill count's own delay
        wire            rf_ok = !af_empty && !af_rd_busy && !df_wr_busy && (need <= (1 << LGD));

        // ---- read addresses: one register stage; the source that did not go last wins a tie
        reg             last_rf;
        wire            can     = !m_arvalid || m_arready;
        wire            pick_rf = rf_ok && (!s_sc_arvalid || !last_rf);
        wire            pick_sc = s_sc_arvalid && !pick_rf;
        assign af_pop       = can && pick_rf;
        assign s_sc_arready = can && pick_sc;
        always @(posedge uclk) begin
            if (urst) begin m_arvalid <= 1'b0; last_rf <= 1'b0; owed <= '0; end
            else begin
                if (can) begin
                    m_arvalid <= pick_rf || pick_sc;
                    if (pick_rf) begin
                        m_arid <= 1'b1; m_araddr <= af_dout[AW-1:0]; m_arlen <= af_dout[AW+7:AW];
                        m_arsize <= 3'd6; m_arburst <= 2'b01; m_arcache <= 4'b0011; last_rf <= 1'b1;
                    end else if (pick_sc) begin
                        m_arid <= 1'b0; m_araddr <= s_sc_araddr; m_arlen <= s_sc_arlen;
                        m_arsize <= s_sc_arsize; m_arburst <= s_sc_arburst; m_arcache <= s_sc_arcache; last_rf <= 1'b0;
                    end
                end
                owed <= owed + (af_pop ? (LGD+2)'(rf_beats) : '0) - (LGD+2)'(df_wr);
            end
        end

        // ---- read data: by the ID the controller returns
        assign s_sc_rdata  = m_rdata;
        assign s_sc_rresp  = m_rresp;
        assign s_sc_rlast  = m_rlast;
        assign s_sc_rvalid = m_rvalid && !m_rid[0];
        assign m_rready    = m_rid[0] ? 1'b1 : s_sc_rready;
`ifndef SYNTHESIS
        always @(posedge uclk) if (!urst && df_wr && df_full) $error("rf_ddr_bridge: a reference beat arrived with the data FIFO full");
`endif
    end else begin : g_two
        // ======== a read channel per fetcher (K60-162; measured on the memory twin as tools/memtwin/rf_ddr_bridge2.sv)
        // ---- the two reference read channels
        wire [AW-1:0]   c_araddr [2];
        wire [7:0]      c_arlen [2];
        wire [1:0]      c_arvalid, c_arready, c_rvalid, c_rready, c_rlast;
        wire [511:0]    c_rdata [2];
        assign c_araddr[0] = s_rf_araddr;  assign c_arlen[0] = s_rf_arlen;  assign c_arvalid[0] = s_rf_arvalid;  assign c_rready[0] = s_rf_rready;
        assign c_araddr[1] = s_rf1_araddr; assign c_arlen[1] = s_rf1_arlen; assign c_arvalid[1] = s_rf1_arvalid; assign c_rready[1] = s_rf1_rready;
        assign s_rf_arready  = c_arready[0]; assign s_rf_rvalid  = c_rvalid[0]; assign s_rf_rdata  = c_rdata[0]; assign s_rf_rlast  = c_rlast[0]; assign s_rf_rresp  = 2'b00;
        assign s_rf1_arready = c_arready[1]; assign s_rf1_rvalid = c_rvalid[1]; assign s_rf1_rdata = c_rdata[1]; assign s_rf1_rlast = c_rlast[1]; assign s_rf1_rresp = 2'b00;
        wire [1:0]      af_full, af_empty, af_wr_busy, af_rd_busy, af_pop;
        wire [AW+7:0]   af_dout [2];
        wire [1:0]      df_full, df_empty, df_wr_busy, df_rd_busy;
        reg  [1:0]      df_wr;
        wire [LGD:0]    df_fill [2];
        // the controller's reference beats (ID 1, always taken) cross one register stage on their way to the data
        // FIFOs, the owner's write enable with them: the controller's read valid no longer drives the write enables of
        // two 513-bit memories in its own clock (k4r2h90-574fe11: -0.553 ns there at 300 MHz, 95 % of it route)
        reg  [511:0]    rb_data;
        reg             rb_last;
        wire [512:0]    df_dout [2];
        genvar g;
        for (g = 0; g < 2; g = g + 1) begin : g_ch
            assign c_arready[g] = !af_full[g] && !af_wr_busy[g];
            xpm_fifo_async #(
                .FIFO_MEMORY_TYPE("distributed"), .FIFO_WRITE_DEPTH(1 << LGA), .WRITE_DATA_WIDTH(AW + 8), .READ_DATA_WIDTH(AW + 8),
                .READ_MODE("fwft"), .FIFO_READ_LATENCY(0), .CDC_SYNC_STAGES(2), .RELATED_CLOCKS(0), .USE_ADV_FEATURES("0000"),
                .FULL_RESET_VALUE(1), .DOUT_RESET_VALUE("0"), .ECC_MODE("no_ecc"), .SIM_ASSERT_CHK(0), .WAKEUP_TIME(0),
                .RD_DATA_COUNT_WIDTH(LGA + 1), .WR_DATA_COUNT_WIDTH(LGA + 1), .PROG_EMPTY_THRESH(5), .PROG_FULL_THRESH(5)
            ) u_af (
                .rst(drst), .wr_clk(dclk), .wr_en(c_arvalid[g] && c_arready[g]), .din({c_arlen[g], c_araddr[g]}), .full(af_full[g]), .wr_rst_busy(af_wr_busy[g]),
                .rd_clk(uclk), .rd_en(af_pop[g]), .dout(af_dout[g]), .empty(af_empty[g]), .rd_rst_busy(af_rd_busy[g]),
                .sleep(1'b0), .injectsbiterr(1'b0), .injectdbiterr(1'b0),
                .almost_empty(), .almost_full(), .data_valid(), .dbiterr(), .sbiterr(), .overflow(), .underflow(), .prog_empty(), .prog_full(),
                .rd_data_count(), .wr_data_count(), .wr_ack());
            xpm_fifo_async #(
                .FIFO_MEMORY_TYPE("block"), .FIFO_WRITE_DEPTH(1 << LGD), .WRITE_DATA_WIDTH(513), .READ_DATA_WIDTH(513),
                .READ_MODE("fwft"), .FIFO_READ_LATENCY(0), .CDC_SYNC_STAGES(2), .RELATED_CLOCKS(0), .USE_ADV_FEATURES("0004"),
                .FULL_RESET_VALUE(1), .DOUT_RESET_VALUE("0"), .ECC_MODE("no_ecc"), .SIM_ASSERT_CHK(0), .WAKEUP_TIME(0),
                .RD_DATA_COUNT_WIDTH(LGD + 1), .WR_DATA_COUNT_WIDTH(LGD + 1), .PROG_EMPTY_THRESH(5), .PROG_FULL_THRESH(5)
            ) u_df (
                .rst(urst), .wr_clk(uclk), .wr_en(df_wr[g]), .din({rb_last, rb_data}), .full(df_full[g]), .wr_rst_busy(df_wr_busy[g]), .wr_data_count(df_fill[g]),
                .rd_clk(dclk), .rd_en(c_rvalid[g] && c_rready[g]), .dout(df_dout[g]), .empty(df_empty[g]), .rd_rst_busy(df_rd_busy[g]),
                .sleep(1'b0), .injectsbiterr(1'b0), .injectdbiterr(1'b0),
                .almost_empty(), .almost_full(), .data_valid(), .dbiterr(), .sbiterr(), .overflow(), .underflow(), .prog_empty(), .prog_full(),
                .rd_data_count(), .wr_ack());
            assign c_rvalid[g] = !df_empty[g] && !df_rd_busy[g];
            assign c_rdata[g]  = df_dout[g][511:0];
            assign c_rlast[g]  = df_dout[g][512];
        end

        // ---- owners of the outstanding ID-1 bursts, oldest first (the controller answers ID 1 in order)
        reg             own_q [0:255];
        reg  [8:0]      own_wp, own_rp;
        wire            own_head = own_q[own_rp[7:0]];
        wire            rf_beat  = m_rvalid && m_rid[0];
        always @(posedge uclk) begin
            rb_data <= m_rdata; rb_last <= m_rlast;
            df_wr   <= urst ? 2'b00 : {rf_beat && own_head, rf_beat && !own_head};
        end
        // almost full, by more than the picks a registered check can be late for
        reg             own_afull;
        always @(posedge uclk) own_afull <= urst ? 1'b0 : ((own_wp - own_rp) >= 9'd248);

        // ---- the credits: beats issued on a channel that have not arrived yet
        reg  [LGD+1:0]  owed [2];
        wire [8:0]      rf_beats [2];
        wire [LGD+2:0]  need [2];
        reg  [1:0]      rf_ok;                               // registered: the sum below is a clock old when it is used
        wire [1:0]      rf_ok_d;
        assign rf_beats[0] = {1'b0, af_dout[0][AW+7:AW]} + 9'd1;
        assign rf_beats[1] = {1'b0, af_dout[1][AW+7:AW]} + 9'd1;
        assign need[0] = (LGD+3)'(owed[0]) + (LGD+3)'(df_fill[0]) + (LGD+3)'(rf_beats[0]) + (LGD+3)'(4);
        assign need[1] = (LGD+3)'(owed[1]) + (LGD+3)'(df_fill[1]) + (LGD+3)'(rf_beats[1]) + (LGD+3)'(4);
        // a channel's check is a clock old (k4r280-574fe11: fill count -> sum -> turn -> owed was 9 levels, -0.640 ns at
        // 300 MHz). That is safe: beats on their way only move from owed to the fill count (the 4 covers the count's
        // delay as before), the decoder's reads only lower the fill, and the one thing that raises the sum, this
        // channel's own pick, clears the check for the clock in which owed and the address FIFO's head are still old.
        assign rf_ok_d[0] = !af_empty[0] && !af_rd_busy[0] && !df_wr_busy[0] && (need[0] <= (1 << LGD)) && !own_afull && !af_pop[0];
        assign rf_ok_d[1] = !af_empty[1] && !af_rd_busy[1] && !df_wr_busy[1] && (need[1] <= (1 << LGD)) && !own_afull && !af_pop[1];
        always @(posedge uclk) rf_ok <= urst ? 2'b00 : rf_ok_d;

        // ---- read addresses: one register stage; three sources in turn (channel 0, channel 1, smartconnect), the one
        // after the last winner first
        reg  [1:0]      last_src;                            // 0, 1: a channel, 2: the smartconnect
        wire            can = !m_arvalid || m_arready;
        wire [2:0]      req = {s_sc_arvalid, rf_ok[1], rf_ok[0]};
        reg  [1:0]      win;
        reg             any;
        always @* begin
            any = |req; win = 2'd0;
            case (last_src)
                2'd0:    win = req[1] ? 2'd1 : req[2] ? 2'd2 : 2'd0;
                2'd1:    win = req[2] ? 2'd2 : req[0] ? 2'd0 : 2'd1;
                default: win = req[0] ? 2'd0 : req[1] ? 2'd1 : 2'd2;
            endcase
        end
        wire            pick_rf0 = can && any && (win == 2'd0);
        wire            pick_rf1 = can && any && (win == 2'd1);
        wire            pick_sc  = can && any && (win == 2'd2);
        assign af_pop       = {pick_rf1, pick_rf0};
        assign s_sc_arready = pick_sc;
        always @(posedge uclk) begin
            if (urst) begin m_arvalid <= 1'b0; last_src <= 2'd2; owed[0] <= '0; owed[1] <= '0; own_wp <= '0; own_rp <= '0; end
            else begin
                if (can) begin
                    m_arvalid <= any;
                    if (pick_rf0 || pick_rf1) begin
                        m_arid <= 1'b1; m_araddr <= af_dout[pick_rf1][AW-1:0]; m_arlen <= af_dout[pick_rf1][AW+7:AW];
                        m_arsize <= 3'd6; m_arburst <= 2'b01; m_arcache <= 4'b0011; last_src <= {1'b0, pick_rf1};
                        own_q[own_wp[7:0]] <= pick_rf1; own_wp <= own_wp + 9'd1;
                    end else if (pick_sc) begin
                        m_arid <= 1'b0; m_araddr <= s_sc_araddr; m_arlen <= s_sc_arlen;
                        m_arsize <= s_sc_arsize; m_arburst <= s_sc_arburst; m_arcache <= s_sc_arcache; last_src <= 2'd2;
                    end
                end
                if (rf_beat && m_rlast) own_rp <= own_rp + 9'd1;
                owed[0] <= owed[0] + (pick_rf0 ? (LGD+2)'(rf_beats[0]) : '0) - (LGD+2)'(df_wr[0]);
                owed[1] <= owed[1] + (pick_rf1 ? (LGD+2)'(rf_beats[1]) : '0) - (LGD+2)'(df_wr[1]);
            end
        end

        // ---- read data: by the ID the controller returns
        assign s_sc_rdata  = m_rdata;
        assign s_sc_rresp  = m_rresp;
        assign s_sc_rlast  = m_rlast;
        assign s_sc_rvalid = m_rvalid && !m_rid[0];
        assign m_rready    = m_rid[0] ? 1'b1 : s_sc_rready;
`ifndef SYNTHESIS
        always @(posedge uclk) if (!urst && df_wr[0] && df_full[0]) $error("rf_ddr_bridge: a channel-0 beat arrived with its data FIFO full");
        always @(posedge uclk) if (!urst && df_wr[1] && df_full[1]) $error("rf_ddr_bridge: a channel-1 beat arrived with its data FIFO full");
        always @(posedge uclk) if (!urst && rf_beat && own_wp == own_rp) $error("rf_ddr_bridge: a reference beat with no burst outstanding");
`endif
    end endgenerate
`ifndef SYNTHESIS
    always @(posedge uclk) if (!urst && bf_wr && (bf_full || bf_wr_busy)) $error("rf_ddr_bridge: a flush response arrived with its FIFO full");
    always @(posedge dclk) if (!drst && s_rf_awvalid && s_rf_awready && s_rf_awlen >= (1 << (LGW - 1))) $error("rf_ddr_bridge: a flush burst of %0d beats is longer than half the data FIFO", s_rf_awlen + 1);
`endif
endmodule
