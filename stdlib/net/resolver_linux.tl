;# Linux x86-64 resolver over the native monotonic clock, entropy and sockets.
(import stdlib.byte_buf)
(import stdlib.crypto_random)
(import stdlib.net)
(import stdlib.net_linux)
(cfg (not windows) (import stdlib.net_linux_sys))
(import stdlib.net.resolver)
(import stdlib.net.resolver_config)
(cfg (not windows) (import stdlib.net.resolver_config_linux))
(import stdlib.net.resolver_query)

;: The snapshot/cache and native descriptor table share the creating arena.
(defstruct Resolver
  (core resolver.Resolver (:opaque))
  (transport net.NetAdapter (:opaque)))

;: A complete Linux resolver or the common construction error.
(defenum OpenResult
  (Opened Resolver)
  (OpenFailed resolver.ResolveError))

;: Obtain both bytes of the ID from the OS for each network exchange.
(define (fresh-id) : resolver_query.QueryId
  (let
    [bytes (byte_buf.with-capacity 2)]
    (set! bytes.len 2)
    (match (cfg
      windows
      (crypto_random.fill-random! (byte_buf.as-mut-bytes (&mut bytes)))
      (crypto_random.fill-random-with!
        (byte_buf.as-mut-bytes (&mut bytes))
        2
        net_linux_sys.resolver-random-step))
      [(OkFillRandom)
        (resolver_query.FreshId
          (cast
            (+
              (* 256 (cast (byte_buf.ref (& bytes) 0) : i64))
              (cast (byte_buf.ref (& bytes) 1) : i64))
            : u16))]
      [(ErrFillRandom _) (resolver_query.EntropyUnavailable)])))

;: Open from an already prepared snapshot, without reading system configuration.
(define (open [prepared : resolver_config.ResolverConfigResult]) : OpenResult
  (match (resolver.open prepared 0)
    [(Opened state) (Opened (Resolver state (net_linux.adapter)))]
    [(OpenFailed error) (OpenFailed error)]))

;: Read the system configuration once, then publish the complete resolver.
(cfg
  (not windows)
  (define (open-system) : OpenResult
    (open (resolver_config_linux.load-system))))

;: Replace a snapshot and its cache together, preserving both on failure.
(define (reload!
  [state : (&mut Resolver)]
  [prepared : resolver_config.ResolverConfigResult]) : resolver.ReloadResult
  (resolver.reload! (&mut state.core) prepared))

;: Prepare a replacement using the Linux system byte source.
(cfg
  (not windows)
  (define (reload-system! [state : (&mut Resolver)]) : resolver.ReloadResult
    (reload! state (resolver_config_linux.load-system))))

;: Borrow the descriptor table while preparing this call's providers.
(define (runtime [transport : (& net.NetAdapter)] [canceled : (-> bool)]) : resolver_query.Runtime
  (match transport
    [(NetAdapter context now dispatch)
      (resolver_query.Runtime
        context
        now
        canceled
        (resolver_query.ConnectedTransport
          (net.NetAdapter context now dispatch)
          fresh-id))]))

;: Resolve with an absolute monotonic millisecond deadline and per-call cancellation.
(define (resolve!
  [state : (&mut Resolver)]
  [input : (& str)]
  [request : resolver.Request]
  [canceled : (-> bool)]) : resolver.ResolveResult
  (resolver.resolve!
    (&mut state.core)
    input
    request
    (runtime (& state.transport) canceled)))