#!/usr/bin/env python3
"""chip_scoreboard.py --image u200-<tag>-<sha> [--chip DIR] [--clips A,B] [--append docs/checkpoints/chip.csv]

The chip scoreboard of a commit as one row (WF-49, K60-180; docs/checkpoints/README.md, "The chip line"):
  need   the chip clock each clip needs so that no picture is late with k = 0, 2, 4, 8 pictures of head start
         (tools/chip_buffer.py), from the card's per-frame clock counters of the image (the counter pass of
         bin/clips4k.sh: ~/measure4k/recon_<clip>_<image>.csv), with each clip's worst and mean frame in clocks
  reach  the clock the whole decoder reaches in a bin/chip_synth.sh run (default ~/chip/decoder-nangate45-<sha>):
         the worst block of path group clk (tools/chip_ends.py), the next ones, the endpoints that miss 400 MHz, and
         the worst clk2x path's delay (the double-pumped frame memory, timed at half the period; see the README)
  size   NAND2-equivalents of logic, flip-flops, SRAM and ROM macro bits (tools/chip_figures.py's total line)
  margin reach / the larger need at k = 4
The card run is main Claw's; this reads its files. Everything it reads is checked: the chip run must be the decoder
target at the image's commit, the counters must have one row per coded frame of the clip, and the clip's checked pass
must have shown every picture identical. Any miss aborts with the reason (exit 1); a chip run that is missing aborts
with the command that makes it (exit 2). Without --append the row is printed only."""
import argparse
import csv
import datetime
import os
import re
import subprocess
import sys
from zoneinfo import ZoneInfo

here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, here)
from chip_buffer import need          # noqa: E402
from chip_ends import by_block, TARGETS  # noqa: E402

KS = (0, 2, 4, 8)
M4K = os.environ.get('MEASURE4K', os.path.expanduser('~/measure4k'))   # the card runs' directory (MEASURE4K: a test's)


def die(msg, rc=1):
    print(f"chip_scoreboard.py: {msg}", file=sys.stderr)
    sys.exit(rc)


def clip_summary(image, clip):
    """shown pictures, identical pictures and coded frames of <clip> in ~/measure4k/clips4k_<image>.txt"""
    f = os.path.join(M4K, f'clips4k_{image}.txt')
    if not os.path.exists(f):
        die(f"no {f} (bin/clips4k.sh writes it)")
    sec, lines = None, []
    for line in open(f):
        m = re.match(r'== (\S+) \(', line)
        if m:
            sec = m.group(1)
            continue
        if sec == clip:
            lines.append(line)
    if not lines:
        die(f"{f} has no section for {clip}")
    shown = coded = ident = None
    for line in lines:
        m = re.search(r'checked rc=0 identical (\d+) other (\d+).*; (\d+) of (\d+) pictures output', line)
        if m and line.startswith('checked'):
            ident, other, out, exp = (int(x) for x in m.groups())
            if other or out != exp or ident != exp:
                die(f"{clip}: the checked pass is not clean: {line.strip()}")
            shown = exp
        m = re.search(r'perf_\S+\.csv: (\d+) frames', line)
        if m:
            coded = int(m.group(1))
    if shown is None:
        die(f"{clip}: no clean 'checked rc=0 identical N other 0 ... N of N pictures output' line in {f}")
    if coded is None:
        die(f"{clip}: no 'perf_<clip>_<image>.csv: N frames' line in {f}")
    return shown, ident, coded


def clip_need(image, clip):
    shown, ident, coded = clip_summary(image, clip)
    f = os.path.join(M4K, f'recon_{clip}_{image}.csv')
    if not os.path.exists(f):
        die(f"no {f} (the counter pass of bin/clips4k.sh writes it)")
    rows = list(csv.DictReader(open(f)))
    c = [sum(int(v) for k, v in r.items() if k.startswith('B_')) for r in rows]
    if len(c) != coded:
        die(f"{f}: {len(c)} rows, the clip has {coded} coded frames")
    if min(c) <= 0:
        die(f"{f}: a frame with no clocks (frame {c.index(min(c))})")
    T = shown / len(c) / 60.0
    return {'clip': clip, 'shown': shown, 'identical': ident, 'coded': len(c),
            'need': [need(c, T, k) / 1e6 for k in KS], 'worst': max(c), 'mean': sum(c) / len(c), 'file': f}


def chip_reach(chip, sha):
    cfgf = os.path.join(chip, 'config.txt')
    if not os.path.exists(os.path.join(chip, 'sta_ends.txt')):
        die(f"no chip run in {chip}: make it with (on atium, in a checkout of {sha}, about 3.5 h, 80 GB):\n"
            f"  ramq run - --base-gb 80 --per-worker-gb 0 --max-width 1 --label chip-synth --name chip-dec-{sha} --detach "
            f"--log ~/chip/chip-dec-{sha}.log -- bin/chip_synth.sh decoder --lib nangate45 --no-repair-timing", 2)
    words = open(cfgf).readline().split()
    cfg = dict(zip(words[0::2], words[1::2]))
    if cfg.get('target') != 'decoder':
        die(f"{cfgf}: target {cfg.get('target')}, not decoder")
    if not sha.startswith(cfg.get('commit', '?')) and not cfg.get('commit', '?').startswith(sha):
        die(f"{cfgf}: commit {cfg.get('commit')}, the image is {sha}")
    if cfg.get('async_macros', 'no') != 'no':
        die(f"{cfgf}: an --async-macros run (the bound, not the RTL as written)")
    period = int(cfg['clock_ps']) / 1000.0
    rows = by_block(os.path.join(chip, 'sta_ends.txt'), period, 'clk')
    if not rows:
        die(f"{chip}/sta_ends.txt: no endpoints in path group clk")
    rows2x = by_block(os.path.join(chip, 'sta_ends.txt'), period / 2, 'clk2x')
    i400 = TARGETS.index(400)
    p = subprocess.run([sys.executable, os.path.join(here, 'chip_figures.py'), chip, '--depth', '0'],
                       capture_output=True, text=True)
    m = re.search(r'total: logic (\d+) um2 = ([0-9.]+) M NAND2-eq, (\d+) flip-flops, SRAM macros (\d+) bits .*?, '
                  r'ROM macros (\d+) bits', p.stdout)
    if p.returncode or not m:
        die(f"tools/chip_figures.py {chip}: no total line (rc {p.returncode}): {(p.stderr or p.stdout)[-300:]}")
    return {'lib': cfg.get('lib'), 'commit': cfg.get('commit'), 'reach': 1000.0 / rows[0][0], 'reach_block': rows[0][1],
            'next': rows[1:4], 'miss400': sum(r[2][i400] for r in rows),
            'clk2x_ns': rows2x[0][0] if rows2x else None,
            'nand2_m': float(m.group(2)), 'ff': int(m.group(3)), 'sram': int(m.group(4)), 'rom': int(m.group(5))}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--image', required=True, help='u200-<tag>-<sha>: the image whose card counters are read')
    ap.add_argument('--chip', help='the bin/chip_synth.sh decoder run (default ~/chip/decoder-nangate45-<sha>)')
    ap.add_argument('--clips', default='4thTTlsnjFo,taras-YGehldC-PA')
    ap.add_argument('--append', help='the ledger to append the row to (docs/checkpoints/chip.csv)')
    a = ap.parse_args()
    m = re.fullmatch(r'u\d+-[A-Za-z0-9]+-([0-9a-f]{7,40})', a.image)
    if not m:
        die(f"--image {a.image}: not u200-<tag>-<sha>")
    sha = m.group(1)
    chip = a.chip or os.path.expanduser(f'~/chip/decoder-nangate45-{sha}')
    clips = a.clips.split(',')
    if len(clips) != 2:
        die('--clips: two clips (the ledger has columns for two)')
    r = chip_reach(chip, sha)
    cs = [clip_need(a.image, c) for c in clips]
    need4 = max(c['need'][KS.index(4)] for c in cs)
    now = datetime.datetime.now(ZoneInfo('America/Los_Angeles'))
    row = {'written_pt': now.strftime('%Y-%m-%d %H:%M'), 'commit': sha, 'image': a.image, 'chip_run': os.path.basename(chip.rstrip('/')),
           'lib': r['lib'], 'reach_mhz': f"{r['reach']:.0f}", 'reach_block': r['reach_block'],
           'next_blocks': '; '.join(f"{b} {1000 / w:.0f}" for w, b, _, _ in r['next']), 'miss_400': r['miss400'],
           'clk2x_worst_ns': '' if r['clk2x_ns'] is None else f"{r['clk2x_ns']:.3f}",
           'nand2_eq_m': f"{r['nand2_m']:.3f}", 'flip_flops': r['ff'], 'sram_mbit': f"{r['sram'] / 1e6:.1f}",
           'rom_kbit': f"{r['rom'] / 1e3:.0f}"}
    for tag, c in zip('ab', cs):
        row[f'clip_{tag}'] = c['clip']
        row[f'{tag}_shown'] = c['shown']
        row[f'{tag}_identical'] = c['identical']
        for k, n in zip(KS, c['need']):
            row[f'{tag}_need_k{k}'] = f"{n:.0f}"
        row[f'{tag}_worst_frame_mclk'] = f"{c['worst'] / 1e6:.2f}"
        row[f'{tag}_mean_frame_mclk'] = f"{c['mean'] / 1e6:.2f}"
    row['margin_k4'] = f"{r['reach'] / need4:.3f}"
    print(f"{a.image} / {row['chip_run']} ({r['lib']}):")
    print(f"  reach {row['reach_mhz']} MHz before layout, worst block {r['reach_block']}; next {row['next_blocks']}; "
          f"{r['miss400']} endpoints miss 400 MHz; clk2x worst path {row['clk2x_worst_ns']} ns")
    print(f"  size {row['nand2_eq_m']} M NAND2-eq, {r['ff']:,} flip-flops, SRAM {row['sram_mbit']} Mbit, ROM {row['rom_kbit']} kbit")
    for c in cs:
        print(f"  need {c['clip']} ({c['coded']} coded, {c['shown']} shown, {c['identical']} identical on the card): "
              + ', '.join(f"k={k} {n:.0f}" for k, n in zip(KS, c['need']))
              + f" MHz; worst frame {c['worst']:,} clocks, mean {c['mean']:,.0f}  [{c['file']}]")
    print(f"  margin at k=4: reach / need = {row['margin_k4']}")
    if a.append:
        new = not os.path.exists(a.append) or os.path.getsize(a.append) == 0
        if not new:
            head = open(a.append).readline().strip().split(',')
            if head != list(row):
                die(f"{a.append}: its header differs from this row's columns")
        with open(a.append, 'a', newline='') as f:
            w = csv.DictWriter(f, fieldnames=list(row))
            if new:
                w.writeheader()
            w.writerow(row)
        print(f"  appended to {a.append}")


if __name__ == '__main__':
    main()
