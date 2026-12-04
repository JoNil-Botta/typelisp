(cfg
  (any (all linux fs-rooted-linux-test-hooks) (all windows rooted-windows-test))
  (import git_checkout_materialize_tests as suite))
(cfg
  (all linux fs-rooted-linux-test-hooks)
  (import git_checkout_materialize_race_tests as races))
(cfg
  (all linux fs-rooted-linux-test-hooks)
  (import stdlib.fs_rooted_linux as linux))

;; Linux also repeats the replacement sweep with one-byte writes, so the
;; writer's callback runs between partial writes of each file.
(cfg
  (all linux fs-rooted-linux-test-hooks)
  (define (main) : i64
    (let
      [faults : i64 (suite.run-faults suite.record-lookup)]
      (linux.linux-rooted-test-reset!)
      (linux.linux-rooted-test-set-write-max! 1)
      (let
        [races : i64 (races.run false)]
        (linux.linux-rooted-test-reset!)
        (if (= faults races)
          faults
          1)))))

(cfg
  (all windows rooted-windows-test)
  (define (main) : i64
    (suite.run-faults suite.record-lookup)))