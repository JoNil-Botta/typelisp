;; #10950 negative control: explicitly qualifying the local same-named enum's variant
;; is still rejected when the imported enum is expected.
(import c223_enum_type_dep as dep)

(defenum Val
  (Num i64)
  (Bx (Box i64)))

(define (main) : i64
  (dep.show-val (Val.Num 1)))