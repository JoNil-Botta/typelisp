;; with cleanup runs before the region reset on break.
(extern (tl_arena_poison_enable) : unit)

(import stdlib.string)

(define seen : i64
  0)

(define (close-s [s : String]) : unit
  (set!
    seen
    (+
      seen
      (if (string.eq (& s) "123456789")
        1
        100))))

(defstruct Handle
  (:cleanup close-handle)
  (s String (:cleanup close-s)))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [i : i64 0]
    (while (< i 3)
      (set! i (+ i 1))
      (with-arena
        r
        (with
          ([h (Handle (string.int->string 123456789)) close-handle])
          (when (= i 2) (break))
          unit)))
    (+ seen 40)))