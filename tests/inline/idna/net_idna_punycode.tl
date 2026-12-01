; RFC 3492 section 7.1 samples A–S. The core ignores optional mixed-case
; annotation on nonbasic digits, so expected digits are normalized there.
(import stdlib.net.idna_punycode as puny)
(import stdlib.string)
(import stdlib.string_utf8 as utf8)
(import stdlib.iterator)
(import stdlib.test)

(define (vector [plain : (& str)] [encoded : (& str)] [name : (& str)]) : unit
  (let
    [raw : (Array u8 80) (make-array u8 80)]
    [runes : (Array puny.Rune 80) (make-array puny.Rune 80)]
    [decoded : puny.Decoded (puny.Decoded (make-array puny.Rune 80) 0)]
    [result : puny.Payload (puny.Payload (make-array u8 80) 0)]
    [count : i64 0]
    [cursor : i64 0]
    [size : i64 (string.string-length encoded)]
    (while (< cursor (string.string-length plain))
      (match (utf8.decode-at plain cursor)
        [(utf8.Scalar cp next)
          (set!
            (array-ref runes count)
            (puny.Rune (cast cp.value : i64) cursor))
          (+= count 1)
          (set! cursor next)]
        [_ (test.assert-true false (string.copy name))]))
    (for [j (iterator.range 0 size)]
      (set! (array-ref raw j) (cast (string.string-ref encoded j) : u8)))
    (match (puny.decode! (slice-view raw 0 size) (&mut decoded))
      [(puny.DecodedOk) unit]
      [_ (test.assert-true false (string.copy name))])
    (test.assert-i64-eq decoded.count count (string.copy name))
    (for [j (iterator.range 0 count)]
      (test.assert-i64-eq
        (array-ref decoded.runes j).cp
        (array-ref runes j).cp
        (string.copy name)))
    (match (puny.encode! (slice-view runes 0 count) (&mut result) 80)
      [(puny.Encoded) unit]
      [_ (test.assert-true false (string.copy name))])
    (test.assert-i64-eq result.count size (string.copy name))
    (for [j (iterator.range 0 size)]
      (test.assert-i64-eq
        (cast (array-ref result.digits j) : i64)
        (cast (array-ref raw j) : i64)
        (string.copy name)))))

(define (main) : i64
  0)