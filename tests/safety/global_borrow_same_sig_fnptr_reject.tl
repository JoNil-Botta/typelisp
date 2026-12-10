;; #11159: a value-taken function with the SAME signature as an indirect call
;; while a global is borrowed must still be rejected with E0222.
(import stdlib.string)

(defstruct State
  (value i64))

(define g : State
  (State 40))

(define (mutate-str [s : String]) : String
  (set! g (State (string.string-length (& s))))
  s)

(define fn-str : (-> String String)
  mutate-str)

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
    [_keep : (-> String String) fn-str]
    (read-with (& g) (call-str pure-id "ok"))))