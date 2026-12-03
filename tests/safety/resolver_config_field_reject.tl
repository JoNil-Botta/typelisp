(import stdlib.net.resolver_config as config)

(define (forge [snapshot : config.ResolverConfig]) : i64
  (set! snapshot.server-len 9)
  (config.server-count (& snapshot)))

(define (main) : i64
  0)