# Stdlib Test Manifest

`scripts/verify-stdlib.sh` runs the fixtures listed in its
`stdlib_test_manifest` table and type-checks the fixtures listed in
`stdlib_check_manifest`. Runnable rows map a fixture path to the expected exit
code, stdout, stderr, and optional stdin. Use `-` for an empty stream,
`literal:<text>` for exact inline text without a trailing newline,
`printf:<escapes>` for printf-style escapes, `host-line:<text>` for one line
using the host executable's newline convention, or a path under this directory
for exact expected output bytes. Check-only rows map a fixture path to `pass` or
`fail`; failure rows also name a diagnostic substring expected on stderr.

Coverage notes:

`stdlib.soa` coverage lives in the shared corpora under the `c147_soa_*`
names. Integration rows run record round trips, field views, empty, single
and odd-tail bulk conversions, a `foreach` over field views, cross-module
generated identity, and an AoS/manual/generated particle comparison at O0-O2.
Safety rows reject non-Copy, cleanup-owning and nested records and live views
across `push!`/`set!`, and trap out-of-range `get`/`set!` and a mismatched
`copy-to-slice!` destination. `tests/spmd/simd.d/c147-soa.cases` checks that a
generated view kernel emits the same AVX2 loop as hand-written Slice views.

`tests/fixtures/fs_rooted.tl` exercises the portable rooted creation API on
both hosts through direct objects and forced assembly. It checks same-name
directory and file creation, owner use after a rename, Unicode and name
limits, mode intent, partial writes, cancellation, and independent close
results and close counts. The safety corpus checks that neither owner can
be copied.

`crypto_secret_inline.tl` shares safe stale-generation witnesses and legitimate
full-capacity wipe controls with `crypto-secret.cases`. Both stdlib host gates
run those native bodies at opt0/1/2; the shape gate also assembles both targets.
Direct, result, moved and nested structured cleanup pass the pointer and stamp
together. Null, non-live and mismatched handles are no-ops; a repeated close of
the same live generation wipes only once. These handles are checked identities,
not unique capabilities, and copying one does not create a generation.

`crypto_aes_core.tl` owns small inline field-arithmetic checks and a checked
ownership/forward-block doctest. `crypto_aes_api.tl` is the installed-module and
native macro identity witness for both consuming constructors and repeated
borrowed block calls. The cross-module `crypto_aes_*_inline.tl` fixtures share
one driver across typed variants: full FIPS schedules and intermediate states,
the public 256-byte S-box oracle, all 689 pinned CAVP forward cases, consuming
key/schedule cleanup, exact boundaries, alias/partial-overlap preflight, 128
fixed-seed metadata mutations, zero-allocation blocks and paired source-work
counts. The six `crypto_aes_*_reject.tl` fixtures pin moved-key, variant, clone,
format, unsafe-access and public-round-selection rejection. Provenance and
the both-target opt1/opt2 fail-closed assembly inventory are documented in
[`tests/fixtures/crypto-aes/`](../../tests/fixtures/crypto-aes/README.md).

`dns_wire.tl` runs inline hermetic DNS codec fixtures: exact A/AAAA query
bytes, EDNS0, all supported response records, unknown type/class skipping,
canonical names, legal compression boundaries and cycles, every byte prefix,
all hard limits, and 512 fixed-seed mutation cases. Its TC prefix/mutation
matrix requires an envelope-only result regardless of incomplete RR bytes.
Skipped IN name-field layouts are checked for legal NS/glue, legacy and DNAME
compression targets, exact RDATA extents and shared name budgets. Both literal
BIND-style and compressed systemd-resolved DNAME targets support synthesized
CNAMEs and chained address owners. SRV, unknown types and unknown classes cannot
supply speculative targets.

`x509_api.tl` is a cross-module DER/PEM/certificate integration witness with
separate pinned fixture files loaded through the stdlib-root include path. It
checks independently generated RSA, RSA-PSS, P-256 and Ed25519 certificates,
exact signed-byte hashes, required extensions and typed IPs, unsupported versus
malformed X.400 names, schema and budget errors, every RSA truncation, fixed-seed
DER/PEM mutations, and Gregorian conversion across years 0001–9999. It exits 42
without output. Fixture provenance and hashes live in `fixtures/x509/README.md`.

The same cross-module driver runs RFC 9525 identity coverage on both hosts;
five named inline tests also expose DNS, wildcard, IP and resource cases to
`typelisp test`. They cover canonical ASCII/A-label case, optional root dots,
length and invalid-byte boundaries, typed U-label refusal, reserved/empty
`xn--` syntax, strict IPv4-first classification, equivalent compressed IPv6,
exact family/byte separation, invalid presented identifiers followed by a
match, unsupported SAN kinds, absent SAN with a matching Common Name, matched
reference/SAN indices, stable non-secret errors, and 64 × 1024 adversarial
mismatches. Wrong IP widths and malformed SAN DER fail before matching.
Profile-enabled tests verify allocation-free successful and adversarial
mismatch searches and immediate, allocation-free rejection of 1 MiB inputs
before IP classification. Safety fixtures reject numeric-IP DNS forgery and
public-field edits at accepted API boundaries, raw-pointer substitution, owned
DNS field extraction across arena reset, whole-reference escape and insertion
of a scoped reference into a longer-lived list.
`*.com` and `*.co.uk` positives explicitly pin the lack of PSL enforcement;
caller wildcard refusal is tested independently. Full Punycode/IDNA symmetry
and the U-label constructor remain with #7269.

`string_utf8_api.tl` runs the shared scalar codec through both the native
fixture manifest and inline tests. It covers every leading byte, every second
byte in each constrained range, every truncation/continuation position, scalar
boundaries, original-input error offsets, first-error ordering, NUL, borrowed
substrings, static/copied/arena input, and retained results. Encoding checks
scalar boundaries, rejected non-scalars and independent byte construction.

The package-lock inline transaction test exercises `io.OpenWriteCreateNew`,
file flushing, atomic sibling replacement, advisory coordination locks,
collision ownership, and pre-replacement fault cleanup on both host targets.

Fixture rows in this directory remain for checks that need a standalone entry
point, exact process I/O, stdin, host fixture setup, negative checker behavior,
or external runtime orchestration. Pure stdlib API coverage that can run through
`typelisp test` lives inline in the owning stdlib module.

- `arena_patterns.tl` covers the standard safe scratch workflows: temporary
  scalar-only work inside `with-arena` and clone-out from a reusable
  first-class scratch arena through `with-escape`. It runs as a normal runnable
  fixture. The `arena_policy_escape_*.tl` fixtures are check-only negative cases
  proving active-arena stdlib results cannot escape their scoped arena.
- `vector_native_slice_escape.tl` verifies the checker rejects returning a
  native slice tied to a shorter-lived vector. The adjacent `grow_live` and
  `alias_reject` fixtures pin Vec growth and shared/exclusive alias rejection.
- `comptime_api.tl` remains a check-only import-shape fixture for expression
  macros whose operand types are written through an explicit
  `stdlib.comptime` module alias; its inline test provides the runnable
  comptime behavior.
- `core_macros_api.tl` remains a check-only import-shape fixture for explicit
  qualified import of the stdlib core macro module as `core`; the runnable core
  macro behavior lives inline in `core_macros.tl` and `io.tl`. The adjacent
  `core_macros_cond_*` check fixtures cover flat-syntax rejection and
  post-expansion `cond` diagnostics.
- `io_stdio_lines.tl` covers stdin line wrappers, blank-line vs EOF state,
  stdout/stderr write-line helpers, and stdout flushing with fixture stdin.
- `io_stdio_bytes.tl` covers fixed-byte stdin wrappers, short reads at EOF, and
  zero-byte reads preserving the sticky EOF state.
- `byte_buf_api.tl` covers the standalone import/build/run path for the owned
  `ByteBuf` core, including construction and capacity clamping, growth and
  reserve, push, set/ref/get, array/string/borrowed-bytes append and copy
  boundaries, borrowed and mutable byte views, binary NUL/high-byte storage,
  snapshot independence, string round trips, and clear/reuse behavior.
- `byte_buf_core_api.tl` covers the narrow append-only builder import path used
  by hot compiler/runtime modules, including reserve, push, array and string
  append, binary NUL/high-byte preservation, and explicit array/string finish
  boundaries.
- `byte_le.tl` owns inline tests for little-endian push/set/read round trips of
  16-, 32-, and 64-bit fields: byte order, zero-extended narrow reads, low-bit
  truncation on narrow writes, sign-bit preservation, and in-place writes that
  leave neighboring bytes alone.
- `byte_reader.tl` owns inline tests for in-order reads of every width, exact
  end detection, sticky truncation (cursor and first failure kept, later reads
  and failures ignored), the work limit and its charging rule, negative counts,
  and caller-defined failures.
- `base64_api.tl` covers strict RFC 4648 standard-alphabet encoding and
  canonical padded decoding: every published RFC vector, independent fixtures,
  every byte value at every position through twelve source bytes, both padding
  counts, all 64 pad-bit values, every invalid alphabet byte at every position,
  truncated/trailing/padded quanta, checked length overflow, destination
  capacity, unchanged-on-failure, and source/destination overlap rejection.
  All 65,536 two-byte inputs also check an independent literal-alphabet oracle.
  Every API checks negative, zero, short, exact, and oversized output limits;
  rejected limits preserve every physical destination byte and its live length.
- `http_head_codec.tl` covers strict byte-oriented HTTP/1.1 request-head
  serialization and incremental response-head parsing: every split boundary,
  exact consumption with one-byte and 32 KiB coalesced body suffixes, bounded
  field/resource limits, Host and sensitivity policy, canonical identical
  Content-Length lists, TE/CL smuggling rejection, transfer-coding order,
  normalized Trailer declarations, HEAD/informational/204/304 semantics, and
  capability-gated CONNECT tunnels.
- `http_trailer.tl` covers bounded incremental response-trailer parsing,
  normalized declaration provenance, shared eligibility/sensitivity and all
  multiplicities, exact suffix consumption, every valid and failing input
  split, stable terminal/EOF outcomes, and independent wire/retained limits.
- `http_trailer_policy.tl` covers fail-closed trailer extension policy,
  exhaustive mixed-case forbidden-name lookup, checked policy limits,
  sensitivity and all multiplicity rules, declared-versus-approved behavior,
  allocation-free typed-field validation, deterministic first errors, and
  preservation of separate trailer field spelling/value/order.
- `local_ipc_api.tl` is the conformance matrix for `stdlib.local_ipc`, driven
  by `stdlib.local_ipc_fake`: endpoint validation boundaries (including pipe
  names Win32 would rewrite and non-canonical Unix paths) and no dispatch for
  an invalid endpoint; connect success with the exact name bytes, retry,
  timeout slices, a failed pause between attempts, cancellation between
  attempts, cancel-over-timeout and expired-deadline precedence, clock
  unavailable, budget exhaustion, host failure, policy rejection, peer failure,
  corrupt peer facts and corrupt handles with exact close counts, and a name
  buffer handed back zeroed or empty; explicit close, close failure, double
  close, use after close and lexical cleanup; every primitive transition
  (partial, would-block, interrupted, EOF, host failure, oversized and zero
  adapter counts, zero-length and invalid ranges); the `transfer-max` bound
  per attempt in both directions and a whole-buffer read across it; pending
  operations (progress winning cancellation, canceled completion, another
  terminal error, oversized completion, a read delivering its bytes at the
  terminal poll, a write completing, and one that never completes); a reply
  that hands back a buffer too small for its count; wait retries, slice
  bounds, precedence, budget and wait failure; whole-buffer transfers that
  keep their count on EOF, timeout, budget, error and cancellation; and
  unbounded adapter host codes re-bounded at connect, peer, data, poll, wait
  and close. Platform leaves must pass the same traces.
- `local_ipc_owner_api.tl` pins the one-owner rule of `stdlib.local_ipc`: a
  second `LocalIpcConnection` built from a copy of the owner words loses to
  whichever value operates first (data, accessors and close all report
  `Closed` without reaching the adapter, and a stale value's cleanup closes
  nothing), an idle copy's cleanup is the one close, and the adapter's close
  runs exactly once in every order. It also pins that a zero-length range
  succeeds without a host or clock call in all three tiers and reports
  `Closed` on a closed connection in all three.
- `local_ipc_forged_connection_reject.tl`,
  `local_ipc_connection_copy_reject.tl` and `local_ipc_raw_helper_reject.tl`
  are check-only rejections: safe code cannot build a connection from a forged
  state pointer, a connection cannot gain a second cleanup owner, and the
  internals that take a raw address require an unsafe context.
- `local_ipc_fake_forged_context.tl` traps (status 134, array bounds
  diagnostic): a fake context no `fake.new` returned is checked, never used as
  an address.
- `local_ipc_linux_api.tl` holds inline `typelisp test` cases for
  `stdlib.local_ipc_linux` (a `check` row here; `verify-inline-tests.sh` runs
  them on both hosts). Everywhere: the native layouts and ABI constants, and
  tables for every raw read/write/poll/SO_PEERCRED/errno classification,
  pathname-policy check and slice clamp, plus forged tokens and unsound
  buffers that never reach a host call. On Linux, hermetic sockets whose
  listener is the test process in a private /tmp directory: connect with real
  peer facts, partial progress both ways, would-block, tail bytes before EOF,
  EPIPE without SIGPIPE, missing/refused/regular-file/directory/symlink/mode/
  owner/group/invalid pathname policies, peer-policy rejection, delayed
  readiness, timeout and cancellation, a write that keeps partial progress at
  its deadline, stale tokens across slot and descriptor reuse, and the real
  saturated backlog (EAGAIN, false POLLOUT|POLLHUP, SO_ERROR 0, ENOTCONN, the
  discarded attempt closed, one bounded pause, a fresh attempt connecting, and
  a bounded number of attempts to a timeout). Scripted syscalls cover
  impossible connect results and descriptors, EINTR retry, a corrupt pause, a
  full descriptor table, malformed stat/ucred/pollfd output, poisoning, and a
  lost descriptor that is never closed. Every case checks each adapter
  descriptor closes exactly once. A warmed adapter readiness loop allocates
  nothing. On Windows the adapter reports `UnsupportedTarget`.
- `local_ipc_windows_api.tl` holds inline `typelisp test` cases for
  `stdlib.local_ipc_windows` (a `check` row here; `verify-inline-tests.sh` runs
  them on both hosts). Everywhere: the Win32 constants and `OVERLAPPED`
  layout, the pipe-name grammar and strict UTF-8 to UTF-16 conversion, remote,
  device, malformed and overlong names rejected with no host call, every
  completion/error/pause classification, forged tokens and unsound buffers.
  Off Windows the slot machinery runs on scripted host calls with fake
  handles: a busy attempt and one `WaitNamedPipeW` pause, peer ids, a pending
  read completing over two slices, count corruption and a completion larger
  than the polling buffer poisoning a slot, the busy name crossing to a pause
  only under ownership of its cell, a failed or corrupt pause, close canceling a pending operation and keeping storage
  that never completes, a lost handle never closed, and construction failures
  releasing each handle once. On Windows the server is a test-only
  `CreateNamedPipeW` instance in this process: real peer ids, every read/write
  split point, transfers across `transfer-max`, tail bytes before EOF, a write
  after peer close, a timeout that cancels and drains with the pipe still
  usable, a busy single instance waited to its deadline, a missing pipe, a
  scripted busy attempt then connect, count corruption on a real completion,
  and stale tokens across slot reuse.
- `net_ip_api.tl` covers network-order constructors, exact borrowed byte
  lengths, family-sensitive equality/order/hash behavior, strict IPv4 and IPv6
  positive and negative text tables with byte offsets, RFC 5952 formatting,
  all 65,536 IPv4 suffixes, generated IPv6 round trips, and parser/formatter
  allocation contracts.
- `net_tls_transcript_api.tl` checks the public transcript across every RFC
  8448 section 3 and 5 handshake boundary, with independently pinned SHA-256
  digests, every two-fragment split, coalesced and byte-at-a-time input. It
  checks the atomic single HRR replacement, snapshot independence, typed
  lifecycle/counter/resource failures and bounded fixed-seed frame mutations.
  Boundary tags validate the local last kind, including HRR exclusion from
  ServerHello key derivation; the construct/project/escape rejection fixtures
  protect the opaque hash constructor, contents and arena lifetime. Both the
  native fixture and inline tests share the complete corpus.
  `net_tls_transcript_parity.tl` is the pure import/ABI witness at opt0/1/2
  on both targets, without host-specific assertion I/O.
- `net_tls_wire_api.tl` checks the TLS 1.3 wire codec against RFC 8448's
  traces: every handshake message decodes to the expected fields and
  re-encodes to the same bytes. It feeds every two-piece split of record
  streams and handshake flights through the readers, checks record boundaries,
  interleaving and key-change alignment, sweeps all 65,536 extension types
  through RFC 9846 table 1 in every message context, and checks each record,
  inner-plaintext, extension, list and message rejection by code, offset and
  alert. Every prefix and a single-byte change at every position of each
  message vector are decoded, and warmed readers allocate nothing.
  `net_tls_wire_encode_reject.tl` checks that an encoder traps rather than
  write a ClientHello whose random is not 32 bytes.
- `net_url_api.tl` resolves every RFC 3986 section 5.4 normal and abnormal
  example. It checks canonical formatting, request targets, and origin,
  redirect-identity and complete keys: default ports are equivalent, while
  schemes, ports and hosts stay separate. A malformed corpus checks each kind
  and byte offset, and component limits are checked at their boundaries. Every
  byte value is inserted into a host, path, query and fragment and checked
  against RFC 3986's byte classes. Each URL in a valid corpus round-trips with
  equal keys; every prefix fails inside itself, and a control byte, space or
  backslash inserted at any position is reported at exactly that position.
- `format_primitive_display.tl` covers zero, one, signed minima, and maxima for
  every fixed-width integer type, including the full `u64` range. Its pinned
  Rust Display tables cover binary32/binary64 signed zero, source-width
  rounding, decimal-only powers, normal/subnormal edges, max finite values,
  infinities, and canonical NaNs; deterministic finite-bit samples additionally
  prove decimal parse round trips.
- `format_debug_bytes.tl` directly exercises the shared byte-Debug core
  for all 256 bytes in both String and char delimiter modes. It pins focused
  quote/control/high-byte goldens, ASCII-only lowercase fixed-width escapes,
  borrowed input and post-render reuse, and the exact single backing-buffer
  allocation budget. `format_debug_length_overflow.tl` pins failure before
  allocation. `format_primitive_debug.tl` covers `?`/`#?`/`x?`/`X?` across
  primitive categories, Rust 1.98 float thresholds and exact precision,
  integer width/casing, option composition, checked references, unsafe raw
  pointers, retained Arguments, exactly-once evaluation, and the public
  `DebugOptions` ABI. Focused rejection fixtures pin nominal Debug independence
  from Display, deferred tuple/Box structural Debug, and the pointer unsafe
  gate.
- `format_integer_radix.tl` pins Rust 1.98 binary, octal, lowercase hex, and
  uppercase hex for every fixed-width signed and unsigned integer at zero, one,
  signed minus one/min/max, unsigned max, and power-of-two boundaries. It also
  covers prefixes, sign, literal/dynamic width, fill/alignment, zero padding,
  ignored precision, shared references, and exactly-once reuse. Adjacent
  `format_radix_*_reject.tl` fixtures pin selector/type diagnostics for every
  noninteger category.
- `format_float_precision.tl` pins Rust 1.98 fixed-decimal f32/f64 Display for
  literal/indexed/named/star counts, signed zero, exact half-even boundaries,
  carry, width/sign/zero composition, normals/subnormals, maximum finite
  values, infinities, NaNs, source-width f32 digits, and bounded precision 400.
  `format_float_precision_length_overflow.tl` pins the checked signed-`i64`
  output-length trap before allocation.
- `format_exponent.tl` pins Rust 1.98 lower/upper exponent output for every
  integer width and source-width f32/f64, including signed zero, integer and
  float boundaries, normals/subnormals, infinities, NaNs, shortest spelling,
  exact half-even precision and carry, large precision, shared borrows,
  exactly-once evaluation, and width/sign/fill/alignment/zero composition.
  `format_exponent_io.tl` covers stdout/stderr and
  `format_exponent_length_overflow.tl` pins checked output-length failure. The
  selector rejection fixtures cover bool, char, String, raw pointers, shared
  references, and nominal values with source-located selector/type diagnostics.
- `io_stdio_pipe_short_read.tl` is typechecked like the other witnesses and is
  also run by `scripts/verify-stdlib.sh` through a native pipe to ensure
  positive short pipe reads do not report EOF before all bytes arrive.
- `stdlib/hashmap.tl` inline tests cover generated String/i64, String/String,
  i64/i64, and aggregate value hashmap modules, while
  `tests/inline/hashmap_macro_aggregate_modules.tl` covers generic struct, enum,
  tuple, and fixed-array keys with nested owned strings, deliberate collisions,
  caller-owned key independence, tombstones, and growth. The combined coverage
  includes key descriptor identities, borrowed string-key wrappers,
  update-only, entry-or-insert, live mutable-entry helpers, tombstone reuse,
  growth/rehash, and deterministic bucket-order iteration. The
  `hashmap_mut_borrow_insert_or_update_live.tl` fixture verifies that a live
  map-level mutable borrow rejects insert-or-update. The
  `hashmap_mut_entry_*_live.tl` fixtures verify that live mutable entries reject
  aliasing entries, value borrows, puts, and resizes. The
  `hashmap_macro_*_live.tl` fixtures verify the generated module wrappers keep
  the same borrowed-value and mutable-entry aliasing policy.
- `stdlib/set.tl` inline tests cover generated `(set String)` and `(set i64)`
  modules, borrowed string-key contains/remove wrappers, duplicate insert,
  collision chains, tombstone reuse, growth/rehash, missing remove,
  deterministic bucket-order iteration, and duplicate macro-request type
  identity.
- `sync_api.tl` keeps the standalone native synchronization runtime coverage:
  blocking send/recv success paths in a single thread, FIFO wraparound, raw
  handle packing, atomic-arena string transfer, resource close, generated
  `mutex_i64.Mutex` guard locking, guarded get/set/add, close rejection while a guard is live,
  and fail-closed double close. Pure invalid-capacity checks now live inline in
  `stdlib/sync.tl`.
- `process_api.tl` is a runnable fixture for command-validation paths that
  intentionally call `output` / `start`. Its test item also covers pure command
  construction, argv/env vector builders, validation helpers, list conversion,
  and result/error predicates, and calls `process.test-env-dense-api` for
  duplicate-name order in the dense environment list. It also checks which
  builders select the inherited or exact environment policy and the exact
  environment's repeated-name, case-collision, row-error and byte-cap
  validation.
- `process_exact_env.tl` inspects real children through `execve` and
  `CreateProcess`: inherited mode keeps a parent sentinel, exact mode (several
  rows, no rows, repeated runs) gives the child only its rows, Linux keeps
  argv, cwd, stdin, inherit-mode status and async start/wait under exact mode,
  and an unknown runtime policy code fails before spawn at every entry point.
  It also checks the Windows block order helpers.
- The process borrowed escape fixture verifies the checker rejects returning a
  borrowed command whose text owner is shorter-lived than the declared command
  lifetime.
- `process_runtime.tl` covers backend process execution for stdout, argv and
  env propagation through list-backed and vector-backed command builders,
  nonzero status, failed spawn, and async start and wait on both targets. The
  Windows native fixture covers overlap, reverse-order waits, and cleanup.
  `process_runtime_stderr.tl`
  separately covers runtime-backed stderr extraction through the public
  one-pass result helper. The Linux-only
  `tests/integration/process_runtime_linux_failures.tl` native gate injects
  deterministic setup, vfork, child wiring, exec-status channel, stdin, wait,
  capture, signal, and close failures; each failure is followed by a successful
  command plus exact descriptor and child-reaping checks.
- `process_argv.tl` pins Microsoft C quoting goldens, encoded-size boundaries,
  and rejection before spawn. A native child checks consecutive empty values,
  whitespace, quotes, backslash runs and non-ASCII bytes through captured and
  inherited execution, plus the full 4096-argument public count boundary.
  Captured argv is also compared as exact length-framed output.
- `thread_api.tl` keeps the standalone native thread runtime coverage: two
  native worker threads, semaphore signaling, join return values, and the
  checked `String`/array/box join wrappers. Every typed task family spawns,
  waits and joins; forged, other-kind, stale and copied registry tokens fail
  with the stable invalid-handle error, and a wait racing a join through a
  copy never sees released state. Spawning into a registry filled with
  reserved rows fails before the task runs and reserved rows never validate;
  a waiter looping on a copy cannot starve the join. A zero-count semaphore also holds a
  worker behind a deterministic barrier while non-consuming zero/finite waits
  time out, then proves repeated readiness observations and the later join.
  Worker-count shape, deterministic affinity helper math, and invalid semaphore
  creation live inline in `stdlib/thread.tl`.
- The borrowed text buffer escape fixture verifies the checker rejects a
  borrowed buffer that would outlive its chunk owner.
- The `string_caller_result.tl` escape fixture verifies the checker rejects a
  helper result that may borrow from a shorter-lived text owner.
- The `io_caller_result.tl` escape fixture verifies the checker rejects
  returning a fallback result whose fallback owner is shorter-lived than the
  declared result lifetime.
- `test_assert_failure.tl` covers the panic-on-failure path and exact caller,
  expected-value, and actual-value diagnostic on stderr.

Inline stdlib coverage:

- `args_api.tl` owns standalone tests for reusable argv parsing: empty argv,
  positional-only argv, flags before and after positionals, `--`
  end-of-options handling, missing-value and unknown-option diagnostics,
  repeated short/long options, and the intentionally unsupported
  `--name=value` spelling.
- `comptime_api.tl` owns inline tests for expression macro operand values,
  variadic `Expr` lists, syntax matching, and generated expression results
  while preserving the explicit `stdlib.comptime` module-alias import shape.
- `core_macros.tl` owns inline tests for zero-, one-, and many-operand
  `and`/`or`, guard macros, bracket-arm `cond` result types, and
  short-circuiting.
- `io.tl` owns inline coverage that bare prelude `and`/`or`/`when`/`unless`
  macros remain available beside a runtime stdlib module, plus recoverable
  `IoError` rendering, `try-read-file`, `try-write-file`, `try-file-exists?`,
  `try-append-file`, `read-file-or`, `append-file`, `file-nonempty?`, and
  `FileHandle` open/close/read/write/flush/EOF/mode-mismatch behavior.
- `json_sequence_api.tl` covers valid empty/full/slack live prefixes, spare-slot
  poison, exact order and duplicate-key lookup, independently owned results,
  checked-size boundaries, allocation-free borrowed validation and generated
  serialization with single evaluation. `tests/safety/json_sequence_live_prefix.tl`
  checks 181 safe subprocess failures across every sequence operation, malformed
  public lengths, boxed arrays/objects, builders, strategy hooks and size overflow.
- `json.tl` owns inline tests for the JSON data model, list/member helpers,
  vector-backed parser builders, escape helpers, parser subroutines,
  deterministic finite f64/f32 number conversion, serializer helpers, and
  end-to-end parse/stringify behavior for invalid input, escapes, nesting,
  arrays, objects, duplicate-key lookup, and number forms.
  `tests/integration/json_unicode_escapes.tl` adds every BMP scalar, UTF-16 pair
  boundaries, every high/low code unit, exact invalid-surrogate byte locations,
  and stringify/parse round trips at opt0/1/2 with source and embedded stdlib.
- `env_api.tl` owns standalone tests for missing, empty, and present environment
  variables; process-local set/replace/empty/unset round trips and invalid-name
  rejection; host-separator PATH splitting/joining; vector-backed PATH
  split/list/join helpers; and explicit Windows `;` path-list behavior. The
  inline-test verifier sets the read-only `TYPELISP_STDLIB_TEST_*` fixtures used
  by this coverage.
- `random.tl` owns inline tests for deterministic seed normalization and
  MINSTD sequences, bounded draws, invalid bounds, list/array/vector
  weighted-index edge cases, zero-weight skipping, storage parity, stable picks
  for fixed seeds, and system-seed result payloads.
- `crypto_rsa_core_api.tl` covers checked signed/unsigned public-key inputs,
  exact-width representative boundaries, all four bounded limb classes,
  maximal carry chains, and independently generated modular-exponentiation
  fixtures for 2048-, 3072-, 4096-, and 8192-bit public moduli.
- `crypto_rsa_verify_api.tl` pins C2SP/Wycheproof PKCS#1-v1_5-SHA256 and
  PSS-SHA256/MGF1-SHA256/32-salt positives at 2048, 3072, and 4096 bits,
  plus published PKCS#1 and offline-generated PSS positives at 8192 bits;
  mutates every encoded field, message, and width; checks bounded MGF1 lengths;
  and exercises a 2049-bit PSS modulus with a required zero discarded octet.
  SHA-384 has a Wycheproof positive for each padding at 2048 bits, with
  altered, truncated and wrong-hash encodings.
  Fixtures are checked in; normal tests invoke no external crypto provider.
  See `crypto_rsa_verify_vectors.md` for pinned provenance and offline
  generation commands.
- `crypto_prime_curve_api.tl` checks `crypto_prime_curve` field, scalar, point
  and SEC1 operations on P-256 and P-384 against independently computed values.
- `crypto_ecdsa_api.tl` pins RFC 6979 and NIST CAVP SigVer vectors for P-256 and
  P-384 with SHA-256 and SHA-384, strict DER and range boundaries, and key
  rejections. See `fixtures/ecdsa/README.md`.
- `crypto_random.tl` owns inline tests for zero-length no-call behavior,
  bounded chunk completion, partial writes, interruption retry/exhaustion,
  impossible partial results, injected missing-library/missing-symbol/exact
  NTSTATUS failures, and complete failure wiping. The native integration
  fixture performs two successful OS fills on Linux and Windows without a
  statistical bytes-differ assertion.
- `math.tl` owns inline tests for the pure scalar helpers for `i64`, `f64`,
  and `f32`: negative/zero/positive absolute values, the generic float `abs`
  macro, sign predicates, min/max order, clamp low/high/inside cases, reversed
  bounds, explicit signed-min fallback behavior for integer abs, exact float
  bit round trips (including NaN payloads and both zeros), classification,
  copy-sign, `scalbn` normal/subnormal/tie-to-even/overflow behavior, typed and
  generic square root, natural exponential, and natural logarithm; single
  evaluation; exact correctly-rounded f64/f32 vectors; subnormal boundaries;
  shared trigonometric argument reduction; sin/cos/tan special values; signed
  zero, infinities, and NaN behavior.
  `math_sqrt_non_float_reject.tl`, `math_exp_non_float_reject.tl`,
  `math_log_non_float_reject.tl`, `math_pow_non_float_reject.tl`, and
  `math_pow_mismatched_types_reject.tl` keep the generic macros restricted to
  f64/f32 and require both power operands to use the same precision.
  `tests/integration/stdlib_math_ieee.tl` runs the foundation and square-root
  surface natively on both Linux and Windows; the assembly-shape gate proves
  public f64/f32 probes contain `sqrtsd`/`sqrtss` with no call.
  `tests/integration/stdlib_math_log.tl` checks MPFR-256 curated and sampled
  vectors plus the complete logarithm special-value contract on both targets.
  `tests/integration/stdlib_math_trig.tl` checks all six
  f64/f32 trigonometric entry points against MPFR-rounded vectors, including
  CORE-MATH hard-to-round inputs, quadrant neighbors, reducer boundaries,
  randomized exponent coverage, max finite values, signed zero, infinities,
  and NaNs.
  `tests/integration/stdlib_math_exp.tl` checks both exponential entry points
  against MPFR-256 results across CORE-MATH hard cases, overflow and gradual
  underflow thresholds, deterministic samples, signed zero, infinities, and
  NaNs. `scripts/generate-math-exp-vectors.sh` independently regenerates or
  verifies the checked-in results without consulting host libm.
  `tests/integration/stdlib_math_pow.tl` checks the power decision table and
  deterministic broad samples; `scripts/generate-math-pow-vectors.sh`
  independently verifies its reference bits against MPFR-800, and `--emit`
  regenerates the corpus as six input/result arrays without consulting host
  libm.
- `hash.tl` owns inline tests for stable deterministic hashes,
  equal-values-same-hash checks, primitive key equality predicates, known
  collision behavior, hash range normalization, string edge cases, and
  generated nested struct/enum/tuple/fixed-array hashes. Safety fixtures reject
  floats and nested identity-bearing shapes with component paths.
- `queue.tl` owns inline tests for the generated `(deque i64)` module API, and
  `queue_api.tl` covers supported `String` and move-only aggregate elements:
  capacity clamping, push/pop from both ends through `&mut`, fallback reads,
  wraparound growth, reuse after draining, duplicate generated-module imports,
  and explicit empty-pop results. `queue_cleanup_element_reject.tl` verifies
  that cleanup-owning elements fail at the macro boundary without partial
  generated storage diagnostics.
- `test.tl` owns inline tests for successful assertion helpers, including the
  borrowed `assert-string-eq` path with explicit borrows and the owned
  `assert-owned-string-eq` form.
- `arena.tl` owns inline tests for first-class arena helpers, including safe
  handle/mark observation and unsafe switch, rewind, and destroy calls.
- `string.tl` owns inline tests for the borrowed `str` gate, scoped arena
  string allocation policy, public equality/parsing predicates, trimming
  helpers, replacement paths, prefix checks, borrowed/owned substring helpers,
  and canonical `string.>int` / `int->string` edge cases.
- `str_cat.tl` owns inline tests for empty, single, two-operand, many-operand,
  variable-operand, nested `str-cat` expansion, and generated helper hygiene.
  `tests/inline/str_cat_hashmap_declaration_ordering.tl` keeps the declaration-
  family ordering check beside a generated hashmap module.
- `format_api.tl` covers implicit, indexed, repeated, mixed, explicit named,
  and nested lexical capture selection; leading-zero indices; trailing ASCII
  whitespace; source-order, exactly-once evaluation; owned values; escaped
  braces; String, integer, boolean, char, float, and nominal formatting; byte
  fill and left/center/right/default alignment; sign and sign-aware zero
  padding; short/equal/long widths; positional/named/captured dynamic counts;
  literal/dollar/star precision counts and Rust-compatible star counter
  advancement; count reuse; non-advancing dollar references; byte precision
  for String/borrowed-str/bool/char/owner-hook output; truncation-before-padding
  composition; and NUL/high-byte/mid-UTF-8-boundary behavior.
  `format_precision_io.tl` proves text truncation and fixed float precision
  through stdout and direct stderr output; `format_exponent_io.tl` does the
  same for lower/upper exponent rendering.
  `comptime_string_literal_reject.tl` keeps non-literal syntax inspection
  rejected at macro expansion. The `format_*_reject.tl` fixtures cover
  non-literal templates, unsupported type-selector semantics,
  malformed or out-of-order options, static width/precision overflow, dynamic
  width/precision type/range/sign failures, both placeholder-count mismatches,
  invalid/overflowed indices, malformed/captured/raw/bare names,
  named ordering/duplication/unused cases, the documented non-ASCII whitespace
  limitation, and missing or wrongly typed canonical owner hooks.
  `format_pointer.tl` pins Rust 1.98-compatible raw-pointer `p` output for null,
  non-null shape, direct const/mutable pointers, a shared borrow, alternate,
  width/alignment/fill/sign/zero/precision composition, and stdout/stderr paths.
  Its rejection fixtures cover every excluded pointer-like/value category;
  the safety corpus separately proves that generated `ptr->int` remains gated
  by the caller's explicit unsafe context.
  `tests/integration/format_owner_*` covers positive struct/enum/nested hooks,
  multi-type owner modules, same-named types from distinct owners, single
  evaluation, non-consuming formatting, shared formatter/output dispatch, and
  import-order independence on Linux and Windows.
  `tests/integration/format_writer_sinks.tl`, `format_writer_error.tl`,
  `format_file_writer.tl`, and `format_stdio_family.tl` cover the shared raw
  Formatter ABI across ByteBuf, TextBuf, FileHandle, stdout, and stderr;
  exactly-once/lvalue/rvalue/repeated formatting; zero final-String allocation
  for a preallocated literal sink; first-error retention; and newline behavior.
  `tests/integration/format_stdio_empty_newline.tl`,
  `format_stdio_empty_newline_raw.tl` and `format_writeln_empty.tl` cover the
  zero-template forms `(io.println)`, `(io.eprintln)` and
  `(format.writeln! writer)`: one LF per call on the right stream, a
  preallocated ByteBuf and a TextBuf with no allocation, and the same first
  `FormatErr` as the template-bearing form for a failing writer. The `_raw`
  fixture runs itself as a child and compares the captured bytes, because the
  Windows harness drops carriage returns before comparing manifest streams;
  it is the row that proves LF rather than CRLF there. The
  `format_{println,eprintln,writeln}_nonliteral_template_reject.tl` and
  `format_writeln_missing_writer_reject.tl` package tests pin the unchanged
  diagnostics of the nonempty forms.
  `tests/integration/format_arguments.tl` and `format_arguments_stdio.tl`
  additionally cover retained plan reuse, nesting, explicit named and lexical
  captures, hidden temporary owners, package lifetime rejection, allocation
  measurements, direct owner `Formatter` hooks, fallback options, and byte
  identity across String, ByteBuf, TextBuf, stdout, and stderr.
- `text_buf.tl` owns inline tests for scoped arena rendering of a program-owned
  text buffer from an inner active arena, empty buffers, repeated appends,
  char/int append helpers, buffer concatenation, clear/reset behavior, and
  rendering.
- `vector_api.tl` covers generated scalar, String, and aggregate vector modules,
  including shared/mutable iterator modes, growth, mutation, pop, snapshot,
  reversal, and value containment.
- `tests/inline/vector_macro_i64.tl` owns inline tests for lifetime-scoped
  native `Slice i64` views, sub-slicing, traversal, mutable views, and the
  explicit `from-slice` owned-copy boundary.
- `sort.tl` owns inline tests for generated stable hybrid merge sort over
  `(vector T)` modules, including scalar, String, and aggregate comparator
  cases, repeated generation deduplication, empty, single, already sorted,
  reverse sorted, duplicate, negative-number, prefix, lexicographic string,
  large non-power-of-two input, a subquadratic comparison ceiling, and stable
  equal-key ordering within and across merged runs.
- `ffi.tl` owns inline tests for C string buffers: required byte counts,
  exact-capacity caller-owned copies, trailing NUL writes, too-small buffers,
  interior NUL rejection, and active-arena pointer allocation through
  `ffi.c-string-alloc` / `ffi.cstr`. Its `ffi-hardening` test covers null
  destinations counted as zero capacity, in-range `c-bytes-copy-bytes!`
  counts, full-range `test-write-u8!` values, non-null `cbytes` / `cstr`
  results, and the null `c-bytes-alloc` result for interior NUL input.
- `fs.tl` owns inline tests for variadic path joins.
- The Windows COFF batch verifier links `tests/fixtures/fs_rooted_windows.tl`
  through direct objects and forced assembly. Two independent callers contend
  for a single file in each temporary directory. The verifier checks the
  UTF-16 name and file bytes after renaming the retained parent. Module inline
  tests cover encoding limits and status classification. The safety corpus
  checks move-only ownership and private state access.
- `tests/fixtures/fs_rooted_windows_race.tl` pauses at each boundary between
  root open, child create, descendant create, write and close. Each time, the
  verifier renames an object without open descendants (NTFS refuses to rename
  a directory below an open handle) and puts a reparse point to an outside
  sentinel at the old name: junctions at directory boundaries 1-3 and file
  symlinks at file boundaries 4 and 5. Symlink creation uses `mklink` and fails
  with setup detail without the privilege or Developer Mode. Through retained
  parents a file symlink must be refused by `FILE_OPEN`. A junction is opened
  only as a non-directory and gives exactly `WrongKind`, which a followed
  junction would also give: the public surface has no directory `FILE_OPEN`.
  Every old name must collide on `FILE_CREATE`, and peer files show that
  retained directories follow renames. A 255-unit component with surrogate
  pairs is written, read back and collides; one more unit is `NameTooLong`.
  The verifier holds the sentinel unshared, then checks that the outside
  directory and the exact tree are unchanged. Peer creates here are
  sequential. Concurrent exclusive creates are covered by the existing
  two-process `leaf`, `directory` and `file` election scenarios.
- `fs_api.tl` owns standalone tests for dirname/basename/extension helpers,
  path normalization, safe relative paths, temp-dir creation, recoverable
  cleanup helpers, Linux file/directory rename behavior, directory iteration
  through list and vector wrappers, read-dir split order, metadata helpers,
  current directory helpers, and Windows rename coverage.
- `string_caller_result.tl` owns inline tests for borrowed no-match results,
  owned replacement results, the branch-selecting `string-replace-result`
  helper, and explicit owned materialization.
- `io_caller_result.tl` owns inline tests for `read-file-or-result`
  fallback-borrow and owned-result paths.
- `text_buf_borrowed.tl` owns inline tests for borrowed chunks, owned chunk
  boundaries, copied unrelated borrowed chunks, shared render materialization,
  length, and empty predicates.
- `process_borrowed.tl` owns inline tests for borrowed executable, argv, cwd,
  env, and stdin fields, ordered borrowed argv/env append helpers, duplicate env
  override order, validation diagnostics, and explicit conversion to owned
  `ProcessCommand` before the runtime boundary.
- `process_api.tl` owns standalone tests for owned command construction, argv
  append helpers, vector-backed argv conversion/builders, cwd/stdin/env
  accessors, vector-backed env override construction, validation,
  duplicate-name order, list conversion, and result/error predicates.
- `sync.tl` owns inline tests for invalid bounded channel capacities and raw
  handle field-count constants. Native blocking send/recv, generated
  `(sync.channel T)` module use, duplicate module identity, and mutex behavior
  remain in `sync_api.tl`.
- `sync_channel_faults_inline.tl` owns the channel fault-injection inline
  tests. The fault hooks in `sync.tl` exist only under `cfg test`, so the tests
  need the source stdlib and live here, not under `tests/inline/`.
- `thread.tl` owns inline tests for worker-count shape, deterministic affinity
  helper math, and invalid semaphore creation. Native spawn/join behavior
  remains in `thread_api.tl`.
- `cpu.tl` owns inline tests for host-independent CPUID/XGETBV SIMD detection
  relationships.
- `crypto_hmac_sha256_api.tl` shares RFC 4231 full-length vectors and lifecycle
  checks between native and inline execution. It covers binary and empty
  inputs, every vector split, bytewise updates, key/padding/block boundaries,
  exact caller and injected SHA prefix limits, refusal versus terminal errors,
  fixed-work verification with 128 fixed-seed mutations, cleanup and retained
  storage wipes, opaque secret adapters and address-preserving result transfer
  into a nominal KDF owner. Profile-enabled execution pins fixed allocation
  sizes and allocation-free updates. RFC case 5 is a truncated 16-byte tag and
  is rejected. `crypto_hmac_sha256_parity.tl` is the pure target/ABI witness;
  the adjacent rejection fixtures pin opacity, unsafe sources, clone refusal
  and separation of secret results from public tag helpers. The `secret-hmac-*`
  codegen rows run the native corpus at opt0/1/2 and inspect both target shapes.
- `crypto_known_hosts_hmac_sha1_inline.tl` checks RFC 2202 fixed 20-byte-key
  cases through a test-only message seam, the OpenSSH-pinned salt `00..13`
  selectors and `ssh-keygen -H` output (`fixtures/openssh-known-hosts/`),
  wrong host/port/salt and first/last digest bytes, tokens of 55/56/63/64/65
  bytes and the 1032-byte maximum against an independent public-container
  route, public preflight before scratch, scratch wipes and one evaluation per
  call. The `_seam_reject` and `_unsafe_reject` fixtures pin that the message
  seam is absent from production builds and the pointer core needs `unsafe`.
- `crypto_aes256_ctr_inline.tl` checks NIST SP 800-38A F.5.5/F.5.6 for every
  length 0..64 in both directions, the `ff..ff` counter wrap, carries through
  every counter byte, re-padded real OpenSSH private sections
  (`fixtures/openssh-aes256-ctr/`), a 4099-byte input against the single-block
  AES route and a double application, plus empty input, preflight rejection,
  cancellation and the key/counter/output wipes. The adjacent rejection
  fixtures pin result clone refusal, consumed-key reuse, opaque storage and the
  `unsafe` counter increment.
- `crypto_sha512_inline.tl` owns FIPS vectors for SHA-512 and SHA-384, streaming/counter/lifecycle
  coverage, and public-equivalence tests for the SHA-512 scoped raw
  source/exact sink seam. `crypto_sha512_unsafe_adapter_reject.tl` pins that
  the raw seam cannot be called outside an explicit unsafe context.
- `crypto_sha1_git_inline.tl` owns archived FIPS vectors, every small padding
  boundary split, a million-byte vector, Git-generated blob/tree/commit/tag and
  pack-trailer fixtures, 32-bit-crossing and full-domain length checks,
  finalized-state poisoning, and exact 20-byte sink no-write paths.
  `crypto_sha1_git_unsafe_adapter_reject.tl` pins the raw seam behind explicit
  unsafe context; the module remains forbidden for non-compatibility uses.
- `crypto_sha256_inline.tl` owns FIPS vectors, every padding boundary around a
  64-byte block, arbitrary streaming splits, the million-byte vector, checked
  length/lifecycle behavior, state and digest wiping, and public-equivalence
  plus no-write tests for the scoped raw-source/exact 32-byte sink seam.
  `crypto_sha256_unsafe_adapter_reject.tl` pins the raw seam behind explicit
  unsafe context.
- `profile.tl` owns inline tests for monotonic timestamp shape and allocator
  counter monotonicity around an observable allocation.
- `profile_concurrent_api.tl` samples all public profile clocks from three
  threads and checks their shape without relying on elapsed-time thresholds.
- `time.tl` owns inline tests for Unix wall-clock range, monotonic timestamp
  shape, and structured `ResultTimeMs` error/fallback helpers.
- `msvc_api.tl` owns standalone tests for pure MSVC discovery helpers with
  fake temp-directory toolset and SDK trees, including newest-usable candidate
  selection through the vector-backed scanners.

### Bounded raw DEFLATE

`deflate_api.tl` supplies both named compiler tests and a native driver. Its
small RFC-derived corpus covers every input split with output chunks 1–8,
zero-capacity calls, exact member consumption, terminal repetition and equal
work across chunking. Other cases cover all length/distance codes and field
boundaries, legal one-bit literal/distance singletons and empty distance
alphabets, rejected singleton/incomplete/oversubscribed code-length trees,
rejected incomplete/oversubscribed literal and distance alphabets, a missing
end-of-block code, malformed/truncated streams, the
maximum stored block and distance, overlapping/cross-block history, each
resource limit (including exact ratio2 and absolute dynamic-work boundaries),
the deliberate default rejection and raised-limit success of a valid near-maximum
ratio stream, an independently checked fixed-seed negative mutation corpus,
empty-block chains, sticky errors from corrupted public state, allocation-free
stepping, and cancellation/chunk lifetimes across arenas. Fixture provenance
is in [`tests/fixtures/deflate/README.md`](../../tests/fixtures/deflate/README.md);
limit boundaries and checked mutations are derived in
[`docs/deflate-fixtures.md`](../../docs/deflate-fixtures.md).
The integration manifest runs this driver and the embedded-module example at
opt0/1/2 on Linux and Windows.
The `deflate-preset-history` test covers `decoder-prime!`:

- references that reach exactly the first preset byte, and one byte beyond it;
- a dictionary longer than the window, which keeps only its tail;
- window 0;
- input and work accounting for the container prefix;
- refusal on a decoder that has already started.

### Bounded zlib and Adler-32

`zlib_api.tl` supplies both named compiler tests and a native driver. Its corpus comes from Python zlib and handmade members:

- empty, stored, fixed and dynamic members;
- FLEVEL 0–3 and CINFO 0–7;
- a preset dictionary.

Every corpus member runs:

- at two-chunk input splits with output chunks 1–8 and zero-capacity probes: every split for the small members, and the first and last three splits for the three 378-byte dynamic members;
- byte at a time;
- with equal work across all chunkings;
- with exact member consumption and terminal repetition;
- with allocation-free stepping.

Other cases cover:

- each malformed header field, in zlib's order, and declared windows against the history limit;
- forbidden, missing, wrong, unused and work-limited dictionaries, plus a reference before the dictionary;
- every truncation prefix;
- each corrupted trailer byte, plus a corrupt stored payload; neither ever reports Done;
- two adjacent members;
- input, output, work and ratio limits counting framing bytes, each giving the same outcome at every split;
- corrupted public state;
- arena lifetimes and cancellation.

Adler-32 vectors cover the empty string through an 80-byte string, each at every two-chunk split, and a 1 MiB run checked whole and in uneven chunks. Fixture provenance and the offline generator are in [`tests/fixtures/zlib/README.md`](../../tests/fixtures/zlib/README.md). The integration manifest runs this driver and the embedded-module example at opt0/1/2 on Linux and Windows.
- `net_api.tl` runs `net_conformance.run` against the host-free socket fake.
  Shared fixture hooks let platform leaves run the same partial/interrupted,
  would-block/zero/EOF/error, deadline/cancellation/work, peek/truncation,
  duplicate/shutdown and accept-cleanup cases over injected host adapters.
  `net_owner_api.tl` checks portable endpoint/option bounds, pending-error
  consumption, native token generation reuse and duplicate isolation after
  descriptor-slot reuse. `net_owner_copy_reject.tl`,
  `net_owner_forge_reject.tl` and `net_raw_helper_reject.tl` pin the static
  move-only and unsafe raw-state boundaries. These tests use no network.

The HKDF-SHA-256 corpus `crypto_hkdf_sha256_api.tl` shares nine inline/native
bodies for RFC 5869 A.1–A.3, deliberate salt routes, all output boundaries,
checked piecewise work, individual limits, PRK reuse/liveness, 255 rolling
blocks, retained-capacity wiping and internal failure cleanup. Compile-profile
checks exact allocation equations for N=0,1,2,254,255 and allocation-free 8161
rejection. The external parity fixture uses both protected owners outside the
module family. Construction, cross-consumer substitution, projection, clone
and unsafe-access rejection fixtures run through both stdlib verifiers.
