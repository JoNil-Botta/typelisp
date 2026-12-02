(import stdlib.crypto_random)
(cfg (not windows) (import stdlib.byte_buf))

(define (main) : i64
  (cfg
    windows
    (let
      [_release : (-> i64 i32)
        (unsafe
          crypto_random.windows-free-library)]
      0)
    (let
      ; The Linux adapter obtains its syscall buffer through this unsafe leaf.
      [_data : (-> (&mut source bytes) (MutPtr u8))
        (unsafe
          byte_buf.bytes-mut-data)]
      0)))