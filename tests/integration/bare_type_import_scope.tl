;; An aliased generated import keeps its types behind the alias (#10634): a
;; later unaliased instance owns the bare `Vec`, even though the aliased
;; String instance was generated first.
(import stdlib.vector)
(import (vector.vector String) as sv)
(import (vector.vector i64))

(define (main) : i64
  (let
    [v : Vec (new)]
    [w : sv.Vec (sv.new)]
    (push! v 40)
    (sv.push-ref! (&mut w) "x")
    (+ (get (& v) 0 0) (+ (len (& v)) (sv.len (& w))))))