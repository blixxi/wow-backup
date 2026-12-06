# Konfiguration und lokaler Passwort-Cache (DPAPI)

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

    $pcConfig = "config.$($env:COMPUTERNAME).json"
    $priority = @{ $pcConfig = -1; "config.live.json" = 0; "config.json" = 1; "config.test-pc1.json" = 2; "config.test-pc2.json" = 3 }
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
