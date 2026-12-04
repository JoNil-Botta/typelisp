#!/usr/bin/env sh
set -eu

mkdir -p "$FIXTURE_TMP/root/support"

cat > "$FIXTURE_TMP/root/typelisp.pkg" <<'EOF'
(package (name "rename-test") (version "0.1.0") (kind "bin") (entry "main.tl"))
EOF

cat > "$FIXTURE_TMP/root/main.tl" <<'EOF'
(import support.shared)
(define (number) : i64 (shared.bonus))
(define (main) : i64 (number))
EOF

cat > "$FIXTURE_TMP/root/support/shared.tl" <<'EOF'
(module support.shared)
(define (bonus) : i64 2)
EOF

cat > "$FIXTURE_TMP/root/closed.tl" <<'EOF'
(import support.shared)
(define (closed) : i64 (shared.bonus))
EOF
