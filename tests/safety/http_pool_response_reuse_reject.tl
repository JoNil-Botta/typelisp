(import stdlib.net.http_pool as pool)

(define (abandon-twice
  [p : (&mut pool.HttpPool)]
  [response : pool.HttpPooledResponse]) : unit
  (pool.pool-response-abandon! p response)
  (pool.pool-response-abandon! p response))