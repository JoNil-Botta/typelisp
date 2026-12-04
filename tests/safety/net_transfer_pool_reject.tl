(import stdlib.net)

;; An adapter cannot manufacture a handle to an uninitialized staging bank.
(define (fake) : net.TransferPool
  (array-ref (make-array net.TransferPool 1) 0))

(define (main) : i64
  42)