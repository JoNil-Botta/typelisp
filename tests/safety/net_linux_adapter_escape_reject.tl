(import stdlib.net)
(import stdlib.net_linux)

(define (make) : net.NetAdapter
  (with-arena scratch (net_linux.adapter)))

(define (main) : i64
  (let
    [api (make)]
    (api.now-ms 0)))