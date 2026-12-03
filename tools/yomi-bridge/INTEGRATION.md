# OCR engine integration

The global OCR Engine menu is under Settings → Capture and Recognition → OCR
Execution. Vision is the default, including existing installations. Unknown
stored values resolve to Vision. Reset Settings removes `ocr.provider`.

Vision keeps its existing text/document request, scaling, language configuration,
confidence/language filtering, geometry and refinement behavior. The historical
`REARVIEW_YOMI_*` environment variables no longer override product OCR selection;
the isolated `--yomi-poc` command remains available in development builds.

Yomi uses only the original CJK model and Go 4-worker path for full screens and
ROIs. The same choice applies to realtime/refinement OCR and OCR of AX image
regions. AX native text and math extraction/translation policies are unchanged.
Vision-specific settings are retained but disabled while Yomi is selected; Yomi
does not apply Vision's image enlargement, minimum-height or language correction.
Common scheduling, translation routing, confidence filtering and color sampling
are retained. A Yomi line score is the minimum of its word scores; it is not a
Vision-calibrated score. Missing alternative candidates are left missing.

Capture frames carry pixels-per-point metadata into OCR, including still captures
and AX image crops. A normalized bottom-left ROI is clipped to the image and
converted to an integral top-left pixel crop. Returned boxes are restored to the
full frame. The app's line rectangle keeps the detector crop's full horizontal
extent and uses the union of word ink heights. Upstream `Line.Box` has vertical
crop padding that must not drive font sizing. Word/character horizontal bounds
are CTC alignment estimates, so shrinking masking to those edges leaves source
glyphs at the sides. No padding constants or fixture-specific corrections are used. The original crop/word/character boxes
are preserved in `ocr-yomi-native-*.json` in diagnostics. Native rune boxes are grouped for Swift grapheme clusters; inserted
word-separator spaces use the gap between adjacent word boxes. Native character
fragments survive AX crop remapping without uniform repartitioning.

Changing engines cancels old work and invalidates OCR/image results and change
tracking. Existing generation/revision guards discard late results. An active
session reprocesses its latest frame; a paused session applies the choice when
resumed. Image-recognition cache identity includes provider, pinned model and
capture scale. Text-translation caches keep their existing policy keys.

The product serializes Yomi page calls, with four internal line workers. Go
request tokens make cancellation safe across the Swift/C boundary. Already
running convolutions can finish before cancellation returns. Errors are surfaced
through the existing session failure UI and diagnostics; no automatic Vision
fallback changes the user's chosen engine.

The app embeds and signs the Go dylib (including weights), and includes Yomi/Go
license notices and `yomi-build.json`. The build verifies module checksums and the
original model weight SHA-256. Go is a build dependency, not an end-user runtime
dependency. No model installation or network is required at runtime.

## Verification record

Measured results, report links, reproducible commands and known limits are recorded
in `VALIDATION.md` alongside this document. Raw captures, verification JSON and
logs are retained under `.local/yomi/integration/` (screen content is local only).
