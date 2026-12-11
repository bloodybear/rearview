"""Summarize native overlay draws from AX runs collected without full refresh tracing."""
import json
import math
import statistics
import sys
from pathlib import Path
from zipfile import ZipFile

def p95(values):
    return round(sorted(values)[math.ceil(len(values)*.95)-1],1) if values else None

for root in map(Path,sys.argv[1:]):
    moves = json.loads((root/"actions.json").read_text())
    start,end = moves[0]["start"],moves[-1]["end"]
    info = json.loads((root/"control/ready-1.json").read_text())
    output = Path(info["output"])
    with ZipFile(output/"diagnostics-content-free.zip") as bundle:
        records = json.loads(bundle.read("performance.json"))["records"]
        indexed = {r["sequence"]:r for r in records}
        indexed.update((r["sequence"],r) for r in map(json.loads,bundle.read("events.jsonl").splitlines()))
        events = [indexed[n] for n in sorted(indexed)]
    captures = {}
    changes = []
    draws = {}
    for r in events:
        f = r["fields"]
        if r["name"] == "capture.received":
            captures[f["frameID"]] = int(f["receivedAt"])/1e9
        if r["name"] == "change.analyzed" and f.get("frameID") in captures and float(f["ratio"])>0:
            changes.append(captures[f["frameID"]])
        if r["name"] == "display.drawn" and f.get("windowVisible")=="true" and f.get("hasAXTranslationArtwork")=="true":
            frame = f.get("processingFrameID")
            if frame in captures:
                draws.setdefault(frame,r["uptime"])
    active = [(t,captures[k]) for k,t in draws.items() if start <= t < end]
    latest = sum(not any(c < change <= t for change in changes) for t,c in active)
    profile = json.loads((output/"translation-profile.json").read_text())
    cpu = [r["cpuPercent"] for r in profile["systemSamples"]]
    post = [t-end for k,t in draws.items() if captures[k]>=end and t>=end]
    gaps = [b-a for a,b in zip([start]+[t for t,_ in active],[t for t,_ in active]+[end])]
    print(json.dumps(dict(run=str(root),phaseFailed=info["failed"],completeWindow=events[0]["uptime"]<=start,
                          firstP95MS=p95([(t-c)*1000 for t,c in active]), latestFPS=round(latest/(end-start),2),
                          drawCount=len(active),maxGapMS=round(max(gaps)*1000),firstPostInputMS=round(min(post)*1000) if post else None,
                          profileCPU=round(statistics.mean(cpu),1) if cpu else None)))
