#Requires -Version 5.1
<#
    Contract tests for gemma-lite.ps1 (ENG-J1).

    No Pester, no network, no API key: every check reads the script as text and
    asserts a structural invariant. That covers exactly the class of bug that has
    actually bitten this file - a tool declared in one place and handled in
    another, a command in the table with no handler, a 5.1-incompatible
    construct, an unbalanced brace, a knob that is defined and never read.

    Run it on Windows PowerShell 5.1:
        powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Invoke-GemmaContractTests.ps1

    Exit code 0 = all checks passed, 1 = at least one failure.
#>
param(
    [string]$Path = (Join-Path (Split-Path -Parent $PSScriptRoot) 'gemma-lite.ps1')
)

# Counters live in one object: a nested property cannot be clobbered by a
# same-named script variable the way $script:Checks was ($checks = array).
$script:Stats = [pscustomobject]@{ Checks = 0; Failures = 0 }

function Check {
    param([string]$Name, [bool]$Ok, [string]$Detail = '')
    $script:Stats.Checks++
    if ($Ok) {
        Write-Host ("  PASS  " + $Name) -ForegroundColor Green
    } else {
        $script:Stats.Failures++
        Write-Host ("  FAIL  " + $Name) -ForegroundColor Red
        if ($Detail) { Write-Host ("        " + $Detail) -ForegroundColor DarkRed }
    }
}

if (-not (Test-Path -LiteralPath $Path)) {
    Write-Host ("Cannot find " + $Path) -ForegroundColor Red
    exit 1
}
# ENG-J2: the implementation lives in lib\, so the checks run over the entry
# script plus every module, concatenated. Each file is also parsed on its own.
$entryText = [IO.File]::ReadAllText($Path)
$rootDir = Split-Path -Parent (Resolve-Path -LiteralPath $Path).Path
$libDir = Join-Path $rootDir 'lib'
$libFiles = @()
if (Test-Path -LiteralPath $libDir) {
    $libFiles = @(Get-ChildItem -LiteralPath $libDir -Filter '*.ps1' -File | Sort-Object Name)
}
$text = $entryText
foreach ($lf in $libFiles) { $text = $text + "`n" + [IO.File]::ReadAllText($lf.FullName) }
$lines = $text -split "`r?`n"

Write-Host ""
Write-Host ("gemma-lite contract tests  -  " + $Path) -ForegroundColor Cyan
$buildTag = 'unknown'
$tagMatch = [regex]::Match($text, "\$script:GemmaBuildTag = '([^']+)'")
if ($tagMatch.Success) { $buildTag = $tagMatch.Groups[1].Value }
Write-Host ("build: " + $buildTag) -ForegroundColor DarkGray
Write-Host ("entry lines: " + (($entryText -split "`r?`n").Count) + "   modules: " + $libFiles.Count + "   total lines: " + $lines.Count) -ForegroundColor DarkGray

# ---------------------------------------------------------------- 0. module layout
Check -Name "entry script stays small" -Ok ((($entryText -split "`r?`n").Count) -lt 120) -Detail "the entry file is growing again; move code into lib\"
Check -Name "modules are present" -Ok ($libFiles.Count -ge 5) -Detail ("found " + $libFiles.Count + " files in lib\")
$loaderBlock = ''
$loaderIdx = $entryText.IndexOf('$script:GemmaLibModules')
if ($loaderIdx -ge 0) {
    $probe = $entryText.Substring($loaderIdx)
    $closeIdx = $probe.IndexOf(')')
    if ($closeIdx -gt 0) { $loaderBlock = $probe.Substring(0, $closeIdx) }
}
$listedModules = @([regex]::Matches($loaderBlock, "'([0-9a-z-]+\.ps1)'") | ForEach-Object { $_.Groups[1].Value })
$diskModules = @($libFiles | ForEach-Object { $_.Name })
Check -Name "loader lists every module" -Ok (@($diskModules | Where-Object { $listedModules -notcontains $_ }).Count -eq 0) -Detail ("on disk, not loaded: " + ((@($diskModules | Where-Object { $listedModules -notcontains $_ })) -join ', '))
Check -Name "every listed module exists" -Ok (@($listedModules | Where-Object { $diskModules -notcontains $_ }).Count -eq 0) -Detail ("listed, missing: " + ((@($listedModules | Where-Object { $diskModules -notcontains $_ })) -join ', '))
Write-Host ""

# ---------------------------------------------------------------- 1. tool registry vs declarations vs dispatch
$registryNames = @([regex]::Matches($text, "(?m)^\s{4}([a-z_]+)\s*=\s*@\{\s*Kind\s*=\s*'(read|write|net|screen|exec)'") | ForEach-Object { $_.Groups[1].Value })
$declaredNames = @([regex]::Matches($text, '(?m)^\s+name = "([a-z_]+)"') | ForEach-Object { $_.Groups[1].Value })
$kinds = @([regex]::Matches($text, "(?m)^\s{4}[a-z_]+\s*=\s*@\{\s*Kind\s*=\s*'(read|write|net|screen|exec)'") | ForEach-Object { $_.Groups[1].Value })

Check -Name "tool registry is not empty" -Ok ($registryNames.Count -gt 0) -Detail "no registry entries matched"
Check -Name "every registry tool is declared to the model" -Ok (@($registryNames | Where-Object { $declaredNames -notcontains $_ }).Count -eq 0) -Detail ("missing declarations: " + (@($registryNames | Where-Object { $declaredNames -notcontains $_ }) -join ', '))
Check -Name "every declared tool exists in the registry" -Ok (@($declaredNames | Where-Object { $registryNames -notcontains $_ }).Count -eq 0) -Detail ("undeclared in registry: " + (@($declaredNames | Where-Object { $registryNames -notcontains $_ }) -join ', '))
Check -Name "no duplicate registry names" -Ok (($registryNames | Sort-Object -Unique).Count -eq $registryNames.Count)

$noDispatch = @($registryNames | Where-Object { $text -notmatch ('"' + [regex]::Escape($_) + '"\s*\{') })
Check -Name "every registry tool has a dispatch case" -Ok ($noDispatch.Count -eq 0) -Detail ("no dispatch: " + ($noDispatch -join ', '))

# A case label can survive while its body is another tool's (that happened to
# write_file: the body was right, the label said get_current_datetime). So check
# both directions: no duplicate labels, and each known handler called from its own case.
$caseLabels = @([regex]::Matches($text, '(?m)^\s+"([a-z_]+)" \{$') | ForEach-Object { $_.Groups[1].Value })
$dupLabels = @($caseLabels | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
Check -Name "no duplicate dispatch labels" -Ok ($dupLabels.Count -eq 0) -Detail ("duplicated: " + ($dupLabels -join ', '))

$dispatchExpectations = [ordered]@{
    write_file     = 'Invoke-GemmaWriteFileTool'
    edit_file      = 'Invoke-GemmaEditFileTool'
    read_file      = 'Invoke-GemmaReadFileTool'
    read_files     = 'Invoke-GemmaReadFilesTool'
    grep           = 'Invoke-GemmaGrepTool'
    glob           = 'Invoke-GemmaGlobTool'
    list_dir       = 'Invoke-GemmaListDirTool'
    run_powershell = 'Invoke-GemmaPowerShellTool'
    run_commands   = 'Invoke-GemmaRunCommandsTool'
    screenshot     = 'Invoke-GemmaScreenshotTool'
    update_plan    = 'Invoke-GemmaPlanTool'
    quick_web      = 'Invoke-GemmaQuickWeb'
    get_tool_output = 'Get-GemmaToolOutput'
    get_skill      = 'Get-GemmaSkill'
    web_search     = 'Invoke-GemmaWebSearch'
    get_current_datetime = 'DateTimeOffset'
}
$labelLines = @()
for ($li = 0; $li -lt $lines.Count; $li++) {
    if ($lines[$li] -match '^\s+"([a-z_]+)" \{$') { $labelLines += $li }
}
$misplaced = @()
for ($li = 0; $li -lt $labelLines.Count; $li++) {
    $caseName = ([regex]::Match($lines[$labelLines[$li]], '"([a-z_]+)"')).Groups[1].Value
    if (-not $dispatchExpectations.Contains($caseName)) { continue }
    $bodyEnd = $lines.Count
    if ($li + 1 -lt $labelLines.Count) { $bodyEnd = $labelLines[$li + 1] }
    $body = ($lines[$labelLines[$li]..($bodyEnd - 1)] -join "`n")
    if ($body -notmatch [regex]::Escape($dispatchExpectations[$caseName])) { $misplaced += $caseName }
}
Check -Name "each dispatch case calls its own handler" -Ok ($misplaced.Count -eq 0) -Detail ("wrong body: " + ($misplaced -join ', '))

$kindsAllowed = @('read', 'write', 'net', 'screen', 'exec')
$badKinds = @($kinds | Where-Object { $kindsAllowed -notcontains $_ })
Check -Name "tool kinds are from the known set" -Ok ($badKinds.Count -eq 0) -Detail ("bad kinds: " + ($badKinds -join ', '))

# Dispatch order is a documented invariant: policy, then the repeat guard, then the
# unknown-tool and missing-argument branches, then the handler switch. Measured on
# the window immediately before the handler switch, because the same strings appear
# elsewhere (other modules, declarations).
$switchIdx = $text.IndexOf('switch ($toolName)')
$orderOk = $false
$orderDetail = 'handler switch not found'
if ($switchIdx -gt 0) {
    $windowStart = [Math]::Max(0, $switchIdx - 9000)
    $window = $text.Substring($windowStart, $switchIdx - $windowStart)
    $orderMarks = @('Test-GemmaToolPolicy', 'GemmaToolSignatures[', 'Unknown tool', 'is missing required argument')
    $orderPositions = @()
    foreach ($om in $orderMarks) { $orderPositions += $window.LastIndexOf($om) }
    $orderOk = $true
    $orderDetail = 'positions ' + ($orderPositions -join ',')
    foreach ($op in $orderPositions) { if ($op -lt 0) { $orderOk = $false } }
    for ($oi = 1; $oi -lt $orderPositions.Count; $oi++) {
        if ($orderPositions[$oi] -le $orderPositions[$oi - 1]) { $orderOk = $false }
    }
}
Check -Name "dispatch runs policy, repeat guard, unknown, missing args, handler in order" -Ok $orderOk -Detail $orderDetail

# ---------------------------------------------------------------- 2. invocation surface
$cmdsStart = $text.IndexOf('$script:GemCommands = @(')
$cmds = @()
if ($cmdsStart -ge 0) {
    $cmdsBlock = $text.Substring($cmdsStart)
    $closeIdx = $cmdsBlock.IndexOf(')')
    if ($closeIdx -gt 0) { $cmdsBlock = $cmdsBlock.Substring(0, $closeIdx) }
    $cmds = @([regex]::Matches($cmdsBlock, "'(\.[a-z]+)'") | ForEach-Object { $_.Groups[1].Value })
}
Check -Name "command table parsed" -Ok ($cmds.Count -gt 5) -Detail ("found " + $cmds.Count + " commands")
# Handlers are matched by -eq, -match or StartsWith, so the test is simply that each
# command is mentioned somewhere other than the table that lists it.
$tableEnd = $cmdsStart
if ($cmdsStart -ge 0) {
    $probe = $text.Substring($cmdsStart)
    $closeRel = $probe.IndexOf("')")
    if ($closeRel -gt 0) { $tableEnd = $cmdsStart + $closeRel }
}
$withoutTable = ''
if ($tableEnd -gt 0) { $withoutTable = $text.Remove($cmdsStart, $tableEnd - $cmdsStart) }
$noHandler = @()
foreach ($c in $cmds) {
    if (-not $withoutTable.Contains($c)) { $noHandler += $c }
}
Check -Name "every listed command has a handler" -Ok ($noHandler.Count -eq 0) -Detail ("listed but never handled: " + ($noHandler -join ', '))

# ---------------------------------------------------------------- 3. PowerShell 5.1 compatibility
Check -Name "no ternary operator (5.1 has none)" -Ok ($text -notmatch '(?m)^[^#\r\n]*\?\s*[^=\r\n]*\s:\s') -Detail "a '? :' expression appears in code"
# ?? is legal C# but not PowerShell 5.1; the embedded Add-Type helper uses it, so only
# look for it next to a PowerShell variable.
Check -Name "no null-coalescing operator" -Ok ($text -notmatch '(?m)^[^#\r\n]*\$[A-Za-z_][A-Za-z0-9_]*\s*\?\?')
Check -Name "no -Parallel" -Ok ($text -notmatch '(?m)^[^#\r\n]*-Parallel')
Check -Name "no HttpClient" -Ok ($text -notmatch '(?m)^[^#\r\n]*(HttpClient|System\.Net\.Http\.)')
Check -Name "no ??= assignment" -Ok ($text -notmatch '\?\?=')

# ---------------------------------------------------------------- 4. Invoke-Expression only in the inproc escape hatch
$exprLines = @()
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match 'Invoke-Expression\s+\$' -and $lines[$i] -notmatch '^\s*#') { $exprLines += ($i + 1) }
}
$inprocLine = 0
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match 'MIRA_TOOL_ISOLATION' -and $lines[$i] -match "inproc") { $inprocLine = ($i + 1); break }
}
$outside = @()
foreach ($ln in $exprLines) {
    # inside the isolation function is fine; 60 lines of slack either side of the check
    if ($inprocLine -eq 0 -or [Math]::Abs($ln - $inprocLine) -gt 60) { $outside += $ln }
}
Check -Name "Invoke-Expression stays inside the inproc path" -Ok ($outside.Count -eq 0) -Detail ("lines: " + ($outside -join ', '))

# ---------------------------------------------------------------- 5. knobs are real
$knobDefs = @([regex]::Matches($text, '(?m)^\$MIRA_([A-Z0-9_]+)\s*=') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
Check -Name "knobs are defined" -Ok ($knobDefs.Count -ge 10) -Detail ("found " + $knobDefs.Count)
$unused = @()
foreach ($k in $knobDefs) {
    $uses = ([regex]::Matches($text, [regex]::Escape('$MIRA_' + $k))).Count
    if ($uses -lt 2) { $unused += $k }
}
Check -Name "every knob is read somewhere" -Ok ($unused.Count -eq 0) -Detail ("defined but never used: " + ($unused -join ', '))

# ---------------------------------------------------------------- 6. the script parses
$parseFiles = @((Resolve-Path -LiteralPath $Path).Path) + @($libFiles | ForEach-Object { $_.FullName })
$parseDetailParts = @()
$brokenFiles = 0
foreach ($pf in $parseFiles) {
    $fileTokens = $null
    $fileErrors = $null
    try {
        [void][System.Management.Automation.Language.Parser]::ParseFile($pf, [ref]$fileTokens, [ref]$fileErrors)
    } catch {
        $fileErrors = @($_)
    }
    if ($fileErrors -and @($fileErrors).Count -gt 0) {
        $brokenFiles++
        $first = @($fileErrors)[0]
        $parseDetailParts += ((Split-Path -Leaf $pf) + " line " + $first.Extent.StartLineNumber + ": " + $first.Message)
    }
}
Check -Name "every file parses without syntax errors" -Ok ($brokenFiles -eq 0) -Detail (($parseDetailParts | Select-Object -First 3) -join ' | ')
# The entry file holds no functions any more, so look across the concatenated text.
$requiredFunctions = @('Invoke-GemmaContextCompaction', 'Save-GemmaSession', 'Invoke-GemmaRunCommandsTool', 'Invoke-GemmaToolProcess', 'Test-GemmaToolPolicy', 'Invoke-GemmaPowerShellTool')
$missingFunctions = @($requiredFunctions | Where-Object { $text -notmatch ('function ' + [regex]::Escape($_) + '\b') })
Check -Name "core functions are defined somewhere" -Ok ($missingFunctions.Count -eq 0) -Detail ("missing: " + ($missingFunctions -join ', '))
$totalFunctions = ([regex]::Matches($text, '(?m)^function ')).Count
Check -Name "no function was lost in the split" -Ok ($totalFunctions -ge 90) -Detail ("found " + $totalFunctions + " function definitions")

# ---------------------------------------------------------------- 7. transport budgets stay conservative
$budgetChecks = @(
    @{ Name = 'response timeout knob exists'; Pattern = '\$MIRA_HTTP_RESPONSE_TIMEOUT_SEC\s*=\s*(\d+)' },
    @{ Name = 'idle timeout knob exists'; Pattern = '\$MIRA_HTTP_IDLE_TIMEOUT_SEC\s*=\s*(\d+)' },
    @{ Name = 'read/write timeout knob exists'; Pattern = '\$MIRA_HTTP_READ_WRITE_TIMEOUT_SEC\s*=\s*(\d+)' },
    @{ Name = 'compaction keep-tokens knob exists'; Pattern = '\$MIRA_COMPACTION_KEEP_TOKENS\s*=\s*(\d+)' },
    @{ Name = 'tool repeat limit knob exists'; Pattern = '\$MIRA_TOOL_REPEAT_LIMIT\s*=\s*(\d+)' }
)
foreach ($c in $budgetChecks) {
    $m = [regex]::Match($text, $c.Pattern)
    Check -Name $c.Name -Ok ($m.Success -and [int]$m.Groups[1].Value -gt 0) -Detail "missing or zero"
}
Check -Name "stream timeout is named in its error" -Ok ($text -match 'Stream timeout:') -Detail "the user cannot tell which budget fired"

# ---------------------------------------------------------------- 0b. docs and tests are never collateral
# Standing instruction: the tests and the markdown are part of the project, not
# scaffolding to be tidied away. A refactor that deletes them should fail here rather
# than look like a clean diff.
$requiredPaths = @(
    'README.md',
    (Join-Path 'docs' 'review' '00-INDEX.md'),
    (Join-Path 'tests' 'Invoke-GemmaContractTests.ps1')
)
$missingPaths = @($requiredPaths | Where-Object { -not (Test-Path -LiteralPath (Join-Path $rootDir $_)) })
Check -Name "README, the review index and the contract tests are present" -Ok ($missingPaths.Count -eq 0) -Detail ("missing: " + ($missingPaths -join ', '))
$docFiles = @()
try { $docFiles = @(Get-ChildItem -LiteralPath (Join-Path $rootDir 'docs') -Filter '*.md' -File -Recurse -ErrorAction SilentlyContinue) } catch { }
Check -Name "the review documents are still there" -Ok ($docFiles.Count -ge 10) -Detail ("found " + $docFiles.Count + " markdown files under docs\")

# ---------------------------------------------------------------- 7a. completion list and help agree
# $script:GemCommands drives tab completion, $script:GemCommandHelp drives .help. If they
# drift, completion offers a command the help does not explain, or the reverse. Both are
# literal lists in the source, so compare them directly.
$completionBlock = [regex]::Match($text, '(?s)\$script:GemCommands\s*=\s*@\((.*?)\)')
$helpBlock = [regex]::Match($text, '(?s)\$script:GemCommandHelp\s*=\s*\[ordered\]@\{(.*?)\n\}')
if ($completionBlock.Success -and $helpBlock.Success) {
    $completionNames = @([regex]::Matches($completionBlock.Groups[1].Value, "'(\.[a-z]+)'") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    $helpNames = @([regex]::Matches($helpBlock.Groups[1].Value, "@\('(\.[a-z]+)") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    $undocumented = @($completionNames | Where-Object { $helpNames -notcontains $_ })
    $unknown = @($helpNames | Where-Object { $completionNames -notcontains $_ })
    Check -Name "every completable command is documented in .help" -Ok ($undocumented.Count -eq 0) -Detail ("missing from .help: " + ($undocumented -join ', '))
    Check -Name "every .help entry is a real command" -Ok ($unknown.Count -eq 0) -Detail ("not in the command list: " + ($unknown -join ', '))
} else {
    Check -Name "command list and .help table are readable" -Ok $false -Detail "could not parse one of the lists"
}

# ---------------------------------------------------------------- 7b. every internal call names a real function
# A misspelled helper in a cold branch passes every other check: the parser is happy,
# the registry is happy, and the typo only surfaces the day that branch runs. Text
# scanning is not good enough here (stripping comments and strings reliably is its own
# bug farm), so use the parser: FunctionDefinitionAst gives the definitions, CommandAst
# gives the invocations, and string literals never become a CommandAst.
$astFunctions = New-Object System.Collections.Generic.List[string]
$astCalls = New-Object System.Collections.Generic.List[string]
$astFiles = @($Path) + @($libFiles | ForEach-Object { $_.FullName })
foreach ($af in $astFiles) {
    $afTokens = $null
    $afErrors = $null
    $afAst = [System.Management.Automation.Language.Parser]::ParseFile($af, [ref]$afTokens, [ref]$afErrors)
    if ($null -eq $afAst) { continue }
    foreach ($fn in $afAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        [void]$astFunctions.Add([string]$fn.Name)
    }
    foreach ($cmd in $afAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
        $cmdName = [string]$cmd.GetCommandName()
        if (-not [string]::IsNullOrWhiteSpace($cmdName)) { [void]$astCalls.Add($cmdName) }
    }
}
$customCalls = @($astCalls | Where-Object { $_ -match '^(?:[A-Z][A-Za-z]+)-(?:Gemma|Gemini|Mira|Antigravity|Nvidia)' } | Sort-Object -Unique)
$undefinedCalls = @($customCalls | Where-Object { $astFunctions -notcontains $_ })
Check -Name "every internal call names a defined function" -Ok ($undefinedCalls.Count -eq 0) -Detail ("undefined: " + ($undefinedCalls -join ', '))
Check -Name "the call audit actually found calls" -Ok ($customCalls.Count -ge 50) -Detail ("found " + $customCalls.Count)

# ---------------------------------------------------------------- 8. the loop cannot die on one bad tool
Check -Name "tool dispatch is wrapped in try/catch" -Ok ($text -match '(?m)catch\s*\{[^}]*tool') -Detail "a throwing handler would end the session"
Check -Name "Ctrl+C during a tool maps to GEMMA_CANCEL_REQUEST" -Ok ($text -match 'GEMMA_CANCEL_REQUEST')

# ---------------------------------------------------------------- summary
Write-Host ""
if ($script:Stats.Failures -eq 0) {
    Write-Host ("OK  " + $script:Stats.Checks + " checks passed") -ForegroundColor Green
    exit 0
}
Write-Host ("FAILED  " + $script:Stats.Failures + " of " + $script:Stats.Checks + " checks") -ForegroundColor Red
exit 1
