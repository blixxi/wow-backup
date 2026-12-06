# WoW-Addon Git-Backup (AES-256-CBC + HMAC-SHA256)
#
# In Google Drive liegen nur Snapshots (kein Verlauf):
#  - Basis-Bundle:  kompletter Stand als ein Commit
#  - Update-Bundle: aktueller Stand, enthaelt nur den Unterschied zur Basis (waechst nicht mit jeder Session)
# Die Git-Historie liegt lokal auf jedem PC (ein Commit pro Upload bzw. Abruf).
# Abruf und Upload warnen, bevor ungesicherte Staende ueberschrieben werden.
# Verschluesselung: Encrypt-then-MAC (HMAC-SHA256), PBKDF2-SHA256 mit 600000 Iterationen.

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Security

$SCRIPT_DIR = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$env:GIT_DIR = ""
$env:GIT_WORK_TREE = ""
$MEGA_ORDNER = ""
$BASE_DATEI = ""
$UPDATE_DATEI = ""
$KEY_CACHE = ""
$BRANCH = "master"

$ANKER = "base-sync"
$STATE_REF = "refs/sync/state"   # Ref im Bundle (Snapshot-Commit)
$MEGA_REF = "refs/sync/mega"     # zuletzt gesehener/geschriebener Google-Drive-Stand dieses PCs
$MAGIC = "WBK2"
$KDF_ITERATIONS = 600000
$CHUNK = 1048576
$PACK_OPTS = "-c pack.compression=9 -c pack.window=250 -c pack.depth=250 -c pack.windowMemory=512m"
$script:Busy = $false
$script:ConfigPath = ""
$script:ConfigLoaded = $false
$script:GitAvailable = $false
$script:SuppressConfigEvent = $false

# Module laden
. (Join-Path $SCRIPT_DIR "src\Config.ps1")
. (Join-Path $SCRIPT_DIR "src\Crypto.ps1")
. (Join-Path $SCRIPT_DIR "src\GitSync.ps1")

$form = New-Object System.Windows.Forms.Form
$form.Text = "WoW-Addon Git-Backup (AES-256)"
$form.Size = New-Object System.Drawing.Size(560, 556)
$form.StartPosition = "CenterScreen"
$form.FormBorderStyle = "FixedDialog"
$form.MaximizeBox = $false
$form.BackColor = [System.Drawing.Color]::FromArgb(30, 30, 30)
$form.ForeColor = [System.Drawing.Color]::White

# ---------------------------------------------------------------- UI-Helfer

function Write-Log($Text, $Color = "White", [switch]$NoDoEvents) {
    $logBox.SelectionStart = $logBox.TextLength
    $logBox.SelectionLength = 0
    $logBox.SelectionColor = [System.Drawing.Color]::FromName($Color)
    $logBox.AppendText($Text + [Environment]::NewLine)
    $logBox.ScrollToCaret()
    if (-not $NoDoEvents) {
        [System.Windows.Forms.Application]::DoEvents()
    }
}

function Set-Progress($Percent, $StatusText) {
    if ($Percent -ge 0 -and $Percent -le 100) {
        $progressBar.Value = [int]$Percent
    }
    $lblStatus.Text = $StatusText
    [System.Windows.Forms.Application]::DoEvents()
}

function Set-ButtonsState($Enabled) {
    $canRun = $Enabled -and $script:GitAvailable -and $script:ConfigLoaded
    $btnUpload.Enabled = $canRun
    $btnDownload.Enabled = $canRun
    $btnBase.Enabled = $canRun
    $txtPass.Enabled = $canRun
    $chkSavePass.Enabled = $canRun
    $cmbConfig.Enabled = $Enabled
    $btnBrowseConfig.Enabled = $Enabled
}

function Confirm-Box($Text, $Title) {
    $r = [System.Windows.Forms.MessageBox]::Show(
        $Text,
        $Title,
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Warning,
        [System.Windows.Forms.MessageBoxDefaultButton]::Button2
    )
    return ($r -eq [System.Windows.Forms.DialogResult]::Yes)
}

function Apply-SelectedConfig($ConfigFile) {
    $script:ConfigLoaded = $false
    try {
        $displayName = Import-BackupConfig $ConfigFile
        $form.Text = "WoW-Addon Git-Backup (AES-256) - [$displayName]"

        $savedPw = Load-LocalPassword
        if ($savedPw.Length -gt 0) {
            $txtPass.Text = $savedPw
            $chkSavePass.Checked = $true
        } else {
            $txtPass.Text = ""
            $chkSavePass.Checked = $false
        }

        Set-ButtonsState $true
        $progressBar.Value = 0
        $lblStatus.Text = "Status: Bereit ($displayName)"
        Write-Log "Konfiguration aktiv: $displayName ($([System.IO.Path]::GetFileName($ConfigFile)))" "Cyan"
        Write-Log "  GitDir:     $env:GIT_DIR" "DarkGray"
        Write-Log "  WorkTree:   $env:GIT_WORK_TREE" "DarkGray"
        Write-Log "  MegaFolder: $MEGA_ORDNER" "DarkGray"
        $cs = Get-CloudSyncState $MEGA_ORDNER
        if ($cs) {
            $lblStatus.Text = "Status: Bereit | Cloud: $($cs.Computer) ($($cs.Timestamp))"
            Write-Log "  Letzter Cloud-Stand: $($cs.Computer) am $($cs.Timestamp) ($($cs.Type), #$($cs.Sequence))" "Yellow"
        }
        $conflicts = Get-CloudConflictFiles $MEGA_ORDNER
        if ($conflicts.Count -gt 0) {
            Write-Log ("WARNUNG: Google-Drive-Konfliktdatei(en) gefunden: " + ($conflicts -join ", ")) "Red"
        }
    } catch {
        $form.Text = "WoW-Addon Git-Backup (AES-256)"
        $txtPass.Text = ""
        $chkSavePass.Checked = $false
        Set-ButtonsState $true
        Write-Log ("FEHLER beim Laden der Konfiguration: " + $_.Exception.Message) "Red"
        Set-Progress 0 "Konfiguration fehlerhaft"
    }
}

function Check-PasswordAndSave() {
    $pw = $txtPass.Text
    if ([string]::IsNullOrWhiteSpace($pw)) {
        Write-Log "FEHLER: Bitte oben zuerst ein Backup-Passwort eingeben!" "Red"
        Set-Progress 0 "Abgebrochen (Passwort fehlt)"
        return $false
    }
    if ($chkSavePass.Checked) {
        Save-LocalPassword $pw
    } elseif (Test-Path -LiteralPath $KEY_CACHE) {
        Remove-Item -LiteralPath $KEY_CACHE -Force
    }
    return $true
}

# Gemeinsamer Rahmen: Config/Passwort pruefen, Buttons sperren, Fehler abfangen, Buttons wieder freigeben
function Invoke-Action([scriptblock]$Action) {
    if (-not $script:ConfigLoaded) {
        Write-Log "FEHLER: Keine gueltige Konfiguration geladen!" "Red"
        Set-Progress 0 "Abgebrochen (Konfiguration fehlt)"
        return
    }
    if (-not (Check-PasswordAndSave)) { return }
    $script:Busy = $true
    Set-ButtonsState $false
    $logBox.Clear()
    try {
        & $Action
    } catch {
        Write-Log ("FEHLER: " + $_.Exception.Message) "Red"
        Set-Progress 0 "Abgebrochen (Fehler)"
    } finally {
        Set-ButtonsState $true
        $script:Busy = $false
    }
}

# ---------------------------------------------------------------- Oberflaeche

$lblConfig = New-Object System.Windows.Forms.Label
$lblConfig.Location = New-Object System.Drawing.Point(20, 18)
$lblConfig.Size = New-Object System.Drawing.Size(115, 22)
$lblConfig.Text = "Konfiguration:"
$lblConfig.ForeColor = [System.Drawing.Color]::LightGray
$form.Controls.Add($lblConfig)

$cmbConfig = New-Object System.Windows.Forms.ComboBox
$cmbConfig.Location = New-Object System.Drawing.Point(135, 15)
$cmbConfig.Size = New-Object System.Drawing.Size(290, 23)
$cmbConfig.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$cmbConfig.DisplayMember = "Label"
$cmbConfig.BackColor = [System.Drawing.Color]::FromArgb(45, 45, 45)
$cmbConfig.ForeColor = [System.Drawing.Color]::White
$cmbConfig.FlatStyle = "Flat"
$form.Controls.Add($cmbConfig)

$btnBrowseConfig = New-Object System.Windows.Forms.Button
$btnBrowseConfig.Location = New-Object System.Drawing.Point(435, 14)
$btnBrowseConfig.Size = New-Object System.Drawing.Size(85, 24)
$btnBrowseConfig.Text = "Waehlen..."
$btnBrowseConfig.BackColor = [System.Drawing.Color]::FromArgb(60, 60, 60)
$btnBrowseConfig.ForeColor = [System.Drawing.Color]::White
$btnBrowseConfig.FlatStyle = "Flat"
$form.Controls.Add($btnBrowseConfig)

$lblPass = New-Object System.Windows.Forms.Label
$lblPass.Location = New-Object System.Drawing.Point(20, 54)
$lblPass.Size = New-Object System.Drawing.Size(115, 22)
$lblPass.Text = "Backup-Passwort:"
$lblPass.ForeColor = [System.Drawing.Color]::LightGray
$form.Controls.Add($lblPass)

$txtPass = New-Object System.Windows.Forms.TextBox
$txtPass.Location = New-Object System.Drawing.Point(135, 51)
$txtPass.Size = New-Object System.Drawing.Size(200, 23)
$txtPass.UseSystemPasswordChar = $true
$txtPass.BackColor = [System.Drawing.Color]::FromArgb(45, 45, 45)
$txtPass.ForeColor = [System.Drawing.Color]::White
$form.Controls.Add($txtPass)

$chkSavePass = New-Object System.Windows.Forms.CheckBox
$chkSavePass.Location = New-Object System.Drawing.Point(345, 52)
$chkSavePass.Size = New-Object System.Drawing.Size(185, 22)
$chkSavePass.Text = "Passwort auf PC merken"
$chkSavePass.ForeColor = [System.Drawing.Color]::LightGray
$form.Controls.Add($chkSavePass)

$btnUpload = New-Object System.Windows.Forms.Button
$btnUpload.Location = New-Object System.Drawing.Point(20, 88)
$btnUpload.Size = New-Object System.Drawing.Size(160, 45)
$btnUpload.Text = "Session sichern (Upload)"
$btnUpload.BackColor = [System.Drawing.Color]::FromArgb(0, 120, 215)
$btnUpload.FlatStyle = "Flat"
$form.Controls.Add($btnUpload)

$btnDownload = New-Object System.Windows.Forms.Button
$btnDownload.Location = New-Object System.Drawing.Point(190, 88)
$btnDownload.Size = New-Object System.Drawing.Size(160, 45)
$btnDownload.Text = "Stand abrufen (Download)"
$btnDownload.BackColor = [System.Drawing.Color]::FromArgb(16, 137, 62)
$btnDownload.FlatStyle = "Flat"
$form.Controls.Add($btnDownload)

$btnBase = New-Object System.Windows.Forms.Button
$btnBase.Location = New-Object System.Drawing.Point(360, 88)
$btnBase.Size = New-Object System.Drawing.Size(160, 45)
$btnBase.Text = "Neues Basis-Bundle"
$btnBase.BackColor = [System.Drawing.Color]::FromArgb(200, 80, 30)
$btnBase.FlatStyle = "Flat"
$form.Controls.Add($btnBase)

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Location = New-Object System.Drawing.Point(20, 146)
$lblStatus.Size = New-Object System.Drawing.Size(500, 20)
$lblStatus.Text = "Status: Bereit"
$lblStatus.ForeColor = [System.Drawing.Color]::Cyan
$form.Controls.Add($lblStatus)

$progressBar = New-Object System.Windows.Forms.ProgressBar
$progressBar.Location = New-Object System.Drawing.Point(20, 169)
$progressBar.Size = New-Object System.Drawing.Size(500, 18)
$progressBar.Minimum = 0
$progressBar.Maximum = 100
$progressBar.Value = 0
$form.Controls.Add($progressBar)

$logBox = New-Object System.Windows.Forms.RichTextBox
$logBox.Location = New-Object System.Drawing.Point(20, 199)
$logBox.Size = New-Object System.Drawing.Size(500, 295)
$logBox.BackColor = [System.Drawing.Color]::FromArgb(18, 18, 18)
$logBox.ForeColor = [System.Drawing.Color]::LightGray
$logBox.Font = New-Object System.Drawing.Font("Consolas", 9.0)
$logBox.ReadOnly = $true
$form.Controls.Add($logBox)

$cmbConfig.Add_SelectedIndexChanged({
    if ($script:SuppressConfigEvent -or $script:Busy) { return }
    $sel = $cmbConfig.SelectedItem
    if ($sel -and $sel.Path) {
        $logBox.Clear()
        Apply-SelectedConfig $sel.Path
    }
})

$btnBrowseConfig.Add_Click({
    if ($script:Busy) { return }
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = "Konfigurationsdatei auswaehlen"
    $dlg.Filter = "JSON-Konfiguration (*.json)|*.json"
    $dlg.InitialDirectory = $SCRIPT_DIR
    try {
        if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $chosen = [System.IO.Path]::GetFullPath($dlg.FileName)
            $existingIdx = -1
            for ($i = 0; $i -lt $cmbConfig.Items.Count; $i++) {
                if ($cmbConfig.Items[$i].Path -eq $chosen) {
                    $existingIdx = $i
                    break
                }
            }
            $script:SuppressConfigEvent = $true
            try {
                if ($existingIdx -ge 0) {
                    $cmbConfig.SelectedIndex = $existingIdx
                } else {
                    $entry = [PSCustomObject]@{
                        Label = Get-ConfigEntryLabel $chosen
                        Path  = $chosen
                    }
                    $idx = $cmbConfig.Items.Add($entry)
                    $cmbConfig.SelectedIndex = $idx
                }
            } finally {
                $script:SuppressConfigEvent = $false
            }
            $logBox.Clear()
            Apply-SelectedConfig $chosen
        }
    } finally {
        $dlg.Dispose()
    }
})

$btnUpload.Add_Click({ Invoke-Action { Do-Upload } })
$btnDownload.Add_Click({ Invoke-Action { Do-Download } })
$btnBase.Add_Click({ Invoke-Action { Do-NewBase } })

# Fenster nicht mitten in einer Aktion schliessen (sonst bleibt ggf. ein Git-Prozess zurueck)
$form.Add_FormClosing({
    if ($script:Busy) {
        $args[1].Cancel = $true
        [void][System.Windows.Forms.MessageBox]::Show(
            "Bitte warten, bis die laufende Aktion beendet ist.",
            "Aktion laeuft",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information)
    }
})

$script:GitAvailable = [bool](Get-Command git.exe -ErrorAction SilentlyContinue)
$candidates = Get-ConfigCandidates
$script:SuppressConfigEvent = $true
try {
    foreach ($c in $candidates) {
        [void]$cmbConfig.Items.Add($c)
    }
    if ($cmbConfig.Items.Count -gt 0) {
        $cmbConfig.SelectedIndex = 0
    }
} finally {
    $script:SuppressConfigEvent = $false
}

if (-not $script:GitAvailable) {
    Write-Log "FEHLER: git.exe wurde nicht im PATH gefunden!" "Red"
    Set-ButtonsState $true
} elseif ($cmbConfig.Items.Count -gt 0) {
    Apply-SelectedConfig $cmbConfig.SelectedItem.Path
    Write-Log "Bereit. Bitte Passwort pruefen und oben eine Aktion waehlen."
} else {
    Set-ButtonsState $true
    Write-Log "HINWEIS: Keine config*.json gefunden. Bitte config.example.json kopieren oder ueber 'Waehlen...' laden." "Yellow"
}
[void]$form.ShowDialog()
