;; Declares the cleanup-owning element types; `owner_a` specializes vectors of
;; them, two imports away from the entry module.
(define item-cleanups : i64
  0)

(define (drop-item-value [_value : i64]) : unit
  (set! item-cleanups (+ item-cleanups 1)))

(defstruct Item
  (:cleanup cleanup-item)
  (value i64 (:cleanup drop-item-value)))

(defenum Slot
  (:cleanup cleanup-slot)
  (Empty)
  (Full Item (:owned)))