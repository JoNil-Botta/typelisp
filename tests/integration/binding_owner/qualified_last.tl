(import ops as o)
(import decoy)

(define (main) : i64
  (cond
    [(!= decoy.step 7) 1]
    [(!= (o.run) 42) 2]
    [(!= (o.invoke o.step) 42) 3]
    [else (o.check-cells)]))