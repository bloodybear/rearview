# Rearview User Guide

Rearview is a menu bar app for recognizing and translating text in a selected area of the macOS screen. It can translate Japanese to Korean and Korean to Japanese. Text recognition and translation are processed entirely on your Mac, and screen content is not sent to external servers.

## Table of Contents

- [1. Before You Use Rearview](#1-before-you-use-rearview)
- [2. Installation and First Launch](#2-installation-and-first-launch)
- [3. First Translation](#3-first-translation)
- [4. Using Mirror and Overlay](#4-using-mirror-and-overlay)
- [5. Translation Refresh and Capture Target](#5-translation-refresh-and-capture-target)
- [6. Using Translation Results](#6-using-translation-results)
- [7. Settings](#7-settings)
- [8. Default Shortcuts](#8-default-shortcuts)
- [9. Troubleshooting](#9-troubleshooting)

## 1. Before You Use Rearview

### Supported Environment

- macOS 15 or later
- Apple Silicon Mac

### Recognition Targets

Rearview aims to recognize text rendered on screen by apps or the system accurately and quickly. Handwriting and images captured with a camera may also be recognized by OCR, but they are not optimization targets, so recognition accuracy is not guaranteed.

Both Japanese-to-Korean and Korean-to-Japanese translation are supported. The default setting is Japanese-to-Korean, and you can choose the translation direction in `Settings → Translation & Recognition`.

## 2. Installation and First Launch

### Install the App

1. Download the latest `Rearview.dmg` from [GitHub Releases](https://github.com/bloodybear/rearview/releases).
2. Open the DMG and drag `Rearview.app` to the `Applications` folder.
3. Launch Rearview from the `Applications` folder.

Rearview requires a macOS security check when it is launched for the first time.

### When First Launch Is Blocked

1. Launch Rearview once.
2. Open **System Settings → Privacy & Security**.
3. Select **Open Anyway** and then open the app.

Instead of using System Settings, you can also run the following commands in Terminal in order.

```sh
xattr -dr com.apple.quarantine "/Applications/Rearview.app"
open "/Applications/Rearview.app"
```

### Allow Screen Recording Permission

1. Launch Rearview.
2. Open System Settings from the permission notice.
3. Allow Rearview under **Privacy & Security → Screen & System Audio Recording**.
4. Quit and relaunch Rearview after changing the permission.

### Prepare Translation Language Packs

When you run a translation for the first time, you may see a notice that the Japanese and Korean translation language packs are required. Follow the instructions to install the language packs, then run the translation again.

### Revisit What’s New

From the Rearview menu bar icon, choose **About Rearview…** and click **See What’s New** below the version number. This button appears only when the installed version includes a feature overview.

## 3. First Translation

1. Choose **Select Area…** from the Rearview icon in the menu bar, or press `⌘⇧1`.
2. Drag over the area containing the text to translate.
3. Wait for OCR and translation to finish.
4. Check the translation result in the mirror window.

**Tip**

- To capture only a specific app, specify the target in **Choose Capture App** (`⌘E`) on the toolbar.

### Translate Clipboard

Copy an image or text, then press `⇧⌘2` or choose **Translate Clipboard** from the menu bar. This works without Screen Recording or Accessibility permission. Rearview reads the clipboard only when you run the command.

- Images take priority when both formats are present. Configure image recognition in **Settings → Translate Clipboard**.
- Text is translated by paragraph without OCR. Copying preserves only the original line breaks.
- By default, each command restores 100% zoom and sizes the window to the content. Scroll to see larger content. Press `⌘W` to close just the clipboard window.
- Press `⇧Space` in the window to switch between the original and translation. You can also search, select, copy, save an image, and zoom.
- Run the command again to replace the contents of the same window. Changing the direction, English translation, or non-source text protection retranslates the retained original. These options and background opacity are saved when you close the window. Live translation continues independently.

## 4. Using Mirror and Overlay

### Choose Display Mode

Use **Switch Mirror/Overlay Mode** (`⌘2`) on the toolbar to switch the display mode.

| Mode | Description |
| --- | --- |
| Mirror | Displays the translation result in a separate window. |
| Overlay | Displays the translation result over the selected area of the screen. |

### Adjust the Mirror Window

- **Always on Top** (`⌘7`): Keeps the mirror window above other windows.
- **Follow Selection Size** (`⌘8`): Resizes the mirror window when the selection size changes.
- **Translation Background Opacity**: Adjusts how visible the translation background is in the mirror window.
- **Zoom Out** (`⌘-`), **Actual Size** (`⌘0`), **Zoom In** (`⌘=`): Adjusts the mirror display scale.
- **Trim Empty Space** (`⌘9`): Reduces excess space in the mirror window while preserving the image size.

### Adjust the Overlay

- The opacity of the translation display area can be adjusted separately for active and inactive states.
- The opacity of the toolbar can be adjusted separately for active and inactive states.
- When **Ignore Mouse Events in Selection** (`⌘7`) is enabled, the overlay does not intercept mouse input and passes it to the app behind it. It is enabled by default.

### Dock the Mirror Window

The mirror window can be docked above, below, to the left, or to the right of the selected area.

- **Dock Top** (`⌘↑`)
- **Dock Bottom** (`⌘↓`)
- **Dock Left** (`⌘←`)
- **Dock Right** (`⌘→`)

In Mirror mode, running the docking shortcut for the same direction again undocks the window. In Overlay mode, docking buttons and the docking menu are hidden, but pressing a direction shortcut switches to Mirror mode and docks the window in that direction. `W`, `S`, `A`, and `D` can be used without modifier keys on the area-selection screen, and pressing a direction key while previewing in Overlay switches to a mirror docking preview in the same way.

## 5. Translation Refresh and Capture Target

### Automatic and Manual Refresh

The default is **Automatic Refresh**. When a screen change is detected, the current selection is recognized and translated again.

- Use **Switch Refresh Mode** (`⌘6`) on the toolbar to switch between automatic and manual refresh.
- In automatic refresh, use **Pause/Resume/Translate Now** (`Space`) to pause and resume translation.
- In manual refresh, use **Pause/Resume/Translate Now** (`Space`) to translate the current area.
- **Translate Now** (`⌘⌥1`) immediately captures and translates the current area.

### Choose Capture App

You can specify an app in **Choose Capture App** (`⌘E`) on the toolbar to use it as the translation target. Only apps behind the selected area can be selected.

### Track Target App Window

Enable `Settings → Region & Input → Track Target App Window` to keep the selection at the same distance from each edge as the target window moves or resizes.

## 6. Using Translation Results

### Select and Copy Text

- Enable **Selection Mode** (`⌘D`) to select recognized source text and translations.
- **Select All** (`⌘A`): Selects all currently recognized text and translations.
- **Copy Selection** (`⌘C`): Copies the selected text.
- **Copy and Deselect** (`⌘X`): Copies the selected text and then clears the selection.
- **Copy All** (`⇧⌘C`): Copies all source text and translations in reading order.
- **Search Text** (`⌘F`): Searches the currently recognized text and translations.

### Copy and Save Images

- **Copy Image** (`⌃⌘C`): Copies an image of the current translation area to the clipboard.
- **Save Image** (`⌘S`): Saves an image of the current translation area as a PNG file.
- The image save folder and filename pattern can be changed in `Settings → General → Save Image`.

The following tokens can be used in the filename pattern.

`{yyyy}`, `{MM}`, `{dd}`, `{HH}`, `{mm}`, `{ss}`, `{counter}`

### Translate English Sentences Too

Off by default. Enable it under Settings → Translation & Recognition or use the `EN` toolbar button. English is translated into Korean for Japanese→Korean and into Japanese for Korean→Japanese. Eligible sentences contain at least 80% Latin letters, three Latin words, and 12 Latin letters. Japanese characters take priority. URLs, emails, mentions, numbers, and punctuation are ignored only when deciding eligibility; they are not removed from the source. English prose is translated regardless of Protect Non-Source Text; AX code block protection remains unchanged. An English translation language pack may be required on first use.

### Protect Non-Source Text

When `Protect Non-Source Text` is enabled, English, the opposite language, and numbers outside the source language are excluded from translation and kept unchanged. As a result, the text is split and the translation context may be divided.

When this feature is disabled, the full mixed text is processed as one translation unit, which can preserve context, but English, the opposite language, and numbers may also be translated or changed. The default is off.

## 7. Settings

Choose **Settings…** (`⌘,`) from the Rearview icon in the menu bar.

### General

| Setting | Description |
| --- | --- |
| Launch at macOS Login | Launches Rearview automatically after login. |
| Display Language | Selects the language used for menus, settings, and the translation UI. |
| Automatically Check for Updates | Checks for new updates in the background once a day. |
| Automatically Download and Install Updates | Downloads updates and installs them the next time the app quits. |
| **Reset All Settings** | Restores shortcut, display, capture, OCR, and update settings to their defaults. macOS permissions are not changed. |
| Image Save Folder | The default folder for saved PNG files. |
| Image Filename Pattern | The filename format used for saved images. |

### Translation & Recognition

Set the translation direction, English translation and non-source text protection. AX reads document structure when capturing Notion alone. AX coordinate correction aligns translations during scrolling. Other targets use OCR.

**Hybrid** is the default OCR engine. Rearview keeps your saved choice on upgrade.

- **Vision**, **Yomi** and **Hybrid** save their filters, font size corrections and refresh settings separately. Existing preferences are copied once on upgrade.
- Hybrid reads with Yomi first and confirms with Vision. Manual refresh uses Vision. Font size and language apply to confirmation. Set the preview font size and confidence filter in **Advanced OCR**.
- In standalone Vision, Advanced OCR includes automatic and manual strategies, refinement conditions, input scale and language correction.

### Clipboard translation settings

In **Settings → Translate Clipboard**, configure translation, presentation, window behavior and image OCR independently of live translation. Change the global shortcut in **Shortcuts**.

- **Initial zoom** and **Window size** apply on the next command. The specified zoom can range from 5% to 1,600%. Translation progress preserves manual zoom and window adjustments.
- To review multiple images in the same space, choose **Fit to window** and **Keep until window closes** for window size, then drag the window edge. To read at the original size, switch the initial zoom to **Start at specified zoom** and set it to 100%.
- **Remember last zoom** and **Remember last window size** restore manual adjustments across app launches. Temporary changes for search or notices are ignored.
- Translation updates are progressive by default. **Auto** background opacity uses 96% for images and 100% for text. A custom value applies to both.
- Choose Vision or Yomi under **Image recognition**. Each engine retains its own font correction and confidence filter. **Advanced OCR** also includes Vision execution and input scaling.
- New installations use Vision refinement immediately. On upgrade, the previous translation and OCR settings are copied once. Hybrid maps to the realtime Vision pass previously used for clipboard images. Resetting all settings also clears remembered zoom and size.

### Display

**Translation updates** applies to the mirror and overlay. **Progressive** is the default. It keeps verified translations in place and shows results as they become ready. **All at Once** replaces the screen when the complete result is ready. Saved choices are preserved.

Adjust the mirror’s always-on-top setting, background opacity and selection size tracking here, along with overlay and control bar opacity.

### Region & Input

- Area Interaction affects the border and move tab. They remain available whenever Rearview is active, even with **While Holding Modifiers** selected.
- **Pass mouse input to the underlying app** lets you work through the overlay. Hold the interaction modifiers (⌥ Option by default) before clicking to select translated text, even with **Always Enabled** selected.
- Adjust target window tracking and border opacity here.

### Refresh & Performance

| Setting | How to use it |
| --- | --- |
| Refresh Performance | Try **Reduce CPU Usage** (6 fps) for screen sharing, **Balanced** (default, 12 fps) for reading or **Responsive** (20 fps) for fast scrolling. FPS refers to capture speed. |
| Change Sensitivity | Lower it for frequent unwanted updates or raise it for small edits. The default is **Normal** in both display styles. |
| Advanced refresh settings | Adjust full and partial intervals, partial updates and scroll reuse for AX and all three OCR modes. Disabling partial updates suspends scroll reuse and preserves its saved state. |
| Restore Custom | Restore your last manual timing changes after trying a preset. |
| Restore Performance Defaults | Reset timing, sensitivity and refresh optimizations. Shortcuts, recognition mode and display style stay unchanged. |

Presets adjust capture speed, intervals and delays across modes. Sensitivity, partial updates and scroll reuse are independent. Minimum intervals limit automatic restarts. Hybrid has separate preview and confirmation intervals, a minimum delay between Yomi previews and a wait for motion to stop before Vision confirms. A single vertical stroke may take up to 800 ms to distinguish from a blinking caret.

### Shortcuts

In Shortcut settings, you can change or remove global shortcuts, translation session controls, text selection, mirror size, and area-selection shortcuts. If a new shortcut is already in use, **Already Used — Try Again** is displayed.

## 8. Default Shortcuts

Shortcuts can be changed in `Settings → Shortcuts`. The table below shows the defaults.

### Global Shortcuts

| Action | Default Shortcut |
| --- | --- |
| **Select Area** | `⌘⇧1` |
| **Translate Now** | `⌘⌥1` |
| **Translate Clipboard** | `⇧⌘2` |
| **Activate Translation Display** | `⌃⌥1` |

### Translation Session and Display Controls

| Action | Default Shortcut |
| --- | --- |
| **Open Settings** | `⌘,` |
| **Stop Translation** | `⌘W` |
| **Choose Capture App** | `⌘E` |
| **Toggle AX/OCR Mode** | `⌘1` |
| **Switch Mirror/Overlay Mode** | `⌘2` |
| **Switch Translation Direction** | `⌘3` |
| **Translate English Sentences Too** | `⌘4` |
| **Toggle Non-Source Text Protection** | `⌘5` |
| **Switch Automatic/Manual Refresh** | `⌘6` |
| **Toggle Mode-Specific Display Action** | `⌘7` |
| **Pause/Resume/Translate Now** | `Space` |

### Text and Images

| Action | Default Shortcut |
| --- | --- |
| **Select All** | `⌘A` |
| **Copy Selection** | `⌘C` |
| **Copy and Deselect** | `⌘X` |
| **Copy All** | `⇧⌘C` |
| **Copy Image** | `⌃⌘C` |
| **Save Image** | `⌘S` |
| **Search Text** | `⌘F` |
| **Toggle Selection Mode** | `⌘D` |

### Mirror Size and Position

| Action | Default Shortcut |
| --- | --- |
| **Zoom Out** | `⌘-` |
| **Actual Size** | `⌘0` |
| **Zoom In** | `⌘=` |
| **Trim Empty Space** | `⌘9` |
| **Follow Selection Size** | `⌘8` |
| **Dock Top** | `⌘↑` |
| **Dock Bottom** | `⌘↓` |
| **Dock Left** | `⌘←` |
| **Dock Right** | `⌘→` |

### Area Selection Single-Key Shortcuts

The following single-key shortcuts can be used while selecting an area. These shortcuts are configured separately from the shortcuts for a running translation session.

| Action | Default Key |
| --- | --- |
| **Switch Mirror/Overlay Mode** | `2` |
| **Dock Top** | `W` |
| **Dock Bottom** | `S` |
| **Dock Left** | `A` |
| **Dock Right** | `D` |

Even in Overlay mode, pressing a direction key switches to Mirror mode and docks the window in that direction. Docking buttons and the docking menu are not shown in Overlay mode.

## 9. Troubleshooting

### The App Does Not Launch

If macOS displays a security warning, launch the app once, then allow it to run from **System Settings → Privacy & Security → Open Anyway**.

### A Screen Recording Permission Error Appears

1. Open **System Settings → Privacy & Security → Screen & System Audio Recording**.
2. Enable permission for Rearview.
3. Quit Rearview completely and relaunch it.

### Translation Does Not Start

- Make sure the selected area is within one display.
- Make sure the selected area is not too small and that the text is not clipped.
- Make sure the Japanese and Korean translation language packs are ready.
- If you specified a capture app, make sure that app is running.
- If there is no screen change, make sure automatic refresh is not paused.

### Text Is Not Recognized Well

- Select a slightly larger area containing the text.
- If there is a lot of small or blurry text, adjust the input scale in Advanced OCR.
- Set the `Recognition Language` order to match the main language on screen.
- Make sure the Low-Confidence Line Filter value is not set too high.

### The Overlay Blocks Clicks in the App Behind It

Check that `Settings → Display → Overlay → Ignore Mouse Events in Selection` is enabled. You can also toggle it with **Toggle Mode-Specific Display Action** (`⌘7`) on the toolbar.

### The Translation Area Does Not Follow a Moved Target App

Enable `Settings → Region & Input → Track Target App Window`, and make sure the correct capture app is specified.

### An Image Cannot Be Saved

Make sure the image save folder exists and is writable. You can select another folder in `Settings → Region & Input → Image Save Folder`.

### A Shortcut Cannot Be Assigned

Make sure another feature or app is not using the shortcut. If **Already Used — Try Again** appears in the settings window, enter another key combination. If necessary, use **Reset All Settings** to restore Rearview's shortcuts to their defaults.
