# Rearview Yomi bridge

Production uses the original embedded CJK model at Yomi commit
`580eb0274bbcbca7ce1b8997f6fcb6cef1994d95`, pinned in go.mod/go.sum. Exactly four
line workers are used for every image size. No reduced/fine-tuned model or
Core ML backend is selected. There are no runtime model downloads.

Build with Go 1.27 or newer and the macOS SDK:

```sh
scripts/build_yomi.sh
REARVIEW_SIGNING_IDENTITY='Rearview Development' scripts/package_app.sh dev
```

Set `GO` to the Go executable if it is outside PATH. The build script defaults to
the Swift debug binary directory. Packaging builds into `.build/yomi` and copies
the signed dylib into `Contents/Frameworks`; weights are embedded in that dylib.
A Swift-only build still supports Vision; run the bridge build before using Yomi.

C ABI: NewRequest owns a context token; ReadRequest borrows RGBA until it returns;
Cancel can be called concurrently; Release cancels and removes the token after
ReadRequest finishes. Free releases returned JSON. An OCR caller serializes page
requests; Yomi parallelizes up to four lines within each request. Upstream
cancellation stops not-yet-started lines, not a convolution already running.
Never dlclose the Go runtime: its background threads can outlive a call.

Yomi and Go notices are included beside this file and copied into the app.
The original model's character repertoire and UI icon false positives remain
limitations. Confidence is a model score, not a calibrated probability shared
with Vision.

`Rearview --verify-yomi <repo-root> <output.json> [--sustain-seconds 600]`
checks the retained 266-image end-to-end corpus against the original Go 4-worker
outputs, product character geometry, cancellation/recovery, and resident-image
product-service timings. It requires the existing local POC data, but does not
change preferences. The command works in development and production packages.

User-facing behavior and measured integration evidence are documented in
[INTEGRATION.md](INTEGRATION.md).
