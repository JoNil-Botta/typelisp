;# Label-wide context and direction rules for the pinned IDNA2008 profile.
(import stdlib.idna_unicode12 as ucd)
(import stdlib.net.idna_punycode as puny)
(import stdlib.iterator)

;: Label-wide facts shared by the CONTEXTO rules.
(defstruct ContextFacts
  (japanese bool)
  (arabic-indic bool)
  (extended-arabic-indic bool))

;: Whether the script satisfies the Katakana Middle Dot rule.
(define (is-japanese? [script : ucd.ContextScript]) : bool
  (match script
    [(or (ucd.Hiragana) (ucd.Katakana) (ucd.Han)) true]
    [_ false]))

;: Whether the scalar is an Arabic-Indic digit.
(define (arabic-indic? [cp : i64]) : bool
  (and (>= cp 0x660) (<= cp 0x669)))

;: Whether the scalar is an Extended Arabic-Indic digit.
(define (extended-arabic-indic? [cp : i64]) : bool
  (and (>= cp 0x6f0) (<= cp 0x6f9)))

;: Read the next nontransparent joining type in the chosen direction.
(define (joining-neighbor
  [props : (& (Slice ucd.ScalarProperties))]
  [index : i64]
  [step : i64]) : ucd.JoiningType
  (let
    [j : i64 (+ index step)]
    (while (and (>= j 0) (< j (length props)))
      (let
        [joining : ucd.JoiningType (array-ref props j).joining]
        (match joining
          [(ucd.Transparent) (+= j step)]
          [_ (return joining)])))
    (ucd.NonJoining)))

;: Whether the preceding joining type permits ZWNJ.
(define (joins-from-left? [joining : ucd.JoiningType]) : bool
  (match joining
    [(or (ucd.LeftJoining) (ucd.DualJoining)) true]
    [_ false]))

;: Whether the following joining type permits ZWNJ.
(define (joins-from-right? [joining : ucd.JoiningType]) : bool
  (match joining
    [(or (ucd.RightJoining) (ucd.DualJoining)) true]
    [_ false]))

;: Check a scalar against its exact reviewed IANA contextual rule.
(define (context-valid?
  [runes : (& (Slice puny.Rune))]
  [props : (& (Slice ucd.ScalarProperties))]
  [facts : (& ContextFacts)]
  [j : i64]) : bool
  (let
    [cp : i64 (array-ref runes j).cp]
    [context : ucd.ContextApplicability (ucd.context cp)]
    [has-before : bool (> j 0)]
    [has-after : bool (< (+ j 1) (length runes))]
    [virama-before : bool (and has-before (= (array-ref props (- j 1)).ccc 9))]
    (unless
      (and
        context.registration
        (= context.lookup (= (array-ref props j).derived (ucd.ContextJ))))
      (return false))
    ; This strict profile checks CONTEXTO too, including registration-only
    ; rows. Match each rule against its expected scalar to reject mismatched
    ; assignments. ZWNJ is NonJoining, so each transparent run is scanned at
    ; most once from each side.
    (match context.rule
      [(ucd.ZeroWidthNonJoiner)
        (and
          (= cp 0x200c)
          (or
            virama-before
            (and
              (joins-from-left? (joining-neighbor props j -1))
              (joins-from-right? (joining-neighbor props j 1)))))]
      [(ucd.ZeroWidthJoiner) (and (= cp 0x200d) virama-before)]
      [(ucd.MiddleDot)
        (and
          (= cp 0xb7)
          has-before
          has-after
          (= (array-ref runes (- j 1)).cp 108)
          (= (array-ref runes (+ j 1)).cp 108))]
      [(ucd.GreekLowerNumeralSign)
        (and
          (= cp 0x375)
          has-after
          (match (array-ref props (+ j 1)).script
            [(ucd.Greek) true]
            [_ false]))]
      [(or (ucd.HebrewGeresh) (ucd.HebrewGershayim))
        (and
          (match context.rule
            [(ucd.HebrewGeresh) (= cp 0x5f3)]
            [_ (= cp 0x5f4)])
          has-before
          (match (array-ref props (- j 1)).script
            [(ucd.Hebrew) true]
            [_ false]))]
      [(ucd.KatakanaMiddleDot) (and (= cp 0x30fb) facts.japanese)]
      [(ucd.ArabicIndicDigits)
        (and (arabic-indic? cp) (not facts.extended-arabic-indic))]
      [(ucd.ExtendedArabicIndicDigits)
        (and (extended-arabic-indic? cp) (not facts.arabic-indic))]
      [(ucd.NoContextRule) false])))

;: Whether a label triggers the domain rule and its first direction failure.
(defstruct Bidi
  (has-rtl bool)
  (failure i64))

;: Whether the scalar puts the containing domain under the Bidi Rule.
(define (rtl-trigger? [class : ucd.BidiClass]) : bool
  (match class
    [(or (ucd.R) (ucd.AL) (ucd.AN)) true]
    [_ false]))

;: Whether a class can occur anywhere in the indicated label direction.
(define (allowed-bidi? [class : ucd.BidiClass] [rtl : bool]) : bool
  (match class
    [(or (ucd.ES) (ucd.CS) (ucd.ET) (ucd.ON) (ucd.BN) (ucd.NSM) (ucd.EN)) true]
    [(or (ucd.R) (ucd.AL) (ucd.AN)) rtl]
    [(ucd.L) (not rtl)]
    [_ false]))

;: Whether a class may end the label, before optional trailing NSMs.
(define (terminal-bidi? [class : ucd.BidiClass] [rtl : bool]) : bool
  (match class
    [(or (ucd.R) (ucd.AL) (ucd.AN)) rtl]
    [(ucd.EN) true]
    [(ucd.L) (not rtl)]
    [_ false]))

; RFC 5893 section 2. Record failures even for LTR labels, since an RTL
; scalar in any label activates these rules for the whole domain.
;: Check either direction and record whether the domain rule is active.
(define (bidi [props : (& (Slice ucd.ScalarProperties))]) : Bidi
  (let
    [first : ucd.BidiClass (array-ref props 0).bidi]
    [rtl : bool
      (match first
        [(or (ucd.R) (ucd.AL)) true]
        [_ false])]
    [result : Bidi
      (Bidi
        false
        (if (or
          rtl
          (match first
            [(ucd.L) true]
            [_ false]))
          -1
          0))]
    [en : bool false]
    [an : bool false]
    [terminal : i64 0]
    (for [j (iterator.range 0 (length props))]
      (let
        [class : ucd.BidiClass (array-ref props j).bidi]
        (when (rtl-trigger? class) (set! result.has-rtl true))
        (match class
          [(ucd.EN) (set! en true)]
          [(ucd.AN) (set! an true)]
          [_ unit])
        (unless
          (match class
            [(ucd.NSM) true]
            [_ false])
          (set! terminal j))
        (when
          (and
            (< result.failure 0)
            (or (not (allowed-bidi? class rtl)) (and en an)))
          (set! result.failure j))))
    (when
      (and
        (< result.failure 0)
        (not (terminal-bidi? (array-ref props terminal).bidi rtl)))
      (set! result.failure terminal))
    result))