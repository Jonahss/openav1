# Reconstruction: prediction and residual side by side (K60-206)

Status 2026-12-18: built and on main as a9ccca1 (the same-block part: sections "The change" items 2 to 4, with the
residual FSM started at R_SETUP; an inter block's residual under its prediction wait is not built, K60-94). Measured:
FoodMarket2-aom-hi-sb64 frame 0 in simulation 14,381,375 -> 9,897,445 block-FSM clocks (0.688), pictures identical;
on the card (image u200-bfa90-a9ccca1) the six 4K clips and 197 of 197 accepted AV1-17 streams identical to dav1d,
the test set's worst need at k = 4 331 -> 294 MHz, the two YouTube clips 184 -> 175 and 197 -> 181. On the chip
recon_top needs 2.585 ns before and after, 20 more flip-flops. The sections below are the note as written before
the build.

## Why

The AOM test set (AV1-17) encoded with libaom at about 40 Mbit/s needs 331 MHz with four pictures of head start
(FoodMarket2, 130 frames, image `u200-bec90-baeee60`); the whole decoder reaches 370 MHz before layout. On the
measured counters of 48 streams, removing the prediction wait entirely leaves the worst need at 309 MHz; halving the
reconstruction stage's work leaves 265; both halved 181 (atium `~/ctc/grid-130.txt`).

The heaviest frame, FoodMarket2-aom-hi-sb64 frame 0 (a key frame, 14,680,440 clocks on the card, 105,336 transform
blocks, 12,441,600 samples), simulated with the card's configuration, has every work state of the block FSM equal
to the card's counter (`logs/whatif-ctc-key0.log`). The tile engines are done at 6,432,278 clocks; the rest is the
reconstruction stage working through the stores.

| path | states | clocks | share of the frame |
|---|---|---:|---:|
| prediction | R_EDGE, R_IP_W, R_CFL_L, R_CFL_W | 7,114,096 | 48.5 % |
| residual | R_RESID, R_DQ.., R_ITX_START, R_ITX_W | 5,166,125 | 35.2 % |
| add | R_ADD.. | 1,376,248 | 9.4 % |

## What is serial today

`rtl/recon_top.sv`, one FSM `rs` per transform block: R_SETUP, then R_EDGE -> R_IP_W (-> R_CFL_L -> R_CFL_W) for an
intra block or R_PAL for a palette block, then R_RESID -> R_DQ -> R_DQ_LAST -> R_DQ_LAST2 -> R_ITX_START -> R_ITX_W,
then R_ADD.., R_FIN, R_MIW. An inter or block-copy block goes from R_SETUP to R_RESID, and is only taken
(`tx_take`) once its prediction is in the picture (`!mc_v_active && out_drained && !lb_v_active`), so its
dequantisation and transform start after the prediction wait, not during it.

Nothing in the residual path reads the picture or the prediction: the dequantiser pops the block's non-zero
coefficients from the store (`cq_pop`, in block order), writes them into the transform's own array
(`itx_we / itx_addr / itx_data`), and `itx2d` runs on that array. The two paths meet in R_ADD, which reads the
prediction from the frame memory a run of 16 at a time and writes the sum back.

## The change

A second, small FSM for the residual path of the transform block at the head of the event queue:

1. It starts when the block's event is known (R_SETUP for an intra block; for an inter block as soon as the event
   is at the head, before `tx_take`), clears the array, pops and dequantises, starts `itx2d`, and holds "residual
   ready" until the add has read it.
2. The block FSM keeps R_SETUP, the prediction states, R_ADD, R_FIN, R_MIW. After the prediction it waits for
   "residual ready" in place of R_RESID .. R_ITX_W.
3. What the two FSMs share today and must stop sharing: the position registers `ci / cj`, `p_valid / pci / pcj / pq`
   (the dequantiser's write position and the add's read position), `dq_n`, `sd_valid`. The residual FSM gets its
   own. The frame memory ports, the edge store, the predictor and CfL are not touched by the residual path.
4. The counters keep their indices; the residual FSM's states are counted apart so that a frame's clocks still
   partition (`tools/host/perf_budget.py`).

A later step, not this one: let the residual path run ahead by more than one block (a second transform array, or a
small store of finished residuals). The bound for that is the smaller of the two paths' sums.

## What it is worth, measured

Per block, the saving is the smaller of the block's two paths (atium `~/ctc/overlap.py`: the block census of
`tools/tx_census.py blocks` with the cost rules of `tools/recon_whatif.py`, base `ip/built_edge.json` +
`itx/f1_rtl_itx2d_unroll.json`, which equal the card on every state but R_DQ and R_ITX_W; R_DQ scaled to the card):

| frame | card clocks | per-block min, summed | share | min of the sums (run-ahead bound) |
|---|---:|---:|---:|---:|
| FoodMarket2-aom-hi-sb64 0 (key) | 14,680,440 | 4,685,383 | 31.9 % | 35.6 % |
| FoodMarket2-aom-hi-sb64 1 (inter type, mostly intra blocks) | 13,297,787 | 3,841,738 | 28.9 % | 30.7 % |

Not measured: the inter blocks' residual hidden under the prediction wait (item 1, second half). The counters say
the wait is there (39 to 64 % of the clocks of the heaviest streams over 130 frames) but not block by block.

## Not known

- The gates: a second set of position registers and a small FSM; `itx2d` and the dequantiser are not duplicated.
  To be read from a chip synthesis of `recon_top` before the merge, as for every changed module.
- Whether the transform's output can be held while the prediction finishes without a change to `itx2d` (it answers
  the add's row reads a cycle later today; it keeps its array until `coef_clr`).
- The order of pops when a block has no coefficients, and inter-intra blocks (`ii_run`), which use the prediction
  states without a transform event.
- The effect on the YouTube clips (reconstruction work is 48 % / 63 % of their clocks on this image).

## Proof plan

Unit: `tb/runner.py dec_top` generated frames and the 4K window frames, pictures bit-exact, the state counters
against the model with a new rule. Whole frame: `bin/whatif_frame.sh --card FoodMarket2-aom-hi-sb64 0` before and
after. Then nightly, gate rung, an image, and the 48 + 149 test-set streams on the card again.
