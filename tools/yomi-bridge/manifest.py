#!/usr/bin/env python3
"""Record the pinned module/model and unsigned library shipped by packaging."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys

go, destination = sys.argv[1:]
destination = Path(destination)
module = json.loads(subprocess.check_output([go, 'list', '-m', '-json', 'github.com/y3owk1n/yomi']))
model = Path(module['Dir']) / 'models/cjk'
weights = model / 'weights.bin'
sha = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
expected = 'b720c7946b75ae2614e09fc28cb2103dbc37337c7c7408dbe3b51bd8d5693fec'
if sha(weights) != expected:
    raise SystemExit('Refusing to package a different CJK model')
report = {
    'model': 'cjk-580eb0274bbcbca7ce1b8997f6fcb6cef1994d95',
    'moduleVersion': module['Version'], 'moduleSum': module['Sum'],
    'go': subprocess.check_output([go, 'version'], text=True).strip(),
    'workers': 4, 'weightsSHA256': expected, 'modelJSONSHA256': sha(model / 'model.json'),
    'unsignedLibrarySHA256': sha(destination / 'librearview_yomi.dylib'),
}
(destination / 'yomi-build.json').write_text(json.dumps(report, indent=2) + '\n')
