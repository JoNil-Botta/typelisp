;; #9090: a reference field chooses the struct lifetime that the function
;; field shares, in either field order; the function converts to it by place.
(defstruct Cell
  (:lifetimes a)
  (value (& a i64))
  (get (-> (& a i64) i64)))

(defstruct CellRev
  (:lifetimes a)
  (get (-> (& a i64) i64))
  (value (& a i64)))

(define (read-it [p : (& v i64)]) : i64
  (deref p))

(define (main) : i64
  (let
    [one : i64 20]
    [two : i64 22]
    [cell (Cell (& one) read-it)]
    [rev (CellRev read-it (& two))]
    (+ (cell.get cell.value) (rev.get rev.value))))