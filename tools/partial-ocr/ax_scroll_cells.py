"""Track visible, uniquely identifiable AX paragraph texts at successive native draws."""
import argparse
import collections
import json
import math
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("roots", nargs="+",type=Path)
args = parser.parse_args()
for root in args.roots:
    trace, = (root / "traces").glob("*/events.jsonl")
    moves = json.loads((root / "actions.json").read_text())
    start, end = moves[0]["start"], moves[-1]["end"]
    captures, paragraphs, layouts = {}, {}, {}
    previous, seen = set(), set()
    prior_capture = None
    times = collections.defaultdict(list)
    for line in trace.open():
        row = json.loads(line)
        event, fields, key, t = row["event"], row["fields"], row.get("capture"), row["time"]
        if event == "capture.received":
            captures[key] = int(fields["receivedAt"])/1e9
        if event == "asset" and fields.get("label") in ("ax-paragraphs.json","render-layout.json"):
            file = trace.parent / fields["file"]
            if not file.exists():
                continue
            data = json.loads(file.read_text())
            if fields["label"] == "ax-paragraphs.json":
                units = data["units"]
                counts = collections.Counter(u.get("text") for u in units)
                paragraphs[key] = {u["node"]:u["text"] for u in units if u.get("text") and counts[u["text"]] == 1}
            else:
                layouts[key] = [r["node"] for r in data if r.get("status") == "rendered"]
        if event != "display.drawn" or fields.get("hasAXTranslationArtwork") != "true" or fields.get("windowVisible") != "true":
            continue
        if key not in paragraphs or key not in layouts or key not in captures:
            continue
        if key != prior_capture:
            if prior_capture in paragraphs:
                previous = set(paragraphs[prior_capture].values())
            seen = set()
            prior_capture = key
        for node in layouts[key]:
            source = paragraphs[key].get(node)
            if not source or source in seen:
                continue
            seen.add(source)
            if start <= t < end:
                times["existing" if source in previous else "new"].append((t-captures[key])*1000)
    print(root, {kind: {"n":len(vals),"p95ms":round(sorted(vals)[math.ceil(.95*len(vals))-1])}
                 for kind,vals in times.items()})
