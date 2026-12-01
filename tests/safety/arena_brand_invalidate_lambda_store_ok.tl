;; #9256: a lambda captures by value, so its store of `v` goes into its own
;; copy of `bx`. The body's `bx` still refers to `z` when it is read after the
;; arena ends.
(import stdlib.arena)

(defstruct RefBox
  (:lifetimes m)
  (value (& m i64)))

(define (release [owner : (arena.Arena r) (:invalidate r)]) : unit
  (arena.destroy-safe! owner))

; Accepted: `bx.value` is read after the end, but it never held `v`.
(define (f [ar : (arena.Arena r) (:invalidate r)] [v : (& r i64)]) : i64
  (let
    [z : i64 2]
    [y : i64 1]
    [bx : (RefBox y) (RefBox (& z))]
    [k : i64
      ((lambda () : i64
          (begin
            (set! bx.value v)
            0)))]
    (begin
      (release ar)
      (+ k (deref bx.value)))))

(define (main) : i64
  (let
    [ar (arena.make)]
    [cell (in-arena ar (box (ann 7 : i64)))]
    (+ 40 (f ar (& (deref cell))))))