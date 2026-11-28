#!/usr/bin/env python3
"""Print a raw event timeline: tl.py trace.csv <skip_events_from_end> <count>"""
import csv
import sys

TAG = {1: "drawBegin", 2: "drawEnd", 3: "acqBegin", 4: "acqEnd", 5: "presentCall",
       6: "presented", 7: "gpuComplete", 8: "skipSem", 11: "commitFlush", 12: "inputSend",
       13: "encodeEnd", 14: "gpuSubmit", 15: "frameContent", 16: "skipNoChange",
       17: "guardBand", 18: "scrollAdvance", 19: "smoothOffset", 24: "coreFlushBegin",
       25: "coreFlushEnd", 26: "lateDefer", 27: "lateDraw", 28: "mainHop", 29: "sendWait"}
rows = []
with open(sys.argv[1]) as f:
    for r in csv.DictReader(f):
        rows.append((int(r["t_ns"]), int(r["tag"]), int(r["seq"]), int(r["a"]), int(r["b"])))
rows.sort()
n = int(sys.argv[3])
if sys.argv[2].startswith("first="):
    tagw = int(sys.argv[2][6:])
    at = next(r[0] for r in rows if r[1] == tagw) - 40_000_000
    sel = [r for r in rows if r[0] >= at and r[1] not in (19, 21, 18, 13, 24, 25, 28, 3, 4, 14, 15)][:n]
elif sys.argv[2].startswith("at="):
    # at=<abs_ns>: start 40ms before that instant, drop per-frame noise tags.
    at = int(sys.argv[2][3:]) - 40_000_000
    sel = [r for r in rows if r[0] >= at and r[1] not in (19, 21, 18, 13, 24, 25, 28)][:n]
else:
    skip = int(sys.argv[2])
    sel = rows[len(rows) - skip: len(rows) - skip + n]
t0 = sel[0][0]
for t, tag, seq, a, b in sel:
    print(f"{(t - t0) / 1e6:9.3f}ms  {str(TAG.get(tag, tag)):14s} seq={seq} a={a} b={b}")
