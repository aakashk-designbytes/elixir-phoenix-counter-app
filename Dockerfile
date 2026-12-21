# Container image of the Counter release, for running the BEAM cluster on
# Kubernetes (see k8s/README.md). It builds the same release as
# deploy/build.sh does on EC2.
#
# For a fair EC2 vs Kubernetes comparison, pin the same versions EC2 runs
# (check with `elixir --version` on an EC2 node) and override if they differ:
#
#   docker buildx build --platform linux/amd64 \
#     --build-arg ELIXIR_VERSION=1.19.7 --build-arg OTP_VERSION=28.5.0.10 \
#     -t counter:dev .
#
# Images: https://hub.docker.com/r/hexpm/elixir/tags
ARG ELIXIR_VERSION=1.19.7
ARG OTP_VERSION=28.5.0.10
ARG DEBIAN_VERSION=bookworm-20261218-slim

ARG BUILDER_IMAGE="docker.io/hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION}"
ARG RUNNER_IMAGE="docker.io/debian:${DEBIAN_VERSION}"

# ---------- build ----------
FROM ${BUILDER_IMAGE} AS builder

# git: heroicons/daisyui are git deps. nodejs/npm: assets/package.json (amcharts).
RUN apt-get update \
  && apt-get install -y --no-install-recommends build-essential git ca-certificates curl nodejs npm \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /app
ENV MIX_ENV=prod
# Building linux/amd64 on an arm64 Mac runs this stage under QEMU, where the
# BEAM's JIT crashes at boot (user_drv / prim_tty "nouser"). Single-mapped JIT
# memory works under QEMU. Build stage only: the runtime image runs natively on
# the x86 nodes, with the same JIT settings as the EC2 release.
ENV ERL_FLAGS="+JMsingle true"

RUN mix local.hex --force && mix local.rebar --force

# Dependencies first, so code changes don't refetch them.
COPY mix.exs mix.lock ./
RUN mix deps.get --only $MIX_ENV
RUN mkdir config
COPY config/config.exs config/${MIX_ENV}.exs config/
RUN mix deps.compile

COPY assets/package.json assets/package-lock.json assets/
RUN npm ci --prefix assets

COPY priv priv
COPY lib lib
COPY assets assets
COPY rel rel
COPY config/runtime.exs config/

# Same order as deploy/build.sh: compile before assets (colocated hooks).
RUN mix compile
RUN mix assets.setup
RUN mix assets.deploy
RUN mix release

# ---------- run ----------
FROM ${RUNNER_IMAGE}

RUN apt-get update \
  && apt-get install -y --no-install-recommends libstdc++6 openssl libncurses6 locales ca-certificates \
  && rm -rf /var/lib/apt/lists/* \
  && sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && locale-gen

ENV LANG=en_US.UTF-8 LANGUAGE=en_US:en LC_ALL=en_US.UTF-8
ENV MIX_ENV=prod

WORKDIR /app
RUN chown nobody /app
COPY --from=builder --chown=nobody:root /app/_build/prod/rel/counter ./

USER nobody

# 4000 HTTP, 4369 EPMD, 9100-9105 Erlang distribution (rel/vm.args.eex)
EXPOSE 4000 4369 9100-9105

# bin/server sets PHX_SERVER=true and starts the release.
CMD ["/app/bin/server"]
