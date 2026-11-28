;; An extern view constructor's result borrows from its reference operand:
;; moving the source while the view is live is rejected.
(import stdlib.string)

(unsafe
  (extern (tl_str_from_parts
    [data : (Ptr u8)]
    [len : i64]
    [text : (& text str)]) : (& text str)))

(define (consume [text : String]) : i64
  (string.string-length text))

(define (main) : i64
  (let
    [text : String (string.copy "abcdef")]
    [view : (& text str)
      (unsafe
        (tl_str_from_parts (ptr-offset (string-data (& text)) 1) 3 (& text)))]
    [n : i64 (consume text)]
    (+ n (string.string-length view))))