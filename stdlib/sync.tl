;# Generated checked channels and mutexes for native threads.
;# Each channel authority must be released, and one live authority must close
;# the resource once all operations have finished. Close discards queued values.
;# Arena-backed payload storage stays owned by its spanning atomic arena.
(import stdlib.comptime)
(import stdlib.concurrency_registry as registry)
(import stdlib.thread)

;: Generate a bounded ring with an issued, payload-specific authority.
(defmacro (channel [T : type]) : Module
  (let
    [module-name : comptime.Expr
      (comptime.expr-var
        (comptime.string-append "stdlib.sync.channel.generated." (type-key T)))]
    `(begin
      (module ,module-name)
      (import stdlib.sync as sync)
      (import stdlib.concurrency_registry as registry)
      (defstruct Channel
        (:cleanup release)
        (authority registry.ConcurrencyAuthority (:opaque) (:owned)))
      (defenum CreateResult
        (:must-use)
        (:cleanup cleanup-create-result)
        (CreateOk Channel (:owned))
        (CreateErr i64))
      (defenum ShareResult
        (:must-use)
        (:cleanup cleanup-share-result)
        (Shared Channel (:owned))
        (ShareErr))
      (defenum SendResult
        (:must-use)
        (SendOk)
        (SendErr i64 ,T)
        (SendCommittedPoisoned))
      (defenum RecvResult
        (:must-use)
        (RecvOk ,T)
        (RecvErr i64)
        (RecvCommittedPoisoned ,T))
      (define family-marker : i64
        0)
      (define (family) : i64
        (unsafe
          (cast (ptr->int (ptr-addr-of family-marker)) : i64)))
      (define (max-capacity) : i64
        sync.channel-max-capacity)
      (define (create [capacity : i64]) : CreateResult
        (match (unsafe
          (sync.channel-register
            (family)
            capacity
            (comptime (size-of ,(comptime.type-expr T)))
            (comptime (align-of ,(comptime.type-expr T)))))
          [(registry.ConcurrencyShareErr) (CreateErr 1)]
          [(registry.ConcurrencyShared auth) (CreateOk (Channel auth))]))
      (define (share [ch : (& ch Channel)]) : ShareResult
        (match (registry.concurrency-share (& ch.authority) (family))
          [(registry.ConcurrencyShareErr) (ShareErr)]
          [(registry.ConcurrencyShared auth) (Shared (Channel auth))]))
      (define (send [ch : (& ch Channel)] [value : ,T]) : SendResult
        (let
          [lease : registry.ConcurrencyLease
            (unsafe
              (registry.concurrency-acquire (& ch.authority) (family) 7))]
          (if lease.ok
            (let
              [slot : i64
                (unsafe
                  (sync.channel-reserve (& lease) true))]
              (if (< slot 0)
                (begin
                  (unsafe
                    (registry.concurrency-release lease))
                  (SendErr 2 value))
                (begin
                  (unsafe
                    (ptr-write!
                      (ptr-offset
                        (int->ptr (cast lease.field2 : u64) : (MutPtr ,T))
                        slot)
                      value))
                  (if (unsafe
                    (sync.channel-commit lease true slot))
                    (SendOk)
                    (SendCommittedPoisoned)))))
            (SendErr 1 value))))
      (define (recv [ch : (& ch Channel)]) : RecvResult
        (let
          [lease : registry.ConcurrencyLease
            (unsafe
              (registry.concurrency-acquire (& ch.authority) (family) 7))]
          (if lease.ok
            (let
              [slot : i64
                (unsafe
                  (sync.channel-reserve (& lease) false))]
              (if (< slot 0)
                (begin
                  (unsafe
                    (registry.concurrency-release lease))
                  (RecvErr 2))
                (let
                  [value : ,T
                    (unsafe
                      (ptr-read
                        (ptr-offset
                          (int->ptr (cast lease.field2 : u64) : (Ptr ,T))
                          slot)))]
                  (if (unsafe
                    (sync.channel-commit lease false slot))
                    (RecvOk value)
                    (RecvCommittedPoisoned value)))))
            (RecvErr 1))))
      (define (close [ch : (& ch Channel)]) : bool
        (unsafe
          (sync.channel-close (& ch.authority) (family))))
      (define (raw-field-count) : i64
        2)
      (unsafe
        (define (store-raw!
          [ch : (& ch Channel)]
          [dst : (&mut dst (__tl_dyn-array i64))]
          [offset : i64]) : bool
          (if (or (< offset 0) (> offset (- (array-length dst) 2)))
            false
            (begin
              (set!
                (array-ref dst offset)
                (registry.concurrency-authority-token (& ch.authority)))
              (set!
                (array-ref dst (+ offset 1))
                (registry.concurrency-authority-address (& ch.authority)))
              true))))
      (unsafe
        (define (load-raw [src : (& src (__tl_dyn-array i64))] [offset : i64]) : ShareResult
          (if (or (< offset 0) (> offset (- (array-length src) 2)))
            (ShareErr)
            (match (unsafe
              (registry.concurrency-share-identity-token
                (array-ref src offset)
                (array-ref src (+ offset 1))
                (family)
                7))
              [(registry.ConcurrencyTokenErr) (ShareErr)]
              [(registry.ConcurrencyToken token)
                (Shared (Channel (registry.ConcurrencyAuthority token)))])))))))

;: Generate a checked mutex and a lexical guard for a sendable payload.
;: Each instantiation uses the address of its own static marker as its
;: registry family. A guard can exchange ownership of the cell's one value.
(defmacro (mutex [T : type]) : Module
  (let
    [module-name : comptime.Expr
      (comptime.expr-var
        (comptime.string-append "stdlib.sync.mutex.generated." (type-key T)))]
    [set-name : comptime.Expr (comptime.expr-var "set!")]
    [replace-name : comptime.Expr (comptime.expr-var "replace!")]
    [scalar-ops : comptime.ExprList
      (match (type-key T)
        ["i64"
          (match `(begin
            (unsafe
              (define (value-slot [guard : (& guard Guard)]) : i64
                (unsafe
                  (sync.mutex-guard-payload (family) (& guard.grant)))))
            (define (get [guard : (& guard Guard)]) : i64
              (unsafe
                (sync.read-i64 (value-slot guard) 0)))
            (define (,set-name [guard : (& guard Guard)] [value : i64]) : unit
              (unsafe
                (sync.write-i64! (value-slot guard) 0 value)))
            (define (add! [guard : (& guard Guard)] [delta : i64]) : i64
              (let
                [slot : i64
                  (unsafe
                    (value-slot guard))]
                [value : i64
                  (+
                    (unsafe
                      (sync.read-i64 slot 0))
                    delta)]
                (unsafe
                  (sync.write-i64! slot 0 value))
                value)))
            [(comptime.Expr.Begin decls) decls]
            [_ (comptime.expr-list-empty)])]
        [_ (comptime.expr-list-empty)])]
    `(begin
      (module ,module-name)
      (import stdlib.sync as sync)
      (import stdlib.concurrency_registry as registry)
      (define family-marker : i64
        0)
      (unsafe
        (define (family) : i64
          (unsafe
            (cast (ptr->int (ptr-addr-of family-marker)) : i64))))
      (defstruct Mutex
        (:cleanup release)
        (authority registry.ConcurrencyAuthority (:owned) (:opaque)))
      (define (unlock-grant [grant : (Box i64)]) : unit
        (unsafe
          (sync.mutex-unlock-grant (family) grant)))
      (defstruct Guard
        (:cleanup unlock)
        (grant (Box i64) (:cleanup unlock-grant) (:opaque)))
      (defenum CreateResult
        (:must-use)
        (:cleanup cleanup-create-result)
        (CreateOk Mutex (:owned))
        (CreateErr i64))
      (defenum ShareResult
        (:must-use)
        (:cleanup cleanup-share-result)
        (Shared Mutex (:owned))
        (ShareErr))
      (define (raw-field-count) : i64
        sync.mutex-raw-field-count)
      (define (empty) : Mutex
        (Mutex (registry.ConcurrencyAuthority (box 0))))
      (unsafe
        (define (register-initial [initial : ,T]) : registry.ConcurrencyShareResult
          (let
            [cell : i64
              (unsafe
                (sync.mutex-allocate
                  (comptime (size-of ,(comptime.type-expr T)))
                  (comptime (align-of ,(comptime.type-expr T)))))]
            (if (= cell 0)
              (registry.ConcurrencyShareErr)
              (let
                [address : i64
                  (unsafe
                    (sync.read-i64 cell sync.mutex-cell-payload-slot))]
                (unsafe
                  (ptr-write!
                    (int->ptr (cast address : u64) : (MutPtr ,T))
                    initial))
                (unsafe
                  (sync.mutex-register (family) cell)))))))
      (define (create [initial : ,T]) : CreateResult
        (match (unsafe
          (register-initial initial))
          [(registry.ConcurrencyShareErr) (CreateErr 1)]
          [(registry.ConcurrencyShared authority) (CreateOk (Mutex authority))]))
      (define (create-initial-or [initial : ,T] [fallback : Mutex]) : Mutex
        (match (unsafe
          (register-initial initial))
          [(registry.ConcurrencyShareErr) fallback]
          [(registry.ConcurrencyShared authority)
            (release fallback)
            (Mutex authority)]))
      (define (create-initial-ok? [initial : ,T]) : bool
        (match (unsafe
          (register-initial initial))
          [(registry.ConcurrencyShareErr) false]
          [(registry.ConcurrencyShared authority)
            (let
              [closed : bool
                (unsafe
                  (sync.mutex-close (family) (& authority)))]
              (registry.cleanup-concurrency-authority authority)
              closed)]))
      (define (share [mutex : (& mutex Mutex)]) : ShareResult
        (match (registry.concurrency-share
          (& mutex.authority)
          (unsafe
            (family)))
          [(registry.ConcurrencyShareErr) (ShareErr)]
          [(registry.ConcurrencyShared authority) (Shared (Mutex authority))]))
      (define (lock [mutex : (& mutex Mutex)]) : Guard
        (Guard
          (unsafe
            (sync.mutex-lock-grant (family) (& mutex.authority)))))
      (define (,replace-name [guard : (& guard Guard)] [value : ,T]) : ,T
        (let
          [address : i64
            (unsafe
              (sync.mutex-guard-payload (family) (& guard.grant)))]
          [slot : (MutPtr ,T)
            (unsafe
              (int->ptr (cast address : u64) : (MutPtr ,T)))]
          [previous : ,T
            (unsafe
              (ptr-read slot))]
          (unsafe
            (ptr-write! slot value))
          previous))
      (define (close [mutex : (& mutex Mutex)]) : bool
        (unsafe
          (sync.mutex-close (family) (& mutex.authority))))
      (unsafe
        (define (store-raw!
          [mutex : (& mutex Mutex)]
          [dst : (&mut dst (__tl_dyn-array i64))]
          [offset : i64]) : bool
          (match (unsafe
            (registry.concurrency-share-token (& mutex.authority) (family)))
            [(registry.ConcurrencyTokenErr) false]
            [(registry.ConcurrencyToken token)
              (set!
                (array-ref dst offset)
                (registry.concurrency-token-address (& token)))
              true])))
      (unsafe
        (define (load-raw [src : (& src (__tl_dyn-array i64))] [offset : i64]) : Mutex
          (Mutex
            (registry.ConcurrencyAuthority
              (unsafe
                (sync.mutex-token-at (array-ref src offset)))))))
      ,@scalar-ops)))

;: Maximum supported channel capacity for this first concrete channel surface.
(define channel-max-capacity : i64
  1048576)

;: Raw words in a transferred `(mutex T)` handle: its issued token's Box
;: address (see the generated `store-raw!`/`load-raw`).
(define mutex-raw-field-count : i64
  1)

;: Registry fields of one mutex: its runtime-owned cell and semaphore.
(define mutex-registry-field-count : i64
  2)

;: Header slot for the allocation length.
(define mutex-cell-bytes-slot : i64
  0)

;: Header slot for the aligned payload address.
(define mutex-cell-payload-slot : i64
  3)

;: Cell slot holding the grant address while a guard holds the lock, or 0.
(define mutex-cell-holder-slot : i64
  1)

;: Cell slot holding the Box address of the mutex's grant: the registry
;: authority issued at create that every guard of this mutex carries.
(define mutex-cell-grant-slot : i64
  2)

;: Windows kernel32 `VirtualAlloc` for runtime-owned channel storage.
(cfg
  windows
  (unsafe
    (extern (sync-windows-virtual-alloc
      [address : i64]
      [size : i64]
      [allocation-type : i32]
      [protect : i32]) : i64 (:symbol "VirtualAlloc"))))

;: Windows kernel32 `VirtualFree` for runtime-owned channel storage.
(cfg
  windows
  (unsafe
    (extern (sync-windows-virtual-free
      [address : i64]
      [size : i64]
      [free-type : i32]) : i32 (:symbol "VirtualFree"))))

;: Windows process exit for unrecoverable synchronization misuse.
(cfg
  windows
  (extern (sync-windows-exit-process [code : i32]) : never (:symbol "ExitProcess")))

;: Abort the process on impossible safe-surface lock failures.
(define (abort [code : i64]) : never
  (cfg
    windows
    (sync-windows-exit-process (cast code : i32))
    (begin
      (unsafe
        (syscall 231 code))
      (abort code))))

;: Allocate runtime-owned memory that is independent of TypeLisp arenas.
(unsafe
  (define (runtime-alloc [bytes : i64]) : i64
    (if (<= bytes 0)
      0
      (cfg
        windows
        (unsafe
          (sync-windows-virtual-alloc 0 bytes (cast 12288 : i32) (cast 4 : i32)))
        (let
          [addr : i64
            (unsafe
              (syscall 9 0 bytes 3 34 -1 0))]
          (if (< addr 0)
            0
            addr))))))

;: Release runtime-owned memory allocated by `runtime-alloc`.
(unsafe
  (define (runtime-free [addr : i64] [bytes : i64]) : bool
    (if (or (= addr 0) (<= bytes 0))
      true
      (cfg
        windows
        (not
          (=
            (unsafe
              (sync-windows-virtual-free addr 0 (cast 32768 : i32)))
            (cast 0 : i32)))
        (=
          (unsafe
            (syscall 11 addr bytes))
          0)))))

;: Convert an integer address into a mutable `i64` pointer.
(unsafe
  (define (addr->mut-i64 [addr : i64]) : (MutPtr i64)
    (unsafe
      (int->ptr (cast addr : u64) : (MutPtr i64)))))

;: Raw atomic compatibility calls require proof of live, aligned, initialized
;: runtime-owned storage. The checked address/slot wrappers below establish
;: that invariant for the private synchronization control blocks.
;: Sequentially consistent atomic load of one raw `i64` pointer.
(unsafe
  (extern (atomic-i64-load-ptr [ptr : (Ptr i64)]) : i64 (:symbol "tl_atomic_i64_load_ptr")))

;: Sequentially consistent atomic store of one raw `i64` pointer.
(unsafe
  (extern (atomic-i64-store-ptr! [ptr : (MutPtr i64)] [value : i64]) : unit (:symbol "tl_atomic_i64_store_ptr")))

;: Sequentially consistent atomic add of one raw `i64` pointer.
(unsafe
  (extern (atomic-i64-add-ptr! [ptr : (MutPtr i64)] [delta : i64]) : unit (:symbol "tl_atomic_i64_add_ptr")))

;: Sequentially consistent atomic fetch-add of one raw `i64` pointer.
(unsafe
  (extern (atomic-i64-fetch-add-ptr! [ptr : (MutPtr i64)] [delta : i64]) : i64 (:symbol "tl_atomic_i64_fetch_add_ptr")))

;: Sequentially consistent compare-exchange of one raw `i64` pointer. Returns
;: the previous value observed at `ptr`.
(unsafe
  (extern (atomic-i64-cas-ptr!
    [ptr : (MutPtr i64)]
    [expected : i64]
    [new-value : i64]) : i64 (:symbol "tl_atomic_i64_cas_ptr")))

;: Convert an integer address and slot into a mutable `i64` pointer.
(unsafe
  (define (addr-slot->mut-i64 [addr : i64] [slot : i64]) : (MutPtr i64)
    (unsafe
      (ptr-offset
        (unsafe
          (addr->mut-i64 addr))
        slot))))

;: Convert an integer address and slot into an immutable `i64` pointer.
(unsafe
  (define (addr-slot->i64 [addr : i64] [slot : i64]) : (Ptr i64)
    (unsafe
      (ptr-cast
        (unsafe
          (addr-slot->mut-i64 addr slot))
        : (Ptr i64)))))

;: Sequentially consistent atomic load of one runtime-owned `i64` slot.
(unsafe
  (define (atomic-i64-load [addr : i64] [slot : i64]) : i64
    (unsafe
      (atomic-i64-load-ptr
        (unsafe
          (addr-slot->i64 addr slot))))))

;: Sequentially consistent atomic store of one runtime-owned `i64` slot.
(unsafe
  (define (atomic-i64-store! [addr : i64] [slot : i64] [value : i64]) : unit
    (unsafe
      (atomic-i64-store-ptr!
        (unsafe
          (addr-slot->mut-i64 addr slot))
        value))))

;: Sequentially consistent atomic add of one runtime-owned `i64` slot.
(unsafe
  (define (atomic-i64-add! [addr : i64] [slot : i64] [delta : i64]) : unit
    (unsafe
      (atomic-i64-add-ptr!
        (unsafe
          (addr-slot->mut-i64 addr slot))
        delta))))

;: Sequentially consistent atomic fetch-add of one runtime-owned `i64` slot.
(unsafe
  (define (atomic-i64-fetch-add! [addr : i64] [slot : i64] [delta : i64]) : i64
    (unsafe
      (atomic-i64-fetch-add-ptr!
        (unsafe
          (addr-slot->mut-i64 addr slot))
        delta))))

;: Sequentially consistent compare-exchange of one runtime-owned `i64` slot.
;: Returns the previous value observed in the slot.
(unsafe
  (define (atomic-i64-cas!
    [addr : i64]
    [slot : i64]
    [expected : i64]
    [new-value : i64]) : i64
    (unsafe
      (atomic-i64-cas-ptr!
        (unsafe
          (addr-slot->mut-i64 addr slot))
        expected
        new-value))))

;: Read one `i64` slot from runtime-owned storage.
(unsafe
  (define (read-i64 [addr : i64] [slot : i64]) : i64
    (unsafe
      (ptr-read
        (ptr-cast
          (ptr-offset
            (unsafe
              (addr->mut-i64 addr))
            slot)
          : (Ptr i64))))))

;: Write one `i64` slot into runtime-owned storage.
(unsafe
  (define (write-i64! [addr : i64] [slot : i64] [value : i64]) : unit
    (unsafe
      (ptr-write!
        (ptr-offset
          (unsafe
            (addr->mut-i64 addr))
          slot)
        value))))

;: Wrap a raw semaphore handle for calls into `thread.tl`.
(unsafe
  (define (semaphore [handle : i64]) : thread.ThreadSemaphore
    (thread.ThreadSemaphore handle)))

;: Wait for a channel semaphore token.
(unsafe
  (define (semaphore-wait [handle : i64]) : bool
    (unsafe
      (thread.semaphore-wait
        (unsafe
          (semaphore handle))))))

;: Post one channel semaphore token.
(unsafe
  (define (semaphore-post [handle : i64]) : bool
    (unsafe
      (thread.semaphore-post
        (unsafe
          (semaphore handle))))))

;: Close one channel semaphore handle.
(unsafe
  (define (semaphore-close [handle : i64]) : bool
    (unsafe
      (thread.semaphore-close
        (unsafe
          (semaphore handle))))))

;: Allocate the header plus enough padding to align the protected value.
(unsafe
  (define (mutex-allocate [size : i64] [alignment : i64]) : i64
    (let
      [header : i64 32]
      [bytes : i64 (+ (+ header (- alignment 1)) size)]
      (if (< bytes header)
        0
        (let
          [cell : i64
            (unsafe
              (runtime-alloc bytes))]
          (if (= cell 0)
            0
            (let
              [address : i64
                (bit-and (+ (+ cell header) (- alignment 1)) (neg alignment))]
              (unsafe
                (write-i64! cell mutex-cell-bytes-slot bytes))
              (unsafe
                (write-i64! cell mutex-cell-holder-slot 0))
              (unsafe
                (write-i64! cell mutex-cell-grant-slot 0))
              (unsafe
                (write-i64! cell mutex-cell-payload-slot address))
              cell)))))))

;: Register a fully initialized cell; reclaim it on every failure.
(unsafe
  (define (mutex-register [family : i64] [cell : i64]) : registry.ConcurrencyShareResult
    (let
      [handle : i64
        (unsafe
          (thread.semaphore-create-handle-or 1 -1))]
      (if (= handle -1)
        (let
          [_freed : bool
            (unsafe
              (runtime-free
                cell
                (unsafe
                  (read-i64 cell mutex-cell-bytes-slot))))]
          (ConcurrencyShareErr))
        (match (unsafe
          (registry.concurrency-register
            family
            mutex-registry-field-count
            cell
            handle
            0
            0
            0
            0
            0))
          [(ConcurrencyShareErr)
            (let
              [_closed : bool
                (unsafe
                  (semaphore-close handle))]
              [_freed : bool
                (unsafe
                  (runtime-free
                    cell
                    (unsafe
                      (read-i64 cell mutex-cell-bytes-slot))))]
              (ConcurrencyShareErr))]
          [(ConcurrencyShared authority)
            (match (unsafe
              (registry.concurrency-share-token (& authority) family))
              [(ConcurrencyTokenErr)
                (let
                  [_closed : bool
                    (unsafe
                      (mutex-close family (& authority)))]
                  (registry.cleanup-concurrency-authority authority)
                  (ConcurrencyShareErr))]
              [(ConcurrencyToken grant)
                (unsafe
                  (write-i64!
                    cell
                    mutex-cell-grant-slot
                    (registry.concurrency-token-address (& grant))))
                (ConcurrencyShared authority)])])))))

;: Lock the mutex `authority` names and return its grant for the guard. The
;: lease taken first lasts through the wait and the guard's lifetime, so close
;: fails until `mutex-unlock-grant` releases it. Once the semaphore is
;: held the grant address becomes the holder, and the guard receives the one
;: live Box at that address: the semaphore admits one holder, a Box is
;: move-only, and cleanup consumes it, so no other copy exists. A forged,
;: stale or closed authority aborts before the cell or the semaphore is touched.
(unsafe
  (define (mutex-lock-grant
    [family : i64]
    [authority : (& authority registry.ConcurrencyAuthority)]) : (Box i64)
    (let
      [lease : registry.ConcurrencyLease
        (unsafe
          (registry.concurrency-acquire
            authority
            family
            mutex-registry-field-count))]
      (if (not lease.ok)
        (abort 134)
        (if (not
          (unsafe
            (semaphore-wait lease.field1)))
          (let
            [_released : bool
              (unsafe
                (registry.concurrency-release lease))]
            (abort 134))
          (let
            [grant : i64
              (unsafe
                (read-i64 lease.field0 mutex-cell-grant-slot))]
            (unsafe
              (atomic-i64-store! lease.field0 mutex-cell-holder-slot grant))
            (unsafe
              (mutex-token-at grant))))))))

;: While the caller holds the registry lock, the cell of the mutex whose
;: current holder is the grant identity (`token`, `address`), or 0. Close
;: detaches rows under the same lock, so the cell stays live until the caller
;: releases it; no lease is needed.
(unsafe
  (define (mutex-holder-cell-locked
    [family : i64]
    [token : i64]
    [address : i64]) : i64
    (let
      [slot : i64
        (unsafe
          (registry.concurrency-locked-resource
            token
            address
            family
            mutex-registry-field-count))]
      (if (< slot 0)
        0
        (let
          [cell : i64
            (unsafe
              (registry.concurrency-locked-field slot 0))]
          (if (=
            (unsafe
              (atomic-i64-load cell mutex-cell-holder-slot))
            address)
            cell
            0))))))

;: A live guard owns the semaphore and holds a registry lease. Those keep
;: the cell exclusively accessible after its grant is validated.
(unsafe
  (define (mutex-guard-payload [family : i64] [grant : (& grant (Box i64))]) : i64
    (let
      [address : i64 (registry.concurrency-token-address grant)]
      [token : i64
        (unsafe
          (read-i64 address 0))]
      (unsafe
        (registry.concurrency-lock!))
      (let
        [cell : i64
          (unsafe
            (mutex-holder-cell-locked family token address))]
        (unsafe
          (registry.concurrency-unlock!))
        (if (= cell 0)
          (abort 134)
          (unsafe
            (read-i64 cell mutex-cell-payload-slot)))))))

;: Guard cleanup: when `grant` is the current holder, clear the holder under
;: the registry lock, then post the semaphore and release the lease `lock`
;: took; any other Box touches nothing. The grant authority itself stays
;: registered until close. Exactly one live guard holds the grant, so this
;: unlocks exactly once.
(unsafe
  (define (mutex-unlock-grant [family : i64] [grant : (Box i64)]) : unit
    (let
      [identity : registry.ConcurrencyBoxIdentity
        (registry.concurrency-owned-box-identity grant)]
      (unsafe
        (registry.concurrency-lock!))
      (let
        [slot : i64
          (unsafe
            (registry.concurrency-locked-resource
              identity.token
              identity.address
              family
              mutex-registry-field-count))]
        [cell : i64
          (if (< slot 0)
            0
            (let
              [candidate : i64
                (unsafe
                  (registry.concurrency-locked-field slot 0))]
              (if (=
                (unsafe
                  (atomic-i64-load candidate mutex-cell-holder-slot))
                identity.address)
                candidate
                0)))]
        [handle : i64
          (if (= cell 0)
            0
            (unsafe
              (registry.concurrency-locked-field slot 1)))]
        [generation : i64
          (if (= cell 0)
            0
            (unsafe
              (registry.concurrency-locked-generation slot)))]
        (if (= cell 0)
          unit
          (unsafe
            (atomic-i64-store! cell mutex-cell-holder-slot 0)))
        (unsafe
          (registry.concurrency-unlock!))
        (if (= cell 0)
          unit
          (let
            [_posted : bool
              (unsafe
                (semaphore-post handle))]
            [_released : bool
              (unsafe
                (registry.concurrency-release
                  (registry.ConcurrencyLease
                    true
                    slot
                    generation
                    family
                    mutex-registry-field-count
                    0
                    0
                    0
                    0
                    0
                    0
                    0
                    "")))]
            unit))))))

;: Close the mutex `authority` names: detach it from the registry, which
;: revokes every handle, then close its semaphore and free its cell. Fails
;: while any lock attempt or guard holds a lease, or for a forged, stale or
;: already-closed handle.
(unsafe
  (define (mutex-close
    [family : i64]
    [authority : (& authority registry.ConcurrencyAuthority)]) : bool
    (let
      [claim : registry.ConcurrencyClaim
        (unsafe
          (registry.concurrency-close
            authority
            family
            mutex-registry-field-count))]
      (if claim.ok
        (let
          [closed : bool
            (unsafe
              (semaphore-close claim.field1))]
          [freed : bool
            (unsafe
              (runtime-free
                claim.field0
                (unsafe
                  (read-i64 claim.field0 mutex-cell-bytes-slot))))]
          (and closed freed))
        false))))

;: Rebuild the token Box stored at `address` by the generated `store-raw!`.
(unsafe
  (define (mutex-token-at [address : i64]) : (Box i64)
    (let
      [word : i64 address]
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of word) : (Ptr (Box i64))))))))

;: A channel has one mapping. Words 0..3 are head, tail, occupied count and
;: poison. Test instrumentation uses words 4 and 5 for faults and waits. Payloads
;: follow the header. The registry owns the mapping, byte length, slot base,
;: capacity, mutex, items and spaces, in that order.
(unsafe
  (define (channel-new-semaphore [initial : i64]) : i64
    (cfg
      windows
      (unsafe
        (thread.semaphore-create-handle-or initial -1))
      ;; EFD_SEMAPHORE | EFD_NONBLOCK | EFD_CLOEXEC. Competing readers may
      ;; consume poll readiness before our read. EAGAIN must never block.
      (unsafe
        (syscall 290 initial 526337)))))

;: Attempt every successfully acquired resource even if a host close fails.
(unsafe
  (define (channel-dispose
    [mapping : i64]
    [bytes : i64]
    [mutex-h : i64]
    [items : i64]
    [spaces : i64]) : bool
    (let
      [a : bool
        (or
          (< mutex-h 0)
          (unsafe
            (semaphore-close mutex-h)))]
      [b : bool
        (or
          (< items 0)
          (unsafe
            (semaphore-close items)))]
      [c : bool
        (or
          (< spaces 0)
          (unsafe
            (semaphore-close spaces)))]
      [d : bool
        (unsafe
          (runtime-free mapping bytes))]
      (and a b c d))))

;: Allocate and issue only after every handle exists. OS mappings are zeroed.
(unsafe
  (define (channel-register
    [family : i64]
    [capacity : i64]
    [size : i64]
    [alignment : i64]) : registry.ConcurrencyShareResult
    (when
      (or
        (<= capacity 0)
        (> capacity channel-max-capacity)
        (< size 0)
        (<= alignment 0)
        (> alignment 9223372036854775759)
        (> size (/ (- 9223372036854775759 alignment) capacity)))
      (return (registry.ConcurrencyShareErr)))
    (let
      [bytes : i64 (+ (+ 48 alignment) (* capacity size))]
      [mapping : i64
        (unsafe
          (runtime-alloc bytes))]
      (when (= mapping 0) (return (registry.ConcurrencyShareErr)))
      (let
        [start : i64 (+ mapping 48)]
        [slots : i64 (+ start (% (- alignment (% start alignment)) alignment))]
        [mutex-h : i64
          (unsafe
            (channel-new-semaphore 1))]
        [items : i64
          (if (< mutex-h 0)
            -1
            (unsafe
              (channel-new-semaphore 0)))]
        [spaces : i64
          (if (< items 0)
            -1
            (unsafe
              (channel-new-semaphore capacity)))]
        (if (< spaces 0)
          (begin
            (unsafe
              (channel-dispose mapping bytes mutex-h items spaces))
            (registry.ConcurrencyShareErr))
          (match (unsafe
            (registry.concurrency-register
              family
              7
              mapping
              bytes
              slots
              capacity
              mutex-h
              items
              spaces))
            [(registry.ConcurrencyShared auth)
              (registry.ConcurrencyShared auth)]
            [(registry.ConcurrencyShareErr)
              (unsafe
                (channel-dispose mapping bytes mutex-h items spaces))
              (registry.ConcurrencyShareErr)]))))))

;: Linux pollfd layout for a single bounded wait.
(cfg
  (not windows)
  (defstruct ChannelPollFd
    (:repr c)
    (fd i32)
    (events i16)
    (revents i16)))

;: Wait one slice. 1 consumed a token, 0 retries after timeout or interrupt,
;: -1 is a host failure. The Linux fast path reads an available token directly.
(unsafe
  (define (channel-wait-step [handle : i64]) : i64
    (cfg
      windows
      (let
        [result : u32
          (unsafe
            (thread.thread-windows-wait-single handle (cast 50 : u32)))]
        (cond
          [(= result thread.windows-wait-object-0) 1]
          [(= result thread.windows-wait-timeout) 0]
          [else -1]))
      (let
        [word : i64 0]
        [n : i64
          (unsafe
            (syscall 0 handle (cast (ptr->int (ptr-addr-of word)) : i64) 8))]
        (cond
          [(= n 8) 1]
          [(= n -4) 0]
          [(= n -11)
            (let
              [pollfd : ChannelPollFd
                (ChannelPollFd
                  (cast handle : i32)
                  (cast 1 : i16)
                  (cast 0 : i16))]
              [ready : i64
                (unsafe
                  (syscall 7 (cast (ptr->int (ptr-addr-of pollfd)) : i64) 1 50))]
              (if (or
                (= ready 0)
                (= ready -4)
                (and (= ready 1) (= pollfd.revents (cast 1 : i16))))
                0
                -1))]
          [else -1])))))

;: Test fault injection is per mapping, consumed by exactly one operation.
(unsafe
  (define (channel-fault? [_state : i64] [_step : i64]) : bool
    (cfg
      test
      (let
        [mask : i64 (shl 1 _step)]
        (while true
          (let
            [bits : i64
              (unsafe
                (atomic-i64-load _state 4))]
            (when (= (bit-and bits mask) 0) (return false))
            (when
              (=
                (unsafe
                  (atomic-i64-cas! _state 4 bits (- bits mask)))
                bits)
              (return true))))
        false)
      false)))

(unsafe
  (define (channel-wait [state : i64] [handle : i64] [step : i64]) : bool
    (when
      (unsafe
        (channel-fault? state step))
      (return false))
    (while (=
      (unsafe
        (atomic-i64-load state 3))
      0)
      (let
        [result : i64
          (unsafe
            (channel-wait-step handle))]
        (when (= result 1) (return true))
        (when (< result 0) (return false))
        (cfg
          test
          (unsafe
            (atomic-i64-add! state 5 1))
          unit)))
    false))

;: EINTR has no effect on an eventfd write. Retry it without allocating.
(unsafe
  (define (channel-post [state : i64] [handle : i64] [step : i64]) : bool
    (when
      (unsafe
        (channel-fault? state step))
      (return false))
    (cfg
      windows
      (unsafe
        (semaphore-post handle))
      (let
        [word : i64 1]
        [result : i64 -4]
        (while (= result -4)
          (set!
            result
            (unsafe
              (syscall 1 handle (cast (ptr->int (ptr-addr-of word)) : i64) 8))))
        (= result 8)))))

;: Failure to restore a token or release the mutex closes admission. Existing
;: waiters observe poison on the next timeout even when the host cannot wake.
(unsafe
  (define (channel-restore [state : i64] [handle : i64] [step : i64]) : bool
    (if (unsafe
      (channel-post state handle step))
      true
      (begin
        (unsafe
          (atomic-i64-store! state 3 1))
        false))))

;: Reserve the source token and mutex. Signal the destination *before* moving
;: the value, under the mutex: its waiter cannot inspect the slot until unlock.
;: A failed signal therefore rolls back without moving the payload or indices.
(unsafe
  (define (channel-reserve
    [lease : (& lease registry.ConcurrencyLease)]
    [send? : bool]) : i64
    (let
      [state : i64 lease.field0]
      [source : i64
        (if send?
          lease.field6
          lease.field5)]
      [dest : i64
        (if send?
          lease.field5
          lease.field6)]
      (unless
        (unsafe
          (channel-wait state source 1))
        (return -1))
      (unless
        (unsafe
          (channel-wait state lease.field4 2))
        (let
          [_restored : bool
            (unsafe
              (channel-restore state source 5))]
          unit)
        (return -1))
      (when
        (or
          (!=
            (unsafe
              (atomic-i64-load state 3))
            0)
          (not
            (unsafe
              (channel-post state dest 3))))
        (let
          [_restored : bool
            (unsafe
              (channel-restore state source 5))]
          unit)
        (let
          [_unlocked : bool
            (unsafe
              (channel-restore state lease.field4 4))]
          unit)
        (return -1))
      (unsafe
        (read-i64
          state
          (if send?
            1
            0))))))

;: After reservation, the slot transfer and index update cannot fail. Unlock
;: failure poisons the ring but the caller still receives the committed result.
(unsafe
  (define (channel-commit
    [lease : registry.ConcurrencyLease]
    [send? : bool]
    [slot : i64]) : bool
    (let
      [state : i64 lease.field0]
      [count : i64
        (unsafe
          (read-i64 state 2))]
      (unsafe
        (write-i64!
          state
          (if send?
            1
            0)
          (% (+ slot 1) lease.field3)))
      (unsafe
        (write-i64!
          state
          2
          (if send?
            (+ count 1)
            (- count 1))))
      (let
        [ok : bool
          (unsafe
            (channel-restore state lease.field4 4))]
        (unsafe
          (registry.concurrency-release lease))
        ok))))

;: Detach only at zero leases. All legal payloads have no per-value cleanup
;: hook. Discarding the occupied slots releases their arena-backed descriptors
;: with the mapping; underlying allocations belong to their spanning arenas.
(unsafe
  (define (channel-close
    [auth : (& auth registry.ConcurrencyAuthority)]
    [family : i64]) : bool
    (let
      [claim : registry.ConcurrencyClaim
        (unsafe
          (registry.concurrency-close auth family 7))]
      (and
        claim.ok
        (unsafe
          (channel-dispose
            claim.field0
            claim.field1
            claim.field4
            claim.field5
            claim.field6))))))

;: Inline test failure helper.
(define (test-fail) : unit
  (/ 1 0)
  unit)

;: Inline test boolean assertion.
(define (test-assert [ok : bool]) : unit
  (if ok
    unit
    (test-fail)))

(test
  sync-api
  (test-assert (= mutex-raw-field-count 1))
  (test-assert (= mutex-registry-field-count 2))
  (test-assert (= channel-max-capacity 1048576)))