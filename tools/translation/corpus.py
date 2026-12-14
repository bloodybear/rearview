"""Build a deterministic test pool from local fixtures and optional recorded OCR/scroll inputs."""
import argparse
import hashlib
import json
from pathlib import Path
import random
import re
import subprocess
from collections import Counter, defaultdict

ROOT = Path(__file__).resolve().parents[2]
FIX = ROOT / 'notion-fixtures/fixtures'
UI = """保存
取り消す
やり直す
共有を停止
読み取り専用
完全に削除
変更を保存せずに終了しますか？
この操作は取り消すことができません。
残高が不足しているため決済できません。
ファイルの上書きを許可しない
この端末では通知を受け取らない
承認するまで公開されません。
公開後も編集できます。
有効期限まであと3日です。
1件も選択されていません。
すべて選択
接続を解除
アクセス権をリクエスト
来週の月曜日までに提出してください。
変更が反映されるまでに最大15分かかります。
ログインしたままにする
現在のページだけを印刷
別のアカウントで続ける
管理者以外は削除できません。
削除されたファイルは30日後に完全に消去されます。
更新を確認
通知を一時停止
選択した項目を移動
送信前に確認する
下書きに戻す
新しいウィンドウで開く
保存する前に閉じないでください。""".splitlines()


def observations(ocr=None, scroll=None):
    def item(group, source, origin, code=False, reference=None):
        return dict(group=group, source=source, origin=origin, code=code, clean=reference)
    for text in UI:
        yield item('ui', text, 'controls')
    for text in ['Save', '저장하지 않음', '2026-01-02', 'version = 1.2']:
        yield item('control', text, 'excluded')
    if scroll:
        for path in sorted(scroll.glob('*/shift/0-Final/scroll/*-control/native-paragraphs.json')):
            prior = path.parent.with_name(path.parent.name.replace('control', 'baseline')) / path.name
            old = {unit.get('translationSourceText') for unit in json.loads(prior.read_text())['units']}
            for unit in json.loads(path.read_text())['units']:
                text = unit.get('translationSourceText')
                if text and text not in old and not unit.get('inlineContent') and '\n' not in text:
                    yield item('scroll', text, str(path.relative_to(scroll)), unit.get('isCodeBlock', False))
    if ocr:
        pairs = json.loads(ocr.read_text())
        for provider in ['vision', 'yomi']:
            for p in pairs[provider]:
                if p['got'] and not p['code']:
                    yield item(provider, p['got'], p['name'], reference=p['src'])
    for row in json.loads((FIX / 'project-database/rows.json').read_text()):
        for name, fields in row['properties'].items():
            for key in ('title', 'rich_text'):
                for value in fields.get(key, []):
                    yield item('table', value['text']['content'], name)
            for key in ('select', 'status'):
                if key in fields:
                    yield item('table', fields[key]['name'], name)
    for folder in ['long-reading', 'rich-document', 'layout-stress', 'mixed-language',
                   'media-diagrams', 'page-navigation']:
        code = False
        for n, raw in enumerate((FIX / folder / 'content.md').read_text().splitlines()):
            line = raw.strip()
            if line.startswith('```'):
                code = not code
                continue
            if not line or line.startswith(('<', '!', '---', '$$')):
                continue
            origin = f'{folder}:{n+1}'
            if code:
                yield item('code', raw, origin, True)
                continue
            if line.startswith('|'):
                for cell in line.strip('|').split('|'):
                    if cell.strip():
                        yield item('table', cell.strip(), origin)
                continue
            line = re.sub(r'^(?:#+|[-*>])\s+', '', line)
            group = 'mixed' if folder == 'mixed-language' else 'long' if len(line) > 85 else 'prose'
            yield item(group, line, origin)
            if len(line) > 60:
                for sentence in re.split(r'(?<=。)', line):
                    if len(sentence) >= 8 and sentence != line:
                        yield item('sentence', sentence, origin)


def select(plans, full=False):
    """Group sampling, with duplicate source/policy pairs kept out of all timing runs."""
    rng = random.Random(127)
    groups = defaultdict(list)
    seen = set()
    for entry in plans:
        if entry['segments']:
            groups[entry['group']].append(entry)
    for values in groups.values():
        rng.shuffle(values)
    selected = []
    # Include representative faulty and successful OCR, even if a clean row also occurs.
    quota = dict(ui=24, table=20, prose=18, mixed=12, code=8, long=12, scroll=16,
                 vision=12, yomi=12, sentence=10)
    for group in quota:
        if group in ('vision', 'yomi'):
            groups[group].sort(key=lambda x: x['clean'] == x['source'])
    for i in range(max(map(len, groups.values())) if full else max(quota.values())):
        for group, cap in quota.items():
            if not full and i >= cap:
                continue
            while groups[group]:
                e = groups[group].pop(0)
                k = (e['source'], e['code'])
                if k not in seen:
                    seen.add(k)
                    selected.append(e)
                    break
    return selected


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('lab', type=Path)
    p.add_argument('destination', type=Path)
    p.add_argument('--ocr', type=Path)
    p.add_argument('--scroll', type=Path)
    args = p.parse_args()
    dest = args.destination
    dest.mkdir(parents=True, exist_ok=True)
    pool = list(observations(args.ocr, args.scroll))
    for i, entry in enumerate(pool):
        entry['id'] = f'u{i:04d}'
    data = subprocess.check_output([str(args.lab), 'plan'], input=json.dumps(pool).encode())
    (dest / 'observations.json').write_bytes(data)
    for name in ['pilot', 'full']:
        rows = select(json.loads(data), name == 'full')
        encoded = json.dumps(rows, ensure_ascii=False, sort_keys=True).encode()
        (dest / (name+'.json')).write_bytes(encoded)
        print(name, len(rows), Counter(r['group'] for r in rows), hashlib.sha256(encoded).hexdigest())
