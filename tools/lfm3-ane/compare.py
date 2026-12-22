"""How many words each version gets wrong, by the recogniser's ear.

Speaks sentences.txt with today's graphics chip voice, then transcribes that
and the Neural Engine's recordings (made by `speak`) and counts word errors.
"""
import os, re, subprocess, sys
here = os.path.dirname(os.path.abspath(__file__)); os.chdir(here)
model = os.path.expanduser("~/Library/Application Support/NaturalVoice/")
gguf = [model + "LFM3-Audio-2B-Q4_K_M.gguf", model + "mmproj-LFM3-Audio-2B-Q8_0.gguf"]
lines = [l.strip() for l in open("sentences.txt") if l.strip()]
words = lambda s: re.sub(r"[^a-z0-9' ]", " ", s.lower().replace("’", "'")).split()
def distance(a, b):
    row = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        last, row[0] = row[0], i
        for j, y in enumerate(b, 1):
            last, row[j] = row[j], min(row[j] + 1, row[j - 1] + 1, last + (x != y))
    return row[-1]
if len(sys.argv) > 1:  # the program that speaks with today's voice
    subprocess.run([sys.argv[1], *gguf, "2048", "1", *lines], cwd=".cache/out", env={**os.environ, "TAG": "gpu", "NOREPACK": "1"}, capture_output=True, timeout=100)
files = [f".cache/out/{tag}{i + 1}.wav" for tag in ("gpu", "ane") for i in range(len(lines))]
heard = dict(l.split("\t", 1) for l in subprocess.run([".cache/bin/transcribe", *gguf, *files], capture_output=True, text=True, timeout=100).stdout.splitlines() if "\t" in l)
for tag, name in (("gpu", "today's voice (graphics chip)"), ("ane", "Neural Engine")):
    wrong = total = 0
    for i, line in enumerate(lines):
        got = heard.get(f"{tag}{i + 1}.wav", "")
        errors = distance(words(line), words(got)); wrong += errors; total += len(words(line))
        if errors: print(f"  {tag}{i + 1}: wrote {line!r}\n        heard {got!r}")
    print(f"{name}: {wrong} of {total} words wrong")
