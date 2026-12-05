(module written_type_dep)

;; A dependency whose signature names an unknown type (#8739).
(define (count [items : Missing]) : i64
  0)