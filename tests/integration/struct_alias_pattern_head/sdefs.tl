;; sdefs.tl - Declarations for struct_alias_pattern_head/main.tl (#10636).
(defstruct Pt
  (x i64)
  (y i64))

(defstruct Seg
  (a Pt)
  (b Pt))