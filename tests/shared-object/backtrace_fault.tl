;; The TypeLisp side of the shared-object backtrace regression (#8975): `fault`
;; divides by a runtime divisor, and the C driver in
;; scripts/verify-linux-shared-object-code-model.sh calls it with zero. The DSO
;; must report the source-located division error and a symbolized frame instead
;; of needing a text relocation for its backtrace table.
(define (fault [divisor : i64]) : i64
  (/ 42 divisor))

;; Not run in a shared object, which has no entry; it keeps `fault` reachable
;; until #8194's export policy roots exported functions.
(define (main) : i64
  (fault 1))