(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)

(extern (sum-samples [samples : (Ptr i64)] [count : i64]) : i64 (:symbol "tl_cabi_slice_ptr_len_sum"))

(define (remove-baseline!
  [samples : (& (Slice i32))]
  [output : (&mut (Slice i32))]
  [baseline : i32]) : unit
  (foreach
    ([i : i64 0 (length samples)])
    (let
      [sample : i32 (array-ref samples i)]
      (when (> sample baseline) (set! (array-ref output i) (- sample baseline))))))

;; Prefilled into every output slot past the batch. Deviations of 16-bit
;; samples stay within +/-65535, so no kernel lane can ever write this value.
(define (unused-slot) : i32
  (cast 2147483647 : i32))

;; Plain loop that the SPMD kernel's output must match lane for lane.
(define (scalar-deviation [sample : i32] [baseline : i32]) : i32
  (if (> sample baseline)
    (- sample baseline)
    (cast 0 : i32)))

(define (main) : i64
  (let
    [samples : (Array i64 64) (make-array i64 64)]
    [lanes : (Array i32 64) (make-array i32 64)]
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
        (set! (array-ref samples i) sample)
        (set! (array-ref lanes i) (cast sample : i32))))
    (let
      ;; The provider reads exactly count elements and retains no pointer.
      [sum : i64
        (unsafe
          (sum-samples (ptr-cast (__tl_array-data samples) : (Ptr i64)) count))]
      [baseline : i64
        (if (= count 0)
          0
          (/ sum count))]
      [lane-baseline : i32 (cast baseline : i32)]
      [output : (Array i32 64) (make-array i32 64)]
      (for [i (iterator.range count (length output))]
        (set! (array-ref output i) (unused-slot)))
      (remove-baseline!
        (slice-view lanes 0 count)
        (slice-mut-view output 0 count)
        lane-baseline)
      ;; Slots past count must keep the prefill: a masked-off tail lane that
      ;; still stores would overwrite them.
      (for [i (iterator.range 0 (length output))]
        (let
          [expected : i32
            (if (< i count)
              (scalar-deviation (array-ref lanes i) lane-baseline)
              (unused-slot))]
          (unless
            (= (array-ref output i) expected)
            (io.eprintln
              "samplegate: SPMD output {} differs from scalar {} at slot {}"
              (array-ref output i)
              expected
              (+ i 1))
            (return 3))))
      (io.println "baseline {}" baseline)
      (for [i (iterator.range 0 count)]
        (io.println "{}" (array-ref output i)))
      0)))