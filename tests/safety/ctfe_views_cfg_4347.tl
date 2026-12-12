(define (main) : i64
  (comptime
    (let
      [n : i64 0]
      (while (< n 4347)
        (set!
          n
          (+
            n
            (cfg
              test
              0
              (cfg
                test
                0
                (cfg
                  test
                  0
                  (cfg
                    test
                    0
                    (cfg test 0 (cfg test 0 (cfg test 0 (cfg test 0 1)))))))))))
      n)))