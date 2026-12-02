(import stdlib.net.resolver_config as config)

(define (forge [hosts : config.HostsSnapshot]) : config.ResolverConfig
  (let
    [builder (config.empty-config hosts)]
    (set! builder.suffix-len 7)
    (config.finish-config builder)))

(define (main) : i64
  0)