(import stdlib.byte_buf)
(import stdlib.crypto_rsa_verify as rsa_verify)
(import stdlib.iterator)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.test)
(import stdlib.vector)
(import stdlib.x509)
(import stdlib.x509_path as path)
(import stdlib.x509_trust as trust)
(import (vector.vector x509.Certificate core) as certificates)
(import (vector.vector i64 core) as indices)
(import (vector.vector trust.Restriction core) as restrictions)
(import (vector.vector trust.Anchor core) as anchor-items)

(include-str chains-text "stdlib/tests/fixtures/x509_path/chains.in")
(include-str limbo-text "stdlib/tests/fixtures/x509_path/limbo.in")
(include-str github-text "stdlib/tests/fixtures/x509_path/github.in")

;; 2027-01-01T00:00:00Z, inside every generated certificate's validity.
(define now : i64
  1798761600000)

;; Generated leaves: notBefore 2026-06-01T00:00:00Z, notAfter 2028-06-01.
(define leaf-not-before : i64
  1780272000000)
(define leaf-not-after : i64
  1843430400000)

(define (hex-nibble [code : char]) : i64
  (let
    [number : i64 (cast code : i64)]
    (if (<= number 57)
      (- number 48)
      (- number 87))))

(define (hex-bytes [text : (& str)] [start : i64] [end : i64]) : byte_buf.ByteBuf
  (let
    [count : i64 (/ (- end start) 2)]
    [out : byte_buf.ByteBuf (byte_buf.with-capacity count)]
    (for [index (iterator.range 0 count)]
      (set!
        out
        (byte_buf.push
          out
          (cast
            (+
              (* 16 (hex-nibble (string.char-at text (+ start (* 2 index)))))
              (hex-nibble (string.char-at text (+ start (+ (* 2 index) 1)))))
            : u8))))
    out))

(define (line-end [text : (& str)] [start : i64]) : i64
  (let
    [end : i64 (string.index-of-byte text start (cast 10 : u8))]
    (if (< end 0)
      (string-length text)
      end)))

;; DER of the named generated or captured certificate (`name hex` lines).
(define (fixture-der [name : (& str)]) : byte_buf.ByteBuf
  (if (and
    (> (string-length name) 7)
    (string.eq (string.slice-view name 0 7) "github_"))
    (find-fixture (& github-text) name)
    (find-fixture (& chains-text) name)))

(define (find-fixture [text : (& t str)] [name : (& n str)]) : byte_buf.ByteBuf
  (let
    [position : i64 0]
    [width : i64 (string-length name)]
    (while (< position (string-length text))
      (let
        [end : i64 (line-end text position)]
        (when
          (and
            (> (- end position) width)
            (= (string.char-at text (+ position width)) ' ')
            (string.eq (string.slice-view text position width) name))
          (return (hex-bytes text (+ position (+ width 1)) end)))
        (set! position (+ end 1))))
    (test.assert-true
      false
      (str_cat.str-cat "missing fixture " (string.copy name)))
    (byte_buf.new)))

(define (parse [der : (& byte_buf.ByteBuf)]) : x509.Certificate
  (match (x509.parse-der (byte_buf.as-bytes der) (x509.default-limits))
    [(x509.CertificateOk certificate) certificate]
    [(x509.CertificateErr _)
      (test.assert-true false "fixture parses")
      (x509.empty-certificate)]))

(define (fixture [name : (& str)]) : x509.Certificate
  (parse (& (fixture-der name))))

;; Space-separated name lists.
(define (word-count [text : (& str)]) : i64
  (let
    [count : i64 0]
    [inside : bool false]
    (for [index (iterator.range 0 (string-length text))]
      (if (= (string.char-at text index) ' ')
        (set! inside false)
        (when (not inside) (set! inside true) (set! count (+ count 1)))))
    count))

(define (word-at [text : (& str)] [wanted : i64]) : String
  (let
    [count : i64 -1]
    [start : i64 0]
    [index : i64 0]
    [limit : i64 (string-length text)]
    (while (< index limit)
      (if (= (string.char-at text index) ' ')
        (set! index (+ index 1))
        (begin
          (set! start index)
          (while (and (< index limit) (!= (string.char-at text index) ' '))
            (set! index (+ index 1)))
          (set! count (+ count 1))
          (when
            (= count wanted)
            (return (string.slice text start (- index start)))))))
    ""))

(define (peers-of [names : (& str)]) : certificates.Vec
  (let
    [out : certificates.Vec (certificates.with-capacity 0)]
    (for [index (iterator.range 0 (word-count names))]
      (certificates.push-ref! (&mut out) (fixture (& (word-at names index)))))
    out))

(define (load-anchor
  [set : trust.Anchors]
  [der : (& byte_buf.ByteBuf)]
  [label : String]) : trust.Anchors
  (match (trust.load-der
    set
    label
    (byte_buf.as-bytes der)
    (trust.default-limits))
    [(trust.AnchorsOk loaded) loaded]
    [(trust.AnchorsErr error)
      (test.assert-true false (trust.error-message (& error)))
      (trust.empty)]))

(define (anchors-of [names : (& str)]) : trust.Anchors
  (let
    [out : trust.Anchors (trust.empty)]
    (for [index (iterator.range 0 (word-count names))]
      (let
        [name : String (word-at names index)]
        (set! out (load-anchor out (& (fixture-der (& name))) name))))
    out))

;; "ok" or the failure reason name.
(define (outcome [result : (& path.Result)]) : String
  (match result
    [(path.PathOk _) "ok"]
    [(path.PathErr error) (path.reason-name (& error.reason))]))

(define (position [result : (& path.Result)]) : i64
  (match result
    [(path.PathOk verified) (indices.len (& verified.intermediates))]
    [(path.PathErr error) error.position]))

(define (run
  [leaf : (& c x509.Certificate)]
  [peers : (& c certificates.Vec)]
  [anchors : (& c trust.Anchors)]
  [limits : path.Limits]
  [at : i64]) : path.Result
  (path.validate leaf (certificates.view peers) anchors limits at))

;; Validate fixture `leaf` with `peers` under `anchors` and check the outcome
;; and position (intermediate count on success).
(define (expect
  [leaf : (& str)]
  [peers : (& str)]
  [anchors : (& str)]
  [limits : path.Limits]
  [at : i64]
  [expected : (& str)]
  [expected-position : i64]) : unit
  (let
    [certificate : x509.Certificate (fixture leaf)]
    [set : trust.Anchors (anchors-of anchors)]
    [items : certificates.Vec (peers-of peers)]
    [result : path.Result (run (& certificate) (& items) (& set) limits at)]
    [label : String
      (str_cat.str-cat (string.copy leaf) " via [" (string.copy peers) "]")]
    (test.assert-string-eq
      (& (outcome (& result)))
      expected
      (string.copy (& label)))
    (test.assert-i64-eq
      (position (& result))
      expected-position
      (str_cat.str-cat (string.copy (& label)) " position"))))

(define (chain-tests) : unit
  (let
    [limits : path.Limits (path.default-limits)]
    ;; Valid baseline chains.
    (expect "r_leaf" "r_int" "r_root" limits now "ok" 1)
    (expect "e_leaf" "e_int" "e_root" limits now "ok" 1)
    (expect "cp_leaf" "r_int" "r_root" limits now "ok" 1)
    (expect "nc_ok" "nc_int" "r_root" limits now "ok" 1)
    (expect "d_leaf" "d1 d2 d3 d4 d5 d6" "r_root" limits now "ok" 6)
    (expect "d_leaf" "d6 d5 d4 d3 d2 d1" "r_root" limits now "ok" 6)
    ;; Byte-identical duplicates count once; the leaf may be repeated.
    (expect "r_leaf" "r_int r_leaf r_int" "r_root" limits now "ok" 1)
    ;; Untrusted or missing issuers.
    (expect "r_leaf" "" "r_root" limits now "no-trusted-issuer" -1)
    (expect "r_leaf" "r_int" "e_root" limits now "no-trusted-issuer" -1)
    (expect "e_leaf" "r_int" "r_root" limits now "no-trusted-issuer" -1)
    (expect "r_leaf" "r_other" "r_root" limits now "no-trusted-issuer" -1)
    ;; Validity boundaries are inclusive to the end of the notAfter second.
    (expect "r_leaf" "r_int" "r_root" limits leaf-not-before "ok" 1)
    (expect
      "r_leaf"
      "r_int"
      "r_root"
      limits
      (- leaf-not-before 1)
      "not-yet-valid"
      0)
    (expect "r_leaf" "r_int" "r_root" limits (+ leaf-not-after 999) "ok" 1)
    (expect
      "r_leaf"
      "r_int"
      "r_root"
      limits
      (+ leaf-not-after 1000)
      "expired"
      0)
    ;; Policy failures.
    (expect "noca_leaf" "noca_int" "r_root" limits now "not-ca" 1)
    (expect
      "sub_leaf"
      "sub_int r_int"
      "r_root"
      limits
      now
      "path-length-exceeded"
      2)
    (expect "client_leaf" "r_int" "r_root" limits now "server-auth-missing" 0)
    (expect
      "client_int_leaf"
      "client_int"
      "r_root"
      limits
      now
      "server-auth-missing"
      1)
    (expect "ku_leaf" "r_int" "r_root" limits now "key-usage-missing" 0)
    (expect
      "crit_leaf"
      "r_int"
      "r_root"
      limits
      now
      "unknown-critical-extension"
      0)
    (expect
      "pc_leaf"
      "pc_int"
      "r_root"
      limits
      now
      "unsupported-policy-constraint"
      1)
    ;; Unsupported signature algorithms are never verified.
    (expect "ed_leaf" "ed_int" "r_root" limits now "unsupported-algorithm" 0)
    ;; Name constraints.
    (expect "nc_dns" "nc_int" "r_root" limits now "name-not-permitted" 0)
    (expect "nc_suffix" "nc_int" "r_root" limits now "name-not-permitted" 0)
    (expect "nc_excl" "nc_int" "r_root" limits now "name-excluded" 0)
    (expect "nc_wild" "nc_int" "r_root" limits now "name-excluded" 0)
    ;; One final root dot on a name or base is dropped, as
    ;; x509.service-identity drops it.
    (expect "nc_dot" "nc_int" "r_root" limits now "ok" 1)
    (expect "ncx_ok" "ncx_int" "e_root" limits now "ok" 1)
    (expect "ncx_dot" "ncx_int" "e_root" limits now "name-excluded" 0)
    (expect "ncx_wild" "ncx_int" "e_root" limits now "name-excluded" 0)
    (expect "ncxd_leaf" "ncxd_int" "e_root" limits now "name-excluded" 0)
    (expect "nc_ip" "nc_int" "r_root" limits now "name-not-permitted" 0)
    (expect
      "ncdir_leaf"
      "ncdir_int"
      "r_root"
      limits
      now
      "unsupported-name-constraint"
      0)
    ;; Search bounds.
    (expect "cyc_leaf" "cyc_a cyc_b" "r_root" limits now "cycle" 3)
    (expect
      "d_leaf"
      "d1 d2 d3 d4 d5 d6"
      "r_root"
      (path.Limits 4 64 32)
      now
      "depth-exceeded"
      5)
    ;; Wrong-key Fan CA edges fail their signature as they are taken, so the
    ;; default budget reaches the true cycle; a budget of four does not.
    (expect "fan_leaf" "fan1 fan2 fan3 fan4 fan5" "r_root" limits now "cycle" 2)
    (expect
      "fan_leaf"
      "fan1 fan2 fan3 fan4 fan5"
      "r_root"
      (path.Limits 8 4 32)
      now
      "budget-exhausted"
      -1)
    (expect
      "r_leaf"
      "r_int"
      "r_root"
      (path.Limits 33 64 32)
      now
      "invalid-limit"
      -1)
    (expect
      "r_leaf"
      "r_int"
      "r_root"
      (path.Limits 8 0 32)
      now
      "invalid-limit"
      -1)
    (expect
      "r_leaf"
      "r_int"
      "r_root"
      (path.Limits 8 64 257)
      now
      "invalid-limit"
      -1)
    (expect
      "r_leaf"
      "r_int"
      "r_root"
      (path.Limits 8 64 -1)
      now
      "invalid-limit"
      -1)
    (expect
      "r_leaf"
      "r_int"
      "r_root"
      (path.Limits 8 64 0)
      now
      "too-many-peers"
      -1)
    unit))

;; `count` distinct peers that issue nothing here (d1 with its last two
;; signature bytes varied), then r_int.
(define (many-peers [count : i64]) : certificates.Vec
  (let
    [base : byte_buf.ByteBuf (fixture-der "d1")]
    [last : i64 (- (byte_buf.len (& base)) 1)]
    [out : certificates.Vec (certificates.with-capacity 0)]
    (for [index (iterator.range 0 count)]
      (let
        [copy : byte_buf.ByteBuf
          (byte_buf.from-bytes (byte_buf.as-bytes (& base)))]
        (set! copy (byte_buf.set! copy last (cast (bit-and index 255) : u8)))
        (set! copy (byte_buf.set! copy (- last 1) (cast (shr index 8) : u8)))
        (certificates.push-ref! (&mut out) (parse (& copy)))))
    (certificates.push-ref! (&mut out) (fixture "r_int"))
    out))

;; The peer cap fails closed before any search; at the hard ceiling the
;; search still finds the path behind 255 non-chaining peers.
(define (many-peers-tests) : unit
  (let
    [leaf : x509.Certificate (fixture "r_leaf")]
    [set : trust.Anchors (anchors-of "r_root")]
    [items : certificates.Vec (many-peers 255)]
    [over : certificates.Vec (many-peers 4000)]
    (let
      [result : path.Result
        (run (& leaf) (& items) (& set) (path.default-limits) now)]
      (test.assert-string-eq
        (& (outcome (& result)))
        "too-many-peers"
        "256 peers over the default cap")
      (test.assert-i64-eq (position (& result)) -1 "peer cap position"))
    (let
      [result : path.Result
        (run (& leaf) (& items) (& set) (path.Limits 8 64 256) now)]
      (test.assert-string-eq
        (& (outcome (& result)))
        "ok"
        "256 peers at the hard cap")
      (match result
        [(path.PathOk verified)
          (test.assert-i64-eq
            (indices.get (& verified.intermediates) 0 -1)
            255
            "r_int found after 255 peers")]
        [(path.PathErr _) unit]))
    (let
      [result : path.Result
        (run (& leaf) (& over) (& set) (path.Limits 8 64 256) now)]
      (test.assert-string-eq
        (& (outcome (& result)))
        "too-many-peers"
        "4001 peers over the hard cap"))
    unit))

;; Check the matcher directly too, including malformed inputs the certificate
;; parser would reject before reaching signature policy.
(define (reject-pss [hex : (& str)] [label : String]) : unit
  (let
    [der (hex-bytes hex 0 (string-length hex))]
    [parameters (byte_buf.as-bytes (& der))]
    (test.assert-true
      (not
        (or
          (path.pss-parameters? parameters (& (rsa_verify.RsaSha256)))
          (path.pss-parameters? parameters (& (rsa_verify.RsaSha384)))))
      label)))

(define (pss-tests) : unit
  (let
    [limits (path.default-limits)]
    ;; Hash and MGF1 hash parameters, respectively: absent (a) or NULL (n).
    ;; p_leaf and q_leaf carry two NULLs.
    (expect "p_leaf" "p_int" "r_root" limits now "ok" 1)
    (expect "pss256_aa" "q_int" "q_root" limits now "ok" 1)
    (expect "pss256_an" "q_int" "q_root" limits now "ok" 1)
    (expect "pss256_na" "q_int" "q_root" limits now "ok" 1)
    (expect "q_leaf" "q_int" "q_root" limits now "ok" 1)
    (expect "pss384_aa" "q_int" "q_root" limits now "ok" 1)
    (expect "pss384_an" "q_int" "q_root" limits now "ok" 1)
    (expect "pss384_na" "q_int" "q_root" limits now "ok" 1)
    (expect "qsalt_leaf" "q_int" "q_root" limits now "unsupported-algorithm" 0)
    (expect "qmgf_leaf" "q_int" "q_root" limits now "unsupported-algorithm" 0)
    (reject-pss
      "302ca00b30090609608648016503040201a118301606092a864886f70d01010830090609608648016503040201a203020120"
      "incorrect outer and nested lengths")
    (reject-pss
      "3030a00d300b0609608648016503040202a11a301806092a864886f70d01010830090609608648016503040202a203020130"
      "short nested MGF1 hash length")
    (reject-pss
      "3030a00d300b0609608648016503040201a11a301806092a864886f70d010108300b0609608648016503040201a2030201200500"
      "trailing NULL after parameters")
    (reject-pss
      "3032a00f300d06096086480165030402010400a11a301806092a864886f70d010108300b0609608648016503040201a203020120"
      "OCTET STRING instead of NULL")
    (reject-pss
      "3030a00d300b0609608648016503040201a11a301806092a864886f70d010108300b0609608648016503040202a203020120"
      "SHA-256 with MGF1-SHA-384")
    (reject-pss
      "3030a00d300b0609608648016503040201a11a301806092a864886f70d010108300b0609608648016503040201a203020130"
      "SHA-256 with salt length 48")
    (reject-pss
      "3035a00d300b0609608648016503040201a11a301806092a864886f70d010108300b0609608648016503040201a203020120a303020102"
      "unsupported trailer field")))

;; SHA-384 and P-384: every curve/hash pair X.509 allows, then algorithms that
;; must be reported as unsupported or mismatched rather than as untrusted.
(define (sha384-tests) : unit
  (let
    [limits : path.Limits (path.default-limits)]
    (expect "sha384_leaf" "r_int" "r_root" limits now "ok" 1)
    (expect "k_leaf" "k_int" "k_root" limits now "ok" 1)
    (expect "k256_leaf" "k_int" "k_root" limits now "ok" 1)
    (expect "m_leaf" "m_int" "k_root" limits now "ok" 1)
    ;; SHA-512 with RSA and with P-384, and a P-521 issuer.
    (expect "q512_leaf" "q_int" "q_root" limits now "unsupported-algorithm" 0)
    (expect "k512_leaf" "k_int" "k_root" limits now "unsupported-algorithm" 0)
    (expect "w_leaf" "" "w_root" limits now "unsupported-algorithm" 0)
    ;; An RSA signature offered an EC issuer of the same name, and the reverse.
    (expect "z_leaf" "k_int" "k_root" limits now "algorithm-key-mismatch" 0)
    (expect "y_leaf" "q_int" "q_root" limits now "algorithm-key-mismatch" 0)
    ;; The trust failure keeps its own reason.
    (expect "k_leaf" "k_int" "e_root" limits now "no-trusted-issuer" -1)
    ;; Both signature AlgorithmIdentifiers changed: SHA-384 to SHA-256, then
    ;; the RSA NULL parameters to an empty OCTET STRING.
    (expect-changed
      "k_leaf"
      "k_int"
      "k_root"
      "2a8648ce3d040303"
      "2a8648ce3d040302"
      "bad-signature")
    (expect-changed
      "sha384_leaf"
      "r_int"
      "r_root"
      "2a864886f70d01010c0500"
      "2a864886f70d01010c0400"
      "unsupported-algorithm")))

;; Replace every occurrence of the bytes `from` with the equally long `to`.
(define (replace-bytes
  [der : (& byte_buf.ByteBuf)]
  [from : (& str)]
  [to : (& str)]) : byte_buf.ByteBuf
  (let
    [out (byte_buf.from-bytes (byte_buf.as-bytes der))]
    [old (hex-bytes from 0 (string-length from))]
    [new (hex-bytes to 0 (string-length to))]
    [width : i64 (byte_buf.len (& old))]
    [changes : i64 0]
    (for [at (iterator.range 0 (+ 1 (- (byte_buf.len der) width)))]
      (when
        (trust.bytes-equal?
          (byte_buf.bytes-slice-view (byte_buf.as-bytes der) at width)
          (byte_buf.as-bytes (& old)))
        (set! changes (+ changes 1))
        (for [i (iterator.range 0 width)]
          (set! out (byte_buf.set! out (+ at i) (byte_buf.ref (& new) i))))))
    (test.assert-true (> changes 0) "fixture bytes to replace")
    out))

;; Validate `leaf` after replacing bytes in it, under one unchanged peer.
(define (expect-changed
  [leaf : (& str)]
  [peer : (& str)]
  [anchor : (& str)]
  [from : (& str)]
  [to : (& str)]
  [expected : (& str)]) : unit
  (let
    [certificate (parse (& (replace-bytes (& (fixture-der leaf)) from to)))]
    [set : trust.Anchors (anchors-of anchor)]
    [items : certificates.Vec (peers-of peer)]
    [result (run (& certificate) (& items) (& set) (path.default-limits) now)]
    (test.assert-string-eq (& (outcome (& result))) expected (string.copy leaf))))

;; Validate the captured chain `github_<kind>_*` after flipping one bit of its
;; intermediate at `offset`.
(define (github-intermediate-changed
  [leaf-name : (& str)]
  [peer-name : (& str)]
  [anchor-name : (& str)]
  [offset : i64]) : String
  (let
    [leaf : x509.Certificate (fixture leaf-name)]
    [set : trust.Anchors (anchors-of anchor-name)]
    [original (fixture-der peer-name)]
    [changed
      (byte_buf.set!
        (byte_buf.from-bytes (byte_buf.as-bytes (& original)))
        offset
        (bit-xor (byte_buf.ref (& original) offset) (cast 1 : u8)))]
    [items : certificates.Vec (certificates.with-capacity 0)]
    (certificates.push-ref! (&mut items) (parse (& changed)))
    (outcome (& (run (& leaf) (& items) (& set) (path.default-limits) now)))))

;; github.com's two chains as served on 2026-12-11, under the roots of the
;; system store: directly under the Sectigo root, and through the cross-signed
;; copy the server sends under the older USERTrust root.
(define (github-tests) : unit
  (let
    [limits : path.Limits (path.default-limits)]
    (expect
      "github_ec_leaf"
      "github_ec_int github_ec_cross"
      "github_ec_root"
      limits
      now
      "ok"
      1)
    (expect
      "github_ec_leaf"
      "github_ec_int github_ec_cross"
      "github_ec_top"
      limits
      now
      "ok"
      2)
    (expect
      "github_rsa_leaf"
      "github_rsa_int github_rsa_cross"
      "github_rsa_root"
      limits
      now
      "ok"
      1)
    (expect
      "github_rsa_leaf"
      "github_rsa_int github_rsa_cross"
      "github_rsa_top"
      limits
      now
      "ok"
      2)
    (expect
      "github_ec_leaf"
      "github_ec_int github_ec_cross"
      "github_rsa_root"
      limits
      now
      "no-trusted-issuer"
      -1)
    ;; The last signature octet, and one inside the signed serial number.
    (let
      [ec : x509.Certificate (fixture "github_ec_int")]
      [rsa : x509.Certificate (fixture "github_rsa_int")]
      (for [offset
        (iterator.range
          (- (+ ec.signature.start ec.signature.length) 8)
          (+ ec.signature.start ec.signature.length))]
        (test.assert-string-eq
          (&
            (github-intermediate-changed
              "github_ec_leaf"
              "github_ec_int"
              "github_ec_root"
              offset))
          "bad-signature"
          "altered ECDSA intermediate signature"))
      (for [offset
        (iterator.range
          (- (+ rsa.signature.start rsa.signature.length) 8)
          (+ rsa.signature.start rsa.signature.length))]
        (test.assert-string-eq
          (&
            (github-intermediate-changed
              "github_rsa_leaf"
              "github_rsa_int"
              "github_rsa_root"
              offset))
          "bad-signature"
          "altered RSA intermediate signature"))
      (test.assert-string-eq
        (&
          (github-intermediate-changed
            "github_ec_leaf"
            "github_ec_int"
            "github_ec_root"
            (+ ec.serial.start 4)))
        "bad-signature"
        "altered ECDSA intermediate contents")
      (test.assert-string-eq
        (&
          (github-intermediate-changed
            "github_rsa_leaf"
            "github_rsa_int"
            "github_rsa_root"
            (+ rsa.serial.start 4)))
        "bad-signature"
        "altered RSA intermediate contents")
      ;; The P-256 key of the ECDSA intermediate, moved off its curve.
      (test.assert-string-eq
        (&
          (github-intermediate-changed
            "github_ec_leaf"
            "github_ec_int"
            "github_ec_root"
            (- (+ ec.public-key.start ec.public-key.length) 1)))
        "invalid-issuer-key"
        "off-curve issuer point"))))

;; A one-byte change to the leaf signature must fail verification, never parse
;; as something else.
(define (signature-tests) : unit
  (let
    [der : byte_buf.ByteBuf (fixture-der "r_leaf")]
    [last : i64 (- (byte_buf.len (& der)) 1)]
    [set : trust.Anchors (anchors-of "r_root")]
    (let
      [flipped : u8
        (bit-xor (byte_buf.get (& der) last (cast 0 : u8)) (cast 1 : u8))]
      (set! der (byte_buf.set! der last flipped)))
    (let
      [leaf : x509.Certificate (parse (& der))]
      [items : certificates.Vec (peers-of "r_int")]
      [result : path.Result
        (run (& leaf) (& items) (& set) (path.default-limits) now)]
      (test.assert-string-eq
        (& (outcome (& result)))
        "bad-signature"
        "flipped signature")
      (test.assert-i64-eq (position (& result)) 0 "flipped signature position"))
    (let
      [ec : byte_buf.ByteBuf (fixture-der "e_int")]
      [ec-last : i64 (- (byte_buf.len (& ec)) 2)]
      [e-root : trust.Anchors (anchors-of "e_root")]
      [leaf : x509.Certificate (fixture "e_leaf")]
      [peers : certificates.Vec (certificates.with-capacity 1)]
      (let
        [flipped : u8
          (bit-xor (byte_buf.get (& ec) ec-last (cast 0 : u8)) (cast 1 : u8))]
        (set! ec (byte_buf.set! ec ec-last flipped)))
      (certificates.push-ref! (&mut peers) (parse (& ec)))
      (let
        [result : path.Result
          (path.validate
            (& leaf)
            (certificates.view (& peers))
            (& e-root)
            (path.default-limits)
            now)]
        (test.assert-string-eq
          (& (outcome (& result)))
          "bad-signature"
          "flipped ECDSA")
        (test.assert-i64-eq (position (& result)) 1 "flipped ECDSA position")))
    unit))

;; r_root carrying `items`, then optionally the unrestricted r_root2.
(define (restricted-anchors [items : restrictions.Vec] [alternative : bool]) : trust.Anchors
  (let
    [root : x509.Certificate (fixture "r_root")]
    [set : trust.Anchors
      (match (trust.add
        (trust.empty)
        (trust.Anchor root (trust.Explicit "restricted") items)
        (trust.default-limits))
        [(trust.AnchorsOk loaded) loaded]
        [(trust.AnchorsErr _) (trust.empty)])]
    (if alternative
      (load-anchor set (& (fixture-der "r_root2")) "plain")
      set)))

(define (restriction-case
  [items : restrictions.Vec]
  [alternative : bool]
  [expected : (& str)]
  [message : String]) : path.Result
  (let
    [set : trust.Anchors (restricted-anchors items alternative)]
    [leaf : x509.Certificate (fixture "r_leaf")]
    [items : certificates.Vec (peers-of "r_int")]
    [result : path.Result
      (run (& leaf) (& items) (& set) (path.default-limits) now)]
    (test.assert-string-eq (& (outcome (& result))) expected message)
    result))

;; `trust.add` refuses an anchor whose EKU list is not a SEQUENCE OF OID.
(define (rejected-restriction [items : restrictions.Vec] [message : String]) : unit
  (match (trust.add
    (trust.empty)
    (trust.Anchor (fixture "r_root") (trust.Explicit "restricted") items)
    (trust.default-limits))
    [(trust.AnchorsOk _) (test.assert-true false message)]
    [(trust.AnchorsErr error)
      (match error.kind
        [(trust.InvalidRestriction) unit]
        [_ (test.assert-true false message)])]))

;; An Anchors built without `trust.add` still fails closed on a malformed list.
(define (unchecked-case [item : trust.Restriction] [message : String]) : unit
  (let
    [items : anchor-items.Vec (anchor-items.with-capacity 1)]
    (anchor-items.push!
      items
      (trust.Anchor (fixture "r_root") (trust.Explicit "restricted") (one item)))
    (let
      [set : trust.Anchors (trust.Anchors items 0)]
      [leaf : x509.Certificate (fixture "r_leaf")]
      [peers : certificates.Vec (peers-of "r_int")]
      [result : path.Result
        (run (& leaf) (& peers) (& set) (path.default-limits) now)]
      (test.assert-string-eq
        (& (outcome (& result)))
        "anchor-eku-restricted"
        message))))

(define (one [item : trust.Restriction]) : restrictions.Vec
  (let
    [out : restrictions.Vec (restrictions.with-capacity 1)]
    (restrictions.push! out item)
    out))

(define (oids [hex : (& str)]) : byte_buf.ByteBuf
  (hex-bytes hex 0 (string-length hex)))

(define server-list : String
  "300a06082b06010505070301")
(define client-list : String
  "300a06082b06010505070302")

;; FILETIME ticks of the leaf notBefore, and of one day earlier.
(define leaf-not-before-ticks : i64
  134247456000000000)
(define day-before-ticks : i64
  134246592000000000)

(define (restriction-tests) : unit
  (restriction-case
    (one (trust.EkuAllow (oids (& server-list))))
    false
    "ok"
    "allow serverAuth")
  (restriction-case
    (one (trust.EkuAllow (oids (& client-list))))
    false
    "anchor-eku-restricted"
    "allow-list without serverAuth")
  (restriction-case
    (one (trust.EkuDeny (oids (& server-list))))
    false
    "anchor-eku-restricted"
    "deny serverAuth")
  (restriction-case
    (one (trust.EkuDeny (oids (& client-list))))
    false
    "ok"
    "deny clientAuth")
  (rejected-restriction
    (one (trust.EkuAllow (oids "0500")))
    "malformed allow-list")
  (rejected-restriction
    (one (trust.EkuDeny (oids "0500")))
    "malformed deny-list")
  (unchecked-case
    (trust.EkuAllow (oids "0500"))
    "unchecked malformed allow-list")
  (unchecked-case (trust.EkuDeny (oids "0500")) "unchecked malformed deny-list")
  (restriction-case
    (one
      (trust.DisallowedAfter
        leaf-not-before-ticks
        (trust.Issuance)
        (trust.AllUsages)))
    false
    "anchor-disallowed-after"
    "leaf notBefore at disallowed-after")
  (restriction-case
    (one
      (trust.DisallowedAfter
        (+ leaf-not-before-ticks 10000)
        (trust.Issuance)
        (trust.AllUsages)))
    false
    "ok"
    "leaf notBefore before disallowed-after")
  (restriction-case
    (one
      (trust.DisallowedAfter
        day-before-ticks
        (trust.Issuance)
        (trust.AllUsages)))
    false
    "anchor-disallowed-after"
    "leaf after disallowed-after")
  (for [clock (array (trust.Issuance) (trust.ValidationTime))]
    (let
      [at : i64
        (match clock
          [(trust.Issuance) leaf-not-before-ticks]
          [(trust.ValidationTime) (* (+ now 11644473600000) 10000)])]
      (restriction-case
        (one
          (trust.DisallowedAfter
            at
            clock
            (trust.OnlyUsages (oids (& client-list)))))
        false
        "ok"
        "TLS unaffected by same-copy clientAuth cutoff")
      (restriction-case
        (one
          (trust.DisallowedAfter
            at
            clock
            (trust.OnlyUsages (oids (& server-list)))))
        false
        "anchor-disallowed-after"
        "serverAuth at its cutoff")
      (restriction-case
        (one
          (trust.DisallowedAfter
            (+ at 1)
            clock
            (trust.OnlyUsages (oids (& server-list)))))
        false
        "ok"
        "serverAuth one tick before its cutoff")
      (for [offset (array (cast 0 : i64) 1)]
        (for [reversed (array false true)]
          (let
            [cutoff : trust.Anchors
              (restricted-anchors
                (one
                  (trust.DisallowedAfter (+ at offset) clock (trust.AllUsages)))
                false)]
            [deny : trust.Anchors
              (restricted-anchors
                (one (trust.EkuDeny (oids (& client-list))))
                false)]
            [joined : trust.Result
              (if reversed
                (trust.union deny (& cutoff) (trust.default-limits))
                (trust.union cutoff (& deny) (trust.default-limits)))]
            (match joined
              [(trust.AnchorsOk anchors)
                (let
                  [leaf : x509.Certificate (fixture "r_leaf")]
                  [peers : certificates.Vec (peers-of "r_int")]
                  [result : path.Result
                    (run
                      (& leaf)
                      (& peers)
                      (& anchors)
                      (path.default-limits)
                      now)]
                  (test.assert-i64-eq
                    (trust.count (& anchors))
                    1
                    "exact DER deduplicated")
                  (test.assert-string-eq
                    (& (outcome (& result)))
                    (if (= offset 0)
                      "anchor-disallowed-after"
                      "ok")
                    "an independent deny list cannot narrow the cutoff"))]
              [_ (test.assert-true false "union of scoped restrictions")]))))))
  (let
    [result : path.Result
      (restriction-case
        (one (trust.Unrecognised 99 (oids "0500")))
        false
        "anchor-restriction-unrecognised"
        "unrecognised restriction")]
    (match result
      [(path.PathErr error)
        (test.assert-i64-eq error.position 2 "anchor position")
        (match error.reason
          [(path.AnchorRestrictionUnrecognised id source)
            (test.assert-i64-eq id 99 "property id")
            (match source
              [(trust.Explicit label)
                (test.assert-string-eq (& label) "restricted" "anchor source")]
              [_ (test.assert-true false "explicit source")])]
          [_ (test.assert-true false "unrecognised reason")])]
      [(path.PathOk _) unit]))
  (let
    [result : path.Result
      (restriction-case
        (one (trust.Unrecognised 99 (oids "0500")))
        true
        "ok"
        "alternative unrestricted anchor")]
    (match result
      [(path.PathOk verified)
        (test.assert-i64-eq verified.anchor 1 "second anchor terminates")
        (match verified.revocation
          [(path.RevocationNotChecked) unit])]
      [(path.PathErr _) unit]))
  unit)

;; Result metadata, categories and the clock entry point.
(define (result-tests) : unit
  (let
    [leaf : x509.Certificate (fixture "r_leaf")]
    [set : trust.Anchors (anchors-of "e_root r_root")]
    [peers : certificates.Vec (peers-of "r_other r_int")]
    (match (path.validate
      (& leaf)
      (certificates.view (& peers))
      (& set)
      (path.default-limits)
      now)
      [(path.PathOk verified)
        (test.assert-i64-eq verified.anchor 1 "anchor index")
        (test.assert-i64-eq
          (indices.get (& verified.intermediates) 0 -1)
          1
          "peer index")
        (test.assert-i64-eq
          verified.leaf-spki.start
          leaf.spki.start
          "leaf SPKI start")
        (test.assert-i64-eq
          verified.leaf-spki.length
          leaf.spki.length
          "leaf SPKI length")]
      [(path.PathErr error)
        (test.assert-true false (path.reason-name (& error.reason)))])
    (let
      [result : path.Result
        (path.validate-now
          (& leaf)
          (certificates.view (& peers))
          (& set)
          (path.default-limits))]
      [name : String (outcome (& result))]
      (test.assert-true
        (or
          (string.eq (& name) "ok")
          (string.eq (& name) "expired")
          (string.eq (& name) "clock-unavailable"))
        name))
    (match (path.category (& (path.BadSignature)))
      [(path.Signature) unit]
      [_ (test.assert-true false "signature category")])
    (match (path.category (& (path.ClockUnavailable)))
      [(path.Clock) unit]
      [_ (test.assert-true false "clock category")])
    unit))

;; Expected outcome for each pinned x509-limbo case.
(define (limbo-expected [id : (& str)] [limbo : (& str)]) : String
  (cond
    [(string.eq id "pathlen::intermediate-violates-pathlen-0")
      "path-length-exceeded"]
    [(string.eq id "pathological::intermediate-cycle-distinct-cas") "cycle"]
    [(string.eq id "pathological::pathological-chain-same-subject-distinct-key")
      "budget-exhausted"]
    [(string.eq id "rfc5280::nc::excluded-dns-match") "name-excluded"]
    [(string.eq id "rfc5280::nc::excluded-ipv6-match") "name-excluded"]
    [(string.eq id "rfc5280::nc::intermediate-with-san-rejected-by-root-nc")
      "name-not-permitted"]
    [(string.eq id "rfc5280::nc::restrictive-permits-in-intermediates-widens")
      "name-not-permitted"]
    [(string.eq id "rfc5280::nc::nc-forbids-dnsname-wildcard-san")
      "name-excluded"]
    [(string.eq limbo "SUCCESS") "ok"]
    [else "unexpected-limbo-failure"]))

(define (limbo-run
  [id : (& str)]
  [limbo : (& str)]
  [at : i64]
  [leaf : (& c x509.Certificate)]
  [peers : (& c certificates.Vec)]
  [anchors : (& c trust.Anchors)]) : i64
  ;; Default depth and budget; the peer cap is at its ceiling so the
  ;; 100-certificate pathological case still exercises the search.
  (let
    [result : path.Result
      (path.validate
        leaf
        (certificates.view peers)
        anchors
        (path.Limits 8 64 256)
        at)]
    (test.assert-string-eq
      (& (outcome (& result)))
      (& (limbo-expected id limbo))
      (string.copy id))
    1))

(define (parse-i64 [text : (& str)]) : i64
  (let
    [out : i64 0]
    (for [index (iterator.range 0 (string-length text))]
      (set! out (+ (* out 10) (- (cast (string.char-at text index) : i64) 48))))
    out))

;; Replay limbo.in: `case id expected ms`, then anchor/inter/leaf hex lines.
(define (limbo-tests) : unit
  (limbo-replay (& limbo-text)))

(define (limbo-replay [text : (& t str)]) : unit
  (let
    [position : i64 0]
    [cases : i64 0]
    [id : String ""]
    [limbo : String ""]
    [at : i64 0]
    [anchors : trust.Anchors (trust.empty)]
    [peers : certificates.Vec (certificates.with-capacity 0)]
    (while (< position (string-length text))
      (let
        [end : i64 (line-end text position)]
        [line : String (string.slice text position (- end position))]
        [kind : String (word-at (& line) 0)]
        (cond
          [(string.eq (& kind) "case")
            (set! id (word-at (& line) 1))
            (set! limbo (word-at (& line) 2))
            (set! at (parse-i64 (& (word-at (& line) 3))))
            (set! anchors (trust.empty))
            (set! peers (certificates.with-capacity 0))]
          [(string.eq (& kind) "anchor")
            (set!
              anchors
              (load-anchor
                anchors
                (& (hex-bytes text (+ position 7) end))
                (string.copy (& id))))]
          [(string.eq (& kind) "inter")
            (certificates.push-ref!
              (&mut peers)
              (parse (& (hex-bytes text (+ position 6) end))))]
          [(string.eq (& kind) "leaf")
            (let
              [leaf : x509.Certificate
                (parse (& (hex-bytes text (+ position 5) end)))]
              (set!
                cases
                (+
                  cases
                  (limbo-run (& id) (& limbo) at (& leaf) (& peers) (& anchors)))))]
          [else unit])
        (set! position (+ end 1))))
    (test.assert-i64-eq cases 17 "limbo cases")
    unit))

(define (main) : i64
  (chain-tests)
  (many-peers-tests)
  (signature-tests)
  (sha384-tests)
  (pss-tests)
  (github-tests)
  (restriction-tests)
  (result-tests)
  (limbo-tests)
  42)