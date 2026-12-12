import json
from pathlib import Path
import tempfile
import unittest
from analysis import collect, engine_stats, flags, p95, replacement_times
from quality import audit, prepare, page
from corpus import select
from compare_product import pages
from cadence import summarize as cadence
from routing import combine, partition


class TranslationLabTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.file = Path(self.tmp.name) / 'log.jsonl'
        self.corpus = [dict(id='a', group='code', origin='test', source='保存("</script>") // 公開',
                            segments=['保存', '公開'], code=True),
                       dict(id='b', group='ui', origin='test', source='戻る', segments=['戻る'], code=False)]
        self.records = [dict(event='startup', engine='test'),
                        dict(event='batch', size=2, round=0, engine='test', ids=['a','b'],
                             out=['저장','공개','뒤로'], elapsed=[10, 40, 30], cpu=22, ms=41, peakMB=23)]
        self.write()

    def write(self):
        self.file.write_text(''.join(json.dumps(x)+'\n' for x in self.records))

    def test_wait_for_all_segments(self):
        report = engine_stats(self.corpus, self.file)['sizes'][2]
        self.assertEqual(report['first']['median'], 30)
        self.assertEqual(report['latency']['median'], 35)
        self.assertEqual(report['latency']['p95'], 40)
        self.assertEqual(p95(list(range(1,21))),19)

    def test_retains_partial_failures(self):
        batch = self.records[1]
        batch.update(error='timeout', elapsed=[10,-1,30], out=['저장','','뒤로'])
        self.write()
        results = collect(self.corpus, self.file)[1][2,0][0]
        self.assertEqual(results['a']['errors'], [None,'timeout'])
        self.assertFalse(results['a']['complete'])
        self.assertTrue(results['b']['complete'])
        self.assertEqual(engine_stats(self.corpus, self.file)['sizes'][2]['failed'], 1)

    def test_follow_up_precedes_end_of_main_queue(self):
        row = dict(since=70, first=56, details=dict(modelReturn=55),
                   calls=[dict(start=5,end=98),dict(start=99,end=126),dict(start=128,end=200)])
        self.assertEqual(replacement_times(row),(29,26,1))
        del row['calls'][1]
        with self.assertRaises(ValueError):
            replacement_times(row)

    def test_group_timings_and_missing_round(self):
        self.write()
        groups = engine_stats(self.corpus, self.file)['sizes'][2]['groups']
        self.assertEqual(groups['code']['latency']['median'],40)
        self.assertEqual(groups['ui']['latency']['median'],30)
        self.records[1]['round'] = 1
        self.write()
        with self.assertRaises(ValueError):
            collect(self.corpus,self.file)

    def test_preview_measures_first_result_and_later_replacement(self):
        a, b = self.corpus
        self.assertEqual(partition(self.corpus,'split',10), {'apple':[a], 'other':[b]})
        def run(rows):
            outputs = {k:dict(ms=t,complete=ok,raw=[v]) for k,t,ok,v in rows}
            return {(1,0):(outputs,[dict(offset=10,ms=300,cpu=90,ids=list(outputs))])}
        runs = {'apple':run([('a',80,True,'A'),('b',260,True,'B')]),
                'other':run([('b',45,True,'b')])}
        summary = combine(self.corpus,'preview',runs)
        self.assertEqual(summary['replacements'],['b'])
        self.assertEqual(summary['firstMS'],55)
        self.assertEqual(summary['within200'],2)
        self.assertEqual(summary['lastFinalMS'],270)
        runs['other'] = run([('b',22,False,'')])
        summary = combine(self.corpus,'preview',runs)
        self.assertEqual(summary['within200'],1)
        self.assertEqual(summary['secondaryFailures'],['b'])
        self.assertEqual(summary['replacements'],[])

    def test_incomplete_or_reordered_log_rejected(self):
        for key, value in [('ids',['b','a']), ('ids',['a']), ('elapsed',[10,20,42]), ('out',[])]:
            original = self.records[1][key]
            self.records[1][key] = value
            self.write()
            with self.assertRaises(ValueError):
                collect(self.corpus, self.file)
            self.records[1][key] = original

    def test_blind_ratings_and_escaping(self):
        data = prepare(self.corpus, {'Apple':self.file, 'Other':self.file}, 2)
        self.assertNotIn('保存("</script>', page(data))
        review = dict(token=data['token'], ratings={'a':[0,3]})
        result = audit(data, review)
        self.assertEqual(result['rows'],1)
        self.assertEqual(result['flags']['falseNegative'],1)
        self.assertEqual(sum(x['majorOrWorse'] for x in result['totals'].values()),1)
        review['ratings']['b'] = [1,None]
        incomplete = audit(data,review)
        self.assertEqual((incomplete['rows'],incomplete['incomplete']),(1,1))
        self.assertEqual(incomplete['flags'],result['flags'])
        review['token'] = 'from a different comparison'
        with self.assertRaises(ValueError):
            audit(data, review)

    def test_product_repeat_keeps_failures_visible(self):
        row = dict(event='product', reading='initial', ids=['a','b'], status=['translated','failed'],
                   errors=['','timeout'], out=['첫 문장',''], elapsed=[12,20], cpu=5, ms=21, peakMB=19)
        self.records = [self.records[0], row, dict(row, reading='repeat', out=['바뀐 결과',''])]
        self.write()
        _, stats = pages(self.file, self.corpus)
        self.assertEqual(stats['repeatDifferences'], ['a'])
        self.assertEqual(stats['initial']['status']['failed'], 1)
        self.assertEqual(stats['initial']['units']['n'], 1)
        self.records.pop()
        self.write()
        with self.assertRaises(ValueError):
            pages(self.file, self.corpus)

    def test_cadence_requires_matching_outputs_before_both_deadlines(self):
        reference = {k:['translated', k, ''] for k in 'abcdef'}
        replies = [dict(id=k, tick=i//2, out=k, at=t, status='returned')
                   for i,(k,t) in enumerate(zip('abcdef',[100,190,201,392,410,560]))]
        replies[-2]['out'] = 'stale'
        row = dict(width=2, period=200, arrivals=[0,190,400,600], replies=replies, drain=1)
        result = cadence([row],reference)
        self.assertEqual((result['ticks'],result['anyReady'],result['allReady']),(3,3,0))
        self.assertEqual(result['late'],2)
        self.assertEqual(result['mismatches'],['e'])
        row['replies'][1]['id']='a'
        with self.assertRaises(ValueError):
            cadence([row],reference)

    def test_triage(self):
        self.assertIn('알 수 없는 토큰', flags('ファイル','<unk> 파일'))
        self.assertIn('URL 차이', flags('[詳細](https://example.net)','[상세]'))
        self.assertIn('식별자 차이', flags('設定 load_data','설정 Load_data'))
        self.assertIn('통화 확인', flags('百円','백원'))
        self.assertNotIn('통화 확인', flags('１００円','100엔'))
        self.assertIn('그림 기호 누락', flags('📁ファイル 📂開く','파일 열기'))
        self.assertIn('부정 확인', flags('保存しないでください','저장하세요'))
        self.assertIn('숫자 차이', flags('３０日', '3일'))
        self.assertNotIn('숫자 차이', flags('1,024円', '1024엔'))
        self.assertIn('원문 유지', flags('承認','承認'))
        self.assertIn('빈 결과', flags('失敗', ''))
        self.assertEqual(flags('保存せずに終了','저장하지 않고 닫기'), [])

    def test_policy_and_selection(self):
        a = self.corpus[0]
        non_target = dict(self.corpus[1],segments=[])
        b = dict(a,code=False)
        self.assertEqual(len(select([a,a,b,non_target],True)), 2)


if __name__ == '__main__':
    unittest.main()
