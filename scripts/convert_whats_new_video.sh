#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "Usage: $0 <screen-recording.mov> [asset-name.mp4]"
    echo "Writes a silent MP4 to release-draft/."
}

if [[ ${1:-} == "--help" || ${1:-} == "-h" ]]; then
    usage
    exit 0
fi
if (( $# < 1 || $# > 2 )); then
    usage >&2
    exit 2
fi

source_file="$1"
if [[ ! -f "$source_file" ]]; then
    echo "Recording not found: $source_file" >&2
    exit 1
fi
asset_name="${source_file##*/}"
asset_name="${2:-${asset_name%.*}.mp4}"
if [[ ! "$asset_name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\.mp4$ ]]; then
    echo "Specify an asset filename such as overlay-demo.mp4." >&2
    exit 2
fi
if ! command -v ffmpeg >/dev/null 2>&1; then
    echo "FFmpeg is required. Install it with: brew install ffmpeg" >&2
    exit 1
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
draft_dir="$repo_root/release-draft"
destination="$draft_dir/$asset_name"
if [[ -d "$destination" && ! -L "$destination" ]]; then
    echo "Asset destination is a directory: $destination" >&2
    exit 1
fi

mkdir -p "$draft_dir"
temp_dir="$(mktemp -d "$draft_dir/.video.XXXXXXXX")"
trap 'rm -rf -- "$temp_dir"' EXIT
temp_video="$temp_dir/video.mp4"

# Fit the recording inside the card's 2× pixel bounds. H.264 needs even dimensions.
ffmpeg -hide_banner -loglevel error -nostdin -i "$source_file" \
    -map 0:v:0 -an -sn -dn -map_metadata -1 -map_chapters -1 \
    -vf "scale=w='min(iw,1040)':h='min(ih,586)':force_original_aspect_ratio=decrease:force_divisible_by=2" \
    -fpsmax 24 -c:v libx264 -preset slow -crf 24 -pix_fmt yuv420p \
    -movflags +faststart "$temp_video"

# Replace the asset only after encoding succeeds.
mv -fh "$temp_video" "$destination"
printf 'Created %s (%s bytes)\n' "$destination" "$(wc -c < "$destination" | tr -d '[:space:]')"
