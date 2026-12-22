# Cleanuparr

## Why the blacklist is vendored and edited

`blacklist-configmap.yaml` holds a modified copy of
<https://cleanuparr.pages.dev/static/blacklist>, which Cleanuparr's Blacklist Sync pushes into
qBittorrent's "Excluded file names" setting.

Upstream is written for a video-only library. It excludes `*.flac`, `*.mp3`, `*.m4a`, `*.wav`,
`*.wma`, every scene sidecar (`*.cue`, `*.m3u`, `*.sfv`, `*.nfo`, `*.log`, `*.txt`) and all cover
art (`*.jpg`, `*.jpeg`, `*.png`, `*.pdf`, `*.gif`, `*.bmp`, `*.tif`, `*.tiff`). A music torrent
contains nothing else, so qBittorrent marks every file "Do Not Download", reports the torrent
complete after transferring zero bytes, and Lidarr retries importing a directory that was never
written — one error every 90 seconds, indefinitely. Video is unaffected, since `.mkv`, `.mp4` and
`.avi` are not on the list, which is why only Lidarr broke.

The removed entries are all inert container formats rather than malware vectors, so dropping them
costs none of the protection the list exists to provide.

## Re-syncing with upstream

Manual: re-fetch the URL, re-apply the same removals, and diff. Cleanuparr hashes the content and
only pushes on change.

## Orphaned file cleanup

Cleanuparr moves top-level entries in `/data/downloads` that no torrent in the local qBittorrent
claims into a holding folder. Moving frees no space: the purge setting does that. These settings
live in Cleanuparr's database, so set them in the UI:

| Setting | Value |
|---|---|
| General > Dry Run | on for the first runs |
| Download Cleaner > Enabled | on, with no seeding rules |
| Orphaned Files > Scan Directories | `/data/downloads` |
| Orphaned Files > Orphaned Directory | `/data/downloads/orphaned` |
| Orphaned Files > Exclude Patterns | `seedbox`, `incomplete`, `*.parts` |
| Orphaned Files > Minimum age | 24 hours or more |
| Orphaned Files > Purge Orphaned After | empty until you have reviewed the holding folder |

Dry Run is global, so the malware blocker stops deleting while it is on.

The pod mounts empty volumes over `seedbox/` and `incomplete/`. The local qBittorrent knows nothing
about seedbox files, so Cleanuparr would treat that whole folder as one orphan. The exclude patterns
are the second guard; keep both.

If qBittorrent is unreachable, Cleanuparr skips the scan. If qBittorrent is reachable but has lost
its torrents, everything looks orphaned. Set a purge time long enough to notice that, such as 720
hours.
