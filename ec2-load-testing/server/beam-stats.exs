# One line of BEAM stats for monitor.sh, run on the node through
# deploy/console.sh (EC2) or k8s/console.sh (k3s), so both platforms report
# exactly the same numbers:
#
#   <processes> <memory MB> <run queue> <Counter.Store mailbox> <cluster size>
#
# Counter.Store may live on another node of the cluster.
store = :global.whereis_name(Counter.Store)

q =
  if is_pid(store) do
    case :erpc.call(node(store), Process, :info, [store, :message_queue_len], 2_000) do
      {:message_queue_len, n} -> n
      _ -> "?"
    end
  else
    "none"
  end

IO.puts(
  "#{:erlang.system_info(:process_count)} #{div(:erlang.memory(:total), 1_048_576)} " <>
    "#{:erlang.statistics(:total_run_queue_lengths)} #{q} #{length(Node.list()) + 1}"
)
