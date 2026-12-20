#!/usr/bin/env python3
"""Isolated, modular benchmark suite for wandless inside a rootless Podman container.

Separates accuracy evaluation from performance experiments and emits Org-mode
tables so every section answers one clear question with complete, directly
comparable measurements.

Experiments (selectable via --only):
  accuracy     - Experiment 1: Single & combined-dictionary detection/ranking accuracy
  suggest-perf - Experiment 2: Suggestion batch throughput & per-word latency (p50/p95/p99/max)
  valid-perf   - Experiment 3: Valid-word prose checking throughput (doc scan & unique cold)
  flyspell     - Experiment 4: End-to-end Emacs flyspell-buffer (aspell, hunspell, wandless)
  lifecycle    - Experiment 5: Compile time, cache size, cache load, lazy index+freq init
  profile      - Experiment 6: Deterministic ELP profiling & Bloom filter pass-rate
"""

import argparse
import datetime
import json
import os
import platform
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

BENCH_DIR = Path(__file__).resolve().parent
ALL_EXPERIMENTS = [
    "accuracy",
    "suggest-perf",
    "valid-perf",
    "flyspell",
    "lifecycle",
    "profile",
]


def load_tsv(path: Path) -> list[tuple[str, str]]:
    pairs = []
    with path.open("r", encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\n")
            if not line:
                continue
            w, r = line.split("\t", 1)
            pairs.append((w, r))
    return pairs


def parse_ispell_output(text: str, n_expected: int) -> list[tuple[bool, list[str]]]:
    lines = text.splitlines()
    idx = 1 if lines and lines[0].startswith("@(#)") else 0
    results = []
    while idx < len(lines) and len(results) < n_expected:
        line = lines[idx]
        idx += 1
        if line == "":
            continue
        if line[0] in ("*", "+", "-"):
            results.append((False, []))
        elif line[0] in ("&", "?"):
            colon = line.find(": ")
            sugg = [s.strip() for s in line[colon + 2 :].split(",")] if colon != -1 else []
            results.append((True, sugg))
        elif line[0] == "#":
            results.append((True, []))
        else:
            results.append((False, []))
        while idx < len(lines) and lines[idx] != "":
            idx += 1
        if idx < len(lines) and lines[idx] == "":
            idx += 1
    return results


def score(pairs: list[tuple[str, str]], results: list[tuple[bool, list[str]]]) -> dict:
    assert len(pairs) == len(results), f"Mismatch: {len(pairs)} pairs vs {len(results)} results"
    n = len(pairs)
    detect = top1 = top3 = top5 = any_hit = 0
    for (_, right), (wrong_flag, suggs) in zip(pairs, results):
        if wrong_flag:
            detect += 1
            if suggs:
                if suggs[0] == right:
                    top1 += 1
                if right in suggs[:3]:
                    top3 += 1
                if right in suggs[:5]:
                    top5 += 1
                if right in suggs:
                    any_hit += 1
    pct = lambda k: round(100.0 * k / n, 1) if n else 0.0
    return {
        "n": n,
        "detect": pct(detect),
        "top1": pct(top1),
        "top3": pct(top3),
        "top5": pct(top5),
        "any": pct(any_hit),
    }


def percentile(sorted_vals: list[float], p: float) -> float:
    if not sorted_vals:
        return 0.0
    idx = min(len(sorted_vals) - 1, max(0, int(p * (len(sorted_vals) - 1))))
    return sorted_vals[idx]


def run_external_batch(cmd: list[str], words: list[str], runs: int) -> tuple[str, float]:
    """Batch throughput (ms/word, median of RUNS) for aspell/hunspell after 1-word warmup."""
    timings = []
    last_out = ""
    payload = "".join(f"^{w}\n" for w in words).encode("utf-8")

    for _ in range(runs):
        proc = subprocess.Popen(
            cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL
        )
        assert proc.stdin and proc.stdout
        banner = proc.stdout.readline()
        proc.stdin.write(b"^warmupwordxyz\n")
        proc.stdin.flush()
        while True:
            line = proc.stdout.readline()
            if not line or line in (b"\n", b"\r\n"):
                break

        def writer():
            proc.stdin.write(payload)
            proc.stdin.flush()
            proc.stdin.close()

        t0 = time.perf_counter()
        th = threading.Thread(target=writer)
        th.start()
        out_bytes = proc.stdout.read()
        t1 = time.perf_counter()
        th.join()
        proc.wait()
        timings.append((t1 - t0) * 1000.0 / max(1, len(words)))
        last_out = banner.decode("utf-8", errors="replace") + out_bytes.decode("utf-8", errors="replace")

    timings.sort()
    return last_out, timings[len(timings) // 2]


def run_external_per_word(cmd: list[str], words: list[str]) -> dict:
    """Interactive per-word latency distribution (p50, p95, p99, max ms) over a live pipe."""
    proc = subprocess.Popen(
        cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL
    )
    assert proc.stdin and proc.stdout
    proc.stdout.readline()  # banner
    proc.stdin.write(b"^warmupwordxyz\n")
    proc.stdin.flush()
    while True:
        line = proc.stdout.readline()
        if not line or line in (b"\n", b"\r\n"):
            break

    per_word = []
    for w in words:
        t0 = time.perf_counter()
        proc.stdin.write(f"^{w}\n".encode("utf-8"))
        proc.stdin.flush()
        while True:
            line = proc.stdout.readline()
            if not line or line in (b"\n", b"\r\n"):
                break
        per_word.append((time.perf_counter() - t0) * 1000.0)

    proc.stdin.close()
    proc.wait()
    per_word.sort()
    return {
        "p50_ms": percentile(per_word, 0.50),
        "p95_ms": percentile(per_word, 0.95),
        "p99_ms": percentile(per_word, 0.99),
        "max_ms": per_word[-1] if per_word else 0.0,
    }


def run_emacs_json(load_file: Path, expr: str) -> dict:
    cmd = [
        "emacs", "-Q", "--batch",
        "-l", str(load_file),
        "-l", str(BENCH_DIR / "bench_emacs.el"),
        "--eval", expr,
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        sys.stderr.write(f"Emacs failed ({proc.returncode}): {expr}\n")
        sys.stderr.write(proc.stderr)
        sys.exit(proc.returncode)
    lines = [l for l in proc.stdout.splitlines() if l.strip()]
    return json.loads(lines[-1])


def org_table(headers: list[str], rows: list[list[str]], align_right: set[int]) -> str:
    widths = [len(h) for h in headers]
    for r in rows:
        for i, cell in enumerate(r):
            widths[i] = max(widths[i], len(cell))

    def fmt_row(cells: list[str]) -> str:
        parts = []
        for i, c in enumerate(cells):
            parts.append(c.rjust(widths[i]) if i in align_right else c.ljust(widths[i]))
        return "| " + " | ".join(parts) + " |"

    rule = "|-" + "-+-".join("-" * w for w in widths) + "-|"
    lines = [fmt_row(headers), rule]
    lines.extend(fmt_row(r) for r in rows)
    return "\n".join(lines)


def get_env_info() -> dict:
    arch = platform.machine()
    cpu_model = "unknown"
    cpu_cores = None
    logical_cpus = os.cpu_count()
    if Path("/proc/cpuinfo").exists():
        for line in Path("/proc/cpuinfo").read_text().splitlines():
            if cpu_model == "unknown" and line.startswith("model name"):
                cpu_model = line.split(":", 1)[1].strip()
            elif cpu_cores is None and line.startswith("cpu cores"):
                try:
                    cpu_cores = int(line.split(":", 1)[1].strip())
                except ValueError:
                    pass

    ram_gib = "unknown"
    if Path("/proc/meminfo").exists():
        for line in Path("/proc/meminfo").read_text().splitlines():
            if line.startswith("MemTotal:"):
                kb = int(line.split()[1])
                ram_gib = f"{round(kb / (1024 * 1024))} GiB"
                break

    emacs_ver = subprocess.check_output(["emacs", "--version"], text=True).splitlines()[0]
    aspell_ver = subprocess.check_output(["aspell", "--version"], text=True).splitlines()[0]
    hunspell_ver = subprocess.check_output(["hunspell", "--version"], text=True).splitlines()[0]
    native_comp = subprocess.check_output(
        [
            "emacs", "-Q", "--batch", "--eval",
            '(princ (if (and (fboundp \'native-comp-available-p) (native-comp-available-p)) "yes" "no"))',
        ],
        text=True,
    ).strip()

    cores_desc = (
        f"{cpu_cores} cores / {logical_cpus} threads"
        if cpu_cores and logical_cpus
        else (f"{logical_cpus} logical CPUs" if logical_cpus else "unknown")
    )
    return {
        "date_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d"),
        "arch": arch,
        "cpu": cpu_model,
        "cores": cores_desc,
        "ram": ram_gib,
        "emacs": emacs_ver,
        "native_comp": native_comp == "yes",
        "aspell": aspell_ver,
        "hunspell": hunspell_ver,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="wandless isolated benchmark suite")
    parser.add_argument("--data-dir", required=True)
    parser.add_argument("--repo-dir", required=True)
    parser.add_argument("--runs", type=int, default=5, help="Repetitions for median timings")
    parser.add_argument(
        "--only",
        default=",".join(ALL_EXPERIMENTS),
        help=f"Comma-separated experiments from: {', '.join(ALL_EXPERIMENTS)}",
    )
    parser.add_argument("--skip-interpreted", action="store_true")
    parser.add_argument("--title", default="Baseline", help="Top-level Org heading title")
    parser.add_argument("--json-out", help="Optional path inside container to save JSON results")
    parser.add_argument("--org-out", help="Optional path inside container to save Org-mode report")
    args = parser.parse_args()

    selected = [x.strip() for x in args.only.split(",") if x.strip()]
    for s in selected:
        if s not in ALL_EXPERIMENTS:
            parser.error(f"Unknown experiment '{s}'. Valid: {', '.join(ALL_EXPERIMENTS)}")

    data_dir = Path(args.data_dir)
    repo_dir = Path(args.repo_dir)
    datasets_dir = data_dir / "datasets"

    env = get_env_info()
    report_data: dict = {"env": env, "runs": args.runs, "experiments": {}}
    org_parts: list[str] = []

    def emit(text: str = "") -> None:
        print(text, flush=True)
        org_parts.append(text)

    emit("#+TITLE: wandless Benchmarks")
    emit()
    emit(f"* {args.title} ({env['date_utc']})")
    emit()
    emit("** Environment")
    emit()
    emit(f"- *Architecture:* {env['arch']}")
    emit(f"- *CPU:* {env['cpu']} ({env['cores']})")
    emit(f"- *RAM:* {env['ram']}")
    emit(f"- *Emacs:* {env['emacs']} (native-comp: {'yes' if env['native_comp'] else 'no'})")
    emit(f"- *Aspell:* {env['aspell']}")
    emit(f"- *Hunspell:* {env['hunspell']}")
    emit(f"- *Timed repetitions:* {args.runs} (medians reported)")
    emit()

    with tempfile.TemporaryDirectory(prefix="wandless-bench-") as tmp:
        tmp_path = Path(tmp)
        work_dicts = tmp_path / "dicts"
        shutil.copytree(data_dir / "dicts", work_dicts)

        src_el = repo_dir / "wandless.el"
        dst_el = tmp_path / "wandless.el"
        shutil.copy2(src_el, dst_el)

        # Byte-compile wandless.el
        subprocess.run(
            ["emacs", "-Q", "--batch", "-f", "batch-byte-compile", str(dst_el)],
            check=True, capture_output=True, text=True,
        )
        elc_file = tmp_path / "wandless.elc"

        # Native-compile wandless.el (if supported)
        eln_file = None
        if env["native_comp"]:
            candidate_eln = tmp_path / "wandless.eln"
            res_nc = subprocess.run(
                ["emacs", "-Q", "--batch", "--eval", f'(native-compile "{dst_el}" "{candidate_eln}")'],
                capture_output=True, text=True,
            )
            if res_nc.returncode == 0 and candidate_eln.exists():
                eln_file = candidate_eln

        def ensure_caches() -> None:
            for dname in ("en_US", "es_ES"):
                if not (work_dicts / f"{dname}.wandless").exists():
                    run_emacs_json(elc_file, f'(bench-lifecycle "{work_dicts}/" "{dname}" 1 1)')

        word_files: dict[str, Path] = {}
        pair_cache: dict[str, list[tuple[str, str]]] = {}

        def get_dataset(ds_name: str) -> tuple[list[tuple[str, str]], Path]:
            if ds_name not in pair_cache:
                pairs = load_tsv(datasets_dir / f"{ds_name}.tsv")
                pair_cache[ds_name] = pairs
                wf = tmp_path / f"{ds_name}_words.txt"
                wf.write_text("".join(f"^{w}\n" for w, _ in pairs), encoding="utf-8")
                word_files[ds_name] = wf
            return pair_cache[ds_name], word_files[ds_name]

        # ------------------------------------------------------------------
        # Experiment 1: Accuracy (Quality)
        # ------------------------------------------------------------------
        if "accuracy" in selected:
            ensure_caches()
            emit("** Experiment 1 — Suggestion Accuracy (Quality)")
            emit()
            emit(
                "/Question: How accurately does =wandless= detect misspellings (=detect=) and "
                "rank the right correction (=top1= / =top3= / =top5= / =any= in suggestion list) "
                "compared to =aspell= and =hunspell=?/"
            )
            emit()

            single_specs = [
                ("es_gh", "es_ES", "es", True),
                ("en_gh2", "en_US", "en", True),
                ("es_wikt", "es_ES", "es", False),
                ("en_gh1", "en_US", "en", False),
                ("en_test", "en_US", "en", False),
                ("es_test", "es_ES", "es", False),
            ]
            acc_rows = []
            acc_json = {"single": [], "combined": []}

            for ds_name, dict_name, aspell_lang, include_nofreq in single_specs:
                pairs, wf = get_dataset(ds_name)
                words = [w for w, _ in pairs]
                ds_label = f"={ds_name}= ({len(pairs)})"

                asp_cmd = ["aspell", "-a", f"--lang={aspell_lang}", "--encoding=utf-8"]
                asp_out, _ = run_external_batch(asp_cmd, words, runs=1)
                asp_sc = score(pairs, parse_ispell_output(asp_out, len(pairs)))

                hun_cmd = ["hunspell", "-a", "-i", "utf-8", "-d", str(work_dicts / dict_name)]
                hun_out, _ = run_external_batch(hun_cmd, words, runs=1)
                hun_sc = score(pairs, parse_ispell_output(hun_out, len(pairs)))

                wl_out_file = tmp_path / f"acc_{ds_name}_wl.out"
                run_emacs_json(
                    elc_file,
                    f'(bench-eval-dataset "{work_dicts}/" "{dict_name}" "{wf}" "{wl_out_file}" 0.8 1)',
                )
                wl_sc = score(pairs, parse_ispell_output(wl_out_file.read_text(encoding="utf-8"), len(pairs)))

                entries = [("aspell", asp_sc), ("hunspell", hun_sc), ("wandless", wl_sc)]
                if include_nofreq:
                    wl_nf_file = tmp_path / f"acc_{ds_name}_wlnf.out"
                    run_emacs_json(
                        elc_file,
                        f'(bench-eval-dataset "{work_dicts}/" "{dict_name}" "{wf}" "{wl_nf_file}" 0.0 1)',
                    )
                    wl_nf_sc = score(
                        pairs, parse_ispell_output(wl_nf_file.read_text(encoding="utf-8"), len(pairs))
                    )
                    entries.append(("wandless (no freq)", wl_nf_sc))

                for idx_e, (cname, sc) in enumerate(entries):
                    acc_rows.append([
                        ds_label if idx_e == 0 else "",
                        cname,
                        f"{sc['detect']:.1f}",
                        f"{sc['top1']:.1f}",
                        f"{sc['top3']:.1f}",
                        f"{sc['top5']:.1f}",
                        f"{sc['any']:.1f}",
                    ])
                    acc_json["single"].append({"dataset": ds_name, "checker": cname, **sc})

            emit("*** 1a. Single-Dictionary Accuracy")
            emit()
            emit(org_table(
                ["Dataset (N)", "Checker", "detect %", "top1 %", "top3 %", "top5 %", "any %"],
                acc_rows,
                {2, 3, 4, 5, 6},
            ))
            emit()

            comb_rows = []
            hun_comb_d = f"{work_dicts / 'es_ES'},{work_dicts / 'en_US'}"
            for ds_name, base_dict in [("es_gh", "es_ES"), ("es_wikt", "es_ES"), ("en_gh2", "en_US")]:
                pairs, wf = get_dataset(ds_name)
                words = [w for w, _ in pairs]
                ds_label = f"={ds_name}= ({len(pairs)})"
                row_entries: list[tuple[str, str, dict]] = []

                # hunspell single & bilingual
                for dspec, dpath in [(base_dict, str(work_dicts / base_dict)), ("es_ES,en_US", hun_comb_d)]:
                    h_cmd = ["hunspell", "-a", "-i", "utf-8", "-d", dpath]
                    h_out, _ = run_external_batch(h_cmd, words, runs=1)
                    row_entries.append(("hunspell", dspec, score(pairs, parse_ispell_output(h_out, len(pairs)))))

                # wandless single & bilingual
                for idx_d, dspec in enumerate([base_dict, "es_ES,en_US"]):
                    out_f = tmp_path / f"acc_comb_{ds_name}_{idx_d}.out"
                    run_emacs_json(
                        elc_file,
                        f'(bench-eval-dataset "{work_dicts}/" "{dspec}" "{wf}" "{out_f}" 0.8 1)',
                    )
                    row_entries.append((
                        "wandless",
                        dspec,
                        score(pairs, parse_ispell_output(out_f.read_text(encoding="utf-8"), len(pairs))),
                    ))

                for idx_r, (cname, dspec, sc) in enumerate(row_entries):
                    comb_rows.append([
                        ds_label if idx_r == 0 else "",
                        cname,
                        f"={dspec}=",
                        f"{sc['detect']:.1f}",
                        f"{sc['top1']:.1f}",
                        f"{sc['top3']:.1f}",
                        f"{sc['top5']:.1f}",
                        f"{sc['any']:.1f}",
                    ])
                    acc_json["combined"].append({"dataset": ds_name, "checker": cname, "dict": dspec, **sc})

            emit("*** 1b. Combined-Dictionary Accuracy (=es_ES,en_US= vs Single)")
            emit()
            emit(org_table(
                ["Dataset (N)", "Checker", "Dictionary", "detect %", "top1 %", "top3 %", "top5 %", "any %"],
                comb_rows,
                {3, 4, 5, 6, 7},
            ))
            emit()
            emit(
                "Note: In multi-dictionary mode (=hunspell -d es_ES,en_US=), Hunspell validates "
                "against all dictionaries but generates suggestions only from whichever dictionary "
                "last accepted a word. On an isolated typo list, Hunspell stays latched on =es_ES= "
                "for =en_gh2= (3.7% top1) and switches to =en_US= as soon as a Spanish typo matches "
                "an English word (e.g. =area= in =es_gh=). =wandless= always generates and ranks "
                "suggestions across all active dictionaries."
            )
            emit()
            report_data["experiments"]["accuracy"] = acc_json

        # ------------------------------------------------------------------
        # Experiment 2: Suggestion Latency & Tail Distribution
        # ------------------------------------------------------------------
        if "suggest-perf" in selected:
            ensure_caches()
            emit("** Experiment 2 — Suggestion Latency & Tail Distribution")
            emit()
            emit(
                "/Question: How fast is suggestion generation per misspelled word once warmed up, "
                "and what are the median and tail latencies (=p50=, =p95=, =p99=, =max=)?/"
            )
            emit()

            perf_specs = [
                ("es_gh", "es_ES", "es", True),
                ("en_gh2", "en_US", "en", True),
                ("es_wikt", "es_ES", "es", False),
                ("en_test", "en_US", "en", False),
                ("es_test", "es_ES", "es", False),
            ]
            perf_rows = []
            perf_json = {"real": [], "stress_and_combined": []}

            for ds_name, dict_name, aspell_lang, include_nofreq in perf_specs:
                pairs, wf = get_dataset(ds_name)
                words = [w for w, _ in pairs]
                ds_label = f"={ds_name}= ({len(pairs)})"
                rows_for_ds = []

                asp_cmd = ["aspell", "-a", f"--lang={aspell_lang}", "--encoding=utf-8"]
                _, asp_mean = run_external_batch(asp_cmd, words, runs=args.runs)
                asp_pw = run_external_per_word(asp_cmd, words)
                rows_for_ds.append(("aspell", asp_mean, asp_pw))

                hun_cmd = ["hunspell", "-a", "-i", "utf-8", "-d", str(work_dicts / dict_name)]
                _, hun_mean = run_external_batch(hun_cmd, words, runs=args.runs)
                hun_pw = run_external_per_word(hun_cmd, words)
                rows_for_ds.append(("hunspell", hun_mean, hun_pw))

                wl_elc = run_emacs_json(
                    elc_file,
                    f'(bench-eval-dataset "{work_dicts}/" "{dict_name}" "{wf}" nil 0.8 {args.runs})',
                )
                rows_for_ds.append(("wandless (.elc)", wl_elc["ms_per_word_median"], wl_elc))

                if eln_file:
                    wl_eln = run_emacs_json(
                        eln_file,
                        f'(bench-eval-dataset "{work_dicts}/" "{dict_name}" "{wf}" nil 0.8 {args.runs})',
                    )
                    rows_for_ds.append(("wandless (.eln)", wl_eln["ms_per_word_median"], wl_eln))

                if include_nofreq:
                    wl_nf = run_emacs_json(
                        elc_file,
                        f'(bench-eval-dataset "{work_dicts}/" "{dict_name}" "{wf}" nil 0.0 {args.runs})',
                    )
                    rows_for_ds.append(("wandless (.elc, no freq)", wl_nf["ms_per_word_median"], wl_nf))

                for idx_r, (ename, mean_ms, pw) in enumerate(rows_for_ds):
                    perf_rows.append([
                        ds_label if idx_r == 0 else "",
                        ename,
                        f"{mean_ms:.2f}",
                        f"{pw['p50_ms']:.2f}",
                        f"{pw['p95_ms']:.2f}",
                        f"{pw['p99_ms']:.2f}",
                        f"{pw['max_ms']:.1f}",
                    ])
                    perf_json["real"].append({
                        "dataset": ds_name,
                        "engine": ename,
                        "mean_ms": round(mean_ms, 3),
                        "p50_ms": round(pw["p50_ms"], 3),
                        "p95_ms": round(pw["p95_ms"], 3),
                        "p99_ms": round(pw["p99_ms"], 3),
                        "max_ms": round(pw["max_ms"], 3),
                    })

            emit("*** 2a. Misspelling Latency (Single Dictionary)")
            emit()
            emit(org_table(
                ["Dataset (N)", "Engine", "mean ms/w", "p50 ms", "p95 ms", "p99 ms", "max ms"],
                perf_rows,
                {2, 3, 4, 5, 6},
            ))
            emit()

            stress_rows = []
            es_gh_pairs, es_gh_wf = get_dataset("es_gh")
            es_gh_words = [w for w, _ in es_gh_pairs]
            comb_entries = []
            hun_comb_cmd = [
                "hunspell", "-a", "-i", "utf-8", "-d",
                f"{work_dicts / 'es_ES'},{work_dicts / 'en_US'}",
            ]
            _, hun_comb_mean = run_external_batch(hun_comb_cmd, es_gh_words, runs=args.runs)
            hun_comb_pw = run_external_per_word(hun_comb_cmd, es_gh_words)
            comb_entries.append(("hunspell", hun_comb_mean, hun_comb_pw))

            wl_comb_elc = run_emacs_json(
                elc_file,
                f'(bench-eval-dataset "{work_dicts}/" "es_ES,en_US" "{es_gh_wf}" nil 0.8 {args.runs})',
            )
            comb_entries.append(("wandless (.elc)", wl_comb_elc["ms_per_word_median"], wl_comb_elc))
            if eln_file:
                wl_comb_eln = run_emacs_json(
                    eln_file,
                    f'(bench-eval-dataset "{work_dicts}/" "es_ES,en_US" "{es_gh_wf}" nil 0.8 {args.runs})',
                )
                comb_entries.append(("wandless (.eln)", wl_comb_eln["ms_per_word_median"], wl_comb_eln))
            for idx_r, (ename, mean_ms, pw) in enumerate(comb_entries):
                lbl = f"=es_gh= / =es_ES,en_US= ({len(es_gh_pairs)})"
                stress_rows.append([
                    lbl if idx_r == 0 else "",
                    ename,
                    f"{mean_ms:.2f}",
                    f"{pw['p50_ms']:.2f}",
                    f"{pw['p95_ms']:.2f}",
                    f"{pw['p99_ms']:.2f}",
                    f"{pw['max_ms']:.1f}",
                ])
                perf_json["stress_and_combined"].append({
                    "workload": "es_gh (es_ES,en_US)",
                    "engine": ename,
                    "mean_ms": round(mean_ms, 3),
                    "p50_ms": round(pw["p50_ms"], 3),
                    "p95_ms": round(pw["p95_ms"], 3),
                    "p99_ms": round(pw["p99_ms"], 3),
                    "max_ms": round(pw["max_ms"], 3),
                })

            for ds_name, dict_name, aspell_lang in [
                ("stress_en", "en_US", "en"),
                ("stress_es", "es_ES", "es"),
            ]:
                pairs, wf = get_dataset(ds_name)
                words = [w for w, _ in pairs]
                lbl = f"={ds_name}= / ={dict_name}= ({len(pairs)})"
                entries = []

                asp_cmd = ["aspell", "-a", f"--lang={aspell_lang}", "--encoding=utf-8"]
                _, asp_mean = run_external_batch(asp_cmd, words, runs=args.runs)
                asp_pw = run_external_per_word(asp_cmd, words)
                entries.append(("aspell", asp_mean, asp_pw))

                hun_cmd = ["hunspell", "-a", "-i", "utf-8", "-d", str(work_dicts / dict_name)]
                _, hun_mean = run_external_batch(hun_cmd, words, runs=args.runs)
                hun_pw = run_external_per_word(hun_cmd, words)
                entries.append(("hunspell", hun_mean, hun_pw))

                wl_elc = run_emacs_json(
                    elc_file,
                    f'(bench-eval-dataset "{work_dicts}/" "{dict_name}" "{wf}" nil 0.8 {args.runs})',
                )
                entries.append(("wandless (.elc)", wl_elc["ms_per_word_median"], wl_elc))

                if eln_file:
                    wl_eln = run_emacs_json(
                        eln_file,
                        f'(bench-eval-dataset "{work_dicts}/" "{dict_name}" "{wf}" nil 0.8 {args.runs})',
                    )
                    entries.append(("wandless (.eln)", wl_eln["ms_per_word_median"], wl_eln))

                for idx_r, (ename, mean_ms, pw) in enumerate(entries):
                    stress_rows.append([
                        lbl if idx_r == 0 else "",
                        ename,
                        f"{mean_ms:.2f}",
                        f"{pw['p50_ms']:.2f}",
                        f"{pw['p95_ms']:.2f}",
                        f"{pw['p99_ms']:.2f}",
                        f"{pw['max_ms']:.1f}",
                    ])
                    perf_json["stress_and_combined"].append({
                        "workload": f"{ds_name} ({dict_name})",
                        "engine": ename,
                        "mean_ms": round(mean_ms, 3),
                        "p50_ms": round(pw["p50_ms"], 3),
                        "p95_ms": round(pw["p95_ms"], 3),
                        "p99_ms": round(pw["p99_ms"], 3),
                        "max_ms": round(pw["max_ms"], 3),
                    })

            emit("*** 2b. Combined-Dictionary & Worst-Case Non-Word Latency")
            emit()
            emit(org_table(
                ["Workload (N)", "Engine", "mean ms/w", "p50 ms", "p95 ms", "p99 ms", "max ms"],
                stress_rows,
                {2, 3, 4, 5, 6},
            ))
            emit()
            report_data["experiments"]["suggest_perf"] = perf_json

        # ------------------------------------------------------------------
        # Experiment 3: Valid-Word Checking Throughput
        # ------------------------------------------------------------------
        if "valid-perf" in selected:
            ensure_caches()
            emit("** Experiment 3 — Valid-Word Checking Throughput (Prose Scanning)")
            emit()
            emit(
                "/Question: How fast is pure word validation (=wandless-valid-p=, no suggestions) "
                "on real prose, both with the session word cache across a full document and "
                "completely uncached across unique words?/"
            )
            emit()

            vp_rows = []
            vp_json = []
            for tut, dspec in [
                ("tutorials/TUTORIAL", "en_US"),
                ("tutorials/TUTORIAL.es", "es_ES"),
                ("tutorials/TUTORIAL.es", "es_ES,en_US"),
            ]:
                engines = [("wandless (.elc)", elc_file)]
                if eln_file:
                    engines.append(("wandless (.eln)", eln_file))
                for idx_e, (ename, lfile) in enumerate(engines):
                    vt = run_emacs_json(
                        lfile,
                        f'(bench-valid-throughput "{work_dicts}/" "{tut}" "{dspec}" {args.runs})',
                    )
                    vp_rows.append([
                        f"={Path(tut).name}=" if idx_e == 0 else "",
                        f"={dspec}=" if idx_e == 0 else "",
                        ename,
                        str(vt["total_words"]),
                        str(vt["unique_words"]),
                        str(vt["invalid_words"]),
                        f"{vt['doc_ms_median']:.1f}",
                        f"{vt['doc_us_per_word']:.2f}",
                        f"{vt['unique_ms_median']:.1f}",
                        f"{vt['unique_us_per_word']:.2f}",
                    ])
                    vp_json.append({"engine": ename, **vt})

            emit(org_table(
                [
                    "Text", "Dict", "Engine", "Words", "Unique", "Invalid",
                    "Doc (ms)", "Doc µs/w", "Unique cold (ms)", "Unique µs/w",
                ],
                vp_rows,
                {3, 4, 5, 6, 7, 8, 9},
            ))
            emit()
            report_data["experiments"]["valid_perf"] = vp_json

        # ------------------------------------------------------------------
        # Experiment 4: End-to-End Emacs flyspell-buffer
        # ------------------------------------------------------------------
        if "flyspell" in selected:
            ensure_caches()
            emit("** Experiment 4 — End-to-End Emacs =flyspell-buffer=")
            emit()
            emit(
                "/Question: How fast is real =flyspell-buffer= on Emacs tutorials across "
                "=aspell=, =hunspell=, and =wandless=, separating a fair uncached pass "
                "(=wandless--cache= cleared) from a cached re-scan of the same buffer?/"
            )
            emit()

            fs_rows = []
            fs_json = []
            for tut, dname in [("tutorials/TUTORIAL", "en_US"), ("tutorials/TUTORIAL.es", "es_ES")]:
                runs_spec = [
                    ("aspell", elc_file, "aspell"),
                    ("hunspell", elc_file, "hunspell"),
                    ("wandless (.elc)", elc_file, "wandless"),
                ]
                if eln_file:
                    runs_spec.append(("wandless (.eln)", eln_file, "wandless"))
                for idx_e, (ename, lfile, chk) in enumerate(runs_spec):
                    res = run_emacs_json(
                        lfile,
                        f'(bench-flyspell "{work_dicts}/" "{tut}" "{dname}" \'{chk} {args.runs})',
                    )
                    fs_rows.append([
                        f"={Path(tut).name}=" if idx_e == 0 else "",
                        ename,
                        str(res["marks"]),
                        f"{res['uncached_ms_median']:.1f}",
                        f"{res['cached_ms_median']:.1f}",
                    ])
                    fs_json.append({"engine": ename, **res})

            emit(org_table(
                ["Text", "Engine", "Marks", "Uncached pass (ms)", "Re-scan pass (ms)"],
                fs_rows,
                {2, 3, 4},
            ))
            emit()
            emit(
                "Note: On =TUTORIAL.es=, =hunspell= flags single-letter Emacs keybinding tokens "
                "(=C=, =M=, =f=, =x=, …) because =es_ES.dic= does not list standalone letters; "
                "=aspell= and =wandless= (=wandless-min-word-length= 2) skip single-letter words."
            )
            emit()
            report_data["experiments"]["flyspell"] = fs_json

        # ------------------------------------------------------------------
        # Experiment 5: Lifecycle & Cold-Start Costs
        # ------------------------------------------------------------------
        if "lifecycle" in selected:
            emit("** Experiment 5 — Dictionary Lifecycle & Cold-Start Costs")
            emit()
            emit(
                "/Question: What are the one-time compile cost, cache size on disk, startup "
                "cache-load time, and first-suggestion lazy initialization cost "
                "(=dict-index= + =freq-table=)?/"
            )
            emit()

            lc_rows = []
            lc_json = []
            for dname in ("en_US", "es_ES"):
                modes = [("byte-compiled (.elc)", elc_file, min(3, args.runs), args.runs)]
                if eln_file:
                    modes.append(("native-compiled (.eln)", eln_file, min(3, args.runs), args.runs))
                if not args.skip_interpreted:
                    modes.append(("interpreted (.el)", dst_el, 1, 1))

                for idx_m, (mlabel, lfile, c_runs, l_runs) in enumerate(modes):
                    res = run_emacs_json(
                        lfile,
                        f'(bench-lifecycle "{work_dicts}/" "{dname}" {c_runs} {l_runs})',
                    )
                    mb = res["cache_bytes"] / (1024.0 * 1024.0)
                    lc_rows.append([
                        f"={dname}=" if idx_m == 0 else "",
                        mlabel,
                        f"{res['compile_s_median']:.2f}",
                        f"{mb:.2f}",
                        f"{res['load_ms_median']:.1f}",
                        f"{res['lazy_init_ms_median']:.1f}",
                    ])
                    lc_json.append({"mode": mlabel, **res})
                run_emacs_json(elc_file, f'(bench-lifecycle "{work_dicts}/" "{dname}" 1 1)')

            emit(org_table(
                ["Dict", "Mode", "Compile (s)", "Cache (MB)", "Cache Load (ms)", "Lazy Index+Freq (ms)"],
                lc_rows,
                {2, 3, 4, 5},
            ))
            emit()
            report_data["experiments"]["lifecycle"] = lc_json

        # ------------------------------------------------------------------
        # Experiment 6: Deterministic ELP Profiling
        # ------------------------------------------------------------------
        if "profile" in selected:
            emit("** Experiment 6 — Deterministic ELP Profile (Byte-Compiled =.elc=)")
            emit()
            emit(
                "/Question: Where does CPU time go inside =wandless.el= during dictionary "
                "compilation and suggestion generation? (Run separately so profiler "
                "instrumentation never affects timings above.)/"
            )
            emit()

            prof_json = {}
            cprof = run_emacs_json(elc_file, f'(bench-profile-compile "{work_dicts}/" "es_ES")')
            prof_json["es_ES_compile"] = cprof
            emit("*** 6a. =es_ES= Dictionary Compile")
            emit()
            emit(org_table(
                ["Function", "Calls", "Total (ms)", "Avg (µs)"],
                [
                    [f"={r['fn']}=", str(r["calls"]), f"{r['total_ms']:.2f}", f"{r['avg_us']:.1f}"]
                    for r in cprof["elp"]["rows"]
                ],
                {1, 2, 3},
            ))
            emit()

            ensure_caches()
            for sec, ds_name, dict_name in [
                ("6b", "es_gh", "es_ES"),
                ("6c", "en_gh2", "en_US"),
            ]:
                _, wf = get_dataset(ds_name)
                sprof = run_emacs_json(
                    elc_file,
                    f'(bench-profile-suggest "{work_dicts}/" "{dict_name}" "{wf}")',
                )
                prof_json[f"{ds_name}_suggest"] = sprof
                emit(
                    f"*** {sec}. ={dict_name}= Suggestions on ={ds_name}= "
                    f"(Bloom pass-through: {sprof['bloom_pass']}/{sprof['bloom_calls']} = {sprof['bloom_pass_pct']:.2f}%)"
                )
                emit()
                emit(org_table(
                    ["Function", "Calls", "Total (ms)", "Avg (µs)"],
                    [
                        [f"={r['fn']}=", str(r["calls"]), f"{r['total_ms']:.2f}", f"{r['avg_us']:.1f}"]
                        for r in sprof["elp"]["rows"][:15]
                    ],
                    {1, 2, 3},
                ))
                emit()

            report_data["experiments"]["profile"] = prof_json

    full_org = "\n".join(org_parts) + "\n"
    if args.org_out:
        Path(args.org_out).write_text(full_org, encoding="utf-8")
    if args.json_out:
        Path(args.json_out).write_text(json.dumps(report_data, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
