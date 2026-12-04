;; A bare `str` place does not accept string literal patterns; the mismatch
;; names the scrutinee and pattern types (#9524).
(define (code [text : (& str)]) : i64
  (match (deref text)
    ["mated" 1]
    [_ 0]))

(define (main) : i64
  (let
    [s : String "mated"]
    (code (& s))))