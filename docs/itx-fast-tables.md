# Tables for docs/itx-fast.md (K60-135)

The whole output of `tools/itx_breakdown.py` on 4thTTlsnjFo, taras-YGehldC-PA and SwSsKM61Bi4 (2026-12-02; the command
is in docs/itx-fast.md, section 1). Card = `~/measure4k/recon_<clip>_u200-k4b490-5e4978b.csv`; everything else is the
cost model of `tools/recon_whatif.py` over the per-block census.

## The base design against the card (u200-k4b490-5e4978b)

| clip | frames | blocks | R_ITX_W card | R_ITX_W model | frames equal | R_ADD frames equal | R_DQ.. R_ITX_START frames equal |
|---|---:|---:|---:|---:|---:|---:|---:|
| 4thTTlsnjFo | 256 | 7,978,530 | 325,783,118 | 325,783,118 | 256 / 256 | 256 / 256 | 256 / 256 |
| taras-YGehldC-PA | 261 | 7,149,263 | 490,529,183 | 490,529,183 | 261 / 261 | 261 / 261 | 261 / 261 |
| SwSsKM61Bi4 | 251 | 2,856,157 | 100,499,032 | 100,499,032 | 251 / 251 | 251 / 251 | 251 / 251 |

## 1. Where the clocks of R_ITX_W are (base design, cost model)


### 4thTTlsnjFo: R_ITX_W by transform size, pass and part

2,622,583 blocks with a residual of 7,978,530 transform blocks; R_ITX_W 325,783,118 clocks, 124.2 a block. Cells: % of the clip's R_ITX_W.

| size | blocks % | clocks a block | R_ITX_W % | row: load | levels | store | overhead | col: load | levels | store | overhead | block (3) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 32x32 | 16.3 | 308.5 | 40.6 | 1.1 | 4.7 | 1.1 | 1.8 | 4.2 | 16.8 | 4.2 | 6.3 | 0.4 |
| 16x16 | 40.3 | 92.9 | 30.2 | 1.3 | 3.0 | 1.3 | 1.5 | 5.2 | 8.0 | 5.1 | 3.9 | 1.0 |
| 32x16 | 4.7 | 201.7 | 7.7 | 0.3 | 1.3 | 0.3 | 0.5 | 1.2 | 1.8 | 1.2 | 0.9 | 0.1 |
| 8x8 | 19.2 | 38.9 | 6.0 | 0.5 | 0.6 | 0.5 | 0.5 | 1.2 | 0.6 | 1.2 | 0.5 | 0.5 |
| 64x64 | 0.6 | 1119.5 | 5.6 | 0.1 | 0.5 | 0.1 | 0.2 | 0.3 | 3.2 | 0.3 | 1.0 | 0.0 |
| 16x32 | 4.2 | 155.4 | 5.2 | 0.2 | 0.4 | 0.2 | 0.2 | 0.5 | 2.1 | 0.5 | 0.8 | 0.1 |
| 16x8 | 3.4 | 67.1 | 1.8 | 0.1 | 0.2 | 0.1 | 0.1 | 0.4 | 0.2 | 0.4 | 0.2 | 0.1 |
| 8x16 | 3.7 | 50.5 | 1.5 | 0.1 | 0.1 | 0.1 | 0.1 | 0.2 | 0.4 | 0.2 | 0.2 | 0.1 |
| 4x4 | 6.3 | 23.6 | 1.2 | 0.1 | 0.1 | 0.1 | 0.2 | 0.2 | 0.1 | 0.2 | 0.2 | 0.2 |
| 8x4 | 0.6 | 33.0 | 0.2 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| 4x8 | 0.6 | 25.3 | 0.1 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| **all** | 100.0 | 124.2 | 100.0 | 3.7 | 11.0 | 3.6 | 5.0 | 13.7 | 33.2 | 13.5 | 13.9 | 2.4 |

Row pass 23.3 %, column pass 74.3 %, outside the passes 2.4 %.

### 4thTTlsnjFo: R_ITX_W by eob class

| eob | blocks % | clocks a block | R_ITX_W % | row pass % | column pass % | of the column pass: levels % | load + store % |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | 24.6 | 69.6 | 13.8 | 2.0 | 11.2 | 4.2 | 5.0 |
| 2-4 | 16.4 | 84.1 | 11.1 | 1.6 | 9.1 | 3.7 | 3.7 |
| 5-16 | 26.8 | 104.4 | 22.5 | 4.4 | 17.5 | 7.5 | 6.7 |
| 17-64 | 24.2 | 168.2 | 32.8 | 8.6 | 23.6 | 11.0 | 8.1 |
| 65-256 | 7.5 | 296.1 | 17.8 | 5.8 | 11.8 | 6.2 | 3.3 |
| 257+ | 0.5 | 529.0 | 1.9 | 0.8 | 1.1 | 0.7 | 0.3 |

### 4thTTlsnjFo: R_ITX_W by row extent (rext: rows of the coefficient matrix that hold a scan position below eob)

| rext | blocks % | clocks a block | R_ITX_W % | row pass % | column pass % | of the column pass: levels % | load + store % |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | 30.3 | 71.0 | 17.3 | 2.4 | 14.1 | 5.4 | 6.3 |
| 2 | 8.1 | 86.2 | 5.6 | 0.8 | 4.6 | 1.9 | 1.8 |
| 3-4 | 21.0 | 94.6 | 16.0 | 2.7 | 12.7 | 5.4 | 5.0 |
| 5-8 | 25.4 | 137.7 | 28.1 | 6.8 | 20.7 | 9.3 | 7.6 |
| 9-16 | 13.8 | 244.1 | 27.1 | 8.4 | 18.4 | 9.2 | 5.7 |
| 17-32 | 1.5 | 480.8 | 5.9 | 2.1 | 3.7 | 2.2 | 0.8 |

### 4thTTlsnjFo: R_ITX_W by size and row extent

Cells: % of the clip's R_ITX_W (blocks of that size and extent, both passes); in brackets the share of the size's blocks.

| size | rext 1 | rext 2 | rext 3-4 | rext 5-8 | rext 9-16 | rext 17-32 |
|---|---:|---:|---:|---:|---:|---:|
| 32x32 | 3.1 (9.3) | 1.3 (3.7) | 4.9 (13.9) | 11.1 (28.8) | 16.1 (36.8) | 4.0 (7.5) |
| 16x16 | 8.7 (32.4) | 2.2 (7.9) | 6.4 (22.6) | 8.7 (26.5) | 4.1 (10.6) | 0.0 (0.0) |
| 32x16 | 0.3 (4.6) | 0.2 (3.4) | 0.7 (11.1) | 2.8 (38.9) | 3.7 (42.0) | 0.0 (0.0) |
| 8x8 | 2.1 (37.9) | 0.5 (8.3) | 1.7 (27.3) | 1.8 (26.5) | 0.0 (0.0) | 0.0 (0.0) |
| 64x64 | 0.5 (9.8) | 0.4 (8.8) | 0.6 (11.8) | 0.9 (16.4) | 1.5 (26.9) | 1.7 (26.3) |
| 16x32 | 0.4 (9.3) | 0.3 (7.4) | 0.8 (17.5) | 1.9 (36.6) | 1.5 (26.0) | 0.2 (3.2) |
| 16x8 | 0.7 (40.8) | 0.3 (17.9) | 0.2 (12.9) | 0.6 (28.4) | 0.0 (0.0) | 0.0 (0.0) |
| 8x16 | 0.7 (53.0) | 0.2 (15.0) | 0.2 (11.5) | 0.2 (12.8) | 0.2 (7.6) | 0.0 (0.0) |

### 4thTTlsnjFo: R_ITX_W by the 1D transform of each pass

| pass | DCT % | ADST8 / ADST16 % | stream (identity, ADST4, WHT) % |
|---|---:|---:|---:|
| row | 21.9 | 1.3 | 0.1 |
| column | 69.0 | 5.1 | 0.2 |

Blocks with rext = 1 and a DCT column pass: 26.6 % of the blocks, their column passes 12.6 % of R_ITX_W. Blocks with eob = 1 and DCT both ways: 19.6 % of the blocks, 11.2 % of R_ITX_W.

### taras-YGehldC-PA: R_ITX_W by transform size, pass and part

4,006,133 blocks with a residual of 7,149,263 transform blocks; R_ITX_W 490,529,183 clocks, 122.4 a block. Cells: % of the clip's R_ITX_W.

| size | blocks % | clocks a block | R_ITX_W % | row: load | levels | store | overhead | col: load | levels | store | overhead | block (3) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 32x32 | 17.7 | 277.0 | 40.0 | 0.6 | 2.7 | 0.6 | 1.0 | 4.6 | 18.5 | 4.6 | 6.9 | 0.4 |
| 16x16 | 42.3 | 88.1 | 30.4 | 0.9 | 2.6 | 0.9 | 1.3 | 5.5 | 8.4 | 5.5 | 4.1 | 1.0 |
| 64x64 | 1.6 | 1017.1 | 13.0 | 0.0 | 0.5 | 0.0 | 0.1 | 0.8 | 8.2 | 0.8 | 2.4 | 0.0 |
| 8x8 | 16.4 | 38.0 | 5.1 | 0.3 | 0.5 | 0.3 | 0.4 | 1.1 | 0.5 | 1.1 | 0.4 | 0.4 |
| 16x32 | 2.3 | 151.5 | 2.9 | 0.1 | 0.2 | 0.1 | 0.1 | 0.3 | 1.2 | 0.3 | 0.5 | 0.1 |
| 32x16 | 1.6 | 194.7 | 2.5 | 0.1 | 0.4 | 0.1 | 0.1 | 0.4 | 0.6 | 0.4 | 0.3 | 0.0 |
| 16x8 | 4.0 | 66.9 | 2.2 | 0.1 | 0.2 | 0.1 | 0.1 | 0.5 | 0.3 | 0.5 | 0.2 | 0.1 |
| 8x16 | 4.9 | 50.1 | 2.0 | 0.1 | 0.2 | 0.1 | 0.1 | 0.3 | 0.5 | 0.3 | 0.2 | 0.1 |
| 4x4 | 6.8 | 23.6 | 1.3 | 0.1 | 0.1 | 0.1 | 0.2 | 0.2 | 0.1 | 0.2 | 0.2 | 0.2 |
| 8x4 | 1.3 | 34.3 | 0.4 | 0.0 | 0.0 | 0.0 | 0.0 | 0.1 | 0.0 | 0.1 | 0.0 | 0.0 |
| 4x8 | 1.3 | 26.6 | 0.3 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| **all** | 100.0 | 122.4 | 100.0 | 2.4 | 7.6 | 2.4 | 3.6 | 13.9 | 38.4 | 13.9 | 15.4 | 2.5 |

Row pass 16.0 %, column pass 81.6 %, outside the passes 2.5 %.

### taras-YGehldC-PA: R_ITX_W by eob class

| eob | blocks % | clocks a block | R_ITX_W % | row pass % | column pass % | of the column pass: levels % | load + store % |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | 36.4 | 90.7 | 26.9 | 3.1 | 23.0 | 9.9 | 8.9 |
| 2-4 | 21.8 | 126.7 | 22.6 | 2.3 | 19.8 | 9.7 | 6.3 |
| 5-16 | 26.7 | 125.8 | 27.4 | 4.5 | 22.3 | 10.6 | 7.5 |
| 17-64 | 12.8 | 166.7 | 17.4 | 4.3 | 12.8 | 6.2 | 4.2 |
| 65-256 | 2.2 | 289.9 | 5.3 | 1.7 | 3.5 | 1.8 | 1.0 |
| 257+ | 0.1 | 440.6 | 0.4 | 0.2 | 0.2 | 0.1 | 0.1 |

### taras-YGehldC-PA: R_ITX_W by row extent (rext: rows of the coefficient matrix that hold a scan position below eob)

| rext | blocks % | clocks a block | R_ITX_W % | row pass % | column pass % | of the column pass: levels % | load + store % |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | 43.5 | 97.2 | 34.6 | 3.7 | 29.8 | 13.3 | 11.0 |
| 2 | 12.5 | 123.8 | 12.6 | 1.3 | 11.0 | 5.4 | 3.5 |
| 3-4 | 22.7 | 121.3 | 22.5 | 3.3 | 18.7 | 8.9 | 6.2 |
| 5-8 | 15.9 | 147.2 | 19.1 | 4.3 | 14.5 | 6.8 | 4.9 |
| 9-16 | 4.9 | 240.3 | 9.7 | 2.8 | 6.7 | 3.4 | 2.0 |
| 17-32 | 0.4 | 422.4 | 1.5 | 0.6 | 0.9 | 0.5 | 0.2 |

### taras-YGehldC-PA: R_ITX_W by size and row extent

Cells: % of the clip's R_ITX_W (blocks of that size and extent, both passes); in brackets the share of the size's blocks.

| size | rext 1 | rext 2 | rext 3-4 | rext 5-8 | rext 9-16 | rext 17-32 |
|---|---:|---:|---:|---:|---:|---:|
| 32x32 | 11.1 (30.1) | 5.7 (15.3) | 9.2 (23.4) | 8.0 (19.0) | 4.8 (10.1) | 1.1 (2.0) |
| 16x16 | 14.8 (52.1) | 2.7 (9.1) | 5.7 (18.9) | 5.4 (15.3) | 1.9 (4.5) | 0.0 (0.0) |
| 64x64 | 4.0 (31.8) | 2.1 (16.7) | 3.4 (26.7) | 1.9 (14.2) | 1.3 (9.0) | 0.3 (1.6) |
| 8x8 | 2.0 (42.9) | 0.6 (12.4) | 1.5 (28.2) | 1.0 (16.5) | 0.0 (0.0) | 0.0 (0.0) |
| 16x32 | 0.2 (7.9) | 0.3 (11.8) | 0.7 (24.9) | 1.0 (34.9) | 0.6 (17.8) | 0.1 (2.7) |
| 32x16 | 0.1 (4.7) | 0.1 (7.3) | 0.4 (19.4) | 0.9 (35.7) | 1.0 (32.9) | 0.0 (0.0) |
| 16x8 | 0.5 (27.7) | 0.4 (17.4) | 0.6 (30.0) | 0.7 (25.0) | 0.0 (0.0) | 0.0 (0.0) |
| 8x16 | 0.7 (38.6) | 0.4 (19.0) | 0.5 (24.0) | 0.3 (15.5) | 0.1 (3.0) | 0.0 (0.0) |

### taras-YGehldC-PA: R_ITX_W by the 1D transform of each pass

| pass | DCT % | ADST8 / ADST16 % | stream (identity, ADST4, WHT) % |
|---|---:|---:|---:|
| row | 15.0 | 0.9 | 0.1 |
| column | 78.2 | 3.3 | 0.1 |

Blocks with rext = 1 and a DCT column pass: 40.2 % of the blocks, their column passes 28.4 % of R_ITX_W. Blocks with eob = 1 and DCT both ways: 32.3 % of the blocks, 24.9 % of R_ITX_W.

### SwSsKM61Bi4: R_ITX_W by transform size, pass and part

746,037 blocks with a residual of 2,856,157 transform blocks; R_ITX_W 100,499,032 clocks, 134.7 a block. Cells: % of the clip's R_ITX_W.

| size | blocks % | clocks a block | R_ITX_W % | row: load | levels | store | overhead | col: load | levels | store | overhead | block (3) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 32x32 | 18.1 | 278.5 | 37.5 | 0.6 | 2.7 | 0.6 | 1.0 | 4.3 | 17.2 | 4.3 | 6.5 | 0.4 |
| 16x16 | 41.5 | 88.3 | 27.2 | 0.9 | 2.4 | 0.8 | 1.2 | 4.9 | 7.5 | 4.9 | 3.7 | 0.9 |
| 64x64 | 2.9 | 1035.9 | 22.6 | 0.1 | 1.1 | 0.1 | 0.3 | 1.4 | 14.0 | 1.4 | 4.2 | 0.1 |
| 8x8 | 17.5 | 40.1 | 5.2 | 0.5 | 0.5 | 0.5 | 0.4 | 1.0 | 0.5 | 1.0 | 0.4 | 0.4 |
| 4x4 | 8.7 | 25.0 | 1.6 | 0.1 | 0.1 | 0.1 | 0.2 | 0.3 | 0.1 | 0.2 | 0.2 | 0.2 |
| 16x8 | 2.8 | 70.7 | 1.5 | 0.1 | 0.2 | 0.1 | 0.1 | 0.3 | 0.2 | 0.3 | 0.1 | 0.1 |
| 8x16 | 3.5 | 56.2 | 1.4 | 0.1 | 0.1 | 0.1 | 0.1 | 0.2 | 0.3 | 0.2 | 0.2 | 0.1 |
| 16x32 | 1.0 | 160.6 | 1.2 | 0.1 | 0.1 | 0.1 | 0.1 | 0.1 | 0.5 | 0.1 | 0.2 | 0.0 |
| 32x16 | 0.7 | 201.7 | 1.1 | 0.0 | 0.2 | 0.0 | 0.1 | 0.2 | 0.3 | 0.2 | 0.1 | 0.0 |
| 8x4 | 1.5 | 33.0 | 0.4 | 0.0 | 0.0 | 0.0 | 0.0 | 0.1 | 0.0 | 0.1 | 0.0 | 0.0 |
| 4x8 | 1.8 | 25.3 | 0.3 | 0.0 | 0.0 | 0.0 | 0.0 | 0.1 | 0.1 | 0.1 | 0.0 | 0.0 |
| **all** | 100.0 | 134.7 | 100.0 | 2.5 | 7.4 | 2.4 | 3.5 | 12.9 | 40.6 | 12.9 | 15.6 | 2.2 |

Row pass 15.8 %, column pass 82.0 %, outside the passes 2.2 %.

### SwSsKM61Bi4: R_ITX_W by eob class

| eob | blocks % | clocks a block | R_ITX_W % | row pass % | column pass % | of the column pass: levels % | load + store % |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | 38.2 | 86.5 | 24.5 | 2.9 | 20.8 | 8.7 | 8.2 |
| 2-4 | 17.0 | 138.1 | 17.4 | 1.7 | 15.4 | 7.8 | 4.6 |
| 5-16 | 25.9 | 162.3 | 31.2 | 4.3 | 26.3 | 13.8 | 7.4 |
| 17-64 | 14.6 | 174.8 | 18.9 | 4.3 | 14.3 | 7.5 | 4.1 |
| 65-256 | 4.1 | 238.6 | 7.3 | 2.4 | 4.8 | 2.6 | 1.3 |
| 257+ | 0.2 | 394.7 | 0.6 | 0.3 | 0.3 | 0.2 | 0.1 |

### SwSsKM61Bi4: R_ITX_W by row extent (rext: rows of the coefficient matrix that hold a scan position below eob)

| rext | blocks % | clocks a block | R_ITX_W % | row pass % | column pass % | of the column pass: levels % | load + store % |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | 43.3 | 93.6 | 30.1 | 3.3 | 25.8 | 11.3 | 9.7 |
| 2 | 9.1 | 133.8 | 9.0 | 0.9 | 7.9 | 4.0 | 2.4 |
| 3-4 | 22.4 | 151.6 | 25.2 | 3.1 | 21.6 | 11.3 | 6.1 |
| 5-8 | 18.5 | 162.1 | 22.2 | 4.6 | 17.3 | 8.8 | 5.2 |
| 9-16 | 6.2 | 252.4 | 11.6 | 3.3 | 8.2 | 4.5 | 2.1 |
| 17-32 | 0.5 | 497.8 | 1.8 | 0.6 | 1.2 | 0.7 | 0.2 |

### SwSsKM61Bi4: R_ITX_W by size and row extent

Cells: % of the clip's R_ITX_W (blocks of that size and extent, both passes); in brackets the share of the size's blocks.

| size | rext 1 | rext 2 | rext 3-4 | rext 5-8 | rext 9-16 | rext 17-32 |
|---|---:|---:|---:|---:|---:|---:|
| 32x32 | 8.8 (25.7) | 3.2 (9.3) | 10.9 (29.7) | 9.8 (25.1) | 3.7 (8.4) | 1.0 (1.8) |
| 16x16 | 14.1 (55.6) | 2.2 (8.3) | 4.8 (17.8) | 3.6 (11.5) | 2.6 (6.7) | 0.0 (0.0) |
| 64x64 | 3.5 (16.3) | 2.5 (11.7) | 7.0 (31.9) | 5.0 (21.9) | 3.9 (15.9) | 0.7 (2.4) |
| 8x8 | 1.6 (36.1) | 0.5 (9.5) | 1.0 (18.7) | 2.1 (35.6) | 0.0 (0.0) | 0.0 (0.0) |
| 4x4 | 0.7 (45.2) | 0.1 (7.3) | 0.8 (47.5) | 0.0 (0.0) | 0.0 (0.0) | 0.0 (0.0) |
| 16x8 | 0.3 (26.7) | 0.2 (15.0) | 0.2 (14.4) | 0.7 (43.9) | 0.0 (0.0) | 0.0 (0.0) |
| 8x16 | 0.4 (33.2) | 0.2 (14.3) | 0.2 (13.9) | 0.2 (14.1) | 0.5 (24.5) | 0.0 (0.0) |
| 16x32 | 0.1 (5.1) | 0.1 (6.4) | 0.2 (19.2) | 0.4 (34.6) | 0.3 (26.0) | 0.1 (8.6) |

### SwSsKM61Bi4: R_ITX_W by the 1D transform of each pass

| pass | DCT % | ADST8 / ADST16 % | stream (identity, ADST4, WHT) % |
|---|---:|---:|---:|
| row | 15.1 | 0.6 | 0.1 |
| column | 79.9 | 2.0 | 0.1 |

Blocks with rext = 1 and a DCT column pass: 41.3 % of the blocks, their column passes 25.1 % of R_ITX_W. Blocks with eob = 1 and DCT both ways: 35.1 % of the blocks, 23.2 % of R_ITX_W.

## 2. Candidates

| name | file | rules beyond T | what |
|---|---|---|---|
| O1 overlap (K60-136 rule) | a1_overlap.json | `{"itx_overlap": 1}` | the overlap rule of TO1_overlap.json: a group every max(G, levels + 3) clocks |
| P pipe | a2_pipe.json | `{"itx_pipe": true}` | loader, engine and store side by side: the engine starts a group every max(G, levels) clocks (in itx2d, the engine untouched) |
| D dc | a3_dc.json | `{"itx_dc": 4, "itx_dc_rect": 5}` | eob = 1 and DCT both ways: a scalar chain for the whole block, 4 clocks for both passes (5 for a 2:1 block: the pre-scale) |
| F flat column | a4_colflat.json | `{"itx_col_flat": 4}` | rext = 1, DCT columns, w <= 32: the column pass is Round2(2896 x, 12) of row 0, read back for every row (4 clocks) |
| H handshake | a5_handshake.json | `{"dq_tail": 0, "itx_fixed": 1}` | R_DQ_LAST2 and R_ITX_START gone (start while the last coefficient is in flight) and done raised with the last store: 1 clock outside the passes instead of 3; needs recon_top |
| P + load 2 | b1_pipe_load2.json | `{"itx_load_k": 2, "itx_pipe": true}` | P with two vectors a clock into the engine (a second read port and rotator on the transpose memory) |
| P + load 2 + store 2 | b2_pipe_wide2.json | `{"itx_load_k": 2, "itx_pipe": true, "itx_store_k": 2}` | P with two vectors a clock in and out; the store side needs a second write port, which LUT RAM does not have: a bound, not a design |
| P + 2 engines | b3_pipe_eng2.json | `{"itx_engines": 2, "itx_pipe": true}` | P with two level engines taking groups in turn |
| P + small 2nd engine | b4_pipe_eng2small.json | `{"itx_engines": 2, "itx_engines_maxn": 16, "itx_pipe": true}` | P with a second engine for N <= 16 only |
| P + D | c1_pipe_dc.json | `{"itx_dc": 4, "itx_dc_rect": 5, "itx_pipe": true}` | pipe and the scalar chain |
| B built (P + D + F) | c2_rtl_itx2d.json | `{"itx_col_flat": 4, "itx_dc": 4, "itx_dc_rect": 5, "itx_pipe": true}` | rtl/itx2d.sv v6 on branch itx-fast: tb/test_itx2d.py holds every block's clocks to these rules |
| B + H | c3_built_hs.json | `{"dq_tail": 0, "itx_col_flat": 4, "itx_dc": 4, "itx_dc_rect": 5, "itx_fixed": 1, "itx_pipe": true}` | the built block with the handshake clocks removed |
| B + H + 2 engines | c4_built_hs_eng2.json | `{"dq_tail": 0, "itx_col_flat": 4, "itx_dc": 4, "itx_dc_rect": 5, "itx_engines": 2, "itx_fixed": 1, "itx_pipe": true}` | the above with two level engines |
| B + row pass hidden (bound) | c5_built_rowhidden.json | `{"itx_col_flat": 4, "itx_dc": 4, "itx_dc_rect": 5, "itx_pipe": true, "itx_row_hidden": true}` | the built block with every row pass at no cost: the most a second engine + transpose memory for the next block's row pass could give |
| U unrolled DCT | d1_unrolled.json | `{"itx_pipe": true, "itx_unrolled": {"adst": false, "stage": 1}}` | DCT passes through an unrolled network, one vector a clock, a register a level; ADST8 / ADST16 stay on the level engine (pipe) |
| UA unrolled DCT + ADST | d2_unrolled_adst.json | `{"itx_pipe": true, "itx_unrolled": {"adst": true, "stage": 1}}` | U with unrolled ADST8 / ADST16 networks too: no level engine left |
| UA2: UA, 2 levels a stage | d3_unrolled_adst2.json | `{"itx_pipe": true, "itx_unrolled": {"adst": true, "stage": 2}}` | UA with a register every second level |
| UA + D + F | e1_ua_dc_flat.json | `{"itx_col_flat": 4, "itx_dc": 4, "itx_dc_rect": 5, "itx_pipe": true, "itx_unrolled": {"adst": true, "stage": 1}}` | unrolled networks with the two shortcuts of the built block |
| UA + D + F + H | e2_ua_dc_flat_hs.json | `{"dq_tail": 0, "itx_col_flat": 4, "itx_dc": 4, "itx_dc_rect": 5, "itx_fixed": 1, "itx_pipe": true, "itx_unrolled": {"adst": true, "stage": 1}}` | the above with the handshake clocks removed |
| UA2 + D + F + H | e3_ua2_dc_flat_hs.json | `{"dq_tail": 0, "itx_col_flat": 4, "itx_dc": 4, "itx_dc_rect": 5, "itx_fixed": 1, "itx_pipe": true, "itx_unrolled": {"adst": true, "stage": 2}}` | the above with a register every second level |

### 4thTTlsnjFo

Clocks in millions (cost model). Stage = every R_ state but R_IDLE. DQ tail = R_DQ_LAST2 + R_ITX_START. Worst frame = the frame with the most stage clocks under the candidate. The card's longest frame is frame 1 (19.76 M clocks, R_IDLE 44.3 %).

| candidate | R_ITX_W | of T % | DQ tail | stage | of T % | saved | worst frame | its stage clocks | of T % | longest frame's stage clocks | of T % |
|---|---:|---:|---:|---:|---:|---:|---|---:|---:|---:|---:|
| T (on the card) | 325.78 | 100.0 | 5.25 | 723.26 | 100.0 | 0.00 | f0 | 16.19 | 100.0 | 11.02 | 100.0 |
| O1 overlap (K60-136 rule) | 250.13 | 76.8 | 5.25 | 647.60 | 89.5 | 75.65 | f0 | 15.36 | 94.9 | 9.98 | 90.6 |
| P pipe | 203.64 | 62.5 | 5.25 | 601.12 | 83.1 | 122.14 | f0 | 14.90 | 92.0 | 9.44 | 85.7 |
| D dc | 293.10 | 90.0 | 5.25 | 690.58 | 95.5 | 32.68 | f0 | 15.81 | 97.7 | 10.48 | 95.2 |
| F flat column | 289.08 | 88.7 | 5.25 | 686.56 | 94.9 | 36.70 | f0 | 15.82 | 97.7 | 10.54 | 95.6 |
| H handshake | 320.54 | 98.4 | 0.00 | 712.77 | 98.5 | 10.49 | f0 | 15.94 | 98.5 | 10.81 | 98.1 |
| P + load 2 | 195.25 | 59.9 | 5.25 | 592.73 | 82.0 | 130.53 | f0 | 14.69 | 90.7 | 9.24 | 83.9 |
| P + load 2 + store 2 | 187.56 | 57.6 | 5.25 | 585.03 | 80.9 | 138.23 | f0 | 14.48 | 89.5 | 9.02 | 81.9 |
| P + 2 engines | 151.17 | 46.4 | 5.25 | 548.64 | 75.9 | 174.61 | f0 | 14.39 | 88.9 | 8.90 | 80.8 |
| P + small 2nd engine | 193.35 | 59.3 | 5.25 | 590.82 | 81.7 | 132.44 | f0 | 14.78 | 91.3 | 9.28 | 84.3 |
| P + D | 182.35 | 56.0 | 5.25 | 579.83 | 80.2 | 143.43 | f0 | 14.60 | 90.2 | 9.04 | 82.1 |
| B built (P + D + F) | 176.70 | 54.2 | 5.25 | 574.17 | 79.4 | 149.09 | f0 | 14.54 | 89.8 | 8.99 | 81.6 |
| B + H | 171.45 | 52.6 | 0.00 | 563.68 | 77.9 | 159.58 | f0 | 14.29 | 88.3 | 8.78 | 79.7 |
| B + H + 2 engines | 123.90 | 38.0 | 0.00 | 516.13 | 71.4 | 207.13 | f0 | 13.82 | 85.3 | 8.28 | 75.1 |
| B + row pass hidden (bound) | 126.20 | 38.7 | 5.25 | 523.68 | 72.4 | 199.58 | f0 | 13.48 | 83.3 | 7.94 | 72.1 |
| U unrolled DCT | 118.85 | 36.5 | 5.25 | 516.32 | 71.4 | 206.93 | f0 | 13.95 | 86.2 | 8.42 | 76.4 |
| UA unrolled DCT + ADST | 115.40 | 35.4 | 5.25 | 512.88 | 70.9 | 210.38 | f0 | 13.85 | 85.5 | 8.37 | 76.0 |
| UA2: UA, 2 levels a stage | 100.62 | 30.9 | 5.25 | 498.09 | 68.9 | 225.16 | f0 | 13.62 | 84.1 | 8.13 | 73.8 |
| UA + D + F | 97.89 | 30.0 | 5.25 | 495.37 | 68.5 | 227.89 | f0 | 13.60 | 84.0 | 8.04 | 73.0 |
| UA + D + F + H | 92.65 | 28.4 | 0.00 | 484.88 | 67.0 | 238.38 | f0 | 13.36 | 82.5 | 7.83 | 71.1 |
| UA2 + D + F + H | 80.88 | 24.8 | 0.00 | 473.11 | 65.4 | 250.15 | f0 | 13.17 | 81.3 | 7.65 | 69.4 |

### taras-YGehldC-PA

Clocks in millions (cost model). Stage = every R_ state but R_IDLE. DQ tail = R_DQ_LAST2 + R_ITX_START. Worst frame = the frame with the most stage clocks under the candidate. The card's longest frame is frame 250 (14.74 M clocks, R_IDLE 4.4 %).

| candidate | R_ITX_W | of T % | DQ tail | stage | of T % | saved | worst frame | its stage clocks | of T % | longest frame's stage clocks | of T % |
|---|---:|---:|---:|---:|---:|---:|---|---:|---:|---:|---:|
| T (on the card) | 490.53 | 100.0 | 8.01 | 1196.03 | 100.0 | 0.00 | f250 | 14.08 | 100.0 | 14.08 | 100.0 |
| O1 overlap (K60-136 rule) | 382.66 | 78.0 | 8.01 | 1088.15 | 91.0 | 107.87 | f250 | 13.21 | 93.8 | 13.21 | 93.8 |
| P pipe | 312.92 | 63.8 | 8.01 | 1018.42 | 85.2 | 177.60 | f250 | 12.72 | 90.3 | 12.72 | 90.3 |
| D dc | 377.45 | 76.9 | 8.01 | 1082.94 | 90.5 | 113.08 | f250 | 13.67 | 97.1 | 13.67 | 97.1 |
| F flat column | 376.47 | 76.7 | 8.01 | 1081.97 | 90.5 | 114.05 | f250 | 13.58 | 96.4 | 13.58 | 96.4 |
| H handshake | 482.52 | 98.4 | 0.00 | 1180.00 | 98.7 | 16.02 | f250 | 13.91 | 98.8 | 13.91 | 98.8 |
| P + load 2 | 301.24 | 61.4 | 8.01 | 1006.74 | 84.2 | 189.28 | f250 | 12.57 | 89.3 | 12.57 | 89.3 |
| P + load 2 + store 2 | 289.96 | 59.1 | 8.01 | 995.46 | 83.2 | 200.57 | f250 | 12.44 | 88.3 | 12.44 | 88.3 |
| P + 2 engines | 229.52 | 46.8 | 8.01 | 935.02 | 78.2 | 261.01 | f250 | 12.20 | 86.6 | 12.20 | 86.6 |
| P + small 2nd engine | 299.76 | 61.1 | 8.01 | 1005.26 | 84.0 | 190.77 | f250 | 12.58 | 89.3 | 12.58 | 89.3 |
| P + D | 243.10 | 49.6 | 8.01 | 948.60 | 79.3 | 247.43 | f250 | 12.42 | 88.2 | 12.42 | 88.2 |
| B built (P + D + F) | 228.51 | 46.6 | 8.01 | 934.00 | 78.1 | 262.02 | f250 | 12.31 | 87.4 | 12.31 | 87.4 |
| B + H | 220.49 | 45.0 | 0.00 | 917.98 | 76.8 | 278.05 | f250 | 12.14 | 86.2 | 12.14 | 86.2 |
| B + H + 2 engines | 159.14 | 32.4 | 0.00 | 856.63 | 71.6 | 339.40 | f250 | 11.67 | 82.8 | 11.67 | 82.8 |
| B + row pass hidden (bound) | 177.26 | 36.1 | 8.01 | 882.76 | 73.8 | 313.27 | f250 | 11.68 | 82.9 | 11.68 | 82.9 |
| U unrolled DCT | 173.71 | 35.4 | 8.01 | 879.21 | 73.5 | 316.82 | f250 | 11.84 | 84.0 | 11.84 | 84.0 |
| UA unrolled DCT + ADST | 170.28 | 34.7 | 8.01 | 875.78 | 73.2 | 320.24 | f250 | 11.78 | 83.6 | 11.78 | 83.6 |
| UA2: UA, 2 levels a stage | 147.58 | 30.1 | 8.01 | 853.08 | 71.3 | 342.95 | f250 | 11.56 | 82.1 | 11.56 | 82.1 |
| UA + D + F | 123.24 | 25.1 | 8.01 | 828.74 | 69.3 | 367.29 | f250 | 11.49 | 81.6 | 11.49 | 81.6 |
| UA + D + F + H | 115.23 | 23.5 | 0.00 | 812.71 | 68.0 | 383.31 | f250 | 11.32 | 80.4 | 11.32 | 80.4 |
| UA2 + D + F + H | 100.42 | 20.5 | 0.00 | 797.91 | 66.7 | 398.12 | f250 | 11.15 | 79.2 | 11.15 | 79.2 |

### SwSsKM61Bi4

Clocks in millions (cost model). Stage = every R_ state but R_IDLE. DQ tail = R_DQ_LAST2 + R_ITX_START. Worst frame = the frame with the most stage clocks under the candidate. The card's longest frame is frame 57 (13.40 M clocks, R_IDLE 29.6 %).

| candidate | R_ITX_W | of T % | DQ tail | stage | of T % | saved | worst frame | its stage clocks | of T % | longest frame's stage clocks | of T % |
|---|---:|---:|---:|---:|---:|---:|---|---:|---:|---:|---:|
| T (on the card) | 100.50 | 100.0 | 1.49 | 231.89 | 100.0 | 0.00 | f0 | 10.66 | 100.0 | 9.43 | 100.0 |
| O1 overlap (K60-136 rule) | 79.65 | 79.3 | 1.49 | 211.05 | 91.0 | 20.85 | f0 | 9.99 | 93.7 | 8.75 | 92.7 |
| P pipe | 64.84 | 64.5 | 1.49 | 196.23 | 84.6 | 35.66 | f0 | 9.56 | 89.7 | 8.32 | 88.2 |
| D dc | 79.07 | 78.7 | 1.49 | 210.47 | 90.8 | 21.43 | f0 | 10.45 | 98.0 | 9.08 | 96.3 |
| F flat column | 79.91 | 79.5 | 1.49 | 211.30 | 91.1 | 20.59 | f0 | 10.39 | 97.4 | 9.05 | 95.9 |
| H handshake | 99.01 | 98.5 | 0.00 | 228.91 | 98.7 | 2.98 | f0 | 10.54 | 98.9 | 9.27 | 98.3 |
| P + load 2 | 62.61 | 62.3 | 1.49 | 194.00 | 83.7 | 37.89 | f0 | 9.47 | 88.8 | 8.17 | 86.6 |
| P + load 2 + store 2 | 60.46 | 60.2 | 1.49 | 191.85 | 82.7 | 40.04 | f0 | 9.37 | 87.9 | 8.03 | 85.1 |
| P + 2 engines | 46.03 | 45.8 | 1.49 | 177.43 | 76.5 | 54.47 | f0 | 9.08 | 85.1 | 7.82 | 82.9 |
| P + small 2nd engine | 62.56 | 62.3 | 1.49 | 193.96 | 83.6 | 37.94 | f0 | 9.49 | 89.0 | 8.25 | 87.4 |
| P + D | 51.65 | 51.4 | 1.49 | 183.04 | 78.9 | 48.85 | f0 | 9.40 | 88.2 | 8.03 | 85.2 |
| B built (P + D + F) | 49.60 | 49.4 | 1.49 | 180.99 | 78.1 | 50.90 | f0 | 9.34 | 87.6 | 7.96 | 84.4 |
| B + H | 48.11 | 47.9 | 0.00 | 178.01 | 76.8 | 53.88 | f0 | 9.22 | 86.5 | 7.80 | 82.7 |
| B + H + 2 engines | 33.01 | 32.8 | 0.00 | 162.91 | 70.3 | 68.98 | f0 | 8.77 | 82.2 | 7.34 | 77.8 |
| B + row pass hidden (bound) | 39.38 | 39.2 | 1.49 | 170.78 | 73.6 | 61.12 | f0 | 8.84 | 82.9 | 7.39 | 78.3 |
| U unrolled DCT | 32.54 | 32.4 | 1.49 | 163.94 | 70.7 | 67.96 | f0 | 8.76 | 82.2 | 7.37 | 78.2 |
| UA unrolled DCT + ADST | 32.10 | 31.9 | 1.49 | 163.50 | 70.5 | 68.40 | f0 | 8.72 | 81.7 | 7.35 | 77.9 |
| UA2: UA, 2 levels a stage | 27.91 | 27.8 | 1.49 | 159.31 | 68.7 | 72.59 | f0 | 8.57 | 80.3 | 7.17 | 76.0 |
| UA + D + F | 23.18 | 23.1 | 1.49 | 154.58 | 66.7 | 77.32 | f0 | 8.57 | 80.3 | 7.11 | 75.3 |
| UA + D + F + H | 21.69 | 21.6 | 0.00 | 151.59 | 65.4 | 80.30 | f0 | 8.45 | 79.2 | 6.95 | 73.7 |
| UA2 + D + F + H | 19.02 | 18.9 | 0.00 | 148.93 | 64.2 | 82.97 | f0 | 8.32 | 78.1 | 6.81 | 72.2 |

## 3. The saving by how much of the frame the stage idles on the card

Frames classed by the card's R_IDLE share of the frame's clocks (all R_ states). Frame clocks: the card. Stage clocks and savings: the cost model. A saving is frame time only where the stage sets the pace; in a frame that idles half its clocks most of it turns into more idle.


### 4thTTlsnjFo

| R_IDLE share | frames | frame clocks (card), M | % of the clip | stage clocks T, M | B built (P + D + F): saved, M | % of the class's frame clocks | B + H: saved, M | % of the class's frame clocks | UA + D + F + H: saved, M | % of the class's frame clocks |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| < 20 % | 20 | 199.88 | 14.9 | 176.57 | 28.86 | 14.4 | 31.05 | 15.5 | 45.07 | 22.5 |
| 20-50 % | 78 | 538.61 | 40.1 | 349.33 | 75.86 | 14.1 | 80.98 | 15.0 | 120.22 | 22.3 |
| > 50 % | 158 | 603.90 | 45.0 | 197.36 | 44.36 | 7.3 | 47.55 | 7.9 | 73.09 | 12.1 |
| all | 256 | 1342.38 | 100.0 | 723.26 | 149.09 | 11.1 | 159.58 | 11.9 | 238.38 | 17.8 |

### taras-YGehldC-PA

| R_IDLE share | frames | frame clocks (card), M | % of the clip | stage clocks T, M | B built (P + D + F): saved, M | % of the class's frame clocks | B + H: saved, M | % of the class's frame clocks | UA + D + F + H: saved, M | % of the class's frame clocks |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| < 20 % | 75 | 707.64 | 43.5 | 647.34 | 114.06 | 16.1 | 121.49 | 17.2 | 169.32 | 23.9 |
| 20-50 % | 119 | 674.92 | 41.5 | 448.26 | 119.80 | 17.8 | 126.47 | 18.7 | 172.53 | 25.6 |
| > 50 % | 67 | 243.23 | 15.0 | 100.42 | 28.16 | 11.6 | 30.09 | 12.4 | 41.46 | 17.0 |
| all | 261 | 1625.78 | 100.0 | 1196.03 | 262.02 | 16.1 | 278.05 | 17.1 | 383.31 | 23.6 |

### SwSsKM61Bi4

| R_IDLE share | frames | frame clocks (card), M | % of the clip | stage clocks T, M | B built (P + D + F): saved, M | % of the class's frame clocks | B + H: saved, M | % of the class's frame clocks | UA + D + F + H: saved, M | % of the class's frame clocks |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| < 20 % | 1 | 12.15 | 1.9 | 10.66 | 1.32 | 10.9 | 1.44 | 11.9 | 2.22 | 18.2 |
| 20-50 % | 28 | 207.16 | 31.6 | 136.30 | 28.36 | 13.7 | 30.37 | 14.7 | 45.56 | 22.0 |
| > 50 % | 222 | 436.88 | 66.6 | 84.93 | 21.22 | 4.9 | 22.07 | 5.1 | 32.53 | 7.4 |
| all | 251 | 656.18 | 100.0 | 231.89 | 50.90 | 7.8 | 53.88 | 8.2 | 80.30 | 12.2 |
