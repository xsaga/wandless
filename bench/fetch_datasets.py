#!/usr/bin/env python3
"""Download third-party dictionaries, frequency lists, and evaluation datasets
inside the benchmark container, reproducing the OLD-README.org evaluation sets."""

import json
import os
import random
import re
import subprocess
import sys
import urllib.parse
import urllib.request
from pathlib import Path

import pyarrow.parquet as pq

USER_AGENT = "SpellcheckBench/1.0 (isolated-container-benchmark)"

LO_BASE = "https://raw.githubusercontent.com/LibreOffice/dictionaries/master/"
FREQ_BASE = "https://raw.githubusercontent.com/hermitdave/FrequencyWords/master/"
WIKI_RAW_URL = (
    "https://en.wikipedia.org/w/index.php"
    "?title=Wikipedia:Lists_of_common_misspellings/For_machines&action=raw"
)
WIKT_API_URL = "https://en.wiktionary.org/w/api.php"
GH_PARQUET_URL = (
    "https://huggingface.co/datasets/chirunder/github_typo_corrections"
    "/resolve/main/data/train-00000-of-00001-aeb59e07ad0a4436.parquet"
)


def download(url: str, dest: Path) -> None:
    print(f"Downloading {url} -> {dest}", flush=True)
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=180) as resp:
        dest.write_bytes(resp.read())


def fetch_json(url: str) -> dict:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=120) as resp:
        return json.loads(resp.read().decode("utf-8"))


def check_words_batch(cmd: list[str], words: list[str]) -> set[str]:
    """Return the subset of WORDS accepted by an ispell -a compatible checker."""
    unique = list(dict.fromkeys(words))
    if not unique:
        return set()
    accepted = set()
    # Chunk to avoid huge memory spikes
    chunk_size = 10000
    for start in range(0, len(unique), chunk_size):
        chunk = unique[start : start + chunk_size]
        inp = "".join(f"^{w}\n" for w in chunk)
        proc = subprocess.run(
            cmd,
            input=inp,
            text=True,
            capture_output=True,
            check=True,
        )
        lines = proc.stdout.splitlines()
        # Skip banner line
        idx = 1 if lines and lines[0].startswith("@(#)") else 0
        w_idx = 0
        while idx < len(lines) and w_idx < len(chunk):
            line = lines[idx]
            idx += 1
            if line == "":
                continue
            # First result line for this word; consume until blank line
            is_ok = line.startswith("*") or line.startswith("+") or line.startswith("-")
            if is_ok:
                accepted.add(chunk[w_idx])
            while idx < len(lines) and lines[idx] != "":
                idx += 1
            if idx < len(lines) and lines[idx] == "":
                idx += 1
            w_idx += 1
    return accepted


def levenshtein(a: str, b: str) -> int:
    if a == b:
        return 0
    la, lb = len(a), len(b)
    if abs(la - lb) > 3:
        return abs(la - lb)
    prev = list(range(lb + 1))
    for i, ca in enumerate(a, 1):
        curr = [i] + [0] * lb
        for j, cb in enumerate(b, 1):
            cost = 0 if ca == cb else 1
            curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
        prev = curr
    return prev[lb]


def write_tsv(path: Path, pairs: list[tuple[str, str]]) -> None:
    with path.open("w", encoding="utf-8") as f:
        for wrong, right in pairs:
            f.write(f"{wrong}\t{right}\n")
    print(f"Wrote {len(pairs)} pairs to {path}", flush=True)


def build_wikipedia_sets(
    raw_path: Path, datasets_dir: Path, hunspell_en: list[str], aspell_en: list[str]
) -> None:
    raw = raw_path.read_text(encoding="utf-8")
    candidates = []
    seen_wrong = set()
    for line in raw.splitlines():
        line = line.strip()
        if "->" not in line:
            continue
        wrong, right = line.split("->", 1)
        wrong = wrong.strip()
        right = right.strip()
        # Single correction only
        if "," in right or " " in right or " " in wrong:
            continue
        if not (wrong.isalpha() and right.isalpha()):
            continue
        if wrong == right or wrong in seen_wrong:
            continue
        seen_wrong.add(wrong)
        candidates.append((wrong, right))

    wrongs = [w for w, _ in candidates]
    rights = [r for _, r in candidates]
    ok_h_right = check_words_batch(hunspell_en, rights)
    ok_a_right = check_words_batch(aspell_en, rights)
    ok_h_wrong = check_words_batch(hunspell_en, wrongs)

    valid = [
        (w, r)
        for w, r in candidates
        if r in ok_h_right and r in ok_a_right and w not in ok_h_wrong
    ]
    rng = random.Random(42)
    rng.shuffle(valid)
    write_tsv(datasets_dir / "en_dev.tsv", valid[:300])
    write_tsv(datasets_dir / "en_test.tsv", valid[300:600])
    print(f"Wikipedia valid pool: {len(valid)}", flush=True)


def build_wiktionary_es(
    datasets_dir: Path, hunspell_es: list[str], aspell_es: list[str]
) -> None:
    titles = []
    cmcontinue = None
    while True:
        params = {
            "action": "query",
            "list": "categorymembers",
            "cmtitle": "Category:Spanish_misspellings",
            "cmlimit": "500",
            "cmnamespace": "0",
            "format": "json",
        }
        if cmcontinue:
            params["cmcontinue"] = cmcontinue
        url = f"{WIKT_API_URL}?{urllib.parse.urlencode(params)}"
        data = fetch_json(url)
        for m in data.get("query", {}).get("categorymembers", []):
            titles.append(m["title"])
        cmcontinue = data.get("continue", {}).get("cmcontinue")
        if not cmcontinue:
            break
    print(f"Wiktionary Category:Spanish_misspellings pages: {len(titles)}", flush=True)

    pat = re.compile(r"\{\{\s*misspelling of\s*\|\s*es\s*\|\s*([^|}\n#]+)", re.IGNORECASE)
    candidates = []
    for start in range(0, len(titles), 50):
        batch = titles[start : start + 50]
        params = {
            "action": "query",
            "prop": "revisions",
            "rvprop": "content",
            "rvslots": "main",
            "titles": "|".join(batch),
            "format": "json",
        }
        url = f"{WIKT_API_URL}?{urllib.parse.urlencode(params)}"
        data = fetch_json(url)
        pages = data.get("query", {}).get("pages", {})
        for page in pages.values():
            title = page.get("title", "").strip()
            if not title or " " in title or not title.isalpha():
                continue
            revs = page.get("revisions", [])
            if not revs:
                continue
            content = revs[0].get("slots", {}).get("main", {}).get("*", "")
            m = pat.search(content)
            if not m:
                continue
            target = m.group(1).strip()
            # Handle optional alt/link markup
            target = target.replace("[[", "").replace("]]", "").strip()
            if not target or " " in target or not target.isalpha():
                continue
            if title == target:
                continue
            candidates.append((title, target))

    # Deduplicate and sort for determinism
    candidates = sorted(dict.fromkeys(candidates))
    rights = [r for _, r in candidates]
    ok_h_right = check_words_batch(hunspell_es, rights)
    ok_a_right = check_words_batch(aspell_es, rights)
    # Note: misspelling is NOT required to be rejected by hunspell here!
    valid = [(w, r) for w, r in candidates if r in ok_h_right and r in ok_a_right]
    write_tsv(datasets_dir / "es_wikt.tsv", valid)


def build_synthetic_es(
    freq_es_path: Path, datasets_dir: Path, hunspell_es: list[str], aspell_es: list[str]
) -> None:
    words = []
    with freq_es_path.open("r", encoding="utf-8") as f:
        for line in f:
            parts = line.strip().split()
            if not parts:
                continue
            w = parts[0]
            if len(w) >= 4 and w.isalpha() and w.islower():
                words.append(w)
            if len(words) >= 15000:
                break

    ok_h = check_words_batch(hunspell_es, words)
    ok_a = check_words_batch(aspell_es, words)
    pool = [w for w in words if w in ok_h and w in ok_a]
    accent_map = {"á": "a", "é": "e", "í": "i", "ó": "o", "ú": "u", "ü": "u"}
    accent_pool = [w for w in pool if any(c in accent_map for c in w)]

    sound_rules = [
        ("b", "v"), ("v", "b"),
        ("ll", "y"), ("y", "ll"),
        ("c", "z"), ("z", "c"),
        ("c", "s"), ("s", "c"),
        ("s", "z"), ("z", "s"),
        ("g", "j"), ("j", "g"),
        ("x", "s"), ("s", "x"),
        ("rr", "r"), ("r", "rr"),
        ("mb", "nb"), ("mp", "np"),
        ("h", ""),
    ]
    rows = ["qwertyuiop", "asdfghjklñ", "zxcvbnm"]
    neighbors: dict[str, list[str]] = {}
    pos_map = {}
    for r_i, row in enumerate(rows):
        for c_i, ch in enumerate(row):
            pos_map[ch] = (r_i, c_i)
    for ch, (r_i, c_i) in pos_map.items():
        nb = []
        for ch2, (r2, c2) in pos_map.items():
            if ch2 == ch:
                continue
            if abs(r_i - r2) == 0 and abs(c_i - c2) == 1:
                nb.append(ch2)
            elif abs(r_i - r2) == 1 and -1 <= (c2 - c_i) <= 1:
                nb.append(ch2)
        neighbors[ch] = nb

    def drop_accent(w: str, rng: random.Random) -> str | None:
        idxs = [i for i, c in enumerate(w) if c in accent_map]
        if not idxs:
            return None
        i = rng.choice(idxs)
        return w[:i] + accent_map[w[i]] + w[i + 1 :]

    def sound_err(w: str, rng: random.Random) -> str | None:
        opts = []
        for src, dst in sound_rules:
            start = 0
            while True:
                pos = w.find(src, start)
                if pos == -1:
                    break
                opts.append((pos, len(src), dst))
                start = pos + 1
        # Also adding a silent leading h before a vowel
        if w and w[0] in "aeiouáéíóú":
            opts.append((0, 0, "h"))
        if not opts:
            return None
        pos, ln, dst = rng.choice(opts)
        return w[:pos] + dst + w[pos + ln :]

    def typo_err(w: str, rng: random.Random) -> str | None:
        if len(w) < 3:
            return None
        kind = rng.choice(["swap", "missing", "extra", "doubled", "neighbor"])
        if kind == "swap":
            i = rng.randrange(len(w) - 1)
            if w[i] == w[i + 1]:
                return None
            return w[:i] + w[i + 1] + w[i] + w[i + 2 :]
        if kind == "missing":
            i = rng.randrange(len(w))
            return w[:i] + w[i + 1 :]
        if kind == "doubled":
            i = rng.randrange(len(w))
            return w[:i] + w[i] + w[i:]
        if kind == "extra":
            i = rng.randrange(len(w))
            base = accent_map.get(w[i], w[i])
            nbs = neighbors.get(base)
            if not nbs:
                return None
            return w[:i] + rng.choice(nbs) + w[i:]
        # neighbor
        idxs = [i for i, c in enumerate(w) if accent_map.get(c, c) in neighbors]
        if not idxs:
            return None
        i = rng.choice(idxs)
        base = accent_map.get(w[i], w[i])
        return w[:i] + rng.choice(neighbors[base]) + w[i + 1 :]

    def make_split(seed: int, count: int) -> list[tuple[str, str]]:
        rng = random.Random(seed)
        raw_pairs = []
        used_rights = set()
        # Oversample then filter out hunspell-accepted misspellings
        while len(raw_pairs) < count * 3:
            r = rng.random()
            if r < 0.30:
                w = rng.choice(accent_pool)
                m = drop_accent(w, rng)
            elif r < 0.55:
                w = rng.choice(pool)
                m = sound_err(w, rng)
            elif r < 0.85:
                w = rng.choice(pool)
                m = typo_err(w, rng)
            else:
                w = rng.choice(pool)
                ops = [drop_accent, sound_err, typo_err]
                rng.shuffle(ops)
                m = w
                applied = 0
                for op in ops:
                    m2 = op(m, rng)
                    if m2 and m2 != m:
                        m = m2
                        applied += 1
                    if applied == 2:
                        break
                if applied < 2:
                    m = None
            if m and m != w and len(m) >= 3 and m.isalpha() and w not in used_rights:
                used_rights.add(w)
                raw_pairs.append((m, w))

        ok_h_wrong = check_words_batch(hunspell_es, [m for m, _ in raw_pairs])
        filtered = [(m, w) for m, w in raw_pairs if m not in ok_h_wrong]
        return filtered[:count]

    write_tsv(datasets_dir / "es_dev.tsv", make_split(101, 300))
    write_tsv(datasets_dir / "es_test.tsv", make_split(202, 300))


def build_github_typo_sets(
    parquet_path: Path,
    datasets_dir: Path,
    hunspell_en: list[str],
    aspell_en: list[str],
    hunspell_es: list[str],
    aspell_es: list[str],
) -> None:
    table = pq.read_table(parquet_path, columns=["text", "correction"])
    texts = table["text"].to_pylist()
    corrs = table["correction"].to_pylist()

    word_re = re.compile(r"[A-Za-zÀ-ÖØ-öø-ÿ]+")
    es_func = {
        "de", "que", "la", "el", "en", "los", "las", "del", "por", "con",
        "para", "una", "como", "pero", "más", "sus", "esta", "este", "son",
        "muy", "sin", "sobre", "también", "cuando", "donde", "porque", "entre",
        "puede", "desde", "todos", "está", "están", "hacer", "cada",
    }
    en_func = {
        "the", "and", "of", "to", "in", "is", "for", "that", "with", "on",
        "are", "this", "from", "have", "not", "be", "will", "can", "was",
        "were", "your", "you", "which", "their", "should", "would", "when",
        "does", "into", "been", "only", "there", "these", "used",
    }

    def clean_word(w: str) -> bool:
        if len(w) < 3 or not w.isalpha():
            return False
        # No internal capitals (allow lowercase or Initcap only)
        return w[1:].islower()

    en_cands: list[tuple[str, str]] = []
    es_cands: list[tuple[str, str]] = []
    seen_en = set()
    seen_es = set()

    for t, c in zip(texts, corrs):
        if not t or not c or t == c:
            continue
        wt = word_re.findall(t)
        wc = word_re.findall(c)
        if len(wt) != len(wc):
            continue
        diffs = [(a, b) for a, b in zip(wt, wc) if a != b]
        if len(diffs) != 1:
            continue
        wrong, right = diffs[0]
        if not (clean_word(wrong) and clean_word(right)):
            continue
        if wrong.lower() == right.lower():
            continue
        if levenshtein(wrong.lower(), right.lower()) > 3:
            continue

        lows = [w.lower() for w in wc]
        es_n = sum(1 for w in lows if w in es_func)
        en_n = sum(1 for w in lows if w in en_func)
        if es_n >= 2 and es_n > en_n * 2:
            key = (wrong, right)
            if key not in seen_es:
                seen_es.add(key)
                es_cands.append(key)
        elif en_n >= 2 and en_n > es_n * 2:
            key = (wrong, right)
            if key not in seen_en:
                seen_en.add(key)
                en_cands.append(key)

    print(
        f"GitHub Typo candidates before dict filter: en={len(en_cands)}, es={len(es_cands)}",
        flush=True,
    )

    # Filter Spanish
    ok_h_es_r = check_words_batch(hunspell_es, [r for _, r in es_cands])
    ok_a_es_r = check_words_batch(aspell_es, [r for _, r in es_cands])
    ok_h_es_w = check_words_batch(hunspell_es, [w for w, _ in es_cands])
    es_valid = [
        (w, r)
        for w, r in es_cands
        if r in ok_h_es_r and r in ok_a_es_r and w not in ok_h_es_w
    ]
    # Deduplicate by wrong word
    es_dedup = []
    seen_w = set()
    for w, r in es_valid:
        if w not in seen_w:
            seen_w.add(w)
            es_dedup.append((w, r))
    rng_es = random.Random(42)
    rng_es.shuffle(es_dedup)
    print(f"GitHub Typo valid es pool: {len(es_dedup)}", flush=True)
    write_tsv(datasets_dir / "es_gh.tsv", es_dedup[:130] if len(es_dedup) >= 130 else es_dedup)

    # Filter English (sample down to 5000 before batch-checking if huge, or check all)
    rng_en = random.Random(42)
    rng_en.shuffle(en_cands)
    en_sample = en_cands[:10000]
    ok_h_en_r = check_words_batch(hunspell_en, [r for _, r in en_sample])
    ok_a_en_r = check_words_batch(aspell_en, [r for _, r in en_sample])
    ok_h_en_w = check_words_batch(hunspell_en, [w for w, _ in en_sample])
    en_dedup = []
    seen_w = set()
    for w, r in en_sample:
        if r in ok_h_en_r and r in ok_a_en_r and w not in ok_h_en_w and w not in seen_w:
            seen_w.add(w)
            en_dedup.append((w, r))
    print(f"GitHub Typo valid en sample pool: {len(en_dedup)}", flush=True)
    write_tsv(datasets_dir / "en_gh1.tsv", en_dedup[:300])
    write_tsv(datasets_dir / "en_gh2.tsv", en_dedup[300:600])


def build_stress_nonwords(
    freq_path: Path,
    out_path: Path,
    hunspell_cmd: list[str],
    aspell_cmd: list[str],
    seed: int,
    count: int = 100,
) -> None:
    """Generate deterministic long/tricky non-words (length 8-16, 2-4 edits from
    real words or pseudo-words) that stress worst-case fallback suggestion paths."""
    rng = random.Random(seed)
    long_words = []
    with freq_path.open("r", encoding="utf-8") as f:
        for line in f:
            parts = line.strip().split()
            if not parts:
                continue
            w = parts[0]
            if 8 <= len(w) <= 15 and w.isalpha() and w.islower():
                long_words.append(w)
            if len(long_words) >= 4000:
                break

    alphabet = "abcdefghijklmnopqrstuvwxyz"
    candidates: list[str] = []
    seen = set()

    # Half: real long words corrupted with 2-3 random edits (often misses edit-1)
    while len(candidates) < count * 2 and long_words:
        w = rng.choice(long_words)
        s = list(w)
        n_edits = rng.choice([2, 3])
        for _ in range(n_edits):
            op = rng.choice(["sub", "del", "ins", "swap"])
            if op == "sub" and s:
                s[rng.randrange(len(s))] = rng.choice(alphabet)
            elif op == "del" and len(s) > 7:
                s.pop(rng.randrange(len(s)))
            elif op == "ins" and len(s) < 16:
                s.insert(rng.randrange(len(s) + 1), rng.choice(alphabet))
            elif op == "swap" and len(s) >= 2:
                i = rng.randrange(len(s) - 1)
                s[i], s[i + 1] = s[i + 1], s[i]
        m = "".join(s)
        if m != w and 8 <= len(m) <= 16 and m not in seen:
            seen.add(m)
            candidates.append(m)

    # Half: pronounceable gibberish (triggers full fallback with zero close matches)
    syllables = [
        "ba", "ce", "di", "fo", "gu", "ha", "ji", "ko", "la", "me", "ni", "po",
        "qu", "ra", "se", "ti", "vu", "xa", "zo", "bra", "cle", "dri", "flo",
        "gra", "ple", "str", "tri", "ver", "mon", "tal", "ren", "kal", "zor",
    ]
    while len(candidates) < count * 4:
        m = "".join(rng.choices(syllables, k=rng.randint(4, 6)))[: rng.randint(9, 15)]
        if m not in seen:
            seen.add(m)
            candidates.append(m)

    ok_h = check_words_batch(hunspell_cmd, candidates)
    ok_a = check_words_batch(aspell_cmd, candidates)
    bad = [w for w in candidates if w not in ok_h and w not in ok_a]
    # Take half corrupted real words + half gibberish
    corrupted = bad[: count // 2]
    gibberish = [w for w in bad[count // 2 :] if w not in set(corrupted)][-(count - len(corrupted)) :]
    selected = corrupted + gibberish
    write_tsv(out_path, [(w, w) for w in selected[:count]])


def main() -> None:
    data_dir = Path(sys.argv[1])
    dicts_dir = data_dir / "dicts"
    raw_dir = data_dir / "raw"
    datasets_dir = data_dir / "datasets"
    for d in (dicts_dir, raw_dir, datasets_dir):
        d.mkdir(parents=True, exist_ok=True)

    # 1. LibreOffice dictionaries
    for name, path in [("en_US", "en/en_US"), ("es_ES", "es/es_ES")]:
        for ext in (".aff", ".dic"):
            download(LO_BASE + path + ext, dicts_dir / (name + ext))

    # 2. FrequencyWords
    download(FREQ_BASE + "content/2018/en/en_50k.txt", dicts_dir / "freq-en.txt")
    download(FREQ_BASE + "content/2018/es/es_50k.txt", dicts_dir / "freq-es.txt")

    # 3. Raw datasets
    wiki_raw = raw_dir / "wikipedia_misspellings.txt"
    download(WIKI_RAW_URL, wiki_raw)

    gh_parquet = raw_dir / "github_typo_corrections.parquet"
    download(GH_PARQUET_URL, gh_parquet)

    hunspell_en = ["hunspell", "-a", "-i", "utf-8", "-d", str(dicts_dir / "en_US")]
    aspell_en = ["aspell", "-a", "--lang=en", "--encoding=utf-8"]
    hunspell_es = ["hunspell", "-a", "-i", "utf-8", "-d", str(dicts_dir / "es_ES")]
    aspell_es = ["aspell", "-a", "--lang=es", "--encoding=utf-8"]

    # 4. Build evaluation TSVs
    build_wikipedia_sets(wiki_raw, datasets_dir, hunspell_en, aspell_en)
    build_wiktionary_es(datasets_dir, hunspell_es, aspell_es)
    build_synthetic_es(dicts_dir / "freq-es.txt", datasets_dir, hunspell_es, aspell_es)
    build_github_typo_sets(
        gh_parquet, datasets_dir, hunspell_en, aspell_en, hunspell_es, aspell_es
    )
    build_stress_nonwords(
        dicts_dir / "freq-en.txt", datasets_dir / "stress_en.tsv", hunspell_en, aspell_en, seed=777
    )
    build_stress_nonwords(
        dicts_dir / "freq-es.txt", datasets_dir / "stress_es.tsv", hunspell_es, aspell_es, seed=888
    )

    # Remove huge raw parquet to keep container image small
    gh_parquet.unlink(missing_ok=True)
    print("All benchmark datasets ready.", flush=True)


if __name__ == "__main__":
    main()
