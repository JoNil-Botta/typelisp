(import stdlib.byte_buf as buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.ssh_kex_exchange as kex)
(import stdlib.ssh_known_hosts as hosts)
(import stdlib.ssh_known_hosts_hash as hashed)
(import stdlib.ssh_known_hosts_parse as parse)
(import stdlib.ssh_proposal as proposal)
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
(define (verified [rsa : bool]) : kex.Verified
  (let
    [transcript (kx.transcript)]
    [payload
      (kx.hex-bytes
        (if rsa
          (kx.rsa-reply)
          (kx.ed-reply)))]
    (match (kx.leaf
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
    [(= index 6) "example.com ssh-custom AAAA\n"]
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
            (if (or (= first 0) (and (>= first 2) (!= first 6)))
              1
              0)
            (if (or (= second 0) (and (>= second 2) (!= second 6)))
              1
              0))
          "every matching supported payload decoded")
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
  (check-decision
    candidate
    (str_cat.str-cat "[example.com]:2222 " (ed-fields))
    (identity 2222)
    3)
  (check-decision
    candidate
    (str_cat.str-cat "[2001:db8::1]:2222 " (ed-fields))
    (parse.KnownHostsIdentity "2001:db8::1" (parse.KnownHostsHostIpv6) 2222)
    3)
  (check-decision
    candidate
    (str_cat.str-cat (matching-hash) " ssh-ed25519 AA=A")
    (identity 22)
    0)
  (check-decision
    candidate
    (str_cat.str-cat (matching-hash) " ssh-ed25519 AA=A")
    (identity 2222)
    7)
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
        "# /private/source/secret\nother.example ssh-ed25519 AA=A private-comment\n"
        ""
        (identity 2222))]
    [report (hosts.evaluate (& policy) candidate)]
    (test.assert-string-eq
      (& report.fingerprint)
      (& expected)
      "OpenSSH fingerprint")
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

;: Reject excessive source counts and invalid endpoint identities before a decision.
(define (preflight-cases) : unit
  (let
    [sources (__tl_make-array buf.ByteBuf 17)]
    (match (hosts.prepare
      (slice-view sources 0 17)
      (identity 22)
      (& (hashed.default-limits)))
      [(PolicyLimit) unit]
      [_ (io.panic "source limit")])
    (match (hosts.prepare
      (slice-view sources 0 0)
      (identity 0)
      (& (hashed.default-limits)))
      [(InvalidSnapshot) unit]
      [_ (io.panic "invalid origin identity")])
    (match (hosts.prepare
      (slice-view sources 0 0)
      (identity 22)
      (& (hashed.default-limits)))
      [(Ready _) unit]
      [_ (io.panic "empty policy is valid")])))

;: Test verified Ed25519 and RSA policy decisions and canonical outputs.
(define (main) : i64
  (let
    [ed (verified false)]
    [rsa (verified true)]
    (decision-table (kex.candidate (& ed)))
    (selector-cases (kex.candidate (& ed)))
    (check-enrollment
      (kex.candidate (& ed))
      "ssh-ed25519"
      "SHA256:eqWRBgymh1gvdYvHms7sm45q/CLEQfIQrXxlOzulRig")
    (check-enrollment
      (kex.candidate (& rsa))
      "ssh-rsa"
      "SHA256:oD0R94yK1ja6Gg0+WpWfcuDoGdvaaTI+uhjZNrS11R4")
    (mpint-cases)
    (mutated-key-cases (kex.candidate (& ed)))
    (preflight-cases)
    (kex.close-verified ed)
    (kex.close-verified rsa)
    42))