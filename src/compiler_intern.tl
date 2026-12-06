;; compiler_intern.tl - process-global string interning table for identifiers.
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
(import compiler_owned_view as owned_view)
(cfg (any compile-profile test) (import compiler_profile_counters as counters))

;; The table is PERSISTENT for a compile (ids stay valid across the loader's
;; per-file parse-arena destroy -- ids are integers, so they survive); it resets
;; between compiles (REPL/LSP and single-source smoke compiles) via intern-reset!.
;; It mirrors the node pools: two plain mutable globals (id->String array + count)
;; plus a fixed open-addressing dedup table, all PRE-SIZED so neither ever grows
;; (a grow! reassigns a global in the inlined hot path -> opt2 miscompile).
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
;; renderable names. The compiler call graph still exposes some i64 boundaries
;; while the public `InternId` distinction migrates outward from this
;; authoritative table.
(import stdlib.arena)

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

;; A few compatibility snapshots intentionally share the live process-global
;; intern storage. Require an explicit raw-pointer read for those shallow views;
;; ordinary non-Copy global reads remain rejected.
(defmacro (intern-global-shared-view [place : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-addr-of ,place))))

(defmacro (intern-array-shared-view [items : Expr] [index : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-offset (__tl_array-data ,items) ,index))))

(define (intern-private-string-length [text : (& text str)]) : i64
  (__tl_string_length text))

(define (intern-private-string-ref [text : (& text str)] [index : i64]) : char
  (__tl_string_ref text index))

(define (intern-private-string-eq [left : (& left str)] [right : (& right str)]) : bool
  (let
    [left-len : i64 (__tl_string_length left)]
    [right-len : i64 (__tl_string_length right)]
    (if (not (= left-len right-len))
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

(defmacro (intern-private-string-eq-places [left : Expr] [right : Expr]) : bool
  `(let
    [left-len : i64 (__tl_string_length ,left)]
    [right-len : i64 (__tl_string_length ,right)]
    (if (not (= left-len right-len))
      false
      (unsafe
        (let
          [lp : (Ptr u8) (string-data (& ,left))]
          [rp : (Ptr u8) (string-data (& ,right))]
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
                  (set! i (+ i 1))
                  (set! same false)))
              (if same
                (let
                  [j : i64 (* words 8)]
                  (while (and same (< j left-len))
                    (if (=
                      (cast (ptr-read (ptr-offset lp j)) : i64)
                      (cast (ptr-read (ptr-offset rp j)) : i64))
                      (set! j (+ j 1))
                      (set! same false)))
                  same)
                false))))))))

;: Capacity must stay a power of two so the bucket index is a mask, not a modulo.
;: It also bounds one compile's live ids: source ids grow up from 0 and generated
;: ids grow down from capacity-1, so the two lanes together must fit.
;: Structural identities no longer constrain this value: they are canonical
;: session records. Raising it still requires auditing pool storage, generated
;: lanes, and the fixed-size lookup maps. Refs #6258, #6469.
;:
;: INTERN-CAP: the root package build (`build --opt-level 0` over the
;: compiler's own closure, one process for every entry) is what fills the two
;: lanes. For that audit: every pool array is sized from this constant; the
;: generated-id map is sized with it below (intern-generated-map-capacity); the
;: structural pair cache, the AST node pool and the type dedup table carry
;: their own capacities and are not pool ids; the compact identity domains sit
;: at 2^32 and above.
(define (intern-capacity) : i64
  262144)

;; Raw compiler identities that share i64-keyed environments use fixed,
;; capacity-independent domains. The low 32-bit domain is reserved in full for
;; `InternId(u32)`, including source-handle values a future growable interner
;; may allocate beyond today's table. Cfg keys and IR-owned derived symbols get
;; one positive one-word domain apiece. These compact compiler domains stay far
;; below session structural records at 2^62; negative values remain available
;; for sentinels. The 32-bit payload also leaves safe high-bit headroom for
;; existing optimizer analyses that pack a small level or parameter index into
;; a temporary i64 derived from a symbol id.
;;
;; Keep these reservations together: compiler_cfg_core owns the first tagged
;; domain (refs #6941), while compiler_ir_types owns the second one. A producer
;; may use the low 32 bits only as a domain-local payload and must reject the
;; limit itself.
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

;; Mix before masking: the low bits of a product preserve correlations between
;; nearby ids. Take the upper word after a golden-ratio multiplication, so
;; carries from low component bits contribute to the selected slots. Callers
;; mask at most 32 bits; arithmetic shift sign extension is discarded there.
(defmacro (intern-structural-slot-mix [hash : Expr]) : i64
  `(shr (* ,hash -7046029254386353131) 32))

;; Two differently mixed direct-mapped placements share one array. A primary hit
;; keeps the cheap low-word index. Only a miss checks the mixed secondary
;; placement, and promotes a secondary hit back to the primary slot. Insertion
;; writes both placements. Reset clears both slots for every live record.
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

;; Structural compound identities are session-owned canonical records, not
;; entries in the string pool. Keep their compatibility raw-handle adapters at
;; this lowest layer while typed boundaries migrate outward.
(define (intern-composite-pair-id [left-id : i64] [right-id : i64]) : i64
  (let
    [fast-base : i64 (intern-structural-pair-fast-cache-base left-id right-id)]
    [fast-addr : u64 intern-active-structural-pair-fast-cache-address]
    [fast-raw : i64 (intern-active-i64-ref fast-addr (+ fast-base 2))]
    (if (> fast-raw 0)
      (if (= (intern-active-i64-ref fast-addr fast-base) left-id)
        (when
          (= (intern-active-i64-ref fast-addr (+ fast-base 1)) right-id)
          (return fast-raw))
        unit)
      unit)
    (intern-composite-pair-id-slow left-id right-id fast-base)))

(define (intern-composite-pair-id-slow
  [left-id : i64]
  [right-id : i64]
  [fast-base : i64]) : i64
  (let
    [cache-slot : i64 (intern-structural-pair-cache-slot left-id right-id)]
    [cached-raw : i64
      (intern-active-i64-ref
        intern-active-structural-cache-raws-address
        cache-slot)]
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
            (intern-composite-pair-id-cache-miss left-id right-id cache-slot)))
        (intern-composite-pair-id-cache-miss left-id right-id cache-slot))]
    [fast-addr : u64 intern-active-structural-pair-fast-cache-address]
    (intern-active-i64-set! fast-addr fast-base left-id)
    (intern-active-i64-set! fast-addr (+ fast-base 1) right-id)
    (intern-active-i64-set! fast-addr (+ fast-base 2) raw)
    raw))

(define (intern-composite-pair-id-cache-miss
  [left-id : i64]
  [right-id : i64]
  [primary-slot : i64]) : i64
  (let
    [cache-slot : i64
      (intern-structural-pair-cache-secondary-slot left-id right-id)]
    [cached-raw : i64
      (intern-active-i64-ref
        intern-active-structural-cache-raws-address
        cache-slot)]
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
          (intern-active-i64-set!
            intern-active-structural-cache-raws-address
            primary-slot
            cached-raw)
          (return cached-raw))))
    (let
      [raw : i64
        (intern-structural-table-intern
          (&mut intern-structural-table-cell)
          (intern-structural-kind-pair)
          left-id
          0
          right-id)]
      (intern-active-i64-set!
        intern-active-structural-cache-raws-address
        cache-slot
        raw)
      (intern-active-i64-set!
        intern-active-structural-cache-raws-address
        primary-slot
        raw)
      (set!
        intern-active-structural-len
        (__tl-project-field (array-ref intern-structural-table-cell 0) len))
      raw)))

(defmacro (intern-composite-pair-id? [id : Expr]) : bool
  `(let
    [structural-id : i64 ,id]
    [encoded-index : i64 (- structural-id intern-active-structural-prefix)]
    (and
      (> encoded-index 0)
      (<= encoded-index intern-active-structural-len)
      (=
        (cast
          (intern-active-u8-ref
            intern-active-structural-kinds-address
            (- encoded-index 1))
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

(define (intern-composite-triple-id
  [left-id : i64]
  [middle-id : i64]
  [right-id : i64]) : i64
  (let
    [cache-slot : i64
      (intern-structural-triple-cache-slot left-id middle-id right-id)]
    [cached-raw : i64
      (intern-active-i64-ref
        intern-active-structural-cache-raws-address
        cache-slot)]
    (if (> cached-raw 0)
      (let
        [cached-index : i64
          (- (bit-and cached-raw (intern-structural-key-index-mask)) 1)]
        (if (=
          (intern-active-i64-ref
            intern-active-structural-lefts-address
            cached-index)
          left-id)
          (if (=
            (intern-active-i64-ref
              intern-active-structural-middles-address
              cached-index)
            middle-id)
            (when
              (=
                (intern-active-i64-ref
                  intern-active-structural-rights-address
                  cached-index)
                right-id)
              (return cached-raw))
            unit)
          unit))
      unit)
    (intern-composite-triple-id-cache-miss
      left-id
      middle-id
      right-id
      cache-slot)))

(define (intern-composite-triple-id-cache-miss
  [left-id : i64]
  [middle-id : i64]
  [right-id : i64]
  [primary-slot : i64]) : i64
  (let
    [cache-slot : i64
      (intern-structural-triple-cache-secondary-slot left-id middle-id right-id)]
    [cached-raw : i64
      (intern-active-i64-ref
        intern-active-structural-cache-raws-address
        cache-slot)]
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
          (intern-active-i64-set!
            intern-active-structural-cache-raws-address
            primary-slot
            cached-raw)
          (return cached-raw))))
    (let
      [raw : i64
        (intern-structural-table-intern
          (&mut intern-structural-table-cell)
          (intern-structural-kind-triple)
          left-id
          middle-id
          right-id)]
      (intern-active-i64-set!
        intern-active-structural-cache-raws-address
        cache-slot
        raw)
      (intern-active-i64-set!
        intern-active-structural-cache-raws-address
        primary-slot
        raw)
      (set!
        intern-active-structural-len
        (__tl-project-field (array-ref intern-structural-table-cell 0) len))
      raw)))

(defmacro (intern-composite-triple-id? [id : Expr]) : bool
  `(let
    [structural-id : i64 ,id]
    [encoded-index : i64 (- structural-id intern-active-structural-prefix)]
    (and
      (> encoded-index 0)
      (<= encoded-index intern-active-structural-len)
      (=
        (cast
          (intern-active-u8-ref
            intern-active-structural-kinds-address
            (- encoded-index 1))
          : i64)
        (intern-structural-kind-triple)))))

(defmacro (intern-renderable-id? [id : Expr]) : bool
  `(let
    [name-id : i64 ,id]
    (and (>= name-id 0) (< name-id (intern-capacity)))))

(define (intern-colon-keyword-id? [id : i64]) : bool
  (let
    [text : String (intern-str id)]
    (and
      (> (intern-private-string-length text) 1)
      (= (intern-private-string-ref text 0) ':'))))

;; Session-free callers may decode only ordinary source-name pool ids. Every
;; structural syntax family requires compiler_intern_state's explicit owned
;; session; this boundary must never consult whichever structural table happens
;; to be installed globally.
(define (intern-syntax-source-name-id-or [id : i64] [fallback : i64]) : i64
  (if (intern-renderable-id? id)
    id
    fallback))

(define (intern-syntax-name-text-or [id : i64] [fallback : String]) : String
  (let
    [source-id : i64 (intern-syntax-source-name-id-or id -1)]
    (if (>= source-id 0)
      (intern-str source-id)
      fallback)))

(defstruct InternId
  (value u32))

(defmacro (intern-id-value [id : Expr]) : i64
  `(cast (__tl-project-field-name ,id "value") : i64))

(define (intern-id-eq? [left : InternId] [right : InternId]) : bool
  (= (intern-id-value left) (intern-id-value right)))

;; Name-bearing syntax crosses two identity domains: ordinary renderable pool
;; names and session-owned structural names used by macro hygiene and compiler
;; rewrites. Keep that mixed boundary nominal and one word. Consumers must
;; either preserve identity with `intern-syntax-id-value` or explicitly reduce
;; it to a renderable source spelling; a structural key cannot call
;; `intern-id-str` directly.
(defstruct InternSyntaxId
  (value u64))

(defmacro (intern-syntax-id-value [id : Expr]) : i64
  `(cast (__tl-project-field-name ,id "value") : i64))

(define (intern-syntax-id-eq? [left : InternSyntaxId] [right : InternSyntaxId]) : bool
  (= (intern-syntax-id-value left) (intern-syntax-id-value right)))

(define (intern-syntax-id-from-renderable [id : InternId]) : InternSyntaxId
  (InternSyntaxId (cast (intern-id-value id) : u64)))

;; Compatibility constructor for the existing mixed AST/macro fields. Missing
;; sentinels are not syntax identities; reject them at the construction edge.
(define (intern-syntax-id-from-raw [id : i64]) : InternSyntaxId
  (if (< id 0)
    (abort.compiler-abort
      "tl: compiler_intern.intern-syntax-id-from-raw: invalid syntax name ID\n")
    (InternSyntaxId (cast id : u64))))

(define (intern-syntax-id-renderable [id : InternSyntaxId]) : InternId
  (intern-id-from-renderable
    (intern-syntax-source-name-id-or (intern-syntax-id-value id) -1)))

(define (intern-syntax-id-text [id : InternSyntaxId]) : String
  (intern-id-str (intern-syntax-id-renderable id)))

(define (intern-id-from-renderable [id : i64]) : InternId
  (if (intern-renderable-id? id)
    (InternId (cast id : u32))
    (abort.compiler-abort
      "tl: compiler_intern.intern-id-from-renderable: invalid renderable name ID\n")))

;; Optional table lanes reserve zero for missing and store raw id+1. Keeping
;; this encoding nominally separate prevents a missing slot from reaching a
;; render API as if it were the source name with id zero.
(defstruct InternSlotId
  (encoded u32))

(defmacro (intern-slot-id-value [id : Expr]) : i64
  `(cast (__tl-project-field-name ,id "encoded") : i64))

;; Compact lanes reserve zero for an empty/missing slot and store id+1.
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

;: Canonical macro-hygiene name prefixes. The interner owns the spellings
;: because it classifies every pool entry against them once, when the entry is
;: recorded; downstream phases read the stored class instead of re-deriving it
;: from the rendered string on every visit.
(define (intern-macro-global-prefix) : String
  "__tl_macro_global$")

(define (intern-macro-local-prefix) : String
  "__tl_macro_local$")

(define (intern-macro-template-prefix) : String
  "__tl_macro_template$")

;; Prefix classes stored per pool entry. The three prefixes differ at index 11
;; (`g`/`l`/`t`) and none is a prefix of another, so one class per entry is
;; exact rather than a summary.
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

;; Runs once per recorded pool entry, so a plain byte scan is the right shape:
;; the query side is what has to be cheap, and it becomes a single array read.
(define (intern-private-macro-prefix-class [name : (& name str)]) : u8
  (cond
    [(intern-private-string-prefix? name (intern-macro-global-prefix))
      (cast (intern-macro-prefix-class-global) : u8)]
    [(intern-private-string-prefix? name (intern-macro-local-prefix))
      (cast (intern-macro-prefix-class-local) : u8)]
    [(intern-private-string-prefix? name (intern-macro-template-prefix))
      (cast (intern-macro-prefix-class-template) : u8)]
    [else (cast (intern-macro-prefix-class-none) : u8)]))

(define intern-pool-slots : (__tl_dyn-array String)
  (__tl_make-array String (intern-capacity)))
(define intern-pool-qualified-slots : (__tl_dyn-array bool)
  (__tl_make-array bool (intern-capacity)))
(define intern-pool-last-slash-slots : (__tl_dyn-array i32)
  (__tl_make-array i32 (intern-capacity)))
(define intern-pool-first-dot-slots : (__tl_dyn-array i32)
  (__tl_make-array i32 (intern-capacity)))
(define intern-pool-leading-dot-id-slots : (__tl_dyn-array InternSlotId)
  (__tl_make-array InternSlotId (intern-capacity)))
(define intern-pool-dotted-prefix-id-slots : (__tl_dyn-array InternSlotId)
  (__tl_make-array InternSlotId (intern-capacity)))
(define intern-pool-module-id-slots : (__tl_dyn-array InternSlotId)
  (__tl_make-array InternSlotId (intern-capacity)))
(define intern-pool-base-id-slots : (__tl_dyn-array InternSlotId)
  (__tl_make-array InternSlotId (intern-capacity)))
(define intern-pool-macro-prefix-class-slots : (__tl_dyn-array u8)
  (__tl_make-array u8 (intern-capacity)))
(define intern-pool-count : i64
  0)
(define intern-generated-next-id : i64
  (- (intern-capacity) 1))
(define intern-active-table-id-value : i64
  0)
(define intern-next-table-id : i64
  1)
(define intern-next-generation : i64
  1)
(define intern-next-structural-owner : i64
  1)

(define (intern-pool-len) : i64
  intern-pool-count)

;; Compat states can have the same reset generation. Give each table a stable
;; process-local identity so caches never infer identity from reusable storage.
(define (intern-table-id-allocate!) : i64
  (let
    [id : i64 intern-next-table-id]
    (+= intern-next-table-id 1)
    id))

(define (intern-active-table-id) : i64
  intern-active-table-id-value)

(define (intern-generation-allocate!) : i64
  (let
    [generation : i64 intern-next-generation]
    (+= intern-next-generation 1)
    generation))

(defstruct InternStructuralTable
  (owner i64)
  (kinds (__tl_dyn-array u8))
  (lefts (__tl_dyn-array i64))
  (middles (__tl_dyn-array i64))
  (rights (__tl_dyn-array i64))
  (rendered-names (__tl_dyn-array String))
  ;; Only outer generated-role records populate this lane. Structural
  ;; component records leave it at zero, so role identity is independent of
  ;; both allocation order and eventual display spelling.
  (generated-symbol-handles (__tl_dyn-array InternSlotId))
  (map-slots (__tl_dyn-array i64))
  (structural-cache-raws (__tl_dyn-array i64))
  (pair-fast-cache (__tl_dyn-array i64))
  (len i64)
  ;; Arenas holding the current record columns and the current map, or 0 while
  ;; they are still the initial arrays in the owning arena. Growth builds the
  ;; replacement in a fresh arena, publishes it, then destroys the previous
  ;; generation, so only the current one is live; rendered names keep pointing
  ;; at their spellings in the owning arena. A persistent reset releases both
  ;; before it rewinds or replaces the owning arena.
  (records-arena i64)
  (map-arena i64))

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

;; These kind assignments reserve the migration targets split from #5210.
;; Handles do not encode this value: ownership selects a record, and the
;; record's u8 kind lane is authoritative. The table accepts the full non-zero
;; u8 range so later identity families do not require another handle-layout
;; transition.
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

;; A hygienic local names its macro definition by a nested structural record.
;; Keep this separate from the global/local name records: the definition key is
;; canonical once and remains stable when declaration-list indices move.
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

;; The pair cache fronts every module-qualified symbol key
;; (`compiler-symbol-module-key-id-by-id`). Keep its capacity a power of two.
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
    (if (>= owner (intern-structural-key-owner-stride))
      (abort.compiler-abort
        "tl: compiler_intern.intern-structural-owner-allocate!: structural owner ID exhausted\n")
      unit)
    (set! intern-next-structural-owner (+ owner 1))
    owner))

(define (intern-structural-table-new) : InternStructuralTable
  (InternStructuralTable
    (intern-structural-owner-allocate!)
    (__tl_make-array u8 256)
    (__tl_make-array i64 256)
    (__tl_make-array i64 256)
    (__tl_make-array i64 256)
    (__tl_make-array String 256)
    (__tl_make-array InternSlotId 256)
    (__tl_make-array i64 512)
    (__tl_make-array i64 (intern-structural-cache-capacity))
    (__tl_make-array i64 65536)
    0
    0
    0))

(define (intern-structural-table-cell-new-in-arena [arena-handle : i64]) : (__tl_dyn-array
    InternStructuralTable)
  (let
    ;; Slot 0 is live. Slot 1 keeps the initial array descriptors when growth
    ;; replaces a record or map generation. Both belong below the first floor.
    [cell : (__tl_dyn-array InternStructuralTable)
      (__tl_make-array InternStructuralTable 2)]
    (intern-structural-table-reinitialize-in-arena! (&mut cell) arena-handle)
    cell))

(define intern-persistent-arena : i64
  (tl_arena_make))
(define intern-persistent-arena-floor-mark : i64
  0)

;; Structural records have exactly the intern session's lifetime, so they share
;; its persistent arena instead of reserving another arena per compiler state.
;; Persistent full/floor resets reinitialize the table before use; logical
;; intern resets clear and re-owner the retained buffers.
(define intern-structural-table-cell : (__tl_dyn-array InternStructuralTable)
  (intern-structural-table-cell-new-in-arena intern-persistent-arena))
(define intern-active-structural-prefix : i64
  (+
    (intern-structural-key-base)
    (*
      (__tl-project-field (array-ref intern-structural-table-cell 0) owner)
      (intern-structural-key-owner-stride))))
(define intern-active-structural-owner : i64
  (__tl-project-field (array-ref intern-structural-table-cell 0) owner))
(define intern-active-structural-len : i64
  0)
(define intern-active-structural-kinds-address : u64
  (intern-i64-array-address
    (__tl-project-field (array-ref intern-structural-table-cell 0) kinds)))
(define intern-active-structural-lefts-address : u64
  (intern-i64-array-address
    (__tl-project-field (array-ref intern-structural-table-cell 0) lefts)))
(define intern-active-structural-middles-address : u64
  (intern-i64-array-address
    (__tl-project-field (array-ref intern-structural-table-cell 0) middles)))
(define intern-active-structural-rights-address : u64
  (intern-i64-array-address
    (__tl-project-field (array-ref intern-structural-table-cell 0) rights)))
(define intern-active-structural-cache-raws-address : u64
  (intern-i64-array-address
    (__tl-project-field
      (array-ref intern-structural-table-cell 0)
      structural-cache-raws)))
(define intern-active-structural-pair-fast-cache-address : u64
  (intern-i64-array-address
    (__tl-project-field
      (array-ref intern-structural-table-cell 0)
      pair-fast-cache)))

;; Explicit sessions normally name the installed compatibility owner. A
;; structural owner is allocated once process-wide for every table generation,
;; so equality with the installed owner alone proves both table identity and
;; generation. This lets the adapter reuse the synchronized scalar/address
;; snapshot without reloading the session's table id on every name lookup. An
;; isolated or stale session falls back to its own table and never observes
;; this view.
(defmacro (intern-active-structural-session? [structural-owner : Expr]) : bool
  `(= ,structural-owner intern-active-structural-owner))

(defmacro (intern-active-structural-record-kind-or
  [raw : Expr]
  [fallback : Expr]) : i64
  `(let
    [structural-id : i64 ,raw]
    [encoded-index : i64 (- structural-id intern-active-structural-prefix)]
    (if (and
      (> encoded-index 0)
      (<= encoded-index intern-active-structural-len))
      (cast
        (intern-active-u8-ref
          intern-active-structural-kinds-address
          (- encoded-index 1))
        : i64)
      ,fallback)))

;; Compatibility renderers that do not retain a compile-owned session may
;; still display syntax identities minted by the currently installed
;; interner. The encoded owner prefix and live table length validate `raw`
;; before the component lane is read, so a foreign or stale identity never
;; aliases the active table. Macro locals also require a live definition from
;; that owner. Diagnostic callers opt into macro spellings; the owner-less IR
;; adapter keeps macro names opaque. Semantic compiler paths use an explicit
;; InternStructuralSessionHandle instead.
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
            (and (>= role 0) (<= role 3)))]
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

;; The macro definition that minted macro local `raw` in the installed
;; interner, validated like `intern-active-syntax-source-name-id-or`, or
;; `fallback`. Its left lane is the definition module and its right lane the
;; macro name. Diagnostics use it to say which macro a hygienic name came from.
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

(define (intern-active-structural-sync!
  [cell : (& cell (__tl_dyn-array InternStructuralTable))]) : unit
  (let
    [table : (& cell InternStructuralTable) (& (array-ref cell 0))]
    (set!
      intern-active-structural-prefix
      (+
        (intern-structural-key-base)
        (* table.owner (intern-structural-key-owner-stride))))
    (set! intern-active-structural-owner table.owner)
    (set! intern-active-structural-len table.len)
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
    (set!
      intern-active-structural-cache-raws-address
      (intern-i64-array-address table.structural-cache-raws))
    (set!
      intern-active-structural-pair-fast-cache-address
      (intern-i64-array-address table.pair-fast-cache))))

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

(defmacro (intern-structural-table-record-matches?
  [table : Expr]
  [index : Expr]
  [kind : Expr]
  [left : Expr]
  [middle : Expr]
  [right : Expr]) : bool
  `(and
    (=
      (cast (array-ref (__tl-project-field-name ,table "kinds") ,index) : i64)
      ,kind)
    (= (array-ref (__tl-project-field-name ,table "lefts") ,index) ,left)
    (= (array-ref (__tl-project-field-name ,table "middles") ,index) ,middle)
    (= (array-ref (__tl-project-field-name ,table "rights") ,index) ,right)))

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
    (while (not (= (intern-active-i64-ref slots-address slot) 0))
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

;; Structural generation arenas this process has made and destroyed; made
;; minus destroyed is the number still live.
(define intern-structural-generations-made : i64
  0)
(define intern-structural-generations-destroyed : i64
  0)

(define (intern-structural-generation-make!) : i64
  (+= intern-structural-generations-made 1)
  (tl_arena_make))

(define (intern-structural-generation-destroy! [generation : i64]) : unit
  (unless
    (= generation 0)
    (+= intern-structural-generations-destroyed 1)
    (unsafe
      (tl_arena_destroy generation))))

;; Compatibility-only observation for lifetime tests.
(define (intern-structural-generations-made-count) : i64
  intern-structural-generations-made)

(define (intern-structural-generations-live) : i64
  (- intern-structural-generations-made intern-structural-generations-destroyed))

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
        ;; The lane holds String handles to spellings the owning arena
        ;; keeps; the handles move, the spellings are not copied.
        (intern-structural-copy-array!
          table.rendered-names
          next-rendered-names
          (* count (comptime (size-of (type String)))))
        (set! table.kinds next-kinds)
        (set! table.lefts next-lefts)
        (set! table.middles next-middles)
        (set! table.rights next-rights)
        (set! table.rendered-names next-rendered-names)
        (set! table.generated-symbol-handles next-generated-symbol-handles)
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
            (intern-i64-array-address table.rights)))))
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

;; Destroy the record and map generations. Every persistent reset calls this
;; before it rewinds or replaces the owning arena and reinitializes the table,
;; and every owner release before it destroys that arena.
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
  (let
    [table : (& cell InternStructuralTable) (& (array-ref cell 0))]
    [slots-address : u64 (intern-i64-array-address table.map-slots)]
    [mask : i64 (- (array-length table.map-slots) 1)]
    [slot : i64
      (intern-structural-table-first-slot table kind left middle right)]
    [searching? : bool true]
    [found : i64 -1]
    (if (intern-structural-kind-valid? kind)
      unit
      (abort.compiler-abort
        "tl: compiler_intern.intern-structural-table-probe: invalid structural table kind\n"))
    (while searching?
      (let
        [encoded : i64 (intern-active-i64-ref slots-address slot)]
        (cond
          [(= encoded 0) (set! searching? false)]
          [(intern-structural-table-record-matches?
            table
            (- encoded 1)
            kind
            left
            middle
            right)
            (set! found (- encoded 1))
            (set! searching? false)]
          [else (set! slot (bit-and (+ slot 1) mask))])))
    (InternStructuralProbe
      found
      table.owner
      (>= table.len (array-length table.kinds))
      (>= (* (+ table.len 1) 4) (* (array-length table.map-slots) 3)))))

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
        (if probe.grow-records?
          (intern-structural-table-grow-records! cell)
          unit)
        (if probe.grow-map?
          (intern-structural-table-grow-map! cell)
          unit)
        (let
          [next-table : (&mut cell InternStructuralTable)
            (&mut (array-ref cell 0))]
          [index : i64 next-table.len]
          (if (>= index (intern-structural-key-index-mask))
            (abort.compiler-abort
              "tl: compiler_intern.intern-structural-table-intern: structural table index exhausted\n")
            unit)
          (set! (array-ref next-table.kinds index) (cast kind : u8))
          (set! (array-ref next-table.lefts index) left)
          (set! (array-ref next-table.middles index) middle)
          (set! (array-ref next-table.rights index) right)
          (set!
            (array-ref next-table.generated-symbol-handles index)
            (intern-id-slot-empty))
          (set! next-table.len (+ index 1))
          (intern-structural-table-map-put-index! next-table index)
          (intern-structural-raw-for-index next-table.owner index))))))

;; Zero the map slot holding record `index`. Records are only inserted, each at
;; the first free slot probing from its hash, and a grow re-inserts them all, so
;; record `index` sits at or after its first slot. The probe passes other
;; records' slots, and slots this reset already cleared, until it finds
;; `index + 1`.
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
    (while (not (= (intern-active-i64-ref slots-address slot) (+ index 1)))
      (if (> steps mask)
        (abort.compiler-abort
          "tl: compiler_intern.intern-structural-table-map-clear-index!: record missing from the structural map\n")
        unit)
      (+= steps 1)
      (set! slot (bit-and (+ slot 1) mask)))
    (intern-active-i64-set! slots-address slot 0)))

;; Reset clears what the table used since the last reset rather than its whole
;; capacity, while it holds few records for that capacity: the map keeps the
;; size its largest compile grew it to, and the cache never shrinks.
;; - Every nonzero map slot holds `index + 1` for a record `index < len`.
;; - Every nonzero cache slot holds the raw of a pair or triple record `< len`,
;;   at that record's primary or secondary slot. Composite cache-miss helpers
;;   are the only writers, and their cache address is synchronized with the
;;   table they intern into. Promotion writes the same primary slot as insertion.
;; Clearing each record's map and both cache slots therefore leaves both arrays
;; all-zero, exactly as a full clear does.
(define (intern-structural-table-reset!
  [cell : (&mut cell (__tl_dyn-array InternStructuralTable))]) : unit
  (let
    [table : (&mut cell InternStructuralTable) (&mut (array-ref cell 0))]
    [by-record? : bool
      (<
        (* table.len 8)
        (+
          (array-length table.map-slots)
          (array-length table.structural-cache-raws)))]
    [index : i64 0]
    (unless
      by-record?
      (while (< index (array-length table.map-slots))
        (set! (array-ref table.map-slots index) 0)
        (+= index 1))
      (set! index 0)
      (while (< index (array-length table.structural-cache-raws))
        (set! (array-ref table.structural-cache-raws index) 0)
        (+= index 1))
      (set! index 0)
      (while (< index 16384)
        (set! (array-ref table.pair-fast-cache (+ (shl index 2) 2)) 0)
        (+= index 1))
      (set! index 0))
    (while (< index table.len)
      (if by-record?
        (let
          [kind : i64 (cast (array-ref table.kinds index) : i64)]
          (intern-structural-table-map-clear-index! table index)
          (cond
            [(= kind (intern-structural-kind-pair))
              (let
                [left : i64 (array-ref table.lefts index)]
                [right : i64 (array-ref table.rights index)]
                (set!
                  (array-ref
                    table.structural-cache-raws
                    (intern-structural-pair-cache-slot left right))
                  0)
                (set!
                  (array-ref
                    table.structural-cache-raws
                    (intern-structural-pair-cache-secondary-slot left right))
                  0)
                (set!
                  (array-ref
                    table.pair-fast-cache
                    (+ (intern-structural-pair-fast-cache-base left right) 2))
                  0))]
            [(= kind (intern-structural-kind-triple))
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
                0)]
            [else unit]))
        unit)
      (set! (array-ref table.rendered-names index) "")
      (set!
        (array-ref table.generated-symbol-handles index)
        (intern-id-slot-empty))
      (+= index 1))
    (set! table.owner (intern-structural-owner-allocate!))
    (set! table.len 0)
    unit))

(define (intern-structural-table-reinitialize-in-arena!
  [cell : (&mut cell (__tl_dyn-array InternStructuralTable))]
  [arena-handle : i64]) : unit
  (let
    [next : InternStructuralTable
      (in-arena
        (unsafe
          (arena.from-raw-handle arena-handle))
        (intern-structural-table-new))]
    (set! (array-ref cell 0) next)
    (set! (array-ref cell 1) (owned_view.compiler-owned-element-view cell 0))))

;; The loader floor always follows allocation of the initial table. Clear the
;; live keys before the rewind and reuse that storage even if the loader later
;; advances its floor. A grown map and rendered-name column left populated
;; slots in their initial arrays when they were replaced.
(define (intern-structural-table-reset-to-floor!
  [cell : (&mut cell (__tl_dyn-array InternStructuralTable))]) : unit
  (let
    [grew-records? : bool (!= (array-ref cell 0).records-arena 0)]
    [grew-map? : bool (!= (array-ref cell 0).map-arena 0)]
    (intern-structural-table-reset! cell)
    (when
      (or grew-records? grew-map?)
      (let
        [owner : i64 (array-ref cell 0).owner]
        (intern-structural-table-release-generations! cell)
        (set!
          (array-ref cell 0)
          (owned_view.compiler-owned-element-view cell 1))
        (set! (array-ref cell 0).owner owner)
        (when
          grew-map?
          (for [i
            (iterator.range 0 (array-length (array-ref cell 0).map-slots))]
            (set! (array-ref (array-ref cell 0).map-slots i) 0)))
        (when
          grew-records?
          (for [i
            (iterator.range 0 (array-length (array-ref cell 0).rendered-names))]
            (set! (array-ref (array-ref cell 0).rendered-names i) "")))))))

(define (intern-structural-session-reset!
  [table-cell : (&mut table-cell (__tl_dyn-array InternStructuralTable))]) : unit
  (intern-structural-table-reset! table-cell))

;; Bucket IDs use the compact encoded `InternSlotId` representation. The pool owns
;; each spelling, so the hash table needs only identity and hash lanes rather
;; than a second String-bearing enum table.
(define intern-map-id-slots : (__tl_dyn-array InternSlotId)
  (__tl_make-array InternSlotId (intern-capacity)))
(define intern-map-hash-slots : (__tl_dyn-array i64)
  (__tl_make-array i64 (intern-capacity)))

;; Sized with the pool: every generated id is a pool id, so a compile that fills
;; the generated lane must still find a free bucket here rather than exhaust the
;; probe budget in `intern-generated-canonical-name-at`. Moves with
;; intern-capacity (INTERN-CAP).
(define intern-generated-map-capacity : i64
  262144)
(define intern-generated-map-id-slots : (__tl_dyn-array InternSlotId)
  (__tl_make-array InternSlotId intern-generated-map-capacity))
(define intern-generated-map-hash-slots : (__tl_dyn-array i64)
  (__tl_make-array i64 intern-generated-map-capacity))

;; Reverse membership belongs to the generated map, including through captured
;; and installed state aliases. Source ids and opaque generated names have no
;; bit; only insertion into the canonical map sets one.
(define (intern-generated-canonical-word-count) : i64
  (shr (+ (intern-capacity) 63) 6))

(define intern-generated-canonical-words : (__tl_dyn-array i64)
  (__tl_make-array i64 (intern-generated-canonical-word-count)))

;; Reset empties the two maps above in proportion to what was inserted since the
;; previous reset, not at full capacity (#8520). Each map's inserts log the slot
;; they fill in that map's segment of a dirty log: a count cell, then up to
;; `(intern-map-dirty-limit)` slot indices. Past the limit the count saturates
;; at limit + 1 and the next reset clears the whole map.
;;
;; The log belongs to the map arrays, not to any id counter: a state owns one,
;; `intern-compat-state-install!` installs it with the maps and
;; `intern-compat-state-capture-active` shares it, so a slot filled through any
;; alias is logged where every alias's reset reads it. Id counters cannot serve:
;; the state path and the installed globals keep separate source cursors.
(define (intern-map-dirty-limit) : i64
  ;; An eighth of either map's 262,144 slots.
  32768)

(define (intern-map-dirty-source-base) : i64
  0)

(define (intern-map-dirty-generated-base) : i64
  (+ (intern-map-dirty-limit) 1))

(define (intern-map-dirty-log-length) : i64
  (* 2 (+ (intern-map-dirty-limit) 1)))

(define intern-map-dirty-log : (__tl_dyn-array i32)
  (__tl_make-array i32 (intern-map-dirty-log-length)))

;; Log that an insert filled `slot` of the map whose segment starts at `base`.
;; Every store of a nonempty id into either map is preceded by this. Like the
;; clear below it is a macro, so it writes through the caller's own array handle,
;; a state field or the installed global.
;; Write one cell of an intern map or its dirty log. The arrays are reached
;; through the intern state, often a shared reference: the write goes through
;; the array's storage, bounds-checked like `array-ref`, without borrowing or
;; assigning the state.
(defmacro (intern-map-cell-write! [cells : Expr] [index : Expr] [value : Expr]) : unit
  `(let
    [cell-index : i64 ,index]
    (unsafe
      (when
        (or (< cell-index 0) (>= cell-index (array-length ,cells)))
        (abort.compiler-abort "intern map cell index out of bounds\n"))
      (ptr-write! (ptr-offset (__tl_array-data ,cells) cell-index) ,value))))

(defmacro (intern-map-dirty-note! [log : Expr] [base : Expr] [slot : Expr]) : unit
  `(let
    [dirty-base : i64 ,base]
    [dirty-count : i64 (cast (array-ref ,log dirty-base) : i64)]
    (if (< dirty-count (intern-map-dirty-limit))
      (begin
        (intern-map-cell-write!
          ,log
          (+ dirty-base (+ dirty-count 1))
          (cast ,slot : i32))
        (intern-map-cell-write! ,log dirty-base (cast (+ dirty-count 1) : i32)))
      (intern-map-cell-write!
        ,log
        dirty-base
        (cast (+ (intern-map-dirty-limit) 1) : i32)))))

;; Empty map `slots` and its log segment at `base`. Every nonempty slot was
;; filled since the previous reset and logged when it was, so clearing the
;; logged slots leaves the map all-empty, exactly as clearing every slot does.
(defmacro (intern-map-dirty-clear! [slots : Expr] [log : Expr] [base : Expr]) : unit
  `(let
    [dirty-base : i64 ,base]
    [dirty-count : i64 (cast (array-ref ,log dirty-base) : i64)]
    [dirty-capacity : i64 (array-length ,slots)]
    [dirty-index : i64 0]
    (if (> dirty-count (intern-map-dirty-limit))
      (while (< dirty-index dirty-capacity)
        (intern-map-cell-write! ,slots dirty-index (intern-id-slot-empty))
        (set! dirty-index (+ dirty-index 1)))
      (while (< dirty-index dirty-count)
        (intern-map-cell-write!
          ,slots
          (cast (array-ref ,log (+ dirty-base (+ dirty-index 1))) : i64)
          (intern-id-slot-empty))
        (set! dirty-index (+ dirty-index 1))))
    (intern-map-cell-write! ,log dirty-base (cast 0 : i32))))

(defmacro (intern-generated-canonical-mark! [words : Expr] [id : Expr]) : unit
  `(let
    [canonical-id : i64 ,id]
    [canonical-word : i64 (shr canonical-id 6)]
    (intern-map-cell-write!
      ,words
      canonical-word
      (bit-or
        (array-ref ,words canonical-word)
        (shl 1 (bit-and canonical-id 63))))))

;; Clear membership before the map's identities disappear. Dirty slots, rather
;; than copied id cursors, cover writes made through every alias of this map.
(defmacro (intern-generated-map-dirty-clear!
  [slots : Expr]
  [log : Expr]
  [words : Expr]) : unit
  `(let
    [canonical-base : i64 (intern-map-dirty-generated-base)]
    [canonical-count : i64 (cast (array-ref ,log canonical-base) : i64)]
    [canonical-index : i64 0]
    (if (> canonical-count (intern-map-dirty-limit))
      (while (< canonical-index (array-length ,words))
        (intern-map-cell-write! ,words canonical-index 0)
        (+= canonical-index 1))
      (while (< canonical-index canonical-count)
        (let
          [canonical-slot : i64
            (cast
              (array-ref ,log (+ canonical-base (+ canonical-index 1)))
              : i64)]
          [canonical-stored : InternSlotId (array-ref ,slots canonical-slot)]
          (unless
            (intern-id-slot-empty? canonical-stored)
            (let
              [canonical-id : i64 (intern-id-slot-decode canonical-stored)]
              [canonical-word : i64 (shr canonical-id 6)]
              (intern-map-cell-write!
                ,words
                canonical-word
                (bit-and
                  (array-ref ,words canonical-word)
                  (bit-xor -1 (shl 1 (bit-and canonical-id 63))))))))
        (+= canonical-index 1)))
    (intern-map-dirty-clear! ,slots ,log canonical-base)))

(define intern-map-ready : bool
  false)
(define intern-reset-generation : i64
  0)
(define intern-name-cache-id : i64
  -1)
(define intern-name-cache-ready : bool
  false)

;; Capability for rendering an id retained across an intern-state boundary.
;; It is captured by the few consumers that outlive the currently installed
;; table rather than adding ownership metadata to every AST name.
(cfg
  (any compile-profile test)
  (defstruct InternCompatState
    (table-id (__tl_dyn-array i64))
    (pool-slots (__tl_dyn-array String))
    (pool-qualified-slots (__tl_dyn-array bool))
    (pool-last-slash-slots (__tl_dyn-array i32))
    (pool-first-dot-slots (__tl_dyn-array i32))
    (pool-leading-dot-id-slots (__tl_dyn-array InternSlotId))
    (pool-dotted-prefix-id-slots (__tl_dyn-array InternSlotId))
    (pool-module-id-slots (__tl_dyn-array InternSlotId))
    (pool-base-id-slots (__tl_dyn-array InternSlotId))
    (pool-macro-prefix-class-slots (__tl_dyn-array u8))
    (pool-count (__tl_dyn-array i64))
    (generated-next-id (__tl_dyn-array i64))
    (map-id-slots (__tl_dyn-array InternSlotId))
    (map-hash-slots (__tl_dyn-array i64))
    (generated-map-id-slots (__tl_dyn-array InternSlotId))
    (generated-map-hash-slots (__tl_dyn-array i64))
    (generated-canonical-words (__tl_dyn-array i64))
    (map-dirty-log (__tl_dyn-array i32))
    (map-ready (__tl_dyn-array bool))
    (reset-generation (__tl_dyn-array i64))
    (persistent-arena (__tl_dyn-array i64))
    (persistent-arena-floor-mark (__tl_dyn-array i64))
    (structural-table-cell (__tl_dyn-array InternStructuralTable))
    ;; Raw view into the owning compile job's fixed CompilerProfileState metric
    ;; array. The field does not exist in ordinary builds, preserving the exact
    ;; disabled owner layout and all wide-owner copy paths.
    (profile-metrics-address u64)))

(cfg
  (not (any compile-profile test))
  (defstruct InternCompatState
    (table-id (__tl_dyn-array i64))
    (pool-slots (__tl_dyn-array String))
    (pool-qualified-slots (__tl_dyn-array bool))
    (pool-last-slash-slots (__tl_dyn-array i32))
    (pool-first-dot-slots (__tl_dyn-array i32))
    (pool-leading-dot-id-slots (__tl_dyn-array InternSlotId))
    (pool-dotted-prefix-id-slots (__tl_dyn-array InternSlotId))
    (pool-module-id-slots (__tl_dyn-array InternSlotId))
    (pool-base-id-slots (__tl_dyn-array InternSlotId))
    (pool-macro-prefix-class-slots (__tl_dyn-array u8))
    (pool-count (__tl_dyn-array i64))
    (generated-next-id (__tl_dyn-array i64))
    (map-id-slots (__tl_dyn-array InternSlotId))
    (map-hash-slots (__tl_dyn-array i64))
    (generated-map-id-slots (__tl_dyn-array InternSlotId))
    (generated-map-hash-slots (__tl_dyn-array i64))
    (generated-canonical-words (__tl_dyn-array i64))
    (map-dirty-log (__tl_dyn-array i32))
    (map-ready (__tl_dyn-array bool))
    (reset-generation (__tl_dyn-array i64))
    (persistent-arena (__tl_dyn-array i64))
    (persistent-arena-floor-mark (__tl_dyn-array i64))
    (structural-table-cell (__tl_dyn-array InternStructuralTable))))

(defmacro (intern-compat-state-make
  [table-id : Expr]
  [pool-slots : Expr]
  [pool-qualified-slots : Expr]
  [pool-last-slash-slots : Expr]
  [pool-first-dot-slots : Expr]
  [pool-leading-dot-id-slots : Expr]
  [pool-dotted-prefix-id-slots : Expr]
  [pool-module-id-slots : Expr]
  [pool-base-id-slots : Expr]
  [pool-macro-prefix-class-slots : Expr]
  [pool-count : Expr]
  [generated-next-id : Expr]
  [map-id-slots : Expr]
  [map-hash-slots : Expr]
  [generated-map-id-slots : Expr]
  [generated-map-hash-slots : Expr]
  [generated-canonical-words : Expr]
  [map-dirty-log : Expr]
  [map-ready : Expr]
  [reset-generation : Expr]
  [persistent-arena : Expr]
  [persistent-arena-floor-mark : Expr]
  [structural-table-cell : Expr]
  [profile-metrics-address : Expr]) : Expr
  (cfg
    (any compile-profile test)
    `(InternCompatState
      ,table-id
      ,pool-slots
      ,pool-qualified-slots
      ,pool-last-slash-slots
      ,pool-first-dot-slots
      ,pool-leading-dot-id-slots
      ,pool-dotted-prefix-id-slots
      ,pool-module-id-slots
      ,pool-base-id-slots
      ,pool-macro-prefix-class-slots
      ,pool-count
      ,generated-next-id
      ,map-id-slots
      ,map-hash-slots
      ,generated-map-id-slots
      ,generated-map-hash-slots
      ,generated-canonical-words
      ,map-dirty-log
      ,map-ready
      ,reset-generation
      ,persistent-arena
      ,persistent-arena-floor-mark
      ,structural-table-cell
      ,profile-metrics-address)
    (let
      [_ : Expr profile-metrics-address]
      `(InternCompatState
        ,table-id
        ,pool-slots
        ,pool-qualified-slots
        ,pool-last-slash-slots
        ,pool-first-dot-slots
        ,pool-leading-dot-id-slots
        ,pool-dotted-prefix-id-slots
        ,pool-module-id-slots
        ,pool-base-id-slots
        ,pool-macro-prefix-class-slots
        ,pool-count
        ,generated-next-id
        ,map-id-slots
        ,map-hash-slots
        ,generated-map-id-slots
        ,generated-map-hash-slots
        ,generated-canonical-words
        ,map-dirty-log
        ,map-ready
        ,reset-generation
        ,persistent-arena
        ,persistent-arena-floor-mark
        ,structural-table-cell))))

;; Read-only subset used while the parser records exact semantic name spans.
;; Capture it once per top-level form instead of copying the full intern owner
;; for every identifier visited by the recursive parser.
(defstruct InternSemanticNameView
  (pool-slots (__tl_dyn-array String))
  (pool-qualified-slots (__tl_dyn-array bool))
  (pool-first-dot-slots (__tl_dyn-array i32))
  (pool-leading-dot-id-slots (__tl_dyn-array InternSlotId))
  (pool-base-id-slots (__tl_dyn-array InternSlotId)))

(define (intern-semantic-name-view-empty) : InternSemanticNameView
  (InternSemanticNameView
    (__tl_make-array String 0)
    (__tl_make-array bool 0)
    (__tl_make-array i32 0)
    (__tl_make-array InternSlotId 0)
    (__tl_make-array InternSlotId 0)))

(define (intern-compat-state-semantic-name-view [state : InternCompatState]) : InternSemanticNameView
  (InternSemanticNameView
    state.pool-slots
    state.pool-qualified-slots
    state.pool-first-dot-slots
    state.pool-leading-dot-id-slots
    state.pool-base-id-slots))

(define (intern-semantic-name-view-str
  [view : (& view InternSemanticNameView)]
  [id : i64]) : String
  (unsafe
    (ptr-read
      (ptr-offset
        (ptr-cast (__tl_array-data view.pool-slots) : (Ptr String))
        id))))

(define (intern-semantic-name-view-qualified?
  [view : (& view InternSemanticNameView)]
  [id : i64]) : bool
  (array-ref view.pool-qualified-slots id))

(define (intern-semantic-name-view-qualified-base-id
  [view : (& view InternSemanticNameView)]
  [id : i64]) : i64
  (intern-id-slot-decode (array-ref view.pool-base-id-slots id)))

(define (intern-semantic-name-view-first-dot
  [view : (& view InternSemanticNameView)]
  [id : i64]) : i64
  (cast (array-ref view.pool-first-dot-slots id) : i64))

(define (intern-semantic-name-view-leading-dot-id
  [view : (& view InternSemanticNameView)]
  [id : i64]) : i64
  (intern-id-slot-decode (array-ref view.pool-leading-dot-id-slots id)))

(define (intern-semantic-name-view-dotted-tail-id
  [view : (& view InternSemanticNameView)]
  [id : i64]) : i64
  (let
    [base-id : i64
      (if (intern-semantic-name-view-qualified? view id)
        (intern-semantic-name-view-qualified-base-id view id)
        id)]
    (if (< (intern-semantic-name-view-first-dot view base-id) 0)
      -1
      (let
        [tail-id : i64
          (intern-id-slot-decode (array-ref view.pool-base-id-slots base-id))]
        (if (= tail-id base-id)
          -1
          tail-id)))))

;; An immutable compile-intern capability. Source lookup and structural-key
;; ownership share one reset generation and one-word handle; the cells let
;; consumers reject stale identities without consulting whichever compatibility
;; table is active.
(defstruct InternSourceNameSession
  (table-id-cell (__tl_dyn-array i64))
  (reset-generation-cell (__tl_dyn-array i64))
  (pool-slots (__tl_dyn-array String))
  ;; Immutable name-shape metadata belongs to the same compile-job capability
  ;; as the rendered spelling. Later phases must not consult the installed
  ;; compatibility table to classify an ID captured by this session.
  (semantic-names InternSemanticNameView)
  (map-id-slots (__tl_dyn-array InternSlotId))
  (map-hash-slots (__tl_dyn-array i64))
  (map-ready-cell (__tl_dyn-array bool))
  ;; The source-name boundary is also the compile job's immutable structural
  ;; capability. These owner cells let later phases canonicalize and validate
  ;; structural keys without installing whichever table is active globally.
  (persistent-arena-cell (__tl_dyn-array i64))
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

(defmacro (intern-compat-state-new-expr [profile-metrics-address : Expr]) : Expr
  `(let
    [table-id : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [pool-count : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [generated-next-id : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [map-ready : (__tl_dyn-array bool) (__tl_make-array bool 1)]
    [reset-generation : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [persistent-arena-handle : i64 (tl_arena_make)]
    [persistent-arena : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [persistent-arena-floor-mark : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [structural-table-cell : (__tl_dyn-array InternStructuralTable)
      (intern-structural-table-cell-new-in-arena persistent-arena-handle)]
    (set! (array-ref table-id 0) (intern-table-id-allocate!))
    (set! (array-ref pool-count 0) 0)
    (set! (array-ref generated-next-id 0) (- (intern-capacity) 1))
    (set! (array-ref map-ready 0) false)
    (set! (array-ref reset-generation 0) (intern-generation-allocate!))
    (set! (array-ref persistent-arena 0) persistent-arena-handle)
    (set! (array-ref persistent-arena-floor-mark 0) 0)
    (intern-compat-state-make
      table-id
      (__tl_make-array String (intern-capacity))
      (__tl_make-array bool (intern-capacity))
      (__tl_make-array i32 (intern-capacity))
      (__tl_make-array i32 (intern-capacity))
      (__tl_make-array InternSlotId (intern-capacity))
      (__tl_make-array InternSlotId (intern-capacity))
      (__tl_make-array InternSlotId (intern-capacity))
      (__tl_make-array InternSlotId (intern-capacity))
      (__tl_make-array u8 (intern-capacity))
      pool-count
      generated-next-id
      (__tl_make-array InternSlotId (intern-capacity))
      (__tl_make-array i64 (intern-capacity))
      (__tl_make-array InternSlotId intern-generated-map-capacity)
      (__tl_make-array i64 intern-generated-map-capacity)
      (__tl_make-array i64 (intern-generated-canonical-word-count))
      (__tl_make-array i32 (intern-map-dirty-log-length))
      map-ready
      reset-generation
      persistent-arena
      persistent-arena-floor-mark
      structural-table-cell
      ,profile-metrics-address)))

(cfg
  (any compile-profile test)
  (define (intern-compat-state-new-with-profile-metrics-address
    [profile-metrics-address : u64]) : InternCompatState
    (intern-compat-state-new-expr profile-metrics-address)))

(define (intern-compat-state-new) : InternCompatState
  (cfg
    (any compile-profile test)
    (intern-compat-state-new-with-profile-metrics-address (cast 0 : u64))
    (intern-compat-state-new-expr (cast 0 : u64))))

;; Capture the currently installed compatibility table as a serial/test view.
;; The arrays (including the persistent structural table and arena) are shared
;; with the active table; only scalar cells are fresh.  This deliberately does
;; not allocate a new persistent arena or copy the intern pool.  The view is a
;; serial/test compatibility boundary: explicit state operations may mutate its
;; scalar cells and `intern-compat-state-install!` then republishes those cells.
(define (intern-compat-state-capture-active) : InternCompatState
  (let
    [table-id : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [pool-count : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [generated-next-id : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [map-ready : (__tl_dyn-array bool) (__tl_make-array bool 1)]
    [reset-generation : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [persistent-arena : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [persistent-arena-floor-mark : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    (set! (array-ref table-id 0) intern-active-table-id-value)
    (set! (array-ref pool-count 0) intern-pool-count)
    (set! (array-ref generated-next-id 0) intern-generated-next-id)
    (set! (array-ref map-ready 0) intern-map-ready)
    (set! (array-ref reset-generation 0) intern-reset-generation)
    (set! (array-ref persistent-arena 0) intern-persistent-arena)
    (set!
      (array-ref persistent-arena-floor-mark 0)
      intern-persistent-arena-floor-mark)
    (intern-compat-state-make
      table-id
      (intern-global-shared-view intern-pool-slots)
      (intern-global-shared-view intern-pool-qualified-slots)
      (intern-global-shared-view intern-pool-last-slash-slots)
      (intern-global-shared-view intern-pool-first-dot-slots)
      (intern-global-shared-view intern-pool-leading-dot-id-slots)
      (intern-global-shared-view intern-pool-dotted-prefix-id-slots)
      (intern-global-shared-view intern-pool-module-id-slots)
      (intern-global-shared-view intern-pool-base-id-slots)
      (intern-global-shared-view intern-pool-macro-prefix-class-slots)
      pool-count
      generated-next-id
      (intern-global-shared-view intern-map-id-slots)
      (intern-global-shared-view intern-map-hash-slots)
      (intern-global-shared-view intern-generated-map-id-slots)
      (intern-global-shared-view intern-generated-map-hash-slots)
      (intern-global-shared-view intern-generated-canonical-words)
      (intern-global-shared-view intern-map-dirty-log)
      map-ready
      reset-generation
      persistent-arena
      persistent-arena-floor-mark
      (intern-global-shared-view intern-structural-table-cell)
      (cfg
        (any compile-profile test)
        intern-active-profile-metrics-address
        (cast 0 : u64)))))

(define (intern-compat-state-pool-len [state : (& state InternCompatState)]) : i64
  (array-ref state.pool-count 0))

(define (intern-compat-state-generation [state : (& state InternCompatState)]) : i64
  (array-ref state.reset-generation 0))

(define (intern-compat-state-table-id [state : (& state InternCompatState)]) : i64
  (array-ref state.table-id 0))

(cfg
  (any compile-profile test)
  (define (intern-compat-state-profile-metrics-address-ref
    [state : (& state InternCompatState)]) : u64
    state.profile-metrics-address))

(define (intern-compat-state-persistent-arena
  [state : (& state InternCompatState)]) : i64
  (array-ref state.persistent-arena 0))

;; Test-only raw view of the physical head. Public arena handles remain the
;; persistent root; growth is detected through the root's +56 current field.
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
  (array-ref state.persistent-arena-floor-mark 0))

;; State-owned arena operations do not install an inactive `state` into the
;; compatibility globals. When the state is already active, keep its global
;; arena handles synchronized so they never retain destroyed storage.
(define (intern-compat-state-persistent-arena-floor-refresh!
  [state : (&mut state InternCompatState)]) : unit
  (set! (array-ref state.persistent-arena-floor-mark 0) (tl_region_mark))
  (if (= (intern-active-table-id) (intern-compat-state-table-id state))
    (set!
      intern-persistent-arena-floor-mark
      (intern-compat-state-persistent-arena-floor-mark state))
    unit)
  unit)

(define (intern-compat-state-persistent-arena-floor-ensure!
  [state : (&mut state InternCompatState)]) : unit
  (if (= (intern-compat-state-persistent-arena-floor-mark state) 0)
    (intern-compat-state-persistent-arena-floor-refresh! state)
    unit))

(define (intern-compat-state-persistent-arena-reset-to-floor!
  [state : (&mut state InternCompatState)]) : unit
  (let
    [prev-arena : i64 (tl_arena_current)]
    (intern-structural-table-reset-to-floor! (&mut state.structural-table-cell))
    (intern-compat-state-persistent-arena-floor-ensure! state)
    (unsafe
      (tl_arena_set (intern-compat-state-persistent-arena state))
      (tl_region_reset (intern-compat-state-persistent-arena-floor-mark state)))
    (if (= (intern-active-table-id) (intern-compat-state-table-id state))
      (intern-active-structural-sync! (& state.structural-table-cell))
      unit)
    (unsafe
      (tl_arena_set prev-arena))))

(define (intern-compat-state-persistent-arena-reset!
  [state : (&mut state InternCompatState)]) : unit
  (let
    [old-arena : i64 (intern-compat-state-persistent-arena state)]
    [new-arena : i64 (tl_arena_make)]
    [prev-arena : i64 (tl_arena_current)]
    [active? : bool
      (= (intern-active-table-id) (intern-compat-state-table-id state))]
    (intern-structural-table-release-generations!
      (&mut state.structural-table-cell))
    (set! (array-ref state.persistent-arena 0) new-arena)
    (set! (array-ref state.persistent-arena-floor-mark 0) 0)
    (when
      active?
      (set! intern-persistent-arena new-arena)
      (set! intern-persistent-arena-floor-mark 0))
    (if (= prev-arena old-arena)
      (unsafe
        (tl_arena_set new-arena))
      unit)
    (intern-structural-table-reinitialize-in-arena!
      (&mut state.structural-table-cell)
      new-arena)
    (if active?
      (intern-active-structural-sync! (& state.structural-table-cell))
      unit)
    (unsafe
      (tl_arena_destroy old-arena))
    (intern-compat-state-persistent-arena-floor-refresh! state)))

(define (intern-compat-state-maps-clear!
  [state : (&mut state InternCompatState)]) : unit
  (intern-map-dirty-clear!
    state.map-id-slots
    state.map-dirty-log
    (intern-map-dirty-source-base))
  (intern-generated-map-dirty-clear!
    state.generated-map-id-slots
    state.map-dirty-log
    state.generated-canonical-words))

(define (intern-compat-state-map-insert-existing-from!
  [state : (&mut state InternCompatState)]
  [id : i64]
  [hash : i64]
  [cursor : i64]
  [steps : i64]
  [capacity : i64]) : unit
  (let
    [slot : i64 cursor]
    (for [probes (iterator.range steps capacity)]
      (if (intern-id-slot-empty? (array-ref state.map-id-slots slot))
        (begin
          (intern-map-dirty-note!
            state.map-dirty-log
            (intern-map-dirty-source-base)
            slot)
          (set! (array-ref state.map-id-slots slot) (intern-id-slot-encode id))
          (set! (array-ref state.map-hash-slots slot) hash)
          (return unit))
        (set! slot (intern-bucket (+ slot 1) capacity))))))

(define (intern-compat-state-map-insert-existing!
  [state : (&mut state InternCompatState)]
  [id : i64]) : unit
  (let
    [name : String (intern-array-shared-view state.pool-slots id)]
    [hash : i64
      (cfg
        compile-profile
        (intern-compat-state-hash-ref (& state) (& name))
        (intern-hash (& name)))]
    [capacity : i64 (array-length state.map-id-slots)]
    (intern-compat-state-map-insert-existing-from!
      state
      id
      hash
      (intern-bucket hash capacity)
      0
      capacity)))

(define (intern-compat-state-map-rebuild-prefix!
  [state : (&mut state InternCompatState)]
  [index : i64]
  [count : i64]) : unit
  (unless
    (>= index count)
    (intern-compat-state-map-insert-existing! state index)
    (intern-compat-state-map-rebuild-prefix! state (+ index 1) count)))

(define (intern-compat-state-reset! [state : (&mut state InternCompatState)]) : unit
  (begin
    (set! (array-ref state.pool-count 0) 0)
    (set! (array-ref state.generated-next-id 0) (- (intern-capacity) 1))
    (cfg
      (any compile-profile test)
      (intern-profile-note-storage-reset! state.profile-metrics-address 0))
    (intern-compat-state-maps-clear! state)
    (intern-structural-session-reset! (&mut state.structural-table-cell))
    (if (= (intern-active-table-id) (intern-compat-state-table-id state))
      (intern-active-structural-sync! (& state.structural-table-cell))
      unit)
    (set! (array-ref state.reset-generation 0) (intern-generation-allocate!))
    (set! (array-ref state.map-ready 0) true)
    (intern-expansion-reset!)))

(define (intern-compat-state-reset-to!
  [state : (&mut state InternCompatState)]
  [mark : i64]) : unit
  (begin
    (set! (array-ref state.pool-count 0) mark)
    (set! (array-ref state.generated-next-id 0) (- (intern-capacity) 1))
    (cfg
      (any compile-profile test)
      (intern-profile-note-storage-reset! state.profile-metrics-address mark))
    (intern-compat-state-maps-clear! state)
    (intern-structural-session-reset! (&mut state.structural-table-cell))
    (if (= (intern-active-table-id) (intern-compat-state-table-id state))
      (intern-active-structural-sync! (& state.structural-table-cell))
      unit)
    (intern-compat-state-map-rebuild-prefix! state 0 mark)
    (set! (array-ref state.reset-generation 0) (intern-generation-allocate!))
    (set! (array-ref state.map-ready 0) true)))

(define (intern-compat-state-persistent-substring-ref
  [state : (& state InternCompatState)]
  [text : (& text str)]
  [start : i64]
  [len : i64]) : String
  (in-arena
    (unsafe
      (arena.from-raw-handle (array-ref state.persistent-arena 0)))
    (intern-substring text start len)))

(define (intern-compat-state-persistent-substring
  [state : (&mut state InternCompatState)]
  [text : (& text str)]
  [start : i64]
  [len : i64]) : String
  (intern-compat-state-persistent-substring-ref (& state) text start len))

(define (intern-compat-state-persistent-copy
  [state : (&mut state InternCompatState)]
  [text : (& text str)]) : String
  (intern-compat-state-persistent-substring
    state
    text
    0
    (intern-private-string-length text)))

(define (intern-compat-state-record-qualified-metadata-ref!
  [state : (& state InternCompatState)]
  [id : i64]
  [name : (& name str)]) : unit
  (let
    [n : i64 (__tl_string_length name)]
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
        (when (= b (cast 47 : u8)) (set! slash i))
        (when
          (= b (cast 46 : u8))
          (when (< dot 0) (set! dot i))
          (set! last-dot i)))
      (+= i 1))
    (owned_view.compiler-owned-cell-set!
      state.pool-last-slash-slots
      id
      (cast slash : i32))
    (owned_view.compiler-owned-cell-set!
      state.pool-first-dot-slots
      id
      (cast dot : i32))
    (owned_view.compiler-owned-cell-set!
      state.pool-macro-prefix-class-slots
      id
      (intern-private-macro-prefix-class name))
    (let
      [leading-dot-id : i64
        (if (< dot 0)
          -1
          (intern-compat-state-intern-slice-ready-ref state name 0 dot))]
      [dotted-prefix-id : i64
        (if (= last-dot dot)
          leading-dot-id
          (intern-compat-state-intern-slice-ready-ref state name 0 last-dot))]
      (owned_view.compiler-owned-cell-set!
        state.pool-leading-dot-id-slots
        id
        (intern-id-slot-encode leading-dot-id))
      (owned_view.compiler-owned-cell-set!
        state.pool-dotted-prefix-id-slots
        id
        (intern-id-slot-encode dotted-prefix-id)))
    (if (< slash 0)
      (begin
        (owned_view.compiler-owned-cell-set!
          state.pool-qualified-slots
          id
          false)
        (owned_view.compiler-owned-cell-set!
          state.pool-module-id-slots
          id
          (intern-id-slot-encode -1))
        (owned_view.compiler-owned-cell-set!
          state.pool-base-id-slots
          id
          (intern-id-slot-encode
            (if (< dot 0)
              id
              (intern-compat-state-intern-slice-ready-ref
                state
                name
                (+ dot 1)
                (- n (+ dot 1)))))))
      (let
        [base-start : i64 (+ slash 1)]
        (owned_view.compiler-owned-cell-set! state.pool-qualified-slots id true)
        (owned_view.compiler-owned-cell-set!
          state.pool-module-id-slots
          id
          (intern-id-slot-encode
            (intern-compat-state-intern-slice-ready-ref state name 0 slash)))
        (owned_view.compiler-owned-cell-set!
          state.pool-base-id-slots
          id
          (intern-id-slot-encode
            (intern-compat-state-intern-slice-ready-ref
              state
              name
              base-start
              (- n base-start))))))))

;; State-owned interning mirrors the compatibility table without installing it
;; into process globals. Compile-job setup and reset paths use this API while
;; the legacy parser/typecheck/lower call graph is migrated incrementally.
(define (intern-compat-state-intern-ready-ref
  [state : (& state InternCompatState)]
  [name : (& name str)]) : i64
  (let
    [capacity : i64 (array-length state.map-id-slots)]
    [hash : i64
      (cfg
        compile-profile
        (intern-compat-state-hash-ref state (& name))
        (intern-hash name))]
    [cursor : i64 (intern-bucket hash capacity)]
    [steps : i64 0]
    [out : i64 -1]
    [done : bool false]
    (while (and (not done) (< steps capacity))
      (let
        [stored-empty? : bool
          (intern-id-slot-empty? (array-ref state.map-id-slots cursor))]
        (if stored-empty?
          (let
            [id : i64 (array-ref state.pool-count 0)]
            (if (> id (array-ref state.generated-next-id 0))
              (intern-pool-capacity-abort)
              (let
                [persistent-name : String
                  (intern-compat-state-persistent-substring-ref
                    state
                    name
                    0
                    (intern-private-string-length name))]
                (begin
                  (owned_view.compiler-owned-cell-set!
                    state.pool-slots
                    id
                    (owned_view.compiler-owned-shared-view persistent-name))
                  (intern-map-dirty-note!
                    state.map-dirty-log
                    (intern-map-dirty-source-base)
                    cursor)
                  (owned_view.compiler-owned-cell-set!
                    state.map-id-slots
                    cursor
                    (intern-id-slot-encode id))
                  (owned_view.compiler-owned-cell-set!
                    state.map-hash-slots
                    cursor
                    hash)
                  (owned_view.compiler-owned-cell-set!
                    state.pool-count
                    0
                    (+ id 1))
                  (cfg
                    (any compile-profile test)
                    (intern-profile-note-source-record-live!
                      state.profile-metrics-address
                      (+ id 1)))
                  (intern-compat-state-record-qualified-metadata-ref!
                    state
                    id
                    persistent-name)
                  (set! out id)
                  (set! done true)))))
          (let
            [slot-id : i64
              (intern-id-slot-decode (array-ref state.map-id-slots cursor))]
            [slot-hash : i64 (array-ref state.map-hash-slots cursor)]
            [slot-key : (& state str) (& (array-ref state.pool-slots slot-id))]
            (if (and
              (= slot-hash hash)
              (intern-private-string-eq slot-key name))
              (begin
                (set! out slot-id)
                (set! done true))
              (begin
                (set! cursor (intern-bucket (+ cursor 1) capacity))
                (+= steps 1)))))))
    (begin
      (cfg
        (any compile-profile test)
        (intern-profile-note-source-map-probe!
          state.profile-metrics-address
          (if done
            (+ steps 1)
            steps)))
      out)))

(define (intern-compat-state-ensure-ready!
  [state : (&mut state InternCompatState)]) : unit
  (if (array-ref state.map-ready 0)
    unit
    (intern-compat-state-reset! state)))

(define (intern-compat-state-intern
  [state : (&mut state InternCompatState)]
  [name : (& str)]) : i64
  (intern-compat-state-ensure-ready! state)
  (intern-compat-state-intern-ready-ref (& state) name))

;; State-owned source-slice interning. This is the explicit lexer boundary:
;; hits compare against the caller's source bytes without allocating, while
;; misses copy exactly one spelling into the supplied owner's persistent arena.
;; Unlike the active-table compatibility API, no process intern scalar or table
;; selector is read or published here.
(define (intern-compat-state-intern-slice-ready-ref
  [state : (& state InternCompatState)]
  [text : (& text str)]
  [start : i64]
  [len : i64]) : i64
  (begin
    (cfg
      compile-profile
      (intern-profile-note-slice state.profile-metrics-address len))
    (let
      [capacity : i64 (array-length state.map-id-slots)]
      [hash : i64
        (cfg
          compile-profile
          (intern-compat-state-hash-slice-ref state text start len)
          (intern-hash-slice text start len))]
      [cursor : i64 (intern-bucket hash capacity)]
      [steps : i64 0]
      [out : i64 -1]
      [done : bool false]
      (while (and (not done) (< steps capacity))
        (let
          [stored-empty? : bool
            (intern-id-slot-empty? (array-ref state.map-id-slots cursor))]
          (if stored-empty?
            (let
              [id : i64 (array-ref state.pool-count 0)]
              (if (> id (array-ref state.generated-next-id 0))
                (intern-pool-capacity-abort)
                (let
                  [persistent-name : String
                    (intern-compat-state-persistent-substring-ref
                      state
                      text
                      start
                      len)]
                  (begin
                    (cfg
                      compile-profile
                      (intern-profile-add!
                        state.profile-metrics-address
                        intern-profile-slice-miss-metric
                        1))
                    (owned_view.compiler-owned-cell-set!
                      state.pool-slots
                      id
                      (owned_view.compiler-owned-shared-view persistent-name))
                    (intern-map-dirty-note!
                      state.map-dirty-log
                      (intern-map-dirty-source-base)
                      cursor)
                    (owned_view.compiler-owned-cell-set!
                      state.map-id-slots
                      cursor
                      (intern-id-slot-encode id))
                    (owned_view.compiler-owned-cell-set!
                      state.map-hash-slots
                      cursor
                      hash)
                    (owned_view.compiler-owned-cell-set!
                      state.pool-count
                      0
                      (+ id 1))
                    (cfg
                      (any compile-profile test)
                      (intern-profile-note-source-record-live!
                        state.profile-metrics-address
                        (+ id 1)))
                    (intern-compat-state-record-qualified-metadata-ref!
                      state
                      id
                      persistent-name)
                    (set! out id)
                    (set! done true)))))
            (let
              [slot-id : i64
                (intern-id-slot-decode (array-ref state.map-id-slots cursor))]
              [slot-hash : i64 (array-ref state.map-hash-slots cursor)]
              [slot-key : (& state str)
                (& (array-ref state.pool-slots slot-id))]
              (if (and
                (= slot-hash hash)
                (intern-string-slice-eq? slot-key text start len))
                (begin
                  (cfg
                    compile-profile
                    (intern-profile-add!
                      state.profile-metrics-address
                      intern-profile-slice-hit-metric
                      1))
                  (set! out slot-id)
                  (set! done true))
                (begin
                  (set! cursor (intern-bucket (+ cursor 1) capacity))
                  (+= steps 1)))))))
      (begin
        (cfg
          (any compile-profile test)
          (intern-profile-note-source-map-probe!
            state.profile-metrics-address
            (if done
              (+ steps 1)
              steps)))
        out))))

(define (intern-compat-state-source-slice-id-ready-ref
  [state : (& state InternCompatState)]
  [text : (& text str)]
  [start : i64]
  [len : i64]) : InternId
  (begin
    (cfg
      compile-profile
      (begin
        (intern-profile-add!
          state.profile-metrics-address
          intern-profile-source-symbol-metric
          1)
        (intern-profile-add!
          state.profile-metrics-address
          intern-profile-source-symbol-bytes-metric
          len)))
    (intern-id-from-renderable
      (intern-compat-state-intern-slice-ready-ref state text start len))))

(define (intern-compat-state-source-slice-id
  [state : (&mut state InternCompatState)]
  [text : (& text str)]
  [start : i64]
  [len : i64]) : InternId
  (intern-compat-state-ensure-ready! state)
  (intern-compat-state-source-slice-id-ready-ref (& state) text start len))

(define (intern-compat-state-lookup
  [state : (& state InternCompatState)]
  [name : (& name str)]) : InternLookup
  (if (array-ref state.map-ready 0)
    (let
      [capacity : i64 (array-length state.map-id-slots)]
      [hash : i64
        (cfg
          compile-profile
          (intern-compat-state-hash-ref (& state) (& name))
          (intern-hash name))]
      [cursor : i64 (intern-bucket hash capacity)]
      [steps : i64 0]
      [out : InternLookup InternLookupMissing]
      [done : bool false]
      (while (and (not done) (< steps capacity))
        (let
          [stored-empty? : bool
            (intern-id-slot-empty? (array-ref state.map-id-slots cursor))]
          (if stored-empty?
            (set! done true)
            (let
              [slot-id : i64
                (intern-id-slot-decode (array-ref state.map-id-slots cursor))]
              [slot-hash : i64 (array-ref state.map-hash-slots cursor)]
              [slot-key : (& state str)
                (& (array-ref state.pool-slots slot-id))]
              (if (and
                (= slot-hash hash)
                (intern-private-string-eq slot-key name))
                (begin
                  (set! out (InternLookupFound slot-id))
                  (set! done true))
                (begin
                  (set! cursor (intern-bucket (+ cursor 1) capacity))
                  (+= steps 1)))))))
      (begin
        (cfg
          (any compile-profile test)
          (intern-profile-note-source-map-probe!
            state.profile-metrics-address
            (if done
              (+ steps 1)
              steps)))
        out))
    (InternLookupMissing)))

(defmacro (intern-compat-state-str [state : Expr] [id : Expr]) : String
  `(intern-array-shared-view (__tl-project-field-name ,state "pool-slots") ,id))

;; The spelling of plain pool `id` in the state stored at `address`, read in
;; place: copying the whole state out to read one slot costs more than the read.
(define (intern-compat-state-address-str [address : i64] [id : i64]) : String
  (unsafe
    (intern-compat-state-str
      (deref (int->ptr address : (Ptr InternCompatState)))
      id)))

(define (intern-compat-state-id-str
  [state : (& state InternCompatState)]
  [id : InternId]) : String
  (intern-compat-state-str state (intern-id-value id)))

(define (intern-compat-state-syntax-name-text-or
  [state : (& state InternCompatState)]
  [id : i64]
  [fallback : String]) : String
  (let
    [source-id : i64 (intern-syntax-source-name-id-or id -1)]
    (if (>= source-id 0)
      (intern-compat-state-str state source-id)
      fallback)))

(define (intern-compat-state-syntax-id-text
  [state : (& state InternCompatState)]
  [id : InternSyntaxId]) : String
  (intern-compat-state-syntax-name-text-or state (intern-syntax-id-value id) ""))

(define (intern-compat-state-qualified?
  [state : (& state InternCompatState)]
  [id : i64]) : bool
  (array-ref state.pool-qualified-slots id))

(define (intern-compat-state-qualified-module-id
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (intern-id-slot-decode (array-ref state.pool-module-id-slots id)))

(define (intern-compat-state-qualified-base-id
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (intern-id-slot-decode (array-ref state.pool-base-id-slots id)))

(define (intern-compat-state-first-dot
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (cast (array-ref state.pool-first-dot-slots id) : i64))

(define (intern-compat-state-leading-dot-id
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (intern-id-slot-decode (array-ref state.pool-leading-dot-id-slots id)))

(define (intern-compat-state-dotted-prefix-id
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (intern-id-slot-decode (array-ref state.pool-dotted-prefix-id-slots id)))

(define (intern-compat-state-dotted-tail-id
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (let
    [base-id : i64
      (if (intern-compat-state-qualified? state id)
        (intern-compat-state-qualified-base-id state id)
        id)]
    (if (< (intern-compat-state-first-dot state base-id) 0)
      -1
      (let
        [tail-id : i64
          (intern-id-slot-decode (array-ref state.pool-base-id-slots base-id))]
        (if (= tail-id base-id)
          -1
          tail-id)))))

(define (intern-compat-state-dotted-final-id
  [state : (& state InternCompatState)]
  [id : i64]) : i64
  (let
    [current : i64
      (if (intern-compat-state-qualified? state id)
        (intern-compat-state-qualified-base-id state id)
        id)]
    [done : bool false]
    (while (not done)
      (let
        [tail-id : i64 (intern-compat-state-dotted-tail-id state current)]
        (if (< tail-id 0)
          (set! done true)
          (set! current tail-id))))
    current))

(define (intern-compat-state-dotted?
  [state : (& state InternCompatState)]
  [id : i64]) : bool
  (>= (intern-compat-state-first-dot state id) 0))

(define (intern-compat-state-macro-local-name-id?
  [state : (& state InternCompatState)]
  [id : i64]) : bool
  (=
    (array-ref state.pool-macro-prefix-class-slots id)
    (cast (intern-macro-prefix-class-local) : u8)))

;; A retiring state's structural generations are separate arenas; the caller
;; releases them, then destroys the state's persistent arena.
(define (intern-compat-state-release-structural-generations!
  [state : (&mut state InternCompatState)]) : unit
  (intern-structural-table-release-generations!
    (&mut state.structural-table-cell)))

(define (intern-compat-state-install! [state : (& state InternCompatState)]) : unit
  (let
    [state : InternCompatState
      (owned_view.compiler-owned-reference-shared-view state)]
    [next-table-id : i64 (intern-compat-state-table-id state)]
    (begin
      (set! intern-active-table-id-value next-table-id)
      (set! intern-pool-slots state.pool-slots)
      (set! intern-pool-qualified-slots state.pool-qualified-slots)
      (set! intern-pool-last-slash-slots state.pool-last-slash-slots)
      (set! intern-pool-first-dot-slots state.pool-first-dot-slots)
      (set! intern-pool-leading-dot-id-slots state.pool-leading-dot-id-slots)
      (set!
        intern-pool-dotted-prefix-id-slots
        state.pool-dotted-prefix-id-slots)
      (set! intern-pool-module-id-slots state.pool-module-id-slots)
      (set! intern-pool-base-id-slots state.pool-base-id-slots)
      (set!
        intern-pool-macro-prefix-class-slots
        state.pool-macro-prefix-class-slots)
      (set! intern-pool-count (array-ref state.pool-count 0))
      (set! intern-generated-next-id (array-ref state.generated-next-id 0))
      (set! intern-map-id-slots state.map-id-slots)
      (set! intern-map-hash-slots state.map-hash-slots)
      (set! intern-generated-map-id-slots state.generated-map-id-slots)
      (set! intern-generated-map-hash-slots state.generated-map-hash-slots)
      (set! intern-generated-canonical-words state.generated-canonical-words)
      (set! intern-map-dirty-log state.map-dirty-log)
      (set! intern-map-ready (array-ref state.map-ready 0))
      (set! intern-reset-generation (array-ref state.reset-generation 0))
      (set! intern-name-cache-ready false)
      (set! intern-persistent-arena (array-ref state.persistent-arena 0))
      (set!
        intern-persistent-arena-floor-mark
        (array-ref state.persistent-arena-floor-mark 0))
      (set! intern-structural-table-cell state.structural-table-cell)
      (cfg
        (any compile-profile test)
        (set!
          intern-active-profile-metrics-address
          state.profile-metrics-address)
        unit)
      (intern-active-structural-sync! (& intern-structural-table-cell)))))

(define (intern-compat-state-capture-from-globals!
  [state : (&mut state InternCompatState)]) : unit
  (set! (array-ref state.pool-count 0) intern-pool-count)
  (set! (array-ref state.generated-next-id 0) intern-generated-next-id)
  (set! (array-ref state.map-ready 0) intern-map-ready)
  (set! (array-ref state.reset-generation 0) intern-reset-generation)
  (set! (array-ref state.persistent-arena 0) intern-persistent-arena)
  (set!
    (array-ref state.persistent-arena-floor-mark 0)
    intern-persistent-arena-floor-mark))

;; Compatibility-only observation for state-isolation tests. Production
;; state-owned operations use `intern-compat-state-persistent-arena` instead.
(define (intern-persistent-arena-handle) : i64
  intern-persistent-arena)

(define (intern-persistent-arena-reset!) : unit
  (let
    [old-arena : i64 intern-persistent-arena]
    [new-arena : i64 (tl_arena_make)]
    [prev-arena : i64 (tl_arena_current)]
    (intern-structural-table-release-generations!
      (&mut intern-structural-table-cell))
    (set! intern-persistent-arena new-arena)
    (set! intern-persistent-arena-floor-mark 0)
    (if (= prev-arena old-arena)
      (unsafe
        (tl_arena_set new-arena))
      unit)
    (intern-structural-table-reinitialize-in-arena!
      (&mut intern-structural-table-cell)
      new-arena)
    (intern-active-structural-sync! (& intern-structural-table-cell))
    (unsafe
      (tl_arena_destroy old-arena))
    (intern-persistent-arena-floor-refresh!)))

(define (intern-persistent-arena-floor-refresh!) : unit
  (in-arena
    (unsafe
      (arena.from-raw-handle intern-persistent-arena))
    (set! intern-persistent-arena-floor-mark (tl_region_mark))))

(define (intern-persistent-arena-floor-ensure!) : unit
  (if (= intern-persistent-arena-floor-mark 0)
    (intern-persistent-arena-floor-refresh!)
    unit))

(define (intern-persistent-arena-reset-to-floor!) : unit
  (let
    [prev-arena : i64 (tl_arena_current)]
    (intern-structural-table-reset-to-floor!
      (&mut intern-structural-table-cell))
    (intern-persistent-arena-floor-ensure!)
    (unsafe
      (tl_arena_set intern-persistent-arena)
      (tl_region_reset intern-persistent-arena-floor-mark))
    (intern-active-structural-sync! (& intern-structural-table-cell))
    (unsafe
      (tl_arena_set prev-arena))))

;: Word-at-a-time multiply-mix hash over the raw bytes. The hash only affects
;: bucket placement, never the id a string gets (ids are insertion-ordered),
;: so the function is free to change: byte-at-a-time djb2 was a large share of
;: a self-compile profile. Eight bytes are folded per step with a wrapping
;: multiply; the byte tail is assembled into one final word. Overflow wraps in
;: i64; the result may be negative, which is fine -- the bucket mask keeps only
;: the low bits.
;; --- compile-profile interning instrumentation ---
;; Deterministic per (compiler, input) counters that drive the redundant-
;; interning elimination work: hash-words counts every string hash (the real
;; cost), and the entry counters attribute those hashes to intern/intern-slice/
;; intern-lookup. The render counter records each successful intern-str call,
;; so an invalid ID in a diagnostic does not count as semantic render work. The
;; driver writes the rows at compile end.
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

;; Slots 140-222 belong to the backend and register-allocation census cfgs.
;; Keep fixed-storage observations after that entire range so one compiler may
;; enable profiling and a census together without aliasing job-owned metrics.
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

;; Installed compatibility calls select the metrics belonging to the installed
;; intern owner. Counter storage itself is never process-global; explicit-state
;; operations use `InternCompatState.profile-metrics-address` directly.
(cfg
  (any compile-profile test)
  (define intern-active-profile-metrics-address : u64
    (cast 0 : u64)))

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
    (if (= metrics-address (cast 0 : u64))
      unit
      (intern-active-i64-set! metrics-address metric value))))

(cfg
  (any compile-profile test)
  (define (intern-profile-add!
    [metrics-address : u64]
    [metric : i64]
    [value : i64]) : unit
    (if (= metrics-address (cast 0 : u64))
      unit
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
    (if (> value (intern-profile-value metrics-address metric))
      (intern-profile-set! metrics-address metric value)
      unit)))

;; These rows report reserved payload bytes for the nine fixed record columns
;; and the two fixed map columns, plus the canonical map's reverse bitmap.
;; Dynamic-array headers are owner metadata, not capacity-proportional storage,
;; so they are deliberately excluded.
(cfg
  (any compile-profile test)
  (define (intern-profile-record-reserved-bytes) : i64
    (*
      (intern-capacity)
      (+
        (comptime (size-of (type String)))
        (+
          (comptime (size-of (type bool)))
          (+
            (* 2 (comptime (size-of (type i32))))
            (+
              (* 4 (comptime (size-of (type InternSlotId))))
              (comptime (size-of (type u8))))))))))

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
  (define (intern-profile-storage-initialize! [metrics-address : u64]) : unit
    (intern-profile-set!
      metrics-address
      intern-profile-source-record-capacity-metric
      (intern-capacity))
    (intern-profile-set!
      metrics-address
      intern-profile-generated-record-capacity-metric
      (intern-capacity))
    (intern-profile-set!
      metrics-address
      intern-profile-record-reserved-bytes-metric
      (intern-profile-record-reserved-bytes))
    (intern-profile-set!
      metrics-address
      intern-profile-source-map-capacity-metric
      (intern-capacity))
    (intern-profile-set!
      metrics-address
      intern-profile-source-map-reserved-bytes-metric
      (intern-profile-map-reserved-bytes (intern-capacity)))
    (intern-profile-set!
      metrics-address
      intern-profile-canonical-map-capacity-metric
      intern-generated-map-capacity)
    (intern-profile-set!
      metrics-address
      intern-profile-canonical-map-reserved-bytes-metric
      (+
        (intern-profile-map-reserved-bytes intern-generated-map-capacity)
        (*
          (intern-generated-canonical-word-count)
          (comptime (size-of (type i64))))))))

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
      (intern-profile-set! metrics-address metric 0))
    (intern-profile-storage-initialize! metrics-address)))

(cfg
  (any compile-profile test)
  (define (intern-profile-note-storage-reset!
    [metrics-address : u64]
    [source-live : i64]) : unit
    (intern-profile-set!
      metrics-address
      intern-profile-source-record-live-metric
      source-live)
    (intern-profile-set!
      metrics-address
      intern-profile-source-map-live-metric
      source-live)
    (intern-profile-set!
      metrics-address
      intern-profile-generated-record-live-metric
      0)
    (intern-profile-set!
      metrics-address
      intern-profile-canonical-map-live-metric
      0)))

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
    (intern-profile-note-source-bytes intern-active-profile-metrics-address len)))

(cfg
  (any compile-profile test)
  (define (intern-profile-note-slice [metrics-address : u64] [len : i64]) : unit
    (intern-profile-add! metrics-address intern-profile-slice-metric 1)
    (intern-profile-add! metrics-address intern-profile-slice-bytes-metric len)))

(cfg
  (any compile-profile test)
  (define (intern-profile-note-lookup [metrics-address : u64]) : unit
    (intern-profile-add! metrics-address intern-profile-lookup-metric 1)))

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
      intern-active-profile-metrics-address
      src
      start
      len)
    (let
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

(define (intern-hash [s : (& s str)]) : i64
  (intern-hash-words
    (unsafe
      (string-data s))
    0
    (__tl_string_length s)))

(cfg
  compile-profile
  (define (intern-compat-state-hash-ref
    [state : (& state InternCompatState)]
    [s : (& s str)]) : i64
    (intern-hash-words-with-profile
      state.profile-metrics-address
      (unsafe
        (string-data s))
      0
      (__tl_string_length s))))

;: Hash over a source slice without first allocating a substring.
(define (intern-hash-slice [s : (& s str)] [start : i64] [len : i64]) : i64
  (intern-hash-words
    (unsafe
      (string-data s))
    start
    len))

(cfg
  compile-profile
  (define (intern-compat-state-hash-slice-ref
    [state : (& state InternCompatState)]
    [s : (& s str)]
    [start : i64]
    [len : i64]) : i64
    (intern-hash-words-with-profile
      state.profile-metrics-address
      (unsafe
        (string-data s))
      start
      len)))

;: Mask `hash` into `[0, capacity)`; capacity is a power of two.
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

(define (intern-persistent-substring
  [text : (& text str)]
  [start : i64]
  [len : i64]) : String
  (let
    [prev-arena : i64 (tl_arena_current)]
    (if (= prev-arena intern-persistent-arena)
      (let
        [copied : String (intern-substring text start len)]
        (set! intern-persistent-arena (tl_arena_current))
        copied)
      (let
        [out : String
          (begin
            (unsafe
              (tl_arena_set intern-persistent-arena))
            (let
              [copied : String (intern-substring text start len)]
              (set! intern-persistent-arena (tl_arena_current))
              (unsafe
                (tl_arena_set prev-arena))
              copied))]
        out))))

(define (intern-persistent-copy [text : (& text str)]) : String
  (intern-persistent-substring text 0 (__tl_string_length text)))

;; Explicit structural-session caches share the source-name session's
;; persistent arena. Keep this small boundary here so the structural adapter
;; does not need to duplicate arena switching and byte-copy details.
(define (intern-persistent-copy-in-arena [arena-handle : i64] [text : String]) : String
  (if (= (tl_arena_current) arena-handle)
    text
    (in-arena
      (unsafe
        (arena.from-raw-handle arena-handle))
      (intern-substring text 0 (__tl_string_length text)))))

(define (intern-composite-rendered-name [id : i64]) : String
  (if (or (intern-composite-pair-id? id) (intern-composite-triple-id? id))
    (owned_view.compiler-owned-element-view
      (__tl-project-field
        (array-ref (intern-global-shared-view intern-structural-table-cell) 0)
        rendered-names)
      (- (bit-and id (intern-structural-key-index-mask)) 1))
    ""))

(define (intern-composite-rendered-name-record! [id : i64] [name : (& str)]) : String
  (let
    [cached : String (intern-composite-rendered-name id)]
    (if (> (__tl_string_length cached) 0)
      cached
      (let
        [persistent : String (intern-persistent-copy name)]
        [index : i64 (- (bit-and id (intern-structural-key-index-mask)) 1)]
        (set!
          (array-ref
            (__tl-project-field
              (array-ref intern-structural-table-cell 0)
              rendered-names)
            index)
          (owned_view.compiler-owned-shared-view persistent))
        persistent))))

;: Reserve a source id from the low end of the shared pool. Generated ids grow
;: down from the high end, so neither kind can silently overwrite the other.
(define (intern-source-id-allocate!) : i64
  (if (> intern-pool-count intern-generated-next-id)
    (intern-pool-capacity-abort)
    (let
      [id : i64 intern-pool-count]
      (begin
        (set! intern-pool-count (+ id 1))
        (cfg
          (any compile-profile test)
          (intern-profile-note-source-record-live!
            intern-active-profile-metrics-address
            (+ id 1)))
        id))))

(define (intern-generated-id-allocate!) : i64
  (if (< intern-generated-next-id intern-pool-count)
    (intern-pool-capacity-abort)
    (let
      [id : i64 intern-generated-next-id]
      (begin
        (set! intern-generated-next-id (- id 1))
        (cfg
          (any compile-profile test)
          (intern-profile-note-generated-record-live!
            intern-active-profile-metrics-address
            (- (intern-capacity) id)))
        id))))

(define (intern-compat-state-generated-scalars-publish-if-active!
  [state : (& state InternCompatState)]) : unit
  (when
    (= (intern-active-table-id) (intern-compat-state-table-id state))
    (set! intern-pool-count (array-ref state.pool-count 0))
    (set! intern-generated-next-id (array-ref state.generated-next-id 0))
    (set! intern-map-ready (array-ref state.map-ready 0))
    (set! intern-reset-generation (array-ref state.reset-generation 0))))

;; State-owned generated allocation. Generated ids share the same high-end
;; lane as the compatibility allocator, but all metadata and the monotonic
;; counter live in the supplied state; no active-table installation is needed.
(define (intern-compat-state-generated-name-store
  [state : (&mut state InternCompatState)]
  [name : (& str)]
  [qualified : bool]
  [module-id : i64]
  [base-id : i64]) : i64
  (begin
    (if (array-ref state.map-ready 0)
      unit
      (intern-compat-state-reset! state))
    (cfg
      compile-profile
      (intern-profile-note-generated state.profile-metrics-address))
    (let
      [next-id : i64 (array-ref state.generated-next-id 0)]
      (if (< next-id (intern-compat-state-pool-len state))
        (intern-pool-capacity-abort)
        (let
          [persistent-name : String
            (intern-compat-state-persistent-copy state name)]
          (begin
            ;; Classified before the name moves into its slot.
            (set!
              (array-ref state.pool-macro-prefix-class-slots next-id)
              (intern-private-macro-prefix-class (& persistent-name)))
            (set! (array-ref state.pool-qualified-slots next-id) qualified)
            (set!
              (array-ref state.pool-last-slash-slots next-id)
              (if qualified
                (cast (intern-private-last-slash (& persistent-name)) : i32)
                (cast -1 : i32)))
            (set! (array-ref state.pool-slots next-id) persistent-name)
            (set!
              (array-ref state.pool-first-dot-slots next-id)
              (cast -1 : i32))
            (set!
              (array-ref state.pool-leading-dot-id-slots next-id)
              (intern-id-slot-encode -1))
            (set!
              (array-ref state.pool-dotted-prefix-id-slots next-id)
              (intern-id-slot-encode -1))
            (set!
              (array-ref state.pool-module-id-slots next-id)
              (intern-id-slot-encode module-id))
            (set!
              (array-ref state.pool-base-id-slots next-id)
              (intern-id-slot-encode
                (if qualified
                  base-id
                  next-id)))
            (set! (array-ref state.generated-next-id 0) (- next-id 1))
            (cfg
              (any compile-profile test)
              (intern-profile-note-generated-record-live!
                state.profile-metrics-address
                (- (intern-capacity) next-id)))
            ;; An installed legacy consumer observes scalar counters through
            ;; the compatibility globals even though the owned arrays are
            ;; already shared. Keep that view coherent without installing an
            ;; inactive state or adding a lowerer-side bridge.
            (intern-compat-state-generated-scalars-publish-if-active! state)
            next-id))))))

(define (intern-compat-state-generated-name
  [state : (&mut state InternCompatState)]
  [name : (& str)]) : i64
  (intern-compat-state-generated-name-store state name false -1 -1))

(define (intern-compat-state-generated-canonical-name-at
  [state : (&mut state InternCompatState)]
  [name : String]
  [hash : i64]
  [cursor : i64]
  [steps : i64]
  [qualified : bool]
  [module-id : i64]
  [base-id : i64]) : i64
  (let
    [capacity : i64 (array-length state.generated-map-id-slots)]
    (if (>= steps capacity)
      (abort.compiler-abort
        "tl: compiler_intern.intern-compat-state-generated-canonical-name-at: generated name map exhausted\n")
      (let
        [stored-id : InternSlotId
          (array-ref state.generated-map-id-slots cursor)]
        (if (intern-id-slot-empty? stored-id)
          (let
            [id : i64
              (intern-compat-state-generated-name-store
                state
                (& name)
                qualified
                module-id
                base-id)]
            (begin
              (intern-map-dirty-note!
                state.map-dirty-log
                (intern-map-dirty-generated-base)
                cursor)
              (set!
                (array-ref state.generated-map-id-slots cursor)
                (intern-id-slot-encode id))
              (set! (array-ref state.generated-map-hash-slots cursor) hash)
              (intern-generated-canonical-mark!
                state.generated-canonical-words
                id)
              (cfg
                (any compile-profile test)
                (begin
                  (intern-profile-note-canonical-map-probe!
                    state.profile-metrics-address
                    (+ steps 1))
                  (intern-profile-note-canonical-map-insert!
                    state.profile-metrics-address)))
              id))
          (let
            [slot-id : i64 (intern-id-slot-decode stored-id)]
            [slot-hash : i64 (array-ref state.generated-map-hash-slots cursor)]
            (if (and
              (= slot-hash hash)
              (intern-private-string-eq-places
                (array-ref state.pool-slots slot-id)
                name)
              (if qualified
                (and
                  (intern-compat-state-qualified? state slot-id)
                  (=
                    (intern-compat-state-qualified-module-id state slot-id)
                    module-id)
                  (=
                    (intern-compat-state-qualified-base-id state slot-id)
                    base-id))
                (and
                  (not (intern-compat-state-qualified? state slot-id))
                  (<
                    (cast (array-ref state.pool-first-dot-slots slot-id) : i64)
                    0))))
              (begin
                (cfg
                  (any compile-profile test)
                  (intern-profile-note-canonical-map-probe!
                    state.profile-metrics-address
                    (+ steps 1)))
                slot-id)
              (intern-compat-state-generated-canonical-name-at
                state
                name
                hash
                (intern-bucket (+ cursor 1) capacity)
                (+ steps 1)
                qualified
                module-id
                base-id))))))))

(define (intern-compat-state-generated-canonical-name
  [state : (&mut state InternCompatState)]
  [name : String]) : i64
  (if (array-ref state.map-ready 0)
    unit
    (intern-compat-state-reset! state))
  (let
    [capacity : i64 (array-length state.generated-map-id-slots)]
    [hash : i64
      (cfg
        compile-profile
        (intern-compat-state-hash-ref state (& name))
        (intern-hash name))]
    (intern-compat-state-generated-canonical-name-at
      state
      name
      hash
      (intern-bucket hash capacity)
      0
      false
      -1
      -1)))

(define (intern-compat-state-generated-canonical-qualified-name
  [state : (&mut state InternCompatState)]
  [name : String]
  [module-id : i64]
  [base-id : i64]) : i64
  (if (or (< module-id 0) (< base-id 0))
    (abort.compiler-abort
      "tl: compiler_intern.intern-compat-state-generated-canonical-qualified-name: invalid qualified name component\n")
    unit)
  (if (array-ref state.map-ready 0)
    unit
    (intern-compat-state-reset! state))
  (let
    [capacity : i64 (array-length state.generated-map-id-slots)]
    [hash : i64
      (bit-xor
        (cfg
          compile-profile
          (intern-compat-state-hash-ref state (& name))
          (intern-hash name))
        (bit-xor
          4611686018427387904
          (bit-xor (shl module-id 1) (shl base-id 18))))]
    (intern-compat-state-generated-canonical-name-at
      state
      name
      hash
      (intern-bucket hash capacity)
      0
      true
      module-id
      base-id)))

;; Reserve a renderable generated-symbol lane without constructing its text.
;; The caller owns the structural record and must materialize the exact spelling
;; before crossing a text boundary. Metadata consumers can use the handle in the
;; meantime with the same zero-cost array access as every other generated name.
(define (intern-compat-state-generated-symbol-handle
  [state : (&mut state InternCompatState)]) : i64
  (if (array-ref state.map-ready 0)
    unit
    (intern-compat-state-reset! state))
  (let
    [next-id : i64 (array-ref state.generated-next-id 0)]
    (if (< next-id (intern-compat-state-pool-len state))
      (intern-pool-capacity-abort)
      (begin
        (set! (array-ref state.pool-slots next-id) "")
        (set! (array-ref state.pool-qualified-slots next-id) false)
        (set! (array-ref state.pool-last-slash-slots next-id) (cast -1 : i32))
        (set! (array-ref state.pool-first-dot-slots next-id) (cast -1 : i32))
        (set!
          (array-ref state.pool-leading-dot-id-slots next-id)
          (intern-id-slot-encode -1))
        (set!
          (array-ref state.pool-dotted-prefix-id-slots next-id)
          (intern-id-slot-encode -1))
        (set!
          (array-ref state.pool-module-id-slots next-id)
          (intern-id-slot-encode -1))
        (set!
          (array-ref state.pool-base-id-slots next-id)
          (intern-id-slot-encode next-id))
        (set! (array-ref state.generated-next-id 0) (- next-id 1))
        (cfg
          (any compile-profile test)
          (intern-profile-note-generated-record-live!
            state.profile-metrics-address
            (- (intern-capacity) next-id)))
        (intern-compat-state-generated-scalars-publish-if-active! state)
        next-id))))

(define (intern-compat-state-generated-symbol-materialize!
  [state : (&mut state InternCompatState)]
  [id : i64]
  [name : (& str)]) : String
  (if (intern-compat-state-generated-id-active? state id)
    (let
      [cached : String (intern-array-shared-view state.pool-slots id)]
      (if (> (intern-private-string-length cached) 0)
        cached
        (let
          [persistent : String (intern-compat-state-persistent-copy state name)]
          (set!
            (array-ref state.pool-slots id)
            (owned_view.compiler-owned-shared-view persistent))
          persistent)))
    (abort.compiler-abort
      "tl: compiler_intern.intern-compat-state-generated-symbol-materialize!: inactive generated name ID\n")))

;; Both components already have identities, including a generated tail that
;; may share its display spelling with a member of another module.
(define (intern-compat-state-generated-alias-member
  [state : (&mut state InternCompatState)]
  [alias : i64]
  [member : i64]
  [module : i64]
  [name : (& str)]) : i64
  (let
    [id : i64 (intern-compat-state-generated-symbol-handle state)]
    (intern-compat-state-generated-symbol-materialize! state id name)
    (set!
      (array-ref state.pool-first-dot-slots id)
      (cast (intern-private-first-dot name) : i32))
    (set!
      (array-ref state.pool-leading-dot-id-slots id)
      (intern-id-slot-encode alias))
    (set!
      (array-ref state.pool-dotted-prefix-id-slots id)
      (intern-id-slot-encode alias))
    (set!
      (array-ref state.pool-base-id-slots id)
      (intern-id-slot-encode member))
    (set!
      (array-ref state.pool-module-id-slots id)
      (intern-id-slot-encode module))
    id))

;; A generated alias member retains dotted source lookup and also records the
;; resolved owner and exact member. Other generated dotted names have no owner
;; in this metadata lane.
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
  (and
    (>= id (intern-compat-state-pool-len state))
    (> id (array-ref state.generated-next-id 0))
    (< id (intern-capacity))))

(define (intern-compat-state-generated-count
  [state : (& state InternCompatState)]) : i64
  (- (- (intern-capacity) 1) (array-ref state.generated-next-id 0)))

(define (intern-generated-id-active? [id : i64]) : bool
  (and
    (>= id intern-pool-count)
    (> id intern-generated-next-id)
    (< id (intern-capacity))))

;; Snapshot producers enumerate generated identities in allocation order. The
;; high-end numeric representation is deliberately kept behind these helpers:
;; serialized consumers must rebuild process-local identities instead of
;; treating an id from the producing generation as portable.
(define (intern-generated-count) : i64
  (- (- (intern-capacity) 1) intern-generated-next-id))

;; Explicit structural identities mirror the active compatibility helpers while
;; selecting the owner/session table from the argument.  Structural ids are
;; never inserted into the source string interner.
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
    (intern-array-shared-view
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
    (if (> (__tl_string_length cached) 0)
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

(define (intern-generated-id-at-allocation-index [index : i64]) : i64
  (if (or (< index 0) (>= index (intern-generated-count)))
    -1
    (- (- (intern-capacity) 1) index)))

(define (intern-generated-canonical-id-at? [id : i64]) : bool
  (and
    (intern-renderable-id? id)
    (not
      (=
        (bit-and
          (array-ref intern-generated-canonical-words (shr id 6))
          (shl 1 (bit-and id 63)))
        0))))

(define (intern-generated-canonical-id? [id : i64]) : bool
  (and (intern-generated-id-active? id) (intern-generated-canonical-id-at? id)))

(define (intern-private-last-slash [name : (& name str)]) : i64
  (let
    [n : i64 (intern-private-string-length name)]
    [slash : i64 -1]
    (for [i (iterator.range 0 n)]
      (if (= (intern-private-string-ref name i) '/')
        (set! slash i)
        unit))
    slash))

;; Generated-symbol roles are deliberately outside the source/generated id
;; lanes. They are structural recipe tags, never renderable symbols by
;; themselves. A role recipe is a triple of (role, qualification, components),
;; where qualification is zero or a structural (module, base) pair.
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

;; SPMD package ABI roles keep the versioned identity recipe distinct from the
;; linker symbol derived from its stable hash. Result wrappers are shared by
;; package exports and same-program private helpers; their structural base
;; handle keeps those two domains distinct without spelling-based lookup.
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

(define (intern-compat-state-generated-role-refresh-active!
  [state : (&mut state InternCompatState)]) : unit
  ;; Parsing, macro expansion, and typechecking still have compatibility
  ;; callers that reserve generated IDs through the installed global view.
  ;; A driver-owned state captured before those phases shares the arrays but
  ;; not their scalar frontier cells, so refresh that frontier immediately
  ;; before a role handle is reserved. Inactive simultaneous states remain
  ;; fully independent and are never installed here.
  (if (= (intern-active-table-id) (intern-compat-state-table-id state))
    (intern-compat-state-capture-from-globals! state)
    unit))

(define (intern-compat-state-generated-role-symbol-id-from-key
  [state : (&mut state InternCompatState)]
  [role : i64]
  [key : i64]
  [qualified : bool]
  [module-id : i64]
  [base-id : i64]) : i64
  (let
    [index : i64 (- (bit-and key (intern-structural-key-index-mask)) 1)]
    [table : InternStructuralTable
      (intern-array-shared-view state.structural-table-cell 0)]
    [existing : InternSlotId (array-ref table.generated-symbol-handles index)]
    (if (not (intern-id-slot-empty? existing))
      (let
        [id : i64 (intern-id-slot-decode existing)]
        ;; A legacy/global caller can publish this shared record after the
        ;; active explicit-state view captured its scalar frontier. Refresh
        ;; only that stale reuse case; known handles and inactive independent
        ;; states keep the fast path.
        (if (intern-compat-state-generated-id-active? state id)
          unit
          (intern-compat-state-generated-role-refresh-active! state))
        (if (intern-compat-state-generated-id-active? state id)
          unit
          (abort.compiler-abort
            "tl: compiler_intern.intern-compat-state-generated-role-symbol-id-from-key: inactive generated role name ID\n"))
        id)
      (let
        [_refresh-active : unit
          (intern-compat-state-generated-role-refresh-active! state)]
        [id : i64 (intern-compat-state-generated-symbol-handle state)]
        ;; Structural role membership is an internal O(1) query. Generated
        ;; role names never use source dotted-name metadata, so retain the
        ;; negative role tag in that lane through materialization.
        (set! (array-ref state.pool-first-dot-slots id) (cast role : i32))
        (when
          qualified
          (set! (array-ref state.pool-qualified-slots id) true)
          (set!
            (array-ref state.pool-module-id-slots id)
            (intern-id-slot-encode module-id))
          (set!
            (array-ref state.pool-base-id-slots id)
            (intern-id-slot-encode base-id)))
        ;; Allocation may grow unrelated state arrays, but the structural
        ;; table is arena-stable. Reload it before publishing the handle so
        ;; the write always targets the current record storage.
        (set!
          (array-ref
            (__tl-project-field
              (array-ref state.structural-table-cell 0)
              generated-symbol-handles)
            index)
          (intern-id-slot-encode id))
        id))))

(define (intern-compat-state-generated-role-symbol-id
  [state : (&mut state InternCompatState)]
  [role : i64]
  [components : i64]) : i64
  (if (array-ref state.map-ready 0)
    unit
    (intern-compat-state-reset! state))
  (let
    [key : i64 (intern-compat-state-generated-role-key state role 0 components)]
    (intern-compat-state-generated-role-symbol-id-from-key
      state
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
      (if (array-ref state.map-ready 0)
        unit
        (intern-compat-state-reset! state))
      (let
        [qualification : i64
          (intern-compat-state-composite-pair-id state module-id base-id)]
        [key : i64
          (intern-compat-state-generated-role-key
            state
            role
            qualification
            components)]
        (intern-compat-state-generated-role-symbol-id-from-key
          state
          role
          key
          true
          module-id
          base-id)))))

;; Rendering is explicit and idempotent. Constructors above perform no string
;; concatenation or hashing; the caller supplies the legacy spelling only when
;; crossing a diagnostic, serialization, or backend text boundary.
(define (intern-compat-state-generated-role-symbol-materialize!
  [state : (&mut state InternCompatState)]
  [role : i64]
  [id : i64]
  [name : (& str)]) : String
  (if (< (intern-generated-symbol-role-index role) 0)
    (abort.compiler-abort
      "tl: compiler_intern.intern-compat-state-generated-role-symbol-materialize!: invalid generated name role\n")
    (let
      [cached : String (intern-array-shared-view state.pool-slots id)]
      [rendered : String
        (intern-compat-state-generated-symbol-materialize! state id name)]
      (when
        (= (intern-private-string-length cached) 0)
        (set!
          (array-ref state.pool-macro-prefix-class-slots id)
          (intern-private-macro-prefix-class rendered))
        (if (array-ref state.pool-qualified-slots id)
          (set!
            (array-ref state.pool-last-slash-slots id)
            (cast (intern-private-last-slash rendered) : i32))
          unit))
      rendered)))

;; Compatibility wrappers for phases that still operate on the installed
;; compile job. They use the same structural table and generated lane as the
;; explicit-state constructors; no second owner or spelling-keyed cache exists.
(define (intern-generated-role-symbol-handle) : i64
  (if intern-map-ready
    unit
    (intern-reset!))
  (let
    [id : i64 (intern-generated-id-allocate!)]
    (set! (array-ref intern-pool-slots id) "")
    (set! (array-ref intern-pool-qualified-slots id) false)
    (set! (array-ref intern-pool-last-slash-slots id) (cast -1 : i32))
    (set! (array-ref intern-pool-first-dot-slots id) (cast -1 : i32))
    (set!
      (array-ref intern-pool-leading-dot-id-slots id)
      (intern-id-slot-encode -1))
    (set!
      (array-ref intern-pool-dotted-prefix-id-slots id)
      (intern-id-slot-encode -1))
    (set! (array-ref intern-pool-module-id-slots id) (intern-id-slot-encode -1))
    (set! (array-ref intern-pool-base-id-slots id) (intern-id-slot-encode id))
    id))

(define (intern-generated-role-key
  [role : i64]
  [qualification : i64]
  [components : i64]) : i64
  (if (< (intern-generated-symbol-role-index role) 0)
    (abort.compiler-abort
      "tl: compiler_intern.intern-generated-role-key: invalid generated name role\n")
    (intern-composite-triple-id role qualification components)))

(define (intern-generated-role-symbol-id-from-key
  [role : i64]
  [key : i64]
  [qualified : bool]
  [module-id : i64]
  [base-id : i64]) : i64
  (let
    [index : i64 (- (bit-and key (intern-structural-key-index-mask)) 1)]
    [table : InternStructuralTable
      (intern-array-shared-view intern-structural-table-cell 0)]
    [existing : InternSlotId (array-ref table.generated-symbol-handles index)]
    (if (not (intern-id-slot-empty? existing))
      (intern-id-slot-decode existing)
      (let
        [id : i64 (intern-generated-role-symbol-handle)]
        (set! (array-ref intern-pool-first-dot-slots id) (cast role : i32))
        (when
          qualified
          (set! (array-ref intern-pool-qualified-slots id) true)
          (set!
            (array-ref intern-pool-module-id-slots id)
            (intern-id-slot-encode module-id))
          (set!
            (array-ref intern-pool-base-id-slots id)
            (intern-id-slot-encode base-id)))
        (set!
          (array-ref
            (__tl-project-field
              (array-ref intern-structural-table-cell 0)
              generated-symbol-handles)
            index)
          (intern-id-slot-encode id))
        id))))

(define (intern-generated-role-symbol-id [role : i64] [components : i64]) : i64
  (if intern-map-ready
    unit
    (intern-reset!))
  (let
    [key : i64 (intern-generated-role-key role 0 components)]
    (intern-generated-role-symbol-id-from-key role key false -1 -1)))

(define (intern-generated-role-symbol-materialize!
  [role : i64]
  [id : i64]
  [name : (& str)]) : String
  (if (or
    (< (intern-generated-symbol-role-index role) 0)
    (not (intern-generated-id-active? id)))
    (abort.compiler-abort
      "tl: compiler_intern.intern-generated-role-symbol-materialize!: invalid role or inactive generated name ID\n")
    (let
      [cached : String (intern-array-shared-view intern-pool-slots id)]
      (if (> (intern-private-string-length cached) 0)
        cached
        (let
          [rendered : String (intern-persistent-copy name)]
          (set!
            (array-ref intern-pool-slots id)
            (owned_view.compiler-owned-shared-view rendered))
          (set!
            (array-ref intern-pool-macro-prefix-class-slots id)
            (intern-private-macro-prefix-class rendered))
          (if (array-ref intern-pool-qualified-slots id)
            (set!
              (array-ref intern-pool-last-slash-slots id)
              (cast (intern-private-last-slash rendered) : i32))
            unit)
          rendered)))))

(define (intern-compat-state-generated-role-symbol?
  [state : (& state InternCompatState)]
  [id : i64]
  [role : i64]) : bool
  (and
    (>= (intern-generated-symbol-role-index role) 0)
    (intern-compat-state-generated-id-active? state id)
    (= (cast (array-ref state.pool-first-dot-slots id) : i64) role)))

(define (intern-compat-state-generated-role-record-count
  [state : (& state InternCompatState)]) : i64
  (__tl-project-field (array-ref state.structural-table-cell 0) len))

(define (intern-compat-state-generated-role-record-handle-at
  [state : (& state InternCompatState)]
  [index : i64]) : i64
  (let
    [table : InternStructuralTable
      (intern-array-shared-view state.structural-table-cell 0)]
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
    [table : InternStructuralTable
      (intern-array-shared-view state.structural-table-cell 0)]
    (if (or
      (< index 0)
      (>= index table.len)
      (intern-id-slot-empty? (array-ref table.generated-symbol-handles index))
      (not
        (=
          (cast (array-ref table.kinds index) : i64)
          (intern-structural-kind-triple))))
      0
      (array-ref table.lefts index))))

(define (intern-compat-state-generated-role-record-qualification-at
  [state : (& state InternCompatState)]
  [index : i64]) : i64
  (let
    [table : InternStructuralTable
      (intern-array-shared-view state.structural-table-cell 0)]
    (if (or (< index 0) (>= index table.len))
      0
      (array-ref table.middles index))))

(define (intern-compat-state-generated-role-record-components-at
  [state : (& state InternCompatState)]
  [index : i64]) : i64
  (let
    [table : InternStructuralTable
      (intern-array-shared-view state.structural-table-cell 0)]
    (if (or (< index 0) (>= index table.len))
      0
      (array-ref table.rights index))))

(define (intern-private-first-dot [name : (& name str)]) : i64
  (let
    [i : i64 0]
    [n : i64 (intern-private-string-length name)]
    [dot : i64 -1]
    (while (and (< i n) (< dot 0))
      (if (= (intern-private-string-ref name i) '.')
        (set! dot i)
        unit)
      (+= i 1))
    dot))

(define (intern-generated-name-store
  [name : (& str)]
  [qualified : bool]
  [module-id : i64]
  [base-id : i64]) : i64
  (begin
    (if intern-map-ready
      unit
      (intern-reset!))
    (cfg
      compile-profile
      (intern-profile-note-generated intern-active-profile-metrics-address))
    (let
      [persistent-name : String (intern-persistent-copy name)]
      [id : i64 (intern-generated-id-allocate!)]
      (set!
        (array-ref intern-pool-slots id)
        (owned_view.compiler-owned-shared-view persistent-name))
      (set! (array-ref intern-pool-qualified-slots id) qualified)
      (set!
        (array-ref intern-pool-macro-prefix-class-slots id)
        (intern-private-macro-prefix-class persistent-name))
      (set!
        (array-ref intern-pool-last-slash-slots id)
        (if qualified
          (cast (intern-private-last-slash persistent-name) : i32)
          (cast -1 : i32)))
      (set! (array-ref intern-pool-first-dot-slots id) (cast -1 : i32))
      (set!
        (array-ref intern-pool-leading-dot-id-slots id)
        (intern-id-slot-encode -1))
      (set!
        (array-ref intern-pool-dotted-prefix-id-slots id)
        (intern-id-slot-encode -1))
      (set!
        (array-ref intern-pool-module-id-slots id)
        (intern-id-slot-encode module-id))
      (set!
        (array-ref intern-pool-base-id-slots id)
        (intern-id-slot-encode
          (if qualified
            base-id
            id)))
      id)))

;: Allocate an opaque generated symbol. Display punctuation is intentionally
;: not interpreted: hygiene locals may contain `/` without being qualified.
(define (intern-generated-name [name : (& str)]) : i64
  (intern-generated-name-store name false -1 -1))

;: Allocate a generated qualified symbol without hashing its display spelling.
;: The caller supplies the already-known structural module and base identities.
(define (intern-generated-qualified-name
  [name : (& str)]
  [module-id : i64]
  [base-id : i64]) : i64
  (intern-generated-name-store name true module-id base-id))

;: Allocate a generated dotted symbol such as `pkg.Type.Variant`. The caller
;: supplies the first segment, full prefix, and first-dot tail identities, so
;: downstream resolution never has to recover them from the display spelling.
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
      (let
        [id : i64 (intern-generated-name-store name false -1 -1)]
        (set! (array-ref intern-pool-first-dot-slots id) (cast first-dot : i32))
        (set!
          (array-ref intern-pool-leading-dot-id-slots id)
          (intern-id-slot-encode leading-dot-id))
        (set!
          (array-ref intern-pool-dotted-prefix-id-slots id)
          (intern-id-slot-encode dotted-prefix-id))
        (set!
          (array-ref intern-pool-base-id-slots id)
          (intern-id-slot-encode dotted-tail-id))
        id))))

(define (intern-generated-canonical-name-at
  [name : String]
  [hash : i64]
  [cursor : i64]
  [qualified : bool]
  [module-id : i64]
  [base-id : i64]
  [dotted : bool]
  [leading-dot-id : i64]
  [dotted-prefix-id : i64]
  [dotted-tail-id : i64]) : i64
  (for [steps (iterator.range 0 intern-generated-map-capacity)]
    (let
      [stored-id : InternSlotId
        (array-ref intern-generated-map-id-slots cursor)]
      (if (intern-id-slot-empty? stored-id)
        (return
          (let
            [id : i64
              (intern-generated-name-store (& name) qualified module-id base-id)]
            (begin
              (when
                dotted
                (set!
                  (array-ref intern-pool-first-dot-slots id)
                  (cast
                    (intern-private-first-dot
                      (& (array-ref intern-pool-slots id)))
                    : i32))
                (set!
                  (array-ref intern-pool-leading-dot-id-slots id)
                  (intern-id-slot-encode leading-dot-id))
                (set!
                  (array-ref intern-pool-dotted-prefix-id-slots id)
                  (intern-id-slot-encode dotted-prefix-id))
                (set!
                  (array-ref intern-pool-base-id-slots id)
                  (intern-id-slot-encode dotted-tail-id)))
              (intern-map-dirty-note!
                intern-map-dirty-log
                (intern-map-dirty-generated-base)
                cursor)
              (set!
                (array-ref intern-generated-map-id-slots cursor)
                (intern-id-slot-encode id))
              (set! (array-ref intern-generated-map-hash-slots cursor) hash)
              (intern-generated-canonical-mark!
                intern-generated-canonical-words
                id)
              (cfg
                (any compile-profile test)
                (begin
                  (intern-profile-note-canonical-map-probe!
                    intern-active-profile-metrics-address
                    (+ steps 1))
                  (intern-profile-note-canonical-map-insert!
                    intern-active-profile-metrics-address)))
              id)))
        (let
          [slot-id : i64 (intern-id-slot-decode stored-id)]
          [slot-hash : i64 (array-ref intern-generated-map-hash-slots cursor)]
          (if (and
            (= slot-hash hash)
            (intern-private-string-eq-places
              (array-ref intern-pool-slots slot-id)
              name)
            (if qualified
              (and
                (intern-qualified? slot-id)
                (= (intern-qualified-module-id slot-id) module-id)
                (= (intern-qualified-base-id slot-id) base-id))
              (and
                (not (intern-qualified? slot-id))
                (if dotted
                  (and
                    (= (intern-leading-dot-id slot-id) leading-dot-id)
                    (= (intern-dotted-prefix-id slot-id) dotted-prefix-id)
                    (= (intern-dotted-tail-id slot-id) dotted-tail-id))
                  (< (intern-first-dot slot-id) 0)))))
            (return
              (begin
                (cfg
                  (any compile-profile test)
                  (intern-profile-note-canonical-map-probe!
                    intern-active-profile-metrics-address
                    (+ steps 1)))
                slot-id))
            (set!
              cursor
              (intern-bucket (+ cursor 1) intern-generated-map-capacity)))))))
  (abort.compiler-abort
    "tl: compiler_intern.intern-generated-canonical-name-at: generated name map exhausted\n"))

;; Canonical generated symbols deduplicate independently from source symbols.
;; Equal display text does not collapse hygiene with a source binding.
(define (intern-generated-canonical-name [name : String]) : i64
  (if intern-map-ready
    unit
    (intern-reset!))
  (let
    [hash : i64 (intern-hash name)]
    (intern-generated-canonical-name-at
      name
      hash
      (intern-bucket hash intern-generated-map-capacity)
      false
      -1
      -1
      false
      -1
      -1
      -1)))

(define (intern-generated-canonical-name-existing-at
  [name : String]
  [hash : i64]
  [cursor : i64]
  [steps : i64]) : i64
  (if (>= steps intern-generated-map-capacity)
    (begin
      (cfg
        (any compile-profile test)
        (intern-profile-note-canonical-map-probe!
          intern-active-profile-metrics-address
          steps))
      -1)
    (let
      [stored-id : InternSlotId
        (array-ref intern-generated-map-id-slots cursor)]
      (if (intern-id-slot-empty? stored-id)
        (begin
          (cfg
            (any compile-profile test)
            (intern-profile-note-canonical-map-probe!
              intern-active-profile-metrics-address
              (+ steps 1)))
          -1)
        (let
          [slot-id : i64 (intern-id-slot-decode stored-id)]
          [slot-hash : i64 (array-ref intern-generated-map-hash-slots cursor)]
          (if (and
            (= slot-hash hash)
            (intern-private-string-eq-places
              (array-ref intern-pool-slots slot-id)
              name)
            (not (intern-qualified? slot-id))
            (< (intern-first-dot slot-id) 0))
            (begin
              (cfg
                (any compile-profile test)
                (intern-profile-note-canonical-map-probe!
                  intern-active-profile-metrics-address
                  (+ steps 1)))
              slot-id)
            (intern-generated-canonical-name-existing-at
              name
              hash
              (intern-bucket (+ cursor 1) intern-generated-map-capacity)
              (+ steps 1))))))))

;: The canonical generated id `name` already has, or -1. This probes; it never
;: allocates, never resets the table, and matches on exactly the identity
;: `intern-generated-canonical-name` would have matched on.
;:
;: The canonical generated namespace is one namespace, so two mints of one
;: spelling are one id however far apart they are -- which is how a derived
;: symbol spelled like a runtime builtin (`tl_arena_current`, say) comes out
;: equal to that builtin's id, and why the backend can decide "the runtime
;: provides this" with an integer compare. The IR's derived symbol table mints
;: outside this pool, so it asks here first and defers to an identity that
;: already exists rather than minting a second one for the same spelling.
(define (intern-generated-canonical-name-existing [name : String]) : i64
  (if intern-map-ready
    (let
      [hash : i64 (intern-hash name)]
      (intern-generated-canonical-name-existing-at
        name
        hash
        (intern-bucket hash intern-generated-map-capacity)
        0))
    -1))

;: Canonicalize a generated qualified symbol by both its display spelling and
;: structural module/base identities. The kind bit keeps an opaque generated
;: name with the same display text in a distinct canonical domain.
(define (intern-generated-canonical-qualified-name
  [name : String]
  [module-id : i64]
  [base-id : i64]) : i64
  (if (or (< module-id 0) (< base-id 0))
    (abort.compiler-abort
      "tl: compiler_intern.intern-generated-canonical-qualified-name: invalid qualified name component\n")
    unit)
  (if intern-map-ready
    unit
    (intern-reset!))
  (let
    [hash : i64
      (bit-xor
        (intern-hash name)
        (bit-xor
          4611686018427387904
          (bit-xor (shl module-id 1) (shl base-id 18))))]
    (intern-generated-canonical-name-at
      name
      hash
      (intern-bucket hash intern-generated-map-capacity)
      true
      module-id
      base-id
      false
      -1
      -1
      -1)))

(define (intern-generated-canonical-dotted-name
  [name : String]
  [leading-dot-id : i64]
  [dotted-prefix-id : i64]
  [dotted-tail-id : i64]) : i64
  (if (or
    (< (intern-private-first-dot name) 0)
    (< leading-dot-id 0)
    (< dotted-prefix-id 0)
    (< dotted-tail-id 0))
    (abort.compiler-abort
      "tl: compiler_intern.intern-generated-canonical-dotted-name: invalid dotted name component\n")
    unit)
  (if intern-map-ready
    unit
    (intern-reset!))
  (let
    [hash : i64 (intern-hash name)]
    (intern-generated-canonical-name-at
      name
      hash
      (intern-bucket hash intern-generated-map-capacity)
      false
      -1
      -1
      true
      leading-dot-id
      dotted-prefix-id
      dotted-tail-id)))

(define (intern-generated-canonical-lookup-at
  [name : String]
  [hash : i64]
  [cursor : i64]
  [steps : i64]) : InternLookup
  (if (>= steps intern-generated-map-capacity)
    (begin
      (cfg
        (any compile-profile test)
        (intern-profile-note-canonical-map-probe!
          intern-active-profile-metrics-address
          steps))
      (InternLookupMissing))
    (let
      [stored-id : InternSlotId
        (array-ref intern-generated-map-id-slots cursor)]
      (if (intern-id-slot-empty? stored-id)
        (begin
          (cfg
            (any compile-profile test)
            (intern-profile-note-canonical-map-probe!
              intern-active-profile-metrics-address
              (+ steps 1)))
          (InternLookupMissing))
        (let
          [slot-id : i64 (intern-id-slot-decode stored-id)]
          (if (and
            (= (array-ref intern-generated-map-hash-slots cursor) hash)
            (intern-private-string-eq-places
              (array-ref intern-pool-slots slot-id)
              name))
            (begin
              (cfg
                (any compile-profile test)
                (intern-profile-note-canonical-map-probe!
                  intern-active-profile-metrics-address
                  (+ steps 1)))
              (InternLookupFound slot-id))
            (intern-generated-canonical-lookup-at
              name
              hash
              (intern-bucket (+ cursor 1) intern-generated-map-capacity)
              (+ steps 1))))))))

(define (intern-generated-canonical-lookup [name : String]) : InternLookup
  (if intern-map-ready
    (let
      [hash : i64 (intern-hash name)]
      (intern-generated-canonical-lookup-at
        name
        hash
        (intern-bucket hash intern-generated-map-capacity)
        0))
    (InternLookupMissing)))

(define (intern-string-slice-eq?
  [name : (& name str)]
  [text : (& text str)]
  [start : i64]
  [len : i64]) : bool
  (if (= (__tl_string_length name) len)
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

(define (intern-record-qualified-metadata [id : i64] [name : (& name str)]) : unit
  (let
    [n : i64 (__tl_string_length name)]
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
        (when (= b (cast 47 : u8)) (set! slash i))
        (when
          (= b (cast 46 : u8))
          (when (< dot 0) (set! dot i))
          (set! last-dot i)))
      (+= i 1))
    (set! (array-ref intern-pool-last-slash-slots id) (cast slash : i32))
    (set! (array-ref intern-pool-first-dot-slots id) (cast dot : i32))
    (set!
      (array-ref intern-pool-macro-prefix-class-slots id)
      (intern-private-macro-prefix-class name))
    (let
      [leading-dot-id : i64
        (if (< dot 0)
          -1
          (intern-slice name 0 dot))]
      [dotted-prefix-id : i64
        (if (= last-dot dot)
          leading-dot-id
          (intern-slice name 0 last-dot))]
      (set!
        (array-ref intern-pool-leading-dot-id-slots id)
        (intern-id-slot-encode leading-dot-id))
      (set!
        (array-ref intern-pool-dotted-prefix-id-slots id)
        (intern-id-slot-encode dotted-prefix-id)))
    (if (< slash 0)
      (begin
        (set! (array-ref intern-pool-qualified-slots id) false)
        (set!
          (array-ref intern-pool-module-id-slots id)
          (intern-id-slot-encode -1))
        (set!
          (array-ref intern-pool-base-id-slots id)
          (intern-id-slot-encode
            (if (< dot 0)
              id
              (intern-slice name (+ dot 1) (- n (+ dot 1)))))))
      (let
        [base-start : i64 (+ slash 1)]
        (set! (array-ref intern-pool-qualified-slots id) true)
        (set!
          (array-ref intern-pool-module-id-slots id)
          (intern-id-slot-encode (intern-slice name 0 slash)))
        (set!
          (array-ref intern-pool-base-id-slots id)
          (intern-id-slot-encode
            (intern-slice name base-start (- n base-start))))))))

;: Clear bucket identities; stale hashes are ignored while the ID lane is zero.
(define (intern-maps-clear!) : unit
  (intern-map-dirty-clear!
    intern-map-id-slots
    intern-map-dirty-log
    (intern-map-dirty-source-base))
  (intern-generated-map-dirty-clear!
    intern-generated-map-id-slots
    intern-map-dirty-log
    intern-generated-canonical-words))

(define (intern-reset-name-cache!) : unit
  (set! intern-name-cache-ready false))

(define (intern-name-cache-record [id : i64]) : unit
  (set! intern-name-cache-id id)
  (set! intern-name-cache-ready true))

(define (intern-map-insert-existing-from
  [id : i64]
  [hash : i64]
  [cursor : i64]
  [steps : i64]
  [capacity : i64]) : unit
  (let
    [slot : i64 cursor]
    (for [probes (iterator.range steps capacity)]
      (if (intern-id-slot-empty? (array-ref intern-map-id-slots slot))
        (begin
          (intern-map-dirty-note!
            intern-map-dirty-log
            (intern-map-dirty-source-base)
            slot)
          (set! (array-ref intern-map-id-slots slot) (intern-id-slot-encode id))
          (set! (array-ref intern-map-hash-slots slot) hash)
          (return unit))
        (set! slot (intern-bucket (+ slot 1) capacity))))))

(define (intern-map-insert-existing! [id : i64]) : unit
  (let
    [hash : i64 (intern-hash (& (array-ref intern-pool-slots id)))]
    [capacity : i64 (array-length intern-map-id-slots)]
    (intern-map-insert-existing-from
      id
      hash
      (intern-bucket hash capacity)
      0
      capacity)))

(define (intern-map-rebuild-prefix [index : i64] [count : i64]) : unit
  (unless
    (>= index count)
    (intern-map-insert-existing! index)
    (intern-map-rebuild-prefix (+ index 1) count)))

;: Reset the intern table for a fresh compile.
(define (intern-reset!) : unit
  (begin
    (set! intern-pool-count 0)
    (intern-reset-name-cache!)
    (set! intern-generated-next-id (- (intern-capacity) 1))
    (cfg
      (any compile-profile test)
      (intern-profile-note-storage-reset!
        intern-active-profile-metrics-address
        0))
    (intern-maps-clear!)
    (intern-structural-session-reset! (&mut intern-structural-table-cell))
    (intern-active-structural-sync! (& intern-structural-table-cell))
    (set! intern-reset-generation (intern-generation-allocate!))
    (set! intern-map-ready true)
    (intern-expansion-reset!)))

(define (intern-reset-to! [mark : i64]) : unit
  (begin
    (set! intern-pool-count mark)
    (set! intern-generated-next-id (- (intern-capacity) 1))
    (cfg
      (any compile-profile test)
      (intern-profile-note-storage-reset!
        intern-active-profile-metrics-address
        mark))
    (intern-maps-clear!)
    (intern-structural-session-reset! (&mut intern-structural-table-cell))
    (intern-active-structural-sync! (& intern-structural-table-cell))
    (intern-map-rebuild-prefix 0 mark)
    (intern-reset-name-cache!)
    (set! intern-reset-generation (intern-generation-allocate!))
    (set! intern-map-ready true)))

;: Intern `name`, returning its stable i64 id. Equal strings map to equal ids.
;: Lazily initializes the dedup table so callers need not order intern-reset!.
(define (intern [name : String]) : i64
  (begin
    (if intern-map-ready
      unit
      (intern-reset!))
    (when
      (and
        intern-name-cache-ready
        (intern-private-string-eq
          (& (array-ref intern-pool-slots intern-name-cache-id))
          (& name)))
      (return intern-name-cache-id))
    (cfg
      compile-profile
      (intern-profile-note-intern intern-active-profile-metrics-address))
    (let
      [capacity : i64 (array-length intern-map-id-slots)]
      [hash : i64 (intern-hash name)]
      [cursor : i64 (intern-bucket hash capacity)]
      [steps : i64 0]
      [out : i64 -1]
      [done : bool false]
      (while (if done
        false
        (< steps capacity))
        (let
          [stored-id : InternSlotId (array-ref intern-map-id-slots cursor)]
          (if (intern-id-slot-empty? stored-id)
            (let
              [persistent-name : String (intern-persistent-copy (& name))]
              [id : i64 (intern-source-id-allocate!)]
              (set!
                (array-ref intern-pool-slots id)
                (owned_view.compiler-owned-shared-view persistent-name))
              (intern-record-qualified-metadata id persistent-name)
              (intern-map-insert-existing-from id hash cursor 0 capacity)
              (intern-name-cache-record id)
              (set! out id)
              (set! done true))
            (let
              [source-id : i64 (intern-id-slot-decode stored-id)]
              [slot-hash : i64 (array-ref intern-map-hash-slots cursor)]
              (if (and
                (= slot-hash hash)
                (intern-private-string-eq
                  (& (array-ref intern-pool-slots source-id))
                  (& name)))
                (begin
                  (intern-name-cache-record source-id)
                  (set! out source-id)
                  (set! done true))
                (begin
                  (set! cursor (intern-bucket (+ cursor 1) capacity))
                  (+= steps 1)))))))
      (begin
        (cfg
          (any compile-profile test)
          (intern-profile-note-source-map-probe!
            intern-active-profile-metrics-address
            (if done
              (+ steps 1)
              steps)))
        out))))

;: Intern a source slice without allocating unless the slice is a new name.
(define (intern-slice [text : (& text str)] [start : i64] [len : i64]) : i64
  (begin
    (if intern-map-ready
      unit
      (intern-reset!))
    (cfg
      compile-profile
      (intern-profile-note-slice intern-active-profile-metrics-address len))
    (let
      [capacity : i64 (array-length intern-map-id-slots)]
      [hash : i64 (intern-hash-slice text start len)]
      [cursor : i64 (intern-bucket hash capacity)]
      [steps : i64 0]
      [out : i64 -1]
      [done : bool false]
      (while (if done
        false
        (< steps capacity))
        (let
          [stored-id : InternSlotId (array-ref intern-map-id-slots cursor)]
          (if (intern-id-slot-empty? stored-id)
            (let
              [name : String (intern-persistent-substring text start len)]
              [id : i64 (intern-source-id-allocate!)]
              (begin
                (cfg
                  compile-profile
                  (intern-profile-add!
                    intern-active-profile-metrics-address
                    intern-profile-slice-miss-metric
                    1))
                (set!
                  (array-ref intern-pool-slots id)
                  (owned_view.compiler-owned-shared-view name))
                (intern-record-qualified-metadata id name)
                (intern-map-insert-existing-from id hash cursor 0 capacity)
                (set! out id)
                (set! done true)))
            (let
              [source-id : i64 (intern-id-slot-decode stored-id)]
              [slot-hash : i64 (array-ref intern-map-hash-slots cursor)]
              (if (and
                (= slot-hash hash)
                (intern-string-slice-eq?
                  (& (array-ref intern-pool-slots source-id))
                  (& text)
                  start
                  len))
                (begin
                  (cfg
                    compile-profile
                    (intern-profile-add!
                      intern-active-profile-metrics-address
                      intern-profile-slice-hit-metric
                      1))
                  (set! out source-id)
                  (set! done true))
                (begin
                  (set! cursor (intern-bucket (+ cursor 1) capacity))
                  (+= steps 1)))))))
      (begin
        (cfg
          (any compile-profile test)
          (intern-profile-note-source-map-probe!
            intern-active-profile-metrics-address
            (if done
              (+ steps 1)
              steps)))
        out))))

;: Lexer-only entry point. Keeping source-token volume separate from internal
;: metadata slices makes the expected parse-time intern count measurable.
(define (intern-source-slice [text : (& text str)] [start : i64] [len : i64]) : i64
  (begin
    (cfg
      compile-profile
      (begin
        (intern-profile-add!
          intern-active-profile-metrics-address
          intern-profile-source-symbol-metric
          1)
        (intern-profile-add!
          intern-active-profile-metrics-address
          intern-profile-source-symbol-bytes-metric
          len)))
    (intern-slice text start len)))

;; Typed lexer boundary. Parser tokens can carry only renderable source names;
;; structural identities and missing sentinels remain raw in their own later
;; compiler domains until those boundaries are migrated.
(define (intern-source-slice-id [text : (& text str)] [start : i64] [len : i64]) : InternId
  (intern-id-from-renderable (intern-source-slice text start len)))

;: Look up an already-interned name without mutating the table. This lets later
;: compiler phases use id-keyed indexes without interning backend-generated
;: probe strings as a side effect.
(define (intern-lookup-content [name : String]) : InternLookup
  (begin
    (cfg
      compile-profile
      (intern-profile-note-lookup intern-active-profile-metrics-address))
    (if intern-map-ready
      (let
        [capacity : i64 (array-length intern-map-id-slots)]
        [hash : i64 (intern-hash name)]
        [mask : i64 (- capacity 1)]
        [cursor : i64 (bit-and hash mask)]
        [steps : i64 0]
        [ids : (Ptr InternSlotId)
          (unsafe
            (ptr-cast
              (__tl_array-data intern-map-id-slots)
              : (Ptr InternSlotId)))]
        [hashes : (Ptr i64)
          (unsafe
            (ptr-cast (__tl_array-data intern-map-hash-slots) : (Ptr i64)))]
        (while (< steps capacity)
          (let
            [stored : InternSlotId
              (unsafe
                (ptr-read (ptr-offset ids cursor)))]
            (if (intern-id-slot-empty? stored)
              (begin
                (cfg
                  (any compile-profile test)
                  (intern-profile-note-source-map-probe!
                    intern-active-profile-metrics-address
                    (+ steps 1)))
                (return (InternLookupMissing)))
              (let
                [slot-id : i64 (intern-id-slot-decode stored)]
                (if (and
                  (=
                    (unsafe
                      (ptr-read (ptr-offset hashes cursor)))
                    hash)
                  (intern-private-string-eq-places
                    (array-ref intern-pool-slots slot-id)
                    name))
                  (begin
                    (cfg
                      (any compile-profile test)
                      (intern-profile-note-source-map-probe!
                        intern-active-profile-metrics-address
                        (+ steps 1)))
                    (return (InternLookupFound slot-id)))
                  (begin
                    (set! cursor (bit-and (+ cursor 1) mask))
                    (+= steps 1)))))))
        (begin
          (cfg
            (any compile-profile test)
            (intern-profile-note-source-map-probe!
              intern-active-profile-metrics-address
              steps))
          (InternLookupMissing)))
      (InternLookupMissing))))

(define (intern-lookup [name : String]) : InternLookup
  (if intern-map-ready
    (intern-lookup-content name)
    (InternLookupMissing)))

;; Capture the source-name boundary from an explicitly owned intern state. The
;; caller chooses when parsing is complete, so generated strings can resolve
;; only against names that existed at that boundary.
(define (intern-source-name-session-from-state
  [state : (& state InternCompatState)]) : InternSourceNameSession
  (InternSourceNameSession
    (owned_view.compiler-owned-reference-shared-view (& state.table-id))
    (owned_view.compiler-owned-reference-shared-view (& state.reset-generation))
    (owned_view.compiler-owned-reference-shared-view (& state.pool-slots))
    (InternSemanticNameView
      (owned_view.compiler-owned-reference-shared-view (& state.pool-slots))
      (owned_view.compiler-owned-reference-shared-view
        (& state.pool-qualified-slots))
      (owned_view.compiler-owned-reference-shared-view
        (& state.pool-first-dot-slots))
      (owned_view.compiler-owned-reference-shared-view
        (& state.pool-leading-dot-id-slots))
      (owned_view.compiler-owned-reference-shared-view
        (& state.pool-base-id-slots)))
    (owned_view.compiler-owned-reference-shared-view (& state.map-id-slots))
    (owned_view.compiler-owned-reference-shared-view (& state.map-hash-slots))
    (owned_view.compiler-owned-reference-shared-view (& state.map-ready))
    (owned_view.compiler-owned-reference-shared-view (& state.persistent-arena))
    (owned_view.compiler-owned-reference-shared-view
      (& state.structural-table-cell))
    (intern-compat-state-table-id state)
    (intern-compat-state-generation state)
    (intern-compat-state-pool-len state)
    (__tl-project-field (array-ref state.structural-table-cell 0) owner)))

;; Compatibility adapter for standalone compiler APIs. Production driver jobs
;; pass `intern-source-name-session-from-state` explicitly.
(define (intern-source-name-session-capture-active) : InternSourceNameSession
  (let
    [state : InternCompatState (intern-compat-state-capture-active)]
    (intern-source-name-session-from-state state)))

(define (intern-source-name-session-handle [session : InternSourceNameSession]) : InternSourceNameSessionHandle
  (in-arena
    (unsafe
      (arena.from-raw-handle intern-persistent-arena))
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
  ;; The owner-local CTFE view must keep its handle cell in the caller's
  ;; current arena; unlike the active compatibility handle it must not retain
  ;; a persistent-arena allocation for every explicit compile job.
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

;; Explicit-owner rendering boundary for later compiler phases. The handle's
;; pool storage belongs to the captured intern table, so an unrelated installed
;; compatibility table cannot redirect this read.
(define (intern-source-name-session-handle-str
  [handle : InternSourceNameSessionHandle]
  [id : i64]) : String
  (let
    [pool-slots : (__tl_dyn-array String)
      (unsafe
        (__tl-project-field
          (ptr-read
            (int->ptr
              (cast handle.address : u64)
              : (Ptr InternSourceNameSession)))
          pool-slots))]
    (owned_view.compiler-owned-element-view pool-slots id)))

(define (intern-source-name-session-handle-capacity
  [handle : InternSourceNameSessionHandle]) : i64
  (let
    [pool-slots : (__tl_dyn-array String)
      (unsafe
        (__tl-project-field
          (ptr-read
            (int->ptr
              (cast handle.address : u64)
              : (Ptr InternSourceNameSession)))
          pool-slots))]
    (array-length pool-slots)))

(define (intern-source-name-session-handle-qualified?
  [handle : InternSourceNameSessionHandle]
  [id : i64]) : bool
  (let
    [names : InternSemanticNameView
      (unsafe
        (__tl-project-field
          (ptr-read
            (int->ptr
              (cast handle.address : u64)
              : (Ptr InternSourceNameSession)))
          semantic-names))]
    (intern-semantic-name-view-qualified? (& names) id)))

(define (intern-source-name-session-handle-qualified-base-id
  [handle : InternSourceNameSessionHandle]
  [id : i64]) : i64
  (let
    [names : InternSemanticNameView
      (unsafe
        (__tl-project-field
          (ptr-read
            (int->ptr
              (cast handle.address : u64)
              : (Ptr InternSourceNameSession)))
          semantic-names))]
    (intern-semantic-name-view-qualified-base-id (& names) id)))

(define (intern-source-name-session-handle-dotted?
  [handle : InternSourceNameSessionHandle]
  [id : i64]) : bool
  (let
    [names : InternSemanticNameView
      (unsafe
        (__tl-project-field
          (ptr-read
            (int->ptr
              (cast handle.address : u64)
              : (Ptr InternSourceNameSession)))
          semantic-names))]
    (>= (intern-semantic-name-view-first-dot (& names) id) 0)))

(define (intern-source-name-session-handle-first-dot
  [handle : InternSourceNameSessionHandle]
  [id : i64]) : i64
  (let
    [names : InternSemanticNameView
      (unsafe
        (__tl-project-field
          (ptr-read
            (int->ptr
              (cast handle.address : u64)
              : (Ptr InternSourceNameSession)))
          semantic-names))]
    (intern-semantic-name-view-first-dot (& names) id)))

(define (intern-source-name-session-handle-leading-dot-id
  [handle : InternSourceNameSessionHandle]
  [id : i64]) : i64
  (let
    [names : InternSemanticNameView
      (unsafe
        (__tl-project-field
          (ptr-read
            (int->ptr
              (cast handle.address : u64)
              : (Ptr InternSourceNameSession)))
          semantic-names))]
    (intern-semantic-name-view-leading-dot-id (& names) id)))

(define (intern-source-name-session-handle-dotted-final-id
  [handle : InternSourceNameSessionHandle]
  [id : i64]) : i64
  (let
    [names : InternSemanticNameView
      (unsafe
        (__tl-project-field
          (ptr-read
            (int->ptr
              (cast handle.address : u64)
              : (Ptr InternSourceNameSession)))
          semantic-names))]
    [current : i64
      (if (intern-semantic-name-view-qualified? (& names) id)
        (intern-semantic-name-view-qualified-base-id (& names) id)
        id)]
    [done : bool false]
    (while (not done)
      (let
        [tail-id : i64
          (intern-semantic-name-view-dotted-tail-id (& names) current)]
        (if (< tail-id 0)
          (set! done true)
          (set! current tail-id))))
    current))

;; Hot provenance checks need only these scalar identity fields. Reading them
;; through focused accessors avoids copying the full combined session.
(define (intern-source-name-session-handle-table-id
  [handle : InternSourceNameSessionHandle]) : i64
  (unsafe
    (__tl-project-field
      (ptr-read
        (int->ptr (cast handle.address : u64) : (Ptr InternSourceNameSession)))
      table-id)))

(define (intern-source-name-session-handle-reset-generation
  [handle : InternSourceNameSessionHandle]) : i64
  (unsafe
    (__tl-project-field
      (ptr-read
        (int->ptr (cast handle.address : u64) : (Ptr InternSourceNameSession)))
      reset-generation)))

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
  (if (array-ref session.map-ready-cell 0)
    (let
      [ids : (__tl_dyn-array InternSlotId) session.map-id-slots]
      [hashes : (__tl_dyn-array i64) session.map-hash-slots]
      [pool : (__tl_dyn-array String) session.pool-slots]
      [capacity : i64 (array-length ids)]
      [hash : i64 (intern-hash name)]
      [cursor : i64 (intern-bucket hash capacity)]
      (for [steps (iterator.range 0 capacity)]
        (let
          [stored : InternSlotId (array-ref ids cursor)]
          (if (intern-id-slot-empty? stored)
            (return (InternLookupMissing))
            (let
              [slot-id : i64 (intern-id-slot-decode stored)]
              (if (and
                (= (array-ref hashes cursor) hash)
                (intern-private-string-eq (array-ref pool slot-id) name))
                (if (< slot-id session.source-count)
                  (return (InternLookupFound slot-id))
                  (return (InternLookupMissing)))
                (set! cursor (intern-bucket (+ cursor 1) capacity)))))))
      (InternLookupMissing))
    (InternLookupMissing)))

(define (intern-source-name-session-resolve
  [session : (& session InternSourceNameSession)]
  [identity : InternSyntaxTextIdentity]
  [text : (& str)]) : InternSourceNameResolution
  (cond
    [(not (= identity.table-id session.table-id)) (WrongOwner)]
    [(not (= (array-ref session.table-id-cell 0) session.table-id))
      (WrongOwner)]
    [(not (= identity.reset-generation session.reset-generation))
      (StaleGeneration)]
    [(not
        (= (array-ref session.reset-generation-cell 0) session.reset-generation))
      (StaleGeneration)]
    [(or (< identity.id 0) (>= identity.id (array-length session.pool-slots)))
      (InvalidIdentity)]
    [(< identity.id session.source-count) (ParsedIdentity identity.id)]
    [else
      (GeneratedIdentity
        identity.id
        (intern-source-name-session-lookup session text))]))

;; Interned strings live in the persistent intern arena and are immutable after
;; publication. This is the zero-copy shared-view boundary for the public
;; String-shaped compatibility API.
(define (intern-pool-string-shared-view [id : i64]) : String
  (unsafe
    (ptr-read
      (ptr-offset
        (ptr-cast (__tl_array-data intern-pool-slots) : (Ptr String))
        id))))

;: Recover the original String for an interned id.
;; An id outside the pool (a structural or hygienic key rendered through the
;; wrong API, or a corrupt value) is a compiler bug; it aborts with a message
;; instead of reading past the slot array.
(define (intern-str [id : i64]) : String
  (if (or (< id 0) (>= id (intern-capacity)))
    (intern-runtime-abort-string
      "tl: intern-str: id outside the intern pool (render structural keys through their session)\n")
    (begin
      (cfg
        compile-profile
        (intern-profile-add!
          intern-active-profile-metrics-address
          intern-profile-render-metric
          1))
      (intern-pool-string-shared-view id))))

;; Typed render boundary. Callers with a structural key or a missing i64 cannot
;; call this API without an explicit, checked domain conversion.
(define (intern-id-str [id : InternId]) : String
  (intern-str (intern-id-value id)))

(define (intern-generation) : i64
  intern-reset-generation)

;: Identity of the currently installed intern pool. Compat states may have the
;: same generation, so generation-aware side caches must include this value.
(define (intern-qualified? [id : i64]) : bool
  (array-ref intern-pool-qualified-slots id))

;: Macro-hygiene prefix classification of a pool id, recorded when the entry
;: was stored. Equivalent to testing the recorded spelling against the matching
;: `intern-macro-*-prefix`, without rendering the string on every visit.
(define (intern-macro-global-name-id? [id : i64]) : bool
  (=
    (array-ref intern-pool-macro-prefix-class-slots id)
    (cast (intern-macro-prefix-class-global) : u8)))

(define (intern-macro-local-name-id? [id : i64]) : bool
  (=
    (array-ref intern-pool-macro-prefix-class-slots id)
    (cast (intern-macro-prefix-class-local) : u8)))

(define (intern-macro-template-name-id? [id : i64]) : bool
  (=
    (array-ref intern-pool-macro-prefix-class-slots id)
    (cast (intern-macro-prefix-class-template) : u8)))

(define (intern-qualified-last-slash [id : i64]) : i64
  (cast (array-ref intern-pool-last-slash-slots id) : i64))

(define (intern-first-dot [id : i64]) : i64
  (cast (array-ref intern-pool-first-dot-slots id) : i64))

(define (intern-leading-dot-id [id : i64]) : i64
  (intern-id-slot-decode (array-ref intern-pool-leading-dot-id-slots id)))

(define (intern-dotted-prefix-id [id : i64]) : i64
  (intern-id-slot-decode (array-ref intern-pool-dotted-prefix-id-slots id)))

;; Source dotted names retain the suffix after their first dot in the base-id
;; slot. Each suffix is interned while the source token is first recorded, so
;; later phases can recover every segment without slicing or interning.
(define (intern-dotted-tail-id [id : i64]) : i64
  (let
    [base-id : i64
      (if (intern-qualified? id)
        (intern-qualified-base-id id)
        id)]
    (if (< (intern-first-dot base-id) 0)
      -1
      (let
        [tail-id : i64
          (intern-id-slot-decode (array-ref intern-pool-base-id-slots base-id))]
        (if (= tail-id base-id)
          -1
          tail-id)))))

(define (intern-dotted-final-id [id : i64]) : i64
  (let
    [current : i64
      (if (intern-qualified? id)
        (intern-qualified-base-id id)
        id)]
    [done : bool false]
    (while (not done)
      (let
        [tail-id : i64 (intern-dotted-tail-id current)]
        (if (< tail-id 0)
          (set! done true)
          (set! current tail-id))))
    current))

(define (intern-dotted? [id : i64]) : bool
  (>= (intern-first-dot id) 0))

(define (intern-qualified-module-id [id : i64]) : i64
  (intern-id-slot-decode (array-ref intern-pool-module-id-slots id)))

(define (intern-qualified-base-id [id : i64]) : i64
  (intern-id-slot-decode (array-ref intern-pool-base-id-slots id)))

(define (intern-qualified-base [id : i64]) : String
  (intern-str (intern-qualified-base-id id)))

;; --- Macro-expansion provenance frames -------------------------------------
;;
;; An ownership source carries the id of its innermost expansion frame. The
;; frames share the intern table's persistent arena and reset generation; text
;; is rendered by the ownership core only when a diagnostic or dump asks.
(defstruct InternExpansionFrame
  ;; The enclosing trace, or 0 for the outermost frame.
  (previous i64)
  (invocation-path-id i64)
  (start-line i64)
  (start-column i64)
  (end-line i64)
  (end-column i64)
  (origin-path-id i64)
  (macro-name-id i64)
  ;; The rendered byte count of this frame and its enclosing frames, so
  ;; charges and copies read it in O(1).
  (bytes i64))

(define intern-expansion-segment-capacity : i64
  128)

;; 40960 segments keep 5 Mi frames addressable. The small first segment keeps
;; the batch live-memory baseline below its 4 MiB drift budget.
(define intern-expansion-segments-initial-capacity : i64
  64)

;; The first segment is a process-lifetime global, so it is present in the
;; batch memory baseline and costs no drift; later segments, and a directory
;; that outgrows its static start, live in `arena`.
(define intern-expansion-first : (__tl_dyn-array InternExpansionFrame)
  (__tl_make-array InternExpansionFrame intern-expansion-segment-capacity))
(define intern-expansion-current : (__tl_dyn-array InternExpansionFrame)
  (unsafe
    (ptr-read (ptr-addr-of intern-expansion-first))))

(define (intern-expansion-segments-static-new) : (__tl_dyn-array i64)
  (let
    [segments : (__tl_dyn-array i64)
      (__tl_make-array i64 intern-expansion-segments-initial-capacity)]
    (set!
      (array-ref segments 0)
      (cast (intern-i64-array-address intern-expansion-current) : i64))
    segments))

(define intern-expansion-segments-static : (__tl_dyn-array i64)
  (intern-expansion-segments-static-new))
(define intern-expansion-segments : (__tl_dyn-array i64)
  (unsafe
    (ptr-read (ptr-addr-of intern-expansion-segments-static))))
(define intern-expansion-arena : i64
  0)
(define intern-expansion-used : i64
  0)
(define intern-expansion-count : i64
  0)

;; Old ids stay harmless across a reset: an id from an earlier generation
;; renders as the empty trace instead of reading a reused segment.
(define intern-expansion-generation : i64
  1)

;; The most recently pushed frame is also the most common parent of the next
;; one, so its byte count is cached to keep provenance pushes off the table.
(define intern-expansion-last-id : i64
  0)
(define intern-expansion-last-bytes : i64
  0)

(defstruct InternExpansionCheckpoint
  (generation i64)
  (count i64)
  (used i64)
  (current (__tl_dyn-array InternExpansionFrame))
  (segments (__tl_dyn-array i64))
  (owner i64)
  (mark i64))

;; Loader admissions can retain an expansion chain through a parsed node. Keep
;; its segment directory and partially filled last segment at the same address.
(define (intern-expansion-checkpoint) : InternExpansionCheckpoint
  (InternExpansionCheckpoint
    intern-expansion-generation
    intern-expansion-count
    intern-expansion-used
    (unsafe
      (ptr-read (ptr-addr-of intern-expansion-current)))
    (unsafe
      (ptr-read (ptr-addr-of intern-expansion-segments)))
    intern-expansion-arena
    (if (= intern-expansion-arena 0)
      0
      (in-arena
        (unsafe
          (arena.from-raw-handle intern-expansion-arena))
        (tl_region_mark)))))

(define (intern-expansion-rollback! [saved : InternExpansionCheckpoint]) : unit
  (when
    (and
      (= saved.generation intern-expansion-generation)
      (< saved.count intern-expansion-count))
    (set! intern-expansion-current saved.current)
    (set! intern-expansion-segments saved.segments)
    (set! intern-expansion-count saved.count)
    (set! intern-expansion-used saved.used)
    (set! intern-expansion-last-id 0)
    (set! intern-expansion-last-bytes 0)
    (when
      (> intern-expansion-arena 0)
      (if (= saved.owner 0)
        (begin
          (unsafe
            (tl_arena_destroy intern-expansion-arena))
          (set! intern-expansion-arena 0))
        (in-arena
          (unsafe
            (arena.from-raw-handle saved.owner))
          (unsafe
            (tl_region_reset saved.mark)))))))

(define (intern-expansion-none) : i64
  0)

(define (intern-expansion-live? [id : i64]) : bool
  (and (> id 0) (= (shr id 32) intern-expansion-generation)))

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

(define (intern-expansion-next-segment!) : unit
  (let
    [segment-index : i64
      (/ intern-expansion-count intern-expansion-segment-capacity)]
    (when
      (= intern-expansion-arena 0)
      (set! intern-expansion-arena (tl_arena_make)))
    (let
      [enclosing : i64 (tl_arena_current)]
      [_switch : unit
        (unsafe
          (tl_arena_set intern-expansion-arena))]
      [_grow : unit
        (when
          (>= segment-index (array-length intern-expansion-segments))
          (let
            [old-length : i64 (array-length intern-expansion-segments)]
            [grown : (__tl_dyn-array i64)
              (__tl_make-array i64 (* 2 old-length))]
            [index : i64 0]
            (while (< index old-length)
              (set!
                (array-ref grown index)
                (array-ref intern-expansion-segments index))
              (set! index (+ index 1)))
            (set! intern-expansion-segments grown)))]
      [segment : (__tl_dyn-array InternExpansionFrame)
        (__tl_make-array InternExpansionFrame intern-expansion-segment-capacity)]
      [_restore : unit
        (unsafe
          (tl_arena_set enclosing))]
      (set!
        (array-ref intern-expansion-segments segment-index)
        (cast
          (unsafe
            (ptr->int (__tl_array-data segment)))
          : i64))
      (set! intern-expansion-current segment)
      (set! intern-expansion-used 0))))

;; Append one frame enclosing `previous` and return its id (never 0).
(define (intern-expansion-push
  [previous : i64]
  [invocation-path-id : i64]
  [start-line : i64]
  [start-column : i64]
  [end-line : i64]
  [end-column : i64]
  [origin-path-id : i64]
  [macro-name-id : i64]) : i64
  (when
    (or
      (= intern-expansion-used intern-expansion-segment-capacity)
      (= (array-length intern-expansion-current) 0))
    (intern-expansion-next-segment!))
  (let
    [index : i64 intern-expansion-used]
    [previous-bytes : i64
      (if (= previous intern-expansion-last-id)
        intern-expansion-last-bytes
        (intern-expansion-bytes previous))]
    [frame : InternExpansionFrame
      (InternExpansionFrame
        previous
        invocation-path-id
        start-line
        start-column
        end-line
        end-column
        origin-path-id
        macro-name-id
        (+
          previous-bytes
          (intern-expansion-frame-bytes
            invocation-path-id
            start-line
            start-column
            end-line
            end-column
            origin-path-id
            macro-name-id)))]
    [new-id : i64
      (bit-or (shl intern-expansion-generation 32) (+ intern-expansion-count 1))]
    (set! (array-ref intern-expansion-current index) frame)
    (set! intern-expansion-used (+ index 1))
    (set! intern-expansion-count (+ intern-expansion-count 1))
    (set! intern-expansion-last-id new-id)
    (set! intern-expansion-last-bytes frame.bytes)
    new-id))

;; The frame `id` names in its segment, or null when `id` is not a live frame
;; of this generation. A macro: `intern-expansion-bytes` is hot enough that a
;; call here costs more than the lookup.
(defmacro (intern-expansion-frame-ptr [id : Expr]) : Expr
  `(let
    [intern-expansion-frame-id : i64 ,id]
    [intern-expansion-frame-index : i64
      (- (bit-and intern-expansion-frame-id 4294967295) 1)]
    (if (or
      (<= intern-expansion-frame-id 0)
      (!= (shr intern-expansion-frame-id 32) intern-expansion-generation)
      (< intern-expansion-frame-index 0)
      (>= intern-expansion-frame-index intern-expansion-count))
      (ptr-null : (Ptr InternExpansionFrame))
      (unsafe
        (ptr-offset
          (int->ptr
            (cast
              (array-ref
                intern-expansion-segments
                (/
                  intern-expansion-frame-index
                  intern-expansion-segment-capacity))
              : u64)
            : (Ptr InternExpansionFrame))
          (% intern-expansion-frame-index intern-expansion-segment-capacity))))))

(define (intern-expansion-at [id : i64]) : InternExpansionFrame
  (let
    [frame : (Ptr InternExpansionFrame) (intern-expansion-frame-ptr id)]
    (if (ptr-null? frame)
      (InternExpansionFrame 0 0 0 0 0 0 0 0 0)
      (unsafe
        (ptr-read frame)))))

;; Reads `bytes` in place: copying the whole frame out of its segment costs more
;; than the lookup on this hot path.
(define (intern-expansion-bytes [id : i64]) : i64
  (if (= id intern-expansion-last-id)
    intern-expansion-last-bytes
    (let
      [frame : (Ptr InternExpansionFrame) (intern-expansion-frame-ptr id)]
      (if (ptr-null? frame)
        0
        (unsafe
          (deref frame).bytes)))))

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

(define (intern-expansion-reset!) : unit
  (set! intern-expansion-last-id 0)
  (set! intern-expansion-last-bytes 0)
  (when
    (!= intern-expansion-arena 0)
    (unsafe
      (tl_arena_destroy intern-expansion-arena)))
  (set! intern-expansion-arena 0)
  (set!
    intern-expansion-current
    (unsafe
      (ptr-read (ptr-addr-of intern-expansion-first))))
  (set!
    intern-expansion-segments
    (unsafe
      (ptr-read (ptr-addr-of intern-expansion-segments-static))))
  (set! intern-expansion-used 0)
  (set! intern-expansion-count 0)
  (set! intern-expansion-generation (+ intern-expansion-generation 1)))

(cfg
  compile-profile
  (define (intern-structural-records-arena-handle) : i64
    (if (> (array-length intern-structural-table-cell) 0)
      (__tl-project-field
        (array-ref intern-structural-table-cell 0)
        records-arena)
      0)))

(cfg
  compile-profile
  (define (intern-structural-map-arena-handle) : i64
    (if (> (array-length intern-structural-table-cell) 0)
      (__tl-project-field (array-ref intern-structural-table-cell 0) map-arena)
      0)))

(cfg
  compile-profile
  (define (intern-expansion-arena-handle) : i64
    intern-expansion-arena))