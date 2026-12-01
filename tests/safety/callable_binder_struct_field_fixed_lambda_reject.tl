;; #9090: a lambda fixed to `keep` does not become a field of a struct whose
;; annotation chooses `other`: a fixed lifetime is never chosen.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) i64)))

(define (read [_p : (& keep i64)] [q : (& other i64)]) : i64
  (let
    [ops : (Ops other)
      (Ops
        (lambda ([z : (& keep i64)]) : i64
          (deref z)))]
    (ops.get q)))

(define (main) : i64
  0)