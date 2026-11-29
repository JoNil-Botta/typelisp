;; An extern view constructor's view is usable while its source lives.
(import stdlib.string)

(define (consume [text : String]) : i64
  (string.string-length text))

(define (main) : i64
  (let
    [text : String (string.copy "abcdef")]
    [view : (& text str)
      (unsafe
        (string.tl_str_from_parts
          (ptr-offset (string-data (& text)) 1)
          3
          (& text)))]
    [n : i64 (string.string-length view)]
    (+ n (consume text))))