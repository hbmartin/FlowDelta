"""Runs release flowdelta --timings 5 times (after one warm-up) on the two plan ranges and prints the medians."""

import json
import statistics
import subprocess
import sys
import time

binary, repo = sys.argv[1], sys.argv[2]
extra = sys.argv[3:]
ranges = [("3af3d1d~1", "3af3d1d"), ("c5bb248", "ba43e54")]
for base, target in ranges:
    rows = []
    walls = []
    subprocess.run([binary, "-C", repo, "--timings", *extra, base, target], capture_output=True)
    for _ in range(5):
        start = time.monotonic()
        p = subprocess.run([binary, "-C", repo, "--timings", *extra, base, target], capture_output=True, text=True)
        walls.append((time.monotonic() - start) * 1000)
        assert p.returncode == 0, p.stderr
        line = [entry for entry in p.stderr.splitlines() if entry.startswith("{")][-1]
        rows.append(json.loads(line))
    keys = sorted(rows[0])
    med = {key: round(statistics.median(row[key] for row in rows), 1) for key in keys}
    print(f"{base}..{target} {' '.join(extra)}: wall median {statistics.median(walls):.0f} ms "
          f"(min {min(walls):.0f}, max {max(walls):.0f})")
    print("  ", json.dumps(med))
