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
(import stdlib.x509_trust_windows as windows)
(import (vector.vector String) as strings)
(import (vector.vector trust.Restriction core) as restrictions)
(import (vector.vector windows.Excluded core) as excluded)

(include-str rsa-hex "stdlib/tests/fixtures/x509/rsa.hex.in")
(include-str ec-hex "stdlib/tests/fixtures/x509/ec.hex.in")
(include-str ed-hex "stdlib/tests/fixtures/x509/ed.hex.in")
(include-str pss-hex "stdlib/tests/fixtures/x509/pss.hex.in")
(include-str windows-root-blob "stdlib/tests/fixtures/x509/windows-root-blob.hex.in")
(include-str go-daddy-class2-hex "stdlib/tests/fixtures/x509/go-daddy-class2.hex.in")
(include-str ec-acc-hex "stdlib/tests/fixtures/x509/ec-acc.hex.in")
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
    [(trust.LinuxBundle path) (str_cat.str-cat "bundle:" (string.copy path))]
    [(trust.WindowsStore store) (str_cat.str-cat "store:" (string.copy store))]))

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
      (restrictions.push!
        bad-deny
        (trust.DisallowedAfter 0 (trust.Issuance) (trust.AllUsages)))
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

;; Append one serialized property record.
(define (record
  [out : byte_buf.ByteBuf]
  [id : i64]
  [encoding : i64]
  [value : (& bytes)]) : byte_buf.ByteBuf
  (let
    [buf : byte_buf.ByteBuf out]
    (for [field (array id encoding (byte_buf.bytes-length value))]
      (for [shift (iterator.range 0 4)]
        (set!
          buf
          (byte_buf.push buf (cast (bit-and (shr field (* 8 shift)) 255) : u8)))))
    (byte_buf.append-bytes buf value)))

;; An element: a skipped SHA-1 property, optional extra records, the certificate.
(define (element [certificate : i64] [extra : byte_buf.ByteBuf]) : byte_buf.ByteBuf
  (let
    [hash : byte_buf.ByteBuf
      (hex-bytes "0102030405060708090a0b0c0d0e0f1011121314")]
    [out : byte_buf.ByteBuf
      (record (byte_buf.new) 3 1 (byte_buf.as-bytes (& hash)))]
    [der-bytes : byte_buf.ByteBuf (fixture certificate)]
    (set! out (byte_buf.append-bytes out (byte_buf.as-bytes (& extra))))
    (record out 32 1 (byte_buf.as-bytes (& der-bytes)))))

;; Reconstruct the root program policy seen on legacy roots in the Windows store.
(define (legacy-element [hex : (& str)] [restricted : bool]) : byte_buf.ByteBuf
  (let
    [certificate : byte_buf.ByteBuf (hex-bytes hex)]
    [out : byte_buf.ByteBuf (byte_buf.new)]
    (when
      restricted
      (let
        [policy : byte_buf.ByteBuf (hex-bytes "3006300406022a03")]
        (set! out (record out 83 1 (byte_buf.as-bytes (& policy))))))
    (record out 32 1 (byte_buf.as-bytes (& certificate)))))

;; Make the certificate serial positive to isolate the AKI serial check in
;; the strict parser. With anchor limits the AKI can refer to serial zero.
(define (anchor-aki-serial-tests) : unit
  (let
    [certificate : byte_buf.ByteBuf (hex-bytes (& go-daddy-class2-hex))]
    [limits : trust.Limits (trust.default-limits)]
    (set! certificate (byte_buf.set! certificate 15 (cast 1 : u8)))
    (for [peer-limits (array (x509.default-limits) limits.certificate)]
      (match (x509.parse-der (byte_buf.as-bytes (& certificate)) peer-limits)
        [(x509.CertificateErr error)
          (match (& error.kind)
            [(der.InvalidValue)
              (test.assert-i64-eq
                error.offset
                737
                "strict parser rejects zero AKI serial")]
            [_ (test.assert-true false "strict AKI serial error kind")])]
        [_ (test.assert-true false "strict AKI serial policy")]))
    (expect-count
      (trust.load-der
        (trust.empty)
        "Go Daddy Class 2"
        (byte_buf.as-bytes (& certificate))
        limits)
      1
      "anchor with zero AKI serial")
    (set! certificate (byte_buf.set! certificate 737 (cast 255 : u8)))
    (expect-error
      (trust.load-der
        (trust.empty)
        "Go Daddy Class 2"
        (byte_buf.as-bytes (& certificate))
        limits)
      "malformed"
      "explicit:Go Daddy Class 2"
      "anchor with negative AKI serial")))

;; serverAuth-only EKU list and a filetime value.
(define (server-auth-eku) : byte_buf.ByteBuf
  (hex-bytes "300a06082b06010505070301"))

(define (eku-record [id : i64]) : byte_buf.ByteBuf
  (let
    [list : byte_buf.ByteBuf (server-auth-eku)]
    (record (byte_buf.new) id 1 (byte_buf.as-bytes (& list)))))

(define (element-kind [result : (& windows.ElementResult)]) : i64
  (match result
    [(windows.ElementOk _) 0]
    [(windows.ElementMalformed _) 1]
    [(windows.ElementRestrictionInvalid _ _) 2]))

(define (parser-tests) : unit
  (let
    [plain : byte_buf.ByteBuf (element 0 (byte_buf.new))]
    [size : i64 (byte_buf.len (& plain))]
    (match (windows.parse-element (byte_buf.as-bytes (& plain)))
      [(windows.ElementOk parsed)
        (test.assert-i64-eq
          (byte_buf.len (& parsed.der))
          (byte_buf.len (& (fixture 0)))
          "certificate DER")
        (test.assert-i64-eq (restrictions-len (& parsed)) 0 "no restrictions")]
      [_ (test.assert-true false "plain element")])
    (let
      [cut : byte_buf.ByteBuf
        (byte_buf.from-bytes
          (byte_buf.bytes-slice-view (byte_buf.as-bytes (& plain)) 0 (- size 1)))]
      (test.assert-i64-eq
        (element-kind (& (windows.parse-element (byte_buf.as-bytes (& cut)))))
        1
        "truncated certificate record"))
    (let
      [trailing : byte_buf.ByteBuf
        (byte_buf.push (element 0 (byte_buf.new)) (cast 0 : u8))]
      (test.assert-i64-eq
        (element-kind
          (& (windows.parse-element (byte_buf.as-bytes (& trailing)))))
        1
        "trailing bytes"))
    (let
      [overlong : byte_buf.ByteBuf (element 0 (byte_buf.new))]
      (set! overlong (byte_buf.set! overlong 8 (cast 255 : u8)))
      (test.assert-i64-eq
        (element-kind
          (& (windows.parse-element (byte_buf.as-bytes (& overlong)))))
        1
        "overlong record length"))
    (let
      [encoding : byte_buf.ByteBuf (element 0 (byte_buf.new))]
      (set! encoding (byte_buf.set! encoding 4 (cast 2 : u8)))
      (test.assert-i64-eq
        (element-kind
          (& (windows.parse-element (byte_buf.as-bytes (& encoding)))))
        1
        "unexpected encoding field"))
    (let
      [hash : byte_buf.ByteBuf (hex-bytes "0102")]
      [none : byte_buf.ByteBuf
        (record (byte_buf.new) 3 1 (byte_buf.as-bytes (& hash)))]
      (test.assert-i64-eq
        (element-kind (& (windows.parse-element (byte_buf.as-bytes (& none)))))
        1
        "no certificate property"))
    (let
      [ec : byte_buf.ByteBuf (fixture 1)]
      [twice : byte_buf.ByteBuf
        (element 0 (record (byte_buf.new) 32 1 (byte_buf.as-bytes (& ec))))]
      (test.assert-i64-eq
        (element-kind (& (windows.parse-element (byte_buf.as-bytes (& twice)))))
        1
        "duplicate certificate property"))
    ;; Read from a Windows registry export. The captured property headers
    ;; fix the reserved word at 1 independently of the synthetic writer.
    (let
      [blob : byte_buf.ByteBuf (hex-bytes (& windows-root-blob))]
      (match (windows.parse-element (byte_buf.as-bytes (& blob)))
        [(windows.ElementRestrictionInvalid id certificate)
          (test.assert-i64-eq id 105 "captured chain policy")
          (test.assert-i64-eq
            (byte_buf.len (& certificate))
            1437
            "captured DER")
          (let
            [limits : trust.Limits (trust.default-limits)]
            (match (x509.parse-der
              (byte_buf.as-bytes (& certificate))
              limits.certificate)
              [(x509.CertificateOk _) unit]
              [_ (test.assert-true false "captured DER must parse")]))]
        [_ (test.assert-true false "captured Windows registry Blob")]))
    (let
      [server : byte_buf.ByteBuf (server-auth-eku)]
      [filetime : byte_buf.ByteBuf (hex-bytes "00c0b8f0d8e1d601")]
      [deny : byte_buf.ByteBuf (eku-record 122)]
      [issued : byte_buf.ByteBuf (eku-record 127)]
      [extra : byte_buf.ByteBuf
        (record (eku-record 9) 126 1 (byte_buf.as-bytes (& filetime)))]
      (set! extra (byte_buf.append-bytes extra (byte_buf.as-bytes (& deny))))
      (set! extra (byte_buf.append-bytes extra (byte_buf.as-bytes (& issued))))
      (set! extra (record extra 104 1 (byte_buf.as-bytes (& filetime))))
      (set! extra (element 0 extra))
      (match (windows.parse-element (byte_buf.as-bytes (& extra)))
        [(windows.ElementOk parsed)
          (test.assert-i64-eq
            (restrictions-len (& parsed))
            3
            "three restrictions")
          (for [item (& parsed.restrictions)]
            (match item
              [(trust.EkuAllow list)
                (test.assert-true
                  (trust.bytes-equal?
                    (byte_buf.as-bytes list)
                    (byte_buf.as-bytes (& server)))
                  "allow list")]
              [(trust.DisallowedAfter ticks _ (trust.OnlyUsages list))
                (test.assert-i64-eq ticks 0x01d6e1d8f0b8c000 "FILETIME bytes")
                (test.assert-true
                  (trust.bytes-equal?
                    (byte_buf.as-bytes list)
                    (byte_buf.as-bytes (& server)))
                  "cutoff scope")]
              [_ (test.assert-true false "paired property decoded")]))
          (let
            [items (restrictions.view (& parsed.restrictions))]
            (match (& (array-ref items 1))
              [(trust.DisallowedAfter _ (trust.ValidationTime) _) unit]
              [_ (test.assert-true false "Disable uses validation time")])
            (match (& (array-ref items 2))
              [(trust.DisallowedAfter _ (trust.Issuance) _) unit]
              [_ (test.assert-true false "NotBefore uses issuance time")]))]
        [_ (test.assert-true false "restricted element")]))
    (for [id (array (cast 9 : i64) 83 84 104 105 122 126 127 128)]
      (let
        [junk : byte_buf.ByteBuf (hex-bytes "0500")]
        [bad : byte_buf.ByteBuf
          (element 0 (record (byte_buf.new) id 1 (byte_buf.as-bytes (& junk))))]
        (match (windows.parse-element (byte_buf.as-bytes (& bad)))
          [(windows.ElementRestrictionInvalid property _)
            (test.assert-i64-eq property id "excluded property id")]
          [_ (test.assert-true false "undecodable restricting property")])))
    unit))

(define (restrictions-len [parsed : (& windows.Element)]) : i64
  (restrictions.len (& parsed.restrictions)))

;; Fake hives. Each store is a string of entry codes; `scenario` selects:
;; 0 union, 1 current-user disabled, 2 AuthRoot disabled, 3 undecodable
;; restriction, 4 excluded HKCU root followed by AuthRoot denied, 5 truncated ROOT blob, 6 missing Blob,
;; 7 bad Flags, 8 missing stores, 9 empty Root, 10 malformed disallowed DER,
;; 11 all roots excluded, 12 additional policy and enterprise Root stores,
;; 13 legacy roots with a root program policy on one of their copies.
(define (store-entries-for [scenario : i64] [path : (& str)]) : String
  (cond
    [(string.eq
        path
        "Software\\Microsoft\\SystemCertificates\\Root\\Certificates")
      (if (= scenario 4)
        "G"
        "c")]
    [(string.eq
        path
        "SOFTWARE\\Microsoft\\SystemCertificates\\ROOT\\Certificates")
      (match scenario
        [5 "ta"]
        [13 "baGE"]
        [_ "ba"])]
    [(string.eq
        path
        "SOFTWARE\\Microsoft\\SystemCertificates\\AuthRoot\\Certificates")
      (match scenario
        [3 "xd"]
        [13 "Bdge"]
        [_ "Bd"])]
    [(string.eq
        path
        "SOFTWARE\\Microsoft\\SystemCertificates\\Disallowed\\Certificates")
      (if (= scenario 10)
        "z"
        "d")]
    [(and
        (= scenario 12)
        (string.contains path "Root\\Certificates")
        (or
          (string.contains path "Policies\\Microsoft")
          (string.contains path "EnterpriseCertificates")))
      "B"]
    [else ""]))

;; Entry code -> blob: a/b/c/d plain fixtures 0..3, B fixture 1 with an EKU
;; allow list, g/G the legacy root without/with a policy, x fixture 1 with an
;; undecodable EKU list, t truncated.
(define (entry-blob [code : char]) : byte_buf.ByteBuf
  (match code
    ['a' (element 0 (byte_buf.new))]
    ['b' (element 1 (byte_buf.new))]
    ['c' (element 2 (byte_buf.new))]
    ['d' (element 3 (byte_buf.new))]
    ['B' (element 1 (eku-record 9))]
    ['g' (legacy-element (& go-daddy-class2-hex) false)]
    ['G' (legacy-element (& go-daddy-class2-hex) true)]
    ['e' (legacy-element (& ec-acc-hex) false)]
    ['E' (legacy-element (& ec-acc-hex) true)]
    ['z'
      (let
        [junk : byte_buf.ByteBuf (hex-bytes "0500")]
        (record (byte_buf.new) 32 1 (byte_buf.as-bytes (& junk))))]
    ['x'
      (let
        [junk : byte_buf.ByteBuf (hex-bytes "0500")]
        (element 1 (record (byte_buf.new) 9 1 (byte_buf.as-bytes (& junk)))))]
    [_
      (let
        [whole : byte_buf.ByteBuf (element 0 (byte_buf.new))]
        (byte_buf.from-bytes
          (byte_buf.bytes-slice-view (byte_buf.as-bytes (& whole)) 0 20)))]))

(define (current-user? [hive : windows.Hive]) : bool
  (match hive
    [(windows.CurrentUser) true]
    [(windows.Machine) false]))

;; Fakes check that HKCU paths (spelled `Software\...`) use the user hive and
;; honour the caller caps.
(define (fake-registry [scenario : i64]) : windows.Registry
  (windows.Registry
    (lambda ([hive : windows.Hive] [path : String] [cap : i64]) : windows.KeyList
      (cond
        [(!=
            (current-user? hive)
            (string.is-string-prefix-at (& path) "Software\\" 0))
          (windows.KeysFailed 99)]
        [(and (= scenario 4) (string.contains (& path) "AuthRoot"))
          (windows.KeysDenied)]
        [else
          (let
            [codes : String (store-entries-for scenario (& path))]
            [names : strings.Vec (strings.with-capacity 0)]
            (for [index (iterator.range 0 (string-length (& codes)))]
              (strings.push-ref!
                (&mut names)
                (string.substring (& codes) index 1)))
            (cond
              [(= scenario 8) (windows.KeysMissing)]
              [(= scenario 9) (windows.Keys (strings.with-capacity 0))]
              [(= scenario 11)
                (if (string.contains (& path) "AuthRoot")
                  (let
                    [only : strings.Vec (strings.with-capacity 1)]
                    (strings.push-ref! (&mut only) "x")
                    (windows.Keys only))
                  (windows.KeysMissing))]
              [(= (string-length (& codes)) 0) (windows.KeysMissing)]
              [(> (string-length (& codes)) cap) (windows.KeysTooMany)]
              [else (windows.Keys names)]))]))
    (lambda ([hive : windows.Hive] [path : String] [name : String] [cap : i64]) : windows.ValueRead
      (cond
        [(!=
            (current-user? hive)
            (string.is-string-prefix-at (& path) "Software\\" 0))
          (windows.ValueFailed 99)]
        [(string.eq (& name) "Flags")
          (match scenario
            [1 (windows.Value (hex-bytes "01000000"))]
            [2 (windows.Value (hex-bytes "08000000"))]
            [7 (windows.Value (hex-bytes "0100"))]
            [_ (windows.ValueMissing)])]
        [(and (= scenario 6) (string.contains (& path) "ROOT\\Certificates\\b"))
          (windows.ValueMissing)]
        [else
          (let
            [blob : byte_buf.ByteBuf
              (entry-blob
                (string.char-at (& path) (- (string-length (& path)) 1)))]
            (if (> (byte_buf.len (& blob)) cap)
              (windows.ValueTooLarge)
              (windows.Value blob)))]))))

(define (expect-system
  [scenario : i64]
  [count : i64]
  [skipped : i64]
  [message : String]) : trust.Anchors
  (match (windows.system-anchors
    (& (fake-registry scenario))
    (trust.default-limits))
    [(windows.SystemOk loaded)
      (test.assert-i64-eq
        (trust.count (& loaded.anchors))
        count
        (string.copy (& message)))
      (test.assert-i64-eq (excluded.len (& loaded.excluded)) skipped message)
      loaded.anchors]
    [(windows.SystemErr error _)
      (test.assert-true
        false
        (str_cat.str-cat message ": " (trust.error-message (& error))))
      (trust.empty)]))

(define (expect-system-error
  [scenario : i64]
  [kind : String]
  [source : String]
  [message : String]) : unit
  (match (windows.system-anchors
    (& (fake-registry scenario))
    (trust.default-limits))
    [(windows.SystemOk _)
      (test.assert-true false (str_cat.str-cat message ": loaded"))]
    [(windows.SystemErr error _)
      (test.assert-string-eq
        (& (kind-name (& error.kind)))
        (& kind)
        (string.copy (& message)))
      (test.assert-string-eq
        (& (source-name (& error.source)))
        (& source)
        message)]))

(define (registry-tests) : unit
  ;; HKCU Root c, ROOT a b, AuthRoot B d, Disallowed d: d is removed, the two
  ;; copies of b merge and keep AuthRoot's EKU restriction.
  (let
    [set : trust.Anchors (expect-system 0 3 0 "store union")]
    (test.assert-string-eq
      (& (anchor-source (& set) 0))
      "store:HKCU\\Software\\Microsoft\\SystemCertificates\\Root"
      "store order")
    (test.assert-i64-eq
      (anchor-restrictions (& set) 2)
      1
      "duplicate gains the store restriction"))
  (expect-system 1 2 0 "current-user roots disabled")
  (expect-system 2 3 0 "AuthRoot alone disabled")
  (expect-system 12 3 0 "all physical Root stores contribute")
  (expect-system 3 2 1 "undecodable restriction excludes the anchor everywhere")
  (let
    [set : trust.Anchors
      (expect-system 13 3 2 "root program policy on legacy roots")]
    [ec-acc : byte_buf.ByteBuf (hex-bytes (& ec-acc-hex))]
    [limits : trust.Limits (trust.default-limits)]
    (test.assert-i64-eq
      (trust.find-der (& set) (byte_buf.as-bytes (& ec-acc)))
      -1
      "EC-ACC excluded across both stores")
    (for [peer-limits (array (x509.default-limits) limits.certificate)]
      (match (x509.parse-der (byte_buf.as-bytes (& ec-acc)) peer-limits)
        [(x509.CertificateErr issue)
          (match (& issue.kind)
            [(der.InvalidValue)
              (test.assert-i64-eq issue.offset 15 "EC-ACC peer serial")]
            [_ (test.assert-true false "EC-ACC peer error kind")])]
        [_
          (test.assert-true false "peer accepted a negative certificate serial")]))
    (expect-count
      (trust.load-der
        (trust.empty)
        "EC-ACC"
        (byte_buf.as-bytes (& ec-acc))
        limits)
      1
      "canonical signed anchor serial")
    ;; Introduce a redundant negative sign octet without changing any lengths.
    (set! ec-acc (byte_buf.set! ec-acc 15 (cast 255 : u8)))
    (set! ec-acc (byte_buf.set! ec-acc 16 (cast 128 : u8)))
    (expect-error
      (trust.load-der
        (trust.empty)
        "EC-ACC"
        (byte_buf.as-bytes (& ec-acc))
        limits)
      "malformed"
      "explicit:EC-ACC"
      "nonminimal signed anchor serial"))
  (match (windows.system-anchors (& (fake-registry 4)) (trust.default-limits))
    [(windows.SystemErr error skipped)
      (test.assert-string-eq
        (& (kind-name (& error.kind)))
        "denied"
        "denied store")
      (test.assert-string-eq
        (& (source-name (& error.source)))
        "store:HKLM\\SOFTWARE\\Microsoft\\SystemCertificates\\AuthRoot"
        "later enumeration failure")
      (let
        [items (excluded.view (& skipped))]
        (test.assert-i64-eq (length items) 1 "prior exclusion count")
        (for [item items]
          (test.assert-string-eq
            (& item.store)
            "HKCU\\Software\\Microsoft\\SystemCertificates\\Root"
            "prior store")
          (test.assert-string-eq (& item.entry) "G" "prior entry")
          (test.assert-i64-eq item.property 83 "prior property")))]
    [_ (test.assert-true false "access denied after exclusion")])
  (expect-system-error
    5
    "malformed"
    "store:HKLM\\SOFTWARE\\Microsoft\\SystemCertificates\\ROOT"
    "truncated blob")
  (expect-system-error
    6
    "malformed"
    "store:HKLM\\SOFTWARE\\Microsoft\\SystemCertificates\\ROOT"
    "missing Blob")
  (expect-system-error
    7
    "malformed"
    "store:HKLM\\SOFTWARE\\Policies\\Microsoft\\SystemCertificates\\Root\\ProtectedRoots"
    "malformed policy flags")
  (expect-system-error
    8
    "unavailable"
    "store:system Root"
    "no Root store exists")
  (expect-system-error
    9
    "empty"
    "store:system Root"
    "Root store exists but is empty")
  (expect-system-error
    10
    "malformed"
    "store:HKLM\\SOFTWARE\\Microsoft\\SystemCertificates\\Disallowed"
    "invalid DER in Disallowed")
  (match (windows.system-anchors (& (fake-registry 11)) (trust.default-limits))
    [(windows.SystemErr error skipped)
      (test.assert-string-eq
        (& (kind-name (& error.kind)))
        "empty"
        "all roots excluded")
      (let
        [items (excluded.view (& skipped))]
        (test.assert-i64-eq (length items) 1 "excluded diagnostic count")
        (test.assert-string-eq
          (& (array-ref items 0).entry)
          "x"
          "excluded entry")
        (test.assert-i64-eq (array-ref items 0).property 9 "excluded property"))]
    [_
      (test.assert-true
        false
        "excluded sole entry does not produce a trusted set")])
  (for [cap (iterator.range 0 4)]
    (let
      [limits : trust.Limits (trust.default-limits)]
      (cond
        [(= cap 0) (set! limits.max-anchors 2)]
        [(= cap 1) (set! limits.max-input-bytes 1)]
        [(= cap 2) (set! limits.max-total-bytes 1500)]
        [else (set! limits.max-restrictions 0)])
      (match (windows.system-anchors (& (fake-registry 0)) limits)
        [(windows.SystemErr error _)
          (test.assert-string-eq
            (& (kind-name (& error.kind)))
            "limit"
            "registry cap")]
        [_ (test.assert-true false "registry cap overflow")])))
  unit)

(define (main) : i64
  (explicit-tests)
  (explicit-error-tests)
  (restriction-tests)
  (linux-tests)
  (parser-tests)
  (anchor-aki-serial-tests)
  (registry-tests)
  42)