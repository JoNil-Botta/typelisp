;; A user module spelled like a generated stdlib vector, with its own
;; `with-capacity`, `zeroed` and a counting `push-ref!`: the optimizer's
;; zero-fill rewrite trusts lowering's provenance, not the module name, so this
;; zero-push loop stays a loop and exits 8 at every opt level.
(module stdlib.vector.generated.spoof)

(define pushes : i64
  0)

(defstruct Vec
  (slots i64)
  (len i64)
  (cap i64))

(define (with-capacity [cap : i64]) : Vec
  (Vec 0 0 cap))

(define (zeroed [count : i64]) : Vec
  (Vec 0 count count))

(define (push-ref! [v : (&mut v Vec)] [value : i64]) : unit
  (set! pushes (+ pushes 1))
  (set! v.len (+ v.len value 1)))

(define (fill [n : i64]) : Vec
  (let
    [v : Vec (with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (push-ref! (&mut v) 0)
      (set! i (+ i 1)))
    v))

(define (main) : i64
  (let
    [v : Vec (fill 4)]
    (+ v.len pushes (zeroed 0).len)))