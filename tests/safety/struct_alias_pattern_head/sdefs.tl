;; sdefs.tl - Declarations for struct_alias_pattern_head/local_shadow_reject.tl (#10636).
(defstruct Pt
  (x i64)
  (y i64))

(defstruct Seg
  (a Pt)
  (b Pt))

(defenum E
  (A)
  (B i64))

(define (mk) : Pt
  (Pt 40 2))