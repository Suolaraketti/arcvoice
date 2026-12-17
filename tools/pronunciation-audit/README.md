# Pronunciation audit

Finds the words a Phonon voice (Juniper by default) says wrong, by rendering
sentences exactly as the app does and listening back with Whisper.

1. **Render** through the engine's own path: `speech_text::prepare`, the
   respelling table, then Phonon with the app's seed for the sentence and its
   temperature (`desktop/crates/core/examples/phonon_audit.rs`, which calls
   `Phonon::synthesize_take`; the app calls the same code with
   `Take::default()`).
2. **Transcribe** with `whisper-large-v3-turbo` (mlx-whisper, on the Mac's
   GPU). Sentences are joined with a second of silence into 27-second
   windows and every word is given back to its sentence by its time stamp,
   about four times faster than one call per sentence.
3. **Line up** transcript and text after Whisper's own English normaliser
   (numbers to digits, British to American spelling, contractions and
   titles expanded, hyphens and accents dropped). Then what is only Whisper's
   way of writing a word is forgiven: compounds split or joined ("every
   one"/"everyone"), homophones and spellings of the same sound (compared
   through the engine's own pronunciations: CMU dictionary, then its neural
   model, so "Bennet"/"Bennett" or "there"/"their" are not errors),
   interjections ("hmm", "pfft") and number formats. What is left is a
   *real mismatch*: a word substituted, dropped or added. Near-homophones
   (at most a fifth of the sounds differ, e.g. "round"/"around") are listed
   but not counted.
4. **Separate vocabulary from sampling**: every flagged sentence is rendered
   again with five other seeds. Wrong in all six takes means the model does
   not know the word; wrong only sometimes is a sampling slip.
5. **Check Whisper**: the flagged sentences are also rendered with Kokoro
   (af_heart), whose pronunciations come from a dictionary. If Kokoro's take
   is heard the same wrong way, the mismatch is Whisper's habit (or the
   text's), not Phonon's.

Whisper is not a perfect ear. It forgives a slightly wrong vowel or stress
when the sentence makes the word obvious, and it sometimes "hears" a common
word where a rare one was said correctly. So this finds dropped, swapped and
badly garbled words well, and wrong stress poorly. Treat the list as
suspects to listen to; every one has a clip.

## Running it

Everything large lives in `.cache/` (ignored by git): a private Python, links
to the models already in the Hugging Face cache, the Kokoro files, rendered
audio, results and clips. Results quote sentences, including from ARCs in
`tools/book-checks/private/`, so they must stay in `.cache/`.

First build the engine side (from `desktop/`, with the macOS settings in the
top-level README):

```sh
cargo build --release -p arcvoice-core --example phonon_audit
```

Then, from this folder:

```sh
./run.sh corpus             # sample sentences: books, texts/romantasy.txt, private ARCs
./run.sh audit              # render, transcribe, align at the app's settings
./run.sh seeds              # five more seeds for every flagged sentence
./run.sh control            # the flagged sentences in Kokoro
./run.sh report             # .cache/results/app-report.md and clips
./run.sh sweep --utmos      # temperature sweep: errors, pitch movement, naturalness
./run.sh respell chaos --try chaos=kay-oss   # test respellings for a word
./run.sh clean              # delete rendered audio, keep results and clips
```

`run.sh` runs at low priority with at most three threads, so the Mac stays
usable while it works.

Setting up `.cache` from scratch (about 3 GB: Python with torch and MLX
1.3 GB, uv's download cache 1.2 GB which `uv cache clean` removes, Kokoro
350 MB, the UTMOS checkpoint 400 MB):

```sh
mkdir -p .cache/bin && curl -L https://github.com/astral-sh/uv/releases/latest/download/uv-aarch64-apple-darwin.tar.gz | tar xz -C .cache/bin --strip-components 1
UV_CACHE_DIR=.cache/uv-cache UV_PYTHON_INSTALL_DIR=.cache/python .cache/bin/uv venv --python 3.12 .cache/venv
VIRTUAL_ENV=.cache/venv UV_CACHE_DIR=.cache/uv-cache .cache/bin/uv pip install mlx-whisper numpy soundfile scipy \
    praat-parselmouth whisper-normalizer torchaudio "git+https://github.com/tarepan/SpeechMOS@v1.2.0"
```

`.cache/models/phonon` links `config.json`, `tokenizer.json`,
`model.q8.gguf` and `voices/<id>.safetensors` from
`~/.cache/huggingface/hub/models--gradium--phonon-31m-en` and
`models--gradium--phonon-voices` (the revisions pinned in `models.rs`).
`.cache/models` also holds `kokoro-v1.0.onnx` and `voices-v1.0.bin` from the
URLs in `models.rs`.

## Results so far (December 2026, partial)

The run was stopped early: Whisper on the GPU plus Xcode and the Simulator
exhausted the 8 GB Mac's memory. What finished:

- **Audit:** 2,422 sentences (1,260 from seven public-domain books, 362 of
  `texts/romantasy.txt`, 800 from a private ARC), 34,257 words, Juniper at
  the app's settings. 149 real mismatches in 134 sentences: **0.58% of
  words, 5.5% of sentences**. Another 61 near-homophones were listed but not
  counted.
- **Six takes each** (the app's seed plus five others) for the 134 flagged
  sentences, and a Kokoro control. Of the 149 mismatches:
  - 44 were wrong in all six takes.
  - 32 were wrong in most takes.
  - 31 were wrong in only some takes (sampling).
  - 42 were heard the same way in Kokoro's take, so they are Whisper's
    habit or the text's (dialect such as "cap'n", "s'pose", "argyment";
    invented names; "hurt"/"heard"; "-ed" endings).

  The consistent group is mostly names and dialect. The ordinary words in it
  are colonel, laugh, corps, rapport, ennui, bough, lichen, heave, ached,
  scepticism, none, clove, reins, calloused, dismally, genially, squarer and
  crimsoned. The heteronyms in it are wind (verb) and bass (fish).
- **A trigger:** "Mrs." is followed by an extra syllable ("Mrs. Tz. Bennett",
  "Mrs. Simley. Reed") in 6 of 17 sentences (35%, against 5.5% overall), in
  five or six of the six takes. "Mr." made Phonon repeat earlier words twice
  ("Mister of Mist. Tostoff"). This text-normalisation fix looks promising
  but is not tested. In the incomplete test, "Mrs" without the full stop
  scored 6/6 and plain "Mrs." also scored 6/6 in new sentences, so the
  trigger depends on context.
- **Words the brief worried about that were fine:** chaos, epitome, subtle,
  façade, hyperbole, segue, visceral, sigil, sovereign, wraith, cavalry,
  draught and lieutenant were heard correctly. Of those, only awry slipped,
  in 2 of 6 takes.
- **Respellings:** see `.cache/results/respell-batch1-partial.json`
  (505 of 1,278 takes transcribed). In new sentences most original words
  were heard correctly, so the errors depend on context. Small gains only:
  heev 9/9 against 6/9, in-de-fatigable 9/9 against 6/9, aked 9/9 against
  7/9. That is not enough to ship.
- **Respellings, finished later the same day** (all 1,272 takes, 18 per
  spelling: 3 sentences, 6 seeds; `.cache/results/respell-batch1-final.log`).
  Only one clear win: in-de-fatigable 18/18 against indefatigable 9/18, now
  the table's single entry. Too close to tell from chance: lyken 17 against
  lichen 13, heev 17 against heave 13, stoo-dee-us 16 against studious 11,
  aked 17 against ached 15. No gain or worse: colonel, corps, laugh, reins,
  none, melee, quirked and "Mrs." were said right as written (16 to 18 of
  18), and ennui, bough and genially were poor however they were spelled.
  "calloused" scored 0/18 in every spelling, which points at the scoring
  (Whisper writes "callused"), not the voice. The conclusion is that most
  errors come from the sentence and the take, not the word, so the
  re-render check below should help more than a longer table.

- **Two words heard wrong in her books** (reported after the audit): "icily"
  said like "Sicily" without the S, and "Roger that!" said "row-ger".
  Whisper writes the right word for both, so `spot.py` renders them and
  prints what a phoneme recogniser hears (`texts/spot-icily-roger.json`, 3
  sentences, 6 seeds, results in `.cache/results/spot-spot-icily-roger.json`).
  icily was wrong in 18 of 18 takes and eye-sily right in 18 of 18. "Roger
  that" was wrong in 12 of 12 (hard or flapped g), yet "Roger opened the
  door" was right in 6 of 6; Rodger was right in 18 of 18. Both are in the
  table. This is the quick way to check a word someone reports.

**Not done:** the heteronym check (`./run.sh heteronyms`, needs the
wav2vec2 phoneme model already in `.cache/hf`), the temperature sweep, and
respelling verification on the sentences that originally failed. Whisper
cannot tell "read" (reed) from "read" (red), or lead, tear, wound, live,
close, bow or minute. Only the phoneme check can audit those.

### Resuming safely

One heavy process at a time, in small batches, when nobody needs the Mac:

- `run.sh` already uses `nice` and three threads. MLX's buffer cache is
  capped at 64 MB.
- Whisper large-v3-turbo still needs about 2 GB of GPU memory. Quit the
  Simulator first, or use a smaller Whisper.
- Every stage caches its renders and transcripts. Re-running a command picks
  up where it stopped:
  `./run.sh respell --name batch1 --only-tried --try ...` with the same
  arguments as `.cache/respell-batch1.sh`, then `heteronyms`, then
  `sweep --size 150 --seeds 1 --render-only` followed by `sweep --size 150
  --seeds 1 --utmos`.

### An on-device check during the charger pre-render (design, not built)

The app prepares audio while charging. After each Phonon sentence it could
run a small ASR (Moonshine Tiny or Base through the ONNX Runtime the engine
already links, or Apple's SpeechAnalyzer). Then:

1. Align the result with the alignment and forgiveness rules here, ported to
   Rust. Homophones are judged by `pronounce::resolve`.
2. If a content word is dropped, swapped or added, re-render with seeds
   `seed_for(text) ^ k` for k = 1, 2.
3. Keep the take with the fewest mismatches, and record k in the prepared
   file's name, so live playback can use the same take.

From the six-take data, a sampling slip (31 + 32 of 149) has a good chance
of being clean on one of two retries. A consistent error does not, and
needs the respelling table. The audit does not yet measure how well a small
on-device ASR hears these words.
