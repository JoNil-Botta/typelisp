;; #7769: dense borrowed env storage is opaque; safe code outside the module
;; cannot rewrite its length past the stored slots.
(import stdlib.process_borrowed as pb)

(define (main) : i64
  (let
    [text : String "A"]
    [env : (pb.ProcessBorrowedEnvList text) (pb.env-single (& text) (& text))]
    (set! env.len 8)
    (pb.env-count (& env))))