;# Internal to the socket and local IPC adapters: the generation-checked slot
;# table that keeps host resources away from the tokens the contract sees.
;#
;# Each adapter owns one `SlotTable` of `slot-capacity` slots. A slot holds a
;# generation/phase/lease word and a poison word, then `payload` words of the
;# adapter's own (a descriptor; a pipe, its event and its allocation). The
;# contract sees only a token encoding a slot and that slot's generation, so a
;# stale or forged token never reaches a resource.
;#
;# A construction attempt reserves a free slot, stores its payload words and
;# publishes them under the slot's next generation. Every operation leases the
;# slot across its host call. Close moves the slot to closing first; whoever
;# then sees no lease left wins the close claim, `token-close!` or the last
;# `lease-release!`, which report the win to their caller. The winner releases
;# the adapter's resources once and then calls `slot-free!`. Nothing here
;# touches a host resource.
;#
;# The table is allocated once in the owning adapter's arena; no other
;# operation allocates.
;: Slots in a table: the most connections one adapter holds at once.
(define slot-capacity : i64
  256)

;: Words every slot holds before its payload: state and poison.
(define header-words : i64
  2)

;: Header word indexes.
(define word-state : i64
  0)

;: See `word-state`.
(define word-poison : i64
  1)

;: Slot states, the low three bits of the state word; the next 16 bits count leases,
;: and the upper bits encode the generation. Free and reserved slots own nothing; a live slot can be
;: leased; a closing slot waits for its last lease; exactly one party claims
;: the close; a retired slot exhausted its generations.
(define state-free : i64
  0)

;: See `state-free`.
(define state-reserved : i64
  1)

;: See `state-free`.
(define state-live : i64
  2)

;: See `state-free`.
(define state-closing : i64
  3)

;: See `state-free`.
(define state-close-claimed : i64
  4)

;: See `state-free`.
(define state-retired : i64
  5)

;: One generation spans eight phases and 65536 lease counts.
(define generation-stride : i64
  524288)

;: Largest generation whose complete state word fits in a signed i64.
(define generation-max : i64
  17592186044415)

;: Poison: none; the resource is still the adapter's but its results are
;: corrupt; the resource is not valid any more and must never be released.
(define poison-none : i64
  0)

;: See `poison-none`.
(define poison-corrupt : i64
  1)

;: See `poison-none`.
(define poison-lost : i64
  2)

;: `lease-acquire` result for a stale, closed or forged token.
(define lease-stale : i64
  -1)

;: `lease-acquire` result for a poisoned slot.
(define lease-poisoned : i64
  -2)

;: Contended exclusive acquisition or a shared lease count at capacity.
(define lease-busy : i64
  -3)

;: `lease-acquire` result when a poisoned token was revoked and the failed attempt's own
;: release won the close claim: the caller must finish that close.
(define lease-claimed : i64
  -4)

;: `token-close!` result for a stale, closed or forged token.
(define close-stale : i64
  -1)

;: `token-close!` result when a lease is still held: its release performs the
;: close.
(define close-deferred : i64
  -2)

;: Word storage of one adapter's slots.
(defstruct SlotTable
  (words (__tl_dyn-array i64))
  (width i64))

;: A free table whose slots carry `payload` adapter words each.
(define (make-table [payload : i64]) : SlotTable
  (SlotTable
    (__tl_make-array i64 (* slot-capacity (+ header-words payload)))
    (+ header-words payload)))

;: One header word of one slot.
(unsafe
  (define (header-word [table : (& SlotTable)] [slot : i64] [field : i64]) : (MutPtr
      i64)
    (unsafe
      (ptr-offset (__tl_array-data table.words) (+ (* slot table.width) field)))))

;: One payload word of one slot.
(unsafe
  (define (slot-word [table : (& SlotTable)] [slot : i64] [field : i64]) : (MutPtr
      i64)
    (unsafe
      (header-word table slot (+ header-words field)))))

;: Atomically read one payload word of one slot.
(unsafe
  (define (slot-get [table : (& SlotTable)] [slot : i64] [field : i64]) : i64
    (unsafe
      (atomic-load (slot-word table slot field)))))

;: Atomically store one payload word of one slot.
(unsafe
  (define (slot-set!
    [table : (& SlotTable)]
    [slot : i64]
    [field : i64]
    [value : i64]) : unit
    (unsafe
      (atomic-store! (slot-word table slot field) value))))

;: The slot's current state word.
(unsafe
  (define (slot-state [table : (& SlotTable)] [slot : i64]) : i64
    (unsafe
      (atomic-load (header-word table slot word-state)))))

;: The slot's current poison.
(unsafe
  (define (slot-poison [table : (& SlotTable)] [slot : i64]) : i64
    (unsafe
      (atomic-load (header-word table slot word-poison)))))

;: True when the slot is free.
(unsafe
  (define (slot-free? [table : (& SlotTable)] [slot : i64]) : bool
    (=
      (%
        (unsafe
          (slot-state table slot))
        8)
      state-free)))

;: The state word for `generation` and `state`.
(define (state-word [generation : i64] [state : i64]) : i64
  (+ (* generation generation-stride) state))

;: Reserve a free slot for one construction attempt, or -1 when none is free.
(unsafe
  (define (slot-reserve! [table : (& SlotTable)]) : i64
    (let
      [slot : i64 0]
      [found : i64 -1]
      (while (and (< found 0) (< slot slot-capacity))
        (let
          [word : i64
            (unsafe
              (slot-state table slot))]
          (if (and
            (= (% word 8) state-free)
            (=
              (unsafe
                (atomic-cas!
                  (header-word table slot word-state)
                  word
                  (+ (- word state-free) state-reserved)))
              word))
            (set! found slot)
            unit)
          (set! slot (+ slot 1))))
      found)))

;: Return a reserved slot that published nothing.
(unsafe
  (define (slot-unreserve! [table : (& SlotTable)] [slot : i64]) : unit
    (unsafe
      (atomic-store!
        (header-word table slot word-state)
        (-
          (unsafe
            (slot-state table slot))
          state-reserved)))))

;: Publish the payload words already stored in a reserved slot under the
;: slot's next generation and return its token, or -1 after retiring a slot
;: whose generations are exhausted; the caller then still owns its resources.
(unsafe
  (define (slot-publish! [table : (& SlotTable)] [slot : i64]) : i64
    (let
      [generation : i64
        (+
          (/
            (unsafe
              (slot-state table slot))
            generation-stride)
          1)]
      (if (> generation generation-max)
        (begin
          (unsafe
            (atomic-store!
              (header-word table slot word-state)
              (state-word (- generation 1) state-retired)))
          -1)
        (begin
          (unsafe
            (atomic-store! (header-word table slot word-poison) poison-none))
          (unsafe
            (atomic-store!
              (header-word table slot word-state)
              (state-word generation state-live)))
          (+ (* generation slot-capacity) slot))))))

;: Slot of a token.
(define (token-slot [token : i64]) : i64
  (% token slot-capacity))

;: The live state word a token names, or -1 for a value no publish returns.
(define (token-word [token : i64]) : i64
  (if (or (< token slot-capacity) (> (/ token slot-capacity) generation-max))
    -1
    (state-word (/ token slot-capacity) state-live)))

;: Remove the lease count to compare the generation and phase together.
(define (generation-phase [word : i64]) : i64
  (+ (- word (% word generation-stride)) (% word 8)))

;: Drop a held lease and claim cleanup in the same transition if it is the
;: last lease of a revoked generation. No slot accesses follow a losing release.
(unsafe
  (define (lease-release! [table : (& SlotTable)] [slot : i64]) : bool
    (let
      [state
        (unsafe
          (header-word table slot word-state))]
      (while true
        (let
          [word
            (unsafe
              (atomic-load state))]
          [claim? (= (% word generation-stride) (+ state-closing 8))]
          [next
            (if claim?
              (state-word (/ word generation-stride) state-close-claimed)
              (- word 8))]
          (when
            (=
              (unsafe
                (atomic-cas! state word next))
              word)
            (return claim?))))
      false)))

;: Drop the lease of a failed `lease-acquire` and return `failure`, or
;: `lease-claimed` when that release won the close claim.
(unsafe
  (define (lease-fail [table : (& SlotTable)] [slot : i64] [failure : i64]) : i64
    (if (unsafe
      (lease-release! table slot))
      lease-claimed
      failure)))

;: A successful CAS pins exactly this live generation through the host call.
(unsafe
  (define (lease-acquire
    [table : (& SlotTable)]
    [token : i64]
    [exclusive? : bool]) : i64
    (let
      [expected (token-word token)]
      [slot (token-slot token)]
      (when (< expected 0) (return lease-stale))
      (let
        [state
          (unsafe
            (header-word table slot word-state))]
        (while true
          (let
            [word
              (unsafe
                (atomic-load state))]
            [count (/ (% word generation-stride) 8)]
            (unless (= (generation-phase word) expected) (return lease-stale))
            (when (and exclusive? (> count 0)) (return lease-busy))
            (when (= count 65535) (return lease-busy))
            (when
              (=
                (unsafe
                  (atomic-cas! state word (+ word 8)))
                word)
              (if (=
                (unsafe
                  (slot-poison table slot))
                poison-none)
                (return slot)
                (return
                  (unsafe
                    (lease-fail table slot lease-poisoned))))))))
      lease-stale)))

;: Raise the poison of a leased slot. Poison only rises, so a racing forged
;: lease can never turn a lost resource back into one the adapter would
;: release.
(unsafe
  (define (slot-poison! [table : (& SlotTable)] [slot : i64] [poison : i64]) : unit
    (let
      [current : i64
        (unsafe
          (slot-poison table slot))]
      (while (> poison current)
        (let
          [seen : i64
            (unsafe
              (atomic-cas! (header-word table slot word-poison) current poison))]
          (set!
            current
            (if (= seen current)
              poison
              seen)))))))

;: Start closing the connection a token names. The slot stops accepting leases
;: first. The result is the slot when no lease is held and the caller won the
;: close claim, so it must release the slot's resources and call `slot-free!`;
;: `close-deferred` when a lease's release performs the close; `close-stale`
;: for a stale, closed or forged token.
(unsafe
  (define (token-close! [table : (& SlotTable)] [token : i64]) : i64
    (let
      [live (token-word token)]
      [slot (token-slot token)]
      (when (< live 0) (return close-stale))
      (let
        [state
          (unsafe
            (header-word table slot word-state))]
        (while true
          (let
            [word
              (unsafe
                (atomic-load state))]
            [idle? (= word live)]
            (unless (= (generation-phase word) live) (return close-stale))
            (let
              [phase
                (if idle?
                  state-close-claimed
                  state-closing)]
              (when
                (=
                  (unsafe
                    (atomic-cas! state word (+ (- word state-live) phase)))
                  word)
                (return
                  (if idle?
                    slot
                    close-deferred)))))))
      close-stale)))

;: Finish the close of a slot whose claim the caller won, after the adapter
;: released its resources: clear the payload and poison and free the slot for
;: its next generation.
(unsafe
  (define (slot-free! [table : (& SlotTable)] [slot : i64]) : unit
    (let
      [field : i64 0]
      [word : i64
        (unsafe
          (slot-state table slot))]
      (while (< (+ header-words field) table.width)
        (unsafe
          (slot-set! table slot field 0))
        (set! field (+ field 1)))
      (unsafe
        (atomic-store! (header-word table slot word-poison) poison-none))
      (unsafe
        (atomic-store!
          (header-word table slot word-state)
          (+ (- word state-close-claimed) state-free))))))