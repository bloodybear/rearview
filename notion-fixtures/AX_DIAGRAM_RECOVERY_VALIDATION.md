# Diagram text recovery and expanded viewer validation

2026-11-22

## Change

- Selected AXButton controls inside `notion-code-block` use a 128-descendant internal text traversal limit. Other controls retain 64; depth and incomplete-result handling are unchanged. Both product and evaluation resolvers pass the same limit. The diagnostic `nodeLimit` records the effective value.
- The existing image viewer detector also accepts the observed default-overlay → group → group → AXImage leaf structure of expanded Mermaid diagrams. It uses collected roles and ancestry, without new AX queries, title matching, CSS hashes, or screen-position classification.
- Existing viewer background exclusion, image OCR, body-retention suppression and scroll-preview suppression apply to these diagrams. Viewer descendants (including recovered toolbar text through `controlTextOwner`) are exempt from background exclusion.

## Verification

- `swift test --filter 'NotionAXCoreTests|NotionAXEvaluationTests|AXBodyRetentionTests'`: 99 tests, 2 opt-in tests skipped, 0 failures. Coverage includes a tree that fails at 64 but completes at 128, stopping at 128, diagram viewer fit/zoom and toolbar/idle variants, rejection of unrelated overlay contents, and existing raster viewer tests.
- Signed development build and `run_ax_prototype.py --collector rearview media-i04-diagram media-i02 rich-tab-checks`: 3/3 replay, collection, translation and standard HTML reports succeeded.
- [Batch report](evaluations/batch-20261122T054137.698602Z/index.html). Diagram controls completed at 48 and 24 visited nodes, 71 and 47 resolver calls, effective limit 128 and no stop reasons. These small trees already finish below 64; increasing the ceiling does not force more visits.
- Additional live interaction used the verified replay geometry, then explicitly opened the viewers, operated their plus controls and closed them. These are supplemental viewer states, not additional registered scenarios:

| State | Viewer detected | Selected text candidates | Evidence |
| --- | --- | --- | --- |
| Diagram fitted | true | 0 | [Report](evaluations/20261122T054259Z-7e907c6a9072/3A21A8F2-FEC6-4949-9CD2-3DC9377FAB41/index.html) |
| Diagram plus, 150% | true | 1: viewer toolbar `150%`, no background text | [Report](evaluations/20261122T054259Z-7e907c6a9072/383C3993-B0D0-4BA3-B702-01EF708AAEC4/index.html) |
| Diagram closed | false | 19 | [Report](evaluations/20261122T054259Z-7e907c6a9072/DB30B9F1-A9F5-4011-B289-BC1ABE4E8A02/index.html) |
| Raster image fitted | true | 0 | [Report](evaluations/20261122T054356Z-a139087524e0/1ACB6E8B-F77A-4EF2-A161-1E7007E0B3DF/index.html) |
| Raster image plus, 200% | true | 1: viewer toolbar, no background text | [Report](evaluations/20261122T054356Z-a139087524e0/3AAB514D-7BD3-4D9E-806E-28F728114EF2/index.html) |
| Raster image closed | false | 4 | Collection `20261122T054356Z-a139087524e0/1F0003CF-ED58-4598-8EA7-A6B866B84156` |

The diagram 150% and raster image 200% product-rendered composites were visually inspected: no background translation covers the enlarged content. Expanded diagrams use the image OCR path because their live AX exposes an image, not native text labels.

## Limits

128 is a bounded fix, not unlimited diagram support. Larger/deeper diagrams and AX errors remain explicitly incomplete. The original user document from the diagnostic archive was not replayed in this fixture validation; the over-64 recovery behavior is verified with synthetic traversal tests. OCR recognition/translation quality and text cut off by zoom are not corrected by this change. No new diagnostic schema or skill procedure is required: the existing traversal diagnostic already reports the actual limit and stop reasons.
