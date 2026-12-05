[CmdletBinding()]
param(
    [string]$HookPayloadFile = "",

    [string]$HandoffFile = "",

    [string]$TranscriptPath = "",

    [string]$Title = "",

    [string]$Model = "",

    [string]$WorkDir = "",

    [string]$InitialQuestion = "",

    [string]$ForceShell = "",

    [switch]$NewWindow,

    [switch]$NoRemoteControl,

    [switch]$Keep,

    [switch]$InlineFromLatest,

    [switch]$FromWtHotkey,

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# Ensure UTF-8 I/O so Chinese/Unicode text never garbles
try {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $OutputEncoding = $utf8NoBom
    [Console]::OutputEncoding = $utf8NoBom
    [Console]::InputEncoding = $utf8NoBom
} catch { }

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

function Write-HookPassThrough {
    Write-Output "{}"
    exit 0
}

function Write-HookTerminateMessage {
    param([string]$Message)
    # NOTE: Do NOT include systemMessage.metadata - Antigravity's ScrubInternalFields
    # panics on map<string,string> metadata fields in PreInvocation responses.
    $resp = [ordered]@{
        injectSteps = @(
            [ordered]@{
                systemMessage = [ordered]@{
                    systemMessage = $Message
                }
            }
        )
        terminationBehavior = "terminate"
    }
    Write-Output ($resp | ConvertTo-Json -Depth 10 -Compress)
    exit 0
}

function Quote-WinArg {
    param([string]$Arg)
    if ($null -eq $Arg -or $Arg.Length -eq 0) {
        return '""'
    }
    if ($Arg -notmatch '[\s"]') {
        return $Arg
    }
    $escaped = [regex]::Replace($Arg, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

function Join-WinArgs {
    param([string[]]$ArgArray)
    return (($ArgArray | ForEach-Object { Quote-WinArg $_ }) -join ' ')
}

function Escape-BatchLiteral {
    param([string]$Value)
    if ($null -eq $Value) { return "" }
    return $Value.Replace('%', '%%')
}

function Resolve-AgyExecutable {
    $cmd = Get-Command "agy.exe" -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { return $cmd.Source }
    if (-not [string]::IsNullOrWhiteSpace($env:ANTIGRAVITY_AGENTAPI_EXE) -and (Test-Path -LiteralPath $env:ANTIGRAVITY_AGENTAPI_EXE)) {
        return $env:ANTIGRAVITY_AGENTAPI_EXE
    }
    $fallback = Join-Path $env:LOCALAPPDATA "agy\bin\agy.exe"
    if (Test-Path -LiteralPath $fallback) { return $fallback }
    return "agy.exe"
}

function Resolve-CheapestModel {
    param([string]$RequestedModel)
    if (-not [string]::IsNullOrWhiteSpace($RequestedModel)) {
        return $RequestedModel.Trim()
    }
    return "gemini-4-hydrogen-low"
}

function Get-HostShellAndTerminal {
    param([string]$OverrideShell = "")

    $ancestors = New-Object System.Collections.Generic.List[object]

    # Single CIM query (~350ms total) instead of per-PID queries (~4000ms)
    $procMap = @{}
    try {
        $allProcs = Get-CimInstance Win32_Process -Property ProcessId,ParentProcessId,Name,ExecutablePath -ErrorAction SilentlyContinue
        foreach ($p in $allProcs) {
            $procMap[[int]$p.ProcessId] = $p
        }
    } catch { }

    $currentPid = $PID
    $visited = @{}

    for ($depth = 0; $depth -lt 25; $depth++) {
        if (-not $currentPid -or $visited.ContainsKey($currentPid)) { break }
        $visited[$currentPid] = $true

        if (-not $procMap.ContainsKey($currentPid)) { break }
        $proc = $procMap[$currentPid]

        $ancestors.Add([PSCustomObject]@{
            ProcessId       = [int]$proc.ProcessId
            ParentProcessId = [int]$proc.ParentProcessId
            Name            = [string]$proc.Name
            ExecutablePath  = [string]$proc.ExecutablePath
        })
        $currentPid = [int]$proc.ParentProcessId
    }

    # Find highest agy.exe in ancestor chain so we detect the host shell that launched agy
    $agyIndex = -1
    for ($i = 0; $i -lt $ancestors.Count; $i++) {
        if ($ancestors[$i].Name -ieq "agy.exe") {
            $agyIndex = $i
        }
    }

    $shellType = "powershell"
    $shellExe = "powershell.exe"
    $startIdx = if ($agyIndex -ge 0) { $agyIndex + 1 } else { 1 }

    for ($i = $startIdx; $i -lt $ancestors.Count; $i++) {
        $name = $ancestors[$i].Name.ToLowerInvariant()
        if ($name -eq "cmd.exe") {
            $shellType = "cmd"
            $shellExe = "cmd.exe"
            break
        } elseif ($name -eq "pwsh.exe") {
            $shellType = "pwsh"
            $shellExe = if ($ancestors[$i].ExecutablePath) { $ancestors[$i].ExecutablePath } else { "pwsh.exe" }
            break
        } elseif ($name -eq "powershell.exe") {
            $shellType = "powershell"
            $shellExe = "powershell.exe"
            break
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($OverrideShell)) {
        switch ($OverrideShell.Trim().ToLowerInvariant()) {
            "cmd"        { $shellType = "cmd"; $shellExe = "cmd.exe" }
            "powershell" { $shellType = "powershell"; $shellExe = "powershell.exe" }
            "pwsh"       { $shellType = "pwsh"; $shellExe = "pwsh.exe" }
        }
    }

    $hasWtAncestor = $false
    foreach ($a in $ancestors) {
        if ($a.Name -ieq "WindowsTerminal.exe") {
            $hasWtAncestor = $true
            break
        }
    }
    $inWindowsTerminal = (-not [string]::IsNullOrWhiteSpace($env:WT_SESSION)) -or $hasWtAncestor
    $wtCmd = Get-Command "wt.exe" -ErrorAction SilentlyContinue

    return [PSCustomObject]@{
        ShellType         = $shellType
        ShellExe          = $shellExe
        InWindowsTerminal = $inWindowsTerminal
        WtExe             = if ($wtCmd) { $wtCmd.Source } else { "" }
        AncestorChain     = ($ancestors | ForEach-Object { $_.Name }) -join " -> "
    }
}

function Parse-QaCommandArgs {
    param([string]$RawInput)

    $clean = $RawInput.Trim()
    if ($clean -match '(?s)<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>') {
        $clean = $Matches[1].Trim()
    }

    if ($clean -notmatch '(?is)^/qa(?:\s+(.*))?$') {
        return $null
    }

    $rest = if ($Matches[1]) { $Matches[1].Trim() } else { "" }
    $parsed = [ordered]@{
        NewWindow        = $false
        NoRemoteControl  = $false
        Keep             = $false
        InstallHotkey    = $false
        UninstallHotkey  = $false
        Hotkey           = ""
        Model            = ""
        Question         = ""
    }

    if (-not [string]::IsNullOrWhiteSpace($rest)) {
        $tokens = [regex]::Matches($rest, '(?:"([^"]*)")|(\S+)')
        $qParts = New-Object System.Collections.Generic.List[string]
        for ($i = 0; $i -lt $tokens.Count; $i++) {
            $t = if ($tokens[$i].Groups[1].Success) { $tokens[$i].Groups[1].Value } else { $tokens[$i].Groups[2].Value }
            if ($t -eq "--new-window") {
                $parsed.NewWindow = $true
            } elseif ($t -eq "--no-remote-control") {
                $parsed.NoRemoteControl = $true
            } elseif ($t -eq "--keep") {
                $parsed.Keep = $true
            } elseif ($t -eq "--install-hotkey") {
                $parsed.InstallHotkey = $true
            } elseif ($t -eq "--uninstall-hotkey") {
                $parsed.UninstallHotkey = $true
            } elseif ($t -eq "--key" -and ($i + 1) -lt $tokens.Count) {
                $i++
                $parsed.Hotkey = if ($tokens[$i].Groups[1].Success) { $tokens[$i].Groups[1].Value } else { $tokens[$i].Groups[2].Value }
            } elseif ($t -eq "--model" -and ($i + 1) -lt $tokens.Count) {
                $i++
                $parsed.Model = if ($tokens[$i].Groups[1].Success) { $tokens[$i].Groups[1].Value } else { $tokens[$i].Groups[2].Value }
            } else {
                $qParts.Add($t)
            }
        }
        $parsed.Question = ($qParts -join " ").Trim()
    }

    return [PSCustomObject]$parsed
}

function Get-ObjProp {
    param(
        [object]$Obj,
        [string]$Name
    )
    if ($null -eq $Obj) { return $null }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Get-AgyConversationMetaMap {
    param([string]$AgyPath)
    $map = @{}
    try {
        $lines = & $AgyPath conversations list --limit 0 2>$null
        foreach ($line in $lines) {
            if ($line -match '^\s*([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\s+\S+\s+\S+\s+\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}\s+(\S+)\s+(.*)$') {
                $cid = $Matches[1]
                $status = $Matches[2].Trim().ToLowerInvariant()
                $title = $Matches[3].Trim()
                $map[$cid] = [PSCustomObject]@{
                    Status = $status
                    Title  = $title
                }
            }
        }
    } catch { }
    return $map
}

function Get-ConversationPreview {
    param([string]$TranscriptFile)
    $lastSnippet = ""
    $firstUser = ""
    try {
        $lines = [System.IO.File]::ReadAllLines($TranscriptFile, [System.Text.Encoding]::UTF8)
        for ($i = 0; $i -lt [Math]::Min(10, $lines.Count); $i++) {
            if ($lines[$i] -match '"type":"USER_INPUT"') {
                try {
                    $o = $lines[$i] | ConvertFrom-Json
                    $c = [string](Get-ObjProp $o "content")
                    if ($c -match '(?s)<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>') { $c = $Matches[1].Trim() }
                    $c = ($c -replace '\s+', ' ').Trim()
                    if ($c.Length -gt 70) { $c = $c.Substring(0, 70) + "..." }
                    $firstUser = $c
                    break
                } catch { }
            }
        }
        for ($i = $lines.Count - 1; $i -ge 0; $i--) {
            $l = $lines[$i]
            if ($l -match '"type":"PLANNER_RESPONSE"') {
                try {
                    $o = $l | ConvertFrom-Json
                    $c = [string](Get-ObjProp $o "content")
                    if (-not [string]::IsNullOrWhiteSpace($c)) {
                        $s = ($c -replace '\s+', ' ').Trim()
                        if ($s.Length -gt 75) { $s = $s.Substring(0, 75) + "..." }
                        $lastSnippet = $s
                        break
                    }
                    $tcs = Get-ObjProp $o "tool_calls"
                    if ($null -ne $tcs) {
                        foreach ($tc in @($tcs)) {
                            if ([string](Get-ObjProp $tc "name") -eq "ask_question") {
                                $qf = (Format-AskQuestionCall -ToolCall $tc) -replace '\s+', ' '
                                if (-not [string]::IsNullOrWhiteSpace($qf)) {
                                    if ($qf.Length -gt 75) { $qf = $qf.Substring(0, 75) + "..." }
                                    $lastSnippet = "[Choice] $qf"
                                    break
                                }
                            }
                        }
                        if ($lastSnippet) { break }
                    }
                } catch { }
            } elseif ($l -match '"type":"USER_INPUT"') {
                try {
                    $o = $l | ConvertFrom-Json
                    $c = [string](Get-ObjProp $o "content")
                    if ($c -match '(?s)<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>') { $c = $Matches[1].Trim() }
                    $c = ($c -replace '\s+', ' ').Trim()
                    if ($c -and $c -notmatch '(?is)^/qa(\s|$)') {
                        if ($c.Length -gt 75) { $c = $c.Substring(0, 75) + "..." }
                        $lastSnippet = "User: $c"
                        break
                    }
                } catch { }
            }
        }
    } catch { }
    return [PSCustomObject]@{
        FirstUser   = $firstUser
        LastSnippet = if ($lastSnippet) { $lastSnippet } else { $firstUser }
    }
}

function Format-RelativeAge {
    param([datetime]$UtcTime)
    $span = (Get-Date).ToUniversalTime() - $UtcTime
    if ($span.TotalSeconds -lt 60) { return "$([Math]::Max(1, [int]$span.TotalSeconds))s ago" }
    if ($span.TotalMinutes -lt 60) { return "$([int]$span.TotalMinutes)m ago" }
    if ($span.TotalHours -lt 24) { return "$([int]$span.TotalHours)h ago" }
    return "$([int]$span.TotalDays)d ago"
}

function Convert-FileUriToLocalPath {
    param([string]$UriText)
    if ([string]::IsNullOrWhiteSpace($UriText)) { return "" }
    $raw = $UriText.Trim()
    if ($raw -notmatch '^file://') { return $raw }
    try {
        $u = New-Object System.Uri($raw)
        if (-not [string]::IsNullOrWhiteSpace($u.LocalPath)) {
            return $u.LocalPath
        }
    } catch { }
    $p = $raw -replace '^file:///', '' -replace '^file://', ''
    try { $p = [System.Uri]::UnescapeDataString($p) } catch { }
    $p = $p -replace '/', '\'
    return $p
}

function Normalize-WorkspacePath {
    param([string]$PathStr)
    if ([string]::IsNullOrWhiteSpace($PathStr)) { return "" }
    $p = $PathStr.Trim().Replace('/', '\')
    while ($p.Length -gt 3 -and $p.EndsWith('\')) {
        $p = $p.Substring(0, $p.Length - 1)
    }
    return $p.ToLowerInvariant()
}

function Get-ConversationWorkspaceMap {
    param(
        [string]$AppDataRoot,
        [string[]]$ConversationIds
    )
    $map = @{}
    if ([string]::IsNullOrWhiteSpace($AppDataRoot) -or $null -eq $ConversationIds -or $ConversationIds.Count -eq 0) {
        return $map
    }
    $dbPath = Join-Path $AppDataRoot "conversation_summaries.db"
    if (-not (Test-Path -LiteralPath $dbPath)) {
        return $map
    }

    $idList = @($ConversationIds | Where-Object { $_ -match '^[0-9a-fA-F-]+$' } | Select-Object -Unique)
    if ($idList.Count -eq 0) { return $map }

    $prevDbEnv = $env:AGY_QA_DB_PATH
    $prevIdsEnv = $env:AGY_QA_DB_IDS
    $rawJson = ""
    try {
        $env:AGY_QA_DB_PATH = $dbPath
        $env:AGY_QA_DB_IDS = ($idList -join ",")

        # 1) Try node built-in node:sqlite (Node 22.5+)
        $nodeCmd = Get-Command node -ErrorAction SilentlyContinue
        if ($nodeCmd -and [string]::IsNullOrWhiteSpace($rawJson)) {
            $nodeScript = @'
const { DatabaseSync } = require('node:sqlite');
const dbPath = process.env.AGY_QA_DB_PATH;
const ids = (process.env.AGY_QA_DB_IDS || '').split(',').filter(Boolean);
if (!dbPath || ids.length === 0) { console.log('{}'); process.exit(0); }
const db = new DatabaseSync(dbPath, { readOnly: true });
const placeholders = ids.map(() => '?').join(',');
const rows = db.prepare(`SELECT conversation_id, workspace_uris FROM conversation_summaries WHERE conversation_id IN (${placeholders})`).all(...ids);
db.close();
const out = {};
for (const r of rows) {
  try {
    const arr = JSON.parse(r.workspace_uris || '[]');
    if (Array.isArray(arr) && arr.length > 0) out[r.conversation_id] = arr;
  } catch {}
}
console.log(JSON.stringify(out));
'@
            try {
                $out = (& $nodeCmd.Source -e $nodeScript 2>$null) -join "`n"
                if ($LASTEXITCODE -eq 0 -and $out.Trim().StartsWith("{")) {
                    $rawJson = $out.Trim()
                }
            } catch { }
        }

        # 2) Fallback: Python stdlib sqlite3 (skip Windows Store stub)
        if ([string]::IsNullOrWhiteSpace($rawJson)) {
            $pyExe = $null
            foreach ($pyName in @("python", "python3")) {
                $c = Get-Command $pyName -ErrorAction SilentlyContinue
                if ($c -and $c.Source -notmatch 'WindowsApps') {
                    $pyExe = $c.Source
                    break
                }
            }
            if ($pyExe) {
                $pyScript = @'
import json, os, sqlite3
db_path = os.environ.get("AGY_QA_DB_PATH", "")
ids = [x for x in os.environ.get("AGY_QA_DB_IDS", "").split(",") if x]
if not db_path or not ids:
    print("{}")
    raise SystemExit(0)
con = sqlite3.connect("file:" + db_path + "?mode=ro", uri=True)
cur = con.cursor()
q = "SELECT conversation_id, workspace_uris FROM conversation_summaries WHERE conversation_id IN (" + ",".join("?" for _ in ids) + ")"
out = {}
for cid, uris in cur.execute(q, ids):
    try:
        arr = json.loads(uris or "[]")
        if isinstance(arr, list) and arr:
            out[cid] = arr
    except Exception:
        pass
con.close()
print(json.dumps(out))
'@
                try {
                    $out = (& $pyExe -c $pyScript 2>$null) -join "`n"
                    if ($LASTEXITCODE -eq 0 -and $out.Trim().StartsWith("{")) {
                        $rawJson = $out.Trim()
                    }
                } catch { }
            }
        }

        if (-not [string]::IsNullOrWhiteSpace($rawJson)) {
            $parsed = $rawJson | ConvertFrom-Json
            foreach ($prop in $parsed.PSObject.Properties) {
                $localPaths = New-Object System.Collections.Generic.List[string]
                foreach ($u in @($prop.Value)) {
                    $lp = Convert-FileUriToLocalPath -UriText ([string]$u)
                    if (-not [string]::IsNullOrWhiteSpace($lp)) {
                        $localPaths.Add($lp)
                    }
                }
                if ($localPaths.Count -gt 0) {
                    $map[$prop.Name] = @($localPaths.ToArray())
                }
            }
        }
    } catch { } finally {
        if ($null -eq $prevDbEnv) { Remove-Item Env:AGY_QA_DB_PATH -ErrorAction SilentlyContinue } else { $env:AGY_QA_DB_PATH = $prevDbEnv }
        if ($null -eq $prevIdsEnv) { Remove-Item Env:AGY_QA_DB_IDS -ErrorAction SilentlyContinue } else { $env:AGY_QA_DB_IDS = $prevIdsEnv }
    }

    return $map
}

function Get-WtLeftPaneVisibleText {
    $diagOut = ""
    try {
        if (-not ("QaWtUia3" -as [type])) {
            $cs = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class QaWtUia3 {
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int left, top, right, bottom; }
    [StructLayout(LayoutKind.Sequential)]
    public struct POINT { public int x, y; }

    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();

    [ComImport, Guid("352ffba8-0973-437c-a61f-f64cafd81df9"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomationCondition { }

    [ComImport, Guid("14314595-b4bc-4055-95f2-58f2e42c9855"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomationElementArray {
        [PreserveSig] int get_Length(out int length);
        [PreserveSig] int GetElement(int index, out IUIAutomationElement element);
    }

    [ComImport, Guid("ce4ae76a-e717-4c98-81ea-47371d028eb6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomationTextRangeArray {
        [PreserveSig] int get_Length(out int length);
        [PreserveSig] int GetElement(int index, out IUIAutomationTextRange element);
    }

    [ComImport, Guid("a543cc6a-f4ae-494b-8239-c814481187a8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomationTextRange {
        [PreserveSig] int Clone(out IntPtr clonedRange);
        [PreserveSig] int Compare(IntPtr range, out int areSame);
        [PreserveSig] int CompareEndpoints(int srcEndPoint, IntPtr range, int targetEndPoint, out int compValue);
        [PreserveSig] int ExpandToEnclosingUnit(int textUnit);
        [PreserveSig] int FindAttribute(int attr, [MarshalAs(UnmanagedType.Struct)] object val, int backward, out IntPtr found);
        [PreserveSig] int FindText([MarshalAs(UnmanagedType.BStr)] string text, int backward, int ignoreCase, out IntPtr found);
        [PreserveSig] int GetAttributeValue(int attr, out object value);
        [PreserveSig] int GetBoundingRectangles(out IntPtr boundingRects);
        [PreserveSig] int GetEnclosingElement(out IntPtr enclosingElement);
        [PreserveSig] int GetText(int maxLength, [MarshalAs(UnmanagedType.BStr)] out string text);
    }

    [ComImport, Guid("32eba289-3583-42c9-9c59-3b6d9a1e9b6a"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomationTextPattern {
        [PreserveSig] int RangeFromPoint(POINT pt, out IUIAutomationTextRange range);
        [PreserveSig] int RangeFromChild(IUIAutomationElement child, out IUIAutomationTextRange range);
        [PreserveSig] int GetSelection(out IUIAutomationTextRangeArray ranges);
        [PreserveSig] int GetVisibleRanges(out IUIAutomationTextRangeArray ranges);
        [PreserveSig] int get_DocumentRange(out IUIAutomationTextRange range);
        [PreserveSig] int get_SupportedTextSelection(out int supportedTextSelection);
    }

    [ComImport, Guid("d22108aa-8ac5-49a5-837b-37bbb3d7591e"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomationElement {
        [PreserveSig] int SetFocus();
        [PreserveSig] int GetRuntimeId(out IntPtr runtimeId);
        [PreserveSig] int FindFirst(int scope, IUIAutomationCondition condition, out IUIAutomationElement found);
        [PreserveSig] int FindAll(int scope, IUIAutomationCondition condition, out IUIAutomationElementArray found);
        [PreserveSig] int FindFirstBuildCache(int scope, IUIAutomationCondition condition, IntPtr cacheRequest, out IUIAutomationElement found);
        [PreserveSig] int FindAllBuildCache(int scope, IUIAutomationCondition condition, IntPtr cacheRequest, out IUIAutomationElementArray found);
        [PreserveSig] int BuildUpdatedCache(IntPtr cacheRequest, out IUIAutomationElement updatedElement);
        [PreserveSig] int GetCurrentPropertyValue(int propertyId, out object retVal);
        [PreserveSig] int GetCurrentPropertyValueEx(int propertyId, int ignoreDefaultValue, out object retVal);
        [PreserveSig] int GetCachedPropertyValue(int propertyId, out object retVal);
        [PreserveSig] int GetCachedPropertyValueEx(int propertyId, int ignoreDefaultValue, out object retVal);
        [PreserveSig] int GetCurrentPatternAs(int patternId, ref Guid riid, out IntPtr patternObject);
        [PreserveSig] int GetCachedPatternAs(int patternId, ref Guid riid, out IntPtr patternObject);
        [PreserveSig] int GetCurrentPattern(int patternId, [MarshalAs(UnmanagedType.IUnknown)] out object patternObject);
        [PreserveSig] int GetCachedPattern(int patternId, [MarshalAs(UnmanagedType.IUnknown)] out object patternObject);
        [PreserveSig] int GetCachedParent(out IUIAutomationElement parent);
        [PreserveSig] int GetCachedChildren(out IUIAutomationElementArray children);
        [PreserveSig] int get_CurrentProcessId(out int retVal);
        [PreserveSig] int get_CurrentControlType(out int retVal);
        [PreserveSig] int get_CurrentLocalizedControlType([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentName([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentAcceleratorKey([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentAccessKey([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentHasKeyboardFocus(out int retVal);
        [PreserveSig] int get_CurrentIsKeyboardFocusable(out int retVal);
        [PreserveSig] int get_CurrentIsEnabled(out int retVal);
        [PreserveSig] int get_CurrentAutomationId([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentClassName([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentHelpText([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentCulture(out int retVal);
        [PreserveSig] int get_CurrentIsControlElement(out int retVal);
        [PreserveSig] int get_CurrentIsContentElement(out int retVal);
        [PreserveSig] int get_CurrentIsPassword(out int retVal);
        [PreserveSig] int get_CurrentNativeWindowHandle(out IntPtr retVal);
        [PreserveSig] int get_CurrentItemType([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentIsOffscreen(out int retVal);
        [PreserveSig] int get_CurrentOrientation(out int retVal);
        [PreserveSig] int get_CurrentFrameworkId([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentIsRequiredForForm(out int retVal);
        [PreserveSig] int get_CurrentItemStatus([MarshalAs(UnmanagedType.BStr)] out string retVal);
        [PreserveSig] int get_CurrentBoundingRectangle(out RECT retVal);
    }

    [ComImport, Guid("30cbe57d-d9d0-452a-ab13-7ac5ac4825ee"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomation {
        [PreserveSig] int CompareElements(IUIAutomationElement el1, IUIAutomationElement el2, out int areSame);
        [PreserveSig] int CompareRuntimeIds(IntPtr runtimeId1, IntPtr runtimeId2, out int areSame);
        [PreserveSig] int GetRootElement(out IUIAutomationElement root);
        [PreserveSig] int ElementFromHandle(IntPtr hwnd, out IUIAutomationElement element);
        [PreserveSig] int ElementFromPoint(POINT pt, out IUIAutomationElement element);
        [PreserveSig] int GetFocusedElement(out IUIAutomationElement element);
        [PreserveSig] int GetRootElementBuildCache(IntPtr cacheRequest, out IUIAutomationElement root);
        [PreserveSig] int ElementFromHandleBuildCache(IntPtr hwnd, IntPtr cacheRequest, out IUIAutomationElement element);
        [PreserveSig] int ElementFromPointBuildCache(POINT pt, IntPtr cacheRequest, out IUIAutomationElement element);
        [PreserveSig] int GetFocusedElementBuildCache(IntPtr cacheRequest, out IUIAutomationElement element);
        [PreserveSig] int CreateTreeWalker(IUIAutomationCondition pCondition, out IntPtr walker);
        [PreserveSig] int get_ControlViewWalker(out IntPtr walker);
        [PreserveSig] int get_ContentViewWalker(out IntPtr walker);
        [PreserveSig] int get_RawViewWalker(out IntPtr walker);
        [PreserveSig] int get_RawViewCondition(out IUIAutomationCondition condition);
        [PreserveSig] int get_ControlViewCondition(out IUIAutomationCondition condition);
        [PreserveSig] int get_ContentViewCondition(out IUIAutomationCondition condition);
        [PreserveSig] int CreateCacheRequest(out IntPtr cacheRequest);
        [PreserveSig] int CreateTrueCondition(out IUIAutomationCondition newCondition);
        [PreserveSig] int CreateFalseCondition(out IUIAutomationCondition newCondition);
        [PreserveSig] int CreatePropertyCondition(int propertyId, [MarshalAs(UnmanagedType.Struct)] object value, out IUIAutomationCondition newCondition);
    }

    private static IUIAutomation CreateUia() {
        try {
            Type t8 = Type.GetTypeFromCLSID(new Guid("e22ad333-b25f-460c-83d0-0581107395c9"));
            if (t8 != null) return (IUIAutomation)Activator.CreateInstance(t8);
        } catch { }
        Type t = Type.GetTypeFromCLSID(new Guid("ff48dba4-60ef-4201-aa87-54103eef594e"));
        return (IUIAutomation)Activator.CreateInstance(t);
    }

    public static string ReadLeftTermControlText(out string diag) {
        diag = "";
        try {
            IUIAutomation uia = CreateUia();
            if (uia == null) { diag = "no_uia"; return ""; }

            IUIAutomationElement win = null;
            IntPtr fg = GetForegroundWindow();
            if (fg != IntPtr.Zero) {
                uia.ElementFromHandle(fg, out win);
            }
            if (win == null) {
                IUIAutomationElement root = null;
                uia.GetRootElement(out root);
                if (root != null) {
                    IUIAutomationCondition winCond = null;
                    uia.CreatePropertyCondition(30012, "CASCADIA_HOSTING_WINDOW_CLASS", out winCond);
                    if (winCond != null) root.FindFirst(2, winCond, out win);
                }
            }
            if (win == null) { diag = "no_win fg=" + fg.ToInt64(); return ""; }

            IUIAutomationCondition cond = null;
            uia.CreatePropertyCondition(30012, "TermControl", out cond);
            if (cond == null) { diag = "no_cond"; return ""; }

            IUIAutomationElementArray arr = null;
            int count = 0;
            for (int attempt = 0; attempt < 2; attempt++) {
                win.FindAll(4, cond, out arr);
                count = 0;
                if (arr != null) arr.get_Length(out count);
                if (count >= 2) break;
                if (attempt == 0) System.Threading.Thread.Sleep(120);
            }
            if (arr == null || count < 1) { diag = "controls=0"; return ""; }

            IUIAutomationElement focused = null;
            try { uia.GetFocusedElement(out focused); } catch { }
            RECT focusedRect = new RECT();
            bool hasFocusedRect = false;
            if (focused != null) {
                try { focused.get_CurrentBoundingRectangle(out focusedRect); hasFocusedRect = (focusedRect.right > focusedRect.left); } catch { }
            }

            List<IUIAutomationElement> visible = new List<IUIAutomationElement>();
            IUIAutomationElement leftSibling = null;
            int bestGap = int.MaxValue;
            IUIAutomationElement leftmost = null;
            int leftmostX = int.MaxValue;

            for (int i = 0; i < count; i++) {
                IUIAutomationElement el = null;
                arr.GetElement(i, out el);
                if (el == null) continue;
                int offscreen = 0;
                try { el.get_CurrentIsOffscreen(out offscreen); } catch { }
                if (offscreen != 0) continue;
                RECT r;
                try { el.get_CurrentBoundingRectangle(out r); } catch { continue; }
                int w = r.right - r.left;
                int h = r.bottom - r.top;
                if (w < 40 || h < 40) continue;

                int isSame = 0;
                if (focused != null) {
                    try { uia.CompareElements(el, focused, out isSame); } catch { }
                }
                visible.Add(el);

                if (r.left < leftmostX) {
                    leftmostX = r.left;
                    leftmost = el;
                }

                if (isSame == 0 && hasFocusedRect) {
                    bool vOverlap = (r.top < focusedRect.bottom - 20) && (r.bottom > focusedRect.top + 20);
                    if (vOverlap && r.right <= focusedRect.left + 80) {
                        int gap = Math.Abs(focusedRect.left - r.right);
                        if (gap < bestGap) {
                            bestGap = gap;
                            leftSibling = el;
                        }
                    }
                }
            }

            IUIAutomationElement target = leftSibling;
            if (target == null && visible.Count >= 2) {
                target = leftmost;
            }
            if (target == null) {
                diag = "controls=" + count + " visible=" + visible.Count + " no_target";
                return "";
            }

            StringBuilder sb = new StringBuilder();
            try {
                string name;
                target.get_CurrentName(out name);
                if (!string.IsNullOrWhiteSpace(name)) sb.AppendLine(name);
            } catch { }

            object patObj = null;
            target.GetCurrentPattern(10014, out patObj);
            IUIAutomationTextPattern tp = patObj as IUIAutomationTextPattern;
            int rangeCount = 0;
            if (tp != null) {
                IUIAutomationTextRangeArray ranges = null;
                try { tp.GetVisibleRanges(out ranges); } catch { }
                if (ranges != null) {
                    ranges.get_Length(out rangeCount);
                    for (int i = 0; i < rangeCount; i++) {
                        IUIAutomationTextRange r = null;
                        ranges.GetElement(i, out r);
                        if (r != null) {
                            string txt = null;
                            try { r.GetText(16000, out txt); } catch { }
                            if (!string.IsNullOrWhiteSpace(txt)) sb.AppendLine(txt);
                        }
                    }
                }
                if (sb.Length < 40) {
                    IUIAutomationTextRange doc = null;
                    try { tp.get_DocumentRange(out doc); } catch { }
                    if (doc != null) {
                        string txt = null;
                        try { doc.GetText(16000, out txt); } catch { }
                        if (!string.IsNullOrWhiteSpace(txt)) sb.AppendLine(txt);
                    }
                }
            }

            diag = "controls=" + count + " visible=" + visible.Count + " ranges=" + rangeCount + " textLen=" + sb.Length;
            return sb.ToString();
        } catch (Exception ex) {
            diag = "err=" + ex.GetType().Name + ":" + ex.Message;
            return "";
        }
    }
}
'@
            Add-Type -TypeDefinition $cs -Language CSharp -ErrorAction Stop
        }
        $txt = [QaWtUia3]::ReadLeftTermControlText([ref]$diagOut)
        return [PSCustomObject]@{ Text = $txt; Diag = $diagOut }
    } catch {
        return [PSCustomObject]@{ Text = ""; Diag = "ps_err=$($_.Exception.Message)" }
    }
}

function Match-WorkspacePathInText {
    param(
        [string]$Haystack,
        [object[]]$SortedWorkspaces,
        [string]$HomeNorm
    )
    if ([string]::IsNullOrWhiteSpace($Haystack)) { return @() }
    $hits = New-Object System.Collections.Generic.List[string]
    foreach ($entry in $SortedWorkspaces) {
        $orig = [string]$entry.Value
        $norm = [string]$entry.Key
        $variants = New-Object System.Collections.Generic.List[string]
        $variants.Add($orig)
        $variants.Add($orig.Replace('\', '/'))
        if ($HomeNorm -and $norm -eq $HomeNorm) {
            $variants.Add("~")
        } elseif ($HomeNorm -and $norm.StartsWith($HomeNorm + "\")) {
            $rel = $orig.Substring($HomeNorm.Length)
            $variants.Add("~" + $rel)
            $variants.Add("~" + $rel.Replace('\', '/'))
        }

        foreach ($v in $variants) {
            $escaped = [regex]::Escape($v)
            $pattern = if ($v -eq "~") {
                '(?<![\\/\w.-])~(?![\\/\w.-])'
            } else {
                "(?i)(?<![\\/\w.-])$escaped(?![\\/\w.-])"
            }
            if ($Haystack -match $pattern) {
                $hits.Add($norm)
                break
            }
        }
    }
    return @($hits.ToArray())
}

function Convert-ToCompactMatchText {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return "" }
    $s = $Text
    # Strip markdown links [label](url) -> label
    $s = [regex]::Replace($s, '\[([^\]]+)\]\([^)]+\)', '$1')
    # Strip markdown formatting & box-drawing / control chars, then remove all whitespace so split-pane line wraps never break matches
    $s = $s -replace '[`*_#>|~]', ''
    $s = [regex]::Replace($s, '[\s\p{C}\u2500-\u257F]+', '')
    return $s.ToLowerInvariant()
}

function Get-CandidateRecentProbes {
    param(
        [string]$TranscriptFile,
        [string]$Title,
        [string]$LastSnippet
    )
    $probes = New-Object System.Collections.Generic.List[string]
    $seen = New-Object System.Collections.Generic.HashSet[string]

    $addChunks = {
        param([string]$RawText)
        $compact = Convert-ToCompactMatchText -Text $RawText
        if ($compact.Length -lt 10) { return }
        $winLen = [Math]::Min(18, $compact.Length)
        $positions = New-Object System.Collections.Generic.List[int]
        $positions.Add(0)
        if ($compact.Length -gt $winLen + 8) {
            $positions.Add([Math]::Max(0, $compact.Length - $winLen))
        }
        if ($compact.Length -gt ($winLen * 2) + 12) {
            $positions.Add([int](($compact.Length - $winLen) / 2))
        }
        foreach ($pos in $positions) {
            $chunk = $compact.Substring($pos, $winLen)
            if ($chunk.Length -ge 10 -and $seen.Add($chunk)) {
                $probes.Add($chunk)
            }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($LastSnippet)) {
        & $addChunks ($LastSnippet -replace '^(\[Choice\]|User:)\s*', '' -replace '\.\.\.$', '')
    }
    if (-not [string]::IsNullOrWhiteSpace($Title)) {
        & $addChunks $Title
    }

    if (-not [string]::IsNullOrWhiteSpace($TranscriptFile) -and (Test-Path -LiteralPath $TranscriptFile)) {
        try {
            $lines = [System.IO.File]::ReadAllLines($TranscriptFile, [System.Text.Encoding]::UTF8)
            $msgFound = 0
            for ($i = $lines.Count - 1; $i -ge 0 -and $msgFound -lt 6; $i--) {
                $l = $lines[$i]
                if ($l -match '"type":"PLANNER_RESPONSE"') {
                    try {
                        $o = $l | ConvertFrom-Json
                        $c = [string](Get-ObjProp $o "content")
                        if (-not [string]::IsNullOrWhiteSpace($c)) {
                            & $addChunks $c
                            $msgFound++
                            continue
                        }
                        $tcs = Get-ObjProp $o "tool_calls"
                        if ($null -ne $tcs) {
                            foreach ($tc in @($tcs)) {
                                if ([string](Get-ObjProp $tc "name") -eq "ask_question") {
                                    $qf = Format-AskQuestionCall -ToolCall $tc
                                    if (-not [string]::IsNullOrWhiteSpace($qf)) {
                                        & $addChunks $qf
                                        $msgFound++
                                    }
                                }
                            }
                        }
                    } catch { }
                } elseif ($l -match '"type":"USER_INPUT"') {
                    try {
                        $o = $l | ConvertFrom-Json
                        $c = [string](Get-ObjProp $o "content")
                        if ($c -match '(?s)<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>') { $c = $Matches[1].Trim() }
                        if (-not [string]::IsNullOrWhiteSpace($c) -and $c -notmatch '(?is)^/qa(\s|$)') {
                            & $addChunks $c
                            $msgFound++
                        }
                    } catch { }
                }
            }
        } catch { }
    }

    return @($probes.ToArray())
}

function Resolve-WtLeftPaneWorkspace {
    param([object[]]$Candidates)
    if ($null -eq $Candidates -or $Candidates.Count -lt 2) { return $null }

    $uiaRes = Get-WtLeftPaneVisibleText
    $paneText = [string]$uiaRes.Text
    $uiaDiag = [string]$uiaRes.Diag

    $writeDiag = {
        param([string]$Tier, [string]$Matched)
        if ($env:AGY_QA_DEBUG -ne "1") { return }
        try {
            $dDir = Join-Path $env:TEMP "agy-qa-fork"
            if (-not (Test-Path -LiteralPath $dDir)) { New-Item -ItemType Directory -Path $dDir -Force | Out-Null }
            $dFile = Join-Path $dDir "wt-uia-diag.txt"
            $line = "$(Get-Date -Format 's') | $uiaDiag | tier=$Tier | matched=$Matched"
            [System.IO.File]::WriteAllText($dFile, $line, (New-Object System.Text.UTF8Encoding($false)))
        } catch { }
    }

    if ([string]::IsNullOrWhiteSpace($paneText)) {
        & $writeDiag "empty" ""
        return $null
    }

    # Tier 0: Exact candidate ConversationId visible in left pane (e.g. /remote-control URL)
    $compactPane = Convert-ToCompactMatchText -Text $paneText
    $idWsHits = New-Object System.Collections.Generic.HashSet[string]
    foreach ($c in $Candidates) {
        $cidCompact = ([string]$c.ConversationId).ToLowerInvariant()
        if ($cidCompact.Length -ge 16 -and $compactPane.Contains($cidCompact)) {
            $cWs = Normalize-WorkspacePath -PathStr ([string]$c.PrimaryWorkspace)
            if ($cWs) { [void]$idWsHits.Add($cWs) }
        }
    }
    if ($idWsHits.Count -eq 1) {
        $onlyWs = @($idWsHits)[0]
        & $writeDiag "tier0_conversation_id" $onlyWs
        return $onlyWs
    }

    $nonEmptyLines = @($paneText -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $botStart = [Math]::Max(0, $nonEmptyLines.Count - 5)
    $bottomBarText = if ($nonEmptyLines.Count -gt 0) { ($nonEmptyLines[$botStart..($nonEmptyLines.Count - 1)] -join "`n") } else { "" }
    $topBarText = if ($nonEmptyLines.Count -gt 0) { ($nonEmptyLines[0..([Math]::Min(3, $nonEmptyLines.Count - 1))] -join "`n") } else { "" }

    # Collect unique candidate workspaces, sorted longest-first so deeper paths beat parent paths (e.g. ~/proj beats ~)
    $wsEntries = @{}
    foreach ($c in $Candidates) {
        foreach ($wp in @($c.WorkspacePaths)) {
            $norm = Normalize-WorkspacePath -PathStr $wp
            if ($norm -and -not $wsEntries.ContainsKey($norm)) {
                $wsEntries[$norm] = $wp
            }
        }
    }
    if ($wsEntries.Count -lt 2) {
        & $writeDiag "single_ws" ""
        return $null
    }

    $sortedWs = @($wsEntries.GetEnumerator() | Sort-Object { $_.Key.Length } -Descending)
    $homeNorm = Normalize-WorkspacePath -PathStr $env:USERPROFILE

    # Tier 1A: Exact full or ~-relative path in agy bottom status bar (last 5 non-empty lines)
    $botHits = @(Match-WorkspacePathInText -Haystack $bottomBarText -SortedWorkspaces $sortedWs -HomeNorm $homeNorm)
    if ($botHits.Count -ge 1) {
        & $writeDiag "tier1a_bottom_path" $botHits[0]
        return $botHits[0]
    }

    # Tier 1B: Unique leaf directory name in agy bottom status bar or top bar
    $leafCounts = @{}
    foreach ($entry in $sortedWs) {
        $leaf = Split-Path -Leaf ([string]$entry.Value)
        if (-not [string]::IsNullOrWhiteSpace($leaf)) {
            $lk = $leaf.ToLowerInvariant()
            $leafCounts[$lk] = if ($leafCounts.ContainsKey($lk)) { $leafCounts[$lk] + 1 } else { 1 }
        }
    }
    foreach ($chromeSlice in @($bottomBarText, $topBarText)) {
        $leafHits = New-Object System.Collections.Generic.List[string]
        foreach ($entry in $sortedWs) {
            $leaf = Split-Path -Leaf ([string]$entry.Value)
            if ([string]::IsNullOrWhiteSpace($leaf) -or $leaf.Length -lt 2) { continue }
            if ($leafCounts[$leaf.ToLowerInvariant()] -ne 1) { continue }
            $escLeaf = [regex]::Escape($leaf)
            if ($chromeSlice -match "(?i)(?<![\\/\w.-])$escLeaf(?![\\/\w.-])") {
                $leafHits.Add([string]$entry.Key)
            }
        }
        if ($leafHits.Count -eq 1) {
            & $writeDiag "tier1b_chrome_leaf" $leafHits[0]
            return $leafHits[0]
        }
    }

    # Tier 1C: Exact full or ~-relative path in top bar
    $topHits = @(Match-WorkspacePathInText -Haystack $topBarText -SortedWorkspaces $sortedWs -HomeNorm $homeNorm)
    if ($topHits.Count -ge 1) {
        & $writeDiag "tier1c_top_path" $topHits[0]
        return $topHits[0]
    }

    # Tier 2: Markdown-stripped, wrap-insensitive matching of recent conversation turns in left pane text
    $wsScores = @{}
    $candDiag = New-Object System.Collections.Generic.List[string]
    foreach ($c in $Candidates) {
        $cWs = Normalize-WorkspacePath -PathStr ([string]$c.PrimaryWorkspace)
        if (-not $cWs) { continue }
        $probes = @(Get-CandidateRecentProbes -TranscriptFile $c.TranscriptPath -Title $c.Title -LastSnippet $c.LastSnippet)
        $score = 0
        foreach ($p in $probes) {
            if ($compactPane.Contains($p)) {
                $score += $p.Length
            }
        }
        $candDiag.Add("$($c.ConversationId.Substring(0,8))=$score")
        if (-not $wsScores.ContainsKey($cWs) -or $score -gt $wsScores[$cWs]) {
            $wsScores[$cWs] = $score
        }
    }
    $rankedWs = @($wsScores.GetEnumerator() | Sort-Object -Property Value -Descending)
    if ($rankedWs.Count -ge 1 -and [int]$rankedWs[0].Value -gt 0) {
        $bestScore = [int]$rankedWs[0].Value
        $secondScore = if ($rankedWs.Count -ge 2) { [int]$rankedWs[1].Value } else { 0 }
        if ($bestScore -gt $secondScore) {
            & $writeDiag "tier2_compact_turns" "$($rankedWs[0].Key) ($($candDiag -join ','))"
            return [string]$rankedWs[0].Key
        }
    }

    # Tier 3: Unique full/~ path anywhere in left pane visible text (only if unambiguous)
    $fullHits = @(Match-WorkspacePathInText -Haystack $paneText -SortedWorkspaces $sortedWs -HomeNorm $homeNorm)
    if ($fullHits.Count -eq 1) {
        & $writeDiag "tier3_full_unique_path" $fullHits[0]
        return $fullHits[0]
    }

    & $writeDiag "no_match" "fullHits=$($fullHits.Count);scores=$($candDiag -join ',')"
    return $null
}

function Filter-CandidatesByWorkspace {
    param(
        [object[]]$Candidates,
        [string]$TargetDir
    )
    if ($null -eq $Candidates -or $Candidates.Count -eq 0 -or [string]::IsNullOrWhiteSpace($TargetDir)) {
        return @()
    }
    $normTarget = Normalize-WorkspacePath -PathStr $TargetDir
    if ([string]::IsNullOrWhiteSpace($normTarget)) { return @() }
    $matched = New-Object System.Collections.Generic.List[object]
    foreach ($c in $Candidates) {
        foreach ($nw in @($c.NormalizedWorkspaces)) {
            if ($nw -eq $normTarget) {
                $matched.Add($c)
                break
            }
        }
    }
    return @($matched.ToArray())
}

function Find-MainConversationCandidates {
    param(
        [string]$AppDataRoot,
        [string]$AgyPath
    )

    $brainDir = Join-Path $AppDataRoot "brain"
    if (-not (Test-Path -LiteralPath $brainDir)) {
        return @()
    }

    $metaMap = Get-AgyConversationMetaMap -AgyPath $AgyPath

    $rawDirs = Get-ChildItem -LiteralPath $brainDir -Directory -ErrorAction SilentlyContinue |
        ForEach-Object {
            $tPath = Join-Path $_.FullName ".system_generated\logs\transcript.jsonl"
            if (Test-Path -LiteralPath $tPath) {
                $fi = Get-Item -LiteralPath $tPath -ErrorAction SilentlyContinue
                if ($fi) {
                    [PSCustomObject]@{
                        ConversationId = $_.Name
                        ArtifactDir    = $_.FullName
                        TranscriptPath = $tPath
                        LastWriteUtc   = $fi.LastWriteTimeUtc
                    }
                }
            }
        } |
        Sort-Object -Property LastWriteUtc -Descending |
        Select-Object -First 40

    $mainList = New-Object System.Collections.Generic.List[object]
    foreach ($c in $rawDirs) {
        try {
            $headLines = @(Get-Content -LiteralPath $c.TranscriptPath -TotalCount 6 -Encoding UTF8)
            if ($headLines.Count -eq 0) { continue }
            $headBlob = $headLines -join "`n"

            # Exclude our own temporary QA fork sessions
            if ($headBlob -match 'Independent Q&A Fork of Main Conversation') { continue }

            # Strictly require a real user-initiated main conversation (excludes all subagents / swarm workers!)
            $hasUserExplicit = $false
            foreach ($hl in $headLines) {
                if ($hl -match '"source":"USER_EXPLICIT"' -and $hl -match '"type":"USER_INPUT"') {
                    $hasUserExplicit = $true
                    break
                }
            }
            if (-not $hasUserExplicit) { continue }

            $status = "unknown"
            $title = ""
            if ($metaMap.ContainsKey($c.ConversationId)) {
                $status = $metaMap[$c.ConversationId].Status
                $title = $metaMap[$c.ConversationId].Title
            }
            $prev = Get-ConversationPreview -TranscriptFile $c.TranscriptPath
            if ([string]::IsNullOrWhiteSpace($title) -or $title -eq "(untitled)") {
                $title = if ($prev.FirstUser) { $prev.FirstUser } else { $c.ConversationId.Substring(0, 8) }
            }

            $mainList.Add([PSCustomObject]@{
                ConversationId       = $c.ConversationId
                ArtifactDir          = $c.ArtifactDir
                TranscriptPath       = $c.TranscriptPath
                LastWriteUtc         = $c.LastWriteUtc
                Status               = $status
                Title                = $title
                LastSnippet          = $prev.LastSnippet
                WorkspacePaths       = @()
                NormalizedWorkspaces = @()
                PrimaryWorkspace     = ""
            })
            if ($mainList.Count -ge 12) { break }
        } catch { continue }
    }

    if ($mainList.Count -gt 0) {
        $wsMap = Get-ConversationWorkspaceMap -AppDataRoot $AppDataRoot -ConversationIds @($mainList | ForEach-Object { $_.ConversationId })
        foreach ($m in $mainList) {
            if ($wsMap.ContainsKey($m.ConversationId)) {
                $paths = @($wsMap[$m.ConversationId])
                $m.WorkspacePaths = $paths
                $m.NormalizedWorkspaces = @($paths | ForEach-Object { Normalize-WorkspacePath -PathStr $_ } | Where-Object { $_ })
                if ($paths.Count -gt 0) { $m.PrimaryWorkspace = $paths[0] }
            }
        }
    }

    # Prefer currently active main conversations when any exist
    $activeOnes = @($mainList | Where-Object { $_.Status -eq "active" })
    if ($activeOnes.Count -gt 0) {
        return $activeOnes
    }
    return @($mainList.ToArray())
}

function Select-MainConversationInteractive {
    param(
        [object[]]$Candidates,
        [object[]]$AllCandidates = @(),
        [string]$FilteredWorkspace = "",
        [switch]$NoPrompt
    )
    if ($null -eq $Candidates -or $Candidates.Count -eq 0) { return $null }
    if ($Candidates.Count -eq 1 -or $NoPrompt) { return $Candidates[0] }

    $currentList = @($Candidates)
    $showingFiltered = (-not [string]::IsNullOrWhiteSpace($FilteredWorkspace)) -and ($AllCandidates.Count -gt $Candidates.Count)

    while ($true) {
        $maxShow = [Math]::Min($currentList.Count, 6)
        Write-Host ""
        if ($showingFiltered) {
            Write-Host "Multiple active sessions in $FilteredWorkspace ($maxShow). Choose one (Enter = [1], a = all paths, q = cancel):" -ForegroundColor Cyan
        } else {
            Write-Host "Multiple active main sessions detected ($maxShow). Choose one to fork (Enter = [1], q = cancel):" -ForegroundColor Cyan
        }
        Write-Host ""
        for ($i = 0; $i -lt $maxShow; $i++) {
            $c = $currentList[$i]
            $age = Format-RelativeAge -UtcTime $c.LastWriteUtc
            $shortId = $c.ConversationId.Substring(0, 8)
            Write-Host ("  [{0}] ({1}) {2}  [{3}]" -f ($i + 1), $age, $c.Title, $shortId) -ForegroundColor White
            if (-not [string]::IsNullOrWhiteSpace($c.PrimaryWorkspace)) {
                Write-Host ("      Path:   {0}" -f $c.PrimaryWorkspace) -ForegroundColor DarkCyan
            }
            if (-not [string]::IsNullOrWhiteSpace($c.LastSnippet)) {
                Write-Host ("      Latest: {0}" -f $c.LastSnippet) -ForegroundColor DarkGray
            }
        }
        Write-Host ""
        $promptLabel = if ($showingFiltered) { "Select [1-$maxShow], a=all, q=cancel (default 1)" } else { "Select [1-$maxShow] (default 1)" }
        $choice = Read-Host $promptLabel
        $choice = ([string]$choice).Trim()
        if ([string]::IsNullOrWhiteSpace($choice)) { return $currentList[0] }
        if ($choice -ieq "q") { exit 0 }
        if ($showingFiltered -and $choice -ieq "a") {
            $currentList = @($AllCandidates)
            $showingFiltered = $false
            continue
        }
        $num = 0
        if ([int]::TryParse($choice, [ref]$num) -and $num -ge 1 -and $num -le $maxShow) {
            return $currentList[$num - 1]
        }
        Write-Host "Invalid selection; defaulting to [1]." -ForegroundColor Yellow
        return $currentList[0]
    }
}

function Format-AskQuestionCall {
    param([object]$ToolCall)
    $argsObj = Get-ObjProp $ToolCall "args"
    if ($null -eq $argsObj) { return "" }
    $rawQ = Get-ObjProp $argsObj "questions"
    if ($null -eq $rawQ) { return "" }

    $qList = $rawQ
    if ($qList -is [string]) {
        try { $qList = $qList | ConvertFrom-Json } catch { }
        if ($qList -is [string]) {
            try { $qList = $qList | ConvertFrom-Json } catch { }
        }
    }

    $lines = New-Object System.Collections.Generic.List[string]
    if ($qList -is [string]) {
        if (-not [string]::IsNullOrWhiteSpace($qList)) {
            $lines.Add($qList.Trim())
        }
    } else {
        $idx = 0
        foreach ($q in @($qList)) {
            $idx++
            $qText = [string](Get-ObjProp $q "question")
            if ([string]::IsNullOrWhiteSpace($qText)) { continue }
            $multi = Get-ObjProp $q "is_multi_select"
            $suffix = if ($multi -eq $true) { " *(multi-select)*" } else { "" }
            $lines.Add("**Q$idx**: $qText$suffix")
            $opts = Get-ObjProp $q "options"
            if ($null -ne $opts) {
                foreach ($o in @($opts)) {
                    $lines.Add("- $([string]$o)")
                }
            }
        }
    }
    return ($lines -join "`n").Trim()
}

function Build-TranscriptHandoff {
    param(
        [string]$TranscriptFile,
        [string]$OrigConvId,
        [string]$WorkDirPath,
        [string]$ArtifactDir,
        [string]$UserQuestion
    )

    $maxChars = 55000
    $turns = New-Object System.Collections.Generic.List[string]
    $touchedFiles = New-Object System.Collections.Generic.HashSet[string]

    if (-not [string]::IsNullOrWhiteSpace($TranscriptFile) -and (Test-Path -LiteralPath $TranscriptFile)) {
        $rawLines = [System.IO.File]::ReadAllLines($TranscriptFile, [System.Text.Encoding]::UTF8)
        foreach ($line in $rawLines) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try {
                $entry = $line | ConvertFrom-Json
            } catch { continue }

            $type = [string](Get-ObjProp $entry "type")
            $stepIdx = Get-ObjProp $entry "step_index"
            $rawContent = Get-ObjProp $entry "content"
            if ($type -eq "USER_INPUT") {
                $text = [string]$rawContent
                if ($text -match '(?s)<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>') {
                    $text = $Matches[1].Trim()
                } else {
                    $text = ([regex]::Replace($text, '(?s)<ADDITIONAL_METADATA>.*?</ADDITIONAL_METADATA>', '')).Trim()
                }
                # Skip bare /qa command turns so the forked conversation stays clean
                if ($text -match '(?is)^/qa(\s|$)') { continue }
                if (-not [string]::IsNullOrWhiteSpace($text)) {
                    $turns.Add("### User (Step $stepIdx)`n$text")
                }
            } elseif ($type -eq "PLANNER_RESPONSE") {
                $text = ([string]$rawContent).Trim()
                if (-not [string]::IsNullOrWhiteSpace($text)) {
                    $turns.Add("### Assistant (Step $stepIdx)`n$text")
                }
                $toolCalls = Get-ObjProp $entry "tool_calls"
                if ($null -ne $toolCalls) {
                    foreach ($tc in @($toolCalls)) {
                        $tcName = [string](Get-ObjProp $tc "name")
                        if ($tcName -eq "ask_question") {
                            $qFormatted = Format-AskQuestionCall -ToolCall $tc
                            if (-not [string]::IsNullOrWhiteSpace($qFormatted)) {
                                $turns.Add("### Assistant Question (Step $stepIdx, ask_question)`n$qFormatted")
                            }
                        } elseif ($tcName -eq "write_file" -or $tcName -eq "edit_file") {
                            $tcArgs = Get-ObjProp $tc "args"
                            $rawPath = [string](Get-ObjProp $tcArgs "Path")
                            if (-not [string]::IsNullOrWhiteSpace($rawPath)) {
                                try {
                                    $decoded = $rawPath | ConvertFrom-Json
                                    if ($decoded -is [string]) { $rawPath = $decoded }
                                } catch { }
                                [void]$touchedFiles.Add($rawPath)
                            }
                        }
                    }
                }
            } elseif ($type -eq "GENERIC") {
                $c = [string]$rawContent
                if ($c -match '(?:write_file|edit_file)' -and $c -match '"Path"\s*:\s*"([^"]+)"') {
                    [void]$touchedFiles.Add(($Matches[1] -replace '\\\\', '\'))
                }
            }
        }
    }

    # Keep first turn + as many recent turns as fit within $maxChars
    $selected = New-Object System.Collections.Generic.List[string]
    if ($turns.Count -gt 0) {
        $budget = $maxChars
        $first = $turns[0]
        if ($turns.Count -eq 1) {
            if ($first.Length -gt $budget) { $first = $first.Substring(0, $budget) + "`n...[truncated]" }
            $selected.Add($first)
        } else {
            $firstCap = [Math]::Min($first.Length, 8000)
            $firstChunk = if ($first.Length -gt $firstCap) { $first.Substring(0, $firstCap) + "`n...[truncated]" } else { $first }
            $budget -= $firstChunk.Length

            $tail = New-Object System.Collections.Generic.List[string]
            $omitted = 0
            for ($i = $turns.Count - 1; $i -ge 1; $i--) {
                $item = $turns[$i]
                if ($item.Length -le $budget) {
                    $tail.Insert(0, $item)
                    $budget -= ($item.Length + 4)
                } else {
                    $omitted = $i
                    break
                }
            }

            $selected.Add($firstChunk)
            if ($omitted -gt 0) {
                $selected.Add("*(... $omitted earlier turns omitted for brevity; full history available in ``transcript.jsonl`` below ...)*")
            }
            foreach ($t in $tail) { $selected.Add($t) }
        }
    }

    $transcriptFull = if (-not [string]::IsNullOrWhiteSpace($TranscriptFile)) {
        Join-Path (Split-Path $TranscriptFile -Parent) "transcript_full.jsonl"
    } else { "" }

    $filesSection = ""
    if ($touchedFiles.Count -gt 0) {
        $fileLines = ($touchedFiles | Sort-Object | ForEach-Object { "- ``$_``" }) -join "`n"
        $filesSection = "`n## Files Touched in Main Conversation`n$fileLines`n"
    }

    $historyBody = if ($selected.Count -gt 0) {
        ($selected -join "`n`n")
    } else {
        "*(No prior messages found in transcript; inspect ``transcript.jsonl`` directly if needed.)*"
    }

    $openingInstruction = if (-not [string]::IsNullOrWhiteSpace($UserQuestion)) {
        @"
## Note on User's Focus
The user invoked `/qa` with this initial question in mind:
$UserQuestion
"@
    } else {
        @"
## Ready for Follow-Up Q&A
The user is now asking follow-up questions about the main conversation above. Answer directly and concisely based on this context (and read workspace files or ``transcript.jsonl`` only if extra detail is needed).
"@
    }

    $brainRoot = if (-not [string]::IsNullOrWhiteSpace($ArtifactDir)) { Split-Path $ArtifactDir -Parent } else { "" }

    return @"
# Independent Q&A Fork of Main Conversation (Injected Session Context)

## Role & Rules
You are an independent, lightweight **read-only Q&A companion** forked from an active main Antigravity conversation so the user can ask unlimited follow-up questions without affecting the main session.
- You ALREADY have the main conversation's history below - never ask the user "what conversation/file are you referring to?" when the answer is in the history or source files below.
- **Live Updates & New Subagents**: The history below is a snapshot taken when this Q&A session opened. Whenever the user asks about newer turns, latest progress, or newly spawned subagents not shown below, immediately read the tail of `Compact Transcript` (`transcript.jsonl`) to check the live main conversation; if it shows a subagent `conversationId` (e.g. from `invoke_subagent`), also read ``$brainRoot\<subagent-id>\.system_generated\logs\transcript.jsonl`` to inspect that subagent's live progress.
- Stay **read-only** by default: you may read workspace files, artifacts, and the source transcripts below if needed, but do **not** edit files or run mutating commands unless the user explicitly asks.
- Answer concisely in the same language the user used in the conversation below.

## Source Conversation Reference
- **Original Conversation ID**: ``$OrigConvId``
- **Workspace Directory**: ``$WorkDirPath``
- **Artifacts Directory**: ``$ArtifactDir``
- **Compact Transcript**: ``$TranscriptFile``
- **Full Transcript**: ``$transcriptFull``
$filesSection
## Original Conversation History
$historyBody

---
$openingInstruction
"@
}

# ==============================================================================
# Entry Point: Hook Mode vs Inline Hotkey Mode vs Direct CLI Mode
# ==============================================================================
$isHookMode = -not [string]::IsNullOrWhiteSpace($HookPayloadFile)
$origConvId = [string]$env:ANTIGRAVITY_CONVERSATION_ID
$appDataDir = if ($env:ANTIGRAVITY_APP_DATA_DIR) { $env:ANTIGRAVITY_APP_DATA_DIR } else { Join-Path $env:USERPROFILE ".gemini\antigravity-cli" }
$artifactDir = ""

if ($isHookMode) {
    if (-not (Test-Path -LiteralPath $HookPayloadFile)) {
        Write-HookPassThrough
    }
    try {
        $payloadText = [System.IO.File]::ReadAllText($HookPayloadFile, [System.Text.Encoding]::UTF8)
        $payload = $payloadText | ConvertFrom-Json
    } catch {
        Write-HookPassThrough
    } finally {
        Remove-Item -LiteralPath $HookPayloadFile -Force -ErrorAction SilentlyContinue
    }

    # Only fire on the very first invocation of a turn (invocationNum == 0)
    $invNum = Get-ObjProp $payload "invocationNum"
    if ($null -ne $invNum -and [int]$invNum -gt 0) {
        Write-HookPassThrough
    }

    $lastInput = [string](Get-ObjProp $payload "lastUserInput")
    $qaArgs = Parse-QaCommandArgs -RawInput $lastInput
    if ($null -eq $qaArgs) {
        Write-HookPassThrough
    }

    # Handle optional Windows Terminal hotkey install/uninstall zero-AI
    if ($qaArgs.InstallHotkey -or $qaArgs.UninstallHotkey) {
        $installer = Join-Path $scriptDir "install-hotkey.ps1"
        if (-not (Test-Path -LiteralPath $installer)) {
            Write-HookTerminateMessage -Message "Hotkey installer script not found: $installer"
        }
        $instArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $installer)
        if ($qaArgs.UninstallHotkey) {
            $instArgs += "-Uninstall"
        } elseif (-not [string]::IsNullOrWhiteSpace($qaArgs.Hotkey)) {
            $instArgs += @("-Key", $qaArgs.Hotkey)
        }
        $instOut = (& powershell.exe @instArgs 2>&1) -join "`n"
        Write-HookTerminateMessage -Message $instOut.Trim()
    }

    if (-not [string]::IsNullOrWhiteSpace([string](Get-ObjProp $payload "conversationId"))) {
        $origConvId = [string](Get-ObjProp $payload "conversationId")
    }
    if (-not [string]::IsNullOrWhiteSpace([string](Get-ObjProp $payload "transcriptPath"))) {
        $TranscriptPath = [string](Get-ObjProp $payload "transcriptPath")
    }
    if (-not [string]::IsNullOrWhiteSpace([string](Get-ObjProp $payload "artifactDirectoryPath"))) {
        $artifactDir = [string](Get-ObjProp $payload "artifactDirectoryPath")
    }
    if (-not [string]::IsNullOrWhiteSpace([string](Get-ObjProp $payload "cwd"))) {
        $WorkDir = [string](Get-ObjProp $payload "cwd")
    }

    # Turn deduplication: never launch twice for the same (conversationId, initialNumSteps)
    $initSteps = [string](Get-ObjProp $payload "initialNumSteps")
    $turnKey = "${origConvId}::${initSteps}"
    $dedupeDir = if (-not [string]::IsNullOrWhiteSpace($artifactDir)) { Join-Path $artifactDir "scratch" } else { Join-Path $env:TEMP "agy-qa-fork" }
    if (-not (Test-Path -LiteralPath $dedupeDir)) { New-Item -ItemType Directory -Path $dedupeDir -Force | Out-Null }
    $dedupeFile = Join-Path $dedupeDir "qa-last-turn.txt"
    if (Test-Path -LiteralPath $dedupeFile) {
        $prevKey = ([System.IO.File]::ReadAllText($dedupeFile, [System.Text.Encoding]::UTF8)).Trim()
        if ($prevKey -eq $turnKey) {
            Write-HookPassThrough
        }
    }
    [System.IO.File]::WriteAllText($dedupeFile, $turnKey, (New-Object System.Text.UTF8Encoding($false)))

    if ($qaArgs.NewWindow) { $NewWindow = $true }
    if ($qaArgs.NoRemoteControl) { $NoRemoteControl = $true }
    if ($qaArgs.Keep) { $Keep = $true }
    if (-not [string]::IsNullOrWhiteSpace($qaArgs.Model)) { $Model = $qaArgs.Model }
    if (-not [string]::IsNullOrWhiteSpace($qaArgs.Question)) { $InitialQuestion = $qaArgs.Question }
}

$agyExe = Resolve-AgyExecutable
$discoveredCandidates = @()
$filteredCandidates = @()
$detectedWorkspaceFilter = ""
$explicitWorkDirProvided = -not [string]::IsNullOrWhiteSpace($WorkDir)
if ($InlineFromLatest -and [string]::IsNullOrWhiteSpace($TranscriptPath)) {
    $discoveredCandidates = @(Find-MainConversationCandidates -AppDataRoot $appDataDir -AgyPath $agyExe)
    $filteredCandidates = $discoveredCandidates

    if ($discoveredCandidates.Count -gt 1) {
        $targetFilterDir = ""
        if ($explicitWorkDirProvided) {
            $targetFilterDir = $WorkDir
        } else {
            $cwdNow = (Get-Location).Path
            $homeNorm = Normalize-WorkspacePath -PathStr $env:USERPROFILE
            $cwdNorm = Normalize-WorkspacePath -PathStr $cwdNow
            $inWt = $FromWtHotkey -or (-not [string]::IsNullOrWhiteSpace($env:WT_SESSION))

            if ($inWt) {
                # Windows Terminal splitPane with custom commandline always starts in the default
                # profile directory (%USERPROFILE%), so inspect the left sibling TermControl via UIA first.
                $wtLeftWs = Resolve-WtLeftPaneWorkspace -Candidates $discoveredCandidates
                if (-not [string]::IsNullOrWhiteSpace($wtLeftWs)) {
                    $targetFilterDir = $wtLeftWs
                } elseif ((-not $FromWtHotkey) -and $cwdNorm -and $cwdNorm -ne $homeNorm) {
                    $targetFilterDir = $cwdNow
                }
            } else {
                $targetFilterDir = $cwdNow
            }
        }

        if (-not [string]::IsNullOrWhiteSpace($targetFilterDir)) {
            $wsMatches = @(Filter-CandidatesByWorkspace -Candidates $discoveredCandidates -TargetDir $targetFilterDir)
            if ($wsMatches.Count -gt 0) {
                $filteredCandidates = $wsMatches
                $detectedWorkspaceFilter = if ($wsMatches[0].PrimaryWorkspace) { $wsMatches[0].PrimaryWorkspace } else { $targetFilterDir }
            }
        }
    }

    $selectedMain = Select-MainConversationInteractive `
        -Candidates $filteredCandidates `
        -AllCandidates $discoveredCandidates `
        -FilteredWorkspace $detectedWorkspaceFilter `
        -NoPrompt:$DryRun
    if ($selectedMain) {
        $origConvId = $selectedMain.ConversationId
        $artifactDir = $selectedMain.ArtifactDir
        $TranscriptPath = $selectedMain.TranscriptPath
        if ((-not $explicitWorkDirProvided) -and (-not [string]::IsNullOrWhiteSpace($selectedMain.PrimaryWorkspace)) -and (Test-Path -LiteralPath $selectedMain.PrimaryWorkspace)) {
            $WorkDir = $selectedMain.PrimaryWorkspace
        }
        if ([string]::IsNullOrWhiteSpace($Title) -and -not [string]::IsNullOrWhiteSpace($selectedMain.Title)) {
            $Title = "QA: $($selectedMain.Title)"
        }
    }
}

if ([string]::IsNullOrWhiteSpace($WorkDir) -or -not (Test-Path -LiteralPath $WorkDir)) {
    $WorkDir = (Get-Location).Path
}
if ([string]::IsNullOrWhiteSpace($artifactDir) -and -not [string]::IsNullOrWhiteSpace($origConvId)) {
    $artifactDir = Join-Path (Join-Path $appDataDir "brain") $origConvId
}
if ([string]::IsNullOrWhiteSpace($TranscriptPath) -and -not [string]::IsNullOrWhiteSpace($artifactDir)) {
    $TranscriptPath = Join-Path $artifactDir ".system_generated\logs\transcript.jsonl"
}

$scratchDir = if (-not [string]::IsNullOrWhiteSpace($artifactDir)) {
    Join-Path $artifactDir "scratch"
} else {
    Join-Path $env:TEMP "agy-qa-fork"
}
if (-not (Test-Path -LiteralPath $scratchDir)) {
    New-Item -ItemType Directory -Path $scratchDir -Force | Out-Null
}

$resolvedModel = Resolve-CheapestModel -RequestedModel $Model
$remoteControlEnabled = -not $NoRemoteControl
$autoClean = -not $Keep

if ([string]::IsNullOrWhiteSpace($Title)) {
    $Title = "QA Fork"
}

# Build handoff content (explicit -HandoffFile or zero-AI direct transcript extraction)
if (-not [string]::IsNullOrWhiteSpace($HandoffFile) -and (Test-Path -LiteralPath $HandoffFile)) {
    $fullPrompt = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $HandoffFile).Path, [System.Text.Encoding]::UTF8)
} else {
    $fullPrompt = Build-TranscriptHandoff `
        -TranscriptFile $TranscriptPath `
        -OrigConvId $origConvId `
        -WorkDirPath $WorkDir `
        -ArtifactDir $artifactDir `
        -UserQuestion $InitialQuestion
}

$stamp = (Get-Date).ToString("yyyyMMdd_HHmmss_fff")
$contextFilePath = Join-Path $scratchDir "qa-context-$stamp.md"
[System.IO.File]::WriteAllText($contextFilePath, $fullPrompt, (New-Object System.Text.UTF8Encoding($false)))

# ==============================================================================
# Inline Hotkey Mode: run agy directly in the newly split pane (zero trace)
# ==============================================================================
if ($InlineFromLatest) {
    if ($DryRun) {
        Remove-Item -LiteralPath $contextFilePath -Force -ErrorAction SilentlyContinue
        [ordered]@{
            dryRun                 = $true
            mode                   = "inline-from-latest"
            originalConversationId = $origConvId
            transcriptPath         = $TranscriptPath
            model                  = $resolvedModel
            remoteControl          = $remoteControlEnabled
            autoCleanOnExit        = $autoClean
            workDir                = $WorkDir
            workspaceFilter        = $detectedWorkspaceFilter
            promptChars            = $fullPrompt.Length
            filteredCandidates     = @($filteredCandidates | ForEach-Object {
                [ordered]@{
                    id        = $_.ConversationId
                    status    = $_.Status
                    title     = $_.Title
                    workspace = $_.PrimaryWorkspace
                    age       = (Format-RelativeAge -UtcTime $_.LastWriteUtc)
                    snippet   = $_.LastSnippet
                }
            })
            activeMainCandidates   = @($discoveredCandidates | ForEach-Object {
                [ordered]@{
                    id        = $_.ConversationId
                    status    = $_.Status
                    title     = $_.Title
                    workspace = $_.PrimaryWorkspace
                    age       = (Format-RelativeAge -UtcTime $_.LastWriteUtc)
                    snippet   = $_.LastSnippet
                }
            })
        } | ConvertTo-Json -Depth 5
        exit 0
    }

    Set-Location -LiteralPath $WorkDir
    $env:AGY_QA_CONTEXT_FILE = $contextFilePath
    $agyExit = 0
    try {
        $agyArgs = if ($remoteControlEnabled) { @('--model', $resolvedModel, '--remote-control') } else { @('--model', $resolvedModel) }
        & $agyExe @agyArgs
        $agyExit = $LASTEXITCODE
    } finally {
        Remove-Item Env:AGY_QA_CONTEXT_FILE -ErrorAction SilentlyContinue
        if ($autoClean -and (Test-Path -LiteralPath "$contextFilePath.convid")) {
            try {
                $qaConvId = ([System.IO.File]::ReadAllText("$contextFilePath.convid", [System.Text.Encoding]::UTF8)).Trim()
                if (-not [string]::IsNullOrWhiteSpace($qaConvId)) {
                    Start-Sleep -Milliseconds 600
                    & $agyExe conversations clean --yes $qaConvId *> $null
                    if ($LASTEXITCODE -ne 0) {
                        Start-Sleep -Seconds 1
                        & $agyExe conversations clean --yes $qaConvId *> $null
                    }
                }
            } catch { }
        }
        Remove-Item -LiteralPath $contextFilePath, "$contextFilePath.loaded", "$contextFilePath.convid" -Force -ErrorAction SilentlyContinue
    }
    if ($agyExit -ne 0) {
        Write-Host "`n[agy exited with code $agyExit]" -ForegroundColor Yellow
        Read-Host "Press Enter to close this pane"
    }
    exit $agyExit
}

# ==============================================================================
# Spawn Mode: detect host shell (cmd / powershell / pwsh) & terminal (WT / classic)
# ==============================================================================
$envInfo = Get-HostShellAndTerminal -OverrideShell $ForceShell

$terminalMode = if ($envInfo.InWindowsTerminal -and $envInfo.WtExe -and (-not $NewWindow)) {
    "wt-split-pane"
} elseif ($NewWindow -and $envInfo.WtExe) {
    "wt-new-window"
} else {
    "standalone-window"
}

function Write-LauncherScript {
    param(
        [string]$ShellType,
        [string]$PromptFile,
        [string]$ModelSlug,
        [bool]$EnableRemote,
        [bool]$AutoCleanOnExit,
        [string]$WorkingDir,
        [string]$AgyPath,
        [string]$OutDir,
        [string]$FileStamp
    )

    if ($ShellType -eq "cmd") {
        $launcherPath = Join-Path $OutDir "launch-qa-$FileStamp.cmd"
        $bWorkDir = Escape-BatchLiteral $WorkingDir
        $bPrompt = Escape-BatchLiteral $PromptFile
        $bAgy = Escape-BatchLiteral $AgyPath
        $bModel = Escape-BatchLiteral $ModelSlug
        $remoteArg = if ($EnableRemote) { " --remote-control" } else { "" }

        # Use goto labels (not parenthesized if blocks) so paths containing ')' never break CMD parsing
        $cleanLines = if ($AutoCleanOnExit) {
@"
set "QA_CONV_ID="
if not exist "$bPrompt.convid" goto :cleanup_files
for /f "usebackq delims=" %%I in ("$bPrompt.convid") do set "QA_CONV_ID=%%I"
if not defined QA_CONV_ID goto :cleanup_files
ping -n 2 127.0.0.1 >nul
"$bAgy" conversations clean --yes %QA_CONV_ID% >nul 2>&1
if not errorlevel 1 goto :cleanup_files
ping -n 2 127.0.0.1 >nul
"$bAgy" conversations clean --yes %QA_CONV_ID% >nul 2>&1
:cleanup_files
del /q "$bPrompt" "$bPrompt.loaded" "$bPrompt.convid" >nul 2>&1
"@
        } else {
@"
del /q "$bPrompt" "$bPrompt.loaded" "$bPrompt.convid" >nul 2>&1
"@
        }

        $cmdBody = @"
@echo off
setlocal
chcp 65001 >nul
cd /d "$bWorkDir"
set "AGY_QA_CONTEXT_FILE=$bPrompt"
"$bAgy" --model $bModel$remoteArg
set "AGY_EXIT=%ERRORLEVEL%"
set "AGY_QA_CONTEXT_FILE="
$cleanLines
if "%AGY_EXIT%"=="0" goto :finish_ok
echo.
echo [agy exited with code %AGY_EXIT%]
pause
:finish_ok
(goto) 2>nul & del /q "%~f0"
"@
        [System.IO.File]::WriteAllText($launcherPath, $cmdBody, (New-Object System.Text.UTF8Encoding($false)))
        return $launcherPath
    } else {
        $launcherPath = Join-Path $OutDir "launch-qa-$FileStamp.ps1"
        $escapedWorkDir = $WorkingDir.Replace("'", "''")
        $escapedAgy = $AgyPath.Replace("'", "''")
        $escapedModel = $ModelSlug.Replace("'", "''")
        $escapedPromptFile = $PromptFile.Replace("'", "''")
        $escapedLauncher = $launcherPath.Replace("'", "''")
        $autoCleanLit = if ($AutoCleanOnExit) { '$true' } else { '$false' }

        $argsExpr = if ($EnableRemote) {
            "@('--model', '$escapedModel', '--remote-control')"
        } else {
            "@('--model', '$escapedModel')"
        }
        $psBody = @"
try {
    `$u = New-Object System.Text.UTF8Encoding(`$false)
    `$OutputEncoding = `$u
    [Console]::OutputEncoding = `$u
} catch {}
Set-Location -LiteralPath '$escapedWorkDir'
`$ctxFile = '$escapedPromptFile'
`$env:AGY_QA_CONTEXT_FILE = `$ctxFile
`$agyExit = 0
try {
    `$agyArgs = $argsExpr
    & '$escapedAgy' @agyArgs
    `$agyExit = `$LASTEXITCODE
} finally {
    Remove-Item Env:AGY_QA_CONTEXT_FILE -ErrorAction SilentlyContinue
    if ($autoCleanLit -and (Test-Path -LiteralPath "`$ctxFile.convid")) {
        try {
            `$qaConvId = ([System.IO.File]::ReadAllText("`$ctxFile.convid", [System.Text.Encoding]::UTF8)).Trim()
            if (-not [string]::IsNullOrWhiteSpace(`$qaConvId)) {
                Start-Sleep -Milliseconds 600
                & '$escapedAgy' conversations clean --yes `$qaConvId *> `$null
                if (`$LASTEXITCODE -ne 0) {
                    Start-Sleep -Seconds 1
                    & '$escapedAgy' conversations clean --yes `$qaConvId *> `$null
                }
            }
        } catch {}
    }
    Remove-Item -LiteralPath `$ctxFile, "`$ctxFile.loaded", "`$ctxFile.convid", '$escapedLauncher' -Force -ErrorAction SilentlyContinue
}
if (`$agyExit -ne 0) {
    Write-Host "`n[agy exited with code `$agyExit]" -ForegroundColor Yellow
    Read-Host "Press Enter to close this pane"
}
"@
        [System.IO.File]::WriteAllText($launcherPath, $psBody, (New-Object System.Text.UTF8Encoding($false)))
        return $launcherPath
    }
}

function Build-LaunchSpec {
    param(
        [string]$LauncherPath,
        [string]$PaneTitle,
        [string]$Mode
    )

    $safeTitle = ($PaneTitle -replace '[;"\r\n]', ' ').Trim()
    if ($safeTitle.Length -gt 50) {
        $safeTitle = $safeTitle.Substring(0, 50)
    }

    if ($Mode -eq "wt-split-pane" -or $Mode -eq "wt-new-window") {
        $wtArgs = New-Object System.Collections.Generic.List[string]
        if ($Mode -eq "wt-split-pane") {
            $wtArgs.Add("-w")
            $wtArgs.Add("0")
            $wtArgs.Add("split-pane")
            $wtArgs.Add("-V")
        } else {
            $wtArgs.Add("-w")
            $wtArgs.Add("new")
            $wtArgs.Add("new-tab")
        }
        $wtArgs.Add("-d")
        $wtArgs.Add($WorkDir)
        $wtArgs.Add("--title")
        $wtArgs.Add($safeTitle)

        if ($envInfo.ShellType -eq "cmd") {
            # Use 'call' so cmd.exe /C never strips quotes around paths containing spaces
            $wtArgs.Add("cmd.exe")
            $wtArgs.Add("/C")
            $wtArgs.Add("call")
            $wtArgs.Add($LauncherPath)
        } else {
            $wtArgs.Add($envInfo.ShellExe)
            $wtArgs.Add("-NoProfile")
            $wtArgs.Add("-ExecutionPolicy")
            $wtArgs.Add("Bypass")
            $wtArgs.Add("-File")
            $wtArgs.Add($LauncherPath)
        }

        return [PSCustomObject]@{
            FilePath  = $envInfo.WtExe
            ArgString = (Join-WinArgs $wtArgs.ToArray())
            WorkDir   = ""
        }
    } else {
        if ($envInfo.ShellType -eq "cmd") {
            return [PSCustomObject]@{
                FilePath  = "cmd.exe"
                ArgString = "/C call " + (Quote-WinArg $LauncherPath)
                WorkDir   = $WorkDir
            }
        } else {
            $psArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $LauncherPath)
            return [PSCustomObject]@{
                FilePath  = $envInfo.ShellExe
                ArgString = (Join-WinArgs $psArgs)
                WorkDir   = $WorkDir
            }
        }
    }
}

if ($DryRun) {
    $previewLauncher = Write-LauncherScript `
        -ShellType $envInfo.ShellType `
        -PromptFile $contextFilePath `
        -ModelSlug $resolvedModel `
        -EnableRemote $remoteControlEnabled `
        -AutoCleanOnExit $autoClean `
        -WorkingDir $WorkDir `
        -AgyPath $agyExe `
        -OutDir $scratchDir `
        -FileStamp "dryrun"
    $preview = Build-LaunchSpec -LauncherPath $previewLauncher -PaneTitle $Title -Mode $terminalMode
    $launcherPreview = [System.IO.File]::ReadAllText($previewLauncher, [System.Text.Encoding]::UTF8)
    Remove-Item -LiteralPath $previewLauncher -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $contextFilePath -Force -ErrorAction SilentlyContinue

    $result = [ordered]@{
        dryRun                 = $true
        originalConversationId = $origConvId
        title                  = $Title
        model                  = $resolvedModel
        detectedShell          = $envInfo.ShellType
        shellExe               = $envInfo.ShellExe
        inWindowsTerminal      = $envInfo.InWindowsTerminal
        terminalMode           = $terminalMode
        remoteControl          = $remoteControlEnabled
        autoCleanOnExit        = $autoClean
        workDir                = $WorkDir
        transcriptPath         = $TranscriptPath
        promptChars            = $fullPrompt.Length
        ancestorChain          = $envInfo.AncestorChain
        launchFilePath         = $preview.FilePath
        launchArgString        = $preview.ArgString
        launcherLines          = ($launcherPreview -split "`r?`n").Count
    }
    $result | ConvertTo-Json -Depth 5
    exit 0
}

$launcherFile = Write-LauncherScript `
    -ShellType $envInfo.ShellType `
    -PromptFile $contextFilePath `
    -ModelSlug $resolvedModel `
    -EnableRemote $remoteControlEnabled `
    -AutoCleanOnExit $autoClean `
    -WorkingDir $WorkDir `
    -AgyPath $agyExe `
    -OutDir $scratchDir `
    -FileStamp $stamp

$launch = Build-LaunchSpec -LauncherPath $launcherFile -PaneTitle $Title -Mode $terminalMode
$actualMode = $terminalMode

if ($terminalMode -eq "wt-split-pane" -or $terminalMode -eq "wt-new-window") {
    $proc = Start-Process -FilePath $launch.FilePath -ArgumentList $launch.ArgString -PassThru -Wait
    if ($proc.ExitCode -ne 0) {
        $actualMode = "standalone-window"
        $fallbackLaunch = Build-LaunchSpec -LauncherPath $launcherFile -PaneTitle $Title -Mode "standalone-window"
        Start-Process -FilePath $fallbackLaunch.FilePath -WorkingDirectory $fallbackLaunch.WorkDir -ArgumentList $fallbackLaunch.ArgString | Out-Null
    }
} else {
    Start-Process -FilePath $launch.FilePath -WorkingDirectory $launch.WorkDir -ArgumentList $launch.ArgString | Out-Null
}

if ($isHookMode) {
    $modeLabel = switch ($actualMode) {
        "wt-split-pane"     { "Windows Terminal right split pane" }
        "wt-new-window"     { "Windows Terminal new window" }
        default             { "standalone window" }
    }
    $rcInfo = if ($remoteControlEnabled) { "Remote Control ON (open the URL in the side pane on your phone)" } else { "Remote Control OFF" }
    $cleanInfo = if ($autoClean) { "type /exit in the side pane to auto-delete the temp session and close" } else { "--keep enabled (session retained on exit)" }
    $msg = "Opened side Q&A companion with zero main-model tokens (model: $resolvedModel | shell: $($envInfo.ShellType) / $modeLabel | $rcInfo | $cleanInfo). Main session untouched."
    Write-HookTerminateMessage -Message $msg
}

$output = [ordered]@{
    dryRun                 = $false
    originalConversationId = $origConvId
    title                  = $Title
    model                  = $resolvedModel
    detectedShell          = $envInfo.ShellType
    shellExe               = $envInfo.ShellExe
    inWindowsTerminal      = $envInfo.InWindowsTerminal
    terminalMode           = $actualMode
    remoteControl          = $remoteControlEnabled
    workDir                = $WorkDir
    launcherFile           = $launcherFile
    contextFile            = $contextFilePath
}
$output | ConvertTo-Json -Depth 5
