(import stdlib.asn1_der as der)
(import stdlib.byte_buf)
(import stdlib.iterator)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.test)
(import stdlib.vector)
(import stdlib.x509)
(import stdlib.x509_trust as trust)
(import stdlib.x509_trust_linux as linux)
(import (vector.vector String core) as strings)
(import (vector.vector trust.Restriction core) as restrictions)

(include-str rsa-hex "stdlib/tests/fixtures/x509/rsa.hex.in")
(include-str ec-hex "stdlib/tests/fixtures/x509/ec.hex.in")
(include-str ed-hex "stdlib/tests/fixtures/x509/ed.hex.in")
(include-str pss-hex "stdlib/tests/fixtures/x509/pss.hex.in")
(include-str rsa-pem "stdlib/tests/fixtures/x509/rsa.pem.in")

(define (hex-nibble [code : char]) : i64
  (let
    [number : i64 (cast code : i64)]
    (if (<= number 57)
      (- number 48)
      (- number 87))))

(define (hex-bytes [text : (& str)]) : byte_buf.ByteBuf
  (let
    [out : byte_buf.ByteBuf (byte_buf.with-capacity (/ (string-length text) 2))]
    (for [index (iterator.range 0 (/ (string-length text) 2))]
      (set!
        out
        (byte_buf.push
          out
          (cast
            (+
              (* 16 (hex-nibble (string.char-at text (* 2 index))))
              (hex-nibble (string.char-at text (+ (* 2 index) 1))))
            : u8))))
    out))

(define (fixture [index : i64]) : byte_buf.ByteBuf
  (match index
    [0 (hex-bytes (& rsa-hex))]
    [1 (hex-bytes (& ec-hex))]
    [2 (hex-bytes (& ed-hex))]
    [_ (hex-bytes (& pss-hex))]))

(define (kind-name [kind : (& trust.FailureKind)]) : String
  (match kind
    [(trust.InvalidLimit) "invalid-limit"]
    [(trust.InvalidRestriction) "invalid-restriction"]
    [(trust.Unavailable) "unavailable"]
    [(trust.PermissionDenied) "denied"]
    [(trust.Unreadable _) "unreadable"]
    [(trust.Malformed _ _) "malformed"]
    [(trust.Empty) "empty"]
    [(trust.LimitExceeded) "limit"]))

(define (source-name [source : (& trust.Source)]) : String
  (match source
    [(trust.Explicit label) (str_cat.str-cat "explicit:" (string.copy label))]
    [(trust.ExplicitPath path) (str_cat.str-cat "path:" (string.copy path))]
    [(trust.LinuxBundle path) (str_cat.str-cat "bundle:" (string.copy path))]))

;; Owned facts about anchor `index`, so tests need no borrowed temporaries.
(define (anchor-source [set : (& set trust.Anchors)] [index : i64]) : String
  (let
    [anchor : (& set trust.Anchor) (trust.anchor-at set index)]
    (source-name (& anchor.source))))

(define (anchor-subject [set : (& set trust.Anchors)] [index : i64]) : byte_buf.ByteBuf
  (let
    [anchor : (& set trust.Anchor) (trust.anchor-at set index)]
    [range : der.Range
      (der.Range
        anchor.certificate.subject.encoded.start
        anchor.certificate.subject.encoded.length)]
    (byte_buf.from-bytes (x509.view (& anchor.certificate) range))))

(define (anchor-key-id [set : (& set trust.Anchors)] [index : i64]) : byte_buf.ByteBuf
  (let
    [anchor : (& set trust.Anchor) (trust.anchor-at set index)]
    [range : der.Range
      (der.Range
        anchor.certificate.subject-key-id.start
        anchor.certificate.subject-key-id.length)]
    (byte_buf.from-bytes (x509.view (& anchor.certificate) range))))

(define (anchor-restrictions [set : (& set trust.Anchors)] [index : i64]) : i64
  (let
    [anchor : (& set trust.Anchor) (trust.anchor-at set index)]
    (restrictions.len (& anchor.restrictions))))

;; Expect a set of `count` anchors.
(define (expect-count [result : trust.Result] [count : i64] [message : String]) : trust.Anchors
  (match result
    [(trust.AnchorsOk set)
      (test.assert-i64-eq (trust.count (& set)) count message)
      set]
    [(trust.AnchorsErr error)
      (test.assert-true
        false
        (str_cat.str-cat message ": " (trust.error-message (& error))))
      (trust.empty)]))

;; Expect a failure of `kind` naming `source`.
(define (expect-error
  [result : trust.Result]
  [kind : String]
  [source : String]
  [message : String]) : unit
  (match result
    [(trust.AnchorsOk _)
      (test.assert-true false (str_cat.str-cat message ": loaded"))]
    [(trust.AnchorsErr error)
      (test.assert-string-eq
        (& (kind-name (& error.kind)))
        (& kind)
        (string.copy (& message)))
      (test.assert-string-eq
        (& (source-name (& error.source)))
        (& source)
        message)]))

(define (explicit-tests) : unit
  (let
    [limits : trust.Limits (trust.default-limits)]
    [rsa : byte_buf.ByteBuf (fixture 0)]
    [ec : byte_buf.ByteBuf (fixture 1)]
    [pem : String (string.copy (& rsa-pem))]
    [set : trust.Anchors
      (expect-count
        (trust.load-der (trust.empty) "rsa" (byte_buf.as-bytes (& rsa)) limits)
        1
        "one DER root")]
    [set2 : trust.Anchors
      (expect-count
        (trust.load-der set "rsa again" (byte_buf.as-bytes (& rsa)) limits)
        1
        "exact DER duplicate is dropped")]
    [set3 : trust.Anchors
      (expect-count
        (trust.load-der set2 "ec" (byte_buf.as-bytes (& ec)) limits)
        2
        "second DER root")]
    [bundle : String (str_cat.str-cat "explanatory text\n" pem "\n" pem)]
    [set4 : trust.Anchors
      (expect-count
        (trust.load-pem set3 "bundle" (byte_buf.str-as-bytes (& bundle)) limits)
        2
        "PEM copies deduplicate against DER")]
    ;; The first copy keeps its source.
    (test.assert-string-eq
      (& (anchor-source (& set4) 0))
      "explicit:rsa"
      "first source wins")
    (let
      [subject : byte_buf.ByteBuf (anchor-subject (& set4) 1)]
      [key-id : byte_buf.ByteBuf (anchor-key-id (& set4) 1)]
      (test.assert-i64-eq
        (trust.find-subject (& set4) (byte_buf.as-bytes (& subject)) 0)
        0
        "subject lookup finds the first anchor")
      (test.assert-i64-eq
        (trust.find-subject (& set4) (byte_buf.as-bytes (& subject)) 1)
        1
        "subject lookup continues after a match")
      (test.assert-i64-eq
        (trust.find-key-id (& set4) (byte_buf.as-bytes (& key-id)) 0)
        1
        "key id lookup"))
    (let
      [nothing : String "x"]
      (test.assert-i64-eq
        (trust.find-key-id (& set4) (byte_buf.str-as-bytes (& nothing)) 0)
        -1
        "unknown key id"))
    (let
      [pss : byte_buf.ByteBuf (fixture 3)]
      [extra : trust.Anchors
        (expect-count
          (trust.load-der
            (trust.empty)
            "pss"
            (byte_buf.as-bytes (& pss))
            limits)
          1
          "pss root")]
      (expect-count (trust.union set4 (& extra) limits) 3 "union appends"))
    unit))

(define (explicit-error-tests) : unit
  (let
    [limits : trust.Limits (trust.default-limits)]
    [rsa : byte_buf.ByteBuf (fixture 0)]
    [empty : byte_buf.ByteBuf (byte_buf.new)]
    [truncated : byte_buf.ByteBuf
      (byte_buf.from-bytes
        (byte_buf.bytes-slice-view (byte_buf.as-bytes (& rsa)) 0 100))]
    [text : String "no certificates here\n"]
    [bad-pem : String
      "-----BEGIN CERTIFICATE-----\n!!!!\n-----END CERTIFICATE-----\n"]
    (expect-error
      (trust.load-der (trust.empty) "e" (byte_buf.as-bytes (& empty)) limits)
      "empty"
      "explicit:e"
      "empty DER")
    (expect-error
      (trust.load-der
        (trust.empty)
        "t"
        (byte_buf.as-bytes (& truncated))
        limits)
      "malformed"
      "explicit:t"
      "truncated DER")
    (expect-error
      (trust.load-pem (trust.empty) "p" (byte_buf.str-as-bytes (& text)) limits)
      "empty"
      "explicit:p"
      "PEM without blocks")
    (expect-error
      (trust.load-pem
        (trust.empty)
        "b"
        (byte_buf.str-as-bytes (& bad-pem))
        limits)
      "malformed"
      "explicit:b"
      "bad base64")
    (let
      [one : trust.Limits (trust.default-limits)]
      [ec : byte_buf.ByteBuf (fixture 1)]
      (set! one.max-anchors 1)
      (expect-error
        (trust.load-der
          (expect-count
            (trust.load-der (trust.empty) "a" (byte_buf.as-bytes (& rsa)) one)
            1
            "under the count cap")
          "b"
          (byte_buf.as-bytes (& ec))
          one)
        "limit"
        "explicit:b"
        "count cap"))
    (let
      [small : trust.Limits (trust.default-limits)]
      (set! small.max-input-bytes 100)
      (expect-error
        (trust.load-der (trust.empty) "s" (byte_buf.as-bytes (& rsa)) small)
        "limit"
        "explicit:s"
        "input byte cap"))
    (let
      [small : trust.Limits (trust.default-limits)]
      (set! small.max-total-bytes 100)
      (expect-error
        (trust.load-der (trust.empty) "s" (byte_buf.as-bytes (& rsa)) small)
        "limit"
        "explicit:s"
        "total byte cap"))
    (let
      [invalid : trust.Limits (trust.default-limits)]
      (set! invalid.max-anchors -1)
      (expect-error
        (trust.load-der (trust.empty) "i" (byte_buf.as-bytes (& rsa)) invalid)
        "invalid-limit"
        "explicit:i"
        "invalid limits"))
    ;; Serial 0 (as on deployed roots) is an anchor-only allowance.
    (let
      [zero : byte_buf.ByteBuf (fixture 0)]
      (test.assert-true
        (= (byte_buf.ref (& zero) 15) (cast 42 : u8))
        "fixture serial position")
      (set! zero (byte_buf.set! zero 15 (cast 0 : u8)))
      (match (x509.parse-der (byte_buf.as-bytes (& zero)) (x509.default-limits))
        [(x509.CertificateOk _)
          (test.assert-true false "strict parser accepts serial 0")]
        [(x509.CertificateErr _) unit])
      (expect-count
        (trust.load-der
          (trust.empty)
          "zero"
          (byte_buf.as-bytes (& zero))
          limits)
        1
        "anchor with serial 0"))
    (let
      [error : trust.LoadError
        (trust.LoadError
          (trust.Malformed (der.Error (der.Truncated) 4) 2)
          (trust.Explicit "cfg"))]
      (test.assert-string-eq
        (& (trust.error-message (& error)))
        "explicit anchor cfg: malformed certificate data"
        "diagnostic names the source without bytes"))
    unit))

;; The RSA fixture as an anchor labelled `label` carrying `items`, via `add`.
(define (add-restricted
  [label : String]
  [items : restrictions.Vec]
  [limits : trust.Limits]) : trust.Result
  (let
    [rsa : byte_buf.ByteBuf (fixture 0)]
    (match (x509.parse-der (byte_buf.as-bytes (& rsa)) limits.certificate)
      [(x509.CertificateOk certificate)
        (trust.add
          (trust.empty)
          (trust.Anchor certificate (trust.Explicit label) items)
          limits)]
      [(x509.CertificateErr error)
        (trust.AnchorsErr
          (trust.LoadError (trust.Malformed error 0) (trust.Explicit label)))])))

;; `trust.oid-list-valid?` on hex-encoded bytes.
(define (oid-list-hex? [hex : (& str)]) : bool
  (let
    [list : byte_buf.ByteBuf (hex-bytes hex)]
    (trust.oid-list-valid? (byte_buf.as-bytes (& list)))))

(define (eku-allow [hex : (& str)]) : trust.Restriction
  (trust.EkuAllow (hex-bytes hex)))

(define (eku-deny [hex : (& str)]) : trust.Restriction
  (trust.EkuDeny (hex-bytes hex)))

;; Restrictions: OID-list validation, a duplicate gaining only the new
;; restrictions of a later copy without changing the first source, the
;; per-anchor cap, and rejection of malformed EKU lists on input.
(define (restriction-tests) : unit
  (let
    [limits : trust.Limits (trust.default-limits)]
    [rsa : byte_buf.ByteBuf (fixture 0)]
    [server : String "300a06082b06010505070301"]
    [client : String "300a06082b06010505070302"]
    [kept : restrictions.Vec (restrictions.with-capacity 2)]
    (test.assert-true (oid-list-hex? (& server)) "OID list")
    (test.assert-true (oid-list-hex? "3000") "empty OID list")
    (test.assert-false (oid-list-hex? "0500") "not an OID list")
    (restrictions.push! kept (eku-allow (& server)))
    (restrictions.push! kept (eku-allow (& server)))
    (let
      [plain : trust.Anchors
        (expect-count
          (trust.load-der
            (trust.empty)
            "plain"
            (byte_buf.as-bytes (& rsa))
            limits)
          1
          "unrestricted copy")]
      [restricted : trust.Anchors
        (expect-count
          (add-restricted "restricted" kept limits)
          1
          "restricted copy")]
      (test.assert-i64-eq
        (anchor-restrictions (& restricted) 0)
        1
        "add keeps one copy of a repeated restriction")
      (let
        [merged : trust.Anchors
          (expect-count
            (trust.union plain (& restricted) limits)
            1
            "duplicate merges")]
        (test.assert-i64-eq
          (anchor-restrictions (& merged) 0)
          1
          "restriction accumulates")
        (test.assert-string-eq
          (& (anchor-source (& merged) 0))
          "explicit:plain"
          "first source kept")
        (let
          [again : trust.Anchors
            (expect-count
              (trust.union merged (& restricted) limits)
              1
              "repeated duplicate merges")]
          (test.assert-i64-eq
            (anchor-restrictions (& again) 0)
            1
            "repeated merge adds no duplicate restriction")
          (let
            [copy : trust.Anchors
              (expect-count
                (trust.union (trust.empty) (& again) limits)
                1
                "copy")]
            [self : trust.Anchors
              (expect-count (trust.union copy (& again) limits) 1 "self-union")]
            (test.assert-i64-eq
              (anchor-restrictions (& self) 0)
              1
              "self-union adds no restriction")
            (let
              [deny : restrictions.Vec (restrictions.with-capacity 1)]
              (restrictions.push! deny (eku-deny (& client)))
              (let
                [denied : trust.Anchors
                  (expect-count
                    (add-restricted "denied" deny limits)
                    1
                    "deny copy")]
                [wider : trust.Anchors
                  (expect-count
                    (trust.union self (& denied) limits)
                    1
                    "distinct restriction merges")]
                (test.assert-i64-eq
                  (anchor-restrictions (& wider) 0)
                  2
                  "distinct restriction appended")
                (let
                  [one : trust.Limits (trust.default-limits)]
                  (set! one.max-restrictions 1)
                  (expect-error
                    (trust.union restricted (& denied) one)
                    "limit"
                    "explicit:denied"
                    "merge past the restriction cap"))))))))
    (let
      [one : trust.Limits (trust.default-limits)]
      [two : restrictions.Vec (restrictions.with-capacity 2)]
      (set! one.max-restrictions 1)
      (restrictions.push! two (eku-allow (& server)))
      (restrictions.push! two (eku-deny (& client)))
      (expect-error
        (add-restricted "two" two one)
        "limit"
        "explicit:two"
        "add past the restriction cap"))
    (let
      [bad-allow : restrictions.Vec (restrictions.with-capacity 1)]
      [bad-deny : restrictions.Vec (restrictions.with-capacity 2)]
      (restrictions.push! bad-allow (eku-allow "0500"))
      (restrictions.push! bad-deny (trust.DisallowedAfter 0))
      (restrictions.push! bad-deny (eku-deny "300406012a"))
      (match (add-restricted "bad-allow" bad-allow limits)
        [(trust.AnchorsOk _)
          (test.assert-true false "malformed EKU allow-list loaded")]
        [(trust.AnchorsErr error)
          (test.assert-string-eq
            (& (kind-name (& error.kind)))
            "invalid-restriction"
            "malformed EKU allow-list rejected")
          (test.assert-string-eq
            (& (trust.error-message (& error)))
            "explicit anchor bad-allow: malformed usage restriction"
            "invalid restriction diagnostic")])
      (expect-error
        (add-restricted "bad-deny" bad-deny limits)
        "invalid-restriction"
        "explicit:bad-deny"
        "truncated EKU deny-list rejected"))
    unit))

;; Fake bundle files. Decimal digit i of `scenario` (from the left, four
;; digits) selects candidate i:
;; 0 missing, 1 RSA PEM, 2 denied, 3 empty, 4 malformed, 5 too large, 6 failed.
(define (fake-files [scenario : i64]) : trust.Files
  (trust.Files
    (lambda ([path : String] [cap : i64]) : trust.FileRead
      (let
        [index : i64 0]
        (for [candidate (iterator.range 0 (linux.bundle-path-count))]
          (let
            [known : String (linux.bundle-path candidate)]
            (when (string.eq (& path) (& known)) (set! index candidate))))
        (match (%
          (/
            scenario
            (match index
              [0 1000]
              [1 100]
              [2 10]
              [_ 1]))
          10)
          [1
            (if (> (string-length (& rsa-pem)) cap)
              (trust.FileTooLarge)
              (trust.FileBytes (byte_buf.from-string (string.copy (& rsa-pem)))))]
          [2 (trust.FileDenied)]
          [3 (trust.FileBytes (byte_buf.new))]
          [4
            (trust.FileBytes
              (byte_buf.from-string
                "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n"))]
          [5 (trust.FileTooLarge)]
          [6 (trust.FileFailed 5)]
          [_ (trust.FileMissing)])))))

(define (linux-tests) : unit
  (let
    [limits : trust.Limits (trust.default-limits)]
    (test.assert-string-eq
      (& (linux.bundle-path 0))
      "/etc/ssl/certs/ca-certificates.crt"
      "first candidate")
    (test.assert-string-eq
      (& (linux.bundle-path 1))
      "/etc/pki/tls/certs/ca-bundle.crt"
      "second candidate")
    (test.assert-string-eq
      (& (linux.bundle-path 2))
      "/etc/ssl/ca-bundle.pem"
      "third candidate")
    (test.assert-string-eq
      (& (linux.bundle-path 3))
      "/etc/ssl/cert.pem"
      "fourth candidate")
    (for [first (iterator.range 0 4)]
      (let
        [scenario : i64
          (match first
            [0 1111]
            [1 111]
            [2 11]
            [_ 1])]
        (match (linux.system-anchors (& (fake-files scenario)) limits)
          [(trust.AnchorsOk set)
            (test.assert-i64-eq (trust.count (& set)) 1 "fake bundle anchors")
            (test.assert-string-eq
              (& (anchor-source (& set) 0))
              (& (str_cat.str-cat "bundle:" (linux.bundle-path first)))
              "first existing candidate is used")]
          [(trust.AnchorsErr _) (test.assert-true false "fake bundle failed")])))
    (expect-error
      (linux.system-anchors (& (fake-files 0)) limits)
      "unavailable"
      "bundle:no candidate bundle"
      "no candidate")
    (expect-error
      (linux.system-anchors (& (fake-files 2111)) limits)
      "denied"
      "bundle:/etc/ssl/certs/ca-certificates.crt"
      "denied first file is authoritative")
    (expect-error
      (linux.system-anchors (& (fake-files 311)) limits)
      "empty"
      "bundle:/etc/pki/tls/certs/ca-bundle.crt"
      "empty file is authoritative")
    (expect-error
      (linux.system-anchors (& (fake-files 41)) limits)
      "malformed"
      "bundle:/etc/ssl/ca-bundle.pem"
      "malformed file is authoritative")
    (expect-error
      (linux.system-anchors (& (fake-files 5)) limits)
      "limit"
      "bundle:/etc/ssl/cert.pem"
      "oversized file")
    (expect-error
      (linux.system-anchors (& (fake-files 6111)) limits)
      "unreadable"
      "bundle:/etc/ssl/certs/ca-certificates.crt"
      "read failure is authoritative")
    (cfg
      linux
      (match (linux.system-anchors (& (trust.host-files)) limits)
        [(trust.AnchorsOk set)
          (test.assert-true
            (> (trust.count (& set)) 0)
            "host system bundle has anchors")]
        [(trust.AnchorsErr error)
          (match error.kind
            ;; An image without ca-certificates has no bundle.
            [(trust.Unavailable) unit]
            [_ (test.assert-true false (trust.error-message (& error)))])]))
    unit))

(define (main) : i64
  (explicit-tests)
  (explicit-error-tests)
  (restriction-tests)
  (linux-tests)
  42)