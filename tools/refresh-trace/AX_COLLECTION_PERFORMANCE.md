# AX collection performance validation

2026-12-08. Metadata replacement and initial traversal geometry batching are enabled. Same-collection memoization is **not** enabled: measured AXRole/AXSubrole/AXDOMClassList duplicate reads were zero in both scenarios. Bounded content-free duplicate counts and durations remain in partialCollection metadata.

## Changes

- Provider metadata updates preserve existing JSON payloads and decoded observations/paragraphs; only metadata is serialized.
- Initial traversal requests AXPosition and AXSize together. Missing or invalid fields fall back to individual reads. Temporal resampling and final window validation retain fresh individual reads. Math geometry exclusions remain unchanged.
- Coordinate observations retain the actual batch interval, or the fallback position interval. Existing partial-store batch displacement support remains in use.

## Measurements

Baseline: `notion-fixtures/evaluations/batch-20261207T153451.495614Z/summary.json`.
Optimized: `notion-fixtures/evaluations/batch-20261207T153754.455040Z/summary.json`.
Both used rearview collector, ax-repeat 5, existing translation policy, diagnostic exports, and fixed HTML report generation. The runner caps repeats at five total, leaving **four warm samples** after dropping the first; this is one fewer warm sample than planned. These are sequential runs, not randomized paired measurements.

| Scenario | Baseline median | Batched median | Calls before → after |
|---|---:|---:|---:|
| rich-r04 | 78.97 ms | 72.67 ms | 1657 → 1408 |
| layout-table-middle | 134.56 ms | 129.41 ms | 2656 → 2227 |

Mean scenario-relative improvement is approximately 5.9%; neither scenario regressed. Measurements concern collector elapsed time, not end-to-end translation latency. Metadata-copy improvement is not included in this A/B because both runs already use it.

Both scenarios completed collection, translation and report generation (2/2). Candidate counts remained 48 and 50. Recursive comparison of candidate/native paragraph/report paragraph JSON found unchanged source text, selected units and geometry. Differences were observation request/timing fields, translation durations, and rich-r04 traversal-local node identifiers/references. No visual review of all rendered paragraphs is claimed.

Metadata-copy synthetic benchmark: 1,000 selected rows, four warmups, 20 alternating-order measured iterations. Median old reconstruction ~1.07 ms, metadata-only replacement ~0.0026 ms. This demonstrates removed work, not a prediction for real documents.

## Tests

- Focused AX geometry/cache/diagnostic tests: 35 tests, zero failures.
- Expanded AX/Yomi regression group: 46 tests, one opt-in replay skipped, zero failures.
- Explicit saved-capture replay subsequently executed: one test, zero failures, covering 2px scroll, identical image, partial change, and full-reference comparison. Output: `.local/ax-performance-replay`.
- Logs: `/tmp/ax-perf-final-tests.log`, `/tmp/ax-perf-regression.log`, `/tmp/ax-perf-replay.log`.
- Initial live-validation attempt failed for missing signing environment; preserved at `batch-20261207T153419.417401Z`. Retried successfully using scripts/local/local.env without exposing its values.

## Fixed reports

- [Rich document](../../notion-fixtures/evaluations/20261207T153952Z-a3f972a8dd81/CE52D9B9-8F5A-4F87-B64A-DE500699A90B/index.html)
- [Table](../../notion-fixtures/evaluations/20261207T154005Z-e5b5279b7097/0B2EC303-FEAC-494E-88CB-6DE53CCE801B/index.html)

No broad tree cache, new user setting, extraction policy change, or cross-collection reuse expansion was introduced. Unsupported/partial batch results have individual fallback, but arbitrary third-party AX implementations were not exhaustively tested.
