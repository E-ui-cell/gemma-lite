#Requires -Version 5.1
<#
    One command that runs every check this repository has, on your machine.

    There is no CI here on purpose: GitHub Actions costs an account, and an account can be
    restricted without appeal. A gate you can run in a console cannot be taken away, and for a
    single-platform, single-file program it is also faster than waiting for a queue.

        powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Invoke-GemmaVerify.ps1

    Exit code 0 = everything passed, 1 = something failed. Add -WithDryRun to also build a
    request (needs a configured provider key; nothing is sent).
#>
param(
    [switch]$WithDryRun
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$entry = Join-Path $root 'gemma-lite.ps1'
$contract = Join-Path $PSScriptRoot 'Invoke-GemmaContractTests.ps1'
$hostExe = $null
try { $hostExe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName } catch { $hostExe = 'powershell.exe' }

$buildTag = 'unknown'
try {
    $tagText = [IO.File]::ReadAllText((Join-Path $root 'lib\01-bootstrap.ps1'))
    $tagMatch = [regex]::Match($tagText, "\`$script:GemmaBuildTag = '([^']+)'")
    if ($tagMatch.Success) { $buildTag = $tagMatch.Groups[1].Value }
} catch { }

$results = New-Object System.Collections.Generic.List[object]
function Invoke-Step {
    param([string]$Name, [string[]]$Arguments)
    Write-Host ''
    Write-Host ('=== ' + $Name + ' ===') -ForegroundColor Cyan
    $exit = 1
    try {
        & $hostExe @Arguments
        $exit = [int]$LASTEXITCODE
    } catch {
        Write-Host ('[verify] ' + $_.Exception.Message) -ForegroundColor Red
        $exit = 1
    }
    $status = if ($exit -eq 0) { 'PASS' } else { 'FAIL' }
    $colour = if ($exit -eq 0) { 'Green' } else { 'Red' }
    Write-Host ('[verify] ' + $Name + ': ' + $status) -ForegroundColor $colour
    [void]$results.Add([pscustomobject]@{ Name = $Name; Exit = $exit })
}

Invoke-Step -Name 'contract tests' -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $contract)
Invoke-Step -Name 'self test' -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $entry, '-SelfTest')
if ($WithDryRun) {
    Invoke-Step -Name 'dry run' -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $entry, '-p', 'hi', '-DryRun')
}

$failed = @($results | Where-Object { $_.Exit -ne 0 })
Write-Host ''
Write-Host ('gemma-lite verify  build ' + $buildTag) -ForegroundColor DarkGray
foreach ($r in $results) {
    $label = if ($r.Exit -eq 0) { 'PASS' } else { 'FAIL' }
    $colour = if ($r.Exit -eq 0) { 'Green' } else { 'Red' }
    Write-Host ('  {0,-4} {1}' -f $label, $r.Name) -ForegroundColor $colour
}

if ($failed.Count -eq 0) {
    Write-Host ''
    Write-Host ('OK  ' + $results.Count + ' suite(s) passed') -ForegroundColor Green
    exit 0
}
Write-Host ''
Write-Host ('FAILED  ' + $failed.Count + ' of ' + $results.Count + ' suite(s)') -ForegroundColor Red
exit 1
