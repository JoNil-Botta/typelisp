(defstruct Big
  (a i64)
  (b i64)
  (c i64)
  (d i64))

(define g : Big
  (Big 1 2 3 4))

(define (main) : i64
  (read-after (& g)))

(define (read-after [r : (& r Big)]) : i64
  (inspect (& Empty))
  r.a)

(define (drop-word [n : i64]) : unit
  (set! g (Big n n n n)))

(defenum Item
  (:cleanup close-item)
  (Held i64 (:cleanup drop-word))
  (Empty))

(define (inspect [_item : (& Item)]) : unit
  unit)