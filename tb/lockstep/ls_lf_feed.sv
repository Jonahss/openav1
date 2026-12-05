// Lock-step bench of lf_feed against its form at an earlier commit (tools/lockstep.sh): both take the same random
// bands (1 .. 32 block rows, 1 .. 40 columns, now and then 1024), random mode info, transform sizes and samples every
// clock, a taker that is ready at a random rate drawn per band; every output is compared every clock.
module ls_lf_feed
  import blk_tables_pkg::*;
  import tx_tables_pkg::*;
  import syn_pkg::*;
;
    localparam int CW = 10;
    logic clk = 1'b0, rst = 1'b1;
    always #5 clk = ~clk;
    hdr_t hdr; lf_hdr_t lh; logic [1:0] plane; logic band_start; logic [MIW-1:0] row0; logic [5:0] n_blk; logic [CW:0] n_col;
    mi_lf_t rd_info; logic [4:0] txr_sz; logic [191:0] bk_data; logic in_ready;
    typedef struct packed {
        logic busy; logic [MIW-1:0] rd_row, rd_col; logic [1:0] txr_plane; logic [MIW-1:0] txr_row, txr_col;
        logic bk_re; logic [5:0] bk_row; logic [CW-1:0] bk_col; logic in_valid; logic [191:0] in_blk; logic [29:0] in_vpar, in_hpar;
    } out_t;
    out_t n, o;
    lf_feed u_n (.clk, .rst, .hdr, .lh, .plane, .band_start, .row0, .n_blk, .n_col, .busy(n.busy), .rd_row(n.rd_row), .rd_col(n.rd_col), .rd_info,
                 .txr_plane(n.txr_plane), .txr_row(n.txr_row), .txr_col(n.txr_col), .txr_sz, .bk_re(n.bk_re), .bk_row(n.bk_row), .bk_col(n.bk_col),
                 .bk_data, .in_valid(n.in_valid), .in_ready, .in_blk(n.in_blk), .in_vpar(n.in_vpar), .in_hpar(n.in_hpar));
    lf_feed_ref u_o (.clk, .rst, .hdr, .lh, .plane, .band_start, .row0, .n_blk, .n_col, .busy(o.busy), .rd_row(o.rd_row), .rd_col(o.rd_col), .rd_info,
                 .txr_plane(o.txr_plane), .txr_row(o.txr_row), .txr_col(o.txr_col), .txr_sz, .bk_re(o.bk_re), .bk_row(o.bk_row), .bk_col(o.bk_col),
                 .bk_data, .in_valid(o.in_valid), .in_ready, .in_blk(o.in_blk), .in_vpar(o.in_vpar), .in_hpar(o.in_hpar));
    function automatic logic [4095:0] rnd();
        for (int i = 0; i < 128; i++) rnd[32*i +: 32] = $urandom;
    endfunction
    int unsigned seed, clocks, t, bands, pops, tops, rdy_pct, gap;
    logic [4095:0] r;
    initial begin
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        if (!$value$plusargs("clocks=%d", clocks)) clocks = 2000000;
        void'($urandom(seed));
        band_start = 1'b0; in_ready = 1'b0; plane = '0; row0 = '0; n_blk = 6'd1; n_col = '0; n_col[0] = 1'b1; rdy_pct = 100; gap = 0;
        hdr = hdr_t'(rnd()); lh = lf_hdr_t'(rnd()); rd_info = '0; txr_sz = '0; bk_data = '0;
        repeat (4) @(posedge clk);
        rst <= 1'b0;
        for (t = 0; t < clocks; t++) begin
            @(posedge clk);
            if (n !== o) begin
                $display("LOCKSTEP FAIL lf_feed seed %0d clock %0d band %0d: new %h, reference %h", seed, t, bands, n, o);
                $fatal(1, "outputs differ");
            end
            if (n.in_valid && in_ready) begin pops++; if (n.in_hpar[29]) tops++; end
            r = rnd();
            rd_info <= mi_lf_t'(r[0 +: $bits(mi_lf_t)]); txr_sz <= r[200 +: 5]; bk_data <= r[300 +: 192];
            in_ready <= (r[500 +: 7] % 100) < 7'(rdy_pct);
            band_start <= 1'b0;
            if (!n.busy && !band_start) begin
                if (gap != 0) gap--;
                else begin
                    band_start <= 1'b1; bands++;
                    case (r[600 +: 3])                                  // short bands often: a column's first block is its last
                        3'd0, 3'd1: n_blk <= 6'd1;
                        3'd2: n_blk <= 6'd2;
                        3'd3: n_blk <= 6'd3;
                        3'd4: n_blk <= 6'd32;
                        default: n_blk <= 6'd1 + 6'(r[610 +: 5]);
                    endcase
                    if (r[620 +: 6] == 6'd0) n_col <= (CW+1)'(1024);
                    else n_col <= (CW+1)'(1) + (CW+1)'(r[630 +: 6] % 40);
                    row0 <= MIW'(r[640 +: 6]) << 4; plane <= 2'(r[650 +: 2] % 3);
                    case (r[660 +: 2]) 2'd0: rdy_pct = 100; 2'd1: rdy_pct = 70; 2'd2: rdy_pct = 30; default: rdy_pct = 5; endcase
                    gap = r[670 +: 2];
                    if (r[680 +: 3] == 3'd0) begin hdr <= hdr_t'(r[1000 +: 2000]); lh <= lf_hdr_t'(r[3000 +: 1000]); end
                    if (r[690 +: 7] == 7'd0) begin rst <= 1'b1; band_start <= 1'b0; end     // a reset between bands: the first band after it
                end
            end
            if (rst) rst <= 1'b0;
        end
        $display("LOCKSTEP OK lf_feed seed %0d: %0d clocks, %0d bands, %0d blocks out, %0d with a top edge applied, every output equal every clock", seed, clocks, bands, pops, tops);
        $finish;
    end
endmodule
