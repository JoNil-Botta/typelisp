#!/usr/bin/env pwsh
param(
    [Parameter(Position = 0)]
    [string] $Tag,

    [Parameter(Position = 1)]
    [string] $OutputDir,

    [string] $AtCommit
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$PinCommit = $PSBoundParameters.ContainsKey("AtCommit")
if ($PinCommit) {
    if ($PSBoundParameters.ContainsKey("Tag")) {
        throw "specify a stage0 tag or -AtCommit, not both"
    }
    if ($AtCommit -cnotmatch '^[0-9a-f]{40}\z') {
        throw "-AtCommit needs a lowercase 40-digit commit id: $AtCommit"
    }
} elseif (-not $PSBoundParameters.ContainsKey("Tag")) {
    $Tag = if ($env:TYPELISP_STAGE0_TAG) { $env:TYPELISP_STAGE0_TAG } else { "stage0-latest" }
}
if (-not $PSBoundParameters.ContainsKey("OutputDir")) {
    $OutputDir = if ($env:TYPELISP_STAGE0_DIR) { $env:TYPELISP_STAGE0_DIR } else { "target/stage0" }
}
$Repo = if ($env:TYPELISP_STAGE0_REPO) { $env:TYPELISP_STAGE0_REPO } else { "JoNil-Botta/typelisp" }

if (-not $PinCommit -and [string]::IsNullOrWhiteSpace($Tag)) {
    throw "stage0 tag must not be empty"
}

$IsWindowsHost = ($env:OS -eq "Windows_NT") -or ((Get-Variable IsWindows -ValueOnly -ErrorAction SilentlyContinue) -eq $true)
$IsLinuxHost = ((Get-Variable IsLinux -ValueOnly -ErrorAction SilentlyContinue) -eq $true)

if ($IsWindowsHost) {
    $SingleAsset = "typelisp-stage0-windows.exe"
    $BundleAsset = $null
    $Output = "typelisp.exe"
    $SysrootTriple = "x86_64-pc-windows-msvc"
} elseif ($IsLinuxHost) {
    $SingleAsset = "typelisp-stage0-linux"
    $BundleAsset = if ($env:TYPELISP_STAGE0_BUNDLE_ASSET) { $env:TYPELISP_STAGE0_BUNDLE_ASSET } else { $null }
    $Output = "typelisp"
    $SysrootTriple = "x86_64-unknown-linux-gnu"
} else {
    throw "stage0 fetch is unsupported on this host"
}
$SysrootTliAsset = "typelisp-stdlib-$SysrootTriple.tli"
$SysrootLibAsset = "libstdlib-$SysrootTriple.a"

$Root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "..")).Path
$OutputDirPath = if ([System.IO.Path]::IsPathRooted($OutputDir)) {
    $OutputDir
} else {
    Join-Path $Root $OutputDir
}

# An explicit tag retains its original failure boundary. Only the mutable
# stage0-latest alias falls back to a permanent release on 404 or after
# repeated SHA256SUMS mismatches exhaust its retries.
$RequestedTag = $Tag
$RequireSums = $PinCommit -or ($Tag -ceq "stage0-latest")

$ApiOptions = @{}
$ApiToken = $env:TYPELISP_STAGE0_API_TOKEN
if (-not $ApiToken) { $ApiToken = $env:GH_TOKEN }
if (-not $ApiToken) { $ApiToken = $env:GITHUB_TOKEN }
if ($ApiToken) { $ApiOptions.Headers = @{ Authorization = "Bearer $ApiToken" } }

$FetchAttempts = 6
if ($env:TYPELISP_STAGE0_FETCH_ATTEMPTS) {
    if (-not [int]::TryParse($env:TYPELISP_STAGE0_FETCH_ATTEMPTS, [ref] $FetchAttempts) -or $FetchAttempts -le 0) {
        throw "TYPELISP_STAGE0_FETCH_ATTEMPTS must be a positive integer"
    }
}
$FetchRetryDelay = 5
if ($env:TYPELISP_STAGE0_FETCH_RETRY_DELAY) {
    if (-not [int]::TryParse($env:TYPELISP_STAGE0_FETCH_RETRY_DELAY, [ref] $FetchRetryDelay) -or $FetchRetryDelay -lt 0) {
        throw "TYPELISP_STAGE0_FETCH_RETRY_DELAY must be a non-negative integer"
    }
}
$MaxRetryAfter = [Math]::Max(60, $FetchRetryDelay)

function Get-Stage0ResponseHeader {
    param(
        $Response,
        [Parameter(Mandatory = $true)] [string] $Name
    )
    if (-not $Response) { return $null }
    foreach ($Container in @($Response.PSObject.Properties['Headers'], $(if ($Response.PSObject.Properties['Content'] -and $Response.Content) { $Response.Content.PSObject.Properties['Headers'] } else { $null }))) {
        if (-not $Container -or -not $Container.Value) { continue }
        $Headers = $Container.Value
        try {
            if ($Headers.PSObject.Methods.Match('TryGetValues').Count -gt 0) {
                [System.Collections.Generic.IEnumerable[string]] $Values = $null
                if ($Headers.TryGetValues($Name, [ref] $Values) -and $Values) {
                    $First = @($Values) | Select-Object -First 1
                    if ($First) { return $First.Trim() }
                }
            } else {
                $Value = $Headers[$Name]
                if ($Value) { return ([string] $Value).Trim() }
            }
        } catch {
            # Ignore incompatible header collection types.
        }
    }
    return $null
}

function Get-Stage0ResponseBody {
    param($Failure)
    try {
        if ($Failure.PSObject.Properties['ErrorDetails'] -and $Failure.ErrorDetails -and $Failure.ErrorDetails.Message) {
            return ([string] $Failure.ErrorDetails.Message).Trim()
        }
    } catch {}
    $ResponseProp = $Failure.Exception.PSObject.Properties['Response']
    if (-not $ResponseProp -or -not $ResponseProp.Value) { return "" }
    $Response = $ResponseProp.Value
    try {
        if ($Response.PSObject.Properties['Content'] -and $Response.Content -and $Response.Content.PSObject.Methods.Match('ReadAsStringAsync').Count -gt 0) {
            $Text = $Response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            if ($Text) { return $Text.Trim() }
        } elseif ($Response.PSObject.Methods.Match('GetResponseStream').Count -gt 0) {
            $Stream = $Response.GetResponseStream()
            if ($Stream) {
                $Reader = [System.IO.StreamReader]::new($Stream)
                try {
                    $Text = $Reader.ReadToEnd()
                    if ($Text) { return $Text.Trim() }
                } finally {
                    $Reader.Dispose()
                }
            }
        }
    } catch {}
    return ""
}

function Format-Stage0ErrorSnippet {
    param([string] $Body)
    if ([string]::IsNullOrWhiteSpace($Body)) { return "" }
    $Message = $null
    try {
        $Parsed = $Body | ConvertFrom-Json -ErrorAction Stop
        if ($Parsed -and $Parsed.PSObject.Properties['message'] -and $Parsed.message) {
            $Message = [string] $Parsed.message
        }
    } catch {}
    if (-not $Message) { $Message = $Body }
    $SingleLine = ($Message -replace '[\r\n]+', ' ').Trim()
    if ($SingleLine.Length -gt 160) {
        return $SingleLine.Substring(0, 160)
    }
    return $SingleLine
}

function ConvertFrom-Stage0RetryAfter {
    param([string] $RawValue)
    if ([string]::IsNullOrWhiteSpace($RawValue)) { return $null }
    $Trimmed = $RawValue.Trim()
    [int] $Seconds = 0
    if ([int]::TryParse($Trimmed, [ref] $Seconds) -and $Seconds -ge 0) {
        return [Math]::Min($Seconds, $MaxRetryAfter)
    }
    [DateTimeOffset] $Target = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($Trimmed, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref] $Target)) {
        $Diff = [int] [Math]::Ceiling(($Target - [DateTimeOffset]::UtcNow).TotalSeconds)
        if ($Diff -le 0) { return 0 }
        return [Math]::Min($Diff, $MaxRetryAfter)
    }
    return $null
}

function ConvertFrom-Stage0RateLimitReset {
    param([string] $RawValue)
    if ([string]::IsNullOrWhiteSpace($RawValue)) { return $null }
    [long] $ResetEpoch = 0
    if (-not [long]::TryParse($RawValue.Trim(), [ref] $ResetEpoch)) { return $null }
    $Diff = $ResetEpoch - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if ($Diff -le 0) { return $null }
    return [int] [Math]::Min($Diff, [long] $MaxRetryAfter)
}

function Get-Stage0HttpFailureInfo {
    param($Failure)
    $ResponseProp = $Failure.Exception.PSObject.Properties['Response']
    $Response = if ($ResponseProp) { $ResponseProp.Value } else { $null }
    if (-not $Response) {
        return [pscustomobject] @{
            StatusCode    = 0
            Reason        = "transport error ($($Failure.Exception.Message))"
            Retryable     = $true
            RetryAfter    = $null
            AuthFailure   = $false
            TransientHttp = $true
            NotFound      = $false
        }
    }

    $StatusCode = [int] $Response.StatusCode
    $RetryAfterRaw = Get-Stage0ResponseHeader -Response $Response -Name 'Retry-After'
    $RlRemaining = Get-Stage0ResponseHeader -Response $Response -Name 'X-RateLimit-Remaining'
    $RlResetRaw = Get-Stage0ResponseHeader -Response $Response -Name 'X-RateLimit-Reset'
    $Body = Get-Stage0ResponseBody -Failure $Failure
    $Snippet = Format-Stage0ErrorSnippet -Body $Body
    $Detail = if ($Snippet) { $Snippet } else { $Failure.Exception.Message }

    if ($StatusCode -eq 429) {
        $Hint = ConvertFrom-Stage0RetryAfter -RawValue $RetryAfterRaw
        if ($null -eq $Hint) { $Hint = ConvertFrom-Stage0RateLimitReset -RawValue $RlResetRaw }
        return [pscustomobject] @{
            StatusCode    = 429
            Reason        = if ($Detail) { "HTTP 429 (rate limited: $Detail)" } else { "HTTP 429 (rate limited)" }
            Retryable     = $true
            RetryAfter    = $Hint
            AuthFailure   = $false
            TransientHttp = $true
            NotFound      = $false
        }
    }

    if ($StatusCode -eq 403) {
        $IsRateLimit = [bool] $RetryAfterRaw -or ($RlRemaining -eq '0') -or
            ($Body -imatch 'secondary rate limit|rate limit exceeded|api rate limit|abuse detection|too many requests|try again later|please wait a few minutes|temporarily unavailable')
        if ($IsRateLimit) {
            $Hint = ConvertFrom-Stage0RetryAfter -RawValue $RetryAfterRaw
            if ($null -eq $Hint) { $Hint = ConvertFrom-Stage0RateLimitReset -RawValue $RlResetRaw }
            return [pscustomobject] @{
                StatusCode    = 403
                Reason        = if ($Detail) { "HTTP 403 (rate limit: $Detail)" } else { "HTTP 403 (rate limit)" }
                Retryable     = $true
                RetryAfter    = $Hint
                AuthFailure   = $false
                TransientHttp = $true
                NotFound      = $false
            }
        }
        return [pscustomobject] @{
            StatusCode    = 403
            Reason        = if ($Detail) { "HTTP 403 (permission/auth error: $Detail)" } else { "HTTP 403 (permission/auth error)" }
            Retryable     = $false
            RetryAfter    = $null
            AuthFailure   = $true
            TransientHttp = $false
            NotFound      = $false
        }
    }

    if ($StatusCode -eq 401) {
        return [pscustomobject] @{
            StatusCode    = 401
            Reason        = if ($Detail) { "HTTP 401 (authentication error: $Detail)" } else { "HTTP 401 (authentication error)" }
            Retryable     = $false
            RetryAfter    = $null
            AuthFailure   = $true
            TransientHttp = $false
            NotFound      = $false
        }
    }

    if ($StatusCode -eq 404) {
        return [pscustomobject] @{
            StatusCode    = 404
            Reason        = "HTTP 404 (not found)"
            Retryable     = $true
            RetryAfter    = $null
            AuthFailure   = $false
            TransientHttp = $false
            NotFound      = $true
        }
    }

    if ($StatusCode -eq 408 -or ($StatusCode -ge 500 -and $StatusCode -le 599)) {
        $Hint = ConvertFrom-Stage0RetryAfter -RawValue $RetryAfterRaw
        return [pscustomobject] @{
            StatusCode    = $StatusCode
            Reason        = if ($Detail) { "HTTP $StatusCode ($Detail)" } else { "HTTP $StatusCode" }
            Retryable     = $true
            RetryAfter    = $Hint
            AuthFailure   = $false
            TransientHttp = $true
            NotFound      = $false
        }
    }

    return [pscustomobject] @{
        StatusCode    = $StatusCode
        Reason        = if ($Detail) { "HTTP $StatusCode ($Detail)" } else { "HTTP $StatusCode" }
        Retryable     = $false
        RetryAfter    = $null
        AuthFailure   = $false
        TransientHttp = $false
        NotFound      = $false
    }
}

function Get-Stage0RetryDelay {
    param(
        [Parameter(Mandatory = $true)] [int] $Attempt,
        $HintSeconds = $null
    )

    $Delay = $FetchRetryDelay
    if ($Delay -gt 0) {
        $Cap = [Math]::Max(30, $Delay)
        for ($i = 1; $i -lt $Attempt -and $Delay -lt $Cap; $i++) {
            $Delay = $Delay * 2
        }
        if ($Delay -gt $Cap) { $Delay = $Cap }
    } else {
        $Delay = 0
    }
    if ($null -ne $HintSeconds) {
        $Clamped = [Math]::Min([Math]::Max(0, [int] $HintSeconds), $MaxRetryAfter)
        if ($Clamped -gt $Delay) { $Delay = $Clamped }
    }
    return $Delay
}

function Invoke-Stage0ApiRequest {
    param(
        [Parameter(Mandatory = $true)] [string] $Uri,
        [switch] $AllowNotFound
    )

    for ($Attempt = 1; $Attempt -le $FetchAttempts; $Attempt++) {
        try {
            return (Invoke-WebRequest -Uri $Uri -UseBasicParsing @ApiOptions).Content
        } catch {
            $Info = Get-Stage0HttpFailureInfo -Failure $_
            if ($AllowNotFound -and $Info.NotFound) {
                return $null
            }
            if (-not $Info.Retryable -or $Info.NotFound) {
                throw "GitHub API request failed ($Uri): $($Info.Reason)"
            }
            if ($Attempt -ge $FetchAttempts) {
                throw "GitHub API request failed after $Attempt attempt(s) ($Uri): $($Info.Reason)"
            }
            $WaitSeconds = Get-Stage0RetryDelay -Attempt $Attempt -HintSeconds $Info.RetryAfter
            Write-Warning ("GitHub API request failed ({0}: {1}; attempt {2}/{3}); retrying in {4}s" -f $Uri, $Info.Reason, $Attempt, $FetchAttempts, $WaitSeconds)
            if ($WaitSeconds -gt 0) {
                Start-Sleep -Seconds $WaitSeconds
            }
        }
    }
}

function Invoke-Stage0Git {
    param([Parameter(Mandatory = $true)] [string[]] $GitArgs)
    $PrevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $Output = & git -C $Root @GitArgs 2>$null
        $Code = $LASTEXITCODE
    } catch {
        $Output = $null
        $Code = 128
    } finally {
        $ErrorActionPreference = $PrevEap
    }
    return [pscustomobject] @{
        ExitCode = $Code
        Output   = (($Output | Out-String).Trim())
    }
}

function Get-ImmutableMainRelease {
    param([string] $Head = "main")

    $Api = "https://api.github.com/repos/$Repo"
    $UseLocalGit = $false
    $IsShallow = $true
    if ($Head -cmatch '^[0-9a-f]{40}\z' -and (Get-Command git -ErrorAction SilentlyContinue)) {
        $HeadCheck = Invoke-Stage0Git @('cat-file', '-e', "$Head^{commit}")
        if ($HeadCheck.ExitCode -eq 0) {
            $UseLocalGit = $true
            $ShallowCheck = Invoke-Stage0Git @('rev-parse', '--is-shallow-repository')
            $IsShallow = ($ShallowCheck.ExitCode -ne 0) -or ($ShallowCheck.Output -cne 'false')
        }
    }

    for ($Page = 1; ; $Page++) {
        $PageText = Invoke-Stage0ApiRequest -Uri "$Api/releases?per_page=100&page=$Page"
        if (-not $PageText.TrimStart().StartsWith('[')) { throw "invalid stage0 release list" }
        $Items = @($PageText | ConvertFrom-Json)
        $Candidates = $Items | Where-Object {
            $_.draft -eq $false -and $_.prerelease -eq $false -and $_.published_at -and
            $_.tag_name -cmatch '^stage0-[0-9]{8}-[0-9]{6}-r[0-9]+$' -and
            $_.target_commitish -cmatch '^[0-9a-f]{40}$' -and
            @($_.assets | Where-Object { $_.name -eq $SingleAsset -and $_.state -eq 'uploaded' -and $_.size -gt 0 }).Count -gt 0 -and
            @($_.assets | Where-Object { $_.name -eq 'SHA256SUMS' -and $_.state -eq 'uploaded' -and $_.size -gt 0 }).Count -gt 0
        } | Sort-Object -Property published_at, tag_name -Descending
        foreach ($Candidate in $Candidates) {
            if ($UseLocalGit) {
                $CandCheck = Invoke-Stage0Git @('cat-file', '-e', "$($Candidate.target_commitish)^{commit}")
                if ($CandCheck.ExitCode -eq 0) {
                    $MbCheck = Invoke-Stage0Git @('merge-base', '--is-ancestor', $Candidate.target_commitish, $Head)
                    if ($MbCheck.ExitCode -eq 0) {
                        $TagOk = $true
                        $TagCheck = Invoke-Stage0Git @('rev-parse', '--verify', '-q', "refs/tags/$($Candidate.tag_name)^{commit}")
                        if ($TagCheck.ExitCode -eq 0 -and $TagCheck.Output -and $TagCheck.Output -cne $Candidate.target_commitish) {
                            $TagOk = $false
                        }
                        if ($TagOk) {
                            return $Candidate.tag_name
                        }
                    } elseif ($MbCheck.ExitCode -eq 1 -and -not $IsShallow) {
                        continue
                    }
                }
            }
            $CompareText = Invoke-Stage0ApiRequest -Uri "$Api/compare/$($Candidate.tag_name)...$Head" -AllowNotFound
            if ($null -eq $CompareText) { continue }
            $Comparison = $CompareText | ConvertFrom-Json
            if ($Comparison.base_commit.sha -ceq $Candidate.target_commitish -and $Comparison.status -cin @('ahead', 'identical')) {
                return $Candidate.tag_name
            }
        }
        if ($Items.Count -lt 100) { break }
    }
    if ($Head -cne "main") {
        throw "no permanent stage0 release was built from $Head or an ancestor of it; refusing the mutable stage0-latest"
    }
    throw "no published immutable main release with $SingleAsset and SHA256SUMS"
}

$OutputDirItem = New-Item -ItemType Directory -Path $OutputDirPath -Force -Confirm:$false
$OutputDirFull = $OutputDirItem.FullName
$TempDir = Join-Path $OutputDirFull (".stage0-download." + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $TempDir -Force -Confirm:$false | Out-Null

try {
    if ($PinCommit) {
        $Tag = Get-ImmutableMainRelease -Head $AtCommit
        Write-Output "[stage0] newest permanent release at or before $AtCommit is $Tag"
    }
    $script:Tag = $Tag
    $script:BaseUrl = "https://github.com/$Repo/releases/download/$($script:Tag)"
    $SumsTmp = Join-Path $TempDir "SHA256SUMS"
    $Dest = Join-Path $OutputDirFull $Output
    $script:Asset = $null
    $script:AssetTmp = $null
    $script:SysrootTliTmp = $null
    $script:SysrootLibTmp = $null
    $script:ReleaseUnavailable = $false
    $script:ChecksumMismatch = $false
    $script:AuthFailure = $false
    $script:NonRetryableHttp = $false
    $script:TransientHttpFailure = $false
    $script:LastHttpReason = $null
    $script:LastRetryAfter = $null

    function Record-Stage0HttpFailure {
        param(
            [Parameter(Mandatory = $true)] $Info,
            [bool] $MarkMissing = $false
        )
        $script:LastHttpReason = $Info.Reason
        $script:LastRetryAfter = $Info.RetryAfter
        if ($Info.AuthFailure) { $script:AuthFailure = $true }
        elseif (-not $Info.Retryable) { $script:NonRetryableHttp = $true }
        if ($Info.TransientHttp) { $script:TransientHttpFailure = $true }
        if ($MarkMissing -and $Info.NotFound) { $script:ReleaseUnavailable = $true }
    }

    function Clear-Stage0TempFiles {
        if ($BundleAsset) {
            Remove-Item -LiteralPath (Join-Path $TempDir $BundleAsset) -Force -ErrorAction SilentlyContinue
        }
        Remove-Item -LiteralPath (Join-Path $TempDir $SingleAsset) -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath (Join-Path $TempDir $SysrootTliAsset) -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath (Join-Path $TempDir $SysrootLibAsset) -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $SumsTmp -Force -ErrorAction SilentlyContinue
    }

    function Download-Stage0Asset {
        param(
            [Parameter(Mandatory = $true)] [string] $AssetName,
            [bool] $MarkMissing = $true
        )

        $Target = Join-Path $TempDir $AssetName
        try {
            Invoke-WebRequest -Uri "$($script:BaseUrl)/$AssetName" -OutFile $Target -UseBasicParsing
            if ((Get-Item -LiteralPath $Target).Length -le 0) {
                throw "downloaded stage0 asset is empty: $AssetName"
            }
            $Target
        } catch {
            Remove-Item -LiteralPath $Target -Force -ErrorAction SilentlyContinue
            if ($_.Exception.Message -like "downloaded stage0 asset is empty:*") {
                throw
            }
            $Info = Get-Stage0HttpFailureInfo -Failure $_
            Record-Stage0HttpFailure -Info $Info -MarkMissing $MarkMissing
            throw "could not download $($script:BaseUrl)/$AssetName ($($Info.Reason))"
        }
    }

    function Try-DownloadOptionalAsset {
        param([Parameter(Mandatory = $true)] [string] $AssetName)

        $Target = Join-Path $TempDir $AssetName
        try {
            Invoke-WebRequest -Uri "$($script:BaseUrl)/$AssetName" -OutFile $Target -UseBasicParsing
            if ((Get-Item -LiteralPath $Target).Length -le 0) {
                Remove-Item -LiteralPath $Target -Force -ErrorAction SilentlyContinue
                throw "downloaded optional asset is empty: $AssetName"
            }
            $Target
        } catch {
            Remove-Item -LiteralPath $Target -Force -ErrorAction SilentlyContinue
            if ($_.Exception.Message -like "downloaded optional asset is empty:*") {
                throw
            }
            $Info = Get-Stage0HttpFailureInfo -Failure $_
            if ($Info.NotFound) { return $null }
            Record-Stage0HttpFailure -Info $Info -MarkMissing $false
            throw "could not download optional asset $($script:BaseUrl)/$AssetName ($($Info.Reason))"
        }
    }

    function Verify-OptionalAssetSum {
        param(
            [Parameter(Mandatory = $true)] [string] $AssetName,
            [Parameter(Mandatory = $true)] [string] $AssetPath,
            [Parameter(Mandatory = $true)] [bool] $HaveSums
        )

        if (-not $HaveSums) { return }
        $AssetPattern = [regex]::Escape($AssetName)
        $Selected = Get-Content -LiteralPath $SumsTmp |
            Where-Object { $_ -match "^\s*[0-9A-Fa-f]{64}\s+$AssetPattern\s*$" } |
            Select-Object -First 1
        if (-not $Selected) { return }
        if ($Selected -notmatch "^\s*([0-9A-Fa-f]{64})\s+") {
            $script:ChecksumMismatch = $true
            throw "invalid SHA256SUMS entry for $AssetName"
        }
        $ExpectedHash = $Matches[1].ToLowerInvariant()
        $ActualHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $AssetPath).Hash.ToLowerInvariant()
        if ($ActualHash -ne $ExpectedHash) {
            $script:ChecksumMismatch = $true
            throw "sha256 mismatch for $AssetName`: expected $ExpectedHash, got $ActualHash"
        }
    }

    function Invoke-Stage0Fetch {
        $script:Asset = $null
        $script:AssetTmp = $null
        $script:SysrootTliTmp = $null
        $script:SysrootLibTmp = $null
        $script:ReleaseUnavailable = $false
        $script:ChecksumMismatch = $false
        $script:AuthFailure = $false
        $script:NonRetryableHttp = $false
        $script:TransientHttpFailure = $false
        $script:LastHttpReason = $null
        $script:LastRetryAfter = $null
        Clear-Stage0TempFiles

        if ($BundleAsset) {
            Write-Host "[stage0] downloading $BundleAsset from $Repo@$($script:Tag)"
            try {
                $script:AssetTmp = Download-Stage0Asset -AssetName $BundleAsset -MarkMissing $false
                $script:Asset = $BundleAsset
            } catch {
                if ($script:AuthFailure) { throw }
                Write-Host "[stage0] bundled Linux stage0 asset not present yet ($($script:LastHttpReason)); trying $SingleAsset"
                $script:TransientHttpFailure = $false
                $script:NonRetryableHttp = $false
                $script:LastHttpReason = $null
                $script:LastRetryAfter = $null
            }
        }

        if (-not $script:Asset) {
            Write-Host "[stage0] downloading $SingleAsset from $Repo@$($script:Tag)"
            $script:AssetTmp = Download-Stage0Asset -AssetName $SingleAsset -MarkMissing $true
            $script:Asset = $SingleAsset
        }

        $HaveSums = $false
        try {
            Invoke-WebRequest -Uri "$($script:BaseUrl)/SHA256SUMS" -OutFile $SumsTmp -UseBasicParsing
            $HaveSums = $true
        } catch {
            Remove-Item -LiteralPath $SumsTmp -Force -ErrorAction SilentlyContinue
            $Info = Get-Stage0HttpFailureInfo -Failure $_
            if ($Info.AuthFailure) {
                Record-Stage0HttpFailure -Info $Info -MarkMissing $false
                throw "could not download $($script:BaseUrl)/SHA256SUMS ($($Info.Reason))"
            }
            if ($Info.NotFound) {
                $script:ReleaseUnavailable = $true
                if ($RequireSums) {
                    $script:LastHttpReason = $Info.Reason
                    throw "SHA256SUMS is not visible for $($script:Tag) yet ($($Info.Reason))"
                }
                Write-Warning "SHA256SUMS not found for $($script:Tag); verified non-empty asset only"
            } else {
                Record-Stage0HttpFailure -Info $Info -MarkMissing $false
                throw "could not download $($script:BaseUrl)/SHA256SUMS ($($Info.Reason))"
            }
        }

        if ($HaveSums) {
            $AssetPattern = [regex]::Escape($script:Asset)
            $Selected = Get-Content -LiteralPath $SumsTmp |
                Where-Object { $_ -match "^\s*[0-9A-Fa-f]{64}\s+$AssetPattern\s*$" } |
                Select-Object -First 1

            if (-not $Selected) {
                $script:ChecksumMismatch = $true
                throw "SHA256SUMS does not contain $($script:Asset)"
            }
            if ($Selected -notmatch "^\s*([0-9A-Fa-f]{64})\s+") {
                $script:ChecksumMismatch = $true
                throw "invalid SHA256SUMS entry for $($script:Asset)"
            }

            $ExpectedHash = $Matches[1].ToLowerInvariant()
            $ActualHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $script:AssetTmp).Hash.ToLowerInvariant()
            if ($ActualHash -ne $ExpectedHash) {
                $script:ChecksumMismatch = $true
                throw "sha256 mismatch for $($script:Asset)`: expected $ExpectedHash, got $ActualHash"
            }
        }

        $CandidateTli = Try-DownloadOptionalAsset -AssetName $SysrootTliAsset
        $CandidateLib = Try-DownloadOptionalAsset -AssetName $SysrootLibAsset
        if ($CandidateTli -and $CandidateLib) {
            Verify-OptionalAssetSum -AssetName $SysrootTliAsset -AssetPath $CandidateTli -HaveSums $HaveSums
            Verify-OptionalAssetSum -AssetName $SysrootLibAsset -AssetPath $CandidateLib -HaveSums $HaveSums
            $script:SysrootTliTmp = $CandidateTli
            $script:SysrootLibTmp = $CandidateLib
        } elseif (-not $CandidateTli -and -not $CandidateLib) {
            if ($HaveSums) {
                $TliPat = [regex]::Escape($SysrootTliAsset)
                $LibPat = [regex]::Escape($SysrootLibAsset)
                $ExpectedSysroot = Get-Content -LiteralPath $SumsTmp |
                    Where-Object { $_ -match "^\s*[0-9A-Fa-f]{64}\s+($TliPat|$LibPat)\s*$" } |
                    Select-Object -First 1
                if ($ExpectedSysroot) {
                    $script:ChecksumMismatch = $true
                    throw "SHA256SUMS lists sysroot assets that are not visible yet"
                }
            }
        } else {
            throw "inconsistent prebuilt stdlib sysroot download"
        }
    }

    function Try-PermanentFallback {
        param([Parameter(Mandatory = $true)] [string] $Reason)

        $FallbackTag = $null
        try {
            $FallbackTag = Get-ImmutableMainRelease
        } catch {
            Write-Warning ("[stage0] immutable fallback unavailable: {0}" -f $_.Exception.Message)
            return $false
        }
        if (-not $FallbackTag) { return $false }
        [Console]::Error.WriteLine("[stage0] $RequestedTag $Reason; falling back to $Repo@$FallbackTag")
        $SavedTag = $script:Tag
        $SavedBaseUrl = $script:BaseUrl
        $SavedAuth = $script:AuthFailure
        $SavedNonRetry = $script:NonRetryableHttp
        $SavedTransient = $script:TransientHttpFailure
        $SavedMissing = $script:ReleaseUnavailable
        $SavedMismatch = $script:ChecksumMismatch
        $SavedReason = $script:LastHttpReason
        $SavedRetryAfter = $script:LastRetryAfter
        $script:Tag = $FallbackTag
        $script:BaseUrl = "https://github.com/$Repo/releases/download/$($script:Tag)"
        try {
            Invoke-Stage0Fetch
            return $true
        } catch {
            Write-Warning ("[stage0] immutable fallback {0}@{1} failed: {2}" -f $Repo, $FallbackTag, $_.Exception.Message)
            $script:Tag = $SavedTag
            $script:BaseUrl = $SavedBaseUrl
            $script:AuthFailure = $SavedAuth
            $script:NonRetryableHttp = $SavedNonRetry
            $script:TransientHttpFailure = $SavedTransient
            $script:ReleaseUnavailable = $SavedMissing
            $script:ChecksumMismatch = $SavedMismatch
            $script:LastHttpReason = $SavedReason
            $script:LastRetryAfter = $SavedRetryAfter
            Clear-Stage0TempFiles
            return $false
        }
    }

    $FetchSucceeded = $false
    $ChecksumMismatches = 0
    $TransientHttpFailures = 0
    for ($Attempt = 1; $Attempt -le $FetchAttempts; $Attempt++) {
        try {
            Invoke-Stage0Fetch
            $FetchSucceeded = $true
            break
        } catch {
            $FetchError = $_.Exception.Message
            if ($script:AuthFailure -or $script:NonRetryableHttp) {
                Clear-Stage0TempFiles
                throw ("failed to fetch stage0 from {0}@{1}: {2}" -f $Repo, $script:Tag, $script:LastHttpReason)
            }
            if ($script:ChecksumMismatch) {
                $ChecksumMismatches++
            }
            if ($script:TransientHttpFailure) {
                $TransientHttpFailures++
            }
            $FallbackTried = $false
            if (-not $PinCommit -and $script:Tag -ceq 'stage0-latest' -and $script:ReleaseUnavailable) {
                $FallbackTried = $true
                if (Try-PermanentFallback -Reason 'unavailable') {
                    $FetchSucceeded = $true
                    break
                }
            }
            Clear-Stage0TempFiles
            if ($Attempt -ge $FetchAttempts) {
                if (-not $FallbackTried -and -not $PinCommit -and $script:Tag -ceq 'stage0-latest') {
                    if ($ChecksumMismatches -ge 2) {
                        if (Try-PermanentFallback -Reason 'had repeated SHA256SUMS mismatches') {
                            $FetchSucceeded = $true
                            break
                        }
                    } elseif ($TransientHttpFailures -ge 2) {
                        if (Try-PermanentFallback -Reason ("failed with {0} after {1} attempt(s)" -f $script:LastHttpReason, $Attempt)) {
                            $FetchSucceeded = $true
                            break
                        }
                    }
                }
                if ($script:TransientHttpFailure) {
                    throw ("failed to fetch stage0 from {0}@{1} after {2} attempt(s): {3}" -f $Repo, $script:Tag, $Attempt, $script:LastHttpReason)
                }
                throw ("failed to fetch a consistent stage0 from {0}@{1} after {2} attempt(s): {3}" -f $Repo, $script:Tag, $Attempt, $FetchError)
            }
            $RetryDelay = Get-Stage0RetryDelay -Attempt $Attempt -HintSeconds $script:LastRetryAfter
            if ($script:TransientHttpFailure) {
                Write-Warning ("stage0 fetch attempt {0}/{1} failed ({2}); retrying in {3}s" -f $Attempt, $FetchAttempts, $script:LastHttpReason, $RetryDelay)
            } else {
                Write-Warning ("stage0 fetch attempt {0}/{1} was inconsistent ({2}); retrying in {3}s" -f $Attempt, $FetchAttempts, $FetchError, $RetryDelay)
            }
            if ($RetryDelay -gt 0) {
                Start-Sleep -Seconds $RetryDelay
            }
        }
    }

    if (-not $FetchSucceeded -or -not $script:AssetTmp) {
        throw "stage0 fetch exhausted without a verified asset"
    }

    # Publish a ready-to-execute asset so concurrent readers need no repair
    # window. A refused chmod must not replace the usable seed, so it fails
    # before the move and keeps the existing temporary-state cleanup.
    # File.Move with overwrite is one rename(2) on Unix and one MoveFileEx
    # REPLACE_EXISTING on Windows; Move-Item -Force deletes an existing
    # destination first, so a concurrent reader could find no file (#10336).
    if (-not $IsWindowsHost) {
        & chmod +x $script:AssetTmp
        if ($LASTEXITCODE -ne 0) {
            throw "chmod +x failed for the verified stage0 asset $($script:Asset) (exit $LASTEXITCODE); $Dest was left untouched"
        }
    }

    [System.IO.File]::Move($script:AssetTmp, $Dest, $true)

    if ($IsWindowsHost) {
        Unblock-File -LiteralPath $Dest -ErrorAction SilentlyContinue
    }

    if ((Get-Item -LiteralPath $Dest).Length -le 0) {
        throw "stage0 compiler is empty after install: $Dest"
    }

    $SysrootDir = Join-Path (Join-Path $OutputDirFull "lib") $SysrootTriple
    if ($script:SysrootTliTmp -and $script:SysrootLibTmp) {
        New-Item -ItemType Directory -Path $SysrootDir -Force -Confirm:$false | Out-Null
        [System.IO.File]::Move($script:SysrootTliTmp, (Join-Path $SysrootDir "stdlib.tli"), $true)
        [System.IO.File]::Move($script:SysrootLibTmp, (Join-Path $SysrootDir "libstdlib.a"), $true)
        Write-Host "[stage0] installed sysroot in $SysrootDir"
    } else {
        Remove-Item -LiteralPath (Join-Path $SysrootDir "stdlib.tli") -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath (Join-Path $SysrootDir "libstdlib.a") -Force -ErrorAction SilentlyContinue
    }

    Write-Host "[stage0] installed $Dest"
} finally {
    Remove-Item -Recurse -Force -LiteralPath $TempDir -ErrorAction SilentlyContinue
}
