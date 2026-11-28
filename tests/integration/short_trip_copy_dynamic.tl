;; The source length comes from argv, so both paths of the four-word unroll
;; guard are reachable. Check each copied byte against the independent input.
(import short_trip_copy as copy)
(import stdlib.io)
(import stdlib.string)

(define (same-bytes?
  [input : (& s str)]
  [output : (__tl_dyn-array u8)]
  [i : i64]) : bool
  (if (= i (string.string-length input))
    true
    (and
      (= (array-ref output i) (cast (string.string-ref input i) : u8))
      (same-bytes? input output (+ i 1)))))

(define (main) : i64
  (let
    [input : String (io.arg 1)]
    [n : i64 (string.string-length (& input))]
    [source : (& input str) (string.substring-view (& input) 0 n)]
    [output : (__tl_dyn-array u8) (__tl_make-array u8 n)]
    [written : i64
      (copy.copy-part!
        (unsafe
          (ptr-cast (__tl_array-data output) : (MutPtr u8)))
        0
        source)]
    (when (!= written n) (return 1))
    (unless (same-bytes? (& input) output 0) (return 2))
    (io.print-format "{}\n" written)
    42))