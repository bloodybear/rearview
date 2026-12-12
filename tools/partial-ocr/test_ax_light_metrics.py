import unittest

from ax_light_metrics import draw_metrics, pool, profile_cpu


def capture(frame, seconds):
    return dict(name="capture.received", uptime=seconds,
                fields=dict(frameID=frame, receivedAt=str(round(seconds * 1e9))))


def change(frame, seconds):
    return dict(name="change.analyzed", uptime=seconds, fields=dict(frameID=frame, ratio="0.5"))


def draw(frame, seconds, visible="true", translated="true"):
    return dict(name="display.drawn", uptime=seconds, fields=dict(
        processingFrameID=frame, windowVisible=visible, hasAXTranslationArtwork=translated))


class LightMetricsTests(unittest.TestCase):
    def test_pool_uses_all_latencies_and_correct_denominators(self):
        settings = dict(updateStyle="progressive", axIntervalMilliseconds="250")
        a = dict(run="a", phaseFailed=False, commandStatus="0", settings=settings, directions=["down"],
                 profileCPU=40, profileSeconds=2, completeWindow=True, inputSeconds=1,
                 ages=[10, 20, 30], changeCount=3, changeWaits=[100, 110, 300],
                 latestCount=2, untimedSettleCount=1,
                 visibleMaxGapMS=500, lastInputChangeToDrawMS=20, firstPostInputMS=None, firstSettledDrawMS=250)
        b = dict(a, run="b", profileCPU=60, profileSeconds=6, inputSeconds=3, ages=[50],
                 latestCount=1, changeCount=1, changeWaits=[200], untimedSettleCount=0, firstPostInputMS=350)
        result = pool([a, b])
        self.assertEqual(result["profileCPU"], 55)
        self.assertEqual(result["firstMedianMS"], 25)
        self.assertEqual(result["firstP95MS"], 50)
        self.assertEqual(result["drawFPS"], 1)
        self.assertEqual(result["visibleFPS"], 1.25)
        self.assertEqual(result["latestFPS"], .75)
        self.assertEqual(result["changeMedianMS"], 155)
        self.assertEqual(result["changeP95MS"], 300)
        self.assertEqual(result["changeWithin200MS"], 3)
        self.assertIsNone(pool([a, dict(b, changeWaits=[])])["changeMedianMS"])
        self.assertEqual(result["firstPostInputMS"], {"samples": 1, "median": 350})
        for invalid in (a, dict(b, commandStatus="1"), dict(b, phaseFailed=True), dict(b, completeWindow=False),
                        dict(b, settings={}), dict(b, directions=["up"]), dict(b, changeCount=0)):
            with self.assertRaises(ValueError):
                pool([a, invalid])

    def test_visible_preview_counts_once_excludes_empty_and_hidden_draws(self):
        def preview(frame, t, count=2, moved=1):
            return dict(name="ax.preview.drawn", uptime=t,
                        fields=dict(frameID=frame, painted=str(count), moved=str(moved)))
        events = [capture("old", .8), capture("a", 1.02), change("a", 1.03),
                  preview("a", 1.05), preview("a", 1.07), draw("a", 1.08),
                  capture("b", 1.35), change("b", 1.37), preview("b", 1.38, 0, 0),
                  draw("b", 1.4, visible="false"), draw("b", 1.61), draw("b", 2.1)]
        result = draw_metrics(events, 1, 2)
        self.assertEqual(result["drawCount"], 2)
        self.assertEqual(result["previewCaptures"], 1)
        self.assertEqual(result["movedCaptures"], 1)
        self.assertEqual(result["unpaintedCaptures"], 1)
        self.assertEqual(result["changeWithin200MS"], 1)
        self.assertEqual(result["changeP95MS"], 260)
        self.assertEqual(result["gapsOver200MS"], 2)

    def test_still_preview_and_its_finished_ax_task_share_one_untimed_draw(self):
        events = [capture("old", .9), capture("a", 1.1), change("a", 1.11), draw("a", 1.15),
                  dict(name="ax.settle.started", fields={"frameID": "s"}, uptime=1.4),
                  dict(name="ax.preview.drawn", fields={"frameID": "s", "painted": "4"}, uptime=1.41),
                  dict(name="ax.requested", fields={"processingFrameID": "s"}, frame="j", uptime=1.42),
                  dict(draw("s", 1.6), frame="j"), draw("a", 2.02)]
        result = draw_metrics(events, 1, 2)
        self.assertTrue(result["completeWindow"])
        self.assertEqual(result["drawCount"], 1)
        self.assertEqual(result["untimedSettleCount"], 1)
        self.assertEqual(result["visibleFPS"], 2)

    def test_changes_can_share_a_later_draw_without_inflating_fps(self):
        events = [
            capture("old", .9), capture("a", 1.1), change("a", 1.11),
            capture("b", 1.2), change("b", 1.21), draw("old", 1.22),
            draw("b", 1.4), draw("b", 1.42), draw("a", 1.5),
            capture("c", 1.95), change("c", 1.96), capture("new", 2.02), draw("new", 2.05),
        ]
        result = draw_metrics(events, 1, 2)
        self.assertEqual(result["drawCount"], 3)
        self.assertEqual(result["changeResponseCount"], 3)
        self.assertEqual(result["changeWithin200MS"], 2)
        self.assertEqual(result["changeMedianMS"], 200)
        self.assertEqual(result["changeP95MS"], 300)
        self.assertEqual(result["lastInputChangeToDrawMS"], 100)

    def test_truncated_response_does_not_hide_slow_changes(self):
        events = [dict(e, sequence=i) for i, e in enumerate([
            capture("a", .9), capture("b", 1.1), change("b", 1.11), draw("b", 1.2),
            capture("c", 1.85), change("c", 1.86), capture("post", 2.01), draw("post", 2.4),
        ])]
        events[-1]["sequence"] += 1
        for sequence in (events, events[:-1]):
            result = draw_metrics(sequence, 1, 2)
            self.assertTrue(result["completeWindow"])
            self.assertEqual(result["changeCount"], 2)
            self.assertEqual(result["changeResponseCount"], 1)
            for key in ("changeWithin200MS", "changeMedianMS", "changeP95MS", "lastInputChangeToDrawMS"):
                self.assertIsNone(result[key])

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

    def test_still_settle_has_a_draw_but_no_capture_latency(self):
        def settle(frame, time):
            return [
                dict(name="ax.settle.started", uptime=time, fields=dict(frameID=frame)),
                dict(name="ax.requested", uptime=time + .01, frame=frame, fields=dict(processingFrameID=frame)),
                dict(draw(frame, time + .10), frame=frame), dict(draw(frame, time + .12), frame=frame),
            ]
        events = [capture("start", .9), *settle("one", 1.2), *settle("two", 2.1)]
        result = draw_metrics(events, 1, 2)
        self.assertTrue(result["completeWindow"])
        self.assertEqual(result["untimedSettleCount"], 1)
        self.assertEqual(result["visibleFPS"], 1)
        self.assertEqual(result["drawCount"], 0)
        self.assertIsNone(result["firstP95MS"])
        self.assertIsNone(result["firstPostInputMS"])
        self.assertEqual(result["firstSettledDrawMS"], 200)
        # A draw from a different task still needs its own capture record.
        events[3]["frame"] = "unrelated"
        self.assertFalse(draw_metrics(events, 1, 2)["completeWindow"])

    def test_incomplete_or_unchanged_window_does_not_claim_a_response(self):
        events = [capture("x", 0.9), change("x", 0.95), draw("x", 1.1), capture("y", 2.1)]
        self.assertIsNone(draw_metrics(events, 1, 2)["lastInputChangeToDrawMS"])
        for sequence in (events[1:], events[:-1], [], [events[0], change("missing", 1.5), events[-1]]):
            result = draw_metrics(sequence, 1, 2)
            self.assertFalse(result["completeWindow"])
            self.assertIsNone(result["lastInputChangeDrawOffsetMS"])

    def test_gap_within_input_invalidates_the_window(self):
        events = [dict(event, sequence=index) for index, event in enumerate([
            capture("a", 0.9), capture("b", 1.1), change("b", 1.2),
            draw("b", 1.4), capture("c", 2.1),
        ])]
        result = draw_metrics(events, 1, 2)
        self.assertTrue(result["completeWindow"])
        self.assertEqual(result["changeCount"], 1)
        self.assertEqual(result["visibleMaxGapMS"], 600)
        del events[3]
        self.assertFalse(draw_metrics(events, 1, 2)["completeWindow"])
