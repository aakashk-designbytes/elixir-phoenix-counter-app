defmodule CounterWeb.CounterLiveTest do
  use CounterWeb.ConnCase

  import Phoenix.LiveViewTest

  # The counter is shared (Counter.Store), so start every test from a clean state.
  setup do
    :ok = Counter.Store.clear()
  end

  test "increments, decrements and resets the count", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/")
    assert html =~ "Counter"
    assert view |> element("#count") |> render() =~ "0"

    view |> element("#increment") |> render_click()
    view |> element("#increment") |> render_click()
    assert view |> element("#count") |> render() =~ "2"

    view |> element("#decrement") |> render_click()
    assert view |> element("#count") |> render() =~ "1"

    view |> element("#reset") |> render_click()
    assert view |> element("#count") |> render() =~ "0"
  end

  test "records each change in the history and pushes it to the chart", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    assert view |> element("#history-changes") |> render() =~ "0 changes"

    view |> element("#increment") |> render_click()
    assert_push_event view, "counter:point", %{value: 1}

    view |> element("#decrement") |> render_click()
    assert_push_event view, "counter:point", %{value: 0}

    assert view |> element("#history-changes") |> render() =~ "2 changes"
  end

  test "shares the count between all connected pages", %{conn: conn} do
    {:ok, view_a, _html} = live(conn, ~p"/")
    {:ok, view_b, _html} = live(build_conn(), ~p"/")

    view_a |> element("#increment") |> render_click()
    view_a |> element("#increment") |> render_click()

    assert_push_event view_b, "counter:point", %{value: 2}
    assert view_b |> element("#count") |> render() =~ "2"
    assert view_b |> element("#history-changes") |> render() =~ "2 changes"

    # A page opened later starts from the shared state, not from 0.
    {:ok, view_c, _html} = live(build_conn(), ~p"/")
    assert view_c |> element("#count") |> render() =~ "2"
  end

  test "shows which node serves the page and holds the counter", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert view |> element("#current-node") |> render() =~ to_string(node())
    assert view |> element("#store-node") |> render() =~ to_string(node())
    assert view |> element("#cluster-size") |> render() =~ "1 node"
  end
end
