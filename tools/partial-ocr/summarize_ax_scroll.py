"""Summarize overlay draws for actions recorded using CLOCK_UPTIME_RAW on macOS."""
import collections
import json
import statistics
import sys
from pathlib import Path

for path in map(Path, sys.argv[1:]):
    moves = json.loads((path / "actions.json").read_text())
    start, end = moves[0]["start"], moves[-1]["end"]
    trace, = (path / "traces").glob("*/events.jsonl")
    draws, captures = {}, {}
    strategies = collections.Counter()
    for line in trace.open():
        row = json.loads(line)
        event, fields, t = row["event"], row["fields"], row["time"]
        key = row.get("capture")
        if event == "capture.received":
            captures[key] = int(fields["receivedAt"])/1e9
        if event == "ax.actual" and start <= t <= end:
            strategies[fields.get("strategy")] += 1
        if (event == "display.drawn" and fields.get("hasAXTranslationArtwork") == "true"
                and fields.get("windowVisible") == "true" and key in captures):
            draws.setdefault(key,t)
    active = sorted((t, (t-captures[k])*1000) for k,t in draws.items() if start <= t <= end)
    after = sorted(t for k,t in draws.items() if captures[k] >= end and t >= end)
    times = [start, *(t for t,_ in active), end]
    print(path, "draws", len(active), "drawFPS", round(len(active)/(end-start),2),
          "maxGapMS", round(1000*max(b-a for a,b in zip(times,times[1:]))),
          "captureToDrawMedianMS", round(statistics.median(age for _,age in active)) if active else None,
          "firstPostInputCaptureDrawMS", round(1000*(after[0]-end)) if after else None,
          "strategies",dict(strategies))
