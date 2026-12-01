(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)

(extern (sum-samples [samples : (Ptr i64)] [count : i64]) : i64 (:symbol "tl_cabi_slice_ptr_len_sum"))

(define (remove-baseline!
  [samples : (& (Slice i64))]
  [output : (&mut (Slice i64))]
  [baseline : i64]) : unit
  (foreach
    ([i : i64 0 (length samples)])
    (let
      [sample : i64 (array-ref samples i)]
      (when (> sample baseline) (set! (array-ref output i) (- sample baseline))))))

(define (main) : i64
  (let
    [samples : (Array i64 64) (make-array i64 64)]
    [count : i64 (- (io.arg-count) 1)]
    (when
      (> count (length samples))
      (io.eprintln "samplegate: at most {} samples per batch" (length samples))
      (return 2))
    (for [i (iterator.range 0 count)]
      (let
        [arg : String (io.arg (+ i 1))]
        [sample : i64
          (if (<= (string.string-length (& arg)) 6)
            (string.>int (& arg))
            32768)]
        [canonical : String (string.int->string sample)]
        (unless
          (and
            (>= sample -32768)
            (<= sample 32767)
            (string.eq (& arg) (& canonical)))
          (io.eprintln
            "samplegate: invalid signed 16-bit sample at argument {}"
            (+ i 1))
          (return 2))
        (set! (array-ref samples i) sample)))
    (let
      ;; The provider reads exactly count elements and retains no pointer.
      [sum : i64
        (unsafe
          (sum-samples (ptr-cast (__tl_array-data samples) : (Ptr i64)) count))]
      [baseline : i64
        (if (= count 0)
          0
          (/ sum count))]
      [output : (Array i64 64) (make-array i64 64)]
      (remove-baseline!
        (slice-view samples 0 count)
        (slice-mut-view output 0 count)
        baseline)
      (io.println "baseline {}" baseline)
      (for [i (iterator.range 0 count)]
        (io.println "{}" (array-ref output i)))
      0)))