(import parse)
(import pins)
(import stdlib.string)
(import stdlib.str_cat)

;; Flag bits are Age, Noncharacter_Code_Point and Full_Composition_Exclusion.
;; Span words have a 15-bit offset and a 5-bit (length + 1). Zero means identity.
(defstruct Data
  (flags (__tl_dyn-array u8))
  (folds (__tl_dyn-array u32))
  (classes (__tl_dyn-array u8))
  (decompositions (__tl_dyn-array u32))
  (decomposition-lines (__tl_dyn-array u32))
  (pool (__tl_dyn-array u32))
  (pool-size i64))

(define (new) : Data
  (Data
    (__tl_make-array u8 0x110000)
    (__tl_make-array u32 0x110000)
    (__tl_make-array u8 0x110000)
    (__tl_make-array u32 0x110000)
    (__tl_make-array u32 0x110000)
    (__tl_make-array u32 0x8000)
    0))

(define (paint
  [data : (&mut data Data)]
  [range : parse.Range]
  [mask : u8]
  [file : (& file str)]
  [line : i64]) : unit
  (let
    [cp : i64 range.first]
    (while (<= cp range.last)
      (let
        [bits : u8 (array-ref data.flags cp)]
        (when
          (!= (bit-and bits mask) 0)
          (pins.fail file line "duplicate or overlapping property range"))
        (set! (array-ref data.flags cp) (bit-or bits mask)))
      (set! cp (+ cp 1)))))

(define (check-scalar-range
  [range : parse.Range]
  [file : (& file str)]
  [line : i64]) : unit
  (when
    (and (<= range.first 0xdfff) (>= range.last 0xd800))
    (pins.fail file line "property range intersects surrogates")))

(define (age [data : (&mut data Data)] [text : (& text str)]) : unit
  (let
    [file : String "DerivedAge.txt"]
    [cursor : parse.Cursor (parse.Cursor 0 1)]
    [total : i64 0]
    [previous-age : i64 0]
    [last : i64 -1]
    (parse.version text (& file))
    (while (< cursor.offset (string.string-length text))
      (let
        [line : i64 cursor.line]
        [record : String (parse.record text (&mut cursor))]
        (when
          (!= (string.string-length (& record)) 0)
          (let
            [row : parse.Row (parse.fields (& record) (& file) line)]
            (when
              (!= row.count 2)
              (pins.fail (& file) line "wrong Age field count"))
            (let
              [range : parse.Range
                (parse.range (& (array-ref row.fields 0)) (& file) line)]
              [version : String (string.copy (& (array-ref row.fields 1)))]
              [length : i64 (string.string-length (& version))]
              (when
                (or
                  (< length 3)
                  (> length 4)
                  (!= (string.string-ref (& version) (- length 2)) '.'))
                (pins.fail (& file) line "invalid Age version"))
              (let
                [major : i64
                  (parse.number
                    (string.substring (& version) 0 (- length 2))
                    10
                    17
                    (& file)
                    line)]
                [minor : i64
                  (parse.number
                    (string.substring (& version) (- length 1) 1)
                    10
                    9
                    (& file)
                    line)]
                [current-age : i64 (+ (* major 10) minor)]
                (when
                  (or
                    (< current-age 11)
                    (> current-age 170)
                    (< current-age previous-age))
                  (pins.fail (& file) line "invalid or unsorted Age group"))
                (when (!= current-age previous-age) (set! last -1))
                (when
                  (<= range.first last)
                  (pins.fail (& file) line "unsorted or overlapping Age group"))
                (paint data range 1 (& file) line)
                (set! total (+ total (- range.last range.first) 1))
                (set! last range.last)
                (set! previous-age current-age)))))))
    (when
      (!= total 299448)
      (pins.fail (& file) cursor.line "Age code point count changed"))))

(define (store-span
  [data : (&mut data Data)]
  [values : (& values (Array u32 64))]
  [length : i64]
  [file : (& file str)]
  [line : i64]) : u32
  (when
    (or
      (< length 0)
      (> length 30)
      (>= data.pool-size 0x8000)
      (> (+ data.pool-size length) 0x8000))
    (pins.fail file line "span or scalar pool overflow"))
  (if (= length 0)
    1
    (let
      [offset : i64 data.pool-size]
      [index : i64 0]
      (while (< index length)
        (set! (array-ref data.pool (+ offset index)) (array-ref values index))
        (set! index (+ index 1)))
      (set! data.pool-size (+ offset length))
      (cast (+ (* offset 32) length 1) : u32))))

(define (noncharacters [data : (&mut data Data)] [text : (& text str)]) : unit
  (let
    [file : String "PropList.txt"]
    [cursor : parse.Cursor (parse.Cursor 0 1)]
    [last : i64 -1]
    [ranges : i64 0]
    [total : i64 0]
    (parse.version text (& file))
    (while (< cursor.offset (string.string-length text))
      (let
        [line : i64 cursor.line]
        [record : String (parse.record text (&mut cursor))]
        (when
          (!= (string.string-length (& record)) 0)
          (let
            [row : parse.Row (parse.fields (& record) (& file) line)]
            (when
              (!= row.count 2)
              (pins.fail (& file) line "wrong property field count"))
            (when
              (string.eq (& (array-ref row.fields 1)) "Noncharacter_Code_Point")
              (let
                [range : parse.Range
                  (parse.range (& (array-ref row.fields 0)) (& file) line)]
                (check-scalar-range range (& file) line)
                (when
                  (<= range.first last)
                  (pins.fail
                    (& file)
                    line
                    "unsorted or overlapping noncharacters"))
                (paint data range 2 (& file) line)
                (set! last range.last)
                (set! ranges (+ ranges 1))
                (set! total (+ total (- range.last range.first) 1))))))))
    (when
      (or (!= ranges 18) (!= total 66))
      (pins.fail (& file) cursor.line "noncharacter counts changed"))))

(define (normalization-properties
  [data : (&mut data Data)]
  [text : (& text str)]) : unit
  (let
    [file : String "DerivedNormalizationProps.txt"]
    [cursor : parse.Cursor (parse.Cursor 0 1)]
    [last-excluded : i64 -1]
    [last-fold : i64 -1]
    [exclusions : i64 0]
    [fold-rows : i64 0]
    [fold-scalars : i64 0]
    [empty-scalars : i64 0]
    [max-fold : i64 0]
    [values : (Array u32 64) (make-array u32 64)]
    (parse.version text (& file))
    (while (< cursor.offset (string.string-length text))
      (let
        [line : i64 cursor.line]
        [record : String (parse.record text (&mut cursor))]
        (when
          (!= (string.string-length (& record)) 0)
          (let
            [row : parse.Row (parse.fields (& record) (& file) line)]
            (when
              (or (< row.count 2) (> row.count 3))
              (pins.fail
                (& file)
                line
                "wrong normalization property field count"))
            (cond
              [(string.eq
                (& (array-ref row.fields 1))
                "Full_Composition_Exclusion")
                (when
                  (!= row.count 2)
                  (pins.fail (& file) line "unexpected exclusion value"))
                (let
                  [range : parse.Range
                    (parse.range (& (array-ref row.fields 0)) (& file) line)]
                  (check-scalar-range range (& file) line)
                  (when
                    (<= range.first last-excluded)
                    (pins.fail
                      (& file)
                      line
                      "unsorted or overlapping exclusions"))
                  (paint data range 4 (& file) line)
                  (set! last-excluded range.last)
                  (set! exclusions (+ exclusions (- range.last range.first) 1)))]
              [(string.eq (& (array-ref row.fields 1)) "NFKC_CF")
                (when
                  (!= row.count 3)
                  (pins.fail (& file) line "missing NFKC_CF mapping field"))
                (let
                  [range : parse.Range
                    (parse.range (& (array-ref row.fields 0)) (& file) line)]
                  [count : i64
                    (parse.scalars
                      (& (array-ref row.fields 2))
                      (&mut values)
                      (& file)
                      line)]
                  [size : i64 (+ (- range.last range.first) 1)]
                  [cp : i64 range.first]
                  (check-scalar-range range (& file) line)
                  (when
                    (<= range.first last-fold)
                    (pins.fail
                      (& file)
                      line
                      "unsorted or overlapping NFKC_CF ranges"))
                  (when
                    (> count max-fold)
                    (when
                      (and
                        (>= count 18)
                        (or (!= count 18) (!= cp 0xfdfa) (!= size 1)))
                      (pins.fail
                        (& file)
                        line
                        "maximum NFKC_CF expansion changed"))
                    (set! max-fold count))
                  (let
                    [span : u32
                      (store-span data (& values) count (& file) line)]
                    (while (<= cp range.last)
                      (set! (array-ref data.folds cp) span)
                      (set! cp (+ cp 1))))
                  (set! last-fold range.last)
                  (set! fold-rows (+ fold-rows 1))
                  (set! fold-scalars (+ fold-scalars size))
                  (when (= count 0) (set! empty-scalars (+ empty-scalars size))))]
              [else unit])))))
    (when
      (or
        (!= exclusions 1120)
        (!= fold-rows 6183)
        (!= fold-scalars 10583)
        (!= empty-scalars 4174)
        (!= max-fold 18)
        (!= data.pool-size 8027))
      (pins.fail (& file) cursor.line "normalization property counts changed"))))

(define (unicode-data [data : (&mut data Data)] [text : (& text str)]) : unit
  (let
    [file : String "UnicodeData.txt"]
    [cursor : parse.Cursor (parse.Cursor 0 1)]
    [last : i64 -1]
    [class-count : i64 0]
    [distinct-classes : i64 0]
    [class-seen : (Array bool 256) (make-array bool 256)]
    [decomposition-count : i64 0]
    [values : (Array u32 64) (make-array u32 64)]
    (while (< cursor.offset (string.string-length text))
      (let
        [line : i64 cursor.line]
        [record : String (parse.record text (&mut cursor))]
        [row : parse.Row (parse.fields (& record) (& file) line)]
        (when
          (!= row.count 15)
          (pins.fail (& file) line "wrong UnicodeData field count"))
        (let
          [cp : i64
            (parse.number
              (& (array-ref row.fields 0))
              16
              0x10ffff
              (& file)
              line)]
          [class : i64
            (parse.number (& (array-ref row.fields 3)) 10 255 (& file) line)]
          [decomposition : String (string.copy (& (array-ref row.fields 5)))]
          (when
            (<= cp last)
            (pins.fail
              (& file)
              line
              "unsorted or duplicate UnicodeData code point"))
          (set! last cp)
          ;; All pinned First/Last range records have default CCC and decomposition.
          ;; Neither field needs expansion over those ranges.
          (when
            (!= class 0)
            (when
              (not (parse.scalar? cp))
              (pins.fail
                (& file)
                line
                "non-scalar with nonzero combining class"))
            (set! (array-ref data.classes cp) (cast class : u8))
            (set! class-count (+ class-count 1))
            (when
              (not (array-ref class-seen class))
              (set! (array-ref class-seen class) true)
              (set! distinct-classes (+ distinct-classes 1))))
          (when
            (and
              (> (string.string-length (& decomposition)) 0)
              (!= (string.string-ref (& decomposition) 0) '<'))
            (when
              (or (not (parse.scalar? cp)) (and (>= cp 0xac00) (<= cp 0xd7a3)))
              (pins.fail
                (& file)
                line
                "invalid scalar for explicit canonical decomposition"))
            (let
              [count : i64
                (parse.scalars (& decomposition) (&mut values) (& file) line)]
              (when
                (or (< count 1) (> count 2))
                (pins.fail
                  (& file)
                  line
                  "canonical decomposition requires one or two scalars"))
              (set!
                (array-ref data.decompositions cp)
                (store-span data (& values) count (& file) line))
              (set! (array-ref data.decomposition-lines cp) (cast line : u32))
              (set! decomposition-count (+ decomposition-count 1)))))))
    (when
      (or
        (!= class-count 968)
        (!= distinct-classes 55)
        (!= decomposition-count 2081)
        (!= data.pool-size 11154))
      (pins.fail
        (& file)
        cursor.line
        "UnicodeData CCC, decomposition or pool counts changed"))))

(define (normalization-corpus [text : (& text str)]) : unit
  (let
    [file : String "NormalizationTest.txt"]
    [cursor : parse.Cursor (parse.Cursor 0 1)]
    [sections : i64 0]
    [vectors : i64 0]
    [values : (Array u32 64) (make-array u32 64)]
    (parse.version text (& file))
    (while (< cursor.offset (string.string-length text))
      (let
        [line : i64 cursor.line]
        [record : String (parse.record text (&mut cursor))]
        (when
          (> (string.string-length (& record)) 0)
          (if (= (string.string-ref (& record) 0) '@')
            (begin
              (when
                (or
                  (>= sections 6)
                  (not
                    (string.eq
                      (& record)
                      (str_cat.str-cat "@Part" (string.int->string sections)))))
                (pins.fail (& file) line "unexpected normalization section"))
              (set! sections (+ sections 1)))
            (let
              [row : parse.Row (parse.fields (& record) (& file) line)]
              [column : i64 0]
              (when
                (or
                  (= sections 0)
                  (!= row.count 6)
                  (!= (string.string-length (& (array-ref row.fields 5))) 0))
                (pins.fail
                  (& file)
                  line
                  "wrong normalization vector field count"))
              (while (< column 5)
                (when
                  (=
                    (parse.scalars
                      (& (array-ref row.fields column))
                      (&mut values)
                      (& file)
                      line)
                    0)
                  (pins.fail (& file) line "empty normalization vector column"))
                (set! column (+ column 1)))
              (set! vectors (+ vectors 1)))))))
    (when
      (or (!= sections 6) (!= vectors 20034))
      (pins.fail
        (& file)
        cursor.line
        "normalization section or vector count changed"))))

(define (load [directory : (& directory str)]) : Data
  (let
    [age-text : String (pins.read-pinned directory 0)]
    [normalization-text : String (pins.read-pinned directory 1)]
    [corpus-text : String (pins.read-pinned directory 2)]
    [properties-text : String (pins.read-pinned directory 3)]
    [unicode-text : String (pins.read-pinned directory 4)]
    [data : Data (new)]
    (age (&mut data) (& age-text))
    (noncharacters (&mut data) (& properties-text))
    (normalization-properties (&mut data) (& normalization-text))
    (unicode-data (&mut data) (& unicode-text))
    (normalization-corpus (& corpus-text))
    data))