"""Compare signed Rearview builds on a local AppKit fixture with real overlay draws."""
import argparse
import json
import math
import statistics
import subprocess
import time
from pathlib import Path


VARIANTS = {
    "vision": ("baseline", 500, ["--vision-only"]),
    "yomi": ("baseline", 250, ["--yomi-only"]),
    "progressive": ("candidate", 500, ["--vision-only", "--progressive"]),
    "hybrid": ("candidate", 500, ["--hybrid-only", "--progressive"]),
    "hybrid-atomic": ("candidate", 500, ["--hybrid-only"]),
    "yomi-progressive": ("candidate", 250, ["--yomi-only", "--progressive"]),
}


def revision_metrics(run, received, changes, limits, progressive):
    """Join each actual draw to its last preceding submission, even on a reused capture ID."""
    if "revisionSubmissions" not in run:
        return {}
    submissions = {}
    for entry in run["revisionSubmissions"]:
        submissions.setdefault(entry["frameID"], []).append(entry)
    draws = []
    for event in run["events"]:
        if not changes[0] <= event["uptime"] < limits[-1]:
            continue
        f = event["fields"]
        if progressive:
            if event["name"] != "ocr.preview.drawn" or int(f.get("painted", 0)) == 0:
                continue
            frame = f["frameID"]
        else:
            if event["name"] != "display.drawn" or f.get("hasComposite") != "true" or f.get("windowVisible") != "true":
                continue
            frame = f.get("shownCaptureID", f.get("processingFrameID"))
        t = event["uptime"]
        shown = next((s for s in reversed(submissions.get(frame, [])) if s["uptime"] <= t), None)
        if shown and shown["revisions"] and frame in received:
            draws.append((received[frame], t, shown["revisions"]))
    latencies = []
    for cmd, start, end in zip(run["burstCommands"], changes, limits):
        if not cmd["changed"]:
            continue
        hits = [t for captured,t,revisions in draws if start <= captured <= t < end
                and cmd["serial"] % 1000 in revisions]
        if hits:
            latencies.append((min(hits)-start)*1000)
    return dict(revisionMS=latencies, revisionTimely=sum(t < 200 for t in latencies),
                revisionDraws=len(draws), revisionSubmissions=len(run["revisionSubmissions"]))


def continuity_metrics(run, received, changes, limits):
    """Measure old paint separately. An old build cannot report zero holds."""
    draws = [(e["uptime"], e["fields"]) for e in run["events"]
             if e["name"] == "ocr.preview.drawn" and changes[0] <= e["uptime"] < limits[-1]
             and "held" in e["fields"]]
    if not draws:
        return {}
    held = [f for _, f in draws if int(f["held"]) > 0]
    observed = retained = 0
    for command, start, limit in zip(run["burstCommands"], changes, limits):
        if not command["changed"]:
            continue
        first = next((f for t, f in draws if start <= received.get(f.get("frameID"), -1) <= t < limit), None)
        if first is not None:
            observed += 1
            retained += int(int(first["held"]) > 0)
    coalesced = sum(e["name"] == "ocr.preview.unchanged" and changes[0] <= e["uptime"] < limits[-1]
                    for e in run["events"])
    return dict(heldDraws=len(held), coalescedProgress=coalesced,
                heldOnMovement=sum(int(f["moved"]) > 0 for f in held),
                heldOnConfirmed=sum(f["confirmed"] == "true" for f in held),
                firstEditDraws=observed, firstEditDrawsWithHold=retained)


def summarize(path, applied, burst_period_ms=None):
    data = json.loads(path.read_text())
    if not data["overlay"] or not data["nativeTranslation"] or data["protectsNonSourceText"]:
        raise ValueError("expected native translation in the overlay with protection off")
    if len(data["runs"]) != 1 or not data["rows"] or len(data["rows"]) != data["repetitions"]:
        raise ValueError("missing isolated input samples")
    run = data["runs"][0]
    if run.get("burstTimelineIncomplete"):
        raise ValueError("missing events during burst sampling")
    if burst_period_ms is not None and (data.get("burstPeriodMS") != burst_period_ms
                                        or not run.get("revisionSubmissions")):
        raise ValueError("this build did not record the requested burst period and revisions")
    if not run["burstSettled"] or any(row["timeout"] for row in data["rows"]):
        raise ValueError("timed out or failed to settle")
    isolated = [(row["changed"], 1000 * (row["drawnAt"] - applied[row["serial"]])) for row in data["rows"]]
    times = sorted(ms for _, ms in isolated)
    if times[0] < 0:
        raise ValueError("isolated draw predates the applied change")
    commands = run["burstCommands"]
    if len(commands) < 2:
        raise ValueError("need multiple burst inputs")
    start, end = commands[0]["started"], commands[-1]["started"]
    active = [d for d in run["burstDisplays"] if start <= d["uptime"] <= end]
    stamps = [start] + [d["uptime"] for d in active] + [end]
    events = run["events"]
    received = {e["fields"]["frameID"]: int(e["fields"]["receivedAt"]) / 1e9
                for e in events if e["name"] == "capture.received"}
    if any(d["frameID"] not in received for d in run["burstDisplays"]):
        raise ValueError("missing capture timestamp for a displayed frame")
    if not all(c["serial"] in applied for c in commands):
        raise ValueError("fixture did not apply every command")
    changes = [applied[c["serial"]] for c in commands]
    if any(a >= b for a, b in zip(changes, changes[1:])):
        raise ValueError("fixture changes are out of order")
    period = statistics.median(b-a for a, b in zip(changes, changes[1:]))
    limits = changes[1:] + [changes[-1] + period]
    # The live runner records the first painted composite per capture.
    # Keep late draws in this latency distribution, even if they miss a command.
    capture_to_paint = [(d["uptime"] - received[d["frameID"]]) * 1000 for d in run["burstDisplays"]
                        if changes[0] <= received[d["frameID"]] < limits[-1]]
    if any(ms < 0 for ms in capture_to_paint):
        raise ValueError("burst draw predates the capture")
    first, current, intervals, fresh = [], [], [], 0
    for command, onset, limit in zip(commands, changes, limits):
        hits = [d for d in run["burstDisplays"]
                if onset <= received.get(d["frameID"], -1) <= d["uptime"] < min(limit, onset+.2)]
        if hits:
            first.append((hits[0]["uptime"] - onset)*1000)
            intervals.append(hits[0]["uptime"])
        if any(d.get("targetChanged") == command["changed"] for d in hits):
            current.append(onset)
            fresh += int(command["changed"])
    span = limits[-1] - changes[0]
    gaps = [changes[0]] + intervals + [limits[-1]]

    def count(name):
        return sum(e["name"] == name and start <= e["uptime"] <= end for e in events)

    def first_draw_ms(confirmed):
        if not any(e["name"] == "session.start" for e in events) or not received:
            return None
        for event in events:
            fields = event["fields"]
            if data.get("progressive"):
                if event["name"] != "ocr.preview.drawn" or int(fields.get("painted", 0)) == 0:
                    continue
                if confirmed and fields.get("confirmed") != "true":
                    continue
            elif (event["name"] != "display.drawn" or fields.get("hasComposite") != "true"
                  or fields.get("windowVisible") != "true"):
                continue
            return (event["uptime"] - min(received.values())) * 1000
        return None

    return dict(inputCount=len(commands), inputMedianMS=1000*period,
                **revision_metrics(run, received, changes, limits, data["progressive"]),
                **continuity_metrics(run, received, changes, limits),
                drawCount=len(active), drawFPS=len(active)/(end-start),
                timely=len(first), timelyFPS=len(first)/span, timelyMedianMS=statistics.median(first) if first else None,
                timelyGapMS=max(b-a for a, b in zip(gaps, gaps[1:]))*1000, targetTimely=len(current),
                firstMS=first_draw_ms(False), firstConfirmedMS=first_draw_ms(True),
                freshTimely=fresh, freshInputs=sum(int(c["changed"]) for c in commands),
                duration=span, timelyMS=first, captureToPaintMS=capture_to_paint,
                freshMS=[ms for changed, ms in isolated if changed],
                returnMS=[ms for changed, ms in isolated if not changed],
                capturedDrawIDs=sum(d["frameID"] in received for d in run["burstDisplays"]),
                moved=sum(int(d.get("moved", 0)) > 0 for d in active),
                medianMS=statistics.median(times), p95MS=times[math.ceil(.95 * len(times)) - 1],
                gapMS=max(b-a for a, b in zip(stamps, stamps[1:]))*1000,
                cpu=run["burstInputCPUPercent"], idle=run["idleCPUPercent"],
                yomi=count("ocr.hybrid.yomi"), requests=count("ocr.request"),
                modelStarts=count("translation.model.start"), settled=run["burstSettled"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--variants", nargs="+", choices=VARIANTS, default=["vision", "yomi", "progressive", "hybrid"])
    parser.add_argument("--pair-builds", action="store_true",
                        help="Compare each requested mode between builds with the same settings")
    parser.add_argument("--scenarios", nargs="+", choices=["sentence", "scroll", "broad"], default=["scroll", "sentence"])
    parser.add_argument("--passes", type=int, default=2)
    parser.add_argument("--repeats", type=int, default=4)
    parser.add_argument("--burst-period-ms", type=int, help="Override the default 150 ms and verify fixture revisions")
    parser.add_argument("--audit-final", action="store_true", help="Check final OCR geometry against a fresh full pass after timing.")
    parser.add_argument("--fps", type=int, default=12)
    parser.add_argument("--full-ms", type=int, help="Override the selected engine's full interval")
    parser.add_argument("--partial-ms", type=int, default=50)
    parser.add_argument("--hybrid-yomi-ms", type=int, default=250)
    parser.add_argument("--sensitivity", choices=["low", "normal", "high"], default="normal")
    parser.add_argument("--preview-floor-ms", type=int, help="Override the hybrid preview floor (100–2000 ms)")
    parser.add_argument("--confirmation-ms", type=int, nargs=2, metavar=("LOCAL", "MOTION"),
                        help="Override the hybrid confirmation waits (0–2000 ms each)")
    parser.add_argument("--hybrid-timing", choices=["balanced", "efficient", "responsive"], default="balanced")
    parser.add_argument("--no-scroll", action="store_true")
    parser.add_argument("--no-partial", action="store_true")
    args = parser.parse_args()
    if not 1 <= args.fps <= 30 or not 0 <= args.partial_ms <= 2000:
        parser.error("invalid fps (1–30) or partial interval (0–2000 ms)")
    if any(value is not None and not 100 <= value <= 2000 for value in (args.full_ms, args.hybrid_yomi_ms, args.preview_floor_ms)):
        parser.error("full interval must be 100–2000 ms")
    if args.burst_period_ms is not None and not 50 <= args.burst_period_ms <= 500:
        parser.error("burst period must be 50–500 ms")
    if args.confirmation_ms and not all(0 <= value <= 2000 for value in args.confirmation_ms):
        parser.error("confirmation waits must be 0–2000 ms")
    selected = [(name, *VARIANTS[name]) for name in args.variants]
    if args.pair_builds:
        selected = [(f"{build}-{name}", build, interval, flags)
                    for name, _, interval, flags in selected for build in ("baseline", "candidate")]
    root = args.output.resolve()
    root.mkdir(parents=True, exist_ok=False)
    fixture, control, pidfile = root / "fixture", root / "control.json", root / "pid"
    subprocess.run(["swiftc", str(Path(__file__).with_name("fixture.swift")), "-o", str(fixture)], check=True)
    summary = []
    with (root / "fixture.log").open("w") as log:
        proc = subprocess.Popen([fixture, pidfile, control, "--document"], stdout=log, stderr=log)
        try:
            for _ in range(100):
                if pidfile.exists() and pidfile.read_text().strip() == str(proc.pid):
                    break
                time.sleep(.1)
            else:
                raise RuntimeError("fixture did not start")
            for scenario in args.scenarios:
                for turn in range(args.passes):
                    for name, build, interval, args_for_mode in selected[::1 if turn % 2 == 0 else -1]:
                        app = getattr(args, build).resolve() / "Contents/MacOS/Rearview"
                        cell = root / f"{name}-{scenario}-{turn}"
                        cell.mkdir()
                        command = [str(app), "--verify-comparison-live", str(proc.pid), str(control), str(cell),
                                   "--document", "--overlay", "--capture-fps", str(args.fps), "--only-disabled" if args.no_partial else "--only-enabled",
                                   "--interval", str(args.full_ms or interval), "--partial-interval", str(args.partial_ms),
                                   "--yomi-interval", str(args.hybrid_yomi_ms), "--repeats", str(args.repeats),
                                   "--burst", "--scenario", scenario, "--fresh-text", *args_for_mode,
                                   "-translation.protectNonSourceText", "NO", "-translation.includeEnglish", "NO",
                                   "-ocr.recognitionLanguages", "unset", "-ocr.scrollUpdates.enabled", "NO" if args.no_scroll else "YES",
                                   "-captureChangeSensitivity", args.sensitivity]
                        if args.preview_floor_ms is not None:
                            command.extend(["-hybrid.previewFloor", str(args.preview_floor_ms)])
                        if args.confirmation_ms:
                            command.extend(["-hybrid.localDelay", str(args.confirmation_ms[0]),
                                            "-hybrid.motionDelay", str(args.confirmation_ms[1])])
                        if args.hybrid_timing != "balanced":
                            command.append("--" + args.hybrid_timing)
                        command.extend(["-hybrid.ocr.recognitionLanguages", "unset"])
                        for mode in ("vision", "yomi", "hybrid"):
                            command.extend([f"-ocr.{mode}.scrollUpdates.enabled", "NO" if args.no_scroll else "YES"])
                        if args.audit_final:
                            command.append("--audit-final")
                        if args.burst_period_ms is not None:
                            command.extend(["--burst-period-ms", str(args.burst_period_ms)])
                        with (cell / "run.log").open("w") as stream:
                            result = subprocess.run(command, stdout=stream, stderr=stream)
                        row = dict(name=name, scenario=scenario, turn=turn, exit=result.returncode)
                        if result.returncode == 0:
                            try:
                                applied = {e["serial"]: e["appliedAt"] for e in map(json.loads,
                                    (root / "control.json.events.jsonl").read_text().splitlines())}
                                data = json.loads((cell / "live.json").read_text())
                                actual = data["progressive"]
                                if (data["captureFPS"] != args.fps or data["minimumIntervalMS"] != (args.full_ms or interval)
                                        or data["partialMinimumIntervalMS"] != args.partial_ms):
                                    raise ValueError("unexpected capture or refresh interval")
                                if data.get("sensitivity", "normal") != args.sensitivity:
                                    raise ValueError("unexpected change sensitivity")
                                if args.preview_floor_ms is not None and data["hybridTiming"]["previewFloor"] != args.preview_floor_ms:
                                    raise ValueError("unexpected preview floor")
                                if args.confirmation_ms and [data["hybridTiming"][k] for k in ("localDelay", "motionDelay")] != args.confirmation_ms:
                                    raise ValueError("unexpected confirmation waits")
                                if data["runs"][0]["enabled"] == args.no_partial:
                                    raise ValueError("unexpected partial setting")
                                if "scrollEnabled" in data and data["scrollEnabled"] != (not args.no_partial and not args.no_scroll):
                                    raise ValueError("unexpected scroll setting")
                                if actual != ("--progressive" in args_for_mode):
                                    raise ValueError("build forced a different update style")
                                row.update(summarize(cell / "live.json", applied, args.burst_period_ms))
                            except (AssertionError, ValueError, OSError, KeyError, IndexError) as error:
                                row["error"] = repr(error)
                        summary.append(row)
                        (root / "summary.json").write_text(json.dumps(summary, indent=2))
                        print(cell.name, {k: round(v, 2) if isinstance(v, float) else v for k, v in row.items()
                                          if k in ("exit", "timelyFPS", "timelyMedianMS", "medianMS", "cpu", "moved", "error")}, flush=True)
        finally:
            proc.terminate()
            proc.wait()
    if not summary or not all(r.get("settled") for r in summary):
        raise SystemExit("One or more runs did not complete. Check summary.json and the cell logs.")


if __name__ == "__main__":
    main()
