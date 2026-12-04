(import stdlib.net.resolver_config as config)

(define (main) : i64
  (let
    [forged
      (config.HostsSnapshot
        (__tl_make-array config.HostBinding 0)
        (__tl_make-array i64 0)
        16384)]
    (config.binding-count (& forged))))