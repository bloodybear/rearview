# Rearview

Rearview is a macOS menu bar app that translates Japanese and Korean text from a selected screen region. Choose Vision, Yomi, or Hybrid for OCR, or use AX mode to read document text directly in Notion. Apple Translation runs on-device and shows the result in a mirror or overlay.

See the [user guide](user-guide/README.md) for detailed instructions in Korean, English, and Japanese.

## Features

- Japanese and Korean screen text, with optional English sentence translation (off by default)
- One-time translation of clipboard images or text in a separate window (`⇧⌘2`)
- Mirror and overlay display modes
- Automatic or manual refresh
- Optional protection for non-source text (off by default)
- Selectable translated text
- Window tracking
- Control bars compact selected labels to icons before using the overflow menu
- On-device processing
- Automatic daily update checks with optional background installation

Enable **Translate English Sentences Too** in Settings or use the **EN** toolbar
button. Predominantly Latin-script sentences are translated into the current
output language, including when non-source text protection is enabled. Japanese
characters take priority; AX code block protection stays unchanged. URLs, emails,
mentions, numbers, and punctuation are ignored only for eligibility calculations
and remain in the text submitted for translation.

In **Settings → Developer → Diagnostics**, turn on **Debug Features** to show
the OCR Debug Overlay and Refresh Trace buttons in the toolbar. A trace saves
to its own folder in `~/Documents/Rearview` by default. Choose a different
folder or name format in the same settings section. Stopping the trace from
the toolbar opens the saved report.

## Requirements

- macOS 15 or later
- Apple Silicon Mac
- Screen Recording and Accessibility permissions for live screen translation. Clipboard translation works without these permissions.
- Japanese and Korean translation language packs; English translation also requires the English pack

## Download and launch

1. Download the latest `Rearview.dmg` from the [GitHub Releases](https://github.com/bloodybear/rearview/releases) page.
2. Open the DMG and drag `Rearview.app` to the `Applications` folder.
3. Open Rearview from the `Applications` folder.

Opening Rearview again when no translation session or user window is open brings up Settings. The configured region-selection shortcut works both globally and while Rearview is active.

Because Rearview is currently distributed without Apple notarization, macOS may block the first launch.

If macOS shows a security warning:

1. Try opening Rearview once.
2. Open **System Settings → Privacy & Security**.
3. Click **Open Anyway**, then confirm **Open**.

### Terminal alternative

Remove the download quarantine attribute with Terminal:

```sh
xattr -dr com.apple.quarantine "/Applications/Rearview.app"
open "/Applications/Rearview.app"
```

## Build

```sh
swift build
swift test
```

## Prepare a release

Put the next release's files in the local `release-draft/` directory.

| File | Used for |
| --- | --- |
| `release-notes.md` | Description prepended to GitHub's generated release notes |
| `whats-new.json` | In-app announcement with `ko`, `en`, and `ja` non-empty lists |
| Media files | Optional images bundled as HEIC and MP4s published as GitHub release assets |

Each item requires `title` and `body`. Optional fields are `symbol` (an SF
Symbols name) and `mediaAsset` (a PNG, JPEG, WebP, or MP4 filename in
`release-draft/`). Build with `scripts/package_app.sh dev` and choose
**Preview What’s New…** in the development app.

With FFmpeg installed, convert a screen recording to
`release-draft/overlay-demo.mp4` using:

```sh
scripts/convert_whats_new_video.sh "/path/to/Screen Recording.mov" overlay-demo.mp4
```

Export `REARVIEW_SIGNING_IDENTITY` with your local Keychain identity before
packaging or publishing. Set `REARVIEW_SPARKLE_KEY_ACCOUNT` if your Sparkle
key uses an account other than `ed25519`. You can keep these settings as shell-compatible
`NAME=value` assignments in the ignored `scripts/local/local.env` file.
Load them in a subshell to export the variables for a single command.

```sh
(set -a; . ./scripts/local/local.env; set +a; scripts/release.sh --dry-run)
```

Run `scripts/release.sh --dry-run` to inspect the inputs and
`scripts/release.sh` to publish. The script assigns the version, asks
before skipping missing inputs, and records the packaged announcement in
`Resources/WhatsNew/<version>.json` alongside the appcast update.

## Privacy

Screen captures, OCR results, and translations are processed locally. Rearview does not send screen content to an external translation service. By default, mixed text is translated as one unit to preserve context; the optional non-source text protection mode preserves English, Korean, and numeric text but may reduce translation context.

## Notion AX fixtures

The [Notion fixture manager](notion-fixtures/fixture) creates and restores developer-local Notion documents for AX testing. It uses Python and the official `ntn` CLI.

```sh
python3 -B notion-fixtures/fixture --help
python3 -B notion-fixtures/fixture scenario --help
```

## Repository files

Commit the source, tests, dependency locks, fixtures, templates, and instructions needed to build, test, release, or reproduce a product behavior from a fresh clone. Keep local settings, credentials, build products, release drafts, diagnostic captures, and generated reports out of Git. Keep reusable benchmark commands and findings that explain product decisions. Store one-off investigation notes and raw results under ignored local paths.

## Uninstalling or resetting Rearview

Run the removal tool as the logged-in user, without `sudo`:

```sh
/bin/zsh scripts/uninstall.sh
```

New releases attach the snapshotted `uninstall.sh` beside the ZIP and DMG.
For a downloaded standalone copy, use `/bin/zsh ./uninstall.sh`. Without options,
its target is **Rearview**. It previews the selected app, running processes and
cleanup paths, then asks for confirmation. `dev` selects **Rearview development
build**, whose preferences and permissions are separate.

| Option | Behavior |
| --- | --- |
| `dev` | Select the development build |
| `--app-path PATH` | Select a specific app copy; its Bundle ID must match |
| `--lang auto\|ko\|en\|ja` | Message language; automatic selection follows macOS preferred languages, then English |
| `--dry-run` | Preview only, with no quit, file, login-item or permission changes |
| `--keep-app` | Keep the app bundle while resetting its state |
| `--keep-permissions` | Preserve macOS permissions |
| `--include-shared` | Also remove shared profiling reports, debug transcripts and diagnostic temporary files |
| `--yes`, `-f` | Skip confirmation; fail instead of waiting for manual work |
| `--help`, `-h` | Show help |

The default cleanup unregisters the target login item, quits only processes with
its Bundle ID and waits for them to exit, backs up and clears UserDefaults, resets
that app's macOS permissions, and moves the selected app and its preferences,
saved window state, Application Support, Caches and HTTPStorages directories to
a private folder in the Trash. The backup contains `preferences.plist` and a
`manifest.txt` of moved paths. No other account's preferences or permissions are
reset. Removing an app in `/Applications` does remove that shared app bundle.

Saved images and exports outside those app-owned folders are preserved. Shared
diagnostics are preserved unless explicitly selected. The tool never empties the
Trash or removes system translation language packs, signing certificates or
Keychain entries. Files can be recovered from the Trash; reset macOS permissions
must be granted again. Emptying the Trash is not required for a first-run test.

New app bundles advertise the login-item cleanup command. For older app copies,
or when the app is missing, the tool asks you to remove or verify the login item
in System Settings. With `--yes`, it stops before data removal if that check cannot
be completed automatically. Multiple discovered app copies require `--app-path`;
there is no arbitrary default selection or automatic privilege elevation.

```sh
# Inspect the exact cleanup scope.
./scripts/uninstall.sh --dry-run
# First-run test of an installed development build.
./scripts/uninstall.sh dev --keep-app
# Reset development settings/caches while keeping permissions.
./scripts/uninstall.sh dev --keep-app --keep-permissions
```

Exit statuses: `0` completed or dry run, `1` failed/partial/manual work required,
`2` invalid arguments or preflight failure, `130` cancelled/interrupted. Already
absent files are harmless, but an unverifiable login item or failed permission
reset is not reported as complete. Interrupted or partially completed operations
are not automatically rolled back.

Script tests use isolated filesystem fixtures and a simulated OS backend; they
never reset the developer's actual permissions or stop their running app:

```sh
python3 -m unittest discover -s Tests/ScriptTests -v
```

### OCR engine

Settings → Translation & Recognition → OCR Engine offers three choices.

| Choice | Automatic OCR | Manual OCR and AX image OCR |
| --- | --- | --- |
| Vision | Configured realtime and refinement workflow | Vision |
| Yomi | Single pass with the bundled CJK model and four Go line workers | Yomi |
| Hybrid (Yomi + Vision) (default) | Vision confirmation with optional Yomi assistance | Vision |

AX and all three OCR choices share a sampled change detector. Sensitivity
controls how it responds to small edits. The 32×24 grid helps estimate
movement. The detector holds an isolated caret-shaped change for up to
800 ms so a blinking insertion point can return to its original state
without triggering another recognition pass.

Hybrid follows the mirror and overlay update style. Progressive display
keeps translations whose source pixels still match, moves verified rows
during vertical scrolling and can show early Yomi translations. Atomic
display keeps the previous result until the next complete screen is ready.
It can still use Yomi recognition from the same capture to supplement Vision.
Both styles can restore a previously confirmed screen on an exact pixel match.
Vision starts immediately on the first screen. After edits or movement, its
timing depends on the configured intervals and whether changes continue.
A Yomi failure in Hybrid leaves Vision available. Standalone Yomi reports
its own errors. The AX text path is independent of the OCR engine choice.

AX uses native coordinates on the first refresh of a new, moved or resized
selection and on the final refresh after motion settles. When AX coordinate
correction is on, subsequent screen changes and manual refreshes of the
same selection use Yomi to align the AX text with the capture.

Each choice saves its own intervals, confidence filters and font size
corrections. Hybrid has separate settings for Yomi previews and Vision
confirmation. The [balanced preset](tools/partial-ocr/SETTINGS_PROFILES.md)
uses 250 ms for Yomi, 500 ms for Vision and 50 ms for partial updates.
Rearview keeps a saved engine choice on upgrade. With no saved choice,
including after Reset All Settings, it uses Hybrid.

See the [automatic refresh measurements](tools/partial-ocr/REFRESH_ARCHITECTURE.md)
and [hybrid OCR limitations](tools/partial-ocr/HYBRID_OCR.md) for the difference
between a quick redraw and a newly translated line.

The translation queue wakes when work arrives and sends short batches to
Apple Translation. This helps a new screen get its first result sooner when
the previous screen still has queued text. A long paragraph already submitted
can still delay the next result. See the [Japanese-to-Korean measurements](tools/translation/RESULTS.md)
and [local benchmark instructions](tools/translation/README.md).

Building Yomi requires Go 1.27+ (`GO=/path/to/go` is supported). The build also
checks Homebrew, `/usr/local/go`, and `~/.local/share/rearview/toolchains/go`
when Go is absent from PATH, including GUI rebuilds. Run
`scripts/build_yomi.sh` after `swift build` for an unbundled debug executable.
`scripts/package_app.sh` builds, embeds and signs the bridge automatically; users
of the packaged app do not need Go or a model download. See
[OCR integration and verification](tools/yomi-bridge/INTEGRATION.md).
