# Postmortem: kernel 7.0.0-43 wedged every Postgres cluster

A power cut on 2026-11-16 (UTC) rebooted all three nodes into kernel 7.0.0-43, and all four CNPG
clusters (Immich, Infisical, Nextcloud, Vaultwarden) stopped serving. AppArmor under the new kernel
denied signals between processes in the same container, and Postgres depends on those signals to
wake its own workers.

The fix is our own copy of containerd's AppArmor profile, loaded by Ansible. **Keep it after k3s
ships a containerd with the upstream fix**: upstream covers one of the two peers we need, not both.

## Impact

- Vaultwarden, Infisical, Immich and Nextcloud unusable from the reboot until the kernel pin the
  same evening.
- FlareSolverr leaked browsers from the same cause until 11-19 (see "A second peer").

## Timeline

| When (Pacific) | Event |
|---|---|
| 11-11 to 11-12 | unattended-upgrades installs 7.0.0-43 on every node. Nothing reboots into it. |
| 11-15 evening | Power cut. All nodes boot 7.0.0-43. Every CNPG cluster wedges. |
| 11-15 19:10 | #373 pins GRUB to 7.0.0-34. All clusters return to 3/3 with 0 denials. |
| 11-16 09:09 | #376 loads a patched containerd profile. A trial boot of worker-02 into 7.0.0-43 logs 0 denials, so the pin comes out. |
| 11-16 | #375 adds `AppArmorSignalDenials`; #377 adds kured, gated on any firing alert. |
| 11-17 | #394 re-arms kured when a node runs an older kernel than the newest installed. |
| 11-19 16:08 | #410 adds the chromium peer after FlareSolverr OOMs. |

## Cause

Ubuntu sets `kernel.apparmor_restrict_unprivileged_unconfined=1`. When runc moves a container
process into `cri-containerd.apparmor.d`, the kernel stacks the profile with `unconfined` instead,
giving the label `cri-containerd.apparmor.d//&unconfined`. Earlier kernels did the stacking too;
7.0.0-43 started enforcing the stacked label as a separate peer.

containerd's default profile allows signals only to the plain name `cri-containerd.apparmor.d`.
Under 7.0.0-43 a process sending `kill` to its neighbour in the same container got `EACCES`: about
4,000 denials per node per boot, against 0 to 17 under 7.0.0-34.

Postgres 18 wakes its I/O workers and the postmaster with signals (SIGURG for latches). Those
wakeups failed silently:

- The first connection after startup queued a `pg_authid` read for an I/O worker that never woke.
  The next 99 connections waited behind it until `max_connections` ran out.
- Replicas never opened for reads or started streaming, because the startup process could not
  signal the postmaster.

Upstream tracks this as containerd#14485, fixed by containerd#14487 (merged 2026-11-16).

## Fix

`ansible/roles/common` installs containerd 2.3.7's default profile at
`/etc/apparmor.d/cri-containerd.apparmor.d`, plus signal and ptrace rules for the stacked peer.
containerd skips loading its built-in profile when one with that name is already loaded, and
`apparmor.service` loads every file in `/etc/apparmor.d` before k3s starts. Containers stay
confined.

The kernel pin was a stopgap. Stacking enforcement is a deliberate security change that later
kernels keep, so pinning only delays it. `kernel_pin` remains as an emergency override; empty
means the newest installed kernel.

## A second peer

On 11-19 `AppArmorSignalDenials` fired on worker-02 with a different peer:
`chromium//&cri-containerd.apparmor.d`. Ubuntu's host `chromium` profile attaches by path, so it
also matches the chromium binary inside FlareSolverr's container and stacks in front of ours.

FlareSolverr could not kill its own browsers: 55 chromium processes and 2.6Gi resident after 30
hours, an OOMKill at the 4Gi limit, and a VPA recommendation of 2Gi sized to the leak. #410 added
exact rules for that peer. Any other host profile that attaches by path will need the same, and
the alert's `peer=` field names it.

## What stays in place

- **The profile itself.** containerd#14487 adds only the `//&unconfined` peer and rejects
  wildcards, so dropping our profile would bring the chromium denials back. When containerd
  changes, re-render the profile from the new template and keep the extra peers.
- **`ContainerdProfileReview`** fires when a node leaves containerd `2.3.7-k3s1.36`, as a prompt
  to do that re-render. It also pauses kured.
- **`AppArmorSignalDenials`** and **`AppArmorDenialFeedMissing`** in
  `system/monitoring-system/prometheusrule-kernel.yaml`, fed by a node textfile collector.
- **kured** reboots one node at a time, Mon to Thu 03:00 to 06:00 Pacific, and any firing alert
  blocks it. A bad kernel now reaches one node, not three.

## If it happens again

- Count denials on a node: `journalctl -k -b 0 | grep -c 'operation="signal"'`. A healthy boot
  logs a handful.
- Roll one node back with `grub-reboot` to the last good kernel; set `kernel_pin` only if every
  node needs it.
- Don't cordon a node and wait for its CNPG pods to move. Their `local-path` volumes pin them to
  the node, so they stay Pending.
