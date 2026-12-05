// get_palette_color_context (spec 5.11.51) as a function of a pixel's three neighbours, combinational.
//   has_l, lv   : the left neighbour exists, its colour index      (score 2)
//   has_a, av   : the above neighbour exists, its colour index     (score 2)
//   alv         : the above-left neighbour's index, counted when both exist (score 1)
//   cc          : {ctx[2:0], order[7] .. order[0]} (order k at [3k +: 3])
// The specification scores the eight colours, moves the three best to the front by a selection sort that keeps the
// others in place, and hashes the three best scores. Written out like that (a score array, three rounds of
// find-the-maximum and shift), behind the reads of the diagonal buffers, it was the decoder's longest path as a chip:
// 5.8 ns in Nangate45 (K60-183, docs/chip-clock.md). Only three colours can have a score, so the result is one of
// eight cases of which neighbours are equal:
//   the front of the order ("top") is the scored colours, best first, equal scores lower colour first;
//   the rest is every other colour in ascending order: colour c sits at c + (the number of top colours above c);
//   the context follows from the case alone (the hash of the sorted scores: 5 -> 4, 4+2 -> 3, 3+4 -> 2, 2+4+2 -> 1,
//   one neighbour or none -> 0).
// tb/test_pal_ctx.py compares all 2048 inputs with the specification's procedure (tb/tile_model.py).
module pal_ctx (
    input  logic        has_l, has_a,
    input  logic [2:0]  lv, alv, av,
    output logic [26:0] cc
);
    always_comb begin
        logic       e_la, e_ld, e_ad;
        logic [2:0] t [3];                       // the scored colours, best first
        logic [1:0] nt;                          // how many
        logic [2:0] ctx;
        logic       in_top [8];
        logic [1:0] gt [8];                      // top colours above colour c
        e_la = (lv == av); e_ld = (lv == alv); e_ad = (av == alv);
        t[0] = 3'd0; t[1] = 3'd0; t[2] = 3'd0; nt = 2'd0; ctx = 3'd0;
        if (has_l && has_a) begin
            if (e_la && e_ld)  begin t[0] = lv; nt = 2'd1; ctx = 3'd4; end                 // one colour, score 5
            else if (e_la)     begin t[0] = lv; t[1] = alv; nt = 2'd2; ctx = 3'd3; end     // scores 4, 1
            else if (e_ld)     begin t[0] = lv; t[1] = av; nt = 2'd2; ctx = 3'd2; end      // scores 3, 2
            else if (e_ad)     begin t[0] = av; t[1] = lv; nt = 2'd2; ctx = 3'd2; end      // scores 3, 2
            else begin                                                                     // scores 2, 2, 1
                t[0] = (lv < av) ? lv : av; t[1] = (lv < av) ? av : lv; t[2] = alv; nt = 2'd3; ctx = 3'd1;
            end
        end else if (has_l) begin t[0] = lv; nt = 2'd1; end
        else if (has_a)     begin t[0] = av; nt = 2'd1; end
        for (int c = 0; c < 8; c++) begin
            in_top[c] = (nt >= 2'd1 && t[0] == 3'(c)) || (nt >= 2'd2 && t[1] == 3'(c)) || (nt == 2'd3 && t[2] == 3'(c));
            gt[c] = 2'(nt >= 2'd1 && t[0] > 3'(c)) + 2'(nt >= 2'd2 && t[1] > 3'(c)) + 2'(nt == 2'd3 && t[2] > 3'(c));
        end
        for (int k = 0; k < 8; k++) begin
            logic [2:0] o;
            o = 3'd0;
            if (k < 3 && 2'(k) < nt) o = t[k];
            else
                for (int d = 0; d < 4; d++)
                    if (k - d >= 0 && !in_top[k - d] && gt[k - d] == 2'(d)) o = o | 3'(k - d);
            cc[3 * k +: 3] = o;
        end
        cc[26:24] = ctx;
    end
endmodule
