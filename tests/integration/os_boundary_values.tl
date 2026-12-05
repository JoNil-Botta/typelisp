(import stdlib.byte_buf)
(import stdlib.crypto_random)
(import stdlib.env)
(import stdlib.time)
(import stdlib.fs)
(import stdlib.msvc)

(define (main) : i64
  (let
    [out : byte_buf.ByteBuf (byte_buf.from-string "outer")]
    (crypto_random.wipe!
      (byte_buf.bytes-mut-slice-view (byte_buf.as-mut-bytes (&mut out)) 1 3))
    (unless
      (and
        (= (byte_buf.ref (& out) 1) (cast 0 : u8))
        (= (byte_buf.ref (& out) 2) (cast 0 : u8))
        (= (byte_buf.ref (& out) 3) (cast 0 : u8)))
      (return 1))
    (unless
      (and
        (= (byte_buf.ref (& out) 0) (cast 111 : u8))
        (= (byte_buf.ref (& out) 4) (cast 114 : u8)))
      (return 2))
    (unless (env.valid-name? "C131_NAME") (return 3))
    (when (env.valid-name? "C131=NAME") (return 4))
    (unless (env.valid-value? "") (return 5))
    (let
      [with-nul : String (byte_buf.to-string out)]
      (when (env.valid-value? (& with-nul)) (return 6)))
    (unless (= (time.timespec-ms 0 0 1 7 125000000) 7125) (return 7))
    (unless (= (time.timespec-ms 0 0 1 7 1000000000) -1) (return 8))
    (unless
      (= (time.timespec-ms 0 0 1 9223372036854775 808000000) -2)
      (return 9))
    (unless (= (time.timespec-ms 1 1 1 7 4) 1750) (return 10))
    (unless (= (time.timespec-ms 1 0 1 7 4) -3) (return 11))
    (unless (= (time.timespec-ms 2 0 0 3577643008 27111902) 0) (return 12))
    (unless (= (time.timespec-ms 2 0 0 0 0) -1) (return 13))
    (unless (fs.path-safe-relative? "sdk/./include") (return 14))
    (when (fs.path-safe-relative? "C:relative") (return 15))
    (when (fs.path-safe-relative? ".") (return 16))
    (unless (msvc.supported-target? "x86_64-pc-windows-msvc") (return 17))
    (when (msvc.supported-target? "x86_64-unknown-linux-gnu") (return 18))
    (unless (msvc.version-greater-owned? "14.10" "14.9") (return 19))
    (when (msvc.version-greater-owned? "14.9" "14.10") (return 20))
    42))