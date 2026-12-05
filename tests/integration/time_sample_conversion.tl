(import stdlib.time)

(define (main) : i64
  (unless
    (= (time.timespec-ms 0 0 0 9223372036854775 807999999) 9223372036854775807)
    (return 1))
  (unless (= (time.timespec-ms 0 0 0 9223372036854775 808000000) -2) (return 2))
  (unless (= (time.timespec-ms 0 0 0 0 1000000000) -1) (return 3))
  (unless (= (time.timespec-ms 0 -1 0 5 0) -3) (return 4))
  (unless
    (= (time.timespec-ms 1 1 1 9223372036854775806 9223372036854775807) 999)
    (return 5))
  (unless
    (= (time.timespec-ms 1 1 1 4611686018427387904 9223372036854775807) 500)
    (return 6))
  (unless (= (time.timespec-ms 1 1 1 9223372036854775807 1) -2) (return 7))
  (unless (= (time.timespec-ms 1 1 0 7 4) -3) (return 8))
  (unless (= (time.timespec-ms 1 1 1 7 0) -1) (return 9))
  (unless (= (time.timespec-ms 2 0 0 3577643008 27111902) 0) (return 10))
  (unless (= (time.timespec-ms 2 0 0 3577643007 27111902) -1) (return 11))
  (unless
    (= (time.timespec-ms 2 0 0 4294967295 4294967295) 1833029933770955)
    (return 12))
  (unless (= (time.timespec-ms 2 0 0 4294967296 0) -1) (return 13))
  (unless (= (time.timespec-ms 7 0 0 0 0) -3) (return 14))
  42)