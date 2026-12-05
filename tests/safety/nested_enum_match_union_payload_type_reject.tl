(defenum Single
  (Token))

(defenum Multiple
  (Token)
  (Extra))

(defenum Choice
  (First Single)
  (Second Multiple)
  (Third))

(defenum WrappedChoice
  (Wrap Choice))

(define (score [value : WrappedChoice]) : i64
  (match value
    ;; The same spelling covers all of Single but leaves Multiple.Extra.
    [(Wrap (or (First (Token)) (Second (Token)))) 1]
    [(Wrap (Third)) 2]))

(define (main) : i64
  0)