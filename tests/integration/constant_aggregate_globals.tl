; Array globals whose initializers are compile-time constants -- of scalars,
; strings, enums and nested structs and arrays -- are static data with no
; startup initializer. Their values, padding, enum tags and string literals must
; read back exactly, and mutated ones keep their writes. Struct and enum
; globals with the same constant shapes keep their inline runtime-initialized
; cells and are read alongside.
(import stdlib.string)

(defenum Mode
  (Off)
  (Low)
  (Level i64 i32)
  (Named String u8))

(defstruct Inner
  (small i8)
  (half i16)
  (wide i64))

(defstruct Row
  (name String)
  (mode Mode)
  (count i32)
  (inner Inner)
  (flag bool)
  (letter char)
  (ratio f32)
  (scale f64)
  (lanes (Array u16 3)))

(define rows : (Array Row 3)
  (array
    (Row
      "alpha"
      (Low)
      7
      (Inner -1 -300 5000000000)
      true
      'a'
      1.5
      -2.25
      (array 1 2 65535))
    (Row
      ""
      (Level -9 70000)
      -12
      (Inner 127 32767 -1)
      false
      'Z'
      -0.5
      1e10
      (array 0 0 7))
    (Row
      "gamma"
      (Named "tag" 200)
      3
      (Inner -128 -32768 0)
      true
      '0'
      0.0
      0.125
      (array 9 8 7))))
(define single : Row
  (Row "solo" (Off) 1 (Inner 2 3 4) false 'q' 2.0 3.0 (array 5 6 7)))
(define picked : Mode
  (Named "chosen" 9))
(define counters : (Array Inner 2)
  (array (Inner 1 2 3) (Inner 4 5 6)))
(define grid : (Array (Array i32 2) 2)
  (array (array 1 2) (array 3 4)))

(define (mode-score [mode : (& Mode)]) : i64
  (match mode
    [(Off) 1]
    [(Low) 2]
    [(Level a b) (+ a (cast b : i64))]
    [(Named text n) (+ (string.string-length text) (cast n : i64))]))

(define (row-ok?
  [row : (& Row)]
  [name : (& str)]
  [score : i64]
  [count : i32]
  [inner : Inner]
  [flag : bool]
  [letter : char]
  [ratio : f32]
  [scale : f64]
  [lanes : (Array u16 3)]) : bool
  (and
    (string.eq row.name name)
    (= (mode-score (& row.mode)) score)
    (= row.count count)
    (= row.inner.small inner.small)
    (= row.inner.half inner.half)
    (= row.inner.wide inner.wide)
    (= row.flag flag)
    (= row.letter letter)
    (= row.ratio ratio)
    (= row.scale scale)
    (= (array-ref row.lanes 0) (array-ref lanes 0))
    (= (array-ref row.lanes 1) (array-ref lanes 1))
    (= (array-ref row.lanes 2) (array-ref lanes 2))))

(define (bump-counters!) : unit
  (set! (array-ref counters 1).wide (+ (array-ref counters 1).wide 100))
  (set! (array-ref counters 0) (Inner 10 20 30))
  (set! (array-ref grid 1) (array 30 40))
  (set! single.inner.half 33))

(define (main) : i64
  (let
    [checks : bool
      (and
        (row-ok?
          (& (array-ref rows 0))
          "alpha"
          2
          7
          (Inner -1 -300 5000000000)
          true
          'a'
          1.5
          -2.25
          (array 1 2 65535))
        (row-ok?
          (& (array-ref rows 1))
          ""
          69991
          -12
          (Inner 127 32767 -1)
          false
          'Z'
          -0.5
          1e10
          (array 0 0 7))
        (row-ok?
          (& (array-ref rows 2))
          "gamma"
          203
          3
          (Inner -128 -32768 0)
          true
          '0'
          0.0
          0.125
          (array 9 8 7))
        (row-ok?
          (& single)
          "solo"
          1
          1
          (Inner 2 3 4)
          false
          'q'
          2.0
          3.0
          (array 5 6 7))
        (= (mode-score (& picked)) 15)
        (= (array-ref (array-ref grid 0) 1) 2))]
    (bump-counters!)
    (if (and
      checks
      (= (array-ref counters 0).wide 30)
      (= (array-ref counters 0).small 10)
      (= (array-ref counters 1).wide 106)
      (= (array-ref counters 1).half 5)
      (= (array-ref (array-ref grid 1) 0) 30)
      (= (array-ref (array-ref grid 1) 1) 40)
      (= single.inner.half 33)
      (= single.inner.wide 4))
      42
      1)))