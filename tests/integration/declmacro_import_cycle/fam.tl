;; Declaration generator shared by the import-cycle cases (#11320).
(import stdlib.comptime)

(defmacro (gen [name : comptime.Expr]) : Decls
  `(begin
    (define (,name [c : char]) : String
      (if (= c 'q')
        "z"
        "yy"))))