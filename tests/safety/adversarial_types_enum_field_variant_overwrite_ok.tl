;; Overwriting an enum struct field with a narrower variant reads the new variant.
(defenum E
  (S u8)
  (L i64 i64))

(defstruct H
  (e E)
  (k i64))

(define (main) : i64
  (let
    [h : H (H (L 1 2) 6)]
    (begin
      (set! h.e (S (cast 3 : u8)))
      (match h.e
        [(S b) (+ (cast b : i64) h.k)]
        [(L a b) 100]))))