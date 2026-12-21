# Running the Counter BEAM cluster on Kubernetes (k3s on EC2)

This runs the **same release and the same BEAM cluster** as `deploy/` does on EC2, but on Kubernetes. Its purpose is to benchmark the two platforms against each other: see [`ec2-load-testing/COMPARISON.md`](../ec2-load-testing/COMPARISON.md).

```
 k6 ──:80──▶ node 1: ingress-nginx (hostNetwork) ─▶ Service (Local) ─▶ pod counter@10.42.0.x ◀─┐
 k6 ──:80──▶ node 2: ingress-nginx (hostNetwork) ─▶ Service (Local) ─▶ pod counter@10.42.1.x ◀─┤ Erlang distribution
 k6 ──:80──▶ node 3: ingress-nginx (hostNetwork) ─▶ Service (Local) ─▶ pod counter@10.42.2.x ◀─┘ (flannel VXLAN)
```

How it maps to the EC2 setup:

| EC2 (`deploy/`) | k3s (`k8s/`) |
|---|---|
| one release per instance under systemd | one pod per node (required pod anti-affinity), no CPU/memory limits |
| nginx on :80 → `127.0.0.1:4000` | ingress-nginx on :80 (hostNetwork) → Service with `internalTrafficPolicy: Local`, so each node's nginx proxies only to its own pod |
| `tune-server.sh` | the same limits in `ingress-nginx.yaml`; kernel settings from `tune-server.sh --kernel-only` |
| libcluster `Epmd` + `CLUSTER_HOSTS` | libcluster `Kubernetes.DNS` + headless Service (`CLUSTER_STRATEGY=k8s_dns`) |
| node name `counter@<instance private IP>` | `counter@<pod IP>` (a new name after every restart) |
| `/etc/counter.env` | Secret `counter-secrets` + ConfigMap `counter-config` |
| `deploy/console.sh` | `k8s/console.sh` (on the node) |
| systemd restarts the BEAM after 5 s | the kubelet restarts the container (exponential back-off after repeated crashes) |

| File | Purpose |
|---|---|
| `../Dockerfile` | Image of the release (same versions as EC2: pin them, see the file) |
| `setup-k3s-node.sh` | Installs k3s 1.35 (server or agent) and the kernel settings |
| `build-and-load-image.sh` | Builds the image on your Mac and imports it into every node (no registry) |
| `deploy.sh` | Applies everything below with an image tag and waits for the rollout |
| `namespace.yaml`, `counter.yaml`, `ingress.yaml`, `ingress-nginx.yaml` | The manifests |
| `secret.example.yaml`, `config.example.yaml` | What to create by hand (never commit real values) |
| `console.sh` | Remote shell / one-off expression on the pod running on this node |
| `switch-platform.sh` | Switches a shared instance between EC2 (systemd) and k3s, see below |

> **ingress-nginx is archived.** The project stopped in March 2026. Its final release (chart 4.15.1, controller 1.15.1) supports Kubernetes up to 1.35, so k3s is pinned to 1.35. That's fine for a benchmark, but don't treat it as a production setup.

---

## 1. Launch 3 instances (or reuse the EC2 cluster's)

**You can reuse the EC2 cluster's 3 instances instead.** See [Reusing the EC2 cluster's instances](#reusing-the-ec2-clusters-instances) first, then continue at step 2.

Otherwise, use the **same instance type, AMI, VPC and subnet (AZ)** as the EC2 cluster you'll compare against, and the same subnet as the load generator. See "Same hardware" in `COMPARISON.md` for which type.

- **AMI:** Ubuntu Server 24.04 LTS (x86). k3s needs nothing else installed (no Erlang, nginx or Node).
- **Key pair:** `counter-key`
- **Security group:** a new one, e.g. `counter-k8s`. Inbound rules:

| Type | Port | Source | Why |
|---|---|---|---|
| SSH | 22 | My IP | |
| HTTP | 80 | `0.0.0.0/0` (or the load generator's SG) | ingress-nginx |
| Custom TCP | 6443 | **this same SG**, plus My IP if you run kubectl from your Mac | Kubernetes API |
| Custom UDP | 8472 | **this same SG** | flannel VXLAN (all pod traffic between nodes, including Erlang distribution) |
| Custom TCP | 10250 | **this same SG** | kubelet (logs, exec, metrics) |

EPMD and the distribution ports don't need opening: pods reach each other inside the VXLAN overlay. Write down each node's public and private IP.

### Reusing the EC2 cluster's instances

The same 3 instances can run both platforms, **one at a time**: systemd's nginx and ingress-nginx both need port 80, and running both would share the CPU anyway. This is the fairest setup: both platforms are measured on exactly the same machines, so differences between instances (CPU model, neighbours on the host) drop out.

- **Instance size.** k3s needs about 0.5–0.8 GB on the server node and 0.3 GB on the agents, on top of the BEAM. On the current `t3.small` (2 GB) that squeezes the app. Upsizing changes both platforms equally, so the comparison stays fair: stop each instance, *Actions → Instance settings → Change instance type* (e.g. `c7i.large`), start it. The Elastic IPs and private IPs stay the same, so `/etc/counter.env` needs no changes. See "Same hardware" in `COMPARISON.md`.
- **Security group.** Add the 6443, 8472/udp and 10250 rules from the table above to the EC2 cluster's existing security group. Their source is that same group.
- **Install.** Follow steps 2–5 as written. `setup-k3s-node.sh` notices the EC2 deployment, then stops and disables `counter` and `nginx` before installing. The `deploy/` files, `/etc/counter.env` and `/opt/counter` aren't touched.
- **Switching.** Run this on all 3 nodes:

  ```bash
  cd ~/counter && sudo ./k8s/switch-platform.sh ec2    # or k8s
  ```

  It enables one platform, disables the other and reboots. The reboot clears the containers, iptables rules, flannel interface and kernel settings k3s leaves behind, so every run starts from a freshly booted machine. After switching to k8s, the pods come back on their own within a minute or two. `./k8s/switch-platform.sh status` shows what's running.
- **Guard.** `run-compare.sh` refuses to start if a node runs the wrong platform, or both.
- **Node names.** The k3s server must be first in `K8S_NODES` (see `COMPARISON.md`), so install the server on the node you list first.

## 2. Copy the repo and install k3s

On your Mac:

```bash
./deploy/sync.sh <NODE1_PUBLIC_IP> <NODE2_PUBLIC_IP> <NODE3_PUBLIC_IP>
```

On node 1 (the server; the public IP is only needed for kubectl from your Mac):

```bash
cd ~/counter && sudo ./k8s/setup-k3s-node.sh server <NODE1_PUBLIC_IP>
```

It ends by printing the agent command. Run it on nodes 2 and 3:

```bash
cd ~/counter && sudo ./k8s/setup-k3s-node.sh agent <NODE1_PRIVATE_IP> <TOKEN>
```

Check on node 1: `kubectl get nodes -o wide` shows 3 `Ready` nodes. (The server's kubeconfig is world-readable, so `kubectl` works as `ubuntu` there.)

Optional, kubectl from your Mac: the server prints the two commands. All `kubectl` commands below work from either place.

## 3. Build and load the image (on your Mac)

Commit first, so the image and the EC2 build are the same commit. Docker Desktop must be running.

```bash
./k8s/build-and-load-image.sh <NODE1_PUBLIC_IP> <NODE2_PUBLIC_IP> <NODE3_PUBLIC_IP>
# ... Done. Deploy it with:  ./k8s/deploy.sh 1a2b3c4
```

## 4. Create the Secret and ConfigMap (once)

```bash
kubectl apply -f k8s/namespace.yaml

kubectl -n counter create secret generic counter-secrets \
  --from-literal=SECRET_KEY_BASE="$(openssl rand -base64 48)" \
  --from-literal=RELEASE_COOKIE="$(openssl rand -hex 32)"

# Every address a browser or k6 may use, as the websocket Origin.
kubectl -n counter create configmap counter-config \
  --from-literal=PHX_HOST=<NODE1_PUBLIC_IP> \
  --from-literal=PHX_CHECK_ORIGIN=//<N1_PRIVATE>,//<N2_PRIVATE>,//<N3_PRIVATE>,//<N1_PUBLIC>,//<N2_PUBLIC>,//<N3_PUBLIC>
```

To change the ConfigMap later, delete it, create it again, then run `kubectl -n counter rollout restart deployment/counter`.

## 5. Deploy

```bash
./k8s/deploy.sh <TAG>
```

The first run also installs ingress-nginx, which takes a minute or two. It ends with one `counter` pod per node, all `Running` and `1/1`.

## 6. Verify the cluster

**a) The BEAM nodes see each other.** On any node:

```bash
cd ~/counter && ./k8s/console.sh 'IO.inspect({node(), Node.list()})'
# {:"counter@10.42.0.12", [:"counter@10.42.1.9", :"counter@10.42.2.7"]}
```

**b) Every node routes to its own pod, and they share one Store.** From the load generator, or any node:

```bash
for ip in <N1_PRIVATE> <N2_PRIVATE> <N3_PRIVATE>; do curl -s http://$ip/healthz?count=1; echo; done
```

Each answer's `node` is a different pod (the one on that node: `kubectl -n counter get pods -o wide`). `store_node` and `count` are the same in all three.

**c) Takeover:** delete the pod that holds the Store (`store_node`):

```bash
kubectl -n counter delete pod <pod on that node>
```

Within a few seconds another pod holds the Store (count back to 0, as on EC2). The replacement pod starts on the same node and joins the cluster under a new name.

**d) In a browser:** `http://<any node's public IP>`. The Cluster card lists 3 nodes.

**e) Smoke test** from the load generator, with the same TARGETS format as on EC2 (`PRIVATE_IP|PUBLIC_IP`, one per node):

```bash
k6 run -e TARGETS='<N1_PRIVATE>|<N1_PUBLIC>,<N2_PRIVATE>|<N2_PUBLIC>,<N3_PRIVATE>|<N3_PUBLIC>' -e PROFILE=smoke counter-liveview.js
```

## Redeploying after code changes

```bash
git commit -am "..."
./k8s/build-and-load-image.sh <N1> <N2> <N3>   # on your Mac
./k8s/deploy.sh <NEW_TAG>                      # rolls the pods one at a time
```

## Troubleshooting

| Symptom | Fix |
|---|---|
| Pod `ErrImageNeverPull` | The image isn't on that node. Run `build-and-load-image.sh` with every node's IP and check the tag. Run `sudo k3s ctr images ls \| grep counter` on the node |
| Pod `Pending`, `didn't match pod anti-affinity rules` | More replicas than nodes. One pod per node is intended |
| `Node.list()` is `[]` | DNS strategy: check `kubectl -n counter get endpoints counter-headless` lists every pod IP, and that UDP 8472 is open between the nodes (security group). Run `kubectl -n counter logs <pod> \| grep libcluster` |
| `CLUSTER_STRATEGY=k8s_dns needs CLUSTER_SERVICE` in the logs | The env var is missing from `counter.yaml` |
| `curl http://<node>/` returns 503 | That node's pod isn't Ready (`internalTrafficPolicy: Local` never sends traffic to another node). Check `kubectl -n counter get pods -o wide` |
| `curl` connection refused on :80 | ingress-nginx isn't running on that node: `kubectl -n ingress-nginx get pods -o wide` |
| k6 `lv_join_failed`, reason `ws_closed_before_join` | The Origin isn't in `PHX_CHECK_ORIGIN` (or doesn't equal `PHX_HOST`). See step 4 |
| `console.sh`: `No running counter container` | No pod on this node right now (restarting, or scaled down) |

## Tearing down

Terminate the three instances (EC2 → Instances → Terminate), then delete the `counter-k8s` security group. Nothing else is created outside them. To keep them but remove k3s: `sudo /usr/local/bin/k3s-uninstall.sh` (server) or `sudo /usr/local/bin/k3s-agent-uninstall.sh` (agents).

**On reused EC2 instances:** run `sudo ./k8s/switch-platform.sh ec2` on each node, then the uninstall command above once it's back up. Remove the 6443, 8472/udp and 10250 rules from the security group. Change the instance type back if you upsized for the benchmark.
