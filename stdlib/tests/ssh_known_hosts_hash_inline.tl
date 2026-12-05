(import stdlib.byte_buf as buf)
(cfg test (import stdlib.crypto_known_hosts_hmac_sha1 as hmac))
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.ssh_known_hosts_hash as hashed)
(import stdlib.ssh_known_hosts_parse as parse)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.test)
(import stdlib.tests.ssh_known_hosts_api as cases)

;: The independently confirmed v1 selector for the nondefault port.
(define (other-hash) : String
  "|1|AAECAwQFBgcICQoLDA0ODxAREhM=|Wgcx+Fm+LmaWwC7rQ80eIf2uHe0=")

;: Evaluate the one-source batch under caller-selected bounds.
(define (batch
  [text : (& text bytes)]
  [port : i64]
  [limits : (& hashed.Limits)]) : hashed.Result
  (let
    [identity (cases.identity port)]
    [parser (parse.default-limits)]
    (match (parse.scan-borrowed text "fixture" (& identity) (& parser))
      [(KnownHostsScanErr _) (io.panic "parse batch fixture")]
      [(KnownHostsScanOk parsed)
        (let
          [sources (array parsed)]
          (hashed.evaluate
            (slice-view sources 0 1)
            (& identity)
            (& parser)
            limits))])))

;: Generate an ordered batch with one match at a selected position, or none.
(define (candidate-rows [count : i64] [position : i64]) : buf.ByteBuf
  (let
    [yes (str_cat.str-cat (cases.matching-hash) " ssh-ed25519 AA=A\n")]
    [no (str_cat.str-cat (other-hash) " ssh-ed25519 AA=A\n")]
    [rows (buf.with-capacity (* count (string-length yes)))]
    (for [i (iterator.range 0 count)]
      (set!
        rows
        (buf.append-bytes
          rows
          (if (= i position)
            (buf.str-as-bytes (& yes))
            (buf.str-as-bytes (& no))))))
    rows))

;: Return the primitive test counter when available in an inline test build.
(define (primitive-count) : i64
  (cfg test hmac.evaluations -1))

;: Check counts using the primitive's separate test-only instrumentation.
(define (check-batch [count : i64] [position : i64]) : unit
  (let
    [input (candidate-rows count position)]
    [prior : i64 (primitive-count)]
    (match (batch (buf.as-bytes (& input)) 22 (& (hashed.default-limits)))
      [(Complete out)
        (when
          (>= prior 0)
          (test.assert-i64-eq
            (- (primitive-count) prior)
            count
            "actual primitive invocations"))
        (test.assert-i64-eq out.calls count "reported primitive invocations")
        (test.assert-i64-eq out.count count "all hash outcomes retained")
        (test.assert-i64-eq
          out.encoded-bytes
          (* count 57)
          "encoded byte total includes version")
        (test.assert-i64-eq out.decoded-bytes (* count 40) "decoded byte total")
        (test.assert-i64-eq
          out.matches
          (if (< position 0)
            0
            1)
          "match total")
        (for [i (iterator.range 0 count)]
          (let
            [row (hashed.entry (& out) i)]
            (test.assert-i64-eq
              row.semantic-id
              (+ i 1)
              "source-local semantic ID")
            (test.assert-i64-eq row.line (+ i 1) "source line")
            (match row.status
              [(Compared same)
                (test.assert-true (= same (= i position)) "match by position")]
              [_ (io.panic "missing compared result")])))]
      [_ (io.panic "bounded hash batch rejected")])))

;: Check hash batch position and max.
(define (check-position-and-max) : unit
  (check-batch 0 -1)
  (let
    [sizes : (Array i64 4) (array 1 16 256 1024)]
    (for [i (iterator.range 0 4)]
      (let
        [size (array-ref sizes i)]
        (check-batch size 0)
        (check-batch size (- size 1))
        (check-batch size -1)))))

;: Check hash batch mixed results.
(define (check-mixed-results) : unit
  (let
    [text
      (str_cat.str-cat
        "# comment\n"
        (cases.matching-hash)
        " ssh-ed25519 AA=A\n"
        "@revoked "
        (cases.matching-hash)
        " ssh-ed25519 AAAA\n"
        "|2|hidden-salt|hidden-digest ssh-ed25519 AAAA\n"
        "|1|AAECAwQFBgcICQoLDA0ODxAREhN=|nnUK16ANsXd3hL31YfAkGOluSjU= ssh-ed25519 AAAA\n"
        "|1||hidden-digest ssh-ed25519 AAAA\n"
        (other-hash)
        " ssh-ed25519 AAAA\n")]
    [prior : i64 (primitive-count)]
    (match (batch (buf.str-as-bytes (& text)) 22 (& (hashed.default-limits)))
      [(Complete out)
        (test.assert-i64-eq out.count 6 "every hash or indeterminate row")
        (test.assert-i64-eq out.calls 3 "HMAC exactly once for each valid v1")
        (when
          (>= prior 0)
          (test.assert-i64-eq (- (primitive-count) prior) 3 "actual HMAC count"))
        (test.assert-i64-eq
          out.matches
          2
          "duplicate matches retained with revocation")
        (test.assert-i64-eq out.unsupported 1 "unsupported version retained")
        (test.assert-i64-eq out.malformed 1 "noncanonical pad bits detected")
        (test.assert-i64-eq out.structural 1 "structural errors retained")
        (test.assert-i64-eq (hashed.entry (& out) 0).line 2 "comments skipped")
        (test.assert-i64-eq
          (hashed.entry (& out) 1).line
          3
          "revoked match retained")
        (test.assert-i64-eq
          (hashed.entry (& out) 1).semantic-id
          2
          "record identifier")
        (test.assert-i64-eq
          (hashed.entry (& out) 4).line
          6
          "structural error evidence")]
      [_ (io.panic "mixed batch rejected")])))

;: Check hash batch limits before work.
(define (check-limits-before-work) : unit
  (let
    [input (candidate-rows 2 0)]
    [view (buf.as-bytes (& input))]
    [prior : i64 (primitive-count)]
    [caps
      (array
        (hashed.Limits 1 2 114 80)
        (hashed.Limits 2 1 114 80)
        (hashed.Limits 2 2 113 80)
        (hashed.Limits 2 2 114 79)
        (hashed.Limits 2 9223372036854775807 114 80))]
    (for [limits (& caps)]
      (match (batch view 22 limits)
        [(Limit) unit]
        [_ (io.panic "expected preflight limit")]))
    (when
      (>= prior 0)
      (test.assert-i64-eq
        (primitive-count)
        prior
        "limits precede all HMAC calls"))))

;: Verify decoded bytes independently of malformed fields and HMAC calls.
(define (check-decoded-bytes) : unit
  (let
    [selectors
      (array
        (cases.matching-hash)
        "|1|AAECAwQFBgcICQoLDA0ODxAREhM=|AA=A"
        "|1|AA=A|AA=A"
        "|1|AAECAwQFBgcICQoLDA0ODxAREhM=|AA==")]
    [expected : (Array i64 4) (array 40 20 0 21)]
    (for [i (iterator.range 0 (length selectors))]
      (let
        [text
          (str_cat.str-cat
            (string.copy (& (array-ref selectors i)))
            " ssh-ed25519 AAAA")]
        [prior (primitive-count)]
        [calls : i64
          (if (= i 0)
            1
            0)]
        (match (batch
          (buf.str-as-bytes (& text))
          22
          (& (hashed.Limits 1 1 57 40)))
          [(Complete out)
            (test.assert-i64-eq
              out.decoded-bytes
              (array-ref expected i)
              "decoded bytes")
            (test.assert-i64-eq
              out.calls
              calls
              "only complete fields reach HMAC")
            (test.assert-i64-eq out.malformed (- 1 calls) "malformed v1 count")]
          [_ (io.panic "exact decoded budget rejected")])
        (when
          (>= prior 0)
          (test.assert-i64-eq
            (- (primitive-count) prior)
            calls
            "actual HMAC count"))))))

;: Invalid parser limits reject even empty batches before any work.
(define (check-invalid-parser-limits) : unit
  (let
    [identity (cases.identity 22)]
    [parser (parse.default-limits)]
    [text (str_cat.str-cat (cases.matching-hash) " ssh-ed25519 AAAA")]
    (match (parse.scan-borrowed
      (buf.str-as-bytes (& text))
      "fixture"
      (& identity)
      (& parser))
      [(KnownHostsScanErr _) (io.panic "parse batch fixture")]
      [(KnownHostsScanOk parsed)
        (let
          [sources (array parsed)]
          [prior (primitive-count)]
          [decodes : i64 (cfg test hashed.field-decodes -1)]
          (set! parser.max-lines 0)
          (for [count (iterator.range 0 2)]
            (match (hashed.evaluate
              (slice-view sources 0 count)
              (& identity)
              (& parser)
              (& (hashed.default-limits)))
              [(Limit) unit]
              [_ (io.panic "expected invalid parser limits")]))
          (test.assert-i64-eq
            (primitive-count)
            prior
            "invalid limits precede HMAC")
          (test.assert-i64-eq
            (cfg test hashed.field-decodes -1)
            decodes
            "invalid limits precede field decodes"))])))

(include-str openssh-lines "stdlib/tests/fixtures/openssh-known-hosts/ssh-keygen-hashed.txt")

;: Check hash batch openssh fixture.
(define (check-openssh-fixture) : unit
  (let
    [prior : i64 (primitive-count)]
    (match (batch
      (buf.str-as-bytes (& openssh-lines))
      22
      (& (hashed.default-limits)))
      [(Complete out)
        (test.assert-i64-eq out.count 7 "every OpenSSH row retained")
        (test.assert-i64-eq out.matches 1 "one OpenSSH default-port match")
        (match (hashed.entry (& out) 0).status
          [(Compared matched)
            (test.assert-true matched "default port at line one")]
          [_ (io.panic "invalid OpenSSH selector")])]
      [_ (io.panic "OpenSSH block")])
    (match (batch
      (buf.str-as-bytes (& openssh-lines))
      2222
      (& (hashed.default-limits)))
      [(Complete out)
        (test.assert-i64-eq out.matches 1 "one OpenSSH nondefault-port match")
        (match (hashed.entry (& out) 1).status
          [(Compared matched)
            (test.assert-true matched "nondefault port at line two")]
          [_ (io.panic "invalid OpenSSH selector")])]
      [_ (io.panic "OpenSSH block")])
    (when
      (>= prior 0)
      (test.assert-i64-eq
        (- (primitive-count) prior)
        14
        "both queries evaluate every selector"))))

;: Run the hash batch contract through the stdlib executable fixture runner.
(define (main) : i64
  (check-position-and-max)
  (check-mixed-results)
  (check-limits-before-work)
  (check-decoded-bytes)
  (check-invalid-parser-limits)
  (check-openssh-fixture)
  42)

(test ssh-known-hosts-hash-position-and-max (check-position-and-max))

(test ssh-known-hosts-hash-mixed-results (check-mixed-results))

(test ssh-known-hosts-hash-limits-before-work (check-limits-before-work))

(test ssh-known-hosts-hash-decoded-bytes (check-decoded-bytes))

(test ssh-known-hosts-hash-invalid-parser-limits (check-invalid-parser-limits))

(test ssh-known-hosts-hash-openssh-fixture (check-openssh-fixture))