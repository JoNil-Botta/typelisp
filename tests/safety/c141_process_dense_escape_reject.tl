;; #7769: appending shorter-lived text cannot extend it to the caller's lifetime.
(import stdlib.process_borrowed as pb)

(define (escape [outer : (& outer str)]) : (pb.ProcessBorrowedStringList outer)
  (let
    [inner : String "inner"]
    (pb.args-push (pb.args-single outer) (& inner))))

(define (main) : i64
  0)