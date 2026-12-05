(import stdlib.arena)
(import stdlib.profile)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.net.dns.wire)
(import stdlib.net.dns_name as names)
(import stdlib.net.ip)
(import stdlib.net.resolver_config as config)
(import stdlib.net.resolver_query as query)

(defenum Scenario
  (Address)
  (AddressV6)
  (Mismatch)
  (DiscardLimit)
  (DiscardBoundary)
  (Malformed)
  (TcpFallback)
  (TcpZero)
  (TcpMismatch)
  (TcpEof)
  (WrongPeer)
  (WrongLocal)
  (WrongFamily)
  (AliasDeadline)
  (AttemptLimit)
  (Downgrade)
  (EdnsFormerr)
  (EdnsNotimp)
  (Clipped)
  (CnameInline)
  (CnameFollow)
  (CnameNegative)
  (CnameCycle)
  (CnameLimit)
  (CnameInvalid)
  (Empty)
  (NegativeSoa)
  (UnrelatedSoa)
  (Referral)
  (Precedence)
  (PerAttempt)
  (TotalDeadline)
  (Cancel)
  (CancelThenExpire)
  (SocketClockError)
  (EntropyError)
  (Unavailable)
  (CloseError))

(define scenario : Scenario
  (Address))
(define tick : i64
  10)
(define events : i64
  0)
(define cancel-at : i64
  0)
(define canceled? : bool
  false)
(define deadline-seen : i64
  0)
(define opens : i64
  0)
(define closes : i64
  0)
(define sends : i64
  0)
(define receives : i64
  0)
(define packet-index : i64
  0)
(define entropy-calls : i64
  0)
(define active : i64
  0)
(define connected? : bool
  false)
(define frame-bytes : i64
  0)
(define stream-offset : i64
  0)
(define stream-writes : i64
  0)
(define stream-reads : i64
  0)
(define peers : (Array i64 24)
  (make-array i64 24))
(define deadlines : (Array i64 24)
  (make-array i64 24))
(define captured : (Array u8 284)
  (make-array u8 284))
(define remote : net.SocketAddr
  (net.empty-address))

(define (expect [condition : bool] [message : (& str)]) : unit
  (unless condition (io.panic message)))

(define (reset! [next : Scenario]) : unit
  (set! scenario next)
  (set! tick 10)
  (set! events 0)
  (set! cancel-at 0)
  (set! canceled? false)
  (set! deadline-seen 0)
  (set! opens 0)
  (set! closes 0)
  (set! sends 0)
  (set! receives 0)
  (set! entropy-calls 0)
  (set! active 0)
  (set! stream-writes 0)
  (set! stream-reads 0))

(define callback-arena : i64
  0)
(define callback-bytes : i64
  0)
(define cancel-stream? : bool
  false)

(define (check-callback-arena) : unit
  (when
    (!= callback-arena 0)
    (expect
      (= (arena.tl_arena_current) callback-arena)
      "callback allocation arena")))

(define socket-clock-pending? : bool
  false)

(define (now-ms [_context : i64]) : i64
  (check-callback-arena)
  (when socket-clock-pending? (set! socket-clock-pending? false) (return -1))
  tick)

(define (canceled) : bool
  (check-callback-arena)
  (when
    (and canceled? (= scenario (CancelThenExpire)))
    (set! canceled? false)
    (return true))
  canceled?)

(define (fresh-id) : query.QueryId
  (check-callback-arena)
  (when (= scenario (EntropyError)) (return (EntropyUnavailable)))
  (+= entropy-calls 1)
  (if (= entropy-calls 1)
    (FreshId 65535)
    (FreshId (cast (- entropy-calls 2) : u16))))

(define (put-u32 [buffer : byte_buf.ByteBuf] [value : i64]) : byte_buf.ByteBuf
  (wire.push-u16 (wire.push-u16 buffer (shr value 16)) (bit-and value 65535)))

(define (put-name [buffer : byte_buf.ByteBuf] [text : (& str)]) : byte_buf.ByteBuf
  (match (wire.parse-name text)
    [(DnsNameOk name)
      (for [index (iterator.range 0 name.len)]
        (set! buffer (byte_buf.push buffer (array-ref name.octets index))))
      buffer]
    [_ (io.panic "invalid fixture name")]))

(define (question-length [start : i64]) : i64
  (let
    [offset : i64 (+ start 12)]
    (while (!= (array-ref captured offset) 0)
      (+= offset (+ 1 (cast (array-ref captured offset) : i64))))
    (- (+ offset 5) start)))

(define (capture! [buffer : (& byte_buf.ByteBuf)] [offset : i64] [count : i64]) : unit
  (for [index (iterator.range 0 count)]
    (set! (array-ref captured (+ offset index)) (byte_buf.ref buffer index))))

(define (check-query! [offset : i64] [count : i64]) : unit
  (let
    [end : i64 (+ offset (question-length offset))]
    [edns? : bool (!= (array-ref captured (+ offset 11)) 0)]
    [seen-id : i64
      (+
        (shl (cast (array-ref captured offset) : i64) 8)
        (cast (array-ref captured (+ offset 1)) : i64))]
    (expect
      (=
        seen-id
        (if (= entropy-calls 1)
          65535
          (- entropy-calls 2)))
      "full entropy id")
    (expect
      (and
        (= (array-ref captured (+ offset 2)) 1)
        (= (array-ref captured (+ offset 3)) 0)
        (= (array-ref captured (+ offset 5)) 1)
        (= (array-ref captured (- end 1)) 1))
      "RD and one IN question")
    (if (or
      (and (= scenario (Clipped)) (= opens 3))
      (and (or (= scenario (Downgrade)) (= scenario (EdnsNotimp))) (= opens 2)))
      (expect (not edns?) "second UDP omits EDNS")
      (expect edns? "first UDP and matching TCP use EDNS"))
    (expect
      (=
        count
        (-
          (+
            end
            (if edns?
              11
              0))
          offset))
      "exact query size")
    (when
      edns?
      (expect
        (and
          (= (array-ref captured (+ end 2)) 41)
          (= (array-ref captured (+ end 3)) 4)
          (= (array-ref captured (+ end 4)) 208))
        "OPT advertises 1232"))))

(define (header [start : i64] [flags : i64] [an : i64] [ns : i64] [ar : i64]) : byte_buf.ByteBuf
  (let
    [buffer : byte_buf.ByteBuf (byte_buf.with-capacity 128)]
    (set! buffer (byte_buf.push buffer (array-ref captured start)))
    (set! buffer (byte_buf.push buffer (array-ref captured (+ start 1))))
    (set! buffer (wire.push-u16 buffer flags))
    (set! buffer (wire.push-u16 buffer 1))
    (set! buffer (wire.push-u16 buffer an))
    (set! buffer (wire.push-u16 buffer ns))
    (set! buffer (wire.push-u16 buffer ar))
    (for [index (iterator.range (+ start 12) (+ start (question-length start)))]
      (set! buffer (byte_buf.push buffer (array-ref captured index))))
    buffer))

(define (rr-prefix
  [buffer : byte_buf.ByteBuf]
  [type : i64]
  [ttl : i64]
  [size : i64]) : byte_buf.ByteBuf
  (wire.push-u16
    (put-u32 (wire.push-u16 (wire.push-u16 buffer type) 1) ttl)
    size))

(define (address-rr [buffer : byte_buf.ByteBuf] [ttl : i64] [last : u8]) : byte_buf.ByteBuf
  (let
    [out : byte_buf.ByteBuf (rr-prefix buffer 1 ttl 4)]
    (set! out (byte_buf.push out 192))
    (set! out (byte_buf.push out 0))
    (set! out (byte_buf.push out 2))
    (byte_buf.push out last)))

(define (cname-rr [buffer : byte_buf.ByteBuf] [target : (& str)]) : byte_buf.ByteBuf
  (let
    [name : byte_buf.ByteBuf (put-name (byte_buf.new) target)]
    (byte_buf.append-bytes
      (rr-prefix (wire.push-u16 buffer 49164) 5 30 (byte_buf.len (& name)))
      (byte_buf.as-bytes (& name)))))

(define (soa-rr [buffer : byte_buf.ByteBuf] [owner : (& str)]) : byte_buf.ByteBuf
  (let
    [out : byte_buf.ByteBuf (rr-prefix (put-name buffer owner) 6 80 22)]
    (set! out (wire.push-u16 out 0))
    (for [index (iterator.range 0 5)]
      (set!
        out
        (put-u32
          out
          (if (= index 4)
            45
            1))))
    out))

(define (set-octet!
  [buffer : (&mut byte_buf.ByteBuf)]
  [offset : i64]
  [value : u8]) : unit
  (byte_buf.bytes-set! (byte_buf.as-mut-bytes buffer) offset value))

(define (a-response [start : i64]) : byte_buf.ByteBuf
  (address-rr (wire.push-u16 (header start 0x8180 1 0 0) 49164) 60 17))

(define (reply-packet [start : i64]) : byte_buf.ByteBuf
  (cond
    [(and
        (or
          (= scenario (TcpFallback))
          (= scenario (TcpZero))
          (= scenario (TcpMismatch))
          (= scenario (TcpEof)))
        (= start 0))
      ;; Deliberately absent RR bytes after the validated truncated question.
      (header 0 0x8380 123 0 0)]
    [(and (= scenario (TcpMismatch)) (= start 2))
      (let
        [buffer : byte_buf.ByteBuf (a-response start)]
        (set-octet! (&mut buffer) 0 255)
        buffer)]
    [(and (or (= scenario (Downgrade)) (= scenario (EdnsNotimp))) (= opens 1))
      (header
        0
        (if (= scenario (Downgrade))
          0x8181
          0x8184)
        0
        0
        0)]
    [(= scenario (Clipped))
      (if (= opens 2)
        (header 0 0x8181 0 0 0)
        (let
          [capacity : i64
            (if (= opens 1)
              1232
              512)]
          [out : byte_buf.ByteBuf (byte_buf.push (header 0 0x8180 0 0 1) 0)]
          (let
            [padding (- capacity (+ out.len 10))]
            (set! out (rr-prefix out 65280 0 padding)))
          (while (< out.len capacity)
            (set! out (byte_buf.push out 0)))
          (match (wire.decode-response (byte_buf.as-bytes (& out)))
            [(DnsComplete _) (byte_buf.push out 0)]
            [_ (io.panic "invalid boundary prefix")])))]
    [(= scenario (EdnsFormerr))
      (let
        [buffer : byte_buf.ByteBuf (header 0 0x8181 0 0 1)]
        (set! buffer (byte_buf.push buffer 0))
        (set! buffer (wire.push-u16 buffer 41))
        (set! buffer (wire.push-u16 buffer 1232))
        (wire.push-u16 (put-u32 buffer 0) 0))]
    [(or
        (= scenario (Mismatch))
        (= scenario (DiscardLimit))
        (= scenario (DiscardBoundary)))
      (let
        [buffer : byte_buf.ByteBuf (a-response start)]
        [type-offset : i64 (- (question-length 0) 3)]
        (cond
          [(or
              (= scenario (DiscardLimit))
              (and (= scenario (DiscardBoundary)) (<= packet-index 32)))
            (set-octet! (&mut buffer) 0 254)]
          [(= scenario (Mismatch))
            (cond
              [(= packet-index 1)
                (set-octet! (&mut buffer) 0 254)
                (set-octet! (&mut buffer) 2 131)]
              [(= packet-index 2) (set-octet! (&mut buffer) 2 1)]
              [(= packet-index 3) (set-octet! (&mut buffer) 2 137)]
              [(= packet-index 4) (set-octet! (&mut buffer) 5 0)]
              [(= packet-index 5)
                (set-octet! (&mut buffer) 13 122)
                (set-octet! (&mut buffer) 7 255)]
              [(= packet-index 6) (set-octet! (&mut buffer) type-offset 28)]
              [(= packet-index 7)
                (set-octet! (&mut buffer) (+ type-offset 2) 3)]
              [(= packet-index 8) (set-octet! (&mut buffer) 12 64)]
              [else (set-octet! (&mut buffer) 13 65)])]
          [else unit])
        buffer)]
    [(= scenario (AddressV6))
      (let
        [buffer : byte_buf.ByteBuf
          (rr-prefix (wire.push-u16 (header start 0x8180 1 0 0) 49164) 28 40 16)]
        (set! buffer (put-u32 buffer 0x20010db8))
        (set! buffer (put-u32 buffer 0))
        (set! buffer (put-u32 buffer 0))
        (put-u32 buffer 5))]
    [(= scenario (CnameInline))
      (let
        [buffer : byte_buf.ByteBuf
          (cname-rr (header 0 0x8180 3 0 1) "target.test")]
        (set! buffer (address-rr (put-name buffer "other.test") 1 1))
        (set! buffer (address-rr (put-name buffer "target.test") 50 17))
        (address-rr (put-name buffer "target.test") 2 99))]
    [(and
        (or (= scenario (CnameFollow)) (= scenario (CnameNegative)))
        (= opens 1))
      (cname-rr (header 0 0x8180 1 0 0) "TARGET.TEST")]
    [(= scenario (AliasDeadline))
      (cname-rr (header 0 0x8180 1 0 0) "target.test")]
    [(= scenario (CnameNegative)) (soa-rr (header 0 0x8183 0 1 0) "test")]
    [(= scenario (CnameCycle)) (cname-rr (header 0 0x8180 1 0 0) "A.TEST")]
    [(= scenario (CnameInvalid)) (cname-rr (header 0 0x8180 1 0 0) "_bad.test")]
    [(= scenario (CnameLimit))
      (let
        [label : u8 (array-ref captured 13)]
        (cname-rr
          (header 0 0x8180 1 0 0)
          (match label
            [97 "b.test"]
            [98 "c.test"]
            [99 "d.test"]
            [100 "e.test"]
            [101 "f.test"]
            [102 "g.test"]
            [103 "h.test"]
            [104 "i.test"]
            [_ "j.test"])))]
    [(= scenario (Empty)) (header 0 0x8180 0 0 0)]
    [(= scenario (NegativeSoa)) (soa-rr (header 0 0x8180 0 1 0) "test")]
    [(= scenario (UnrelatedSoa)) (soa-rr (header 0 0x8183 0 1 0) "est")]
    [(= scenario (AttemptLimit)) (header 0 0x8185 0 0 0)]
    [(= scenario (Referral))
      (wire.push-u16
        (rr-prefix (put-name (header 0 0x8180 0 1 0) "test") 2 60 2)
        49164)]
    [(or (= scenario (Malformed)) (and (= scenario (Precedence)) (= opens 3)))
      (header 0 0x8180 1 0 0)]
    [(= scenario (Precedence))
      (header
        0
        (if (= opens 2)
          0x8185
          0x8182)
        0
        0
        0)]
    [else (a-response start)]))

(define (dispatch
  [_context : i64]
  [req : net.NetRequest]
  [buffer : byte_buf.ByteBuf]) : net.NetReply
  (when
    canceled?
    (expect (= req.operation (Close)) "only cleanup after cancellation"))
  (+= events 1)
  (when (= events cancel-at) (set! canceled? true))
  (when
    (and
      (or (= scenario (AliasDeadline)) (= scenario (CancelThenExpire)))
      (= req.operation (Close)))
    (set! tick deadline-seen))
  (match req.limits.deadline
    [(Deadline value)
      (set! deadline-seen value)
      (when
        (!= req.operation (Create))
        (expect
          (= value (array-ref deadlines (- opens 1)))
          "absolute sub-attempt deadline"))]
    [(NoDeadline) unit])
  (let
    [step : net.NetStep
      (match req.operation
        [(Create)
          (expect (= active 0) "only one live owner")
          (when
            (= scenario (SocketClockError))
            (set! socket-clock-pending? true))
          (when
            (= scenario (Unavailable))
            (return
              (net.NetReply
                (Failed (net.error (UnsupportedCapability)))
                buffer
                0)))
          (set! (array-ref deadlines opens) deadline-seen)
          (+= opens 1)
          (set! active opens)
          (set! packet-index 0)
          (set! frame-bytes 0)
          (set! stream-offset 0)
          (match req.kind
            [(Datagram)
              (expect (= (net.socket-addr-port req.address) 0) "ephemeral bind")
              (set! connected? false)]
            [(Stream)
              (expect
                (query.endpoint-equal? remote req.address)
                "TCP same server")
              (set! connected? true)]
            [_ (io.panic "unexpected socket kind")])
          (Created active)]
        [(Close)
          (expect (and (> active 0) (= req.token active)) "close exactly once")
          (set! active 0)
          (+= closes 1)
          (if (= scenario (CloseError))
            (Failed (net.error (HostFailure)))
            (Complete))]
        [(ConnectDatagram)
          (expect (= req.token active) "connect fresh owner")
          (set! remote req.address)
          (match remote
            [(V4 endpoint)
              (set!
                (array-ref peers (- opens 1))
                (cast (ip.ipv4-octet (& endpoint.address) 3) : i64))]
            [(V6 endpoint)
              (expect
                (and (= endpoint.port 5353) (= endpoint.scope-id 9))
                "scoped remote endpoint")])
          (set! connected? true)
          (Complete)]
        [(LocalAddress)
          (expect
            (and connected? (= req.token active))
            "local endpoint after connect")
          (Endpoint
            (if (= scenario (WrongFamily))
              (V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 1) 49152 0))
              (match remote
                [(V4 _)
                  (if (= scenario (WrongLocal))
                    (V4 (net.SocketAddrV4 (ip.ipv4 0 0 0 0) (+ 49152 active)))
                    (V4
                      (net.SocketAddrV4 (ip.ipv4 192 0 2 111) (+ 49152 active))))]
                [(V6 _)
                  (V6
                    (net.SocketAddrV6
                      (ip.ipv6 0xfe80 0 0 0 0 0 0 2)
                      (+ 49152 active)
                      9))])))]
        [(PeerAddress)
          (Endpoint
            (if (= scenario (WrongPeer))
              (match remote
                [(V4 endpoint)
                  (V4 (net.SocketAddrV4 endpoint.address (+ endpoint.port 1)))]
                [(V6 endpoint)
                  (V6 (net.SocketAddrV6 endpoint.address endpoint.port 10))])
              remote))]
        [(Preflight)
          (expect
            (and connected? (= req.token active))
            "connected socket ownership")
          (Complete)]
        [(Send)
          (+= sends 1)
          (expect
            (and connected? (= req.token active))
            "send to connected peer")
          (capture! (& buffer) 0 buffer.len)
          (check-query! 0 buffer.len)
          (Data buffer.len false)]
        [(Receive)
          (expect
            (=
              buffer.len
              (if (= (array-ref captured 11) 0)
                512
                1232))
            "exact advertised UDP receive capacity")
          (+= receives 1)
          (+= packet-index 1)
          (expect
            (and connected? (= req.token active))
            "connected-only receive")
          (cond
            [(= scenario (CancelThenExpire))
              (set! canceled? true)
              (Blocked)]
            [(or (= scenario (PerAttempt)) (= scenario (TotalDeadline)))
              (set! tick deadline-seen)
              (Blocked)]
            [(and (= scenario (Precedence)) (= opens 1))
              (Failed (net.error (NetworkUnreachable)))]
            [else
              (let
                [reply : byte_buf.ByteBuf (reply-packet 0)]
                [count : i64 (query.smaller buffer.len reply.len)]
                (expect
                  (=
                    buffer.len
                    (if (= (array-ref captured 11) 0)
                      512
                      1232))
                  "advertised UDP receive window")
                (for [index (iterator.range 0 count)]
                  (set!
                    (array-ref buffer.slots index)
                    (byte_buf.ref (& reply) index)))
                (Data count (> reply.len count)))])]
        [(Write)
          (+= stream-writes 1)
          (let
            [count : i64
              (if (> buffer.len 3)
                3
                buffer.len)]
            (capture! (& buffer) frame-bytes count)
            (+= frame-bytes count)
            (when
              (and
                (>= frame-bytes 2)
                (= frame-bytes (+ 2 (cast (array-ref captured 1) : i64))))
              (expect (= (array-ref captured 0) 0) "framed request high byte")
              (check-query! 2 (- frame-bytes 2)))
            (Data count false))]
        [(Read)
          (+= stream-reads 1)
          (when
            (and (= scenario (TcpEof)) (= stream-offset 3))
            (return (net.NetReply (Data 0 false) buffer 1)))
          (let
            [payload : byte_buf.ByteBuf (reply-packet 2)]
            [length : i64
              (if (= scenario (TcpZero))
                0
                payload.len)]
            [frame : byte_buf.ByteBuf
              (byte_buf.append-bytes
                (wire.push-u16
                  (byte_buf.with-capacity (+ 2 payload.len))
                  length)
                (byte_buf.as-bytes (& payload)))]
            [left : i64 (- frame.len stream-offset)]
            [count : i64
              (if (< left buffer.len)
                left
                buffer.len)]
            [part : i64
              (if (> count 1)
                1
                count)]
            (expect (> part 0) "stream fixture read range")
            (set!
              (array-ref buffer.slots 0)
              (byte_buf.ref (& frame) stream-offset))
            (+= stream-offset part)
            (Data part false))]
        [_ (io.panic "unexpected adapter operation")])]
    (net.NetReply step buffer 1)))

(define retain-on-connect? : bool
  false)
(define check-next-checkout? : bool
  false)
(define checked-replacement? : bool
  false)
(define kept : byte_buf.ByteBuf
  (net.empty-payload))

(define (retaining-dispatch
  [ctx : i64]
  [req : net.NetRequest]
  [buffer : byte_buf.ByteBuf]) : net.NetReply
  (when
    (and (= req.operation (ConnectDatagram)) check-next-checkout?)
    (expect (= (byte_buf.ref (& buffer) 0) 0) "clean buffer on next checkout")
    (set! check-next-checkout? false))
  (let
    [reply (dispatch ctx req buffer)]
    (when
      (and (= req.operation (ConnectDatagram)) retain-on-connect?)
      (set! retain-on-connect? false)
      (set! kept (byte_buf.set! reply.buffer 0 (cast 73 : u8)))
      (let
        [replacement
          (byte_buf.from-array (__tl_make-array u8 net.datagram-max))]
        (return
          (net.NetReply
            reply.step
            (byte_buf.set! replacement 0 (cast 19 : u8))
            reply.calls))))
    (when
      (and (= req.operation (LocalAddress)) (not checked-replacement?))
      (expect
        (= (byte_buf.ref (& reply.buffer) 0) 19)
        "adapter receives its replacement")
      (set! checked-replacement? true))
    reply))

(define (resolve-with
  [text : (& str)]
  [qtype : u16]
  [servers : (& str)]
  [deadline : i64]) : query.ResolverQuestionOutcome
  (match (names.parse text)
    [(DnsNameOk name)
      (match (config.parse-linux
        (byte_buf.str-as-bytes "")
        (byte_buf.str-as-bytes servers))
        [(ResolverConfigOk snapshot)
          (query.resolve
            (& name)
            qtype
            (& snapshot)
            deadline
            (query.Capabilities
              (net.NetAdapter 0 now-ms dispatch)
              fresh-id
              canceled))]
        [_ (io.panic "fixture snapshot")])]
    [_ (io.panic "fixture name")]))

(define (resolve-one [deadline : i64]) : query.ResolverQuestionOutcome
  (resolve-with "a.test." 1 "nameserver 192.0.2.53" deadline))

(define (expect-failure
  [outcome : query.ResolverQuestionOutcome]
  [kind : query.QueryErrorKind]) : unit
  (match outcome
    [(QueryFailed error) (expect (= error.kind kind) "query failure category")]
    [_ (io.panic "expected query failure")]))

(define (check-cleanup [count : i64]) : unit
  (expect
    (and (= opens count) (= closes count) (= active 0))
    "balanced socket ownership"))

(define (check-positive
  [outcome : query.ResolverQuestionOutcome]
  [ttl : i64]
  [edge-count : i64]
  [transport : query.Transport]
  [edns? : bool]) : unit
  (match outcome
    [(Positive answer)
      (expect (= answer.addresses.len 1) "exact owner and section")
      (expect (= answer.ttl ttl) "minimum positive TTL")
      (expect (= answer.identity.edge-count edge-count) "exact bounded chain")
      (expect (= answer.provenance.transport transport) "transport provenance")
      (expect (= answer.provenance.edns? edns?) "EDNS provenance")
      (let
        [seen : (& answer ip.IpAddr) (& (array-ref answer.addresses.slots 0))]
        (match seen
          [(V4 address)
            (expect (= (ip.ipv4-octet (& address) 3) 17) "A address")]
          [(V6 address)
            (expect (= (ip.ipv6-segment (& address) 7) 5) "AAAA address")]))]
    [_ (io.panic "expected positive response")]))

(define (run-basic) : unit
  (reset! (Address))
  (check-positive (resolve-one 1000) 60 0 (Udp) true)
  (check-cleanup 1)
  (reset! (AddressV6))
  (check-positive
    (resolve-with "A.TEST." 28 "nameserver 192.0.2.53" 1000)
    40
    0
    (Udp)
    true)
  (check-cleanup 1)
  (reset! (Mismatch))
  (check-positive (resolve-one 1000) 60 0 (Udp) true)
  (expect (= receives 9) "all unrelated envelopes discarded")
  (expect (= stream-writes 0) "unmatched TC cannot start a stream")
  (check-cleanup 1)
  (reset! (DiscardBoundary))
  (check-positive (resolve-one 1000) 60 0 (Udp) true)
  (expect (= receives 33) "valid answer after 32 discards")
  (check-cleanup 1)
  (reset! (DiscardLimit))
  (expect-failure (resolve-one 1000) (LimitExceeded))
  (expect (= receives 66) "two closed attempts and 33 receives per socket")
  (check-cleanup 2)
  (reset! (Malformed))
  (expect-failure (resolve-one 1000) (MalformedResponse))
  (expect (= receives 2) "matched malformed response exhausts attempts")
  (check-cleanup 2))

(define (run-transport) : unit
  (let
    [downgrades : (Array Scenario 2) (array (Downgrade) (EdnsNotimp))]
    [tcp-errors : (Array Scenario 3) (array (TcpZero) (TcpMismatch) (TcpEof))]
    (for [test-case downgrades]
      (reset! test-case)
      (check-positive (resolve-one 1000) 60 0 (Udp) false)
      (expect (and (= sends 2) (= entropy-calls 2)) "fresh no-EDNS sub-attempt")
      (check-cleanup 2))
    (reset! (Clipped))
    (expect-failure (resolve-one 1000) (MalformedResponse))
    (check-cleanup 3)
    (reset! (EdnsFormerr))
    (expect-failure (resolve-one 1000) (MalformedResponse))
    (expect (= sends 2) "OPT-bearing FORMERR cannot downgrade")
    (check-cleanup 2)
    (reset! (TcpFallback))
    (check-positive (resolve-one 1000) 60 0 (Tcp) true)
    (expect
      (and (= sends 1) (> stream-writes 2) (> stream-reads 2))
      "partial TCP frame loops")
    (check-cleanup 2)
    (expect
      (= (array-ref deadlines 0) (array-ref deadlines 1))
      "TCP shares UDP deadline")
    (for [test-case tcp-errors]
      (reset! test-case)
      (expect-failure (resolve-one 1000) (MalformedResponse))
      (check-cleanup 4))))

(define (run-answers) : unit
  (reset! (CnameInline))
  (check-positive (resolve-one 1000) 30 1 (Udp) true)
  (check-cleanup 1)
  (reset! (CnameFollow))
  (check-positive (resolve-one 1000) 30 1 (Udp) true)
  (check-cleanup 2)
  (reset! (CnameNegative))
  (match (resolve-one 1000)
    [(NxDomain answer)
      (let
        [identity : (& answer query.AnswerIdentity) (& answer.identity)]
        [edge : (& answer query.CnameEdge) (& (array-ref identity.edges 0))]
        (expect
          (and
            (= identity.edge-count 1)
            (= identity.cname-ttl 30)
            (wire.name-eq? (& identity.terminal) (& edge.target))
            (wire.name-eq? (& identity.question.name) (& edge.owner))
            (not (wire.name-eq? (& identity.terminal) (& edge.owner))))
          "NXDOMAIN denies only the canonical terminal")
        (match answer.ttl
          [(SoaTtl ttl minimum effective)
            (expect
              (and (= ttl 80) (= minimum 45) (= effective 45))
              "negative TTL")]
          [_ (io.panic "missing terminal SOA")]))]
    [_ (io.panic "expected terminal NXDOMAIN")])
  (check-cleanup 2)
  (reset! (CnameCycle))
  (expect-failure (resolve-one 1000) (LimitExceeded))
  (check-cleanup 2)
  (reset! (CnameLimit))
  (expect-failure (resolve-one 1000) (LimitExceeded))
  (check-cleanup 10)
  (reset! (CnameInvalid))
  (expect-failure (resolve-one 1000) (MalformedResponse))
  (check-cleanup 2)
  (reset! (Empty))
  (match (resolve-one 1000)
    [(NoData result)
      (expect (= result.identity.question.qtype 1) "NODATA type")
      (expect (= result.identity.edge-count 0) "NODATA edge count")
      (match result.ttl
        [(NoSoa) unit]
        [_ (io.panic "uncached NODATA")])]
    [_ (io.panic "expected NODATA")])
  (reset! (NegativeSoa))
  (match (resolve-one 1000)
    [(NoData result)
      (match result.ttl
        [(SoaTtl _ _ effective) (expect (= effective 45) "cacheable NODATA")]
        [_ (io.panic "missing NODATA SOA")])]
    [_ (io.panic "expected NODATA")])
  (reset! (UnrelatedSoa))
  (match (resolve-one 1000)
    [(NxDomain result)
      (match result.ttl
        [(NoSoa) unit]
        [_ (io.panic "SOA label boundary")])]
    [_ (io.panic "expected NXDOMAIN")])
  (reset! (Referral))
  (expect-failure (resolve-one 1000) (ServerFailure)))

(define (resolve-scoped) : query.ResolverQuestionOutcome
  (let
    [server : config.Nameserver
      (config.Nameserver (V6 (ip.ipv6 0xfe80 0 0 0 0 0 0 1)) 5353 9)]
    [servers : (Array config.Nameserver 1) (array server)]
    [suffixes : (Array String 0) (make-array String 0)]
    (match (config.from-explicit
      (& servers)
      (& suffixes)
      (byte_buf.str-as-bytes "")
      50)
      [(ResolverConfigOk snapshot)
        (match (names.parse "a.test.")
          [(DnsNameOk name)
            (query.resolve
              (& name)
              1
              (& snapshot)
              1000
              (query.Capabilities
                (net.NetAdapter 0 now-ms dispatch)
                fresh-id
                canceled))]
          [_ (io.panic "fixture name")])]
      [_ (io.panic "fixture snapshot")])))

(define (run-endpoints) : unit
  (reset! (Address))
  (match (resolve-scoped)
    [(Positive answer)
      (expect
        (= (net.socket-addr-scope-id answer.provenance.remote) 9)
        "remote scope")
      (expect
        (= (net.socket-addr-port answer.provenance.remote) 5353)
        "remote port")
      (expect
        (= (net.socket-addr-port answer.provenance.local) 49153)
        "assigned local port")]
    [_ (io.panic "expected scoped positive answer")])
  (check-cleanup 1)
  (reset! (WrongPeer))
  (expect-failure (resolve-scoped) (Network))
  (expect (= sends 0) "wrong connected IPv6 scope rejected")
  (check-cleanup 2)
  (reset! (WrongPeer))
  (expect-failure (resolve-one 1000) (Network))
  (expect (= sends 0) "wrong connected port rejected")
  (check-cleanup 2)
  (reset! (WrongFamily))
  (expect-failure (resolve-one 1000) (Network))
  (expect (= sends 0) "invalid local family precedes send")
  (check-cleanup 2)
  (reset! (WrongLocal))
  (expect-failure (resolve-one 1000) (Network))
  (expect (= sends 0) "wildcard local interface rejected")
  (check-cleanup 2))

(define (run-limits) : unit
  (reset! (Precedence))
  (expect-failure
    (resolve-with
      "a.test."
      1
      "nameserver 192.0.2.53\nnameserver 192.0.2.54\n"
      1000)
    (MalformedResponse))
  (expect
    (and
      (= (array-ref peers 0) 53)
      (= (array-ref peers 1) 54)
      (= (array-ref peers 2) 53)
      (= (array-ref peers 3) 54))
    "ordered server rounds")
  (check-cleanup 4)
  (reset! (AttemptLimit))
  (expect-failure
    (resolve-with
      "a.test."
      1
      "nameserver 192.0.2.1\nnameserver 192.0.2.2\nnameserver 192.0.2.3\nnameserver 192.0.2.4\nnameserver 192.0.2.5\nnameserver 192.0.2.6\nnameserver 192.0.2.7\nnameserver 192.0.2.8\n"
      1000)
    (Refused))
  (check-cleanup 16)
  (for [index (iterator.range 0 16)]
    (expect
      (= (array-ref peers index) (+ (% index 8) 1))
      "eight servers in each round"))
  (reset! (AliasDeadline))
  (expect-failure (resolve-one 11) (DeadlineExpired))
  (check-cleanup 1)
  (reset! (PerAttempt))
  (expect-failure
    (resolve-with "a.test." 1 "nameserver 192.0.2.53\noptions timeout:1\n" 5000)
    (Timeout))
  (expect
    (and (= (array-ref deadlines 0) 1010) (= (array-ref deadlines 1) 2010))
    "fresh per-attempt window")
  (check-cleanup 2)
  (reset! (TotalDeadline))
  (expect-failure (resolve-one 11) (DeadlineExpired))
  (expect (= (array-ref deadlines 0) 11) "caller deadline clips attempt")
  (check-cleanup 1)
  (reset! (Address))
  (expect-failure (resolve-one 10) (DeadlineExpired))
  (expect (= entropy-calls 0) "expired before entropy")
  (check-cleanup 0)
  (set! tick 9223372036854775806)
  (check-positive (resolve-one 9223372036854775807) 60 0 (Udp) true)
  (expect (= (array-ref deadlines 0) 9223372036854775807) "saturating deadline")
  (reset! (Cancel))
  (set! canceled? true)
  (expect-failure (resolve-one 1000) (Canceled))
  (check-cleanup 0)
  (reset! (CancelThenExpire))
  (expect-failure (resolve-one 1000) (Canceled))
  (expect
    (and (= receives 1) (= tick 1000) (not canceled?))
    "one-shot cancel before cleanup expiry")
  (check-cleanup 1)
  (reset! (SocketClockError))
  (match (resolve-one 1000)
    [(QueryFailed error)
      (expect (= error.kind (ClockUnavailable)) "DNS socket clock failure")
      (match error.socket-failure
        [(SocketError cause)
          (expect (net.clock-error? cause) "socket clock provenance")]
        [_ (io.panic "lost socket clock error")])]
    [_ (io.panic "expected socket clock error")])
  (check-cleanup 1)
  (reset! (EntropyError))
  (expect-failure (resolve-one 1000) (EntropyFailure))
  (check-cleanup 0)
  (reset! (Unavailable))
  (expect-failure (resolve-one 1000) (Unavailable))
  (check-cleanup 0)
  (reset! (CloseError))
  (expect-failure (resolve-one 1000) (Network))
  (check-cleanup 2))

(define (run-cancellation [next : Scenario]) : unit
  (reset! next)
  (match (resolve-one 1000)
    [(Positive _) unit]
    [_ (io.panic "successful cancellation trace baseline")])
  (let
    [end : i64 (+ events 1)]
    (for [transition (iterator.range 1 end)]
      (reset! next)
      (set! cancel-at transition)
      (expect-failure (resolve-one 1000) (Canceled))
      (check-cleanup opens))))

(define (meter-dispatch
  [ctx : i64]
  [req : net.NetRequest]
  [buffer : byte_buf.ByteBuf]) : net.NetReply
  (check-callback-arena)
  (let
    [before (profile.alloc-live)]
    [reply (dispatch ctx req buffer)]
    (+= callback-bytes (- (profile.alloc-live) before))
    (when
      (and cancel-stream? (= req.operation (Create)) (= req.kind (Stream)))
      (set! canceled? true)
      (return (net.NetReply (PendingConnect active) reply.buffer reply.calls)))
    reply))

(define (tcp-miss-allocations) : unit
  (match (names.parse "a.test.")
    [(DnsNameOk name)
      (match (config.parse-linux
        (byte_buf.str-as-bytes "")
        (byte_buf.str-as-bytes "nameserver 192.0.2.53"))
        [(ResolverConfigOk snapshot)
          (set! callback-arena (arena.tl_arena_current))
          (for [pass (iterator.range 0 64)]
            (reset! (TcpEof))
            (set! cancel-stream? (= (% pass 2) 1))
            (set! callback-bytes 0)
            (let
              [before (profile.alloc-live)]
              [answer
                (query.resolve
                  (& name)
                  1
                  (& snapshot)
                  1000
                  (query.Capabilities
                    (net.NetAdapter 0 now-ms meter-dispatch)
                    fresh-id
                    canceled))]
              (expect-failure
                answer
                (if cancel-stream?
                  (Canceled)
                  (MalformedResponse)))
              (check-cleanup
                (if cancel-stream?
                  2
                  4))
              (expect
                (= (- (profile.alloc-live) before) callback-bytes)
                "TCP miss releases all exchange storage")))
          (set! cancel-stream? false)
          (set! callback-arena 0)]
        [_ (io.panic "fixture snapshot")])]
    [_ (io.panic "fixture name")]))

(cfg compile-profile (import compiler_allocation_profile as ledger))

(cfg
  compile-profile
  (define pool-before : i64
    0))

(cfg
  compile-profile
  (define (pool-bump-bytes) : i64
    (ledger.compiler-allocation-profile-arena-bump-bytes
      (net.transfer-pool-profile-root))))

(define (keep-across-exchanges) : unit
  (match (names.parse "a.test.")
    [(DnsNameOk name)
      (match (config.parse-linux
        (byte_buf.str-as-bytes "")
        (byte_buf.str-as-bytes "nameserver 192.0.2.53"))
        [(ResolverConfigOk snapshot)
          (cfg compile-profile (set! pool-before (pool-bump-bytes)))
          (set! retain-on-connect? true)
          (for [pass (iterator.range 0 34)]
            (reset! (Address))
            (when (> pass 0) (set! check-next-checkout? true))
            (check-positive
              (query.resolve
                (& name)
                1
                (& snapshot)
                1000
                (query.Capabilities
                  (net.NetAdapter 0 now-ms retaining-dispatch)
                  fresh-id
                  canceled))
              60
              0
              (Udp)
              true)
            (check-cleanup 1)
            (cfg
              compile-profile
              (let
                [used (pool-bump-bytes)]
                (if (= pass 1)
                  (expect
                    (>= (- used pool-before) net.datagram-max)
                    "replacement checkout has its own backing")
                  (expect
                    (= used pool-before)
                    "steady checkouts reuse the permanent pool"))
                (set! pool-before used)))
            (expect
              (and checked-replacement? (not check-next-checkout?))
              "buffer was delivered")
            (expect
              (= (byte_buf.ref (& kept) 0) 73)
              "adapter keeps original beyond close"))]
        [_ (io.panic "fixture snapshot")])]
    [_ (io.panic "fixture name")]))

(define (replace-on-close
  [ctx : i64]
  [req : net.NetRequest]
  [buffer : byte_buf.ByteBuf]) : net.NetReply
  (let
    [reply (dispatch ctx req buffer)]
    (if (= req.operation (Close))
      (net.NetReply reply.step (net.empty-payload) reply.calls)
      reply)))

(define (exhaust-replaced-buffers) : unit
  (match (names.parse "a.test.")
    [(DnsNameOk name)
      (match (config.parse-linux
        (byte_buf.str-as-bytes "")
        (byte_buf.str-as-bytes "nameserver 192.0.2.53"))
        [(ResolverConfigOk snapshot)
          (let
            [exhaustions : i64 0]
            (for [_i (iterator.range 0 (+ net.transfer-limit 4))]
              (reset! (Address))
              (match (query.resolve
                (& name)
                1
                (& snapshot)
                1000
                (query.Capabilities
                  (net.NetAdapter 0 now-ms replace-on-close)
                  fresh-id
                  canceled))
                [(Positive _)
                  (expect (= exhaustions 0) "permanent slots stay charged")]
                [(QueryFailed error)
                  (match error.socket-failure
                    [(SocketError cause)
                      (expect
                        (= cause.kind (ResourceExhausted))
                        "bounded pool exhaustion")]
                    [_ (io.panic "lost pool exhaustion")])
                  (cfg
                    compile-profile
                    (if (= exhaustions 0)
                      (set! pool-before (pool-bump-bytes))
                      (expect
                        (= (pool-bump-bytes) pool-before)
                        "exhausted pool stays flat")))
                  (+= exhaustions 1)]
                [_ (io.panic "unexpected DNS result")])
              (check-cleanup opens))
            (expect
              (>= exhaustions 4)
              "replacing every buffer reaches the bound"))]
        [_ (io.panic "fixture snapshot")])]
    [_ (io.panic "fixture name")]))

(define (main) : i64
  (cfg compile-profile (tcp-miss-allocations))
  (keep-across-exchanges)
  (run-basic)
  (run-transport)
  (run-answers)
  (run-endpoints)
  (run-limits)
  (run-cancellation (Cancel))
  (run-cancellation (Downgrade))
  (run-cancellation (TcpFallback))
  (run-cancellation (CnameFollow))
  (exhaust-replaced-buffers)
  42)