# Homelab

k3s homelab on HP ProDesk Mini PCs. Ansible provisioning, ArgoCD GitOps.

## Postmortems and design decisions

Eight writeups covering the failures and the decisions they forced. Each records the
evidence behind a choice rather than instructions to repeat it.

| Writeup | What it covers |
|---------|----------------|
| [DNS outage follow-ups](docs/archive/post-outage-followups.md) | The cluster lost DNS and nobody noticed for an hour. Six follow-ups, five closed: a dead-man's switch that sits outside the blast radius, CoreDNS HA, alert escalation, and two node faults found while investigating. |
| [Choosing Longhorn](docs/archive/longhorn-evaluation.md) | Why replicated block storage beat migrating the arrs to Postgres, and why doing nothing was a baseline worth arguing against. |
| [A drive idling at 61C](docs/archive/hdd-running-hot.md) | The 12TB disk ran 4C from its ceiling under no load. The fanless enclosure caused it, not the workload. |
| [Rack-mounting that drive](docs/archive/hdd-rack-mount.md) | The shuck-and-mount runbook, staged so each part could be ordered before the step that needed it. |
| [One server to 3-node HA](docs/archive/g6-migration.md) | Converting the control plane, and why worker-01 carries a label instead of a taint. |
| [worker-02 down for four hours](docs/audits/2026-08-17-node-failure-resilience.md) | The cluster survived because the right two nodes stayed up. The audit that followed found losing worker-01 instead would have been a full outage; several findings have since been fixed. |
| [Kernel 7.0.0-43 wedged Postgres](docs/archive/apparmor-stacked-peer-outage.md) | A power cut booted a kernel whose AppArmor denied in-container signals, and all four CNPG clusters stopped answering. Why the fix is our own containerd profile, and why it outlives the upstream fix. |
| [Socket LB broke Tailscale](docs/archive/socketlb-tailscale-outage.md) | Forwarded tailnet packets skipped Cilium's service translation, and remote access failed only when the subnet router shared a node with the VIP. |

Storage, secrets and alerting each carry their own README next to the manifests. The
[archive index](docs/archive/README.md) lists the shipped design specs behind each feature.

In-flight projects are tracked in [Linear](https://linear.app/nik-homelab) (team `HOM`), one
issue per step. The reasoning behind each stays in `docs/`.

## Stack

k3s + Cilium (VXLAN) + ArgoCD (GitOps) + Envoy Gateway + cert-manager + Infisical + Longhorn (replicated block storage) + CloudNativePG (Postgres) + Tailscale (in-cluster subnet router for remote access to services — not used for node SSH)

Apps keep state one of two ways. Anything that speaks Postgres and warrants it runs on a
CloudNativePG cluster (`platform/cloudnative-pg`) — Immich, Nextcloud, Infisical and Vaultwarden
each have a 3-instance cluster, where streaming replication rather than the volume provides
node-failure durability. Everything else keeps SQLite on a replicated Longhorn volume.
`.claude/commands/add-app.md` carries the decision rule for new apps.

Storage classes are chosen per volume, never by default. `longhorn` (`system/longhorn-system`)
holds anything stateful — SQLite config volumes and app trees — replicated twice, so losing a node
degrades a volume instead of taking it offline. `nfs` carries bulk data shared between pods, served
by the TrueNAS box at `192.168.30.144` from `/mnt/storage/data`. `local-path` remains the cluster
default, but only the CNPG clusters above use it: replicating again at the block layer would double
write amplification to solve a solved problem. See
[`system/longhorn-system/README.md`](system/longhorn-system/README.md) for the settings that fail
silently, the measured fsync cost, and the runbook for migrating a volume.

Application secrets come from a self-hosted Infisical (`system/infisical`), synced into
Kubernetes Secrets by its operator — see [`system/infisical/README.md`](system/infisical/README.md)
for the recovery runbook. sealed-secrets is still installed but now covers only the two
bootstrap values Infisical can't hold for itself.

Observability is kube-prometheus-stack (`system/monitoring-system`) plus Loki + Alloy for logs. Dependency updates are a self-hosted Renovate CronJob (`platform/renovate`) that opens PRs against this repo.

## Nodes

| Hostname | Hardware | CPU | RAM | Storage | Role | IP |
|----------|----------|-----|-----|---------|------|-----|
| worker-00 | HP ProDesk Mini G4 | i3-8100T (8th gen, 4C/4T) | 16GB | 128GB NVMe | k3s server + worker (schedulable) | 192.168.30.129 |
| worker-01 | HP ProDesk Mini G9 | i5-12500T (12th gen, 6C/12T) | 24GB | 512GB NVMe | k3s server + worker, Jellyfin (`homelab.io/media`), ingress announcer (`homelab.io/ingress`), no taint | 192.168.30.194 |
| worker-02 | HP ProDesk Mini G6 | i5-10500T (10th gen, 6C/12T) | 16GB | 256GB NVMe | k3s server + worker, failover ingress announcer (`homelab.io/ingress`) | 192.168.30.136 |

worker-01 is the largest node on every axis, and its iGPU is the strongest transcoder in the
cluster. worker-00 is the smallest (4 cores, no hyperthreading) and feels scheduling pressure first.

All 3 nodes are k3s server+worker (HA etcd control plane) and all 3 are normal scheduling
candidates. Only Jellyfin selects worker-01's `homelab.io/media=true` label, for hardware
transcoding; the node has no taint, so generic workloads use its spare capacity too. See
[`docs/archive/g6-migration.md`](docs/archive/g6-migration.md) for the migration details.

`homelab.io/ingress=true` marks the nodes that may answer ARP for `192.168.30.200` and the nodes
that run an Envoy proxy. Keep the two selectors identical: a proxy on the announcing node is what
preserves the client IP.

The 12TB drive that used to hang off worker-01 now sits in the NAS as one half of a ZFS mirror.
[`docs/nas-migration-checklist.md`](docs/nas-migration-checklist.md) records the cutover.

---

## Provisioning Nodes

See [`ansible/README.md`](ansible/README.md) for full setup: inventory, vault, and `just provision`. SSH access is over the LAN IP directly (`192.168.30.0/24`).

## Bootstrapping the Cluster

After nodes are provisioned and k3s is up, bootstrap Cilium, ArgoCD, and the root ApplicationSets:

```bash
just bootstrap-diff    # dry-run
just bootstrap         # applies bootstrap/helmfile.yaml
```

This installs, in order: Cilium (CNI), Gateway API CRDs, ArgoCD, and the root chart that generates ArgoCD `ApplicationSet`s for `system/`, `platform/`, and `apps/`. From there, ArgoCD auto-syncs everything else from `main`.

**Bootstrap charts do not auto-apply.** Everything in `bootstrap/` is helmfile, not ArgoCD, so
when Renovate bumps a version there and you merge it, the repo moves and the cluster does not —
run the matching recipe (`just bootstrap-cilium`, `just bootstrap-argocd`, …) to converge. For a
Cilium **minor** bump, follow [the upstream upgrade guide](https://docs.cilium.io/en/stable/operations/upgrade/):
run the preflight check first to pre-pull the image (pass `k8sServiceHost`/`k8sServicePort`, since
this cluster is kube-proxy-free), go to the latest patch of the current minor before jumping, and
watch `CiliumAgentDuplicate` while the DaemonSet rolls — see the comment at the top of
`bootstrap/values/cilium.yaml` for why that alert is the one to watch.

See `just --list` for the full set of commands (sealing secrets, wiring up media apps, etc.).

### Post-Bootstrap: Wire Media Apps

Once `apps/` (wave 3) has synced and Sonarr, Radarr, Lidarr, and Prowlarr show healthy in ArgoCD, run:

```bash
just wire-media
```

This sets Sonarr/Radarr/Lidarr root folders and wires Prowlarr → Sonarr/Radarr/Lidarr as linked applications, via each app's REST API. It's a **one-time step**, not a recurring operational task. The config it writes lives on each arr's Longhorn config volume (2 replicas), so it survives losing the node the pod was running on, and each arr's own backup covers it as a second layer; re-run it only after restoring from a backup with no config in it. Safe to re-run any time; it checks before it writes.

Three remaining steps stay manual (`just wire-media` prints these as a reminder when it finishes):
- **Jellyfin**: add TV (`/data/media/tv`), Movies (`/data/media/movies`), and Music (`/data/media/music`) libraries via `jellyfin.nik-homelab.dev` → Dashboard → Libraries.
- **Bazarr**: point it at Sonarr (`sonarr.sonarr.svc.cluster.local:8989`) and Radarr (`radarr.radarr.svc.cluster.local:7878`) via `bazarr.nik-homelab.dev` → Settings — Bazarr has no REST API for this, so it can't be scripted.
- **Lidarr**: `just tune-lidarr-quality` applies the FLAC quality thresholds and custom formats.

### Post-Bootstrap: Wire the Seedbox

Private-tracker grabs go to a remote seedbox; public grabs stay on the in-cluster qBittorrent behind gluetun. `just wire-seedbox` configures the arrs' download clients for that split, and `just sync-seedbox` triggers the rclone copy to NFS on demand (it also runs on a CronJob). See [`apps/rclone-seedbox/README.md`](apps/rclone-seedbox/README.md) for host details, seed reaping, and the no-shell debugging trick.

---

## OS Install

Ubuntu Server 26.04 LTS — installed manually from USB.

1. Download the Ubuntu 26.04 LTS Server minimal ISO
2. Flash to USB: `sudo dd if=ubuntu-26.04-live-server-amd64.iso of=/dev/rdiskN bs=1m status=progress`
3. Boot the node from USB (HP ProDesk: **F10** → select USB)
4. Follow the installer: set hostname, enable OpenSSH, skip snaps
5. Reboot, remove USB

---

## Repo Structure

```
apps/           # user-facing applications (arr stack, jellyfin, immich, nextcloud, vaultwarden, etc.)
platform/       # cluster platform services (sealed-secrets, tailscale, cloudnative-pg, renovate)
system/         # low-level cluster infrastructure (alloy, blackbox-exporter, cert-manager,
                #   coredns, descheduler, envoy-gateway, external-dns, infisical,
                #   infisical-operator, intel-gpu-plugin, kube-system, kured, loki,
                #   longhorn-system, metrics-server, monitoring-system, nfs-provisioner,
                #   node-feature-discovery, vpa)
bootstrap/      # one-time helmfile bootstrap (Cilium, ArgoCD, root ApplicationSet)
ansible/        # node provisioning (Ubuntu install, k3s setup) — see ansible/README.md
config/         # manifests rendered from templates by `just build-config` (gitignored)
opnsense/       # metrics script the firewall runs for Prometheus; the firewall itself is not managed here
secrets/        # registry.tsv for the two `just seal` rows; values are gitignored
docs/           # docs/audits/ current investigations, docs/archive/ shipped work kept for the "why"
```

[`docs/archive/`](docs/archive/README.md) holds write-ups for work that's already done — the G6 HA
migration, the 12TB drive's heat investigation, the 2026-07-28 DNS outage follow-ups. They explain
why the cluster is shaped the way it is; the repo itself is the source of truth for current state.

ArgoCD sync waves: `system` (wave 1) → `platform` (wave 2) → `apps` (wave 3). ArgoCD auto-syncs from `main` — merge to main = deploy.

The one exception is `system/coredns/`, which has no `app.yaml` on purpose so the stack
ApplicationSets skip it — its objects must land in `kube-system`, so a standalone Application in
`bootstrap/root/` deploys it instead. Adding an `app.yaml` there would create a second, competing
Application; see [`CLAUDE.md`](CLAUDE.md) for the detail.

See [`CLAUDE.md`](CLAUDE.md) for full conventions (adding an app, storage, secrets, networking).
