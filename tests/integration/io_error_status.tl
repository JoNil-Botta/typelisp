(import stdlib.fs)
(import stdlib.io)

(define (main) : i64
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