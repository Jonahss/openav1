# Decoder footprint on the U200 (K60-146, 2026-12-01)

Image `u200-k4bx80-3a22c6e` (80 MHz, MET), routed: 748,232 LUT (63.29 %), CLB 129,384 (87.55 %), 297,630 FF,
block RAM 1,833 tiles (84.86 %), URAM 832 (86.67 %), DSP 2,175 (31.80 %) (`impl_util.rpt`). The decoder `u_dec`:
658,359 LUT, 195,130 FF; CLB sites holding one of its cells 110,936 of 147,780 (75.07 %). Largest blocks:

| block | LUT | FF | LUTRAM | RAMB36 | URAM | DSP | CLB sites | repeats |
|---|---|---|---|---|---|---|---|---|
| `u_fc` filter chain | 251,262 | 83,095 | 7,982 | 386 | 0 | 1,036 | 41,558 | 3 planes: luma 108,769, chroma 71,679 + 71,414 |
| `u_ts` tile engines | 196,779 | 63,131 | 25,232 | 196 | 192 | 120 | 34,262 | 4 engines (TE 4): 45,463 .. 46,878 each + rec_fifo 2,061 .. 3,575 |
| `u_rc` reconstruction | 150,478 | 35,619 | 9,040 | 123 | 0 | 960 | 30,090 | 1 stage (all of it repeats per stage) |
| `u_rc/u_itx` inverse transform | 49,369 | 10,775 | 1,664 | 0 | 0 | 194 | 8,876 | per stage |
| `u_fc/*/u_cdef/u_row` CDEF line filter | 21,704 .. 22,454 | 6,171 | 0 | 0 | 0 | 0 | 4,100 .. 4,357 | per plane (x3, 8 lanes each) |
| `g_fb0_uram.u_fb` frame memory 0 | 19,212 | 813 | 0 | 0 | 240 | 0 | 4,654 | 1 (reduced in reduction 2) |
| `u_mi` mode-info store | 18,640 | 4,518 | 0 | 38 | 128 | 0 | 3,661 | 1 (reduced in reduction 1) |
| `u_ts/*/u_blk` block syntax | 18,029 .. 18,041 | 6,664 .. 6,670 | 598 | 0 | 0 | 11 | 4,135 .. 4,957 | per engine (x4) |
| `g_fb2_uram.u_fb2` frame memory 2 | 12,529 | 463 | 0 | 0 | 144 | 0 | 2,919 | 1 (reduced in reduction 2) |
| shell: `xdma` 54,418, `ddr` 18,376, `sc_mem` 6,884, `dec_host` registers 8,113 | | | | | | | | |

Read with `bin/footprint.sh <image> <out>` (`fpga/u200/footprint.tcl`: the routed checkpoint opened read-only through
ramq, 528 s, peak 12.0 GB), then `tools/footprint.py <out>` (this table and the census below),
`tools/footprint_mem.py <out>/cells.tsv` (storage by array). The files of this census: atium
`~/fork/footprint/k4bx80/` (`util_hier.rpt` full depth, `ram_util.rpt`, `cells.tsv`, `census.txt`, `mem.txt`).

## Census by block

Descending from `u_dec` until a block is under 10,000 LUTs; children under 1,000 LUTs are summed in one row, and
`(own)` is what sits in the block itself (the report's total minus its children: LUT combining across a boundary can
make it negative). LUT = logic + LUT RAM + SRL as Vivado counts LUT sites. CLB = SLICE sites holding at least one
of the block's cells (a site shared by two blocks counts for both, so the column does not add up). Repeats: `g_p[0]`
is luma and `g_p[1..2]` chroma (per plane); `g_e[0..3]` are the four tile engines (TE 4); all of `u_rc` repeats per
reconstruction stage (one stage in this image).

| block | module | LUT | logic | LUTRAM | SRL | FF | RAMB36 | RAMB18 | URAM | DSP | CLB |
|---|---|---|---|---|---|---|---|---|---|---|---|
| u_dec | dec_top | 658359 | 615615 | 42272 | 472 | 195130 | 1625 | 185 | 832 | 2172 | 110936 |
| &nbsp;&nbsp;u_fc | fc_top | 251262 | 243171 | 7982 | 109 | 83095 | 386 | 75 | 0 | 1036 | 41558 |
| &nbsp;&nbsp;&nbsp;&nbsp;g_p[0].u_pl | fc_plane | 108769 | 106072 | 2660 | 37 | 28786 | 124 | 25 | 0 | 406 | 19578 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_cdef | cdef_stream | 41357 | 40027 | 1320 | 10 | 14373 | 16 | 0 | 0 | 91 | 7127 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_row | cdef_row | 22454 | 22453 | 0 | 1 | 6171 | 0 | 0 | 0 | 0 | 4357 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_dir | cdef_dir | 10181 | 10180 | 0 | 1 | 381 | 0 | 0 | 0 | 90 | 1814 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_cb[1].u_c | lf_cbuf__parameterized1 | 2429 | 2209 | 220 | 0 | 0 | 0 | 0 | 0 | 0 | 893 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_cb[0].u_c | lf_cbuf__parameterized1 | 1630 | 1410 | 220 | 0 | 0 | 0 | 0 | 0 | 0 | 725 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(4 more under 1000 LUT) |  | 907 | 27 | 880 | 0 | 0 | 0 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 3756 | 3748 | 0 | 8 | 7821 | 16 | 0 | 0 | 1 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_lf | lf_stream | 35232 | 34582 | 650 | 0 | 4732 | 11 | 0 | 0 | 0 | 6570 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_av[3].u_f | lf_filt | 4052 | 4052 | 0 | 0 | 186 | 0 | 0 | 0 | 0 | 792 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_av[1].u_f | lf_filt | 4050 | 4050 | 0 | 0 | 186 | 0 | 0 | 0 | 0 | 741 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_av[2].u_f | lf_filt | 4045 | 4045 | 0 | 0 | 186 | 0 | 0 | 0 | 0 | 742 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_av[0].u_f | lf_filt | 4038 | 4038 | 0 | 0 | 186 | 0 | 0 | 0 | 0 | 768 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_bh[3].u_f | lf_filt | 3598 | 3598 | 0 | 0 | 185 | 0 | 0 | 0 | 0 | 687 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_bh[0].u_f | lf_filt | 3587 | 3587 | 0 | 0 | 185 | 0 | 0 | 0 | 0 | 687 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_bh[1].u_f | lf_filt | 3578 | 3578 | 0 | 0 | 185 | 0 | 0 | 0 | 0 | 706 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_bh[2].u_f | lf_filt | 3575 | 3575 | 0 | 0 | 185 | 0 | 0 | 0 | 0 | 693 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_cb[3].u_c | lf_cbuf | 2094 | 1982 | 112 | 0 | 0 | 0 | 0 | 0 | 0 | 665 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(5 more under 1000 LUT) |  | 1196 | 732 | 464 | 0 | 0 | 0 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 1419 | 1345 | 74 | 0 | 3248 | 11 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_lr | lr_stream | 12735 | 12721 | 0 | 14 | 6280 | 40 | 4 | 0 | 183 | 2986 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_f | lr_sgr_f | 5657 | 5657 | 0 | 0 | 320 | 0 | 0 | 0 | 40 | 1188 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_h | lr_wiener_h | 2011 | 2011 | 0 | 0 | 128 | 0 | 0 | 0 | 62 | 597 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_v | lr_wiener_v | 1544 | 1544 | 0 | 0 | 98 | 0 | 0 | 0 | 64 | 578 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(2 more under 1000 LUT) |  | 1138 | 1137 | 0 | 1 | 38 | 0 | 0 | 0 | 12 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 2385 | 2372 | 0 | 13 | 5696 | 40 | 4 | 0 | 5 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_sra | sr_stream | 8622 | 8574 | 40 | 8 | 1109 | 6 | 10 | 0 | 66 | 1719 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_srb | sr_stream | 8344 | 8307 | 32 | 5 | 1100 | 6 | 10 | 0 | 66 | 1572 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_feed | lf_feed | 1903 | 1333 | 570 | 0 | 530 | 0 | 0 | 0 | 0 | 527 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(2 more under 1000 LUT) |  | 314 | 266 | 48 | 0 | 237 | 44 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 262 | 262 | 0 | 0 | 425 | 1 | 1 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;g_p[2].u_pl | fc_plane__parameterized0 | 71679 | 68984 | 2659 | 36 | 27129 | 124 | 25 | 0 | 315 | 13162 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_cdef | cdef_stream | 31080 | 29751 | 1320 | 9 | 13937 | 16 | 0 | 0 | 0 | 5580 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_row | cdef_row | 21739 | 21738 | 0 | 1 | 6171 | 0 | 0 | 0 | 0 | 4263 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_cb[3].u_c | lf_cbuf__parameterized1 | 4595 | 4375 | 220 | 0 | 0 | 0 | 0 | 0 | 0 | 1395 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(5 more under 1000 LUT) |  | 1128 | 28 | 1100 | 0 | 0 | 0 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 3618 | 3610 | 0 | 8 | 7766 | 16 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_lf | lf_stream__parameterized0 | 13216 | 12566 | 650 | 0 | 3958 | 11 | 0 | 0 | 0 | 2677 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_av[1].u_f | lf_filt__parameterized0 | 1435 | 1435 | 0 | 0 | 89 | 0 | 0 | 0 | 0 | 333 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_av[3].u_f | lf_filt__parameterized0 | 1423 | 1423 | 0 | 0 | 89 | 0 | 0 | 0 | 0 | 313 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_av[2].u_f | lf_filt__parameterized0 | 1422 | 1422 | 0 | 0 | 89 | 0 | 0 | 0 | 0 | 301 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_av[0].u_f | lf_filt__parameterized0 | 1419 | 1419 | 0 | 0 | 89 | 0 | 0 | 0 | 0 | 312 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_cb[3].u_c | lf_cbuf | 1169 | 1057 | 112 | 0 | 0 | 0 | 0 | 0 | 0 | 407 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_bh[1].u_f | lf_filt__parameterized0 | 1068 | 1068 | 0 | 0 | 89 | 0 | 0 | 0 | 0 | 245 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_bh[0].u_f | lf_filt__parameterized0 | 1045 | 1045 | 0 | 0 | 89 | 0 | 0 | 0 | 0 | 236 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_bh[2].u_f | lf_filt__parameterized0 | 1045 | 1045 | 0 | 0 | 89 | 0 | 0 | 0 | 0 | 232 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_bh[3].u_f | lf_filt__parameterized0 | 1045 | 1045 | 0 | 0 | 89 | 0 | 0 | 0 | 0 | 230 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(5 more under 1000 LUT) |  | 1488 | 1024 | 464 | 0 | 0 | 0 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 657 | 583 | 74 | 0 | 3246 | 11 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_lr | lr_stream | 10599 | 10585 | 0 | 14 | 6282 | 40 | 4 | 0 | 183 | 2516 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_f | lr_sgr_f | 5139 | 5139 | 0 | 0 | 320 | 0 | 0 | 0 | 40 | 1062 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_h | lr_wiener_h | 2044 | 2044 | 0 | 0 | 128 | 0 | 0 | 0 | 62 | 578 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(3 more under 1000 LUT) |  | 1356 | 1355 | 0 | 1 | 136 | 0 | 0 | 0 | 76 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 2060 | 2047 | 0 | 13 | 5698 | 40 | 4 | 0 | 5 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_sra | sr_stream | 7924 | 7876 | 40 | 8 | 1107 | 6 | 10 | 0 | 66 | 1548 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_srb | sr_stream | 7511 | 7474 | 32 | 5 | 1100 | 6 | 10 | 0 | 66 | 1572 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_feed | lf_feed | 1009 | 440 | 569 | 0 | 385 | 0 | 0 | 0 | 0 | 264 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(2 more under 1000 LUT) |  | 269 | 221 | 48 | 0 | 240 | 44 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 71 | 71 | 0 | 0 | 120 | 1 | 1 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;g_p[1].u_pl | fc_plane__parameterized0 | 71414 | 68715 | 2663 | 36 | 27170 | 124 | 25 | 0 | 315 | 12887 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_cdef | cdef_stream | 31017 | 29688 | 1320 | 9 | 13937 | 16 | 0 | 0 | 0 | 5625 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_row | cdef_row | 21704 | 21703 | 0 | 1 | 6171 | 0 | 0 | 0 | 0 | 4100 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_cb[3].u_c | lf_cbuf__parameterized1 | 4589 | 4369 | 220 | 0 | 0 | 0 | 0 | 0 | 0 | 1323 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(5 more under 1000 LUT) |  | 1128 | 28 | 1100 | 0 | 0 | 0 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 3596 | 3588 | 0 | 8 | 7766 | 16 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_lf | lf_stream__parameterized0 | 13151 | 12501 | 650 | 0 | 3958 | 11 | 0 | 0 | 0 | 2666 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_av[1].u_f | lf_filt__parameterized0 | 1435 | 1435 | 0 | 0 | 89 | 0 | 0 | 0 | 0 | 321 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_av[3].u_f | lf_filt__parameterized0 | 1423 | 1423 | 0 | 0 | 89 | 0 | 0 | 0 | 0 | 327 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_av[2].u_f | lf_filt__parameterized0 | 1422 | 1422 | 0 | 0 | 89 | 0 | 0 | 0 | 0 | 318 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_av[0].u_f | lf_filt__parameterized0 | 1419 | 1419 | 0 | 0 | 89 | 0 | 0 | 0 | 0 | 323 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_cb[3].u_c | lf_cbuf | 1169 | 1057 | 112 | 0 | 0 | 0 | 0 | 0 | 0 | 433 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_bh[1].u_f | lf_filt__parameterized0 | 1068 | 1068 | 0 | 0 | 89 | 0 | 0 | 0 | 0 | 243 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_bh[0].u_f | lf_filt__parameterized0 | 1045 | 1045 | 0 | 0 | 89 | 0 | 0 | 0 | 0 | 224 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_bh[2].u_f | lf_filt__parameterized0 | 1045 | 1045 | 0 | 0 | 89 | 0 | 0 | 0 | 0 | 221 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;g_bh[3].u_f | lf_filt__parameterized0 | 1045 | 1045 | 0 | 0 | 89 | 0 | 0 | 0 | 0 | 226 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(5 more under 1000 LUT) |  | 1476 | 1012 | 464 | 0 | 0 | 0 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 604 | 530 | 74 | 0 | 3246 | 11 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_lr | lr_stream | 10495 | 10481 | 0 | 14 | 6280 | 40 | 4 | 0 | 183 | 2592 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_f | lr_sgr_f | 5139 | 5139 | 0 | 0 | 320 | 0 | 0 | 0 | 40 | 1078 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_h | lr_wiener_h | 2048 | 2048 | 0 | 0 | 128 | 0 | 0 | 0 | 62 | 591 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(3 more under 1000 LUT) |  | 1356 | 1355 | 0 | 1 | 136 | 0 | 0 | 0 | 76 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 1952 | 1939 | 0 | 13 | 5696 | 40 | 4 | 0 | 5 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_sra | sr_stream | 7917 | 7869 | 40 | 8 | 1107 | 6 | 10 | 0 | 66 | 1532 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_srb | sr_stream | 7519 | 7482 | 32 | 5 | 1102 | 6 | 10 | 0 | 66 | 1440 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(3 more under 1000 LUT) |  | 1254 | 633 | 621 | 0 | 618 | 44 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 61 | 61 | 0 | 0 | 168 | 1 | 1 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;(own) |  | -600 | -600 | 0 | 0 | 10 | 14 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;u_ts | tile_engines | 196779 | 171547 | 25232 | 0 | 63131 | 196 | 12 | 192 | 120 | 34262 |
| &nbsp;&nbsp;&nbsp;&nbsp;g_e[3].u_ts | tile_syntax | 46878 | 41534 | 5344 | 0 | 14794 | 49 | 3 | 48 | 30 | 8824 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_blk | blk_syntax | 18029 | 17431 | 598 | 0 | 6664 | 0 | 0 | 0 | 11 | 4135 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_mvs | mv_stack | 8886 | 8886 | 0 | 0 | 1530 | 0 | 0 | 0 | 4 | 1694 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_pal | pal_syntax | 2607 | 2079 | 528 | 0 | 1153 | 0 | 0 | 0 | 0 | 766 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 6536 | 6466 | 70 | 0 | 3981 | 0 | 0 | 0 | 7 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_ctx | blk_ctx | 8714 | 7336 | 1378 | 0 | 3998 | 10 | 1 | 0 | 0 | 2125 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_coef | coef_rd | 6488 | 5464 | 1024 | 0 | 1457 | 6 | 1 | 0 | 0 | 1213 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_mvm | mv_mem | 4190 | 1846 | 2344 | 0 | 148 | 0 | 0 | 32 | 0 | 825 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_msac | msac | 2068 | 2068 | 0 | 0 | 825 | 0 | 0 | 0 | 15 | 568 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_cdf | cdf_store | 1760 | 1760 | 0 | 0 | 276 | 28 | 0 | 0 | 0 | 554 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(4 more under 1000 LUT) |  | 2493 | 2493 | 0 | 0 | 1026 | 0 | 0 | 16 | 4 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 3136 | 3136 | 0 | 0 | 400 | 5 | 1 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;g_e[0].u_ts | tile_syntax | 45582 | 40238 | 5344 | 0 | 15045 | 49 | 3 | 48 | 30 | 9846 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_blk | blk_syntax | 18033 | 17435 | 598 | 0 | 6670 | 0 | 0 | 0 | 11 | 4906 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_mvs | mv_stack | 8888 | 8888 | 0 | 0 | 1535 | 0 | 0 | 0 | 4 | 1862 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_pal | pal_syntax | 2609 | 2081 | 528 | 0 | 1153 | 0 | 0 | 0 | 0 | 899 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 6536 | 6466 | 70 | 0 | 3982 | 0 | 0 | 0 | 7 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_ctx | blk_ctx | 8720 | 7342 | 1378 | 0 | 3998 | 10 | 1 | 0 | 0 | 2259 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_coef | coef_rd | 6490 | 5466 | 1024 | 0 | 1457 | 6 | 1 | 0 | 0 | 1278 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_mvm | mv_mem | 4199 | 1855 | 2344 | 0 | 156 | 0 | 0 | 32 | 0 | 919 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_msac | msac | 2064 | 2064 | 0 | 0 | 824 | 0 | 0 | 0 | 15 | 551 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(5 more under 1000 LUT) |  | 2917 | 2917 | 0 | 0 | 1541 | 28 | 0 | 16 | 4 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 3159 | 3159 | 0 | 0 | 399 | 5 | 1 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;g_e[1].u_ts | tile_syntax | 45479 | 40135 | 5344 | 0 | 14792 | 49 | 3 | 48 | 30 | 9122 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_blk | blk_syntax | 18041 | 17443 | 598 | 0 | 6664 | 0 | 0 | 0 | 11 | 4957 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_mvs | mv_stack | 8892 | 8892 | 0 | 0 | 1530 | 0 | 0 | 0 | 4 | 1941 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_pal | pal_syntax | 2615 | 2087 | 528 | 0 | 1153 | 0 | 0 | 0 | 0 | 852 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 6534 | 6464 | 70 | 0 | 3981 | 0 | 0 | 0 | 7 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_ctx | blk_ctx | 8712 | 7334 | 1378 | 0 | 3998 | 10 | 1 | 0 | 0 | 2066 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_coef | coef_rd | 6477 | 5453 | 1024 | 0 | 1457 | 6 | 1 | 0 | 0 | 1138 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_mvm | mv_mem | 4190 | 1846 | 2344 | 0 | 148 | 0 | 0 | 32 | 0 | 884 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_msac | msac | 2064 | 2064 | 0 | 0 | 824 | 0 | 0 | 0 | 15 | 506 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(5 more under 1000 LUT) |  | 2860 | 2860 | 0 | 0 | 1302 | 28 | 0 | 16 | 4 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 3135 | 3135 | 0 | 0 | 399 | 5 | 1 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;g_e[2].u_ts | tile_syntax | 45463 | 40119 | 5344 | 0 | 14797 | 49 | 3 | 48 | 30 | 8847 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_blk | blk_syntax | 18035 | 17437 | 598 | 0 | 6667 | 0 | 0 | 0 | 11 | 4725 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_mvs | mv_stack | 8887 | 8887 | 0 | 0 | 1533 | 0 | 0 | 0 | 4 | 1900 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_pal | pal_syntax | 2613 | 2085 | 528 | 0 | 1153 | 0 | 0 | 0 | 0 | 893 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 6535 | 6465 | 70 | 0 | 3981 | 0 | 0 | 0 | 7 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_ctx | blk_ctx | 8712 | 7334 | 1378 | 0 | 3998 | 10 | 1 | 0 | 0 | 1687 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_coef | coef_rd | 6466 | 5442 | 1024 | 0 | 1455 | 6 | 1 | 0 | 0 | 1239 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_mvm | mv_mem | 4191 | 1847 | 2344 | 0 | 148 | 0 | 0 | 32 | 0 | 894 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_msac | msac | 2063 | 2063 | 0 | 0 | 824 | 0 | 0 | 0 | 15 | 567 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(5 more under 1000 LUT) |  | 2858 | 2858 | 0 | 0 | 1306 | 28 | 0 | 16 | 4 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 3138 | 3138 | 0 | 0 | 399 | 5 | 1 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;g_e[1].u_q | rec_fifo | 3575 | 2611 | 964 | 0 | 260 | 0 | 0 | 0 | 0 | 1029 |
| &nbsp;&nbsp;&nbsp;&nbsp;g_e[2].u_q | rec_fifo | 3038 | 2074 | 964 | 0 | 259 | 0 | 0 | 0 | 0 | 801 |
| &nbsp;&nbsp;&nbsp;&nbsp;g_e[3].u_q | rec_fifo | 2891 | 1927 | 964 | 0 | 261 | 0 | 0 | 0 | 0 | 613 |
| &nbsp;&nbsp;&nbsp;&nbsp;g_e[0].u_q | rec_fifo | 2061 | 1097 | 964 | 0 | 259 | 0 | 0 | 0 | 0 | 383 |
| &nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 1812 | 1812 | 0 | 0 | 2664 | 0 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;u_rc | recon_top | 150478 | 141092 | 9040 | 346 | 35619 | 123 | 34 | 0 | 960 | 30090 |
| &nbsp;&nbsp;&nbsp;&nbsp;u_itx | itx2d | 49369 | 47705 | 1664 | 0 | 10775 | 0 | 0 | 0 | 194 | 8876 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_lvl | itx_lvl | 21525 | 21525 | 0 | 0 | 2540 | 0 | 0 | 0 | 128 | 4470 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(32 more under 1000 LUT) |  | 10980 | 10980 | 0 | 0 | 0 | 0 | 0 | 0 | 128 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 10545 | 10545 | 0 | 0 | 2540 | 0 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_row | itx_row | 1159 | 1159 | 0 | 0 | 0 | 0 | 0 | 0 | 34 | 372 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 26685 | 25021 | 1664 | 0 | 8235 | 0 | 0 | 0 | 32 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;g_inter.u_lb | mc_lane | 33459 | 31748 | 1546 | 165 | 6920 | 27 | 8 | 0 | 332 | 7327 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_mc | mc_filt | 20284 | 19955 | 164 | 165 | 4935 | 27 | 8 | 0 | 330 | 4555 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;u_rf | ref_fetch | 12728 | 11500 | 1228 | 0 | 499 | 0 | 0 | 0 | 2 | 2563 |
| &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 447 | 293 | 154 | 0 | 1486 | 0 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;g_inter.u_mc | mc_filt | 21443 | 21114 | 164 | 165 | 5620 | 35 | 8 | 0 | 330 | 5513 |
| &nbsp;&nbsp;&nbsp;&nbsp;g_inter.u_rf | ref_fetch | 13731 | 12503 | 1228 | 0 | 1030 | 0 | 0 | 0 | 2 | 3014 |
| &nbsp;&nbsp;&nbsp;&nbsp;u_ip | ipred | 12637 | 10109 | 2528 | 0 | 1379 | 0 | 0 | 0 | 62 | 2131 |
| &nbsp;&nbsp;&nbsp;&nbsp;g_ws.u_ws | warp_setup | 4684 | 4684 | 0 | 0 | 798 | 0 | 0 | 0 | 11 | 1032 |
| &nbsp;&nbsp;&nbsp;&nbsp;u_cfl | cfl | 2212 | 708 | 1504 | 0 | 163 | 0 | 0 | 0 | 3 | 389 |
| &nbsp;&nbsp;&nbsp;&nbsp;g_inter.u_ff | fb_fetch | 2047 | 2047 | 0 | 0 | 1116 | 0 | 0 | 0 | 0 | 554 |
| &nbsp;&nbsp;&nbsp;&nbsp;(3 more under 1000 LUT) |  | 230 | 228 | 2 | 0 | 54 | 33 | 1 | 0 | 0 |  |
| &nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 10666 | 10246 | 404 | 16 | 7764 | 28 | 17 | 0 | 26 |  |
| &nbsp;&nbsp;g_fb0_uram.u_fb | frame_mem_uram_pc | 19212 | 19212 | 0 | 0 | 813 | 0 | 0 | 240 | 0 | 4654 |
| &nbsp;&nbsp;&nbsp;&nbsp;u_l | frame_mem_uram | 12632 | 12632 | 0 | 0 | 456 | 0 | 0 | 160 | 0 | 3012 |
| &nbsp;&nbsp;&nbsp;&nbsp;u_c | frame_mem_uram__parameterized0 | 6562 | 6562 | 0 | 0 | 355 | 0 | 0 | 80 | 0 | 1681 |
| &nbsp;&nbsp;&nbsp;&nbsp;(own) |  | 18 | 18 | 0 | 0 | 2 | 0 | 0 | 0 | 0 |  |
| &nbsp;&nbsp;u_mi | mi_store | 18640 | 18640 | 0 | 0 | 4518 | 38 | 16 | 128 | 0 | 3661 |
| &nbsp;&nbsp;g_fb2_uram.u_fb2 | frame_mem_uram__parameterized1 | 12529 | 12529 | 0 | 0 | 463 | 0 | 0 | 144 | 0 | 2919 |
| &nbsp;&nbsp;u_rs | fc_rstore | 3088 | 3088 | 0 | 0 | 285 | 768 | 0 | 0 | 0 | 1540 |
| &nbsp;&nbsp;g_fsl.u_pj | mf_project | 2823 | 2806 | 0 | 17 | 4102 | 0 | 0 | 0 | 56 | 1576 |
| &nbsp;&nbsp;g_fsw.u_fsw | frame_state_w | 1008 | 1008 | 0 | 0 | 858 | 32 | 0 | 0 | 0 | 356 |
| &nbsp;&nbsp;(5 more under 1000 LUT) |  | 1923 | 1905 | 18 | 0 | 1259 | 82 | 48 | 128 | 0 |  |
| &nbsp;&nbsp;(own) |  | 617 | 617 | 0 | 0 | 987 | 0 | 0 | 0 | 0 |  |

sys_i/host: CLB sites holding one of its cells: 111843 of 147780 (75.68 %)

sys_i/host/inst/u/u_dec: CLB sites holding one of its cells: 110936 of 147780 (75.07 %)

## Memories built from flip-flops or LUTs, 4 kbit and more

Flip-flops by array from `cells.tsv` (`tools/footprint_mem.py`), LUT RAM depth x width from the image's synthesis log
(`sys_host_0_synth_1/runme.log`, "Distributed RAM: Final Mapping Report") with the routed LUT count per instance.

| array | where | storage | cells | why not block RAM (the code) |
|---|---|---|---|---|
| `cdef_arr` | `u_mi` (mi_store) | 1,024 x 4 flops | 4,096 FF, 18,066 + 1,092 LUT cells | four write lanes a clock (Synth 8-4767); reduction 1 |
| `written` | `u_mvm` (mv_mem), per engine | 64 x 1,024 LUT RAM | 2,344 LUT x4 | two read ports and a whole-row clear in one clock (mv_mem.sv:52) |
| `blk_q` | `u_q` (rec_fifo), per engine | 32 x 1,454 LUT RAM | 1,808 LUT x4 | asynchronous reads at two addresses, head and look-ahead (rec_fifo.sv:88, :132) |
| `left_rec` | `u_ctx` (blk_ctx), per engine | 2 x 384 LUT RAM | 1,536 LUT x4 | 768 bits read three ways: RAM16X1D duplicated; reduction 3 |
| transpose banks | `u_itx` (itx2d) | 64 banks of 64 x 20 LUT RAM (80 kbit) | 1,664 LUT | a whole row or column a clock, skewed over 64 banks (itx2d.sv header, v3) |
| `luma`, `dc`, `Lbuf` | `u_cfl` (cfl) | 1K x 12, 1K x 12, 1K x 15 LUT RAM | 1,504 LUT | four luma reads a clock for the 4:2:0 sum (cfl.sv:84) |
| `fi_buf` | `u_ip` (ipred) | 128 x 96 LUT RAM | 832 (synth) | "one write, four lane reads: LUT RAM" (ipred.sv:399) |
| `cmap_y`, `cmap_uv` | `u_pal` (pal_syntax), per engine | 4K x 3 each, LUT RAM | 528 LUT (routed u_pal) | not checked this run |
| `nz_mem`, `lev` | `u_coef` (coef_rd), per engine | 256 x 32, 1K x 4 LUT RAM | 1,024 LUT | not checked this run |
| `g_beat[0..3].mem` | `u_rf` (ref_fetch), per lane | 4 x 16 x 512 LUT RAM | 1,228 LUT x2 | `ram_style = "distributed"` (ref_fetch.sv:357): 64-byte beats written and read a beat a clock |

No other flop array reaches 4 kbit: the next are CDEF windows `win` 3,072 and `ctxw` 2,304 flops a plane (shift
windows, every element read every clock), `g_lrn.lq` 2,496, `ih_w` 2,068, `bq` 2,688 (mf_project).
Block RAM: `u_rs` (fc_rstore, the band row store) holds 768 of the 1,833 RAMB36 tiles; UltraRAM: the frame memories
240 + 144, `u_mi` 128, the four `mv_mem` 32 each.

## Reductions that keep every output sample, ranked

The ten largest blocks, one line each; LUT figures from the census above unless a file is named.

1. **Filter chain `u_fc` (251,262).** CDEF line filter `cdef_row` at 8 lanes in all three planes (21,704 / 21,739 /
   22,454 LUT): a 4:2:0 chroma line is 4 samples (cdef_row.sv header: "four a line of a 4:2:0 chroma block"), so the
   chroma planes use half their lanes on 4:2:0 streams. OOC of `cdef_row` alone: N=8 "CLB LUTs* | 16252", N=4 "CLB LUTs*
   | 8613" (`~/fork/ooc/cdef_row-n8|n4/util.rpt`, registers 6,169 / 3,103). Not done here: 4:4:4 / 4:2:2 chroma blocks
   are 8 wide, so a 4-lane chroma filter takes two clocks a line there (cdef_stream's line schedule changes); a
   redesign, not a footprint fix. Super-resolution: six `sr_stream` (two a plane, CDEF lines and boundary lines) are
   47,837 LUT and 396 DSP; the boundary-line one (`u_srb`) carries the restoration boundary lines only and might
   share the other's datapath in time (a redesign; its load not measured here).
2. **Tile engines `u_ts` (196,779, four engines).** The block record `blk_rec_t` is 1,454 bits and every copy of it
   costs: `rec_fifo` `blk_q` 32 x 1,454 in LUT RAM, 1,808 LUTs an engine (two read ports: head `ev_blk` and look-ahead
   `nb_blk`, rec_fifo.sv:88 / :132); `blk_syntax` `blk_rec_reg` 1,453 FF an engine; recon_top `b_reg` 1,111 FF;
   tile_engines' own 1,812 LUT (the 4:1 record muxes). Four of its fields are exclusive by the spec: palette colours
   `col_y/u/v` (288 bits, intra only), `cmv` (304, blocks 4 wide or high), `obmc` (408, OBMC: both sides >= 8) and
   `ls` (224, LOCALWARP: both sides >= 8, not OBMC). One union of 408 bits instead of 1,224 makes the record 638 bits.
   Not done: every reader has to be shown not to rely on the zeros of the unused fields (syn_pkg.sv comments say
   "zero otherwise"); the RTL readers are four (recon_top.sv:872 `cmv`, :1105 `obmc`, :1180-1181 `ls` into
   warp_setup, :1455 palette colours), and tb/tile_model.py / test_tile_syntax.py build and compare the record field
   by field. Largest candidate left.
   `blk_ctx` `left_rec` (2 x 384 bits as 768 RAM16X1D = 1,536 LUTs an engine): done, reduction 3.
   `mv_mem` `written` (64 x 1,024 bits in LUT RAM, 2,344 LUTs an engine): nothing simple found; it has two read
   ports (the stack's bit read and the fill's row read-modify-write, mv_mem.sv:95 / :105) and clears a whole row in
   one clock, which neither block RAM (no one-clock row clear) nor a bit-wide LUT RAM (no row write) gives.
   `mv_stack` (8,886 an engine): candidates in 18-bit signed coordinates x 8 x 4 (`st_row0/col0/row1/col1`, 4,566 LUT
   cells); whether the values fit fewer bits is unproven: a width cut needs a proof from the spec's clamps first.
3. **Reconstruction `u_rc` (150,478).** `itx2d` own 26,685: LUT cells by name `wr_vec_r` 11,774 (64-lane round2 + clamp
   + coefficient write, itx2d.sv:365-390), `g_bank` 4,849 (the 64 transpose banks), `rd_r` 4,285 (read rotator), `pk_in`
   3,618: the 64-lane datapath itself; nothing found that keeps the throughput. `mc_filt` x2 (21,443, 20,284) and
   `ref_fetch` x2 (13,731, 12,728): the second prediction lane is a copy by design (K60-94 / K60-105); not examined
   further in this run. recon_top own 10,666: performance counters `perf_rs/bst/mc/why` 3,328 FF and 1,681 LUT cells
   (read by the host; kept).
4. **`itx2d`**: see 3.
5. **`cdef_row`**: see 1. Its LUTs are the filter (`termC` 11,960 cells, `tmaxB` 4,576, `tminB` 2,411 in plane 0).
6. **Frame memory 0 (19,212) and 2 (12,529).** Per UltraRAM 110 LUT2 cells (g_uram[0] of fb0: 110 LUT2, 11 LUT3,
   ...): the E_a / E_b port mux right at the RAM, and inside it DIN gated to zero on reads. A read does not look at
   DIN: done, reduction 2.
7. **`u_mi` (18,640).** cdef_idx array in flops written from four lanes: done, reduction 1.
8. **Block syntax `u_blk` (18,029 .. 18,041 x4).** Own 6,536: `cmv` 1,720 LUT cells, record assembly; see the union
   in 2. `mv_stack`: see 2.
9. **Frame memory 2 (12,529)**: see 6.
10. **`lf_stream` luma (35,232).** Eight `lf_filt` of 3,575 .. 4,052 LUT (four vertical, four horizontal edges a
   clock): the filter itself; nothing found.

## Reductions made (branch `sf-footprint`)

Each one commit; each measured by out-of-context synthesis for xcu200-fsgd2104-2-e at the card's generics before (main
9473794) and after, `synth/vivado/run.sh` through ramq (kind synth-ooc), reports in atium `~/fork/ooc/<top>-<tag>/`
(`util.rpt`, `vivado.log`). OOC counts are before opt_design and placement: the routed image counted the same frame
memories at about half the OOC figure, so the image's own saving is for the next image to read.

| commit | module (generics) | LUT before -> after | LUT as memory | registers | RAM / URAM / DSP | warnings |
|---|---|---|---|---|---|---|
| f614633 mi_store: cdef_idx in four distributed-RAM banks by unit parity | mi_store (ML2R 8, ML2C 10) | 17,418 -> 775 | 0 -> 128 | 4,450 -> 190 | 120 tiles / 130 / 0 both | both Synth 8-4767 gone, nothing new |
| 88a893e frame_mem_uram: DIN not zeroed on reads | frame_mem_uram_pc (fb0: FBX/FBY 12, FRAME_WIN 5, SB128 1) | 39,102 -> 16,328 | 0 | 1,034 both | 0 / 240 / 0 both | same set |
| 88a893e (same change) | frame_mem_uram (fb2: FRAME_WIN 3, SB128 1) | 23,180 -> 9,730 | 0 | 577 both | 0 / 144 / 0 both | same set |
| 27087f1 blk_ctx: left_rec in flip-flops | blk_ctx (CAW 6), per tile engine | 8,905 -> 8,462 | 1,872 -> 336 | 3,995 -> 4,769 | 10.5 tiles / 0 / 0 both | one new Synth 8-3917 (a constant-0 bit at a partition port) |

The three together, whole decoder: `dec_host` OOC at the card's generics (FBX/FBY 12, ITX_LANES 2, FRAME_URAM 1,
FRAME_WIN 5, FRAME_WIN2 3, SB128 1, TE 4, REF_RING 16; `~/fork/ooc/dec_host-before|after/util.rpt`, 32 min each, peak
22.1 GB): "CLB LUTs* | 701413" -> "639989" (-61,424), LUT as memory 45,475 -> 39,459, registers 206,377 -> 205,452,
block RAM 1,721.5 -> 1,682.5 tiles, URAM 832 -> 839, DSP 2,172 -> 2,188. By block (`util_hier.rpt`): fb0 34,465 ->
11,461, fb2 22,026 -> 8,452, `u_mi` 18,893 -> 528, `u_ts` 199,542 -> 187,293 (LUT RAM 27,232 -> 21,088, FF 63,988 ->
67,003: 12,249 LUT less where four times the blk_ctx module figure is 1,772; the depth-1 report does not say where the
rest went). Not from these changes: two memories without a `ram_style` moved from block RAM to UltraRAM by Vivado's own
choice (`lr_units` 3K x 84 in the three mi_store, `g_bands.u_sp` 4K x 48 in the four tile engines: the RAM and URAM
deltas above), and the unchanged `u_rc` read 153,375 -> 157,597 LUT and 960 -> 976 DSP (the DSP Final Report counts 660
-> 676 rows in `mc_filt`): the same RTL came out different in the two runs, so the whole-decoder figure carries a few
thousand LUTs of that; the module figures above are the measurement, and the next image's routed report the real one.

Proof that no output sample changed: the module's suites through `bin/nightly_run.sh` on the fork worktree.
f614633: `sf-mistore` lf_stage_unit, fc_plane_unit, fc_plane_real, fc_top_unit, fc_top_real, dec_host_census15 all
PASS ("DONE rc=0"); census15's two Argon streams have no CDEF (cdef_bits 0, read with tb/obu_parser.py), so the
sb128 path with four-unit writes is covered by the next run. 27087f1 (with f614633 and 88a893e under it): `sf-fp3`
tile_syntax_plain, tile_syntax_screen, tile_syntax_inter, dec_host_inter, dec_host_segband (6 shards, 20 frames),
dec_host_band (5 shards, 20 frames) all PASS ("DONE rc=0"); mf_tall128 / seg_tall128 are sb128 streams with CDEF
(cdef_bits up to 3).
88a893e changes only the `ifdef SYNTHESIS` branch: no simulation runs it; the gate-level replay of the next batch is
its test.


## Redesign: the chroma planes' CDEF line filter at four lanes (branch `sf-cdef4`, run 26)

Chosen from the census of the standing image (`u200-k4b790-5de5f28`, atium `~/fork/run25/fp-k4b790/census.txt`) over the
other candidate, `itx_unr` (31,983 LUT, 289 DSP): the unrolled transform is one day old, its generator already shares
DCT-4 .. 32 inside the DCT64 network, and it is what makes the transform a vector a clock; a smaller form would trade
the throughput it was built for. The CDEF line filter costs the same in all three planes (`cdef_row` 22,633 / 22,436 /
22,280 LUT) while a chroma block of the streams we decode is half as wide as a luma block.

Design. A CDEF block in a chroma plane is `(2 >> ssx)` 4x4 blocks wide: 4 samples in 4:2:0 and 4:2:2, 8 in 4:4:4
(and in luma). `cdef_stream` gets a parameter NL (8 or 4) for the lanes of its `cdef_row`; `fc_plane` builds the chroma
planes (`LUMA = 0`) with NL = 4 and luma with 8.
- A block 4 wide (4:2:0 / 4:2:2 chroma): one line a clock as before. The 8-lane filter computed four lanes beyond the
  block that nothing read; they are gone.
- A block 8 wide in a 4-lane build (4:4:4 chroma only): a line goes through the filter in two halves on two clocks
  (`p_h`, left then right; the neighbourhood is the same 5 x 8 window columns shifted by four). Every step of the
  block sequence (`p_l` and the look-ahead's reads, skip/yd reads, direction take-over) moves on the second clock only,
  so their order and latencies are those of the one-clock line, only held twice as long (the memories' registered
  reads see a stable address for two clocks; `cdef_dir` is free-running and its input is held from the look-ahead's
  start to its take-over). The left half waits in a 48-bit register and the line leaves as one 8-sample segment, so
  the FIFO, `col_hold`'s arithmetic (lines a column), super-resolution and restoration see what they saw.
- Cost: 4:4:4 chroma CDEF at half rate (about 18 clocks a block measured in `cdef_stream_444` with column starts,
  against 8 + start for a full-rate line). 4:4:4 is profile 1 and not in the 4K@60 target; 4:2:0 and 4:2:2 keep their
  rate. The luma stage and the chroma planes' rate on 4:2:0 are unchanged.
- Guards: an NL other than 8 / 4, or a 4-lane build given the luma plane, stops a simulation (`$fatal`).

Suites (new): `cdef_stream_nl4` (generated 4:2:2 / 4:4:4 / 4:2:0 frames, as `cdef_stream_fmt`), `cdef_stream_444`
(4:4:4 only, 33 4x4 columns: the last block's right half outside the plane), `cdef_stream_real4` (4:2:0 chroma of
real streams). The chroma build is also what `fc_top_*` and the decoder suites run.

Measured (out-of-context synthesis of `fc_top` for xcu200-fsgd2104-2-e at FBX/FBY 12, CW 10, before = main fad07b1's
RTL, after = this branch; atium `~/fork/ooc/fc_top-r26-before|after2/`, 9-14 min each, peak 15.4 GB):

| | before | after |
|---|---|---|
| fc_top "CLB LUTs*" | 229,610 | 212,896 (-16,714) |
| CLB registers | 80,596 | 76,844 (-3,752) |
| chroma `u_cdef` (each of two), LUT | 34,643 | 26,286 (-8,357) |
| luma `u_cdef`, LUT | 40,642 | 40,642 |
| block RAM tiles / URAM / DSP | 294.5 / 0 / 1,100 | the same |

The routed image counts `cdef_row` about 1.4 times its OOC figure (census: 22.4k routed against 16.3k OOC for N = 8),
so the image should save roughly 20k LUT; the next image's census is the measurement. Warnings: no new kind;
Synth 8-326 (timing loops broken through the line filter's neighbourhood mux) 45 -> 15, the chroma planes' ones gone;
Synth 8-3917 (constant ports of Vivado's own cross-boundary partitions inside cdef_stream) 80 -> 100, the new 20 on
the 4-lane variant's partitions, the same benign kind the luma instance has. The first build left p_h / tg_h
registers unused in the 8-lane build (Synth 8-6014, five new); they now exist in the 4-lane build only.
