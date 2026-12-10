;; compiler_intern_tests.tl - White-box tests for the interner: syntax ids,
;; id-space capacity, generated names, slices, persistent arenas, resets,
;; source-name sessions and qualified metadata.
(import compiler_allocation_profile as allocation_profile)
(import stdlib.iterator)
(import compiler_intern as ci)
(import compiler_owned_view as owned_view)
(import compiler_str_cat as str_cat)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

;; Layout queries need the struct names unqualified. Lint does not count a use
;; inside `(type ...)`.
;; lint-allow: unused-import
(import compiler_intern.InternId)

;; lint-allow: unused-import
(import compiler_intern.InternSyntaxId)

(cfg
  test
  (define (intern-id-size) : i64
    (comptime (size-of (type InternId)))))

(cfg
  test
  (define (intern-syntax-id-size) : i64
    (comptime (size-of (type InternSyntaxId)))))

(define (intern-compat-state-qualified-last-slash
  [state : (& state ci.InternCompatState)]
  [id : i64]) : i64
  (ci.intern-core-last-slash
    (unsafe
      (ptr-cast (__tl_array-data state.core) : (Ptr ci.CompilerInternCore)))
    id))

(define (intern-qualified-module [id : i64]) : String
  (let
    [module-id : i64 (ci.intern-qualified-module-id id)]
    (if (< module-id 0)
      ""
      (ci.intern-str module-id))))

(define (intern-qualified-metadata-case-ok?
  [id : i64]
  [qualified : bool]
  [last-slash : i64]
  [module-name : String]
  [base-name : String]) : bool
  (and
    (= (ci.intern-qualified-last-slash id) last-slash)
    (= (ci.intern-qualified? id) qualified)
    (ci.intern-private-string-eq (intern-qualified-module id) module-name)
    (ci.intern-private-string-eq (ci.intern-qualified-base id) base-name)))

(define (intern-syntax-id-tests-ok?) : bool
  (ci.intern-reset!)
  (let
    [source : ci.InternId (ci.intern-source-slice-id "pkg/name" 0 8)]
    [source-raw : i64 (ci.intern-id-value source)]
    [source-syntax : ci.InternSyntaxId
      (ci.intern-syntax-id-from-renderable source)]
    [generated : ci.InternId
      (ci.intern-id-from-renderable
        (ci.intern-generated-canonical-name "generated-name"))]
    [ok : bool
      (and
        (= (ci.intern-syntax-id-value source-syntax) source-raw)
        (ci.intern-private-string-eq
          (ci.intern-syntax-id-text source-syntax)
          "pkg/name")
        (ci.intern-private-string-eq
          (ci.intern-syntax-id-text
            (ci.intern-syntax-id-from-renderable generated))
          "generated-name"))]
    (ci.intern-reset!)
    ok))

;; The pool capacity remains a power-of-two storage and lookup-map contract.
;; Structural identities are session records and deliberately absent here.
(define (intern-id-space-capacity-tests-ok?) : bool
  (ci.intern-reset!)
  (let
    [capacity : i64 (ci.intern-capacity)]
    [source-init-cap : i64 (ci.intern-source-initial-capacity)]
    [gen-seg-size : i64 (ci.intern-generated-segment-size)]
    [source-map-len : i64
      (array-length
        (__tl-project-field (array-ref ci.intern-active-core 0) map-id-slots))]
    [gen-map-len : i64
      (array-length
        (__tl-project-field
          (array-ref ci.intern-active-core 0)
          gen-map-id-slots))]
    [ok : bool
      (and
        ;; A power of two, so `intern-bucket` masks instead of dividing.
        (> capacity 0)
        (= (bit-and capacity (- capacity 1)) 0)
        (= (bit-and source-init-cap (- source-init-cap 1)) 0)
        (= (% capacity source-init-cap) 0)
        (= (% capacity gen-seg-size) 0)
        ;; Growable maps start lazy (0) or power-of-two up to `capacity`.
        (<= source-map-len capacity)
        (or
          (= source-map-len 0)
          (= (bit-and source-map-len (- source-map-len 1)) 0))
        (<= gen-map-len capacity)
        (or (= gen-map-len 0) (= (bit-and gen-map-len (- gen-map-len 1)) 0))
        ;; A renderable id is a pool id and nothing else.
        (ci.intern-renderable-id? (- capacity 1))
        (not (ci.intern-renderable-id? capacity))
        ;; Both lanes address the one pool: source ids grow up from zero and
        ;; generated ids grow down from capacity-1, so the capacity is the sum
        ;; the two lanes must fit in, and they meet only when it is exhausted.
        (= (ci.intern-pool-len) 0)
        (= (ci.intern-generated-count) 0)
        (= (ci.intern "id-space-lane-probe") 0)
        (= (ci.intern-syntax-source-name-id-or 0 -1) 0)
        (ci.intern-private-string-eq
          (ci.intern-syntax-name-text-or capacity "missing")
          "missing")
        (= (ci.intern-generated-name "id-space-lane-probe") (- capacity 1))
        (= (ci.intern-generated-id-at-allocation-index 0) (- capacity 1))
        (= (ci.intern-pool-len) 1)
        (= (ci.intern-generated-count) 1))]
    (ci.intern-reset!)
    ok))

(define (intern-generated-name-tests-ok?) : bool
  (ci.intern-reset!)
  (let
    [source-id : i64 (ci.intern "generated-source-anchor")]
    [module-id : i64 (ci.intern "generated-module")]
    [base-id : i64 (ci.intern "generated-base")]
    [dotted-prefix-id : i64 (ci.intern "generated-base.Variant")]
    [dotted-tail-id : i64 (ci.intern "Variant.Item")]
    [source-len : i64 (ci.intern-pool-len)]
    [opaque-id : i64
      (with-scratch
        (let
          [temporary : String (ci.intern-substring "xxhygiene/localyy" 2 13)]
          (unsafe
            ;; unsafe: interned names live in the persistent intern arena, not this one
            (ci.intern-generated-name (& temporary)))))]
    [opaque-again-id : i64 (ci.intern-generated-name "hygiene/local")]
    [duplicate-display-id : i64
      (ci.intern-generated-name
        (& (ci.intern-substring "xxgenerated-source-anchorzz" 2 23)))]
    [qualified-id : i64
      (ci.intern-generated-qualified-name
        "generated-module/generated-base"
        module-id
        base-id)]
    [dotted-id : i64
      (ci.intern-generated-dotted-name
        "generated-base.Variant.Item"
        base-id
        dotted-prefix-id
        dotted-tail-id)]
    [ok : bool true]
    (set!
      ok
      (and
        ok
        (= (ci.intern-pool-len) source-len)
        (= opaque-id (- (ci.intern-capacity) 1))
        (= opaque-again-id (- (ci.intern-capacity) 2))
        (= duplicate-display-id (- (ci.intern-capacity) 3))
        (= qualified-id (- (ci.intern-capacity) 4))
        (= dotted-id (- (ci.intern-capacity) 5))
        (= (ci.intern-generated-count) 5)
        (= (ci.intern-generated-id-at-allocation-index 0) opaque-id)
        (= (ci.intern-generated-id-at-allocation-index 4) dotted-id)
        (= (ci.intern-generated-id-at-allocation-index -1) -1)
        (= (ci.intern-generated-id-at-allocation-index 5) -1)
        (not (= opaque-id opaque-again-id))
        (ci.intern-private-string-eq (ci.intern-str opaque-id) "hygiene/local")
        (intern-qualified-metadata-case-ok?
          opaque-id
          false
          -1
          ""
          "hygiene/local")
        (intern-qualified-metadata-case-ok?
          qualified-id
          true
          16
          "generated-module"
          "generated-base")
        (= (ci.intern-first-dot dotted-id) 14)
        (= (ci.intern-leading-dot-id dotted-id) base-id)
        (= (ci.intern-dotted-prefix-id dotted-id) dotted-prefix-id)
        (= (ci.intern-dotted-tail-id dotted-id) dotted-tail-id)
        (ci.intern-dotted? dotted-id)
        (not (ci.intern-qualified? dotted-id))))
    (match (ci.intern-lookup "hygiene/local")
      [(InternLookupMissing) unit]
      [(InternLookupFound _) (set! ok false)])
    (match (ci.intern-lookup "generated-module/generated-base")
      [(InternLookupMissing) unit]
      [(InternLookupFound _) (set! ok false)])
    (unless (= (ci.intern-pool-len) source-len) (set! ok false))
    (match (ci.intern-lookup "generated-base.Variant.Item")
      [(InternLookupMissing) unit]
      [(InternLookupFound _) (set! ok false)])
    (match (ci.intern-lookup "generated-source-anchor")
      [(InternLookupFound found-id)
        (unless (= found-id source-id) (set! ok false))]
      [(InternLookupMissing) (set! ok false)])
    (let
      [canonical-id : i64 (ci.intern-generated-canonical-name "computed-name")]
      [canonical-again-id : i64
        (ci.intern-generated-canonical-name
          (ci.intern-substring "xxcomputed-nameyy" 2 13))]
      [canonical-dotted-id : i64
        (ci.intern-generated-canonical-dotted-name
          "generated-base.Variant.Item"
          base-id
          dotted-prefix-id
          dotted-tail-id)]
      [canonical-dotted-again-id : i64
        (ci.intern-generated-canonical-dotted-name
          "generated-base.Variant.Item"
          base-id
          dotted-prefix-id
          dotted-tail-id)]
      [canonical-qualified-id : i64
        (ci.intern-generated-canonical-qualified-name
          "computed-name"
          module-id
          base-id)]
      [canonical-qualified-again-id : i64
        (ci.intern-generated-canonical-qualified-name
          "computed-name"
          module-id
          base-id)]
      (set!
        ok
        (and
          ok
          (= canonical-id canonical-again-id)
          (= (ci.intern-generated-count) 8)
          (ci.intern-generated-canonical-id? canonical-id)
          (ci.intern-generated-canonical-id? canonical-dotted-id)
          (ci.intern-generated-canonical-id? canonical-qualified-id)
          (not (ci.intern-generated-canonical-id? opaque-id))
          (= canonical-dotted-id canonical-dotted-again-id)
          (= (ci.intern-leading-dot-id canonical-dotted-id) base-id)
          (= (ci.intern-dotted-prefix-id canonical-dotted-id) dotted-prefix-id)
          (= canonical-qualified-id canonical-qualified-again-id)
          (not (= canonical-qualified-id canonical-id))
          (intern-qualified-metadata-case-ok?
            canonical-qualified-id
            true
            -1
            "generated-module"
            "generated-base")))
      (match (ci.intern-generated-canonical-lookup "computed-name")
        [(InternLookupFound found-id)
          (unless (= found-id canonical-id) (set! ok false))]
        [(InternLookupMissing) (set! ok false)])
      (match (ci.intern-lookup-content "computed-name")
        [(InternLookupFound _) (set! ok false)]
        [(InternLookupMissing) unit])
      (let
        [source-observed-id : i64 (ci.intern "computed-name")]
        (set!
          ok
          (and
            ok
            (= canonical-id (- (ci.intern-capacity) 6))
            (= source-observed-id source-len)
            (not (= source-observed-id canonical-id))))
        (match (ci.intern-lookup-content "computed-name")
          [(InternLookupFound found-id)
            (unless (= found-id source-observed-id) (set! ok false))]
          [(InternLookupMissing) (set! ok false)])))
    (ci.intern-reset-to! source-len)
    (let
      [after-reset-to-id : i64 (ci.intern-generated-name "after/reset-to")]
      (set!
        ok
        (and
          ok
          (= (ci.intern-pool-len) source-len)
          (= after-reset-to-id (- (ci.intern-capacity) 1))
          (ci.intern-private-string-eq
            (ci.intern-str after-reset-to-id)
            "after/reset-to")))
      unit)
    (ci.intern-reset!)
    (let
      [after-reset-id : i64 (ci.intern-generated-name "after/reset")]
      (set!
        ok
        (and
          ok
          (= (ci.intern-pool-len) 0)
          (= after-reset-id (- (ci.intern-capacity) 1))
          (ci.intern-private-string-eq
            (ci.intern-str after-reset-id)
            "after/reset")))
      unit)
    (ci.intern-reset!)
    ok))

(define (intern-slice-tests-ok?) : bool
  (ci.intern-reset!)
  (let
    [slice-source : String "alpha beta alpha pkg/name"]
    [slice-alpha : i64 (ci.intern-slice slice-source 0 5)]
    [slice-beta : i64 (ci.intern-slice slice-source 6 4)]
    [slice-alpha-again : i64 (ci.intern-slice slice-source 11 5)]
    [slice-qualified : i64 (ci.intern-slice slice-source 17 8)]
    [long-slice-source : String "xxmultiword-hash-namezz"]
    [long-full : i64 (ci.intern "multiword-hash-name")]
    [long-slice : i64 (ci.intern-slice long-slice-source 2 19)]
    [ok : bool
      (and
        (= slice-alpha slice-alpha-again)
        (not (= slice-alpha slice-beta))
        (= long-full long-slice)
        (ci.intern-private-string-eq
          (ci.intern-str long-slice)
          "multiword-hash-name")
        (ci.intern-private-string-eq (ci.intern-str slice-alpha) "alpha")
        (intern-qualified-metadata-case-ok? slice-qualified true 3 "pkg" "name"))]
    (ci.intern-reset!)
    ok))

(define (intern-persistent-arena-tests-ok?) : bool
  (ci.intern-reset!)
  (let
    [id : i64
      (with-scratch
        (let
          [name : String (ci.intern-substring "persist/entry" 0 13)]
          (unsafe
            ;; unsafe: interned names live in the persistent intern arena, not this one
            (ci.intern name))))]
    [again : i64 (ci.intern "persist/entry")]
    [ok : bool
      (and
        (= id again)
        (ci.intern-private-string-eq (ci.intern-str id) "persist/entry")
        (intern-qualified-metadata-case-ok? id true 7 "persist" "entry"))]
    (ci.intern-reset!)
    ok))

(define (intern-state-arena-growth-source
  [chunk-size : i64]
  [max-iterations : i64]) : String
  (let
    [source-length : i64 (+ chunk-size max-iterations)]
    [buf : (__tl_dyn-array u8) (__tl_make-array u8 source-length)]
    (for [i (iterator.range 0 source-length)]
      (set! (array-ref buf i) (cast (bit-and i 255) : u8)))
    (unsafe
      (string-from-bytes
        (ptr-cast (__tl_array-data buf) : (Ptr u8))
        source-length))))

;; Record columns and the map grow into generation arenas (#8392). Growth
;; keeps identities, kinds through 255, rendered names and generated-role
;; handles; floor and full persistent resets release both generations; a
;; logical reset keeps them for reuse; two states grow and reset independently.
(define (intern-structural-generation-table
  [state : (& state ci.InternCompatState)]) : ci.InternStructuralTable
  (owned_view.compiler-owned-element-view state.structural-table-cell 0))

(define (intern-structural-generation-fill!
  [state : (&mut state ci.InternCompatState)]
  [base : i64]
  [count : i64]) : i64
  (let
    [first : i64 0]
    (for [index (iterator.range 0 count)]
      (let
        [raw : i64
          (ci.intern-structural-table-intern
            (&mut state.structural-table-cell)
            (ci.intern-structural-kind-pair)
            (+ base index)
            0
            (+ (* base 2) index))]
        (when (= index 0) (set! first raw))))
    first))

;; A reset clears the map and cache slots of the records the structural table
;; held, which must leave every slot zero as a full clear does (#8520). The
;; by-record path runs after the map grew; a table holding many records for its
;; capacity takes the full clear. A pair cached before a reset must not answer
;; after it: the record columns keep their old contents, so a surviving cache
;; slot would return the previous owner's raw.
(define (intern-structural-table-cleared?
  [table : (& ci.InternStructuralTable)]) : bool
  (let
    [clear? : bool (= table.len 0)]
    (for [index (iterator.range 0 (array-length table.map-slots))]
      (if (= (array-ref table.map-slots index) 0)
        unit
        (set! clear? false)))
    (for [index (iterator.range 0 (array-length table.structural-cache-raws))]
      (if (= (array-ref table.structural-cache-raws index) 0)
        unit
        (set! clear? false)))
    (for [index (iterator.range 0 (shr (array-length table.pair-fast-cache) 2))]
      (if (= (array-ref table.pair-fast-cache (+ (shl index 2) 2)) 0)
        unit
        (set! clear? false)))
    clear?))

;; Pairs and triples through the composite paths, which write the cache.
(define (intern-structural-reset-fill! [count : i64]) : unit
  (for [index (iterator.range 0 count)]
    (ci.intern-composite-pair-id (+ 1000000 index) (+ 2000000 index))
    unit
    (if (= (% index 3) 0)
      (begin
        (ci.intern-composite-triple-id
          (+ 3000000 index)
          index
          (+ 4000000 index))
        unit)
      unit)))

(define (intern-structural-table-by-record-reset?
  [table : (& ci.InternStructuralTable)]) : bool
  (<
    (* table.len 8)
    (+
      (array-length table.map-slots)
      (+
        (array-length table.structural-cache-raws)
        (shr (array-length table.pair-fast-cache) 2)))))

;; Colliding primary slots retain their other placement. Exercise lazy
;; small-table behavior first, then grow records past 2048 to activate the full
;; secondary cache and exercise promotion, cold-table fallback, kind separation,
;; and reset of both placements.
(define (intern-structural-secondary-cache-tests-ok?) : bool
  (ci.intern-reset!)
  (ci.intern-persistent-arena-reset!)
  (let
    [left : i64 112233]
    [right : i64 1000]
    [small-pair : i64 (ci.intern-composite-pair-id left right)]
    [lazy-ok : bool
      (and
        (=
          (__tl-project-field
            (array-ref ci.intern-active-core 0)
            active-structural-cache-raws-address)
          (cast 0 : u64))
        (!=
          (__tl-project-field
            (array-ref ci.intern-active-core 0)
            active-structural-pair-fast-cache-address)
          (cast 0 : u64))
        (= (ci.intern-composite-pair-id left right) small-pair))]
    ;; Grow records past 1024 so `kinds` grows to 2048 and lazily allocates
    ;; full `structural-cache-raws`.
    [_grow : unit (intern-structural-reset-fill! 1100)]
    [upgraded-ok : bool
      (and
        (!=
          (__tl-project-field
            (array-ref ci.intern-active-core 0)
            active-structural-cache-raws-address)
          (cast 0 : u64))
        (=
          (array-length
            (__tl-project-field
              (array-ref
                (__tl-project-field
                  (array-ref ci.intern-active-core 0)
                  structural-table-cell)
                0)
              structural-cache-raws))
          (ci.intern-structural-cache-capacity))
        (!=
          (__tl-project-field
            (array-ref ci.intern-active-core 0)
            active-structural-pair-fast-cache-address)
          (cast 0 : u64)))]
    [_reset-after-upgrade : unit (ci.intern-reset!)]
    [pair-other-right : i64
      (+ right (ci.intern-structural-pair-cache-capacity))]
    [triple-other-right : i64
      (+ right (ci.intern-structural-triple-cache-capacity))]
    [pair-slot : i64 (ci.intern-structural-pair-cache-slot left right)]
    [pair-fast-raw-slot : i64
      (+ (ci.intern-structural-pair-fast-cache-base left right) 2)]
    [pair-secondary : i64
      (ci.intern-structural-pair-cache-secondary-slot left right)]
    [triple-slot : i64 (ci.intern-structural-triple-cache-slot left 0 right)]
    [triple-secondary : i64
      (ci.intern-structural-triple-cache-secondary-slot left 0 right)]
    [pair : i64 (ci.intern-composite-pair-id left right)]
    [pair-other : i64 (ci.intern-composite-pair-id left pair-other-right)]
    [triple : i64 (ci.intern-composite-triple-id left 0 right)]
    [triple-other : i64
      (ci.intern-composite-triple-id left 0 triple-other-right)]
    [raws-addr : u64
      (__tl-project-field
        (array-ref ci.intern-active-core 0)
        active-structural-cache-raws-address)]
    [fast-addr : u64
      (__tl-project-field
        (array-ref ci.intern-active-core 0)
        active-structural-pair-fast-cache-address)]
    [ok : bool
      (and
        lazy-ok
        upgraded-ok
        (!= pair pair-other)
        (!= triple triple-other)
        (!= pair triple)
        (=
          pair-slot
          (ci.intern-structural-pair-cache-slot left pair-other-right))
        (=
          triple-slot
          (ci.intern-structural-triple-cache-slot left 0 triple-other-right))
        (!=
          pair-secondary
          (ci.intern-structural-pair-cache-secondary-slot left pair-other-right))
        (!=
          triple-secondary
          (ci.intern-structural-triple-cache-secondary-slot
            left
            0
            triple-other-right))
        (= (ci.intern-active-i64-ref raws-addr pair-slot) pair-other)
        (= (ci.intern-active-i64-ref fast-addr pair-fast-raw-slot) pair-other)
        (= (ci.intern-active-i64-ref raws-addr pair-secondary) pair)
        (= (ci.intern-active-i64-ref raws-addr triple-slot) triple-other)
        (= (ci.intern-active-i64-ref raws-addr triple-secondary) triple)
        (=
          (__tl-project-field
            (array-ref ci.intern-active-core 0)
            active-structural-len)
          4))]
    (set!
      ok
      (and
        ok
        (= (ci.intern-composite-pair-id left right) pair)
        (= (ci.intern-composite-triple-id left 0 right) triple)
        (= (ci.intern-active-i64-ref raws-addr pair-slot) pair)
        (= (ci.intern-active-i64-ref fast-addr pair-fast-raw-slot) pair)
        (= (ci.intern-active-i64-ref raws-addr triple-slot) triple)
        (=
          (__tl-project-field
            (array-ref ci.intern-active-core 0)
            active-structural-len)
          4)))
    ;; Clear all cache placements without removing records to require canonical
    ;; table lookup, then require publication to every placement again.
    (ci.intern-active-i64-set! fast-addr pair-fast-raw-slot 0)
    (ci.intern-active-i64-set! raws-addr pair-slot 0)
    (ci.intern-active-i64-set! raws-addr pair-secondary 0)
    (ci.intern-active-i64-set! raws-addr triple-slot 0)
    (ci.intern-active-i64-set! raws-addr triple-secondary 0)
    (set!
      ok
      (and
        ok
        (= (ci.intern-composite-pair-id left right) pair)
        (= (ci.intern-composite-triple-id left 0 right) triple)
        (= (ci.intern-active-i64-ref fast-addr pair-fast-raw-slot) pair)
        (= (ci.intern-active-i64-ref raws-addr pair-slot) pair)
        (= (ci.intern-active-i64-ref raws-addr pair-secondary) pair)
        (= (ci.intern-active-i64-ref raws-addr triple-slot) triple)
        (= (ci.intern-active-i64-ref raws-addr triple-secondary) triple)
        (=
          (__tl-project-field
            (array-ref ci.intern-active-core 0)
            active-structural-len)
          4)))
    (ci.intern-reset!)
    (and
      ok
      (intern-structural-table-cleared?
        (&
          (array-ref
            (__tl-project-field
              (array-ref ci.intern-active-core 0)
              structural-table-cell)
            0)))
      (!= (ci.intern-composite-pair-id left right) pair)
      (!= (ci.intern-composite-triple-id left 0 right) triple))))

(define (intern-structural-reset-tests-ok?) : bool
  (ci.intern-reset!)
  (intern-structural-reset-fill! 300)
  (let
    [pair : i64 (ci.intern-composite-pair-id 1000005 2000005)]
    [triple : i64 (ci.intern-composite-triple-id 3000006 6 4000006)]
    [grown? : bool
      (>=
        (array-length
          (__tl-project-field
            (array-ref
              (__tl-project-field
                (array-ref ci.intern-active-core 0)
                structural-table-cell)
              0)
            map-slots))
        1024)]
    [by-record? : bool
      (intern-structural-table-by-record-reset?
        (&
          (array-ref
            (__tl-project-field
              (array-ref ci.intern-active-core 0)
              structural-table-cell)
            0)))]
    [used? : bool
      (not
        (intern-structural-table-cleared?
          (&
            (array-ref
              (__tl-project-field
                (array-ref ci.intern-active-core 0)
                structural-table-cell)
              0))))]
    (ci.intern-reset!)
    (let
      [small-clear? : bool
        (intern-structural-table-cleared?
          (&
            (array-ref
              (__tl-project-field
                (array-ref ci.intern-active-core 0)
                structural-table-cell)
              0)))]
      [pair-again : i64 (ci.intern-composite-pair-id 1000005 2000005)]
      [triple-again : i64 (ci.intern-composite-triple-id 3000006 6 4000006)]
      (ci.intern-reset!)
      ;; Enough records that eight bytes each outweigh the map (at most 8/3
      ;; slots per record after growth) plus the whole cache.
      (intern-structural-reset-fill!
        (+ (/ (* (ci.intern-structural-cache-capacity) 3) 16) 40000))
      (let
        [full? : bool
          (not
            (intern-structural-table-by-record-reset?
              (&
                (array-ref
                  (__tl-project-field
                    (array-ref ci.intern-active-core 0)
                    structural-table-cell)
                  0))))]
        (ci.intern-reset!)
        (and
          grown?
          by-record?
          used?
          small-clear?
          (not (= pair-again pair))
          (not (= triple-again triple))
          full?
          (intern-structural-table-cleared?
            (&
              (array-ref
                (__tl-project-field
                  (array-ref ci.intern-active-core 0)
                  structural-table-cell)
                0))))))))

(define (intern-structural-generation-tests-ok?) : bool
  (let
    [live : i64 (ci.intern-structural-generations-live)]
    [state : ci.InternCompatState (ci.intern-compat-state-new)]
    [other : ci.InternCompatState (ci.intern-compat-state-new)]
    [left : i64 (ci.intern-compat-state-intern (&mut state) "generation/left")]
    [right : i64
      (ci.intern-compat-state-intern (&mut state) "generation/right")]
    [pair : i64
      (ci.intern-compat-state-composite-pair-id (&mut state) left right)]
    [_name : String
      (ci.intern-compat-state-composite-rendered-name-record!
        (&mut state)
        pair
        "generation/left+right")]
    [wide : i64
      (ci.intern-structural-table-intern
        (&mut state.structural-table-cell)
        255
        left
        7
        right)]
    [component : i64
      (ci.intern-compat-state-intern (&mut state) "generation/component")]
    [role : i64
      (ci.intern-compat-state-generated-role-symbol-id
        (&mut state)
        (ci.intern-generated-symbol-role-lambda)
        component)]
    [other-pair : i64
      (ci.intern-compat-state-composite-pair-id (&mut other) 3 4)]
    [initial : ci.InternStructuralTable
      (intern-structural-generation-table (& state))]
    [initial-records : i64 initial.records-arena]
    [initial-map : i64 initial.map-arena]
    [first-raw : i64
      (intern-structural-generation-fill! (&mut state) 1000000 3000)]
    [first : ci.InternStructuralTable
      (intern-structural-generation-table (& state))]
    [first-records : i64 first.records-arena]
    [first-map : i64 first.map-arena]
    [first-capacity : i64 (array-length first.kinds)]
    [first-live : i64 (ci.intern-structural-generations-live)]
    [_more : i64 (intern-structural-generation-fill! (&mut state) 5000000 6000)]
    ;; The other state grows over the same record indices in between.
    [_other : i64
      (intern-structural-generation-fill! (&mut other) 1000000 3000)]
    [second : ci.InternStructuralTable
      (intern-structural-generation-table (& state))]
    [wide-index : i64
      (- (bit-and wide (ci.intern-structural-key-index-mask)) 1)]
    [grown-ok? : bool
      (and
        (= initial-records 0)
        (= initial-map 0)
        ;; Each grown table keeps exactly its current two generations.
        (= first-live (+ live 2))
        (= (ci.intern-structural-generations-live) (+ live 4))
        (not (= first-records 0))
        (not (= first-map 0))
        ;; A released generation's address can be reused by a later one, so
        ;; growth shows in the capacity, not in the handle.
        (> (array-length second.kinds) first-capacity)
        (>= (array-length second.kinds) 8192)
        (=
          (ci.intern-compat-state-composite-pair-id (&mut state) left right)
          pair)
        (ci.intern-private-string-eq
          (ci.intern-compat-state-composite-rendered-name state pair)
          "generation/left+right")
        (=
          (ci.intern-structural-table-intern
            (&mut state.structural-table-cell)
            255
            left
            7
            right)
          wide)
        (= (cast (array-ref second.kinds wide-index) : i64) 255)
        (=
          (ci.intern-compat-state-generated-role-symbol-id
            (&mut state)
            (ci.intern-generated-symbol-role-lambda)
            component)
          role)
        (=
          (intern-structural-generation-fill! (&mut state) 1000000 1)
          first-raw)
        (=
          (ci.intern-compat-state-composite-pair-id (&mut other) 3 4)
          other-pair)
        (not (= other-pair pair)))]
    ;; A logical reset reuses the current generation.
    [_logical : unit (ci.intern-compat-state-reset! (&mut state))]
    [logical : ci.InternStructuralTable
      (intern-structural-generation-table (& state))]
    [logical-ok? : bool
      (and
        (= logical.len 0)
        (= logical.records-arena second.records-arena)
        (= logical.map-arena second.map-arena)
        (= (ci.intern-structural-generations-live) (+ live 4)))]
    ;; Floor and full persistent resets release both generations first. The
    ;; floor is marked while the state's persistent arena is current, as the
    ;; loader does.
    [home : i64 (ci.tl_arena_current)]
    [_mark : unit
      (begin
        (unsafe
          (ci.tl_arena_set (ci.intern-compat-state-persistent-arena state)))
        (ci.intern-compat-state-persistent-arena-floor-refresh! (&mut state))
        (unsafe
          (ci.tl_arena_set home)))]
    [_regrow : i64
      (intern-structural-generation-fill! (&mut state) 7000000 600)]
    [_floor : unit
      (ci.intern-compat-state-persistent-arena-reset-to-floor! (&mut state))]
    [floor : ci.InternStructuralTable
      (intern-structural-generation-table (& state))]
    [floor-ok? : bool
      (and
        (= floor.len 0)
        (= floor.records-arena 0)
        (= floor.map-arena 0)
        (= (ci.intern-structural-generations-live) (+ live 2))
        (let
          [first-after-reset : i64
            (intern-structural-generation-fill! (&mut state) 8000000 600)]
          (and
            (>= first-after-reset 0)
            (=
              first-after-reset
              (intern-structural-generation-fill! (&mut state) 8000000 1))))
        (= (ci.intern-structural-generations-live) (+ live 4)))]
    [_full : unit (ci.intern-compat-state-persistent-arena-reset! (&mut state))]
    [full : ci.InternStructuralTable
      (intern-structural-generation-table (& state))]
    [after-other : ci.InternStructuralTable
      (intern-structural-generation-table (& other))]
    (and
      grown-ok?
      logical-ok?
      floor-ok?
      (= full.len 0)
      (= full.records-arena 0)
      (= full.map-arena 0)
      (= (ci.intern-structural-generations-live) (+ live 2))
      (not (= after-other.records-arena 0))
      (= (ci.intern-compat-state-composite-pair-id (&mut other) 3 4) other-pair))))

(define (intern-compat-state-persistent-arena-growth-tests-ok?) : bool
  (let
    [home : i64 (ci.tl_arena_current)]
    ;; Keep this raw extent: `state` and `source` deliberately stay live across
    ;; many helper calls, and their APIs cannot express that the independent
    ;; persistent arena inside `state` outlives this scratch owner. The safe
    ;; checker therefore rejects the test's intentional ownership proof.
    [scratch : i64 (ci.tl_arena_make)]
    [state : ci.InternCompatState
      (begin
        (unsafe
          (ci.tl_arena_set scratch))
        (let
          [created : ci.InternCompatState (ci.intern-compat-state-new)]
          (unsafe
            (ci.tl_arena_set home))
          created))]
    [initial-arena : i64 (ci.intern-compat-state-persistent-arena state)]
    [initial-head : i64
      (ci.intern-compat-state-persistent-arena-current-head state)]
    [chunk-size : i64 4194304]
    [max-iterations : i64 24]
    [source : String
      (begin
        (unsafe
          (ci.tl_arena_set scratch))
        (let
          [built : String
            (intern-state-arena-growth-source chunk-size max-iterations)]
          (unsafe
            (ci.tl_arena_set home))
          built))]
    [before-id : i64
      (ci.intern-compat-state-intern (&mut state) "state/pre-growth")]
    [before-text : String (ci.intern-compat-state-str state before-id)]
    [iterations : i64 0]
    [grew? : bool false]
    (while (and (not grew?) (< iterations max-iterations))
      (let
        [_copied : String
          (ci.intern-compat-state-persistent-substring
            (&mut state)
            source
            iterations
            chunk-size)]
        (set!
          grew?
          (not
            (=
              (ci.intern-compat-state-persistent-arena-current-head state)
              initial-head)))
        (+= iterations 1)))
    (let
      [grown-arena : i64 (ci.intern-compat-state-persistent-arena state)]
      [grown-head : i64
        (ci.intern-compat-state-persistent-arena-current-head state)]
      [post-copy : String
        (ci.intern-compat-state-persistent-substring (&mut state) source 0 64)]
      [post-copy-restored? : bool (= (ci.tl_arena_current) home)]
      [post-id : i64
        (ci.intern-compat-state-intern (&mut state) "state/post-growth")]
      [generated-id : i64
        (ci.intern-compat-state-generated-name
          (&mut state)
          "state/generated-after-growth")]
      [structural-id : i64
        (ci.intern-compat-state-composite-pair-id
          (&mut state)
          before-id
          post-id)]
      [rendered-name : String
        (ci.intern-compat-state-composite-rendered-name-record!
          (&mut state)
          structural-id
          "state/pre-growth+state/post-growth")]
      [equal-branch-head : i64 -1]
      [equal-copy : String
        (begin
          (unsafe
            (ci.tl_arena_set (ci.intern-compat-state-persistent-arena state)))
          (let
            [copied : String
              (ci.intern-compat-state-persistent-substring
                (&mut state)
                source
                1
                64)]
            (set!
              equal-branch-head
              (ci.intern-compat-state-persistent-arena-current-head state))
            (unsafe
              (ci.tl_arena_set home))
            copied))]
      [ok : bool true]
      ;; Force both retained structural arrays and the open-addressing map
      ;; through their checker-visible target-arena growth extents.
      (for [structural-grow-index (iterator.range 0 600)]
        (ci.intern-structural-table-intern
          (&mut state.structural-table-cell)
          (ci.intern-structural-kind-pair)
          (+ 1000000 structural-grow-index)
          0
          (+ 2000000 structural-grow-index))
        unit)
      (set!
        ok
        (and
          ok
          grew?
          (= grown-arena initial-arena)
          (not (= grown-head initial-head))
          (ci.intern-private-string-eq before-text "state/pre-growth")
          (ci.intern-private-string-eq
            (ci.intern-compat-state-str state before-id)
            "state/pre-growth")
          (ci.intern-private-string-eq
            (ci.intern-compat-state-str state post-id)
            "state/post-growth")
          (ci.intern-private-string-eq
            (ci.intern-compat-state-str state generated-id)
            "state/generated-after-growth")
          (ci.intern-private-string-eq
            rendered-name
            "state/pre-growth+state/post-growth")
          (= (ci.intern-private-string-length post-copy) 64)
          (=
            (ci.intern-private-string-ref post-copy 0)
            (ci.intern-private-string-ref source 0))
          post-copy-restored?
          (= (ci.tl_arena_current) home)))
      (let
        [grown-structural-table (& (array-ref state.structural-table-cell 0))]
        (set!
          ok
          (and
            ok
            (>= (array-length grown-structural-table.kinds) 512)
            (>= (array-length grown-structural-table.map-slots) 1024))))
      (set!
        ok
        (and
          ok
          (=
            equal-branch-head
            (ci.intern-compat-state-persistent-arena-current-head state))
          (= (ci.intern-private-string-length equal-copy) 64)
          (=
            (ci.intern-private-string-ref equal-copy 0)
            (ci.intern-private-string-ref source 1))
          (= (ci.tl_arena_current) home)))
      (ci.intern-compat-state-reset! (&mut state))
      (let
        [state-arena : i64 (ci.intern-compat-state-persistent-arena state)]
        (unsafe
          (ci.tl_arena_set home)
          (ci.tl_arena_destroy state-arena)
          (ci.tl_arena_destroy scratch))
        ok))))

(define (intern-reset-to-tests-ok?) : bool
  (ci.intern-reset!)
  (let
    [kept : i64 (ci.intern "keep/name")]
    [plain : i64 (ci.intern "plain")]
    [mark : i64 (ci.intern-pool-len)]
    [_drop : i64 (ci.intern "drop/name")]
    [ok : bool true]
    (ci.intern-reset-to! mark)
    (set!
      ok
      (and
        ok
        (= (ci.intern-pool-len) mark)
        (= (ci.intern "keep/name") kept)
        (= (ci.intern "plain") plain)
        (intern-qualified-metadata-case-ok? kept true 4 "keep" "name")))
    (match (ci.intern-lookup "drop/name")
      [(InternLookupMissing) unit]
      [(InternLookupFound _) (set! ok false)])
    (unless (= (ci.intern "drop/name") mark) (set! ok false))
    (ci.intern-reset!)
    ok))

;; Resets empty the intern maps by their dirty logs rather than at full
;; capacity (#8520). After every reset the maps must match what a full clear
;; followed by a rebuild of the kept ids produced: the source map below,
;; slot by slot, and an empty generated map.
;;
;; The source map a full clear and rebuild of ids [0, mark) leaves: each id, in
;; id order, at the first empty slot probing from its spelling's bucket, stored
;; as id + 1.
(define (intern-map-rebuilt-model
  [state : (& state ci.InternCompatState)]
  [mark : i64]) : (__tl_dyn-array i64)
  (let
    [core : (& state ci.CompilerInternCore) (& (array-ref state.core 0))]
    [capacity : i64 (array-length core.map-id-slots)]
    [model : (__tl_dyn-array i64) (__tl_make-array i64 capacity)]
    (when
      (> capacity 0)
      (for [id (iterator.range 0 mark)]
        (let
          [name : String (ci.intern-compat-state-str state id)]
          [slot : i64 (ci.intern-bucket (ci.intern-hash (& name)) capacity)]
          (while (!= (array-ref model slot) 0)
            (set! slot (ci.intern-bucket (+ slot 1) capacity)))
          (set! (array-ref model slot) (+ id 1)))))
    model))

(define (intern-maps-match-rebuild?
  [state : (& state ci.InternCompatState)]
  [mark : i64]) : bool
  (let
    [core : (& state ci.CompilerInternCore) (& (array-ref state.core 0))]
    [model : (__tl_dyn-array i64) (intern-map-rebuilt-model state mark)]
    [ok : bool true]
    (for [index (iterator.range 0 (array-length core.map-id-slots))]
      (unless
        (=
          (ci.intern-slot-id-value (array-ref core.map-id-slots index))
          (array-ref model index))
        (set! ok false)))
    (for [index (iterator.range 0 (array-length core.gen-map-id-slots))]
      (unless
        (= (ci.intern-slot-id-value (array-ref core.gen-map-id-slots index)) 0)
        (set! ok false)))
    (for [seg-idx (iterator.range 0 core.generated-seg-count)]
      (let
        [seg : (& state ci.InternGeneratedSegment)
          (& (array-ref core.generated-segments seg-idx))]
        (for [index (iterator.range 0 (array-length seg.canonical-words))]
          (unless (= (array-ref seg.canonical-words index) 0) (set! ok false)))))
    ok))

;; Every seventh spelling is module-qualified and every fifth dotted, so
;; metadata interning puts module, base and prefix ids in between.
(define (intern-maps-fill-name [prefix : (& prefix str)] [index : i64]) : String
  (let
    [stem : String (str_cat.str-cat prefix (string.int->string index))]
    (if (= (% index 7) 0)
      (str_cat.str-cat "mod/" stem)
      (if (= (% index 5) 0)
        (str_cat.str-cat stem ".tail")
        stem))))

;; `count` source spellings, the first `generated` of them also as canonical
;; generated names, through the state path.
(define (intern-maps-fill!
  [state : (&mut state ci.InternCompatState)]
  [prefix : (& prefix str)]
  [count : i64]
  [generated : i64]) : unit
  (for [index (iterator.range 0 count)]
    (ci.intern-compat-state-intern
      state
      (& (intern-maps-fill-name prefix index)))
    unit
    (when
      (< index generated)
      (begin
        (ci.intern-compat-state-generated-canonical-name
          state
          (str_cat.str-cat "gen-" (intern-maps-fill-name prefix index)))
        unit))))

;; The same through the installed globals.
(define (intern-maps-fill-installed!
  [prefix : (& prefix str)]
  [count : i64]
  [generated : i64]) : unit
  (for [index (iterator.range 0 count)]
    (ci.intern (intern-maps-fill-name prefix index))
    unit
    (when
      (< index generated)
      (begin
        (ci.intern-generated-canonical-name
          (str_cat.str-cat "gen-" (intern-maps-fill-name prefix index)))
        unit))))

(define (intern-map-dirty-reset-tests-ok?) : bool
  (let
    [installed : ci.InternCompatState (ci.intern-compat-state-capture-active)]
    [state : ci.InternCompatState (ci.intern-compat-state-new)]
    ;; A mark equal to the count keeps every slot where it was.
    [_same : unit (intern-maps-fill! (&mut state) "dirty-a" 300 40)]
    [count : i64 (ci.intern-compat-state-pool-len (& state))]
    [_same-reset : unit (ci.intern-compat-state-reset-to! (&mut state) count)]
    [same-ok? : bool (intern-maps-match-rebuild? (& state) count)]
    ;; A mark inside the source ids drops the later ones.
    [_mid : unit (intern-maps-fill! (&mut state) "dirty-b" 200 40)]
    [_mid-reset : unit (ci.intern-compat-state-reset-to! (&mut state) 137)]
    [mid-ok? : bool (intern-maps-match-rebuild? (& state) 137)]
    ;; Mark 0 and a full reset leave both maps empty.
    [_zero : unit (intern-maps-fill! (&mut state) "dirty-c" 200 40)]
    [_zero-reset : unit (ci.intern-compat-state-reset-to! (&mut state) 0)]
    [zero-ok? : bool (intern-maps-match-rebuild? (& state) 0)]
    [_full : unit (intern-maps-fill! (&mut state) "dirty-d" 200 40)]
    [_full-reset : unit (ci.intern-compat-state-reset! (&mut state))]
    [full-ok? : bool (intern-maps-match-rebuild? (& state) 0)]
    ;; More inserts into each map than its log segment holds: that reset
    ;; clears both maps in full, and the next one follows the logs again.
    [_saturate : unit (intern-maps-fill! (&mut state) "dirty-e" 33000 33000)]
    [saturated? : bool
      (>
        (ci.intern-compat-state-pool-len (& state))
        (ci.intern-map-dirty-limit))]
    [_saturated-reset : unit
      (ci.intern-compat-state-reset-to! (&mut state) 5000)]
    [saturated-ok? : bool (intern-maps-match-rebuild? (& state) 5000)]
    [_after : unit (intern-maps-fill! (&mut state) "dirty-f" 200 40)]
    [_after-reset : unit (ci.intern-compat-state-reset-to! (&mut state) 2500)]
    [after-ok? : bool (intern-maps-match-rebuild? (& state) 2500)]
    ;; Inserts through the installed globals advance the global cursor, not the
    ;; state's own count cell, and the state's reset still empties their slots.
    [_install : unit (ci.intern-compat-state-install! state)]
    [stale : i64 (ci.intern-compat-state-pool-len (& state))]
    [_installed : unit (intern-maps-fill-installed! "dirty-g" 300 40)]
    [advanced? : bool (> (ci.intern-pool-len) stale)]
    [_stale-reset : unit (ci.intern-compat-state-reset-to! (&mut state) 1200)]
    [stale-ok? : bool (intern-maps-match-rebuild? (& state) 1200)]
    ;; The installed-global resets read the same logs.
    [_reinstall : unit (ci.intern-compat-state-install! state)]
    [_global : unit (intern-maps-fill-installed! "dirty-h" 300 40)]
    [_global-reset : unit (ci.intern-reset-to! 600)]
    [global-ok? : bool (intern-maps-match-rebuild? (& state) 600)]
    [_restore : unit (ci.intern-compat-state-install! installed)]
    (and
      same-ok?
      mid-ok?
      zero-ok?
      full-ok?
      saturated?
      saturated-ok?
      after-ok?
      (= stale 2500)
      advanced?
      stale-ok?
      global-ok?)))

(define (intern-generated-canonical-membership-tests-ok?) : bool
  (let
    [installed : ci.InternCompatState (ci.intern-compat-state-capture-active)]
    [state-a : ci.InternCompatState (ci.intern-compat-state-new)]
    [state-b : ci.InternCompatState (ci.intern-compat-state-new)]
    [canonical-id : i64
      (ci.intern-compat-state-generated-canonical-name
        (&mut state-a)
        "canonical-membership")]
    [opaque-id : i64
      (ci.intern-compat-state-generated-name (&mut state-b) "opaque-membership")]
    [ok : bool (= canonical-id opaque-id)]
    ;; Equal raw ids in different maps must not share canonical membership.
    (ci.intern-compat-state-install! state-b)
    (when (ci.intern-generated-canonical-id? opaque-id) (set! ok false))
    (ci.intern-compat-state-install! state-a)
    (unless (ci.intern-generated-canonical-id? canonical-id) (set! ok false))
    (when
      (or
        (ci.intern-generated-canonical-id? (ci.intern "ordinary-source"))
        (ci.intern-generated-canonical-id-at? -1)
        (ci.intern-generated-canonical-id-at? (ci.intern-capacity))
        (ci.intern-generated-canonical-id-at? 9223372036854775807))
      (set! ok false))
    ;; Descending ids exercise bit 63 and both sides of two word boundaries.
    (for [index (iterator.range 0 130)]
      (let
        [name : String
          (str_cat.str-cat "membership-" (string.int->string index))]
        [canonical? : bool (= (% index 3) 0)]
        [id : i64
          (if canonical?
            (ci.intern-generated-canonical-name name)
            (ci.intern-generated-name (& name)))]
        (unless
          (= (ci.intern-generated-canonical-id? id) canonical?)
          (set! ok false))))
    (let
      [captured : ci.InternCompatState (ci.intern-compat-state-capture-active)]
      [late-id : i64 (ci.intern-generated-canonical-name "after-capture")]
      ;; The captured cursor predates late-id, but its shared map log includes
      ;; that insert. Reset through the alias must clear every membership bit.
      (ci.intern-compat-state-reset-to! (&mut captured) 0)
      (when (ci.intern-generated-canonical-id? late-id) (set! ok false))
      (for [offset (iterator.range 0 132)]
        (when
          (ci.intern-generated-canonical-id-at?
            (- (- (ci.intern-capacity) 1) offset))
          (set! ok false)))
      (ci.intern-compat-state-install! captured)
      (let
        [reused-opaque : i64 (ci.intern-generated-name "reused-opaque")]
        [reused-canonical : i64
          (ci.intern-generated-canonical-name "reused-canonical")]
        (unless
          (and
            (= reused-opaque canonical-id)
            (not (ci.intern-generated-canonical-id? reused-opaque))
            (ci.intern-generated-canonical-id? reused-canonical))
          (set! ok false))
        (ci.intern-reset!)
        (when
          (ci.intern-generated-canonical-id-at? reused-canonical)
          (set! ok false))))
    (ci.intern-compat-state-install! installed)
    ok))

(define (intern-persistent-floor-reset-tests-ok?) : bool
  (ci.intern-reset!)
  (ci.intern-persistent-arena-reset!)
  (let
    [kept : i64 (ci.intern "floor_keep")]
    [owner : i64 (ci.intern-persistent-arena-handle)]
    [floor : i64
      (allocation_profile.compiler-allocation-profile-arena-bump-bytes owner)]
    (ci.intern-persistent-arena-floor-refresh!)
    (let
      [drop-id : i64 (ci.intern "floor_drop")]
      [ok : bool true]
      (ci.intern-reset-to! (+ kept 1))
      (ci.intern-persistent-arena-reset-to-floor!)
      (unless
        (and
          (=
            floor
            (allocation_profile.compiler-allocation-profile-arena-bump-bytes
              owner))
          (string.eq (ci.intern-str kept) "floor_keep")
          (= (ci.intern "floor_keep") kept))
        (set! ok false))
      (match (ci.intern-lookup "floor_drop")
        [(InternLookupMissing) unit]
        [(InternLookupFound _) (set! ok false)])
      (unless (= (ci.intern "floor_drop") drop-id) (set! ok false))
      (ci.intern-reset!)
      (ci.intern-persistent-arena-reset!)
      ok)))

(define (intern-source-name-session-tests-ok?) : bool
  (let
    [home : i64 (ci.tl_arena_current)]
    [state-a : ci.InternCompatState (ci.intern-compat-state-new)]
    [state-b : ci.InternCompatState (ci.intern-compat-state-new)]
    [equal-id : i64 (ci.intern-compat-state-intern (&mut state-a) "equal")]
    [empty-id : i64 (ci.intern-compat-state-intern (&mut state-a) "")]
    [qualified-id : i64
      (ci.intern-compat-state-intern (&mut state-a) "pkg/module.name")]
    [slice-mark : i64 (ci.intern-compat-state-pool-len state-a)]
    [qualified-slice-id : ci.InternId
      (ci.intern-compat-state-source-slice-id
        (&mut state-a)
        "xxpkg/module.nameyy"
        2
        15)]
    [slice-mark-after : i64 (ci.intern-compat-state-pool-len state-a)]
    [hygiene-id : i64
      (ci.intern-compat-state-intern (&mut state-a) "local#hygiene")]
    [source-mark : i64 (ci.intern-compat-state-pool-len state-a)]
    [session-a : ci.InternSourceNameSession
      (ci.intern-source-name-session-from-state state-a)]
    [session-b : ci.InternSourceNameSession
      (begin
        (ci.intern-compat-state-intern (&mut state-b) "equal")
        (ci.intern-source-name-session-from-state state-b))]
    [persistent-handle : ci.InternSourceNameSessionHandle
      (ci.intern-source-name-session-handle
        (ci.intern-global-shared-view session-a))]
    [persistent-handle-session : ci.InternSourceNameSession
      (ci.intern-source-name-session-handle-session persistent-handle)]
    [persistent-handle-restored? : bool (= (ci.tl_arena_current) home)]
    [generated-id : i64 (- (ci.intern-capacity) 1)]
    [generated-a : ci.InternSyntaxTextIdentity
      (ci.intern-source-name-session-identity session-a generated-id)]
    [parsed-a : ci.InternSyntaxTextIdentity
      (ci.intern-source-name-session-identity session-a equal-id)]
    [_late-source-id : i64
      (ci.intern-compat-state-intern (&mut state-a) "after-boundary")]
    [ok : bool true]
    (set!
      ok
      (and
        ok
        persistent-handle-restored?
        (= persistent-handle-session.table-id session-a.table-id)
        (=
          persistent-handle-session.reset-generation
          session-a.reset-generation)))
    (match (ci.intern-compat-state-lookup state-a "equal")
      [(InternLookupFound id) (unless (= id equal-id) (set! ok false))]
      [(InternLookupMissing) (set! ok false)])
    (set!
      ok
      (and
        ok
        (ci.intern-private-string-eq
          (ci.intern-compat-state-str state-a equal-id)
          "equal")
        (ci.intern-compat-state-qualified? state-a qualified-id)
        (= (ci.intern-id-value qualified-slice-id) qualified-id)
        (= slice-mark-after slice-mark)
        (= (intern-compat-state-qualified-last-slash state-a qualified-id) 3)
        (= (ci.intern-compat-state-first-dot state-a qualified-id) 10)
        (ci.intern-compat-state-dotted? state-a qualified-id)
        (ci.intern-private-string-eq
          (ci.intern-compat-state-str
            state-a
            (ci.intern-compat-state-qualified-module-id state-a qualified-id))
          "pkg")
        (ci.intern-private-string-eq
          (ci.intern-compat-state-str
            state-a
            (ci.intern-compat-state-qualified-base-id state-a qualified-id))
          "module.name")
        ;; The captured owner is not the installed compatibility pool. Dotted
        ;; root projections must read that owner, just like final-leaf queries.
        (ci.intern-private-string-eq
          (ci.intern-compat-state-str
            state-a
            (ci.intern-source-name-session-handle-leading-dot-id
              persistent-handle
              (ci.intern-source-name-session-handle-qualified-base-id
                persistent-handle
                qualified-id)))
          "module")
        (ci.intern-private-string-eq
          (ci.intern-compat-state-str
            state-a
            (ci.intern-compat-state-dotted-prefix-id state-a qualified-id))
          "pkg/module")
        (ci.intern-private-string-eq
          (ci.intern-compat-state-str
            state-a
            (ci.intern-compat-state-dotted-tail-id state-a qualified-id))
          "name")
        (ci.intern-private-string-eq
          (ci.intern-compat-state-str
            state-a
            (ci.intern-compat-state-dotted-final-id state-a qualified-id))
          "name")))
    (match (ci.intern-source-name-session-resolve
      session-a
      parsed-a
      "different")
      [(ParsedIdentity id) (unless (= id equal-id) (set! ok false))]
      [_ (set! ok false)])
    (match (ci.intern-source-name-session-resolve session-a generated-a "equal")
      [(GeneratedIdentity id lookup)
        (unless (= id generated-id) (set! ok false))
        (match lookup
          [(InternLookupFound source-id)
            (unless (= source-id equal-id) (set! ok false))]
          [(InternLookupMissing) (set! ok false)])]
      [_ (set! ok false)])
    (match (ci.intern-source-name-session-resolve
      session-a
      generated-a
      "missing")
      [(GeneratedIdentity id lookup)
        (unless (= id generated-id) (set! ok false))
        (match lookup
          [(InternLookupMissing) unit]
          [(InternLookupFound _) (set! ok false)])]
      [_ (set! ok false)])
    (match (ci.intern-source-name-session-resolve
      session-a
      generated-a
      "after-boundary")
      [(GeneratedIdentity _ lookup)
        (match lookup
          [(InternLookupMissing) unit]
          [(InternLookupFound _) (set! ok false)])]
      [_ (set! ok false)])
    (match (ci.intern-source-name-session-resolve session-a generated-a "")
      [(GeneratedIdentity _ lookup)
        (match lookup
          [(InternLookupFound id) (unless (= id empty-id) (set! ok false))]
          [(InternLookupMissing) (set! ok false)])]
      [_ (set! ok false)])
    (match (ci.intern-source-name-session-resolve
      session-a
      generated-a
      "pkg/module.name")
      [(GeneratedIdentity _ lookup)
        (match lookup
          [(InternLookupFound id) (unless (= id qualified-id) (set! ok false))]
          [(InternLookupMissing) (set! ok false)])]
      [_ (set! ok false)])
    (match (ci.intern-source-name-session-resolve
      session-a
      generated-a
      "local#hygiene")
      [(GeneratedIdentity _ lookup)
        (match lookup
          [(InternLookupFound id) (unless (= id hygiene-id) (set! ok false))]
          [(InternLookupMissing) (set! ok false)])]
      [_ (set! ok false)])
    (match (ci.intern-source-name-session-resolve session-b parsed-a "equal")
      [(WrongOwner) unit]
      [_ (set! ok false)])
    (match (ci.intern-source-name-session-resolve
      session-a
      (ci.InternSyntaxTextIdentity
        session-a.table-id
        session-a.reset-generation
        -1)
      "equal")
      [(InvalidIdentity) unit]
      [_ (set! ok false)])
    (ci.intern-compat-state-reset-to! (&mut state-a) source-mark)
    (match (ci.intern-source-name-session-resolve session-a generated-a "equal")
      [(StaleGeneration) unit]
      [_ (set! ok false)])
    (let
      [next-session : ci.InternSourceNameSession
        (ci.intern-source-name-session-from-state state-a)]
      [next-generated : ci.InternSyntaxTextIdentity
        (ci.intern-source-name-session-identity next-session generated-id)]
      (match (ci.intern-source-name-session-resolve
        next-session
        next-generated
        "equal")
        [(GeneratedIdentity _ lookup)
          (match lookup
            [(InternLookupFound id) (unless (= id equal-id) (set! ok false))]
            [(InternLookupMissing) (set! ok false)])]
        [_ (set! ok false)]))
    ok))

(define (intern-role-collision-component
  [state : (& state ci.InternCompatState)]
  [role : i64]
  [component : i64]) : i64
  (let
    [table : ci.InternStructuralTable
      (intern-structural-generation-table state)]
    [kind : i64 (ci.intern-structural-kind-triple)]
    [slot : i64
      (ci.intern-structural-table-first-slot table kind role 0 component)]
    [candidate : i64 (+ component 1)]
    (while (< candidate (+ component 65536))
      (when
        (=
          (ci.intern-structural-table-first-slot table kind role 0 candidate)
          slot)
        (return candidate))
      (+= candidate 1))
    -1))

(define (intern-generated-role-symbol-tests-ok?) : bool
  (let
    [state-a : ci.InternCompatState (ci.intern-compat-state-new)]
    [state-b : ci.InternCompatState (ci.intern-compat-state-new)]
    [component-a : i64
      (ci.intern-compat-state-intern (&mut state-a) "component")]
    [component-b : i64
      (ci.intern-compat-state-intern (&mut state-b) "component")]
    [source-collision-a : i64
      (ci.intern-compat-state-intern (&mut state-a) "__tl_lambda_component_0")]
    [lambda-a : i64
      (ci.intern-compat-state-generated-role-symbol-id
        (&mut state-a)
        (ci.intern-generated-symbol-role-lambda)
        component-a)]
    [lambda-a-again : i64
      (ci.intern-compat-state-generated-role-symbol-id
        (&mut state-a)
        (ci.intern-generated-symbol-role-lambda)
        component-a)]
    [clone-a : i64
      (ci.intern-compat-state-generated-role-symbol-id
        (&mut state-a)
        (ci.intern-generated-symbol-role-clone-helper)
        component-a)]
    [lambda-b : i64
      (ci.intern-compat-state-generated-role-symbol-id
        (&mut state-b)
        (ci.intern-generated-symbol-role-lambda)
        component-b)]
    [module-a : i64 (ci.intern-compat-state-intern (&mut state-a) "pkg")]
    [base-a : i64 (ci.intern-compat-state-intern (&mut state-a) "cleanup")]
    [qualified-a : i64
      (ci.intern-compat-state-generated-role-qualified-symbol-id
        (&mut state-a)
        (ci.intern-generated-symbol-role-cleanup-helper)
        component-a
        module-a
        base-a)]
    [enum-boundary-a-left : i64
      (ci.intern-compat-state-intern (&mut state-a) "A_B")]
    [enum-boundary-a-right : i64
      (ci.intern-compat-state-intern (&mut state-a) "C")]
    [enum-boundary-a-components : i64
      (ci.intern-compat-state-composite-pair-id
        (&mut state-a)
        enum-boundary-a-left
        enum-boundary-a-right)]
    [enum-boundary-a : i64
      (ci.intern-compat-state-generated-role-symbol-id
        (&mut state-a)
        (ci.intern-generated-symbol-role-nullary-enum-object)
        enum-boundary-a-components)]
    [enum-boundary-b-left : i64
      (ci.intern-compat-state-intern (&mut state-a) "A")]
    [enum-boundary-b-right : i64
      (ci.intern-compat-state-intern (&mut state-a) "B_C")]
    [enum-boundary-b-components : i64
      (ci.intern-compat-state-composite-pair-id
        (&mut state-a)
        enum-boundary-b-left
        enum-boundary-b-right)]
    [enum-boundary-b : i64
      (ci.intern-compat-state-generated-role-symbol-id
        (&mut state-a)
        (ci.intern-generated-symbol-role-nullary-enum-object)
        enum-boundary-b-components)]
    [ok : bool true]
    (set!
      ok
      (and
        ok
        (= lambda-a lambda-a-again)
        (not (= lambda-a clone-a))
        (not (= lambda-a source-collision-a))
        (ci.intern-compat-state-generated-role-symbol?
          state-a
          lambda-a
          (ci.intern-generated-symbol-role-lambda))
        (not
          (ci.intern-compat-state-generated-role-symbol?
            state-a
            lambda-a
            (ci.intern-generated-symbol-role-clone-helper)))
        (not
          (ci.intern-compat-state-generated-role-symbol?
            state-a
            source-collision-a
            (ci.intern-generated-symbol-role-lambda)))
        ;; Both recipes render as `__enum_obj_A_B_C`; component boundaries stay
        ;; structural so they cannot silently alias before the output boundary.
        (not (= enum-boundary-a enum-boundary-b))
        (=
          (ci.intern-private-string-length
            (ci.intern-compat-state-str state-a lambda-a))
          0)
        (ci.intern-private-string-eq
          (ci.intern-compat-state-generated-role-symbol-materialize!
            (&mut state-a)
            (ci.intern-generated-symbol-role-lambda)
            lambda-a
            "__tl_lambda_component_0")
          "__tl_lambda_component_0")
        (ci.intern-private-string-eq
          (ci.intern-compat-state-generated-role-symbol-materialize!
            (&mut state-b)
            (ci.intern-generated-symbol-role-lambda)
            lambda-b
            "state_b_lambda")
          "state_b_lambda")
        (ci.intern-private-string-eq
          (ci.intern-compat-state-str state-a lambda-a)
          "__tl_lambda_component_0")
        (ci.intern-private-string-eq
          (ci.intern-compat-state-str state-b lambda-b)
          "state_b_lambda")))
    (ci.intern-compat-state-generated-role-symbol-materialize!
      (&mut state-a)
      (ci.intern-generated-symbol-role-cleanup-helper)
      qualified-a
      "pkg/__tl_cleanup_cleanup")
    (set!
      ok
      (and
        ok
        (ci.intern-compat-state-qualified? state-a qualified-a)
        (=
          (ci.intern-compat-state-qualified-module-id state-a qualified-a)
          module-a)
        (=
          (ci.intern-compat-state-qualified-base-id state-a qualified-a)
          base-a)
        (= (intern-compat-state-qualified-last-slash state-a qualified-a) 3)))
    (let
      [growth-first : i64
        (ci.intern-compat-state-generated-role-symbol-id
          (&mut state-a)
          (ci.intern-generated-symbol-role-global-initializer)
          1000)]
      ;; Find a real first-bucket collision under the table's current mix;
      ;; growth must preserve both distinct canonical role identities.
      [collision-component : i64
        (intern-role-collision-component
          (& state-a)
          (ci.intern-generated-symbol-role-global-initializer)
          1000)]
      [hash-collision : i64
        (ci.intern-compat-state-generated-role-symbol-id
          (&mut state-a)
          (ci.intern-generated-symbol-role-global-initializer)
          collision-component)]
      (unless
        (and (> collision-component 1000) (not (= growth-first hash-collision)))
        (set! ok false))
      (for [index (iterator.range 0 300)]
        (ci.intern-compat-state-generated-role-symbol-id
          (&mut state-a)
          (ci.intern-generated-symbol-role-global-initializer)
          (+ 2000 index))
        unit)
      (unless
        (=
          growth-first
          (ci.intern-compat-state-generated-role-symbol-id
            (&mut state-a)
            (ci.intern-generated-symbol-role-global-initializer)
            1000))
        (set! ok false)))
    (let
      [mark-b : i64 (ci.intern-compat-state-pool-len state-b)]
      (ci.intern-compat-state-reset-to! (&mut state-b) mark-b)
      (unless
        (not (ci.intern-compat-state-generated-id-active? state-b lambda-b))
        (set! ok false)))
    (ci.intern-compat-state-reset! (&mut state-a))
    (unless
      (not (ci.intern-compat-state-generated-id-active? state-a lambda-a))
      (set! ok false))
    (let
      [next-component : i64
        (ci.intern-compat-state-intern (&mut state-a) "next-component")]
      [next-lambda : i64
        (ci.intern-compat-state-generated-role-symbol-id
          (&mut state-a)
          (ci.intern-generated-symbol-role-lambda)
          next-component)]
      (unless
        (=
          (ci.intern-private-string-length
            (ci.intern-compat-state-str state-a next-lambda))
          0)
        (set! ok false))
      (ci.intern-compat-state-generated-role-symbol-materialize!
        (&mut state-a)
        (ci.intern-generated-symbol-role-lambda)
        next-lambda
        "after_reset"))
    ;; Compatibility macro/typecheck callers may advance the active global
    ;; generated lane after a driver snapshots its explicit state. The next
    ;; structural allocation refreshes that frontier and cannot reuse the
    ;; live compatibility ID.
    (ci.intern-reset!)
    (let
      [active-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [compat-id : i64 (ci.intern-generated-name "compat-generated")]
      [role-id : i64
        (ci.intern-compat-state-generated-role-symbol-id
          (&mut active-state)
          (ci.intern-generated-symbol-role-lambda)
          99)]
      (set!
        ok
        (and
          ok
          (not (= compat-id role-id))
          (ci.intern-private-string-eq
            (ci.intern-str compat-id)
            "compat-generated"))))
    ;; Reusing a role first published by the active compatibility view also
    ;; refreshes the explicit state's generated frontier. This is distinct
    ;; from the new-role allocation case above: the structural record and
    ;; handle already exist before the state-side lookup.
    (ci.intern-reset!)
    (let
      [component : i64 (ci.intern "shared-role-component")]
      [active-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [role : i64 (ci.intern-generated-symbol-role-clone-helper)]
      [compat-role-id : i64 (ci.intern-generated-role-symbol-id role component)]
      [state-role-id : i64
        (ci.intern-compat-state-generated-role-symbol-id
          (&mut active-state)
          role
          component)]
      (set!
        ok
        (and
          ok
          (= state-role-id compat-role-id)
          (ci.intern-compat-state-generated-role-symbol?
            active-state
            state-role-id
            role)
          (ci.intern-private-string-eq
            (ci.intern-compat-state-generated-role-symbol-materialize!
              (&mut active-state)
              role
              state-role-id
              "clone$SharedRole")
            "clone$SharedRole"))))
    ok))

(define (intern-lazy-startup-tests-ok?) : bool
  (let
    [state : ci.InternCompatState (ci.intern-compat-state-new)]
    [core : (& state ci.CompilerInternCore) (& (array-ref state.core 0))]
    [table : (& state ci.InternStructuralTable)
      (& (array-ref state.structural-table-cell 0))]
    (and
      (= (array-length core.source-slots) 0)
      (= (array-length core.source-qualified-slots) 0)
      (= (array-length core.source-last-slash-slots) 0)
      (= (array-length core.source-first-dot-slots) 0)
      (= (array-length core.source-leading-dot-id-slots) 0)
      (= (array-length core.source-dotted-prefix-id-slots) 0)
      (= (array-length core.source-module-id-slots) 0)
      (= (array-length core.source-base-id-slots) 0)
      (= (array-length core.source-macro-prefix-class-slots) 0)
      (= core.generated-seg-count 0)
      (= (array-length core.generated-segments) 0)
      (= (array-length core.map-id-slots) 0)
      (= (array-length core.gen-map-id-slots) 0)
      (= (array-length core.map-dirty-log) 0)
      (= (array-length core.gen-map-dirty-log) 0)
      (= (array-length table.structural-cache-raws) 0)
      (= (array-length table.pair-fast-cache) 0)
      (= core.source-resizes 0)
      (= core.generated-resizes 0)
      (= core.map-resizes 0)
      (= core.gen-map-resizes 0))))

(define (intern-source-segment-growth-tests-ok?) : bool
  (let
    [state : ci.InternCompatState (ci.intern-compat-state-new)]
    [ok : bool true]
    [id-0 : i64 -1]
    [id-4095 : i64 -1]
    [id-4096 : i64 -1]
    [id-8191 : i64 -1]
    [id-8192 : i64 -1]
    [id-last : i64 -1]
    (for [i (iterator.range 0 9000)]
      (let
        [name : String
          (if (= (% i 11) 0)
            (str_cat.str-cat "segmod/s" (string.int->string i))
            (if (= (% i 13) 0)
              (str_cat.str-cat "segdot" (string.int->string i) ".tail")
              (str_cat.str-cat "segsrc_" (string.int->string i))))]
        [id : i64 (ci.intern-compat-state-intern (&mut state) (& name))]
        (cond
          [(= i 0) (set! id-0 id)]
          [(= i 4095) (set! id-4095 id)]
          [(= i 4096) (set! id-4096 id)]
          [(= i 8191) (set! id-8191 id)]
          [(= i 8192) (set! id-8192 id)]
          [(= i 8999) (set! id-last id)]
          [else unit])))
    (let
      [core : (& state ci.CompilerInternCore) (& (array-ref state.core 0))]
      (unless
        (and
          (>= (array-length core.source-slots) 16384)
          (=
            (bit-and
              (array-length core.source-slots)
              (- (array-length core.source-slots) 1))
            0)
          (=
            (array-length core.source-qualified-slots)
            (array-length core.source-slots))
          (>= core.source-resizes 2)
          (>= (array-length core.map-id-slots) 16384)
          (>= core.map-resizes 1)
          (> (array-length core.map-dirty-log) 0))
        (set! ok false)))
    (unless
      (and
        (string.eq (ci.intern-compat-state-str state id-0) "segmod/s0")
        (ci.intern-compat-state-qualified? (& state) id-0)
        (string.eq (ci.intern-compat-state-str state id-4095) "segdot4095.tail")
        (ci.intern-compat-state-dotted? (& state) id-4095)
        (string.eq (ci.intern-compat-state-str state id-4096) "segsrc_4096")
        (string.eq (ci.intern-compat-state-str state id-8191) "segsrc_8191")
        (string.eq (ci.intern-compat-state-str state id-8192) "segsrc_8192")
        (string.eq (ci.intern-compat-state-str state id-last) "segsrc_8999")
        (= (ci.intern-compat-state-intern (&mut state) "segmod/s0") id-0)
        (= (ci.intern-compat-state-intern (&mut state) "segsrc_4096") id-4096)
        (= (ci.intern-compat-state-intern (&mut state) "segsrc_8192") id-8192)
        (= (ci.intern-compat-state-intern (&mut state) "segsrc_8999") id-last))
      (set! ok false))
    ok))

(define (intern-generated-segment-growth-tests-ok?) : bool
  (let
    [state : ci.InternCompatState (ci.intern-compat-state-new)]
    [ok : bool true]
    [opaque-0 : i64 -1]
    [canon-63 : i64 -1]
    [canon-64 : i64 -1]
    [canon-1023 : i64 -1]
    [canon-1024 : i64 -1]
    [canon-2048 : i64 -1]
    (for [i (iterator.range 0 2200)]
      (let
        [name : String (str_cat.str-cat "seggen_" (string.int->string i))]
        (if (= (% i 2) 0)
          (let
            [id : i64
              (ci.intern-compat-state-generated-canonical-name
                (&mut state)
                (string.copy (& name)))]
            (cond
              [(= i 64) (set! canon-64 id)]
              [(= i 1024) (set! canon-1024 id)]
              [(= i 2048) (set! canon-2048 id)]
              [else unit]))
          (let
            [id : i64
              (if (or (= i 63) (= i 1023))
                (ci.intern-compat-state-generated-canonical-name
                  (&mut state)
                  (string.copy (& name)))
                (ci.intern-compat-state-generated-name (&mut state) (& name)))]
            (cond
              [(= i 1) (set! opaque-0 id)]
              [(= i 63) (set! canon-63 id)]
              [(= i 1023) (set! canon-1023 id)]
              [else unit])))))
    (let
      [core : (& state ci.CompilerInternCore) (& (array-ref state.core 0))]
      (unless
        (and
          (>= core.generated-seg-count 3)
          (= core.generated-resizes (- core.generated-seg-count 1))
          (>= (array-length core.gen-map-id-slots) 2048)
          (>= core.gen-map-resizes 2))
        (set! ok false)))
    (unless
      (and
        (not
          (ci.intern-core-generated-canonical-id-at?
            (& (array-ref state.core 0))
            opaque-0))
        (ci.intern-core-generated-canonical-id-at?
          (& (array-ref state.core 0))
          canon-63)
        (ci.intern-core-generated-canonical-id-at?
          (& (array-ref state.core 0))
          canon-64)
        (ci.intern-core-generated-canonical-id-at?
          (& (array-ref state.core 0))
          canon-1023)
        (ci.intern-core-generated-canonical-id-at?
          (& (array-ref state.core 0))
          canon-1024)
        (ci.intern-core-generated-canonical-id-at?
          (& (array-ref state.core 0))
          canon-2048)
        (=
          (ci.intern-compat-state-generated-canonical-name
            (&mut state)
            "seggen_63")
          canon-63)
        (=
          (ci.intern-compat-state-generated-canonical-name
            (&mut state)
            "seggen_64")
          canon-64)
        (=
          (ci.intern-compat-state-generated-canonical-name
            (&mut state)
            "seggen_1023")
          canon-1023)
        (=
          (ci.intern-compat-state-generated-canonical-name
            (&mut state)
            "seggen_1024")
          canon-1024)
        (=
          (ci.intern-compat-state-generated-canonical-name
            (&mut state)
            "seggen_2048")
          canon-2048)
        (string.eq (ci.intern-compat-state-str state opaque-0) "seggen_1")
        (string.eq (ci.intern-compat-state-str state canon-1024) "seggen_1024")
        (string.eq (ci.intern-compat-state-str state canon-2048) "seggen_2048"))
      (set! ok false))
    ok))

(define (intern-hash-map-growth-rehash-tests-ok?) : bool
  (let
    [state : ci.InternCompatState (ci.intern-compat-state-new)]
    [ok : bool true]
    [_fill : unit (intern-maps-fill! (&mut state) "rehash" 6000 500)]
    [count : i64 (ci.intern-compat-state-pool-len (& state))]
    [core-check : bool
      (let
        [core : (& state ci.CompilerInternCore) (& (array-ref state.core 0))]
        (and
          (>= (array-length core.map-id-slots) 16384)
          (>= core.map-resizes 1)
          (>= (array-length core.gen-map-id-slots) 1024)
          (>= core.gen-map-resizes 1)))]
    (unless core-check (set! ok false))
    (for [i (iterator.range 0 500)]
      (let
        [gname : String
          (str_cat.str-cat "gen-" (intern-maps-fill-name "rehash" i))]
        [id1 : i64
          (ci.intern-compat-state-generated-canonical-name
            (&mut state)
            (string.copy (& gname)))]
        (unless
          (and
            (ci.intern-core-generated-canonical-id-at?
              (& (array-ref state.core 0))
              id1)
            (string.eq (ci.intern-compat-state-str state id1) gname))
          (set! ok false))))
    (ci.intern-compat-state-reset-to! (&mut state) 100)
    (unless
      (and
        (= (ci.intern-compat-state-pool-len (& state)) 100)
        (intern-maps-match-rebuild? (& state) 100)
        (> count 6000))
      (set! ok false))
    (let
      [fresh-id : i64
        (ci.intern-compat-state-intern (&mut state) "post_rehash_fresh")]
      (unless (= fresh-id 100) (set! ok false)))
    ok))

(define (intern-captured-views-across-growth-tests-ok?) : bool
  (let
    [saved : ci.InternCompatState (ci.intern-compat-state-capture-active)]
    [state : ci.InternCompatState (ci.intern-compat-state-new)]
    [_inst : unit (ci.intern-compat-state-install! (& state))]
    ;; Capture `captured-state` and `view` BEFORE any segment or map is allocated.
    [captured-state : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    [view : ci.InternSemanticNameView
      (ci.intern-compat-state-semantic-name-view
        (ci.intern-compat-state-capture-active))]
    [_rest : unit (ci.intern-compat-state-install! (& saved))]
    [id-first : i64 (ci.intern-compat-state-intern (&mut state) "viewgrow_0")]
    ;; Capture `session` after the first intern (map at 8192, 1 segment),
    ;; before growth past 4096 and map resize 8192 -> 16384.
    [session : ci.InternSourceNameSession
      (ci.intern-source-name-session-from-state (& state))]
    [ok : bool true]
    [id-cross : i64 -1]
    [id-last : i64 -1]
    [gen-cross : i64 -1]
    (for [i (iterator.range 1 5000)]
      (let
        [name : String (str_cat.str-cat "viewgrow_" (string.int->string i))]
        [id : i64 (ci.intern-compat-state-intern (&mut state) (& name))]
        (cond
          [(= i 4096) (set! id-cross id)]
          [(= i 4999) (set! id-last id)]
          [else unit])))
    (for [i (iterator.range 0 1200)]
      (let
        [name : String (str_cat.str-cat "viewgen_" (string.int->string i))]
        [id : i64
          (ci.intern-compat-state-generated-canonical-name (&mut state) name)]
        (when (= i 1100) (set! gen-cross id))))
    (unless
      (and
        (string.eq
          (ci.intern-compat-state-str captured-state id-cross)
          "viewgrow_4096")
        (string.eq
          (ci.intern-compat-state-str captured-state gen-cross)
          "viewgen_1100")
        (string.eq
          (ci.intern-source-name-session-str (& session) id-first)
          "viewgrow_0")
        (string.eq
          (ci.intern-source-name-session-str (& session) id-cross)
          "viewgrow_4096")
        (string.eq
          (ci.intern-source-name-session-str (& session) id-last)
          "viewgrow_4999")
        (string.eq
          (ci.intern-source-name-session-str (& session) gen-cross)
          "viewgen_1100")
        (string.eq
          (ci.intern-semantic-name-view-str (& view) id-cross)
          "viewgrow_4096")
        (string.eq
          (ci.intern-semantic-name-view-str (& view) gen-cross)
          "viewgen_1100"))
      (set! ok false))
    ;; `captured-state` lookup follows the rehashed map for post-capture names.
    (match (ci.intern-compat-state-lookup (& captured-state) "viewgrow_4096")
      [(InternLookupFound found) (unless (= found id-cross) (set! ok false))]
      [(InternLookupMissing) (set! ok false)])
    ;; `session` lookup follows the rehashed map for pre-boundary names and
    ;; preserves its `source-count` snapshot boundary for post-boundary names.
    (match (ci.intern-source-name-session-lookup (& session) "viewgrow_0")
      [(InternLookupFound found) (unless (= found id-first) (set! ok false))]
      [(InternLookupMissing) (set! ok false)])
    (match (ci.intern-source-name-session-lookup (& session) "viewgrow_4096")
      [(InternLookupMissing) unit]
      [(InternLookupFound _) (set! ok false)])
    ok))

(define (intern-persistent-floor-growth-tests-ok?) : bool
  (let
    [state : ci.InternCompatState (ci.intern-compat-state-new)]
    [kept-id : i64
      (ci.intern-compat-state-intern (&mut state) "floor_pre_keep")]
    [ok : bool true]
    (ci.intern-compat-state-persistent-arena-floor-refresh! (&mut state))
    ;; Grow source segments (past 4096), generated segments (past 1024), source
    ;; map (8192 -> 16384), canonical map (0 -> 512 -> 1024 -> 2048), and
    ;; structural caches after the floor mark.
    (for [i (iterator.range 0 5000)]
      (ci.intern-compat-state-intern
        (&mut state)
        (& (str_cat.str-cat "floor_post_src_" (string.int->string i))))
      unit)
    (for [i (iterator.range 0 1100)]
      (ci.intern-compat-state-generated-canonical-name
        (&mut state)
        (str_cat.str-cat "floor_post_gen_" (string.int->string i)))
      unit)
    (for [i (iterator.range 0 1100)]
      (ci.intern-compat-state-composite-pair-id
        (&mut state)
        (+ 5000 i)
        (+ 9000 i))
      unit)
    (ci.intern-compat-state-reset-to! (&mut state) (+ kept-id 1))
    (ci.intern-compat-state-persistent-arena-reset-to-floor! (&mut state))
    (let
      [core : (& state ci.CompilerInternCore) (& (array-ref state.core 0))]
      [table : (& state ci.InternStructuralTable)
        (& (array-ref state.structural-table-cell 0))]
      (unless
        (and
          (= (array-length core.source-slots) 4096)
          (= (array-length core.source-qualified-slots) 4096)
          (= core.source-resizes 0)
          (= core.generated-seg-count 0)
          (= core.generated-resizes 0)
          (= core.map-resizes 0)
          (= core.gen-map-resizes 0)
          (= (array-length table.structural-cache-raws) 0)
          (= (array-length table.pair-fast-cache) 0))
        (set! ok false)))
    ;; Second reset-to-floor! must remain sound after restoring pre-floor descriptors.
    (ci.intern-compat-state-persistent-arena-reset-to-floor! (&mut state))
    (unless
      (and
        (string.eq (ci.intern-compat-state-str state kept-id) "floor_pre_keep")
        (=
          (ci.intern-compat-state-intern (&mut state) "floor_pre_keep")
          kept-id)
        (=
          (ci.intern-compat-state-intern (&mut state) "floor_reused_after")
          (+ kept-id 1)))
      (set! ok false))
    ok))

(define (intern-capture-active-generation-isolation-tests-ok?) : bool
  (let
    [saved : ci.InternCompatState (ci.intern-compat-state-capture-active)]
    [state : ci.InternCompatState (ci.intern-compat-state-new)]
    [_inst : unit (ci.intern-compat-state-install! (& state))]
    [_r0 : unit (ci.intern-reset!)]
    [captured : ci.InternCompatState (ci.intern-compat-state-capture-active)]
    [gen0 : i64 (ci.intern-compat-state-generation (& captured))]
    [_r1 : unit (ci.intern-reset!)]
    [gen1 : i64 (ci.intern-generation)]
    [isolated? : bool
      (and
        (!= gen0 gen1)
        (= (ci.intern-compat-state-generation (& captured)) gen0))]
    [_cap : unit (ci.intern-compat-state-capture-from-globals! (&mut captured))]
    [captured-sync? : bool
      (= (ci.intern-compat-state-generation (& captured)) gen1)]
    [_r2 : unit (ci.intern-compat-state-reset! (&mut captured))]
    [gen2 : i64 (ci.intern-generation)]
    [reset-sync? : bool
      (and
        (!= gen2 gen1)
        (= (ci.intern-compat-state-generation (& captured)) gen2))]
    [_rest : unit (ci.intern-compat-state-install! (& saved))]
    (and isolated? captured-sync? reset-sync?)))

(define (intern-capture-active-session-scratch-stale-tests-ok?) : bool
  (tl_arena_poison_enable)
  (let
    [saved : ci.InternCompatState (ci.intern-compat-state-capture-active)]
    [state : ci.InternCompatState (ci.intern-compat-state-new)]
    [_inst : unit (ci.intern-compat-state-install! (& state))]
    [_r0 : unit (ci.intern-reset!)]
    [anchor-id : i64 (ci.intern "scratch_session_anchor")]
    [handle : ci.InternSourceNameSessionHandle
      (with-scratch (ci.intern-source-name-session-capture-active-handle))]
    [session : ci.InternSourceNameSession
      (ci.intern-source-name-session-handle-session handle)]
    [identity : ci.InternSyntaxTextIdentity
      (ci.intern-source-name-session-identity (& session) anchor-id)]
    [ok : bool true]
    (match (ci.intern-source-name-session-resolve
      (& session)
      identity
      "scratch_session_anchor")
      [(ParsedIdentity resolved-id)
        (when (!= resolved-id anchor-id) (set! ok false))]
      [_ (set! ok false)])
    (ci.intern-reset!)
    (match (ci.intern-source-name-session-resolve
      (& session)
      identity
      "scratch_session_anchor")
      [(StaleGeneration) unit]
      [_ (set! ok false)])
    (ci.intern-compat-state-install! (& saved))
    ok))

(define (intern-state-persistent-arena-mark
  [state : (& state ci.InternCompatState)]) : i64
  (let
    [prev : i64 (ci.tl_arena_current)]
    (unsafe
      (ci.tl_arena_set (ci.intern-compat-state-persistent-arena state)))
    (let
      [mark : i64 (ci.tl_region_mark)]
      (unsafe
        (ci.tl_arena_set prev))
      mark)))

(define (intern-persistent-floor-map-reuse-tests-ok?) : bool
  (tl_arena_poison_enable)
  (let
    [state : ci.InternCompatState (ci.intern-compat-state-new)]
    [kept-id : i64
      (ci.intern-compat-state-intern (&mut state) "floor_map_keep")]
    [ok : bool true]
    (ci.intern-compat-state-persistent-arena-floor-refresh! (&mut state))
    (let
      [floor-map-cap : i64 (array-length (array-ref state.core 0).map-id-slots)]
      [floor-map-addr : u64
        (unsafe
          (ptr->int (__tl_array-data (array-ref state.core 0).map-id-slots)))]
      [floor-map-gen : i64 (array-ref state.core 0).floor-map-alloc-gen]
      [floor-mark : i64
        (ci.intern-compat-state-persistent-arena-floor-mark (& state))]
      (for [cycle (iterator.range 0 2)]
        (for [i (iterator.range 0 5000)]
          (ci.intern-compat-state-intern
            (&mut state)
            (&
              (str_cat.str-cat
                "floor_cycle_"
                (string.int->string cycle)
                "_"
                (string.int->string i))))
          unit)
        (let
          [core : (& state ci.CompilerInternCore) (& (array-ref state.core 0))]
          (when
            (or
              (<= (array-length core.map-id-slots) floor-map-cap)
              (= core.map-alloc-gen floor-map-gen))
            (set! ok false)))
        (ci.intern-compat-state-reset-to! (&mut state) (+ kept-id 1))
        (ci.intern-compat-state-persistent-arena-reset-to-floor! (&mut state))
        (let
          [core : (& state ci.CompilerInternCore) (& (array-ref state.core 0))]
          [restored-addr : u64
            (unsafe
              (ptr->int (__tl_array-data core.map-id-slots)))]
          (when
            (or
              (!= (array-length core.map-id-slots) floor-map-cap)
              (!= restored-addr floor-map-addr)
              (!= core.map-alloc-gen floor-map-gen)
              (!= core.map-resizes 0)
              (not core.map-ready)
              (!= (intern-state-persistent-arena-mark (& state)) floor-mark))
            (set! ok false)))
        (when
          (or
            (!=
              (ci.intern-compat-state-intern (&mut state) "floor_map_keep")
              kept-id)
            (not
              (string.eq
                (ci.intern-compat-state-str state kept-id)
                "floor_map_keep")))
          (set! ok false)))
      ;; Grow pre-floor so map-dirty-log lives pre-floor (cap 16384), then grow
      ;; post-floor (16384 -> 32768) so dirty-log records >=16384 slot indices,
      ;; rewind to floor, and verify both pre-floor map reuse and zeroed dirty-log.
      (for [i (iterator.range 0 5000)]
        (ci.intern-compat-state-intern
          (&mut state)
          (& (str_cat.str-cat "floor_pre16k_" (string.int->string i))))
        unit)
      (let
        [pre16k-mark : i64 (ci.intern-compat-state-pool-len (& state))]
        (ci.intern-compat-state-persistent-arena-floor-refresh! (&mut state))
        (let
          [pre16k-cap : i64
            (array-length (array-ref state.core 0).map-id-slots)]
          [pre16k-addr : u64
            (unsafe
              (ptr->int (__tl_array-data (array-ref state.core 0).map-id-slots)))]
          [pre16k-gen : i64 (array-ref state.core 0).floor-map-alloc-gen]
          [pre16k-resizes : i64 (array-ref state.core 0).floor-map-resizes]
          [pre16k-floor-mark : i64
            (ci.intern-compat-state-persistent-arena-floor-mark (& state))]
          (for [i (iterator.range 0 5000)]
            (ci.intern-compat-state-intern
              (&mut state)
              (& (str_cat.str-cat "floor_post32k_" (string.int->string i))))
            unit)
          (when
            (<= (array-length (array-ref state.core 0).map-id-slots) pre16k-cap)
            (set! ok false))
          (ci.intern-compat-state-reset-to! (&mut state) pre16k-mark)
          (ci.intern-compat-state-persistent-arena-reset-to-floor! (&mut state))
          (let
            [core : (& state ci.CompilerInternCore)
              (& (array-ref state.core 0))]
            [restored-addr : u64
              (unsafe
                (ptr->int (__tl_array-data core.map-id-slots)))]
            (when
              (or
                (!= (array-length core.map-id-slots) pre16k-cap)
                (!= restored-addr pre16k-addr)
                (!= core.map-alloc-gen pre16k-gen)
                (!= core.map-resizes pre16k-resizes)
                (not core.map-ready)
                (!=
                  (intern-state-persistent-arena-mark (& state))
                  pre16k-floor-mark))
              (set! ok false)))
          (ci.intern-compat-state-reset-to! (&mut state) (+ kept-id 1))
          (when
            (or
              (!=
                (ci.intern-compat-state-intern (&mut state) "floor_map_keep")
                kept-id)
              (!=
                (ci.intern-compat-state-intern (&mut state) "floor_after_32k")
                (+ kept-id 1)))
            (set! ok false)))))
    ok))

(define (intern-qualified-metadata-tests-ok?) : bool
  (ci.intern-reset!)
  (let
    [plain : i64 (ci.intern "name")]
    [qualified : i64 (ci.intern "module/name")]
    [nested : i64 (ci.intern "pkg/sub/name")]
    [leading : i64 (ci.intern "/name")]
    [trailing : i64 (ci.intern "module/")]
    [slash : i64 (ci.intern "/")]
    [dotted : i64 (ci.intern "point.x")]
    [nested-dotted : i64 (ci.intern "point.inner.x")]
    [ok : bool
      (and
        (intern-qualified-metadata-case-ok? plain false -1 "" "name")
        (= (ci.intern-qualified-base-id plain) plain)
        (= (ci.intern-qualified-module-id plain) -1)
        (= (ci.intern-first-dot plain) -1)
        (not (ci.intern-dotted? plain))
        (intern-qualified-metadata-case-ok? qualified true 6 "module" "name")
        (= (ci.intern-first-dot qualified) -1)
        (intern-qualified-metadata-case-ok? nested true 7 "pkg/sub" "name")
        (intern-qualified-metadata-case-ok? leading true 0 "" "name")
        (intern-qualified-metadata-case-ok? trailing true 6 "module" "")
        (intern-qualified-metadata-case-ok? slash true 0 "" "")
        (= (ci.intern-first-dot dotted) 5)
        (ci.intern-dotted? dotted)
        (= (ci.intern-dotted-prefix-id dotted) (ci.intern "point"))
        (ci.intern-private-string-eq
          (ci.intern-str (ci.intern-dotted-tail-id dotted))
          "x")
        (ci.intern-private-string-eq
          (ci.intern-str (ci.intern-dotted-final-id dotted))
          "x")
        (= (ci.intern-first-dot nested-dotted) 5)
        (ci.intern-private-string-eq
          (ci.intern-str (ci.intern-dotted-prefix-id nested-dotted))
          "point.inner")
        (ci.intern-private-string-eq
          (ci.intern-str
            (ci.intern-dotted-prefix-id
              (ci.intern-dotted-prefix-id nested-dotted)))
          "point")
        (ci.intern-private-string-eq
          (ci.intern-str (ci.intern-dotted-tail-id nested-dotted))
          "inner.x")
        (ci.intern-private-string-eq
          (ci.intern-str (ci.intern-dotted-final-id nested-dotted))
          "x")
        (ci.intern-dotted? dotted)
        (= (ci.intern-first-dot dotted) 5)
        (intern-slice-tests-ok?)
        (intern-generated-name-tests-ok?)
        (intern-generated-canonical-membership-tests-ok?)
        (intern-persistent-arena-tests-ok?)
        (intern-compat-state-persistent-arena-growth-tests-ok?)
        (intern-structural-generation-tests-ok?)
        (intern-structural-secondary-cache-tests-ok?)
        (intern-structural-reset-tests-ok?)
        (intern-reset-to-tests-ok?)
        (intern-map-dirty-reset-tests-ok?)
        (intern-persistent-floor-reset-tests-ok?)
        (intern-source-name-session-tests-ok?)
        (intern-generated-role-symbol-tests-ok?)
        (intern-lazy-startup-tests-ok?)
        (intern-source-segment-growth-tests-ok?)
        (intern-generated-segment-growth-tests-ok?)
        (intern-hash-map-growth-rehash-tests-ok?)
        (intern-captured-views-across-growth-tests-ok?)
        (intern-persistent-floor-growth-tests-ok?)
        (intern-capture-active-generation-isolation-tests-ok?)
        (intern-capture-active-session-scratch-stale-tests-ok?)
        (intern-persistent-floor-map-reuse-tests-ok?))]
    (ci.intern-reset!)
    ok))