#!/usr/bin/env python3
"""Symmetric interleaved CLI benchmark runner with an output-equivalence gate.

hyperfine (through v2.0.0) executes each command in a contiguous block (all runs
of A, then all runs of B) instead of interleaving rounds. On shared virtual
machines or cloud hosts where neighbor load shifts every 10 to 20 seconds, block
execution skews individual variants. Calling `hyperfine --runs 1` in an outer
loop also repeats shell calibration on every trial.

This script uses only the Python 3 standard library. It spawns each command
directly, runs warmup rounds, alternates forward order (A -> B -> C) on even
rounds and reverse order (C -> B -> A) on odd rounds, and records in one pass:
- monotonic wall time (`time.perf_counter_ns`),
- per-process Peak RSS from `wait4(2)` `ru_maxrss` (the same kernel counter
  that `/usr/bin/time -v` on Linux and `/usr/bin/time -l` on macOS report,
  without wrapper process overhead or `stderr` pollution),
- exit status, item count, and normalized SHA-256 output equivalence,
- per-variant statistics, within-round paired differences against the baseline,
  and Markdown and JSON reports.
"""

from __future__ import annotations

import argparse
from collections import Counter
from dataclasses import dataclass
from datetime import datetime, timezone
import hashlib
import json
import os
import platform
import re
import shlex
import statistics
import subprocess
import sys
import tempfile
import time
from typing import Any


@dataclass
class Trial:
    phase: str
    round_index: int
    step_in_round: int
    variant_index: int
    wall_ms: float
    peak_rss_mib: float | None
    exit_code: int
    item_count: int | None
    byte_length: int | None
    sha256: str | None


@dataclass
class RawRun:
    wall_ms: float
    peak_rss_mib: float | None
    exit_code: int
    item_count: int | None
    byte_length: int | None
    sha256: str | None
    preview_lines: list[str]
    stderr_sample: str


@dataclass
class ReferenceOutput:
    variant_name: str
    exit_code: int
    item_count: int | None
    sha256: str | None
    preview_lines: list[str]


def waitstatus_to_exitcode(status: int) -> int:
    if hasattr(os, "waitstatus_to_exitcode"):
        return os.waitstatus_to_exitcode(status)
    if os.WIFEXITED(status):
        return os.WEXITSTATUS(status)
    if os.WIFSIGNALED(status):
        return -os.WTERMSIG(status)
    return 1


def ru_maxrss_to_mib(raw_maxrss: int) -> float | None:
    if raw_maxrss <= 0:
        return None
    # Darwin reports ru_maxrss in bytes; Linux and BSDs report it in KiB.
    return raw_maxrss / (1024.0 * 1024.0 if sys.platform == "darwin" else 1024.0)


def normalize_and_hash(
    raw_bytes: bytes,
    strip_patterns: list[re.Pattern[str]],
    sort_lines: bool,
    count_pattern: re.Pattern[str] | None,
) -> tuple[int, int, str, list[str]]:
    if not strip_patterns and not sort_lines and count_pattern is None:
        digest = hashlib.sha256(raw_bytes).hexdigest()
        extra = 1 if raw_bytes and not raw_bytes.endswith(b"\n") else 0
        line_count = raw_bytes.count(b"\n") + extra
        preview = raw_bytes[:16384].decode("utf-8", errors="replace").splitlines()[:50]
        return line_count, len(raw_bytes), digest, preview

    text = raw_bytes.decode("utf-8", errors="surrogateescape")
    for pat in strip_patterns:
        text = pat.sub("", text)

    lines = text.splitlines()
    if sort_lines:
        lines.sort()
        normalized = "\n".join(lines) + ("\n" if text.endswith("\n") else "")
    else:
        normalized = text

    item_count = (
        sum(1 for _ in count_pattern.finditer(normalized))
        if count_pattern is not None
        else len(lines)
    )
    encoded = normalized.encode("utf-8", errors="surrogateescape")
    digest = hashlib.sha256(encoded).hexdigest()
    safe_preview = (
        normalized[:16384]
        .encode("utf-8", errors="replace")
        .decode("utf-8", errors="replace")
        .splitlines()[:50]
    )
    return item_count, len(encoded), digest, safe_preview


def first_diff_hint(expected: list[str], actual: list[str]) -> str:
    for idx in range(min(len(expected), len(actual))):
        if expected[idx] != actual[idx]:
            return (
                f"first difference near line {idx + 1}:\n"
                f"  baseline : {expected[idx][:160]}\n"
                f"  candidate: {actual[idx][:160]}"
            )
    if len(expected) != len(actual):
        return f"preview line count differs (baseline={len(expected)}, candidate={len(actual)})"
    return "difference occurs after the first 50 preview lines"


def run_one_trial(
    command: str,
    use_shell: bool,
    cwd: str | None,
    check_stream: str,
    strip_patterns: list[re.Pattern[str]],
    sort_lines: bool,
    count_pattern: re.Pattern[str] | None,
) -> RawRun:
    argv = ["/bin/sh", "-c", command] if use_shell else shlex.split(command)
    if not argv:
        raise ValueError("empty command string")

    with tempfile.TemporaryFile() as out_f, tempfile.TemporaryFile() as err_f:
        t0 = time.perf_counter_ns()
        proc = subprocess.Popen(argv, stdout=out_f, stderr=err_f, cwd=cwd)
        if hasattr(os, "wait4"):
            _, status, rusage = os.wait4(proc.pid, 0)
            t1 = time.perf_counter_ns()
            exit_code = waitstatus_to_exitcode(status)
            proc.returncode = exit_code
            peak_rss_mib = ru_maxrss_to_mib(rusage.ru_maxrss)
        else:
            exit_code = proc.wait()
            t1 = time.perf_counter_ns()
            peak_rss_mib = None

        wall_ms = (t1 - t0) / 1_000_000.0
        err_f.seek(0)
        stderr_sample = err_f.read(4096).decode("utf-8", errors="replace").strip()

        if check_stream == "none":
            return RawRun(wall_ms, peak_rss_mib, exit_code, None, None, None, [], stderr_sample)

        chunks: list[bytes] = []
        if check_stream in ("stdout", "both"):
            out_f.seek(0)
            chunks.append(out_f.read())
        if check_stream in ("stderr", "both"):
            err_f.seek(0)
            chunks.append(err_f.read())
        combined = b"".join(chunks)

    item_count, byte_len, digest, preview = normalize_and_hash(
        combined, strip_patterns, sort_lines, count_pattern
    )
    return RawRun(
        wall_ms, peak_rss_mib, exit_code, item_count, byte_len, digest, preview, stderr_sample
    )


def summarize_values(values: list[float]) -> dict[str, float]:
    return {
        "median": statistics.median(values),
        "mean": statistics.fmean(values),
        "stdev": statistics.stdev(values) if len(values) >= 2 else 0.0,
        "min": min(values),
        "max": max(values),
    }


def escape_md(text: str) -> str:
    return text.replace("|", "\\|").replace("\n", " ")


def format_markdown_report(summary: dict[str, Any]) -> str:
    variants: list[dict[str, Any]] = summary["variants"]
    multi = len(variants) > 1
    lines: list[str] = []

    if multi:
        lines.append(
            "| Variant | Median (ms) | Mean ± SD (ms) | Min..Max (ms) | "
            "Paired Δ vs baseline (ms) | Relative | Peak RSS median (min..max MiB) |"
        )
        lines.append("| --- | ---: | ---: | ---: | ---: | ---: | ---: |")
    else:
        lines.append(
            "| Variant | Median (ms) | Mean ± SD (ms) | Min..Max (ms) | "
            "Peak RSS median (min..max MiB) |"
        )
        lines.append("| --- | ---: | ---: | ---: | ---: |")

    for idx, var in enumerate(variants):
        w = var["wall_ms"]
        rss = var["peak_rss_mib"]
        if rss is not None:
            pct = var.get("vs_baseline", {}).get("rss_median_delta_pct")
            delta = f", {pct:+.1f}%" if (multi and idx > 0 and pct is not None) else ""
            rss_cell = f"{rss['median']:.1f} ({rss['min']:.1f}..{rss['max']:.1f}{delta})"
        else:
            rss_cell = "n/a"

        cells = [
            escape_md(var["name"]),
            f"{w['median']:.2f}",
            f"{w['mean']:.2f} ± {w['stdev']:.2f}",
            f"{w['min']:.2f}..{w['max']:.2f}",
        ]
        if multi:
            if idx == 0:
                cells.extend(["—", "1.00x (baseline)", rss_cell])
            else:
                comp = var["vs_baseline"]
                pd = comp["paired_diff_ms"]
                cells.extend([
                    f"{pd['median']:+.2f} (mean {pd['mean']:+.2f} ± {pd['stdev']:.2f})",
                    f"{comp['speedup_from_medians']:.2f}x ({comp['median_delta_pct']:+.1f}%)",
                    rss_cell,
                ])
        else:
            cells.append(rss_cell)
        lines.append("| " + " | ".join(cells) + " |")

    lines.append("")
    cfg = summary["config"]
    eq = summary["output_equivalence"]
    if eq["checked"]:
        lines.append(
            f"- Output equivalence: verified across all rounds "
            f"(stream=`{eq['stream']}`, exit={eq['exit_code']}, "
            f"count={eq['item_count']}, sha256=`{eq['sha256'][:16]}...`)."
        )
    else:
        lines.append(
            f"- Output equivalence: stream check disabled "
            f"(exit={eq['exit_code']} verified across all rounds)."
        )
    lines.append(
        f"- Schedule: {cfg['warmup_rounds']} warmup + {cfg['measured_rounds']} "
        f"measured symmetric rounds (even rounds forward, odd rounds reverse)."
    )
    for var in variants:
        trials_rss = var.get("peak_rss_trials_mib")
        if trials_rss:
            vals = ", ".join(f"{v:.1f}" for v in trials_rss)
            lines.append(f"- Peak RSS trials for `{escape_md(var['name'])}` (MiB): [{vals}]")

    return "\n".join(lines) + "\n"


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Run CLI benchmarks in symmetric interleaved rounds (AB/BA or "
            "ABC/CBA) with per-process Peak RSS tracking and a mechanical "
            "output-equivalence gate."
        )
    )
    parser.add_argument(
        "commands", nargs="+", metavar="COMMAND",
        help="Commands to benchmark. The first command is the baseline.",
    )
    parser.add_argument(
        "-n", "--command-name", action="append", default=[], metavar="NAME",
        help="Display name for each command (pass once per command).",
    )
    parser.add_argument(
        "-w", "--warmup", type=int, default=1, metavar="ROUNDS",
        help="Number of symmetric warmup rounds before measurement (default: 1).",
    )
    parser.add_argument(
        "-r", "--rounds", "--runs", dest="rounds", type=int, default=6, metavar="ROUNDS",
        help=(
            "Number of symmetric measured rounds (default: 6). Use an even "
            "number to balance forward and reverse orders equally."
        ),
    )
    parser.add_argument(
        "-N", "--no-shell", action="store_true",
        help="Execute commands directly via exec without `/bin/sh -c`.",
    )
    parser.add_argument(
        "--cwd", default=None, metavar="DIR",
        help="Working directory for child commands.",
    )
    parser.add_argument(
        "--check-stream", choices=("stdout", "stderr", "both", "none"), default="stdout",
        help="Output stream to verify for SHA-256 equivalence (default: stdout).",
    )
    parser.add_argument(
        "--no-output-check", action="store_true",
        help="Shortcut for `--check-stream none` (still verifies exit codes).",
    )
    parser.add_argument(
        "--strip-regex", action="append", default=[], metavar="REGEX",
        help=(
            "Regular expression (multiline) to strip before hashing output "
            "(include trailing `\\n?` to remove full lines). Repeat for "
            "multiple nondeterministic fields."
        ),
    )
    parser.add_argument(
        "--sort-lines", action="store_true",
        help="Sort output lines before hashing when output order is nondeterministic.",
    )
    parser.add_argument(
        "--count-regex", default=None, metavar="REGEX",
        help=(
            "Regular expression (multiline) whose match count is checked across "
            "variants. Defaults to normalized line count."
        ),
    )
    parser.add_argument(
        "--allow-nonzero-exit", action="store_true",
        help="Allow nonzero exit codes when all variants and rounds return the same exit status.",
    )
    parser.add_argument(
        "--export-markdown", default=None, metavar="PATH",
        help="Write the Markdown summary table and trial notes to PATH.",
    )
    parser.add_argument(
        "--export-json", default=None, metavar="PATH",
        help="Write full trial records and statistics as JSON to PATH.",
    )
    parser.add_argument(
        "-q", "--quiet", action="store_true",
        help="Suppress per-round progress logs on stderr.",
    )

    parse_fn = getattr(parser, "parse_intermixed_args", parser.parse_args)
    args = parse_fn(argv)

    if args.warmup < 0:
        parser.error("--warmup must be >= 0")
    if args.rounds < 1:
        parser.error("--rounds must be >= 1")
    if args.command_name and len(args.command_name) != len(args.commands):
        parser.error(
            f"received {len(args.command_name)} --command-name values for "
            f"{len(args.commands)} commands; provide none or one per command"
        )
    if args.no_output_check:
        args.check_stream = "none"
    return args


def build_names(commands: list[str], given_names: list[str]) -> list[str]:
    if given_names:
        return list(given_names)
    totals = Counter(commands)
    seen: dict[str, int] = {}
    names: list[str] = []
    for cmd in commands:
        seen[cmd] = seen.get(cmd, 0) + 1
        names.append(cmd if totals[cmd] == 1 else f"{cmd} #{seen[cmd]}")
    return names


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    commands: list[str] = args.commands
    names = build_names(commands, args.command_name)
    num_variants = len(commands)

    if num_variants > 1 and args.rounds % 2 != 0 and not args.quiet:
        print(
            f"note: --rounds {args.rounds} is odd; an even number balances "
            f"forward and reverse orders equally.",
            file=sys.stderr,
        )

    try:
        strip_patterns = [re.compile(p, re.MULTILINE) for p in args.strip_regex]
        count_pattern = (
            re.compile(args.count_regex, re.MULTILINE)
            if args.count_regex is not None
            else None
        )
    except re.error as exc:
        print(f"error: invalid regular expression: {exc}", file=sys.stderr)
        return 1

    ref: ReferenceOutput | None = None
    all_trials: list[Trial] = []
    measured_by_round: list[dict[int, Trial]] = []
    schedules = [("warmup", r) for r in range(args.warmup)] + [
        ("measured", r) for r in range(args.rounds)
    ]

    for phase, round_idx in schedules:
        forward = round_idx % 2 == 0
        order = list(range(num_variants)) if forward else list(reversed(range(num_variants)))
        if not args.quiet:
            direction = "forward" if forward else "reverse"
            labels = " -> ".join(names[i] for i in order)
            print(f"[{phase} round {round_idx + 1} ({direction})] {labels}", file=sys.stderr)

        round_map: dict[int, Trial] = {}
        for step_idx, var_idx in enumerate(order):
            try:
                res = run_one_trial(
                    command=commands[var_idx],
                    use_shell=not args.no_shell,
                    cwd=args.cwd,
                    check_stream=args.check_stream,
                    strip_patterns=strip_patterns,
                    sort_lines=args.sort_lines,
                    count_pattern=count_pattern,
                )
            except (OSError, ValueError) as exc:
                print(f"error: failed to execute `{names[var_idx]}`: {exc}", file=sys.stderr)
                return 1

            if res.exit_code != 0 and not args.allow_nonzero_exit:
                detail = f"\nstderr:\n{res.stderr_sample}" if res.stderr_sample else ""
                print(
                    f"error: `{names[var_idx]}` exited with status {res.exit_code} "
                    f"during {phase} round {round_idx + 1} "
                    f"(pass --allow-nonzero-exit if expected).{detail}",
                    file=sys.stderr,
                )
                return 2

            if ref is None:
                ref = ReferenceOutput(
                    names[var_idx], res.exit_code, res.item_count, res.sha256, res.preview_lines
                )
            else:
                if res.exit_code != ref.exit_code:
                    print(
                        f"error: output-equivalence gate failed on exit status "
                        f"in {phase} round {round_idx + 1}: "
                        f"`{ref.variant_name}` returned {ref.exit_code}, "
                        f"but `{names[var_idx]}` returned {res.exit_code}.",
                        file=sys.stderr,
                    )
                    return 2
                if args.check_stream != "none" and (
                    res.item_count != ref.item_count or res.sha256 != ref.sha256
                ):
                    hint = first_diff_hint(ref.preview_lines, res.preview_lines)
                    print(
                        f"error: output-equivalence gate failed in {phase} round {round_idx + 1}:\n"
                        f"  baseline `{ref.variant_name}`: count={ref.item_count}, sha256={ref.sha256}\n"
                        f"  variant  `{names[var_idx]}`: count={res.item_count}, sha256={res.sha256}\n"
                        f"  {hint}",
                        file=sys.stderr,
                    )
                    return 2

            trial = Trial(
                phase=phase,
                round_index=round_idx,
                step_in_round=step_idx,
                variant_index=var_idx,
                wall_ms=res.wall_ms,
                peak_rss_mib=res.peak_rss_mib,
                exit_code=res.exit_code,
                item_count=res.item_count,
                byte_length=res.byte_length,
                sha256=res.sha256,
            )
            all_trials.append(trial)
            if phase == "measured":
                round_map[var_idx] = trial

        if phase == "measured":
            measured_by_round.append(round_map)

    assert ref is not None

    baseline_walls = [r[0].wall_ms for r in measured_by_round]
    baseline_stats = summarize_values(baseline_walls)
    baseline_rss_vals = [
        r[0].peak_rss_mib for r in measured_by_round if r[0].peak_rss_mib is not None
    ]
    baseline_rss_stats = summarize_values(baseline_rss_vals) if baseline_rss_vals else None

    variants_summary: list[dict[str, Any]] = []
    for var_idx in range(num_variants):
        walls = [r[var_idx].wall_ms for r in measured_by_round]
        wall_stats = summarize_values(walls)
        rss_vals = [
            r[var_idx].peak_rss_mib
            for r in measured_by_round
            if r[var_idx].peak_rss_mib is not None
        ]
        rss_stats = summarize_values(rss_vals) if rss_vals else None

        entry: dict[str, Any] = {
            "index": var_idx,
            "name": names[var_idx],
            "command": commands[var_idx],
            "wall_ms": wall_stats,
            "wall_trials_ms": walls,
            "peak_rss_mib": rss_stats,
            "peak_rss_trials_mib": rss_vals if rss_vals else None,
        }

        if var_idx > 0:
            paired_diffs = [r[var_idx].wall_ms - r[0].wall_ms for r in measured_by_round]
            paired_pcts = [
                ((r[var_idx].wall_ms - r[0].wall_ms) / r[0].wall_ms * 100.0)
                if r[0].wall_ms > 0
                else 0.0
                for r in measured_by_round
            ]
            base_med = baseline_stats["median"]
            cand_med = wall_stats["median"]
            entry["vs_baseline"] = {
                "speedup_from_medians": (base_med / cand_med) if cand_med > 0 else 0.0,
                "median_delta_pct": (
                    ((cand_med - base_med) / base_med * 100.0) if base_med > 0 else 0.0
                ),
                "paired_diff_ms": summarize_values(paired_diffs),
                "paired_diff_trials_ms": paired_diffs,
                "paired_delta_pct_median": statistics.median(paired_pcts),
                "faster_rounds": sum(1 for d in paired_diffs if d < 0),
                "total_rounds": len(paired_diffs),
            }
            if baseline_rss_stats is not None and rss_stats is not None:
                overlap = not (
                    rss_stats["max"] < baseline_rss_stats["min"]
                    or rss_stats["min"] > baseline_rss_stats["max"]
                )
                base_rss_med = baseline_rss_stats["median"]
                rss_delta_pct = (
                    ((rss_stats["median"] - base_rss_med) / base_rss_med * 100.0)
                    if base_rss_med > 0
                    else 0.0
                )
                entry["vs_baseline"]["rss_median_delta_pct"] = rss_delta_pct
                entry["vs_baseline"]["rss_ranges_overlap"] = overlap

        variants_summary.append(entry)

    summary: dict[str, Any] = {
        "timestamp_utc": datetime.now(timezone.utc).isoformat(),
        "environment": {
            "os": platform.system(),
            "arch": platform.machine(),
            "python": platform.python_version(),
        },
        "config": {
            "warmup_rounds": args.warmup,
            "measured_rounds": args.rounds,
            "shell": not args.no_shell,
            "check_stream": args.check_stream,
            "strip_regex": args.strip_regex,
            "sort_lines": args.sort_lines,
            "count_regex": args.count_regex,
        },
        "output_equivalence": {
            "checked": args.check_stream != "none",
            "stream": args.check_stream,
            "exit_code": ref.exit_code,
            "item_count": ref.item_count,
            "sha256": ref.sha256,
        },
        "variants": variants_summary,
        "trials": [
            {
                "phase": t.phase,
                "round": t.round_index,
                "step_in_round": t.step_in_round,
                "variant_index": t.variant_index,
                "variant_name": names[t.variant_index],
                "wall_ms": t.wall_ms,
                "peak_rss_mib": t.peak_rss_mib,
                "exit_code": t.exit_code,
                "item_count": t.item_count,
                "byte_length": t.byte_length,
                "sha256": t.sha256,
            }
            for t in all_trials
        ],
    }

    md_report = format_markdown_report(summary)
    sys.stdout.write(md_report)

    if args.export_markdown:
        with open(args.export_markdown, "w", encoding="utf-8") as f:
            f.write(md_report)
    if args.export_json:
        with open(args.export_json, "w", encoding="utf-8") as f:
            json.dump(summary, f, indent=2)
            f.write("\n")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
