;# Windows x64 socket ownership, sockaddr, error and readiness boundary.
(cfg windows (import stdlib.arena))
(cfg windows (import stdlib.time))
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
        [(= code 10035) (net.WouldBlock)]
        [(= code 10004) (net.Interrupted)]
        [(= code 10013) (net.PermissionDenied)]
        [(= code 10040) (net.MessageTooLarge)]
        [(= code 10047) (net.UnsupportedAddressFamily)]
        [(= code 10048) (net.AddressInUse)]
        [(= code 10049) (net.AddressNotAvailable)]
        [(or (= code 10051) (= code 10065)) (net.NetworkUnreachable)]
        [(= code 10054) (net.ConnectionReset)]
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

;: select mutates every input set. A positive result must name our socket.
(define (ready-result [rc : i32] [count : u32] [member : u64] [socket : u64]) : net.NetStep
  (cond
    [(and (= rc 0) (= count 0)) (net.Blocked)]
    [(and (= rc 1) (= count 1) (= member socket)) (net.Complete)]
    [else (corrupt)]))

(cfg
  windows
  (unsafe
    (define (wait-one
      [table : ws.WinsockTable]
      [socket : u64]
      [read? : bool]
      [ms : i64]) : net.NetStep
      (when
        (or (< ms 1) (> ms 100))
        (return (net.Failed (net.error (net.InvalidRange)))))
      (let
        [fds : ws.WinsockFdSet (ws.WinsockFdSet 1 (make-array u64 64))]
        [timeout : ws.WinsockTimeval
          (ws.WinsockTimeval 0 (cast (* ms 1000) : i32))]
        [none : (MutPtr ws.WinsockFdSet) (ptr-null : (MutPtr ws.WinsockFdSet))]
        (set! (array-ref fds.sockets 0) socket)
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
                none
                (ptr-cast (ptr-addr-of timeout) : (Ptr ws.WinsockTimeval))))]
          (if (= rc -1)
            (failed
              (unsafe
                (table.last-error)))
            (ready-result rc fds.count (array-ref fds.sockets 0) socket)))))))

;: Each occupied slot holds one socket and one cleanup obligation. The tiny
;: independent arena keeps the lease Box valid even for direct adapter calls
;: made from a temporary caller arena. It is destroyed after WSACleanup.
(cfg
  windows
  (defstruct Slot
    (:opaque)
    (:cleanup cleanup-slot)
    (lock i64)
    (generation i64)
    (live i64)
    (socket u64)
    (refs (MutPtr i64))
    (family i64)
    (arena-handle i64)
    (owner ws.WinsockAcquireResult (:owned))))

;: Bound the number of live Windows UDP owners and the token slot modulus.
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

;: Process-lifetime slots with a separate lock and generation per owner.
(cfg
  windows
  (define registry : Registry
    (let
      [words : (__tl_dyn-array u64)
        (__tl_make-array
          u64
          (* (capacity) (/ (+ (comptime (size-of (type Slot))) 7) 8)))]
      [counts : (__tl_dyn-array i64) (__tl_make-array i64 (capacity))]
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
    (define (prepare-socket
      [host : net.NetAdapter]
      [table : ws.WinsockTable]
      [socket : u64]
      [req : net.NetRequest]
      [calls : (&mut i64)]) : net.NetStatus
      (try (setup-limit host req (deref calls)))
      (let
        [flags : u32 0]
        (set! (deref calls) (+ (deref calls) 1))
        (when
          (=
            (unsafe
              (handle-information socket (ptr-addr-of flags)))
            0)
          (let
            [code : u32 (ws.winsock-get-last-error)]
            (return
              (net.Err
                (net.NetError
                  (net.Unavailable)
                  (net.WindowsKernel)
                  (cast code : i64))))))
        (when
          (!= (bit-and flags 1) 0)
          (return (net.Err (net.error (net.Unavailable))))))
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

;: Each live kernel socket owns a count until its final release. These cells
;: outlive the creating slot, which can be reused while a duplicate is live.
(cfg
  windows
  (unsafe
    (define (claim-count) : (MutPtr i64)
      (for [i (iterator.range 0 (capacity))]
        (let
          [p : (MutPtr i64)
            (unsafe
              (ptr-offset registry.counts i))]
          (when
            (=
              (unsafe
                (atomic-cas! p 0 1))
              0)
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
            [lock : (MutPtr i64)
              (unsafe
                (ptr-cast p : (MutPtr i64)))]
            (when
              (=
                (unsafe
                  (atomic-cas! lock 0 1))
                0)
              (when
                (and
                  (=
                    (unsafe
                      (deref p).live)
                    0)
                  (<
                    (unsafe
                      (deref p).generation)
                    (/ 9223372036854775807 (capacity))))
                (let
                  [generation : i64
                    (+
                      1
                      (unsafe
                        (deref p).generation))]
                  (unsafe
                    (set! (deref p).generation generation)
                    (set! (deref p).socket socket)
                    (set! (deref p).refs refs)
                    (set! (deref p).family family)
                    (set! (deref p).arena-handle home)
                    (set! (deref p).owner (ws.WinsockAcquired lease))
                    (set! (deref p).live 1)
                    (atomic-store! lock 0))
                  (return (net.Created (+ (* generation (capacity)) i)))))
              (unsafe
                (atomic-store! lock 0))))
          (+= i 1))
        (unsafe
          (release-socket refs table socket))
        (ws.cleanup-winsock-lease lease)
        (net.Failed (net.error (net.ResourceExhausted)))))))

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
    (Locked (MutPtr Slot))
    (LookupError net.NetError)))

(cfg
  windows
  (unsafe
    (define (lock-token [token : i64] [closing? : bool]) : SlotLookup
      (when
        (< token (capacity))
        (return (LookupError (net.error (net.Closed)))))
      (let
        [p : (MutPtr Slot)
          (unsafe
            (ptr-offset registry.slots (% token (capacity))))]
        [lock : (MutPtr i64)
          (unsafe
            (ptr-cast p : (MutPtr i64)))]
        (while (!=
          (unsafe
            (atomic-cas! lock 0 1))
          0)
          ;; Only mandatory consuming close can wait for an in-flight call.
          ;; Every native operation holding the lock is nonblocking or sliced.
          (unless closing? (return (LookupError (net.error (net.Busy)))))
          (time.windows-sleep 1))
        (if (and
          (=
            (unsafe
              (deref p).live)
            1)
          (=
            (unsafe
              (deref p).generation)
            (/ token (capacity))))
          (Locked p)
          (begin
            (unsafe
              (atomic-store! lock 0))
            (LookupError (net.error (net.Closed)))))))))

;: Dispatch holds this slot lock throughout the one bounded host operation.
(cfg
  windows
  (defstruct BorrowedSocket
    (slot (MutPtr Slot))
    (socket u64)
    (family i64)
    (table ws.WinsockTable)))

;: Only an unsafe borrow of a live generation can publish a native descriptor.
(cfg
  windows
  (defenum OwnerLookup
    (Owner BorrowedSocket)
    (OwnerError net.NetError)))

(cfg
  windows
  (unsafe
    (define (unlock [p : (MutPtr Slot)]) : unit
      (unsafe
        (atomic-store! (ptr-cast p : (MutPtr i64)) 0)))))

(cfg
  windows
  (unsafe
    (define (lock-owner [token : i64] [closing? : bool]) : OwnerLookup
      (let
        [p : (MutPtr Slot)
          (match (unsafe
            (lock-token token closing?))
            [(LookupError e) (return (OwnerError e))]
            [(Locked slot) slot])]
        [lookup : OwnerLookup
          (match (unsafe
            (deref p).owner)
            [(WinsockAcquireErr _)
              (OwnerError (net.error (net.AdapterCorrupt)))]
            [(WinsockAcquired lease)
              (let
                [table : ws.WinsockTableResult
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
                        p
                        (unsafe
                          (deref p).socket)
                        (unsafe
                          (deref p).family)
                        t))]))])]
        (match lookup
          [(OwnerError _)
            (unsafe
              (unlock p))]
          [_ unit])
        lookup))))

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
        (lock-token token false))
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
              (publish refs socket family lease home table)))]))))

;: Poison first and release the startup reference even on ambiguous close.
(cfg
  windows
  (unsafe
    (define (close-locked [owner : BorrowedSocket]) : net.NetStep
      (let
        [p : (MutPtr Slot) owner.slot]
        (unsafe
          (set! (deref p).live 0)
          (set! (deref p).socket ws.winsock-invalid-socket))
        (let
          [step : net.NetStep
            (unsafe
              (release-socket (deref p).refs owner.table owner.socket))]
          (match (unsafe
            (deref p).owner)
            [(WinsockAcquired lease) (ws.cleanup-winsock-lease lease)]
            [_ unit])
          (unsafe
            (set!
              (deref p).owner
              (ws.WinsockAcquireErr (ws.WinsockLeaseInvalid)))
            (retire (deref p).arena-handle))
          step)))))