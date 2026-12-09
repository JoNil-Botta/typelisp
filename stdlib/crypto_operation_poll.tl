;# Per-call polling for bounded synchronous cryptographic operations.
(import stdlib.atomic)
(import stdlib.time)

;: Public reason to stop, independent of cryptographic inputs.
(defenum StopReason
  (Canceled)
  (Deadline)
  (ClockUnavailable))

;: Whether to continue work at this checkpoint.
(defenum Status
  (:must-use)
  (Continue)
  (Stop StopReason))

;: An existing context-free callback or a poll with explicitly borrowed state.
(defenum Poll
  (:lifetimes r)
  (Callback (-> bool))
  (Borrowed
    (& r atomic.AtomicI64Buffer)
    i64
    (-> (& atomic.AtomicI64Buffer) i64 Status)))

;: Check a sticky cancellation flag first, then an absolute monotonic deadline.
(define (check-deadline [flag : (& atomic.AtomicI64Buffer)] [deadline-ms : i64]) : Status
  (when (not (= (atomic.atomic-i64-load flag 0) 0)) (return (Stop Canceled)))
  (match (time.monotonic-ms)
    [(OkTimeMs now)
      (if (>= now deadline-ms)
        (Stop Deadline)
        Continue)]
    [_ (Stop ClockUnavailable)]))

;: A deadline poll borrowing a cancellation buffer with at least one slot.
(define (until [flag : (& r atomic.AtomicI64Buffer)] [deadline-ms : i64]) : (Poll
    r)
  (Borrowed flag deadline-ms check-deadline))

;: Poll without spending the caller's work allowance.
(define (check [control : (& (Poll r))]) : Status
  (match control
    [(Callback cancelled?)
      (if (cancelled?)
        (Stop Canceled)
        Continue)]
    [(Borrowed flag deadline-ms poll) (poll flag deadline-ms)]))