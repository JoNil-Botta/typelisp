;# Windows x86-64 resolver using the monotonic clock and Winsock capability.
;# Pass a prepared resolver_config.from-explicit result to open, or call
;# open-system to read the system hosts file and adapter snapshot. resolve!
;# accepts a resolver.Request with an absolute net_windows.now-ms deadline
;# and checks the caller's cancellation function through UDP and TCP waits.
;# reload-system! replaces the snapshot and cache after successful discovery.
(import stdlib.net)
(import stdlib.net.connect)
(import stdlib.net_windows)
(import stdlib.net.resolver)
(import stdlib.net.resolver_config)
(cfg windows (import stdlib.net.resolver_config_windows))
(import stdlib.net.resolver_socket)

;: The snapshot/cache and socket capability share the creating arena.
(defstruct Resolver
  (core resolver.Resolver (:opaque))
  (transport net.NetAdapter (:opaque)))

;: A complete Windows resolver or the common construction error.
(defenum OpenResult
  (:must-use)
  (Opened Resolver)
  (OpenFailed resolver.ResolveError))

;: Open from an already prepared snapshot, without reading system configuration.
(define (open [prepared : resolver_config.ResolverConfigResult]) : OpenResult
  (match (resolver.open prepared 0)
    [(Opened state) (Opened (Resolver state (net_windows.adapter)))]
    [(OpenFailed error) (OpenFailed error)]))

;: Read the system configuration once, then publish the complete resolver.
(cfg
  windows
  (define (open-system) : OpenResult
    (open (resolver_config_windows.load-system))))

;: Replace a snapshot and its cache together, preserving both on failure.
(define (reload!
  [state : (&mut Resolver)]
  [prepared : resolver_config.ResolverConfigResult]) : resolver.ReloadResult
  (resolver.reload! (&mut state.core) prepared))

;: Prepare a replacement using the Windows hosts and adapter providers.
(cfg
  windows
  (define (reload-system! [state : (&mut Resolver)]) : resolver.ReloadResult
    (reload! state (resolver_config_windows.load-system))))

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