// Event queue between the tile syntax decoder and the reconstruction stage, so the syntax side runs ahead
// instead of stalling on every transform block. Events, in decode order: superblock start (7.11 BlockDecoded
// clear, cdef_idx clear), block record, transform block record. A transform block's dequantised coefficients
// stay in coef_rd's multi-slot buffer (slot = tx push count mod NSLOT); the queue accepts a transform block
// only while a free slot is guaranteed (fewer than NSLOT - 1 in flight: the syntax side starts decoding the
// next block's coefficients into the following slot as soon as this one is accepted).
//
// Early block take (2026-11-09): reconstruction's block FSM may take the next block record before the transform
// events ahead of it are consumed (they wait for that block's prediction to land, which kept the next block behind
// them). Every record carries its block's parity (ppar, toggled per block record pushed; a transform record takes its
// block's); nb_* is the next untaken block record at or after the head, found by a scan that passes one superblock
// start of the row being decoded and stops at the next, and at a record already taken (registered pointer, validated live); nb_pop marks it taken, and a taken record is popped as a no-op when it
// reaches the head (ev_taken), so the pop order seen by the frame-state tap is unchanged.
module rec_fifo
  import syn_pkg::*;
#(
    parameter int DEPTH = 32,
    parameter int NSLOT = 8
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        flush,                // tile start
    // producers (tile_syntax): at most one push per cycle
    input  logic        sb_start,
    input  logic [MIW-1:0] sb_r, sb_c,
    input  logic        blk_info,
    input  blk_rec_t    blk_rec,
    input  logic        tx_done,
    input  tx_rec_t     tx_rec,
    output logic        tx_ack,
    output logic [2:0]  w_slot,               // coefficient slot the syntax side decodes into next
    // consumer (recon_top): head of the queue
    output logic        ev_valid,
    output logic [1:0]  ev_kind,              // 0 transform block, 1 block record, 2 superblock start
    output logic [MIW-1:0] ev_sb_r, ev_sb_c,
    output blk_rec_t    ev_blk,
    output tx_rec_t     ev_tx,
    input  logic        ev_pop,
    output logic        ev_par,               // the head record's block parity (a transform record: its block's)
    output logic        ev_taken,             // the head is a block record already taken early (pop it as a no-op)
    output logic        nb_valid,             // the next untaken block record at or after the head (no superblock event before it)
    output blk_rec_t    nb_blk,
    output logic        nb_par,
    output logic        nb_at_head,           // that record is the head itself
    input  logic        nb_pop,               // taken early (not at the head)
    // Across a superblock start (2026-11-21): the next block record may lie behind ONE superblock start of the
    // superblock row being decoded. Reconstruction then does that start's cdef_idx clear before it takes the block
    // (nb_sb with the superblock's position; it answers nb_sb_ack in the cycle of the clear), and the start itself,
    // when it reaches the head, only resets the transform side's state (ev_sb_early).
    output logic        nb_sb,                // the record offered is behind a superblock start whose clear is still owed
    output logic [MIW-1:0] nb_sb_r, nb_sb_c,
    input  logic        nb_sb_ack,
    output logic        ev_sb_early,          // the head is a superblock start whose clear was done early
    input  logic        tx_rel,               // reconstruction finished a transform block: its coefficient slot is free
    output logic [3:0]  tx_inflight
);
    localparam int AW = $clog2(DEPTH);
    // kind_q, taken_q and srow_q are read at every entry by the scan below: flip-flops by intent (ram_style says so;
    // without it Vivado tries a RAM first and reports Synth 8-4767)
    (* ram_style = "registers" *) logic [1:0] kind_q [0:DEPTH-1];
    // record queues as flat vectors in distributed RAM (struct-typed arrays became 14k flops + read muxes)
    localparam int BW = $bits(blk_rec_t), TXW = $bits(tx_rec_t);
    (* ram_style = "distributed" *) logic [BW-1:0]  blk_q [0:DEPTH-1];
    (* ram_style = "distributed" *) logic [TXW-1:0] tx_q  [0:DEPTH-1];
    logic [MIW-1:0] sbr_q  [0:DEPTH-1], sbc_q [0:DEPTH-1];
    logic        par_q   [0:DEPTH-1];                      // the record's block parity
    (* ram_style = "registers" *) logic taken_q [0:DEPTH-1];   // block record taken early
    // two write ports (push clears, the early take sets): flip-flops by intent, not a RAM that failed to infer
    (* ram_style = "registers" *) logic sbdone_q [0:DEPTH-1];  // superblock start: its cdef_idx clear was done early
    // superblock start: same row as the start pushed before it. The scan below reaches a start only when every start
    // pushed before it has been popped, so "the start before it" is the last one popped and this bit says "a start of
    // the row being decoded" without comparing every queued row against the current one (32 comparators of MIW bits,
    // and sbr_q in 416 flip-flops: Synth 8-4767 on the first version, 2026-11-22).
    (* ram_style = "registers" *) logic srow_q [0:DEPTH-1];
    logic [MIW-1:0] last_sbr; logic last_sbv;              // the row of the last superblock start pushed
    logic        ppar;                                     // parity of the block being pushed
    logic [AW-1:0] wr, rd;
    logic [AW:0]   count;
    logic [2:0]    tx_pushes;
    logic          push;
    logic [1:0]    push_kind;
    // A transform block without coefficients (skipped, or all zero: eob 0) is never read from the coefficient buffer
    // (recon_top goes from R_RESID to R_FIN), so it takes no slot: it is accepted whatever is in flight, the slot
    // counter stands, and reconstruction does not release for it (K60-198: on light inter frames the queue stood at
    // seven such blocks in flight for 75 % of the frame and the next block's record came a block late).
    logic          tx_zero;
    assign tx_zero = tx_rec.skip || (tx_rec.eob == 11'd0);
    assign tx_ack = tx_done && (tx_zero || (tx_inflight < 4'(NSLOT - 1))) && (count < (AW + 1)'(DEPTH - 2));
    assign push = sb_start || blk_info || tx_ack;
    assign push_kind = sb_start ? 2'd2 : blk_info ? 2'd1 : 2'd0;
    assign w_slot = tx_pushes;
    assign ev_valid = (count != '0);
    assign ev_kind = kind_q[rd];
    assign ev_blk = blk_rec_t'(blk_q[rd]);
    assign ev_tx = tx_rec_t'(tx_q[rd]);
    assign ev_par = par_q[rd];
    assign ev_taken = (kind_q[rd] == 2'd1) && taken_q[rd];
    // the next untaken block record: scanned from the head (the stop rules are in the loop); the pointer is registered
    // (the scan is a long priority chain) and validated against the live flags, so a stale pointer never reads as valid
    logic [AW-1:0] nb_scan, nb_idx, sb_scan, nb_sbi;
    logic          nb_found, sb_passed;
    // The scan (timing, K60-163, 2026-12-03): the stop rules below, walked from the head, give the same answer as two
    // one-hot picks over the absolute slots: the first and the second event of the queue in queue order (a block record,
    // taken or not, or a superblock start; transform records are passed over). The first is the record when it is an
    // untaken block record; when it is a start that may be passed, the second is, if it is an untaken block record;
    // anything else stops the scan. The walk this replaces (for k: i = rd + k, a 32-way select per step) was a
    // 35-level path rd -> nb_idx in the four engines' queues of u200-k4b590-2fdcb8e (-0.006 ns at 90 MHz). The rules,
    // as the walk had them: stop at a superblock event, and at a block record already taken early: the transform
    // events before it belong to the block whose parity the next record would reuse (bq[par]), so that record may be
    // taken only once the head has passed them (one block ahead of event consumption at most). One superblock start
    // may be passed: not the head itself (reconstruction takes that one the usual way), and only a start of the row
    // being decoded, so every hold that acts on a superblock row (the frame window, the row store, the engine
    // arbiter's row order) has already let this row through. A stream of one 64x64 block per superblock had every
    // record behind a start: the block FSM idled 27 % of each block (2026-11-21).
    // Queue order from the head: slots rd .. DEPTH-1, then 0 .. rd-1 (first_from: the lowest set bit at or above rd,
    // else the lowest set bit).
    function automatic logic [DEPTH-1:0] first_from(input logic [DEPTH-1:0] v, input logic [DEPTH-1:0] hi);
        logic [DEPTH-1:0] a;
        a = v & hi;
        return (a != '0) ? (a & (~a + 1'b1)) : (v & (~v + 1'b1));
    endfunction
    function automatic logic [AW-1:0] onehot_idx(input logic [DEPTH-1:0] oh);
        logic [AW-1:0] r;
        r = '0;
        for (int j = 0; j < DEPTH; j++) if (oh[j]) r = r | AW'(j);
        return r;
    endfunction
    logic [DEPTH-1:0] sc_hi, sc_head, sc_s, sc_b, sc_t, sc_r, sc_ev, sc_f1, sc_f2;
    logic             sc_b1, sc_b2;
    always_comb begin
        for (int j = 0; j < DEPTH; j++) begin
            logic in_q;
            in_q = (AW + 1)'(AW'(AW'(j) - rd)) < count;      // slot j holds an entry (queue position j - rd)
            sc_hi[j]   = AW'(j) >= rd;
            sc_head[j] = AW'(j) == rd;
            sc_s[j] = in_q && (kind_q[j] == 2'd2);
            sc_b[j] = in_q && (kind_q[j] == 2'd1) && !taken_q[j];
            sc_t[j] = in_q && (kind_q[j] == 2'd1) && taken_q[j];
            sc_r[j] = srow_q[j];
        end
        sc_ev = sc_s | sc_b | sc_t;
        sc_f1 = first_from(sc_ev, sc_hi);
        sc_f2 = first_from(sc_ev & ~sc_f1, sc_hi);
        sc_b1 = |(sc_f1 & sc_b);
        sb_passed = |(sc_f1 & sc_s & sc_r & ~sc_head);
        sc_b2 = sb_passed && |(sc_f2 & sc_b);
        nb_found = sc_b1 || sc_b2;
        nb_scan = sc_b1 ? onehot_idx(sc_f1) : sc_b2 ? onehot_idx(sc_f2) : rd;
        sb_scan = sb_passed ? onehot_idx(sc_f1) : rd;
    end
    logic nb_q_valid, nb_sb_q;
    always_ff @(posedge clk) begin
        if (rst || flush) begin nb_q_valid <= 1'b0; nb_idx <= '0; nb_sb_q <= 1'b0; nb_sbi <= '0; end
        else begin nb_q_valid <= nb_found; nb_idx <= nb_scan; nb_sb_q <= nb_found && sb_passed; nb_sbi <= sb_scan; end
    end
    // live validation: still an untaken block record inside the queue (a pop never passes an untaken block record,
    // and a superblock event never appears between the head and a record already behind one)
    assign nb_valid = nb_q_valid && (kind_q[nb_idx] == 2'd1) && !taken_q[nb_idx] && ((AW + 1)'(nb_idx - rd) < count);
    // the start that was passed, validated live: still a superblock start between the head and the record (once it has
    // been popped the record is simply the next one), its clear not yet done
    assign nb_sb = nb_valid && nb_sb_q && (kind_q[nb_sbi] == 2'd2) && (AW'(nb_sbi - rd) < AW'(nb_idx - rd)) && !sbdone_q[nb_sbi];
    assign nb_sb_r = sbr_q[nb_sbi];
    assign nb_sb_c = sbc_q[nb_sbi];
    assign ev_sb_early = (kind_q[rd] == 2'd2) && sbdone_q[rd];
    assign nb_blk = blk_rec_t'(blk_q[nb_idx]);
    assign nb_par = par_q[nb_idx];
    assign nb_at_head = nb_valid && (nb_idx == rd);
    // the queue memories in their own processes (one write port each, no reset: the RAM template)
    always_ff @(posedge clk) if (push && push_kind == 2'd1 && !(rst || flush)) blk_q[wr] <= BW'(blk_rec);
    always_ff @(posedge clk) if (push && push_kind == 2'd0 && !(rst || flush)) tx_q[wr] <= TXW'(tx_rec);
    assign ev_sb_r = sbr_q[rd];
    assign ev_sb_c = sbc_q[rd];
    always_ff @(posedge clk) begin
        if (rst || flush) begin
            wr <= '0; rd <= '0; count <= '0; tx_pushes <= 3'd0; tx_inflight <= 4'd0; ppar <= 1'b0; last_sbv <= 1'b0; last_sbr <= '0;
        end else begin
            if (push) begin
                kind_q[wr] <= push_kind;
                if (push_kind == 2'd2) begin
                    sbr_q[wr] <= sb_r; sbc_q[wr] <= sb_c; sbdone_q[wr] <= 1'b0;
                    srow_q[wr] <= last_sbv && (sb_r == last_sbr); last_sbr <= sb_r; last_sbv <= 1'b1;
                end
                if (push_kind == 2'd1) begin ppar <= !ppar; par_q[wr] <= !ppar; taken_q[wr] <= 1'b0; end
                else par_q[wr] <= ppar;
                wr <= wr + 1'b1;
                if (push_kind == 2'd0 && !tx_zero) tx_pushes <= tx_pushes + 3'd1;
            end
            if (nb_pop) taken_q[nb_idx] <= 1'b1;
            if (nb_sb_ack) sbdone_q[nb_sbi] <= 1'b1;
            if (ev_pop) rd <= rd + 1'b1;
            count <= count + (push ? (AW + 1)'(1) : (AW + 1)'(0)) - (ev_pop ? (AW + 1)'(1) : (AW + 1)'(0));
            // in flight = pushed and not yet released by reconstruction (since 2026-11-08 the event is popped when taken, so the
            // pop no longer means the slot is free; before, the pop came at the end of the transform block)
            tx_inflight <= tx_inflight + ((push && push_kind == 2'd0 && !tx_zero) ? 4'd1 : 4'd0) - (tx_rel ? 4'd1 : 4'd0);
        end
    end
endmodule
