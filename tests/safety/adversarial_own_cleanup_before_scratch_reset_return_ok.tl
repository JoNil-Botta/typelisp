;; with cleanup runs before the scratch reset on return.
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

(define (work) : i64
  (with-scratch
    (with
      ([h (Handle (string.int->string 123456789)) close-handle])
      (return 41))))

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (+ (work) seen))