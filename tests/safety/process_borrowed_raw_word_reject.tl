;; Borrowed process storage accepts only typed references with the declared
;; lifetime; a raw machine word cannot be injected through a public builder.
(import stdlib.process_borrowed)

(define (forge [text : (& text str)]) : (process_borrowed.ProcessBorrowedStringList
    text)
  (let
    [raw : u64 0]
    (process_borrowed.args-push (process_borrowed.args-empty-like text) (& raw))))

(define (main) : i64
  0)