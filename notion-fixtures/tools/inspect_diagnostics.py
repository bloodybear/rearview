#!/usr/bin/env python3
"""Inspect a Rearview diagnostic ZIP or directory without running Rearview."""

import argparse
import json
import math
import statistics
from collections import defaultdict
from pathlib import Path, PurePosixPath
import shutil
import stat
import tempfile
import zipfile

MAX_BYTES = 160 * 1024 * 1024
MAX_ENTRIES = 20_000


def performance_summary(document):
    if document.get("schemaVersion") != 1:
        return {"status": "unsupported_performance_schema"}
    records = document.get("records", [])
    frames, stages = defaultdict(list), defaultdict(list)
    model_batches, reasons, slow_calls = set(), defaultdict(int), []
    readiness_reasons = defaultdict(int)
    api_totals, counters, ax_requests = {}, defaultdict(int), set()
    capture_times = {}
    inflight = []
    line_requests, line_samples, timing_versions = {}, [], set()
    for record in records:
        fields, name = record.get("fields", {}), record.get("name", "")
        frame = record.get("frame")
        if frame:
            frames[frame].append(record)
        if name == "capture.received":
            capture_times[fields.get("frameID")] = record["uptime"]
        if name == "ax.inflight" and fields.get("stage") not in (None,"finished"):
            started, observed = fields.get("startedNanoseconds"),fields.get("observedNanoseconds")
            inflight.append(dict(frame=frame,stage=fields.get("stage"),stageAgeMs=(int(observed)-int(started))/1e6 if started and observed else None))
        if name == "ax.incomplete_reasons":
            for key, value in fields.items():
                if key != "processingFrameID":
                    reasons[key] += int(value)
        if name.startswith("translation.") and (name.endswith(".hit") or name.endswith(".miss") or name.endswith(".join") or name == "translation.segment.cache_hit"):
            counters[name] += 1
        if name == "ax.line_failures":
            line_requests.setdefault(fields.get("requestID", str(record.get("sequence"))), dict(frame=frame, **fields))
        if name == "ax.line_failure":
            line_samples.append(dict(frame=frame, **fields))
        if name == "ax.access":
            timing_versions.add(fields.get("ax.stageTimingVersion", "1"))
            request = fields.get("ax.requestID")
            if request is not None and request in ax_requests:
                continue
            if request is not None:
                ax_requests.add(request)
            if "ax.queueWaitSeconds" in fields:
                stages["ax.queue"].append(float(fields["ax.queueWaitSeconds"])*1000)
            for key, value in fields.items():
                if key.startswith("ax.api."):
                    _, _, api, metric = key.split(".",3)
                    aggregate=api_totals.setdefault(api,dict(count=0,totalMs=0,maxMs=0,slowCount=0,errors={}))
                    if metric == "count": aggregate["count"] += int(value)
                    elif metric == "seconds": aggregate["totalMs"] += float(value)*1000
                    elif metric == "maxSeconds": aggregate["maxMs"] = max(aggregate["maxMs"],float(value)*1000)
                    elif metric == "slowCount": aggregate["slowCount"] += int(value)
                    elif metric.startswith("error"):
                        code=metric[5:].replace("Negative","-")
                        aggregate["errors"][code]=aggregate["errors"].get(code,0)+int(value)
                if key.startswith("ax.readinessReason."):
                    readiness_reasons[key.removeprefix("ax.readinessReason.")] += int(value)
                if key.startswith("ax.stage.") and key.endswith(".seconds"):
                    stages[key].append(float(value)*1000)
                if key.startswith("ax.slow.") and key.endswith(".seconds"):
                    prefix = key[:-len("seconds")]
                    slow_calls.append({"frame":frame,"milliseconds":float(value)*1000,
                                       "api":fields.get(prefix+"api"),"stage":fields.get(prefix+"stage"),
                                       "result":fields.get(prefix+"result")})
        if "seconds" in fields and name in ("ax.prefetch.read", "ocr.recognition", "ocr.finished", "ocr.language_filter", "capture.conversion", "ax.finished", "render.paragraph", "render.composition", "render.native_composition", "render.native_draw", "translation.queue.finished", "translation.model.end"):
            batch = fields.get("modelBatch")
            if name == "translation.model.end" and batch in model_batches:
                continue
            if name == "translation.model.end":
                model_batches.add(batch)
            stages[name].append(float(fields["seconds"])*1000)
        if "queueSeconds" in fields:
            stages[name+".queue"].append(float(fields["queueSeconds"])*1000)
    summaries = {}
    for stage, values in stages.items():
        values = sorted(v for v in values if math.isfinite(v) and v >= 0)
        if not values:
            continue
        summaries[stage] = dict(samples=len(values),p50Ms=statistics.median(values),
                                p95Ms=values[math.ceil(.95*len(values))-1] if len(values)>=20 else None,
                                maxMs=max(values),p95Note=None if len(values)>=20 else "insufficient_samples")
    timelines = []
    for frame, events in frames.items():
        start = next((r for r in events if r["name"] == "processing.start"),None)
        completed = next((r for r in events if r["name"] == "processing.phase" and r.get("fields",{}).get("phase")=="completed"),None)
        drawn = next((r for r in events if completed and r["name"]=="display.drawn" and r["uptime"]>=completed["uptime"] and r.get("fields",{}).get("axScrollPreview") == "false"),None)
        number = start.get("fields",{}).get("processingFrameID") if start else None
        capture = capture_times.get(number)
        mode = start.get("fields",{}).get("mode") if start else None
        names = {r["name"] for r in events}
        extracted = next((r for r in events if r["name"] == "ax.extracted"),None)
        translating = next((r for r in events if r["name"] == "processing.phase" and r.get("fields",{}).get("phase")=="translating"),None)
        image_jobs = None
        if extracted and translating:
            image_jobs = max(0,int(translating["fields"]["total"])-int(extracted["fields"]["paragraphs"]))
        availability = dict(
            ax="not_applicable" if mode=="ocr" else "recorded" if "ax.finished" in names else "not_observed",
            ocr="recorded" if "ocr.finished" in names or "ocr.recognition" in names else "not_scheduled" if mode=="ax" and image_jobs==0 else "not_observed",
            translationModel="recorded" if "translation.model.start" in names else "cache_or_shared_request" if "translation.cache.hit" in names or "translation.inflight.join" in names else "not_requested" if completed and "translation.request" not in names else "not_observed")
        timelines.append(dict(frame=frame,mode=mode,stageAvailability=availability,
            processingToFinalDrawMs=(drawn["uptime"]-start["uptime"])*1000 if start and drawn else None,
            captureToProcessingMs=(start["uptime"]-capture)*1000 if start and capture is not None else None,
            finalDrawObserved=drawn is not None,missingFinalReason=None if drawn else "no_completed_formal_draw_in_retained_history"))
    final, earlier = defaultdict(int), defaultdict(int)
    for request in line_requests.values():
        last = int(request.get("finalAttempt", 0))
        for key, value in request.items():
            parts = key.split(".")
            if len(parts) == 4 and parts[0] == "attempt":
                target = final if int(parts[1]) == last else earlier
                target[parts[2]+"."+parts[3]] += int(value)
    samples, seen_samples = [], set()
    for sample in line_samples:
        key=(sample.get("requestID"),sample.get("sample"))
        if key in seen_samples: continue
        seen_samples.add(key)
        request=line_requests.get(sample.get("requestID"))
        sample["attemptRole"] = ("final" if sample.get("attempt")==request.get("finalAttempt") else "earlier") if request else "unknown"
        sample["totalLineCount"] = int(sample["discoveredLines"]) if sample.get("discoveryComplete")=="true" else None
        samples.append(sample)
    line_failures=dict(status="available" if line_requests else "not_recorded_or_not_retained",
        finalAttemptCounts=dict(final),earlierAttemptCounts=dict(earlier),
        omittedSamples=sum(int(r.get("omitted",0)) for r in line_requests.values()),samples=samples,
        note="Earlier attempt failures do not establish final failure; final scope is in ax.incomplete_reasons. Missing samples may also reflect history eviction.")
    return dict(status="available",droppedRecords=document.get("droppedRecords",0),recordCount=len(records),
                coverageStart=records[0].get("date") if records else None,coverageEnd=records[-1].get("date") if records else None,
                stages=summaries,slowestFrames=sorted(timelines,key=lambda r:r["processingToFinalDrawMs"] or -1,reverse=True)[:10],
                lineFailures=line_failures,stageTimingVersions=sorted(timing_versions),stageTimingNote="Version 1 metadata includes subsequent traversal work; version 2 isolates tree_metadata." if "1" in timing_versions else None,
                axAPIs=api_totals,counters=dict(counters),inProgressAX=inflight,readinessReasons=dict(readiness_reasons),incompleteReasons=dict(reasons),slowestAXCalls=sorted(slow_calls,key=lambda r:r["milliseconds"],reverse=True)[:16])


def inspect(read, names):
    manifest = json.loads(read("manifest.json"))
    if manifest.get("schemaVersion") != 1:
        raise ValueError("Unsupported diagnostic schema")
    roles = {key: manifest.get(key) for key in ("current", "displayed", "failed")}
    counts = {}
    for line in (read("events.jsonl").splitlines() if "events.jsonl" in names else []):
        if line.strip():
            event = json.loads(line)
            key = event.get("frame")
            counts.setdefault(key, {})
            name = event["name"]
            counts[key][name] = counts[key].get(name, 0) + 1
    frames = []
    wanted = {"manifest.json", "events.jsonl", "README.txt"} & names
    for frame in manifest["frames"]:
        frame_id = frame["id"]
        files = {f"{frame_id}/{name}" for name in frame["files"]}
        wanted.update(files & names)
        frames.append({
            **frame,
            "roles": [role for role, value in roles.items() if value == frame_id],
            "eventCounts": counts.get(frame_id, {}),
            "missingFiles": sorted(files - names),
        })
    summary = {key: manifest.get(key) for key in
               ("schemaVersion", "session", "symptom", "contentIncluded", "state", "omissions")}
    performance_file = manifest.get("performanceFile")
    performance = {"status":"not_recorded_by_this_build"}
    if performance_file == "performance.json" and performance_file in names:
        performance = performance_summary(json.loads(read(performance_file)))
        wanted.add(performance_file)
    return dict(summary, roles=roles, frames=frames, eventsAvailable="events.jsonl" in names, performance=performance, unscopedEventCounts=counts.get(None, {})), wanted


def inspect_zip(path, extract):
    with zipfile.ZipFile(path) as archive:
        entries = archive.infolist()
        if len(entries) > MAX_ENTRIES or sum(entry.file_size for entry in entries) > MAX_BYTES:
            raise ValueError("Archive exceeds extraction limits")
        seen = set()
        files = {}
        for entry in entries:
            parts = PurePosixPath(entry.filename).parts
            canonical = "/".join(parts).casefold()
            kind = stat.S_IFMT(entry.external_attr >> 16)
            if (not parts or entry.filename.startswith("/") or
                    "\\" in entry.filename or ".." in parts or
                    kind not in (0, stat.S_IFREG, stat.S_IFDIR) or canonical in seen):
                raise ValueError(f"Unsafe or duplicate ZIP entry: {entry.filename!r}")
            seen.add(canonical)
            if not entry.is_dir():
                files["/".join(parts)] = entry
        roots = [name[:-len("manifest.json")] for name in files
                 if name == "manifest.json" or name.count("/") == 1 and name.endswith("/manifest.json")]
        if len(roots) != 1:
            raise ValueError("Expected one diagnostic manifest")
        prefix = roots[0]
        names = {name[len(prefix):] for name in files if name.startswith(prefix)}
        summary, wanted = inspect(lambda name: archive.read(files[prefix + name]), names)
        if extract:
            root = Path(tempfile.mkdtemp(prefix="rearview-diagnostics-"))
            try:
                for name in sorted(wanted):
                    destination = root / name
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    with archive.open(files[prefix + name]) as source, destination.open("xb") as output:
                        shutil.copyfileobj(source, output)
            except BaseException:
                shutil.rmtree(root)
                raise
            summary["root"] = str(root)
        return summary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path)
    parser.add_argument("--extract", action="store_true", help="Extract listed evidence to a private temporary folder")
    args = parser.parse_args()
    try:
        if args.input.is_dir():
            root = args.input.resolve()
            candidates = list(root.iterdir())
            candidates += [file for folder in candidates if folder.is_dir() and not folder.is_symlink()
                           for file in folder.iterdir()]
            files = {file.relative_to(root).as_posix(): file for file in candidates
                     if file.is_file() and not file.is_symlink()}
            result, _ = inspect(lambda name: files[name].read_bytes(), set(files))
            result["root"] = str(root)
        else:
            result = inspect_zip(args.input, args.extract)
        print(json.dumps(result, ensure_ascii=False, indent=2))
    except (ValueError, TypeError, AttributeError, KeyError, OSError, RuntimeError, zipfile.BadZipFile) as error:
        parser.exit(1, f"Diagnostic inspection failed: {error}\n")


if __name__ == "__main__":
    main()
