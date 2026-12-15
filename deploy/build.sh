#!/usr/bin/env bash
# Build the production release on the EC2 instance and install it to /opt/counter.
# Run from the project root on the server:  ./deploy/build.sh
# Then restart the service:                 sudo systemctl restart counter
set -euo pipefail

cd "$(dirname "$0")/.."

export MIX_ENV=prod

mix local.hex --force --if-missing
mix local.rebar --force --if-missing

mix deps.get --only prod
npm install --prefix assets
mix compile
mix assets.setup
mix assets.deploy
mix release --overwrite

sudo mkdir -p /opt/counter
sudo rsync -a --delete _build/prod/rel/counter/ /opt/counter/
sudo mkdir -p /opt/counter/tmp
sudo chown -R "$(id -un)":"$(id -gn)" /opt/counter

echo "Release installed to /opt/counter. Restart with: sudo systemctl restart counter"
