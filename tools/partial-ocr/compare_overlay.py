"""Run paired native overlay measurements. Supply an unused result directory."""
import argparse
import json
import math
import statistics
import subprocess
import time
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("output", type=Path)
parser.add_argument("--baseline-only", action="store_true")
parser.add_argument("--compare-interval", action="store_true")
parser.add_argument("--fresh-text", action="store_true")
parser.add_argument("--provider", choices=["yomi","vision"])
parser.add_argument("--scenario", choices=["sentence","scroll"])
args = parser.parse_args()
root = args.output.resolve()
root.mkdir(parents=True, exist_ok=False)
repo = Path(__file__).resolve().parents[2]
app = repo / "dist/Rearview-dev.app/Contents/MacOS/Rearview"
fixture = root / "fixture"
subprocess.run(["swiftc", str(Path(__file__).with_name("fixture.swift")), "-o", str(fixture)], check=True)
control = root / "control.json"
pidfile = root / "pid"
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
        for provider, interval in [("yomi",250), ("vision",500)]:
            if args.provider and provider != args.provider:
                continue
            for scenario in ([args.scenario] if args.scenario else ["sentence","scroll"]):
                baseline = (12, interval)
                candidate = (12, 200) if args.compare_interval else (24, interval)
                conditions = [baseline] if args.baseline_only else [baseline, candidate, candidate, baseline]
                for index, (fps, full) in enumerate(conditions):
                    cell = root / f"{provider}-{scenario}-{index}"
                    cell.mkdir()
                    cmd = [str(app),"--verify-comparison-live",str(proc.pid),str(control),str(cell),
                           "--document","--overlay","--capture-fps",str(fps),f"--{provider}-only",
                           "--only-enabled","--interval",str(full),"--partial-interval","50",
                           "--repeats","6","--burst","--scenario",scenario]
                    if args.fresh_text:
                        cmd.append("--fresh-text")
                    with (cell / "run.log").open("w") as stream:
                        result = subprocess.run(cmd, stdout=stream, stderr=stream)
                    data = json.loads((cell / "live.json").read_text()) if (cell / "live.json").exists() else {}
                    row = dict(provider=provider, scenario=scenario, fps=fps, exit=result.returncode)
                    if (result.returncode == 0 and data.get("overlay") and data.get("runs")
                            and data.get("captureFPS") == fps and len(data["rows"]) == 6
                            and all(not r["timeout"] for r in data["rows"])):
                        times = sorted(r["drawLatencyMS"] for r in data["rows"] if not r["timeout"])
                        burst = data["runs"][0]
                        commands = burst["burstCommands"]
                        start,end = commands[0]["started"],commands[-1]["started"]
                        displays = [d for d in burst["burstDisplays"] if start <= d["uptime"] <= end]
                        row.update(medianMS=statistics.median(times),p95MS=times[math.ceil(len(times)*.95)-1],
                                   drawnFrameRate=len(displays)/(end-start),cpu=burst["burstInputCPUPercent"],
                                   idleCPU=burst["idleCPUPercent"],settled=burst["burstSettled"])
                    summary.append(row)
                    (root / "summary.json").write_text(json.dumps(summary,indent=2))
                    if "medianMS" not in row:
                        break
    finally:
        proc.terminate()
        proc.wait()
if not summary or any("medianMS" not in row for row in summary):
    raise SystemExit("One or more measurements failed. See summary.json and cell logs.")
