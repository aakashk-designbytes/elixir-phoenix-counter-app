import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/counter start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :counter, CounterWeb.Endpoint, server: true
end

config :counter, CounterWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

# Erlang distribution clustering via libcluster. CLUSTER_STRATEGY picks how
# nodes find each other:
#
#   * "epmd" (default, EC2/systemd): CLUSTER_HOSTS is a comma-separated list of
#     the full node names of every member, e.g.
#     "counter@10.0.1.10,counter@10.0.1.11". Listing the current node too is fine
#     (it is skipped). With CLUSTER_HOSTS unset, no clustering happens.
#   * "k8s_dns" (Kubernetes): CLUSTER_SERVICE is the DNS name of a headless
#     Service selecting the pods, e.g.
#     "counter-headless.counter.svc.cluster.local". Each pod must be named
#     counter@<pod IP> (RELEASE_NODE, see k8s/counter.yaml).
#
# Either way nodes need a shared cookie (RELEASE_COOKIE) and network access to
# EPMD (4369) and the distribution ports (see rel/vm.args.eex).
cluster_topologies =
  case System.get_env("CLUSTER_STRATEGY", "epmd") do
    "epmd" ->
      cluster_hosts =
        System.get_env("CLUSTER_HOSTS", "")
        |> String.split(",", trim: true)
        |> Enum.map(&(&1 |> String.trim() |> String.to_atom()))

      if cluster_hosts == [] do
        []
      else
        [
          counter: [
            strategy: Cluster.Strategy.Epmd,
            # Retry connecting every 5s so restarted nodes rejoin automatically.
            config: [hosts: cluster_hosts, timeout: 5_000]
          ]
        ]
      end

    "k8s_dns" ->
      service =
        System.get_env("CLUSTER_SERVICE") ||
          raise "CLUSTER_STRATEGY=k8s_dns needs CLUSTER_SERVICE (the headless Service's DNS name)"

      [
        counter: [
          strategy: Cluster.Strategy.Kubernetes.DNS,
          config: [service: service, application_name: "counter", polling_interval: 5_000]
        ]
      ]

    other ->
      raise "Unknown CLUSTER_STRATEGY #{inspect(other)}: use \"epmd\" or \"k8s_dns\""
  end

config :libcluster, topologies: cluster_topologies

if config_env() == :dev do
  # Reload browser tabs when matching files change.
  config :counter, CounterWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        # Static assets, except user uploads
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
        # Router, Controllers, LiveViews and LiveComponents
        ~r"lib/counter_web/router\.ex$"E,
        ~r"lib/counter_web/(controllers|live|components)/.*\.(ex|heex)$"E
      ]
    ]
end

if config_env() == :prod do
  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  config :counter, CounterWeb.Endpoint,
    # Served over plain HTTP via nginx on port 80 (EC2 public IP, no TLS yet).
    # Switch to `port: 443, scheme: "https"` once HTTPS is set up.
    url: [host: host, port: 80, scheme: "http"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  # Origins allowed to open the LiveView websocket. By default only PHX_HOST.
  # PHX_CHECK_ORIGIN (comma-separated, e.g. "//10.0.2.10,//3.106.1.2") allows
  # several, which Kubernetes needs: every pod shares one PHX_HOST, but browsers
  # and k6 reach the cluster through any node's address.
  case System.get_env("PHX_CHECK_ORIGIN", "") |> String.split(",", trim: true) do
    [] ->
      :ok

    origins ->
      config :counter, CounterWeb.Endpoint, check_origin: Enum.map(origins, &String.trim/1)
  end

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :counter, CounterWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :counter, CounterWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end
