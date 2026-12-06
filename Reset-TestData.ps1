# Setzt den lokalen testdata-Ordner fuer PC 1, PC 2 und mega-sync komplett auf den Ausgangszustand zurueck.

$ErrorActionPreference = "Stop"

$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$testRoot = Join-Path $scriptDir "testdata"

if (Test-Path -LiteralPath $testRoot) {
    Remove-Item -LiteralPath $testRoot -Recurse -Force
}

$pc1Git  = Join-Path $testRoot "pc1\git-db"
$pc1Work = Join-Path $testRoot "pc1\wow-work"
$pc2Work = Join-Path $testRoot "pc2\wow-work"
$megaDir = Join-Path $testRoot "mega-sync"

New-Item -ItemType Directory -Path $pc1Git, $pc1Work, $pc2Work, $megaDir -Force | Out-Null

# Dummy-WoW-Dateien fuer PC 1 anlegen
@(
    "Data/"
    "Cache/"
    "Logs/"
    "Errors/"
    "Screenshots/"
    "*.exe"
    "*.dll"
) | Set-Content -LiteralPath (Join-Path $pc1Work ".gitignore") -Encoding UTF8

$addonDir = Join-Path $pc1Work "Interface\AddOns\DummyAddon"
$svDir    = Join-Path $pc1Work "WTF\Account\TESTACCOUNT\SavedVariables"
New-Item -ItemType Directory -Path $addonDir, $svDir -Force | Out-Null

@(
    "## Interface: 110002"
    "## Title: DummyAddon"
    "## Notes: Test-Addon fuer WoW-Backup-Gui"
    "## Version: 1.0.0"
    ""
    "DummyAddon.lua"
) | Set-Content -LiteralPath (Join-Path $addonDir "DummyAddon.toc") -Encoding UTF8

@(
    "local addonName = ..."
    'print(addonName .. " loaded (Testdaten)")'
) | Set-Content -LiteralPath (Join-Path $addonDir "DummyAddon.lua") -Encoding UTF8

@(
    "DummyAddonDB = {"
    '    ["profileKeys"] = {'
    '        ["Testchar - Antonidas"] = "Default",'
    "    },"
    '    ["profiles"] = {'
    '        ["Default"] = {'
    '            ["enabled"] = true,'
    '            ["scale"] = 1.0,'
    "        },"
    "    },"
    "}"
) | Set-Content -LiteralPath (Join-Path $svDir "DummyAddon.lua") -Encoding UTF8

# Git-Datenbank fuer PC 1 initialisieren
$env:GIT_DIR = $pc1Git
$env:GIT_WORK_TREE = $pc1Work
git init | Out-Null
git symbolic-ref HEAD refs/heads/master

Write-Host "Testdaten unter '$testRoot' wurden erfolgreich zurueckgesetzt." -ForegroundColor Green
