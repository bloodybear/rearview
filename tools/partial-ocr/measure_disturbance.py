"""Overlay activity when synthetic inputs change without editing text."""
import argparse
import json
from pathlib import Path
import subprocess
import time


def measure(app, fixture, cell, kind, sensitivity, preparation):
    cell.mkdir()
    pidfile, control = cell / "pid", cell / "control.json"
    with (cell / "fixture.log").open("w") as log:
        proc = subprocess.Popen([fixture, pidfile, control, "--document", "--disturbance=" + kind],
                                stdout=log, stderr=log)
        try:
            for _ in range(100):
                if pidfile.exists() and pidfile.read_text().strip() == str(proc.pid):
                    break
                time.sleep(.1)
            else:
                raise RuntimeError("fixture did not start")
            command = [app/"Contents/MacOS/Rearview", "--verify-comparison-live", str(proc.pid), control, cell,
                       "--document", "--overlay", "--only-enabled", "--yomi-only", "--progressive",
                       "--interval", "250", "--partial-interval", "50", "--capture-fps", "12", "--burst", "--burst-period-ms", "100",
                       "--scenario", preparation, "--repeats", "2", "-translation.protectNonSourceText", "NO",
                       "-translation.includeEnglish", "NO", "-ocr.scrollUpdates.enabled", "YES",
                       "-ocr.vision.scrollUpdates.enabled", "YES", "-ocr.yomi.scrollUpdates.enabled", "YES", "-ocr.hybrid.scrollUpdates.enabled", "YES",
                       "-captureChangeSensitivity", sensitivity]
            with (cell / "app.log").open("w") as stream:
                subprocess.run(command, check=True, stdout=stream, stderr=stream, timeout=90)
        finally:
            proc.terminate()
            proc.wait(timeout=10)
    return summarize(cell, kind, sensitivity)


def summarize(cell, kind, sensitivity):
    data = json.loads((cell/"live.json").read_text())
    assert data["overlay"] and data["nativeTranslation"] and data["progressive"] and not data["protectsNonSourceText"]
    assert data["captureFPS"] == 12 and data["burstPeriodMS"] == 100
    assert data.get("sensitivity", "normal") == sensitivity
    run, = data["runs"]
    assert run["provider"] == "yomi" and run["enabled"]
    applied = {e["serial"]: e for e in map(json.loads, (cell/"control.json.events.jsonl").read_text().splitlines())}
    commands = run["burstCommands"]
    assert len(commands) == 40 and all(applied[c["serial"]]["kind"] == kind for c in commands)
    start = applied[commands[0]["serial"]]["appliedAt"]
    end = applied[commands[-1]["serial"]]["appliedAt"] + .10
    events = run["events"]
    assert run["burstSettled"] and not run.get("burstTimelineIncomplete")
    assert events[0]["uptime"] < start and events[-1]["uptime"] >= end
    decisions = [e["fields"] for e in events if start <= e["uptime"] < end and e["name"] == "change.analyzed"]
    assert decisions
    ids = {f["frameID"] for f in decisions}
    return dict(kind=kind, sensitivity=sensitivity, inputs=len(commands), captures=len(decisions),
                changes=sum(float(f["ratio"]) > 0 for f in decisions),
                requests=sum(e["name"] == "ocr.request" and e["fields"].get("processingFrameID") in ids for e in events),
                draws=sum(str(d["frameID"]) in ids for d in run["burstDisplays"]),
                cpu=round(run["burstInputCPUPercent"], 2), idle=round(run["idleCPUPercent"], 2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("apps", type=Path, nargs="+", help="One or more signed development apps")
    parser.add_argument("--sensitivity", default="normal", choices=["low", "normal", "high"])
    parser.add_argument("--preparation", choices=["sentence", "broad"], default="sentence",
                        help="Warm up with one edited row or all rows before the same 40 test inputs")
    parser.add_argument("--kinds", nargs="+", default=["noise", "marker"], choices=["noise", "marker", "still"])
    args = parser.parse_args()
    root = args.output.resolve()
    root.mkdir(exist_ok=False, parents=True)
    fixture = root/"fixture"
    subprocess.run(["swiftc", str(Path(__file__).with_name("fixture.swift")), "-o", fixture], check=True)
    for index, app in enumerate(args.apps):
        for kind in args.kinds:
            row = measure(app.resolve(), fixture, root/f"{index}-{kind}", kind, args.sensitivity, args.preparation)
            row["app"] = str(app)
            row["preparation"] = args.preparation
            with (root/"results.jsonl").open("a") as log:
                print(json.dumps(row), file=log)
            print(row, flush=True)


if __name__ == "__main__":
    main()
