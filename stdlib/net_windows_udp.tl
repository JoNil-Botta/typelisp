;# Windows UDP adapter entry point.
(import stdlib.net_windows as windows)
(import stdlib.net)

;: Construct the native Windows socket adapter.
(define (adapter) : net.NetAdapter
  (windows.adapter))

;: Read the adapter's monotonic millisecond clock.
(define (now-ms [context : i64]) : i64
  (windows.now-ms context))