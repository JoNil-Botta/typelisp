;; flat_import_shadow_main.tl - Regression for #10696: named module's own
;; function beats a flat generated import in both local and cross-module lowering.
(import flat_import_shadow_m as m)

(define (main) : i64
  (+ (m.val) (+ (m.len 19) (m.from-flat))))