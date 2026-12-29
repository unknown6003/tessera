---
name: project-goals
description: "Priority order, subsystem bars, and runnable checks for Tessera."
---

# Project goals

## Priority order

1. Scan accuracy, zero-leak privacy, and safe reviewable cleanup.
2. Local-drive `p99 <= 120s` performance goal with full cohort telemetry.
3. Verified signed macOS bundle launches and native UI quality.
4. Reproducible `0.x.x` qualification evidence in `docs/update/qualification.md`.

## Subsystem bars

- **Scan performance:** local-drive `p99 <= 120s` goal; every reported p99 includes sample count, hardware, workload, cache state, and coverage.
- **Release gate:** version stays `0.x.x`; signed `.app` passes a real headless workload launch check.
- **Privacy:** zero file names, paths, or contents emitted in diagnostics.

## Verification commands

- Qualification record: inspect and update `docs/update/qualification.md`
- Mac build and native tests: run the repo's Swift/macOS build and test scripts on macOS
- Docs site workflow: `.github/workflows/deploy-pages.yml`
