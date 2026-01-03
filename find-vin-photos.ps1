[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Vin,
    [Parameter(Mandatory = $false)]
    [string]$OutFile,
    [Parameter(Mandatory = $false)]
    [switch]$DeepSearch,
    [Parameter(Mandatory = $false)]
    [switch]$ProxyFallback,
    [Parameter(Mandatory = $false)]
    [int]$DelayMs = 350,
    [Parameter(Mandatory = $false)]
    [int]$MaxRetries = 2
)

$Script:DelayMs = $DelayMs
$Script:MaxRetries = $MaxRetries
$Script:DuckDuckGoBlocked = $false
$Script:UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/123.0.0.0 Safari/537.36"

# Force TLS 1.2+ for HTTPS endpoints that reject older protocols.
try {
    $protocols = [System.Net.SecurityProtocolType]::Tls12
    if ([Enum]::GetNames([System.Net.SecurityProtocolType]) -contains 'Tls13') {
        $protocols = $protocols -bor [System.Net.SecurityProtocolType]::Tls13
    }
    [System.Net.ServicePointManager]::SecurityProtocol = $protocols
} catch {
    # Ignore if the runtime does not expose the requested protocols.
}

function Invoke-WebResult {
    param([string]$Url)
    $result = [pscustomobject]@{
        Status  = $null
        Content = $null
        Error   = $null
    }
    try {
        $resp = Invoke-WebRequest -Uri $Url -UseBasicParsing -ErrorAction Stop -UserAgent $Script:UserAgent
        $result.Status = $resp.StatusCode
        $result.Content = $resp.Content
    } catch {
        if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
            $result.Status = $_.Exception.Response.StatusCode.value__
        }
        $result.Error = $_.Exception.Message
    }
    if (-not $result.Content -and $result.Error -match 'No credentials are available in the security package|underlying connection was closed') {
        $py = Invoke-PythonWebText -Url $Url
        if ($py -and $py.Content) {
            $result.Status = $py.Status
            $result.Content = $py.Content
            $result.Error = $null
        }
    }
    return $result
}

function Invoke-PythonWebText {
    param([string]$Url)
    $pyCmd = Get-Command py -ErrorAction SilentlyContinue
    if (-not $pyCmd) { return $null }

    $python = @'
import sys, urllib.request, urllib.error, base64
url = sys.argv[1]
ua = sys.argv[2] if len(sys.argv) > 2 else None
req = urllib.request.Request(url, headers={"User-Agent": ua} if ua else {})
try:
    with urllib.request.urlopen(req, timeout=20) as r:
        data = r.read()
        status = getattr(r, "status", 200)
except urllib.error.HTTPError as e:
    status = e.code
    data = e.read()
except Exception as e:
    sys.stderr.write(str(e))
    sys.exit(1)
sys.stdout.write(str(status) + "\n")
sys.stdout.write(base64.b64encode(data).decode("ascii"))
'@

    $oldEnv = @{
        HTTP_PROXY  = $env:HTTP_PROXY
        HTTPS_PROXY = $env:HTTPS_PROXY
        ALL_PROXY   = $env:ALL_PROXY
        NO_PROXY    = $env:NO_PROXY
    }
    foreach ($k in $oldEnv.Keys) { Set-Item -Path "Env:$k" -Value "" }
    try {
        $output = $python | & py -3 - $Url $Script:UserAgent 2>$null
    } finally {
        foreach ($k in $oldEnv.Keys) {
            if ($null -eq $oldEnv[$k]) {
                Remove-Item -Path "Env:$k" -ErrorAction SilentlyContinue
            } else {
                Set-Item -Path "Env:$k" -Value $oldEnv[$k]
            }
        }
    }

    if (-not $output) { return $null }
    $text = if ($output -is [array]) { $output -join "`n" } else { [string]$output }
    $parts = $text -split "`n", 2
    if ($parts.Count -lt 1 -or $parts[0] -notmatch '^\d+$') { return $null }
    $status = [int]$parts[0].Trim()
    $content = $null
    if ($parts.Count -gt 1 -and $parts[1]) {
        try {
            $bytes = [System.Convert]::FromBase64String($parts[1])
            $content = [System.Text.Encoding]::UTF8.GetString($bytes)
        } catch {
            $content = $null
        }
    }

    return [pscustomobject]@{
        Status  = $status
        Content = $content
    }
}

function Test-UrlExists {
    param([string]$Url)
    try {
        $resp = Invoke-WebRequest -Uri $Url -Method Head -UseBasicParsing -TimeoutSec 10 -UserAgent $Script:UserAgent
        return ($resp.StatusCode -ge 200 -and $resp.StatusCode -lt 300)
    } catch {
        if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
            $code = $_.Exception.Response.StatusCode.value__
            if ($code -ge 200 -and $code -lt 300) { return $true }
        }
        return $false
    }
}

function Expand-PhotoSequence {
    param([string[]]$Photos)
    $photos = @($Photos) |
        ForEach-Object { ($_ -replace '[\\)\\]\">'' ]+$', '').Trim() } |
        Where-Object { $_ } |
        Select-Object -Unique
    if ($photos.Count -lt 1) { return ,@() }

    $first = ($photos[0] -replace '\s', '')
    $first = $first.TrimEnd(')', ']', '"', '''', '>')
    $lastDot = $first.LastIndexOf('.')
    $lastDash = $first.LastIndexOf('-')
    if ($lastDot -le $lastDash -or $lastDash -le 0) { return ,@($photos) }

    $basePrefix = $first.Substring(0, $lastDash + 1)
    $ext = $first.Substring($lastDot + 1)
    $maxImages = 10
    $generated = 1..$maxImages | ForEach-Object { "$basePrefix$_.${ext}" }
    $photos = @($photos + $generated) | Select-Object -Unique

    $photos = $photos | Select-Object -Unique
    return ,@($photos)
}

function Normalize-Vin {
    param([string]$Value)
    if (-not $Value) { return $null }
    return ($Value -replace '[^A-Za-z0-9]', '').ToUpper()
}

function Invoke-WebText {
    param([string]$Url)
    for ($attempt = 0; $attempt -le $Script:MaxRetries; $attempt++) {
        $res = Invoke-WebResult -Url $Url
        if ($res.Content) {
            return $res.Content
        }
        if ($res.Status -eq 429 -and $attempt -lt $Script:MaxRetries) {
            Start-Sleep -Milliseconds ($Script:DelayMs * ($attempt + 1))
            continue
        }
        if ($res.Error) {
            Write-Warning "Failed to fetch $Url. $($res.Error)"
        }
        return $null
    }
}

function Get-VehiclebidLots {
    param([string]$Vin)
    $url = "https://vehiclebid.info/search?vin=$Vin"
    $html = Invoke-WebText -Url $url
    if (-not $html) { return @() }

    $matches = [regex]::Matches($html, 'href="(\/lots\/[^"]+)"')
    $links = foreach ($m in $matches) { "https://vehiclebid.info$($m.Groups[1].Value)" }
    return $links | Select-Object -Unique
}

function Get-ListingPhotos {
    param([string]$LotUrl)
    $html = Invoke-WebText -Url $LotUrl
    if (-not $html) { return $null }

    $iaai = [regex]::Matches($html, 'https?://vis\.iaai\.com/resizer\?imageKeys=[^"\s>]+') |
        ForEach-Object { [System.Net.WebUtility]::HtmlDecode($_.Value) } |
        Select-Object -Unique

    $copart = [regex]::Matches($html, 'https?://cs\.copart\.com/[^"\s>]+_ful\.(jpg|jpeg|png)') |
        ForEach-Object { [System.Net.WebUtility]::HtmlDecode($_.Value) } |
        Select-Object -Unique

    if (-not $iaai) { $iaai = @() }
    if (-not $copart) { $copart = @() }

    # Vehiclebid pages often include "similar cars" with Copart images.
    # If IAAI images exist, ignore Copart to avoid mismatched vehicles.
    if ($iaai.Count -gt 0) {
        $copart = @()
    }

    return [pscustomobject]@{
        Iaai   = $iaai
        Copart = $copart
    }
}

function Get-AutomobileAuctioneersData {
    param(
        [string]$Url,
        [string]$Vin
    )
    if (-not $Url) { return $null }
    $html = Invoke-WebText -Url $Url
    if (-not $html) {
        $py = Invoke-PythonWebText -Url $Url
        if ($py -and $py.Content) { $html = $py.Content }
    }
    if (-not $html) { return $null }

    $vinPattern = [regex]::Escape($Vin)
    $pattern = '/[^"\s>]*' + $vinPattern + '[^"\s>]+\.(webp|jpg|jpeg|png)'
    $photos = [regex]::Matches($html, $pattern, 'IgnoreCase') |
        ForEach-Object { $_.Value } |
        Select-Object -Unique

    $photos = @($photos) | ForEach-Object {
        $u = $_.Trim()
        if ($u -match '^https?://') { $u } else { "https://www.automobileauctioneers.com$u" }
    } | Select-Object -Unique

    if (-not $photos -or $photos.Count -eq 0) { return $null }

    return [pscustomobject]@{
        source = 'automobileauctioneers'
        url    = $Url
        photos = @($photos)
    }
}

function Get-DuckDuckGoLinks {
    param([string]$Query)
    if ($Script:DuckDuckGoBlocked) { return @() }
    $encoded = [uri]::EscapeDataString($Query)
    $directUrl = "https://duckduckgo.com/html/?q=$encoded"
    $res = Invoke-WebResult -Url $directUrl
    $html = $res.Content
    if (-not $html) { return @() }

    $links = @()

    # r.jina.ai markdown results
    $matches = [regex]::Matches($html, '\((https?://[^\)]+)\)')
    foreach ($m in $matches) {
        $links += $m.Groups[1].Value
    }

    # direct DuckDuckGo HTML results
    $hrefs = [regex]::Matches($html, 'href="([^"]+)"')
    foreach ($m in $hrefs) {
        $links += $m.Groups[1].Value
    }

    $clean = @()
    foreach ($u0 in $links) {
        if (-not $u0) { continue }
        $u = $u0.Trim()
        if ($u -match '^//') { $u = "https:$u" }
        if ($u -match '^/l/\?uddg=') { $u = "https://duckduckgo.com$u" }
        if ($u -match 'uddg=([^&]+)') {
            $decoded = [System.Net.WebUtility]::UrlDecode($Matches[1])
            if ($decoded) { $u = $decoded }
        }
        if ($u -match '^https?://') {
            if ($u -notmatch 'duckduckgo.com') {
                $clean += $u
            }
        }
    }

    $clean = $clean | Select-Object -Unique
    if ($clean.Count -gt 0) {
        return $clean
    }

    $proxyUrl = "https://r.jina.ai/http://duckduckgo.com/html/?q=$encoded"
    $proxy = Invoke-WebResult -Url $proxyUrl
    if ($proxy.Status -eq 429) {
        $Script:DuckDuckGoBlocked = $true
        Write-Warning "DuckDuckGo proxy rate-limited; skipping remaining queries."
        return @()
    }
    if (-not $proxy.Content) { return @() }

    $html = $proxy.Content
    $links = @()
    $matches = [regex]::Matches($html, '\((https?://[^\)]+)\)')
    foreach ($m in $matches) {
        $links += $m.Groups[1].Value
    }

    $hrefs = [regex]::Matches($html, 'href="([^"]+)"')
    foreach ($m in $hrefs) {
        $links += $m.Groups[1].Value
    }

    $clean = @()
    foreach ($u0 in $links) {
        if (-not $u0) { continue }
        $u = $u0.Trim()
        if ($u -match '^//') { $u = "https:$u" }
        if ($u -match '^/l/\?uddg=') { $u = "https://duckduckgo.com$u" }
        if ($u -match 'uddg=([^&]+)') {
            $decoded = [System.Net.WebUtility]::UrlDecode($Matches[1])
            if ($decoded) { $u = $decoded }
        }
        if ($u -match '^https?://') {
            if ($u -notmatch 'duckduckgo.com') {
                $clean += $u
            }
        }
    }

    return $clean | Select-Object -Unique
}

function Get-PageTitle {
    param([string]$Html)
    if (-not $Html) { return $null }
    $m = [regex]::Match($Html, '<title[^>]*>(.*?)</title>', 'IgnoreCase,Singleline')
    if ($m.Success) {
        return ($m.Groups[1].Value -replace '\s+', ' ').Trim()
    }
    return $null
}

function Get-DirectChecks {
    param(
        [string]$Vin,
        [switch]$UseProxy
    )
    $targets = @(
        @{ site = 'stat.vin'; url = "https://stat.vin/cars/$Vin"; allowProxy = $true },
        @{ site = 'auction-history.com'; url = "https://auction-history.com/v/$Vin"; allowProxy = $true },
        @{ site = 'auctionhistory.io'; url = "https://auctionhistory.io/v/$Vin"; allowProxy = $true },
        @{ site = 'bidfax.info'; url = "https://bidfax.info/?vin=$Vin"; allowProxy = $true },
        @{ site = 'bidfax.info/vin'; url = "https://bidfax.info/vin/$Vin"; allowProxy = $true },
        @{ site = 'bidstat.info'; url = "https://bidstat.info/search/$Vin"; allowProxy = $true },
        @{ site = 'bidinfo.app'; url = "https://bidinfo.app/search?vin=$Vin"; allowProxy = $true },
        @{ site = 'plc.ua'; url = "https://plc.ua/en/search?vin=$Vin"; allowProxy = $true },
        @{ site = 'autobidmaster'; url = "https://www.autobidmaster.com/en/search/?search=$Vin&fallback=true"; allowProxy = $false },
        @{ site = 'bid.cars'; url = "https://bid.cars/en/search?search=$Vin"; allowProxy = $false },
        @{ site = 'copart'; url = "https://www.copart.com/lotSearchResults?free=true&query=$Vin"; allowProxy = $false },
        @{ site = 'iaai'; url = "https://www.iaai.com/VehicleSearch?SearchVin=$Vin"; allowProxy = $false }
    )

    $results = @()
    foreach ($t in $targets) {
        $direct = Invoke-WebResult -Url $t.url
        $content = $direct.Content
        $contentSource = if ($content) { 'direct' } else { $null }
        $proxyUrl = $null
        $proxyStatus = $null
        $proxyError = $null

        if (-not $content -and $UseProxy -and $t.allowProxy) {
            $proxyUrl = "https://r.jina.ai/http://$($t.url -replace '^https?://', '')"
            $proxy = Invoke-WebResult -Url $proxyUrl
            $proxyStatus = $proxy.Status
            $proxyError = $proxy.Error
            if ($proxy.Content) {
                $content = $proxy.Content
                $contentSource = 'proxy'
            }
            Start-Sleep -Milliseconds $Script:DelayMs
        }

        $title = Get-PageTitle -Html $content
        $vinFound = $false
        if ($content) {
            $vinFound = $content -match [regex]::Escape($Vin)
        }

        $results += [pscustomobject]@{
            site          = $t.site
            url           = $t.url
            status        = $direct.Status
            error         = $direct.Error
            contentSource = $contentSource
            title         = $title
            vinFound      = $vinFound
            proxyUrl      = $proxyUrl
            proxyStatus   = $proxyStatus
            proxyError    = $proxyError
        }
        Start-Sleep -Milliseconds $Script:DelayMs
    }
    return $results
}

function Get-AuctionHistoryData {
    param(
        [string]$Vin,
        [switch]$UseProxy
    )
    $url = "https://auction-history.com/v/$Vin"
    $html = Invoke-WebText -Url $url
    if (-not $html) { return $null }
    $html = [string]$html

    $photos = @()
    $directPhotos = [regex]::Matches($html, 'https?://[^"\s>]+\.(webp|jpg|jpeg|png)') |
        ForEach-Object { $_.Value } |
        Where-Object { $_ -match [regex]::Escape($Vin) } |
        Select-Object -Unique
    $directPhotos = @($directPhotos)
    $photos = @($photos + $directPhotos) | Select-Object -Unique

    if (-not $photos -or $photos.Count -eq 0) {
        $meta = [regex]::Match($html, 'og:image\" content=\"([^\"]+)\"', 'IgnoreCase')
        if ($meta.Success) {
            $candidate = $meta.Groups[1].Value
            if ($candidate -match [regex]::Escape($Vin)) {
                $photos = @($candidate)
            }
        }
    }

    if ($UseProxy) {
        $proxyUrl = "https://r.jina.ai/http://auction-history.com/v/$Vin"
        $proxyHtml = Invoke-WebText -Url $proxyUrl
        if ($proxyHtml) {
            $proxyHtml = [string]$proxyHtml
            $proxyPhotos = [regex]::Matches($proxyHtml, 'https?://[^"\s>]+\.(webp|jpg|jpeg|png)') |
                ForEach-Object { $_.Value } |
                Where-Object { $_ -match [regex]::Escape($Vin) } |
                Select-Object -Unique
            $proxyPhotos = @($proxyPhotos)
            $photos = @($photos + $proxyPhotos) | Select-Object -Unique
        }
    }

    $photos = @($photos) | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique
    if ($photos.Count -ge 1) {
        $m = [regex]::Match($photos[0], '^(https?://.*/)([^/]+)-(\d+)\.(webp|jpg|jpeg|png)$')
        if ($m.Success) {
            $base = $m.Groups[1].Value
            $name = $m.Groups[2].Value
            $ext = $m.Groups[4].Value
            $maxImages = 20
            $misses = 0
            for ($i = 1; $i -le $maxImages; $i++) {
                $candidate = "$base$name-$i.$ext"
                if ($photos -notcontains $candidate) {
                    if (Test-UrlExists -Url $candidate) {
                        $photos += $candidate
                        $misses = 0
                    } else {
                        if ($i -gt 1) {
                            $misses++
                            if ($misses -ge 2) { break }
                        }
                    }
                }
                if ($Script:DelayMs -gt 0) { Start-Sleep -Milliseconds $Script:DelayMs }
            }
        }
    }

    $lotNumber = $null
    if ($photos -and $photos.Count -gt 0) {
        $m = [regex]::Match($photos[0], '/\d{4}/(\d{5,})/')
        if ($m.Success) { $lotNumber = $m.Groups[1].Value }
    }

    return [pscustomobject]@{
        url       = $url
        title     = Get-PageTitle -Html $html
        lotNumber = $lotNumber
        photos    = @($photos)
    }
}

function Get-StatVinData {
    param(
        [string]$Vin,
        [switch]$UseProxy
    )
    $url = "https://stat.vin/cars/$Vin"
    $direct = Invoke-WebResult -Url $url
    $html = $direct.Content
    $contentSource = if ($html) { 'direct' } else { $null }

    if (-not $html -and $UseProxy) {
        $proxyUrl = "https://r.jina.ai/http://stat.vin/cars/$Vin"
        $proxyHtml = Invoke-WebText -Url $proxyUrl
        if ($proxyHtml) {
            $html = $proxyHtml
            $contentSource = 'proxy'
        }
        if ($Script:DelayMs -gt 0) { Start-Sleep -Milliseconds $Script:DelayMs }
    }

    if (-not $html) { return $null }

    $photos = [regex]::Matches($html, 'https?://st\d+\.stat\.vin/[^"\s>]+\.(webp|jpg|jpeg|png)') |
        ForEach-Object { $_.Value } |
        Where-Object { $_ -match [regex]::Escape($Vin) } |
        Select-Object -Unique
    $photos = @($photos) | ForEach-Object {
        $clean = $_.Trim()
        $clean = $clean.Split(')')[0].Split(']')[0].Split('(')[0].Trim()
        $clean
    } | Where-Object { $_ } | Select-Object -Unique

    $lotNumber = $null
    if ($photos.Count -gt 0) {
        $m = [regex]::Match($photos[0], '/IAAI/(\d{5,})/')
        if ($m.Success) { $lotNumber = $m.Groups[1].Value }
    }
    if (-not $lotNumber) {
        $m = [regex]::Match($html, 'Lot number\s*([0-9]{5,})', 'IgnoreCase')
        if ($m.Success) { $lotNumber = $m.Groups[1].Value }
    }

    $damage = $null
    $m = [regex]::Match($html, 'Damage\s*(?:\r?\n|\r)+\s*([^\r\n]+)', 'IgnoreCase')
    if ($m.Success) { $damage = ($m.Groups[1].Value -replace '\s+', ' ').Trim() }

    $location = $null
    $m = [regex]::Match($html, 'Location\s*(?:\r?\n|\r)+\s*([^\r\n]+)', 'IgnoreCase')
    if ($m.Success) { $location = ($m.Groups[1].Value -replace '\s+', ' ').Trim() }

    $odometer = $null
    $m = [regex]::Match($html, 'Odometer\s*,?\s*mi\s*(?:\r?\n|\r)+\s*([^\r\n]+)', 'IgnoreCase')
    if ($m.Success) { $odometer = ($m.Groups[1].Value -replace '\s+', ' ').Trim() }

    return [pscustomobject]@{
        url           = $url
        title         = Get-PageTitle -Html $html
        contentSource = $contentSource
        lotNumber     = $lotNumber
        damage        = $damage
        location      = $location
        odometer      = $odometer
        photos        = @($photos)
    }
}

$vin = Normalize-Vin -Value $Vin
if (-not $vin) {
    Write-Error "VIN is empty after normalization."
    exit 1
}

$warnings = @()
if ($vin.Length -ne 17) {
    $msg = "VIN length is $($vin.Length). Expected 17 characters."
    $warnings += $msg
    Write-Warning $msg
}

$auctionHistory = Get-AuctionHistoryData -Vin $vin -UseProxy:$ProxyFallback.IsPresent
if ($auctionHistory) {
    $expandedPhotos = Expand-PhotoSequence -Photos @($auctionHistory.photos)
    $lotNumber = $auctionHistory.lotNumber
    if (-not $lotNumber -and $expandedPhotos -and $expandedPhotos.Count -gt 0) {
        $firstPhoto = ($expandedPhotos[0] -replace '\s', '').TrimEnd(')', ']', '"', '''', '>')
        $m = [regex]::Match($firstPhoto, '/\d{4}/(\d{5,})/')
        if ($m.Success) { $lotNumber = $m.Groups[1].Value }
    }
    $auctionHistory = [pscustomobject]@{
        url       = $auctionHistory.url
        title     = $auctionHistory.title
        lotNumber = $lotNumber
        photos    = $expandedPhotos
    }
}

$statVin = Get-StatVinData -Vin $vin -UseProxy:$true

$lots = Get-VehiclebidLots -Vin $vin
$lotResults = @()
foreach ($lot in ($lots | Where-Object { $_ })) {
    $photos = Get-ListingPhotos -LotUrl $lot
    if (-not $photos) {
        $photos = [pscustomobject]@{
            Iaai   = @()
            Copart = @()
        }
    }

    $lotResults += [pscustomobject]@{
        url    = $lot
        photos = [pscustomobject]@{
            iaai   = @($photos.Iaai)
            copart = @($photos.Copart)
        }
    }
}

$baseQueries = @(
    $vin,
    "$vin racewaychrysler",
    "$vin facebook"
)

$extraQueries = @(
    "$vin site:stat.vin",
    "$vin site:bidstat.info",
    "$vin site:bidinfo.app",
    "$vin site:plc.ua",
    "$vin site:auction-history.com",
    "$vin site:auctionhistory.io",
    "$vin site:bidfax.info",
    "$vin site:bid.cars",
    "$vin site:autobidcar.com",
    "$vin site:autobidmaster.com",
    "$vin site:copart.com",
    "$vin site:iaai.com",
    "$vin site:cargurus.com",
    "$vin site:autotrader.com",
    "$vin site:autotrader.ca",
    "$vin site:cars.com"
)

$useDeepSearch = $DeepSearch.IsPresent -or (-not $lots) -or ($lots.Count -eq 0)
$queries = @($baseQueries)
if ($useDeepSearch) {
    $queries += $extraQueries
}

$allLinks = @()
foreach ($q in $queries) {
    $allLinks += Get-DuckDuckGoLinks -Query $q
    if ($Script:DelayMs -gt 0) { Start-Sleep -Milliseconds $Script:DelayMs }
}
$allLinks = $allLinks | Select-Object -Unique

$preferredDomains = @(
    'facebook\.com',
    'racewaychrysler\.com',
    'automobileauctioneers\.com',
    'stat\.vin',
    'bidstat\.info',
    'bidinfo\.app',
    'plc\.ua',
    'auction-history\.com',
    'auctionhistory\.io',
    'bidfax\.info',
    'bid\.cars',
    'autobidcar\.com',
    'autobidmaster\.com',
    'copart\.com',
    'iaai\.com',
    'cargurus\.com',
    'autotrader\.com',
    'autotrader\.ca',
    'cars\.com',
    'dealer',
    'inventory',
    'marketcheck'
)
$preferredPattern = $preferredDomains -join '|'
$filtered = $allLinks | Where-Object { $_ -match $preferredPattern }

$extraPhotoSources = @()
foreach ($link in ($filtered | Where-Object { $_ })) {
    if ($link -match 'automobileauctioneers\.com/vehicles-history/') {
        $data = Get-AutomobileAuctioneersData -Url $link -Vin $vin
        if ($data) { $extraPhotoSources += $data }
    }
}

$useProxyFallback = $ProxyFallback.IsPresent
$directChecks = Get-DirectChecks -Vin $vin -UseProxy:$useProxyFallback

if (-not $OutFile -or $OutFile.Trim() -eq "") {
    $OutFile = "vin-$vin.json"
}

$result = [pscustomobject]@{
    vin               = $vin
    generatedAtUtc    = (Get-Date).ToUniversalTime().ToString("s") + "Z"
    vehiclebidSearch  = "https://vehiclebid.info/search?vin=$vin"
    lots              = $lotResults
    directChecks      = $directChecks
    auctionHistory    = $auctionHistory
    statVin           = $statVin
    extraPhotoSources = $extraPhotoSources
    preAccidentSources = [pscustomobject]@{
        queriesBase     = $baseQueries
        queriesExtra    = $extraQueries
        deepSearchUsed  = $useDeepSearch
        filtered        = @($filtered)
        all             = @($allLinks)
        preferredDomains = $preferredDomains
        delayMs         = $Script:DelayMs
        maxRetries      = $Script:MaxRetries
        proxyFallback   = $useProxyFallback
    }
    warnings          = $warnings
    outputFile        = $OutFile
}

$json = $result | ConvertTo-Json -Depth 6
# Make URLs easier to use by unescaping ampersands in JSON output.
$json = $json -replace '\\u0026', '&'
Set-Content -Path $OutFile -Value $json -Encoding utf8
Write-Output $json
