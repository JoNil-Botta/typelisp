;; Native driver for the #7079 smart-HTTP Git adapter: real `git http-backend`
;; v2 and v0 captures through scripted one-byte and chunked HTTP/1.1 exchanges.
(import stdlib.string)
(import git_http_transport_tests as fixtures)

(define (fetch-ok? [v2 : bool] [chunked : bool] [split : i64]) : bool
  (if v2
    (fixtures.gh-v2-script chunked split)
    (fixtures.gh-v0-script chunked split))
  (let
    [outcome : String (fixtures.gh-fetch)]
    (fixtures.gh-check-fetch v2 "native")
    (string.eq
      (& outcome)
      (if v2
        "v2 deepen ofs-delta closed"
        "v0 deepen ofs-delta closed"))))

(define (main) : i64
  (if (and
    (fetch-ok? true false 1)
    (fetch-ok? true true 7)
    (fetch-ok? false false 3)
    (fetch-ok? false true 1))
    42
    1))