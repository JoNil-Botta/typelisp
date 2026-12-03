#!/usr/bin/env sh
set -eu

# fetch-stage0.sh - download the published stage0 compiler for this host.
#
# Defaults to the mutable stage0-latest release, using release asset URLs rather
# than git tags so local tag state cannot make the "latest" pointer stale.
# --at-commit COMMIT instead selects the newest permanent generation built at or
# before that commit, for building old sources that a newer stage0 may reject.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

usage() {
    cat >&2 <<'EOF'
usage: scripts/fetch-stage0.sh [tag | --at-commit COMMIT] [output-dir]

Downloads the current host's stage0 compiler from a GitHub release. On Linux,
the script prefers the bundled stage0 asset and falls back to the legacy
single-file asset when the bundle is not present.

Options:
  --at-commit COMMIT
              download the newest permanent stage0-<date>-r<run> release built
              from COMMIT or an ancestor of it, so that stage0 can build that
              commit; never the mutable stage0-latest, which may have been
              rebuilt from a newer commit. Fails when no such release exists.

Defaults:
  tag:        ${TYPELISP_STAGE0_TAG:-stage0-latest}
  output-dir: ${TYPELISP_STAGE0_DIR:-target/stage0}
  repo:       ${TYPELISP_STAGE0_REPO:-JoNil-Botta/typelisp}

The downloaded binary is written as:
  target/stage0/typelisp      on Linux
  target/stage0/typelisp.exe  on Windows Git Bash/MSYS/Cygwin
EOF
}

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    usage
    exit 0
fi

AT_COMMIT=
if [ "${1:-}" = --at-commit ]; then
    [ "$#" -ge 2 ] || { usage; exit 2; }
    AT_COMMIT=$2
    case "$AT_COMMIT" in
        *[!0-9a-f]*) valid_commit=0 ;;
        *) valid_commit=1 ;;
    esac
    if [ "$valid_commit" -eq 0 ] || [ "${#AT_COMMIT}" -ne 40 ]; then
        echo "--at-commit needs a lowercase 40-digit commit id: $AT_COMMIT" >&2
        exit 2
    fi
    shift 2
    [ "$#" -le 1 ] || { usage; exit 2; }
    TAG=
    OUT_DIR=${1:-${TYPELISP_STAGE0_DIR:-target/stage0}}
else
    [ "$#" -le 2 ] || { usage; exit 2; }
    TAG=${1:-${TYPELISP_STAGE0_TAG:-stage0-latest}}
    OUT_DIR=${2:-${TYPELISP_STAGE0_DIR:-target/stage0}}
fi
REQUESTED_TAG=$TAG
REQUIRE_SUMS=0
[ "$TAG" != stage0-latest ] || REQUIRE_SUMS=1
REPO=${TYPELISP_STAGE0_REPO:-JoNil-Botta/typelisp}
API_TOKEN=${TYPELISP_STAGE0_API_TOKEN:-${GH_TOKEN:-${GITHUB_TOKEN:-}}}

if [ -z "$AT_COMMIT" ]; then
    case "$TAG" in
        "")
            echo "stage0 tag must not be empty" >&2
            exit 2
            ;;
    esac
fi

case "$(uname -s)" in
    Linux*)
        SINGLE_ASSET=typelisp-stage0-linux
        BUNDLE_ASSET=${TYPELISP_STAGE0_BUNDLE_ASSET:-}
        OUTPUT=typelisp
        NEED_EXEC=1
        SYSROOT_TRIPLE=x86_64-unknown-linux-gnu
        ;;
    MINGW* | MSYS* | CYGWIN*)
        SINGLE_ASSET=typelisp-stage0-windows.exe
        BUNDLE_ASSET=
        OUTPUT=typelisp.exe
        NEED_EXEC=0
        SYSROOT_TRIPLE=x86_64-pc-windows-msvc
        ;;
    *)
        echo "stage0 fetch is unsupported on this host: $(uname -s)" >&2
        exit 1
        ;;
esac
SYSROOT_TLI_ASSET="typelisp-stdlib-$SYSROOT_TRIPLE.tli"
SYSROOT_LIB_ASSET="libstdlib-$SYSROOT_TRIPLE.a"

if ! command -v curl >/dev/null 2>&1; then
    echo "stage0 fetch requires curl" >&2
    exit 1
fi

mkdir -p "$OUT_DIR"
TMP_DIR="$OUT_DIR/.stage0-download.$$"
rm -rf "$TMP_DIR"
mkdir -p "$TMP_DIR"
trap 'rm -rf "$TMP_DIR"' EXIT HUP INT TERM

FETCH_ATTEMPTS=${TYPELISP_STAGE0_FETCH_ATTEMPTS:-6}
FETCH_RETRY_DELAY=${TYPELISP_STAGE0_FETCH_RETRY_DELAY:-5}
case "$FETCH_ATTEMPTS" in '' | 0* | *[!0-9]*) FETCH_ATTEMPTS=6 ;; esac
case "$FETCH_RETRY_DELAY" in '' | *[!0-9]*) FETCH_RETRY_DELAY=5 ;; esac
MAX_RETRY_AFTER=60
[ "$FETCH_RETRY_DELAY" -le "$MAX_RETRY_AFTER" ] || MAX_RETRY_AFTER=$FETCH_RETRY_DELAY

SUMS_TMP="$TMP_DIR/SHA256SUMS"
SUMS_SELECTED="$TMP_DIR/SHA256SUMS.selected"
DEST="$OUT_DIR/$OUTPUT"
ASSET=
ASSET_TMP=
ASSET_KIND=single
LAST_HTTP_STATUS=
LAST_HTTP_REASON=
LAST_RETRYABLE=1
LAST_RETRY_AFTER=
LAST_AUTH_FAILURE=0
LAST_TRANSIENT_HTTP=0
AUTH_FAILURE=0
NON_RETRYABLE_HTTP=0
TRANSIENT_HTTP_FAILURE=0
RELEASE_MISSING=0
CHECKSUM_MISMATCH=0

retry_delay_for_attempt() {
    _rdfa_attempt=$1
    _rdfa_hint=${2:-}
    _rdfa_delay=$FETCH_RETRY_DELAY
    if [ "$_rdfa_delay" -gt 0 ]; then
        _rdfa_cap=30
        [ "$_rdfa_delay" -le "$_rdfa_cap" ] || _rdfa_cap=$_rdfa_delay
        _rdfa_i=1
        while [ "$_rdfa_i" -lt "$_rdfa_attempt" ] && [ "$_rdfa_delay" -lt "$_rdfa_cap" ]; do
            _rdfa_delay=$((_rdfa_delay * 2))
            _rdfa_i=$((_rdfa_i + 1))
        done
        [ "$_rdfa_delay" -le "$_rdfa_cap" ] || _rdfa_delay=$_rdfa_cap
    else
        _rdfa_delay=0
    fi
    case "$_rdfa_hint" in
        '' | *[!0-9]*) ;;
        *)
            _rdfa_hint=$(printf '%s\n' "$_rdfa_hint" | awk '{printf "%d\n", $1 + 0}')
            if [ "$_rdfa_hint" -gt "$MAX_RETRY_AFTER" ]; then
                _rdfa_hint=$MAX_RETRY_AFTER
            fi
            if [ "$_rdfa_hint" -gt "$_rdfa_delay" ]; then
                _rdfa_delay=$_rdfa_hint
            fi
            ;;
    esac
    printf '%s\n' "$_rdfa_delay"
}

extract_last_http_headers() {
    _elhh_in=$1
    _elhh_out=$2
    if [ ! -s "$_elhh_in" ]; then
        : > "$_elhh_out"
        return 0
    fi
    awk '
        BEGIN { block = "" }
        /^HTTP\// { block = $0 "\n"; next }
        { block = block $0 "\n" }
        END { printf "%s", block }
    ' "$_elhh_in" | tr -d '\r' > "$_elhh_out"
}

header_value() {
    _hv_file=$1
    _hv_key=$2
    [ -s "$_hv_file" ] || return 0
    awk -v key="$_hv_key" '
        BEGIN { key = tolower(key); val = "" }
        {
            idx = index($0, ":")
            if (idx > 0) {
                k = tolower(substr($0, 1, idx - 1))
                if (k == key) {
                    v = substr($0, idx + 1)
                    sub(/^[[:space:]]+/, "", v)
                    sub(/[[:space:]]+$/, "", v)
                    val = v
                }
            }
        }
        END { if (val != "") print val }
    ' "$_hv_file"
}

parse_retry_after_seconds() {
    _pras_raw=$1
    [ -n "$_pras_raw" ] || return 0
    case "$_pras_raw" in
        *[!0-9]*)
            _pras_target=$(date -u -d "$_pras_raw" +%s 2>/dev/null || true)
            _pras_now=$(date -u +%s 2>/dev/null || true)
            case "$_pras_target" in '' | *[!0-9]*) return 0 ;; esac
            case "$_pras_now" in '' | *[!0-9]*) return 0 ;; esac
            _pras_diff=$((_pras_target - _pras_now))
            if [ "$_pras_diff" -le 0 ]; then
                printf '0\n'
            elif [ "$_pras_diff" -gt "$MAX_RETRY_AFTER" ]; then
                printf '%s\n' "$MAX_RETRY_AFTER"
            else
                printf '%s\n' "$_pras_diff"
            fi
            ;;
        *)
            _pras_secs=$(printf '%s\n' "$_pras_raw" | awk '{printf "%d\n", $1 + 0}')
            if [ "$_pras_secs" -gt "$MAX_RETRY_AFTER" ]; then
                printf '%s\n' "$MAX_RETRY_AFTER"
            else
                printf '%s\n' "$_pras_secs"
            fi
            ;;
    esac
}

parse_ratelimit_reset_seconds() {
    _prrs_raw=$1
    case "$_prrs_raw" in '' | *[!0-9]*) return 0 ;; esac
    _prrs_now=$(date -u +%s 2>/dev/null || true)
    case "$_prrs_now" in '' | *[!0-9]*) return 0 ;; esac
    _prrs_reset=$(printf '%s\n' "$_prrs_raw" | awk '{printf "%d\n", $1 + 0}')
    _prrs_diff=$((_prrs_reset - _prrs_now))
    if [ "$_prrs_diff" -le 0 ]; then
        return 0
    elif [ "$_prrs_diff" -gt "$MAX_RETRY_AFTER" ]; then
        printf '%s\n' "$MAX_RETRY_AFTER"
    else
        printf '%s\n' "$_prrs_diff"
    fi
}

summarize_error_body() {
    _seb_file=$1
    [ -s "$_seb_file" ] || return 0
    _seb_msg=
    if command -v jq >/dev/null 2>&1; then
        _seb_msg=$(jq -r 'if type == "object" and (.message | type == "string") then .message else empty end' "$_seb_file" 2>/dev/null || true)
    fi
    if [ -z "$_seb_msg" ]; then
        _seb_msg=$(head -c 4096 "$_seb_file" 2>/dev/null | tr '\r\n' '  ' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | cut -c 1-160 || true)
    else
        _seb_msg=$(printf '%s' "$_seb_msg" | tr '\r\n' '  ' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | cut -c 1-160 || true)
    fi
    printf '%s' "$_seb_msg"
}

classify_http_failure() {
    _chf_rc=$1
    _chf_code=$2
    _chf_hdr=$3
    _chf_body=$4
    _chf_err=$5

    LAST_HTTP_STATUS=
    LAST_HTTP_REASON=
    LAST_RETRYABLE=0
    LAST_RETRY_AFTER=
    LAST_AUTH_FAILURE=0
    LAST_TRANSIENT_HTTP=0

    _chf_retry_after=$(header_value "$_chf_hdr" "retry-after")
    _chf_rl_rem=$(header_value "$_chf_hdr" "x-ratelimit-remaining")
    _chf_rl_reset=$(header_value "$_chf_hdr" "x-ratelimit-reset")
    _chf_snippet=$(summarize_error_body "$_chf_body")

    case "$_chf_code" in
        [45][0-9][0-9]) ;;
        *)
            LAST_HTTP_STATUS=000
            LAST_RETRYABLE=1
            LAST_TRANSIENT_HTTP=1
            _chf_err_msg=$(summarize_error_body "$_chf_err")
            if [ -n "$_chf_err_msg" ]; then
                LAST_HTTP_REASON="transport error (curl exit $_chf_rc: $_chf_err_msg)"
            else
                LAST_HTTP_REASON="transport error (curl exit $_chf_rc)"
            fi
            return 0
            ;;
    esac

    LAST_HTTP_STATUS=$_chf_code
    case "$_chf_code" in
        429)
            LAST_RETRYABLE=1
            LAST_TRANSIENT_HTTP=1
            if [ -n "$_chf_retry_after" ]; then
                LAST_RETRY_AFTER=$(parse_retry_after_seconds "$_chf_retry_after")
            elif [ -n "$_chf_rl_reset" ]; then
                LAST_RETRY_AFTER=$(parse_ratelimit_reset_seconds "$_chf_rl_reset")
            fi
            if [ -n "$_chf_snippet" ]; then
                LAST_HTTP_REASON="HTTP 429 (rate limited: $_chf_snippet)"
            else
                LAST_HTTP_REASON="HTTP 429 (rate limited)"
            fi
            ;;
        403)
            _chf_is_rl=0
            if [ -n "$_chf_retry_after" ] || [ "$_chf_rl_rem" = 0 ]; then
                _chf_is_rl=1
            elif [ -s "$_chf_body" ] &&
                head -c 8192 "$_chf_body" 2>/dev/null | grep -Eiq \
                    'secondary rate limit|rate limit exceeded|api rate limit|abuse detection|too many requests|try again later|please wait a few minutes|temporarily unavailable'; then
                _chf_is_rl=1
            fi
            if [ "$_chf_is_rl" -eq 1 ]; then
                LAST_RETRYABLE=1
                LAST_TRANSIENT_HTTP=1
                if [ -n "$_chf_retry_after" ]; then
                    LAST_RETRY_AFTER=$(parse_retry_after_seconds "$_chf_retry_after")
                elif [ -n "$_chf_rl_reset" ]; then
                    LAST_RETRY_AFTER=$(parse_ratelimit_reset_seconds "$_chf_rl_reset")
                fi
                if [ -n "$_chf_snippet" ]; then
                    LAST_HTTP_REASON="HTTP 403 (rate limit: $_chf_snippet)"
                else
                    LAST_HTTP_REASON="HTTP 403 (rate limit)"
                fi
            else
                LAST_RETRYABLE=0
                LAST_AUTH_FAILURE=1
                if [ -n "$_chf_snippet" ]; then
                    LAST_HTTP_REASON="HTTP 403 (permission/auth error: $_chf_snippet)"
                else
                    LAST_HTTP_REASON="HTTP 403 (permission/auth error)"
                fi
            fi
            ;;
        401)
            LAST_RETRYABLE=0
            LAST_AUTH_FAILURE=1
            if [ -n "$_chf_snippet" ]; then
                LAST_HTTP_REASON="HTTP 401 (authentication error: $_chf_snippet)"
            else
                LAST_HTTP_REASON="HTTP 401 (authentication error)"
            fi
            ;;
        404)
            LAST_RETRYABLE=1
            LAST_HTTP_REASON="HTTP 404 (not found)"
            ;;
        408 | 5[0-9][0-9])
            LAST_RETRYABLE=1
            LAST_TRANSIENT_HTTP=1
            if [ -n "$_chf_retry_after" ]; then
                LAST_RETRY_AFTER=$(parse_retry_after_seconds "$_chf_retry_after")
            fi
            if [ -n "$_chf_snippet" ]; then
                LAST_HTTP_REASON="HTTP $_chf_code ($_chf_snippet)"
            else
                LAST_HTTP_REASON="HTTP $_chf_code"
            fi
            ;;
        *)
            LAST_RETRYABLE=0
            if [ -n "$_chf_snippet" ]; then
                LAST_HTTP_REASON="HTTP $_chf_code ($_chf_snippet)"
            else
                LAST_HTTP_REASON="HTTP $_chf_code"
            fi
            ;;
    esac
}

# Fetch a URL without curl -f so HTTP status, response headers (Retry-After /
# x-ratelimit-reset), and error bodies can be inspected on failure.
http_get_to_file() {
    _hgtf_url=$1
    _hgtf_out=$2
    _hgtf_use_token=${3:-0}
    _hgtf_raw_hdr="$TMP_DIR/.http-headers-raw.$$"
    _hgtf_hdr="$TMP_DIR/.http-headers.$$"
    _hgtf_err="$TMP_DIR/.http-err.$$"
    rm -f "$_hgtf_raw_hdr" "$_hgtf_hdr" "$_hgtf_err" "$_hgtf_out"

    _hgtf_rc=0
    if [ "$_hgtf_use_token" -eq 1 ] && [ -n "$API_TOKEN" ]; then
        _hgtf_code=$(curl -sSL -D "$_hgtf_raw_hdr" -w '%{http_code}' \
            -H "Authorization: Bearer $API_TOKEN" \
            "$_hgtf_url" -o "$_hgtf_out" 2>"$_hgtf_err") || _hgtf_rc=$?
    else
        _hgtf_code=$(curl -sSL -D "$_hgtf_raw_hdr" -w '%{http_code}' \
            "$_hgtf_url" -o "$_hgtf_out" 2>"$_hgtf_err") || _hgtf_rc=$?
    fi
    _hgtf_code=$(printf '%s' "$_hgtf_code" | tr -d '\r\n')
    extract_last_http_headers "$_hgtf_raw_hdr" "$_hgtf_hdr"

    if [ "$_hgtf_rc" -eq 0 ]; then
        case "$_hgtf_code" in
            2[0-9][0-9])
                LAST_HTTP_STATUS=$_hgtf_code
                LAST_HTTP_REASON=
                LAST_RETRYABLE=1
                LAST_RETRY_AFTER=
                LAST_AUTH_FAILURE=0
                LAST_TRANSIENT_HTTP=0
                rm -f "$_hgtf_raw_hdr" "$_hgtf_hdr" "$_hgtf_err"
                return 0
                ;;
        esac
    fi

    classify_http_failure "$_hgtf_rc" "$_hgtf_code" "$_hgtf_hdr" "$_hgtf_out" "$_hgtf_err"
    rm -f "$_hgtf_raw_hdr" "$_hgtf_hdr" "$_hgtf_err" "$_hgtf_out"
    return 1
}

download_asset() {
    asset=$1
    mark_missing=${2:-1}
    target="$TMP_DIR/$asset"
    if http_get_to_file "$BASE_URL/$asset" "$target" 0; then
        if [ ! -s "$target" ]; then
            echo "[stage0] downloaded stage0 asset is empty (possibly mid-republish): $asset" >&2
            LAST_HTTP_REASON="empty stage0 asset: $asset"
            LAST_RETRYABLE=1
            rm -f "$target"
            return 1
        fi
        ASSET=$asset
        ASSET_TMP=$target
        return 0
    fi
    if [ "$LAST_AUTH_FAILURE" -eq 1 ]; then
        AUTH_FAILURE=1
    elif [ "$LAST_RETRYABLE" -eq 0 ]; then
        NON_RETRYABLE_HTTP=1
    fi
    if [ "$LAST_TRANSIENT_HTTP" -eq 1 ]; then
        TRANSIENT_HTTP_FAILURE=1
    fi
    if [ "$mark_missing" -eq 1 ] && [ "$LAST_HTTP_STATUS" = 404 ]; then
        RELEASE_MISSING=1
    fi
    rm -f "$target"
    return 1
}

SYSROOT_TLI_TMP=
SYSROOT_LIB_TMP=
HAVE_SUMS=0

download_optional_asset() {
    opt_asset=$1
    opt_target="$TMP_DIR/$opt_asset"
    if http_get_to_file "$BASE_URL/$opt_asset" "$opt_target" 0; then
        if [ ! -s "$opt_target" ]; then
            echo "[stage0] downloaded optional asset is empty (possibly mid-republish): $opt_asset" >&2
            LAST_HTTP_REASON="empty optional asset: $opt_asset"
            LAST_RETRYABLE=1
            rm -f "$opt_target"
            return 2
        fi
        return 0
    fi
    rm -f "$opt_target"
    if [ "$LAST_HTTP_STATUS" = 404 ]; then
        return 1
    fi
    if [ "$LAST_AUTH_FAILURE" -eq 1 ]; then
        AUTH_FAILURE=1
    elif [ "$LAST_RETRYABLE" -eq 0 ]; then
        NON_RETRYABLE_HTTP=1
    fi
    if [ "$LAST_TRANSIENT_HTTP" -eq 1 ]; then
        TRANSIENT_HTTP_FAILURE=1
    fi
    echo "[stage0] could not download optional asset $BASE_URL/$opt_asset ($LAST_HTTP_REASON)" >&2
    return 2
}

verify_optional_sum() {
    opt_asset=$1
    if [ "$HAVE_SUMS" -eq 1 ]; then
        if grep "  $opt_asset\$" "$SUMS_TMP" > "$SUMS_SELECTED"; then
            if ! (cd "$TMP_DIR" && sha256sum -c "$(basename "$SUMS_SELECTED")"); then
                CHECKSUM_MISMATCH=1
                echo "[stage0] SHA256SUMS verification failed for $opt_asset (republish in progress?)" >&2
                return 1
            fi
        fi
    fi
    return 0
}

# Download the host asset (Linux: bundle first, single fallback) plus the
# SHA256SUMS manifest, and verify them together. Returns non-zero on any
# transient miss so the caller can retry the whole download+verify as one unit.
#
# The mutable stage0-latest release is promoted from a fully uploaded draft on
# every push to main (see .github/workflows/bootstrap-stage0.yml). GitHub cannot
# atomically replace the old release/tag alias, so a concurrent fetch can still
# observe a brief 404 during the two API mutations or CDN propagation. Fetching
# the asset and SHA256SUMS together on every fresh attempt keeps that bounded
# cutover safe instead of failing the whole CI gate.
fetch_and_verify() {
    ASSET=
    ASSET_TMP=
    ASSET_KIND=single
    RELEASE_MISSING=0
    CHECKSUM_MISMATCH=0
    AUTH_FAILURE=0
    NON_RETRYABLE_HTTP=0
    TRANSIENT_HTTP_FAILURE=0
    LAST_HTTP_STATUS=
    LAST_HTTP_REASON=
    LAST_RETRYABLE=1
    LAST_RETRY_AFTER=
    SYSROOT_TLI_TMP=
    SYSROOT_LIB_TMP=
    HAVE_SUMS=0

    if [ -n "$BUNDLE_ASSET" ]; then
        echo "[stage0] downloading $BUNDLE_ASSET from $REPO@$TAG"
        if download_asset "$BUNDLE_ASSET" 0; then
            ASSET_KIND=bundle
        else
            if [ "$AUTH_FAILURE" -eq 1 ]; then
                echo "[stage0] could not download $BASE_URL/$BUNDLE_ASSET ($LAST_HTTP_REASON)" >&2
                return 1
            fi
            echo "[stage0] bundled Linux stage0 asset not present yet ($LAST_HTTP_REASON); trying $SINGLE_ASSET"
            TRANSIENT_HTTP_FAILURE=0
            NON_RETRYABLE_HTTP=0
            LAST_HTTP_STATUS=
            LAST_HTTP_REASON=
            LAST_RETRY_AFTER=
        fi
    fi

    if [ -z "$ASSET" ]; then
        echo "[stage0] downloading $SINGLE_ASSET from $REPO@$TAG"
        if ! download_asset "$SINGLE_ASSET"; then
            echo "[stage0] could not download $BASE_URL/$SINGLE_ASSET ($LAST_HTTP_REASON)" >&2
            return 1
        fi
    fi

    if http_get_to_file "$BASE_URL/SHA256SUMS" "$SUMS_TMP" 0; then
        HAVE_SUMS=1
        if ! command -v sha256sum >/dev/null 2>&1; then
            echo "SHA256SUMS is published but sha256sum is not available" >&2
            exit 1
        fi
        if ! grep "  $ASSET\$" "$SUMS_TMP" > "$SUMS_SELECTED"; then
            CHECKSUM_MISMATCH=1
            echo "[stage0] SHA256SUMS does not yet list $ASSET (republish in progress?)" >&2
            return 1
        fi
        if ! (cd "$TMP_DIR" && sha256sum -c "$(basename "$SUMS_SELECTED")"); then
            CHECKSUM_MISMATCH=1
            echo "[stage0] SHA256SUMS verification failed for $ASSET (republish in progress?)" >&2
            return 1
        fi
    else
        if [ "$LAST_AUTH_FAILURE" -eq 1 ]; then
            AUTH_FAILURE=1
            echo "[stage0] could not download $BASE_URL/SHA256SUMS ($LAST_HTTP_REASON)" >&2
            return 1
        fi
        if [ "$LAST_HTTP_STATUS" = 404 ]; then
            RELEASE_MISSING=1
            if [ "$REQUIRE_SUMS" -eq 1 ]; then
                echo "[stage0] SHA256SUMS is not visible for $TAG yet ($LAST_HTTP_REASON)" >&2
                return 1
            fi
            echo "[stage0] warning: SHA256SUMS not found for $TAG; verified non-empty asset only" >&2
        else
            if [ "$LAST_RETRYABLE" -eq 0 ]; then
                NON_RETRYABLE_HTTP=1
            fi
            if [ "$LAST_TRANSIENT_HTTP" -eq 1 ]; then
                TRANSIENT_HTTP_FAILURE=1
            fi
            echo "[stage0] could not download $BASE_URL/SHA256SUMS ($LAST_HTTP_REASON)" >&2
            return 1
        fi
    fi

    # Download prebuilt stdlib sysroot assets when present in the release;
    # gracefully skip on older releases that predate sysroot publication.
    tli_rc=0
    download_optional_asset "$SYSROOT_TLI_ASSET" || tli_rc=$?
    if [ "$AUTH_FAILURE" -eq 1 ] || [ "$NON_RETRYABLE_HTTP" -eq 1 ]; then
        return 1
    fi
    lib_rc=0
    download_optional_asset "$SYSROOT_LIB_ASSET" || lib_rc=$?
    if [ "$AUTH_FAILURE" -eq 1 ] || [ "$NON_RETRYABLE_HTTP" -eq 1 ]; then
        return 1
    fi
    if [ "$tli_rc" -eq 0 ] && [ "$lib_rc" -eq 0 ]; then
        verify_optional_sum "$SYSROOT_TLI_ASSET" || return 1
        verify_optional_sum "$SYSROOT_LIB_ASSET" || return 1
        SYSROOT_TLI_TMP="$TMP_DIR/$SYSROOT_TLI_ASSET"
        SYSROOT_LIB_TMP="$TMP_DIR/$SYSROOT_LIB_ASSET"
    elif [ "$tli_rc" -eq 1 ] && [ "$lib_rc" -eq 1 ]; then
        # Absent on older releases; only fail if SHA256SUMS claims they exist.
        if [ "$HAVE_SUMS" -eq 1 ] &&
            grep -E "  ($SYSROOT_TLI_ASSET|$SYSROOT_LIB_ASSET)\$" "$SUMS_TMP" >/dev/null; then
            CHECKSUM_MISMATCH=1
            echo "[stage0] SHA256SUMS lists sysroot assets that are not visible yet (republish in progress?)" >&2
            return 1
        fi
    else
        if [ "$TRANSIENT_HTTP_FAILURE" -eq 0 ]; then
            echo "[stage0] inconsistent prebuilt stdlib sysroot download (tli=$tli_rc, lib=$lib_rc; republish in progress?)" >&2
        fi
        return 1
    fi

    return 0
}

# newest_permanent_release HEAD  ->  the newest published permanent generation
# (stage0-<date>-r<run>) whose tag commit is HEAD or an ancestor of it, so that
# compiler can still build HEAD. HEAD defaults to main.
# Permanent generations are appended to GitHub's newest-first release list.
# Continue past pages containing only drafts/unusable releases, but stop at the
# newest usable generation instead of draining the historical pagination cap.
# For 40-hex commits (--at-commit), prefer local `git merge-base --is-ancestor`
# when the commits are present locally, falling back to GitHub's compare API
# only when needed.
# Returns 2 when the release list or the comparison cannot be read.
# The listing calls are read-only; a CI token, when the caller has one, keeps
# them off the shared unauthenticated rate limit.
api_fetch() {
    _af_url=$1
    _af_out=$2
    _af_allow_not_found=${3:-0}
    _af_attempt=1
    while :; do
        if http_get_to_file "$_af_url" "$_af_out" 1; then
            return 0
        fi
        if [ "$_af_allow_not_found" -eq 1 ] && [ "$LAST_HTTP_STATUS" = 404 ]; then
            return 44
        fi
        if [ "$LAST_RETRYABLE" -eq 0 ] || [ "$LAST_HTTP_STATUS" = 404 ]; then
            echo "[stage0] GitHub API request failed without retry: $_af_url ($LAST_HTTP_REASON)" >&2
            return 1
        fi
        if [ "$_af_attempt" -ge "$FETCH_ATTEMPTS" ]; then
            echo "[stage0] GitHub API request failed after $_af_attempt attempt(s): $_af_url ($LAST_HTTP_REASON)" >&2
            return 1
        fi
        _af_delay=$(retry_delay_for_attempt "$_af_attempt" "$LAST_RETRY_AFTER")
        echo "[stage0] GitHub API request failed ($_af_url: $LAST_HTTP_REASON; attempt $_af_attempt/$FETCH_ATTEMPTS); retrying in ${_af_delay}s" >&2
        _af_attempt=$((_af_attempt + 1))
        if [ "$_af_delay" -gt 0 ]; then
            sleep "$_af_delay"
        fi
    done
}

newest_permanent_release() {
    _npr_head=${1:-main}
    command -v jq >/dev/null 2>&1 || {
        echo "[stage0] permanent release selection requires jq" >&2
        return 2
    }
    api="https://api.github.com/repos/$REPO"
    stage0_cr=$(printf '\r')
    _npr_use_local_git=0
    _npr_is_shallow=true
    case "$_npr_head" in
        *[!0-9a-f]*) ;;
        *)
            if [ "${#_npr_head}" -eq 40 ] && command -v git >/dev/null 2>&1 &&
                git cat-file -e "${_npr_head}^{commit}" 2>/dev/null; then
                _npr_use_local_git=1
                _npr_is_shallow=$(git rev-parse --is-shallow-repository 2>/dev/null || printf 'true\n')
                _npr_is_shallow=${_npr_is_shallow%"$stage0_cr"}
            fi
            ;;
    esac
    page=1
    while :; do
        api_fetch "$api/releases?per_page=100&page=$page" "$TMP_DIR/page.json" 0 || return 2
        jq -e 'type == "array"' "$TMP_DIR/page.json" >/dev/null || return 2
        count=$(jq length "$TMP_DIR/page.json") || return 2
        count=${count%"$stage0_cr"}
        jq -r --arg asset "$SINGLE_ASSET" '
        map(select(.draft == false and .prerelease == false and
            (.published_at | type == "string" and length > 0) and
            (.tag_name | test("^stage0-[0-9]{8}-[0-9]{6}-r[0-9]+$")) and
            (.target_commitish | test("^[0-9a-f]{40}$")) and
            any(.assets[]; .name == $asset and .state == "uploaded" and .size > 0) and
            any(.assets[]; .name == "SHA256SUMS" and .state == "uploaded" and .size > 0))) |
        sort_by([.published_at, .tag_name]) | reverse[] | [.tag_name, .target_commitish] | @tsv
        ' "$TMP_DIR/page.json" > "$TMP_DIR/candidates" || return 2
        while read -r candidate_tag candidate_sha; do
            # Native Windows jq leaves CR on the final TSV field.
            candidate_sha=${candidate_sha%"$stage0_cr"}
            [ -n "$candidate_tag" ] || continue
            if [ "$_npr_use_local_git" -eq 1 ] && git cat-file -e "${candidate_sha}^{commit}" 2>/dev/null; then
                _npr_mb_rc=0
                git merge-base --is-ancestor "$candidate_sha" "$_npr_head" 2>/dev/null || _npr_mb_rc=$?
                if [ "$_npr_mb_rc" -eq 0 ]; then
                    _npr_tag_ok=1
                    if _npr_tag_sha=$(git rev-parse --verify -q "refs/tags/$candidate_tag^{commit}" 2>/dev/null); then
                        _npr_tag_sha=${_npr_tag_sha%"$stage0_cr"}
                        [ "$_npr_tag_sha" = "$candidate_sha" ] || _npr_tag_ok=0
                    fi
                    if [ "$_npr_tag_ok" -eq 1 ]; then
                        printf '%s\n' "$candidate_tag"
                        return 0
                    fi
                elif [ "$_npr_mb_rc" -eq 1 ] && [ "$_npr_is_shallow" = false ]; then
                    continue
                fi
            fi
            _npr_cmp_rc=0
            api_fetch "$api/compare/$candidate_tag...$_npr_head" "$TMP_DIR/compare.json" 1 || _npr_cmp_rc=$?
            if [ "$_npr_cmp_rc" -eq 44 ]; then
                continue
            elif [ "$_npr_cmp_rc" -ne 0 ]; then
                return 2
            fi
            if jq -e --arg sha "$candidate_sha" '
                .base_commit.sha == $sha and (.status == "ahead" or .status == "identical")
            ' "$TMP_DIR/compare.json" >/dev/null; then
                printf '%s\n' "$candidate_tag"
                return 0
            fi
        done < "$TMP_DIR/candidates"
        [ "$count" -eq 100 ] || break
        page=$((page + 1))
    done
    echo "[stage0] no published permanent release with $SINGLE_ASSET and SHA256SUMS was built from $_npr_head or an ancestor of it" >&2
    return 1
}

if [ -n "$AT_COMMIT" ]; then
    selection=0
    TAG=$(newest_permanent_release "$AT_COMMIT") || selection=$?
    case "$selection" in
        0) echo "[stage0] newest permanent release at or before $AT_COMMIT is $TAG" ;;
        1)
            echo "[stage0] no permanent stage0-<date>-r<run> release was built from $AT_COMMIT or an ancestor of it" >&2
            echo "[stage0] refusing the mutable stage0-latest: it may have been rebuilt from a newer commit" >&2
            exit 1
            ;;
        *)
            echo "[stage0] cannot list permanent stage0 releases from $REPO" >&2
            exit 1
            ;;
    esac
    # The selected release published SHA256SUMS with its assets; verify it.
    REQUIRE_SUMS=1
fi

BASE_URL="https://github.com/$REPO/releases/download/$TAG"

try_permanent_fallback() {
    _tpf_reason=$1
    if ! fallback_tag=$(newest_permanent_release main); then
        return 1
    fi
    echo "[stage0] $REQUESTED_TAG $_tpf_reason; falling back to $REPO@$fallback_tag" >&2
    _tpf_saved_tag=$TAG
    _tpf_saved_base_url=$BASE_URL
    _tpf_saved_auth=$AUTH_FAILURE
    _tpf_saved_non_retry=$NON_RETRYABLE_HTTP
    _tpf_saved_transient=$TRANSIENT_HTTP_FAILURE
    _tpf_saved_missing=$RELEASE_MISSING
    _tpf_saved_mismatch=$CHECKSUM_MISMATCH
    _tpf_saved_status=$LAST_HTTP_STATUS
    _tpf_saved_http_reason=$LAST_HTTP_REASON
    _tpf_saved_retryable=$LAST_RETRYABLE
    _tpf_saved_retry_after=$LAST_RETRY_AFTER
    TAG=$fallback_tag
    BASE_URL="https://github.com/$REPO/releases/download/$TAG"
    rm -rf "$TMP_DIR"
    mkdir -p "$TMP_DIR"
    if fetch_and_verify; then
        return 0
    fi
    TAG=$_tpf_saved_tag
    BASE_URL=$_tpf_saved_base_url
    AUTH_FAILURE=$_tpf_saved_auth
    NON_RETRYABLE_HTTP=$_tpf_saved_non_retry
    TRANSIENT_HTTP_FAILURE=$_tpf_saved_transient
    RELEASE_MISSING=$_tpf_saved_missing
    CHECKSUM_MISMATCH=$_tpf_saved_mismatch
    LAST_HTTP_STATUS=$_tpf_saved_status
    LAST_HTTP_REASON=$_tpf_saved_http_reason
    LAST_RETRYABLE=$_tpf_saved_retryable
    LAST_RETRY_AFTER=$_tpf_saved_retry_after
    rm -rf "$TMP_DIR"
    mkdir -p "$TMP_DIR"
    return 1
}

attempt=1
checksum_mismatches=0
transient_http_failures=0
while :; do
    if fetch_and_verify; then
        break
    fi
    if [ "$AUTH_FAILURE" -eq 1 ] || [ "$NON_RETRYABLE_HTTP" -eq 1 ]; then
        echo "failed to fetch stage0 from $REPO@$TAG: $LAST_HTTP_REASON" >&2
        exit 1
    fi
    if [ "$CHECKSUM_MISMATCH" -eq 1 ]; then
        checksum_mismatches=$((checksum_mismatches + 1))
    fi
    if [ "$TRANSIENT_HTTP_FAILURE" -eq 1 ]; then
        transient_http_failures=$((transient_http_failures + 1))
    fi
    fallback_tried=0
    if [ -z "$AT_COMMIT" ] && [ "$TAG" = stage0-latest ] && [ "$RELEASE_MISSING" -eq 1 ]; then
        fallback_tried=1
        if try_permanent_fallback "unavailable"; then
            break
        fi
    fi
    if [ "$attempt" -ge "$FETCH_ATTEMPTS" ]; then
        if [ "$fallback_tried" -eq 0 ] && [ -z "$AT_COMMIT" ] && [ "$TAG" = stage0-latest ]; then
            if [ "$checksum_mismatches" -ge 2 ]; then
                if try_permanent_fallback "had repeated SHA256SUMS mismatches"; then
                    break
                fi
            elif [ "$transient_http_failures" -ge 2 ]; then
                if try_permanent_fallback "failed with $LAST_HTTP_REASON after $attempt attempt(s)"; then
                    break
                fi
            fi
        fi
        if [ "$TRANSIENT_HTTP_FAILURE" -eq 1 ]; then
            echo "failed to fetch stage0 from $REPO@$TAG after $attempt attempt(s) ($LAST_HTTP_REASON)" >&2
        else
            echo "failed to fetch a consistent stage0 from $REPO@$TAG after $attempt attempt(s)" >&2
            echo "(the release may be mid-republish, or the asset is genuinely missing)" >&2
        fi
        exit 1
    fi
    retry_delay=$(retry_delay_for_attempt "$attempt" "$LAST_RETRY_AFTER")
    if [ "$TRANSIENT_HTTP_FAILURE" -eq 1 ]; then
        echo "[stage0] attempt $attempt/$FETCH_ATTEMPTS failed ($LAST_HTTP_REASON); retrying in ${retry_delay}s" >&2
    else
        echo "[stage0] attempt $attempt/$FETCH_ATTEMPTS did not yield a consistent release (likely a republish in progress); retrying in ${retry_delay}s" >&2
    fi
    attempt=$((attempt + 1))
    rm -rf "$TMP_DIR"
    mkdir -p "$TMP_DIR"
    if [ "$retry_delay" -gt 0 ]; then
        sleep "$retry_delay"
    fi
done

# Publish a ready-to-execute asset so concurrent readers need no repair window.
if [ "$NEED_EXEC" -eq 1 ]; then
    chmod +x "$ASSET_TMP"
fi
mv "$ASSET_TMP" "$DEST"

if [ ! -s "$DEST" ]; then
    echo "stage0 compiler is empty after install: $DEST" >&2
    exit 1
fi
if [ "$NEED_EXEC" -eq 1 ] && [ ! -x "$DEST" ]; then
    echo "stage0 compiler is not executable after install: $DEST" >&2
    exit 1
fi

SYSROOT_DIR="$OUT_DIR/lib/$SYSROOT_TRIPLE"
if [ -n "$SYSROOT_TLI_TMP" ] && [ -n "$SYSROOT_LIB_TMP" ]; then
    mkdir -p "$SYSROOT_DIR"
    mv "$SYSROOT_TLI_TMP" "$SYSROOT_DIR/stdlib.tli"
    mv "$SYSROOT_LIB_TMP" "$SYSROOT_DIR/libstdlib.a"
    echo "[stage0] installed sysroot in $SYSROOT_DIR"
else
    rm -f "$SYSROOT_DIR/stdlib.tli" "$SYSROOT_DIR/libstdlib.a"
fi

echo "[stage0] installed $DEST"
