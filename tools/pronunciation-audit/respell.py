"""Finds and verifies Phonon respellings for words it says wrong every time.

    ./run.sh respell chaos epitome           (via audit.py's runner)

For each word: candidate spellings are generated from its CMU dictionary
phonemes (homophones among common words, splits into common words, and a
plain phonetic spelling), each candidate is rendered in real sentences with
several seeds, and Whisper's transcript is lined up against the *original*
sentence. A candidate scores a take when Whisper hears the original word.
"""

from __future__ import annotations

import json
import re
from collections import Counter
from functools import lru_cache
from pathlib import Path

import audit

CMUDICT = audit.REPO / "desktop" / "crates" / "core" / "assets" / "cmudict.dict"
SEEDS = [None, 101, 202, 303, 404, 505]  # None: the app's own seed for the sentence


@lru_cache(maxsize=1)
def cmudict() -> dict[str, list[list[str]]]:
    words: dict[str, list[list[str]]] = {}
    for line in CMUDICT.read_text(encoding="latin-1").splitlines():
        if not line or line.startswith(";;;"):
            continue
        head, *rest = line.split("#")[0].split()
        word = re.sub(r"\(\d+\)$", "", head)
        words.setdefault(word, []).append(rest)
    return words


@lru_cache(maxsize=1)
def frequency() -> Counter:
    """Word counts in the public-domain books: what counts as a common word."""
    counts: Counter = Counter()
    for path in (audit.CACHE / "corpus").glob("se-*.jsonl"):
        for line in path.read_text().splitlines():
            counts.update(re.findall(r"[a-z]+", json.loads(line)["text"].lower()))
    return counts


def bare(phones: list[str]) -> tuple[str, ...]:
    return tuple(re.sub(r"\d", "", p) for p in phones)


VOWEL = {"AA": "ah", "AE": "a", "AH": "uh", "AO": "aw", "AW": "ow", "AY": "eye", "EH": "eh", "ER": "er",
         "EY": "ay", "IH": "ih", "IY": "ee", "OW": "oh", "OY": "oy", "UH": "oo", "UW": "oo"}
CONSONANT = {"B": "b", "CH": "ch", "D": "d", "DH": "th", "F": "f", "G": "g", "HH": "h", "JH": "j", "K": "k",
             "L": "l", "M": "m", "N": "n", "NG": "ng", "P": "p", "R": "r", "S": "s", "SH": "sh", "T": "t",
             "TH": "th", "V": "v", "W": "w", "Y": "y", "Z": "z", "ZH": "zh"}


def phonetic(phones: list[str], closed: bool) -> str:
    """'IH0 P IH1 T AH0 M IY0' -> 'ih-pih-tuh-mee' (or 'ih-pit-uh-mee' when
    `closed`: a consonant after a stressed short vowel stays in its syllable)."""
    syllables: list[list[str]] = []
    onset: list[str] = []
    for p in phones:
        base = re.sub(r"\d", "", p)
        if base in VOWEL:
            syllables.append(onset + [p])
            onset = []
        else:
            onset.append(p)
    if not syllables:
        return ""
    syllables[-1] += onset
    if closed:
        for k in range(len(syllables) - 1):
            vowel = syllables[k][-1]
            nxt = syllables[k + 1]
            if vowel.endswith("1") and re.sub(r"\d", "", vowel) in ("AE", "EH", "IH", "AH", "UH", "AA") and \
                    re.sub(r"\d", "", nxt[0]) in CONSONANT:
                syllables[k].append(nxt.pop(0))
    out = []
    for syl in syllables:
        text = ""
        bases = [re.sub(r"\d", "", p) for p in syl]
        for k, base in enumerate(bases):
            if base in VOWEL:
                closed = k + 1 < len(bases)
                starts = k == 0
                if closed and base in CLOSED:
                    text += CLOSED[base]
                elif base == "AY" and not starts:
                    text += "y" if closed or k + 1 == len(bases) else "eye"
                else:
                    text += VOWEL[base]
            else:
                text += CONSONANT[base]
        out.append(text)
    return "-".join(out)


# Short vowels before a consonant in the same syllable read as in "pit", "pet".
CLOSED = {"IH": "i", "EH": "e", "AA": "o", "UH": "u"}


# Common words the old books happen not to use much.
EXTRA_WORDS = {"kernel", "kay", "oss", "way", "sir", "fur", "pit", "toe", "me", "see", "law", "loo", "ten",
               "tent", "hey", "lee", "bull", "seg", "sig", "jill", "raw", "draft", "rye", "high", "per"}


def candidates(word: str, limit_words: int = 3) -> list[str]:
    word = word.lower()
    entries = cmudict().get(word, [])
    freq = frequency()
    found: list[str] = []
    for phones in entries[:3]:
        target = bare(phones)
        # 1. Common words that sound the same ("colonel" -> "kernel").
        for other, others in cmudict().items():
            if other != word and other.isalpha() and (freq[other] >= 1 or other in EXTRA_WORDS) and \
                    any(bare(o) == target for o in others):
                found.append(other)
        # 2. The sound split into two or three common words ("chaos" -> "kay oss").
        index: dict[tuple[str, ...], str] = {}
        for other, others in cmudict().items():
            if other.isalpha() and (len(other) >= 2 or other in ("a", "i")) and (freq[other] >= 5 or other in EXTRA_WORDS):
                for o in others[:1]:
                    key = bare(o)
                    if key not in index or freq[other] > freq[index[key]]:
                        index[key] = other

        def split(rest: tuple[str, ...], depth: int) -> list[list[str]]:
            if not rest:
                return [[]]
            if depth == limit_words:
                return []
            results = []
            for cut in range(1, len(rest) + 1):
                head = rest[:cut]
                if head in index:
                    for tail in split(rest[cut:], depth + 1):
                        results.append([index[head]] + tail)
            return results

        for parts in split(target, 0):
            if len(parts) > 1:
                found.append("-".join(parts))
        # 3. A plain phonetic spelling.
        found.append(phonetic(phones, closed=True))
        found.append(phonetic(phones, closed=False))
        found.append(phonetic(phones, closed=True).replace("-", ""))
    seen = set()
    return [c for c in found if c and c != word and not (c in seen or seen.add(c))]


def replace_word(text: str, word: str, spelling: str) -> str:
    """Whole word, case preserving, as the engine does it."""
    def sub(m: re.Match) -> str:
        found = m.group(0)
        if found.isupper() and len(found) > 1:
            return spelling.upper()
        if found[0].isupper():
            return spelling[0].upper() + spelling[1:]
        return spelling
    return re.sub(rf"(?<!\w){re.escape(word)}(?!\w)", sub, text, flags=re.I)


def heard_right(original_spoken: str, words: list[dict], word: str) -> bool:
    """True when Whisper heard `word` where it stands in the original sentence."""
    ref, found = audit.mismatches(original_spoken, words)
    target = audit.normalize(word)
    if not target:
        return True
    positions = [i for i in range(len(ref)) if ref[i:i + len(target)] == target]
    if not positions:
        return True
    bad = set()
    for m in found:
        if m["kind"] in audit.REAL or m["kind"] == "near-homophone":
            if m["key"].startswith("ins@"):
                continue
            a, b = map(int, m["key"].split("-"))
            bad.update(range(a, b + 1))
    return not any(set(range(p, p + len(target))) & bad for p in positions)


def test_all(plan: dict[str, tuple[list[str], list[str]]], name: str, seeds=SEEDS, voice="Juniper",
             temperature=None) -> dict:
    """plan: word -> (spellings, sentences). Renders each spelling (and the
    word itself) in each sentence with each seed, transcribes, and scores
    against the original sentence. Returns word -> spelling -> score."""
    work = audit.WORK / "respell" / name
    jobs, meta, groups = [], [], {}
    for word, (spellings, sentences) in plan.items():
        for s_index, sentence in enumerate(sentences):
            base_seed = audit.engine_seed(sentence)
            for spelling in [word] + spellings:
                text = sentence if spelling == word else replace_word(sentence, word, spelling)
                for seed in seeds:
                    key = f"{audit._slug(word) or 'x'}--{audit._slug(spelling) or 'x'}-{s_index}-{seed or 'app'}"
                    job = {"key": key, "text": text, "voice": voice, "out": str(work / f"{key}.wav"),
                           "seed": base_seed if seed is None else seed}
                    if temperature is not None:
                        job["temperature"] = temperature
                    jobs.append(job)
                    meta.append((word, spelling, sentence, s_index))
                    groups[job["out"]] = text
    audit.render(jobs)
    heard = audit.transcribe([j["out"] for j in jobs], cache_file=work / "whisper.jsonl", groups=groups)
    spoken = audit.spoken_info([m[2] for m in meta])
    results: dict[str, dict] = {}
    for (word, spelling, sentence, s_index), job in zip(meta, jobs):
        words = heard[job["out"]]["words"]
        reference = spoken[sentence]["prepared"]
        score = results.setdefault(word, {}).setdefault(
            spelling, {"right": 0, "takes": 0, "sentence_errors": 0, "per_sentence": [0] * len(plan[word][1])})
        right = heard_right(reference, words, word)
        score["takes"] += 1
        score["right"] += right
        score["per_sentence"][s_index] += right
        _, found = audit.mismatches(reference, words)
        score["sentence_errors"] += sum(1 for m in found if m["kind"] in audit.REAL)
    return results
