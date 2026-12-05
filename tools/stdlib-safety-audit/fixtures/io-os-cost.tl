(import stdlib.byte_buf)
(import stdlib.crypto_random)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.profile)
(import stdlib.string)

;; Run each phase separately so syscall counts and allocator peaks are attributable.
(define (main) : i64
  (let
    [mode : String (io.arg 1)]
    [read? (string.eq (& mode) "read")]
    [path? (string.eq (& mode) "path")]
    [fill? (string.eq (& mode) "fill")]
    [file : String (io.arg 2)]
    [rounds : i64 256]
    [out (byte_buf.from-array (__tl_make-array u8 513))]
    [i : i64 0]
    (unless (or read? path? fill?) (return 1))
    (profile.alloc-reset-peak)
    (let
      [live (profile.alloc-live)]
      [start (profile.alloc-total)]
      [tick (profile.now-ticks)]
      (while (< i rounds)
        (cond
          [read?
            (match (io.try-read-file (& file))
              [(OkIoBytes data)
                (unless
                  (string.eq (byte_buf.to-string data) "abcde")
                  (return 2))]
              [(ErrIoBytes _) (return 3)])]
          [path?
            (unless
              (string.eq (fs.path-join "sdk/" "bin") "sdk/bin")
              (return 4))]
          [else
            (match (crypto_random.fill-random!
              (byte_buf.as-mut-bytes (&mut out)))
              [(OkFillRandom) unit]
              [(ErrFillRandom _) (return 5)])])
        (+= i 1))
      (let
        [elapsed (- (profile.now-ticks) tick)]
        [allocated (- (profile.alloc-total) start)]
        [peak (- (profile.alloc-peak) live)]
        (io.print
          "{} {} {} {} {} {}\n"
          mode
          rounds
          elapsed
          (profile.ticks-per-second)
          allocated
          peak)))
    0))