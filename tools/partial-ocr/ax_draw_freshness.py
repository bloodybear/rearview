"""Audit changed captures superseding an AX draw and post-collection alignment time."""
import bisect
import collections
import json
import statistics
import sys
from pathlib import Path

for root in map(Path, sys.argv[1:]):
    actions = json.loads((root / "actions.json").read_text())
    start, end = actions[0]["start"], actions[-1]["end"]
    trace, = (root / "traces").glob("*/events.jsonl")
    rows = [json.loads(line) for line in trace.open()]
    captures = {r.get("capture"):int(r["fields"]["receivedAt"])/1e9 for r in rows
                if r["event"] == "capture.received"}
    changes = sorted(captures[r["capture"]] for r in rows if r["event"] == "change.analyzed"
                     and float(r["fields"]["ratio"]) > 0 and r.get("capture") in captures)
    collections_at = {}
    aligned = []
    freshness = collections.Counter()
    drawn = set()
    for row in rows:
        t, key, task = row["time"], row.get("capture"), row.get("task")
        if not start <= t <= end:
            continue
        if row["event"] == "ax.actual":
            collections_at[task] = t
        if row["event"] == "yomi" and task in collections_at:
            aligned.append(1000*(t-collections_at[task]))
        fields = row["fields"]
        if (row["event"] == "display.drawn" and key in captures and key not in drawn
                and fields.get("windowVisible") == "true" and fields.get("hasAXTranslationArtwork") == "true"):
            drawn.add(key)
            newer = bisect.bisect_right(changes,t) - bisect.bisect_right(changes,captures[key])
            freshness["newerChange" if newer else "noNewerChange"] += 1
    print(root.name,dict(freshness),"postCollectionAlignmentMS",
          round(statistics.median(aligned),1) if aligned else None,"samples",len(aligned))
