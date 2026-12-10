;# Generated hashmap modules (collections v1).
;#
;# `(hashmap K V)` emits a complete open-addressed, linear-probing map module.
;# Every instantiation owns its slot, probe, map, lookup, mutation, and
;# iteration declarations; there are no checked-in concrete backing families.
;#
;# String keys use borrowed lookup/contains/remove entry points and the stable
;# `hash.string-key`/`hash.key-string-eq?` rules. i64 keys hash to themselves
;# and use scalar equality; `slot-index` multiplies the bits under the capacity
;# mask and folds a multiply of the bits above it into the home slot, so dense
;# ids below the capacity stay collision-free and every key bit above the mask
;# reaches the home slot. That spread is a mix, not a guarantee: the inline
;# probe-bound tests pin it for the structured key families from #9555 and
;# #10640. Every insert, lookup, removal and rehash path finds its home slot
;# through that one helper. Other cloneable keys use the `(hash.hash K)`
;# and `(eq.eq K)` adapters through shared borrows; a nominal key (or one that
;# holds a nominal) needs its owner's `(eq.gen K)`/`(hash.gen K)` hooks or
;# hand-written `eq-<kebab-name>`/`hash-<kebab-name>` hooks, and its fields are
;# never reflected here.
;#
;# Slots are interleaved tagged structs whose state is
;# `Empty | Tombstone | Occupied`. The stored hash makes a probe step cheap for
;# keys whose equality is expensive. The `i64 -> i64` family omits the hash
;# field: `key-eq?` for an i64 key is a single compare, so the hash guarded
;# nothing while costing a word per slot -- a quarter of the slot, of
;# allocation, of zeroing, and of probe cache traffic.
;# Growth recomputes `hash-key` per occupied slot instead. The hash function,
;# capacity policy, probe order, first-tombstone rule, and growth condition are
;# shared, so slot indices and iteration order are identical under either.
;#
;# Read-only lookups go through one index-returning `find-index` helper rather
;# than the `GeneratedHashmapProbe` value: `Found`/`Absent`/`Full` is a payload
;# enum that the ABI returns through memory, and only the insert and mut-entry
;# paths need the absent slot or the first tombstone it carries. `find-index`
;# reports "no such key" as -1 and keeps the probe order, wrap rule and
;# terminating bound of `probe` exactly, so lookup, containment and removal see
;# the same slot for the same table state. The scalar `get`/`get-borrowed` pair
;# emits that same probe inline and yields the value from the slot it stopped
;# on: routing them through `find-index` paid a call, then re-derived the slot
;# array, repeated a bounds check and re-matched a state the probe had already
;# decided. The probe order and hash are shared with `find-index`, so the two
;# still agree on every slot, and no iteration order moves.
;#
;# The scalar scan loops bound themselves by wrap detection -- the cursor
;# returning to the slot it started at -- instead of a separate step counter.
;# The cursor is masked by a positive power-of-two capacity, so it visits every
;# slot exactly once before repeating: the loop still stops after at most the
;# slot-array length on a full table while carrying one less live value and one
;# less add/compare per collision step.
;# The map's third descriptor word caches `growth threshold - deleted`.
;# Removal decrements it and tombstone reuse restores it, making
;# `len >= growth-limit` the previous `len + deleted` condition while keeping
;# the descriptor at three words. The public deleted count is derived.
;#
;# Public capacities are positive powers of two. Probing visits at most the
;# slot-array length, remembers the first tombstone, and terminates on full
;# tables. Iteration is deterministic bucket order for a fixed table state.
;#
;# Usage:
;#
;# ```typelisp
;# (import stdlib.hashmap)
;# (import (hashmap.hashmap String i64) as map)
;# (define (main) : i64
;#   (let
;#     [m : map.Map (map.new)]
;#     (begin
;#       (map.insert! m "k" 42)
;#       (map.lookup-value-or (map.get (& m) "k") 0))))
;# ```
(import stdlib.comptime)

;; lint-allow: unused-import
(import stdlib.checked_size)

;; lint-allow: unused-import
(import stdlib.clone)
(import stdlib.eq)
(import stdlib.hash)

;; lint-allow: unused-import
(import stdlib.string)

;: Stable descriptor identity for generated `String`-key hashmap families.
(define (string-key-descriptor-key) : String
  "stdlib/hashmap/string-key-v1")

;: Stable descriptor identity for generated `i64`-key hashmap families.
(define (i64-key-descriptor-key) : String
  "stdlib/hashmap/i64-key-v1")

;: Stable descriptor identity for generated structural-key hashmap families.
(define (aggregate-key-descriptor-key) : String
  "stdlib/hashmap/aggregate-key-v1")

;: Emit a complete hashmap module for every supported key/value pair.
(defmacro (hashmap [K : type] [V : type]) : Module
  (let
    [key-kind : String
      (match (type-key K)
        ["String" "string"]
        ["i64" "i64"]
        ;; A unit value has no reference form, so unit keys are hashed and
        ;; compared by value.
        [_
          (if (string.eq (type-kind K) "unit")
            "unit"
            "generated")])]
    [value-kind : String
      (match (type-kind V)
        ["i64" "i64"]
        ["string" "string"]
        ["struct" "aggregate"]
        ["enum" "aggregate"]
        [_ "unsupported"])]
    [module-key-k : String (type-key K)]
    [module-key-v : String (type-key V)]
    [module-name-text : String
      (comptime.string-append
        "stdlib.hashmap.generated."
        (comptime.string-append
          module-key-k
          (comptime.string-append "." module-key-v)))]
    [module-name : comptime.Expr (comptime.expr-var module-name-text)]
    ;; Debug is rendered on demand by stdlib.format from the module's own
    ;; `len`, `next-occupied` and `slots`. Its format-free byte ordering
    ;; loads once, with the first collection a formatting program builds.
    [debug-decls : comptime.ExprList
      (if (if (comptime.module-value? "stdlib.format" "debug-hook-tail")
        (not (comptime.module-value? "stdlib.debug_unordered" "record-order"))
        false)
        (comptime.expr-list-cons
          `(import stdlib.debug_unordered)
          (comptime.expr-list-empty))
        (comptime.expr-list-empty))]
    [key-module-imports : comptime.ExprList
      (match key-kind
        ["generated"
          (comptime.expr-list-cons
            `(import (hash.hash ,K) as key_hash)
            (comptime.expr-list-cons
              `(import (eq.eq ,K) as key_eq)
              (comptime.expr-list-empty)))]
        ;; A bare `unit` is not a type argument; pass it as a type literal.
        ["unit"
          (let
            [unit-type : comptime.Expr (comptime.type-expr K)]
            (comptime.expr-list-cons
              `(import (hash.hash ,unit-type) as key_hash)
              (comptime.expr-list-cons
                `(import (eq.eq ,unit-type) as key_eq)
                (comptime.expr-list-empty))))]
        [_ (comptime.expr-list-empty)])]
    [insert-helper-name : comptime.Expr
      (comptime.expr-string
        (comptime.string-append module-name-text ".insert-ref!"))]
    [insert-or-update-helper-name : comptime.Expr
      (comptime.expr-string
        (comptime.string-append module-name-text ".insert-or-update-ref!"))]
    [insert-if-absent-helper-name : comptime.Expr
      (comptime.expr-string
        (comptime.string-append module-name-text ".insert-if-absent-ref!"))]
    [remove-helper-name : comptime.Expr
      (comptime.expr-string
        (comptime.string-append module-name-text ".remove-ref!"))]
    [remove-borrowed-helper-name : comptime.Expr
      (comptime.expr-string
        (comptime.string-append module-name-text ".remove-borrowed-ref!"))]
    [entry-or-insert-helper-name : comptime.Expr
      (comptime.expr-string
        (comptime.string-append module-name-text ".entry-or-insert-ref!"))]
    [query-key-type : comptime.Expr
      (if (string.eq key-kind "string")
        `(& key str)
        K)]
    [key-eq-left-type : comptime.Expr
      (match key-kind
        ["string" `(& left str)]
        ["generated" `(& left ,K)]
        [_ K])]
    [key-eq-right-type : comptime.Expr
      (if (string.eq key-kind "generated")
        `(& right ,K)
        query-key-type)]
    [hash-key-param-type : comptime.Expr
      (if (string.eq key-kind "generated")
        `(& key ,K)
        query-key-type)]
    [owned-query-key : comptime.Expr
      (match key-kind
        ["string" `(& key)]
        ["generated" `(stdlib.clone.deep key)]
        [_ `key])]
    [query-owned-key : comptime.Expr
      (match key-kind
        ["string" `(string_mod.copy key)]
        ["generated" `(stdlib.clone.deep key)]
        [_ `key])]
    [reusable-query-key : comptime.Expr
      (if (string.eq key-kind "generated")
        `(stdlib.clone.deep key)
        `key)]
    ;; Generated keys are hashed and compared through shared borrows, so
    ;; hashing a key and confirming a probed slot clone nothing.
    [owned-hash-arg : comptime.Expr
      (if (string.eq key-kind "generated")
        `(& key)
        owned-query-key)]
    [reusable-hash-arg : comptime.Expr
      (if (string.eq key-kind "generated")
        `(& key)
        reusable-query-key)]
    [borrowed-value-type : comptime.Expr
      (if (string.eq value-kind "string")
        (comptime.expr-var "str")
        V)]
    [copy-slot-key : comptime.Expr
      (match key-kind
        ["string" `(string_mod.copy (& (__tl-project-field-name slot "key")))]
        ["i64" `(__tl-project-field-name slot "key")]
        ["unit" `(__tl-project-field-name slot "key")]
        [_ `(stdlib.clone.deep (__tl-project-field-name slot "key"))])]
    [insert-key-copy : comptime.Expr
      (if (string.eq key-kind "generated")
        `(stdlib.clone.deep key)
        `key)]
    [copy-slot-value : comptime.Expr
      (match value-kind
        ["string" `(string_mod.copy (& (__tl-project-field-name slot "value")))]
        ["aggregate"
          `(stdlib.clone.deep (__tl-project-field-name slot "value"))]
        [_ `(__tl-project-field-name slot "value")])]
    [hash-key-body : comptime.Expr
      (match key-kind
        ["string" `(hash_mod.string-key key)]
        ["i64" `key]
        [_ `(key_hash.hash key)])]
    ;; Home slot of a hash in a table of `mask + 1` slots. For i64 keys the
    ;; bits under the mask take the multiplicative hash, so dense ids below the
    ;; capacity keep a collision-free permutation, and the bits above the mask
    ;; are multiplied and folded down: a bare odd multiply never carries high
    ;; key bits into low bucket bits, so keys that differ only there
    ;; (`source * places + target`, #9555) would share one probe chain. The
    ;; multiply's bits [32, 32 + s) (s = log2 of the capacity) only see its
    ;; input bits below 32 + s, so the high part first xors its top half onto
    ;; its bottom half; otherwise keys that differ only above bit 32 + s
    ;; (`j << 48`, #10640) share a home slot. The top half is multiplied by
    ;; the odd constant 0x61C88647 first: a bare xor cancels when the top half
    ;; equals the bottom half above the mask (`(j << 16) * (2^32 + 1)`) and
    ;; sends that whole family down one probe chain. The constant is below
    ;; 2^31, so it encodes as a sign-extended imul immediate and takes no
    ;; register in the probe loop. Below 2^32 the fold is the identity. The low multiply uses the multiplier's low 32 bits: they are
    ;; the only bits that reach the masked result, and a 32-bit immediate
    ;; multiplies without first loading a 64-bit constant.
    ;; String and adapter hashes are already reduced modulo a prime.
    [slot-index-body : comptime.Expr
      (if (string.eq key-kind "i64")
        `(let
          [high : i64 (bit-and hash (bit-not mask))]
          (bit-and
            (bit-xor
              (* hash 1284865837)
              (shr
                (*
                  (bit-xor high (* (shr high 32) 1640531527))
                  6364136223846793005)
                32))
            mask))
        `(bit-and hash mask))]
    [key-eq-body : comptime.Expr
      (match key-kind
        ["string" `(hash_mod.key-string-eq? left right)]
        ["i64" `(= left right)]
        [_ `(key_eq.eq left right)])]
    [probe-key-eq-body : comptime.Expr
      (if (string.eq key-kind "generated")
        `(key-eq? (& (__tl-project-field-name slot "key")) (& key))
        `(key-eq? (__tl-project-field-name slot "key") key))]
    ;; Keep the generated i64 -> i64 hot path as lean as the former concrete
    ;; family. Its raw reads are bounded by the positive power-of-two capacity;
    ;; growth finishes before a pointer is captured, and no scan reallocates.
    [scalar-family : bool
      (if (string.eq key-kind "i64")
        (string.eq value-kind "i64")
        false)]
    ;; Scalar slots are bitwise-movable. Rehash through raw pointers so the
    ;; capacity invariants discharge bounds once, then copy each contiguous
    ;; 32-byte slot through aggregate ptr-write!; lowering emits two 16-byte
    ;; load/store chunks. Other families reconstruct slots so String and
    ;; aggregate keys/values receive their required owned copies.
    [grow-rehash-body : comptime.Expr
      (if scalar-family
        `(let
          [old-ptr : (Ptr GeneratedHashmapSlot)
            (unsafe
              (ptr-cast
                (__tl_array-data map.slots)
                : (Ptr GeneratedHashmapSlot)))]
          [fresh-data : (MutPtr GeneratedHashmapSlot)
            (unsafe
              (ptr-cast (__tl_array-data fresh) : (MutPtr GeneratedHashmapSlot)))]
          (while (< scan old-capacity)
            (match (unsafe
              (__tl-project-field-name (deref old-ptr) "state"))
              [GeneratedHashmapSlotState.Occupied
                (let
                  [key : ,K
                    (unsafe
                      (__tl-project-field-name (deref old-ptr) "key"))]
                  [index : i64 (slot-index (hash-key key) mask)]
                  (while (match (unsafe
                    (__tl-project-field-name
                      (deref (ptr-offset fresh-data index))
                      "state"))
                    [GeneratedHashmapSlotState.Empty false]
                    [_ true])
                    (set! index (bit-and (+ index 1) mask)))
                  (unsafe
                    (ptr-write!
                      (ptr-offset fresh-data index)
                      (ptr-read old-ptr))))]
              [_ unit])
            (set!
              old-ptr
              (unsafe
                (ptr-offset old-ptr 1)))
            (set! scan (+ scan 1))))
        `(let
          [old-slots : (& map (__tl_dyn-array GeneratedHashmapSlot))
            (& map.slots)]
          [old-count : i64 (array-length old-slots)]
          (while (< scan old-count)
            (let
              [slot : (& map GeneratedHashmapSlot)
                (& (array-ref old-slots scan))]
              (match (__tl-project-field-name slot "state")
                [GeneratedHashmapSlotState.Occupied
                  (let
                    [hash : i64 (__tl-project-field-name slot "hash")]
                    [index : i64 (slot-index hash mask)]
                    (while (match (__tl-project-field-name
                      (array-ref fresh index)
                      "state")
                      [GeneratedHashmapSlotState.Empty false]
                      [_ true])
                      (set! index (bit-and (+ index 1) mask)))
                    (publish-occupied!
                      (&mut fresh)
                      index
                      ,copy-slot-key
                      ,copy-slot-value
                      hash))]
                [_ unit]))
            (set! scan (+ scan 1)))))]
    [get-value-or-body : comptime.Expr
      (if scalar-family
        `(let
          [slots : (& map (__tl_dyn-array GeneratedHashmapSlot)) (& map.slots)]
          [data : (Ptr GeneratedHashmapSlot)
            (unsafe
              (ptr-cast
                (__tl_array-data map.slots)
                : (Ptr GeneratedHashmapSlot)))]
          [cap : i64 (__tl_array-length slots)]
          ;; A zero-length table is reachable through a ZII-initialized map, and
          ;; its mask would be -1 -- the guard is what keeps the masked cursor
          ;; in bounds, not decoration.
          (if (<= cap 0)
            fallback
            (let
              [mask : i64 (- cap 1)]
              [cursor : i64 (slot-index (hash-key key) mask)]
              [start : i64 cursor]
              (while true
                ;; Occupied leads the arm order: it is the tag every
                ;; collision step reads, so the common step classifies a
                ;; slot in one compare instead of falling through two.
                (let
                  [slot-ptr : (Ptr GeneratedHashmapSlot)
                    (unsafe
                      (ptr-offset data cursor))]
                  (match (unsafe
                    (__tl-project-field-name (deref slot-ptr) "state"))
                    [GeneratedHashmapSlotState.Occupied
                      (if (=
                        (unsafe
                          (__tl-project-field-name (deref slot-ptr) "key"))
                        key)
                        (return
                          (unsafe
                            (__tl-project-field-name (deref slot-ptr) "value")))
                        (set! cursor (bit-and (+ cursor 1) mask)))]
                    [GeneratedHashmapSlotState.Empty (return fallback)]
                    [GeneratedHashmapSlotState.Tombstone
                      (set! cursor (bit-and (+ cursor 1) mask))]))
                ;; Wrap detection is the walked bound: a masked cursor over
                ;; a positive power-of-two capacity returns to `start` only
                ;; after visiting all `cap` slots.
                (if (= cursor start)
                  (return fallback)
                  unit))
              fallback)))
        `(lookup-value-or (get map key) fallback))]
    [update-slot-body : comptime.Expr
      `(set-occupied-value! (&mut map.slots) index value)]
    [growth-limit-body : comptime.Expr
      (if scalar-family
        `(- capacity (shr capacity 2))
        `(if (< capacity 4)
          (- capacity 1)
          (- capacity (shr capacity 2))))]
    [insert-ref-body : comptime.Expr
      (if scalar-family
        `(let
          [cap : i64 (__tl_array-length map.slots)]
          ;; Preserve the pre-probe len + deleted condition through the
          ;; cached limit: below the threshold at least one Empty slot
          ;; remains in the table.
          ;; Perform this exactly once before deriving data or probing, so a
          ;; grow cannot invalidate the raw pointer used by the loop.
          ;; `len` and `growth-limit` are public, so a forged pair can skip
          ;; the threshold; the capacity term reads the backing array itself,
          ;; so a zero-capacity (ZII) table always grows before its mask
          ;; (-1) is derived (#10946). One unsigned compare covers both: it
          ;; holds exactly when `0 < growth-limit - len <= cap`, which the
          ;; unforged range satisfies iff `len < growth-limit`, and which no
          ;; zero-capacity table satisfies. It adds no block, so the hot
          ;; insert stays inlinable, and the probe reuses `cap`.
          (if (<
            (cast (- (- map.growth-limit map.len) 1) : u64)
            (cast cap : u64))
            unit
            (begin
              (grow! map)
              (set! cap (__tl_array-length map.slots))))
          (let
            [data : (MutPtr GeneratedHashmapSlot)
              (unsafe
                (ptr-cast
                  (__tl_array-data map.slots)
                  : (MutPtr GeneratedHashmapSlot)))]
            ;; with-capacity and grow! preserve a positive power-of-two
            ;; capacity, and the guard above grows an empty table, making the
            ;; masked initial cursor in bounds.
            [hash : i64 (hash-key key)]
            [mask : i64 (- cap 1)]
            [cursor : i64 (slot-index hash mask)]
            [start : i64 cursor]
            [first : i64 -1]
            ;; The growth predicate leaves an Empty slot in a table whose
            ;; fields are not forged; otherwise the masked cursor returns to
            ;; `start` after `cap` steps, which ends the loop below.
            (while true
              (let
                [slot-ptr : (MutPtr GeneratedHashmapSlot)
                  (unsafe
                    (ptr-offset data cursor))]
                (match (unsafe
                  (__tl-project-field-name (deref slot-ptr) "state"))
                  [GeneratedHashmapSlotState.Empty
                    (if (< first 0)
                      (begin
                        (unsafe
                          (ptr-write!
                            slot-ptr
                            (GeneratedHashmapSlot
                              (GeneratedHashmapSlotState.Occupied)
                              key
                              value)))
                        (set! map.len (+ map.len 1))
                        (return unit))
                      (begin
                        (unsafe
                          (ptr-write!
                            (ptr-offset data first)
                            (GeneratedHashmapSlot
                              (GeneratedHashmapSlotState.Occupied)
                              key
                              value)))
                        (set! map.len (+ map.len 1))
                        (set! map.growth-limit (+ map.growth-limit 1))
                        (return unit)))]
                  [GeneratedHashmapSlotState.Tombstone
                    (if (< first 0)
                      (set! first cursor)
                      unit)
                    (set! cursor (bit-and (+ cursor 1) mask))]
                  [GeneratedHashmapSlotState.Occupied
                    (if (=
                      (unsafe
                        (__tl-project-field-name (deref slot-ptr) "key"))
                      key)
                      (begin
                        (unsafe
                          (ptr-write!
                            (ptr-offset (ptr-cast slot-ptr : (MutPtr i64)) 2)
                            value))
                        (return unit))
                      (set! cursor (bit-and (+ cursor 1) mask)))]))
              ;; Map values may be shallow-copied while sharing their
              ;; slot descriptor. Preserve the prior Full-table behavior
              ;; for a stale copied len without a per-probe counter.
              (if (= cursor start)
                (if (< first 0)
                  (return unit)
                  (begin
                    (unsafe
                      (ptr-write!
                        (ptr-offset data first)
                        (GeneratedHashmapSlot
                          (GeneratedHashmapSlotState.Occupied)
                          key
                          value)))
                    (set! map.len (+ map.len 1))
                    (set! map.growth-limit (+ map.growth-limit 1))
                    (return unit)))
                unit))
            unit))
        `(begin
          (if (needs-grow? map)
            (grow! map)
            unit)
          (let
            [hash : i64 (hash-key ,owned-hash-arg)]
            (match (probe (& map.slots) (capacity map) ,owned-query-key hash)
              [(GeneratedHashmapProbe.Found index) ,update-slot-body]
              [(GeneratedHashmapProbe.Absent index)
                (let
                  [was-tombstone : bool
                    (match (__tl-project-field-name
                      (array-ref map.slots index)
                      "state")
                      [GeneratedHashmapSlotState.Tombstone true]
                      [_ false])]
                  (publish-occupied!
                    (&mut map.slots)
                    index
                    ,insert-key-copy
                    value
                    hash)
                  (set! map.len (+ map.len 1))
                  (if was-tombstone
                    (set! map.growth-limit (+ map.growth-limit 1))
                    unit))]
              [GeneratedHashmapProbe.Full
                (grow! map)
                (insert-ref! map key value)]))))]
    ;; Probe body. The scalar arm has no stored hash to pre-compare against, so
    ;; it confirms the key directly, and Occupied leads the arm order because it
    ;; is the tag every collision step reads. Probe order, wrap rule,
    ;; first-tombstone reuse, and the walked bound are identical either way, so
    ;; a key lands in the same slot index and iteration order is unchanged.
    [probe-decl : comptime.Expr
      (if scalar-family
        `(define (probe
          [slots : (& slots (__tl_dyn-array GeneratedHashmapSlot))]
          [capacity : i64]
          [key : ,query-key-type]
          [hash : i64]) : GeneratedHashmapProbe
          (if (<= capacity 0)
            (GeneratedHashmapProbe.Full)
            (let
              [cursor : i64 (slot-index hash (- capacity 1))]
              [walked : i64 0]
              [first : i64 -1]
              [mask : i64 (- capacity 1)]
              (while (< walked capacity)
                (let
                  [slot : (& slots GeneratedHashmapSlot)
                    (& (array-ref slots cursor))]
                  (match (__tl-project-field-name slot "state")
                    [GeneratedHashmapSlotState.Occupied
                      (if ,probe-key-eq-body
                        (return (GeneratedHashmapProbe.Found cursor))
                        (begin
                          (set! cursor (bit-and (+ cursor 1) mask))
                          (set! walked (+ walked 1))))]
                    [GeneratedHashmapSlotState.Empty
                      (return
                        (GeneratedHashmapProbe.Absent
                          (if (>= first 0)
                            first
                            cursor)))]
                    [GeneratedHashmapSlotState.Tombstone
                      (if (< first 0)
                        (set! first cursor)
                        unit)
                      (set! cursor (bit-and (+ cursor 1) mask))
                      (set! walked (+ walked 1))])))
              (if (>= first 0)
                (GeneratedHashmapProbe.Absent first)
                (GeneratedHashmapProbe.Full)))))
        `(define (probe
          [slots : (& slots (__tl_dyn-array GeneratedHashmapSlot))]
          [capacity : i64]
          [key : ,query-key-type]
          [hash : i64]) : GeneratedHashmapProbe
          (if (<= capacity 0)
            (GeneratedHashmapProbe.Full)
            (let
              [cursor : i64 (slot-index hash (- capacity 1))]
              [walked : i64 0]
              [first : i64 -1]
              [mask : i64 (- capacity 1)]
              (while (< walked capacity)
                (let
                  [slot : (& slots GeneratedHashmapSlot)
                    (& (array-ref slots cursor))]
                  (match (__tl-project-field-name slot "state")
                    [GeneratedHashmapSlotState.Empty
                      (return
                        (GeneratedHashmapProbe.Absent
                          (if (>= first 0)
                            first
                            cursor)))]
                    [GeneratedHashmapSlotState.Tombstone
                      (if (< first 0)
                        (set! first cursor)
                        unit)
                      (set! cursor (bit-and (+ cursor 1) mask))
                      (set! walked (+ walked 1))]
                    [GeneratedHashmapSlotState.Occupied
                      (if (if (= (__tl-project-field-name slot "hash") hash)
                        ,probe-key-eq-body
                        false)
                        (return (GeneratedHashmapProbe.Found cursor))
                        (begin
                          (set! cursor (bit-and (+ cursor 1) mask))
                          (set! walked (+ walked 1))))])))
              (if (>= first 0)
                (GeneratedHashmapProbe.Absent first)
                (GeneratedHashmapProbe.Full))))))]
    ;; One index-returning lookup backs get/contains/remove for every family.
    ;; The scalar arm scans through the raw data pointer with the probe order,
    ;; wrap rule and bound `probe` uses; the general arm keeps `probe` so the
    ;; stored-hash pre-compare still guards an expensive `key-eq?`. Absent is
    ;; -1. First-tombstone reuse is an insert-side rule and is never observable
    ;; through a read-only lookup, so dropping the payload enum here changes no
    ;; slot index and no iteration order.
    [find-index-decl : comptime.Expr
      (if scalar-family
        `(define (find-index [map : (& map Map)] [key : ,query-key-type]) : i64
          (let
            [slots : (& map (__tl_dyn-array GeneratedHashmapSlot))
              (& map.slots)]
            [data : (Ptr GeneratedHashmapSlot)
              (unsafe
                (ptr-cast
                  (__tl_array-data map.slots)
                  : (Ptr GeneratedHashmapSlot)))]
            [cap : i64 (__tl_array-length slots)]
            (if (<= cap 0)
              -1
              (let
                [mask : i64 (- cap 1)]
                [cursor : i64 (slot-index (hash-key key) mask)]
                [start : i64 cursor]
                (while true
                  (let
                    [slot-ptr : (Ptr GeneratedHashmapSlot)
                      (unsafe
                        (ptr-offset data cursor))]
                    (match (unsafe
                      (__tl-project-field-name (deref slot-ptr) "state"))
                      [GeneratedHashmapSlotState.Occupied
                        (if (=
                          (unsafe
                            (__tl-project-field-name (deref slot-ptr) "key"))
                          key)
                          (return cursor)
                          (set! cursor (bit-and (+ cursor 1) mask)))]
                      [GeneratedHashmapSlotState.Empty (return -1)]
                      [GeneratedHashmapSlotState.Tombstone
                        (set! cursor (bit-and (+ cursor 1) mask))]))
                  (if (= cursor start)
                    (return -1)
                    unit))
                -1))))
        `(define (find-index [map : (& map Map)] [key : ,query-key-type]) : i64
          (match (probe
            (& map.slots)
            (capacity map)
            ,reusable-query-key
            (hash-key ,reusable-hash-arg))
            [(GeneratedHashmapProbe.Found index) index]
            [_ -1])))]
    ;; Scalar lookup walks the probe itself rather than routing through
    ;; `find-index` and then re-deriving the slot from the returned index.
    ;; `find-index` only ever reports a slot it has already classified Occupied
    ;; with a matching key, so the bounds check `array-ref` repeats and the
    ;; state re-match after it are both provably redundant, and the index round
    ;; trip costs a call besides. The probe order, hash, wrap rule and
    ;; terminating bound below are the ones `find-index` uses, character for
    ;; character, so a key resolves to the same slot and iteration order is
    ;; untouched.
    [scalar-lookup-body : comptime.Expr
      `(let
        [slots : (& map (__tl_dyn-array GeneratedHashmapSlot)) (& map.slots)]
        [data : (Ptr GeneratedHashmapSlot)
          (unsafe
            (ptr-cast (__tl_array-data map.slots) : (Ptr GeneratedHashmapSlot)))]
        [cap : i64 (__tl_array-length slots)]
        (if (<= cap 0)
          (LookupMissing)
          (let
            [mask : i64 (- cap 1)]
            [cursor : i64 (slot-index (hash-key key) mask)]
            [start : i64 cursor]
            (while true
              (let
                [slot-ptr : (Ptr GeneratedHashmapSlot)
                  (unsafe
                    (ptr-offset data cursor))]
                (match (unsafe
                  (__tl-project-field-name (deref slot-ptr) "state"))
                  [GeneratedHashmapSlotState.Occupied
                    (if (=
                      (unsafe
                        (__tl-project-field-name (deref slot-ptr) "key"))
                      key)
                      (return
                        (LookupFound
                          (unsafe
                            (__tl-project-field-name (deref slot-ptr) "value"))))
                      (set! cursor (bit-and (+ cursor 1) mask)))]
                  [GeneratedHashmapSlotState.Empty (return (LookupMissing))]
                  [GeneratedHashmapSlotState.Tombstone
                    (set! cursor (bit-and (+ cursor 1) mask))]))
              (if (= cursor start)
                (return (LookupMissing))
                unit))
            (LookupMissing))))]
    [get-borrowed-body : comptime.Expr
      (if scalar-family
        scalar-lookup-body
        `(let
          [index : i64 (find-index map key)]
          (if (< index 0)
            (LookupMissing)
            (let
              [slot : (& map GeneratedHashmapSlot)
                (& (array-ref map.slots index))]
              (match (__tl-project-field-name slot "state")
                [GeneratedHashmapSlotState.Occupied
                  (LookupFound ,copy-slot-value)]
                [_ (LookupMissing)])))))]
    ;; `get` and `get-borrowed` take the same argument for a scalar key, so the
    ;; owned entry point is the borrowed one; emitting the probe rather than a
    ;; forwarding call keeps the 31M-per-self-compile owned lookups off a frame
    ;; adjust and a jump that exist only to rename the parameter.
    [get-body : comptime.Expr
      (if scalar-family
        scalar-lookup-body
        `(get-borrowed map ,owned-query-key))]
    [get-value-borrowed-body : comptime.Expr
      `(let
        [index : i64 (find-index map key)]
        (if (< index 0)
          (borrowed-value-missing map)
          (match (__tl-project-field-name (array-ref map.slots index) "state")
            [GeneratedHashmapSlotState.Occupied
              (borrowed-value-found (slot-value-borrowed map index))]
            [_ (borrowed-value-missing map)])))]
    [mut-entry-value-or-body : comptime.Expr
      `(if entry.present
        (let
          [slot (& (array-ref entry.slots entry.index))]
          (match (__tl-project-field-name slot "state")
            [GeneratedHashmapSlotState.Occupied ,copy-slot-value]
            [_ fallback]))
        fallback)]
    [mut-entry-set-body : comptime.Expr
      `(if entry.present
        (set-occupied-value! entry.slots entry.index value)
        unit)]
    ;; Iteration walks every slot of the table, so the bounds check `array-ref`
    ;; repeats per slot is pure overhead against a cursor the loop condition
    ;; already bounds by the same length. The scalar arm reads through the raw
    ;; data pointer; the visit order, and therefore the iteration order, is
    ;; unchanged.
    [next-occupied-body : comptime.Expr
      (if scalar-family
        `(let
          [slots : (& map (__tl_dyn-array GeneratedHashmapSlot)) (& map.slots)]
          [data : (Ptr GeneratedHashmapSlot)
            (unsafe
              (ptr-cast
                (__tl_array-data map.slots)
                : (Ptr GeneratedHashmapSlot)))]
          [cap : i64 (__tl_array-length slots)]
          [index : i64
            (if (< from 0)
              0
              from)]
          (while (< index cap)
            (match (unsafe
              (__tl-project-field-name (deref (ptr-offset data index)) "state"))
              [GeneratedHashmapSlotState.Occupied (return index)]
              [_ (set! index (+ index 1))]))
          index)
        `(let
          [index : i64
            (if (< from 0)
              0
              from)]
          [cap : i64 (capacity map)]
          [found : bool false]
          (while (and (not found) (< index cap))
            (match (__tl-project-field-name (array-ref map.slots index) "state")
              [GeneratedHashmapSlotState.Occupied (set! found true)]
              [_ (set! index (+ index 1))]))
          index))]
    [entry-at-body : comptime.Expr
      (if scalar-family
        `(if (and (>= index 0) (< index (capacity map)))
          (let
            [data : (Ptr GeneratedHashmapSlot)
              (unsafe
                (ptr-cast
                  (__tl_array-data map.slots)
                  : (Ptr GeneratedHashmapSlot)))]
            [slot-ptr : (Ptr GeneratedHashmapSlot)
              (unsafe
                (ptr-offset data index))]
            (match (unsafe
              (__tl-project-field-name (deref slot-ptr) "state"))
              [GeneratedHashmapSlotState.Occupied
                (EntrySome
                  (unsafe
                    (__tl-project-field-name (deref slot-ptr) "key"))
                  (unsafe
                    (__tl-project-field-name (deref slot-ptr) "value")))]
              [_ (EntryNone)]))
          (EntryNone))
        `(if (and (>= index 0) (< index (capacity map)))
          (let
            [slot : (& map GeneratedHashmapSlot)
              (& (array-ref map.slots index))]
            (match (__tl-project-field-name slot "state")
              [GeneratedHashmapSlotState.Occupied
                (EntrySome ,copy-slot-key ,copy-slot-value)]
              [_ (EntryNone)]))
          (EntryNone)))]
    ;; The scalar family drops the stored hash field; every other family keeps
    ;; it, because their `key-eq?` is expensive enough that the hash pre-compare
    ;; earns its slot word. State leads both structs so their field offsets
    ;; remain exactly those of the former enum layout.
    [slot-payload-decl : comptime.Expr
      (if scalar-family
        `(begin
          (defenum GeneratedHashmapSlotState
            (Empty)
            (Tombstone)
            (Occupied))
          (defstruct GeneratedHashmapSlot
            (state GeneratedHashmapSlotState)
            (key ,K)
            (value ,V)))
        `(begin
          (defenum GeneratedHashmapSlotState
            (Empty)
            (Tombstone)
            (Occupied))
          (defstruct GeneratedHashmapSlot
            (state GeneratedHashmapSlotState)
            (key ,K)
            (value ,V)
            (hash i64))))]
    [clone-occupied : comptime.Expr
      (if scalar-family
        `(publish-occupied! (&mut fresh) index ,copy-slot-key ,copy-slot-value)
        `(publish-occupied!
          (&mut fresh)
          index
          ,copy-slot-key
          ,copy-slot-value
          (__tl-project-field-name slot "hash")))]
    [publish-occupied-decl : comptime.Expr
      (if scalar-family
        `(define (publish-occupied!
          [slots : (&mut slots (__tl_dyn-array GeneratedHashmapSlot))]
          [index : i64]
          [key : ,K]
          [value : ,V]) : unit
          (let
            [slot : (&mut slots GeneratedHashmapSlot)
              (&mut (array-ref slots index))]
            (__tl-project-set-field-name slot "key" key)
            (__tl-project-set-field-name slot "value" value)
            (__tl-project-set-field-name
              slot
              "state"
              (GeneratedHashmapSlotState.Occupied))))
        `(define (publish-occupied!
          [slots : (&mut slots (__tl_dyn-array GeneratedHashmapSlot))]
          [index : i64]
          [key : ,K]
          [value : ,V]
          [hash : i64]) : unit
          (let
            [slot : (&mut slots GeneratedHashmapSlot)
              (&mut (array-ref slots index))]
            (__tl-project-set-field-name slot "key" key)
            (__tl-project-set-field-name slot "value" value)
            (__tl-project-set-field-name slot "hash" hash)
            (__tl-project-set-field-name
              slot
              "state"
              (GeneratedHashmapSlotState.Occupied)))))]
    (if (string.eq value-kind "unsupported")
      (comptime.comptime-error
        (comptime.string-append
          "hashmap: value type "
          (comptime.string-append
            (type-key V)
            (comptime.string-append
              " has unsupported value kind "
              (comptime.string-append
                (type-kind V)
                "; expected i64, String, struct, or enum")))))
      `(begin
        (module ,module-name)
        (import stdlib.hash as hash_mod)
        (import stdlib.string as string_mod)
        ,@key-module-imports
        ,@debug-decls
        ,slot-payload-decl
        (defenum GeneratedHashmapProbe
          (Found i64)
          (Absent i64)
          (Full))
        (defstruct Map
          (slots (__tl_dyn-array GeneratedHashmapSlot))
          (len i64)
          (growth-limit i64))
        (defenum Lookup
          (LookupMissing)
          (LookupFound ,V))
        (defenum BorrowedValueLookup
          (:lifetimes map)
          (BorrowedValueMissing)
          (BorrowedValueFound (& map ,borrowed-value-type)))
        (defenum RemoveResult
          (RemoveOk)
          (RemoveMissing))
        (defenum EntryOrInsertResult
          (EntryOrInsertFound ,V)
          (EntryOrInsertInserted ,V))
        (defstruct MutEntry
          (:lifetimes map)
          (slots (&mut map (__tl_dyn-array GeneratedHashmapSlot)))
          (index i64)
          (present bool)
          (key ,K)
          (hash i64))
        (defenum Entry
          (EntryNone)
          (EntrySome ,K ,V))
        (define (hash-key [key : ,hash-key-param-type]) : i64
          ,hash-key-body)
        (define (slot-index [hash : i64] [mask : i64]) : i64
          ,slot-index-body)
        (define (key-eq?
          [left : ,key-eq-left-type]
          [right : ,key-eq-right-type]) : bool
          ,key-eq-body)
        ,publish-occupied-decl
        (define (set-occupied-value!
          [slots : (&mut slots (__tl_dyn-array GeneratedHashmapSlot))]
          [index : i64]
          [value : ,V]) : unit
          (let
            [slot : (&mut slots GeneratedHashmapSlot)
              (&mut (array-ref slots index))]
            (match (__tl-project-field-name slot "state")
              [GeneratedHashmapSlotState.Occupied
                (__tl-project-set-field-name slot "value" value)]
              [_ unit])
            unit))
        (define (mark-occupied-tombstone!
          [slots : (&mut slots (__tl_dyn-array GeneratedHashmapSlot))]
          [index : i64]) : unit
          (let
            [slot : (&mut slots GeneratedHashmapSlot)
              (&mut (array-ref slots index))]
            (__tl-project-set-field-name
              slot
              "state"
              (GeneratedHashmapSlotState.Tombstone))))
        (define (round-capacity [capacity : i64]) : i64
          (if (and (>= capacity 1) (= (bit-and capacity (- capacity 1)) 0))
            capacity
            (let
              [rounded : i64 1]
              (while (< rounded capacity)
                (set! rounded (stdlib.checked_size.add rounded rounded)))
              rounded)))
        (define (growth-limit-for [capacity : i64]) : i64
          ,growth-limit-body)
        ,probe-decl
        (define (with-capacity [capacity : i64]) : Map
          (let
            [cap : i64
              (round-capacity
                (if (< capacity 1)
                  1
                  capacity))]
            (Map
              (__tl_make-array GeneratedHashmapSlot cap)
              0
              (growth-limit-for cap))))
        (define (new) : Map
          (with-capacity 4))
        (define (len [map : (& map Map)]) : i64
          map.len)
        (define (capacity [map : (& map Map)]) : i64
          (__tl_array-length map.slots))
        (define (clone-map [map : (& map Map)]) : Map
          (let
            [cap : i64 (capacity map)]
            [fresh : (__tl_dyn-array GeneratedHashmapSlot)
              (__tl_make-array GeneratedHashmapSlot cap)]
            [index : i64 0]
            (while (< index cap)
              (let
                [slot : (& map GeneratedHashmapSlot)
                  (& (array-ref map.slots index))]
                (match (__tl-project-field-name slot "state")
                  [GeneratedHashmapSlotState.Occupied ,clone-occupied]
                  [GeneratedHashmapSlotState.Tombstone
                    (mark-occupied-tombstone! (&mut fresh) index)]
                  [_ unit]))
              (set! index (+ index 1)))
            (Map fresh map.len map.growth-limit)))
        (define (capacity-mut [map : (&mut map Map)]) : i64
          (__tl_array-length map.slots))
        (define (clear-ref! [map : (&mut map Map)]) : unit
          (let
            [cap : i64 (capacity-mut map)]
            [index : i64 0]
            (while (< index cap)
              (__tl-project-set-field-name
                (array-ref map.slots index)
                "state"
                (GeneratedHashmapSlotState.Empty))
              (set! index (+ index 1)))
            (set! map.len 0)
            (set! map.growth-limit (growth-limit-for cap))))
        (define (deleted [map : (& map Map)]) : i64
          (- (growth-limit-for (capacity map)) map.growth-limit))
        (define (is-empty? [map : (& map Map)]) : bool
          (<= map.len 0))
        (define (lookup-value-or [lookup : Lookup] [fallback : ,V]) : ,V
          (match lookup
            [(LookupFound value) value]
            [(LookupMissing) fallback]))
        ,find-index-decl
        (define (get-borrowed [map : (& map Map)] [key : ,query-key-type]) : Lookup
          ,get-borrowed-body)
        (define (get [map : (& map Map)] [key : ,K]) : Lookup
          ,get-body)
        (define (get-value-or [map : (& map Map)] [key : ,K] [fallback : ,V]) : ,V
          ,get-value-or-body)
        (define (borrowed-value-missing [_map : (& map Map)]) : (BorrowedValueLookup
            map)
          (BorrowedValueMissing))
        (define (borrowed-value-found [value : (& map ,borrowed-value-type)]) : (BorrowedValueLookup
            map)
          (BorrowedValueFound value))
        (define (slot-value-borrowed [map : (& map Map)] [index : i64]) : (&
            map
            ,borrowed-value-type)
          (& (__tl-project-field-name (array-ref map.slots index) "value")))
        (define (get-value-borrowed [map : (& map Map)] [key : ,query-key-type]) : (BorrowedValueLookup
            map)
          ,get-value-borrowed-body)
        (define (borrowed-value-found? [lookup : (BorrowedValueLookup map)]) : bool
          (match lookup
            [(BorrowedValueFound _) true]
            [(BorrowedValueMissing) false]))
        (define (contains-borrowed? [map : (& map Map)] [key : ,query-key-type]) : bool
          (>= (find-index map key) 0))
        (define (contains? [map : (& map Map)] [key : ,K]) : bool
          (contains-borrowed? map ,owned-query-key))
        (define (grow! [map : (&mut map Map)]) : unit
          (let
            [old-capacity : i64 (capacity-mut map)]
            ;; `slots` is a public field, so the old length need not be a
            ;; power of two. Rounding keeps the rehash walk below a full cycle
            ;; over `fresh`, which holds more slots than the old table, so
            ;; each unbounded placement loop reaches an Empty slot.
            [new-capacity : i64
              (round-capacity
                (stdlib.checked_size.add old-capacity old-capacity))]
            [fresh : (__tl_dyn-array GeneratedHashmapSlot)
              (__tl_make-array GeneratedHashmapSlot new-capacity)]
            [scan : i64 0]
            ;; Read the capacity back off `fresh` and mask with that, under an
            ;; explicit `cap >= 1` guard. `__tl_array-length fresh` is
            ;; `new-capacity` by construction, so the arithmetic is unchanged --
            ;; but it gives the optimizer ONE value serving as both the mask base
            ;; and the bound on every `array-ref fresh`, which is what lets it
            ;; prove `hash & (cap - 1)` is in range and drop the probe-loop
            ;; bounds checks. Masking only bounds the index when `cap >= 1`
            ;; (at `cap = 0` the mask is -1 and masking bounds nothing), so the
            ;; guard is what makes the proof available rather than decoration.
            [cap : i64 (__tl_array-length fresh)]
            [mask : i64 (- cap 1)]
            (if (>= cap 1)
              ,grow-rehash-body
              unit)
            (set! map.slots fresh)
            (set! map.growth-limit (growth-limit-for cap))))
        (define (needs-grow? [map : (&mut map Map)]) : bool
          (>= map.len map.growth-limit))
        (define (insert-ref! [map : (&mut map Map)] [key : ,K] [value : ,V]) : unit
          ,insert-ref-body)
        (define (insert-or-update-ref!
          [map : (&mut map Map)]
          [key : ,K]
          [value : ,V]) : unit
          (insert-ref! map key value))
        (define (insert-if-absent-ref!
          [map : (&mut map Map)]
          [key : ,K]
          [value : ,V]) : bool
          (if (contains-borrowed? (& map) ,owned-query-key)
            false
            (begin
              (insert-ref! map key value)
              true)))
        (define (remove-borrowed-ref!
          [map : (&mut map Map)]
          [key : ,query-key-type]) : RemoveResult
          (let
            [index : i64 (find-index (& map) key)]
            (if (< index 0)
              (RemoveMissing)
              (begin
                (mark-occupied-tombstone! (&mut map.slots) index)
                (set! map.len (- map.len 1))
                (set! map.growth-limit (- map.growth-limit 1))
                (RemoveOk)))))
        (define (remove-ref! [map : (&mut map Map)] [key : ,K]) : RemoveResult
          (remove-borrowed-ref! map ,owned-query-key))
        (define (remove-ok? [result : RemoveResult]) : bool
          (match result
            [(RemoveOk) true]
            [(RemoveMissing) false]))
        (define (entry-or-insert-ref!
          [map : (&mut map Map)]
          [key : ,K]
          [default-value : ,V]) : EntryOrInsertResult
          (match (get-borrowed (& map) ,owned-query-key)
            [(LookupFound value) (EntryOrInsertFound value)]
            [(LookupMissing)
              (insert-ref! map key (stdlib.clone.deep default-value))
              (EntryOrInsertInserted default-value)]))
        (define (entry-or-insert-inserted? [result : EntryOrInsertResult]) : bool
          (match result
            [(EntryOrInsertInserted _) true]
            [(EntryOrInsertFound _) false]))
        (define (entry-or-insert-value-or
          [result : EntryOrInsertResult]
          [fallback : ,V]) : ,V
          (match result
            [(EntryOrInsertFound value) value]
            [(EntryOrInsertInserted value) value]))
        (define (get-mut-entry-borrowed
          [map : (&mut map Map)]
          [key : ,query-key-type]) : (MutEntry map)
          (let
            [hash : i64 (hash-key ,reusable-hash-arg)]
            [slots : (&mut map (__tl_dyn-array GeneratedHashmapSlot))
              (&mut map.slots)]
            [result : GeneratedHashmapProbe
              (probe (& slots) (array-length slots) ,reusable-query-key hash)]
            (match result
              [(GeneratedHashmapProbe.Found index)
                (MutEntry slots index true ,query-owned-key hash)]
              [(GeneratedHashmapProbe.Absent index)
                (MutEntry slots index false ,query-owned-key hash)]
              [GeneratedHashmapProbe.Full
                (MutEntry slots -1 false ,query-owned-key hash)])))
        (define (get-mut-entry [map : (&mut map Map)] [key : ,K]) : (MutEntry
            map)
          (get-mut-entry-borrowed map ,owned-query-key))
        (define (mut-entry-present? [entry : (& entry (MutEntry map))]) : bool
          entry.present)
        (define (mut-entry-value-or
          [entry : (& entry (MutEntry map))]
          [fallback : ,V]) : ,V
          ,mut-entry-value-or-body)
        (define (mut-entry-set! [entry : (MutEntry map)] [value : ,V]) : unit
          ,mut-entry-set-body)
        (define (next-occupied [map : (& map Map)] [from : i64]) : i64
          ,next-occupied-body)
        (define (entry-at [map : (& map Map)] [index : i64]) : Entry
          ,entry-at-body)
        (define (entry-value-or [entry : Entry] [fallback : ,V]) : ,V
          (match entry
            [(EntrySome _ value) value]
            [(EntryNone) fallback]))
        (defmacro (insert! [place : Expr] [key : Expr] [value : Expr]) : unit
          (expr-mut-call2 (expr-var ,insert-helper-name) place key value))
        (defmacro (insert-or-update! [place : Expr] [key : Expr] [value : Expr]) : unit
          (expr-mut-call2
            (expr-var ,insert-or-update-helper-name)
            place
            key
            value))
        (defmacro (insert-if-absent! [place : Expr] [key : Expr] [value : Expr]) : bool
          (expr-mut-call2
            (expr-var ,insert-if-absent-helper-name)
            place
            key
            value))
        (defmacro (remove! [place : Expr] [key : Expr]) : RemoveResult
          (expr-mut-call1 (expr-var ,remove-helper-name) place key))
        (defmacro (remove-borrowed! [place : Expr] [key : Expr]) : RemoveResult
          (expr-mut-call1 (expr-var ,remove-borrowed-helper-name) place key))
        (defmacro (entry-or-insert!
          [place : Expr]
          [key : Expr]
          [default-value : Expr]) : EntryOrInsertResult
          (expr-mut-call2
            (expr-var ,entry-or-insert-helper-name)
            place
            key
            default-value))))))

;; Aggregate fixture types exercise generated struct/enum values and nested
;; nominal keys without retaining any concrete map implementation.
(cfg
  test
  (defstruct HashPayload
    (score i64)
    (weight i64)))

(cfg
  test
  (defenum HashState
    (HashReady i64)
    (HashFailed)
    (HashPaused i64)))

(cfg
  test
  (defstruct HashPoint
    (x i64)
    (enabled bool)
    (label String)
    (code char)))

(cfg
  test
  (defenum HashTag
    (HashTagNone)
    (HashTagNumber i64)
    (HashTagOtherNumber i64)
    (HashTagText bool String char)))

(cfg
  test
  (defstruct HashNestedKey
    (point HashPoint)
    (tag HashTag)))

(cfg test (stdlib.clone.gen-clone HashPoint))

(cfg test (stdlib.clone.gen-clone HashTag))

(cfg test (stdlib.clone.gen-clone HashNestedKey))

(cfg test (stdlib.eq.gen HashPoint))

(cfg test (stdlib.hash.gen HashPoint))

(cfg test (stdlib.eq.gen HashTag))

(cfg test (stdlib.hash.gen HashTag))

(cfg test (stdlib.eq.gen HashNestedKey))

(cfg test (stdlib.hash.gen HashNestedKey))

(cfg test (import stdlib.test))
(cfg test (import (hashmap String i64) as hashmap_string_i64))
(cfg test (import (hashmap String String) as hashmap_string_string))
(cfg test (import (hashmap i64 i64) as hashmap_i64_i64))
(cfg test (import (hashmap i64 String) as hashmap_i64_string))
(cfg test (import (hashmap String HashPayload) as hashmap_string_payload))
(cfg test (import (hashmap i64 HashState) as hashmap_i64_state))
(cfg test (import (hashmap HashNestedKey i64) as hashmap_nested_i64))

;: Compare an owned test string without borrowing a temporary call result.
(cfg
  test
  (define (hashmap-test-assert-string
    [actual : String]
    [expected : String]
    [message : String]) : unit
    (test.assert-string-eq (& actual) (& expected) message)))

;: Test helper for aggregate values.
(cfg
  test
  (define (hash-payload-score [value : HashPayload]) : i64
    (+ value.score value.weight)))

;: Test helper for aggregate enum values.
(cfg
  test
  (define (hash-state-score [value : HashState]) : i64
    (match value
      [(HashReady score) score]
      [(HashFailed) -1]
      [(HashPaused score) (- 0 score)])))

;: Stable nested-key fixture.
(cfg
  test
  (define (hash-key-alpha) : HashNestedKey
    (HashNestedKey (HashPoint 1 true "alpha" 'A') (HashTagNumber 7))))

;: Equal-but-distinct nested-key fixture.
(cfg
  test
  (define (hash-key-alpha-copy) : HashNestedKey
    (HashNestedKey (HashPoint 1 true "alpha" 'A') (HashTagNumber 7))))

;: Same payload with a distinct enum tag.
(cfg
  test
  (define (hash-key-beta) : HashNestedKey
    (HashNestedKey (HashPoint 1 true "alpha" 'A') (HashTagOtherNumber 7))))

;: Missing nested-key fixture.
(cfg
  test
  (define (hash-key-missing) : HashNestedKey
    (HashNestedKey (HashPoint 99 false "missing" 'M') (HashTagNumber 7))))

(cfg
  test
  (test
    hashmap-generated-string-and-i64-families
    (let
      [sm : hashmap_string_i64.Map (hashmap_string_i64.with-capacity 1)]
      [im : hashmap_i64_i64.Map (hashmap_i64_i64.with-capacity 1)]
      (hashmap_string_i64.insert! sm "alpha" 10)
      (hashmap_string_i64.insert! sm "beta" 20)
      (hashmap_i64_i64.insert! im 1 100)
      (hashmap_i64_i64.insert! im 2 200)
      (test.assert-i64-eq
        (hashmap_string_i64.lookup-value-or
          (hashmap_string_i64.get (& sm) "alpha")
          -1)
        10
        "generated string-key lookup")
      (test.assert-i64-eq
        (hashmap_i64_i64.get-value-or (& im) 2 -1)
        200
        "generated i64-key lookup")
      (test.assert-true
        (hashmap_string_i64.remove-ok? (hashmap_string_i64.remove! sm "beta"))
        "generated string-key remove")
      (test.assert-true
        (hashmap_i64_i64.insert-if-absent! im 3 300)
        "generated i64 insert-if-absent")
      (let
        [old-capacity : i64 (hashmap_i64_i64.capacity (& im))]
        (hashmap_i64_i64.remove! im 1)
        (hashmap_i64_i64.clear-ref! (&mut im))
        (test.assert-true
          (hashmap_i64_i64.is-empty? (& im))
          "generated i64 clear empties map")
        (test.assert-i64-eq
          (hashmap_i64_i64.capacity (& im))
          old-capacity
          "generated i64 clear retains capacity")
        (test.assert-i64-eq
          (hashmap_i64_i64.deleted (& im))
          0
          "generated i64 clear removes tombstones")
        (hashmap_i64_i64.insert! im 4 400)
        (test.assert-i64-eq
          (hashmap_i64_i64.get-value-or (& im) 4 -1)
          400
          "generated i64 insert after clear")))))

(cfg
  test
  (test
    hashmap-generated-string-values-and-mut-entry
    (let
      [key : String "alpha"]
      [sm : hashmap_string_string.Map (hashmap_string_string.new)]
      [im : hashmap_i64_string.Map (hashmap_i64_string.new)]
      (hashmap_string_string.insert! sm "alpha" "red")
      (hashmap_string_string.insert! sm "alpha" "blue")
      (hashmap_i64_string.insert! im 7 "seven")
      (let
        [entry : (hashmap_string_string.MutEntry sm)
          (hashmap_string_string.get-mut-entry-borrowed (&mut sm) (& key))]
        (test.assert-true
          (hashmap_string_string.mut-entry-present? entry)
          "generated mut entry present")
        (hashmap_string_string.mut-entry-set! entry "green"))
      (hashmap-test-assert-string
        (hashmap_string_string.lookup-value-or
          (hashmap_string_string.get (& sm) "alpha")
          "missing")
        "green"
        "generated string value update")
      (test.assert-true
        (hashmap_i64_string.borrowed-value-found?
          (hashmap_i64_string.get-value-borrowed (& im) 7))
        "generated borrowed string value"))))

(cfg
  test
  (test
    hashmap-generated-aggregate-families
    (let
      [alpha : HashNestedKey (hash-key-alpha)]
      [equal-alpha : HashNestedKey (hash-key-alpha-copy)]
      [beta : HashNestedKey (hash-key-beta)]
      [nested : hashmap_nested_i64.Map (hashmap_nested_i64.new)]
      [payloads : hashmap_string_payload.Map (hashmap_string_payload.new)]
      [states : hashmap_i64_state.Map (hashmap_i64_state.new)]
      (hashmap_nested_i64.insert! nested alpha 11)
      (hashmap_nested_i64.insert! nested beta 22)
      (hashmap_string_payload.insert! payloads "p" (HashPayload 3 4))
      (hashmap_i64_state.insert! states 1 (HashPaused 7))
      (hashmap_string_payload.insert! payloads "p" (HashPayload 5 6))
      (hashmap_i64_state.insert! states 1 (HashReady 9))
      (let
        [entry : (hashmap_string_payload.MutEntry payloads)
          (hashmap_string_payload.get-mut-entry (&mut payloads) "p")]
        (hashmap_string_payload.mut-entry-set! entry (HashPayload 7 8)))
      (let
        [entry : (hashmap_i64_state.MutEntry states)
          (hashmap_i64_state.get-mut-entry (&mut states) 1)]
        (hashmap_i64_state.mut-entry-set! entry (HashPaused 4)))
      (test.assert-i64-eq
        (hashmap_nested_i64.lookup-value-or
          (hashmap_nested_i64.get (& nested) equal-alpha)
          -1)
        11
        "generated aggregate key equality")
      (test.assert-i64-eq
        (hash-payload-score
          (hashmap_string_payload.lookup-value-or
            (hashmap_string_payload.get (& payloads) "p")
            (HashPayload 0 0)))
        15
        "generated aggregate struct update and mut entry")
      (test.assert-i64-eq
        (hash-state-score
          (hashmap_i64_state.lookup-value-or
            (hashmap_i64_state.get (& states) 1)
            (HashFailed)))
        -4
        "generated aggregate enum update and mut entry"))))

(cfg
  test
  (test
    hashmap-generated-insert-update-tombstone-grow-parity
    (let
      [scalar : hashmap_i64_i64.Map (hashmap_i64_i64.with-capacity 4)]
      [general : hashmap_string_i64.Map (hashmap_string_i64.with-capacity 4)]
      [inactive-scalar : hashmap_i64_i64.Map (hashmap_i64_i64.with-capacity 1)]
      [inactive-general : hashmap_string_i64.Map
        (hashmap_string_i64.with-capacity 1)]
      (let
        [entry : (hashmap_i64_i64.MutEntry inactive-scalar)
          (hashmap_i64_i64.MutEntry (&mut inactive-scalar.slots) 0 true 99 0)]
        (hashmap_i64_i64.mut-entry-set! entry 77))
      (test.assert-i64-eq
        (hashmap_i64_i64.len (& inactive-scalar))
        0
        "present bit cannot make an empty slot writable")
      (hashmap_string_i64.insert! inactive-general "stale" 1)
      (test.assert-true
        (hashmap_string_i64.remove-ok?
          (hashmap_string_i64.remove! inactive-general "stale"))
        "stale-entry fixture creates a tombstone")
      (let
        [entry : (hashmap_string_i64.MutEntry inactive-general)
          (hashmap_string_i64.MutEntry
            (&mut inactive-general.slots)
            0
            true
            "stale"
            0)]
        (hashmap_string_i64.mut-entry-set! entry 77))
      (test.assert-i64-eq
        (hashmap_string_i64.lookup-value-or
          (hashmap_string_i64.get (& inactive-general) "stale")
          -1)
        -1
        "present bit cannot make a tombstone payload writable")
      (hashmap_i64_i64.insert! scalar 1 10)
      (hashmap_string_i64.insert! general "one" 10)
      (hashmap_i64_i64.insert! scalar 1 11)
      (hashmap_string_i64.insert! general "one" 11)
      (let
        [entry : (hashmap_i64_i64.MutEntry scalar)
          (hashmap_i64_i64.get-mut-entry (&mut scalar) 1)]
        (hashmap_i64_i64.mut-entry-set! entry 13))
      (let
        [entry : (hashmap_string_i64.MutEntry general)
          (hashmap_string_i64.get-mut-entry (&mut general) "one")]
        (hashmap_string_i64.mut-entry-set! entry 13))
      (test.assert-i64-eq
        (hashmap_i64_i64.get-value-or (& scalar) 1 -1)
        13
        "scalar insert and mut entry update in place")
      (test.assert-i64-eq
        (hashmap_string_i64.lookup-value-or
          (hashmap_string_i64.get (& general) "one")
          -1)
        13
        "general insert and mut entry update in place")
      (test.assert-true
        (hashmap_i64_i64.remove-ok? (hashmap_i64_i64.remove! scalar 1))
        "scalar remove creates tombstone")
      (test.assert-true
        (hashmap_string_i64.remove-ok?
          (hashmap_string_i64.remove! general "one"))
        "general remove creates tombstone")
      (test.assert-i64-eq
        (hashmap_i64_i64.deleted (& scalar))
        1
        "scalar tombstone count after remove")
      (test.assert-i64-eq
        (hashmap_string_i64.deleted (& general))
        1
        "general tombstone count after remove")
      (hashmap_i64_i64.insert! scalar 1 12)
      (hashmap_string_i64.insert! general "one" 12)
      (test.assert-i64-eq
        (hashmap_i64_i64.deleted (& scalar))
        0
        "scalar insert reuses one tombstone")
      (test.assert-i64-eq
        (hashmap_string_i64.deleted (& general))
        0
        "general insert reuses one tombstone")
      (hashmap_i64_i64.insert! scalar 2 20)
      (hashmap_i64_i64.insert! scalar 3 30)
      (hashmap_i64_i64.insert! scalar 4 40)
      (hashmap_string_i64.insert! general "two" 20)
      (hashmap_string_i64.insert! general "three" 30)
      (hashmap_string_i64.insert! general "four" 40)
      (test.assert-i64-eq
        (hashmap_i64_i64.capacity (& scalar))
        8
        "scalar growth runs exactly once before probing")
      (test.assert-i64-eq
        (hashmap_string_i64.capacity (& general))
        8
        "general growth runs exactly once before probing")
      (test.assert-i64-eq
        (hashmap_i64_i64.len (& scalar))
        4
        "scalar insert parity after growth")
      (test.assert-i64-eq
        (hashmap_string_i64.len (& general))
        4
        "general insert parity after growth")
      (test.assert-i64-eq
        (hashmap_i64_i64.get-value-or (& scalar) 1 -1)
        12
        "scalar tombstone value survives growth")
      (test.assert-i64-eq
        (hashmap_string_i64.lookup-value-or
          (hashmap_string_i64.get (& general) "one")
          -1)
        12
        "general tombstone value survives growth"))))

;: Key `j` (0 <= j < n) of a probe-distribution family: 0 is the #9555
;: `source * places + target` family (places = 4n, target = 3), 1 and 2 are
;: `j << 40` and `j << 48` (#10640), 3 is dense ids, 4 is `j + (j << 32)`,
;: 5 is a fixed pseudo-random sequence, and 6 is `(j << 16) * (2^32 + 1)`,
;: whose top half equals its bottom half above the mask.
(cfg
  test
  (define (hashmap-test-family-key [family : i64] [n : i64] [j : i64]) : i64
    (match family
      [0 (+ (* (+ j 1) (* n 4)) 3)]
      [1 (shl j 40)]
      [2 (shl j 48)]
      [3 j]
      [4 (+ j (shl j 32))]
      [6 (* (shl j 16) 4294967297)]
      [_
        (let
          [x : i64 (* (+ j 1) -7046029254386353131)]
          (* (bit-xor x (shr x 29)) -4658895280553007687))])))

;: Insert n keys of a `hashmap-test-family-key` family and return the
;: linear-probe displacement summed over every key, replayed through the map's
;: own `slot-index` at its final capacity. Every key must round-trip through
;: the real map.
(cfg
  test
  (define (hashmap-test-family-probes [family : i64] [n : i64]) : i64
    (let
      [m : hashmap_i64_i64.Map (hashmap_i64_i64.new)]
      [occupied : (Array i64 8192) (make-array i64 8192)]
      [j : i64 0]
      [probes : i64 0]
      (while (< j n)
        (hashmap_i64_i64.insert! m (hashmap-test-family-key family n j) j)
        (set! j (+ j 1)))
      (test.assert-i64-eq
        (hashmap_i64_i64.len (& m))
        n
        "family keys are distinct")
      (set! j 0)
      (while (< j n)
        (test.assert-i64-eq
          (hashmap_i64_i64.get-value-or
            (& m)
            (hashmap-test-family-key family n j)
            -1)
          j
          "family key round-trips")
        (set! j (+ j 1)))
      (let
        [mask : i64 (- (hashmap_i64_i64.capacity (& m)) 1)]
        (test.assert-true (< mask 8192) "family table fits the replay array")
        (set! j 0)
        (while (< j n)
          (let
            [cursor : i64
              (hashmap_i64_i64.slot-index
                (hashmap_i64_i64.hash-key (hashmap-test-family-key family n j))
                mask)]
            (while (= (array-ref occupied cursor) 1)
              (set! cursor (bit-and (+ cursor 1) mask))
              (set! probes (+ probes 1)))
            (set! (array-ref occupied cursor) 1))
          (set! j (+ j 1))))
      probes)))

;: The #9555 family keeps its own bound: at most one probe per key.
(cfg
  test
  (test
    hashmap-i64-structured-keys-spread-across-buckets
    (let
      [small : i64 (hashmap-test-family-probes 0 1024)]
      [large : i64 (hashmap-test-family-probes 0 4096)]
      (test.assert-true (<= small 1024) "N=1024 structured keys probe linearly")
      (test.assert-true (<= large 4096) "N=4096 structured keys probe linearly"))))

;: The tables end at load factor 1/2, where uniform hashing displaces about
;: n/2 keys in total, so `4 * n` leaves a wide margin; a family that shares
;: one probe chain costs about n^2 / 2.
(cfg
  test
  (test
    hashmap-i64-key-families-spread-across-buckets
    (let
      [family : i64 1]
      (while (<= family 6)
        (let
          [small : i64 (hashmap-test-family-probes family 2048)]
          [large : i64 (hashmap-test-family-probes family 4096)]
          (test.assert-true (<= small 8192) "N=2048 family keys probe linearly")
          (test.assert-true
            (<= large 16384)
            "N=4096 family keys probe linearly"))
        (set! family (+ family 1))))))

;: Dense ids below the capacity take distinct home slots.
(cfg
  test
  (test
    hashmap-i64-dense-ids-take-distinct-slots
    (test.assert-i64-eq
      (+
        (hashmap-test-family-probes 3 2048)
        (hashmap-test-family-probes 3 4096))
      0
      "dense ids never probe")))