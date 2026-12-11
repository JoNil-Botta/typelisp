;; C281 precision: a slice-pattern element of an untyped scrutinee, projected
;; and cast to an integer, still joins the scrutinee's function types.
(import stdlib.string)

(defstruct Hooks
  (on-step (-> i64 i64)))

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (go [f : (CFunc non-null (-> i32 i32))]) : i32
  (f (cast 1 : i32)))

(define (mkf) : (CFunc non-null (-> i32 i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32)))))

(define (stash [items : (& (Slice Hooks))]) : unit
  (match items
    [(slice first & _)
      (let
        [_a : u64
          (unsafe
            (cast first.on-step : u64))]
        unit)]
    [_ unit]))

(define (main) : i64
  (let
    [hooks : (Array Hooks 1) (array (Hooks leak))]
    (stash (& hooks)))
  (with-scratch (go (mkf)))
  0)