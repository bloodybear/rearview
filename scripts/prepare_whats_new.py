#!/usr/bin/env python3
"""Validate a release announcement and list its referenced video assets."""

import argparse
import json
from pathlib import Path
import re
import sys


def video_assets(content):
    if not isinstance(content, dict) or set(content) != {"ko", "en", "ja"}:
        raise ValueError("expected ko, en and ja announcement lists")
    assets = set()
    for language, items in content.items():
        if not isinstance(items, list) or not 1 <= len(items) <= 3:
            raise ValueError(f"{language}: expected 1–3 announcement items")
        for index, item in enumerate(items, 1):
            location = f"{language}[{index}]"
            if not isinstance(item, dict) or set(item) - {"title", "body", "videoAsset"}:
                raise ValueError(f"{location}: expected title, body and optional videoAsset")
            for field in ("title", "body"):
                value = item.get(field)
                if not isinstance(value, str) or not value.strip():
                    raise ValueError(f"{location}.{field}: expected non-empty text")
            if "videoAsset" in item:
                asset = item["videoAsset"]
                if not isinstance(asset, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*\.mp4", asset):
                    raise ValueError(f"{location}.videoAsset: expected an MP4 filename")
                assets.add(asset)
    return sorted(assets)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("--omit", action="append", default=[])
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    try:
        content = json.loads(args.source.read_text(encoding="utf-8"))
        video_assets(content)
        for items in content.values():
            for item in items:
                if item.get("videoAsset") in args.omit:
                    del item["videoAsset"]
        if args.output:
            args.output.write_text(
                json.dumps(content, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
            )
        for asset in video_assets(content):
            print(asset)
    except (OSError, ValueError) as error:
        print(f"{args.source}: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
