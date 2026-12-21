# Deploying Counter to AWS EC2

The app runs as an Elixir release under systemd and listens on `127.0.0.1:4000`. nginx serves it on port 80, using the instance's Elastic IP over plain HTTP.

```
Browser ──HTTP:80──▶ nginx ──▶ 127.0.0.1:4000 (Phoenix release, systemd "counter")
```

Files in this folder:

| File | Purpose | Installed to |
|---|---|---|
| `counter.service` | systemd unit | `/etc/systemd/system/counter.service` |
| `nginx-counter.conf` | reverse proxy, with websocket support for LiveView | `/etc/nginx/sites-available/counter` |
| `build.sh` | builds the release and installs it | `/opt/counter` |
| `console.sh` | remote IEx shell / one-off commands on the running node | (run from `~/counter`) |

To run several instances as one BEAM cluster, see [Clustering](#clustering-multiple-ec2-instances-with-erlang-distribution). To run the same cluster on Kubernetes (k3s) instead, see [`k8s/README.md`](../k8s/README.md).

---

## 1. Launch the EC2 instance (AWS Console → EC2 → Launch instance)

- **AMI:** Ubuntu Server 24.04 LTS, 64-bit **x86**
- **Instance type:** `t3.small` (2 GB RAM). A `t3.micro` also works if you add swap (step 3).
- **Key pair:** create one and download the `.pem`, then run `chmod 400 ~/Downloads/counter-key.pem` on your Mac.
- **Security group, inbound rules:**
  - SSH, TCP 22, source **My IP**
  - HTTP, TCP 80, source `0.0.0.0/0`
  - (Don't open 4000. nginx proxies to it locally.)
- **Storage:** 20 GB gp3

Then allocate a static IP: **EC2 → Elastic IPs → Allocate Elastic IP address → Actions → Associate** it with the instance. The steps below call it `<ELASTIC_IP>`.

## 2. SSH in

```bash
ssh -i ~/Downloads/counter-key.pem ubuntu@<ELASTIC_IP>
```

## 3. Install system packages (on EC2)

```bash
sudo apt update && sudo apt upgrade -y
sudo apt install -y build-essential autoconf m4 libncurses-dev libssl-dev \
  libgl1-mesa-dev libglu1-mesa-dev libpng-dev libssh-dev unixodbc-dev \
  xsltproc fop libxml2-utils git curl unzip nginx rsync nodejs npm

# Recommended: add 2 GB of swap so the Erlang compile doesn't run out of memory
sudo fallocate -l 2G /swapfile && sudo chmod 600 /swapfile
sudo mkswap /swapfile && sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
```

## 4. Install Erlang and Elixir with mise (on EC2)

```bash
curl https://mise.run | sh
echo 'eval "$(~/.local/bin/mise activate bash)"' >> ~/.bashrc
source ~/.bashrc

# Erlang compiles from source and takes about 10–20 minutes
mise use -g erlang@28 elixir@1.19-otp-28
elixir --version
```

The project requires Elixir `~> 1.17`. To match your local versions (Elixir 1.20 / OTP 29) instead, check `mise ls-remote elixir` and use those.

## 5. Copy the code to the server (on your Mac, from the project root)

```bash
./deploy/sync.sh <ELASTIC_IP>
```

This sends only the files git tracks, so commit any new file first. The script uses the key at `~/.ssh/counter-key.pem`; for a different key, run `KEY=/path/to/key.pem ./deploy/sync.sh <ELASTIC_IP>`.

<details><summary>Plain rsync, without the script</summary>

```bash
git ls-files | rsync -avz --files-from=- \
  -e "ssh -i ~/.ssh/counter-key.pem" \
  ./ ubuntu@<ELASTIC_IP>:~/counter/
```

Check the destination is exactly `ubuntu@IP:~/counter/`, with no space or `/` before the `:`. Otherwise rsync writes to a local folder instead of the server.
</details>

## 6. Build and install the release (on EC2)

```bash
cd ~/counter
chmod +x deploy/build.sh
./deploy/build.sh
```

This runs `mix deps.get`, `npm install`, `mix assets.deploy` and `mix release`, then copies the release to `/opt/counter`.

## 7. Create the environment / secrets file (on EC2)

Generate a secret key:

```bash
cd ~/counter && MIX_ENV=prod mix phx.gen.secret
```

Create `/etc/counter.env` with `sudo nano /etc/counter.env`:

```
SECRET_KEY_BASE=<paste the generated secret>
PHX_HOST=<ELASTIC_IP>
PORT=4000
```

Lock it down:

```bash
sudo chmod 600 /etc/counter.env
```

`PHX_HOST` must match the address you type in the browser. Otherwise the LiveView websocket is rejected by `check_origin`.

## 8. Start the app as a systemd service (on EC2)

```bash
sudo cp ~/counter/deploy/counter.service /etc/systemd/system/counter.service
sudo systemctl daemon-reload
sudo systemctl enable --now counter
sudo systemctl status counter

curl -I http://localhost:4000    # expect HTTP/1.1 200 OK
journalctl -u counter -f         # follow the logs
```

## 9. Configure nginx on port 80 (on EC2)

```bash
sudo cp ~/counter/deploy/nginx-counter.conf /etc/nginx/sites-available/counter
sudo ln -sf /etc/nginx/sites-available/counter /etc/nginx/sites-enabled/counter
sudo rm -f /etc/nginx/sites-enabled/default
sudo nginx -t && sudo systemctl reload nginx
```

## 10. Open it

Visit **http://<ELASTIC_IP>** and click the counter. In DevTools → Network → WS, `/live/websocket` should show status 101 (connected).

---

## Redeploying after code changes

```bash
# On your Mac
git commit -am "..."   # sync.sh sends only committed files (new files must be added first)
./deploy/sync.sh <ELASTIC_IP>

# On EC2
cd ~/counter && ./deploy/build.sh && sudo systemctl restart counter
```

## Troubleshooting

| Symptom | Fix |
|---|---|
| `502 Bad Gateway` | The app isn't running. Check `sudo systemctl status counter` and `journalctl -u counter -n 100`. |
| `SECRET_KEY_BASE is missing` in the logs | `/etc/counter.env` is missing or has a typo. Run `sudo systemctl restart counter` after fixing it. |
| Page loads but the counter doesn't respond or keeps reconnecting | `PHX_HOST` doesn't match the browser URL, or the nginx websocket headers are missing. |
| Site doesn't load at all | Check the security group allows port 80, and use `http://`, not `https://`. |
| Erlang build killed / out of memory | Add swap (step 3) or use a larger instance. |

## Clustering multiple EC2 instances with Erlang distribution

Each instance runs the same release. The nodes connect to each other with Erlang distribution and act as one cluster:

```
 Browser ─▶ http://<IP1> ─▶ nginx ─▶ counter@10.0.1.10 ◀──┐
                                          ▲               │  Erlang distribution
                                          │ EPMD 4369     │  (private IPs, shared cookie)
                                          ▼ + 9100–9105   │
 Browser ─▶ http://<IP2> ─▶ nginx ─▶ counter@10.0.1.11 ◀──┘
```

How it fits together:

- **Node names:** `rel/env.sh.eex` names each node `counter@<private IP>`, with long names (`RELEASE_DISTRIBUTION=name`).
- **Discovery:** [libcluster](https://hexdocs.pm/libcluster) connects to every node listed in `CLUSTER_HOSTS`, and retries every 5 s so restarted nodes rejoin.
- **Cookie:** every node must use the same `RELEASE_COOKIE`, or they refuse to connect.
- **Ports:** `rel/vm.args.eex` pins distribution to TCP 9100–9105. EPMD, the node-name lookup service, listens on 4369.
- **Shared counter:** `Counter.Store` is a single process for the whole cluster, registered with `:global`. Clicks on any node update it, and changes reach every node over `Phoenix.PubSub`. If the node holding it goes down, another node takes over, starting again from 0.

### 1. Open the cluster ports between the nodes only

EC2 → Security Groups → the group your instances use → **Edit inbound rules → Add rule** (twice):

| Type | Port range | Source |
|---|---|---|
| Custom TCP | `4369` | **this same security group** (pick its `sg-…` id) |
| Custom TCP | `9100-9105` | **this same security group** |

> ⚠️ **Never use `0.0.0.0/0` for these.** Anyone who can reach them and knows the cookie can run any code on your servers. Using the security group as the source lets only your own instances in.

### 2. Create an image of node 1

Node 1 already has Erlang, Elixir, Node and nginx installed, so copying it saves the 20-minute Erlang build:

EC2 → Instances → select node 1 → **Actions → Image and templates → Create image** (name it e.g. `counter-node`). Wait until **AMIs** shows it as *Available*.

### 3. Launch the other nodes from that image

EC2 → AMIs → `counter-node` → **Launch instance from AMI**:

- **Instance type:** `t3.small`
- **Key pair:** the same `counter-key`
- **Network settings → Edit:** the same VPC, and preferably the same subnet. Select the **existing security group** from step 1.
- Launch 1 or 2 more, then give each one an Elastic IP (EC2 → Elastic IPs → Allocate → Associate).

Write down every node's **private IPv4 address** (on the instance's details page, or run `hostname -I` on it). Example:

| Node | Elastic (public) IP | Private IP | Node name |
|---|---|---|---|
| node 1 | 3.106.145.118 | 10.0.1.10 | `counter@10.0.1.10` |
| node 2 | 3.106.x.x | 10.0.1.11 | `counter@10.0.1.11` |

### 4. Create one shared cookie (once, on your Mac)

```bash
openssl rand -hex 32
```

### 5. Deploy the code to every node

On your Mac, pass every node's public IP:

```bash
./deploy/sync.sh <NODE1_PUBLIC_IP> <NODE2_PUBLIC_IP>
```

Then on each node:

```bash
cd ~/counter && ./deploy/build.sh
```

### 6. Configure `/etc/counter.env` on every node

`sudo nano /etc/counter.env`:

```
SECRET_KEY_BASE=<same value on all nodes>
PHX_HOST=<THIS node's Elastic IP>
PORT=4000
RELEASE_COOKIE=<the cookie from step 4, same on all nodes>
CLUSTER_HOSTS=counter@10.0.1.10,counter@10.0.1.11
```

- `CLUSTER_HOSTS` is identical on every node and lists **all** nodes, including the node itself. Use private IPs.
- `PHX_HOST` is different on each node: it's the address you type in the browser for that node.
- Use the same `SECRET_KEY_BASE` everywhere, so a session made by one node is valid on the others.

Let the `ubuntu` user read the file (`deploy/console.sh` needs the cookie):

```bash
sudo chown root:ubuntu /etc/counter.env && sudo chmod 640 /etc/counter.env
```

### 7. Restart every node and watch it join

```bash
sudo systemctl restart counter
journalctl -u counter -n 50 --no-pager | grep libcluster
# [libcluster:counter] connected to :"counter@10.0.1.11"
```

If node 2 is a fresh launch from the image, systemd and nginx are already set up. If not, repeat single-node steps 8–9 on it.

### 8. Verify the cluster

**a) The nodes see each other** (on any node):

```bash
cd ~/counter
./deploy/console.sh 'IO.inspect({node(), Node.list()})'
# {:"counter@10.0.1.10", [:"counter@10.0.1.11"]}
```

**b) Exactly one shared counter.** Run this on every node; the answer must be the same everywhere:

```bash
./deploy/console.sh 'IO.inspect(Counter.Store.owner_node())'
```

**c) State is shared across nodes.** Change it on one node and read it on another:

```bash
# on node 1
./deploy/console.sh 'Counter.Store.increment()'
# on node 2
./deploy/console.sh 'IO.inspect(Counter.Store.get().count)'
```

**d) In the browser:** open `http://<IP1>` and `http://<IP2>` side by side.

- Click **+** in one window, and both counters and charts update instantly.
- The **Cluster** card lists every node, marks which node served the page, and shows which node holds the counter.

**e) Node failure and recovery:**

```bash
# on node 2
sudo systemctl stop counter
```

- Node 1's Cluster card drops to 1 node.
- If node 2 held the counter, node 1 takes over within a second, and the count restarts at 0.

```bash
sudo systemctl start counter
```

- Node 2 rejoins automatically within a few seconds, and the existing count is kept.

**f) Interactive shell on a node:**

```bash
./deploy/console.sh
iex> Node.list()
iex> :rpc.call(:"counter@10.0.1.11", System, :schedulers_online, [])  # run code on another node
iex> Node.ping(:"counter@10.0.1.11")                                  # :pong = reachable
```

Leave with **Ctrl+C twice**. Don't call `System.stop()` there: it stops the server.

### Adding another node later

1. Launch it from the AMI (step 3) and deploy the code (step 5).
2. Add its `counter@<private IP>` to `CLUSTER_HOSTS` on **every** node.
3. Run `sudo systemctl restart counter` on each node, one at a time.

### Cluster troubleshooting

| Symptom | Fix |
|---|---|
| `Node.list()` is `[]` and the logs say nothing | Check `CLUSTER_HOSTS` matches each node's real name exactly. Run `./deploy/console.sh 'IO.inspect(node())'` on each node to see it. |
| Logs show `Connection attempt from node … rejected`, or `console.sh` fails with `:noconnection` | Cookies differ. Make `RELEASE_COOKIE` identical everywhere and restart. |
| `Node.ping/1` returns `:pang` with the same cookie | The security group is blocking 4369 or 9100–9105. Run `nc -zv 10.0.1.11 4369` from the other node to check. |
| Node names end in `@127.0.0.1` | `hostname -I` returned nothing. Set `RELEASE_NODE=counter@<private IP>` in `/etc/counter.env`. |
| Clicks show "The counter is moving to another node" | A takeover is in progress after a node went down. Try again in a second. |

## Load testing

To see how the app behaves with up to ~10,000 connected users, use the k6 test in [`ec2-load-testing/`](../ec2-load-testing/README.md). It starts with a cost section, which matters on the free tier.

First, raise the limits on every app node. Otherwise nginx refuses connections at about 700 users:

```bash
cd ~/counter && sudo ./ec2-load-testing/server/tune-server.sh   # `... revert` to undo
```

While a test runs, `./ec2-load-testing/server/monitor.sh` prints the node's connection count, BEAM memory, run queue and `Counter.Store` backlog.

## Later: adding a domain and HTTPS

1. Point a DNS **A record** for your domain at the Elastic IP, and open port 443 in the security group.
2. Run `sudo apt install -y certbot python3-certbot-nginx`, then `sudo certbot --nginx -d yourdomain.com`.
3. In `config/prod.exs`, uncomment the `force_ssl` block. In `config/runtime.exs`, set `url: [host: host, port: 443, scheme: "https"]`.
4. Set `PHX_HOST=yourdomain.com` in `/etc/counter.env`, then redeploy.
