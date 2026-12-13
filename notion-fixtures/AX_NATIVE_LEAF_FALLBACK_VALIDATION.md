# Native leaf fallback / partial extraction

2026-11-22. Implements the local `rearview-ax-partial-fix-prompt.md` request. Initially prepared without a commit; committed after the user subsequently requested it. No push.

## Changes

The app's SessionCoordinator uses NotionAXCore; the standalone NotionAXEvaluation executable has separate ParagraphLines and ControlTextResolver implementations. Both now use AXTextRecoveryPolicy for recovery decisions. Their existing differences in cancellation, parent-frame verification and scroll-bound geometry ordering are preserved.

- A multi-leaf parent span with `native_leaf_text_mismatch` retries native line collection on each actual text leaf. The original parent observation remains in `sourceComparison`; U+FFFC-normalized equality is recorded separately. Placeholder removal is comparison-only: native marker offsets and ordinary text are never rewritten. A placeholder-only mismatch also uses independent leaf ranges rather than treating shortened text as if it shared the original range.
- Successful fallback leaves become separate paragraph units with native leaf frames and local UTF-16 offsets. Native line rectangles are retained. No rectangle unions or fabricated chip text are used. Math segments continue to use their existing segmented paragraph path.
- Failed/empty/incompletely covered leaves remain unavailable for translation. The Collector's existing partial rule is retained: it evaluates the resulting leaf statuses rather than exempting a control mismatch by role. Thus a successful fallback no longer makes the frame partial, while an unsuccessful fallback still does.
- Ordinary control titles are replaced only if recovered text covers the complete title after whitespace/U+FFFC comparison normalization. A checkbox or first line alone cannot replace a multiline title. Coverage uses already-read strings, with no extra AX calls. Fully enumerated internal SVG/sidebar paths retain their existing behavior because their titles can describe an action rather than their contents.
- An uncovered retained control whose native leaf source still lacks its title is marked `control_title_not_covered`; it cannot silently translate only the checkbox as a successful whole cell.

There is no new traversal budget. Native retries occur only after an observed multi-leaf source mismatch and use existing query/deadline/cancellation controls.

## Regression coverage

`swift test --filter 'NotionAXCoreTests|NotionAXEvaluationTests|AXBodyRetentionTests'`

104 tests, 2 existing opt-in skips, 0 failures. Log: `/tmp/ax-partial-regression-final.log`.

Five added tests cover filter-chip toolbar leaves; hover U+FFFC/title and emoji UTF-16 preservation; a failed/empty leaf; rejection of checkbox/first-line title coverage; and prevention of successful checkbox-only translation when the original title remains uncovered. These exercise shared recovery decisions and final paragraph construction using synthetic native probe outputs. They do not emulate Chromium's private marker API.

## Live scenario validation

`REARVIEW_SIGNING_IDENTITY='Rearview Development' python3 notion-fixtures/tools/run_ax_prototype.py --collector rearview database-nowrap-left database-wrap-left database-filter-property-popup rich-r04`

Signed development build, replay, AX collection, JA→KO translation and fixed HTML reports completed for all 4/4 scenarios. All collection statuses were `complete`. Log: `/tmp/ax-partial-validation.log`. [Batch report](evaluations/batch-20261122T060841.291946Z/index.html).

| Scenario | Selected | Total AX calls | Range calls | Report |
| --- | ---: | ---: | ---: | --- |
| database-nowrap-left | 54 | 2747 | 218 | [HTML](evaluations/20261122T061003Z-5b3dd45a478e/65AB3FFD-2E16-47AE-BC51-81F5F71A6464/index.html) |
| database-wrap-left | 30 | 1979 | 141 | [HTML](evaluations/20261122T061024Z-f7b0e6083506/ACAC6C00-576F-4B95-8863-9E71E5F6BD38/index.html) |
| database-filter-property-popup | 9 | 255 | 36 | [HTML](evaluations/20261122T061045Z-9700530c41b4/4AD275D2-ED34-4A0C-9AA4-37483EAE0FC0/index.html) |
| rich-r04 | 48 | 1667 | 140 | [HTML](evaluations/20261122T061105Z-dd21d6628b97/1BD6CF8A-4D3C-44A9-B566-A804661FC14B/index.html) |

The baseline `database-nowrap-left` run also had 54 selected candidates, 2,747 total AX calls and 218 range calls; those counts are unchanged after the fix. This is evidence for that unchanged path, not a universal performance bound. The 4 live captures had no leaf-fallback probes and no failed title-coverage checks. The popup scenario opens filter-property selection; it does not reproduce the original document's applied filter chip. Consequently these runs establish integration/regression behavior, while the new fallback branch is verified with synthetic probe tests. Full visual translation quality and original-document prefetch/UI behavior are not certified by these runs.

## Verification limits

The referenced `/Users/al03175876/Documents/Rearview-Diagnostics-2026-11-22T05-50-36Z` archive and frame A562E119-B049-4CCD-871B-9075613333A8 are unavailable on this machine. The user authorized proceeding without that evidence. Nothing in that archive was modified.

The original filtered document, hover row 302 and Milestones nodes 256/284/316 were not replayed. The checkbox-only replacement is a code-supported failure possibility with regression coverage, not a confirmed diagnosis of those unavailable nodes. If the Japanese title is not exposed through usable native text ranges, the new guard reports incomplete extraction; it does not invent geometry for the AXTitle. Live status-bar/prefetch resumption on that original document is therefore unverified.

## 2026-12-13 · Split control titles

Rearview and the SwiftPM evaluation executable now use the same control resolver in NotionAXCore. The standalone research scripts retain their original marker probes. The following changes supersede the November single-leaf control lookup.

- A matching first leaf still ends the search. When that leaf is a proper fragment of the title, the resolver tries the other endpoint of the existing native range unless it already did so. Two distinct, owned text elements must pass the frame filters and account for the whole title in order. Whitespace and embedded object normalization affect comparisons only. The original text, coordinates and line ranges remain independent.
- If needed, the resolver checks the native range string before inspecting up to 16 actual descendants in document order within the collection deadline. External label references are excluded. A missing element, incomplete walk, invalid geometry or mismatched title prevents replacement. The existing SVG and sidebar paths can still handle action titles independently of displayed text.
- Diagnostics record the extra calls and native observations under `controlTextResolution.titleRetry`. A retry through the internal tree retains `requiresTitleCoverage` so it cannot bypass the paragraph check.

On Notion 7.44, both reported database view tabs returned only their leading emoji on the first probe. With identical 480 × 150 source captures, both went from `source_unavailable` to rendered Japanese-to-Korean labels. The resolver used 11 calls per affected tab, up from 6, without any internal walk. This excludes downstream range and translation work. A separate progressive overlay run confirmed both labels were drawn. The second line's 102 pt bounds were clipped to its 101 pt owner. Its final character remained visible.

A local Chromium fixture verified the bounded fallback for three leaves and for an unavailable start anchor. A single intact label used 11 calls in both builds. `AXControlTitleTests` covers rejected partial and out-of-order replacements, unrelated owners, duplicate handles, tiny or outside frames, and the paragraph guard.
