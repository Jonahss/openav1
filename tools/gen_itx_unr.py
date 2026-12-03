#!/usr/bin/env python3
"""Generate rtl/itx_unr.sv: the unrolled 1D inverse transform engine (docs/itx-fast.md section 7, K60-165).

Where rtl/itx_lvl.sv (tools/gen_itx_lvl.py) folds every level of a transform through 32 pair units, one level a clock
for one packed vector, this engine gives every level its own hardware and a register after it, so it takes a vector
EVERY clock and a pass of the 2D block costs its vectors plus the depth once (rtl/itx2d.sv with ITX_UNROLL = 1).

Three networks, each recorded from the spec model (tb/itx_model.py) with gen_itx_lvl.record():
  DCT64   10 levels, 81 rotations, 160 Hadamards. DCT-N (N = 4 .. 32) is its sub-network on the lanes below N: the
          result of DCT-N is read from the register after level 2 log2(N) - 3. The ASAP schedule alone would not allow
          that tap: an operation of a larger size that reads a lane below N (its last Hadamards) can be ready before
          the smaller transform's last level, and would overwrite that lane in the register the tap reads. Such an
          operation is held back to level 2 log2(N) - 2 or later (the depth of every size is unchanged, checked here).
  ADST16  7 levels, 20 rotations, 24 Hadamards;   ADST8  5 levels, 8 rotations, 8 Hadamards.

  prog 0 DCT4   1 DCT8   2 DCT16   3 DCT32   4 DCT64   5 ADST8   6 ADST16      (the numbers of itx_lvl)
  depth (clocks from the input register to the output): 2 4 6 8 10 5 7           (the levels of itx_lvl)

Input: elements 0 .. 31 of the vector. Every vector the 2D block transforms is zero from element 32 on (coefficients
exist in the top-left 32x32 only, and the row pass leaves rows >= 32 zero), so the 32 lanes of the DCT64 network whose
input would be one of those elements are constants, and the 16 first-level rotations of the 64-point part have one
operand each.

A rotation by a constant angle, x = a c - b s, y = a s + b c, each then Round2 by 12 and registered:
  one operand zero        one multiply an output                                             (2 multipliers)
  |c| = |s| (angle 32)    x = c (a - k b), y = c (k a + b), k = s / c = +-1: the difference
                          or sum first, one multiply an output                               (2 multipliers)
  otherwise               m1 = (a + b) c, m2 = a (s - c), m3 = b (c + s); x = m1 - m3, y = m1 + m2: exact in the
                          integers (expand the products), three multiplies for the two outputs  (3 multipliers)
No path holds two multiplies: every level is register -> (sum) -> multiply -> (sum) -> register.
The negation of the odd ADST outputs is folded into the last level: -Round2(x, 12) = (-x + 2047) >> 12.

Values wrap to TW bits exactly as itx_pair's do (a rotation's result is truncated to TW bits, a Hadamard clamps to r
bits), so the engine equals itx_lvl bit for bit on any input, conformant or not, for every clamp range r from 16 to TW
(the clamp looks at bits 15 and up only; the 2D block's ranges are 16, 18 and 20).

Usage: tools/gen_itx_unr.py > rtl/itx_unr.sv     --check: the network as emitted (levels, taps, the three rotation
forms, zero lanes, folded negation), simulated in Python against the model on random vectors (after every change).
"""
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tb"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import itx_model as m  # noqa: E402
import gen_itx_lvl as g  # noqa: E402

OP_B, OP_H = g.OP_B, g.OP_H
NIN = 32                                  # input elements (the rest are zero)
DEPTH = {0: 2, 1: 4, 2: 6, 3: 8, 4: 10, 5: 5, 6: 7}


# ---------------------------------------------------------------- scheduling
def schedule(n, cls):
    """levels of ops [(op, a, b, angle, flip)] of the 2^n-point transform; for the DCT with the tap floors"""
    last = {}
    levels = []
    for op in g.record(n, cls):
        _, a, b, _, _ = op
        lv = 1 + max(last.get(a, -1), last.get(b, -1))
        if cls == 0:
            for k in range(2, n):                       # an op across the boundary of DCT-2^k waits for its tap
                if (a < (1 << k)) != (b < (1 << k)):
                    lv = max(lv, 2 * k - 2)
        last[a] = last[b] = lv
        while len(levels) <= lv:
            levels.append([])
        levels[lv].append(op)
    if cls == 0:
        for k in range(2, n + 1):
            N = 1 << k
            inner = max(L for L, ops in enumerate(levels) for (_, a, b, _, _) in ops if a < N and b < N)
            assert inner == 2 * k - 3, f"DCT{N}: sub-network ends at level {inner}"
            for L, ops in enumerate(levels[:2 * k - 2]):
                assert not any((a < N) != (b < N) for (_, a, b, _, _) in ops), f"DCT{N}: a cross op at level {L}"
    return levels


class Net:
    """one network: name, lanes, levels, the input element of each lane per program, and its taps"""

    def __init__(self, name, n, cls):
        self.name, self.n, self.cls, self.N = name, n, cls, 1 << n
        self.levels = schedule(n, cls)
        assert len(self.levels) == (2 * n - 2 if cls == 0 else DEPTH[5 if n == 3 else 6])
        self.last = {}                                   # lane -> last level that writes it
        for L, ops in enumerate(self.levels):
            for (_, a, b, _, _) in ops:
                self.last[a] = self.last[b] = L


NETS = [Net("dn", 6, 0), Net("s8", 3, 1), Net("s16", 4, 1)]      # DCT64 (+ sub-networks), ADST8, ADST16
PROG_NET = {0: (0, 2), 1: (0, 3), 2: (0, 4), 3: (0, 5), 4: (0, 6), 5: (1, 3), 6: (2, 4)}   # prog -> (net, n)


def dct_src(k):
    """lane k of the DCT network: {prog: input element or None (zero)} for the programs that use the lane"""
    return {p: (m.brev(p + 2, k) if m.brev(p + 2, k) < NIN else None) for p in range(5) if k < (1 << (p + 2))}


def dct_const0(k):
    """the lane has no input element in any program (a lane of the 64-point part whose element is 32 or above)"""
    return all(e is None for e in dct_src(k).values())


def dct_elems(k):
    """the distinct sources of lane k, the default first (the smallest program that uses the lane; a program that
    does not use the lane reads the default: whatever it holds does not reach that program's output)"""
    src = dct_src(k)
    return sorted(set(src.values()), key=lambda e: min(p for p in src if src[p] == e))


def dct_elem(k, prog):
    src = dct_src(k)
    return src[prog] if prog in src else dct_elems(k)[0]


def rot_form(c, s, za, zb):
    if za or zb:
        return "one"
    return "eq" if abs(c) == abs(s) else "three"


def n_mult(c, s, za, zb):
    return {"one": 2, "eq": 2, "three": 3}[rot_form(c, s, za, zb)]


# ---------------------------------------------------------------- python simulation of what is emitted
def wrap(x, tw):
    x &= (1 << tw) - 1
    return x - (1 << tw) if x >> (tw - 1) else x


def rot(a, b, c, s, za, zb, neg_x, neg_y, tw):
    """the two registered outputs (x, y) of a rotation as the RTL computes them"""
    f = rot_form(c, s, za, zb)
    if f == "one":
        x, y = (-b * s, b * c) if za else (a * c, a * s)
    elif f == "eq":
        k = s // c
        x, y = c * (a - k * b), c * (k * a + b)
    else:
        m1, m2, m3 = (a + b) * c, a * (s - c), b * (c + s)
        x, y = m1 - m3, m1 + m2
    assert (x, y) == (a * c - b * s, a * s + b * c)
    ox = wrap(((-x + 2047) if neg_x else (x + 2048)) >> 12, tw)
    oy = wrap(((-y + 2047) if neg_y else (y + 2048)) >> 12, tw)
    return ox, oy


def sim(prog, vec, r, tw=22):
    """out_vec (64 lanes) of program prog for the input elements vec (NIN of them)"""
    ni, n = PROG_NET[prog]
    net = NETS[ni]
    N = 1 << n
    if net.cls == 0:
        T = [0 if dct_elem(k, prog) is None else vec[dct_elem(k, prog)] for k in range(64)]
        zero = [dct_const0(k) for k in range(64)]                     # lanes that do not exist
        depth = 2 * n - 2
    else:
        ip = g.in_perm(n, 1)
        T = [vec[ip[i]] for i in range(N)]
        zero = [False] * N
        depth = len(net.levels)
    op_ = g.out_perm(n, net.cls)
    neg_lane = {idx: neg for (idx, neg) in op_} if net.cls else {}
    lo, hi = -(1 << (r - 1)), (1 << (r - 1)) - 1
    for L in range(depth):
        new = list(T)
        final = net.cls == 1 and L == depth - 1
        touched = set()
        for (op, a, b, ang, fl) in net.levels[L]:
            touched |= {a, b}
            if op == OP_B:
                za, zb = (L == 0 and zero[a]), (L == 0 and zero[b])
                assert not (za and zb)
                la, lb = (b, a) if fl else (a, b)                     # the lanes that take x and y
                x, y = rot(T[a], T[b], m.cos128(ang), m.sin128(ang), za, zb,
                           final and neg_lane.get(la, 0), final and neg_lane.get(lb, 0), tw)
                new[la], new[lb] = x, y
            else:
                assert L > 0
                aa, bb = (b, a) if fl else (a, b)
                sx, sy = T[aa], T[bb]
                new[aa] = m.clip3(lo, hi, sx + sy)
                new[bb] = m.clip3(lo, hi, sx - sy)
                assert not (final and (neg_lane.get(aa, 0) or neg_lane.get(bb, 0)))
        if final:
            for k in range(N):
                if k not in touched and neg_lane.get(k, 0):
                    new[k] = wrap(-T[k], tw)
        T = new
    out = [0] * 64
    for i in range(N):
        out[i] = T[op_[i][0]]
    return out


def check(iters=400, seed=1, tw=22):
    rng = random.Random(seed)
    for prog in range(7):
        ni, n = PROG_NET[prog]
        cls = NETS[ni].cls
        N = 1 << n
        good = 0
        while good < iters:
            r = rng.choice([16, 18, 20])
            amp = rng.choice([50, 500, 3000, 20000])
            vec = [rng.randint(-amp, amp) for _ in range(NIN)]        # elements >= N: whatever (must not matter)
            if rng.random() < 0.3:
                vec = [x if rng.random() < 0.15 else 0 for x in vec]
            row = (vec + [0] * 64)[:N]
            try:
                T = list(row)
                (m.inv_dct if cls == 0 else m.inv_adst)(T, n, r)
            except m.Nonconformant:
                continue
            got = sim(prog, vec, r, tw)
            assert got[:N] == T and not any(got[N:]), f"prog {prog} mismatch\n vec={vec}\n exp={T}\n got={got}"
            good += 1
        print(f"prog {prog} ({'DCT' if cls == 0 else 'ADST'}{N}): depth {DEPTH[prog]}, {iters} random vectors match the model",
              file=sys.stderr)
    nm = {}
    for net in NETS:
        zero = [net.cls == 0 and dct_const0(k) for k in range(net.N)]
        nm[net.name] = sum(n_mult(m.cos128(ang), m.sin128(ang), L == 0 and zero[a], L == 0 and zero[b])
                           for L, ops in enumerate(net.levels) for (op, a, b, ang, fl) in ops if op == OP_B)
    print(f"multipliers: DCT64 {nm['dn']}, ADST8 {nm['s8']}, ADST16 {nm['s16']}, together {sum(nm.values())}", file=sys.stderr)


# ---------------------------------------------------------------- SystemVerilog emission
def K(v):
    """a signed 14-bit constant (a negative one in two's complement: Verilator's lint counts a unary minus on a sized
    literal as a width expansion)"""
    assert -8192 <= v < 8192
    return f"14'sd{v}" if v >= 0 else f"14'sh{v & 0x3fff:04x}"


def emit():
    o = []
    w = o.append
    w("// Generated by tools/gen_itx_unr.py — do not edit. Unrolled 1D inverse transform engine: every spec level its own")
    w("// hardware with a register after it, one vector a clock (rtl/itx2d.sv with ITX_UNROLL = 1; docs/itx-fast.md).")
    w("// Programs (as itx_lvl): 0 DCT4, 1 DCT8, 2 DCT16, 3 DCT32, 4 DCT64, 5 ADST8, 6 ADST16.")
    w("// out_vec holds the transform of the in_vec of depth + 1 clocks before: one clock for the input register, then")
    w("// depth = 2, 4, 6, 8, 10, 5, 7 levels. in_vec: elements 0 .. 31 (every vector of the 2D block is zero above).")
    w("// prog and r pass through a register: they must be stable from two clocks before the first in_vec of a pass")
    w("// until its last out_vec has been taken. No reset and no valid: the wrapper carries a valid bit beside the data.")
    w("module itx_unr #(")
    w("    parameter int TW = 20")
    w(") (")
    w("    input  logic             clk,")
    w("    input  logic [2:0]       prog,")
    w("    input  logic [4:0]       r,          // Hadamard clamp range (bits)")
    w(f"    input  logic [{NIN}*TW-1:0] in_vec,")
    w("    output logic [64*TW-1:0] out_vec")
    w(");")
    w("    logic [2:0] prog_q;")
    w("    logic signed [TW-1:0] clip_lo, clip_hi;")
    w("    logic [TW-1:15]       ovm;        // bit j: j >= r - 1")
    w("    always_ff @(posedge clk) begin")
    w("        prog_q  <= prog;")
    w("        clip_lo <= -(TW'(1) <<< (r - 5'd1));")
    w("        clip_hi <=  (TW'(1) <<< (r - 5'd1)) - TW'(1);")
    w("        for (int j = 15; j < TW; j++) ovm[j] <= (j + 1 >= 32'(r));")
    w("    end")
    w("    // The Hadamard's clamp to r bits. A sum or difference (TW + 1 bits) fits r bits when its bits TW .. r - 1 are all")
    w("    // equal: above the range if it is positive with one of them set, below if negative with one of them clear. r is 16")
    w("    // or more (BitDepth + 8 for rows, max(BitDepth + 6, 16) for columns; itx2d's simulation guard), so only bits 15")
    w("    // and up are looked at: two small reductions an output instead of two comparisons against the bounds (itx_pair's")
    w("    // form; the same values for every r from 16 to TW).")
    w("    function automatic logic signed [TW-1:0] clp(input logic signed [TW:0] v);")
    w("        logic pos, neg;")
    w("        pos = !v[TW] && ((v[TW-1:15] & ovm) != '0);")
    w("        neg =  v[TW] && ((~v[TW-1:15] & ovm) != '0);")
    w("        return pos ? clip_hi : neg ? clip_lo : v[TW-1:0];")
    w("    endfunction")
    w(f"    logic signed [TW-1:0] in_e [{NIN}];")
    w(f"    always_comb for (int i = 0; i < {NIN}; i++) in_e[i] = in_vec[i*TW +: TW];")
    w("")
    # ---- input registers
    zero = [dct_const0(k) for k in range(64)]
    w("    // input register. DCT lanes: the bit-reversed element of the program's size, zero where that element is 32 or")
    w("    // above (a lane with no element in any program does not exist). The ADST networks read elements 0 .. 15 in their")
    w("    // own fixed order: from the DCT lane that holds the element in every program where there is one (element 0 and the")
    w("    // odd ones), from ax<e> otherwise.")
    fixed = {dct_elems(k)[0]: k for k in range(64) if not zero[k] and len(dct_elems(k)) == 1}
    ax = [e for e in range(16) if e not in fixed]
    w("    logic signed [TW-1:0] " + ", ".join(f"dx{k}" for k in range(64) if not zero[k]) + ";")
    w("    logic signed [TW-1:0] " + ", ".join(f"ax{e}" for e in ax) + ";")
    w("    always_ff @(posedge clk) begin")

    def ev(e):
        return "'0" if e is None else f"in_e[{e}]"
    for k in range(64):
        if zero[k]:
            continue
        src = dct_src(k)
        elems = dct_elems(k)
        if len(elems) == 1:
            w(f"        dx{k} <= {ev(elems[0])};")
        else:
            w("        case (prog_q)")
            for e in elems[1:]:
                ps = [p for p in src if src[p] == e]
                w(f"            {', '.join(f'3{chr(39)}d{p}' for p in ps)}: dx{k} <= {ev(e)};")
            w(f"            default: dx{k} <= {ev(elems[0])};")
            w("        endcase")
    for e in ax:
        w(f"        ax{e} <= in_e[{e}];")
    w("    end")
    w("")
    # ---- the networks
    for net in NETS:
        N, nl = net.N, len(net.levels)
        nm = net.name
        op_ = g.out_perm(net.n, net.cls)
        neg_lane = {idx: neg for (idx, neg) in op_} if net.cls else {}
        ip = g.in_perm(net.n, 1) if net.cls else None
        w(f"    // ---------------------------------------------------------------- "
          f"{'DCT64 and its sub-networks' if net.cls == 0 else 'ADST' + str(N)}: {nl} levels")
        w("    logic signed [TW-1:0] " + ", ".join(f"{nm}_{L} [{N}]" for L in range(nl)) + ";   // the register after each level")
        decl, ffs = [], []
        for L, ops in enumerate(net.levels):
            final = net.cls == 1 and L == nl - 1

            def src(k):
                if L > 0:
                    return f"{nm}_{L - 1}[{k}]"
                if net.cls == 0:
                    return None if zero[k] else f"dx{k}"
                return f"dx{fixed[ip[k]]}" if ip[k] in fixed else f"ax{ip[k]}"
            ffs.append(f"        // level {L}")
            touched = set()
            for (op, a, b, ang, fl) in ops:
                touched |= {a, b}
                sa, sb = src(a), src(b)
                if op == OP_B:
                    c, s = m.cos128(ang), m.sin128(ang)
                    la, lb = (b, a) if fl else (a, b)
                    nx, ny = bool(final and neg_lane.get(la, 0)), bool(final and neg_lane.get(lb, 0))
                    f = rot_form(c, s, sa is None, sb is None)
                    assert not (sa is None and sb is None)
                    t = f"{nm}{L}_{a}_{b}"
                    if f == "one":
                        px = f"{sb} * {K(-s)}" if sa is None else f"{sa} * {K(c)}"
                        py = f"{sb} * {K(c)}" if sa is None else f"{sa} * {K(s)}"
                    elif f == "eq":
                        k = s // c
                        decl.append(f"    logic signed [TW:0] {t}_p, {t}_q;")
                        decl.append(f"    assign {t}_p = (TW+1)'({sa}) {'-' if k > 0 else '+'} (TW+1)'({sb});")
                        decl.append(f"    assign {t}_q = (TW+1)'({sb}) {'+' if k > 0 else '-'} (TW+1)'({sa});")
                        px = f"{t}_p * {K(c)}"
                        py = f"{t}_q * {K(c)}"
                    else:
                        decl.append(f"    logic signed [TW:0] {t}_p;")
                        decl.append(f"    assign {t}_p = (TW+1)'({sa}) + (TW+1)'({sb});")
                        decl.append(f"    logic signed [TW+15:0] {t}_m1, {t}_m2, {t}_m3;")
                        decl.append(f"    assign {t}_m1 = {t}_p * {K(c)};")
                        decl.append(f"    assign {t}_m2 = {sa} * {K(s - c)};")
                        decl.append(f"    assign {t}_m3 = {sb} * {K(c + s)};")
                        px, py = f"{t}_m1 - {t}_m3", f"{t}_m1 + {t}_m2"
                    decl.append(f"    logic signed [TW+15:0] {t}_x, {t}_y;")
                    decl.append(f"    assign {t}_x = " + (f"(TW+16)'(2047) - ({px});" if nx else f"{px} + (TW+16)'(2048);"))
                    decl.append(f"    assign {t}_y = " + (f"(TW+16)'(2047) - ({py});" if ny else f"{py} + (TW+16)'(2048);"))
                    ffs.append(f"        {nm}_{L}[{la}] <= {t}_x[12 +: TW]; {nm}_{L}[{lb}] <= {t}_y[12 +: TW];")
                else:
                    assert sa is not None and sb is not None
                    aa, bb = (b, a) if fl else (a, b)
                    sx, sy = src(aa), src(bb)
                    assert not (final and (neg_lane.get(aa, 0) or neg_lane.get(bb, 0)))
                    ffs.append(f"        {nm}_{L}[{aa}] <= clp((TW+1)'({sx}) + (TW+1)'({sy})); "
                               f"{nm}_{L}[{bb}] <= clp((TW+1)'({sx}) - (TW+1)'({sy}));")
            for k in range(N):
                if k not in touched:
                    assert L > 0
                    ffs.append(f"        {nm}_{L}[{k}] <= {'-' if final and neg_lane.get(k, 0) else ''}{nm}_{L - 1}[{k}];")
        o.extend(decl)
        w("    always_ff @(posedge clk) begin")
        o.extend(ffs)
        w("    end")
        w("")
    # ---- taps
    w("    // output: the register after the program's last level (lanes above the transform's size read zero)")
    w("    always_comb begin")
    w("        out_vec = '0;")
    w("        case (prog_q)")
    for prog in range(7):
        ni, n = PROG_NET[prog]
        net = NETS[ni]
        N = 1 << n
        op_ = g.out_perm(n, net.cls)
        L = DEPTH[prog] - 1
        w(f"            3'd{prog}: begin")
        for i in range(N):
            w(f"                out_vec[{i}*TW +: TW] = {net.name}_{L}[{op_[i][0]}];")
        w("            end")
    w("            default: ;")
    w("        endcase")
    w("    end")
    w("endmodule")
    return "\n".join(o) + "\n"


def main():
    if "--check" in sys.argv:
        check()
        return
    sys.stdout.write(emit())


if __name__ == "__main__":
    main()
