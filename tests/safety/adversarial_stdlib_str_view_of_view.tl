;; #7063 adversarial stdlib: a substring-view of a view cannot reach the parent's later bytes.
(import stdlib.string)

(define (main) : i64
  (let
    [s : String "hello world"]
    [v (string.substring-view (& s) 6 5)]
    (string.string-length (string.substring-view v 1 5))))