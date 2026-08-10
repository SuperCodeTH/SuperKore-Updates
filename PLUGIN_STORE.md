# Plugin Store: วิธีเพิ่มปลั๊กอิน

เอกสารนี้เป็นคู่มือสำหรับ Agent/ผู้ดูแลที่ต้องการเพิ่มปลั๊กอินเสริมให้ลูกค้าเลือกติดตั้งจากแท็บ `Plugin Store` ใน SuperKore Connector Manager

## ภาพรวมระบบ

Plugin Store แยกจากแพตช์ OpenKore หลัก:

- ไฟล์แพตช์หลักใช้ `patch-manifest.json`
- ปลั๊กอินเสริมใช้ `plugin-catalog.json`
- ไฟล์ปลั๊กอินขนาดใหญ่ต้องอัปโหลดเป็น GitHub Release asset แบบ ZIP
- ลูกค้ากดติดตั้ง/อัปเดตเองจากแท็บ `Plugin Store`
- ก่อนอัปเดต ระบบสำรองปลั๊กอินเดิมไว้ใน `runtime/plugin-backups/`
- ห้ามติดตั้งลงใน `profiles/`, `logs/`, `runtime/` หรือทับ `connector.env`

## ขั้นตอนเพิ่มปลั๊กอิน

### 1. กำหนดโครงสร้าง ZIP

ค่า `target` และ `archiveRoot` ต้องตรงกับโครงสร้างภายใน ZIP

ตัวอย่างปลั๊กอินที่ติดตั้งลง `plugins/myplugin/`:

```text
MyPlugin-1.0.0.zip
└── plugins/
    └── myplugin/
        ├── myplugin.pl
        ├── MyPlugin/
        └── README.md
```

ตัวอย่าง KorePilot Monitor:

```text
KorePilot-Monitor-1.1.0-beta.2.zip
└── KorePilot/
    └── KorePilot-Monitor.exe
```

ห้ามให้ ZIP แตกแล้วเกิดชั้นซ้ำ เช่น `KorePilot/KorePilot/` หรือ `plugins/myplugin/myplugin/`

### 2. อัปโหลด ZIP เป็น GitHub Release asset

Repository:

```text
https://github.com/SuperCodeTH/SuperKore-Updates
```

แนะนำให้ใช้ชื่อไฟล์แบบมีเวอร์ชัน:

```text
MyPlugin-1.0.0.zip
```

URL แบบระบุ release:

```text
https://github.com/SuperCodeTH/SuperKore-Updates/releases/download/v1.0.0/MyPlugin-1.0.0.zip
```

สำหรับ KorePilot รุ่นทดสอบให้สร้าง GitHub prerelease และใช้ URL ที่ผูกกับ tag เพื่อไม่ให้กระทบ release ล่าสุดของ Connector:

```text
https://github.com/SuperCodeTH/SuperKore-Updates/releases/download/korepilot-v1.1.0-beta.2/KorePilot-Monitor-1.1.0-beta.2.zip
```

### 3. เพิ่มรายการใน `plugin-catalog.json`

แก้ไฟล์ `plugin-catalog.json` ที่ root ของ repository:

```json
{
  "version": "1",
  "plugins": [
    {
      "id": "myplugin",
      "name": "My Plugin",
      "description": "คำอธิบายสั้น ๆ ของปลั๊กอิน",
      "version": "1.0.0",
      "batch": "20260810.1",
      "type": "zip",
      "url": "https://github.com/SuperCodeTH/SuperKore-Updates/releases/download/v1.0.0/MyPlugin-1.0.0.zip",
      "target": "plugins/myplugin",
      "archiveRoot": "plugins/myplugin",
      "optional": true
    }
  ]
}
```

ความหมายของฟิลด์:

| ฟิลด์ | ความหมาย |
|---|---|
| `id` | รหัสถาวร ห้ามเปลี่ยนหลังเผยแพร่ ควรใช้ตัวอักษร/ตัวเลข/`.`, `_`, `-` |
| `name` | ชื่อที่แสดงให้ลูกค้า |
| `description` | คำอธิบายบนการ์ดปลั๊กอิน |
| `version` | เวอร์ชันปลั๊กอิน |
| `batch` | เลข build สำหรับติดตามการอัปเดต |
| `type` | ประเภทแพ็กเกจ ปัจจุบันใช้ `zip` หรือ `runtime-zip` |
| `url` | URL ดาวน์โหลด ZIP ที่เปิดสาธารณะ |
| `target` | โฟลเดอร์ปลายทางใต้ root ของ OpenKore |
| `archiveRoot` | โฟลเดอร์ภายใน ZIP ที่จะย้ายไปยัง `target` |
| `optional` | ระบุว่าเป็นปลั๊กอินเสริม ไม่บังคับติดตั้ง |

### 4. Commit และ push catalog

หลังแก้ catalog ต้อง push ขึ้น branch `main` เพราะ Connector Manager โหลดจาก:

```text
https://github.com/SuperCodeTH/SuperKore-Updates/raw/refs/heads/main/plugin-catalog.json
```

ถ้าไฟล์ยังไม่อยู่บน `main` ลูกค้าจะเห็นข้อความ `โหลด catalog ไม่สำเร็จ` และต้องตรวจ HTTP status `404` ก่อนตรวจโค้ดส่วนอื่น

## การอัปเดตปลั๊กอินเดิม

1. สร้าง ZIP เวอร์ชันใหม่
2. อัปโหลดเป็น Release asset
3. แก้ `version`, `batch` และ `url` ใน `plugin-catalog.json`
4. คง `id`, `target` และ `archiveRoot` เดิม
5. push catalog ขึ้น `main`

ลูกค้าเปิด Plugin Store แล้วกด `อัปเดต` ระบบจะ:

1. ดาวน์โหลด ZIP ใหม่
2. ย้ายปลั๊กอินเดิมไป `runtime/plugin-backups/<id>-<timestamp>/`
3. แตกไฟล์ไปยัง `target`
4. บันทึกเวอร์ชันใน `runtime/plugin-meta.json`

## ข้อควรระวังด้านความปลอดภัย

- ห้ามใช้ `target` เป็น path absolute หรือมี `..`
- ห้ามใช้ `target` เป็น `profiles`, `logs`, `runtime` หรือ `connector.env`
- อย่าใส่ token, password, `connector.env`, log หรือข้อมูลผู้ใช้ใน ZIP
- URL ต้องดาวน์โหลดได้โดยไม่ต้อง login
- ตรวจว่า ZIP แตกแล้วมี `archiveRoot` จริง
- ถ้าปลั๊กอินมีไฟล์ core ที่ต้องอัปเดตทุกเครื่อง ให้ใส่ใน `patch-manifest.json` แทน Plugin Store

## Checklist ก่อนเผยแพร่

- [ ] ZIP มีโครงสร้างตรงกับ `archiveRoot`
- [ ] `target` เป็น relative path ที่ปลอดภัย
- [ ] URL เปิดได้และตอบ HTTP 200
- [ ] `plugin-catalog.json` เป็น JSON ที่ parse ได้
- [ ] `id` ไม่ซ้ำกับรายการเดิม
- [ ] เพิ่ม version/batch แล้ว
- [ ] ทดสอบติดตั้งในโฟลเดอร์ OpenKore จำลอง
- [ ] ทดสอบอัปเดตและตรวจว่ามี backup
- [ ] ตรวจว่า profiles/logs ไม่ถูกแตะ
- [ ] push catalog ขึ้น `main`

## ไฟล์ที่เกี่ยวข้อง

- `plugin-catalog.json` — รายการ Plugin Store
- `patch-manifest.json` — รายการไฟล์แพตช์หลัก
- `releases/README.txt` — แนวทางใช้ GitHub Releases สำหรับไฟล์ใหญ่
- `PLUGIN_STORE.md` — คู่มือนี้
