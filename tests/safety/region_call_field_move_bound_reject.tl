(defstruct Record
  (label String)
  (value i64))

(defstruct Container
  (record Record))

(define (read-record [p : (& p Container)]) : (in p Record)
  p.record)

(define (project [p : (& p Container)]) : String
  (let
    [w (read-record p)]
    w.label))

(define (main) : i64
  42)