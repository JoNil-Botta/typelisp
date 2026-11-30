(import stdlib.fs)
(import stdlib.io)

(define (main) : i64
  (cfg
    windows
    (unless
      (and
        (=
          (io.io-windows-published-error-index (cast 2147483647 : u32))
          2147483648)
        (=
          (io.io-windows-published-error-index (cast 2147483648 : u32))
          2147483649)
        (=
          (io.io-windows-published-error-index (cast 4294967294 : u32))
          4294967295))
      (return 5)))
  (unless (= (io.last-error-code) 0) (return 1))
  (io.set-error-code 13)
  (unless
    (and (= (fs.status-from-result 0) 0) (= (io.last-error-code) 13))
    (return 2))
  (cfg
    linux
    (unless
      (and
        (= (io.linux-syscall-status -4096) -4096)
        (= (io.last-error-code) 13)
        (= (io.linux-syscall-status -4095) -1)
        (= (io.last-error-code) 4095))
      (return 3)))
  ;; An empty path reaches the host open call through this low-level API.
  (let
    [path : String ""]
    [status : i64 (io.read-file-status (& path))]
    (if (and (= status 2) (= (fs.status-from-result -1) status))
      42
      4)))