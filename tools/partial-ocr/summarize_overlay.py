"""Summarize verified single edits and visible processing frames during bursts."""
import argparse
import json
import math
import statistics
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("root", type=Path)
root = parser.parse_args().root
applied = {e["serial"]: e["appliedAt"] for e in
           map(json.loads, (root / "control.json.events.jsonl").read_text().splitlines())}
groups = {}
for path in sorted(root.glob("*-*/live.json")):
    data = json.loads(path.read_text())
    if not data.get("runs") or not data.get("overlay"):
        continue
    run = data["runs"][0]
    key = (run["provider"], data["scenario"], data["captureFPS"], data["minimumIntervalMS"], data["freshText"])
    group = groups.setdefault(key, {"latency": [], "gaps": [], "fps": [], "cpu": [], "idle": [], "drain": []})
    for row in data["rows"]:
        if not row["timeout"] and row["serial"] in applied:
            group["latency"].append(1000 * (row["drawnAt"] - applied[row["serial"]]))
    commands = run["burstCommands"]
    start, end = commands[0]["started"], commands[-1]["started"]
    draws = [e["uptime"] for e in run["burstDisplays"]]
    active = [t for t in draws if start <= t <= end]
    group["fps"].append(len(active)/(end-start))
    group["gaps"].append(max(b-a for a,b in zip([start]+active, active+[end]))*1000)
    group["drain"].append(max(0, max(draws, default=end)-end)*1000)
    group["cpu"].append(run["burstInputCPUPercent"])
    group["idle"].append(run["idleCPUPercent"])

print("provider scenario captureFPS fullMS fresh n sourceToDrawP50/P95ms drawFPS maxGapMS lastDrawAfterInputMS cpu% idleCPU%")
for key, group in sorted(groups.items()):
    times = sorted(group["latency"])
    if not times:
        print(*key, "missing source timestamps")
        continue
    print(*key, len(times), f"{statistics.median(times):.1f}/{times[math.ceil(.95*len(times))-1]:.1f}",
          *(round(f(group[k]),1) for k,f in [("fps",statistics.mean),("gaps",max),("drain",max),
                                               ("cpu",statistics.mean),("idle",statistics.mean)]))
