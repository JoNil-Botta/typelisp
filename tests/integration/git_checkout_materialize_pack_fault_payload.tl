(cfg
  (any (all linux fs-rooted-linux-test-hooks) (all windows rooted-windows-test))
  (import git_checkout_materialize_tests as suite))
(cfg
  (any (all linux fs-rooted-linux-test-hooks) (all windows rooted-windows-test))
  (import git_checkout_materialize_pack_tests as pack))

(cfg
  (any (all linux fs-rooted-linux-test-hooks) (all windows rooted-windows-test))
  (define (main) : i64
    (pack.open-fixtures)
    (suite.run-faults pack.lookup)))