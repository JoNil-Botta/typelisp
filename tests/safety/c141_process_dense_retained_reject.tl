;; #7769: builders append in place, so a list passed to a builder is consumed;
;; keeping a prefix requires an explicit `args-clone`.
(import stdlib.process_borrowed as pb)

(define (main) : i64
  (let
    [text : String "a"]
    [prefix : (pb.ProcessBorrowedStringList text) (pb.args-single (& text))]
    [longer : (pb.ProcessBorrowedStringList text)
      (pb.args-push prefix (& text))]
    (+ (pb.args-count (& prefix)) (pb.args-count (& longer)))))