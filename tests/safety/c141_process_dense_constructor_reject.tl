;; #7769: dense borrowed storage is opaque; safe code outside the module cannot
;; construct a list with forged slots or length.
(import stdlib.process_borrowed as pb)

(define (forge [text : (& text str)]) : (pb.ProcessBorrowedStringList text)
  (pb.ProcessBorrowedStringList
    (__tl_make-array (pb.ProcessBorrowedMaybeString text) 0)
    4))

(define (main) : i64
  0)