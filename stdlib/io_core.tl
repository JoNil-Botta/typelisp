;# Private backing storage for stdlib.io file-handle state.
;#
;# This module keeps raw handle-table implementation details out of the public
;# `stdlib.io` module surface. User programs should import `stdlib.io`.
(import stdlib.byte_buf)

;: Runtime allocator binding used to allocate raw handle tables.
(extern (io-runtime-alloc [arg0 : i64]) : (MutPtr u8) (:symbol "tl_alloc"))

;: Runtime binding to create a fresh independent arena for the handle tables.
(extern (io-arena-make) : i64 (:symbol "tl_arena_make"))

;: Runtime binding for the current active arena handle.
(extern (io-arena-current) : i64 (:symbol "tl_arena_current"))

;: Runtime binding to switch the active arena.
(extern (io-arena-set [arg0 : i64]) : unit (:symbol "tl_arena_set"))

;: Maximum number of stdlib file handles tracked by the raw handle table.
(define io-file-handle-cap : i64
  1024)

;: Advance by one cache line of state words so successive independent opens
;: normally acquire and release different cache lines. The bounded scan
;: still visits every slot, regardless of the starting ticket.
(define io-file-ticket : u64
  (cast 0 : u64))

;: Only the initializer writes the table addresses. Every reader observes
;: publication (2) before touching a table, including the slot state words.
(define io-file-publication : i64
  0)

;: Integer address of the file descriptor table, initialized lazily.
(define io-file-fds-addr : u64
  (cast 0 : u64))

;: Integer address of the file mode table, initialized lazily.
(define io-file-modes-addr : u64
  (cast 0 : u64))

;: Integer address of the file handle state table, initialized lazily.
(define io-file-states-addr : u64
  (cast 0 : u64))

;: Integer address of the per-slot generation table, initialized lazily.
(define io-file-generations-addr : u64
  (cast 0 : u64))

;: Integer address of the file EOF state table, initialized lazily.
(define io-file-eofs-addr : u64
  (cast 0 : u64))

;: Integer address of the cached-read readiness table, initialized lazily.
(define io-file-last-ready-addr : u64
  (cast 0 : u64))

;: Integer address of the cached-read byte table, initialized lazily.
(define io-file-last-bytes-addr : u64
  (cast 0 : u64))

;: Raw table access requires completed initialization, an in-range slot, and
;: the appropriate live-slot ownership. These helpers carry unsafe declaration
;: metadata so importing this implementation module cannot bypass that proof.
;: Return the raw file descriptor table pointer after external initialization.
(unsafe
  (define (io-file-fds-ptr) : (MutPtr i64)
    (unsafe
      (int->ptr io-file-fds-addr : (MutPtr i64)))))

;: Return the raw file mode table pointer.
(unsafe
  (define (io-file-modes-ptr) : (MutPtr i64)
    (unsafe
      (int->ptr io-file-modes-addr : (MutPtr i64)))))

;: Return the raw file handle state table pointer.
(unsafe
  (define (io-file-states-ptr) : (MutPtr i64)
    (unsafe
      (int->ptr io-file-states-addr : (MutPtr i64)))))

;: Return the raw per-slot generation table pointer.
(unsafe
  (define (io-file-generations-ptr) : (MutPtr i64)
    (unsafe
      (int->ptr io-file-generations-addr : (MutPtr i64)))))

;: Return the raw file EOF state table pointer.
(unsafe
  (define (io-file-eofs-ptr) : (MutPtr bool)
    (unsafe
      (int->ptr io-file-eofs-addr : (MutPtr bool)))))

;: Return the raw cached-read readiness table pointer.
(unsafe
  (define (io-file-last-ready-ptr) : (MutPtr bool)
    (unsafe
      (int->ptr io-file-last-ready-addr : (MutPtr bool)))))

;: Return the raw cached-read byte table pointer.
(unsafe
  (define (io-file-last-bytes-ptr) : (MutPtr byte_buf.ByteBuf)
    (unsafe
      (int->ptr io-file-last-bytes-addr : (MutPtr byte_buf.ByteBuf)))))

;: Convert a mutable byte pointer into an integer address for global storage.
(unsafe
  (define (io-file-ptr-addr [ptr : (MutPtr u8)]) : u64
    (unsafe
      (ptr->int (ptr-cast ptr : (Ptr u8))))))

;: Read an i64 from a raw table at `index`.
(unsafe
  (define (io-file-i64-ref [items : (MutPtr i64)] [index : i64]) : i64
    (unsafe
      (ptr-read (ptr-cast (ptr-offset items index) : (Ptr i64))))))

;: Write an i64 to a raw table at `index`.
(unsafe
  (define (io-file-i64-set! [items : (MutPtr i64)] [index : i64] [value : i64]) : unit
    (unsafe
      (ptr-write! (ptr-offset items index) value))))

;: Read a bool from a raw table at `index`.
(unsafe
  (define (io-file-bool-ref [items : (MutPtr bool)] [index : i64]) : bool
    (unsafe
      (ptr-read (ptr-cast (ptr-offset items index) : (Ptr bool))))))

;: Write a bool to a raw table at `index`.
(unsafe
  (define (io-file-bool-set!
    [items : (MutPtr bool)]
    [index : i64]
    [value : bool]) : unit
    (unsafe
      (ptr-write! (ptr-offset items index) value))))

;: Read a byte buffer from a raw table at `index`.
(unsafe
  (define (io-file-byte-buf-ref
    [items : (MutPtr byte_buf.ByteBuf)]
    [index : i64]) : byte_buf.ByteBuf
    (unsafe
      (ptr-read (ptr-cast (ptr-offset items index) : (Ptr byte_buf.ByteBuf))))))

;: Write a byte buffer to a raw table at `index`.
(unsafe
  (define (io-file-byte-buf-set!
    [items : (MutPtr byte_buf.ByteBuf)]
    [index : i64]
    [value : byte_buf.ByteBuf]) : unit
    (unsafe
      (ptr-write! (ptr-offset items index) value))))

;: Clear all per-handle table state for a closed or reusable handle slot.
(unsafe
  (define (io-file-handle-clear! [handle : i64]) : unit
    (unsafe
      (io-file-i64-set! (io-file-fds-ptr) handle 0)
      (io-file-i64-set! (io-file-modes-ptr) handle 0)
      (io-file-bool-set! (io-file-eofs-ptr) handle false)
      ;; The cache borrows the last reader's arena. Invalidate its presence
      ;; without reading its descriptor or allocating in the closer's arena.
      (io-file-bool-set! (io-file-last-ready-ptr) handle false))))

;: A free slot has no live descriptor and can be reserved by an opener.
(define io-file-free : i64
  0)

;: An open slot publishes the descriptor, mode, EOF and read cache.
(define io-file-open : i64
  1)

;: The opener owns this slot until it publishes success or rolls back to free.
(define io-file-reserved : i64
  2)

;: One operation owns the open slot until it finishes or closes the file.
(define io-file-busy : i64
  3)

;: A slot whose last generation was issued is never reserved again.
(define io-file-retired : i64
  4)

;: Largest generation a slot issues. A handle token packs its generation above
;: the slot index, so every token stays positive and below `i64` overflow.
(define io-file-max-generation : i64
  9007199254740991)

;: Slot index named by a handle token, or 0 for a non-positive token.
(define (io-file-token-slot [token : i64]) : i64
  (if (> token 0)
    (% token io-file-handle-cap)
    0))

;: Generation named by a handle token, or 0 for a non-positive token.
(define (io-file-token-generation [token : i64]) : i64
  (if (> token 0)
    (/ token io-file-handle-cap)
    0))

;: Publish a reserved slot as open under its next generation and return the
;: handle token naming exactly that generation. Generations are nonzero and
;: never wrap: release retires the slot after its last generation.
(unsafe
  (define (io-file-publish! [raw : i64]) : i64
    (let
      [generation : i64
        (+
          (unsafe
            (io-file-i64-ref (io-file-generations-ptr) raw))
          1)]
      (unsafe
        (io-file-i64-set! (io-file-generations-ptr) raw generation))
      (unsafe
        (io-file-set-state! raw io-file-open))
      (+ (* generation io-file-handle-cap) raw))))

;: Release a closed slot. A slot that issued its last generation is retired so
;: no later handle can carry a generation a stale token already names.
(unsafe
  (define (io-file-release! [raw : i64]) : unit
    (unsafe
      (io-file-set-state!
        raw
        (if (>=
          (io-file-i64-ref (io-file-generations-ptr) raw)
          io-file-max-generation)
          io-file-retired
          io-file-free)))))

;: Caller owns this in-range slot. Publish its completed transition.
(unsafe
  (define (io-file-set-state! [raw : i64] [state : i64]) : unit
    (unsafe
      (atomic-store! (ptr-offset (io-file-states-ptr) raw) state))))

;: Reserve a slot before its opener calls the host. A busy slot is skipped.
(unsafe
  (define (io-file-alloc-handle!) : i64
    (io-file-table-init!)
    (let
      [ticket : u64
        (unsafe
          (atomic-fetch-add! (ptr-addr-of io-file-ticket) (cast 8 : u64)))]
      [slots : i64 (- io-file-handle-cap 1)]
      [raw : i64 (+ 1 (cast (% ticket (cast slots : u64)) : i64))]
      [remaining : i64 slots]
      (while (> remaining 0)
        (when
          (=
            (unsafe
              (atomic-cas!
                (ptr-offset (io-file-states-ptr) raw)
                io-file-free
                io-file-reserved))
            io-file-free)
          (return raw))
        (+= raw 1)
        (when (= raw io-file-handle-cap) (set! raw 1))
        (-= remaining 1))
      -1)))

;: Observe publication of the initialized tables before accessing a slot.
(define (io-file-table-ready?) : bool
  (=
    (unsafe
      (atomic-load (ptr-addr-of io-file-publication)))
    2))

;; The table pointers are stored as raw integer addresses the region
;; checker cannot see, and this init can fire inside a (with-arena ...) region
;; (the batch compile driver scopes each entry). Allocate the tables in a
;; dedicated persistent arena so a region reset cannot reclaim them; the
;; active arena is restored before returning.
;: Lazily allocate and zero the raw file-handle tables in a persistent arena.
(define (io-file-table-init!) : unit
  (let
    [word : (MutPtr i64)
      (unsafe
        (ptr-addr-of io-file-publication))]
    (when (io-file-table-ready?) (return unit))
    (unless
      (=
        (unsafe
          (atomic-cas! word 0 1))
        0)
      (while (not (io-file-table-ready?))
        unit)
      (return unit))
    (let
      [table-arena : i64 (io-arena-make)]
      [prev-arena : i64 (io-arena-current)]
      [_switched : unit (io-arena-set table-arena)]
      [fds : (MutPtr i64)
        (unsafe
          (ptr-cast (io-runtime-alloc 8192) : (MutPtr i64)))]
      [modes : (MutPtr i64)
        (unsafe
          (ptr-cast (io-runtime-alloc 8192) : (MutPtr i64)))]
      [states : (MutPtr i64)
        (unsafe
          (ptr-cast (io-runtime-alloc 8192) : (MutPtr i64)))]
      [generations : (MutPtr i64)
        (unsafe
          (ptr-cast (io-runtime-alloc 8192) : (MutPtr i64)))]
      [eofs : (MutPtr bool)
        (unsafe
          (ptr-cast (io-runtime-alloc 1024) : (MutPtr bool)))]
      [last-ready : (MutPtr bool)
        (unsafe
          (ptr-cast (io-runtime-alloc 1024) : (MutPtr bool)))]
      [last-bytes : (MutPtr byte_buf.ByteBuf)
        (unsafe
          (ptr-cast (io-runtime-alloc 16384) : (MutPtr byte_buf.ByteBuf)))]
      [_restored : unit (io-arena-set prev-arena)]
      [i : i64 0]
      (set!
        io-file-fds-addr
        (unsafe
          (io-file-ptr-addr
            (unsafe
              (ptr-cast fds : (MutPtr u8))))))
      (set!
        io-file-modes-addr
        (unsafe
          (io-file-ptr-addr
            (unsafe
              (ptr-cast modes : (MutPtr u8))))))
      (set!
        io-file-states-addr
        (unsafe
          (io-file-ptr-addr
            (unsafe
              (ptr-cast states : (MutPtr u8))))))
      (set!
        io-file-generations-addr
        (unsafe
          (io-file-ptr-addr
            (unsafe
              (ptr-cast generations : (MutPtr u8))))))
      (set!
        io-file-eofs-addr
        (unsafe
          (io-file-ptr-addr
            (unsafe
              (ptr-cast eofs : (MutPtr u8))))))
      (set!
        io-file-last-ready-addr
        (unsafe
          (io-file-ptr-addr
            (unsafe
              (ptr-cast last-ready : (MutPtr u8))))))
      (set!
        io-file-last-bytes-addr
        (unsafe
          (io-file-ptr-addr
            (unsafe
              (ptr-cast last-bytes : (MutPtr u8))))))
      (while (< i io-file-handle-cap)
        (unsafe
          (io-file-i64-set! (io-file-fds-ptr) i 0))
        (unsafe
          (io-file-i64-set! (io-file-modes-ptr) i 0))
        (unsafe
          (io-file-i64-set! (io-file-states-ptr) i 0))
        (unsafe
          (io-file-i64-set! (io-file-generations-ptr) i 0))
        (unsafe
          (io-file-bool-set! (io-file-eofs-ptr) i false))
        (unsafe
          (io-file-bool-set! (io-file-last-ready-ptr) i false))
        (set! i (+ i 1)))
      (unsafe
        (atomic-store! word 2)))))

;: Claim the live slot a handle token names for a single operation. Only
;: contenders on that slot wait. The claim succeeds only when the slot still
;: holds the token's exact generation, so a stale token never reaches a later
;: file in a reused slot. Callers must finish all table access before
;: releasing the slot.
(unsafe
  (define (io-file-acquire! [token : i64]) : bool
    (let
      [raw : i64 (io-file-token-slot token)]
      [generation : i64 (io-file-token-generation token)]
      (when (or (<= raw 0) (<= generation 0)) (return false))
      (unless (io-file-table-ready?) (return false))
      (let
        [word : (MutPtr i64)
          (unsafe
            (ptr-offset (io-file-states-ptr) raw))]
        [state : i64
          (unsafe
            (atomic-cas! word io-file-open io-file-busy))]
        (while (= state io-file-busy)
          (set!
            state
            (unsafe
              (atomic-cas! word io-file-open io-file-busy))))
        (when (!= state io-file-open) (return false))
        (when
          (!=
            (unsafe
              (io-file-i64-ref (io-file-generations-ptr) raw))
            generation)
          (unsafe
            (io-file-set-state! raw io-file-open))
          (return false))
        true))))

;: Return a snapshot of whether `token` names an open slot's live generation.
;: Access to slot data still requires acquire.
(define (io-file-valid-handle? [token : i64]) : bool
  (let
    [raw : i64 (io-file-token-slot token)]
    (when (<= raw 0) (return false))
    (unless (io-file-table-ready?) (return false))
    (let
      [state : i64
        (unsafe
          (atomic-load (ptr-offset (io-file-states-ptr) raw)))]
      (and
        (or (= state io-file-open) (= state io-file-busy))
        (=
          (unsafe
            (atomic-load (ptr-offset (io-file-generations-ptr) raw)))
          (io-file-token-generation token))))))