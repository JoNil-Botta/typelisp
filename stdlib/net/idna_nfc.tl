;# Exact NFC verification for labels whose Unicode 12 quick check needs work.
(import stdlib.idna_unicode12 as ucd)
(import stdlib.net.idna_punycode as puny)
(import stdlib.iterator)

;: A scalar paired with its canonical combining class.
(defstruct Element
  (cp i64)
  (ccc u8))

;: Fixed scratch for complete canonical decomposition of a label.
(defstruct Decomposed
  ; Unicode 12 canonical decompositions expand to at most four scalars.
  (elements (Array Element 1008))
  (count i64))

;: Append a scalar and look up its combining class within the scratch cap.
(define (append! [out : (&mut Decomposed)] [cp : i64]) : bool
  (when (= out.count (length out.elements)) (return false))
  (match (ucd.lookup cp)
    [(ucd.Scalar properties)
      (set! (array-ref out.elements out.count) (Element cp properties.ccc))
      (+= out.count 1)
      true]
    [_ false]))

;: Expand a scalar via the pinned canonical mappings or Hangul formula.
(define (decompose! [out : (&mut Decomposed)] [cp : i64] [depth : i64]) : bool
  ; Bound recursion even if the pinned data is accidentally damaged.
  (when (> depth 4) (return false))
  (let
    [s : i64 (- cp (ucd.hangul-s-base))]
    (when
      (and (>= s 0) (< s (ucd.hangul-s-count)))
      (let
        [l : i64 (+ (ucd.hangul-l-base) (/ s (ucd.hangul-n-count)))]
        [v : i64
          (+
            (ucd.hangul-v-base)
            (/ (% s (ucd.hangul-n-count)) (ucd.hangul-t-count)))]
        [t : i64 (% s (ucd.hangul-t-count))]
        (return
          (and
            (append! out l)
            (append! out v)
            (or (= t 0) (append! out (+ (ucd.hangul-t-base) t)))))))
    (let
      [span : ucd.DecompositionSpan (ucd.decomposition cp)]
      (unless span.valid (return false))
      (when (= span.count 0) (return (append! out cp)))
      (for [j (iterator.range 0 (cast span.count : i64))]
        (unless
          (decompose! out (ucd.decomposition-at span j) (+ depth 1))
          (return false)))
      true)))

; Stable canonical ordering within a nonstarter run. CCC has a fixed
; alphabet of 256 values, so ordering costs linear work in the run length.
;: Stably sort a disordered nonstarter run by combining class.
(define (order-run! [out : (&mut Decomposed)] [start : i64] [end : i64]) : unit
  (let
    [positions : (Array i64 256) (make-array i64 256)]
    [ordered : (Array Element 1008) (make-array Element 1008)]
    [next : i64 0]
    (for [j (iterator.range start end)]
      (let
        [ccc : i64 (cast (array-ref out.elements j).ccc : i64)]
        (set! (array-ref positions ccc) (+ (array-ref positions ccc) 1))))
    (for [ccc (iterator.range 1 256)]
      (let
        [count : i64 (array-ref positions ccc)]
        (set! (array-ref positions ccc) next)
        (+= next count)))
    (for [j (iterator.range start end)]
      (let
        [element : Element (array-ref out.elements j)]
        [ccc : i64 (cast element.ccc : i64)]
        [position : i64 (array-ref positions ccc)]
        (set! (array-ref ordered position) element)
        (set! (array-ref positions ccc) (+ position 1))))
    (for [j (iterator.range start end)]
      (set! (array-ref out.elements j) (array-ref ordered (- j start))))))

;: Locate nonstarter runs and order any that contain an inversion.
(define (order! [out : (&mut Decomposed)]) : unit
  (let
    [start : i64 0]
    [previous : u8 0]
    [unordered : bool false]
    (for [j (iterator.range 0 out.count)]
      (let
        [ccc : u8 (array-ref out.elements j).ccc]
        (if (= ccc 0)
          (begin
            (when unordered (order-run! out start j))
            (set! unordered false)
            (set! start (+ j 1)))
          (when (< ccc previous) (set! unordered true)))
        (set! previous ccc)))
    (when unordered (order-run! out start out.count))))

;: Compose a Hangul pair or consult the pinned canonical composition table.
(define (compose [first : i64] [second : i64]) : i64
  (let
    [l : i64 (- first (ucd.hangul-l-base))]
    [v : i64 (- second (ucd.hangul-v-base))]
    [s : i64 (- first (ucd.hangul-s-base))]
    [t : i64 (- second (ucd.hangul-t-base))]
    (cond
      [(and
          (>= l 0)
          (< l (ucd.hangul-l-count))
          (>= v 0)
          (< v (ucd.hangul-v-count)))
        (+
          (ucd.hangul-s-base)
          (* l (ucd.hangul-n-count))
          (* v (ucd.hangul-t-count)))]
      [(and
          (>= s 0)
          (< s (ucd.hangul-s-count))
          (= (% s (ucd.hangul-t-count)) 0)
          (> t 0)
          (< t (ucd.hangul-t-count)))
        (+ first t)]
      [else (ucd.composition first second)])))

;: Compose unblocked pairs in place, keeping a compacted prefix.
(define (recompose! [out : (&mut Decomposed)]) : unit
  (let
    [write : i64 0]
    [starter : i64 -1]
    [previous : u8 0]
    (for [j (iterator.range 0 out.count)]
      (let
        [element : Element (array-ref out.elements j)]
        [composite : i64
          (if (and (>= starter 0) (or (= previous 0) (< previous element.ccc)))
            (compose (array-ref out.elements starter).cp element.cp)
            -1)]
        (if (>= composite 0)
          (set! (array-ref out.elements starter).cp composite)
          (begin
            (when (= element.ccc 0) (set! starter write))
            (set! previous element.ccc)
            (set! (array-ref out.elements write) element)
            (+= write 1)))))
    (set! out.count write)))

;: Return the first differing scalar index, or -1 for exact NFC.
(define (first-difference [runes : (& (Slice puny.Rune))]) : i64
  (let
    [out : Decomposed (Decomposed (make-array Element 1008) 0)]
    (for [j (iterator.range 0 (length runes))]
      (unless (decompose! (&mut out) (array-ref runes j).cp 0) (return j)))
    (order! (&mut out))
    (recompose! (&mut out))
    (for [j (iterator.range 0 (length runes))]
      (when
        (or
          (>= j out.count)
          (!= (array-ref runes j).cp (array-ref out.elements j).cp))
        (return j)))
    (if (= out.count (length runes))
      -1
      (- (length runes) 1))))