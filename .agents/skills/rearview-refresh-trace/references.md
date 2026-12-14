# Targeted queries

All paths and IDs below are placeholders. Node has no package dependencies. Only the trusted repository's pure report model is evaluated; report HTML/data.js and asset code are never executed. Current model semantics can differ from old saved HTML. Work from the journal, checking code/build differences if relevant.

```sh
node tools/refresh-trace/inspect_trace.mjs REPORT --capture KEY --task TASK --view yomi
node tools/refresh-trace/inspect_trace.mjs REPORT --capture KEY --mode events --event yomi --fields sequence,fields
node tools/refresh-trace/inspect_trace.mjs REPORT --capture KEY --mode events --sequence 2137 --fields boxes --slice 0:5
node tools/refresh-trace/inspect_trace.mjs REPORT --capture KEY --mode assets
node tools/refresh-trace/inspect_trace.mjs REPORT --capture KEY --mode content --asset asset-N-data.json --fields paragraphs --slice 0:3
node tools/refresh-trace/inspect_trace.mjs REPORT --mode events --event recording.omission
node tools/refresh-trace/inspect_trace.mjs REPORT --mode overview
```

`--fields` accepts comma-separated dotted paths, including numeric indices. `--slice START:END` slices each selected array/string (or object entries) and preserves its original length. Use `--fields '$' --slice 0:5` to inspect root fields/entries. Without projection, large objects/arrays/strings are abbreviated with paths/counts; a budget-blocked item stays at the same nextOffset until narrowed. Pages contain at most 30 items, 8KiB for summary and 12KiB otherwise. Use `--offset` and optionally `--limit`; do not mistake omitted rows/keys for absence. Content reads accept only existing local files linked to the selection. Missing images/assets appear in the assets list. Images should be viewed directly through image tools using these paths.

Summary separates outcome from actual strategy, initial wait from replacement, and real drawing from previews. It includes stage/event discovery, attempts and linked reference. A captured frame can have multiple attempts or no processing; use the question's selected task, not a convenient successful task. Lifecycle queries without --capture require --event or --sequence, allowing global coverage evidence to be inspected.

## Choose evidence by question

- AX/OCR: inspect requested versus actual strategy, fallback, native read/reuse counts and stage timings. Reuse does not imply zero collection cost. Inspect raw snapshot/access/performance assets only for the unresolved part.
- Scroll: resolve the recorded baseline within session/generation/stream; never substitute an adjacent frame as the actual baseline. Compare displacement, invalidation, actual collection and final display. Detection or a preview is not committed reuse.
- Yomi: check preparation/result reason, capture scale and image dimensions, matches and changed coordinates. A before box proves neither recognition nor applied correction. A matched box is not necessarily a changed position. Inspect per-line/paragraph coordinates and source/composite only when required.
- Coverage: inspect manifest, incomplete marker, omission/failure events and missing assets. Bad row counts and sample line numbers remain visible; inspect only those lines if needed. Missing/in-progress spans cannot establish zero cost or visual correctness.

If a field's meaning is unclear, locate the event emission and consuming logic in current source before interpreting it. Confirm applicability to the recorded build. Avoid fixture-specific conclusions or code changes based solely on a report label.
