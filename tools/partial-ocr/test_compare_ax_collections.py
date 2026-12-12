import json
import tempfile
import unittest
from pathlib import Path

from compare_ax_collections import content, summarize


class FixedViewComparisonTests(unittest.TestCase):
    def test_check_each_snapshot_even_when_app_signatures_agree(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            metadata = dict(totalAXCalls=8, partialCollection=dict(nativeReads=8),
                            imageRegions=[], documentSurfaces=[])
            row = dict(index=0, equal=True, baselineStatus="complete", partialStatus="complete",
                       controlStatus="complete", fullSeconds=.1, partialSeconds=.05, fullCPU=20,
                       partialCPU=15, partialCollection=dict(strategy="partial", nativeReads=5))
            (root / "summary.json").write_text(json.dumps([row]))
            for phase in ("baseline", "partial", "control"):
                folder = root / f"0-{phase}"
                folder.mkdir()
                calls = 5 if phase == "partial" else 8
                meta = dict(metadata, totalAXCalls=calls, partialCollection=dict(nativeReads=calls))
                (folder / "metadata.json").write_text(json.dumps(meta))
                (folder / "rawAx.json").write_text('[{"id": 0, "value": "A"}]')
                (folder / "native-paragraphs.json").write_text('{"units": []}')
            reference = content(root / "0-control", metadata)
            result = summarize([root], reference)
            self.assertEqual(result["issues"], {})
            self.assertEqual(result["median"]["fullCalls"], 8)
            self.assertEqual(result["median"]["partialCalls"], 5)
            (root / "0-partial/rawAx.json").write_text('[{"id": 0, "value": "B"}]')
            (root / "0-baseline/metadata.json").write_text(json.dumps(dict(metadata, totalAXCalls=7)))
            self.assertEqual(summarize([root], reference)["issues"],
                             {"partial.nodes": 1, "baseline.inconsistentCallCount": 1})
