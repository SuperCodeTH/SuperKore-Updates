# SuperKore Updates

Public repo for **auto-patch files** and **GitHub Releases** (customer Connector / OpenKore pack).

## Patch layout (raw on `main`)

Connector menu **อัปเดตแพตช์** fetches:

| Path | Purpose |
|------|---------|
| `VERSION` / `BATCH` | Version check |
| `tables/servers.txt` | Server list |
| `tables/recvpackets_<tag>.txt` | Per-server recvpackets |
| `plugins/wsbridge/wsbridge.pl` | Tunnel plugin |

Raw base:

```text
https://raw.githubusercontent.com/SuperCodeTH/SuperKore-Updates/main/
```

## How to publish a patch

1. Edit files under `tables/` or `plugins/wsbridge/`
2. Bump `VERSION` and/or `BATCH`
3. Commit + push to `main`
4. Customers open Connector → **อัปเดตแพตช์** → แพตช์เลย

## How to publish a full release

1. Build/zip the customer pack (e.g. `SuperKore-Bot-Consumer-x.y.z.zip`)
2. Create a GitHub Release (tag `vX.Y.Z`)
3. Upload the zip / Setup / Connector exe as assets
4. Announce the release URL in Discord

Folder `releases/` is a placeholder only — prefer **GitHub Releases** for large binaries (not git commits).

## Related repos

- Full bot pack: https://github.com/SuperCodeTH/SuperKore-Bot-Consumer
- Legacy OpenKore backup: https://github.com/SuperCodeTH/SuperKore-OpenKore
