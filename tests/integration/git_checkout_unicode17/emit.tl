(import pins)
(import parse)
(import read_ucd)
(import stdlib.byte_buf)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.vector)
(import stdlib.sort)
(import (stdlib.vector.vector u8) as bytes)
(import (stdlib.vector.vector u64) as pairs)
(import (stdlib.sort.vec u64) as pair-sort)

(defenum Table
  (Age)
  (Noncharacter)
  (Fold)
  (Class))

(define (append [out : (&mut out bytes.Vec)] [text : (& text str)]) : unit
  (let
    [index : i64 0]
    (while (< index (string.string-length text))
      (bytes.push-ref! out (cast (string.string-ref text index) : u8))
      (set! index (+ index 1)))))

(define (hex [out : (&mut out bytes.Vec)] [value : u32] [width : i64]) : unit
  (let
    [shift : i64 (* (- width 1) 4)]
    (when
      (>= (cast value : u64) (shl (cast 1 : u64) (cast (* width 4) : u64)))
      (pins.fail
        "git_checkout_unicode17_data.tl"
        0
        "fixed-width encoding overflow"))
    (while (>= shift 0)
      (let
        [digit : i64 (cast (bit-and (shr value (cast shift : u64)) 15) : i64)]
        (bytes.push-ref!
          out
          (cast (string.string-ref "0123456789ABCDEF" digit) : u8)))
      (set! shift (- shift 4)))))

(define (start [out : (&mut out bytes.Vec)] [name : String]) : unit
  (append
    out
    (str_cat.str-cat
      "\n;: Immutable "
      (string.copy (& name))
      " table.\n(define ("
      name
      ") : String\n  \"")))

(define (lookup [data : (& data read_ucd.Data)] [table : Table] [cp : i64]) : u32
  (match table
    [(Age)
      (if (parse.scalar? cp)
        (cast (bit-and (array-ref data.flags cp) 1) : u32)
        0)]
    [(Noncharacter) (cast (bit-and (array-ref data.flags cp) 2) : u32)]
    [(Fold) (array-ref data.folds cp)]
    [(Class) (cast (array-ref data.classes cp) : u32)]))

(define (ranges
  [out : (&mut out bytes.Vec)]
  [data : (& data read_ucd.Data)]
  [table : Table]
  [name : String]
  [width : i64]
  [expected-covered : i64]) : i64
  (when (not (string.eq (& name) "age-ranges")) (append out "\n"))
  (start out name)
  (let
    [first : i64 0]
    [rows : i64 0]
    [covered : i64 0]
    (while (< first 0x110000)
      (let
        [value : u32 (lookup data table first)]
        [last : i64 first]
        (when
          (!= value 0)
          (while (and
            (< last 0x10ffff)
            (= (lookup data table (+ last 1)) value))
            (set! last (+ last 1)))
          (hex out (cast first : u32) 6)
          (hex out (cast last : u32) 6)
          (when (> width 0) (hex out value width))
          (set! covered (+ covered (- last first) 1))
          (set! rows (+ rows 1)))
        (set! first (+ last 1))))
    (when
      (!= covered expected-covered)
      (pins.fail
        "git_checkout_unicode17_data.tl"
        0
        "generated range coverage changed"))
    (append out "\")")
    rows))

(define (decompositions
  [out : (&mut out bytes.Vec)]
  [data : (& data read_ucd.Data)]) : unit
  (let
    [cp : i64 0]
    (while (< cp 0x110000)
      (let
        [span : u32 (array-ref data.decompositions cp)]
        (when (!= span 0) (hex out (cast cp : u32) 6) (hex out span 5)))
      (set! cp (+ cp 1)))))

(define (compositions
  [out : (&mut out bytes.Vec)]
  [data : (& data read_ucd.Data)]) : i64
  (let
    [ordered : pairs.Vec (pairs.new)]
    [cp : i64 0]
    (while (< cp 0x110000)
      (let
        [span : u32 (array-ref data.decompositions cp)]
        [excluded : bool (!= (bit-and (array-ref data.flags cp) 4) 0)]
        (when
          (and (= (bit-and span 31) 3) (not excluded))
          (let
            [offset : i64 (cast (shr span 5) : i64)]
            [first : u32 (array-ref data.pool offset)]
            [second : u32 (array-ref data.pool (+ offset 1))]
            (when
              (!= (array-ref data.classes (cast first : i64)) 0)
              (pins.fail
                "UnicodeData.txt"
                (cast (array-ref data.decomposition-lines cp) : i64)
                "composition starter must have CCC zero"))
            ;; Each field needs 21 bits. Sorting the triple orders pairs
            ;; lexically while keeping the result attached.
            (pairs.push-ref!
              (&mut ordered)
              (bit-or
                (shl (cast first : u64) 42)
                (bit-or (shl (cast second : u64) 21) (cast cp : u64)))))))
      (set! cp (+ cp 1)))
    (pair-sort.sort! (&mut ordered))
    (set! cp 0)
    (while (< cp (pairs.len (& ordered)))
      (let
        [entry : u64 (pairs.get (& ordered) cp 0)]
        [result : u32 (cast (bit-and entry 0x1fffff) : u32)]
        (when
          (and
            (> cp 0)
            (= (shr entry 21) (shr (pairs.get (& ordered) (- cp 1) 0) 21)))
          (pins.fail
            "UnicodeData.txt"
            (cast
              (array-ref data.decomposition-lines (cast result : i64))
              : i64)
            "duplicate canonical composition pair"))
        (hex out (cast (shr entry 42) : u32) 6)
        (hex out (cast (bit-and (shr entry 21) 0x1fffff) : u32) 6)
        (hex out result 6))
      (set! cp (+ cp 1)))
    (pairs.len (& ordered))))

(define (generate [directory : (& directory str)]) : byte_buf.ByteBuf
  (let
    [data : read_ucd.Data (read_ucd.load directory)]
    [out : bytes.Vec (bytes.new)]
    [index : i64 0]
    (append
      (&mut out)
      ";# Generated by tests/integration/git_checkout_unicode17/generate.tl. Do not edit.\n;# See tests/fixtures/git-checkout-unicode17/UNICODE-LICENSE.txt.\n;# Immutable uppercase hexadecimal integers.")
    (append
      (&mut out)
      "\n;: Reviewed checkout table schema.\n(define (schema) : String\n  \"typelisp-git-checkout-unicode17-v1\")\n\n;: Unicode version used by every table.\n(define (unicode-version) : String\n  \"17.0.0\")\n")
    (while (< index 5)
      (let
        [pin : pins.Pin (pins.pin index)]
        (append
          (&mut out)
          (str_cat.str-cat
            "\n;; "
            pin.name
            " "
            (string.int->string pin.size)
            " "
            pin.hash)))
      (set! index (+ index 1)))
    (let
      [age-rows : i64 (ranges (&mut out) (& data) (Age) "age-ranges" 0 297400)]
      [noncharacter-rows : i64
        (ranges (&mut out) (& data) (Noncharacter) "noncharacter-ranges" 0 66)]
      [fold-rows : i64
        (ranges (&mut out) (& data) (Fold) "fold-ranges" 5 10583)]
      [class-rows : i64
        (ranges (&mut out) (& data) (Class) "class-ranges" 2 968)]
      (append (&mut out) "\n")
      (start (&mut out) "decompositions")
      (decompositions (&mut out) (& data))
      (append (&mut out) "\")")
      (append (&mut out) "\n")
      (start (&mut out) "composition-pairs")
      (let
        [composition-rows : i64 (compositions (&mut out) (& data))]
        (append (&mut out) "\")")
        (when
          (or
            (!= age-rows 743)
            (!= noncharacter-rows 18)
            (!= fold-rows 6173)
            (!= class-rows 403)
            (!= composition-rows 961))
          (pins.fail
            "git_checkout_unicode17_data.tl"
            0
            "generated table counts changed"))
        (append
          (&mut out)
          (str_cat.str-cat
            "\n\n;; Rows (age, noncharacter, fold, CCC, decomposition, composition): "
            (string.int->string age-rows)
            ", "
            (string.int->string noncharacter-rows)
            ", "
            (string.int->string fold-rows)
            ", "
            (string.int->string class-rows)
            ", 2081, "
            (string.int->string composition-rows)
            ".")))
      (start (&mut out) "scalar-pool")
      (set! index 0)
      (while (< index data.pool-size)
        (hex (&mut out) (array-ref data.pool index) 6)
        (set! index (+ index 1)))
      (append (&mut out) "\")"))
    (byte_buf.from-array-prefix out.slots out.len)))