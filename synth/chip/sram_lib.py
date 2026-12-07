#!/usr/bin/env python3
"""Liberty cells for the memory macros chip_mems made (bin/chip_synth.sh), so that OpenSTA times the paths into and
out of each memory instead of cutting them at a black box.

    sram_lib.py <mems.tsv> <out.lib> <clk_to_q_ns> <setup_ns> [<out.lef> <site layer> [<um2 per bit>]]

Every macro gets one timing model, whatever its size: a synchronous read port's R<i>_Q changes <clk_to_q> after the
rising edge of R<i>_CLK, every input of a clocked port needs <setup> before that port's clock, and an asynchronous
read port is a combinational arc R<i>_A -> R<i>_Q of <clk_to_q>. The figures are the placeholder macros of
OpenROAD-flow-scripts (fakeram45: 0.305 ns, fakeram7: 0.218 ns; setup 0.050), not a memory compiler's: they make
the memory paths visible, they do not measure them. No area (memories are reported in bits). With <out.lef>, an
abstract of each macro too (a 10 x 10 um block, every pin a small rectangle on <layer>), which OpenROAD needs to
link the netlist; the abstract has no meaning beyond that. With <um2 per bit> (bin/chip_synth.sh --macro-um2 A, for
the placement experiments of docs/chip-layout.md) the abstract has a size instead: A x bits + 1000 um2, square
unless its pins need a longer edge, the pins on metal4 along the bottom and top edges, metal1 to metal4 blocked
inside. The size is an assumption (no memory compiler), there to put distance between a memory's pins and to make
the block as large as its memories would."""
import os
import re
import sys


def ports(detail):
    """'sR10x64 aR6x8 W10x64' -> [('s', 0, abits, dbits), ('a', 1, ...), ('w', 0, abits, dbits)]"""
    out, ri, wi = [], 0, 0
    for tok in detail.split():
        m = re.fullmatch(r'([sa])R(\d+)x(\d+)', tok)
        if m:
            out.append((m.group(1), ri, int(m.group(2)), int(m.group(3)))); ri += 1; continue
        m = re.fullmatch(r'W(\d+)x(\d+)', tok)
        if m:
            out.append(('w', wi, int(m.group(1)), int(m.group(2)))); wi += 1; continue
        raise SystemExit(f'sram_lib.py: port {tok!r} not understood')
    return out


def thresholds():
    """the measurement thresholds of the standard-cell library (env SRAM_LIKE: one of its liberty files), so that a
    slew crossing between a cell and a macro is not converted: with 20/80 here against Nangate45's 30/70, OpenSTA's
    conversion compounded from load pin to load pin on the decoder (x1.5 each, slews of 1e19 ns, 2026-12-05)"""
    v = {}
    names = [f'{k}_threshold_pct_{e}' for k in ('input', 'output', 'slew_lower', 'slew_upper') for e in ('rise', 'fall')]
    for line in open(os.environ['SRAM_LIKE'], errors='replace'):
        m = re.match(r'\s*(\w+)\s*:\s*([0-9.]+)\s*;', line)
        if m and m.group(1) in names + ['slew_derate_from_library'] and m.group(1) not in v:
            v[m.group(1)] = m.group(2)
        if re.match(r'\s*cell\s*\(', line):
            break
    missing = [n for n in names if n not in v]
    if missing:
        raise SystemExit(f"sram_lib.py: {os.environ['SRAM_LIKE']} lacks {missing}")
    return ''.join(f'  {k} : {x};\n' for k, x in v.items())


def main():
    tsv, out, c2q, setup = sys.argv[1], sys.argv[2], float(sys.argv[3]), float(sys.argv[4])
    rows = [l.rstrip('\n').split('\t') for l in open(tsv)][1:]
    widths = set()
    cells = []
    for r in rows:
        kind, name, detail = r[0], r[1], r[11]
        if kind not in ('SRAM', 'ROM'):
            continue
        ps = ports(detail)
        for p in ps:
            widths.update([p[2], p[3]])
        cells.append((name, ps))
    o = open(out, 'w')
    o.write('library (chip_macros) {\n  delay_model : table_lookup;\n  time_unit : "1ns";\n  voltage_unit : "1V";\n'
            '  current_unit : "1mA";\n  capacitive_load_unit (1, pf);\n  pulling_resistance_unit : "1kohm";\n'
            '  leakage_power_unit : "1nW";\n  default_max_transition : 0.5;\n  nom_voltage : 1.1;\n  nom_temperature : 25;\n  nom_process : 1;\n'
            + thresholds())
    for w in sorted(widths):
        o.write(f'  type (b{w}) {{ base_type : array; data_type : bit; bit_width : {w}; bit_from : {w - 1}; bit_to : 0; downto : true; }}\n')

    def pin(name, w, direction, body=''):
        if w == 1:
            return f'    pin ({name}) {{ direction : {direction}; capacitance : 0.002; {body} }}\n'
        return f'    bus ({name}) {{ bus_type : b{w}; direction : {direction}; capacitance : 0.002; {body} }}\n'

    def setup_arc(clk):
        return (f'timing () {{ related_pin : "{clk}"; timing_type : setup_rising; rise_constraint (scalar) {{ values ("{setup}"); }} '
                f'fall_constraint (scalar) {{ values ("{setup}"); }} }}')

    for name, ps in cells:
        o.write(f'  cell ({name}) {{\n    area : 0;\n    dont_use : true;\n')
        for kind, i, ab, db in ps:
            if kind == 's':
                clk = f'R{i}_CLK'
                o.write(f'    pin ({clk}) {{ direction : input; clock : true; capacitance : 0.002; }}\n')
                o.write(pin(f'R{i}_EN', 1, 'input', setup_arc(clk)))
                o.write(pin(f'R{i}_A', ab, 'input', setup_arc(clk)))
                o.write(pin(f'R{i}_Q', db, 'output',
                            f'timing () {{ related_pin : "{clk}"; timing_type : rising_edge; cell_rise (scalar) {{ values ("{c2q}"); }} '
                            f'cell_fall (scalar) {{ values ("{c2q}"); }} rise_transition (scalar) {{ values ("0.05"); }} fall_transition (scalar) {{ values ("0.05"); }} }}'))
            elif kind == 'a':
                o.write(pin(f'R{i}_A', ab, 'input'))
                o.write(pin(f'R{i}_Q', db, 'output',
                            f'timing () {{ related_pin : "R{i}_A"; timing_sense : non_unate; cell_rise (scalar) {{ values ("{c2q}"); }} '
                            f'cell_fall (scalar) {{ values ("{c2q}"); }} rise_transition (scalar) {{ values ("0.05"); }} fall_transition (scalar) {{ values ("0.05"); }} }}'))
            else:
                clk = f'W{i}_CLK'
                o.write(f'    pin ({clk}) {{ direction : input; clock : true; capacitance : 0.002; }}\n')
                o.write(pin(f'W{i}_EN', db, 'input', setup_arc(clk)))
                o.write(pin(f'W{i}_A', ab, 'input', setup_arc(clk)))
                o.write(pin(f'W{i}_D', db, 'input', setup_arc(clk)))
        o.write('  }\n')
    o.write('}\n')
    print(f'sram_lib.py: {len(cells)} macro cells -> {out}')
    if len(sys.argv) > 5:
        lef, layer = sys.argv[5], sys.argv[6]
        um2 = float(sys.argv[7]) if len(sys.argv) > 7 else 0.0
        bits = {r[1]: int(r[6]) for r in rows if r[0] in ('SRAM', 'ROM')}
        o = open(lef, 'w')
        o.write('VERSION 5.7 ;\nBUSBITCHARS "[]" ;\nDIVIDERCHAR "/" ;\n')
        for name, ps in cells:
            pins = []
            for kind, i, ab, db in ps:
                if kind == 's':
                    pins += [(f'R{i}_CLK', 1, 'INPUT'), (f'R{i}_EN', 1, 'INPUT'), (f'R{i}_A', ab, 'INPUT'), (f'R{i}_Q', db, 'OUTPUT')]
                elif kind == 'a':
                    pins += [(f'R{i}_A', ab, 'INPUT'), (f'R{i}_Q', db, 'OUTPUT')]
                else:
                    pins += [(f'W{i}_CLK', 1, 'INPUT'), (f'W{i}_EN', db, 'INPUT'), (f'W{i}_A', ab, 'INPUT'), (f'W{i}_D', db, 'INPUT')]
            if um2 > 0:
                sized(o, name, pins, um2 * bits[name] + 1000.0)
                continue
            o.write(f'MACRO {name}\n  CLASS BLOCK ;\n  ORIGIN 0 0 ;\n  SIZE 10 BY 10 ;\n')
            for pn, w, d in pins:
                for b in range(w):
                    n = pn if w == 1 else f'{pn}[{b}]'
                    o.write(f'  PIN {n}\n    DIRECTION {d} ;\n    USE SIGNAL ;\n    PORT\n      LAYER {layer} ;\n        RECT 0 0 0.01 0.01 ;\n    END\n  END {n}\n')
            o.write(f'END {name}\n')
        o.write('END LIBRARY\n')


def sized(o, name, pins, area):
    """a macro abstract of <area> um2 (Nangate45 grid: 0.19 um sites, 1.4 um rows, metal4 pitch 0.28)"""
    names = [(pn if w == 1 else f'{pn}[{b}]', d) for pn, w, d in pins for b in range(w)]
    per_edge = (len(names) + 1) // 2
    width = max(area ** 0.5, per_edge * 0.56 + 4.0)             # a pin every second metal4 track, on two edges
    width = round(width / 0.19 + 0.5) * 0.19
    height = max(round(area / width / 1.4 + 0.5), 4) * 1.4
    o.write(f'MACRO {name}\n  CLASS BLOCK ;\n  ORIGIN 0 0 ;\n  SIZE {width:.3f} BY {height:.3f} ;\n  SYMMETRY X Y ;\n')
    step = (width - 4.0) / per_edge
    for i, (n, d) in enumerate(names):
        x = 2.0 + (i // 2) * step
        y0, y1 = (0.0, 0.5) if i % 2 == 0 else (height - 0.5, height)
        o.write(f'  PIN {n}\n    DIRECTION {d} ;\n    USE SIGNAL ;\n    PORT\n      LAYER metal4 ;\n        RECT {x:.3f} {y0:.3f} {x + 0.14:.3f} {y1:.3f} ;\n    END\n  END {n}\n')
    o.write('  OBS\n')
    for layer in ('metal1', 'metal2', 'metal3', 'metal4'):
        o.write(f'    LAYER {layer} ;\n      RECT 0.5 1.0 {width - 0.5:.3f} {height - 1.0:.3f} ;\n')
    o.write(f'  END\nEND {name}\n')


if __name__ == '__main__':
    main()
