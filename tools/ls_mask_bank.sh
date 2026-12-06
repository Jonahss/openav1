#!/usr/bin/env bash
# ls_mask_bank.sh <old ref> [--src FILE] [--seed N] [--clocks N]: the mask-bank statements of rtl/recon_top.sv as they
# were at <old ref> beside those of this checkout (or FILE: a variant), cut out of the two files verbatim, in one
# bench: random writes and reads on both read ports of all eight banks, mk_q0 / mk_q1 compared every clock (K60-184:
# the masked-compound streams of the suites do not catch a wrong mask-bank read, see docs/chip-memories.md).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/.." && pwd)
ref=$1; shift; src=$root/rtl/recon_top.sv; seed=1; clocks=2000000
while [ $# -gt 0 ]; do case "$1" in --src) src=$2; shift 2;; --seed) seed=$2; shift 2;; --clocks) clocks=$2; shift 2;; *) echo "unknown $1" >&2; exit 2;; esac; done
tc=$root/toolchain/oss-cad-suite/bin; [ -x "$tc/verilator" ] || tc=$HOME/openav1/toolchain/oss-cad-suite/bin
d=$root/build/lockstep/mask_bank-${LOCKSTEP_TAG:-run}; rm -rf "$d"; mkdir -p "$d"
cut_out() {  # the declaration of the array (if any) and the block that writes and reads it, from a recon_top.sv on stdin
  python3 -c '
import re,sys
s=sys.stdin.read()
out=[]
m=re.search(r"^[^\n]*logic \[6:0\]\s+mask_bank \[8\]\[0:2047\];\n",s,re.M)
if m: out.append(m.group(0))
m=re.search(r"^    always_ff @\(posedge clk\) begin\n        for \(int k = 0; k < 8; k\+\+\) begin\n            if \(mk_we\[k\]\) mask_bank.*?\n        end\n    end\n",s,re.M|re.S) or re.search(r"^    generate for \(genvar gk = 0; gk < 8; gk\+\+\) begin : g_mk\n.*?\n    end endgenerate\n",s,re.M|re.S)
assert m, "no mask-bank block found"
out.append(m.group(0)); sys.stdout.write("".join(out))'
}
git -C "$root" show "$ref:rtl/recon_top.sv" | cut_out > "$d/old.svh"
cut_out < "$src" > "$d/new.svh"
cmp -s "$d/old.svh" "$d/new.svh" && { echo "ls_mask_bank.sh: the two cut-outs are the same text" >&2; exit 2; }
for v in old new; do cat > "$d/mk_$v.sv" <<SV
module mk_$v (input logic clk, input logic mk_we [8], input logic [10:0] mk_waddr [8], input logic [6:0] mk_wdata [8],
              input logic [10:0] mk_ra0 [8], mk_ra1 [8], output logic [6:0] mk_q0 [8], mk_q1 [8]);
\`include "$v.svh"
endmodule
SV
done
cat > "$d/ls_mask_bank.sv" <<'SV'
module ls_mask_bank;
    logic clk = 0; always #5 clk = ~clk;
    logic mk_we [8]; logic [10:0] mk_waddr [8], mk_ra0 [8], mk_ra1 [8]; logic [6:0] mk_wdata [8];
    logic [6:0] a0 [8], a1 [8], b0 [8], b1 [8];
    mk_old u_o (.clk, .mk_we, .mk_waddr, .mk_wdata, .mk_ra0, .mk_ra1, .mk_q0(a0), .mk_q1(a1));
    mk_new u_n (.clk, .mk_we, .mk_waddr, .mk_wdata, .mk_ra0, .mk_ra1, .mk_q0(b0), .mk_q1(b1));
    int unsigned seed, clocks, n, wr, same0, same1, nz0, nz1;
    logic [10:0] span;
    initial begin
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        if (!$value$plusargs("clocks=%d", clocks)) clocks = 2000000;
        void'($urandom(seed));
        // fill every entry of every bank first: no comparison rests on an unwritten entry
        for (int a = 0; a < 2048; a++) begin
            for (int k = 0; k < 8; k++) begin mk_we[k] = 1; mk_waddr[k] = 11'(a); mk_wdata[k] = 7'($urandom); mk_ra0[k] = 0; mk_ra1[k] = 0; end
            @(posedge clk); #1;
        end
        for (n = 0; n < clocks; n++) begin
            span = ($urandom % 4 == 0) ? 11'h7ff : 11'h00f;      // mostly a few addresses: reads beside writes of the same entry
            for (int k = 0; k < 8; k++) begin
                mk_we[k] = ($urandom % 3 == 0); mk_waddr[k] = 11'($urandom) & span; mk_wdata[k] = 7'($urandom);
                mk_ra0[k] = 11'($urandom) & span; mk_ra1[k] = 11'($urandom) & span;
                if (mk_we[k]) begin wr++; if (mk_waddr[k] == mk_ra0[k]) same0++; if (mk_waddr[k] == mk_ra1[k]) same1++; end
            end
            @(posedge clk); #1;
            for (int k = 0; k < 8; k++) begin
                if (a0[k] !== b0[k] || a1[k] !== b1[k]) begin
                    $display("LOCKSTEP FAIL mask_bank clock %0d bank %0d: q0 old %0h new %0h, q1 old %0h new %0h", n, k, a0[k], b0[k], a1[k], b1[k]); $fatal(1);
                end
                if (a0[k] != 0) nz0++; if (a1[k] != 0) nz1++;
            end
        end
        if (same0 < 1000 || same1 < 1000 || nz0 < clocks || nz1 < clocks) begin $display("LOCKSTEP FAIL mask_bank: stimulus too thin"); $fatal(1); end
        $display("LOCKSTEP OK mask_bank seed %0d: %0d clocks, 8 banks, %0d writes, %0d / %0d of them beside a read of the same entry on port 0 / 1", seed, clocks, wr, same0, same1);
        $finish;
    end
endmodule
SV
"$tc/verilator" --binary --timing --assert -Wno-fatal -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -I"$d" --top-module ls_mask_bank -Mdir "$d/obj" -j 4 \
    "$d/mk_old.sv" "$d/mk_new.sv" "$d/ls_mask_bank.sv" > "$d/build.log" 2>&1 || { tail -20 "$d/build.log"; exit 1; }
"$d/obj/Vls_mask_bank" +seed=$seed +clocks=$clocks | grep "LOCKSTEP"
