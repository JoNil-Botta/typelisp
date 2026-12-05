(defstruct Record
  (label String)
  (value i64))

(defstruct Container
  (record Record))

(define (read-record [p : (& p Container)]) : (in p Record)
  p.record)

(define (project [p : (& p Container)]) : String
  (read-record p).label)

(define (main) : i64
  42)