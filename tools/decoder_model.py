#!/usr/bin/env python3
"""decoder_model.py <stream.ivf> [--fps F] [--level X.Y] [--delay D] [--clocks recon.csv --mhz F,...] [--pool 10,12,...]

The 4K60 requirement in AV1's own terms (K60-181, docs/decoder-model.md): the level limits of section A.3 and the
decoder model of Annex E, run over a real stream.

Without --clocks it prints what the stream signals (level, tier, timing, initial display delay), checks it against
the level's table, and runs the model in resource availability mode (E.3.1): a decoder that takes
lumaSamples / MaxDecodeRate for every frame whatever is in it, with a pool of 10 frame buffers, starting the display
when D decoded frames are in the pool. That run gives the display schedule the stream is entitled to.

With --clocks (the card's per-frame counters, as tools/chip_buffer.py reads them) it runs the same process with OUR
decoder in the model's place: frame i takes clocks_i / F, the display keeps the model's schedule, the pool has P
buffers. It prints the late pictures at each --mhz and the smallest clock with none, per pool size. --extra adds
whole pictures of display delay beyond the model's (chip_buffer.py's k, on top of what the standard already gives).

The process is E.5.2's decode_process with the reading libaom's av1/encoder/level.c gives the two places where the
spec's pseudo-code cannot run as written (see the doc): every shown frame is held for the display from the moment
it is decoded, and frames shown before the initial delay is known get their presentation times when it is.
  --fps     pictures a second shown (default: the stream's timing_info, else the IVF time stamps)
  --level   run the model for this level instead of the one signalled
  --delay   D, decoded frames in the pool before the first picture (default: signalled, else the standard's 10)"""
import argparse
import csv
import os
import statistics
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'tb'))
import obu_parser  # noqa: E402

# A.3: level -> MaxPicSize, MaxHSize, MaxVSize, MaxDisplayRate, MaxDecodeRate, MaxHeaderRate, MainMbps, HighMbps,
#               MaxTiles, MaxTileCols, MainCR, HighCR   (read from third_party/spec/av1-spec.txt, 2026-12-12)
LEVELS = {
    '2.0': (147456, 2048, 1152, 4423680, 5529600, 150, 1.5, None, 8, 4, 2, None),
    '2.1': (278784, 2816, 1584, 8363520, 10454400, 150, 3.0, None, 8, 4, 2, None),
    '3.0': (665856, 4352, 2448, 19975680, 24969600, 150, 6.0, None, 16, 6, 2, None),
    '3.1': (1065024, 5504, 3096, 31950720, 39938400, 150, 10.0, None, 16, 6, 2, None),
    '4.0': (2359296, 6144, 3456, 70778880, 77856768, 300, 12.0, 30.0, 32, 8, 4, 4),
    '4.1': (2359296, 6144, 3456, 141557760, 155713536, 300, 20.0, 50.0, 32, 8, 4, 4),
    '5.0': (8912896, 8192, 4352, 267386880, 273715200, 300, 30.0, 100.0, 64, 8, 6, 4),
    '5.1': (8912896, 8192, 4352, 534773760, 547430400, 300, 40.0, 160.0, 64, 8, 8, 4),
    '5.2': (8912896, 8192, 4352, 1069547520, 1094860800, 300, 60.0, 240.0, 64, 8, 8, 4),
    '5.3': (8912896, 8192, 4352, 1069547520, 1176502272, 300, 60.0, 240.0, 64, 8, 8, 4),
    '6.0': (35651584, 16384, 8704, 1069547520, 1176502272, 300, 60.0, 240.0, 128, 16, 8, 4),
    '6.1': (35651584, 16384, 8704, 2139095040, 2189721600, 300, 100.0, 480.0, 128, 16, 8, 4),
    '6.2': (35651584, 16384, 8704, 4278190080, 4379443200, 300, 160.0, 800.0, 128, 16, 8, 4),
    '6.3': (35651584, 16384, 8704, 4278190080, 4706009088, 300, 160.0, 800.0, 128, 16, 8, 4),
}
BUFFER_POOL_MAX_SIZE = 10           # section 3
DECODER_BUFFER_DELAY = 70000        # E.3.1 default, in 1/90000 s: when the first frame's decode starts


def level_name(idx):
    return f"{2 + (idx >> 2)}.{idx & 3}"


class Frame:
    __slots__ = ('existing', 'shown', 'ftype', 'refresh', 'to_show', 'luma', 'tiles', 'tile_cols', 'tu')


def read_stream(path):
    """-> (sequence header, frames in decode order, temporal units as (first frame index, bytes, pts))."""
    data = open(path, 'rb').read()
    assert data[:4] == b'DKIF', 'an IVF file is needed (time stamps, temporal unit sizes)'
    rate, scale = int.from_bytes(data[16:20], 'little'), int.from_bytes(data[20:24], 'little')
    d = obu_parser.Decoder()
    off = int.from_bytes(data[6:8], 'little')
    tus = []
    while off + 12 <= len(data):
        sz = int.from_bytes(data[off:off + 4], 'little')
        pts = int.from_bytes(data[off + 4:off + 12], 'little')
        off += 12
        tus.append((len(d.frame_headers), sz, pts * scale / rate))
        d.feed_temporal_unit(data[off:off + sz])
        off += sz
    frames = []
    bounds = [t[0] for t in tus] + [len(d.frame_headers)]
    for t in range(len(tus)):
        for i in range(bounds[t], bounds[t + 1]):
            h = d.frame_headers[i]
            f = Frame()
            f.existing = h.show_existing_frame
            f.shown = 1 if (h.show_existing_frame or h.show_frame) else 0
            f.ftype = h.frame_type
            f.refresh = h.refresh_frame_flags
            f.to_show = getattr(h, 'frame_to_show_map_idx', -1)
            f.luma = h.UpscaledWidth * h.FrameHeight
            f.tiles = getattr(h, 'TileCols', 0) * getattr(h, 'TileRows', 0)
            f.tile_cols = getattr(h, 'TileCols', 0)
            f.tu = t
            frames.append(f)
    return d.seq, frames, tus


def time_to_decode(seq, frames, max_decode_rate):
    """E.4.6 for every frame that is decoded (show_existing_frame = 0), in decode order."""
    whole = (seq.max_frame_width_minus_1 + 1) * (seq.max_frame_height_minus_1 + 1)
    out = []
    for f in frames:
        if not f.existing:
            intra = f.ftype in (obu_parser.KEY_FRAME, obu_parser.INTRA_ONLY_FRAME)
            out.append((f.luma if intra else whole) / max_decode_rate)
    return out


def run(frames, ttd, interval, delay, pool=BUFFER_POOL_MAX_SIZE, schedule=None):
    """E.5.2 decode_process, resource availability mode. ttd: seconds for each decoded frame. schedule: the
    presentation time of picture 0 when it is fixed from outside (our decoder against the model's schedule);
    None = the model finds it (InitialPresentationDelay, when `delay` frames are in the pool).
    -> dict: status, ipd, late (list of (picture, seconds late)), slack (smallest presentation - done, seconds),
             in_pool (most buffers in use), waited (seconds the decoder stood still for a free buffer), end."""
    dec = [0] * pool            # DecoderRefCount
    ply = [0] * pool            # PlayerRefCount
    pt = [None] * pool          # PresentationTimes
    disp = [-1] * pool
    ftype = [None] * pool
    vbi = [-1] * 8
    time = 0.0
    ipd = schedule
    dfg = shown = -1
    late, slack, in_pool, waited = [], None, 0, 0.0
    res = dict(status='ok')

    def update_ref(idx, flags):
        for i in range(8):
            if flags & (1 << i):
                if vbi[i] != -1:
                    dec[vbi[i]] -= 1
                vbi[i] = idx
                dec[idx] += 1

    for f in frames:
        if f.existing:
            di = vbi[f.to_show]
            if di < 0:
                res['status'] = 'DECODE_EXISTING_FRAME_BUF_EMPTY'
                break
            if ftype[di] == obu_parser.KEY_FRAME:
                update_ref(di, 0xFF)
        else:
            dfg += 1
            # time_next_buffer_is_free
            if dfg == 0:
                removal = DECODER_BUFFER_DELAY / 90000
            elif any(dec[k] == 0 and ply[k] == 0 for k in range(pool)):
                removal = time
            else:
                cand = [pt[k] for k in range(pool) if dec[k] == 0 and pt[k] is not None]
                if not cand:
                    res['status'] = 'DECODE_FRAME_BUF_UNAVAILABLE'
                    break
                removal = max(time, min(cand))
                waited += removal - time
            # start_decode_at_removal_time
            for k in range(pool):
                if ply[k] > 0 and pt[k] is not None and pt[k] <= removal:
                    ply[k] = 0
                    if dec[k] == 0:
                        pt[k], disp[k] = None, -1
            time = removal + ttd[dfg]
            free = [k for k in range(pool) if dec[k] == 0 and ply[k] == 0]
            if not free:
                res['status'] = 'DECODE_FRAME_BUF_UNAVAILABLE'
                break
            di = free[0]
            ftype[di] = f.ftype
            update_ref(di, f.refresh)
            if ipd is None and sum(1 for k in range(pool) if dec[k] or ply[k]) >= delay - 1:
                ipd = time
                for k in range(pool):
                    if ply[k]:
                        pt[k] = ipd + disp[k] * interval
        if f.shown:
            shown += 1
            ply[di] += 1
            disp[di] = shown
            if ipd is not None:
                pt[di] = ipd + shown * interval
                s = pt[di] - time
                slack = s if slack is None else min(slack, s)
                if s < -1e-12:
                    late.append((shown, -s))
        in_pool = max(in_pool, sum(1 for k in range(pool) if dec[k] or ply[k]))
    res.update(ipd=ipd, late=late, slack=slack, in_pool=in_pool, waited=waited, end=time, pictures=shown + 1)
    return res


def min_clock(frames, clocks, interval, delay, pool, schedule):
    """Smallest clock (Hz) at which run() has no late picture and never runs out of buffers; None if 2 GHz fails."""
    def ok(f):
        r = run(frames, [c / f for c in clocks], interval, delay, pool, schedule)
        return r['status'] == 'ok' and not r['late']
    lo, hi = 1e6, 2e9
    if not ok(hi):
        return None
    while hi - lo > 0.25e6:
        mid = (lo + hi) / 2
        lo, hi = (lo, mid) if ok(mid) else (mid, hi)
    return hi


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('stream'); ap.add_argument('--fps', type=float); ap.add_argument('--level')
    ap.add_argument('--delay', type=int); ap.add_argument('--clocks'); ap.add_argument('--mhz', default='')
    ap.add_argument('--pool', default='10,12,14,18'); ap.add_argument('--extra', default='0,2,4')
    a = ap.parse_args()
    seq, frames, tus = read_stream(a.stream)
    name = os.path.basename(a.stream)
    decoded = [f for f in frames if not f.existing]
    n_shown = sum(f.shown for f in frames)

    # what the stream signals
    sig = level_name(seq.seq_level_idx[0])
    lvl = a.level or sig
    if lvl not in LEVELS:
        sys.exit(f"{name}: level {lvl} (seq_level_idx {seq.seq_level_idx[0]}) has no row in A.3's table; give --level")
    pic, hs, vs, disp_rate, dec_rate, hdr_rate, main_mbps, high_mbps, max_tiles, max_cols, main_cr, high_cr = LEVELS[lvl]
    if a.fps:
        fps, fps_src = a.fps, '--fps'
    elif seq.timing_info_present_flag and seq.equal_picture_interval:
        fps = seq.time_scale / (seq.num_units_in_display_tick * (seq.num_ticks_per_picture_minus_1 + 1))
        fps_src = 'timing_info'
    else:
        fps = 1 / statistics.median(b[2] - a_[2] for a_, b in zip(tus, tus[1:]))
        fps_src = 'IVF time stamps (median step)'
    interval = 1 / fps
    idd = seq.initial_display_delay_minus_1[0]
    delay = a.delay or (idd + 1 if idd is not None else BUFFER_POOL_MAX_SIZE)
    w, h = seq.max_frame_width_minus_1 + 1, seq.max_frame_height_minus_1 + 1
    print(f"{name}: {len(frames)} frame headers = {len(decoded)} decoded + {len(frames) - len(decoded)} show-existing; "
          f"{n_shown} pictures shown in {len(tus)} temporal units; max frame {w}x{h}")
    print(f"  signals: level {sig} (seq_level_idx {seq.seq_level_idx[0]}), tier {seq.seq_tier[0]}, profile {seq.seq_profile}; "
          f"timing_info {'present' if seq.timing_info_present_flag else 'absent'}, decoder model info "
          f"{'present' if seq.decoder_model_info_present_flag else 'absent'}, initial display delay "
          f"{'%d frames' % (idd + 1) if idd is not None else 'not signalled (the standard takes 10)'}")
    print(f"  {fps:.3f} pictures a second from {fps_src}; model run for level {lvl}, D = {delay}")

    # A.3 against the level
    secs = n_shown / fps
    bits = sum(t[1] for t in tus) * 8
    win = max(sum(t[1] for t in tus if t0[2] <= t[2] < t0[2] + 1) for t0 in tus) * 8
    hdrs = max(sum(1 for f in decoded if t0[2] <= tus[f.tu][2] < t0[2] + 1) for t0 in tus)
    mbps = main_mbps if seq.seq_tier[0] == 0 else high_mbps
    # A.3: CompressedRatio = UnCompressedSize / CompressedSize >= Max(0.8, MinCompBasis * SpeedAdj)
    factor = {0: 15, 1: 30}.get(seq.seq_profile, 36)
    speed_adj = (len(decoded) * w * h / secs) / disp_rate
    min_ratio = max(0.8, (main_cr if seq.seq_tier[0] == 0 else high_cr) * speed_adj)
    frame_cap = int(((w * h * factor) >> 3) / min_ratio) + 128
    rows = [
        ('largest frame, luma samples', max(f.luma for f in frames), pic, 'MaxPicSize'),
        ('display rate, samples/s (largest frame x pictures/s)', max(f.luma for f in frames) * fps, disp_rate, 'MaxDisplayRate'),
        ('decode rate, samples/s (decoded frames x max frame / clip seconds)', len(decoded) * w * h / secs, dec_rate, 'MaxDecodeRate'),
        ('frame headers in the busiest second (by time stamp)', hdrs, hdr_rate, 'MaxHeaderRate'),
        ('tiles in a frame', max(f.tiles for f in frames), max_tiles, 'MaxTiles'),
        ('tile columns', max(f.tile_cols for f in frames), max_cols, 'MaxTileCols'),
        ('Mbit/s over the clip', bits / secs / 1e6, mbps, 'tier Mbps'),
        ('Mbit in the busiest second', win / 1e6, mbps, 'tier Mbps (1 s of buffer)'),
        ('largest temporal unit, bytes (a frame may be at most the limit)', max(t[1] for t in tus), frame_cap,
         f'MinPicCompressRatio {min_ratio:.2f}'),
    ]
    print(f"  against level {lvl} (A.3):")
    for what, v, lim, lname in rows:
        print(f"    {what:<68} {v:>16,.1f}  of {lim:>14,}  {lname:<26} {'ok' if v <= lim else 'OVER'}")

    # the model
    ttd = time_to_decode(seq, frames, dec_rate)
    m = run(frames, ttd, interval, delay)
    t0 = DECODER_BUFFER_DELAY / 90000
    print(f"  model (E.5.2, resource availability, 10 buffers): a {w}x{h} frame takes {1000 * w * h / dec_rate:.3f} ms "
          f"= 1/{dec_rate / (w * h):.2f} s; picture interval {1000 * interval:.3f} ms")
    if m['status'] != 'ok' or m['ipd'] is None:
        print(f"    status {m['status']}; display {'never starts (D frames never in the pool)' if m['ipd'] is None else 'started'}")
        return
    print(f"    first picture {1000 * (m['ipd'] - t0):.1f} ms after decoding starts ({(m['ipd'] - t0) / interval:.2f} picture intervals); "
          f"late pictures {len(m['late'])}; smallest slack {1000 * m['slack']:.2f} ms; most buffers in use {m['in_pool']}; "
          f"stood still for a buffer {1000 * m['waited']:.0f} ms of {1000 * (m['end'] - t0):.0f}")
    if not a.clocks:
        return

    # our decoder in the model's place
    r = list(csv.DictReader(open(a.clocks)))
    clocks = [sum(int(v) for k, v in x.items() if k.startswith('B_')) for x in r]
    if len(clocks) != len(decoded):
        sys.exit(f"{a.clocks}: {len(clocks)} frames, the stream decodes {len(decoded)}")
    pools = [int(x) for x in a.pool.split(',')]
    extras = [int(x) for x in a.extra.split(',')]
    print(f"  our decoder ({a.clocks}: clocks mean {sum(clocks) // len(clocks):,}, worst {max(clocks):,}); a frame at the "
          f"model's pace = {w * h / dec_rate * 1e6:,.0f} clocks x MHz")
    print("  smallest clock with no late picture, MHz, by frame buffers (rows) and pictures of display delay beyond "
          "the model's schedule (columns):")
    print('    buffers  ' + '  '.join(f"+{e:<4}" for e in extras))
    for p in pools:
        cells = []
        for e in extras:
            f = min_clock(frames, clocks, interval, delay, p, m['ipd'] + e * interval)
            cells.append(f"{f / 1e6:5.0f}" if f else '  n/a')
        print(f"    {p:>7}  " + '  '.join(cells))
    for f in [float(x) * 1e6 for x in a.mhz.split(',') if x]:
        for p in pools:
            o = run(frames, [c / f for c in clocks], interval, delay, p, m['ipd'])
            worst = max((x[1] for x in o['late']), default=0)
            print(f"    at {f / 1e6:.0f} MHz, {p} buffers, the model's schedule: {o['status']}, late pictures {len(o['late'])} of "
                  f"{o['pictures']}, worst {1000 * worst:.1f} ms late, most buffers in use {o['in_pool']}")


if __name__ == '__main__':
    main()
