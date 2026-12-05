;; #10705: a struct with a declared cleanup and no field metadata is
;; discharged only whole: moving its one move-only field out of the box
;; empties it as a whole move would, but its cleanup never runs.
(defstruct Payload
  (b (Box i64)))

(defstruct Res
  (:cleanup cleanup-res)
  (p Payload))

(define (main) : i64
  (let
    [bx (box (Res (Payload (box 7))))]
    [a (deref bx).p]
    (deref a.b)))