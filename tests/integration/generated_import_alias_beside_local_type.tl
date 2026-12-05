;; #10669: an aliased generated import keeps its `Vec` behind the alias, so
;; `v.Vec` and a local `Vec` are both usable side by side. The unaliased
;; import of another instance beside them is shadowed by the local `Vec`.
(import stdlib.vector)
(import (vector.vector i64) as v)
(import (vector.vector bool))

(defstruct Vec
  (x i64))

(define (main) : i64
  (let
    [xs : v.Vec (v.new)]
    [p : Vec (Vec 40)]
    (v.push! xs 2)
    (+ p.x (v.get (& xs) 0 0))))