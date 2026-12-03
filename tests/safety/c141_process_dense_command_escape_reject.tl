;; #7769: a borrowed command cannot outlive appended argv text.
(import stdlib.process_borrowed as pb)

(define (escape [exe : (& exe str)]) : (pb.ProcessBorrowedCommand
    exe
    exe
    exe
    exe
    exe)
  (let
    [inner : String "inner"]
    (pb.command-with-args (pb.command-empty exe) (pb.args-single (& inner)))))

(define (main) : i64
  0)