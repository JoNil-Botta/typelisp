;# Strict lookup-domain conversion under the pinned Unicode 12 IDNA2008
;# profile. The canonical ASCII identity omits the optional root dot.
;# Input requiring application mapping is rejected.
;#
;# ```typelisp
;# (import stdlib.net_idna as idna)
;# (import stdlib.string)
;# (define (main) : i64
;#   (match (idna.to-ascii "bücher.Example.")
;#     [(Ok domain)
;#       (if (and (idna.root-dot? (& domain))
;#           (string.eq (idna.ascii (& domain)) "xn--bcher-kva.example"))
;#         42 1)]
;#     [(Err _) 1]))
;# ```
(import stdlib.byte_buf)
(import stdlib.generated.idna_unicode12_data as data)
(import stdlib.idna_unicode12 as ucd)
(import stdlib.iterator)
(import stdlib.net.idna_nfc as nfc)
(import stdlib.net.idna_punycode as puny)
(import stdlib.net.idna_rules as rules)
(import stdlib.string)
(import stdlib.string_utf8 as utf8)

;: Only checked conversion can construct this domain outside its module family.
(defstruct CanonicalDomain
  (name String (:opaque))
  (starts (Array u8 127) (:opaque))
  (count i64 (:opaque))
  (root-dot bool (:opaque)))

;: Byte start and length in the canonical ASCII text, excluding separators.
(defstruct LabelBoundary
  (start i64)
  (length i64))

;: Bounds-checked lookup of a canonical label.
(defenum LabelResult
  (Label LabelBoundary)
  (NoLabel))

;: Stable failure classes for strict conversion.
(defenum ErrorKind
  (DataProfile)
  (InvalidUtf8)
  (InputBudget)
  (ScalarBudget)
  (LabelBudget)
  (EmptyLabel)
  (SeparatorLookalike)
  (DisallowedScalar)
  (UnassignedScalar)
  (NonNfc)
  (LeadingMark)
  (LabelHyphen)
  (ContextRule)
  (BidiRule)
  (ReservedLdh)
  (FakeALabel)
  (MalformedPunycode)
  (NonSymmetricALabel)
  (PunycodeOverflow)
  (LabelTooLong)
  (DomainTooLong))

;: Zero-based input offsets, counting ASCII dots as scalars. -1 means
;: unavailable. For A-labels, a decoded scalar points to its basic byte or
;: first encoded digit in the original spelling. InvalidUtf8 gives the
;: first byte proving the sequence invalid and its prospective scalar index.
;: Label/domain output growth without a unique source points to the label start.
(defstruct DomainError
  (kind ErrorKind)
  (label-index i64)
  (byte-offset i64)
  (scalar-offset i64))

;: A complete canonical domain, or a structured error without partial output.
(defenum Result
  (:must-use)
  (Ok CanonicalDomain)
  (Err DomainError))

;: Lowercase ASCII comparison identity without a terminal root dot.
(define (ascii [domain : (& domain CanonicalDomain)]) : (& domain str)
  (& domain.name))

;: Number of nonempty labels.
(define (label-count [domain : (& CanonicalDomain)]) : i64
  domain.count)

;: Whether the original input ended in a root dot.
(define (root-dot? [domain : (& CanonicalDomain)]) : bool
  domain.root-dot)

;: Return the exact canonical byte boundaries of one non-root label.
(define (label-boundary [domain : (& CanonicalDomain)] [index : i64]) : LabelResult
  (when (or (< index 0) (>= index domain.count)) (return (NoLabel)))
  (let
    [start : i64 (cast (array-ref domain.starts index) : i64)]
    [end : i64
      (if (< (+ index 1) domain.count)
        (- (cast (array-ref domain.starts (+ index 1)) : i64) 1)
        (string.string-length (& domain.name)))]
    (Label (LabelBoundary start (- end start)))))

;: Bounded source scalars, offsets and ASCII classification for one label.
(defstruct InputLabel
  (runes (Array puny.Rune 252))
  (count i64)
  (index i64)
  (byte-start i64)
  (scalar-start i64)
  (ascii-only bool))

;: One canonical output label and its pending domain-wide Bidi decision.
(defstruct LabelBytes
  (octets (Array u8 63))
  (count i64)
  (has-rtl bool)
  (bad-bidi DomainError))

;: Unicode validation outcome and a scalar-relative error location.
(defenum LabelValidation
  (:must-use)
  (Checked rules.Bidi)
  (Invalid ErrorKind i64))

;: One complete label or an error located in the original input.
(defenum LabelConversion
  (:must-use)
  (Converted)
  (Failed DomainError))

;: Translate a label-local input position into a domain error.
(define (input-error
  [label : (& InputLabel)]
  [kind : ErrorKind]
  [byte-offset : i64]
  [relative-scalar : i64]) : DomainError
  (DomainError
    kind
    label.index
    byte-offset
    (+ label.scalar-start relative-scalar)))

;: Canonicalize one ASCII uppercase letter.
(define (lower [cp : i64]) : i64
  (if (and (>= cp 65) (<= cp 90))
    (+ cp 32)
    cp))

;: Whether a scalar is a lowercase ASCII letter, digit or hyphen.
(define (ldh? [cp : i64]) : bool
  (or (= cp 45) (and (>= cp 48) (<= cp 57)) (and (>= cp 97) (<= cp 122))))

; Apply Unicode label rules to both direct input and the decoded form of ACE.
;: Validate all Unicode rules shared by direct and decoded labels.
(define (validate-unicode [runes : (& (Slice puny.Rune))]) : LabelValidation
  (let
    [count : i64 (length runes)]
    [props : (Array ucd.ScalarProperties 252)
      (make-array ucd.ScalarProperties 252)]
    [facts : rules.ContextFacts (rules.ContextFacts false false false)]
    [needs-nfc : bool false]
    [previous-ccc : u8 0]
    (for [j (iterator.range 0 count)]
      (let
        [cp : i64 (array-ref runes j).cp]
        (match (ucd.lookup cp)
          [(ucd.Scalar prop)
            (when
              (or
                (match prop.nfc
                  [(ucd.NfcYes) false]
                  [_ true])
                (and (!= prop.ccc 0) (< prop.ccc previous-ccc)))
              (set! needs-nfc true))
            (set! previous-ccc prop.ccc)
            (when (rules.is-japanese? prop.script) (set! facts.japanese true))
            (when (rules.arabic-indic? cp) (set! facts.arabic-indic true))
            (when
              (rules.extended-arabic-indic? cp)
              (set! facts.extended-arabic-indic true))
            (set! (array-ref props j) prop)]
          [_ (return (Invalid (DisallowedScalar) j))])))
    (when (= (array-ref runes 0).cp 45) (return (Invalid (LabelHyphen) 0)))
    (when
      (= (array-ref runes (- count 1)).cp 45)
      (return (Invalid (LabelHyphen) (- count 1))))
    (when
      (and
        (>= count 4)
        (= (array-ref runes 2).cp 45)
        (= (array-ref runes 3).cp 45))
      (return (Invalid (ReservedLdh) 2)))
    (when
      needs-nfc
      (let
        [difference : i64 (nfc.first-difference runes)]
        (when (>= difference 0) (return (Invalid (NonNfc) difference)))))
    (let
      [live (slice-view props 0 count)]
      (when (array-ref live 0).mark (return (Invalid (LeadingMark) 0)))
      (for [j (iterator.range 0 count)]
        (match (array-ref live j).derived
          [(ucd.Disallowed) (return (Invalid (DisallowedScalar) j))]
          [(ucd.Unassigned) (return (Invalid (UnassignedScalar) j))]
          [(or (ucd.ContextJ) (ucd.ContextO))
            (unless
              (rules.context-valid? runes live (& facts) j)
              (return (Invalid (ContextRule) j)))]
          [(ucd.PValid) unit]))
      (Checked (rules.bidi live)))))

;: Locate a validated scalar in direct UTF-8 or the original ACE spelling.
(define (rune-error
  [label : (& InputLabel)]
  [runes : (& (Slice puny.Rune))]
  [ace : bool]
  [kind : ErrorKind]
  [index : i64]) : DomainError
  (let
    [source : i64 (array-ref runes index).source]
    (input-error
      label
      kind
      source
      (if ace
        (- source label.byte-start)
        index))))

;: Validate and encode one Unicode label under the DNS label cap.
(define (convert-unicode!
  [label : (& InputLabel)]
  [runes : (& (Slice puny.Rune))]
  [ace : bool]
  [out : (&mut LabelBytes)]) : LabelConversion
  (match (validate-unicode runes)
    [(Invalid kind index)
      (return (Failed (rune-error label runes ace kind index)))]
    [(Checked bidi)
      (set! out.has-rtl bidi.has-rtl)
      (when
        (>= bidi.failure 0)
        (set! out.bad-bidi (rune-error label runes ace (BidiRule) bidi.failure)))])
  (let
    [payload : puny.Payload (puny.Payload (make-array u8 80) 0)]
    (match (puny.encode! runes (&mut payload) 59)
      [(puny.TooLong)
        (return (Failed (input-error label (LabelTooLong) label.byte-start 0)))]
      [(puny.EncodeOverflow)
        (return
          (Failed (input-error label (PunycodeOverflow) label.byte-start 0)))]
      [(puny.Encoded) unit])
    (set! (array-ref out.octets 0) 120)
    (set! (array-ref out.octets 1) 110)
    (set! (array-ref out.octets 2) 45)
    (set! (array-ref out.octets 3) 45)
    (for [j (iterator.range 0 payload.count)]
      (set! (array-ref out.octets (+ j 4)) (array-ref payload.digits j)))
    (set! out.count (+ payload.count 4))
    (Converted)))

;: Decode, validate and require exact lowercase A-label symmetry.
(define (convert-ace! [label : (& InputLabel)] [out : (&mut LabelBytes)]) : LabelConversion
  (let
    [payload : (Array u8 59) (make-array u8 59)]
    [decoded : puny.Decoded (puny.Decoded (make-array puny.Rune 80) 0)]
    [has-unicode : bool false]
    (for [j (iterator.range 4 label.count)]
      (let
        [cp : i64 (lower (array-ref label.runes j).cp)]
        (unless
          (ldh? cp)
          (return
            (Failed
              (input-error
                label
                (MalformedPunycode)
                (array-ref label.runes j).source
                j))))
        (set! (array-ref payload (- j 4)) (cast cp : u8))))
    (match (puny.decode!
      (slice-view payload 0 (- label.count 4))
      (&mut decoded))
      [(puny.Malformed j)
        (return
          (Failed
            (input-error
              label
              (MalformedPunycode)
              (+ label.byte-start (+ j 4))
              (+ j 4))))]
      [(puny.Overflow j)
        (return
          (Failed
            (input-error
              label
              (PunycodeOverflow)
              (+ label.byte-start (+ j 4))
              (+ j 4))))]
      [(puny.DecodedOk) unit])
    (for [j (iterator.range 0 decoded.count)]
      (when (>= (array-ref decoded.runes j).cp 128) (set! has-unicode true))
      (+= (array-ref decoded.runes j).source (+ label.byte-start 4)))
    (unless
      has-unicode
      (return (Failed (input-error label (FakeALabel) label.byte-start 0))))
    (match (convert-unicode!
      label
      (slice-view decoded.runes 0 decoded.count)
      true
      out)
      [(Failed error) (return (Failed error))]
      [(Converted) unit])
    (for [j (iterator.range 0 label.count)]
      (when
        (or
          (>= j out.count)
          (!=
            (cast (array-ref out.octets j) : i64)
            (lower (array-ref label.runes j).cp)))
        (return
          (Failed
            (input-error label (NonSymmetricALabel) (+ label.byte-start j) j)))))
    (when
      (!= out.count label.count)
      (return
        (Failed
          (input-error
            label
            (NonSymmetricALabel)
            (+ label.byte-start label.count)
            label.count))))
    (Converted)))

;: Dispatch between NR-LDH, apparent ACE and direct Unicode labels.
(define (convert-label! [label : (& InputLabel)] [out : (&mut LabelBytes)]) : LabelConversion
  (set! out.has-rtl false)
  (set! out.bad-bidi (DomainError (BidiRule) -1 -1 -1))
  (let
    [count : i64 label.count]
    (when
      (= count 0)
      (return (Failed (input-error label (EmptyLabel) label.byte-start 0))))
    (let
      [reserved : bool
        (and
          (>= count 4)
          (= (array-ref label.runes 2).cp 45)
          (= (array-ref label.runes 3).cp 45))]
      [ace : bool
        (and
          reserved
          (= (lower (array-ref label.runes 0).cp) 120)
          (= (lower (array-ref label.runes 1).cp) 110))]
      (when
        (and (> count 63) (or label.ascii-only ace))
        (return
          (Failed
            (input-error
              label
              (LabelTooLong)
              (array-ref label.runes 63).source
              63))))
      (when ace (return (convert-ace! label out)))
      (unless
        label.ascii-only
        (return
          (convert-unicode! label (slice-view label.runes 0 count) false out)))
      (when
        reserved
        (return
          (Failed (input-error label (ReservedLdh) (+ label.byte-start 2) 2)))))
    (for [j (iterator.range 0 count)]
      (let
        [cp : i64 (lower (array-ref label.runes j).cp)]
        (unless
          (ldh? cp)
          (return
            (Failed
              (input-error label (DisallowedScalar) (+ label.byte-start j) j))))
        (when
          (and (= cp 45) (or (= j 0) (= j (- count 1))))
          (return
            (Failed (input-error label (LabelHyphen) (+ label.byte-start j) j))))
        (set! (array-ref out.octets j) (cast cp : u8))))
    ; The only NR-LDH scalars that can violate Bidi are digits at the
    ; beginning. Trailing hyphens were already rejected.
    (when
      (< (array-ref out.octets 0) 97)
      (set! out.bad-bidi (input-error label (BidiRule) label.byte-start 0)))
    (set! out.count count)
    (Converted)))

;: Convert a borrowed UTF-8 service domain with an optional ASCII root dot.
;: The input cap is checked before decoding. Errors leave the arena untouched.
(define (to-ascii [input : (& str)]) : Result
  (let
    [size : i64 (string.string-length input)]
    (when
      (> size 131072)
      (return (Err (DomainError (InputBudget) -1 131072 -1))))
    (unless
      (and
        (string.eq (data.schema) "typelisp-idna-unicode12-v1")
        (string.eq (data.unicode-version) "12.0.0"))
      (return (Err (DomainError (DataProfile) -1 -1 -1))))
    (let
      [label : InputLabel (InputLabel (make-array puny.Rune 252) 0 0 0 0 true)]
      [converted : LabelBytes
        (LabelBytes
          (make-array u8 63)
          0
          false
          (DomainError (BidiRule) -1 -1 -1))]
      [starts : (Array u8 127) (make-array u8 127)]
      [ascii-bytes : (Array u8 253) (make-array u8 253)]
      [ascii-length : i64 0]
      [wire : i64 1]
      [byte : i64 0]
      [scalar : i64 0]
      [root : bool false]
      [has-rtl : bool false]
      [bad-bidi : DomainError (DomainError (BidiRule) -1 -1 -1)]
      ; Byte/scalar positions are at most the preflighted byte length.
      ; The label loop consumes a scalar or a separator on every step.
      (while true
        (when
          (= label.index 127)
          (return (Err (DomainError (LabelBudget) label.index byte scalar))))
        (set! label.count 0)
        (set! label.byte-start byte)
        (set! label.scalar-start scalar)
        (set! label.ascii-only true)
        (while (< byte size)
          (match (utf8.decode-at input byte)
            [(utf8.Scalar decoded next)
              (let
                [cp : i64 (cast decoded.value : i64)]
                (when (= cp 46) (break))
                (when
                  (or (= cp 0x3002) (= cp 0xff0e) (= cp 0xff61))
                  (return
                    (Err
                      (DomainError (SeparatorLookalike) label.index byte scalar))))
                (when
                  (= label.count 252)
                  (return
                    (Err (DomainError (ScalarBudget) label.index byte scalar))))
                (set! (array-ref label.runes label.count) (puny.Rune cp byte))
                (when (>= cp 128) (set! label.ascii-only false))
                (+= label.count 1)
                (set! byte next)
                (+= scalar 1))]
            [(utf8.Error error)
              (return
                (Err
                  (DomainError
                    (InvalidUtf8)
                    label.index
                    error.failure-offset
                    scalar)))]
            [(utf8.End) (break)]))
        (match (convert-label! (& label) (&mut converted))
          [(Failed error) (return (Err error))]
          [(Converted) unit])
        (when
          (> (+ converted.count 1) (- 255 wire))
          (return
            (Err (input-error (& label) (DomainTooLong) label.byte-start 0))))
        (+= wire (+ converted.count 1))
        (when
          (> label.index 0)
          (set! (array-ref ascii-bytes ascii-length) 46)
          (+= ascii-length 1))
        (set! (array-ref starts label.index) (cast ascii-length : u8))
        (for [j (iterator.range 0 converted.count)]
          (set!
            (array-ref ascii-bytes ascii-length)
            (array-ref converted.octets j))
          (+= ascii-length 1))
        (when converted.has-rtl (set! has-rtl true))
        (when
          (and (< bad-bidi.label-index 0) (>= converted.bad-bidi.label-index 0))
          (set! bad-bidi converted.bad-bidi))
        (+= label.index 1)
        (when (= byte size) (break))
        (+= byte 1)
        (+= scalar 1)
        (when (= byte size) (set! root true) (break)))
      (when (and has-rtl (>= bad-bidi.label-index 0)) (return (Err bad-bidi)))
      (let
        [out : byte_buf.ByteBuf (byte_buf.with-capacity ascii-length)]
        (for [j (iterator.range 0 ascii-length)]
          (set! out (byte_buf.push out (array-ref ascii-bytes j))))
        (Ok (CanonicalDomain (byte_buf.to-string out) starts label.index root))))))