(import stdlib.net_linux as linux)
(import stdlib.net_linux_sys as sys)

(define (main) : i64
  (linux.adapter-with-host (sys.Host (sys.Kernel) linux.now-ms))
  42)