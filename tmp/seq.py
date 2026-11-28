#!/usr/bin/env python3
"""Run one A/B batch, alternating variants. seq.py <batch> [rounds]
The caller holds the machine lock. Output: tmp/cap/<variant>_<round>.csv"""
import os
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
CAP = HERE / "cap"
LATE = {"ZONVIE_LATE_DRAW_US": "6000", "ZONVIE_LATE_CUTOFF_US": "6000", "ZONVIE_LATE_WAKE": "0"}
WAIT = {"ZONVIE_SEND_WAIT_US": "2000", "ZONVIE_SEND_WAIT_SETTLE_US": "500"}
DRAIN = {"ZONVIE_DEPTH_DRAIN": "1"}
INJ = {"ZONVIE_INJECT_LATE_US": "8000"}
DCAP = {"ZONVIE_DEPTH_CAP": "1"}

# batch -> list of (variant name, mode, period_ms, secs, env)
BATCHES = {
    "hold": [
        ("hold_base", "hold", 0, 10, {}),
        ("hold_wait", "hold", 0, 10, WAIT),
        ("hold_drain", "hold", 0, 10, DRAIN),
        ("hold_wait_drain", "hold", 0, 10, {**WAIT, **DRAIN}),
    ],
    "hold2": [
        ("hold2_base", "hold", 0, 10, {}),
        ("hold2_cap", "hold", 0, 10, DCAP),
        ("hold2_wait_cap", "hold", 0, 10, {**WAIT, **DCAP}),
    ],
    "hold_more": [
        ("hold_wait0s", "hold", 0, 10, {"ZONVIE_SEND_WAIT_US": "2000"}),
        ("hold_late", "hold", 0, 10, LATE),
    ],
    "hold_long": [
        ("holdlong_base", "hold", 0, 30, {}),
        ("holdlong_drain", "hold", 0, 30, DRAIN),
    ],
    "type": [
        ("type103_base", "type", 103, 12, {}),
        ("type103_late", "type", 103, 12, LATE),
        ("type103_gs2", "type", 103, 12, {"ZONVIE_GUARD_STREAM2": "1"}),
    ],
    "park": [
        ("type137_park", "type", 137, 15, {"ZONVIE_IDLE_FRAMES": "0"}),
        ("type137_run", "type", 137, 15, {"ZONVIE_IDLE_FRAMES": "1000000"}),
    ],
    "inject": [
        ("inj_base", "scroll", 16, 12, INJ),
        ("inj_drain", "scroll", 16, 12, {**INJ, **DRAIN}),
        ("inj_cap", "scroll", 16, 12, {**INJ, **DCAP}),
    ],
    "idle": [
        ("idle", "idle", 0, 20, {}),
    ],
    "w2": [
        ("type103_base", "type", 103, 12, {}),
        ("type103_late", "type", 103, 12, LATE),
        ("type103_gs2", "type", 103, 12, {"ZONVIE_GUARD_STREAM2": "1"}),
        ("type137_park", "type", 137, 12, {"ZONVIE_IDLE_FRAMES": "0"}),
        ("type137_run", "type", 137, 12, {"ZONVIE_IDLE_FRAMES": "1000000"}),
    ],
    "scroll": [
        ("scroll_base", "scroll", 16, 12, {}),
        ("scroll_drain", "scroll", 16, 12, DRAIN),
    ],
}


def main():
    batch = sys.argv[1]
    rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 3
    first = int(sys.argv[3]) if len(sys.argv) > 3 else 1
    CAP.mkdir(exist_ok=True)
    t0 = time.time()
    for i in range(first, first + rounds):
        for name, mode, period, secs, extra in BATCHES[batch]:
            env = dict(os.environ)
            env["ZONVIE_TRACE_CONFIG"] = "Release"
            env.update(extra)
            out = CAP / f"{name}_{i}.csv"
            cmd = [sys.executable, str(HERE / "run_lat.py"), mode, str(period), str(secs), str(out)]
            if mode == "idle":
                cmd += ["--top", str(CAP / f"{name}_{i}_top.txt")]
            r = subprocess.run(
                cmd,
                env=env, capture_output=True, text=True)
            print(f"{name}_{i}: rc={r.returncode} {r.stdout.strip().splitlines()[-1] if r.stdout.strip() else r.stderr.strip()[-200:]}")
    left = subprocess.run(["pgrep", "-fl", "Products/Release/zonvie.app"], capture_output=True, text=True).stdout.strip()
    print(f"batch {batch} done in {time.time() - t0:.0f}s; leftover app: {left or 'none'}")


if __name__ == "__main__":
    main()
