;; Per-executable counters. Sample before formatting the diagnostic.
(import stdlib.io)
(import stdlib.profile)

(define start-ms : i64
  0)
(define work : i64
  0)
(define work-limit : i64
  0)

(define (start! [limit : i64]) : unit
  (set! start-ms (profile.now-ms))
  (set! work-limit limit))

(define (charge!) : unit
  (+= work 1)
  (when (> work work-limit) (io.panic "proof-ledger: tool work cap exceeded")))

(define (report [phase : String] [byte-limit : i64]) : unit
  (let
    [allocated (profile.alloc-total)]
    [peak (profile.alloc-peak)]
    [elapsed (- (profile.now-ms) start-ms)]
    (unless
      (and (> allocated 0) (> peak 0))
      (io.panic "proof-ledger: allocator counters unavailable"))
    (when
      (> allocated byte-limit)
      (io.eprint
        "proof-ledger: {} allocated {} bytes, cap {}\n"
        phase
        allocated
        byte-limit)
      (io.panic "proof-ledger: tool allocation cap exceeded"))
    (io.eprint
      "audit-cost\t{}\t{}\t{}\t{}\t{}\n"
      phase
      work
      allocated
      peak
      elapsed)))