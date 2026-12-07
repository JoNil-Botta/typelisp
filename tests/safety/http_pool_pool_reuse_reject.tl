(import stdlib.net.http_pool as pool)

(define (close-twice [p : pool.HttpPool]) : unit
  (pool.close-pool p)
  (pool.close-pool p))