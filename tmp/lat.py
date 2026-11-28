#!/usr/bin/env python3
"""Commit -> glass latency and frame-budget breakdown from a FrameTracer CSV.

For every commitFlush, find the first draw whose committed-frame snapshot
(frameContent event) happened after it and that went on to present; latency is
that frame's presentedTime minus the commit time. Also reports where inside
the vsync interval commits and draws land (phase relative to the on-glass
vsync grid reconstructed from presentedTime).

Usage: lat.py trace.csv [--all]   (--all: do not trim to the longest draw run)
"""
import csv
import sys

VS = 16_666_667


def pct(v, p):
    if not v:
        return 0
    s = sorted(v)
    return s[min(len(s) - 1, int(len(s) * p / 100))]


def stat(name, v, unit=1e6, u="ms"):
    if not v:
        print(f"  {name:34s} (none)")
        return
    print(f"  {name:34s} n={len(v):5d} p50={pct(v,50)/unit:7.2f}{u} "
          f"p95={pct(v,95)/unit:7.2f}{u} max={max(v)/unit:7.2f}{u} "
          f"mean={sum(v)/len(v)/unit:7.2f}{u}")


def main(path, trim=True):
    rows = []
    with open(path) as f:
        for r in csv.DictReader(f):
            rows.append((int(r["t_ns"]), int(r["tag"]), int(r["seq"]),
                         int(r["a"]), int(r["b"])))
    rows.sort(key=lambda r: r[0])
    if LAST_S:
        # Keep the last LAST_S seconds before the final event, less a 1s tail.
        end = rows[-1][0] - 1_000_000_000
        rows = [r for r in rows if end - int(LAST_S * 1e9) <= r[0] <= end]
        trim = False
    draws = [r[0] for r in rows if r[1] == 1]
    if trim and len(draws) > 10:
        best = (0, 0, 0)
        rs = draws[0]
        for i in range(1, len(draws)):
            if draws[i] - draws[i - 1] > 100_000_000:
                if draws[i - 1] - rs > best[0]:
                    best = (draws[i - 1] - rs, rs, draws[i - 1])
                rs = draws[i]
        if draws[-1] - rs > best[0]:
            best = (draws[-1] - rs, rs, draws[-1])
        lo, hi = best[1], best[2]
        # keep presented callbacks that land shortly after the window
        rows = [r for r in rows if lo <= r[0] <= hi + 100_000_000]
    print(f"=== {path}  span={(rows[-1][0]-rows[0][0])/1e9:.2f}s")

    # Build per-draw records (main surface, seq 0).
    frames = []  # dict(begin, content, present, submit, presented, end)
    cur = None
    by_submit = {}
    for t, tag, seq, a, b in rows:
        if seq != 0 and tag not in (6,):
            continue
        if tag == 1:
            cur = {"begin": t, "content": None, "present": None,
                   "presented": None, "end": None, "skip": None, "guard": None}
            frames.append(cur)
        elif cur is None:
            continue
        elif tag == 15:
            cur["content"] = t
        elif tag == 16:
            cur["skip"] = a
        elif tag == 17:
            cur["guard"] = (a, b)
        elif tag == 5:
            cur["present"] = t
        elif tag == 2:
            cur["end"] = t
    # presented events: b = submit-side timestamp taken just before presentCall
    pres = [(b, a) for t, tag, seq, a, b in rows if tag == 6 and seq == 0]
    pres.sort()
    pf = [f for f in frames if f["present"] is not None]
    j = 0
    for f in pf:
        # match the presented event whose submitNs is the closest <= present
        while j + 1 < len(pres) and pres[j + 1][0] <= f["present"]:
            j += 1
        if j < len(pres) and pres[j][0] <= f["present"] and f["present"] - pres[j][0] < 2_000_000:
            f["presented"] = pres[j][1]
    shown = [f for f in pf if f["presented"]]
    print(f"draw calls={len(frames)} presented-call={len(pf)} on-glass={len(shown)}")

    commits = [t for t, tag, seq, a, b in rows if tag == 11]
    lat, wait_draw, draw_to_glass = [], [], []
    k = 0
    superseded = 0
    for i, c in enumerate(commits):
        while k < len(shown) and (shown[k]["content"] or shown[k]["begin"]) < c:
            k += 1
        if k >= len(shown):
            break
        f = shown[k]
        snap = f["content"] or f["begin"]
        if i + 1 < len(commits) and commits[i + 1] <= snap:
            superseded += 1  # a later commit reached the same frame
        lat.append(f["presented"] - c)
        wait_draw.append(snap - c)
        draw_to_glass.append(f["presented"] - f["begin"])
    print(f"commits={len(commits)} (coalesced into a later commit's frame: {superseded})")
    stat("commit -> glass", lat)
    BRIEF.append(f"c2g n={len(lat)} p50={pct(lat,50)/1e6:.1f} mean={(sum(lat)/max(1,len(lat)))/1e6:.1f} p95={pct(lat,95)/1e6:.1f}")
    stat("  commit -> draw snapshot", wait_draw)
    stat("  drawBegin -> glass", draw_to_glass)
    stat("draw(in:) main-thread time", [f["end"] - f["begin"] for f in frames if f["end"]], 1e3, "us")
    stat("  presenting draws only", [f["end"] - f["begin"] for f in pf if f["end"]], 1e3, "us")
    stat("  skipped draws only", [f["end"] - f["begin"] for f in frames if f["end"] and f["present"] is None], 1e3, "us")

    # Phase inside the vsync interval, relative to the on-glass grid.
    if len(shown) > 5:
        base = shown[0]["presented"]
        def ph(t):
            return ((t - base) % VS)
        stat("phase of drawBegin after vsync", [ph(f["begin"]) for f in frames])
        stat("phase of commit after vsync", [ph(c) for c in commits])
        stat("phase of inputSend after vsync", [ph(t) for t, tag, seq, a, b in rows if tag == 12 and seq == 0])
        stat("phase of presentCall after vsync", [ph(f["present"]) for f in pf])
        d2g = [f["presented"] - f["begin"] for f in shown]
        stat("drawBegin -> glass (per frame)", d2g)
        bk = {}
        for f in shown:
            bk.setdefault(int(ph(f["begin"]) // 2_000_000), []).append(f["presented"] - f["begin"])
        print("  drawBegin->glass by begin phase (2ms buckets): " + " ".join(
            f"[{k*2}-{k*2+2}ms n={len(v)} p50={pct(v,50)/1e6:.1f}]" for k, v in sorted(bk.items())))
        print(f"  frames by vsyncs-to-glass: "
              f"<1:{sum(1 for x in d2g if x < VS)} "
              f"1-2:{sum(1 for x in d2g if VS <= x < 2*VS)} "
              f">=2:{sum(1 for x in d2g if x >= 2*VS)}")
    # inputSend -> commit (only when the app's own repeat synthesis ran)
    ins = [t for t, tag, seq, a, b in rows if tag == 12 and seq == 0]
    if ins:
        d = []
        q = 0
        for s in ins:
            while q < len(commits) and commits[q] < s:
                q += 1
            if q < len(commits):
                d.append(commits[q] - s)
        stat("inputSend -> next commit", d)
    # flush duration
    fb = None
    fd = []
    for t, tag, seq, a, b in rows:
        if tag == 24:
            fb = t
        elif tag == 25 and fb is not None:
            fd.append(t - fb)
            fb = None
    stat("core flush bracket", fd, 1e3, "us")
    hop = [a for t, tag, seq, a, b in rows if tag == 28]
    stat("commit -> main-queue hop", hop, 1e3, "us")
    sw = [(a, b) for t, tag, seq, a, b in rows if tag == 29]
    if sw:
        print(f"  send wait: n={len(sw)} landed={sum(1 for a, _ in sw if a == 1)}")
        stat("  send wait duration", [b for _, b in sw], 1e3, "us")
    ld = {}
    for t, tag, seq, a, b in rows:
        if tag == 27:
            ld[a] = ld.get(a, 0) + 1
    nd = sum(1 for r in rows if r[1] == 26)
    if ld or nd:
        print(f"  late draw: deferred ticks={nd} late draws by reason={ld}")
        stat("  late draw delay after tick", [b for t, tag, seq, a, b in rows if tag == 27 and b], 1e6, "ms")
    if ins and shown:
        # inputSend -> glass: the first on-glass frame whose snapshot follows
        # the first commit after the send.
        e2e = []
        q = 0
        k2 = 0
        for s in ins:
            while q < len(commits) and commits[q] < s:
                q += 1
            if q >= len(commits):
                break
            c = commits[q]
            while k2 < len(shown) and (shown[k2]["content"] or shown[k2]["begin"]) < c:
                k2 += 1
            if k2 >= len(shown):
                break
            e2e.append(shown[k2]["presented"] - s)
        stat("inputSend -> glass", e2e)
        BRIEF.append(f"s2g n={len(e2e)} p50={pct(e2e,50)/1e6:.1f} mean={(sum(e2e)/max(1,len(e2e)))/1e6:.1f} p95={pct(e2e,95)/1e6:.1f}")
    skips = {}
    for f in frames:
        if f["skip"] is not None:
            skips[f["skip"]] = skips.get(f["skip"], 0) + 1
    print(f"  skipped draws by reason: {skips}")
    g = [f["guard"] for f in frames if f["guard"]]
    if g:
        print(f"  guard band: waited={len(g)} rescued={sum(1 for a,_ in g if a==1)} "
              f"total_wait={sum(b for _,b in g)/1e6:.1f}ms")
    iv = sorted(f["presented"] for f in shown)
    d = [iv[i + 1] - iv[i] for i in range(len(iv) - 1)]
    if d:
        slips = sum(1 for x in d if x > 1.5 * VS)
        span = (iv[-1] - iv[0]) / 1e9
        print(f"  on-glass fps={len(d)/span:.2f} slips={slips} ({slips/span:.3f}/s)")
        dm = [f["end"] - f["begin"] for f in pf if f["end"]]
        BRIEF.append(f"fps={len(d)/span:.2f} slips={slips} drawMain p50={pct(dm,50)/1e3:.0f}us p95={pct(dm,95)/1e3:.0f}us skips={sum(skips.values())}")
    print("BRIEF " + path.split("/")[-1] + " | " + " | ".join(BRIEF))
    del BRIEF[:]


LAST_S = 0.0
BRIEF = []

if __name__ == "__main__":
    for a in sys.argv[1:]:
        if a.startswith("--last="):
            LAST_S = float(a.split("=")[1])
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    import contextlib
    import io
    for p in args:
        if "--brief" in sys.argv:
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                main(p, trim="--all" not in sys.argv)
            keep = ("BRIEF", "  guard band", "  send wait", "  late draw", "    commit -> draw",
                    "    drawBegin -> glass", "  commit -> main-queue")
            print("\n".join(l for l in buf.getvalue().splitlines() if l.startswith(keep)))
        else:
            main(p, trim="--all" not in sys.argv)
            print()
