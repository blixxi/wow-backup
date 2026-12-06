[Deutsch](README.md) | [English](README.en.md)

# WoW-Addon Git-Backup (AES-256)

Verschlüsseltes Git-Backup für World of Warcraft (`Interface/` und `WTF/`) über einen Cloud-Sync-Ordner (z. B. Google Drive).
Die lokale Git-Historie bleibt auf jedem PC vollständig erhalten, während in der Cloud nur zwei kompakte, verschlüsselte Snapshots liegen (`Wow-Base.bundle.enc` und `Wow-Update.bundle.enc`).

---

## Voraussetzungen

* Windows 10 / 11 mit Windows PowerShell 5.1 (oder neuer)
* **Git für Windows** (`git.exe` im `PATH`)
* Ein synchronisierter Cloud-Ordner (z. B. Google Drive für Desktop)

---

## Einrichtung (erster PC)

1. **`Create-Config-Gui.ps1`** starten.
   * Prüft automatisch, ob Git installiert und aktuell ist.
   * Vorbelegter Dateiname ist `config.<RECHNERNAME>.json` (wird von `WOW-Backup-Gui.ps1` automatisch bevorzugt geladen).
2. Pfade wählen:
   * **Git-Datenbank (`GitDir`):** Separater Ordner für die lokale Git-Datenbank (z. B. `D:\Git-DB\WOW-retail`).
   * **WoW-Ordner (`WorkTree`):** Dein `_retail_`-Ordner (z. B. `C:\World of Warcraft\_retail_`).
   * **Backup-Ordner (`MegaFolder`):** Der gemeinsame Cloud-Ordner (z. B. `G:\Meine Ablage\Wow-Backup\Backups`).
   * **Passwort-Cache (`KeyCachePath`):** Optional, Standard `%APPDATA%\WoWBackup-Key.dat` (DPAPI-verschlüsselt pro Windows-Benutzer).
3. Auf **Konfiguration speichern** klicken. Wenn unter `GitDir` noch kein Repository liegt, bietet der Assistent direkt die Initialisierung inklusive Ausschlussliste (`info/exclude`: nur `Interface/` und `WTF/`) an.
4. **`WOW-Backup-Gui.ps1`** starten, Passwort eingeben und einmal **Neues Basis-Bundle** ausführen.

---

## Ablauf zwischen zwei PCs

> **Wichtig:** Immer warten, bis Google Drive den Upload/Download abgeschlossen hat, bevor der andere PC gestartet oder gesichert wird.

* **Vor dem Spielen (PC wechseln):**
  1. `WOW-Backup-Gui.ps1` starten – in der Statuszeile steht der letzte bekannte Cloud-Stand (`sync-state.json`).
  2. **Stand abrufen (Download)** klicken. Lokale, noch nicht hochgeladene Änderungen werden vorher automatisch als Commit gesichert.
* **Nach dem Spielen:**
  1. **Session sichern (Upload)** klicken. Es wird nur das Delta zum Basis-Bundle verschlüsselt hochgeladen.
* **Neues Basis-Bundle:**
  * Sinnvoll nach größeren Addon-Updates oder vielen Sessions, damit das Update-Bundle wieder klein bleibt. Das alte Update-Bundle wird dabei entfernt; der andere PC holt sich beim nächsten **Stand abrufen** automatisch die neue Basis.

---

## Konfigurationsdateien

* `config.<RECHNERNAME>.json` / `config.live.json`: Lokale Live-Konfigurationen (per `.gitignore` ausgeschlossen).
* `config.example.json`: Vorlage für die Struktur.
* `config.test-pc1.json` / `config.test-pc2.json`: Test-Konfigurationen für zwei simulierte Rechner unter `testdata\`.

---

## Testumgebung

Zum gefahrlosen Testen ohne echte WoW-Daten:

```powershell
.\Reset-TestData.ps1
```

Damit wird `testdata\` komplett zurückgesetzt (`pc1` mit Dummy-Addon, `pc2` leer, gemeinsamer `mega-sync`-Ordner). In `WOW-Backup-Gui.ps1` oben einfach zwischen **Test-PC 1** und **Test-PC 2** umschalten.

---

## Verschlüsselung (`WBK2`)

* **KDF:** PBKDF2-SHA256 mit 600.000 Iterationen, frisches 16-Byte-Salt pro Vorgang
* **Verschlüsselung & Integrität:** AES-256-CBC + HMAC-SHA256 (*Encrypt-then-MAC* mit getrennten 32-Byte-Schlüsseln)
* **Prüfung:** Vor jedem Überschreiben in der Cloud wird die verschlüsselte Datei per Roundtrip-Test erneut entschlüsselt und per SHA-256 verifiziert.
