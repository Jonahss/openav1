// Lock-step bench of lf_stream against its form at an earlier commit (tools/lockstep.sh): both take the same random
// pictures (bands of 1 .. 32 block rows, short ones often; 1 .. 12 columns), random blocks and edge strengths, input
// valid and output ready at random rates drawn per band (also a full-rate input against a slow taker); every output
// is compared every clock. Half the bands carry nearly flat samples (a level drawn per band, plus 0 or 1), so that the
// wide filters' flatness tests pass and samples three blocks from an edge reach the outputs. +define+LS_CHROMA builds the chroma-only stage (LUMA = 0).
module ls_lf_stream;
`ifdef LS_CHROMA
    localparam int LUMA = 0;
`else
    localparam int LUMA = 1;
`endif
    localparam int CW = 10;
    logic clk = 1'b0, rst = 1'b1;
    always #5 clk = ~clk;
    logic [3:0] bit_depth; logic chroma, band_start; logic [5:0] n_blk; logic [CW:0] n_col; logic first_band, last_band;
    logic in_valid; logic [191:0] in_blk; logic [29:0] in_vpar, in_hpar; logic out_ready;
    typedef struct packed {
        logic busy, band_done, in_ready, out_valid; logic [191:0] out_blk; logic [CW-1:0] out_col; logic signed [6:0] out_row;
    } out_t;
    out_t n, o;
    lf_stream #(.LUMA(LUMA)) u_n (.clk, .rst, .bit_depth, .chroma, .band_start, .n_blk, .n_col, .first_band, .last_band, .busy(n.busy),
                 .band_done(n.band_done), .in_valid, .in_ready(n.in_ready), .in_blk, .in_vpar, .in_hpar, .out_valid(n.out_valid), .out_ready,
                 .out_blk(n.out_blk), .out_col(n.out_col), .out_row(n.out_row));
    lf_stream_ref #(.LUMA(LUMA)) u_o (.clk, .rst, .bit_depth, .chroma, .band_start, .n_blk, .n_col, .first_band, .last_band, .busy(o.busy),
                 .band_done(o.band_done), .in_valid, .in_ready(o.in_ready), .in_blk, .in_vpar, .in_hpar, .out_valid(o.out_valid), .out_ready,
                 .out_blk(o.out_blk), .out_col(o.out_col), .out_row(o.out_row));
    function automatic logic [1023:0] rnd();
        for (int i = 0; i < 32; i++) rnd[32*i +: 32] = $urandom;
    endfunction
    int unsigned seed, clocks, t, bands, outs, ins, short_bands, vld_pct, rdy_pct, gap, left;
    logic [1023:0] r;
    logic [29:0] vp, hp;
    logic flat; logic [11:0] level;
    initial begin
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        if (!$value$plusargs("clocks=%d", clocks)) clocks = 2000000;
        void'($urandom(seed));
        band_start = 1'b0; out_ready = 1'b0; in_valid = 1'b0; in_blk = '0; in_vpar = '0; in_hpar = '0; bit_depth = 4'd8; chroma = (LUMA == 0);
        n_blk = 6'd1; n_col = '0; n_col[0] = 1'b1; first_band = 1'b1; last_band = 1'b0; vld_pct = 100; rdy_pct = 100; gap = 0; left = 0; flat = 1'b0; level = '0;
        repeat (4) @(posedge clk);
        rst <= 1'b0;
        for (t = 0; t < clocks; t++) begin
            @(posedge clk);
            if (n !== o) begin
                $display("LOCKSTEP FAIL lf_stream seed %0d clock %0d band %0d (n_blk %0d, n_col %0d): new %h, reference %h", seed, t, bands, n_blk, n_col, n, o);
                $fatal(1, "outputs differ");
            end
            if (n.out_valid && out_ready) outs++;
            if (in_valid && n.in_ready) ins++;
            r = rnd();
            // a new block and its strengths whenever the one offered was taken (or none was offered); the strengths'
            // apply bit is set three times in four so that most edges are filtered, sizes and limits are free
            if (!in_valid || n.in_ready) begin
                in_valid <= (r[0 +: 7] % 100) < 7'(vld_pct);
                if (flat) for (int i = 0; i < 16; i++) in_blk[12*i +: 12] <= level + 12'(r[32 + 12*i]);
                else in_blk <= r[32 +: 192];
                vp = r[300 +: 30]; vp[29] = (r[340 +: 2] != 2'd0); hp = r[400 +: 30]; hp[29] = (r[440 +: 2] != 2'd0);
                in_vpar <= vp; in_hpar <= hp;
            end
            out_ready <= (r[500 +: 7] % 100) < 7'(rdy_pct);
            band_start <= 1'b0;
            if (!n.busy && !band_start) begin
                if (gap != 0) gap--;
                else begin
                    band_start <= 1'b1; bands++;
                    case (r[600 +: 3])
                        3'd0: n_blk <= 6'd1;
                        3'd1: n_blk <= 6'd2;
                        3'd2: n_blk <= 6'd3;
                        3'd3: n_blk <= 6'd4;
                        3'd4: n_blk <= 6'd5;
                        3'd5: n_blk <= 6'd32;
                        default: n_blk <= 6'd1 + 6'(r[610 +: 5]);
                    endcase
                    if (r[600 +: 3] <= 3'd2) short_bands++;
                    if (left == 0) begin                                 // a new picture: its width, depth, band count
                        n_col <= (CW+1)'(1) + (CW+1)'(r[630 +: 4] % 12); first_band <= 1'b1; left = r[640 +: 2];
                        last_band <= (r[640 +: 2] == 2'd0);
                        case (r[650 +: 2]) 2'd0: bit_depth <= 4'd10; 2'd1: bit_depth <= 4'd12; default: bit_depth <= 4'd8; endcase
                        chroma <= (LUMA == 0) || r[655];
                    end else begin
                        first_band <= 1'b0; left--; last_band <= (left == 1);
                    end
                    case (r[660 +: 2]) 2'd0: vld_pct = 100; 2'd1: vld_pct = 100; 2'd2: vld_pct = 60; default: vld_pct = 15; endcase
                    case (r[664 +: 2]) 2'd0: rdy_pct = 100; 2'd1: rdy_pct = 80; 2'd2: rdy_pct = 40; default: rdy_pct = 10; endcase
                    gap = r[670 +: 2];
                    flat = r[700]; level = 12'(r[710 +: 8]);
                    if (r[690 +: 7] == 7'd0) begin rst <= 1'b1; band_start <= 1'b0; left = 0; end   // a reset between bands
                end
            end
            if (rst) rst <= 1'b0;
        end
        $display("LOCKSTEP OK lf_stream LUMA %0d seed %0d: %0d clocks, %0d bands (%0d of 1 to 3 block rows), %0d blocks in, %0d out, every output equal every clock",
                 LUMA, seed, clocks, bands, short_bands, ins, outs);
        $finish;
    end
endmodule
