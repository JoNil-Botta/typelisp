(import binding_owner_decoy)
(import binding_owner_store.*)
(import stdlib.string)

(define (main) : i64
  (match (& current)
    [(Text s)
      (clear)
      (string.string-length s)]
    [Vacant 0]))