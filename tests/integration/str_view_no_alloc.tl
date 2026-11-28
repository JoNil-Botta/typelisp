(import stdlib.string)
(import stdlib.profile)

(defstruct Window
  (:lifetimes r)
  (text (& r str)))

(define (full [text : (& r str)]) : (& r str)
  (string.slice-view text 0 (string.string-length text)))

(define (trimmed [text : (& r str)]) : (Window r)
  (Window (string.trim-view (full text))))

(define (borrowed-views-do-not-allocate?) : bool
  (let
    [text : String " abc "]
    [before : i64 (profile.alloc-total)]
    [i : i64 0]
    [matches : i64 0]
    (while (< i 1000)
      (let
        [a : (& text str) (string.substring-view (& text) 1 3)]
        [b : (& text str) (string.slice-view (& text) 1 3)]
        [c : (& text str) (string.trim-view (& text))]
        (when (and (string.eq a b) (string.eq b c)) (+= matches 1))
        (+= i 1)))
    (let
      [after : i64 (profile.alloc-total)]
      (and (= matches 1000) (= after before)))))

(define (main) : i64
  (let
    [text : String (string.copy " abc ")]
    [zero : (Array String 1) (make-array String 1)]
    [window : (Window text) (trimmed text)]
    [empty : (& text str) (string.substring-view window.text 3 0)]
    (if (and
      (borrowed-views-do-not-allocate?)
      (comptime (= (size-of (type (& r str))) (size-of (type String))))
      (comptime (= (size-of (type (Window r))) 16))
      (string.eq empty (full (array-ref zero 0)))
      (unsafe
        (= (ptr->int (string-data empty)) 0))
      (string.eq window.text "abc")
      (string.eq (full "literal") "literal"))
      42
      1)))