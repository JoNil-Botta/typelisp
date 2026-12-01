(import lec_gx)

(defmacro (mk) : Module
  `(begin
    (module gen.lec_nested)
    (import lec_gx)
    (defenum Res
      (Ok i64)
      (Err i64))
    (define (val [r : Res]) : i64
      (match r
        [(Ok v) v]
        [(Err _) 0]))
    (define (mk-ok) : Res
      (Ok 11))
    (lec_gx.extra)))