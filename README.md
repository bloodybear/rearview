# Rearview

Rearview is a macOS menu bar app that translates Japanese and Korean text from a selected screen region. It uses Apple Vision for OCR and Apple Translation for on-device translation, then displays the result in a mirror or overlay.

See the [user guide](user-guide/README.md) for detailed instructions in Korean, English, and Japanese.

## Features

- Japanese, Korean, and English screen text
- Mirror and overlay display modes
- Automatic or manual refresh
- Optional protection for non-source text (off by default)
- Selectable translated text
- Window tracking
- Control bars compact selected labels to icons before using the overflow menu
- On-device processing
- Automatic daily update checks with optional background installation

## Requirements

- macOS 15 or later
- Apple Silicon Mac
- Screen Recording permission
- Japanese and Korean translation language packs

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
| `whats-new.json` | In-app announcement with `ko`, `en`, and `ja` lists of one to three items |
| Referenced `*.mp4` | Optional videos uploaded as GitHub release assets |

Each announcement item has a `title`, a `body`, and an optional `videoAsset`
containing the video's filename. Build with `scripts/package_app.sh dev`
and open **Preview What’s New…** from the development app's menu to review the
current draft.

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

The independent [Notion fixture manager](notion-fixtures/README.md) creates and restores developer-local Notion documents for AX testing. It uses Python and the official `ntn` CLI.
