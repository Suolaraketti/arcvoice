"""Pronunciation audit for ArcVoice's Phonon voices. See README.md.

Renders sentences through the engine exactly as the app does (the
`phonon_audit` example in desktop/crates/core), transcribes them with Whisper,
lines the transcript up with the text, and lists the words that came out
differently.

    ./run.sh corpus                 build the sentence list
    ./run.sh audit  [--name app]    render, transcribe, align at the app's settings
    ./run.sh seeds  [--name app]    re-render every flagged sentence with other seeds
    ./run.sh control [--name app]   the flagged sentences in Kokoro (a check on Whisper)
    ./run.sh sweep                  temperature sweep on a fixed set
    ./run.sh report [--name app]    write results/<name>-report.md
"""

from __future__ import annotations

import argparse
import json
import math
import os
import random
import re
import shutil
import subprocess
import sys
import threading
import time
import unicodedata
from collections import Counter, defaultdict
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import soundfile as sf
from scipy.signal import resample_poly

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
CACHE = HERE / ".cache"
WORK = CACHE / "work"          # rendered audio; deleted once analysed
RESULTS = CACHE / "results"    # results files and mismatch clips (kept)
MODELS = CACHE / "models"      # links to the Phonon checkpoint, Kokoro files
ENGINE = REPO / "desktop" / "target" / "release" / "examples" / "phonon_audit"
BOOKS = REPO / "tools" / "book-checks" / ".cache" / "books"
PRIVATE = REPO / "tools" / "book-checks" / "private"
WHISPER = "mlx-community/whisper-large-v3-turbo"
SR = 24_000

os.environ.setdefault("HF_HUB_OFFLINE", "1")


# --------------------------------------------------------------------------
# The engine


def engine(*args: str, stdin: str | None = None) -> list[dict]:
    out = subprocess.run([str(ENGINE), *args], input=stdin, capture_output=True, text=True, check=True).stdout
    return [json.loads(line) for line in out.splitlines() if line.strip()]


def render(jobs: list[dict], voice_engine: str = "phonon", processes: int = 1, threads: int = 3) -> dict[str, dict]:
    """Renders jobs ({key, text, voice, out, seed?, temperature?}). Returns key -> reply.

    Each process is one `phonon_audit render`, fed JSON lines, so the model
    loads once per process. Jobs whose WAV already exists are skipped.
    """
    todo = [job for job in jobs if not Path(job["out"]).exists()]
    replies: dict[str, dict] = {}
    done_file = {job["key"]: job for job in jobs if Path(job["out"]).exists()}
    for key, job in done_file.items():
        replies[key] = {"out": job["out"], "cached": True}
    if not todo:
        return replies
    if voice_engine == "phonon":
        command = [str(ENGINE), "render", str(MODELS / "phonon"), str(threads)]
    else:
        command = [str(ENGINE), "kokoro", str(MODELS)]
        processes = 1
    for job in todo:
        Path(job["out"]).parent.mkdir(parents=True, exist_ok=True)
    shares = [todo[i::processes] for i in range(processes)]
    lock = threading.Lock()
    started = time.time()
    count = [0]

    def run(share: list[dict]) -> None:
        if not share:
            return
        proc = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
        by_out = {job["out"]: job for job in share}
        writer = threading.Thread(target=lambda: _feed(proc, share))
        writer.start()
        for line in proc.stdout:
            reply = json.loads(line)
            job = by_out[reply["out"]]
            with lock:
                replies[job["key"]] = reply
                count[0] += 1
                if count[0] % 200 == 0:
                    print(f"  rendered {count[0]}/{len(todo)} in {time.time() - started:.0f}s", flush=True)
        writer.join()
        proc.wait()

    def _feed(proc, share):
        for job in share:
            request = {k: job[k] for k in ("text", "voice", "out", "seed", "temperature", "speed", "plain") if job.get(k) is not None}
            proc.stdin.write(json.dumps(request) + "\n")
        proc.stdin.close()

    workers = [threading.Thread(target=run, args=(share,)) for share in shares]
    for worker in workers:
        worker.start()
    for worker in workers:
        worker.join()
    print(f"  rendered {len(todo)} in {time.time() - started:.0f}s", flush=True)
    return replies


_SPOKEN: dict[str, dict] = {}


def spoken_info(texts: list[str]) -> dict[str, dict]:
    """text -> {"prepared", "spoken", "seed"}: what Phonon is given before and
    after respelling, and the app's seed for the sentence."""
    missing = [t for t in dict.fromkeys(texts) if t not in _SPOKEN]
    if missing:
        for reply in engine("spoken", stdin="".join(json.dumps(t) + "\n" for t in missing)):
            _SPOKEN[reply["text"]] = reply
    return {t: _SPOKEN[t] for t in texts}


def engine_seed(text: str) -> int:
    return spoken_info([text])[text]["seed"]


def engine_spoken(text: str) -> str:
    """The text before respelling: the reference to score against."""
    return spoken_info([text])[text]["prepared"]


_PHONEMES: dict[str, str] = {}


def phonemes(words: list[str]) -> dict[str, str]:
    """The engine's own pronunciation (CMU dictionary, then its neural model)."""
    path = CACHE / "phonemes.json"
    if not _PHONEMES and path.exists():
        _PHONEMES.update(json.loads(path.read_text()))
    missing = sorted({w for w in words if w and w not in _PHONEMES})
    if missing:
        for reply in engine("phonemes", stdin="\n".join(missing) + "\n"):
            _PHONEMES[reply["word"]] = reply["phonemes"]
        path.write_text(json.dumps(_PHONEMES, ensure_ascii=False))
    return {w: _PHONEMES.get(w, "") for w in words}


# --------------------------------------------------------------------------
# Whisper


_MODEL_LOCK = threading.Lock()


def load_16k(path: str) -> np.ndarray:
    audio, sr = sf.read(path, dtype="float32")
    if audio.ndim > 1:
        audio = audio.mean(axis=1)
    if sr == 24_000:
        audio = resample_poly(audio, 2, 3).astype(np.float32)
    elif sr != 16_000:
        g = math.gcd(sr, 16_000)
        audio = resample_poly(audio, 16_000 // g, sr // g).astype(np.float32)
    return audio


def transcribe(paths: list[str], cache_file: Path | None = None, gap: float = 1.0, window: float = 27.0,
               groups: dict[str, str] | None = None) -> dict[str, dict]:
    """Transcribes WAVs in batches: sentences are joined with a second of
    silence into windows of up to 27 s (Whisper's own window is 30 s), and
    each word is given back to the sentence its middle falls in. That is
    about four times faster than one call per sentence.

    Two takes of the same sentence must never share a window: Whisper then
    writes the words once and leaves the other take empty. `groups` maps a
    path to its sentence; takes are interleaved so neighbours differ.

    Returns path -> {"words": [{"word", "start", "end", "p"}]} with times
    relative to the sentence's own audio.
    """
    import mlx.core as mx
    import mlx_whisper

    # The Mac has 8 GB shared with Xcode and the Simulator: keep the GPU's
    # buffer cache small so Whisper holds little more than its weights.
    try:
        mx.set_cache_limit(64 * 1024 * 1024)
    except AttributeError:
        mx.metal.set_cache_limit(64 * 1024 * 1024)

    done: dict[str, dict] = {}
    if cache_file and cache_file.exists():
        for line in cache_file.read_text().splitlines():
            row = json.loads(line)
            done[row["path"]] = row
    todo = [p for p in paths if p not in done]
    if not todo:
        return done
    out = cache_file.open("a") if cache_file else None
    silence = np.zeros(int(gap * 16_000), dtype=np.float32)
    started = time.time()
    batch: list[tuple[str, np.ndarray]] = []
    total = [0]

    def flush():
        if not batch:
            return
        pieces, spans, t = [], [], 0.0
        for path, audio in batch:
            pieces += [audio, silence]
            spans.append((path, t, t + len(audio) / 16_000))
            t += len(audio) / 16_000 + gap
        result = mlx_whisper.transcribe(
            np.concatenate(pieces), path_or_hf_repo=WHISPER, language="en", word_timestamps=True,
            condition_on_previous_text=False, temperature=0.0, verbose=None,
        )
        words = [w for seg in result["segments"] for w in seg.get("words", [])]
        for path, start, end in spans:
            mine = []
            for w in words:
                middle = (w["start"] + w["end"]) / 2
                if start - gap / 2 <= middle < end + gap / 2:
                    mine.append({"word": w["word"].strip(), "start": round(max(0.0, w["start"] - start), 3),
                                 "end": round(max(0.0, w["end"] - start), 3), "p": round(w.get("probability", 1.0), 3)})
            row = {"path": path, "words": mine}
            done[path] = row
            if out:
                out.write(json.dumps(row) + "\n")
        if out:
            out.flush()
        total[0] += len(batch)
        if total[0] % 100 < len(batch):
            rate = total[0] / (time.time() - started)
            print(f"  transcribed {total[0]}/{len(todo)} ({rate:.1f}/s)", flush=True)
        batch.clear()

    if groups:
        # Round-robin over sentences so that a window holds different ones.
        by_group: dict[str, list[str]] = defaultdict(list)
        for path in todo:
            by_group[groups.get(path, path)].append(path)
        queues = list(by_group.values())
        todo = []
        while any(queues):
            for queue in queues:
                if queue:
                    todo.append(queue.pop(0))
    length = 0.0
    in_batch: set[str] = set()
    for path in todo:
        audio = load_16k(path)
        seconds = len(audio) / 16_000
        group = (groups or {}).get(path, path)
        if batch and (length + seconds + gap > window or group in in_batch):
            in_batch.clear()
            flush()
            length = 0.0
        batch.append((path, audio))
        in_batch.add(group)
        length += seconds + gap
    flush()
    if out:
        out.close()
    return done


# --------------------------------------------------------------------------
# Lining up text and transcript


_NORMALIZER = None


def normalize(text: str) -> list[str]:
    """Whisper's own English normaliser (the one used to score it): numbers
    to digits, British to American spelling, contractions expanded, titles,
    punctuation, hyphens and diacritics removed. Applied to both sides."""
    global _NORMALIZER
    if _NORMALIZER is None:
        from whisper_normalizer.english import EnglishTextNormalizer
        _NORMALIZER = EnglishTextNormalizer()
    text = text.replace("’", "'").replace("‘", "'")
    # Spoken contractions the normaliser would expand differently on each side.
    text = re.sub(r"\bma'am\b", "mam", text, flags=re.I)
    text = re.sub(r"\by'all\b", "yall", text, flags=re.I)
    # Stutters and stammers ("I-I", "N-no") are one word said twice.
    text = re.sub(r"\b(\w{1,2})-(?=\1)", r"\1 ", text, flags=re.I)
    return [t for t in _NORMALIZER(text).split() if any(c.isalnum() for c in t)]


def hyp_tokens(words: list[dict]) -> list[dict]:
    """Whisper's words, normalised one by one so each keeps its time."""
    tokens = []
    for w in words:
        for token in normalize(w["word"]):
            tokens.append({"t": token, "start": w["start"], "end": w["end"], "p": w["p"]})
    return tokens


def align(ref: list[str], hyp: list[str]) -> list[tuple[str, int | None, int | None]]:
    """Word-level edit-distance alignment. Substitutions between similar
    words cost less, so a wrong word pairs with the word it replaced."""
    n, m = len(ref), len(hyp)
    cost = np.zeros((n + 1, m + 1))
    cost[:, 0] = np.arange(n + 1)
    cost[0, :] = np.arange(m + 1)
    back = np.zeros((n + 1, m + 1), dtype=np.int8)
    back[1:, 0] = 1
    back[0, 1:] = 2
    for i in range(1, n + 1):
        for j in range(1, m + 1):
            if ref[i - 1] == hyp[j - 1]:
                sub = cost[i - 1, j - 1]
            else:
                sub = cost[i - 1, j - 1] + 1.0 + 0.3 * (1 - _similar(ref[i - 1], hyp[j - 1]))
            dele = cost[i - 1, j] + 1.0
            ins = cost[i, j - 1] + 1.0
            best = min(sub, dele, ins)
            cost[i, j] = best
            back[i, j] = 0 if best == sub else (1 if best == dele else 2)
    ops = []
    i, j = n, m
    while i > 0 or j > 0:
        b = back[i, j]
        if i > 0 and j > 0 and b == 0:
            ops.append(("=" if ref[i - 1] == hyp[j - 1] else "S", i - 1, j - 1))
            i, j = i - 1, j - 1
        elif i > 0 and (j == 0 or b == 1):
            ops.append(("D", i - 1, None))
            i -= 1
        else:
            ops.append(("I", None, j - 1))
            j -= 1
    return ops[::-1]


def _similar(a: str, b: str) -> float:
    from difflib import SequenceMatcher
    return SequenceMatcher(None, a, b).ratio()


INTERJECTIONS = set("""hmm hm mm mmm mmmm uh um er erm ah ahh oh ohh ooh ow ouch ugh pfft psst shh sh tsk ha hah huh
uhhuh uh-huh mhm nooo noo yay whoa wow eh aw aww ew oops tsk psst pfft shh ow""".split())
FUNCTION = set("""a an the and of to in on at by for with as is was be it i he she we you they them him her his its
that this but or so if not no do did does have has had will would can could shall should may might must
am are were been being from up out then than there here""".split())


def strip_stress(p: str) -> str:
    return re.sub(r"[ˈˌ\s]", "", p)


def phone_distance(a: str, b: str) -> float:
    """Edit distance between two phoneme strings, over the longer length,
    treating the unstressed vowels ə ɪ ʌ as one (dictionaries disagree on them)."""
    a = re.sub("[əɪʌ]", "ə", strip_stress(a))
    b = re.sub("[əɪʌ]", "ə", strip_stress(b))
    if not a and not b:
        return 0.0
    n, m = len(a), len(b)
    prev = list(range(m + 1))
    for i in range(1, n + 1):
        cur = [i] + [0] * m
        for j in range(1, m + 1):
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] != b[j - 1]))
        prev = cur
    return prev[m] / max(n, m)


def mismatches(spoken: str, words: list[dict]) -> tuple[list[str], list[dict]]:
    """Every place where what was heard differs from what was written, with
    Whisper's writing habits forgiven. Returns (reference tokens, spans)."""
    ref = normalize(spoken)
    hyp = hyp_tokens(words)
    ops = align(ref, [h["t"] for h in hyp])
    spans, current = [], None
    for op, i, j in ops:
        if op == "=":
            if current:
                spans.append(current)
                current = None
            continue
        if current is None:
            current = {"ref": [], "hyp": [], "ref_index": [], "hyp_index": []}
        if i is not None:
            current["ref"].append(ref[i])
            current["ref_index"].append(i)
        if j is not None:
            current["hyp"].append(hyp[j]["t"])
            current["hyp_index"].append(j)
    if current:
        spans.append(current)

    # Where each reference token sits in time, from the matched neighbours.
    ref_time: dict[int, tuple[float, float]] = {}
    for op, i, j in ops:
        if op in "=S" and i is not None and j is not None:
            ref_time[i] = (hyp[j]["start"], hyp[j]["end"])

    out = []
    for span in spans:
        r, h = span["ref"], span["hyp"]
        kind = _classify(r, h)
        if kind is None:
            continue
        times = [(hyp[j]["start"], hyp[j]["end"]) for j in span["hyp_index"]]
        if not times and span["ref_index"]:
            before = [ref_time[k] for k in ref_time if k < span["ref_index"][0]]
            after = [ref_time[k] for k in ref_time if k > span["ref_index"][-1]]
            start = max((t[1] for t in before), default=0.0)
            end = min((t[0] for t in after), default=start + 0.6)
            times = [(start, max(end, start + 0.2))]
        if not times:
            times = [(0.0, 0.5)]
        start = min(t[0] for t in times)
        end = max(t[1] for t in times)
        prob = min((hyp[j]["p"] for j in span["hyp_index"]), default=None)
        key = (f"{span['ref_index'][0]}-{span['ref_index'][-1]}" if span["ref_index"]
               else f"ins@{_insert_position(ops, span['hyp_index'][0])}")
        out.append({"key": key, "ref": " ".join(r), "heard": " ".join(h), "kind": kind,
                    "start": round(start, 2), "end": round(end, 2), "p": prob})
    return ref, out


def _insert_position(ops, j):
    last = -1
    for op, i, jj in ops:
        if i is not None:
            last = i
        if jj == j:
            return last + 1
    return last + 1


def _classify(r: list[str], h: list[str]) -> str | None:
    """None when the difference is only in how Whisper writes it."""
    joined_r, joined_h = "".join(r), "".join(h)
    if joined_r == joined_h:
        return None  # "every one" / "everyone", "to-night" / "tonight"
    if re.fullmatch(r"[\d.,£$%]*", joined_r) and re.fullmatch(r"[\d.,£$%]*", joined_h) and (joined_r or joined_h):
        return "number"
    if len(r) == 1 and len(h) == 1 and frozenset((r[0], h[0])) in SAME:
        return None
    digits_r, digits_h = re.sub(r"\D", "", joined_r), re.sub(r"\D", "", joined_h)
    if digits_r and digits_r == digits_h:
        return "number"  # "£15" / "15 pounds"
    if (r and all(t in INTERJECTIONS for t in r)) or (not r and all(t in INTERJECTIONS for t in h)):
        return "interjection"
    if r and h:
        p = phonemes(r + h)
        pr = "".join(p[t] for t in r)
        ph = "".join(p[t] for t in h)
        d = phone_distance(pr, ph)
        if d == 0:
            return None  # homophones: "there" / "their", "Bennet" / "Bennett"
        if d <= 0.2 and len(strip_stress(pr)) >= 4:
            return "near-homophone"
        return "substitution"
    words = r or h
    if all(t in FUNCTION for t in words):
        return "function-word " + ("dropped" if r else "added")
    return "dropped" if r else "added"


REAL = {"substitution", "dropped", "added"}

# Pairs the normaliser leaves different although they are the same words:
# "he's" and "he'd" are expanded without the following word when Whisper's
# words are normalised one at a time, and British and American spellings
# of a few words it does not map.
SAME = {frozenset(p) for p in [("has", "is"), ("had", "would"), ("mum", "mom"), ("miss", "ms"), ("ms", "mrs"),
                               ("of", "have"), ("okay", "ok"), ("gray", "grey")]}


# --------------------------------------------------------------------------
# Corpus


def cmd_corpus(args) -> None:
    rng = random.Random(7)
    rows = []

    def ok(text: str) -> bool:
        n = len(text.split())
        return 3 <= n <= 40 and any(c.isalpha() for c in text)

    corpus_dir = CACHE / "corpus"
    corpus_dir.mkdir(parents=True, exist_ok=True)
    for book in sorted(BOOKS.glob("se-*.epub")):
        dump = corpus_dir / f"{book.stem}.jsonl"
        if not dump.exists():
            dump.write_text(subprocess.run([str(ENGINE), "sentences", str(book)], capture_output=True, text=True, check=True).stdout)
        sentences = [json.loads(l)["text"] for l in dump.read_text().splitlines()]
        # Skip the Standard Ebooks front and back matter (licence, colophon).
        sentences = [s for s in sentences[len(sentences) // 50: -len(sentences) // 25] if ok(s)]
        for text in rng.sample(sentences, min(args.per_book, len(sentences))):
            rows.append({"source": book.stem, "text": text, "private": False})
    for line in (HERE / "texts" / "romantasy.txt").read_text().splitlines():
        if line.strip() and not line.startswith("#"):
            rows.append({"source": "romantasy", "text": line.strip(), "private": False})
    for book in sorted(PRIVATE.glob("*")):
        if book.suffix.lower() not in (".pdf", ".epub"):
            continue
        dump = corpus_dir / f"private-{_slug(book.stem)}.jsonl"
        if not dump.exists():
            dump.write_text(subprocess.run([str(ENGINE), "sentences", str(book)], capture_output=True, text=True, check=True).stdout)
        sentences = [json.loads(l)["text"] for l in dump.read_text().splitlines()]
        sentences = [s for s in sentences[len(sentences) // 40:] if ok(s)]
        for text in rng.sample(sentences, min(args.per_private, len(sentences))):
            rows.append({"source": "private", "text": text, "private": True})
    seen = set()
    with (CACHE / "corpus.jsonl").open("w") as out:
        for n, row in enumerate(r for r in rows if not (r["text"] in seen or seen.add(r["text"]))):
            row["id"] = f"s{n:05d}"
            out.write(json.dumps(row, ensure_ascii=False) + "\n")
    counts = Counter(r["source"] for r in rows)
    print(f"{sum(counts.values())} sentences: " + ", ".join(f"{k} {v}" for k, v in sorted(counts.items())))


def _slug(text: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")[:40]


def load_corpus() -> list[dict]:
    return [json.loads(l) for l in (CACHE / "corpus.jsonl").read_text().splitlines()]


# --------------------------------------------------------------------------
# Runs


def run_takes(name: str, sentences: list[dict], voice: str, seed=None, temperature=None,
              voice_engine="phonon", plain: bool = False) -> list[dict]:
    """Renders, transcribes and aligns one take of each sentence. Results go
    to results/<name>.jsonl (one row per sentence)."""
    work = WORK / name
    jobs = []
    for s in sentences:
        job = {"key": s["id"], "text": s["text"], "voice": voice, "out": str(work / f"{s['id']}.wav")}
        if seed is not None:
            job["seed"] = seed(s) if callable(seed) else seed
        if temperature is not None:
            job["temperature"] = temperature
        if plain:
            job["plain"] = True
        jobs.append(job)
    print(f"[{name}] rendering {len(jobs)}", flush=True)
    replies = render(jobs, voice_engine)
    print(f"[{name}] transcribing", flush=True)
    RESULTS.mkdir(parents=True, exist_ok=True)
    heard = transcribe([j["out"] for j in jobs], cache_file=WORK / f"{name}.whisper.jsonl")
    rows = []
    # Scored against the text before respelling: the words the reader sees.
    info = spoken_info([s["text"] for s in sentences])
    for s, job in zip(sentences, jobs):
        text_spoken = info[s["text"]]["prepared"]
        ref, found = mismatches(text_spoken, heard[job["out"]]["words"])
        rows.append({"id": s["id"], "source": s["source"], "private": s.get("private", False), "text": s["text"],
                     "spoken": text_spoken, "ref_words": len(ref), "wav": job["out"],
                     "heard": " ".join(w["word"] for w in heard[job["out"]]["words"]),
                     "seed": replies.get(s["id"], {}).get("seed", job.get("seed")),
                     "mismatches": found})
    with (RESULTS / f"{name}.jsonl").open("w") as out:
        for row in rows:
            out.write(json.dumps(row, ensure_ascii=False) + "\n")
    summarise(name, rows)
    return rows


def summarise(name: str, rows: list[dict]) -> dict:
    words = sum(r["ref_words"] for r in rows)
    kinds = Counter(m["kind"] for r in rows for m in r["mismatches"])
    real = [m for r in rows for m in r["mismatches"] if m["kind"] in REAL]
    real_words = sum(max(len(m["ref"].split()), len(m["heard"].split()), 1) for m in real)
    flagged = sum(1 for r in rows if any(m["kind"] in REAL for m in r["mismatches"]))
    print(f"[{name}] {len(rows)} sentences, {words} words; flagged {flagged} sentences; "
          f"real mismatches {len(real)} ({100 * real_words / max(words, 1):.2f}% of words); kinds {dict(kinds)}", flush=True)
    return {"sentences": len(rows), "words": words, "flagged": flagged, "real": len(real),
            "real_rate": real_words / max(words, 1), "kinds": dict(kinds)}


def load_rows(name: str) -> list[dict]:
    return [json.loads(l) for l in (RESULTS / f"{name}.jsonl").read_text().splitlines()]


def cmd_audit(args) -> None:
    corpus = load_corpus()
    if args.limit:
        corpus = corpus[: args.limit]
    run_takes(args.name, corpus, args.voice, temperature=args.temperature)


SEEDS = [101, 202, 303, 404, 505]


def cmd_seeds(args) -> None:
    rows = load_rows(args.name)
    flagged = [r for r in rows if any(m["kind"] in REAL for m in r["mismatches"])]
    sentences = [{"id": r["id"], "source": r["source"], "private": r["private"], "text": r["text"]} for r in flagged]
    print(f"{len(sentences)} flagged sentences, {len(SEEDS)} more seeds each")
    for seed in SEEDS:
        run_takes(f"{args.name}-seed{seed}", sentences, args.voice, seed=seed, temperature=args.temperature)


def cmd_control(args) -> None:
    rows = load_rows(args.name)
    flagged = [r for r in rows if any(m["kind"] in REAL for m in r["mismatches"])]
    sentences = [{"id": r["id"], "source": r["source"], "private": r["private"], "text": r["text"]} for r in flagged]
    run_takes(f"{args.name}-kokoro", sentences, "af_heart", voice_engine="kokoro")


def verdicts(name: str) -> list[dict]:
    """For each real mismatch of the app's take: how many of the other seeds
    got the same word wrong, and whether Kokoro (correct by construction for
    dictionary words) was heard the same way."""
    rows = {r["id"]: r for r in load_rows(name)}
    seed_rows = {}
    for seed in SEEDS:
        path = RESULTS / f"{name}-seed{seed}.jsonl"
        if path.exists():
            seed_rows[seed] = {r["id"]: r for r in load_rows(f"{name}-seed{seed}")}
    kokoro = {r["id"]: r for r in load_rows(f"{name}-kokoro")} if (RESULTS / f"{name}-kokoro.jsonl").exists() else {}
    out = []
    for r in rows.values():
        for m in r["mismatches"]:
            if m["kind"] not in REAL:
                continue
            wrong, takes = 1, 1
            heard_as = [m["heard"]]
            for seed, srows in seed_rows.items():
                other = srows.get(r["id"])
                if not other:
                    continue
                takes += 1
                hit = _same_place(m, other["mismatches"])
                if hit:
                    wrong += 1
                    heard_as.append(hit["heard"])
            k = kokoro.get(r["id"])
            kokoro_hit = _same_place(m, k["mismatches"]) if k else None
            out.append({**m, "id": r["id"], "source": r["source"], "private": r["private"], "text": r["text"],
                        "spoken": r["spoken"], "wav": r["wav"], "wrong": wrong, "takes": takes,
                        "heard_as": heard_as, "kokoro_same": bool(kokoro_hit) if k else None,
                        "kokoro_heard": kokoro_hit["heard"] if kokoro_hit else None})
    return out


def _same_place(m: dict, others: list[dict]) -> dict | None:
    """The other take's mismatch at the same reference words, if any."""
    def span(key):
        if key.startswith("ins@"):
            p = int(key[4:])
            return (p - 0.5, p - 0.5)
        a, b = key.split("-")
        return (int(a), int(b))
    a = span(m["key"])
    for o in others:
        if o["kind"] not in REAL and o["kind"] != "near-homophone":
            continue
        b = span(o["key"])
        if a[0] <= b[1] + 0.5 and b[0] <= a[1] + 0.5:
            return o
    return None


# --------------------------------------------------------------------------
# Temperature sweep


def pitch_sd(path: str) -> float | None:
    """Standard deviation of the pitch in semitones (voiced frames only)."""
    import parselmouth
    sound = parselmouth.Sound(path)
    pitch = sound.to_pitch(time_step=0.01, pitch_floor=75, pitch_ceiling=500)
    f0 = pitch.selected_array["frequency"]
    f0 = f0[f0 > 0]
    if len(f0) < 20:
        return None
    st = 12 * np.log2(f0 / np.median(f0))
    return float(np.std(st))


_UTMOS = None


def utmos(path: str) -> float:
    """UTMOS22 (strong) naturalness, out of 5: the score the README uses."""
    global _UTMOS
    import torch
    if _UTMOS is None:
        os.environ.setdefault("TORCH_HOME", str(CACHE / "torch-hub"))
        from speechmos.utmos22.strong.model import UTMOS22Strong
        torch.set_num_threads(3)
        _UTMOS = UTMOS22Strong()
        _UTMOS.load_state_dict(torch.hub.load_state_dict_from_url(
            "https://github.com/tarepan/SpeechMOS/releases/download/v1.0.0/utmos22_strong_step7459_v1.pt", map_location="cpu"))
        _UTMOS.eval()
    audio, sr = sf.read(path, dtype="float32")
    with torch.no_grad():
        return float(_UTMOS(torch.from_numpy(audio).unsqueeze(0), sr))


def cmd_sweep(args) -> None:
    corpus = load_corpus()
    rng = random.Random(11)
    public = [s for s in corpus if not s["private"]]
    private = [s for s in corpus if s["private"]]
    chosen = rng.sample(public, min(args.size * 2 // 3, len(public))) + rng.sample(private, min(args.size // 3, len(private)))
    if args.render_only:
        for temperature in [0.70, 0.75, 0.80, 0.85]:
            tag = f"sweep-t{int(temperature * 100)}"
            for seed in [None] + SEEDS[: args.seeds - 1]:
                name = f"{tag}-{'app' if seed is None else seed}"
                render([{"key": c["id"], "text": c["text"], "voice": args.voice, "out": str(WORK / name / f"{c['id']}.wav"),
                         "temperature": temperature, **({"seed": seed} if seed is not None else {})} for c in chosen])
        return
    table = []
    for temperature in [0.70, 0.75, 0.80, 0.85]:
        tag = f"sweep-t{int(temperature * 100)}"
        per_seed = []
        for k, seed in enumerate([None] + SEEDS[: args.seeds - 1]):
            name = f"{tag}-{'app' if seed is None else seed}"
            rows = run_takes(name, chosen, args.voice, seed=seed, temperature=temperature)
            stats = summarise(name, rows)
            sds = [pitch_sd(r["wav"]) for r in rows]
            sds = [x for x in sds if x is not None]
            stats["pitch_sd"] = float(np.mean(sds))
            if seed is None and args.utmos:
                stats["utmos"] = float(np.mean([utmos(r["wav"]) for r in rows]))
            per_seed.append(stats)
        words = sum(s["words"] for s in per_seed)
        table.append({
            "temperature": temperature,
            "takes": len(per_seed),
            "sentences": per_seed[0]["sentences"],
            "word_error_rate": sum(s["real_rate"] * s["words"] for s in per_seed) / words,
            "flagged_sentence_rate": sum(s["flagged"] for s in per_seed) / sum(s["sentences"] for s in per_seed),
            "pitch_sd": float(np.mean([s["pitch_sd"] for s in per_seed])),
            "utmos": per_seed[0].get("utmos"),
            "per_take": per_seed,
        })
        print(json.dumps(table[-1]), flush=True)
    (RESULTS / "sweep.json").write_text(json.dumps(table, indent=2))


# --------------------------------------------------------------------------
# Clips and report


def clip(src: str, start: float, end: float, dest: Path, pad: float = 0.35) -> None:
    audio, sr = sf.read(src, dtype="float32")
    a = max(0, int((start - pad) * sr))
    b = min(len(audio), int((end + pad) * sr))
    dest.parent.mkdir(parents=True, exist_ok=True)
    sf.write(dest, audio[a:b], sr, subtype="PCM_16")


def cmd_report(args) -> None:
    v = verdicts(args.name)
    (RESULTS / f"{args.name}-verdicts.jsonl").write_text("\n".join(json.dumps(x, ensure_ascii=False) for x in v) + "\n")
    rows = load_rows(args.name)
    stats = summarise(args.name, rows)
    for m in v:
        m["class"] = classify_verdict(m)
    clips = RESULTS / f"{args.name}-clips"
    if clips.exists():
        shutil.rmtree(clips)
    for n, m in enumerate(v):
        if Path(m["wav"]).exists():
            tag = "private-" if m["private"] else ""
            dest = clips / f"{tag}{m['id']}-{_slug(m['ref'] or 'added-' + m['heard'])}.wav"
            clip(m["wav"], m["start"], m["end"], dest)
            m["clip"] = str(dest.relative_to(CACHE))
            sentence = clips / "sentences" / f"{tag}{m['id']}.wav"
            if not sentence.exists():
                sentence.parent.mkdir(exist_ok=True)
                shutil.copy(m["wav"], sentence)
    (RESULTS / f"{args.name}-verdicts.jsonl").write_text("\n".join(json.dumps(x, ensure_ascii=False) for x in v) + "\n")
    write_report(args.name, stats, v)


def classify_verdict(m: dict) -> str:
    if m.get("kokoro_same"):
        return "whisper"          # Kokoro, which says it right, is heard the same way
    if m["takes"] > 1 and m["wrong"] == m["takes"]:
        return "consistent"
    if m["takes"] > 1 and m["wrong"] * 2 > m["takes"]:
        return "mostly"
    return "sampling"


def write_report(name: str, stats: dict, v: list[dict]) -> None:
    lines = [f"# Pronunciation audit: {name}", ""]
    lines.append(f"{stats['sentences']} sentences, {stats['words']} words. Real mismatches in the app's take: "
                 f"{stats['real']} in {stats['flagged']} sentences ({100 * stats['real_rate']:.2f}% of words). "
                 f"All kinds: {stats['kinds']}.")
    classes = Counter(m["class"] for m in v)
    lines.append("")
    lines.append(f"Verdicts over {1 + len(SEEDS)} takes (the app's seed plus {len(SEEDS)} others) and a Kokoro control: "
                 + ", ".join(f"{k} {n}" for k, n in classes.most_common()))
    lines.append("")
    for cls, title in [("consistent", "Wrong with every seed"), ("mostly", "Wrong with most seeds"),
                       ("sampling", "Wrong only sometimes (sampling)"), ("whisper", "Kokoro heard the same way (Whisper's habit or the text)")]:
        group = [m for m in v if m["class"] == cls]
        lines += ["", f"## {title}: {len(group)}", "", "| id | word | heard | wrong/takes | p | sentence |", "| --- | --- | --- | --- | --- | --- |"]
        for m in sorted(group, key=lambda m: (-m["wrong"], m["ref"])):
            text = "(private ARC)" if m["private"] else m["text"].replace("|", "/")
            lines.append(f"| {m['id']} | {m['ref'] or '+'} | {m['heard'] or '-'} | {m['wrong']}/{m['takes']} | "
                         f"{m['p'] if m['p'] is not None else ''} | {text} |")
    (RESULTS / f"{name}-report.md").write_text("\n".join(lines) + "\n")
    print(f"wrote {RESULTS / f'{name}-report.md'}")


def cmd_respell(args) -> None:
    """Tests candidate respellings for words, in real sentences, with seeds.
    All words are rendered and transcribed in one pass."""
    import respell
    corpus = load_corpus()
    extra: dict[str, list[str]] = defaultdict(list)
    for item in args.try_ or []:
        word, spelling = item.split("=", 1)
        extra[word.lower()].append(spelling)
    words = list(dict.fromkeys([w.lower() for w in args.words] + list(extra)))
    checks = [l for l in (HERE / "texts" / "respell-checks.txt").read_text().splitlines() if l and not l.startswith("#")]
    plan = {}
    for word in words:
        pattern = re.compile(rf"(?<!\w){re.escape(word)}(?!\w)", re.I)
        found = [c["text"] for c in corpus if pattern.search(c["text"]) and not c["private"]]
        found += [c["text"] for c in corpus if pattern.search(c["text"]) and c["private"]]
        found = sorted(found, key=len)[:1]
        sentences = (found + [t for t in checks if pattern.search(t)])[: args.sentences]
        if not sentences:
            sentences = [f"She said {word} again, quietly."]
        spellings = (respell.candidates(word)[: args.candidates] if not args.only_tried else []) + extra[word]
        plan[word] = (list(dict.fromkeys(spellings)), sentences)
        print(f"{word}: {len(sentences)} sentences; candidates {plan[word][0]}", flush=True)
    results = respell.test_all(plan, name=args.name)
    results_path = RESULTS / f"respell-{args.name}.json"
    results_path.write_text(json.dumps(results, indent=1, ensure_ascii=False))
    for word, scores in results.items():
        print(f"\n{word}")
        for spelling, score in sorted(scores.items(), key=lambda kv: -kv[1]["right"]):
            print(f"  {spelling:24s} heard right {score['right']}/{score['takes']}, other errors {score['sentence_errors']}"
                  f"  per sentence {score['per_sentence']}")


def cmd_heteronyms(args) -> None:
    import phonemes
    phonemes.run(args.name, plain=args.plain, kokoro=not args.no_kokoro)


def cmd_clean(args) -> None:
    """Deletes the rendered audio. Results and clips stay."""
    if WORK.exists():
        shutil.rmtree(WORK)
    print("deleted", WORK)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("corpus"); p.add_argument("--per-book", type=int, default=180); p.add_argument("--per-private", type=int, default=800)
    p.set_defaults(func=cmd_corpus)
    for command, func in [("audit", cmd_audit), ("seeds", cmd_seeds), ("control", cmd_control), ("report", cmd_report)]:
        p = sub.add_parser(command)
        p.add_argument("--name", default="app")
        p.add_argument("--voice", default="Juniper")
        p.add_argument("--temperature", type=float, default=None)
        p.add_argument("--limit", type=int, default=0)
        p.set_defaults(func=func)
    p = sub.add_parser("sweep"); p.add_argument("--size", type=int, default=300); p.add_argument("--seeds", type=int, default=2)
    p.add_argument("--utmos", action="store_true")
    p.add_argument("--render-only", action="store_true")
    p.add_argument("--voice", default="Juniper"); p.set_defaults(func=cmd_sweep)
    p = sub.add_parser("clean"); p.set_defaults(func=cmd_clean)
    p = sub.add_parser("respell"); p.add_argument("words", nargs="*")
    p.add_argument("--try", dest="try_", action="append", help="word=spelling to test as well")
    p.add_argument("--only-tried", action="store_true"); p.add_argument("--sentences", type=int, default=3)
    p.add_argument("--candidates", type=int, default=6); p.add_argument("--name", default="batch")
    p.set_defaults(func=cmd_respell)
    p = sub.add_parser("heteronyms"); p.add_argument("--name", default="heteronyms")
    p.add_argument("--plain", action="store_true"); p.add_argument("--no-kokoro", action="store_true")
    p.set_defaults(func=cmd_heteronyms)
    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
