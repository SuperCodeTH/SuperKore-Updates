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
| `patch-manifest.json` | รายการไฟล์ที่อนุญาตให้แพตช์ |
| `plugins/live3d/` + `control/sys.txt` | Live3D plugin และการเปิด plugin |

Raw base:

```text
https://github.com/SuperCodeTH/SuperKore-Updates/raw/refs/heads/main/
```

วิธีเพิ่มปลั๊กอินสำหรับ Plugin Store: [PLUGIN_STORE.md](PLUGIN_STORE.md)

Connector จะสำรองไฟล์เดิมไว้ใน `runtime/patch-backups/` ก่อนเขียนทุกครั้ง และ rollback ล่าสุดได้จากหน้าแพตช์ ไฟล์ `profiles/`, `logs/`, `runtime/` และ `connector.env` ไม่อยู่ใน manifest และไม่ถูกทับโดยระบบแพตช์

KorePilot Monitor แจกผ่าน Plugin Store เป็น GitHub prerelease asset แบบ ZIP ภายในต้องมี `KorePilot/KorePilot-Monitor.exe` จากนั้นลูกค้ากด **ติดตั้ง KorePilot Monitor** ใน Connector Manager ได้ ส่วน Live3D ไม่อยู่ใน Store แล้ว แต่ไฟล์ Live3D ที่ติดตั้งไว้ก่อนหน้าจะไม่ถูกลบอัตโนมัติ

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
