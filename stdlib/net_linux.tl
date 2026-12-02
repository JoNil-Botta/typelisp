;# Linux x86-64 TCP and UDP capability for stdlib.net. Keep the adapter and sockets
;# in the arena in which the adapter was allocated. Duplicates share kernel
;# connection, queue and option state, and have independent close obligations.
;#
;# Pass (net_linux.adapter) to a TCP or UDP constructor with one concrete endpoint.
;# Binding port zero selects an ephemeral port, available via net.udp-local-address!.
;# A UDP data attempt queries the live peer and then makes one transfer syscall.
(import stdlib.net)
(import stdlib.net_linux_sys as sys)
(import stdlib.byte_buf)
(import stdlib.time)

;: Monotonic milliseconds, or a negative value when the native clock is unavailable.
(define (now-ms [_context : i64]) : i64
  (time.ms-or (time.monotonic-ms) -1))

;: Each slot holds its generation/lifecycle, fd, family generation-tagged lease and socket kind.
;: Relative to generation * 8, lifecycle is free (0), reserved (1), live (2)
;: or revoked (4). Only publication and close change it. The lease starts at
;: base + 2. A claim adds 1 by CAS, and the sole revoker adds 2 unconditionally.
;: Whichever participant reaches base + 4 owns cleanup and frees the slot last.
(unsafe
  (define (publish
    [backend : sys.Host]
    [table : (MutPtr i64)]
    [fd : i64]
    [family : i64]
    [kind : net.SocketKind]) : net.NetStep
    (let
      [i : i64 0]
      (while (< i 256)
        (let
          [slot
            (unsafe
              (ptr-offset table (* i 5)))]
          [old
            (unsafe
              (atomic-load slot))]
          (when
            (and
              (= (% old 8) 0)
              (< (/ old 8) 36028797018963966)
              (=
                (unsafe
                  (atomic-cas! slot old (+ old 1)))
                old))
            (unsafe
              (atomic-store! (ptr-offset slot 1) fd))
            (unsafe
              (atomic-store! (ptr-offset slot 2) family))
            (unsafe
              (atomic-store! (ptr-offset slot 3) (+ old 10)))
            (unsafe
              (atomic-store! (ptr-offset slot 4) (net.kind-code kind)))
            (unsafe
              (atomic-store! slot (+ old 10)))
            (return (net.Created (+ (* (+ (/ old 8) 1) 256) i)))))
        (+= i 1))
      (unsafe
        (sys.close-fd backend fd))
      (Failed (net.error (ResourceExhausted))))))

;: Report an unsupported socket kind or adapter context without a host call.
(define (unsupported
  [_context : i64]
  [_req : net.NetRequest]
  [buffer : byte_buf.ByteBuf]) : net.NetReply
  (net.NetReply (Failed (net.error (UnsupportedCapability))) buffer 0))

;: Each phase consumes exactly one host call under the original limits.
(defenum SetupPhase
  (V6Only)
  (SetAddress)
  (StartListening)
  (WaitConnect)
  (CheckConnect))

;: The construction owns the fd until setup succeeds. An outstanding connect
;: is never reissued. A write/error wake permits a consuming SO_ERROR query.
(unsafe
  (define (configure
    [backend : sys.Host]
    [fd : i64]
    [family : i64]
    [req : net.NetRequest]
    [calls : (&mut i64)]) : net.NetStep
    (let
      [clock (net.NetAdapter 0 backend.clock unsupported)]
      [phase : SetupPhase
        (if (= family 6)
          (V6Only)
          (SetAddress))]
      [stream? (= (net.kind-code req.kind) 1)]
      (set! req.option (TakeError))
      (while true
        (match (net.stop-reason
          clock
          req.limits
          (- req.limits.work (deref calls)))
          [(Err failure) (return (net.Failed failure))]
          [_ unit])
        (let
          [ms : i64 0]
          (match phase
            [(WaitConnect)
              (match (net.wait-slice clock req.limits)
                [(SliceError failure) (return (net.Failed failure))]
                [(SliceMs value) (set! ms value)])]
            [_ unit])
          (set! (deref calls) (+ (deref calls) 1))
          (match phase
            [(V6Only)
              (let
                [step
                  (unsafe
                    (sys.set-int backend fd sys.ipproto-ipv6 sys.ipv6-v6only 1))]
                (match step
                  [(Complete) (set! phase (SetAddress))]
                  [_ (return step)]))]
            [(SetAddress)
              (let
                [raw
                  (unsafe
                    (sys.address-result backend fd req.address (not stream?)))]
                (cond
                  [(and stream? (sys.connect-pending-result? raw))
                    (set! phase (WaitConnect))]
                  [(< raw 0) (return (sys.failed-result raw))]
                  [(and (= raw 0) (= (net.kind-code req.kind) 2))
                    (set! phase (StartListening))]
                  [else (return (sys.result-step raw))]))]
            [(StartListening)
              (return
                (unsafe
                  (sys.listen backend fd)))]
            [(WaitConnect)
              (let
                [step
                  (unsafe
                    (sys.wait-one backend fd ms false))]
                (match step
                  [(Complete) (set! phase (CheckConnect))]
                  [(or (Interrupt) (Blocked)) unit]
                  [_ (return step)]))]
            [(CheckConnect)
              (let
                [step
                  (unsafe
                    (sys.option backend fd family req false))]
                (match step
                  [(PendingError failure)
                    (cond
                      [(match failure.kind
                          [(AlreadyConnected) true]
                          [_ false])
                        (return (net.Complete))]
                      [(sys.pending-connect? failure.code)
                        (set! phase (WaitConnect))]
                      [else (return (net.Failed failure))])]
                  [(Interrupt) unit]
                  [(Blocked) (set! phase (WaitConnect))]
                  [_ (return step)]))])))
      (sys.corrupt))))

;: Roll back every unpublished descriptor once, outside the operation budget.
(unsafe
  (define (create
    [backend : sys.Host]
    [table : (MutPtr i64)]
    [req : net.NetRequest]
    [buffer : byte_buf.ByteBuf]) : net.NetReply
    (let
      [family (net.address-family req.address)]
      [calls : i64 1]
      (match (net.validate-address req.address)
        [(Err failure) (return (net.NetReply (Failed failure) buffer 0))]
        [_ unit])
      (let
        [fd
          (unsafe
            (sys.open-socket backend family req.kind))]
        (when
          (or (< fd 0) (> fd 2147483647))
          (return (net.NetReply (sys.descriptor-error fd) buffer calls)))
        (let
          [reply
            (unsafe
              (configure backend fd family req (&mut calls)))]
          (match reply
            [(Complete)
              (net.NetReply
                (unsafe
                  (publish backend table fd family req.kind))
                buffer
                calls)]
            [_
              (unsafe
                (sys.close-fd backend fd))
              (net.NetReply reply buffer calls)]))))))

;: Dispatch an already validated request while the generation holds the descriptor.
(unsafe
  (define (live-operation
    [backend : sys.Host]
    [table : (MutPtr i64)]
    [fd : i64]
    [family : i64]
    [req : net.NetRequest]
    [buffer : (&mut buf byte_buf.ByteBuf)]) : net.NetStep
    (match req.operation
      [(Duplicate)
        (let
          [other
            (unsafe
              (sys.dup-fd backend fd))]
          (cond
            [(< other 0) (sys.descriptor-error other)]
            [(or (= other fd) (> other 2147483647)) (sys.corrupt)]
            [else
              (unsafe
                (publish backend table other family req.kind))]))]
      [(Accept)
        (let
          [reply
            (unsafe
              (sys.accept-child backend fd family))]
          (match reply
            [(Accepted child peer)
              (let
                [reply
                  (unsafe
                    (publish backend table child family (net.Stream)))]
                (match reply
                  [(Created token) (Accepted token peer)]
                  [_ reply]))]
            [_ reply]))]
      [(or (Read) (Write) (Peek))
        (unsafe
          (sys.stream-transfer backend fd req.operation buffer))]
      [(ShutdownOp)
        (unsafe
          (sys.shutdown backend fd req.shutdown))]
      [(LocalAddress)
        (unsafe
          (sys.query backend fd family false))]
      [(PeerAddress)
        (unsafe
          (sys.query backend fd family true))]
      [(Preflight)
        (let
          [peer-step
            (unsafe
              (sys.query backend fd family true))]
          (match peer-step
            [(Endpoint _)
              (if (= req.value 1)
                (Complete)
                (Failed (net.error (AlreadyConnected))))]
            [(Failed failure)
              (if (and (= req.value 0) (= failure.code 107))
                (Complete)
                (Failed failure))]
            [_ peer-step]))]
      [(ConnectDatagram)
        (unsafe
          (sys.result-step (sys.address-result backend fd req.address false)))]
      [(or (Send) (SendTo) (Receive) (ReceiveFrom) (PeekFrom) (PeekDatagram))
        (unsafe
          (sys.transfer backend fd family req buffer))]
      [(WaitRead)
        (unsafe
          (sys.wait-one backend fd req.value true))]
      [(WaitWrite)
        (unsafe
          (sys.wait-one backend fd req.value false))]
      [(GetOption)
        (unsafe
          (sys.option backend fd family req false))]
      [(SetOption)
        (unsafe
          (sys.option backend fd family req true))]
      [_ (Failed (net.error (UnsupportedCapability)))])))

;: The slot is exclusively claimed. Poison it before close, then make it
;: available under a fresh generation even when close reports EINTR.
(unsafe
  (define (release-fd [backend : sys.Host] [slot : (MutPtr i64)] [base : i64]) : net.NetStep
    (let
      [fd
        (unsafe
          (atomic-load (ptr-offset slot 1)))]
      (unsafe
        (atomic-store! (ptr-offset slot 1) -1))
      (let
        [result
          (if (< fd 0)
            -9
            (unsafe
              (sys.close-fd backend fd)))]
        (unsafe
          (atomic-store! slot base))
        (sys.result-step result)))))

;: Release an acquired lease. A revoker that observed it busy left the fd to us.
(unsafe
  (define (release-claim
    [backend : sys.Host]
    [slot : (MutPtr i64)]
    [base : i64]) : unit
    (when
      (=
        (unsafe
          (atomic-fetch-add! (ptr-offset slot 3) -1))
        (+ base 5))
      (let
        [_closed
          (unsafe
            (release-fd backend slot base))]
        unit))))

;: Only the successful revoker performs this handoff. Its reference keeps
;: the slot out of the free list until it marks the generation's lease.
(unsafe
  (define (finish-close
    [backend : sys.Host]
    [slot : (MutPtr i64)]
    [base : i64]
    [buffer : byte_buf.ByteBuf]) : net.NetReply
    (unless
      (=
        (unsafe
          (atomic-fetch-add! (ptr-offset slot 3) 2))
        (+ base 2))
      (return (net.NetReply (Complete) buffer 0)))
    (let
      [calls : i64
        (if (<
          (unsafe
            (atomic-load (ptr-offset slot 1)))
          0)
          0
          1)]
      (net.NetReply
        (unsafe
          (release-fd backend slot base))
        buffer
        calls))))

;: Revocation cannot race a claim on the lifecycle word. The lease handoff
;: then takes one atomic step even if a claimant has paused before validation.
(unsafe
  (define (close-token
    [backend : sys.Host]
    [slot : (MutPtr i64)]
    [base : i64]
    [buffer : byte_buf.ByteBuf]) : net.NetReply
    (let
      [live (+ base 2)]
      (unless
        (=
          (unsafe
            (atomic-cas! slot live (+ base 4)))
          live)
        (return (net.NetReply (Failed (net.error (Closed))) buffer 0)))
      (unsafe
        (finish-close backend slot base buffer)))))

;: Validate direct capability requests as well as requests from the public socket wrappers.
(define (validate-operation
  [req : net.NetRequest]
  [family : i64]
  [length : i64]) : net.NetStatus
  (when
    (and
      (net.one-data-call? req.operation)
      (>
        length
        (if (= (net.kind-code req.kind) 3)
          net.datagram-max
          net.stream-transfer-max)))
    (return (net.Err (net.error (InvalidRange)))))
  (unless
    (match req.operation
      [(or (Read) (Peek) (Write) (ShutdownOp)) (= (net.kind-code req.kind) 1)]
      [(Accept) (= (net.kind-code req.kind) 2)]
      [(PeerAddress) (!= (net.kind-code req.kind) 2)]
      [(or (SendTo) (ConnectDatagram) (Preflight) (Send) (Receive) (ReceiveFrom)
           (PeekFrom) (PeekDatagram))
        (= (net.kind-code req.kind) 3)]
      [_ true])
    (return (net.Err (net.error (UnsupportedCapability)))))
  (match req.operation
    [(or (SendTo) (ConnectDatagram))
      (if (= family (net.address-family req.address))
        (net.validate-address req.address)
        (Err (net.error (UnsupportedAddressFamily))))]
    [(Preflight)
      (if (or (= req.value 0) (= req.value 1))
        (Ok)
        (Err (net.error (InvalidRange))))]
    [(or (WaitRead) (WaitWrite))
      (if (and (> req.value 0) (<= req.value 100))
        (Ok)
        (Err (net.error (InvalidRange))))]
    [(GetOption) (net.option-valid req.kind family req.option req.value false)]
    [(SetOption) (net.option-valid req.kind family req.option req.value true)]
    [(or (Accept) (Read) (Peek) (Write) (ShutdownOp) (Duplicate) (LocalAddress)
         (PeerAddress) (Send) (Receive) (ReceiveFrom) (PeekFrom) (PeekDatagram))
      (Ok)]
    [_ (Err (net.error (UnsupportedCapability)))]))

;: Claim the generation while accessing any native state. Callbacks run before the claim.
(unsafe
  (define (dispatch
    [backend : sys.Host]
    [table : (MutPtr i64)]
    [ctx : i64]
    [req : net.NetRequest]
    [buffer : byte_buf.ByteBuf]) : net.NetReply
    (when (!= ctx 0) (return (unsupported ctx req buffer)))
    (unless
      (match req.operation
        [(Close) true]
        [_ false])
      (when
        (or
          (not (net.limits-valid? req.limits))
          (not (net.range-valid? (array-length buffer.slots) 0 buffer.len)))
        (return (net.NetReply (Failed (net.error (InvalidRange))) buffer 0)))
      (match (net.stop-reason
        (net.NetAdapter 0 backend.clock unsupported)
        req.limits
        req.limits.work)
        [(Err failure) (return (net.NetReply (Failed failure) buffer 0))]
        [_ unit]))
    (match req.operation
      [(or (WaitRead) (WaitWrite))
        (when
          (or (< req.value 1) (> req.value 100))
          (return (net.NetReply (Failed (net.error (InvalidRange))) buffer 0)))
        (match (net.wait-slice
          (net.NetAdapter 0 backend.clock unsupported)
          req.limits)
          [(SliceError failure)
            (return (net.NetReply (Failed failure) buffer 0))]
          [(SliceMs remaining)
            (when (< remaining req.value) (set! req.value remaining))])]
      [(Create)
        (return
          (unsafe
            (create backend table req buffer)))]
      [_ unit])
    (when
      (< req.token 256)
      (return (net.NetReply (Failed (net.error (Closed))) buffer 0)))
    (let
      [slot
        (unsafe
          (ptr-offset table (* (% req.token 256) 5)))]
      [base (* (/ req.token 256) 8)]
      [live (+ base 2)]
      [busy (+ base 3)]
      (unless
        (and
          (=
            (unsafe
              (atomic-load slot))
            live)
          (=
            (unsafe
              (atomic-load (ptr-offset slot 4)))
            (net.kind-code req.kind)))
        (return (net.NetReply (Failed (net.error (Closed))) buffer 0)))
      (match req.operation
        [(Close)
          (return
            (unsafe
              (close-token backend slot base buffer)))]
        [_ unit])
      (let
        [seen
          (unsafe
            (atomic-cas! (ptr-offset slot 3) live busy))]
        [published?
          (=
            (unsafe
              (atomic-load slot))
            live)]
        (unless
          (and (= seen live) published?)
          (when
            (= seen live)
            (unsafe
              (release-claim backend slot base)))
          (return
            (net.NetReply
              (Failed
                (net.error
                  (if (and (= seen busy) published?)
                    (Busy)
                    (Closed))))
              buffer
              0))))
      (let
        [fd
          (unsafe
            (atomic-load (ptr-offset slot 1)))]
        [family
          (unsafe
            (atomic-load (ptr-offset slot 2)))]
        [valid
          (if (< fd 0)
            (net.Err (net.error (Closed)))
            (validate-operation req family buffer.len))]
        [step : net.NetStep
          (match valid
            [(Err failure) (net.Failed failure)]
            [(Ok)
              (unsafe
                (live-operation backend table fd family req (&mut buffer)))])]
        ;; EBADF or POLLNVAL means the kernel no longer owns this number for us.
        (match step
          [(Failed failure)
            (when
              (= failure.code 9)
              (unsafe
                (atomic-store! (ptr-offset slot 1) -1)))]
          [_ unit])
        (unsafe
          (release-claim backend slot base))
        (net.NetReply
          step
          buffer
          (if (net.status-ok? valid)
            1
            0))))))

;: Construct a Linux socket capability with capacity for 256 simultaneous owners.
(unsafe
  (define (adapter-with-host [backend : sys.Host]) : net.NetAdapter
    (let
      [host-words (/ (+ (comptime (size-of (type sys.Host))) 7) 8)]
      [storage : (__tl_dyn-array i64) (__tl_make-array i64 (+ 1280 host-words))]
      [table
        (unsafe
          (__tl_array-data storage))]
      (unsafe
        (ptr-write!
          (ptr-cast (ptr-offset table 1280) : (MutPtr sys.Host))
          backend))
      (net.NetAdapter
        0
        backend.clock
        (lambda ([ctx : i64] [req : net.NetRequest] [buffer : byte_buf.ByteBuf]) : net.NetReply
          (unsafe
            (dispatch
              (ptr-read (ptr-cast (ptr-offset table 1280) : (Ptr sys.Host)))
              table
              ctx
              req
              buffer)))))))

;: Linux x86-64 TCP and UDP factory. Each adapter supports 256 simultaneous descriptor owners.
(define (adapter) : net.NetAdapter
  (unsafe
    (adapter-with-host (sys.Host (sys.Kernel) now-ms))))