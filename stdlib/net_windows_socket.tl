;# Windows x64 socket ownership, sockaddr, error and readiness boundary.
(cfg windows (import stdlib.arena))
(import stdlib.net)
(import stdlib.net.ip)
(cfg windows (import stdlib.net_windows_winsock as ws))
(import stdlib.iterator)

;: Full aligned sockaddr_in6 scratch. sockaddr_in uses its first 16 bytes.
(defstruct Name
  (family u16)
  (port (Array u8 2))
  (body (Array u8 20))
  (scope u32))

;: Fresh zeroed name storage for each value-result call.
(define (blank-name) : Name
  (Name 0 (make-array u8 2) (make-array u8 20) 0))

;: Native signed address length for a validated IPv4 or IPv6 family.
(define (name-size [family : i64]) : i32
  (if (= family 4)
    16
    28))

;: Place a checked portable endpoint into the native prefix for its family.
(define (encode [address : net.SocketAddr]) : Name
  (let
    [name : Name (blank-name)]
    [port : i64 (net.socket-addr-port address)]
    (set! (array-ref name.port 0) (cast (shr port 8) : u8))
    (set! (array-ref name.port 1) (cast port : u8))
    (match address
      [(V4 endpoint)
        (set! name.family 2)
        (for [i (iterator.range 0 4)]
          (set! (array-ref name.body i) (array-ref endpoint.address.octets i)))]
      [(V6 endpoint)
        (set! name.family 23)
        (set! name.scope (cast endpoint.scope-id : u32))
        (for [i (iterator.range 0 16)]
          (set!
            (array-ref name.body (+ i 4))
            (array-ref endpoint.address.octets i)))])
    name))

;: Publish a name only after checking family, exact length and IPv6 flowinfo.
(define (decode [name : Name] [length : i32] [family : i64]) : net.SocketAddrResult
  (let
    [port : i64
      (+
        (shl (cast (array-ref name.port 0) : i64) 8)
        (cast (array-ref name.port 1) : i64))]
    (cond
      [(and (= family 4) (= name.family 2) (= length 16))
        (let
          [octets : (Array u8 4) (make-array u8 4)]
          (for [i (iterator.range 0 4)]
            (set! (array-ref octets i) (array-ref name.body i)))
          (net.socket-addr-v4 (ip.Ipv4Addr octets) port))]
      [(and
          (= family 6)
          (= name.family 23)
          (= length 28)
          (= (array-ref name.body 0) 0)
          (= (array-ref name.body 1) 0)
          (= (array-ref name.body 2) 0)
          (= (array-ref name.body 3) 0))
        (let
          [octets : (Array u8 16) (make-array u8 16)]
          (for [i (iterator.range 0 16)]
            (set! (array-ref octets i) (array-ref name.body (+ 4 i))))
          (net.socket-addr-v6 (ip.Ipv6Addr octets) port (cast name.scope : i64)))]
      [else (net.AddressError (net.error (net.AdapterCorrupt)))])))

;: Map the native error and preserve its unsigned 32-bit diagnostic code.
(define (wsa-error [code : i32]) : net.NetError
  (let
    [kind : net.NetErrorKind
      (cond
        [(or (= code 10035) (= code 10036) (= code 10037)) (net.WouldBlock)]
        [(= code 10004) (net.Interrupted)]
        [(= code 10013) (net.PermissionDenied)]
        [(= code 10040) (net.MessageTooLarge)]
        [(= code 10047) (net.UnsupportedAddressFamily)]
        [(= code 10048) (net.AddressInUse)]
        [(= code 10049) (net.AddressNotAvailable)]
        [(or (= code 10051) (= code 10065)) (net.NetworkUnreachable)]
        [(or (= code 10053) (= code 10054)) (net.ConnectionReset)]
        [(= code 10058) (net.BrokenPipe)]
        [(or (= code 10024) (= code 10055) (= code 10067))
          (net.ResourceExhausted)]
        [(= code 10056) (net.AlreadyConnected)]
        [(= code 10057) (net.NotConnected)]
        [(= code 10060) (net.TimedOut)]
        [(= code 10061) (net.ConnectionRefused)]
        [(or (= code 10050) (= code 10091) (= code 10092) (= code 10093))
          (net.Unavailable)]
        [else (net.HostFailure)])]
    (net.NetError kind (net.WindowsWsa) (cast (cast code : u32) : i64))))

;: Expose retryable native returns to the shared finite-work loop.
(define (failed [code : i32]) : net.NetStep
  (cond
    [(= code 10035) (net.Blocked)]
    [(= code 10004) (net.Interrupt)]
    [else (net.Failed (wsa-error code))]))

;: A native result contradicted the documented ABI.
(define (corrupt) : net.NetStep
  (net.Failed (net.error (net.AdapterCorrupt))))

(cfg
  windows
  (unsafe
    (define (status [table : ws.WinsockTable] [rc : i32]) : net.NetStep
      (cond
        [(= rc -1)
          (failed
            (unsafe
              (table.last-error)))]
        [(= rc 0) (net.Complete)]
        [else (corrupt)]))))

;: Each requested set can return zero or one matching descriptor. Winsock
;: counts memberships, including a descriptor present in both sets.
(define (ready-result
  [rc : i32]
  [count : u32]
  [member : u64]
  [exceptions : u32]
  [exception-member : u64]
  [socket : u64]) : net.NetStep
  (cond
    [(or
        (> count 1)
        (> exceptions 1)
        (and (= count 1) (!= member socket))
        (and (= exceptions 1) (!= exception-member socket))
        (!= rc (cast (+ count exceptions) : i32)))
      (corrupt)]
    [(= rc 0) (net.Blocked)]
    [else (net.Complete)]))

(cfg
  windows
  (unsafe
    (define (wait-one
      [table : ws.WinsockTable]
      [socket : u64]
      [read? : bool]
      [exception? : bool]
      [ms : i64]) : net.NetStep
      (when
        (or (< ms 1) (> ms 100))
        (return (net.Failed (net.error (net.InvalidRange)))))
      (let
        [fds : ws.WinsockFdSet (ws.WinsockFdSet 1 0 (make-array u64 64))]
        [except-set : ws.WinsockFdSet
          (ws.WinsockFdSet
            (if exception?
              1
              0)
            0
            (make-array u64 64))]
        [timeout : ws.WinsockTimeval
          (ws.WinsockTimeval 0 (cast (* ms 1000) : i32))]
        [none : (MutPtr ws.WinsockFdSet) (ptr-null : (MutPtr ws.WinsockFdSet))]
        (set! (array-ref fds.sockets 0) socket)
        (when exception? (set! (array-ref except-set.sockets 0) socket))
        (let
          [p : (MutPtr ws.WinsockFdSet)
            (unsafe
              (ptr-addr-of fds))]
          [rc : i32
            (unsafe
              (table.select
                0
                (if read?
                  p
                  none)
                (if read?
                  none
                  p)
                (if exception?
                  (ptr-addr-of except-set)
                  none)
                (ptr-cast (ptr-addr-of timeout) : (Ptr ws.WinsockTimeval))))]
          (if (= rc -1)
            (failed
              (unsafe
                (table.last-error)))
            (ready-result
              rc
              fds.count
              (array-ref fds.sockets 0)
              except-set.count
              (array-ref except-set.sockets 0)
              socket)))))))

;: Each occupied slot holds one socket and one cleanup obligation. The tiny
;: independent arena keeps the lease Box valid even for direct adapter calls
;: made from a temporary caller arena. It is destroyed after WSACleanup.
(cfg
  windows
  (defstruct Slot
    (:opaque)
    (:cleanup cleanup-slot)
    (lifecycle i64)
    (claim i64)
    (socket u64)
    (refs (MutPtr i64))
    (family i64)
    (arena-handle i64)
    (owner ws.WinsockAcquireResult (:owned))))

;: Bound the number of live Windows socket owners and the token slot modulus.
(cfg
  windows
  (define (capacity) : i64
    256))

;: Keep the backing pointer private even though module globals are assignable.
(cfg
  windows
  (defstruct Registry
    (slots (MutPtr Slot) (:opaque))
    (counts (MutPtr i64) (:opaque))))

;: Each generation uses eight states. In the first word, base is free,
;: base+1 reserved, base+2 published, and base+4 revoked. The low two bits
;: of the generation encode socket kind. The separate claim word
;: starts at base+2. An exclusive operation adds one and the revoker adds
;: two. Whichever reaches base+4 performs cleanup before freeing the slot.
(cfg
  windows
  (define registry : Registry
    (let
      [words : (__tl_dyn-array u64)
        (__tl_make-array
          u64
          (* (capacity) (/ (+ (comptime (size-of (type Slot))) 7) 8)))]
      [counts : (__tl_dyn-array i64) (__tl_make-array i64 (* 3 (capacity)))]
      (unsafe
        (Registry
          (ptr-cast (__tl_array-data words) : (MutPtr Slot))
          (__tl_array-data counts))))))

;: The host could not establish the required socket capability.
(cfg
  windows
  (define (unavailable) : net.NetStep
    (net.Failed (net.error (net.Unavailable)))))

;: Preserve native error provenance across unpublished-owner cleanup.
(cfg
  windows
  (define (create-error [failure : ws.WinsockError]) : net.NetStep
    (match failure
      [(WinsockLoadUnavailable code)
        (net.Failed
          (net.NetError (net.Unavailable) (net.WindowsKernel) (cast code : i64)))]
      [(WinsockSocketCallFailed code)
        (net.Failed
          (if (or (= code 10022) (= code 10045))
            (net.NetError (net.Unavailable) (net.WindowsWsa) (cast code : i64))
            (wsa-error code)))]
      [(WinsockDuplicateCallFailed code) (net.Failed (wsa-error code))]
      [(WinsockStartupFailed code) (net.Failed (wsa-error code))]
      [(WinsockLeaseCapacityExceeded)
        (net.Failed (net.error (net.ResourceExhausted)))]
      [_ (unavailable)])))

;: Check the original cancellation probe, deadline and remaining setup budget.
(define (setup-limit
  [host : net.NetAdapter]
  [req : net.NetRequest]
  [calls : i64]) : net.NetStatus
  (net.stop-reason host req.limits (- req.limits.work calls)))

(cfg
  windows
  (unsafe
    (extern (handle-information [socket : u64] [flags : (MutPtr u32)]) : i32 (:symbol "GetHandleInformation"))))

;: Per-operation kernel boundary. Only the private unsafe dispatch can inject it.
(cfg
  windows
  (defenum HandleInformation
    (NativeHandleInformation)
    (InjectedHandleInformation (-> u64 (MutPtr u32) i32) (-> u32))))

;: Sample the last error before returning to setup or running rollback.
(cfg
  windows
  (unsafe
    (define (verify-noninheritance [kernel : HandleInformation] [socket : u64]) : net.NetStatus
      (let
        [flags : u32 0]
        [rc : i32
          (match kernel
            [(NativeHandleInformation)
              (unsafe
                (handle-information socket (ptr-addr-of flags)))]
            [(InjectedHandleInformation info _)
              (info
                socket
                (unsafe
                  (ptr-addr-of flags)))])]
        (cond
          [(= rc 0)
            (let
              [code : u32
                (match kernel
                  [(NativeHandleInformation) (ws.winsock-get-last-error)]
                  [(InjectedHandleInformation _ last-error) (last-error)])]
              (net.Err
                (net.NetError
                  (net.Unavailable)
                  (net.WindowsKernel)
                  (cast code : i64))))]
          [(!= (bit-and flags 1) 0) (net.Err (net.error (net.Unavailable)))]
          [else (net.Ok)])))))

;: Construction and close are terminal even when the host reports interruption.
(cfg
  windows
  (unsafe
    (define (terminal-status [table : ws.WinsockTable] [rc : i32]) : net.NetStep
      (cond
        [(= rc -1)
          (net.Failed
            (wsa-error
              (unsafe
                (table.last-error))))]
        [(= rc 0) (net.Complete)]
        [else (corrupt)]))))

(cfg
  windows
  (unsafe
    (define (close-socket [table : ws.WinsockTable] [socket : u64]) : net.NetStep
      (unsafe
        (terminal-status table (table.close socket))))))

;: Verify creation-time HANDLE_FLAG_INHERIT policy, then establish FIONBIO.
(cfg
  windows
  (unsafe
    (define (prepare-socket-with
      [host : net.NetAdapter]
      [kernel : HandleInformation]
      [table : ws.WinsockTable]
      [socket : u64]
      [req : net.NetRequest]
      [calls : (&mut i64)]) : net.NetStatus
      (try (setup-limit host req (deref calls)))
      (set! (deref calls) (+ (deref calls) 1))
      (try
        (unsafe
          (verify-noninheritance kernel socket)))
      (try (setup-limit host req (deref calls)))
      (set! (deref calls) (+ 1 (deref calls)))
      (let
        [one : u32 1]
        [rc : i32
          (unsafe
            (table.ioctl socket (cast 2147772030 : i32) (ptr-addr-of one)))]
        (cond
          [(= rc 0) (net.Ok)]
          [(= rc -1)
            (let
              [code : i32
                (unsafe
                  (table.last-error))]
              (net.Err
                (net.NetError
                  (net.Unavailable)
                  (net.WindowsWsa)
                  (cast (cast code : u32) : i64))))]
          [else (net.Err (net.error (net.AdapterCorrupt)))])))))

(cfg
  windows
  (unsafe
    (define (prepare-socket
      [host : net.NetAdapter]
      [table : ws.WinsockTable]
      [socket : u64]
      [req : net.NetRequest]
      [calls : (&mut i64)]) : net.NetStatus
      (unsafe
        (prepare-socket-with
          host
          (NativeHandleInformation)
          table
          socket
          req
          calls)))))

;: Each live kernel socket owns a count until its final release. These cells
;: outlive the creating slot, which can be reused while a duplicate is live.
;: The next two words track successfully shut down read and write halves.
(cfg
  windows
  (unsafe
    (define (claim-count) : (MutPtr i64)
      (for [i (iterator.range 0 (capacity))]
        (let
          [p : (MutPtr i64)
            (unsafe
              (ptr-offset registry.counts (* 3 i)))]
          (when
            (=
              (unsafe
                (atomic-cas! p 0 1))
              0)
            (unsafe
              (atomic-store! (ptr-offset p 1) 0)
              (atomic-store! (ptr-offset p 2) 0))
            (return p))))
      (ptr-null : (MutPtr i64)))))

(cfg
  windows
  (unsafe
    (define (release-socket
      [refs : (MutPtr i64)]
      [table : ws.WinsockTable]
      [socket : u64]) : net.NetStep
      (if (=
        (unsafe
          (atomic-fetch-add! refs -1))
        1)
        (unsafe
          (close-socket table socket))
        (net.Complete)))))

;: Publish one independently leased handle into a free generation-checked slot.
(cfg
  windows
  (unsafe
    (define (publish
      [refs : (MutPtr i64)]
      [socket : u64]
      [family : i64]
      [kind : i64]
      [lease : ws.WinsockLease]
      [home : i64]
      [table : ws.WinsockTable]) : net.NetStep
      (let
        [i : i64 0]
        (while (< i (capacity))
          (let
            [p : (MutPtr Slot)
              (unsafe
                (ptr-offset registry.slots i))]
            [state
              (unsafe
                (ptr-cast p : (MutPtr i64)))]
            [old
              (unsafe
                (atomic-load state))]
            (when
              (and
                (= (% old 8) 0)
                (< (/ old 8) (- (/ 9223372036854775807 (capacity)) 7))
                (=
                  (unsafe
                    (atomic-cas! state old (+ old 1)))
                  old))
              (let
                [generation (+ (* (+ (/ old 32) 1) 4) kind)]
                [live (+ (* generation 8) 2)]
                (unsafe
                  (set! (deref p).socket socket)
                  (set! (deref p).refs refs)
                  (set! (deref p).family family)
                  (set! (deref p).arena-handle home)
                  (set! (deref p).owner (ws.WinsockAcquired lease))
                  (atomic-store! (ptr-offset state 1) live)
                  (atomic-store! state live))
                (return (net.Created (+ (* (/ live 8) (capacity)) i))))))
          (+= i 1))
        (let
          [_release-after-failure
            (unsafe
              (release-socket refs table socket))]
          (ws.cleanup-winsock-lease lease)
          (net.Failed (net.error (net.ResourceExhausted))))))))

(cfg
  windows
  (unsafe
    (define (acquire-in [home : i64]) : ws.WinsockAcquireResult
      (let
        [owner : arena.Arena
          (unsafe
            (arena.from-raw-handle home))]
        (in-arena owner (ws.winsock-acquire))))))

;: The slot is poisoned and its lease discharged before retiring this arena.
(cfg
  windows
  (unsafe
    (define (retire [home : i64]) : unit
      (unsafe
        ;; lint-allow: raw-arena-op -- the generation-checked owner exclusively held this lease arena.
        (arena.tl_arena_destroy home)))))

;: Only a successful generation check conveys an exclusively locked slot.
(cfg
  windows
  (defenum SlotLookup
    (:must-use)
    (Locked (MutPtr Slot))
    (LookupError net.NetError)))

(cfg
  windows
  (unsafe
    (define (lock-token [token : i64]) : SlotLookup
      (when
        (< token (capacity))
        (return (LookupError (net.error (net.Closed)))))
      (let
        [p
          (unsafe
            (ptr-offset registry.slots (% token (capacity))))]
        [state
          (unsafe
            (ptr-cast p : (MutPtr i64)))]
        [live (+ (* (/ token (capacity)) 8) 2)]
        [seen
          (unsafe
            (atomic-cas! (ptr-offset state 1) live (+ live 1)))]
        [published?
          (=
            (unsafe
              (atomic-load state))
            live)]
        (when (and (= seen live) published?) (return (Locked p)))
        (when
          (= seen live)
          (unsafe
            (unlock p)))
        (LookupError
          (net.error
            (if (and (= seen (+ live 1)) published?)
              (net.Busy)
              (net.Closed))))))))

;: Dispatch holds this slot lock throughout the one bounded host operation.
(cfg
  windows
  (defstruct BorrowedSocket
    (refs (MutPtr i64))
    (socket u64)
    (family i64)
    (table ws.WinsockTable)))

;: Only an unsafe borrow of a live generation can publish a native descriptor.
(cfg
  windows
  (defenum OwnerLookup
    (:must-use)
    (Owner BorrowedSocket)
    (OwnerError net.NetError)))

(cfg
  windows
  (unsafe
    (define (unlock [p : (MutPtr Slot)]) : unit
      (let
        [state
          (unsafe
            (ptr-cast p : (MutPtr i64)))]
        [seen
          (unsafe
            (atomic-fetch-add! (ptr-offset state 1) -1))]
        (when
          (= (% seen 8) 5)
          (let
            [_closed
              (unsafe
                (close-slot p (- seen 5)))]
            unit))))))

;: The close CAS revokes only the named generation. Adding two to its claim
;: transfers cleanup to the active operation, or claims cleanup immediately.
(cfg
  windows
  (unsafe
    (define (close-token [token : i64] [calls : (&mut i64)]) : net.NetStep
      (when (< token (capacity)) (return (net.Failed (net.error (net.Closed)))))
      (let
        [p
          (unsafe
            (ptr-offset registry.slots (% token (capacity))))]
        [state
          (unsafe
            (ptr-cast p : (MutPtr i64)))]
        [base (* (/ token (capacity)) 8)]
        [live (+ base 2)]
        (unless
          (=
            (unsafe
              (atomic-cas! state live (+ base 4)))
            live)
          (return (net.Failed (net.error (net.Closed)))))
        (unless
          (=
            (unsafe
              (atomic-fetch-add! (ptr-offset state 1) 2))
            live)
          (return (net.Complete)))
        (set! (deref calls) 1)
        (unsafe
          (close-slot p base))))))

(cfg
  windows
  (unsafe
    (define (borrow-locked [p : (MutPtr Slot)]) : OwnerLookup
      (match (unsafe
        (deref p).owner)
        [(WinsockAcquireErr _) (OwnerError (net.error (net.AdapterCorrupt)))]
        [(WinsockAcquired lease)
          (let
            [table
              (unsafe
                (ws.winsock-table-for-lease (& lease)))]
            (unsafe
              (set! (deref p).owner (ws.WinsockAcquired lease)))
            (match table
              [(WinsockTableErr e)
                (OwnerError (net.step-error (create-error e)))]
              [(WinsockTableOk t)
                (Owner
                  (BorrowedSocket
                    (unsafe
                      (deref p).refs)
                    (unsafe
                      (deref p).socket)
                    (unsafe
                      (deref p).family)
                    t))]))]))))

;: Pin the shared socket before dropping the generation-checked source lock.
;: The pin and fresh lease transfer to publish, including its rollback path.
(cfg
  windows
  (unsafe
    (define (duplicate
      [token : i64]
      [lease : ws.WinsockLease]
      [home : i64]
      [table : ws.WinsockTable]) : net.NetStep
      (match (unsafe
        (lock-token token))
        [(LookupError e)
          (ws.cleanup-winsock-lease lease)
          (net.Failed e)]
        [(Locked p)
          (let
            [refs : (MutPtr i64)
              (unsafe
                (deref p).refs)]
            [socket : u64
              (unsafe
                (deref p).socket)]
            [family : i64
              (unsafe
                (deref p).family)]
            (unsafe
              (atomic-add! refs 1)
              (unlock p)
              (publish
                refs
                socket
                family
                (% (/ token (capacity)) 4)
                lease
                home
                table)))]))))

;: Poison first and release the startup reference even on ambiguous close.
(cfg
  windows
  (unsafe
    (define (close-slot [p : (MutPtr Slot)] [base : i64]) : net.NetStep
      (let
        [step
          (match (unsafe
            (borrow-locked p))
            [(OwnerError e) (net.Failed e)]
            [(Owner owner)
              (unsafe
                (set! (deref p).socket ws.winsock-invalid-socket)
                (release-socket (deref p).refs owner.table owner.socket))])]
        (match (unsafe
          (deref p).owner)
          [(WinsockAcquired lease) (ws.cleanup-winsock-lease lease)]
          [_ unit])
        (unsafe
          (set! (deref p).owner (ws.WinsockAcquireErr (ws.WinsockLeaseInvalid)))
          (retire (deref p).arena-handle)
          (atomic-store! (ptr-cast p : (MutPtr i64)) base))
        step))))

;: Transfer a new descriptor and its lease to the last-owner close ledger.
(cfg
  windows
  (unsafe
    (define (publish-new
      [socket : u64]
      [family : i64]
      [kind : net.SocketKind]
      [lease : ws.WinsockLease]
      [home : i64]
      [table : ws.WinsockTable]) : net.NetStep
      (let
        [refs
          (unsafe
            (claim-count))]
        (when
          (ptr-null? refs)
          (let
            [_closed
              (unsafe
                (close-socket table socket))]
            unit)
          (ws.cleanup-winsock-lease lease)
          (return (net.Failed (net.error (net.ResourceExhausted)))))
        (unsafe
          (publish refs socket family (net.kind-code kind) lease home table))))))

;: TCP_NODELAY providers can return a single boolean byte in a DWORD buffer.
;: All other supported options require a complete DWORD.
(define (option-value [option : net.SocketOption] [value : i32] [size : i32]) : net.NetStep
  (unless
    (or
      (= size 4)
      (and
        (= size 1)
        (match option
          [(NoDelay) true]
          [_ false])))
    (return (corrupt)))
  (match option
    [(NoDelay)
      (if (or (= value 0) (= value 1))
        (net.OptionValue (cast value : i64))
        (corrupt))]
    [(TakeError)
      (when (< value 0) (return (corrupt)))
      (if (= value 0)
        (net.Complete)
        (net.PendingError (wsa-error value)))]
    [(Broadcast)
      (net.OptionValue
        (if (= value 0)
          0
          1))]
    [(UnicastHopLimit)
      (if (and (>= value 1) (<= value 255))
        (net.OptionValue (cast value : i64))
        (corrupt))]
    [_ (corrupt)]))

(cfg
  windows
  (unsafe
    (define (option
      [table : ws.WinsockTable]
      [socket : u64]
      [family : i64]
      [req : net.NetRequest]) : net.NetStep
      (let
        [set? : bool
          (match req.operation
            [(SetOption) true]
            [_ false])]
        [level : i32
          (match req.option
            [(UnicastHopLimit)
              (if (= family 4)
                0
                41)]
            [(NoDelay) 6]
            [_ 65535])]
        [key : i32
          (match req.option
            [(UnicastHopLimit) 4]
            [(Broadcast) 32]
            [(NoDelay) 1]
            [_ 4103])]
        ;; Leave invalid sentinels in scalar outputs until the provider writes
        ;; them. TCP_NODELAY may write just the low byte.
        [value : i32
          (if set?
            (cast req.value : i32)
            (match req.option
              [(TakeError) -1]
              [(NoDelay) 255]
              [_ 0]))]
        [size : i32 4]
        (match (net.option-valid req.kind family req.option req.value set?)
          [(Err e) (return (net.Failed e))]
          [_ unit])
        (let
          [rc : i32
            (unsafe
              (if set?
                (table.set-option
                  socket
                  level
                  key
                  (ptr-cast (ptr-addr-of value) : (Ptr u8))
                  4)
                (table.get-option
                  socket
                  level
                  key
                  (ptr-cast (ptr-addr-of value) : (MutPtr u8))
                  (ptr-addr-of size))))]
          (cond
            [(!= rc 0)
              (unsafe
                (terminal-status table rc))]
            [set? (net.Complete)]
            [else
              (option-value
                req.option
                (unsafe
                  (ptr-read (ptr-addr-of value)))
                size)]))))))