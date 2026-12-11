;# Resolve one host and connect sequentially in the resolver's family order.
;#
;# Pass the absolute deadline in monotonic milliseconds from the transport clock.
;# Strict IP literals bypass DNS. Names use the caller's resolver and its cache.
;# A successful result owns one stream and reports the concrete peer endpoint.
;# On failure the attempt count and first failure per family cover only destination
;# connections. Time spent in DNS, including retries, counts toward the deadline.
;#
;# This example gives the native resolver an explicit hosts snapshot and listens
;# on a host-assigned loopback port. The target selects the adapter and resolver.
;#
;# ```typelisp run
;# ;; doctest-exit: 0
;# (import stdlib.byte_buf)
;# (import stdlib.net)
;# (import stdlib.net.connect)
;# (import stdlib.net.ip)
;# (import stdlib.net.resolver)
;# (import stdlib.net.resolver_config as config)
;# (import stdlib.net.resolver_policy as policy)
;# (cfg linux (import stdlib.net.resolver_linux as native))
;# (cfg windows (import stdlib.net.resolver_windows as native))
;# (cfg linux (import stdlib.net_linux as sockets))
;# (cfg windows (import stdlib.net_windows as sockets))
;#
;# (define (dial-loopback [port : u16]) : i64
;#   (let
;#     [servers : (Array config.Nameserver 0) (make-array config.Nameserver 0)]
;#     [suffixes : (Array String 0) (make-array String 0)]
;#     [hosts (byte_buf.str-as-bytes "127.0.0.1 demo.test\n::1 demo.test\n")]
;#     [now (sockets.now-ms 0)]
;#     (when (< now 0) (return 1))
;#     (let [deadline (+ now 10000)]
;#       (match (native.open (config.from-explicit (& servers) (& suffixes) hosts 1000))
;#         [(Opened state)
;#           (match (native.resolve! (&mut state) "demo.test"
;#                    (resolver.Request (V6ThenV4) deadline 0) net.never-canceled)
;#             [(Resolved answers)
;#               (unless (and (= answers.len 2)
;#                            (ip.ip-eq? (policy.address-ref (& answers) 0)
;#                                       (& (ip.V6 (ip.ipv6 0 0 0 0 0 0 0 1)))))
;#                 (return 2))]
;#             [(ResolveFailed _) (return 2)])
;#           (match (native.resolve-and-connect! (&mut state) "demo.test" port
;#                    (connect.Request (OnlyV4) deadline 1024 1) net.never-canceled)
;#             [(Connected stream peer)
;#               (with ([client stream net.cleanup-tcp-stream])
;#                 (if (and (= (net.address-family peer) 4)
;#                          (= (net.socket-addr-port peer) (cast port : i64)))
;#                   0 3))]
;#             [(Stopped _ _) 3])]
;#         [(OpenFailed _) 4]))))
;#
;# (define (main) : i64
;#   (match (net.socket-addr-v4 (ip.ipv4 127 0 0 1) 0)
;#     [(Address loopback)
;#       (match (net.tcp-listener-bind (sockets.adapter) loopback (net.default-limits))
;#         [(ListenerOk bound)
;#           (with ([listener bound net.cleanup-tcp-listener])
;#             (match (net.tcp-listener-local-address! (&mut listener))
;#               [(Address local) (dial-loopback (cast (net.socket-addr-port local) : u16))]
;#               [(AddressError _) 5]))]
;#         [(ListenerError _) 6])]
;#     [(AddressError _) 7]))
;# ```
(import stdlib.arena)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.net.ip)
(import stdlib.net.resolver)
(import stdlib.net.resolver_policy as policy)
(import stdlib.net.resolver_query as query)

;: Family order, absolute monotonic deadline in milliseconds, work allowance and maximum addresses to try.
(defstruct Request
  (family policy.FamilyPolicy)
  (deadline i64)
  (work i64)
  (address-cap i64))

;: The socket error for a failed destination attempt, if one was recorded.
(defenum Category
  (None)
  (Failed net.NetErrorKind))

;: Count charged destination attempts and retain the last error and first error for each IP family.
(defstruct Attempts
  (count i64)
  (last Category)
  (first-v4 Category)
  (first-v6 Category))

;: The reason resolution or destination connection stopped.
(defenum Failure
  (InvalidRequest)
  (Dns resolver.ResolveError)
  (ConnectFailed)
  (TimedOut)
  (Canceled)
  (ClockUnavailable)
  (WorkExhausted)
  (AddressCap))

;: Connected owns the stream and names the reached endpoint. Stopped carries the failure and attempt history.
(defenum Result
  (:must-use)
  (:cleanup cleanup-connect-result)
  (Connected net.TcpStream (:owned) net.SocketAddr)
  (Stopped Failure Attempts))

;: Translate a stop from the shared deadline or cancellation check.
(define (clock-failure [error : query.QueryError]) : Failure
  (match error.kind
    [(Canceled) (Canceled)]
    [(DeadlineExpired) (TimedOut)]
    [_ (ClockUnavailable)]))

;: Combine a resolved IP address with the requested TCP port.
(define (endpoint [address : (& ip.IpAddr)] [port : u16]) : net.SocketAddr
  (match address
    [(V4 value) (V4 (net.SocketAddrV4 value (cast port : i64)))]
    [(V6 value) (V6 (net.SocketAddrV6 value (cast port : i64) 0))]))

;: An unspecified destination can be normalized by the host during connect.
(define (unspecified? [address : net.SocketAddr]) : bool
  (match address
    [(V4 value) (ip.ipv4-eq? (& value.address) (& (ip.ipv4 0 0 0 0)))]
    [(V6 value) (ip.ipv6-eq? (& value.address) (& (ip.ipv6 0 0 0 0 0 0 0 0)))]))

;: Roll back a connected socket that cannot be published, retaining earlier socket errors.
(define (stop-connected
  [stream : net.TcpStream]
  [reason : query.QueryError]
  [log : Attempts]) : Result
  (net.cleanup-tcp-stream stream)
  (+= log.count 1)
  (Stopped (clock-failure reason) log))

;: Record one destination failure, retaining the earliest error for its address family.
(define (record!
  [log : (&mut Attempts)]
  [family : i64]
  [kind : net.NetErrorKind]) : unit
  (+= log.count 1)
  (set! log.last (Failed kind))
  (if (= family 4)
    (match log.first-v4
      [(None) (set! log.first-v4 (Failed kind))]
      [_ unit])
    (match log.first-v6
      [(None) (set! log.first-v6 (Failed kind))]
      [_ unit])))

;: Try the permitted prefix in order using the deadline and work left after DNS.
(define (connect-addresses!
  [addresses : (& addresses policy.Addresses)]
  [port : u16]
  [address-cap : i64]
  [cap : query.Capabilities]
  [budget : (&mut query.QueryBudget)]) : Result
  (let
    [count : i64
      (if (< address-cap addresses.len)
        address-cap
        addresses.len)]
    [left : i64 budget.exchanges-left]
    [log : Attempts (Attempts 0 (None) (None) (None))]
    (for [index (iterator.range 0 count)]
      (match (query.clock-check budget budget.deadline)
        [(Stopped error) (return (Stopped (clock-failure error) log))]
        [_ unit])
      (when (= left 0) (return (Stopped (WorkExhausted) log)))
      (let
        [remote : net.SocketAddr
          (endpoint (policy.address-ref addresses index) port)]
        [limits : net.NetLimits
          (net.NetLimits (Deadline budget.deadline) cap.canceled left)]
        [error : net.NetError
          (match (net.tcp-stream-connect-counted
            cap.transport
            remote
            limits
            (&mut left))
            [(StreamError error) error]
            [(StreamOk stream)
              (let
                [wildcard? : bool (unspecified? remote)]
                (match (query.clock-check budget budget.deadline)
                  [(Stopped reason) (return (stop-connected stream reason log))]
                  [_ unit])
                (unless wildcard? (return (Connected stream remote)))
                (match (net.tcp-stream-peer-address-counted!
                  (&mut stream)
                  (net.NetLimits limits.deadline limits.canceled left)
                  (&mut left))
                  [(Address peer)
                    (if (unspecified? peer)
                      (begin
                        (net.cleanup-tcp-stream stream)
                        (net.error (AdapterCorrupt)))
                      (begin
                        (match (query.clock-check budget budget.deadline)
                          [(Stopped reason)
                            (return (stop-connected stream reason log))]
                          [_ unit])
                        (return (Connected stream peer))))]
                  [(AddressError error)
                    (net.cleanup-tcp-stream stream)
                    error]))])]
        (when
          (< left limits.work)
          (record! (&mut log) (net.address-family remote) error.kind))
        (when
          (net.clock-error? error)
          (return (Stopped (ClockUnavailable) log)))
        (match error.kind
          [(Canceled) (return (Stopped (Canceled) log))]
          [(TimedOut)
            (when (= left limits.work) (return (Stopped (TimedOut) log)))]
          [_ unit])
        (match (query.clock-check budget budget.deadline)
          [(Stopped reason) (return (Stopped (clock-failure reason) log))]
          [_ unit])
        (match error.kind
          [(WorkExhausted) (return (Stopped (WorkExhausted) log))]
          [_ unit])))
    (Stopped
      (if (< count addresses.len)
        (AddressCap)
        (ConnectFailed))
      log)))

;: One work unit buys a fresh DNS exchange or one adapter call during destination
;: socket construction or wildcard peer lookup. Local/cache lookups and rollback spend no units. A cap
;: limits the prefix tried; a success inside that prefix wins immediately.
(define (resolve-and-connect!
  [state : (&mut resolver.Resolver)]
  [host : (& str)]
  [port : u16]
  [request : Request]
  [cap : query.Capabilities]) : Result
  (let
    [log : Attempts (Attempts 0 (None) (None) (None))]
    [budget : query.QueryBudget
      (query.new-budget
        (query.connected-runtime cap)
        request.deadline
        request.work)]
    (when
      (or (< request.deadline 0) (< request.work 0) (< request.address-cap 0))
      (return (Stopped (InvalidRequest) log)))
    (let
      [plan
        : resolver.PreparedPlan
        ;; Keep parser storage alive across the clock check in the caller arena.
        (with
          ([scratch (arena.make) arena.destroy-safe!])
          (let
            [parsed : policy.Host (in-arena scratch (policy.parse-host host))]
            (match (& parsed)
              [(BadName error)
                (return (Stopped (Dns (resolver.InvalidName error)) log))]
              [_ unit])
            (match (query.clock-check (&mut budget) budget.deadline)
              [(Stopped error) (return (Stopped (clock-failure error) log))]
              [_ unit])
            (when (= request.address-cap 0) (return (Stopped (AddressCap) log)))
            (with-escape
              scratch
              (resolver.prepare-host-plan state (& parsed) request.family))))]
      [addresses : policy.Addresses
        (match (resolver.finish-plan! state plan (&mut budget))
          [(Resolved answers) answers]
          [(ResolveFailed error)
            (return
              (Stopped
                (match (& error)
                  [(Canceled) (Canceled)]
                  [(ClockUnavailable) (ClockUnavailable)]
                  [(Timeout)
                    (if (>= budget.last-now budget.deadline)
                      (TimedOut)
                      (Dns error))]
                  [(LimitExceeded)
                    (if budget.exchange-denied?
                      (WorkExhausted)
                      (Dns error))]
                  [_ (Dns error)])
                log))])]
      (connect-addresses!
        (& addresses)
        port
        request.address-cap
        cap
        (&mut budget)))))