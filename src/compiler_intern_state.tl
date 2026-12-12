;; compiler_intern_state.tl - explicit structural-intern session API.
;;
;; The authoritative table layout and lookup implementation live in
;; compiler_intern. This adapter gives worker code a nominal structural view of
;; an explicitly owned source-name session.
(import compiler_abort as abort)
(import stdlib.iterator)
(import compiler_intern as ci)
(import compiler_builtin_ids as cbi)
(import compiler_owned_view as owned_view)

(defstruct InternStructuralKey
  (value i64))

(defmacro (intern-structural-key-raw [key : Expr]) : i64
  `(__tl-project-field-name ,key "value"))

(defstruct InternStructuralRecord
  (kind i64)
  (left-id i64)
  (middle-id i64)
  (right-id i64))

(defenum InternMaybeStructuralRecord
  (No)
  (Some InternStructuralRecord))

;; Hygienic identities cross raw i64 AST/environment fields only at compatibility
;; boundaries. Inside the structural API each family has a nominal one-word key,
;; and decoding always proves both session ownership and record kind.
(defstruct InternTemplateSourceIdentity
  (value i64))

(defmacro (intern-template-source-identity-raw [identity : Expr]) : i64
  `(__tl-project-field-name ,identity "value"))

(defstruct InternFreshLocalIdentity
  (value i64))

(defmacro (intern-fresh-local-identity-raw [identity : Expr]) : i64
  `(__tl-project-field-name ,identity "value"))

(defstruct InternMacroDefinitionIdentity
  (value i64))

(defmacro (intern-macro-definition-identity-raw [identity : Expr]) : i64
  `(__tl-project-field-name ,identity "value"))

(defstruct InternMacroGlobalIdentity
  (value i64))

(defmacro (intern-macro-global-identity-raw [identity : Expr]) : i64
  `(__tl-project-field-name ,identity "value"))

(defstruct InternMacroLocalIdentity
  (value i64))

(defmacro (intern-macro-local-identity-raw [identity : Expr]) : i64
  `(__tl-project-field-name ,identity "value"))

(defenum InternMacroGlobalRole
  (Legacy)
  (Context)
  ;; An entry-module name handed out by reflection, and a reference built from
  ;; root authority that denotes the declaration. Both resolve like Context.
  (Reflected)
  (ReflectedDeclaration)
  ;; A compiler-private intrinsic head minted strictly under admitted stdlib
  ;; provenance during macro hygiene (#11186).
  (RuntimePrivateIntrinsic)
  ;; A bare template reference. Its definition-site binding is the fallback
  ;; until the expected type of the expanded expression selects a variant.
  (Contextual))

(defstruct InternTemplateSourceRecord
  (source-name-id i64))

(defstruct InternFreshLocalRecord
  (ordinal i64)
  (source-name-id i64))

(defstruct InternMacroDefinitionRecord
  (definition-module-id i64)
  (macro-name-id i64))

(defstruct InternMacroGlobalRecord
  (role InternMacroGlobalRole)
  (definition-module-id i64)
  (source-name-id i64))

(defstruct InternMacroLocalRecord
  (macro-definition InternMacroDefinitionIdentity)
  ;; A template's depth, or a structural (depth, handed origin) key.
  (scope-id i64)
  (source-name-id i64))

(defenum InternMaybeMacroDefinitionRecord
  (No)
  (Some InternMacroDefinitionRecord))

(defenum InternMaybeTemplateSourceRecord
  (No)
  (Some InternTemplateSourceRecord))

(defenum InternMaybeFreshLocalRecord
  (No)
  (Some InternFreshLocalRecord))

(defenum InternMaybeMacroGlobalRecord
  (No)
  (Some InternMacroGlobalRecord))

(defenum InternMaybeMacroLocalRecord
  (No)
  (Some InternMacroLocalRecord))

;; An expression name carries its spelling and its resolution outside any
;; scope a receiving macro may introduce. A template origin matches a handed
;; binder exactly. A computed expr-var name (origin 0) matches by spelling.
(defstruct InternExpressionNameRecord
  (origin-id i64)
  (fallback-id i64)
  (source-name-id i64))

(defenum InternMaybeExpressionNameRecord
  (No)
  (Some InternExpressionNameRecord))

;; Once issued, these names can appear in a macro result without a macro call.
(define intern-expression-names-issued? : bool
  false)

(define (intern-expression-name-id
  [session : InternStructuralSessionHandle]
  [origin : i64]
  [fallback : i64]
  [source : i64]) : i64
  (set! intern-expression-names-issued? true)
  (intern-structural-key-raw
    (intern-structural-session-key
      session
      (ci.intern-structural-kind-expression-name)
      origin
      fallback
      source)))

(define (intern-expression-name-record
  [session : InternStructuralSessionHandle]
  [name : i64]) : InternMaybeExpressionNameRecord
  (if (< name (ci.intern-structural-key-base))
    (InternMaybeExpressionNameRecord.No)
    (match (intern-structural-session-record-for-raw session name)
      [(Some record)
        (if (= record.kind (ci.intern-structural-kind-expression-name))
          (InternMaybeExpressionNameRecord.Some
            (InternExpressionNameRecord
              record.left-id
              record.middle-id
              record.right-id))
          (InternMaybeExpressionNameRecord.No))]
      [(No) (InternMaybeExpressionNameRecord.No)])))

(define (intern-expression-name-fallback-id
  [session : InternStructuralSessionHandle]
  [name : i64]) : i64
  (if intern-expression-names-issued?
    (match (intern-expression-name-record session name)
      [(Some record) record.fallback-id]
      [(No) name])
    name))

;; Arena-phase identities are internal structural records, never renderable
;; source-name ids. Each variant names both the role and the components that
;; participate in canonicalization, so consumers cannot accidentally decode a
;; marker as a region merely because its raw handle occupies a numeric lane.
(defenum InternArenaPhaseRecord
  (Region i64 i64)
  (CurrentRegionMarker i64)
  (TokenOwnerMarker i64)
  (TokenRegionMarker i64)
  ;; One phase binder: the token, and the phase region it was taken under.
  ;; `Region owner-id binder-id` is that binder's region, so a binder's parent is
  ;; read back from its own identity, in or out of scope.
  (PhaseBinder i64 i64))

(defstruct InternArenaPhaseIdentity
  (value i64))

(defmacro (intern-arena-phase-identity-raw [identity : Expr]) : i64
  `(__tl-project-field-name ,identity "value"))

(defenum InternMaybeArenaPhaseRecord
  (No)
  (Some InternArenaPhaseRecord))

;; Lowering-only names are semantic keys, not source names. Keep the complete
;; role family nominal and structural so adding a role cannot alias an existing
;; one through a hand-maintained arithmetic lane width. Component-bearing
;; variants retain the resource owner or loop-label ordinal that makes the key
;; unique within one lowering session.
(defenum InternLowerPrivateRecord
  (SretParameter)
  (CleanupStack)
  (RegionReset)
  (CleanupHidden i64)
  (CleanupLiveness i64)
  (RegionHidden i64)
  (ArenaRestoreHidden i64)
  (SpmdReduceAccumulator)
  (SpmdReduceEnd)
  (SpmdReduceValue)
  (SpmdReduceCurrent)
  (SpmdReduceStart)
  (SpmdReduceUniform)
  (SpmdScanAccumulator)
  (SpmdScanEnd)
  (SpmdScanValue)
  (WhileExit i64)
  (WhileHeader i64)
  ;; A rank-2 foreach bound held across the domain, by binding-order ordinal:
  ;; 0 outer begin, 1 outer end, 2 inner begin, 3 inner end.
  (SpmdDomainBound i64)
  ;; A native rank-2 row (#7191): its index counted from 0, the row's
  ;; evaluated inner begin, and its row-origin array views by ordinal.
  (SpmdRowIndex)
  (SpmdRowStart)
  (SpmdRowView i64))

(defstruct InternLowerPrivateIdentity
  (value i64))

(define (intern-lower-private-identity-size) : i64
  (comptime (size-of (type InternLowerPrivateIdentity))))

(defmacro (intern-lower-private-identity-raw [identity : Expr]) : i64
  `(__tl-project-field-name ,identity "value"))

(defenum InternMaybeLowerPrivateRecord
  (No)
  (Some InternLowerPrivateRecord))

;; Nominal one-word structural view of the compile-intern session. Its address
;; points at compiler_intern's combined source-name/structural owner record.
(defstruct InternStructuralSessionHandle
  (address i64))

(define (intern-structural-session-handle-from-source-names
  [session : ci.InternSourceNameSessionHandle]) : InternStructuralSessionHandle
  (InternStructuralSessionHandle session.address))

(define (intern-structural-session-handle-source-names
  [handle : InternStructuralSessionHandle]) : ci.InternSourceNameSessionHandle
  (ci.InternSourceNameSessionHandle handle.address))

(define (intern-structural-session-handle-session
  [handle : InternStructuralSessionHandle]) : ci.InternSourceNameSession
  (ci.intern-source-name-session-handle-session
    (ci.InternSourceNameSessionHandle handle.address)))

(define (intern-structural-session-valid?
  [handle : InternStructuralSessionHandle]) : bool
  (if (<= handle.address 0)
    false
    (let
      [session-ptr : (Ptr ci.InternSourceNameSession)
        (unsafe
          (int->ptr
            (cast handle.address : u64)
            : (Ptr ci.InternSourceNameSession)))]
      [table-id-cell : (__tl_dyn-array i64)
        (unsafe
          (__tl-project-field (ptr-read session-ptr) table-id-cell))]
      [reset-generation-cell : (__tl_dyn-array i64)
        (unsafe
          (__tl-project-field (ptr-read session-ptr) reset-generation-cell))]
      [structural-table-cell : (__tl_dyn-array ci.InternStructuralTable)
        (unsafe
          (__tl-project-field (ptr-read session-ptr) structural-table-cell))]
      [table-id : i64
        (unsafe
          (__tl-project-field (ptr-read session-ptr) table-id))]
      [reset-generation : i64
        (unsafe
          (__tl-project-field (ptr-read session-ptr) reset-generation))]
      [structural-owner : i64
        (unsafe
          (__tl-project-field (ptr-read session-ptr) structural-owner))]
      [current-table-id : i64
        (unsafe
          (ptr-read (ptr-cast (__tl_array-data table-id-cell) : (Ptr i64))))]
      [current-reset-generation : i64
        (unsafe
          (ptr-read
            (ptr-cast (__tl_array-data reset-generation-cell) : (Ptr i64))))]
      [table-ptr : (Ptr ci.InternStructuralTable)
        (unsafe
          (ptr-cast
            (__tl_array-data structural-table-cell)
            : (Ptr ci.InternStructuralTable)))]
      [table-owner : i64
        (unsafe
          (__tl-project-field (ptr-read table-ptr) owner))]
      (and
        (= current-table-id table-id)
        (= current-reset-generation reset-generation)
        (= table-owner structural-owner)))))

(define (intern-structural-session-owner
  [handle : InternStructuralSessionHandle]) : i64
  (if (> handle.address 0)
    (__tl-project-field
      (intern-structural-session-handle-session handle)
      structural-owner)
    -1))

(define (intern-structural-session-current-reset-generation
  [handle : InternStructuralSessionHandle]) : i64
  (if (> handle.address 0)
    (let
      [session : ci.InternSourceNameSession
        (intern-structural-session-handle-session handle)]
      (array-ref session.reset-generation-cell 0))
    -1))

;; Match a durable stamp against the live generation without copying the
;; source-name session's array descriptors.
(define (intern-structural-session-stamp-current?
  [handle : InternStructuralSessionHandle]
  [owner : i64]
  [generation : i64]) : bool
  (and
    (> handle.address 0)
    (unsafe
      (let
        [session : (Ptr ci.InternSourceNameSession)
          (int->ptr handle.address : (Ptr ci.InternSourceNameSession))]
        (and
          (= (deref session).structural-owner owner)
          (= (deref session).reset-generation generation)
          (= (array-ref (deref session).reset-generation-cell 0) generation))))))

(define (intern-structural-session-key
  [handle : InternStructuralSessionHandle]
  [kind : i64]
  [left-id : i64]
  [middle-id : i64]
  [right-id : i64]) : InternStructuralKey
  (if (or (<= handle.address 0) (not (ci.intern-structural-kind-valid? kind)))
    (abort.compiler-abort
      "tl: compiler_intern_state.intern-structural-session-key: invalid structural session handle or kind\n")
    (let
      [session-ptr : (Ptr ci.InternSourceNameSession)
        (unsafe
          (int->ptr
            (cast handle.address : u64)
            : (Ptr ci.InternSourceNameSession)))]
      [table-id-cell : (__tl_dyn-array i64)
        (unsafe
          (__tl-project-field (ptr-read session-ptr) table-id-cell))]
      [reset-generation-cell : (__tl_dyn-array i64)
        (unsafe
          (__tl-project-field (ptr-read session-ptr) reset-generation-cell))]
      [structural-table-cell : (__tl_dyn-array ci.InternStructuralTable)
        (unsafe
          (__tl-project-field (ptr-read session-ptr) structural-table-cell))]
      [table-id : i64
        (unsafe
          (__tl-project-field (ptr-read session-ptr) table-id))]
      [reset-generation : i64
        (unsafe
          (__tl-project-field (ptr-read session-ptr) reset-generation))]
      [structural-owner : i64
        (unsafe
          (__tl-project-field (ptr-read session-ptr) structural-owner))]
      [current-table-id : i64
        (unsafe
          (ptr-read (ptr-cast (__tl_array-data table-id-cell) : (Ptr i64))))]
      [current-reset-generation : i64
        (unsafe
          (ptr-read
            (ptr-cast (__tl_array-data reset-generation-cell) : (Ptr i64))))]
      [table-ptr : (Ptr ci.InternStructuralTable)
        (unsafe
          (ptr-cast
            (__tl_array-data structural-table-cell)
            : (Ptr ci.InternStructuralTable)))]
      [table-owner : i64
        (unsafe
          (__tl-project-field (ptr-read table-ptr) owner))]
      (if (or
        (not (= current-table-id table-id))
        (not (= current-reset-generation reset-generation))
        (not (= table-owner structural-owner)))
        (abort.compiler-abort
          "tl: compiler_intern_state.intern-structural-session-key: stale structural session table or generation\n")
        (let
          [raw : i64
            (ci.intern-structural-table-intern
              (&mut structural-table-cell)
              kind
              left-id
              middle-id
              right-id)]
          ;; An explicitly owned session can also be the installed
          ;; compatibility owner. Keep that owner's scalar/address snapshot
          ;; coherent without touching an unrelated installed table.
          (if (= (ci.intern-active-table-id) table-id)
            (ci.intern-active-structural-sync! structural-table-cell)
            unit)
          (InternStructuralKey raw))))))

(define (intern-structural-session-composite-pair-key
  [handle : InternStructuralSessionHandle]
  [left-id : i64]
  [right-id : i64]) : InternStructuralKey
  (if (<= handle.address 0)
    (abort.compiler-abort
      "tl: compiler_intern_state.intern-structural-session-composite-pair-key: invalid structural session handle\n")
    (let
      [session-ptr : (Ptr ci.InternSourceNameSession)
        (unsafe
          (int->ptr
            (cast handle.address : u64)
            : (Ptr ci.InternSourceNameSession)))]
      [structural-owner : i64
        (unsafe
          (__tl-project-field (ptr-read session-ptr) structural-owner))]
      (if (ci.intern-active-structural-session? structural-owner)
        (InternStructuralKey (ci.intern-composite-pair-id left-id right-id))
        (intern-structural-session-key
          handle
          (ci.intern-structural-kind-pair)
          left-id
          0
          right-id)))))

(define (intern-structural-session-composite-triple-key
  [handle : InternStructuralSessionHandle]
  [left-id : i64]
  [middle-id : i64]
  [right-id : i64]) : InternStructuralKey
  (if (<= handle.address 0)
    (abort.compiler-abort
      "tl: compiler_intern_state.intern-structural-session-composite-triple-key: invalid structural session handle\n")
    (let
      [session-ptr : (Ptr ci.InternSourceNameSession)
        (unsafe
          (int->ptr
            (cast handle.address : u64)
            : (Ptr ci.InternSourceNameSession)))]
      [structural-owner : i64
        (unsafe
          (__tl-project-field (ptr-read session-ptr) structural-owner))]
      (if (ci.intern-active-structural-session? structural-owner)
        (InternStructuralKey
          (ci.intern-composite-triple-id left-id middle-id right-id))
        (intern-structural-session-key
          handle
          (ci.intern-structural-kind-triple)
          left-id
          middle-id
          right-id)))))

(define (intern-structural-session-find-composite-triple-raw
  [handle : InternStructuralSessionHandle]
  [left-id : i64]
  [middle-id : i64]
  [right-id : i64]) : i64
  (unless
    (intern-structural-session-valid? handle)
    (abort.compiler-abort
      "tl: compiler_intern_state.intern-structural-session-find-composite-triple-raw: invalid or stale structural session\n"))
  (let
    [session-ptr : (Ptr ci.InternSourceNameSession)
      (unsafe
        (int->ptr
          (cast handle.address : u64)
          : (Ptr ci.InternSourceNameSession)))]
    [structural-table-cell : (__tl_dyn-array ci.InternStructuralTable)
      (unsafe
        (__tl-project-field (ptr-read session-ptr) structural-table-cell))]
    [probe : ci.InternStructuralProbe
      (ci.intern-structural-table-probe
        (& structural-table-cell)
        (ci.intern-structural-kind-triple)
        left-id
        middle-id
        right-id)]
    (if (>= probe.found 0)
      (ci.intern-structural-raw-for-index probe.owner probe.found)
      -1)))

(define (intern-structural-session-key-owned?
  [handle : InternStructuralSessionHandle]
  [key : InternStructuralKey]) : bool
  ;; Ordinary renderable and other non-table identities dominate mixed
  ;; AST/name fields. Reject them before dereferencing the session; kind
  ;; and components for every possible table handle still come from its owned
  ;; record rather than a numeric subrange.
  (if (< (intern-structural-key-raw key) (ci.intern-structural-key-base))
    false
    (if (not (intern-structural-session-valid? handle))
      false
      (let
        [session : ci.InternSourceNameSession
          (intern-structural-session-handle-session handle)]
        [table : (& session ci.InternStructuralTable)
          (& (array-ref session.structural-table-cell 0))]
        [raw : i64 (intern-structural-key-raw key)]
        [prefix : i64
          (+
            (ci.intern-structural-key-base)
            (* session.structural-owner (ci.intern-structural-key-owner-stride)))]
        [encoded-index : i64 (- raw prefix)]
        (and (> encoded-index 0) (<= encoded-index table.len))))))

(define (intern-structural-session-key-index [key : InternStructuralKey]) : i64
  (-
    (bit-and
      (intern-structural-key-raw key)
      (ci.intern-structural-key-index-mask))
    1))

(define (intern-structural-session-record-for-raw
  [handle : InternStructuralSessionHandle]
  [raw : i64]) : InternMaybeStructuralRecord
  ;; This is the pervasive mixed-name boundary. Keep all safety checks, but do
  ;; them in one pass: layering record -> ownership -> validity repeatedly
  ;; materialized the large session value and table record at every level.
  (if (or (< raw (ci.intern-structural-key-base)) (<= handle.address 0))
    No
    (let
      [session-ptr : (Ptr ci.InternSourceNameSession)
        (unsafe
          (int->ptr
            (cast handle.address : u64)
            : (Ptr ci.InternSourceNameSession)))]
      ;; Focused projections from the handle avoid copying the combined
      ;; source-name session (ten arrays) and structural table (nine arrays).
      [structural-owner : i64
        (unsafe
          (__tl-project-field (ptr-read session-ptr) structural-owner))]
      (if (ci.intern-active-structural-session? structural-owner)
        (let
          [kind : i64 (ci.intern-active-structural-record-kind-or raw -1)]
          (if (< kind 0)
            No
            (Some
              (InternStructuralRecord
                kind
                (ci.intern-composite-left-id-unchecked raw)
                (ci.intern-composite-middle-id-unchecked raw)
                (ci.intern-composite-right-id-unchecked raw)))))
        (let
          [table-cell : (__tl_dyn-array ci.InternStructuralTable)
            (unsafe
              (__tl-project-field (ptr-read session-ptr) structural-table-cell))]
          [table-ptr : (Ptr ci.InternStructuralTable)
            (unsafe
              (ptr-cast
                (__tl_array-data table-cell)
                : (Ptr ci.InternStructuralTable)))]
          [table-owner : i64
            (unsafe
              (__tl-project-field (ptr-read table-ptr) owner))]
          [table-len : i64
            (unsafe
              (__tl-project-field (ptr-read table-ptr) len))]
          [prefix : i64
            (+
              (ci.intern-structural-key-base)
              (* structural-owner (ci.intern-structural-key-owner-stride)))]
          [encoded-index : i64 (- raw prefix)]
          (if (or
            ;; A reset always re-owners the retained table. The globally unique
            ;; owner is also encoded into every key, so this proves the same
            ;; stale generation and wrong-session facts without two
            ;; bounds-checked loads.
            (not (= table-owner structural-owner))
            (<= encoded-index 0)
            (> encoded-index table-len))
            No
            (let
              [index : i64 (- encoded-index 1)]
              [kinds : (__tl_dyn-array u8)
                (unsafe
                  (__tl-project-field (ptr-read table-ptr) kinds))]
              [lefts : (__tl_dyn-array i64)
                (unsafe
                  (__tl-project-field (ptr-read table-ptr) lefts))]
              [middles : (__tl_dyn-array i64)
                (unsafe
                  (__tl-project-field (ptr-read table-ptr) middles))]
              [rights : (__tl_dyn-array i64)
                (unsafe
                  (__tl-project-field (ptr-read table-ptr) rights))]
              (Some
                (InternStructuralRecord
                  (cast
                    (unsafe
                      (ptr-read
                        (ptr-offset
                          (ptr-cast (__tl_array-data kinds) : (Ptr u8))
                          index)))
                    : i64)
                  (unsafe
                    (ptr-read
                      (ptr-offset
                        (ptr-cast (__tl_array-data lefts) : (Ptr i64))
                        index)))
                  (unsafe
                    (ptr-read
                      (ptr-offset
                        (ptr-cast (__tl_array-data middles) : (Ptr i64))
                        index)))
                  (unsafe
                    (ptr-read
                      (ptr-offset
                        (ptr-cast (__tl_array-data rights) : (Ptr i64))
                        index))))))))))))

;; The caller has just decoded `raw` through the explicit session and checked
;; that its record is a pair or triple. These cache projections deliberately do
;; not repeat ownership/kind validation; keeping that proof adjacent in the
;; renderer avoids a second pervasive table lookup on every diagnostic name.
(define (intern-structural-session-composite-rendered-name-unchecked
  [handle : InternStructuralSessionHandle]
  [raw : i64]) : String
  (let
    [session-ptr : (Ptr ci.InternSourceNameSession)
      (unsafe
        (int->ptr
          (cast handle.address : u64)
          : (Ptr ci.InternSourceNameSession)))]
    [table-cell : (__tl_dyn-array ci.InternStructuralTable)
      (unsafe
        (__tl-project-field (ptr-read session-ptr) structural-table-cell))]
    [table-ptr : (Ptr ci.InternStructuralTable)
      (unsafe
        (ptr-cast (__tl_array-data table-cell) : (Ptr ci.InternStructuralTable)))]
    [rendered-names : (__tl_dyn-array String)
      (unsafe
        (__tl-project-field (ptr-read table-ptr) rendered-names))]
    [index : i64 (- (bit-and raw (ci.intern-structural-key-index-mask)) 1)]
    (unsafe
      (ptr-read
        (ptr-offset
          (ptr-cast (__tl_array-data rendered-names) : (Ptr String))
          index)))))

(define (intern-structural-session-composite-rendered-name-record-unchecked!
  [handle : InternStructuralSessionHandle]
  [raw : i64]
  [name : String]) : String
  (let
    [cached : String
      (intern-structural-session-composite-rendered-name-unchecked handle raw)]
    (if (> (ci.intern-private-string-length cached) 0)
      cached
      (let
        [session-ptr : (Ptr ci.InternSourceNameSession)
          (unsafe
            (int->ptr
              (cast handle.address : u64)
              : (Ptr ci.InternSourceNameSession)))]
        [table-cell : (__tl_dyn-array ci.InternStructuralTable)
          (unsafe
            (__tl-project-field (ptr-read session-ptr) structural-table-cell))]
        [table-ptr : (Ptr ci.InternStructuralTable)
          (unsafe
            (ptr-cast
              (__tl_array-data table-cell)
              : (Ptr ci.InternStructuralTable)))]
        [persistent-arena : i64
          (unsafe
            (__tl-project-field (ptr-read table-ptr) owning-arena))]
        [rendered-names : (__tl_dyn-array String)
          (unsafe
            (__tl-project-field (ptr-read table-ptr) rendered-names))]
        [index : i64 (- (bit-and raw (ci.intern-structural-key-index-mask)) 1)]
        [persistent : String
          (ci.intern-persistent-copy-in-arena persistent-arena name)]
        (unsafe
          (ptr-write!
            (ptr-offset
              (ptr-cast (__tl_array-data rendered-names) : (MutPtr String))
              index)
            (owned_view.compiler-owned-shared-view persistent)))
        persistent))))

;; Classification-only paths should not materialize all four record lanes.
;; The hot form accepts a value already proven to be in the table-backed
;; structural range; ownership is still proven from the explicit session and
;; its re-owned table.
(defmacro (intern-structural-session-record-kind-for-structural-or
  [handle : Expr]
  [raw : Expr]
  [fallback : Expr]) : i64
  `(let
    [kind-session-address : i64 (__tl-project-field-name ,handle "address")]
    [kind-raw : i64 ,raw]
    [kind-fallback : i64 ,fallback]
    (if (<= kind-session-address 0)
      kind-fallback
      (let
        [session-ptr : (Ptr ci.InternSourceNameSession)
          (unsafe
            (int->ptr
              (cast kind-session-address : u64)
              : (Ptr ci.InternSourceNameSession)))]
        [structural-owner : i64
          (unsafe
            (__tl-project-field (ptr-read session-ptr) structural-owner))]
        (if (ci.intern-active-structural-session? structural-owner)
          (ci.intern-active-structural-record-kind-or kind-raw kind-fallback)
          (let
            [table-cell : (__tl_dyn-array ci.InternStructuralTable)
              (unsafe
                (__tl-project-field
                  (ptr-read session-ptr)
                  structural-table-cell))]
            [table-ptr : (Ptr ci.InternStructuralTable)
              (unsafe
                (ptr-cast
                  (__tl_array-data table-cell)
                  : (Ptr ci.InternStructuralTable)))]
            [table-owner : i64
              (unsafe
                (__tl-project-field (ptr-read table-ptr) owner))]
            [table-len : i64
              (unsafe
                (__tl-project-field (ptr-read table-ptr) len))]
            [encoded-index : i64
              (-
                kind-raw
                (+
                  (ci.intern-structural-key-base)
                  (* structural-owner (ci.intern-structural-key-owner-stride))))]
            (if (or
              (not (= table-owner structural-owner))
              (<= encoded-index 0)
              (> encoded-index table-len))
              kind-fallback
              (let
                [kinds : (__tl_dyn-array u8)
                  (unsafe
                    (__tl-project-field (ptr-read table-ptr) kinds))]
                (cast
                  (unsafe
                    (ptr-read
                      (ptr-offset
                        (ptr-cast (__tl_array-data kinds) : (Ptr u8))
                        (- encoded-index 1))))
                  : i64)))))))))

;; Measurement/test boundary: report exact retained records by structural kind
;; without exposing table storage or making callers classify raw handles.
(define (intern-structural-session-kind-count
  [handle : InternStructuralSessionHandle]
  [kind : i64]) : i64
  (if (or
    (not (intern-structural-session-valid? handle))
    (not (ci.intern-structural-kind-valid? kind)))
    0
    (let
      [session : ci.InternSourceNameSession
        (intern-structural-session-handle-session handle)]
      [table : (& session ci.InternStructuralTable)
        (& (array-ref session.structural-table-cell 0))]
      [count : i64 0]
      (for [index (iterator.range 0 table.len)]
        (if (= (cast (array-ref table.kinds index) : i64) kind)
          (+= count 1)
          unit))
      count)))

(define (intern-structural-session-source-name-component-valid?
  [handle : InternStructuralSessionHandle]
  [source-name-id : i64]) : bool
  (and
    (intern-structural-session-valid? handle)
    (>= source-name-id 0)
    (<
      source-name-id
      (ci.intern-source-name-session-handle-capacity
        (intern-structural-session-handle-source-names handle)))))

(define (intern-structural-session-template-source-identity
  [handle : InternStructuralSessionHandle]
  [source-name-id : i64]) : InternTemplateSourceIdentity
  (if (not
    (intern-structural-session-source-name-component-valid?
      handle
      source-name-id))
    (abort.compiler-abort
      "tl: compiler_intern_state.intern-structural-session-template-source-identity: invalid template source name component\n")
    (InternTemplateSourceIdentity
      (intern-structural-key-raw
        (intern-structural-session-key
          handle
          (ci.intern-structural-kind-template-source)
          0
          0
          source-name-id)))))

(define (intern-structural-session-template-source-record
  [handle : InternStructuralSessionHandle]
  [identity : InternTemplateSourceIdentity]) : InternMaybeTemplateSourceRecord
  (match (intern-structural-session-record-for-raw
    handle
    (intern-template-source-identity-raw identity))
    [(No) No]
    [(Some record)
      (if (and
        (= record.kind (ci.intern-structural-kind-template-source))
        (= record.left-id 0)
        (= record.middle-id 0)
        (intern-structural-session-source-name-component-valid?
          handle
          record.right-id))
        (Some (InternTemplateSourceRecord record.right-id))
        No)]))

(define (intern-structural-session-template-source-record-for-raw
  [handle : InternStructuralSessionHandle]
  [raw : i64]) : InternMaybeTemplateSourceRecord
  (if (not
    (=
      (intern-structural-session-record-kind-for-structural-or handle raw -1)
      (ci.intern-structural-kind-template-source)))
    No
    (intern-structural-session-template-source-record
      handle
      (InternTemplateSourceIdentity raw))))

(define (intern-structural-session-template-source-id?
  [handle : InternStructuralSessionHandle]
  [raw : i64]) : bool
  (match (intern-structural-session-template-source-record-for-raw handle raw)
    [(Some _) true]
    [(No) false]))

(define (intern-structural-session-template-source-name-id-or
  [handle : InternStructuralSessionHandle]
  [raw : i64]
  [fallback : i64]) : i64
  (match (intern-structural-session-template-source-record-for-raw handle raw)
    [(Some record) record.source-name-id]
    [(No) fallback]))

(define (intern-structural-session-fresh-local-identity
  [handle : InternStructuralSessionHandle]
  [ordinal : i64]
  [source-name-id : i64]) : InternFreshLocalIdentity
  (if (or
    (< ordinal 0)
    (not
      (intern-structural-session-source-name-component-valid?
        handle
        source-name-id)))
    (abort.compiler-abort
      "tl: compiler_intern_state.intern-structural-session-fresh-local-identity: invalid fresh local identity component\n")
    (InternFreshLocalIdentity
      (intern-structural-key-raw
        (intern-structural-session-key
          handle
          (ci.intern-structural-kind-fresh-local)
          ordinal
          0
          source-name-id)))))

(define (intern-structural-session-fresh-local-record
  [handle : InternStructuralSessionHandle]
  [identity : InternFreshLocalIdentity]) : InternMaybeFreshLocalRecord
  (match (intern-structural-session-record-for-raw
    handle
    (intern-fresh-local-identity-raw identity))
    [(No) No]
    [(Some record)
      (if (and
        (= record.kind (ci.intern-structural-kind-fresh-local))
        (>= record.left-id 0)
        (= record.middle-id 0)
        (intern-structural-session-source-name-component-valid?
          handle
          record.right-id))
        (Some (InternFreshLocalRecord record.left-id record.right-id))
        No)]))

(define (intern-structural-session-fresh-local-record-for-raw
  [handle : InternStructuralSessionHandle]
  [raw : i64]) : InternMaybeFreshLocalRecord
  (if (not
    (=
      (intern-structural-session-record-kind-for-structural-or handle raw -1)
      (ci.intern-structural-kind-fresh-local)))
    No
    (intern-structural-session-fresh-local-record
      handle
      (InternFreshLocalIdentity raw))))

(define (intern-structural-session-fresh-local-id?
  [handle : InternStructuralSessionHandle]
  [raw : i64]) : bool
  (match (intern-structural-session-fresh-local-record-for-raw handle raw)
    [(Some _) true]
    [(No) false]))

(define (intern-structural-session-fresh-local-source-name-id-or
  [handle : InternStructuralSessionHandle]
  [raw : i64]
  [fallback : i64]) : i64
  (match (intern-structural-session-fresh-local-record-for-raw handle raw)
    [(Some record) record.source-name-id]
    [(No) fallback]))

(define (intern-structural-session-macro-definition-identity
  [handle : InternStructuralSessionHandle]
  [definition-module-id : i64]
  [macro-name-id : i64]) : InternMacroDefinitionIdentity
  (InternMacroDefinitionIdentity
    (intern-structural-key-raw
      (intern-structural-session-key
        handle
        (ci.intern-structural-kind-macro-definition)
        definition-module-id
        0
        macro-name-id))))

(define (intern-structural-session-macro-definition-record
  [handle : InternStructuralSessionHandle]
  [identity : InternMacroDefinitionIdentity]) : InternMaybeMacroDefinitionRecord
  (match (intern-structural-session-record-for-raw
    handle
    (intern-macro-definition-identity-raw identity))
    [(No) No]
    [(Some record)
      (if (= record.kind (ci.intern-structural-kind-macro-definition))
        (Some (InternMacroDefinitionRecord record.left-id record.right-id))
        No)]))

(define (intern-macro-global-role-code [role : InternMacroGlobalRole]) : i64
  (match role
    [(Legacy) 0]
    [(Context) 1]
    [(Reflected) 2]
    [(ReflectedDeclaration) 3]
    [(RuntimePrivateIntrinsic) 4]
    [(Contextual) 5]))

;; Set once any macro-global identity names the runtime module, at the one place
;; such records are created. It lets builtin classification skip the record read
;; for every ordinary call head. It only ever turns on, which costs speed, never
;; correctness.
(define intern-macro-global-runtime-owned? : bool
  false)

;; Set once any macro-global identity is minted with the trusted
;; RuntimePrivateIntrinsic role (#11186). Only ever turns on.
(define intern-macro-global-runtime-private-intrinsic? : bool
  false)

;; Set once any macro-global identity is defined at the entry module, at the same
;; place. The root-identity paths in typecheck and lowering read it first, so a
;; program without such an identity never decodes a record there. It only ever
;; turns on.
(define intern-root-macro-global-issued : bool
  false)

(define (intern-structural-session-macro-global-identity
  [handle : InternStructuralSessionHandle]
  [role : InternMacroGlobalRole]
  [definition-module-id : i64]
  [source-name-id : i64]) : InternMacroGlobalIdentity
  (when
    (= definition-module-id cbi.compiler-builtin-id-fix-empty)
    (set! intern-root-macro-global-issued true))
  (when
    (= definition-module-id cbi.compiler-builtin-id-runtime-module)
    (set! intern-macro-global-runtime-owned? true))
  (when
    (match role
      [(RuntimePrivateIntrinsic) true]
      [_ false])
    (set! intern-macro-global-runtime-private-intrinsic? true))
  (InternMacroGlobalIdentity
    (intern-structural-key-raw
      (intern-structural-session-key
        handle
        (ci.intern-structural-kind-macro-global)
        (intern-macro-global-role-code role)
        definition-module-id
        source-name-id))))

;; The source spelling of a macro-global matching `mask`, or -1: 1 Reflected,
;; 2 ReflectedDeclaration, 4 any role defined at root.
(define (intern-macro-global-source-id-or-neg
  [handle : InternStructuralSessionHandle]
  [raw : i64]
  [mask : i64]) : i64
  (match (intern-structural-session-macro-global-record
    handle
    (InternMacroGlobalIdentity raw))
    [(Some record)
      (if (not
        (=
          (bit-and
            mask
            (bit-or
              (match record.role
                [(Reflected) 1]
                [(ReflectedDeclaration) 2]
                [_ 0])
              (if (=
                record.definition-module-id
                cbi.compiler-builtin-id-fix-empty)
                4
                0)))
          0))
        record.source-name-id
        -1)]
    [(No) -1]))

(define (intern-structural-session-macro-global-record
  [handle : InternStructuralSessionHandle]
  [identity : InternMacroGlobalIdentity]) : InternMaybeMacroGlobalRecord
  (let
    [raw : i64 (intern-macro-global-identity-raw identity)]
    (if (or (< raw (ci.intern-structural-key-base)) (<= handle.address 0))
      No
      (let
        [session-ptr : (Ptr ci.InternSourceNameSession)
          (unsafe
            (int->ptr
              (cast handle.address : u64)
              : (Ptr ci.InternSourceNameSession)))]
        [structural-owner : i64
          (unsafe
            (__tl-project-field (ptr-read session-ptr) structural-owner))]
        (if (ci.intern-active-structural-session? structural-owner)
          (let
            [kind : i64 (ci.intern-active-structural-record-kind-or raw -1)]
            (if (not (= kind (ci.intern-structural-kind-macro-global)))
              No
              (let
                [role : i64 (ci.intern-composite-left-id-unchecked raw)]
                [definition-module-id : i64
                  (ci.intern-composite-middle-id-unchecked raw)]
                [source-name-id : i64
                  (ci.intern-composite-right-id-unchecked raw)]
                (cond
                  [(= role 0)
                    (Some
                      (InternMacroGlobalRecord
                        Legacy
                        definition-module-id
                        source-name-id))]
                  [(= role 1)
                    (Some
                      (InternMacroGlobalRecord
                        Context
                        definition-module-id
                        source-name-id))]
                  [(= role 2)
                    (Some
                      (InternMacroGlobalRecord
                        Reflected
                        definition-module-id
                        source-name-id))]
                  [(= role 3)
                    (Some
                      (InternMacroGlobalRecord
                        ReflectedDeclaration
                        definition-module-id
                        source-name-id))]
                  [(= role 4)
                    (Some
                      (InternMacroGlobalRecord
                        RuntimePrivateIntrinsic
                        definition-module-id
                        source-name-id))]
                  [(= role 5)
                    (Some
                      (InternMacroGlobalRecord
                        Contextual
                        definition-module-id
                        source-name-id))]
                  [else No]))))
          (match (intern-structural-session-record-for-raw handle raw)
            [(No) No]
            [(Some record)
              (if (not (= record.kind (ci.intern-structural-kind-macro-global)))
                No
                (cond
                  [(= record.left-id 0)
                    (Some
                      (InternMacroGlobalRecord
                        Legacy
                        record.middle-id
                        record.right-id))]
                  [(= record.left-id 1)
                    (Some
                      (InternMacroGlobalRecord
                        Context
                        record.middle-id
                        record.right-id))]
                  [(= record.left-id 2)
                    (Some
                      (InternMacroGlobalRecord
                        Reflected
                        record.middle-id
                        record.right-id))]
                  [(= record.left-id 3)
                    (Some
                      (InternMacroGlobalRecord
                        ReflectedDeclaration
                        record.middle-id
                        record.right-id))]
                  [(= record.left-id 4)
                    (Some
                      (InternMacroGlobalRecord
                        RuntimePrivateIntrinsic
                        record.middle-id
                        record.right-id))]
                  [(= record.left-id 5)
                    (Some
                      (InternMacroGlobalRecord
                        Contextual
                        record.middle-id
                        record.right-id))]
                  [else No]))]))))))

(defmacro (intern-structural-session-macro-global-record-for-raw
  [handle : Expr]
  [raw : Expr]) : InternMaybeMacroGlobalRecord
  ;; The typed decoder is already total over mixed raw ids. Do not perform the
  ;; same structural-range check in both this compatibility adapter and it.
  `(intern-structural-session-macro-global-record
    ,handle
    (InternMacroGlobalIdentity ,raw)))

(define (intern-structural-session-macro-local-identity
  [handle : InternStructuralSessionHandle]
  [macro-definition : InternMacroDefinitionIdentity]
  [scope-id : i64]
  [source-name-id : i64]) : InternMacroLocalIdentity
  (if (or
    (< scope-id 0)
    (match (intern-structural-session-macro-definition-record
      handle
      macro-definition)
      [(No) true]
      [(Some _) false]))
    (abort.compiler-abort
      "tl: compiler_intern_state.intern-structural-session-macro-local-identity: invalid macro local identity component\n")
    (InternMacroLocalIdentity
      (intern-structural-key-raw
        (intern-structural-session-key
          handle
          (ci.intern-structural-kind-macro-local)
          (intern-macro-definition-identity-raw macro-definition)
          scope-id
          source-name-id)))))

(define (intern-structural-session-macro-local-record
  [handle : InternStructuralSessionHandle]
  [identity : InternMacroLocalIdentity]) : InternMaybeMacroLocalRecord
  (match (intern-structural-session-record-for-raw
    handle
    (intern-macro-local-identity-raw identity))
    [(No) No]
    [(Some record)
      (let
        [definition : InternMacroDefinitionIdentity
          (InternMacroDefinitionIdentity record.left-id)]
        (if (or
          (not (= record.kind (ci.intern-structural-kind-macro-local)))
          (match (intern-structural-session-macro-definition-record
            handle
            definition)
            [(No) true]
            [(Some _) false]))
          No
          (Some
            (InternMacroLocalRecord definition record.middle-id record.right-id))))]))

(define (intern-structural-session-macro-local-record-for-raw
  [handle : InternStructuralSessionHandle]
  [raw : i64]) : InternMaybeMacroLocalRecord
  (if (not
    (=
      (intern-structural-session-record-kind-for-structural-or handle raw -1)
      (ci.intern-structural-kind-macro-local)))
    No
    (intern-structural-session-macro-local-record
      handle
      (InternMacroLocalIdentity raw))))

(define (intern-structural-session-lower-private-identity-for-components
  [handle : InternStructuralSessionHandle]
  [role : i64]
  [component : i64]) : InternLowerPrivateIdentity
  (InternLowerPrivateIdentity
    (intern-structural-key-raw
      (intern-structural-session-key
        handle
        (ci.intern-structural-kind-lower-private)
        role
        component
        0))))

(define (intern-structural-session-lower-private-component-identity
  [handle : InternStructuralSessionHandle]
  [role : i64]
  [component : i64]) : InternLowerPrivateIdentity
  (if (< component 0)
    (abort.compiler-abort
      "tl: compiler_intern_state.intern-structural-session-lower-private-component-identity: invalid lower private identity component\n")
    (intern-structural-session-lower-private-identity-for-components
      handle
      role
      component)))

(define (intern-structural-session-lower-private-identity
  [handle : InternStructuralSessionHandle]
  [record : InternLowerPrivateRecord]) : InternLowerPrivateIdentity
  (match record
    [(SretParameter)
      (intern-structural-session-lower-private-identity-for-components
        handle
        0
        0)]
    [(CleanupStack)
      (intern-structural-session-lower-private-identity-for-components
        handle
        1
        0)]
    [(RegionReset)
      (intern-structural-session-lower-private-identity-for-components
        handle
        2
        0)]
    [(CleanupHidden owner-id)
      (intern-structural-session-lower-private-component-identity
        handle
        3
        owner-id)]
    [(CleanupLiveness owner-id)
      (intern-structural-session-lower-private-component-identity
        handle
        4
        owner-id)]
    [(RegionHidden owner-id)
      (intern-structural-session-lower-private-component-identity
        handle
        5
        owner-id)]
    [(ArenaRestoreHidden owner-id)
      (intern-structural-session-lower-private-component-identity
        handle
        6
        owner-id)]
    [(SpmdReduceAccumulator)
      (intern-structural-session-lower-private-identity-for-components
        handle
        7
        0)]
    [(SpmdReduceEnd)
      (intern-structural-session-lower-private-identity-for-components
        handle
        8
        0)]
    [(SpmdReduceValue)
      (intern-structural-session-lower-private-identity-for-components
        handle
        9
        0)]
    [(SpmdReduceCurrent)
      (intern-structural-session-lower-private-identity-for-components
        handle
        10
        0)]
    [(SpmdReduceStart)
      (intern-structural-session-lower-private-identity-for-components
        handle
        11
        0)]
    [(SpmdReduceUniform)
      (intern-structural-session-lower-private-identity-for-components
        handle
        12
        0)]
    [(SpmdScanAccumulator)
      (intern-structural-session-lower-private-identity-for-components
        handle
        13
        0)]
    [(SpmdScanEnd)
      (intern-structural-session-lower-private-identity-for-components
        handle
        14
        0)]
    [(SpmdScanValue)
      (intern-structural-session-lower-private-identity-for-components
        handle
        15
        0)]
    [(WhileExit ordinal)
      (intern-structural-session-lower-private-component-identity
        handle
        16
        ordinal)]
    [(WhileHeader ordinal)
      (intern-structural-session-lower-private-component-identity
        handle
        17
        ordinal)]
    [(SpmdDomainBound ordinal)
      (intern-structural-session-lower-private-component-identity
        handle
        18
        ordinal)]
    [(SpmdRowIndex)
      (intern-structural-session-lower-private-identity-for-components
        handle
        19
        0)]
    [(SpmdRowStart)
      (intern-structural-session-lower-private-identity-for-components
        handle
        20
        0)]
    [(SpmdRowView ordinal)
      (intern-structural-session-lower-private-component-identity
        handle
        21
        ordinal)]))

(define (intern-structural-session-lower-private-record
  [handle : InternStructuralSessionHandle]
  [identity : InternLowerPrivateIdentity]) : InternMaybeLowerPrivateRecord
  (match (intern-structural-session-record-for-raw
    handle
    (intern-lower-private-identity-raw identity))
    [(No) No]
    [(Some record)
      (if (or
        (not (= record.kind (ci.intern-structural-kind-lower-private)))
        (not (= record.right-id 0))
        (< record.middle-id 0))
        No
        (let
          [role : i64 record.left-id]
          [component : i64 record.middle-id]
          (cond
            [(= role 0)
              (if (= component 0)
                (Some SretParameter)
                No)]
            [(= role 1)
              (if (= component 0)
                (Some CleanupStack)
                No)]
            [(= role 2)
              (if (= component 0)
                (Some RegionReset)
                No)]
            [(= role 3) (Some (CleanupHidden component))]
            [(= role 4) (Some (CleanupLiveness component))]
            [(= role 5) (Some (RegionHidden component))]
            [(= role 6) (Some (ArenaRestoreHidden component))]
            [(= role 7)
              (if (= component 0)
                (Some SpmdReduceAccumulator)
                No)]
            [(= role 8)
              (if (= component 0)
                (Some SpmdReduceEnd)
                No)]
            [(= role 9)
              (if (= component 0)
                (Some SpmdReduceValue)
                No)]
            [(= role 10)
              (if (= component 0)
                (Some SpmdReduceCurrent)
                No)]
            [(= role 11)
              (if (= component 0)
                (Some SpmdReduceStart)
                No)]
            [(= role 12)
              (if (= component 0)
                (Some SpmdReduceUniform)
                No)]
            [(= role 13)
              (if (= component 0)
                (Some SpmdScanAccumulator)
                No)]
            [(= role 14)
              (if (= component 0)
                (Some SpmdScanEnd)
                No)]
            [(= role 15)
              (if (= component 0)
                (Some SpmdScanValue)
                No)]
            [(= role 16) (Some (WhileExit component))]
            [(= role 17) (Some (WhileHeader component))]
            [(= role 18) (Some (SpmdDomainBound component))]
            [(= role 19)
              (if (= component 0)
                (Some SpmdRowIndex)
                No)]
            [(= role 20)
              (if (= component 0)
                (Some SpmdRowStart)
                No)]
            [(= role 21) (Some (SpmdRowView component))]
            [else No])))]))

(define (intern-structural-session-lower-private-record-for-raw
  [handle : InternStructuralSessionHandle]
  [raw : i64]) : InternMaybeLowerPrivateRecord
  (intern-structural-session-lower-private-record
    handle
    (InternLowerPrivateIdentity raw)))

;; Render boundary for mixed source/syntax ids. Nonzero handles prove ownership
;; and record kind in their explicit session before exposing a source spelling;
;; the zero handle is the deliberate legacy-renderer adapter for the installed
;; compatibility owner. Unknown, stale, and wrong-owner handles remain total.
(define (intern-structural-session-syntax-source-name-id-or
  [handle : InternStructuralSessionHandle]
  [raw : i64]
  [fallback : i64]) : i64
  (let
    [direct : i64 (ci.intern-syntax-source-name-id-or raw -1)]
    (if (>= direct 0)
      direct
      (if (<= handle.address 0)
        (ci.intern-active-syntax-source-name-id-or raw false fallback)
        ;; Decode the mixed structural id once. Trying each typed decoder in
        ;; sequence repeated the same owner/table proof up to four times on this
        ;; compiler-wide render path. Family-specific validation stays here;
        ;; macro locals alone need one additional lookup to prove their nested
        ;; definition identity.
        (match (intern-structural-session-record-for-raw handle raw)
          [(No) fallback]
          [(Some record)
            (cond
              [(= record.kind (ci.intern-structural-kind-template-source))
                (if (and
                  (= record.left-id 0)
                  (= record.middle-id 0)
                  (>= record.right-id 0)
                  (<
                    record.right-id
                    (ci.intern-source-name-session-handle-capacity
                      (intern-structural-session-handle-source-names handle))))
                  record.right-id
                  fallback)]
              [(= record.kind (ci.intern-structural-kind-fresh-local))
                (if (and
                  (>= record.left-id 0)
                  (= record.middle-id 0)
                  (>= record.right-id 0)
                  (<
                    record.right-id
                    (ci.intern-source-name-session-handle-capacity
                      (intern-structural-session-handle-source-names handle))))
                  record.right-id
                  fallback)]
              [(= record.kind (ci.intern-structural-kind-macro-global))
                (if (ci.intern-macro-global-role-valid? record.left-id)
                  record.right-id
                  fallback)]
              [(= record.kind (ci.intern-structural-kind-macro-local))
                (match (intern-structural-session-macro-definition-record
                  handle
                  (InternMacroDefinitionIdentity record.left-id))
                  [(Some _) record.right-id]
                  [(No) fallback])]
              [(= record.kind (ci.intern-structural-kind-expression-name))
                record.right-id]
              [else fallback])])))))

(define (intern-structural-session-arena-phase-identity-for-components
  [handle : InternStructuralSessionHandle]
  [role : i64]
  [first-id : i64]
  [second-id : i64]) : InternArenaPhaseIdentity
  (InternArenaPhaseIdentity
    (intern-structural-key-raw
      (intern-structural-session-key
        handle
        (ci.intern-structural-kind-arena-phase)
        role
        first-id
        second-id))))

(define (intern-structural-session-arena-phase-identity
  [handle : InternStructuralSessionHandle]
  [record : InternArenaPhaseRecord]) : InternArenaPhaseIdentity
  (match record
    [(Region owner-id token-id)
      (intern-structural-session-arena-phase-identity-for-components
        handle
        0
        owner-id
        token-id)]
    [(CurrentRegionMarker owner-id)
      (intern-structural-session-arena-phase-identity-for-components
        handle
        1
        owner-id
        0)]
    [(TokenOwnerMarker token-id)
      (intern-structural-session-arena-phase-identity-for-components
        handle
        2
        token-id
        0)]
    [(TokenRegionMarker token-id)
      (intern-structural-session-arena-phase-identity-for-components
        handle
        3
        token-id
        0)]
    [(PhaseBinder token-id parent-region-id)
      (intern-structural-session-arena-phase-identity-for-components
        handle
        5
        token-id
        parent-region-id)]))

(define (intern-structural-session-arena-phase-record
  [handle : InternStructuralSessionHandle]
  [identity : InternArenaPhaseIdentity]) : InternMaybeArenaPhaseRecord
  (let
    [key : InternStructuralKey
      (InternStructuralKey (intern-arena-phase-identity-raw identity))]
    (if (not (intern-structural-session-key-owned? handle key))
      No
      (let
        [session : ci.InternSourceNameSession
          (intern-structural-session-handle-session handle)]
        [table : (& session ci.InternStructuralTable)
          (& (array-ref session.structural-table-cell 0))]
        [index : i64 (intern-structural-session-key-index key)]
        [kind : i64 (cast (array-ref table.kinds index) : i64)]
        [role : i64 (array-ref table.lefts index)]
        [first-id : i64 (array-ref table.middles index)]
        [second-id : i64 (array-ref table.rights index)]
        (if (not (= kind (ci.intern-structural-kind-arena-phase)))
          No
          (cond
            [(= role 0) (Some (Region first-id second-id))]
            [(= role 1) (Some (CurrentRegionMarker first-id))]
            [(= role 2) (Some (TokenOwnerMarker first-id))]
            [(= role 3) (Some (TokenRegionMarker first-id))]
            [(= role 5) (Some (PhaseBinder first-id second-id))]
            [else No]))))))

(define (intern-structural-session-arena-phase-record-for-raw
  [handle : InternStructuralSessionHandle]
  [raw : i64]) : InternMaybeArenaPhaseRecord
  (intern-structural-session-arena-phase-record
    handle
    (InternArenaPhaseIdentity raw)))