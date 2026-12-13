#!/bin/bash
# Run from the repository root. Use the pre-tuning implementation as a
# separate control, so measurements still work after the detector changes.
set -euo pipefail
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
git show d6a3c08:Sources/Rearview/ChangeDetector.swift |
    sed -e 's/ChangeDetector/ExactControl/g' -e 's/classifyFrameMotion/controlMotion/g' \
        -e 's/FrameChange/ControlChange/g' -e 's/FrameMotionEstimate/ControlEstimate/g' \
        -e 's/FrameShift/ControlShift/g' -e 's/private func luminanceGrid/func luminanceGrid/' > "$work/control.swift"
git show d6a3c08:Sources/Rearview/FramePixels.swift > "$work/pixels.swift"
swiftc -O -whole-module-optimization -DADMISSION_SWEEP \
    Sources/Rearview/{ChangeDetector,ChangeSampling}.swift "$work/pixels.swift" "$work/control.swift" \
    tools/partial-ocr/measure_{change_detector,admission}.swift -o "$work/sweep"
"$work/sweep" "$@"
