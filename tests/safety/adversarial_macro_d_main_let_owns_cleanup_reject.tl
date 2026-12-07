;; #7863 metamorphic macro corpus: `main` itself is declared by a `: Decls` macro;
;; the program must be rejected (E0211) exactly like the hand-written form.
(defmacro (c200-main) : Decls
  `(define (main) : i64
    (let
      [h (Handle 5)]
      h.fd)))

(define closed : i64
  0)

(define (close-fd [fd : i64]) : unit
  (set! closed (+ closed fd)))

(defstruct Handle
  (:cleanup close-handle)
  (fd i64 (:cleanup close-fd)))

(c200-main)