# ==============================================================================
# 10 TRANSPORT (split out of gemma-lite.ps1, ENG-J2)
# ==============================================================================

# Whether the current streaming attempt has already put text on the console. Reset per
# attempt by Invoke-GemmaStreamRetry and set by the streamers at the exact point they
# write, so a failed attempt can tell 'nothing shown yet, safe to retry' from 'half an
# answer is on screen, a retry would print it twice'.
$script:GemmaStreamAnswerRendered = $false
$script:GemmaStreamThoughtRendered = $false


# ==============================================================================
# FAILURE HINTS (NET-J3)
# Maps the failures that actually happen in the field to one actionable line.
# Returns '' when nothing useful can be said - never guesses a cause.
# ==============================================================================
function Get-GemmaFailureHint {
    param([string]$Message)
    if ([string]::IsNullOrWhiteSpace($Message)) { return '' }
    $m = $Message
    if ($m -match 'Stream timeout:') { return "Raise `$MIRA_HTTP_RESPONSE_TIMEOUT_SEC / `$MIRA_HTTP_IDLE_TIMEOUT_SEC, or set them to 0 for no limit." }
    if ($m -match 'API key not valid|API_KEY_INVALID|invalid api key|credential') { return "Check `$env:GEMINI_API (or run .auth login for Antigravity) and retry." }
    if ($m -match '\b(401|403)\b|PERMISSION_DENIED|UNAUTHENTICATED') { return "Authorisation was refused. Re-run .auth login, or verify the key has access to this model." }
    if ($m -match '\b404\b|NOT_FOUND|is not found for API version') { return "The model id does not exist for this provider. Pick another one with .model." }
    if ($m -match '\b429\b|RESOURCE_EXHAUSTED|quota') { return "Rate limit or quota hit. Wait, lower .effort, or switch model with .model." }
    if ($m -match '\b5[0-9][0-9]\b|INTERNAL|UNAVAILABLE|overloaded') { return "Provider-side failure. Retry once; if it repeats, switch provider or model." }
    if ($m -match 'name or service not known|NAME_NOT_RESOLVED|could not resolve|No such host|proxy') { return "DNS/connectivity problem. Check the network or proxy settings, then retry." }
    if ($m -match 'stream = false|does not support streaming') { return "This model or endpoint rejects streaming. Turn it off with .sse off and retry." }
    return ''
}

# ENG-J3: one classification for every failure, so the same problem is called the
# same thing whether it arrives from the streamer, the blocking path or a tool.
function Get-GemmaFailureKind {
    param([string]$Message)
    if ([string]::IsNullOrWhiteSpace($Message)) { return 'unknown' }
    $m = [string]$Message
    if ($m -match 'GEMMA_CANCEL_REQUEST') { return 'cancelled' }
    if ($m -match '^Stream timeout:') { return 'timeout' }
    if ($m -match 'API key not valid|API_KEY_INVALID|invalid api key|credential') { return 'auth_config' }
    if ($m -match '\b(401|403)\b|PERMISSION_DENIED|UNAUTHENTICATED') { return 'auth' }
    if ($m -match '\b(404)\b|NOT_FOUND|is not found for API version') { return 'model_not_found' }
    if ($m -match '\b429\b|RESOURCE_EXHAUSTED|quota') { return 'rate_limit' }
    if ($m -match '\b5[0-9][0-9]\b|INTERNAL|UNAVAILABLE|overloaded') { return 'provider' }
    if ($m -match 'name or service not known|NAME_NOT_RESOLVED|could not resolve|No such host|proxy') { return 'network' }
    if ($m -match '(?i)context|token limit|too long|maximum.{0,10}tokens') { return 'context' }
    if ($m -match 'stream = false|does not support streaming') { return 'no_streaming' }
    return 'unknown'
}

# Print a failure once, labelled and with the matching hint. Returns the kind so
# callers (the -Json contract) can report it as data too.
# Same set the blocking path treats as transient. Kept in one place so the stream
# retry and the failure layer cannot drift apart.
function ConvertTo-GemmaWireJson {
    # The one place a request object becomes the bytes we POST.
    #
    # Windows PowerShell 5.1 pretty-prints ConvertTo-Json by default: four spaces of
    # indentation per level, one property per line. A Gemini/NVIDIA request nests five
    # to seven levels deep and carries sixteen tool declarations, so the indentation
    # alone ran to tens of kilobytes - every byte of it billed as prompt tokens and
    # discarded by the endpoint the moment it parses the body. -Compress sends the same
    # document, minified.
    param(
        [Parameter(Mandatory = $true)][object]$Payload,
        [int]$Depth = 30
    )
    return ($Payload | ConvertTo-Json -Depth $Depth -Compress)
}

function Test-GemmaRetryableFailure {
    param([string]$Message)
    if ([string]::IsNullOrWhiteSpace($Message)) { return $false }
    # A failure raised after chunks were already rendered would duplicate the visible
    # answer on the retry, so mid-stream errors are final even when the status is one
    # we normally retry.
    if ($Message -match '(?i)streaming API error') { return $false }
    $kind = Get-GemmaFailureKind -Message ([string]$Message)
    if ($kind -eq 'rate_limit' -or $kind -eq 'provider' -or $kind -eq 'network') { return $true }
    return $false
}

# Retry a whole streaming attempt. Only transient failures qualify: a timeout or a
# cancelled request means the socket was already aborted and re-sending would pay
# for the same silence twice.
function Test-GemmaStreamRetrySafe {
    # A stream renders as it arrives: reasoning through the folded ticker, the answer
    # through [Console]::Write. Once either has reached the console, a failed attempt
    # must not be retried - the second attempt would print the same text again, and the
    # user sees a duplicated answer they have no way to tell from a model repeating
    # itself. Transport-level failures that happen before any output are the ones worth
    # another go.
    param(
        [bool]$AnswerRendered = $false,
        [bool]$ThoughtRendered = $false
    )
    if ($AnswerRendered) { return $false }
    if ($ThoughtRendered) { return $false }
    return $true
}

function Invoke-GemmaStreamRetry {
    param([scriptblock]$Action, [string]$Label = 'stream')
    $attempts = [int]$MIRA_STREAM_RETRY_ATTEMPTS
    if ($attempts -lt 1) { $attempts = 1 }
    $lastError = $null
    for ($a = 0; $a -lt $attempts; $a++) {
        # The streamers clear these on entry; clearing here as well keeps the marker
        # honest even if a caller passes an action that does not stream.
        $script:GemmaStreamAnswerRendered = $false
        $script:GemmaStreamThoughtRendered = $false
        try {
            return (& $Action)
        } catch {
            $msg = [string]$_.Exception.Message
            $lastError = $msg
            if (-not (Test-GemmaStreamRetrySafe -AnswerRendered ([bool]$script:GemmaStreamAnswerRendered) -ThoughtRendered ([bool]$script:GemmaStreamThoughtRendered))) {
                # Partial output is on screen; a retry would duplicate it.
                throw
            }
            if ($msg -match 'GEMMA_CANCEL_REQUEST' -or $msg -match '^Stream timeout:') { throw }
            if (-not (Test-GemmaRetryableFailure -Message $msg) -or $a -ge ($attempts - 1)) { throw }
            $delayMs = [int]$MIRA_STREAM_RETRY_BASE_MS * [int][Math]::Pow(2, $a)
            if ($delayMs -gt 30000) { $delayMs = 30000 }
            if ($delayMs -lt 250) { $delayMs = 250 }
            Write-Host ("  [{0}: {1}] retrying in {2:N1}s (attempt {3} of {4})" -f $Label, (Get-GemmaFailureKind -Message $msg), ($delayMs / 1000.0), ($a + 2), $attempts) -ForegroundColor DarkYellow
            Start-Sleep -Milliseconds $delayMs
        }
    }
    throw $lastError
}

function Write-GemmaFailure {
    param([string]$Message, [string]$Label = 'Failure', [string]$Prefix = '')
    $kind = Get-GemmaFailureKind -Message ([string]$Message)
    $script:LastFailureKind = $kind
    $colour = 'Red'
    if ($kind -eq 'rate_limit' -or $kind -eq 'provider' -or $kind -eq 'timeout' -or $kind -eq 'cancelled') { $colour = 'Yellow' }
    elseif ($kind -eq 'network' -or $kind -eq 'no_streaming') { $colour = 'DarkYellow' }
    $head = '[' + $Label
    if ($kind -ne 'unknown') { $head += ':' + $kind }
    $head += ']'
    if ($Prefix) { Write-Host $Prefix -NoNewline }
    Write-Host ($head + ' ' + [string]$Message) -ForegroundColor $colour
    $hint = Get-GemmaFailureHint -Message ([string]$Message)
    if ($hint) { Write-Host ('[Hint] ' + $hint) -ForegroundColor DarkYellow }
    return $kind
}

# ==============================================================================
# REQUEST CANCELLATION AND STREAM LINE CLEANUP
# Polled from the streaming and blocking wait loops while a request is in
# flight. Ctrl+C sets nothing global: it aborts the socket and throws the
# sentinel below, which the request loop turns into a clean "cancelled" turn.
# ==============================================================================
$script:GemmaCanReadKeys = $false

function Test-GemmaCancelKey {
    if (-not $script:GemmaCanReadKeys) { return $false }
    try {
        if (-not [Console]::KeyAvailable) { return $false }
        $key = [Console]::ReadKey($true)
        return ($key.Key -eq [ConsoleKey]::C -and (($key.Modifiers -band [ConsoleModifiers]::Control) -ne 0))
    } catch { return $false }
}

function Clear-GemmaStreamLine {
    try {
        $width = [Math]::Max(1, [Console]::WindowWidth - 1)
        [Console]::Write(([string][char]13) + (' ' * $width) + [string][char]13)
        [Console]::ResetColor()
    } catch { }
}

function Invoke-GemmaSseStream {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][hashtable]$Headers,
        [Parameter(Mandatory = $true)][byte[]]$BodyBytes
    )
    # Low-level SSE consumer (Task 1): HttpWebRequest + StreamReader.ReadLine().
    # OpenAI-style "data: {json}" frames are parsed line-by-line; reasoning deltas
    # (delta.reasoning / delta.reasoning_content) render live in DarkGray (Task 2),
    # content deltas render in Cyan. Returns a complete OpenAI Chat Completions
    # response object (message + usage) so the existing tool loop works unchanged.
    # Throws on HTTP failures so the caller can fall back to blocking (Task 5).
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    $request = [System.Net.HttpWebRequest]::Create($Url)
    $request.Method = "POST"
    $request.ContentType = "application/json; charset=utf-8"
    $request.Accept = "text/event-stream"
    # Configurable budgets; the old fixed 600 s cap is what killed silent
    # thinking models. 0 (or less) means no limit.
    if ($MIRA_HTTP_RESPONSE_TIMEOUT_SEC -gt 0) {
        $request.Timeout = [int]($MIRA_HTTP_RESPONSE_TIMEOUT_SEC * 1000)
    } else {
        $request.Timeout = [System.Threading.Timeout]::Infinite
    }
    if ($MIRA_HTTP_READ_WRITE_TIMEOUT_SEC -gt 0) {
        $request.ReadWriteTimeout = [int]($MIRA_HTTP_READ_WRITE_TIMEOUT_SEC * 1000)
    }
    $request.KeepAlive = $true
    foreach ($key in $Headers.Keys) {
        try { $request.Headers.Add([string]$key, [string]$Headers[$key]) } catch { }
    }

    $requestStream = $request.GetRequestStream()
    try { $requestStream.Write($BodyBytes, 0, $BodyBytes.Length) } finally { $requestStream.Dispose() }

    $response = $null
    try { $response = $request.GetResponse() }
    catch [System.Net.WebException] {
        $webResp = $null
        try { $webResp = $_.Exception.Response } catch { }
        $statusText = "connection failed"
        $bodyText = ""
        if ($null -ne $webResp) {
            try { $statusText = "HTTP $([int]$webResp.StatusCode) $($webResp.StatusDescription)" } catch { }
            try {
                $errorStream = $webResp.GetResponseStream()
                if ($null -ne $errorStream) {
                    $errorReader = New-Object System.IO.StreamReader($errorStream)
                    $bodyText = $errorReader.ReadToEnd()
                    $errorReader.Dispose()
                }
            } catch { }
            try { $webResp.Close() } catch { }
        }
        if ([string]::IsNullOrWhiteSpace($bodyText)) { $bodyText = [string]$_.Exception.Message }
        if ($bodyText.Length -gt 1500) { $bodyText = $bodyText.Substring(0, 1500) }
        throw "SSE stream request failed ($statusText): $bodyText"
    }

    $answerBuilder = New-Object System.Text.StringBuilder
    $reasonBuilder = New-Object System.Text.StringBuilder
    $toolCalls = @{}
    $finishReason = ""
    $usage = $null
    $printedAnswer = $false
    $printedReason = $false

    try {
        $responseStream = $response.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($responseStream, [System.Text.Encoding]::UTF8)
        $streamSpinnerTask = $reader.ReadLineAsync()
        $streamLineWatch = [Diagnostics.Stopwatch]::StartNew()
        $streamSpinnerFrames = @('.  ', '.. ', '...', '   ')
        $streamSpinnerIdx = 0
        $streamSpinnerSw = [Diagnostics.Stopwatch]::StartNew()
        $streamSpinnerActive = $false
        $streamGotLine = $false
        while ($true) {
            while (-not $streamSpinnerTask.IsCompleted) {
                # Budget per line: the first line may take as long as the model
                # needs to start answering; later gaps are idle-silence.
                $lineBudgetSec = if ($streamGotLine) { [int]$MIRA_HTTP_IDLE_TIMEOUT_SEC } else { [int]$MIRA_HTTP_RESPONSE_TIMEOUT_SEC }
                if ($lineBudgetSec -gt 0 -and $streamLineWatch.Elapsed.TotalSeconds -gt $lineBudgetSec) {
                    try { $request.Abort() } catch { }
                    if ($streamSpinnerActive) { Clear-GemmaStreamLine }
                    $budgetPhase = if ($streamGotLine) { 'the stream stayed silent for' } else { 'no response arrived within' }
                    throw ("Stream timeout: {0} {1}s. Raise `$MIRA_HTTP_RESPONSE_TIMEOUT_SEC / `$MIRA_HTTP_IDLE_TIMEOUT_SEC, or set them to 0 for no limit." -f $budgetPhase, $lineBudgetSec)
                }
                if (Test-GemmaCancelKey) {
                    try { $request.Abort() } catch { }
                    if ($streamSpinnerActive) { Clear-GemmaStreamLine }
                    throw 'GEMMA_CANCEL_REQUEST'
                }
                # Repaint on every tick while the first line is still missing. The
                # old code painted once and then froze, so a silent request looked
                # like a dead console instead of a live one.
                if (-not $streamGotLine) {
                    try {
                        [Console]::ForegroundColor = 'DarkGray'
                        [Console]::Write(("`r" + $streamSpinnerFrames[$streamSpinnerIdx % 4] + '  ' + [math]::Round($streamSpinnerSw.Elapsed.TotalSeconds,1) + 's   Ctrl+C to cancel '))
                        [Console]::ResetColor()
                    } catch { }
                    $streamSpinnerActive = $true
                    $streamSpinnerIdx++
                }
                Start-Sleep -Milliseconds ([Math]::Max(50, [int]$MIRA_SPINNER_INTERVAL_MS))
            }
            $line = $streamSpinnerTask.Result
            $streamLineWatch.Restart()
            $streamSpinnerTask = $reader.ReadLineAsync()
            if (-not $streamGotLine) {
                $streamGotLine = $true
                if ($streamSpinnerActive) {
                    try { $w = [Math]::Max(1,[Console]::WindowWidth - 1); [Console]::Write(([string][char]13) + (' ' * $w) + [string][char]13); [Console]::ResetColor() } catch { }
                    $streamSpinnerActive = $false
                }
            }
            if ($null -eq $line) { break }
            if (-not $line.StartsWith("data:")) { continue }
            $data = $line.Substring(5).Trim()
            if ($data -eq "" -or $data -eq "[DONE]") { break }
            try { $chunk = $data | ConvertFrom-Json } catch { continue }

            if ($null -ne $chunk.usage) { $usage = $chunk.usage }
            if ($null -eq $chunk.choices -or @($chunk.choices).Count -eq 0) { continue }
            $choice = @($chunk.choices)[0]
            if ($choice.finish_reason) { $finishReason = [string]$choice.finish_reason }
            $delta = $choice.delta
            if ($null -eq $delta) { continue }

            # --- Reasoning / thinking tokens (Task 2) ---
            $reasonDelta = ""
            if ($null -ne $delta.reasoning_content) { $reasonDelta = [string]$delta.reasoning_content }
            if (-not $reasonDelta -and $null -ne $delta.reasoning) { $reasonDelta = [string]$delta.reasoning }
            if ($reasonDelta) {
                # NVIDIA always renders thought tokens live (never gated by .verbose).
                $script:GemmaStreamThoughtRendered = $true
                Show-GemmaThoughtTicker -Text $reasonDelta
                [void]$reasonBuilder.Append($reasonDelta)
            }

            # --- Final answer tokens ---
            $contentDelta = $null
            if ($null -ne $delta.content) {
                if ($delta.content -is [System.Array]) { $contentDelta = (@($delta.content) | ForEach-Object { [string]$_ }) -join "" }
                else { $contentDelta = [string]$delta.content }
            }
            if ($contentDelta) {
                Show-GemmaThoughtTicker -Finalize -NewLine
                $script:GemmaStreamAnswerRendered = $true
                if (-not $printedAnswer) { $printedAnswer = $true }
                [Console]::ForegroundColor = "Cyan"
                [Console]::Write($contentDelta)
                [void]$answerBuilder.Append($contentDelta)
            }

            # --- Incremental tool-call assembly (registry per tool_calls[i].index) ---
            if ($null -ne $delta.tool_calls) {
                foreach ($tcDelta in @($delta.tool_calls)) {
                    if ($null -eq $tcDelta) { continue }
                    $idxKey = "default"
                    if ($null -ne $tcDelta.index) { $idxKey = [string]$tcDelta.index }
                    elseif ($null -ne $tcDelta.id) { $idxKey = [string]$tcDelta.id }
                    if (-not $toolCalls.ContainsKey($idxKey)) {
                        $toolCalls[$idxKey] = [pscustomobject]@{ id = ""; type = "function"; name = ""; args = "" }
                    }
                    $entry = $toolCalls[$idxKey]
                    if ($tcDelta.id) { $entry.id = [string]$tcDelta.id }
                    if ($tcDelta.type) { $entry.type = [string]$tcDelta.type }
                    if ($null -ne $tcDelta.function) {
                        if ($tcDelta.function.name) { $entry.name += [string]$tcDelta.function.name }
                        if ($null -ne $tcDelta.function.arguments) { $entry.args += [string]$tcDelta.function.arguments }
                    }
                }
            }
        }
        if ($streamSpinnerActive) {
            try { $w = [Math]::Max(1,[Console]::WindowWidth - 1); [Console]::Write(([string][char]13) + (' ' * $w) + [string][char]13); [Console]::ResetColor() } catch { }
            $streamSpinnerActive = $false
        }
        $reader.Dispose()
    } finally {
        # Disposing the reader first lets a pending ReadLineAsync task fault
        # immediately instead of lingering after an Abort().
        try { $reader.Dispose() } catch { }
        try { $response.Close() } catch { }
    }

    Show-GemmaThoughtTicker -Finalize -NewLine

    # --- Assemble the OpenAI-shaped response so the shared tool loop runs unchanged ---
    $message = [pscustomobject]@{ role = "assistant"; content = $answerBuilder.ToString() }
    $reasonText = $reasonBuilder.ToString()
    if ($reasonText) {
        if ($reasonText -match "(?is)^\s*<think>(.*)</think>\s*$") { $reasonText = $Matches[1] }
        $message | Add-Member -NotePropertyName reasoning_content -NotePropertyValue $reasonText -Force
    }
    if ($toolCalls.Count -gt 0) {
        $assembledCalls = New-Object System.Collections.Generic.List[object]
        foreach ($key in ($toolCalls.Keys | Sort-Object)) {
            $entry = $toolCalls[$key]
            if ([string]::IsNullOrWhiteSpace($entry.name)) { continue }
            if ([string]::IsNullOrWhiteSpace($entry.id)) { $entry.id = "call_" + [guid]::NewGuid().ToString("N").Substring(0, 12) }
            $assembledCalls.Add([pscustomobject]@{
                id = $entry.id
                type = "function"
                function = [pscustomobject]@{ name = $entry.name; arguments = $entry.args }
            })
        }
        if ($assembledCalls.Count -gt 0) {
            $message | Add-Member -NotePropertyName tool_calls -NotePropertyValue @($assembledCalls.ToArray()) -Force
        }
    }

    $choiceObj = [pscustomobject]@{ index = 0; message = $message; finish_reason = $finishReason }
    $nvidiaResponse = [pscustomobject]@{
        choices = @($choiceObj)
        usage = $usage
        model = $script:MODEL
        streamed = $true
        thoughtText = $reasonText
    }
    return $nvidiaResponse
}
function ConvertFrom-GemmaNvidiaResponse {
    param([Parameter(Mandatory = $true)][object]$Response)
    # OpenAI Chat Completions response -> Gemini-shaped object so the existing
    # candidate/part/functionCall parsing and the tool loop work unchanged.
    $parts = New-Object System.Collections.Generic.List[object]
    $finish = ''
    $choices = @($Response.choices)
    if ($choices.Count -gt 0) {
        $choice = $choices[0]
        $finish = [string]$choice.finish_reason
        $message = $choice.message
        if ($null -ne $message) {
            $contentVal = $message.content
            if ($contentVal -is [System.Array]) { $contentVal = (@($contentVal) | ForEach-Object { [string]$_ }) -join '' }
            # NVIDIA reasoning models return message.reasoning_content. Always surface
            # it as a thought part (not gated by .verbose) so the thinking stays visible.
            $nvidiaReason = [string]$message.reasoning_content; if (-not $nvidiaReason) { $nvidiaReason = [string]$message.reasoning }
            # Some NIM endpoints return the reasoning inline in content, wrapped in
            #  thinking... response, instead of in reasoning_content. The streaming path already
            # handles that shape; blocking did not, so the thinking either vanished or was
            # printed as if it were the answer. Split it out here so both transports agree.
            $contentText = [string]$contentVal
            if (-not [string]::IsNullOrWhiteSpace($contentText)) {
                $inlineThink = [regex]::Match($contentText, '(?is)<think(?:ing)?>(.*?)</think(?:ing)?>')
                if ($inlineThink.Success) {
                    if ([string]::IsNullOrWhiteSpace($nvidiaReason)) { $nvidiaReason = [string]$inlineThink.Groups[1].Value }
                    $contentText = ([regex]::Replace($contentText, '(?is)<think(?:ing)?>.*?</think(?:ing)?>', '')).Trim()
                }
            }
            if (-not [string]::IsNullOrWhiteSpace($nvidiaReason)) { [void]$parts.Add(@{ text = $nvidiaReason; thought = $true }) }
            if (-not [string]::IsNullOrWhiteSpace($contentText)) { [void]$parts.Add(@{ text = $contentText }) }
            foreach ($tc in @($message.tool_calls)) {
                if ($null -eq $tc) { continue }
                $args = $null
                try { $args = [string]$tc.function.arguments | ConvertFrom-Json } catch { $args = $null }
                if ($null -eq $args) { $args = @{} }
                $fc = @{ name = [string]$tc.function.name; args = $args }
                if (-not [string]::IsNullOrWhiteSpace([string]$tc.id)) { $fc.id = [string]$tc.id }
                [void]$parts.Add(@{ functionCall = $fc })
            }
        }
    }
    $finishReason = switch ($finish) {
        'stop'   { 'STOP' }
        'length' { 'MAX_TOKENS' }
        default  { if ($finish) { $finish.ToUpperInvariant() } else { 'STOP' } }
    }
    $usage = $null
    if ($null -ne $Response.usage) {
        $usage = [pscustomobject]@{
            promptTokenCount     = [int]$Response.usage.prompt_tokens
            candidatesTokenCount = [int]$Response.usage.completion_tokens
            totalTokenCount      = [int]$Response.usage.total_tokens
        }
    }
    $candidate = [pscustomobject]@{
        content      = [pscustomobject]@{ role = 'model'; parts = @($parts.ToArray()) }
        finishReason = $finishReason
    }
    return [pscustomobject]@{ candidates = @($candidate); usageMetadata = $usage }
}

function Get-AntigravityClientCredentials {
    # Public installed-app credentials from the Antigravity-compatible client reference.
    # They are not user credentials; user refresh/access tokens are stored separately.
    $idBytes = @(49,48,55,49,48,48,54,48,54,48,53,57,49,45,116,109,104,115,115,105,110,50,104,50,49,108,99,114,101,50,51,53,118,116,111,108,111,106,104,52,103,52,48,51,101,112,46,97,112,112,115,46,103,111,111,103,108,101,117,115,101,114,99,111,110,116,101,110,116,46,99,111,109)
    $secretBytes = @(71,79,67,83,80,88,45,75,53,56,70,87,82,52,56,54,76,100,76,74,49,109,76,66,56,115,88,67,52,122,54,113,68,65,102)
    $clientId = if ($env:AGY_GOOGLE_CLIENT_ID) { $env:AGY_GOOGLE_CLIENT_ID } else { -join ([char[]]$idBytes) }
    $clientSecret = if ($env:AGY_GOOGLE_CLIENT_SECRET) { $env:AGY_GOOGLE_CLIENT_SECRET } else { -join ([char[]]$secretBytes) }
    return @{ ClientId = $clientId; ClientSecret = $clientSecret }
}

function Get-AntigravityHomeDirectory {
    $homePath = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::UserProfile)
    if ([string]::IsNullOrWhiteSpace($homePath)) { $homePath = [string]$env:USERPROFILE }
    if ([string]::IsNullOrWhiteSpace($homePath)) { $homePath = [string]$HOME }
    if ([string]::IsNullOrWhiteSpace($homePath)) { throw 'Could not determine the current Windows user profile directory.' }
    return [System.IO.Path]::GetFullPath($homePath)
}

function Get-AntigravityTokenPath {
    $homePath = Get-AntigravityHomeDirectory
    return [System.IO.Path]::Combine($homePath,'.gemini','antigravity-cli','antigravity-oauth-token')
}

function ConvertTo-GemmaBase64Url {
    param([byte[]]$Bytes)
    return [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+','-').Replace('/','_')
}

function New-GemmaRandomString {
    param([int]$ByteCount = 32)
    $bytes = New-Object byte[] $ByteCount
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return ConvertTo-GemmaBase64Url -Bytes $bytes
}

function Save-AntigravityToken {
    param([hashtable]$TokenData)
    $path = Get-AntigravityTokenPath
    $directory = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
    $json = ConvertTo-GemmaWireJson -Payload $TokenData -Depth 8
    $temp = $path + '.tmp-' + [guid]::NewGuid().ToString('N')
    $backup = $null

    try {
        [System.IO.File]::WriteAllText($temp, $json, (New-Object System.Text.UTF8Encoding($false)))

        if (Test-Path -LiteralPath $path) {
            # File.Replace requires a valid backup path on some .NET/Windows
            # combinations; passing $null can produce "path is not of a legal form".
            $backup = $path + '.bak-' + [guid]::NewGuid().ToString('N')
            [System.IO.File]::Replace($temp, $path, $backup)
            if (Test-Path -LiteralPath $backup) {
                Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue
            }
        } else {
            [System.IO.File]::Move($temp, $path)
        }
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
        if ($backup -and (Test-Path -LiteralPath $backup)) {
            Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-AntigravityTokenRequest {
    param([hashtable]$Form)
    $pairs = New-Object System.Collections.Generic.List[string]
    foreach ($key in $Form.Keys) {
        [void]$pairs.Add(([uri]::EscapeDataString([string]$key) + '=' + [uri]::EscapeDataString([string]$Form[$key])))
    }
    $body = [string]::Join('&', $pairs)
    try {
        return Invoke-RestMethod -Uri 'https://oauth2.googleapis.com/token' -Method Post -ContentType 'application/x-www-form-urlencoded' -Body $body -TimeoutSec ([int]$MIRA_HTTP_BLOCKING_TIMEOUT_SEC) -ErrorAction Stop
    } catch {
        throw "Google OAuth token request failed: $($_.Exception.Message)"
    }
}

function Invoke-AntigravityLogin {
    $credentials = Get-AntigravityClientCredentials
    if ([string]::IsNullOrWhiteSpace($credentials.ClientId) -or [string]::IsNullOrWhiteSpace($credentials.ClientSecret)) { throw 'Antigravity OAuth client credentials are unavailable.' }
    $state = New-GemmaRandomString -ByteCount 32
    $verifier = New-GemmaRandomString -ByteCount 64
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $challengeBytes = $sha.ComputeHash([System.Text.Encoding]::ASCII.GetBytes($verifier)) } finally { $sha.Dispose() }
    $challenge = ConvertTo-GemmaBase64Url -Bytes $challengeBytes
    $scopes = 'https://www.googleapis.com/auth/aicode https://www.googleapis.com/auth/cloud-platform https://www.googleapis.com/auth/userinfo.email https://www.googleapis.com/auth/userinfo.profile https://www.googleapis.com/auth/cclog https://www.googleapis.com/auth/experimentsandconfigs openid'
    $parameters = [ordered]@{
        client_id = $credentials.ClientId
        redirect_uri = 'https://antigravity.google/oauth-callback'
        response_type = 'code'
        scope = $scopes
        access_type = 'offline'
        prompt = 'consent'
        state = $state
        code_challenge = $challenge
        code_challenge_method = 'S256'
    }
    $query = @($parameters.Keys | ForEach-Object { [uri]::EscapeDataString([string]$_) + '=' + [uri]::EscapeDataString([string]$parameters[$_]) }) -join '&'
    $authUrl = 'https://accounts.google.com/o/oauth2/v2/auth?' + $query
    Write-Host "`nOpening Google Antigravity sign-in in your browser..." -ForegroundColor Cyan
    Write-Host 'If the browser does not open, copy this URL:' -ForegroundColor DarkGray
    Write-Host $authUrl -ForegroundColor Gray
    try { Start-Process $authUrl -ErrorAction Stop } catch { Write-Host '[Could not launch browser automatically; open the URL above.]' -ForegroundColor Yellow }
    Write-Host "`nAfter approval, paste the authorization code or the full callback URL." -ForegroundColor Yellow
    $inputCode = Read-Host 'Authorization code'
    if ([string]::IsNullOrWhiteSpace($inputCode)) { throw 'Authorization code was empty; sign-in cancelled.' }
    $code = $inputCode.Trim()
    if ($code -match '^https?://') {
        Add-Type -AssemblyName System.Web
        $callback = [uri]$code
        $queryValues = [System.Web.HttpUtility]::ParseQueryString($callback.Query)
        if ($queryValues['error']) { throw "Google authorization failed: $($queryValues['error'])" }
        if ($queryValues['state'] -and $queryValues['state'] -cne $state) { throw 'OAuth state validation failed. Restart .auth login.' }
        $code = [string]$queryValues['code']
    }
    if ([string]::IsNullOrWhiteSpace($code)) { throw 'The callback did not contain an authorization code.' }
    $form = @{ code = $code; client_id = $credentials.ClientId; client_secret = $credentials.ClientSecret; redirect_uri = 'https://antigravity.google/oauth-callback'; grant_type = 'authorization_code'; code_verifier = $verifier }
    $token = Invoke-AntigravityTokenRequest -Form $form
    if ([string]::IsNullOrWhiteSpace([string]$token.access_token) -or [string]::IsNullOrWhiteSpace([string]$token.refresh_token)) { throw 'Google did not return both access_token and refresh_token.' }
    $tokenData = @{
        auth_method = 'consumer'
        token = @{
            access_token = [string]$token.access_token
            token_type = if ($token.token_type) { [string]$token.token_type } else { 'Bearer' }
            refresh_token = [string]$token.refresh_token
            expiry = (Get-Date).ToUniversalTime().AddSeconds([int]$token.expires_in).ToString('o')
        }
    }
    Save-AntigravityToken -TokenData $tokenData
    $script:AntigravityProject = $null
    Write-Host "`n[Google Antigravity OAuth saved in your home directory.]" -ForegroundColor Green
}

function Get-AntigravityAccessToken {
    $path = Get-AntigravityTokenPath
    if (-not (Test-Path -LiteralPath $path)) { throw "Not signed in to Google Antigravity. Run .auth login. Token path: $path" }
    $data = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $data.token) { throw 'Antigravity token file has an invalid format.' }
    $token = $data.token
    $expiry = [DateTimeOffset]::MinValue
    if ($token.expiry) { [void][DateTimeOffset]::TryParse([string]$token.expiry, [ref]$expiry) }
    if (-not [string]::IsNullOrWhiteSpace([string]$token.access_token) -and $expiry -gt [DateTimeOffset]::UtcNow.AddMinutes(1)) { return [string]$token.access_token }
    if ([string]::IsNullOrWhiteSpace([string]$token.refresh_token)) { throw 'Antigravity access token expired and no refresh token is stored. Run .auth login.' }
    $credentials = Get-AntigravityClientCredentials
    $form = @{ refresh_token = [string]$token.refresh_token; client_id = $credentials.ClientId; client_secret = $credentials.ClientSecret; grant_type = 'refresh_token' }
    $refreshed = Invoke-AntigravityTokenRequest -Form $form
    if ([string]::IsNullOrWhiteSpace([string]$refreshed.access_token)) { throw 'Google OAuth refresh returned no access token.' }
    $token.access_token = [string]$refreshed.access_token
    if ($refreshed.refresh_token) { $token.refresh_token = [string]$refreshed.refresh_token }
    if ($refreshed.token_type) { $token.token_type = [string]$refreshed.token_type }
    $token.expiry = [DateTimeOffset]::UtcNow.AddSeconds([int]$refreshed.expires_in).ToString('o')
    Save-AntigravityToken -TokenData @{ auth_method = 'consumer'; token = $token }
    return [string]$token.access_token
}

function Invoke-AntigravityLogout {
    $path = Get-AntigravityTokenPath
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force; Write-Host '[Google Antigravity OAuth token removed.]' -ForegroundColor Green }
    else { Write-Host '[No saved Google Antigravity OAuth token.]' -ForegroundColor Yellow }
    $script:AntigravityProject = $null
}

function Get-AntigravityHeaders {
    param([string]$AccessToken)
    return @{
        Authorization = 'Bearer ' + $AccessToken
        'User-Agent' = 'antigravity/hub/2.17.0 (aidev_client; os_type=windows; arch=amd64; cl=986210228)'
        'X-Goog-Api-Client' = 'google-cloud-sdk vscode_cloudshelleditor/0.1'
        'Client-Metadata' = '{"ideType":"ANTIGRAVITY","platform":"PLATFORM_UNSPECIFIED","pluginType":"GEMINI"}'
    }
}

function Invoke-AntigravityPost {
    param([string]$Method, [hashtable]$Body, [string]$AccessToken)
    $url = 'https://daily-cloudcode-pa.googleapis.com/v1internal:' + $Method
    $headers = Get-AntigravityHeaders -AccessToken $AccessToken
    $requestParameters = @{
        Uri = $url
        Method = 'Post'
        Headers = $headers
        ContentType = 'application/json'
        Body = (ConvertTo-GemmaWireJson -Payload $Body -Depth 30)
        ErrorAction = 'Stop'
    }
    # Antigravity deliberately uses a non-standard User-Agent. PowerShell 7
    # validates it with HttpClient; PowerShell 5.1 accepts it unchanged.
    $irmCommand = Get-Command Invoke-RestMethod
    if ($irmCommand.Parameters.ContainsKey('SkipHeaderValidation')) {
        $requestParameters.SkipHeaderValidation = $true
    }
    if ($MIRA_HTTP_BLOCKING_TIMEOUT_SEC -gt 0) { $requestParameters.TimeoutSec = [int]$MIRA_HTTP_BLOCKING_TIMEOUT_SEC }
    return Invoke-RestMethod @requestParameters
}

function Get-AntigravityProject {
    if (-not [string]::IsNullOrWhiteSpace($script:AntigravityProject)) { return $script:AntigravityProject }
    $token = Get-AntigravityAccessToken
    $body = @{ metadata = @{ ideType = 'ANTIGRAVITY'; platform = 'PLATFORM_UNSPECIFIED'; pluginType = 'GEMINI' } }
    $loaded = Invoke-AntigravityPost -Method 'loadCodeAssist' -Body $body -AccessToken $token
    $project = [string]$loaded.cloudaicompanionProject
    if ([string]::IsNullOrWhiteSpace($project)) { throw 'Google loadCodeAssist did not return cloudaicompanionProject.' }
    $script:AntigravityProject = $project
    return $project
}

function Get-AntigravityModels {
    $token = Get-AntigravityAccessToken
    $project = Get-AntigravityProject
    $catalog = Invoke-AntigravityPost -Method 'fetchAvailableModels' -Body @{ project = $project } -AccessToken $token

    # Google returns a per-account Search model list for the dedicated research
    # backend used by Gemini API web_search. This list does not gate native Search
    # on the user's selected Antigravity chat model.
    $script:AntigravityCapabilityProbeAttempted = $true
    $script:AntigravityWebSearchModelIds = $null
    if ($catalog.PSObject.Properties['webSearchModelIds'] -and $null -ne $catalog.webSearchModelIds) {
        $script:AntigravityWebSearchModelIds = @(
            foreach ($searchModelId in @($catalog.webSearchModelIds)) {
                $normalizedId = ([string]$searchModelId).Trim() -replace '^models/',''
                if ($normalizedId) { $normalizedId }
            }
        )
    }

    $items = $null
    foreach ($key in @('models','modelInfos','availableModels','availableModelInfos')) {
        if ($catalog.PSObject.Properties[$key]) { $items = $catalog.$key; if ($null -ne $items) { break } }
    }
    if ($null -eq $items) { throw 'Antigravity model catalogue did not contain a recognized models collection.' }
    $result = New-Object System.Collections.Generic.List[object]
    if ($items -is [System.Array] -or $items -is [System.Collections.IList]) {
        foreach ($item in $items) {
            if ($item -is [string]) { $id = [string]$item; $display = $id }
            else {
                $id = ''; $display = ''
                foreach ($field in @('catalogId','catalogID','modelId','modelID','id','slug','model','name')) { if ($item.PSObject.Properties[$field] -and $item.$field) { $id = [string]$item.$field; break } }
                foreach ($field in @('displayName','display_name','label','title')) { if ($item.PSObject.Properties[$field] -and $item.$field) { $display = [string]$item.$field; break } }
                if (-not $display) { $display = $id }
            }
            if ($id) { [void]$result.Add([pscustomobject]@{ name = ($id -replace '^models/',''); displayName = $display }) }
        }
    } else {
        foreach ($property in $items.PSObject.Properties) {
            $id = [string]$property.Name; $display = $id
            if ($property.Value -and $property.Value.PSObject.Properties['displayName']) { $display = [string]$property.Value.displayName }
            [void]$result.Add([pscustomobject]@{ name = ($id -replace '^models/',''); displayName = $display })
        }
    }
    if ($result.Count -eq 0) { throw 'Antigravity returned no selectable models.' }
    return @($result | Sort-Object name)
}

function Invoke-GemmaAuthCommand {
    param([string]$Argument = '')
    $action = $Argument.Trim().ToLowerInvariant()
    if ($action -eq 'login') {
        try { Invoke-AntigravityLogin } catch { Write-Host "`n[OAuth login failed]: $($_.Exception.Message)" -ForegroundColor Red }
        return
    }
    if ($action -eq 'logout') {
        try { Invoke-AntigravityLogout } catch { Write-Host "`n[OAuth logout failed]: $($_.Exception.Message)" -ForegroundColor Red }
        return
    }
    if ($action -eq 'status' -or [string]::IsNullOrWhiteSpace($action)) {
        $path = Get-AntigravityTokenPath
        if (Test-Path -LiteralPath $path) {
            try {
                $data = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
                $email = if ($data.email) { [string]$data.email } else { '(account email not recorded)' }
                Write-Host "`nGoogle Antigravity: signed in ($email)" -ForegroundColor Green
                Write-Host "Token file: $path" -ForegroundColor DarkGray
            } catch { Write-Host '[Saved token file exists but could not be read.]' -ForegroundColor Red }
        } else {
            Write-Host "`nGoogle Antigravity: not signed in" -ForegroundColor Yellow
            Write-Host 'Run .auth login to connect.' -ForegroundColor DarkGray
        }
        return
    }
    Write-Host 'Usage: .auth login | .auth status | .auth logout' -ForegroundColor Yellow
}

function Get-GemmaSearchModelCandidates {
    param([string]$PreferredModel = $MIRA_SEARCH_MODEL)

    # Discover Search-capable models for the separate research agent used by
    # Gemini API web_search. This is not used to filter Antigravity chat models.
    if (-not $script:AntigravityCapabilityProbeAttempted) {
        try { [void](Get-AntigravityModels) } catch { }
    }

    $preferred = ([string]$PreferredModel).Trim() -replace '^models/',''
    $ids = New-Object System.Collections.Generic.List[string]
    if ($script:AntigravityCapabilityProbeAttempted -and $null -ne $script:AntigravityWebSearchModelIds) {
        $available = @($script:AntigravityWebSearchModelIds)
        if ($preferred -and $available -contains $preferred) { [void]$ids.Add($preferred) }
        foreach ($id in $available) {
            if ($id -and -not $ids.Contains([string]$id)) { [void]$ids.Add([string]$id) }
        }
    } elseif ($preferred) {
        # Compatibility fallback only when this account's endpoint omits the
        # capability field; do not invent additional Search-capable models.
        [void]$ids.Add($preferred)
    }
    return @($ids)
}

function Invoke-GemmaAntigravitySearchRequest {
    param(
        [System.Collections.IDictionary]$Payload,
        [string]$Model = $MIRA_SEARCH_MODEL
    )
    $models = @(Get-GemmaSearchModelCandidates -PreferredModel $Model)
    if ($models.Count -eq 0) { throw 'Google did not advertise any Search-capable Antigravity models for this account.' }

    $lastError = $null
    foreach ($candidateModel in $models) {
        for ($attempt = 0; $attempt -lt 3; $attempt++) {
            try {
                $response = Invoke-GemmaAntigravityRequest -Payload $Payload -Model $candidateModel
                return @{ result = $response; model = [string]$candidateModel }
            } catch {
                $lastError = $_.Exception.Message
                $transient = $lastError -match '(?i)(429|500|502|503|504|RESOURCE_EXHAUSTED|MODEL_CAPACITY_EXHAUSTED|temporarily unavailable)'
                if (-not $transient -or $attempt -ge 2) { break }
                $delay = [int][Math]::Min(12,2 * [Math]::Pow(2,$attempt))
                Start-Sleep -Seconds $delay
            }
        }
    }
    throw "Google Search failed on all configured or account-advertised candidate models. Last error: $lastError"
}

function Invoke-GemmaSearchCommand {
    param([string]$Argument = '')
    $value = $Argument.Trim().ToLowerInvariant()
    if ($value -eq 'on') {
        $script:GoogleSearchGrounding = $true
        Write-Host '[Grounding ON]' -ForegroundColor Green
    } elseif ($value -eq 'off') {
        $script:GoogleSearchGrounding = $false
        Write-Host '[Grounding OFF]' -ForegroundColor Yellow
    } elseif ($value -eq 'status' -or -not $value) {
        $state = if ($script:GoogleSearchGrounding) { 'ON' } else { 'OFF' }
        Write-Host "[Grounding: $state]" -ForegroundColor Cyan
    } else {
        Write-Host 'Usage: .grounding on | .grounding off | .grounding status' -ForegroundColor Yellow
    }
}

function Invoke-GemmaAntigravityStream {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][hashtable]$Headers,
        [Parameter(Mandatory = $true)][byte[]]$BodyBytes
    )
    # Antigravity streaming (verified live against v1internal:streamGenerateContent):
    #   ?alt=sse  -> Content-Type: text/event-stream, "data: {json}" frames
    #   (no alt)  -> Content-Type: application/json, a pretty-printed JSON ARRAY of
    #                GenerateContentResponse chunks separated by commas.
    # Both formats are handled below. Parts arrive with "thought": true marking
    # reasoning tokens (Task 2): rendered live in DarkGray; answer text in Cyan.
    # {response:...}-wrapped chunks are unwrapped transparently.
    # Returns a Gemini-shaped response object:
    #   @{ candidates = @(<merged candidate>); usageMetadata = ...; streamed = $true;
    #      thoughtText = <thought text>; answerText = <answer text> }
    # Throws on HTTP failures so the caller can fall back to blocking (Task 5).
    # NOTE: User-Agent must be set via the .UserAgent property - Headers.Add
    # rejects it and the server then answers 403 PERMISSION_DENIED (#3501).
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    $request = [System.Net.HttpWebRequest]::Create($Url)
    $request.Method = "POST"
    $request.ContentType = "application/json; charset=utf-8"
    $request.Accept = "text/event-stream"
    # Configurable budgets; the old fixed 600 s cap is what killed silent
    # thinking models. 0 (or less) means no limit.
    if ($MIRA_HTTP_RESPONSE_TIMEOUT_SEC -gt 0) {
        $request.Timeout = [int]($MIRA_HTTP_RESPONSE_TIMEOUT_SEC * 1000)
    } else {
        $request.Timeout = [System.Threading.Timeout]::Infinite
    }
    if ($MIRA_HTTP_READ_WRITE_TIMEOUT_SEC -gt 0) {
        $request.ReadWriteTimeout = [int]($MIRA_HTTP_READ_WRITE_TIMEOUT_SEC * 1000)
    }
    $request.KeepAlive = $true
    $request.ContentLength = [long]$BodyBytes.Length
    $request.AllowReadStreamBuffering = $false
    foreach ($key in $Headers.Keys) {
        $headerName = [string]$key
        if ($headerName -ieq 'User-Agent') { continue }
        if ($headerName -ieq 'Accept' -or $headerName -ieq 'Content-Type') { continue }
        try { $request.Headers.Add($headerName, [string]$Headers[$key]) } catch { }
    }
    if ($Headers.ContainsKey('User-Agent')) { $request.UserAgent = [string]$Headers['User-Agent'] }

    $requestStream = $request.GetRequestStream()
    try { $requestStream.Write($BodyBytes, 0, $BodyBytes.Length) } finally { $requestStream.Dispose() }

    $response = $null
    try { $response = $request.GetResponse() }
    catch [System.Net.WebException] {
        $webResp = $null
        try { $webResp = $_.Exception.Response } catch { }
        $statusText = "connection failed"
        $bodyText = ""
        if ($null -ne $webResp) {
            try { $statusText = "HTTP $([int]$webResp.StatusCode) $($webResp.StatusDescription)" } catch { }
            try {
                $errorStream = $webResp.GetResponseStream()
                if ($null -ne $errorStream) {
                    $errorReader = New-Object System.IO.StreamReader($errorStream)
                    $bodyText = $errorReader.ReadToEnd()
                    $errorReader.Dispose()
                }
            } catch { }
            try { $webResp.Close() } catch { }
        }
        if ([string]::IsNullOrWhiteSpace($bodyText)) { $bodyText = [string]$_.Exception.Message }
        if ($bodyText.Length -gt 1500) { $bodyText = $bodyText.Substring(0, 1500) }
        throw "Antigravity stream request failed ($statusText): $bodyText"
    }

    # Shared mutable state for the chunk-processing scriptblock (scriptblocks can't
    # close over function-local variables for mutation, so park them in script scope).
    $script:_agyReason = New-Object System.Text.StringBuilder
    $script:_agyAnswer = New-Object System.Text.StringBuilder
    $script:_agyCalls = New-Object System.Collections.Generic.List[object]
    $script:_agyUsage = $null
    $script:_agyFinish = ''
    $script:_agyGrounding = $null
    $script:_agySig = $null

    $answerBuilder = New-Object System.Text.StringBuilder
    $reasonBuilder = New-Object System.Text.StringBuilder
    $functionCalls = New-Object System.Collections.Generic.List[object]
    $finishReason = ''
    $usage = $null
    $groundingMeta = $null
    $script:_agyPrintedAnswer = $false
    $script:_agyPrintedReason = $false
    $script:_agyThoughtSignature = $null
    $script:_agyLastPartWasThought = $false

    # --- Streaming buffer state (JSON-array fallback mode) ---
    # Without ?alt=sse the endpoint emits a pretty-printed JSON array of chunks.
    # Brace depth (string/escape aware) slices complete objects out of the stream.
    $buffer = New-Object System.Text.StringBuilder
    $depth = 0
    $inString = $false
    $escaped = $false
    # SSE mode state: accumulate "data:" frame payloads until a blank line.
    $eventData = New-Object 'System.Collections.Generic.List[string]'

    # --- Shared chunk processor (works for both SSE and array modes) ---
    $processChunk = {
        param([string]$ChunkJson)
        if ([string]::IsNullOrWhiteSpace($ChunkJson)) { return }
        $ChunkJson = $ChunkJson.Trim()
        if ($ChunkJson -eq '[DONE]') { return }
        try { $chunkObj = $ChunkJson | ConvertFrom-Json } catch { return }
        if ($null -eq $chunkObj) { return }

        # Mid-stream API errors (both bare and {response:...}-wrapped shapes).
        $errObj = $null
        if ($null -ne $chunkObj.PSObject.Properties['error'] -and $null -ne $chunkObj.error) { $errObj = $chunkObj.error }
        elseif ($null -ne $chunkObj.PSObject.Properties['response'] -and $null -ne $chunkObj.response -and $null -ne $chunkObj.response.PSObject.Properties['error'] -and $null -ne $chunkObj.response.error) { $errObj = $chunkObj.response.error }
        if ($null -ne $errObj) {
            $errMessage = [string]$errObj.message
            if ([string]::IsNullOrWhiteSpace($errMessage)) { $errMessage = $ChunkJson }
            if ($errMessage.Length -gt 500) { $errMessage = $errMessage.Substring(0, 500) }
            throw "Antigravity streaming API error: $errMessage"
        }

        # Tolerate both bare GenerateContentResponse chunks and {response:...}-wrapped chunks.
        $genResponse = $chunkObj
        if ($null -ne $chunkObj.PSObject.Properties['response'] -and $null -ne $chunkObj.response) { $genResponse = $chunkObj.response }
        if ($null -ne $genResponse.PSObject.Properties['usageMetadata'] -and $null -ne $genResponse.usageMetadata) { $script:_agyUsage = $genResponse.usageMetadata }
        if ($null -eq $genResponse.candidates -or @($genResponse.candidates).Count -eq 0) { return }
        $candidate = @($genResponse.candidates)[0]
        if ($candidate.PSObject.Properties['finishReason'] -and -not [string]::IsNullOrWhiteSpace([string]$candidate.finishReason)) { $script:_agyFinish = [string]$candidate.finishReason }
        if ($null -ne $candidate.groundingMetadata) { $script:_agyGrounding = $candidate.groundingMetadata }
        if ($null -eq $candidate.content -or $null -eq $candidate.content.parts) { return }

        foreach ($part in @($candidate.content.parts)) {
            if ($null -eq $part) { continue }
            $isThought = $false
            if ($part -is [System.Collections.IDictionary]) { $isThought = ($part.Contains('thought') -and [bool]$part['thought']) }
            elseif ($null -ne $part.PSObject.Properties['thought']) { $isThought = [bool]$part.thought }
            if ($isThought) {
                # --- Reasoning / thinking tokens: live DarkGray render ---
                # Gated by .verbose: Antigravity/Gemini thoughts only render live when
                # verbose is ON (.verbose off hides them; NVIDIA is never gated).
                if ([string]::IsNullOrWhiteSpace([string]$script:_agyThoughtSignature)) {
                    $tsSig = $null
                    if ($part -is [System.Collections.IDictionary]) {
                        if ($part.Contains('thoughtSignature')) { $tsSig = [string]$part['thoughtSignature'] }
                    } elseif ($null -ne $part.PSObject.Properties['thoughtSignature']) { $tsSig = [string]$part.thoughtSignature }
                    if (-not [string]::IsNullOrWhiteSpace($tsSig)) { $script:_agyThoughtSignature = $tsSig }
                }
                if (-not [string]::IsNullOrWhiteSpace([string]$part.text)) {
                    if ([bool]$script:VerboseOutput) { $script:GemmaStreamThoughtRendered = $true; Show-GemmaThoughtTicker -Text ([string]$part.text) }
                    [void]$script:_agyReason.Append([string]$part.text)
                    $script:_agyPrintedReason = $true
                }
            }
            elseif (-not [string]::IsNullOrWhiteSpace([string]$part.text)) {
                Show-GemmaThoughtTicker -Finalize -NewLine
                $script:GemmaStreamAnswerRendered = $true
                if (-not $script:_agyPrintedAnswer) { $script:_agyPrintedAnswer = $true }
                [Console]::ForegroundColor = "Cyan"
                [Console]::Write([string]$part.text)
                [void]$script:_agyAnswer.Append([string]$part.text)
            }
            if ($null -ne $part.PSObject.Properties['functionCall'] -and $null -ne $part.functionCall) {
                Show-GemmaThoughtTicker -Finalize -NewLine
                $fcIn = $part.functionCall
                $sigIn = $null
                if ($null -ne $part.PSObject.Properties['thoughtSignature'] -and -not [string]::IsNullOrWhiteSpace([string]$part.thoughtSignature)) { $sigIn = [string]$part.thoughtSignature }
                $fcRec = @{ id = $null; name = $null; args = $null; signature = $sigIn }
                if ($fcIn -is [System.Collections.IDictionary]) {
                    if ($fcIn.Contains('id')) { $fcRec.id = [string]$fcIn['id'] }
                    if ($fcIn.Contains('name')) { $fcRec.name = [string]$fcIn['name'] }
                    if ($fcIn.Contains('args')) { $fcRec.args = $fcIn['args'] }
                } else {
                    if ($null -ne $fcIn.PSObject.Properties['id']) { $fcRec.id = [string]$fcIn.id }
                    if ($null -ne $fcIn.PSObject.Properties['name']) { $fcRec.name = [string]$fcIn.name }
                    if ($null -ne $fcIn.PSObject.Properties['args']) { $fcRec.args = $fcIn.args }
                }
                [void]$script:_agyCalls.Add($fcRec)
            }
            # (thoughtSignature is captured per functionCall part above)
            $script:_agyLastPartWasThought = $isThought
        }
    }

    try {
        $responseStream = $response.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($responseStream, [System.Text.Encoding]::UTF8)
        $isSseMode = $false
        try { $isSseMode = ($response.ContentType -like 'text/event-stream*') } catch { }

        $streamSpinnerTask = $reader.ReadLineAsync()
        $streamLineWatch = [Diagnostics.Stopwatch]::StartNew()
        $streamSpinnerFrames = @('.  ', '.. ', '...', '   ')
        $streamSpinnerIdx = 0
        $streamSpinnerSw = [Diagnostics.Stopwatch]::StartNew()
        $streamSpinnerActive = $false
        $streamGotLine = $false
        while ($true) {
            while (-not $streamSpinnerTask.IsCompleted) {
                # Budget per line: the first line may take as long as the model
                # needs to start answering; later gaps are idle-silence.
                $lineBudgetSec = if ($streamGotLine) { [int]$MIRA_HTTP_IDLE_TIMEOUT_SEC } else { [int]$MIRA_HTTP_RESPONSE_TIMEOUT_SEC }
                if ($lineBudgetSec -gt 0 -and $streamLineWatch.Elapsed.TotalSeconds -gt $lineBudgetSec) {
                    try { $request.Abort() } catch { }
                    if ($streamSpinnerActive) { Clear-GemmaStreamLine }
                    $budgetPhase = if ($streamGotLine) { 'the stream stayed silent for' } else { 'no response arrived within' }
                    throw ("Stream timeout: {0} {1}s. Raise `$MIRA_HTTP_RESPONSE_TIMEOUT_SEC / `$MIRA_HTTP_IDLE_TIMEOUT_SEC, or set them to 0 for no limit." -f $budgetPhase, $lineBudgetSec)
                }
                if (Test-GemmaCancelKey) {
                    try { $request.Abort() } catch { }
                    if ($streamSpinnerActive) { Clear-GemmaStreamLine }
                    throw 'GEMMA_CANCEL_REQUEST'
                }
                # Repaint on every tick while the first line is still missing. The
                # old code painted once and then froze, so a silent request looked
                # like a dead console instead of a live one.
                if (-not $streamGotLine) {
                    try {
                        [Console]::ForegroundColor = 'DarkGray'
                        [Console]::Write(("`r" + $streamSpinnerFrames[$streamSpinnerIdx % 4] + '  ' + [math]::Round($streamSpinnerSw.Elapsed.TotalSeconds,1) + 's   Ctrl+C to cancel '))
                        [Console]::ResetColor()
                    } catch { }
                    $streamSpinnerActive = $true
                    $streamSpinnerIdx++
                }
                Start-Sleep -Milliseconds ([Math]::Max(50, [int]$MIRA_SPINNER_INTERVAL_MS))
            }
            $line = $streamSpinnerTask.Result
            $streamLineWatch.Restart()
            $streamSpinnerTask = $reader.ReadLineAsync()
            if (-not $streamGotLine) {
                $streamGotLine = $true
                if ($streamSpinnerActive) {
                    try { $w = [Math]::Max(1,[Console]::WindowWidth - 1); [Console]::Write(([string][char]13) + (' ' * $w) + [string][char]13); [Console]::ResetColor() } catch { }
                    $streamSpinnerActive = $false
                }
            }
            if ($null -eq $line) { break }

            if ($isSseMode) {
                # --- Standard SSE: "data: {json}" frames, blank line = event end ---
                if ($line.Length -eq 0) {
                    if ($eventData.Count -eq 0) { continue }
                    $eventJson = [string]::Join("`n", $eventData.ToArray())
                    $eventData.Clear()
                    & $processChunk $eventJson
                    continue
                }
                if ($line.StartsWith(':')) { continue }   # SSE comment / keep-alive
                if ($line.StartsWith('data:')) { [void]$eventData.Add($line.Substring(5).TrimStart()); continue }
                continue
            }

            # --- JSON-array fallback mode ---
            $trimmed = $line.Trim()
            if ($trimmed.Length -eq 0) { continue }
            if ($trimmed -eq '[' -and $depth -eq 0) { continue }   # outer array opener only
            if ($depth -eq 0) { [void]$buffer.Clear() }
            [void]$buffer.Append($line)
            [void]$buffer.Append("`n")
            foreach ($ch in $trimmed.ToCharArray()) {
                if ($escaped) { $escaped = $false; continue }
                if ($ch -eq '\') { if ($inString) { $escaped = $true }; continue }
                if ($ch -eq '"') { $inString = -not $inString; continue }
                if ($inString) { continue }
                if ($ch -eq '{') { $depth++ }
                elseif ($ch -eq '}') { $depth-- }
            }
            if ($depth -le 0 -and $buffer.Length -gt 0) {
                $depth = 0
                $chunkJson = $buffer.ToString().Trim().TrimEnd(',').Trim()
                [void]$buffer.Clear()
                if ($chunkJson.Length -lt 2) { continue }
                & $processChunk $chunkJson
            }
        }
        # Flush a trailing SSE event that lacked its blank line.
        if ($isSseMode -and $eventData.Count -gt 0) {
            $eventJson = [string]::Join("`n", $eventData.ToArray())
            $eventData.Clear()
            & $processChunk $eventJson
        }
        if ($streamSpinnerActive) {
            try { $w = [Math]::Max(1,[Console]::WindowWidth - 1); [Console]::Write(([string][char]13) + (' ' * $w) + [string][char]13); [Console]::ResetColor() } catch { }
            $streamSpinnerActive = $false
        }
        $reader.Dispose()
    } finally {
        # Disposing the reader first lets a pending ReadLineAsync task fault
        # immediately instead of lingering after an Abort().
        try { $reader.Dispose() } catch { }
        try { $response.Close() } catch { }
    }

    Show-GemmaThoughtTicker -Finalize -NewLine

    $reasonText = $script:_agyReason.ToString()
    if ($reasonText -match '(?is)^\s*<think>(.*)</think>\s*$') { $reasonText = $Matches[1] }
    $answerText = $script:_agyAnswer.ToString()

    $parts = New-Object System.Collections.Generic.List[object]
    if ($reasonText) {
        $thoughtPart = @{ text = $reasonText; thought = $true }
        # AGE-J11: Gemini 3 expects the thinking signature to come back with the
        # thought it belongs to, otherwise the reasoning chain is silently reset.
        if (-not [string]::IsNullOrWhiteSpace([string]$script:_agyThoughtSignature)) { $thoughtPart.thoughtSignature = [string]$script:_agyThoughtSignature }
        [void]$parts.Add($thoughtPart)
    }
    if ($answerText) { [void]$parts.Add(@{ text = $answerText }) }
    foreach ($fcRec in $script:_agyCalls) {
        $fcOut = @{}
        if (-not [string]::IsNullOrWhiteSpace([string]$fcRec.id)) { $fcOut.id = [string]$fcRec.id }
        if (-not [string]::IsNullOrWhiteSpace([string]$fcRec.name)) { $fcOut.name = [string]$fcRec.name }
        if ($null -ne $fcRec.args) { $fcOut.args = $fcRec.args }
        $fcPart = @{ functionCall = $fcOut }
        if (-not [string]::IsNullOrWhiteSpace([string]$fcRec.signature)) { $fcPart.thoughtSignature = [string]$fcRec.signature }
        [void]$parts.Add($fcPart)
    }

    $candidateOut = [pscustomobject]@{
        content      = [pscustomobject]@{ role = 'model'; parts = @($parts.ToArray()) }
        finishReason = $(if ($script:_agyFinish) { $script:_agyFinish.ToUpperInvariant() } else { 'STOP' })
    }
    if ($script:_agyGrounding) { $candidateOut | Add-Member -NotePropertyName groundingMetadata -NotePropertyValue $script:_agyGrounding }
    # thoughtSignature now travels on each functionCall part (Gemini 3 requirement)

    return [pscustomobject]@{
        candidates    = @($candidateOut)
        usageMetadata = $script:_agyUsage
        streamed      = $true
        thoughtText   = $reasonText
        answerText    = $answerText
    }
}
function Invoke-GemmaAntigravityRequest {
    param([System.Collections.IDictionary]$Payload, [string]$Model = $script:MODEL)
    $token = Get-AntigravityAccessToken
    $project = Get-AntigravityProject
    $Payload.systemInstruction.role = 'user'
    if ($Payload.Contains('safetySettings')) { [void]$Payload.Remove('safetySettings') }
    $requestId = 'agent-' + [guid]::NewGuid().ToString('N')
    $envelope = @{ project = $project; requestId = $requestId; request = $Payload; model = $Model; userAgent = 'antigravity'; requestType = 'agent' }
    return Invoke-AntigravityPost -Method 'generateContent' -Body $envelope -AccessToken $token
}


function Invoke-GemmaWebSearch {
    param([string]$Query)
    if (-not (Test-Path -LiteralPath (Get-AntigravityTokenPath))) { throw 'Web search requires Antigravity OAuth. Run .auth login.' }
    if ([string]::IsNullOrWhiteSpace($Query)) { throw 'web_search requires a non-empty query.' }

    # Antigravity grounds natively with its own selected chat model. Other
    # providers (gemini API, no free-tier grounding) delegate to the search model.
    $searchModel = if ($script:Provider -eq 'antigravity') { $script:MODEL } else { $MIRA_SEARCH_MODEL }
    $payload = @{
        systemInstruction = @{ role = 'user'; parts = @(@{ text = 'You are a web research tool. Use Google Search to investigate the supplied query. Return a concise factual research brief, preserve uncertainty and dates, and include source-specific details. Do not invent sources or claim to have searched unless grounding metadata is returned.' }) }
        contents = @(@{ role = 'user'; parts = @(@{ text = "Search the web for this exact request. Return a concise factual research brief grounded in the search results. Request: $Query" }) })
        tools = @(@{ googleSearch = @{} })
        toolConfig = @{ includeServerSideToolInvocations = $true }
    }
    $searchCall = Invoke-GemmaAntigravitySearchRequest -Payload $payload -Model $searchModel
    $result = $searchCall.result
    $searchModel = [string]$searchCall.model
    if ($null -eq $result.response -or $null -eq $result.response.candidates -or $result.response.candidates.Count -eq 0) { throw "Google Search returned no candidates from model '$searchModel'." }
    $candidate = $result.response.candidates[0]
    $metadata = $candidate.groundingMetadata
    if ($null -eq $metadata -or (@($metadata.webSearchQueries).Count -eq 0 -and @($metadata.groundingChunks).Count -eq 0)) {
        throw "Model '$searchModel' returned no Google Search grounding metadata. No ungrounded text will be presented as search results."
    }

    $parts = @($candidate.content.parts | Where-Object { $_.text -and -not $_.thought } | ForEach-Object { [string]$_.text.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $sources = New-Object System.Collections.Generic.List[string]
    $sourceUris = @{}
    foreach ($chunk in @($metadata.groundingChunks)) {
        if ($chunk.web -and $chunk.web.uri) {
            $uri = [string]$chunk.web.uri
            if (-not $sourceUris.ContainsKey($uri)) {
                $sourceUris[$uri] = $true
                $title = if ($chunk.web.title) { [string]$chunk.web.title } else { $uri }
                [void]$sources.Add(('- ' + $title + ' — ' + $uri))
            }
        }
    }
    $queries = @($metadata.webSearchQueries | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { '- ' + [string]$_ })
    $research = [string]::Join("`n`n",$parts)
    if ($queries.Count -gt 0) { if ($research) { $research += "`n`n" }; $research += "Google Search queries:`n" + [string]::Join("`n",$queries) }
    if ($sources.Count -gt 0) { if ($research) { $research += "`n`n" }; $research += "Google Search sources:`n" + [string]::Join("`n",$sources) }
    if ([string]::IsNullOrWhiteSpace($research)) { throw "Model '$searchModel' returned grounding metadata but no readable research or sources." }
    if ($research.Length -gt $MIRA_MAX_SEARCH_OUTPUT_CHARS) { $research = $research.Substring(0,$MIRA_MAX_SEARCH_OUTPUT_CHARS) + "`n[Search results truncated]" }
    return @{ query=$Query; research=$research; sources=@($sources); search_queries=@($metadata.webSearchQueries); search_model=$searchModel }
}
