(import stdlib.net.http_body_source as body)

(defstruct Retained
  (:lifetimes input)
  (scratch (&mut input bytes)))

(define (retain [output : (&mut output bytes)] [_anchor : (& input i64)]) : (Retained
    input)
  (Retained output))

(define (main) : i64
  42)