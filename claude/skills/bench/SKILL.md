---
name: bench
description: Principles and runner for measuring, verifying, and reporting benchmarks. Use when running benchmarks, comparing baseline and candidate latency or memory usage, validating an optimization, or writing benchmark results for a pull request (PR) or report.
---

# bench

Follow these principles when you design, run, or report benchmarks, and use
your judgment for the rest:

- **Verify output equivalence first**: Before you compare speed, mechanically
  confirm that the candidate matches the baseline output (exit status, counts,
  and normalized SHA-256 digest).
- **Match release builds and runtimes**: Compare only production release builds
  (such as the `DEBUG=false` variable or the `--release` flag), and record both
  commit SHAs. Unless the project pins a version, use the latest Long-Term
  Support (LTS) or Current Node.js release on both sides.
- **Fit the runner to the host and timescale**:
  - **Dedicated, low-noise host (single command or quick command-line interface
    (CLI) check, hundreds of milliseconds or more)**: Use the
    `hyperfine --warmup 1` command. Note that the `hyperfine` tool (through
    `v2.0.0`) runs commands in sequential blocks (all runs of A, then all runs
    of B) rather than interleaved rounds. Do not use `hyperfine` for
    multi-variant comparisons on noisy hosts, and do not call the
    `hyperfine --runs 1` command in an outer loop because repeated shell
    calibration adds overhead and noise.
  - **Shared virtual machine (VM) or cloud host (multi-variant CLI comparison,
    hundreds of milliseconds or more)**: Run
    `python3 <skill-dir>/scripts/interleaved-cli-bench.py` (pass `--help` for
    options; uses only the Python 3 standard library and is copyable to remote
    hosts). It spawns processes directly, runs warmup, alternates forward order
    (A -> B -> C) on even rounds and reverse order (C -> B -> A) on odd rounds,
    and captures wall time, peak resident set size (Peak RSS), paired
    differences, and output equivalence (count and normalized SHA-256) in one
    pass.
  - **Microbenchmarks (tens of milliseconds or less)**: Avoid noise from
    subprocess startup by using an in-language runner (`mitata`, `vitest bench`,
    `criterion`, `divan`, or an in-process interleaved loop). Keep test
    registration and schema validation (such as the `RuleTester#run` method)
    outside the timed region.
- **Compare same-session medians and separate GC noise**: Never compare
  absolute timings across hosts or days. Record Peak RSS across all trials to
  separate real allocation reductions from timing jitter in garbage collection
  (GC), such as when V8 triggers a Major GC.
- **Write for first-time readers on GitHub**: Replace internal script labels
  (such as `phase1-logic`, `logic suite`, or `ESM-gated`) with concrete
  workload details (target repository, file count, and rule or feature
  breakdown). In pull requests (PRs) and comments on GitHub, write commit SHAs
  without backticks so that autolinks work.
