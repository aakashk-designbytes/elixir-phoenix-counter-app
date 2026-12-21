#!/usr/bin/env bash
# Runs ONE benchmark run of the EC2 vs Kubernetes comparison, from your Mac,
# and collects everything it produced into ec2-load-testing/results/.
# See COMPARISON.md for the full test matrix.
#
#   PLATFORM=ec2 SCENARIO=step-3n-c60 REPEAT=1 \
#   LOADGEN=<load generator public IP> \
#   NODES='<node1 public IP> <node2 public IP> <node3 public IP>' \
#   TARGETS='<n1 private>|<n1 public>,<n2 private>|<n2 public>,<n3 private>|<n3 public>' \
#   K6_ARGS='-e PROFILE=step -e CLICK_INTERVAL=60' \
#   ./ec2-load-testing/run-compare.sh
#
# What it does, in order:
#   1. restarts the app on every node (RESTART=0 to skip): systemd on EC2, a
#      rollout restart on k8s (kubectl on the first node of NODES, the k3s
#      server), then waits until every node sees the whole cluster
#   2. starts node-stats.py on every node and recovery-probe.py on the load generator
#   3. if FAULT_CMD is set: after FAULT_AFTER seconds, runs it on FAULT_NODE
#   4. runs k6 on the load generator (tagged platform=<PLATFORM>)
#   5. stops the collectors and copies back, as results/<PLATFORM>-<SCENARIO>-r<REPEAT>*:
#        .json (k6 summary)  .k6.log  .probe.log  -n<i>.csv (per node)  .meta.txt  .fault.txt
#
# Settings (environment):
#   PLATFORM     ec2 | k8s
#   SCENARIO     free text, the same on both platforms, e.g. step-3n-c60
#   REPEAT       1, 2, ...
#   LOADGEN      load generator address for SSH (k6 and this folder already set up
#                there, see README.md step 3)
#   NODES        app node addresses for SSH, space-separated, in the SAME ORDER as TARGETS
#   TARGETS      k6 TARGETS (private IP|origin), as in README.md
#   K6_ARGS      extra k6 arguments, e.g. '-e PROFILE=step -e CLICK_INTERVAL=60'
#   RESTART      1 (default) restart the app first, 0 to skip
#   SETTLE       seconds to wait after the cluster forms, before load (default 30)
#   FAULT_CMD    command run on the faulted node (via sudo where needed), e.g.
#                'sudo pkill -9 -x beam.smp'. See COMPARISON.md for each failure test
#   FAULT_AFTER  seconds after k6 starts (default 300)
#   FAULT_NODE   owner (node holding Counter.Store, default) | nonowner | <1-based index>
#   KEY          SSH key (default ~/.ssh/counter-key.pem)
#   FORCE=1      overwrite an existing run with the same name
set -euo pipefail

KEY=${KEY:-~/.ssh/counter-key.pem}
RESTART=${RESTART:-1}
SETTLE=${SETTLE:-30}
FAULT_AFTER=${FAULT_AFTER:-300}
FAULT_NODE=${FAULT_NODE:-owner}
K6_ARGS=${K6_ARGS:-}

for var in PLATFORM SCENARIO REPEAT LOADGEN NODES TARGETS; do
  if [ -z "${!var:-}" ]; then
    echo "Set $var (see the top of $0)" >&2
    exit 1
  fi
done
case "$PLATFORM" in ec2 | k8s) ;; *) echo "PLATFORM must be ec2 or k8s" >&2; exit 1 ;; esac
if ! [[ "$SCENARIO" =~ ^[A-Za-z0-9.]+(-[A-Za-z0-9.]+)*$ ]] || ! [[ "$REPEAT" =~ ^[0-9]+$ ]]; then
  echo "SCENARIO must be letters, digits, dots and dashes; REPEAT a number" >&2
  exit 1
fi
if [[ "$TARGETS" == *"'"* || "$K6_ARGS" == *"'"* || "${FAULT_CMD:-}" == *"'"* ]]; then
  echo "TARGETS, K6_ARGS and FAULT_CMD can't contain single quotes (use double quotes)" >&2
  exit 1
fi
read -ra nodes <<<"$NODES"
IFS=, read -ra targets <<<"$TARGETS"
if [ "${#nodes[@]}" -ne "${#targets[@]}" ]; then
  echo "NODES has ${#nodes[@]} entries but TARGETS has ${#targets[@]}: list the same nodes, same order" >&2
  exit 1
fi
for host in "$LOADGEN" "${nodes[@]}"; do
  if ! [[ "$host" =~ ^[A-Za-z0-9.-]+$ ]]; then
    echo "Not a valid IP or hostname: '$host'" >&2
    exit 1
  fi
done

ROOT="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
OUT="$ROOT/ec2-load-testing/results"
RUN="$PLATFORM-$SCENARIO-r$REPEAT"
mkdir -p "$OUT"
if [ -e "$OUT/$RUN.json" ] && [ "${FORCE:-0}" != 1 ]; then
  echo "$OUT/$RUN.json exists. Use another REPEAT, or FORCE=1 to overwrite." >&2
  exit 1
fi

SSH_OPTS=(-i "$KEY" -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=30)
on() { local host=$1; shift; ssh "${SSH_OPTS[@]}" "ubuntu@$host" "$@"; }
fetch() { scp -q "${SSH_OPTS[@]}" "ubuntu@$1:$2" "$3"; }
log() { echo "[$(date +%T)] $*"; }

# Asks every node's /healthz from the load generator. Prints one line per node:
# "<index> <node> <store_node> <cluster size>".
cluster_view() {
  on "$LOADGEN" "python3 - '$TARGETS'" <<'PY'
import json, sys, urllib.request
for i, pair in enumerate(sys.argv[1].split(","), 1):
    host = pair.split("|")[0].strip()
    try:
        with urllib.request.urlopen(f"http://{host}/healthz", timeout=2) as r:
            b = json.load(r)
        print(i, b["node"], b["store_node"], len(b["nodes"]))
    except Exception as e:
        print(i, "down", type(e).__name__, 0)
PY
}

wait_for_cluster() {
  local want=${#nodes[@]} deadline=$((SECONDS + 300)) view
  log "Waiting for every node to see a $want-node cluster with one Store"
  while true; do
    view=$(cluster_view || true)
    if [ "$(awk -v n="$want" '$4 == n' <<<"$view" | wc -l | tr -d ' ')" = "$want" ] &&
      [ "$(awk '{print $3}' <<<"$view" | sort -u | wc -l | tr -d ' ')" = 1 ] &&
      ! grep -q ' None ' <<<"$view"; then
      echo "$view" | sed 's/^/    /'
      return 0
    fi
    if [ $SECONDS -ge $deadline ]; then
      echo "$view" | sed 's/^/    /'
      log "Cluster didn't form within 5 minutes" >&2
      return 1
    fi
    sleep 3
  done
}

# The instances may have both platforms installed (k8s/switch-platform.sh).
# Refuse to measure if a node runs the wrong one, or both.
check_platform() {
  local n state bad=0
  for n in "${nodes[@]}"; do
    state=$(on "$n" 'k=no; for u in k3s k3s-agent; do systemctl is-active --quiet $u 2>/dev/null && k=yes; done; c=no; systemctl is-active --quiet counter 2>/dev/null && c=yes; echo "$k $c"' </dev/null) ||
      { log "Can't reach $n" >&2; return 1; }
    case "$PLATFORM:$state" in
      ec2:no\ *) ;;
      k8s:yes\ no) ;;
      *)
        log "$n isn't running only $PLATFORM (k3s running: ${state% *}, systemd counter running: ${state#* })." >&2
        bad=1
        ;;
    esac
  done
  if [ $bad = 1 ]; then
    echo "Switch every node first: sudo ./k8s/switch-platform.sh $PLATFORM (on each node, from ~/counter)" >&2
    return 1
  fi
}

restart_app() {
  if [ "$PLATFORM" = ec2 ]; then
    for n in "${nodes[@]}"; do
      log "Restarting counter on $n"
      on "$n" "sudo systemctl restart counter"
    done
  else
    log "Rolling restart of the counter pods (via ${nodes[0]})"
    on "${nodes[0]}" "kubectl -n counter rollout restart deployment/counter && kubectl -n counter rollout status deployment/counter --timeout=5m"
  fi
}

stats_started=0
probe_started=0
fault_pid=
cleanup() {
  set +e
  [ -n "$fault_pid" ] && kill "$fault_pid" 2>/dev/null
  if [ $stats_started = 1 ]; then
    for i in "${!nodes[@]}"; do
      n=${nodes[$i]}
      on "$n" 'kill $(cat ~/node-stats/'"$RUN"'.pid) 2>/dev/null' </dev/null
      fetch "$n" "node-stats/$RUN-n$((i + 1)).csv" "$OUT/" ||
        log "WARN: no node-stats CSV from $n (node down?). Fetch ~/node-stats/$RUN-n$((i + 1)).csv later"
    done
  fi
  if [ $probe_started = 1 ]; then
    on "$LOADGEN" 'kill -TERM $(cat /tmp/probe-'"$RUN"'.pid) 2>/dev/null; sleep 1' </dev/null
    fetch "$LOADGEN" "ec2-load-testing/results/$RUN.probe.log" "$OUT/" || log "WARN: no probe log"
  fi
}
trap cleanup EXIT

# ---- 1. fresh app ----
check_platform || exit 1
if [ "$RESTART" = 1 ]; then
  restart_app
fi
wait_for_cluster
log "Settling for ${SETTLE}s"
sleep "$SETTLE"

{
  echo "run:       $RUN"
  echo "started:   $(date -u +%FT%TZ)"
  echo "git:       $(git -C "$ROOT" rev-parse --short HEAD)$([ -n "$(git -C "$ROOT" status --porcelain --untracked-files=no)" ] && echo ' (local changes)')"
  echo "platform:  $PLATFORM"
  echo "targets:   $TARGETS"
  echo "nodes:     $NODES"
  echo "k6 args:   $K6_ARGS"
  echo "fault:     ${FAULT_CMD:-none}${FAULT_CMD:+ on $FAULT_NODE after ${FAULT_AFTER}s}"
  if [ "$PLATFORM" = k8s ]; then
    echo "image:     $(on "${nodes[0]}" "kubectl -n counter get deploy counter -o jsonpath='{.spec.template.spec.containers[0].image}'" </dev/null)"
  fi
  echo "instance:  $(on "${nodes[0]}" 'curl -s -m 2 -H "X-aws-ec2-metadata-token: $(curl -s -m 2 -X PUT http://169.254.169.254/latest/api/token -H "X-aws-ec2-metadata-token-ttl-seconds: 60")" http://169.254.169.254/latest/meta-data/instance-type' </dev/null || echo unknown)"
} >"$OUT/$RUN.meta.txt"

# ---- 2. collectors ----
for i in "${!nodes[@]}"; do
  n=${nodes[$i]}
  # "cd ...; nohup x &" (not "cd ... && nohup x &") so $! is the collector itself.
  on "$n" "mkdir -p ~/node-stats; cd ~/counter || exit 1; nohup ./ec2-load-testing/server/node-stats.py -o ~/node-stats/$RUN-n$((i + 1)).csv >/dev/null 2>&1 </dev/null & echo \$! > ~/node-stats/$RUN.pid"
done
stats_started=1
on "$LOADGEN" "cd ~/ec2-load-testing || exit 1; mkdir -p results; rm -f results/$RUN.probe.log; nohup python3 recovery-probe.py --targets '$TARGETS' --log results/$RUN.probe.log >/dev/null 2>&1 </dev/null & echo \$! > /tmp/probe-$RUN.pid"
probe_started=1
log "node-stats running on ${#nodes[@]} nodes, recovery probe on the load generator"

# ---- 3. fault injection (background) ----
if [ -n "${FAULT_CMD:-}" ]; then
  (
    sleep "$FAULT_AFTER"
    view=$(cluster_view || true)
    case "$FAULT_NODE" in
      owner) idx=$(awk '$2 == $3 {print $1; exit}' <<<"$view") ;;
      nonowner) idx=$(awk '$2 != $3 && $2 != "down" {print $1; exit}' <<<"$view") ;;
      *) idx=$FAULT_NODE ;;
    esac
    if ! [[ "${idx:-}" =~ ^[0-9]+$ ]] || [ "$idx" -lt 1 ] || [ "$idx" -gt "${#nodes[@]}" ]; then
      log "FAULT: couldn't pick a node for FAULT_NODE=$FAULT_NODE; cluster view:" >&2
      echo "$view" >&2
      exit 1
    fi
    host=${nodes[$((idx - 1))]}
    log "FAULT on node $idx ($host): $FAULT_CMD"
    {
      echo "node:    $idx ($host, FAULT_NODE=$FAULT_NODE)"
      echo "command: $FAULT_CMD"
      echo "view before:"
      echo "$view"
    } >"$OUT/$RUN.fault.txt"
    # The timestamp is taken on the node itself, right before the command, so it
    # lines up with the probe log and k6 (all clocks are AWS time-synced).
    on "$host" "echo \"at:      \$(date -u +%FT%T.%3NZ)\"; timeout 20 bash -c '$FAULT_CMD'" </dev/null \
      >>"$OUT/$RUN.fault.txt" 2>&1 || true
  ) &
  fault_pid=$!
fi

# ---- 4. load ----
log "Running k6: $K6_ARGS"
k6_status=0
# -tt: a Ctrl+C here also stops k6 on the load generator.
ssh -tt "${SSH_OPTS[@]}" "ubuntu@$LOADGEN" "cd ~/ec2-load-testing || exit 1; \
  ulimit -n 250000 2>/dev/null || ulimit -n \$(ulimit -Hn); k6 run --tag platform=$PLATFORM -e TARGETS='$TARGETS' $K6_ARGS \
  --summary-export=results/$RUN.json counter-liveview.js" 2>&1 | tee "$OUT/$RUN.k6.log" || k6_status=$?

# ---- 5. collect ----
if [ -n "$fault_pid" ] && kill -0 "$fault_pid" 2>/dev/null; then
  if [ ! -e "$OUT/$RUN.fault.txt" ]; then
    log "WARN: k6 ended before FAULT_AFTER=${FAULT_AFTER}s, so no fault was injected"
  fi
  kill "$fault_pid" 2>/dev/null || true
fi
fault_pid=
fetch "$LOADGEN" "ec2-load-testing/results/$RUN.json" "$OUT/" || log "WARN: no k6 summary (k6 crashed?)"
cleanup
trap - EXIT

echo "finished:  $(date -u +%FT%TZ)  k6 exit $k6_status" >>"$OUT/$RUN.meta.txt"
log "Done: $OUT/$RUN.* (k6 exit $k6_status; non-zero = a threshold failed, which is a result too)"
