(import stdlib.net.resolver_config as config)
(import stdlib.byte_buf)

(define (main) : i64
  (match (config.parse-hosts (byte_buf.str-as-bytes "127.0.0.1 localhost"))
    [(HostsSnapshotOk hosts)
      (set! (array-ref hosts.order 0) 16384)
      0]
    [(HostsSnapshotErr _) 1]))