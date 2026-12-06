[Deutsch](README.md) | [English](README.en.md)

# WoW-Addon Git-Backup (AES-256)

> **Note:** The GUI and log messages of this tool are currently in **German only**.

Encrypted Git backup for World of Warcraft (`Interface/` and `WTF/`) via a cloud sync folder (e.g. Google Drive).
Your full local Git history stays on each PC, while only two compact, encrypted snapshots are stored in the cloud (`Wow-Base.bundle.enc` and `Wow-Update.bundle.enc`).

---

## Requirements

* Windows 10 / 11 with Windows PowerShell 5.1 (or newer)
* **Git for Windows** (`git.exe` in `PATH`)
* A synced cloud folder (e.g. Google Drive for Desktop)

---

## Setup (First PC)

1. Run **`Create-Config-Gui.ps1`**.
   * Automatically checks whether Git is installed and up to date.
   * Defaults to `config.<COMPUTERNAME>.json` (automatically preferred by `WOW-Backup-Gui.ps1`).
2. Select paths:
   * **Git-Datenbank (`GitDir`):** Separate folder for the local Git database (e.g. `D:\Git-DB\WOW-retail`).
   * **WoW-Ordner (`WorkTree`):** Your `_retail_` folder (e.g. `C:\World of Warcraft\_retail_`).
   * **Backup-Ordner (`MegaFolder`):** Shared cloud folder (e.g. `G:\Meine Ablage\Wow-Backup\Backups`).
   * **Passwort-Cache (`KeyCachePath`):** Optional, defaults to `%APPDATA%\WoWBackup-Key.dat` (DPAPI-encrypted per Windows user).
3. Click **Konfiguration speichern** (Save configuration). If `GitDir` does not contain a repository yet, the wizard offers to initialize it with an allowlist (`info/exclude`: `WTF/`, `Interface/`, `Fonts/`, `Git-Scripte/`, etc.).
4. Launch **`WOW-Backup-Gui.ps1`**, enter your backup password, and run **Neues Basis-Bundle** (New Base Bundle) once.

---

## Workflow Between Two PCs

> **Important:** Always wait until Google Drive has finished syncing before starting or backing up on the other PC.

* **Before playing (switching PC):**
  1. Start `WOW-Backup-Gui.ps1` – the status bar shows the last known cloud state (`sync-state.json`).
  2. Click **Stand abrufen (Download)**. Any uncommitted local changes are automatically saved as a local commit beforehand.
* **After playing:**
  1. Click **Session sichern (Upload)**. Only the delta to the base bundle is encrypted and uploaded.
* **New Base Bundle:**
  * Useful after larger addon updates or many sessions to keep the update bundle small. The old update bundle is removed; the other PC automatically fetches the new base on the next **Stand abrufen (Download)**.

---

## Configuration Files

* `config.<COMPUTERNAME>.json` / `config.live.json`: Local live configurations (ignored via `.gitignore`).
* `config.example.json`: Template for the JSON structure.
* `config.test-pc1.json` / `config.test-pc2.json`: Test configurations for two simulated PCs under `testdata\`.

---

## Test Environment

To safely test without touching your real WoW installation:

```powershell
.\Reset-TestData.ps1
```

This resets `testdata\` (`pc1` with a dummy addon, `pc2` empty, shared `mega-sync` folder). Switch between **Test-PC 1** and **Test-PC 2** at the top of `WOW-Backup-Gui.ps1`.

---

## Encryption (`WBK2`)

* **KDF:** PBKDF2-SHA256 with 600,000 iterations and a fresh 16-byte salt per encryption
* **Encryption & Integrity:** AES-256-CBC + HMAC-SHA256 (*Encrypt-then-MAC* with separate 32-byte keys)
* **Verification:** Before overwriting the cloud file, the encrypted bundle is decrypted in a roundtrip check and verified via SHA-256.
