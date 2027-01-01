# Provisioning Helpers

This directory captures host automation for the Spark cluster.

- `addresses.txt` — canonical list of node IPs (first entry is the master, subsequent entries map to `spark-worker-<n>`).
- `scripts/configure-firewall.sh` — run-as-root helper that reads `addresses.txt`, rewrites `/etc/hosts`, and opens the firewall for each listed node. Cluster peers are added to the `trusted` firewalld zone (override with `FIREWALL_CLUSTER_ZONE`) so every port is reachable inside the cluster, while the default zone keeps external traffic locked down. Externally reachable ports (ResourceManager UI + scheduler and history UIs: `8088`, `8032`, `19888`, `18080` by default; override via `FIREWALL_PUBLIC_PORTS` / `FIREWALL_PUBLIC_ZONE`, legacy `FIREWALL_UI_*` still accepted) are exposed for administrators. When an address already belongs to another zone, the script now prompts before reassigning it; pass `--yes` or set `FIREWALL_ASSUME_YES=1` for unattended runs.
- `scripts/port-audit.sh` — reachability checker; by default it also consumes `addresses.txt`.
- `scripts/setup-ssh-node.sh` — installs your generated public key (and optionally the matching private key) for the `spark` user on a single host, can drop a shared known_hosts file, and can harden sshd for key-only auth.

To apply the helpers on a node:

```bash
sudo provisioning/scripts/configure-firewall.sh provisioning/addresses.txt
./provisioning/scripts/port-audit.sh --addresses-file provisioning/addresses.txt
sudo provisioning/scripts/setup-ssh-node.sh \
  --pubkey provisioning/keys/spark-cluster.pub \
  --private-key provisioning/keys/spark-cluster \
  --known-hosts provisioning/keys/spark-known_hosts \
  --disable-password
```
