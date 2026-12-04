;; Selected-item aliases of a function, a constant, a struct and a macro,
;; used from macro templates and directly, resolve to the selected items even
;; when the target module declares items spelled like the aliases (#9707).
(import dep.helper as hh)
(import dep.base as kk)
(import dep.Point as Pp)
(import dep.five as mm)

(defmacro (call-hh) : i64
  `(hh))

(defmacro (get-kk) : i64
  `kk)

(defmacro (sum-pp) : i64
  `(let
    [p : Pp (Pp 1 2)]
    (+ p.x p.y)))

(defmacro (call-mm) : i64
  `(mm))

(define (main) : i64
  (let
    [templated : i64 (+ (call-hh) (get-kk) (sum-pp) (call-mm))]
    [direct : i64
      (+
        (hh)
        kk
        (let
          [p : Pp (Pp 1 2)]
          (+ p.x p.y))
        (mm))]
    (- (+ templated direct) 48)))