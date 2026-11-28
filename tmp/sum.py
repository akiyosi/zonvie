#!/usr/bin/env python3
"""sum.py <prefix>...: brief lat.py + d2g.py lines for tmp/cap/<prefix>_*.csv"""
import glob
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
extra = [a for a in sys.argv[1:] if a.startswith("--")]
for prefix in [a for a in sys.argv[1:] if not a.startswith("--")]:
    files = sorted(glob.glob(str(HERE / "cap" / f"{prefix}_[0-9].csv")))
    if not files:
        print(f"(no files for {prefix})")
        continue
    out = subprocess.run([sys.executable, str(HERE / "lat.py"), "--brief", *extra, *files],
                         capture_output=True, text=True).stdout
    brief = [l for l in out.splitlines() if l.startswith(("BRIEF", "  send wait", "  guard band", "  late draw"))]
    print("\n".join(brief))
    print(subprocess.run([sys.executable, str(HERE / "d2g.py"), "--brief", *files],
                         capture_output=True, text=True).stdout.rstrip())
    print()
