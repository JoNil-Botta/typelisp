;# Bounded IN/A and IN/AAAA resolution over an injected connected socket adapter.
;#
;# ```typelisp
;# (import stdlib.net)
;# (import stdlib.net.dns_name as names)
;# (import stdlib.net.resolver_config as config)
;# (import stdlib.net.resolver_query as query)
;#
;# (define (lookup-a
;#   [name : (& names.DnsName)]
;#   [snapshot : (& config.ResolverConfig)]
;#   [deadline : i64]
;#   [adapter : net.NetAdapter]
;#   [entropy : (-> query.QueryId)]
;#   [canceled : (-> bool)]) : query.ResolverQuestionOutcome
;#   (query.resolve name 1 snapshot deadline
;#     (query.Capabilities adapter entropy canceled)))
;# ```
(import stdlib.arena)
(import stdlib.byte_buf)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.net.dns.wire)
(import stdlib.net.dns_name as names)
(import stdlib.net.ip)
(import stdlib.net.resolver_cache as cache)
(import stdlib.net.resolver_config as config)
(import stdlib.net.resolver_policy as policy)

;: Supply an independent uniformly unpredictable ID for each exchange.
;: Entropy failure is terminal. A successful draw may contain any u16.
(defenum QueryId
  (FreshId u16)
  (EntropyUnavailable))

;: The adapter provides the monotonic millisecond clock and connected UDP/TCP.
;: UDP must bind port zero using the host's randomized ephemeral source port
;: selection and enforce the connected remote and local tuple on delivery.
(defstruct Capabilities
  (transport net.NetAdapter)
  (entropy (-> QueryId))
  (canceled (-> bool)))

;: Stable failure categories. The first six are in increasing retry priority.
(defenum QueryErrorKind
  (Timeout)
  (Network)
  (Refused)
  (ServerFailure)
  (MalformedResponse)
  (LimitExceeded)
  (Canceled)
  (DeadlineExpired)
  (InvalidInput)
  (Unavailable)
  (EntropyFailure)
  (ClockUnavailable)
  (ExchangeBudgetExceeded))

;: Whether the failure carried a checked socket error and host code.
(defenum SocketFailure
  (NoSocketFailure)
  (SocketError net.NetError))

;: Terminal resolver category with optional originating socket evidence.
(defstruct QueryError
  (kind QueryErrorKind)
  (socket-failure SocketFailure))

;: The connected transport used for a validated DNS reply.
(defenum Transport
  (Udp)
  (Tcp))

;: The observed endpoints of the validated reply and its zero-based position.
(defstruct Provenance
  (server-index i64)
  (round-index i64)
  (remote net.SocketAddr)
  (local net.SocketAddr)
  (transport Transport)
  (edns? bool))

;: One exact canonical owner and target, with the source of the CNAME.
(defstruct CnameEdge
  (owner wire.DnsName)
  (target wire.DnsName)
  (provenance Provenance))

;: The original wire question, exact terminal identity and ordered CNAME edges.
;: cname-expiry is the earliest absolute cache deadline in monotonic milliseconds.
;: cname-ttl is -1 for an empty chain, otherwise the minimum CNAME TTL in seconds.
(defstruct AnswerIdentity
  (question wire.DnsQuestion)
  (terminal wire.DnsName)
  (edges (Array CnameEdge 8))
  (edge-count i64)
  (cname-ttl i64)
  (cname-expiry i64))

;: Sorted terminal addresses, minimum wire TTL in seconds and cache expiry in milliseconds.
(defstruct PositiveAnswer
  (identity AnswerIdentity)
  (addresses policy.Addresses)
  (ttl i64)
  (expiry i64)
  (provenance Provenance))

;: For a covering authority SOA, keep its two cache inputs and the effective
;: terminal TTL (the smaller of the two, in seconds).
(defenum NegativeTtl
  (NoSoa)
  (SoaTtl i64 i64 i64))

;: A terminal denial, its SOA metadata and its absolute cache expiry in milliseconds.
(defstruct NegativeAnswer
  (identity AnswerIdentity)
  (ttl NegativeTtl)
  (expiry i64)
  (provenance Provenance))

;: Only identity.terminal is denied by NxDomain; NoData additionally keys on
;: identity.question.qtype. CNAME and SOA lifetimes remain independently usable.
(defenum ResolverQuestionOutcome
  (:must-use)
  (Positive PositiveAnswer)
  (NxDomain NegativeAnswer)
  (NoData NegativeAnswer)
  (QueryFailed QueryError))

;: Internal transition after a single connected exchange or reply inspection.
(defenum Exchange
  (:must-use)
  (Answered ResolverQuestionOutcome)
  (Follow AnswerIdentity)
  (Exhausted QueryError)
  (Downgrade)
  (Truncated)
  (Unrelated))

;: A usable monotonic clock sample or the reason work must stop.
(defenum ClockCheck
  (:must-use)
  (Ready i64)
  (Stopped QueryError))

;: Optional DNS I/O. Local and cache-only results require only a clock and
;: cancellation predicate. When supplied, the adapter must use the same clock.
(defenum DnsTransport
  (NoTransport)
  (ConnectedTransport net.NetAdapter (-> QueryId)))

;: Injected monotonic clock, cancellation and optional connected DNS I/O.
(defstruct Runtime
  (clock-context i64)
  (now-ms (-> i64 i64))
  (canceled (-> bool))
  (dns DnsTransport))

;: Shared progress budget for one public resolve call.
(defstruct QueryBudget
  (runtime Runtime)
  (deadline i64)
  (last-now i64)
  (exchanges-left i64)
  (exchange-denied? bool))

;: Start a budget. Each UDP or TCP exchange costs one unit, including a failed
;: bind/connect, an EDNS downgrade, TCP fallback and CNAME follow-up.
(define (new-budget [runtime : Runtime] [deadline : i64] [max-exchanges : i64]) : QueryBudget
  (QueryBudget runtime deadline -1 max-exchanges false))

;: One server turn, including the deadline shared by its sub-attempts.
(defstruct Attempt
  (server-index i64)
  (round-index i64)
  (remote net.SocketAddr)
  (deadline i64))

;: Build a resolver failure with no underlying socket error.
(define (failure [kind : QueryErrorKind]) : QueryError
  (QueryError kind (NoSocketFailure)))

;: Mark an exchange exhausted with a resolver-level error.
(define (failed [kind : QueryErrorKind]) : Exchange
  (Exhausted (failure kind)))

;: Map portable socket errors while preserving their original metadata.
(define (socket-failure [error : net.NetError]) : Exchange
  (when
    (net.clock-error? error)
    (return (Exhausted (QueryError (ClockUnavailable) (SocketError error)))))
  (Exhausted
    (QueryError
      (match error.kind
        [(Canceled) (Canceled)]
        [(TimedOut) (Timeout)]
        [(WorkExhausted) (LimitExceeded)]
        [(or (UnexpectedEof) (ZeroProgress)) (MalformedResponse)]
        [(or (Unavailable) (UnsupportedTarget) (UnsupportedCapability))
          (Unavailable)]
        [_ (Network)])
      (SocketError error))))

;: Rank an exhausted category. The highest rank denotes an immediate stop.
(define (priority [kind : QueryErrorKind]) : i64
  (match kind
    [(Timeout) 0]
    [(Network) 1]
    [(Refused) 2]
    [(ServerFailure) 3]
    [(MalformedResponse) 4]
    [(LimitExceeded) 5]
    [_ 6]))

;: Check cancellation and both deadlines before using a clock sample.
(define (clock-check [budget : (&mut QueryBudget)] [attempt-deadline : i64]) : ClockCheck
  (when (budget.runtime.canceled) (return (Stopped (failure (Canceled)))))
  (let
    [now : i64 (budget.runtime.now-ms budget.runtime.clock-context)]
    (cond
      [(or (< now 0) (< now budget.last-now))
        (Stopped (failure (ClockUnavailable)))]
      [else
        (set! budget.last-now now)
        (cond
          [(>= now budget.deadline) (Stopped (failure (DeadlineExpired)))]
          [(>= now attempt-deadline) (Stopped (failure (Timeout)))]
          [else (Ready now)])])))

;: Thread the attempt deadline and cancellation probe into socket operations.
(define (exchange-limits
  [budget : (& QueryBudget)]
  [attempt : Attempt]
  [work : i64]) : net.NetLimits
  (match (& budget.runtime)
    [(Runtime _ _ canceled _)
      (net.NetLimits (Deadline attempt.deadline) canceled work)]))

;: Convert a normalized nameserver tuple to the socket facade representation.
(define (endpoint [server : (& config.Nameserver)]) : net.SocketAddr
  (match (& server.address)
    [(V4 address) (V4 (net.SocketAddrV4 address (cast server.port : i64)))]
    [(V6 address)
      (V6
        (net.SocketAddrV6
          address
          (cast server.port : i64)
          (cast server.scope-id : i64)))]))

;: Select an ephemeral wildcard bind address in the remote endpoint family.
(define (wildcard [remote : net.SocketAddr]) : net.SocketAddr
  (match remote
    [(V4 _) (V4 (net.SocketAddrV4 (ip.Ipv4Addr (make-array u8 4)) 0))]
    [(V6 _) (V6 (net.SocketAddrV6 (ip.Ipv6Addr (make-array u8 16)) 0 0))]))

;: Require a nonzero port and a specific interface address.
(define (concrete? [address : net.SocketAddr]) : bool
  (and
    (> (net.socket-addr-port address) 0)
    (let
      [actual : ip.IpAddr (net.socket-addr-ip address)]
      [zero : ip.IpAddr (net.socket-addr-ip (wildcard address))]
      (not (ip.ip-eq? (& actual) (& zero))))))

;: Compare the IP, port and IPv6 scope of two socket endpoints.
(define (endpoint-equal? [left : net.SocketAddr] [right : net.SocketAddr]) : bool
  (and
    (= (net.socket-addr-port left) (net.socket-addr-port right))
    (= (net.socket-addr-scope-id left) (net.socket-addr-scope-id right))
    (let
      [left-ip : ip.IpAddr (net.socket-addr-ip left)]
      [right-ip : ip.IpAddr (net.socket-addr-ip right)]
      (ip.ip-eq? (& left-ip) (& right-ip)))))

;: Choose the more restrictive duration or TTL.
(define (smaller [left : i64] [right : i64]) : i64
  (if (< left right)
    left
    right))

;: The wire codec bounds and canonicalizes every label. Apply the same LDH
;: host restriction as resolver policy before following a decoded target.
(define (host-name? [name : (& wire.DnsName)]) : bool
  (when
    (or
      (<= name.len 1)
      (> name.len (length name.octets))
      (!= (array-ref name.octets (- name.len 1)) 0))
    (return false))
  (let
    [cursor : i64 0]
    (while (< cursor (- name.len 1))
      (let
        [start : i64 (+ cursor 1)]
        [size : i64 (cast (array-ref name.octets cursor) : i64)]
        [end : i64 (+ start size)]
        (when (or (= size 0) (> size 63) (>= end name.len)) (return false))
        (for [index (iterator.range start end)]
          (let
            [octet : u8 (array-ref name.octets index)]
            (unless
              (or
                (and (>= octet 97) (<= octet 122))
                (and (>= octet 48) (<= octet 57))
                (and (= octet 45) (> index start) (< index (- end 1))))
              (return false))))
        (set! cursor end)))
    true))

;: Compare a potential enclosing zone only at label boundaries.
(define (covers? [zone : (& wire.DnsName)] [name : (& wire.DnsName)]) : bool
  (let
    [start : i64 (- name.len zone.len)]
    [cursor : i64 0]
    (while (< cursor start)
      (+= cursor (+ 1 (cast (array-ref name.octets cursor) : i64))))
    (when (!= cursor start) (return false))
    (for [index (iterator.range 0 zone.len)]
      (when
        (!=
          (array-ref zone.octets index)
          (array-ref name.octets (+ cursor index)))
        (return false)))
    true))

;: Select the closest covering authority SOA and compute its terminal TTL.
(define (negative-ttl
  [message : (& msg wire.DnsMessage)]
  [terminal : (& wire.DnsName)]) : NegativeTtl
  (let
    [best : NegativeTtl (NoSoa)]
    [zone-length : i64 0]
    [ttl : i64 0]
    (for [index (iterator.range 0 message.len)]
      (let
        [record : (& msg wire.DnsRecord) (& (array-ref message.records index))]
        (when
          (and
            (= record.section 1)
            (>= record.owner.len zone-length)
            (covers? (& record.owner) terminal))
          (match (& record.data)
            [(DnsSoaData soa)
              (let
                [candidate : i64 (smaller record.ttl soa.minimum)]
                (when
                  (or (> record.owner.len zone-length) (< candidate ttl))
                  (set! zone-length record.owner.len)
                  (set! ttl candidate)
                  (set! best (SoaTtl record.ttl soa.minimum candidate))))]
            [_ unit]))))
    best))

;: Extend the exact chain after checking the global link and cycle bounds.
(define (append-edge!
  [identity : (&mut AnswerIdentity)]
  [target : wire.DnsName]
  [ttl : i64]
  [source : Provenance]) : bool
  (when
    (or
      (= identity.edge-count 8)
      (wire.name-eq? (& identity.terminal) (& target)))
    (return false))
  (for [index (iterator.range 0 identity.edge-count)]
    (when
      (wire.name-eq? (& (array-ref identity.edges index).owner) (& target))
      (return false)))
  (set!
    (array-ref identity.edges identity.edge-count)
    (CnameEdge
      (match (& identity.terminal)
        [(DnsName octets len) (wire.DnsName octets len)])
      target
      source))
  (set! identity.terminal target)
  (set!
    identity.cname-ttl
    (if (= identity.edge-count 0)
      ttl
      (smaller identity.cname-ttl ttl)))
  (+= identity.edge-count 1)
  true)

;: Interpret the matched RCODE and exact-owner records into a resolver transition.
(define (classify-answer
  [message : (& msg wire.DnsMessage)]
  [identity : AnswerIdentity]
  [source : Provenance]
  [authority-ns? : bool]
  [received : i64]) : Exchange
  (let
    [rcode : i64 (bit-and (cast message.envelope.header.flags : i64) 15)]
    [opt? : bool false]
    [original-count : i64 identity.edge-count]
    (for [index (iterator.range 0 message.len)]
      (match (& (array-ref message.records index).data)
        [(DnsOptData opt)
          (set! opt? true)
          (set! rcode (+ rcode (shl (cast opt.extended-rcode : i64) 4)))]
        [_ unit]))
    (when
      (and
        source.edns?
        (= source.transport (Udp))
        (not opt?)
        (or (= rcode 1) (= rcode 4)))
      (return (Downgrade)))
    (cond
      [(or (= rcode 1) (= rcode 4)) (return (failed (MalformedResponse)))]
      [(= rcode 5) (return (failed (Refused)))]
      [(and (!= rcode 0) (!= rcode 3)) (return (failed (ServerFailure)))]
      [else unit])
    (while true
      (let
        [target : wire.DnsName (wire.root-name)]
        [found-cname? : bool false]
        [found-address? : bool false]
        [cname-ttl : i64 4294967295]
        [ttl : i64
          (if (= identity.edge-count 0)
            4294967295
            identity.cname-ttl)]
        [addresses : policy.Addresses
          (policy.Addresses (make-array ip.IpAddr 64) 0)]
        (for [index (iterator.range 0 message.len)]
          (let
            [record : (& msg wire.DnsRecord)
              (& (array-ref message.records index))]
            (when
              (and
                (= record.section 0)
                (wire.name-eq? (& record.owner) (& identity.terminal)))
              (match (& record.data)
                [(DnsCname next)
                  (when
                    (and found-cname? (not (wire.name-eq? (& target) (& next))))
                    (return (failed (MalformedResponse))))
                  (set! found-cname? true)
                  (set! target next)
                  (set! cname-ttl (smaller cname-ttl record.ttl))]
                [(DnsA octets)
                  (set! found-address? true)
                  (when
                    (= identity.question.qtype 1)
                    (set!
                      (array-ref addresses.slots addresses.len)
                      (V4 (ip.Ipv4Addr octets)))
                    (+= addresses.len 1)
                    (set! ttl (smaller ttl record.ttl)))]
                [(DnsAaaa octets)
                  (set! found-address? true)
                  (when
                    (= identity.question.qtype 28)
                    (set!
                      (array-ref addresses.slots addresses.len)
                      (V6 (ip.Ipv6Addr octets)))
                    (+= addresses.len 1)
                    (set! ttl (smaller ttl record.ttl)))]
                [_ unit]))))
        (cond
          [found-cname?
            (when
              (or found-address? (not (host-name? (& target))))
              (return (failed (MalformedResponse))))
            (unless
              (append-edge! (&mut identity) target cname-ttl source)
              (return (failed (LimitExceeded))))
            (set!
              identity.cname-expiry
              (smaller
                identity.cname-expiry
                (cache.positive-expiry received cname-ttl)))]
          [(> addresses.len 0)
            (when (!= rcode 0) (return (failed (MalformedResponse))))
            (match (policy.select-addresses
              (if (= identity.question.qtype 1)
                (OnlyV4)
                (OnlyV6))
              (slice-view addresses.slots 0 addresses.len))
              [(Selected selected)
                (return
                  (Answered
                    (Positive
                      (PositiveAnswer
                        identity
                        selected
                        ttl
                        (smaller
                          identity.cname-expiry
                          (cache.positive-expiry received ttl))
                        source))))]
              [(AddressLimit) (return (failed (LimitExceeded)))])]
          [else
            (let
              [ttl : NegativeTtl (negative-ttl message (& identity.terminal))]
              [expiry : i64
                (match ttl
                  [(NoSoa) received]
                  [(SoaTtl rr minimum _)
                    (cache.negative-expiry received (ValidatedSoa rr minimum))])]
              (when
                (= rcode 3)
                (return
                  (Answered
                    (NxDomain (NegativeAnswer identity ttl expiry source)))))
              (match ttl
                [(NoSoa)
                  (when authority-ns? (return (failed (ServerFailure))))
                  (when
                    (> identity.edge-count original-count)
                    (return (Follow identity)))]
                [_ unit])
              (return
                (Answered (NoData (NegativeAnswer identity ttl expiry source)))))])))
    (failed (LimitExceeded))))

;: Decode a received envelope and interpret only validated response sections.
(define (inspect-in-arena
  [bytes : (& bytes)]
  [id : u16]
  [question : (& wire.DnsQuestion)]
  [identity : AnswerIdentity]
  [source : Provenance]
  [clipped? : bool]
  [received : i64]) : Exchange
  (match (wire.decode-matched-response bytes id question)
    [(DnsUnrelated) (Unrelated)]
    [(DnsMatched response authority-ns?)
      (match response
        [(DnsTruncated _)
          (if (= source.transport (Udp))
            (Truncated)
            (failed (MalformedResponse)))]
        [(DnsComplete message)
          (if clipped?
            (failed (MalformedResponse))
            (classify-answer (& message) identity source authority-ns? received))]
        [(DnsResponseErr error)
          (match error.kind
            [(DnsLimitExceeded) (failed (LimitExceeded))]
            [(DnsMalformed) (failed (MalformedResponse))])])]))

;: Inspect one packet in scratch storage and return an inline transition.
(define (inspect-reply
  [bytes : (& bytes)]
  [id : u16]
  [question : (& wire.DnsQuestion)]
  [identity : AnswerIdentity]
  [source : Provenance]
  [clipped? : bool]
  [received : i64]) : Exchange
  (with-scratch
    (inspect-in-arena bytes id question identity source clipped? received)))

;: Preserve an exchange error over a subsequent cleanup error.
(define (with-close [result : Exchange] [closed : net.NetStatus]) : Exchange
  (match (& result)
    [(Exhausted _) result]
    [_
      (match closed
        [(Err error) (socket-failure error)]
        [(Ok) result])]))

;: Construct a receive window in the active buffer arena.
(define (receive-buffer [size : i64]) : byte_buf.ByteBuf
  (byte_buf.from-array (__tl_make-array u8 size)))

;: Prefix the encoded TCP question with its wire length.
(define (frame-question [request : (& byte_buf.ByteBuf)]) : byte_buf.ByteBuf
  (let
    [size (byte_buf.len request)]
    (byte_buf.append-bytes
      (wire.push-u16 (byte_buf.with-capacity (+ 2 size)) size)
      (byte_buf.as-bytes request))))

;: Connect, record the endpoint tuple, send and inspect bounded connected datagrams.
(define (udp-io
  [buffer : (&mut byte_buf.ByteBuf)]
  [socket : (&mut net.UdpSocket)]
  [budget : (&mut QueryBudget)]
  [attempt : Attempt]
  [question : (& wire.DnsQuestion)]
  [identity : AnswerIdentity]
  [id : u16]
  [request : (& byte_buf.ByteBuf)]
  [edns? : bool]) : Exchange
  (let
    [limits : net.NetLimits (exchange-limits (& (deref budget)) attempt 1024)]
    (match (net.udp-connect! socket attempt.remote limits)
      [(Err error) (return (socket-failure error))]
      [(Ok) unit])
    (match (clock-check budget attempt.deadline)
      [(Stopped error) (return (Exhausted error))]
      [(Ready _) unit])
    (let
      [local : net.SocketAddr
        (match (net.udp-local-address! socket)
          [(Address address) address]
          [(AddressError error) (return (socket-failure error))])]
      (unless (concrete? local) (return (failed (Network))))
      (match (clock-check budget attempt.deadline)
        [(Stopped error) (return (Exhausted error))]
        [(Ready _) unit])
      (match (net.udp-peer-address! socket)
        [(Address address)
          (unless
            (endpoint-equal? attempt.remote address)
            (return (failed (Network))))]
        [(AddressError error) (return (socket-failure error))])
      (match (net.udp-send!
        socket
        (byte_buf.as-bytes request)
        0
        (byte_buf.len request)
        limits).status
        [(Err error) (return (socket-failure error))]
        [(Ok) unit])
      (let
        [capacity : i64 (byte_buf.len buffer)]
        [source : Provenance
          (Provenance
            attempt.server-index
            attempt.round-index
            attempt.remote
            local
            (Udp)
            edns?)]
        (for [_index (iterator.range 0 33)]
          (let
            [reply : net.NetIoResult
              (net.udp-receive!
                socket
                (byte_buf.as-mut-bytes buffer)
                0
                capacity
                limits)]
            (match reply.status
              [(Err error) (return (socket-failure error))]
              [(Ok) unit])
            (match (clock-check budget attempt.deadline)
              [(Stopped error) (return (Exhausted error))]
              [(Ready _) unit])
            (let
              [result : Exchange
                (inspect-reply
                  (byte_buf.bytes-slice-view
                    (byte_buf.as-bytes buffer)
                    0
                    reply.count)
                  id
                  question
                  identity
                  source
                  reply.truncated?
                  budget.last-now)]
              (match (& result)
                [(Unrelated) unit]
                [_ (return result)]))))
        (failed (LimitExceeded))))))

;: Write one framed question and read exactly one framed reply.
(define (tcp-io
  [buffer : (&mut byte_buf.ByteBuf)]
  [socket : (&mut net.TcpStream)]
  [budget : (&mut QueryBudget)]
  [attempt : Attempt]
  [question : (& wire.DnsQuestion)]
  [identity : AnswerIdentity]
  [id : u16]
  [frame : (&mut byte_buf.ByteBuf)]
  [edns? : bool]) : Exchange
  (let
    [limits : net.NetLimits (exchange-limits (& (deref budget)) attempt 131072)]
    (match (clock-check budget attempt.deadline)
      [(Stopped error) (return (Exhausted error))]
      [(Ready _) unit])
    (let
      [local : net.SocketAddr
        (match (net.tcp-stream-local-address! socket)
          [(Address address) address]
          [(AddressError error) (return (socket-failure error))])]
      (unless (concrete? local) (return (failed (Network))))
      (match (net.tcp-stream-write-all!
        socket
        (byte_buf.as-bytes frame)
        0
        (byte_buf.len frame)
        limits).status
        [(Err error) (return (socket-failure error))]
        [(Ok) unit])
      (match (net.tcp-stream-read-exact!
        socket
        (byte_buf.as-mut-bytes frame)
        0
        2
        limits).status
        [(Err error) (return (socket-failure error))]
        [(Ok) unit])
      (let
        [length : i64 (cast (wire.u16-at (byte_buf.as-bytes frame) 0) : i64)]
        (when (= length 0) (return (failed (MalformedResponse))))
        (let
          [source : Provenance
            (Provenance
              attempt.server-index
              attempt.round-index
              attempt.remote
              local
              (Tcp)
              edns?)]
          (match (net.tcp-stream-read-exact!
            socket
            (byte_buf.as-mut-bytes buffer)
            0
            length
            limits).status
            [(Err error) (socket-failure error)]
            [(Ok)
              (match (clock-check budget attempt.deadline)
                [(Stopped error) (return (Exhausted error))]
                [(Ready _) unit])
              (let
                [result : Exchange
                  (inspect-reply
                    (byte_buf.bytes-slice-view
                      (byte_buf.as-bytes buffer)
                      0
                      length)
                    id
                    question
                    identity
                    source
                    false
                    budget.last-now)]
                (match (& result)
                  [(Unrelated) (failed (MalformedResponse))]
                  [_ result]))]))))))

;: Draw an ID and own one fresh socket through the complete exchange and close.
(define (exchange
  [budget : (&mut QueryBudget)]
  [attempt : Attempt]
  [identity : AnswerIdentity]
  [edns? : bool]
  [transport : Transport]) : Exchange
  (match (clock-check budget attempt.deadline)
    [(Stopped error) (return (Exhausted error))]
    [(Ready _) unit])
  (when
    (<= budget.exchanges-left 0)
    (set! budget.exchange-denied? true)
    (return (failed (ExchangeBudgetExceeded))))
  (match (deref (& budget.runtime.dns))
    [(NoTransport) (failed (Unavailable))]
    [(ConnectedTransport adapter entropy)
      (-= budget.exchanges-left 1)
      (exchange-with-adapter
        budget
        attempt
        identity
        edns?
        transport
        adapter
        entropy)]))

;: Construct the wire request, including the length prefix for TCP.
(define (encode-request
  [question : (& wire.DnsQuestion)]
  [id : u16]
  [edns? : bool]
  [transport : Transport]) : byte_buf.ByteBuf
  (let
    [raw (wire.encode-question (& question.name) question.qtype id true edns?)]
    (match transport
      [(Udp) raw]
      [(Tcp) (frame-question (& raw))])))

;: Callback-visible staging comes from this program-lifetime pool.
(define socket-buffers : net.TransferPool
  (net.transfer-pool))

;: Allocate DNS packet storage and the private owner cell in exchange scratch.
;: The adapter receives program-lived staging. All callbacks run in the calling arena.
(define (exchange-with-adapter
  [budget : (&mut QueryBudget)]
  [attempt : Attempt]
  [identity : AnswerIdentity]
  [edns? : bool]
  [transport : Transport]
  [adapter : net.NetAdapter]
  [entropy : (-> QueryId)]) : Exchange
  (let
    [id : u16
      (match (entropy)
        [(FreshId value) value]
        [(EntropyUnavailable) (return (failed (EntropyFailure)))])]
    [question : wire.DnsQuestion
      (wire.DnsQuestion identity.terminal identity.question.qtype 1)]
    [scratch (arena.make)]
    [request
      (in-arena scratch (encode-request (& question) id edns? transport))]
    [capacity : i64
      (match transport
        [(Udp)
          (if edns?
            1232
            512)]
        [(Tcp) 65535])]
    [buffer (in-arena scratch (receive-buffer capacity))]
    [result : Exchange
      (let
        [limits (exchange-limits (& (deref budget)) attempt 1024)]
        (match transport
          [(Udp)
            (with
              ([socket
                  (in-arena scratch (net.unopened-datagram adapter))
                  net.cleanup-udp-socket])
              (match (net.bind-datagram!
                (&mut socket)
                (wildcard attempt.remote)
                limits
                socket-buffers)
                [(Err error) (socket-failure error)]
                [(Ok)
                  (let
                    [outcome
                      (udp-io
                        (&mut buffer)
                        (&mut socket)
                        budget
                        attempt
                        (& question)
                        identity
                        id
                        (& request)
                        edns?)]
                    (with-close outcome (net.udp-close! (&mut socket))))]))]
          [(Tcp)
            (with
              ([socket
                  (in-arena scratch (net.unopened-stream adapter))
                  net.cleanup-tcp-stream])
              (match (net.open-stream!
                (&mut socket)
                attempt.remote
                limits
                socket-buffers)
                [(Err error) (socket-failure error)]
                [(Ok)
                  (let
                    [outcome
                      (tcp-io
                        (&mut buffer)
                        (&mut socket)
                        budget
                        attempt
                        (& question)
                        identity
                        id
                        (&mut request)
                        edns?)]
                    (with-close outcome (net.tcp-stream-close! (&mut socket))))]))]))]
    (arena.destroy-safe! scratch)
    result))

;: Drive the EDNS downgrade and TCP transitions within one server turn.
(define (attempt-server
  [budget : (&mut QueryBudget)]
  [attempt : Attempt]
  [identity : AnswerIdentity]) : Exchange
  (let
    [edns? : bool true]
    [result : Exchange (exchange budget attempt identity true (Udp))]
    (match (& result)
      [(Downgrade)
        (set! edns? false)
        (set! result (exchange budget attempt identity false (Udp)))]
      [_ unit])
    (match (& result)
      [(Truncated) (set! result (exchange budget attempt identity edns? (Tcp)))]
      [_ unit])
    (match (& result)
      [(Exhausted error)
        (when
          (or (= error.kind (ClockUnavailable)) (= error.kind (Canceled)))
          (return result))]
      [_ unit])
    (match (clock-check budget attempt.deadline)
      [(Stopped error)
        (if (or
          (!= error.kind (Timeout))
          (match (& result)
            [(Exhausted _) false]
            [_ true]))
          (Exhausted error)
          result)]
      [(Ready _) result])))

;: Try servers in snapshot order for two rounds and retain the strongest retry error.
(define (ask
  [snapshot : (& config.ResolverConfig)]
  [budget : (&mut QueryBudget)]
  [identity : AnswerIdentity]) : Exchange
  (let
    [worst : QueryError (failure (Timeout))]
    [seen? : bool false]
    (for [round-index (iterator.range 0 2)]
      (for [server-index (iterator.range 0 (config.server-count snapshot))]
        (let
          [now : i64
            (match (clock-check budget budget.deadline)
              [(Stopped error) (return (Exhausted error))]
              [(Ready value) value])]
          [deadline : i64
            (+
              now
              (smaller
                (config.attempt-timeout-ms snapshot)
                (- budget.deadline now)))]
          [attempt : Attempt
            (Attempt
              server-index
              round-index
              (endpoint (config.server-ref snapshot server-index))
              deadline)]
          [result : Exchange (attempt-server budget attempt identity)]
          (match (& result)
            [(Exhausted error)
              (let
                [rank : i64 (priority error.kind)]
                (when (= rank 6) (return result))
                (when
                  (or (not seen?) (> rank (priority worst.kind)))
                  (set! worst error))
                (set! seen? true))]
            [_ (return result)]))))
    (Exhausted worst)))

;: Check snapshot bounds and endpoint validity before any transport call.
(define (valid-snapshot? [snapshot : (& snapshot config.ResolverConfig)]) : bool
  (let
    [count : i64 (config.server-count snapshot)]
    [timeout : i64 (config.attempt-timeout-ms snapshot)]
    (when
      (or (< count 1) (> count 8) (< timeout 1) (> timeout 30000))
      (return false))
    (for [index (iterator.range 0 count)]
      (let
        [server : (& snapshot config.Nameserver)
          (config.server-ref snapshot index)]
        [remote : net.SocketAddr (endpoint server)]
        (unless
          (and
            (concrete? remote)
            (net.status-ok? (net.validate-address remote))
            (or (= server.scope-id 0) (= (net.address-family remote) 6)))
          (return false))))
    true))

;: Drive one canonical address question with the caller's remaining budget.
(define (resolve-question
  [question : wire.DnsQuestion]
  [snapshot : (& config.ResolverConfig)]
  [budget : (&mut QueryBudget)]) : ResolverQuestionOutcome
  (when
    (or
      (< budget.deadline 0)
      (!= question.qclass 1)
      (and (!= question.qtype 1) (!= question.qtype 28))
      (not (host-name? (& question.name)))
      (not (valid-snapshot? snapshot)))
    (return (QueryFailed (failure (InvalidInput)))))
  (let
    [identity : AnswerIdentity
      (AnswerIdentity
        question
        question.name
        (make-array CnameEdge 8)
        0
        -1
        9223372036854775807)]
    (while true
      (match (ask snapshot budget identity)
        [(Answered outcome) (return outcome)]
        [(Follow next) (set! identity next)]
        [(Exhausted error) (return (QueryFailed error))]
        [_ (return (QueryFailed (failure (MalformedResponse))))]))
    (QueryFailed (failure (LimitExceeded)))))

;: Use the adapter clock for both DNS and destination socket deadlines.
(define (connected-runtime [cap : Capabilities]) : Runtime
  (let
    [adapter : net.NetAdapter cap.transport]
    (Runtime
      adapter.context
      adapter.now-ms
      cap.canceled
      (ConnectedTransport adapter cap.entropy))))

;: Resolve a rooted canonical policy name with one absolute monotonic deadline.
;: Pass qtype 1 for A or 28 for AAAA. The class is always IN. Results own only
;: inline normalized values, with per-packet decoder scratch reclaimed before the next receive.
(define (resolve
  [name : (& names.DnsName)]
  [qtype : u16]
  [snapshot : (& config.ResolverConfig)]
  [deadline : i64]
  [capabilities : Capabilities]) : ResolverQuestionOutcome
  (unless (names.rooted? name) (return (QueryFailed (failure (InvalidInput)))))
  (match (wire.parse-name (names.text name))
    [(DnsNameErr error)
      (QueryFailed
        (failure
          (match error.kind
            [(DnsLimitExceeded) (LimitExceeded)]
            [(DnsMalformed) (InvalidInput)])))]
    [(DnsNameOk parsed)
      (let
        [budget : QueryBudget
          (new-budget (connected-runtime capabilities) deadline (* 9 (* 16 3)))]
        (resolve-question
          (wire.DnsQuestion parsed qtype 1)
          snapshot
          (&mut budget)))]))