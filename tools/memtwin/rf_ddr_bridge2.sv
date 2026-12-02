// rf_ddr_bridge2 (K60-162, memory twin bench only, not decoder RTL): rf_ddr_bridge with a second reference read
// channel, to measure what two read channels into the DDR4 controller deliver. A copy of fpga/u200/rf_ddr_bridge.sv
// (as of 4b63fb6) whose write path, write responses and smartconnect side are unchanged; only the read side differs.
//
// What differs from rf_ddr_bridge: reference fetch has two read ports (s_rf_* = channel 0, s_rf1_* = channel 1), each
// with its own address FIFO (dclk -> uclk), data FIFO (uclk -> dclk, 128 beats) and credit, so each channel can hand
// the decoder a beat in every decoder clock. In the controller clock three sources take turns for the address
// register (channel 0, channel 1, the smartconnect; the one after the last winner first). Both channels use AXI ID 1:
// the controller answers one ID in order, so a FIFO of owners (one bit a burst, in the order the addresses went)
// says which channel the beats at its head belong to; the controller's ID width stays 1 (no change to its IP).
`timescale 1ps/1ps
module rf_ddr_bridge2 #(
    parameter int AW    = 34,
    parameter int LGD   = 7,                     // log2 of the data FIFO's depth in beats (128)
    parameter int LGA   = 4,                     // log2 of the address FIFOs' depth (16)
    parameter int LGW   = 7                      // log2 of the flush's data FIFO depth in beats (128: two bursts of 64)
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
    // ---- decoder clock: the second reference read channel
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
    wire [1:0]      df_full, df_empty, df_wr_busy, df_rd_busy, df_wr;
    wire [LGD:0]    df_fill [2];
    wire [512:0]    df_dout [2];
    genvar g;
    generate for (g = 0; g < 2; g = g + 1) begin : g_ch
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
            .rst(urst), .wr_clk(uclk), .wr_en(df_wr[g]), .din({m_rlast, m_rdata}), .full(df_full[g]), .wr_rst_busy(df_wr_busy[g]), .wr_data_count(df_fill[g]),
            .rd_clk(dclk), .rd_en(c_rvalid[g] && c_rready[g]), .dout(df_dout[g]), .empty(df_empty[g]), .rd_rst_busy(df_rd_busy[g]),
            .sleep(1'b0), .injectsbiterr(1'b0), .injectdbiterr(1'b0),
            .almost_empty(), .almost_full(), .data_valid(), .dbiterr(), .sbiterr(), .overflow(), .underflow(), .prog_empty(), .prog_full(),
            .rd_data_count(), .wr_ack());
        assign c_rvalid[g] = !df_empty[g] && !df_rd_busy[g];
        assign c_rdata[g]  = df_dout[g][511:0];
        assign c_rlast[g]  = df_dout[g][512];
    end endgenerate

    // ---- owners of the outstanding ID-1 bursts, oldest first (the controller answers ID 1 in order)
    reg             own_q [0:255];
    reg  [8:0]      own_wp, own_rp;
    wire            own_full = (own_wp[8] != own_rp[8]) && (own_wp[7:0] == own_rp[7:0]);
    wire            own_head = own_q[own_rp[7:0]];
    wire            rf_beat  = m_rvalid && m_rid[0];
    assign df_wr = {rf_beat && own_head, rf_beat && !own_head};

    // ---- the credits: beats issued on a channel that have not arrived yet
    reg  [LGD+1:0]  owed [2];
    wire [8:0]      rf_beats [2];
    wire [LGD+2:0]  need [2];
    wire [1:0]      rf_ok;
    assign rf_beats[0] = {1'b0, af_dout[0][AW+7:AW]} + 9'd1;
    assign rf_beats[1] = {1'b0, af_dout[1][AW+7:AW]} + 9'd1;
    assign need[0] = (LGD+3)'(owed[0]) + (LGD+3)'(df_fill[0]) + (LGD+3)'(rf_beats[0]) + (LGD+3)'(4);
    assign need[1] = (LGD+3)'(owed[1]) + (LGD+3)'(df_fill[1]) + (LGD+3)'(rf_beats[1]) + (LGD+3)'(4);
    assign rf_ok[0] = !af_empty[0] && !af_rd_busy[0] && !df_wr_busy[0] && (need[0] <= (1 << LGD)) && !own_full;
    assign rf_ok[1] = !af_empty[1] && !af_rd_busy[1] && !df_wr_busy[1] && (need[1] <= (1 << LGD)) && !own_full;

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
    always @(posedge uclk) if (!urst && df_wr[0] && df_full[0]) $error("rf_ddr_bridge2: a channel-0 beat arrived with its data FIFO full");
    always @(posedge uclk) if (!urst && df_wr[1] && df_full[1]) $error("rf_ddr_bridge2: a channel-1 beat arrived with its data FIFO full");
    always @(posedge uclk) if (!urst && rf_beat && own_wp == own_rp) $error("rf_ddr_bridge2: a reference beat with no burst outstanding");
    always @(posedge uclk) if (!urst && bf_wr && (bf_full || bf_wr_busy)) $error("rf_ddr_bridge2: a flush response arrived with its FIFO full");
`endif
endmodule
