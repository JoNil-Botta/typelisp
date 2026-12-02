;# Unicode 17.0.0 scalar lookups for the Git checkout filename key.
;# Tables and provenance are described in docs/git-checkout-unicode17.md.
(import stdlib.git_checkout_unicode17_data as data)
(import stdlib.string)

;: Classification for the portable checkout key, with noncharacters taking
;: precedence over Age membership.
(defenum ScalarStatus
  (InvalidScalar)
  (Noncharacter)
  (Unassigned)
  (Assigned))

;: Borrowed coordinates in the immutable scalar pool.
(defstruct ScalarSpan
  (offset u32)
  (length u8))

;: Scalar mapping result. Identity means the input scalar is retained.
(defenum ScalarMapping
  (InvalidMapping)
  (Identity)
  (Empty)
  (Mapped ScalarSpan))

;: Unicode scalar integers exclude the surrogate range.
(define (scalar? [cp : i64]) : bool
  (and (>= cp 0) (<= cp 0x10ffff) (or (< cp 0xd800) (> cp 0xdfff))))

;: Internal reader for generator-checked widths, indexes and encodings.
(define (word [table : (& table str)] [offset : i64] [width : i64]) : i64
  (let
    [value : i64 0]
    [index : i64 0]
    (while (< index width)
      (let
        [c : i64 (cast (string.string-ref table (+ offset index)) : i64)]
        (set!
          value
          (+
            (* value 16)
            (if (<= c 57)
              (- c 48)
              (- c 55)))))
      (set! index (+ index 1)))
    value))

;: Internal upper bound on leading keys. Returns the preceding row offset.
(define (floor-row
  [table : (& table str)]
  [width : i64]
  [key-width : i64]
  [key : i64]) : i64
  (let
    [low : i64 0]
    [high : i64 (/ (string.string-length table) width)]
    (while (< low high)
      (let
        [middle : i64 (+ low (/ (- high low) 2))]
        (if (<= (word table (* middle width) key-width) key)
          (set! low (+ middle 1))
          (set! high middle))))
    (* (- low 1) width)))

;: Internal byte offset of the inclusive range containing a scalar, or -1.
(define (range-row [table : (& table str)] [width : i64] [cp : i64]) : i64
  (let
    [row : i64 (floor-row table width 6 cp)]
    (if (and (>= row 0) (<= cp (word table (+ row 6) 6)))
      row
      -1)))

;: Classify a scalar before using its mapping. The Age table includes private use.
(define (status [cp : i64]) : ScalarStatus
  (cond
    [(not (scalar? cp)) (InvalidScalar)]
    [(>= (range-row (data.noncharacter-ranges) 12 cp) 0) (Noncharacter)]
    [(>= (range-row (data.age-ranges) 12 cp) 0) (Assigned)]
    [else (Unassigned)]))

;: Internal decoder for a checked span word.
(define (unpack [span : i64]) : ScalarMapping
  (match span
    [0 (Identity)]
    [1 (Empty)]
    [_
      (Mapped
        (ScalarSpan
          (cast (/ span 32) : u32)
          (cast (- (bit-and span 31) 1) : u8)))]))

;: Per-scalar NFKC_CF mapping. A caller constructing a key must apply NFC
;: after concatenating the mapped scalars.
(define (nfkc-casefold [cp : i64]) : ScalarMapping
  (if (not (scalar? cp))
    (InvalidMapping)
    (let
      [table : String (data.fold-ranges)]
      [row : i64 (range-row (& table) 17 cp)]
      (if (< row 0)
        (Identity)
        (unpack (word (& table) (+ row 12) 5))))))

;: Canonical combining class in the range 0–255. Invalid inputs return -1.
(define (combining-class [cp : i64]) : i64
  (if (not (scalar? cp))
    -1
    (let
      [table : String (data.class-ranges)]
      [row : i64 (range-row (& table) 14 cp)]
      (if (< row 0)
        0
        (word (& table) (+ row 12) 2)))))

;: Direct canonical decomposition. Hangul uses the constants below.
(define (decomposition [cp : i64]) : ScalarMapping
  (if (not (scalar? cp))
    (InvalidMapping)
    (let
      [table : String (data.decompositions)]
      [row : i64 (floor-row (& table) 11 6 cp)]
      (if (and (>= row 0) (= (word (& table) row 6) cp))
        (unpack (word (& table) (+ row 6) 5))
        (Identity)))))

;: Read a scalar inside a span. Invalid coordinates return -1.
(define (span-at [span : ScalarSpan] [index : i64]) : i64
  (let
    [offset : i64 (cast span.offset : i64)]
    [length : i64 (cast span.length : i64)]
    [pool : String (data.scalar-pool)]
    (if (or
      (< index 0)
      (>= index length)
      (> (+ offset length) (/ (string.string-length (& pool)) 6)))
      -1
      (word (& pool) (* (+ offset index) 6) 6))))

;: Non-Hangul canonical composition. Invalid inputs return -1 and absent
;: pairs return 0. Full_Composition_Exclusion results are absent.
(define (composition [starter : i64] [combining : i64]) : i64
  (if (or (not (scalar? starter)) (not (scalar? combining)))
    -1
    (let
      [table : String (data.composition-pairs)]
      [key : i64 (+ (* starter 0x1000000) combining)]
      [row : i64 (floor-row (& table) 18 12 key)]
      (if (and (>= row 0) (= (word (& table) row 12) key))
        (word (& table) (+ row 12) 6)
        0))))

;: First algorithmic Hangul syllable, from Unicode 17.0.0 section 3.12.
(define hangul-s-base : i64
  0xac00)

;: First leading Jamo in the Hangul algorithm.
(define hangul-l-base : i64
  0x1100)

;: First vowel Jamo in the Hangul algorithm.
(define hangul-v-base : i64
  0x1161)

;: Sentinel preceding the first trailing Jamo in the Hangul algorithm.
(define hangul-t-base : i64
  0x11a7)

;: Number of leading Jamo in the Hangul algorithm.
(define hangul-l-count : i64
  19)

;: Number of vowel Jamo in the Hangul algorithm.
(define hangul-v-count : i64
  21)

;: Number of trailing positions, including the absent trail.
(define hangul-t-count : i64
  28)

;: Number of syllables per leading Jamo.
(define hangul-n-count : i64
  588)

;: Number of algorithmic Hangul syllables.
(define hangul-s-count : i64
  11172)