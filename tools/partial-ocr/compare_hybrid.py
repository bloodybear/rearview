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
    "hybrid": ("candidate", 500, ["--hybrid-only"]),
}


def summarize(path, applied):
    data = json.loads(path.read_text())
    assert data["overlay"] and data["nativeTranslation"] and not data["protectsNonSourceText"]
    assert len(data["runs"]) == 1 and len(data["rows"]) == data["repetitions"]
    run = data["runs"][0]
    assert run["burstSettled"] and not any(row["timeout"] for row in data["rows"])
    times = sorted(1000 * (row["drawnAt"] - applied[row["serial"]]) for row in data["rows"])
    commands = run["burstCommands"]
    start, end = commands[0]["started"], commands[-1]["started"]
    active = [d for d in run["burstDisplays"] if start <= d["uptime"] <= end]
    stamps = [start] + [d["uptime"] for d in active] + [end]
    events = run["events"]
    received = {e["fields"]["frameID"]: int(e["fields"]["receivedAt"]) / 1e9
                for e in events if e["name"] == "capture.received"}
    if not all(c["serial"] in applied for c in commands):
        raise ValueError("fixture did not apply every command")
    changes = [applied[c["serial"]] for c in commands]
    period = statistics.median(b-a for a, b in zip(changes, changes[1:]))
    limits = changes[1:] + [changes[-1] + period]
    first, current, intervals = [], [], []
    for command, onset, limit in zip(commands, changes, limits):
        hits = [d for d in run["burstDisplays"]
                if onset <= received.get(d["frameID"], -1) <= d["uptime"] < min(limit, onset+.2)]
        if hits:
            first.append((hits[0]["uptime"] - onset)*1000)
            intervals.append(hits[0]["uptime"])
        if any(d.get("targetChanged") == command["changed"] for d in hits):
            current.append(onset)
    span = limits[-1] - changes[0]
    gaps = [changes[0]] + intervals + [limits[-1]]

    def count(name):
        return sum(e["name"] == name and start <= e["uptime"] <= end for e in events)
    return dict(inputCount=len(commands), drawCount=len(active), drawFPS=len(active)/(end-start),
                timely=len(first), timelyFPS=len(first)/span, timelyMedianMS=statistics.median(first) if first else None,
                timelyGapMS=max(b-a for a, b in zip(gaps, gaps[1:]))*1000, targetTimely=len(current),
                capturedDrawIDs=sum(d["frameID"] in received for d in run["burstDisplays"]),
                moved=sum(int(d.get("moved", 0)) > 0 for d in active),
                medianMS=statistics.median(times), p95MS=times[math.ceil(.95 * len(times)) - 1],
                gapMS=max(b-a for a, b in zip(stamps, stamps[1:]))*1000,
                cpu=run["burstInputCPUPercent"], idle=run["idleCPUPercent"],
                yomi=count("ocr.hybrid.yomi"), requests=count("ocr.request"), settled=run["burstSettled"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--variants", nargs="+", choices=VARIANTS, default=list(VARIANTS))
    parser.add_argument("--scenarios", nargs="+", choices=["sentence", "scroll", "broad"], default=["scroll", "sentence"])
    parser.add_argument("--passes", type=int, default=2)
    parser.add_argument("--repeats", type=int, default=4)
    args = parser.parse_args()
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
                    for name in args.variants[::1 if turn % 2 == 0 else -1]:
                        build, interval, args_for_mode = VARIANTS[name]
                        app = getattr(args, build).resolve() / "Contents/MacOS/Rearview"
                        cell = root / f"{name}-{scenario}-{turn}"
                        cell.mkdir()
                        command = [str(app), "--verify-comparison-live", str(proc.pid), str(control), str(cell),
                                   "--document", "--overlay", "--capture-fps", "12", "--only-enabled",
                                   "--interval", str(interval), "--partial-interval", "50", "--repeats", str(args.repeats),
                                   "--burst", "--scenario", scenario, "--fresh-text", *args_for_mode,
                                   "-translation.protectNonSourceText", "NO", "-translation.includeEnglish", "NO",
                                   "-ocr.recognitionLanguages", "unset", "-ocr.scrollUpdates.enabled", "YES"]
                        with (cell / "run.log").open("w") as stream:
                            result = subprocess.run(command, stdout=stream, stderr=stream)
                        row = dict(name=name, scenario=scenario, turn=turn, exit=result.returncode)
                        if result.returncode == 0:
                            try:
                                applied = {e["serial"]: e["appliedAt"] for e in map(json.loads,
                                    (root / "control.json.events.jsonl").read_text().splitlines())}
                                row.update(summarize(cell / "live.json", applied))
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
