#!/usr/bin/env bash
# Prints the health of an APP NODE every few seconds while a load test runs.
# Works on EC2 app nodes (systemd) and on k3s nodes alike. Run on the node,
# from ~/counter, in a second SSH window:
#
#   ./ec2-load-testing/server/monitor.sh        # every 5s
#   INTERVAL=10 ./ec2-load-testing/server/monitor.sh
#
# Columns:
#   ws        established user connections to nginx on :80 (one per connected
#             user). Counted on the front side so EC2 and k8s (where the app's
#             :4000 is inside the pod's network namespace) report the same thing
#   procs     Erlang processes (each user adds a few: socket, LiveView, ...)
#   beam_mb   memory used by the BEAM
#   runq      Erlang run queue: work waiting for a CPU. Steadily > 0 = CPU-bound
#   store_q   messages waiting in Counter.Store's mailbox. Growing = clicks arrive
#             faster than the single Store process can broadcast them
#   nodes     BEAM nodes in the cluster, as this node sees it
#   free_mb   free + reclaimable RAM on the instance
#   load      1-minute load average
#   steal     CPU % taken away by the hypervisor. High on a t3 = out of CPU credits
#
# The BEAM numbers come from beam-stats.exs, run through the platform's console:
#   EC2: deploy/console.sh, which reads /etc/counter.env for the cookie. If it can't:
#        sudo chown root:ubuntu /etc/counter.env && sudo chmod 640 /etc/counter.env
#   k3s: k8s/console.sh (picked automatically while k3s is running)
# Set CONSOLE=/path/to/console.sh to choose yourself.
set -uo pipefail

INTERVAL=${INTERVAL:-5}
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
STATS_EXS="$ROOT/ec2-load-testing/server/beam-stats.exs"

if [ -z "${CONSOLE:-}" ]; then
  if systemctl is-active --quiet k3s 2>/dev/null || systemctl is-active --quiet k3s-agent 2>/dev/null; then
    CONSOLE="$ROOT/k8s/console.sh"
  else
    CONSOLE="$ROOT/deploy/console.sh"
    ENV_FILE=${ENV_FILE:-/etc/counter.env}
    if [ ! -r "$ENV_FILE" ]; then
      echo "Cannot read $ENV_FILE. Run: sudo chown root:ubuntu $ENV_FILE && sudo chmod 640 $ENV_FILE" >&2
      exit 1
    fi
  fi
fi

EXPR=$(cat "$STATS_EXS")

printf '%-8s %7s %8s %8s %6s %8s %5s %8s %6s %6s\n' time ws procs beam_mb runq store_q nodes free_mb load steal
while true; do
  ws=$(ss -Htn state established '( sport = :80 )' 2>/dev/null | wc -l)
  beam=$("$CONSOLE" "$EXPR" 2>/dev/null | tail -1)
  read -r procs mem runq storeq nodes <<<"${beam:-- - - - -}"
  free_mb=$(free -m | awk '/^Mem:/ {print $7}')
  load=$(cut -d' ' -f1 /proc/loadavg)
  steal=$(top -bn1 | awk -F',' '/Cpu\(s\)/ {for (i=1;i<=NF;i++) if ($i ~ / st/) {gsub(/[^0-9.]/,"",$i); print $i}}')
  printf '%-8s %7s %8s %8s %6s %8s %5s %8s %6s %6s\n' "$(date +%T)" "$ws" "$procs" "$mem" "$runq" "$storeq" "$nodes" "$free_mb" "$load" "${steal:-?}"
  sleep "$INTERVAL"
done
