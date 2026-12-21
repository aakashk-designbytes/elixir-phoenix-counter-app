# Load testing Counter with k6 (~10,000 users)

This tests how the Counter dashboard behaves with about 10,000 people connected at once.

A "user" here is one open browser tab. It loads the page, holds a LiveView websocket open, clicks **+** or **−** about once a minute, and receives every update that other users' clicks cause. k6 does exactly that, speaking the Phoenix LiveView protocol. A plain HTTP test would only load the page and measure almost nothing.

```
                        same VPC + same AZ, private IPs (free traffic)
 ┌──────────────────────┐        ┌─────────────────────────────────────────────┐
 │ load generator (EC2) │──ws──▶ │ app node: nginx :80 ─▶ Phoenix :4000         │
 │ k6, 10k VUs          │        │ (repeat per node if you run the cluster)     │
 └──────────────────────┘        └─────────────────────────────────────────────┘
```

| File | Runs on | What it does |
|---|---|---|
| `counter-liveview.js` | load generator | The k6 test: users, profiles, thresholds |
| `lib/liveview.js` | load generator | Small LiveView client used by the test (page parsing, join, heartbeats, clicks) |
| `setup-loadgen.sh` | load generator | Installs k6, and raises file and port limits |
| `server/tune-server.sh` | every app node | Raises nginx, file and kernel limits so 10k connections fit (`revert` undoes it) |
| `server/monitor.sh` | every app node | Prints connections, BEAM memory, run queue, the Store's backlog and cluster size every 5 s (EC2 or k3s) |
| `server/node-stats.py`, `recovery-probe.py`, `run-compare.sh`, `compare.py` | see below | Tooling for the EC2 vs Kubernetes benchmark |

To compare this EC2 deployment with the same BEAM cluster on Kubernetes (k3s), see **[COMPARISON.md](COMPARISON.md)**.

---

## Cost: read this first (free tier)

Following the steps below, the whole exercise costs **cents to about $1**. Most of the steps are free.

| Step | Where k6 runs | Cost |
|---|---|---|
| 1. Smoke (10 users) | your Mac | free |
| 2. Step (up to 5,000 users) | your Mac, or a free-tier-eligible EC2 instance | free, or the free-tier allowance |
| 3. Full (10,000 users, about 25 min) | one **Spot** `m7i.2xlarge` (8 vCPU, 32 GB), **terminated right after** | roughly $0.05–0.20 Spot, about $0.50 on-demand. Check the current price in your region |

Rules that keep the bill near zero:

1. **Put the load generator in the same VPC and the same Availability Zone as the app node, and connect to the app's private IP.** Same-AZ private traffic is free. Going through the Elastic IP or across AZs is billed per GB, and this test moves a lot of data, because every click is sent to every user.
2. **Use Spot**, under Launch instance → Advanced details → Purchasing option → *Spot instances*. If AWS reclaims it mid-test you only lose that run.
3. **If you use a `t3`/`t4g` instance, set Credit specification to *Standard*** (Advanced details). With the default *Unlimited*, a t3 that runs hot past its credits is billed extra. The same applies to your t3.small app node: EC2 → Instances → Actions → Instance settings → *Change credit specification* → uncheck Unlimited during tests.
4. **Terminate the load generator as soon as you are done**, using the [teardown checklist](#teardown-checklist). A stopped instance still bills for its disk.
5. Set up **AWS Budgets → Create budget → zero-spend or $5 budget** with an email alert, so any surprise reaches you within hours.

> **AWS "Free plan" accounts** (created after July 2025) may only be allowed to launch free-tier-eligible instance types until you upgrade to the Paid plan. If `m7i.2xlarge` is refused, use the largest eligible type (for example `m7i-flex.large`, 8 GB, about 2,500–4,000 users each). To reach 10k, run 2–4 of them together with [split runs](#splitting-10k-users-across-several-load-generators).

You don't need to upsize the app server. Finding the user count where the t3.small stops coping is a valid result. The server will probably reach its limit well before 10k; see [What to expect](#what-to-expect).

---

## 1. Prepare the app node(s)

On **every** app node, from `~/counter` (rsync it there first, as in `deploy/README.md`):

```bash
sudo ./ec2-load-testing/server/tune-server.sh
```

Without this, nginx stops accepting connections at about 700 users. Its default is 768 connections per worker, and every websocket uses 2: one on the user's side, one on the app's side. The script raises this to 16,384 and raises the related file and kernel limits. It keeps a backup, and `sudo ./ec2-load-testing/server/tune-server.sh revert` undoes everything.

To run `monitor.sh`, make the env file readable once (the cluster setup in `deploy/README.md` already does this):

```bash
sudo chown root:ubuntu /etc/counter.env && sudo chmod 640 /etc/counter.env
```

## 2. Smoke test from your Mac (free)

This checks that the test can load the page, join the LiveView, click and receive updates. Use the node's **Elastic IP** for both parts of `TARGETS`:

```bash
cd ec2-load-testing
k6 run -e TARGETS='<ELASTIC_IP>' -e PROFILE=smoke counter-liveview.js
```

Open `http://<ELASTIC_IP>` in a browser at the same time: the counter should climb. Every threshold in the summary must be ✓. If `lv_join_failed` is not 0, see [Troubleshooting](#troubleshooting).

You can run `PROFILE=step` from the Mac too. Raise its open-file limit first with `ulimit -n 65535`. Expect a Mac on home internet to top out at a few thousand users, and those results include your internet link.

## 3. Launch the load generator (EC2)

EC2 → **Launch instance**:

- **AMI:** Ubuntu Server 24.04 LTS (x86)
- **Instance type:** `m7i.2xlarge`, or `c7i.2xlarge` (16 GB) for up to about 6k users
- **Key pair:** your existing `counter-key`
- **Network settings → Edit:** the **same VPC and the same subnet** as the app node. Auto-assign public IP: enabled, so you can SSH in. Security group: a new one allowing **SSH from My IP** only.
- **Advanced details:** Purchasing option → **Spot instances**. Credit specification: Standard (if offered).
- **Storage:** 8–10 GB gp3 is plenty

The app node's security group already allows port 80 from anywhere, so nothing else needs opening. For a tighter setup, change its port-80 source to the load generator's security group during the test.

Copy this folder over and set the machine up:

```bash
# On your Mac, from the project root
rsync -avz -e "ssh -i ~/Downloads/counter-key.pem" ec2-load-testing/ ubuntu@<LOADGEN_PUBLIC_IP>:~/ec2-load-testing/

# On the load generator
cd ~/ec2-load-testing && ./setup-loadgen.sh
exit   # log back in so the new file limit applies
```

## 4. Run the test (on the load generator)

`TARGETS` lists one entry per app node, as `PRIVATE_IP|ELASTIC_IP`:
- **Private IP:** where k6 connects (free, fast).
- **Elastic IP:** the node's `PHX_HOST`. It is sent as the websocket `Origin` header, because Phoenix refuses websockets whose Origin doesn't match `PHX_HOST`.

```bash
cd ~/ec2-load-testing
ulimit -n 250000

# a) Smoke again from inside AWS (1 min)
k6 run -e TARGETS='10.0.1.10|3.106.145.118' -e PROFILE=smoke counter-liveview.js

# b) Step: 500 → 1k → 2.5k → 5k users, holding each level (about 17 min)
k6 run -e TARGETS='10.0.1.10|3.106.145.118' -e PROFILE=step \
  --summary-export=step-summary.json counter-liveview.js

# c) Full: ramp to 10k over 10 min, hold 10 min, ramp down (about 23 min)
k6 run -e TARGETS='10.0.1.10|3.106.145.118' -e PROFILE=full \
  --summary-export=full-summary.json counter-liveview.js
```

For a **cluster**, list every node. Users are spread evenly across them:

```bash
-e TARGETS='10.0.1.10|3.106.145.118,10.0.1.11|3.106.x.x'
```

During the run, keep these open:
- **Each app node:** `cd ~/counter && ./ec2-load-testing/server/monitor.sh`
- **The load generator:** `top`. If k6 uses over about 80% of all CPUs, or memory is nearly full, the load generator is the bottleneck and the numbers are not trustworthy. Use a bigger instance, or [split the run](#splitting-10k-users-across-several-load-generators).

Press **Ctrl+C** to stop a run early. k6 still prints the summary.

### Settings (`-e NAME=value`)

| Variable | Default | Meaning |
|---|---|---|
| `TARGETS` | (required) | `connectHost\|originHost`, comma-separated, one per node. Add `:port` if not 80 |
| `PROFILE` | `smoke` | `smoke` (10 users, 1 min), `step` (500→5k), `full` (ramp to `VUS`) |
| `VUS` | `10000` | Peak users for `full` |
| `RAMP` / `HOLD` | `10m` / `10m` | Ramp-up and hold time for `full` |
| `CLICK_INTERVAL` | `60` (`5` in smoke) | Average seconds between one user's clicks, ±50% random. `0` = watch only |
| `SESSION_SECONDS` | `0` | If set, users disconnect after this long and reconnect as new users (tests connection churn) |
| `LAG_SAMPLE` | `0.02` (`1` in smoke) | Fraction of received updates used to measure broadcast lag. All updates are still counted |
| `DROP_LOG_EVERY` | `50` | When a connected user is dropped, every Nth VU prints `session dropped at <time> ... close_code=<code>`. `1` = all |

**The click rate matters far more than the user count.** Each click is broadcast to every connected user, so the server sends `users × clicks per second` messages:

| Users | `CLICK_INTERVAL` | Clicks/s | Messages/s the server must push |
|---|---|---|---|
| 10,000 | `0` (watch only) | 0 | 0 (tests connection capacity only) |
| 10,000 | `600` (1 per 10 min) | ≈17 | ≈170,000 |
| 10,000 | `60` (default) | ≈170 | ≈1,700,000 |

A good order is `CLICK_INTERVAL=0` first (can it hold 10k connections at all?), then `600`, then `60`.

## 5. Read the results

The test **fails** (non-zero exit code, ✗ in the summary) if any threshold is broken:

| Metric | Threshold | Meaning |
|---|---|---|
| `lv_page_failed` | < 1% | Page load failed, or didn't contain the LiveView |
| `lv_join_failed` | < 1% | The websocket didn't open, or the LiveView refused or ignored the join. `lv_join_errors` breaks this down by `reason` |
| `lv_join_duration` | p95 < 2 s | Time from websocket join to the LiveView being mounted |
| `lv_event_reply_duration` | p95 < 1 s | Time from a click to the server's reply. Includes waiting for `Counter.Store` |
| `lv_event_failed` | < 1% | Clicks answered with an error |
| `lv_broadcast_lag` | p95 < 2 s | Time from the Store recording a change to this user receiving it |
| `lv_session_dropped` | < 1% | Connected users disconnected by the server or network |
| `http_req_failed` | < 1% | Any HTTP error |

Also useful: `lv_broadcasts_received` (how many live updates arrived), `lv_clicks_sent`, `vus` (users connected at the time) and `ws_connecting`. Metrics are tagged with `node`, so a cluster run can be broken down per node, for example with `--out csv=results.csv`.

### What to expect

Where the single t3.small will likely give out, and what each limit looks like:

| Bottleneck | What you'll see |
|---|---|
| **Memory** (2 GB, shared with nginx) | `monitor.sh` `free_mb` heads to 0 and `beam_mb` keeps rising. Then the OOM killer restarts `counter`, and every user drops at once (`lv_session_dropped` spikes). Each user costs tens of KB in the BEAM, plus the nginx and kernel socket buffers. |
| **The single `Counter.Store` process** | It sends each change to every subscriber itself. `store_q` in `monitor.sh` keeps growing, and `lv_event_reply_duration` and `lv_broadcast_lag` climb from milliseconds to seconds. |
| **CPU credits** (t3 burstable) | Fine at first, then everything slows after some minutes. `steal` rises in `monitor.sh`, and with Standard credits the CPU is capped at its baseline. |
| **nginx limits** | Before `tune-server.sh`: joins fail at about 700 users. After it, nginx shouldn't be the limit. |

Running the same test against a 2–3 node cluster shows how much spreading users over nodes helps: connections and memory scale out. The single global Store does not.

---

## Splitting 10k users across several load generators

k6 can divide one test between machines. Launch N identical load generators, run the same command on each, and give each its own `--execution-segment`:

```bash
# machine 1 of 2
k6 run --execution-segment "0:1/2"   --execution-segment-sequence "0,1/2,1" -e TARGETS=... -e PROFILE=full counter-liveview.js
# machine 2 of 2
k6 run --execution-segment "1/2:1"   --execution-segment-sequence "0,1/2,1" -e TARGETS=... -e PROFILE=full counter-liveview.js
```

Start them within a few seconds of each other. Each machine prints its own summary; read them together.

## Teardown checklist

- [ ] EC2 → Instances → load generator → **Instance state → Terminate** (not Stop)
- [ ] EC2 → Volumes: no leftover *available* volume from it (delete if there is)
- [ ] EC2 → Elastic IPs: you didn't leave an unattached one (they are billed when unattached)
- [ ] App nodes: optionally `sudo ./ec2-load-testing/server/tune-server.sh revert`, and switch the credit specification back if you changed it
- [ ] A day later, check Billing → Bills

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `Target ... is not ready` right at the start | `setup()` couldn't load the page. Check the IP/port in `TARGETS` and that `curl -I http://<private-ip>` works from the load generator (it should be in the same VPC). |
| `lv_join_failed` 100%, reason `ws_closed_before_join` | The websocket upgrade was refused. Usually the Origin doesn't match: the part after `\|` in `TARGETS` must equal that node's `PHX_HOST` exactly. |
| `lv_join_failed`, reason `stale` or `unauthorized` | The session token wasn't accepted. In a cluster, all nodes need the same `SECRET_KEY_BASE`. |
| Joins start failing at about 700 users | nginx limits: run `server/tune-server.sh` on that node. |
| `socket: too many open files` / `cannot assign requested address` from k6 | Run `ulimit -n 250000` in the shell before `k6 run`, and run `setup-loadgen.sh` if you haven't. |
| k6 is killed, or the summary never prints | The load generator ran out of memory. Use a larger instance, or split the run. |
| Clicks fail with "counter is moving to another node" | The node holding `Counter.Store` died (e.g. OOM) and another took over. Check `journalctl -u counter` on the nodes. |
| `lv_session_dropped` near 100% and failed page loads of about 0 ms, while reply and lag times are fine | Not overload: the app or nginx restarted mid-run, cutting every connection. Match the time in the `session dropped at` warnings with `journalctl -u counter -u nginx`. Close code `1012` = the app was stopped cleanly (restart, deploy); `1006` = it was killed (check `sudo dmesg -T \| grep -i oom`) or nginx restarted. Don't run `tune-server.sh` during a test: it restarts nginx. |
