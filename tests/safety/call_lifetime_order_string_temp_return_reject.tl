;; A result that may be a String temporary cannot outlive the call (#9087).
(import stdlib.string)

(define (pick [x : (& t str)] [y : (& t str)]) : (& t str)
  y)

(define (mk) : String
  (string.concat "temporary " "string"))

(define (probe [keep : (& a str)]) : (& a str)
  (pick keep (mk)))

(define (main) : i64
  0)