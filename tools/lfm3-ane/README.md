# LFM3-Audio on the Neural Engine

Tools for checking the voice in `apple/ArcVoice/Services/NeuralVoice.swift`
on a Mac. Everything large goes in the ignored `.cache` folder.

- `download.py`: the model's speech parts, 2.4 GB.
- `probe.swift`: where a Core ML model runs, and how long one call takes.
- `speak.swift`: speaks sentences and times every stage. Built together with
  `NeuralVoice.swift`; it expects a `gpu_commits` function that counts
  graphics jobs.
- `transcribe.c`, `compare.py`, `sentences.txt`: write down what each version
  says and count the wrong words.

Measured 2026-12-21 on an M3 with 8 GB. Per 80 ms of speech: language model
26 ms, depth decoder 9 ms, codec under 1 ms. Every operation of the language
model, the depth passes and the codec is planned for the Neural Engine; one
small projection (`depth_in`) runs on the processor. Twelve sentences, 157
words: one difference each for this and the graphics version, both "7" for
"seven". The first load on a device takes about 25 seconds, later ones 1.
