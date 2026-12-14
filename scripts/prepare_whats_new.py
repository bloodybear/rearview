#!/usr/bin/env python3
"""Validate a release announcement and list its referenced media assets."""

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys


def media_assets(content):
    if not isinstance(content, dict) or set(content) != {"ko", "en", "ja"}:
        raise ValueError("expected ko, en and ja announcement lists")
    assets = set()
    for language, items in content.items():
        if not isinstance(items, list) or not items:
            raise ValueError(f"{language}: expected at least one announcement item")
        for index, item in enumerate(items, 1):
            location = f"{language}[{index}]"
            if not isinstance(item, dict) or set(item) - {"title", "body", "symbol", "mediaAsset", "videoAsset"}:
                raise ValueError(f"{location}: expected title, body and optional symbol and mediaAsset")
            for field in ("title", "body"):
                value = item.get(field)
                if not isinstance(value, str) or not value.strip():
                    raise ValueError(f"{location}.{field}: expected non-empty text")
            if "symbol" in item:
                symbol = item["symbol"]
                if not isinstance(symbol, str) or not re.fullmatch(r"[a-z0-9]+(?:[.][a-z0-9]+)*", symbol):
                    raise ValueError(f"{location}.symbol: expected an SF Symbols name")
            if "mediaAsset" in item and "videoAsset" in item:
                raise ValueError(f"{location}: specify mediaAsset or legacy videoAsset only")
            field = "videoAsset" if "videoAsset" in item else "mediaAsset"
            if field in item:
                asset = item[field]
                extensions = "mp4" if field == "videoAsset" else "mp4|png|jpe?g|webp"
                if not isinstance(asset, str) or not re.fullmatch(rf"[A-Za-z0-9][A-Za-z0-9._-]*\.(?:{extensions})", asset):
                    raise ValueError(f"{location}.{field}: expected a filename with an allowed extension ({extensions})")
                assets.add(asset)
    return sorted(assets)


# The default card artwork is about 520 × 293 points, at 2× Retina scale.
IMAGE_WIDTH = 1040
IMAGE_HEIGHT = 586


def optimize_image(source, destination):
    try:
        info = subprocess.check_output(
            ["/usr/bin/sips", "-g", "pixelWidth", "-g", "pixelHeight", "-g", "orientation", source],
            text=True, stderr=subprocess.STDOUT,
        )
        properties = dict(re.findall(r"^  (\w+): (\d+)$", info, re.MULTILINE))
        width = int(properties["pixelWidth"])
        height = int(properties["pixelHeight"])
        max_width, max_height = IMAGE_WIDTH, IMAGE_HEIGHT
        if int(properties.get("orientation", 1)) in (5, 6, 7, 8):
            max_width, max_height = max_height, max_width

        resize = []
        if width > max_width or height > max_height:
            if width * max_height >= height * max_width:
                resize = ["--resampleWidth", str(max_width)]
            else:
                resize = ["--resampleHeight", str(max_height)]
        destination.parent.mkdir(parents=True, exist_ok=True)
        subprocess.check_output(
            ["/usr/bin/sips", *resize, "-s", "format", "heic", "-s", "formatOptions", "80",
             source, "--out", destination],
            text=True, stderr=subprocess.STDOUT,
        )
        if not destination.is_file() or not destination.stat().st_size:
            raise ValueError(f"{source}: image conversion produced no file")
    except subprocess.CalledProcessError as error:
        raise ValueError(f"{source}: {error.output.strip()}") from error
    except KeyError as error:
        raise ValueError(f"{source}: could not read image dimensions") from error


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, nargs="?")
    parser.add_argument("--omit", action="append", default=[])
    parser.add_argument("--output", type=Path)
    parser.add_argument("--optimize-image", nargs=2, type=Path, metavar=("SOURCE", "DESTINATION"))
    args = parser.parse_args()
    if args.optimize_image:
        try:
            optimize_image(*args.optimize_image)
        except (OSError, ValueError) as error:
            print(error, file=sys.stderr)
            return 1
        return 0
    if args.source is None:
        parser.error("an announcement source is required")
    try:
        content = json.loads(args.source.read_text(encoding="utf-8"))
        media_assets(content)
        for items in content.values():
            for item in items:
                for field in ("mediaAsset", "videoAsset"):
                    if item.get(field) in args.omit:
                        del item[field]
        if args.output:
            args.output.write_text(
                json.dumps(content, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
            )
        for asset in media_assets(content):
            print(asset)
    except (OSError, ValueError) as error:
        print(f"{args.source}: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
