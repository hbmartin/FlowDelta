# M4 performance gate (report only)

`python3 -I scripts/perf_gate.py --report-only` at `6318736`, 2026-12-02 18:08, load average 6–11 (Apple M2 Pro, 10 cores, not the budget's `macos-15` runner).

unnamed machine, median of 5 runs; budgets are for macos-15.

| Range | Files | Metric | Median | Budget | |
|---|---|---|---|---|---|
| 3af3d1d | 14 | firstDeltaAfterTriageMs | 3.4 ms | 250 ms | ok |
| 3af3d1d | 14 | firstFunctionDeltaMs | 204.0 ms | 1000 ms | ok |
| 3af3d1d | 14 | parseAndTriagePerFileMs | 14.4 ms | 200 ms | ok |
| c5bb248..ba43e54 | 46 | firstDeltaAfterTriageMs | 3.8 ms | 250 ms | ok |
| c5bb248..ba43e54 | 46 | firstFunctionDeltaMs | 451.1 ms | 2000 ms | ok |
| c5bb248..ba43e54 | 46 | parseAndTriagePerFileMs | 9.7 ms | 200 ms | ok |

Report only: budgets over their limit do not fail this job; the release workflow enforces them.
