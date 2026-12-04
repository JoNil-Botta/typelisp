;; A field cleanup hook named by a `: Decls` template is a hygienic global;
;; checking the generated struct renders it through the structural session
;; instead of aborting in intern-str (#10508).
(define n : i64
  0)

(define (h [x : i64]) : unit
  (set! n (+ n x)))

(defmacro (gen) : Decls
  `(defstruct S
    (:cleanup close-s)
    (a i64 (:cleanup h))))

(gen)

(define (main) : i64
  (let
    [s : S (S 3)]
    (close-s s))
  n)