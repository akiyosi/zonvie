"""Present queue depth and key-to-glass latency from a FrameTracer trace.

Shared by analyze.py and test_60fps.py. Events are the CSV rows as
(t_ns, tag, seq, a, b); only the main surface (seq 0) is read.
"""
from collections import deque

DRAW_BEGIN = 1
DRAW_END = 2
PRESENTED = 6
COMMIT_FLUSH = 11
INPUT_SEND = 12
FRAME_CONTENT = 15


def displayed_frames(events):
    """(submit_ns, glass_ns) of every frame that reached the glass."""
    return sorted((b, a) for _, tag, seq, a, b in events
                  if tag == PRESENTED and seq == 0 and a > 0)


def queue_depths(events):
    """Per displayed frame, how many frames were waiting for the glass once it
    was submitted, itself included. Each one past the first costs a refresh of
    latency, which neither the frame rate nor the slip count shows."""
    waiting = deque()
    depths = []
    for submit_ns, glass_ns in displayed_frames(events):
        while waiting and waiting[0] <= submit_ns:
            waiting.popleft()
        waiting.append(glass_ns)
        depths.append(len(waiting))
    return depths


def submit_to_glass(events):
    return [glass - submit for submit, glass in displayed_frames(events)]


def key_sends(events):
    """When each key went out to Neovim."""
    return sorted(t for t, tag, seq, _, _ in events
                  if tag == INPUT_SEND and seq == 0)


def send_to_glass(events):
    """Per key send, the time until a frame holding its reply was on the glass.

    The reply is taken to be the first commit after the send, so a reply
    slower than the repeat period is credited to the next key's send and
    reads too short.
    """
    events = sorted(events)
    sends = key_sends(events)
    commits = [t for t, tag, seq, _, _ in events
               if tag == COMMIT_FLUSH and seq == 0]

    # (when the draw took its content, when it reached the glass)
    displayed = displayed_frames(events)
    frames = []
    content_ns = None
    index = 0
    for t, tag, seq, _, _ in events:
        if seq != 0:
            continue
        if tag == DRAW_BEGIN:
            content_ns = None
        elif tag == FRAME_CONTENT:
            content_ns = t
        elif tag == DRAW_END and content_ns is not None:
            while index < len(displayed) and displayed[index][0] < content_ns:
                index += 1
            if index < len(displayed) and displayed[index][0] <= t:
                frames.append((content_ns, displayed[index][1]))

    latencies = []
    c = f = 0
    for send_ns in sends:
        while c < len(commits) and commits[c] < send_ns:
            c += 1
        if c == len(commits):
            break
        while f < len(frames) and frames[f][0] < commits[c]:
            f += 1
        if f == len(frames):
            break
        latencies.append(frames[f][1] - send_ns)
    return latencies
