;# Bounded RFC 3492 Bootstring core. Network labels use at most 59 payload
;# octets. The core permits 80 for standalone RFC vectors and preserves basic
;# code point case. The IDNA caller is responsible for ASCII canonicalization.
(import stdlib.idna_unicode12 as ucd)
(import stdlib.iterator)

;: One scalar and its source position, retained through Punycode insertion.
(defstruct Rune
  (cp i64)
  (source i64))

;: Fixed-capacity output and its live byte count.
(defstruct Payload
  (digits (Array u8 80))
  (count i64))

;: Fixed-capacity decoded runes and their count.
(defstruct Decoded
  (runes (Array Rune 80))
  (count i64))

;: Encoding succeeds or exhausts the byte or arithmetic budget.
(defenum EncodeResult
  (:must-use)
  (Encoded)
  (TooLong)
  (EncodeOverflow))

;: Decoding succeeds or identifies the offending payload byte.
(defenum DecodeResult
  (:must-use)
  (DecodedOk)
  (Malformed i64)
  (Overflow i64))

; RFC 3492 section 6.4 permits a 26-bit bound for IDNA. Use its reference
; implementation's 31-bit bound, widening intermediate arithmetic to i64.
;: RFC 3492 encoding and decoding arithmetic limit.
(define max-integer : i64
  2147483647)

;: Compute the current generalized-integer threshold.
(define (threshold [k : i64] [bias : i64]) : i64
  (cond [(<= k bias) 1] [(>= k (+ bias 26)) 26] [else (- k bias)]))

;: Adapt the bias after one nonbasic scalar, using RFC 3492 section 6.1.
(define (adapt [delta : i64] [count : i64] [first : bool]) : i64
  (let
    [d : i64
      (/
        delta
        (if first
          700
          2))]
    [k : i64 0]
    (+= d (/ d count))
    (while (> d 455)
      (set! d (/ d 35))
      (+= k 36))
    (+ k (/ (* 36 d) (+ d 38)))))

;: Read an ASCII digit in either letter case or return -1.
(define (digit [cp : u8]) : i64
  (cond
    [(and (>= cp 97) (<= cp 122)) (- (cast cp : i64) 97)]
    [(and (>= cp 65) (<= cp 90)) (- (cast cp : i64) 65)]
    [(and (>= cp 48) (<= cp 57)) (+ (- (cast cp : i64) 48) 26)]
    [else -1]))

;: Append one byte while there is room in the caller’s limit.
(define (emit! [out : (&mut Payload)] [cp : i64] [limit : i64]) : bool
  (when (>= out.count limit) (return false))
  (set! (array-ref out.digits out.count) (cast cp : u8))
  (+= out.count 1)
  true)

;: Append a lowercase Punycode digit within the output limit.
(define (emit-digit! [out : (&mut Payload)] [value : i64] [limit : i64]) : bool
  (emit!
    out
    (if (< value 26)
      (+ 97 value)
      (+ 22 value))
    limit))

;: Encode a label into a caller-provided payload with a fixed output limit.
(define (encode!
  [runes : (& (Slice Rune))]
  [out : (&mut Payload)]
  [limit : i64]) : EncodeResult
  (set! out.count 0)
  ; Each scalar consumes at least one output byte. The check also caps
  ; the RFC minimum search and delta walk at 80 passes of at most 80 runes.
  (when (or (> limit 80) (> (length runes) limit)) (return (TooLong)))
  (for [position (iterator.range 0 (length runes))]
    (let
      [rune : Rune (array-ref runes position)]
      (when (not (ucd.valid-scalar? rune.cp)) (return (EncodeOverflow)))
      (when
        (< rune.cp 128)
        (unless (emit! out rune.cp limit) (return (TooLong))))))
  (let
    [basic : i64 out.count]
    [handled : i64 basic]
    [n : i64 128]
    [delta : i64 0]
    [bias : i64 72]
    (when (> basic 0) (unless (emit! out 45 limit) (return (TooLong))))
    (while (< handled (length runes))
      (let
        [next : i64 1114112]
        (for [position (iterator.range 0 (length runes))]
          (let
            [rune : Rune (array-ref runes position)]
            (when (and (>= rune.cp n) (< rune.cp next)) (set! next rune.cp))))
        (+= delta (* (- next n) (+ 1 handled)))
        (when (> delta max-integer) (return (EncodeOverflow)))
        (set! n next))
      (for [position (iterator.range 0 (length runes))]
        (let
          [rune : Rune (array-ref runes position)]
          (when
            (< rune.cp n)
            (+= delta 1)
            (when (> delta max-integer) (return (EncodeOverflow))))
          (when
            (= rune.cp n)
            (let
              [q : i64 delta]
              [k : i64 36]
              [t : i64 (threshold k bias)]
              (while (>= q t)
                (unless
                  (emit-digit! out (+ t (% (- q t) (- 36 t))) limit)
                  (return (TooLong)))
                (set! q (/ (- q t) (- 36 t)))
                (+= k 36)
                (set! t (threshold k bias)))
              (unless (emit-digit! out q limit) (return (TooLong))))
            (set! bias (adapt delta (+ handled 1) (= handled basic)))
            (set! delta 0)
            (+= handled 1))))
      (+= delta 1)
      (when (> delta max-integer) (return (EncodeOverflow)))
      (+= n 1)))
  (Encoded))

;: Decode a bounded payload and record the original byte of each insertion.
(define (decode! [payload : (& (Slice u8))] [out : (&mut Decoded)]) : DecodeResult
  (set! out.count 0)
  (when (> (length payload) 80) (return (Malformed 80)))
  (let
    [delimiter : i64 -1]
    [cursor : i64 0]
    [n : i64 128]
    [index : i64 0]
    [bias : i64 72]
    (for [j (iterator.range 0 (length payload))]
      (when (= (array-ref payload j) 45) (set! delimiter j)))
    ; A delimiter at position zero is interpreted as a digit and fails.
    (when
      (> delimiter 0)
      (for [j (iterator.range 0 delimiter)]
        (let
          [cp : u8 (array-ref payload j)]
          (when (>= cp 128) (return (Malformed j)))
          (set! (array-ref out.runes j) (Rune (cast cp : i64) j))))
      (set! out.count delimiter)
      (set! cursor (+ delimiter 1)))
    (while (< cursor (length payload))
      (let
        [start : i64 cursor]
        [old-index : i64 index]
        [weight : i64 1]
        [k : i64 36]
        [count : i64 (+ out.count 1)]
        (while true
          (when (= cursor (length payload)) (return (Malformed cursor)))
          (let
            [value : i64 (digit (array-ref payload cursor))]
            [t : i64 (threshold k bias)]
            (when (< value 0) (return (Malformed cursor)))
            (+= index (* value weight))
            (when (> index max-integer) (return (Overflow cursor)))
            (+= cursor 1)
            (when (< value t) (break))
            (set! weight (* weight (- 36 t)))
            (when (> weight max-integer) (return (Overflow (- cursor 1))))
            (+= k 36)))
        (set! bias (adapt (- index old-index) count (= old-index 0)))
        (+= n (/ index count))
        (when (> n 1114111) (return (Overflow start)))
        (unless (ucd.valid-scalar? n) (return (Malformed start)))
        (set! index (% index count))
        ; At most one rune per payload byte, including the basic prefix.
        (let
          [j : i64 out.count]
          (while (> j index)
            (set! (array-ref out.runes j) (array-ref out.runes (- j 1)))
            (-= j 1)))
        (set! (array-ref out.runes index) (Rune n start))
        (set! out.count count)
        (+= index 1))))
  (DecodedOk))