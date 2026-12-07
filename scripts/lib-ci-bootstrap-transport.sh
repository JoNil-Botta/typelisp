#!/usr/bin/env sh
# lib-ci-bootstrap-transport.sh - hand a hosted CI lane's converged bootstrap
# to its sibling lane of the same run attempt. Sourced by ci-verify.sh after
# lib-ci-local.sh; the self-test is scripts/verify-ci-compiler-artifacts.sh.
#
# The lane that bootstraps packs a slim stage3 fixpoint set (omitting
# redundant/rebuilt stage2.s, stage3.s, stage2/stage3 objects, stage3 binary
# and the duplicate embedded-stdlib-tlci/stdlib.tlci while sealing their
# SHA-256 digests in sealed-outputs.sha256) as one tar and its content digest,
# and the workflow uploads them as ci-bootstrap-<lane>-r<run>-a<attempt> while
# the lane's other gates run. The set digest is the SHA-256 of the entry's
# SHA256SUMS (which covers sealed-outputs.sha256), so it names the set's file
# contents only, never tar metadata such as mtimes: two bootstraps that build
# the same bytes export the same digest.
#
# A lane checks for its sibling's set first. On a miss, it queries the current
# attempt's job statuses and start timestamps and applies a deadlock-free
# strict total order on delta = my_start - sibling_start (seconds): linux-2
# and windows-1 (which run tlci-mutation concurrently in the pool) wait when
# the sibling is in_progress and delta > -180; linux-1 and windows-2 wait only
# when the sibling is in_progress and delta >= 180. When present, the consumer
# checks the digest, exact SHA256SUMS file-set coverage, sealed-outputs.sha256
# and HEAD/HEAD^{tree} stamps, then reproduces stage3.s, its object and stage3
# on its own runner and verifies them against the sealed producer digests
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

# ci_bootstrap_transport_sealed_valid SEALED_FILE CONVERGED_NAME
#   Verify SEALED_FILE holds the exact four canonical "<64-hex>  <path>" rows
#   expected for CONVERGED_NAME (stage3 or stage3.exe) in sorted order.
ci_bootstrap_transport_sealed_valid() {
    _cbtsv_file=$1
    _cbtsv_conv=$2
    [ -f "$_cbtsv_file" ] && [ ! -L "$_cbtsv_file" ] || return 1
    case "$_cbtsv_conv" in
        stage3) _cbtsv_obj="bootstrap-fixpoint/stage3-object/compiler.o" ;;
        stage3.exe) _cbtsv_obj="bootstrap-fixpoint/stage3.obj" ;;
        *) return 1 ;;
    esac
    LC_ALL=C awk -v conv="bootstrap-fixpoint/$_cbtsv_conv" -v obj="$_cbtsv_obj" '
        BEGIN {
            exp_path[1] = conv
            exp_path[2] = obj
            exp_path[3] = "bootstrap-fixpoint/stage3.s"
            exp_path[4] = "embedded-stdlib-tlci/stdlib.tlci"
        }
        {
            h = substr($0, 1, 64)
            m = substr($0, 65, 2)
            p = substr($0, 67)
            if (NR > 4 || length(h) != 64 || h ~ /[^0-9a-f]/ || m != "  " || p != exp_path[NR]) {
                bad = 1
                exit 1
            }
        }
        END { if (bad || NR != 4) exit 1 }
    ' "$_cbtsv_file"
}

# ci_bootstrap_transport_sealed_digest SEALED_FILE LOGICAL_PATH
ci_bootstrap_transport_sealed_digest() {
    LC_ALL=C awk -v target="$2" '
        substr($0, 65, 2) == "  " && substr($0, 67) == target {
            h = substr($0, 1, 64)
            if (length(h) == 64 && h !~ /[^0-9a-f]/) {
                print h
                found = 1
                exit 0
            }
            exit 1
        }
        END { if (!found) exit 1 }
    ' "$1"
}

# ci_bootstrap_transport_pack ROOT WORKDIR CONVERGED_BIN OUT
#   Write OUT/bootstrap-set.tar (one slim transport set named "set") and
#   OUT/bootstrap-set.sha256, its content digest. Redundant/rebuilt outputs
#   (stage2.s, stage3.s, stage2/stage3 objects, stage3 binary and duplicate
#   embedded-stdlib-tlci/stdlib.tlci) are omitted and bound by SHA-256 in
#   set/sealed-outputs.sha256. A stage4 fallback is never packed.
ci_bootstrap_transport_pack() {
    _cbtp_root=$1 _cbtp_work=$2 _cbtp_bin=$3 _cbtp_out=$4
    _cbtp_conv=$(basename -- "$_cbtp_bin")
    case "$_cbtp_conv" in
        stage3)
            _cbtp_ext=
            _cbtp_s2_obj="stage2-object/compiler.o"
            _cbtp_s3_obj="stage3-object/compiler.o"
            ;;
        stage3.exe)
            _cbtp_ext=.exe
            _cbtp_s2_obj="stage2.obj"
            _cbtp_s3_obj="stage3.obj"
            ;;
        *)
            echo "[ci-bootstrap-transport] a $_cbtp_conv fallback fixpoint is never transported"
            return 1
            ;;
    esac
    for _cbtp_req in \
        "$_cbtp_work/stage1$_cbtp_ext" \
        "$_cbtp_work/stage2$_cbtp_ext" \
        "$_cbtp_work/$_cbtp_conv" \
        "$_cbtp_work/stage2.s" \
        "$_cbtp_work/stage3.s" \
        "$_cbtp_work/$_cbtp_s2_obj" \
        "$_cbtp_work/$_cbtp_s3_obj" \
        "$_cbtp_work/stage3-route" \
        "$_cbtp_work/stage2-embedded-stdlib/stdlib.tlci" \
        "$_cbtp_root/target/embedded-stdlib-tlci/stdlib.tlci" \
        "$_cbtp_root/target/build-stage0/git-hash.txt" \
        "$_cbtp_root/target/build-stage0/tree-hash.txt"; do
        [ -f "$_cbtp_req" ] || {
            echo "[ci-bootstrap-transport] missing required bootstrap artifact: $_cbtp_req" >&2
            return 1
        }
    done
    [ -d "$_cbtp_work/lib" ] && [ -d "$_cbtp_work/stage2-embedded-stdlib" ] || return 1
    cmp -s "$_cbtp_work/stage2.s" "$_cbtp_work/stage3.s" || {
        echo "[ci-bootstrap-transport] refusing to pack unconverged stage2.s/stage3.s" >&2
        return 1
    }
    cmp -s "$_cbtp_work/$_cbtp_s2_obj" "$_cbtp_work/$_cbtp_s3_obj" || {
        echo "[ci-bootstrap-transport] refusing to pack mismatched stage2/stage3 objects" >&2
        return 1
    }
    cmp -s "$_cbtp_root/target/embedded-stdlib-tlci/stdlib.tlci" \
        "$_cbtp_work/stage2-embedded-stdlib/stdlib.tlci" || {
        echo "[ci-bootstrap-transport] refusing to pack mismatched embedded stdlib.tlci" >&2
        return 1
    }
    rm -rf "$_cbtp_out" &&
        mkdir -p "$_cbtp_out/set/bootstrap-fixpoint" "$_cbtp_out/set/build-stage0" \
            "$_cbtp_out/set/embedded-stdlib-tlci" || return 1
    cp -p "$_cbtp_work/stage1$_cbtp_ext" "$_cbtp_work/stage2$_cbtp_ext" \
        "$_cbtp_work/stage3-route" "$_cbtp_out/set/bootstrap-fixpoint/" || return 1
    cp -Rp "$_cbtp_work/stage2-embedded-stdlib" "$_cbtp_out/set/bootstrap-fixpoint/" || return 1
    cp -Rp "$_cbtp_work/lib" "$_cbtp_out/set/bootstrap-fixpoint/lib" || return 1
    cp -p "$_cbtp_root/target/build-stage0/git-hash.txt" \
        "$_cbtp_root/target/build-stage0/tree-hash.txt" \
        "$_cbtp_out/set/build-stage0/" || return 1
    find "$_cbtp_root/target/embedded-stdlib-tlci" -maxdepth 1 -type f ! -name stdlib.tlci \
        -exec cp -p {} "$_cbtp_out/set/embedded-stdlib-tlci/" \; || return 1
    printf '%s\n' "$_cbtp_conv" > "$_cbtp_out/set/converged" || return 1
    sha256sum -- \
        "$_cbtp_work/$_cbtp_conv" \
        "$_cbtp_work/$_cbtp_s3_obj" \
        "$_cbtp_work/stage3.s" \
        "$_cbtp_root/target/embedded-stdlib-tlci/stdlib.tlci" |
        LC_ALL=C awk -v conv="bootstrap-fixpoint/$_cbtp_conv" -v obj="bootstrap-fixpoint/$_cbtp_s3_obj" '
            BEGIN {
                key[1] = conv
                key[2] = obj
                key[3] = "bootstrap-fixpoint/stage3.s"
                key[4] = "embedded-stdlib-tlci/stdlib.tlci"
            }
            {
                h = substr($0, 1, 64)
                if (NR > 4 || length(h) != 64 || h ~ /[^0-9a-f]/) { bad = 1; exit 1 }
                printf "%s  %s\n", h, key[NR]
            }
            END { if (bad || NR != 4) exit 1 }
        ' > "$_cbtp_out/set/sealed-outputs.sha256" || return 1
    ci_bootstrap_transport_sealed_valid "$_cbtp_out/set/sealed-outputs.sha256" "$_cbtp_conv" || return 1
    (cd "$_cbtp_out/set" &&
        find bootstrap-fixpoint build-stage0 embedded-stdlib-tlci converged sealed-outputs.sha256 \
            -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum > SHA256SUMS) || return 1
    printf 'set\n' > "$_cbtp_out/set/compiler.ok" || return 1
    ci_bootstrap_transport_set_digest "$_cbtp_out/set" > "$_cbtp_out/bootstrap-set.sha256" || return 1
    tar -cf "$_cbtp_out/bootstrap-set.tar" -C "$_cbtp_out" set || return 1
    rm -rf "$_cbtp_out/set"
}

# ci_bootstrap_transport_unpack ROOT IN OUT
#   Unpack IN/bootstrap-set.tar as OUT/set and check that the entry holds only
#   regular files and directories, its SHA256SUMS holds for exactly its files,
#   its content digest matches IN/bootstrap-set.sha256, its stage3 fixpoint and
#   sealed-outputs.sha256 are well-formed (and match the carried stdlib.tlci),
#   no omitted rebuild file rode along, and its stamps match ROOT's HEAD and
#   HEAD^{tree}. Print the set digest.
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
    if [ -n "$(cd "$3" && find . ! -type d ! -type f -print)" ]; then
        echo "[ci-bootstrap-transport] the bootstrap set holds a symlink or special file" >&2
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
    _cbtu_conv=$(cat "$3/set/converged")
    case "$_cbtu_conv" in
        stage3) _cbtu_ext= ;;
        stage3.exe) _cbtu_ext=.exe ;;
        *)
            echo "[ci-bootstrap-transport] the bootstrap set is not a stage3 fixpoint" >&2
            return 1
            ;;
    esac
    if ! ci_bootstrap_transport_sealed_valid "$3/set/sealed-outputs.sha256" "$_cbtu_conv"; then
        echo "[ci-bootstrap-transport] the bootstrap set has missing or malformed sealed output digests" >&2
        return 1
    fi
    for _cbtu_omitted in \
        bootstrap-fixpoint/stage2.s bootstrap-fixpoint/stage3.s \
        bootstrap-fixpoint/stage3 bootstrap-fixpoint/stage3.exe \
        bootstrap-fixpoint/stage2-object bootstrap-fixpoint/stage3-object \
        bootstrap-fixpoint/stage2.obj bootstrap-fixpoint/stage3.obj \
        embedded-stdlib-tlci/stdlib.tlci; do
        if [ -e "$3/set/$_cbtu_omitted" ]; then
            echo "[ci-bootstrap-transport] the slim bootstrap set unexpectedly contains $_cbtu_omitted" >&2
            return 1
        fi
    done
    for _cbtu_carried in \
        "bootstrap-fixpoint/stage1$_cbtu_ext" \
        "bootstrap-fixpoint/stage2$_cbtu_ext" \
        "bootstrap-fixpoint/stage3-route" \
        "bootstrap-fixpoint/stage2-embedded-stdlib/stdlib.tlci"; do
        if [ ! -f "$3/set/$_cbtu_carried" ]; then
            echo "[ci-bootstrap-transport] the bootstrap set is missing $_cbtu_carried" >&2
            return 1
        fi
    done
    if [ ! -d "$3/set/bootstrap-fixpoint/lib" ]; then
        echo "[ci-bootstrap-transport] the bootstrap set is missing bootstrap-fixpoint/lib" >&2
        return 1
    fi
    _cbtu_sealed_tlci=$(ci_bootstrap_transport_sealed_digest \
        "$3/set/sealed-outputs.sha256" "embedded-stdlib-tlci/stdlib.tlci") || return 1
    if [ "$(ci_bootstrap_transport_sha256 "$3/set/bootstrap-fixpoint/stage2-embedded-stdlib/stdlib.tlci")" != "$_cbtu_sealed_tlci" ]; then
        echo "[ci-bootstrap-transport] carried stage2 stdlib.tlci differs from sealed digest" >&2
        return 1
    fi
    if ! ci_local_cache_matches_provenance "$3/set" "$1"; then
        echo "[ci-bootstrap-transport] the bootstrap set was built from another HEAD or tree" >&2
        return 1
    fi
    printf '%s\n' "$_cbtu_sha"
}

# ci_bootstrap_transport_restore ENTRY ROOT WORKDIR STAGE1_PATH_FILE STAGE2_PATH_FILE
#   Restore an unpacked slim transport set into WORKDIR and target/ so
#   check-bootstrap-fixpoint.sh phase "transported" can rebuild and verify the
#   omitted stage3 outputs against sealed-outputs.sha256.
ci_bootstrap_transport_restore() {
    ci_local_cache_valid "$1" || return 1
    _cbtr_conv=$(cat "$1/converged")
    ci_bootstrap_transport_sealed_valid "$1/sealed-outputs.sha256" "$_cbtr_conv" || return 1
    rm -rf "$3"
    mkdir -p "$3" "$2/target/build-stage0" "$2/target/embedded-stdlib-tlci" || return 1
    cp -Rp "$1/bootstrap-fixpoint/." "$3/" || return 1
    cp -p "$1/build-stage0/"* "$2/target/build-stage0/" || return 1
    find "$1/embedded-stdlib-tlci" -maxdepth 1 -type f \
        -exec cp -p {} "$2/target/embedded-stdlib-tlci/" \; || return 1
    cp -p "$1/sealed-outputs.sha256" "$3/transported-sealed-outputs.sha256" || return 1
    _cbtr_suffix=
    [ ! -f "$3/stage1.exe" ] || _cbtr_suffix=.exe
    printf '%s\n' "$3/stage1$_cbtr_suffix" > "$4"
    printf '%s\n' "$3/$_cbtr_conv" > "$5"
    echo "[ci-bootstrap-transport] restored slim bootstrap set (built at commit $(cat "$1/build-stage0/git-hash.txt"))"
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

# Deadlock-free wait decision on delta = my_start - sibling_start (seconds):
#   linux-2 / windows-1 (run 12.5m tlci-mutation concurrently): wait if in_progress and delta > -180
#   linux-1 / windows-2:                                        wait if in_progress and delta >= 180
# Because delta(B) = -delta(A), delta(B) > -180 iff delta(A) < 180, partitioning
# every (my_start, sibling_start) pair so exactly one lane builds and one waits.
ci_bootstrap_transport_should_wait() {
    _cbtsw_lane=$1
    _cbtsw_status=$2
    _cbtsw_delta=$3
    [ "$_cbtsw_status" = in_progress ] || return 1
    case "$_cbtsw_delta" in
        '' | - | *[!0-9-]*) return 1 ;;
        -*)
            case "${_cbtsw_delta#-}" in
                '' | *[!0-9]*) return 1 ;;
            esac
            ;;
        *-*) return 1 ;;
    esac
    case "$_cbtsw_lane" in
        linux-2 | windows-1) [ "$_cbtsw_delta" -gt -180 ] ;;
        linux-1 | windows-2) [ "$_cbtsw_delta" -ge 180 ] ;;
        *) return 1 ;;
    esac
}

ci_bootstrap_transport_max_wait_seconds() {
    case "$1" in
        linux-*) echo 480 ;;
        windows-*) echo 600 ;;
        *) echo 0 ;;
    esac
}

# Query this run attempt's jobs and print "<sibling_status>\t<delta_seconds|->".
ci_bootstrap_transport_sibling_state() {
    _cbtss_lane=$1
    _cbtss_dir=$2
    _cbtss_sibling=$(ci_bootstrap_transport_sibling "$_cbtss_lane")
    [ -n "$_cbtss_sibling" ] || return 1
    _cbtss_my_job="CI lane $_cbtss_lane"
    _cbtss_sib_job="CI lane $_cbtss_sibling"
    gh api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/attempts/$GITHUB_RUN_ATTEMPT/jobs?per_page=100" \
        > "$_cbtss_dir/jobs.json" 2> "$_cbtss_dir/jobs.stderr" || return 1
    _cbtss_row=$(jq -r --arg my "$_cbtss_my_job" --arg sib "$_cbtss_sib_job" '
        def iso_sec:
            if type == "string" and length > 0 then
                (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601)
            else null end;
        ([.jobs[]? | select(.name == $sib)] | if length >= 1 then .[-1] else null end) as $s |
        ([.jobs[]? | select(.name == $my)] | if length >= 1 then .[-1] else null end) as $m |
        if $s == null then empty
        else
            ($m.started_at | iso_sec) as $mt |
            ($s.started_at | iso_sec) as $st |
            (($s.status // "") + "\t" + (if $mt != null and $st != null then (($mt - $st) | tostring) else "-" end))
        end' "$_cbtss_dir/jobs.json" 2>> "$_cbtss_dir/jobs.stderr" | tr -d '\r') || return 1
    [ -n "$_cbtss_row" ] || return 1
    printf '%s\n' "$_cbtss_row"
}

# Single artifact lookup + download + extract into OUT.
# Returns 0 on success, 1 when the artifact is not yet present, 2 on download/extract error.
ci_bootstrap_transport_fetch_once() {
    _cbtfo_name=$(ci_bootstrap_transport_artifact "$(ci_bootstrap_transport_sibling "$TYPELISP_CI_LANE")")
    rm -rf "$1" && mkdir -p "$1" || return 2
    _cbtfo_id=$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/artifacts?name=$_cbtfo_name&per_page=100" \
        --jq "[.artifacts[] | select(.name == \"$_cbtfo_name\" and .expired == false)] | if length == 1 then .[0].id else empty end" \
        2> "$1/lookup.stderr" | tr -d '\r') || _cbtfo_id=
    case "$_cbtfo_id" in
        '' | *[!0-9]*) return 1 ;;
    esac
    if ! ci_bootstrap_transport_download "$_cbtfo_id" "$1" "$_cbtfo_name"; then
        echo "[ci-verify] sibling bootstrap set $_cbtfo_name not consumed; bootstrapping here"
        return 2
    fi
    echo "[ci-verify] consuming sibling bootstrap set $_cbtfo_name (artifact $_cbtfo_id)"
}

# ci_bootstrap_transport_download ARTIFACT_ID OUT NAME
#   Download one run artifact's zip and extract it into OUT; fails on a
#   download or extract error, with its stderr tail.
ci_bootstrap_transport_download() {
    if ! gh api "repos/$GITHUB_REPOSITORY/actions/artifacts/$1/zip" > "$2/set.zip" 2> "$2/download.stderr"; then
        echo "[ci-bootstrap-transport] bootstrap set $3 download failed" >&2
        tail -n 5 "$2/download.stderr" >&2
        return 1
    fi
    if command -v unzip > /dev/null 2>&1; then
        unzip -q -o "$2/set.zip" -d "$2" 2> "$2/unzip.stderr"
    else
        "${SYSTEMROOT:-C:/Windows}/System32/tar.exe" -xf "$(cygpath -w "$2/set.zip")" -C "$(cygpath -w "$2")" 2> "$2/unzip.stderr"
    fi || {
        echo "[ci-bootstrap-transport] bootstrap set $3 did not extract" >&2
        tail -n 5 "$2/unzip.stderr" >&2
        return 1
    }
}

# Download the sibling's set of this run attempt into OUT. On an initial miss,
# query the sibling job's status and started_at and poll (15s artifact poll,
# 60s sibling status recheck, 480s Linux / 600s Windows cap) only when the
# deadlock-free total order assigns this lane to wait. Any failure or sibling
# completion without an artifact falls back immediately to a local bootstrap.
ci_bootstrap_transport_fetch() {
    _cbtf_out=$1
    _cbtf_sibling=$(ci_bootstrap_transport_sibling "$TYPELISP_CI_LANE")
    _cbtf_name=$(ci_bootstrap_transport_artifact "$_cbtf_sibling")
    _cbtf_rc=0
    ci_bootstrap_transport_fetch_once "$_cbtf_out" || _cbtf_rc=$?
    if [ "$_cbtf_rc" -eq 0 ]; then
        return 0
    fi
    if [ "$_cbtf_rc" -eq 2 ]; then
        return 1
    fi
    _cbtf_state=$(ci_bootstrap_transport_sibling_state "$TYPELISP_CI_LANE" "$_cbtf_out") || {
        echo "[ci-verify] sibling bootstrap set $_cbtf_name is not available; bootstrapping here"
        return 1
    }
    _cbtf_tab=$(printf '\t')
    _cbtf_status=${_cbtf_state%%"$_cbtf_tab"*}
    _cbtf_delta=${_cbtf_state#*"$_cbtf_tab"}
    if ! ci_bootstrap_transport_should_wait "$TYPELISP_CI_LANE" "$_cbtf_status" "$_cbtf_delta"; then
        if [ "$_cbtf_status" = completed ] && ci_bootstrap_transport_fetch_once "$_cbtf_out"; then
            return 0
        fi
        echo "[ci-verify] sibling $_cbtf_sibling is $_cbtf_status (delta=${_cbtf_delta}s) and $_cbtf_name is not available; bootstrapping here"
        return 1
    fi
    _cbtf_poll=${CI_BOOTSTRAP_TRANSPORT_POLL_SECONDS:-15}
    _cbtf_recheck=${CI_BOOTSTRAP_TRANSPORT_STATUS_RECHECK_SECONDS:-60}
    _cbtf_cap=${CI_BOOTSTRAP_TRANSPORT_MAX_WAIT_SECONDS:-$(ci_bootstrap_transport_max_wait_seconds "$TYPELISP_CI_LANE")}
    echo "[ci-verify] sibling $_cbtf_sibling is in_progress (delta=${_cbtf_delta}s); polling for $_cbtf_name every ${_cbtf_poll}s (cap ${_cbtf_cap}s)"
    _cbtf_waited=0
    _cbtf_since_recheck=0
    while [ "$_cbtf_waited" -lt "$_cbtf_cap" ]; do
        _cbtf_step=$_cbtf_poll
        if [ $((_cbtf_waited + _cbtf_step)) -gt "$_cbtf_cap" ]; then
            _cbtf_step=$((_cbtf_cap - _cbtf_waited))
        fi
        sleep "$_cbtf_step"
        _cbtf_waited=$((_cbtf_waited + _cbtf_step))
        _cbtf_since_recheck=$((_cbtf_since_recheck + _cbtf_step))
        _cbtf_rc=0
        ci_bootstrap_transport_fetch_once "$_cbtf_out" || _cbtf_rc=$?
        if [ "$_cbtf_rc" -eq 0 ]; then
            echo "[ci-verify] sibling bootstrap set $_cbtf_name arrived after ${_cbtf_waited}s"
            return 0
        fi
        if [ "$_cbtf_rc" -eq 2 ]; then
            return 1
        fi
        if [ "$_cbtf_since_recheck" -ge "$_cbtf_recheck" ] && [ "$_cbtf_waited" -lt "$_cbtf_cap" ]; then
            _cbtf_since_recheck=0
            if _cbtf_state=$(ci_bootstrap_transport_sibling_state "$TYPELISP_CI_LANE" "$_cbtf_out"); then
                _cbtf_status=${_cbtf_state%%"$_cbtf_tab"*}
                if [ "$_cbtf_status" != in_progress ]; then
                    if ci_bootstrap_transport_fetch_once "$_cbtf_out"; then
                        echo "[ci-verify] sibling bootstrap set $_cbtf_name arrived as $_cbtf_sibling became $_cbtf_status after ${_cbtf_waited}s"
                        return 0
                    fi
                    echo "[ci-verify] sibling $_cbtf_sibling is now $_cbtf_status without $_cbtf_name after ${_cbtf_waited}s; bootstrapping here"
                    return 1
                fi
            fi
        fi
    done
    echo "[ci-verify] sibling bootstrap set $_cbtf_name did not appear within ${_cbtf_cap}s; bootstrapping here"
    return 1
}
