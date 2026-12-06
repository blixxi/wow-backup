# WoW-Addon Git-Backup (AES-256-CBC + HMAC-SHA256)
#
# In MEGA liegen nur Snapshots (kein Verlauf):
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
$MEGA_REF = "refs/sync/mega"     # zuletzt gesehener/geschriebener MEGA-Stand dieses PCs
$MAGIC = "WBK2"
$KDF_ITERATIONS = 600000
$CHUNK = 1048576
$PACK_OPTS = "-c pack.compression=9 -c pack.window=250 -c pack.depth=250 -c pack.windowMemory=512m"
$script:Busy = $false
$script:ConfigPath = ""
$script:ConfigLoaded = $false
$script:GitAvailable = $false
$script:SuppressConfigEvent = $false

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

# ---------------------------------------------------------------- Passwort-Cache (DPAPI)

function Save-LocalPassword($PlainPassword) {
    if (-not $KEY_CACHE) { return }
    $dir = Split-Path -Parent $KEY_CACHE
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($PlainPassword)
    $enc = [System.Security.Cryptography.ProtectedData]::Protect($bytes, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    [System.IO.File]::WriteAllBytes($KEY_CACHE, $enc)
}

function Load-LocalPassword() {
    if (-not $KEY_CACHE) { return "" }
    try {
        if (Test-Path -LiteralPath $KEY_CACHE -ErrorAction Stop) {
            $enc = [System.IO.File]::ReadAllBytes($KEY_CACHE)
            $bytes = [System.Security.Cryptography.ProtectedData]::Unprotect($enc, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
            return [System.Text.Encoding]::UTF8.GetString($bytes)
        }
    } catch {
        return ""
    }
    return ""
}

# ---------------------------------------------------------------- Konfiguration

function Resolve-ConfigPath($RawPath, $BaseDir) {
    if ([string]::IsNullOrWhiteSpace($RawPath)) { return "" }
    $expanded = [Environment]::ExpandEnvironmentVariables($RawPath.Trim())
    if (-not [System.IO.Path]::IsPathRooted($expanded)) {
        $expanded = Join-Path $BaseDir $expanded
    }
    return [System.IO.Path]::GetFullPath($expanded)
}

function Import-BackupConfig($ConfigFile) {
    if (-not (Test-Path -LiteralPath $ConfigFile)) {
        throw "Konfigurationsdatei nicht gefunden: $ConfigFile"
    }
    $cfg = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($req in @("GitDir", "WorkTree", "MegaFolder")) {
        if ([string]::IsNullOrWhiteSpace($cfg.$req)) {
            throw "Pflichtfeld '$req' fehlt in $ConfigFile"
        }
    }
    $cfgDir = Split-Path -Parent ([System.IO.Path]::GetFullPath($ConfigFile))

    $env:GIT_DIR = Resolve-ConfigPath $cfg.GitDir $cfgDir
    $env:GIT_WORK_TREE = Resolve-ConfigPath $cfg.WorkTree $cfgDir
    $script:MEGA_ORDNER = Resolve-ConfigPath $cfg.MegaFolder $cfgDir

    $baseName = if (-not [string]::IsNullOrWhiteSpace($cfg.BaseFileName)) { $cfg.BaseFileName.Trim() } else { "Wow-Base.bundle.enc" }
    $updName = if (-not [string]::IsNullOrWhiteSpace($cfg.UpdateFileName)) { $cfg.UpdateFileName.Trim() } else { "Wow-Update.bundle.enc" }
    $script:BASE_DATEI = Join-Path $script:MEGA_ORDNER $baseName
    $script:UPDATE_DATEI = Join-Path $script:MEGA_ORDNER $updName

    $script:KEY_CACHE = if (-not [string]::IsNullOrWhiteSpace($cfg.KeyCachePath)) {
        Resolve-ConfigPath $cfg.KeyCachePath $cfgDir
    } else {
        Join-Path $env:APPDATA "WoWBackup-Key.dat"
    }
    $script:BRANCH = if (-not [string]::IsNullOrWhiteSpace($cfg.Branch)) { $cfg.Branch.Trim() } else { "master" }
    $script:ConfigPath = [System.IO.Path]::GetFullPath($ConfigFile)
    $script:ConfigLoaded = $true

    if (-not [string]::IsNullOrWhiteSpace($cfg.Name)) { return $cfg.Name.Trim() }
    return [System.IO.Path]::GetFileNameWithoutExtension($ConfigFile)
}

function Get-ConfigEntryLabel($FilePath) {
    $fileName = [System.IO.Path]::GetFileName($FilePath)
    try {
        $cfg = Get-Content -LiteralPath $FilePath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not [string]::IsNullOrWhiteSpace($cfg.Name)) {
            return "$($cfg.Name.Trim()) ($fileName)"
        }
    } catch { }
    return $fileName
}

function Get-ConfigCandidates() {
    $files = Get-ChildItem -LiteralPath $SCRIPT_DIR -Filter "config*.json" -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne "config.example.json" }

    $priority = @{ "config.live.json" = 0; "config.json" = 1; "config.test.json" = 2 }
    $sorted = $files | Sort-Object @{ Expression = {
        if ($priority.ContainsKey($_.Name)) { $priority[$_.Name] } else { 10 }
    }}, Name

    $list = New-Object 'System.Collections.Generic.List[object]'
    foreach ($f in $sorted) {
        [void]$list.Add([PSCustomObject]@{
            Label = Get-ConfigEntryLabel $f.FullName
            Path  = $f.FullName
        })
    }
    return $list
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
        $lblStatus.Text = "Status: Bereit ($displayName)"
        Write-Log "Konfiguration aktiv: $displayName ($([System.IO.Path]::GetFileName($ConfigFile)))" "Cyan"
        Write-Log "  GitDir:     $env:GIT_DIR" "DarkGray"
        Write-Log "  WorkTree:   $env:GIT_WORK_TREE" "DarkGray"
        Write-Log "  MegaFolder: $MEGA_ORDNER" "DarkGray"
    } catch {
        $form.Text = "WoW-Addon Git-Backup (AES-256)"
        $txtPass.Text = ""
        $chkSavePass.Checked = $false
        Set-ButtonsState $true
        Write-Log ("FEHLER beim Laden der Konfiguration: " + $_.Exception.Message) "Red"
        Set-Progress 0 "Konfiguration fehlerhaft"
    }
}

# ---------------------------------------------------------------- Verschluesselung

function Read-Exact($Stream, [byte[]]$Buffer, [int]$Count) {
    $total = 0
    while ($total -lt $Count) {
        $n = $Stream.Read($Buffer, $total, $Count - $total)
        if ($n -le 0) { break }
        $total += $n
    }
    return $total
}

function Test-BytesEqual([byte[]]$A, [byte[]]$B) {
    if ($A.Length -ne $B.Length) { return $false }
    $diff = 0
    for ($i = 0; $i -lt $A.Length; $i++) {
        $diff = $diff -bor ($A[$i] -bxor $B[$i])
    }
    return ($diff -eq 0)
}

# Liefert zwei getrennte 32-Byte-Schluessel (AES + HMAC) aus Passwort und Salt.
function New-KeyMaterial($Password, [byte[]]$Salt) {
    $kdf = [System.Security.Cryptography.Rfc2898DeriveBytes]::new(
        $Password, $Salt, $KDF_ITERATIONS, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    try {
        $material = $kdf.GetBytes(64)
    } finally {
        $kdf.Dispose()
    }
    $aesKey = New-Object byte[] 32
    $macKey = New-Object byte[] 32
    [Array]::Copy($material, 0, $aesKey, 0, 32)
    [Array]::Copy($material, 32, $macKey, 0, 32)
    return @{ AesKey = $aesKey; MacKey = $macKey }
}

# HMAC-SHA256 ueber die ersten $Length Bytes einer Datei.
function Get-FileMac($Path, [long]$Length, [byte[]]$MacKey) {
    $hmac = [System.Security.Cryptography.HMACSHA256]::new($MacKey)
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $buf = New-Object byte[] $CHUNK
        $left = $Length
        while ($left -gt 0) {
            $want = [int][Math]::Min($left, [long]$buf.Length)
            $n = Read-Exact $fs $buf $want
            if ($n -le 0) { throw "Unerwartetes Dateiende." }
            [void]$hmac.TransformBlock($buf, 0, $n, $null, 0)
            $left -= $n
        }
        [void]$hmac.TransformFinalBlock($buf, 0, 0)
        return ,$hmac.Hash
    } finally {
        $fs.Dispose()
        $hmac.Dispose()
    }
}

# Neues Format: "WBK2" | Salt(16) | IV(16) | AES-CBC-Ciphertext | HMAC-SHA256(32) ueber alles davor
function Protect-BundleFile($SourcePath, $DestPath, $Password) {
    $salt = New-Object byte[] 16
    $iv = New-Object byte[] 16
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($salt)
        $rng.GetBytes($iv)
    } finally {
        $rng.Dispose()
    }
    $keys = New-KeyMaterial $Password $salt
    $magic = [System.Text.Encoding]::ASCII.GetBytes($MAGIC)

    $aes = $null; $encryptor = $null; $inStream = $null; $outStream = $null
    try {
        $aes = [System.Security.Cryptography.Aes]::Create()
        $aes.KeySize = 256
        $aes.Key = $keys.AesKey
        $aes.IV = $iv
        $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
        $encryptor = $aes.CreateEncryptor()

        $inStream = [System.IO.File]::OpenRead($SourcePath)
        $outStream = [System.IO.File]::Create($DestPath)
        $outStream.Write($magic, 0, $magic.Length)
        $outStream.Write($salt, 0, 16)
        $outStream.Write($iv, 0, 16)

        $buf = New-Object byte[] $CHUNK
        $outBuf = New-Object byte[] ($CHUNK + 16)
        while ($true) {
            $n = Read-Exact $inStream $buf $CHUNK
            if ($n -lt $CHUNK) {
                $final = $encryptor.TransformFinalBlock($buf, 0, $n)
                $outStream.Write($final, 0, $final.Length)
                break
            }
            $w = $encryptor.TransformBlock($buf, 0, $CHUNK, $outBuf, 0)
            $outStream.Write($outBuf, 0, $w)
        }
    } finally {
        if ($outStream) { $outStream.Dispose() }
        if ($inStream) { $inStream.Dispose() }
        if ($encryptor) { $encryptor.Dispose() }
        if ($aes) { $aes.Dispose() }
    }

    $len = (New-Object System.IO.FileInfo $DestPath).Length
    $mac = Get-FileMac $DestPath $len $keys.MacKey
    $fs = [System.IO.File]::Open($DestPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write)
    try {
        $fs.Write($mac, 0, $mac.Length)
    } finally {
        $fs.Dispose()
    }
}

function Unprotect-BundleFileV2($SourcePath, $DestPath, $Password) {
    $headerLen = 36
    $macLen = 32
    $total = (New-Object System.IO.FileInfo $SourcePath).Length
    $cipherLen = $total - $headerLen - $macLen
    if ($cipherLen -lt 16 -or ($cipherLen % 16) -ne 0) {
        throw "Datei ist beschaedigt oder abgeschnitten."
    }

    $salt = New-Object byte[] 16
    $iv = New-Object byte[] 16
    $storedMac = New-Object byte[] 32
    $fs = [System.IO.File]::OpenRead($SourcePath)
    try {
        [void]$fs.Seek(4, [System.IO.SeekOrigin]::Begin)
        if ((Read-Exact $fs $salt 16) -ne 16 -or (Read-Exact $fs $iv 16) -ne 16) {
            throw "Datei ist beschaedigt oder zu kurz."
        }
        [void]$fs.Seek($total - $macLen, [System.IO.SeekOrigin]::Begin)
        if ((Read-Exact $fs $storedMac 32) -ne 32) {
            throw "Datei ist beschaedigt oder zu kurz."
        }
    } finally {
        $fs.Dispose()
    }

    $keys = New-KeyMaterial $Password $salt

    # Erst die Integritaet pruefen, dann entschluesseln
    $calcMac = Get-FileMac $SourcePath ($total - $macLen) $keys.MacKey
    if (-not (Test-BytesEqual $calcMac $storedMac)) {
        throw "Passwort falsch oder Datei beschaedigt/veraendert."
    }

    $aes = $null; $decryptor = $null; $inStream = $null; $outStream = $null
    try {
        $aes = [System.Security.Cryptography.Aes]::Create()
        $aes.KeySize = 256
        $aes.Key = $keys.AesKey
        $aes.IV = $iv
        $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
        $decryptor = $aes.CreateDecryptor()

        $inStream = [System.IO.File]::OpenRead($SourcePath)
        [void]$inStream.Seek($headerLen, [System.IO.SeekOrigin]::Begin)
        $outStream = [System.IO.File]::Create($DestPath)

        $buf = New-Object byte[] $CHUNK
        $outBuf = New-Object byte[] ($CHUNK + 16)
        $remaining = $cipherLen
        while ($remaining -gt $CHUNK) {
            if ((Read-Exact $inStream $buf $CHUNK) -ne $CHUNK) { throw "Unerwartetes Dateiende." }
            $w = $decryptor.TransformBlock($buf, 0, $CHUNK, $outBuf, 0)
            $outStream.Write($outBuf, 0, $w)
            $remaining -= $CHUNK
        }
        if ((Read-Exact $inStream $buf ([int]$remaining)) -ne $remaining) { throw "Unerwartetes Dateiende." }
        $final = $decryptor.TransformFinalBlock($buf, 0, [int]$remaining)
        $outStream.Write($final, 0, $final.Length)
    } finally {
        if ($outStream) { $outStream.Dispose() }
        if ($inStream) { $inStream.Dispose() }
        if ($decryptor) { $decryptor.Dispose() }
        if ($aes) { $aes.Dispose() }
    }
}

# Altes Format (Salt | IV | AES-CBC, ohne MAC, PBKDF2-SHA1 mit 100000 Iterationen) - nur noch zum Lesen
function Unprotect-LegacyBundleFile($SourcePath, $DestPath, $Password) {
    $inStream = $null; $outStream = $null; $cryptoStream = $null; $aes = $null; $pbkdf2 = $null
    try {
        $inStream = [System.IO.File]::OpenRead($SourcePath)
        $salt = New-Object byte[] 16
        $iv = New-Object byte[] 16
        if ((Read-Exact $inStream $salt 16) -ne 16 -or (Read-Exact $inStream $iv 16) -ne 16) {
            throw "Datei ist beschaedigt oder zu kurz."
        }

        $pbkdf2 = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Password, $salt, 100000)
        $key = $pbkdf2.GetBytes(32)

        $aes = [System.Security.Cryptography.Aes]::Create()
        $aes.KeySize = 256
        $aes.Key = $key
        $aes.IV = $iv
        $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7

        $outStream = [System.IO.File]::Create($DestPath)
        $cryptoStream = New-Object System.Security.Cryptography.CryptoStream($inStream, $aes.CreateDecryptor(), [System.Security.Cryptography.CryptoStreamMode]::Read)
        $cryptoStream.CopyTo($outStream)
    } finally {
        if ($cryptoStream) { $cryptoStream.Dispose() }
        if ($outStream) { $outStream.Dispose() }
        if ($inStream) { $inStream.Dispose() }
        if ($aes) { $aes.Dispose() }
        if ($pbkdf2) { $pbkdf2.Dispose() }
    }
}

function Unprotect-BundleFile($SourcePath, $DestPath, $Password) {
    $head = New-Object byte[] 4
    $fs = [System.IO.File]::OpenRead($SourcePath)
    try {
        $n = Read-Exact $fs $head 4
    } finally {
        $fs.Dispose()
    }
    if ($n -eq 4 -and [System.Text.Encoding]::ASCII.GetString($head) -eq $MAGIC) {
        Unprotect-BundleFileV2 $SourcePath $DestPath $Password
    } else {
        Write-Log "Hinweis: Datei liegt im alten Format ohne Integritaetspruefung vor (wird beim naechsten Schreiben im neuen Format gespeichert)." "Yellow"
        Unprotect-LegacyBundleFile $SourcePath $DestPath $Password
    }
}

# Entschluesselt die frisch erzeugte Datei erneut und vergleicht den SHA-256 mit dem Klartext-Bundle.
function Test-Roundtrip($PlainPath, $EncPath, $Password) {
    $chk = "$EncPath.chk"
    try {
        Unprotect-BundleFile $EncPath $chk $Password
        $h1 = (Get-FileHash -LiteralPath $PlainPath -Algorithm SHA256).Hash
        $h2 = (Get-FileHash -LiteralPath $chk -Algorithm SHA256).Hash
        return ($h1 -eq $h2)
    } catch {
        return $false
    } finally {
        if (Test-Path -LiteralPath $chk) { Remove-Item -LiteralPath $chk -Force }
    }
}

function Remove-TempFiles($Paths) {
    foreach ($p in $Paths) {
        if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
    }
}

# ---------------------------------------------------------------- Git

function Handle-GitLine($Txt, [bool]$IsErr, $State, [bool]$LiveLog, $BasePct, $MaxPct) {
    if ($IsErr) {
        if ($Txt -match '^(?:remote:\s+)?(?!fatal:|error:|warning:)[^:]+:\s+(\d{1,3})%\s+\(\d+/\d+\)') {
            $gitPct = [int]$matches[1]
            $lblStatus.Text = "Git: $Txt"
            if ($BasePct -ge 0 -and $MaxPct -gt $BasePct) {
                $calc = [int][math]::Round($BasePct + ($MaxPct - $BasePct) * ($gitPct / 100.0))
                if ($calc -ge 0 -and $calc -le 100) { $progressBar.Value = $calc }
            }
        } else {
            [void]$State.Err.Add($Txt)
            if ($LiveLog) { Write-Log "  > $Txt" "DarkGray" -NoDoEvents }
        }
    } else {
        [void]$State.Out.Add($Txt)
        if ($LiveLog) { Write-Log "  > $Txt" "DarkGray" -NoDoEvents }
    }
}

function Feed-GitChunk($Buf, [int]$Count, $LineSb, [bool]$IsErr, $State, [bool]$LiveLog, $BasePct, $MaxPct) {
    for ($i = 0; $i -lt $Count; $i++) {
        $c = $Buf[$i]
        if ($c -eq "`r" -or $c -eq "`n") {
            if ($LineSb.Length -gt 0) {
                $txt = $LineSb.ToString().Trim()
                [void]$LineSb.Clear()
                if ($txt.Length -gt 0) { Handle-GitLine $txt $IsErr $State $LiveLog $BasePct $MaxPct }
            }
        } else {
            [void]$LineSb.Append($c)
        }
    }
}

function Flush-GitLine($LineSb, [bool]$IsErr, $State, [bool]$LiveLog, $BasePct, $MaxPct) {
    if ($LineSb.Length -gt 0) {
        $txt = $LineSb.ToString().Trim()
        [void]$LineSb.Clear()
        if ($txt.Length -gt 0) { Handle-GitLine $txt $IsErr $State $LiveLog $BasePct $MaxPct }
    }
}

function Run-Git($Arguments, [switch]$LiveLog, $BasePct = -1, $MaxPct = -1) {
    $pinfo = New-Object System.Diagnostics.ProcessStartInfo
    $pinfo.FileName = "git.exe"
    $pinfo.Arguments = $Arguments
    $pinfo.RedirectStandardOutput = $true
    $pinfo.RedirectStandardError = $true
    $pinfo.UseShellExecute = $false
    $pinfo.CreateNoWindow = $true

    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $pinfo
    [void]$p.Start()

    $live = $LiveLog.IsPresent
    $state = @{
        Out = New-Object 'System.Collections.Generic.List[string]'
        Err = New-Object 'System.Collections.Generic.List[string]'
    }
    $outLine = New-Object System.Text.StringBuilder
    $errLine = New-Object System.Text.StringBuilder
    $outBuf = New-Object char[] 4096
    $errBuf = New-Object char[] 4096

    $outTask = $p.StandardOutput.ReadAsync($outBuf, 0, $outBuf.Length)
    $errTask = $p.StandardError.ReadAsync($errBuf, 0, $errBuf.Length)
    $outDone = $false
    $errDone = $false
    $uiWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $lastUiMs = 0L

    # Laeuft, bis beide Streams das Ende erreicht haben - so geht keine Ausgabe verloren
    while (-not ($outDone -and $errDone)) {
        $didWork = $false
        $burst = 0
        while (-not $outDone -and $outTask.IsCompleted -and $burst -lt 16) {
            $didWork = $true
            $burst++
            $count = $outTask.Result
            if ($count -le 0) {
                $outDone = $true
                Flush-GitLine $outLine $false $state $live $BasePct $MaxPct
            } else {
                Feed-GitChunk $outBuf $count $outLine $false $state $live $BasePct $MaxPct
                $outTask = $p.StandardOutput.ReadAsync($outBuf, 0, $outBuf.Length)
            }
        }
        $burst = 0
        while (-not $errDone -and $errTask.IsCompleted -and $burst -lt 16) {
            $didWork = $true
            $burst++
            $count = $errTask.Result
            if ($count -le 0) {
                $errDone = $true
                Flush-GitLine $errLine $true $state $live $BasePct $MaxPct
            } else {
                Feed-GitChunk $errBuf $count $errLine $true $state $live $BasePct $MaxPct
                $errTask = $p.StandardError.ReadAsync($errBuf, 0, $errBuf.Length)
            }
        }
        $elapsedMs = $uiWatch.ElapsedMilliseconds
        if (-not $didWork -or (($elapsedMs - $lastUiMs) -ge 40)) {
            [System.Windows.Forms.Application]::DoEvents()
            $lastUiMs = $elapsedMs
        }
        if (-not $didWork) {
            Start-Sleep -Milliseconds 10
        }
    }

    $p.WaitForExit()
    $code = $p.ExitCode
    $p.Dispose()

    return @{
        Code = $code
        Out  = ($state.Out -join "`n").Trim()
        Err  = ($state.Err -join "`n").Trim()
    }
}

function Get-GitMsg($Res) {
    if ($Res.Err) { return $Res.Err } else { return $Res.Out }
}

# Fuegt alles hinzu und committet nur, wenn es wirklich etwas zu committen gibt.
# Fehler (z.B. fehlende Git-Identitaet) werden dadurch nicht mehr als "keine Aenderungen" verschluckt.
function Save-LocalState($Message) {
    $res = Run-Git "add -v -A" -LiveLog
    if ($res.Code -ne 0) { return @{ Ok = $false; Committed = $false; Msg = (Get-GitMsg $res) } }

    $st = Run-Git "status --porcelain"
    if ($st.Code -ne 0) { return @{ Ok = $false; Committed = $false; Msg = (Get-GitMsg $st) } }
    if ([string]::IsNullOrWhiteSpace($st.Out)) { return @{ Ok = $true; Committed = $false; Msg = "" } }

    # Feste Identitaet, damit der Commit nicht an einer fehlenden user.name/user.email-Konfiguration scheitert
    $res = Run-Git ('-c user.name=WoW-Backup -c user.email=wow-backup@localhost commit -m "' + $Message + '"') -LiveLog
    if ($res.Code -ne 0) { return @{ Ok = $false; Committed = $false; Msg = (Get-GitMsg $res) } }
    return @{ Ok = $true; Committed = $true; Msg = "" }
}

$NL = [Environment]::NewLine

function Fail($Msg, $Status = "Abgebrochen (Fehler)") {
    Write-Log $Msg "Red"
    Set-Progress 0 $Status
}

# SHA einer Ref bzw. eines Ausdrucks (z.B. "HEAD^{tree}") oder $null
function Get-Sha($Spec) {
    $r = Run-Git "rev-parse --verify --quiet $Spec"
    if ($r.Code -eq 0 -and $r.Out) { return $r.Out }
    return $null
}

# Snapshot-Commit mit dem Inhalt von $TreeSpec, optional mit Elternteil
function New-SnapshotCommit($TreeSpec, $Parent, $Message) {
    $p = ""
    if ($Parent) { $p = " -p $Parent" }
    $res = Run-Git ('-c user.name=WoW-Backup -c user.email=wow-backup@localhost commit-tree ' + $TreeSpec + $p + ' -m "' + $Message + '"')
    if ($res.Code -ne 0) { return $null }
    return $res.Out
}

# Prueft, ob in MEGA ein Stand liegt, den dieser PC nicht kennt (anderer Rechner war zwischenzeitlich aktiv).
# Gibt $true zurueck, wenn weitergemacht werden darf.
function Confirm-RemoteUpdate($Password, [switch]$AllowOverwriteOnError) {
    $quelle = $null
    if (Test-Path -LiteralPath $UPDATE_DATEI) { $quelle = $UPDATE_DATEI }
    elseif (Test-Path -LiteralPath $BASE_DATEI) { $quelle = $BASE_DATEI }
    if (-not $quelle) { return $true }

    Write-Log "Pruefe, ob in MEGA ein unbekannter Stand liegt..."
    $tempRemote = "$env:TEMP\Wow-remote-check.bundle"
    try {
        Unprotect-BundleFile $quelle $tempRemote $Password
        $mark = Get-Sha $MEGA_REF
        $heads = Run-Git ('bundle list-heads "' + $tempRemote + '"')
        $pattern = '(?m)([0-9a-f]{40,64})\s+' + [regex]::Escape($STATE_REF) + '\s*$'
        if ($heads.Code -eq 0 -and $heads.Out -match $pattern) {
            if ($mark -and $mark -eq $matches[1]) { return $true }
        }
        return (Confirm-Box ("In MEGA liegt ein Stand, den dieser PC nicht kennt (vermutlich von einem anderen Rechner)." + $NL + $NL + "Wenn du jetzt fortfaehrst, geht dieser Stand in MEGA verloren. Empfohlen: erst 'Stand abrufen'." + $NL + $NL + "Trotzdem ueberschreiben?") "MEGA-Stand unbekannt")
    } catch {
        if (-not $AllowOverwriteOnError) {
            throw
        }
        return (Confirm-Box ("Der vorhandene Stand in MEGA konnte nicht geprueft werden:" + $NL + $_.Exception.Message + $NL + $NL + "Bei einem Tippfehler im Passwort bitte 'Nein' waehlen!" + $NL + "Trotzdem mit dem neuen Basis-Bundle ueberschreiben?") "MEGA-Stand nicht pruefbar")
    } finally {
        Remove-TempFiles @($tempRemote)
    }
}

# Entschluesselt das Basis-Bundle und holt es per fetch (FETCH_HEAD). Gibt den Commit-Hash zurueck oder $null.
function Fetch-BaseBundle($Password, $TempPath, $StartPct, $EndPct) {
    if (-not (Test-Path -LiteralPath $BASE_DATEI)) {
        Fail "FEHLER: Basis-Bundle nicht gefunden!" "Abgebrochen (Basis fehlt)"
        return $null
    }
    Set-Progress $StartPct "Entschluessle Basis-Bundle..."
    Write-Log "Entschluessle Basis-Bundle..."
    Unprotect-BundleFile $BASE_DATEI $TempPath $Password

    Set-Progress ($StartPct + 10) "Lese Basis-Bundle..."
    Write-Log "Lese Basis-Bundle..."
    $res = Run-Git ('fetch --progress "' + $TempPath + '" ' + $STATE_REF) -LiveLog -BasePct ($StartPct + 10) -MaxPct $EndPct
    if ($res.Code -ne 0) {
        Fail ("FEHLER beim Fetch: " + (Get-GitMsg $res) + $NL + "Falls die Bundles noch im alten Format sind: auf dem Rechner mit dem neuesten Stand einmal 'Neues Basis-Bundle' erstellen.")
        return $null
    }
    return (Get-Sha "FETCH_HEAD")
}

function Get-SizeText($Path) {
    return ("{0:N1} MB" -f ((New-Object System.IO.FileInfo $Path).Length / 1MB))
}

# ---------------------------------------------------------------- Aktionen
#
# Prinzip: In MEGA liegen nur Snapshots (kein Verlauf):
#   Basis-Bundle  = ein Commit mit dem kompletten Stand
#   Update-Bundle = ein Commit mit dem aktuellen Stand, Elternteil = Basis (enthaelt nur den Unterschied zur Basis)
# Die Git-Historie liegt lokal auf jedem PC (ein Commit pro Upload bzw. Abruf).
# $MEGA_REF merkt sich, welchen MEGA-Stand dieser PC zuletzt gesehen oder geschrieben hat.

function Do-Upload {
    $pw = $txtPass.Text
    Set-Progress 5 "Pruefe Umgebung..."
    Write-Log "--- Starte verschluesselten Upload ---" "Cyan"

    if (-not (Test-Path -LiteralPath $env:GIT_DIR)) { Fail "FEHLER: Git-Datenbank unter $env:GIT_DIR nicht gefunden!"; return }
    if (-not (Test-Path -LiteralPath $MEGA_ORDNER)) { Fail "FEHLER: MEGA-Ordner $MEGA_ORDNER nicht gefunden!"; return }
    $baseSha = Get-Sha $ANKER
    if (-not $baseSha) { Fail "FEHLER: Kein '$ANKER' Anker gefunden! Bitte einmal 'Neues Basis-Bundle' erstellen."; return }

    Set-Progress 15 "[1/4] Sichere geaenderte Dateien..."
    Write-Log "[1/4] Fuege geaenderte Dateien hinzu und committe..."
    $datum = Get-Date -Format "dd.MM.yyyy 'um' HH:mm 'Uhr'"
    $save = Save-LocalState "Game-Session am $datum"
    if (-not $save.Ok) { Fail ("FEHLER bei git add/commit: " + $save.Msg); return }
    if (-not $save.Committed) { Write-Log "Keine neuen Aenderungen zum Committen." "Gray" }

    $localTree = Get-Sha "HEAD^{tree}"
    if (-not $localTree) { Fail "FEHLER: Das Repository enthaelt noch keine Commits."; return }
    $syncTree = Get-Sha "${MEGA_REF}^{tree}"
    if ($syncTree -and $syncTree -eq $localTree) {
        Write-Log "Keine Aenderungen seit dem letzten Sync mit MEGA." "LightGreen"
        Set-Progress 100 "Fertig (Keine Aenderungen)"
        return
    }

    Set-Progress 40 "[2/4] Pruefe MEGA-Stand..."
    Write-Log "[2/4] Pruefe MEGA-Stand..."
    if (-not (Confirm-RemoteUpdate $pw)) {
        Write-Log "Upload abgebrochen. Bitte zuerst 'Stand abrufen' ausfuehren." "Yellow"
        Set-Progress 0 "Abgebrochen (MEGA-Stand unbekannt)"
        return
    }

    $tempBundle = "$env:TEMP\Wow-Update.bundle.tmp"
    $tempEnc = "$env:TEMP\Wow-Update.bundle.enc.tmp"
    try {
        Set-Progress 50 "[3/4] Packe Update-Bundle..."
        Write-Log "[3/4] Erstelle Update-Bundle (nur Unterschied zum Basis-Stand)..."
        $stateSha = New-SnapshotCommit "HEAD^{tree}" $baseSha "Game-Session am $datum"
        if (-not $stateSha) { Fail "FEHLER: Snapshot konnte nicht erstellt werden."; return }
        $res = Run-Git "update-ref $STATE_REF $stateSha"
        if ($res.Code -ne 0) { Fail ("FEHLER: " + (Get-GitMsg $res)); return }
        $res = Run-Git ($PACK_OPTS + ' bundle create --progress "' + $tempBundle + '" ' + "${ANKER}..${STATE_REF}") -LiveLog -BasePct 50 -MaxPct 80
        if ($res.Code -ne 0) { Fail ("FEHLER beim Erstellen des Bundles: " + (Get-GitMsg $res)); return }
        $res = Run-Git ('bundle verify "' + $tempBundle + '"')
        if ($res.Code -ne 0) { Fail ("FEHLER: Bundle ist nicht gueltig: " + (Get-GitMsg $res)); return }

        Set-Progress 85 "[4/4] Verschluessle Bundle mit AES-256..."
        Write-Log "[4/4] Verschluessle Bundle (AES-256 + HMAC)..."
        Protect-BundleFile $tempBundle $tempEnc $pw

        Set-Progress 94 "Pruefe verschluesselte Datei..."
        Write-Log "Pruefe verschluesselte Datei (Entschluesselungstest)..."
        if (-not (Test-Roundtrip $tempBundle $tempEnc $pw)) {
            Fail "FEHLER: Entschluesselungstest fehlgeschlagen - MEGA-Datei wurde NICHT ueberschrieben." "Abgebrochen (Pruefung fehlgeschlagen)"
            return
        }
        Move-Item -LiteralPath $tempEnc -Destination $UPDATE_DATEI -Force
    } finally {
        Remove-TempFiles @($tempBundle, $tempEnc)
    }

    [void](Run-Git "update-ref $MEGA_REF $stateSha")
    $groesse = Get-SizeText $UPDATE_DATEI
    Write-Log "ERFOLG: Verschluesseltes Update-Bundle gespeichert ($groesse)!" "LightGreen"
    Set-Progress 100 "Fertig! (Update-Bundle: $groesse)"
}

function Do-Download {
    $pw = $txtPass.Text
    $datum = Get-Date -Format "dd.MM.yyyy 'um' HH:mm 'Uhr'"
    Set-Progress 5 "Pruefe lokale Git-Datenbank..."
    Write-Log "--- Starte entschluesselten Abruf ---" "Cyan"

    if (-not (Test-Path -LiteralPath $MEGA_ORDNER)) { Fail "FEHLER: MEGA-Ordner $MEGA_ORDNER nicht gefunden!"; return }
    if (-not (Test-Path -LiteralPath $BASE_DATEI) -and -not (Test-Path -LiteralPath $UPDATE_DATEI)) {
        Fail "FEHLER: Weder Basis- noch Update-Bundle gefunden!" "Abgebrochen (Keine Dateien)"
        return
    }
    if (-not (Test-Path -LiteralPath $env:GIT_WORK_TREE)) {
        New-Item -ItemType Directory -Path $env:GIT_WORK_TREE -Force | Out-Null
    }

    if (-not (Test-Path -LiteralPath (Join-Path $env:GIT_DIR "HEAD"))) {
        Write-Log "Erstelle neue Git-Datenbank unter $env:GIT_DIR..."
        New-Item -ItemType Directory -Path $env:GIT_DIR -Force | Out-Null
        $res = Run-Git "init"
        if ($res.Code -ne 0) { Fail ("FEHLER bei git init: " + (Get-GitMsg $res)); return }
        # funktioniert auch mit aelteren Git-Versionen ohne "init -b"
        [void](Run-Git "symbolic-ref HEAD refs/heads/$BRANCH")
    }

    $hasCommits = ((Run-Git "rev-parse --verify HEAD").Code -eq 0)
    if ($hasCommits) {
        Set-Progress 8 "Sichere lokalen Stand..."
        Write-Log "Sichere lokalen Stand (damit nichts verloren geht)..."
        $save = Save-LocalState "Lokaler Stand vor Abruf am $datum"
        if (-not $save.Ok) { Fail ("FEHLER beim Sichern des lokalen Stands: " + $save.Msg); return }
        if ($save.Committed) { Write-Log "Lokale, noch nicht hochgeladene Aenderungen wurden als Commit gesichert." "Yellow" }
    } else {
        $vorhanden = @(Get-ChildItem -LiteralPath $env:GIT_WORK_TREE -Force -ErrorAction SilentlyContinue).Count
        if ($vorhanden -gt 0) {
            $ok = Confirm-Box ("Auf diesem PC gibt es noch kein Backup-Repository, aber der Ordner" + $NL + $env:GIT_WORK_TREE + $NL + "ist nicht leer." + $NL + $NL + "Dateien, die auch im Backup enthalten sind, werden ueberschrieben. Fortfahren?") "Ordner nicht leer"
            if (-not $ok) { Set-Progress 0 "Abgebrochen"; return }
        }
    }

    $tempBase = "$env:TEMP\Wow-Base-dec.bundle"
    $tempUpd = "$env:TEMP\Wow-Update-dec.bundle"
    try {
        $baseSha = $null
        $mitUpdate = Test-Path -LiteralPath $UPDATE_DATEI

        if ($mitUpdate) {
            Set-Progress 15 "Entschluessle Update-Bundle..."
            Write-Log "Entschluessle Update-Bundle..."
            Unprotect-BundleFile $UPDATE_DATEI $tempUpd $pw

            $verify = Run-Git ('bundle verify "' + $tempUpd + '"')
            if ($verify.Code -ne 0) {
                Write-Log "Basis-Stand fehlt - lade zuerst Basis-Bundle..." "Yellow"
                $baseSha = Fetch-BaseBundle $pw $tempBase 25 55
                if (-not $baseSha) { return }
            }

            Set-Progress 60 "Lese Update-Bundle..."
            Write-Log "Lese Update-Bundle..."
            $res = Run-Git ('fetch --progress "' + $tempUpd + '" ' + $STATE_REF) -LiveLog -BasePct 60 -MaxPct 85
            if ($res.Code -ne 0) {
                Fail ("FEHLER beim Abrufen: " + (Get-GitMsg $res) + $NL + "Falls die Bundles noch im alten Format sind: auf dem Rechner mit dem neuesten Stand einmal 'Neues Basis-Bundle' erstellen.")
                return
            }
        } else {
            $baseSha = Fetch-BaseBundle $pw $tempBase 20 85
            if (-not $baseSha) { return }
        }

        $newSha = Get-Sha "FETCH_HEAD"
        $newTree = Get-Sha "FETCH_HEAD^{tree}"
        if (-not $newSha -or -not $newTree) { Fail "FEHLER: Abgerufener Stand konnte nicht gelesen werden."; return }
        $markSha = Get-Sha $MEGA_REF
        $localTree = $null
        if ($hasCommits) { $localTree = Get-Sha "HEAD^{tree}" }

        # MEGA hat sich seit dem letzten Sync dieses PCs nicht veraendert
        if ($markSha -and $markSha -eq $newSha) {
            if ($localTree -and $localTree -eq $newTree) {
                Write-Log "Dieser PC ist bereits auf dem aktuellen Stand." "LightGreen"
                Set-Progress 100 "Fertig! (Bereits aktuell)"
            } else {
                Write-Log "In MEGA liegt kein neuerer Stand. Dieser PC hat Aenderungen, die noch nicht hochgeladen sind - es wurde nichts veraendert." "Yellow"
                Set-Progress 100 "Fertig (nichts zu laden)"
            }
            return
        }

        if ($localTree -and $localTree -ne $newTree) {
            # Ist der lokale Stand unveraendert gegenueber dem letzten Sync? Sonst gibt es ungesicherte Aenderungen.
            $markTree = $null
            if ($markSha) { $markTree = Get-Sha "${markSha}^{tree}" }
            if (-not ($markTree -and $markTree -eq $localTree)) {
                $frage = "Auf diesem PC gibt es Aenderungen, die NICHT nach MEGA hochgeladen wurden (z.B. Session nicht gesichert)." + $NL + $NL +
                         "Ja = MEGA-Stand uebernehmen. Der lokale Stand bleibt in der Git-Historie erhalten (Commit davor)." + $NL +
                         "Nein = Abbrechen (nichts wird veraendert)."
                if (-not (Confirm-Box $frage "Lokaler Stand weicht ab")) {
                    Write-Log "Abruf abgebrochen. Der lokale Stand bleibt unveraendert (als Commit gesichert)." "Yellow"
                    Set-Progress 0 "Abgebrochen (lokaler Stand weicht ab)"
                    return
                }
            }
        }

        if ($localTree -ne $newTree) {
            Set-Progress 90 "Wende Stand an..."
            Write-Log "Wende Stand an..."
            $parent = $null
            if ($hasCommits) { $parent = "HEAD" }
            $c = New-SnapshotCommit "FETCH_HEAD^{tree}" $parent "Sync von MEGA am $datum"
            if (-not $c) { Fail "FEHLER: Commit konnte nicht erstellt werden."; return }
            $res = Run-Git "reset --hard $c" -LiveLog
            if ($res.Code -ne 0) { Fail ("FEHLER beim Reset: " + (Get-GitMsg $res)); return }
        } else {
            Write-Log "Die Dateien sind bereits identisch mit dem MEGA-Stand."
        }

        [void](Run-Git "update-ref $MEGA_REF $newSha")
        if ($baseSha) {
            $t = Run-Git "tag -f $ANKER $baseSha"
            if ($t.Code -ne 0) { Write-Log ("WARNUNG: Anker '$ANKER' konnte nicht gesetzt werden: " + (Get-GitMsg $t)) "Yellow" }
        }

        Write-Log "ERFOLG: Stand aus MEGA geladen!" "LightGreen"
        Set-Progress 100 "Fertig! (Stand aktuell)"
    } finally {
        Remove-TempFiles @($tempBase, $tempUpd)
    }
}

function Do-NewBase {
    $pw = $txtPass.Text
    if (-not (Confirm-Box "Moechtest du wirklich ein neues Voll-Backup erstellen? Das alte Update-Bundle wird dabei geloescht." "Bestaetigung")) { return }

    Set-Progress 5 "Pruefe Datenbank..."
    Write-Log "--- Erstelle verschluesseltes Basis-Bundle ---" "Cyan"

    if (-not (Test-Path -LiteralPath $env:GIT_DIR)) { Fail "FEHLER: Git-Datenbank unter $env:GIT_DIR nicht gefunden!"; return }
    if (-not (Test-Path -LiteralPath $MEGA_ORDNER)) { Fail "FEHLER: MEGA-Ordner $MEGA_ORDNER nicht gefunden!"; return }

    Set-Progress 10 "[1/4] Sichere letzte Aenderungen..."
    Write-Log "[1/4] Sichere letzte Aenderungen..."
    $datum = Get-Date -Format "dd.MM.yyyy 'um' HH:mm 'Uhr'"
    $save = Save-LocalState "Basis-Snapshot am $datum"
    if (-not $save.Ok) { Fail ("FEHLER bei git add/commit: " + $save.Msg); return }
    if (-not (Get-Sha "HEAD^{tree}")) { Fail "FEHLER: Das Repository enthaelt noch keine Commits."; return }

    Set-Progress 20 "Pruefe MEGA-Stand..."
    if (-not (Confirm-RemoteUpdate $pw -AllowOverwriteOnError)) {
        Write-Log "Abgebrochen. Bitte zuerst 'Stand abrufen' ausfuehren." "Yellow"
        Set-Progress 0 "Abgebrochen (MEGA-Stand unbekannt)"
        return
    }

    $tempBundle = "$env:TEMP\Wow-Base.bundle.tmp"
    $tempEnc = "$env:TEMP\Wow-Base.bundle.enc.tmp"
    try {
        Set-Progress 30 "[2/4] Erstelle Basis-Bundle..."
        Write-Log "[2/4] Erstelle Basis-Bundle (bitte warten)..."
        $baseSha = New-SnapshotCommit "HEAD^{tree}" $null "Basis-Snapshot am $datum"
        if (-not $baseSha) { Fail "FEHLER: Snapshot konnte nicht erstellt werden."; return }
        $res = Run-Git "update-ref $STATE_REF $baseSha"
        if ($res.Code -ne 0) { Fail ("FEHLER: " + (Get-GitMsg $res)); return }
        $res = Run-Git ($PACK_OPTS + ' bundle create --progress "' + $tempBundle + '" ' + $STATE_REF) -LiveLog -BasePct 30 -MaxPct 80
        if ($res.Code -ne 0) { Fail ("FEHLER beim Erstellen: " + (Get-GitMsg $res)); return }

        Set-Progress 85 "[3/4] Verschluessle Bundle mit AES-256..."
        Write-Log "[3/4] Verschluessle Basis-Bundle (AES-256 + HMAC)..."
        Protect-BundleFile $tempBundle $tempEnc $pw

        Set-Progress 92 "Pruefe verschluesselte Datei..."
        Write-Log "Pruefe verschluesselte Datei (Entschluesselungstest)..."
        if (-not (Test-Roundtrip $tempBundle $tempEnc $pw)) {
            Fail "FEHLER: Entschluesselungstest fehlgeschlagen - MEGA-Dateien wurden NICHT veraendert." "Abgebrochen (Pruefung fehlgeschlagen)"
            return
        }

        Set-Progress 96 "[4/4] Verschiebe nach MEGA..."
        Write-Log "[4/4] Verschiebe Basis-Bundle nach MEGA..."
        Move-Item -LiteralPath $tempEnc -Destination $BASE_DATEI -Force
    } finally {
        Remove-TempFiles @($tempBundle, $tempEnc)
    }

    if (Test-Path -LiteralPath $UPDATE_DATEI) { Remove-Item -LiteralPath $UPDATE_DATEI -Force }
    $t = Run-Git "tag -f $ANKER $baseSha"
    if ($t.Code -ne 0) {
        Fail ("FEHLER: Anker '$ANKER' konnte nicht gesetzt werden: " + (Get-GitMsg $t) + $NL + "Bitte manuell ausfuehren: git tag -f $ANKER $baseSha") "Fehler beim Setzen des Ankers"
        return
    }
    [void](Run-Git "update-ref $MEGA_REF $baseSha")

    $groesse = Get-SizeText $BASE_DATEI
    Write-Log "ERFOLG: Neues verschluesseltes Basis-Bundle erstellt ($groesse)!" "LightGreen"
    Write-Log "WICHTIG: Auf dem anderen Rechner jetzt einmal 'Stand abrufen' klicken!" "Yellow"
    Set-Progress 100 "Fertig! (Basis-Bundle: $groesse)"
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

# Gemeinsamer Rahmen: Passwort pruefen, Buttons sperren, Fehler abfangen, Buttons wieder freigeben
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
