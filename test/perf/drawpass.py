#!/usr/bin/env python3
"""Per-frame draw-path summary of a frame trace: main-thread phases inside
draw(in:), GPU time per render pass, draw-call and vertex counts.

Usage: test/perf/drawpass.py <trace.csv> [more.csv ...]
Per-pass GPU rows need the capture to have run with ZONVIE_EXP_GPUPASS=1.
"""
import csv
import sys
from collections import defaultdict

VSYNC_NS = 16_666_667


def pct(vals, p):
    if not vals:
        return 0
    s = sorted(vals)
    return s[min(len(s) - 1, int(len(s) * p / 100))]


def line(name, vals, unit=1000.0, suffix="us"):
    if not vals:
        print(f"  {name:28s} (none)")
        return
    print(f"  {name:28s} n={len(vals):5d} p50={pct(vals,50)/unit:9.1f} "
          f"p95={pct(vals,95)/unit:9.1f} max={max(vals)/unit:9.1f} {suffix}")


def load(path):
    rows = []
    with open(path) as f:
        for r in csv.DictReader(f):
            rows.append((int(r["t_ns"]), int(r["tag"]), int(r["seq"]),
                         int(r["a"]), int(r["b"])))
    draws = [t for t, tag, _, _, _ in rows if tag == 1]
    if len(draws) > 10:
        best = (0, 0, 0)
        run_start = draws[0]
        for i in range(1, len(draws)):
            if draws[i] - draws[i - 1] > 100_000_000:
                if draws[i - 1] - run_start > best[0]:
                    best = (draws[i - 1] - run_start, run_start, draws[i - 1])
                run_start = draws[i]
        if draws[-1] - run_start > best[0]:
            best = (draws[-1] - run_start, run_start, draws[-1])
        # Drop the first second of the window: warm-up and the first full frames.
        lo, hi = best[1] + 1_000_000_000, best[2]
        rows = [r for r in rows if lo <= r[0] <= hi]
    return rows


def main(path):
    rows = load(path)
    if not rows:
        print(f"=== {path}: empty")
        return
    span = (rows[-1][0] - rows[0][0]) / 1e9
    print(f"=== {path}  window={span:.2f}s")

    presented = sorted(a for _, tag, _, a, _ in rows if tag == 6 and a > 0)
    never = sum(1 for _, tag, _, a, _ in rows if tag == 6 and a == 0)
    iv = [presented[i + 1] - presented[i] for i in range(len(presented) - 1)]
    slips = sum(1 for d in iv if d > VSYNC_NS * 1.5)
    fps = len(iv) / ((presented[-1] - presented[0]) / 1e9) if len(presented) > 1 else 0
    print(f"  presented={len(presented)} never={never} fps={fps:.2f} slips={slips}")
    lat = [a - b for _, tag, _, a, b in rows if tag == 6 and a > b > 0]
    line("submit -> on glass", lat)

    seg = defaultdict(list)
    cur = None
    for t, tag, seq, a, b in rows:
        if tag == 1:
            cur = {"begin": t}
        elif cur is None:
            continue
        elif tag == 28:
            cur[f"p{seq}"] = t
        elif tag == 3:
            cur["acq0"] = t
        elif tag == 4:
            cur["acq1"] = t
        elif tag == 2:
            if "p3" in cur and "p1" in cur:
                acq = cur.get("acq1", 0) - cur.get("acq0", 0)
                seg["draw total (presenting)"].append(t - cur["begin"])
                seg["  snapshot+decide"].append(cur["p1"] - cur["begin"])
                seg["  encode (all passes)"].append(cur["p3"] - cur["p1"] - acq)
                if "p2" in cur and cur.get("acq0", 0) >= cur["p2"]:
                    seg["    back-buffer pass"].append(cur["p2"] - cur["p1"])
                    seg["    copy+cursor passes"].append(cur["p3"] - cur["acq1"])
                seg["  nextDrawable"].append(acq)
                seg["  present+commit"].append(t - cur["p3"])
            else:
                seg["draw total (not presenting)"].append(t - cur["begin"])
            cur = None
    print(" main thread:")
    for k in ("draw total (presenting)", "  snapshot+decide", "  encode (all passes)",
              "    back-buffer pass", "    copy+cursor passes", "  nextDrawable",
              "  present+commit", "draw total (not presenting)"):
        if k in seg:
            line(k, seg[k])

    print(" GPU:")
    gpu = [b - a for _, tag, _, a, b in rows if tag == 7 and b > a]
    line("command buffer exec", gpu)
    names = {1: "main", 2: "copy", 3: "cursor"}
    for pid in (1, 2, 3):
        frag = [a for _, tag, seq, a, _ in rows if tag == 26 and seq == pid]
        if frag:
            line(f"pass {names[pid]} fragment", frag)
        full = [b for _, tag, seq, _, b in rows if tag == 26 and seq == pid and b > 0]
        if full:
            line(f"pass {names[pid]} vtx..frag", full)
        inv = [a for _, tag, seq, a, _ in rows if tag == 26 and seq == 10 + pid]
        if inv:
            line(f"pass {names[pid]} frag invocations", inv, unit=1e6, suffix="Mpx")

    print(" content:")
    line("draw calls / frame", [a for _, tag, _, a, _ in rows if tag == 27], unit=1, suffix="")
    line("vertices / frame", [b for _, tag, _, _, b in rows if tag == 27], unit=1, suffix="")
    line("dirty rows / frame", [a for _, tag, _, a, _ in rows if tag == 15], unit=1, suffix="")
    ext = [(a, b) for _, tag, _, a, b in rows if tag == 29]
    if ext:
        direct = sum(1 for a, _ in ext if a == 2**64 - 1)
        full = sum(1 for a, _ in ext if a == 0)
        part = [a for a, _ in ext if 0 < a < 2**63]
        print(f"  copy extent: full={full} direct(no copy)={direct} scissored={len(part)}"
              + (f" p50={pct(part,50)}px of {ext[0][1]}px" if part else ""))
    print()


if __name__ == "__main__":
    for p in sys.argv[1:]:
        main(p)
