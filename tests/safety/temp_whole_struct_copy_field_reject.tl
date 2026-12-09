;; #10717: projecting a Copy field from a temporary whole-cleanup struct skips
;; its cleanup hook and leaks its fields.
(define (free-cell [cell : (Box i64)]) : unit
  (let
    [_ (deref cell)]
    unit))

(defstruct Res
  (:cleanup close-res)
  (tag i64)
  (cell (Box i64) (:cleanup free-cell)))

(define (mk-res) : Res
  (Res 7 (box 1)))

(define (main) : i64
  (mk-res).tag)