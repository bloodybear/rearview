"""Summarize native overlay draws from AX runs collected without full refresh tracing."""
import argparse
import json
import math
import statistics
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


def change_response_metrics(waits, count):
    """Don't bias latency toward fast changes when the recording ends early."""
    complete = bool(waits) and len(waits) == count
    return dict(
        changeCount=count, changeResponseCount=len(waits),
        changeWithin200MS=sum(round(ms, 6) <= 200 for ms in waits) if complete else None,
        changeMedianMS=round(statistics.median(waits), 1) if complete else None,
        changeP95MS=round(sorted(waits)[math.ceil(count * .95) - 1], 1) if complete else None,
    )


def draw_metrics(events, start, end, *, include_samples=False):
    if end <= start:
        raise ValueError("Expected an input window with positive duration")
    captures, draws = {}, {}
    previews, moved, source_only = set(), set(), set()
    pending_settles, settle_tasks, still_draws = {}, {}, {}
    settle_captures = set()
    settled = None
    changes = []
    complete = bool(events) and events[0]["uptime"] <= start and events[-1]["uptime"] >= end
    continuous_through = math.inf
    previous = None
    for r in events:
        if (previous is not None and r["uptime"] >= start
                and "sequence" in r and "sequence" in previous
                and r["sequence"] != previous["sequence"] + 1):
            continuous_through = min(continuous_through, previous["uptime"])
            if previous["uptime"] < end:
                complete = False
        previous = r
        f = r["fields"]
        if r["name"] == "capture.received":
            captures[f["frameID"]] = int(f["receivedAt"]) / 1e9
        elif r["name"] == "change.analyzed" and float(f["ratio"]) > 0:
            if f.get("frameID") in captures:
                changes.append(captures[f["frameID"]])
            elif start <= r["uptime"] < end:
                complete = False
        elif r["name"] == "ax.settle.started":
            settle_captures.add(f["frameID"])
            pending_settles[f["frameID"]] = r["uptime"]
        elif r["name"] == "ax.requested" and f.get("processingFrameID") in pending_settles:
            # A settle can process an already presented capture. Its AX task
            # identifies the new artwork independently of that capture ID.
            frame = f["processingFrameID"]
            started = pending_settles.pop(frame)
            if r.get("frame"):
                settle_tasks[(r["frame"], frame)] = started
        elif (r["name"] == "ax.preview.drawn" or
              (r["name"] == "display.drawn" and f.get("windowVisible") == "true"
               and f.get("hasComposite") != "false" and f.get("showsCapturedImage") != "false"
               and f.get("liveResize") != "true")):
            # Native preview events are emitted only by an actual visible
            # composite draw. They belong to a capture, not an AX job.
            preview = r["name"] == "ax.preview.drawn"
            job = f.get("processingFrameID")
            frame = f.get("frameID") if preview else f.get("shownCaptureID", job)
            painted = int(f.get("painted", 0)) > 0 or f.get("hasAXTranslationArtwork") == "true"
            if not painted:
                if start <= r["uptime"] < end:
                    source_only.add(frame)
                continue
            if preview and start <= r["uptime"] < end:
                previews.add(frame)
                if int(f.get("moved", 0)) > 0:
                    moved.add(frame)
            settle_start = settle_tasks.get((r.get("frame"), job))
            if settled is None and settle_start is not None and settle_start >= end:
                settled = r["uptime"]
            if frame in captures:
                draws.setdefault(frame, r["uptime"])
            elif settle_start is not None or (preview and frame in settle_captures):
                # captureStill() does not generate a stream capture.received.
                # Its preview may precede the AX task. Count the two as a
                # single untimed update. Only the real AX task can settle.
                still_draws.setdefault(frame, r["uptime"])
            elif start <= r["uptime"] < end:
                complete = False
    active = [(t, captures[k]) for k, t in draws.items() if start <= t < end]
    untimed = [t for t in still_draws.values() if start <= t < end]
    latest = sum(not any(c < change <= t for change in changes) for t, c in active)
    times = [start] + [t for t, _ in active] + [end]
    visible_times = sorted(times + untimed)
    ages = sorted((t - c) * 1000 for t, c in active)

    # A single draw can cover several coalesced changes, including frames
    # that never drew themselves. Count those waits separately from FPS.
    # A draw after input ends is usable up to the first break in the log.
    changed = sorted(t for t in changes if start <= t < end)
    waits = []
    covering = None
    if complete:
        for frame, drawn in draws.items():
            if drawn > continuous_through:
                break
            while len(waits) < len(changed) and changed[len(waits)] <= captures[frame]:
                waits.append((drawn - changed[len(waits)]) * 1000)
                if len(waits) == len(changed):
                    covering = drawn
    last = changed[-1] if changed else None
    post = min((t for k, t in draws.items() if captures[k] >= end and t >= end), default=None)
    metrics = dict(
        completeWindow=complete,
        inputSeconds=end - start,
        **change_response_metrics(waits, len(changed)),
        firstMedianMS=round(statistics.median(ages), 1) if ages else None,
        firstP95MS=round(ages[math.ceil(len(ages) * .95) - 1], 1) if ages else None,
        drawCount=len(active), drawFPS=round(len(active) / (end - start), 2),
        previewCaptures=len(previews), movedCaptures=len(moved), unpaintedCaptures=len(source_only),
        gapsOver200MS=sum(b - a > .200000001 for a, b in zip(visible_times, visible_times[1:])),
        untimedSettleCount=len(untimed), visibleFPS=round((len(active) + len(untimed)) / (end - start), 2),
        latestCount=latest, latestFPS=round(latest / (end - start), 2),
        maxGapMS=round(max(b - a for a, b in zip(times, times[1:])) * 1000),
        visibleMaxGapMS=round(max(b - a for a, b in zip(visible_times, visible_times[1:])) * 1000),
        firstPostInputMS=round((post - end) * 1000) if post is not None else None,
        lastInputChangeToDrawMS=round((covering - last) * 1000) if covering is not None and complete else None,
        lastInputChangeDrawOffsetMS=round((covering - end) * 1000) if covering is not None and complete else None,
        firstSettledDrawMS=round((settled - end) * 1000) if settled is not None else None,
    )
    if include_samples:
        metrics["ages"] = ages
        metrics["changeWaits"] = waits
    return metrics


def summarize(root, *, include_samples=False):
    moves = json.loads((root / "actions.json").read_text())
    info = json.loads((root / "control/ready-1.json").read_text())
    output = Path(info["output"])
    with ZipFile(output / "diagnostics-content-free.zip") as bundle:
        state = json.loads(bundle.read("manifest.json"))["state"]
        settings = {key: state.get(key) for key in (
            "displayMode", "updateStyle", "captureFPS", "axIntervalMilliseconds", "axPartialEnabled",
            "axPartialIntervalMilliseconds", "axScrollUpdatesEnabled", "axSettleMilliseconds",
            "changeSensitivity", "motionSearch",
        )}
        records = json.loads(bundle.read("performance.json"))["records"]
        indexed = {r["sequence"]: r for r in records}
        indexed.update((r["sequence"], r) for r in map(json.loads, bundle.read("events.jsonl").splitlines()))
        events = [indexed[n] for n in sorted(indexed)]
    samples = json.loads((output / "translation-profile.json").read_text())["systemSamples"]
    status = root / "status"
    return dict(run=str(root.resolve()), phaseFailed=info["failed"], settings=settings,
                commandStatus=status.read_text().strip() if status.exists() else None,
                directions=[move["direction"] for move in moves],
                **draw_metrics(events, moves[0]["start"], moves[-1]["end"], include_samples=include_samples),
                profileSeconds=samples[-1]["elapsedSeconds"] if samples else 0,
                profileCPU=profile_cpu(samples),
                profileCPUSampleMean=round(statistics.mean(r["cpuPercent"] for r in samples), 1) if samples else None)


def pool(runs):
    """Pool like-for-like repetitions of one scenario. Each visible frame gets one vote."""
    if not runs or len({r["run"] for r in runs}) != len(runs):
        raise ValueError("Supply distinct measurement folders")
    for run in runs:
        if run["settings"] != runs[0]["settings"] or run["directions"] != runs[0]["directions"]:
            raise ValueError("Cannot combine different overlay settings or input sequences")
        if (run["phaseFailed"] or run["commandStatus"] != "0" or not run["completeWindow"]
                or not run["changeCount"] or run["profileCPU"] is None):
            raise ValueError(f"Failed, unchanged or incomplete measurement: {run['run']}")

    ages = sorted(age for run in runs for age in run["ages"])
    waits = [wait for run in runs for wait in run["changeWaits"]]
    changes = sum(r["changeCount"] for r in runs)
    seconds = sum(r["inputSeconds"] for r in runs)
    duration = sum(r["profileSeconds"] for r in runs)
    stills = sum(r["untimedSettleCount"] for r in runs)
    pooled = dict(
        runs=len(runs), settings=runs[0]["settings"], inputSeconds=round(seconds, 3),
        drawCount=len(ages), untimedSettleCount=stills,
        **{key: sum(r.get(key, 0) for r in runs) for key in
           ("previewCaptures", "movedCaptures", "unpaintedCaptures", "gapsOver200MS")},
        firstMedianMS=round(statistics.median(ages), 1) if ages else None,
        firstP95MS=round(ages[math.ceil(len(ages) * .95) - 1], 1) if ages else None,
        drawFPS=round(len(ages) / seconds, 2), visibleFPS=round((len(ages) + stills) / seconds, 2),
        latestFPS=round(sum(r["latestCount"] for r in runs) / seconds, 2),
        changesPerSecond=round(changes / seconds, 2),
        **change_response_metrics(waits, changes),
        profileCPU=round(sum(r["profileCPU"] * r["profileSeconds"] for r in runs) / duration, 1),
    )
    for key in ("visibleMaxGapMS", "lastInputChangeToDrawMS", "firstPostInputMS", "firstSettledDrawMS"):
        values = [r[key] for r in runs if r[key] is not None]
        pooled[key] = {"samples": len(values), "median": statistics.median(values) if values else None}
    return pooled


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pool", action="store_true", help="Pool repetitions of one build and scenario")
    parser.add_argument("folders", type=Path, nargs="+")
    args = parser.parse_args()
    if args.pool:
        try:
            print(json.dumps(pool([summarize(root, include_samples=True) for root in args.folders])))
        except ValueError as exc:
            parser.error(str(exc))
    else:
        for root in args.folders:
            print(json.dumps(summarize(root)))
