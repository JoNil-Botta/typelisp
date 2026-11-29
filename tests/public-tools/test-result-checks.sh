#!/usr/bin/env sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
. "$ROOT/tests/public-tools/lib-result-checks.sh"
mkdir -p "$ROOT/target/exp"
case_dir=$(mktemp -d "$ROOT/target/exp/corpus-result-checks.XXXXXX")
trap 'rm -rf "$case_dir"' EXIT HUP INT TERM

case_tmp='/tmp/a bc'
case_uri='file:///tmp/a%20bc'
check() {
    check_corpus_result "$case_dir/spec" "$case_dir/out" "$case_dir/err" "$1" \
        "$case_dir/messages" "$case_tmp" "$case_uri" "$2" > "$case_dir/got"
    if ! cmp -s "$case_dir/want" "$case_dir/got"; then
        echo "corpus result self-test failed: $3" >&2
        diff -u "$case_dir/want" "$case_dir/got" >&2 || true
        exit 1
    fi
}

# Repeated keys, metacharacters, decoded newlines and both path substitutions.
cat > "$case_dir/spec" <<'SPEC'
{
  "exit": 7,
  "stdout_contains": ["alpha\nbeta", "a.*b", ""],
  "stdout_not_contains": ["alpha beta", "missing"],
  "stderr_contains": ["diagnostic"],
  "stderr_not_contains": ["absent"],
  "stdout_exact": "alpha\nbeta a.*b\n",
  "stderr_exact": "diagnostic\n",
  "message_count": 2,
  "message_checks": [
    {"jsonpath_id": 1, "raw_contains": "alpha\nbeta", "raw_contains": "${{TMP}}", "json_contains": "${{TMP_URI}}", "raw_not_contains": "missing", "raw_not_contains": "absent"},
    {"jsonpath_id": 2, "jsonpath_result": null}
  ]
}
SPEC
printf 'alpha\nbeta a.*b\n' > "$case_dir/out"
printf 'diagnostic\n' > "$case_dir/err"
printf '%s\n' '{"id":1,"result":"alpha beta /tmp/a bc file:///tmp/a%20bc"}' '{"id":2,"result":null}' > "$case_dir/messages"
: > "$case_dir/want"
check 7 linux 'all checks pass'

# Every independent failure must survive, in the original diagnostic order.
cat > "$case_dir/spec" <<'SPEC'
{
  "exit": 7,
  "stdout_contains": ["absent\nmissing"],
  "stdout_not_contains": ["alpha"],
  "stderr_contains": ["missing"],
  "stderr_not_contains": ["diagnostic"],
  "stdout_exact": "expected\n",
  "stderr_exact": "expected\n",
  "message_count": 3,
  "message_checks": [
    {"jsonpath_id": 9},
    {"jsonpath_id": 1, "jsonpath_result": null},
    {"jsonpath_id": 1, "raw_contains": "alpha", "raw_contains": "missing"},
    {"jsonpath_id": 1, "json_contains": "missing"},
    {"jsonpath_id": 1, "raw_not_contains": "missing", "raw_not_contains": "alpha"},
    {"jsonpath_id": 1, "raw_contains": "${{TMP}}/missing"},
    {"jsonpath_id": 1, "json_contains": "${{TMP_URI}}/missing"}
  ]
}
SPEC
cat > "$case_dir/want" <<'EXPECTED'
expected exit 7, got 0
stdout missing: absent
stdout missing: missing
stdout unexpectedly contains: alpha
stderr missing: missing
stderr unexpectedly contains: diagnostic
stdout mismatch
expected:
  expected
got:
  alpha
  beta a.*b
stderr mismatch
expected:
  expected
got:
  diagnostic
expected 3 messages, got 2
no message matched:     {"jsonpath_id": 9},
no message matched:     {"jsonpath_id": 1, "jsonpath_result": null},
no message matched:     {"jsonpath_id": 1, "raw_contains": "alpha", "raw_contains": "missing"},
no message matched:     {"jsonpath_id": 1, "json_contains": "missing"},
no message matched:     {"jsonpath_id": 1, "raw_not_contains": "missing", "raw_not_contains": "alpha"},
no message matched:     {"jsonpath_id": 1, "raw_contains": "${{TMP}}/missing"},
no message matched:     {"jsonpath_id": 1, "json_contains": "${{TMP_URI}}/missing"}
EXPECTED
check 0 linux 'all check kinds fail'

# Exact comparison retains bytes, empty files, and the final newline. Only the
# Windows exact comparison strips CR; pattern and message checks do not.
printf '{"stdout_exact": "00"}\n' > "$case_dir/spec"
printf '0' > "$case_dir/out"
printf 'stdout mismatch\nexpected:\n  00got:\n  0' > "$case_dir/want"
check 0 linux 'numeric-looking strings compare bytewise'
printf '{"stdout_exact": "a\\nb\\n"}\n' > "$case_dir/spec"
printf 'a\r\nb\r\n' > "$case_dir/out"
: > "$case_dir/want"
check 0 windows 'Windows CR normalization'
printf 'stdout mismatch\nexpected:\n  a\n  b\ngot:\n  a\r\n  b\r\n' > "$case_dir/want"
check 0 linux 'Linux retains CR'
printf '{"stdout_exact": "a\\n"}\n' > "$case_dir/spec"
printf a > "$case_dir/out"
printf 'stdout mismatch\nexpected:\n  a\ngot:\n  a' > "$case_dir/want"
check 0 linux 'final newline mismatch'
printf '{"stdout_exact": ""}\n' > "$case_dir/spec"
: > "$case_dir/out"
: > "$case_dir/want"
check 0 linux 'empty exact stream'

# wc -l counts terminators; an unterminated final message still participates.
cat > "$case_dir/spec" <<'SPEC'
{
  "message_count": 0,
  "message_checks": [
    {"jsonpath_id": 2, "jsonpath_result": null}
  ]
}
SPEC
printf '%s' '{"id":2,"result":null}' > "$case_dir/messages"
check 0 linux 'unterminated message'
: > "$case_dir/messages"
printf '%s\n' 'no message matched:     {"jsonpath_id": 2, "jsonpath_result": null}' > "$case_dir/want"
check 0 linux 'empty message stream'
# A check cannot combine needles from different messages, and JSON escapes
# retain the same byte decoding in exact streams and message needles.
cat > "$case_dir/spec" <<'SPEC'
{
  "stdout_exact": "quote\" slash\\ tab\t",
  "message_checks": [
    {"raw_contains": "alpha", "raw_contains": "beta"}
  ]
}
SPEC
printf 'quote" slash\\ tab\t' > "$case_dir/out"
printf '%s\n' '{"id":1,"result":"alpha"}' '{"id":2,"result":"beta"}' > "$case_dir/messages"
printf '%s\n' 'no message matched:     {"raw_contains": "alpha", "raw_contains": "beta"}' > "$case_dir/want"
check 0 linux 'escapes and same-message conjunction'
# Fixture paths are literal data: an ampersand is not the matched placeholder
# and a backslash is not an escape. Messages carry them as JSON strings.
case_tmp='/tmp/a b&c\d'
case_uri='file:///tmp/a%20b&c\d'
cat > "$case_dir/spec" <<'SPEC'
{
  "message_checks": [
    {"jsonpath_id": 1, "raw_contains": "${{TMP}}", "raw_contains": "${{TMP}}", "json_contains": "${{TMP_URI}}/main.tl"},
    {"jsonpath_id": 1, "raw_contains": "${{TMP}}/missing"},
    {"jsonpath_id": 1, "json_contains": "${{TMP_URI}}${{TMP_URI}}"},
    {"jsonpath_id": 1, "raw_not_contains": "${{TMP}}"}
  ]
}
SPEC
printf '%s\n' '{"id":1,"result":"/tmp/a b&c\\d file:///tmp/a%20b&c\\d/main.tl"}' > "$case_dir/messages"
cat > "$case_dir/want" <<'EXPECTED'
no message matched:     {"jsonpath_id": 1, "raw_contains": "${{TMP}}/missing"},
no message matched:     {"jsonpath_id": 1, "json_contains": "${{TMP_URI}}${{TMP_URI}}"},
no message matched:     {"jsonpath_id": 1, "raw_not_contains": "${{TMP}}"}
EXPECTED
check 0 linux 'literal ampersand and backslash paths'

# Request frames expand placeholders once, as JSON string text, and count
# Content-Length in bytes for a UTF-8 path.
frame_tmp='/tmp/å b&c\d'
frame_uri='file:///tmp/%C3%A5%20b&c\d'
cat > "$case_dir/in.json" <<'INPUT'
[
  {"id":1,"uri":"${{TMP_URI}}/main.tl","path":"${{TMP}}","raw":"${{TMPX}}"},
  {"id":2,"result":null}
]
INPUT
: > "$case_dir/want"
for body in \
    '{"id":1,"uri":"file:///tmp/%C3%A5%20b&c\\d/main.tl","path":"/tmp/å b&c\\d","raw":"${{TMPX}}"}' \
    '{"id":2,"result":null}'; do
    printf '%s' "$body" > "$case_dir/body"
    printf 'Content-Length: %s\r\n\r\n%s' "$(LC_ALL=C wc -c < "$case_dir/body" | tr -d ' ')" "$body" >> "$case_dir/want"
done
write_json_frames "$case_dir/in.json" "$case_dir/got" "$frame_tmp" "$frame_uri"
if ! cmp -s "$case_dir/want" "$case_dir/got"; then
    echo 'corpus result self-test failed: literal UTF-8 request frames' >&2
    diff -u "$case_dir/want" "$case_dir/got" >&2 || true
    exit 1
fi

# Differential normalization maps both the JSON string and the raw forms back.
printf '%s\r\n%s\n' \
    '{"uri":"file:///tmp/%C3%A5%20b&c\\d/x.tl","path":"/tmp/å b&c\\d"}' \
    'error: /tmp/å b&c\d/x.tl' > "$case_dir/stream"
printf '%s\n%s\n' \
    '{"uri":"${{TMP_URI}}/x.tl","path":"${{TMP}}"}' \
    'error: ${{TMP}}/x.tl' > "$case_dir/want"
normalize_lsp_differential_stream "$case_dir/stream" "$case_dir/got" "$frame_tmp" "$frame_uri"
if ! cmp -s "$case_dir/want" "$case_dir/got"; then
    echo 'corpus result self-test failed: literal path normalization' >&2
    diff -u "$case_dir/want" "$case_dir/got" >&2 || true
    exit 1
fi

# Fixture URIs percent-encode exactly as the server's lsp-path-to-file-uri.
for pair in \
    '/tmp/å b&c\d|file:///tmp/%c3%a5%20b%26c%5cd' \
    'C:/Users/a b/x-y_z.~|file:///C:/Users/a%20b/x-y_z.~' \
    "/tmp/q'%#?|file:///tmp/q%27%25%23%3f"; do
    got=$(file_uri_for_path "${pair%%|*}")
    if [ "$got" != "${pair#*|}" ]; then
        echo "corpus result self-test failed: file URI for ${pair%%|*}: $got" >&2
        exit 1
    fi
done

corpus_require_literal_path "/tmp/å b&c'%#?"
for pair in "$(printf '/tmp/a\tb')|control character" '/tmp/a\b|backslash'; do
    if corpus_require_literal_path "${pair%%|*}" 2> "$case_dir/got"; then
        echo "unsupported fixture path accepted: ${pair#*|}" >&2
        exit 1
    fi
    if ! grep -q "unsupported LSP fixture path (${pair#*|}" "$case_dir/got"; then
        echo "unsupported fixture path lacks its diagnostic: ${pair#*|}" >&2
        exit 1
    fi
done

# A `]`, escaped quote or backslash, or comma inside a pattern is part of it,
# and the array may continue over several lines (#8106).
cat > "$case_dir/spec" <<'SPEC'
{
  "stdout_contains": ["left]right", "say \"hi\", ok",
    "back\\slash", "[bracketed]"],
  "stdout_not_contains": ["ab]sent", "gone\"]"]
}
SPEC
printf 'left]right say "hi", ok back\\slash [bracketed]\n' > "$case_dir/out"
: > "$case_dir/messages"
: > "$case_dir/want"
check 0 linux 'patterns containing brackets, escapes and commas'
: > "$case_dir/out"
cat > "$case_dir/want" <<'EXPECTED'
stdout missing: left]right
stdout missing: say "hi", ok
stdout missing: back\slash
stdout missing: [bracketed]
EXPECTED
check 0 linux 'every bracketed pattern is still required'
printf 'ab]sent gone"]\n' > "$case_dir/out"
cat > "$case_dir/want" <<'EXPECTED'
stdout missing: left]right
stdout missing: say "hi", ok
stdout missing: back\slash
stdout missing: [bracketed]
stdout unexpectedly contains: ab]sent
stdout unexpectedly contains: gone"]
EXPECTED
check 0 linux 'every bracketed pattern is still excluded'
printf '{"stdout_contains": ["missing]needle"]}\n' > "$case_dir/spec"
: > "$case_dir/out"
printf '%s\n' 'stdout missing: missing]needle' > "$case_dir/want"
check 0 linux 'a bracket inside the only pattern'

# A numeric ID selects exactly that ID: 1 does not match 10 or 11, and 10
# does not match 1 (#8106).
cat > "$case_dir/spec" <<'SPEC'
{
  "message_checks": [
    {"jsonpath_id": 1, "raw_contains": "wrong-id"},
    {"jsonpath_id": 10, "raw_contains": "one"},
    {"jsonpath_id": 1, "raw_contains": "one"},
    {"jsonpath_id": 11, "raw_contains": "eleven"}
  ]
}
SPEC
printf '%s\n' '{"id":10,"result":"wrong-id"}' '{"id":1,"result":"one"}' '{"id":11,"result":"eleven"}' > "$case_dir/messages"
cat > "$case_dir/want" <<'EXPECTED'
no message matched:     {"jsonpath_id": 1, "raw_contains": "wrong-id"},
no message matched:     {"jsonpath_id": 10, "raw_contains": "one"},
EXPECTED
check 0 linux 'numeric IDs match whole numbers'

# Run the same assertions on a framed stream, then check that the next case
# starts with an empty spec and message stream.
write_json_frames "$case_dir/messages" "$case_dir/framed" "$frame_tmp" "$frame_uri"
printf '{}\n' > "$case_dir/empty-spec"
: > "$case_dir/empty-stream"
printf '%s\t%s\t%s\t0\t%s\t%s\t%s\n' \
    "$case_dir/spec" "$case_dir/framed" "$case_dir/err" "$frame_tmp" "$frame_uri" "$case_dir/first-errors" \
    "$case_dir/empty-spec" "$case_dir/empty-stream" "$case_dir/err" "$frame_tmp" "$frame_uri" "$case_dir/second-errors" \
    > "$case_dir/checks.tsv"
check_lsp_corpus_results "$case_dir/checks.tsv" linux
if ! cmp -s "$case_dir/want" "$case_dir/first-errors" || [ -s "$case_dir/second-errors" ]; then
    echo 'corpus result self-test failed: batched message attribution' >&2
    exit 1
fi

if check_corpus_result "$case_dir/missing" "$case_dir/out" "$case_dir/err" 0 '' '' '' linux > "$case_dir/got" 2>&1; then
    echo 'missing spec unexpectedly accepted' >&2
    exit 1
fi
printf '%s\n' 'public-tool corpus result self-tests passed'
