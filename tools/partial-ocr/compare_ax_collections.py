"""Compare fixed-view --verify-ax-partial runs without printing document content."""
import argparse
import json
import statistics
from collections import Counter
from pathlib import Path

# AXNode fields plus the tags used for structural selection. Ignore timings,
# diagnostic call counts and whether an unnecessary search was requested.
NODE_FIELDS = (
    "id", "parent", "controlTextOwner", "mathOwner", "role", "value", "title",
    "recoveredText", "frame", "decision", "decisionReason", "foregroundColor",
    "backgroundColor", "foregroundColorStatus", "domClasses", "subrole",
)


def load(path):
    return json.loads(path.read_text(encoding="utf-8"))


def content(folder, metadata):
    return {
        "nodes": [tuple(node.get(key) for key in NODE_FIELDS)
                  for node in load(folder / "rawAx.json")],
        "paragraphs": load(folder / "native-paragraphs.json")["units"],
        "images": metadata["imageRegions"],
        "documents": metadata["documentSurfaces"],
    }


def summarize(folders, reference):
    measurements = []
    issues = Counter()
    strategies = Counter()
    for folder in folders:
        rows = load(folder / "summary.json")
        if not rows:
            raise ValueError(f"Empty collection run in {folder}")
        for row in rows:
            # The app's equality check uses its own rendering signature. For
            # fixed views, compare raw observations on every pass as well.
            for phase in ("baseline", "partial", "control"):
                snapshot = folder / f"{row['index']}-{phase}"
                meta = load(snapshot / "metadata.json")
                observed = content(snapshot, meta)
                for key in reference:
                    if observed[key] != reference[key]:
                        issues[f"{phase}.{key}"] += 1
                if meta["totalAXCalls"] != meta["partialCollection"]["nativeReads"]:
                    issues[f"{phase}.inconsistentCallCount"] += 1
                if phase == "control":
                    full_calls = meta["totalAXCalls"]
            if not row["equal"]:
                issues["partialDiffersFromControl"] += 1
            if any(row[key] != "complete" for key in ("baselineStatus", "partialStatus", "controlStatus")):
                issues["incomplete"] += 1
            strategies[row["partialCollection"]["strategy"]] += 1
            measurements.append({
                "fullMS": row["fullSeconds"] * 1000, "partialMS": row["partialSeconds"] * 1000,
                "fullCPUms": row["fullCPU"], "partialCPUms": row["partialCPU"],
                "fullCalls": full_calls, "partialCalls": row["partialCollection"]["nativeReads"],
            })
    return {
        "samples": len(measurements),
        "issues": dict(issues),
        "partialStrategies": dict(strategies),
        "median": {key: round(statistics.median(row[key] for row in measurements), 2)
                   for key in measurements[0]},
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--before", type=Path, nargs="+", required=True)
    parser.add_argument("--after", type=Path, nargs="+", required=True)
    args = parser.parse_args()
    paths = [folder.resolve() for folders in vars(args).values() for folder in folders]
    if len(paths) != len(set(paths)):
        parser.error("Each measurement folder must be supplied exactly once")
    first = args.before[0] / "0-control"
    reference = content(first, load(first / "metadata.json"))
    result = {name: summarize(folders, reference) for name, folders in vars(args).items()}
    print(json.dumps(result, indent=2))
    return int(any(group["issues"] for group in result.values()))


if __name__ == "__main__":
    raise SystemExit(main())
