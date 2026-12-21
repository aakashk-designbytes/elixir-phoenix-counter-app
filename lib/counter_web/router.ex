defmodule CounterWeb.Router do
  use CounterWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {CounterWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  scope "/", CounterWeb do
    pipe_through :browser

    live "/", CounterLive
  end

  # Health and cluster status, for Kubernetes probes and the recovery probe
  # used in load tests. Outside the :browser pipeline: no session or CSRF.
  scope "/", CounterWeb do
    pipe_through :api

    get "/healthz", HealthController, :show
  end
end
