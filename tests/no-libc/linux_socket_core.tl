;# Native core smoke with independent Linux descriptor ownership.
(import stdlib.net_linux_sys as sys)

(define (now [_ctx : i64]) : i64
  0)

;: Query descriptor-local FD_CLOEXEC and the shared O_NONBLOCK file status.
(define (flags-ok? [backend : sys.Host] [fd : i64]) : bool
  (let
    [get-fd : i64 1]
    [get-fl : i64 3]
    [descriptor
      (unsafe
        (sys.host backend (sys.Fcntl) fd get-fd 0 0 0 0))]
    [status
      (unsafe
        (sys.host backend (sys.Fcntl) fd get-fl 0 0 0 0))]
    (and
      (>= descriptor 0)
      (>= status 0)
      (= (bit-and descriptor 1) 1)
      (= (bit-and status 2048) 2048))))

(define (main) : i64
  (let
    [backend (sys.Host (sys.Kernel) now)]
    [fd
      (unsafe
        (sys.create-fd backend sys.af-unix sys.sock-stream))]
    (when (not (sys.valid-fd? fd)) (return 1))
    (let
      [original-flags? (flags-ok? backend fd)]
      [duplicate
        (unsafe
          (sys.dup-fd backend fd))]
      [closed
        (unsafe
          (sys.close-fd backend fd))]
      (when (or (not (sys.valid-fd? duplicate)) (= duplicate fd)) (return 2))
      (let
        [duplicate-flags? (flags-ok? backend duplicate)]
        [ready
          (unsafe
            (sys.poll-slice backend duplicate sys.pollout 1))]
        [released
          (unsafe
            (sys.close-fd backend duplicate))]
        (if (and
          original-flags?
          duplicate-flags?
          (= closed 0)
          (= released 0)
          (match ready
            [(Wake) true]
            [_ false]))
          42
          3)))))