# Automated test boundaries

`swift test` and the packaged app's `--self-test` must run while someone is using the computer:

- Never display windows, panels, popovers, dialogs, or permission prompts.
- Never activate the app, change focus or the system cursor, or inject system input.
- Do not assert against live modifier keys, mouse position, pressed buttons, or key-window state.
- Create AppKit views/windows without ordering them on screen to check layout. Deliver synthetic events directly to the object under test only when they cannot present UI.
- Session integration tests must pass `createsOutputWindow: false` and use fake capture, target resolution, OCR, and translation providers.
- Tests requiring actual window presentation or OS input routing are excluded from automated verification. Perform those checks manually when needed.

Layout, rendering to memory, shortcut policies, and session lifecycle tests remain automated. Passing these tests does not establish real WindowServer input routing or interactive window behavior.
