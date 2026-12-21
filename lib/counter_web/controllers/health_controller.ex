defmodule CounterWeb.HealthController do
  @moduledoc """
  `GET /health`: liveness/readiness for Kubernetes probes, and cluster status
  for `ec2-load-testing/recovery-probe.py` and `run-compare.sh`.

  Not `/healthz`: ingress-nginx answers that path itself (an empty 200) on its
  catch-all server, which is where our host-less Ingress lives on k8s.

  Always answers 200 while the endpoint is up, whatever the cluster's state, so
  a probe never restarts a pod because another node is down. By default it does
  not touch `Counter.Store` (only a local `:global` lookup), so a busy Store
  under load can't fail the probe. Pass `?count=1` to also read the count, with
  a 1 s timeout (`null` if the Store doesn't answer in time).
  """
  use CounterWeb, :controller

  alias Counter.Store

  def show(conn, params) do
    body = %{
      node: node(),
      nodes: Enum.sort([node() | Node.list()]),
      store_node: Store.owner_node()
    }

    body =
      if params["count"] in ["1", "true"] do
        Map.put(body, :count, count_or_nil())
      else
        body
      end

    json(conn, body)
  end

  defp count_or_nil do
    case Store.count(1_000) do
      {:ok, count} -> count
      :error -> nil
    end
  end
end
