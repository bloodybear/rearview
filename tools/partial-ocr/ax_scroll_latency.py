"""Attribute AX scroll latency to source changes, processing and visible artwork."""
import json
import math
import statistics
import sys
from collections import defaultdict
from pathlib import Path

for root in map(Path, sys.argv[1:]):
    moves = json.loads((root / "actions.json").read_text())
    start, end = moves[0]["start"], moves[-1]["end"]
    trace, = (root / "traces").glob("*/events.jsonl")
    tasks = defaultdict(list)
    captures = {}
    changes = []
    first = {}
    for line in trace.open():
        r = json.loads(line)
        name, t, f = r["event"], r["time"], r["fields"]
        key = r.get("capture")
        tasks[r.get("task")].append(r)
        if name == "capture.received":
            captures[key] = int(f["receivedAt"])/1e9
        if name == "change.analyzed" and float(f["ratio"]) > 0 and key in captures:
            changes.append(captures[key])
        if (name == "display.drawn" and f.get("hasAXTranslationArtwork") == "true"
                and f.get("windowVisible") == "true" and key in captures):
            first.setdefault(key, r)
    groups = defaultdict(list)
    for key, row in first.items():
        time = row["time"]
        if not start <= time < end:
            continue
        events = tasks[row.get("task")]
        before = [r["event"] for r in events if r["time"] <= time]
        group = "miss" if "translation.cache.miss" in before else "hit" if "translation.cache.hit" in before else "unclassified"
        groups[group].append(1000*(time-captures[key]))
    active = sorted((r["time"],captures[k]) for k,r in first.items() if start <= r["time"] < end)
    gaps = [b-a for a,b in zip([start]+[t for t,_ in active],[t for t,_ in active]+[end])]
    latest = sum(not any(capture < c <= draw for c in changes) for draw,capture in active)
    print(root,"draws",len(active),"latest/s",round(latest/(end-start),2),"maxGapMS",round(max(gaps)*1000),
          "captureToFirstArtworkMS", {k:(len(v),round(statistics.median(v)),round(sorted(v)[math.ceil(.95*len(v))-1])) for k,v in groups.items()})
