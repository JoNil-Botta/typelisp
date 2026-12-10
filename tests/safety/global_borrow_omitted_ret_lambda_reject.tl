;; #11159: a lambda with omitted return type whose parameters match an indirect
;; call lands in param-wild and must still be rejected with E0222.
(import stdlib.string)

(defstruct State
  (value i64))

(define g : State
  (State 40))

(define (register-lambda) : (-> String String)
  (lambda ([s : String])
    (set! g (State (string.string-length (& s))))
    s))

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
    [_keep : (-> String String) (register-lambda)]
    (read-with (& g) (call-str pure-id "ok"))))