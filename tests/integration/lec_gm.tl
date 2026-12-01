(defmacro (mk) : Module
  `(begin
    (module gen.lec_flat)
    (defstruct Cell
      (v i64))
    (defenum Shape
      (Sq i64)
      (Ci i64))
    (define (mkc) : Cell
      (Cell 11))
    (define (mks) : Shape
      (Sq 11))
    (define (get) : i64
      11)))