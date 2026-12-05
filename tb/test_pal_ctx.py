"""The palette colour context (rtl/pal_ctx.sv, a case analysis) against the specification's procedure
(tile_model.TileDecoder.get_palette_color_context: scores, selection sort, hash), on every input: 2 flags and three
3-bit neighbours, 2048 cases. A neighbour that does not exist is driven with every value too, so the test also shows
it is not looked at."""
import sys
from pathlib import Path

import cocotb
from cocotb.triggers import Timer

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "tools"))
import tile_model as tm          # noqa: E402


def model(has_l, has_a, lv, alv, av):
    """The specification's context and colour order of a pixel whose existing neighbours hold lv / alv / av."""
    r, c = (1 if has_a else 0), (1 if has_l else 0)
    cmap = [[7, 7], [7, 7]]
    if has_l:
        cmap[r][0] = lv
    if has_a:
        cmap[0][c] = av
    if has_l and has_a:
        cmap[0][0] = alv
    return tm.TileDecoder.get_palette_color_context(None, cmap, r, c, tm.PALETTE_COLORS)


@cocotb.test()
async def pal_ctx_exhaustive(dut):
    n = 0
    seen_ctx = set()
    for x in range(1 << 11):
        has_l, has_a, lv, alv, av = x & 1, (x >> 1) & 1, (x >> 2) & 7, (x >> 5) & 7, (x >> 8) & 7
        dut.has_l.value = has_l; dut.has_a.value = has_a; dut.lv.value = lv; dut.alv.value = alv; dut.av.value = av
        await Timer(1, "ns")
        cc = int(dut.cc.value)
        got = (cc >> 24, [(cc >> (3 * k)) & 7 for k in range(8)])
        ctx, order = model(has_l, has_a, lv, alv, av)
        if ctx < 0:
            ctx = 0     # no neighbour at all (hash 0, -1 in the specification's table): only pixel (0, 0), which has no context
        assert got == (ctx, order), f"has_l {has_l} has_a {has_a} lv {lv} alv {alv} av {av}: rtl ctx {got[0]} order {got[1]}, model ctx {ctx} order {order}"
        seen_ctx.add(ctx); n += 1
    assert seen_ctx == {0, 1, 2, 3, 4}, f"contexts seen: {sorted(seen_ctx)}"
    dut._log.info(f"OK: {{'cases': {n}, 'contexts': {sorted(seen_ctx)}}}")
