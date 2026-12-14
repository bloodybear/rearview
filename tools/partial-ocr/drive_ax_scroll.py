"""Drive an AX sequence collector for an already verified Notion replay."""
import argparse
import json
import subprocess
import time
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("replay", type=Path, help="Current scenario result.json")
parser.add_argument("output", type=Path, help="New measurement directory")
parser.add_argument("--app", type=Path, help="Signed development app bundle")
parser.add_argument("--style", choices=["atomic","progressive"], default="atomic")
parser.add_argument("--horizontal", action="store_true", help="Move right/left in a wide table")
parser.add_argument("--window-id", help="Target a specific verified Notion window")
parser.add_argument("--short", action="store_true", help="Use six inputs to fit the event history")
parser.add_argument("--light", action="store_true", help="Measure without frame-by-frame trace assets")
parser.add_argument("--ax-interval-ms", type=int, default=250,
                    help="Full AX interval for this measurement process (100–2000 ms)")
parser.add_argument("--fps", type=int, default=12)
parser.add_argument("--partial-ms", type=int, default=50)
parser.add_argument("--settle-ms", type=int, default=200)
parser.add_argument("--sensitivity", choices=["low", "normal", "high"], default="normal")
parser.add_argument("--motion", choices=["always", "possible", "broad", "scene", "disabled", "verifiedBody"])
parser.add_argument("--no-partial", action="store_true")
parser.add_argument("--no-scroll", action="store_true")
args = parser.parse_args()
if not 1 <= args.fps <= 30 or not 0 <= args.partial_ms <= 2000 or not 0 <= args.settle_ms <= 2000:
    parser.error("invalid fps (1–30), partial or settle interval (0–2000 ms)")
if not 100 <= args.ax_interval_ms <= 2000:
    parser.error("--ax-interval-ms must be between 100 and 2000")
repo = Path(__file__).resolve().parents[2]
data = json.loads(args.replay.read_text())
if data["status"] not in ("verified","complete","partial") or not data.get("documentUnchanged"):
    parser.error("Supply a completed replay with verified document integrity")
out = args.output.resolve()
out.mkdir(parents=True, exist_ok=False)
control = out / "control"
control.mkdir()
(control / "phases.json").write_text('["initial","after-scroll"]')
cmd = ["open","-n","-g","-W","-a",str(args.app.resolve() if args.app else repo / "dist/Rearview-dev.app"),
       "--stdout",str(out / "stdout.log"),"--stderr",str(out / "stderr.log"),"--args",
       "--collect-ax-report","--root",str(repo / "notion-fixtures"),"--run-id",data["runId"],
       "--ax-repeat","1","--ax-report-sequence-control",str(control),"--ax-measure-auto-scroll",
       "--ax-measure-live-draw","--export-diagnostics",
       "--command-status-file",str(out / "status"),"--ax-coordinate-correction","yomi",
       "-captureTargetFPS",str(args.fps),"-captureChangeSensitivity",args.sensitivity,
       "-ax.partialUpdates.enabled","NO" if args.no_partial else "YES",
       "-ax.scrollUpdates.enabled","NO" if args.no_scroll else "YES",
       "-axRefreshIntervalMilliseconds",str(args.ax_interval_ms),"-ax.partialMinimumIntervalMilliseconds",str(args.partial_ms),
       "-axSettleMilliseconds",str(args.settle_ms),"-translationDisplayMode","overlay"]
if args.motion:
    cmd.extend(["--measure-motion-search", args.motion])
cmd.extend(["-mirrorUpdateStyle",args.style])
if not args.light:
    cmd.extend(["--refresh-trace-root",str(out / "traces")])
proc = subprocess.Popen(cmd)
try:
    deadline = time.monotonic()+120
    while not (control / "ready-0.json").exists():
        if proc.poll() is not None or time.monotonic() >= deadline:
            raise RuntimeError("initial phase failed")
        time.sleep(.2)
    frame = data["screenshot"]["frame"]
    viewport = data["screenshot"].get("viewport") or frame
    x = viewport["x"] + viewport["width"]*.65-frame["x"]
    y = viewport["y"] + viewport["height"]*.55-frame["y"]
    actions = []
    directions = ["down","down","up","up","down","up"] if args.short else ["down"]*3+["up"]*3+["down","up"]*3
    if args.horizontal:
        directions = ["right" if d == "down" else "left" for d in directions]
    window_args = ["--window-id", args.window_id] if args.window_id else []
    for index,direction in enumerate(directions):
        started = time.clock_gettime(time.CLOCK_UPTIME_RAW)
        with (out / f"scroll-{index}.log").open("w") as log:
            subprocess.run(["orca","computer","scroll","--app","notion.id",*window_args,"--x",str(x),"--y",str(y),
                            "--direction",direction,"--pages",".9","--no-screenshot","--json"],
                           stdout=log, stderr=subprocess.STDOUT, timeout=40, check=True)
        actions.append(dict(direction=direction,start=started,end=time.clock_gettime(time.CLOCK_UPTIME_RAW)))
    (out / "actions.json").write_text(json.dumps(actions,indent=2))
    time.sleep(2)
    (control / "continue-1.json").write_text("{}")
    proc.wait(timeout=90)
finally:
    if proc.poll() is None:
        (control / "abort.json").write_text("{}")
        (control / "continue-1.json").write_text("{}")
if proc.returncode or (out / "status").read_text().strip() != "0":
    raise SystemExit("Collector reported an incomplete phase. Inspect the saved trace and status.")
