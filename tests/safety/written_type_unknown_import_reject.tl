;; An unknown type in an imported module is reported in that module's file at
;; the written type (#8739).
(import written_type_dep)

(define (main) : i64
  (written_type_dep.count 0))