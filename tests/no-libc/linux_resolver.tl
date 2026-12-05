;# The default invocation uses only injected bytes. Keep the system factory
;# callable in the final linked image and the query name a runtime input.
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.net)
(import stdlib.net.resolver)
(import stdlib.net.resolver_config as config)
(import stdlib.net.resolver_linux as native)
(import stdlib.net_linux as linux)
(import stdlib.string)

(define (main) : i64
  (let
    [name
      (if (> (io.arg-count) 1)
        (io.arg 1)
        "proof.test")]
    [mode
      (if (> (io.arg-count) 2)
        (io.arg 2)
        "")]
    [opened
      (if (string.eq (& mode) "--system")
        (native.open-system)
        (native.open
          (config.parse-linux
            (byte_buf.str-as-bytes "192.0.2.7 proof.test\n")
            (byte_buf.str-as-bytes ""))))]
    (match opened
      [(OpenFailed _) 1]
      [(Opened state)
        (let
          [now (linux.now-ms 0)]
          (when (< now 0) (return 2))
          (match (native.resolve!
            (&mut state)
            (& name)
            (resolver.Request (OnlyV4) (+ now 1000) 3)
            net.never-canceled)
            [(Resolved addresses)
              (if (= addresses.len 1)
                42
                3)]
            [_ 4]))])))