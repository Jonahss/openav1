# Eight tile columns: eight engines, or four that take two tiles each (K60-179)

Status 2026-12-18: priced from measurements, nothing built. No RTL changed for this note (one fix to
`bin/chip_synth.sh`: a `-G` of a standing option now replaces it).

## 1. The question

24 of the 31 YouTube 2160p AV1 streams sampled on 2026-12-01 are cut into 8 tile columns by 4 tile rows with 128x128
superblocks; two more are 8 columns by 1 row. The decoder has four tile engines and refuses a tile row with more
columns than engines (`tb/host_regs.py`: `"{len(tiles)} tile columns on a {te}-engine build"`). Level 5.1, the 4K60
level, allows no more than 8 columns (`third_party/spec/av1-spec.txt`, Annex A: `5.1 ... MaxTiles 64, MaxTileCols 8`),
so eight is the whole requirement for a 4K60 chip.

Two ways to get there:

- **(a) eight engines**, one a tile column, as the four are today;
- **(b) four engines, two tiles each**: an engine decodes one superblock row of its first tile, then the same row
  of its second tile, and so on down the tile row.

## 2. Short answer

| | (a) eight engines | (b) four engines, two tiles each |
|---|---|---|
| logic | +1.94 M NAND2 equivalents (10.69 -> 12.64 M, +18.2 %), +102,906 flip-flops (synthesised) | about the same as today: a second entropy state and the switch (not synthesised; section 6) |
| memory | +51.75 Mbit of SRAM (273.9 -> 325.7 Mbit, +18.9 %) (synthesised) | +1.5 Mbit (a second working CDF set an engine), or +4.8 Mbit with the row store doubled |
| clocks per frame | the busiest column's work is the floor: 16 to 33 % of a frame's symbols on the five clips | the busiest pair's work is the floor: 27 to 36 % when the host pairs heavy tiles with light ones, 31 to 48 % with neighbours paired |
| what has to be built | TE = 8 is not a parameter change today: the host register map has room for four engines (section 5) | tile state kept per tile in the engine, column-ranged clears, the host's pairing; a redesign of the engine's control, no new datapath |

Recommendation (section 8): build (b), with the pairs chosen by the host from the tile sizes. Measured on today's
four-column clips, the four engines together do 1.9 engines' worth of work on the heaviest frame and wait the rest of
the time, so the engines we have are half idle; eight of them would be three quarters idle for 18 % more chip.

## 3. What the streams ask of the engines (the syntax model, no RTL)

`tools/ent_census.py` over the first 16 frames of five 8-column excerpts and of the two 4-column clips the budget
is measured on (atium `~/k179/census/ent_*.csv`, every run `rc=0`; reports `report.txt`, `pairing.txt`). A symbol
here is an arithmetic-coded symbol or a literal bit.

A tile row moves at the pace of its busiest engine, since reconstruction takes the columns of a superblock row in
order. So the engines' floor for a frame is the busiest engine's symbols, summed over the frame's tile rows. As a
share of the frame's symbols (mean over the 16 frames weighted by symbols / the largest frame):

| clip | tiles | symbols a frame: mean / largest | 8 engines | 4 engines, neighbours paired | 4 engines, paired by tile bytes |
|---|---|---:|---:|---:|---:|
| 7ZhdXgRfxHI (nature, 25 fps) | 8x4 | 824,128 / 5,934,162 | 17.2 % / 15.7 % | 30.7 % / 29.7 % | 27.6 % / 26.6 % |
| A2NO7BWFt8M (motorcycle POV) | 8x4 | 584,774 / 1,526,738 | 27.1 % / 28.3 % | 47.9 % / 51.9 % | 29.8 % / 30.5 % |
| LXb3EKWsInQ (Costa Rica, 10 bit) | 8x4 | 593,083 / 3,410,675 | 33.4 % / 31.8 % | 48.3 % / 44.8 % | 36.2 % / 35.5 % |
| P7yRYiBiV3g (music video) | 8x4 | 627,746 / 2,190,937 | 17.8 % / 16.3 % | 33.1 % / 30.6 % | 27.1 % / 27.1 % |
| Im7PaprUhqE (football) | 8x1 | 492,317 / 1,880,936 | 17.4 % / 16.1 % | 33.3 % / 30.2 % | 26.8 % / 26.9 % |
| 4thTTlsnjFo, as built | 4x1 | 620,481 / 4,035,556 | | 31.3 % / 28.1 % (four engines, one column each) | |
| taras-YGehldC-PA, as built | 4x1 | 579,936 / 1,312,418 | | 40.0 % / 34.8 % (four engines, one column each) | |

"Paired by tile bytes": per tile row the eight tiles sorted by their coded size, which the host reads from the tile
group before any decoding, the heaviest with the lightest. The lower bound for four engines is 25 %.

Read:

- The 8-column excerpts carry about as many symbols a frame as the 4-column clips (0.49 to 0.82 M against 0.58 and
  0.62 M; largest frame 1.5 to 5.9 M against 1.3 and 4.0 M).
- Columns are unequal: on two of the five clips one column of eight holds 27 to 33 % of the frame, so eight engines
  do not halve the busiest engine's load there. In that clip's tile rows one engine is the long pole whatever
  the count.
- Four engines with the pairs chosen by size carry a busiest-engine load of 27 to 36 %, no more than the busiest
  engine carries today on the two 4-column clips (31 and 40 %). With neighbours paired it is 31 to 48 %.

## 4. What an engine does today (whole frames, the RTL, with the K60-202 stores)

Whole 4K frames of 4thTTlsnjFo in the card's form on main `baeee60` (`bin/whatif_frame.sh --card ... TS_PERF_SYN=1`,
against u200-bec90-baeee60's counters), each engine's clocks from `syntax.csv` summed over the frame
(`~/k179/engine_frame.py`; the partition of `tools/syn_engines.py`). Logs in atium `~/openav1-wt-k179/logs`.

| frame | symbols | clocks to the last tile done | engine | work | waiting for reconstruction | palette hold | done | work clocks a symbol |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 0 (key frame) | 3,464,028 | 9,561,191 | 0 | 26.4 % | 62.1 % | 8.7 % | 2.9 % | 3.39 |
| | | | 1 | 22.0 % | 63.2 % | 5.3 % | 9.6 % | 3.19 |
| | | | 2 | 28.3 % | 52.7 % | 14.6 % | 4.4 % | 2.98 |
| | | | 3 | 33.4 % | 50.5 % | 12.0 % | 4.2 % | 2.77 |
| | | | all four | 1.10 engines' worth | | | | |
| 1 (the clip's largest) | 4,035,556 | 6,550,468 | 0 | 48.0 % | 43.3 % | 0 | 8.7 % | 3.27 |
| | | | 1 | 43.6 % | 47.0 % | 0 | 9.5 % | 3.19 |
| | | | 2 | 49.1 % | 35.3 % | 9.4 % | 6.3 % | 3.08 |
| | | | 3 | 51.8 % | 41.6 % | 0 | 6.6 % | 2.99 |
| | | | all four | 1.93 engines' worth | | | | |
| 2 | 1,129,289 | 3,392,869 | 0 | 42.5 % | 40.0 % | 0 | 17.6 % | 6.00 |
| | | | 1 | 45.1 % | 38.1 % | 0 | 16.8 % | 6.21 |
| | | | 2 | 46.0 % | 38.0 % | 0 | 16.0 % | 5.92 |
| | | | 3 | 55.9 % | 15.2 % | 0 | 28.9 % | 5.00 |
| | | | all four | 1.89 engines' worth | | | | |

Each run ended `TESTS=1 PASS=1 FAIL=0` (picture identical to the model) and `ramq ... rc=0`; the clocks are the
`perf N clocks to the last tile done` lines (`engine_frames.txt` has the table as printed).

"Palette hold" is an engine stopped at a palette block until reconstruction has taken it (the open point of
docs/engines-side-by-side.md); this clip's key frame and one column of frame 1 have such blocks. "Waiting" is the
engine holding a finished transform block because its store, or reconstruction, has no room:
reconstruction is the limit in those clocks. "Done" is the engine idle with its tile finished while reconstruction
works through what is stored.

Read:

- On the clip's three heaviest frames the four engines together do 1.10, 1.93 and 1.89 engines' worth of work.
  None works more than 56 % of a frame, and each waits for reconstruction 15 to 63 % of it. The engines are not
  the limit of these frames; the card's budget says the same for the whole clips (`~/logs/chip-budget-bec90-baeee60.txt`, the row `syn gone ... 0.2 %` under "share of the clip's clocks" for
  both clips: reconstruction waiting for syntax is 0.2 % of each clip's clocks).
- An engine spends 2.8 to 3.4 work clocks a symbol on the two heavy frames and 5.0 to 6.2 on the lighter
  one, where block syntax (the wait for the MV stack) is a larger part of an engine's work.
- The card gives the busiest engine these many clocks a symbol (frame clocks on u200-bec90-baeee60 over the busiest
  column's symbols, `~/k179/census/card_vs_symbols.txt`): 8.35 on frame 0, 5.80 on frame 1, 8.97 on frame 2, 13 to 20
  on the first 16 frames of taras-YGehldC-PA, 27 and more on the light frames of 4thTTlsnjFo. An engine that had to
  do two such columns would need its clocks a symbol twice: 6.0 to 6.5 on frame 1, against the 5.80 the frame has.
  So on a frame like frame 1, pairing its two heaviest columns on one engine would make that engine the limit, by a
  few per cent; pairing a heavy with a light one would not (frame 1's columns are 23.8, 22.2, 25.9 and 28.1 % of
  the symbols; two engines with a heavy and a light column each carry about 50 % each, 3.2 clocks x 2.0 M symbols =
  6.5 M clocks, the frame's own length: no room to spare on two engines, half the frame to spare on four).

## 5. (a) Eight engines

**Gates and bits, measured.** The whole decoder synthesised for Nangate45 with `-G TE=8` on main `baeee60`
(`~/chip/decoder-nangate45-baeee60-te8`, `config.txt`: `params ... PK10=1 TE=8`), beside the standing four-engine run
(`~/chip/decoder-nangate45-13cd8b1`), `tools/chip_figures.py`:

    TE=4  total: logic 8533847 um2 = 10.694 M NAND2-eq, 531935 flip-flops, SRAM macros 273921424 bits (33438 kB)
    TE=8  total: logic 10084288 um2 = 12.637 M NAND2-eq, 634841 flip-flops, SRAM macros 325673600 bits (39755 kB)
    TE=4  u_ts | tile_engines | 1923.5 kNAND2 | 102797 FF | 51612912 SRAM bits
    TE=8  u_ts | tile_engines | 3850.7 kNAND2 | 205458 FF | 103225824 SRAM bits

So eight engines cost +1.943 M NAND2 equivalents (+18.2 %), +102,906 flip-flops and +51,752,176 SRAM bits (+18.9 %);
`tile_engines` doubles to 30.5 % of the decoder's logic. Both are the synthesised netlist before buffering.
The clock before layout does not move: the slowest path is again inside one engine (`g_e[7].u_ts/u_lr`),
`tile_engines` 368 MHz against 370 with four, `recon_top` 382 (the run was made without setup repair, as the
standing one; `repair_design: wns_ns -2.072` against `-2.221`).

One engine as built (chip run `~/chip/decoder-nangate45-13cd8b1`, `tools/chip_figures.py --depth 5` and
`mems.tsv`; main differs from 13cd8b1 by one counter register):

| | |
|---|---:|
| logic, `tile_syntax` | 452.5 to 453.1 thousand NAND2 equivalents, 23,814 flip-flops |
| memory inside `tile_syntax` | 12,325,052 bits |
| its store and event window outside it (`ev_store`, `rec_fifo`) | 578,176 bits |
| `tile_engines` beyond its four engines (stores' logic, windows, the arbitration) | 112.5 thousand NAND2 equivalents for four |

The 12.3 Mbit of one engine: motion information of the frame being decoded 5,832,704 (`mv_mem`, 89 bits x 65,536
4x4 units) and its two line memories 131,072; the motion-field band 4,718,592; the working and the default CDF sets
369,246 each; the coefficient store 507,904; the segment-map band 196,608; the neighbour contexts about 161,000; the
palette map 24,576. Most of it (10.9 Mbit) is in memories addressed by the position in the FRAME, sized for a tile
4,096 samples wide, because one engine must be able to take a whole 4K picture as a single tile (what software
encoders write by default). Eight engines carry eight such sets although eight tile columns together cover the
picture once.

**It is not a parameter change.** `TE=8` builds in simulation, and three whole-frame runs of it on the 8-column
excerpts all ended without a result (`~/openav1-wt-k179/logs/whatif-k179-te8-*.log`): two with
`AssertionError: ... frame 0 tile row 0: a tile FIFO dropped a push (overflow or a split write)`,
`TESTS=1 PASS=0 FAIL=1`, the third stopped by me after its byte positions had not moved for 50 minutes. The cause is in
the host register map (`rtl/dec_host.sv`, header): `0x060 + 4e` holds engine e's columns and `0x070 + 4e` its byte
FIFO status, so engine 4's column register is engine 0's status register. The engine select in `CTRL[25:24]` and
the host's mask `3 << 24` are two bits as well. None of the figures those runs printed is used here.

**What it would also need:** eight byte FIFOs and feeds in the host shell, reconstruction's turn-taking over eight
queues (in the RTL already, and it did not slow the clock above), and a place on the card: the U200 image is at 86.67 % of its UltraRAM
with four engines, so eight is a U250 build (K60-159).

## 6. (b) Four engines, two tiles each

Tiles are independent for entropy decoding, intra prediction and MV prediction, and an engine's large memories are
addressed by frame position. Two tiles of the same tile row cover different columns, so they can live in ONE
engine's memories side by side. What then has to exist once per tile, and where the switch is cheapest:

**Switch at the end of a superblock row of the tile.** At that point the left contexts are cleared anyway
(`blk_ctx`: `clear_left`, "superblock row start: coefficient contexts left := 0"), the partition stack is empty and
no block is in flight. What is still live per tile:

| state | size | as built | for two tiles |
|---|---:|---|---|
| working CDF set | 369,246 bits (1,501 rows x 246) | one in `cdf_store` beside the frame's defaults | a second working set, selected by a tile bit on the address: +369,246 bits an engine. No copy at a switch |
| arithmetic decoder | 70 bits (`msac`: rng 16, val 16, win 32, wcnt 6) | registers | a second copy, swapped at the switch |
| position in the tile's bytes | the byte FIFO of the engine in `dec_host` (2^10 words) | one an engine | one a tile: +4 FIFOs of 1,024 words, or the host refills one FIFO per row (it knows where a row ends only by decoding, so a second FIFO it is) |
| tile geometry, tile-done flag, the tile's row counter | tens of bits | registers | twice |
| above contexts, segment strip, MV and motion-field memories | 10.9 Mbit | frame-addressed | shared as they are |
| the row store (K60-202: events, block records, non-zero coefficients) | 1,063,936 bits | one first-in first-out store an engine | shared: see below |

Two clears are not column-ranged today and would wipe the other tile's state: `mv_mem` clears the written bits of
whole rows when a tile starts a superblock row, and `blk_ctx`'s tile-start clear of the level contexts is a valid
bit per word for the whole width. Both tiles of a pair start together, so the second is harmless; the first has to
take the tile's column range.

**The store needs no second copy.** Reconstruction takes the columns of a superblock row in order. If an engine
always decodes its lower column first, its events arrive in the store in exactly the order reconstruction will
want them (row r of the lower column, row r of the higher, row r+1 of the lower, ...), whichever two columns the
host gave it. That is what makes the pairing free to choose.

**Does a row of two tiles fit the store as built** (4,096 events, 512 block records, 16,384 non-zero coefficients)?
`tools/row_census.py` on the same 16 frames (`~/k179/census/rows_report.txt`; with 128x128 superblocks a row of an
8-column tile is the area of a 64-line row of a 4-column one):

| clip | one tile: largest row (events / block records / non-zero) | rows past the store | two neighbouring tiles: largest | rows past the store |
|---|---|---:|---|---:|
| 7ZhdXgRfxHI | 1,270 / 260 / 16,791 | 0.18 % | 2,486 / 518 / 32,242 | 5.24 % |
| A2NO7BWFt8M | 1,738 / 382 / 10,404 | 0 | 2,331 / 541 / 19,681 | 0.46 % |
| LXb3EKWsInQ | 1,492 / 370 / 18,696 | 0.37 % | 2,525 / 591 / 28,283 | 3.31 % |
| P7yRYiBiV3g | 1,636 / 367 / 9,351 | 0 | 3,242 / 721 / 17,709 | 1.10 % |
| Im7PaprUhqE (sb64) | 1,871 / 227 / 8,240 | 0 | 3,214 / 442 / 14,937 | 0 |

A row that does not fit makes its engine wait as it does today (slower on that row, never wrong). Doubling the
block-record and coefficient memories (1,024 and 32,768 entries, +834,560 bits an engine) holds every row of two
neighbours seen in these frames (the largest: 32,242 coefficients).

**Price.** Memory: +369,246 bits an engine for the CDF set, +1.48 Mbit for four (0.5 % of the decoder's 273.9
Mbit); with the store doubled +4.8 Mbit (1.8 %). Logic: a second `msac` state, the tile bit on the CDF address, the
column-ranged clear, four more byte FIFOs with their feed, and the switch in `tile_syntax`'s control. Not
synthesised; none of it is a datapath, and the engine's 453 thousand NAND2 equivalents are the yardstick it should
be a few per cent of. Clocks: a switch is the end of a row that the engine reaches anyway plus the swap of 70 bits;
with 8x4 tiles of 128-line rows an engine switches about 34 times a frame (17 superblock rows, two tiles). The cost that matters is the busiest
engine's load of section 3.

**Chip clock.** The engine's slowest path is in `u_lr` (370 MHz), and the
path into `cdf_store`'s read address is among the engine's long ones (docs/entropy-floor.md). A tile bit on that address is a wire, not a mux
level, when the two sets are one memory twice as deep. To be
checked per module before any merge, as every change is.

## 7. Not known

- **The clocks of an 8-column frame on either design.** No run of an 8-column frame exists: the TE=8 what-ifs
  failed at the register map (section 5), and (b) is not built. Section 3 gives the engines' floor from symbol
  counts, section 4 the clocks a symbol costs on 4-column frames; reconstruction's own time on these streams is not
  measured. The four 8x4 excerpts have neither CDEF nor loop restoration (their census lines on the Pi, e.g.
  `LXb3EKWsInQ_33.ivf: ... tiles 8x4 sb128 | loop filter 234/604 | cdef allowed 0/604 ... | restoration 0/604`),
  which the 4-column clips have, so reconstruction should have less to do on them; not measured.
- **Pace inside a tile row.** Section 3 sums per tile row. An engine runs at most one superblock row ahead, so a
  pair that is balanced over the tile row can still be lopsided row by row; the census per superblock row exists
  (`rows_*.jsonl`) but counts records and coefficients, not symbols.
- **Sixteen frames a clip**, all from the start of an excerpt (one key frame each). The largest frames are those
  key frames.
- **The switch logic in gates**, and its effect on the engine's clock.
- **Either design after layout.** All clocks here are before layout; 51.75 Mbit more of macros is also more area to
  route around.
- **Whether TE=8 decodes correctly once the register map has room.** Nothing here shows it does.
- **Six of 31 sampled streams are 8 columns of 64x64 superblocks or other layouts**; one such clip is in the census
  (Im7PaprUhqE).
- **Fewer than four engines.** The measured work (1.9 engines' worth on the heaviest frame) says three, or two with
  nothing to spare, might carry today's clips. Not priced: every 4-column stream would then need pairing too, and
  taras-YGehldC-PA has 37 and 35 % of its symbols in two neighbouring columns.

## 8. Recommendation

Build (b), pairs chosen by the host from the tile sizes.

- It is the cheap one by an order: about 1.5 to 4.8 Mbit and a control change, against +1.94 M NAND2 equivalents and +51.75 Mbit.
- It asks nothing of reconstruction's turn-taking, the frame memory, the filters or the card's size: four queues
  stay four.
- Measured, the engines have the room: the four do 1.9 engines' worth on the heaviest frame we have, and with the
  pairs chosen by size the busiest engine's share on the 8-column clips (27 to 36 %) is what it is today on the
  4-column clips (31 to 40 %).
- Where it loses to eight engines: a frame as dense as 4thTTlsnjFo frame 1 (1.63 clocks a symbol on the card) cut
  into eight even columns would be bound by an engine pair before it is bound by reconstruction, by the ratio of the
  two floors of section 3 at most (26.6 against 15.7 % on the densest key frame seen). Those are single frames at
  scene starts; the clock the clips need with a few pictures of head start is set by runs of ordinary frames, where
  the card gives an engine 13 clocks a symbol and more and it uses 3 to 6.
- The first step is a measurement, not the build: the engine's control with the tile bit in simulation on
  `tile_syntax` alone (`tb/test_tile_syntax.py` compares every block record and transform block with the model), two tiles of one 8-column tile
  row through one engine, clocks against the same two tiles one after the other.

If eight engines were wanted after all, the frame-addressed memories should first become one set per picture
instead of one per engine: that is where 10.9 of an engine's 12.9 Mbit are.

## 9. Where the evidence is

- atium `~/k179/`: `streams/` (five excerpts from the Pi's `~/projects/openav1-4k60/candidates-2026-12-01/`),
  `census/` (`ent_*.csv`, `rows_*.jsonl`, `report.txt`, `pairing.txt`, `rows_report.txt`, `card_vs_symbols.txt`), the
  scripts beside them (`census.sh`, `rows.sh`, `census_report.py`, `pairing.py`, `rows_report.py`, `engine_frame.py`,
  `mems_engine.py`, `card_vs_symbols.py`, `te8.sh`, `chip_te8.sh`).
- atium `~/openav1-wt-k179/logs/`: `whatif-k179-f0/f1/f2.log` with `-syntax.csv`, `-recon.csv`, `-perf.csv`;
  `whatif-k179-te8-*.log` (failed, kept for the failure).
- Chip figures: `~/chip/decoder-nangate45-13cd8b1` (four engines), `~/chip/decoder-nangate45-baeee60-te8` (eight).
