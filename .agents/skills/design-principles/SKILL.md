---
name: design-principles
description: "Ranked tradeoffs, defaults, and hard invariants for Tessera."
---

# Design principles

## Tradeoff order

1. Accurate local-disk analysis and user privacy (zero paths or contents in diagnostics) beat telemetry detail.
2. Staying inside `0.x.x` release governance beats premature version jumps.
3. Headless launch gates on signed `.app` bundles beat trusting `codesign --verify` alone.
4. Measured performance evidence (sample count, hardware, workload, cache state) beats bare p99 claims.

## Defaults

- Treat `p99 <= 120s` on local drives as an optimization goal; keep reading healthy local drives past 120 seconds.
- Report cloud and remote-drive scan results separately from local-drive numbers.
- Use Opus agents for UI research and changes when available; verify every model's output via native tests and captures.
- Build hierarchy with flat solid tokens and 1px hairlines rather than platform-locked vibrancy.

## Hard invariants

- Never publish `1.0.0` or any later major version without Ammar's explicit request for that milestone.
- Never include file names, paths, or file contents in anonymous diagnostics.
- Never treat agent review scores as user-study results; preserve evidence for every score and iteration.
- Gate signed macOS releases on headlessly launching the signed `.app` and completing a real workload.
