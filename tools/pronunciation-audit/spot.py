"""Spot check for a word someone heard said wrong.

Renders a few sentences with the word as written and with candidate
respellings, six seeds each, and prints the phonemes a recogniser hears
(wav2vec2-lv-60-espeak-cv-ft), so a wrong vowel shows where Whisper would
still write the right word.

    .cache/venv/bin/python spot.py texts/spot-icily-roger.json [render-only]

The cases file is a list of {"word", "spellings", "sentences"}; "{}" in a
sentence is where the word goes. Needs torch, transformers, numpy,
soundfile and scipy in .cache/venv, and the engine example built.
"""
import json, os, subprocess, sys
from pathlib import Path
import numpy as np, soundfile as sf
from scipy.signal import resample_poly

HERE = Path(__file__).resolve().parent
CACHE = HERE / ".cache"
ENGINE = HERE.parent.parent / "desktop/target/release/examples/phonon_audit"
os.environ["HF_HOME"] = str(CACHE / "hf")
SEEDS = [None, 101, 202, 303, 404, 505]

def render(jobs):
    todo = [j for j in jobs if not Path(j["out"]).exists()]
    if todo:
        lines = "\n".join(json.dumps({k: v for k, v in j.items() if v is not None}) for j in todo) + "\n"
        subprocess.run([str(ENGINE), "render", str(CACHE / "models/phonon"), "3"], input=lines,
                       capture_output=True, text=True, check=True)

def main():
    cases = json.load(open(sys.argv[1]))
    jobs = []
    for ci, case in enumerate(cases):
        for si, sentence in enumerate(case["sentences"]):
            for vi, spelling in enumerate(case["spellings"]):
                for seed in SEEDS:
                    text = sentence.replace("{}", spelling[0].upper() + spelling[1:] if sentence.startswith("{}") else spelling)
                    # Seed None is the app's seed for the text as given here. In the app a
                    # respelled sentence keeps the seed of its original text.
                    out = CACHE / f"work/spot/{case['word']}-{si}-{vi}-{seed}.wav"
                    jobs.append({"text": text, "voice": "Juniper", "out": str(out), "seed": seed, "plain": True,
                                 "case": ci, "spelling": spelling, "sentence": si})
    render([{k: j[k] for k in ("text", "voice", "out", "seed", "plain")} for j in jobs])
    if len(sys.argv) > 2 and sys.argv[2] == "render-only":
        return
    import torch
    from transformers import Wav2Vec2FeatureExtractor, Wav2Vec2ForCTC
    from huggingface_hub import hf_hub_download
    M = "facebook/wav2vec2-lv-60-espeak-cv-ft"
    torch.set_num_threads(3)
    ex = Wav2Vec2FeatureExtractor.from_pretrained(M)
    model = Wav2Vec2ForCTC.from_pretrained(M).eval()
    ids = {v: k for k, v in json.load(open(hf_hub_download(M, "vocab.json"))).items()}
    results = []
    for j in jobs:
        audio, sr = sf.read(j["out"], dtype="float32")
        if audio.ndim > 1: audio = audio.mean(1)
        a16 = resample_poly(audio, 16000, sr).astype(np.float32)
        with torch.no_grad():
            logits = model(ex(a16, sampling_rate=16000, return_tensors="pt").input_values).logits[0]
        phones, last = [], None
        for i in logits.argmax(-1).tolist():
            if i != last:
                t = ids.get(i, "")
                if t and not t.startswith("<") and t not in ("|", " "): phones.append(t)
            last = i
        heard = " ".join(phones)
        results.append({**j, "heard": heard})
        print(f"{cases[j['case']]['word']:6} s{j['sentence']} {j['spelling']:10} seed={str(j['seed']):5} {heard}", flush=True)
    json.dump(results, open(CACHE / f"results/spot-{Path(sys.argv[1]).stem}.json", "w"), ensure_ascii=False, indent=1)

main()
