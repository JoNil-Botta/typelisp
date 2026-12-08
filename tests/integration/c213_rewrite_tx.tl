(import rewrite_tx_core_tests as suite)

(define (main) : i64
  (if (= (suite.run) 0)
    42
    1))