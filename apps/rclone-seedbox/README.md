# Seedbox

The seedbox is `nl137.seedit4.me` (seedit4.me shared plan, user `seedit4me`). It runs its own
qBittorrent; the cluster's qBittorrent is a separate instance for public trackers. This
directory holds the rclone CronJob that copies completed seedbox downloads to NFS.

Two-category design: private-tracker grabs go to the seedbox (ratio matters), public grabs go
to the in-cluster qBittorrent behind gluetun.

## Routing — per-indexer download client

Nothing routes a grab automatically. Each *arr picks the download client per indexer, and an
indexer left on "Any" falls to the lowest-priority client, which is the local qBittorrent
(priority 1) rather than the seedbox (50). **Every private tracker must be pinned by hand, in
each of Lidarr, Sonarr and Radarr, whenever it is added**: Settings -> Indexers -> the indexer ->
Show Advanced -> Download Client -> Seedbox. Prowlarr does not sync this field, so a `fullSync`
neither sets nor clears it.

An unpinned private tracker seeds on the local client, where `removeCompletedDownloads: true`
removes the torrent after import and the pod is not reliably up. That is a hit-and-run, and
Yu-Scene issued one for two Underoath albums before the mapping was set.

Current state, verified 2026-12-22: IPTorrents, TorrentLeech, YUSCENE and seedpool pinned to
Seedbox in all three arrs. Knaben, The Pirate Bay, EZTV and YTS deliberately left on Any.

## Seed criteria — blank everywhere, qui owns the rules

**Leave Seed Ratio and Seed Time blank on every indexer, and set tracker policy in qui instead.**
An *arr writes both fields into qBittorrent as a per-torrent share limit, and qBittorrent 5.0.1
ORs its three limits into one action, so whichever lands first stops the torrent. A ratio
limit would then stop a Yu-Scene or seedpool torrent before its seedtime is up. qui can require
ratio *and* time together. See [Seed reaping](#seed-reaping--qui).

**Set them in Prowlarr, not in the arrs.** Unlike the download client field above, seed criteria
*do* sync: Prowlarr's `torrentBaseSettings.seedRatio` and `.seedTime` overwrite each arr's
`seedCriteria.*` on the next application sync. Clearing all three arrs while Prowlarr still holds
a value looks fixed and silently reverts, which is what happened between 2026-08-24 and
2026-08-26.

The requirements themselves still have to be recorded somewhere, because qui's rules encode them:

| Tracker | Their requirement |
|---|---|
| YUSCENE | 5 days of seedtime on every release, freeleech included; account ratio above 0.7 |
| TorrentLeech | per-torrent 1:1 **or** the seedtime for your user class |
| IPTorrents | account ratio above 0.96; third-party guides add 1:1 or 14 days per torrent, unconfirmed |
| seedpool | 10-day seedtime on every release, account ratio 1:1 |

TorrentLeech also enforces a site-wide ratio of 0.4 once you have downloaded 6GB, separately from
anything per-torrent. Below that floor a ratio limit of 1 is actively harmful: it stops each
torrent at the moment it stops helping, capping the only mechanism that lifts the account back
over the line. That is one more reason to keep both fields blank.

IPTorrents' rules, as read in August, state a ratio obligation above 0.96, a system warning below it
that lifts once you pass 0.95 again, and a download freeze below 0.3. They stated no per-torrent
seedtime. Third-party guides say 1:1 or 14 days per torrent; `ipt-reap` waits for 1.05, so it
satisfies either version.

seedpool is Yu-Scene's shape with a longer clock: 10 days of seedtime on every release,
freeleech included, and no per-torrent ratio requirement at all. Its 1:1 is an account
obligation. Torrents under 10% downloaded are exempt, a torrent 3 days offline is marked
Unsatisfied, and enough Unsatisfieds cut your download slots to one. Fines clear them; so does
finishing the seedtime.

seedpool's freeleech is broad enough to matter for the ratio problem: all individual TV episodes,
all individual anime episodes, all remuxes and all music packs. Upload counts and download does
not, so grabs there raise the site ratio instead of lowering it. The 10-day seedtime still applies
to every one of them.

Yu-Scene wants 5 days of seedtime on every torrent, whatever its ratio, per a
[July 2025 announcement](https://torrentinvites.net/threads/yu-scene-important-reminder-ratio-and-seeding-rules.62662/).
The 0.7 is a separate account floor that disables downloads. A *share limit* of 0.7 is still wrong,
and was the source of the August warnings: it stopped each torrent before its 5 days were up.

Yu-Scene's enforcement, for the record: seedtime counts only from 100% completion, a pre-warning
PM arrives after 3 days disconnected and a warning after 5, warnings stay active 30 days or until
you seed the warned torrent for 5 days, expired ones remain permanent marks, and 3 active
warnings disable downloads.

Changing a field fixes future grabs only. The limit is written into qBittorrent at grab time, so
torrents already running keep the old one until it is changed by hand in the seedbox WebUI.

`altHUB` is in Prowlarr as well and belongs to none of this: it is a usenet indexer, so it has no
seeding, ratio or hit-and-run rules to encode. It also has no download client, since both clients
in every arr speak torrent, so its grabs fail for want of one. RSS and automatic search should be
off for it in all three arrs until a usenet client exists. On 2026-12-22 they were on in all three.

Current state, read back from Prowlarr and all three arrs on 2026-12-22: **Seed Ratio and Seed
Time blank everywhere**, on YUSCENE, TorrentLeech, IPTorrents and seedpool. Pinning matches too,
every private torrent indexer points at the Seedbox client.

The August warnings came from two faults at once. YUSCENE held Seed Ratio `0.7`, and every YuScene
grab in Lidarr and Sonarr history landed on the local qBittorrent rather than the seedbox, where
completed downloads are removed after import. Pinning fixed the second in August; the first
survived a round of arr-side clearing because Prowlarr held the value and re-synced it.

Verify by reading Prowlarr *and* the arrs, not by remembering the last edit. An arr-side read
alone cannot distinguish a real clear from one Prowlarr is about to overwrite.

## The sync job

`values.yaml` is a CronJob, not a Deployment (hence no `vpa.yaml`): every 10 minutes it runs
`rclone copy` from the seedbox's `.../qbittorrent` to `/data/downloads/seedbox` on NFS, pinned to
worker-01 (the NFS server) and running as uid/gid 1000 so the *arrs can hardlink the result.

Music goes through `/data/downloads/seedbox/.staging/music` first. Lidarr marks an album it finds
half-copied as failed and never retries it, but it keeps retrying a folder that does not exist yet.
The job compares each staged album with the seedbox and renames it into `music/` only if every file is
there. An incomplete album waits in staging for a later run, and the log says `held in staging`. `tv` and `movies` copy straight in, because Sonarr
and Radarr retry what is missing. Keep staging inside `seedbox/`: hardlinks need the same filesystem,
and Cleanuparr would sweep it up anywhere else under `/data/downloads`.

The script in `values.yaml` is the authority on what is copied: `music`, `tv` and `movies`, one
category per arr. Neither `ratio` nor the legacy `media` category is
copied. `ratio` is deliberate, since those torrents exist to seed rather than to import. `media`
is history: it was the single shared category, and the destination still holds that era's files
flat at the top of `/data/downloads/seedbox` alongside today's `tv/` and `music/`
subdirectories. Anything still sitting in `media` on the seedbox is therefore **not** being
copied, so check the destination before deleting one with files. `concurrencyPolicy: Forbid` and the
size-only comparison (`RCLONE_SIZE_ONLY`) are both load-bearing; the
reasons are in the comments next to them. `just sync-seedbox` triggers a run out of band.

## Access

| What | Value |
|------|-------|
| SFTP | `nl137.seedit4.me:2097`, ProFTPD mod_sftp, **no login shell** |
| qBittorrent WebUI (local) | `http://localhost:9148`, plain HTTP, no TLS |
| qBittorrent WebUI (public) | `https://203.nl137.seedit4.me/qbittorrent` — behind nginx basic auth |
| Download path | `/home/seedit4me/torrents/qbittorrent/{media,ratio}` |

`WebUI\LocalHostAuth=false`, so anything running *on* the seedbox connects to port 9148 with no
credentials. Credentials for the public path are `SEEDBOX_QBT_*` in `secrets/.secrets`.

There is no shell on the seedbox, so to read a config file, `rclone cat` it over SFTP from a
throwaway pod using the existing sealed secret:

```bash
kubectl -n rclone-seedbox run qbtconf --rm -i --restart=Never --image=rclone/rclone:1.68.2 \
  --overrides='{"spec":{"containers":[{"name":"x","image":"rclone/rclone:1.68.2",
  "command":["sh","-c","rclone cat seedbox:.config/qBittorrent/qBittorrent.conf"],
  "envFrom":[{"secretRef":{"name":"rclone-seedbox-sftp"}}],
  "env":[{"name":"RCLONE_CONFIG_SEEDBOX_TYPE","value":"sftp"},
         {"name":"RCLONE_CONFIG_SEEDBOX_HOST","value":"nl137.seedit4.me"},
         {"name":"RCLONE_CONFIG_SEEDBOX_PORT","value":"2097"},
         {"name":"RCLONE_CONFIG_SEEDBOX_SHELL_TYPE","value":"none"},
         {"name":"RCLONE_CONFIG_SEEDBOX_DISABLE_HASHCHECK","value":"true"}]}]}}'
```

## Seed reaping — qui

Disk on a shared seedbox is finite, so completed seeds have to be deleted eventually. qBittorrent
5.0.1 (what seedit4.me pins) can't express "ratio AND seeding time": its three share limits are
OR'd into one global action, and per-category limits need 5.2.0. So reaping is done by
[qui](https://github.com/autobrr/qui) (autobrr's qBittorrent WebUI), installed on the seedbox from
the one-click app list, which gives AND logic plus a dry-run preview.

qui config:

- Instance URL `http://localhost:9148`, no TLS, no credentials needed.
- **Local Filesystem Access: on.** qui and qBittorrent are the same user on the same host, so
  paths resolve directly. This enables hardlink detection, which stops a ratio rule from deleting
  files a cross-seeded torrent is still serving.
- No indexers. qui matches trackers off each torrent's announce URL; indexers stay in Prowlarr.

qui automation rules are state on the seedbox, **outside GitOps**. This file is the source of
truth for what they should be.

### Workflows

Read back from qui's database on 2026-12-22. All four are enabled with dry-run off, and all use
the action **Remove files but preserve if cross-seeds detected**
(`deleteWithFilesPreserveCrossSeeds`).

| Workflow | Tracker pattern | Removes when |
|---|---|---|
| `tl-reap` | `tracker.tleechreload.org`, `tracker.torrentleech.org` | Progress = 100 AND (Seeding Time >= 11 days OR (Uploaded / Size >= 1.05 AND Seeding Time >= 1 day)) |
| `ipt-reap` | `127.0.0.1.stackoverflow.tech`, `async.empirehost.me`, `routing.bgp.technology` | Uploaded / Size >= 1.05 AND Seeding Time >= 3 days AND Inactive Time >= 14 days |
| `yuscene-reap` | `yu-scene.net` | Ratio >= 1.05 AND Seeding Time >= 5.5 days |
| `seedpool-reap` | `seedpool.org` | Uploaded / Size >= 1.05 AND Seeding Time >= 10.5 days |

qui stores `tl-reap` as an OR of two AND groups, each with its own `Progress = 100` row.
`ipt-reap` also carries `*.iptorrents.me` and `*.iptorrents.com`, which match nothing today.

**Every `tl-reap` condition belongs inside an AND group.** `Uploaded / Size >= 1.05` used to sit
alone under the OR. A new release can pass 1.05 within minutes on a busy swarm, so qui deleted 16
torrents within a day of adding them. Eight went before import and Sonarr had to grab those
episodes again. The 1-day floor gives the sync job and the import time to finish.

**IPTorrents announces under hostnames that don't name it.** Its torrents list all three hosts
above, and 56 of the 60 on the client on 2026-12-22 matched IPTorrents grabs in the arrs'
history. List all three: below 5.1, qBittorrent shows qui one tracker per torrent, and it can be
any of them.

Details that matter when editing a rule:

- **`Uploaded / Size`, not `Ratio`.** Cross-seeds distort `Ratio`. `yuscene-reap` still uses
  `Ratio`; the two agree on every torrent it covers today.
- **The margins are deliberate.** qui reads client stats, while trackers judge on their own, which
  lag by about 30 minutes on TorrentLeech. 1.05 and the extra half day or day absorb that.
- **Use `>=`.** `Seeding Time = 10.5 days` matches a torrent for an instant and looks like a rule
  that finds nothing.
- **`Inactive Time` protects upload.** A reap never changes an account ratio, but it gives up
  whatever a torrent would still have uploaded. The guard keeps a torrent until nobody has pulled
  from it for two weeks.
- **Dry-run first.** `Apply Now` on a delete workflow is live. A dry run that matches nothing logs
  `dry_run_no_match`, so an empty log means it never ran. The activity log keeps 7 days.

A torrent that never reaches 1.05 on Yu-Scene or seedpool seeds forever, even after its seedtime
is done. That is accepted: it costs disk, not standing.

### Tracker requirements

The seedtime rules are in the table under [Seed criteria](#seed-criteria--blank-everywhere-qui-owns-the-rules).
The IPTorrents, Yu-Scene and seedpool rows still need checking against each tracker's own rules
page, which needs a login.

TorrentLeech has the only class-based rule ([HnR wiki](https://wiki.torrentleech.org/doku.php/hnr)).
A torrent satisfies it at 1:1 *or* at the seedtime for the account's class:

| User class | Minimum seeding time |
|------------|---------------------|
| Registered | 10 days |
| Power User | 8 days |
| Super User | 7 days |
| Extreme User | 6 days |
| TL God | 4 days |
| VIP User | none |

`tl-reap` uses 11 days, which covers every class, so a promotion or a lapsed VIP needs no change.

- FreeLeech is not exempt.
- Seeding time only accrues on *fully* downloaded torrents. Anything 10% or more downloaded that
  stops before 1:1 lands on the HnR list.
- One HnR is a reminder. 50 held for 5 straight days earn an account warning, and 3 warnings
  disable the account. Reminders clear by resuming the torrent or spending TL Points.

The profile's snatchlist and HnR tabs are the ground truth if a rule looks wrong.

### Not built, and why

- **`freespace-guard`** (delete on low disk, ignoring tracker obligations): the plan has 1.4 TiB
  and uses about a quarter of it. If it is ever needed, it goes **last** in sort order, because
  delete is first match wins and this rule causes hit-and-runs by design.
- **`unreg-reap`** (delete torrents the tracker dropped): `Is Unregistered` needs qBittorrent 5.1+.
  Use keep-files if it is built, since "unregistered" can be a transient error. qui's orphan scan
  runs daily but has auto-cleanup off, so it would report those files without removing them.
