---
license: other
license_name: lfm1.0
license_link: LICENSE
language:
- en
base_model: LiquidAI/LFM3-Audio-2B
pipeline_tag: text-to-speech
tags:
- coreml
- apple-neural-engine
- text-to-speech
---

# Rosewater

A text-to-speech build for the Apple Neural Engine that speaks four sentences
at once. It is made for [ArcVoice](https://github.com/Suolaraketti/arcvoice),
an app that reads books aloud, and keeps working with the phone locked.

**This is a modified version of
[LFM3-Audio-2B](https://huggingface.co/LiquidAI/LFM3-Audio-2B) by Liquid AI.**
We did not train it. It is not made or endorsed by Liquid AI.

## What was changed

| Files | Source | Change |
|---|---|---|
| `lanes/first`, `lanes/second` | Language model of LFM3-Audio-2B | **Modified:** rebuilt to run four sentences per step, split in two, weights reduced to 4 bits |
| `lanes/depth-in`, `lanes/depth-pass` | Depth decoder of LFM3-Audio-2B | **Modified:** rebuilt for four sentences per step, weights reduced to 8 bits |
| `coreml/CodecDecoder-fp16`, `assets/` | [FluidInference/lfm3-audio-2b-coreml](https://huggingface.co/FluidInference/lfm3-audio-2b-coreml), itself a conversion of LFM3-Audio-2B | Copied unchanged |

The scripts that made it are in
[`tools/lfm3-ane`](https://github.com/Suolaraketti/arcvoice/tree/lfm3-neural-engine/tools/lfm3-ane).

## Measured

| | iPhone 16 Plus, iOS 26.7 | M3 Mac, 8 GB |
|---|---|---|
| Speed | 7 to 8x real time, locked, at reading pace | 7.8x |
| App memory | about 280 MB | about 330 MB |

- On 40 sentences a speech recogniser marked 12 of 723 words wrong, against 14
  for an 8-bit version. It does not judge how natural the voice sounds.
- The first load after installing the app takes about a minute.
- Not tested: iOS 27, phones with 6 GB of memory, battery use.
- Speech starts to garble after about 18 seconds, so split long sentences.

## License

[LFM Open License v1.0](LICENSE), the same as the original. Commercial use is
not licensed for companies with 10 million US dollars or more in annual revenue.
