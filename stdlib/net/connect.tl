;# Resolve one host and connect sequentially in the resolver's family order.
;#
;# Pass the absolute deadline in monotonic milliseconds from the transport clock.
;# Strict IP literals bypass DNS. Names use the caller's resolver and its cache.
;# A successful result owns one stream and reports the concrete peer endpoint.
;# On failure the attempt count and first failure per family cover only destination
;# connections. Time spent in DNS, including retries, counts toward the deadline.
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