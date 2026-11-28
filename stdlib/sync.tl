;# stdlib/sync.tl - Safe synchronization helpers over the raw thread substrate.
;#
;# Provides first concrete synchronization surfaces for native threads:
;# `(channel i64)` for copyable scalar ownership transfer,
;# `ChannelI64PairChannel` for a move-based two-field aggregate channel,
;# `ChannelString` for atomic arena-owned text messages, and `(mutex i64)` for
;# shared scalar mutation through a lexical cleanup guard. Channel handles are
;# small copyable values; a mutex handle is a move-only checked registry
;# authority (`stdlib.concurrency_registry`) that `share` duplicates. Shared
;# state lives in runtime-owned OS memory and is serialized with
;# semaphore-backed synchronization.
;#
;# `ChannelString` accepts heap-backed messages only when their storage is owned
;# by a spanning atomic arena. `(mutex i64)` makes the protected scalar race-free
;# only while mutation goes through its lexical guard; atomic arena allocation
;# alone does not protect ordinary mutable storage.
;# Raw address/slot atomics, OS handles, allocation/free, and raw handle
;# reconstruction carry declaration-level unsafe effects. Typed operations
;# discharge those effects only for their own live runtime-owned cells:
;# i64 slots are eight-byte aligned, semaphore release/acquire publishes ring
;# entries, and close succeeds only under each type's live-user protocol.
;# Public channel record construction is not a capability check; callers that
;# forge channel records are outside this proof and need checked capabilities.
;# A mutex handle or guard constructed in safe code is harmless: every mutex
;# operation validates its registry authority, and guard access and cleanup act
;# only for the registered holder.
;# The direct `SyncI64Channel` operations are raw-record adapters; generated
;# `(channel i64)`/`(mutex i64)` own the safe i64 surface.
;# Pair and String channels remain handwritten safe typed APIs until #7718
;# supplies sealed checked capabilities for every channel family.
;#
;# Usage: `(import stdlib.sync)`
;# Generated `max-capacity` and `raw-field-count` are zero-argument accessors.
;# Generated `(empty-raw)` returns a zero-valued raw i64 channel sentinel.
;#
;# ```typelisp
;# (import stdlib.sync)
;# (import (sync.channel i64) as channel_i64)
;#
;# (define ok : bool
;#   (match (channel_i64.create 2)
;#     [(channel_i64.CreateErr _) false]
;#     [(channel_i64.CreateOk ch)
;#       (begin
;#         (channel_i64.close ch)
;#         true)]))
;# ```
(import stdlib.comptime)
(import stdlib.concurrency_registry as registry)
(import stdlib.thread)

;: Emit a generated bounded channel module for copyable scalar messages.
;:
;: The first generated surface supports `i64` and uses the same seven-field
;: runtime handle, allocation, semaphore, and ring-buffer protocol as the raw
;: `SyncI64Channel` substrate.
;: Generated raw load/store and `to-raw` are unsafe; ordinary send/recv/close
;: re-enter the raw substrate only for a handle returned by `create`.
(defmacro (channel [T : type]) : Module
  (let
    [module-name : comptime.Expr
      (comptime.expr-var
        (comptime.string-append "stdlib.sync.channel.generated." (type-key T)))]
    (match (type-key T)
      ["i64"
        `(begin
          (module ,module-name)
          (import stdlib.sync as sync)
          (defstruct Channel
            (raw sync.SyncI64Channel (:opaque)))
          (defenum CreateResult
            (CreateOk Channel)
            (CreateErr i64))
          (defenum SendResult
            (SendOk)
            (SendErr i64))
          (defenum RecvResult
            (RecvOk i64)
            (RecvErr i64))
          (define (max-capacity) : i64
            1048576)
          (define (raw-field-count) : i64
            sync.i64-channel-raw-field-count)
          (define (empty-raw) : sync.SyncI64Channel
            (sync.i64-channel-empty-raw))
          (unsafe
            (define (to-raw [channel : Channel]) : sync.SyncI64Channel
              channel.raw))
          (define (create-capacity-ok? [capacity : i64]) : bool
            (sync.i64-channel-create-capacity-ok? capacity))
          (define (create [capacity : i64]) : CreateResult
            (match (unsafe
              (sync.i64-channel-create capacity))
              [(sync.SyncI64ChannelCreateOk raw) (CreateOk (Channel raw))]
              [(sync.SyncI64ChannelCreateErr code) (CreateErr code)]))
          (define (create-capacity-or [capacity : i64] [fallback : Channel]) : Channel
            (match (create capacity)
              [(CreateOk channel) channel]
              [(CreateErr _) fallback]))
          (define (send [channel : Channel] [value : i64]) : SendResult
            (match (unsafe
              (sync.i64-channel-send channel.raw value))
              [(sync.SyncI64ChannelSendOk) (SendOk)]
              [(sync.SyncI64ChannelSendErr code) (SendErr code)]))
          (define (send-value-ok? [channel : Channel] [value : i64]) : bool
            (match (send channel value)
              [(SendOk) true]
              [(SendErr _) false]))
          (define (recv [channel : Channel]) : RecvResult
            (match (unsafe
              (sync.i64-channel-recv channel.raw))
              [(sync.SyncI64ChannelRecvOk value) (RecvOk value)]
              [(sync.SyncI64ChannelRecvErr code) (RecvErr code)]))
          (define (recv-or [channel : Channel] [fallback : i64]) : i64
            (match (recv channel)
              [(RecvOk value) value]
              [(RecvErr _) fallback]))
          (define (close [channel : Channel]) : bool
            (unsafe
              (sync.i64-channel-close channel.raw)))
          (unsafe
            (define (store-raw!
              [channel : Channel]
              [dst : (&mut dst (__tl_dyn-array i64))]
              [offset : i64]) : unit
              (unsafe
                (sync.i64-channel-store-raw! channel.raw dst offset))))
          (unsafe
            (define (load-raw
              [src : (& src (__tl_dyn-array i64))]
              [offset : i64]) : Channel
              (Channel
                (unsafe
                  (sync.i64-channel-load-raw src offset))))))]
      [_
        `(begin
          (module ,module-name))])))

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
        (:cleanup cleanup-create-result)
        (CreateOk Mutex (:owned))
        (CreateErr i64))
      (defenum ShareResult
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
                  ,(comptime.expr-int (size-of T))
                  ,(comptime.expr-int (align-of T))))]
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
            (unsafe
              (sync.mutex-close (family) (& authority)))]))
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

;: Number of raw `i64` fields needed to serialize a `SyncI64Channel` handle.
(define i64-channel-raw-field-count : i64
  7)

;: Number of raw `i64` fields needed to serialize a `ChannelI64PairChannel`.
(define channel-i64-pair-raw-field-count : i64
  7)

;: Number of raw `i64` fields needed to serialize a `ChannelString`.
(define channel-string-raw-field-count : i64
  7)

;: Raw words in a transferred `(mutex T)` handle: its issued token's Box
;: address (see the generated `store-raw!`/`load-raw`).
(define mutex-raw-field-count : i64
  1)

;: Registry fields of one mutex: its runtime-owned cell and semaphore.
(define mutex-registry-field-count : i64
  2)

;: Header slots for the allocation length and aligned payload address.
(define mutex-cell-bytes-slot : i64
  0)
(define mutex-cell-payload-slot : i64
  3)

;: Cell slot holding the grant address while a guard holds the lock, or 0.
(define mutex-cell-holder-slot : i64
  1)

;: Cell slot holding the Box address of the mutex's grant: the registry
;: authority issued at create that every guard of this mutex carries.
(define mutex-cell-grant-slot : i64
  2)

;: Runtime-owned bounded channel handle for `i64` messages.
(defstruct SyncI64Channel
  (slots-addr i64 (:opaque))
  (state-addr i64 (:opaque))
  (capacity i64 (:opaque))
  (slots-bytes i64 (:opaque))
  (mutex-handle i64 (:opaque))
  (items-handle i64 (:opaque))
  (spaces-handle i64 (:opaque)))

;: Return the zero-valued raw i64 channel fallback sentinel.
(define (i64-channel-empty-raw) : SyncI64Channel
  (SyncI64Channel 0 0 0 0 0 0 0))

;: Move-transferred two-field aggregate message for `ChannelI64PairChannel`.
(defstruct ChannelI64Pair
  (left i64)
  (right i64))

;: Runtime-owned bounded channel handle for `ChannelI64Pair` messages.
(defstruct ChannelI64PairChannel
  (slots-addr i64)
  (state-addr i64)
  (capacity i64)
  (slots-bytes i64)
  (mutex-handle i64)
  (items-handle i64)
  (spaces-handle i64))

;: Runtime-owned bounded channel handle for `String` messages.
(defstruct ChannelString
  (slots-addr i64)
  (state-addr i64)
  (capacity i64)
  (slots-bytes i64)
  (mutex-handle i64)
  (items-handle i64)
  (spaces-handle i64))

;: Result returned by `i64-channel-create`.
(defenum SyncI64ChannelCreateResult
  (SyncI64ChannelCreateOk SyncI64Channel)
  (SyncI64ChannelCreateErr i64))

;: Result returned by `channel-i64-pair-create`.
(defenum ChannelI64PairCreateResult
  (ChannelI64PairCreateOk ChannelI64PairChannel)
  (ChannelI64PairCreateErr i64))

;: Result returned by `channel-string-create`.
(defenum ChannelStringCreateResult
  (ChannelStringCreateOk ChannelString)
  (ChannelStringCreateErr i64))

;: Result returned by `i64-channel-send`.
(defenum SyncI64ChannelSendResult
  (SyncI64ChannelSendOk)
  (SyncI64ChannelSendErr i64))

;: Result returned by `channel-i64-pair-send`.
(defenum ChannelI64PairSendResult
  (ChannelI64PairSendOk)
  (ChannelI64PairSendErr i64))

;: Result returned by `channel-string-send`.
(defenum ChannelStringSendResult
  (ChannelStringSendOk)
  (ChannelStringSendErr i64))

;: Result returned by `i64-channel-recv`.
(defenum SyncI64ChannelRecvResult
  (SyncI64ChannelRecvOk i64)
  (SyncI64ChannelRecvErr i64))

;: Result returned by `channel-i64-pair-recv`.
(defenum ChannelI64PairRecvResult
  (ChannelI64PairRecvOk ChannelI64Pair)
  (ChannelI64PairRecvErr i64))

;: Result returned by `channel-string-recv`.
(defenum ChannelStringRecvResult
  (ChannelStringRecvOk String)
  (ChannelStringRecvErr i64))

;: Construct a successful `i64-channel-send` result.
(define (i64-channel-send-ok-result) : SyncI64ChannelSendResult
  SyncI64ChannelSendOk)

;: Construct a failed `i64-channel-send` result.
(define (i64-channel-send-err-result [_message : String]) : SyncI64ChannelSendResult
  (SyncI64ChannelSendErr 1))

;: Construct a successful `channel-i64-pair-send` result.
(define (channel-i64-pair-send-ok-result) : ChannelI64PairSendResult
  ChannelI64PairSendOk)

;: Construct a failed `channel-i64-pair-send` result.
(define (channel-i64-pair-send-err-result [_message : String]) : ChannelI64PairSendResult
  (ChannelI64PairSendErr 1))

;: Construct a successful `channel-string-send` result.
(define (channel-string-send-ok-result) : ChannelStringSendResult
  ChannelStringSendOk)

;: Construct a failed `channel-string-send` result.
(define (channel-string-send-err-result [_message : String]) : ChannelStringSendResult
  (ChannelStringSendErr 1))

;: Construct a successful `i64-channel-recv` result.
(define (i64-channel-recv-ok-result [value : i64]) : SyncI64ChannelRecvResult
  (SyncI64ChannelRecvOk value))

;: Construct a failed `i64-channel-recv` result.
(define (i64-channel-recv-err-result [_message : String]) : SyncI64ChannelRecvResult
  (SyncI64ChannelRecvErr 1))

;: Construct a successful `channel-i64-pair-recv` result.
(define (channel-i64-pair-recv-ok-result [value : ChannelI64Pair]) : ChannelI64PairRecvResult
  (ChannelI64PairRecvOk value))

;: Construct a failed `channel-i64-pair-recv` result.
(define (channel-i64-pair-recv-err-result [_message : String]) : ChannelI64PairRecvResult
  (ChannelI64PairRecvErr 1))

;: Construct a failed `channel-string-recv` result.
(define (channel-string-recv-err-result [_message : String]) : ChannelStringRecvResult
  (ChannelStringRecvErr 1))

;: Construct a successful `i64-channel-create` result.
(define (i64-channel-create-ok-result [value : SyncI64Channel]) : SyncI64ChannelCreateResult
  (SyncI64ChannelCreateOk value))

;: Construct a failed `i64-channel-create` result.
(define (i64-channel-create-err-result [_message : String]) : SyncI64ChannelCreateResult
  (SyncI64ChannelCreateErr 1))

;: Construct a successful `channel-i64-pair-create` result.
(define (channel-i64-pair-create-ok-result [value : ChannelI64PairChannel]) : ChannelI64PairCreateResult
  (ChannelI64PairCreateOk value))

;: Construct a failed `channel-i64-pair-create` result.
(define (channel-i64-pair-create-err-result [_message : String]) : ChannelI64PairCreateResult
  (ChannelI64PairCreateErr 1))

;: Construct a successful `channel-string-create` result.
(define (channel-string-create-ok-result [value : ChannelString]) : ChannelStringCreateResult
  (ChannelStringCreateOk value))

;: Construct a failed `channel-string-create` result.
(define (channel-string-create-err-result [_message : String]) : ChannelStringCreateResult
  (ChannelStringCreateErr 1))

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

;: Convert an integer address into a mutable `String` pointer.
(unsafe
  (define (addr->mut-string [addr : i64]) : (MutPtr String)
    (unsafe
      (int->ptr (cast addr : u64) : (MutPtr String)))))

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

;: Read one `String` slot from runtime-owned storage.
(unsafe
  (define (read-string [addr : i64] [slot : i64]) : String
    (unsafe
      (ptr-read
        (ptr-cast
          (ptr-offset
            (unsafe
              (addr->mut-string addr))
            slot)
          : (Ptr String))))))

;: Write one `String` slot into runtime-owned storage.
(unsafe
  (define (write-string! [addr : i64] [slot : i64] [value : String]) : unit
    (unsafe
      (ptr-write!
        (ptr-offset
          (unsafe
            (addr->mut-string addr))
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

;: Return the next ring index for a channel with `capacity`.
(define (i64-channel-next-index [capacity : i64] [index : i64]) : i64
  (let
    [next : i64 (+ index 1)]
    (if (>= next capacity)
      0
      next)))

;: Build a channel handle from allocated storage and semaphore handles.
(unsafe
  (define (i64-channel-handle
    [slots-addr : i64]
    [state-addr : i64]
    [capacity : i64]
    [slots-bytes : i64]
    [mutex : thread.ThreadSemaphore]
    [items : thread.ThreadSemaphore]
    [spaces : thread.ThreadSemaphore]) : SyncI64Channel
    (SyncI64Channel
      slots-addr
      state-addr
      capacity
      slots-bytes
      mutex.handle
      items.handle
      spaces.handle)))

;: Finish channel creation after storage allocation.
(unsafe
  (define (i64-channel-create-semaphores
    [slots-addr : i64]
    [state-addr : i64]
    [capacity : i64]
    [slots-bytes : i64]) : SyncI64ChannelCreateResult
    (let
      [mutex-handle : i64
        (unsafe
          (thread.semaphore-create-handle-or 1 -1))]
      (if (= mutex-handle -1)
        (begin
          (unsafe
            (runtime-free slots-addr slots-bytes))
          (unsafe
            (runtime-free state-addr 16))
          (i64-channel-create-err-result "sync: semaphore create failed"))
        (let
          [items-handle : i64
            (unsafe
              (thread.semaphore-create-handle-or 0 -1))]
          (if (= items-handle -1)
            (begin
              (unsafe
                (semaphore-close mutex-handle))
              (unsafe
                (runtime-free slots-addr slots-bytes))
              (unsafe
                (runtime-free state-addr 16))
              (i64-channel-create-err-result "sync: semaphore create failed"))
            (let
              [spaces-handle : i64
                (unsafe
                  (thread.semaphore-create-handle-or capacity -1))]
              (if (= spaces-handle -1)
                (begin
                  (unsafe
                    (semaphore-close mutex-handle))
                  (unsafe
                    (semaphore-close items-handle))
                  (unsafe
                    (runtime-free slots-addr slots-bytes))
                  (unsafe
                    (runtime-free state-addr 16))
                  (i64-channel-create-err-result
                    "sync: semaphore create failed"))
                (begin
                  (unsafe
                    (write-i64! state-addr 0 0))
                  (unsafe
                    (write-i64! state-addr 1 0))
                  (i64-channel-create-ok-result
                    (SyncI64Channel
                      slots-addr
                      state-addr
                      capacity
                      slots-bytes
                      mutex-handle
                      items-handle
                      spaces-handle)))))))))))

;: Create a bounded `i64` channel with `capacity` queued messages.
(unsafe
  (define (i64-channel-create [capacity : i64]) : SyncI64ChannelCreateResult
    (if (<= capacity 0)
      (i64-channel-create-err-result "sync: channel capacity must be positive")
      (if (> capacity channel-max-capacity)
        (i64-channel-create-err-result "sync: channel capacity exceeds maximum")
        (let
          [slots-bytes : i64 (* capacity 8)]
          [slots-addr : i64
            (unsafe
              (runtime-alloc slots-bytes))]
          (if (= slots-addr 0)
            (i64-channel-create-err-result "sync: channel allocation failed")
            (let
              [state-addr : i64
                (unsafe
                  (runtime-alloc 16))]
              (if (= state-addr 0)
                (begin
                  (unsafe
                    (runtime-free slots-addr slots-bytes))
                  (i64-channel-create-err-result
                    "sync: channel allocation failed"))
                (unsafe
                  (i64-channel-create-semaphores
                    slots-addr
                    state-addr
                    capacity
                    slots-bytes))))))))))

;: Send `value`, blocking until one slot is available.
(unsafe
  (define (i64-channel-send [channel : SyncI64Channel] [value : i64]) : SyncI64ChannelSendResult
    (if (not
      (unsafe
        (semaphore-wait channel.spaces-handle)))
      (i64-channel-send-err-result "sync: channel send wait failed")
      (if (not
        (unsafe
          (semaphore-wait channel.mutex-handle)))
        (begin
          (unsafe
            (semaphore-post channel.spaces-handle))
          (i64-channel-send-err-result "sync: channel lock failed"))
        (let
          [tail : i64
            (unsafe
              (read-i64 channel.state-addr 1))]
          (unsafe
            (write-i64! channel.slots-addr tail value))
          (unsafe
            (write-i64!
              channel.state-addr
              1
              (i64-channel-next-index channel.capacity tail)))
          (if (not
            (unsafe
              (semaphore-post channel.mutex-handle)))
            (i64-channel-send-err-result "sync: channel unlock failed")
            (if (unsafe
              (semaphore-post channel.items-handle))
              (i64-channel-send-ok-result)
              (i64-channel-send-err-result "sync: channel send signal failed"))))))))

;: Receive one value, blocking until one queued message is available.
(unsafe
  (define (i64-channel-recv [channel : SyncI64Channel]) : SyncI64ChannelRecvResult
    (if (not
      (unsafe
        (semaphore-wait channel.items-handle)))
      (i64-channel-recv-err-result "sync: channel recv wait failed")
      (if (not
        (unsafe
          (semaphore-wait channel.mutex-handle)))
        (begin
          (unsafe
            (semaphore-post channel.items-handle))
          (i64-channel-recv-err-result "sync: channel lock failed"))
        (let
          [head : i64
            (unsafe
              (read-i64 channel.state-addr 0))]
          [value : i64
            (unsafe
              (read-i64 channel.slots-addr head))]
          (unsafe
            (write-i64!
              channel.state-addr
              0
              (i64-channel-next-index channel.capacity head)))
          (if (not
            (unsafe
              (semaphore-post channel.mutex-handle)))
            (i64-channel-recv-err-result "sync: channel unlock failed")
            (if (unsafe
              (semaphore-post channel.spaces-handle))
              (i64-channel-recv-ok-result value)
              (i64-channel-recv-err-result "sync: channel recv signal failed"))))))))

;: Close channel resources after all senders/receivers are done.
(unsafe
  (define (i64-channel-close [channel : SyncI64Channel]) : bool
    (let
      [ok : bool true]
      (set!
        ok
        (if (unsafe
          (semaphore-close channel.mutex-handle))
          ok
          false))
      (set!
        ok
        (if (unsafe
          (semaphore-close channel.items-handle))
          ok
          false))
      (set!
        ok
        (if (unsafe
          (semaphore-close channel.spaces-handle))
          ok
          false))
      (set!
        ok
        (if (unsafe
          (runtime-free channel.slots-addr channel.slots-bytes))
          ok
          false))
      (set!
        ok
        (if (unsafe
          (runtime-free channel.state-addr 16))
          ok
          false))
      ok)))

;: Store a channel handle into a raw `i64` array at `offset`.
(unsafe
  (define (i64-channel-store-raw!
    [channel : SyncI64Channel]
    [dst : (&mut dst (__tl_dyn-array i64))]
    [offset : i64]) : unit
    (set! (array-ref dst offset) channel.slots-addr)
    (set! (array-ref dst (+ offset 1)) channel.state-addr)
    (set! (array-ref dst (+ offset 2)) channel.capacity)
    (set! (array-ref dst (+ offset 3)) channel.slots-bytes)
    (set! (array-ref dst (+ offset 4)) channel.mutex-handle)
    (set! (array-ref dst (+ offset 5)) channel.items-handle)
    (set! (array-ref dst (+ offset 6)) channel.spaces-handle)))

;: Rebuild a channel handle from a raw `i64` array at `offset`.
(unsafe
  (define (i64-channel-load-raw
    [src : (& src (__tl_dyn-array i64))]
    [offset : i64]) : SyncI64Channel
    (SyncI64Channel
      (array-ref src offset)
      (array-ref src (+ offset 1))
      (array-ref src (+ offset 2))
      (array-ref src (+ offset 3))
      (array-ref src (+ offset 4))
      (array-ref src (+ offset 5))
      (array-ref src (+ offset 6)))))

;: Return the next ring index for `channel`.
(define (channel-i64-pair-next-index
  [channel : ChannelI64PairChannel]
  [index : i64]) : i64
  (let
    [next : i64 (+ index 1)]
    (if (>= next channel.capacity)
      0
      next)))

;: Build a pair channel handle from allocated storage and semaphore handles.
(unsafe
  (define (channel-i64-pair-handle
    [slots-addr : i64]
    [state-addr : i64]
    [capacity : i64]
    [slots-bytes : i64]
    [mutex : thread.ThreadSemaphore]
    [items : thread.ThreadSemaphore]
    [spaces : thread.ThreadSemaphore]) : ChannelI64PairChannel
    (ChannelI64PairChannel
      slots-addr
      state-addr
      capacity
      slots-bytes
      mutex.handle
      items.handle
      spaces.handle)))

;: Finish pair channel creation after storage allocation.
(unsafe
  (define (channel-i64-pair-create-semaphores
    [slots-addr : i64]
    [state-addr : i64]
    [capacity : i64]
    [slots-bytes : i64]) : ChannelI64PairCreateResult
    (let
      [mutex-handle : i64
        (unsafe
          (thread.semaphore-create-handle-or 1 -1))]
      (if (= mutex-handle -1)
        (begin
          (unsafe
            (runtime-free slots-addr slots-bytes))
          (unsafe
            (runtime-free state-addr 16))
          (channel-i64-pair-create-err-result "sync: semaphore create failed"))
        (let
          [items-handle : i64
            (unsafe
              (thread.semaphore-create-handle-or 0 -1))]
          (if (= items-handle -1)
            (begin
              (unsafe
                (semaphore-close mutex-handle))
              (unsafe
                (runtime-free slots-addr slots-bytes))
              (unsafe
                (runtime-free state-addr 16))
              (channel-i64-pair-create-err-result
                "sync: semaphore create failed"))
            (let
              [spaces-handle : i64
                (unsafe
                  (thread.semaphore-create-handle-or capacity -1))]
              (if (= spaces-handle -1)
                (begin
                  (unsafe
                    (semaphore-close mutex-handle))
                  (unsafe
                    (semaphore-close items-handle))
                  (unsafe
                    (runtime-free slots-addr slots-bytes))
                  (unsafe
                    (runtime-free state-addr 16))
                  (channel-i64-pair-create-err-result
                    "sync: semaphore create failed"))
                (begin
                  (unsafe
                    (write-i64! state-addr 0 0))
                  (unsafe
                    (write-i64! state-addr 1 0))
                  (channel-i64-pair-create-ok-result
                    (ChannelI64PairChannel
                      slots-addr
                      state-addr
                      capacity
                      slots-bytes
                      mutex-handle
                      items-handle
                      spaces-handle)))))))))))

;: Create a bounded `ChannelI64Pair` channel with `capacity` queued messages.
(define (channel-i64-pair-create [capacity : i64]) : ChannelI64PairCreateResult
  (if (<= capacity 0)
    (channel-i64-pair-create-err-result
      "sync: channel capacity must be positive")
    (if (> capacity channel-max-capacity)
      (channel-i64-pair-create-err-result
        "sync: channel capacity exceeds maximum")
      (let
        [slots-bytes : i64 (* capacity 16)]
        [slots-addr : i64
          (unsafe
            (runtime-alloc slots-bytes))]
        (if (= slots-addr 0)
          (channel-i64-pair-create-err-result "sync: channel allocation failed")
          (let
            [state-addr : i64
              (unsafe
                (runtime-alloc 16))]
            (if (= state-addr 0)
              (begin
                (unsafe
                  (runtime-free slots-addr slots-bytes))
                (channel-i64-pair-create-err-result
                  "sync: channel allocation failed"))
              (unsafe
                (channel-i64-pair-create-semaphores
                  slots-addr
                  state-addr
                  capacity
                  slots-bytes)))))))))

;: Send `value`, blocking until one pair slot is available.
(define (channel-i64-pair-send
  [channel : ChannelI64PairChannel]
  [value : ChannelI64Pair]) : ChannelI64PairSendResult
  (if (not
    (unsafe
      (semaphore-wait channel.spaces-handle)))
    (channel-i64-pair-send-err-result "sync: channel send wait failed")
    (if (not
      (unsafe
        (semaphore-wait channel.mutex-handle)))
      (begin
        (unsafe
          (semaphore-post channel.spaces-handle))
        (channel-i64-pair-send-err-result "sync: channel lock failed"))
      (let
        [tail : i64
          (unsafe
            (read-i64 channel.state-addr 1))]
        [slot : i64 (* tail 2)]
        (unsafe
          (write-i64! channel.slots-addr slot value.left))
        (unsafe
          (write-i64! channel.slots-addr (+ slot 1) value.right))
        (unsafe
          (write-i64!
            channel.state-addr
            1
            (channel-i64-pair-next-index channel tail)))
        (if (not
          (unsafe
            (semaphore-post channel.mutex-handle)))
          (channel-i64-pair-send-err-result "sync: channel unlock failed")
          (if (unsafe
            (semaphore-post channel.items-handle))
            (channel-i64-pair-send-ok-result)
            (channel-i64-pair-send-err-result
              "sync: channel send signal failed")))))))

;: Receive one pair value, blocking until one queued message is available.
(define (channel-i64-pair-recv [channel : ChannelI64PairChannel]) : ChannelI64PairRecvResult
  (if (not
    (unsafe
      (semaphore-wait channel.items-handle)))
    (channel-i64-pair-recv-err-result "sync: channel recv wait failed")
    (if (not
      (unsafe
        (semaphore-wait channel.mutex-handle)))
      (begin
        (unsafe
          (semaphore-post channel.items-handle))
        (channel-i64-pair-recv-err-result "sync: channel lock failed"))
      (let
        [head : i64
          (unsafe
            (read-i64 channel.state-addr 0))]
        [slot : i64 (* head 2)]
        [left : i64
          (unsafe
            (read-i64 channel.slots-addr slot))]
        [right : i64
          (unsafe
            (read-i64 channel.slots-addr (+ slot 1)))]
        (unsafe
          (write-i64!
            channel.state-addr
            0
            (channel-i64-pair-next-index channel head)))
        (if (not
          (unsafe
            (semaphore-post channel.mutex-handle)))
          (channel-i64-pair-recv-err-result "sync: channel unlock failed")
          (if (unsafe
            (semaphore-post channel.spaces-handle))
            (channel-i64-pair-recv-ok-result (ChannelI64Pair left right))
            (channel-i64-pair-recv-err-result
              "sync: channel recv signal failed")))))))

;: Close pair channel resources after all senders/receivers are done.
(define (channel-i64-pair-close [channel : ChannelI64PairChannel]) : bool
  (let
    [ok : bool true]
    (set!
      ok
      (if (unsafe
        (semaphore-close channel.mutex-handle))
        ok
        false))
    (set!
      ok
      (if (unsafe
        (semaphore-close channel.items-handle))
        ok
        false))
    (set!
      ok
      (if (unsafe
        (semaphore-close channel.spaces-handle))
        ok
        false))
    (set!
      ok
      (if (unsafe
        (runtime-free channel.slots-addr channel.slots-bytes))
        ok
        false))
    (set!
      ok
      (if (unsafe
        (runtime-free channel.state-addr 16))
        ok
        false))
    ok))

;: Store a pair channel handle into a raw `i64` array at `offset`.
(unsafe
  (define (channel-i64-pair-store-raw!
    [channel : ChannelI64PairChannel]
    [dst : (&mut dst (__tl_dyn-array i64))]
    [offset : i64]) : unit
    (set! (array-ref dst offset) channel.slots-addr)
    (set! (array-ref dst (+ offset 1)) channel.state-addr)
    (set! (array-ref dst (+ offset 2)) channel.capacity)
    (set! (array-ref dst (+ offset 3)) channel.slots-bytes)
    (set! (array-ref dst (+ offset 4)) channel.mutex-handle)
    (set! (array-ref dst (+ offset 5)) channel.items-handle)
    (set! (array-ref dst (+ offset 6)) channel.spaces-handle)))

;: Rebuild a pair channel handle from a raw `i64` array at `offset`.
(unsafe
  (define (channel-i64-pair-load-raw
    [src : (& src (__tl_dyn-array i64))]
    [offset : i64]) : ChannelI64PairChannel
    (ChannelI64PairChannel
      (array-ref src offset)
      (array-ref src (+ offset 1))
      (array-ref src (+ offset 2))
      (array-ref src (+ offset 3))
      (array-ref src (+ offset 4))
      (array-ref src (+ offset 5))
      (array-ref src (+ offset 6)))))

;: Return the next ring index for `channel`.
(define (channel-string-next-index [channel : ChannelString] [index : i64]) : i64
  (let
    [next : i64 (+ index 1)]
    (if (>= next channel.capacity)
      0
      next)))

;: Build a string channel handle from allocated storage and semaphore handles.
(unsafe
  (define (channel-string-handle
    [slots-addr : i64]
    [state-addr : i64]
    [capacity : i64]
    [slots-bytes : i64]
    [mutex : thread.ThreadSemaphore]
    [items : thread.ThreadSemaphore]
    [spaces : thread.ThreadSemaphore]) : ChannelString
    (ChannelString
      slots-addr
      state-addr
      capacity
      slots-bytes
      mutex.handle
      items.handle
      spaces.handle)))

;: Finish string channel creation after storage allocation.
(unsafe
  (define (channel-string-create-semaphores
    [slots-addr : i64]
    [state-addr : i64]
    [capacity : i64]
    [slots-bytes : i64]) : ChannelStringCreateResult
    (let
      [mutex-handle : i64
        (unsafe
          (thread.semaphore-create-handle-or 1 -1))]
      (if (= mutex-handle -1)
        (begin
          (unsafe
            (runtime-free slots-addr slots-bytes))
          (unsafe
            (runtime-free state-addr 16))
          (channel-string-create-err-result "sync: semaphore create failed"))
        (let
          [items-handle : i64
            (unsafe
              (thread.semaphore-create-handle-or 0 -1))]
          (if (= items-handle -1)
            (begin
              (unsafe
                (semaphore-close mutex-handle))
              (unsafe
                (runtime-free slots-addr slots-bytes))
              (unsafe
                (runtime-free state-addr 16))
              (channel-string-create-err-result "sync: semaphore create failed"))
            (let
              [spaces-handle : i64
                (unsafe
                  (thread.semaphore-create-handle-or capacity -1))]
              (if (= spaces-handle -1)
                (begin
                  (unsafe
                    (semaphore-close mutex-handle))
                  (unsafe
                    (semaphore-close items-handle))
                  (unsafe
                    (runtime-free slots-addr slots-bytes))
                  (unsafe
                    (runtime-free state-addr 16))
                  (channel-string-create-err-result
                    "sync: semaphore create failed"))
                (begin
                  (unsafe
                    (write-i64! state-addr 0 0))
                  (unsafe
                    (write-i64! state-addr 1 0))
                  (channel-string-create-ok-result
                    (ChannelString
                      slots-addr
                      state-addr
                      capacity
                      slots-bytes
                      mutex-handle
                      items-handle
                      spaces-handle)))))))))))

;: Create a bounded `String` channel with `capacity` queued messages.
(define (channel-string-create [capacity : i64]) : ChannelStringCreateResult
  (if (<= capacity 0)
    (channel-string-create-err-result "sync: channel capacity must be positive")
    (if (> capacity channel-max-capacity)
      (channel-string-create-err-result
        "sync: channel capacity exceeds maximum")
      (let
        [slots-bytes : i64 (* capacity (comptime (size-of (type String))))]
        [slots-addr : i64
          (unsafe
            (runtime-alloc slots-bytes))]
        (if (= slots-addr 0)
          (channel-string-create-err-result "sync: channel allocation failed")
          (let
            [state-addr : i64
              (unsafe
                (runtime-alloc 16))]
            (if (= state-addr 0)
              (begin
                (unsafe
                  (runtime-free slots-addr slots-bytes))
                (channel-string-create-err-result
                  "sync: channel allocation failed"))
              (unsafe
                (channel-string-create-semaphores
                  slots-addr
                  state-addr
                  capacity
                  slots-bytes)))))))))

;: Send `value`, blocking until one string slot is available.
(define (channel-string-send [channel : ChannelString] [value : String]) : ChannelStringSendResult
  (if (not
    (unsafe
      (semaphore-wait channel.spaces-handle)))
    (channel-string-send-err-result "sync: channel send wait failed")
    (if (not
      (unsafe
        (semaphore-wait channel.mutex-handle)))
      (begin
        (unsafe
          (semaphore-post channel.spaces-handle))
        (channel-string-send-err-result "sync: channel lock failed"))
      (let
        [tail : i64
          (unsafe
            (read-i64 channel.state-addr 1))]
        (unsafe
          (write-string! channel.slots-addr tail value))
        (unsafe
          (write-i64!
            channel.state-addr
            1
            (channel-string-next-index channel tail)))
        (if (not
          (unsafe
            (semaphore-post channel.mutex-handle)))
          (channel-string-send-err-result "sync: channel unlock failed")
          (if (unsafe
            (semaphore-post channel.items-handle))
            (channel-string-send-ok-result)
            (channel-string-send-err-result "sync: channel send signal failed")))))))

;: Receive one string value, blocking until one queued message is available.
(define (channel-string-recv [channel : ChannelString]) : ChannelStringRecvResult
  (if (not
    (unsafe
      (semaphore-wait channel.items-handle)))
    (channel-string-recv-err-result "sync: channel recv wait failed")
    (if (not
      (unsafe
        (semaphore-wait channel.mutex-handle)))
      (begin
        (unsafe
          (semaphore-post channel.items-handle))
        (channel-string-recv-err-result "sync: channel lock failed"))
      (let
        [head : i64
          (unsafe
            (read-i64 channel.state-addr 0))]
        [value : String
          (unsafe
            (read-string channel.slots-addr head))]
        (unsafe
          (write-i64!
            channel.state-addr
            0
            (channel-string-next-index channel head)))
        (if (not
          (unsafe
            (semaphore-post channel.mutex-handle)))
          (channel-string-recv-err-result "sync: channel unlock failed")
          (if (unsafe
            (semaphore-post channel.spaces-handle))
            (ChannelStringRecvOk value)
            (channel-string-recv-err-result "sync: channel recv signal failed")))))))

;: Close string channel resources after all senders/receivers are done.
(define (channel-string-close [channel : ChannelString]) : bool
  (let
    [ok : bool true]
    (set!
      ok
      (if (unsafe
        (semaphore-close channel.mutex-handle))
        ok
        false))
    (set!
      ok
      (if (unsafe
        (semaphore-close channel.items-handle))
        ok
        false))
    (set!
      ok
      (if (unsafe
        (semaphore-close channel.spaces-handle))
        ok
        false))
    (set!
      ok
      (if (unsafe
        (runtime-free channel.slots-addr channel.slots-bytes))
        ok
        false))
    (set!
      ok
      (if (unsafe
        (runtime-free channel.state-addr 16))
        ok
        false))
    ok))

;: Store a string channel handle into a raw `i64` array at `offset`.
(unsafe
  (define (channel-string-store-raw!
    [channel : ChannelString]
    [dst : (&mut dst (__tl_dyn-array i64))]
    [offset : i64]) : unit
    (set! (array-ref dst offset) channel.slots-addr)
    (set! (array-ref dst (+ offset 1)) channel.state-addr)
    (set! (array-ref dst (+ offset 2)) channel.capacity)
    (set! (array-ref dst (+ offset 3)) channel.slots-bytes)
    (set! (array-ref dst (+ offset 4)) channel.mutex-handle)
    (set! (array-ref dst (+ offset 5)) channel.items-handle)
    (set! (array-ref dst (+ offset 6)) channel.spaces-handle)))

;: Rebuild a string channel handle from a raw `i64` array at `offset`.
(unsafe
  (define (channel-string-load-raw
    [src : (& src (__tl_dyn-array i64))]
    [offset : i64]) : ChannelString
    (ChannelString
      (array-ref src offset)
      (array-ref src (+ offset 1))
      (array-ref src (+ offset 2))
      (array-ref src (+ offset 3))
      (array-ref src (+ offset 4))
      (array-ref src (+ offset 5))
      (array-ref src (+ offset 6)))))

;: Return true when creating an i64 channel with `capacity` succeeds.
(define (i64-channel-create-capacity-ok? [capacity : i64]) : bool
  (if (> capacity 0)
    (<= capacity channel-max-capacity)
    false))

;: Create an i64 channel with `capacity`, or return `fallback` on error.
(unsafe
  (define (i64-channel-create-capacity-or
    [capacity : i64]
    [fallback : SyncI64Channel]) : SyncI64Channel
    (if (not (i64-channel-create-capacity-ok? capacity))
      fallback
      (let
        [slots-bytes : i64 (* capacity 8)]
        [slots-addr : i64
          (unsafe
            (runtime-alloc slots-bytes))]
        (if (= slots-addr 0)
          fallback
          (let
            [state-addr : i64
              (unsafe
                (runtime-alloc 16))]
            (if (= state-addr 0)
              (begin
                (unsafe
                  (runtime-free slots-addr slots-bytes))
                fallback)
              (let
                [mutex-handle : i64
                  (unsafe
                    (thread.semaphore-create-handle-or 1 -1))]
                (if (= mutex-handle -1)
                  (begin
                    (unsafe
                      (runtime-free slots-addr slots-bytes))
                    (unsafe
                      (runtime-free state-addr 16))
                    fallback)
                  (let
                    [items-handle : i64
                      (unsafe
                        (thread.semaphore-create-handle-or 0 -1))]
                    (if (= items-handle -1)
                      (begin
                        (unsafe
                          (semaphore-close mutex-handle))
                        (unsafe
                          (runtime-free slots-addr slots-bytes))
                        (unsafe
                          (runtime-free state-addr 16))
                        fallback)
                      (let
                        [spaces-handle : i64
                          (unsafe
                            (thread.semaphore-create-handle-or capacity -1))]
                        (if (= spaces-handle -1)
                          (begin
                            (unsafe
                              (semaphore-close mutex-handle))
                            (unsafe
                              (semaphore-close items-handle))
                            (unsafe
                              (runtime-free slots-addr slots-bytes))
                            (unsafe
                              (runtime-free state-addr 16))
                            fallback)
                          (begin
                            (unsafe
                              (write-i64! state-addr 0 0))
                            (unsafe
                              (write-i64! state-addr 1 0))
                            (SyncI64Channel
                              slots-addr
                              state-addr
                              capacity
                              slots-bytes
                              mutex-handle
                              items-handle
                              spaces-handle)))))))))))))))

;: Send one i64 value and return whether the send succeeded.
(unsafe
  (define (i64-channel-send-value-ok? [channel : SyncI64Channel] [value : i64]) : bool
    (if (not
      (unsafe
        (semaphore-wait channel.spaces-handle)))
      false
      (if (not
        (unsafe
          (semaphore-wait channel.mutex-handle)))
        (begin
          (unsafe
            (semaphore-post channel.spaces-handle))
          false)
        (let
          [tail : i64
            (unsafe
              (read-i64 channel.state-addr 1))]
          (unsafe
            (write-i64! channel.slots-addr tail value))
          (unsafe
            (write-i64!
              channel.state-addr
              1
              (i64-channel-next-index channel.capacity tail)))
          (if (not
            (unsafe
              (semaphore-post channel.mutex-handle)))
            false
            (unsafe
              (semaphore-post channel.items-handle))))))))

;: Receive one i64 value, or return `fallback` on error.
(unsafe
  (define (i64-channel-recv-or [channel : SyncI64Channel] [fallback : i64]) : i64
    (if (not
      (unsafe
        (semaphore-wait channel.items-handle)))
      fallback
      (if (not
        (unsafe
          (semaphore-wait channel.mutex-handle)))
        (begin
          (unsafe
            (semaphore-post channel.items-handle))
          fallback)
        (let
          [head : i64
            (unsafe
              (read-i64 channel.state-addr 0))]
          [value : i64
            (unsafe
              (read-i64 channel.slots-addr head))]
          (unsafe
            (write-i64!
              channel.state-addr
              0
              (i64-channel-next-index channel.capacity head)))
          (if (not
            (unsafe
              (semaphore-post channel.mutex-handle)))
            fallback
            (if (unsafe
              (semaphore-post channel.spaces-handle))
              value
              fallback)))))))

;: Return true when creating a pair channel with `capacity` succeeds.
(define (channel-i64-pair-create-capacity-ok? [capacity : i64]) : bool
  (if (> capacity 0)
    (<= capacity channel-max-capacity)
    false))

;: Create a pair channel with `capacity`, or return `fallback` on error.
(define (channel-i64-pair-create-capacity-or
  [capacity : i64]
  [fallback : ChannelI64PairChannel]) : ChannelI64PairChannel
  (if (not (channel-i64-pair-create-capacity-ok? capacity))
    fallback
    (let
      [slots-bytes : i64 (* capacity 16)]
      [slots-addr : i64
        (unsafe
          (runtime-alloc slots-bytes))]
      (if (= slots-addr 0)
        fallback
        (let
          [state-addr : i64
            (unsafe
              (runtime-alloc 16))]
          (if (= state-addr 0)
            (begin
              (unsafe
                (runtime-free slots-addr slots-bytes))
              fallback)
            (let
              [mutex-handle : i64
                (unsafe
                  (thread.semaphore-create-handle-or 1 -1))]
              (if (= mutex-handle -1)
                (begin
                  (unsafe
                    (runtime-free slots-addr slots-bytes))
                  (unsafe
                    (runtime-free state-addr 16))
                  fallback)
                (let
                  [items-handle : i64
                    (unsafe
                      (thread.semaphore-create-handle-or 0 -1))]
                  (if (= items-handle -1)
                    (begin
                      (unsafe
                        (semaphore-close mutex-handle))
                      (unsafe
                        (runtime-free slots-addr slots-bytes))
                      (unsafe
                        (runtime-free state-addr 16))
                      fallback)
                    (let
                      [spaces-handle : i64
                        (unsafe
                          (thread.semaphore-create-handle-or capacity -1))]
                      (if (= spaces-handle -1)
                        (begin
                          (unsafe
                            (semaphore-close mutex-handle))
                          (unsafe
                            (semaphore-close items-handle))
                          (unsafe
                            (runtime-free slots-addr slots-bytes))
                          (unsafe
                            (runtime-free state-addr 16))
                          fallback)
                        (begin
                          (unsafe
                            (write-i64! state-addr 0 0))
                          (unsafe
                            (write-i64! state-addr 1 0))
                          (ChannelI64PairChannel
                            slots-addr
                            state-addr
                            capacity
                            slots-bytes
                            mutex-handle
                            items-handle
                            spaces-handle))))))))))))))

;: Send one pair value and return whether the send succeeded.
(define (channel-i64-pair-send-value-ok?
  [channel : ChannelI64PairChannel]
  [value : ChannelI64Pair]) : bool
  (if (not
    (unsafe
      (semaphore-wait channel.spaces-handle)))
    false
    (if (not
      (unsafe
        (semaphore-wait channel.mutex-handle)))
      (begin
        (unsafe
          (semaphore-post channel.spaces-handle))
        false)
      (let
        [tail : i64
          (unsafe
            (read-i64 channel.state-addr 1))]
        [slot : i64 (* tail 2)]
        (unsafe
          (write-i64! channel.slots-addr slot value.left))
        (unsafe
          (write-i64! channel.slots-addr (+ slot 1) value.right))
        (unsafe
          (write-i64!
            channel.state-addr
            1
            (channel-i64-pair-next-index channel tail)))
        (if (not
          (unsafe
            (semaphore-post channel.mutex-handle)))
          false
          (unsafe
            (semaphore-post channel.items-handle)))))))

;: Receive one pair value, or return `fallback` on error.
(define (channel-i64-pair-recv-or
  [channel : ChannelI64PairChannel]
  [fallback : ChannelI64Pair]) : ChannelI64Pair
  (if (not
    (unsafe
      (semaphore-wait channel.items-handle)))
    fallback
    (if (not
      (unsafe
        (semaphore-wait channel.mutex-handle)))
      (begin
        (unsafe
          (semaphore-post channel.items-handle))
        fallback)
      (let
        [head : i64
          (unsafe
            (read-i64 channel.state-addr 0))]
        [slot : i64 (* head 2)]
        [left : i64
          (unsafe
            (read-i64 channel.slots-addr slot))]
        [right : i64
          (unsafe
            (read-i64 channel.slots-addr (+ slot 1)))]
        (unsafe
          (write-i64!
            channel.state-addr
            0
            (channel-i64-pair-next-index channel head)))
        (if (not
          (unsafe
            (semaphore-post channel.mutex-handle)))
          fallback
          (if (unsafe
            (semaphore-post channel.spaces-handle))
            (ChannelI64Pair left right)
            fallback))))))

;: Return true when creating a string channel with `capacity` succeeds.
(define (channel-string-create-capacity-ok? [capacity : i64]) : bool
  (if (> capacity 0)
    (<= capacity channel-max-capacity)
    false))

;: Create a string channel with `capacity`, or return `fallback` on error.
(define (channel-string-create-capacity-or
  [capacity : i64]
  [fallback : ChannelString]) : ChannelString
  (if (not (channel-string-create-capacity-ok? capacity))
    fallback
    (let
      [slots-bytes : i64 (* capacity (comptime (size-of (type String))))]
      [slots-addr : i64
        (unsafe
          (runtime-alloc slots-bytes))]
      (if (= slots-addr 0)
        fallback
        (let
          [state-addr : i64
            (unsafe
              (runtime-alloc 16))]
          (if (= state-addr 0)
            (begin
              (unsafe
                (runtime-free slots-addr slots-bytes))
              fallback)
            (let
              [mutex-handle : i64
                (unsafe
                  (thread.semaphore-create-handle-or 1 -1))]
              (if (= mutex-handle -1)
                (begin
                  (unsafe
                    (runtime-free slots-addr slots-bytes))
                  (unsafe
                    (runtime-free state-addr 16))
                  fallback)
                (let
                  [items-handle : i64
                    (unsafe
                      (thread.semaphore-create-handle-or 0 -1))]
                  (if (= items-handle -1)
                    (begin
                      (unsafe
                        (semaphore-close mutex-handle))
                      (unsafe
                        (runtime-free slots-addr slots-bytes))
                      (unsafe
                        (runtime-free state-addr 16))
                      fallback)
                    (let
                      [spaces-handle : i64
                        (unsafe
                          (thread.semaphore-create-handle-or capacity -1))]
                      (if (= spaces-handle -1)
                        (begin
                          (unsafe
                            (semaphore-close mutex-handle))
                          (unsafe
                            (semaphore-close items-handle))
                          (unsafe
                            (runtime-free slots-addr slots-bytes))
                          (unsafe
                            (runtime-free state-addr 16))
                          fallback)
                        (begin
                          (unsafe
                            (write-i64! state-addr 0 0))
                          (unsafe
                            (write-i64! state-addr 1 0))
                          (ChannelString
                            slots-addr
                            state-addr
                            capacity
                            slots-bytes
                            mutex-handle
                            items-handle
                            spaces-handle))))))))))))))

;: Send one string value and return whether the send succeeded.
(define (channel-string-send-value-ok?
  [channel : ChannelString]
  [value : String]) : bool
  (if (not
    (unsafe
      (semaphore-wait channel.spaces-handle)))
    false
    (if (not
      (unsafe
        (semaphore-wait channel.mutex-handle)))
      (begin
        (unsafe
          (semaphore-post channel.spaces-handle))
        false)
      (let
        [tail : i64
          (unsafe
            (read-i64 channel.state-addr 1))]
        (unsafe
          (write-string! channel.slots-addr tail value))
        (unsafe
          (write-i64!
            channel.state-addr
            1
            (channel-string-next-index channel tail)))
        (if (not
          (unsafe
            (semaphore-post channel.mutex-handle)))
          false
          (unsafe
            (semaphore-post channel.items-handle)))))))

;: Receive one string value, or return `fallback` on error.
(define (channel-string-recv-or [channel : ChannelString] [fallback : String]) : String
  (if (not
    (unsafe
      (semaphore-wait channel.items-handle)))
    fallback
    (if (not
      (unsafe
        (semaphore-wait channel.mutex-handle)))
      (begin
        (unsafe
          (semaphore-post channel.items-handle))
        fallback)
      (let
        [head : i64
          (unsafe
            (read-i64 channel.state-addr 0))]
        [value : String
          (unsafe
            (read-string channel.slots-addr head))]
        (unsafe
          (write-i64!
            channel.state-addr
            0
            (channel-string-next-index channel head)))
        (if (not
          (unsafe
            (semaphore-post channel.mutex-handle)))
          fallback
          (if (unsafe
            (semaphore-post channel.spaces-handle))
            value
            fallback))))))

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
  (test-assert (= i64-channel-raw-field-count 7))
  (test-assert (= channel-i64-pair-raw-field-count 7))
  (test-assert (= channel-string-raw-field-count 7))
  (test-assert (= mutex-raw-field-count 1))
  (test-assert (= mutex-registry-field-count 2))
  (test-assert (not (i64-channel-create-capacity-ok? 0)))
  (test-assert
    (not (i64-channel-create-capacity-ok? (+ channel-max-capacity 1))))
  (test-assert (not (channel-i64-pair-create-capacity-ok? 0)))
  (test-assert
    (not (channel-i64-pair-create-capacity-ok? (+ channel-max-capacity 1))))
  (test-assert (not (channel-string-create-capacity-ok? 0)))
  (test-assert
    (not (channel-string-create-capacity-ok? (+ channel-max-capacity 1)))))