;# Portable v1 admission of one native Git tree-entry name.
(import stdlib.format)
(import stdlib.git_checkout_unicode_key as unicode_key)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.string_utf8 as utf8)

(defstruct Limits
  (max-input-bytes i64)
  (max-utf16-units i64)
  (max-key-bytes i64))

(define (v1-limits) : Limits
  (Limits 255 255 16384))

;: Owned storage in the caller's active arena. Accessors expose shared views.
(defstruct Component
  (original String (:opaque))
  (key String (:opaque))
  (original-size i64 (:opaque))
  (utf16-size i64 (:opaque))
  (key-size i64 (:opaque))
  (context String (:opaque)))

(defenum ComponentErrorKind
  (InvalidLimits)
  (Empty)
  (InputLimit)
  (ForbiddenScalar u32)
  (Utf16Limit)
  (UnicodeKey unicode_key.KeyErrorKind)
  (DotComponent)
  (TrailingSpaceOrDot)
  (DeviceName)
  (GitControlName))

(defstruct AdmissionError
  (kind ComponentErrorKind)
  (offset i64)
  (context String)
  (omitted-context-bytes i64))

(defenum Admission
  (:must-use)
  (Admitted Component)
  (Rejected AdmissionError))

(define (original [component : (& owner Component)]) : (& owner str)
  (& component.original))

(define (key [component : (& owner Component)]) : (& owner str)
  (& component.key))

(define (original-size [component : (& Component)]) : i64
  component.original-size)

(define (utf16-size [component : (& Component)]) : i64
  component.utf16-size)

(define (key-size [component : (& Component)]) : i64
  component.key-size)

(define (context [component : (& owner Component)]) : (& owner str)
  (& component.context))

(define (reject [text : (& str)] [kind : ComponentErrorKind] [offset : i64]) : Admission
  (let
    [size : i64 (string.string-length text)]
    [maximum : Limits (v1-limits)]
    [shown : i64
      (if (> size maximum.max-input-bytes)
        maximum.max-input-bytes
        size)]
    (Rejected
      (AdmissionError
        kind
        offset
        (format.format-debug-string-core (string.slice-view text 0 shown))
        (- size shown)))))

(define (within? [requested : i64] [maximum : i64]) : bool
  (and (>= requested 0) (<= requested maximum)))

(define (forbidden? [scalar : u32]) : bool
  (match scalar
    [(or 34 42 47 58 60 62 63 92 124) true]
    [_ (< scalar 32)]))

(defenum ScanResult
  (:must-use)
  (Count i64)
  (Issue ComponentErrorKind i64))

;; Unicode key admission reports decoder errors. Stop this scan when there
;; is no further decoded scalar or when its first local candidate is known.
(define (scan [text : (& str)] [max-units : i64]) : ScanResult
  (let
    [offset : i64 0]
    [units : i64 0]
    (while (< offset (string.string-length text))
      (match (utf8.decode-at text offset)
        [(utf8.Scalar scalar next)
          (when
            (forbidden? scalar.value)
            (return (Issue (ForbiddenScalar scalar.value) offset)))
          (let
            [width : i64
              (if (> scalar.value 0xffff)
                2
                1)]
            (when
              (> width (- max-units units))
              (return (Issue (Utf16Limit) offset)))
            (set! units (+ units width)))
          (set! offset next)]
        [_ (break)]))
    (Count units)))

(define (key-error-first?
  [failure : (& unicode_key.KeyError)]
  [local-offset : i64]) : bool
  (cond
    [(< failure.offset local-offset) true]
    [(> failure.offset local-offset) false]
    [else
      (match (& failure.kind)
        [(or (unicode_key.InvalidUtf8 _) (unicode_key.Noncharacter)
             (unicode_key.Unassigned))
          true]
        [_ false])]))

(define (ascii-fold [byte : u8]) : u8
  (if (and (>= byte 65) (<= byte 90))
    (+ byte 32)
    byte))

(define (ascii-fold-eq? [text : (& str)] [lowercase : (& str)]) : bool
  (let
    [size : i64 (string.string-length lowercase)]
    (and
      (= (string.string-length text) size)
      (all? [index (iterator.range 0 size)]
        (=
          (ascii-fold (cast (string.string-ref text index) : u8))
          (cast (string.string-ref lowercase index) : u8))))))

(define (numbered-device? [base : (& spelling str)]) : bool
  (let
    [size : i64 (string.string-length base)]
    (unless (or (= size 4) (= size 5)) (return false))
    (let
      [prefix : (& spelling str) (string.slice-view base 0 3)]
      (and
        (or (ascii-fold-eq? prefix "com") (ascii-fold-eq? prefix "lpt"))
        (match (utf8.decode-at base 3)
          [(utf8.Scalar digit next)
            (and
              (= next size)
              (or
                (and (>= digit.value 49) (<= digit.value 57))
                (= digit.value 0xb9)
                (= digit.value 0xb2)
                (= digit.value 0xb3)))]
          [_ false])))))

(define (device? [text : (& spelling str)]) : bool
  (let
    [end : i64 0]
    [size : i64 (string.string-length text)]
    (while (and (< end size) (!= (cast (string.string-ref text end) : u8) 46))
      (+= end 1))
    (while (and (> end 0) (= (cast (string.string-ref text (- end 1)) : u8) 32))
      (-= end 1))
    (let
      [base : (& spelling str) (string.slice-view text 0 end)]
      (or
        (ascii-fold-eq? base "con")
        (ascii-fold-eq? base "prn")
        (ascii-fold-eq? base "aux")
        (ascii-fold-eq? base "nul")
        (ascii-fold-eq? base "conin$")
        (ascii-fold-eq? base "conout$")
        (numbered-device? base)))))

;: Admit exact Git bytes under v1 or a tightened profile. The key is an
;: opaque comparison value. Materialization must use the original spelling.
(define (admit [text : (& str)] [limits : Limits]) : Admission
  (let
    [maximum : Limits (v1-limits)]
    (unless
      (and
        (within? limits.max-input-bytes maximum.max-input-bytes)
        (within? limits.max-utf16-units maximum.max-utf16-units)
        (within? limits.max-key-bytes maximum.max-key-bytes))
      (return (Rejected (AdmissionError (InvalidLimits) 0 "" 0)))))
  (let
    [size : i64 (string.string-length text)]
    (when (= size 0) (return (reject text (Empty) 0)))
    (when
      (> size limits.max-input-bytes)
      (return (reject text (InputLimit) limits.max-input-bytes)))
    (let
      [scanned : ScanResult (scan text limits.max-utf16-units)]
      (match (unicode_key.key
        text
        (unicode_key.Limits limits.max-input-bytes 16384 limits.max-key-bytes))
        [(unicode_key.Error failure)
          (match scanned
            [(Issue kind offset)
              (unless
                (key-error-first? (& failure) offset)
                (return (reject text kind offset)))]
            [_ unit])
          (reject text (UnicodeKey failure.kind) failure.offset)]
        [(unicode_key.Key collision-key)
          (match scanned
            [(Issue kind offset) (reject text kind offset)]
            [(Count units)
              (let
                [last : i64 (- size 1)]
                [byte : u8 (cast (string.string-ref text last) : u8)]
                (cond
                  [(or (string.eq text ".") (string.eq text ".."))
                    (reject text (DotComponent) 0)]
                  [(or (= byte 32) (= byte 46))
                    (reject text (TrailingSpaceOrDot) last)]
                  [(device? text) (reject text (DeviceName) 0)]
                  [(or
                      (string.eq (& collision-key) ".git")
                      (string.eq (& collision-key) "git~1"))
                    (reject text (GitControlName) 0)]
                  [else
                    (let
                      [key-length : i64
                        (string.string-length (& collision-key))]
                      (Admitted
                        (Component
                          (string.copy text)
                          collision-key
                          size
                          units
                          key-length
                          (format.format-debug-string-core text))))]))])]))))