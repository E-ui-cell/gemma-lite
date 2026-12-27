[CmdletBinding()]
param(
    [Alias('p')][string]$Prompt,
    [Alias('e')][string]$ExplainCommand,
    # Scriptable one-shot mode: no banner, no colour, one JSON document on stdout
    # and a real exit code (FEAT-J3).
    [switch]$Json,
    [switch]$Resume,
    # Load every module, then run the built-in behavioural self test and exit.
    [switch]$SelfTest,
    # Per-run overrides for scripted use: -Provider antigravity -Model gemini-3-flash
    # (or -Model provider:model). They beat the configured defaults, nothing else.
    [string]$Model,
    [string]$Provider,
    # Build the request, print what it would send, and exit without calling the API.
    [switch]$DryRun,
    # Load everything, report how long that took, and exit before the prompt. Exists so the
    # same number can be sampled several times: a single reading on a loaded machine means
    # nothing, and start-up is a product feature here.
    [switch]$BootOnly,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$RemainingArgs
)

# ==============================================================================
# MODULE LOADER (ENG-J2)
# Implementation lives in lib\, one topic per file. Files are dot-sourced into
# this script's scope, in order, so functions and $script: variables are shared
# exactly as before the split. Keep this script to bootstrapping only.
# ==============================================================================
$script:SelfTestRequested = [bool]$SelfTest
$script:BootOnlyRequested = [bool]$BootOnly
$script:CliModel = [string]$Model
$script:CliProvider = [string]$Provider
$script:DryRunRequested = [bool]$DryRun
# Start-up is a product feature on the target platform: a Win7 box with a spinning disk and
# PowerShell 5.1 pays for every file it parses. Measure it from the first line, so the cost of
# anything added later is visible instead of inferred.
#
# The host itself is part of what the user waits for and is NOT ours: powershell.exe has to
# start, load .NET and compile this file before line one runs. Report it separately so the
# script's own share can be judged on its own, and so "start feels slow" has an address.
$script:GemmaBootHostMs = -1
try {
    $script:GemmaBootHostMs = [int](([DateTime]::Now - [Diagnostics.Process]::GetCurrentProcess().StartTime).TotalMilliseconds)
} catch { $script:GemmaBootHostMs = -1 }
$script:GemmaBootWatch = [Diagnostics.Stopwatch]::StartNew()
$script:GemmaRoot = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace([string]$script:GemmaRoot)) { $script:GemmaRoot = (Get-Location).ProviderPath }
$script:GemmaLibModules = @(
    '01-bootstrap.ps1',
    '05-models.ps1',
    '10-transport.ps1',
    '15-policy.ps1',
    '20-tools.ps1',
    '25-exec.ps1',
    '30-native.ps1',
    '35-context.ps1',
    '40-ui.ps1',
    '45-editing.ps1',
    '50-selftest.ps1',
    '90-main.ps1'
)
# Per-module cost, so "start is slow" can name a file instead of inviting a guess. The
# previous report read its module figure from a line BELOW this loop - which never runs, because
# 90-main ends in the interactive loop and the loader never returns. It printed 0 ms for years
# of runs. A number that cannot change is worse than no number: it reads as "parsing is free".
$script:GemmaModuleMs = New-Object System.Collections.Specialized.OrderedDictionary
$script:GemmaModuleKb = New-Object System.Collections.Specialized.OrderedDictionary
$script:GemmaLibLoadMs = 0
foreach ($script:GemmaLibModule in $script:GemmaLibModules) {
    # The self test is a development file: 27 KB of checks that a normal run never executes, so a
    # normal run should not pay to parse it. -SelfTest still loads it, in its usual place.
    if ($script:GemmaLibModule -eq '50-selftest.ps1' -and -not $script:SelfTestRequested) { continue }
    $script:GemmaLibPath = Join-Path (Join-Path $script:GemmaRoot 'lib') $script:GemmaLibModule
    # [IO.File]::Exists instead of Test-Path: the provider layer costs more than the answer.
    if (-not [IO.File]::Exists($script:GemmaLibPath)) {
        throw "gemma-lite: missing module $($script:GemmaLibPath). Run gemma-lite.ps1 from its own folder so lib\ sits next to it."
    }
    $script:GemmaModuleKb[$script:GemmaLibModule] = [int](([Math]::Round((New-Object IO.FileInfo($script:GemmaLibPath)).Length / 1KB)))
    $script:GemmaModuleStartMs = $script:GemmaBootWatch.Elapsed.TotalMilliseconds
    . $script:GemmaLibPath
    $script:GemmaModuleMs[$script:GemmaLibModule] = [int]($script:GemmaBootWatch.Elapsed.TotalMilliseconds - $script:GemmaModuleStartMs)
    # Kept current INSIDE the loop: this is the value the boot report reads, and it must exist
    # before 90-main runs rather than after the loop that 90-main never leaves.
    $script:GemmaLibLoadMs = [int]$script:GemmaBootWatch.Elapsed.TotalMilliseconds
}


# -SelfTest: everything is loaded, run the behavioural checks instead of the loop.
if ($script:SelfTestRequested) {
    exit (Invoke-GemmaSelfTest)
}
