(cfg windows (import stdlib.net.resolver_config_windows as windows))
(cfg windows (import stdlib.net.resolver_config as config))
(cfg windows (import stdlib.net.dns_name as names))

(cfg
  windows
  (define (job) : bool
    (match (windows.load-system)
      [(ResolverConfigErr error)
        (and
          (match error.source
            [(ConfigAdapters) true]
            [(ConfigWindowsHosts) true]
            [_ false])
          (>= error.offset 0)
          (<= error.offset 1048576)
          (>= error.host-code 0)
          (<= error.host-code 0xffffffff))]
      [(ResolverConfigOk snapshot)
        (let
          [n : i64 (config.server-count (& snapshot))]
          [i : i64 0]
          [wire : i64 0]
          (when
            (or (< n 1) (> n 8) (> (config.suffix-count (& snapshot)) 6))
            (return false))
          (while (< i n)
            (let
              [server (config.server-ref (& snapshot) i)]
              (when (!= server.port 53) (return false))
              (match server.address
                [(V4 _) (when (!= server.scope-id 0) (return false))]
                [_ unit]))
            (set! i (+ i 1)))
          (set! i 0)
          (while (< i (config.suffix-count (& snapshot)))
            (set!
              wire
              (+ wire (names.wire-length (config.suffix-ref (& snapshot) i))))
            (set! i (+ i 1)))
          (and (<= wire 256) (= (config.attempt-timeout-ms (& snapshot)) 1000)))])))

(define (main) : i64
  (cfg
    windows
    (if (and (job) (job))
      42
      1)
    42))