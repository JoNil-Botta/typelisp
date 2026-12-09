;; flat_import_shadow_gen.tl - Generated module provider for #10696 regression.
(defmacro (gen-b [_key : String]) : Module
  `(begin
    (module generated.b)
    (define (len [v : bool]) : bool
      v)
    (define (from-gen [x : i64]) : i64
      (+ x 1))))