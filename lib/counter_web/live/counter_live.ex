defmodule CounterWeb.CounterLive do
  use CounterWeb, :live_view

  alias Counter.Store

  # The count lives in Counter.Store, a single process shared by every node in
  # the cluster. This LiveView only renders it and forwards clicks; updates
  # arrive over PubSub from whichever node made the change.

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      # Subscribe before reading so no update is missed in between.
      Store.subscribe()
      :net_kernel.monitor_nodes(true)
    end

    socket =
      socket
      |> assign(page_title: "Dashboard")
      |> assign_state(Store.get())
      |> assign_cluster()

    {:ok, socket}
  end

  @impl true
  def handle_event("increment", _params, socket), do: run(socket, &Store.increment/0)
  def handle_event("decrement", _params, socket), do: run(socket, &Store.decrement/0)
  def handle_event("reset", _params, socket), do: run(socket, &Store.reset/0)

  defp run(socket, action) do
    case action.() do
      :ok ->
        {:noreply, socket}

      :error ->
        {:noreply, put_flash(socket, :error, "The counter is moving to another node, try again.")}
    end
  end

  @impl true
  def handle_info({:counter_changed, %{point: point, changes: changes}}, socket) do
    socket =
      socket
      |> assign(count: point.value, changes: changes)
      |> assign_cluster()
      |> push_event("counter:point", point)

    {:noreply, socket}
  end

  # A new Store took over (e.g. after the owner node went down): redraw from it.
  def handle_info({:counter_state, state}, socket) do
    {:noreply, socket |> assign_state(state) |> assign_cluster()}
  end

  def handle_info({event, _node}, socket) when event in [:nodeup, :nodedown] do
    {:noreply, assign_cluster(socket)}
  end

  defp assign_state(socket, %{count: count, history: history}) do
    socket
    |> assign(count: count, changes: length(history) - 1)
    |> push_event("counter:history", %{points: Enum.reverse(history)})
  end

  defp assign_cluster(socket) do
    assign(socket,
      node: node(),
      nodes: Enum.sort([node() | Node.list()]),
      store_node: Store.owner_node()
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <h1 class="text-2xl font-semibold">Dashboard</h1>

      <div class="grid gap-4 md:grid-cols-3">
        <.counter_widget count={@count} />
        <.history_widget changes={@changes} />
        <.cluster_widget node={@node} nodes={@nodes} store_node={@store_node} />
      </div>
    </Layouts.app>
    """
  end

  attr :node, :atom, required: true
  attr :nodes, :list, required: true
  attr :store_node, :atom, default: nil

  defp cluster_widget(assigns) do
    ~H"""
    <section id="cluster" class="card bg-base-200 md:col-span-3">
      <div class="card-body">
        <div class="flex items-baseline justify-between">
          <h2 class="card-title">Cluster</h2>
          <span id="cluster-size" class="text-sm opacity-70">
            {length(@nodes)} {if length(@nodes) == 1, do: "node", else: "nodes"}
          </span>
        </div>

        <ul class="flex flex-wrap gap-2">
          <li :for={n <- @nodes} class={["badge badge-lg gap-1", n == @node && "badge-primary"]}>
            <span class="font-mono">{n}</span>
            <span :if={n == @node} class="text-xs">(this page)</span>
            <span :if={n == @store_node} class="text-xs">(holds counter)</span>
          </li>
        </ul>

        <p class="text-sm opacity-70">
          Served by <span id="current-node" class="font-mono">{@node}</span>
          · counter held by
          <span id="store-node" class="font-mono">{@store_node || "nobody (taking over…)"}</span>
        </p>
      </div>
    </section>
    """
  end

  attr :count, :integer, required: true

  defp counter_widget(assigns) do
    ~H"""
    <section class="card bg-base-200">
      <div class="card-body items-center gap-6">
        <h2 class="card-title self-start">Counter</h2>

        <p id="count" class="text-7xl font-bold tabular-nums flex justify-center">{@count}</p>

        <div class="flex gap-3">
          <button id="decrement" phx-click="decrement" class="btn btn-lg">−</button>
          <button id="reset" phx-click="reset" class="btn btn-lg btn-ghost">Reset</button>
          <button id="increment" phx-click="increment" class="btn btn-lg btn-primary">+</button>
        </div>
      </div>
    </section>
    """
  end

  attr :changes, :integer, required: true

  defp history_widget(assigns) do
    ~H"""
    <section class="card bg-base-200 md:col-span-2">
      <div class="card-body">
        <div class="flex items-baseline justify-between">
          <h2 class="card-title">History</h2>
          <span id="history-changes" class="text-sm opacity-70">{@changes} changes</span>
        </div>

        <div id="counter-chart" phx-hook="CounterChart" phx-update="ignore" class="h-72 w-full"></div>
      </div>
    </section>
    """
  end
end
