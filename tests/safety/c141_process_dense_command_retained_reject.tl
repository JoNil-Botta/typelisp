;; #7769: command builders consume the command they extend; a retained command
;; cannot observe a later env append.
(import stdlib.process_borrowed as pb)

(define (main) : i64
  (let
    [text : String "A"]
    [base : (pb.ProcessBorrowedCommand text text text text text)
      (pb.command-empty (& text))]
    [extended : (pb.ProcessBorrowedCommand text text text text text)
      (pb.command-with-env base (& text) (& text))]
    (pb.env-count (& (pb.command-env (& base))))))