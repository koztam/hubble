#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$City = 'Szeged',
    [string]$OutputPath = 'C:\Hubble\data\weather.json',
    [string]$DebugDirectory = 'C:\Hubble\data\weather-debug',
    [int]$TimeoutSec = 30
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Urls = [ordered]@{
    current  = "https://www.idokep.hu/idojaras/$City"
    forecast = "https://www.idokep.hu/elorejelzes/$City"
    monthly  = "https://www.idokep.hu/30napos/$City"
}
$Headers = @{
    'User-Agent' = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) HubbleWeather/1.3'
    'Accept-Language' = 'hu-HU,hu;q=0.9'
}

function Get-Html {
    param([string]$Uri)
    $response = Invoke-WebRequest -Uri $Uri -Headers $Headers -TimeoutSec $TimeoutSec -UseBasicParsing
    if ($response.StatusCode -ne 200) { throw "HTTP $($response.StatusCode): $Uri" }
    return [string]$response.Content
}

function Convert-HtmlToText {
    param([string]$Html)
    if ([string]::IsNullOrWhiteSpace($Html)) { return '' }
    $value = [Net.WebUtility]::HtmlDecode($Html)
    $value = [regex]::Replace($value, '(?is)<script\b[^>]*>.*?</script>', ' ')
    $value = [regex]::Replace($value, '(?is)<style\b[^>]*>.*?</style>', ' ')
    $value = [regex]::Replace($value, '(?i)<br\s*/?>|</p>|</div>|</li>|</h[1-6]>', "`n")
    $value = [regex]::Replace($value, '(?s)<[^>]+>', ' ')
    $value = $value -replace "`r", '' -replace '[\t ]+', ' '
    $lines = foreach ($line in ($value -split "`n")) {
        $trimmed = $line.Trim()
        if ($trimmed -and $trimmed -notmatch '^-->|^hirdetés$') { $trimmed }
    }
    return ($lines -join "`n")
}

function Find-First {
    param([string]$Text, [string[]]$Patterns, [int]$Group = 1)
    foreach ($pattern in $Patterns) {
        $match = [regex]::Match($Text, $pattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if ($match.Success) { return $match.Groups[$Group].Value.Trim() }
    }
    return $null
}

function To-Number {
    param($Value)
    if ($null -eq $Value) { return $null }
    $match = [regex]::Match([string]$Value, '-?\d+(?:[.,]\d+)?')
    if (-not $match.Success) { return $null }
    $number = 0.0
    if ([double]::TryParse($match.Value.Replace(',', '.'), [Globalization.NumberStyles]::Float,
        [Globalization.CultureInfo]::InvariantCulture, [ref]$number)) { return $number }
    return $null
}

function Clean-ForecastText {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $stops = @('Órás előrejelzés', 'Mit vegyek fel', '30 napos előrejelzés', 'Hójelentés', 'Európai helyzetkép', 'Orvosmeteorológia', 'Közlekedésmeteorológia', 'További tartalmak', 'Helyzet:')
    $cut = $Value.Length
    foreach ($stop in $stops) {
        $index = $Value.IndexOf($stop, [StringComparison]::OrdinalIgnoreCase)
        if ($index -ge 0 -and $index -lt $cut) { $cut = $index }
    }
    $Value = $Value.Substring(0, $cut)
    $Value = $Value -replace '(?m)^\s*-?\d+\s+(?:min|max)\s*$', ''
    $Value = $Value -replace '(?m)^\s*(?:Hirdetés|hirdetés)\s*$', ''
    $Value = $Value -replace "`n{2,}", "`n"
    return $Value.Trim()
}

function Get-Narratives {
    param([string]$Text)
    $days = 'Hétfő|Kedd|Szerda|Csütörtök|Péntek|Szombat|Vasárnap'
    $matches = [regex]::Matches($Text, "(?ms)^(?<day>$days)\s*$\n(?<body>.*?)(?=^($days)\s*$|\z)")
    $result = @()
    foreach ($match in $matches) {
        $body = Clean-ForecastText $match.Groups['body'].Value
        if ($body -and $body.Length -gt 40) {
            $headline = $null
            $lines = @($body -split "`n" | Where-Object { $_.Trim() })
            if ($lines.Count -gt 1 -and $lines[0].Length -lt 100 -and $lines[0] -notmatch '\.$') {
                $headline = $lines[0].Trim()
                $body = (($lines | Select-Object -Skip 1) -join ' ').Trim()
            } else { $body = ($lines -join ' ').Trim() }
            $body = $body -replace '\s+', ' '
            $result += [ordered]@{ day = $match.Groups['day'].Value; headline = $headline; text = $body }
        }
        if ($result.Count -ge 4) { break }
    }
    return @($result)
}

function Get-Hourly {
    param([string]$Text)
    $start = $Text.IndexOf('Órás előrejelzés', [StringComparison]::OrdinalIgnoreCase)
    if ($start -lt 0) { return @() }
    $part = $Text.Substring($start + 'Órás előrejelzés'.Length)
    $endMarkers = @('Mit vegyek fel', '30 napos előrejelzés', 'Hójelentés')
    $end = $part.Length
    foreach ($marker in $endMarkers) {
        $index = $part.IndexOf($marker, [StringComparison]::OrdinalIgnoreCase)
        if ($index -ge 0 -and $index -lt $end) { $end = $index }
    }
    $part = $part.Substring(0, $end)
    $tokens = [regex]::Matches($part, '(?<time>(?:[01]?\d|2[0-3]):00)\s+(?<temp>-?\d{1,2})(?=\s|$)')
    $result = @()
    foreach ($token in $tokens) {
        $result += [ordered]@{
            time = $token.Groups['time'].Value
            temperatureC = [int]$token.Groups['temp'].Value
            condition = $null
            iconCode = $null
            wind = $null
        }
        if ($result.Count -ge 48) { break }
    }
    return @($result)
}

function Get-MonthlyForecast {
    param([string]$Text)
    $result = @()
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }

    $lines = @($Text -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $conditions = @('derült','borult','erősen felhős','közepesen felhős','gyengén felhős','pára','köd','havas eső','gyenge eső','eső','havazás')
    $alerts = @('Szeles nap','Melegfront','Hidegfront')

    # Real Idokep monthly.txt structure observed on the server:
    # 24 / K / derült / Szeles nap / "> / Napi rekord: / 21,2 C / place / ">6 /
    # Napi rekord: / -23,0 C / place / ">-2
    # The values after the two record locations are the actual daily max/min.
    for ($i = 2; $i -lt $lines.Count; $i++) {
        $condition = $lines[$i].ToLowerInvariant()
        if ($conditions -notcontains $condition) { continue }
        if ($lines[$i - 2] -notmatch '^\d{1,2}$') { continue }
        if ($lines[$i - 1] -notmatch '^(H|K|Sz|Cs|P|V)$') { continue }

        $day = [int]$lines[$i - 2]
        $weekday = $lines[$i - 1]
        $alert = $null
        $cursor = $i + 1
        if ($cursor -lt $lines.Count -and $alerts -contains $lines[$cursor]) {
            $alert = $lines[$cursor]
            $cursor++
        }

        $max = $null
        $min = $null
        $recordCount = 0
        $precipitation = $null
        $limit = [Math]::Min($lines.Count - 1, $i + 18)
        for ($j = $cursor; $j -le $limit; $j++) {
            # Stop before the next forecast card.
            if ($j + 2 -le $limit -and $lines[$j] -match '^\d{1,2}$' -and
                $lines[$j + 1] -match '^(H|K|Sz|Cs|P|V)$' -and
                $conditions -contains $lines[$j + 2].ToLowerInvariant()) { break }

            if ($lines[$j] -eq 'Napi rekord:') {
                $recordCount++
                # Actual forecast temperature is two/three lines after the historical
                # record temperature/place and comes as ">6 or ">-2.
                for ($k = $j + 1; $k -le [Math]::Min($j + 5, $limit); $k++) {
                    $tm = [regex]::Match($lines[$k], '(?:"?>|&gt;)\s*(-?\d{1,2})\s*$')
                    if ($tm.Success) {
                        if ($recordCount -eq 1) { $max = [int]$tm.Groups[1].Value }
                        elseif ($recordCount -eq 2) { $min = [int]$tm.Groups[1].Value }
                        break
                    }
                }
            }
            if (-not $precipitation) {
                $pm = [regex]::Match($lines[$j], '^(\d+(?:[.,]\d+)?\s*mm|Elszórtan)$', 'IgnoreCase')
                if ($pm.Success) { $precipitation = $pm.Groups[1].Value }
            }
        }

        $result += [ordered]@{
            dayOfMonth = $day
            dayShort = $weekday
            condition = $lines[$i]
            alert = $alert
            minC = $min
            maxC = $max
            precipitation = $precipitation
        }
        if ($result.Count -ge 30) { break }
    }
    return @($result)
}

New-Item -ItemType Directory -Path $DebugDirectory -Force | Out-Null
$warnings = @()
$raw = @{}
foreach ($key in $Urls.Keys) {
    try {
        $raw[$key] = Get-Html $Urls[$key]
        [IO.File]::WriteAllText((Join-Path $DebugDirectory "$key.html"), $raw[$key], [Text.UTF8Encoding]::new($true))
    } catch {
        $raw[$key] = ''
        $warnings += "$key letöltési hiba: $($_.Exception.Message)"
    }
}
if (-not $raw.current -and -not $raw.forecast) { throw 'Az Időkép oldalak nem tölthetők le.' }
$currentText = Convert-HtmlToText $raw.current
$forecastText = Convert-HtmlToText $raw.forecast
$monthlyText = Convert-HtmlToText $raw.monthly
[IO.File]::WriteAllText((Join-Path $DebugDirectory 'current.txt'), $currentText, [Text.UTF8Encoding]::new($true))
[IO.File]::WriteAllText((Join-Path $DebugDirectory 'forecast.txt'), $forecastText, [Text.UTF8Encoding]::new($true))
[IO.File]::WriteAllText((Join-Path $DebugDirectory 'monthly.txt'), $monthlyText, [Text.UTF8Encoding]::new($true))

$temperature = To-Number (Find-First $currentText @('(?ms)Jelenleg\s*\n.*?(-?\d+(?:[.,]\d+)?)\s*(?:°\s*C|℃|.C)', '(?ms)Időjárás\s*\n.*?(-?\d+(?:[.,]\d+)?)\s*(?:°\s*C|℃|.C)'))
$condition = Find-First $currentText @('(?ms)Jelenleg\s*\n([^\n]+)\s*\n-?\d+(?:[.,]\d+)?\s*(?:°\s*C|℃|.C)')
$clothing = Find-First ($forecastText + "`n" + $currentText) @('(?ms)Mit vegyek fel (?:ma|holnap)\?\s*\n([^\n]+)', 'Mit vegyek fel (?:ma|holnap)\?\s+([^\n]+)')
$sunrise = Find-First $currentText @('Napkelte:\s*(\d{1,2}:\d{2})')
$sunset = Find-First $currentText @('Napnyugta:\s*(\d{1,2}:\d{2})')
$narratives = @(Get-Narratives $forecastText)
$hourly = @(Get-Hourly $forecastText)
$monthly = @(Get-MonthlyForecast -Text $monthlyText)
if ($narratives.Count -eq 0) { $warnings += 'Nem találtam tiszta szöveges előrejelzési blokkokat.' }
if ($hourly.Count -eq 0) { $warnings += 'Nem találtam órás előrejelzést.' }
if ($monthly.Count -eq 0) { $warnings += 'Nem találtam 30 napos előrejelzést.' }

$today = if ($narratives.Count -gt 0) { $narratives[0] } else { $null }
$result = [ordered]@{
    schemaVersion = 4
    provider = 'Idokep HTML scraper'
    location = $City
    generatedAt = (Get-Date).ToString('o')
    staleAfterMinutes = 45
    sourceUrls = $Urls
    current = [ordered]@{ temperatureC = $temperature; condition = $condition; clothingAdvice = $clothing }
    sun = [ordered]@{ sunrise = $sunrise; sunset = $sunset }
    today = $today
    hourly = $hourly
    daily = $monthly
    narratives = $narratives
    extraction = [ordered]@{ warnings = $warnings; status = $(if ($warnings.Count) { 'warning' } else { 'ok' }); monthlyCount = $monthly.Count; hourlyCount = $hourly.Count; narrativeCount = $narratives.Count }
}
$directory = Split-Path -Parent $OutputPath
if (-not (Test-Path $directory)) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
$tempPath = "$OutputPath.tmp"
$result | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $tempPath -Encoding UTF8
Move-Item -LiteralPath $tempPath -Destination $OutputPath -Force
Write-Host "Weather JSON: $OutputPath" -ForegroundColor Green
Write-Host "Aktualis: $temperature C, $condition | szoveges: $($narratives.Count) | oras: $($hourly.Count) | 30 napos: $($monthly.Count)"
