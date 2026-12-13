import json
import tempfile
import unittest
from pathlib import Path

from compare_hybrid import summarize


class HybridMeasurementTests(unittest.TestCase):
    def test_rejects_gaps_in_measurement_window(self):
        self.run["burstTimelineIncomplete"] = True
        with self.assertRaisesRegex(ValueError, "missing events"):
            self.score()

    def setUp(self):
        self.applied = {0: 1, 1: 2, 2: 3, 3: 3.15, 4: 3.30, 5: 3.45}
        self.run = {
            "burstSettled": True, "idleCPUPercent": 12, "burstInputCPUPercent": 80,
            "burstCommands": [dict(serial=i, changed=i % 2 == 0, started=self.applied[i] - .01)
                              for i in range(2, 6)],
            "events": [dict(name="session.start", fields={}, uptime=0),
                       dict(name="ocr.preview.drawn", fields=dict(painted="0"), uptime=.1),
                       dict(name="ocr.preview.drawn", fields=dict(painted="4"), uptime=.2),
                       dict(name="ocr.preview.drawn", fields=dict(painted="8", confirmed="true"), uptime=.5)],
            "burstDisplays": [],
        }
        self.data = dict(overlay=True, nativeTranslation=True, protectsNonSourceText=False,
                         progressive=True, runs=[self.run], repetitions=2,
                         rows=[dict(serial=0, changed=True, drawnAt=1.6, timeout=False),
                               dict(serial=1, changed=False, drawnAt=2.1, timeout=False)])
        self.receive("initial", .05)

    def receive(self, frame, timestamp):
        self.run["events"].append(dict(name="capture.received", uptime=timestamp,
                                       fields=dict(frameID=frame, receivedAt=str(round(1e9*timestamp)))))

    def score(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "live.json"
            path.write_text(json.dumps(self.data))
            return summarize(path, self.applied)

    def test_held_draws_never_certify_fresh_translations_or_count_an_edit_twice(self):
        self.assertNotIn("heldDraws", self.score())
        self.receive("edited", 3.02)
        self.receive("next", 3.31)
        for frame, t, held in [("edited", 3.05, 1), ("edited", 3.10, 1), ("edited", 3.33, 1), ("next", 3.35, 0)]:
            self.run["events"].append(dict(name="ocr.preview.drawn", uptime=t, fields=dict(
                frameID=frame, painted="0", held=str(held), moved="0", confirmed="false")))
        for t in [2.8, 3.11, 3.7]:
            self.run["events"].append(dict(name="ocr.preview.unchanged", uptime=t, fields={}))
            self.run["events"].append(dict(name="translation.model.start", uptime=t, fields={}))
        metrics = self.score()
        self.assertEqual(metrics["heldDraws"], 3)
        self.assertEqual(metrics["coalescedProgress"], 1)
        self.assertEqual(metrics["modelStarts"], 1)
        self.assertEqual(metrics["firstEditDraws"], 2)
        self.assertEqual(metrics["firstEditDrawsWithHold"], 1)
        self.assertEqual(metrics["heldOnMovement"], 0)
        self.assertEqual(metrics["heldOnConfirmed"], 0)
        self.assertEqual(metrics["freshTimely"], 0)

    def test_count_inputs_once_excluding_stale_and_late_draws(self):
        for i, received, drawn in [(1, 3.02, 3.05), (2, 3.08, 3.11), (3, 3.14, 3.17),
                                   (4, 3.35, 3.46), (5, 3.5, 3.53)]:
            self.receive(str(i), received)
            self.run["burstDisplays"].append(dict(frameID=str(i), uptime=drawn, targetChanged=i == 2))
        result = self.score()
        self.assertEqual(result["timely"], 2)
        self.assertAlmostEqual(result["timelyFPS"], 2/.6)
        self.assertEqual(result["freshTimely"], 1)
        self.assertEqual(result["freshInputs"], 2)
        self.assertAlmostEqual(result["firstMS"], 150)
        self.assertAlmostEqual(result["firstConfirmedMS"], 450)
        self.assertAlmostEqual(result["freshMS"][0], 600)
        self.assertAlmostEqual(result["returnMS"][0], 100)

    def test_empty_burst_keeps_deadlines_and_rejects_missing_evidence(self):
        result = self.score()
        self.assertEqual(result["timelyFPS"], 0)
        self.assertAlmostEqual(result["timelyGapMS"], 600)
        self.run["burstDisplays"].append(dict(frameID="lost", uptime=3.6))
        with self.assertRaisesRegex(ValueError, "capture timestamp"):
            self.score()
        self.run["burstDisplays"].clear()
        self.run["burstSettled"] = False
        with self.assertRaisesRegex(ValueError, "settle"):
            self.score()

    def test_no_credit_after_200ms_even_on_a_slow_input_stream(self):
        self.applied[3] = 3.25
        self.receive("a", 3.05)
        self.run["burstDisplays"].append(dict(frameID="a", uptime=3.21))
        result = self.score()
        self.assertEqual(result["timely"], 0)
        self.assertAlmostEqual(result["captureToPaintMS"][0], 160)

    def test_capture_latency_only_uses_burst_inputs_and_rejects_reversed_timestamps(self):
        self.receive("a", 3.05)
        self.receive("b", 3.65)
        self.run["burstDisplays"] = [dict(frameID="initial", uptime=3.0),
                                     dict(frameID="a", uptime=3.08),
                                     dict(frameID="b", uptime=3.68)]
        result = self.score()
        self.assertEqual(len(result["captureToPaintMS"]), 1)
        self.assertAlmostEqual(result["captureToPaintMS"][0], 30)
        self.run["burstDisplays"][1]["uptime"] = 3.04
        with self.assertRaisesRegex(ValueError, "predates the capture"):
            self.score()

    def test_exact_revision_needs_a_matching_visible_draw_after_submission(self):
        self.receive("a", 3.01)
        self.receive("b", 3.31)
        self.run["revisionSubmissions"] = [
            dict(frameID="a", uptime=3.02, revisions=[]),
            dict(frameID="a", uptime=3.09, revisions=[2]),
            dict(frameID="b", uptime=3.32, revisions=[2])]
        def draw(frame, t):
            self.run["events"].append(dict(name="ocr.preview.drawn", uptime=t,
                                           fields=dict(frameID=frame,painted="4")))
        draw("a", 3.06)
        draw("b", 3.34)
        self.assertEqual(self.score()["revisionTimely"], 0)
        draw("a", 3.10)
        draw("a", 3.12)
        result = self.score()
        self.assertEqual(result["revisionTimely"], 1)
        self.assertAlmostEqual(result["revisionMS"][0], 100)

    def test_atomic_revision_after_deadline_retained_but_not_timely(self):
        self.data["progressive"] = False
        self.applied[3] = 3.25
        self.receive("a", 3.03)
        self.run["revisionSubmissions"] = [dict(frameID="a", uptime=3.18, revisions=[2])]
        self.run["events"].append(dict(name="display.drawn", uptime=3.22,
            fields=dict(processingFrameID="a", hasComposite="true", windowVisible="true")))
        result = self.score()
        self.assertEqual(result["revisionTimely"], 0)
        self.assertAlmostEqual(result["revisionMS"][0], 220)
