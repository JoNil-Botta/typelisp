(import key_cases)
(import parse)
(import pins)
(import stdlib.byte_buf)
(import stdlib.git_checkout_unicode_key as collision)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector collision.Entry core) as entries)

(define fixture-dir : String
  "tests/fixtures/git-checkout-unicode17/inputs")
(define scalar-end : i64
  0x110000)
(define assigned : u8
  1)
(define noncharacter : u8
  2)
(define explicit-fold : u8
  4)
(define tagged-nfc-limit : i64
  256)

;; Use the runtime's NFC phase directly, independently of admission and folding.
(define (nfc [values : (& (Slice u32))] [file : (& str)] [line : i64]) : String
  (let
    [items : entries.Vec (entries.with-capacity (length values))]
    (for [index (iterator.range 0 (length values))]
      (match (collision.append-canonical!
        (&mut items)
        (cast (array-ref values index) : i64)
        index
        tagged-nfc-limit)
        [(collision.Appended) unit]
        [_ (pins.fail file line "NFC test exceeded the scalar limit")]))
    (match (collision.finish-key!
      (entries.view-mut (&mut items))
      1024
      (collision.Appended))
      [(collision.Key actual) actual]
      [_ (pins.fail file line "NFC test exceeded the byte limit")])))

(define (sequence [values : (& (Slice u32))]) : String
  (let
    [out : byte_buf.ByteBuf (byte_buf.with-capacity (* 4 (length values)))]
    (for [index (iterator.range 0 (length values))]
      (let
        [scalar : String
          (key_cases.scalar-text (cast (array-ref values index) : i64))]
        (set!
          out
          (byte_buf.append-bytes out (byte_buf.str-as-bytes (& scalar))))))
    (byte_buf.to-string out)))

(define (nfc-row [record : (& str)] [file : (& str)] [line : i64]) : unit
  (let
    [row : parse.Row (parse.fields record file line)]
    [values : (Array u32 64) (make-array u32 64)]
    [c2-size : i64
      (parse.scalars (& (array-ref row.fields 1)) (&mut values) file line)]
    [c2 : String (sequence (slice-view values 0 c2-size))]
    [c4-size : i64
      (parse.scalars (& (array-ref row.fields 3)) (&mut values) file line)]
    [c4 : String (sequence (slice-view values 0 c4-size))]
    (for [column (iterator.range 0 5)]
      (let
        [count : i64
          (parse.scalars
            (& (array-ref row.fields column))
            (&mut values)
            file
            line)]
        [actual : String (nfc (slice-view values 0 count) file line)]
        (unless
          (if (< column 3)
            (string.eq (& actual) (& c2))
            (string.eq (& actual) (& c4)))
          (pins.fail
            file
            line
            (str_cat.str-cat
              "NFC mismatch at column "
              (string.int->string (+ column 1)))))))))

(define (verify-nfc [text : (& str)] [file : (& str)]) : unit
  (let
    [cursor : parse.Cursor (parse.Cursor 0 1)]
    [rows : i64 0]
    (while (< cursor.offset (string.string-length text))
      (with-arena
        row
        (let
          [line : i64 cursor.line]
          [record : String (parse.record text (&mut cursor))]
          (when
            (and
              (> (string.string-length (& record)) 0)
              (!= (string.string-ref (& record) 0) '@'))
            (nfc-row (& record) file line)
            (set! rows (+ rows 1))))))
    ;; The six @Part headers are excluded from the five-column vector count.
    (unless
      (= rows 20034)
      (pins.fail file 0 "wrong number of normalization rows"))
    (io.println
      "Unicode 17 NFC corpus: {} vectors, {} comparisons"
      rows
      (* rows 5))))

(define (add-status!
  [flags : (&mut (Slice u8))]
  [text : (& str)]
  [file : (& str)]
  [kind : u8]) : unit
  (let
    [cursor : parse.Cursor (parse.Cursor 0 1)]
    (while (< cursor.offset (string.string-length text))
      (with-arena
        row
        (let
          [line : i64 cursor.line]
          [record : String (parse.record text (&mut cursor))]
          (when
            (> (string.string-length (& record)) 0)
            (let
              [fields : parse.Row (parse.fields (& record) file line)]
              (when
                (or
                  (= kind assigned)
                  (string.eq
                    (& (array-ref fields.fields 1))
                    "Noncharacter_Code_Point"))
                (let
                  [span : parse.Range
                    (parse.range (& (array-ref fields.fields 0)) file line)]
                  (for [cp (iterator.range span.first (+ span.last 1))]
                    (set!
                      (array-ref flags cp)
                      (bit-or (array-ref flags cp) kind))))))))))))

(define (key-failure
  [file : (& str)]
  [line : i64]
  [cp : i64]
  [message : (& str)]) : never
  (io.eprintln "Unicode scalar (decimal) {}" cp)
  (pins.fail file line (string.copy message)))

(define (verify-assigned
  [cp : i64]
  [expected : (& str)]
  [file : (& str)]
  [line : i64]) : unit
  (let
    [input : String (key_cases.scalar-text cp)]
    [width : i64 (string.string-length (& input))]
    ;; Additivity of decomposition before canonical ordering gives a bound
    ;; of six intermediates per original byte for every possible concatenation.
    [limits : collision.Limits (collision.Limits width (* 6 width) 72)]
    (match (collision.key (& input) limits)
      [(collision.Error _)
        (key-failure file line cp "accepted scalar failed the consumer bound")]
      [(collision.Key actual)
        (unless
          (string.eq (& actual) expected)
          (key-failure file line cp "NFKC_CF followed by NFC differs"))
        (match (collision.key (& actual) key_cases.normal-limits)
          [(collision.Key repeated)
            (unless
              (string.eq (& actual) (& repeated))
              (key-failure file line cp "key was not idempotent"))]
          [_ (key-failure file line cp "key failed subsequent admission")])])
    (unless
      (string.eq (& input) (key_cases.scalar-text cp))
      (key-failure file line cp "key changed source bytes"))))

(define (verify-fold-row!
  [flags : (&mut (Slice u8))]
  [row : (& parse.Row)]
  [file : (& str)]
  [line : i64]) : i64
  (let
    [span : parse.Range (parse.range (& (array-ref row.fields 0)) file line)]
    [values : (Array u32 64) (make-array u32 64)]
    [count : i64
      (parse.scalars (& (array-ref row.fields 2)) (&mut values) file line)]
    [expected : String (nfc (slice-view values 0 count) file line)]
    (for [cp (iterator.range span.first (+ span.last 1))]
      (let
        [status : u8 (array-ref flags cp)]
        (set! (array-ref flags cp) (bit-or status explicit-fold))
        (when
          (= status assigned)
          (with-arena scalar (verify-assigned cp (& expected) file line)))))
    (+ (- span.last span.first) 1)))

(define (verify-folds!
  [flags : (&mut (Slice u8))]
  [text : (& str)]
  [file : (& str)]) : unit
  (let
    [cursor : parse.Cursor (parse.Cursor 0 1)]
    [covered : i64 0]
    (while (< cursor.offset (string.string-length text))
      (with-arena
        row
        (let
          [line : i64 cursor.line]
          [record : String (parse.record text (&mut cursor))]
          (when
            (> (string.string-length (& record)) 0)
            (let
              [fields : parse.Row (parse.fields (& record) file line)]
              (when
                (string.eq (& (array-ref fields.fields 1)) "NFKC_CF")
                (set!
                  covered
                  (+ covered (verify-fold-row! flags (& fields) file line)))))))))
    (unless
      (= covered 10583)
      (pins.fail file 0 "wrong number of explicit fold sources"))
    (io.println "Unicode 17 NFKC_CF corpus: {} explicit source scalars" covered)))

(define (verify-omitted [cp : i64]) : unit
  (let
    [values : (Array u32 1) (array (cast cp : u32))]
    [file : String "DerivedNormalizationProps.txt"]
    [expected : String (nfc (& values) (& file) 0)]
    (verify-assigned cp (& expected) (& file) 0)))

(define (verify-rejected [cp : i64] [expected : collision.KeyErrorKind]) : unit
  (let
    [input : String (str_cat.str-cat "aa" (key_cases.scalar-text cp))]
    (key_cases.expect-error (& input) key_cases.normal-limits expected 2)))

(define (verify-rejected-scoped [cp : i64] [expected : collision.KeyErrorKind]) : unit
  (with-arena scalar (verify-rejected cp expected)))

(define (verify-spectrum [flags : (& (Slice u8))]) : unit
  (let
    [accepted : i64 0]
    [rejected : i64 0]
    [noncharacters : i64 0]
    (for [cp (iterator.range 0 scalar-end)]
      (when
        (parse.scalar? cp)
        (let
          [status : u8 (array-ref flags cp)]
          (cond
            [(!= (bit-and status noncharacter) 0)
              (verify-rejected-scoped cp (collision.Noncharacter))
              (set! noncharacters (+ noncharacters 1))]
            [(!= (bit-and status assigned) 0)
              (when
                (= (bit-and status explicit-fold) 0)
                (with-arena scalar (verify-omitted cp)))
              (set! accepted (+ accepted 1))]
            [else
              (verify-rejected-scoped cp (collision.Unassigned))
              (set! rejected (+ rejected 1))]))))
    (key_cases.require (= noncharacters 66) "noncharacter corpus count")
    (key_cases.require (= accepted 297334) "assigned corpus count")
    (key_cases.require
      (= rejected (- scalar-end (+ 2048 accepted noncharacters)))
      "unassigned corpus count")
    (io.println
      "Unicode 17 scalar corpus: {} assigned, {} unassigned, {} noncharacters"
      accepted
      rejected
      noncharacters)))

(define (main) : i64
  (key_cases.run)
  (let
    [flags : (__tl_dyn-array u8) (__tl_make-array u8 scalar-end)]
    [age : String (pins.read-pinned (& fixture-dir) 0)]
    [properties : String (pins.read-pinned (& fixture-dir) 3)]
    [folds : String (pins.read-pinned (& fixture-dir) 1)]
    [normalization : String (pins.read-pinned (& fixture-dir) 2)]
    (verify-nfc (& normalization) "NormalizationTest.txt")
    (add-status!
      (slice-mut-view flags 0 scalar-end)
      (& age)
      "DerivedAge.txt"
      assigned)
    (add-status!
      (slice-mut-view flags 0 scalar-end)
      (& properties)
      "PropList.txt"
      noncharacter)
    (verify-folds!
      (slice-mut-view flags 0 scalar-end)
      (& folds)
      "DerivedNormalizationProps.txt")
    (verify-spectrum (slice-view flags 0 scalar-end)))
  42)