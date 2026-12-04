(import git_checkout_materialize_tests as suite)

(define (main) : i64
  (suite.run suite.record-lookup))