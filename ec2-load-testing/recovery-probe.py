#!/usr/bin/env python3
"""Watches every app node's /healthz during a failure test and logs changes.

Run on the load generator next to k6, with the same TARGETS (only the part
before '|' is used), then kill a node or pod (see COMPARISON.md):

    ./recovery-probe.py --targets '10.0.1.10|3.106.145.118,10.0.1.11|3.106.x.x' \\
        --log results/ec2-f1-owner-r1.probe.log

Every --interval (250 ms) it GETs http://<target>/healthz?count=1 on each node
and prints a line only when something changes: the node going down or coming
back, the cluster size it sees, which node holds Counter.Store, or the count
going back to 0 after a takeover. Press Ctrl+C to stop; it then prints, per
node, how long it was down and how long its view of the cluster was degraded:

  down        node didn't answer /healthz (process dead, restarting, pod gone)
  partial     node answered but saw fewer nodes than the most it ever saw
  no_store    node answered but no Counter.Store was registered (takeover gap)

Each line carries a UTC timestamp in ms so it can be lined up with k6's
"session dropped at" warnings and with the moment you killed something.
"""

import argparse
import datetime
import json
import signal
import sys
import threading
import time
import urllib.request

lock = threading.Lock()
log_file = None


def now_iso():
    return datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="milliseconds")


def emit(line):
    line = f"{now_iso()} {line}"
    with lock:
        print(line, flush=True)
        if log_file:
            log_file.write(line + "\n")
            log_file.flush()


class Watcher(threading.Thread):
    def __init__(self, target, interval, timeout):
        super().__init__(daemon=True)
        self.target, self.interval, self.timeout = target, interval, timeout
        self.url = f"http://{target}/healthz?count=1"
        self.last = None  # last observed state tuple
        self.last_up_count = None  # count at the last successful poll, across outages
        self.max_nodes = 0
        # Accumulated time (s) in each degraded condition, and the longest stretch.
        self.totals = {"down": 0.0, "partial": 0.0, "no_store": 0.0}
        self.longest = {"down": 0.0, "partial": 0.0, "no_store": 0.0}
        self.since = {}  # condition -> monotonic start of current stretch
        self.events = 0

    def poll(self):
        try:
            with urllib.request.urlopen(self.url, timeout=self.timeout) as resp:
                body = json.load(resp)
            return ("up", len(body["nodes"]), body.get("store_node"), body.get("count"))
        except Exception as e:  # noqa: BLE001 - any failure means "down"
            return ("down", 0, None, type(e).__name__)

    def track(self, condition, active, t):
        if active and condition not in self.since:
            self.since[condition] = t
        elif not active and condition in self.since:
            stretch = t - self.since.pop(condition)
            self.totals[condition] += stretch
            self.longest[condition] = max(self.longest[condition], stretch)

    def finish(self):
        t = time.monotonic()
        for condition in list(self.since):
            self.track(condition, False, t)

    def run(self):
        while True:
            started = time.monotonic()
            state, nodes, store, count = self.poll()
            t = time.monotonic()
            with lock:
                if state == "up":
                    self.max_nodes = max(self.max_nodes, nodes)
                self.track("down", state == "down", t)
                self.track("partial", state == "up" and nodes < self.max_nodes, t)
                self.track("no_store", state == "up" and store is None, t)

            previous = self.last
            # Log on any change except the count moving (k6 clicks change it constantly);
            # a drop to 0 is logged because that's what a Store takeover looks like.
            key = (state, nodes, store)
            # Compared with the last count seen while up, so a reset is caught even
            # when the node was down in between (restart, takeover).
            reset = state == "up" and count == 0 and self.last_up_count not in (None, 0)
            if state == "up" and isinstance(count, int):
                self.last_up_count = count
            if previous is None or key != previous[:3] or reset:
                self.events += 1
                if state == "down":
                    emit(f"{self.target:<21} DOWN   ({count})")
                else:
                    note = "  count reset to 0" if reset else ""
                    emit(f"{self.target:<21} UP     nodes={nodes} store={store} count={count}{note}")
            self.last = (state, nodes, store, count)
            time.sleep(max(0.0, self.interval - (time.monotonic() - started)))


def parse_targets(raw):
    targets = []
    for pair in raw.split(","):
        pair = pair.strip()
        if pair:
            targets.append(pair.split("|")[0].strip())
    if not targets:
        sys.exit("No targets: pass --targets like k6's TARGETS")
    return targets


def main():
    global log_file
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--targets", required=True, help="same format as k6 TARGETS: 'ip|origin,ip|origin'")
    parser.add_argument("--interval", type=float, default=0.25, help="seconds between polls per node (default 0.25)")
    parser.add_argument("--timeout", type=float, default=1.0, help="HTTP timeout in seconds (default 1)")
    parser.add_argument("--log", help="also append every line to this file")
    args = parser.parse_args()

    if args.log:
        log_file = open(args.log, "a")

    watchers = [Watcher(t, args.interval, args.timeout) for t in parse_targets(args.targets)]
    emit(f"probing {', '.join(w.target for w in watchers)} every {args.interval * 1000:.0f} ms (Ctrl+C to stop)")
    for w in watchers:
        w.start()

    stop = threading.Event()
    signal.signal(signal.SIGINT, lambda *_: stop.set())
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    stop.wait()

    with lock:
        for w in watchers:
            w.finish()
    emit("summary (seconds): total / longest stretch")
    emit(f"{'node':<21} {'down':>15} {'partial':>15} {'no_store':>15}  max_nodes")
    for w in watchers:
        cols = [f"{w.totals[c]:7.2f} /{w.longest[c]:6.2f}" for c in ("down", "partial", "no_store")]
        emit(f"{w.target:<21} {cols[0]:>15} {cols[1]:>15} {cols[2]:>15}  {w.max_nodes}")


if __name__ == "__main__":
    main()
