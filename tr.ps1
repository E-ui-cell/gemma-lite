try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$tl = 'uk'
$words = @($args)
if ($words.Count -gt 1 -and $words[0] -match '^-?([a-z]{2}(?:-[A-Z]{2})?)$') {
    $tl = $Matches[1]
    $words = @($words | Select-Object -Skip 1)
}
$text = if ($words.Count -gt 0) { $words -join ' ' } else { (@($input) -join "`n").Trim() }
if ([string]::IsNullOrWhiteSpace($text)) { return }

$hostPart = -join ('https://', 'translate', '.', 'googleapis', '.', 'com')
$uri = "$hostPart/translate_a/single?client=gtx&sl=auto&tl=$tl&dt=t&q=" + [Uri]::EscapeDataString($text)

$r = Invoke-RestMethod -Uri $uri -Method Get -TimeoutSec 15
($r[0] | ForEach-Object { $_[0] }) -join ''
