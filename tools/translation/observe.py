"""Sample host-wide Apple GPU counters alongside one command. Includes unrelated GPU activity."""
import argparse
import json
import plistlib
import subprocess
import time
from pathlib import Path


def gpu():
    blob = subprocess.check_output(['ioreg','-r','-c','IOAccelerator','-d','1','-a'])
    values = [v['PerformanceStatistics']['Device Utilization %'] for v in plistlib.loads(blob)
              if 'Device Utilization %' in v.get('PerformanceStatistics', {})]
    return max(values) if values else None


def service():
    # Apple runs inference outside the app. This counter is shared across clients.
    rows = subprocess.check_output(['ps','-Ao','pid,time,rss,comm'], text=True).splitlines()
    for line in rows:
        if line.endswith('/Translation.framework/translationd'):
            pid, duration, rss, _ = line.split(None, 3)
            seconds = 0.
            for field in duration.split(':'):
                seconds = seconds*60 + float(field)
            return dict(pid=int(pid), seconds=seconds, rssMB=int(rss)/1024)
    return None


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('log', type=Path)
    p.add_argument('command', nargs=argparse.REMAINDER)
    a = p.parse_args()
    samples = []
    initial = gpu()
    before = service()
    begin = time.monotonic()
    with subprocess.Popen(a.command) as process:
        while process.poll() is None:
            samples.append([time.monotonic()-begin, gpu()])
            try:
                process.wait(timeout=.45)
            except subprocess.TimeoutExpired:
                pass
    a.log.write_text(json.dumps(dict(command=a.command, seconds=time.monotonic()-begin, status=process.returncode,
                                     gpuBefore=initial, deviceUtilization=samples,
                                     serviceBefore=before, serviceAfter=service()), indent=2))
    raise SystemExit(process.returncode)


if __name__ == '__main__':
    main()
