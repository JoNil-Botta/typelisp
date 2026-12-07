(import stdlib.net.http_pool as pool)

(define (discard-twice [p : (&mut pool.HttpPool)] [lease : pool.HttpPoolLease]) : unit
  (pool.pool-discard! p lease)
  (pool.pool-discard! p lease))