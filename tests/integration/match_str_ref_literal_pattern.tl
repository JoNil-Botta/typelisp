;; String literal patterns compare contents on a borrowed `(& str)` scrutinee,
;; as on an owned `String` (#9524).
(define (code [text : (& str)]) : i64
  (match text
    ["mated" 1]
    ["virgin" 2]
    [_ 0]))

(define (main) : i64
  (let
    [s : String "virgin"]
    (code (& s))))