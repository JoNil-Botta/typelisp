(import stdlib.runtime)
(import stdlib.thread)

(define (worker-line [_unused : i64]) : i64
  (runtime.runtime-test-write-output! "bb")
  17)

(define (main) : i64
  (let
    [storage : (__tl_dyn-array u8) (__tl_make-array u8 7)]
    [address : i64
      (unsafe
        (runtime.ptr-arg (ptr-cast (__tl_array-data storage) : (Ptr u8))))]
    (set! (array-ref storage 6) (cast 77 : u8))
    (unsafe
      (runtime.runtime-test-suite-begin-with-output! address 6))
    (match (unsafe
      (thread.spawn worker-line 0))
      [(ThreadSpawnErr _) (return 1)]
      [(ThreadSpawnOk worker)
        (runtime.runtime-test-write-output! "aa")
        (let
          [result
            (unsafe
              (thread.join worker))]
          (unless (= (thread.join-result-value-or result -1) 17) (return 2)))])
    (unless (= (runtime.runtime-test-output-byte-count) 6) (return 3))
    (when (runtime.runtime-test-output-exceeded?) (return 4))
    (let
      [one : u8 (array-ref storage 0)]
      [two : u8 (array-ref storage 3)]
      (unless
        (or
          (and (= one (cast 'a' : u8)) (= two (cast 'b' : u8)))
          (and (= one (cast 'b' : u8)) (= two (cast 'a' : u8))))
        (return 5))
      (unless (= (array-ref storage 1) one) (return 6))
      (unless (= (array-ref storage 4) two) (return 7)))
    (unless (= (array-ref storage 2) (cast 10 : u8)) (return 8))
    (unless (= (array-ref storage 5) (cast 10 : u8)) (return 9))
    (runtime.runtime-test-case-begin!)
    (runtime.runtime-test-assertion-failure! "excess")
    (unless (runtime.runtime-test-case-finish!) (return 10))
    (unless (= runtime.runtime-test-failed-count 1) (return 11))
    (unless (runtime.runtime-test-output-exceeded?) (return 12))
    (unless (= runtime.runtime-test-output-length 6) (return 13))
    (unless (= (array-ref storage 6) (cast 77 : u8)) (return 14))
    (runtime.runtime-test-case-begin!)
    (when runtime.runtime-test-case-failed (return 26))
    (unless (= runtime.runtime-test-failed-count 1) (return 27))
    (runtime.runtime-test-seal-output!)
    (when runtime.runtime-test-suite-active (return 15))
    (unless (= runtime.runtime-test-output-address 0) (return 16))
    ;; Reattach on the same thread while the array is still live.
    (unsafe
      (runtime.runtime-test-suite-begin-with-output! address 2))
    (unless runtime.runtime-test-suite-active (return 17))
    (unless (= runtime.runtime-test-output-capacity 2) (return 18))
    (unless (= (runtime.runtime-test-output-byte-count) 0) (return 19))
    (when (runtime.runtime-test-output-exceeded?) (return 20))
    (when (runtime.runtime-test-case-finish!) (return 21))
    (unless (= runtime.runtime-test-failed-count 0) (return 22))
    (runtime.runtime-test-write-output! "x")
    (runtime.runtime-test-seal-output!)
    (unless (= runtime.runtime-test-output-lock 0) (return 23))
    (unless (= (array-ref storage 0) (cast 'x' : u8)) (return 24))
    (unless (= (array-ref storage 1) (cast 10 : u8)) (return 25))
    42))