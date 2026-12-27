# ==============================================================================
# 35 CONTEXT (split out of gemma-lite.ps1, ENG-J2)
# ==============================================================================


# ==============================================================================
# MEDIA (IMAGE) CONTEXT ECONOMY
# Inline images are kept only for the newest budget-worth per request; older
# ones become a short text note (opencode boundMedia pattern). Nothing is ever
# written to disk. $Contents (and .exportsession) keep full fidelity; only the
# request payload is trimmed.
# ==============================================================================
function Get-GemmaMediaBase64Length {
    param([object]$InlineData)
    if ($null -eq $InlineData) { return 0 }
    $data = $InlineData.data
    if ($null -eq $data) { return 0 }
    return ([string]$data).Length
}

function New-GemmaMediaStubText {
    param([string]$Label, [int]$Bytes, [string]$Note)
    $sizeKb = [Math]::Round($Bytes / 1KB)
    return "[Image: $Label, $sizeKb KB. $Note It is not re-sent inline to save context. Ask the user to attach it again or re-run the capture tool if you need to see it once more.]"
}

function ConvertTo-GemmaInlineImagePart {
    # Attach image bytes as-is (no re-encode, no quality settings).
    param([byte[]]$Bytes, [string]$MimeType = 'image/png')
    if (-not $MimeType) { $MimeType = 'image/png' }
    return @{ inline_data = @{ mime_type = $MimeType; data = [Convert]::ToBase64String($Bytes) } }
}
function ConvertTo-GemmaRequestContents {
    # Request-time image bounding (opencode boundMedia pattern): only images
    # attached in the CURRENT turn are sent inline; images from older turns are
    # replaced by text stubs in the request copy. $Contents keeps full fidelity
    # for .exportsession; only the payload is trimmed. This prevents a single
    # screenshot from being re-sent on every subsequent round and turn.
    param([object]$ContentsObject, [int]$CurrentTurnStart = 0)
    $imageParts = New-Object System.Collections.Generic.List[object]
    $turnIndex = 0
    foreach ($turn in @($ContentsObject)) {
        if ($turnIndex -ge $CurrentTurnStart) {
            foreach ($part in @($turn.parts)) {
                if ($null -ne $part -and $null -ne $part.inline_data) {
                    $size = Get-GemmaMediaBase64Length -InlineData $part.inline_data
                    [void]$imageParts.Add(@{ turnIndex = $turnIndex; part = $part; size = $size })
                }
            }
        }
        $turnIndex++
    }
    if ($imageParts.Count -eq 0) { return $ContentsObject }

    # SESS-J5: identical images (the same screenshot of an unchanged window, or a
    # file attached twice) are stubbed after their newest occurrence.
    $dupDrop = @{}
    if ([bool]$MIRA_MEDIA_DEDUPE -and $imageParts.Count -gt 1) {
        try {
            $sha = [System.Security.Cryptography.SHA256]::Create()
            try {
                $seen = @{}
                for ($di = $imageParts.Count - 1; $di -ge 0; $di--) {
                    $data = ''
                    try { $data = [string]$imageParts[$di].part.inline_data.data } catch { $data = '' }
                    if ([string]::IsNullOrEmpty($data)) { continue }
                    $bytes = [Text.Encoding]::UTF8.GetBytes($data)
                    $hash = [BitConverter]::ToString($sha.ComputeHash($bytes))
                    if ($seen.ContainsKey($hash)) { $dupDrop[$di] = $true } else { $seen[$hash] = $true }
                }
            } finally { $sha.Dispose() }
        } catch { $dupDrop = @{} }
    }

    # Bound the current-turn images by the same trigger/target/count budgets.
    $trigger = [int]$MIRA_MEDIA_TRIGGER_BYTES
    $target = [int]$MIRA_MEDIA_TARGET_BYTES
    $maxCount = [int]$MIRA_MEDIA_MAX_COUNT
    $total = 0
    foreach ($ip in $imageParts) { $total += [int]$ip.size }
    $cut = 0; $kept = 0
    if ($total -gt $trigger -or $imageParts.Count -gt $maxCount) {
        for ($i = 0; $i -lt $imageParts.Count; $i++) {
            $kept += [int]$imageParts[$i].size
            if ($kept -le $trigger -and ($i + 1 - $cut) -le $maxCount) { continue }
            while ($kept -gt $target -or ($i + 1 - $cut) -gt $maxCount) {
                if ($cut -gt $i) { break }
                $kept -= [int]$imageParts[$cut].size
                $cut++
            }
        }
    }

    # Stub every image NOT in the kept current-turn set (older turns + budget cut).
    $keptSet = @{}
    for ($i = $cut; $i -lt $imageParts.Count; $i++) {
        if ($dupDrop.ContainsKey($i)) { continue }
        $keptSet[$i] = $true
    }
    $newContents = New-Object System.Collections.Generic.List[object]
    $imgIdx = 0
    $turnIdx = 0
    foreach ($turn in @($ContentsObject)) {
        $inCurrent = ($turnIdx -ge $CurrentTurnStart)
        $parts = @($turn.parts)
        $changed = $false
        $newParts = New-Object System.Collections.Generic.List[object]
        foreach ($part in $parts) {
            if ($null -ne $part -and $null -ne $part.inline_data) {
                $isKept = $false
                if ($inCurrent) { $isKept = [bool]$keptSet[$imgIdx]; $imgIdx++ }
                if (-not $isKept) {
                    $bytes = Get-GemmaMediaBase64Length -InlineData $part.inline_data
                    [void]$newParts.Add(@{ text = (New-GemmaMediaStubText -Label 'image from an earlier step' -Bytes $bytes -Note 'Not re-sent to save context.') })
                    $changed = $true
                    continue
                }
            }
            [void]$newParts.Add($part)
        }
        if ($changed) { $newContents.Add(@{ role = $turn.role; parts = @($newParts.ToArray()) }) }
        else { $newContents.Add($turn) }
        $turnIdx++
    }
    return @($newContents.ToArray())
}

function Remove-GemmaConsumedImages {
    # Once a turn's final answer is produced, the model has already seen every
    # inline image attached earlier in that turn. Replace those image parts with
    # lightweight text stubs in $Contents so their base64 is never re-sent on
    # later turns. This is the primary defense against screenshot token burn.
    param([Parameter(Mandatory = $true)][System.Collections.ArrayList]$History, [int]$FromIndex = 0)
    $dropped = 0
    $droppedBytes = 0
    for ($i = $FromIndex; $i -lt $History.Count; $i++) {
        $turn = $History[$i]
        if ($null -eq $turn -or $null -eq $turn.parts) { continue }
        $parts = @($turn.parts)
        $changed = $false
        $newParts = New-Object System.Collections.Generic.List[object]
        foreach ($part in $parts) {
            if ($null -ne $part -and $null -ne $part.inline_data) {
                $bytes = Get-GemmaMediaBase64Length -InlineData $part.inline_data
                $droppedBytes += $bytes
                [void]$newParts.Add(@{ text = (New-GemmaMediaStubText -Label 'image already analyzed' -Bytes $bytes -Note 'This image was already analyzed in an earlier step.') })
                $changed = $true
                $dropped++
                continue
            }
            [void]$newParts.Add($part)
        }
        if ($changed) {
            $History[$i] = @{ role = $turn.role; parts = @($newParts.ToArray()) }
        }
    }
    return $dropped
}

function ConvertTo-GemmaBoundedContents {
    param([object]$ContentsObject)
    $trigger = [int]$MIRA_MEDIA_TRIGGER_BYTES
    $target = [int]$MIRA_MEDIA_TARGET_BYTES
    $maxCount = [int]$MIRA_MEDIA_MAX_COUNT
    $imageParts = New-Object System.Collections.Generic.List[object]
    foreach ($turn in @($ContentsObject)) {
        foreach ($part in @($turn.parts)) {
            if ($null -ne $part -and $null -ne $part.inline_data) {
                $size = Get-GemmaMediaBase64Length -InlineData $part.inline_data
                [void]$imageParts.Add(@{ turn = $turn; part = $part; size = $size })
            }
        }
    }
    if ($imageParts.Count -eq 0) { return $ContentsObject }
    $total = 0
    foreach ($ip in $imageParts) { $total += [int]$ip.size }
    if ($total -le $trigger -and $imageParts.Count -le $maxCount) { return $ContentsObject }
    $cut = 0; $kept = 0
    for ($i = 0; $i -lt $imageParts.Count; $i++) {
        $kept += [int]$imageParts[$i].size
        if ($kept -le $trigger -and ($i + 1 - $cut) -le $maxCount) { continue }
        while ($kept -gt $target -or ($i + 1 - $cut) -gt $maxCount) {
            if ($cut -gt $i) { break }
            $kept -= [int]$imageParts[$cut].size
            $cut++
        }
    }
    if ($cut -eq 0) { return $ContentsObject }
    $newContents = New-Object System.Collections.Generic.List[object]
    $idx = 0
    foreach ($turn in @($ContentsObject)) {
        $parts = @($turn.parts)
        $changed = $false
        $newParts = New-Object System.Collections.Generic.List[object]
        foreach ($part in $parts) {
            if ($null -ne $part -and $null -ne $part.inline_data -and $idx -lt $cut) {
                $idx++
                $bytes = Get-GemmaMediaBase64Length -InlineData $part.inline_data
                [void]$newParts.Add(@{ text = (New-GemmaMediaStubText -Label 'attached image' -Bytes $bytes -Note 'Removed from this request to reduce size.') })
                $changed = $true
                continue
            }
            [void]$newParts.Add($part)
        }
        if ($changed) { $newContents.Add(@{ role = $turn.role; parts = @($newParts.ToArray()) }) }
        else { $newContents.Add($turn) }
    }
    return @($newContents.ToArray())
}

function ConvertTo-GemmaBoundedToolOutputs {
    # Request-time tool-output bounding: the newest tool results are sent
    # verbatim; older ones are truncated to a small stub in the request copy.
    # The shared history is never mutated - only the request projection.
    param([object]$ContentsObject)
    $keepCount = [int]$MIRA_TOOL_OUTPUT_KEEP_COUNT
    $keepChars = [int]$MIRA_TOOL_OUTPUT_KEEP_CHARS
    if ($keepCount -lt 0) { $keepCount = 0 }
    if ($keepChars -lt 200) { $keepChars = 200 }

    $total = 0
    foreach ($turn in @($ContentsObject)) {
        if ($null -eq $turn) { continue }
        foreach ($part in @($turn.parts)) {
            if ($null -ne $part -and $null -ne $part.functionResponse) { $total++ }
        }
    }
    if ($total -le $keepCount) { return $ContentsObject }
    # Keep the NEWEST $keepCount responses verbatim; truncate everything older.
    $cutFrom = $total - $keepCount

    $newContents = New-Object System.Collections.Generic.List[object]
    $seen = 0
    $changed = $false
    foreach ($turn in @($ContentsObject)) {
        if ($null -eq $turn) { $newContents.Add($turn); continue }
        $parts = @($turn.parts)
        $turnChanged = $false
        $newParts = New-Object System.Collections.Generic.List[object]
        foreach ($part in $parts) {
            $truncate = $false
            $longField = $null
            if ($null -ne $part -and $null -ne $part.functionResponse) {
                if ($seen -lt $cutFrom) {
                    $resp = $part.functionResponse.response
                    if ($resp -is [System.Collections.IDictionary]) {
                        foreach ($key in @('output','result','error','research','chunk')) {
                            if ($resp.Contains($key)) {
                                $val = [string]$resp[$key]
                                if ($val.Length -gt $keepChars) { $truncate = $true; $longField = $key; break }
                            }
                        }
                    }
                }
                $seen++
            }
            if ($truncate) {
                $resp = $part.functionResponse.response
                $text = [string]$resp[$longField]
                $omitted = $text.Length - $keepChars
                $stub = $text.Substring(0, $keepChars) + ('{0}[...older tool output truncated to save context: {1} chars omitted. Re-run the tool if the full output is needed.]' -f [Environment]::NewLine, $omitted)
                $newResp = @{}
                foreach ($key in @($resp.Keys)) { $newResp[$key] = $resp[$key] }
                $newResp[$longField] = $stub
                $fr = @{ name = $part.functionResponse.name; response = $newResp }
                if ($null -ne $part.functionResponse.id -and -not [string]::IsNullOrEmpty([string]$part.functionResponse.id)) { $fr.id = [string]$part.functionResponse.id }
                [void]$newParts.Add(@{ functionResponse = $fr })
                $turnChanged = $true
                $changed = $true
            }
            else {
                [void]$newParts.Add($part)
            }
        }
        if ($turnChanged) { $newContents.Add(@{ role = $turn.role; parts = @($newParts.ToArray()) }) }
        else { $newContents.Add($turn) }
    }
    if (-not $changed) { return $ContentsObject }
    return @($newContents.ToArray())
}

function Build-GeminiPayload {
    param(
        [object]$SystemInstruction,
        [object]$Contents,
        [int]$CurrentTurnStart = 0
    )

    # Request-time tool-output bounding: older tool results become stubs.
    $Contents = @(ConvertTo-GemmaBoundedToolOutputs -ContentsObject @($Contents))

    # Request-time image bounding: only current-turn images are sent inline.
    $boundedContents = ConvertTo-GemmaRequestContents -ContentsObject $Contents -CurrentTurnStart $CurrentTurnStart
    if ($boundedContents -isnot [object[]] -and $boundedContents -isnot [System.Array]) {
        $boundedContents = ConvertTo-GemmaBoundedContents -ContentsObject $boundedContents
    }

    $payload = [ordered]@{
        systemInstruction = $SystemInstruction
        contents          = $boundedContents
    }

    if ($null -ne $GeminiTools) {
        $payload.tools = $GeminiTools
    }

    if ($null -ne $GeminiToolConfig) {
        $payload.toolConfig = $GeminiToolConfig
    }

    if ($null -ne $GeminiSafetySettings) {
        $payload.safetySettings = $GeminiSafetySettings
    }

    if ($null -ne $GeminiGenerationConfig) {
        $payload.generationConfig = $GeminiGenerationConfig
    }

    # Gemini 3 uses thinkingLevel; Gemini 2.5 uses thinkingBudget.
    # This payload is shared by Gemini Developer API and Antigravity OAuth.
    if ($script:MODEL -match '(?i)gemini[-.]?3') {
        if ($null -eq $payload.generationConfig) { $payload.generationConfig = @{} }
        $level = switch ($script:Effort) {
            'max' { 'HIGH' }
            'xhigh' { 'HIGH' }
            'off' { 'NONE' }
            default { $script:Effort.ToUpperInvariant() }
        }
        $payload.generationConfig.thinkingConfig = @{ thinkingLevel = $level; includeThoughts = $true }
    } elseif ($script:MODEL -match '(?i)gemini[-.]?2.5') {
        if ($null -eq $payload.generationConfig) { $payload.generationConfig = @{} }
        $thinkingBudget = switch ($script:Effort) {
            'off' { 0 }
            'low' { 1024 }
            'medium' { 8192 }
            'high' { 24576 }
            'xhigh' { 24576 }
            'max' { 24576 }
        }
        $payload.generationConfig.thinkingConfig = @{ thinkingBudget = $thinkingBudget; includeThoughts = $true }
    }

    if (-not [string]::IsNullOrWhiteSpace($GeminiCachedContent)) {
        $payload.cachedContent = $GeminiCachedContent
    }

    return $payload
}

function Invoke-GemmaFallbackWebSearch {
    param([string]$Query)
    # Fallback search engine used when Google Search grounding is OFF.
    # No OAuth required; scrapes Bing results and unwraps redirect URLs.
    if ([string]::IsNullOrWhiteSpace($Query)) { throw 'web_search requires a non-empty query.' }
    $encoded = [uri]::EscapeDataString($Query)
    $url = "https://www.bing.com/search?q=$encoded&count=10"
    $resp = Invoke-RestMethod -Uri $url -Method Get -UserAgent 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36' -TimeoutSec 30
    $html = [string]$resp
    $results = New-Object System.Collections.Generic.List[string]
    foreach ($b in [regex]::Matches($html, '(?s)<li class="b_algo".*?</li>')) {
        $a = [regex]::Match($b.Value, '<a[^>]+href="(http[^"]+)"[^>]*>(.*?)</a>')
        if (-not $a.Success) { continue }
        $href = [net.WebUtility]::HtmlDecode($a.Groups[1].Value)
        # Bing wraps real URLs in a /ck/a redirect with u=a1<base64url> param.
        if ($href -match '[?&]u=a1([^&]+)') {
            $b64 = $matches[1].Replace('-','+').Replace('_','/')
            switch ($b64.Length % 4) { 2 { $b64 += '==' } 3 { $b64 += '=' } }
            try { $href = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64)) } catch {}
        }
        $title = [net.WebUtility]::HtmlDecode(([regex]::Replace($a.Groups[2].Value,'<[^>]+>','')).Trim())
        $title = [regex]::Replace($title,'\s+',' ')
        if ($title -and $href -match '^https?://' -and $results.Count -lt 8) {
            [void]$results.Add("- $title`n  $href")
        }
    }
    if ($results.Count -eq 0) { throw 'Fallback search engine returned no parseable results (possibly blocked or rate-limited).' }
    $research = "Web search results from the fallback engine (Google Search grounding is OFF):`n" + [string]::Join("`n",$results)
    if ($research.Length -gt $MIRA_MAX_SEARCH_OUTPUT_CHARS) { $research = $research.Substring(0,$MIRA_MAX_SEARCH_OUTPUT_CHARS) + "`n[Search results truncated]" }
    return @{ query=$Query; research=$research; sources=@(); search_queries=@($Query); search_model='bing-fallback' }
}
# ============================================================
# TOOL OUTPUT MEMORY (opencode/pi-style offload)
# Large tool outputs are written to disk; only a compact summary
# stays in the conversation so the session does not exhaust the
# model context. The model can retrieve full output with
# get_tool_output using the returned memory id.
# ============================================================
$script:ToolMemory = @{}
$script:ToolMemoryCounter = 0

function Save-GemmaToolOutput {
    param([string]$Name, [string]$Output)
    if (-not $Output) { return $null }
    $bytes = [Text.Encoding]::UTF8.GetByteCount($Output)
    if ($bytes -le $MIRA_TOOL_MEMORY_MAX_BYTES) { return $null }
    try {
        if (-not (Test-Path -LiteralPath $MIRA_TOOL_MEMORY_DIR)) {
            [void](New-Item -ItemType Directory -Path $MIRA_TOOL_MEMORY_DIR -Force)
        }
        $script:ToolMemoryCounter++
        $id = 'tm_' + $script:ToolMemoryCounter + '_' + (Get-Date -Format 'yyMMddHHmmss')
        $file = Join-Path $MIRA_TOOL_MEMORY_DIR ($id + '_' + $Name + '.txt')
        [IO.File]::WriteAllText($file, $Output, [Text.UTF8Encoding]::new($false))
        $script:ToolMemory[$id] = @{ name=$Name; file=$file; bytes=$bytes; created=(Get-Date) }
        # Prune memory entries older than 24h
        foreach ($key in @($script:ToolMemory.Keys)) {
            if (((Get-Date) - $script:ToolMemory[$key].created).TotalHours -gt 24) {
                try { Remove-Item -LiteralPath $script:ToolMemory[$key].file -Force -ErrorAction SilentlyContinue } catch {}
                $script:ToolMemory.Remove($key)
            }
        }
        $keptHead = 4000
        $keptTail = 2000
        $head = $Output.Substring(0, [Math]::Min($keptHead, $Output.Length))
        $tail = if ($Output.Length -gt ($keptHead + $keptTail)) { $Output.Substring($Output.Length - $keptTail) } else { '' }
        $summary = "[Tool output too large for context ($bytes bytes). Full output saved to tool memory id '$id'.]`n" +
            "--- first $keptHead chars ---`n$head`n" +
            $(if ($tail) { "`n--- last $keptTail chars ---`n$tail" } else { '' }) +
            "`n`nUse get_tool_output with id '$id' to read a specific range of the full output."
        Write-Host "[Tool memory] $Name output ($([math]::Round($bytes/1KB)) KB) offloaded as '$id'" -ForegroundColor DarkCyan
        return $summary
    } catch {
        Write-Host "[Tool memory] offload failed: $($_.Exception.Message)" -ForegroundColor Yellow
        return $null
    }
}

function Get-GemmaToolOutput {
    param([string]$Id, [int]$Start = 0, [int]$Length = 16000)
    $entry = $null
    foreach ($key in $script:ToolMemory.Keys) { if ($key -eq $Id) { $entry = $script:ToolMemory[$key]; break } }
    if ($null -eq $entry) { return @{ error = "Unknown tool memory id '$Id'. Use a previous id from a '[Tool output too large...]' summary." } }
    if (-not (Test-Path -LiteralPath $entry.file)) { return @{ error = "Tool memory file for '$Id' no longer exists." } }
    $full = [IO.File]::ReadAllText($entry.file)
    if ($Start -lt 0) { $Start = 0 }
    if ($Start -ge $full.Length) { return @{ id=$Id; name=$entry.name; total_chars=$full.Length; chunk='' } }
    $take = [Math]::Min($Length, $full.Length - $Start)
    $chunk = $full.Substring($Start, $take)
    return @{ id=$Id; name=$entry.name; total_chars=$full.Length; start=$Start; length=$take; more=($Start+$take -lt $full.Length); chunk=$chunk }
}

# AGE-J3: retention is measured in estimated tokens, not in message count, so a
# turn with three huge tool results cannot crowd out the last ten small ones.
# ~4 characters per token, the same estimate the budget check already uses.
function Get-GemmaTurnTokenEstimate {
    param($Turn)
    if ($null -eq $Turn) { return 0 }
    $chars = 0
    foreach ($part in @($Turn.parts)) {
        if ($null -eq $part) { continue }
        try {
            if ($null -ne $part.text) { $chars += ([string]$part.text).Length }
            if ($null -ne $part.functionCall) { $chars += ([string]($part.functionCall.args | ConvertTo-Json -Depth 10 -Compress)).Length }
            if ($null -ne $part.functionResponse) { $chars += ([string]($part.functionResponse.response | ConvertTo-Json -Depth 10 -Compress)).Length }
            if ($null -ne $part.inline_data) { $chars += 64 }
        } catch { $chars += 32 }
    }
    return [int]($chars / 4.0)
}

# How many turns from the end fit in the keep budget (always at least $MinTurns).
function Get-GemmaRecentTurnCount {
    param([int]$KeepTokens, [int]$MinTurns = 2)
    $count = 0
    $used = 0
    for ($i = $Contents.Count - 1; $i -ge 0; $i--) {
        $cost = Get-GemmaTurnTokenEstimate -Turn $Contents[$i]
        if ($count -ge $MinTurns -and ($used + $cost) -gt $KeepTokens) { break }
        $used += $cost
        $count++
        if ($used -gt ($KeepTokens * 4)) { break }
    }
    if ($count -lt $MinTurns) { $count = [Math]::Min($Contents.Count, $MinTurns) }
    return $count
}

function Invoke-GemmaContextCompaction {
    param([int]$KeepRecentTurns = 0, [int]$KeepTokens = 0)
    # Replace large functionResponse payloads in OLD turns with short stubs.
    # User/model text turns are kept. Returns number of turns compacted.
    # AGE-J3: retention is token-based by default; -KeepRecentTurns still works when
    # passed explicitly (it is the floor, not the rule).
    if ($KeepTokens -le 0) { $KeepTokens = [int]$MIRA_COMPACTION_KEEP_TOKENS }
    $recentTurns = Get-GemmaRecentTurnCount -KeepTokens $KeepTokens -MinTurns ([Math]::Max(2, $KeepRecentTurns))
    $compacted = 0
    $limit = $Contents.Count - $recentTurns
    if ($limit -lt 1) { return 0 }
    for ($i = 0; $i -lt $limit; $i++) {
        $turn = $Contents[$i]
        if ($null -eq $turn -or $turn.role -ne 'user') { continue }
        $parts = @($turn.parts)
        $changed = $false
        for ($p = 0; $p -lt $parts.Count; $p++) {
            $fr = $null
            if ($parts[$p] -is [System.Collections.IDictionary] -and $parts[$p].Contains('functionResponse')) { $fr = $parts[$p].functionResponse }
            elseif ($parts[$p].PSObject.Properties['functionResponse']) { $fr = $parts[$p].functionResponse }
            if ($null -eq $fr) { continue }
            $json = $null
            try { $json = $fr.response | ConvertTo-Json -Depth 20 -Compress } catch { $json = '' }
            if ($json -and $json.Length -gt [int]$MIRA_COMPACTION_STUB_MIN_CHARS) {
                $name = [string]$fr.name
                # Keep the protobuf-valid shape: functionResponse.response must be a
                # Struct with only known fields. Replacing it with {status,note} made
                # Google reject the whole request (HTTP 400 unknown field "status").
                # Put the note under a single "output" key instead, preserving name/id.
                $noteText = "Output of tool '$name' was pruned from context to stay within the token budget. Ask for the command to be re-run if you need the data again."
                $stubResponse = @{ output = $noteText }
                if ($parts[$p] -is [System.Collections.IDictionary] -and $parts[$p].Contains('functionResponse')) {
                    $frObj = $parts[$p].functionResponse
                    if ($frObj -is [System.Collections.IDictionary]) { $frObj['response'] = $stubResponse }
                    else { $frObj.response = $stubResponse }
                    $parts[$p].functionResponse = $frObj
                } else {
                    $stubFr = @{ name = $name; response = $stubResponse }
                    if ($null -ne $fr.id -and -not [string]::IsNullOrEmpty([string]$fr.id)) { $stubFr.id = [string]$fr.id }
                    $parts[$p] = @{ functionResponse = $stubFr }
                }
                $changed = $true
            }
        }
        if ($changed) {
            $Contents[$i] = @{ role = 'user'; parts = $parts }
            $compacted++
        }
    }
    return $compacted
}
function Rollback-MiraTurn {
    param(
        [System.Collections.ArrayList]$History,
        [int]$StartCount
    )

    while ($History.Count -gt $StartCount) {
        $History.RemoveAt($History.Count - 1)
    }
}

function Invoke-GemmaHistoryTrim {
    # Emergency valve for runaway sessions: drop the OLDEST turns until the
    # estimated prompt fits the budget. Whole turns are removed so
    # functionCall/functionResponse pairing is never broken. Returns the number
    # of turns dropped. Used by the proactive budget check and the 400 recovery.
    param(
        [System.Collections.ArrayList]$History,
        [int]$BudgetTokens,
        [int]$KeepRecentTurns = 4
    )
    if ($History.Count -le $KeepRecentTurns + 1) { return 0 }
    $estimate = 0
    foreach ($turn in $History) {
        if ($null -eq $turn -or $null -eq $turn.parts) { continue }
        foreach ($part in @($turn.parts)) {
            if ($null -eq $part) { continue }
            if ($null -ne $part.text) { $estimate += ([string]$part.text).Length }
            if ($null -ne $part.functionCall) {
                try { $estimate += ([string]($part.functionCall.args | ConvertTo-Json -Depth 20 -Compress)).Length } catch { $estimate += 64 }
            }
            if ($null -ne $part.functionResponse) {
                try { $estimate += ([string]($part.functionResponse.response | ConvertTo-Json -Depth 20 -Compress)).Length } catch { $estimate += 64 }
            }
            if ($null -ne $part.inline_data) { $estimate += (Get-GemmaMediaBase64Length -InlineData $part.inline_data) }
        }
    }
    $estimateTokens = [int]($estimate / 4.0)
    $dropped = 0
    while ($estimateTokens -gt $BudgetTokens -and $History.Count -gt $KeepRecentTurns) {
        $oldest = $History[0]
        $oldestChars = 0
        if ($null -ne $oldest -and $null -ne $oldest.parts) {
            foreach ($part in @($oldest.parts)) {
                if ($null -eq $part) { continue }
                if ($null -ne $part.text) { $oldestChars += ([string]$part.text).Length }
                if ($null -ne $part.functionCall) {
                    try { $oldestChars += ([string]($part.functionCall.args | ConvertTo-Json -Depth 20 -Compress)).Length } catch { $oldestChars += 64 }
                }
                if ($null -ne $part.functionResponse) {
                    try { $oldestChars += ([string]($part.functionResponse.response | ConvertTo-Json -Depth 20 -Compress)).Length } catch { $oldestChars += 64 }
                }
                if ($null -ne $part.inline_data) { $oldestChars += (Get-GemmaMediaBase64Length -InlineData $part.inline_data) }
            }
        }
        $History.RemoveAt(0)
        $estimateTokens = [Math]::Max(0, $estimateTokens - [int]($oldestChars / 4.0))
        $dropped++
    }
    return $dropped
}

$Contents = [System.Collections.ArrayList]::new()

# --resume restores the autosave snapshot before the first prompt (SESS-J4).
if ($Resume) {
    $resumePath = Join-Path ([string]$MIRA_SESSIONS_DIR) '_autosave.json'
    try {
        if (Test-Path -LiteralPath $resumePath -PathType Leaf) {
            $resumeText = Get-Content -LiteralPath $resumePath -Raw -Encoding UTF8
            $resumeData = $resumeText | ConvertFrom-Json
            if ($null -ne $resumeData -and $null -ne $resumeData.PSObject.Properties['Contents']) {
                foreach ($turn in @($resumeData.Contents)) {
                    if ($null -ne $turn -and -not [string]::IsNullOrWhiteSpace([string]$turn.role)) { [void]$Contents.Add($turn) }
                }
                # AGE-J8 also applies to -Resume: the plan is session state.
                try {
                    if ($null -ne $resumeData.PSObject.Properties['Plan'] -and -not [string]::IsNullOrWhiteSpace([string]$resumeData.Plan)) {
                        $script:GemmaPlan = [string]$resumeData.Plan
                    }
                } catch { }
                $script:ResumeRestored = $true
                if (Get-Command Repair-GemmaMessages -ErrorAction SilentlyContinue) { [void](Repair-GemmaMessages -History $Contents -FromIndex 0) }
                Write-Host ("[Resume] {0} turn(s) restored from {1}" -f $Contents.Count, $resumePath) -ForegroundColor DarkGray
            }
        } else {
            Write-Host ("[Resume] no snapshot at {0}" -f $resumePath) -ForegroundColor Yellow
        }
    } catch {
        Write-Host ("[Resume] could not restore {0}: {1}" -f $resumePath, $_.Exception.Message) -ForegroundColor Yellow
    }
}

# MIRA INPUT HISTORY STATE - history-patch.ps1
$script:MiraInputHistory = [System.Collections.Generic.List[string]]::new()
$script:MiraHistoryIndex = -1
$script:MiraHistoryDraft = ''
$script:MiraHistoryMax = $MIRA_MAX_HISTORY

# EDIT-J1: absolute path of the on-disk history, or $null when persistence is off.
function Get-GemmaHistoryPath {
    if (-not [bool]$MIRA_HISTORY_PERSIST) { return $null }
    if ([string]::IsNullOrWhiteSpace([string]$MIRA_INPUT_HISTORY_FILE)) { return $null }
    $hp = [string]$MIRA_INPUT_HISTORY_FILE
    if (-not [IO.Path]::IsPathRooted($hp)) { $hp = Join-Path (Get-Location).ProviderPath $hp }
    return $hp
}

# Append one accepted prompt. Multi-line input is flattened so the file stays
# one entry per line; a failure here must never interrupt the session.
function Add-GemmaHistoryEntry {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    [void]$script:MiraInputHistory.Add($Text)
    $histPath = Get-GemmaHistoryPath
    if ([string]::IsNullOrWhiteSpace([string]$histPath)) { return }
    try {
        $flat = ($Text -replace "[`r`n]+", ' / ').Trim()
        if ([string]::IsNullOrWhiteSpace($flat)) { return }
        if ($flat.StartsWith('.')) { return }
        if ($flat.Length -gt 4000) { $flat = $flat.Substring(0, 4000) }
        $histDir = Split-Path -Parent $histPath
        if ($histDir -and -not (Test-Path -LiteralPath $histDir)) { [void](New-Item -ItemType Directory -Path $histDir -Force) }
        [IO.File]::AppendAllText($histPath, ($flat + [Environment]::NewLine), (New-Object System.Text.UTF8Encoding($false)))
        $script:HistoryAppendCount = [int]$script:HistoryAppendCount + 1
        # Keep the file bounded without reading it on every single turn.
        if (($script:HistoryAppendCount % 25) -eq 0) {
            $all = @(Get-Content -LiteralPath $histPath -ErrorAction SilentlyContinue)
            $cap = [Math]::Max(50, [int]$MIRA_HISTORY_FILE_MAX_LINES)
            if ($all.Count -gt $cap) {
                $tail = @($all | Select-Object -Last $cap)
                [IO.File]::WriteAllLines($histPath, $tail, (New-Object System.Text.UTF8Encoding($false)))
            }
        }
    } catch { }
}

# Seed the in-memory history from the previous sessions.
function Import-GemmaHistory {
    $histPath = Get-GemmaHistoryPath
    if ([string]::IsNullOrWhiteSpace([string]$histPath)) { return 0 }
    if (-not (Test-Path -LiteralPath $histPath)) { return 0 }
    $loaded = 0
    try {
        foreach ($entry in @(Get-Content -LiteralPath $histPath -ErrorAction Stop)) {
            $e = ([string]$entry).Trim()
            if ([string]::IsNullOrWhiteSpace($e)) { continue }
            [void]$script:MiraInputHistory.Add($e)
            $loaded++
        }
        while ($script:MiraInputHistory.Count -gt [Math]::Max(1, $script:MiraHistoryMax)) { $script:MiraInputHistory.RemoveAt(0) }
    } catch { }
    return $loaded
}

$script:HistoryAppendCount = 0
[void](Import-GemmaHistory)
# ==============================================================================
# TAB COMPLETION
# ==============================================================================
