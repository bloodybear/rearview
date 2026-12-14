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
if [[ "${1:-}" == --h264 ]]; then
    # The optional codec test needs FFmpeg with libx264. No capture files or
    # user content are used. Preserve temporal order within each replay.
    "$work/sweep" --share-frames > "$work/source.bgra"
    "$work/sweep" --play-share source < "$work/source.bgra"
    for crf in 20 30; do
        ffmpeg -v error -f rawvideo -pix_fmt bgra -s 960x600 -r 12 -i "$work/source.bgra" \
            -an -c:v libx264 -preset veryfast -crf "$crf" -pix_fmt yuv420p -g 24 "$work/$crf.mp4"
        ffmpeg -v error -i "$work/$crf.mp4" -an -pix_fmt bgra -f rawvideo - | \
            "$work/sweep" --play-share "crf$crf"
    done
else
    "$work/sweep" "$@"
fi
