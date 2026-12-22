# OpenCloud

One container syncs documents to the Mac and iPhone apps. Config, metadata and files share the
`opencloud-data` volume, so one archive restores everything.

## Backup

`opencloud-backup` restarts the Deployment at 01:30 Pacific. The `backup` initContainer archives
the volume before the server starts, which is the only time OpenCloud is stopped. Any other pod
start, such as an image upgrade, writes an archive too.

Archives go to `/mnt/storage/data/backups/opencloud` on the NAS and are kept for 14 days. Each one
contains the service secrets and the user database, so treat it as a credential.

OpenCloud runs as uid 1001 so that the media apps, which mount the same share as 1000, cannot open
the archives. Root in a pod that mounts the share may still be able to. Uid 1001 cannot create the
folder itself, so create it once in a root shell on the NAS:

```bash
mkdir -p /mnt/storage/data/backups/opencloud
chown 1001:1001 /mnt/storage/data/backups/opencloud
chmod 700 /mnt/storage/data/backups/opencloud
```

The CronJob mounts the NAS first and will not restart OpenCloud during an outage. Any other pod
start waits for the NAS. To start without it, remove the `backup` initContainer in git.

The nightly job fails, and alerts, when no archive was written or the new one is under half the
size of the last. A failure at any other pod start only shows in the `backup` container's log, so
run a backup before you upgrade:

```bash
kubectl -n opencloud create job "backup-$(date +%s)" --from=cronjob/opencloud-backup
```

## Restore

This replaces everything on the volume. ArgoCD does not undo the scale-down, because git leaves
`replicas` unset. To undo a bad upgrade, revert the image tag in git before scaling back up.

```bash
kubectl -n opencloud scale deployment/opencloud --replicas=0
kubectl -n opencloud wait --for=delete pod -l app.kubernetes.io/name=opencloud --timeout=2m
```

Apply this once with `ARCHIVE` empty. It lists the archives and exits without touching the volume.
Delete the pod, set `ARCHIVE` to a file name and apply it again.

Pick by date and size. The newest is the wrong one if OpenCloud lost its volume or a bad upgrade
ran, because every pod start archives whatever it finds.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: opencloud-restore
  namespace: opencloud
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    seccompProfile:
      type: RuntimeDefault
    runAsUser: 1001
    runAsGroup: 1001
    fsGroup: 1001
  containers:
    - name: restore
      image: docker.io/library/debian:13.8-slim
      env:
        - name: ARCHIVE
          value: ""
      command:
        - /bin/bash
        - -c
        - |
          set -euo pipefail
          cd /backups/opencloud
          if [[ -z "$ARCHIVE" ]]; then ls -l; exit 1; fi
          archive="$ARCHIVE"
          gzip -t "$archive"
          find /data -mindepth 1 -maxdepth 1 ! -name lost+found -exec rm -rf {} +
          tar --xattrs --xattrs-include='user.*' -C /data -xzpf "$archive" --wildcards './*'
          echo "restored $archive"
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: 50m
          memory: 64Mi
        limits:
          memory: 256Mi
      volumeMounts:
        - name: data
          mountPath: /data
        - name: backups
          mountPath: /backups
          readOnly: true
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: opencloud-data
    - name: backups
      nfs:
        server: 192.168.30.144
        path: /mnt/storage/data/backups
```

```bash
kubectl -n opencloud wait --for=jsonpath='{.status.phase}'=Succeeded pod/opencloud-restore --timeout=10m
kubectl -n opencloud logs opencloud-restore
kubectl -n opencloud delete pod opencloud-restore
kubectl -n opencloud scale deployment/opencloud --replicas=1
```

## Admin password

OpenCloud reads `IDM_ADMIN_PASSWORD` on first start only. Change the password in the web UI
afterwards; editing it in Infisical has no effect.
