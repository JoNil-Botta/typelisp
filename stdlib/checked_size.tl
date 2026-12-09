;# Checked non-negative storage sizes, without collection dependencies.
;#
;# Invalid operands or signed-i64 overflow abort with status 134 and
;# `size: arithmetic overflow` before arithmetic or allocation. Callers retain
;# responsibility for the live-prefix and ownership invariants of their storage.
;: Existing runtime abort ABI; importing a collection here would create cycles.
(extern (size-abort [message : String]) : never (:symbol "tl_abort_string"))

;: Add non-negative sizes after proving the sum is representable.
(define (add [left : i64] [right : i64]) : i64
  ;; Plain `if` keeps this import-free module independent of the core macros.
  (if (if (< left 0)
    true
    (if (< right 0)
      true
      (> left (- 9223372036854775807 right))))
    (size-abort "size: arithmetic overflow\n")
    (+ left right)))

;: Return a count whose element-byte product is representable.
;:
;: Zero-sized elements accept every non-negative count. The allocation primitive
;: retains its independent byte-size check; this boundary runs before callers
;: allocate or mutate storage derived from a new count.
(define (elements [count : i64] [element-bytes : i64]) : i64
  (let
    [negative : bool
      (if (< count 0)
        true
        (< element-bytes 0))]
    [too-large : bool
      (if (> element-bytes 0)
        (> count (/ 9223372036854775807 element-bytes))
        false)]
    (if (if negative
      true
      too-large)
      (size-abort "size: arithmetic overflow\n")
      count)))

;: Abort for a size sum that wrapped. Out of line and cold so a caller's single
;: sign test leaves its hot path small enough to inline.
(define (overflow)
  (:cold) : never
  (size-abort "size: arithmetic overflow\n"))