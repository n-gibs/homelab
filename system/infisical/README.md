# Infisical

Source of truth for application secrets. All 20 app secrets (32 keys) live here and
are synced into the cluster as ordinary Kubernetes Secrets by the Infisical secrets
operator via `InfisicalStaticSecret` CRs. SealedSecrets is retired for everything
except the two bootstrap rows that can't come from Infisical itself — see
`secrets/README.md`.

## Resources

- Infisical Deployment + Service: `infisical-infisical-standalone-infisical`
  (namespace `infisical`, ClusterIP, plain HTTP `:8080`)
- Operator Deployment: `infisical-opera-controller-manager` (namespace
  `infisical-operator`; the chart truncates the release name to 15 chars)
- Database: CNPG cluster `infisical-database`, 3 instances, namespace `infisical`.
  App credentials in Secret `infisical-database-app`.
- Project slug: `homelab-ef-28` (Infisical appends a random suffix at creation).
  Environment slug: `prod`.
- Secret path convention: `/<namespace>/<secret-name>`, e.g.
  `/monitoring-system/ntfy-webhook-url`. Nested by namespace *and* secret name
  deliberately — a per-namespace-only scheme collided when two Secrets in one
  namespace both used the key `url`, and that collision caused a live
  misconfiguration during the migration. Key names inside each secret are
  unchanged from the Kubernetes Secret they replaced.

## Adding a secret

See the "Secrets" section of the root `CLAUDE.md` — add the value in the
Infisical UI, then commit an `InfisicalStaticSecret` manifest (copy
`system/monitoring-system/infisical-secret.yaml`).

## Cold-start ordering

This is the constraint that matters most for a cluster rebuild (or the Talos
migration): Infisical must be healthy **before** anything that needs a secret
from it. The dependency chain:

```
CNPG operator
  → infisical-database Cluster
  → infisical-secrets bootstrap SealedSecret (carries ENCRYPTION_KEY; can't come from Infisical)
  → Infisical itself
  → the operator + its InfisicalAuth machine identity
  → every InfisicalStaticSecret
  → the workloads
```

cert-manager, external-dns, and Tailscale all draw credentials from Infisical
now, so a cold start where Infisical is down before them means no TLS
certificates, no DNS records, and no remote access. The other half of this,
which is what makes it survivable: every workload that's already running keeps
working, because the Kubernetes Secrets the operator already produced are
ordinary Secrets that persist independently of Infisical being up.

Recovery order after total loss: restore the bootstrap SealedSecret from a key
copy → restore the database dump → bring Infisical up → the operator
repopulates all 20 Secrets automatically.

## Backups

CronJob `infisical-db-backup` (namespace `infisical`) runs daily at 03:00,
`pg_dump -Fc` from image `ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie`,
retention via `find -mtime +14 -delete`. It writes to PVC `infisical-db-backup`
(1Gi, RWX, `nfs` StorageClass), which the nfs-subdir provisioner lands at
`192.168.30.144:/mnt/storage/data/infisical/infisical-db-backup/` — namespace/pvc-name.
Filenames are `infisical-<YYYYmmdd-HHMMSS>.dump`.

`BackupCronJobMissing` (`system/monitoring-system/prometheusrule-backups.yaml`)
matches CronJobs on `.+-db-backup` and expects 4 of them — renaming this job
needs to keep that suffix. Staleness of secret delivery itself (not the backup)
is covered separately by `InfisicalSecretStale` / `InfisicalSecretMetricsMissing`
in `prometheusrule-infisical.yaml`.

### The ENCRYPTION_KEY

The database dumps are worthless without it: it encrypts every secret value at
rest, so a restore without it yields rows nobody can read. It is 32 bytes, and
there are three copies:

- **Vaultwarden** — in-cluster, so unavailable during the outages you'd need it for.
- **A synced Bitwarden client** — the copy that survives losing the Mac. It holds
  whatever it last pulled, so after changing the value in Vaultwarden, open the
  client and let it sync — otherwise the one copy that outlives the Mac is the
  stale one.
- **`~/secrets/infisical-encryption-key.age`** on the admin Mac, passphrase-encrypted
  (scrypt). The `age` binary is a dependency of the recovery path.

`secrets/.secrets.generated` also holds a copy but **must not be relied on** —
it's the copy that won't exist after a rebuild.

Note what this set does and doesn't cover: the age file is machine-local, not
off-site, so a rebuild that also loses this Mac falls back to the Bitwarden
client alone. If that ever feels too thin, a copy in iCloud Drive or on the NAS
restores the third independent leg. The file lived in a temp directory until
2026-08-11 and was one reboot from gone — hence naming its path here.

**A key copy that decrypts is not a key copy that is correct.** Check the value,
not the round-trip. Comparing hashes does that without printing either secret:

```bash
age -d ~/secrets/infisical-encryption-key.age | shasum -a 256
kubectl -n infisical get secret infisical-secrets -o jsonpath='{.data.ENCRYPTION_KEY}' | base64 -d | shasum -a 256
```

The two must be identical. Worth re-running whenever the bootstrap secret is
resealed, and against the Vaultwarden and Bitwarden copies too — the hash is the
only cheap way to tell a good copy from a plausible one.

This is not hypothetical. On 2026-08-11 the age file was found to decrypt cleanly
to a value that matched **no** live secret — not `ENCRYPTION_KEY`, not
`AUTH_SECRET`, not the machine identity — most likely a key superseded when the
bootstrap secret was resealed. It had been signed off earlier on the strength of
"the age file round-trips", which only ever proved the passphrase worked. Rebuilt
from the live key and hash-verified the same day. Recreate a copy with:

```bash
kubectl -n infisical get secret infisical-secrets -o jsonpath='{.data.ENCRYPTION_KEY}' | base64 -d \
  | age -p -a > ~/secrets/infisical-encryption-key.age
chmod 600 ~/secrets/infisical-encryption-key.age
```

## Restore rehearsal

Verified against a scratch Postgres, not a live overwrite — the dump is
mounted read-only, nothing gets deleted. The dump is already on the NFS share,
so this deliberately skips scp'ing it through a workstation first.

```bash
kubectl create namespace infisical-restore-test
```

Pod manifest — `postgres:18-trixie`, not the CNPG operand image: the CNPG image
isn't built to self-initialize from `POSTGRES_PASSWORD` the way the official
image's entrypoint is. pg_dump/pg_restore's major version must be >= the
server's (18.7 live), which the `18` tag satisfies.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: scratch-pg
  namespace: infisical-restore-test
spec:
  restartPolicy: Never
  containers:
    - name: postgres
      image: postgres:18-trixie
      env:
        - name: POSTGRES_PASSWORD
          value: scratch
        - name: PGDATA
          value: /pgdata/pg
      resources:
        requests: {cpu: 100m, memory: 256Mi}
        limits: {cpu: "1", memory: 1Gi}
      volumeMounts:
        - name: pgdata
          mountPath: /pgdata
        - name: backup
          mountPath: /backup
          readOnly: true
  volumes:
    - name: pgdata
      emptyDir: {}
    - name: backup
      nfs:
        server: 192.168.30.144
        path: /mnt/storage/data/infisical/infisical-db-backup
        readOnly: true
```

```bash
kubectl -n infisical-restore-test wait --for=condition=Ready pod/scratch-pg --timeout=300s

kubectl -n infisical-restore-test exec scratch-pg -- bash -c '
  set -euo pipefail
  d=$(ls -1t /backup/infisical-*.dump | head -1)
  createdb -U postgres app
  pg_restore -U postgres -d app --no-owner --no-privileges "$d"'
```

`--no-owner --no-privileges` is required: the dump's objects are owned by the
CNPG `app` role, which doesn't exist in a scratch Postgres.

Row-count parity is the real test — "the tables exist" is the weak version of
this check:

```bash
Q="select (select count(*) from secrets_v2) sec, (select count(*) from secret_folders) folders, (select count(*) from projects) proj, (select count(*) from identities) ids"
kubectl -n infisical-restore-test exec scratch-pg -- psql -U postgres -d app -tAc "$Q"
kubectl -n infisical exec infisical-database-1 -c postgres -- psql -d app -tAc "$Q"
```

The live query must run as the `postgres` superuser via local socket — `psql -U
app` fails with "Peer authentication failed".

```bash
kubectl delete namespace infisical-restore-test
```

**Verified 2026-08-11:** 704 base tables restored; row counts identical to live
(`secrets_v2` 32, `secret_folders` 40, `projects` 1, `identities` 1). An earlier
`pg_restore -l` check on the same dump reported 7064 TOC entries, 726 TABLE DATA.
