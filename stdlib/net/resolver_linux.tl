;# Linux x86-64 resolver over the native monotonic clock, entropy and sockets.
(import stdlib.net)
(import stdlib.net.connect)
(import stdlib.net_linux)
(import stdlib.net.resolver)
(import stdlib.net.resolver_config)
(cfg (not windows) (import stdlib.net.resolver_config_linux))
(import stdlib.net.resolver_socket)
(import stdlib.net.resolver_query)

;: The snapshot/cache and native descriptor table share the creating arena.
(defstruct Resolver
  (core resolver.Resolver (:opaque))
  (transport net.NetAdapter (:opaque)))

;: A complete Linux resolver or the common construction error.
(defenum OpenResult
  (:must-use)
  (Opened Resolver)
  (OpenFailed resolver.ResolveError))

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

;: Resolve and connect on the same native clock and descriptor table.
(define (resolve-and-connect!
  [state : (&mut Resolver)]
  [input : (& str)]
  [port : u16]
  [request : connect.Request]
  [canceled : (-> bool)]) : connect.Result
  (let
    [cap (resolver_socket.capabilities (& state.transport) canceled)]
    (connect.resolve-and-connect! (&mut state.core) input port request cap)))

;: Resolve with an absolute monotonic millisecond deadline and per-call cancellation.
(define (resolve!
  [state : (&mut Resolver)]
  [input : (& str)]
  [request : resolver.Request]
  [canceled : (-> bool)]) : resolver.ResolveResult
  (resolver_socket.resolve!
    (&mut state.core)
    (& state.transport)
    input
    request
    canceled))

;: Sample a transaction ID using the OS entropy provider.
(define (fresh-id) : resolver_query.QueryId
  (resolver_socket.fresh-id))

;: Borrow the native capability for a single call.
(define (runtime [transport : (& net.NetAdapter)] [canceled : (-> bool)]) : resolver_query.Runtime
  (resolver_socket.runtime transport canceled))