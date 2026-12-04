;; A selected alias of an imported enum names the nominal enum: constructors,
;; bare and qualified match patterns, and annotations through the alias all
;; resolve to the defining module's variants. An imported macro whose
;; parameter type is a selected `Expr` alias takes a syntax operand (#10609).
(module selected_enum_alias)

(import selected_enum_alias_defs)
(import selected_enum_alias_defs.Shape as Sh)

(define (area [shape : Sh]) : i64
  (match shape
    [(Sq side) (* side side)]
    [(Rect width height) (* width height)]
    [(Dot) 0]))

(define (qualified-area [shape : Sh]) : i64
  (match shape
    [(Sh.Sq side) (* side side)]
    [(Sh.Rect width height) (* width height)]
    [(Sh.Dot) 0]))

(define (make-rect [width : i64] [height : i64]) : Sh
  (Sh.Rect width height))

(define (main) : i64
  (let
    [square : Sh (Sh.Sq 4)]
    [rect : Sh (make-rect 2 3)]
    [dot : Sh (Sh.Dot)]
    [bare : Sh (Sq 2)]
    (+
      (area square)
      (qualified-area rect)
      (area dot)
      (qualified-area (Sh.Sq 4))
      (area bare)
      (- (selected_enum_alias_defs.twice (area bare)) 8))))