# LFM3-Audio on the Neural Engine

Tools for checking the voice in `apple/ArcVoice/Services/NeuralVoice.swift`
on a Mac. Everything large goes in the ignored `.cache` folder.

## How ours differs

The version we started from (FluidInference's, 8 bits) spoke at 1.8x real
time on an M3 and was 2.4 GB. Nearly all its time went on fetching weights
from memory. Ours:

- **Lanes.** One fetch of the weights serves four sentences at once. Four
  lanes take 16% longer than one. A book reader always knows what comes next,
  so the spare lanes are never idle.
- **4 bits instead of 8**, chosen by `shrink.py`, for the language model.
  The depth decoder has 8 bits.

| | Before | Now |
|---|---|---|
| Speed on an M3, 40 book sentences | about 1.8x | 7.8x |
| Language model | 1.5 GB | 0.74 GB |
| Download | 2.4 GB | 1.6 GB |
| Words marked wrong, 40 unseen sentences | 14 of 723 | 12 of 723 |

Most of those words are the recogniser's spelling (Bennett, gray). On an
iPhone 16 Plus (iOS 26.7) it runs at 7 to 8x with the phone locked, in about
280 MB of app memory. The first load after an install takes about a minute.

## What the Neural Engine wants (found by trial, macOS 27.0)

- A memory (`state`) that is written must also be used later in the same
  step. Otherwise the model does not load: error -14.
- One block of memory of 1.5 MB or more gives the same error; 1.1 MB is fine.
- Twelve small matrix products are slower than one convolution in 12 groups.
- A 1x1 convolution over the lanes, not a batch, is what makes lanes cheap.

## Files

- `build.sh`: everything below in order, into `.cache/app`.
- `record.swift`: writes down what the model reads while it speaks, for tuning.
- `shrink.py`, `round.c`: choose the 4-bit weights and measure the drift.
- `convert.py`: builds the models.
- `download.py`: the model's speech parts, 2.4 GB.
- `probe.swift`: where a Core ML model runs, and how long one call takes.
- `speak.swift`: speaks sentences and times every stage (`gpu_commits` below). Built together with
  `NeuralVoice.swift`; it expects a `gpu_commits` function that counts
  graphics jobs.
- `transcribe.c`, `compare.py`, `sentences.txt`: write down what each version
  says and count the wrong words.

All versions of LFM3-Audio start to garble after about 18 seconds of speech
(13 to 21 of 239 words wrong on three very long sentences, against 2 when cut
into parts), so the app reads long sentences in parts.

The numbers above are from 2026-12-21 on an M3 with 8 GB. The first load on a
device takes 15 to 30 seconds, later ones about 1.

## Keep kernels small

Apple's converter splits kernels that are too large for it, and that step
(`ZinMirKernelSizeSplitterEngine`) can crash with a null pointer. The voice then
does not start, starts over, or runs slowly. The depth decoder's 8-bit layers
set it off: 3 of 3 fresh conversions on an iPhone 16 Plus. `--piece 4` cuts them
first, and 30 of 30 were clean. The 4-bit language layers convert without it.
iOS keeps finished conversions, so a test must change a weight each time:
`-convertTest` in the debug app does (`VoiceTest.swift`). After a crash the
converter on a Mac can hang for minutes, and results until then mean nothing.
