#!/usr/bin/env python3
"""Label each advisor consult in events.log by what set it off.

A consult-done line within WINDOW minutes after a stop-hold, subagent-stop-hold
or plan-gate event in the same session counts as set off by that gate (each
gate event is matched to one consult); every other consult counts as voluntary
(the session's or a worker's own choice). Prints counts per trigger and
verdict, then the gated consults.

consult-done is logged since 1.14.0 (2026-12-10) and carries verdict= since
1.16.0, so older holds have nothing to match and older consults show verdict ?.

Usage: consult_triggers.py [events.log] [--window MINUTES]
Default log: $FABLE_ADVISOR_HOME/events.log (~/.claude/fable-advisor/events.log).
Read-only.
"""
import argparse
import os
import re
from collections import Counter
from datetime import datetime, timedelta

LINE = re.compile(r"(\S+) sid=(\S+) event=(\S+)(.*)")
KV = re.compile(r"(\w+)=(\S+)")


def is_gate(ev):
    return ev in ("stop-hold", "subagent-stop-hold") or ev.startswith("plan-gate")


def main():
    home = os.environ.get("FABLE_ADVISOR_HOME") or os.path.expanduser("~/.claude/fable-advisor")
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("log", nargs="?", default=os.path.join(home, "events.log"))
    ap.add_argument("--window", type=float, default=15, help="minutes (default 15)")
    args = ap.parse_args()
    win = timedelta(minutes=args.window)

    rows = []
    with open(args.log, errors="replace") as f:
        for line in f:
            m = LINE.match(line.strip())
            if not m:
                continue
            try:
                ts = datetime.strptime(m[1], "%Y-%m-%dT%H:%M:%SZ")
            except ValueError:
                continue
            rows.append((ts, m[2], m[3], dict(KV.findall(m[4]))))

    pending, consults = {}, []
    for ts, sid, ev, kv in rows:
        if is_gate(ev):
            pending[sid] = (ts, ev)
        elif ev == "consult-done":
            p = pending.get(sid)
            trig = "voluntary"
            if p and ts - p[0] <= win:
                trig = p[1]
                del pending[sid]
            consults.append((ts, sid, trig, kv.get("verdict", "?")))

    gates = Counter(ev for _, _, ev, _ in rows if is_gate(ev))
    print("gate events:", dict(gates) or "none")
    if not consults:
        print("no consult-done lines")
        return
    print("consults: %d since %s (window %g min)" % (len(consults), consults[0][0], args.window))
    by = Counter((t, v) for _, _, t, v in consults)
    for t in sorted({t for t, _ in by}):
        vs = {v: n for (tt, v), n in sorted(by.items()) if tt == t}
        print("  %-20s %4d  verdicts %s" % (t, sum(vs.values()), vs))
    gated = [c for c in consults if c[2] != "voluntary"]
    if gated:
        print("gated consults:")
        for ts, sid, t, v in gated:
            print("  %s sid=%s %s verdict=%s" % (ts, sid, t, v))


if __name__ == "__main__":
    main()
