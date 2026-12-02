(import pins)
(import stdlib.string)
(import stdlib.str_cat)

(defstruct Cursor
  (offset i64)
  (line i64))

(defstruct Row
  (fields (__tl_dyn-array String))
  (count i64))

(defstruct Range
  (first i64)
  (last i64))

(define (scalar? [cp : i64]) : bool
  (and (>= cp 0) (<= cp 0x10ffff) (or (< cp 0xd800) (> cp 0xdfff))))

;; Skip comments, preserving the physical line number of every record.
(define (record [text : (& text str)] [cursor : (&mut cursor Cursor)]) : String
  (let
    [start : i64 cursor.offset]
    [end : i64 start]
    [length : i64 (string.string-length text)]
    (while (and
      (< end length)
      (!= (string.string-ref text end) '\n')
      (!= (string.string-ref text end) '#'))
      (set! end (+ end 1)))
    (set! cursor.offset end)
    (while (and
      (< cursor.offset length)
      (!= (string.string-ref text cursor.offset) '\n'))
      (set! cursor.offset (+ cursor.offset 1)))
    (when (< cursor.offset length) (set! cursor.offset (+ cursor.offset 1)))
    (set! cursor.line (+ cursor.line 1))
    (string.trim (string.substring text start (- end start)))))

(define (fields [text : (& text str)] [file : (& file str)] [line : i64]) : Row
  (let
    [items : (__tl_dyn-array String) (__tl_make-array String 15)]
    [count : i64 0]
    [start : i64 0]
    [length : i64 (string.string-length text)]
    [index : i64 0]
    (while (<= index length)
      (when
        (or (= index length) (= (string.string-ref text index) ';'))
        (when (= count 15) (pins.fail file line "too many fields"))
        (set!
          (array-ref items count)
          (string.trim (string.substring text start (- index start))))
        (set! count (+ count 1))
        (set! start (+ index 1)))
      (set! index (+ index 1)))
    (Row items count)))

(define (number
  [text : (& text str)]
  [radix : i64]
  [limit : i64]
  [file : (& file str)]
  [line : i64]) : i64
  (let
    [index : i64 0]
    [length : i64 (string.string-length text)]
    [value : i64 0]
    (when (= length 0) (pins.fail file line "empty integer"))
    (while (< index length)
      (let
        [c : i64 (cast (string.string-ref text index) : i64)]
        [digit : i64
          (cond
            [(and (>= c 48) (<= c 57)) (- c 48)]
            [(and (>= c 65) (<= c 70)) (- c 55)]
            [else -1])]
        (when
          (or
            (< digit 0)
            (>= digit radix)
            (> digit limit)
            (> value (/ (- limit digit) radix)))
          (pins.fail file line "integer outside checked domain"))
        (set! value (+ (* value radix) digit)))
      (set! index (+ index 1)))
    value))

(define (range [text : (& text str)] [file : (& file str)] [line : i64]) : Range
  (let
    [length : i64 (string.string-length text)]
    [index : i64 0]
    (while (and (< index length) (!= (string.string-ref text index) '.'))
      (set! index (+ index 1)))
    (let
      [first : i64
        (number (string.substring text 0 index) 16 0x10ffff file line)]
      [last : i64 first]
      (when
        (< index length)
        (when
          (or
            (>= (+ index 1) length)
            (!= (string.string-ref text (+ index 1)) '.'))
          (pins.fail file line "malformed range delimiter"))
        (set!
          last
          (number
            (string.substring text (+ index 2) (- length (+ index 2)))
            16
            0x10ffff
            file
            line)))
      (when (> first last) (pins.fail file line "reversed range"))
      (Range first last))))

(define (version [text : (& text str)] [file : (& file str)]) : unit
  (let
    [header : String
      (str_cat.str-cat
        "# "
        (string.replace (string.copy file) ".txt" "-17.0.0.txt")
        "\n")]
    (when
      (not
        (string.eq
          (string.substring text 0 (string.string-length (& header)))
          (& header)))
      (pins.fail file 1 "expected Unicode 17.0.0 header"))))

;; Decode a space-separated scalar field. A caller-owned buffer bounds its size.
(define (scalars
  [text : (& text str)]
  [values : (&mut values (Array u32 64))]
  [file : (& file str)]
  [line : i64]) : i64
  (let
    [index : i64 0]
    [length : i64 (string.string-length text)]
    [count : i64 0]
    (while (< index length)
      (let
        [start : i64 index]
        (while (and (< index length) (!= (string.string-ref text index) ' '))
          (set! index (+ index 1)))
        (when (= count 64) (pins.fail file line "scalar sequence too long"))
        (let
          [cp : i64
            (number
              (string.substring text start (- index start))
              16
              0x10ffff
              file
              line)]
          (when
            (not (scalar? cp))
            (pins.fail file line "non-scalar in sequence"))
          (set! (array-ref values count) (cast cp : u32)))
        (set! count (+ count 1)))
      (while (and (< index length) (= (string.string-ref text index) ' '))
        (set! index (+ index 1))))
    count))