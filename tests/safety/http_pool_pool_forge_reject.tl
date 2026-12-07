(import stdlib.arena)
(import stdlib.net.http_pool as pool)

(define (forge-pool) : pool.HttpPool
  (pool.HttpPool
    1
    (arena.current)
    (pool.default-pool-config)
    (__tl_make-array pool.PoolOriginEntry 0)
    (pool.PoolSlotTable
      (__tl_make-array)
      (__tl_make-array bool 0)
      (__tl_make-array pool.PoolSlotMeta 0))
    1
    1
    (pool.HttpPoolStats 0 0 0 0 0 0 0)))