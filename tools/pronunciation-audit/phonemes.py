"""A second ear: a phoneme recogniser, for what Whisper cannot hear.

Whisper writes "read" whether "reed" or "red" was said, so heteronyms are
invisible to it. wav2vec2-lv-60-espeak-cv-ft (Facebook, Apache-2.0) writes
phonemes instead. For each heteronym in texts/heteronyms.tsv, the word is
cut out of the take by Whisper's time stamps and recognised; the reading
whose phonemes are nearer wins. Kokoro's take of the same sentence (its
readings come from misaki, which resolves heteronyms by grammar) is
recognised too, as a check on the recogniser.

    ./run.sh heteronyms
"""

from __future__ import annotations

import json
import os
from collections import defaultdict

import numpy as np

import audit

MODEL = "facebook/wav2vec2-lv-60-espeak-cv-ft"
_MODEL = None


def _load():
    global _MODEL
    if _MODEL is None:
        os.environ.setdefault("HF_HOME", str(audit.CACHE / "hf"))
        import torch
        from transformers import Wav2Vec2FeatureExtractor, Wav2Vec2ForCTC
        torch.set_num_threads(3)
        extractor = Wav2Vec2FeatureExtractor.from_pretrained(MODEL)
        model = Wav2Vec2ForCTC.from_pretrained(MODEL).eval()
        from huggingface_hub import hf_hub_download
        vocab = json.load(open(hf_hub_download(MODEL, "vocab.json")))
        _MODEL = (extractor, model, {v: k for k, v in vocab.items()})
    return _MODEL


def recognise(audio16: np.ndarray) -> list[str]:
    import torch
    extractor, model, ids = _load()
    inputs = extractor(audio16, sampling_rate=16_000, return_tensors="pt")
    with torch.no_grad():
        logits = model(inputs.input_values).logits[0]
    best = logits.argmax(-1).tolist()
    phones, last = [], None
    for i in best:
        if i != last:
            token = ids.get(i, "")
            if token and not token.startswith("<") and token not in ("|", " "):
                phones.append(token)
        last = i
    return phones


def distance(a: list[str], b: list[str]) -> int:
    prev = list(range(len(b) + 1))
    for i in range(1, len(a) + 1):
        cur = [i] + [0] * len(b)
        for j in range(1, len(b) + 1):
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] != b[j - 1]))
        prev = cur
    return prev[-1]


def word_span(words: list[dict], word: str) -> tuple[float, float] | None:
    target = audit.normalize(word)
    for w in words:
        if audit.normalize(w["word"]) == target:
            return w["start"], w["end"]
    return None


def judge(path: str, span: tuple[float, float], right: list[str], wrong: list[str], pad: float = 0.06):
    audio = audit.load_16k(path)
    a = max(0, int((span[0] - pad) * 16_000))
    b = min(len(audio), int((span[1] + pad) * 16_000))
    heard = recognise(audio[a:b])
    # The clip may hold a sound of a neighbouring word: compare against the
    # best-matching stretch of what was heard.
    def best(target):
        n = len(target)
        options = [heard[i:i + k] for k in range(max(1, n - 1), n + 2) for i in range(0, max(1, len(heard) - k + 1))]
        return min((distance(o, target) for o in options), default=n)
    d_right, d_wrong = best(right), best(wrong)
    verdict = "right" if d_right < d_wrong else "wrong" if d_wrong < d_right else "unclear"
    return verdict, " ".join(heard)


def load_table() -> list[dict]:
    rows = []
    for line in (audit.HERE / "texts" / "heteronyms.tsv").read_text().splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        word, right, wrong, sentence = line.split("\t")
        rows.append({"word": word, "right": right.split(), "wrong": wrong.split(), "sentence": sentence})
    return rows


def run(name: str = "heteronyms", seeds=(None, 101, 202, 303, 404, 505), plain: bool = False, kokoro: bool = True) -> dict:
    table = load_table()
    work = audit.WORK / name
    jobs, groups, meta = [], {}, []
    for k, row in enumerate(table):
        base = audit.engine_seed(row["sentence"])
        for seed in seeds:
            out = str(work / f"h{k:02d}-{seed or 'app'}.wav")
            job = {"key": out, "text": row["sentence"], "voice": "Juniper", "out": out, "seed": base if seed is None else seed}
            if plain:
                job["plain"] = True
            jobs.append(job)
            groups[out] = row["sentence"]
            meta.append((k, "phonon", seed))
    audit.render(jobs)
    kjobs = []
    if kokoro:
        for k, row in enumerate(table):
            out = str(work / f"h{k:02d}-kokoro.wav")
            kjobs.append({"key": out, "text": row["sentence"], "voice": "af_heart", "out": out})
            groups[out] = row["sentence"]
            meta.append((k, "kokoro", None))
        audit.render(kjobs, voice_engine="kokoro")
    alljobs = jobs + kjobs
    heard = audit.transcribe([j["out"] for j in alljobs], cache_file=work / "whisper.jsonl", groups=groups)
    results = defaultdict(lambda: {"phonon": [], "kokoro": [], "heard": []})
    for (k, engine, seed), job in zip(meta, alljobs):
        row = table[k]
        span = word_span(heard[job["out"]]["words"], row["word"])
        if span is None:
            verdict, phones = "not found", ""
        else:
            verdict, phones = judge(job["out"], span, row["right"], row["wrong"])
        results[k][engine].append(verdict)
        if engine == "phonon":
            results[k]["heard"].append(phones)
    out = []
    for k, row in enumerate(table):
        r = results[k]
        out.append({"word": row["word"], "right": " ".join(row["right"]), "wrong": " ".join(row["wrong"]),
                    "sentence": row["sentence"], **r})
    (audit.RESULTS / f"{name}.json").write_text(json.dumps(out, indent=1, ensure_ascii=False))
    for o in out:
        p = o["phonon"]
        print(f"{o['word']:8s} want /{o['right']}/: Juniper right {p.count('right')}/{len(p)} wrong {p.count('wrong')} "
              f"unclear {p.count('unclear') + p.count('not found')}; Kokoro {o['kokoro']}  | {o['sentence'][:60]}")
    return out
