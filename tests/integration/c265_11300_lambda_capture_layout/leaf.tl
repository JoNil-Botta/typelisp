;; leaf.tl - Transitive 3-module struct dependency (24-byte memory-class struct).
(defstruct Entry
  (a i64)
  (b i64)
  (c i64))

(define (make-entry [a : i64] [b : i64] [c : i64]) : Entry
  (Entry a b c))