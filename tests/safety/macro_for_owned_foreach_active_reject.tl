;: #11395: stdlib `for` over an owned array expands through MacroExpansion and
;: ForOwnedState/ForOwnedStep; foreach-active outside foreach is still E0214.
(define (main) : i64
  (let
    [xs : (Array i64 2) (array 1 2)]
    (begin
      (for [x xs]
        (foreach-active [lane : i64] unit))
      0)))