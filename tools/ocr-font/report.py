#!/usr/bin/env python3
"""Render an additional font calibration review; raw captures/results remain local."""
import argparse
import html
import json
import os
import struct
from pathlib import Path


def geometry_check(root: Path, pairs):
    obstacles = json.loads((root / 'obstacles.json').read_text())
    sizes = {scenario: struct.unpack('>II', (root / f'{scenario}-source.png').read_bytes()[16:24])
             for scenario in {row['scenario'] for row in pairs}}

    def area(a, b):
        (x, y), (w, h) = a
        (xx, yy), (ww, hh) = b
        return max(0, min(x+w, xx+ww)-max(x, xx)) * max(0, min(y+h, yy+hh)-max(y, yy))

    overlaps = []
    for row in pairs:
        if not row.get('beforeFrame') or not row.get('afterFrame'):
            continue
        width, height = sizes[row['scenario']]
        for (x, y), (w, h) in obstacles[row['scenario']+row['provider']]:
            other = [[x*width, y*height], [w*width, h*height]]
            if all(abs(a-b) < .01 for aa, bb in zip(row['box'], other) for a, b in zip(aa, bb)):
                continue
            if area(row['afterFrame'], other) > .5 and area(row['beforeFrame'], other) <= .5:
                overlaps.append({'scenario': row['scenario'], 'provider': row['provider'], 'source': row['source']})
    result = {'pairedLines': len(pairs), 'newOverlaps': overlaps,
              'newlyTruncated': sum(row.get('beforeDisplayedText') == row.get('translation') and row.get('afterDisplayedText') != row.get('translation') for row in pairs)}
    (root / 'geometry-check.json').write_text(json.dumps(result, ensure_ascii=False, indent=2))
    return result


def render(root: Path, inputs_path: Path):
    summary = json.loads((root / 'summary.json').read_text())
    pairs = json.loads((root / 'pairs.json').read_text())
    inputs = json.loads(inputs_path.read_text())
    geometry = geometry_check(root, pairs)
    esc = html.escape
    content = ['<!doctype html><meta charset="utf-8"><title>OCR 글자 크기 보정 비교</title>',
               '<style>body{font:14px system-ui;margin:24px}table{border-collapse:collapse}td,th{border:1px solid #ccc;padding:6px;text-align:left}img{max-width:100%;border:1px solid #ccc}details{margin:16px 0}.images{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:12px}</style>',
               '<h1>OCR 글자 크기 보정 비교</h1>',
               '<p>실제 문서의 동일 캡처에서 AX 원문·위치가 대응하는 OCR 줄만 비교했습니다. '
               'AX 기준은 제품 렌더링 진단의 폰트 크기입니다. OCR 전후는 같은 줄의 실제 한국어 번역을 재사용했습니다. '
               '이미지는 대응 줄만 번역한 비교용 렌더링이며 나머지 OCR 박스는 배치 장애물로 유지했습니다. '
               '개별 줄 번역과 AX의 문단 번역은 문맥이 다르므로, 아래 AX 전체 이미지의 번역 내용까지 동일하다는 뜻은 아닙니다.</p>',
               '<p>기본값: ' + esc(str(summary['defaults'])) + '</p>',
               f'<p>대응 {geometry["pairedLines"]}줄 · 새 이웃 박스 침범 {len(geometry["newOverlaps"])}건 · 새 말줄임 {geometry["newlyTruncated"]}건</p>',
               '<table><tr><th>시나리오</th><th>엔진</th><th>용도</th><th>줄 수</th><th>중앙 절대 오차: 전 → 후</th></tr>']
    for row in summary.get('rendering', []):
        content.append('<tr>' + ''.join(f'<td>{esc(str(v))}</td>' for v in [row['scenario'], row['provider'], row['role'], row['count'],
                       f"{row['beforeMedianAbsolutePercent']:.1f}% → {row['afterMedianAbsolutePercent']:.1f}%"]) + '</tr>')
    content.append('</table><h2>대응 범위</h2><pre>' + esc(json.dumps(summary['coverage'], ensure_ascii=False, indent=2)) + '</pre>')
    if summary.get('translationFailures'):
        content.append('<h2>번역 실패</h2><pre>' + esc(json.dumps(summary['translationFailures'], ensure_ascii=False, indent=2)) + '</pre>')
    for item in inputs:
        scenario = item['scenario']
        content.append('<h2>' + esc(scenario) + '</h2>')
        folder = Path(item['folder'])
        report = folder / 'index.html'
        content.append(f'<a href="{esc(os.path.relpath(report, root))}">기존 고정 AX 보고서</a>')
        content.append(f'<details><summary>원본 캡처</summary><img src="{esc(scenario)}-source.png"></details>')
        native = folder / 'render-translated.png'
        if native.exists():
            content.append(f'<details><summary>제품 AX 전체 렌더링</summary><img src="{esc(os.path.relpath(native, root))}"></details>')
        for provider in ['vision', 'yomi']:
            content.append(f'<h3>{esc(provider)}</h3><div class="images">')
            for stage in ['before', 'after']:
                content.append(f'<div>{stage}<img src="{esc(scenario)}-{provider}-{stage}.png"></div>')
            content.append('</div><details><summary>줄별 수치와 동일 번역문</summary><table><tr><th>원문 / 번역문</th><th>AX 폰트 px</th><th>보정 전 px</th><th>보정 후 px</th></tr>')
            for row in pairs:
                if row['scenario'] != scenario or row['provider'] != provider:
                    continue
                def number(key):
                    return f'{row[key]:.2f}' if row.get(key) is not None else '미측정'
                content.append('<tr><td>' + esc(row['source']) + '<br>' + esc(row.get('translation') or row.get('translationStatus', '미번역')) + '</td>'
                               + ''.join(f'<td>{number(k)}</td>' for k in ['axFont', 'beforeFont', 'afterFont']) + '</tr>')
            content.append('</table></details>')
    content.append('<p>이 결과는 선택한 세 화면의 글자 크기·배치 검증입니다. 모든 문서의 폰트 일치를 보장하지 않으며 설정에서 조절할 수 있습니다.</p>')
    output = root / 'index.html'
    output.write_text('\n'.join(content))
    print(output.resolve())
    if geometry["newOverlaps"] or geometry["newlyTruncated"]:
        raise SystemExit("New overlap or truncation requires review")


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('results', type=Path)
    parser.add_argument('inputs', type=Path)
    args = parser.parse_args()
    render(args.results.resolve(), args.inputs.resolve())
