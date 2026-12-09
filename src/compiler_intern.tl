;; compiler_intern.tl - growable DOD string interning table for identifiers.
;;
;; LEAF-DEPENDENCY ONLY: every programmer-written identifier is interned
;; to a stable u32-backed id, so name comparisons become integer `=`, id-keyed lookups
;; replace string hashing, and the AST stores ids instead of copied Strings.
;; Keeping dependencies minimal is deliberate -- this module is reached from the core
;; compiler_ast_types.tl (and from sym_i64_env.tl), which are imported by tiny
;; integration cases. The dependency-free arena leaf provides checker-visible
;; allocation extents without pulling collection or formatting modules into them.
;;
(import compiler_abort as abort)
(import stdlib.iterator)
(import stdlib.string)
(import compiler_owned_view as owned_view)
(cfg (any compile-profile test) (import compiler_profile_counters as counters))
(import stdlib.arena)

;; The table is PERSISTENT for a compile (ids stay valid across the loader's
;; per-file parse-arena destroy -- ids are integers, so they survive); it resets
;; between compiles (REPL/LSP and single-source smoke compiles) via intern-reset!.
;; Storage is lazy and growable inside the table's persistent arena:
;; - Source ids grow up from 0 in flat power-of-two DOD arrays (0 B at init,
;;   4096 -> 8192 -> ... -> 262144 in persistent-arena, doubling via tl_memcpy).
;; - Generated ids grow down from (intern-capacity)-1 in 1024-entry DOD segments
;;   (256-slot directory), each carrying its own 16-word canonical bitmap.
;; - Source and canonical hash maps start empty (0 B) and grow lazily by doubling
;;   up to (intern-capacity) while rehashing from stored hashes.
;; - Structural pair/triple caches start empty (0 B) and allocate on demand.
;;
;; IDs are assigned in INSERTION (parse) order, independent of the hash function,
;; so the emitted output is identical regardless of the probe's hash -- the hash
;; only affects bucket placement, never the id a string gets.
;;
;; ID provenance contract:
;; - `intern-source-slice` owns parser-token insertion. Parsed AST names carry
;;   those IDs directly; later phases may look them up or render them, but must
;;   not intern their String spelling again.
;; - Compiler-synthesized names use the `intern-generated-*` APIs. Canonical
;;   generated names deduplicate only in the generated domain; opaque generated
;;   names deliberately receive distinct identities. Empty generated names are
;;   valid when their construction API permits them.
;; - Builtin IDs are ordinary intern IDs installed for the current table.
;;   Hygiene, dotted, and module-qualified helpers preserve or explicitly create
;;   IDs and their metadata instead of recovering identity from String storage.
;; - Negative sentinels and opaque structural registry/environment handles are
;;   not intern IDs and must never be passed to `intern-str`.
;; - An ID is valid only while its owning `InternCompatState` table and generation
;;   are installed. Reset and reset-to-mark invalidate removed source IDs and all
;;   generated IDs. Equal numeric IDs in two driver states do not imply equal
;;   spelling; install the owner before rendering or consuming either one.
;;
;; `InternId` is the compact public representation for a renderable name.
;; `InternSlotId` is the separate id+1 encoding used by optional table slots.
;; Structural keys remain i64 so neither type can accidentally bless them as
;; renderable names.
;: Low-level arena hooks retain the explicit non-local reset/destroy protocols;
;: persistent allocation extents use the typed arena leaf above.
(extern (tl_arena_make) : i64)
(extern (tl_arena_current) : i64)
(extern (tl_region_mark) : i64)
(extern (tl_oob_abort) : never)
(extern (intern-runtime-abort-string [message : String]) : never (:symbol "tl_abort_string"))

(unsafe
  (extern (tl_arena_set [arg0 : i64]) : unit))

(unsafe
  (extern (tl_arena_destroy [arg0 : i64]) : unit))

(unsafe
  (extern (tl_region_reset [arg0 : i64]) : unit))

(unsafe
  (extern (intern-runtime-copy-bytes!
    [dst : (MutPtr u8)]
    [src : (Ptr u8)]
    [count : i64]) : unit (:symbol "tl_memcpy")))

(defmacro (intern-i64-array-address [items : Expr]) : u64
  `(unsafe
    (ptr->int (ptr-cast (__tl_array-data ,items) : (Ptr u8)))))

(defmacro (intern-active-i64-ref [address : Expr] [index : Expr]) : i64
  `(unsafe
    (ptr-read (ptr-offset (int->ptr ,address : (Ptr i64)) ,index))))

(defmacro (intern-active-u8-ref [address : Expr] [index : Expr]) : u8
  `(unsafe
    (ptr-read (ptr-offset (int->ptr ,address : (Ptr u8)) ,index))))

(defmacro (intern-active-i64-set!
  [address : Expr]
  [index : Expr]
  [value : Expr]) : unit
  `(unsafe
    (ptr-write! (ptr-offset (int->ptr ,address : (MutPtr i64)) ,index) ,value)))

;; A few compatibility snapshots intentionally share live process-global
;; storage. Require an explicit raw-pointer read for those shallow views;
;; ordinary non-Copy global reads remain rejected.
(defmacro (intern-global-shared-view [place : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-addr-of ,place))))

(defmacro (intern-core-cell-ptr [cell : Expr]) : (Ptr CompilerInternCore)
  `(unsafe
    (ptr-cast (__tl_array-data ,cell) : (Ptr CompilerInternCore))))

(defmacro (intern-active-core-ptr) : (Ptr CompilerInternCore)
  `(intern-core-cell-ptr intern-active-core))

(defmacro (intern-active-core-mut-ptr) : (MutPtr CompilerInternCore)
  `(unsafe
    (ptr-cast
      (__tl_array-data intern-active-core)
      : (MutPtr CompilerInternCore))))

(defmacro (intern-source-fast-read
  [core-ptr : Expr]
  [field : Expr]
  [ty : Expr]
  [idx : Expr]) : Expr
  `(unsafe
    (ptr-read
      (ptr-offset
        (ptr-cast
          (__tl_array-data (__tl-project-field (deref ,core-ptr) ,field))
          : (Ptr ,ty))
        ,idx))))

(defmacro (intern-generated-slot-at
  [core-ptr : Expr]
  [id : Expr]
  [field : Expr]
  [fallback : Expr]) : Expr
  `(if (and
    (>
      ,id
      (unsafe
        (deref ,core-ptr).generated-next-id))
    (< ,id (intern-capacity)))
    (let
      [gen-idx : i64 (- (- (intern-capacity) 1) ,id)]
      (unsafe
        (let
          [seg : (Ptr InternGeneratedSegment)
            (ptr-offset
              (ptr-cast
                (__tl_array-data (deref ,core-ptr).generated-segments)
                : (Ptr InternGeneratedSegment))
              (shr gen-idx (intern-generated-segment-shift)))]
          (array-ref
            (__tl-project-field (deref seg) ,field)
            (bit-and gen-idx (intern-generated-segment-mask))))))
    ,fallback))

(defmacro (intern-source-fast-slot-id
  [core-ptr : Expr]
  [field : Expr]
  [idx : Expr]) : i64
  `(-
    (cast
      (unsafe
        (ptr-read
          (ptr-offset
            (ptr-cast
              (__tl_array-data (__tl-project-field (deref ,core-ptr) ,field))
              : (Ptr u32))
            ,idx)))
      : i64)
    1))

(defmacro (intern-flat-write!
  [arr : Expr]
  [ty : Expr]
  [idx : Expr]
  [val : Expr]) : unit
  `(unsafe
    (ptr-write!
      (ptr-offset (ptr-cast (__tl_array-data ,arr) : (MutPtr ,ty)) ,idx)
      ,val)))

(defmacro (intern-flat-slot-id-write! [arr : Expr] [idx : Expr] [id : Expr]) : unit
  `(unsafe
    (ptr-write!
      (ptr-offset (ptr-cast (__tl_array-data ,arr) : (MutPtr u32)) ,idx)
      (cast (+ ,id 1) : u32))))

(define (intern-private-string-length [text : (& text str)]) : i64
  (string.string-length text))

(define (intern-private-string-ref [text : (& text str)] [index : i64]) : char
  (string.string-ref text index))

(define (intern-private-string-eq [left : (& left str)] [right : (& right str)]) : bool
  (let
    [left-len : i64 (string.string-length left)]
    [right-len : i64 (string.string-length right)]
    (if (!= left-len right-len)
      false
      (unsafe
        (let
          [lp : (Ptr u8) (string-data left)]
          [rp : (Ptr u8) (string-data right)]
          (if (= (ptr->int lp) (ptr->int rp))
            true
            (let
              [lw : (Ptr i64) (ptr-cast lp : (Ptr i64))]
              [rw : (Ptr i64) (ptr-cast rp : (Ptr i64))]
              [words : i64 (shr left-len 3)]
              [i : i64 0]
              [same : bool true]
              (while (and same (< i words))
                (if (=
                  (ptr-read (ptr-offset lw i))
                  (ptr-read (ptr-offset rw i)))
                  (+= i 1)
                  (set! same false)))
              (if same
                (let
                  [j : i64 (* words 8)]
                  (while (and same (< j left-len))
                    (if (=
                      (cast (ptr-read (ptr-offset lp j)) : i64)
                      (cast (ptr-read (ptr-offset rp j)) : i64))
                      (+= j 1)
                      (set! same false)))
                  same)
                false))))))))

;: Capacity must stay a power of two so the bucket index is a mask, not a modulo.
;: It bounds one compile's live ids: source ids grow up from 0 and generated
;: ids grow down from capacity-1, so the two lanes together must fit.
(define (intern-capacity) : i64
  262144)

(define (intern-source-initial-capacity) : i64
  4096)

(define (intern-generated-segment-shift) : i64
  10)

(define (intern-generated-segment-size) : i64
  1024)

(define (intern-generated-segment-mask) : i64
  1023)

(define (intern-generated-segment-dir-capacity) : i64
  256)

(define (intern-generated-segment-canonical-words) : i64
  16)

(define (intern-source-map-initial-capacity) : i64
  8192)

(define (intern-canonical-map-initial-capacity) : i64
  512)

(define (intern-map-dirty-limit) : i64
  ;; An eighth of either map's 262,144 slots.
  32768)

;; Raw compiler identities that share i64-keyed environments use fixed,
;; capacity-independent domains. The low 32-bit domain is reserved in full for
;; `InternId(u32)`. Cfg keys and IR-owned derived symbols get one positive
;; one-word domain apiece.
(define (intern-compiler-identity-domain-width) : i64
  4294967296)

(define (intern-compact-id-domain-limit) : i64
  (intern-compiler-identity-domain-width))

(define (intern-cfg-key-domain-base) : i64
  (intern-compiler-identity-domain-width))

(define (intern-ir-symbol-domain-base) : i64
  (* 2 (intern-compiler-identity-domain-width)))

(define (intern-ir-symbol-domain-limit) : i64
  (* 3 (intern-compiler-identity-domain-width)))

(define (intern-compiler-identity-domain-overflow-abort) : never
  (intern-runtime-abort-string "tl: compiler identity domain exhausted\n"))

(define (intern-pool-capacity-abort) : never
  (intern-runtime-abort-string
    "tl: intern pool capacity exhausted: source and generated lanes met\n"))

(defmacro (intern-renderable-id? [id : Expr]) : bool
  `(let
    [name-id : i64 ,id]
    (and (>= name-id 0) (< name-id (intern-capacity)))))

(defstruct InternId
  (value u32))

(defmacro (intern-id-value [id : Expr]) : i64
  `(cast (__tl-project-field-name ,id "value") : i64))

(define (intern-id-eq? [left : InternId] [right : InternId]) : bool
  (= (intern-id-value left) (intern-id-value right)))

(defstruct InternSyntaxId
  (value u64))

(defmacro (intern-syntax-id-value [id : Expr]) : i64
  `(cast (__tl-project-field-name ,id "value") : i64))

(define (intern-syntax-id-eq? [left : InternSyntaxId] [right : InternSyntaxId]) : bool
  (= (intern-syntax-id-value left) (intern-syntax-id-value right)))

(define (intern-syntax-id-from-renderable [id : InternId]) : InternSyntaxId
  (InternSyntaxId (cast (intern-id-value id) : u64)))

(define (intern-syntax-id-from-raw [id : i64]) : InternSyntaxId
  (if (< id 0)
    (abort.compiler-abort
      "tl: compiler_intern.intern-syntax-id-from-raw: invalid syntax name ID\n")
    (InternSyntaxId (cast id : u64))))

(define (intern-id-from-renderable [id : i64]) : InternId
  (if (intern-renderable-id? id)
    (InternId (cast id : u32))
    (abort.compiler-abort
      "tl: compiler_intern.intern-id-from-renderable: invalid renderable name ID\n")))

(define (intern-syntax-source-name-id-or [id : i64] [fallback : i64]) : i64
  (if (intern-renderable-id? id)
    id
    fallback))

(define (intern-syntax-id-renderable [id : InternSyntaxId]) : InternId
  (intern-id-from-renderable
    (intern-syntax-source-name-id-or (intern-syntax-id-value id) -1)))

;; Optional table lanes reserve zero for missing and store raw id+1.
(defstruct InternSlotId
  (encoded u32))

(defmacro (intern-slot-id-value [id : Expr]) : i64
  `(cast (__tl-project-field-name ,id "encoded") : i64))

(define (intern-id-slot-empty) : InternSlotId
  (InternSlotId (cast 0 : u32)))

(defmacro (intern-id-slot-empty? [id : Expr]) : bool
  `(= (__tl-project-field-name ,id "encoded") (cast 0 : u32)))

(define (intern-id-slot-encode [id : i64]) : InternSlotId
  (InternSlotId (cast (+ id 1) : u32)))

(defmacro (intern-id-slot-decode [encoded : Expr]) : i64
  `(- (intern-slot-id-value ,encoded) 1))

(defenum InternLookup
  (InternLookupMissing)
  (InternLookupFound i64))

;: Canonical macro-hygiene name prefixes.
(define (intern-macro-global-prefix) : String
  "__tl_macro_global$")

(define (intern-macro-local-prefix) : String
  "__tl_macro_local$")

(define (intern-macro-template-prefix) : String
  "__tl_macro_template$")

(define (intern-macro-prefix-class-none) : i64
  0)

(define (intern-macro-prefix-class-global) : i64
  1)

(define (intern-macro-prefix-class-local) : i64
  2)

(define (intern-macro-prefix-class-template) : i64
  3)

(define (intern-private-string-prefix?
  [text : (& text str)]
  [prefix : (& prefix str)]) : bool
  (let
    [text-len : i64 (intern-private-string-length text)]
    [prefix-len : i64 (intern-private-string-length prefix)]
    [i : i64 0]
    [same : bool true]
    (if (< text-len prefix-len)
      false
      (begin
        (while (and same (< i prefix-len))
          (if (=
            (intern-private-string-ref text i)
            (intern-private-string-ref prefix i))
            (+= i 1)
            (set! same false)))
        same))))

;; Fast length + leading-underscore guard rejects >99.9% of identifiers in two
;; instructions before touching any prefix literal.
(define (intern-private-macro-prefix-class [name : (& name str)]) : u8
  (let
    [len : i64 (intern-private-string-length name)]
    (if (or (< len 17) (!= (intern-private-string-ref name 0) '_'))
      (cast (intern-macro-prefix-class-none) : u8)
      (cond
        [(intern-private-string-prefix? name (intern-macro-global-prefix))
          (cast (intern-macro-prefix-class-global) : u8)]
        [(intern-private-string-prefix? name (intern-macro-local-prefix))
          (cast (intern-macro-prefix-class-local) : u8)]
        [(intern-private-string-prefix? name (intern-macro-template-prefix))
          (cast (intern-macro-prefix-class-template) : u8)]
        [else (cast (intern-macro-prefix-class-none) : u8)]))))

;; --- Process-level monotonic counters ---
(defstruct InternProcessCounters
  (next-table-id i64)
  (next-generation i64)
  (structural-generations-made i64)
  (structural-generations-destroyed i64))

(define (intern-process-counters-new) : (__tl_dyn-array InternProcessCounters)
  (__tl_make-array (InternProcessCounters 1 1 0 0)))

(define intern-process-counters : (__tl_dyn-array InternProcessCounters)
  (intern-process-counters-new))

;; Read directly by external structural variance identity tests.
(define intern-next-structural-owner : i64
  1)

(define (intern-counters-table-id-allocate!
  [counters : (&mut counters InternProcessCounters)]) : i64
  (let
    [id : i64 counters.next-table-id]
    (set! counters.next-table-id (+ id 1))
    id))

(define (intern-table-id-allocate!) : i64
  (intern-counters-table-id-allocate!
    (&mut (array-ref intern-process-counters 0))))

(define (intern-counters-generation-allocate!
  [counters : (&mut counters InternProcessCounters)]) : i64
  (let
    [generation : i64 counters.next-generation]
    (set! counters.next-generation (+ generation 1))
    generation))

(define (intern-generation-allocate!) : i64
  (intern-counters-generation-allocate!
    (&mut (array-ref intern-process-counters 0))))

;; --- Structural identity table ---
(defstruct InternStructuralTable
  (owner i64)
  (kinds (__tl_dyn-array u8))
  (lefts (__tl_dyn-array i64))
  (middles (__tl_dyn-array i64))
  (rights (__tl_dyn-array i64))
  (rendered-names (__tl_dyn-array String))
  (generated-symbol-handles (__tl_dyn-array InternSlotId))
  (map-slots (__tl_dyn-array i64))
  (structural-cache-raws (__tl_dyn-array i64))
  (pair-fast-cache (__tl_dyn-array i64))
  (len i64)
  (records-arena i64)
  (map-arena i64)
  (owning-arena i64)
  (cache-alloc-gen i64)
  (floor-cache-alloc-gen i64))

(define (intern-structural-key-base) : i64
  4611686018427387904)

(define (intern-structural-key-owner-stride) : i64
  2147483648)

(define (intern-structural-key-index-mask) : i64
  2147483647)

(define (intern-structural-kind-pair) : i64
  1)

(define (intern-structural-kind-triple) : i64
  2)

(define (intern-structural-kind-template-source) : i64
  3)

(define (intern-structural-kind-fresh-local) : i64
  4)

(define (intern-structural-kind-macro-global) : i64
  5)

(define (intern-structural-kind-macro-local) : i64
  6)

(define (intern-structural-kind-lower-private) : i64
  7)

(define (intern-structural-kind-arena-phase) : i64
  8)

(define (intern-structural-kind-macro-definition) : i64
  9)

(define (intern-structural-kind-expression-name) : i64
  10)

(define (intern-structural-kind-valid? [kind : i64]) : bool
  (and (> kind 0) (<= kind 255)))

(define (intern-structural-record-slot-bytes) : i64
  (+
    25
    (+
      (comptime (size-of (type String)))
      (comptime (size-of (type InternSlotId))))))

(define (intern-structural-pair-cache-capacity) : i64
  524288)

(define (intern-structural-triple-cache-capacity) : i64
  65536)

(define (intern-structural-cache-way-capacity) : i64
  (+
    (intern-structural-pair-cache-capacity)
    (intern-structural-triple-cache-capacity)))

(define (intern-structural-cache-capacity) : i64
  (* 2 (intern-structural-cache-way-capacity)))

(define (intern-structural-owner-allocate!) : i64
  (let
    [owner : i64 intern-next-structural-owner]
    (when
      (>= owner (intern-structural-key-owner-stride))
      (abort.compiler-abort
        "tl: compiler_intern.intern-structural-owner-allocate!: structural owner ID exhausted\n"))
    (set! intern-next-structural-owner (+ owner 1))
    owner))

(define (intern-structural-table-new-in-arena [arena-handle : i64]) : InternStructuralTable
  (InternStructuralTable
    (intern-structural-owner-allocate!)
    (__tl_make-array u8 256)
    (__tl_make-array i64 256)
    (__tl_make-array i64 256)
    (__tl_make-array i64 256)
    (__tl_make-array String 256)
    (__tl_make-array InternSlotId 256)
    (__tl_make-array i64 512)
    (__tl_make-array i64 0)
    (__tl_make-array i64 0)
    0
    0
    0
    arena-handle
    0
    0))

(define (intern-structural-table-new) : InternStructuralTable
  (intern-structural-table-new-in-arena (tl_arena_current)))

(define (intern-structural-table-reinitialize-in-arena!
  [cell : (&mut cell (__tl_dyn-array InternStructuralTable))]
  [arena-handle : i64]) : unit
  (let
    [next : InternStructuralTable
      (in-arena
        (unsafe
          (arena.from-raw-handle arena-handle))
        (intern-structural-table-new-in-arena arena-handle))]
    (set! (array-ref cell 0) next)
    (set! (array-ref cell 1) (owned_view.compiler-owned-element-view cell 0))))

(define (intern-structural-table-cell-new-in-arena [arena-handle : i64]) : (__tl_dyn-array
    InternStructuralTable)
  (let
    [cell : (__tl_dyn-array InternStructuralTable)
      (__tl_make-array InternStructuralTable 2)]
    (intern-structural-table-reinitialize-in-arena! (&mut cell) arena-handle)
    cell))

;; --- DOD growable intern core ---
(defstruct InternSourceArrays
  (slots (__tl_dyn-array String))
  (qualified-slots (__tl_dyn-array bool))
  (last-slash-slots (__tl_dyn-array i32))
  (first-dot-slots (__tl_dyn-array i32))
  (leading-dot-id-slots (__tl_dyn-array InternSlotId))
  (dotted-prefix-id-slots (__tl_dyn-array InternSlotId))
  (module-id-slots (__tl_dyn-array InternSlotId))
  (base-id-slots (__tl_dyn-array InternSlotId))
  (macro-prefix-class-slots (__tl_dyn-array u8)))

(define (intern-source-arrays-empty) : InternSourceArrays
  (InternSourceArrays
    (__tl_make-array String 0)
    (__tl_make-array bool 0)
    (__tl_make-array i32 0)
    (__tl_make-array i32 0)
    (__tl_make-array InternSlotId 0)
    (__tl_make-array InternSlotId 0)
    (__tl_make-array InternSlotId 0)
    (__tl_make-array InternSlotId 0)
    (__tl_make-array u8 0)))

(defstruct InternGeneratedSegment
  (slots (__tl_dyn-array String))
  (qualified-slots (__tl_dyn-array bool))
  (last-slash-slots (__tl_dyn-array i32))
  (first-dot-slots (__tl_dyn-array i32))
  (leading-dot-id-slots (__tl_dyn-array InternSlotId))
  (dotted-prefix-id-slots (__tl_dyn-array InternSlotId))
  (module-id-slots (__tl_dyn-array InternSlotId))
  (base-id-slots (__tl_dyn-array InternSlotId))
  (macro-prefix-class-slots (__tl_dyn-array u8))
  (canonical-words (__tl_dyn-array i64)))

(defstruct CompilerInternCore
  ;; Hot read/probe fields packed at front for L1 locality & compact disp8 loads.
  (pool-count i64)
  (active-structural-pair-fast-cache-address u64)
  (active-structural-first-raw i64)
  (active-structural-len i64)
  (table-id i64)
  (reset-generation i64)
  (active-structural-cache-raws-address u64)
  (generated-next-id i64)
  ;; Flat growable DOD source arrays (0 B at init; 4096 -> ... -> 262144).
  (source-slots (__tl_dyn-array String))
  (source-qualified-slots (__tl_dyn-array bool))
  (source-first-dot-slots (__tl_dyn-array i32))
  (source-last-slash-slots (__tl_dyn-array i32))
  (source-base-id-slots (__tl_dyn-array InternSlotId))
  (source-module-id-slots (__tl_dyn-array InternSlotId))
  (source-leading-dot-id-slots (__tl_dyn-array InternSlotId))
  (source-dotted-prefix-id-slots (__tl_dyn-array InternSlotId))
  (source-macro-prefix-class-slots (__tl_dyn-array u8))
  ;; Identity & lifecycle cells shared with InternCompatState / InternSourceNameSession.
  (table-id-cell (__tl_dyn-array i64))
  (reset-generation-cell (__tl_dyn-array i64))
  (structural-table-cell (__tl_dyn-array InternStructuralTable))
  ;; Arena, cursors, flags & profile metrics.
  (persistent-arena i64)
  (persistent-arena-floor-mark i64)
  (map-ready bool)
  (name-cache-id i64)
  (name-cache-ready bool)
  (profile-metrics-address u64)
  ;; Source growth & pre-floor descriptor snapshot.
  (source-alloc-gen i64)
  (floor-source-alloc-gen i64)
  (source-resizes i64)
  (floor-source-resizes i64)
  (floor-source-arrays InternSourceArrays)
  ;; Lazy segmented generated pool (1024 entries/segment, 256-slot dir).
  (generated-segments (__tl_dyn-array InternGeneratedSegment))
  (generated-seg-count i64)
  (floor-generated-seg-count i64)
  (floor-generated-dir-ready bool)
  (generated-resizes i64)
  (floor-generated-resizes i64)
  ;; Lazy growable source dedup map (8192 -> 262144).
  (map-id-slots (__tl_dyn-array InternSlotId))
  (map-hash-slots (__tl_dyn-array i64))
  (map-dirty-log (__tl_dyn-array i32))
  (map-alloc-gen i64)
  (floor-map-alloc-gen i64)
  (map-dirty-alloc-gen i64)
  (floor-map-dirty-alloc-gen i64)
  (map-resizes i64)
  (floor-map-resizes i64)
  (floor-map-id-slots (__tl_dyn-array InternSlotId))
  (floor-map-hash-slots (__tl_dyn-array i64))
  ;; Lazy growable generated canonical dedup map (512 -> 262144).
  (gen-map-id-slots (__tl_dyn-array InternSlotId))
  (gen-map-hash-slots (__tl_dyn-array i64))
  (gen-map-dirty-log (__tl_dyn-array i32))
  (gen-map-live i64)
  (gen-map-alloc-gen i64)
  (floor-gen-map-alloc-gen i64)
  (gen-map-dirty-alloc-gen i64)
  (floor-gen-map-dirty-alloc-gen i64)
  (gen-map-resizes i64)
  (floor-gen-map-resizes i64))

(define (intern-core-new-cell
  [table-id : i64]
  [reset-generation : i64]
  [profile-metrics-address : u64]) : (__tl_dyn-array CompilerInternCore)
  (let
    [table-id-cell : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [reset-generation-cell : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [persistent-arena-handle : i64 (tl_arena_make)]
    [structural-table-cell : (__tl_dyn-array InternStructuralTable)
      (intern-structural-table-cell-new-in-arena persistent-arena-handle)]
    [owner : i64 (__tl-project-field (array-ref structural-table-cell 0) owner)]
    [first-raw : i64 (intern-structural-raw-for-index owner 0)]
    [core-cell : (__tl_dyn-array CompilerInternCore)
      (__tl_make-array CompilerInternCore 1)]
    (set! (array-ref table-id-cell 0) table-id)
    (set! (array-ref reset-generation-cell 0) reset-generation)
    (set!
      (array-ref core-cell 0)
      (CompilerInternCore
        0
        (cast 0 : u64)
        first-raw
        0
        table-id
        reset-generation
        (cast 0 : u64)
        (- (intern-capacity) 1)
        (__tl_make-array String 0)
        (__tl_make-array bool 0)
        (__tl_make-array i32 0)
        (__tl_make-array i32 0)
        (__tl_make-array InternSlotId 0)
        (__tl_make-array InternSlotId 0)
        (__tl_make-array InternSlotId 0)
        (__tl_make-array InternSlotId 0)
        (__tl_make-array u8 0)
        table-id-cell
        reset-generation-cell
        structural-table-cell
        persistent-arena-handle
        0
        false
        -1
        false
        profile-metrics-address
        0
        0
        0
        0
        (intern-source-arrays-empty)
        (__tl_make-array InternGeneratedSegment 0)
        0
        0
        false
        0
        0
        (__tl_make-array InternSlotId 0)
        (__tl_make-array i64 0)
        (__tl_make-array i32 0)
        0
        0
        0
        0
        0
        0
        (__tl_make-array InternSlotId 0)
        (__tl_make-array i64 0)
        (__tl_make-array InternSlotId 0)
        (__tl_make-array i64 0)
        (__tl_make-array i32 0)
        0
        0
        0
        0
        0
        0
        0))
    core-cell))

(define intern-active-core : (__tl_dyn-array CompilerInternCore)
  (intern-core-new-cell 0 0 (cast 0 : u64)))

;; Read-only synced mirror globals retained for external tests and hot macros.
(define intern-persistent-arena-floor-mark : i64
  0)
(define intern-active-structural-owner : i64
  (__tl-project-field
    (array-ref
      (__tl-project-field
        (array-ref intern-active-core 0)
        structural-table-cell)
      0)
    owner))
(define intern-active-structural-kinds-address : u64
  (intern-i64-array-address
    (__tl-project-field
      (array-ref
        (__tl-project-field
          (array-ref intern-active-core 0)
          structural-table-cell)
        0)
      kinds)))
(define intern-active-structural-lefts-address : u64
  (intern-i64-array-address
    (__tl-project-field
      (array-ref
        (__tl-project-field
          (array-ref intern-active-core 0)
          structural-table-cell)
        0)
      lefts)))
(define intern-active-structural-middles-address : u64
  (intern-i64-array-address
    (__tl-project-field
      (array-ref
        (__tl-project-field
          (array-ref intern-active-core 0)
          structural-table-cell)
        0)
      middles)))
(define intern-active-structural-rights-address : u64
  (intern-i64-array-address
    (__tl-project-field
      (array-ref
        (__tl-project-field
          (array-ref intern-active-core 0)
          structural-table-cell)
        0)
      rights)))

(define (intern-active-table-id) : i64
  (unsafe
    (deref (intern-active-core-ptr)).table-id))

(define (intern-pool-len) : i64
  (unsafe
    (deref (intern-active-core-ptr)).pool-count))

(define (intern-generation) : i64
  (unsafe
    (deref (intern-active-core-ptr)).reset-generation))

(define (intern-persistent-arena-handle) : i64
  (unsafe
    (deref (intern-active-core-ptr)).persistent-arena))

(define (intern-core-active? [core : (& core CompilerInternCore)]) : bool
  (=
    (__tl-project-field (array-ref core.structural-table-cell 0) owner)
    intern-active-structural-owner))

(define (intern-core-sync-active-structural-fields!
  [core : (&mut core CompilerInternCore)]
  [owner : i64]
  [len : i64]
  [kinds-addr : u64]
  [lefts-addr : u64]
  [middles-addr : u64]
  [rights-addr : u64]
  [raws-addr : u64]
  [fast-addr : u64]) : unit
  (set!
    core.active-structural-first-raw
    (intern-structural-raw-for-index owner 0))
  (set! core.active-structural-len len)
  (set! core.active-structural-cache-raws-address raws-addr)
  (set! core.active-structural-pair-fast-cache-address fast-addr)
  (set! intern-active-structural-owner owner)
  (set! intern-active-structural-kinds-address kinds-addr)
  (set! intern-active-structural-lefts-address lefts-addr)
  (set! intern-active-structural-middles-address middles-addr)
  (set! intern-active-structural-rights-address rights-addr))

(define (intern-core-sync-active-structural!
  [core : (&mut core CompilerInternCore)]) : unit
  (let
    [table : (Ptr InternStructuralTable)
      (unsafe
        (ptr-cast
          (__tl_array-data core.structural-table-cell)
          : (Ptr InternStructuralTable)))]
    (intern-core-sync-active-structural-fields!
      core
      (unsafe
        (deref table).owner)
      (unsafe
        (deref table).len)
      (intern-i64-array-address
        (unsafe
          (deref table).kinds))
      (intern-i64-array-address
        (unsafe
          (deref table).lefts))
      (intern-i64-array-address
        (unsafe
          (deref table).middles))
      (intern-i64-array-address
        (unsafe
          (deref table).rights))
      (if (>
        (array-length
          (unsafe
            (deref table).structural-cache-raws))
        0)
        (intern-i64-array-address
          (unsafe
            (deref table).structural-cache-raws))
        (cast 0 : u64))
      (if (>
        (array-length
          (unsafe
            (deref table).pair-fast-cache))
        0)
        (intern-i64-array-address
          (unsafe
            (deref table).pair-fast-cache))
        (cast 0 : u64)))))

(define (intern-active-structural-sync-slow!
  [cell : (& cell (__tl_dyn-array InternStructuralTable))]) : unit
  (let
    [table : (& cell InternStructuralTable) (& (array-ref cell 0))]
    (intern-core-sync-active-structural-fields!
      (&mut (array-ref intern-active-core 0))
      table.owner
      table.len
      (intern-i64-array-address table.kinds)
      (intern-i64-array-address table.lefts)
      (intern-i64-array-address table.middles)
      (intern-i64-array-address table.rights)
      (if (> (array-length table.structural-cache-raws) 0)
        (intern-i64-array-address table.structural-cache-raws)
        (cast 0 : u64))
      (if (> (array-length table.pair-fast-cache) 0)
        (intern-i64-array-address table.pair-fast-cache)
        (cast 0 : u64)))))

(define (intern-active-structural-sync!
  [cell : (& cell (__tl_dyn-array InternStructuralTable))]) : unit
  (let
    [table-ptr : (Ptr InternStructuralTable)
      (unsafe
        (ptr-cast (__tl_array-data (deref cell)) : (Ptr InternStructuralTable)))]
    [core-ptr : (Ptr CompilerInternCore) (intern-active-core-ptr)]
    (unless
      (and
        (=
          (unsafe
            (deref table-ptr).owner)
          intern-active-structural-owner)
        (=
          (unsafe
            (deref table-ptr).len)
          (unsafe
            (deref core-ptr).active-structural-len)))
      (intern-active-structural-sync-slow! cell))))

;; --- Structural cache & composite helpers ---
(defmacro (intern-structural-slot-mix [hash : Expr]) : i64
  `(shr (* ,hash -7046029254386353131) 32))

(defmacro (intern-structural-pair-cache-slot [left : Expr] [right : Expr]) : i64
  `(bit-and
    (bit-xor ,right (* ,left 6364136223846793005))
    (- (intern-structural-pair-cache-capacity) 1)))

(defmacro (intern-structural-triple-cache-slot
  [left : Expr]
  [middle : Expr]
  [right : Expr]) : i64
  `(+
    (intern-structural-pair-cache-capacity)
    (bit-and
      (bit-xor
        ,right
        (bit-xor (* ,left 6364136223846793005) (* ,middle 1442695040888963407)))
      (- (intern-structural-triple-cache-capacity) 1))))

(defmacro (intern-structural-pair-cache-secondary-slot
  [left : Expr]
  [right : Expr]) : i64
  `(+
    (intern-structural-cache-way-capacity)
    (bit-and
      (intern-structural-slot-mix
        (bit-xor ,right (* ,left 6364136223846793005)))
      (- (intern-structural-pair-cache-capacity) 1))))

(defmacro (intern-structural-triple-cache-secondary-slot
  [left : Expr]
  [middle : Expr]
  [right : Expr]) : i64
  `(+
    (+
      (intern-structural-cache-way-capacity)
      (intern-structural-pair-cache-capacity))
    (bit-and
      (intern-structural-slot-mix
        (bit-xor
          ,right
          (bit-xor
            (* ,left 6364136223846793005)
            (* ,middle 1442695040888963407))))
      (- (intern-structural-triple-cache-capacity) 1))))

(defmacro (intern-structural-pair-fast-cache-base [left : Expr] [right : Expr]) : i64
  `(shl (bit-and (bit-xor ,right (* ,left 6364136223846793005)) 16383) 2))

(define (intern-structural-ensure-pair-fast-cache!
  [cell : (&mut cell (__tl_dyn-array InternStructuralTable))]) : unit
  (let
    [table : (&mut cell InternStructuralTable) (&mut (array-ref cell 0))]
    (when
      (= (array-length table.pair-fast-cache) 0)
      (in-arena
        (unsafe
          (arena.from-raw-handle table.owning-arena))
        (set! table.pair-fast-cache (__tl_make-array i64 65536)))
      (+= table.cache-alloc-gen 1)
      (when
        (= table.owner intern-active-structural-owner)
        (unsafe
          (set!
            (deref (intern-active-core-mut-ptr)).active-structural-pair-fast-cache-address
            (intern-i64-array-address table.pair-fast-cache)))))))

(define (intern-composite-pair-id [left-id : i64] [right-id : i64]) : i64
  (let
    [fast-base : i64 (intern-structural-pair-fast-cache-base left-id right-id)]
    [fast-addr : u64
      (unsafe
        (deref (intern-active-core-ptr)).active-structural-pair-fast-cache-address)]
    (unless
      (= fast-addr (cast 0 : u64))
      (let
        [fast-raw : i64 (intern-active-i64-ref fast-addr (+ fast-base 2))]
        (when
          (and
            (> fast-raw 0)
            (= (intern-active-i64-ref fast-addr fast-base) left-id)
            (= (intern-active-i64-ref fast-addr (+ fast-base 1)) right-id))
          (return fast-raw))))
    (intern-composite-pair-id-slow left-id right-id fast-base)))

(define (intern-composite-pair-id-lazy
  [left-id : i64]
  [right-id : i64]
  [fast-base : i64]) : i64
  (let
    [interned : i64
      (intern-core-composite-pair-intern-lazy!
        (&mut (array-ref intern-active-core 0))
        left-id
        right-id)]
    [fast-addr : u64
      (unsafe
        (deref (intern-active-core-ptr)).active-structural-pair-fast-cache-address)]
    (intern-active-i64-set! fast-addr fast-base left-id)
    (intern-active-i64-set! fast-addr (+ fast-base 1) right-id)
    (intern-active-i64-set! fast-addr (+ fast-base 2) interned)
    interned))

(define (intern-composite-pair-id-slow
  [left-id : i64]
  [right-id : i64]
  [fast-base : i64]) : i64
  (let
    [core-ptr : (Ptr CompilerInternCore) (intern-active-core-ptr)]
    [raws-addr : u64
      (unsafe
        (deref core-ptr).active-structural-cache-raws-address)]
    [fast-addr : u64
      (unsafe
        (deref core-ptr).active-structural-pair-fast-cache-address)]
    (if (or (= raws-addr (cast 0 : u64)) (= fast-addr (cast 0 : u64)))
      (intern-composite-pair-id-lazy left-id right-id fast-base)
      (let
        [cache-slot : i64 (intern-structural-pair-cache-slot left-id right-id)]
        [cached-raw : i64 (intern-active-i64-ref raws-addr cache-slot)]
        [raw : i64
          (if (> cached-raw 0)
            (let
              [cached-index : i64
                (- (bit-and cached-raw (intern-structural-key-index-mask)) 1)]
              (if (and
                (=
                  (intern-active-i64-ref
                    intern-active-structural-lefts-address
                    cached-index)
                  left-id)
                (=
                  (intern-active-i64-ref
                    intern-active-structural-rights-address
                    cached-index)
                  right-id))
                cached-raw
                (intern-composite-pair-id-cache-miss
                  left-id
                  right-id
                  cache-slot)))
            (intern-composite-pair-id-cache-miss left-id right-id cache-slot))]
        (intern-active-i64-set! fast-addr fast-base left-id)
        (intern-active-i64-set! fast-addr (+ fast-base 1) right-id)
        (intern-active-i64-set! fast-addr (+ fast-base 2) raw)
        raw))))

(define (intern-composite-pair-id-cache-miss
  [left-id : i64]
  [right-id : i64]
  [primary-slot : i64]) : i64
  (let
    [raws-addr : u64
      (unsafe
        (deref (intern-active-core-ptr)).active-structural-cache-raws-address)]
    [cache-slot : i64
      (intern-structural-pair-cache-secondary-slot left-id right-id)]
    [cached-raw : i64 (intern-active-i64-ref raws-addr cache-slot)]
    (when
      (> cached-raw 0)
      (let
        [cached-index : i64
          (- (bit-and cached-raw (intern-structural-key-index-mask)) 1)]
        (when
          (and
            (=
              (intern-active-i64-ref
                intern-active-structural-lefts-address
                cached-index)
              left-id)
            (=
              (intern-active-i64-ref
                intern-active-structural-rights-address
                cached-index)
              right-id))
          (intern-active-i64-set! raws-addr primary-slot cached-raw)
          (return cached-raw))))
    (let
      [raw : i64
        (intern-structural-table-intern
          (&mut (array-ref intern-active-core 0).structural-table-cell)
          (intern-structural-kind-pair)
          left-id
          0
          right-id)]
      (intern-active-i64-set! raws-addr cache-slot raw)
      (intern-active-i64-set! raws-addr primary-slot raw)
      raw)))

(define (intern-core-composite-pair-intern-lazy!
  [core : (&mut core CompilerInternCore)]
  [left-id : i64]
  [right-id : i64]) : i64
  (let
    [interned : i64
      (intern-structural-table-intern
        (&mut core.structural-table-cell)
        (intern-structural-kind-pair)
        left-id
        0
        right-id)]
    (when
      (!= core.active-structural-cache-raws-address (cast 0 : u64))
      (intern-active-i64-set!
        core.active-structural-cache-raws-address
        (intern-structural-pair-cache-secondary-slot left-id right-id)
        interned)
      (intern-active-i64-set!
        core.active-structural-cache-raws-address
        (intern-structural-pair-cache-slot left-id right-id)
        interned))
    (when
      (= core.active-structural-pair-fast-cache-address (cast 0 : u64))
      (intern-structural-ensure-pair-fast-cache!
        (&mut core.structural-table-cell)))
    interned))

(defmacro (intern-composite-pair-id? [id : Expr]) : bool
  `(let
    [core-ptr : (Ptr CompilerInternCore) (intern-active-core-ptr)]
    [idx : i64
      (-
        ,id
        (unsafe
          (deref core-ptr).active-structural-first-raw))]
    (and
      (<
        (cast idx : u64)
        (cast
          (unsafe
            (deref core-ptr).active-structural-len)
          : u64))
      (=
        (cast
          (intern-active-u8-ref intern-active-structural-kinds-address idx)
          : i64)
        (intern-structural-kind-pair)))))

(defmacro (intern-composite-left-id-unchecked [id : Expr]) : i64
  `(intern-active-i64-ref
    intern-active-structural-lefts-address
    (- (bit-and ,id (intern-structural-key-index-mask)) 1)))

(defmacro (intern-composite-middle-id-unchecked [id : Expr]) : i64
  `(intern-active-i64-ref
    intern-active-structural-middles-address
    (- (bit-and ,id (intern-structural-key-index-mask)) 1)))

(defmacro (intern-composite-right-id-unchecked [id : Expr]) : i64
  `(intern-active-i64-ref
    intern-active-structural-rights-address
    (- (bit-and ,id (intern-structural-key-index-mask)) 1)))

(define (intern-composite-triple-id-lazy
  [left-id : i64]
  [middle-id : i64]
  [right-id : i64]) : i64
  (intern-core-composite-triple-intern-lazy!
    (&mut (array-ref intern-active-core 0))
    left-id
    middle-id
    right-id))

(define (intern-composite-triple-id
  [left-id : i64]
  [middle-id : i64]
  [right-id : i64]) : i64
  (let
    [raws-addr : u64
      (unsafe
        (deref (intern-active-core-ptr)).active-structural-cache-raws-address)]
    (if (= raws-addr (cast 0 : u64))
      (intern-composite-triple-id-lazy left-id middle-id right-id)
      (let
        [cache-slot : i64
          (intern-structural-triple-cache-slot left-id middle-id right-id)]
        [cached-raw : i64 (intern-active-i64-ref raws-addr cache-slot)]
        (when
          (> cached-raw 0)
          (let
            [cached-index : i64
              (- (bit-and cached-raw (intern-structural-key-index-mask)) 1)]
            (when
              (and
                (=
                  (intern-active-i64-ref
                    intern-active-structural-lefts-address
                    cached-index)
                  left-id)
                (=
                  (intern-active-i64-ref
                    intern-active-structural-middles-address
                    cached-index)
                  middle-id)
                (=
                  (intern-active-i64-ref
                    intern-active-structural-rights-address
                    cached-index)
                  right-id))
              (return cached-raw))))
        (intern-composite-triple-id-cache-miss
          left-id
          middle-id
          right-id
          cache-slot)))))

(define (intern-composite-triple-id-cache-miss
  [left-id : i64]
  [middle-id : i64]
  [right-id : i64]
  [primary-slot : i64]) : i64
  (let
    [raws-addr : u64
      (unsafe
        (deref (intern-active-core-ptr)).active-structural-cache-raws-address)]
    [cache-slot : i64
      (intern-structural-triple-cache-secondary-slot left-id middle-id right-id)]
    [cached-raw : i64 (intern-active-i64-ref raws-addr cache-slot)]
    (when
      (> cached-raw 0)
      (let
        [cached-index : i64
          (- (bit-and cached-raw (intern-structural-key-index-mask)) 1)]
        (when
          (and
            (=
              (intern-active-i64-ref
                intern-active-structural-lefts-address
                cached-index)
              left-id)
            (=
              (intern-active-i64-ref
                intern-active-structural-middles-address
                cached-index)
              middle-id)
            (=
              (intern-active-i64-ref
                intern-active-structural-rights-address
                cached-index)
              right-id))
          (intern-active-i64-set! raws-addr primary-slot cached-raw)
          (return cached-raw))))
    (let
      [raw : i64
        (intern-structural-table-intern
          (&mut (array-ref intern-active-core 0).structural-table-cell)
          (intern-structural-kind-triple)
          left-id
          middle-id
          right-id)]
      (intern-active-i64-set! raws-addr cache-slot raw)
      (intern-active-i64-set! raws-addr primary-slot raw)
      raw)))

(define (intern-core-composite-triple-intern-lazy!
  [core : (&mut core CompilerInternCore)]
  [left-id : i64]
  [middle-id : i64]
  [right-id : i64]) : i64
  (let
    [raw : i64
      (intern-structural-table-intern
        (&mut core.structural-table-cell)
        (intern-structural-kind-triple)
        left-id
        middle-id
        right-id)]
    (when
      (!= core.active-structural-cache-raws-address (cast 0 : u64))
      (intern-active-i64-set!
        core.active-structural-cache-raws-address
        (intern-structural-triple-cache-secondary-slot
          left-id
          middle-id
          right-id)
        raw)
      (intern-active-i64-set!
        core.active-structural-cache-raws-address
        (intern-structural-triple-cache-slot left-id middle-id right-id)
        raw))
    raw))

(defmacro (intern-composite-triple-id? [id : Expr]) : bool
  `(let
    [core-ptr : (Ptr CompilerInternCore) (intern-active-core-ptr)]
    [idx : i64
      (-
        ,id
        (unsafe
          (deref core-ptr).active-structural-first-raw))]
    (and
      (<
        (cast idx : u64)
        (cast
          (unsafe
            (deref core-ptr).active-structural-len)
          : u64))
      (=
        (cast
          (intern-active-u8-ref intern-active-structural-kinds-address idx)
          : i64)
        (intern-structural-kind-triple)))))

(defmacro (intern-active-structural-session? [structural-owner : Expr]) : bool
  `(= ,structural-owner intern-active-structural-owner))

(defmacro (intern-active-structural-record-kind-or
  [raw : Expr]
  [fallback : Expr]) : i64
  `(let
    [core-ptr : (Ptr CompilerInternCore) (intern-active-core-ptr)]
    [idx : i64
      (-
        ,raw
        (unsafe
          (deref core-ptr).active-structural-first-raw))]
    (if (<
      (cast idx : u64)
      (cast
        (unsafe
          (deref core-ptr).active-structural-len)
        : u64))
      (cast
        (intern-active-u8-ref intern-active-structural-kinds-address idx)
        : i64)
      ,fallback)))

(define (intern-active-syntax-source-name-id-or
  [raw : i64]
  [macro-names? : bool]
  [fallback : i64]) : i64
  (let
    [kind : i64 (intern-active-structural-record-kind-or raw -1)]
    [valid? : bool
      (cond
        [(= kind (intern-structural-kind-template-source))
          (and
            (= (intern-composite-left-id-unchecked raw) 0)
            (= (intern-composite-middle-id-unchecked raw) 0))]
        [(= kind (intern-structural-kind-fresh-local))
          (and
            (>= (intern-composite-left-id-unchecked raw) 0)
            (= (intern-composite-middle-id-unchecked raw) 0))]
        [(and macro-names? (= kind (intern-structural-kind-macro-global)))
          (let
            [role : i64 (intern-composite-left-id-unchecked raw)]
            (and (>= role 0) (<= role 4)))]
        [(and macro-names? (= kind (intern-structural-kind-macro-local)))
          (=
            (intern-active-structural-record-kind-or
              (intern-composite-left-id-unchecked raw)
              -1)
            (intern-structural-kind-macro-definition))]
        [(and macro-names? (= kind (intern-structural-kind-expression-name)))
          true]
        [else false])]
    (if valid?
      (let
        [source-name-id : i64 (intern-composite-right-id-unchecked raw)]
        (if (intern-renderable-id? source-name-id)
          source-name-id
          fallback))
      fallback)))

(define (intern-active-macro-local-definition-id-or
  [raw : i64]
  [fallback : i64]) : i64
  (if (=
    (intern-active-structural-record-kind-or raw -1)
    (intern-structural-kind-macro-local))
    (let
      [definition : i64 (intern-composite-left-id-unchecked raw)]
      (if (=
        (intern-active-structural-record-kind-or definition -1)
        (intern-structural-kind-macro-definition))
        definition
        fallback))
    fallback))

(defmacro (intern-structural-raw-for-index [owner : Expr] [index : Expr]) : i64
  `(+
    (intern-structural-key-base)
    (+ (* ,owner (intern-structural-key-owner-stride)) (+ ,index 1))))

(defmacro (intern-structural-hash
  [kind : Expr]
  [left : Expr]
  [middle : Expr]
  [right : Expr]) : i64
  `(bit-xor
    (* (+ ,kind 1) 6364136223846793005)
    (bit-xor
      (* (+ ,left 17) 1442695040888963407)
      (bit-xor
        (* (+ ,middle 31) 2862933555777941757)
        (* (+ ,right 47) 3202034522624059733)))))

(defmacro (intern-structural-table-first-slot
  [table : Expr]
  [kind : Expr]
  [left : Expr]
  [middle : Expr]
  [right : Expr]) : i64
  `(bit-and
    (intern-structural-slot-mix
      (intern-structural-hash ,kind ,left ,middle ,right))
    (- (array-length (__tl-project-field-name ,table "map-slots")) 1)))

(define (intern-structural-table-map-put-index!
  [table : (&mut table InternStructuralTable)]
  [index : i64]) : unit
  (let
    [kind : i64 (cast (array-ref table.kinds index) : i64)]
    [left : i64 (array-ref table.lefts index)]
    [middle : i64 (array-ref table.middles index)]
    [right : i64 (array-ref table.rights index)]
    [slots-address : u64 (intern-i64-array-address table.map-slots)]
    [mask : i64 (- (array-length table.map-slots) 1)]
    [slot : i64
      (intern-structural-table-first-slot table kind left middle right)]
    (while (!= (intern-active-i64-ref slots-address slot) 0)
      (set! slot (bit-and (+ slot 1) mask)))
    (intern-active-i64-set! slots-address slot (+ index 1))))

(defmacro (intern-structural-copy-array!
  [from : Expr]
  [to : Expr]
  [bytes : Expr]) : unit
  `(unsafe
    (intern-runtime-copy-bytes!
      (ptr-cast (__tl_array-data ,to) : (MutPtr u8))
      (ptr-cast (__tl_array-data ,from) : (Ptr u8))
      ,bytes)))

(define (intern-counters-structural-gen-made!
  [counters : (&mut counters InternProcessCounters)]) : unit
  (+= counters.structural-generations-made 1))

(define (intern-counters-structural-gen-destroyed!
  [counters : (&mut counters InternProcessCounters)]) : unit
  (+= counters.structural-generations-destroyed 1))

(define (intern-counters-structural-gen-live
  [counters : (& counters InternProcessCounters)]) : i64
  (-
    counters.structural-generations-made
    counters.structural-generations-destroyed))

(define (intern-structural-generation-make!) : i64
  (intern-counters-structural-gen-made!
    (&mut (array-ref intern-process-counters 0)))
  (tl_arena_make))

(define (intern-structural-generation-destroy! [generation : i64]) : unit
  (unless
    (= generation 0)
    (intern-counters-structural-gen-destroyed!
      (&mut (array-ref intern-process-counters 0)))
    (unsafe
      (tl_arena_destroy generation))))

(define (intern-structural-generations-made-count) : i64
  (__tl-project-field
    (array-ref intern-process-counters 0)
    structural-generations-made))

(define (intern-structural-generations-live) : i64
  (intern-counters-structural-gen-live
    (& (array-ref intern-process-counters 0))))

(define (intern-structural-table-grow-records!
  [cell : (&mut cell (__tl_dyn-array InternStructuralTable))]) : unit
  (let
    [table : (&mut cell InternStructuralTable) (&mut (array-ref cell 0))]
    [count : i64 table.len]
    [old-capacity : i64 (array-length table.kinds)]
    [new-capacity : i64 (* old-capacity 2)]
    [retired : i64 table.records-arena]
    [generation : i64 (intern-structural-generation-make!)]
    (in-arena
      (unsafe
        (arena.from-raw-handle generation))
      (let
        [next-kinds : (__tl_dyn-array u8) (__tl_make-array u8 new-capacity)]
        [next-lefts : (__tl_dyn-array i64) (__tl_make-array i64 new-capacity)]
        [next-middles : (__tl_dyn-array i64) (__tl_make-array i64 new-capacity)]
        [next-rights : (__tl_dyn-array i64) (__tl_make-array i64 new-capacity)]
        [next-rendered-names : (__tl_dyn-array String)
          (__tl_make-array String new-capacity)]
        [next-generated-symbol-handles : (__tl_dyn-array InternSlotId)
          (__tl_make-array InternSlotId new-capacity)]
        (intern-structural-copy-array! table.kinds next-kinds count)
        (intern-structural-copy-array! table.lefts next-lefts (* count 8))
        (intern-structural-copy-array! table.middles next-middles (* count 8))
        (intern-structural-copy-array! table.rights next-rights (* count 8))
        (intern-structural-copy-array!
          table.generated-symbol-handles
          next-generated-symbol-handles
          (* count (comptime (size-of (type InternSlotId)))))
        (intern-structural-copy-array!
          table.rendered-names
          next-rendered-names
          (* count (comptime (size-of (type String)))))
        (set! table.kinds next-kinds)
        (set! table.lefts next-lefts)
        (set! table.middles next-middles)
        (set! table.rights next-rights)
        (set! table.rendered-names next-rendered-names)
        (set! table.generated-symbol-handles next-generated-symbol-handles)))
    ;; Lazily allocate full structural caches once the structural table grows
    ;; to 2048 records (keeps small compiles at 0 B for structural-cache-raws).
    (when
      (and
        (>= new-capacity 2048)
        (= (array-length table.structural-cache-raws) 0))
      (in-arena
        (unsafe
          (arena.from-raw-handle table.owning-arena))
        (set!
          table.structural-cache-raws
          (__tl_make-array i64 (intern-structural-cache-capacity)))
        (when
          (= (array-length table.pair-fast-cache) 0)
          (set! table.pair-fast-cache (__tl_make-array i64 65536))))
      (+= table.cache-alloc-gen 1))
    (when
      (= table.owner intern-active-structural-owner)
      (set!
        intern-active-structural-kinds-address
        (intern-i64-array-address table.kinds))
      (set!
        intern-active-structural-lefts-address
        (intern-i64-array-address table.lefts))
      (set!
        intern-active-structural-middles-address
        (intern-i64-array-address table.middles))
      (set!
        intern-active-structural-rights-address
        (intern-i64-array-address table.rights))
      (let
        [core-ptr : (MutPtr CompilerInternCore) (intern-active-core-mut-ptr)]
        (unsafe
          (set!
            (deref core-ptr).active-structural-cache-raws-address
            (if (> (array-length table.structural-cache-raws) 0)
              (intern-i64-array-address table.structural-cache-raws)
              (cast 0 : u64)))
          (set!
            (deref core-ptr).active-structural-pair-fast-cache-address
            (if (> (array-length table.pair-fast-cache) 0)
              (intern-i64-array-address table.pair-fast-cache)
              (cast 0 : u64))))))
    (set! table.records-arena generation)
    (intern-structural-generation-destroy! retired)))

(define (intern-structural-table-grow-map!
  [cell : (&mut cell (__tl_dyn-array InternStructuralTable))]) : unit
  (let
    [table : (&mut cell InternStructuralTable) (&mut (array-ref cell 0))]
    [new-capacity : i64 (* (array-length table.map-slots) 2)]
    [retired : i64 table.map-arena]
    [generation : i64 (intern-structural-generation-make!)]
    (in-arena
      (unsafe
        (arena.from-raw-handle generation))
      (let
        [next-slots : (__tl_dyn-array i64) (__tl_make-array i64 new-capacity)]
        (set! table.map-slots next-slots)
        (let
          [index : i64 0]
          (while (< index table.len)
            (intern-structural-table-map-put-index! table index)
            (+= index 1)))))
    (set! table.map-arena generation)
    (intern-structural-generation-destroy! retired)))

(define (intern-structural-table-release-generations!
  [cell : (&mut cell (__tl_dyn-array InternStructuralTable))]) : unit
  (let
    [table : (&mut cell InternStructuralTable) (&mut (array-ref cell 0))]
    [records : i64 table.records-arena]
    [slots : i64 table.map-arena]
    (set! table.records-arena 0)
    (set! table.map-arena 0)
    (intern-structural-generation-destroy! records)
    (intern-structural-generation-destroy! slots)))

(defstruct InternStructuralProbe
  (found i64)
  (owner i64)
  (grow-records? bool)
  (grow-map? bool))

(define (intern-structural-table-probe
  [cell : (& cell (__tl_dyn-array InternStructuralTable))]
  [kind : i64]
  [left : i64]
  [middle : i64]
  [right : i64]) : InternStructuralProbe
  (unless
    (intern-structural-kind-valid? kind)
    (abort.compiler-abort
      "tl: compiler_intern.intern-structural-table-probe: invalid structural table kind\n"))
  (let
    [table-ptr : (Ptr InternStructuralTable)
      (unsafe
        (ptr-cast (__tl_array-data (deref cell)) : (Ptr InternStructuralTable)))]
    [map-cap : i64
      (array-length
        (unsafe
          (deref table-ptr).map-slots))]
    [slots-ptr : (Ptr i64)
      (unsafe
        (ptr-cast (__tl_array-data (deref table-ptr).map-slots) : (Ptr i64)))]
    [mask : i64 (- map-cap 1)]
    [slot : i64
      (bit-and
        (intern-structural-slot-mix
          (intern-structural-hash kind left middle right))
        mask)]
    [kind-u8 : u8 (cast kind : u8)]
    [searching? : bool true]
    [found : i64 -1]
    (while searching?
      (let
        [encoded : i64
          (unsafe
            (ptr-read (ptr-offset slots-ptr slot)))]
        (cond
          [(= encoded 0) (set! searching? false)]
          [(let
            [idx : i64 (- encoded 1)]
            (and
              (=
                (unsafe
                  (ptr-read
                    (ptr-offset
                      (ptr-cast
                        (__tl_array-data (deref table-ptr).lefts)
                        : (Ptr i64))
                      idx)))
                left)
              (=
                (unsafe
                  (ptr-read
                    (ptr-offset
                      (ptr-cast
                        (__tl_array-data (deref table-ptr).rights)
                        : (Ptr i64))
                      idx)))
                right)
              (=
                (unsafe
                  (ptr-read
                    (ptr-offset
                      (ptr-cast
                        (__tl_array-data (deref table-ptr).kinds)
                        : (Ptr u8))
                      idx)))
                kind-u8)
              (=
                (unsafe
                  (ptr-read
                    (ptr-offset
                      (ptr-cast
                        (__tl_array-data (deref table-ptr).middles)
                        : (Ptr i64))
                      idx)))
                middle)))
            (set! found (- encoded 1))
            (set! searching? false)]
          [else (set! slot (bit-and (+ slot 1) mask))])))
    (let
      [tlen : i64
        (unsafe
          (deref table-ptr).len)]
      (InternStructuralProbe
        found
        (unsafe
          (deref table-ptr).owner)
        (>=
          tlen
          (array-length
            (unsafe
              (deref table-ptr).kinds)))
        (>= (* (+ tlen 1) 4) (* map-cap 3))))))

(define (intern-structural-table-intern
  [cell : (&mut cell (__tl_dyn-array InternStructuralTable))]
  [kind : i64]
  [left : i64]
  [middle : i64]
  [right : i64]) : i64
  (let
    [probe : InternStructuralProbe
      (intern-structural-table-probe cell kind left middle right)]
    (if (>= probe.found 0)
      (intern-structural-raw-for-index probe.owner probe.found)
      (begin
        (when probe.grow-records? (intern-structural-table-grow-records! cell))
        (when probe.grow-map? (intern-structural-table-grow-map! cell))
        (let
          [next-table : (&mut cell InternStructuralTable)
            (&mut (array-ref cell 0))]
          [index : i64 next-table.len]
          (when
            (>= index (intern-structural-key-index-mask))
            (abort.compiler-abort
              "tl: compiler_intern.intern-structural-table-intern: structural table index exhausted\n"))
          (intern-flat-write! next-table.kinds u8 index (cast kind : u8))
          (intern-flat-write! next-table.lefts i64 index left)
          (intern-flat-write! next-table.middles i64 index middle)
          (intern-flat-write! next-table.rights i64 index right)
          (intern-flat-write!
            next-table.generated-symbol-handles
            InternSlotId
            index
            (intern-id-slot-empty))
          (set! next-table.len (+ index 1))
          (when
            (= next-table.owner intern-active-structural-owner)
            (unsafe
              (set!
                (deref (intern-active-core-mut-ptr)).active-structural-len
                (+ index 1))))
          (intern-structural-table-map-put-index! next-table index)
          (intern-structural-raw-for-index next-table.owner index))))))

(define (intern-structural-table-map-clear-index!
  [table : (&mut table InternStructuralTable)]
  [index : i64]) : unit
  (let
    [kind : i64 (cast (array-ref table.kinds index) : i64)]
    [left : i64 (array-ref table.lefts index)]
    [middle : i64 (array-ref table.middles index)]
    [right : i64 (array-ref table.rights index)]
    [slots-address : u64 (intern-i64-array-address table.map-slots)]
    [mask : i64 (- (array-length table.map-slots) 1)]
    [slot : i64
      (intern-structural-table-first-slot table kind left middle right)]
    [steps : i64 0]
    (while (!= (intern-active-i64-ref slots-address slot) (+ index 1))
      (when
        (> steps mask)
        (abort.compiler-abort
          "tl: compiler_intern.intern-structural-table-map-clear-index!: record missing from the structural map\n"))
      (+= steps 1)
      (set! slot (bit-and (+ slot 1) mask)))
    (intern-active-i64-set! slots-address slot 0)))

(define (intern-structural-table-reset!
  [cell : (&mut cell (__tl_dyn-array InternStructuralTable))]) : unit
  (let
    [table : (&mut cell InternStructuralTable) (&mut (array-ref cell 0))]
    [raws-len : i64 (array-length table.structural-cache-raws)]
    [fast-entries : i64 (shr (array-length table.pair-fast-cache) 2)]
    [by-record? : bool
      (<
        (* table.len 8)
        (+ (array-length table.map-slots) (+ raws-len fast-entries)))]
    [index : i64 0]
    (unless
      by-record?
      (while (< index (array-length table.map-slots))
        (set! (array-ref table.map-slots index) 0)
        (+= index 1))
      (set! index 0)
      (while (< index raws-len)
        (set! (array-ref table.structural-cache-raws index) 0)
        (+= index 1))
      (set! index 0)
      (while (< index fast-entries)
        (set! (array-ref table.pair-fast-cache (+ (shl index 2) 2)) 0)
        (+= index 1))
      (set! index 0))
    (while (< index table.len)
      (when
        by-record?
        (let
          [kind : i64 (cast (array-ref table.kinds index) : i64)]
          (intern-structural-table-map-clear-index! table index)
          (cond
            [(= kind (intern-structural-kind-pair))
              (let
                [left : i64 (array-ref table.lefts index)]
                [right : i64 (array-ref table.rights index)]
                (when
                  (> raws-len 0)
                  (set!
                    (array-ref
                      table.structural-cache-raws
                      (intern-structural-pair-cache-slot left right))
                    0)
                  (set!
                    (array-ref
                      table.structural-cache-raws
                      (intern-structural-pair-cache-secondary-slot left right))
                    0))
                (when
                  (> fast-entries 0)
                  (set!
                    (array-ref
                      table.pair-fast-cache
                      (+ (intern-structural-pair-fast-cache-base left right) 2))
                    0)))]
            [(= kind (intern-structural-kind-triple))
              (when
                (> raws-len 0)
                (set!
                  (array-ref
                    table.structural-cache-raws
                    (intern-structural-triple-cache-slot
                      (array-ref table.lefts index)
                      (array-ref table.middles index)
                      (array-ref table.rights index)))
                  0)
                (set!
                  (array-ref
                    table.structural-cache-raws
                    (intern-structural-triple-cache-secondary-slot
                      (array-ref table.lefts index)
                      (array-ref table.middles index)
                      (array-ref table.rights index)))
                  0))]
            [else unit])))
      (set! (array-ref table.rendered-names index) "")
      (set!
        (array-ref table.generated-symbol-handles index)
        (intern-id-slot-empty))
      (+= index 1))
    (set! table.owner (intern-structural-owner-allocate!))
    (set! table.len 0)
    unit))

(define (intern-structural-table-reset-to-floor!
  [cell : (&mut cell (__tl_dyn-array InternStructuralTable))]) : unit
  (let
    [grew-records? : bool (!= (array-ref cell 0).records-arena 0)]
    [grew-map? : bool (!= (array-ref cell 0).map-arena 0)]
    [grew-cache? : bool
      (!=
        (array-ref cell 0).cache-alloc-gen
        (array-ref cell 0).floor-cache-alloc-gen)]
    (intern-structural-table-reset! cell)
    (when
      (or grew-records? grew-map?)
      (let
        [owner : i64 (array-ref cell 0).owner]
        [floor-cache-gen : i64 (array-ref cell 0).floor-cache-alloc-gen]
        [saved-cache-gen : i64 (array-ref cell 0).cache-alloc-gen]
        [saved-raws : (__tl_dyn-array i64)
          (if grew-cache?
            (__tl_make-array i64 0)
            (owned_view.compiler-owned-reference-shared-view
              (& (array-ref cell 0).structural-cache-raws)))]
        [saved-fast : (__tl_dyn-array i64)
          (if grew-cache?
            (__tl_make-array i64 0)
            (owned_view.compiler-owned-reference-shared-view
              (& (array-ref cell 0).pair-fast-cache)))]
        (intern-structural-table-release-generations! cell)
        (set!
          (array-ref cell 0)
          (owned_view.compiler-owned-element-view cell 1))
        (set! (array-ref cell 0).owner owner)
        (set! (array-ref cell 0).floor-cache-alloc-gen floor-cache-gen)
        (set! (array-ref cell 0).structural-cache-raws saved-raws)
        (set! (array-ref cell 0).pair-fast-cache saved-fast)
        (set!
          (array-ref cell 0).cache-alloc-gen
          (if grew-cache?
            floor-cache-gen
            saved-cache-gen))
        (when
          grew-map?
          (for [i
            (iterator.range 0 (array-length (array-ref cell 0).map-slots))]
            (set! (array-ref (array-ref cell 0).map-slots i) 0)))
        (when
          grew-records?
          (for [i
            (iterator.range 0 (array-length (array-ref cell 0).rendered-names))]
            (set! (array-ref (array-ref cell 0).rendered-names i) "")))))
    (when
      (and grew-cache? (not (or grew-records? grew-map?)))
      (set! (array-ref cell 0).structural-cache-raws (__tl_make-array i64 0))
      (set! (array-ref cell 0).pair-fast-cache (__tl_make-array i64 0))
      (set!
        (array-ref cell 0).cache-alloc-gen
        (array-ref cell 0).floor-cache-alloc-gen))))

(define (intern-structural-session-reset!
  [table-cell : (&mut table-cell (__tl_dyn-array InternStructuralTable))]) : unit
  (intern-structural-table-reset! table-cell))

;; --- compile-profile interning instrumentation ---
(cfg
  (any compile-profile test)
  (counters.defslots
    intern-profile-activity
    78
    (intern-profile-hash-words-metric "intern.hash_words")
    (intern-profile-intern-metric "intern.intern_calls")
    (intern-profile-slice-metric "intern.slice_calls")
    (intern-profile-generated-metric "intern.generated_allocations")
    (intern-profile-render-metric "intern.render_calls")
    (intern-profile-lookup-metric "intern.lookup_calls")
    (intern-profile-source-bytes-metric "intern.source_bytes")
    (intern-profile-source-symbol-metric "intern.source_symbols")
    (intern-profile-source-symbol-bytes-metric "intern.source_symbol_bytes")
    (intern-profile-slice-bytes-metric "intern.slice_bytes")
    (intern-profile-slice-hit-metric "intern.slice_hits")
    (intern-profile-slice-miss-metric "intern.slice_misses")))

(cfg
  (any compile-profile test)
  (counters.defslots
    intern-profile-storage
    223
    (intern-profile-source-record-live-metric "intern.records.source_live")
    (intern-profile-source-record-capacity-metric
      "intern.records.source_capacity")
    (intern-profile-generated-record-live-metric
      "intern.records.generated_live")
    (intern-profile-generated-record-capacity-metric
      "intern.records.generated_capacity")
    (intern-profile-source-record-resize-metric "intern.records.source_resizes")
    (intern-profile-generated-record-resize-metric
      "intern.records.generated_resizes")
    (intern-profile-record-reserved-bytes-metric
      "intern.records.reserved_bytes")
    (intern-profile-source-map-live-metric "intern.source_map.live")
    (intern-profile-source-map-capacity-metric "intern.source_map.capacity")
    (intern-profile-source-map-probe-total-metric
      "intern.source_map.probes_total")
    (intern-profile-source-map-probe-max-metric "intern.source_map.probe_max")
    (intern-profile-source-map-resize-metric "intern.source_map.resizes")
    (intern-profile-source-map-reserved-bytes-metric
      "intern.source_map.reserved_bytes")
    (intern-profile-canonical-map-live-metric "intern.canonical_map.live")
    (intern-profile-canonical-map-capacity-metric
      "intern.canonical_map.capacity")
    (intern-profile-canonical-map-probe-total-metric
      "intern.canonical_map.probes_total")
    (intern-profile-canonical-map-probe-max-metric
      "intern.canonical_map.probe_max")
    (intern-profile-canonical-map-resize-metric "intern.canonical_map.resizes")
    (intern-profile-canonical-map-reserved-bytes-metric
      "intern.canonical_map.reserved_bytes")))

(cfg
  (any compile-profile test)
  (define (intern-profile-value [metrics-address : u64] [metric : i64]) : i64
    (if (= metrics-address (cast 0 : u64))
      0
      (intern-active-i64-ref metrics-address metric))))

(cfg
  (any compile-profile test)
  (define (intern-profile-set!
    [metrics-address : u64]
    [metric : i64]
    [value : i64]) : unit
    (unless
      (= metrics-address (cast 0 : u64))
      (intern-active-i64-set! metrics-address metric value))))

(cfg
  (any compile-profile test)
  (define (intern-profile-add!
    [metrics-address : u64]
    [metric : i64]
    [value : i64]) : unit
    (unless
      (= metrics-address (cast 0 : u64))
      (intern-active-i64-set!
        metrics-address
        metric
        (+ (intern-active-i64-ref metrics-address metric) value)))))

(cfg
  (any compile-profile test)
  (define (intern-profile-max!
    [metrics-address : u64]
    [metric : i64]
    [value : i64]) : unit
    (when
      (> value (intern-profile-value metrics-address metric))
      (intern-profile-set! metrics-address metric value))))

(cfg
  (any compile-profile test)
  (define (intern-profile-record-slot-bytes) : i64
    (+
      (comptime (size-of (type String)))
      (+
        (comptime (size-of (type bool)))
        (+
          (* 2 (comptime (size-of (type i32))))
          (+
            (* 4 (comptime (size-of (type InternSlotId))))
            (comptime (size-of (type u8)))))))))

(cfg
  (any compile-profile test)
  (define (intern-profile-map-reserved-bytes [capacity : i64]) : i64
    (*
      capacity
      (+
        (comptime (size-of (type InternSlotId)))
        (comptime (size-of (type i64)))))))

(cfg
  (any compile-profile test)
  (define (intern-profile-sync-storage! [core : (& core CompilerInternCore)]) : unit
    (let
      [metrics-address : u64 core.profile-metrics-address]
      (unless
        (= metrics-address (cast 0 : u64))
        (let
          [source-cap : i64 (array-length core.source-slots)]
          [gen-cap : i64
            (* core.generated-seg-count (intern-generated-segment-size))]
          [source-map-cap : i64 (array-length core.map-id-slots)]
          [canonical-map-cap : i64 (array-length core.gen-map-id-slots)]
          [canonical-bytes : i64
            (if (> canonical-map-cap 0)
              (+
                (intern-profile-map-reserved-bytes canonical-map-cap)
                (*
                  (*
                    core.generated-seg-count
                    (intern-generated-segment-canonical-words))
                  (comptime (size-of (type i64)))))
              0)]
          (intern-profile-set!
            metrics-address
            intern-profile-source-record-live-metric
            core.pool-count)
          (intern-profile-set!
            metrics-address
            intern-profile-source-record-capacity-metric
            source-cap)
          (intern-profile-set!
            metrics-address
            intern-profile-generated-record-live-metric
            (- (- (intern-capacity) 1) core.generated-next-id))
          (intern-profile-set!
            metrics-address
            intern-profile-generated-record-capacity-metric
            gen-cap)
          (intern-profile-set!
            metrics-address
            intern-profile-source-record-resize-metric
            core.source-resizes)
          (intern-profile-set!
            metrics-address
            intern-profile-generated-record-resize-metric
            core.generated-resizes)
          (intern-profile-set!
            metrics-address
            intern-profile-record-reserved-bytes-metric
            (* (+ source-cap gen-cap) (intern-profile-record-slot-bytes)))
          (intern-profile-set!
            metrics-address
            intern-profile-source-map-live-metric
            core.pool-count)
          (intern-profile-set!
            metrics-address
            intern-profile-source-map-capacity-metric
            source-map-cap)
          (intern-profile-set!
            metrics-address
            intern-profile-source-map-resize-metric
            core.map-resizes)
          (intern-profile-set!
            metrics-address
            intern-profile-source-map-reserved-bytes-metric
            (intern-profile-map-reserved-bytes source-map-cap))
          (intern-profile-set!
            metrics-address
            intern-profile-canonical-map-live-metric
            core.gen-map-live)
          (intern-profile-set!
            metrics-address
            intern-profile-canonical-map-capacity-metric
            canonical-map-cap)
          (intern-profile-set!
            metrics-address
            intern-profile-canonical-map-resize-metric
            core.gen-map-resizes)
          (intern-profile-set!
            metrics-address
            intern-profile-canonical-map-reserved-bytes-metric
            canonical-bytes))))))

(cfg
  (any compile-profile test)
  (define (intern-profile-reset! [metrics-address : u64]) : unit
    (for [metric
      (iterator.range
        intern-profile-hash-words-metric
        intern-profile-activity-end)]
      (intern-profile-set! metrics-address metric 0))
    (for [metric
      (iterator.range
        intern-profile-source-record-live-metric
        intern-profile-storage-end)]
      (intern-profile-set! metrics-address metric 0))))

(cfg
  (any compile-profile test)
  (define (intern-profile-note-source-record-live!
    [metrics-address : u64]
    [live : i64]) : unit
    (intern-profile-set!
      metrics-address
      intern-profile-source-record-live-metric
      live)
    (intern-profile-set!
      metrics-address
      intern-profile-source-map-live-metric
      live)))

(cfg
  (any compile-profile test)
  (define (intern-profile-note-generated-record-live!
    [metrics-address : u64]
    [live : i64]) : unit
    (intern-profile-set!
      metrics-address
      intern-profile-generated-record-live-metric
      live)))

(cfg
  (any compile-profile test)
  (define (intern-profile-note-source-map-probe!
    [metrics-address : u64]
    [depth : i64]) : unit
    (intern-profile-add!
      metrics-address
      intern-profile-source-map-probe-total-metric
      depth)
    (intern-profile-max!
      metrics-address
      intern-profile-source-map-probe-max-metric
      depth)))

(cfg
  (any compile-profile test)
  (define (intern-profile-note-canonical-map-probe!
    [metrics-address : u64]
    [depth : i64]) : unit
    (intern-profile-add!
      metrics-address
      intern-profile-canonical-map-probe-total-metric
      depth)
    (intern-profile-max!
      metrics-address
      intern-profile-canonical-map-probe-max-metric
      depth)))

(cfg
  (any compile-profile test)
  (define (intern-profile-note-canonical-map-insert! [metrics-address : u64]) : unit
    (intern-profile-add!
      metrics-address
      intern-profile-canonical-map-live-metric
      1)))

(cfg
  compile-profile
  (define (intern-profile-render-value [metrics-address : u64]) : i64
    (intern-profile-value metrics-address intern-profile-render-metric)))

(cfg
  (any compile-profile test)
  (define (intern-profile-note-intern [metrics-address : u64]) : unit
    (intern-profile-add! metrics-address intern-profile-intern-metric 1)))

(cfg
  (any compile-profile test)
  (define (intern-profile-note-generated [metrics-address : u64]) : unit
    (intern-profile-add! metrics-address intern-profile-generated-metric 1)))

(cfg
  (any compile-profile test)
  (define (intern-profile-note-source-bytes [metrics-address : u64] [len : i64]) : unit
    (intern-profile-add! metrics-address intern-profile-source-bytes-metric len)))

(cfg
  compile-profile
  (define (intern-profile-note-active-source-bytes [len : i64]) : unit
    (intern-profile-note-source-bytes
      (__tl-project-field
        (array-ref intern-active-core 0)
        profile-metrics-address)
      len)))

(cfg
  (any compile-profile test)
  (define (intern-profile-note-slice [metrics-address : u64] [len : i64]) : unit
    (intern-profile-add! metrics-address intern-profile-slice-metric 1)
    (intern-profile-add! metrics-address intern-profile-slice-bytes-metric len)))

(cfg
  (any compile-profile test)
  (define (intern-profile-note-lookup [metrics-address : u64]) : unit
    (intern-profile-add! metrics-address intern-profile-lookup-metric 1)))

;; --- Hashing & string copy primitives ---
(cfg
  compile-profile
  (define (intern-hash-words-with-profile
    [metrics-address : u64]
    [src : (Ptr u8)]
    [start : i64]
    [len : i64]) : i64
    (let
      [h : i64 (+ 5381 len)]
      [i : i64 0]
      [words : i64 (- len 7)]
      (intern-profile-add!
        metrics-address
        intern-profile-hash-words-metric
        (+
          (/ len 8)
          (if (= (% len 8) 0)
            0
            1)))
      (while (< i words)
        (set!
          h
          (*
            (bit-xor
              h
              (unsafe
                (ptr-read (ptr-cast (ptr-offset src (+ start i)) : (Ptr i64)))))
            -7046029254386353131))
        (+= i 8))
      (let
        [tail : i64 0]
        (while (< i len)
          (set!
            tail
            (+
              (* tail 256)
              (cast
                (unsafe
                  (ptr-read (ptr-offset src (+ start i))))
                : i64)))
          (+= i 1))
        (set! h (* (bit-xor h tail) -7046029254386353131))
        (bit-xor h (cast (shr (cast h : u64) 29) : i64))))))

(define (intern-hash-words [src : (Ptr u8)] [start : i64] [len : i64]) : i64
  (cfg
    compile-profile
    (intern-hash-words-with-profile
      (__tl-project-field
        (array-ref intern-active-core 0)
        profile-metrics-address)
      src
      start
      len)
    (let
      [base : (Ptr u8)
        (unsafe
          (ptr-offset src start))]
      [h : i64 (+ 5381 len)]
      [i : i64 0]
      [words : i64 (- len 7)]
      (while (< i words)
        (set!
          h
          (*
            (bit-xor
              h
              (unsafe
                (ptr-read (ptr-cast (ptr-offset base i) : (Ptr i64)))))
            -7046029254386353131))
        (+= i 8))
      (let
        [tail : i64 0]
        (while (< i len)
          (set!
            tail
            (+
              (* tail 256)
              (cast
                (unsafe
                  (ptr-read (ptr-offset base i)))
                : i64)))
          (+= i 1))
        (set! h (* (bit-xor h tail) -7046029254386353131))
        (bit-xor h (cast (shr (cast h : u64) 29) : i64))))))

(define (intern-hash [s : (& s str)]) : i64
  (intern-hash-words
    (unsafe
      (string-data s))
    0
    (string.string-length s)))

(define (intern-hash-slice [s : (& s str)] [start : i64] [len : i64]) : i64
  (intern-hash-words
    (unsafe
      (string-data s))
    start
    len))

(define (intern-core-hash [core : (& core CompilerInternCore)] [s : (& s str)]) : i64
  (cfg
    compile-profile
    (intern-hash-words-with-profile
      core.profile-metrics-address
      (unsafe
        (string-data s))
      0
      (string.string-length s))
    (let
      [_unused : i64 core.pool-count]
      (intern-hash s))))

(define (intern-core-hash-slice
  [core : (& core CompilerInternCore)]
  [s : (& s str)]
  [start : i64]
  [len : i64]) : i64
  (cfg
    compile-profile
    (intern-hash-words-with-profile
      core.profile-metrics-address
      (unsafe
        (string-data s))
      start
      len)
    (let
      [_unused : i64 core.pool-count]
      (intern-hash-slice s start len))))

(define (intern-bucket [hash : i64] [capacity : i64]) : i64
  (bit-and hash (- capacity 1)))

(define (intern-substring [text : (& text str)] [start : i64] [len : i64]) : String
  (let
    [buf : (__tl_dyn-array u8) (__tl_make-array u8 len)]
    [src : (Ptr u8)
      (unsafe
        (ptr-offset (string-data text) start))]
    [dst : (MutPtr u8)
      (unsafe
        (__tl_array-data buf))]
    [words : i64 (shr len 3)]
    [sw : (Ptr i64)
      (unsafe
        (ptr-cast src : (Ptr i64)))]
    [dw : (MutPtr i64)
      (unsafe
        (ptr-cast dst : (MutPtr i64)))]
    [i : i64 0]
    (while (< i words)
      (unsafe
        (ptr-write! (ptr-offset dw i) (ptr-read (ptr-offset sw i))))
      (+= i 1))
    (set! i (shl words 3))
    (while (< i len)
      (unsafe
        (ptr-write! (ptr-offset dst i) (ptr-read (ptr-offset src i))))
      (+= i 1))
    (unsafe
      (string-from-bytes (ptr-cast dst : (Ptr u8)) len))))

(define (intern-core-persistent-substring
  [core : (& core CompilerInternCore)]
  [text : (& text str)]
  [start : i64]
  [len : i64]) : String
  (in-arena
    (unsafe
      (arena.from-raw-handle core.persistent-arena))
    (intern-substring text start len)))

(define (intern-core-persistent-copy
  [core : (& core CompilerInternCore)]
  [text : (& text str)]) : String
  (intern-core-persistent-substring
    core
    text
    0
    (intern-private-string-length text)))

(define (intern-persistent-substring
  [text : (& text str)]
  [start : i64]
  [len : i64]) : String
  (intern-core-persistent-substring
    (& (array-ref intern-active-core 0))
    text
    start
    len))

(define (intern-persistent-copy [text : (& text str)]) : String
  (intern-core-persistent-copy (& (array-ref intern-active-core 0)) text))

(define (intern-persistent-copy-in-arena [arena-handle : i64] [text : String]) : String
  (if (= (tl_arena_current) arena-handle)
    text
    (in-arena
      (unsafe
        (arena.from-raw-handle arena-handle))
      (intern-substring text 0 (string.string-length text)))))

(define (intern-string-slice-eq?
  [name : (& name str)]
  [text : (& text str)]
  [start : i64]
  [len : i64]) : bool
  (if (= (string.string-length name) len)
    (unsafe
      (let
        [np : (Ptr u8) (string-data name)]
        [tp : (Ptr u8) (ptr-offset (string-data text) start)]
        [words : i64 (shr len 3)]
        [nw : (Ptr i64) (ptr-cast np : (Ptr i64))]
        [tw : (Ptr i64) (ptr-cast tp : (Ptr i64))]
        [i : i64 0]
        (while (< i words)
          (unless
            (= (ptr-read (ptr-offset nw i)) (ptr-read (ptr-offset tw i)))
            (return false))
          (+= i 1))
        (let
          [j : i64 (shl words 3)]
          (while (< j len)
            (unless
              (= (ptr-read (ptr-offset np j)) (ptr-read (ptr-offset tp j)))
              (return false))
            (+= j 1))
          true)))
    false))

(define (intern-private-last-slash [name : (& name str)]) : i64
  (let
    [n : i64 (intern-private-string-length name)]
    [slash : i64 -1]
    (for [i (iterator.range 0 n)]
      (when (= (intern-private-string-ref name i) '/') (set! slash i)))
    slash))

(define (intern-private-first-dot [name : (& name str)]) : i64
  (let
    [i : i64 0]
    [n : i64 (intern-private-string-length name)]
    [dot : i64 -1]
    (while (and (< i n) (< dot 0))
      (when (= (intern-private-string-ref name i) '.') (set! dot i))
      (+= i 1))
    dot))

;; --- Lazy flat source arrays, generated segments & lane access ---
(define (intern-generated-segment-new) : InternGeneratedSegment
  (let
    [sz : i64 (intern-generated-segment-size)]
    (InternGeneratedSegment
      (__tl_make-array String sz)
      (__tl_make-array bool sz)
      (__tl_make-array i32 sz)
      (__tl_make-array i32 sz)
      (__tl_make-array InternSlotId sz)
      (__tl_make-array InternSlotId sz)
      (__tl_make-array InternSlotId sz)
      (__tl_make-array InternSlotId sz)
      (__tl_make-array u8 sz)
      (__tl_make-array i64 (intern-generated-segment-canonical-words)))))

(define (intern-core-snapshot-floor-source!
  [core-ptr : (MutPtr CompilerInternCore)]) : unit
  (unsafe
    (set!
      (deref core-ptr).floor-source-arrays
      (InternSourceArrays
        (deref core-ptr).source-slots
        (deref core-ptr).source-qualified-slots
        (deref core-ptr).source-last-slash-slots
        (deref core-ptr).source-first-dot-slots
        (deref core-ptr).source-leading-dot-id-slots
        (deref core-ptr).source-dotted-prefix-id-slots
        (deref core-ptr).source-module-id-slots
        (deref core-ptr).source-base-id-slots
        (deref core-ptr).source-macro-prefix-class-slots))))

(define (intern-core-grow-source! [core : (&mut core CompilerInternCore)]) : unit
  (let
    [old-cap : i64 (array-length core.source-slots)]
    [new-cap : i64
      (if (= old-cap 0)
        (intern-source-initial-capacity)
        (let
          [doubled : i64 (* old-cap 2)]
          (if (> doubled (intern-capacity))
            (intern-capacity)
            doubled)))]
    [count : i64 core.pool-count]
    (when
      (and
        (> core.persistent-arena-floor-mark 0)
        (= core.source-alloc-gen core.floor-source-alloc-gen))
      (intern-core-snapshot-floor-source!
        (unsafe
          (ptr-read
            (ptr-cast (ptr-addr-of core) : (Ptr (MutPtr CompilerInternCore)))))))
    (in-arena
      (unsafe
        (arena.from-raw-handle core.persistent-arena))
      (let
        [next-slots : (__tl_dyn-array String) (__tl_make-array String new-cap)]
        [next-qualified : (__tl_dyn-array bool) (__tl_make-array bool new-cap)]
        [next-last-slash : (__tl_dyn-array i32) (__tl_make-array i32 new-cap)]
        [next-first-dot : (__tl_dyn-array i32) (__tl_make-array i32 new-cap)]
        [next-leading-dot : (__tl_dyn-array InternSlotId)
          (__tl_make-array InternSlotId new-cap)]
        [next-dotted-prefix : (__tl_dyn-array InternSlotId)
          (__tl_make-array InternSlotId new-cap)]
        [next-module : (__tl_dyn-array InternSlotId)
          (__tl_make-array InternSlotId new-cap)]
        [next-base : (__tl_dyn-array InternSlotId)
          (__tl_make-array InternSlotId new-cap)]
        [next-macro-class : (__tl_dyn-array u8) (__tl_make-array u8 new-cap)]
        (when
          (> count 0)
          (intern-structural-copy-array!
            core.source-slots
            next-slots
            (* count (comptime (size-of (type String)))))
          (intern-structural-copy-array!
            core.source-qualified-slots
            next-qualified
            (* count (comptime (size-of (type bool)))))
          (intern-structural-copy-array!
            core.source-last-slash-slots
            next-last-slash
            (* count (comptime (size-of (type i32)))))
          (intern-structural-copy-array!
            core.source-first-dot-slots
            next-first-dot
            (* count (comptime (size-of (type i32)))))
          (intern-structural-copy-array!
            core.source-leading-dot-id-slots
            next-leading-dot
            (* count (comptime (size-of (type InternSlotId)))))
          (intern-structural-copy-array!
            core.source-dotted-prefix-id-slots
            next-dotted-prefix
            (* count (comptime (size-of (type InternSlotId)))))
          (intern-structural-copy-array!
            core.source-module-id-slots
            next-module
            (* count (comptime (size-of (type InternSlotId)))))
          (intern-structural-copy-array!
            core.source-base-id-slots
            next-base
            (* count (comptime (size-of (type InternSlotId)))))
          (intern-structural-copy-array!
            core.source-macro-prefix-class-slots
            next-macro-class
            count))
        (set! core.source-slots next-slots)
        (set! core.source-qualified-slots next-qualified)
        (set! core.source-last-slash-slots next-last-slash)
        (set! core.source-first-dot-slots next-first-dot)
        (set! core.source-leading-dot-id-slots next-leading-dot)
        (set! core.source-dotted-prefix-id-slots next-dotted-prefix)
        (set! core.source-module-id-slots next-module)
        (set! core.source-base-id-slots next-base)
        (set! core.source-macro-prefix-class-slots next-macro-class)))
    (+= core.source-alloc-gen 1)
    (when (> old-cap 0) (+= core.source-resizes 1))
    (cfg (any compile-profile test) (intern-profile-sync-storage! core))))

(define (intern-core-ensure-generated-segment!
  [core : (&mut core CompilerInternCore)]
  [id : i64]) : unit
  (let
    [gen-idx : i64 (- (- (intern-capacity) 1) id)]
    [seg-idx : i64 (shr gen-idx (intern-generated-segment-shift))]
    (when
      (>= seg-idx core.generated-seg-count)
      (in-arena
        (unsafe
          (arena.from-raw-handle core.persistent-arena))
        (when
          (= (array-length core.generated-segments) 0)
          (set!
            core.generated-segments
            (__tl_make-array
              InternGeneratedSegment
              (intern-generated-segment-dir-capacity))))
        (while (<= core.generated-seg-count seg-idx)
          (let
            [next-idx : i64 core.generated-seg-count]
            (set!
              (array-ref core.generated-segments next-idx)
              (intern-generated-segment-new))
            (set! core.generated-seg-count (+ next-idx 1))
            (when (> next-idx 0) (+= core.generated-resizes 1)))))
      (cfg (any compile-profile test) (intern-profile-sync-storage! core)))))

(define (intern-core-source-str-unchecked
  [core : (& core CompilerInternCore)]
  [id : i64]) : String
  (unsafe
    (ptr-read
      (ptr-offset
        (ptr-cast (__tl_array-data core.source-slots) : (Ptr String))
        id))))

(define (intern-core-generated-str-unchecked
  [core : (& core CompilerInternCore)]
  [id : i64]) : String
  (let
    [gen-idx : i64 (- (- (intern-capacity) 1) id)]
    [seg : (& core InternGeneratedSegment)
      (&
        (array-ref
          core.generated-segments
          (shr gen-idx (intern-generated-segment-shift))))]
    [off : i64 (bit-and gen-idx (intern-generated-segment-mask))]
    (unsafe
      (ptr-read
        (ptr-offset (ptr-cast (__tl_array-data seg.slots) : (Ptr String)) off)))))

(define (intern-core-str-generated
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : String
  (if (and
    (>
      id
      (unsafe
        (deref core-ptr).generated-next-id))
    (< id (intern-capacity)))
    (let
      [gen-idx : i64 (- (- (intern-capacity) 1) id)]
      (unsafe
        (let
          [seg : (Ptr InternGeneratedSegment)
            (ptr-offset
              (ptr-cast
                (__tl_array-data (deref core-ptr).generated-segments)
                : (Ptr InternGeneratedSegment))
              (shr gen-idx (intern-generated-segment-shift)))]
          (ptr-read
            (ptr-offset
              (ptr-cast (__tl_array-data (deref seg).slots) : (Ptr String))
              (bit-and gen-idx (intern-generated-segment-mask)))))))
    ""))

(define (intern-core-str-at [core-ptr : (Ptr CompilerInternCore)] [id : i64]) : String
  (if (<
    (cast id : u64)
    (cast
      (unsafe
        (deref core-ptr).pool-count)
      : u64))
    (intern-source-fast-read core-ptr source-slots String id)
    (intern-core-str-generated core-ptr id)))

(define (intern-core-qualified-generated?
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : bool
  (intern-generated-slot-at core-ptr id qualified-slots false))

(define (intern-core-qualified?
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : bool
  (if (<
    (cast id : u64)
    (cast
      (unsafe
        (deref core-ptr).pool-count)
      : u64))
    (intern-source-fast-read core-ptr source-qualified-slots bool id)
    (intern-core-qualified-generated? core-ptr id)))

(define (intern-core-last-slash-generated
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : i64
  (cast
    (intern-generated-slot-at core-ptr id last-slash-slots (cast -1 : i32))
    : i64))

(define (intern-core-last-slash
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : i64
  (if (<
    (cast id : u64)
    (cast
      (unsafe
        (deref core-ptr).pool-count)
      : u64))
    (cast
      (intern-source-fast-read core-ptr source-last-slash-slots i32 id)
      : i64)
    (intern-core-last-slash-generated core-ptr id)))

(define (intern-core-first-dot-generated
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : i64
  (cast
    (intern-generated-slot-at core-ptr id first-dot-slots (cast -1 : i32))
    : i64))

(define (intern-core-first-dot [core-ptr : (Ptr CompilerInternCore)] [id : i64]) : i64
  (if (<
    (cast id : u64)
    (cast
      (unsafe
        (deref core-ptr).pool-count)
      : u64))
    (cast
      (intern-source-fast-read core-ptr source-first-dot-slots i32 id)
      : i64)
    (intern-core-first-dot-generated core-ptr id)))

(define (intern-core-dotted-generated?
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : bool
  (>=
    (intern-generated-slot-at core-ptr id first-dot-slots (cast -1 : i32))
    (cast 0 : i32)))

(define (intern-core-leading-dot-id-generated
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : i64
  (intern-id-slot-decode
    (intern-generated-slot-at
      core-ptr
      id
      leading-dot-id-slots
      (intern-id-slot-empty))))

(define (intern-core-leading-dot-id
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : i64
  (if (<
    (cast id : u64)
    (cast
      (unsafe
        (deref core-ptr).pool-count)
      : u64))
    (intern-source-fast-slot-id core-ptr source-leading-dot-id-slots id)
    (intern-core-leading-dot-id-generated core-ptr id)))

(define (intern-core-dotted-prefix-id-generated
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : i64
  (intern-id-slot-decode
    (intern-generated-slot-at
      core-ptr
      id
      dotted-prefix-id-slots
      (intern-id-slot-empty))))

(define (intern-core-dotted-prefix-id
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : i64
  (if (<
    (cast id : u64)
    (cast
      (unsafe
        (deref core-ptr).pool-count)
      : u64))
    (intern-source-fast-slot-id core-ptr source-dotted-prefix-id-slots id)
    (intern-core-dotted-prefix-id-generated core-ptr id)))

(define (intern-core-module-id-generated
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : i64
  (intern-id-slot-decode
    (intern-generated-slot-at
      core-ptr
      id
      module-id-slots
      (intern-id-slot-empty))))

(define (intern-core-module-id [core-ptr : (Ptr CompilerInternCore)] [id : i64]) : i64
  (if (<
    (cast id : u64)
    (cast
      (unsafe
        (deref core-ptr).pool-count)
      : u64))
    (intern-source-fast-slot-id core-ptr source-module-id-slots id)
    (intern-core-module-id-generated core-ptr id)))

(define (intern-core-base-id-generated
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : i64
  (intern-id-slot-decode
    (intern-generated-slot-at core-ptr id base-id-slots (intern-id-slot-empty))))

(define (intern-core-base-id [core-ptr : (Ptr CompilerInternCore)] [id : i64]) : i64
  (if (<
    (cast id : u64)
    (cast
      (unsafe
        (deref core-ptr).pool-count)
      : u64))
    (intern-source-fast-slot-id core-ptr source-base-id-slots id)
    (intern-core-base-id-generated core-ptr id)))

(define (intern-core-macro-prefix-class-generated
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : u8
  (intern-generated-slot-at core-ptr id macro-prefix-class-slots (cast 0 : u8)))

(define (intern-core-macro-prefix-class
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : u8
  (if (<
    (cast id : u64)
    (cast
      (unsafe
        (deref core-ptr).pool-count)
      : u64))
    (intern-source-fast-read core-ptr source-macro-prefix-class-slots u8 id)
    (intern-core-macro-prefix-class-generated core-ptr id)))

(define (intern-core-dotted-tail-id-slow
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : i64
  (let
    [base-id : i64
      (if (intern-core-qualified? core-ptr id)
        (intern-core-base-id core-ptr id)
        id)]
    (if (< (intern-core-first-dot core-ptr base-id) 0)
      -1
      (let
        [tail-id : i64 (intern-core-base-id core-ptr base-id)]
        (if (= tail-id base-id)
          -1
          tail-id)))))

(define (intern-core-dotted-tail-id
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : i64
  (if (<
    (cast id : u64)
    (cast
      (unsafe
        (deref core-ptr).pool-count)
      : u64))
    (let
      [base-id : i64
        (if (intern-source-fast-read core-ptr source-qualified-slots bool id)
          (intern-source-fast-slot-id core-ptr source-base-id-slots id)
          id)]
      (if (<
        (intern-source-fast-read core-ptr source-first-dot-slots i32 base-id)
        (cast 0 : i32))
        -1
        (let
          [tail-id : i64
            (intern-source-fast-slot-id core-ptr source-base-id-slots base-id)]
          (if (= tail-id base-id)
            -1
            tail-id))))
    (intern-core-dotted-tail-id-slow core-ptr id)))

(define (intern-core-dotted-final-id
  [core-ptr : (Ptr CompilerInternCore)]
  [id : i64]) : i64
  (let
    [current : i64
      (if (intern-core-qualified? core-ptr id)
        (intern-core-base-id core-ptr id)
        id)]
    [done : bool false]
    (while (not done)
      (let
        [tail-id : i64 (intern-core-dotted-tail-id core-ptr current)]
        (if (< tail-id 0)
          (set! done true)
          (set! current tail-id))))
    current))

(define (intern-core-generated-id-active?
  [core : (& core CompilerInternCore)]
  [id : i64]) : bool
  (and
    (>= id core.pool-count)
    (> id core.generated-next-id)
    (< id (intern-capacity))))

(define (intern-core-generated-canonical-mark!
  [core : (&mut core CompilerInternCore)]
  [id : i64]) : unit
  (let
    [gen-idx : i64 (- (- (intern-capacity) 1) id)]
    [seg : (&mut core InternGeneratedSegment)
      (&mut
        (array-ref
          core.generated-segments
          (shr gen-idx (intern-generated-segment-shift))))]
    [off : i64 (bit-and gen-idx (intern-generated-segment-mask))]
    [word-idx : i64 (shr off 6)]
    (set!
      (array-ref seg.canonical-words word-idx)
      (bit-or (array-ref seg.canonical-words word-idx) (shl 1 (bit-and off 63))))))

(define (intern-core-generated-canonical-id-at?
  [core : (& core CompilerInternCore)]
  [id : i64]) : bool
  (if (not (intern-renderable-id? id))
    false
    (let
      [gen-idx : i64 (- (- (intern-capacity) 1) id)]
      [seg-idx : i64 (shr gen-idx (intern-generated-segment-shift))]
      (if (>= seg-idx core.generated-seg-count)
        false
        (let
          [off : i64 (bit-and gen-idx (intern-generated-segment-mask))]
          (!=
            (bit-and
              (array-ref
                (array-ref core.generated-segments seg-idx).canonical-words
                (shr off 6))
              (shl 1 (bit-and off 63)))
            0))))))

;; --- Dirty log & growable open-addressing hash maps ---
(define (intern-map-dirty-note-single!
  [log : (&mut log (__tl_dyn-array i32))]
  [slot : i64]) : unit
  (when
    (> (array-length log) 0)
    (let
      [dirty-count : i64 (cast (array-ref log 0) : i64)]
      (if (< dirty-count (intern-map-dirty-limit))
        (begin
          (set! (array-ref log (+ dirty-count 1)) (cast slot : i32))
          (set! (array-ref log 0) (cast (+ dirty-count 1) : i32)))
        (set! (array-ref log 0) (cast (+ (intern-map-dirty-limit) 1) : i32))))))

(define (intern-map-clear-slots!
  [slots : (&mut slots (__tl_dyn-array InternSlotId))]
  [log : (&mut log (__tl_dyn-array i32))]) : unit
  (let
    [capacity : i64 (array-length slots)]
    (when
      (> capacity 0)
      (let
        [use-dirty? : bool
          (and
            (> capacity (intern-source-map-initial-capacity))
            (> (array-length log) 0)
            (<= (cast (array-ref log 0) : i64) (intern-map-dirty-limit)))]
        (if use-dirty?
          (let
            [dirty-count : i64 (cast (array-ref log 0) : i64)]
            [i : i64 0]
            (while (< i dirty-count)
              (set!
                (array-ref slots (cast (array-ref log (+ i 1)) : i64))
                (intern-id-slot-empty))
              (+= i 1)))
          (let
            [i : i64 0]
            (while (< i capacity)
              (set! (array-ref slots i) (intern-id-slot-empty))
              (+= i 1))))
        (when (> (array-length log) 0) (set! (array-ref log 0) (cast 0 : i32)))))))

(define (intern-core-ensure-source-map! [core : (&mut core CompilerInternCore)]) : unit
  (when
    (= (array-length core.map-id-slots) 0)
    (let
      [cap : i64 (intern-source-map-initial-capacity)]
      (in-arena
        (unsafe
          (arena.from-raw-handle core.persistent-arena))
        (set! core.map-id-slots (__tl_make-array InternSlotId cap))
        (set! core.map-hash-slots (__tl_make-array i64 cap)))
      (+= core.map-alloc-gen 1)
      (cfg (any compile-profile test) (intern-profile-sync-storage! core)))))

(define (intern-core-snapshot-floor-map!
  [core-ptr : (MutPtr CompilerInternCore)]) : unit
  (unsafe
    (set! (deref core-ptr).floor-map-id-slots (deref core-ptr).map-id-slots)
    (set! (deref core-ptr).floor-map-hash-slots (deref core-ptr).map-hash-slots)))

(define (intern-core-grow-source-map! [core : (&mut core CompilerInternCore)]) : unit
  (let
    [old-cap : i64 (array-length core.map-id-slots)]
    [new-cap : i64
      (let
        [doubled : i64 (* old-cap 2)]
        (if (> doubled (intern-capacity))
          (intern-capacity)
          doubled))]
    (when
      (> new-cap old-cap)
      (when
        (and
          (> core.persistent-arena-floor-mark 0)
          (= core.map-alloc-gen core.floor-map-alloc-gen))
        (intern-core-snapshot-floor-map!
          (unsafe
            (ptr-read
              (ptr-cast (ptr-addr-of core) : (Ptr (MutPtr CompilerInternCore)))))))
      (let
        [next-ids : (__tl_dyn-array InternSlotId)
          (in-arena
            (unsafe
              (arena.from-raw-handle core.persistent-arena))
            (__tl_make-array InternSlotId new-cap))]
        [next-hashes : (__tl_dyn-array i64)
          (in-arena
            (unsafe
              (arena.from-raw-handle core.persistent-arena))
            (__tl_make-array i64 new-cap))]
        [new-mask : i64 (- new-cap 1)]
        (when
          (and
            (> new-cap (intern-source-map-initial-capacity))
            (= (array-length core.map-dirty-log) 0))
          (in-arena
            (unsafe
              (arena.from-raw-handle core.persistent-arena))
            (set!
              core.map-dirty-log
              (__tl_make-array i32 (+ (intern-map-dirty-limit) 1))))
          (+= core.map-dirty-alloc-gen 1))
        (when
          (> (array-length core.map-dirty-log) 0)
          (set! (array-ref core.map-dirty-log 0) (cast 0 : i32)))
        (let
          [old-ids : (Ptr u32)
            (unsafe
              (ptr-cast (__tl_array-data core.map-id-slots) : (Ptr u32)))]
          [old-hashes : (Ptr i64)
            (unsafe
              (ptr-cast (__tl_array-data core.map-hash-slots) : (Ptr i64)))]
          [new-ids : (MutPtr u32)
            (unsafe
              (ptr-cast (__tl_array-data next-ids) : (MutPtr u32)))]
          [new-hashes : (MutPtr i64)
            (unsafe
              (ptr-cast (__tl_array-data next-hashes) : (MutPtr i64)))]
          [dirty-limit : i64 (intern-map-dirty-limit)]
          [dirty-count : i64 0]
          [dirty-ptr : (MutPtr i32)
            (unsafe
              (ptr-cast (__tl_array-data core.map-dirty-log) : (MutPtr i32)))]
          [has-dirty? : bool (> (array-length core.map-dirty-log) 0)]
          [i : i64 0]
          (while (< i old-cap)
            (let
              [stored : u32
                (unsafe
                  (ptr-read (ptr-offset old-ids i)))]
              (unless
                (= stored (cast 0 : u32))
                (let
                  [h : i64
                    (unsafe
                      (ptr-read (ptr-offset old-hashes i)))]
                  [slot : i64 (bit-and h new-mask)]
                  (while (!=
                    (unsafe
                      (ptr-read (ptr-offset new-ids slot)))
                    (cast 0 : u32))
                    (set! slot (bit-and (+ slot 1) new-mask)))
                  (when
                    has-dirty?
                    (if (< dirty-count dirty-limit)
                      (begin
                        (unsafe
                          (ptr-write!
                            (ptr-offset dirty-ptr (+ dirty-count 1))
                            (cast slot : i32)))
                        (+= dirty-count 1))
                      (set! dirty-count (+ dirty-limit 1))))
                  (unsafe
                    (ptr-write! (ptr-offset new-ids slot) stored)
                    (ptr-write! (ptr-offset new-hashes slot) h)))))
            (+= i 1))
          (when
            has-dirty?
            (unsafe
              (ptr-write! dirty-ptr (cast dirty-count : i32)))))
        (set! core.map-id-slots next-ids)
        (set! core.map-hash-slots next-hashes)
        (+= core.map-alloc-gen 1)
        (+= core.map-resizes 1)
        (cfg (any compile-profile test) (intern-profile-sync-storage! core))))))

(define (intern-core-ensure-gen-map! [core : (&mut core CompilerInternCore)]) : unit
  (when
    (= (array-length core.gen-map-id-slots) 0)
    (let
      [cap : i64 (intern-canonical-map-initial-capacity)]
      (in-arena
        (unsafe
          (arena.from-raw-handle core.persistent-arena))
        (set! core.gen-map-id-slots (__tl_make-array InternSlotId cap))
        (set! core.gen-map-hash-slots (__tl_make-array i64 cap)))
      (+= core.gen-map-alloc-gen 1)
      (cfg (any compile-profile test) (intern-profile-sync-storage! core)))))

(define (intern-core-grow-gen-map! [core : (&mut core CompilerInternCore)]) : unit
  (let
    [old-cap : i64 (array-length core.gen-map-id-slots)]
    [new-cap : i64
      (let
        [doubled : i64 (* old-cap 2)]
        (if (> doubled (intern-capacity))
          (intern-capacity)
          doubled))]
    (when
      (> new-cap old-cap)
      (let
        [next-ids : (__tl_dyn-array InternSlotId)
          (in-arena
            (unsafe
              (arena.from-raw-handle core.persistent-arena))
            (__tl_make-array InternSlotId new-cap))]
        [next-hashes : (__tl_dyn-array i64)
          (in-arena
            (unsafe
              (arena.from-raw-handle core.persistent-arena))
            (__tl_make-array i64 new-cap))]
        [new-mask : i64 (- new-cap 1)]
        (when
          (and
            (> new-cap (intern-source-map-initial-capacity))
            (= (array-length core.gen-map-dirty-log) 0))
          (in-arena
            (unsafe
              (arena.from-raw-handle core.persistent-arena))
            (set!
              core.gen-map-dirty-log
              (__tl_make-array i32 (+ (intern-map-dirty-limit) 1))))
          (+= core.gen-map-dirty-alloc-gen 1))
        (when
          (> (array-length core.gen-map-dirty-log) 0)
          (set! (array-ref core.gen-map-dirty-log 0) (cast 0 : i32)))
        (let
          [i : i64 0]
          (while (< i old-cap)
            (let
              [stored : InternSlotId (array-ref core.gen-map-id-slots i)]
              (unless
                (intern-id-slot-empty? stored)
                (let
                  [h : i64 (array-ref core.gen-map-hash-slots i)]
                  [slot : i64 (bit-and h new-mask)]
                  (while (not (intern-id-slot-empty? (array-ref next-ids slot)))
                    (set! slot (bit-and (+ slot 1) new-mask)))
                  (intern-map-dirty-note-single!
                    (&mut core.gen-map-dirty-log)
                    slot)
                  (set! (array-ref next-ids slot) stored)
                  (set! (array-ref next-hashes slot) h))))
            (+= i 1)))
        (set! core.gen-map-id-slots next-ids)
        (set! core.gen-map-hash-slots next-hashes)
        (+= core.gen-map-alloc-gen 1)
        (+= core.gen-map-resizes 1)
        (cfg (any compile-profile test) (intern-profile-sync-storage! core))))))

(define (intern-core-source-map-insert-existing!
  [core : (&mut core CompilerInternCore)]
  [id : i64]) : unit
  (when
    (= (array-length core.map-id-slots) 0)
    (intern-core-ensure-source-map! core))
  (let
    [cap : i64 (array-length core.map-id-slots)]
    (when
      (and (< cap (intern-capacity)) (>= (* (+ id 1) 2) cap))
      (intern-core-grow-source-map! core)))
  (let
    [name : String (intern-core-source-str-unchecked core id)]
    [hash : i64 (intern-core-hash core (& name))]
    [capacity : i64 (array-length core.map-id-slots)]
    [mask : i64 (- capacity 1)]
    [slot : i64 (bit-and hash mask)]
    [steps : i64 0]
    (while (< steps capacity)
      (if (intern-id-slot-empty? (array-ref core.map-id-slots slot))
        (begin
          (intern-map-dirty-note-single! (&mut core.map-dirty-log) slot)
          (set! (array-ref core.map-id-slots slot) (intern-id-slot-encode id))
          (set! (array-ref core.map-hash-slots slot) hash)
          (return unit))
        (begin
          (set! slot (bit-and (+ slot 1) mask))
          (+= steps 1))))))

(define (intern-core-source-map-rebuild-prefix!
  [core : (&mut core CompilerInternCore)]
  [count : i64]) : unit
  (let
    [i : i64 0]
    (while (< i count)
      (intern-core-source-map-insert-existing! core i)
      (+= i 1))))

(define (intern-core-maps-clear! [core : (&mut core CompilerInternCore)]) : unit
  (intern-map-clear-slots! (&mut core.map-id-slots) (&mut core.map-dirty-log))
  (intern-map-clear-slots!
    (&mut core.gen-map-id-slots)
    (&mut core.gen-map-dirty-log))
  (set! core.gen-map-live 0)
  (let
    [s : i64 0]
    (while (< s core.generated-seg-count)
      (let
        [seg : (&mut core InternGeneratedSegment)
          (&mut (array-ref core.generated-segments s))]
        [w : i64 0]
        (while (< w (intern-generated-segment-canonical-words))
          (set! (array-ref seg.canonical-words w) 0)
          (+= w 1)))
      (+= s 1))))

;; --- Core reset & persistent arena lifecycle ---
(define (intern-core-reset! [core : (&mut core CompilerInternCore)]) : unit
  (let
    [active? : bool (intern-core-active? core)]
    (set! core.pool-count 0)
    (set! core.name-cache-ready false)
    (set! core.generated-next-id (- (intern-capacity) 1))
    (intern-core-maps-clear! core)
    (intern-structural-session-reset! (&mut core.structural-table-cell))
    (when active? (intern-core-sync-active-structural! core))
    (let
      [next-gen : i64 (intern-generation-allocate!)]
      (set! core.reset-generation next-gen)
      (set! (array-ref core.reset-generation-cell 0) next-gen))
    (set! core.map-ready true)
    (cfg (any compile-profile test) (intern-profile-sync-storage! core))
    (intern-expansion-reset!)))

(define (intern-core-reset-to!
  [core : (&mut core CompilerInternCore)]
  [mark : i64]) : unit
  (let
    [active? : bool (intern-core-active? core)]
    (set! core.pool-count mark)
    (set! core.name-cache-ready false)
    (set! core.generated-next-id (- (intern-capacity) 1))
    (intern-core-maps-clear! core)
    (intern-structural-session-reset! (&mut core.structural-table-cell))
    (when active? (intern-core-sync-active-structural! core))
    (when (> mark 0) (intern-core-source-map-rebuild-prefix! core mark))
    (let
      [next-gen : i64 (intern-generation-allocate!)]
      (set! core.reset-generation next-gen)
      (set! (array-ref core.reset-generation-cell 0) next-gen))
    (set! core.map-ready true)
    (cfg (any compile-profile test) (intern-profile-sync-storage! core))))

(define (intern-core-ensure-ready! [core : (&mut core CompilerInternCore)]) : unit
  (unless core.map-ready (intern-core-reset! core)))

(define (intern-core-restore-floor-source!
  [core-ptr : (MutPtr CompilerInternCore)]) : unit
  (unsafe
    (let
      [saved : InternSourceArrays (deref core-ptr).floor-source-arrays]
      (set! (deref core-ptr).source-slots saved.slots)
      (set! (deref core-ptr).source-qualified-slots saved.qualified-slots)
      (set! (deref core-ptr).source-last-slash-slots saved.last-slash-slots)
      (set! (deref core-ptr).source-first-dot-slots saved.first-dot-slots)
      (set!
        (deref core-ptr).source-leading-dot-id-slots
        saved.leading-dot-id-slots)
      (set!
        (deref core-ptr).source-dotted-prefix-id-slots
        saved.dotted-prefix-id-slots)
      (set! (deref core-ptr).source-module-id-slots saved.module-id-slots)
      (set! (deref core-ptr).source-base-id-slots saved.base-id-slots)
      (set!
        (deref core-ptr).source-macro-prefix-class-slots
        saved.macro-prefix-class-slots))))

(define (intern-core-restore-floor-map!
  [core-ptr : (MutPtr CompilerInternCore)]) : unit
  (unsafe
    (set! (deref core-ptr).map-id-slots (deref core-ptr).floor-map-id-slots)
    (set! (deref core-ptr).map-hash-slots (deref core-ptr).floor-map-hash-slots)))

(define (intern-core-persistent-arena-floor-refresh-ptr!
  [core-ptr : (MutPtr CompilerInternCore)]) : unit
  (let
    [prev-arena : i64 (tl_arena_current)]
    [persistent : i64
      (unsafe
        (deref core-ptr).persistent-arena)]
    (unsafe
      (tl_arena_set persistent))
    (let
      [mark : i64 (tl_region_mark)]
      (unsafe
        (tl_arena_set prev-arena))
      (unsafe
        (set! (deref core-ptr).persistent-arena-floor-mark mark)
        (set!
          (deref core-ptr).floor-source-alloc-gen
          (deref core-ptr).source-alloc-gen)
        (set!
          (deref core-ptr).floor-source-resizes
          (deref core-ptr).source-resizes)
        (set!
          (deref core-ptr).floor-generated-seg-count
          (deref core-ptr).generated-seg-count)
        (set!
          (deref core-ptr).floor-generated-dir-ready
          (> (array-length (deref core-ptr).generated-segments) 0))
        (set!
          (deref core-ptr).floor-generated-resizes
          (deref core-ptr).generated-resizes)
        (set!
          (deref core-ptr).floor-map-alloc-gen
          (deref core-ptr).map-alloc-gen)
        (set!
          (deref core-ptr).floor-map-dirty-alloc-gen
          (deref core-ptr).map-dirty-alloc-gen)
        (set! (deref core-ptr).floor-map-resizes (deref core-ptr).map-resizes)
        (set!
          (deref core-ptr).floor-gen-map-alloc-gen
          (deref core-ptr).gen-map-alloc-gen)
        (set!
          (deref core-ptr).floor-gen-map-dirty-alloc-gen
          (deref core-ptr).gen-map-dirty-alloc-gen)
        (set!
          (deref core-ptr).floor-gen-map-resizes
          (deref core-ptr).gen-map-resizes)
        (let
          [table-ptr : (MutPtr InternStructuralTable)
            (ptr-cast
              (__tl_array-data (deref core-ptr).structural-table-cell)
              : (MutPtr InternStructuralTable))]
          (set!
            (deref table-ptr).floor-cache-alloc-gen
            (deref table-ptr).cache-alloc-gen)
          (when
            (= (deref table-ptr).owner intern-active-structural-owner)
            (set! intern-persistent-arena-floor-mark mark)))))))

(define (intern-core-persistent-arena-floor-refresh!
  [core-cell : (&mut core-cell (__tl_dyn-array CompilerInternCore))]) : unit
  (intern-core-persistent-arena-floor-refresh-ptr!
    (unsafe
      (ptr-cast
        (__tl_array-data (deref core-cell))
        : (MutPtr CompilerInternCore)))))

(define (intern-core-persistent-arena-floor-ensure!
  [core-cell : (&mut core-cell (__tl_dyn-array CompilerInternCore))]) : unit
  (when
    (= (array-ref core-cell 0).persistent-arena-floor-mark 0)
    (intern-core-persistent-arena-floor-refresh! core-cell)))

(define (intern-core-persistent-arena-reset-to-floor!
  [core-cell : (&mut core-cell (__tl_dyn-array CompilerInternCore))]) : unit
  (intern-core-persistent-arena-floor-ensure! core-cell)
  (let
    [core-ptr : (MutPtr CompilerInternCore)
      (unsafe
        (ptr-cast
          (__tl_array-data (deref core-cell))
          : (MutPtr CompilerInternCore)))]
    [source-rewound? : bool
      (!=
        (array-ref core-cell 0).source-alloc-gen
        (array-ref core-cell 0).floor-source-alloc-gen)]
    [source-map-rewound? : bool
      (!=
        (array-ref core-cell 0).map-alloc-gen
        (array-ref core-cell 0).floor-map-alloc-gen)]
    [has-floor-map? : bool
      (and
        source-map-rewound?
        (> (array-length (array-ref core-cell 0).floor-map-id-slots) 0))]
    (when source-rewound? (intern-core-restore-floor-source! core-ptr))
    (when has-floor-map? (intern-core-restore-floor-map! core-ptr))
    (let
      [core : (&mut core-cell CompilerInternCore)
        (&mut (array-ref core-cell 0))]
      [prev-arena : i64 (tl_arena_current)]
      [active? : bool (intern-core-active? core)]
      [source-dirty-rewound? : bool
        (!= core.map-dirty-alloc-gen core.floor-map-dirty-alloc-gen)]
      [gen-map-rewound? : bool
        (!= core.gen-map-alloc-gen core.floor-gen-map-alloc-gen)]
      [gen-dirty-rewound? : bool
        (!= core.gen-map-dirty-alloc-gen core.floor-gen-map-dirty-alloc-gen)]
      (intern-structural-table-reset-to-floor!
        (&mut core.structural-table-cell))
      ;; Restore pre-floor descriptors and truncate any growable buffers allocated
      ;; after the floor mark BEFORE `tl_region_reset` rewinds/poisons memory.
      (when
        source-rewound?
        (set! core.source-alloc-gen core.floor-source-alloc-gen)
        (set! core.source-resizes core.floor-source-resizes))
      (let
        [max-source : i64 (array-length core.source-slots)]
        (when (> core.pool-count max-source) (set! core.pool-count max-source)))
      (set! core.generated-seg-count core.floor-generated-seg-count)
      (set! core.generated-resizes core.floor-generated-resizes)
      (unless
        core.floor-generated-dir-ready
        (set!
          core.generated-segments
          (__tl_make-array InternGeneratedSegment 0)))
      (let
        [max-gen : i64
          (* core.generated-seg-count (intern-generated-segment-size))]
        [min-next-id : i64 (- (- (intern-capacity) 1) max-gen)]
        (when
          (< core.generated-next-id min-next-id)
          (set! core.generated-next-id min-next-id)))
      (when
        source-map-rewound?
        (unless
          has-floor-map?
          (set! core.map-id-slots (__tl_make-array InternSlotId 0))
          (set! core.map-hash-slots (__tl_make-array i64 0)))
        (set! core.map-alloc-gen core.floor-map-alloc-gen)
        (set! core.map-resizes core.floor-map-resizes))
      (when
        source-dirty-rewound?
        (set! core.map-dirty-log (__tl_make-array i32 0))
        (set! core.map-dirty-alloc-gen core.floor-map-dirty-alloc-gen))
      (when
        (and source-map-rewound? (> (array-length core.map-dirty-log) 0))
        (set! (array-ref core.map-dirty-log 0) (cast 0 : i32)))
      (when
        gen-map-rewound?
        (set! core.gen-map-id-slots (__tl_make-array InternSlotId 0))
        (set! core.gen-map-hash-slots (__tl_make-array i64 0))
        (set! core.gen-map-live 0)
        (set! core.gen-map-alloc-gen core.floor-gen-map-alloc-gen)
        (set! core.gen-map-resizes 0))
      (when
        gen-dirty-rewound?
        (set! core.gen-map-dirty-log (__tl_make-array i32 0))
        (set! core.gen-map-dirty-alloc-gen core.floor-gen-map-dirty-alloc-gen))
      (when
        (and gen-map-rewound? (> (array-length core.gen-map-dirty-log) 0))
        (set! (array-ref core.gen-map-dirty-log 0) (cast 0 : i32)))
      (set! core.name-cache-ready false)
      (unsafe
        (tl_arena_set core.persistent-arena)
        (tl_region_reset core.persistent-arena-floor-mark))
      (unsafe
        (tl_arena_set prev-arena))
      ;; If the source map was rewound, clear all slots in any restored pre-floor
      ;; map and rebuild live source ids directly into it so subsequent resets
      ;; stay pre-floor with zero post-floor allocations.
      (when
        source-map-rewound?
        (let
          [cap : i64 (array-length core.map-id-slots)]
          [i : i64 0]
          (while (< i cap)
            (set! (array-ref core.map-id-slots i) (intern-id-slot-empty))
            (+= i 1)))
        (when
          (> core.pool-count 0)
          (intern-core-source-map-rebuild-prefix! core core.pool-count))
        (when
          (or has-floor-map? (> core.pool-count 0))
          (set! core.map-ready true)))
      (when active? (intern-core-sync-active-structural! core))
      (cfg (any compile-profile test) (intern-profile-sync-storage! core)))))

(define (intern-core-persistent-arena-reset!
  [core-cell : (&mut core-cell (__tl_dyn-array CompilerInternCore))]) : unit
  (let
    [core : (&mut core-cell CompilerInternCore) (&mut (array-ref core-cell 0))]
    [old-arena : i64 core.persistent-arena]
    [new-arena : i64 (tl_arena_make)]
    [prev-arena : i64 (tl_arena_current)]
    [active? : bool (intern-core-active? core)]
    (intern-structural-table-release-generations!
      (&mut core.structural-table-cell))
    ;; Clear every arena-backed descriptor before destroying old-arena.
    (set! core.pool-count 0)
    (set! core.generated-next-id (- (intern-capacity) 1))
    (set! core.name-cache-ready false)
    (set! core.source-slots (__tl_make-array String 0))
    (set! core.source-qualified-slots (__tl_make-array bool 0))
    (set! core.source-last-slash-slots (__tl_make-array i32 0))
    (set! core.source-first-dot-slots (__tl_make-array i32 0))
    (set! core.source-leading-dot-id-slots (__tl_make-array InternSlotId 0))
    (set! core.source-dotted-prefix-id-slots (__tl_make-array InternSlotId 0))
    (set! core.source-module-id-slots (__tl_make-array InternSlotId 0))
    (set! core.source-base-id-slots (__tl_make-array InternSlotId 0))
    (set! core.source-macro-prefix-class-slots (__tl_make-array u8 0))
    (set! core.floor-source-arrays (intern-source-arrays-empty))
    (set! core.source-alloc-gen 0)
    (set! core.floor-source-alloc-gen 0)
    (set! core.source-resizes 0)
    (set! core.floor-source-resizes 0)
    (set! core.generated-segments (__tl_make-array InternGeneratedSegment 0))
    (set! core.generated-seg-count 0)
    (set! core.floor-generated-seg-count 0)
    (set! core.floor-generated-dir-ready false)
    (set! core.generated-resizes 0)
    (set! core.floor-generated-resizes 0)
    (set! core.map-id-slots (__tl_make-array InternSlotId 0))
    (set! core.map-hash-slots (__tl_make-array i64 0))
    (set! core.map-dirty-log (__tl_make-array i32 0))
    (set! core.map-alloc-gen 0)
    (set! core.floor-map-alloc-gen 0)
    (set! core.map-dirty-alloc-gen 0)
    (set! core.floor-map-dirty-alloc-gen 0)
    (set! core.map-resizes 0)
    (set! core.floor-map-resizes 0)
    (set! core.floor-map-id-slots (__tl_make-array InternSlotId 0))
    (set! core.floor-map-hash-slots (__tl_make-array i64 0))
    (set! core.gen-map-id-slots (__tl_make-array InternSlotId 0))
    (set! core.gen-map-hash-slots (__tl_make-array i64 0))
    (set! core.gen-map-dirty-log (__tl_make-array i32 0))
    (set! core.gen-map-live 0)
    (set! core.gen-map-alloc-gen 0)
    (set! core.floor-gen-map-alloc-gen 0)
    (set! core.gen-map-dirty-alloc-gen 0)
    (set! core.floor-gen-map-dirty-alloc-gen 0)
    (set! core.gen-map-resizes 0)
    (set! core.floor-gen-map-resizes 0)
    (set! core.persistent-arena new-arena)
    (set! core.persistent-arena-floor-mark 0)
    (when active? (set! intern-persistent-arena-floor-mark 0))
    (when
      (= prev-arena old-arena)
      (unsafe
        (tl_arena_set new-arena)))
    (intern-structural-table-reinitialize-in-arena!
      (&mut core.structural-table-cell)
      new-arena)
    (when active? (intern-core-sync-active-structural! core))
    (unsafe
      (tl_arena_destroy old-arena)))
  (intern-core-persistent-arena-floor-refresh! core-cell)
  (cfg
    (any compile-profile test)
    (intern-profile-sync-storage! (& (array-ref core-cell 0)))))

;; --- Core source interning, metadata, and lookup ---
(define (intern-core-record-qualified-metadata!
  [core : (&mut core CompilerInternCore)]
  [id : i64]
  [name : (& name str)]) : unit
  (let
    [n : i64 (string.string-length name)]
    [ptr : (Ptr u8)
      (unsafe
        (string-data name))]
    [slash : i64 -1]
    [dot : i64 -1]
    [last-dot : i64 -1]
    [i : i64 0]
    (while (< i n)
      (let
        [b : u8
          (unsafe
            (ptr-read (ptr-offset ptr i)))]
        (when
          (<= (- b (cast 46 : u8)) (cast 1 : u8))
          (if (= b (cast 47 : u8))
            (set! slash i)
            (begin
              (when (< dot 0) (set! dot i))
              (set! last-dot i)))))
      (+= i 1))
    (let
      [macro-class : u8
        (if (and
          (>= n 11)
          (=
            (unsafe
              (ptr-read ptr))
            (cast 95 : u8)))
          (intern-private-macro-prefix-class name)
          (cast 0 : u8))]
      (intern-flat-write!
        core.source-last-slash-slots
        i32
        id
        (cast slash : i32))
      (intern-flat-write! core.source-first-dot-slots i32 id (cast dot : i32))
      (intern-flat-write!
        core.source-macro-prefix-class-slots
        u8
        id
        macro-class)
      (let
        [leading-dot-id : i64
          (if (< dot 0)
            -1
            (intern-core-intern-slice-ready! core name 0 dot))]
        [dotted-prefix-id : i64
          (if (= last-dot dot)
            leading-dot-id
            (intern-core-intern-slice-ready! core name 0 last-dot))]
        (intern-flat-slot-id-write!
          core.source-leading-dot-id-slots
          id
          leading-dot-id)
        (intern-flat-slot-id-write!
          core.source-dotted-prefix-id-slots
          id
          dotted-prefix-id))
      (if (< slash 0)
        (let
          [base-id : i64
            (if (< dot 0)
              id
              (intern-core-intern-slice-ready!
                core
                name
                (+ dot 1)
                (- n (+ dot 1))))]
          (intern-flat-write! core.source-qualified-slots bool id false)
          (intern-flat-slot-id-write! core.source-module-id-slots id -1)
          (intern-flat-slot-id-write! core.source-base-id-slots id base-id))
        (let
          [base-start : i64 (+ slash 1)]
          [mod-id : i64 (intern-core-intern-slice-ready! core name 0 slash)]
          [base-id : i64
            (intern-core-intern-slice-ready!
              core
              name
              base-start
              (- n base-start))]
          (intern-flat-write! core.source-qualified-slots bool id true)
          (intern-flat-slot-id-write! core.source-module-id-slots id mod-id)
          (intern-flat-slot-id-write! core.source-base-id-slots id base-id))))))

(define (intern-core-insert-new-source!
  [core : (&mut core CompilerInternCore)]
  [persistent-name : String]
  [hash : i64]
  [cursor : i64]) : i64
  (let
    [id : i64 core.pool-count]
    (when (> id core.generated-next-id) (intern-pool-capacity-abort))
    (let
      [cap : i64 (array-length core.map-id-slots)]
      [insert-slot : i64
        (if (and (< cap (intern-capacity)) (>= (* (+ id 1) 2) cap))
          (begin
            (intern-core-grow-source-map! core)
            (let
              [grown-cap : i64 (array-length core.map-id-slots)]
              [mask : i64 (- grown-cap 1)]
              [s : i64 (bit-and hash mask)]
              (while (not
                (intern-id-slot-empty? (array-ref core.map-id-slots s)))
                (set! s (bit-and (+ s 1) mask)))
              s))
          cursor)]
      (when
        (>= id (array-length core.source-slots))
        (intern-core-grow-source! core))
      (intern-flat-write! core.source-slots String id persistent-name)
      (when
        (> (array-length core.map-dirty-log) 0)
        (intern-map-dirty-note-single! (&mut core.map-dirty-log) insert-slot))
      (intern-flat-slot-id-write! core.map-id-slots insert-slot id)
      (intern-flat-write! core.map-hash-slots i64 insert-slot hash)
      (set! core.pool-count (+ id 1))
      (cfg
        (any compile-profile test)
        (intern-profile-note-source-record-live!
          core.profile-metrics-address
          (+ id 1)))
      (let
        [stored-name : String (intern-core-source-str-unchecked core id)]
        (intern-core-record-qualified-metadata! core id (& stored-name)))
      id)))

(define (intern-core-intern-ready!
  [core : (&mut core CompilerInternCore)]
  [name : (& name str)]) : i64
  (when
    (= (array-length core.map-id-slots) 0)
    (intern-core-ensure-source-map! core))
  (let
    [capacity : i64 (array-length core.map-id-slots)]
    [mask : i64 (- capacity 1)]
    [hash : i64 (intern-core-hash core name)]
    [start-cursor : i64 (bit-and hash mask)]
    [cursor : i64 start-cursor]
    [ids : (Ptr u32)
      (unsafe
        (ptr-cast (__tl_array-data core.map-id-slots) : (Ptr u32)))]
    [hashes : (Ptr i64)
      (unsafe
        (ptr-cast (__tl_array-data core.map-hash-slots) : (Ptr i64)))]
    [source-slots : (Ptr String)
      (unsafe
        (ptr-cast (__tl_array-data core.source-slots) : (Ptr String)))]
    (cfg
      (not (any compile-profile test))
      (begin
        (while true
          (let
            [stored : u32
              (unsafe
                (ptr-read (ptr-offset ids cursor)))]
            (if (= stored (cast 0 : u32))
              (let
                [persistent-name : String
                  (intern-core-persistent-copy core name)]
                (return
                  (intern-core-insert-new-source!
                    core
                    persistent-name
                    hash
                    cursor)))
              (let
                [slot-id : i64 (- (cast stored : i64) 1)]
                (if (and
                  (=
                    (unsafe
                      (ptr-read (ptr-offset hashes cursor)))
                    hash)
                  (intern-private-string-eq
                    (&
                      (unsafe
                        (ptr-read (ptr-offset source-slots slot-id))))
                    name))
                  (return slot-id)
                  (begin
                    (set! cursor (bit-and (+ cursor 1) mask))
                    (when
                      (= cursor start-cursor)
                      (return
                        (intern-core-insert-new-source! core "" hash cursor)))))))))
        (return -1)))
    (cfg
      (any compile-profile test)
      (let
        [steps : i64 0]
        [out : i64 -1]
        [done : bool false]
        (while (and (not done) (< steps capacity))
          (let
            [stored : u32
              (unsafe
                (ptr-read (ptr-offset ids cursor)))]
            (if (= stored (cast 0 : u32))
              (let
                [persistent-name : String
                  (intern-core-persistent-copy core name)]
                (set!
                  out
                  (intern-core-insert-new-source!
                    core
                    persistent-name
                    hash
                    cursor))
                (set! done true))
              (let
                [slot-id : i64 (- (cast stored : i64) 1)]
                (if (and
                  (=
                    (unsafe
                      (ptr-read (ptr-offset hashes cursor)))
                    hash)
                  (intern-private-string-eq
                    (&
                      (unsafe
                        (ptr-read (ptr-offset source-slots slot-id))))
                    name))
                  (begin
                    (set! out slot-id)
                    (set! done true))
                  (begin
                    (set! cursor (bit-and (+ cursor 1) mask))
                    (+= steps 1)))))))
        (intern-profile-note-source-map-probe!
          core.profile-metrics-address
          (if done
            (+ steps 1)
            steps))
        (unless done (intern-pool-capacity-abort))
        out))))

(define (intern-core-intern-slice-ready!
  [core : (&mut core CompilerInternCore)]
  [text : (& text str)]
  [start : i64]
  [len : i64]) : i64
  (cfg
    compile-profile
    (intern-profile-note-slice core.profile-metrics-address len))
  (when
    (= (array-length core.map-id-slots) 0)
    (intern-core-ensure-source-map! core))
  (let
    [capacity : i64 (array-length core.map-id-slots)]
    [mask : i64 (- capacity 1)]
    [hash : i64 (intern-core-hash-slice core text start len)]
    [start-cursor : i64 (bit-and hash mask)]
    [cursor : i64 start-cursor]
    [ids : (Ptr u32)
      (unsafe
        (ptr-cast (__tl_array-data core.map-id-slots) : (Ptr u32)))]
    [hashes : (Ptr i64)
      (unsafe
        (ptr-cast (__tl_array-data core.map-hash-slots) : (Ptr i64)))]
    [source-slots : (Ptr String)
      (unsafe
        (ptr-cast (__tl_array-data core.source-slots) : (Ptr String)))]
    (cfg
      (not (any compile-profile test))
      (begin
        (while true
          (let
            [stored : u32
              (unsafe
                (ptr-read (ptr-offset ids cursor)))]
            (if (= stored (cast 0 : u32))
              (let
                [persistent-name : String
                  (intern-core-persistent-substring core text start len)]
                (return
                  (intern-core-insert-new-source!
                    core
                    persistent-name
                    hash
                    cursor)))
              (let
                [slot-id : i64 (- (cast stored : i64) 1)]
                (if (and
                  (=
                    (unsafe
                      (ptr-read (ptr-offset hashes cursor)))
                    hash)
                  (intern-string-slice-eq?
                    (&
                      (unsafe
                        (ptr-read (ptr-offset source-slots slot-id))))
                    text
                    start
                    len))
                  (return slot-id)
                  (begin
                    (set! cursor (bit-and (+ cursor 1) mask))
                    (when
                      (= cursor start-cursor)
                      (return
                        (intern-core-insert-new-source! core "" hash cursor)))))))))
        (return -1)))
    (cfg
      (any compile-profile test)
      (let
        [steps : i64 0]
        [out : i64 -1]
        [done : bool false]
        (while (and (not done) (< steps capacity))
          (let
            [stored : u32
              (unsafe
                (ptr-read (ptr-offset ids cursor)))]
            (if (= stored (cast 0 : u32))
              (let
                [persistent-name : String
                  (intern-core-persistent-substring core text start len)]
                (cfg
                  compile-profile
                  (intern-profile-add!
                    core.profile-metrics-address
                    intern-profile-slice-miss-metric
                    1))
                (set!
                  out
                  (intern-core-insert-new-source!
                    core
                    persistent-name
                    hash
                    cursor))
                (set! done true))
              (let
                [slot-id : i64 (- (cast stored : i64) 1)]
                (if (and
                  (=
                    (unsafe
                      (ptr-read (ptr-offset hashes cursor)))
                    hash)
                  (intern-string-slice-eq?
                    (&
                      (unsafe
                        (ptr-read (ptr-offset source-slots slot-id))))
                    text
                    start
                    len))
                  (begin
                    (cfg
                      compile-profile
                      (intern-profile-add!
                        core.profile-metrics-address
                        intern-profile-slice-hit-metric
                        1))
                    (set! out slot-id)
                    (set! done true))
                  (begin
                    (set! cursor (bit-and (+ cursor 1) mask))
                    (+= steps 1)))))))
        (intern-profile-note-source-map-probe!
          core.profile-metrics-address
          (if done
            (+ steps 1)
            steps))
        (unless done (intern-pool-capacity-abort))
        out))))

(define (intern-core-lookup
  [core : (& core CompilerInternCore)]
  [name : (& name str)]) : InternLookup
  (let
    [capacity : i64 (array-length core.map-id-slots)]
    (if (or (not core.map-ready) (= capacity 0))
      (InternLookupMissing)
      (let
        [hash : i64 (intern-core-hash core name)]
        [mask : i64 (- capacity 1)]
        [cursor : i64 (bit-and hash mask)]
        [steps : i64 0]
        [ids : (Ptr u32)
          (unsafe
            (ptr-cast (__tl_array-data core.map-id-slots) : (Ptr u32)))]
        [hashes : (Ptr i64)
          (unsafe
            (ptr-cast (__tl_array-data core.map-hash-slots) : (Ptr i64)))]
        [source-slots : (Ptr String)
          (unsafe
            (ptr-cast (__tl_array-data core.source-slots) : (Ptr String)))]
        (while (< steps capacity)
          (let
            [stored : u32
              (unsafe
                (ptr-read (ptr-offset ids cursor)))]
            (if (= stored (cast 0 : u32))
              (begin
                (cfg
                  (any compile-profile test)
                  (intern-profile-note-source-map-probe!
                    core.profile-metrics-address
                    (+ steps 1)))
                (return (InternLookupMissing)))
              (let
                [slot-id : i64 (- (cast stored : i64) 1)]
                (if (and
                  (=
                    (unsafe
                      (ptr-read (ptr-offset hashes cursor)))
                    hash)
                  (intern-private-string-eq
                    (&
                      (unsafe
                        (ptr-read (ptr-offset source-slots slot-id))))
                    name))
                  (begin
                    (cfg
                      (any compile-profile test)
                      (intern-profile-note-source-map-probe!
                        core.profile-metrics-address
                        (+ steps 1)))
                    (return (InternLookupFound slot-id)))
                  (begin
                    (set! cursor (bit-and (+ cursor 1) mask))
                    (+= steps 1)))))))
        (cfg
          (any compile-profile test)
          (intern-profile-note-source-map-probe!
            core.profile-metrics-address
            steps))
        (InternLookupMissing)))))

;; --- Core generated symbol allocation, canonical dedup, and roles ---
(define (intern-core-generated-name-store!
  [core : (&mut core CompilerInternCore)]
  [name : (& str)]
  [qualified : bool]
  [module-id : i64]
  [base-id : i64]) : i64
  (intern-core-ensure-ready! core)
  (cfg
    compile-profile
    (intern-profile-note-generated core.profile-metrics-address))
  (let
    [next-id : i64 core.generated-next-id]
    (when (< next-id core.pool-count) (intern-pool-capacity-abort))
    (intern-core-ensure-generated-segment! core next-id)
    (let
      [persistent-name : String (intern-core-persistent-copy core name)]
      [macro-class : u8 (intern-private-macro-prefix-class (& persistent-name))]
      [last-slash : i32
        (if qualified
          (cast (intern-private-last-slash (& persistent-name)) : i32)
          (cast -1 : i32))]
      [gen-idx : i64 (- (- (intern-capacity) 1) next-id)]
      [seg : (&mut core InternGeneratedSegment)
        (&mut
          (array-ref
            core.generated-segments
            (shr gen-idx (intern-generated-segment-shift))))]
      [off : i64 (bit-and gen-idx (intern-generated-segment-mask))]
      (set! (array-ref seg.macro-prefix-class-slots off) macro-class)
      (set! (array-ref seg.qualified-slots off) qualified)
      (set! (array-ref seg.last-slash-slots off) last-slash)
      (set! (array-ref seg.slots off) persistent-name)
      (set! (array-ref seg.first-dot-slots off) (cast -1 : i32))
      (set! (array-ref seg.leading-dot-id-slots off) (intern-id-slot-encode -1))
      (set!
        (array-ref seg.dotted-prefix-id-slots off)
        (intern-id-slot-encode -1))
      (set!
        (array-ref seg.module-id-slots off)
        (intern-id-slot-encode module-id))
      (set!
        (array-ref seg.base-id-slots off)
        (intern-id-slot-encode
          (if qualified
            base-id
            next-id)))
      (set! core.generated-next-id (- next-id 1))
      (cfg
        (any compile-profile test)
        (intern-profile-note-generated-record-live!
          core.profile-metrics-address
          (- (intern-capacity) next-id)))
      next-id)))

(define (intern-core-generated-symbol-handle!
  [core : (&mut core CompilerInternCore)]) : i64
  (intern-core-ensure-ready! core)
  (let
    [next-id : i64 core.generated-next-id]
    (when (< next-id core.pool-count) (intern-pool-capacity-abort))
    (intern-core-ensure-generated-segment! core next-id)
    (let
      [gen-idx : i64 (- (- (intern-capacity) 1) next-id)]
      [seg : (&mut core InternGeneratedSegment)
        (&mut
          (array-ref
            core.generated-segments
            (shr gen-idx (intern-generated-segment-shift))))]
      [off : i64 (bit-and gen-idx (intern-generated-segment-mask))]
      (set! (array-ref seg.slots off) "")
      (set! (array-ref seg.qualified-slots off) false)
      (set! (array-ref seg.last-slash-slots off) (cast -1 : i32))
      (set! (array-ref seg.first-dot-slots off) (cast -1 : i32))
      (set! (array-ref seg.leading-dot-id-slots off) (intern-id-slot-encode -1))
      (set!
        (array-ref seg.dotted-prefix-id-slots off)
        (intern-id-slot-encode -1))
      (set! (array-ref seg.module-id-slots off) (intern-id-slot-encode -1))
      (set! (array-ref seg.base-id-slots off) (intern-id-slot-encode next-id))
      (set! (array-ref seg.macro-prefix-class-slots off) (cast 0 : u8))
      (set! core.generated-next-id (- next-id 1))
      (cfg
        (any compile-profile test)
        (intern-profile-note-generated-record-live!
          core.profile-metrics-address
          (- (intern-capacity) next-id)))
      next-id)))

(define (intern-core-generated-symbol-materialize!
  [core : (&mut core CompilerInternCore)]
  [id : i64]
  [name : (& str)]) : String
  (if (intern-core-generated-id-active? core id)
    (let
      [cached : String (intern-core-generated-str-unchecked core id)]
      (if (> (intern-private-string-length cached) 0)
        cached
        (let
          [persistent : String (intern-core-persistent-copy core name)]
          [gen-idx : i64 (- (- (intern-capacity) 1) id)]
          [seg : (&mut core InternGeneratedSegment)
            (&mut
              (array-ref
                core.generated-segments
                (shr gen-idx (intern-generated-segment-shift))))]
          [off : i64 (bit-and gen-idx (intern-generated-segment-mask))]
          (set!
            (array-ref seg.slots off)
            (owned_view.compiler-owned-shared-view persistent))
          persistent)))
    (abort.compiler-abort
      "tl: compiler_intern.intern-compat-state-generated-symbol-materialize!: inactive generated name ID\n")))

(define (intern-core-generated-canonical-name!
  [core : (&mut core CompilerInternCore)]
  [name : (& name str)]
  [hash : i64]
  [qualified : bool]
  [module-id : i64]
  [base-id : i64]
  [dotted : bool]
  [leading-dot-id : i64]
  [dotted-prefix-id : i64]
  [dotted-tail-id : i64]) : i64
  (intern-core-ensure-ready! core)
  (intern-core-ensure-gen-map! core)
  (let
    [capacity : i64 (array-length core.gen-map-id-slots)]
    [mask : i64 (- capacity 1)]
    [cursor : i64 (bit-and hash mask)]
    [steps : i64 0]
    (while (< steps capacity)
      (let
        [stored-id : InternSlotId (array-ref core.gen-map-id-slots cursor)]
        (if (intern-id-slot-empty? stored-id)
          (let
            [insert-slot : i64
              (if (and
                (< capacity (intern-capacity))
                (>= (* (+ core.gen-map-live 1) 4) (* capacity 3)))
                (begin
                  (intern-core-grow-gen-map! core)
                  (let
                    [grown-cap : i64 (array-length core.gen-map-id-slots)]
                    [grown-mask : i64 (- grown-cap 1)]
                    [s : i64 (bit-and hash grown-mask)]
                    (while (not
                      (intern-id-slot-empty?
                        (array-ref core.gen-map-id-slots s)))
                      (set! s (bit-and (+ s 1) grown-mask)))
                    s))
                cursor)]
            [id : i64
              (intern-core-generated-name-store!
                core
                name
                qualified
                module-id
                base-id)]
            (when
              dotted
              (let
                [first-dot : i64 (intern-private-first-dot name)]
                [gen-idx : i64 (- (- (intern-capacity) 1) id)]
                [seg : (&mut core InternGeneratedSegment)
                  (&mut
                    (array-ref
                      core.generated-segments
                      (shr gen-idx (intern-generated-segment-shift))))]
                [off : i64 (bit-and gen-idx (intern-generated-segment-mask))]
                (set!
                  (array-ref seg.first-dot-slots off)
                  (cast first-dot : i32))
                (set!
                  (array-ref seg.leading-dot-id-slots off)
                  (intern-id-slot-encode leading-dot-id))
                (set!
                  (array-ref seg.dotted-prefix-id-slots off)
                  (intern-id-slot-encode dotted-prefix-id))
                (set!
                  (array-ref seg.base-id-slots off)
                  (intern-id-slot-encode dotted-tail-id))))
            (intern-map-dirty-note-single!
              (&mut core.gen-map-dirty-log)
              insert-slot)
            (set!
              (array-ref core.gen-map-id-slots insert-slot)
              (intern-id-slot-encode id))
            (set! (array-ref core.gen-map-hash-slots insert-slot) hash)
            (+= core.gen-map-live 1)
            (intern-core-generated-canonical-mark! core id)
            (cfg
              (any compile-profile test)
              (begin
                (intern-profile-note-canonical-map-probe!
                  core.profile-metrics-address
                  (+ steps 1))
                (intern-profile-note-canonical-map-insert!
                  core.profile-metrics-address)))
            (return id))
          (let
            [slot-id : i64 (intern-id-slot-decode stored-id)]
            [slot-hash : i64 (array-ref core.gen-map-hash-slots cursor)]
            [gen-idx : i64 (- (- (intern-capacity) 1) slot-id)]
            [seg : (& core InternGeneratedSegment)
              (&
                (array-ref
                  core.generated-segments
                  (shr gen-idx (intern-generated-segment-shift))))]
            [off : i64 (bit-and gen-idx (intern-generated-segment-mask))]
            (if (and
              (= slot-hash hash)
              (intern-private-string-eq
                (&
                  (unsafe
                    (ptr-read
                      (ptr-offset
                        (ptr-cast (__tl_array-data seg.slots) : (Ptr String))
                        off))))
                name)
              (if qualified
                (and
                  (array-ref seg.qualified-slots off)
                  (=
                    (intern-id-slot-decode (array-ref seg.module-id-slots off))
                    module-id)
                  (=
                    (intern-id-slot-decode (array-ref seg.base-id-slots off))
                    base-id))
                (and
                  (not (array-ref seg.qualified-slots off))
                  (if dotted
                    (let
                      [slot-first-dot : i64
                        (cast (array-ref seg.first-dot-slots off) : i64)]
                      [slot-base-id : i64
                        (intern-id-slot-decode
                          (array-ref seg.base-id-slots off))]
                      (and
                        (>= slot-first-dot 0)
                        (!= slot-base-id slot-id)
                        (=
                          (intern-id-slot-decode
                            (array-ref seg.leading-dot-id-slots off))
                          leading-dot-id)
                        (=
                          (intern-id-slot-decode
                            (array-ref seg.dotted-prefix-id-slots off))
                          dotted-prefix-id)
                        (= slot-base-id dotted-tail-id)))
                    (< (cast (array-ref seg.first-dot-slots off) : i64) 0)))))
              (begin
                (cfg
                  (any compile-profile test)
                  (intern-profile-note-canonical-map-probe!
                    core.profile-metrics-address
                    (+ steps 1)))
                (return slot-id))
              (begin
                (set! cursor (bit-and (+ cursor 1) mask))
                (+= steps 1)))))))
    (abort.compiler-abort
      "tl: compiler_intern.intern-core-generated-canonical-name!: generated name map exhausted\n")))

(define (intern-core-generated-canonical-existing
  [core : (& core CompilerInternCore)]
  [name : (& name str)]
  [require-plain? : bool]) : i64
  (let
    [capacity : i64 (array-length core.gen-map-id-slots)]
    (if (or (not core.map-ready) (= capacity 0))
      -1
      (let
        [hash : i64 (intern-core-hash core name)]
        [mask : i64 (- capacity 1)]
        [cursor : i64 (bit-and hash mask)]
        [steps : i64 0]
        (while (< steps capacity)
          (let
            [stored-id : InternSlotId (array-ref core.gen-map-id-slots cursor)]
            (if (intern-id-slot-empty? stored-id)
              (begin
                (cfg
                  (any compile-profile test)
                  (intern-profile-note-canonical-map-probe!
                    core.profile-metrics-address
                    (+ steps 1)))
                (return -1))
              (let
                [slot-id : i64 (intern-id-slot-decode stored-id)]
                [slot-hash : i64 (array-ref core.gen-map-hash-slots cursor)]
                [gen-idx : i64 (- (- (intern-capacity) 1) slot-id)]
                [seg : (& core InternGeneratedSegment)
                  (&
                    (array-ref
                      core.generated-segments
                      (shr gen-idx (intern-generated-segment-shift))))]
                [off : i64 (bit-and gen-idx (intern-generated-segment-mask))]
                (if (and
                  (= slot-hash hash)
                  (intern-private-string-eq
                    (&
                      (unsafe
                        (ptr-read
                          (ptr-offset
                            (ptr-cast
                              (__tl_array-data seg.slots)
                              : (Ptr String))
                            off))))
                    name)
                  (if require-plain?
                    (and
                      (not (array-ref seg.qualified-slots off))
                      (< (cast (array-ref seg.first-dot-slots off) : i64) 0))
                    true))
                  (begin
                    (cfg
                      (any compile-profile test)
                      (intern-profile-note-canonical-map-probe!
                        core.profile-metrics-address
                        (+ steps 1)))
                    (return slot-id))
                  (begin
                    (set! cursor (bit-and (+ cursor 1) mask))
                    (+= steps 1)))))))
        (cfg
          (any compile-profile test)
          (intern-profile-note-canonical-map-probe!
            core.profile-metrics-address
            steps))
        -1))))

;; --- Compat state, semantic view, and source-name session ---
(defstruct InternCompatState
  (core (__tl_dyn-array CompilerInternCore))
  (reset-generation (__tl_dyn-array i64))
  (structural-table-cell (__tl_dyn-array InternStructuralTable)))

(defstruct InternSemanticNameView
  (core (__tl_dyn-array CompilerInternCore)))

(define (intern-semantic-name-view-empty) : InternSemanticNameView
  (InternSemanticNameView
    (__tl_make-array
      (CompilerInternCore
        0
        (cast 0 : u64)
        0
        0
        0
        0
        (cast 0 : u64)
        (- (intern-capacity) 1)
        (__tl_make-array String 0)
        (__tl_make-array bool 0)
        (__tl_make-array i32 0)
        (__tl_make-array i32 0)
        (__tl_make-array InternSlotId 0)
        (__tl_make-array InternSlotId 0)
        (__tl_make-array InternSlotId 0)
        (__tl_make-array InternSlotId 0)
        (__tl_make-array u8 0)
        (__tl_make-array i64 0)
        (__tl_make-array i64 0)
        (__tl_make-array InternStructuralTable 0)
        0
        0
        false
        -1
        false
        (cast 0 : u64)
        0
        0
        0
        0
        (intern-source-arrays-empty)
        (__tl_make-array InternGeneratedSegment 0)
        0
        0
        false
        0
        0
        (__tl_make-array InternSlotId 0)
        (__tl_make-array i64 0)
        (__tl_make-array i32 0)
        0
        0
        0
        0
        0
        0
        (__tl_make-array InternSlotId 0)
        (__tl_make-array i64 0)
        (__tl_make-array InternSlotId 0)
        (__tl_make-array i64 0)
        (__tl_make-array i32 0)
        0
        0
        0
        0
        0
        0
        0))))

(define (intern-compat-state-semantic-name-view [state : InternCompatState]) : InternSemanticNameView
  (InternSemanticNameView state.core))

(define (intern-semantic-name-view-str
  [view : (& view InternSemanticNameView)]
  [id : i64]) : String
  (intern-core-str-at (intern-core-cell-ptr view.core) id))

(define (intern-semantic-name-view-qualified?
  [view : (& view InternSemanticNameView)]
  [id : i64]) : bool
  (intern-core-qualified? (intern-core-cell-ptr view.core) id))

(define (intern-semantic-name-view-qualified-base-id
  [view : (& view InternSemanticNameView)]
  [id : i64]) : i64
  (intern-core-base-id (intern-core-cell-ptr view.core) id))

(define (intern-semantic-name-view-first-dot
  [view : (& view InternSemanticNameView)]
  [id : i64]) : i64
  (intern-core-first-dot (intern-core-cell-ptr view.core) id))

(define (intern-semantic-name-view-leading-dot-id
  [view : (& view InternSemanticNameView)]
  [id : i64]) : i64
  (intern-core-leading-dot-id (intern-core-cell-ptr view.core) id))

(define (intern-semantic-name-view-dotted-tail-id
  [view : (& view InternSemanticNameView)]
  [id : i64]) : i64
  (intern-core-dotted-tail-id (intern-core-cell-ptr view.core) id))

(defstruct InternSourceNameSession
  (table-id-cell (__tl_dyn-array i64))
  (reset-generation-cell (__tl_dyn-array i64))
  (core (__tl_dyn-array CompilerInternCore))
  (structural-table-cell (__tl_dyn-array InternStructuralTable))
  (table-id i64)
  (reset-generation i64)
  (source-count i64)
  (structural-owner i64))

(defstruct InternSourceNameSessionHandle
  (address i64))

(defstruct InternSyntaxTextIdentity
  (table-id i64)
  (reset-generation i64)
  (id i64))

(defenum InternSourceNameResolution
  (ParsedIdentity i64)
  (GeneratedIdentity i64 InternLookup)
  (WrongOwner)
  (StaleGeneration)
  (InvalidIdentity))

(define (intern-compat-state-from-core-cell-with-reset-gen
  [core-cell : (__tl_dyn-array CompilerInternCore)]
  [reset-gen : (__tl_dyn-array i64)]) : InternCompatState
  (let
    [structural-cell : (__tl_dyn-array InternStructuralTable)
      (owned_view.compiler-owned-reference-shared-view
        (& (array-ref core-cell 0).structural-table-cell))]
    (InternCompatState core-cell reset-gen structural-cell)))

(define (intern-compat-state-from-core-cell
  [core-cell : (__tl_dyn-array CompilerInternCore)]) : InternCompatState
  (let
    [reset-gen : (__tl_dyn-array i64)
      (owned_view.compiler-owned-reference-shared-view
        (& (array-ref core-cell 0).reset-generation-cell))]
    (intern-compat-state-from-core-cell-with-reset-gen core-cell reset-gen)))

(cfg
  (any compile-profile test)
  (define (intern-compat-state-new-with-profile-metrics-address
    [profile-metrics-address : u64]) : InternCompatState
    (intern-compat-state-from-core-cell
      (intern-core-new-cell
        (intern-table-id-allocate!)
        (intern-generation-allocate!)
        profile-metrics-address))))

(define (intern-compat-state-new) : InternCompatState
  (intern-compat-state-from-core-cell
    (intern-core-new-cell
      (intern-table-id-allocate!)
      (intern-generation-allocate!)
      (cast 0 : u64))))

;; Capture the currently installed compatibility table as a serial/test view.
;; The underlying core cell is shared with the active table while
;; `reset-generation` is snapshotted into a fresh scalar cell so later global
;; resets on another standalone job do not mutate a captured view's observed
;; generation.
(define (intern-compat-state-capture-active) : InternCompatState
  (let
    [core-cell : (__tl_dyn-array CompilerInternCore)
      (intern-global-shared-view intern-active-core)]
    [reset-gen : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    (set! (array-ref reset-gen 0) (array-ref core-cell 0).reset-generation)
    (intern-compat-state-from-core-cell-with-reset-gen core-cell reset-gen)))

(define (intern-compat-state-pool-len [state : (& state InternCompatState)]) : i64
  (array-ref state.core 0).pool-count)

(define (intern-compat-state-generation [state : (& state InternCompatState)]) : i64
  (array-ref state.reset-generation 0))

(define (intern-compat-state-table-id [state : (& state InternCompatState)]) : i64
  (array-ref (array-ref state.core 0).table-id-cell 0))

(cfg
  (any compile-profile test)
  (define (intern-compat-state-profile-metrics-address-ref
    [state : (& state InternCompatState)]) : u64
    (array-ref state.core 0).profile-metrics-address))

(define (intern-compat-state-persistent-arena
  [state : (& state InternCompatState)]) : i64
  (array-ref state.core 0).persistent-arena)

(define (intern-compat-state-persistent-arena-current-head
  [state : (& state InternCompatState)]) : i64
  (let
    [root : i64 (intern-compat-state-persistent-arena state)]
    (if (= root 0)
      0
      (unsafe
        (ptr-read (ptr-offset (int->ptr root : (Ptr i64)) 7))))))

(define (intern-compat-state-persistent-arena-floor-mark
  [state : (& state InternCompatState)]) : i64
  (array-ref state.core 0).persistent-arena-floor-mark)

(define (intern-compat-state-persistent-arena-floor-refresh!
  [state : (&mut state InternCompatState)]) : unit
  (intern-core-persistent-arena-floor-refresh! (&mut state.core)))

(define (intern-compat-state-persistent-arena-floor-ensure!
  [state : (&mut state InternCompatState)]) : unit
  (intern-core-persistent-arena-floor-ensure! (&mut state.core)))

(define (intern-compat-state-persistent-arena-reset-to-floor!
  [state : (&mut state InternCompatState)]) : unit
  (intern-core-persistent-arena-reset-to-floor! (&mut state.core)))

(define (intern-compat-state-persistent-arena-reset!
  [state : (&mut state InternCompatState)]) : unit
  (intern-core-persistent-arena-reset! (&mut state.core)))

(define (intern-compat-state-reset! [state : (&mut state InternCompatState)]) : unit
  (intern-core-reset! (&mut (array-ref state.core 0)))
  (set!
    (array-ref state.reset-generation 0)
    (array-ref state.core 0).reset-generation))

(define (intern-compat-state-reset-to!
  [state : (&mut state InternCompatState)]
  [mark : i64]) : unit
  (intern-core-reset-to! (&mut (array-ref state.core 0)) mark)
  (set!
    (array-ref state.reset-generation 0)
    (array-ref state.core 0).reset-generation))

(define (intern-compat-state-persistent-substring-ref
  [state : (& state InternCompatState)]
  [text : (& text str)]
  [start : i64]
  [len : i64]) : String
  (intern-core-persistent-substring (& (array-ref state.core 0)) text start len))

(define (intern-compat-state-persistent-substring
  [state : (&mut state InternCompatState)]
  [text : (& text str)]
  [start : i64]
  [len : i64]) : String
  (intern-core-persistent-substring (& (array-ref state.core 0)) text start len))

(define (intern-compat-state-persistent-copy
  [state : (&mut state InternCompatState)]
  [text : (& text str)]) : String
  (intern-core-persistent-copy (& (array-ref state.core 0)) text))

(define (intern-compat-state-intern-ready-ref
  [state : (& state InternCompatState)]
  [name : (& name str)]) : i64
  (let
    [core-cell : (__tl_dyn-array CompilerInternCore)
      (owned_view.compiler-owned-reference-shared-view (& state.core))]
    (intern-core-intern-ready! (&mut (array-ref core-cell 0)) name)))

(define (intern-compat-state-ensure-ready!
  [state : (&mut state InternCompatState)]) : unit
  (unless (array-ref state.core 0).map-ready (intern-compat-state-reset! state)))

(define (intern-compat-state-intern
  [state : (&mut state InternCompatState)]
  [name : (& str)]) : i64
  (intern-compat-state-ensure-ready! state)
  (intern-core-intern-ready! (&mut (array-ref state.core 0)) name))

(define (intern-compat-state-intern-slice-ready-ref
  [state : (& state InternCompatState)]
  [text : (& text str)]
  [start : i64]
  [len : i64]) : i64
  (let
    [core-cell : (__tl_dyn-array CompilerInternCore)
      (owned_view.compiler-owned-reference-shared-view (& state.core))]
    (intern-core-intern-slice-ready!
      (&mut (array-ref core-cell 0))
      text
      start
      len)))

(define (intern-compat-state-source-slice-id-ready-ref
  [state : (& state InternCompatState)]
  [text : (& text str)]
  [start : i64]
  [len : i64]) : InternId
  (cfg
    compile-profile
    (let
      [metrics : u64 (array-ref state.core 0).profile-metrics-address]
      (intern-profile-add! metrics intern-profile-source-symbol-metric 1)
      (intern-profile-add!
        metrics
        intern-profile-source-symbol-bytes-metric
        len)))
  (intern-id-from-renderable
    (intern-compat-state-intern-slice-ready-ref state text start len)))

(define (intern-compat-state-source-slice-id
  [state : (&mut state InternCompatState)]
  [text : (& text str)]
  [start : i64]
  [len : i64]) : InternId
  (intern-compat-state-ensure-ready! state)
  (intern-compat-state-source-slice-id-ready-ref state text start len))

(define (intern-compat-state-lookup
  [state : (& state InternCompatState)]
  [name : (& name str)]) : InternLookup
  (intern-core-lookup (& (array-ref state.core 0)) name))

(defmacro (intern-compat-state-str [state : Expr] [id : Expr]) : String
  `(intern-core-str-at
    (intern-core-cell-ptr (__tl-project-field-name ,state "core"))
    ,id))

(define (intern-compat-state-address-str [address : i64] [id : i64]) : String
  (unsafe
    (intern-compat-state-str
      (deref (int->ptr address : (Ptr InternCompatState)))
      id)))

(define (intern-compat-state-id-str
  [state : (& state InternCompatState)]
  [id : InternId]) : String
  (intern-core-str-at (intern-core-cell-ptr state.core) (intern-id-value id)))

(define (intern-compat-state-syntax-name-text-or
  [state : (& state InternCompatState)]
  [id : i64]
  [fallback : String]) : String
  (let
    [source-id : i64 (intern-syntax-source-name-id-or id -1)]
    (if (>= source-id 0)
      (intern-core-str-at (intern-core-cell-ptr state.core) source-id)
      fallback)))

(define (intern-compat-state-syntax-id-text
  [state : (& state InternCompatState)]
  [id : InternSyntaxId]) : String
  (intern-compat-state-syntax-name-text-or state (intern-syntax-id-value id) ""))

(define (intern-compat-state-qualified?
  [state : (& state InternCompatState)]
  [id : i64]) : bool
  (intern-core-qualified? (intern-core-cell-ptr state.core) id))

(define (intern-compat-state-qualified-module-id
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (intern-core-module-id (intern-core-cell-ptr state.core) id))

(define (intern-compat-state-qualified-base-id
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (intern-core-base-id (intern-core-cell-ptr state.core) id))

(define (intern-compat-state-first-dot
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (intern-core-first-dot (intern-core-cell-ptr state.core) id))

(define (intern-compat-state-leading-dot-id
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (intern-core-leading-dot-id (intern-core-cell-ptr state.core) id))

(define (intern-compat-state-dotted-prefix-id
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (intern-core-dotted-prefix-id (intern-core-cell-ptr state.core) id))

(define (intern-compat-state-dotted-tail-id
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (intern-core-dotted-tail-id (intern-core-cell-ptr state.core) id))

(define (intern-compat-state-dotted-final-id
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (intern-core-dotted-final-id (intern-core-cell-ptr state.core) id))

(define (intern-compat-state-dotted?
  [state : (& state InternCompatState)]
  [id : i64]) : bool
  (let
    [core-ptr : (Ptr CompilerInternCore) (intern-core-cell-ptr state.core)]
    (if (<
      (cast id : u64)
      (cast
        (unsafe
          (deref core-ptr).pool-count)
        : u64))
      (>=
        (intern-source-fast-read core-ptr source-first-dot-slots i32 id)
        (cast 0 : i32))
      (intern-core-dotted-generated? core-ptr id))))

(define (intern-compat-state-macro-local-name-id?
  [state : (& state InternCompatState)]
  [id : i64]) : bool
  (=
    (intern-core-macro-prefix-class (intern-core-cell-ptr state.core) id)
    (cast (intern-macro-prefix-class-local) : u8)))

(define (intern-compat-state-release-structural-generations!
  [state : (&mut state InternCompatState)]) : unit
  (intern-structural-table-release-generations!
    (&mut state.structural-table-cell)))

(define (intern-core-install-finalize! [core : (&mut core CompilerInternCore)]) : unit
  (set! core.name-cache-ready false)
  (set! intern-persistent-arena-floor-mark core.persistent-arena-floor-mark)
  (intern-core-sync-active-structural! core))

(define (intern-compat-state-install! [state : (& state InternCompatState)]) : unit
  (let
    [core-cell : (__tl_dyn-array CompilerInternCore)
      (owned_view.compiler-owned-reference-shared-view (& state.core))]
    (set! intern-active-core core-cell)
    (intern-core-install-finalize! (&mut (array-ref intern-active-core 0)))))

;; `state.core` is shared live with `intern-active-core` whenever installed, so
;; only a snapshotted `reset-generation` cell (from `capture-active`) needs
;; resynchronization.
(define (intern-compat-state-capture-from-globals!
  [state : (&mut state InternCompatState)]) : unit
  (set!
    (array-ref state.reset-generation 0)
    (array-ref state.core 0).reset-generation))

(define (intern-persistent-arena-reset!) : unit
  (intern-core-persistent-arena-reset! (&mut intern-active-core)))

(define (intern-persistent-arena-floor-refresh!) : unit
  (intern-core-persistent-arena-floor-refresh-ptr! (intern-active-core-mut-ptr)))

(define (intern-persistent-arena-floor-ensure!) : unit
  (intern-core-persistent-arena-floor-ensure! (&mut intern-active-core)))

(define (intern-persistent-arena-reset-to-floor!) : unit
  (intern-core-persistent-arena-reset-to-floor! (&mut intern-active-core)))

;; --- Generated symbol compat-state APIs ---
(define (intern-compat-state-generated-name-store
  [state : (&mut state InternCompatState)]
  [name : (& str)]
  [qualified : bool]
  [module-id : i64]
  [base-id : i64]) : i64
  (intern-core-generated-name-store!
    (&mut (array-ref state.core 0))
    name
    qualified
    module-id
    base-id))

(define (intern-compat-state-generated-name
  [state : (&mut state InternCompatState)]
  [name : (& str)]) : i64
  (intern-core-generated-name-store!
    (&mut (array-ref state.core 0))
    name
    false
    -1
    -1))

(define (intern-compat-state-generated-canonical-name
  [state : (&mut state InternCompatState)]
  [name : String]) : i64
  (let
    [core : (&mut state CompilerInternCore) (&mut (array-ref state.core 0))]
    [hash : i64 (intern-core-hash core (& name))]
    (intern-core-generated-canonical-name!
      core
      (& name)
      hash
      false
      -1
      -1
      false
      -1
      -1
      -1)))

(define (intern-compat-state-generated-canonical-qualified-name
  [state : (&mut state InternCompatState)]
  [name : String]
  [module-id : i64]
  [base-id : i64]) : i64
  (when
    (or (< module-id 0) (< base-id 0))
    (abort.compiler-abort
      "tl: compiler_intern.intern-compat-state-generated-canonical-qualified-name: invalid qualified name component\n"))
  (let
    [core : (&mut state CompilerInternCore) (&mut (array-ref state.core 0))]
    [hash : i64
      (bit-xor
        (intern-core-hash core (& name))
        (bit-xor
          4611686018427387904
          (bit-xor (shl module-id 1) (shl base-id 18))))]
    (intern-core-generated-canonical-name!
      core
      (& name)
      hash
      true
      module-id
      base-id
      false
      -1
      -1
      -1)))

(define (intern-compat-state-generated-symbol-handle
  [state : (&mut state InternCompatState)]) : i64
  (intern-core-generated-symbol-handle! (&mut (array-ref state.core 0))))

(define (intern-compat-state-generated-symbol-materialize!
  [state : (&mut state InternCompatState)]
  [id : i64]
  [name : (& str)]) : String
  (intern-core-generated-symbol-materialize!
    (&mut (array-ref state.core 0))
    id
    name))

(define (intern-compat-state-generated-alias-member
  [state : (&mut state InternCompatState)]
  [alias : i64]
  [member : i64]
  [module : i64]
  [name : (& str)]) : i64
  (let
    [core : (&mut state CompilerInternCore) (&mut (array-ref state.core 0))]
    [id : i64 (intern-core-generated-symbol-handle! core)]
    (intern-core-generated-symbol-materialize! core id name)
    (let
      [gen-idx : i64 (- (- (intern-capacity) 1) id)]
      [seg : (&mut state InternGeneratedSegment)
        (&mut
          (array-ref
            core.generated-segments
            (shr gen-idx (intern-generated-segment-shift))))]
      [off : i64 (bit-and gen-idx (intern-generated-segment-mask))]
      (set!
        (array-ref seg.first-dot-slots off)
        (cast (intern-private-first-dot name) : i32))
      (set!
        (array-ref seg.leading-dot-id-slots off)
        (intern-id-slot-encode alias))
      (set!
        (array-ref seg.dotted-prefix-id-slots off)
        (intern-id-slot-encode alias))
      (set! (array-ref seg.base-id-slots off) (intern-id-slot-encode member))
      (set! (array-ref seg.module-id-slots off) (intern-id-slot-encode module)))
    id))

(define (intern-compat-state-generated-alias-member-target
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (if (and
    (intern-compat-state-generated-id-active? state id)
    (intern-compat-state-dotted? state id)
    (>= (intern-compat-state-qualified-module-id state id) 0))
    (intern-compat-state-dotted-tail-id state id)
    -1))

(define (intern-compat-state-generated-id-active?
  [state : (& state InternCompatState)]
  [id : i64]) : bool
  (intern-core-generated-id-active? (& (array-ref state.core 0)) id))

(define (intern-compat-state-generated-count
  [state : (& state InternCompatState)]) : i64
  (- (- (intern-capacity) 1) (array-ref state.core 0).generated-next-id))

(define (intern-generated-id-active? [id : i64]) : bool
  (let
    [core-ptr : (Ptr CompilerInternCore) (intern-active-core-ptr)]
    (and
      (>=
        id
        (unsafe
          (deref core-ptr).pool-count))
      (>
        id
        (unsafe
          (deref core-ptr).generated-next-id))
      (< id (intern-capacity)))))

(define (intern-generated-count) : i64
  (-
    (- (intern-capacity) 1)
    (unsafe
      (deref (intern-active-core-ptr)).generated-next-id)))

;; --- Explicit structural compat-state APIs ---
(define (intern-compat-state-structural-prefix
  [state : (& state InternCompatState)]) : i64
  (+
    (intern-structural-key-base)
    (*
      (__tl-project-field (array-ref state.structural-table-cell 0) owner)
      (intern-structural-key-owner-stride))))

(define (intern-compat-state-structural-count
  [state : (& state InternCompatState)]) : i64
  (__tl-project-field (array-ref state.structural-table-cell 0) len))

(define (intern-compat-state-composite-pair-id
  [state : (&mut state InternCompatState)]
  [left-id : i64]
  [right-id : i64]) : i64
  (intern-structural-table-intern
    (&mut state.structural-table-cell)
    (intern-structural-kind-pair)
    left-id
    0
    right-id))

(define (intern-compat-state-composite-triple-id
  [state : (&mut state InternCompatState)]
  [left-id : i64]
  [middle-id : i64]
  [right-id : i64]) : i64
  (intern-structural-table-intern
    (&mut state.structural-table-cell)
    (intern-structural-kind-triple)
    left-id
    middle-id
    right-id))

(define (intern-compat-state-composite-pair-id?
  [state : (& state InternCompatState)]
  [id : i64]) : bool
  (let
    [table : (& state InternStructuralTable)
      (& (array-ref state.structural-table-cell 0))]
    [prefix : i64 (intern-compat-state-structural-prefix state)]
    [encoded-index : i64 (- id prefix)]
    (and
      (> encoded-index 0)
      (<= encoded-index table.len)
      (=
        (cast (array-ref table.kinds (- encoded-index 1)) : i64)
        (intern-structural-kind-pair)))))

(define (intern-compat-state-composite-triple-id?
  [state : (& state InternCompatState)]
  [id : i64]) : bool
  (let
    [table : (& state InternStructuralTable)
      (& (array-ref state.structural-table-cell 0))]
    [prefix : i64 (intern-compat-state-structural-prefix state)]
    [encoded-index : i64 (- id prefix)]
    (and
      (> encoded-index 0)
      (<= encoded-index table.len)
      (=
        (cast (array-ref table.kinds (- encoded-index 1)) : i64)
        (intern-structural-kind-triple)))))

(define (intern-compat-state-composite-left-id-unchecked
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (array-ref
    (__tl-project-field (array-ref state.structural-table-cell 0) lefts)
    (- (bit-and id (intern-structural-key-index-mask)) 1)))

(define (intern-compat-state-composite-middle-id-unchecked
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (array-ref
    (__tl-project-field (array-ref state.structural-table-cell 0) middles)
    (- (bit-and id (intern-structural-key-index-mask)) 1)))

(define (intern-compat-state-composite-right-id-unchecked
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (array-ref
    (__tl-project-field (array-ref state.structural-table-cell 0) rights)
    (- (bit-and id (intern-structural-key-index-mask)) 1)))

(define (intern-compat-state-composite-rendered-name
  [state : (& state InternCompatState)]
  [id : i64]) : String
  (if (or
    (intern-compat-state-composite-pair-id? state id)
    (intern-compat-state-composite-triple-id? state id))
    (owned_view.compiler-owned-element-view
      (__tl-project-field
        (array-ref state.structural-table-cell 0)
        rendered-names)
      (- (bit-and id (intern-structural-key-index-mask)) 1))
    ""))

(define (intern-compat-state-composite-rendered-name-record!
  [state : (&mut state InternCompatState)]
  [id : i64]
  [name : (& str)]) : String
  (let
    [cached : String (intern-compat-state-composite-rendered-name state id)]
    (if (> (string.string-length cached) 0)
      cached
      (let
        [persistent : String (intern-compat-state-persistent-copy state name)]
        [index : i64 (- (bit-and id (intern-structural-key-index-mask)) 1)]
        (set!
          (array-ref
            (__tl-project-field
              (array-ref state.structural-table-cell 0)
              rendered-names)
            index)
          (owned_view.compiler-owned-shared-view persistent))
        persistent))))

(define (intern-composite-rendered-name [id : i64]) : String
  (if (or (intern-composite-pair-id? id) (intern-composite-triple-id? id))
    (owned_view.compiler-owned-element-view
      (__tl-project-field
        (array-ref
          (__tl-project-field
            (array-ref intern-active-core 0)
            structural-table-cell)
          0)
        rendered-names)
      (- (bit-and id (intern-structural-key-index-mask)) 1))
    ""))

(define (intern-composite-rendered-name-record! [id : i64] [name : (& str)]) : String
  (let
    [cached : String (intern-composite-rendered-name id)]
    (if (> (string.string-length cached) 0)
      cached
      (let
        [persistent : String (intern-persistent-copy name)]
        [index : i64 (- (bit-and id (intern-structural-key-index-mask)) 1)]
        (set!
          (array-ref
            (__tl-project-field
              (array-ref
                (__tl-project-field
                  (array-ref intern-active-core 0)
                  structural-table-cell)
                0)
              rendered-names)
            index)
          (owned_view.compiler-owned-shared-view persistent))
        persistent))))

(define (intern-generated-id-at-allocation-index [index : i64]) : i64
  (if (or (< index 0) (>= index (intern-generated-count)))
    -1
    (- (- (intern-capacity) 1) index)))

(define (intern-generated-canonical-id-at? [id : i64]) : bool
  (intern-core-generated-canonical-id-at?
    (& (array-ref intern-active-core 0))
    id))

(define (intern-generated-canonical-id? [id : i64]) : bool
  (and (intern-generated-id-active? id) (intern-generated-canonical-id-at? id)))

;; --- Generated-symbol roles ---
(define (intern-generated-symbol-role-clone-helper) : i64
  -101)

(define (intern-generated-symbol-role-lambda) : i64
  -102)

(define (intern-generated-symbol-role-global-initializer) : i64
  -103)

(define (intern-generated-symbol-role-cleanup-helper) : i64
  -104)

(define (intern-generated-symbol-role-cleanup-parameter) : i64
  -105)

(define (intern-generated-symbol-role-cleanup-payload) : i64
  -106)

(define (intern-generated-symbol-role-dispatch-cache) : i64
  -107)

(define (intern-generated-symbol-role-dispatch-variant) : i64
  -108)

(define (intern-generated-symbol-role-nullary-enum-object) : i64
  -109)

(define (intern-generated-symbol-role-spmd-identity) : i64
  -110)

(define (intern-generated-symbol-role-spmd-package-symbol) : i64
  -111)

(define (intern-generated-symbol-role-spmd-result-uniform) : i64
  -112)

(define (intern-generated-symbol-role-spmd-result-varying) : i64
  -113)

(define (intern-generated-symbol-role-spmd-result-mask) : i64
  -114)

(define (intern-generated-symbol-role-spmd-private-helper) : i64
  -115)

(define (intern-generated-symbol-role-spmd-private-parameter) : i64
  -116)

(define (intern-generated-symbol-role-index [role : i64]) : i64
  (cond
    [(= role (intern-generated-symbol-role-clone-helper)) 0]
    [(= role (intern-generated-symbol-role-lambda)) 1]
    [(= role (intern-generated-symbol-role-global-initializer)) 2]
    [(= role (intern-generated-symbol-role-cleanup-helper)) 3]
    [(= role (intern-generated-symbol-role-cleanup-parameter)) 4]
    [(= role (intern-generated-symbol-role-cleanup-payload)) 5]
    [(= role (intern-generated-symbol-role-dispatch-cache)) 6]
    [(= role (intern-generated-symbol-role-dispatch-variant)) 7]
    [(= role (intern-generated-symbol-role-nullary-enum-object)) 8]
    [(= role (intern-generated-symbol-role-spmd-identity)) 9]
    [(= role (intern-generated-symbol-role-spmd-package-symbol)) 10]
    [(= role (intern-generated-symbol-role-spmd-result-uniform)) 11]
    [(= role (intern-generated-symbol-role-spmd-result-varying)) 12]
    [(= role (intern-generated-symbol-role-spmd-result-mask)) 13]
    [(= role (intern-generated-symbol-role-spmd-private-helper)) 14]
    [(= role (intern-generated-symbol-role-spmd-private-parameter)) 15]
    [else -1]))

(define (intern-core-generated-role-symbol-id-from-key!
  [core : (&mut core CompilerInternCore)]
  [role : i64]
  [key : i64]
  [qualified : bool]
  [module-id : i64]
  [base-id : i64]) : i64
  (let
    [index : i64 (- (bit-and key (intern-structural-key-index-mask)) 1)]
    [existing : InternSlotId
      (array-ref
        (__tl-project-field
          (array-ref core.structural-table-cell 0)
          generated-symbol-handles)
        index)]
    (if (not (intern-id-slot-empty? existing))
      (let
        [id : i64 (intern-id-slot-decode existing)]
        (unless
          (intern-core-generated-id-active? core id)
          (abort.compiler-abort
            "tl: compiler_intern.intern-compat-state-generated-role-symbol-id-from-key: inactive generated role name ID\n"))
        id)
      (let
        [id : i64 (intern-core-generated-symbol-handle! core)]
        [gen-idx : i64 (- (- (intern-capacity) 1) id)]
        [seg : (&mut core InternGeneratedSegment)
          (&mut
            (array-ref
              core.generated-segments
              (shr gen-idx (intern-generated-segment-shift))))]
        [off : i64 (bit-and gen-idx (intern-generated-segment-mask))]
        (set! (array-ref seg.first-dot-slots off) (cast role : i32))
        (when
          qualified
          (set! (array-ref seg.qualified-slots off) true)
          (set!
            (array-ref seg.module-id-slots off)
            (intern-id-slot-encode module-id))
          (set!
            (array-ref seg.base-id-slots off)
            (intern-id-slot-encode base-id)))
        (set!
          (array-ref
            (__tl-project-field
              (array-ref core.structural-table-cell 0)
              generated-symbol-handles)
            index)
          (intern-id-slot-encode id))
        id))))

(define (intern-core-generated-role-symbol-materialize!
  [core : (&mut core CompilerInternCore)]
  [role : i64]
  [id : i64]
  [name : (& str)]) : String
  (if (or
    (< (intern-generated-symbol-role-index role) 0)
    (not (intern-core-generated-id-active? core id)))
    (abort.compiler-abort
      "tl: compiler_intern.intern-compat-state-generated-role-symbol-materialize!: invalid generated name role\n")
    (let
      [cached-empty? : bool
        (=
          (intern-private-string-length
            (& (intern-core-generated-str-unchecked core id)))
          0)]
      [rendered : String
        (intern-core-generated-symbol-materialize! core id name)]
      (when
        cached-empty?
        (let
          [gen-idx : i64 (- (- (intern-capacity) 1) id)]
          [seg : (&mut core InternGeneratedSegment)
            (&mut
              (array-ref
                core.generated-segments
                (shr gen-idx (intern-generated-segment-shift))))]
          [off : i64 (bit-and gen-idx (intern-generated-segment-mask))]
          (set!
            (array-ref seg.macro-prefix-class-slots off)
            (intern-private-macro-prefix-class (& rendered)))
          (when
            (array-ref seg.qualified-slots off)
            (set!
              (array-ref seg.last-slash-slots off)
              (cast (intern-private-last-slash (& rendered)) : i32)))))
      rendered)))

(define (intern-compat-state-generated-role-key
  [state : (&mut state InternCompatState)]
  [role : i64]
  [qualification : i64]
  [components : i64]) : i64
  (if (< (intern-generated-symbol-role-index role) 0)
    (abort.compiler-abort
      "tl: compiler_intern.intern-compat-state-generated-role-key: invalid generated name role\n")
    (intern-compat-state-composite-triple-id
      state
      role
      qualification
      components)))

(define (intern-compat-state-generated-role-symbol-id
  [state : (&mut state InternCompatState)]
  [role : i64]
  [components : i64]) : i64
  (intern-compat-state-ensure-ready! state)
  (let
    [key : i64 (intern-compat-state-generated-role-key state role 0 components)]
    (intern-core-generated-role-symbol-id-from-key!
      (&mut (array-ref state.core 0))
      role
      key
      false
      -1
      -1)))

(define (intern-compat-state-generated-role-qualified-symbol-id
  [state : (&mut state InternCompatState)]
  [role : i64]
  [components : i64]
  [module-id : i64]
  [base-id : i64]) : i64
  (if (or (< module-id 0) (< base-id 0))
    (abort.compiler-abort
      "tl: compiler_intern.intern-compat-state-generated-role-qualified-symbol-id: invalid qualified role name component\n")
    (begin
      (intern-compat-state-ensure-ready! state)
      (let
        [qualification : i64
          (intern-compat-state-composite-pair-id state module-id base-id)]
        [key : i64
          (intern-compat-state-generated-role-key
            state
            role
            qualification
            components)]
        (intern-core-generated-role-symbol-id-from-key!
          (&mut (array-ref state.core 0))
          role
          key
          true
          module-id
          base-id)))))

(define (intern-compat-state-generated-role-symbol-materialize!
  [state : (&mut state InternCompatState)]
  [role : i64]
  [id : i64]
  [name : (& str)]) : String
  (intern-core-generated-role-symbol-materialize!
    (&mut (array-ref state.core 0))
    role
    id
    name))

(define (intern-generated-role-key
  [role : i64]
  [qualification : i64]
  [components : i64]) : i64
  (if (< (intern-generated-symbol-role-index role) 0)
    (abort.compiler-abort
      "tl: compiler_intern.intern-generated-role-key: invalid generated name role\n")
    (intern-composite-triple-id role qualification components)))

(define (intern-generated-role-symbol-id [role : i64] [components : i64]) : i64
  (intern-core-ensure-ready! (&mut (array-ref intern-active-core 0)))
  (let
    [key : i64 (intern-generated-role-key role 0 components)]
    (intern-core-generated-role-symbol-id-from-key!
      (&mut (array-ref intern-active-core 0))
      role
      key
      false
      -1
      -1)))

(define (intern-generated-role-symbol-materialize!
  [role : i64]
  [id : i64]
  [name : (& str)]) : String
  (intern-core-generated-role-symbol-materialize!
    (&mut (array-ref intern-active-core 0))
    role
    id
    name))

(define (intern-compat-state-generated-role-symbol?
  [state : (& state InternCompatState)]
  [id : i64]
  [role : i64]) : bool
  (and
    (>= (intern-generated-symbol-role-index role) 0)
    (intern-compat-state-generated-id-active? state id)
    (= (intern-core-first-dot (intern-core-cell-ptr state.core) id) role)))

(define (intern-compat-state-generated-role-record-count
  [state : (& state InternCompatState)]) : i64
  (__tl-project-field (array-ref state.structural-table-cell 0) len))

(define (intern-compat-state-generated-role-record-handle-at
  [state : (& state InternCompatState)]
  [index : i64]) : i64
  (let
    [table : (& state InternStructuralTable)
      (& (array-ref state.structural-table-cell 0))]
    (if (or (< index 0) (>= index table.len))
      0
      (let
        [handle : InternSlotId (array-ref table.generated-symbol-handles index)]
        (if (intern-id-slot-empty? handle)
          0
          (intern-id-slot-decode handle))))))

(define (intern-compat-state-generated-role-record-role-at
  [state : (& state InternCompatState)]
  [index : i64]) : i64
  (let
    [table : (& state InternStructuralTable)
      (& (array-ref state.structural-table-cell 0))]
    (if (or
      (< index 0)
      (>= index table.len)
      (intern-id-slot-empty? (array-ref table.generated-symbol-handles index))
      (!=
        (cast (array-ref table.kinds index) : i64)
        (intern-structural-kind-triple)))
      0
      (array-ref table.lefts index))))

(define (intern-compat-state-generated-role-record-qualification-at
  [state : (& state InternCompatState)]
  [index : i64]) : i64
  (let
    [table : (& state InternStructuralTable)
      (& (array-ref state.structural-table-cell 0))]
    (if (or (< index 0) (>= index table.len))
      0
      (array-ref table.middles index))))

(define (intern-compat-state-generated-role-record-components-at
  [state : (& state InternCompatState)]
  [index : i64]) : i64
  (let
    [table : (& state InternStructuralTable)
      (& (array-ref state.structural-table-cell 0))]
    (if (or (< index 0) (>= index table.len))
      0
      (array-ref table.rights index))))

;; --- Global generated-symbol APIs ---
(define (intern-generated-name [name : (& str)]) : i64
  (intern-core-generated-name-store!
    (&mut (array-ref intern-active-core 0))
    name
    false
    -1
    -1))

(define (intern-generated-qualified-name
  [name : (& str)]
  [module-id : i64]
  [base-id : i64]) : i64
  (intern-core-generated-name-store!
    (&mut (array-ref intern-active-core 0))
    name
    true
    module-id
    base-id))

(define (intern-core-generated-dotted-name!
  [core : (&mut core CompilerInternCore)]
  [name : (& str)]
  [first-dot : i64]
  [leading-dot-id : i64]
  [dotted-prefix-id : i64]
  [dotted-tail-id : i64]) : i64
  (let
    [id : i64 (intern-core-generated-name-store! core name false -1 -1)]
    [gen-idx : i64 (- (- (intern-capacity) 1) id)]
    [seg : (&mut core InternGeneratedSegment)
      (&mut
        (array-ref
          core.generated-segments
          (shr gen-idx (intern-generated-segment-shift))))]
    [off : i64 (bit-and gen-idx (intern-generated-segment-mask))]
    (set! (array-ref seg.first-dot-slots off) (cast first-dot : i32))
    (set!
      (array-ref seg.leading-dot-id-slots off)
      (intern-id-slot-encode leading-dot-id))
    (set!
      (array-ref seg.dotted-prefix-id-slots off)
      (intern-id-slot-encode dotted-prefix-id))
    (set!
      (array-ref seg.base-id-slots off)
      (intern-id-slot-encode dotted-tail-id))
    id))

(define (intern-generated-dotted-name
  [name : (& str)]
  [leading-dot-id : i64]
  [dotted-prefix-id : i64]
  [dotted-tail-id : i64]) : i64
  (let
    [first-dot : i64 (intern-private-first-dot name)]
    (if (or
      (< first-dot 1)
      (< leading-dot-id 0)
      (< dotted-prefix-id 0)
      (< dotted-tail-id 0))
      (abort.compiler-abort
        "tl: compiler_intern.intern-generated-dotted-name: invalid dotted name component\n")
      (intern-core-generated-dotted-name!
        (&mut (array-ref intern-active-core 0))
        name
        first-dot
        leading-dot-id
        dotted-prefix-id
        dotted-tail-id))))

(define (intern-core-generated-canonical-simple!
  [core : (&mut core CompilerInternCore)]
  [name : (& str)]) : i64
  (let
    [hash : i64 (intern-core-hash core name)]
    (intern-core-generated-canonical-name!
      core
      name
      hash
      false
      -1
      -1
      false
      -1
      -1
      -1)))

(define (intern-generated-canonical-name [name : String]) : i64
  (intern-core-generated-canonical-simple!
    (&mut (array-ref intern-active-core 0))
    (& name)))

(define (intern-generated-canonical-name-existing [name : String]) : i64
  (intern-core-generated-canonical-existing
    (& (array-ref intern-active-core 0))
    (& name)
    true))

(define (intern-core-generated-canonical-qualified!
  [core : (&mut core CompilerInternCore)]
  [name : (& str)]
  [module-id : i64]
  [base-id : i64]) : i64
  (let
    [hash : i64
      (bit-xor
        (intern-core-hash core name)
        (bit-xor
          4611686018427387904
          (bit-xor (shl module-id 1) (shl base-id 18))))]
    (intern-core-generated-canonical-name!
      core
      name
      hash
      true
      module-id
      base-id
      false
      -1
      -1
      -1)))

(define (intern-generated-canonical-qualified-name
  [name : String]
  [module-id : i64]
  [base-id : i64]) : i64
  (when
    (or (< module-id 0) (< base-id 0))
    (abort.compiler-abort
      "tl: compiler_intern.intern-generated-canonical-qualified-name: invalid qualified name component\n"))
  (intern-core-generated-canonical-qualified!
    (&mut (array-ref intern-active-core 0))
    (& name)
    module-id
    base-id))

(define (intern-core-generated-canonical-dotted!
  [core : (&mut core CompilerInternCore)]
  [name : (& str)]
  [leading-dot-id : i64]
  [dotted-prefix-id : i64]
  [dotted-tail-id : i64]) : i64
  (let
    [hash : i64 (intern-core-hash core name)]
    (intern-core-generated-canonical-name!
      core
      name
      hash
      false
      -1
      -1
      true
      leading-dot-id
      dotted-prefix-id
      dotted-tail-id)))

(define (intern-generated-canonical-dotted-name
  [name : String]
  [leading-dot-id : i64]
  [dotted-prefix-id : i64]
  [dotted-tail-id : i64]) : i64
  (when
    (or
      (< (intern-private-first-dot (& name)) 0)
      (< leading-dot-id 0)
      (< dotted-prefix-id 0)
      (< dotted-tail-id 0))
    (abort.compiler-abort
      "tl: compiler_intern.intern-generated-canonical-dotted-name: invalid dotted name component\n"))
  (intern-core-generated-canonical-dotted!
    (&mut (array-ref intern-active-core 0))
    (& name)
    leading-dot-id
    dotted-prefix-id
    dotted-tail-id))

(define (intern-generated-canonical-lookup [name : String]) : InternLookup
  (let
    [found : i64
      (intern-core-generated-canonical-existing
        (& (array-ref intern-active-core 0))
        (& name)
        false)]
    (if (< found 0)
      (InternLookupMissing)
      (InternLookupFound found))))

;; --- Global source interning, lookup, and rendering APIs ---
(define (intern-reset!) : unit
  (intern-core-reset! (&mut (array-ref intern-active-core 0))))

(define (intern-reset-to! [mark : i64]) : unit
  (intern-core-reset-to! (&mut (array-ref intern-active-core 0)) mark))

(define (intern [name : String]) : i64
  (unless
    (unsafe
      (deref (intern-active-core-ptr)).map-ready)
    (intern-core-reset! (&mut (array-ref intern-active-core 0))))
  (let
    [core-ptr : (Ptr CompilerInternCore) (intern-active-core-ptr)]
    (when
      (unsafe
        (deref core-ptr).name-cache-ready)
      (let
        [cached-id : i64
          (unsafe
            (deref core-ptr).name-cache-id)]
        (when
          (<
            (cast cached-id : u64)
            (cast
              (unsafe
                (deref core-ptr).pool-count)
              : u64))
          (let
            [cached-str : String
              (intern-source-fast-read core-ptr source-slots String cached-id)]
            (when
              (intern-private-string-eq (& cached-str) (& name))
              (return cached-id))))))
    (cfg
      compile-profile
      (intern-profile-note-intern
        (unsafe
          (deref core-ptr).profile-metrics-address)))
    (let
      [id : i64
        (intern-core-intern-ready!
          (&mut (array-ref intern-active-core 0))
          (& name))]
      (let
        [mut-ptr : (MutPtr CompilerInternCore) (intern-active-core-mut-ptr)]
        (unsafe
          (set! (deref mut-ptr).name-cache-id id)
          (set! (deref mut-ptr).name-cache-ready true)))
      id)))

(define (intern-slice [text : (& text str)] [start : i64] [len : i64]) : i64
  (unless
    (unsafe
      (deref (intern-active-core-ptr)).map-ready)
    (intern-core-reset! (&mut (array-ref intern-active-core 0))))
  (intern-core-intern-slice-ready!
    (&mut (array-ref intern-active-core 0))
    text
    start
    len))

(define (intern-source-slice [text : (& text str)] [start : i64] [len : i64]) : i64
  (cfg
    compile-profile
    (let
      [metrics : u64
        (unsafe
          (deref (intern-active-core-ptr)).profile-metrics-address)]
      (intern-profile-add! metrics intern-profile-source-symbol-metric 1)
      (intern-profile-add!
        metrics
        intern-profile-source-symbol-bytes-metric
        len)))
  (intern-slice text start len))

(define (intern-source-slice-id [text : (& text str)] [start : i64] [len : i64]) : InternId
  (intern-id-from-renderable (intern-source-slice text start len)))

(define (intern-core-lookup-content
  [core : (& core CompilerInternCore)]
  [name : (& str)]) : InternLookup
  (cfg
    compile-profile
    (intern-profile-note-lookup core.profile-metrics-address))
  (intern-core-lookup core name))

(define (intern-lookup-content [name : String]) : InternLookup
  (intern-core-lookup-content (& (array-ref intern-active-core 0)) (& name)))

(define (intern-lookup [name : String]) : InternLookup
  (if (unsafe
    (deref (intern-active-core-ptr)).map-ready)
    (intern-lookup-content name)
    (InternLookupMissing)))

;; --- Source-name session APIs ---
(define (intern-source-name-session-make
  [core-cell : (& core-cell (__tl_dyn-array CompilerInternCore))]
  [reset-generation-cell : (& reset-generation-cell (__tl_dyn-array i64))]
  [structural-table-cell
    : (& structural-table-cell (__tl_dyn-array InternStructuralTable))]
  [table-id : i64]
  [reset-generation : i64]
  [source-count : i64]) : InternSourceNameSession
  (let
    [core : (& core-cell CompilerInternCore) (& (array-ref core-cell 0))]
    (InternSourceNameSession
      (owned_view.compiler-owned-reference-shared-view (& core.table-id-cell))
      (owned_view.compiler-owned-reference-shared-view reset-generation-cell)
      (owned_view.compiler-owned-reference-shared-view core-cell)
      (owned_view.compiler-owned-reference-shared-view structural-table-cell)
      table-id
      reset-generation
      source-count
      (__tl-project-field (array-ref structural-table-cell 0) owner))))

(define (intern-source-name-session-from-state
  [state : (& state InternCompatState)]) : InternSourceNameSession
  (intern-source-name-session-make
    (& state.core)
    (& state.reset-generation)
    (& state.structural-table-cell)
    (intern-compat-state-table-id state)
    (intern-compat-state-generation state)
    (intern-compat-state-pool-len state)))

(define (intern-source-name-session-capture-active) : InternSourceNameSession
  (intern-source-name-session-make
    (& intern-active-core)
    (& (array-ref intern-active-core 0).reset-generation-cell)
    (& (array-ref intern-active-core 0).structural-table-cell)
    (array-ref (array-ref intern-active-core 0).table-id-cell 0)
    (array-ref intern-active-core 0).reset-generation
    (array-ref intern-active-core 0).pool-count))

(define (intern-source-name-session-handle [session : InternSourceNameSession]) : InternSourceNameSessionHandle
  (in-arena
    (unsafe
      (arena.from-raw-handle (intern-persistent-arena-handle)))
    (let
      [cell : (__tl_dyn-array InternSourceNameSession)
        (__tl_make-array InternSourceNameSession 1)]
      (set! (array-ref cell 0) session)
      (InternSourceNameSessionHandle
        (cast
          (unsafe
            (ptr->int
              (ptr-cast (__tl_array-data cell) : (Ptr InternSourceNameSession))))
          : i64)))))

(define (intern-source-name-session-handle-from-state
  [state : (& state InternCompatState)]) : InternSourceNameSessionHandle
  (let
    [cell : (__tl_dyn-array InternSourceNameSession)
      (__tl_make-array InternSourceNameSession 1)]
    (set! (array-ref cell 0) (intern-source-name-session-from-state state))
    (InternSourceNameSessionHandle
      (cast
        (unsafe
          (ptr->int
            (ptr-cast (__tl_array-data cell) : (Ptr InternSourceNameSession))))
        : i64))))

(define (intern-source-name-session-handle-session
  [handle : InternSourceNameSessionHandle]) : InternSourceNameSession
  (unsafe
    (ptr-read
      (int->ptr (cast handle.address : u64) : (Ptr InternSourceNameSession)))))

(define (intern-source-name-session-str
  [session : (& session InternSourceNameSession)]
  [id : i64]) : String
  (intern-core-str-at (intern-core-cell-ptr session.core) id))

(define (intern-source-name-session-handle-core-ptr
  [handle : InternSourceNameSessionHandle]) : (Ptr CompilerInternCore)
  (unsafe
    (ptr-cast
      (__tl_array-data
        (deref
          (int->ptr (cast handle.address : u64) : (Ptr InternSourceNameSession))).core)
      : (Ptr CompilerInternCore))))

(define (intern-source-name-session-handle-str
  [handle : InternSourceNameSessionHandle]
  [id : i64]) : String
  (intern-core-str-at (intern-source-name-session-handle-core-ptr handle) id))

(define (intern-source-name-session-handle-capacity
  [handle : InternSourceNameSessionHandle]) : i64
  (if (<= handle.address 0)
    0
    (intern-capacity)))

(define (intern-source-name-session-handle-qualified?
  [handle : InternSourceNameSessionHandle]
  [id : i64]) : bool
  (intern-core-qualified?
    (intern-source-name-session-handle-core-ptr handle)
    id))

(define (intern-source-name-session-handle-qualified-base-id
  [handle : InternSourceNameSessionHandle]
  [id : i64]) : i64
  (intern-core-base-id (intern-source-name-session-handle-core-ptr handle) id))

(define (intern-source-name-session-handle-dotted?
  [handle : InternSourceNameSessionHandle]
  [id : i64]) : bool
  (>=
    (intern-core-first-dot
      (intern-source-name-session-handle-core-ptr handle)
      id)
    0))

(define (intern-source-name-session-handle-first-dot
  [handle : InternSourceNameSessionHandle]
  [id : i64]) : i64
  (intern-core-first-dot (intern-source-name-session-handle-core-ptr handle) id))

(define (intern-source-name-session-handle-leading-dot-id
  [handle : InternSourceNameSessionHandle]
  [id : i64]) : i64
  (intern-core-leading-dot-id
    (intern-source-name-session-handle-core-ptr handle)
    id))

(define (intern-source-name-session-handle-dotted-final-id
  [handle : InternSourceNameSessionHandle]
  [id : i64]) : i64
  (intern-core-dotted-final-id
    (intern-source-name-session-handle-core-ptr handle)
    id))

(define (intern-source-name-session-handle-table-id
  [handle : InternSourceNameSessionHandle]) : i64
  (unsafe
    (deref
      (int->ptr (cast handle.address : u64) : (Ptr InternSourceNameSession))).table-id))

(define (intern-source-name-session-handle-reset-generation
  [handle : InternSourceNameSessionHandle]) : i64
  (unsafe
    (deref
      (int->ptr (cast handle.address : u64) : (Ptr InternSourceNameSession))).reset-generation))

(define (intern-source-name-session-capture-active-handle) : InternSourceNameSessionHandle
  (intern-source-name-session-handle
    (intern-source-name-session-capture-active)))

(define (intern-source-name-session-identity
  [session : (& session InternSourceNameSession)]
  [id : i64]) : InternSyntaxTextIdentity
  (InternSyntaxTextIdentity session.table-id session.reset-generation id))

(define (intern-source-name-session-lookup
  [session : (& session InternSourceNameSession)]
  [name : (& name str)]) : InternLookup
  (let
    [core : (& session CompilerInternCore) (& (array-ref session.core 0))]
    [capacity : i64 (array-length core.map-id-slots)]
    (if (or (not core.map-ready) (= capacity 0))
      (InternLookupMissing)
      (let
        [hash : i64 (intern-hash name)]
        [mask : i64 (- capacity 1)]
        [cursor : i64 (bit-and hash mask)]
        (for [steps (iterator.range 0 capacity)]
          (let
            [stored : InternSlotId (array-ref core.map-id-slots cursor)]
            (if (intern-id-slot-empty? stored)
              (return (InternLookupMissing))
              (let
                [slot-id : i64 (intern-id-slot-decode stored)]
                (if (and
                  (= (array-ref core.map-hash-slots cursor) hash)
                  (intern-private-string-eq
                    (& (intern-core-source-str-unchecked core slot-id))
                    name))
                  (if (< slot-id session.source-count)
                    (return (InternLookupFound slot-id))
                    (return (InternLookupMissing)))
                  (set! cursor (bit-and (+ cursor 1) mask)))))))
        (InternLookupMissing)))))

(define (intern-source-name-session-resolve
  [session : (& session InternSourceNameSession)]
  [identity : InternSyntaxTextIdentity]
  [text : (& str)]) : InternSourceNameResolution
  (cond
    [(!= identity.table-id session.table-id) (WrongOwner)]
    [(!= (array-ref session.table-id-cell 0) session.table-id) (WrongOwner)]
    [(!= identity.reset-generation session.reset-generation) (StaleGeneration)]
    [(!= (array-ref session.reset-generation-cell 0) session.reset-generation)
      (StaleGeneration)]
    [(not (intern-renderable-id? identity.id)) (InvalidIdentity)]
    [(< identity.id session.source-count) (ParsedIdentity identity.id)]
    [else
      (GeneratedIdentity
        identity.id
        (intern-source-name-session-lookup session text))]))

;; --- Global render & metadata query APIs ---
(define (intern-str-slow [id : i64]) : String
  (if (>= (cast id : u64) (cast (intern-capacity) : u64))
    (intern-runtime-abort-string
      "tl: intern-str: id outside the intern pool (render structural keys through their session)\n")
    (let
      [core-ptr : (Ptr CompilerInternCore) (intern-active-core-ptr)]
      (cfg
        compile-profile
        (intern-profile-add!
          (unsafe
            (deref core-ptr).profile-metrics-address)
          intern-profile-render-metric
          1))
      (intern-core-str-generated core-ptr id))))

(define (intern-str [id : i64]) : String
  (let
    [core-ptr : (Ptr CompilerInternCore) (intern-active-core-ptr)]
    (if (<
      (cast id : u64)
      (cast
        (unsafe
          (deref core-ptr).pool-count)
        : u64))
      (begin
        (cfg
          compile-profile
          (intern-profile-add!
            (unsafe
              (deref core-ptr).profile-metrics-address)
            intern-profile-render-metric
            1))
        (intern-source-fast-read core-ptr source-slots String id))
      (intern-str-slow id))))

(define (intern-id-str [id : InternId]) : String
  (intern-str (intern-id-value id)))

(define (intern-colon-keyword-id? [id : i64]) : bool
  (let
    [text : String (intern-str id)]
    (and
      (> (intern-private-string-length (& text)) 1)
      (= (intern-private-string-ref (& text) 0) ':'))))

(define (intern-syntax-name-text-or [id : i64] [fallback : String]) : String
  (let
    [source-id : i64 (intern-syntax-source-name-id-or id -1)]
    (if (>= source-id 0)
      (intern-str source-id)
      fallback)))

(define (intern-syntax-id-text [id : InternSyntaxId]) : String
  (intern-id-str (intern-syntax-id-renderable id)))

(define (intern-qualified? [id : i64]) : bool
  (intern-core-qualified? (intern-active-core-ptr) id))

(define (intern-macro-global-name-id? [id : i64]) : bool
  (=
    (intern-core-macro-prefix-class (intern-active-core-ptr) id)
    (cast (intern-macro-prefix-class-global) : u8)))

(define (intern-macro-local-name-id? [id : i64]) : bool
  (=
    (intern-core-macro-prefix-class (intern-active-core-ptr) id)
    (cast (intern-macro-prefix-class-local) : u8)))

(define (intern-macro-template-name-id? [id : i64]) : bool
  (=
    (intern-core-macro-prefix-class (intern-active-core-ptr) id)
    (cast (intern-macro-prefix-class-template) : u8)))

(define (intern-qualified-last-slash [id : i64]) : i64
  (intern-core-last-slash (intern-active-core-ptr) id))

(define (intern-first-dot [id : i64]) : i64
  (intern-core-first-dot (intern-active-core-ptr) id))

(define (intern-leading-dot-id [id : i64]) : i64
  (let
    [core-ptr : (Ptr CompilerInternCore) (intern-active-core-ptr)]
    (if (<
      (cast id : u64)
      (cast
        (unsafe
          (deref core-ptr).pool-count)
        : u64))
      (intern-source-fast-slot-id core-ptr source-leading-dot-id-slots id)
      (intern-core-leading-dot-id-generated core-ptr id))))

(define (intern-dotted-prefix-id [id : i64]) : i64
  (let
    [core-ptr : (Ptr CompilerInternCore) (intern-active-core-ptr)]
    (if (<
      (cast id : u64)
      (cast
        (unsafe
          (deref core-ptr).pool-count)
        : u64))
      (intern-source-fast-slot-id core-ptr source-dotted-prefix-id-slots id)
      (intern-core-dotted-prefix-id-generated core-ptr id))))

(define (intern-dotted-tail-id [id : i64]) : i64
  (intern-core-dotted-tail-id (intern-active-core-ptr) id))

(define (intern-dotted-final-id [id : i64]) : i64
  (intern-core-dotted-final-id (intern-active-core-ptr) id))

(define (intern-dotted? [id : i64]) : bool
  (let
    [core-ptr : (Ptr CompilerInternCore) (intern-active-core-ptr)]
    (if (<
      (cast id : u64)
      (cast
        (unsafe
          (deref core-ptr).pool-count)
        : u64))
      (>=
        (intern-source-fast-read core-ptr source-first-dot-slots i32 id)
        (cast 0 : i32))
      (intern-core-dotted-generated? core-ptr id))))

(define (intern-qualified-module-id [id : i64]) : i64
  (let
    [core-ptr : (Ptr CompilerInternCore) (intern-active-core-ptr)]
    (if (<
      (cast id : u64)
      (cast
        (unsafe
          (deref core-ptr).pool-count)
        : u64))
      (intern-source-fast-slot-id core-ptr source-module-id-slots id)
      (intern-core-module-id-generated core-ptr id))))

(define (intern-qualified-base-id [id : i64]) : i64
  (let
    [core-ptr : (Ptr CompilerInternCore) (intern-active-core-ptr)]
    (if (<
      (cast id : u64)
      (cast
        (unsafe
          (deref core-ptr).pool-count)
        : u64))
      (intern-source-fast-slot-id core-ptr source-base-id-slots id)
      (intern-core-base-id-generated core-ptr id))))

(define (intern-qualified-base [id : i64]) : String
  (intern-str (intern-qualified-base-id id)))

;; --- Macro-expansion provenance frames -------------------------------------
(defstruct InternExpansionFrame
  (previous i64)
  (invocation-path-id i64)
  (start-line i64)
  (start-column i64)
  (end-line i64)
  (end-column i64)
  (origin-path-id i64)
  (macro-name-id i64)
  (bytes i64))

(define intern-expansion-segment-capacity : i64
  128)

;; Read-only synced mirror globals retained for external LSP frame tests.
(define intern-expansion-arena : i64
  0)
(define intern-expansion-count : i64
  0)

(defstruct InternExpansionState
  (first (__tl_dyn-array InternExpansionFrame))
  (current (__tl_dyn-array InternExpansionFrame))
  (segments-static (__tl_dyn-array i64))
  (segments (__tl_dyn-array i64))
  (arena i64)
  (used i64)
  (count i64)
  (generation i64)
  (last-id i64)
  (last-bytes i64))

(define (intern-expansion-state-new) : (__tl_dyn-array InternExpansionState)
  (let
    [first : (__tl_dyn-array InternExpansionFrame)
      (__tl_make-array InternExpansionFrame intern-expansion-segment-capacity)]
    [current : (__tl_dyn-array InternExpansionFrame)
      (unsafe
        (ptr-read (ptr-addr-of first)))]
    [segments-static : (__tl_dyn-array i64) (__tl_make-array i64 64)]
    [segments : (__tl_dyn-array i64)
      (unsafe
        (ptr-read (ptr-addr-of segments-static)))]
    [cell : (__tl_dyn-array InternExpansionState)
      (__tl_make-array InternExpansionState 1)]
    (set!
      (array-ref segments-static 0)
      (cast (intern-i64-array-address first) : i64))
    (set!
      (array-ref cell 0)
      (InternExpansionState first current segments-static segments 0 0 0 1 0 0))
    cell))

(define intern-expansion-state : (__tl_dyn-array InternExpansionState)
  (intern-expansion-state-new))

(defstruct InternExpansionCheckpoint
  (generation i64)
  (count i64)
  (used i64)
  (current (__tl_dyn-array InternExpansionFrame))
  (segments (__tl_dyn-array i64))
  (owner i64)
  (mark i64))

(define (intern-expansion-state-checkpoint [st : (& st InternExpansionState)]) : InternExpansionCheckpoint
  (InternExpansionCheckpoint
    st.generation
    st.count
    st.used
    (owned_view.compiler-owned-reference-shared-view (& st.current))
    (owned_view.compiler-owned-reference-shared-view (& st.segments))
    st.arena
    (if (= st.arena 0)
      0
      (in-arena
        (unsafe
          (arena.from-raw-handle st.arena))
        (tl_region_mark)))))

(define (intern-expansion-checkpoint) : InternExpansionCheckpoint
  (intern-expansion-state-checkpoint (& (array-ref intern-expansion-state 0))))

(define (intern-expansion-state-rollback!
  [st : (&mut st InternExpansionState)]
  [saved : InternExpansionCheckpoint]) : unit
  (when
    (and (= saved.generation st.generation) (< saved.count st.count))
    (set! st.current saved.current)
    (set! st.segments saved.segments)
    (set! st.count saved.count)
    (set! intern-expansion-count saved.count)
    (set! st.used saved.used)
    (set! st.last-id 0)
    (set! st.last-bytes 0)
    (when
      (> st.arena 0)
      (if (= saved.owner 0)
        (begin
          (unsafe
            (tl_arena_destroy st.arena))
          (set! st.arena 0)
          (set! intern-expansion-arena 0))
        (in-arena
          (unsafe
            (arena.from-raw-handle saved.owner))
          (unsafe
            (tl_region_reset saved.mark)))))))

(define (intern-expansion-rollback! [saved : InternExpansionCheckpoint]) : unit
  (intern-expansion-state-rollback!
    (&mut (array-ref intern-expansion-state 0))
    saved))

(defmacro (intern-expansion-state-ptr) : (Ptr InternExpansionState)
  `(unsafe
    (ptr-cast
      (__tl_array-data intern-expansion-state)
      : (Ptr InternExpansionState))))

(define (intern-expansion-none) : i64
  0)

(define (intern-expansion-live? [id : i64]) : bool
  (and
    (> id 0)
    (=
      (shr id 32)
      (unsafe
        (deref (intern-expansion-state-ptr)).generation))))

(define (intern-expansion-int-bytes [value : i64]) : i64
  (if (< value 0)
    (let
      [remaining : i64 value]
      [digits : i64 2]
      (while (<= remaining -10)
        (set! remaining (/ remaining 10))
        (set! digits (+ digits 1)))
      digits)
    (cond
      [(< value 10) 1]
      [(< value 100) 2]
      [(< value 1000) 3]
      [(< value 10000) 4]
      [(< value 100000) 5]
      [(< value 1000000) 6]
      [(< value 10000000) 7]
      [(< value 100000000) 8]
      [(< value 1000000000) 9]
      [(< value 10000000000) 10]
      [(< value 100000000000) 11]
      [(< value 1000000000000) 12]
      [(< value 10000000000000) 13]
      [(< value 100000000000000) 14]
      [(< value 1000000000000000) 15]
      [(< value 10000000000000000) 16]
      [(< value 100000000000000000) 17]
      [(< value 1000000000000000000) 18]
      [else 19])))

(define (intern-expansion-frame-bytes
  [invocation-path-id : i64]
  [start-line : i64]
  [start-column : i64]
  [end-line : i64]
  [end-column : i64]
  [origin-path-id : i64]
  [macro-name-id : i64]) : i64
  (+
    7
    (+
      (intern-expansion-int-bytes invocation-path-id)
      (+
        (intern-expansion-int-bytes start-line)
        (+
          (intern-expansion-int-bytes start-column)
          (+
            (intern-expansion-int-bytes end-line)
            (+
              (intern-expansion-int-bytes end-column)
              (+
                (intern-expansion-int-bytes origin-path-id)
                (intern-expansion-int-bytes macro-name-id)))))))))

(define (intern-expansion-state-next-segment!
  [st : (&mut st InternExpansionState)]) : unit
  (let
    [segment-index : i64 (/ st.count intern-expansion-segment-capacity)]
    (when
      (= st.arena 0)
      (set! st.arena (tl_arena_make))
      (set! intern-expansion-arena st.arena))
    (let
      [enclosing : i64 (tl_arena_current)]
      [_switch : unit
        (unsafe
          (tl_arena_set st.arena))]
      [_grow : unit
        (when
          (>= segment-index (array-length st.segments))
          (let
            [old-length : i64 (array-length st.segments)]
            [grown : (__tl_dyn-array i64)
              (__tl_make-array i64 (* 2 old-length))]
            [index : i64 0]
            (while (< index old-length)
              (set! (array-ref grown index) (array-ref st.segments index))
              (+= index 1))
            (set! st.segments grown)))]
      [segment : (__tl_dyn-array InternExpansionFrame)
        (__tl_make-array InternExpansionFrame intern-expansion-segment-capacity)]
      [_restore : unit
        (unsafe
          (tl_arena_set enclosing))]
      (set!
        (array-ref st.segments segment-index)
        (cast
          (unsafe
            (ptr->int (__tl_array-data segment)))
          : i64))
      (set! st.current segment)
      (set! st.used 0))))

(define (intern-expansion-next-segment!) : unit
  (intern-expansion-state-next-segment!
    (&mut (array-ref intern-expansion-state 0))))

(define (intern-expansion-push
  [previous : i64]
  [invocation-path-id : i64]
  [start-line : i64]
  [start-column : i64]
  [end-line : i64]
  [end-column : i64]
  [origin-path-id : i64]
  [macro-name-id : i64]) : i64
  (let
    [st-ptr : (MutPtr InternExpansionState)
      (unsafe
        (ptr-cast
          (__tl_array-data intern-expansion-state)
          : (MutPtr InternExpansionState)))]
    (when
      (>=
        (unsafe
          (deref st-ptr).used)
        (array-length
          (unsafe
            (deref st-ptr).current)))
      (intern-expansion-next-segment!))
    (let
      [previous-bytes : i64
        (if (=
          previous
          (unsafe
            (deref st-ptr).last-id))
          (unsafe
            (deref st-ptr).last-bytes)
          (intern-expansion-bytes previous))]
      [index : i64
        (unsafe
          (deref st-ptr).used)]
      [bytes : i64
        (+
          previous-bytes
          (intern-expansion-frame-bytes
            invocation-path-id
            start-line
            start-column
            end-line
            end-column
            origin-path-id
            macro-name-id))]
      [next-count : i64
        (+
          (unsafe
            (deref st-ptr).count)
          1)]
      [new-id : i64
        (bit-or
          (shl
            (unsafe
              (deref st-ptr).generation)
            32)
          next-count)]
      (unsafe
        (ptr-write!
          (ptr-offset
            (ptr-cast
              (__tl_array-data (deref st-ptr).current)
              : (MutPtr InternExpansionFrame))
            index)
          (InternExpansionFrame
            previous
            invocation-path-id
            start-line
            start-column
            end-line
            end-column
            origin-path-id
            macro-name-id
            bytes))
        (set! (deref st-ptr).used (+ index 1))
        (set! (deref st-ptr).count next-count)
        (set! (deref st-ptr).last-id new-id)
        (set! (deref st-ptr).last-bytes bytes))
      (set! intern-expansion-count next-count)
      new-id)))

(defmacro (intern-expansion-frame-ptr [id : Expr]) : Expr
  `(let
    [st-ptr : (Ptr InternExpansionState) (intern-expansion-state-ptr)]
    [intern-expansion-frame-id : i64 ,id]
    [intern-expansion-frame-index : i64
      (- (bit-and intern-expansion-frame-id 4294967295) 1)]
    (if (or
      (!=
        (shr intern-expansion-frame-id 32)
        (unsafe
          (deref st-ptr).generation))
      (>=
        (cast intern-expansion-frame-index : u64)
        (cast
          (unsafe
            (deref st-ptr).count)
          : u64)))
      (ptr-null : (Ptr InternExpansionFrame))
      (unsafe
        (ptr-offset
          (int->ptr
            (cast
              (ptr-read
                (ptr-offset
                  (ptr-cast
                    (__tl_array-data (deref st-ptr).segments)
                    : (Ptr i64))
                  (shr intern-expansion-frame-index 7)))
              : u64)
            : (Ptr InternExpansionFrame))
          (bit-and intern-expansion-frame-index 127))))))

(define (intern-expansion-at [id : i64]) : InternExpansionFrame
  (let
    [frame : (Ptr InternExpansionFrame) (intern-expansion-frame-ptr id)]
    (if (ptr-null? frame)
      (InternExpansionFrame 0 0 0 0 0 0 0 0 0)
      (unsafe
        (ptr-read frame)))))

(define (intern-expansion-bytes [id : i64]) : i64
  (if (= id 0)
    0
    (let
      [st-ptr : (Ptr InternExpansionState) (intern-expansion-state-ptr)]
      (if (=
        id
        (unsafe
          (deref st-ptr).last-id))
        (unsafe
          (deref st-ptr).last-bytes)
        (let
          [frame : (Ptr InternExpansionFrame) (intern-expansion-frame-ptr id)]
          (if (ptr-null? frame)
            0
            (unsafe
              (deref frame).bytes)))))))

(define (intern-expansion-equal? [left : i64] [right : i64]) : bool
  (if (= left right)
    true
    (if (or
      (not (intern-expansion-live? left))
      (not (intern-expansion-live? right)))
      false
      (let
        [left-frame : InternExpansionFrame (intern-expansion-at left)]
        [right-frame : InternExpansionFrame (intern-expansion-at right)]
        (and
          (= left-frame.bytes right-frame.bytes)
          (= left-frame.invocation-path-id right-frame.invocation-path-id)
          (= left-frame.start-line right-frame.start-line)
          (= left-frame.start-column right-frame.start-column)
          (= left-frame.end-line right-frame.end-line)
          (= left-frame.end-column right-frame.end-column)
          (= left-frame.origin-path-id right-frame.origin-path-id)
          (= left-frame.macro-name-id right-frame.macro-name-id)
          (intern-expansion-equal? left-frame.previous right-frame.previous))))))

(define (intern-expansion-state-reset! [st : (&mut st InternExpansionState)]) : unit
  (set! st.last-id 0)
  (set! st.last-bytes 0)
  (when
    (!= st.arena 0)
    (unsafe
      (tl_arena_destroy st.arena)))
  (set! st.arena 0)
  (set! intern-expansion-arena 0)
  (set!
    st.current
    (owned_view.compiler-owned-reference-shared-view (& st.first)))
  (set!
    st.segments
    (owned_view.compiler-owned-reference-shared-view (& st.segments-static)))
  (set! st.used 0)
  (set! st.count 0)
  (set! intern-expansion-count 0)
  (set! st.generation (+ st.generation 1)))

(define (intern-expansion-reset!) : unit
  (intern-expansion-state-reset! (&mut (array-ref intern-expansion-state 0))))

(cfg
  compile-profile
  (define (intern-core-structural-records-arena-handle
    [core : (& core CompilerInternCore)]) : i64
    (if (> (array-length core.structural-table-cell) 0)
      (__tl-project-field
        (array-ref core.structural-table-cell 0)
        records-arena)
      0)))

(cfg
  compile-profile
  (define (intern-structural-records-arena-handle) : i64
    (intern-core-structural-records-arena-handle
      (& (array-ref intern-active-core 0)))))

(cfg
  compile-profile
  (define (intern-core-structural-map-arena-handle
    [core : (& core CompilerInternCore)]) : i64
    (if (> (array-length core.structural-table-cell) 0)
      (__tl-project-field (array-ref core.structural-table-cell 0) map-arena)
      0)))

(cfg
  compile-profile
  (define (intern-structural-map-arena-handle) : i64
    (intern-core-structural-map-arena-handle
      (& (array-ref intern-active-core 0)))))

(cfg
  compile-profile
  (define (intern-expansion-arena-handle) : i64
    intern-expansion-arena))