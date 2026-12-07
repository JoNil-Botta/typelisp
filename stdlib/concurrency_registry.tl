;# Shared generation-checked authority for native concurrency resources.
;#
;# The registry is deliberately independent of thread and sync OS operations.
;# A resource row owns up to seven raw words, and any number of distinct issued
;# Box authorities can name it. Both the Box address and the slot generation
;# must match before an authority can lease or close a resource. A caller that
;# safely constructs a Box containing a guessed scalar gains no authority.
;#
;# Native adapters are unsafe: they must register only fully constructed
;# resources, release every successful lease, and destroy a detached close
;# claim exactly once. No raw word is exposed by a safe function. Issued Box
;# storage follows the caller's active arena; a cross-thread wrapper must issue
;# in its own spanning atomic arena and keep that owner live through close.
;: One move-only, source-constructible but non-forgeable issued authority.
(defstruct ConcurrencyAuthority
  (:cleanup cleanup-concurrency-authority)
  (token (Box i64) (:cleanup concurrency-authority-token-cleanup)))

;: Checked share result. Sharing issues a fresh Box identity.
(defenum ConcurrencyShareResult
  (:cleanup cleanup-concurrency-share-result)
  (:must-use)
  (ConcurrencyShared ConcurrencyAuthority (:owned))
  (ConcurrencyShareErr))

;: An issued token Box before it is wrapped in a `ConcurrencyAuthority`. An
;: unsafe adapter that embeds the token in its own cleanup-owning value (a
;: mutex guard) takes this form and must revoke it exactly once with
;: `concurrency-authority-token-cleanup`.
(defenum ConcurrencyTokenResult
  (:must-use)
  (ConcurrencyToken (Box i64))
  (ConcurrencyTokenErr))

;: Internal snapshot returned with a live lease. Raw fields are unsafe-only.
(defstruct ConcurrencyLease
  (ok bool)
  (resource-slot i64)
  (resource-generation i64)
  (family i64)
  (field-count i64)
  (field0 i64)
  (field1 i64)
  (field2 i64)
  (field3 i64)
  (field4 i64)
  (field5 i64)
  (field6 i64)
  (ownership-marker String))

;: Internal exact-once detached resource returned by a successful close.
(defstruct ConcurrencyClaim
  (ok bool)
  (family i64)
  (field-count i64)
  (field0 i64)
  (field1 i64)
  (field2 i64)
  (field3 i64)
  (field4 i64)
  (field5 i64)
  (field6 i64)
  (ownership-marker String))

;: Bounded registry occupancy; Box storage follows each authority's arena.
(defstruct ConcurrencyStats
  (live-resources i64)
  (live-authorities i64)
  (retired-resources i64)
  (retired-authorities i64)
  (active-leases i64))

;: The registry bounds retained memory even when callers retain stale values.
(define concurrency-resource-capacity : i64
  1024)

;: Maximum number of simultaneously issued authority identities.
(define concurrency-authority-capacity : i64
  4096)

;: Last resource generation before permanently retiring a slot.
(define concurrency-max-resource-generation : i64
  9007199254740990)

;: Last authority generation before permanently retiring a slot.
(define concurrency-max-authority-generation : i64
  2251799813685246)

;: Family tags checked by each future safe wrapper.
(define concurrency-family-thread : i64
  1)

;: Registry family assigned to semaphore resources.
(define concurrency-family-semaphore : i64
  2)

;: Allocate one initialized program-lifetime registry table.
(unsafe
  (define (concurrency-make-table [count : i64]) : (MutPtr i64)
    (let
      [items : (__tl_dyn-array i64) (__tl_make-array i64 count)]
      (unsafe
        (__tl_array-data items)))))

;: Resource state: 0 free, 1 live, 2 permanently exhausted, 3 reserved by an
;: adapter that has not published its fields yet, 4 closing: its single closer
;: waits for existing leases to drain. Only live rows validate, so no token can
;: lease, share or close a reserved or closing row.
(define concurrency-resource-state : (MutPtr i64)
  (unsafe
    (concurrency-make-table concurrency-resource-capacity)))

;: Generation counters invalidate stale resource-slot references.
(define concurrency-resource-generation : (MutPtr i64)
  (unsafe
    (concurrency-make-table concurrency-resource-capacity)))

;: Family tags prevent authorities from crossing resource kinds.
(define concurrency-resource-family : (MutPtr i64)
  (unsafe
    (concurrency-make-table concurrency-resource-capacity)))

;: Number of live raw words in each resource row.
(define concurrency-resource-field-count : (MutPtr i64)
  (unsafe
    (concurrency-make-table concurrency-resource-capacity)))

;: Outstanding leases that must drain before close can detach a row.
(define concurrency-resource-leases : (MutPtr i64)
  (unsafe
    (concurrency-make-table concurrency-resource-capacity)))

;: Linked-list head for each resource's issued authorities.
(define concurrency-resource-authority-head : (MutPtr i64)
  (unsafe
    (concurrency-make-table concurrency-resource-capacity)))

;: Seven raw words reserved per resource for native adapter payloads.
(define concurrency-resource-fields : (MutPtr i64)
  (unsafe
    (concurrency-make-table (* concurrency-resource-capacity 7))))

;: Authority state: 0 free, 1 live, 2 permanently exhausted.
(define concurrency-authority-state : (MutPtr i64)
  (unsafe
    (concurrency-make-table concurrency-authority-capacity)))

;: Generation counters invalidate reused authority slots.
(define concurrency-authority-generation : (MutPtr i64)
  (unsafe
    (concurrency-make-table concurrency-authority-capacity)))

;: Backing Box address proving the authority was issued by this registry.
(define concurrency-authority-box-address : (MutPtr i64)
  (unsafe
    (concurrency-make-table concurrency-authority-capacity)))

;: Resource slot named by each live authority.
(define concurrency-authority-resource-slot : (MutPtr i64)
  (unsafe
    (concurrency-make-table concurrency-authority-capacity)))

;: Generation of the resource named by each authority.
(define concurrency-authority-resource-generation : (MutPtr i64)
  (unsafe
    (concurrency-make-table concurrency-authority-capacity)))

;: Next issued authority in a resource's linked list.
(define concurrency-authority-next : (MutPtr i64)
  (unsafe
    (concurrency-make-table concurrency-authority-capacity)))

;: Rotating resource-slot allocation cursor.
(define concurrency-next-resource : i64
  0)

;: Rotating authority-slot allocation cursor.
(define concurrency-next-authority : i64
  0)

;: Spin-lock word protecting all registry state.
(define concurrency-lock : i64
  0)

;: Registry word access requires the lock and a previously checked index.
(unsafe
  (define (concurrency-ref [table : (MutPtr i64)] [index : i64]) : i64
    (unsafe
      (ptr-read (ptr-cast (ptr-offset table index) : (Ptr i64))))))

(unsafe
  (define (concurrency-set! [table : (MutPtr i64)] [index : i64] [value : i64]) : unit
    (unsafe
      (ptr-write! (ptr-offset table index) value))))

(unsafe
  (define (concurrency-lock!) : unit
    (let
      [cell : (MutPtr i64)
        (unsafe
          (ptr-addr-of concurrency-lock))]
      (while (!=
        (unsafe
          (atomic-cas! cell 0 1))
        0)
        unit))))

(unsafe
  (define (concurrency-unlock!) : unit
    (unsafe
      (atomic-store! (ptr-addr-of concurrency-lock) 0))))

;: Find one reusable row, starting at a rotating cursor. The caller owns lock.
(unsafe
  (define (concurrency-find-free
    [states : (MutPtr i64)]
    [capacity : i64]
    [start : i64]) : i64
    (let
      [offset : i64 0]
      [found : i64 -1]
      (while (and (< offset capacity) (< found 0))
        (let
          [slot : i64 (% (+ start offset) capacity)]
          (if (=
            (unsafe
              (concurrency-ref states slot))
            0)
            (set! found slot)
            unit)
          (set! offset (+ offset 1))))
      found)))

;: Return the backing address of an owned Box without losing its owner.
(defstruct ConcurrencyBoxIdentity
  (box (Box i64))
  (address i64)
  (token i64))

;: Capture an owned Box together with its address and issued token.
(define (concurrency-owned-box-identity [box : (Box i64)]) : ConcurrencyBoxIdentity
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of box) : (Ptr i64))))]
    [token : i64 (deref box)]
    (ConcurrencyBoxIdentity box address token)))

;: The issued address of a borrowed token Box, without consuming it. The first
;: read follows the borrowed place; it does not dereference a raw OS pointer.
(define (concurrency-token-address [token : (& token (Box i64))]) : i64
  (let
    [place : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of token) : (Ptr i64))))]
    (unsafe
      (ptr-read (int->ptr (cast place : u64) : (Ptr i64))))))

;: Inspect a borrowed authority without consuming it.
(define (concurrency-authority-address
  [authority : (& authority ConcurrencyAuthority)]) : i64
  (concurrency-token-address (& authority.token)))

;: Read the scalar token from a borrowed issued authority.
(define (concurrency-authority-token
  [authority : (& authority ConcurrencyAuthority)]) : i64
  (deref authority.token))

;: Match an issued Box address under the lock without trusting its contents.
(unsafe
  (define (concurrency-authority-at-address? [slot : i64] [address : i64]) : bool
    (and
      (!= address 0)
      (>= slot 0)
      (< slot concurrency-authority-capacity)
      (=
        (unsafe
          (concurrency-ref concurrency-authority-state slot))
        1)
      (=
        (unsafe
          (concurrency-ref concurrency-authority-box-address slot))
        address))))

;: Find the identity being destroyed, even if safe code changed its Box value.
;: The token is only a fast slot hint here. A mismatched hint falls back to a
;: bounded address scan; access/share still require the token's generation.
(unsafe
  (define (concurrency-cleanup-authority-slot [token : i64] [address : i64]) : i64
    (let
      [hint : i64
        (if (> token 0)
          (% token concurrency-authority-capacity)
          -1)]
      (if (unsafe
        (concurrency-authority-at-address? hint address))
        hint
        (let
          [slot : i64 0]
          [found : i64 -1]
          (while (and (< slot concurrency-authority-capacity) (< found 0))
            (if (unsafe
              (concurrency-authority-at-address? slot address))
              (set! found slot)
              unit)
            (set! slot (+ slot 1)))
          found)))))

;: Dropping an issued Box removes its address from the registry before the
;: caller's arena may recycle that storage. A native adapter still owns the
;: resource cleanup policy; this hook only revokes one authority. The issued
;: address, not the caller-mutable scalar token, identifies the cleanup owner.
(define (concurrency-authority-token-cleanup [token-box : (Box i64)]) : unit
  (let
    [identity : ConcurrencyBoxIdentity
      (concurrency-owned-box-identity token-box)]
    (unsafe
      (concurrency-lock!))
    (let
      [slot : i64
        (unsafe
          (concurrency-cleanup-authority-slot identity.token identity.address))]
      (if (>= slot 0)
        (let
          [resource-slot : i64
            (unsafe
              (concurrency-ref concurrency-authority-resource-slot slot))]
          [resource-generation : i64
            (unsafe
              (concurrency-ref concurrency-authority-resource-generation slot))]
          (if (and
            (>= resource-slot 0)
            (< resource-slot concurrency-resource-capacity)
            (=
              (unsafe
                (concurrency-ref concurrency-resource-state resource-slot))
              1)
            (=
              (unsafe
                (concurrency-ref concurrency-resource-generation resource-slot))
              resource-generation))
            (let
              [current : i64
                (unsafe
                  (concurrency-ref
                    concurrency-resource-authority-head
                    resource-slot))]
              [previous : i64 -1]
              (while (and (>= current 0) (!= current slot))
                (set! previous current)
                (set!
                  current
                  (unsafe
                    (concurrency-ref concurrency-authority-next current))))
              (if (= current slot)
                (let
                  [next : i64
                    (unsafe
                      (concurrency-ref concurrency-authority-next slot))]
                  (if (< previous 0)
                    (unsafe
                      (concurrency-set!
                        concurrency-resource-authority-head
                        resource-slot
                        next))
                    (unsafe
                      (concurrency-set!
                        concurrency-authority-next
                        previous
                        next))))
                unit))
            unit)
          (unsafe
            (concurrency-set! concurrency-authority-state slot 0))
          (unsafe
            (concurrency-set! concurrency-authority-box-address slot 0))
          (unsafe
            (concurrency-set! concurrency-authority-resource-slot slot -1))
          (unsafe
            (concurrency-set! concurrency-authority-resource-generation slot 0))
          (unsafe
            (concurrency-set! concurrency-authority-next slot -1)))
        unit))
    (unsafe
      (concurrency-unlock!))))

;: Validate one issued authority and family while holding the registry lock.
;: Returns the resource slot or -1. No resource field is read on failure.
(unsafe
  (define (concurrency-validated-resource
    [token : i64]
    [box-address : i64]
    [family : i64]) : i64
    (if (or (<= token 0) (= box-address 0))
      -1
      (let
        [authority-slot : i64 (% token concurrency-authority-capacity)]
        [authority-generation : i64 (/ token concurrency-authority-capacity)]
        (if (or
          (<= authority-generation 0)
          (!=
            (unsafe
              (concurrency-ref concurrency-authority-state authority-slot))
            1)
          (!=
            (unsafe
              (concurrency-ref concurrency-authority-generation authority-slot))
            authority-generation)
          (!=
            (unsafe
              (concurrency-ref concurrency-authority-box-address authority-slot))
            box-address))
          -1
          (let
            [resource-slot : i64
              (unsafe
                (concurrency-ref
                  concurrency-authority-resource-slot
                  authority-slot))]
            [resource-generation : i64
              (unsafe
                (concurrency-ref
                  concurrency-authority-resource-generation
                  authority-slot))]
            (if (or
              (< resource-slot 0)
              (>= resource-slot concurrency-resource-capacity)
              (!=
                (unsafe
                  (concurrency-ref concurrency-resource-state resource-slot))
                1)
              (!=
                (unsafe
                  (concurrency-ref
                    concurrency-resource-generation
                    resource-slot))
                resource-generation)
              (!=
                (unsafe
                  (concurrency-ref concurrency-resource-family resource-slot))
                family))
              -1
              resource-slot)))))))

;: Issue an authority token for a known live resource while holding the lock.
;: The caller has already reserved/validated that resource. A failed issue
;: leaves it unchanged; register must then free its reserved row.
(unsafe
  (define (concurrency-issue-token [resource-slot : i64]) : ConcurrencyTokenResult
    (let
      [slot : i64
        (unsafe
          (concurrency-find-free
            concurrency-authority-state
            concurrency-authority-capacity
            concurrency-next-authority))]
      (if (< slot 0)
        (ConcurrencyTokenErr)
        (let
          [generation : i64
            (+
              1
              (unsafe
                (concurrency-ref concurrency-authority-generation slot)))]
          (if (> generation concurrency-max-authority-generation)
            (begin
              (unsafe
                (concurrency-set! concurrency-authority-state slot 2))
              (unsafe
                (concurrency-issue-token resource-slot)))
            (let
              [token : i64
                (+ (* generation concurrency-authority-capacity) slot)]
              [identity : ConcurrencyBoxIdentity
                (concurrency-owned-box-identity (box token))]
              (unsafe
                (concurrency-set!
                  concurrency-authority-generation
                  slot
                  generation))
              (unsafe
                (concurrency-set!
                  concurrency-authority-box-address
                  slot
                  identity.address))
              (unsafe
                (concurrency-set!
                  concurrency-authority-resource-slot
                  slot
                  resource-slot))
              (unsafe
                (concurrency-set!
                  concurrency-authority-resource-generation
                  slot
                  (unsafe
                    (concurrency-ref
                      concurrency-resource-generation
                      resource-slot))))
              (unsafe
                (concurrency-set!
                  concurrency-authority-next
                  slot
                  (unsafe
                    (concurrency-ref
                      concurrency-resource-authority-head
                      resource-slot))))
              (unsafe
                (concurrency-set!
                  concurrency-resource-authority-head
                  resource-slot
                  slot))
              (unsafe
                (concurrency-set! concurrency-authority-state slot 1))
              (set!
                concurrency-next-authority
                (% (+ slot 1) concurrency-authority-capacity))
              (ConcurrencyToken identity.box))))))))

;: Reserve and fill one resource row in `state` (1 live or 3 reserved) while
;: holding the lock, returning its slot or -1. The row has no issued authority
;: yet.
(unsafe
  (define (concurrency-locked-register-row
    [state : i64]
    [family : i64]
    [field-count : i64]
    [field0 : i64]
    [field1 : i64]
    [field2 : i64]
    [field3 : i64]
    [field4 : i64]
    [field5 : i64]
    [field6 : i64]) : i64
    (let
      [slot : i64
        (unsafe
          (concurrency-find-free
            concurrency-resource-state
            concurrency-resource-capacity
            concurrency-next-resource))]
      (if (< slot 0)
        -1
        (let
          [generation : i64
            (+
              1
              (unsafe
                (concurrency-ref concurrency-resource-generation slot)))]
          (if (> generation concurrency-max-resource-generation)
            (begin
              (unsafe
                (concurrency-set! concurrency-resource-state slot 2))
              (unsafe
                (concurrency-locked-register-row
                  state
                  family
                  field-count
                  field0
                  field1
                  field2
                  field3
                  field4
                  field5
                  field6)))
            (begin
              (unsafe
                (concurrency-set!
                  concurrency-resource-generation
                  slot
                  generation))
              (unsafe
                (concurrency-set! concurrency-resource-family slot family))
              (unsafe
                (concurrency-set!
                  concurrency-resource-field-count
                  slot
                  field-count))
              (unsafe
                (concurrency-set! concurrency-resource-leases slot 0))
              (unsafe
                (concurrency-set! concurrency-resource-authority-head slot -1))
              (unsafe
                (concurrency-set!
                  concurrency-resource-fields
                  (+ (* slot 7) 0)
                  field0))
              (unsafe
                (concurrency-set!
                  concurrency-resource-fields
                  (+ (* slot 7) 1)
                  field1))
              (unsafe
                (concurrency-set!
                  concurrency-resource-fields
                  (+ (* slot 7) 2)
                  field2))
              (unsafe
                (concurrency-set!
                  concurrency-resource-fields
                  (+ (* slot 7) 3)
                  field3))
              (unsafe
                (concurrency-set!
                  concurrency-resource-fields
                  (+ (* slot 7) 4)
                  field4))
              (unsafe
                (concurrency-set!
                  concurrency-resource-fields
                  (+ (* slot 7) 5)
                  field5))
              (unsafe
                (concurrency-set!
                  concurrency-resource-fields
                  (+ (* slot 7) 6)
                  field6))
              (unsafe
                (concurrency-set! concurrency-resource-state slot state))
              (set!
                concurrency-next-resource
                (% (+ slot 1) concurrency-resource-capacity))
              slot)))))))

;: Register seven or fewer raw fields. Only an unsafe constructor that owns
;: those fields may call this function. On failure it still owns all fields.
(unsafe
  (define (concurrency-register
    [family : i64]
    [field-count : i64]
    [field0 : i64]
    [field1 : i64]
    [field2 : i64]
    [field3 : i64]
    [field4 : i64]
    [field5 : i64]
    [field6 : i64]) : ConcurrencyShareResult
    (if (or (<= family 0) (< field-count 0) (> field-count 7))
      (ConcurrencyShareErr)
      (unsafe
        (concurrency-lock!)
        (let
          [slot : i64
            (concurrency-locked-register-row
              1
              family
              field-count
              field0
              field1
              field2
              field3
              field4
              field5
              field6)]
          [issued : ConcurrencyTokenResult
            (if (< slot 0)
              (ConcurrencyTokenErr)
              (concurrency-issue-token slot))]
          (match issued
            [(ConcurrencyTokenErr)
              (when
                (>= slot 0)
                (concurrency-set! concurrency-resource-state slot 0))
              (concurrency-unlock!)
              (ConcurrencyShareErr)]
            [(ConcurrencyToken token)
              (concurrency-unlock!)
              (ConcurrencyShared (ConcurrencyAuthority token))]))))))

;: The plain resource token (generation times the resource capacity plus
;: slot) of row `slot`, read while the caller holds the lock.
(unsafe
  (define (concurrency-locked-row-token [slot : i64]) : i64
    (+
      (*
        (unsafe
          (concurrency-ref concurrency-resource-generation slot))
        concurrency-resource-capacity)
      slot)))

;: The row of a plain resource token when its slot is in `state` at the token's
;: generation with `family` and `field-count`, or -1, checked by table lookup
;: only while the caller holds the lock. Nothing derived from the token is
;: ever dereferenced.
(unsafe
  (define (concurrency-locked-row-in-state
    [token : i64]
    [state : i64]
    [family : i64]
    [field-count : i64]) : i64
    (let
      [slot : i64 (% token concurrency-resource-capacity)]
      [generation : i64 (/ token concurrency-resource-capacity)]
      (if (and
        (> token 0)
        (> generation 0)
        (=
          (unsafe
            (concurrency-ref concurrency-resource-state slot))
          state)
        (=
          (unsafe
            (concurrency-ref concurrency-resource-generation slot))
          generation)
        (=
          (unsafe
            (concurrency-ref concurrency-resource-family slot))
          family)
        (=
          (unsafe
            (concurrency-ref concurrency-resource-field-count slot))
          field-count))
        slot
        -1))))

;: Reserve one row with no issued authority and no fields for an adapter that
;: has not created its native resource yet, returning the row's plain resource
;: token, or 0 when the registry is full. No token path validates a reserved
;: row. The adapter then either publishes its fields exactly once with
;: `concurrency-publish-resource` or frees the row with
;: `concurrency-unreserve-resource`; an adapter whose handles carry the
;: published token (a thread task) checks it with
;: `concurrency-locked-resource-token`.
(unsafe
  (define (concurrency-reserve-resource [family : i64] [field-count : i64]) : i64
    (if (or (<= family 0) (< field-count 0) (> field-count 7))
      0
      (unsafe
        (concurrency-lock!)
        (let
          [slot : i64
            (concurrency-locked-register-row 3 family field-count 0 0 0 0 0 0 0)]
          [token : i64
            (if (< slot 0)
              0
              (concurrency-locked-row-token slot))]
          (concurrency-unlock!)
          token)))))

;: Fill the reserved row `token` from `concurrency-reserve-resource` with the
;: adapter's fields and make it live. Only the unsafe adapter that reserved the
;: row and owns those fully constructed fields may call this, once; a token
;: that names no such reserved row changes nothing.
(unsafe
  (define (concurrency-publish-resource
    [token : i64]
    [family : i64]
    [field-count : i64]
    [field0 : i64]
    [field1 : i64]
    [field2 : i64]
    [field3 : i64]
    [field4 : i64]
    [field5 : i64]
    [field6 : i64]) : unit
    (unsafe
      (concurrency-lock!)
      (let
        [slot : i64
          (concurrency-locked-row-in-state token 3 family field-count)]
        (when
          (>= slot 0)
          (concurrency-set! concurrency-resource-fields (* slot 7) field0)
          (concurrency-set! concurrency-resource-fields (+ (* slot 7) 1) field1)
          (concurrency-set! concurrency-resource-fields (+ (* slot 7) 2) field2)
          (concurrency-set! concurrency-resource-fields (+ (* slot 7) 3) field3)
          (concurrency-set! concurrency-resource-fields (+ (* slot 7) 4) field4)
          (concurrency-set! concurrency-resource-fields (+ (* slot 7) 5) field5)
          (concurrency-set! concurrency-resource-fields (+ (* slot 7) 6) field6)
          (concurrency-set! concurrency-resource-state slot 1)))
      (concurrency-unlock!))))

;: Free the reserved row `token` from `concurrency-reserve-resource` after the
;: adapter failed to create its native resource. Only that adapter may call
;: this; a token that names no reserved row changes nothing.
(unsafe
  (define (concurrency-unreserve-resource
    [token : i64]
    [family : i64]
    [field-count : i64]) : unit
    (unsafe
      (concurrency-lock!)
      (let
        [slot : i64
          (concurrency-locked-row-in-state token 3 family field-count)]
        (when
          (>= slot 0)
          (concurrency-set! concurrency-resource-family slot 0)
          (concurrency-set! concurrency-resource-field-count slot 0)
          (concurrency-set! concurrency-resource-state slot 0)))
      (concurrency-unlock!))))

;: Issue from an unsafe snapshot under the same lock as generation validation.
;: The serialized address is compared only, never dereferenced. A negative
;: field count selects the authority-based share path with no layout access.
(unsafe
  (define (concurrency-share-identity-token
    [token : i64]
    [box-address : i64]
    [family : i64]
    [field-count : i64]) : ConcurrencyTokenResult
    (if (= family concurrency-family-thread)
      (ConcurrencyTokenErr)
      (unsafe
        (concurrency-lock!)
        (let
          [slot : i64
            (if (< field-count 0)
              (concurrency-validated-resource token box-address family)
              (concurrency-locked-resource token box-address family field-count))]
          [issued : ConcurrencyTokenResult
            (if (< slot 0)
              (ConcurrencyTokenErr)
              (concurrency-issue-token slot))]
          (concurrency-unlock!)
          issued)))))

;: Issue a second authority token for one live shareable resource.
(unsafe
  (define (concurrency-share-token
    [authority : (& authority ConcurrencyAuthority)]
    [family : i64]) : ConcurrencyTokenResult
    (unsafe
      (concurrency-share-identity-token
        (concurrency-authority-token authority)
        (concurrency-authority-address authority)
        family
        -1))))

;: Issue a second authority for one live shareable resource.
(define (concurrency-share
  [authority : (& authority ConcurrencyAuthority)]
  [family : i64]) : ConcurrencyShareResult
  (match (unsafe
    (concurrency-share-token authority family))
    [(ConcurrencyTokenErr) (ConcurrencyShareErr)]
    [(ConcurrencyToken token) (ConcurrencyShared (ConcurrencyAuthority token))]))

;: Validate an issued identity and lease its resource while holding the lock,
;: returning the lease with the resource's fields. No field is read on failure.
(unsafe
  (define (concurrency-locked-acquire
    [token : i64]
    [box-address : i64]
    [family : i64]
    [field-count : i64]) : ConcurrencyLease
    (let
      [slot : i64
        (unsafe
          (concurrency-locked-resource token box-address family field-count))]
      (if (< slot 0)
        (ConcurrencyLease false -1 0 0 0 0 0 0 0 0 0 0 "")
        (unsafe
          (concurrency-locked-lease slot family field-count))))))

;: Lease the live resource row `slot`, already validated for `family` and
;: `field-count`, while holding the lock, returning the lease with its fields.
(unsafe
  (define (concurrency-locked-lease
    [slot : i64]
    [family : i64]
    [field-count : i64]) : ConcurrencyLease
    (begin
      (unsafe
        (concurrency-set!
          concurrency-resource-leases
          slot
          (+
            1
            (unsafe
              (concurrency-ref concurrency-resource-leases slot)))))
      (ConcurrencyLease
        true
        slot
        (unsafe
          (concurrency-locked-generation slot))
        family
        field-count
        (unsafe
          (concurrency-locked-field slot 0))
        (unsafe
          (concurrency-locked-field slot 1))
        (unsafe
          (concurrency-locked-field slot 2))
        (unsafe
          (concurrency-locked-field slot 3))
        (unsafe
          (concurrency-locked-field slot 4))
        (unsafe
          (concurrency-locked-field slot 5))
        (unsafe
          (concurrency-locked-field slot 6))
        ""))))

;: Lease one resource, returning raw fields only to an unsafe adapter.
(unsafe
  (define (concurrency-acquire
    [authority : (& authority ConcurrencyAuthority)]
    [family : i64]
    [field-count : i64]) : ConcurrencyLease
    (let
      [token : i64 (concurrency-authority-token authority)]
      [box-address : i64 (concurrency-authority-address authority)]
      (unsafe
        (concurrency-lock!))
      (let
        [lease : ConcurrencyLease
          (unsafe
            (concurrency-locked-acquire token box-address family field-count))]
        (unsafe
          (concurrency-unlock!))
        lease))))

;: The live resource row an issued token identity names, or -1: the token and
;: its Box address, as `concurrency-token-address` reads them from a token the
;: caller borrows. The caller holds the registry lock and keeps holding it
;: while it uses the row: close detaches rows under the same lock, so the row
;: and the native resource its fields name stay live without a lease. An
;: adapter whose own cleanup-owning value embeds a token (a mutex guard) uses
;: this form.
(unsafe
  (define (concurrency-locked-resource
    [token : i64]
    [box-address : i64]
    [family : i64]
    [field-count : i64]) : i64
    (let
      [slot : i64
        (unsafe
          (concurrency-validated-resource token box-address family))]
      (if (or
        (< slot 0)
        (!=
          (unsafe
            (concurrency-ref concurrency-resource-field-count slot))
          field-count))
        -1
        slot))))

;: The live resource row a published plain resource token from
;: `concurrency-reserve-resource` names, or -1, checked by table lookup only:
;: slot bounds, live state, generation, family and field count. The caller
;: holds the registry lock and keeps holding it while it uses the row.
(unsafe
  (define (concurrency-locked-resource-token
    [token : i64]
    [family : i64]
    [field-count : i64]) : i64
    (unsafe
      (concurrency-locked-row-in-state token 1 family field-count))))

;: Raw field `index` of a row returned by `concurrency-locked-resource`, read
;: while the caller still holds the registry lock.
(unsafe
  (define (concurrency-locked-field [slot : i64] [index : i64]) : i64
    (unsafe
      (concurrency-ref concurrency-resource-fields (+ (* slot 7) index)))))

;: Generation of a row returned by `concurrency-locked-resource`, read while the
;: caller still holds the registry lock.
(unsafe
  (define (concurrency-locked-generation [slot : i64]) : i64
    (unsafe
      (concurrency-ref concurrency-resource-generation slot))))

;: Mark the live row `slot`, already validated under the held lock, closing.
;: No token validates it from then on, so no new lease starts; existing
;: leases still release. The caller becomes its only closer: it waits until
;: `concurrency-locked-leases` reaches 0, then detaches it with
;: `concurrency-locked-detach`.
(unsafe
  (define (concurrency-locked-begin-close [slot : i64]) : unit
    (unsafe
      (concurrency-set! concurrency-resource-state slot 4))))

;: Outstanding leases on row `slot`, read while the caller holds the lock.
(unsafe
  (define (concurrency-locked-leases [slot : i64]) : i64
    (unsafe
      (concurrency-ref concurrency-resource-leases slot))))

;: Release exactly one acquired lease of a live or closing row. Invalid
;: snapshots cannot alter counters.
(unsafe
  (define (concurrency-release [lease : ConcurrencyLease]) : bool
    (unsafe
      (concurrency-lock!))
    (let
      [valid : bool
        (and
          lease.ok
          (>= lease.resource-slot 0)
          (< lease.resource-slot concurrency-resource-capacity)
          (let
            [state : i64
              (unsafe
                (concurrency-ref concurrency-resource-state lease.resource-slot))]
            (or (= state 1) (= state 4)))
          (=
            (unsafe
              (concurrency-ref
                concurrency-resource-generation
                lease.resource-slot))
            lease.resource-generation)
          (>
            (unsafe
              (concurrency-ref concurrency-resource-leases lease.resource-slot))
            0))]
      (if valid
        (unsafe
          (concurrency-set!
            concurrency-resource-leases
            lease.resource-slot
            (-
              (unsafe
                (concurrency-ref
                  concurrency-resource-leases
                  lease.resource-slot))
              1)))
        unit)
      (unsafe
        (concurrency-unlock!))
      valid)))

;: Detach the live or closing row `slot`, already validated for `family`, once
;: while holding the lock. The claim is not ok, and nothing changes, unless the
;: row has `field-count` fields and no outstanding lease. Any retained aliases
;: fail closed before the slot can be reused, even if the native handle recycles.
(unsafe
  (define (concurrency-locked-detach
    [slot : i64]
    [family : i64]
    [field-count : i64]) : ConcurrencyClaim
    (let
      [empty : ConcurrencyClaim (ConcurrencyClaim false 0 0 0 0 0 0 0 0 0 "")]
      (if (or
        (< slot 0)
        (!=
          (unsafe
            (concurrency-ref concurrency-resource-field-count slot))
          field-count)
        (!=
          (unsafe
            (concurrency-ref concurrency-resource-leases slot))
          0))
        empty
        (let
          [detached : ConcurrencyClaim
            (ConcurrencyClaim
              true
              family
              field-count
              (unsafe
                (concurrency-ref concurrency-resource-fields (* slot 7)))
              (unsafe
                (concurrency-ref concurrency-resource-fields (+ (* slot 7) 1)))
              (unsafe
                (concurrency-ref concurrency-resource-fields (+ (* slot 7) 2)))
              (unsafe
                (concurrency-ref concurrency-resource-fields (+ (* slot 7) 3)))
              (unsafe
                (concurrency-ref concurrency-resource-fields (+ (* slot 7) 4)))
              (unsafe
                (concurrency-ref concurrency-resource-fields (+ (* slot 7) 5)))
              (unsafe
                (concurrency-ref concurrency-resource-fields (+ (* slot 7) 6)))
              "")]
          (let
            [authority-slot : i64
              (unsafe
                (concurrency-ref concurrency-resource-authority-head slot))]
            (while (>= authority-slot 0)
              (let
                [next-slot : i64
                  (unsafe
                    (concurrency-ref concurrency-authority-next authority-slot))]
                (unsafe
                  (concurrency-set!
                    concurrency-authority-state
                    authority-slot
                    0))
                (unsafe
                  (concurrency-set!
                    concurrency-authority-box-address
                    authority-slot
                    0))
                (unsafe
                  (concurrency-set!
                    concurrency-authority-resource-slot
                    authority-slot
                    -1))
                (unsafe
                  (concurrency-set!
                    concurrency-authority-resource-generation
                    authority-slot
                    0))
                (unsafe
                  (concurrency-set!
                    concurrency-authority-next
                    authority-slot
                    -1))
                (set! authority-slot next-slot))))
          (unsafe
            (concurrency-set! concurrency-resource-authority-head slot -1))
          (unsafe
            (concurrency-set! concurrency-resource-state slot 0))
          (unsafe
            (concurrency-set! concurrency-resource-family slot 0))
          (unsafe
            (concurrency-set! concurrency-resource-field-count slot 0))
          (let
            [i : i64 0]
            (while (< i 7)
              (unsafe
                (concurrency-set!
                  concurrency-resource-fields
                  (+ (* slot 7) i)
                  0))
              (set! i (+ i 1))))
          detached)))))

;: Detach one quiescent resource exactly once. Any retained aliases fail closed
;: before their resource slot can be reused, even if the native handle recycles.
(unsafe
  (define (concurrency-close
    [authority : (& authority ConcurrencyAuthority)]
    [family : i64]
    [field-count : i64]) : ConcurrencyClaim
    (let
      [token : i64 (concurrency-authority-token authority)]
      [box-address : i64 (concurrency-authority-address authority)]
      (unsafe
        (concurrency-lock!))
      (let
        [slot : i64
          (unsafe
            (concurrency-validated-resource token box-address family))]
        [claim : ConcurrencyClaim
          (if (< slot 0)
            (ConcurrencyClaim false 0 0 0 0 0 0 0 0 0 "")
            (unsafe
              (concurrency-locked-detach slot family field-count)))]
        (unsafe
          (concurrency-unlock!))
        claim))))

;: Observe table occupancy without exposing raw native resource fields.
(define (concurrency-stats) : ConcurrencyStats
  (let
    [live-resources : i64 0]
    [live-authorities : i64 0]
    [retired-resources : i64 0]
    [retired-authorities : i64 0]
    [active-leases : i64 0]
    [slot : i64 0]
    (unsafe
      (concurrency-lock!))
    (while (< slot concurrency-resource-capacity)
      (let
        [state : i64
          (unsafe
            (concurrency-ref concurrency-resource-state slot))]
        (when
          (or (= state 1) (= state 4))
          (set! live-resources (+ live-resources 1))
          (set!
            active-leases
            (+
              active-leases
              (unsafe
                (concurrency-ref concurrency-resource-leases slot)))))
        (if (= state 2)
          (set! retired-resources (+ retired-resources 1))
          unit))
      (set! slot (+ slot 1)))
    (set! slot 0)
    (while (< slot concurrency-authority-capacity)
      (let
        [state : i64
          (unsafe
            (concurrency-ref concurrency-authority-state slot))]
        (if (= state 1)
          (set! live-authorities (+ live-authorities 1))
          unit)
        (if (= state 2)
          (set! retired-authorities (+ retired-authorities 1))
          unit))
      (set! slot (+ slot 1)))
    (unsafe
      (concurrency-unlock!))
    (ConcurrencyStats
      live-resources
      live-authorities
      retired-resources
      retired-authorities
      active-leases)))

(cfg
  test
  (define concurrency-test-family : i64
    3))
(cfg
  test
  (define concurrency-test-wrong-family : i64
    4))

;: Inline registry tests use inert fields, never OS handles or addresses.
(cfg
  test
  (define (concurrency-test-assert [ok : bool] [code : i64]) : unit
    (if ok
      unit
      (begin
        (/ code 0)
        unit))))

;: Assert that a valid authority can close its inert test resource.
(cfg
  test
  (define (concurrency-test-close-ok
    [authority : (& authority ConcurrencyAuthority)]) : bool
    (let
      [claim : ConcurrencyClaim
        (unsafe
          (concurrency-close authority concurrency-test-family 2))]
      claim.ok)))

;: Assert that a valid authority can acquire and release a lease.
(cfg
  test
  (define (concurrency-test-acquire-ok
    [authority : (& authority ConcurrencyAuthority)]) : bool
    (let
      [lease : ConcurrencyLease
        (unsafe
          (concurrency-acquire authority concurrency-test-family 2))]
      (if lease.ok
        (unsafe
          (concurrency-release lease))
        false))))

;: A caller-constructed Box must never acquire a resource lease.
(cfg
  test
  (define (concurrency-test-forged-acquire-ok [token : i64]) : bool
    (with
      ([forged (ConcurrencyAuthority (box token)) cleanup-concurrency-authority])
      (concurrency-test-acquire-ok (& forged)))))

;: A shared authority remains usable until its own cleanup runs.
(cfg
  test
  (define (concurrency-test-share-and-drop
    [authority : (& authority ConcurrencyAuthority)]) : bool
    (match (concurrency-share authority concurrency-test-family)
      [(ConcurrencyShareErr) false]
      [(ConcurrencyShared issued)
        (with
          ([temporary issued cleanup-concurrency-authority])
          (concurrency-test-acquire-ok (& temporary)))])))

(test
  concurrency-registry-mutated-token-cleanup
  (match (unsafe
    (concurrency-register concurrency-test-family 2 71 73 0 0 0 0 0))
    [(ConcurrencyShareErr) (concurrency-test-assert false 60)]
    [(ConcurrencyShared owner-owned)
      (with
        ([owner owner-owned cleanup-concurrency-authority])
        (let
          [before : ConcurrencyStats (concurrency-stats)]
          [variant : i64 0]
          (while (< variant 5)
            (match (concurrency-share (& owner) concurrency-test-family)
              [(ConcurrencyShareErr) (concurrency-test-assert false 61)]
              [(ConcurrencyShared alias)
                (with
                  ([held alias cleanup-concurrency-authority])
                  (set!
                    (deref held.token)
                    (cond
                      [(= variant 0) 0]
                      [(= variant 1) 1]
                      [(= variant 2) -1]
                      [(= variant 3) (concurrency-authority-token (& owner))]
                      [else
                        (+
                          (concurrency-authority-token (& held))
                          concurrency-authority-capacity)])))])
            (let
              [after : ConcurrencyStats (concurrency-stats)]
              (concurrency-test-assert
                (= after.live-authorities before.live-authorities)
                62)
              (concurrency-test-assert
                (= after.live-resources before.live-resources)
                63))
            (concurrency-test-assert (concurrency-test-acquire-ok (& owner)) 64)
            ;; A forged Box carrying the owner's token must not revoke it.
            (with
              ([forged
                  (ConcurrencyAuthority
                    (box (concurrency-authority-token (& owner))))
                  cleanup-concurrency-authority])
              unit)
            (concurrency-test-assert (concurrency-test-acquire-ok (& owner)) 65)
            (set! variant (+ variant 1)))
          (concurrency-test-assert (concurrency-test-close-ok (& owner)) 66)))]))

(test
  concurrency-registry-identity-and-lease
  (match (unsafe
    (concurrency-register concurrency-test-family 2 17 29 0 0 0 0 0))
    [(ConcurrencyShareErr) (concurrency-test-assert false 1)]
    [(ConcurrencyShared authority-owned)
      (with
        ([authority authority-owned cleanup-concurrency-authority])
        (let
          [wrong-family : ConcurrencyLease
            (unsafe
              (concurrency-acquire
                (& authority)
                concurrency-test-wrong-family
                2))]
          [wrong-count : ConcurrencyLease
            (unsafe
              (concurrency-acquire (& authority) concurrency-test-family 3))]
          [lease : ConcurrencyLease
            (unsafe
              (concurrency-acquire (& authority) concurrency-test-family 2))]
          (concurrency-test-assert (not wrong-family.ok) 2)
          (concurrency-test-assert
            (not
              (concurrency-test-forged-acquire-ok
                (concurrency-authority-token (& authority))))
            3)
          (concurrency-test-assert
            (not (concurrency-test-forged-acquire-ok 0))
            13)
          (concurrency-test-assert
            (not (concurrency-test-forged-acquire-ok 1))
            14)
          (concurrency-test-assert (not wrong-count.ok) 15)
          (concurrency-test-assert lease.ok 4)
          (concurrency-test-assert (= lease.field0 17) 5)
          (concurrency-test-assert (= lease.field1 29) 6)
          (let
            [before : ConcurrencyStats (concurrency-stats)]
            (concurrency-test-assert
              (concurrency-test-share-and-drop (& authority))
              16)
            (let
              [after : ConcurrencyStats (concurrency-stats)]
              (concurrency-test-assert
                (= after.live-authorities before.live-authorities)
                17)))
          (match (concurrency-share (& authority) concurrency-test-family)
            [(ConcurrencyShareErr) (concurrency-test-assert false 7)]
            [(ConcurrencyShared alias-owned)
              (with
                ([alias alias-owned cleanup-concurrency-authority])
                (concurrency-test-assert
                  (not (concurrency-test-close-ok (& alias)))
                  8)
                (concurrency-test-assert
                  (unsafe
                    (concurrency-release lease))
                  9)
                (concurrency-test-assert
                  (concurrency-test-close-ok (& alias))
                  10)
                (concurrency-test-assert
                  (not (concurrency-test-close-ok (& authority)))
                  11)
                (concurrency-test-assert
                  (not (concurrency-test-acquire-ok (& authority)))
                  12))])))]))

(test
  concurrency-registry-drop-original-authority
  (match (unsafe
    (concurrency-register concurrency-test-family 2 61 67 0 0 0 0 0))
    [(ConcurrencyShareErr) (concurrency-test-assert false 40)]
    [(ConcurrencyShared original)
      (match (concurrency-share (& original) concurrency-test-family)
        [(ConcurrencyShareErr)
          (cleanup-concurrency-authority original)
          (concurrency-test-assert false 41)]
        [(ConcurrencyShared successor)
          (let
            [lease : ConcurrencyLease
              (unsafe
                (concurrency-acquire (& original) concurrency-test-family 2))]
            (concurrency-test-assert lease.ok 45)
            (with ([retired original cleanup-concurrency-authority]) unit)
            (let
              [stats : ConcurrencyStats (concurrency-stats)]
              (concurrency-test-assert (= stats.live-authorities 1) 43)
              (concurrency-test-assert (= stats.active-leases 1) 46))
            (concurrency-test-assert
              (not (concurrency-test-close-ok (& successor)))
              47)
            (concurrency-test-assert
              (unsafe
                (concurrency-release lease))
              48)
            (concurrency-test-assert
              (concurrency-test-acquire-ok (& successor))
              42)
            (concurrency-test-assert
              (concurrency-test-close-ok (& successor))
              44)
            (cleanup-concurrency-authority successor))])]))

(test
  concurrency-registry-thread-owner-cannot-share
  (match (unsafe
    (concurrency-register concurrency-family-thread 1 73 0 0 0 0 0 0))
    [(ConcurrencyShareErr) (concurrency-test-assert false 50)]
    [(ConcurrencyShared owner-owned)
      (with
        ([owner owner-owned cleanup-concurrency-authority])
        (match (concurrency-share (& owner) concurrency-family-thread)
          [(ConcurrencyShared unexpected)
            (cleanup-concurrency-authority unexpected)
            (concurrency-test-assert false 51)]
          [(ConcurrencyShareErr) unit])
        (let
          [lease : ConcurrencyLease
            (unsafe
              (concurrency-acquire (& owner) concurrency-family-thread 1))]
          (concurrency-test-assert lease.ok 52)
          (concurrency-test-assert (= lease.field0 73) 53)
          (concurrency-test-assert
            (unsafe
              (concurrency-release lease))
            54)
          (concurrency-test-assert
            (unsafe
              (concurrency-close (& owner) concurrency-family-thread 1)).ok
            55)))]))

(test
  concurrency-registry-slot-reuse
  (match (unsafe
    (concurrency-register concurrency-test-family 2 31 37 0 0 0 0 0))
    [(ConcurrencyShareErr) (concurrency-test-assert false 20)]
    [(ConcurrencyShared stale)
      (concurrency-test-assert (concurrency-test-close-ok (& stale)) 21)
      (let
        [i : i64 0]
        (while (< i (+ concurrency-authority-capacity 1))
          (match (unsafe
            (concurrency-register concurrency-test-family 2 i 0 0 0 0 0 0))
            [(ConcurrencyShareErr) (concurrency-test-assert false 22)]
            [(ConcurrencyShared current)
              (concurrency-test-assert
                (concurrency-test-close-ok (& current))
                23)
              (cleanup-concurrency-authority current)
              (concurrency-test-assert
                (not (concurrency-test-acquire-ok (& stale)))
                24)])
          (set! i (+ i 1))))
      (let
        [stats : ConcurrencyStats (concurrency-stats)]
        (concurrency-test-assert (= stats.live-resources 0) 25)
        (concurrency-test-assert (= stats.live-authorities 0) 26)
        (concurrency-test-assert (= stats.active-leases 0) 27))
      (cleanup-concurrency-authority stale)]))

(test
  concurrency-registry-generation-exhaustion
  (let
    [before : ConcurrencyStats (concurrency-stats)]
    (unsafe
      (concurrency-lock!))
    (let
      [resource-slot : i64
        (unsafe
          (concurrency-find-free
            concurrency-resource-state
            concurrency-resource-capacity
            concurrency-next-resource))]
      [authority-slot : i64
        (unsafe
          (concurrency-find-free
            concurrency-authority-state
            concurrency-authority-capacity
            concurrency-next-authority))]
      (concurrency-test-assert (>= resource-slot 0) 30)
      (concurrency-test-assert (>= authority-slot 0) 31)
      (unsafe
        (concurrency-set!
          concurrency-resource-generation
          resource-slot
          concurrency-max-resource-generation))
      (unsafe
        (concurrency-set!
          concurrency-authority-generation
          authority-slot
          concurrency-max-authority-generation))
      (unsafe
        (concurrency-unlock!)))
    (match (unsafe
      (concurrency-register concurrency-test-family 2 41 43 0 0 0 0 0))
      [(ConcurrencyShareErr) (concurrency-test-assert false 32)]
      [(ConcurrencyShared authority-owned)
        (with
          ([authority authority-owned cleanup-concurrency-authority])
          (concurrency-test-assert (concurrency-test-close-ok (& authority)) 33))])
    (let
      [after : ConcurrencyStats (concurrency-stats)]
      (concurrency-test-assert
        (= after.retired-resources (+ before.retired-resources 1))
        34)
      (concurrency-test-assert
        (= after.retired-authorities (+ before.retired-authorities 1))
        35)
      (concurrency-test-assert
        (= after.live-resources before.live-resources)
        36)
      (concurrency-test-assert
        (= after.live-authorities before.live-authorities)
        37))))