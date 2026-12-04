Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

try {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $OutputEncoding = $utf8NoBom
    [Console]::OutputEncoding = $utf8NoBom
    [Console]::InputEncoding = $utf8NoBom
} catch { }

$ctxFile = [string]$env:AGY_QA_CONTEXT_FILE
if ([string]::IsNullOrWhiteSpace($ctxFile) -or -not (Test-Path -LiteralPath $ctxFile)) {
    Write-Output "{}"
    exit 0
}

# Capture the new temporary Q&A conversationId from SessionStart stdin payload so the launcher can auto-clean it on /exit
try {
    $stdinRaw = ([Console]::In.ReadToEnd()).TrimStart([char]0xFEFF)
    if (-not [string]::IsNullOrWhiteSpace($stdinRaw)) {
        $payload = $stdinRaw | ConvertFrom-Json
        $convIdProp = $payload.PSObject.Properties["conversationId"]
        if ($null -ne $convIdProp -and -not [string]::IsNullOrWhiteSpace([string]$convIdProp.Value)) {
            [System.IO.File]::WriteAllText("$ctxFile.convid", [string]$convIdProp.Value, (New-Object System.Text.UTF8Encoding($false)))
        }
    }
} catch { }

# One-shot guard: inject only into the initial forked Q&A session (not later /new sessions in the same pane)
$markerFile = "$ctxFile.loaded"
if (Test-Path -LiteralPath $markerFile) {
    Write-Output "{}"
    exit 0
}

try {
    $content = [System.IO.File]::ReadAllText($ctxFile, [System.Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($content)) {
        Write-Output "{}"
        exit 0
    }

    [System.IO.File]::WriteAllText($markerFile, (Get-Date).ToString("o"), (New-Object System.Text.UTF8Encoding($false)))

    # NOTE: Omit metadata to avoid Antigravity ScrubInternalFields map<string,string> panic.
    $resp = [ordered]@{
        injectSteps = @(
            [ordered]@{
                systemMessage = [ordered]@{
                    systemMessage = $content
                }
            }
        )
    }
    Write-Output ($resp | ConvertTo-Json -Depth 10 -Compress)
} catch {
    Write-Output "{}"
}
exit 0
