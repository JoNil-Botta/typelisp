(import dmh_um)

(define (get) : i64
  9)

(dmh_um.relay (get))

(define (main) : i64
  (if (= (rd-caller) 9)
    (rd-generated)
    0))