;; `reset` is the imported one, which assigns the borrowed `cell`, whichever
;; module is imported first (#11529).
(import entry_star_borrow_owner.*)
(import entry_star_borrow_decoy)
(import stdlib.string)

(define (main) : i64
  (setup)
  (match (& cell)
    [(Full v)
      (begin
        (reset)
        (string-length v))]
    [_ (entry_star_borrow_decoy.touch 1)]))