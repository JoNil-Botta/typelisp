;# Runtime shared by the native socket-backed resolver factories.
(import stdlib.crypto_random)
(cfg (not windows) (import stdlib.net_linux_sys))
(import stdlib.net)
(import stdlib.net.resolver)
(import stdlib.net.resolver_query)

;: Obtain both bytes of the ID from the OS for each network exchange.
(define (fresh-id) : resolver_query.QueryId
  (let
    [octets : (Array u8 2) (array 0 0)]
    (match (cfg
      windows
      (crypto_random.fill-random! (__tl_bytes-mut-view octets 0 2))
      (crypto_random.fill-random-with!
        (__tl_bytes-mut-view octets 0 2)
        2
        net_linux_sys.resolver-random-step))
      [(OkFillRandom)
        (resolver_query.FreshId
          (cast
            (+
              (* 256 (cast (array-ref octets 0) : i64))
              (cast (array-ref octets 1) : i64))
            : u16))]
      [(ErrFillRandom _) (resolver_query.EntropyUnavailable)])))

;: Borrow the factory's descriptor table for DNS and destination TCP alike.
(define (capabilities [transport : (& net.NetAdapter)] [canceled : (-> bool)]) : resolver_query.Capabilities
  (match transport
    [(NetAdapter context now dispatch)
      (resolver_query.Capabilities
        (net.NetAdapter context now dispatch)
        fresh-id
        canceled)]))

;: Use the native transport clock and cancellation probe for DNS exchanges.
(define (runtime [transport : (& net.NetAdapter)] [canceled : (-> bool)]) : resolver_query.Runtime
  (resolver_query.connected-runtime (capabilities transport canceled)))

;: Resolve with an absolute monotonic millisecond deadline and per-call cancellation.
(define (resolve!
  [core : (&mut resolver.Resolver)]
  [transport : (& net.NetAdapter)]
  [input : (& str)]
  [request : resolver.Request]
  [canceled : (-> bool)]) : resolver.ResolveResult
  (resolver.resolve! core input request (runtime transport canceled)))