#!/bin/sh
# Freshness of the committed stdlib proof ledger on main: the `ledger-freshness`
# job of .github/workflows/self-compile-reference.yml. PR CI runs the
# stdlib-proof-ledger gate only when a change selects it, so a squash merge can
# land ledger rows that are stale on the combined tree. This runs exactly that
# gate (scripts/verify-stdlib-proof-ledger.sh --verify, which includes
# --verify-coverage) through ci-verify.sh. On failure in GitHub Actions, whose
# checkout is disposable, it regenerates the snapshots in place and lists the
# stale files and rows; elsewhere it leaves the tree alone.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
tool=tools/stdlib-safety-audit
scripts/ci-verify.sh --gates stdlib-proof-ledger && exit 0

echo "ledger-freshness: the committed stdlib proof ledger does not verify at $(git rev-parse --short HEAD)" >&2
stage2=$(cat target/ci-verify-stage2.path 2>/dev/null || :)
if [ "${GITHUB_ACTIONS:-}" = true ] && [ -n "$stage2" ] && [ -x "$stage2" ]; then
    log=target/ledger-freshness-regenerate.log
    if TYPELISP_BIN=$stage2 scripts/verify-stdlib-proof-ledger.sh --regenerate > "$log" 2>&1 &&
        TYPELISP_BIN=$stage2 scripts/verify-stdlib-proof-ledger.sh --regenerate-coverage >> "$log" 2>&1; then
        git add -A -N -- "$tool"
        echo "ledger-freshness: stale files (regenerated on this checkout):" >&2
        git diff --stat=200 -- "$tool" >&2
        echo "ledger-freshness: stale rows (first 120 lines):" >&2
        git diff -U0 -- "$tool" | grep -E '^(\+\+\+|[-+][^-+])' | sed -n '1,120p' >&2
    else
        tail -n 20 "$log" >&2
        echo "ledger-freshness: regeneration also failed; see the gate output above" >&2
    fi
fi
cat >&2 <<'EOF'
ledger-freshness: on current main, regenerate and commit the snapshots:
    scripts/verify-stdlib-proof-ledger.sh --regenerate
    scripts/verify-stdlib-proof-ledger.sh --regenerate-coverage
  (census drift: scripts/verify-stdlib-proof-ledger.sh --refresh-census stdlib/PATH.tl)
EOF
exit 1
