#!/usr/bin/env bash
# Prints the health of an APP NODE every few seconds while a load test runs.
# Run on the app node, from ~/counter, in a second SSH window:
#
#   ./ec2-load-testing/server/monitor.sh        # every 5s
#   INTERVAL=10 ./ec2-load-testing/server/monitor.sh
#
# Columns:
#   ws        established connections nginx -> app (one per connected user)
#   procs     Erlang processes (each user adds a few: socket, LiveView, ...)
#   beam_mb   memory used by the BEAM
#   runq      Erlang run queue: work waiting for a CPU. Steadily > 0 = CPU-bound
#   store_q   messages waiting in Counter.Store's mailbox. Growing = clicks arrive
#             faster than the single Store process can broadcast them
#   free_mb   free + reclaimable RAM on the instance
#   load      1-minute load average
#   steal     CPU % taken away by the hypervisor. High on a t3 = out of CPU credits
#
# Needs to read /etc/counter.env (for the cookie). If it can't:
#   sudo chown root:ubuntu /etc/counter.env && sudo chmod 640 /etc/counter.env
set -uo pipefail

INTERVAL=${INTERVAL:-5}
CONSOLE="$(cd "$(dirname "$0")/../.." && pwd)/deploy/console.sh"
ENV_FILE=${ENV_FILE:-/etc/counter.env}

if [ ! -r "$ENV_FILE" ]; then
  echo "Cannot read $ENV_FILE. Run: sudo chown root:ubuntu $ENV_FILE && sudo chmod 640 $ENV_FILE" >&2
  exit 1
fi

# One line of BEAM stats. Counter.Store may live on another node of the cluster.
read -r -d '' EXPR <<'EOF'
store = :global.whereis_name(Counter.Store)
q =
  if is_pid(store) do
    case :erpc.call(node(store), Process, :info, [store, :message_queue_len]) do
      {:message_queue_len, n} -> n
      _ -> "?"
    end
  else
    "none"
  end
IO.puts("#{:erlang.system_info(:process_count)} #{div(:erlang.memory(:total), 1_048_576)} #{:erlang.statistics(:total_run_queue_lengths)} #{q}")
EOF

printf '%-8s %7s %8s %8s %6s %8s %8s %6s %6s\n' time ws procs beam_mb runq store_q free_mb load steal
while true; do
  ws=$(ss -Htn state established '( sport = :4000 )' 2>/dev/null | wc -l)
  beam=$("$CONSOLE" "$EXPR" 2>/dev/null | tail -1)
  read -r procs mem runq storeq <<<"${beam:-- - - -}"
  free_mb=$(free -m | awk '/^Mem:/ {print $7}')
  load=$(cut -d' ' -f1 /proc/loadavg)
  steal=$(top -bn1 | awk -F',' '/Cpu\(s\)/ {for (i=1;i<=NF;i++) if ($i ~ / st/) {gsub(/[^0-9.]/,"",$i); print $i}}')
  printf '%-8s %7s %8s %8s %6s %8s %8s %6s %6s\n' "$(date +%T)" "$ws" "$procs" "$mem" "$runq" "$storeq" "$free_mb" "$load" "${steal:-?}"
  sleep "$INTERVAL"
done
