(cfg
  (any (all linux fs-rooted-linux-test-hooks) (all windows rooted-windows-test))
  (import git_checkout_materialize_tests as suite))

(cfg
  (any (all linux fs-rooted-linux-test-hooks) (all windows rooted-windows-test))
  (define (main) : i64
    (suite.run-faults suite.record-lookup)))