# Benchmark: BEAM cluster on EC2 vs on Kubernetes

Compares the **same release and the same 3-node BEAM cluster** on two platforms:

- **EC2**: one release per instance under systemd, nginx in front ([`deploy/README.md`](../deploy/README.md))
- **k8s**: k3s on EC2, one pod per node, ingress-nginx on every node ([`k8s/README.md`](../k8s/README.md))

Only the platform differs. It measures four things:

| Axis | Question | Data |
|---|---|---|
| Load latency / capacity | At the same load, how do click latency, broadcast lag and joins compare, and where does each break? | k6 summaries |
| Horizontal scaling | Does adding nodes help the same on both? | k6 at 1, 2 and 3 nodes |
| Failure / recovery | How long are users and the cluster affected by a crash, a restart, or a lost node? | recovery probe, k6 drops |
| Resource overhead | What does Kubernetes itself cost in CPU and memory? | `node-stats.py` CSVs |

## Tools

| File | Runs on | Does |
|---|---|---|
| `run-compare.sh` | your Mac | One run, start to finish: restarts the app, waits for the cluster, starts the collectors, optionally injects a fault, runs k6, and copies everything back to `results/` |
| `server/node-stats.py` | every app node (started by `run-compare.sh`) | CSV every 5 s: CPU, memory, and per process group (BEAM, nginx, k3s, containerd, k8s add-ons) |
| `recovery-probe.py` | load generator (started by `run-compare.sh`) | Polls every node's `/healthz` every 250 ms and logs downtime, cluster size and Store takeovers |
| `compare.py` | your Mac | Turns `results/*.json` and `*.csv` into markdown tables, k8s vs EC2 |
| `server/monitor.sh` | any app node, by hand | Live view while a run is going (works on both platforms) |

Each run leaves `results/<platform>-<scenario>-r<n>.{json,k6.log,probe.log,meta.txt}`, plus `-n<i>.csv` per node, and `.fault.txt` for failure runs. `results/` is gitignored.

---

## 1. Keep it fair

Check these before the first run. Any difference here shows up in the results as if it were the platform.

- [ ] **Same commit on both.** Commit, then run `deploy/sync.sh` + `deploy/build.sh` on the EC2 nodes, and `k8s/build-and-load-image.sh` + `k8s/deploy.sh` for k8s. Each run's `.meta.txt` records the git commit and the k8s image tag.
- [ ] **Same Erlang/Elixir.** Run `elixir --version` on an EC2 node. If it isn't 1.19.7 / OTP 28.5.0.10, pass `--build-arg ELIXIR_VERSION=… --build-arg OTP_VERSION=…` to the image build (see the `Dockerfile`).
- [ ] **Same hardware.** Simplest and fairest: **run both platforms on the same 3 instances**, one at a time ([k8s/README.md → Reusing the EC2 cluster's instances](../k8s/README.md#reusing-the-ec2-clusters-instances)). Otherwise, 3 + 3 instances of the same type, the same Ubuntu 24.04 AMI, and the same subnet (AZ) as the load generator. **Use a non-burstable type for both, e.g. `c7i.large`** (2 vCPU, 4 GB; Spot). On t3, CPU credits run out partway through and make results depend on run order. With 2 GB, k3s's own memory would also squeeze the BEAM. To stay on `t3.small`, set credit specification *Unlimited* on every app node during tests and accept the memory squeeze as a finding. On shared instances the credit balance also carries over from one platform's runs to the other's, another reason to upsize. Each run's `.meta.txt` records the instance type.
- [ ] **Same proxy limits.** On EC2: `sudo ./ec2-load-testing/server/tune-server.sh` on every node. On k8s this is already in `k8s/ingress-nginx.yaml`, plus `setup-k3s-node.sh` (kernel settings).
- [ ] **Same load generator** for both, in the same subnet, targeting private IPs ([README](README.md) step 3).
- [ ] **Alternate the order.** Repeat 1: EC2 then k8s. Repeat 2: k8s then EC2. Use at least 2 repeats per scenario. On shared instances, run whole blocks in A-B-B-A order to switch only twice: EC2 repeat 1 → *switch* → k8s repeat 1, k8s repeat 2 → *switch* → EC2 repeat 2. `run-compare.sh` restarts the app before every run, so each run starts from an empty Store and a fresh VM.

Differences that are **part of the result**, not mistakes:

- Erlang distribution between pods goes over the flannel VXLAN overlay; on EC2 it goes straight over the VPC.
- Each request takes one extra hop on k8s (nginx → Service ClusterIP → pod, via iptables). On EC2 it is nginx → 127.0.0.1.
- ingress-nginx is nginx 1.27 with Lua (OpenResty); EC2 uses Ubuntu's nginx 1.24.
- On k8s, a pod that is replaced gets a new IP and therefore a new BEAM node name. A restarted container keeps its IP.
- k3s itself (API server, kubelet, containerd, CoreDNS, metrics-server) uses memory and CPU on every node, the server most.

## 2. Set up your shell (on your Mac, once per session)

```bash
cd <project root>
export LOADGEN=<load generator public IP>

EC2_NODES='<e1 public> <e2 public> <e3 public>'
EC2_TARGETS='<e1 private>|<e1 public>,<e2 private>|<e2 public>,<e3 private>|<e3 public>'

# k3s server FIRST: run-compare.sh runs kubectl on the first node.
K8S_NODES='<k1 public> <k2 public> <k3 public>'
K8S_TARGETS='<k1 private>|<k1 public>,<k2 private>|<k2 public>,<k3 private>|<k3 public>'
# Same instances for both platforms? Then instead, with the k3s server as e1:
#   K8S_NODES=$EC2_NODES K8S_TARGETS=$EC2_TARGETS

# run <platform> <scenario> <repeat> '<k6 args>'   (extra settings as env before it)
# Works in zsh and bash.
run() {
  if [ "$1" = k8s ]; then n=$K8S_NODES t=$K8S_TARGETS; else n=$EC2_NODES t=$EC2_TARGETS; fi
  PLATFORM=$1 SCENARIO=$2 REPEAT=$3 K6_ARGS=$4 NODES="$n" TARGETS="$t" \
    ./ec2-load-testing/run-compare.sh
}
```

On shared instances, switch all 3 nodes before a block of runs (`run-compare.sh` refuses to start if any node runs the wrong platform):

```bash
# k8s or ec2. Each node reboots, so ssh reports the connection closed: that's expected.
echo $EC2_NODES | tr ' ' '\n' | while read h; do
  ssh -n -i ~/.ssh/counter-key.pem ubuntu@$h 'cd ~/counter && sudo ./k8s/switch-platform.sh k8s'
done
```

Every run is then one line, for example `run ec2 step-3n-c60 1 '-e PROFILE=step -e CLICK_INTERVAL=60'`. Start long runs inside `tmux` on the Mac, or keep the Mac awake (`caffeinate -i`): if the SSH session to the load generator drops, k6 stops too.

Before the matrix, do a smoke run on each platform. Both must pass every threshold:

```bash
run ec2 smoke 0 '-e PROFILE=smoke'
run k8s smoke 0 '-e PROFILE=smoke'
```

## 3. The test matrix

Scenario names use `<profile>-<nodes>n-c<CLICK_INTERVAL>`. Run each line once per repeat, on both platforms, alternating the order.

### A. Idle baseline: the platform's own cost (about 7 min per run)

One user, no clicks. Shows what each platform uses before any load.

```bash
run ec2 idle-3n 1 '-e PROFILE=full -e VUS=1 -e RAMP=10s -e HOLD=5m -e CLICK_INTERVAL=0'
run k8s idle-3n 1 '-e PROFILE=full -e VUS=1 -e RAMP=10s -e HOLD=5m -e CLICK_INTERVAL=0'
```

### B. Load latency / capacity, 3 nodes

| Scenario | k6 args | Measures | Time |
|---|---|---|---|
| `step-3n-c0` | `-e PROFILE=step -e CLICK_INTERVAL=0` | Connections only: memory per user, join time | ~17 min |
| `step-3n-c60` | `-e PROFILE=step -e CLICK_INTERVAL=60` | Broadcast fan-out over distribution: reply latency, lag | ~17 min |
| `full-3n-c60` | `-e PROFILE=full -e VUS=10000 -e CLICK_INTERVAL=60` | Peak. If `step` already broke below 5k on either platform, set `VUS` to just above where it broke, the same on both | ~23 min |

**Capacity** is the step level where a threshold first breaks. Compare where each platform's p95 lines cross the thresholds in the step stages: the k6 log has the timing, and `monitor.sh` on a node shows it live.

### C. Horizontal scaling (step, CLICK_INTERVAL=60)

Run `step-Nn-c60` at N = 1 and 2 (N = 3 comes from B). Only the serving nodes go into `NODES` and `TARGETS`.

**EC2**, 2 nodes: stop the app on node 3 and leave it out. It stays out of the cluster until you start it again.

```bash
ssh -i ~/.ssh/counter-key.pem ubuntu@<e3 public> sudo systemctl stop counter
PLATFORM=ec2 SCENARIO=step-2n-c60 REPEAT=1 K6_ARGS='-e PROFILE=step -e CLICK_INTERVAL=60' \
  NODES='<e1 public> <e2 public>' TARGETS='<e1 private>|<e1 public>,<e2 private>|<e2 public>' \
  ./ec2-load-testing/run-compare.sh
```

**k8s**, 2 nodes: cordon node 3 so no pod lands there, then scale. The cordoned node keeps running k3s, but it serves no traffic and isn't in `NODES`.

```bash
kubectl cordon <k3 node name>          # kubectl get nodes
kubectl -n counter scale deployment/counter --replicas=2
kubectl -n counter delete pod --field-selector spec.nodeName=<k3 node name>   # if one is still there
PLATFORM=k8s SCENARIO=step-2n-c60 REPEAT=1 K6_ARGS='-e PROFILE=step -e CLICK_INTERVAL=60' \
  NODES='<k1 public> <k2 public>' TARGETS='<k1 private>|<k1 public>,<k2 private>|<k2 public>' \
  ./ec2-load-testing/run-compare.sh
```

For 1 node, also stop or cordon node 2 and use `--replicas=1`. Afterwards: `kubectl uncordon …`, `--replicas=3`, and `systemctl start counter` on the EC2 nodes.

### D. Failure / recovery (3 nodes, steady load)

Each run holds **2,000 users clicking every 60 s** and injects one fault **6 minutes in** (4 minutes into the hold). `FAULT_NODE=owner` hits the node holding `Counter.Store` (the worst case: a takeover); `nonowner` hits another node.

```bash
STEADY='-e PROFILE=full -e VUS=2000 -e RAMP=2m -e HOLD=10m -e CLICK_INTERVAL=60'
FAULT_AFTER=360 FAULT_NODE=owner FAULT_CMD='sudo pkill -9 -x beam.smp' run ec2 f1-crash-owner 1 "$STEADY"
```

| Scenario | `FAULT_CMD` on EC2 | `FAULT_CMD` on k8s | What happens |
|---|---|---|---|
| `f1-crash-owner` / `-other` | `sudo pkill -9 -x beam.smp` | same | BEAM killed. systemd restarts it after `RestartSec=5`; the kubelet restarts the container at once (later restarts back off: 10 s, 20 s, …) |
| `f2-restart-owner` / `-other` | `sudo systemctl restart counter` | `sudo k3s crictl stop $(sudo k3s crictl ps --name "^counter$" -q)` | Graceful stop (SIGTERM), then restart in place. On k8s the pod and its IP stay; only the container restarts |
| `f3-nodeloss-owner` / `-other` | `sudo sh -c "echo 1 > /proc/sys/kernel/sysrq; echo o > /proc/sysrq-trigger"` | same | Instant power-off of the instance, with no clean shutdown, like a hardware failure |

Notes:

- **F3** leaves the instance *stopped*: start it again from the EC2 console after the run. Its `node-stats` CSV stays on the instance in `~/node-stats/`; fetch it after it boots (`run-compare.sh` tells you). On k8s, also run F3 once with `FAULT_NODE=1` (the **k3s server**) and once against an agent. When the server dies the control plane goes with it (single-server k3s), and if CoreDNS ran there, libcluster can't resolve peers until it comes back. That's a k8s-specific failure mode worth recording. Pods aren't evicted from the dead node for 5 minutes (default toleration), and with one pod per node they'd have nowhere to go anyway.
- **k8s only, optional** `f2b-poddelete`: run it by hand during a steady run. On the server: `kubectl -n counter delete pod <pod on the owner node>`. Unlike F2, the replacement pod gets a new IP and a new BEAM node name.

What to read from each failure run:

| Measure | Where |
|---|---|
| When the fault happened | `.fault.txt` (`at:`, taken on the node itself) |
| How long the node served nothing | `.probe.log` summary: `down` for that node |
| How long the others saw a smaller cluster | `.probe.log` summary: `partial` for the other nodes |
| Store takeover gap (clicks fail with "moving to another node") | `.probe.log`: `no_store`, plus the `store=` changes and the `count reset to 0` line. k6: `lv_event_failed` |
| Users disconnected | k6: `lv_session_dropped`, and the `session dropped at … close_code=…` warnings in `.k6.log` |
| Time until users are back | `.probe.log`: the node's `UP` line, then k6's `vus` recovering in `.k6.log` |

## 4. Read the results

```bash
./ec2-load-testing/compare.py ec2-load-testing/results/*.json ec2-load-testing/results/*.csv > ec2-load-testing/results/report.md
```

- **All runs**: per platform and scenario, the mean of the repeats, with the range in brackets. A wide range means the runs disagree: add a repeat before trusting the difference.
- **k8s compared with EC2**: the difference for every scenario run on both. ⚠ marks k8s 10%+ worse. Rates are in percentage points.
- **Resources per node**: CPU and memory by process group. *Platform overhead* is k3s + containerd + the k8s add-on pods (0 on EC2). Compare `idle-3n` for the fixed cost, and `step-3n-c0` for the cost per user. Process-group memory is summed RSS, which counts shared pages more than once: use `mem used peak` for totals.

For failure runs, put the probe summaries of the two platforms side by side. Each `.probe.log` ends with one.

## Cost and time

The full matrix, with 2 repeats, is about **10 hours of runs**: A ≈ 0.5 h, B ≈ 4 h, C ≈ 2.7 h, D ≈ 3 h. Seven instances run throughout: 3 EC2 nodes, 3 k3s nodes and the load generator (four if both platforms share the instances; then add about 5 minutes per switch). With `c7i.large` nodes and an `m7i.2xlarge` load generator, all on Spot, that's roughly **$3–6**; on-demand roughly $10. Prices vary by region, so check before starting. Stop the instances between sessions: a stopped instance only bills for its disk. The [teardown checklist](README.md#teardown-checklist) applies to all seven, plus `k8s/README.md` → *Tearing down*.
