---
name: bench
description: Principles for measuring, verifying, and reporting benchmarks. Use when running benchmarks, comparing baseline and candidate latency or memory usage, validating an optimization, or writing benchmark results for a pull request (PR) or report.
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
- **Fit the runner to the timescale**: Use the `hyperfine --warmup 1` command
  for end-to-end or command-line interface (CLI) workloads (hundreds of
  milliseconds or more). For microbenchmarks (tens of milliseconds or less),
  avoid noise from subprocess startup by using an in-language runner (`mitata`,
  `vitest bench`, `criterion`, `divan`, or an in-process interleaved loop).
  Keep test registration and schema validation (such as the `RuleTester#run`
  method) outside the timed region.
- **Interleave on one machine and separate GC noise**: Never compare absolute
  timings across hosts or days. Compare medians from interleaved AB/BA runs on
  the same machine in the same session. Record peak resident set size (Peak
  RSS) across all trials to separate real allocation reductions from jitter in
  garbage collection (GC) timing, such as when V8 triggers a Major GC.
- **Write for first-time readers on GitHub**: Replace internal script labels
  (such as `phase1-logic`, `logic suite`, or `ESM-gated`) with concrete
  workload details (target repository, file count, and rule or feature
  breakdown). In GitHub pull requests (PRs) and comments, write commit SHAs
  without backticks so that autolinks work.
