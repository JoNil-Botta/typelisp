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
(import stdlib.local_ipc_slots as slots)

;: Monotonic milliseconds, or a negative value when the native clock is unavailable.
(define (now-ms [_context : i64]) : i64
  (time.ms-or (time.monotonic-ms) -1))

;: Net payload words follow the shared lifecycle and poison header.
(define word-family : i64
  1)

;: Portable socket kind checked before acquire and close.
(define word-kind : i64
  2)

;: Publish only after all resource fields are initialized.
(unsafe
  (define (publish
    [backend : sys.Host]
    [table : (& slots.SlotTable)]
    [fd : i64]
    [family : i64]
    [kind : net.SocketKind]) : net.NetStep
    (let
      [slot
        (unsafe
          (slots.slot-reserve! table))]
      (when
        (>= slot 0)
        (unsafe
          (slots.slot-set! table slot sys.word-fd fd))
        (unsafe
          (slots.slot-set! table slot word-family family))
        (unsafe
          (slots.slot-set! table slot word-kind (net.kind-code kind)))
        (let
          [token
            (unsafe
              (slots.slot-publish! table slot))]
          (when (>= token 0) (return (net.Created token)))))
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
                    (if (sys.pending-connect? failure.code)
                      (set! phase (WaitConnect))
                      (return step))]
                  [(Interrupt) unit]
                  [(Blocked) (set! phase (WaitConnect))]
                  [_ (return step)]))])))
      (sys.corrupt))))

;: Only EBADF from a descriptor operation (including POLLNVAL) loses the fd.
;: A stored SO_ERROR is a PendingError and still requires cleanup.
(define (lost-fd? [step : net.NetStep]) : bool
  (match step
    [(Failed failure)
      (and
        (= failure.code sys.ebadf)
        (match failure.domain
          [(LinuxErrno) true]
          [_ false]))]
    [_ false]))

;: Roll back every unpublished descriptor once, outside the operation budget.
(unsafe
  (define (create
    [backend : sys.Host]
    [table : (& slots.SlotTable)]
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
          (not (sys.valid-fd? fd))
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
              (unless
                (lost-fd? reply)
                (let
                  [_closed
                    (unsafe
                      (sys.close-fd backend fd))]
                  unit))
              (net.NetReply
                (match reply
                  [(PendingError failure) (net.Failed failure)]
                  [_ reply])
                buffer
                calls)]))))))

;: Dispatch an already validated request while the generation holds the descriptor.
(unsafe
  (define (live-operation
    [backend : sys.Host]
    [table : (& slots.SlotTable)]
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
            [(or (= other fd) (not (sys.valid-fd? other))) (sys.corrupt)]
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

;: Finish revocation now or hand cleanup to the last active operation.
(unsafe
  (define (close-token
    [backend : sys.Host]
    [table : (& slots.SlotTable)]
    [token : i64]
    [buffer : byte_buf.ByteBuf]) : net.NetReply
    (let
      [claim
        (unsafe
          (slots.token-close! table token))]
      (cond
        [(= claim slots.close-stale)
          (net.NetReply (Failed (net.error (Closed))) buffer 0)]
        [(= claim slots.close-deferred) (net.NetReply (Complete) buffer 0)]
        [else
          (let
            [lost?
              (=
                (unsafe
                  (slots.slot-poison table claim))
                slots.poison-lost)]
            [raw
              (unsafe
                (sys.close-slot! backend table claim))]
            (net.NetReply
              (if (= raw 0)
                (Complete)
                (sys.failed-result raw))
              buffer
              (if lost?
                0
                1)))]))))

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
    [table : (& slots.SlotTable)]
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
      (< (slots.token-word req.token) 0)
      (return (net.NetReply (Failed (net.error (Closed))) buffer 0)))
    (let
      [slot (slots.token-slot req.token)]
      ;; Payload is atomic. If the slot is recycled after this check, the
      ;; generation CAS in acquire or close rejects the old token.
      (unless
        (and
          (=
            (slots.generation-phase
              (unsafe
                (slots.slot-state table slot)))
            (slots.token-word req.token))
          (=
            (unsafe
              (slots.slot-get table slot word-kind))
            (net.kind-code req.kind)))
        (return (net.NetReply (Failed (net.error (Closed))) buffer 0)))
      (match req.operation
        [(Close)
          (return
            (unsafe
              (close-token backend table req.token buffer)))]
        [_ unit])
      (let
        [claim
          (unsafe
            (slots.lease-acquire table req.token true))]
        (when
          (< claim 0)
          (when
            (= claim slots.lease-claimed)
            (let
              [_closed
                (unsafe
                  (sys.close-slot! backend table slot))]
              unit))
          (return
            (net.NetReply
              (Failed
                (net.error
                  (if (= claim slots.lease-busy)
                    (Busy)
                    (Closed))))
              buffer
              0))))
      (let
        [fd
          (unsafe
            (slots.slot-get table slot sys.word-fd))]
        [family
          (unsafe
            (slots.slot-get table slot word-family))]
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
        (when
          (lost-fd? step)
          (unsafe
            (slots.slot-poison! table slot slots.poison-lost)))
        (when
          (unsafe
            (slots.lease-release! table slot))
          (let
            [_closed
              (unsafe
                (sys.close-slot! backend table slot))]
            unit))
        (net.NetReply
          step
          buffer
          (if (net.status-ok? valid)
            1
            0))))))

;: Adapter storage lives in the same arena as the dispatch closure.
(defstruct AdapterState
  (backend sys.Host)
  (table slots.SlotTable))

;: Construct an independent table with 256 simultaneous owners.
(unsafe
  (define (adapter-with-host [backend : sys.Host]) : net.NetAdapter
    (let
      [storage (__tl_make-array (AdapterState backend (slots.make-table 3)))]
      [state
        (unsafe
          (__tl_array-data storage))]
      (net.NetAdapter
        0
        backend.clock
        (lambda ([ctx : i64] [req : net.NetRequest] [buffer : byte_buf.ByteBuf]) : net.NetReply
          (let
            [adapter
              (unsafe
                (ptr-read state))]
            (unsafe
              (dispatch adapter.backend (& adapter.table) ctx req buffer))))))))

;: Linux x86-64 TCP and UDP factory. Each adapter supports 256 simultaneous descriptor owners.
(define (adapter) : net.NetAdapter
  (unsafe
    (adapter-with-host (sys.Host (sys.Kernel) now-ms))))