;; #11159: an indirect call through a typed function parameter does not pull
;; in unrelated value-taken functions whose signatures differ.
(import stdlib.string)

(defstruct State
  (value i64))

(define g : State
  (State 40))

(define (mutate-i64 [n : i64]) : i64
  (set! g (State (+ n 1)))
  n)

(define (mutate-ret [s : String]) : i64
  (set! g (State (string.string-length (& s))))
  0)

(define fn-i64 : (-> i64 i64)
  mutate-i64)
(define fn-ret : (-> String i64)
  mutate-ret)

(define (pure-id [s : String]) : String
  s)

(define (call-str [f : (-> String String)] [s : String]) : i64
  (let
    [out : String (f s)]
    (string.string-length (& out))))

(define (read-with [r : (& r State)] [n : i64]) : i64
  (+ r.value n))

(define (main) : i64
  (let
    [_keep1 : (-> i64 i64) fn-i64]
    [_keep2 : (-> String i64) fn-ret]
    (read-with (& g) (call-str pure-id "ok"))))