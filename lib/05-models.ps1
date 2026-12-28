# ==============================================================================
# 05 MODELS (split out of gemma-lite.ps1, ENG-J2)
# ==============================================================================


function Get-GeminiModelsLive {
    if ($script:Provider -eq 'antigravity') { return Get-AntigravityModels }
    if ($script:Provider -eq 'nvidia') { return Get-GemmaNvidiaModels }
    if ([string]::IsNullOrWhiteSpace($API_KEY)) {
        throw "No Antigravity OAuth token or Gemini API key found. Run .auth login or set GEMINI_API."
    }
    $allModels = New-Object 'System.Collections.Generic.List[object]'
    $pageToken = $null
    $pageCount = 0
    do {
        $uri = "https://generativelanguage.googleapis.com/v1beta/models?pageSize=100"
        if (-not [string]::IsNullOrWhiteSpace($pageToken)) { $uri += "&pageToken=$([uri]::EscapeDataString($pageToken))" }
        $page = Invoke-RestMethod -Uri $uri -Method Get -Headers @{ "x-goog-api-key" = $API_KEY } -TimeoutSec ([int]$MIRA_HTTP_BLOCKING_TIMEOUT_SEC) -ErrorAction Stop
        foreach ($item in @($page.models)) {
            if ($null -ne $item -and @($item.supportedGenerationMethods) -contains "generateContent") { [void]$allModels.Add($item) }
        }
        $pageToken = [string]$page.nextPageToken
        $pageCount++
        if ($pageCount -ge 100) { throw "Google model list exceeded 100 pages; stopping to avoid an endless pagination loop." }
    } while (-not [string]::IsNullOrWhiteSpace($pageToken))
    return $allModels.ToArray()
}

# ==============================================================================
# MODEL CATALOGUE CACHE
# Asking the provider for its model list costs two round-trips on Antigravity
# (loadCodeAssist for the project, then fetchAvailableModels) and one on the
# Gemini API. That is seconds on a loaded machine, for data that changes weekly.
# Cache it on disk, serve it while fresh, and fall back to the last known list
# when the network is not there.
# ==============================================================================
function Get-GemmaModelCachePath {
    param([string]$Provider)
    $dir = [string]$MIRA_MODEL_CACHE_DIR
    if ([string]::IsNullOrWhiteSpace($dir)) { return $null }
    try {
        if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    } catch { return $null }
    $safe = ($Provider -replace '[^a-zA-Z0-9_-]', '_')
    if ([string]::IsNullOrWhiteSpace($safe)) { $safe = 'unknown' }
    return (Join-Path $dir ('models-' + $safe + '.json'))
}

function Read-GemmaModelCache {
    param([string]$Provider)
    $path = Get-GemmaModelCachePath -Provider $Provider
    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path)) { return $null }
    try {
        $doc = (Get-Content -LiteralPath $path -Raw -Encoding UTF8) | ConvertFrom-Json
        if ($null -eq $doc -or $null -eq $doc.PSObject.Properties['Models']) { return $null }
        $savedAt = [datetime]::MinValue
        try { $savedAt = [datetime]::Parse([string]$doc.SavedAt) } catch { $savedAt = [datetime]::MinValue }
        $models = New-Object System.Collections.Generic.List[object]
        foreach ($m in @($doc.Models)) {
            if ($null -eq $m) { continue }
            $id = [string]$m.name
            if ([string]::IsNullOrWhiteSpace($id)) { continue }
            $display = $id
            if ($null -ne $m.PSObject.Properties['displayName'] -and -not [string]::IsNullOrWhiteSpace([string]$m.displayName)) { $display = [string]$m.displayName }
            [void]$models.Add([pscustomobject]@{ name = $id; displayName = $display })
        }
        if ($models.Count -eq 0) { return $null }
        $webSearch = @()
        if ($null -ne $doc.PSObject.Properties['WebSearchModelIds'] -and $null -ne $doc.WebSearchModelIds) {
            $webSearch = @($doc.WebSearchModelIds | ForEach-Object { [string]$_ } | Where-Object { $_ })
        }
        return [pscustomobject]@{ SavedAt = $savedAt; Models = @($models.ToArray()); WebSearchModelIds = $webSearch; Path = $path }
    } catch { return $null }
}

function Save-GemmaModelCache {
    param([string]$Provider, [object[]]$Models, [string[]]$WebSearchModelIds = @())
    $path = Get-GemmaModelCachePath -Provider $Provider
    if ([string]::IsNullOrWhiteSpace($path)) { return $null }
    try {
        $normalised = New-Object System.Collections.Generic.List[object]
        foreach ($m in @($Models)) {
            if ($null -eq $m) { continue }
            $id = [string]$m.name
            if ([string]::IsNullOrWhiteSpace($id)) { continue }
            $display = $id
            if ($null -ne $m.PSObject.Properties['displayName'] -and -not [string]::IsNullOrWhiteSpace([string]$m.displayName)) { $display = [string]$m.displayName }
            [void]$normalised.Add([ordered]@{ name = $id; displayName = $display })
        }
        if ($normalised.Count -eq 0) { return $null }
        $doc = [ordered]@{
            Version           = 1
            Provider          = [string]$Provider
            SavedAt           = (Get-Date).ToString('o')
            WebSearchModelIds = @($WebSearchModelIds | Where-Object { $_ })
            Models            = @($normalised.ToArray())
        }
        [void](Save-GemmaTextFile -Path $path -Content ($doc | ConvertTo-Json -Depth 6))
        return $path
    } catch { return $null }
}

function Get-GeminiModels {
    # Cached view over Get-GeminiModelsLive. -Refresh forces a fetch and rewrites the cache.
    param([switch]$Refresh)
    $ttlHours = 0
    try { $ttlHours = [int]$MIRA_MODEL_CACHE_TTL_HOURS } catch { $ttlHours = 0 }
    $cached = $null
    if ($ttlHours -gt 0 -and -not $Refresh) {
        $cached = Read-GemmaModelCache -Provider ([string]$script:Provider)
        if ($null -ne $cached -and $cached.SavedAt -gt [datetime]::MinValue) {
            if (((Get-Date) - $cached.SavedAt).TotalHours -lt $ttlHours) {
                # The grounding/web_search capability probe is part of the cached answer:
                # restoring it keeps search availability identical to a live fetch.
                if ([string]$script:Provider -eq 'antigravity' -and @($cached.WebSearchModelIds).Count -gt 0) {
                    $script:AntigravityWebSearchModelIds = @($cached.WebSearchModelIds)
                }
                return $cached.Models
            }
        }
    }
    $live = $null
    try {
        $live = @(Get-GeminiModelsLive)
    } catch {
        if ($null -ne $cached -and @($cached.Models).Count -gt 0) {
            $age = ''
            if ($cached.SavedAt -gt [datetime]::MinValue) { $age = ' from ' + $cached.SavedAt.ToString('yyyy-MM-dd HH:mm') }
            Write-Host ('[models] provider list unavailable ({0}); using the cached list{1}' -f $_.Exception.Message, $age) -ForegroundColor DarkYellow
            return $cached.Models
        }
        throw
    }
    if ($ttlHours -gt 0 -and @($live).Count -gt 0) {
        $webIds = @()
        try { if ($null -ne $script:AntigravityWebSearchModelIds) { $webIds = @($script:AntigravityWebSearchModelIds) } } catch { }
        [void](Save-GemmaModelCache -Provider ([string]$script:Provider) -Models $live -WebSearchModelIds $webIds)
    }
    return $live
}


function Get-GemmaModelProviderAvailable([string]$ProviderName) {
    switch ($ProviderName) {
        'antigravity' { return [bool](Test-Path -LiteralPath (Get-AntigravityTokenPath)) }
        'gemini'      { return (-not [string]::IsNullOrWhiteSpace($API_KEY)) }
        'nvidia'      { return ((@(Get-GemmaNvidiaApiKeys)).Count -gt 0) }
        default       { return $false }
    }
}

# Resolve a short model hint to a full model id against the live catalogue of the
# current provider (coding-shit Find-NvidiaModel pattern): exact id/name matches win;
# otherwise a unique substring match is accepted. Returns the full id, or $null when
# nothing matched. Used so ".model nvidia:550" or ".model vl" work as shorthands.
function Resolve-GemmaModelShorthand {
    param([string]$Query, [string]$Provider = $script:Provider)
    if ([string]::IsNullOrWhiteSpace($Query)) { return $null }
    $q = $Query.Trim() -replace '^models/', ''
    $savedProvider = $script:Provider
    try {
        if (-not [string]::IsNullOrWhiteSpace($Provider)) { $script:Provider = $Provider }
        $catalogue = @(Get-GeminiModels)
    } catch { $catalogue = @() } finally { $script:Provider = $savedProvider }
    if ($catalogue.Count -eq 0) { return $null }
    $ids = @($catalogue | ForEach-Object { [string]$_.name -replace '^models/', '' })
    $exact = @($ids | Where-Object { $_ -ieq $q })
    if ($exact.Count -ge 1) { return $exact[0] }
    $matchesList = @($ids | Where-Object { $_ -like "*$q*" -or $q -like "*$_*" })
    if ($matchesList.Count -eq 1) { return $matchesList[0] }
    if ($matchesList.Count -gt 1) {
        Write-Host "[Shorthand '$q' is ambiguous. Candidates:]" -ForegroundColor Yellow
        foreach ($c in $matchesList) { Write-Host "  $c" -ForegroundColor DarkGray }
    }
    return $null
}

function Invoke-GeminiModelSwitcher {
    param([string]$RequestedModel = "")

    # A model ID supplied on the command line is selected directly. Do not
    # fetch or print the catalogue for an explicit choice.
    if (-not [string]::IsNullOrWhiteSpace($RequestedModel)) {
        $requested = $RequestedModel.Trim() -replace '^models/', ''

        # "provider:model-id" switches provider and model in one step, e.g.
        # ".model nvidia:qwen/qwen4-35b-a3b" or ".model antigravity:gemini-3-flash".
        if ($requested -match '^([A-Za-z]+):(.+)$') {
            $newProvider = $matches[1].ToLowerInvariant()
            $newModel = $matches[2].Trim()
            if ($newProvider -notin @('antigravity','gemini','nvidia')) {
                Write-Host "[Unknown provider '$($matches[1])'. Known providers: antigravity, gemini, nvidia]" -ForegroundColor Yellow
                return
            }
            if (-not (Get-GemmaModelProviderAvailable $newProvider)) {
                Write-Host "[Provider '$newProvider' is not available. Antigravity: .auth login | Gemini: set GEMINI_API | NVIDIA: set NVIDIA_API_KEY]" -ForegroundColor Yellow
                return
            }
            # Short model hints resolve against the provider catalogue, e.g.
            # ".model nvidia:550" -> nvidia/nemotron-3-ultra-550b-a55b.
            $resolved = Resolve-GemmaModelShorthand $newModel -Provider $newProvider
            if ($null -ne $resolved) { $newModel = $resolved }
            $script:Provider = $newProvider
            $script:MODEL = $newModel
            Write-Host "`n[Provider switched to: $script:Provider]" -ForegroundColor Green
            Write-Host "[Model switched to: $script:MODEL]" -ForegroundColor Green
            return
        }

        # A bare shorthand like ".model 550" or ".model vl" resolves against the
        # current provider catalogue. Unknown text still passes through unchanged.
        $resolved = Resolve-GemmaModelShorthand $requested
        if ($null -ne $resolved) { $script:MODEL = $resolved } else { $script:MODEL = $requested }
        Write-Host "`n[Model switched to: $script:MODEL]" -ForegroundColor Green
        return
    }

    try {
        Write-Host "`nFetching models..." -ForegroundColor DarkGray
        $availableModels = @(Get-GeminiModels)
        if ($availableModels.Count -eq 0) { Write-Host "[Provider returned no models.]" -ForegroundColor Yellow; return }
        $catalogTitle = switch ($script:Provider) {
            'antigravity' { "Available Antigravity models (OAuth)" }
            'nvidia'      { "Available NVIDIA NIM models" }
            default       { "Available Gemini models (generateContent)" }
        }
        Write-Host "`n${catalogTitle}:" -ForegroundColor Cyan
        for ($i = 0; $i -lt $availableModels.Count; $i++) {
            $item = $availableModels[$i]
            $id = [string]$item.name -replace '^models/', ''
            $marker = if ($id -ieq $script:MODEL) { "  [CURRENT]" } else { "" }
            Write-Host ("  {0,2}. {1}{2}" -f ($i + 1), $id, $marker)
        }
        # Cache ids for ".model <provider>:<TAB>" completion (Tab never hits the network).
        $script:GemmaModelCache[$script:Provider] = @($availableModels | ForEach-Object { [string]$_.name -replace '^models/', '' })
        $selection = Read-Host "`nSelect model number or exact model ID; Enter to cancel"
        if ([string]::IsNullOrWhiteSpace($selection)) { Write-Host "[Model unchanged: $script:MODEL]" -ForegroundColor Yellow; return }
        $selection = $selection.Trim() -replace '^models/', ''
        $chosen = $null
        if ($selection -match '^\d+$') {
            $index = [int]$selection - 1
            if ($index -ge 0 -and $index -lt $availableModels.Count) { $chosen = $availableModels[$index] }
        } else {
            $chosen = $availableModels | Where-Object { ([string]$_.name -replace '^models/', '') -ieq $selection } | Select-Object -First 1
            if ($null -eq $chosen) {
                # Shorthand fallback: unique substring match against the catalogue.
                $resolvedId = Resolve-GemmaModelShorthand $selection
                if ($null -ne $resolvedId) { $chosen = $availableModels | Where-Object { ([string]$_.name -replace '^models/', '') -ieq $resolvedId } | Select-Object -First 1 }
            }
        }
        if ($null -eq $chosen) { Write-Host "[Unknown selection. Model unchanged: $script:MODEL]" -ForegroundColor Red; return }
        $script:MODEL = [string]$chosen.name -replace '^models/', ''
        Write-Host "`n[Model switched to: $script:MODEL]" -ForegroundColor Green
    } catch {
        Write-Host "`n[Could not fetch/switch models]: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "[Model remains: $script:MODEL]" -ForegroundColor Yellow
    }
}

# ==============================================================================
# NVIDIA NIM PROVIDER (OpenAI-compatible Chat Completions). Keys come from any
# NVIDIA_API*, NIM_API*, or NGC_API* env var. The request boundary converts
# GEMMA's Gemini-shaped payload to the OpenAI shape and the response back, so
# the tool loop and history handling stay provider-agnostic.
# ==============================================================================
function Get-GemmaNvidiaApiKeys {
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $keys = New-Object System.Collections.Generic.List[string]
    foreach ($v in [Environment]::GetEnvironmentVariables().GetEnumerator()) {
        if ($v.Key -like 'NVIDIA_API*' -or $v.Key -like 'NIM_API*' -or $v.Key -like 'NGC_API*') {
            $val = [string]$v.Value
            if (-not [string]::IsNullOrWhiteSpace($val) -and $seen.Add($val)) { [void]$keys.Add($val) }
        }
    }
    return @($keys.ToArray())
}

function Get-GemmaNvidiaModels {
    $keys = @(Get-GemmaNvidiaApiKeys)
    if ($keys.Count -eq 0) { throw 'No NVIDIA API key found. Set NVIDIA_API_KEY (or NIM_API_KEY / NGC_API_KEY).' }
    $resp = Invoke-RestMethod -Uri 'https://integrate.api.nvidia.com/v1/models' -Method Get -Headers @{ Authorization = "Bearer $($keys[0])" } -TimeoutSec 30 -ErrorAction Stop
    $result = New-Object System.Collections.Generic.List[object]
    foreach ($m in @($resp.data)) {
        if ($null -ne $m -and -not [string]::IsNullOrWhiteSpace([string]$m.id)) { [void]$result.Add([pscustomobject]@{ name = [string]$m.id }) }
    }
    if ($result.Count -eq 0) { throw 'NVIDIA returned no models.' }
    return @($result | Sort-Object name)
}

function ConvertTo-GemmaNvidiaPayload {
    param([Parameter(Mandatory = $true)][object]$GeminiPayload)
    # Gemini-shaped payload -> OpenAI Chat Completions payload.
    $messages = New-Object System.Collections.Generic.List[object]
    $sysText = ''
    if ($null -ne $GeminiPayload.systemInstruction) {
        foreach ($p in @($GeminiPayload.systemInstruction.parts)) {
            if ($null -ne $p -and $null -ne $p.text) { $sysText += [string]$p.text }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($sysText)) { [void]$messages.Add(@{ role = 'system'; content = $sysText.Trim() }) }

    $callSeq = 0
    # Call ids seen in the current assistant turn, in order. A functionResponse
    # without its own id takes the next unused one, otherwise the payload carries
    # an empty tool_call_id and the endpoint rejects the whole request.
    $pendingCallIds = New-Object System.Collections.Generic.List[string]
    foreach ($turn in @($GeminiPayload.contents)) {
        if ($null -eq $turn) { continue }
        $texts = New-Object System.Collections.Generic.List[string]
        $toolCalls = New-Object System.Collections.Generic.List[object]
        $toolResponses = New-Object System.Collections.Generic.List[object]
        $images = New-Object System.Collections.Generic.List[object]
        foreach ($part in @($turn.parts)) {
            if ($null -eq $part) { continue }
            # Thinking text is provider-private: replaying it as ordinary assistant
            # content teaches the model that its reasoning belongs in the answer and
            # inflates every subsequent prompt.
            if ($null -ne $part.thought -and [bool]$part.thought) { continue }
            if ($null -ne $part.text) { [void]$texts.Add([string]$part.text); continue }
            if ($null -ne $part.inline_data) {
                $mime = [string]$part.inline_data.mime_type; if (-not $mime) { $mime = 'image/png' }
                [void]$images.Add(@{ type = 'image_url'; image_url = @{ url = ("data:{0};base64,{1}" -f $mime, [string]$part.inline_data.data) } })
                continue
            }
            if ($null -ne $part.functionCall) {
                $fc = $part.functionCall
                $callId = [string]$fc.id
                if ([string]::IsNullOrWhiteSpace($callId)) { $callId = 'call_' + $callSeq; $callSeq++ }
                $argsJson = '{}'
                try { $aj = [string]($fc.args | ConvertTo-Json -Depth 30 -Compress); if (-not [string]::IsNullOrWhiteSpace($aj) -and $aj -ne 'null') { $argsJson = $aj } } catch {}
                [void]$toolCalls.Add(@{ id = $callId; type = 'function'; function = @{ name = [string]$fc.name; arguments = $argsJson } })
                [void]$pendingCallIds.Add($callId)
                continue
            }
            if ($null -ne $part.functionResponse) {
                $fr = $part.functionResponse
                $content = ''
                try { $content = [string]($fr.response | ConvertTo-Json -Depth 30 -Compress) } catch { $content = [string]$fr.response }
                if ($content -eq 'null') { $content = '{}' }
                $responseCallId = [string]$fr.id
                if ([string]::IsNullOrWhiteSpace($responseCallId) -and $pendingCallIds.Count -gt 0) {
                    $responseCallId = $pendingCallIds[0]
                    $pendingCallIds.RemoveAt(0)
                } elseif ($pendingCallIds.Count -gt 0 -and $pendingCallIds.Contains($responseCallId)) {
                    # Explicit id that we also tracked: keep the queue in sync so the
                    # next id-less response still pairs with the right call.
                    # [void] matters: Remove() returns a bool that would otherwise
                    # leak into this function's output stream alongside the payload.
                    [void]$pendingCallIds.Remove($responseCallId)
                }
                if ([string]::IsNullOrWhiteSpace($responseCallId)) {
                    # Nothing to pair with: keep a non-empty id so the message is at
                    # least well-formed, and let the model see the content.
                    $responseCallId = 'call_' + $callSeq
                    $callSeq++
                }
                [void]$toolResponses.Add(@{ role = 'tool'; tool_call_id = $responseCallId; content = $content })
            }
        }        if ([string]$turn.role -eq 'model') {
            $textContent = ($texts -join "`n")
            $msg = @{ role = 'assistant' }
            if ($textContent -or $toolCalls.Count -eq 0) { $msg.content = $textContent } else { $msg.content = $null }
            if ($toolCalls.Count -gt 0) { $msg.tool_calls = @($toolCalls.ToArray()) }
            [void]$messages.Add($msg)
        }
        else {
            foreach ($tr in $toolResponses) { [void]$messages.Add($tr) }
            $userContent = ($texts -join "`n")
            if ($images.Count -gt 0) {
                $contentParts = New-Object System.Collections.Generic.List[object]
                if ($userContent) { [void]$contentParts.Add(@{ type = 'text'; text = $userContent }) }
                foreach ($img in $images) { [void]$contentParts.Add($img) }
                [void]$messages.Add(@{ role = 'user'; content = @($contentParts.ToArray()) })
            }
            elseif ($userContent -or $toolResponses.Count -eq 0) {
                [void]$messages.Add(@{ role = 'user'; content = $userContent })
            }
            # Every response for that assistant turn has been emitted; ids left
            # over are stale and must not pair with a later id-less response.
            if ($pendingCallIds.Count -gt 0) { $pendingCallIds.Clear() }
        }
    }

    $payload = [ordered]@{ model = $script:MODEL; messages = @($messages.ToArray()); stream = [bool]$script:EnableStreaming }
    if ($null -ne $GeminiPayload.tools) {
        $openAiTools = New-Object System.Collections.Generic.List[object]
        foreach ($decl in @($GeminiPayload.tools[0].functionDeclarations)) {
            [void]$openAiTools.Add(@{ type = 'function'; function = @{ name = [string]$decl.name; description = [string]$decl.description; parameters = $decl.parameters } })
        }
        if ($openAiTools.Count -gt 0) { $payload.tools = @($openAiTools.ToArray()); $payload.tool_choice = 'auto' }
    }
    if ($null -ne $MIRA_MAX_OUTPUT_TOKENS) { $payload.max_tokens = [int]$MIRA_MAX_OUTPUT_TOKENS }
    # Map .effort to the OpenAI reasoning_effort parameter. NVIDIA NIM accepts
    # none/minimal/low/medium/high/xhigh; 'off' disables reasoning entirely.
    $effortMap = @{ 'low' = 'low'; 'medium' = 'medium'; 'high' = 'high'; 'xhigh' = 'high'; 'max' = 'high'; 'off' = 'none' }
    $effortKey = [string]$script:Effort
    if ($effortMap.ContainsKey($effortKey)) { $payload.reasoning_effort = $effortMap[$effortKey] }
    return $payload
}
function Test-GemmaSseFallbackEligible {
    param([object]$ErrorRecord)
    # True for transport/proxy failures where a blocking (non-streaming) request
    # still has a chance of succeeding. HTTP API errors (4xx/5xx) are NOT retried.
    $excCursor = $ErrorRecord.Exception
    while ($null -ne $excCursor) {
        try {
            $webResp = $excCursor.Response
            if ($null -ne $webResp) { return $false }
        } catch { }
        $excCursor = $excCursor.InnerException
    }
    return $true
}

# -Model / -Provider from the command line, applied once the catalogue helpers and
# the resolver exist. 'provider:model' sets both; a bare model keeps the provider.
if (-not [string]::IsNullOrWhiteSpace([string]$script:CliModel)) {
    try {
        $cliModelSpec = ([string]$script:CliModel).Trim()
        if ($cliModelSpec -match '^([a-z]+):(.+)$') {
            $script:Provider = ([string]$Matches[1]).Trim().ToLowerInvariant()
            $script:MODEL = ([string]$Matches[2]).Trim()
        } else {
            $script:MODEL = $cliModelSpec -replace '^models/', ''
        }
    } catch { }
}
