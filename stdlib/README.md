# TypeLisp Stdlib Source Tree

This directory is the canonical in-repo standard-library source tree for the
current explicit-root model. Files here are ordinary TypeLisp modules loaded by
the same `import` mechanism as project-local files.

This document describes the source-tree convention only. TypeLisp package
builds support local path dependencies declared in `typelisp.pkg`. Import a
dependency module by its dotted dependency-alias identity, for example
`(import math.src.lib)`; see [Packages](../docs/packages.md). The compiler-owned
stdlib is not a package dependency. TypeLisp still does not define registry or
version solving or default installed-root discovery.

Imports are qualified by default: `(import stdlib.string)` binds the module
alias `string`, and its members are accessed as `string.eq`, for example.
Use an explicit selected import such as `(import stdlib.string.eq)` or a
wildcard import such as `(import stdlib.string.*)` to bring items into the
local unqualified namespace. Legacy string-path imports have been removed;
use `(import stdlib.string)` instead of `(import "stdlib/string.tl")`.

The compiler injects `stdlib.runtime` and `stdlib.core_macros` as an implicit
prelude, so core macros such as `when`, `unless`, `and`, and `or` are available
without explicit imports. See the [language guide's module and import
rules](../docs/language-guide.md#modules-and-imports).

The in-tree private dynamic-buffer census lives in
[`DYNAMIC_ARRAY_CENSUS.md`](DYNAMIC_ARRAY_CENSUS.md). Check it before adding a
new public growable collection surface or changing compiler-private backing
storage.

## Source Conventions

Runtime stdlib code uses `str-cat` for fixed-arity string construction and
`text_buf` for incremental building. CI runs
`scripts/check-stdlib-concat-lint.sh` through `verify-stdlib.sh`; the helper
lints every git-tracked `stdlib/**/*.tl` file with
`--deprecated-string-concat` in deterministic bounded batches and includes a
rejection probe for an ordinary `string.append` call.

Only the low-level `stdlib.runtime/string-concat` compatibility primitive and
the `stdlib.comptime` `string-concat` / `string-append` declaration heads have
documented `lint-allow: deprecated-string-concat` suppressions. Qualified
`comptime.string-append` calls are compiler-recognized macro-CTFE operations,
not deprecated runtime concatenation.

## Public Mutator Names

A public stdlib operation that mutates caller-owned state through an `&mut`
receiver has a terminal `!`. The bang is an API naming contract: it signals
mutation, but it does not enable implicit mutable auto-borrowing. An ordinary
function call still passes an explicit mutable reference, as in
`(deque_i64.push-back-ref! (&mut pending) value)`.

A family may additionally provide a place-taking bang macro for convenience.
For example, `(deque_i64.push-back! pending value)` and the corresponding
hashmap/set `insert!` operations borrow their storage places through the normal
checked `&mut` rules and dispatch to explicit `*-ref!` helpers. Such a macro
must evaluate the place and every other operand exactly once; it is not a
general method-call or auto-borrow feature. `text_buf.append!` and
`text_buf.clear!` use the same place-taking convention, while
`byte_buf.bytes-set!` is an ordinary bang-named function over an already
explicit mutable byte view.

The rule follows effects, not spelling mechanics:

- Consuming or returning an owner does not by itself require `!`;
  `iterator.into-iterator`, for example, consumes its range without mutating a
  caller-owned receiver.
- A read or view operation is not a mutator merely because it accepts `&mut`.
  `byte_buf.bytes-mut-length` reads a mutable view, and
  `byte_buf.as-mut-bytes` yields one.
- Iterator protocol steps retain the established `next` / `next-mut` names even
  though they advance iterator state. Private construction and growth helpers
  are outside this public API convention.

Naming migrations update callers, documentation, tests, and generated surfaces
atomically. Do not preserve the pre-bang name as a compatibility alias. The
generated Vec family is still migrating under #4683: its currently shipped
reference-taking operations remain `set`, `push`, and `pop`, so do not present
Vec bang place macros as available yet.

`comptime.current-module` returns the canonical module identity at a macro
call site, or `""` in the root file.

## Current Modules

Every module opens with a `;#` overview and documents each public definition
with `;:` comments. [`tools/doc-site/doc_site.tl`](../tools/doc-site/doc_site.tl)
renders them into one reference page per module
(`typelisp run tools/doc-site/doc_site.tl --stdlib-root stdlib --stdlib-root src -- target/site`;
`scripts/verify-doc-site.sh` builds and link-checks the site the way CI does),
so this section only maps the modules by area. Import a module with
`(import stdlib.<name>)`, or a nested identity such as
`(import stdlib.net.ip)` or `(import stdlib.compress.deflate)`.

- Language support: `runtime`, `core_macros`, `comptime`, `clone`, `eq`,
  `hash`, `option`, `result`, `iterator`, `test`, `profile`, `ffi`, `cpu`.
  After `(import stdlib.clone)`, `(clone.deep value)` deep-copies a value of a
  supported type. It calls the canonical owner's clone hook when present and
  reads supported Copy nominals without a hook directly. `(clone.gen-clone T)`
  must expand in the type's canonical owner, which can be a named module,
  a generated module, or the root file for a root-owned type.
  Pass a place or an rvalue such as a call result; for a conditional or block
  (`if`, `let`, or `match`), call `clone.deep` in each result position.
- Text and formatting: `string`, `string_utf8`, `str_cat`, `str_cat_runtime`,
  `string_caller_result`, `text_buf`, `text_buf_borrowed`, `text_buf_family`,
  `format`, `format_writer_core`, `debug`, `debug_unordered`, `json`,
  `serialize`.
- Collections: `vector`, `dense_list`, `hashmap`, `set`, `queue`, `sort`,
  `byte_buf`, `byte_buf_core`, `checked_size` (checked storage-size
  arithmetic), `soa` (`(soa.soa T)` generates structure-of-arrays storage for
  a Copy record of scalar fields: one contiguous vector per field, record
  `get`/`set!`/`push!`, AoS bulk conversion, and per-field borrowed Slice
  views that `foreach` iterates like any hand-written Slice).
- Binary encoding: `byte_le` (little-endian integer fields), `byte_reader`
  (bounded cursor with a sticky error and a work limit), `leb128` (LEB128
  variable-length integers), `base64` (strict bounded RFC 4648 standard-alphabet
  bytes with length planning and caller-owned decode/encode forms).
  `asn1_der` validates bounded canonical certificate DER and preserves exact
  source ranges; `pem` extracts bounded RFC 7468 `CERTIFICATE` bundles through
  the shared base64 decoder.
- Compression: `compress/deflate` implements bounded incremental RFC 1951
  decoding over borrowed input and caller-owned output chunks, plus a bounded
  one-shot wrapper. Its default ratio 1024/startup 1024 deliberately rejects
  legitimate streams near DEFLATE's roughly 1032:1 maximum with typed
  `RatioLimit` and byte offsets. Trusted or highly compressible data, including
  native Git packs, requires an explicitly raised ratio limit. See
  [the API and bounds](../docs/deflate.md).
  `compress/zlib` composes it with RFC 1950 framing, preset-dictionary policy
  and the canonical incremental `compress/adler32` checksum. See
  [zlib decoding](../docs/zlib.md).
- Memory and concurrency: `arena`, `atomic`, `thread`, `sync`,
  `concurrency_registry`.
- Numbers, time and randomness: `math` (see
  [`MATH_LICENSES.md`](MATH_LICENSES.md)), `random`, `crypto_random`, `time`.
- Files, processes and the host: `io`, `io_core`, `io_caller_result`, `fs`,
  `fs_rooted`, `fs_rooted_linux`, `fs_rooted_windows`, `env`, `args`, `process`, `process_borrowed`,
  `process_harness`, `process_harness_record`, `process_runtime`, `local_ipc`, `local_ipc_fake`, `local_ipc_linux`, `local_ipc_slots`, `local_ipc_windows`, `msvc`.
- Unicode protocol data: `idna_unicode12`, with immutable tables in
  `generated/idna_unicode12_data` ([offline generation and profile contract](../tools/idna-unicode12-data/README.md)).
- Networking and security: `net` (host-free socket ownership and finite-progress
  I/O contracts, [surface mapping and adapter contract](../docs/net.md)),
  `net_linux` (Linux x86-64 TCP and UDP), `net_fake` (injected conformance support),
  `net/dns/wire`, `net_idna` (with `net/idna_punycode`, `net/idna_nfc`, and
  `net/idna_rules`), `net_idna_x509`,
  `net/http_types`, `net/http_head_codec`,
  `net/http_trailer`, `net/http_trailer_policy`, `net/ip`, `net/tls_wire`,
  `net/dns_name`, `net/resolver_config`, `net/resolver_config_linux`,
  `net/resolver_config_windows`, `net/resolver_hosts_windows`,
  `net/resolver_config/adapters_windows`, `net/resolver_iphelper_windows`,
  `net/connect`, `net/resolver`, `net/resolver_linux`, `net/resolver_windows`, `net/resolver_policy`, `net/resolver_query`, `net/resolver_cache`,
  `net/tls_transcript`, `tls_schedule`, `tls_record`, `net/tls_client`, `net/tls_stream`,
  `net/url`, `net_windows` (Windows x64 TCP/UDP adapter), `net_windows_tcp`
  (stream operations), `net_windows_udp` (UDP entry point),
  `net_windows_socket` (sockaddr and readiness), `net_windows_winsock`, `ssh_known_hosts_parse`,
  `ssh_known_hosts_hash`, `ssh_known_hosts`, `ssh_wire_core`,
  `ssh_transport` (client transport engine over an injected duplex stream),
  `ssh_kex_exchange` (authenticated curve25519-sha256 client exchange),
  `ssh_aes128_gcm` (RFC 5647 packet protection with per-key limits),
  `ssh_private_key` (caller-selected OpenSSH Ed25519 or RSA-SHA2 credential provider with
  a work budget, deadline, and passphrase attempt allowance shared across retries),
  `ssh_userauth_client` (public-key userauth over a handed-off transport session),
  `ssh_exec` (one session channel and one exec over the authenticated connection),
  `ssh_client_transport` (authenticated client transport: exchange events, host trust and the userauth handoff),
  `ssh_client` (boxed TCP stream, strict known_hosts trust and provider-agnostic public-key userauth steps),
  `ssh_key_login` (a `login` module macro that answers `ssh_client` userauth steps from one credential backend, such as an Ed25519 or RSA OpenSSH key),
  `crypto_sha1_git`,
  `crypto_sha256`, `crypto_sha512`, `crypto_rsa_core`, `crypto_rsa_arith`, `crypto_rsa_private`,
  `crypto_rsa_sign`, `crypto_rsa_verify`,
  `crypto_prime_curve`, `crypto_p256`, `crypto_p384`, `crypto_ecdsa`, `crypto_ed25519`, `crypto_secret`, `crypto_aes_core`,
  `crypto_aes128_gcm`, `crypto_ghash_core`, `crypto_hkdf_sha256`,
  `crypto_hmac_sha256`, `crypto_bcrypt_pbkdf`, `crypto_aes256_ctr`, `crypto_known_hosts_hmac_sha1`,
  `crypto_operation_poll` (borrowed cancellation and deadline checks),
  `x509_time`, `x509` (owned certificate models,
  exact signed bytes and parsed extensions; no trust/signature decisions),
  `x509_trust` (bounded, deduplicated trust-anchor sets from explicit DER/PEM
  roots or paths, with store usage restrictions), `x509_trust_linux` (fixed
  system bundle discovery) and `x509_trust_windows` (registry Root store union,
  Disallowed filtering, ProtectedRoots policy and the serialized-element parser,
  over an injected registry) with `x509_trust_windows_host` (the live
  read-only registry adapter through six named ntdll imports), and
  `x509_trust_system` (the current target's system anchors in one call).
  See [certificate parsing](../docs/x509.md) for limits, the supported profile
  and trust-anchor sources.
  `x509_path` builds and validates bounded RFC 5280 paths for TLS server
  certificates with SHA-256 or SHA-384 signatures using RSA PKCS#1 v1.5,
  RSA-PSS or ECDSA on P-256 or P-384. It does not check revocation.
  The same page describes path validation.

`x509.service-reference` classifies independently supplied strict IPv4/IPv6
text before DNS and returns `ServiceReference.Ip` or `Dns` over an owned,
validated ASCII domain String. The 254-byte input cap is checked before
classification scans input. At most one terminal DNS root dot is omitted
from comparison. NR-LDH labels and syntactically valid `xn--` labels compare
as ASCII; apparent A-label prefixes and names are case-insensitive. V1 does
not decode or certify Punycode/IDNA symmetry, and rejects non-ASCII reference
bytes with `InternationalizedNameUnsupported`; #7269 owns full IDNA2008
conversion/validation and the later canonical-result constructor.

Build a caller-owned list with `service-references-new` and
`service-reference-add!`, then pass the parsed leaf certificate, list and
`ServiceIdentityLimits` to `service-identity`. Defaults allow 16 references
and 1024 SANs; configurable bounds are 0..64 and 0..4096. Both counts are
checked before traversal. The result returns the matched reference and SAN
indices (SAN order, then reference order), or stable typed errors for invalid
references/limits, empty references, no supported presented identifier and
identity mismatch. Diagnostics contain no certificate bodies or SAN text.
The owned DNS value exposes no raw allocation pointer. Public records must
still pass canonical validation at insertion and again before matching: edited
names, root dots in canonical storage and numeric IPv4 values in a `Dns` record
are rejected as `InvalidReference`. Thus direct record construction cannot
turn a numeric IP into a DNS identity or bypass the reference checks.

Only `dNSName` and typed `iPAddress` SANs participate. Invalid presented DNS
syntax is ignored while searching later entries; malformed SAN DER and wrong
IP widths are parser failures. DNS wildcards are one complete left-most label
and match exactly one nonempty reference label. `DisallowWildcards` is an
explicit caller policy. With `AllowWildcards`, `*.com` matches `example.com`
and `*.co.uk` matches `example.co.uk`: RFC matching provides no PSL enforcement.
No suffix list or label-count guess is shipped. IP families and exact network
octets remain distinct, including IPv4 versus IPv4-mapped IPv6. Brackets,
zones, ports, network prefixes and numeric IPv4 spellings with a terminal
dot are refused. Subject/Common Name/RDN, SNI and certificate contents never
create caller references. This API verifies
leaf identity only; path authorization, trust, signatures, validity and TLS
configuration remain separate responsibilities. All names/addresses are
public and comparisons are variable-time; no secrets or secret spill residue
are introduced.

`net_idna.to-ascii` validates a borrowed UTF-8 service domain and returns a
`CanonicalDomain` with lowercase ASCII text, exact label boundaries, and a
separate terminal-dot flag. Compare the text returned by `net_idna.ascii`
for identity. Pass it to a DNS codec as shown in
[`examples/idna/lookup.tl`](../examples/idna/lookup.tl). Callers can retain
the terminal-dot flag for presentation or absolute-name policy.

For certificate identity matching, opt in to
`net_idna_x509.dns-reference`. It copies the rootless canonical domain into
an owned `x509.Dns` reference in the active arena. Numeric-looking domains
retain the DNS type, and X.509 still rejects exact IPv4 spellings on DNS
reference insertion. Add the result with `x509.service-reference-add!` and
match it with `x509.service-identity`.

The strict IDNA2008 profile uses the pinned Unicode 12.0.0 tables, requires
NFC, checks all nine contextual rules and applies the Bidi Rule to every
label of a Bidi domain. It rejects input requiring application mapping.
An apparent A-label may use ASCII case variants and must decode, validate
and re-encode symmetrically after lowercasing. The converter reads at most
128 KiB of input under fixed label and DNS wire budgets. Scratch storage is
stack bounded and errors allocate no arena bytes. Output text is owned in
the active arena. Supply the repository's `stdlib` source root to use the
converter and its pinned data with an installed compiler.

The conformance gate runs at O0 and O2, including the RFC 3492 examples
and checked-in ASCII encodings independently derived with Python's
Punycode codec. It depends on the separate offline table regeneration gate.

`net/dns/wire` is the pure DNS codec for the future stub resolver (Refs #7472).
It encodes one IN/A or IN/AAAA question with caller ID/RD and optional EDNS0
advertising 1232 UDP bytes. `decode-response` returns `DnsComplete` only after
validating every declared section and consuming the whole input. `DnsTruncated`
contains only a validated header and exactly one complete question; no RR bytes
are inspected when TC is set, so a datagram ending inside a declared RR can
trigger transport fallback. Matching ID, QR/opcode, question, server and socket
identity remains the resolver's responsibility.

Canonical names retain lowercase ASCII length-prefixed wire bytes, preserving
label boundaries. Empty text and `.` mean root; one final dot is accepted.
Unicode and IDNA are unsupported. Limits are 63 bytes/label, 253 text bytes
excluding a final dot, 255 expanded wire bytes, 127 labels and 32 compression
hops/name; each message allows 65535 bytes, 256 RRs, 256 decoded names, 4096
total hops and 64 addresses. `DnsLimitExceeded` is distinct from `DnsMalformed`,
and each reports its first failure offset. Compression targets must be backward
label boundaries already validated in a question, owner or supported IN name
field. Skipped NS, MD/MF, MB/MG/MR, PTR, MINFO, MX and DNAME records validate
their name-field layouts and exact RDATA lengths under the same budgets; their
values are never returned. For systemd-resolved interoperability, the receiver
accepts compressed DNAME targets under the same boundary and budget checks;
RFC 6672's uncompressed-target rule constrains senders. This allows glue owners
to reference NS authority data and CNAMEs to reference DNAME targets. Other
opaque RDATA (including SRV and unknown types/classes) cannot supply compression
targets. Non-ASCII bytes in any decoded name reject
the message, including owners of unrelated records. Returned A/AAAA bytes,
CNAME, SOA and OPT metadata retain message order and section identity. OPT
tuples are checked and skipped; the resolver owns version/RCODE policy. The
codec performs no host or network calls and retains no input borrow. Only the
first `DnsMessage.len` slots in `records` are live; the backing array length is
capacity and its padding must never be treated as decoded records.

`net/dns_name` is the shared checked ASCII DNS-name value for resolver keys
and policy. `parse`/`parse-bytes` lowercase LDH labels, retain an optional final
dot as separate rooted identity, and report original byte offsets. Labels are
limited to 63 bytes, canonical text to 253 bytes and expanded wire names to
255 bytes/127 labels. Unicode, empty labels and boundary hyphens are rejected.

`net/resolver_config` builds complete immutable-by-API owned snapshots:
`parse-hosts` accepts bytes, `from-explicit` accepts checked nameserver values,
suffix text, hosts bytes and a timeout, and `parse-linux` accepts injected hosts
and resolv.conf bytes. Accessors borrow the published value; builder mutations
operate on a distinct construction type. As with other stdlib value records,
the public representation must not be forged or mutated by callers. No files,
environment, libc resolver, sockets or cache are consulted by these constructors.

`nameserver` checks ports 1..65535 and scope IDs 0..4294967295 (IPv4 requires
zero scope). Complete address/port/scope tuples deduplicate in first-occurrence
order. At most eight server inputs and six suffixes are accepted explicitly;
suffix wire lengths total at most 256 bytes. Linux parsing accepts `nameserver`
with canonical IP literals (port 53/scope 0), and the last `search` or `domain`
directive. Empty `search` clears the list, and `search .` (the root domain, as
written by systemd-resolved) adds no suffix. Suffix order and rooted identity
are preserved. No server or search suffix is inferred when none is supplied.
Timeouts are 1..30000 monotonic milliseconds, default 1000; Linux options,
`LOCALDOMAIN` and `RES_OPTIONS` cannot change them or search policy.

Each file is bounded to 1 MiB, each line to 8192 bytes excluding CRLF, hosts
input to 16384 input name bindings (including duplicates); hosts lines after
the 4096th record are not read. Exceeding one of the other bounds fails the
entire replacement with source path identity, one-based line, byte offset and
category. A malformed
line never does: hosts lines with an invalid address, names outside DNS name
syntax (such as `my_host`) and names after the 17th on a line are skipped, and
a malformed resolv.conf `nameserver`/`domain` directive, an invalid `search`
token, or a server/suffix over its cap is skipped with a `ConfigSkippedEntry`
diagnostic. Unsupported resolv.conf directives/options are likewise ignored;
the first 64 location/category diagnostics are retained plus a total count,
without copying input text. Comments (`#`, also `;` in resolv.conf), tabs, CRLF and missing final
newlines are accepted. Hosts lookup ignores rootedness, deduplicates exact IP
values and returns IPv6 then IPv4, each in network-byte order. `localhost?` and
`localhost-addresses` represent reserved loopback policy separately from hosts;
resolver consumers apply this policy before consulting hosts or DNS.

`net/resolver_config_linux.load-system` (Linux only) reads `/etc/hosts` and
`/etc/resolv.conf` with bounded streaming handles. Temporary read buffers are
limited to 8192 bytes and reclaimed after each read, so repeated short reads
retain only the fixed output buffer. Missing/unreadable files
return a structured error. `load-with-source` injects byte-source results for
hermetic adapters/tests; `read-source-path` permits filesystem fixtures and
reports the corresponding logical source path. A successful call returns one
complete replacement; any error leaves the caller's existing state untouched.
There is no watcher, resolver state swap or DNS exchange in these modules.

On Windows x64, `net/resolver_config_windows.load-system` returns the same
`ResolverConfigResult`. It first queries a process-lifetime System32 IP Helper
capability, a dynamically loaded C function that runs outside temporary
storage, then reads the System32 hosts file through a UTF-16 path; a hosts
failure takes precedence. Eligible adapters contribute DNS servers and
suffixes in encounter order, including IPv6 scope IDs. The factory copies a
complete snapshot out of temporary storage. Explicit callers use `resolver_config.from-explicit` on either host.

`net/resolver_policy.plan` takes a snapshot, borrowed host text and a
`FamilyPolicy` and returns an owned plan. Strict IP literals take precedence.
The shared DNS-name parser reports malformed text with zero-based original
byte offsets. Validated input is at most 254 bytes, including an optional
final dot. Localhost and its subnames synthesize loopback addresses. The
`invalid` domain and its subnames return `NotFound`. Both rules apply before
hosts lookup. Hosts matches are authoritative, even when family filtering
returns `NoData`. These rules follow [RFC 6761](https://www.rfc-editor.org/rfc/rfc6761.html).

Final-dot names and multi-label names produce one rooted exact candidate.
An unrooted single label uses the snapshot's search suffixes in order,
including repeat entries. Suffixes in the localhost or invalid domains and
expansions that would exceed 255 wire bytes are skipped. With no remaining
candidate the result is `NotFound`. A bare unrooted label never becomes a
query. Each plan retains up to six rooted names of at most 253 canonical
bytes each, with exact or original suffix-index provenance and the requested
family policy.

`select-addresses` is also available for address slices from DNS or a cache.
It accepts up to 4096 raw addresses, retains up to 64 distinct selected
addresses and reports a limit error if either bound is exceeded. Address
identity includes the family. Order follows `V6ThenV4`, `V4ThenV6`, `OnlyV6`
or `OnlyV4`, then unsigned network bytes. The planner and address selector
perform no I/O.

```lisp
(import stdlib.byte_buf)
(import stdlib.net.dns_name as names)
(import stdlib.net.ip)
(import stdlib.net.resolver_config as config)
(import stdlib.net.resolver_policy as policy)
(import stdlib.string)

(define (main) : i64
  (match (config.parse-linux
    (byte_buf.str-as-bytes "192.0.2.7 office.local\n")
    (byte_buf.str-as-bytes "search corp.example. dev.test\n"))
    [(ResolverConfigErr _) 1]
    [(ResolverConfigOk snapshot)
      (match (policy.plan (& snapshot) "Office.LOCAL." (OnlyV4))
        [(Local addresses)
          (let
            [expected : ip.IpAddr (V4 (ip.ipv4 192 0 2 7))]
            (if (ip.ip-eq? (policy.address-ref (& addresses) 0) (& expected))
              (match (policy.plan (& snapshot) "printer" (V6ThenV4))
                [(Queries queries)
                  (let
                    [first : (& queries policy.Candidate) (policy.candidate-ref (& queries) 0)]
                    (if (and (= queries.len 2)
                             (string.eq (names.text (& first.name)) "printer.corp.example"))
                      0
                      1))]
                [_ 1])
              1))]
        [_ 1])]))
```

`net/resolver` provides the public address lookup over a prepared
`net/resolver_config` snapshot. Open a Resolver with `resolver.open`, then
borrow it exclusively for `resolver.resolve!`. Each request supplies a family
policy, an absolute monotonic millisecond deadline, and a count of permitted
fresh UDP/TCP exchanges. All candidates, families, retries, downgrades, TCP
fallbacks, and CNAME follow-ups share that work allowance and deadline. Local
answers and cache hits spend no exchanges and can use `NoTransport`.
Use the same monotonic clock for the Resolver runtime and its connected
adapter, and inject fresh entropy for every DNS exchange.

Each candidate is evaluated in family order. Results from both families must
agree on the complete CNAME chain, and a family failure discards any
provisional addresses. NXDOMAIN stops work on that candidate. An NXDOMAIN
that contradicts known addresses for the candidate returns `ServerFailure`.
The Resolver publishes cacheable DNS results after a consistent success,
`NotFound`, or `NoData` for the whole call. The yielded address set owns its
data independently of the Resolver.

Prepare reloads with the configuration provider, then pass the prepared
result to `resolver.reload!`. The Resolver increments the generation and
publishes the new snapshot under the exclusive resolver borrow and empties
the existing cache in place. A preparation error or generation overflow preserves the previous
generation and cache.

```lisp
(import stdlib.byte_buf)
(import stdlib.net.resolver)
(import stdlib.net.resolver_config as config)
(import stdlib.net.resolver_query as query)

(define (now-ms [_context : i64]) : i64 0)
(define (canceled) : bool false)

(define (main) : i64
  (match (resolver.open (config.parse-linux
           (byte_buf.str-as-bytes "192.0.2.7 printer.example\n")
           (byte_buf.str-as-bytes "")) 0)
    [(Opened state)
      (match (resolver.resolve! (&mut state) "printer.example"
               (resolver.Request (OnlyV4) 1000 0)
               (query.Runtime 0 now-ms canceled (NoTransport)))
        [(Resolved addresses) (if (= addresses.len 1) 0 1)]
        [_ 1])]
    [_ 1]))
```

The [public resolver fixture](../tests/integration/net_resolver.tl) supplies
a connected adapter and exercises multiple calls and snapshot replacement
with scripted DNS responses.

On Linux x86-64, `net/resolver_linux.open-system` reads one complete
system snapshot and pairs it with the native socket adapter. For a hermetic
lookup, pass the result of `config.from-explicit` to `resolver_linux.open`.
Explicit nameserver endpoints retain their ports. Both factories create a
resolver in the active arena. Each network exchange draws a transaction ID
from Linux `getrandom` with `GRND_NONBLOCK`. An unseeded kernel yields
`EntropyUnavailable` before the resolver opens a client socket. System reloads
read and parse both files in scratch storage and copy out the completed snapshot.
UDP receives use the advertised 1232-byte EDNS bound or
512 bytes after downgrade. A matched TC response uses TCP on the same
endpoint under the original attempt deadline.

```lisp
(import stdlib.net)
(import stdlib.net.resolver)
(import stdlib.net.resolver_linux)
(import stdlib.net_linux)

(define (lookup [state : (&mut resolver_linux.Resolver)] [name : (& str)]) : resolver.ResolveResult
  (let [now (net_linux.now-ms 0)]
    (when (< now 0) (return (resolver.ResolveFailed (ClockUnavailable))))
    (resolver_linux.resolve! state name
      (resolver.Request (V6ThenV4) (+ now 2000) 8)
      net.never-canceled)))
```

Pass a cancellation predicate for calls that can be interrupted. Reload with
`resolver_linux.reload-system!` or pass a prepared snapshot result to
`resolver_linux.reload!`. Preparation failure preserves the current cache.

`net/resolver_query.resolve` resolves one rooted policy name for A (1) or
AAAA (28) over an injected `net.NetAdapter`. Pass an absolute monotonic
millisecond deadline from the adapter's clock, a cancellation predicate
and a callback that draws a fresh unpredictable `u16` from caller-supplied
entropy. The adapter implements connected UDP delivery and TCP streams. It
binds UDP port zero to a randomized ephemeral port and delivers packets
only for the connected remote and assigned local endpoint.

Each exchange releases its private socket state and DNS packet storage on
close. An adapter receives an owned staging buffer and may retain it and
return a replacement. The resolver pools only the original allocation when
the adapter gives it back, clearing it before another exchange uses it.
The pool starts with one buffer of each kind and issues at most 16 UDP and
16 TCP buffers over the process lifetime. Returning an original makes it
available for reuse. If every slot of a kind has been issued and none is
available, the resolver closes the provisional socket and reports the
underlying socket error `ResourceExhausted`.

The resolver tries the snapshot's servers in order for up to two rounds.
EDNS downgrade and TCP fallback share the current server attempt's
deadline. Following CNAMEs starts a fresh server scan under the original
caller deadline. A result includes the original question, the terminal
wire name, each exact CNAME edge, and the endpoints and transport that
supplied the records. Positive TTL is the minimum over the address set and
chain. Negative SOA TTL belongs to the terminal, while the CNAME TTL
belongs to the alias chain. A terminal NXDOMAIN denies the terminal name.

See [the module example](net/resolver_query.tl) for the public call signature.

The in-memory example in
[`tests/integration/net_resolver_query.tl`](../tests/integration/net_resolver_query.tl)
constructs a snapshot, injects a connected transport and runs the public
API with deterministic reference packets.

`net/resolver_cache` stores validated IN/A and IN/AAAA outcomes in one
caller-owned `Cache`. Use the DNS codec's canonical wire name and question
values for keys. For a planned candidate, `wire.parse-name (names.text ...)`
converts its checked policy name to the wire representation. A positive hit
returns detached, sorted, unique addresses and the ordered CNAME targets.
The original question supplies the first edge's owner. Its name is also the
terminal when the chain is empty. Positives use the original question as their
key. Negatives use the actual terminal name. NODATA is QTYPE-specific, and
NXDOMAIN covers both address QTYPEs at that exact name.

The caller supplies the minimum validated address/CNAME TTL for a positive,
and either validated SOA TTL and MINIMUM or `NoSoa` for a negative. The cache
caps positive TTLs at 86400 seconds and negative TTLs at 3600 seconds. A zero
TTL, a negative without valid SOA, or an over-limit value returns `Uncached`.
A cacheable response replaces conflicting exact keys and opposing negatives
or positives for the same terminal address set. Stage these updates in the
resolver until the whole resolution is consistent.

Supply nonnegative monotonic milliseconds to every lookup and insertion.
Hits expire at equality, expiry saturates at the largest `i64`, and a clock
regression returns `LookupTimeError` or `InsertTimeError` before mutation.
`clear!` empties the cache and preserves the last accepted timestamp.
Recency follows successful operation order even when timestamps are equal.

Each resolver reserves 262144 bytes for its cache, including the 16-byte
array descriptor, 24 bytes of counters, 256 24-byte entries, and 255960
payload bytes. Compaction, eviction and clear reuse this allocation.
Positive payloads pack the original name, up to eight length-prefixed CNAME
targets, and up to 64 addresses of the requested type. Negatives store only the
terminal name. A full table or slab evicts the least recently used entry
after purging expired entries.

```lisp
(import stdlib.net.dns.wire)
(import stdlib.net.ip)
(import stdlib.net.resolver_cache as cache)

(define (main) : i64
  (match (wire.parse-name "www.example.")
    [(DnsNameErr _) 1]
    [(DnsNameOk name)
      (let
        [state : cache.Cache (cache.empty)]
        [question : wire.DnsQuestion (wire.DnsQuestion name 1 1)]
        [targets : (Array wire.DnsName 0) (make-array wire.DnsName 0)]
        [addresses : (Array ip.IpAddr 1) (array (V4 (ip.ipv4 192 0 2 7)))]
        (match (cache.insert-positive! (&mut state) (& question) 1000
                 (& targets) (& addresses) 30)
          [(Cached)
            (match (cache.lookup! (&mut state) (& question) 1200)
              [(PositiveHit answer) (if (= answer.addresses.len 1) 0 1)]
              [_ 1])]
          [_ 1]))]))
```

`crypto_hkdf_sha256` implements RFC 5869 Extract/Expand over HMAC-SHA-256.
Callers supply all six HKDF budgets and explicit HMAC key/message limits.
`extract` uses the absent 32-zero-byte salt; `extract-public` copies an exact
public salt into a temporary secret key; `extract-secret` borrows an exact
live secret salt. All three borrow the whole live secret IKM, including empty
values, and return a protected `HkdfSha256Prk`. `expand` borrows that reusable
PRK and exact public binary info, returning an exact-length `HkdfSha256Okm` for
0 through 8160 bytes. Both tokens point at HKDF-owned opaque cleanup storage;
close them with `close-prk` / `close-okm` or `with`. A copied storage pointer
identifies the same lifetime; closing either token invalidates every alias.
No safe byte view, generic-secret PRK constructor, serialization or formatting
is available. Crypto implementations have direct checked unsafe pointer access.
Expand streams previous block, info and one binary counter octet without a
concatenation, and preflights the complete external feed work before allocation.
For N=0 this work is zero; otherwise it is N*info_length + N + 32*(N-1).
Temporary keys, HMAC state, rolling blocks and partial output are wiped at their
cleanup boundaries. Wiped arena allocations remain retained until arena reset.
HKDF does not slow password guessing and supplies no TLS label/schedule policy.

`crypto_bcrypt_pbkdf.derive` is OpenBSD `bcrypt_pbkdf`, the passphrase KDF of
encrypted openssh-key-v1 files. It borrows a live `SecretBytes` passphrase and
public salt bytes and returns an opaque cleanup-owned `BcryptPbkdfKey` of
exactly 1 through 1024 bytes, or an error and no key. The caller's
`BcryptPbkdfPolicy` bounds passphrase, salt, rounds, output and bcrypt-hash
work (`rounds * ceil(length / 32)`) before any allocation or hashing, and a
caller callback can cancel between fixed-cost units. There is no bcrypt
password-hash or Blowfish API, and the reference S-box lookups are
secret-indexed. See [bcrypt-pbkdf](../docs/bcrypt-pbkdf.md).


On Linux x86-64, pass `(net_linux.adapter)` to `net.tcp-listener-bind`,
`net.tcp-stream-connect`, or `net.udp-bind`. For example, binding
`(net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0))` lets the kernel choose a
loopback port. Get the assigned endpoint with `net.tcp-listener-local-address!`
and pass it to the client. Keep each socket in a `with` scope and pass a
`NetLimits` value to connection, accept, and wait-capable I/O operations.
TCP, UDP and local IPC share the Linux socket syscall boundary and poll
validation. Each wait is capped at 100 ms. Retries recompute the time remaining
until the original deadline. A close revokes the token immediately. If a call
holds a lease, its last release closes the descriptor. IPC keeps pathname and
peer credential checks in its adapter.

## Backend Runtime Helper Ownership

The backend runtime plan is a compatibility boundary, not a place for new
stdlib APIs by default. The checked inventory in
`src/compiler_backend.tl` (`compiler-backend-runtime-helper-owner-id`) is the
authoritative ownership table for runtime symbols. `compiler-backend-plan-provides-id?`
rejects unclassified plan helper names, and the backend self-test also checks
the exact global-symbol allowlist emitted by the full runtime-helper assembly.

- **Core runtime:** the backend-owned allocator/arena substrate:
  `tl_alloc`, `tl_region_mark`, `tl_region_reset`, `tl_arena_make`,
  `tl_arena_make_atomic`, `tl_arena_current`, `tl_arena_set`, `tl_arena_destroy`,
  `tl_arena_poison_enable`, `tl_thread_init`, `tl_linux_clone`, and `tl_thread_entry_ptr`. These
  helpers are irreducible backend runtime because they bootstrap ordinary
  TypeLisp allocation, own the single `tl_current_arena` slot, touch
  target-specific TLS (`%fs:tl_current_arena@tpoff` on Linux and `%gs:0x28` on
  Windows), and must stay import-free and allocation-free on allocation/reclaim
  paths. Their checked OS-call inventory is Linux `mmap`/`munmap` in
  `tl_alloc`, `tl_arena_make`, `tl_arena_make_atomic`, `tl_arena_destroy`, and
  `tl_region_reset(0)`, plus the current arena make fatal-exit syscalls;
  Windows uses kernel32 `VirtualAlloc`/`VirtualFree` in the corresponding page
  acquisition/release paths, captures `GetLastError` immediately on failure,
  and delegates to the allocation-free `tl_windows_allocation_abort` runtime
  prelude reporter. Nonzero `tl_region_reset(mark)` retires overflow
  chunks on the arena root instead of releasing them immediately, and reset-all
  or destroy releases those retained chunks. Revisit this classification after
  #3290 provides an allocation-free TLS access design.
- **Core ABI / entry / primitive helpers:** `tl_memcpy` is the backend block-copy
  primitive itself and remains core until source code can express an equal or
  better overlap-safe copy primitive. `tl_memchr` is the allocation-free byte
  search primitive used by borrowed string/byte scans until source code can
  express equally efficient raw byte search. `tl_tlci_call_image_entry` is the
  raw C-ABI bridge that lets the tlci loader call a mapped `tlci_image_entry`
  address with the host callback table and writable registration record;
  `tl_tlci_call_macro_entry` reshapes the loader's seven-argument raw bridge
  call into the registered macro entry's six-argument host ABI.
  Windows `__chkstk` is required by the MSVC ABI for large stack frames. Windows
  `tl_setup_argv` and `_tl_start` are the freestanding entry bootstrap: they
  build the initial argv block from `GetCommandLineA`, clear the TEB
  current-arena slot, call `main`, and exit via `ExitProcess`.
- **Stdlib FFI wrapper dependency:** backend shims still needed by stdlib
  wrappers around OS/profile surfaces: `tl_profile_alloc_total`,
  `tl_profile_alloc_live`, `tl_profile_alloc_peak`,
  `tl_profile_alloc_reset_peak`. The accessors are simple global reads/writes,
  but their counters are maintained inside the backend allocator core, so the
  accessor boundary travels with that allocator ownership for now.
- **Stdlib TypeLisp migration target:** compatibility runtime helpers whose
  preferred long-term owner is TypeLisp stdlib code or a narrower stdlib FFI
  boundary: `tl_substring`, `tl_string_concat`, `tl_string_concat3`,
  `tl_string_concat4`, `tl_string_concat5`, `tl_int_to_string`,
  `tl_atomic_i64_load_ptr`, `tl_atomic_i64_store_ptr`,
  `tl_atomic_i64_add_ptr`, `tl_atomic_i64_fetch_add_ptr`,
  `tl_atomic_i64_cas_ptr`, `tl_atomic_i32_load_ptr`,
  `tl_atomic_i32_store_ptr`, `tl_atomic_i32_add_ptr`,
  `tl_atomic_i32_fetch_add_ptr`, and `tl_atomic_i32_cas_ptr`. The string
  construction helpers are already exported from TypeLisp by #3291 while the
  runtime-plan names remain recognized for compatibility call-site tracking.
  Every raw atomic pointer helper is an unsafe declaration: callers must prove
  live, correctly aligned and initialized storage of the named width, retain it
  for the complete call, and permit every concurrent access. Their existing
  sequentially consistent ordering and exported machine ABI are unchanged;
  `stdlib.atomic` remains the safe owning-buffer interface.
  Atomic helper migration is tracked by #3292 now that #3289 supplies the
  underlying atomic memory-operation intrinsics. String equality, string
  parsing, and string hashing are implemented by TypeLisp stdlib code in
  `string.tl` and `hash.tl`. Bounds/division/shift/general/OOM abort handlers,
  file/IO/process/fs helpers, primary env implementations, random seed,
  profile time, and CPU feature helpers have moved to TypeLisp
  stdlib/runtime-prelude exports or direct platform bindings; only the env
  compatibility aliases below remain recognized by the plan table.
- **Compatibility alias:** legacy env spellings recognized by the runtime-plan
  ownership table: `tl_env_var_exists`, `tl_env_var_value`,
  `path-separator`. Their backend emitters are empty because
  `stdlib/env.tl` owns environment lookup in TypeLisp (#2142 follow-up), and
  source builds use the `env.tl` wrappers directly.
- **Deprecated/delete candidate:** no current runtime-plan symbols are in this
  category. Add symbols here only with a linked removal owner.

The broader runtime-core boundary tracker is #1897. New stdlib features should
prefer TypeLisp implementations or focused stdlib FFI wrappers; new backend
helpers need an explicit ownership entry and a focused migration or retention
issue when they are not core runtime.

## Arena Allocation Policy

The stdlib does not own an allocator API. Stdlib functions allocate only by
calling compiler/runtime primitives or stdlib wrappers such as `substring`,
`string-append`, `read-file`, `int->string`, and aggregate constructors. Those
allocations use the active arena: the default program-lifetime arena outside
any scoped arena, or the innermost scoped arena inside `(with-arena ...)`. The
arena model uses the term "scoped arena" for this behavior. Stdlib policy tests
use `(with-arena ...)` as the executable witness for active-arena semantics.

Use four standard scratch patterns:

- **Temporary scratch only:** put phase-local work in `(with-arena scratch ...)`
  and return only scalars or values allocated outside the scoped arena. This is
  the preferred safe path and uses no `stdlib/arena.tl` unsafe helpers.
- **Clone one result out:** allocate a reusable first-class arena with
  `arena.make`, then wrap each transient build in `(with-escape scratch ...)`.
  Supported body results are cloned into the enclosing active arena before the
  scratch arena is rewound.
- **One-shot clone-out:** use `(with-scratch body ...)` when a supported result
  should be cloned out of a fresh scratch arena and the caller does not need to
  reuse the arena handle.
- **Keep results in a first-class arena:** allocate or receive a typed `Arena`
  and wrap the build in `(in-arena arena ...)`. The result remains owned by that
  first-class arena.
- **Safe ordinary arena invalidation:** import `stdlib.arena`, record a phase
  token with `arena.phase`, allocate phase-local values through
  `(in-arena owner ...)`, then call `arena.rewind-safe!` when the checker can
  prove every value from that phase is dead. `arena.destroy-safe!` consumes a
  direct local owner or branded local aggregate owner place and invalidates all
  current-function values carrying its brand.
- **Manual unsafe arena:** import `stdlib.arena` and call `arena.set!`,
  `arena.rewind`, or `arena.destroy` only inside `(unsafe ...)` when the caller
  can prove every invalidated heap handle is dead. Prefer the safe patterns
  above for normal tool code.

Written reference and arena lifetime syntax exists, and stdlib APIs migrate
non-consuming text inputs to borrowed `(& lifetime str)` signatures as the
borrowed `str` frontend and string API work lands (#1453/#1454/#1082). The checker
conservatively tags aggregate results from stdlib calls made inside a scoped
arena as arena-owned, which prevents those values from escaping the scope. The
v1 `String`/`str` contract in `SPEC.md` classifies which future signatures
should take borrowed text and which should return owned active-arena strings.
`SPEC.md` also reserves the binary-storage family: `stdlib/byte_buf.tl` exposes
owned `ByteBuf` helpers for mutable binary data plus borrowed `bytes` views over
strings, buffers, and byte sub-slices, while `stdlib/byte_buf_core.tl` keeps a
narrow append-builder surface for hot internal code. `TextBuf` remains an
append/render text builder, while generated vectors expose native typed
`Slice T` views; neither is the raw byte-slice contract.
The `string_caller_result.tl`, `io_caller_result.tl`, and
`process_borrowed.tl` companion modules expose lifetime-preserving shapes.
`io_caller_result.tl` is an explicit binary-to-text materialization boundary;
borrowed process runtime wrappers likewise copy at their owned boundary.

AES/GCM volatile cleanup covers explicit secret owners and named scratch.
A shared best-effort stack scrub reclaims retired arithmetic/setup frames after
public AES operations and the complete tree after GCM key setup, seal or open,
including authentication failure. Public single-block calls pay approximately
405 Ir (4.25% AES-128 / 3.10% AES-256); composed stdlib modes use one tree scrub
per operation. This is not an erasure guarantee: compiler spills still occur at
default release opt2, and registers/caches/dumps remain excluded. There is no
timing/side-channel certification. The [fixture review](../tests/fixtures/crypto-aes/stack-scrub-review.md)
records the remaining conditional key-recovery exposure and boundary checks.

| Functions | Allocation behavior |
|-----------|---------------------|
| `string_utf8.decode-at`, `decode-before`, `iterator`, `next`, `next-back`, `validate`, `count`, `boundary-at`, `slice-range`, `encode` | Checked Unicode scalar mechanics over borrowed byte strings, without allocation or replacement. Iterator errors are yielded once before stable exhaustion. Count/boundary/scalar-range checks validate the complete input. Encoding writes shortest-form UTF-8 into caller-provided mutable bytes and leaves them unchanged on invalid scalar or insufficient space. Ordinary `String`/`char` operations remain byte-oriented; runtime byte strings need not be valid UTF-8. |
| `string_utf8.slice` | Checks a half-open scalar-index range and returns an owner-borrowed `str` without copying its bytes. Like `string.substring-view`, it allocates a two-word header in the runtime's process-lifetime view arena; use `slice-range` to compute the same checked byte bounds without that allocation. |
| `string.is-char-whitespace`, `string.char-eq`, `string.index-of-byte`, `string.contains`, `string.contains-char`, `string.is-string-prefix-at` | Non-allocating string/char inspection; text parameters are borrowed `str` inputs. |
| `string.append`, `string.concat`, `string.copy`, `string.substring`, `string.slice`, `string.concat-all` | Copying string helpers allocate fresh active-arena `String` storage and copy bytes from borrowed `str` inputs. Owned `String` places auto-borrow at call sites, and stdlib code that already has `(& r str)` values calls the same public helpers directly. `string.concat-all` accepts a borrowed native `Slice String`; long `str-cat` expansions pass a live-prefix Slice over one compiler-private packed buffer. |
| `local_ipc.connect` | Allocates one private connection state cell in the active arena, including on failure; for a valid endpoint also one copy of the endpoint name, and for a connected handle one `transfer-max`-byte transfer array; nothing per retry. The connection must stay inside that arena (the checker enforces it for `with-arena`; `arena.destroy-safe!` does not yet invalidate `with`-bound owners, #7944). `close!`, the primitive and wait-capable reads and writes, the whole-buffer helpers and every accessor are non-allocating. |
| `ssh_agent.*` | Selects a caller-supplied Unix socket or local Windows pipe address. The caller opens checked local IPC with its path and peer policy, then `ssh_agent.open` borrows that client connection exclusively until close or cleanup. Enumeration retains bounded canonical public keys with their checked verifier state and discards comments. Ed25519, RSA-SHA2-256 and RSA-SHA2-512 signatures are verified against the exact preimage before admission. A call buffers at most one bounded request or response body at a time in the active arena. Transient frames containing preimages, comments or signatures are wiped. |
| `local_ipc_linux.adapter` | Allocates the closure that carries its pathname policy in the active arena; keep the adapter inside that arena. Every adapter operation (connect attempts and retries, peer query, reads, writes, readiness waits, pauses and close) is non-allocating: native structures live on the stack and connected descriptors in a fixed process-wide table of `slot-capacity` slots. |
| `local_ipc_slots.make-table` | Allocates one table of `slot-capacity` slots of words in the active arena; each host adapter makes its table once for the process lifetime. Every other slot operation is non-allocating. |
| `local_ipc_windows.adapter` | Allocates its two closures and one busy-name cell (an ownership word and 260 UTF-16 units) in the active arena; keep the adapter inside that arena. Each connected pipe also takes one OS allocation (`VirtualAlloc`) holding its `OVERLAPPED` and a `transfer-max`-byte staging area, released by close once any pending operation's completion is observed and otherwise kept for the process lifetime. Every other adapter operation is non-allocating: handles live in a fixed process-wide table of `slot-capacity` slots. |
| `int->string` | Allocates fresh active-arena `String` storage, writes decimal bytes directly, and returns the zero, positive, negative, and signed edge-case spelling without calling the legacy runtime helper. Project callers should import the stdlib helper instead of relying on an unimported compiler default. |
| `format.args` | Parses the same literal plan once and returns a structural, borrow-checked Arguments package containing one capture-free renderer plus shared anchors. Supplied and captured expressions are evaluated exactly once; replay does not move caller-owned lvalues, nested Arguments replay directly, and lifetime checking prevents a package from escaping any borrowed source. Construction allocates only aggregate package storage, never the final rendered text. |
| `format.format` | Parses a deterministic literal plan and binds every selected value/count once. Display uses the shared decimal/radix/fixed/exponent converters and canonical owner hooks. Primitive `?`/`x?`/`X?` reuse those integer, exact-float, exponent-normalization, pointer, and byte-escape cores; quoted text ignores outer options and retained Arguments replay their stored plan. Nominal Debug uses the canonical owner's `debug` or `debug-<NominalName>` hook. Each rendered scalar piece and any changed option-layout piece allocate exact active-arena Strings; finite floats additionally use the documented bignum scratch storage before final layout. Materializing the full result allocates its final String. |
| `format.write!`, `format.writeln!`, `io.print`, `io.println`, `io.eprint`, `io.eprintln` | Reuse the same literal scanner, selection rules, Display/Debug options, conversions, and canonical owner hooks, and send each plan piece through one `Formatter` callback instead of materializing the final combined String. Stateful writer cells are registered behind generation-checked scalar capabilities; their raw address adapters require `unsafe`, while the safe first-class callback rejects forged, stale, wrong-writer, reentrant, and concurrent tokens. Retained Arguments under any outer Debug mode replay directly and ignore those outer options. Newline variants append exactly one newline after a successful body, and accept no template at all (`(io.println)`, `(io.eprintln)`, `(format.writeln! writer)`) to write exactly one LF through the same sink and error path; writer calls return `FormatOk` or the first `FormatErr status` and skip later pieces after failure. The optional exact `format-write` / `format-write-<NominalName>` owner hook handles default Display only; Debug never reuses it or `to-string`. `print-format` is a migration alias for `print`. |
| `format.debug-child!`, `format.debug-list`, `format.debug-tuple`, `format.debug-variant`, `format.debug-struct`, `format.debug-map`, `format.debug-set` | Compose Debug through the owner hook's `(&mut Formatter)` and supplied `DebugContext`. Builders control separators and pretty indentation, borrow the Formatter exclusively, and consume themselves at finish. Each child shares the options and consumes one unit of the 64-level root budget. |
| `(import (stdlib.debug.derive T) as registration)` | Registers structural Debug writers for the canonical root type and its reachable children. Use `{:?}` or `{:#?}` with the value through the usual format APIs. An applicable owner hook takes precedence. Writers share the supplied depth budget and borrow children without moving them. The root must support a shared borrow. For a local `v` of type `(Box (& a i64))` or `(Array (&mut a i64) 1)`, both `(format.format "{:?}" v)` and the receiver `(& v)` in a handwritten `registration.debug-root` call produce E0200. A local array of shared references and a box of shared references projected from a lifetime-parameterized struct are supported receiver places. |
| `{:?}` / `{:#?}` on generated `hashmap.Map` and `set.Set` | Generated on demand: at a collection type's first Debug use (a `{:?}` site or a derive registration that reaches it), `stdlib.format.debug-unordered!` renders it from the generated module's own `len`, `next-occupied` and `slots`, so a generated module carries no Debug code. Rendering requires every key/value type to have safe Debug (a primitive, a safe owner hook, or a safe derive registration); otherwise formatting reports missing Debug. The rendering runtime lives in `stdlib.format`, with its format-free byte ordering in `stdlib.debug_unordered`, which a generated module imports only when `stdlib.format` is loaded, so a program that never loads `stdlib.format` pays nothing for Map/Set Debug. Each occupied key/value is rendered once through shared borrows with the entry child context, then records are emitted ordered by their rendered bytes (map: key, then value) for the active mode, so equal contents print identically regardless of capacity or insertion/removal history. It allocates one owned fragment per key/value plus O(n) i64 index scratch; the sort never clones fragments. Child-hook side-effect order is unspecified; the first child-hook error is returned before any output. |
| `string.trim-left`, `string.trim-right`, `string.trim` | Borrow the input text and return fresh `String` storage from `substring`, allocated in the active arena. |
| `string.replace` | Compatibility wrapper: returns fresh `String` storage from `substring`/`string-append` when a replacement is made; returns the caller-provided `s` when `old` is not present. `string_caller_result.tl` exposes the `string-replace-result` caller-result shape that preserves the no-match borrow until explicit materialization. |
| `read-file`, `try-read-file` | `read-file` returns an active-arena `ByteBuf`. The recoverable form returns `OkIoBytes ByteBuf` when the path is readable, or `ErrIoBytes` for empty paths, expected absence, permission failures, interrupted reads, and target status-code failures. Text consumers call `byte_buf.to-string` explicitly. |
| `write-file`, `try-write-file`, `write-file-status` | Take a borrowed `bytes` view and write it without a text-shaped intermediate. The recoverable form returns `OkIoUnit` on success or `ErrIoUnit` for empty paths, missing parents, permission failures, interrupted writes, and target status-code failures. |
| `try-file-exists?` | Returns `OkIoBool` for existing or expected missing paths; empty paths and hard probe failures return `ErrIoBool`. |
| `try-append-file` | Appends a borrowed `bytes` view through the recoverable stdlib status helper. It preserves existing contents, creates missing files, allocates no concatenated temporary, and uses best-effort host append semantics rather than truncating or rewriting the whole file. |
| `file-open`, `file-close` | `file-open` returns `ResultIoFile` with an opaque stdlib-managed `FileHandle` for `OpenRead`, `OpenWriteTruncate`, `OpenWriteAppend`, and exclusive `OpenWriteCreateNew` on Linux and Windows. The stdlib copies the path into active-arena storage for the host call and tracks handle state in a process-global table. Create-new never opens an existing path. `FileHandle` is sealed and move-only: only `stdlib.io` can construct it or see its generation-checked token. `file-close` consumes the handle, releases the slot after one host close attempt and reports any host failure. A handle whose file is no longer open returns `IoUnsupported`. |
| `file-read-chunk`, `file-read-bytes`, `file-read-eof?` | `file-read-chunk` reads up to the requested byte count from a borrowed read-mode `(& FileHandle)` and returns `ResultIoRead` with an active-arena `ByteBuf` plus the sticky EOF flag. For a valid read-mode handle, a positive request allocates its full byte count before host I/O; a short read or host error does not reclaim that storage. Repeated readers should use the [bounded scratch pattern](#streaming-file-read-allocation). Negative counts return `IoInvalidPath`; write-only handles and handles whose file is no longer open return `IoUnsupported`. The accessors are non-allocating field reads on `FileRead`. |
| `file-write`, `file-write-handle-status`, `file-flush` | `file-write` writes a borrowed `bytes` view through a borrowed write-mode handle, retrying host short writes until complete or an error is reported. `file-write-handle-status` returns the same outcome as a host status code. `file-flush` calls `fsync` on Linux and `FlushFileBuffers` on Windows. Read-only handles and handles whose file is no longer open return `IoUnsupported`. Flushing a file does not flush its containing directory. |
| `read-file-or` | Returns a successful `ByteBuf` or the caller-provided `ByteBuf` fallback for every structured error. `io_caller_result.tl` provides an explicitly textual result shape for callers that deliberately materialize file bytes as `String`. |
| `append-file` | Panic-on-error borrowed-`bytes` wrapper over `try-append-file`; preserves existing contents and creates missing files through host append mode. |
| `file-nonempty?` | Convenience wrapper over `try-read-file`; allocates a temporary active-arena `ByteBuf` only when the path exists. |
| `stdin-read-line`, `stdin-read-bytes` | Return `StdinRead` aggregates containing an active-arena `ByteBuf` plus the post-read sticky EOF state. `stdin-read-buffer` accesses the owned bytes; text parsing requires explicit `byte_buf.to-string`. |
| `stdin-at-eof?`, `stdin-read-buffer`, `stdin-read-eof?`, `stdout-write`, `stderr-write`, `stdout-flush` | Non-allocating borrowed-byte wrappers/accessors around stdlib FFI stdio helpers and `StdinRead` values. The higher-level format macros are described separately above. |
| `stdout-write-line`, `stderr-write-line` | Write a borrowed `bytes` view followed by the static newline byte; they do not materialize a newline-appended `String`. |
| `get`, `set!`, `unset!`, `path-list`, `path-list-vec`, `path-split`, `path-split-vec`, `path-join`, `path-join-vec` | Lookup/mutation names and values, split inputs, and explicit join separators are borrowed `str` inputs. Environment values and split/join results allocate fresh active-arena Strings and either vector backing arrays or compatibility list spines when runtime values are read or string pieces are created; missing variables return explicit `EnvNo*` options. Linux `set!`/`unset!` retain replacement entry/array storage in a process-lifetime arena so later lookups and child `execve` calls remain valid; Windows mutation uses kernel32-owned process storage. |
| `fs_rooted_windows.open-root`, `create-directory`, `create-file`, `finish!` | Each acquisition allocates its handle state in the active arena. Successful name conversion also allocates one counted UTF-16 buffer. Write, flush and close use the live handle and borrowed payload. |
| `fs_rooted.open-root`, `create-directory`, `create-file`, `finish!` | The portable owner wraps the native owner directly. Acquisition allocates native state and copies an admitted path or name in the active arena. File completion borrows its payload and uses the native leaf's write, mode, flush and close operations. |
| `path-join`, `path-join-owned-pair`, `path-join-many`, `dirname`, `basename`, `extension`, `path-absolute?`, `path-normalize`, `path-safe-relative?`, `try-current-dir`, `try-mkdir`, `try-mkdir-if-missing`, `try-remove-file`, `try-remove-dir`, `try-rename`, `try-atomic-replace`, `file-lock-acquire`, `file-lock-release`, `try-read-dir`, `try-read-dir-vec`, `try-file-kind`, `try-file-metadata`, `try-create-temp-dir`, `try-create-temp-dir-in` | Path joins allocate active-arena Strings when a separator is inserted or duplicate separator is removed. `path-join` remains the two-argument borrowed function; `path-join-owned-pair` accepts two owned `String` segments and delegates to it; `path-join-many` is the variadic macro alias for owned `String` segments, expanding zero segments to `""`, one segment to that segment, and two or more segments to pairwise joins that delegate to `path-join`. `dirname`/`basename`/`extension` are pure separator-agnostic string helpers (no allocation beyond the returned substring; `extension` operates on the basename and treats a leading-dot name as extensionless). `path-absolute?` is non-allocating and treats `/...`, `\\...`, `C:/...`, and `C:\\...` as absolute/rooted while leaving drive-relative `C:...` non-absolute. `path-normalize` is lexical only: it accepts `/` and `\\`, collapses repeated separators, removes `.`, resolves `..` against normal segments with a `StringVec` stack, preserves relative leading `..`, preserves roots and drive roots, renders `/` as the stable separator on every host, and returns `"."` for empty relative paths. `path-safe-relative?` allocates through normalization and returns true only for non-empty relative suffixes that remain below a caller-chosen root after lexical normalization; it rejects rooted, drive-qualified, empty/`.` and leading-parent paths. `try-current-dir` returns the host-reported cwd as an owned active-arena `String` on Linux and Windows through stdlib FFI, without symlink canonicalization. Recoverable filesystem helpers map host/runtime status codes into `IoError`; `try-file-kind` returns `FsFileRegular`, `FsFileDirectory`, or `FsFileOther` on Linux and Windows. `try-file-metadata` returns `FsMetadata` with coarse kind and regular-file byte size on Linux and Windows; directory and other node sizes are zero in this first slice. `try-mkdir` works on Linux and Windows, and `try-mkdir-if-missing` treats an already-existing path as success. `try-atomic-replace` uses `rename(2)` on Linux and `FileRenameInfoEx` with POSIX semantics on Windows. Windows paths use the current file-API codepage and wide conversion uses a scoped scratch arena. Readers that share delete access keep reading the old file after replacement. The error-87 fallback uses `MoveFileExW` and can fail if the destination is open. Callers own file-data flushes, and atomic visibility does not guarantee directory-entry durability. Advisory file locks block across processes, release automatically when a process exits, and require a stable coordination path that callers do not unlink. `try-read-dir` and `try-read-dir-vec` return entry names only in a `StringVec`, filter `.` and `..`, preserve host directory order without promising stable sorting, and allocate returned storage and entry strings in the active arena; Linux reads directories directly through syscalls, while Windows uses kernel32 `FindFirstFileW`/`FindNextFileW`. Linux temp directories are created under `$TMPDIR` or `/tmp` with process-id and retry suffixes. Windows temp directories are created under `%TEMP%`, `%TMP%`, or `.` with process-id and retry suffixes. `try-create-temp-dir-in` creates the same kind of directory under a caller-chosen existing root, for scratch space that must share the root's filesystem, such as an output staged for `try-atomic-replace`. |
| `ffi.c-bytes-*`, `ffi.cbytes`, `ffi.c-string-*`, `ffi.cstr` helpers | `ffi.c-bytes-required-bytes`, `ffi.c-bytes-interior-nul?`, and `ffi.c-bytes-copy!` inspect or copy borrowed `(& r bytes)` into caller-owned `(MutPtr u8)` storage without allocating. `ffi.c-bytes-copy!` (unsafe, like every helper that takes a raw pointer) validates interior NUL bytes and capacity before writing, counts a null `dst` as zero capacity, appends the trailing NUL on success, and leaves raw-pointer validity/lifetime with the caller. `ffi.c-bytes-copy-bytes!` and `ffi.c-string-copy-bytes!` trap before writing when `n < 0` or `n` exceeds the byte length. `ffi.c-bytes-alloc` and `ffi.cbytes` allocate a NUL-terminated byte buffer in the active arena and keep the returned `(Ptr u8)` valid only until the owning arena is rewound, reset, or destroyed. On interior NUL input, `ffi.c-bytes-alloc` / `ffi.c-string-alloc` return null, while `ffi.cbytes` / `ffi.cstr` trap with `ffi: interior NUL byte in C string`. The `ffi.c-string-*` and `ffi.cstr` compatibility wrappers borrow `String` inputs as bytes and delegate to the same implementation. |
| `hash-*` helpers | Deterministic, non-cryptographic hash and key equality helpers are non-allocating; string hash/equality helpers borrow text inputs. Hashes are stable bucket hints only; collection users must still compare colliding candidate keys with the matching equality predicate. |
| `math.tl` helpers | Pure scalar arithmetic/comparison and IEEE-754 helpers are non-allocating and import no runtime or platform externs. Typed bit reinterpretation preserves every `f64`/`f32` bit, classification distinguishes finite/infinity/NaN/normal/subnormal/signed zero, copy-sign preserves zero and NaN signs, and `f64-scalbn` / `f32-scalbn` scale across normal/subnormal/overflow boundaries. `f64-sqrt`, `f32-sqrt`, and the type-preserving one-evaluation `sqrt` macro lower directly to scalar SSE2. `f64-mul-add`, `f32-mul-add`, and the one-evaluation `mul-add` macro return the IEEE 754 fused multiply-add (one rounding, ties to even, gradual underflow, signed infinities on overflow, NaN for NaN operands, infinity times zero and opposite infinities) through exact integer arithmetic; no target substitutes multiply-then-add. `f64-floor`/`f64-ceil`/`f64-trunc`/`f64-round` and their `f32-` forms round to an integral value of the same type down, up, toward zero, and to nearest with ties away from zero (C `round`); a zero result keeps the input's sign (`f64-ceil` of -0.5 is -0.0), NaNs keep their sign and payload, infinities and values of magnitude at least 2^52 (`f64`) or 2^23 (`f32`) are returned unchanged, and the result bits are identical on every target because the rounding is integer arithmetic on the IEEE bits under the scalar SSE2 baseline. `f64-exp`/`f32-exp` and `f64-log`/`f32-log`, plus the one-evaluation `exp`/`log` macros, provide deterministic table/polynomial natural exponentials and logarithms within one ULP. Lookup constants live in per-field static integer arrays shared by the scalar routines, with exact payloads and unchanged arithmetic order. These paths have no allocation, runtime call, libm, or CRT dependency. The `abs` macro covers typed `f64` and `f32` expressions; `i64` uses `math.i64-abs`/`math.i64-abs-or` for explicit signed-min behavior. Remaining transcendental functions land as separate freestanding slices. |
| Fixed-array core forms | Import-free `make-array` initializes a fixed `(Array T N)` without heap allocation, `length` / `array-length` lower to constant `N`, `array-ref` performs a checked read/place projection, and element mutation uses `set!` on that place. Growable collections use generated vectors; compiler-private dynamic buffers retain their internal intrinsics. |
| Scalar `(hashmap K V)` module helpers in `hashmap.tl` | Map construction, growth, resize, and rehash allocate backing slot arrays in the active arena. `insert!`, `insert-or-update!`, `insert-if-absent!`, `remove!`, `remove-borrowed!`, and `entry-or-insert!` macros evaluate their arguments once and update `Map` through explicit `&mut` helpers. Lookup, containment, len/capacity/deleted accessors, and bucket-order cursor helpers are non-allocating aside from caller-provided owned keys or fallback values. String-key borrowed lookup/removal variants inspect borrowed key text without copying it. `get-value-borrowed` returns a lifetime-parameterized lookup whose found branch borrows the map-owned value; mutating, removing, or growing the map while that result is live is rejected by the checker. Mutable-entry helpers borrow the backing table uniquely and update existing entries in place; another mutable entry, a value borrow, or any structural mutation is rejected while the entry is live. Missing mutable entries are explicit no-ops. |
| `(set T)` generated modules in `set.tl` | Set constructors, `insert!`, `remove!`, growth, resize, and rehash allocate/mutate the backing open-addressed table through the same active-arena policy as `hashmap.tl`. Public bang mutators take a storage place and expand to explicit `&mut` `*-ref!` calls. Duplicate inserts keep `len` unchanged. Lookup, containment, len/capacity accessors, and bucket-order cursor helpers take `&` and are non-allocating aside from caller-provided owned keys. String-key borrowed contains/remove variants inspect borrowed key text without copying it. Any other key type hashes and compares through the `(hash.hash T)`/`(eq.eq T)` adapters on shared borrows, so a nominal key uses its owner's `hash-<kebab-name>`/`eq-<kebab-name>` hooks; its `contains-borrowed?`/`remove-borrowed!` variants take `(& T)`. |
| `(soa T)` generated modules in `soa.tl` | `new`, `with-capacity`, `push!`, and `extend-from-slice!` allocate one generated core vector per field in the active arena; growth goes through each field vector, after `checked_size` proves the new record count and its total field bytes are representable. `get`, `set!`, `len`, the per-field `<field>-view`/`<field>-view-mut` accessors, and `views`/`views-mut` are non-allocating; each view borrows the `Soa` owner, so growth and record writes are rejected while it is live, while `views-mut` borrows every field disjointly at once. `get` and `set!` trap on an out-of-range index before touching any field. `copy-to-slice!` writes into a caller-owned AoS Slice and traps unless its length equals `len`. |
| `(vector T)` generated modules in `vector.tl` | Vector constructors, growth, `push`, map helpers, `from-slice`, and `push-owned` for cleanup-owning elements allocate compiler-private dynamic backing storage in the active arena. `view` and `view-mut` are non-allocating native `Slice T` views over only the live prefix; their owner borrow rejects vector growth or aliasing while the view is live. Native `slice-view` / `slice-mut-view`, range-disjoint `slice-split-at` / `slice-split-at-mut`, `array-length`, `array-ref`, and array-element place assignment provide sub-slicing, traversal, and mutation. A split mutable view keeps the vector owner borrowed while either half is live. Cleanup-owning specializations store only constructed values, track slot liveness, clean replaced values in `set`, make `IntoNext.Item` own its payload, and drain still-live unvisited slots if consuming iteration is abandoned; clone-dependent helpers are omitted. `map*` traverses borrowed `Vec` values and returns fresh owned vectors. `iterator` retains a shared vector borrow in `Iter source`; `next` is non-allocating and yields `IterNext.Item (& source T)` or stable `Done`, so moving or mutating the vector is rejected while iterator state or an item is live. `iterator-mut` retains an exclusive vector borrow in `IterMut source`; `next-mut` yields `IterMutNext.Item (&mut source T)` or stable `Done`, so a yielded item must be dead before the next call. `String` elements retain the language's immutable-text rule and yield `(& source str)` from element-borrowing iterators, while `view` retains the sized `String` element type. `set` and `reverse!` mutate through `&mut`; `get`, `last`, `len`, `capacity`, `is-empty?`, `contains?`, and `fold*` are non-allocating aside from caller-provided fallback/value/function storage. |
| `compiler-dense-list-operations` in `dense_list.tl` | The declaration macro itself runs at compile time. Generated `with-capacity`, `new`, and doubling `grow` allocate private dynamic backing storage in the active arena; `get`, `len`, `empty?`, `copy-range`, `push` without growth, and `append-from` without growth are otherwise non-allocating. Shared-zero policy reuses one process-lifetime empty backing value until the first push. |
| `(vec T)` generated `sort!` helpers and `string-less*` comparators in `sort.tl` | Stable hybrid merge-sort helpers extend the matching generated `(vector T)` module and mutate its live prefix through a mutable reference. Inputs of at most 16 elements use allocation-free insertion sort. Larger inputs allocate one `len`-element scratch array in the active arena, sort 16-element insertion runs, and merge them bottom-up in O(n log n) worst-case time. Scalar instantiations compare values directly with `<`; String and aggregate instantiations use the caller-supplied less-than function. Both paths preserve the relative order of equal elements. |
| `range`, `range-inclusive`, and canonical `into-*` helpers in `iterator.tl` | `range` constructs a half-open scalar iterable over `[start, end)`, and `range-inclusive` constructs an inclusive scalar iterable over `[start, end]` without computing `end + 1`. `into-iterator`/`into-next` implement the canonical owned protocol selected by scalar `for`; a single unannotated `for` clause over an owned range counts through its fields in place without them. Iterator construction and stepping are non-allocating, and exhaustion is stable. |
| `(sync.channel T)` in `sync.tl` | Creates a bounded ring in runtime-owned OS memory, with three semaphores. `send` and `recv` borrow a channel authority and move payloads without allocating TypeLisp heap storage. An arena-backed payload keeps its original owner. `close` discards queued values, revokes the issued authorities, and frees the ring and semaphore handles after active operations finish. |
| `(sync.mutex T)` generated module in `sync.tl` | Creation moves one sendable payload into an aligned slot in runtime-owned memory and registers the cell and its semaphore under the payload family. `Mutex` and `Guard` have opaque fields. `share` issues a second checked handle. `lock` acquires a lease before waiting, and `unlock` releases it after posting the semaphore. Guarded `replace!` moves in a replacement and returns the previous value. The i64 module also provides `get`, `set!` and `add!`. `close` refuses while a lock attempt or guard holds a lease. On success it revokes all aliases and frees the cell and semaphore. Dropping an individual handle revokes its authority. |
| `byte_buf.tl` helpers | `ByteBuf` construction, copy-in, reserve, growth, and copy-out allocate in the active arena. `byte_buf.ref`, `byte_buf.get`, length/capacity inspection, clear, and in-place set are non-allocating. `byte_buf.as-bytes`, `byte_buf.as-mut-bytes`, `byte_buf.str-as-bytes`, `bytes-slice-view`, and `bytes-mut-slice-view` return fixed-length borrowed views; mutable views are exclusive and can update existing bytes without growing the owner. `byte_buf.bytes-to-string` and the `from-bytes*`/`append-bytes*` helpers are explicit copy boundaries; public binary APIs do not expose private dynamic buffers. |
| `byte-buf-builder-*` helpers in `byte_buf_core.tl` | `ByteBufBuilder` construction, reserve, growth, append from private dynamic-buffer storage or strings, and finish/copy boundaries allocate in the active arena. Length/capacity inspection is non-allocating, and `byte-buf-builder-push` mutates the existing builder through `&mut` unless growth replaces its backing storage. The module is an internal compiler/runtime core and spells that storage `__tl_dyn-array`; it intentionally omits borrowed `bytes` views and in-place indexed mutation. |
| `push-*!`, `set-*!`, and `read-*` helpers in `byte_le.tl` | `push-u16!`, `push-u32!`, and `push-u64!` append through `byte_buf_core.byte-buf-builder-push` and allocate only when the builder grows in the active arena. `set-*!` overwrites existing private dynamic-buffer bytes in place and `read-*` decodes them; neither allocates, and both use ordinary bounds-checked indexing. |
| `ByteReader` helpers in `byte_reader.tl` | `new` shares the caller's private dynamic-buffer storage without copying it. Reads, `consume!`, `skip!`, and `fail!` only update the reader's scalar cursor, work counter, and first-failure record; the reader's own failure messages are static strings, so nothing allocates. |
| `leb128.tl` | `decode-unsigned`, `decode-signed`, `unsigned-size`, and `signed-size` read the caller's private dynamic-buffer bytes or a scalar and allocate nothing. `push-unsigned!` and `push-signed!` append the minimal encoding through `byte_buf_core.byte-buf-builder-push` and allocate only when the builder grows in the active arena. |
| `asn1_der.tl`, `x509_time.tl` | DER validation and Gregorian conversion allocate no payload storage, using fixed stack arrays and scalar limits. Borrowed ranges keep the original owner alive. |
| `pem.tl`, `x509.tl` | Validated budgets bound active-arena payload/decoded buffers and metadata vectors before growth. Successful certificates own one exact DER copy; range views borrow it without copying. Errors expose no partial result, though internal arena allocations live until their arena is reset. |
| `x509_path.tl` | Path search state is a fixed 32-slot index array and 256 duplicate flags; candidate lookups and policy checks borrow certificate bytes without copying. More than `Limits.max-peers` peers (default 32, hard cap 256) fail before any work; duplicate detection compares each peer pair once. Each tried issuer candidate (at most `Limits.max-candidates`, default 64, hard cap 4096) parses at most one RSA or P-256 public key and runs at most one signature verification, so a search runs at most `max-candidates` verifications; each complete path then gets the remaining checks, at most `max-candidates` × (`max-depth` + 1) certificate checks in all. Success allocates one index vector of at most `max-depth` entries; anchor-error reasons copy the anchor's source label. |
| `x509.tl` service identity | Accepted DNS references own a bounded canonical String, constructed through a buffer of at most 253 bytes. The owned String retains normal arena lifetime and move checks; no raw pointer is exported or dereferenced by identity matching. IP construction and the fixed-capacity 64-element reference list allocate nothing. Reference validation occurs once before SAN traversal; validation and matching allocate nothing, with at most SAN-count × reference-count × 253 byte comparisons plus bounded reference/SAN validation. No attacker-sized lowercase strings are built. |
| `base64.tl` | Every planner and codec takes a nonnegative `max-output-bytes` as its last argument and rejects excess output before allocation or mutation. `encoded-length-count`, `encoded-length`, and `decoded-length` use checked scalar arithmetic without allocating; decoding rejects oversized input lengths before scanning, then validates canonical syntax and the exact output limit. `encode` and `decode` allocate one exact active-arena `ByteBuf`. `encode-into` and `decode-into` allocate nothing: after validating limits, syntax, destination capacity, and non-overlap, they write from offset zero into caller-owned backing storage. Every failure preserves its length and physical bytes. |
| `compress/deflate.tl` | `decoder-new` validates limits and initial work before initializing fixed inline tables and allocating at most 32 KiB of history backing bytes in the active arena. `step!` and `decoder-reset!` allocate nothing and retain no chunk borrow; they reuse that workspace across blocks, suspensions and members. `decode` uses the same engine and grows its output only within the caller's bound. Retired geometric backing arrays and the decoder's history backing remain in the owning arena until it is dropped; the retired arrays' combined capacity is less than three times `max-output`. |
| `compress/adler32.tl` and `compress/zlib.tl` | Adler-32 is scalar arithmetic over borrowed bytes and allocates nothing. `zlib.decoder-new` allocates only the raw decoder's bounded history; `step!`, `set-dictionary!` and `decoder-reset!` allocate nothing, retain no chunk or dictionary borrow, and copy at most `window-bytes` dictionary bytes into that history. `decode` and `decode-with-dictionary` grow output exactly as `deflate.decode` does, within the caller's bound. |
| `net/http_types.tl`, `net/http_head_codec.tl`, `net/http_trailer.tl`, and `net/http_trailer_policy.tl` | Checked protocol tokens, retained field bytes, ordered header/trailer-name storage, policy entries, incremental parser buffering, response-head/trailer results, and serialized request heads allocate in the active arena. Head parsing copies only the bounded head prefix; trailer parsing retains only approved name/value bytes plus reusable current-line scratch. Both stop before a coalesced suffix and never rescan completed lines. Field-line range validation, header lookup, syntax/framing inspection, trailer-policy lookup/list validation, sensitivity checks, and body-plan selection are otherwise non-allocating over retained bytes. Policy construction copies normalized approved names in deterministic insertion order. Request serialization validates all fields and the complete bounded output length before allocating its final `ByteBuf`; framing fields are emitted once in canonical form. |
| `net/ip.tl` | Address construction, byte access, equality, ordering, hashing, and strict borrowed-text parsing are non-allocating. IPv4 and IPv6 formatting use bounded stack scratch storage, then allocate exactly the returned active-arena `String` backing bytes and handle; no growable intermediate buffer is allocated. |
| `net.tl` | Each published socket/duplicate allocates one private state cell, generation word and reusable transfer buffer (16384 TCP bytes or 65507 UDP bytes). Ordinary I/O/retry/wait/close and queries allocate nothing in the contract layer. Sends copy the dispatched borrowed prefix into owned transfer storage; receives copy only the validated committed prefix back. Owned-read helpers explicitly allocate bounded output buffers. The platform adapter owns its allocation policy; keep owners inside their allocation arena. |
| `net_fake.tl` | One process-lifetime integer table holds bounded fake contexts, scripted traces, generation-checked tokens and shared socket groups; no simulated operation sleeps, calls a host API or allocates per retry. |
| `net/dns/wire.tl` | Names occupy fixed inline storage. Query encoding allocates one active-arena `ByteBuf` of at most 282 bytes. Response decoding checks the 65535-byte cap before allocating a 16384-byte compression-boundary table, then checks the RR cap before allocating at most 256 fixed-size record slots. TC allocates no record array. Parsing never allocates per hop or copies opaque RDATA; errors expose no partial records. Per-call scratch and returned arrays live in the caller's active arena. |
| `net/tls_wire.tl` | The record and handshake readers own their buffers and fill them in place: once they have grown to the largest record and message, reading records, reassembling messages and returning each message's exact bytes as a borrowed view allocate nothing. Record headers, handshake message headers, extension blocks and every list are checked against the protocol maximum and `TlsWireLimits` before anything is copied. Typed decoders validate a whole list before allocating its exact array and copy each opaque field into its own `ByteBuf`; encoders append to the caller's `ByteBuf`, filling length prefixes in place. |
| `net/tls_transcript.tl` | Public SHA-256 transcript construction, exact held-frame absorption, raw snapshots, finalization and closure allocate nothing. `snapshot-boundary` validates the last message kind and allocates one fixed-size opaque tagged hash in the active arena; its read-only pointer must remain within that arena's lifetime. Consumers accept only that handle and use `boundary-digest` with the expected tag. Frame-body and cumulative SHA-work budgets are checked before mutation. The single atomic HRR replacement allocates a 32-byte digest buffer and a 36-byte synthetic frame through `tls_wire.message-hash-frame`; it retains neither. All hashes are public values, with no secret storage, ordering policy or transport dependency. |
| `net/url.tl` | Parsing first checks the whole input against `UrlLimits.max-input` and each component against its own limit before copying it; each component is then normalized into one buffer of exactly its input length. Bracketed IPv6 text is copied only after its length is checked against the longest IPv6 spelling. Formatting and the origin, identity and complete keys allocate their returned `String`s and the intermediate component strings they concatenate. Nothing allocates in proportion to a length the input declares. |
| `ssh_wire_core.tl` | `SshDecoder` reads over the caller's borrowed view and allocates only the exact array of name spans for a `name-list`, after the whole list is validated; `string`, `mpint` and nested blob values are returned as spans into the view, never copied or converted to text. Every length prefix is checked against `SshWireLimits` before anything is taken. `SshIdentReader` and `SshPacketReader` own one buffer each and fill it in place, holding at most one line or one packet; a packet's buffer is reserved only after its length field passed the limit. Encoders append to the caller's `ByteBuf`; `encode-frame` copies the caller's payload and padding once. |
| `ssh_transport.tl` | `start` checks every bound with `limits-valid?` and then allocates every packet buffer once: the read chunk (`read-chunk`), the packet reader (`max-packet-length` + 20), a payload buffer, 255 padding bytes, the outbound frame (`max-packet-length` + 20), the KEX reply buffer, and three preallocated rings of `uint32 sequence || uint32 length || payload` records: control (`control-packets` × (`max-packet-length` + 8); overflow is fatal), application outbound (`outbound-bytes` + 8 × `outbound-packets`) and inbound (`inbound-bytes` + 8 × `inbound-packets`). Reads and inbound processing stop until the inbound ring can take one more maximal packet. Per-packet codec and GCM temporaries are released by rewinding the active arena after their results are copied into those buffers, so live arena bytes stay flat while packets stream. Each exchange's KEXINIT transcript and EXT_INFO snapshot are owned by the policy and allocated per exchange. Defaults preallocate 923,047 bytes (about 901 KiB). Every buffer is wiped after use, on failure, and when the transport is dropped. |
| `ssh_kex_exchange.tl` | `start` copies the four transcript buffers once and encodes the 37-byte KEX_ECDH_INIT payload. `finish` and `authenticate` allocate one 32-byte `SecretBytes` K, one 32-byte `SecretFixed` H and, on an initial exchange, one 32-byte session-ID owner; the verified host candidate owns one exact copy of the K_S blob. Hashing streams every transcript field and K without concatenation; the signature is checked over a 32-byte stack copy of H that is wiped once. `accept` allocates one 12-byte IV and one 16-byte key per direction through 32-byte K1 temporaries, closed before return, and closes K and H. RSA verification allocates as in `crypto_rsa_verify`. |
| `ssh_aes128_gcm.tl` | Move-only `SshSealState`/`SshOpenState` each own one `crypto_aes128_gcm` key context and the 12-byte IV, and reach the AEAD only through `gcm.seal`/`gcm.open`. Preflight (sequence, exact four-byte AAD, 16-byte alignment, configured cap, hard packet/block/wire-byte room) runs before any AES and advances nothing. A successful operation commits counters, the next sequence and the big-endian invocation field before returning output; the final invocation marks the state `Exhausted` instead of wrapping. `RekeyRequired` comes back with successful output, and policy validation reserves headroom for the old-key exchange. Any failure on a complete inbound frame poisons the state. Each seal allocates the 4-byte header, the 16-byte tag and fresh ciphertext; each open allocates fresh authenticated plaintext. The adapter wipes its nonce scratch, wipes plaintext rejected by body validation, and leaves AES/GHASH/tag comparison to the primitive. Rekey consumes and closes the old owner. Built-in `=`/`!=` still accept these owners (#10618). |
| `ssh_userauth_client.tl` | One request is in flight at a time, as `ssh_auth_policy` decides. A probe or signed request is encoded once into an exact-size buffer and queued through the transport's preallocated application ring. Signing retains one TRUE request prefix and builds one owned preimage of `4 + session ID + prefix` bytes, into which the transport appends string(session ID) from its secret owner (`append-session-id-string`); the provider borrows only that preimage. Prefix, preimage and the copied signature are wiped on send, provider failure, failure or drop. Identity conversion allocates one policy identity per provider identity. `progress` takes packets into one local buffer that grows to the largest packet and is wiped after each; it never takes a packet after USERAUTH_SUCCESS, so the connection layer receives every later queued packet and unread byte. An idle `progress` ticks the policy deadline. |
| `ssh_exec.tl` | The channel window, maximum packet and stream capacities are caller limits that `ssh_session` checks against the largest sealed transport payload and the inbound queue bytes before CHANNEL_OPEN. Output storage is one window-sized pool shared by stdout and stderr; stdin is one ring of `stdin-cap` bytes. Each queued packet is copied into one reusable inbox buffer of the transport packet size, decoded once into an engine event and wiped and each action is encoded once into an exact-size payload. While the transport applies backpressure, at most six encoded actions are held in one length-prefixed buffer, in order; no packet, stdin or acknowledgement is taken meanwhile, but the clock and cancellation still reach the engine. Teardown closes the transport once. |
| `ssh_known_hosts_hash.tl` | Preflights the ordered batch's record, candidate, encoded-byte and decoded-byte budgets. Evaluates every canonical v1 selector once with the compatibility-only HMAC-SHA1 primitive before inspecting match bits. The batch retains redacted source ordinals, semantic IDs, lines, and statuses, with separate malformed, unsupported and indeterminate counts. |
| `ssh_known_hosts.tl` | `prepare` binds ordered immutable byte snapshots to the canonical caller-origin lookup identity. Default ceilings cover 16 sources, 1 MiB total input subject to the selector-work budget, 8192 records, and 1024 hashed candidates. `evaluate` checks supported canonical key blobs from every relevant record, reports the verified peer's OpenSSH-style SHA256 fingerprint, and exposes only the first source ordinal and line per category. Unknown includes bounded canonical enrollment fields for independent review. Pass a prepared policy to `ssh_client_transport.known-hosts-trust` to admit only Trusted. The exchange driver exposes the decision through `ssh_client_transport.trust-report`. |
| `ssh_client_transport.tl` | Each `init` copies the transport's session owner into one 32-byte secret owner on a rekey and allocates as `ssh_kex_exchange.start` does; the driver then holds that one pending exchange. Each `reply` decodes the held KEX_ECDH_REPLY once into spans, allocates as `finish`, `authenticate` and `accept` do, and copies the verified K_S blob once into the transport's `KexKeys`. The trust callback borrows only the verified candidate. A refused step drops the pending exchange, wiping its ephemeral, K, H and session owner. `progress` and `begin-userauth` allocate nothing of their own. |
| `ssh_client.tl` | A `Socket` boxes the connected stream, its deadline and a one-byte peek buffer once in the active arena; the transport's I/O callbacks borrow that stable storage, so open the transport in the same arena and keep the socket until everything built over it is closed. `wait!` peeks one byte under the socket deadline for a read interest and sleeps 1 ms for a pure write interest. The step drivers allocate only what `ssh_client_transport` and `ssh_userauth_client` allocate, plus one owned copy of the refusing host decision and fingerprint. A `ssh_key_login.login` module opens one credential provider per login over the caller's backend context. |
| `crypto_rsa_core.tl` | Key parsing rejects negative, noncanonical, undersized, oversized, or even public values before arithmetic allocation. Limb arrays allocate only at a selected 2048/3072/4096/8192-bit public capacity. Setup retains modulus and `R^2 mod n`; each public exponentiation allocates one exact-width result plus bounded 32-bit-limb results and 64-bit `2n+2` REDC scratch in the active arena. `public-exponentiation-retained-bytes-upper-bound` reports a conservative per-call bound from the checked public class, actual modulus limbs, and at-most-32-bit exponent. No routine accepts secret operands or claims constant-time behavior. |
| `crypto_rsa_arith.tl` | Internal fixed-shape secret RSA kernel. Every secret value, context and the nine-slot workspace is one cleanup-owned `SecretBytes` sized only from the public 2048/3072/4096/8192-bit class (factor class/64 limbs, modulus class/32, wide class/32+8); callers allocate all of them before secret work. Kernels allocate nothing, reject width, class and alias errors before reading a secret, run fixed trip counts (CIOS Montgomery products, square-and-multiply-always with masked select over every padded exponent bit, one-bit-per-step masked reduction) and volatile-wipe the whole workspace on every exit after writing it. Only candidate admission, invariant failures, the Miller-Rabin verdict and a signature that passed the full-modulus fault check are declassified. These are regression guards, not a side-channel proof. |
| `crypto_rsa_private.tl` | Internal two-prime RSA private-key import and blinded CRT signing primitive. `import-crt-key` validates OpenSSH-order `n,e,d,iqmp,p,q` under a documented TypeLisp import policy (modulus 2048-8192 bits; odd, distinct factors of at least 1024 bits that fit the class factor width; factor bit lengths within one; `\|p-q\| > 2^(floor(bits(n)/2)-100)`; `n = pq`, `0 < d < n`, `0 < iqmp < p`, `e*dP = 1 mod p-1`, `e*dQ = 1 mod q-1`, `q*iqmp = 1 mod p`; strong Miller-Rabin with uniform CSPRNG bases, 64 rounds for factors up to 2048 bits and 128 above). Validation is a local, variable-work import step whose failures collapse to invalid/random/storage categories; it is not an RFC 8017 interoperability rule or a certification claim. The opaque, move-only `RsaCrtKey` keeps only padded `p,q,dP,dQ,qInv` in `crypto_rsa_arith` storage. `sign-encoded-representative!` (for strict signature schemes only, never raw RSA or decryption) blinds each factor domain with `2 + (x mod (f-2))` from two class/2+256-bit draws, exponentiates and unblinds through the kernel, recombines with `qInv`, and releases only after `s^e mod n = m`; a fault poisons and wipes the key. |
| `crypto_rsa_sign.tl` | RSASSA-PKCS1-v1_5 signing for SSH `rsa-sha2-256`/`rsa-sha2-512` (RFC 8332 section 3, RFC 8017 sections 8.2.1 and 9.2). `sign!` takes a live `crypto_rsa_private` CRT key, a closed two-variant algorithm enum (no SHA-1 `ssh-rsa`, PSS, raw digest, caller padding or raw RSA) and exact message bytes; it hashes once, builds `00 01 FF..FF 00 \|\| DigestInfo \|\| H` at exactly the modulus octet width (rejected before hashing unless at least eight `ff` fit), calls `sign-encoded-representative!` once and returns the modulus-width signature with leading zeros. Output is deterministic despite internal blinding. The digest and EM scratch are wiped on every outcome; errors are non-secret categories, and a detected fault poisons the key. No SSH framing. |
| `crypto_rsa_verify.tl` | Public message verifiers reuse `crypto_rsa_core`'s checked exact-width exponentiation and hash the message once with the caller's `RsaHash`: SHA-256, SHA-384 or SHA-512. `verify-pss` requires MGF1 over the same hash and a salt as long as its digest. PKCS#1 compares the complete fixed DER encoding without another output buffer. PSS bounds its MGF1 mask to the RSA maximum of 1024 bytes before allocation, then retains one mask, one decoded DB, a recomputation input of 8 bytes plus two digests, and one reused seed/counter input in the active arena. Rejection never publishes a partial result. |
| `crypto_prime_curve.tl` | The one public-input implementation of P-256 and P-384 residue and point arithmetic; a `Curve` value supplies the parameters. `add`, `subtract`, `multiply`, `invert`, the complete point formulas, `public-double-mul` and point validation work on fixed twelve-limb arrays and a twelve-word Montgomery accumulator held by value, and allocate nothing. `push-residue` grows the caller's `ByteBuf`; `public-point-to-bytes` allocates one exact 65- or 97-byte buffer in the active arena. Parsers reject a wrong length, a non-canonical coordinate or scalar, a wrong SEC1 prefix, an off-curve point and the identity before returning a value. Everything branches on operand values: these are public-input routines with no constant-time claim, and secret scalars must not reach them. |
| `crypto_p256.tl`, `crypto_p384.tl` | `curve` builds the parameters for `crypto_prime_curve`. `crypto_p256` also holds the eight-limb constants and `P256PublicPoint` of the fixed-work `crypto_p256_secret` ladder, with their 65-byte codec. P-384 has no secret-scalar path. |
| `crypto_ecdsa.tl` | `verify` takes an opaque `PublicKey` from `public-key-parse` (a validated point bound to its curve), SHA-256 or SHA-384, exact message bytes, and one complete strict DER signature. It returns typed valid/invalid/hash-error outcomes, hashes the message once, and accepts mathematically valid high-S signatures. The digest's leftmost octets count when it is longer than the group order. The bounded parser rejects nonminimal lengths/INTEGERs, zero/out-of-range scalars, extra elements and trailing bytes before verification. Fixed arrays and borrowed byte views allocate nothing. Verification is explicitly public and variable-time; no secret scalar, signing or ECDH path enters this module, and protocols decide which curve/hash pairs they admit. Stack spills can retain public message/hash/signature intermediates; there is no secret erasure or constant-time claim. |
| `crypto_ed25519.tl` | `public-key-parse` returns an opaque `Ed25519PublicKey` only for a canonical, non-identity, prime-order 32-byte key; `verify` takes that key, exact borrowed message bytes and one 64-byte `R \|\| S` signature under the named strict-v1 policy (canonical R, S < L, prime-order R with the identity allowed, uncofactored `[S]B = R + [k]A`) and returns a stable public rejection category. Length and S < L are checked before SHA-512 runs once over `R \|\| A \|\| M`. Fixed arrays, the field stack workspace and borrowed views allocate nothing. Point work is variable-time over public inputs. `signer-from-seed` (an exact 32-byte `SecretFixed` seed) and `signer-from-openssh` (`seed \|\| public` plus the inner and outer public copies, compared in fixed work) consume their input and return a cleanup-owned, move-only `Ed25519Signer`; `sign` returns the deterministic RFC 8032 `R \|\| S` only after `verify` accepts it, and a failed check wipes and closes the signer. Secret scalars, nonces and the fixed-base table run in `SecretBytes` scratch with a fixed schedule and masked full-table selection. Not a certified side-channel or fault-resistant implementation. See [Ed25519](../docs/ed25519.md). |
| `crypto_random.fill-random!` | Fills an exact caller-owned mutable `bytes` view from the operating-system cryptographic source without allocating output storage. Zero-length views succeed without a host call. Linux uses direct x86-64 `getrandom` with flags zero in at most 256-byte requests and checks partial/interrupted results. Windows loads `bcrypt.dll` through kernel32, validates and calls `BCryptGenRandom(NULL, ..., BCRYPT_USE_SYSTEM_PREFERRED_RNG)` through a raw C function pointer while its DLL reference remains live, then unloads it. Every failure is structured and wipes the complete valid view; there is no PRNG, clock, identifier, file, or third-party fallback. `fill-random-with!` is the low-level checked adapter seam for deterministic tests and explicitly injected protocol providers. |
| `crypto_sha1_git.*` | `new`, `update!`, `finalize!`, `git-digest`, byte access/equality, the raw source seam, and the exact 20-byte consuming sink allocate nothing; a state retains one 64-byte partial block. `to-hex` allocates one exact 40-byte lowercase Git object-ID `String`. The byte counter admits exactly the FIPS SHA-1 domain below 2^64 bits and finalization clears and poisons the state. Compression scratch and explicit state/digest wipe hooks use volatile stores. This allocation behavior does not rehabilitate SHA-1: the API is compatibility-only and forbidden for new security uses. |
| `crypto_sha256.*` | `new`, `update!`, `finalize!`, `digest`, the unsafe scoped raw-source/exact-sink adapters, digest byte access/equality, and the checked length machinery allocate nothing; a state retains exactly one 64-byte partial block. `to-hex` allocates one exact 64-byte lowercase `String`. The byte counter admits exactly the FIPS SHA-256 domain below 2^64 bits. Compression scratch and explicit consuming state/digest wipe hooks use volatile stores. Digests are ordinary public values; the unsafe adapters preserve caller-owned lifetime, generation, and non-overlap checks, and the wipe hooks are a narrow secret-derived-caller seam rather than a side-channel or whole-machine erasure claim. |
| `crypto_hmac_sha256.*` | `new`/`new-fixed` borrow a live opaque secret key, validate nonnegative key/message budgets, and allocate one fixed-size opaque keyed state, retained until its arena is reset. No keyed state is cloned. Public and secret updates allocate nothing and share exact cumulative accounting, including SHA's 64-byte inner prefix. Source precondition refusals preserve the live state; cumulative length failure terminates and wipes before reading the chunk. Every finalization/verification terminates and wipes. Public tags are exactly 32 bytes; `finalize-secret!`/`authenticate-secret` instead write directly to one cleanup-owned `SecretFixed(Secret32)` allocation, movable into a KDF owner without copying bytes. Verification also uses one such temporary allocation and visits all 32 expected bytes through `crypto_secret.difference-bits`; wrong public lengths are rejected before comparison. `to-hex` allocates 64 public characters. Normalized keys, pads, intermediate digests and both keyed SHA states receive volatile wipes on success, terminal failure and lexical `with` cleanup. The unsafe SHA pointer-state adapters wipe their temporary copies. Empty/binary/short keys have exact RFC semantics; ordinary authentication policy should use suitably generated keys of at least 128 bits. RFC 4231 case 5 is truncated and rejected by the exact verifier. No truncation, HKDF, host crypto, generic hash interface or whole-machine erasure claim is provided. |
| `crypto_bcrypt_pbkdf.*` | `derive` checks the whole policy, then allocates exactly two active-arena secret owners: the exact-length output and one 4,520-byte workspace holding the Blowfish P/S state, digests, block and accumulator. The workspace is wiped before `derive` returns; the output is wiped on error, cancellation or `close-key`. Wiped allocations remain until arena reset. `key-length`, `key-copy-range!` and `key-read-pointer` allocate nothing. |
| `crypto_sha512.*` | `new`, `update!`, `finalize!`, `digest`, the one-shot `sha384` (48 bytes from its own initial state), the unsafe scoped raw-source/exact-sink adapters, digest byte access/equality, and the checked high/low length machinery allocate nothing; a state retains exactly one 128-byte partial block. `to-hex` allocates one exact 128-byte lowercase `String`. Compression scratch and explicit consuming state/digest wipe hooks use volatile stores. Digests are ordinary public values; the unsafe adapters preserve caller-owned lifetime/generation checks, and the wipe hooks are a narrow secret-derived-caller seam rather than a side-channel or whole-machine erasure claim. |
| `crypto_secret.*` | `fixed-zero`, `fixed-from-bytes`, `bytes-new` and `bytes-from-bytes` allocate one word-backed storage block in the active arena: a 32-byte header and the capacity rounded up to whole words. Capacities are checked before allocation (fixed 16/20/32/48/64 bytes; variable 0..65,536). Comparison, the mask/select/swap helpers and the `unsafe` range accessors allocate nothing. Owners are cleanup-owning and move-only; closing, explicitly or by lexical cleanup, poisons the header, volatile-wipes every data word and marks the block closed, and closing again does nothing. Cleanup receives the storage pointer and generation together in `SecretHandle`; a null, non-live or mismatched handle returns `unit` without mutation or secret reads. Copying a same-generation handle does not create a new storage generation. The storage stays in its arena until the arena is reset. Fixed-work comparison and the select/swap helpers are pinned by the `secret-*` codegen rows; that is a regression boundary, not a side-channel review or certified erasure, and copies in registers, caches, dumps or swap are out of scope. `fixed-copy-range!` (with an exact expected fixed size) and `bytes-copy-range!` validate both live generations, subtraction-checked source/destination bounds and overlap before reading or writing secret bytes; failure preserves all destination bytes and length. Same-storage copies intentionally fail even for disjoint ranges or zero count. Success sets length to exactly `max(previous, destination-offset + count)`, including zero-count writes. These operations allocate nothing and expose no ordinary byte container or safe readable view. The unsafe consuming `transfer-fixed` macro moves one complete exact fixed allocation into `SecretNominal`, allocating only a 32-byte outer state and copying no secret bytes. The inner generation rotates, so pre-transfer handles become stale and their cleanup is a no-op. Failure consumes and cleans the source without allocating outer state. Consumer crypto implementations assert nominal meaning only inside an unsafe call and retain the result inside their own nominal owner. Its backing state is pointer-backed with `(:opaque)` metadata; pointer backing enforces safe construction authority independently of the unfinished provider-isolation work in #6999. Safe code cannot populate the backing allocation or turn an arbitrary fixed owner into live nominal state. `nominal-read-pointer` remains a direct unsafe immediate-call accessor; no raw pointer/context callback is added. Outer cleanup validates its generation, volatile-poisons outer state, invokes inner cleanup once, then marks outer closed. |
| `crypto_aes128_gcm.*` | Portable `AEAD_AES_128_GCM`. `new` consumes an exact live 16-byte `SecretFixed` key into the shared typed AES-128 schedule and computes H once. A move-only `GcmKey` owns cleanup of both. `nonce-from-bytes`/`tag-from-bytes` require exact public 12/16-byte values. `seal` borrows context/nonce/AAD/plaintext and atomically returns fresh ciphertext plus tag; `open` authenticates all 16 tag bytes with `crypto_secret` before writing fresh authenticated plaintext into preallocated storage. Outputs are ordinary public `ByteBuf` values; there is no in-place/caller-buffer API. `validate-lengths` and `validate-combined-length` enforce P_MAX = 2^36−32, A_MAX = 2^61−1, C_MAX = 2^36−16 without giant allocations. Protocol adapters own nonce uniqueness, usage limits, poisoning and rekey; this primitive does not prevent nonce reuse across calls. Setup allocates a schedule and two exact secret blocks; repeated calls allocate fresh output plus three (seal) or two (open) fixed secret blocks, with no inner-loop allocation. Wiped allocations remain in their arena. All structured paths wipe fixed scratch; nested context cleanup wipes H/schedule. After successful AES(J0) preflight the same exclusively borrowed typed owners make subsequent AES failures unreachable; violation is fatal, with no partial returned value. Synchronous calls have no cancellation point; adapters check cancellation before entry. Fatal OOM/panic/abort and registers/caches/dumps are outside cleanup guarantees. Vectors and code-shape gates are not certification or a completed side-channel audit. See [GCM fixture and assembly review](../tests/fixtures/crypto-gcm/README.md). |
| `crypto_ghash_core.*` | Unsafe internal GCM component, with no safe hash/MAC or H-export API. Streams AAD, padding, ciphertext, padding and two big-endian bit lengths without concatenation allocation. Two big-endian u64 limbs and exactly 128 masked shift/XOR steps implement SP 800-38D multiplication; secret values select no address, branch or trip count. Local accumulator/product scratch is volatile-wiped. The required `gcm-*` rows inspect complete actual AES/GHASH/GCM bodies on both targets at opt1/opt2, including inlined work and final wipes. |
| `crypto_aes256_ctr.*` | One-shot **unauthenticated AES-256-CTR**, only for decrypting the encrypted private section of an `openssh-key-v1` (`aes256-ctr`) envelope; not a transport cipher, encryption, streaming or nonce API. `decrypt` consumes an exact live 32-byte key and 16-byte initial-counter `SecretFixed` on every path, borrows the ciphertext, takes a caller limit (at most `crypto_secret.max-capacity`) and a cancellation check, and returns a fresh exact-length `SecretBytes` plaintext or a secret-free `CtrError`. Validation completes before any secret read or allocation; then it allocates the output owner, one `crypto_aes_core` AES-256 schedule and one 16-byte keystream owner, all wiped on every exit. Block j encrypts the big-endian initial counter plus j modulo 2^128 (fixed-work 16-byte increment, wrap allowed); a partial last block uses the leading keystream bytes. Cancellation is checked before each block and wipes partial output. CTR is malleable: OpenSSH checkints/padding are not authentication, and the envelope length rule (at least 16, block-aligned) belongs to the caller. |
| `crypto_known_hosts_hmac_sha1.*` | Compatibility-only HMAC-SHA1 for one OpenSSH hashed `known_hosts` v1 candidate (decoded salt and hash); no general HMAC, digest or algorithm-selection API, and not for signatures, KEX, packet MACs, TLS, passwords or new protocols. `matches` borrows a typed `ssh_known_hosts_parse` identity and limits, renders the canonical token with `lookup-token` (bounded to 1032 bytes), borrows exact live 20-byte salt and expected-digest `SecretFixed` owners, and returns only a match boolean or a public error, all checked before any scratch exists. It allocates the token `String` plus three secret owners (64-byte pad, inner and computed digests) that are wiped on every exit; both SHA-1 passes finalize straight into them through `crypto_sha1_git`'s raw sink, and all 20 bytes are compared in fixed work. Hashed hostnames stay dictionary-guessable, as OpenSSH documents. |
| `crypto_aes_core.*` | Internal shared forward AES-128/AES-256 primitive for GCM/CTR consumers. `new-128`/`new-256` consume exact live 16/32-byte `SecretFixed` keys through hygienic nominal owner-transfer macros. Each allocates one `SecretBytes` schedule (176/240 bytes plus the 32-byte storage header), expands in FIPS byte order, then immediately wipes/closes the raw key. Distinct schedule/result types own expanded-key cleanup. Borrowed `encrypt-128!`/`encrypt-256!` calls preflight live generations, exact 16-byte source/destination storage and disjoint backing before reading or mutation, allocate nothing and wipe local scratch with volatile word stores. Rounds run on eight local bit planes through one table-free Boyar-Peralta Boolean S-box circuit, which key expansion also uses for SubWord; secret bytes never select a branch or address. The `aes-*` both-target opt1/opt2 shape pins and paired source-work tests are regression checks, not a timing proof, certification or side-channel audit. Fatal OOM/panic/abort and registers, compiler stack spill slots (the circuit spills secret temporaries at opt1 and opt2), caches and dumps are outside the wipe guarantee. No ECB mode, decryption, AES-192, nonce/counter/tag policy or hardware/provider dependency is exposed. See [AES fixture provenance and shape review](../tests/fixtures/crypto-aes/README.md). |
| `arena.*` helpers in `arena.tl` | First-class arena control returns typed `Arena` / `ArenaMark` / `ArenaPhase` wrappers around raw runtime handles. `arena.make` creates an independent ordinary arena, `arena.make-atomic` creates an independent atomic arena, `arena.current` observes the active arena, and `arena.mark` observes the current bump mark. `arena.phase` / `arena.rewind-safe!` use checker-proven direct owners; `arena.destroy-safe!` also accepts branded local aggregate owner places and invalidates their same-function brand users. `arena.set!`, `arena.destroy`, and `arena.rewind` can invalidate live heap handles and require `(unsafe ...)`; raw `i64` values do not satisfy those public helper signatures. |
| `args-*` helpers in `args.tl` | Option specs, parse results, occurrence lists, positional `StringVec` storage, diagnostic payloads, and helper substrings allocate in the active arena. Token classification, option lookup, count/presence checks, and value accessors are non-allocating aside from caller-provided owned strings and existing result storage. |
| `json-*` helpers | Parser, lookup, escaping, and JSON number parsing helpers borrow source text or keys. Object lookup compares borrowed keys without allocating. Parsed JSON aggregates, decoded strings, escaped strings, stringified output, float number text, validation copies, vector-builder backing arrays, and final list/member spines allocate owned results in the active arena. Array/object parsing accumulates elements in JSON-local vector builders and converts once to the public list model, preserving source order and first-match duplicate-key lookup. Float conversion is deterministic, finite-only, host-locale independent, and currently accepts up to 300 non-zero significant decimal digits; longer non-zero number text is rejected rather than rounded through an unbounded scratch representation. Integer conversion (`number->i64`, `number->u64`, `u64->number`) is exact: unsigned text is compared with 2^64-1 before it is accumulated in `u64`, never through a signed or floating value. The owned-text forms allocate nothing; the borrowed forms allocate only their validation copy, and `u64->number` only its rendered text. |
| `(serialize format T)` generated modules in `serialize.tl` | The generic serializer macro itself allocates no runtime storage; it emits calls to the selected format module's hook macros. Generated `encode` allocation behavior is therefore format-owned, while generated `decode` initializes one output aggregate for struct and fixed-array roots/fields before returning `Result.Ok` or `Result.Err`. Compiler-private dynamic-buffer roots and fields allocate decoded backing storage at the decoded length. Nested struct serializers reuse generated modules and do not copy collection storage beyond decoded array storage and whatever the strategy hooks explicitly allocate. |
| `string-eq`, `string=?`, `string.>int`, `string.parse-i64` | Equality and integer parsing helpers inspect borrowed string bytes without allocating. Owned `String` places auto-borrow at call sites, and stdlib code that already has `(& r str)` values calls the same public helpers directly. `string.>int` keeps the legacy runtime parser rules, including `""`/`"-"` as zero and byte-minus-`'0'` arithmetic for non-digits; use `string.parse-i64` for checked parsing. It accepts an optional sign and decimal digits over the exact i64 range and returns `ResultParseI64`, whose `ParseI64Error` distinguishes empty input, the byte offset of the first invalid digit (including whitespace), and overflow. |
| `process-*` helpers in `process.tl` / `process_borrowed.tl` | Owned `process.tl` helpers construct process command/output/error aggregates in the active arena. Command builders keep owned `String` parameters because `ProcessCommand`, argv, env, cwd, and stdin fields store owned strings; validators use borrowed text inspection where they do not store inputs. Owned argv and environment lists derive their live counts from right-sized backing arrays, while `ProcessEnvVec` keeps parallel `StringVec` buffers with an equal-length invariant. Builders cap growth before allocation, and command validation rejects malformed parallel storage, oversized fields, and embedded NUL in every C-string-bound field. `process_borrowed.tl` exposes lifetime-parameterized `ProcessBorrowedCommand` storage whose argv and environment lists keep typed references in opaque, capacity-doubling dense arrays, so safe construction cannot inject erased reference words. Like the owned builders, borrowed builders consume their list or command and append in place; `args-clone`, `env-clone` and the `command-argv`/`command-env` accessors return copies that never observe later appends. Borrowed `output`, `run`, and `start` validate borrowed storage and copy once to owned `ProcessCommand` before the unsafe runtime boundary. Joining independently scoped text gives a list tied to the shorter lifetime. On Linux and Windows, owned and borrowed process-output/run/start paths execute through `process_runtime.tl`, honoring cwd and feeding length-delimited string stdin—including embedded NUL—where supported. On Linux, plain `start` copies supplied stdin into a rewound memfd before spawning, so it returns without waiting for the child to read and a `wait-for` deadline bounds a child that never reads; that child sees stdin as a seekable regular file rather than a pipe. `output` feeds a pipe and `start-contained`/`start-bounded` pump a nonblocking pipe from the supervisor. A command with a cwd must name an absolute executable (`/…` on Linux; `X:\`, `X:/` or a UNC `\\` prefix on Windows), because Linux resolves a relative path against the child cwd and Windows against the parent's. On Linux, validation also rejects any argv string (including the executable as argv[0]) or `NAME=VALUE` environment row that reaches `process-linux-exec-string-max-bytes` (the kernel's 128 KiB `MAX_ARG_STRLEN`) with its NUL; the total argv and environment size is left to `execve`, whose E2BIG returns a spawn failure. A command's `ProcessEnvPolicy` selects the child environment. `ProcessEnvInherit`, chosen by `command`, `command-full` and every `command-with-env*` builder, preserves inherited entries and replaces those named by env overrides. `ProcessEnvExact`, chosen by `command-with-exact-env`, `command-with-exact-env-list` and `command-with-exact-env-vec`, gives the child exactly the validated rows and never reads the parent environment. Exact rows reject repeated names (byte-equal on Linux, ASCII case-insensitive on Windows) and more than `process-exact-env-max-bytes` of `NAME=VALUE` data; Linux passes them in row order and Windows in the case-folded name order `CreateProcess` requires, and zero rows give an empty environment rather than an inherited one. Borrowed commands use the inherited policy; apply `command-with-exact-env-list` to `command-owned` for exact mode. Unsupported targets return structured errors. |
| `seal-image`, `sealed-image-read`, `start-bounded-image` in `process.tl` | `seal-image` builds a move-only, cleanup-owned `ProcessSealedImage` of one regular executable file no larger than its byte limit. On Linux it copies the file into a `memfd_create(MFD_CLOEXEC \| MFD_ALLOW_SEALING \| MFD_EXEC)` descriptor (without `MFD_EXEC` on kernels that predate it), applies and verifies `F_SEAL_WRITE \| F_SEAL_GROW \| F_SEAL_SHRINK \| F_SEAL_EXEC \| F_SEAL_SEAL` (four seals where `F_SEAL_EXEC` is unknown) and checks the image is executable. Linux opens the file with `O_NONBLOCK \| O_NOCTTY`, so a FIFO or device swapped in is refused instead of blocking. On Windows it keeps a read handle that denies write and delete sharing, so the pinned file cannot be rewritten, and requires the path to equal the handle's `GetFinalPathNameByHandleW` path (ASCII, case-folded, `\\?\` prefix dropped), so no reparse point lies on it when sealed. Replacing the path needs delete access that the handle's sharing denies; independently of that, `sealed-image-names-path?` compares the volume serial and 128-bit file ID of a fresh no-follow open of the path with the pinned handle's: `start-bounded-image` refuses to launch unless it holds immediately before `CreateProcess`, and a caller rechecks it after the child exits. A run whose path did not name the pinned file both before launch and after exit is rejected; a replacement undone in between is not detected. Failures are typed: `ProcessImageUnsupported` (no executable sealed memfd, a non-regular or non-executable file, a Windows path that is not the final path; there is no fallback to a path launch), `ProcessImageTooLarge`, `ProcessImageShortCopy`, `ProcessImageSealFailed`, `ProcessImageScript` (a `#!` file) and `ProcessImageIo`. One 64 KiB copy buffer is allocated in the active arena. `sealed-image-read` reads up to 16 MiB of the image into a fresh `ByteBuf`, so a caller can digest exactly the bytes a launch runs. `start-bounded-image` is `start-bounded` executing the image: Linux uses `execveat(fd, "", AT_EMPTY_PATH)` and Windows `CreateProcess` on the sealed path after that check, with `command.executable` as `argv[0]`. |
| `thread.tl` helpers | Thread spawning allocates a small active-arena context, join/result cells, and on Linux a raw worker stack before the OS thread starts. Each worker initializes a fresh per-thread default arena before calling user code. `thread.spawn-string`, `thread.spawn-i64-vec`, and `thread.spawn-box-i64` also allocate a fresh atomic arena and one result cell so the joined aggregate storage can safely outlive the worker. The i64 Vec path copies the live prefix once into the spanning result owner; private result cells remain compiler-private. Typed task handles carry only a registry token; the native handle and result cells live in a row of the shared concurrency registry, which every wait and join validates before touching them (a forged, stale, other-kind, or already-joined token fails with `thread: invalid task handle`). At most 1024 registry rows are live at once; past that, spawn fails with `thread: task registry full` before the worker starts. Dropping a typed handle without joining detaches the task, whose stack, control page, result cells, and registry row then stay reserved for the life of the process. Semaphore handles are OS resources and do not allocate TypeLisp heap storage beyond result aggregates. The raw `i64` context/result surface still does not transfer ownership; callers that pass addresses through it remain responsible for synchronization in unsafe code. |
| `random-*` helpers | Construct deterministic RNG state, draw/result aggregates, and compatibility weight-list cons nodes in the active arena. Array and generated `(vector i64)` weighted-index helpers scan existing storage without cons nodes; the legacy list helper copies weights into an active-arena array wrapper before selection. Draws are deterministic from caller-provided seeds and do not read host entropy. `system-seed` reads a platform seed through FFI, normalizes it, and returns a `ResultSystemSeed` aggregate in the active arena; `from-system` constructs and returns a new deterministic `RandomState` aggregate in the active arena. Neither API is cryptographic or permitted for keys, nonces, challenges, blinding values, or protocol secrets; use `crypto_random.fill-random!` for those. |
| `assert-*` helpers in `test.tl` | Non-allocating checks on success; `assert-string-eq` borrows compared text inputs while assertion messages remain owned `String` values for the current `panic` API. |
| `text_buf.tl` / `text_buf_borrowed.tl` helpers | Owned `TextBuf` chunks and rendered strings allocate in the active arena. Append helpers avoid concatenating the accumulated prefix until `text_buf.render`; `text_buf.clear`/`text_buf.reset` return a fresh empty buffer value, and the `clear!`/`reset!` place macros clear a buffer in place. `TextBufBorrowed` carries one source lifetime, stores borrowed whole-text chunks, source slices, printable char chunks, and owned chunks without copying at append time. `text_buf_borrowed.append-copy` copies unrelated borrowed chunks into owned active-arena storage before appending, while `text_buf_borrowed.render` copies the ordered borrowed/owned chunks directly into one rendered string at the materialization boundary. |
| `msvc.*` helpers | Non-owning target/tool/version/path inputs are borrowed `str` values. Discovery results store owned executable, PATH, LIB, and INCLUDE strings. PATH, Visual Studio toolset, and Windows SDK candidate scans use `StringVec` storage internally. Some internal path probes copy borrowed paths until the lower-level `io/fs` APIs are fully borrowed. |

For SSH trust, build one lookup identity from the requested host and port
before DNS or dialing. Give that identity to `ssh_client_transport.exchanger`
and `ssh_known_hosts.prepare`. The driver carries it through the initial
exchange and rekeys. The post-signature-verification candidate exposes the
requested identity, negotiated signature algorithm, canonical key format and
exact public-key blob. A prepared policy refuses a candidate for another
endpoint. Supply snapshots in source order for evidence selection. Every
source participates in the decision. Malformed relevant records
and indeterminate selectors fail closed, including alongside a valid pin.
OpenSSH ordinarily skips malformed rows. An exact revocation overrides trust
and change. A different revoked key leaves an otherwise unknown host unknown.
A CA row alone is unsupported for the raw-key client. Ed25519 and RSA with
`rsa-sha2-256` signatures are admitted formats. RSA enrollment uses the
`ssh-rsa` public-key format. Hashed selectors use SHA-1 only for OpenSSH lookup
compatibility. Callers own policy file acquisition and any explicit enrollment.

For a reference root `(& a T)` or `(&mut a T)`, the registration is keyed by
that reference type. Its `debug-root` accepts a shared reborrow of the
referent, followed by the formatter and context. This is the receiver produced
by borrowing a reference place. A literal borrow of a reference slot would
require a nested-reference parameter, which native lowering cannot compile.
The writer spends one reference descent and preserves the referent writer's
unsafe effect. Shared text and shared or mutable byte views remain checked views.

The recoverable I/O API maps the runtime's integer status codes into the public
`IoError` model. Common not-found, permission, invalid-path, interrupted, and
directory-read statuses get semantic variants; target-specific or unstable
codes remain available as `IoSystemCode`.

Only the companion modules currently return borrow-typed text inside
reference-typed aggregate results; the runnable stdlib compatibility wrappers
still expose owned `String`/aggregate APIs. Except for the explicit `stdlib/arena.tl`
manual-control surface, stdlib APIs do not manually reset arenas and should
prefer `with-arena` for scoped reclamation. Source-level `arena.set!`,
`arena.destroy`, and `arena.rewind` require `(unsafe ...)`. `str` is specified as
an immutable borrowed text referent, not a mutable buffer type; those policies
should remain explicit when borrowed strings and mutable buffers are added.

### TLS 1.3 client

`stdlib.net.tls_client.start` takes an offer, an authentication policy, a
randomness provider, wire limits and transcript limits. Supply
`tls_client.system-randomness` for fresh OS entropy. The client offers
AES-128-GCM/SHA-256 and a P-256 key share, with optional DNS SNI and one ALPN
protocol. An empty string omits SNI and an empty byte buffer omits ALPN.

KeyUpdate needs one record with five plaintext bytes. Startup requires fragment
limits of at least 5 plaintext bytes and 22 ciphertext bytes (inner type and
AES-GCM tag included). The smaller wire and transcript handshake-body limits
apply as soon as the four-byte message header is complete.

Build `Authentication` from explicit trust anchors, independent DNS/IP
service references, certificate/path/identity limits, a Unix validation time
in milliseconds, and `tls_client_verify.verify`. This verifier checks the path
and SAN before releasing the leaf signing key. The engine verifies the
RSA-PSS or ECDSA CertificateVerify (SHA-256, or SHA-384 with a P-384 or RSA
key) and the server Finished before it
delivers application bytes. Revocation follows the X.509 path policy.

Drive the single cleanup-owned `Client` in its connection arena. Assign the
successor from each consuming operation, for example
`(set! client (tls.feed client input))`. The caller owns transport and deadlines.

| Event from `poll` | Driver action |
| --- | --- |
| `NeedInput` | Pass transport bytes to `feed`. Advance the input cursor by `consumed-input` and retain the suffix. Each call accepts up to one record. |
| `NeedOutput count readable` | Write from `pending` and pass the actual accepted count to `acknowledge`. When readable, server traffic can proceed while client output drains. |
| `ApplicationAvailable count` | Borrow `application-data`, then call `consume!` after processing the fragment. |
| `UpdateResponseDue` | Call `prepare-write` and drain the staged KeyUpdate. |
| `PeerClosed` | Report end of input. The local write side may finish independently. |
| `Failed reason` | Report the TLS or transport failure and retire the owner with `close`. An available fatal alert can be drained first. |

After `authenticated?`, `write` queues one bounded application fragment and
`consumed-input` reports accepted application bytes. Zero means retry after
draining pending output. `negotiated-alpn` returns the selected protocol.
`certificate-rejection` reports why the verifier refused the chain.
Call `close-write` until `local-closed?` and then drain the close alert.
`transport-status` accepts would-block, interruption, cancellation, timeout,
I/O failure and EOF. Would-block and interruption preserve the cursors.
EOF before peer close_notify reports truncation. Explicit cancellation and
timeout terminate once. Release the owner on every exit.

### TLS stream

`stdlib.net.tls_stream` is the default-verifying TLS 1.3 client over an owned
`net.TcpStream`. Build a `TlsConfig` with `config-from-pem`,
`config-with-anchors` or `config-from-store` with a store load such as
`x509_trust_system.system-anchors` (the first Linux CA bundle, or the Windows
Root registry stores). An empty set is `NoTrustAnchors`; an
unavailable, denied or malformed store is `TrustStoreFailed` with its
`x509_trust.LoadError`. `config-with-alpn` offers one protocol and
`config-with-validation-time` fixes the validity instant. Path, validity,
key usage and the server name are always checked, only TLS 1.3 is offered,
and revocation is not checked.

`connect` takes the configuration, a DNS name or IP literal, a connected
stream and `net.NetLimits` with the handshake deadline; `connect` and `close`
retry only interruption, so an exhausted work budget is a `TransportFailure`. A DNS name is also
sent as SNI. `read` and `write` move the stream in and return a
`TlsStreamIo`, whose `TlsIo` is positive `TlsProgress`, `TlsWouldBlock`,
`TlsEnd` after the peer's close_notify, or a terminal `TlsFailed`. An empty
view returns `TlsProgress 0` without I/O. `close`
sends and drains close_notify, then shuts down the TCP write half. Every
failure wipes the session, closes the socket once and repeats on later calls.
EOF before close_notify is `Truncated`; protocol_version from either side is
`VersionRefused`. A rejected chain is `CertificateRejected` with the
verifier's `tls_client_verify.Rejection` (untrusted chain, a signature
algorithm or leaf key this client does not implement, identity mismatch or an
`x509_path` category such as validity); the wire alert is unchanged. Dropping a stream (`abort`) closes it without an alert.

### TLS 1.3 protected records

`stdlib.tls_record` protects complete `TLS_AES_128_GCM_SHA256` records. For the
handshake, take each direction's one-time handoff from `tls_schedule` with
`take-client-handshake-keys!` or `take-server-handshake-keys!`. Pass the handoff
to `write-handshake` or `read-handshake`. For application traffic,
`write-application` and `read-application` each consume one direction's
`TlsApplicationTraffic` owner. The limit argument counts content, the type byte,
and zero padding. The maximum is 16,385 plaintext bytes and 16,401 encrypted
bytes, including the 16-byte tag.

`protect!` returns a complete frame and advances the write sequence.
`protect-into!` writes it to a reusable caller-owned buffer. Local validation
failures preserve the buffer and sequence. `unprotect` takes one complete
frame, including the header, and moves the read epoch into an authenticated
event. Borrow its content with `event-content`, then use `continue-read` to
recover the epoch for the next frame. A fatal receive alert consumes the epoch.
Content is public after authentication and inner-plaintext validation.

Keep one of the remaining write slots available for KeyUpdate. The sender
budget includes the KeyUpdate itself. Pass an encoded KeyUpdate to
`begin-key-update`, send `pending-bytes`, and advance it with `acknowledge!`
after each successful transport write. `commit-key-update` yields the next
writer after the final acknowledgement. Closing a pending update retires both
epochs. A requested response is ignored at the local sending generation cap.

The read epoch tracks the four-byte handshake header and the remaining body
length across authenticated records. Ordinary messages and partial frames
yield an `Authenticated` event. A complete KeyUpdate must end its record
and pass the wire request decoder. It yields an `AuthenticatedKeyUpdate`
owner that the driver can rotate with `accept-key-update` or retire with
`close-peer-key-update`. A malformed update retires the reader with an alert.
The driver can borrow the final record with `update-content` and inspect
`update-request`, `update-generation` and `update-sequence` when checking
message order and deciding whether to respond. Rotation starts the next
read epoch at sequence zero. Sender usage and generation limits apply only
to the write epoch.

`protect!` allocates its returned ciphertext in the active arena. A read owner
allocates one plaintext buffer at installation and reuses it across records
and updates. Handshake framing uses three integer fields regardless of body size.
Both paths reclaim their temporary AES-GCM workspace on return.
Epoch owners wipe the expanded AES key, GHASH key, static IV, and application
traffic secret on retirement or structured cleanup.

### File handles

`SPEC.md` §6.4 specifies the v1 file-handle surface; the table above lists its
helpers (`file-open`, `file-close`, `file-read-chunk`, `file-write`,
`file-flush`). A `FileHandle` is a cleanup owner: discharge it on every path
with `file-close`, a `with` binding, or an `(:owned)` field of an aggregate
with a `:cleanup`. Only `file-close` reports a host close failure; the
handle's own cleanup closes a still-open file once and ignores the result.
Read, write and flush borrow the handle. All handle helpers reuse the
`IoError` model: mode violations, stale handles, and unsupported
operations return structured `IoError` results rather than panicking.

### Portable rooted exclusive creation

Import `stdlib.fs_rooted` on Linux or Windows. Use `with` and
`drop-directory` or `drop-file` for the move-only result of each acquisition.
Inspect `directory-status` or `file-status` before using the owner. The
caller selects and trusts the root prefix and supplies a private staging
directory, typically mode `0700` on Linux. Open checks the final object,
and subsequent child operations borrow only the retained directory owner.
On Linux, use a root path without a trailing slash, or the filesystem root
`/`. Linux can report `WrongKind` when its final-node open refuses a link.

Each child name is one checked UTF-8 component. Empty names, dot and dot-dot,
slash, backslash, colon and NUL are invalid. The limit is 255 bytes on Linux
and 255 UTF-16 code units on Windows. The backing filesystem may impose a
smaller limit. Windows preserves Unicode scalars, including supplementary
characters, and uses the host's case-insensitive lookup. `InvalidUtf8`
carries the first decoder failure byte offset. These checks do not implement
checkout name, alias or normalization policy.

Files are claimed exclusively through the native owner. An existing name can
return a collision or a host-specific refusal such as `UnsafeResolution` or
`WrongKind`. Linux creates directories with exclusive `mkdirat` followed by
a separate `openat2` acquisition beneath the parent. Callers must control
mutations in the private parent during that interval to guarantee the acquired
directory is the one just created. Unsupported `openat2` policy fails closed.
Windows creates and acquires the directory in one parent-relative operation.

Pass the borrowed contents, promised byte length, executable intent, flush
request and cancellation callback to `finish!`. A successful completion
requires both `status.operation` and `status.close` to be `Ok`.
Linux applies `0644` or `0755`. Windows returns the executable intent for
inventory without applying POSIX mode bits. `close-file!` closes an unfinished
file without writing and `close-directory!` reports the directory close
outcome. Lexical cleanup covers early exits. Explicit closure disarms cleanup
before the one native close attempt.

A cancellation or I/O error can leave entries in the private tree. This
creation API only releases handles. Directory publication and owned-tree
cleanup require separate policy and native operations such as the Windows
publication work in [#7410](https://github.com/JoNil-Botta/typelisp/issues/7410).
Portable retained reads, identity and mode snapshots, and cursor reset for
[#7614](https://github.com/JoNil-Botta/typelisp/issues/7614) also remain
outside this creation surface.

### Windows rooted staging and publication

Import `stdlib.fs_rooted_windows` with the Windows target. Bind the result of
`open-root` or `create-directory` with `with` and `drop-directory`, and the
result of `create-file` with `with` and `drop-file`. Inspect `directory-status`
or `file-status` after acquisition. The selected prefix is caller-trusted.
The leaf opens its final object with CreateFileW and checks the directory and
reparse attributes on the acquired handle. Exclusive child creation uses FILE_CREATE
relative to the live directory, with reparse refusal and case-insensitive lookup.

The name budget counts UTF-16 code units, up to 32,767 for a child. Validation
rejects empty, dot, dot-dot, separators, colon and NUL. InvalidUtf8 carries
the first failure offset in the original bytes. Conversion allocates the exact
wide buffer in the active arena after counting it. Each acquisition also
allocates a small handle state there, including on recoverable errors.
Allocator exhaustion follows the ordinary fatal allocation policy.

Pass the borrowed payload, its promised byte length, executable inventory
intent, flush flag and cancellation callback to `finish!`. Completion reports
the operation and close separately. Use `close-directory!` to observe a
directory close error. Closing poisons the handle before its one close attempt.
Lexical cleanup covers early exits. Cancellation after creation, short writes
followed by failure and flush errors can leave a name for the staging owner
to clean up. Executable intent is returned as metadata.

Use `write-file!` to keep the staging handle after a checked write. A failed write or write-time flush
records its outcome on the live file. Later writes and rename return that
outcome. `finish!` reports it alongside the close result. To retry, remove
the failed stage by handle and create a fresh file. Pass a successful stage
to `rename-file!`, or pass an exclusively created directory to
`rename-directory!`. The destination is one counted component relative to a
live directory. Both policies submit FileRenameInformationEx through NtSetInformationFile. `NoReplace` uses zero
flags and reports an existing entry. `ReplaceExisting` requests replacement
and POSIX semantics so delete-sharing readers can finish reading the old
object. Rename applies to the destination entry current at commit time.
Writers that require identity-based replacement must coordinate separately.

`Visible` requests namespace publication. `FileData` calls FlushFileBuffers
on the source file before rename. `Namespace` returns Unsupported before
publication because this backend has no proven directory-entry crash flush.
The backend requires a local volume GUID and an NTFS or ReFS filesystem
report for both handles. The returned Publication records the flush and operation
separately. A failed flush leaves the operation NotAttempted. Rejected information classes return Unsupported.
Windows can report access denied for either a read-only destination or an
ACL denial. Sharing violations have a separate outcome.

Durability sequence: the backend never opens with FILE_FLAG_WRITE_THROUGH or
FILE_WRITE_THROUGH and never requests a privileged whole-volume flush. A
requested flush is one FlushFileBuffers on the file handle after every byte is
written (`finish!`, `write-file!`), after the stage attributes are set and
verified (`finish-with-source-attributes!`), or on the source before rename
(`FileData`). That covers the file's data and its own metadata. Nothing
flushes the directory entry: `Namespace` and `flush-directory` return
Unsupported, so a committed rename is visible but not promised to survive a
crash or power loss.

Use `open-reader` with `drop-reader` and inspect `reader-status`. The open
requests synchronous data/attribute reads and shares read, write and delete.
It verifies the acquired disk file's attributes and refuses reparse entries.
`read-into!` fills caller-initialized mutable bytes, returning a count for
positive progress, including a short read. EOF, zero request and errors are
distinct. `rewind!` checks the resulting offset on the same handle. Both
operations use fixed stack storage.

`remove-file!` and `remove-directory!` submit disposition on the original
exclusive-create handle and close it once. A renamed child remains the owned
object. The selected root and independent readers have no cleanup authority.
DispositionMarked records acceptance. Other open handles can delay removal.
The close result is recorded independently. Cleanup never reacquires a name.

#### Windows source-rewrite primitives

`source-snapshot` reads FileIdInfo, FileBasicInfo and FileStandardInfo from a
live reader. Identity is the volume serial plus the 128-bit file ID
(`source-same-file?`); `source-compare` reports IdentityChanged for another
file and SourceChanged for a changed length, link count or preserved attribute.
The admitted policy (`source-attributes-admitted?`) is HIDDEN, ARCHIVE, NORMAL
and NOT_CONTENT_INDEXED; anything else, including READONLY, is
AttributesUnsupported. Security descriptors, streams, object IDs and timestamps
are not preserved. `finish-with-source-attributes!` refuses an unadmitted
source before writing, then writes, sets the preserved bits plus ARCHIVE,
re-reads them (AttributeMismatch on drift), optionally flushes and closes once.

`rename-entry-replace` and `rename-entry-no-replace` rename the entry at a name
through one exact handle. `unlink-entry` removes one file or reparse entry by
name through the handle it checked; a plain directory is WrongKind.
`flush-directory` returns Unsupported for a live directory: Win32 offers no
namespace-durability promise. `guard-acquire` creates or opens a permanent
sidecar relative to the parent, refuses reparse, directory and device nodes,
and takes one exclusive non-blocking LockFileEx; a held range is LockConflict.
`guard-revalidate` reopens the name and compares file identity.
`guard-release!` reports the unlock and the close separately. Process death
releases the lock. Byte-range locks serialize cooperating writers only.

### Streaming file read allocation

`file-read-chunk` allocates the full positive request in the active arena
before host I/O. A short read exposes only the returned prefix, without
shrinking its backing allocation; a host error also leaves that storage in
the arena. Dropping or replacing the result does not reclaim it. Repeatedly
requesting the remaining capacity can therefore retain nearly the whole
capacity on every one-byte read, until that arena ends.

For a reader with a total byte limit, use this bounded scratch pattern:

1. Allocate one output `ByteBuf` with the required fixed capacity outside the
   loop. Include one overflow-detection byte if the reader must distinguish
   an exact-limit file from an oversized file.
2. On each iteration, request at most `min(8192, remaining)` bytes inside
   `(with-arena scratch ...)`. The per-read cap must be independent of the
   total remaining capacity.
3. Copy only the returned live bytes into the already allocated outer slots,
   then update the outer live length. Check the available capacity first;
   never grow the outer buffer while scratch is active, since growth would
   allocate its replacement storage in scratch.
4. Let only scalar byte counts, EOF, and error facts leave scratch. Neither
   the read buffer nor a scratch-owned error message may escape it. Construct
   any retained error in the outer arena, with the consumed-byte offset when
   needed. Scratch ends before the next read, reclaiming the entire request.
5. Stop on error, EOF, or the total limit. A positive short read is progress,
   not EOF; reject zero progress without EOF. Do not retry a zero-count
   request, which preserves EOF. Close the handle on every exit path and
   return an error without publishing partial data on failure.

A fixed chunk size alone still retains one chunk allocation per iteration
when used in a long-lived arena. Both the cap and scratch lifetime matter.
The [caller audit](../docs/file-read-chunk-audit.md) records existing uses and
the resolver loader's tested implementation of this pattern.

## Importing Stdlib Modules

Stdlib modules are imported explicitly by their dotted identity (see
[Current Modules](#current-modules)).

For dotted imports under `stdlib.`, the loader first checks whether the
importing source tree provides that module identity locally. If not, configured
stdlib roots are searched by mapping the dotted suffix to a path below the
root. If no configured root provides the module, the compiler uses its
embedded copy of the checked-in stdlib as the final fallback.

That means local project modules take precedence over configured stdlib roots.
Configured stdlib roots take precedence over embedded modules. Configured and
embedded stdlib fallbacks only serve normal dotted suffixes below the root; path
traversal is not part of the dotted import model. When compiling or checking
sources outside the repository tree, prefer passing the repository stdlib
directory explicitly:

```sh
typelisp check path/to/main.tl --stdlib-root /path/to/typelisp/stdlib
typelisp compile path/to/main.tl --stdlib-root /path/to/typelisp/stdlib
typelisp run path/to/main.tl --stdlib-root /path/to/typelisp/stdlib
typelisp test path/to/main.tl --stdlib-root /path/to/typelisp/stdlib
```

For ad-hoc local commands, `TYPELISP_STDLIB_ROOT=/path/to/typelisp/stdlib`
provides an optional fallback root. Explicit `--stdlib-root` values are searched
before that environment fallback, and both are searched before the embedded
stdlib, so scripts and CI should keep passing `--stdlib-root` when they need
reproducible resolution.

Copying or staging `stdlib/` next to an entry source still works because the
loader can resolve dotted `stdlib.*` identities from the local source tree, but
`--stdlib-root` is the canonical way to verify root lookup and override
behavior.

The assertion helpers in `stdlib/test.tl` are also intended for inline
`(test ...)` items. They do not allocate on success; `assert-string-eq` takes
borrowed `str` comparison inputs (`assert-owned-string-eq` takes owned ones),
while messages remain owned `String` values so failures can render composed
diagnostics. In a generated `typelisp test`
harness, failures are recorded and execution continues through the remaining
assertions and tests. In any other program, a failed assertion still aborts.
Repository CI runs
`scripts/verify-inline-tests.sh`, so inline tests placed under stdlib modules or
fixtures are discovered without a manifest edit.

For stdlib work, inline `(test ...)` items are the default for runnable API
behavior that belongs to one module. Keep `stdlib/tests/` fixtures for
expected-rejection checks, multi-file/import-shape coverage, resolution and
embedded-stdlib behavior, host I/O cases with required stdin/stdout/stderr
contracts, and intentional panic/exit-status checks.

### Typed channels and mutexes

Import a concrete payload type with `(sync.channel T)` or `(sync.mutex T)`.
The generated module supplies the handle and result types for that payload.
Use `share` to issue another authority. Operations borrow the handle, so it
can stay live until the caller closes the resource.

```lisp
(import stdlib.sync)
(import (sync.channel i64) as numbers)

(define (main) : i64
  (match (numbers.create 1)
    [(CreateErr _) 1]
    [(CreateOk channel)
      (let
        [received : i64
          (match (numbers.send (& channel) 42)
            [(SendErr _ _) 2]
            [(SendCommittedPoisoned) 3]
            [(SendOk)
              (match (numbers.recv (& channel))
                [(RecvErr _) 4]
                [(RecvOk value) value]
                [(RecvCommittedPoisoned value) value])])]
        (if (numbers.close (& channel)) received 5))]))
```

`SendErr` returns an error code and the original payload. In the committed
poison cases, the transfer has already happened, so the receiver still owns
the value returned by `RecvCommittedPoisoned`.

## Adding a Module

1. Add the module under `stdlib/`; a file such as `stdlib/name.tl` infers the
   canonical identity `stdlib.name`.
2. Keep the module self-contained except for explicit dotted import
   dependencies.
3. Include a short header comment with its purpose and required primitives.
4. Add the new top-level `.tl` file to `scripts/verify-stdlib.sh`'s module
   manifest and to the area list under [Current Modules](#current-modules).
5. Add new top-level modules needed by installed compilers to
   `src/compiler_embedded_stdlib_payload.tl`, including its explicit compressed
   build input and lookup arm. The
   compiler build compresses the source bytes directly, with each top-level
   inline test (`(test ...)`, one-body `(cfg test ...)`) blanked to its line
   breaks and each prose comment cut to its first `;`, so installed compilers
   carry no test code or comment prose. Doc comments and `name:` directives
   such as `lint-allow:` stay whole. Never add `stdlib/tests/*.tl` fixtures.
6. Add inline `(test ...)` items next to declarations for source-local runnable
   API behavior; `scripts/verify-inline-tests.sh` discovers them automatically.
7. Add focused fixtures under `stdlib/tests/` only for rejection, multi-file,
   resolution, host I/O stream, or intentional panic/exit-status coverage, and
   list them in `scripts/verify-stdlib.sh`'s runnable or check-only manifest.
   The stdlib verifier runs these fixtures with `--stdlib-root` and rejects
   attempts to add them to the embedded payload manifest.
8. Document the intended public API coverage in `stdlib/tests/README.md`.
9. Add `;#` module docs, attached `;:` item docs for every public top-level
   declaration, allocation-behavior notes for allocating APIs, an update to the
   arena allocation classification table above, and at least one checked doctest
   example that runs with `--stdlib-root`.
10. Run `scripts/verify-stdlib-docs.sh` to generate Markdown and run doctests
   for every stdlib module.
11. Run `scripts/verify-doc-tests.sh` to confirm the repository-wide doctest
   discovery gate picks up the new documented module without a manifest edit.
12. Run `scripts/verify-inline-tests.sh` if the module adds inline tests.
13. Link user-facing docs or tests to the new module when appropriate.

Run `scripts/verify-embedded-stdlib-payload.sh` to validate all explicit
build inputs, prove deterministic one-byte mutation propagation, and decode
every embedded module against its source with the inline tests blanked and
prose comments cut. It also re-lexes both texts and proves the blanking
removed exactly the top-level inline tests and left every other token at its
line and column. Every other line must be unchanged or a prose comment cut to
its first `;`.
`scripts/verify-stdlib.sh` includes this gate in CI.

The verifier intentionally fails when a new top-level `stdlib/*.tl` module or a
new `stdlib/tests/*.tl` fixture is not listed in its corresponding manifest.
That makes every new canonical module and stdlib test an explicit verification
decision.

The documentation verifier discovers every `stdlib/*.tl` file directly and
fails when module docs, item docs for top-level declarations, generated
Markdown, or doctests regress. The repository doctest verifier discovers
documented TypeLisp files under the source and test trees automatically, so new
doctest fences in stdlib modules do not require a separate doctest manifest
update.
