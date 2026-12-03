#!/usr/bin/env sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT HUP INT TERM
mkdir "$work/bin"
printf 'verified stage0 fixture\n' > "$work/payload"
hash=$(sha256sum "$work/payload" | cut -d ' ' -f 1)
printf '%s  typelisp-stage0-linux\n%s  typelisp-stage0-windows.exe\n' "$hash" "$hash" > "$work/SHA256SUMS"
cat > "$work/bin/curl" <<'MOCK_CURL'
#!/usr/bin/env sh
set -eu
output=
header_out=
write_status=0
fail_flag=0
url=
authorization=
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) output=$2; shift ;;
        -D) header_out=$2; shift ;;
        -w) write_status=1; shift ;;
        -f | --fail) fail_flag=1 ;;
        -f*) fail_flag=1 ;;
        -H)
            case "$2" in
                Authorization:*) authorization=$2 ;;
            esac
            shift
            ;;
        https://*) url=$1 ;;
    esac
    shift
done
printf '%s\n' "$url" >> "$FETCH_FIXTURE/calls"
case "$url" in
    https://api.github.com/*)
        if [ -n "${FETCH_EXPECTED_TOKEN:-}" ]; then
            if [ "$authorization" != "Authorization: Bearer $FETCH_EXPECTED_TOKEN" ]; then
                if [ -n "$header_out" ]; then printf 'HTTP/1.1 401 Unauthorized\r\n\r\n' > "$header_out"; fi
                if [ -n "$output" ]; then printf '{"message":"Bad credentials"}' > "$output"; fi
                if [ "$write_status" -eq 1 ]; then printf '401'; fi
                [ "$fail_flag" -eq 0 ] || exit 22
                exit 0
            fi
        fi
        ;;
esac
call_count=$(grep -Fxc "$url" "$FETCH_FIXTURE/calls")
record=$(jq -c --arg url "$url" '.[$url] // {status:404}' "$FETCH_FIXTURE/responses.json")
status=$(printf '%s' "$record" | jq -r .status)
first_status=$(printf '%s' "$record" | jq -r '.firstStatus // empty')
if [ -n "$first_status" ] && [ "$call_count" -eq 1 ]; then status=$first_status; fi
if [ -n "$header_out" ]; then
    printf 'HTTP/1.1 %s Fixture\r\n' "$status" > "$header_out"
    if [ "$call_count" -eq 1 ] && printf '%s' "$record" | jq -e '.firstHeaders | type == "object"' >/dev/null 2>&1; then
        printf '%s' "$record" | jq -r '.firstHeaders | to_entries[] | "\(.key): \(.value)\r"' >> "$header_out"
    elif printf '%s' "$record" | jq -e '.headers | type == "object"' >/dev/null 2>&1; then
        printf '%s' "$record" | jq -r '.headers | to_entries[] | "\(.key): \(.value)\r"' >> "$header_out"
    fi
    printf '\r\n' >> "$header_out"
fi
if [ "$write_status" -eq 1 ]; then printf '%s' "$status"; fi
if [ "$status" != 200 ]; then
    if [ -n "$output" ]; then
        if [ "$call_count" -eq 1 ] && printf '%s' "$record" | jq -e '.firstBody != null' >/dev/null 2>&1; then
            printf '%s' "$record" | jq -r '.firstBody' > "$output"
        elif printf '%s' "$record" | jq -e '.body != null' >/dev/null 2>&1; then
            printf '%s' "$record" | jq -r '.body' > "$output"
        else
            : > "$output"
        fi
    fi
    [ "$fail_flag" -eq 0 ] || exit 22
    exit 0
fi
file=$(printf '%s' "$record" | jq -r '.file // empty')
if [ -n "$file" ]; then
    cp "$FETCH_FIXTURE/$file" "$output"
else
    printf '%s' "$record" | jq -r .body > "$output"
fi
MOCK_CURL
chmod +x "$work/bin/curl"
real_jq=$(command -v jq)
cat > "$work/bin/jq" <<'MOCK_JQ'
#!/usr/bin/env sh
if [ "$FETCH_CRLF" = 1 ]; then
    for argument do
        case "$argument" in
            length|*@tsv*)
                "$FETCH_REAL_JQ" "$@" > "$FETCH_FIXTURE/jq-output" || exit "$?"
                awk '{ sub(/\r$/, ""); printf "%s\r\n", $0 }' "$FETCH_FIXTURE/jq-output"
                exit ;;
        esac
    done
fi
exec "$FETCH_REAL_JQ" "$@"
MOCK_JQ
chmod +x "$work/bin/jq"
cat > "$work/bin/sleep" <<'MOCK_SLEEP'
#!/usr/bin/env sh
printf '%s\n' "$1" >> "$FETCH_FIXTURE/sleeps"
MOCK_SLEEP
chmod +x "$work/bin/sleep"
cat > "$work/fetch.ps1" <<'MOCK_PS'
param($Fetcher, $Tag, $Destination, [switch]$PinCommit)
function Start-Sleep {
    param([int] $Seconds)
    & sh -c 'printf "%s\n" "$1" >> "$2"' sh "$Seconds" (Join-Path $env:FETCH_FIXTURE 'sleeps')
}
function Invoke-WebRequest {
    param([string] $Uri, [string] $OutFile, [switch] $UseBasicParsing, [hashtable] $Headers)
    & sh -c 'printf "%s\n" "$1" >> "$2"' sh $Uri (Join-Path $env:FETCH_FIXTURE 'calls')
    if ($Uri.StartsWith('https://api.github.com/') -and $env:FETCH_EXPECTED_TOKEN -and
        (-not $Headers -or $Headers.Authorization -cne "Bearer $env:FETCH_EXPECTED_TOKEN")) {
        throw 'missing fixture API authorization'
    }
    $CallCount = @(Get-Content -LiteralPath (Join-Path $env:FETCH_FIXTURE 'calls') | Where-Object { $_ -ceq $Uri }).Count
    $Map = Get-Content -Raw -LiteralPath (Join-Path $env:FETCH_FIXTURE 'responses.json') | ConvertFrom-Json
    $Entry = $Map.PSObject.Properties[$Uri]
    $Status = if ($Entry) { $Entry.Value.status } else { 404 }
    if ($Entry -and $Entry.Value.PSObject.Properties['firstStatus'] -and $CallCount -eq 1) {
        $Status = $Entry.Value.firstStatus
    }
    if ($Status -ne 200) {
        $Response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode] $Status)
        $HdrObj = $null
        if ($Entry -and $CallCount -eq 1 -and $Entry.Value.PSObject.Properties['firstHeaders'] -and $Entry.Value.firstHeaders) {
            $HdrObj = $Entry.Value.firstHeaders
        } elseif ($Entry -and $Entry.Value.PSObject.Properties['headers'] -and $Entry.Value.headers) {
            $HdrObj = $Entry.Value.headers
        }
        if ($HdrObj) {
            foreach ($Prop in $HdrObj.PSObject.Properties) {
                $null = $Response.Headers.TryAddWithoutValidation($Prop.Name, [string] $Prop.Value)
            }
        }
        $ErrBody = $null
        if ($Entry -and $CallCount -eq 1 -and $Entry.Value.PSObject.Properties['firstBody'] -and $null -ne $Entry.Value.firstBody) {
            $ErrBody = [string] $Entry.Value.firstBody
        } elseif ($Entry -and $Entry.Value.PSObject.Properties['body'] -and $null -ne $Entry.Value.body) {
            $ErrBody = [string] $Entry.Value.body
        }
        if ($null -ne $ErrBody) {
            $Response.Content = [System.Net.Http.StringContent]::new($ErrBody)
        }
        throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('fixture HTTP failure', $Response)
    }
    $Value = $Entry.Value
    if ($OutFile) {
        if ($Value.PSObject.Properties['file']) {
            Copy-Item -LiteralPath (Join-Path $env:FETCH_FIXTURE $Value.file) -Destination $OutFile
        } else {
            [System.IO.File]::WriteAllText($OutFile, $Value.body)
        }
    } else {
        [pscustomobject] @{ Content = $Value.body }
    }
}
function Get-Item {
    param([string] $LiteralPath)
    $Published = Microsoft.PowerShell.Management\Get-Item -LiteralPath $LiteralPath
    if (-not $env:FETCH_PUBLICATION_DEST -or $LiteralPath -ne $env:FETCH_PUBLICATION_DEST) { return $Published }
    # The installer's first look at its destination comes right after the
    # publishing rename: observe the published file before anything changes it.
    $SameHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $LiteralPath).Hash -eq
        (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $env:FETCH_FIXTURE 'payload')).Hash
    $Executable = ($Published.UnixFileMode -band [System.IO.UnixFileMode]::UserExecute) -ne 0
    $Verdict = if ($Published.Length -gt 0 -and $SameHash -and $Executable) { 'ready' } else { 'not-ready' }
    # Append with O_APPEND like the mv observer: .NET appends seek to the end
    # first, so two concurrent publishers could overwrite each other's line.
    & sh -c 'printf "%s\n" "$1" >> "$2"' sh $Verdict (Join-Path $env:FETCH_FIXTURE 'publication-observations')
    $Published
}
if ($PinCommit) {
    & $Fetcher -AtCommit $Tag -OutputDir $Destination
} else {
    & $Fetcher $Tag $Destination
}
MOCK_PS
repo=fixture/project
api=https://api.github.com/repos/$repo
base=https://github.com/$repo/releases/download
sha=0123456789abcdef0123456789abcdef01234567
good=stage0-20261018-120000-r100
bad=stage0-20261019-120000-r101
release=$(jq -n --arg tag "$good" --arg sha "$sha" '{tag_name:$tag,target_commitish:$sha,draft:false,prerelease:false,published_at:"2026-10-18T12:00:00Z",assets:[{name:"typelisp-stage0-linux",state:"uploaded",size:10},{name:"typelisp-stage0-windows.exe",state:"uploaded",size:10},{name:"SHA256SUMS",state:"uploaded",size:100}]}')
fetchers=sh
case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) command -v pwsh >/dev/null; fetchers='sh ps1' ;;
    *) if command -v pwsh >/dev/null 2>&1; then fetchers='sh ps1'; fi ;;
esac
for fetcher in $fetchers; do
    scenarios='public missing draft pagination full-page dangling-tag no-release bad-checksum fallback-bad-checksum repeated-bad-checksum repeated-bad-checksum-fallback-bad repeated-bad-checksum-explicit fallback-non-sticky widening-backoff widening-backoff-explicit rate-limit-403-retry rate-limit-429-retry-after rate-limit-403-reset sysroot-tli-429-retry-after permission-403-fail-fast stage0-latest-403-fallback no-sums explicit-tag explicit-no-sums case-variant alias-retry api-failure compare-failure moved-tag empty-asset'
    case "$(uname -s)" in
        Linux*) scenarios="$scenarios bundle-404-no-leak bundle-404-retry-ok" ;;
    esac
    [ "$fetcher" != sh ] || scenarios="$scenarios crlf-candidates crlf-pagination"
    for scenario in $scenarios; do
        out="$work/out-$fetcher-$scenario"
        mkdir "$out"
        case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) output=typelisp.exe ;; *) output=typelisp ;; esac
        printf 'previous compiler\n' > "$out/$output"
        chmod +x "$out/$output"
        cp "$out/$output" "$work/previous"
        : > "$work/calls"
        : > "$work/sleeps"
        page=$(printf '%s' "$release" | jq --arg bad "$bad" '[. + {tag_name:$bad,published_at:"2026-10-19T12:00:00Z"}, .]')
        [ "$scenario" != no-release ] || page='[]'
        if [ "$scenario" = full-page ]; then page=$(printf '%s' "$page" | jq '. + [range(98)|{draft:true}]'); fi
        if [ "$scenario" = draft ]; then page=$(printf '%s' "$page" | jq '. + [.[1] + {tag_name:"stage0-latest",draft:true}]'); fi
        compare=$(jq -n --arg sha "$sha" '{base_commit:{sha:$sha},status:"ahead"}')
        [ "$scenario" != moved-tag ] || compare='{"base_commit":{"sha":"bad"},"status":"ahead"}'
        jq -n --arg api "$api" --arg base "$base" --arg good "$good" --arg bad "$bad" --argjson page "$page" --argjson compare "$compare" '{
            ($api+"/releases?per_page=100&page=1"):{status:200,body:($page|tojson)},
            ($api+"/compare/"+$bad+"...main"):{status:200,body:"{\"base_commit\":{\"sha\":\"bad\"},\"status\":\"diverged\"}"},
            ($api+"/compare/"+$good+"...main"):{status:200,body:($compare|tojson)}
        }' > "$work/responses.json"
        for tag in stage0-latest "$good" pinned-public; do
            status=200
            if [ "$tag" = stage0-latest ]; then
                case "$scenario" in
                    public|bad-checksum|repeated-bad-checksum|repeated-bad-checksum-fallback-bad|fallback-non-sticky|widening-backoff|widening-backoff-explicit|rate-limit-403-retry|rate-limit-429-retry-after|rate-limit-403-reset|sysroot-tli-429-retry-after|permission-403-fail-fast|stage0-latest-403-fallback|alias-retry|bundle-404-no-leak|bundle-404-retry-ok) ;;
                    *) status=404 ;;
                esac
            fi
            for asset in typelisp-stage0-linux typelisp-stage0-windows.exe SHA256SUMS; do
                file=payload
                [ "$asset" != SHA256SUMS ] || file=SHA256SUMS
                jq --arg url "$base/$tag/$asset" --argjson status "$status" --arg file "$file" '. + {($url):{status:$status,file:$file}}' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json"
            done
        done
        case "$scenario" in
            alias-retry)
                jq --arg api "$api" 'with_entries(if (.key|contains("/stage0-latest/")) and (.key|endswith("/typelisp-stage0-linux") or endswith("/typelisp-stage0-windows.exe")) then .value.firstStatus=404 else . end) | .[$api+"/releases?per_page=100&page=1"]={status:503}' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
            fallback-non-sticky)
                jq --arg base "$base" --arg good "$good" 'with_entries(if (.key|contains("/stage0-latest/")) and (.key|endswith("/typelisp-stage0-linux") or endswith("/typelisp-stage0-windows.exe")) then .value.firstStatus=404 elif (.key|startswith($base+"/"+$good+"/")) then .value.status=503 else . end)' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
            pagination|crlf-pagination)
                jq --arg api "$api" --argjson page "$page" '. + {($api+"/releases?per_page=100&page=1"):{status:200,body:([range(100)|{draft:true}]|tojson)},($api+"/releases?per_page=100&page=2"):{status:200,body:($page|tojson)}}' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
            api-failure|compare-failure|dangling-tag)
                endpoint="$api/releases?per_page=100&page=1"
                response_status=503
                if [ "$scenario" != api-failure ]; then endpoint="$api/compare/$bad...main"; fi
                [ "$scenario" != dangling-tag ] || response_status=404
                jq --arg url "$endpoint" --argjson status "$response_status" '.[$url]={status:$status}' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
            bad-checksum|fallback-bad-checksum|repeated-bad-checksum-fallback-bad|repeated-bad-checksum-explicit|empty-asset)
                printf 'corrupted\n' > "$work/corrupt"
                [ "$scenario" != empty-asset ] || : > "$work/corrupt"
                jq 'with_entries(if (.key|endswith("/typelisp-stage0-linux") or endswith("/typelisp-stage0-windows.exe")) then .value.file="corrupt" else . end)' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
            repeated-bad-checksum)
                printf 'corrupted\n' > "$work/corrupt"
                jq 'with_entries(if (.key|contains("/stage0-latest/")) and (.key|endswith("/typelisp-stage0-linux") or endswith("/typelisp-stage0-windows.exe")) then .value.file="corrupt" else . end)' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
            bundle-404-no-leak|widening-backoff)
                jq --arg base "$base" '.[$base+"/stage0-latest/SHA256SUMS"].status=503' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
            widening-backoff-explicit)
                jq --arg base "$base" '.[$base+"/pinned-public/SHA256SUMS"].status=503' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
            rate-limit-403-retry)
                jq 'with_entries(if (.key|contains("/stage0-latest/")) and (.key|endswith("/typelisp-stage0-linux") or endswith("/typelisp-stage0-windows.exe")) then .value.firstStatus=403 | .value.firstBody="{\"message\":\"You have exceeded a secondary rate limit. Please wait a few minutes before you try again.\"}" else . end)' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
            rate-limit-429-retry-after)
                jq 'with_entries(if (.key|contains("/stage0-latest/")) and (.key|endswith("/typelisp-stage0-linux") or endswith("/typelisp-stage0-windows.exe")) then .value.firstStatus=429 | .value.firstHeaders={"Retry-After":"17"} | .value.firstBody="{\"message\":\"API rate limit exceeded\"}" else . end)' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
            rate-limit-403-reset)
                future_reset=$(( $(date -u +%s) + 120 ))
                jq --arg reset "$future_reset" 'with_entries(if (.key|contains("/stage0-latest/")) and (.key|endswith("/typelisp-stage0-linux") or endswith("/typelisp-stage0-windows.exe")) then .value.firstStatus=403 | .value.firstHeaders={"X-RateLimit-Remaining":"0","X-RateLimit-Reset":$reset} | .value.firstBody="{\"message\":\"API rate limit exceeded\"}" else . end)' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
            sysroot-tli-429-retry-after)
                case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) sysroot_triple=x86_64-pc-windows-msvc ;; *) sysroot_triple=x86_64-unknown-linux-gnu ;; esac
                jq --arg url "$base/stage0-latest/typelisp-stdlib-$sysroot_triple.tli" \
                    '.[$url] = {status:404, firstStatus:429, firstHeaders:{"Retry-After":"19"}, firstBody:"{\"message\":\"API rate limit exceeded\"}"}' \
                    "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
            permission-403-fail-fast)
                jq 'with_entries(if (.key|contains("/stage0-latest/")) and (.key|endswith("/typelisp-stage0-linux") or endswith("/typelisp-stage0-windows.exe")) then .value.status=403 | .value.body="{\"message\":\"Resource not accessible by integration\"}" else . end)' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
            stage0-latest-403-fallback)
                jq 'with_entries(if (.key|contains("/stage0-latest/")) and (.key|endswith("/typelisp-stage0-linux") or endswith("/typelisp-stage0-windows.exe")) then .value.status=403 | .value.body="{\"message\":\"You have exceeded a secondary rate limit\"}" else . end)' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
            bundle-404-retry-ok)
                jq --arg base "$base" '.[$base+"/stage0-latest/SHA256SUMS"].firstStatus=503' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
            no-sums|explicit-no-sums)
                jq 'with_entries(if (.key|endswith("/SHA256SUMS")) then .value.status=404 else . end)' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
        esac
        tag=stage0-latest
        [ "$scenario" != explicit-tag ] || tag=pinned-missing
        [ "$scenario" != explicit-no-sums ] || tag=pinned-public
        [ "$scenario" != repeated-bad-checksum-explicit ] || tag=pinned-public
        [ "$scenario" != widening-backoff-explicit ] || tag=pinned-public
        [ "$scenario" != case-variant ] || tag=STAGE0-LATEST
        attempts=1
        retry_delay=0
        case "$scenario" in
            alias-retry|fallback-non-sticky|repeated-bad-checksum-fallback-bad|repeated-bad-checksum-explicit|bundle-404-retry-ok) attempts=2 ;;
            repeated-bad-checksum) attempts=3 ;;
            widening-backoff|widening-backoff-explicit) attempts=5; retry_delay=5 ;;
            rate-limit-403-retry) attempts=2; retry_delay=3 ;;
            rate-limit-429-retry-after|rate-limit-403-reset|sysroot-tli-429-retry-after|stage0-latest-403-fallback) attempts=2; retry_delay=2 ;;
            permission-403-fail-fast) attempts=3; retry_delay=5 ;;
        esac
        bundle_asset=
        case "$scenario" in
            bundle-404-*) bundle_asset=typelisp-stage0-linux-bundle.tar.gz ;;
        esac
        force_crlf=0
        case "$scenario" in crlf-*) force_crlf=1 ;; esac
        status=0
        if [ "$fetcher" = sh ]; then
            PATH="$work/bin:$PATH" FETCH_FIXTURE="$work" FETCH_REAL_JQ="$real_jq" FETCH_CRLF="$force_crlf" TYPELISP_STAGE0_REPO="$repo" TYPELISP_STAGE0_BUNDLE_ASSET="$bundle_asset" TYPELISP_STAGE0_FETCH_ATTEMPTS="$attempts" TYPELISP_STAGE0_FETCH_RETRY_DELAY="$retry_delay" \
                sh "$ROOT/scripts/fetch-stage0.sh" "$tag" "$out" > "$work/result.log" 2>&1 || status=$?
        else
            FETCH_FIXTURE="$work" TYPELISP_STAGE0_REPO="$repo" TYPELISP_STAGE0_BUNDLE_ASSET="$bundle_asset" TYPELISP_STAGE0_FETCH_ATTEMPTS="$attempts" TYPELISP_STAGE0_FETCH_RETRY_DELAY="$retry_delay" \
                pwsh -NoProfile -File "$work/fetch.ps1" "$ROOT/scripts/fetch-stage0.ps1" "$tag" "$out" > "$work/result.log" 2>&1 || status=$?
        fi
        case "$scenario" in
            public|missing|draft|pagination|full-page|dangling-tag|explicit-no-sums|alias-retry|fallback-non-sticky|repeated-bad-checksum|widening-backoff|rate-limit-403-retry|rate-limit-429-retry-after|rate-limit-403-reset|sysroot-tli-429-retry-after|stage0-latest-403-fallback|bundle-404-retry-ok|crlf-candidates|crlf-pagination)
                if [ "$status" -ne 0 ] || ! cmp -s "$work/payload" "$out/$output"; then
                    cat "$work/result.log" >&2
                    echo "stage0 fetch $fetcher/$scenario failed" >&2
                    exit 1
                fi
                case "$scenario" in
                    public|explicit-no-sums|alias-retry|fallback-non-sticky|rate-limit-403-retry|rate-limit-429-retry-after|rate-limit-403-reset|sysroot-tli-429-retry-after|bundle-404-retry-ok) : ;;
                    *) grep -F "falling back to $repo@$good" "$work/result.log" >/dev/null ;;
                esac
                ;;
            *)
                if [ "$status" -eq 0 ] || ! cmp -s "$work/previous" "$out/$output" || [ ! -x "$out/$output" ]; then
                    cat "$work/result.log" >&2
                    echo "stage0 fetch $fetcher/$scenario accepted invalid release or replaced the destination" >&2
                    exit 1
                fi
                ;;
        esac
        case "$scenario" in
            repeated-bad-checksum|widening-backoff|stage0-latest-403-fallback)
                case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) check_asset=typelisp-stage0-windows.exe ;; *) check_asset=typelisp-stage0-linux ;; esac
                latest_calls=$(grep -Fxc "$base/stage0-latest/$check_asset" "$work/calls" || true)
                if [ "$latest_calls" -ne "$attempts" ]; then
                    cat "$work/calls" >&2
                    echo "stage0 fetch $fetcher/$scenario did not exhaust stage0-latest retries before fallback (got $latest_calls, want $attempts)" >&2
                    exit 1
                fi ;;
        esac
        case "$scenario" in
            bundle-404-*)
                if ! grep -F "/stage0-latest/$bundle_asset" "$work/calls" >/dev/null; then
                    cat "$work/calls" >&2
                    echo "stage0 fetch $fetcher/$scenario did not exercise bundle asset download" >&2
                    exit 1
                fi ;;
        esac
        case "$scenario" in
            widening-backoff|widening-backoff-explicit)
                printf '5\n10\n20\n30\n' > "$work/expected-sleeps"
                if ! cmp -s "$work/expected-sleeps" "$work/sleeps"; then
                    cat "$work/sleeps" >&2
                    echo "stage0 fetch $fetcher/$scenario backoff schedule mismatch" >&2
                    exit 1
                fi
                grep -F 'HTTP 503' "$work/result.log" >/dev/null || {
                    cat "$work/result.log" >&2
                    echo "stage0 fetch $fetcher/$scenario did not log HTTP 503" >&2
                    exit 1
                }
                if grep -F 'likely a republish' "$work/result.log" >/dev/null; then
                    cat "$work/result.log" >&2
                    echo "stage0 fetch $fetcher/$scenario misattributed HTTP 503 to republish" >&2
                    exit 1
                fi ;;
            rate-limit-403-retry)
                printf '3\n' > "$work/expected-sleeps"
                cmp -s "$work/expected-sleeps" "$work/sleeps" || { cat "$work/sleeps" >&2; echo "stage0 fetch $fetcher/$scenario sleep mismatch" >&2; exit 1; }
                grep -F 'HTTP 403' "$work/result.log" >/dev/null || { cat "$work/result.log" >&2; echo "stage0 fetch $fetcher/$scenario did not log HTTP 403" >&2; exit 1; }
                ! grep -F 'likely a republish' "$work/result.log" >/dev/null || { cat "$work/result.log" >&2; echo "stage0 fetch $fetcher/$scenario misattributed 403 to republish" >&2; exit 1; } ;;
            rate-limit-429-retry-after)
                printf '17\n' > "$work/expected-sleeps"
                cmp -s "$work/expected-sleeps" "$work/sleeps" || { cat "$work/sleeps" >&2; echo "stage0 fetch $fetcher/$scenario did not honor Retry-After: 17" >&2; exit 1; }
                grep -F 'HTTP 429' "$work/result.log" >/dev/null || { cat "$work/result.log" >&2; echo "stage0 fetch $fetcher/$scenario did not log HTTP 429" >&2; exit 1; }
                ! grep -F 'likely a republish' "$work/result.log" >/dev/null || { cat "$work/result.log" >&2; echo "stage0 fetch $fetcher/$scenario misattributed 429 to republish" >&2; exit 1; } ;;
            rate-limit-403-reset)
                printf '60\n' > "$work/expected-sleeps"
                cmp -s "$work/expected-sleeps" "$work/sleeps" || { cat "$work/sleeps" >&2; echo "stage0 fetch $fetcher/$scenario did not bound X-RateLimit-Reset to 60s" >&2; exit 1; }
                grep -F 'HTTP 403' "$work/result.log" >/dev/null || { cat "$work/result.log" >&2; echo "stage0 fetch $fetcher/$scenario did not log HTTP 403" >&2; exit 1; } ;;
            sysroot-tli-429-retry-after)
                case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) sysroot_triple=x86_64-pc-windows-msvc ;; *) sysroot_triple=x86_64-unknown-linux-gnu ;; esac
                printf '19\n' > "$work/expected-sleeps"
                cmp -s "$work/expected-sleeps" "$work/sleeps" || { cat "$work/sleeps" >&2; echo "stage0 fetch $fetcher/$scenario did not preserve Retry-After: 19 from sysroot .tli 429" >&2; exit 1; }
                grep -F 'HTTP 429' "$work/result.log" >/dev/null || { cat "$work/result.log" >&2; echo "stage0 fetch $fetcher/$scenario did not log HTTP 429" >&2; exit 1; }
                lib_calls=$(grep -Fxc "$base/stage0-latest/libstdlib-$sysroot_triple.a" "$work/calls" || true)
                if [ "$lib_calls" -ne 1 ]; then
                    cat "$work/calls" >&2
                    echo "stage0 fetch $fetcher/$scenario fell through to sysroot .a after .tli 429 (lib calls=$lib_calls)" >&2
                    exit 1
                fi ;;
            permission-403-fail-fast)
                case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) check_asset=typelisp-stage0-windows.exe ;; *) check_asset=typelisp-stage0-linux ;; esac
                perm_calls=$(grep -Fxc "$base/stage0-latest/$check_asset" "$work/calls" || true)
                if [ "$perm_calls" -ne 1 ] || [ -s "$work/sleeps" ]; then
                    cat "$work/calls" "$work/sleeps" >&2
                    echo "stage0 fetch $fetcher/$scenario retried a permission 403 (calls=$perm_calls)" >&2
                    exit 1
                fi
                grep -F 'HTTP 403' "$work/result.log" >/dev/null && grep -F 'Resource not accessible by integration' "$work/result.log" >/dev/null || {
                    cat "$work/result.log" >&2
                    echo "stage0 fetch $fetcher/$scenario did not explain permission 403" >&2
                    exit 1
                }
                ! grep -F 'likely a republish' "$work/result.log" >/dev/null || { cat "$work/result.log" >&2; echo "stage0 fetch $fetcher/$scenario misattributed permission 403 to republish" >&2; exit 1; } ;;
            stage0-latest-403-fallback)
                printf '2\n' > "$work/expected-sleeps"
                cmp -s "$work/expected-sleeps" "$work/sleeps" || { cat "$work/sleeps" >&2; echo "stage0 fetch $fetcher/$scenario sleep mismatch" >&2; exit 1; }
                grep -F 'HTTP 403' "$work/result.log" >/dev/null || { cat "$work/result.log" >&2; echo "stage0 fetch $fetcher/$scenario did not log HTTP 403" >&2; exit 1; } ;;
        esac
        case "$scenario" in
            public|bad-checksum|repeated-bad-checksum-explicit|widening-backoff-explicit|rate-limit-403-retry|rate-limit-429-retry-after|rate-limit-403-reset|sysroot-tli-429-retry-after|permission-403-fail-fast|bundle-404-no-leak|bundle-404-retry-ok|explicit-tag|explicit-no-sums|case-variant)
                if grep -F api.github.com "$work/calls" >/dev/null; then
                    echo "stage0 fetch $fetcher/$scenario unexpectedly selected another release" >&2
                    exit 1
                fi ;;
        esac
        for temp in "$out"/.stage0-download.*; do
            [ ! -e "$temp" ] || { echo "stage0 fetch left temporary state: $temp" >&2; exit 1; }
        done
        echo "stage0 fetch $fetcher/$scenario passed"
    done
done

# --at-commit selects the newest permanent generation built at or before that
# commit, never the mutable stage0-latest (#9823).
at_commit=abcdef0123456789abcdef0123456789abcdef01
at_newer=stage0-20261019-120000-r101
at_ancestor=stage0-20261018-120000-r100
at_older=stage0-20261017-120000-r99
at_sha_newer=1111111111111111111111111111111111111111
at_sha_ancestor=2222222222222222222222222222222222222222
at_sha_older=3333333333333333333333333333333333333333
at_releases=$(jq -n \
    --arg newer "$at_newer" --arg ancestor "$at_ancestor" --arg older "$at_older" \
    --arg sha_newer "$at_sha_newer" --arg sha_ancestor "$at_sha_ancestor" --arg sha_older "$at_sha_older" '
    [{tag_name:$newer, target_commitish:$sha_newer, published_at:"2026-10-19T12:00:00Z"},
     {tag_name:$ancestor, target_commitish:$sha_ancestor, published_at:"2026-10-18T12:00:00Z"},
     {tag_name:$older, target_commitish:$sha_older, published_at:"2026-10-17T12:00:00Z"}] |
    map(. + {draft:false, prerelease:false,
        assets:[{name:"typelisp-stage0-linux",state:"uploaded",size:10},
                {name:"typelisp-stage0-windows.exe",state:"uploaded",size:10},
                {name:"SHA256SUMS",state:"uploaded",size:100}]})')
# The newest release is not an ancestor of the base; of the two ancestors the
# newer one must win. Only the two ancestors can be downloaded, so a wrong
# choice fails instead of merely fetching another tag.
at_responses() {
    jq -n --arg api "$api" --arg base "$base" --arg at "$at_commit" \
        --arg newer "$at_newer" --arg ancestor "$at_ancestor" --arg older "$at_older" \
        --arg sha_ancestor "$at_sha_ancestor" --arg sha_older "$at_sha_older" \
        --argjson releases "$at_releases" --arg mode "$1" '
    def entry($body): {status:200, body:($body|tojson)};
    {
      ($api+"/releases?per_page=100&page=1"):
        (if $mode == "api-failure" then {status:503} else entry($releases) end),
      ($api+"/compare/"+$newer+"..."+$at):
        entry({base_commit:{sha:"0000000000000000000000000000000000000000"},status:"diverged"}),
      ($api+"/compare/"+$ancestor+"..."+$at):
        entry({base_commit:{sha:$sha_ancestor},status:(if $mode == "none" then "diverged" else "ahead" end)}),
      ($api+"/compare/"+$older+"..."+$at):
        entry({base_commit:{sha:$sha_older},status:(if $mode == "none" then "behind" else "ahead" end)}),
      ($base+"/"+$ancestor+"/typelisp-stage0-linux"):{status:200,file:"payload"},
      ($base+"/"+$ancestor+"/typelisp-stage0-windows.exe"):{status:200,file:"payload"},
      ($base+"/"+$ancestor+"/SHA256SUMS"):(if $mode == "missing-sums" then {status:404} else {status:200,file:"SHA256SUMS"} end),
      ($base+"/"+$older+"/typelisp-stage0-linux"):{status:200,file:"payload"},
      ($base+"/"+$older+"/typelisp-stage0-windows.exe"):{status:200,file:"payload"},
      ($base+"/"+$older+"/SHA256SUMS"):{status:200,file:"SHA256SUMS"}
    }' > "$work/responses.json"
}
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) at_output=typelisp.exe ;; *) at_output=typelisp ;; esac
for fetcher in $fetchers; do
    for at_mode in choose api-retry api-perm-403 none api-failure missing-sums invalid; do
        out="$work/at-$fetcher-$at_mode"
        mkdir "$out"
        printf 'previous compiler\n' > "$out/$at_output"
        chmod +x "$out/$at_output"
        : > "$work/calls"
        : > "$work/sleeps"
        at_responses "$at_mode"
        at_attempts=1
        at_delay=0
        case "$at_mode" in
            api-retry)
                at_attempts=3
                at_delay=2
                jq --arg api "$api" --arg ancestor "$at_ancestor" --arg at "$at_commit" '
                    .[$api+"/releases?per_page=100&page=1"].firstStatus = 429 |
                    .[$api+"/releases?per_page=100&page=1"].firstHeaders = {"Retry-After":"11"} |
                    .[$api+"/releases?per_page=100&page=1"].firstBody = "{\"message\":\"API rate limit exceeded\"}" |
                    .[$api+"/compare/"+$ancestor+"..."+$at].firstStatus = 403 |
                    .[$api+"/compare/"+$ancestor+"..."+$at].firstBody = "{\"message\":\"You have exceeded a secondary rate limit\"}"
                ' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
            api-perm-403)
                at_attempts=3
                at_delay=5
                jq --arg api "$api" '
                    .[$api+"/releases?per_page=100&page=1"] = {status:403, body:"{\"message\":\"Resource not accessible by integration\"}"}
                ' "$work/responses.json" > "$work/next.json"
                mv "$work/next.json" "$work/responses.json" ;;
        esac
        status=0
        requested_commit=$at_commit
        [ "$at_mode" != invalid ] || requested_commit=
        (
            export FETCH_FIXTURE="$work" FETCH_EXPECTED_TOKEN=fixture-token
            export TYPELISP_STAGE0_REPO="$repo" TYPELISP_STAGE0_FETCH_ATTEMPTS="$at_attempts" TYPELISP_STAGE0_FETCH_RETRY_DELAY="$at_delay"
            export TYPELISP_STAGE0_API_TOKEN= GH_TOKEN=fixture-token
            if [ "$fetcher" = sh ]; then
                PATH="$work/bin:$PATH" FETCH_REAL_JQ="$real_jq" FETCH_CRLF=0 \
                    sh "$ROOT/scripts/fetch-stage0.sh" --at-commit "$requested_commit" "$out"
            else
                GH_TOKEN= GITHUB_TOKEN=fixture-token pwsh -NoProfile -File "$work/fetch.ps1" \
                    "$ROOT/scripts/fetch-stage0.ps1" "$requested_commit" "$out" -PinCommit
            fi
        ) > "$work/result.log" 2>&1 || status=$?
        case "$at_mode" in
            choose|api-retry)
                if [ "$status" -ne 0 ] || ! cmp -s "$work/payload" "$out/$at_output"; then
                    cat "$work/result.log" >&2
                    echo "stage0 fetch $fetcher/at-commit-$at_mode failed" >&2
                    exit 1
                fi
                grep -F "newest permanent release at or before $at_commit is $at_ancestor" "$work/result.log" >/dev/null || {
                    cat "$work/result.log" >&2
                    echo "stage0 fetch $fetcher/at-commit-$at_mode did not name the newest ancestor" >&2
                    exit 1
                }
                grep -F "/$at_ancestor/typelisp" "$work/calls" >/dev/null || {
                    cat "$work/calls" >&2
                    echo "stage0 fetch $fetcher/at-commit-$at_mode did not download the newest ancestor" >&2
                    exit 1
                }
                if grep -E "/($at_newer|$at_older)/" "$work/calls" >/dev/null; then
                    cat "$work/calls" >&2
                    echo "stage0 fetch $fetcher/at-commit-$at_mode downloaded another generation" >&2
                    exit 1
                fi
                if [ "$at_mode" = api-retry ]; then
                    printf '11\n2\n' > "$work/expected-sleeps"
                    if ! cmp -s "$work/expected-sleeps" "$work/sleeps"; then
                        cat "$work/sleeps" >&2
                        echo "stage0 fetch $fetcher/at-commit-$at_mode retry delay mismatch" >&2
                        exit 1
                    fi
                fi
                ;;
            *)
                if [ "$status" -eq 0 ] || ! cmp -s "$work/previous" "$out/$at_output" || [ ! -x "$out/$at_output" ]; then
                    cat "$work/result.log" >&2
                    echo "stage0 fetch $fetcher/at-commit-$at_mode accepted an unusable selection" >&2
                    exit 1
                fi
                case "$at_mode/$fetcher" in
                    api-failure/sh) expected='cannot list permanent stage0 releases' ;;
                    api-failure/ps1) expected='fixture HTTP failure' ;;
                    api-perm-403/*) expected='HTTP 403' ;;
                    none/sh) expected='refusing the mutable stage0-latest' ;;
                    none/ps1) expected='ancestor of it' ;;
                    missing-sums/*) expected='SHA256SUMS' ;;
                    invalid/*) expected='needs a lowercase 40-digit commit id' ;;
                esac
                if ! grep -F "$expected" "$work/result.log" >/dev/null; then
                    cat "$work/result.log" >&2
                    echo "stage0 fetch $fetcher/at-commit-$at_mode did not explain the failure" >&2
                    exit 1
                fi
                if [ "$at_mode" = api-perm-403 ]; then
                    api_calls=$(grep -Fc "$api/releases?per_page=100&page=1" "$work/calls" || true)
                    if [ "$api_calls" -ne 1 ] || [ -s "$work/sleeps" ]; then
                        cat "$work/calls" "$work/sleeps" >&2
                        echo "stage0 fetch $fetcher/at-commit-$at_mode retried a permission 403 (calls=$api_calls)" >&2
                        exit 1
                    fi
                fi
                if [ "$at_mode" = invalid ] && [ -s "$work/calls" ]; then
                    echo "stage0 fetch $fetcher/at-commit-$at_mode made a request for an invalid commit" >&2
                    exit 1
                fi
                if grep -F "/stage0-latest/" "$work/calls" >/dev/null; then
                    cat "$work/calls" >&2
                    echo "stage0 fetch $fetcher/at-commit-$at_mode fell back to stage0-latest" >&2
                    exit 1
                fi
                ;;
        esac
        for temp in "$out"/.stage0-download.*; do
            [ ! -e "$temp" ] || { echo "stage0 fetch left temporary state: $temp" >&2; exit 1; }
        done
        echo "stage0 fetch $fetcher/at-commit-$at_mode passed"
    done
done

# --at-commit prefers local `git merge-base --is-ancestor` to skip non-ancestors
# locally, and only skips `/compare/` on an ancestor when the local tag
# `refs/tags/<tag>^{commit}` exists and matches `target_commitish`; when the
# local tag is absent, it verifies the winning candidate via `/compare/` so
# deleted (dangling) or retargeted (moved) remote tags are still rejected.
local_git="$work/local-git"
git init -q "$local_git"
git -C "$local_git" config user.email "fixture@example.com"
git -C "$local_git" config user.name "Fixture"
printf '1\n' > "$local_git/f"
git -C "$local_git" add f && git -C "$local_git" commit -q -m older
lg_older=$(git -C "$local_git" rev-parse HEAD)
printf '2\n' > "$local_git/f"
git -C "$local_git" add f && git -C "$local_git" commit -q -m ancestor
lg_ancestor=$(git -C "$local_git" rev-parse HEAD)
printf '3\n' > "$local_git/f"
git -C "$local_git" add f && git -C "$local_git" commit -q -m target
lg_target=$(git -C "$local_git" rev-parse HEAD)
printf '4\n' > "$local_git/f"
git -C "$local_git" add f && git -C "$local_git" commit -q -m newer
lg_newer=$(git -C "$local_git" rev-parse HEAD)
lg_releases=$(jq -n \
    --arg newer "$at_newer" --arg ancestor "$at_ancestor" --arg older "$at_older" \
    --arg sha_newer "$lg_newer" --arg sha_ancestor "$lg_ancestor" --arg sha_older "$lg_older" '
    [{tag_name:$newer, target_commitish:$sha_newer, published_at:"2026-10-19T12:00:00Z"},
     {tag_name:$ancestor, target_commitish:$sha_ancestor, published_at:"2026-10-18T12:00:00Z"},
     {tag_name:$older, target_commitish:$sha_older, published_at:"2026-10-17T12:00:00Z"}] |
    map(. + {draft:false, prerelease:false,
        assets:[{name:"typelisp-stage0-linux",state:"uploaded",size:10},
                {name:"typelisp-stage0-windows.exe",state:"uploaded",size:10},
                {name:"SHA256SUMS",state:"uploaded",size:100}]})')
for local_mode in tag-present tag-absent tag-absent-dangling tag-absent-moved; do
    git -C "$local_git" tag -d "$at_ancestor" >/dev/null 2>&1 || true
    git -C "$local_git" tag -d "$at_older" >/dev/null 2>&1 || true
    if [ "$local_mode" = tag-present ]; then
        git -C "$local_git" tag "$at_ancestor" "$lg_ancestor"
    fi
    jq -n --arg api "$api" --arg base "$base" \
        --arg ancestor "$at_ancestor" --arg older "$at_older" --arg target "$lg_target" \
        --arg sha_ancestor "$lg_ancestor" --arg sha_older "$lg_older" \
        --argjson releases "$lg_releases" --arg mode "$local_mode" '
        def entry($body): {status:200, body:($body|tojson)};
        {
            ($api+"/releases?per_page=100&page=1"): entry($releases),
            ($base+"/"+$ancestor+"/typelisp-stage0-linux"): {status:200, file:"payload"},
            ($base+"/"+$ancestor+"/typelisp-stage0-windows.exe"): {status:200, file:"payload"},
            ($base+"/"+$ancestor+"/SHA256SUMS"): {status:200, file:"SHA256SUMS"},
            ($base+"/"+$older+"/typelisp-stage0-linux"): {status:200, file:"payload"},
            ($base+"/"+$older+"/typelisp-stage0-windows.exe"): {status:200, file:"payload"},
            ($base+"/"+$older+"/SHA256SUMS"): {status:200, file:"SHA256SUMS"}
        } + (
            if $mode == "tag-absent" then {
                ($api+"/compare/"+$ancestor+"..."+$target): entry({base_commit:{sha:$sha_ancestor}, status:"ahead"})
            } elif $mode == "tag-absent-dangling" then {
                ($api+"/compare/"+$ancestor+"..."+$target): {status:404},
                ($api+"/compare/"+$older+"..."+$target): entry({base_commit:{sha:$sha_older}, status:"ahead"})
            } elif $mode == "tag-absent-moved" then {
                ($api+"/compare/"+$ancestor+"..."+$target): entry({base_commit:{sha:"0000000000000000000000000000000000000000"}, status:"ahead"}),
                ($api+"/compare/"+$older+"..."+$target): entry({base_commit:{sha:$sha_older}, status:"ahead"})
            } else {} end
        )' > "$work/responses.json"
    for fetcher in $fetchers; do
        out="$work/at-$fetcher-local-merge-base-$local_mode"
        mkdir "$out"
        : > "$work/calls"
        : > "$work/sleeps"
        status=0
        (
            export GIT_DIR="$local_git/.git"
            export FETCH_FIXTURE="$work" FETCH_EXPECTED_TOKEN=fixture-token
            export TYPELISP_STAGE0_REPO="$repo" TYPELISP_STAGE0_FETCH_ATTEMPTS=1 TYPELISP_STAGE0_FETCH_RETRY_DELAY=0
            export TYPELISP_STAGE0_API_TOKEN= GH_TOKEN=fixture-token
            if [ "$fetcher" = sh ]; then
                PATH="$work/bin:$PATH" FETCH_REAL_JQ="$real_jq" FETCH_CRLF=0 \
                    sh "$ROOT/scripts/fetch-stage0.sh" --at-commit "$lg_target" "$out"
            else
                GH_TOKEN= GITHUB_TOKEN=fixture-token pwsh -NoProfile -File "$work/fetch.ps1" \
                    "$ROOT/scripts/fetch-stage0.ps1" "$lg_target" "$out" -PinCommit
            fi
        ) > "$work/result.log" 2>&1 || status=$?
        if [ "$status" -ne 0 ] || ! cmp -s "$work/payload" "$out/$at_output"; then
            cat "$work/result.log" "$work/calls" >&2
            echo "stage0 fetch $fetcher/at-commit-local-merge-base-$local_mode failed" >&2
            exit 1
        fi
        if grep -F "/compare/$at_newer..." "$work/calls" >/dev/null; then
            cat "$work/calls" >&2
            echo "stage0 fetch $fetcher/at-commit-local-merge-base-$local_mode did not skip non-ancestor locally" >&2
            exit 1
        fi
        api_total=$(grep -Fc 'api.github.com' "$work/calls" || true)
        compare_total=$(grep -Fc '/compare/' "$work/calls" || true)
        case "$local_mode" in
            tag-present)
                if [ "$api_total" -ne 1 ] || [ "$compare_total" -ne 0 ]; then
                    cat "$work/calls" >&2
                    echo "stage0 fetch $fetcher/at-commit-local-merge-base-$local_mode expected 1 API call and 0 /compare/ (got api=$api_total compare=$compare_total)" >&2
                    exit 1
                fi
                grep -F "/$at_ancestor/typelisp" "$work/calls" >/dev/null || {
                    cat "$work/calls" >&2
                    echo "stage0 fetch $fetcher/at-commit-local-merge-base-$local_mode did not download $at_ancestor" >&2
                    exit 1
                } ;;
            tag-absent)
                if [ "$api_total" -ne 2 ] || [ "$compare_total" -ne 1 ] || ! grep -F "/compare/$at_ancestor...$lg_target" "$work/calls" >/dev/null; then
                    cat "$work/calls" >&2
                    echo "stage0 fetch $fetcher/at-commit-local-merge-base-$local_mode expected 1 /compare/ for $at_ancestor (got api=$api_total compare=$compare_total)" >&2
                    exit 1
                fi
                grep -F "/$at_ancestor/typelisp" "$work/calls" >/dev/null || {
                    cat "$work/calls" >&2
                    echo "stage0 fetch $fetcher/at-commit-local-merge-base-$local_mode did not download $at_ancestor" >&2
                    exit 1
                } ;;
            tag-absent-dangling|tag-absent-moved)
                if [ "$api_total" -ne 3 ] || [ "$compare_total" -ne 2 ]; then
                    cat "$work/calls" >&2
                    echo "stage0 fetch $fetcher/at-commit-local-merge-base-$local_mode expected 2 /compare/ calls (got api=$api_total compare=$compare_total)" >&2
                    exit 1
                fi
                if grep -F "/$at_ancestor/typelisp" "$work/calls" >/dev/null || ! grep -F "/$at_older/typelisp" "$work/calls" >/dev/null; then
                    cat "$work/calls" >&2
                    echo "stage0 fetch $fetcher/at-commit-local-merge-base-$local_mode did not reject $at_ancestor and select $at_older" >&2
                    exit 1
                fi ;;
        esac
        echo "stage0 fetch $fetcher/at-commit-local-merge-base-$local_mode passed"
    done
done

case "$(uname -s)" in
    Linux*)
        jq -n --arg base "$base" '{
            ($base+"/stage0-latest/typelisp-stage0-linux"):{status:200,file:"payload"},
            ($base+"/stage0-latest/SHA256SUMS"):{status:200,file:"SHA256SUMS"}
        }' > "$work/responses.json"
        real_mv=$(command -v mv)
        cat > "$work/bin/mv" <<'OBSERVE_PUBLICATION'
#!/usr/bin/env sh
set -eu
"$FETCH_REAL_MV" "$@"
for destination do :; done
if [ "$destination" = "$FETCH_PUBLICATION_DEST" ]; then
    # Observe the published file before the installer can change it again.
    if [ -s "$destination" ] && [ -x "$destination" ] && cmp -s "$FETCH_FIXTURE/payload" "$destination"; then
        printf 'ready\n' >> "$FETCH_FIXTURE/publication-observations"
    else
        printf 'not-ready\n' >> "$FETCH_FIXTURE/publication-observations"
    fi
fi
OBSERVE_PUBLICATION
        chmod +x "$work/bin/mv"
        # Both installers must publish one complete executable asset: the shell
        # rename is observed through mv, the PowerShell rename through the mock
        # Get-Item it runs on the destination right after publishing, and a
        # reader may never see a missing, partial or unexecutable seed.
        # Each concurrent pwsh gets its own cache: two pwsh processes exiting
        # together corrupt the shared startup JIT profile, and every later pwsh
        # then aborts before running a line of the installer.
        fetch_concurrently() {
            case "$1" in
                sh) PATH="$work/bin:$PATH" FETCH_FIXTURE="$work" FETCH_REAL_JQ="$real_jq" FETCH_CRLF=0 \
                        FETCH_REAL_MV="$real_mv" FETCH_PUBLICATION_DEST="$concurrent_out/typelisp" \
                        TYPELISP_STAGE0_REPO="$repo" TYPELISP_STAGE0_FETCH_ATTEMPTS=1 TYPELISP_STAGE0_FETCH_RETRY_DELAY=0 \
                        sh "$ROOT/scripts/fetch-stage0.sh" stage0-latest "$concurrent_out" ;;
                ps1) XDG_CACHE_HOME=$(mktemp -d "$work/pwsh-cache.XXXXXX") \
                        PATH="$work/bin:$PATH" FETCH_FIXTURE="$work" FETCH_PUBLICATION_DEST="$concurrent_out/typelisp" \
                        TYPELISP_STAGE0_REPO="$repo" TYPELISP_STAGE0_FETCH_ATTEMPTS=1 TYPELISP_STAGE0_FETCH_RETRY_DELAY=0 \
                        pwsh -NoProfile -File "$work/fetch.ps1" "$ROOT/scripts/fetch-stage0.ps1" stage0-latest "$concurrent_out" ;;
            esac
        }
        pairs=sh-sh
        if command -v pwsh >/dev/null 2>&1; then pairs='sh-sh sh-ps1 ps1-ps1'; fi
        for pair in $pairs; do
            concurrent_out="$work/concurrent $pair"
            mkdir "$concurrent_out"
            : > "$work/calls"
            : > "$work/publication-observations"
            fetch_concurrently "${pair%%-*}" > "$work/first.log" 2>&1 & first=$!
            fetch_concurrently "${pair#*-}" > "$work/second.log" 2>&1 & second=$!
            first_status=0
            wait "$first" || first_status=$?
            second_status=0
            wait "$second" || second_status=$?
            printf 'ready\nready\n' > "$work/expected-publications"
            if [ "$first_status" -ne 0 ] || [ "$second_status" -ne 0 ] || \
                ! cmp -s "$work/expected-publications" "$work/publication-observations"; then
                cat "$work/first.log" "$work/second.log" "$work/publication-observations" >&2
                echo "stage0 fetch $pair/concurrent-publication exposed an unusable compiler" >&2
                exit 1
            fi
            cmp "$work/payload" "$concurrent_out/typelisp"
            [ -x "$concurrent_out/typelisp" ]
            for temp in "$concurrent_out"/.stage0-download.*; do
                [ ! -e "$temp" ] || { echo "stage0 fetch left temporary state: $temp" >&2; exit 1; }
            done
            echo "stage0 fetch $pair/concurrent-publication passed"
        done

        cat > "$work/bin/chmod" <<'DENY_PERMISSION'
#!/usr/bin/env sh
exit 73
DENY_PERMISSION
        chmod +x "$work/bin/chmod"
        for fetcher in $fetchers; do
            concurrent_out="$work/permission $fetcher"
            mkdir "$concurrent_out"
            cp "$work/previous" "$concurrent_out/typelisp"
            chmod +x "$concurrent_out/typelisp"
            status=0
            fetch_concurrently "$fetcher" > "$work/permission-$fetcher.log" 2>&1 || status=$?
            if [ "$status" -eq 0 ] || ! cmp -s "$work/previous" "$concurrent_out/typelisp" || [ ! -x "$concurrent_out/typelisp" ]; then
                cat "$work/permission-$fetcher.log" >&2
                echo "stage0 fetch $fetcher/permission-failure replaced the usable compiler" >&2
                exit 1
            fi
            if [ "$fetcher" = ps1 ] && { ! grep -F 'chmod +x failed' "$work/permission-$fetcher.log" >/dev/null || ! grep -F 'exit 73' "$work/permission-$fetcher.log" >/dev/null; }; then
                cat "$work/permission-$fetcher.log" >&2
                echo "stage0 fetch $fetcher/permission-failure hid the chmod failure" >&2
                exit 1
            fi
            for temp in "$concurrent_out"/.stage0-download.*; do
                [ ! -e "$temp" ] || { echo "stage0 fetch left temporary state: $temp" >&2; exit 1; }
            done
            echo "stage0 fetch $fetcher/permission-failure passed"
        done
        ;;
esac
