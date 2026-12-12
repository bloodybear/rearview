"""Summarize native overlay draws from AX runs collected without full refresh tracing."""
import json
import math
import statistics
import sys
from pathlib import Path
from zipfile import ZipFile


def profile_cpu(samples):
    """Recover total CPU time from PerformanceProfiler.sampleSystem's intervals."""
    previous = total = 0.0
    for sample in samples:
        elapsed = sample["elapsedSeconds"]
        if elapsed < previous:
            return None
        # stop() emits a final sample, sometimes just a few milliseconds long.
        # The profiler divides by at least 1ms when producing the percentage.
        total += sample["cpuPercent"] * max(0.001, elapsed - previous)
        previous = elapsed
    return round(total / previous, 1) if previous else None


def draw_metrics(events, start, end):
    if end <= start:
        raise ValueError("Expected an input window with positive duration")
    captures, draws = {}, {}
    pending_settles, settle_tasks = set(), set()
    settled = None
    changes = []
    complete = bool(events) and events[0]["uptime"] <= start and events[-1]["uptime"] >= end
    for r in events:
        f = r["fields"]
        if r["name"] == "capture.received":
            captures[f["frameID"]] = int(f["receivedAt"]) / 1e9
        elif r["name"] == "change.analyzed" and float(f["ratio"]) > 0:
            if f.get("frameID") in captures:
                changes.append(captures[f["frameID"]])
            elif start <= r["uptime"] < end:
                complete = False
        elif r["name"] == "ax.settle.started" and r["uptime"] >= end:
            pending_settles.add(f["frameID"])
        elif r["name"] == "ax.requested" and f.get("processingFrameID") in pending_settles:
            # A settle can process an already presented capture. Its AX task
            # identifies the new artwork independently of that capture ID.
            pending_settles.remove(f["processingFrameID"])
            if r.get("frame"):
                settle_tasks.add(r["frame"])
        elif (r["name"] == "display.drawn" and f.get("windowVisible") == "true"
              and f.get("hasAXTranslationArtwork") == "true"):
            frame = f.get("processingFrameID")
            if frame in captures:
                draws.setdefault(frame, r["uptime"])
                if settled is None and r.get("frame") in settle_tasks:
                    settled = r["uptime"]
            elif start <= r["uptime"] < end:
                complete = False
    active = [(t, captures[k]) for k, t in draws.items() if start <= t < end]
    latest = sum(not any(c < change <= t for change in changes) for t, c in active)
    times = [start] + [t for t, _ in active] + [end]
    ages = sorted((t - c) * 1000 for t, c in active)

    # The last changed capture can precede the end of the scroll command.
    # Keep the stricter post-input capture metric separate from that response.
    last = max((t for t in changes if start <= t < end), default=None)
    covering = min((t for k, t in draws.items() if last is not None and captures[k] >= last), default=None)
    post = min((t for k, t in draws.items() if captures[k] >= end and t >= end), default=None)
    return dict(
        completeWindow=complete,
        firstMedianMS=round(statistics.median(ages), 1) if ages else None,
        firstP95MS=round(ages[math.ceil(len(ages) * .95) - 1], 1) if ages else None,
        drawCount=len(active), drawFPS=round(len(active) / (end - start), 2),
        latestFPS=round(latest / (end - start), 2),
        maxGapMS=round(max(b - a for a, b in zip(times, times[1:])) * 1000),
        firstPostInputMS=round((post - end) * 1000) if post is not None else None,
        lastInputChangeToDrawMS=round((covering - last) * 1000) if covering is not None and complete else None,
        lastInputChangeDrawOffsetMS=round((covering - end) * 1000) if covering is not None and complete else None,
        firstSettledDrawMS=round((settled - end) * 1000) if settled is not None else None,
    )


def summarize(root):
    moves = json.loads((root / "actions.json").read_text())
    info = json.loads((root / "control/ready-1.json").read_text())
    output = Path(info["output"])
    with ZipFile(output / "diagnostics-content-free.zip") as bundle:
        records = json.loads(bundle.read("performance.json"))["records"]
        indexed = {r["sequence"]: r for r in records}
        indexed.update((r["sequence"], r) for r in map(json.loads, bundle.read("events.jsonl").splitlines()))
        events = [indexed[n] for n in sorted(indexed)]
    samples = json.loads((output / "translation-profile.json").read_text())["systemSamples"]
    return dict(run=str(root), phaseFailed=info["failed"],
                **draw_metrics(events, moves[0]["start"], moves[-1]["end"]),
                profileCPU=profile_cpu(samples),
                profileCPUSampleMean=round(statistics.mean(r["cpuPercent"] for r in samples), 1) if samples else None)


if __name__ == "__main__":
    for root in map(Path, sys.argv[1:]):
        print(json.dumps(summarize(root)))
