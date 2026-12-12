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


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('log', type=Path)
    p.add_argument('command', nargs=argparse.REMAINDER)
    a = p.parse_args()
    samples = []
    initial = gpu()
    begin = time.monotonic()
    with subprocess.Popen(a.command) as process:
        while process.poll() is None:
            samples.append([time.monotonic()-begin, gpu()])
            try:
                process.wait(timeout=.45)
            except subprocess.TimeoutExpired:
                pass
    a.log.write_text(json.dumps(dict(command=a.command, seconds=time.monotonic()-begin, status=process.returncode,
                                     gpuBefore=initial, deviceUtilization=samples), indent=2))
    raise SystemExit(process.returncode)


if __name__ == '__main__':
    main()
