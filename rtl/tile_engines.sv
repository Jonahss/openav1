// openav1 — TE tile syntax engines behind one reconstruction stage (notes: openav1-tile-columns.md, phase 1).
//
// AV1 tiles are independent for entropy decoding, intra prediction and motion-vector prediction (availability
// stops at the tile's MiColStart / MiColEnd); only the loop filters cross tile edges. So the tile columns of a
// tile row can be decoded by TE copies of tile_syntax at once, each with its own byte feed, CDF store, event
// queue and motion-info ring, while one recon_top consumes their events in raster order per superblock row:
// column 0's events until its superblock start for the next row shows at the head of its queue, then column 1's,
// and so on; a column whose tile has ended is skipped. The window accounting in dec_top (row_cnt per tile column,
// the hold on reconstruction) is unchanged, since the pops it counts arrive in row order exactly as with one engine
// and several tile rows. TE = 1 is the old single engine (eng_mask ignored, the header's own column range).
//
// Per-tile-row protocol (dec_host): the frame header carries the tile row's mi_row_start / end; eng_mask selects
// the engines that take part and col_start / col_end give each its MiColStart / MiColEnd; tile_start pulses them
// all; the host pushes every tile's bytes into that engine's FIFO (round-robin in chunks: an engine starved of
// bytes stalls the row, since reconstruction waits for its row before moving on); tile_done when every engine has
// finished and every queue has drained. The frame's initial CDF rows are the same for every tile, so the default
// loads (def_*) and the band writes (mf_*, sp_*) are broadcast; the CDF read-back selects an engine (rb_sel).
module tile_engines
  import syn_pkg::*;
  import cdf_map_pkg::*;
#(
    parameter int TE = 1,                     // tile engines
    parameter int ML2R = 9,
    parameter int ML2C = 9,
    parameter int MFL2R = 8,
    parameter int MFL2C = 8,
    parameter int SPL2R = 9,
    parameter int SPL2W = 5,
    parameter int CQ_DEPTH = 16384,           // entries of each engine's coefficient store (coef_rd)
    parameter int EVQ_DEPTH = 4096,           // events of each engine's deep store (ev_store)
    parameter int BRQ_DEPTH = 512             // block records of each engine's deep store
) (
    input  logic              clk,
    input  logic              rst,
    input  hdr_t              hdr,            // the frame header with the tile ROW's mi_row_start / end
    input  ihdr_t             ihdr,
    // per-engine tile geometry and byte feed
    input  logic [TE-1:0]     eng_mask,       // engines taking part in this tile row (0: engine 0 with hdr's own columns)
    // the previous frame's tables as bands (docs/motion-field-band.md, docs/segment-map-band.md): the bands every table
    // of this frame has so far, and the band up to which the next may be filled
    input  logic              band_en,        // this frame has a table that arrives band by band (else nothing waits)
    input  logic [MIW-5:0]    bands_ready,    // bands 0 .. bands_ready - 1 are in, in every such table
    input  logic              bands_all,      // every such table has its last band (the fillers alone know how many the frame has)
    output logic [MIW-4:0]    band_lim,       // a table may fill band k while k < band_lim
    input  logic [TE*MIW-1:0] col_start,      // MiColStart per engine
    input  logic [TE*MIW-1:0] col_end,        // MiColEnd per engine
    input  logic [TE*8-1:0]   in_data,
    input  logic [TE-1:0]     in_valid,
    output logic [TE-1:0]     in_ready,
    input  logic [TE-1:0]     in_eos,
    // CDF defaults (broadcast) and read-back (one engine)
    input  logic              def_we,
    input  logic [CDF_AW-1:0] def_addr,
    input  logic [245:0]      def_data,
    input  logic              rb_en,
    input  logic [CDF_AW-1:0] rb_addr,
    input  logic [$clog2(TE > 1 ? TE : 2)-1:0] rb_sel,
    output logic [245:0]      rb_data,
    // the previous frame's bands (broadcast)
    input  logic [6:0]        mf_we,               // one per reference: the host writes one, the projection engine all seven
    input  logic [MIW-2:0]    mf_wy8, mf_wx8,
    input  logic              mf_wvalid,
    input  logic [111:0]      mf_wrow, mf_wcol,    // per reference at [16r +: 16]
    input  logic              sp_we,
    input  logic [MIW-1:0]    sp_wrow,
    input  logic [MIW-5:0]    sp_wwc,
    input  logic [47:0]       sp_wdata,
    // tile row control
    input  logic              tile_start,
    output logic              tile_busy,
    output logic              tile_done,      // one pulse: every engine finished and every queue drained
    output logic              unsupported,
    // the event stream to reconstruction (one rec_fifo head at a time)
    output logic              ev_valid,
    output logic [1:0]        ev_kind,
    output logic [MIW-1:0]    ev_sb_r, ev_sb_c,
    output blk_rec_t          ev_blk,
    output tx_rec_t           ev_tx,
    input  logic              ev_pop,
    output logic              ev_par,         // early block take (rec_fifo): the head's block parity, a taken head, the next block record
    output logic              ev_taken,
    output logic              nb_valid,
    output blk_rec_t          nb_blk,
    output logic              nb_par,
    output logic              nb_at_head,
    input  logic              nb_pop,
    output logic              nb_sb,          // rec_fifo: the record offered is behind a superblock start whose clear is owed
    output logic [MIW-1:0]    nb_sb_r, nb_sb_c,
    input  logic              nb_sb_ack,
    output logic              ev_sb_early,
    input  logic              rc_busy,        // reconstruction busy: engines are switched only between blocks
    output logic [MIW-1:0]    rc_col_start, rc_col_end,   // tile column bounds of the engine feeding reconstruction (its is_inside / superblock clip)
    // reconstruction's reads into the current engine
    input  logic              cq_pop,         // the oldest entry of the current engine's coefficient store: on cq_data in the next clock
    output logic [30:0]       cq_data,
    output logic              cq_wait,        // the current engine holds a transform block for room in its coefficient store
    input  logic              pm_plane,
    input  logic [5:0]        pm_x, pm_y,
    output logic [2:0]        pm_idx,
    // loop-restoration unit records (merged, one per cycle)
    output logic              lr_done,
    output lr_rec_t           lr_rec,
    // observability (the current engine's)
    output logic              blk_done,
    output blk_rec_t          blk_rec,
    output logic              tx_done,
    output tx_rec_t           tx_rec,
    output logic              tx_ack
);
    localparam int EW = $clog2(TE > 1 ? TE : 2);
    // ---------------------------------------------------------------- the engines and their queues
    hdr_t        hdr_e [TE];
    logic [TE-1:0] e_busy, e_done, e_unsup, e_in_ready, e_blk_done, e_tx_done, e_tx_ack, e_pal_hold, e_blk_ack, e_lr_done;
    logic [TE-1:0] e_sb_start, e_blk_info;
    logic [MIW-1:0] e_sb_r [TE], e_sb_c [TE];
    logic [TE-1:0] e_sb_hold;
    blk_rec_t    e_blk_rec [TE];
    tx_rec_t     e_tx_rec [TE];
    lr_rec_t     e_lr_rec [TE];
    logic [30:0] e_cq_data [TE];
    logic [$clog2(CQ_DEPTH):0] e_cq_count [TE];
    logic [TE-1:0] e_cq_pop, e_cq_wait;
    logic [2:0]  e_pm_idx [TE];
    logic [245:0] e_rb_data [TE];
    logic        e_start [TE];
    // each engine's deep store (ev_store) and what it offers its queue
    logic [TE-1:0] s_valid, s_ready, s_any;
    logic [1:0]  s_kind [TE];
    logic [MIW-1:0] s_sb_r [TE], s_sb_c [TE];
    blk_rec_t    s_blk [TE];
    tx_rec_t     s_tx [TE];
    logic [$clog2(EVQ_DEPTH):0] s_ev_count [TE];
    logic [$clog2(BRQ_DEPTH):0] s_br_count [TE];
    logic [TE-1:0] q_any;                                     // the engine has an event not yet consumed (store or queue)
    // queue heads
    logic [TE-1:0] h_valid;
    logic [1:0]  h_kind [TE];
    logic [MIW-1:0] h_sb_r [TE], h_sb_c [TE];
    blk_rec_t    h_blk [TE];
    tx_rec_t     h_tx [TE];
    logic [TE-1:0] h_pop;
    logic [TE-1:0] h_par, h_taken, h_nb_valid, h_nb_par, h_nb_at_head, h_nb_pop, h_nb_sb, h_nb_sb_ack, h_sb_early;
    logic [MIW-1:0] h_nb_sb_r [TE], h_nb_sb_c [TE];
    blk_rec_t    h_nb_blk [TE];
    logic [TE-1:0] mask;                                      // the engines of this tile row (eng_mask, or engine 0)
    assign mask = (TE == 1 || eng_mask == '0) ? TE'(1) : eng_mask;
    // Bands of the motion field and the segment map: band k = MI rows 16k .. 16k+15 (64 pixels). An engine starts a
    // superblock row when the band of that row (128-pixel superblocks: the two bands) is in. The stores keep four bands,
    // band k in the slot of band k - 4: the next band may be filled while it is less than four above the lowest band a busy engine of
    // the tile row is in. (An engine waits for a band at most one above its own, so never for one that waits for it.)
    // The hold ends for good when the projection says it has done its last band: the number of bands is the
    // projection's alone (it was computed here a second time from the header of the tile, and a header that differed
    // from the one the load ran with left the last tile row waiting for ever: BUG-11, 2026-11-19).
    logic [MIW-4:0] mf_low, mf_low_c;
    logic           mf_any;
    always_comb begin
        mf_low_c = '1; mf_any = 1'b0;
        for (int e = 0; e < TE; e++) begin
            logic [MIW-4:0] b;
            b = (MIW-3)'(e_sb_r[e] >> 4);
            e_sb_hold[e] = band_en && ((MIW-3)'(bands_ready) < b + (hdr.sb128 ? (MIW-3)'(2) : (MIW-3)'(1))) && !bands_all;
            if (e_busy[e] && mask[e]) begin mf_any = 1'b1; if (b < mf_low_c) mf_low_c = b; end
        end
    end
    always_ff @(posedge clk) begin
        if (rst) mf_low <= '0;
        else if (mf_any) mf_low <= mf_low_c;
    end
    assign band_lim = mf_low + (MIW-3)'(4);
    for (genvar e = 0; e < TE; e++) begin : g_e
        // The engine's column range from the host registers, through a register of its own (timing, K60-163,
        // 2026-12-03): eng_mask_r (dec_host, fan-out 156 over four engines) -> the mux -> u_ctx's availability ->
        // the CDF address was a 23-level path that missed 90 MHz by 0.006 ns in k4b590 and is near-critical in
        // the other 90 MHz images; the 1.4 ns net from dec_host was its largest wire. eng_mask and col_start / col_end
        // are AXI-Lite registers: two writes are at least two clocks apart (do_write needs bvalid low and a fresh
        // aw), so the tile start that follows them comes at least two clocks after the last one, and a one-clock copy
        // has the new value before any engine starts. KEEP: one copy per engine, placed by its engine.
        (* KEEP = "true" *) logic           use_cols_q;
        logic [MIW-1:0] col_start_q, col_end_q;
        always_ff @(posedge clk) begin
            use_cols_q  <= (TE > 1) && (eng_mask != '0);
            col_start_q <= col_start[e * MIW +: MIW];
            col_end_q   <= col_end[e * MIW +: MIW];
        end
        always_comb begin
            hdr_e[e] = hdr;
            if (use_cols_q) begin
                hdr_e[e].mi_col_start = col_start_q;
                hdr_e[e].mi_col_end   = col_end_q;
            end
        end
        assign e_start[e] = tile_start && mask[e];
        tile_syntax #(.ML2R(ML2R), .ML2C(ML2C), .MFL2R(MFL2R), .MFL2C(MFL2C), .SPL2R(SPL2R), .SPL2W(SPL2W), .CQ_DEPTH(CQ_DEPTH)) u_ts (
            .clk, .rst, .hdr(hdr_e[e]), .ihdr,
            .in_data(in_data[e * 8 +: 8]), .in_valid(in_valid[e]), .in_ready(e_in_ready[e]), .in_eos(in_eos[e]),
            .def_we, .def_addr, .def_data, .rb_en(rb_en && (EW'(e) == rb_sel)), .rb_addr, .rb_data(e_rb_data[e]),
            .mf_we, .mf_wy8, .mf_wx8, .mf_wvalid, .mf_wrow, .mf_wcol, .sp_we, .sp_wrow, .sp_wwc, .sp_wdata,
            .tile_start(e_start[e]), .tile_busy(e_busy[e]), .tile_done(e_done[e]), .unsupported(e_unsup[e]),
            .sb_hold(e_sb_hold[e]), .sb_start_o(e_sb_start[e]), .sb_r_o(e_sb_r[e]), .sb_c_o(e_sb_c[e]), .blk_info(e_blk_info[e]), .blk_done(e_blk_done[e]), .blk_rec(e_blk_rec[e]),
            .tx_done(e_tx_done[e]), .tx_rec(e_tx_rec[e]), .tx_ack(e_tx_ack[e]), .lr_done(e_lr_done[e]), .lr_rec(e_lr_rec[e]),
            .cq_pop(e_cq_pop[e]), .cq_data(e_cq_data[e]), .cq_count(e_cq_count[e]), .cq_wait(e_cq_wait[e]),
            .pal_hold(e_pal_hold[e]), .blk_ack(e_blk_ack[e]), .pm_plane, .pm_x, .pm_y, .pm_idx(e_pm_idx[e]));
        ev_store #(.EVQ_DEPTH(EVQ_DEPTH), .BRQ_DEPTH(BRQ_DEPTH)) u_es (
                      .clk, .rst, .flush(e_start[e]), .sb_start(e_sb_start[e]), .sb_r(e_sb_r[e]), .sb_c(e_sb_c[e]),
                      .blk_info(e_blk_info[e]), .blk_rec(e_blk_rec[e]), .tx_done(e_tx_done[e]), .tx_rec(e_tx_rec[e]), .tx_ack(e_tx_ack[e]),
                      .out_valid(s_valid[e]), .out_kind(s_kind[e]), .out_sb_r(s_sb_r[e]), .out_sb_c(s_sb_c[e]), .out_blk(s_blk[e]), .out_tx(s_tx[e]),
                      .out_ready(s_ready[e]), .any(s_any[e]), .ev_count(s_ev_count[e]), .br_count(s_br_count[e]));
        assign q_any[e] = h_valid[e] || s_any[e];
        rec_fifo u_q (.clk, .rst, .flush(e_start[e]), .in_valid(s_valid[e]), .in_kind(s_kind[e]), .in_sb_r(s_sb_r[e]), .in_sb_c(s_sb_c[e]),
                      .in_blk(s_blk[e]), .in_tx(s_tx[e]), .in_ready(s_ready[e]),
                      .ev_valid(h_valid[e]), .ev_kind(h_kind[e]), .ev_sb_r(h_sb_r[e]), .ev_sb_c(h_sb_c[e]), .ev_blk(h_blk[e]), .ev_tx(h_tx[e]),
                      .ev_pop(h_pop[e]), .ev_par(h_par[e]), .ev_taken(h_taken[e]),
                      .nb_valid(h_nb_valid[e]), .nb_blk(h_nb_blk[e]), .nb_par(h_nb_par[e]), .nb_at_head(h_nb_at_head[e]), .nb_pop(h_nb_pop[e]),
                      .nb_sb(h_nb_sb[e]), .nb_sb_r(h_nb_sb_r[e]), .nb_sb_c(h_nb_sb_c[e]), .nb_sb_ack(h_nb_sb_ack[e]), .ev_sb_early(h_sb_early[e]));
    end
    assign in_ready = e_in_ready;
    assign rb_data  = e_rb_data[rb_sel];

    // ---------------------------------------------------------------- the arbiter: raster order per superblock row
    logic [EW-1:0]  cur;                                      // the engine whose queue feeds reconstruction
    logic [TE-1:0]  done_lvl;                                 // engine finished its tile (its queue may still hold events)
    logic [TE-1:0]  exhausted;                                // finished and drained (its store and its queue)
    logic           row_valid;
    logic [MIW-1:0] cur_row;                                  // superblock row (in MI rows, superblock aligned) being reconstructed
    logic [4:0]     sb_shift;
    logic           new_row, advance, all_done;
    logic [EW-1:0]  nxt;
    logic           wrap;
    assign sb_shift = hdr.sb128 ? 5'd5 : 5'd4;
    assign exhausted = done_lvl & ~q_any;
    assign all_done = &(exhausted | ~mask);
    // the head of the current queue: a superblock start for a later row ends this engine's share of the row
    assign new_row = h_valid[cur] && (h_kind[cur] == 2'd2) && row_valid && ((h_sb_r[cur] >> sb_shift) != (cur_row >> sb_shift));
    // the next engine of the mask after cur that still has work (wrapping past the last engine = a new row begins;
    // the only engine left finds itself again, with wrap set)
    logic found;
    always_comb begin
        nxt = cur; wrap = 1'b0; found = 1'b0;
        for (int k = 1; k <= TE; k++) begin
            int c;
            c = (int'(cur) + k) % TE;
            if (!found && mask[c] && !exhausted[c]) begin found = 1'b1; nxt = EW'(c); wrap = (c <= int'(cur)); end
        end
    end
    logic pop_q;                                              // a pop last cycle: reconstruction's busy may follow it a cycle later
    always_ff @(posedge clk) pop_q <= !rst && ev_valid && ev_pop;
    // (reconstruction idle, and no pop last cycle: no transform block is in progress, so no block's entries are half
    // popped from the current engine's coefficient store when the read port moves to another engine)
    assign advance = (TE > 1) && (new_row || (exhausted[cur] && !all_done)) && !rc_busy && !pop_q && found;
    // cur's next value (also the column bounds' register below)
    logic [EW-1:0]  cur_nx;
    always_comb begin
        cur_nx = cur;
        if (rst) cur_nx = '0;
        else if (tile_start) begin
            cur_nx = '0;
            for (int c = TE - 1; c >= 0; c--) if (mask[c]) cur_nx = EW'(c);    // the lowest engine of the mask
        end else if (advance) cur_nx = nxt;
    end
    always_ff @(posedge clk) begin
        cur <= cur_nx;
        if (rst) begin done_lvl <= '0; row_valid <= 1'b0; cur_row <= '0; end
        else begin
            if (tile_start) begin
                done_lvl <= '0; row_valid <= 1'b0;
            end else begin
                done_lvl <= done_lvl | e_done;
                if (advance) begin
                    if (wrap) row_valid <= 1'b0;                                 // the next head's superblock start sets the row
                end else if (ev_valid && ev_pop && (ev_kind == 2'd2) && !row_valid) begin
                    row_valid <= 1'b1; cur_row <= ev_sb_r;
                end
            end
        end
    end
`ifndef SYNTHESIS
    // the arbiter's trace, flushed line by line into te_trace.txt (stdout is lost when a run is killed)
    int te_fd;
    int ph_clk [TE], ev_max [TE], br_max [TE], cq_max [TE], ev_full [TE], br_full [TE], tx_wait [TE];
    logic te_stats;                                           // +te_stats: the tile-row lines on stdout too
    initial te_stats = $test$plusargs("te_stats") != 0;
    initial te_fd = $fopen("te_trace.txt", "w");
    always_ff @(posedge clk) begin
        if (tile_start) begin $fdisplay(te_fd, "t=%0t tile_start mask %b hdr rows %0d..%0d cols %0d..%0d | engine cols %0d..%0d / %0d..%0d", $time, mask, hdr.mi_row_start, hdr.mi_row_end, hdr.mi_col_start, hdr.mi_col_end, col_start[0 +: MIW], col_end[0 +: MIW], col_start[(TE > 1 ? MIW : 0) +: MIW], col_end[(TE > 1 ? MIW : 0) +: MIW]); $fflush(te_fd); end
        if (advance) begin $fdisplay(te_fd, "t=%0t advance cur %0d -> %0d wrap %0d (new_row %0d exhausted %b h_valid %b done_lvl %b)", $time, cur, nxt, wrap, new_row, exhausted, h_valid, done_lvl); $fflush(te_fd); end
        for (int e = 0; e < TE; e++) if (e_done[e]) begin $fdisplay(te_fd, "t=%0t engine %0d done (queue valid %0d)", $time, e, h_valid[e]); $fflush(te_fd); end
        if (tile_done) begin $fdisplay(te_fd, "t=%0t tile_done", $time); $fflush(te_fd); end
        // per engine and tile row: clocks on a palette block (pal_hold), each store's largest fill and depth, clocks
        // the event / block-record memory was full, clocks a transform record waited for the deep store
        for (int e = 0; e < TE; e++) begin
            if (tile_start) begin ph_clk[e] <= 0; ev_max[e] <= 0; br_max[e] <= 0; cq_max[e] <= 0; ev_full[e] <= 0; br_full[e] <= 0; tx_wait[e] <= 0; end
            else begin
                if (e_pal_hold[e]) ph_clk[e] <= ph_clk[e] + 1;
                if (int'(s_ev_count[e]) > ev_max[e]) ev_max[e] <= int'(s_ev_count[e]);
                if (int'(s_br_count[e]) > br_max[e]) br_max[e] <= int'(s_br_count[e]);
                if (int'(e_cq_count[e]) > cq_max[e]) cq_max[e] <= int'(e_cq_count[e]);
                if (int'(s_ev_count[e]) == EVQ_DEPTH) ev_full[e] <= ev_full[e] + 1;
                if (int'(s_br_count[e]) == BRQ_DEPTH) br_full[e] <= br_full[e] + 1;
                if (e_tx_done[e] && !e_tx_ack[e]) tx_wait[e] <= tx_wait[e] + 1;
            end
            if (tile_done) begin
                string l;
                l = $sformatf("t=%0t e%0d tile row: pal_hold %0d clocks, most held: events %0d of %0d, block records %0d of %0d, coefficients %0d of %0d; clocks full: events %0d, block records %0d; transform record waiting for the store %0d clocks",
                              $time, e, ph_clk[e], ev_max[e], EVQ_DEPTH, br_max[e], BRQ_DEPTH, cq_max[e], CQ_DEPTH, ev_full[e], br_full[e], tx_wait[e]);
                $fdisplay(te_fd, "%s", l); $fflush(te_fd);
                if (te_stats && mask[e]) $display("[te] %s", l);
            end
        end
        if (ev_valid && ev_pop && ev_kind == 2'd2) begin $fdisplay(te_fd, "t=%0t pop SB row %0d col %0d from engine %0d", $time, ev_sb_r, ev_sb_c, cur); $fflush(te_fd); end
    end
    // heartbeat every 2^18 cycles while a tile row is in progress: the arbiter's view, for a twin that stalls silently
    int te_hb; logic te_active;                               // active: tile_start seen, tile_done not yet (engines may be idle with queued events)
    always_ff @(posedge clk) begin
        te_hb <= (rst || tile_start) ? 0 : te_hb + 1;
        if (rst || tile_done) te_active <= 1'b0; else if (tile_start) te_active <= 1'b1;
        if (te_active && te_hb[17:0] == 18'd0) begin
            $fdisplay(te_fd, "t=%0t hb: cur %0d mask %b h_valid %b head kind %0d sb_r %0d sb_c %0d | cur_row %0d row_valid %0d new_row %0d exhausted %b done_lvl %b | rc_busy %0d cq %0d pop_q %0d found %0d nxt %0d wrap %0d advance %0d | ev_valid %0d ev_pop %0d e_busy %b in_ready %b in_valid %b",
                      $time, cur, mask, h_valid, h_kind[cur], h_sb_r[cur], h_sb_c[cur], cur_row, row_valid, new_row, exhausted, done_lvl,
                      rc_busy, e_cq_count[cur], pop_q, found, nxt, wrap, advance, ev_valid, ev_pop, e_busy, in_ready, in_valid);
            $fflush(te_fd);
        end
    end
    // each engine's own heartbeat on the same beat: its syntax state machines, its event queue fill and its byte
    // interface, for a twin that stalls with both engines busy (2026-10-28: test10299 frame 1, engine 0 hungry with all
    // its bytes pushed, engine 1's FIFO full and its queue unserved)
    for (genvar e = 0; e < TE; e++) begin : g_ehb
        always_ff @(posedge clk)
            if (te_active && te_hb[17:0] == 18'd0) begin
                $fdisplay(te_fd, "t=%0t e%0d: ts_st %0d blk_st %0d q_count %0d store %0d ev %0d blk busy %0d in_ready %0d in_valid %0d in_eos %0d done %0d pal_hold %0d",
                          $time, e, g_e[e].u_ts.st, g_e[e].u_ts.u_blk.st, g_e[e].u_q.count, s_ev_count[e], s_br_count[e], e_busy[e], e_in_ready[e], in_valid[e], in_eos[e], e_done[e], e_pal_hold[e]);
                $fflush(te_fd);
            end
    end
`endif
    // the head presented to reconstruction: never the next row's superblock start of an engine still waiting its turn
    assign ev_valid = h_valid[cur] && !(TE > 1 && (new_row || exhausted[cur]));
    assign ev_kind  = h_kind[cur];
    assign ev_sb_r  = h_sb_r[cur];
    assign ev_sb_c  = h_sb_c[cur];
    assign ev_blk   = h_blk[cur];
    assign ev_tx    = h_tx[cur];
    assign ev_par   = h_par[cur];
    assign ev_taken = h_taken[cur];
    assign nb_valid = h_nb_valid[cur] && !(TE > 1 && (new_row || exhausted[cur]));
    assign nb_blk   = h_nb_blk[cur];
    assign nb_par   = h_nb_par[cur];
    assign nb_at_head = h_nb_at_head[cur];
    assign nb_sb = h_nb_sb[cur] && nb_valid;
    assign nb_sb_r = h_nb_sb_r[cur];
    assign nb_sb_c = h_nb_sb_c[cur];
    assign ev_sb_early = h_sb_early[cur];
    always_comb begin
        h_pop = '0; h_pop[cur] = ev_pop && ev_valid;
        h_nb_pop = '0; h_nb_pop[cur] = nb_pop && nb_valid;
        h_nb_sb_ack = '0; h_nb_sb_ack[cur] = nb_sb_ack && nb_sb;
        e_cq_pop = '0; e_cq_pop[cur] = cq_pop;
        // a held palette block (its colour map lives in the syntax stage) is released once ITS engine's store and
        // queue have drained and reconstruction is idle (the pop's busy may follow a cycle later). dec_top's old engine-blind
        // "queue drained" (!ev_valid) also held while the head was a next-row superblock start kept back from
        // reconstruction (new_row): the ack then let the engine decode on, and its next palette block overwrote the
        // map before the held block was painted (test7218 frame 10 / test8334 frame 3, column 0, 2026-10-28)
        for (int e = 0; e < TE; e++) e_blk_ack[e] = e_pal_hold[e] && !q_any[e] && !rc_busy && !pop_q;
    end
    assign cq_data  = e_cq_data[cur];
    assign cq_wait  = e_cq_wait[cur];
    // The column bounds of the engine feeding reconstruction, registered from cur's next value (timing, K60-163,
    // 2026-12-03): cur (fan-out 194) -> the 4:1 select of hdr_e -> recon_top's is_inside -> fb_x -> u_rs wx_r was
    // 13 to 14 levels with a 4.1 ns wire, -0.055 ns in u200-sfp100-a2b2789 and 0.090 in sfp90. Equal to
    // hdr_e[cur] in every cycle in which cur changes; after a host write of the header or of the engine columns it
    // follows one clock later, and the tile start comes at least three clocks after such a write (see g_e above).
    always_ff @(posedge clk) begin
        rc_col_start <= hdr_e[cur_nx].mi_col_start;
        rc_col_end   <= hdr_e[cur_nx].mi_col_end;
    end
    assign pm_idx   = e_pm_idx[cur];
    assign blk_done = e_blk_done[cur];
    assign blk_rec  = e_blk_rec[cur];
    assign tx_done  = e_tx_done[cur];
    assign tx_rec   = e_tx_rec[cur];
    assign tx_ack   = e_tx_ack[cur];
    assign tile_busy = |(e_busy & mask);
    assign unsupported = |(e_unsup & mask);
    // tile_done: one pulse when the last engine finishes and every queue has drained (dec_top then waits for
    // reconstruction to drain as before)
    logic done_sent;
    always_ff @(posedge clk) begin
        tile_done <= 1'b0;
        if (rst || tile_start) done_sent <= 1'b0;
        else if (!done_sent && all_done && !tile_busy && (|done_lvl)) begin tile_done <= 1'b1; done_sent <= 1'b1; end
    end

    // ---------------------------------------------------------------- loop-restoration records: per-engine queue, one out per cycle
    // (an engine emits at most one record per cycle; several engines may in the same cycle)
    if (TE == 1) begin : g_lr1
        assign lr_done = e_lr_done[0];
        assign lr_rec  = e_lr_rec[0];
    end else begin : g_lrn
        localparam int LQ = 8;
        localparam int LRW = $bits(lr_rec_t);
        logic [$clog2(LQ):0] lq_w [TE], lq_r [TE];
        logic [TE-1:0] lq_nonempty;
        lr_rec_t   lq_head [TE];                              // each queue's oldest record (read asynchronously)
        // Each engine's queue in distributed RAM: one write (the engine's record) and one asynchronous read (the head) a
        // clock, as the flip-flop array before (TE x 8 records: 2,496 flip-flops and a 32-way read mux in the routed
        // census of u200-k4bx80-3a22c6e). The read returns the entry as it was before a write in the same clock, as the
        // flip-flops did.
        for (genvar e = 0; e < TE; e++) begin : g_lq
            (* ram_style = "distributed" *) logic [LRW-1:0] lq [0:LQ-1];
            always_ff @(posedge clk) if (!rst && e_lr_done[e]) lq[lq_w[e][$clog2(LQ)-1:0]] <= LRW'(e_lr_rec[e]);
            assign lq_head[e] = lr_rec_t'(lq[lq_r[e][$clog2(LQ)-1:0]]);
            assign lq_nonempty[e] = (lq_w[e] != lq_r[e]);
        end
        logic [EW-1:0] lsel; logic lany;
        always_comb begin
            lsel = '0; lany = 1'b0;
            for (int e = TE - 1; e >= 0; e--) if (lq_nonempty[e]) begin lsel = EW'(e); lany = 1'b1; end
        end
        always_ff @(posedge clk) begin
            lr_done <= 1'b0;
            if (rst) begin
                for (int e = 0; e < TE; e++) begin lq_w[e] <= '0; lq_r[e] <= '0; end
            end else begin
                for (int e = 0; e < TE; e++) if (e_lr_done[e]) lq_w[e] <= lq_w[e] + 1'b1;
                if (lany) begin lr_done <= 1'b1; lr_rec <= lq_head[lsel]; lq_r[lsel] <= lq_r[lsel] + 1'b1; end
            end
        end
    end
endmodule
