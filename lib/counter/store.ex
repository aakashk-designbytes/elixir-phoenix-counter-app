defmodule Counter.Store do
  @moduledoc """
  The counter shared by every node in the cluster.

  Exactly one Store process runs in the whole cluster, registered under
  `{:global, Counter.Store}`. Every node starts this child: the first node to
  register the name owns the state. On the other nodes `start_link/1` starts a
  small watcher instead, which monitors the owner and exits when it goes away.
  The supervisor then restarts the child, which tries to register again, so
  another node takes over.

  If two nodes each start a Store before they are connected, `:global` resolves
  the name clash when they join by killing one of them; that node's supervisor
  restarts the child, which then becomes a watcher.

  Changes are broadcast on the `"counter"` PubSub topic, which reaches
  subscribers on every connected node:

    * `{:counter_changed, %{point: point, changes: n}}` after each change
    * `{:counter_state, state}` when a new Store takes over (state starts over),
      or locally when a node starts watching an existing Store

  State is kept in memory only: when the owner node goes down, the node that
  takes over starts counting from 0.
  """
  use GenServer

  @name {:global, __MODULE__}
  @topic "counter"

  # Oldest points are dropped once the history grows past this size.
  @max_history 500

  @type point :: %{time: integer(), value: integer()}
  @type state :: %{count: integer(), history: [point()]}

  def start_link(_opts) do
    # libcluster (started before us) has already connected to the other nodes,
    # but global names sync asynchronously. Wait for that, so a node joining a
    # running cluster finds the existing Store instead of starting a rival one
    # (which :global might keep, wiping the shared count).
    :ok = :global.sync()

    case GenServer.start_link(__MODULE__, :ok, name: @name) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, owner}} -> start_watcher(owner)
      other -> other
    end
  end

  # Linked to the supervisor; exits when the owner dies or becomes unreachable,
  # so the supervisor restarts this child and it tries to take over.
  #
  # On start it also resyncs LiveViews on this node with the owner's state, in
  # case this node had its own Store that lost a name clash when joining.
  defp start_watcher(owner) do
    pid =
      spawn_link(fn ->
        ref = Process.monitor(owner)

        case call(:get) do
          {:ok, state} ->
            Phoenix.PubSub.local_broadcast(Counter.PubSub, @topic, {:counter_state, state})

          :error ->
            :ok
        end

        receive do
          {:DOWN, ^ref, :process, _pid, reason} -> exit({:counter_store_down, reason})
        end
      end)

    {:ok, pid}
  end

  @doc "Subscribes the calling process to counter updates from any node."
  def subscribe, do: Phoenix.PubSub.subscribe(Counter.PubSub, @topic)

  @doc """
  Returns the current state, history newest-first. If the Store is unreachable
  (for example during a takeover), it returns a fresh state.
  """
  @spec get() :: state()
  def get do
    case call(:get) do
      {:ok, state} -> state
      :error -> initial_state()
    end
  end

  @doc """
  Returns the current count, or `:error` if the Store doesn't answer within
  `timeout` ms (no owner, takeover in progress, or a long message queue).
  """
  @spec count(timeout()) :: {:ok, integer()} | :error
  def count(timeout \\ 5_000) do
    case call(:get, timeout) do
      {:ok, state} -> {:ok, state.count}
      :error -> :error
    end
  end

  @spec increment() :: :ok | :error
  def increment, do: call({:add, 1})

  @spec decrement() :: :ok | :error
  def decrement, do: call({:add, -1})

  @spec reset() :: :ok | :error
  def reset, do: call(:reset)

  @doc "Resets to a fresh state with no history. Used by tests."
  @spec clear() :: :ok | :error
  def clear, do: call(:clear)

  @doc "The node currently holding the counter, or nil if there is none."
  @spec owner_node() :: node() | nil
  def owner_node do
    case :global.whereis_name(__MODULE__) do
      :undefined -> nil
      pid -> node(pid)
    end
  end

  defp call(msg, timeout \\ 5_000) do
    GenServer.call(@name, msg, timeout)
  catch
    :exit, _reason -> :error
  end

  ## Server

  @impl true
  def init(:ok) do
    state = initial_state()
    # Tell LiveViews on every node to redraw from this (fresh) state.
    broadcast({:counter_state, state})
    {:ok, state}
  end

  @impl true
  def handle_call(:get, _from, state), do: {:reply, {:ok, state}, state}

  def handle_call({:add, delta}, _from, state),
    do: {:reply, :ok, set_count(state, state.count + delta)}

  def handle_call(:reset, _from, state), do: {:reply, :ok, set_count(state, 0)}

  def handle_call(:clear, _from, _state), do: {:reply, :ok, initial_state()}

  # History is kept newest-first so recording a point is a cheap prepend.
  defp set_count(state, count) do
    point = point(count)
    history = Enum.take([point | state.history], @max_history)
    broadcast({:counter_changed, %{point: point, changes: length(history) - 1}})
    %{state | count: count, history: history}
  end

  defp initial_state, do: %{count: 0, history: [point(0)]}

  defp point(value), do: %{time: System.system_time(:millisecond), value: value}

  defp broadcast(message), do: Phoenix.PubSub.broadcast(Counter.PubSub, @topic, message)
end
