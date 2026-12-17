// The deep store between a tile engine and its event queue (K60-202, docs: engines-side-by-side.md): the engine's
// events in decode order, held in memory so that the syntax side can run a whole tile superblock row ahead of
// reconstruction. Two first-in first-out memories with registered reads (sram_1r1w):
//   events         EVQ_DEPTH entries of {kind, payload}: a transform record (tx_rec_t), a superblock start's row and
//                  column, or nothing more for a block record
//   block records  BRQ_DEPTH entries of blk_rec_t, one for each event of kind 1, in the same order
// The oldest event is offered to rec_fifo (out_*), which stays the 32-entry window reconstruction scans: the kind,
// the block parity, the superblock row bit and the taken flags are made there as the event enters the window, so the
// early block take and the superblock clear see what they saw before.
// Flow control is the engine's as before: superblock starts and block records are pulses and must fit, a transform
// record waits for tx_ack. Between two transform records an engine pushes at most one superblock start and one block
// record, so a transform record is accepted while the event memory has room for it and those two, and the block
// memory has room for one more record. (Simulation stops on a push that does not fit.)
module ev_store
  import syn_pkg::*;
#(
    parameter int EVQ_DEPTH = 4096,           // events: a power of two, at least 8
    parameter int BRQ_DEPTH = 512             // block records: a power of two, at least 2
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        flush,                // tile start
    // producers (tile_syntax): at most one push a clock
    input  logic        sb_start,
    input  logic [MIW-1:0] sb_r, sb_c,
    input  logic        blk_info,
    input  blk_rec_t    blk_rec,
    input  logic        tx_done,
    input  tx_rec_t     tx_rec,
    output logic        tx_ack,
    // the oldest event, to rec_fifo
    output logic        out_valid,
    output logic [1:0]  out_kind,             // 0 transform block, 1 block record, 2 superblock start
    output logic [MIW-1:0] out_sb_r, out_sb_c,
    output blk_rec_t    out_blk,
    output tx_rec_t     out_tx,
    input  logic        out_ready,
    output logic        any,                  // the store holds an event (in memory or on out_*)
    output logic [$clog2(EVQ_DEPTH):0] ev_count,   // events in the event memory
    output logic [$clog2(BRQ_DEPTH):0] br_count    // records in the block memory
);
    localparam int EAW = $clog2(EVQ_DEPTH), BAW = $clog2(BRQ_DEPTH);
    localparam int TXW = $bits(tx_rec_t), BW = $bits(blk_rec_t);
    localparam int PW = (TXW > 2 * MIW) ? TXW : 2 * MIW;      // payload: a transform record or {sb_r, sb_c}
    logic            push;
    logic [1:0]      push_kind;
    logic [PW-1:0]   push_pl;
    logic [EAW-1:0]  ewp, erp;
    logic [BAW-1:0]  bwp, brp;
    logic            e_ov, b_ov;                              // the memory's output register holds the oldest entry
    logic            e_fetch, b_fetch, take;
    logic [PW+1:0]   e_q;
    logic [BW-1:0]   b_q;
    assign tx_ack = tx_done && (ev_count < (EAW + 1)'(EVQ_DEPTH - 2)) && (br_count != (BAW + 1)'(BRQ_DEPTH));
    assign push = sb_start || blk_info || tx_ack;
    assign push_kind = sb_start ? 2'd2 : blk_info ? 2'd1 : 2'd0;
    always_comb begin
        push_pl = '0;
        if (sb_start) push_pl[2*MIW-1:0] = {sb_r, sb_c};
        else if (!blk_info) push_pl[TXW-1:0] = TXW'(tx_rec);
    end
    // A read never meets a write of its address: an entry is fetched in a later clock than it was written (the counts
    // are registers), and the two pointers are equal only when a memory is empty (no fetch) or full (no push).
    sram_1r1w #(.DW(PW + 2), .AW(EAW), .BLOCK(1'b1), .COLLIDE(1'b0)) u_ev (
        .clk, .we(push && !flush), .wa(ewp), .wd({push_kind, push_pl}), .re(e_fetch), .ra(erp), .rd(e_q));
    sram_1r1w #(.DW(BW), .AW(BAW), .BLOCK(1'b1), .COLLIDE(1'b0)) u_br (
        .clk, .we(blk_info && !flush), .wa(bwp), .wd(BW'(blk_rec)), .re(b_fetch), .ra(brp), .rd(b_q));
    // the output: each memory's read register is its head, refilled in the clock it is taken (one event a clock while
    // rec_fifo takes them); a block record's event waits for the record's own read
    assign out_kind  = e_q[PW+1:PW];
    assign out_sb_r  = e_q[2*MIW-1:MIW];
    assign out_sb_c  = e_q[MIW-1:0];
    assign out_tx    = tx_rec_t'(e_q[TXW-1:0]);
    assign out_blk   = blk_rec_t'(b_q);
    assign out_valid = e_ov && (out_kind != 2'd1 || b_ov);
    assign take      = out_valid && out_ready;
    assign e_fetch   = (ev_count != '0) && (!e_ov || take);
    assign b_fetch   = (br_count != '0) && (!b_ov || (take && out_kind == 2'd1));
    assign any       = e_ov || (ev_count != '0);
    always_ff @(posedge clk) begin
        if (rst || flush) begin
            ewp <= '0; erp <= '0; ev_count <= '0; e_ov <= 1'b0;
            bwp <= '0; brp <= '0; br_count <= '0; b_ov <= 1'b0;
        end else begin
            if (push) ewp <= ewp + 1'b1;
            if (e_fetch) erp <= erp + 1'b1;
            ev_count <= ev_count + (push ? (EAW + 1)'(1) : (EAW + 1)'(0)) - (e_fetch ? (EAW + 1)'(1) : (EAW + 1)'(0));
            if (e_fetch) e_ov <= 1'b1; else if (take) e_ov <= 1'b0;
            if (blk_info) bwp <= bwp + 1'b1;
            if (b_fetch) brp <= brp + 1'b1;
            br_count <= br_count + (blk_info ? (BAW + 1)'(1) : (BAW + 1)'(0)) - (b_fetch ? (BAW + 1)'(1) : (BAW + 1)'(0));
            if (b_fetch) b_ov <= 1'b1; else if (take && out_kind == 2'd1) b_ov <= 1'b0;
        end
    end
`ifndef SYNTHESIS
    initial if (EVQ_DEPTH < 8 || (1 << EAW) != EVQ_DEPTH || BRQ_DEPTH < 2 || (1 << BAW) != BRQ_DEPTH)
        $fatal(1, "ev_store: EVQ_DEPTH %0d / BRQ_DEPTH %0d: powers of two, at least 8 / 2", EVQ_DEPTH, BRQ_DEPTH);
    always_ff @(posedge clk) if (!rst && !flush) begin
        if ((sb_start && blk_info) || (sb_start && tx_ack) || (blk_info && tx_ack)) $fatal(1, "ev_store %m: two pushes in one clock");
        if (push && ev_count == (EAW + 1)'(EVQ_DEPTH)) $fatal(1, "ev_store %m: push into a full event memory");
        if (blk_info && br_count == (BAW + 1)'(BRQ_DEPTH)) $fatal(1, "ev_store %m: block record into a full block memory");
    end
    // What tx_ack's reservation rests on, checked in every clock whatever the fill (the three checks above see a
    // violation only when a memory is nearly full): between two transform records, and before the first after a
    // flush, an engine pushes at most one superblock start and one block record. blk_syntax gives every block at
    // least one transform record (the luma transform block at the block's origin, which is inside the frame; a
    // skipped block's records carry nnz 0), and tile_syntax starts a block in every superblock it starts.
    logic seen_sb, seen_blk;
    always_ff @(posedge clk) begin
        if (rst || flush || tx_ack) begin seen_sb <= 1'b0; seen_blk <= 1'b0; end
        else begin
            if (sb_start) seen_sb <= 1'b1;
            if (blk_info) seen_blk <= 1'b1;
            if (sb_start && seen_sb) $fatal(1, "ev_store %m: two superblock starts with no transform record between");
            if (blk_info && seen_blk) $fatal(1, "ev_store %m: two block records with no transform record between");
        end
    end
`endif
endmodule
