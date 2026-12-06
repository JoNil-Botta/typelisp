;; Native driver for the #7080 Git-over-SSH adapter: real upload-pack v2 and
;; v0 captures through the authenticated SSH exec engine and a sealed scripted
;; peer, including ls-refs, env refusal on the same channel and Git failures.
(import stdlib.iterator)
(import stdlib.string)
(import git_ssh_transport_tests as fixtures)

(define (fetch-ok? [v2 : bool] [split : i64]) : bool
  (if v2
    (fixtures.st-v2-script split split)
    (fixtures.st-v0-script split split))
  (let
    [outcome : String (fixtures.st-fetch)]
    (fixtures.st-check-fetch v2 "native")
    (string.eq
      (& outcome)
      (if v2
        "v2 deepen ofs-delta"
        "v0 deepen ofs-delta"))))

(define (env-refused-ok? [v2 : bool]) : bool
  (fixtures.st-env-refused-script v2)
  (let
    [outcome : String (fixtures.st-fetch)]
    (fixtures.st-check-fetch v2 "native env refused")
    (string.eq
      (& outcome)
      (if v2
        "v2 deepen ofs-delta"
        "v0 deepen ofs-delta"))))

(define (ls-refs-ok?) : bool
  (fixtures.st-ls-script 5 5)
  (let
    [outcome : String (fixtures.st-fetch-ls)]
    (string.eq (& outcome) "v2 deepen ofs-delta")))

(define (failures-ok?) : bool
  (for [case (iterator.range 0 fixtures.st-git-failures)]
    (let
      [expected : String (fixtures.st-git-failure-script case)]
      [outcome : String (fixtures.st-fetch)]
      (unless (string.eq (& outcome) (& expected)) (return false))))
  true)

(define (main) : i64
  (if (and
    (fetch-ok? true 1)
    (fetch-ok? true 512)
    (fetch-ok? false 3)
    (env-refused-ok? false)
    (env-refused-ok? true)
    (ls-refs-ok?)
    (failures-ok?))
    42
    1))