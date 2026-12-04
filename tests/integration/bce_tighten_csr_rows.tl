;; bce_tighten_csr_rows.tl - clone-free trip-range tightening over a CSR row
;; loop's `row_ptr[i]` / `row_ptr[i + 1]` pair.
;;
;; `csr-row-sums` reads `row_ptr[i]` and `row_ptr[i + 1]` at the top of each
;; row, runs an inner loop over the row's entries and calls nothing. The
;; tightening admits that call-free nest and removes both row checks from the
;; trip: the trip range becomes `min(rows, len, len - 1)`, the preheader checks
;; the first row's two indices, and the way out re-runs both checks in order on
;; the row the original's next iteration would have read. `rounds` repeats the
;; walk so the row loop is entered from inside another loop, as a solver's
;; inner product would be.
;;
;;   arg 1  rows
;;   arg 2  mode
;;     0  in range. Exit 42, the checksum on stdout.
;;     1  `row_ptr` one entry short: every row's first index is in range and
;;        the last row's second index is not, so the walk aborts on
;;        `row_ptr[i + 1]` with index=rows length=rows, after writing every
;;        earlier row.
;;     2  `out` one entry short: the row checks pass and the store check left
;;        in the latch fires on the last row, index=rows-1 length=rows-1.
;;     3  `row_ptr` empty: the first row's own `row_ptr[0]` aborts, the check
;;        the preheader keeps, index=0 length=0.
;;
;; The manifest pins every stderr line, so the abort site, index and length
;; must match the unoptimized program's at every optimization level.
(import stdlib.io)
(import stdlib.string)

(define (csr-row-sums
  [row-ptr : (& row-ptr (__tl_dyn-array i64))]
  [vals : (& vals (__tl_dyn-array i64))]
  [out : (&mut out (__tl_dyn-array i64))]
  [rows : i64]) : i64
  (let
    [i : i64 0]
    [total : i64 0]
    (while (< i rows)
      (let
        [start : i64 (array-ref row-ptr i)]
        [end : i64 (array-ref row-ptr (+ i 1))]
        [sum : i64 0]
        [k : i64 start]
        (while (< k end)
          (set! sum (+ (* sum 3) (array-ref vals k)))
          (set! k (+ k 1)))
        (set! (array-ref out i) sum)
        (set! total (bit-xor (* total 31) sum)))
      (set! i (+ i 1)))
    total))

(define (main) : i64
  (let
    [rows : i64 (string.>int (io.arg 1))]
    [mode : i64 (string.>int (io.arg 2))]
    [ptr-len : i64 (cond [(= mode 1) rows] [(= mode 3) 0] [else (+ rows 1)])]
    [out-len : i64
      (if (= mode 2)
        (- rows 1)
        rows)]
    [row-ptr : (__tl_dyn-array i64) (__tl_make-array i64 ptr-len)]
    [vals : (__tl_dyn-array i64) (__tl_make-array i64 (* rows 4))]
    [out : (__tl_dyn-array i64) (__tl_make-array i64 out-len)]
    [nnz : i64 0]
    [i : i64 0]
    [round : i64 0]
    [acc : i64 0]
    (while (< i ptr-len)
      (set! (array-ref row-ptr i) nnz)
      (set! nnz (+ nnz (+ 1 (% (* i 7) 4))))
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i (* rows 4))
      (set! (array-ref vals i) (- (% (* i 13) 17) 8))
      (set! i (+ i 1)))
    (while (< round 3)
      (set! acc (+ acc (csr-row-sums (& row-ptr) (& vals) (&mut out) rows)))
      (set! round (+ round 1)))
    (io.print-format "{}\n" acc)
    42))