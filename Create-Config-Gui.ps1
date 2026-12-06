# Kleiner GUI-Assistent zum Erstellen einer config.live.json / config.json fuer WoW-Backup-Gui.ps1

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$SCRIPT_DIR = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

$form = New-Object System.Windows.Forms.Form
$form.Text = "WoW-Backup - Konfiguration erstellen"
$form.Size = New-Object System.Drawing.Size(580, 460)
$form.StartPosition = "CenterScreen"
$form.FormBorderStyle = "FixedDialog"
$form.MaximizeBox = $false
$form.BackColor = [System.Drawing.Color]::FromArgb(30, 30, 30)
$form.ForeColor = [System.Drawing.Color]::White

function New-DarkLabel($Text, $X, $Y, $W = 140) {
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Location = New-Object System.Drawing.Point($X, $Y)
    $lbl.Size = New-Object System.Drawing.Size($W, 22)
    $lbl.Text = $Text
    $lbl.ForeColor = [System.Drawing.Color]::LightGray
    $form.Controls.Add($lbl)
    return $lbl
}

function New-DarkTextBox($DefaultText, $X, $Y, $W = 300) {
    $tb = New-Object System.Windows.Forms.TextBox
    $tb.Location = New-Object System.Drawing.Point($X, $Y)
    $tb.Size = New-Object System.Drawing.Size($W, 23)
    $tb.Text = $DefaultText
    $tb.BackColor = [System.Drawing.Color]::FromArgb(45, 45, 45)
    $tb.ForeColor = [System.Drawing.Color]::White
    $form.Controls.Add($tb)
    return $tb
}

function New-BrowseButton($X, $Y, $Text = "Ordner...") {
    $btn = New-Object System.Windows.Forms.Button
    $btn.Location = New-Object System.Drawing.Point($X, $Y)
    $btn.Size = New-Object System.Drawing.Size(85, 24)
    $btn.Text = $Text
    $btn.BackColor = [System.Drawing.Color]::FromArgb(60, 60, 60)
    $btn.ForeColor = [System.Drawing.Color]::White
    $btn.FlatStyle = "Flat"
    $form.Controls.Add($btn)
    return $btn
}

function Select-FolderInto($TextBox, $Description) {
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = $Description
    if ($TextBox.Text -and (Test-Path -LiteralPath $TextBox.Text)) {
        $dlg.SelectedPath = $TextBox.Text
    }
    try {
        if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $TextBox.Text = $dlg.SelectedPath
        }
    } finally {
        $dlg.Dispose()
    }
}

[void](New-DarkLabel "Name der Config:" 20 20)
$txtName = New-DarkTextBox $env:COMPUTERNAME 165 17 385

[void](New-DarkLabel "Zieldatei:" 20 56)
$txtTarget = New-DarkTextBox (Join-Path $SCRIPT_DIR "config.$($env:COMPUTERNAME).json") 165 53 295
$btnTarget = New-BrowseButton 465 52 "Datei..."

[void](New-DarkLabel "Git-Datenbank (GitDir):" 20 96)
$txtGitDir = New-DarkTextBox "D:\Git-DB\WOW-retail" 165 93 295
$btnGitDir = New-BrowseButton 465 92

[void](New-DarkLabel "WoW-Ordner (WorkTree):" 20 132)
$txtWorkTree = New-DarkTextBox "C:\World of Warcraft\_retail_" 165 129 295
$btnWorkTree = New-BrowseButton 465 128

[void](New-DarkLabel "Backup-Ordner (Cloud):" 20 168)
$txtMega = New-DarkTextBox "G:\Meine Ablage\Wow-Backup\Backups" 165 165 295
$btnMega = New-BrowseButton 465 164

[void](New-DarkLabel "Passwort-Cache:" 20 204)
$txtKeyCache = New-DarkTextBox "%APPDATA%\WoWBackup-Key.dat" 165 201 385

[void](New-DarkLabel "Git-Branch:" 20 240)
$txtBranch = New-DarkTextBox "master" 165 237 120

[void](New-DarkLabel "Git-Status:" 20 276)
$lblGitStatus = New-DarkLabel "Pruefe Git..." 165 276 385
$lblGitStatus.ForeColor = [System.Drawing.Color]::Cyan

[void](New-DarkLabel "Git-Download:" 20 310)
$txtGitUrl = New-DarkTextBox "https://git-scm.com/download/win" 165 307 295
$txtGitUrl.ReadOnly = $true
$btnCopyUrl = New-BrowseButton 465 306 "Kopieren"

$btnSave = New-Object System.Windows.Forms.Button
$btnSave.Location = New-Object System.Drawing.Point(165, 355)
$btnSave.Size = New-Object System.Drawing.Size(210, 40)
$btnSave.Text = "Konfiguration speichern"
$btnSave.BackColor = [System.Drawing.Color]::FromArgb(16, 137, 62)
$btnSave.ForeColor = [System.Drawing.Color]::White
$btnSave.FlatStyle = "Flat"
$form.Controls.Add($btnSave)

$btnClose = New-Object System.Windows.Forms.Button
$btnClose.Location = New-Object System.Drawing.Point(385, 355)
$btnClose.Size = New-Object System.Drawing.Size(165, 40)
$btnClose.Text = "Schliessen"
$btnClose.BackColor = [System.Drawing.Color]::FromArgb(60, 60, 60)
$btnClose.ForeColor = [System.Drawing.Color]::White
$btnClose.FlatStyle = "Flat"
$form.Controls.Add($btnClose)

$btnCopyUrl.Add_Click({
    [System.Windows.Forms.Clipboard]::SetText($txtGitUrl.Text)
    $btnCopyUrl.Text = "Kopiert!"
})

function Update-GitStatus {
    $gitCmd = Get-Command git.exe -ErrorAction SilentlyContinue
    if (-not $gitCmd) {
        $lblGitStatus.Text = "Nicht installiert! Bitte Git herunterladen:"
        $lblGitStatus.ForeColor = [System.Drawing.Color]::Red
        $txtGitUrl.Visible = $true
        $btnCopyUrl.Visible = $true
        return
    }

    $rawVer = (& git.exe --version 2>$null) -join ""
    $localVer = $null
    if ($rawVer -match '(\d+\.\d+\.\d+)') {
        $localVer = [version]$matches[1]
    }

    if (-not $localVer) {
        $lblGitStatus.Text = "Installiert ($rawVer)"
        $lblGitStatus.ForeColor = [System.Drawing.Color]::LightGreen
        $txtGitUrl.Visible = $false
        $btnCopyUrl.Visible = $false
        return
    }

    $script:GitLocalVer = $localVer
    $lblGitStatus.Text = "Installiert: $localVer (Pruefe Update...)"
    $lblGitStatus.ForeColor = [System.Drawing.Color]::Cyan
    $txtGitUrl.Visible = $false
    $btnCopyUrl.Visible = $false

    $script:GitCheckPs = [PowerShell]::Create()
    [void]$script:GitCheckPs.AddScript({
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/git-for-windows/git/releases/latest" -TimeoutSec 3 -Headers @{ "User-Agent" = "WoW-Backup-Config" }
            if ($rel.tag_name -match 'v?(\d+\.\d+\.\d+)') {
                return $matches[1]
            }
        } catch { }
        return $null
    })
    $script:GitCheckHandle = $script:GitCheckPs.BeginInvoke()

    $script:GitCheckTimer = New-Object System.Windows.Forms.Timer
    $script:GitCheckTimer.Interval = 150
    $script:GitCheckTimer.Add_Tick({
        if (-not $script:GitCheckHandle -or -not $script:GitCheckHandle.IsCompleted) { return }
        $script:GitCheckTimer.Stop()
        $script:GitCheckTimer.Dispose()
        $script:GitCheckTimer = $null
        $latestVer = $null
        try {
            $res = $script:GitCheckPs.EndInvoke($script:GitCheckHandle)
            if ($res -and $res.Count -gt 0 -and $res[0]) {
                $latestVer = [version]$res[0]
            }
        } catch { } finally {
            if ($script:GitCheckPs) {
                $script:GitCheckPs.Dispose()
                $script:GitCheckPs = $null
            }
            $script:GitCheckHandle = $null
        }

        if ($latestVer) {
            if ($script:GitLocalVer -ge $latestVer) {
                $lblGitStatus.Text = "Installiert: $($script:GitLocalVer) (Aktuell)"
                $lblGitStatus.ForeColor = [System.Drawing.Color]::LightGreen
            } else {
                $lblGitStatus.Text = "Installiert: $($script:GitLocalVer) (Update verfuegbar: $latestVer)"
                $lblGitStatus.ForeColor = [System.Drawing.Color]::Yellow
                $txtGitUrl.Visible = $true
                $btnCopyUrl.Visible = $true
            }
        } else {
            $lblGitStatus.Text = "Installiert: $($script:GitLocalVer) (Online-Pruefung nicht moeglich)"
            $lblGitStatus.ForeColor = [System.Drawing.Color]::LightGreen
        }
    })
    $script:GitCheckTimer.Start()
}

$btnGitDir.Add_Click({ Select-FolderInto $txtGitDir "Ordner fuer die lokale Git-Datenbank waehlen" })
$btnWorkTree.Add_Click({ Select-FolderInto $txtWorkTree "World of Warcraft (_retail_) Ordner waehlen" })
$btnMega.Add_Click({ Select-FolderInto $txtMega "Cloud-/Backup-Ordner (z.B. Google Drive) waehlen" })

$btnTarget.Add_Click({
    $dlg = New-Object System.Windows.Forms.SaveFileDialog
    $dlg.Title = "Konfigurationsdatei speichern unter"
    $dlg.Filter = "JSON-Konfiguration (*.json)|*.json"
    $dlg.InitialDirectory = $SCRIPT_DIR
    $dlg.FileName = "config.$($env:COMPUTERNAME).json"
    try {
        if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $txtTarget.Text = $dlg.FileName
        }
    } finally {
        $dlg.Dispose()
    }
})

$btnSave.Add_Click({
    if ([string]::IsNullOrWhiteSpace($txtGitDir.Text) -or
        [string]::IsNullOrWhiteSpace($txtWorkTree.Text) -or
        [string]::IsNullOrWhiteSpace($txtMega.Text) -or
        [string]::IsNullOrWhiteSpace($txtTarget.Text)) {
        [void][System.Windows.Forms.MessageBox]::Show(
            "Bitte Zieldatei, Git-Datenbank, WoW-Ordner und Backup-Ordner ausfuellen.",
            "Fehlende Angaben",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
        return
    }

    $cfg = [ordered]@{
        Name           = $txtName.Text.Trim()
        GitDir         = $txtGitDir.Text.Trim()
        WorkTree       = $txtWorkTree.Text.Trim()
        MegaFolder     = $txtMega.Text.Trim()
        BaseFileName   = "Wow-Base.bundle.enc"
        UpdateFileName = "Wow-Update.bundle.enc"
        KeyCachePath   = if ($txtKeyCache.Text.Trim()) { $txtKeyCache.Text.Trim() } else { "%APPDATA%\WoWBackup-Key.dat" }
        Branch         = if ($txtBranch.Text.Trim()) { $txtBranch.Text.Trim() } else { "master" }
    }

    try {
        $targetPath = $txtTarget.Text.Trim()
        $parent = Split-Path -Parent $targetPath
        if ($parent -and -not (Test-Path -LiteralPath $parent)) {
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
        }
        $json = $cfg | ConvertTo-Json -Depth 3
        [System.IO.File]::WriteAllText($targetPath, $json + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))

        $gitDirPath = [Environment]::ExpandEnvironmentVariables($cfg.GitDir)
        $workTreePath = [Environment]::ExpandEnvironmentVariables($cfg.WorkTree)
        if ((Get-Command git.exe -ErrorAction SilentlyContinue) -and -not (Test-Path -LiteralPath (Join-Path $gitDirPath "HEAD"))) {
            $ans = [System.Windows.Forms.MessageBox]::Show(
                "In '$gitDirPath' wurde noch kein Git-Repository gefunden.`n`nSoll das Repository jetzt direkt angelegt werden?",
                "Git-Repository initialisieren?",
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Question)
            if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
                if (-not (Test-Path -LiteralPath $gitDirPath)) { New-Item -ItemType Directory -Path $gitDirPath -Force | Out-Null }
                if (-not (Test-Path -LiteralPath $workTreePath)) { New-Item -ItemType Directory -Path $workTreePath -Force | Out-Null }
                $env:GIT_DIR = $gitDirPath
                $env:GIT_WORK_TREE = $workTreePath
                $initOut = (& git.exe init 2>&1) -join "`n"
                if ($LASTEXITCODE -ne 0) {
                    throw "git init fehlgeschlagen: $initOut"
                }
                & git.exe symbolic-ref HEAD ("refs/heads/" + $cfg.Branch) 2>$null
                $excludeDir = Join-Path $gitDirPath "info"
                if (-not (Test-Path -LiteralPath $excludeDir)) { New-Item -ItemType Directory -Path $excludeDir -Force | Out-Null }
                @(
                    "# Alles im Hauptordner ignorieren"
                    "/*"
                    ""
                    "# Gewuenschte Ordner erlauben"
                    "!/WTF/"
                    "!/Interface/"
                    "!/Fonts/"
                    "!/Git-Scripte/"
                    "!/WTF/**"
                    "!/Interface/**"
                    "!/Fonts/**"
                    "!/Git-Scripte/**"
                    ""
                    "# Einzelne Dateien im Hauptordner"
                    "!.gitignore"
                    "!backup.bat"
                    "!.curseclient"
                    ""
                    "# Unnoetige WoW-Backup-Dateien ausschliessen"
                    "*.bak"
                    "*.old"
                ) | Set-Content -LiteralPath (Join-Path $excludeDir "exclude") -Encoding UTF8
            }
        }

        [void][System.Windows.Forms.MessageBox]::Show(
            "Konfiguration gespeichert:`n$targetPath`n`nDu kannst sie jetzt direkt in WOW-Backup-Gui.ps1 auswaehlen.",
            "Gespeichert",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information)
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show(
            "Fehler beim Speichern:`n$($_.Exception.Message)",
            "Fehler",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error)
    }
})

$btnClose.Add_Click({ $form.Close() })

$form.Add_FormClosing({
    if ($script:GitCheckTimer) {
        $script:GitCheckTimer.Stop()
        $script:GitCheckTimer.Dispose()
        $script:GitCheckTimer = $null
    }
    if ($script:GitCheckPs) {
        $script:GitCheckPs.Dispose()
        $script:GitCheckPs = $null
    }
})

Update-GitStatus
[void]$form.ShowDialog()
