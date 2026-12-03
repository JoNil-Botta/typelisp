#!/usr/bin/env sh
set -eu

# publish-stage0-latest.sh - stage and promote the mutable stage0 release.
#
# GitHub's high-level release creation uploads through a draft and then
# publishes it. Recreating stage0-latest through that composite command can
# leave a successfully verified release draft again after the command returns.
# Build the complete candidate under a private temporary tag instead. Only
# after every asset is uploaded and the candidate is rechecked do we remove the
# old release and publish the prepared release with one explicit REST PATCH.
# Publishers must be serialized (the workflow uses stage0-bootstrap concurrency).
#
# The alias only moves forward along main. A candidate is promoted
# while its commit is still on main and newer than the stable tag, or resumes
# a same-commit cutover before a matching release exists. Main may advance
# during preparation; requiring exact equality would starve publication.
# Matching release targets, older candidates, and candidates no longer on main
# leave the alias untouched.

usage() {
    cat <<'EOF'
usage:
  scripts/publish-stage0-latest.sh --self-test
  scripts/publish-stage0-latest.sh REPO EXPECTED_SHA CANDIDATE_TAG NOTES_FILE ASSET...

The live mode requires authenticated `gh`, `curl`, and `jq`. CANDIDATE_TAG must
be unique to the workflow run/attempt. ASSET paths must have distinct portable
base names. The final public tag is always stage0-latest. Exit 3 means the
candidate was not promoted (it is no longer on main, or stage0-latest already
targets it or a newer commit) and the caller should skip final-SHA
verification.
EOF
}

fail() {
    echo "[stage0-publish] $*" >&2
    return 1
}

RELEASE_RECORD_JQ='[ (.id | tostring), (.draft | tostring), .tag_name, .target_commitish, (.published_at // ""), .upload_url ] | join("|")'
FINAL_TAG=stage0-latest
STAGE0_API_NOT_FOUND=44
STAGE0_API_RETRYABLE=45
STAGE0_MAX_RETRY_AFTER=60
STAGE0_PROMOTE_RETRY_AFTER_FILE=
CANDIDATE_ID=
CUTOVER_STARTED=0

validate_release_record() {
    record=$1
    expected_id=$2
    expected_draft=$3
    expected_tag=$4
    expected_sha=$5
    require_published=$6

    IFS='|' read -r record_id draft tag target published_at upload_url <<EOF
$record
EOF
    case "$record_id" in
        "" | *[!0-9]*)
            fail "release record has invalid id: $record_id"
            return 1
            ;;
    esac
    if [ -n "$expected_id" ] && [ "$record_id" != "$expected_id" ]; then
        fail "release record id $record_id, expected $expected_id"
        return 1
    fi
    if [ "$draft" != "$expected_draft" ]; then
        fail "release $record_id has draft=$draft, expected $expected_draft"
        return 1
    fi
    if [ "$tag" != "$expected_tag" ]; then
        fail "release $record_id has tag $tag, expected $expected_tag"
        return 1
    fi
    if [ "$target" != "$expected_sha" ]; then
        fail "release $record_id targets $target, expected $expected_sha"
        return 1
    fi
    if [ "$require_published" = 1 ] && [ -z "$published_at" ]; then
        fail "release $record_id is public but has no published_at timestamp"
        return 1
    fi
    if [ "$require_published" = 0 ] && [ -z "$upload_url" ]; then
        fail "draft release $record_id has no upload URL"
        return 1
    fi
}

validate_candidate_assets() {
    records=$1
    expected_names=$2
    actual_names=

    while IFS='|' read -r asset_name asset_state asset_size; do
        [ -n "$asset_name" ] || continue
        if [ "$asset_state" != uploaded ]; then
            fail "candidate asset $asset_name has state=$asset_state"
            return 1
        fi
        case "$asset_size" in
            "" | *[!0-9]* | 0)
                fail "candidate asset $asset_name has invalid size=$asset_size"
                return 1
                ;;
        esac
        if [ -z "$actual_names" ]; then
            actual_names=$asset_name
        else
            actual_names="$actual_names
$asset_name"
        fi
    done <<EOF
$records
EOF

    actual_names=$(printf '%s\n' "$actual_names" | LC_ALL=C sort)
    if [ "$actual_names" != "$expected_names" ]; then
        echo "[stage0-publish] candidate asset set mismatch" >&2
        echo "[stage0-publish] expected:" >&2
        printf '%s\n' "$expected_names" | sed 's/^/  /' >&2
        echo "[stage0-publish] actual:" >&2
        printf '%s\n' "$actual_names" | sed 's/^/  /' >&2
        return 1
    fi
}

select_single_optional_release() {
    releases=$1
    tag=$2
    count=0
    if [ -n "$releases" ]; then
        count=$(printf '%s\n' "$releases" | wc -l | tr -d ' ')
    fi
    if [ "$count" -gt 1 ]; then
        fail "multiple releases found for tag $tag: $releases"
        return 1
    fi
    printf '%s\n' "$releases"
}

stage0_clamp_retry_seconds() {
    _crs_raw=$1
    case "$_crs_raw" in '' | *[!0-9]*) return 0 ;; esac
    _crs_val=$(printf '%s\n' "$_crs_raw" | awk '{printf "%d\n", $1 + 0}')
    if [ "$_crs_val" -gt "$STAGE0_MAX_RETRY_AFTER" ]; then
        printf '%s\n' "$STAGE0_MAX_RETRY_AFTER"
    else
        printf '%s\n' "$_crs_val"
    fi
}

stage0_parse_retry_after_value() {
    _prav_raw=$1
    [ -n "$_prav_raw" ] || return 0
    case "$_prav_raw" in
        *[!0-9]*)
            _prav_target=$(date -u -d "$_prav_raw" +%s 2>/dev/null || true)
            _prav_now=$(date -u +%s 2>/dev/null || true)
            case "$_prav_target" in '' | *[!0-9]*) return 0 ;; esac
            case "$_prav_now" in '' | *[!0-9]*) return 0 ;; esac
            _prav_diff=$((_prav_target - _prav_now))
            if [ "$_prav_diff" -le 0 ]; then
                printf '0\n'
            else
                stage0_clamp_retry_seconds "$_prav_diff"
            fi
            ;;
        *)
            stage0_clamp_retry_seconds "$_prav_raw"
            ;;
    esac
}

stage0_extract_header_hint() {
    _ehh_err=$1
    _ehh_out=$2
    _ehh_ra=$(awk '
        {
            line = $0
            sub(/\r$/, "", line)
            lower = tolower(line)
            if (lower ~ /^[[:space:]]*retry-after[[:space:]]*:/) {
                sub(/^[^:]*:[[:space:]]*/, "", line)
                sub(/[[:space:]]+$/, "", line)
                val = line
            }
        }
        END { if (val != "") print val }
    ' "$_ehh_err" "$_ehh_out" 2>/dev/null || true)
    if [ -n "$_ehh_ra" ]; then
        stage0_parse_retry_after_value "$_ehh_ra"
        return 0
    fi
    _ehh_reset=$(awk '
        {
            line = $0
            sub(/\r$/, "", line)
            lower = tolower(line)
            if (lower ~ /^[[:space:]]*x-ratelimit-reset[[:space:]]*:/) {
                sub(/^[^:]*:[[:space:]]*/, "", line)
                sub(/[[:space:]]+$/, "", line)
                val = line
            }
        }
        END { if (val != "") print val }
    ' "$_ehh_err" "$_ehh_out" 2>/dev/null || true)
    case "$_ehh_reset" in
        '' | *[!0-9]*) ;;
        *)
            _ehh_now=$(date -u +%s 2>/dev/null || true)
            case "$_ehh_now" in '' | *[!0-9]*) return 0 ;; esac
            _ehh_epoch=$(printf '%s\n' "$_ehh_reset" | awk '{printf "%d\n", $1 + 0}')
            _ehh_diff=$((_ehh_epoch - _ehh_now))
            if [ "$_ehh_diff" -gt 0 ]; then
                stage0_clamp_retry_seconds "$_ehh_diff"
            fi
            ;;
    esac
}

stage0_is_retryable_gh_error() {
    _irge_err=$1
    _irge_out=$2
    if grep -Eq '^gh: (.* \(HTTP 429\)|HTTP 429)$' "$_irge_err"; then
        return 0
    fi
    if grep -Eq '^gh: (.* \(HTTP 403\)|HTTP 403)$' "$_irge_err"; then
        if grep -Eiq \
            'secondary rate limit|rate limit exceeded|api rate limit|abuse detection|retry-after:|x-ratelimit-remaining:[[:space:]]*0|too many requests|try again later|please wait a few minutes|temporarily unavailable' \
            "$_irge_err" "$_irge_out" 2>/dev/null; then
            return 0
        fi
        return 1
    fi
    if grep -Eq '^gh: (.* \(HTTP 408\)|HTTP 408)$' "$_irge_err"; then
        return 0
    fi
    if grep -Eq '^gh: (.* \(HTTP 4[0-9]{2}\)|HTTP 4[0-9]{2})$' "$_irge_err"; then
        return 1
    fi
    # Retry only recognized transport failures when no HTTP error is given.
    api_transport='connection reset by peer|connection refused|i/o timeout|TLS handshake timeout|timeout awaiting response headers|context deadline exceeded|temporary failure in name resolution'
    grep -Eq \
        -e '^gh: (.* \(HTTP 5[0-9]{2}\)|HTTP 5[0-9]{2})$' \
        -e '^(gh: )?(Get|Post|Patch|Delete) "https?://[^"]+": (EOF$|unexpected EOF$|.*('"$api_transport"'))' \
        "$_irge_err"
}

# Buffer each response so a failed attempt (including a partial paginated
# result) cannot reach the caller. Only ref probes may treat a 404 as absence.
stage0_api() (
    api_allow_not_found=false
    api_reconcile=
    api_attempts=3
    api_return_retryable=false
    api_retry_after_file=
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --allow-not-found) api_allow_not_found=true; shift ;;
            --reconcile) api_reconcile=$2; shift 2 ;;
            --attempts) api_attempts=$2; shift 2 ;;
            --return-retryable) api_return_retryable=true; shift ;;
            --retry-after-file) api_retry_after_file=$2; shift 2 ;;
            *) break ;;
        esac
    done
    api_endpoint=$1
    api_tmp=$(mktemp -d "${TMPDIR:-/tmp}/stage0-api.XXXXXX") || return 1
    trap 'rm -rf "$api_tmp"' 0
    api_attempt=1
    api_delay=2
    while :; do
        if gh api "$@" >"$api_tmp/out" 2>"$api_tmp/err"; then
            cat "$api_tmp/err" >&2
            cat "$api_tmp/out"
            return $?
        fi
        if [ "$api_allow_not_found" = true ] &&
            grep -Eq '^gh: (.* \(HTTP 404\)|HTTP 404)$' "$api_tmp/err"; then
            return "$STAGE0_API_NOT_FOUND"
        fi

        echo "[stage0-publish] gh api $api_endpoint failed (attempt $api_attempt/$api_attempts)" >&2
        if [ -s "$api_tmp/err" ]; then
            tail -n 20 "$api_tmp/err" | sed 's/^/[stage0-publish]   /' >&2
        fi
        if ! stage0_is_retryable_gh_error "$api_tmp/err" "$api_tmp/out"; then
            return 1
        fi
        api_hint=$(stage0_extract_header_hint "$api_tmp/err" "$api_tmp/out")
        if [ -n "$api_retry_after_file" ]; then
            printf '%s\n' "$api_hint" > "$api_retry_after_file"
        fi
        if [ "$api_attempt" -lt "$api_attempts" ]; then
            api_wait=$api_delay
            case "$api_hint" in
                '' | *[!0-9]*) ;;
                *)
                    if [ "$api_hint" -gt "$api_wait" ]; then
                        api_wait=$api_hint
                    fi
                    ;;
            esac
            echo "[stage0-publish] waiting ${api_wait}s before retrying gh api $api_endpoint" >&2
            sleep "$api_wait" || return 1
        fi
        # An ambiguous write may have succeeded, even on the last attempt.
        # A failed lookup must stop the retry because absence is unconfirmed.
        if [ -n "$api_reconcile" ]; then
            api_recovered=$("$api_reconcile") || return 1
            if [ -n "$api_recovered" ]; then
                printf '%s\n' "$api_recovered"
                return $?
            fi
        fi
        if [ "$api_attempt" -ge "$api_attempts" ]; then
            if [ "$api_return_retryable" = true ]; then
                return "$STAGE0_API_RETRYABLE"
            fi
            return 1
        fi
        api_attempt=$((api_attempt + 1))
        api_delay=$((api_delay * 2))
        [ "$api_delay" -le 30 ] || api_delay=30
    done
)

# Live API adapters. The self-test replaces some of these with deterministic
# fixtures and exercises the same orchestration below.
current_main_sha() {
    stage0_api "repos/$REPO/git/ref/heads/main" --jq '.object.sha'
}

# GitHub's compare status of HEAD relative to BASE: ahead (BASE is an ancestor
# of HEAD), identical, behind, or diverged.
commit_relation() {
    stage0_api "repos/$1/compare/$2...$3" --jq '.status'
}

validate_alias_sha() {
    case "$1" in
        "" | *[!0-9a-f]*)
            fail "invalid $FINAL_TAG object SHA: $1"
            return 1
            ;;
    esac
    [ "${#1}" -eq 40 ] || fail "invalid $FINAL_TAG object SHA length: $1"
}

# The Git tag remains authoritative when its release is draft or missing.
# The public releases/tags endpoint hides drafts and cannot prove absence.
current_latest_target_sha() {
    if latest_ref=$(stage0_api --allow-not-found "repos/$REPO/git/ref/tags/$FINAL_TAG" \
        --jq '[.object.type, .object.sha] | join("|")'); then
        IFS='|' read -r latest_kind latest_sha <<EOF
$latest_ref
EOF
        validate_alias_sha "$latest_sha" || return 1
        case "$latest_kind" in
            commit) ;;
            tag)
                # Resolve the explicit tag, including nested annotated tags;
                # a same-named branch must not become the comparison base.
                latest_sha=$(stage0_api "repos/$REPO/commits/refs%2Ftags%2F$FINAL_TAG" \
                    --jq '.sha') || return 1
                validate_alias_sha "$latest_sha" || return 1
                ;;
            *) fail "unexpected $FINAL_TAG ref object type: $latest_kind"; return 1 ;;
        esac
        printf '%s\n' "$latest_sha"
        return 0
    elif [ "$?" -eq "$STAGE0_API_NOT_FOUND" ]; then
        return 0
    fi
    fail "cannot inspect the current $FINAL_TAG Git ref"
}

find_candidate_draft() {
    candidate_drafts=$(stage0_api "repos/$REPO/releases?per_page=100" --paginate \
        --jq ".[] | select(.draft and .tag_name == \"$CANDIDATE_TAG\") | $RELEASE_RECORD_JQ") || return 1
    select_single_optional_release "$candidate_drafts" "$CANDIDATE_TAG"
}

create_candidate_release() {
    notes=$(cat "$NOTES_FILE") || return 1
    stage0_api --reconcile find_candidate_draft "repos/$REPO/releases" --method POST \
        -f tag_name="$CANDIDATE_TAG" \
        -f target_commitish="$EXPECTED_SHA" \
        -f name="Stage0 latest candidate" \
        -f body="$notes" \
        -F draft=true \
        -F prerelease=false \
        --jq "$RELEASE_RECORD_JQ"
}

upload_candidate_asset() (
    upload_base=$1
    asset_path=$2
    asset_name=$3
    api_token=${GH_TOKEN:-${GITHUB_TOKEN:-}}
    [ -n "$api_token" ] || {
        fail "GH_TOKEN or GITHUB_TOKEN is required for asset upload"
        return 1
    }
    upload_tmp=$(mktemp -d "${TMPDIR:-/tmp}/stage0-upload.XXXXXX") || return 1
    trap 'rm -rf "$upload_tmp"' 0
    upload_attempt=1
    upload_attempts=3
    upload_delay=2
    while :; do
        : > "$upload_tmp/headers"
        : > "$upload_tmp/body"
        : > "$upload_tmp/err"
        upload_rc=0
        upload_code=$(curl --show-error --silent \
            -D "$upload_tmp/headers" \
            -w '%{http_code}' \
            -X POST \
            -H "Accept: application/vnd.github+json" \
            -H "Authorization: Bearer $api_token" \
            -H "X-GitHub-Api-Version: 2022-11-28" \
            -H "Content-Type: application/octet-stream" \
            --data-binary "@$asset_path" \
            -o "$upload_tmp/body" \
            "$upload_base?name=$asset_name" 2>"$upload_tmp/err") || upload_rc=$?
        upload_code=$(printf '%s' "$upload_code" | tr -d '\r\n')
        if [ "$upload_rc" -eq 0 ]; then
            case "$upload_code" in
                2[0-9][0-9])
                    return 0
                    ;;
            esac
        fi
        echo "[stage0-publish] upload of $asset_name failed (HTTP ${upload_code:-000}, curl exit $upload_rc, attempt $upload_attempt/$upload_attempts)" >&2
        if [ "$upload_rc" -ne 0 ] && [ -s "$upload_tmp/err" ]; then
            head -c 512 "$upload_tmp/err" | sed 's/^/[stage0-publish]   /' >&2
            printf '\n' >&2
        fi
        if [ -s "$upload_tmp/body" ]; then
            head -c 512 "$upload_tmp/body" | sed 's/^/[stage0-publish]   /' >&2
            printf '\n' >&2
        fi
        upload_retryable=0
        case "$upload_code" in
            408 | 429 | 5[0-9][0-9]) upload_retryable=1 ;;
            403)
                if grep -Eiq \
                    'secondary rate limit|rate limit exceeded|api rate limit|abuse detection|retry-after:|x-ratelimit-remaining:[[:space:]]*0|too many requests|try again later|please wait a few minutes|temporarily unavailable' \
                    "$upload_tmp/headers" "$upload_tmp/body" 2>/dev/null; then
                    upload_retryable=1
                fi
                ;;
            '' | 000)
                [ "$upload_rc" -eq 0 ] || upload_retryable=1
                ;;
        esac
        if [ "$upload_retryable" -ne 1 ] || [ "$upload_attempt" -ge "$upload_attempts" ]; then
            return 1
        fi
        upload_hint=$(stage0_extract_header_hint "$upload_tmp/headers" "$upload_tmp/body")
        upload_wait=$upload_delay
        case "$upload_hint" in
            '' | *[!0-9]*) ;;
            *) [ "$upload_hint" -le "$upload_wait" ] || upload_wait=$upload_hint ;;
        esac
        echo "[stage0-publish] waiting ${upload_wait}s before retrying upload of $asset_name" >&2
        sleep "$upload_wait" || return 1
        upload_attempt=$((upload_attempt + 1))
        upload_delay=$((upload_delay * 2))
    done
)

candidate_asset_records() {
    records=$(stage0_api "repos/$REPO/releases/$CANDIDATE_ID" \
        --jq '.assets[] | [ .name, .state, (.size | tostring) ] | join("|")') || return 1
    printf '%s\n' "$records" | LC_ALL=C sort
}

release_ids_for_tag() {
    stage0_api "repos/$REPO/releases?per_page=100" --paginate \
        --jq ".[] | select(.tag_name == \"$FINAL_TAG\") | .id"
}

delete_release() {
    release_id=$1
    case "$release_id" in
        "" | *[!0-9]*)
            fail "refusing to delete invalid release id: $release_id"
            return 1
            ;;
    esac
    stage0_api "repos/$REPO/releases/$release_id" --method DELETE --silent
}

delete_tag_if_exists() {
    tag_name=$1
    case "$tag_name" in
        "" | *[!A-Za-z0-9._-]*)
            fail "refusing to delete invalid tag: $tag_name"
            return 1
            ;;
    esac
    if stage0_api --allow-not-found "repos/$REPO/git/ref/tags/$tag_name" --silent; then
        stage0_api "repos/$REPO/git/refs/tags/$tag_name" --method DELETE --silent
        return $?
    elif [ "$?" -eq "$STAGE0_API_NOT_FOUND" ]; then
        return 0
    fi
    fail "cannot inspect existing tag $tag_name"
}

move_final_tag() {
    # Never delete the stable tag: GitHub can process its deletion after the
    # replacement is public and draft whichever release now holds that tag.
    if stage0_api --allow-not-found "repos/$REPO/git/ref/tags/$FINAL_TAG" --silent; then
        stage0_api "repos/$REPO/git/refs/tags/$FINAL_TAG" --method PATCH \
            -f sha="$EXPECTED_SHA" -F force=true --silent || return $?
        echo "[stage0-publish] moved tag $FINAL_TAG to $EXPECTED_SHA"
        return 0
    elif [ "$?" -eq "$STAGE0_API_NOT_FOUND" ]; then
        stage0_api "repos/$REPO/git/refs" --method POST \
            -f ref="refs/tags/$FINAL_TAG" -f sha="$EXPECTED_SHA" --silent || return $?
        echo "[stage0-publish] created tag $FINAL_TAG at $EXPECTED_SHA"
        return 0
    fi
    fail "cannot move $FINAL_TAG to $EXPECTED_SHA; previous release retained"
}

delete_candidate_tag() {
    delete_tag_if_exists "$CANDIDATE_TAG"
}

promote_candidate_release() {
    notes=$(cat "$NOTES_FILE") || return 1
    if [ -n "$STAGE0_PROMOTE_RETRY_AFTER_FILE" ]; then
        stage0_api --attempts 1 --return-retryable --retry-after-file "$STAGE0_PROMOTE_RETRY_AFTER_FILE" \
            "repos/$REPO/releases/$CANDIDATE_ID" --method PATCH \
            -f tag_name="$FINAL_TAG" \
            -f target_commitish="$EXPECTED_SHA" \
            -f name="Stage0 latest" \
            -f body="$notes" \
            -F draft=false \
            -F prerelease=false \
            --jq "$RELEASE_RECORD_JQ"
    else
        stage0_api --attempts 1 --return-retryable \
            "repos/$REPO/releases/$CANDIDATE_ID" --method PATCH \
            -f tag_name="$FINAL_TAG" \
            -f target_commitish="$EXPECTED_SHA" \
            -f name="Stage0 latest" \
            -f body="$notes" \
            -F draft=false \
            -F prerelease=false \
            --jq "$RELEASE_RECORD_JQ"
    fi
}

cleanup_candidate() {
    if [ -n "$CANDIDATE_ID" ] && [ "$CUTOVER_STARTED" -eq 0 ]; then
        echo "[stage0-publish] removing unpromoted candidate release $CANDIDATE_ID" >&2
        delete_release "$CANDIDATE_ID" || true
        delete_candidate_tag || true
        CANDIDATE_ID=
    fi
}

# Both checks return 0 (yes), 1 (no) or 2 (the API could not answer). An
# unanswerable check fails the run rather than silently skipping promotion.
known_relation() {
    case "$1" in
        ahead | identical | behind | diverged) return 0 ;;
    esac
    fail "unexpected compare status: ${1:-<empty>}"
}

# Whether main still contains the candidate commit (main may be ahead).
candidate_on_main() {
    main_sha=$1
    [ -n "$main_sha" ] || {
        fail "cannot resolve main"
        return 2
    }
    [ "$main_sha" != "$EXPECTED_SHA" ] || return 0
    relation=$(commit_relation "$REPO" "$EXPECTED_SHA" "$main_sha") || return 2
    known_relation "$relation" || return 2
    case "$relation" in
        ahead | identical) return 0 ;;
    esac
    return 1
}

# Whether the candidate advances publication: there is no alias, it is off
# main, the candidate is newer, or its earlier tag move needs a release.
# The final checkpoint supplies its already-discovered predecessor ID so no
# paginated release discovery widens the final guarded mutation window.
candidate_newer_than_latest() {
    latest_target=$(current_latest_target_sha) || return 2
    [ -n "$latest_target" ] || return 0
    if [ "$latest_target" = "$EXPECTED_SHA" ]; then
        # Moving the ref precedes release replacement. A failed cutover can
        # therefore leave this ref ahead of the release, or without a release.
        # Finish that publication without replacing a matching/newer release.
        if [ "$#" -eq 0 ]; then
            recovery_ids=$(release_ids_for_tag) || return 2
            recovery_id=$(select_single_optional_release "$recovery_ids" "$FINAL_TAG") || return 2
        else
            recovery_id=$1
        fi
        [ -n "$recovery_id" ] || return 0
        latest_target=$(stage0_api "repos/$REPO/releases/$recovery_id" \
            --jq '.target_commitish') || return 2
        validate_alias_sha "$latest_target" || return 2
        [ "$latest_target" != "$EXPECTED_SHA" ] || return 1
    fi
    relation=$(commit_relation "$REPO" "$latest_target" "$EXPECTED_SHA") || return 2
    known_relation "$relation" || return 2
    case "$relation" in
        ahead | diverged) return 0 ;;
    esac
    return 1
}

publish_latest() {
    # Validate every operator-controlled setting before creating a candidate,
    # and especially before replacing the stable release. A configuration
    # error must be a no-mutation failure rather than opening a cutover gap.
    attempts=${TYPELISP_STAGE0_PROMOTE_ATTEMPTS:-4}
    delay=${TYPELISP_STAGE0_PROMOTE_DELAY:-2}
    case "$attempts" in
        "" | 0* | *[!0-9]*)
            fail "TYPELISP_STAGE0_PROMOTE_ATTEMPTS must be a positive integer"
            return 1
            ;;
    esac
    case "$delay" in
        "" | *[!0-9]* | 0?*)
            fail "TYPELISP_STAGE0_PROMOTE_DELAY must be a non-negative integer"
            return 1
            ;;
    esac

    expected_names=
    for asset_path do
        [ -s "$asset_path" ] || {
            fail "candidate asset is missing or empty: $asset_path"
            return 1
        }
        asset_name=$(basename "$asset_path")
        case "$asset_name" in
            "" | *[!A-Za-z0-9._-]*)
                fail "candidate asset has non-portable name: $asset_name"
                return 1
                ;;
        esac
        if [ -z "$expected_names" ]; then
            expected_names=$asset_name
        else
            expected_names="$expected_names
$asset_name"
        fi
    done
    expected_names=$(printf '%s\n' "$expected_names" | LC_ALL=C sort)
    unique_count=$(printf '%s\n' "$expected_names" | LC_ALL=C uniq | wc -l | tr -d ' ')
    total_count=$(printf '%s\n' "$expected_names" | wc -l | tr -d ' ')
    if [ "$unique_count" -ne "$total_count" ]; then
        fail "candidate asset base names must be unique"
        return 1
    fi

    latest_main=$(current_main_sha) || return 1
    candidate_on_main "$latest_main" && on_main_status=0 || on_main_status=$?
    if [ "$on_main_status" -eq 2 ]; then
        return 1
    fi
    if [ "$on_main_status" -ne 0 ]; then
        echo "[stage0-publish] skipping $EXPECTED_SHA because it is not on main ($latest_main)"
        return 3
    fi
    candidate_newer_than_latest && newer_status=0 || newer_status=$?
    if [ "$newer_status" -eq 2 ]; then
        return 1
    fi
    if [ "$newer_status" -ne 0 ]; then
        echo "[stage0-publish] skipping $EXPECTED_SHA because $FINAL_TAG already targets it or a newer commit"
        return 3
    fi

    candidate_record=$(create_candidate_release) || return 1
    validate_release_record \
        "$candidate_record" "" true "$CANDIDATE_TAG" "$EXPECTED_SHA" 0 || return 1
    IFS='|' read -r CANDIDATE_ID _draft _tag _target _published upload_url <<EOF
$candidate_record
EOF
    upload_base=${upload_url%%\{*}

    for asset_path do
        asset_name=$(basename "$asset_path")
        echo "[stage0-publish] uploading $asset_name to draft release $CANDIDATE_ID"
        upload_candidate_asset "$upload_base" "$asset_path" "$asset_name"
    done
    asset_records=$(candidate_asset_records) || return 1
    validate_candidate_assets "$asset_records" "$expected_names" || return 1

    # Resolve the predecessor before the final main guard. Pagination can take
    # long enough for main to advance; this lookup is read-only and must not
    # widen the guarded mutation window below.
    existing_ids=$(release_ids_for_tag) || return 1
    existing_id=$(select_single_optional_release "$existing_ids" "$FINAL_TAG") || return 1

    # Main or the alias can move during asset upload or release discovery.
    # This second guard is immediately before the short destructive cutover; a
    # superseded publisher only deletes its private draft and leaves the stable
    # release untouched.
    latest_main=$(current_main_sha) || return 1
    candidate_on_main "$latest_main" && on_main_status=0 || on_main_status=$?
    if [ "$on_main_status" -eq 2 ]; then
        cleanup_candidate
        return 1
    fi
    if [ "$on_main_status" -ne 0 ]; then
        echo "[stage0-publish] discarding candidate $CANDIDATE_ID; $EXPECTED_SHA is no longer on main ($latest_main)"
        cleanup_candidate
        return 3
    fi
    candidate_newer_than_latest "$existing_id" && newer_status=0 || newer_status=$?
    if [ "$newer_status" -eq 2 ]; then
        cleanup_candidate
        return 1
    fi
    if [ "$newer_status" -ne 0 ]; then
        echo "[stage0-publish] discarding candidate $CANDIDATE_ID; $FINAL_TAG already targets $EXPECTED_SHA or a newer commit"
        cleanup_candidate
        return 3
    fi

    # Move the existing ref before removing the old release; release deletion
    # leaves its tag intact. A failed move must retain the public predecessor.
    move_final_tag || return 1
    CUTOVER_STARTED=1
    if [ -n "$existing_id" ]; then
        echo "[stage0-publish] removing previous $FINAL_TAG release $existing_id"
        delete_release "$existing_id" || return 1
    fi
    promote_retry_file=$(mktemp "${TMPDIR:-/tmp}/stage0-promote-retry.XXXXXX") || return 1
    STAGE0_PROMOTE_RETRY_AFTER_FILE=$promote_retry_file
    promoted=false
    attempt=1
    promote_delay=$delay
    while [ "$attempt" -le "$attempts" ]; do
        : > "$promote_retry_file"
        promote_rc=0
        promoted_record=$(promote_candidate_release) || promote_rc=$?
        if [ "$promote_rc" -eq 0 ]; then
            if validate_release_record \
                    "$promoted_record" "$CANDIDATE_ID" false "$FINAL_TAG" \
                    "$EXPECTED_SHA" 1; then
                promoted=true
                break
            fi
            if [ "$attempt" -lt "$attempts" ]; then
                echo "[stage0-publish] promotion not authoritative yet (attempt $attempt/$attempts); retrying in ${delay}s" >&2
                if [ "$delay" -gt 0 ]; then
                    sleep "$delay"
                fi
            fi
        elif [ "$promote_rc" -eq "$STAGE0_API_RETRYABLE" ]; then
            if [ "$attempt" -lt "$attempts" ]; then
                promote_hint=$(cat "$promote_retry_file" 2>/dev/null || true)
                promote_wait=$promote_delay
                case "$promote_hint" in
                    '' | *[!0-9]*) ;;
                    *)
                        if [ "$promote_hint" -gt "$promote_wait" ]; then
                            promote_wait=$promote_hint
                        fi
                        ;;
                esac
                echo "[stage0-publish] promotion request failed transiently (attempt $attempt/$attempts); retrying in ${promote_wait}s" >&2
                if [ "$promote_wait" -gt 0 ]; then
                    sleep "$promote_wait"
                fi
                if [ "$promote_delay" -gt 0 ]; then
                    promote_delay=$((promote_delay * 2))
                    promote_cap=30
                    [ "$delay" -le "$promote_cap" ] || promote_cap=$delay
                    [ "$promote_delay" -le "$promote_cap" ] || promote_delay=$promote_cap
                fi
            fi
        else
            rm -f "$promote_retry_file"
            STAGE0_PROMOTE_RETRY_AFTER_FILE=
            return 1
        fi
        attempt=$((attempt + 1))
    done
    rm -f "$promote_retry_file"
    STAGE0_PROMOTE_RETRY_AFTER_FILE=
    if [ "$promoted" != true ]; then
        fail "candidate release $CANDIDATE_ID could not be promoted to $FINAL_TAG"
        return 1
    fi
    echo "[stage0-publish] promoted release $CANDIDATE_ID to $FINAL_TAG"
    CANDIDATE_ID=

    # Main advancing past the promoted commit is expected; main no longer
    # containing it (a rewrite during cutover) is not, and must stay red.
    latest_main=$(current_main_sha) || return 1
    candidate_on_main "$latest_main" && on_main_status=0 || on_main_status=$?
    if [ "$on_main_status" -ne 0 ]; then
        fail "main ${latest_main:-<unresolved>} no longer contains $EXPECTED_SHA after $FINAL_TAG cutover"
        return 1
    fi
}

self_test() {
    expected_sha=0123456789abcdef0123456789abcdef01234567
    newer_sha=fedcba9876543210fedcba9876543210fedcba98
    older_sha=00000000000000000000000000000000000000aa
    test_dir=$(mktemp -d "${TMPDIR:-/tmp}/stage0-publish-self-test.XXXXXX")
    action_log=$test_dir/actions
    sleep_log=$test_dir/sleeps
    main_counter=$test_dir/main-counter
    latest_counter=$test_dir/latest-counter
    promote_counter=$test_dir/promote-counter
    candidate_draft_log=$test_dir/candidate-drafts
    asset_a=$test_dir/typelisp-stage0-linux
    asset_b=$test_dir/SHA256SUMS
    printf 'compiler\n' > "$asset_a"
    printf 'checksum\n' > "$asset_b"

    mock_main_values=
    mock_latest_values=
    mock_relations=
    mock_existing_ids=90
    mock_promote_drafts=false
    mock_promote_error=
    mock_promote_errors=
    mock_promote_published=2026-08-09T00:00:00Z
    mock_release_visibility=public
    mock_annotated_sha=$older_sha
    mock_tag_state=present
    mock_release_target=from-ref
    mock_delete_failure=false
    mock_catalog_failure=false
    mock_create_failure=

    sleep() {
        printf '%s\n' "$1" >> "$sleep_log"
    }

    # Exercise alias lookup and mutations at the real API adapter boundary.
    gh() {
        case "$*" in
            "api repos/$REPO/git/ref/tags/$FINAL_TAG --jq [.object.type, .object.sha] | join(\"|\")")
                latest_value=$(next_latest_value)
                case "$latest_value" in
                    none) echo 'gh: Not Found (HTTP 404)' >&2; return 1 ;;
                    denied) echo 'gh: Forbidden (HTTP 403)' >&2; return 1 ;;
                    permission-denied) echo 'gh: Resource not accessible by integration (HTTP 403)' >&2; return 1 ;;
                    secondary-rate-limit)
                        echo 'gh: You have exceeded a secondary rate limit. Please wait a few minutes before you try again. (HTTP 403)' >&2
                        return 1
                        ;;
                    rate-limit-429)
                        echo 'Retry-After: 7' >&2
                        echo 'gh: Too Many Requests (HTTP 429)' >&2
                        return 1
                        ;;
                    unavailable)
                        printf 'commit|%s\n' "$newer_sha"
                        echo 'gh: Service Unavailable (HTTP 503)' >&2
                        return 1
                        ;;
                    timeout)
                        echo 'Get "https://api.github.com/ref": net/http: TLS handshake timeout' >&2
                        return 1
                        ;;
                    bad-cert)
                        echo 'Get "https://api.github.com/ref": tls: x509: certificate signed by unknown authority' >&2
                        return 1
                        ;;
                    tag) echo 'tag|aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' ;;
                    bad-type) printf 'blob|%s\n' "$older_sha" ;;
                    empty-sha) echo 'commit|' ;;
                    short-sha) echo 'commit|abcd' ;;
                    bad-sha) echo 'commit|0123456789abcdef0123456789abcdef0123456g' ;;
                    *) printf 'commit|%s\n' "$latest_value" ;;
                esac
                ;;
            "api repos/$REPO/commits/refs%2Ftags%2F$FINAL_TAG --jq .sha")
                echo resolve-annotated >> "$action_log"
                [ "$mock_annotated_sha" != denied ] || return 1
                printf '%s\n' "$mock_annotated_sha"
                ;;
            "api repos/$REPO/releases/tags/$FINAL_TAG --jq .target_commitish")
                # Main-red control: the old adapter hides this newer draft.
                latest_value=$(next_latest_value)
                if [ "$mock_release_visibility" = draft ] || [ "$latest_value" = none ]; then
                    echo 'gh: Not Found (HTTP 404)' >&2
                    return 1
                fi
                printf '%s\n' "$latest_value"
                ;;
            "api repos/$REPO/releases/90 --jq .target_commitish")
                echo release-target >> "$action_log"
                [ "$mock_release_target" != denied ] || return 1
                if [ "$mock_release_target" = from-ref ]; then
                    latest_count=$(cat "$latest_counter")
                    latest_value=$(printf '%s\n' "$mock_latest_values" | sed -n "${latest_count}p")
                    if [ "$latest_value" = tag ]; then
                        printf '%s\n' "$mock_annotated_sha"
                    else
                        printf '%s\n' "$latest_value"
                    fi
                else
                    printf '%s\n' "$mock_release_target"
                fi
                ;;
            "api repos/$REPO/git/ref/tags/$FINAL_TAG --silent")
                printf 'inspect-tag:%s\n' "$FINAL_TAG" >> "$action_log"
                case "$mock_tag_state" in
                    absent | create-denied)
                        echo 'gh: Not Found (HTTP 404)' >&2
                        return 1
                        ;;
                esac
                if [ "$mock_tag_state" = inspect-denied ]; then
                    echo 'gh: Forbidden (HTTP 403)' >&2
                    return 1
                fi
                ;;
            "api repos/$REPO/git/refs/tags/$FINAL_TAG --method PATCH -f sha=$EXPECTED_SHA -F force=true --silent")
                if [ "$mock_tag_state" = denied ]; then
                    echo 'gh: Forbidden (HTTP 403)' >&2
                    return 1
                fi
                printf 'move-tag:%s:%s\n' "$FINAL_TAG" "$EXPECTED_SHA" >> "$action_log"
                ;;
            "api repos/$REPO/git/refs --method POST -f ref=refs/tags/$FINAL_TAG -f sha=$EXPECTED_SHA --silent")
                if [ "$mock_tag_state" = create-denied ]; then
                    echo 'gh: Forbidden (HTTP 403)' >&2
                    return 1
                fi
                printf 'create-tag:%s:%s\n' "$FINAL_TAG" "$EXPECTED_SHA" >> "$action_log"
                ;;
            "api repos/$REPO/releases --method POST -f tag_name=$CANDIDATE_TAG -f target_commitish=$EXPECTED_SHA "*)
                mock_create_response
                ;;
            "api repos/$REPO/releases?per_page=100 --paginate --jq .[] | select(.draft and .tag_name == \"$CANDIDATE_TAG\") | $RELEASE_RECORD_JQ")
                printf 'list-candidate\n' >> "$action_log"
                if [ "$mock_catalog_failure" = true ]; then
                    echo 'gh: Forbidden (HTTP 403)' >&2
                    return 1
                fi
                cat "$candidate_draft_log"
                ;;
            "api repos/$REPO/releases/$CANDIDATE_ID --method PATCH "*)
                mock_promote_response
                ;;
            *) self_test_fail "unexpected GitHub request: $*" ;;
        esac
    }

    current_main_sha() {
        count=$(cat "$main_counter")
        count=$((count + 1))
        printf '%s\n' "$count" > "$main_counter"
        printf 'main\n' >> "$action_log"
        printf '%s\n' "$mock_main_values" | sed -n "${count}p"
    }
    # One line per call; a line `none` models an absent alias.
    next_latest_value() {
        latest_count=$(cat "$latest_counter")
        latest_count=$((latest_count + 1))
        printf '%s\n' "$latest_count" > "$latest_counter"
        printf 'latest-target\n' >> "$action_log"
        latest_value=$(printf '%s\n' "$mock_latest_values" | sed -n "${latest_count}p")
        printf '%s\n' "$latest_value"
    }
    # `BASE HEAD status` rows; a missing row models an API failure.
    commit_relation() {
        printf 'compare:%s:%s\n' "$2" "$3" >> "$action_log"
        relation_row=$(printf '%s\n' "$mock_relations" | awk -v base="$2" -v head="$3" '$1 == base && $2 == head {print $3; exit}')
        [ -n "$relation_row" ] || return 1
        printf '%s\n' "$relation_row"
    }
    mock_create_response() {
        create_failure=
        if ! grep -Fxq create-candidate "$action_log"; then
            create_failure=$mock_create_failure
        fi
        printf 'create-candidate\n' >> "$action_log"
        if [ "$create_failure" = before-create ]; then
            echo 'gh: Service Unavailable (HTTP 503)' >&2
            return 1
        fi
        draft_id=$((100 + $(wc -l < "$candidate_draft_log")))
        draft_record=$(printf '%s|true|%s|%s||https://uploads.example/releases/%s/assets{?name,label}\n' \
            "$draft_id" "$CANDIDATE_TAG" "$EXPECTED_SHA" "$draft_id")
        printf '%s\n' "$draft_record" >> "$candidate_draft_log"
        case "$create_failure" in
            after-create-503) echo 'gh: Service Unavailable (HTTP 503)' >&2; return 1 ;;
            after-create-eof) echo 'Post "https://api.github.com/repos/example/project/releases": EOF' >&2; return 1 ;;
        esac
        printf '%s\n' "$draft_record"
    }
    # Exercise real upload_candidate_asset retry hygiene before overriding it:
    # 1) stale Retry-After headers/body from attempt 1 must not bleed into attempt 2;
    # 2) curl transport stderr is logged when curl exits non-zero;
    # 3) subshell trap cleans up stage0-upload.* temp dirs on both success and failure.
    upload_test_tmp="$test_dir/upload-tmp"
    mkdir -p "$upload_test_tmp"
    upload_calls="$test_dir/upload-calls"
    upload_log="$test_dir/upload.log"
    : > "$upload_calls"
    : > "$sleep_log"
    set +e
    (
        TMPDIR=$upload_test_tmp
        GH_TOKEN=fixture-token
        curl() {
            hdr=
            out=
            while [ "$#" -gt 0 ]; do
                case "$1" in
                    -D) hdr=$2; shift ;;
                    -o) out=$2; shift ;;
                esac
                shift
            done
            n=$(( $(wc -l < "$upload_calls") + 1 ))
            printf '%s\n' "$n" >> "$upload_calls"
            if [ "$n" -eq 1 ]; then
                printf 'HTTP/1.1 429 Too Many Requests\r\nRetry-After: 9\r\n\r\n' > "$hdr"
                printf '{"message":"API rate limit exceeded"}' > "$out"
                printf '429'
                return 0
            fi
            # Attempt 2 writes no headers (simulating curl or body-only 403);
            # stale Retry-After from attempt 1 must have been cleared.
            printf '{"message":"Resource not accessible by integration"}' > "$out"
            printf '403'
            return 0
        }
        upload_candidate_asset "https://uploads.example/releases/1/assets" "$asset_a" "typelisp-stage0-linux"
    ) >"$upload_log" 2>&1
    upload_stale_rc=$?
    set -e
    [ "$upload_stale_rc" -eq 1 ] ||
        self_test_fail "upload_candidate_asset stale-header test exited $upload_stale_rc, expected 1" || return 1
    [ "$(wc -l < "$upload_calls")" -eq 2 ] ||
        self_test_fail "upload_candidate_asset retried non-retryable 403 due to stale headers (calls=$(wc -l < "$upload_calls"))" || return 1
    [ "$(cat "$sleep_log")" = "9" ] ||
        self_test_fail "upload_candidate_asset expected single 9s sleep, got: $(tr '\n' ' ' < "$sleep_log")" || return 1
    for leftover in "$upload_test_tmp"/stage0-upload.*; do
        [ ! -e "$leftover" ] ||
            self_test_fail "upload_candidate_asset left temp dir after failure: $leftover" || return 1
    done

    : > "$upload_calls"
    : > "$sleep_log"
    set +e
    (
        TMPDIR=$upload_test_tmp
        GH_TOKEN=fixture-token
        curl() {
            hdr=
            out=
            while [ "$#" -gt 0 ]; do
                case "$1" in
                    -D) hdr=$2; shift ;;
                    -o) out=$2; shift ;;
                esac
                shift
            done
            n=$(( $(wc -l < "$upload_calls") + 1 ))
            printf '%s\n' "$n" >> "$upload_calls"
            if [ "$n" -eq 1 ]; then
                echo 'curl: (56) Recv failure: Connection reset by peer' >&2
                printf '000'
                return 56
            fi
            printf 'HTTP/1.1 201 Created\r\n\r\n' > "$hdr"
            printf '{}' > "$out"
            printf '201'
            return 0
        }
        upload_candidate_asset "https://uploads.example/releases/1/assets" "$asset_a" "typelisp-stage0-linux"
    ) >"$upload_log" 2>&1
    upload_transport_rc=$?
    set -e
    [ "$upload_transport_rc" -eq 0 ] ||
        self_test_fail "upload_candidate_asset transport retry exited $upload_transport_rc, expected 0" || return 1
    grep -F 'Recv failure: Connection reset by peer' "$upload_log" >/dev/null 2>&1 ||
        self_test_fail "upload_candidate_asset did not log curl transport stderr" || return 1
    [ "$(cat "$sleep_log")" = "2" ] ||
        self_test_fail "upload_candidate_asset expected 2s sleep on transport retry, got: $(tr '\n' ' ' < "$sleep_log")" || return 1
    for leftover in "$upload_test_tmp"/stage0-upload.*; do
        [ ! -e "$leftover" ] ||
            self_test_fail "upload_candidate_asset left temp dir after success: $leftover" || return 1
    done

    upload_candidate_asset() {
        printf 'upload:%s\n' "$3" >> "$action_log"
    }
    candidate_asset_records() {
        printf 'inspect-assets\n' >> "$action_log"
        printf 'SHA256SUMS|uploaded|9\ntypelisp-stage0-linux|uploaded|9\n'
    }
    release_ids_for_tag() {
        printf 'list-existing\n' >> "$action_log"
        [ "$mock_catalog_failure" = false ] || return 1
        printf '%s\n' "$mock_existing_ids"
    }
    delete_release() {
        printf 'delete-release:%s\n' "$1" >> "$action_log"
        if [ "$1" = 90 ] && [ "$mock_delete_failure" = true ]; then
            echo 'injected predecessor deletion failure' >&2
            return 1
        fi
    }
    delete_candidate_tag() {
        printf 'delete-candidate-tag:%s\n' "$CANDIDATE_TAG" >> "$action_log"
    }
    mock_promote_response() {
        promote_count=$(cat "$promote_counter")
        promote_count=$((promote_count + 1))
        printf '%s\n' "$promote_count" > "$promote_counter"
        printf 'promote:%s\n' "$CANDIDATE_ID" >> "$action_log"
        if [ -n "$mock_promote_errors" ]; then
            promote_step_err=$(printf '%s\n' "$mock_promote_errors" | sed -n "${promote_count}p")
            case "$promote_step_err" in
                "" | ok) ;;
                secondary-403)
                    echo 'gh: You have exceeded a secondary rate limit (HTTP 403)' >&2
                    return 1
                    ;;
                rate-limit-429)
                    echo 'Retry-After: 7' >&2
                    echo 'gh: Too Many Requests (HTTP 429)' >&2
                    return 1
                    ;;
                503)
                    echo 'gh: Service Unavailable (HTTP 503)' >&2
                    return 1
                    ;;
                perm-403)
                    echo 'gh: Resource not accessible by integration (HTTP 403)' >&2
                    return 1
                    ;;
                *)
                    printf '%s\n' "$promote_step_err" >&2
                    return 1
                    ;;
            esac
        fi
        if [ -n "$mock_promote_error" ]; then
            printf '%s\n' "$mock_promote_error" >&2
            return 1
        fi
        promote_draft=$(printf '%s\n' "$mock_promote_drafts" |
            sed -n "${promote_count}p")
        [ -n "$promote_draft" ] || promote_draft=false
        promote_published=$mock_promote_published
        [ "$promote_draft" != true ] || promote_published=
        printf '%s|%s|%s|%s|%s|https://uploads.example/releases/%s/assets{?name,label}\n' \
            "$CANDIDATE_ID" "$promote_draft" "$FINAL_TAG" "$EXPECTED_SHA" \
            "$promote_published" "$CANDIDATE_ID"
    }
    reset_case() {
        : > "$action_log"
        : > "$sleep_log"
        : > "$candidate_draft_log"
        printf '0\n' > "$main_counter"
        printf '0\n' > "$latest_counter"
        printf '0\n' > "$promote_counter"
        mock_main_values=$1
        mock_latest_values=$2
        mock_relations=$3
        CANDIDATE_ID=
        CUTOVER_STARTED=0
    }
    self_test_fail() {
        echo "stage0 publish self-test: $*" >&2
        cat "$action_log" >&2
        rm -rf "$test_dir"
        return 1
    }
    # Runs one case and checks its exit status; stable-release mutations are
    # forbidden unless the case expects a promotion.
    run_case() {
        case_name=$1
        expected_status=$2
        case_output=$test_dir/case-output
        set +e
        publish_latest "$asset_a" "$asset_b" > "$case_output" 2>&1
        case_status=$?
        set -e
        cat "$case_output"
        [ "$case_status" -eq "$expected_status" ] ||
            self_test_fail "$case_name exited $case_status, expected $expected_status" || return 1
        if [ "$expected_status" -ne 0 ] &&
            grep -E 'delete-release:90|delete-tag|move-tag:|create-tag:|promote:' "$action_log" >/dev/null 2>&1; then
            self_test_fail "$case_name reached the stable cutover" || return 1
        fi
        if [ "$expected_status" -eq 0 ]; then
            grep -E "\[stage0-publish\] (moved tag $FINAL_TAG to|created tag $FINAL_TAG at) $EXPECTED_SHA" \
                "$case_output" >/dev/null 2>&1 ||
                self_test_fail "$case_name did not report the successful tag mutation" || return 1
        fi
    }

    REPO=example/project
    EXPECTED_SHA=$expected_sha
    CANDIDATE_TAG=stage0-candidate-1-1
    NOTES_FILE=$test_dir/notes
    printf 'notes\n' > "$NOTES_FILE"
    TYPELISP_STAGE0_PROMOTE_ATTEMPTS=4
    TYPELISP_STAGE0_PROMOTE_DELAY=0
    advance="$older_sha $expected_sha ahead"

    # Happy path: the complete draft is prepared before the old alias is
    # touched, promotion is one explicit operation, and the candidate is
    # checked against main and the current alias on both sides of the cutover.
    reset_case "$expected_sha
$expected_sha
$expected_sha" "$older_sha
$older_sha" "$advance"
    run_case happy-path 0 || return 1
    expected_actions="main
latest-target
compare:$older_sha:$expected_sha
create-candidate
upload:typelisp-stage0-linux
upload:SHA256SUMS
inspect-assets
list-existing
main
latest-target
compare:$older_sha:$expected_sha
inspect-tag:stage0-latest
move-tag:stage0-latest:$expected_sha
delete-release:90
promote:100
main"
    [ "$(cat "$action_log")" = "$expected_actions" ] ||
        self_test_fail "happy-path action mismatch" || return 1

    # A lost response must resolve the draft before any second POST.
    for mock_create_failure in after-create-503 after-create-eof before-create; do
        reset_case "$expected_sha
$expected_sha
$expected_sha" "$older_sha
$older_sha" "$advance"
        run_case "$mock_create_failure" 0 || return 1
        expected_create_actions='create-candidate
list-candidate'
        if [ "$mock_create_failure" = before-create ]; then
            expected_create_actions="$expected_create_actions
create-candidate"
        fi
        [ "$(grep -Ex 'create-candidate|list-candidate' "$action_log")" = "$expected_create_actions" ] &&
            [ "$(wc -l < "$candidate_draft_log")" -eq 1 ] &&
            grep -Fxq 'promote:100' "$action_log" ||
            self_test_fail "$mock_create_failure did not promote exactly one draft" || return 1
    done
    reset_case "$expected_sha" "$older_sha" "$advance"
    mock_create_failure=after-create-eof
    mock_catalog_failure=true
    run_case failed-draft-lookup 1 || return 1
    [ "$(grep -Ex 'create-candidate|list-candidate' "$action_log")" = 'create-candidate
list-candidate' ] ||
        self_test_fail "failed draft lookup retried the POST" || return 1
    mock_create_failure=
    mock_catalog_failure=false

    # Main advancing past the candidate at every checkpoint is normal: the
    # candidate is still on main and newer than the alias, so it is promoted.
    reset_case "$newer_sha
$newer_sha
$newer_sha" "$older_sha
$older_sha" "$advance
$expected_sha $newer_sha ahead"
    run_case main-advanced 0 || return 1
    grep -F 'promote:100' "$action_log" >/dev/null 2>&1 ||
        self_test_fail "main-advanced candidate was not promoted" || return 1

    # No alias yet, or an alias off main's history, is replaced.
    reset_case "$expected_sha
$expected_sha
$expected_sha" "none
none" ""
    run_case no-alias 0 || return 1
    mock_tag_state=absent
    mock_existing_ids=
    reset_case "$expected_sha
$expected_sha
$expected_sha" "none
none" ""
    run_case missing-tag 0 || return 1
    grep -F "create-tag:$FINAL_TAG:$expected_sha" "$action_log" >/dev/null 2>&1 ||
        self_test_fail "missing tag was not created" || return 1
    if grep -F 'delete-release:' "$action_log" >/dev/null 2>&1; then
        self_test_fail "first publication deleted an existing release" || return 1
    fi
    mock_existing_ids=90
    mock_tag_state=denied
    reset_case "$expected_sha
$expected_sha" "$older_sha
$older_sha" "$advance"
    run_case tag-update-denied 1 || return 1
    mock_tag_state=inspect-denied
    reset_case "$expected_sha
$expected_sha" "$older_sha
$older_sha" "$advance"
    run_case tag-inspection-denied 1 || return 1
    mock_tag_state=create-denied
    reset_case "$expected_sha
$expected_sha" "$older_sha
$older_sha" "$advance"
    run_case tag-create-denied 1 || return 1
    mock_tag_state=present
    reset_case "$expected_sha
$expected_sha
$expected_sha" "$older_sha
$older_sha" "$older_sha $expected_sha diverged"
    run_case alias-off-main 0 || return 1

    # A PATCH response that remains draft is not authoritative. The bounded
    # promotion loop must issue another explicit PATCH and accept only the
    # public response.
    reset_case "$expected_sha
$expected_sha
$expected_sha" "$older_sha
$older_sha" "$advance"
    mock_promote_drafts='true
false'
    run_case draft-retry 0 || return 1
    [ "$(cat "$promote_counter")" -eq 2 ] ||
        self_test_fail "did not retry draft promotion" || return 1
    mock_promote_drafts=false

    # Invalid retry configuration is rejected before any lookup, so it cannot
    # create a draft or enter the stable cutover (including zero/leading-zero
    # values like 0 and 00).
    for invalid_attempts in invalid 0 00 000; do
        reset_case "$expected_sha" "$older_sha" "$advance"
        TYPELISP_STAGE0_PROMOTE_ATTEMPTS=$invalid_attempts
        run_case "invalid-config-$invalid_attempts" 1 || return 1
        [ ! -s "$action_log" ] ||
            self_test_fail "invalid configuration ($invalid_attempts) touched release state" || return 1
    done
    TYPELISP_STAGE0_PROMOTE_ATTEMPTS=4

    # Skips before staging create no release at all: a candidate no longer on
    # main, one older than the alias, and one the alias already targets.
    expect_no_candidate() {
        if grep -F 'create-candidate' "$action_log" >/dev/null 2>&1; then
            self_test_fail "$1 created a candidate before skipping" || return 1
        fi
    }
    for retryable_ref in unavailable timeout secondary-rate-limit; do
        reset_case "$expected_sha
$expected_sha
$expected_sha" "$retryable_ref
$older_sha
$older_sha" "$advance"
        run_case "retry-$retryable_ref" 0 || return 1
        [ "$(cat "$latest_counter")" -eq 3 ] && [ "$(cat "$sleep_log")" = 2 ] ||
            self_test_fail "$retryable_ref did not retry the first alias lookup once" || return 1
    done
    reset_case "$expected_sha
$expected_sha
$expected_sha" "rate-limit-429
$older_sha
$older_sha" "$advance"
    run_case retry-rate-limit-429 0 || return 1
    [ "$(cat "$latest_counter")" -eq 3 ] && [ "$(cat "$sleep_log")" = 7 ] ||
        self_test_fail "429 Retry-After did not honor server wait (got '$(cat "$sleep_log")', want 7)" || return 1
    for permanent_ref in denied permission-denied bad-cert; do
        reset_case "$expected_sha" "$permanent_ref
$older_sha" "$advance"
        run_case "permanent-$permanent_ref" 1 || return 1
        expect_no_candidate "$permanent_ref" || return 1
        [ "$(cat "$latest_counter")" -eq 1 ] && [ ! -s "$sleep_log" ] ||
            self_test_fail "$permanent_ref retried a permanent failure" || return 1
    done
    reset_case "$expected_sha" 'unavailable
unavailable
unavailable' "$advance"
    run_case exhausted-alias-retry 1 || return 1
    expect_no_candidate exhausted-alias-retry || return 1
    [ "$(cat "$latest_counter")" -eq 3 ] && [ "$(cat "$sleep_log")" = '2
4' ] ||
        self_test_fail "alias lookup did not exhaust the bounded backoff" || return 1
    grep -F '(attempt 3/3)' "$case_output" >/dev/null &&
        grep -F 'Service Unavailable (HTTP 503)' "$case_output" >/dev/null ||
        self_test_fail "exhausted alias lookup did not log its failure" || return 1

    # Genuine permission 403 fails fast on attempt 1, while retryable HTTP
    # failures (503, 403 secondary rate limit, 429+Retry-After) consume the
    # remaining TYPELISP_STAGE0_PROMOTE_ATTEMPTS budget instead of aborting on
    # attempt 1.
    for promote_http_status in 403 503; do
        reset_case "$expected_sha
$expected_sha
$expected_sha" "$older_sha
$older_sha" "$advance"
        mock_promote_error="gh: injected promotion failure (HTTP $promote_http_status)"
        expected_promote_attempts=1
        [ "$promote_http_status" != 503 ] || expected_promote_attempts=$TYPELISP_STAGE0_PROMOTE_ATTEMPTS
        set +e
        publish_latest "$asset_a" "$asset_b" > "$test_dir/promote-error-output" 2>&1
        failed_promote_status=$?
        set -e
        [ "$failed_promote_status" -eq 1 ] &&
            [ "$(cat "$promote_counter")" -eq "$expected_promote_attempts" ] &&
            [ "$(cat "$main_counter")" -eq 2 ] ||
            self_test_fail "promotion HTTP $promote_http_status did not respect promotion retry budget (got $(cat "$promote_counter"), want $expected_promote_attempts)" || return 1
    done
    mock_promote_error=

    reset_case "$expected_sha
$expected_sha
$expected_sha" "$older_sha
$older_sha" "$advance"
    mock_promote_errors='secondary-403
ok'
    run_case promote-secondary-403-retry 0 || return 1
    [ "$(cat "$promote_counter")" -eq 2 ] ||
        self_test_fail "promote secondary 403 did not retry and succeed" || return 1

    reset_case "$expected_sha
$expected_sha
$expected_sha" "$older_sha
$older_sha" "$advance"
    mock_promote_errors='rate-limit-429
ok'
    run_case promote-429-retry-after 0 || return 1
    [ "$(cat "$promote_counter")" -eq 2 ] && [ "$(cat "$sleep_log")" = 7 ] ||
        self_test_fail "promote 429 did not honor Retry-After (attempts=$(cat "$promote_counter"), sleeps='$(cat "$sleep_log")')" || return 1

    reset_case "$expected_sha
$expected_sha
$expected_sha" "$older_sha
$older_sha" "$advance"
    mock_promote_errors='503
503
503
ok'
    run_case promote-503-consumes-budget 0 || return 1
    [ "$(cat "$promote_counter")" -eq 4 ] ||
        self_test_fail "promote 503 did not consume remaining TYPELISP_STAGE0_PROMOTE_ATTEMPTS" || return 1

    reset_case "$expected_sha
$expected_sha
$expected_sha" "$older_sha
$older_sha" "$advance"
    mock_promote_errors='perm-403
ok'
    set +e
    publish_latest "$asset_a" "$asset_b" > "$test_dir/promote-perm-403-output" 2>&1
    perm_403_status=$?
    set -e
    [ "$perm_403_status" -eq 1 ] &&
        [ "$(cat "$promote_counter")" -eq 1 ] &&
        [ ! -s "$sleep_log" ] ||
        self_test_fail "promote permission 403 did not fail fast" || return 1
    mock_promote_errors=

    reset_case "$newer_sha" "$older_sha" "$expected_sha $newer_sha diverged"
    run_case not-on-main 3 || return 1
    expect_no_candidate not-on-main || return 1
    reset_case "$newer_sha" "$older_sha" "$expected_sha $newer_sha behind"
    run_case main-rewound 3 || return 1
    expect_no_candidate main-rewound || return 1
    reset_case "$expected_sha" "$newer_sha" "$newer_sha $expected_sha behind"
    run_case older-than-alias 3 || return 1
    expect_no_candidate older-than-alias || return 1
    reset_case "$expected_sha" "$expected_sha" ""
    run_case already-promoted 3 || return 1
    expect_no_candidate already-promoted || return 1

    # Release visibility must not turn an existing newer/equal Git tag into
    # absence. Exercise the real target adapter at the mocked API boundary.
    mock_release_visibility=draft
    reset_case "$newer_sha
$newer_sha
$newer_sha" "$newer_sha
$newer_sha" "$expected_sha $newer_sha ahead
$newer_sha $expected_sha behind"
    run_case newer-draft-alias 3 || return 1
    expect_no_candidate newer-draft-alias || return 1
    reset_case "$expected_sha
$expected_sha
$expected_sha" "$expected_sha
$expected_sha" ""
    run_case equal-draft-alias 3 || return 1
    expect_no_candidate equal-draft-alias || return 1
    reset_case "$expected_sha
$expected_sha" "$older_sha
$newer_sha" "$advance
$newer_sha $expected_sha behind"
    run_case draft-alias-advanced-during-upload 3 || return 1
    grep -F 'delete-release:100' "$action_log" >/dev/null 2>&1 ||
        self_test_fail "did not discard candidate superseded by a draft" || return 1
    mock_release_visibility=public

    reset_case "$expected_sha
$expected_sha
$expected_sha" "tag
tag" "$advance"
    run_case annotated-alias 0 || return 1
    [ "$(grep -c '^resolve-annotated$' "$action_log")" -eq 2 ] ||
        self_test_fail "annotated tag was not resolved at both checkpoints" || return 1
    for invalid_ref in denied bad-type empty-sha short-sha bad-sha; do
        reset_case "$expected_sha" "$invalid_ref" ""
        run_case "invalid-ref-$invalid_ref" 1 || return 1
        expect_no_candidate "invalid-ref-$invalid_ref" || return 1
    done
    for invalid_target in denied '' abcd 0123456789abcdef0123456789abcdef0123456g; do
        mock_annotated_sha=$invalid_target
        reset_case "$expected_sha" tag ""
        run_case invalid-annotated-target 1 || return 1
        expect_no_candidate invalid-annotated-target || return 1
    done
    mock_annotated_sha=$older_sha

    mock_annotated_sha=$expected_sha
    reset_case "$expected_sha" tag ""
    run_case annotated-alias-already-current 3 || return 1
    expect_no_candidate annotated-alias-already-current || return 1
    mock_annotated_sha=$older_sha

    # An interrupted cutover has moved the ref but retained the old release.
    # A fresh same-commit attempt must finish replacing that older payload.
    reset_case "$expected_sha
$expected_sha
$expected_sha" "$older_sha
$older_sha" "$advance"
    mock_delete_failure=true
    set +e
    publish_latest "$asset_a" "$asset_b" > "$test_dir/interrupted-output" 2>&1
    interrupted_status=$?
    set -e
    [ "$interrupted_status" -eq 1 ] ||
        self_test_fail "predecessor deletion failure was ignored" || return 1
    if grep -F 'promote:' "$action_log" >/dev/null 2>&1; then
        self_test_fail "promotion continued after failed predecessor deletion" || return 1
    fi
    grep -F "move-tag:$FINAL_TAG:$expected_sha" "$action_log" >/dev/null 2>&1 ||
        self_test_fail "interrupted fixture did not move the tag" || return 1
    mock_delete_failure=false
    mock_release_target=$older_sha
    reset_case "$expected_sha
$expected_sha
$expected_sha" "$expected_sha
$expected_sha" "$advance"
    run_case interrupted-tag-cutover-resume 0 || return 1
    [ "$(grep -c '^list-existing$' "$action_log")" -eq 2 ] ||
        self_test_fail "recovery repeated release discovery inside the final guard" || return 1

    # Deletion can also finish before promotion fails: the tag then exists
    # without a release. A retry restores it without deleting another release.
    mock_existing_ids=
    reset_case "$expected_sha
$expected_sha
$expected_sha" "$expected_sha
$expected_sha" ""
    run_case interrupted-release-cutover-resume 0 || return 1
    if grep -F 'delete-release:' "$action_log" >/dev/null 2>&1; then
        self_test_fail "release recovery deleted a nonexistent predecessor" || return 1
    fi
    mock_existing_ids=90

    # Inconsistent/newer metadata or an unanswerable recovery lookup cannot
    # justify replacing the current release, even when the ref equals us.
    mock_release_target=$newer_sha
    reset_case "$newer_sha
$newer_sha
$newer_sha" "$expected_sha
$expected_sha" "$expected_sha $newer_sha ahead
$newer_sha $expected_sha behind"
    run_case newer-release-after-tag-read 3 || return 1
    expect_no_candidate newer-release-after-tag-read || return 1
    for invalid_release_target in '' abcd denied; do
        mock_release_target=$invalid_release_target
        reset_case "$expected_sha" "$expected_sha" ""
        run_case invalid-recovery-target 1 || return 1
        expect_no_candidate invalid-recovery-target || return 1
    done
    mock_existing_ids='90
91'
    reset_case "$expected_sha" "$expected_sha" ""
    run_case duplicate-recovery-releases 1 || return 1
    expect_no_candidate duplicate-recovery-releases || return 1
    mock_existing_ids=90
    mock_release_target=from-ref
    mock_catalog_failure=true
    reset_case "$expected_sha" "$expected_sha" ""
    run_case recovery-catalog-unavailable 1 || return 1
    expect_no_candidate recovery-catalog-unavailable || return 1
    mock_catalog_failure=false

    # An API that cannot answer fails the run instead of skipping promotion.
    reset_case "$newer_sha" "$older_sha" ""
    run_case compare-unavailable 1 || return 1
    reset_case "$newer_sha" "$older_sha" "$expected_sha $newer_sha unknown"
    run_case compare-unknown-status 1 || return 1
    reset_case "" "$older_sha" "$advance"
    run_case main-unresolved 1 || return 1

    # If a newer run promoted the alias while this one uploaded, or main was
    # rewritten, only the private candidate is removed; the stable release/tag
    # mutation functions must not run (the read-only predecessor lookup is
    # allowed before the final guard).
    reset_case "$expected_sha
$expected_sha" "$older_sha
$newer_sha" "$advance
$newer_sha $expected_sha behind"
    run_case alias-advanced-during-upload 3 || return 1
    case "$(cat "$action_log")" in
        *"delete-release:100"*"delete-candidate-tag:$CANDIDATE_TAG"*) ;;
        *) self_test_fail "did not clean the superseded candidate" || return 1 ;;
    esac
    reset_case "$expected_sha
$newer_sha" "$older_sha
$older_sha" "$advance
$expected_sha $newer_sha diverged"
    run_case main-rewritten-during-upload 3 || return 1
    case "$(cat "$action_log")" in
        *"delete-release:100"*) ;;
        *) self_test_fail "did not clean the stale candidate" || return 1 ;;
    esac

    # Main no longer containing the promoted commit after cutover stays red.
    reset_case "$expected_sha
$expected_sha
$newer_sha" "$older_sha
$older_sha" "$advance
$expected_sha $newer_sha diverged"
    set +e
    publish_latest "$asset_a" "$asset_b"
    rewritten_status=$?
    set -e
    [ "$rewritten_status" -eq 1 ] ||
        self_test_fail "post-cutover rewrite exited $rewritten_status, expected 1" || return 1

    expect_names=$(printf '%s\n' SHA256SUMS typelisp-stage0-linux | LC_ALL=C sort)
    validate_candidate_assets \
        'SHA256SUMS|uploaded|9
typelisp-stage0-linux|uploaded|9' \
        "$expect_names"
    if validate_candidate_assets \
        'SHA256SUMS|starter|0
typelisp-stage0-linux|uploaded|9' \
        "$expect_names" >/dev/null 2>&1; then
        self_test_fail "accepted incomplete candidate asset" || return 1
    fi
    if validate_release_record \
        "100|true|$FINAL_TAG|$expected_sha||upload" \
        100 false "$FINAL_TAG" "$expected_sha" 1 >/dev/null 2>&1; then
        self_test_fail "accepted draft promotion result" || return 1
    fi
    if select_single_optional_release '90
91' "$FINAL_TAG" >/dev/null 2>&1; then
        self_test_fail "accepted duplicate stable releases" || return 1
    fi

    rm -rf "$test_dir"
    echo "stage0 latest publication self-test passed"
}

if [ "${1:-}" = --self-test ]; then
    [ "$#" -eq 1 ] || {
        usage >&2
        exit 2
    }
    self_test
    exit 0
fi

[ "$#" -ge 6 ] || {
    usage >&2
    exit 2
}
REPO=$1
EXPECTED_SHA=$2
CANDIDATE_TAG=$3
NOTES_FILE=$4
shift 4

case "$REPO" in
    */*) ;;
    *)
        fail "repository must be OWNER/REPO: $REPO"
        exit 2
        ;;
esac
case "$EXPECTED_SHA" in
    *[!0-9a-f]* | "")
        fail "expected SHA must be lowercase hexadecimal"
        exit 2
        ;;
esac
[ "${#EXPECTED_SHA}" -eq 40 ] || {
    fail "expected SHA must contain 40 hexadecimal characters"
    exit 2
}
case "$CANDIDATE_TAG" in
    "" | *[!A-Za-z0-9._-]*)
        fail "candidate tag has invalid characters: $CANDIDATE_TAG"
        exit 2
        ;;
esac
[ "$CANDIDATE_TAG" != "$FINAL_TAG" ] || {
    fail "candidate tag must differ from $FINAL_TAG"
    exit 2
}
[ -s "$NOTES_FILE" ] || {
    fail "notes file is missing or empty: $NOTES_FILE"
    exit 2
}
for command in gh curl jq; do
    command -v "$command" >/dev/null 2>&1 || {
        fail "missing required command: $command"
        exit 2
    }
done

trap cleanup_candidate 0 1 2 15
publish_latest "$@"
trap - 0 1 2 15
