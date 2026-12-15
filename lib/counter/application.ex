defmodule Counter.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      CounterWeb.Telemetry,
      # Connects this node to the others listed in CLUSTER_HOSTS (see config/runtime.exs)
      {Cluster.Supervisor,
       [Application.get_env(:libcluster, :topologies, []), [name: Counter.ClusterSupervisor]]},
      {Phoenix.PubSub, name: Counter.PubSub},
      # The counter shared by the whole cluster (one process, registered globally)
      Counter.Store,
      # Start to serve requests, typically the last entry
      CounterWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Counter.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    CounterWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
