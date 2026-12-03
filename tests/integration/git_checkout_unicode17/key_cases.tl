(import stdlib.byte_buf)
(import stdlib.git_checkout_unicode_key as collision)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.string_utf8 as utf8)
(import stdlib.vector)
(import (vector.vector collision.Entry core) as entries)

(define normal-limits : collision.Limits
  (collision.Limits 255 16384 16384))

(define (require [ok : bool] [message : (& str)]) : unit
  (unless ok (io.panic message)))

(define (expect-key
  [input : (& str)]
  [expected : (& str)]
  [limits : collision.Limits]
  [label : (& str)]) : unit
  (let
    [before : String (string.copy input)]
    (match (collision.key input limits)
      [(collision.Key actual) (require (string.eq (& actual) expected) label)]
      [(collision.Error _) (io.panic label)])
    (require (string.eq input (& before)) "key changed input bytes")))

(define (expect-zero-slots [input : (& str)] [limit : i64] [empty-key : bool]) : unit
  (let
    [limits : collision.Limits (collision.Limits 255 limit 0)]
    [prefix (collision.collect-entries input limits)]
    [items : entries.Vec (tuple-ref prefix 0)]
    (require
      (= (entries.capacity (& items)) 0)
      "reserved an entry slot without an admitted leaf")
    (match (collision.key input limits)
      [(collision.Key actual)
        (require (and empty-key (string.eq (& actual) "")) "expected empty key")]
      [(collision.Error err)
        (require
          (and
            (not empty-key)
            (= err.offset 0)
            (match err.kind
              [(collision.IntermediateLimit) true]
              [_ false]))
          "expected zero-slot rejection")])))

(define (kind-code [kind : collision.KeyErrorKind]) : i64
  (match kind
    [(collision.InvalidUtf8 _) 0]
    [(collision.Noncharacter) 1]
    [(collision.Unassigned) 2]
    [(collision.InputLimit) 3]
    [(collision.IntermediateLimit) 4]
    [(collision.OutputLimit) 5]
    [(collision.SizeOverflow) 6]))

(define (expect-error
  [input : (& str)]
  [limits : collision.Limits]
  [kind : collision.KeyErrorKind]
  [offset : i64]) : unit
  (let
    [before : String (string.copy input)]
    (match (collision.key input limits)
      [(collision.Error actual)
        (require (= actual.offset offset) "wrong collision key byte offset")
        (require
          (match kind
            [(collision.InvalidUtf8 want)
              (match actual.kind
                [(collision.InvalidUtf8 got)
                  (and
                    (string.eq
                      (utf8.error-kind-name want.kind)
                      (utf8.error-kind-name got.kind))
                    (= want.sequence-start got.sequence-start)
                    (= want.failure-offset got.failure-offset))]
                [_ false])]
            [_ (= (kind-code kind) (kind-code actual.kind))])
          "wrong collision key error kind")]
      [(collision.Key _) (io.panic "unexpected collision key success")])
    (require (string.eq input (& before)) "key error changed input bytes")))

(define (scalar-text [cp : i64]) : String
  (match (utf8.encode-scalar cp)
    [(utf8.Encoded text) text]
    [(utf8.EncodeError _) (io.panic "invalid test scalar")]))

(define (assigned-cases) : unit
  (expect-key "Å" "å" normal-limits "cross-mapping composition")
  (expect-key "Å" "å" normal-limits "canonical alias")
  (expect-key "Ａ" "a" normal-limits "compatibility alias")
  (expect-key "Straße" "strasse" normal-limits "full casefold")
  (expect-key "strassf" "strassf" normal-limits "distinct casefold neighbor")
  (expect-key "ạ́" "ạ́" (collision.Limits 5 3 5) "reorder and compose")
  (expect-key "̣́̀" "̣́̀" normal-limits "leading marks sorted stably")
  (expect-key "क़" "क़" normal-limits "canonical composition exclusion")
  (expect-key
    "A̅̊"
    "a̅̊"
    normal-limits
    "an equal-CCC mark blocks composition")
  (expect-key "𖵪" "𖵪" normal-limits "chained Unicode 16 composition")
  (expect-key
    "𖵣̴𖵧"
    "𖵣̴𖵧"
    normal-limits
    "a mark blocks a starter pair")
  (expect-key "a­̊" "å" normal-limits "default ignorable between mappings")
  (expect-key "­" "" (collision.Limits 2 0 0) "empty fold")
  (expect-key "" "" (collision.Limits 0 0 0) "empty input")
  (expect-key "각" "각" normal-limits "Hangul L/V/T composition")
  (expect-key "힣" "힣" normal-limits "last Hangul syllable")
  (expect-key "𐐀" "𐐨" normal-limits "supplementary casefold")
  (expect-key
    "ﷺ"
    "صلى الله عليه وسلم"
    normal-limits
    "18-scalar expansion")
  (expect-key "\x00A\x01" "\x00a\x01" normal-limits "embedded NUL and control")
  (expect-key
    (scalar-text 0x10fffd)
    (scalar-text 0x10fffd)
    normal-limits
    "private use")
  (expect-key
    (scalar-text 0x1c89)
    (scalar-text 0x1c8a)
    normal-limits
    "Unicode 16 case mapping")
  (expect-key
    (scalar-text 0xa7ce)
    (scalar-text 0xa7cf)
    normal-limits
    "Unicode 17 case mapping"))

(define (with-bytes [prefix : (& str)] [suffix : (& (Slice u8))]) : String
  (let
    [out : byte_buf.ByteBuf
      (byte_buf.with-capacity (+ (string.string-length prefix) (length suffix)))]
    (set! out (byte_buf.append-bytes out (byte_buf.str-as-bytes prefix)))
    (for [index (iterator.range 0 (length suffix))]
      (set! out (byte_buf.push out (array-ref suffix index))))
    (byte_buf.to-string out)))

(define (offset-cases) : unit
  (expect-error "aå" (collision.Limits 2 8 8) (collision.InputLimit) 1)
  (expect-error "aß" (collision.Limits 3 2 8) (collision.IntermediateLimit) 1)
  (expect-error "aß" (collision.Limits 3 3 2) (collision.OutputLimit) 1)
  (expect-error
    "aﷺ"
    (collision.Limits 4 18 100)
    (collision.IntermediateLimit)
    1)
  (expect-error "̣́" (collision.Limits 4 2 2) (collision.OutputLimit) 2)
  ;; U+0F73 expands to two marks that both sort before U+0301.
  (expect-error "ཱི́" (collision.Limits 5 3 6) (collision.OutputLimit) 2)
  (expect-key
    "ཱི́"
    "ཱི́"
    (collision.Limits 5 3 8)
    "reordered expansion at cap")
  ;; The three bytes of the composite belong to the starter at byte zero.
  (expect-error "ạ́" (collision.Limits 5 3 2) (collision.OutputLimit) 0)
  (expect-error "ạ́" (collision.Limits 5 3 3) (collision.OutputLimit) 1)
  ;; Appending ogonek changes the starter and absorbs the earlier macron.
  ;; The NFC of the five-byte prefix uses five bytes, the full key only four.
  (expect-error "ọ̄" (collision.Limits 5 3 4) (collision.OutputLimit) 1)
  (expect-key
    "ǭ̣"
    "ǭ̣"
    (collision.Limits 7 4 4)
    "later composition shrinks NFC")
  (expect-key "Å" "å" (collision.Limits 3 2 2) "composed bytes at cap")
  (expect-error
    (with-bytes "ß" (& (array 0xff)))
    (collision.Limits 3 8 1)
    (collision.OutputLimit)
    0)
  (expect-error "ß﷐" (collision.Limits 5 8 1) (collision.OutputLimit) 0)
  (expect-error "ß͸" (collision.Limits 4 8 1) (collision.OutputLimit) 0)
  (expect-error "ßå" (collision.Limits 3 8 1) (collision.OutputLimit) 0)
  (expect-error "ßa" (collision.Limits 2 8 1) (collision.OutputLimit) 0)
  (expect-error "ßß" (collision.Limits 4 3 1) (collision.OutputLimit) 0)
  (expect-error "ßß" (collision.Limits 4 3 2) (collision.IntermediateLimit) 2)
  ;; U+0344's first leaf would change the earlier starter's width if retained.
  (expect-error "ä́" (collision.Limits 3 2 1) (collision.IntermediateLimit) 1)
  (expect-error "ß" (collision.Limits 2 1 0) (collision.IntermediateLimit) 0)
  (expect-error "­a" (collision.Limits 3 0 0) (collision.IntermediateLimit) 2)
  (expect-error
    (with-bytes "a﷐" (& (array 0xff)))
    normal-limits
    (collision.Noncharacter)
    1)
  (expect-error
    (with-bytes "a͸" (& (array 0xff)))
    normal-limits
    (collision.Unassigned)
    1)
  (expect-error
    (with-bytes "a" (& (array 0xf0 0x90)))
    normal-limits
    (collision.InvalidUtf8 (utf8.DecodeError (utf8.Truncated) 1 3))
    3)
  (expect-error
    (with-bytes "a" (& (array 0xed 0xa0 0x80)))
    normal-limits
    (collision.InvalidUtf8 (utf8.DecodeError (utf8.Surrogate) 1 2))
    2)
  (expect-error
    (with-bytes "a" (& (array 0xf4 0x90 0x80 0x80)))
    normal-limits
    (collision.InvalidUtf8 (utf8.DecodeError (utf8.OutOfRange) 1 2))
    2)
  (expect-error
    (with-bytes "a" (& (array 0xe2 0x78 0x80)))
    normal-limits
    (collision.InvalidUtf8 (utf8.DecodeError (utf8.InvalidContinuation) 1 2))
    2)
  (expect-error "" (collision.Limits -1 0 0) (collision.SizeOverflow) 0)
  (expect-error "" (collision.Limits 0 -1 0) (collision.SizeOverflow) 0)
  (expect-error "" (collision.Limits 0 0 -1) (collision.SizeOverflow) 0)
  (expect-key
    "x"
    "x"
    (collision.Limits 0x7fffffffffffffff 0x7fffffffffffffff 0x7fffffffffffffff)
    "maximum declared sizes"))

(define (alignments) : unit
  (let
    [input : String "Å𐐀"]
    [length : i64 (string.string-length (& input))]
    [padded : String "................................Å𐐀"]
    (for [offset (iterator.range 0 33)]
      (let
        [view
          (string.substring-view (& padded) (- 32 offset) (+ offset length))]
        [expected : String
          (str_cat.str-cat (string.substring (& padded) 0 offset) "å𐐨")]
        (expect-key
          view
          (& expected)
          normal-limits
          "UTF-8 at varied byte offsets")
        (for [cut (iterator.range offset (+ offset length))]
          (let
            [start : i64
              (cond
                [(= cut offset) offset]
                [(< cut (+ offset 3)) (+ offset 1)]
                [else (+ offset 3)])]
            (expect-error
              view
              (collision.Limits cut 16384 16384)
              (collision.InputLimit)
              start)))))))

(define (repeat [pattern : (& str)] [count : i64]) : String
  (let
    [width : i64 (string.string-length pattern)]
    [out : byte_buf.ByteBuf (byte_buf.with-capacity (* width count))]
    (for [_index (iterator.range 0 count)]
      (set! out (byte_buf.append-bytes out (byte_buf.str-as-bytes pattern))))
    (byte_buf.to-string out)))

(define (checkout-limits) : unit
  (let
    [input : String (repeat "ﷺ" 85)]
    [expected : String (repeat "صلى الله عليه وسلم" 85)]
    (expect-key
      (& input)
      (& expected)
      normal-limits
      "255-byte checkout component")
    (expect-error
      (& input)
      (collision.Limits 254 16384 16384)
      (collision.InputLimit)
      252)
    (expect-error
      (& input)
      (collision.Limits 255 1529 16384)
      (collision.IntermediateLimit)
      252)
    (expect-error
      (& input)
      (collision.Limits 255 16384 2804)
      (collision.OutputLimit)
      252)))

(define (stress [count : i64]) : unit
  (let
    [high : String (repeat "́" count)]
    [low : String (repeat "̣" count)]
    [input : String
      (str_cat.str-cat (string.copy (& high)) (string.copy (& low)))]
    [expected : String (str_cat.str-cat low high)]
    [limits : collision.Limits
      (collision.Limits (* count 4) (* count 2) (* count 4))]
    [expansion : String (repeat "ﷺ" count)]
    [expanded : String (repeat "صلى الله عليه وسلم" count)]
    [bytes : i64 (string.string-length (& expanded))]
    (expect-key (& input) (& expected) limits "reverse CCC runs")
    (expect-key (& expected) (& expected) limits "equal CCC runs")
    (expect-error
      (& input)
      (collision.Limits (* count 4) (* count 2) (- (* count 4) 1))
      (collision.OutputLimit)
      (- (* count 4) 2))
    (expect-key
      (& expansion)
      (& expanded)
      (collision.Limits (* count 3) (* count 18) bytes)
      "long expansion at exact limits")))

(define (overflow-cases) : unit
  (let
    [max-size : i64 0x7fffffffffffffff]
    (match (collision.admit-size
      (- collision.scalar-storage-limit 1)
      1
      max-size
      collision.scalar-storage-limit
      (collision.IntermediateLimit)
      17)
      [(collision.Appended) unit]
      [_ (io.panic "lost final representable intermediate slot")])
    (match (collision.admit-size
      collision.scalar-storage-limit
      1
      max-size
      collision.scalar-storage-limit
      (collision.IntermediateLimit)
      17)
      [(collision.Rejected err)
        (require
          (and (= err.offset 17) (= (kind-code err.kind) 6))
          "intermediate element-byte overflow")]
      [_ (io.panic "accepted overflowing intermediate allocation")])
    (match (collision.admit-size
      (- collision.storage-byte-limit 3)
      4
      max-size
      collision.storage-byte-limit
      (collision.OutputLimit)
      19)
      [(collision.Rejected err)
        (require
          (and (= err.offset 19) (= (kind-code err.kind) 6))
          "output storage rounding overflow")]
      [_ (io.panic "accepted overflowing output allocation")])
    (match (collision.admit-size
      (- max-size 1)
      4
      max-size
      max-size
      (collision.OutputLimit)
      21)
      [(collision.Rejected err)
        (require
          (and (= err.offset 21) (= (kind-code err.kind) 5))
          "output addition must compare before adding")]
      [_ (io.panic "accepted overflowing byte count")])))

(define (run) : unit
  (assigned-cases)
  (offset-cases)
  (expect-zero-slots "" 0 true)
  (expect-zero-slots "­­" 0 true)
  (expect-zero-slots "­­" 16 true)
  (expect-zero-slots "a" 0 false)
  (overflow-cases)
  (alignments)
  (checkout-limits)
  (with-arena smaller (stress 4096))
  (with-arena larger (stress 8192)))