(import stdlib.byte_buf as buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.ssh_kex_exchange as kex)
(import stdlib.ssh_known_hosts as hosts)
(import stdlib.ssh_known_hosts_hash as hashed)
(import stdlib.ssh_known_hosts_parse as parse)
(import stdlib.ssh_proposal as proposal)
(import stdlib.ssh_wire_core as wire)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.test)
(import stdlib.tests.ssh_kex_exchange_api as kx)

;: The recorded exchange's Ed25519 host public-key field, in policy spelling.
(define (ed-fields) : String
  "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICaVyP/1xWjetBI2NodCXClxICfR5pSEfsrulRZ05Q9E")

;: Independently checked v1 selector for example.com.
(define (matching-hash) : String
  "|1|AAECAwQFBgcICQoLDA0ODxAREhM=|nnUK16ANsXd3hL31YfAkGOluSjU=")

;: Build the caller-origin lookup identity.
(define (identity [port : i64]) : parse.KnownHostsIdentity
  (parse.KnownHostsIdentity "example.com" (parse.KnownHostsHostName) port))

;: Prepare two ordered snapshots with the default resource limits.
(define (prepare
  [first : String]
  [second : String]
  [who : parse.KnownHostsIdentity]) : hosts.Policy
  (let
    [sources
      (array
        (buf.from-bytes (buf.str-as-bytes (& first)))
        (buf.from-bytes (buf.str-as-bytes (& second))))]
    (match (hosts.prepare
      (slice-view sources 0 2)
      who
      (& (hashed.default-limits)))
      [(Ready policy) policy]
      [_ (io.panic "prepare known_hosts")])))

;: Produce a candidate only through the existing signature verifier.
(define (verified [rsa : bool] [who : parse.KnownHostsIdentity]) : kex.Verified
  (let
    [transcript (kx.transcript)]
    [payload
      (kx.hex-bytes
        (if rsa
          (kx.rsa-reply)
          (kx.ed-reply)))]
    (match (kx.leaf
      who
      (if rsa
        (proposal.RsaSha256)
        (proposal.Ed25519))
      (& transcript)
      (if rsa
        (kx.rsa-qc)
        (kx.ed-qc))
      (buf.as-bytes (& payload))
      (if rsa
        (kx.rsa-k)
        (kx.ed-k))
      (kex.Initial))
      [(VerifyOk v) v]
      [(VerifyErr _) (io.panic "verify recorded exchange")])))

;: Precedence order for the decision-table checks.
(define (decision-code [decision : (& hosts.Decision)]) : i64
  (match decision
    [(EndpointMismatch) 8]
    [(MalformedPolicy) 0]
    [(UnsupportedPolicy reason)
      (match reason
        [(Indeterminate) 1]
        [(CertificateAuthorityOnly) 5])]
    [(Revoked) 2]
    [(Trusted) 3]
    [(Changed) 4]
    [(UnsupportedKeyFormat) 6]
    [(Unknown _) 7]))

;: Fixture row for each precedence category plus a different revoked key.
(define (policy-row [index : i64]) : String
  (cond
    [(= index 0) "example.com ssh-ed25519 AA=A\n"]
    [(= index 1) "|2|salt|digest ssh-ed25519 AAAA\n"]
    [(= index 2)
      (str_cat.str-cat "@revoked " (matching-hash) " " (ed-fields) "\n")]
    [(= index 3) (str_cat.str-cat (matching-hash) " " (ed-fields) "\n")]
    [(= index 4)
      "example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILtyRJKCHiFT+JGfG4Ks3U/mF+IMzUg+UzRkUwbD+r09\n"]
    [(= index 5)
      (str_cat.str-cat "@cert-authority example.com " (ed-fields) "\n")]
    [(= index 6) "example.com ssh-custom AAAACnNzaC1jdXN0b20AAAABeA==\n"]
    [else
      "@revoked example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILtyRJKCHiFT+JGfG4Ks3U/mF+IMzUg+UzRkUwbD+r09\n"]))

;: Exercise every pair, in both source orders, including duplicate evidence.
(define (decision-table [candidate : (& kex.HostCandidate)]) : unit
  (for [first (iterator.range 0 8)]
    (for [second (iterator.range 0 8)]
      (let
        [policy (prepare (policy-row first) (policy-row second) (identity 22))]
        [report (hosts.evaluate (& policy) candidate)]
        (test.assert-i64-eq
          (decision-code (& report.decision))
          (if (< first second)
            first
            second)
          "precedence independent of source order")
        (test.assert-i64-eq report.records 2 "both sources visited")
        (test.assert-i64-eq
          report.hash-calls
          (+
            (if (or (= first 2) (= first 3))
              1
              0)
            (if (or (= second 2) (= second 3))
              1
              0))
          "every valid hash evaluated")
        (test.assert-i64-eq
          report.key-decodes
          (+
            (if (!= first 1)
              1
              0)
            (if (!= second 1)
              1
              0))
          "every matching payload decoded")
        (test.assert-i64-eq
          report.key-compares
          (+
            (if (and (>= first 2) (!= first 6))
              1
              0)
            (if (and (>= second 2) (!= second 6))
              1
              0))
          "every canonical matching blob compared")
        (when
          (and (= first 2) (= second 2))
          (let
            [evidence (hosts.evidence (& report) (hosts.ExactRevoked))]
            (test.assert-i64-eq evidence.count 2 "duplicate revocation counted")
            (test.assert-i64-eq evidence.source-index 0 "first source chosen")
            (test.assert-i64-eq evidence.line 1 "one-based line")))))))

;: Evaluate the public decision code for one snapshot and endpoint.
(define (check-decision
  [candidate : (& kex.HostCandidate)]
  [text : String]
  [who : parse.KnownHostsIdentity]
  [expected : i64]) : unit
  (let
    [policy (prepare text "" who)]
    [report (hosts.evaluate (& policy) candidate)]
    (test.assert-i64-eq
      (decision-code (& report.decision))
      expected
      "selector or key decision")))

;: Matching revoked rows must prove their embedded format before trust wins.
(define (check-revoked-envelopes [candidate : (& kex.HostCandidate)]) : unit
  (let
    [tokens
      (array
        (string.slice (ed-fields) 12 68)
        "AA=A"
        "AAAAAA=="
        "AAAACnNzaA=="
        "AAABAQ=="
        "AAAACnNzaC1jdXN0b20AAAABeA==")]
    [trust (policy-row 3)]
    (for [i (iterator.range 0 (length tokens))]
      (let
        [token (string.copy (& (array-ref tokens i)))]
        [disjoint-envelope (= i (- (length tokens) 1))]
        [row (str_cat.str-cat "@revoked example.com ssh-custom " token "\n")]
        (check-decision
          candidate
          (string.copy (& row))
          (identity 22)
          (if disjoint-envelope
            6
            0))
        (for [order (iterator.range 0 2)]
          (let
            [text
              (if (= order 0)
                (str_cat.str-cat (string.copy (& row)) (string.copy (& trust)))
                (str_cat.str-cat (string.copy (& trust)) (string.copy (& row))))]
            [policy (prepare text "" (identity 22))]
            [report (hosts.evaluate (& policy) candidate)]
            (test.assert-i64-eq
              (decision-code (& report.decision))
              (if disjoint-envelope
                3
                0)
              "only a disjoint unsupported envelope can coexist with trust")
            (test.assert-i64-eq
              report.key-decodes
              2
              "both key payloads decoded")
            (test.assert-i64-eq
              report.key-compares
              1
              "only admitted key compared")))))))

;: Exercise wildcard/negation, explicit port, IPv6, malformed-key relevance and markers.
(define (selector-cases [candidate : (& kex.HostCandidate)]) : unit
  (check-decision
    candidate
    (str_cat.str-cat "*.com,!blocked.com " (ed-fields))
    (identity 22)
    3)
  (check-decision
    candidate
    "*.com,!example.com ssh-ed25519 AA=A"
    (identity 22)
    7)
  (check-decision
    candidate
    (str_cat.str-cat "[example.com]:2222 " (ed-fields))
    (identity 22)
    7)
  (let
    [ipv6
      (parse.KnownHostsIdentity "2001:db8::1" (parse.KnownHostsHostIpv6) 2222)]
    [v6 (verified false ipv6)]
    [alternate (verified false (identity 2222))]
    (check-decision
      (kex.candidate (& alternate))
      (str_cat.str-cat "[example.com]:2222 " (ed-fields))
      (identity 2222)
      3)
    (check-decision
      (kex.candidate (& v6))
      (str_cat.str-cat "[2001:db8::1]:2222 " (ed-fields))
      (parse.KnownHostsIdentity "2001:db8::1" (parse.KnownHostsHostIpv6) 2222)
      3)
    (check-decision
      (kex.candidate (& alternate))
      (str_cat.str-cat (matching-hash) " ssh-ed25519 AA=A")
      (identity 2222)
      7)
    (kex.close-verified alternate)
    (kex.close-verified v6))
  (check-decision
    candidate
    (str_cat.str-cat (matching-hash) " ssh-ed25519 AA=A")
    (identity 22)
    0)
  (check-decision
    candidate
    (str_cat.str-cat "@revoked example.com ssh-ed25519 AA=A\n" (policy-row 3))
    (identity 22)
    0)
  (check-decision
    candidate
    (str_cat.str-cat "@future example.com " (ed-fields) "\n" (policy-row 3))
    (identity 22)
    1)
  (check-decision
    candidate
    (str_cat.str-cat "@future example.com ssh-ed25519 AA=A\n" (policy-row 3))
    (identity 22)
    0)
  (check-decision
    candidate
    (str_cat.str-cat "@revoked @cert-authority example.com " (ed-fields))
    (identity 22)
    0)
  (check-decision
    candidate
    (str_cat.str-cat "|1|bad|AA== ssh-ed25519 AAAA\n" (policy-row 3))
    (identity 22)
    0)
  (check-decision
    candidate
    (str_cat.str-cat "example.com ssh-rsa " (string.slice (ed-fields) 12 68))
    (identity 22)
    0))

;: Compare the verified fingerprint and enrollment with independent ssh-keygen output.
(define (check-enrollment
  [candidate : (& kex.HostCandidate)]
  [format : String]
  [expected : String]) : unit
  (let
    [policy
      (prepare
        (str_cat.str-cat
          "# /private/source/secret SSH-2.0-untrusted-peer\n"
          (matching-hash)
          " ssh-ed25519 AA=A unrelated-hash-comment\n"
          "other.example "
          (ed-fields)
          " private-comment\n")
        "# unrelated source\tcontrol text\n"
        (identity 2222))]
    [report (hosts.evaluate (& policy) candidate)]
    (test.assert-string-eq
      (& report.fingerprint)
      (& expected)
      "OpenSSH fingerprint")
    (test.assert-i64-eq report.records 2 "only semantic rows counted")
    (test.assert-i64-eq report.matching 0 "neither selector matches this port")
    (test.assert-i64-eq report.hash-calls 1 "irrelevant hash still compared")
    (test.assert-i64-eq report.key-decodes 0 "irrelevant key payload untouched")
    (match report.decision
      [(Unknown data)
        (test.assert-string-eq
          (& data.lookup-token)
          "[example.com]:2222"
          "canonical lookup token")
        (test.assert-string-eq
          (& data.key-format)
          (& format)
          "canonical enrollment key format")
        (test.assert-string-eq
          (& data.key-base64)
          (hosts.key-base64 (kex.candidate-blob candidate))
          "enrollment contains only the verified blob")
        (test.assert-string-eq
          (& data.guidance)
          "Verify the host key independently before adding it to your known_hosts policy."
          "no policy or peer text in guidance")
        (let
          [row
            (str_cat.str-cat
              data.lookup-token
              " "
              data.key-format
              " "
              data.key-base64)]
          (check-decision candidate row (identity 2222) 3))]
      [_ (io.panic "expected unknown host")])))

;: Exercise RFC 4251 sign padding, zero/negative mpints and trailing blob bytes.
(define (mpint-cases) : unit
  (let
    [canonical (kx.hex-bytes "000000077373682d7273610000000103000000020080")]
    [negative (kx.hex-bytes "000000077373682d72736100000001030000000180")]
    [unneeded-zero
      (kx.hex-bytes "000000077373682d727361000000010300000002007f")]
    [zero (kx.hex-bytes "000000077373682d72736100000000000000020080")]
    [trailing (kx.hex-bytes "000000077373682d727361000000010300000002008000")]
    (test.assert-true
      (hosts.valid-blob? (buf.as-bytes (& canonical)) "ssh-rsa")
      "required sign byte")
    (test.assert-true
      (not (hosts.valid-blob? (buf.as-bytes (& negative)) "ssh-rsa"))
      "negative modulus")
    (test.assert-true
      (not (hosts.valid-blob? (buf.as-bytes (& unneeded-zero)) "ssh-rsa"))
      "redundant sign byte")
    (test.assert-true
      (not (hosts.valid-blob? (buf.as-bytes (& zero)) "ssh-rsa"))
      "zero exponent")
    (test.assert-true
      (not (hosts.valid-blob? (buf.as-bytes (& trailing)) "ssh-rsa"))
      "trailing blob byte")))

;: Mutate each base64 byte of a matching canonical key and require refusal.
(define (mutated-key-cases [candidate : (& kex.HostCandidate)]) : unit
  (let
    [original (str_cat.str-cat "example.com " (ed-fields))]
    [width (string-length original)]
    (for [index (iterator.range 24 width)]
      (let
        [mutated (buf.from-bytes (buf.str-as-bytes (& original)))]
        (buf.bytes-set! (buf.as-mut-bytes (&mut mutated)) index (cast 37 : u8))
        (check-decision
          candidate
          (buf.bytes-to-string (buf.as-bytes (& mutated)))
          (identity 22)
          0)))))

;: Mutate each marker/selector byte after the discriminator with a control byte.
;: A valid trust row must never conceal the resulting indeterminate record.
(define (mutated-selector-cases [candidate : (& kex.HostCandidate)]) : unit
  (let
    [prefixes
      (array "@revoked example.com" "*.com,!blocked.com" (matching-hash))]
    (for [prefix (& prefixes)]
      (let
        [original
          (str_cat.str-cat
            (string.copy prefix)
            " "
            (ed-fields)
            "\n"
            (policy-row 3))]
        (for [index (iterator.range 1 (string-length prefix))]
          (let
            [changed (buf.from-bytes (buf.str-as-bytes (& original)))]
            (buf.bytes-set!
              (buf.as-mut-bytes (&mut changed))
              index
              (cast 1 : u8))
            (check-decision
              candidate
              (buf.bytes-to-string (buf.as-bytes (& changed)))
              (identity 22)
              0)))))))

;: Reject an exact-key policy prepared for another caller origin.
(define (check-endpoint-mismatch
  [candidate : (& kex.HostCandidate)]
  [who : parse.KnownHostsIdentity]) : unit
  (let
    [lookup
      (match (parse.lookup-token (& who) (& (parse.default-limits)))
        [(KnownHostsLookupOk token) token]
        [_ (io.panic "test lookup token")])]
    [policy (prepare (str_cat.str-cat lookup " " (ed-fields)) "" who)]
    [report (hosts.evaluate (& policy) candidate)]
    (test.assert-i64-eq
      (decision-code (& report.decision))
      8
      "endpoint mismatch")
    (test.assert-string-eq
      (& report.fingerprint)
      ""
      "no cross-endpoint fingerprint")
    (test.assert-i64-eq report.records 0 "no cross-endpoint scan")
    (test.assert-i64-eq report.key-compares 0 "no cross-endpoint comparison")))

;: Move each decisive row through every line, with matched and unmatched hashes.
(define (check-work-permutations [candidate : (& kex.HostCandidate)]) : unit
  (for [winner (iterator.range 0 4)]
    (for [position (iterator.range 0 8)]
      (let
        [text (buf.new)]
        (for [line (iterator.range 0 8)]
          (set!
            text
            (buf.append-string
              text
              (cond
                [(= line position) (policy-row winner)]
                [(= (% line 2) (% position 2))
                  "other.example ssh-ed25519 AA=A /private/irrelevant\n"]
                [else
                  "|1|AAECAwQFBgcICQoLDA0ODxAREhM=|AAAAAAAAAAAAAAAAAAAAAAAAAAA= ssh-ed25519 AA=A\n"]))))
        (set! text (buf.append-string text (policy-row 4)))
        (set! text (buf.append-string text (policy-row 3)))
        (let
          [policy
            (prepare
              (buf.bytes-to-string (buf.as-bytes (& text)))
              ""
              (identity 22))]
          [report (hosts.evaluate (& policy) candidate)]
          [category
            (match winner
              [0 (hosts.Malformed)]
              [1 (hosts.Unsupported)]
              [2 (hosts.ExactRevoked)]
              [_ (hosts.ExactOrdinary)])]
          [evidence (hosts.evidence (& report) category)]
          (test.assert-i64-eq
            (decision-code (& report.decision))
            winner
            "same-source precedence")
          (test.assert-i64-eq report.records 10 "all rotated lines visited")
          (test.assert-i64-eq
            report.hash-calls
            (if (>= winner 2)
              6
              5)
            "fixed hash work")
          (test.assert-i64-eq
            report.key-decodes
            (if (= winner 1)
              2
              3)
            "fixed decode work")
          (test.assert-i64-eq
            report.key-compares
            (if (>= winner 2)
              3
              2)
            "fixed compare work")
          (test.assert-i64-eq
            evidence.line
            (+ position 1)
            "first evidence line"))))))

;: Every proper wire-blob prefix is malformed behind a matching supported token.
(define (check-truncated-blobs
  [candidate : (& kex.HostCandidate)]
  [format : String]
  [blob : (& bytes)]) : unit
  (for [size (iterator.range 1 (buf.bytes-length blob))]
    (check-decision
      candidate
      (str_cat.str-cat
        "example.com "
        (string.copy (& format))
        " "
        (hosts.key-base64 (buf.bytes-slice-view blob 0 size)))
      (identity 22)
      0)))

;: Build bounded synthetic inputs without changing any configured cap.
(define (repeat-row [row : (& row str)] [count : i64]) : buf.ByteBuf
  (let
    [view : (& row bytes) (buf.str-as-bytes row)]
    [out (buf.with-capacity (* count (buf.bytes-length view)))]
    (for [_ (iterator.range 0 count)]
      (set! out (buf.append-bytes out view)))
    out))

;: Construct two positive mpints near the wire cap, keeping the total blob fixed.
(define (rsa-component-boundary [delta : i64]) : buf.ByteBuf
  (let
    [raw (kx.hex-bytes "000000077373682d727361")]
    [max-size (wire.default-limits).max-mpint-bytes]
    [digits (repeat-row "a" (+ max-size 1))]
    (set! raw (wire.push-uint32 raw (+ max-size delta)))
    (set!
      raw
      (buf.append-bytes-range
        raw
        (buf.as-bytes (& digits))
        0
        (+ max-size delta)))
    (set! raw (wire.push-uint32 raw (- max-size delta)))
    (buf.append-bytes-range raw (buf.as-bytes (& digits)) 0 (- max-size delta))))

(define (key-boundary-cases [candidate : (& kex.HostCandidate)]) : unit
  (check-decision
    candidate
    "example.com ssh-rsa AAAAB3NzaC1yc2EAAAABAwAAAAIAgA=="
    (identity 22)
    4)
  (check-decision
    candidate
    "example.com ssh-rsa AAAAB3NzaC1yc2EAAAABAwAAAAIAgB=="
    (identity 22)
    0)
  (for [delta (iterator.range 0 2)]
    (let
      [raw (rsa-component-boundary delta)]
      [encoded (hosts.key-base64 (buf.as-bytes (& raw)))]
      (test.assert-i64-eq
        (buf.len (& raw))
        (hosts.max-key-bytes)
        "maximum blob size")
      (check-decision
        candidate
        (str_cat.str-cat "example.com ssh-rsa " encoded)
        (identity 22)
        (if (= delta 0)
          4
          0)))))

(define (check-cap
  [sources : (& (Slice buf.ByteBuf))]
  [who : parse.KnownHostsIdentity]
  [within : bool]) : unit
  (match (hosts.prepare sources who (& (hashed.default-limits)))
    [(Ready _) (test.assert-true within "within configured maximum")]
    [(PolicyLimit) (test.assert-true (not within) "above configured maximum")]
    [_ (io.panic "expected bounded preparation result")]))

;: Exact and one-over limits, including totals across individually valid sources.
(define (preflight-cases) : unit
  (let
    [sources (__tl_make-array buf.ByteBuf (+ parse.max-sources 1))]
    (check-cap (slice-view sources 0 parse.max-sources) (identity 22) true)
    (check-cap
      (slice-view sources 0 (+ parse.max-sources 1))
      (identity 22)
      false)
    (match (hosts.prepare
      (slice-view sources 0 0)
      (identity 0)
      (& (hashed.default-limits)))
      [(InvalidSnapshot) unit]
      [_ (io.panic "invalid origin identity")])
    (check-cap (slice-view sources 0 0) (identity 22) true))
  (let
    [limits (parse.default-limits)]
    [rows (repeat-row "unrelated ssh-ed25519 AA=A\n" limits.max-records)]
    [overflow (repeat-row "unrelated ssh-ed25519 AA=A\n" 1)]
    [sources (array rows overflow)]
    (check-cap (slice-view sources 0 1) (identity 22) true)
    (check-cap (& sources) (identity 22) false))
  (let
    [limits (parse.default-limits)]
    [lines (repeat-row "\n" limits.max-lines)]
    [sources (array lines)]
    (check-cap (& sources) (identity 22) true)
    (set! (array-ref sources 0) (buf.push (array-ref sources 0) (cast 10 : u8)))
    (check-cap (& sources) (identity 22) false))
  (let
    [limits (parse.default-limits)]
    [line (repeat-row "#" limits.max-line-bytes)]
    [sources (array line)]
    (check-cap (& sources) (identity 22) true)
    (set! (array-ref sources 0) (buf.push (array-ref sources 0) (cast 35 : u8)))
    (check-cap (& sources) (identity 22) false))
  (let
    [limits (parse.default-limits)]
    [line (repeat-row "#" (- limits.max-line-bytes 1))]
    [row (buf.push line (cast 10 : u8))]
    [text (buf.bytes-to-string (buf.as-bytes (& row)))]
    [half
      (repeat-row
        (& text)
        (/ limits.max-total-bytes (* 2 limits.max-line-bytes)))]
    [sources
      (array
        half
        (repeat-row
          (& text)
          (/ limits.max-total-bytes (* 2 limits.max-line-bytes)))
        (repeat-row "#" 1))]
    (check-cap (slice-view sources 0 2) (identity 22) true)
    (check-cap (& sources) (identity 22) false))
  (let
    [long-host (repeat-row "a" (parse.default-limits).max-host-bytes)]
    [who
      (parse.KnownHostsIdentity
        (buf.bytes-to-string (buf.as-bytes (& long-host)))
        (parse.KnownHostsHostName)
        22)]
    [token-size (string-length who.host)]
    [budget (/ 67108864 (* 3 (+ token-size 1)))]
    [half (repeat-row "#" (/ budget 2))]
    [sources
      (array half (repeat-row "#" (- budget (/ budget 2))) (repeat-row "#" 1))]
    (check-cap (slice-view sources 0 2) who true)
    (check-cap
      (& sources)
      (parse.KnownHostsIdentity
        (buf.bytes-to-string (buf.as-bytes (& long-host)))
        (parse.KnownHostsHostName)
        22)
      false)))

;: Test verified Ed25519 and RSA policy decisions and canonical outputs.
(define (main) : i64
  (let
    [ed (verified false (identity 22))]
    [ed-alt (verified false (identity 2222))]
    [rsa (verified true (identity 2222))]
    (decision-table (kex.candidate (& ed)))
    (check-revoked-envelopes (kex.candidate (& ed)))
    (check-work-permutations (kex.candidate (& ed)))
    (check-endpoint-mismatch (kex.candidate (& ed)) (identity 2222))
    (check-endpoint-mismatch
      (kex.candidate (& ed))
      (parse.KnownHostsIdentity "other.example" (parse.KnownHostsHostName) 22))
    (check-truncated-blobs
      (kex.candidate (& ed))
      "ssh-ed25519"
      (kex.candidate-blob (kex.candidate (& ed))))
    (check-truncated-blobs
      (kex.candidate (& ed))
      "ssh-rsa"
      (kex.candidate-blob (kex.candidate (& rsa))))
    (selector-cases (kex.candidate (& ed)))
    (check-enrollment
      (kex.candidate (& ed-alt))
      "ssh-ed25519"
      "SHA256:eqWRBgymh1gvdYvHms7sm45q/CLEQfIQrXxlOzulRig")
    (check-enrollment
      (kex.candidate (& rsa))
      "ssh-rsa"
      "SHA256:oD0R94yK1ja6Gg0+WpWfcuDoGdvaaTI+uhjZNrS11R4")
    (mpint-cases)
    (key-boundary-cases (kex.candidate (& ed)))
    (mutated-key-cases (kex.candidate (& ed)))
    (mutated-selector-cases (kex.candidate (& ed)))
    (preflight-cases)
    (kex.close-verified ed)
    (kex.close-verified ed-alt)
    (kex.close-verified rsa)
    42))