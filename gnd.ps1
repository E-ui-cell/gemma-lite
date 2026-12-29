# PowerShell script for Gemini Google Search Grounding

\ = "ТВІЙ_API_КЛЮЧ"
\models/gemini-live-1 = "gemini-1.5-flash"
\ = "https://generativelanguage.googleapis.com/v1beta/models/$model:generateContent?key=$apiKey"

\ = @{
    contents = @(
        @{ parts = @( @{ text = "Що зараз відбувається у світі?" } ) }
    )
    tools = @(
        @{ googleSearch = @{} }
    )
} | ConvertTo-Json -Depth 4

\ = Invoke-RestMethod -Uri \ -Method Post -Body \ -ContentType "application/json"

\ | ConvertTo-Json -Depth 4
