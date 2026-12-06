# Git-Ausfuehrung und Sync-Aktionen (Upload, Download, Neues Basis-Bundle)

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

# Prueft, ob in Google Drive ein Stand liegt, den dieser PC nicht kennt (anderer Rechner war zwischenzeitlich aktiv).
# Gibt $true zurueck, wenn weitergemacht werden darf.
function New-ActionTempDir() {
    $d = Join-Path $env:TEMP ("WowBackup-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    return $d
}

function Confirm-RemoteUpdate($Password, [switch]$AllowOverwriteOnError) {
    $quelle = $null
    if (Test-Path -LiteralPath $UPDATE_DATEI) { $quelle = $UPDATE_DATEI }
    elseif (Test-Path -LiteralPath $BASE_DATEI) { $quelle = $BASE_DATEI }
    if (-not $quelle) { return $true }

    Write-Log "Pruefe, ob in Google Drive ein unbekannter Stand liegt..."
    $tempDir = New-ActionTempDir
    $tempRemote = Join-Path $tempDir "Wow-remote-check.bundle"
    try {
        Unprotect-BundleFile $quelle $tempRemote $Password
        $mark = Get-Sha $MEGA_REF
        $heads = Run-Git ('bundle list-heads "' + $tempRemote + '"')
        $pattern = '(?m)([0-9a-f]{40,64})\s+' + [regex]::Escape($STATE_REF) + '\s*$'
        if ($heads.Code -eq 0 -and $heads.Out -match $pattern) {
            if ($mark -and $mark -eq $matches[1]) { return $true }
        }
        return (Confirm-Box ("In Google Drive liegt ein Stand, den dieser PC nicht kennt (vermutlich von einem anderen Rechner)." + $NL + $NL + "Wenn du jetzt fortfaehrst, geht dieser Stand in Google Drive verloren. Empfohlen: erst 'Stand abrufen'." + $NL + $NL + "Trotzdem ueberschreiben?") "Google-Drive-Stand unbekannt")
    } catch {
        if (-not $AllowOverwriteOnError) {
            throw
        }
        return (Confirm-Box ("Der vorhandene Stand in Google Drive konnte nicht geprueft werden:" + $NL + $_.Exception.Message + $NL + $NL + "Bei einem Tippfehler im Passwort bitte 'Nein' waehlen!" + $NL + "Trotzdem mit dem neuen Basis-Bundle ueberschreiben?") "Google-Drive-Stand nicht pruefbar")
    } finally {
        if (Test-Path -LiteralPath $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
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

function Get-CloudConflictFiles($Folder) {
    if (-not $Folder -or -not (Test-Path -LiteralPath $Folder -ErrorAction SilentlyContinue)) { return ,@() }
    return ,@(Get-ChildItem -LiteralPath $Folder -Filter "*.bundle.enc" -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '\(\d+\)\.bundle\.enc$' } |
        Select-Object -ExpandProperty Name)
}

function Get-CloudSyncState($Folder) {
    if (-not $Folder) { return $null }
    $p = Join-Path $Folder "sync-state.json"
    if (-not (Test-Path -LiteralPath $p -ErrorAction SilentlyContinue)) { return $null }
    try {
        return (Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Write-CloudSyncState($Folder, $Type) {
    if (-not $Folder) { return }
    $p = Join-Path $Folder "sync-state.json"
    $seq = 1
    $prev = Get-CloudSyncState $Folder
    if ($prev -and $prev.Sequence) {
        $seq = [int]$prev.Sequence + 1
    }
    $obj = [ordered]@{
        Computer  = $env:COMPUTERNAME
        Timestamp = (Get-Date -Format "dd.MM.yyyy HH:mm")
        Type      = $Type
        Sequence  = $seq
    }
    $json = $obj | ConvertTo-Json -Depth 2
    [System.IO.File]::WriteAllText($p, $json + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
}

# ---------------------------------------------------------------- Aktionen
#
# Prinzip: In Google Drive liegen nur Snapshots (kein Verlauf):
#   Basis-Bundle  = ein Commit mit dem kompletten Stand
#   Update-Bundle = ein Commit mit dem aktuellen Stand, Elternteil = Basis (enthaelt nur den Unterschied zur Basis)
# Die Git-Historie liegt lokal auf jedem PC (ein Commit pro Upload bzw. Abruf).
# $MEGA_REF merkt sich, welchen Google-Drive-Stand dieser PC zuletzt gesehen oder geschrieben hat.

function Do-Upload {
    $pw = $txtPass.Text
    Set-Progress 5 "Pruefe Umgebung..."
    Write-Log "--- Starte verschluesselten Upload ---" "Cyan"

    if (-not (Test-Path -LiteralPath $env:GIT_DIR)) { Fail "FEHLER: Git-Datenbank unter $env:GIT_DIR nicht gefunden!"; return }
    if (-not (Test-Path -LiteralPath $MEGA_ORDNER)) { Fail "FEHLER: Google-Drive-Ordner $MEGA_ORDNER nicht gefunden!"; return }
    $conflicts = Get-CloudConflictFiles $MEGA_ORDNER
    if ($conflicts.Count -gt 0) {
        Fail ("FEHLER: Google-Drive-Konfliktdatei(en) gefunden: " + ($conflicts -join ", ") + $NL + "Bitte zuerst im Backup-Ordner bereinigen!") "Abgebrochen (Drive-Konflikt)"
        return
    }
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
        Write-Log "Keine Aenderungen seit dem letzten Sync mit Google Drive." "LightGreen"
        Set-Progress 100 "Fertig (Keine Aenderungen)"
        return
    }

    Set-Progress 40 "[2/4] Pruefe Google-Drive-Stand..."
    Write-Log "[2/4] Pruefe Google-Drive-Stand..."
    if (-not (Confirm-RemoteUpdate $pw)) {
        Write-Log "Upload abgebrochen. Bitte zuerst 'Stand abrufen' ausfuehren." "Yellow"
        Set-Progress 0 "Abgebrochen (Google-Drive-Stand unbekannt)"
        return
    }

    $tempDir = New-ActionTempDir
    $tempBundle = Join-Path $tempDir "Wow-Update.bundle.tmp"
    $tempEnc = Join-Path $tempDir "Wow-Update.bundle.enc.tmp"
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
            Fail "FEHLER: Entschluesselungstest fehlgeschlagen - Google-Drive-Datei wurde NICHT ueberschrieben." "Abgebrochen (Pruefung fehlgeschlagen)"
            return
        }
        Move-Item -LiteralPath $tempEnc -Destination $UPDATE_DATEI -Force
    } finally {
        if (Test-Path -LiteralPath $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    [void](Run-Git "update-ref $MEGA_REF $stateSha")
    Write-CloudSyncState $MEGA_ORDNER "Update"
    $groesse = Get-SizeText $UPDATE_DATEI
    Write-Log "ERFOLG: Verschluesseltes Update-Bundle gespeichert ($groesse)!" "LightGreen"
    Set-Progress 100 "Fertig! (Update-Bundle: $groesse)"
}

function Do-Download {
    $pw = $txtPass.Text
    $datum = Get-Date -Format "dd.MM.yyyy 'um' HH:mm 'Uhr'"
    Set-Progress 5 "Pruefe lokale Git-Datenbank..."
    Write-Log "--- Starte entschluesselten Abruf ---" "Cyan"

    if (-not (Test-Path -LiteralPath $MEGA_ORDNER)) { Fail "FEHLER: Google-Drive-Ordner $MEGA_ORDNER nicht gefunden!"; return }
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
        # Positivliste fuer neue WoW-Repositories
        $excludeDir = Join-Path $env:GIT_DIR "info"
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

    $tempDir = New-ActionTempDir
    $tempBase = Join-Path $tempDir "Wow-Base-dec.bundle"
    $tempUpd = Join-Path $tempDir "Wow-Update-dec.bundle"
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

        # Google Drive hat sich seit dem letzten Sync dieses PCs nicht veraendert
        if ($markSha -and $markSha -eq $newSha) {
            if ($localTree -and $localTree -eq $newTree) {
                Write-Log "Dieser PC ist bereits auf dem aktuellen Stand." "LightGreen"
                Set-Progress 100 "Fertig! (Bereits aktuell)"
            } else {
                Write-Log "In Google Drive liegt kein neuerer Stand. Dieser PC hat Aenderungen, die noch nicht hochgeladen sind - es wurde nichts veraendert." "Yellow"
                Set-Progress 100 "Fertig (nichts zu laden)"
            }
            return
        }

        if ($localTree -and $localTree -ne $newTree) {
            # Ist der lokale Stand unveraendert gegenueber dem letzten Sync? Sonst gibt es ungesicherte Aenderungen.
            $markTree = $null
            if ($markSha) { $markTree = Get-Sha "${markSha}^{tree}" }
            if (-not ($markTree -and $markTree -eq $localTree)) {
                $frage = "Auf diesem PC gibt es Aenderungen, die NICHT nach Google Drive hochgeladen wurden (z.B. Session nicht gesichert)." + $NL + $NL +
                         "Ja = Google-Drive-Stand uebernehmen. Der lokale Stand bleibt in der Git-Historie erhalten (Commit davor)." + $NL +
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
            $c = New-SnapshotCommit "FETCH_HEAD^{tree}" $parent "Sync von Google Drive am $datum"
            if (-not $c) { Fail "FEHLER: Commit konnte nicht erstellt werden."; return }
            $res = Run-Git "reset --hard $c" -LiveLog
            if ($res.Code -ne 0) { Fail ("FEHLER beim Reset: " + (Get-GitMsg $res)); return }
        } else {
            Write-Log "Die Dateien sind bereits identisch mit dem Google-Drive-Stand."
        }

        [void](Run-Git "update-ref $MEGA_REF $newSha")
        if ($baseSha) {
            $t = Run-Git "tag -f $ANKER $baseSha"
            if ($t.Code -ne 0) { Write-Log ("WARNUNG: Anker '$ANKER' konnte nicht gesetzt werden: " + (Get-GitMsg $t)) "Yellow" }
        }

        Write-Log "ERFOLG: Stand aus Google Drive geladen!" "LightGreen"
        Set-Progress 100 "Fertig! (Stand aktuell)"
    } finally {
        if (Test-Path -LiteralPath $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Do-NewBase {
    $pw = $txtPass.Text
    if (-not (Confirm-Box "Moechtest du wirklich ein neues Voll-Backup erstellen? Das alte Update-Bundle wird dabei geloescht." "Bestaetigung")) { return }

    Set-Progress 5 "Pruefe Datenbank..."
    Write-Log "--- Erstelle verschluesseltes Basis-Bundle ---" "Cyan"

    if (-not (Test-Path -LiteralPath $env:GIT_DIR)) { Fail "FEHLER: Git-Datenbank unter $env:GIT_DIR nicht gefunden!"; return }
    if (-not (Test-Path -LiteralPath $MEGA_ORDNER)) { Fail "FEHLER: Google-Drive-Ordner $MEGA_ORDNER nicht gefunden!"; return }
    $conflicts = Get-CloudConflictFiles $MEGA_ORDNER
    if ($conflicts.Count -gt 0) {
        Fail ("FEHLER: Google-Drive-Konfliktdatei(en) gefunden: " + ($conflicts -join ", ") + $NL + "Bitte zuerst im Backup-Ordner bereinigen!") "Abgebrochen (Drive-Konflikt)"
        return
    }

    Set-Progress 10 "[1/4] Sichere letzte Aenderungen..."
    Write-Log "[1/4] Sichere letzte Aenderungen..."
    $datum = Get-Date -Format "dd.MM.yyyy 'um' HH:mm 'Uhr'"
    $save = Save-LocalState "Basis-Snapshot am $datum"
    if (-not $save.Ok) { Fail ("FEHLER bei git add/commit: " + $save.Msg); return }
    if (-not (Get-Sha "HEAD^{tree}")) { Fail "FEHLER: Das Repository enthaelt noch keine Commits."; return }

    Set-Progress 20 "Pruefe Google-Drive-Stand..."
    if (-not (Confirm-RemoteUpdate $pw -AllowOverwriteOnError)) {
        Write-Log "Abgebrochen. Bitte zuerst 'Stand abrufen' ausfuehren." "Yellow"
        Set-Progress 0 "Abgebrochen (Google-Drive-Stand unbekannt)"
        return
    }

    $tempDir = New-ActionTempDir
    $tempBundle = Join-Path $tempDir "Wow-Base.bundle.tmp"
    $tempEnc = Join-Path $tempDir "Wow-Base.bundle.enc.tmp"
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
            Fail "FEHLER: Entschluesselungstest fehlgeschlagen - Google-Drive-Dateien wurden NICHT veraendert." "Abgebrochen (Pruefung fehlgeschlagen)"
            return
        }

        Set-Progress 96 "[4/4] Verschiebe nach Google Drive..."
        Write-Log "[4/4] Verschiebe Basis-Bundle nach Google Drive..."
        Move-Item -LiteralPath $tempEnc -Destination $BASE_DATEI -Force
    } finally {
        if (Test-Path -LiteralPath $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    if (Test-Path -LiteralPath $UPDATE_DATEI) { Remove-Item -LiteralPath $UPDATE_DATEI -Force }
    $t = Run-Git "tag -f $ANKER $baseSha"
    if ($t.Code -ne 0) {
        Fail ("FEHLER: Anker '$ANKER' konnte nicht gesetzt werden: " + (Get-GitMsg $t) + $NL + "Bitte manuell ausfuehren: git tag -f $ANKER $baseSha") "Fehler beim Setzen des Ankers"
        return
    }
    [void](Run-Git "update-ref $MEGA_REF $baseSha")
    Write-CloudSyncState $MEGA_ORDNER "Basis"

    $groesse = Get-SizeText $BASE_DATEI
    Write-Log "ERFOLG: Neues verschluesseltes Basis-Bundle erstellt ($groesse)!" "LightGreen"
    Write-Log "WICHTIG: Auf dem anderen Rechner jetzt einmal 'Stand abrufen' klicken!" "Yellow"
    Set-Progress 100 "Fertig! (Basis-Bundle: $groesse)"
}
