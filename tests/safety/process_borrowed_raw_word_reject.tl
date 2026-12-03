;; Borrowed process storage accepts only typed references with the declared
;; lifetime; a raw machine word cannot be injected through the public
;; reference-carrying variant that commands store for cwd and stdin.
(import stdlib.process_borrowed)

(define (forge [text : (& text str)]) : (process_borrowed.ProcessBorrowedMaybeString
    text)
  (let
    [raw : u64 0]
    (process_borrowed.ProcessBorrowedSomeString (& raw))))

(define (main) : i64
  0)