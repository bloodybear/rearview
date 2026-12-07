import importlib.util
import json
from pathlib import Path
import unittest

spec=importlib.util.spec_from_file_location('inspect_diagnostics',Path(__file__).parents[1]/'tools/inspect_diagnostics.py')
module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)

class PerformanceTests(unittest.TestCase):
    def event(self,name,t,fields=None,frame='frame'):
        return dict(name=name,uptime=t,fields=fields or {},frame=frame,date='2026-11-27T00:00:00Z')
    def test_shared_model_not_counted_twice_and_p95_requires_samples(self):
        events=[self.event('translation.model.end',1,{'modelBatch':'batch','seconds':'0.2'},frame=f) for f in ['a','b']]
        result=module.performance_summary(dict(schemaVersion=1,records=events))
        self.assertEqual(result['stages']['translation.model.end']['samples'],1)
        self.assertIsNone(result['stages']['translation.model.end']['p95Ms'])
    def test_preview_and_missing_formal_result_are_not_zero_latency(self):
        events=[self.event('processing.start',1,{'mode':'ax'}),self.event('display.drawn',1.1,{'axScrollPreview':'true'})]
        result=module.performance_summary(dict(schemaVersion=1,records=events))
        self.assertIsNone(result['slowestFrames'][0]['processingToFinalDrawMs'])
        self.assertFalse(result['slowestFrames'][0]['finalDrawObserved'])
    def test_final_draw_after_completion_and_partial_reason(self):
        events=[self.event('processing.start',1,{'mode':'ax'}),self.event('processing.phase',1.4,{'phase':'completed'}),self.event('display.drawn',1.5,{'axScrollPreview':'false'}),self.event('ax.incomplete_reasons',1.2,{'marker_bounds_unavailable':'2','processingFrameID':'12'})]
        result=module.performance_summary(dict(schemaVersion=1,records=events,droppedRecords=5))
        self.assertEqual(result['slowestFrames'][0]['processingToFinalDrawMs'],500)
        self.assertEqual(result['incompleteReasons'],{'marker_bounds_unavailable':2})
        self.assertEqual(result['droppedRecords'],5)
    def test_final_draw_without_removed_preview_field(self):
        events=[self.event('processing.start',1,{'mode':'ax'}),
                self.event('processing.phase',1.4,{'phase':'completed'}),
                self.event('display.drawn',1.5)]
        result=module.performance_summary(dict(schemaVersion=1,records=events))
        self.assertEqual(result['slowestFrames'][0]['processingToFinalDrawMs'],500)
        self.assertTrue(result['slowestFrames'][0]['finalDrawObserved'])

    def test_no_displayed_frame_can_have_no_events_file(self):
        files={'manifest.json':json.dumps(dict(schemaVersion=1,frames=[]))}
        result,_=module.inspect(files.__getitem__,set(files))
        self.assertFalse(result['eventsAvailable'])
        self.assertEqual(result['frames'],[])

    def test_ax_queue_api_errors_and_repeated_request_are_aggregated_once(self):
        fields={'ax.requestID':'request','ax.queueWaitSeconds':'0.05','ax.api.AXRole.count':'3','ax.api.AXRole.seconds':'0.03','ax.api.AXRole.maxSeconds':'0.02','ax.api.AXRole.errorNegative25204':'1'}
        events=[self.event('ax.access',1,fields),self.event('ax.access',2,fields)]
        result=module.performance_summary(dict(schemaVersion=1,records=events))
        self.assertEqual(result['axAPIs']['AXRole']['count'],3)
        self.assertEqual(result['axAPIs']['AXRole']['errors'],{'-25204':1})
        self.assertEqual(result['stages']['ax.queue']['p50Ms'],50)

    def test_line_failures_distinguish_attempts_unknown_totals_and_deduplicate(self):
        summary={'requestID':'r','schemaVersion':'1','finalAttempt':'2','total':'3','omitted':'1',
                 'attempt.1.reason.nonpositive':'2','attempt.2.reason.api_error':'1'}
        sample={'requestID':'r','sample':'0','attempt':'1','reason':'nonpositive','discoveredLines':'2','discoveryComplete':'false'}
        events=[self.event('ax.line_failures',1,summary),self.event('ax.line_failures',2,summary),
                self.event('ax.line_failure',1,sample),self.event('ax.line_failure',2,sample)]
        result=module.performance_summary(dict(schemaVersion=1,records=events))['lineFailures']
        self.assertEqual(result['finalAttemptCounts'],{'reason.api_error':1})
        self.assertEqual(result['earlierAttemptCounts'],{'reason.nonpositive':2})
        self.assertEqual(result['omittedSamples'],1)
        self.assertEqual(len(result['samples']),1)
        self.assertIsNone(result['samples'][0]['totalLineCount'])
        self.assertEqual(result['samples'][0]['attemptRole'],'earlier')

    def test_missing_summary_does_not_establish_final_failure(self):
        result=module.performance_summary(dict(schemaVersion=1,records=[self.event('ax.line_failure',1,{'sample':'0','attempt':'1'})]))['lineFailures']
        self.assertEqual(result['status'],'not_recorded_or_not_retained')
        self.assertEqual(result['samples'][0]['attemptRole'],'unknown')

    def test_stage_version_explains_old_metadata_attribution(self):
        old=module.performance_summary(dict(schemaVersion=1,records=[self.event('ax.access',1,{})]))
        self.assertIsNotNone(old['stageTimingNote'])
        new=module.performance_summary(dict(schemaVersion=1,records=[self.event('ax.access',1,{'ax.stageTimingVersion':'2'})]))
        self.assertIsNone(new['stageTimingNote'])

    def test_old_zip_has_no_performance_and_new_file_is_extracted(self):
        files={'manifest.json':json.dumps(dict(schemaVersion=1,frames=[])),'events.jsonl':''}
        result,_=module.inspect(files.__getitem__,set(files))
        self.assertEqual(result['performance']['status'],'not_recorded_by_this_build')
        files['manifest.json']=json.dumps(dict(schemaVersion=1,frames=[],performanceFile='performance.json'))
        files['performance.json']=json.dumps(dict(schemaVersion=1,records=[]))
        result,wanted=module.inspect(files.__getitem__,set(files))
        self.assertIn('performance.json',wanted)
        self.assertEqual(result['performance']['recordCount'],0)

if __name__=='__main__':unittest.main()
