#!/usr/bin/env python3
"""Typing-latency / idle capture driver (macos-4 investigation).

Like test/perf/run_trace.py, but the producer is selectable:

  type <period_ms>   insert-mode typing: one character per period
  move <period_ms>   normal-mode cursor move (l/h alternating, no scroll)
  scroll <period_ms> 'j' per period (same as run_trace buffer)
  idle               no producer at all; optionally sample CPU with `top`

Usage: run_lat.py <mode> <period_ms> <seconds> <out.csv> [--top out.txt]
Environment: ZONVIE_TRACE_CONFIG (Debug|Release), plus anything the app reads.
"""
import os
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
WORK = REPO / "tmp" / "scrollperf"
SOCK = WORK / "nvim-lat.sock"
CFGHOME = WORK / "xdg"


def nvim_bin():
    return os.environ.get("ZONVIE_NVIM") or shutil.which("nvim") or "nvim"


def app_bin():
    config = os.environ.get("ZONVIE_TRACE_CONFIG", "Debug")
    return str(REPO / "macos" / ".derived" / "Build" / "Products" / config
               / "zonvie.app" / "Contents" / "MacOS" / "zonvie")


def remote_expr(expr):
    return subprocess.run(
        [nvim_bin(), "--server", str(SOCK), "--remote-expr", expr],
        capture_output=True, text=True, timeout=20)


def main():
    mode = sys.argv[1]
    period = int(sys.argv[2])
    secs = float(sys.argv[3])
    out = sys.argv[4]
    top_out = None
    if "--top" in sys.argv:
        top_out = sys.argv[sys.argv.index("--top") + 1]

    app = app_bin()
    if not os.path.exists(app):
        sys.exit(f"app binary not found: {app}")
    WORK.mkdir(parents=True, exist_ok=True)
    CFGHOME.mkdir(parents=True, exist_ok=True)
    for p in (SOCK, Path(out)):
        if p.exists():
            p.unlink()

    target = REPO / "src" / "core" / "flush.zig"
    nvim_proc = subprocess.Popen(
        [nvim_bin(), "--headless", "--listen", str(SOCK), "-u", "NONE",
         "--cmd", "syntax on", "--cmd", "set termguicolors number", str(target)],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(100):
        if SOCK.exists():
            break
        time.sleep(0.1)
    else:
        nvim_proc.kill()
        sys.exit("nvim socket never appeared")

    env = dict(os.environ)
    env.update({"ZONVIE_TRACE": "1", "ZONVIE_TRACE_PATH": out,
                "XDG_CONFIG_HOME": str(CFGHOME)})
    if mode == "hold":
        # The app's own repeat synthesizer, armed in-process (no key events).
        env.update({"ZONVIE_SYNTH_HOLD": "j", "ZONVIE_SYNTH_HOLD_AT_S": "6"})
        if period > 0:
            env["ZONVIE_SYNTH_HOLD_MS"] = str(period)
    app_proc = subprocess.Popen([app, f"--connect-nvim={SOCK}"], env=env)
    time.sleep(5)
    if mode == "hold":
        time.sleep(1.5)

    lua = None
    if mode == "type":
        remote_expr("execute('normal! 20Go')")
        remote_expr("execute('startinsert')")
        lua = (f"vim.fn.timer_start({period}, function() "
               "vim.api.nvim_feedkeys('a', 'n', false) end, {['repeat'] = -1})")
    elif mode == "move":
        lua = (f"vim.fn.timer_start({period}, function() "
               "vim.g.zl = (vim.g.zl or 0) + 1; "
               "vim.api.nvim_feedkeys(vim.g.zl % 2 == 0 and 'l' or 'h', 'n', false) end, "
               "{['repeat'] = -1})")
        remote_expr("execute('normal! 20G10l')")
    elif mode == "scroll":
        lua = (f"vim.fn.timer_start({period}, function() "
               "vim.api.nvim_feedkeys('j', 'n', false) end, {['repeat'] = -1})")
    if lua:
        r = remote_expr(f'luaeval("{lua}")')
        if r.returncode != 0:
            print("failed to start producer:", r.stderr, file=sys.stderr)

    top_proc = None
    if top_out:
        time.sleep(2)
        n = max(2, int(secs))
        top_proc = subprocess.Popen(
            ["top", "-l", str(n + 1), "-s", "1", "-pid", str(app_proc.pid),
             "-stats", "pid,cpu,idlew,power,threads,csw"],
            stdout=open(top_out, "w"), stderr=subprocess.DEVNULL)
    time.sleep(secs)
    if top_proc:
        try:
            top_proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            top_proc.kill()

    app_proc.send_signal(signal.SIGUSR1)
    time.sleep(2)
    for proc in (app_proc, nvim_proc):
        proc.terminate()
    for proc in (app_proc, nvim_proc):
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
    if os.path.exists(out):
        with open(out) as f:
            n = sum(1 for _ in f)
        print(f"trace written: {out} ({n} lines)")
    else:
        sys.exit("NO TRACE PRODUCED")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
