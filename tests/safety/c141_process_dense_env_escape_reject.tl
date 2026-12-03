;; #7769: a dense env list cannot outlive the text of an override it holds.
(import stdlib.process_borrowed as pb)

(define (escape [outer : (& outer str)]) : (pb.ProcessBorrowedEnvList outer)
  (let
    [inner : String "inner"]
    (pb.env-append (pb.env-single outer outer) (pb.env-single (& inner) outer))))

(define (main) : i64
  0)