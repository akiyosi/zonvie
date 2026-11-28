#!/usr/bin/env python3
"""Presentation depth over a capture: how many vsync boundaries pass between
the vsync preceding a draw and the vsync its frame reaches the glass on.
Reports run-lengths of that depth, and where in the vsync interval the GPU
finished for frames of each depth (to locate the compositor's latch deadline).
d2g.py trace.csv..."""
import csv
import sys

VS = 16_666_667


def pct(v, p):
    s = sorted(v)
    return s[min(len(s) - 1, int(len(s) * p / 100))] if s else 0


def main(path):
    rows = []
    with open(path) as f:
        for r in csv.DictReader(f):
            rows.append((int(r["t_ns"]), int(r["tag"]), int(r["seq"]), int(r["a"]), int(r["b"])))
    rows.sort()
    frames = []
    cur = None
    for t, tag, seq, a, b in rows:
        if seq != 0:
            continue
        if tag == 1:
            cur = {"begin": t, "present": None, "gpu_end": None, "gpu_ns": 0}
            frames.append(cur)
        elif cur and tag == 5:
            cur["present"] = t
            last_presented = cur
        elif tag == 7 and frames:
            # gpuComplete: belongs to the latest presenting frame (1 in flight).
            for f in reversed(frames):
                if f["present"] and f["present"] <= t:
                    if f["gpu_end"] is None:
                        f["gpu_end"] = t
                        f["gpu_ns"] = b - a if b > a else 0
                    break
    pres = sorted((b, a) for t, tag, seq, a, b in rows if tag == 6 and seq == 0)
    pf = [f for f in frames if f["present"]]
    j = 0
    for f in pf:
        while j + 1 < len(pres) and pres[j + 1][0] <= f["present"]:
            j += 1
        f["glass"] = pres[j][1] if j < len(pres) and 0 <= f["present"] - pres[j][0] < 2_000_000 else 0
    shown = [f for f in pf if f["glass"]]
    if len(shown) < 5:
        print(f"{path}: too few on-glass frames")
        return
    g0 = shown[0]["glass"]
    t0 = pf[0]["begin"]
    runs = []
    by = {}
    for f in pf:
        if not f["glass"]:
            depth = -1
        else:
            depth = round((f["glass"] - (f["begin"] - (f["begin"] - g0) % VS)) / VS)
            by.setdefault(depth, []).append(f)
        f["depth"] = depth
        if not runs or runs[-1][0] != depth:
            runs.append([depth, 1, (f["begin"] - t0) / 1e9, f])
        else:
            runs[-1][1] += 1
    name = path.split("/")[-1]
    tot = {k: len(v) for k, v in sorted(by.items())}
    nd = sum(1 for r in rows if r[1] == 30)
    ni = sum(1 for r in rows if r[1] == 31)
    lat = [f["glass"] - f["begin"] for f in shown]
    print(f"=== {name}: depth totals {tot}, runs={len(runs)}, drains={nd}, injected={ni}, "
          f"drawBegin->glass mean={sum(lat)/len(lat)/1e6:.1f}ms p50={pct(lat,50)/1e6:.1f} p95={pct(lat,95)/1e6:.1f}")
    if "--brief" in sys.argv:
        return
    for depth, n, at, f in runs[:12]:
        ge = ((f["gpu_end"] - g0) % VS) / 1e6 if f["gpu_end"] else -1
        print(f"    t={at:7.3f}s depth={depth} frames={n}  first frame: begin phase="
              f"{((f['begin'] - g0) % VS) / 1e6:.2f}ms gpu={f['gpu_ns'] / 1e6:.2f}ms gpuEnd-begin="
              f"{(f['gpu_end'] - f['begin']) / 1e6 if f['gpu_end'] else -1:.2f}ms")
    for depth, fs in sorted(by.items()):
        e = [f["gpu_end"] - f["begin"] for f in fs if f["gpu_end"]]
        g = [f["gpu_ns"] for f in fs if f["gpu_ns"]]
        bp = [(f["begin"] - g0) % VS for f in fs]
        # gpu end measured from the vsync preceding the draw
        ep = [(f["begin"] - g0) % VS + (f["gpu_end"] - f["begin"]) for f in fs if f["gpu_end"]]
        print(f"    depth {depth}: n={len(fs)} begin phase p50={pct(bp,50)/1e6:.2f} max={max(bp)/1e6:.2f} | "
              f"gpu time p50={pct(g,50)/1e6:.2f} p95={pct(g,95)/1e6:.2f} max={max(g)/1e6 if g else 0:.2f} | "
              f"gpuEnd after preceding vsync p50={pct(ep,50)/1e6:.2f} p95={pct(ep,95)/1e6:.2f} max={max(ep)/1e6 if ep else 0:.2f}ms")


for p in sys.argv[1:]:
    if not p.startswith("--"):
        main(p)
