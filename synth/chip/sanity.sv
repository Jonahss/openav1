// Sanity modules for the chip measurement (bin/chip_synth.sh chip_sanity_add32 / chip_sanity_mul16): circuits of
// known size, synthesised by the same flow as the decoder, so that the flow's gate counts and delays can be held
// against textbook figures (docs/chip-figures.md, "Sanity check"). Not part of the decoder.
module chip_sanity_add32 (input logic clk, input logic [31:0] a, b, output logic [31:0] s);
    logic [31:0] ar, br;
    always_ff @(posedge clk) begin ar <= a; br <= b; s <= ar + br; end
endmodule
module chip_sanity_mul16 (input logic clk, input logic [15:0] a, b, output logic [31:0] p);
    logic [15:0] ar, br;
    always_ff @(posedge clk) begin ar <= a; br <= b; p <= ar * br; end
endmodule
