import unittest

from ax_light_metrics import draw_metrics, profile_cpu


def capture(frame, seconds):
    return dict(name="capture.received", uptime=seconds,
                fields=dict(frameID=frame, receivedAt=str(round(seconds * 1e9))))


def change(frame, seconds):
    return dict(name="change.analyzed", uptime=seconds, fields=dict(frameID=frame, ratio="0.5"))


def draw(frame, seconds, visible="true", translated="true"):
    return dict(name="display.drawn", uptime=seconds, fields=dict(
        processingFrameID=frame, windowVisible=visible, hasAXTranslationArtwork=translated))


class LightMetricsTests(unittest.TestCase):
    def test_cpu_uses_elapsed_intervals_and_profiler_denominator(self):
        self.assertEqual(profile_cpu([
            dict(elapsedSeconds=1.0, cpuPercent=60),
            dict(elapsedSeconds=1.004, cpuPercent=200),
        ]), 60.6)
        self.assertEqual(profile_cpu([dict(elapsedSeconds=0.0005, cpuPercent=40)]), 80.0)
        self.assertIsNone(profile_cpu([]))
        self.assertIsNone(profile_cpu([dict(elapsedSeconds=-1, cpuPercent=50)]))

    def test_last_changed_capture_precedes_command_end(self):
        events = [
            capture("prior", 0.9), capture("changed", 1.9), change("changed", 1.91),
            draw("prior", 2.01), draw("changed", 2.02, visible="false"),
            draw("changed", 2.03, translated="false"), capture("next", 2.04),
            draw("changed", 2.1), draw("changed", 2.11), draw("next", 2.2),
            capture("settled", 2.23),
            dict(name="ax.settle.started", uptime=2.25, fields=dict(frameID="settled")),
            dict(name="ax.requested", uptime=2.27, frame="task", fields=dict(processingFrameID="settled")),
            dict(draw("settled", 2.3), frame="task"),
        ]
        result = draw_metrics(events, 1, 2)
        self.assertTrue(result["completeWindow"])
        self.assertEqual(result["lastInputChangeToDrawMS"], 200)
        self.assertEqual(result["lastInputChangeDrawOffsetMS"], 100)
        self.assertEqual(result["firstPostInputMS"], 200)
        self.assertEqual(result["firstSettledDrawMS"], 300)

    def test_settle_on_an_already_drawn_capture_links_the_new_task(self):
        events = [
            capture("a", 0.9), capture("b", 1.8), change("b", 1.81),
            dict(draw("b", 1.97), frame="motion"),
            dict(name="ax.settle.started", uptime=2.05, fields=dict(frameID="b")),
            dict(name="ax.requested", uptime=2.07, frame="settle", fields=dict(processingFrameID="b")),
            dict(draw("b", 2.08), frame="motion"), dict(draw("b", 2.21), frame="settle"),
        ]
        result = draw_metrics(events, 1, 2)
        self.assertEqual(result["drawCount"], 1)
        self.assertEqual(result["firstSettledDrawMS"], 210)
        self.assertIsNone(result["firstPostInputMS"])

    def test_negative_offset_represents_draw_before_input_end(self):
        events = [capture("a", 0.9), capture("b", 1.3), change("b", 1.31),
                  draw("a", 1.4), draw("b", 1.6), draw("b", 1.7), capture("c", 2.1)]
        result = draw_metrics(events, 1, 2)
        self.assertEqual(result["drawCount"], 2)
        self.assertEqual(result["latestFPS"], 1)
        self.assertEqual(result["lastInputChangeToDrawMS"], 300)
        self.assertEqual(result["lastInputChangeDrawOffsetMS"], -400)
        self.assertIsNone(result["firstPostInputMS"])

    def test_incomplete_or_unchanged_window_does_not_claim_a_response(self):
        events = [capture("x", 0.9), change("x", 0.95), draw("x", 1.1), capture("y", 2.1)]
        self.assertIsNone(draw_metrics(events, 1, 2)["lastInputChangeToDrawMS"])
        for sequence in (events[1:], events[:-1], [], [events[0], change("missing", 1.5), events[-1]]):
            result = draw_metrics(sequence, 1, 2)
            self.assertFalse(result["completeWindow"])
            self.assertIsNone(result["lastInputChangeDrawOffsetMS"])
