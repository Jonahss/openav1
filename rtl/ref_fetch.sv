// Reference fetch (stage 2a): reads the clamped reference region of one prediction unit from a reference picture in
// DDR (the DMA flush layout: one byte per sample, or 16-bit little-endian samples) through an AXI4 read master, and
// writes it into mc_filt's patch buffer.
//
// A request without the filter's margins (2026-12-05, K60-175, docs/mc-floor.md): a pass of mc_filt whose phase is 0
// copies its centre sample, so with req_trim_x the columns are [x0, x0 + 4 ngrp) (ngrp words a row, not ngrp + 2),
// and the row range [3, h + 3) is the unit's own rows. Clamping is the same: the region is clamped lane by lane.
//
// Request: list, plane geometry (base, stride, last column / row index of the plane), the unit's integer position
// (x0, y0: may lie outside the picture) and size (w, h <= 64). The region is rows [y0 - 3, y0 + h + 4) and columns
// [x0 - 3, x0 - 3 + 4 (ngrp + 2)), ngrp = ceil(w / 4) (mc_filt reads whole 4-sample words up to word ngrp + 1), with
// 7.11.3.4's clamping = edge replication: a row outside the picture is the nearest picture row, a column outside the
// nearest column. Per row: the clamped column range [cx_lo, cx_hi] is read as 64-byte INCR bursts (<= 16 beats, never
// across 4 KB) into a line buffer, then the patch words are written with each lane's column clamped into that range.
// Rows that clamp to the same picture row are read again (simple; bandwidth is not the limit in stage 2a).
//
// Pipelined rows (2026-11-03, docs/reference-prefetch.md step A). Three parts share a ring of RING line buffers:
//   - the address side walks the rows (clamp, row address, burst split) and issues a row's bursts as soon as a line
//     buffer is free, so up to RING rows are in flight ahead of the writer;
//   - the data side takes the read responses in order (one AXI ID, so the interconnect answers in order) into the
//     line buffer of the row they belong to;
//   - the writer produces the patch words of each completed row.
// A patch then costs about L + rows x max(beats, words) cycles instead of rows x (L + beats + words), L being the
// read latency the memory path shows: ~48 cycles through the U200's XDMA interconnect and DDR4 controller (measured
// 2026-11-02), which made the serial engine the inter frames' wall. Request, clamping, burst rules, the patch write
// port and `done` are unchanged; the simulation twin's memory answers in a few cycles, so the gain shows on the
// card and under tb/axi_mem.py's TS_AXI_LAT / TS_AXI_OUT.
//
// Handover between requests (2026-11-09, docs/reference-prefetch.md section 8, step C1). A request is accepted as soon
// as the address side is idle: the ring may still hold the previous request's rows and the writer may still be on
// them, so each row carries its request's geometry in its ring slot (s_*), set when the row takes the slot, and the
// writer / data side read it from the slot of the row they work on. The request names the patch buffer its rows go to
// (req_buf -> patch_buf with every write) and the writer takes a row only while that buffer is not being read
// (buf_busy, mc_filt's horizontal side): rows of the next-but-one strip wait in the ring until the run that read their
// buffer has finished. done pulses once per request, in order, at the last word of its last row; an empty request
// (no rows) is accepted only when nothing is outstanding, so its done cannot overtake another's.
//
// Chasing runs (2026-11-24, K60-94). Every request has a number (req_seq, returned with its rows as patch_seq), and
// mc_filt may run a request's patch while it is still being written (chase_v, chase_seq: the request its horizontal
// side is on). The writer then does not wait for that buffer with that request's rows; rows of any other request
// wait for the buffer as before.
//
// Four words a cycle (two since 2026-11-09, rung A of the 8-sample datapath; four since 2026-11-23, K60-87). The
// writer delivers the patch words of a row four at a time (words w4 .. w4 + patch_n on patch_dq, w4 a multiple of 4;
// the last write of a row carries what is left), and the address side takes two cycles a row instead of five: the row address is a running sum (the first row's by
// the multiply, then + stride whenever the clamped source row advances), so a row is its slot bookkeeping plus one
// cycle per burst.
//
// Eight words a cycle (HW8 = 1; 2026-12-01, K60-153). The writer was the pace of inter prediction on a 4K clip (a
// 64-wide row is 18 words: five clocks at four words). With HW8 it delivers eight words a clock (words w4 .. w4 +
// patch_n, w4 a multiple of 8): a row of a unit 16, 32, 64 wide takes 1, 2, 3 clocks. The 32 lanes are not 32 selects
// from the line buffer: lane L of a row (0 .. 71) is sample lead + clamp(L - nl, 0, nsamp - 1) of it, nl being the
// lanes left of the picture (3 - x0 when positive) and nsamp the samples read, so the lanes of an octet are 32
// consecutive samples from one shifter (four levels), with the first and the last sample of the row for the lanes
// that clamp. HW8 = 0 is the four-word writer, unchanged.
//
// Packed 10-bit pictures (PK10 = 1 and req_pk10; 2026-12-03, K60-164, docs/packed-ref.md). A picture row is whole
// beats of 51 samples (sample k of a beat at bits [10 k +: 10], bits 510 and 511 spare), so the stride the request
// names is the packed one. Column x is sample x mod 51 of beat floor(x / 51) of its row: the quotient of the row's
// first column comes from a multiply by 41,121 in A_PREP (exact for 16-bit x), its remainder in A_ADDR, and a row is
// one to three beats (lead <= 50, at most 76 samples). The line buffer keeps the beats as they came, as before; the
// writer's row is cut from them at 10 bits a sample, and the lead is in samples. PK10 = 0 builds none of it.
//
// 64 bytes a beat (2026-11-22, K60-37). The read channel is the DDR4 controller's own width and reference fetch has
// it to itself (the loaders keep the 64-bit channel). At 8 bytes a beat a 64-wide luma row was 10 to 11 beats and the
// data side set the pace of the whole prediction path once the block stage no longer idled (timeline of 2026-11-22:
// a patch of 71 rows ~890 clocks). A row is now 1 or 2 beats (3 or 4 with 16-bit samples); its lead bytes and beat
// count are worked out per row, since a stride is a multiple of 8 but not always of 64. The writer (two words a
// cycle) is the fetch's pace again: measured on the crop clip, 542 clocks a patch against 628, the frame 8.8 % shorter.
module ref_fetch #(
    parameter int PW = 12,
    parameter int RING = 16,                              // line buffers = rows in flight ahead of the writer
    parameter int HW8 = 0,                                // 1: the writer delivers eight patch words a cycle (K60-153); 0: four
    parameter int PK10 = 0                                // 1: reads packed 10-bit pictures too (req_pk10, K60-164); 0: req_pk10 is ignored
) (
    input  logic          clk,
    input  logic          rst,
    // ---- request (accepted when req_ready) ----
    input  logic          req_valid,
    output logic          req_ready,
    input  logic          req_lst,
    input  logic          req_fmt16,            // 16-bit samples in memory (else one byte each)
    input  logic          req_pk10,             // with req_fmt16 in a PK10 build: the picture is stored packed, 51 10-bit samples a 64-byte beat (docs/packed-ref.md)
    input  logic [39:0]   req_base,             // plane base (8-aligned)
    input  logic [31:0]   req_stride,           // plane stride in bytes (multiple of 8)
    input  logic [15:0]   req_lastx,            // last sample column of the plane (((RefUpscaledWidth + subX) >> subX) - 1)
    input  logic [15:0]   req_lasty,            // last sample row
    input  logic signed [16:0] req_x0,          // unit position, integer samples (unscaled: startX >> 10)
    input  logic signed [16:0] req_y0,
    input  logic [6:0]    req_w,                // 2 .. 64
    input  logic [6:0]    req_h,
    input  logic [6:0]    req_r_lo,             // patch rows [r_lo, r_hi) to produce; r_hi = 0: all h + 7 rows
    input  logic [6:0]    req_r_hi,
    input  logic          req_trim_x,           // the region starts at column x0 and is ngrp words wide (mc_filt trim[0]); else x0 - 3 and ngrp + 2
    input  logic          req_buf,              // the patch buffer the rows go to (named with every patch write)
    input  logic [2:0]    req_seq,              // the request's sequence number (returned with its rows: patch_seq)
    input  logic          chase_v,              // mc_filt's horizontal side is on a chasing run of request chase_seq: that request's rows
    input  logic [2:0]    chase_seq,            //   may be written into the buffer it reads (K60-94); any other row waits for the buffer as before
    input  logic [1:0]    buf_busy,             // per patch buffer: being read (mc_filt h_buf_busy); the writer waits for it
    output logic          done,                 // 1-cycle pulse: the patch is complete (one per request, in order)
    output logic          err,                  // sticky: a read response other than OKAY
    output logic [5:0]    perf_flags,           // for recon_top's counters: {engine idle, writer waits for its patch buffer, waiting for data, writer busy, ring full, address side idle}
    // ---- AXI4 read master ----
    output logic [39:0]   m_axi_araddr,
    output logic [7:0]    m_axi_arlen,
    output logic [2:0]    m_axi_arsize,
    output logic [1:0]    m_axi_arburst,
    output logic [3:0]    m_axi_arcache,
    output logic [2:0]    m_axi_arprot,
    output logic          m_axi_arvalid,
    input  logic          m_axi_arready,
    input  logic [511:0]  m_axi_rdata,          // 64 bytes a beat (2026-11-22: the DDR4 controller's own width; 8 bytes a beat set the fetch's pace)
    input  logic [1:0]    m_axi_rresp,
    input  logic          m_axi_rlast,
    input  logic          m_axi_rvalid,
    output logic          m_axi_rready,
    // ---- patch write (mc_filt) ----
    output logic          patch_we,
    output logic          patch_buf,
    output logic          patch_list,
    output logic [2:0]    patch_seq,
    output logic [6:0]    patch_row,
    output logic [4:0]    patch_w4,
    output logic [((HW8 != 0) ? 3 : 2)-1:0] patch_n,   // words written - 1 (patch_w4 is a multiple of 4; HW8: of 8)
    output logic [((HW8 != 0) ? 32 : 16)*PW-1:0] patch_dq   // words patch_w4 .. patch_w4 + patch_n, the first in the low bits
);
    // line buffer samples. A beat goes in as it comes, lane k of the row's beat b at sample 64 b + k (32 b + k with
    // 16-bit samples): every entry has one source lane and the row's lead is added where the writer reads. (Moving each
    // beat down by the lead on the way in gave every entry a 64-way source select: its out-of-context synthesis had not
    // finished after 2 h 46 min, 2026-11-22.) A row is at most 63 + 76 bytes = 3 beats, or 62 + 152 = 4 beats of 32.
    localparam int LINE = 192;
    localparam int NWC = (HW8 != 0) ? 8 : 4;              // patch words a cycle
    localparam int NWW = $clog2(NWC);
    localparam int SW = (RING > 1) ? $clog2(RING) : 1;    // ring slot index
    localparam int CW = $clog2(RING + 1);                 // ring occupancy counters, 0 .. RING

    // request copy (per patch)
    logic        q_lst, q_fmt16, q_buf;
    logic        q_pk;                                    // the request's picture is packed (PK10 builds; else constant 0)
    logic [15:0] pk_q;                                    // packed: floor(cx_lo / 51), the beat of the row its first column is in
    logic [5:0]  q_plead;                                 // packed: cx_lo mod 51, the samples before it in that beat
    logic [39:0] q_base;
    logic [31:0] q_stride;
    logic [15:0] q_lasty;
    logic [4:0]  q_nw;                                    // patch words per row = ngrp + 2 (req_trim_x: ngrp)
    logic [6:0]  q_nrow;                                  // last row + 1
    logic [15:0] cx_lo, cx_hi;                            // clamped column range of the region
    logic [15:0] nsamp;                                   // cx_hi - cx_lo + 1: samples per row

    // ---- address side ----
    typedef enum logic [2:0] {A_IDLE, A_PREP, A_ADDR, A_ROW, A_AR} ast_t;
    ast_t ast;
    logic [6:0]  r_ar;                                    // row whose bursts are being issued
    logic [15:0] src_y;                                   // clamped source row of the request's first row
    logic signed [17:0] yy_cur;                           // unclamped source row of row r_ar
    logic [39:0] mul;                                     // src_y * stride (the address is 40 bits)
    logic [39:0] row_a;                                   // address of the first wanted byte of row r_ar
    logic [15:0] q_nbytes;                                // bytes per row of the request
    logic [5:0]  lead_c;                                  // row r_ar: bytes before the first wanted byte in its first beat
    logic [15:0] beats_c;                                 // and its beats (per row: a stride need not be a multiple of 64)
    logic [39:0] cur_addr;
    logic [15:0] beats_left;                              // beats of the row still to issue
    logic [SW-1:0] slot_ar;                               // line buffer the row being issued was given

    // ---- ring ----
    // one packed row a slot, each written by a process of its own and read through the slot select first, then the
    // lanes: as a three-dimensional array Vivado took it for a RAM with one write port a lane (Synth 8-11357) and its
    // elaboration alone ran 42 minutes and 40 GB (2026-11-22)
    logic [4*512-1:0] row_raw;                            // the writer's row as it arrived: beats 0 .. 3 (g_beat)
    logic w_fmt16, w_pk;                                  // ... and its sample format
    logic [LINE*PW-1:0] row_w;                            // the writer's row
    logic [5:0]  row_lead  [0:RING-1];                    // per slot: bytes before the first wanted byte in the row's first beat
    logic [15:0] row_beats [0:RING-1];                    // per slot: beats of the row
    logic [CW-1:0] rows_alloc;                            // rows issued and not yet written: ring occupancy
    logic [CW-1:0] rows_ready;                            // rows fully received and not yet taken by the writer
    // per slot: the row's request geometry (rows of consecutive requests share the ring)
    logic        s_fmt16 [0:RING-1];
    logic        s_pk    [0:RING-1];
    logic        s_lst   [0:RING-1];
    logic        s_buf   [0:RING-1];
    logic [2:0]  s_seq   [0:RING-1];
    logic [2:0]  q_seq, w_seq;
    logic        s_last  [0:RING-1];                      // the request's last row: its last word pulses done
    // (the lanes' own geometry, per request, per slot and for the writer's row, is with the lane select: g_w4 / g_w8)
    logic [4:0]  s_nw    [0:RING-1];
    logic [6:0]  s_row   [0:RING-1];

    // ---- data side ----
    logic [SW-1:0] slot_rx;                               // line buffer of the row being received
    logic [15:0] beats_rx;                                // beats received of that row

    // ---- writer ----
    logic        wr_busy;
    logic [SW-1:0] slot_wr;
    logic [4:0]  w4;                                      // patch word being written
    logic        w_lst, w_buf, w_last;                    // the row's geometry, copied from its slot when the writer takes it
    logic [5:0]  w_lead;                                  // samples before the first wanted one in the row's line buffer
    logic [4:0]  w_nw;
    logic [6:0]  w_row;                                   // patch row being written

    // the request's first column + 3 (the lanes below count from x0 - 3)
    logic signed [16:0] req_xe;
    assign req_xe = req_x0 + (req_trim_x ? 17'sd3 : 17'sd0);
    function automatic logic [15:0] clip_col(input logic signed [17:0] c, input logic [15:0] last);
        if (c < 18'sd0) return 16'd0;
        if (c > 18'(signed'({2'b0, last}))) return last;
        return 16'(c);
    endfunction
    function automatic logic [SW-1:0] slot_next(input logic [SW-1:0] s);
        return (int'(s) == RING - 1) ? SW'(0) : SW'(s + 1'b1);
    endfunction

    // events
    logic accept, alloc, rx_beat, rx_last, wr_take, wr_last;
    logic        head_busy;                               // the head row's buffer is being read by a run of another request
    // the row the writer takes next: the head row, or the one behind it while the head row's last words are being
    // written (the take then falls in the row's last clock: until 2026-11-25 every row cost a clock in which nothing
    // was written, 298 of the 1,476 writer clocks of a compound 64 x 64 block; K60-94)
    logic [SW-1:0] slot_tk;
    assign slot_tk = wr_busy ? slot_next(slot_wr) : slot_wr;
    assign head_busy = buf_busy[s_buf[slot_tk]] && !(chase_v && (chase_seq == s_seq[slot_tk]));
    // observability: recon_top's B_MC_FETCH heartbeat and tb/test_dec_top.py print `st` as a number
    logic [7:0] st;
    assign st = {wr_busy, 4'(rows_alloc), 3'(ast)};
    assign perf_flags = {(ast == A_IDLE) && (rows_alloc == CW'(0)) && !wr_busy,
                         (!wr_busy || wr_last) && (rows_ready != CW'(0)) && head_busy,
                         !wr_busy && (rows_alloc != CW'(0)) && (rows_ready == CW'(0)),
                         wr_busy,
                         (ast == A_ROW) && !(rows_alloc < CW'(RING)),
                         ast == A_IDLE};

    assign accept  = (ast == A_IDLE) && req_valid && req_ready;
    assign rx_beat = m_axi_rvalid && m_axi_rready;
    assign rx_last = rx_beat && (beats_rx == row_beats[slot_rx] - 16'd1);           // the row's last beat
    assign wr_take = (!wr_busy || wr_last) && (rows_ready != CW'(0)) && !head_busy;                  // the head row's buffer is free to write (or read by its own run)
    assign wr_last = wr_busy && (6'(w4) + 6'(NWC) >= 6'(w_nw));                    // the row's last word(s): its slot is free

    // a request with rows is accepted whenever the address side is idle; an empty one only when nothing is outstanding
    logic req_empty;
    assign req_empty = !(req_r_lo < ((req_r_hi == 7'd0) ? req_h + 7'd7 : req_r_hi));
    assign req_ready = (ast == A_IDLE) && (!req_empty || (!wr_busy && (rows_alloc == CW'(0))));
    assign m_axi_arsize  = 3'b110;                        // 64 bytes
    // packed: the lead is in samples and the same for every row of the request (a row starts on a beat); one beat per
    // 51 samples from the beat's first
    logic [7:0] pk_span;
    assign pk_span = 8'(q_plead) + 8'(nsamp);             // <= 50 + 76
    assign lead_c  = q_pk ? q_plead : row_a[5:0];
    assign beats_c = q_pk ? ((pk_span > 8'd102) ? 16'd3 : (pk_span > 8'd51) ? 16'd2 : 16'd1)
                          : 16'((16'(row_a[5:0]) + q_nbytes + 16'd63) >> 6);
    assign m_axi_arburst = 2'b01;                         // INCR
    assign m_axi_arcache = 4'b0011;
    assign m_axi_arprot  = 3'b000;
    assign m_axi_araddr  = cur_addr;
    assign m_axi_arvalid = (ast == A_AR);
    assign m_axi_rready  = 1'b1;                          // every response belongs to a row that owns a line buffer

    // burst length: <= 16 beats, <= beats_left, never across a 4 KB boundary
    logic [4:0] burst_len;
    logic [9:0] to4k;
    assign to4k = 10'((13'd4096 - 13'(cur_addr[11:0])) >> 6);
    always_comb begin
        burst_len = 5'd16;
        if (beats_left < 16'(burst_len)) burst_len = 5'(beats_left);
        if (to4k < 10'(burst_len)) burst_len = 5'(to4k);
    end
    assign m_axi_arlen = 8'(burst_len - 5'd1);
    // the row takes its line buffer: from A_ROW, or in the clock the row before it has its last burst accepted, so
    // that a patch's rows are asked for one a clock (K60-94; until then A_ROW and A_AR alternated: a row every 2 clocks)
    assign alloc   = ((ast == A_ROW) || ((ast == A_AR) && m_axi_arready && (beats_left == 16'(burst_len)) && (r_ar != q_nrow))) && (rows_alloc < CW'(RING));

    // patch word lanes: column of lane l clamped into the region's range, read from the row's line buffer
    logic [4*NWC*PW-1:0] word_d;                          // words w4 (lanes 0 .. 3) .. w4 + 3 (lanes 12 .. 15); HW8: .. w4 + 7 (lanes 28 .. 31)
    logic [5:0] w_left;                                   // words of the row from w4 on
    assign w_left = 6'(w_nw) - 6'(w4);
    if (HW8 == 0) begin : g_w4
        // the request's position and plane width, per request, per slot and for the row the writer is on
        logic [15:0] q_lastx;
        logic signed [16:0] q_x0;
        logic [7:0]  s_cxlo  [0:RING-1];                  // low byte of the row's first column: all the lane select reads
        logic [15:0] s_lastx [0:RING-1];
        logic signed [16:0] s_x0 [0:RING-1];
        logic [7:0]  w_cxlo; logic [15:0] w_lastx;
        logic signed [16:0] w_x0;
        always_ff @(posedge clk) begin
            if (!rst && accept) begin q_lastx <= req_lastx; q_x0 <= req_xe; end
            if (!rst && alloc) begin s_cxlo[slot_ar] <= cx_lo[7:0]; s_x0[slot_ar] <= q_x0; s_lastx[slot_ar] <= q_lastx; end
            if (!rst && wr_take) begin w_x0 <= s_x0[slot_tk]; w_lastx <= s_lastx[slot_tk]; w_cxlo <= s_cxlo[slot_tk]; end
        end
        always_comb begin
            for (int l = 0; l < 16; l++) begin
                logic signed [17:0] col;
                logic [15:0] cl;
                logic [7:0] cc;                           // a row holds at most 192 samples
                col = 18'(w_x0) - 18'sd3 + 18'(signed'({13'd0, w4})) * 18'sd4 + 18'(l);
                cl = clip_col(col, w_lastx);
                cc = cl[7:0] - w_cxlo + 8'(w_lead);
                word_d[l*PW +: PW] = row_w[32'(cc)*PW +: PW];
            end
        end
    end else begin : g_w8
        // Lane L = 4 w4 + l of the row is column x0 - 3 + L clamped into [0, lastx], i.e. sample
        // lead + clamp(L - nl, 0, nsamp - 1) of the line buffer: nl = max(0, 3 - x0) lanes lie left of the picture (then
        // the region read starts at column 0), and the region is nsamp samples (the lanes from nl + nsamp on lie right
        // of the picture). Both are the request's; they go to the row's slot with its other geometry.
        logic [6:0] q_nl;                                 // capped at 127: more than the 72 lanes of a row
        logic [6:0] s_nl  [0:RING-1];
        logic [6:0] s_ns1 [0:RING-1];                     // nsamp - 1 (a row is at most 72 samples)
        logic [7:0] w_shb;                                // the shift of octet 0: lead + 32 - nl, modulo 256 (see shb)
        logic [6:0] w_nl;
        logic [7:0] w_nr;                                 // nl + nsamp: the first lane right of the picture
        logic [7:0] w_li;                                 // the row's last sample in the line buffer: lead + nsamp - 1
        logic [5:0] tk_lead;                              // samples before the first wanted one in the row being taken (w_lead's next value)
        assign tk_lead = (s_fmt16[slot_tk] && !s_pk[slot_tk]) ? {1'b0, row_lead[slot_tk][5:1]} : row_lead[slot_tk];
        always_ff @(posedge clk) begin
            if (!rst && accept) q_nl <= (req_xe >= 17'sd3) ? 7'd0 : (req_xe < -17'sd124) ? 7'd127 : 7'(17'sd3 - req_xe);
            if (!rst && alloc) begin s_nl[slot_ar] <= q_nl; s_ns1[slot_ar] <= 7'(nsamp - 16'd1); end
            if (!rst && wr_take) begin
                w_shb <= 8'(tk_lead) + 8'd32 - 8'(s_nl[slot_tk]);
                w_nl <= s_nl[slot_tk];
                w_nr <= 8'(s_nl[slot_tk]) + 8'(s_ns1[slot_tk]) + 8'd1;
                w_li <= 8'(tk_lead) + 8'(s_ns1[slot_tk]);
            end
        end
        // The octet's 32 lanes that do not clamp are consecutive samples: lane l is sample shb + l of the line buffer
        // with 32 samples put before it (so the shift is never negative where a lane uses it: such a lane has
        // 32 o + l >= nl, hence shb = lead + 32 - nl + 32 o >= 1, and shb <= 63 + 32 + 64). Four levels: 64s, 16s, 4s, 1s.
        logic [7:0] shb;
        logic signed [8:0] nlo, nro;                      // lanes of this octet left of the picture; its first lane right of it
        logic [(32+LINE)*PW-1:0] ext;
        logic [95*PW-1:0] s1;
        logic [47*PW-1:0] s2;
        logic [35*PW-1:0] s3;
        logic [32*PW-1:0] s4;
        logic [PW-1:0] first, last;
        assign shb = w_shb + {1'b0, w4[4:3], 5'd0};
        assign nlo = 9'(signed'({2'b00, w_nl})) - 9'(signed'({2'b00, w4[4:3], 5'd0}));
        assign nro = 9'(signed'({1'b0, w_nr})) - 9'(signed'({2'b00, w4[4:3], 5'd0}));
        assign ext = {row_w, {(32*PW){1'b0}}};
        assign first = row_w[32'(w_lead)*PW +: PW];
        assign last = row_w[32'(w_li)*PW +: PW];
        always_comb begin
            for (int k = 0; k < 95; k++)
                case (shb[7:6])
                    2'd0: s1[k*PW +: PW] = ext[k*PW +: PW];
                    2'd1: s1[k*PW +: PW] = ext[(k + 64)*PW +: PW];
                    default: s1[k*PW +: PW] = ext[(k + 128)*PW +: PW];
                endcase
            for (int k = 0; k < 47; k++)
                case (shb[5:4])
                    2'd0: s2[k*PW +: PW] = s1[k*PW +: PW];
                    2'd1: s2[k*PW +: PW] = s1[(k + 16)*PW +: PW];
                    2'd2: s2[k*PW +: PW] = s1[(k + 32)*PW +: PW];
                    default: s2[k*PW +: PW] = s1[(k + 48)*PW +: PW];
                endcase
            for (int k = 0; k < 35; k++)
                case (shb[3:2])
                    2'd0: s3[k*PW +: PW] = s2[k*PW +: PW];
                    2'd1: s3[k*PW +: PW] = s2[(k + 4)*PW +: PW];
                    2'd2: s3[k*PW +: PW] = s2[(k + 8)*PW +: PW];
                    default: s3[k*PW +: PW] = s2[(k + 12)*PW +: PW];
                endcase
            for (int k = 0; k < 32; k++)
                case (shb[1:0])
                    2'd0: s4[k*PW +: PW] = s3[k*PW +: PW];
                    2'd1: s4[k*PW +: PW] = s3[(k + 1)*PW +: PW];
                    2'd2: s4[k*PW +: PW] = s3[(k + 2)*PW +: PW];
                    default: s4[k*PW +: PW] = s3[(k + 3)*PW +: PW];
                endcase
            for (int l = 0; l < 32; l++)
                word_d[l*PW +: PW] = (nlo > 9'(l)) ? first : (nro <= 9'(l)) ? last : s4[l*PW +: PW];
        end
    end
    // sample i of the row: byte i, or the 16-bit word i (a 16-bit row is four beats = 128 samples at most), or of a
    // packed row the 10 bits of sample i mod 51 in beat i / 51 (three beats = 153 samples at most)
    always_comb begin
        for (int i = 0; i < LINE; i++) begin
            if (w_pk) row_w[i*PW +: PW] = (i < 153) ? PW'(row_raw[((i < 153) ? (i / 51) * 512 + (i % 51) * 10 : 0) +: 10]) : PW'(0);
            else if (w_fmt16) row_w[i*PW +: PW] = (i < 128) ? PW'(row_raw[(i & 127)*16 +: 16]) : PW'(0);
            else row_w[i*PW +: PW] = PW'(row_raw[i*8 +: 8]);
        end
    end
    assign patch_dq = word_d;
    assign patch_n = (w_left >= 6'(NWC)) ? '1 : NWW'(w_left - 6'd1);
    assign patch_buf = w_buf;
    assign patch_list = w_lst;
    assign patch_seq = w_seq;
    assign patch_row = w_row;
    assign patch_w4 = w4;
    assign patch_we = wr_busy;

    // done: an empty request (no rows to produce) or the last word of the last row; err: sticky on a bad response
    logic empty_req;
    assign empty_req = accept && req_empty;
    always_ff @(posedge clk) done <= !rst && (empty_req || (wr_last && w_last));
    always_ff @(posedge clk) if (rst) err <= 1'b0; else if (rx_beat && m_axi_rresp != 2'b00) err <= 1'b1;

    // ---- address side ----
    always_ff @(posedge clk) begin
        if (rst) begin
            ast <= A_IDLE; slot_ar <= SW'(0);
        end else case (ast)
            A_IDLE: if (req_valid && req_ready) begin
                logic [4:0] nw;
                logic [6:0] nrow;
                logic signed [17:0] yy;
                nw = 5'((req_w + 7'd3) >> 2) + (req_trim_x ? 5'd0 : 5'd2);
                nrow = (req_r_hi == 7'd0) ? req_h + 7'd7 : req_r_hi;
                yy = 18'(req_y0) - 18'sd3 + 18'(signed'({11'd0, req_r_lo}));
                q_pk <= (PK10 != 0) && req_pk10 && req_fmt16;
                q_lst <= req_lst; q_fmt16 <= req_fmt16; q_buf <= req_buf; q_seq <= req_seq; q_base <= req_base; q_stride <= req_stride;
                q_lasty <= req_lasty;
                q_nw <= nw; q_nrow <= nrow;
                cx_lo <= clip_col(18'(req_xe) - 18'sd3, req_lastx);
                cx_hi <= clip_col(18'(req_xe) - 18'sd3 + 18'(signed'({13'd0, nw})) * 18'sd4 - 18'sd1, req_lastx);
                r_ar <= req_r_lo; yy_cur <= yy; src_y <= clip_col(yy, req_lasty);
                if (req_r_lo < nrow) ast <= A_PREP;                           // else: nothing to produce, done pulses
            end
            A_PREP: begin                                                     // the first row's address: the multiply
                nsamp <= cx_hi - cx_lo + 16'd1;
                mul <= 40'(48'(src_y) * 48'(q_stride));
                pk_q <= (PK10 != 0) ? 16'((32'(cx_lo) * 32'd41121) >> 21) : 16'd0;   // floor(cx_lo / 51), exact for every 16-bit value (51 x 41,121 = 2^21 + 19)
                ast <= A_ADDR;
            end
            A_ADDR: begin
                logic [39:0] a_lo;
                a_lo = q_base + mul + (q_pk ? {18'd0, pk_q, 6'd0} : q_fmt16 ? {23'd0, cx_lo, 1'b0} : {24'd0, cx_lo});
                q_plead <= 6'(cx_lo - 16'(pk_q * 16'd51));
                q_nbytes <= q_fmt16 ? {nsamp[14:0], 1'b0} : nsamp;
                row_a <= a_lo;
                ast <= A_ROW;
            end
            A_ROW: if (alloc) ast <= A_AR;                                    // (the row's registers: the alloc block below)
            A_AR: if (m_axi_arready) begin
                if (beats_left == 16'(burst_len)) begin                       // the row's last burst
                    if (r_ar == q_nrow) ast <= A_IDLE;                        // all rows issued: the writer finishes the patch
                    else if (!alloc) ast <= A_ROW;                            // no line buffer free for the next row
                end else begin
                    cur_addr <= cur_addr + 40'(burst_len) * 40'd64;
                    beats_left <= beats_left - 16'(burst_len);
                end
            end
            default: ast <= A_IDLE;
        endcase
        if (!rst && alloc) begin                                              // row r_ar takes line buffer slot_ar; r_ar is then the next row
            cur_addr <= {row_a[39:6], 6'b000000};
            beats_left <= beats_c;
            row_lead[slot_ar] <= lead_c;
            row_beats[slot_ar] <= beats_c;
            s_fmt16[slot_ar] <= q_fmt16; s_pk[slot_ar] <= q_pk;
            s_nw[slot_ar] <= q_nw; s_lst[slot_ar] <= q_lst; s_buf[slot_ar] <= q_buf; s_seq[slot_ar] <= q_seq;
            s_row[slot_ar] <= r_ar; s_last[slot_ar] <= (r_ar == q_nrow - 7'd1);
            slot_ar <= slot_next(slot_ar);
            r_ar <= r_ar + 7'd1; yy_cur <= yy_cur + 18'sd1;
            // the next row's clamped source row is one further down unless this one or the next clamps
            if (yy_cur >= 18'sd0 && yy_cur < 18'(signed'({2'b0, q_lasty}))) row_a <= row_a + 40'(q_stride);
        end
    end

    // ---- data side: responses in order into the line buffer of the row they belong to ----
    always_ff @(posedge clk) begin
        if (rst) begin
            slot_rx <= SW'(0); beats_rx <= 16'd0;
        end else if (rx_beat) begin
            beats_rx <= beats_rx + 16'd1;
            if (rx_last) begin
                slot_rx <= slot_next(slot_rx); beats_rx <= 16'd0;
            end
        end
    end

    // The ring keeps a row as it arrived: beat b of the row in slot s is word s of memory b (512 bits, distributed RAM:
    // 16 words deep, read without a clock by the writer's slot), and the samples are cut from the beats on the way out
    // (row_w). Until 2026-11-30 every slot was 2,304 flip-flops with the format applied on the way in: 36,864
    // flip-flops and a 16:1 select of 2,304 bits a fetcher, two fetchers a reconstruction stage (K60-134), and write
    // enables with 11 ns of wire to them (u200-k4fl90-4045218 missed 90 MHz there, K60-102; congestion census of
    // 2026-11-29, item 4). The beat is registered first (rd_q) and so are each memory's enable and address (we_q,
    // wa_q); the row counts as received a clock later (rx_last_q).
    logic [511:0] rd_q;
    logic         rx_last_q;
    always_ff @(posedge clk) begin
        rd_q <= m_axi_rdata;
        rx_last_q <= !rst && rx_last;
    end
    for (genvar gb = 0; gb < 4; gb++) begin : g_beat
        (* ram_style = "distributed" *) logic [511:0] mem [RING];
        logic          we_q;
        logic [SW-1:0] wa_q;
        always_ff @(posedge clk) begin
            we_q <= !rst && rx_beat && beats_rx[1:0] == 2'(gb);
            wa_q <= slot_rx;
        end
        always_ff @(posedge clk) if (we_q) mem[wa_q] <= rd_q;
        assign row_raw[gb*512 +: 512] = mem[slot_wr];
    end

    // ---- writer: the patch words of each completed row, in row order ----
    always_ff @(posedge clk) begin
        if (rst) begin
            wr_busy <= 1'b0; slot_wr <= SW'(0); w4 <= 5'd0; w_row <= 7'd0;
        end else begin
            if (wr_take) begin
                wr_busy <= 1'b1; w4 <= 5'd0; slot_wr <= slot_tk;
                w_lst <= s_lst[slot_tk]; w_buf <= s_buf[slot_tk]; w_seq <= s_seq[slot_tk]; w_last <= s_last[slot_tk]; w_row <= s_row[slot_tk];
                w_nw <= s_nw[slot_tk];
                w_lead <= (s_fmt16[slot_tk] && !s_pk[slot_tk]) ? {1'b0, row_lead[slot_tk][5:1]} : row_lead[slot_tk];
                w_fmt16 <= s_fmt16[slot_tk]; w_pk <= s_pk[slot_tk];
            end else if (wr_busy) begin
                if (wr_last) begin
                    wr_busy <= 1'b0; slot_wr <= slot_next(slot_wr);
                end else w4 <= w4 + 5'(NWC);
            end
        end
    end

    // ---- ring accounting ----
    always_ff @(posedge clk) begin
        if (rst) begin
            rows_alloc <= CW'(0); rows_ready <= CW'(0);
        end else begin
            rows_alloc <= rows_alloc + CW'(alloc) - CW'(wr_last);
            rows_ready <= rows_ready + CW'(rx_last_q) - CW'(wr_take);
        end
    end
endmodule
