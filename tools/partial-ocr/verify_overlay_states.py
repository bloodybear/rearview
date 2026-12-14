"""Join visible target translations to fixture updates during a measured burst."""
import argparse
import bisect
import json
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("root", type=Path)
root = parser.parse_args().root
applied = {row["serial"]: row["appliedAt"] for row in
           map(json.loads, (root / "control.json.events.jsonl").read_text().splitlines())}
for path in sorted(root.glob("*/live.json")):
    data = json.loads(path.read_text())
    for run in data["runs"]:
        commands = run["burstCommands"]
        times = [applied[c["serial"]] for c in commands]
        assert times == sorted(times), "Out-of-order fixture updates"
        capture = {e["fields"]["frameID"]: int(e["fields"]["receivedAt"])/1e9
                   for e in run["events"] if e["name"] == "capture.received"}
        start, end = times[0], times[-1]
        rendered, current = set(), set()
        final_draw = None
        counts = {"draws": 0, "unknown": 0, "missingCapture": 0, "mismatch": 0}
        for draw in run["burstDisplays"]:
            if (draw["uptime"] >= end and capture.get(draw["frameID"], 0) >= end
                    and draw.get("targetChanged") == commands[-1]["changed"] and final_draw is None):
                final_draw = draw["uptime"]
            if not start <= draw["uptime"] < end:
                continue
            counts["draws"] += 1
            if "targetChanged" not in draw:
                counts["unknown"] += 1
                continue
            if draw["frameID"] not in capture:
                counts["missingCapture"] += 1
                continue
            source = bisect.bisect_right(times,capture[draw["frameID"]])-1
            if source < 0 or commands[source]["changed"] != draw["targetChanged"]:
                counts["mismatch"] += 1
                continue
            rendered.add(source)
            if source == bisect.bisect_right(times,draw["uptime"])-1:
                current.add(source)
        print(path.parent.name, counts, "matchedSourceFPS",round(len(rendered)/(end-start),2),
              "stillCurrentFPS",round(len(current)/(end-start),2),
              "finalVerifiedMS",round((final_draw-end)*1000) if final_draw is not None else None)
