defmodule CounterWeb.HealthControllerTest do
  use CounterWeb.ConnCase

  test "GET /healthz reports this node and the Store owner", %{conn: conn} do
    body = conn |> get(~p"/healthz") |> json_response(200)

    assert body["node"] == Atom.to_string(node())
    assert body["nodes"] == [Atom.to_string(node())]
    assert body["store_node"] == Atom.to_string(node())
    refute Map.has_key?(body, "count")
  end

  test "GET /healthz?count=1 includes the current count", %{conn: conn} do
    :ok = Counter.Store.clear()
    :ok = Counter.Store.increment()

    body = conn |> get(~p"/healthz?count=1") |> json_response(200)

    assert body["count"] == 1
  end
end
