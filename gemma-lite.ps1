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
foreach ($script:GemmaLibModule in $script:GemmaLibModules) {
    $script:GemmaLibPath = Join-Path (Join-Path $script:GemmaRoot 'lib') $script:GemmaLibModule
    if (-not (Test-Path -LiteralPath $script:GemmaLibPath)) {
        throw "gemma-lite: missing module $($script:GemmaLibPath). Run gemma-lite.ps1 from its own folder so lib\ sits next to it."
    }
    . $script:GemmaLibPath
}
$script:GemmaLibLoadMs = [int]$script:GemmaBootWatch.Elapsed.TotalMilliseconds


# -SelfTest: everything is loaded, run the behavioural checks instead of the loop.
if ($script:SelfTestRequested) {
    exit (Invoke-GemmaSelfTest)
}
