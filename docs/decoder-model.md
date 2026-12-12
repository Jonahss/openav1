# 4K60 in AV1's own terms: the level and the decoder model (K60-181)

"4K at 60 pictures a second" is our phrase. The standard's phrase is **level 5.1**, and it comes with a definition
of what a decoder of that level must keep up with: the level limits of section A.3 and the decoder model of Annex E.
This document states both as read from the spec text (`third_party/spec/av1-spec.txt`, read 2026-12-12), runs the
model over the 4K clips we keep, and says how our figure is to be stated in those terms.

One command does all of it for a stream: `tools/decoder_model.py <stream.ivf>`.

## What the standard asks of a level 5.1 decoder

A.3, "Decoder Conformance": a level X.Y decoder "must be able to decode all bitstreams ... that conform to that
level" and "must be able to display output frames according to the display schedule if such is indicated by the
bitstream."

So the requirement has two halves: which streams count as level 5.1, and by when each picture is due.

### Which streams are level 5.1 (A.3's tables)

| limit | level 5.1 | a 3840x2160 stream at 60 pictures a second |
|---|---:|---:|
| MaxPicSize, luma samples | 8,912,896 | 8,294,400 |
| MaxHSize x MaxVSize | 8192 x 4352 | 3840 x 2160 |
| MaxDisplayRate, samples a second | 534,773,760 | 497,664,000 (93 %) |
| MaxDecodeRate, samples a second | 547,430,400 | 66 frames a second at most |
| MaxHeaderRate, frame headers a second | 300 | |
| bitrate, main / high tier | 40 / 160 Mbit/s | |
| smoothing buffer | 1 second at that bitrate | |
| smallest compression ratio, main / high tier | 8 / 4 | a frame of at most 1.94 MB / 3.89 MB |
| MaxTiles / MaxTileCols | 64 / 8 | |

Two of these matter to the design more than the picture size does:

- **Decode rate is above display rate.** Frames that are decoded but never shown (alternate reference frames)
  count against MaxDecodeRate. At 3840x2160 that allows 66 decoded frames a second for 60 shown: up to six hidden
  frames a second.
- **The largest legal frame is far heavier than any we have measured.** The compression-ratio rule caps a
  main-tier frame at about 1.94 MB (8,294,400 x 15 / 8 bytes, divided by 8). The largest temporal unit in
  4thTTlsnjFo, our heaviest clip, is 720,142 bytes.

### By when each picture is due (Annex E)

The decoder model is a reference decoder with a fixed speed and a fixed number of frame buffers. A stream conforms
to a level if that reference decoder shows every picture on time. Its parts:

- **Speed.** Every decoded frame takes `lumaSamples / MaxDecodeRate` seconds, whatever is in it (E.4.6). For a
  key or intra-only frame lumaSamples is the frame's own size; for every other frame it is the sequence's maximum
  frame size. At level 5.1 and 3840x2160 that is **15.152 ms a frame, 1/66 s**. A frame shown again
  (show_existing_frame) takes no time.
- **Buffers.** A pool of 10 frame buffers (BUFFER_POOL_MAX_SIZE). Eight slots can hold references; a buffer is free
  when no reference slot points to it and its picture has been shown.
- **Order of work** (resource availability mode, E.3.1, the mode for streams that carry no buffer_removal_time).
  The decoder starts the next frame as soon as the previous one is done and a buffer is free. If none is free it
  stands still until the next picture is shown.
- **Start of display.** The first picture is shown once `initial_display_delay_minus_1 + 1` decoded frames are in
  the pool; that moment is InitialPresentationDelay. After it, pictures follow at the frame rate. "If not
  signaled then initial_display_delay_minus_1 = BUFFER_POOL_MAX_SIZE - 1", that is 10 frames.
- **The test** (E.6): every frame is fully decoded at or before its presentation time, and a free buffer is always
  there when one is needed.

So the standard does not ask for every frame inside 1/60 s. It asks for a decoder at least as good as one that
needs 1/66 s for every frame, has ten buffers, and is allowed a head start before the first picture.

## What that means for our decoder

Our decoder's time for a frame depends on what is in the frame. The model's does not. There are two ways to be
"at least as good":

1. **Every frame inside the model's 15.152 ms.** Then we are never behind the model and need nothing beyond its
   ten buffers and its start-up delay. In clocks: a frame may take **15,152 clocks for each MHz** of chip clock
   (4.55 M clocks at 300 MHz). This is the strict reading, and it must hold for the heaviest legal frame, not the
   heaviest we happen to have.
2. **Slower on some frames, faster on others, with the difference absorbed.** We keep the model's display schedule
   and run flat out. Heavy frames make us fall behind; light ones let us catch up, if there are spare buffers to
   decode into while the display is still showing earlier pictures. This costs frame buffers beyond ten, or
   display delay beyond the model's, or both. It can only be shown for streams we measure, never for all level 5.1
   streams.

`tools/chip_buffer.py`'s "k pictures of head start" is the second way with a simpler schedule (hidden frames spread
evenly, no buffer count). Two things change now that the model is written down:

- **The head start is the standard's, not ours.** With no delay signalled, the model shows the first 4K60 picture
  136.4 ms after decoding starts, 8.18 picture intervals (table below). The k = 4 we have been using is half of
  what the standard already allows a decoder before the first picture.
- **The buffer count is part of the claim.** Running ahead needs somewhere to put the frames. The figure has to
  name the pool size.

The figure to state, per clip and then per process:

> sustains this level 5.1 stream with P frame buffers and e pictures of display delay beyond the model's, at F MHz

`tools/decoder_model.py <stream> --clocks <recon.csv> --mhz F` prints it: the same process as the model with frame
i taking clocks_i / F, the model's schedule, P buffers, and the smallest clock with no late picture for each P and
e. The clocks are the card's per-frame counters, the ones `chip_buffer.py` reads.

**Not yet run on the card's counters**: they are on atium and were not reachable when this was written. The tool's
path was tested with made-up counters only (every frame at the model's pace; a heavy start with a light tail).
K60-181 stays open until the two ledger clips have their rows here.

## What real 4K streams signal (measured, nine YouTube clips, 240 pictures each)

`tools/decoder_model.py` on each file in the Pi's `~/projects/openav1-4k60/`, 2026-12-12:

| clip | level signalled | pictures a second | decoded frames | decode rate, share of the level's | Mbit/s, clip / busiest second | largest temporal unit, bytes | model's smallest slack |
|---|---|---:|---:|---:|---:|---:|---:|
| 4thTTlsnjFo | 5.1 | 60 | 256 | 97.0 % | 28.2 / 36.9 | 720,142 | 53.0 ms |
| a-KVphGrfgQ | 5.1 | 60 | 255 | 96.6 % | 4.1 / 9.4 | 183,771 | 53.0 ms |
| G6aI1-vYHxM | 5.1 | 60 | 248 | 93.9 % | 1.6 / 3.6 | 195,225 | 18.2 ms |
| njX2bu-_Vw4 | 5.1 | 59.94 | 255 | 96.5 % | 6.8 / 13.5 | 222,914 | 41.0 ms |
| rOz2DrOcTpI | 5.1 | 60 | 255 | 96.6 % | 12.4 / 25.3 | 558,598 | 36.4 ms |
| SwSsKM61Bi4 | 5.1 | 60 | 251 | 95.1 % | 6.9 / 10.1 | 339,000 | 3.0 ms |
| UEQSkaqrMZA | 5.1 | 60 | 257 | 97.3 % | 3.9 / 5.2 | 139,157 | 53.0 ms |
| SYyvx6GE2UI | 5.0 | 30 | 240 | 90.9 % | 6.8 / 14.3 | 547,419 | 136.4 ms |
| UV0mhY2Dxr0 | 5.0 | 30 | 249 | 94.3 % | 9.3 / 15.6 | 530,539 | 81.8 ms |

Read from these:

- **Every clip is main tier, profile 0, and signals nothing about timing**: no timing_info, no decoder model
  information, no initial display delay. The frame rate here is from the IVF time stamps. The model therefore runs
  with the standard's defaults: 10 frames of initial delay, resource availability mode.
- **All nine conform when run through the model**: no late picture, never out of buffers. The first picture is
  shown 136.4 ms after decoding starts at level 5.1 (272.7 ms at level 5.0), which is nine frames at the model's
  pace, 8.18 picture intervals.
- **The encoder uses the level's decode rate almost fully.** The 60-picture clips decode 248 to 257 frames for 240
  pictures: 94 to 97 % of MaxDecodeRate. Hidden frames are not an edge case. `chip_buffer.py` already counts them
  (256 coded / 240 shown).
- **The model uses all ten buffers on every clip** and stands still waiting for one for 136 to 261 ms of the four
  seconds. SwSsKM61Bi4 comes within 3.0 ms of a late picture: this encoder leaves the model no slack to give away.
- **Bitrate is the one limit with room**: 1.6 to 28.2 Mbit/s against 40. 4thTT's busiest second is 36.9 Mbit.
- **No temporal unit is above 0.72 MB**, against a legal frame of 1.95 to 2.02 MB at level 5.1 for these clips'
  rates. The heaviest legal main-tier frame is about 2.7 times the heaviest measured.

taras-YGehldC-PA, the ledger's second clip, is not among the files on the Pi; its row is owed with the counters.

## Where the spec's pseudo-code cannot run as written

E.5.2's `decode_process` has two places that do not work literally, and the tool follows libaom's reading of them
(`av1/encoder/level.c`, `decoder_model_process_frame`, main as served by aomedia.googlesource.com on 2026-12-12; read
through a transcription of the base64 download, not compared byte for byte):

- A shown frame is counted for the display (PlayerRefCount) only "if InitialPresentationDelay != 0". Read
  literally, frames shown before the delay is known are never held, and with the default delay of 10 the pool can
  never reach 10 from references alone (eight slots), so display would never start. libaom holds every shown frame
  from the moment it is decoded and gives the earlier ones their presentation times when the delay becomes known.
- The count that starts the display: the spec compares the frames in the pool with
  `initial_display_delay_minus_1 + 1` after the current frame's references are updated; libaom compares with
  `initial_display_delay - 1` at that point, before the current frame is held for display.

libaom implements resource availability mode only, and so does the tool. No clip we hold uses the other mode.

## Not covered

- **The smoothing buffer** (E.4.1 to E.4.3, E.6.3, E.6.4): bits arriving at the level's bitrate into a one-second
  buffer. The tool reports bitrate over the clip and in the busiest second by time stamp, per temporal unit, not
  the per-frame arrival times. It bounds how fast bytes can reach a decoder; it does not bound our clocks.
- **Scalability and operating points.** Operating point 0 only.
- **Large-scale tile decoding** (the 180 tile lists a second of A.3).
- **Levels above 5.1.** A.3 adds a rule there (largest tile x frame headers a second at most 588,251,136) so that
  a decoder can work in parallel; it "has no effect on levels 5.1 and below".
