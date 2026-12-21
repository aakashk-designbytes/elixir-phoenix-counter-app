#!/usr/bin/env python3
"""Records what a node spends its CPU and memory on, as CSV, while a test runs.

Runs on EC2 app nodes and on k3s nodes alike (stdlib only, reads /proc), so
both platforms are measured the same way. Run on every app node, from ~/counter:

    ./ec2-load-testing/server/node-stats.py -o ~/stats-ec2-step-r1.csv
    ./ec2-load-testing/server/node-stats.py --interval 2      # CSV to stdout

Stop with Ctrl+C. Copy the CSVs back with scp for the comparison.

Each row covers the last interval:
  cpu_*_pct     whole-node CPU split (100 = all cores busy), from /proc/stat
  mem_used_mb   total minus available RAM; mem_avail_mb is what's left
  <group>_cpu   CPU of that process group, in % of ONE core (200 = 2 cores)
  <group>_mb    resident memory (RSS) of that process group
  conns_80      established connections to :80 (one per connected user)
  net_rx_kbps / net_tx_kbps  traffic on the node's network interfaces
                (includes Erlang distribution between nodes, and on k3s the
                flannel VXLAN overhead)

Process groups:
  beam        the Erlang VM (beam.smp, epmd, erl_child_setup, inet_gethost)
  nginx       nginx master and workers (EC2 nginx, or ingress-nginx's nginx)
  k3s         k3s server/agent (API server, kubelet, kube-proxy, flannel, ...)
  containerd  containerd and its shims
  k8s_addons  pods that are not the app: ingress-nginx controller, CoreDNS,
              metrics-server, local-path-provisioner, pause containers
  other       everything else (systemd, sshd, this script, ...)
"""

import argparse
import csv
import datetime
import os
import signal
import socket
import sys
import time

CLK_TCK = os.sysconf("SC_CLK_TCK")
PAGE_MB = os.sysconf("SC_PAGE_SIZE") / 1_048_576

GROUPS = ["beam", "nginx", "k3s", "containerd", "k8s_addons", "other"]

# /proc/<pid>/comm is cut to 15 characters.
EXACT = {
    "beam.smp": "beam",
    "epmd": "beam",
    "erl_child_setup": "beam",
    "inet_gethost": "beam",
    "nginx": "nginx",
    "containerd": "containerd",
    "coredns": "k8s_addons",
    "metrics-server": "k8s_addons",
    "local-path-prov": "k8s_addons",
    "nginx-ingress-c": "k8s_addons",
    "pause": "k8s_addons",
    "dumb-init": "k8s_addons",
}
PREFIX = [("k3s", "k3s"), ("containerd-shim", "containerd"), ("runc", "containerd")]


def group_of(comm):
    if comm in EXACT:
        return EXACT[comm]
    for prefix, group in PREFIX:
        if comm.startswith(prefix):
            return group
    return "other"


def read_processes():
    """{pid: (group, cpu ticks, rss pages)} for every running process."""
    procs = {}
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        try:
            with open(f"/proc/{entry}/stat") as f:
                stat = f.read()
        except OSError:
            continue  # exited meanwhile
        # comm is in parentheses and may contain spaces.
        lpar, rpar = stat.index("("), stat.rindex(")")
        comm = stat[lpar + 1 : rpar]
        fields = stat[rpar + 2 :].split()
        # fields[11], [12] = utime, stime; fields[21] = rss (pages)
        ticks = int(fields[11]) + int(fields[12])
        rss = int(fields[21])
        procs[int(entry)] = (group_of(comm), ticks, rss)
    return procs


def read_cpu():
    with open("/proc/stat") as f:
        parts = f.readline().split()
    # user nice system idle iowait irq softirq steal
    return [int(x) for x in parts[1:9]]


def read_mem():
    info = {}
    with open("/proc/meminfo") as f:
        for line in f:
            key, value = line.split(":", 1)
            info[key] = int(value.split()[0])
    total, avail = info["MemTotal"] / 1024, info["MemAvailable"] / 1024
    return total - avail, avail


def read_conns_80():
    """Established TCP connections with local port 80, IPv4 and IPv6."""
    n = 0
    for path in ("/proc/net/tcp", "/proc/net/tcp6"):
        try:
            with open(path) as f:
                next(f)
                for line in f:
                    cols = line.split()
                    if cols[3] == "01" and cols[1].endswith(":0050"):
                        n += 1
        except OSError:
            pass
    return n


def read_net():
    """Bytes received and sent on physical interfaces (ens*, eth*, enp*)."""
    rx = tx = 0
    with open("/proc/net/dev") as f:
        for line in list(f)[2:]:
            name, data = line.split(":", 1)
            if name.strip().startswith(("ens", "eth", "enp")):
                cols = data.split()
                rx += int(cols[0])
                tx += int(cols[8])
    return rx, tx


def platform():
    # Whether k3s is running, not installed: an instance can have both
    # platforms installed and run one at a time (k8s/switch-platform.sh).
    for pid in os.listdir("/proc"):
        if pid.isdigit():
            try:
                with open(f"/proc/{pid}/comm") as f:
                    if f.read().startswith("k3s"):
                        return "k8s"
            except OSError:
                pass
    return "ec2"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--interval", type=float, default=5.0, help="seconds between rows (default 5)")
    parser.add_argument("-o", "--output", help="CSV file to write (default: stdout)")
    args = parser.parse_args()

    out = open(args.output, "w", newline="") if args.output else sys.stdout
    writer = csv.writer(out)
    header = ["time", "platform", "host"]
    header += ["cpu_user_pct", "cpu_sys_pct", "cpu_iowait_pct", "cpu_steal_pct", "cpu_idle_pct"]
    header += ["mem_used_mb", "mem_avail_mb"]
    header += [f"{g}_cpu" for g in GROUPS] + [f"{g}_mb" for g in GROUPS]
    header += ["conns_80", "net_rx_kbps", "net_tx_kbps"]
    writer.writerow(header)
    out.flush()

    signal.signal(signal.SIGINT, lambda *_: sys.exit(0))
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))

    host, plat = socket.gethostname(), platform()
    prev_t, prev_cpu, prev_procs, prev_net = time.monotonic(), read_cpu(), read_processes(), read_net()

    while True:
        time.sleep(args.interval)
        now_t, cpu, procs, net = time.monotonic(), read_cpu(), read_processes(), read_net()
        elapsed = now_t - prev_t

        d = [a - b for a, b in zip(cpu, prev_cpu)]
        total = sum(d) or 1
        user, nice, system, idle, iowait, irq, softirq, steal = d
        cpu_cols = [
            100 * (user + nice) / total,
            100 * (system + irq + softirq) / total,
            100 * iowait / total,
            100 * steal / total,
            100 * idle / total,
        ]

        group_ticks = dict.fromkeys(GROUPS, 0)
        group_rss = dict.fromkeys(GROUPS, 0)
        for pid, (group, ticks, rss) in procs.items():
            # Only count CPU used during this interval by processes seen before.
            if pid in prev_procs:
                group_ticks[group] += max(0, ticks - prev_procs[pid][1])
            group_rss[group] += rss

        used_mb, avail_mb = read_mem()
        row = [datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"), plat, host]
        row += [f"{x:.1f}" for x in cpu_cols]
        row += [f"{used_mb:.0f}", f"{avail_mb:.0f}"]
        row += [f"{100 * group_ticks[g] / CLK_TCK / elapsed:.1f}" for g in GROUPS]
        row += [f"{group_rss[g] * PAGE_MB:.0f}" for g in GROUPS]
        row += [
            read_conns_80(),
            f"{(net[0] - prev_net[0]) * 8 / 1000 / elapsed:.0f}",
            f"{(net[1] - prev_net[1]) * 8 / 1000 / elapsed:.0f}",
        ]
        writer.writerow(row)
        out.flush()

        prev_t, prev_cpu, prev_procs, prev_net = now_t, cpu, procs, net


if __name__ == "__main__":
    main()
