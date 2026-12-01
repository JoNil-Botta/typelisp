(import format_debug_owner_beta as right)
(import format_debug_owner_alpha as left)
(import stdlib.byte_buf)
(import stdlib.comptime)
(import stdlib.format)
(import stdlib.io)
(import stdlib.string)

(define constructions : i64
  0)

(define (make-item) : left.Item
  (+= constructions 1)
  (left.Item "once" 42))

(defmacro (debug-hook-status [T : type]) : i64
  (comptime.expr-list-nth
    (comptime.borrowed-owner-hook
      T
      "debug"
      (comptime.module-value-type "stdlib.format" "debug-hook-tail"))
    0))

(define (main) : i64
  (let
    [right-empty : right.Item right.Item.Empty]
    [item (left.Item "a\n" 42)]
    [rendered (format.format "{:#X?}" item)]
    [retained (left.SavedPlan (left.retain-item (& item)))]
    [destination (byte_buf.with-capacity 96)]
    [result (format.write! destination "{:#X?}" item)]
    (io.print "{:#X?}" item)
    (io.eprint "{:#X?}" item)
    (if (and
      (match result
        [(FormatOk) true]
        [_ false])
      (string.eq rendered (byte_buf.to-string destination))
      (string.eq rendered "Item {\n    name: \"a\\n\",\n    value: 0x2A,\n}")
      (string.eq (format.format "{}" item) "item-display")
      (string.eq
        (format.format "{0:?}/{0:x?}" (make-item))
        "Item { name: \"once\", value: 42 }/Item { name: \"once\", value: 2a }")
      (= constructions 1)
      (string.eq (left.replay-item retained.plan) rendered)
      (= left.debug-calls 7)
      (string.eq item.name "a\n")
      (string.eq (format.format "{:x?}" (left.Other 42)) "2a")
      (unsafe
        (string.eq
          (format.format "{:X?}/{:?}" (right.Item.Full 42) right-empty)
          "Full(2A)/Empty"))
      (= (debug-hook-status left.Item) 1)
      (= (debug-hook-status right.Item) 2)
      (= (debug-hook-status i64) 0))
      42
      1)))