# bin/: launchers of the build machine

These start the long jobs of the project on the machine that runs them (atium: the simulations, Vivado, the Alveo
U200 card). They are written for that machine: its home directory layout (`~/openav1-synth`, `~/measure1080`, `~/logs`),
the job runner `ramq`, and the ticket board the hooks report to (`vk`, which never fails a build). `env.sh` puts this
directory on the PATH; the login profile of the machine adds the main checkout's copy.

| script | what it does |
|---|---|
| `batch.sh status \| add <ref>... \| nightly [CHG-n,..] \| stop-nightly "<why>" \| images <tag> [CHG-n,..] [--mhz N] \| land` | the batch workflow on the integration branch `next` (below): put changes on next, one nightly and one image for the batch, main moves when the nightly passed |
| `nightly_run.sh <worktree> <tag> [VAR=value ...]` | one run of `tools/nightly.sh` with its ticket (every nightly goes through this) |
| `nightly_main.sh` | the cron nightly on `origin/main` |
| `gate.sh` | the gate rung: the whole decoder's netlist under Verilator against five recorded shards |
| `gate_record.sh <worktree> <gate dir> <build tag> <shard> <in> <out> [VAR=value ...]` | one recorded shard of the gate rung (gate.sh runs the five side by side through `ramq`) |
| `blk_gate.sh <block> <test env...>` | netlist replay of one block |
| `ooc_synth.sh <top> <tag> <worktree>` | out-of-context synthesis of one module for the U200 part |
| `image.sh <worktree> <tag> [--card u200\|u250] [--design decoder\|memtest] [--size 1080p\|4k] [--te N] [--mhz N] [--ring N] [--strategy NAME]` | one image `<card>-<tag>-<commit>` (default the U200's decoder), through `ramq`, with its ticket and its line in `~/logs/u200-builds.log`, the one build log of every card |
| `after_build.sh <name> <sha> <tag>...` | waits for images, then measures each on the card |
| `card_measure.sh <bitstream> <tag> [4K clip id ...]` | programs an image into the card its name says (`u250-...`: the U250), decodes the two 1080p clips checked and unchecked with the host software of the image's own commit, and for a 4K image the 4K clips through `clips4k.sh`; a bit-exact, timing-clean image stays on the card, otherwise the previous one is put back |
| `clips4k.sh [--card u200\|u250] [--host <dir>] [clip id ...]` | the 4K clips through the image on the card: unchecked fps twice, per-frame counters by frame size class (`tools/host/perf_classes.py`), checked against dav1d; the 4K scoreboard, headline `4thTTlsnjFo` |
| `idle_measure.sh <bitfile> <tag> [4K clip id ...]` | the same on an idle host (other jobs paused meanwhile); refuses while the card is in use; `--list` shows what it would pause |
| `card_arrival.sh <card> [jtag\|load-memtest\|pcie\|board\|ddr4\|decoder\|soak\|watch ...]` | is a card that was just put in sound: JTAG identity and FPGA monitor, the test image (`--design memtest`), PCIe link, board health, all four DDR4 banks, the decoder bit-exact, a two-hour soak; log `~/logs/arrival-<card>-<date>.txt` (`docs/u250-arrival.md`) |
| `dec.sh <stream>` | a stream through the card with every picture on the panel |
| `wt_setup.sh <dir> <ref>` | a worktree with everything the suites need that is not in git |
| `vk ...` | the ticket hook the scripts above call |

## The batch workflow (WF-37, since 2026-11-30)

A change costs a nightly (about 2.7 h) and an image (about 3 h). Paying that per change held the card for most of
a day, so changes are batched:

1. A change is written on its own branch and gets its fast checks there: `tools/check_decl_order.py`, the unit suites
   of what it touches, out-of-context synthesis of each changed module with the utilisation read, the memory twin for
   anything on the memory path. It has its own ticket on the Changes board.
2. `batch.sh add <branch>` puts it on `next` (worktree `~/openav1-wt-next`). More changes join while the batch is open.
3. `batch.sh nightly CHG-a,CHG-b` runs the one nightly of the batch; `batch.sh images <tag> CHG-a,CHG-b` builds the
   one image (90 MHz, the standing image's options; `--mhz 80` for a commit whose 90 MHz image did not meet: the
   card's clock does not change clocks per frame, WF-50). The image is not held for the nightly. A batch
   that grows after its nightly started: `batch.sh stop-nightly "<why>"`, `add`, `nightly` again.
4. `batch.sh land` moves main to next when the nightly of next's commit reads `DONE rc=0` without a FAIL line. An
   image that meets timing and decodes every clip bit-exact becomes the standing image (`bin/card_measure.sh`,
   `bin/idle_measure.sh`); that is judged from the card, not by this script.

There are no per-change nightlies. `batch.sh status` says what is on next and how its nightly and images stand.
