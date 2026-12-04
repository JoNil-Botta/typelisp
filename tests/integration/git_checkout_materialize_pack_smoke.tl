(import git_checkout_materialize_pack_tests as pack)
(import git_checkout_materialize_tests as suite)

(define (main) : i64
  (pack.open-fixtures)
  (suite.run pack.lookup))