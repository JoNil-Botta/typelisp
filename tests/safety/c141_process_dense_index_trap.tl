;; #7769: dense borrowed argv reads stop at the live length, not the grown
;; capacity, so a stale index past the last entry panics.
(import stdlib.process_borrowed as pb)

(define (main) : i64
  (let
    [text : String "a"]
    [args : (pb.ProcessBorrowedStringList text)
      (pb.args-push (pb.args-single (& text)) (& text))]
    (string-length (pb.args-ref (& args) 2))))