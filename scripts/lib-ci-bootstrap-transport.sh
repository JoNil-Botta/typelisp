#!/usr/bin/env sh
# lib-ci-bootstrap-transport.sh - hand a hosted CI lane's converged bootstrap
# to its sibling lane of the same run attempt. Sourced by ci-verify.sh after
# lib-ci-local.sh; the self-test is scripts/verify-ci-compiler-artifacts.sh.
#
# The lane that bootstraps packs the scripts/lib-ci-local.sh cache entry file
# set (a stage3 fixpoint only) as one tar and its digest, and the workflow
# uploads them as ci-bootstrap-<lane>-r<run>-a<attempt> while the lane's other
# gates run. The set digest is the SHA-256 of the entry's SHA256SUMS, so it
# names the set's file contents only, never tar metadata such as mtimes: two
# bootstraps that build the same bytes export the same digest. A lane whose
# bootstrap starts later looks for its sibling's set once (it never waits): if
# present, it checks the digest, the set's own SHA256SUMS (and that no file is
# outside it) and its HEAD/HEAD^{tree} stamps, and reproduces stage3.s and the
# stage3 binary on its own runner instead of bootstrapping
# (TYPELISP_BOOTSTRAP_PHASE=transported). Each lane's receipt row
# (built|exported|transported, sibling, set digest) enters its compiler
# envelope, and the host aggregate requires a consumed set's digest to equal
# the one its producing sibling sealed as exported.

CI_BOOTSTRAP_TRANSPORT_DIR="$ROOT/target/ci-bootstrap-transport"

# True in a hosted CI lane with sealed envelopes and the default workdir.
ci_bootstrap_transport_enabled() {
    [ "${GITHUB_ACTIONS:-}" = true ] && [ "${TYPELISP_CI_COMPILER_ENVELOPES:-0}" = 1 ] &&
        [ -z "${TYPELISP_BOOTSTRAP_WORKDIR:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ] &&
        [ -n "$(ci_bootstrap_transport_sibling "${TYPELISP_CI_LANE:-}")" ] &&
        case "${GITHUB_RUN_ID:-}:${GITHUB_RUN_ATTEMPT:-}" in
            *[!0-9:]* | :* | *:) false ;;
            *) true ;;
        esac
}

ci_bootstrap_transport_sibling() {
    case "$1" in
        linux-1) echo linux-2 ;;
        linux-2) echo linux-1 ;;
        windows-1) echo windows-2 ;;
        windows-2) echo windows-1 ;;
    esac
}

ci_bootstrap_transport_artifact() {
    printf 'ci-bootstrap-%s-r%s-a%s\n' "$1" "$GITHUB_RUN_ID" "$GITHUB_RUN_ATTEMPT"
}

# ci_bootstrap_transport_receipt ROLE SIBLING SET_SHA256
ci_bootstrap_transport_receipt() {
    mkdir -p "$CI_BOOTSTRAP_TRANSPORT_DIR" &&
        printf '%s\t%s\t%s\n' "$1" "$2" "$3" > "$CI_BOOTSTRAP_TRANSPORT_DIR/receipt.tsv"
}

ci_bootstrap_transport_sha256() {
    sha256sum < "$1" | cut -c 1-64
}

# The content digest of an unpacked or stored set: its SHA256SUMS' SHA-256.
ci_bootstrap_transport_set_digest() {
    ci_bootstrap_transport_sha256 "$1/SHA256SUMS"
}

# ci_bootstrap_transport_pack ROOT WORKDIR CONVERGED_BIN OUT
#   Write OUT/bootstrap-set.tar (one cache entry named "set") and
#   OUT/bootstrap-set.sha256, its content digest. A stage4 fallback is never
#   packed.
ci_bootstrap_transport_pack() {
    case "$(basename -- "$3")" in
        stage3 | stage3.exe) ;;
        *)
            echo "[ci-bootstrap-transport] a $(basename -- "$3") fallback fixpoint is never transported"
            return 1
            ;;
    esac
    rm -rf "$4" && mkdir -p "$4" || return 1
    ci_local_cache_store "$4/set" "$1" "$2" "$3" > /dev/null || return 1
    ci_bootstrap_transport_set_digest "$4/set" > "$4/bootstrap-set.sha256" || return 1
    tar -cf "$4/bootstrap-set.tar" -C "$4" set || return 1
    rm -rf "$4/set"
}

# ci_bootstrap_transport_unpack ROOT IN OUT
#   Unpack IN/bootstrap-set.tar as OUT/set and check that the entry's
#   SHA256SUMS holds for exactly its files, its content digest against
#   IN/bootstrap-set.sha256, its stage3 fixpoint and its stamps against ROOT's
#   HEAD and HEAD^{tree}. Print the set digest.
ci_bootstrap_transport_unpack() {
    _cbtu_sha=$(cat "$2/bootstrap-set.sha256" 2>/dev/null) || _cbtu_sha=
    case "$_cbtu_sha" in
        *[!0-9a-f]* | '') _cbtu_sha= ;;
    esac
    rm -rf "$3" && mkdir -p "$3" || return 1
    if [ ! -f "$2/bootstrap-set.tar" ] || ! tar -xf "$2/bootstrap-set.tar" -C "$3"; then
        echo "[ci-bootstrap-transport] the bootstrap set did not unpack" >&2
        return 1
    fi
    if ! ci_local_cache_valid "$3/set"; then
        echo "[ci-bootstrap-transport] the bootstrap set fails its own SHA256SUMS" >&2
        return 1
    fi
    # The digest covers only the files SHA256SUMS lists; nothing else may ride
    # along into the restored workdir.
    if [ "$(cd "$3" && find . ! -type d | LC_ALL=C sort)" != "$( (printf './set/%s\n' SHA256SUMS compiler.ok
        cut -c 67- "$3/set/SHA256SUMS" | sed 's|^|./set/|') | LC_ALL=C sort)" ]; then
        echo "[ci-bootstrap-transport] the bootstrap set holds a file outside its SHA256SUMS" >&2
        return 1
    fi
    if [ "${#_cbtu_sha}" -ne 64 ] || [ "$(ci_bootstrap_transport_set_digest "$3/set")" != "$_cbtu_sha" ]; then
        echo "[ci-bootstrap-transport] the bootstrap set differs from its producer's recorded digest" >&2
        return 1
    fi
    case "$(cat "$3/set/converged")" in
        stage3 | stage3.exe) ;;
        *)
            echo "[ci-bootstrap-transport] the bootstrap set is not a stage3 fixpoint" >&2
            return 1
            ;;
    esac
    if ! ci_local_cache_matches_provenance "$3/set" "$1"; then
        echo "[ci-bootstrap-transport] the bootstrap set was built from another HEAD or tree" >&2
        return 1
    fi
    printf '%s\n' "$_cbtu_sha"
}

# Pack this lane's bootstrap for its sibling. The workflow uploads it once
# "ready" exists. Never fails the lane: on any error it records a plain build.
ci_bootstrap_transport_export() {
    _cbte_sibling=$(ci_bootstrap_transport_sibling "$TYPELISP_CI_LANE")
    if ci_bootstrap_transport_pack "$ROOT" "$1" "$2" "$CI_BOOTSTRAP_TRANSPORT_DIR/export"; then
        ci_bootstrap_transport_receipt exported "$_cbte_sibling" \
            "$(cat "$CI_BOOTSTRAP_TRANSPORT_DIR/export/bootstrap-set.sha256")" &&
            : > "$CI_BOOTSTRAP_TRANSPORT_DIR/ready" &&
            echo "[ci-verify] bootstrap set packed for $_cbte_sibling: $(ci_bootstrap_transport_artifact "$TYPELISP_CI_LANE")" &&
            return 0
    fi
    rm -rf "$CI_BOOTSTRAP_TRANSPORT_DIR/export"
    echo "[ci-verify] bootstrap set not exported; $_cbte_sibling bootstraps on its own"
    ci_bootstrap_transport_receipt built - -
}

# Download the sibling's set of this run attempt into OUT if it exists now.
# One lookup, no waiting; any failure means this lane bootstraps itself.
ci_bootstrap_transport_fetch() {
    _cbtf_name=$(ci_bootstrap_transport_artifact "$(ci_bootstrap_transport_sibling "$TYPELISP_CI_LANE")")
    rm -rf "$1" && mkdir -p "$1" || return 1
    _cbtf_id=$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/artifacts?name=$_cbtf_name&per_page=100" \
        --jq "[.artifacts[] | select(.name == \"$_cbtf_name\" and .expired == false)] | if length == 1 then .[0].id else empty end" \
        2> "$1/lookup.stderr") || _cbtf_id=
    case "$_cbtf_id" in
        '' | *[!0-9]*)
            echo "[ci-verify] sibling bootstrap set $_cbtf_name is not available; bootstrapping here"
            return 1
            ;;
    esac
    if ! gh api "repos/$GITHUB_REPOSITORY/actions/artifacts/$_cbtf_id/zip" > "$1/set.zip" 2> "$1/download.stderr"; then
        echo "[ci-verify] sibling bootstrap set $_cbtf_name download failed; bootstrapping here"
        tail -n 5 "$1/download.stderr" >&2
        return 1
    fi
    if command -v unzip > /dev/null 2>&1; then
        unzip -q -o "$1/set.zip" -d "$1" 2> "$1/unzip.stderr"
    else
        "${SYSTEMROOT:-C:/Windows}/System32/tar.exe" -xf "$(cygpath -w "$1/set.zip")" -C "$(cygpath -w "$1")" 2> "$1/unzip.stderr"
    fi || {
        echo "[ci-verify] sibling bootstrap set $_cbtf_name did not extract; bootstrapping here"
        tail -n 5 "$1/unzip.stderr" >&2
        return 1
    }
    echo "[ci-verify] consuming sibling bootstrap set $_cbtf_name (artifact $_cbtf_id)"
}
