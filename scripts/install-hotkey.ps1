[CmdletBinding()]
param(
    [string]$Key = "alt+shift+q",

    [switch]$Uninstall,

    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

try {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $OutputEncoding = $utf8NoBom
    [Console]::OutputEncoding = $utf8NoBom
} catch { }

$actionId = "User.AntigravityQaFork"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$forkScript = Join-Path $scriptDir "fork-qa.ps1"

$wtCandidates = @(
    (Join-Path $env:LOCALAPPDATA "Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json"),
    (Join-Path $env:LOCALAPPDATA "Packages\Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe\LocalState\settings.json"),
    (Join-Path $env:LOCALAPPDATA "Microsoft\Windows Terminal\settings.json")
)

$wtSettings = $wtCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $wtSettings) {
    Write-Output "ERROR: Windows Terminal settings.json not found. Classic CMD/PowerShell consoles do not support custom split-pane hotkeys; use /qa directly inside agy."
    exit 1
}

$raw = [System.IO.File]::ReadAllText($wtSettings, [System.Text.Encoding]::UTF8)
# Strip single-line // comments only when not inside quotes if needed; standard WT settings.json is valid JSON
try {
    $json = $raw | ConvertFrom-Json
} catch {
    Write-Output "ERROR: Could not parse Windows Terminal settings.json as JSON ($($_.Exception.Message)). Please edit it manually."
    exit 1
}

$actions = New-Object System.Collections.Generic.List[object]
if ($null -ne $json.PSObject.Properties["actions"] -and $null -ne $json.actions) {
    foreach ($a in @($json.actions)) { $actions.Add($a) }
}

$keybindings = New-Object System.Collections.Generic.List[object]
if ($null -ne $json.PSObject.Properties["keybindings"] -and $null -ne $json.keybindings) {
    foreach ($kb in @($json.keybindings)) { $keybindings.Add($kb) }
}

$backupPath = "$wtSettings.qa-fork.bak"

if ($Uninstall) {
    $removed = 0
    $newActions = New-Object System.Collections.Generic.List[object]
    foreach ($a in $actions) {
        $idProp = $a.PSObject.Properties["id"]
        if ($null -ne $idProp -and [string]$idProp.Value -eq $actionId) {
            $removed++
        } else {
            $newActions.Add($a)
        }
    }
    $newBindings = New-Object System.Collections.Generic.List[object]
    foreach ($kb in $keybindings) {
        $idProp = $kb.PSObject.Properties["id"]
        if ($null -ne $idProp -and [string]$idProp.Value -eq $actionId) {
            $removed++
        } else {
            $newBindings.Add($kb)
        }
    }

    if ($removed -eq 0) {
        Write-Output "NOT_INSTALLED: No Antigravity QA hotkey was found in $wtSettings."
        exit 0
    }

    Copy-Item -LiteralPath $wtSettings -Destination $backupPath -Force
    if ($null -ne $json.PSObject.Properties["actions"]) { $json.actions = @($newActions.ToArray()) }
    if ($null -ne $json.PSObject.Properties["keybindings"]) { $json.keybindings = @($newBindings.ToArray()) }
    $outJson = $json | ConvertTo-Json -Depth 20
    [System.IO.File]::WriteAllText($wtSettings, $outJson, (New-Object System.Text.UTF8Encoding($false)))
    Write-Output "UNINSTALLED: Removed Antigravity QA hotkey from $wtSettings (backup: $backupPath)."
    exit 0
}

$normalizedKey = $Key.Trim().ToLowerInvariant()
foreach ($kb in $keybindings) {
    $kProp = $kb.PSObject.Properties["keys"]
    $idProp = $kb.PSObject.Properties["id"]
    $kVal = if ($null -ne $kProp) { ([string]$kProp.Value).Trim().ToLowerInvariant() } else { "" }
    $idVal = if ($null -ne $idProp) { [string]$idProp.Value } else { "" }
    if ($kVal -eq $normalizedKey -and $idVal -ne $actionId -and (-not $Force)) {
        Write-Output "CONFLICT: Key '$normalizedKey' is already bound to '$idVal' in $wtSettings. Choose another key (e.g. --key ctrl+alt+q) or pass -Force."
        exit 2
    }
}

# Remove any existing entry for our actionId so install is idempotent
$filteredActions = New-Object System.Collections.Generic.List[object]
foreach ($a in $actions) {
    $idProp = $a.PSObject.Properties["id"]
    if ($null -eq $idProp -or [string]$idProp.Value -ne $actionId) {
        $filteredActions.Add($a)
    }
}
$filteredBindings = New-Object System.Collections.Generic.List[object]
foreach ($kb in $keybindings) {
    $idProp = $kb.PSObject.Properties["id"]
    $kProp = $kb.PSObject.Properties["keys"]
    $idVal = if ($null -ne $idProp) { [string]$idProp.Value } else { "" }
    $kVal = if ($null -ne $kProp) { ([string]$kProp.Value).Trim().ToLowerInvariant() } else { "" }
    if ($idVal -ne $actionId -and ($kVal -ne $normalizedKey -or (-not $Force))) {
        $filteredBindings.Add($kb)
    }
}

$cmdLine = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$forkScript`" -InlineFromLatest -FromWtHotkey"
$newAction = [ordered]@{
    id      = $actionId
    name    = "Antigravity QA Fork"
    command = [ordered]@{
        action      = "splitPane"
        split       = "vertical"
        commandline = $cmdLine
    }
}
$newBinding = [ordered]@{
    id   = $actionId
    keys = $normalizedKey
}

$filteredActions.Add($newAction)
$filteredBindings.Add($newBinding)

Copy-Item -LiteralPath $wtSettings -Destination $backupPath -Force

if ($null -eq $json.PSObject.Properties["actions"]) {
    $json | Add-Member -NotePropertyName "actions" -NotePropertyValue @($filteredActions.ToArray())
} else {
    $json.actions = @($filteredActions.ToArray())
}

if ($null -eq $json.PSObject.Properties["keybindings"]) {
    $json | Add-Member -NotePropertyName "keybindings" -NotePropertyValue @($filteredBindings.ToArray())
} else {
    $json.keybindings = @($filteredBindings.ToArray())
}

$outJson = $json | ConvertTo-Json -Depth 20
[System.IO.File]::WriteAllText($wtSettings, $outJson, (New-Object System.Text.UTF8Encoding($false)))
Write-Output "INSTALLED: Bound '$normalizedKey' to Antigravity QA Fork in $wtSettings (backup: $backupPath). Takes effect immediately in Windows Terminal."
exit 0
