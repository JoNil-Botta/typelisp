;; compiler_parse_core.tl - reader.SpannedSexpr -> real compiler AST parser.
;;
;; This module targets `compiler_ast_types.tl`, not the smaller
;; compile_smoke AST. It stays parser-only: the later selfhost passes consume
;; the parsed `AstProgram` for typechecking/lowering.
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(import stdlib.str_cat_runtime as str_cat)
(import compiler_intern as ci)
(import compiler_ast_types as ast)
(import compiler_builtin_ids as cbi)
(import compiler_cfg_core as cfg_core)
(cfg
  compiler-dependency-audit
  (import compiler_dependency_trace as dependency_trace))
(import compiler_module_name as module_name)
(import compiler_diagnostic as cdiag)
(import lex as lexer)
(import read as reader)
(import sym_i64_env)
(import stdlib.string)
(import stdlib.option)
(import stdlib.vector)
(import stdlib.arena)
(import token)
(import (option.option i64) as option_i64)
(import compiler_owned_view as owned_view)

;; Parser dispatch environments and AST pool contexts are arena-backed shared
;; handles. Recursive parser calls borrow their backing storage; this explicit
;; shallow view keeps those internal handoffs visible under by-value ownership.
(defmacro (compiler-parse-place-shared-view [place : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-addr-of ,place))))

(unsafe
  (extern (compiler-parse-runtime-copy-bytes!
    [dst : (MutPtr u8)]
    [src : (Ptr u8)]
    [count : i64]) : unit (:symbol "tl_memcpy")))

(defenum CompilerParseMaybeDeclSpan
  (Some ast.AstSourceSpan)
  (None))

(defenum CompilerParseSemanticOriginKind
  (TypeDefinition)
  (TypeName)
  (StructFieldDefinition)
  (EnumVariantDefinition)
  (StructFieldUse)
  (EnumVariantPattern)
  (DispatchFunction)
  (ModuleDefinition)
  (ModulePath)
  (ImportAlias)
  (ValueQualifier)
  (ValueName)
  (BindingDefinition))

(defstruct CompilerParseSemanticOrigin
  (kind CompilerParseSemanticOriginKind)
  (written-name i64)
  (span ast.AstSourceSpan)
  (ordinal i64))

(defstruct CompilerParseSemanticOriginRun
  (storage i64)
  (generation i64)
  (record i64)
  (serial i64)
  (start i64)
  (count i64))

(defenum CompilerParseMaybeSemanticOriginRun
  (Some CompilerParseSemanticOriginRun)
  (None))

(defstruct ParseSemanticOriginRecord
  (decl-slot i64)
  (kind-tag i64)
  (written-name i64)
  (start-line i64)
  (start-col i64)
  (end-line i64)
  (end-col i64))

(defstruct ParseSemanticOriginVec
  (arena-handle i64)
  (items (__tl_dyn-array ParseSemanticOriginRecord))
  (len i64))

;; A parser owns the control cell; its lazy arena owns every segment, including
;; segment directories and exact span overflows. Occurrence segments contain
;; 1024 i64 names, 1024 packed spans, then 1024 u8 kinds. Run segments contain
;; six i64 words per entry: key, slot, start, count, reader boundary and serial.
;; The boundary merges typed runs with unchanged reader aliases in append order.
;; Serial numbers never rewind within a generation, so a rolled-back handle
;; cannot name a new run that subsequently reuses its index. Kind bit 7 selects
;; the exact span-overflow column. No payload or segment address escapes.
;; Control words: 0 arena, 1 generation, 2 occurrences, 3 runs, 4 wide spans,
;; 5 serial; 6/7, 8/9, 10/11 are segment-directory addresses/capacities;
;; 12 parser control, 13 paired interner generation, 14 standalone reader reset,
;; 15 paired interner table identity.
(defstruct CompilerParseOriginCheckpoint
  (occurrences i64)
  (runs i64)
  (wide-spans i64))

(define (compiler-parse-origin-word [storage : i64] [slot : i64]) : i64
  (compiler-parse-raw-i64-ref storage slot))

(define (compiler-parse-origin-word-set!
  [storage : i64]
  [slot : i64]
  [value : i64]) : unit
  (compiler-parse-raw-i64-set! storage slot value))

(define (compiler-parse-origin-segment
  [storage : i64]
  [slot : i64]
  [index : i64]) : i64
  (compiler-parse-raw-i64-ref
    (compiler-parse-origin-word storage slot)
    (shr index 10)))

(define (compiler-parse-origin-segment-ensure!
  [storage : i64]
  [slot : i64]
  [index : i64]
  [stride : i64]) : i64
  (let
    [segment : i64 (shr index 10)]
    [old-capacity : i64 (compiler-parse-origin-word storage (+ slot 1))]
    [owner : i64 (compiler-parse-origin-word storage 0)]
    (in-arena
      (unsafe
        (arena.from-raw-handle owner))
      (when
        (>= segment old-capacity)
        (let
          [capacity : i64
            (if (= old-capacity 0)
              16
              old-capacity)]
          (while (<= capacity segment)
            (set! capacity (* capacity 2)))
          (let
            [directory : (__tl_dyn-array i64) (__tl_make-array i64 capacity)]
            [address : i64 (compiler-parse-array-data-addr directory)]
            [old : i64 (compiler-parse-origin-word storage slot)]
            (for [cursor (iterator.range 0 old-capacity)]
              (compiler-parse-raw-i64-set!
                address
                cursor
                (compiler-parse-raw-i64-ref old cursor)))
            (compiler-parse-origin-word-set! storage slot address)
            (compiler-parse-origin-word-set! storage (+ slot 1) capacity))))
      (let
        [directory : i64 (compiler-parse-origin-word storage slot)]
        [address : i64 (compiler-parse-raw-i64-ref directory segment)]
        (if (!= address 0)
          address
          (let
            [bytes : (__tl_dyn-array u8) (__tl_make-array u8 (* 1024 stride))]
            [address : i64 (compiler-parse-array-data-addr bytes)]
            (compiler-parse-raw-i64-set! directory segment address)
            address))))))

(define (compiler-parse-origin-run-word
  [storage : i64]
  [record : i64]
  [field : i64]) : i64
  (compiler-parse-raw-i64-ref
    (compiler-parse-origin-segment storage 8 record)
    (+ (* (bit-and record 1023) 6) field)))

(define (compiler-parse-origin-run-word-set!
  [storage : i64]
  [record : i64]
  [field : i64]
  [value : i64]) : unit
  (compiler-parse-raw-i64-set!
    (compiler-parse-origin-segment storage 8 record)
    (+ (* (bit-and record 1023) 6) field)
    value))

(define (compiler-parse-origin-checkpoint [storage : i64]) : CompilerParseOriginCheckpoint
  (CompilerParseOriginCheckpoint
    (compiler-parse-origin-word storage 2)
    (compiler-parse-origin-word storage 3)
    (compiler-parse-origin-word storage 4)))

(define (compiler-parse-origin-rollback!
  [storage : i64]
  [mark : CompilerParseOriginCheckpoint]) : unit
  (compiler-parse-origin-word-set! storage 2 mark.occurrences)
  (compiler-parse-origin-word-set! storage 3 mark.runs)
  (compiler-parse-origin-word-set! storage 4 mark.wide-spans)
  (compiler-parse-semantic-origin-lookup-cache-reset!))

(define (compiler-parse-origin-reset! [storage : i64]) : unit
  (let
    [owner : i64 (compiler-parse-origin-word storage 0)]
    [generation : i64 (+ (compiler-parse-origin-word storage 1) 1)]
    (compiler-parse-origin-word-set! storage 1 generation)
    (for [slot (iterator.range 0 12)]
      (unless (= slot 1) (compiler-parse-origin-word-set! storage slot 0)))
    (compiler-parse-semantic-origin-lookup-cache-reset!)
    (unless
      (= owner 0)
      (unsafe
        ;; lint-allow: raw-arena-op -- generations and index are revoked before retiring scalar-only segments; no payload pointers escape.
        (arena.tl_arena_destroy owner)))))

(define (compiler-parse-origin-storage [control : i64]) : i64
  (let
    [storage : i64 (compiler-parse-raw-i64-ref control 8)]
    [generation : i64 (compiler-parse-state-owner-generation control)]
    [table-id : i64 (compiler-parse-state-owner-table-id control)]
    [reader-generation : i64 (reader.sp-node-pool-reset-generation-value)]
    (when
      (or
        (!= generation (compiler-parse-origin-word storage 13))
        (!= table-id (compiler-parse-origin-word storage 15))
        (and
          (= (compiler-parse-raw-i64-ref control 3) 0)
          (!= reader-generation (compiler-parse-origin-word storage 14))))
      (compiler-parse-origin-reset! storage)
      (compiler-parse-origin-word-set! storage 13 generation)
      (compiler-parse-origin-word-set! storage 14 reader-generation)
      (compiler-parse-origin-word-set! storage 15 table-id))
    storage))

(define (compiler-parse-control-from-cfg [cfgs : sym_i64_env.SymI64Env]) : i64
  (let
    [control : i64
      (compiler-parse-env-marker-value cfgs compiler-parse-state-marker-id)]
    (if (= control 0)
      (compiler-parse-state-control-addr
        (& (array-ref compiler-parse-default-state 0)))
      control)))

(define (compiler-parse-origin-append-reference!
  [storage : i64]
  [key : i64]
  [slot : i64]
  [start : i64]
  [count : i64]) : unit
  (let
    [record : i64 (compiler-parse-origin-word storage 3)]
    [_segment : i64 (compiler-parse-origin-segment-ensure! storage 8 record 48)]
    [serial : i64 (+ (compiler-parse-origin-word storage 5) 1)]
    (compiler-parse-origin-run-word-set! storage record 0 key)
    (compiler-parse-origin-run-word-set! storage record 1 slot)
    (compiler-parse-origin-run-word-set! storage record 2 start)
    (compiler-parse-origin-run-word-set! storage record 3 count)
    (compiler-parse-origin-run-word-set!
      storage
      record
      4
      (reader.sp-node-pool-len))
    (compiler-parse-origin-run-word-set! storage record 5 serial)
    (compiler-parse-origin-word-set! storage 5 serial)
    (compiler-parse-origin-word-set! storage 3 (+ record 1))))

(define (compiler-parse-origin-append!
  [storage : i64]
  [origin : (& origin ParseSemanticOriginRecord)]) : unit
  (let
    [index : i64 (compiler-parse-origin-word storage 2)]
    [base : i64 (compiler-parse-origin-segment-ensure! storage 6 index 17)]
    [offset : i64 (bit-and index 1023)]
    [coordinates : i64
      (ast.ast-source-span-pack
        (cast origin.start-line : i32)
        (cast origin.start-col : i32)
        (cast origin.end-line : i32)
        (cast origin.end-col : i32))]
    [tag : i64 origin.kind-tag]
    ;; Closed tags are 0..12; unknown tags keep from-tag's ValueName fallback.
    [kind : i64
      (if (< (cast tag : u64) (cast 13 : u64))
        tag
        11)]
    (when
      (= coordinates ast.ast-expr-span-packed-escape-tag)
      (let
        [wide : i64 (compiler-parse-origin-word storage 4)]
        [wide-base : i64
          (compiler-parse-origin-segment-ensure! storage 10 wide 16)]
        (unsafe
          (ptr-write!
            (ptr-offset
              (int->ptr wide-base : (MutPtr ast.AstSourceSpan))
              (bit-and wide 1023))
            (ast.AstSourceSpan
              (cast origin.start-line : i32)
              (cast origin.start-col : i32)
              (cast origin.end-line : i32)
              (cast origin.end-col : i32))))
        (set! coordinates wide)
        (set! kind (bit-or kind 128))
        (compiler-parse-origin-word-set! storage 4 (+ wide 1))))
    (compiler-parse-raw-i64-set! base offset origin.written-name)
    (compiler-parse-raw-i64-set! base (+ 1024 offset) coordinates)
    (unsafe
      (ptr-write!
        (ptr-offset (int->ptr base : (MutPtr u8)) (+ 16384 offset))
        (cast kind : u8)))
    (compiler-parse-origin-word-set! storage 2 (+ index 1))))

;; The cold index merges the caller's typed semantic runs with declaration
;; spans and aliases in the reader pool. It indexes appended records instead of
;; rescanning for every declaration, and invalidates on owner switches, rollback
;; or reader reset. Its scalar cache identity never owns a parser or its arena.
;;
;; Direct records (one semantic run or one declaration span per slot) go into
;; an open-addressing table. Aliases stay runs, chained per destination key from newest to
;; oldest, and a lookup takes whichever of the slot's direct entry and newest
;; covering run came last. A key built from many source lists can carry tens
;; of thousands of runs, so a long chain is indexed on first lookup: its
;; newest covering run per slot, as sorted disjoint segments that a lookup
;; binary-searches.
(defstruct CompilerParseSemanticOriginLookupSlot
  (generation i64)
  ;; 1 = semantic occurrence run, 2 = declaration span.
  (domain i64)
  (key i64)
  (slot i64)
  ;; 1 = direct semantic run, 2 = origin alias, 3 = direct declaration span.
  (kind i64)
  (run-start i64)
  (run-count i64)
  (source-key i64)
  (source-slot i64)
  ;; Insertion order: the latest record for a slot wins.
  (order i64))

;; One alias record: destination slots [target-start, target-start + count) of
;; KEY map to SOURCE-KEY slots from SOURCE-START (all to SOURCE-START when
;; REPEAT).
(defstruct CompilerParseOriginAliasRun
  (key i64)
  (target-start i64)
  (count i64)
  (source-key i64)
  (source-start i64)
  (repeat bool)
  (order i64)
  ;; The next older run of the same key, or -1.
  (older i64))

;; The alias runs of one destination key.
(defstruct CompilerParseOriginAliasHead
  (generation i64)
  (key i64)
  (newest i64)
  (runs i64)
  ;; The oldest INDEXED-RUNS runs of the chain are covered by the key's
  ;; segments, one range per domain in `compiler-parse-origin-segments`.
  (indexed-runs i64)
  (decl-segment-start i64)
  (decl-segment-len i64)
  (semantic-segment-start i64)
  (semantic-segment-len i64)
  ;; Both domain ranges share a reusable, geometrically grown reservation.
  (segment-capacity i64))

;; Slots [start, end) of a key whose newest covering run is RUN.
(defstruct CompilerParseOriginSegment
  (start i64)
  (end i64)
  (run i64))

;; A lookup walks at most this many runs of a chain before it uses (or
;; rebuilds) the key's segments.
(define compiler-parse-origin-chain-walk-limit : i64
  16)

;; The tables share one arena that is never reset. A cache reset keeps them for
;; reuse (entries of an older generation read as empty, run and segment counts
;; restart at 0). Arrays and per-key segment reservations grow geometrically;
;; rebuilding a key reuses its reservation instead of retaining each index.
(define compiler-parse-semantic-origin-lookup-arena : i64
  (arena.tl_arena_make))
(define compiler-parse-semantic-origin-lookup-slots : (__tl_dyn-array
    CompilerParseSemanticOriginLookupSlot)
  (__tl_make-array CompilerParseSemanticOriginLookupSlot 0))
(define compiler-parse-semantic-origin-lookup-len : i64
  0)
(define compiler-parse-semantic-origin-lookup-generation : i64
  1)
(define compiler-parse-semantic-origin-lookup-order : i64
  0)
(define compiler-parse-semantic-origin-lookup-reader-reset-generation : i64
  0)

;; Cache identity only; these words do not own or retain parser storage.
(defstruct CompilerParseSemanticOriginLookupCursor
  (storage i64)
  (indexed-len i64)
  (run-count i64)
  (run-serial i64))

(define compiler-parse-semantic-origin-lookup-cursor : CompilerParseSemanticOriginLookupCursor
  (CompilerParseSemanticOriginLookupCursor 0 0 0 0))
(define compiler-parse-origin-alias-runs : (__tl_dyn-array
    CompilerParseOriginAliasRun)
  (__tl_make-array CompilerParseOriginAliasRun 0))
(define compiler-parse-origin-alias-run-len : i64
  0)
(define compiler-parse-origin-alias-heads : (__tl_dyn-array
    CompilerParseOriginAliasHead)
  (__tl_make-array CompilerParseOriginAliasHead 0))
(define compiler-parse-origin-alias-head-len : i64
  0)
(define compiler-parse-origin-segments : (__tl_dyn-array
    CompilerParseOriginSegment)
  (__tl_make-array CompilerParseOriginSegment 0))
(define compiler-parse-origin-segment-len : i64
  0)

;; Scratch for indexing one key: the newest covering run of each slot.
(define compiler-parse-origin-paint : (__tl_dyn-array i64)
  (__tl_make-array i64 0))

(define (compiler-parse-semantic-origin-lookup-slots-shared) : (__tl_dyn-array
    CompilerParseSemanticOriginLookupSlot)
  (unsafe
    (ptr-read (ptr-addr-of compiler-parse-semantic-origin-lookup-slots))))

(define (parse-semantic-origin-vec-with-capacity [capacity : i64]) : ParseSemanticOriginVec
  (let
    [cap : i64
      (if (< capacity 1)
        1
        capacity)]
    (ParseSemanticOriginVec
      (arena.tl_arena_current)
      (__tl_make-array ParseSemanticOriginRecord cap)
      0)))

(define (parse-semantic-origin-vec-grow!
  [items : (&mut items ParseSemanticOriginVec)]) : unit
  (let
    [old : (__tl_dyn-array ParseSemanticOriginRecord) items.items]
    [old-cap : i64 (array-length old)]
    [next : (__tl_dyn-array ParseSemanticOriginRecord)
      (in-arena
        (unsafe
          (arena.from-raw-handle items.arena-handle))
        (__tl_make-array
          ParseSemanticOriginRecord
          (if (< old-cap 1)
            1
            (* old-cap 2))))]
    (if (> items.len 0)
      (unsafe
        (compiler-parse-runtime-copy-bytes!
          (ptr-cast (__tl_array-data next) : (MutPtr u8))
          (ptr-cast (__tl_array-data old) : (Ptr u8))
          (* items.len 56)))
      unit)
    (set! items.items next)))

(define (parse-semantic-origin-vec-push!
  [items : (&mut items ParseSemanticOriginVec)]
  [origin : ParseSemanticOriginRecord]) : unit
  (if (>= items.len (array-length items.items))
    (parse-semantic-origin-vec-grow! items)
    unit)
  (set! (array-ref items.items items.len) origin)
  (+= items.len 1))

(defstruct CompilerParseSemanticOriginCaptureState
  (active bool)
  (binding-origins bool)
  (vec-addr i64)
  (decl-slot i64)
  (name-view ci.InternSemanticNameView))

(define compiler-parse-semantic-origin-capture-active : bool
  false)
(define compiler-parse-semantic-binding-origin-capture-active : bool
  false)
(define compiler-parse-semantic-origin-capture-vec-addr : i64
  0)
(define compiler-parse-semantic-origin-capture-decl-slot : i64
  0)
(define compiler-parse-semantic-origin-empty-name-view : (__tl_dyn-array
    ci.InternSemanticNameView)
  (__tl_make-array (ci.intern-semantic-name-view-empty)))
(define compiler-parse-semantic-origin-capture-name-view : (__tl_dyn-array
    ci.InternSemanticNameView)
  (__tl_make-array (ci.intern-semantic-name-view-empty)))
(define compiler-parse-semantic-quote-depth : i64
  0)

(define (compiler-parse-semantic-origin-empty-name-view-shared) : ci.InternSemanticNameView
  (unsafe
    (ptr-read
      (ptr-cast
        (__tl_array-data compiler-parse-semantic-origin-empty-name-view)
        : (Ptr ci.InternSemanticNameView)))))

(define (compiler-parse-semantic-origin-capture-name-view-shared) : ci.InternSemanticNameView
  (unsafe
    (ptr-read
      (ptr-cast
        (__tl_array-data compiler-parse-semantic-origin-capture-name-view)
        : (Ptr ci.InternSemanticNameView)))))

(define (compiler-parse-decl-origin-cache-reset!) : unit
  (set! compiler-parse-semantic-origin-capture-active false)
  (set! compiler-parse-semantic-binding-origin-capture-active false)
  (set! compiler-parse-semantic-origin-capture-vec-addr 0)
  (set! compiler-parse-semantic-origin-capture-decl-slot 0)
  (set!
    (array-ref compiler-parse-semantic-origin-capture-name-view 0)
    (compiler-parse-semantic-origin-empty-name-view-shared))
  (set! compiler-parse-semantic-quote-depth 0))

(define (compiler-parse-standalone-origin-reset!) : unit
  (compiler-parse-decl-origin-cache-reset!)
  (compiler-parse-origin-reset!
    (compiler-parse-array-data-addr
      (array-ref compiler-parse-default-state 0).semantic-origins)))

(define (compiler-parse-token-span-from-ast-span [span : ast.AstSourceSpan]) : token.SourceSpan
  (token.SourceSpan
    (ast.ast-source-span-start-line span)
    (ast.ast-source-span-start-col span)
    (ast.ast-source-span-end-line span)
    (ast.ast-source-span-end-col span)))

;; Origin rows carry their marker as a reset-aware builtin intern id. Writers
;; and scanners use the id, so no origin row renders or compares its marker.
(defmacro (compiler-parse-marker [spelling : Expr]) : Expr
  `(ci.intern-id-from-renderable (cbi.compiler-builtin-ctfe ,spelling)))

(defmacro (compiler-parse-marker? [marker : Expr] [spelling : Expr]) : Expr
  `(ci.intern-id-eq? ,marker (compiler-parse-marker ,spelling)))

(define (compiler-parse-semantic-origin-kind-tag
  [kind : CompilerParseSemanticOriginKind]) : i64
  (match kind
    [(TypeName) 1]
    [(TypeDefinition) 0]
    [(StructFieldDefinition) 2]
    [(EnumVariantDefinition) 3]
    [(StructFieldUse) 4]
    [(EnumVariantPattern) 5]
    [(DispatchFunction) 6]
    [(ModuleDefinition) 7]
    [(ModulePath) 8]
    [(ImportAlias) 9]
    [(ValueQualifier) 10]
    [(ValueName) 11]
    [(BindingDefinition) 12]))

(define (compiler-parse-semantic-origin-kind-from-tag [tag : i64]) : CompilerParseSemanticOriginKind
  (cond
    [(= tag 1) (TypeName)]
    [(= tag 0) (TypeDefinition)]
    [(= tag 2) (StructFieldDefinition)]
    [(= tag 3) (EnumVariantDefinition)]
    [(= tag 4) (StructFieldUse)]
    [(= tag 5) (EnumVariantPattern)]
    [(= tag 6) (DispatchFunction)]
    [(= tag 7) (ModuleDefinition)]
    [(= tag 8) (ModulePath)]
    [(= tag 9) (ImportAlias)]
    [(= tag 10) (ValueQualifier)]
    [(= tag 12) (BindingDefinition)]
    [else (ValueName)]))

(define (compiler-parse-semantic-origin-capture-current) : CompilerParseSemanticOriginCaptureState
  (CompilerParseSemanticOriginCaptureState
    compiler-parse-semantic-origin-capture-active
    compiler-parse-semantic-binding-origin-capture-active
    compiler-parse-semantic-origin-capture-vec-addr
    compiler-parse-semantic-origin-capture-decl-slot
    (compiler-parse-semantic-origin-capture-name-view-shared)))

(define (compiler-parse-semantic-origin-capture-select!
  [items : (MutPtr ParseSemanticOriginVec)]
  [decl-slot : i64]) : unit
  (set!
    compiler-parse-semantic-origin-capture-vec-addr
    (unsafe
      (cast (ptr->int (ptr-cast items : (Ptr u8))) : i64)))
  (set! compiler-parse-semantic-origin-capture-decl-slot decl-slot))

(define (compiler-parse-semantic-origin-capture-begin!
  [name-view : ci.InternSemanticNameView]
  [items : (MutPtr ParseSemanticOriginVec)]
  [decl-slot : i64]
  [binding-origins : bool]) : unit
  (set! compiler-parse-semantic-origin-capture-active true)
  (set! compiler-parse-semantic-binding-origin-capture-active binding-origins)
  (set!
    (array-ref compiler-parse-semantic-origin-capture-name-view 0)
    name-view)
  (compiler-parse-semantic-origin-capture-select! items decl-slot))

(define (compiler-parse-semantic-origin-capture-restore!
  [state : CompilerParseSemanticOriginCaptureState]) : unit
  (set! compiler-parse-semantic-origin-capture-active state.active)
  (set!
    compiler-parse-semantic-binding-origin-capture-active
    state.binding-origins)
  (set! compiler-parse-semantic-origin-capture-vec-addr state.vec-addr)
  (set! compiler-parse-semantic-origin-capture-decl-slot state.decl-slot)
  (set!
    (array-ref compiler-parse-semantic-origin-capture-name-view 0)
    state.name-view))

(define (compiler-parse-semantic-origin-capture-end!) : unit
  (set! compiler-parse-semantic-origin-capture-active false)
  (set! compiler-parse-semantic-binding-origin-capture-active false)
  (set! compiler-parse-semantic-origin-capture-vec-addr 0)
  (set! compiler-parse-semantic-origin-capture-decl-slot 0)
  (set!
    (array-ref compiler-parse-semantic-origin-capture-name-view 0)
    (compiler-parse-semantic-origin-empty-name-view-shared)))

(define (compiler-parse-semantic-origin-push-active!
  [kind : CompilerParseSemanticOriginKind]
  [written-name : i64]
  [span : token.SourceSpan]) : unit
  (if (> compiler-parse-semantic-quote-depth 0)
    unit
    (unsafe
      (let
        [items-ptr : (MutPtr ParseSemanticOriginVec)
          (int->ptr
            (cast compiler-parse-semantic-origin-capture-vec-addr : u64)
            : (MutPtr ParseSemanticOriginVec))]
        [items : ParseSemanticOriginVec (ptr-read items-ptr)]
        (parse-semantic-origin-vec-push!
          (&mut items)
          (ParseSemanticOriginRecord
            compiler-parse-semantic-origin-capture-decl-slot
            (compiler-parse-semantic-origin-kind-tag kind)
            written-name
            (token.span-start-line span)
            (token.span-start-col span)
            (token.span-end-line span)
            (token.span-end-col span)))
        (ptr-write! items-ptr items)))))

(define (compiler-parse-semantic-origin-push!
  [kind : CompilerParseSemanticOriginKind]
  [written-name : i64]
  [span : token.SourceSpan]) : unit
  (if compiler-parse-semantic-origin-capture-active
    (compiler-parse-semantic-origin-push-active! kind written-name span)
    unit))

;; Dotted identifiers are one lexer token. Split their already-known token span
;; by byte offset (the lexer uses byte columns) without searching source text.
(define (compiler-parse-semantic-origin-push-components-with-view!
  [name-view : (& name-view ci.InternSemanticNameView)]
  [name : ci.InternSyntaxId]
  [span : token.SourceSpan]
  [prefix-kind : CompilerParseSemanticOriginKind]
  [final-kind : CompilerParseSemanticOriginKind]) : unit
  (let
    [syntax-name : i64 (ci.intern-syntax-id-value name)]
    [resolved-name : i64
      (if (ci.intern-renderable-id? syntax-name)
        syntax-name
        (ci.intern-syntax-source-name-id-or syntax-name -1))]
    ;; Loader dispatch qualifies resolved names as `module/base`, while the
    ;; span still covers only the source-written base. Dots in the internal
    ;; module path are therefore not semantic source components.
    [written-name : i64
      (if (and
        (>= resolved-name 0)
        (ci.intern-semantic-name-view-qualified? name-view resolved-name))
        (ci.intern-semantic-name-view-qualified-base-id name-view resolved-name)
        resolved-name)]
    (if (< written-name 0)
      unit
      (let
        [current : i64 written-name]
        [start-col : i64 (token.span-start-col span)]
        [first-dot : i64
          (ci.intern-semantic-name-view-first-dot name-view current)]
        (if (< first-dot 0)
          (let
            [text : String (ci.intern-semantic-name-view-str name-view current)]
            [n : i64 (string.string-length text)]
            (compiler-parse-semantic-origin-push-active!
              final-kind
              current
              (token.SourceSpan
                (token.span-start-line span)
                start-col
                (token.span-end-line span)
                (+ start-col n))))
          (let
            [done : bool false]
            (while (not done)
              (let
                [dot : i64
                  (ci.intern-semantic-name-view-first-dot name-view current)]
                (if (>= dot 0)
                  (begin
                    (compiler-parse-semantic-origin-push-active!
                      prefix-kind
                      (ci.intern-semantic-name-view-leading-dot-id
                        name-view
                        current)
                      (token.SourceSpan
                        (token.span-start-line span)
                        start-col
                        (token.span-end-line span)
                        (+ start-col dot)))
                    (set! start-col (+ (+ start-col dot) 1))
                    (set!
                      current
                      (ci.intern-semantic-name-view-dotted-tail-id
                        name-view
                        current)))
                  (let
                    [text : String
                      (ci.intern-semantic-name-view-str name-view current)]
                    [n : i64 (string.string-length text)]
                    (compiler-parse-semantic-origin-push-active!
                      final-kind
                      current
                      (token.SourceSpan
                        (token.span-start-line span)
                        start-col
                        (token.span-end-line span)
                        (+ start-col n)))
                    (set! done true)))))))))))

(define (compiler-parse-semantic-origin-push-components!
  [name : ci.InternSyntaxId]
  [span : token.SourceSpan]
  [prefix-kind : CompilerParseSemanticOriginKind]
  [final-kind : CompilerParseSemanticOriginKind]) : unit
  (if compiler-parse-semantic-origin-capture-active
    (let
      [name-view : ci.InternSemanticNameView
        (compiler-parse-semantic-origin-capture-name-view-shared)]
      (compiler-parse-semantic-origin-push-components-with-view!
        (& name-view)
        name
        span
        prefix-kind
        final-kind))
    unit))

(define (compiler-parse-semantic-dotted-field-origins!
  [name : ci.InternSyntaxId]
  [span : token.SourceSpan]) : unit
  (if compiler-parse-semantic-origin-capture-active
    (let
      [name-view : ci.InternSemanticNameView
        (compiler-parse-semantic-origin-capture-name-view-shared)]
      [syntax-name : i64 (ci.intern-syntax-id-value name)]
      [resolved-name : i64
        (if (ci.intern-renderable-id? syntax-name)
          syntax-name
          (ci.intern-syntax-source-name-id-or syntax-name -1))]
      [written-name : i64
        (if (and
          (>= resolved-name 0)
          (ci.intern-semantic-name-view-qualified? (& name-view) resolved-name))
          (ci.intern-semantic-name-view-qualified-base-id
            (& name-view)
            resolved-name)
          resolved-name)]
      (if (< written-name 0)
        unit
        (let
          [first-dot : i64
            (ci.intern-semantic-name-view-first-dot (& name-view) written-name)]
          (if (< first-dot 0)
            unit
            (let
              [fields-id : i64
                (ci.intern-semantic-name-view-dotted-tail-id
                  (& name-view)
                  written-name)]
              [fields-text : String
                (ci.intern-semantic-name-view-str (& name-view) fields-id)]
              [start-col : i64 (+ (token.span-start-col span) first-dot 1)]
              (compiler-parse-semantic-origin-push-components!
                name
                span
                (ValueQualifier)
                (ValueName))
              (compiler-parse-semantic-origin-push-components!
                (ci.intern-syntax-id-from-raw fields-id)
                (token.SourceSpan
                  (token.span-start-line span)
                  start-col
                  (token.span-start-line span)
                  (+ start-col (string.string-length fields-text)))
                (StructFieldUse)
                (StructFieldUse)))))))
    unit))

(define (compiler-parse-decl-list-storage-key
  [decls : (& decls ast.AstDeclList)]) : i64
  (unsafe
    (cast (ptr->int (ptr-cast (__tl_array-data decls.slots) : (Ptr u8))) : i64)))

(define (compiler-parse-semantic-origin-lookup-cache-reset!) : unit
  (+= compiler-parse-semantic-origin-lookup-generation 1)
  (set! compiler-parse-semantic-origin-lookup-len 0)
  (set! compiler-parse-origin-alias-run-len 0)
  (set! compiler-parse-origin-alias-head-len 0)
  (set! compiler-parse-origin-segment-len 0)
  (set! compiler-parse-semantic-origin-lookup-cursor.indexed-len 0)
  (set! compiler-parse-semantic-origin-lookup-cursor.run-count 0)
  (set! compiler-parse-semantic-origin-lookup-cursor.run-serial 0))

(define (compiler-parse-semantic-origin-lookup-prepare! [storage : i64]) : unit
  (let
    [reader-generation : i64 (reader.sp-node-pool-reset-generation-value)]
    [pool-len : i64 (reader.sp-node-pool-len)]
    [runs : i64
      (if (= storage 0)
        0
        (compiler-parse-origin-word storage 3))]
    (when
      (or
        (and
          (!= storage 0)
          (or
            (!= storage compiler-parse-semantic-origin-lookup-cursor.storage)
            (< runs compiler-parse-semantic-origin-lookup-cursor.run-count)
            (and
              (> compiler-parse-semantic-origin-lookup-cursor.run-count 0)
              (!=
                compiler-parse-semantic-origin-lookup-cursor.run-serial
                (compiler-parse-origin-run-word
                  storage
                  (- compiler-parse-semantic-origin-lookup-cursor.run-count 1)
                  5)))))
        (!=
          reader-generation
          compiler-parse-semantic-origin-lookup-reader-reset-generation)
        (< pool-len compiler-parse-semantic-origin-lookup-cursor.indexed-len))
      (compiler-parse-semantic-origin-lookup-cache-reset!)
      (unless
        (= storage 0)
        (set! compiler-parse-semantic-origin-lookup-cursor.storage storage))
      (set!
        compiler-parse-semantic-origin-lookup-reader-reset-generation
        reader-generation))
    (if (or
      (< compiler-parse-semantic-origin-lookup-cursor.indexed-len pool-len)
      (< compiler-parse-semantic-origin-lookup-cursor.run-count runs))
      (compiler-parse-semantic-origin-lookup-build! storage)
      unit)))

(define (compiler-parse-semantic-origin-lookup-hash
  [domain : i64]
  [key : i64]
  [slot : i64]
  [capacity : i64]) : i64
  (let
    [mixed : i64
      (bit-xor
        (bit-xor (* key 2654435761) (* domain 3266489917))
        (bit-xor (* (+ slot 1) 2246822519) (shr key 29)))]
    (bit-and (bit-xor mixed (shr mixed 31)) (- capacity 1))))

(define (compiler-parse-semantic-origin-lookup-insert-no-grow!
  [domain : i64]
  [key : i64]
  [slot : i64]
  [kind : i64]
  [run-start : i64]
  [run-count : i64]
  [source-key : i64]
  [source-slot : i64]
  [order : i64]) : unit
  (let
    [capacity : i64 (array-length compiler-parse-semantic-origin-lookup-slots)]
    [cursor : i64
      (compiler-parse-semantic-origin-lookup-hash domain key slot capacity)]
    [done : bool false]
    (while (not done)
      (let
        [entry : CompilerParseSemanticOriginLookupSlot
          (array-ref compiler-parse-semantic-origin-lookup-slots cursor)]
        (if (!=
          entry.generation
          compiler-parse-semantic-origin-lookup-generation)
          (begin
            (set!
              (array-ref compiler-parse-semantic-origin-lookup-slots cursor)
              (CompilerParseSemanticOriginLookupSlot
                compiler-parse-semantic-origin-lookup-generation
                domain
                key
                slot
                kind
                run-start
                run-count
                source-key
                source-slot
                order))
            (+= compiler-parse-semantic-origin-lookup-len 1)
            (set! done true))
          (if (and
            (= entry.domain domain)
            (= entry.key key)
            (= entry.slot slot))
            (begin
              ;; Sidecar storage is append-only between resets. Replacing an
              ;; existing slot therefore keeps latest-wins behavior when an
              ;; address is reused.
              (set!
                (array-ref compiler-parse-semantic-origin-lookup-slots cursor)
                (CompilerParseSemanticOriginLookupSlot
                  compiler-parse-semantic-origin-lookup-generation
                  domain
                  key
                  slot
                  kind
                  run-start
                  run-count
                  source-key
                  source-slot
                  order))
              (set! done true))
            (set! cursor (bit-and (+ cursor 1) (- capacity 1)))))))))

(define (compiler-parse-semantic-origin-lookup-grow!) : unit
  (let
    [old : (__tl_dyn-array CompilerParseSemanticOriginLookupSlot)
      (compiler-parse-semantic-origin-lookup-slots-shared)]
    [old-capacity : i64 (array-length old)]
    [next-capacity : i64
      (if (< old-capacity 1)
        1024
        (* old-capacity 2))]
    [next : (__tl_dyn-array CompilerParseSemanticOriginLookupSlot)
      (in-arena
        (unsafe
          (arena.from-raw-handle compiler-parse-semantic-origin-lookup-arena))
        (__tl_make-array CompilerParseSemanticOriginLookupSlot next-capacity))]
    (set! compiler-parse-semantic-origin-lookup-slots next)
    (set! compiler-parse-semantic-origin-lookup-len 0)
    (for [old-index (iterator.range 0 old-capacity)]
      (let
        [entry : CompilerParseSemanticOriginLookupSlot
          (array-ref old old-index)]
        (if (=
          entry.generation
          compiler-parse-semantic-origin-lookup-generation)
          (compiler-parse-semantic-origin-lookup-insert-no-grow!
            entry.domain
            entry.key
            entry.slot
            entry.kind
            entry.run-start
            entry.run-count
            entry.source-key
            entry.source-slot
            entry.order)
          unit)))))

(define (compiler-parse-semantic-origin-lookup-insert!
  [domain : i64]
  [key : i64]
  [slot : i64]
  [kind : i64]
  [run-start : i64]
  [run-count : i64]
  [source-key : i64]
  [source-slot : i64]) : unit
  (if (or
    (< (array-length compiler-parse-semantic-origin-lookup-slots) 1)
    (>=
      (* (+ compiler-parse-semantic-origin-lookup-len 1) 10)
      (* (array-length compiler-parse-semantic-origin-lookup-slots) 7)))
    (compiler-parse-semantic-origin-lookup-grow!)
    unit)
  (+= compiler-parse-semantic-origin-lookup-order 1)
  (compiler-parse-semantic-origin-lookup-insert-no-grow!
    domain
    key
    slot
    kind
    run-start
    run-count
    source-key
    source-slot
    compiler-parse-semantic-origin-lookup-order))

;; The head slot of KEY: its occupied slot, or the free slot where it belongs.
(define (compiler-parse-origin-alias-head-slot [key : i64]) : i64
  (let
    [capacity : i64 (array-length compiler-parse-origin-alias-heads)]
    [cursor : i64 (compiler-parse-semantic-origin-lookup-hash 3 key 0 capacity)]
    (for [probes (iterator.range 0 capacity)]
      (let
        [head : CompilerParseOriginAliasHead
          (array-ref compiler-parse-origin-alias-heads cursor)]
        (if (or
          (!= head.generation compiler-parse-semantic-origin-lookup-generation)
          (= head.key key))
          (return cursor)
          (set! cursor (bit-and (+ cursor 1) (- capacity 1))))))
    cursor))

(define (compiler-parse-origin-alias-heads-grow!) : unit
  (let
    [old : (__tl_dyn-array CompilerParseOriginAliasHead)
      (owned_view.compiler-owned-shared-view compiler-parse-origin-alias-heads)]
    [old-capacity : i64 (array-length old)]
    [next-capacity : i64
      (if (< old-capacity 1)
        64
        (* old-capacity 2))]
    (set!
      compiler-parse-origin-alias-heads
      (in-arena
        (unsafe
          (arena.from-raw-handle compiler-parse-semantic-origin-lookup-arena))
        (__tl_make-array CompilerParseOriginAliasHead next-capacity)))
    (for [old-index (iterator.range 0 old-capacity)]
      (let
        [head : CompilerParseOriginAliasHead (array-ref old old-index)]
        (when
          (= head.generation compiler-parse-semantic-origin-lookup-generation)
          (set!
            (array-ref
              compiler-parse-origin-alias-heads
              (compiler-parse-origin-alias-head-slot head.key))
            head))))))

(define (compiler-parse-origin-alias-runs-grow!) : unit
  (let
    [old : (__tl_dyn-array CompilerParseOriginAliasRun)
      (owned_view.compiler-owned-shared-view compiler-parse-origin-alias-runs)]
    [next-capacity : i64
      (if (< (array-length old) 1)
        64
        (* (array-length old) 2))]
    (set!
      compiler-parse-origin-alias-runs
      (in-arena
        (unsafe
          (arena.from-raw-handle compiler-parse-semantic-origin-lookup-arena))
        (__tl_make-array CompilerParseOriginAliasRun next-capacity)))
    (for [index (iterator.range 0 compiler-parse-origin-alias-run-len)]
      (set!
        (array-ref compiler-parse-origin-alias-runs index)
        (array-ref old index)))))

;; Record one alias run as the newest run of KEY.
(define (compiler-parse-origin-alias-insert!
  [key : i64]
  [target-start : i64]
  [count : i64]
  [source-key : i64]
  [source-start : i64]
  [repeat : bool]) : unit
  (when
    (>=
      compiler-parse-origin-alias-run-len
      (array-length compiler-parse-origin-alias-runs))
    (compiler-parse-origin-alias-runs-grow!))
  (when
    (or
      (< (array-length compiler-parse-origin-alias-heads) 1)
      (>=
        (* (+ compiler-parse-origin-alias-head-len 1) 10)
        (* (array-length compiler-parse-origin-alias-heads) 7)))
    (compiler-parse-origin-alias-heads-grow!))
  (+= compiler-parse-semantic-origin-lookup-order 1)
  (let
    [head-slot : i64 (compiler-parse-origin-alias-head-slot key)]
    [head : CompilerParseOriginAliasHead
      (array-ref compiler-parse-origin-alias-heads head-slot)]
    [present : bool
      (= head.generation compiler-parse-semantic-origin-lookup-generation)]
    [index : i64 compiler-parse-origin-alias-run-len]
    (set!
      (array-ref compiler-parse-origin-alias-runs index)
      (CompilerParseOriginAliasRun
        key
        target-start
        count
        source-key
        source-start
        repeat
        compiler-parse-semantic-origin-lookup-order
        (if present
          head.newest
          -1)))
    (set!
      (array-ref compiler-parse-origin-alias-heads head-slot)
      (if present
        (CompilerParseOriginAliasHead
          compiler-parse-semantic-origin-lookup-generation
          key
          index
          (+ head.runs 1)
          head.indexed-runs
          head.decl-segment-start
          head.decl-segment-len
          head.semantic-segment-start
          head.semantic-segment-len
          head.segment-capacity)
        (CompilerParseOriginAliasHead
          compiler-parse-semantic-origin-lookup-generation
          key
          index
          1
          0
          0
          0
          0
          0
          0)))
    (unless present (+= compiler-parse-origin-alias-head-len 1))
    (+= compiler-parse-origin-alias-run-len 1)))

;; Whether RUN covers SLOT in DOMAIN. A repeat alias carries no semantic
;; occurrence run, so domain 1 looks past it to older runs.
(define (compiler-parse-origin-alias-run-covers?
  [run : CompilerParseOriginAliasRun]
  [domain : i64]
  [slot : i64]) : bool
  (and
    (>= slot run.target-start)
    (< slot (+ run.target-start run.count))
    (or (!= domain 1) (not run.repeat))))

(define (compiler-parse-origin-segments-reserve! [count : i64]) : unit
  (when
    (> count (array-length compiler-parse-origin-segments))
    (let
      [old : (__tl_dyn-array CompilerParseOriginSegment)
        (owned_view.compiler-owned-shared-view compiler-parse-origin-segments)]
      [capacity : i64
        (if (< (array-length old) 1)
          64
          (array-length old))]
      (while (< capacity count)
        (set! capacity (* capacity 2)))
      (set!
        compiler-parse-origin-segments
        (in-arena
          (unsafe
            (arena.from-raw-handle compiler-parse-semantic-origin-lookup-arena))
          (__tl_make-array CompilerParseOriginSegment capacity)))
      (for [index (iterator.range 0 compiler-parse-origin-segment-len)]
        (set!
          (array-ref compiler-parse-origin-segments index)
          (array-ref old index))))))

(define (compiler-parse-origin-segments-push!
  [start : i64]
  [end : i64]
  [run : i64]) : unit
  (compiler-parse-origin-segments-reserve!
    (+ compiler-parse-origin-segment-len 1))
  (set!
    (array-ref compiler-parse-origin-segments compiler-parse-origin-segment-len)
    (CompilerParseOriginSegment start end run))
  (+= compiler-parse-origin-segment-len 1))

;; Append the segments of one domain of a chain whose runs cover slots
;; [LO, LO + WIDTH), and return the first appended segment's index.
(define (compiler-parse-origin-alias-segments-build!
  [newest : i64]
  [domain : i64]
  [lo : i64]
  [width : i64]) : i64
  (let
    [first : i64 compiler-parse-origin-segment-len]
    [cursor : i64 newest]
    [index : i64 0]
    (for [offset (iterator.range 0 width)]
      (set! (array-ref compiler-parse-origin-paint offset) -1))
    ;; Newest first: a slot keeps the first run that paints it.
    (while (>= cursor 0)
      (let
        [run : CompilerParseOriginAliasRun
          (array-ref compiler-parse-origin-alias-runs cursor)]
        (when
          (or (!= domain 1) (not run.repeat))
          (for [slot
            (iterator.range
              (- run.target-start lo)
              (- (+ run.target-start run.count) lo))]
            (when
              (< (array-ref compiler-parse-origin-paint slot) 0)
              (set! (array-ref compiler-parse-origin-paint slot) cursor))))
        (set! cursor run.older)))
    (while (< index width)
      (let
        [run : i64 (array-ref compiler-parse-origin-paint index)]
        [end : i64 (+ index 1)]
        (if (< run 0)
          (set! index end)
          (begin
            (while (and
              (< end width)
              (= (array-ref compiler-parse-origin-paint end) run))
              (set! end (+ end 1)))
            (compiler-parse-origin-segments-push! (+ lo index) (+ lo end) run)
            (set! index end)))))
    first))

;; Index every run of the key at HEAD-SLOT into segments.
(define (compiler-parse-origin-alias-index-key! [head-slot : i64]) : unit
  (let
    [head : CompilerParseOriginAliasHead
      (array-ref compiler-parse-origin-alias-heads head-slot)]
    [lo : i64 0]
    [hi : i64 0]
    [seen : bool false]
    [cursor : i64 head.newest]
    (while (>= cursor 0)
      (let
        [run : CompilerParseOriginAliasRun
          (array-ref compiler-parse-origin-alias-runs cursor)]
        (when
          (or (not seen) (< run.target-start lo))
          (set! lo run.target-start))
        (when
          (or (not seen) (> (+ run.target-start run.count) hi))
          (set! hi (+ run.target-start run.count)))
        (set! seen true)
        (set! cursor run.older)))
    (when
      (< (array-length compiler-parse-origin-paint) (- hi lo))
      (set!
        compiler-parse-origin-paint
        (in-arena
          (unsafe
            (arena.from-raw-handle compiler-parse-semantic-origin-lookup-arena))
          (__tl_make-array
            i64
            (if (< (* (array-length compiler-parse-origin-paint) 2) (- hi lo))
              (- hi lo)
              (* (array-length compiler-parse-origin-paint) 2))))))
    (let
      [decl-start : i64
        (compiler-parse-origin-alias-segments-build! head.newest 2 lo (- hi lo))]
      [semantic-start : i64
        (compiler-parse-origin-alias-segments-build! head.newest 1 lo (- hi lo))]
      [decl-len : i64 (- semantic-start decl-start)]
      [semantic-len : i64 (- compiler-parse-origin-segment-len semantic-start)]
      [count : i64 (+ decl-len semantic-len)]
      [start : i64 head.decl-segment-start]
      [capacity : i64 head.segment-capacity]
      ;; Rebuild in the table's temporary tail, then reuse the key's reserved
      ;; range. Only a geometric capacity increase retains a new range; an
      ;; append/lookup sequence must not retain every superseded index.
      (if (<= count capacity)
        (begin
          (for [index (iterator.range 0 count)]
            (set!
              (array-ref compiler-parse-origin-segments (+ start index))
              (array-ref compiler-parse-origin-segments (+ decl-start index))))
          (set! compiler-parse-origin-segment-len decl-start))
        (begin
          (set! start decl-start)
          (set!
            capacity
            (if (> count (* capacity 2))
              count
              (* capacity 2)))
          (compiler-parse-origin-segments-reserve! (+ start capacity))
          (set! compiler-parse-origin-segment-len (+ start capacity))))
      (set!
        (array-ref compiler-parse-origin-alias-heads head-slot)
        (CompilerParseOriginAliasHead
          head.generation
          head.key
          head.newest
          head.runs
          head.runs
          start
          decl-len
          (+ start decl-len)
          semantic-len
          capacity)))))

;; The run of the segment in [START, START + LEN) that covers SLOT, or -1.
(define (compiler-parse-origin-segments-find
  [start : i64]
  [len : i64]
  [slot : i64]) : i64
  (let
    [lo : i64 start]
    [hi : i64 (+ start len)]
    ;; Find the first segment that starts after SLOT.
    (while (< lo hi)
      (let
        [mid : i64 (/ (+ lo hi) 2)]
        (if (<= (array-ref compiler-parse-origin-segments mid).start slot)
          (set! lo (+ mid 1))
          (set! hi mid))))
    (if (and
      (> lo start)
      (< slot (array-ref compiler-parse-origin-segments (- lo 1)).end))
      (array-ref compiler-parse-origin-segments (- lo 1)).run
      -1)))

;; The newest alias run of KEY covering SLOT in DOMAIN, or -1.
(define (compiler-parse-origin-alias-covering
  [domain : i64]
  [key : i64]
  [slot : i64]) : i64
  (if (< (array-length compiler-parse-origin-alias-heads) 1)
    -1
    (let
      [head-slot : i64 (compiler-parse-origin-alias-head-slot key)]
      [head : CompilerParseOriginAliasHead
        (array-ref compiler-parse-origin-alias-heads head-slot)]
      (if (!= head.generation compiler-parse-semantic-origin-lookup-generation)
        -1
        (begin
          (when
            (and
              (> head.runs compiler-parse-origin-chain-walk-limit)
              (>
                (- head.runs head.indexed-runs)
                compiler-parse-origin-chain-walk-limit))
            (compiler-parse-origin-alias-index-key! head-slot)
            (set! head (array-ref compiler-parse-origin-alias-heads head-slot)))
          ;; Walk the runs newer than the segments (every run of a short chain).
          (let
            [cursor : i64 head.newest]
            [left : i64 (- head.runs head.indexed-runs)]
            (while (> left 0)
              (let
                [run : CompilerParseOriginAliasRun
                  (array-ref compiler-parse-origin-alias-runs cursor)]
                (when
                  (compiler-parse-origin-alias-run-covers? run domain slot)
                  (return cursor))
                (set! cursor run.older)
                (-= left 1))))
          (cond
            [(= head.indexed-runs 0) -1]
            [(= domain 1)
              (compiler-parse-origin-segments-find
                head.semantic-segment-start
                head.semantic-segment-len
                slot)]
            [else
              (compiler-parse-origin-segments-find
                head.decl-segment-start
                head.decl-segment-len
                slot)]))))))

(define (compiler-parse-semantic-origin-lookup-build! [storage : i64]) : unit
  (let
    [cursor : i64 compiler-parse-semantic-origin-lookup-cursor.indexed-len]
    [limit : i64 (reader.sp-node-pool-len)]
    [run : i64 compiler-parse-semantic-origin-lookup-cursor.run-count]
    [runs : i64
      (if (= storage 0)
        0
        (compiler-parse-origin-word storage 3))]
    (while (< cursor limit)
      (set! compiler-parse-semantic-origin-lookup-order (+ (* cursor 2) 1))
      (match (reader.sp-node-get cursor)
        [(Int record-key marker marker-span)
          (cond
            [(and
                (compiler-parse-marker? marker "__tl_decl_origin")
                (< (+ cursor 2) limit))
              (match (reader.sp-node-get (+ cursor 1))
                [(Int run-slot run-marker _)
                  (if (compiler-parse-marker?
                    run-marker
                    "__tl_decl_origin_start")
                    (match (reader.sp-node-get (+ cursor 2))
                      [(List _ 0 span)
                        (compiler-parse-semantic-origin-lookup-insert!
                          2
                          record-key
                          run-slot
                          3
                          (token.span-start-line span)
                          (token.span-start-col span)
                          (token.span-end-line span)
                          (token.span-end-col span))]
                      [_ unit])
                    unit)]
                [_ unit])]
            [(or
                (compiler-parse-marker? marker "__tl_decl_origin_alias")
                (compiler-parse-marker? marker "__tl_decl_origin_alias_repeat"))
              ;; One run per record: target start, count, source key and
              ;; source start ride in the marker span.
              (when
                (> (token.span-start-col marker-span) 0)
                (compiler-parse-origin-alias-insert!
                  record-key
                  (token.span-start-line marker-span)
                  (token.span-start-col marker-span)
                  (token.span-end-line marker-span)
                  (token.span-end-col marker-span)
                  (compiler-parse-marker?
                    marker
                    "__tl_decl_origin_alias_repeat")))]
            [else unit])]
        [_ unit])
      (set! cursor (+ cursor 1)))
    (set! compiler-parse-semantic-origin-lookup-cursor.indexed-len limit)
    (unless
      (= storage 0)
      (while (< run runs)
        (when
          (> (compiler-parse-origin-run-word storage run 3) 0)
          ;; A typed entry at boundary N precedes reader row N. Entries at
          ;; one boundary retain directory order; aliases at N are later.
          (set!
            compiler-parse-semantic-origin-lookup-order
            (* (compiler-parse-origin-run-word storage run 4) 2))
          (compiler-parse-semantic-origin-lookup-insert!
            1
            (compiler-parse-origin-run-word storage run 0)
            (compiler-parse-origin-run-word storage run 1)
            1
            run
            (compiler-parse-origin-run-word storage run 3)
            0
            0))
        (+= run 1))
      (set! compiler-parse-semantic-origin-lookup-cursor.run-count run)
      (set!
        compiler-parse-semantic-origin-lookup-cursor.run-serial
        (if (= run 0)
          0
          (compiler-parse-origin-run-word storage (- run 1) 5))))))

(define (compiler-parse-semantic-origin-lookup-direct
  [domain : i64]
  [key : i64]
  [slot : i64]) : CompilerParseSemanticOriginLookupSlot
  (let
    [capacity : i64 (array-length compiler-parse-semantic-origin-lookup-slots)]
    [cursor : i64
      (if (> capacity 0)
        (compiler-parse-semantic-origin-lookup-hash domain key slot capacity)
        0)]
    [fallback : CompilerParseSemanticOriginLookupSlot
      (CompilerParseSemanticOriginLookupSlot 0 0 0 0 0 0 0 0 0 0)]
    (if (< capacity 1)
      fallback
      (begin
        (for [probes (iterator.range 0 capacity)]
          (let
            [entry : CompilerParseSemanticOriginLookupSlot
              (array-ref compiler-parse-semantic-origin-lookup-slots cursor)]
            (if (!=
              entry.generation
              compiler-parse-semantic-origin-lookup-generation)
              (return fallback)
              (if (and
                (= entry.domain domain)
                (= entry.key key)
                (= entry.slot slot))
                (return entry)
                (set! cursor (bit-and (+ cursor 1) (- capacity 1)))))))
        fallback))))

;; The latest record for SLOT of KEY in DOMAIN: its direct entry, or an alias
;; entry (kind 2) built from the newest covering run when that run came later.
(define (compiler-parse-semantic-origin-lookup
  [domain : i64]
  [key : i64]
  [slot : i64]) : CompilerParseSemanticOriginLookupSlot
  (let
    [direct : CompilerParseSemanticOriginLookupSlot
      (compiler-parse-semantic-origin-lookup-direct domain key slot)]
    [alias-index : i64 (compiler-parse-origin-alias-covering domain key slot)]
    (if (< alias-index 0)
      direct
      (let
        [run : CompilerParseOriginAliasRun
          (array-ref compiler-parse-origin-alias-runs alias-index)]
        (if (and (!= direct.kind 0) (> direct.order run.order))
          direct
          (CompilerParseSemanticOriginLookupSlot
            compiler-parse-semantic-origin-lookup-generation
            domain
            key
            slot
            2
            0
            0
            run.source-key
            (if run.repeat
              run.source-start
              (+ run.source-start (- slot run.target-start)))
            run.order))))))

;; Declaration origins are cold records in the transient spanned-node pool.
;; A run is marker(key), marker(start slot), then one Nil(span) per slot.
(define (compiler-parse-decl-origin-span-key-slot-depth
  [key : i64]
  [target : i64]) : CompilerParseMaybeDeclSpan
  (for [depth (iterator.range 0 64)]
    (compiler-parse-semantic-origin-lookup-prepare! 0)
    (let
      [entry : CompilerParseSemanticOriginLookupSlot
        (compiler-parse-semantic-origin-lookup 2 key target)]
      (cond
        [(= entry.kind 3)
          (return
            (Some
              (ast-source-span-from-source-span
                (token.SourceSpan
                  entry.run-start
                  entry.run-count
                  entry.source-key
                  entry.source-slot))))]
        [(= entry.kind 2)
          (set! key entry.source-key)
          (set! target entry.source-slot)]
        [else (break)])))
  None)

(define (compiler-parse-decl-origin-span-key-slot [key : i64] [target : i64]) : CompilerParseMaybeDeclSpan
  (compiler-parse-decl-origin-span-key-slot-depth key target))

(define (compiler-parse-decl-origin-span
  [decls : (& decls ast.AstDeclList)]
  [slot : i64]) : CompilerParseMaybeDeclSpan
  (compiler-parse-decl-origin-span-key-slot
    (compiler-parse-decl-list-storage-key decls)
    (+ decls.offset slot)))

;; The span of the first source-span wrapper reached from EXPR-ID through
;; unary, annotation, cast and borrow nodes. A wrapper's own span is its
;; sidecar view (an outer wrapper keeps its span as a ReSpan).
(define (compiler-parse-expr-maybe-span
  [pool : (& pool ast.AstExprNodePoolState)]
  [expr-id : i64]) : CompilerParseMaybeDeclSpan
  (match (ast.ast-expr-segment-bases-get pool.segment-bases expr-id)
    [(Spanned _ _)
      (match (ast.ast-expr-node-pool-state-view-span pool expr-id)
        [(Some span) (Some span)]
        [(No) None])]
    [(or (Unary _ inner) (Ann inner _) (Cast inner _) (Borrow _ _ inner))
      (compiler-parse-expr-maybe-span pool inner)]
    [_ None]))

;; Definitions and tests record no declaration origin
;; (`compiler-parse-decl-origin-needs-record?`): a definition is located by
;; its value or body and a test by its own span.
(define (compiler-parse-decl-body-span-in-pool
  [pool : (& pool ast.AstExprNodePoolState)]
  [decl : (& ast.AstDecl)]) : CompilerParseMaybeDeclSpan
  (match decl
    [(or (Def _ _ _ body) (DefFn _ _ _ _ body _) (DefMacro _ _ _ _ body))
      (compiler-parse-expr-maybe-span pool body)]
    [(Test _ _ _ span) (Some span)]
    [(Unsafe inner-box)
      (compiler-parse-decl-body-span-in-pool pool (& (deref inner-box)))]
    [_ None]))

(define (compiler-parse-decl-body-span [decl : (& ast.AstDecl)]) : CompilerParseMaybeDeclSpan
  (compiler-parse-decl-body-span-in-pool
    (& (ast.ast-node-pool-state-capture))
    decl))

;; The source span of declaration SLOT of DECLS: its recorded origin, or the
;; body span of a declaration that records none.
(define (compiler-parse-decl-span
  [pool : (& pool ast.AstExprNodePoolState)]
  [decls : (& decls ast.AstDeclList)]
  [slot : i64]) : CompilerParseMaybeDeclSpan
  (match (compiler-parse-decl-origin-span decls slot)
    [(Some span) (Some span)]
    [(None)
      (compiler-parse-decl-body-span-in-pool
        pool
        (& (array-ref decls.slots (+ decls.offset slot))))]))

(define (compiler-parse-decl-origin-register-key-maybe!
  [key : i64]
  [slot : i64]
  [origin : CompilerParseMaybeDeclSpan]) : unit
  (match origin
    [(Some span)
      (let
        [marker-span : token.SourceSpan
          (compiler-parse-token-span-from-ast-span span)]
        (reader.sp-node-push
          (Int key (compiler-parse-marker "__tl_decl_origin") marker-span))
        (reader.sp-node-push
          (Int
            slot
            (compiler-parse-marker "__tl_decl_origin_start")
            marker-span))
        (reader.sp-node-push (reader.spanned-sexpr-empty marker-span))
        unit)]
    [(None) unit]))

(define (compiler-parse-decl-origin-register-maybe!
  [decls : (& decls ast.AstDeclList)]
  [slot : i64]
  [origin : CompilerParseMaybeDeclSpan]) : unit
  (compiler-parse-decl-origin-register-key-maybe!
    (compiler-parse-decl-list-storage-key decls)
    (+ decls.offset slot)
    origin))

(define (compiler-parse-decl-origin-register-alias-record!
  [decls : (& decls ast.AstDeclList)]
  [decl-slot : i64]
  [count : i64]
  [source-key : i64]
  [source-slot : i64]
  [repeat : bool]) : unit
  (if (<= count 0)
    unit
    (begin
      (reader.sp-node-push
        (Int
          (compiler-parse-decl-list-storage-key decls)
          (if repeat
            (compiler-parse-marker "__tl_decl_origin_alias_repeat")
            (compiler-parse-marker "__tl_decl_origin_alias"))
          (token.SourceSpan
            (+ decls.offset decl-slot)
            count
            source-key
            source-slot)))
      unit)))

(define (compiler-parse-decl-origin-register-list-aliases!
  [decls : (& decls ast.AstDeclList)]
  [decl-slot : i64]
  [source : (& ast.AstDeclList)]) : unit
  (compiler-parse-decl-origin-register-alias-record!
    decls
    decl-slot
    (ast.ast-decl-list-len source)
    (compiler-parse-decl-list-storage-key source)
    source.offset
    false))

(defstruct CompilerParseDeclOriginAlias
  (target-start i64)
  (count i64)
  (source-key i64)
  (source-slot i64))

(defstruct CompilerParseDeclOriginAliasVec
  (items (__tl_dyn-array CompilerParseDeclOriginAlias))
  (len i64))

(define (compiler-parse-decl-origin-alias-vec-with-capacity [capacity : i64]) : CompilerParseDeclOriginAliasVec
  (let
    [cap : i64
      (if (< capacity 1)
        1
        capacity)]
    (CompilerParseDeclOriginAliasVec
      (__tl_make-array CompilerParseDeclOriginAlias cap)
      0)))

(define (compiler-parse-decl-origin-alias-vec-grow!
  [aliases : (&mut aliases CompilerParseDeclOriginAliasVec)]) : unit
  (let
    [old-items : (__tl_dyn-array CompilerParseDeclOriginAlias) aliases.items]
    [len : i64 aliases.len]
    [next-items : (__tl_dyn-array CompilerParseDeclOriginAlias)
      (__tl_make-array
        CompilerParseDeclOriginAlias
        (* (array-length old-items) 2))]
    (for [index (iterator.range 0 len)]
      (let
        [item : CompilerParseDeclOriginAlias (array-ref old-items index)]
        (set!
          (array-ref next-items index)
          (CompilerParseDeclOriginAlias
            item.target-start
            item.count
            item.source-key
            item.source-slot))))
    (set! aliases.items next-items)))

(define (compiler-parse-decl-origin-alias-vec-extend-last?
  [aliases : (&mut aliases CompilerParseDeclOriginAliasVec)]
  [target-start : i64]
  [count : i64]
  [source-key : i64]
  [source-slot : i64]
  [repeat : bool]) : bool
  (if (or repeat (<= aliases.len 0))
    false
    (let
      [index : i64 (- aliases.len 1)]
      [last : CompilerParseDeclOriginAlias (array-ref aliases.items index)]
      (if (and
        (>= last.source-slot 0)
        (= last.source-key source-key)
        (= (+ last.target-start last.count) target-start)
        (= (+ last.source-slot last.count) source-slot))
        (begin
          (set!
            (array-ref aliases.items index)
            (CompilerParseDeclOriginAlias
              last.target-start
              (+ last.count count)
              last.source-key
              last.source-slot))
          true)
        false))))

(define (compiler-parse-decl-origin-alias-vec-push-key-slot!
  [aliases : (&mut aliases CompilerParseDeclOriginAliasVec)]
  [target-start : i64]
  [count : i64]
  [source-key : i64]
  [source-slot : i64]
  [source-decl : (& ast.AstDecl)]
  [repeat : bool]) : unit
  (if (and
    (> count 0)
    (or
      (compiler-parse-decl-origin-needs-record? source-decl)
      ;; A normal alias may carry a semantic sidecar even when this declaration
      ;; kind has no declaration-span record. Register it conservatively: runs
      ;; are queried lazily, contiguous aliases coalesce below, and this avoids
      ;; an O(declarations^2) pool scan while constructing compiler programs.
      (not repeat)))
    (unless
      (compiler-parse-decl-origin-alias-vec-extend-last?
        aliases
        target-start
        count
        source-key
        source-slot
        repeat)
      (if (>= aliases.len (array-length aliases.items))
        (compiler-parse-decl-origin-alias-vec-grow! aliases)
        unit)
      (let
        [index : i64 aliases.len]
        (set!
          (array-ref aliases.items index)
          (CompilerParseDeclOriginAlias
            target-start
            count
            source-key
            (if repeat
              (- (- 0 source-slot) 1)
              source-slot)))
        (set! aliases.len (+ index 1))))
    unit))

(define (compiler-parse-decl-origin-alias-vec-register!
  [decls : (& decls ast.AstDeclList)]
  [aliases : (& aliases CompilerParseDeclOriginAliasVec)]) : unit
  (for [index (iterator.range 0 aliases.len)]
    (let
      [alias : CompilerParseDeclOriginAlias (array-ref aliases.items index)]
      (compiler-parse-decl-origin-register-alias-record!
        decls
        alias.target-start
        alias.count
        alias.source-key
        (if (< alias.source-slot 0)
          (- (- 0 alias.source-slot) 1)
          alias.source-slot)
        (< alias.source-slot 0)))))

;; Semantic occurrence runs are direct records keyed by declaration storage and
;; slot. A normal declaration-origin alias preserves the run; a repeat alias is
;; intentionally ignored because it represents a one-to-many generated rewrite
;; whose new declarations have no independent editable source occurrences.
(define (compiler-parse-semantic-origin-run-key-slot-in-state
  [control : i64]
  [key : i64]
  [target : i64]) : CompilerParseMaybeSemanticOriginRun
  (let
    [storage : i64 (compiler-parse-origin-storage control)]
    (compiler-parse-semantic-origin-lookup-prepare! storage)
    (for [depth (iterator.range 0 64)]
      (let
        [entry : CompilerParseSemanticOriginLookupSlot
          (compiler-parse-semantic-origin-lookup 1 key target)]
        (cond
          [(= entry.kind 1)
            (return
              (Some
                (CompilerParseSemanticOriginRun
                  storage
                  (compiler-parse-origin-word storage 1)
                  entry.run-start
                  (compiler-parse-origin-run-word storage entry.run-start 5)
                  (compiler-parse-origin-run-word storage entry.run-start 2)
                  entry.run-count)))]
          [(= entry.kind 2)
            (set! key entry.source-key)
            (set! target entry.source-slot)]
          [else (break)])))
    None))

;; Serial standalone adapters. Production consumers pass the parser capability
;; from their cfgs or checked context and returned runs retain that same owner.
(define (compiler-parse-semantic-origin-run-in-state
  [control : i64]
  [decls : (& decls ast.AstDeclList)]
  [slot : i64]) : CompilerParseMaybeSemanticOriginRun
  (compiler-parse-semantic-origin-run-key-slot-in-state
    control
    (compiler-parse-decl-list-storage-key decls)
    (+ decls.offset slot)))

(define (compiler-parse-semantic-origin-run
  [decls : (& decls ast.AstDeclList)]
  [slot : i64]) : CompilerParseMaybeSemanticOriginRun
  (compiler-parse-semantic-origin-run-in-state
    (compiler-parse-control-from-cfg (sym_i64_env.sym-i64-empty))
    decls
    slot))

(define (compiler-parse-semantic-origin-run-len
  [run : (& run CompilerParseSemanticOriginRun)]) : i64
  (if (compiler-parse-semantic-origin-run-valid? run)
    run.count
    0))

(define (compiler-parse-semantic-origin-fallback) : CompilerParseSemanticOrigin
  (CompilerParseSemanticOrigin
    (TypeName)
    cbi.compiler-builtin-id-fix-empty
    (ast.ast-decl-span-fallback)
    -1))

(define (compiler-parse-semantic-origin-run-valid?
  [run : (& run CompilerParseSemanticOriginRun)]) : bool
  (and
    (= run.generation (compiler-parse-origin-word run.storage 1))
    (or
      (!=
        (compiler-parse-raw-i64-ref
          (compiler-parse-origin-word run.storage 12)
          3)
        0)
      (=
        (compiler-parse-origin-word run.storage 14)
        (reader.sp-node-pool-reset-generation-value)))
    (=
      (compiler-parse-origin-word run.storage 13)
      (compiler-parse-state-owner-generation
        (compiler-parse-origin-word run.storage 12)))
    (=
      (compiler-parse-origin-word run.storage 15)
      (compiler-parse-state-owner-table-id
        (compiler-parse-origin-word run.storage 12)))
    (>= run.record 0)
    (< run.record (compiler-parse-origin-word run.storage 3))
    (= run.serial (compiler-parse-origin-run-word run.storage run.record 5))))

(define (compiler-parse-semantic-origin-run-get
  [run : (& run CompilerParseSemanticOriginRun)]
  [index : i64]
  [fallback : CompilerParseSemanticOrigin]) : CompilerParseSemanticOrigin
  (if (and
    (>= index 0)
    (< index run.count)
    (compiler-parse-semantic-origin-run-valid? run))
    (let
      [position : i64 (+ run.start index)]
      [base : i64 (compiler-parse-origin-segment run.storage 6 position)]
      [offset : i64 (bit-and position 1023)]
      [kind : i64
        (cast
          (unsafe
            (ptr-read (ptr-offset (int->ptr base : (Ptr u8)) (+ 16384 offset))))
          : i64)]
      [coordinates : i64 (compiler-parse-raw-i64-ref base (+ 1024 offset))]
      [span : ast.AstSourceSpan
        (if (= (bit-and kind 128) 0)
          (ast.ast-source-span-unpack coordinates)
          (unsafe
            (ptr-read
              (ptr-offset
                (int->ptr
                  (compiler-parse-origin-segment run.storage 10 coordinates)
                  : (Ptr ast.AstSourceSpan))
                (bit-and coordinates 1023)))))]
      (CompilerParseSemanticOrigin
        (compiler-parse-semantic-origin-kind-from-tag (bit-and kind 127))
        (compiler-parse-raw-i64-ref base offset)
        span
        index))
    fallback))

;; Aggregate member origins reuse the transient spanned-node pool instead of
;; widening hot AST nodes. After each top-level form, only marker + span records
;; are compacted below the next form's pool mark; lookup is error-path-only.
(define (compiler-parse-member-origin-span
  [key : i64]
  [member-index : i64]
  [fallback : ast.AstSourceSpan]) : ast.AstSourceSpan
  (let
    [cursor : i64 0]
    [limit : i64 (reader.sp-node-pool-len)]
    [result : ast.AstSourceSpan fallback]
    (while (< cursor limit)
      (match (reader.sp-node-get cursor)
        [(Int record-key marker marker-span)
          (if (and
            (= record-key key)
            (compiler-parse-marker? marker "__tl_member_origin"))
            (let
              [record-index : i64 (+ cursor 1)]
              [record-offset : i64 0]
              [done : bool false]
              ;; The marker span is the aggregate name and remains a
              ;; useful fallback if a later transform appends a member.
              (set! result (ast-source-span-from-source-span marker-span))
              (while (and (not done) (< record-index limit))
                (match (reader.sp-node-get record-index)
                  [(List _ 0 span)
                    (if (= record-offset member-index)
                      (begin
                        (set! result (ast-source-span-from-source-span span))
                        (set! done true))
                      (begin
                        (+= record-index 1)
                        (+= record-offset 1)))]
                  [_ (set! done true)])))
            unit)]
        [_ unit])
      (set! cursor (+ cursor 1)))
    result))

(define (compiler-parse-field-def-list-span-get
  [fields : (& fields ast.AstFieldDefList)]
  [index : i64]
  [fallback : ast.AstSourceSpan]) : ast.AstSourceSpan
  (compiler-parse-member-origin-span
    (unsafe
      (cast
        (ptr->int (ptr-cast (__tl_array-data fields.slots) : (Ptr u8)))
        : i64))
    index
    fallback))

(define (compiler-parse-variant-def-list-span-get
  [variants : (& variants ast.AstVariantDefList)]
  [index : i64]
  [fallback : ast.AstSourceSpan]) : ast.AstSourceSpan
  (compiler-parse-member-origin-span
    (unsafe
      (cast
        (ptr->int (ptr-cast (__tl_array-data variants.slots) : (Ptr u8)))
        : i64))
    index
    fallback))

(define (compiler-parse-member-records-compact!
  [storage : i64]
  [mark : i64]
  [records-start : i64]) : unit
  (let
    [write-index : i64 mark]
    [end : i64 (reader.sp-node-pool-len)]
    (for [read-index (iterator.range records-start end)]
      (reader.sp-node-pool-fill! write-index (reader.sp-node-get read-index))
      (+= write-index 1))
    (reader.sp-node-pool-truncate! write-index)
    (let
      [record : i64 (- (compiler-parse-origin-word storage 3) 1)]
      (while (and
        (>= record 0)
        (>= (compiler-parse-origin-run-word storage record 4) mark))
        (let
          [boundary : i64 (compiler-parse-origin-run-word storage record 4)]
          (compiler-parse-origin-run-word-set!
            storage
            record
            4
            (if (< boundary records-start)
              mark
              (- boundary (- records-start mark)))))
        (-= record 1)))
    (compiler-parse-semantic-origin-lookup-cache-reset!)))

(defenum ResultAstType
  (Ok ast.AstType)
  (Err String))

(defenum ResultAstReduceOp
  (Ok ast.AstReduceOp)
  (Err String))

(defstruct ParseAstSpmdTypedRangeBinding
  (name i64)
  (ty ast.AstType)
  (start reader.SpannedSexpr)
  (end reader.SpannedSexpr))

(defenum ResultParseAstSpmdTypedRangeBinding
  (Ok ParseAstSpmdTypedRangeBinding)
  (Err String))

(defstruct ParseAstSpmdStateBinding
  (name i64)
  (ty ast.AstType)
  (init reader.SpannedSexpr))

(defenum ResultParseAstSpmdStateBinding
  (Ok ParseAstSpmdStateBinding)
  (Err String))

(defstruct ParseAstSpmdTypedBinding
  (name i64)
  (ty ast.AstType))

(defenum ResultParseAstSpmdTypedBinding
  (Ok ParseAstSpmdTypedBinding)
  (Err String))

(defenum ResultAstFuncTypeParts
  (Ok ast.AstTypeList ast.AstType)
  (Err String))

(defenum ResultAstTypeList
  (Ok ast.AstTypeList)
  (Err String))

(defenum ResultAstTypeListBuild
  (Ok)
  (Err String))

(defenum ResultAstLifetimeList
  (Ok ast.AstLifetimeList)
  (Err String))

(defenum ResultAstLifetimeListBuild
  (Ok)
  (Err String))

(defenum ResultAstParam
  (Ok ast.AstParam)
  (Err String))

(defenum ResultAstParamList
  (Ok ast.AstParamList)
  (Err String))

(defenum ResultAstParamListBuild
  (Ok)
  (Err String))

(defenum ResultAstMacroParam
  (Ok ast.AstMacroParam)
  (Err String))

(defenum ResultAstMacroTypeKindList
  (Ok ast.AstMacroTypeKindList)
  (Err String))

(defenum ResultAstMacroTypeKindCount
  (Ok i64)
  (Err String))

(defenum ResultAstMacroParamList
  (Ok ast.AstMacroParamList)
  (Err String))

(defenum ResultAstMacroParamListBuild
  (Ok)
  (Err String))

(defenum ResultAstFieldDefList
  (Ok ast.AstFieldDefList)
  (Err String))

(defenum ResultAstFieldCleanup
  (Ok ast.AstFieldCleanup)
  (Err String))

(defenum ResultAstStructRepr
  (Ok ast.AstStructRepr)
  (Err String))

(defenum ResultAstDeclaredAlign
  (Ok i64)
  (Err String))

;; A parsed field and its declared `(:align N)` value (0 when absent).
(defenum ResultAstFieldParts
  (Ok ast.AstFieldDef i64)
  (Err String))

(defenum ResultAstStructCleanup
  (Ok ast.AstStructCleanup)
  (Err String))

(defenum ResultAstEnumCleanup
  (Ok ast.AstEnumCleanup)
  (Err String))

(defenum ResultAstVariantPayloadCleanup
  (Ok ast.AstVariantPayloadCleanup)
  (Err String))

(defenum ResultAstVariantPayloadParts
  (Ok ast.AstTypeList ast.AstVariantPayloadCleanupList)
  (Err String))

(defenum ResultAstStructDefParts
  (Ok
    ast.AstLifetimeList
    ast.AstStructRepr
    ast.AstStructCleanup
    i64
    ast.AstFieldDefList)
  (Err String))

(defenum ResultAstEnumDefParts
  (Ok ast.AstLifetimeList ast.AstEnumCleanup i64 ast.AstVariantDefList)
  (Err String))

(defenum ResultAstExternAbi
  (Ok ast.AstExternAbi)
  (Err String))

(defenum ResultAstExternSymbol
  (Ok String ci.InternId)
  (Err String))

(defenum ResultAstFnExport
  (Ok ast.AstFnExport)
  (Err String))

(defenum ResultAstSpmdParamClassList
  (Ok ast.AstSpmdParamClassList)
  (Err String))

(defenum ResultAstSpmdResultClass
  (Ok ast.AstSpmdResultClass)
  (Err String))

(defenum ResultAstSpmdIndexParam
  (Ok i64)
  (Err String))

(defenum ResultAstSpmdSpecialization
  (Ok ast.AstSpmdSpecialization)
  (Err String))

(defenum ResultAstSpmdCallable
  (Ok ast.AstSpmdCallable)
  (Err String))

(defstruct AstSpmdSpecializationParseState
  (lanes i64)
  (args ast.AstSpmdParamClassList)
  (result ast.AstSpmdResultClass)
  (index-param i64)
  (seen-lanes bool)
  (seen-args bool)
  (seen-result bool)
  (seen-index-param bool))

(defenum ResultAstSpmdSpecializationParseState
  (Ok AstSpmdSpecializationParseState)
  (Err String))

(defenum ResultAstExternParts
  (Ok ast.AstExternAbi ci.InternId bool ast.AstType)
  (Err String))

(defenum AstExternHeadItem
  (Param ast.AstType)
  (VarargsOpen)
  (VarargsTyped ast.AstType))

(defenum ResultAstExternHeadItem
  (Ok AstExternHeadItem)
  (Err String))

(defenum ResultAstExternHeader
  (Ok i64 ast.AstTypeList ast.AstExternAbi)
  (Err String))

(defenum ResultAstVariantDef
  (Ok ast.AstVariantDef)
  (Err String))

(defenum ResultAstVariantDefList
  (Ok ast.AstVariantDefList)
  (Err String))

(defenum ResultAstDispatchIsa
  (Ok ast.AstDispatchIsa)
  (Err String))

(defenum ResultAstDispatchVariant
  (Ok ast.AstDispatchVariant)
  (Err String))

(defenum ResultAstDispatchVariantList
  (Ok ast.AstDispatchVariantList)
  (Err String))

(defenum ResultAstDispatchVariantListBuild
  (Ok)
  (Err String))

(defenum ResultAstPattern
  (Ok ast.AstPattern)
  (Err String))

(defenum ResultAstPatternList
  (Ok ast.AstPatternList)
  (Err String))

(defenum ResultAstPatternListBuild
  (Ok)
  (Err String))

(defenum ResultAstLetBinding
  (Ok ast.AstLetBinding)
  (Err String))

(defenum ResultAstResourceBinding
  (Ok ast.AstResourceBinding)
  (Err String))

(defenum ResultAstResourceBindingList
  (Ok ast.AstResourceBindingList)
  (Err String))

(defenum ResultAstResourceBindingListBuild
  (Ok)
  (Err String))

(defenum ResultAstLetParts
  (Ok ast.AstLetBindingList i64)
  (Err String))

(defenum ResultAstMatchArm
  (Ok ast.AstMatchArm)
  (Err String))

(defenum ResultAstMatchArmList
  (Ok ast.AstMatchArmList)
  (Err String))

(defenum ResultAstMatchArmListBuild
  (Ok)
  (Err String))

(defenum ResultAstExpr
  (Ok i64)
  (Err String))

(defstruct AstExprPair
  (first i64)
  (second i64))

(defenum ResultAstExprPair
  (Ok AstExprPair)
  (Err String))

(defenum ResultAstExprList
  (Ok ast.AstExprList)
  (Err String))

(defenum ResultAstExprListBuild
  (Ok)
  (Err String))

(defenum ResultAstDecl
  (Ok ast.AstDecl)
  (Err String))

(defenum ResultAstTestMetadataForms
  (Ok ast.AstTestMetadata reader.SpannedSexpr)
  (Err String))

(defenum ResultAstMaybeDecl
  (NoDecl)
  (SomeDecl ast.AstDecl)
  (Decls ast.AstDeclList)
  (Err String))

(defenum ResultAstDeclList
  (Ok ast.AstDeclList)
  (Err String))

(defenum ResultParseAstDeclVec
  (Ok)
  (Err String))

(defenum ResultParseAstDeclVecDiagnostic
  (Ok)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultAstMaybeExpr
  (NoExpr)
  (SomeExpr i64)
  (Err String))

(defenum ResultCompilerCfg
  (Ok bool)
  (Err String))

(defenum ResultAstProgram
  (Ok ast.AstProgram)
  (Err String))

(defenum AstReplItem
  (AstReplDecl ast.AstDecl)
  (AstReplExpr i64))

;; A parser error travels as an `Err` string, so its raise site states its kind
;; by tagging the message, and the diagnostic built from it takes the kind's
;; code; the wording never decides it. A message without a kind is `E0100`.
;; The tag stays inside the parser and its diagnostics: every entry point that
;; hands an error to other code as text removes it.
(define (parse-kind-message [kind : cdiag.CompilerParseKind] [message : String]) : String
  (cdiag.compiler-diagnostic-parse-tagged kind message))

;; A REPL parse error is a parse-coded diagnostic located in the input, with an
;; empty path the REPL names.
(defenum ResultAstReplItem
  (Ok AstReplItem)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultAstDeclListDiagnostic
  (Ok ast.AstDeclList)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultAstProgramDiagnostic
  (Ok ast.AstProgram)
  (Err (Box cdiag.CompilerDiagnostic)))

;; Recovery is explicit: Parsed may carry a partial program together with one
;; or more syntax diagnostics, while Fatal means lexing failed or the root
;; exhausted its diagnostic budget. Callers must not treat Parsed as successful unless the
;; diagnostic list is empty.
(defenum ResultAstProgramRecovery
  (Parsed ast.AstProgram (Box cdiag.CompilerDiagnosticList))
  (Fatal (Box cdiag.CompilerDiagnosticList)))

;; Mutable parser data belongs to one compiler driver. The fixed dispatch
;; arrays avoid arena-lifetime coupling in a state that survives individual
;; file parses; the cached immutable environment is rebuilt when its owning
;; intern table resets. Standalone parser helpers use the default state below
;; as a compatibility adapter, while production drivers attach their state to
;; cfgs with compiler-parse-state-cfgs.
(defstruct CompilerParseState
  (control (__tl_dyn-array i64))
  (dispatch-index-keys (__tl_dyn-array i64))
  (dispatch-index-tags (__tl_dyn-array i64))
  (dispatch-cache (__tl_dyn-array sym_i64_env.SymI64Env))
  (intern-owner (__tl_dyn-array ci.InternCompatState))
  (semantic-origins (__tl_dyn-array i64)))

(defstruct ParseAstDeclVec
  (slots (__tl_dyn-array ast.AstDecl))
  (spans (__tl_dyn-array ast.AstSourceSpan))
  (semantic-origins ParseSemanticOriginVec)
  (origin-storage i64)
  (len i64))

;; Nested modules finish before their parent. Keep their collectors and scratch
;; boxes until the entire diagnostic parse succeeds, then commit in that order.
(defstruct ParsePendingModule
  (items ParseAstDeclVec)
  (body (MutPtr ast.AstDeclList)))

(import (vector.vector ParsePendingModule core) as pending_modules)

(defenum ParseModuleLists
  (Current)
  (Pending (__tl_dyn-array pending_modules.Vec)))

;; Kept inline in each parser entry frame so spanned-node arena rewinds cannot
;; invalidate the diagnostic span and dispatch-control fast path.
(defstruct CompilerParseInvocationFrame
  (has-error i64)
  (start-line i64)
  (start-col i64)
  (end-line i64)
  (end-col i64)
  (control i64)
  (modules ParseModuleLists))

(define compiler-parse-state-control-keys-addr : i64
  0)
(define compiler-parse-state-control-tags-addr : i64
  1)
(define compiler-parse-state-control-cache-addr : i64
  2)
(define compiler-parse-state-control-owner-addr : i64
  3)
(define compiler-parse-state-control-cache-generation : i64
  4)
(define compiler-parse-state-control-cache-table-id : i64
  5)
(define compiler-parse-state-control-marker-id : i64
  6)
(define compiler-parse-state-control-ready : i64
  7)
(define compiler-parse-state-control-binding-origins : i64
  9)
(define compiler-parse-state-marker-id : i64
  -2)
(define compiler-parse-invocation-marker-id : i64
  -3)
(define compiler-parse-invocation-control-marker-id : i64
  -4)
(define compiler-parse-invocation-control-slot : i64
  5)

(defmacro (compiler-parse-array-data-addr [items : Expr]) : Expr
  `(cast
    (unsafe
      (ptr->int (ptr-cast (__tl_array-data ,items) : (Ptr u8))))
    : i64))

(define (compiler-parse-state-new-from-owner
  [owner : (__tl_dyn-array ci.InternCompatState)]) : CompilerParseState
  (let
    [control : (__tl_dyn-array i64) (__tl_make-array i64 10)]
    [origins : (__tl_dyn-array i64) (__tl_make-array i64 16)]
    [keys : (__tl_dyn-array i64) (__tl_make-array i64 512)]
    [tags : (__tl_dyn-array i64) (__tl_make-array i64 512)]
    [cache : (__tl_dyn-array sym_i64_env.SymI64Env)
      (__tl_make-array sym_i64_env.SymI64Env 1)]
    (set! (array-ref cache 0) (sym_i64_env.sym-i64-empty))
    (set!
      (array-ref control compiler-parse-state-control-keys-addr)
      (compiler-parse-array-data-addr keys))
    (set!
      (array-ref control compiler-parse-state-control-tags-addr)
      (compiler-parse-array-data-addr tags))
    (set!
      (array-ref control compiler-parse-state-control-cache-addr)
      (compiler-parse-array-data-addr cache))
    (set!
      (array-ref control compiler-parse-state-control-owner-addr)
      (if (= (array-length owner) 0)
        0
        (compiler-parse-array-data-addr owner)))
    (set! (array-ref control compiler-parse-state-control-cache-generation) -1)
    (set! (array-ref control compiler-parse-state-control-cache-table-id) -1)
    (set! (array-ref control compiler-parse-state-control-marker-id) -1)
    (set! (array-ref control compiler-parse-state-control-ready) 0)
    (set! (array-ref control compiler-parse-state-control-binding-origins) 0)
    (set! (array-ref control 8) (compiler-parse-array-data-addr origins))
    (set! (array-ref origins 12) (compiler-parse-array-data-addr control))
    (set! (array-ref origins 13) -1)
    (CompilerParseState control keys tags cache owner origins)))

(define (compiler-parse-state-new) : CompilerParseState
  (compiler-parse-state-new-from-owner (__tl_make-array ci.InternCompatState 0)))

;; Binding tokens are requested by the checked semantic-facts consumer. The
;; ordinary parser stores no extra token occurrences for this option.
(define (compiler-parse-state-set-binding-origins!
  [state : (&mut state CompilerParseState)]
  [enabled : bool]) : unit
  (set!
    (array-ref state.control compiler-parse-state-control-binding-origins)
    (if enabled
      1
      0)))

(define (compiler-parse-binding-origins-enabled
  [dispatch : sym_i64_env.SymI64Env]) : bool
  (let
    [invocation : i64 (compiler-parse-dispatch-invocation-control dispatch)]
    [control : i64
      (if (!= invocation 0)
        invocation
        (compiler-parse-dispatch-indexed-control dispatch))]
    (and
      (!= control 0)
      (!=
        (compiler-parse-raw-i64-ref
          control
          compiler-parse-state-control-binding-origins)
        0))))

;; The parse control option is sampled when a capture scope begins and is
;; saved/restored with that scope. Disabled binding hooks never inspect tokens
;; or construct dispatch views.
(defmacro (compiler-parse-semantic-token-origin!
  [_dispatch : Expr]
  [node : Expr]
  [kind : Expr]) : Expr
  `(when
    compiler-parse-semantic-binding-origin-capture-active
    (compiler-parse-semantic-token-origin-active! ,node ,kind)))

(define (compiler-parse-semantic-token-origin-active!
  [node : reader.SpannedSexpr]
  [kind : CompilerParseSemanticOriginKind]) : unit
  (match (reader.spanned-sexpr-view node)
    [(Sym name span)
      (compiler-parse-semantic-origin-push!
        kind
        (ci.intern-syntax-id-value name)
        span)]
    [_ unit]))

(define (compiler-parse-state-new-with-intern-state
  [intern-state : ci.InternCompatState]) : CompilerParseState
  (let
    [owner : (__tl_dyn-array ci.InternCompatState)
      (__tl_make-array ci.InternCompatState 1)]
    (set! (array-ref owner 0) intern-state)
    (compiler-parse-state-new-from-owner owner)))

(define (compiler-parse-state-control-addr [state : (& CompilerParseState)]) : i64
  (compiler-parse-array-data-addr state.control))

(define (compiler-parse-raw-i64-ref [address : i64] [index : i64]) : i64
  (unsafe
    (ptr-read (ptr-offset (int->ptr address : (Ptr i64)) index))))

(define (compiler-parse-raw-i64-set!
  [address : i64]
  [index : i64]
  [value : i64]) : unit
  (unsafe
    (ptr-write! (ptr-offset (int->ptr address : (MutPtr i64)) index) value)))

(define (compiler-parse-state-owner [control : i64]) : ci.InternCompatState
  (unsafe
    (ptr-read
      (int->ptr
        (compiler-parse-raw-i64-ref
          control
          compiler-parse-state-control-owner-addr)
        : (Ptr ci.InternCompatState)))))

(define (compiler-parse-state-owner-generation [control : i64]) : i64
  (if (=
    (compiler-parse-raw-i64-ref control compiler-parse-state-control-owner-addr)
    0)
    (ci.intern-generation)
    (let
      [owner : ci.InternCompatState (compiler-parse-state-owner control)]
      (ci.intern-compat-state-generation owner))))

(define (compiler-parse-state-owner-table-id [control : i64]) : i64
  (if (=
    (compiler-parse-raw-i64-ref control compiler-parse-state-control-owner-addr)
    0)
    (ci.intern-active-table-id)
    (let
      [owner : ci.InternCompatState (compiler-parse-state-owner control)]
      (ci.intern-compat-state-table-id owner))))

(define (compiler-parse-state-owner-persistent-arena [control : i64]) : i64
  (if (=
    (compiler-parse-raw-i64-ref control compiler-parse-state-control-owner-addr)
    0)
    (ci.intern-persistent-arena-handle)
    (let
      [owner : ci.InternCompatState (compiler-parse-state-owner control)]
      (ci.intern-compat-state-persistent-arena owner))))

(define (compiler-parse-env-marker-value
  [dispatch : sym_i64_env.SymI64Env]
  [marker-id : i64]) : i64
  (let
    [cursor : sym_i64_env.SymI64Env dispatch]
    (while true
      (match (sym_i64_env.sym-i64-view cursor)
        [(SymI64ViewNil) (return 0)]
        [(SymI64ViewBind name-id value rest)
          (if (= name-id marker-id)
            (return value)
            (set! cursor rest))]))
    0))

(define (compiler-parse-dispatch-invocation-control
  [dispatch : sym_i64_env.SymI64Env]) : i64
  (match (sym_i64_env.sym-i64-view dispatch)
    [(SymI64ViewBind name-id value _)
      (if (= name-id compiler-parse-invocation-marker-id)
        (compiler-parse-raw-i64-ref
          value
          compiler-parse-invocation-control-slot)
        0)]
    [(SymI64ViewNil) 0]))

(define (compiler-parse-dispatch-intern-state
  [dispatch : sym_i64_env.SymI64Env]) : ci.InternCompatState
  (let
    [invocation-control : i64
      (compiler-parse-dispatch-invocation-control dispatch)]
    [control
      : i64
      ;; Production dispatches carry a one-node invocation frame. Reuse the
      ;; cached control instead of rescanning the full dispatch for
      ;; every source identifier that may contain semantic components.
      (if (not (= invocation-control 0))
        invocation-control
        (compiler-parse-env-marker-value
          dispatch
          compiler-parse-state-marker-id))]
    (if (or
      (= control 0)
      (=
        (compiler-parse-raw-i64-ref
          control
          compiler-parse-state-control-owner-addr)
        0))
      ;; Named compatibility branch for direct serial/test parser dispatches.
      (ci.intern-compat-state-capture-active)
      (compiler-parse-state-owner control))))

(define (compiler-parse-dispatch-syntax-id-text
  [dispatch : sym_i64_env.SymI64Env]
  [id : ci.InternSyntaxId]) : String
  (let
    [intern-state : ci.InternCompatState
      (compiler-parse-dispatch-intern-state dispatch)]
    (ci.intern-compat-state-syntax-id-text intern-state id)))

(define (compiler-parse-dispatch-copy-id-str
  [dispatch : sym_i64_env.SymI64Env]
  [id : ci.InternId]) : String
  (let
    [intern-state : ci.InternCompatState
      (compiler-parse-dispatch-intern-state dispatch)]
    (string.copy (& (ci.intern-compat-state-id-str intern-state id)))))

(define (compiler-parse-cfg-intern-owner-control [cfgs : sym_i64_env.SymI64Env]) : i64
  (let
    [control : i64
      (compiler-parse-env-marker-value cfgs compiler-parse-state-marker-id)]
    (if (and
      (not (= control 0))
      (not
        (=
          (compiler-parse-raw-i64-ref
            control
            compiler-parse-state-control-owner-addr)
          0)))
      control
      0)))

(define (compiler-parse-spanned-result-with-cfg
  [src : (& str)]
  [cfgs : sym_i64_env.SymI64Env]) : lexer.ResultSpannedTokens
  (let
    [control : i64 (compiler-parse-cfg-intern-owner-control cfgs)]
    (if (= control 0)
      ;; Named compatibility branch for direct serial parser callers. Compile
      ;; jobs attach a state owner to cfgs and take the explicit branch below.
      (lexer.spanned-result src)
      (begin
        ;; Until #5754 retires the driver's installed-owner builtin bridge,
        ;; builtin seeding may have advanced the matching active scalar view.
        (compiler-parse-state-owner-capture-active! control)
        (let
          [intern-state : ci.InternCompatState
            (compiler-parse-state-owner control)]
          [result : lexer.ResultSpannedTokens
            (lexer.spanned-result-with-intern-state src (&mut intern-state))]
          ;; Keep that same temporary installed view monotone across files;
          ;; inactive owners do not match and are never published.
          (compiler-parse-state-owner-sync-active! control)
          result)))))

(define (compiler-parse-source-builtins-prepare!) : unit
  ;; The builtin-ID globals still follow the installed intern owner. Driver
  ;; preparation makes this a no-op for production jobs; deleting the bridge
  ;; waits for #5754 to provide the final state-owned builtin handoff.
  (cbi.compiler-builtin-initialize-for-parse!))

(define (compiler-parse-state-cfgs
  [state : (& CompilerParseState)]
  [cfgs : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (sym_i64_env.sym-i64-bind-id
    cfgs
    compiler-parse-state-marker-id
    (compiler-parse-state-control-addr state)))

;; Compatibility state for direct parser helpers and parser-only tests. Driver
;; paths always attach their own state with compiler-parse-state-cfgs.
(define compiler-parse-default-state : (__tl_dyn-array CompilerParseState)
  (__tl_make-array (compiler-parse-state-new)))

(define (compiler-parse-default-state-shared-view) : CompilerParseState
  (unsafe
    (ptr-read
      (ptr-cast
        (__tl_array-data compiler-parse-default-state)
        : (Ptr CompilerParseState)))))

(define (sexpr-colon? [s : reader.SpannedSexpr]) : bool
  (match (reader.sexpr-view s)
    [(Sym name-id)
      (= (ci.intern-syntax-id-value name-id) cbi.compiler-builtin-id-fix-colon)]
    [_ false]))

;; ID-to-text is intentionally a boundary, not a classifier. Production
;; callers are limited to lazy unknown-name diagnostics, prefix/content syntax
;; (`:unknown`, typed `...T`, retired name families), and dotted import paths.
(define (compiler-parse-name-text-with-state
  [intern-state : (& intern-state ci.InternCompatState)]
  [name-id : i64]) : String
  (cond
    [(ci.intern-compat-state-composite-pair-id? intern-state name-id)
      (str_cat.str-cat
        (ci.intern-compat-state-str
          intern-state
          (ci.intern-compat-state-composite-left-id-unchecked
            intern-state
            name-id))
        "/"
        (ci.intern-compat-state-str
          intern-state
          (ci.intern-compat-state-composite-right-id-unchecked
            intern-state
            name-id)))]
    [(ci.intern-compat-state-composite-triple-id? intern-state name-id)
      (str_cat.str-cat
        (ci.intern-compat-state-str
          intern-state
          (ci.intern-compat-state-composite-left-id-unchecked
            intern-state
            name-id))
        "/"
        (ci.intern-compat-state-str
          intern-state
          (ci.intern-compat-state-composite-middle-id-unchecked
            intern-state
            name-id))
        "."
        (ci.intern-compat-state-str
          intern-state
          (ci.intern-compat-state-composite-right-id-unchecked
            intern-state
            name-id)))]
    [else (ci.intern-compat-state-str intern-state name-id)]))

(define (compiler-parse-dispatch-name-text
  [dispatch : sym_i64_env.SymI64Env]
  [name-id : i64]) : String
  (let
    [bound-1 (compiler-parse-dispatch-intern-state dispatch)]
    (compiler-parse-name-text-with-state bound-1 name-id)))

(define (compiler-cfg-empty) : sym_i64_env.SymI64Env
  (cfg_core.compiler-cfg-empty))

(define (compiler-cfg-enable [cfgs : sym_i64_env.SymI64Env] [name : (& str)]) : sym_i64_env.SymI64Env
  (cfg_core.compiler-cfg-enable cfgs name))

(define (compiler-cfg-union [cfgs : sym_i64_env.SymI64Env] [name : (& str)]) : sym_i64_env.SymI64Env
  (cfg_core.compiler-cfg-union cfgs name))

(define (compiler-cfg-merge
  [base : sym_i64_env.SymI64Env]
  [cfgs : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (cfg_core.compiler-cfg-merge base cfgs))

(define (compiler-cfg-enabled?
  [dispatch : sym_i64_env.SymI64Env]
  [name-id : i64]) : bool
  (cfg_core.compiler-cfg-enabled? dispatch name-id))

(define (compiler-cfg-union? [dispatch : sym_i64_env.SymI64Env] [name-id : i64]) : bool
  (cfg_core.compiler-cfg-union? dispatch name-id))

(define (compiler-cfg-predicate-union?
  [dispatch : sym_i64_env.SymI64Env]
  [predicate : reader.SpannedSexpr]) : bool
  (match (reader.spanned-sexpr-view predicate)
    [(Sym name _)
      (compiler-cfg-union? dispatch (ci.intern-syntax-id-value name))]
    [_ false]))

(define (compiler-cfg-eval-list-all
  [dispatch : sym_i64_env.SymI64Env]
  [predicates : (& program (Slice reader.SpannedSexpr))]) : ResultCompilerCfg
  (match predicates
    [(slice) (Ok true)]
    [(slice head & tail)
      (let
        [enabled (try (compiler-cfg-eval dispatch head))]
        (if enabled
          (compiler-cfg-eval-list-all dispatch tail)
          (Ok false)))]))

(define (compiler-cfg-eval-list-any
  [dispatch : sym_i64_env.SymI64Env]
  [predicates : (& program (Slice reader.SpannedSexpr))]) : ResultCompilerCfg
  (match predicates
    [(slice) (Ok false)]
    [(slice head & tail)
      (let
        [enabled (try (compiler-cfg-eval dispatch head))]
        (if enabled
          (Ok true)
          (compiler-cfg-eval-list-any dispatch tail)))]))

(define (compiler-cfg-eval-not
  [dispatch : sym_i64_env.SymI64Env]
  [predicates : (& program (Slice reader.SpannedSexpr))]) : ResultCompilerCfg
  (match predicates
    [(slice pred)
      (let
        [enabled (try (compiler-cfg-eval dispatch pred))]
        (Ok (not enabled)))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: cfg not expects exactly one predicate"))]))

(define (compiler-cfg-eval
  [dispatch : sym_i64_env.SymI64Env]
  [predicate : reader.SpannedSexpr]) : ResultCompilerCfg
  (match (reader.spanned-sexpr-view predicate)
    [(Sym name _)
      (begin
        (cfg
          compiler-dependency-audit
          (dependency_trace.compiler-dependency-trace
            "cfg"
            (compiler-parse-dispatch-syntax-id-text dispatch name)))
        (Ok (compiler-cfg-enabled? dispatch (ci.intern-syntax-id-value name))))]
    [(List (slice (Sym op _) & predicates) _)
      (cond
        [(= (ci.intern-syntax-id-value op) (cbi.compiler-builtin-ctfe "all"))
          (compiler-cfg-eval-list-all dispatch predicates)]
        [(= (ci.intern-syntax-id-value op) (cbi.compiler-builtin-ctfe "any"))
          (compiler-cfg-eval-list-any dispatch predicates)]
        [(= (ci.intern-syntax-id-value op) (cbi.compiler-builtin-ctfe "not"))
          (compiler-cfg-eval-not dispatch predicates)]
        [else
          (Err
            (parse-kind-message
              (MalformedForm)
              "parse: cfg predicate expects a name, all, any, or not"))])]
    [_
      (Err
        (parse-kind-message (MalformedForm) "parse: malformed cfg predicate"))]))

(define (compiler-parse-abstraction-policy-message) : String
  "parse: TypeLisp does not support source-level generics or traits; use defmacro to generate concrete declarations instead")

(define (compiler-parse-generic-type-policy-message [name : String]) : String
  (cond
    [(string.eq name "varying")
      "parse: public SPMD varying source types are deferred; varying is inferred inside foreach"]
    [(string.eq name "Varying")
      "parse: public SPMD varying source types are deferred; varying is inferred inside foreach"]
    [(string.eq name "Vector")
      "parse: public SPMD vector source types are deferred; vector values remain compiler-internal"]
    [(string.eq name "vector")
      "parse: public SPMD vector source types are deferred; vector values remain compiler-internal"]
    [(string.eq name "Mask")
      "parse: public SPMD mask source types are deferred; masks remain compiler-internal"]
    [(string.eq name "mask")
      "parse: public SPMD mask source types are deferred; masks remain compiler-internal"]
    [else
      (str_cat.str-cat
        "parse: unknown type constructor "
        name
        "; TypeLisp has no source-level generic type constructors; use defmacro to generate concrete declarations instead")]))

(define (compiler-parse-policy-form? [name : i64]) : bool
  (or
    (cbi.compiler-builtin-id-any4?
      name
      (cbi.compiler-builtin-ctfe "defgeneric")
      (cbi.compiler-builtin-ctfe "generic")
      (cbi.compiler-builtin-ctfe "deftrait")
      (cbi.compiler-builtin-ctfe "trait"))
    (cbi.compiler-builtin-id-any3?
      name
      (cbi.compiler-builtin-ctfe "interface")
      (cbi.compiler-builtin-ctfe "impl")
      (cbi.compiler-builtin-ctfe "where"))))

(define (compiler-parse-removed-compressed-include-name) : String
  (str_cat.str-cat "include-str-comptime-" "lzss"))

(define (compiler-parse-removed-compressed-include-message) : String
  (str_cat.str-cat
    "parse: include-str-comptime-"
    "lzss is removed; use include-str-lzss"))

(define (ast-source-span-from-source-span [span : token.SourceSpan]) : ast.AstSourceSpan
  (ast.ast-source-span
    (token.span-start-line span)
    (token.span-start-col span)
    (token.span-end-line span)
    (token.span-end-col span)))

;; Parser result enums still carry message strings. Diagnostic parsing records
;; the first failing spanned subform in the invocation frame carried by this
;; dispatch, so nested and interleaved parser calls cannot overwrite it.
(define (parse-ast-error-span-clear! [dispatch : sym_i64_env.SymI64Env]) : unit
  (let
    [invocation : i64
      (compiler-parse-env-marker-value
        dispatch
        compiler-parse-invocation-marker-id)]
    (if (= invocation 0)
      unit
      (compiler-parse-raw-i64-set! invocation 0 0))))

(define (parse-ast-error-span-note!
  [dispatch : sym_i64_env.SymI64Env]
  [span : token.SourceSpan]) : unit
  (let
    [invocation : i64
      (compiler-parse-env-marker-value
        dispatch
        compiler-parse-invocation-marker-id)]
    (unless
      (or
        (= invocation 0)
        (not (= (compiler-parse-raw-i64-ref invocation 0) 0)))
      (compiler-parse-raw-i64-set! invocation 0 1)
      (compiler-parse-raw-i64-set! invocation 1 (token.span-start-line span))
      (compiler-parse-raw-i64-set! invocation 2 (token.span-start-col span))
      (compiler-parse-raw-i64-set! invocation 3 (token.span-end-line span))
      (compiler-parse-raw-i64-set! invocation 4 (token.span-end-col span)))))

(define (parse-ast-error-span-current
  [dispatch : sym_i64_env.SymI64Env]
  [fallback : token.SourceSpan]) : token.SourceSpan
  (let
    [invocation : i64
      (compiler-parse-env-marker-value
        dispatch
        compiler-parse-invocation-marker-id)]
    (if (and
      (not (= invocation 0))
      (not (= (compiler-parse-raw-i64-ref invocation 0) 0)))
      (token.SourceSpan
        (compiler-parse-raw-i64-ref invocation 1)
        (compiler-parse-raw-i64-ref invocation 2)
        (compiler-parse-raw-i64-ref invocation 3)
        (compiler-parse-raw-i64-ref invocation 4))
      fallback)))

(define (parse-ast-error-span-note-expr
  [dispatch : sym_i64_env.SymI64Env]
  [s : reader.SpannedSexpr]
  [result : ResultAstExpr]) : ResultAstExpr
  (match (& result)
    [(Err _)
      (parse-ast-error-span-note! dispatch (reader.spanned-sexpr-span s))
      result]
    [_ result]))

(define (parse-ast-error-span-note-let-binding
  [dispatch : sym_i64_env.SymI64Env]
  [s : reader.SpannedSexpr]
  [result : ResultAstLetBinding]) : ResultAstLetBinding
  (match (& result)
    [(Err _)
      (parse-ast-error-span-note! dispatch (reader.spanned-sexpr-span s))
      result]
    [_ result]))

(define (parse-ast-error-span-note-decl
  [dispatch : sym_i64_env.SymI64Env]
  [s : reader.SpannedSexpr]
  [result : ResultAstDecl]) : ResultAstDecl
  (match (& result)
    [(Err _)
      (parse-ast-error-span-note! dispatch (reader.spanned-sexpr-span s))
      result]
    [_ result]))

(define (parse-ast-error-span-note-maybe-decl
  [dispatch : sym_i64_env.SymI64Env]
  [s : reader.SpannedSexpr]
  [result : ResultAstMaybeDecl]) : ResultAstMaybeDecl
  (match (& result)
    [(Err _)
      (parse-ast-error-span-note! dispatch (reader.spanned-sexpr-span s))
      result]
    [_ result]))

(define (compiler-parse-tag-unknown) : i64
  0)

(define (compiler-parse-tag-bin-add) : i64
  10)

(define (compiler-parse-tag-bin-sub) : i64
  11)

(define (compiler-parse-tag-bin-mul) : i64
  12)

(define (compiler-parse-tag-bin-div) : i64
  13)

(define (compiler-parse-tag-bin-mod) : i64
  14)

(define (compiler-parse-tag-bin-eq) : i64
  15)

(define (compiler-parse-tag-bin-ne) : i64
  16)

(define (compiler-parse-tag-bin-lt) : i64
  17)

(define (compiler-parse-tag-bin-le) : i64
  18)

(define (compiler-parse-tag-bin-gt) : i64
  19)

(define (compiler-parse-tag-bin-ge) : i64
  20)

(define (compiler-parse-tag-bin-bit-and) : i64
  23)

(define (compiler-parse-tag-bin-bit-or) : i64
  24)

(define (compiler-parse-tag-bin-bit-xor) : i64
  25)

(define (compiler-parse-tag-bin-shl) : i64
  26)

(define (compiler-parse-tag-bin-shr) : i64
  27)

(define (compiler-parse-tag-un-not) : i64
  40)

(define (compiler-parse-tag-un-neg) : i64
  41)

(define (compiler-parse-tag-un-bit-not) : i64
  42)

(define (compiler-parse-tag-ty-i64) : i64
  100)

(define (compiler-parse-tag-ty-i32) : i64
  101)

(define (compiler-parse-tag-ty-i16) : i64
  102)

(define (compiler-parse-tag-ty-i8) : i64
  103)

(define (compiler-parse-tag-ty-u64) : i64
  104)

(define (compiler-parse-tag-ty-u32) : i64
  105)

(define (compiler-parse-tag-ty-u16) : i64
  106)

(define (compiler-parse-tag-ty-u8) : i64
  107)

(define (compiler-parse-tag-ty-f64) : i64
  108)

(define (compiler-parse-tag-ty-f32) : i64
  109)

(define (compiler-parse-tag-ty-bool) : i64
  110)

(define (compiler-parse-tag-ty-char) : i64
  111)

(define (compiler-parse-tag-ty-string) : i64
  112)

(define (compiler-parse-tag-ty-str) : i64
  116)

(define (compiler-parse-tag-ty-bytes) : i64
  117)

(define (compiler-parse-tag-unit) : i64
  113)

(define (compiler-parse-tag-ty-never) : i64
  114)

(define (compiler-parse-tag-ty-expr) : i64
  115)

(define (compiler-parse-tag-ty-func) : i64
  130)

(define (compiler-parse-tag-ty-tuple) : i64
  131)

(define (compiler-parse-tag-ty-array) : i64
  132)

(define (compiler-parse-tag-ty-region) : i64
  133)

(define (compiler-parse-tag-ty-ptr) : i64
  134)

(define (compiler-parse-tag-ty-mut-ptr) : i64
  135)

(define (compiler-parse-tag-ty-ref) : i64
  136)

(define (compiler-parse-tag-ty-mut-ref) : i64
  137)

(define (compiler-parse-tag-ty-box) : i64
  138)

(define (compiler-parse-tag-ty-dyn-array) : i64
  139)

;; Borrowed slices are deliberately assigned a fresh parser tag so the
;; existing type tags remain stable for macro/serialized AST consumers.
(define (compiler-parse-tag-ty-slice) : i64
  140)

(define (compiler-parse-tag-ty-c-func) : i64
  141)

(define (compiler-parse-tag-expr-if) : i64
  200)

(define (compiler-parse-tag-expr-let) : i64
  201)

(define (compiler-parse-tag-expr-lambda) : i64
  202)

(define (compiler-parse-tag-expr-while) : i64
  203)

(define (compiler-parse-tag-expr-begin) : i64
  204)

(define (compiler-parse-tag-expr-unsafe) : i64
  254)

(define (compiler-parse-tag-expr-set) : i64
  205)

(define (compiler-parse-tag-expr-ann) : i64
  206)

(define (compiler-parse-tag-expr-cast) : i64
  207)

(define (compiler-parse-tag-expr-tuple) : i64
  220)

(define (compiler-parse-tag-expr-tuple-ref) : i64
  221)

(define (compiler-parse-tag-expr-array) : i64
  222)

(define (compiler-parse-tag-expr-make-array) : i64
  223)

(define (compiler-parse-tag-expr-array-ref) : i64
  240)

(define (compiler-parse-tag-expr-array-set) : i64
  241)

(define (compiler-parse-tag-expr-array-push) : i64
  262)

(define (compiler-parse-tag-expr-array-take) : i64
  303)

(define (compiler-parse-tag-expr-replace) : i64
  314)

(define (compiler-parse-tag-expr-for-owned-state) : i64
  306)

(define (compiler-parse-tag-expr-for-owned-step) : i64
  307)

(define (compiler-parse-tag-expr-for-owned-step-typed) : i64
  308)

;; Removed public place spellings retain parser tags solely to produce focused
;; migration diagnostics. Private/internal aliases keep their existing tags.
(define (compiler-parse-tag-expr-retired-struct-get) : i64
  309)

(define (compiler-parse-tag-expr-retired-array-set) : i64
  310)

(define (compiler-parse-tag-expr-retired-box-get) : i64
  311)

(define (compiler-parse-tag-expr-retired-box-take) : i64
  312)

(define (compiler-parse-tag-expr-retired-struct-set) : i64
  313)

(define (compiler-parse-tag-expr-fixed-make-array) : i64
  315)

(define (compiler-parse-tag-expr-retired-array-push) : i64
  316)

(define (compiler-parse-tag-expr-retired-array-data) : i64
  317)

(define (compiler-parse-tag-expr-retired-array-take) : i64
  305)

;; Quote templates retain syntax that is not an ordinary expression at depth
;; zero, including legacy nodes and body-splice list positions.
(define compiler-parse-quote-depth : i64
  0)

(define (compiler-parse-tag-expr-match) : i64
  244)

(define (compiler-parse-tag-expr-foreach) : i64
  245)

(define (compiler-parse-tag-expr-struct-get) : i64
  246)

(define (compiler-parse-tag-expr-comptime) : i64
  247)

(define (compiler-parse-tag-expr-with-region) : i64
  248)

(define (compiler-parse-tag-expr-type-literal) : i64
  249)

;; `init` was removed as a form; the tag only classifies `(init)` and
;; `(init : T)` so the parser can name their replacement. `(init arg ...)`
;; remains an ordinary call.
(define (compiler-parse-tag-expr-retired-init) : i64
  288)

(define (compiler-parse-tag-expr-spmd-reduce) : i64
  250)

(define (compiler-parse-tag-expr-spmd-scan) : i64
  294)

(define (compiler-parse-tag-expr-spmd-compact) : i64
  318)

(define (compiler-parse-tag-expr-spmd-broadcast) : i64
  290)

(define (compiler-parse-tag-expr-spmd-shuffle) : i64
  297)

(define (compiler-parse-tag-expr-spmd-program-index) : i64
  295)

(define (compiler-parse-tag-expr-spmd-program-count) : i64
  296)

(define (compiler-parse-tag-expr-foreach-active) : i64
  319)

(define (compiler-parse-tag-expr-lane-value) : i64
  320)

(define (compiler-parse-tag-expr-try) : i64
  251)

(define (compiler-parse-tag-expr-return) : i64
  270)

(define (compiler-parse-tag-expr-break) : i64
  298)

(define (compiler-parse-tag-expr-continue) : i64
  299)

(define (compiler-parse-tag-expr-ptr-null) : i64
  252)

(define (compiler-parse-tag-expr-ptr-null-check) : i64
  253)

(define (compiler-parse-tag-expr-with-resource) : i64
  255)

(define (compiler-parse-tag-expr-ptr-read) : i64
  256)

(define (compiler-parse-tag-expr-ptr-write) : i64
  257)

(define (compiler-parse-tag-expr-ptr-offset) : i64
  258)

(define (compiler-parse-tag-expr-ptr-cast) : i64
  259)

(define (compiler-parse-tag-expr-ptr-to-int) : i64
  260)

(define (compiler-parse-tag-expr-int-to-ptr) : i64
  261)

(define (compiler-parse-tag-expr-ptr-addr-of) : i64
  289)

(define (compiler-parse-tag-expr-box) : i64
  263)

(define (compiler-parse-tag-expr-box-get) : i64
  264)

(define (compiler-parse-tag-expr-box-take) : i64
  292)

(define (compiler-parse-tag-expr-deref) : i64
  304)

(define (compiler-parse-tag-expr-string-data) : i64
  276)

(define (compiler-parse-tag-expr-string-from-bytes) : i64
  277)

(define (compiler-parse-tag-expr-array-data) : i64
  278)

(define (compiler-parse-tag-expr-quote) : i64
  265)

(define (compiler-parse-tag-expr-quasiquote) : i64
  266)

(define (compiler-parse-tag-expr-unquote) : i64
  267)

(define (compiler-parse-tag-expr-unquote-splicing) : i64
  268)

(define (compiler-parse-tag-expr-with-escape) : i64
  269)

(define (compiler-parse-tag-expr-with-scratch) : i64
  293)

(define (compiler-parse-tag-expr-in-arena) : i64
  291)

(define (compiler-parse-tag-lit-true) : i64
  300)

(define (compiler-parse-tag-lit-false) : i64
  301)

(define (compiler-parse-tag-pattern-wildcard) : i64
  302)

(define (compiler-parse-tag-decl-define) : i64
  400)

(define (compiler-parse-tag-decl-extern) : i64
  401)

(define (compiler-parse-tag-decl-defenum) : i64
  402)

(define (compiler-parse-tag-decl-defstruct) : i64
  403)

(define (compiler-parse-tag-decl-import) : i64
  404)

(define (compiler-parse-tag-decl-module) : i64
  406)

(define (compiler-parse-tag-decl-test) : i64
  407)

(define (compiler-parse-tag-decl-defmacro) : i64
  408)

(define (compiler-parse-tag-decl-include-str) : i64
  410)

(define (compiler-parse-tag-decl-include-str-comptime) : i64
  414)

(define (compiler-parse-tag-decl-include-str-lzss) : i64
  415)

(define (compiler-parse-tag-decl-removed-compressed-include) : i64
  416)

(define (compiler-parse-tag-decl-include-bin) : i64
  413)

(define (compiler-parse-tag-decl-defdispatch) : i64
  411)

;; Parser syntax is a closed set, but the scoped symbol environment stores it
;; as an immutable list. Keep that environment as the source of truth for cfg
;; evaluation and custom test dispatches, while indexing the canonical dispatch
;; by intern ID for constant-time syntax lookup.
(define compiler-parse-dispatch-index-capacity : i64
  512)

(define (compiler-parse-dispatch-index-current-control? [control : i64]) : bool
  (and
    (=
      (compiler-parse-raw-i64-ref
        control
        compiler-parse-state-control-cache-generation)
      (compiler-parse-state-owner-generation control))
    (=
      (compiler-parse-raw-i64-ref
        control
        compiler-parse-state-control-cache-table-id)
      (compiler-parse-state-owner-table-id control))))

(define (compiler-parse-dispatch-index-clear! [control : i64]) : unit
  (let
    [keys : i64
      (compiler-parse-raw-i64-ref
        control
        compiler-parse-state-control-keys-addr)]
    (for [i (iterator.range 0 compiler-parse-dispatch-index-capacity)]
      (compiler-parse-raw-i64-set! keys i 0))))

(define (compiler-parse-dispatch-index-insert!
  [control : i64]
  [name-id : i64]
  [tag : i64]) : bool
  (let
    [keys : i64
      (compiler-parse-raw-i64-ref
        control
        compiler-parse-state-control-keys-addr)]
    [tags : i64
      (compiler-parse-raw-i64-ref
        control
        compiler-parse-state-control-tags-addr)]
    [encoded : i64 (+ name-id 1)]
    [slot : i64 (bit-and name-id (- compiler-parse-dispatch-index-capacity 1))]
    (for [steps (iterator.range 0 compiler-parse-dispatch-index-capacity)]
      (let
        [present : i64 (compiler-parse-raw-i64-ref keys slot)]
        (if (or (= present 0) (= present encoded))
          (begin
            (compiler-parse-raw-i64-set! keys slot encoded)
            (compiler-parse-raw-i64-set! tags slot tag)
            (return true))
          (set!
            slot
            (bit-and (+ slot 1) (- compiler-parse-dispatch-index-capacity 1))))))
    false))

(define (compiler-parse-dispatch-index-populate!
  [control : i64]
  [dispatch : sym_i64_env.SymI64Env]) : unit
  (let
    [generation : i64 (compiler-parse-state-owner-generation control)]
    [table-id : i64 (compiler-parse-state-owner-table-id control)]
    [cursor : sym_i64_env.SymI64Env dispatch]
    [done : bool false]
    (compiler-parse-dispatch-index-clear! control)
    (compiler-parse-raw-i64-set!
      control
      compiler-parse-state-control-marker-id
      -1)
    (compiler-parse-raw-i64-set! control compiler-parse-state-control-ready 1)
    (while (and
      (not done)
      (not
        (=
          (compiler-parse-raw-i64-ref
            control
            compiler-parse-state-control-ready)
          0)))
      (match (sym_i64_env.sym-i64-view cursor)
        [(SymI64ViewNil) (set! done true)]
        [(SymI64ViewBind name-id tag rest)
          (if (and (>= name-id 0) (= tag (compiler-parse-tag-decl-defdispatch)))
            (compiler-parse-raw-i64-set!
              control
              compiler-parse-state-control-marker-id
              name-id)
            unit)
          (if (or
            (< name-id 0)
            (compiler-parse-dispatch-index-insert! control name-id tag))
            (set! cursor rest)
            (compiler-parse-raw-i64-set!
              control
              compiler-parse-state-control-ready
              0))]))
    (if (<
      (compiler-parse-raw-i64-ref
        control
        compiler-parse-state-control-marker-id)
      0)
      (compiler-parse-raw-i64-set! control compiler-parse-state-control-ready 0)
      unit)
    (compiler-parse-raw-i64-set!
      control
      compiler-parse-state-control-cache-generation
      generation)
    (compiler-parse-raw-i64-set!
      control
      compiler-parse-state-control-cache-table-id
      table-id)))

;; Return the owning control address only when the first non-capability binding
;; is this state's defdispatch marker. Partial/custom environments retain the
;; linked-list fallback.
(define (compiler-parse-dispatch-indexed-control
  [dispatch : sym_i64_env.SymI64Env]) : i64
  (let
    [cursor : sym_i64_env.SymI64Env dispatch]
    [control : i64 0]
    [marker-id : i64 -1]
    [marker-tag : i64 -1]
    ;; Invocation frames are created only after the complete base dispatch
    ;; has validated this control. Intern reset cannot occur during a parse,
    ;; so the frame is the constant-time production path; the scan below is
    ;; retained for derived and custom test environments.
    (match (sym_i64_env.sym-i64-view dispatch)
      [(SymI64ViewBind name-id value _)
        (cond
          [(= name-id compiler-parse-invocation-control-marker-id)
            (return value)]
          [(= name-id compiler-parse-invocation-marker-id)
            (return
              (compiler-parse-raw-i64-ref
                value
                compiler-parse-invocation-control-slot))]
          [else unit])]
      [(SymI64ViewNil) unit])
    (while (or (= control 0) (< marker-id 0))
      (match (sym_i64_env.sym-i64-view cursor)
        [(SymI64ViewNil) (return 0)]
        [(SymI64ViewBind name-id tag rest)
          (if (= name-id compiler-parse-state-marker-id)
            (set! control tag)
            unit)
          (when
            (and (>= name-id 0) (< marker-id 0))
            (set! marker-id name-id)
            (set! marker-tag tag))
          (set! cursor rest)]))
    (if (and
      (not (= control 0))
      (= marker-tag (compiler-parse-tag-decl-defdispatch))
      (not
        (=
          (compiler-parse-raw-i64-ref
            control
            compiler-parse-state-control-ready)
          0))
      (compiler-parse-dispatch-index-current-control? control)
      (=
        marker-id
        (compiler-parse-raw-i64-ref
          control
          compiler-parse-state-control-marker-id)))
      control
      0)))

(define (compiler-parse-dispatch-index-mark [dispatch : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (let
    [control : i64
      (compiler-parse-env-marker-value dispatch compiler-parse-state-marker-id)]
    (if (and
      (not (= control 0))
      (not
        (=
          (compiler-parse-raw-i64-ref
            control
            compiler-parse-state-control-ready)
          0))
      (compiler-parse-dispatch-index-current-control? control))
      (sym_i64_env.sym-i64-bind-id
        dispatch
        (compiler-parse-raw-i64-ref
          control
          compiler-parse-state-control-marker-id)
        (compiler-parse-tag-decl-defdispatch))
      dispatch)))

(define (compiler-parse-dispatch-index-lookup-id
  [control : i64]
  [name-id : i64]) : i64
  (let
    [keys : i64
      (compiler-parse-raw-i64-ref
        control
        compiler-parse-state-control-keys-addr)]
    [tags : i64
      (compiler-parse-raw-i64-ref
        control
        compiler-parse-state-control-tags-addr)]
    [encoded : i64 (+ name-id 1)]
    [slot : i64 (bit-and name-id (- compiler-parse-dispatch-index-capacity 1))]
    (for [steps (iterator.range 0 compiler-parse-dispatch-index-capacity)]
      (let
        [present : i64 (compiler-parse-raw-i64-ref keys slot)]
        (cond
          [(= present 0) (return (compiler-parse-tag-unknown))]
          [(= present encoded) (return (compiler-parse-raw-i64-ref tags slot))]
          [else
            (set!
              slot
              (bit-and (+ slot 1) (- compiler-parse-dispatch-index-capacity 1)))
            unit])))
    (compiler-parse-tag-unknown)))

(define (compiler-parse-dispatch-bind
  [env : sym_i64_env.SymI64Env]
  [name : (& str)]
  [tag : i64]) : sym_i64_env.SymI64Env
  (let
    [control : i64
      (compiler-parse-env-marker-value env compiler-parse-state-marker-id)]
    [owner-address : i64
      (if (= control 0)
        0
        (compiler-parse-raw-i64-ref
          control
          compiler-parse-state-control-owner-addr))]
    [name-id : i64
      (if (= owner-address 0)
        (reader.stable-symbol-id name)
        (let
          [owner : ci.InternCompatState (compiler-parse-state-owner control)]
          (ci.intern-compat-state-intern (&mut owner) name)))]
    (sym_i64_env.sym-i64-bind-id env name-id tag)))

(define (compiler-parse-dispatch-binops [e : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (let
    [e1 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e "+" (compiler-parse-tag-bin-add))]
    [e2 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e1 "-" (compiler-parse-tag-bin-sub))]
    [e3 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e2 "*" (compiler-parse-tag-bin-mul))]
    [e4 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e3 "/" (compiler-parse-tag-bin-div))]
    [e5 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e4 "%" (compiler-parse-tag-bin-mod))]
    [e6 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e5 "=" (compiler-parse-tag-bin-eq))]
    [e7 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e6 "!=" (compiler-parse-tag-bin-ne))]
    [e8 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e7 "<" (compiler-parse-tag-bin-lt))]
    [e9 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e8 "<=" (compiler-parse-tag-bin-le))]
    [e10 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e9 ">" (compiler-parse-tag-bin-gt))]
    [e11 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e10 ">=" (compiler-parse-tag-bin-ge))]
    [e12 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind
        e11
        "bit-and"
        (compiler-parse-tag-bin-bit-and))]
    [e13 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind
        e12
        "bit-or"
        (compiler-parse-tag-bin-bit-or))]
    [e14 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind
        e13
        "bit-xor"
        (compiler-parse-tag-bin-bit-xor))]
    [e15 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e14 "shl" (compiler-parse-tag-bin-shl))]
    (compiler-parse-dispatch-bind e15 "shr" (compiler-parse-tag-bin-shr))))

(define (compiler-parse-dispatch-unops [e : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (let
    [e1 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e "not" (compiler-parse-tag-un-not))]
    [e2 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e1 "neg" (compiler-parse-tag-un-neg))]
    (compiler-parse-dispatch-bind e2 "bit-not" (compiler-parse-tag-un-bit-not))))

(define (compiler-parse-dispatch-types [e : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (let
    [out : sym_i64_env.SymI64Env e]
    (set!
      out
      (compiler-parse-dispatch-bind out "i64" (compiler-parse-tag-ty-i64)))
    (set!
      out
      (compiler-parse-dispatch-bind out "i32" (compiler-parse-tag-ty-i32)))
    (set!
      out
      (compiler-parse-dispatch-bind out "i16" (compiler-parse-tag-ty-i16)))
    (set!
      out
      (compiler-parse-dispatch-bind out "i8" (compiler-parse-tag-ty-i8)))
    (set!
      out
      (compiler-parse-dispatch-bind out "u64" (compiler-parse-tag-ty-u64)))
    (set!
      out
      (compiler-parse-dispatch-bind out "u32" (compiler-parse-tag-ty-u32)))
    (set!
      out
      (compiler-parse-dispatch-bind out "u16" (compiler-parse-tag-ty-u16)))
    (set!
      out
      (compiler-parse-dispatch-bind out "u8" (compiler-parse-tag-ty-u8)))
    (set!
      out
      (compiler-parse-dispatch-bind out "f64" (compiler-parse-tag-ty-f64)))
    (set!
      out
      (compiler-parse-dispatch-bind out "f32" (compiler-parse-tag-ty-f32)))
    (set!
      out
      (compiler-parse-dispatch-bind out "bool" (compiler-parse-tag-ty-bool)))
    (set!
      out
      (compiler-parse-dispatch-bind out "char" (compiler-parse-tag-ty-char)))
    (set!
      out
      (compiler-parse-dispatch-bind out "String" (compiler-parse-tag-ty-string)))
    (set!
      out
      (compiler-parse-dispatch-bind out "str" (compiler-parse-tag-ty-str)))
    (set!
      out
      (compiler-parse-dispatch-bind out "bytes" (compiler-parse-tag-ty-bytes)))
    (set!
      out
      (compiler-parse-dispatch-bind out "unit" (compiler-parse-tag-unit)))
    (set!
      out
      (compiler-parse-dispatch-bind out "never" (compiler-parse-tag-ty-never)))
    (set!
      out
      (compiler-parse-dispatch-bind out "->" (compiler-parse-tag-ty-func)))
    (set!
      out
      (compiler-parse-dispatch-bind out "CFunc" (compiler-parse-tag-ty-c-func)))
    (set!
      out
      (compiler-parse-dispatch-bind out "Tuple" (compiler-parse-tag-ty-tuple)))
    (set!
      out
      (compiler-parse-dispatch-bind out "Array" (compiler-parse-tag-ty-array)))
    (set!
      out
      (compiler-parse-dispatch-bind out "in" (compiler-parse-tag-ty-region)))
    (set!
      out
      (compiler-parse-dispatch-bind out "Ptr" (compiler-parse-tag-ty-ptr)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "MutPtr"
        (compiler-parse-tag-ty-mut-ptr)))
    (set!
      out
      (compiler-parse-dispatch-bind out "&" (compiler-parse-tag-ty-ref)))
    (set!
      out
      (compiler-parse-dispatch-bind out "&mut" (compiler-parse-tag-ty-mut-ref)))
    (set!
      out
      (compiler-parse-dispatch-bind out "Box" (compiler-parse-tag-ty-box)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "__tl_dyn-array"
        (compiler-parse-tag-ty-dyn-array)))
    (set!
      out
      (compiler-parse-dispatch-bind out "Slice" (compiler-parse-tag-ty-slice)))
    out))

(define (compiler-parse-dispatch-exprs [e : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (let
    [out : sym_i64_env.SymI64Env e]
    (set!
      out
      (compiler-parse-dispatch-bind out "if" (compiler-parse-tag-expr-if)))
    (set!
      out
      (compiler-parse-dispatch-bind out "let" (compiler-parse-tag-expr-let)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "lambda"
        (compiler-parse-tag-expr-lambda)))
    (set!
      out
      (compiler-parse-dispatch-bind out "while" (compiler-parse-tag-expr-while)))
    (set!
      out
      (compiler-parse-dispatch-bind out "begin" (compiler-parse-tag-expr-begin)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "unsafe"
        (compiler-parse-tag-expr-unsafe)))
    (set!
      out
      (compiler-parse-dispatch-bind out "set!" (compiler-parse-tag-expr-set)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "replace!"
        (compiler-parse-tag-expr-replace)))
    (set!
      out
      (compiler-parse-dispatch-bind out "ann" (compiler-parse-tag-expr-ann)))
    (set!
      out
      (compiler-parse-dispatch-bind out "cast" (compiler-parse-tag-expr-cast)))
    (set!
      out
      (compiler-parse-dispatch-bind out "tuple" (compiler-parse-tag-expr-tuple)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "tuple-ref"
        (compiler-parse-tag-expr-tuple-ref)))
    (set!
      out
      (compiler-parse-dispatch-bind out "array" (compiler-parse-tag-expr-array)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "make-array"
        (compiler-parse-tag-expr-fixed-make-array)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "__tl_make-array"
        (compiler-parse-tag-expr-make-array)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "array-ref"
        (compiler-parse-tag-expr-array-ref)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "__tl_array-ref"
        (compiler-parse-tag-expr-array-ref)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "array-set!"
        (compiler-parse-tag-expr-retired-array-set)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "__tl_array-set!"
        (compiler-parse-tag-expr-array-set)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "array-push!"
        (compiler-parse-tag-expr-retired-array-push)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "__tl_array-push!"
        (compiler-parse-tag-expr-array-push)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "array-take!"
        (compiler-parse-tag-expr-retired-array-take)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "__tl_array-take!"
        (compiler-parse-tag-expr-array-take)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "__tl_for-owned-state"
        (compiler-parse-tag-expr-for-owned-state)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "__tl_for-owned-step"
        (compiler-parse-tag-expr-for-owned-step)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "__tl_for-owned-step-typed"
        (compiler-parse-tag-expr-for-owned-step-typed)))
    (set!
      out
      (compiler-parse-dispatch-bind out "match" (compiler-parse-tag-expr-match)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "foreach"
        (compiler-parse-tag-expr-foreach)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "spmd-reduce"
        (compiler-parse-tag-expr-spmd-reduce)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "spmd-scan"
        (compiler-parse-tag-expr-spmd-scan)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "spmd-compact"
        (compiler-parse-tag-expr-spmd-compact)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "spmd-broadcast"
        (compiler-parse-tag-expr-spmd-broadcast)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "spmd-shuffle"
        (compiler-parse-tag-expr-spmd-shuffle)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "program-index"
        (compiler-parse-tag-expr-spmd-program-index)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "program-count"
        (compiler-parse-tag-expr-spmd-program-count)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "foreach-active"
        (compiler-parse-tag-expr-foreach-active)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "lane-value"
        (compiler-parse-tag-expr-lane-value)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "struct-get"
        (compiler-parse-tag-expr-retired-struct-get)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "__tl_struct-get"
        (compiler-parse-tag-expr-struct-get)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "struct-set"
        (compiler-parse-tag-expr-retired-struct-set)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "struct-set!"
        (compiler-parse-tag-expr-retired-struct-set)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "comptime"
        (compiler-parse-tag-expr-comptime)))
    ;; `with-arena` is the canonical scoped-arena spelling.
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "with-arena"
        (compiler-parse-tag-expr-with-region)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "with-escape"
        (compiler-parse-tag-expr-with-escape)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "with-scratch"
        (compiler-parse-tag-expr-with-scratch)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "in-arena"
        (compiler-parse-tag-expr-in-arena)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "type"
        (compiler-parse-tag-expr-type-literal)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "init"
        (compiler-parse-tag-expr-retired-init)))
    (set!
      out
      (compiler-parse-dispatch-bind out "try" (compiler-parse-tag-expr-try)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "return"
        (compiler-parse-tag-expr-return)))
    (set!
      out
      (compiler-parse-dispatch-bind out "break" (compiler-parse-tag-expr-break)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "continue"
        (compiler-parse-tag-expr-continue)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "ptr-null"
        (compiler-parse-tag-expr-ptr-null)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "ptr-null?"
        (compiler-parse-tag-expr-ptr-null-check)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "ptr-read"
        (compiler-parse-tag-expr-ptr-read)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "ptr-write!"
        (compiler-parse-tag-expr-ptr-write)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "ptr-offset"
        (compiler-parse-tag-expr-ptr-offset)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "ptr-cast"
        (compiler-parse-tag-expr-ptr-cast)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "ptr->int"
        (compiler-parse-tag-expr-ptr-to-int)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "int->ptr"
        (compiler-parse-tag-expr-int-to-ptr)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "ptr-addr-of"
        (compiler-parse-tag-expr-ptr-addr-of)))
    (set!
      out
      (compiler-parse-dispatch-bind out "box" (compiler-parse-tag-expr-box)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "box-get"
        (compiler-parse-tag-expr-retired-box-get)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "__tl_box-get"
        (compiler-parse-tag-expr-box-get)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "box-take"
        (compiler-parse-tag-expr-retired-box-take)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "__tl_box-take"
        (compiler-parse-tag-expr-box-take)))
    (set!
      out
      (compiler-parse-dispatch-bind out "deref" (compiler-parse-tag-expr-deref)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "string-data"
        (compiler-parse-tag-expr-string-data)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "string-from-bytes"
        (compiler-parse-tag-expr-string-from-bytes)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "array-data"
        (compiler-parse-tag-expr-retired-array-data)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "__tl_array-data"
        (compiler-parse-tag-expr-array-data)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "with"
        (compiler-parse-tag-expr-with-resource)))
    (set!
      out
      (compiler-parse-dispatch-bind out "quote" (compiler-parse-tag-expr-quote)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "quasiquote"
        (compiler-parse-tag-expr-quasiquote)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "unquote"
        (compiler-parse-tag-expr-unquote)))
    (set!
      out
      (compiler-parse-dispatch-bind
        out
        "unquote-splicing"
        (compiler-parse-tag-expr-unquote-splicing)))
    out))

(define (compiler-parse-dispatch-patterns [e : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (let
    [e1 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e "true" (compiler-parse-tag-lit-true))]
    [e2 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e1 "false" (compiler-parse-tag-lit-false))]
    (compiler-parse-dispatch-bind e2 "_" (compiler-parse-tag-pattern-wildcard))))

(define (compiler-parse-dispatch-decls [e : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (let
    [e1 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e "define" (compiler-parse-tag-decl-define))]
    [e2 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind
        e1
        "extern"
        (compiler-parse-tag-decl-extern))]
    [e3 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind
        e2
        "defenum"
        (compiler-parse-tag-decl-defenum))]
    [e4 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind
        e3
        "defstruct"
        (compiler-parse-tag-decl-defstruct))]
    [e5 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind
        e4
        "import"
        (compiler-parse-tag-decl-import))]
    [e8 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind
        e5
        "module"
        (compiler-parse-tag-decl-module))]
    [e9 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind e8 "test" (compiler-parse-tag-decl-test))]
    [e10 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind
        e9
        "defmacro"
        (compiler-parse-tag-decl-defmacro))]
    [e12 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind
        e10
        "include-str"
        (compiler-parse-tag-decl-include-str))]
    [e13 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind
        e12
        "include-str-comptime"
        (compiler-parse-tag-decl-include-str-comptime))]
    [e14 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind
        e13
        "include-str-lzss"
        (compiler-parse-tag-decl-include-str-lzss))]
    [e15 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind
        e14
        (& (compiler-parse-removed-compressed-include-name))
        (compiler-parse-tag-decl-removed-compressed-include))]
    [e16 : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-bind
        e15
        "include-bin"
        (compiler-parse-tag-decl-include-bin))]
    (compiler-parse-dispatch-bind
      e16
      "defdispatch"
      (compiler-parse-tag-decl-defdispatch))))

(define (compiler-parse-dispatch-cache-ref [control : i64]) : sym_i64_env.SymI64Env
  (unsafe
    (ptr-read
      (int->ptr
        (compiler-parse-raw-i64-ref
          control
          compiler-parse-state-control-cache-addr)
        : (Ptr sym_i64_env.SymI64Env)))))

(define (compiler-parse-dispatch-cache-set!
  [control : i64]
  [dispatch : sym_i64_env.SymI64Env]) : unit
  (unsafe
    (ptr-write!
      (int->ptr
        (compiler-parse-raw-i64-ref
          control
          compiler-parse-state-control-cache-addr)
        : (MutPtr sym_i64_env.SymI64Env))
      dispatch)))

(define (compiler-parse-state-owner-floor-refresh! [control : i64]) : unit
  (if (=
    (compiler-parse-raw-i64-ref control compiler-parse-state-control-owner-addr)
    0)
    (ci.intern-persistent-arena-floor-refresh!)
    (let
      [owner : ci.InternCompatState (compiler-parse-state-owner control)]
      (ci.intern-compat-state-persistent-arena-floor-refresh! (&mut owner)))))

(define (compiler-parse-state-owner-sync-active! [control : i64]) : unit
  (let
    [owner-address : i64
      (compiler-parse-raw-i64-ref
        control
        compiler-parse-state-control-owner-addr)]
    (if (or
      (= owner-address 0)
      (not
        (=
          (compiler-parse-state-owner-table-id control)
          (ci.intern-active-table-id))))
      unit
      (let
        [arg (compiler-parse-state-owner control)]
        (ci.intern-compat-state-install! arg)))))

(define (compiler-parse-state-owner-capture-active! [control : i64]) : unit
  (let
    [owner-address : i64
      (compiler-parse-raw-i64-ref
        control
        compiler-parse-state-control-owner-addr)]
    (if (or
      (= owner-address 0)
      (not
        (=
          (compiler-parse-state-owner-table-id control)
          (ci.intern-active-table-id))))
      unit
      (let
        [owner : ci.InternCompatState (compiler-parse-state-owner control)]
        (ci.intern-compat-state-capture-from-globals! (&mut owner))))))

(define (compiler-parse-dispatch-env-for-control [control : i64]) : sym_i64_env.SymI64Env
  ;; Builtin seeding may have advanced an already-installed owner's scalar
  ;; compatibility view. Capture it before direct state-owned interning.
  (compiler-parse-state-owner-capture-active! control)
  (if (and
    (not
      (=
        (compiler-parse-raw-i64-ref control compiler-parse-state-control-ready)
        0))
    (compiler-parse-dispatch-index-current-control? control))
    (compiler-parse-dispatch-cache-ref control)
    (let
      [persistent-arena : arena.Arena
        (unsafe
          (arena.from-raw-handle
            (compiler-parse-state-owner-persistent-arena control)))]
      (in-arena
        persistent-arena
        (let
          [seed : sym_i64_env.SymI64Env
            (sym_i64_env.sym-i64-bind-id
              (sym_i64_env.sym-i64-empty)
              compiler-parse-state-marker-id
              control)]
          [dispatch : sym_i64_env.SymI64Env
            (compiler-parse-dispatch-decls
              (compiler-parse-dispatch-patterns
                (compiler-parse-dispatch-exprs
                  (compiler-parse-dispatch-types
                    (compiler-parse-dispatch-unops
                      (compiler-parse-dispatch-binops seed))))))]
          (compiler-parse-dispatch-index-populate! control dispatch)
          (compiler-parse-dispatch-cache-set! control dispatch)
          (compiler-parse-state-owner-floor-refresh! control)
          ;; Direct owner interning advances the state's scalar pool count.
          ;; When that owner is already installed, publish those scalars once
          ;; after the immutable dispatch is complete so subsequent source
          ;; lexing continues after its syntax IDs. Inactive owners remain
          ;; untouched, preserving A/B state isolation.
          (compiler-parse-state-owner-sync-active! control)
          dispatch)))))

(define (compiler-parse-dispatch-env-from-cfg [cfgs : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (let
    [owned-cfgs : sym_i64_env.SymI64Env
      (if (=
        (compiler-parse-env-marker-value cfgs compiler-parse-state-marker-id)
        0)
        (compiler-parse-state-cfgs
          (& (compiler-parse-default-state-shared-view))
          cfgs)
        cfgs)]
    [control : i64
      (compiler-parse-env-marker-value
        owned-cfgs
        compiler-parse-state-marker-id)]
    [base : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-env-for-control control)]
    [merged : sym_i64_env.SymI64Env (compiler-cfg-merge base owned-cfgs)]
    (compiler-parse-dispatch-index-mark merged)))

(define (compiler-parse-dispatch-env) : sym_i64_env.SymI64Env
  (compiler-parse-dispatch-env-from-cfg (compiler-cfg-empty)))

;; Classification reads the current default index or its immutable base.
;; Rebinding per-invocation markers would append to the persistent base store.
(define (compiler-parse-default-dispatch-tag-id [name-id : i64]) : i64
  (let
    [control : i64
      (compiler-parse-state-control-addr
        (& (compiler-parse-default-state-shared-view)))]
    [base : sym_i64_env.SymI64Env
      (compiler-parse-dispatch-env-for-control control)]
    (if (and
      (not
        (=
          (compiler-parse-raw-i64-ref
            control
            compiler-parse-state-control-ready)
          0))
      (compiler-parse-dispatch-index-current-control? control))
      (compiler-parse-dispatch-index-lookup-id control name-id)
      (match (sym_i64_env.sym-i64-lookup-id base name-id)
        [(option_i64.Some tag) tag]
        [(option_i64.None) (compiler-parse-tag-unknown)]))))

(define (compiler-parse-dispatch-tag
  [dispatch : sym_i64_env.SymI64Env]
  [name-id : i64]) : i64
  (compiler-parse-dispatch-tag-id dispatch name-id))

(define (compiler-parse-dispatch-tag-id
  [dispatch : sym_i64_env.SymI64Env]
  [name-id : i64]) : i64
  (let
    [control : i64 (compiler-parse-dispatch-indexed-control dispatch)]
    (if (not (= control 0))
      (compiler-parse-dispatch-index-lookup-id control name-id)
      (match (sym_i64_env.sym-i64-lookup-id dispatch name-id)
        [(Some tag) tag]
        [(None) (compiler-parse-tag-unknown)]))))

(define (ast-binop-tag? [tag : i64]) : bool
  (or
    (= tag (compiler-parse-tag-bin-add))
    (= tag (compiler-parse-tag-bin-sub))
    (= tag (compiler-parse-tag-bin-mul))
    (= tag (compiler-parse-tag-bin-div))
    (= tag (compiler-parse-tag-bin-mod))
    (= tag (compiler-parse-tag-bin-eq))
    (= tag (compiler-parse-tag-bin-ne))
    (= tag (compiler-parse-tag-bin-lt))
    (= tag (compiler-parse-tag-bin-le))
    (= tag (compiler-parse-tag-bin-gt))
    (= tag (compiler-parse-tag-bin-ge))
    (= tag (compiler-parse-tag-bin-bit-and))
    (= tag (compiler-parse-tag-bin-bit-or))
    (= tag (compiler-parse-tag-bin-bit-xor))
    (= tag (compiler-parse-tag-bin-shl))
    (= tag (compiler-parse-tag-bin-shr))))

(define (ast-left-fold-binop-tag? [tag : i64]) : bool
  (or
    (= tag (compiler-parse-tag-bin-add))
    (= tag (compiler-parse-tag-bin-mul))
    (= tag (compiler-parse-tag-bin-bit-and))
    (= tag (compiler-parse-tag-bin-bit-or))
    (= tag (compiler-parse-tag-bin-bit-xor))))

(define (ast-binop-from-tag [tag : i64]) : ast.AstBinOp
  (cond
    [(= tag (compiler-parse-tag-bin-add)) (Add)]
    [(= tag (compiler-parse-tag-bin-sub)) (Sub)]
    [(= tag (compiler-parse-tag-bin-mul)) (Mul)]
    [(= tag (compiler-parse-tag-bin-div)) (Div)]
    [(= tag (compiler-parse-tag-bin-mod)) (Mod)]
    [(= tag (compiler-parse-tag-bin-eq)) (Eq)]
    [(= tag (compiler-parse-tag-bin-ne)) (Ne)]
    [(= tag (compiler-parse-tag-bin-lt)) (Lt)]
    [(= tag (compiler-parse-tag-bin-le)) (Le)]
    [(= tag (compiler-parse-tag-bin-gt)) (Gt)]
    [(= tag (compiler-parse-tag-bin-ge)) (Ge)]
    [(= tag (compiler-parse-tag-bin-bit-and)) (BitAnd)]
    [(= tag (compiler-parse-tag-bin-bit-or)) (BitOr)]
    [(= tag (compiler-parse-tag-bin-bit-xor)) (BitXor)]
    [(= tag (compiler-parse-tag-bin-shl)) (Shl)]
    [else (Shr)]))

(define (ast-unop-tag? [tag : i64]) : bool
  (if (= tag (compiler-parse-tag-un-not))
    true
    (if (= tag (compiler-parse-tag-un-neg))
      true
      (= tag (compiler-parse-tag-un-bit-not)))))

(define (ast-unop-from-tag [tag : i64]) : ast.AstUnOp
  (if (= tag (compiler-parse-tag-un-not))
    (Not)
    (if (= tag (compiler-parse-tag-un-neg))
      (Neg)
      (BitNot))))

(define (parse-ast-type-list
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]
  [out : (&mut out ast.AstTypeList)]) : ResultAstTypeListBuild
  (match (reader.sexpr-view s)
    [(List items) (parse-ast-type-list-items dispatch pools items out)]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed type list"))]))

(define (parse-ast-type-list-items
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : (& program (Slice reader.SpannedSexpr))]
  [out : (&mut out ast.AstTypeList)]) : ResultAstTypeListBuild
  (match s
    [(slice) (Ok)]
    [(slice head & tail)
      (let
        [parsed-head (try (parse-ast-type dispatch pools head))]
        (ast.ast-type-list-push
          out
          (ast.ast-node-pool-context-type-push pools parsed-head))
        (parse-ast-type-list-items dispatch pools tail out))]))

(define (parse-ast-type-list-result
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]) : ResultAstTypeList
  (let
    [out : ast.AstTypeList (ast.ast-type-list-new)]
    [_ (try (parse-ast-type-list dispatch pools s (&mut out)))]
    (Ok out)))

(define (parse-ast-lifetime-name?
  [dispatch : sym_i64_env.SymI64Env]
  [name : ci.InternSyntaxId]) : bool
  (let
    [tag : i64
      (compiler-parse-dispatch-tag dispatch (ci.intern-syntax-id-value name))]
    (not
      (or
        (and
          (>= tag (compiler-parse-tag-ty-i64))
          (<= tag (compiler-parse-tag-ty-bytes)))
        (and
          (>= tag (compiler-parse-tag-ty-func))
          (<= tag (compiler-parse-tag-ty-c-func)))))))

(define (parse-ast-lifetime-list
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]
  [message : String]
  [out : (&mut out ast.AstLifetimeList)]) : ResultAstLifetimeListBuild
  (match (reader.sexpr-view s)
    [(List (slice)) (Ok)]
    [(List (slice (Sym name _) & _))
      (let
        [tail (reader.spanned-sexpr-drop s 1)]
        (if (parse-ast-lifetime-name? dispatch name)
          (begin
            (ast.ast-lifetime-list-push out (ci.intern-syntax-id-value name))
            (parse-ast-lifetime-list dispatch pools tail message out))
          (Err message)))]
    [_ (Err message)]))

(define (parse-ast-lifetime-list-result
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]
  [message : String]) : ResultAstLifetimeList
  (let
    [out : ast.AstLifetimeList (ast.ast-lifetime-list-new)]
    [_ (try (parse-ast-lifetime-list dispatch pools s message (&mut out)))]
    (Ok out)))

(define (parse-ast-lifetime-list-nonempty
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]
  [message : String]) : ResultAstLifetimeList
  (match (reader.sexpr-view s)
    [(List (slice)) (Err (parse-kind-message (MalformedForm) message))]
    [_
      (match (parse-ast-lifetime-list-result dispatch pools s message)
        [(Ok lifetimes) (Ok lifetimes)]
        [(Err detail) (Err (parse-kind-message (MalformedForm) detail))])]))

(defenum ResultAstCFunctionMode
  (Ok ast.AstCFunctionMode)
  (Err String))

(define (parse-ast-c-function-mode [node : reader.SpannedSexpr]) : ResultAstCFunctionMode
  (match (reader.sexpr-view node)
    [(Sym name)
      (let
        [text : String (ci.intern-str (ci.intern-syntax-id-value name))]
        (cond
          [(string.eq text (ast.ast-c-function-mode-name Nullable))
            (Ok Nullable)]
          [(string.eq text (ast.ast-c-function-mode-name NonNull)) (Ok NonNull)]
          [(string.eq text (ast.ast-c-function-mode-name UnsafeNullable))
            (Ok UnsafeNullable)]
          [(string.eq text (ast.ast-c-function-mode-name UnsafeNonNull))
            (Ok UnsafeNonNull)]
          [else
            (Err
              "parse: CFunc mode must be nullable, non-null, unsafe-nullable, or unsafe-non-null")]))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: CFunc mode must be a symbol"))]))

(define (parse-ast-c-function-type
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstType
  (match (reader.sexpr-view rest)
    [(List (slice mode-node & signature-tail))
      (let
        [mode (try (parse-ast-c-function-mode mode-node))]
        (match signature-tail
          [(slice signature-node)
            (let
              [signature (try (parse-ast-type dispatch pools signature-node))]
              (match (& signature)
                [(Func _ _)
                  (Ok
                    (CFunc
                      (ast.ast-node-pool-context-type-push pools signature)
                      mode))]
                [_
                  (Err
                    (parse-kind-message
                      (MalformedForm)
                      "parse: CFunc requires an explicit (-> ... result) signature"))]))]
          [_
            (Err
              (parse-kind-message
                (MalformedForm)
                "parse: CFunc requires exactly a mode and a function signature"))]))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: CFunc requires exactly a mode and a function signature"))]))

;; `(:invalidate r T)`: a callable parameter type whose call destroys the owner
;; of lifetime `r` (#6670). The checker admits it only as a parameter type.
(define (parse-ast-invalidate-type
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstType
  (match (reader.sexpr-view rest)
    [(List (slice (Sym lifetime _) ty & end))
      (match end
        [(slice)
          (let
            [inner (try (parse-ast-type dispatch pools ty))]
            (Ok
              (ast.ast-ty-invalidate-with-pools
                pools
                (ci.intern-syntax-id-value lifetime)
                (& inner))))]
        [_ (Err (parse-ast-invalidate-type-message))])]
    [_ (Err (parse-ast-invalidate-type-message))]))

(define (parse-ast-invalidate-type-message) : String
  (parse-kind-message
    (MalformedForm)
    "parse: malformed :invalidate type; expected (:invalidate lifetime type)"))

(define (parse-ast-func-type-parts
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]) : ResultAstFuncTypeParts
  (match (reader.sexpr-view s)
    [(List (slice arg & _))
      (let
        [rest (reader.spanned-sexpr-drop s 1)]
        (match (reader.sexpr-view rest)
          [(List (slice))
            (let
              [parsed-ret (try (parse-ast-type dispatch pools arg))]
              (Ok (ast.ast-type-list-new) parsed-ret))]
          [_
            (let
              [parsed-arg (try (parse-ast-type dispatch pools arg))]
              (match (parse-ast-func-type-parts dispatch pools rest)
                [(Ok parsed-args parsed-ret)
                  (Ok
                    (ast.ast-type-cons-with-pools
                      pools
                      (& parsed-arg)
                      (& parsed-args))
                    parsed-ret)]
                [(Err message) (Err message)]))]))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: function type needs at least return type"))]))

(define (parse-ast-internal-binary-data
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice (Str bytes _)) _)
      (Ok
        (ast.ast-node-pool-context-expr-push
          pools
          (BinaryData (compiler-parse-dispatch-copy-id-str dispatch bytes))))]
    [_ (Err "parse: malformed internal binary data")]))

(define (parse-ast-resolved-nominal-type
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]
  [is-struct : bool]) : ResultAstType
  (match (reader.sexpr-view rest)
    [(List (slice name-node & _))
      (let
        [lifetimes-box (reader.spanned-sexpr-drop rest 1)]
        (match (reader.sexpr-view name-node)
          [(Sym name-id)
            (let
              [raw-name-id : i64 (ci.intern-syntax-id-value name-id)]
              [lifetimes
                (try
                  (parse-ast-lifetime-list-result
                    dispatch
                    pools
                    lifetimes-box
                    "parse: malformed internal resolved type lifetime list"))]
              (Ok
                (if is-struct
                  (if (ast.ast-lifetime-list-empty? (& lifetimes))
                    (Struct raw-name-id)
                    (ast.ast-ty-struct-args raw-name-id lifetimes))
                  (if (ast.ast-lifetime-list-empty? (& lifetimes))
                    (Enum raw-name-id)
                    (ast.ast-ty-enum-args raw-name-id lifetimes)))))]
          [(Str _)
            (Err "parse: malformed internal resolved type name was string")]
          [(Int _ _)
            (Err "parse: malformed internal resolved type name was integer")]
          [(List items)
            (match items
              [(slice)
                (Err "parse: malformed internal resolved type name was nil")]
              [(slice _ & _)
                (Err "parse: malformed internal resolved type name was list")])]
          [(Char _)
            (Err "parse: malformed internal resolved type name was char")]
          [(Float _)
            (Err "parse: malformed internal resolved type name was float")]))]
    [_ (Err "parse: malformed internal resolved type shape")]))

(define (parse-ast-reference-type
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]
  [mutable : bool]) : ResultAstType
  (match (reader.sexpr-view rest)
    ;; The parser is context-free. An empty lifetime marker is legal in
    ;; the AST, but the typechecker only accepts it while normalizing a
    ;; function signature into hidden signature-local lifetimes.
    [(List (slice first))
      (let
        [inner-ty (try (parse-ast-type dispatch pools first))]
        (if mutable
          (Ok
            (ast.ast-ty-mut-ref-with-pools
              pools
              cbi.compiler-builtin-id-fix-empty
              (& inner-ty)))
          (Ok
            (ast.ast-ty-ref-with-pools
              pools
              cbi.compiler-builtin-id-fix-empty
              (& inner-ty)))))]
    [(List (slice (Sym region _) inner))
      (let
        [inner-ty (try (parse-ast-type dispatch pools inner))]
        (if mutable
          (Ok
            (ast.ast-ty-mut-ref-with-pools
              pools
              (ci.intern-syntax-id-value region)
              (& inner-ty)))
          (Ok
            (ast.ast-ty-ref-with-pools
              pools
              (ci.intern-syntax-id-value region)
              (& inner-ty)))))]
    [(List (slice _ _))
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: reference lifetime must be an identifier"))]
    [_
      (Err
        (if mutable
          (parse-kind-message
            (MalformedForm)
            "parse: &mut expects an optional lifetime and exactly one type")
          (parse-kind-message
            (MalformedForm)
            "parse: & expects an optional lifetime and exactly one type")))]))

(define (parse-ast-type
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]) : ResultAstType
  (match (reader.sexpr-view s)
    [(Sym name)
      (let
        [name-id : i64 (ci.intern-syntax-id-value name)]
        [tag : i64 (compiler-parse-dispatch-tag-id dispatch name-id)]
        (cond
          [(= tag (compiler-parse-tag-ty-i64)) (Ok (I64))]
          [(= tag (compiler-parse-tag-ty-i32)) (Ok (I32))]
          [(= tag (compiler-parse-tag-ty-i16)) (Ok (I16))]
          [(= tag (compiler-parse-tag-ty-i8)) (Ok (I8))]
          [(= tag (compiler-parse-tag-ty-u64)) (Ok (U64))]
          [(= tag (compiler-parse-tag-ty-u32)) (Ok (U32))]
          [(= tag (compiler-parse-tag-ty-u16)) (Ok (U16))]
          [(= tag (compiler-parse-tag-ty-u8)) (Ok (U8))]
          [(= tag (compiler-parse-tag-ty-f64)) (Ok (F64))]
          [(= tag (compiler-parse-tag-ty-f32)) (Ok (F32))]
          [(= tag (compiler-parse-tag-ty-bool)) (Ok (Bool))]
          [(= tag (compiler-parse-tag-ty-char)) (Ok (Char))]
          [(= tag (compiler-parse-tag-ty-string)) (Ok (String))]
          [(= tag (compiler-parse-tag-ty-str)) (Ok (Str))]
          [(= tag (compiler-parse-tag-ty-bytes)) (Ok (Bytes))]
          [(= tag (compiler-parse-tag-unit)) (Ok (Unit))]
          [(= tag (compiler-parse-tag-ty-never)) (Ok (Never))]
          [(= tag (compiler-parse-tag-ty-expr)) (Ok (Expr))]
          [else (Ok (Var name-id))]))]
    [(List (slice (Sym head _) & _))
      (let
        [rest-box (reader.spanned-sexpr-drop s 1)]
        [rest : reader.SpannedSexpr rest-box]
        [head-id : i64 (ci.intern-syntax-id-value head)]
        [tag : i64 (compiler-parse-dispatch-tag-id dispatch head-id)]
        (cond
          ;; Macro output uses these non-lexer-spellable builtin IDs to
          ;; carry already-resolved aggregate types through quasiquotes.
          [(=
              head-id
              (cbi.compiler-builtin-ctfe
                "__typelisp internal resolved struct type"))
            (parse-ast-resolved-nominal-type dispatch pools rest true)]
          [(=
              head-id
              (cbi.compiler-builtin-ctfe
                "__typelisp internal resolved enum type"))
            (parse-ast-resolved-nominal-type dispatch pools rest false)]
          [(= head-id (cbi.compiler-builtin-ctfe ":consume"))
            (Err
              "parse: :consume has been removed; by-value parameters move non-Copy values")]
          [(= head-id (cbi.compiler-builtin-ctfe ":invalidate"))
            (parse-ast-invalidate-type dispatch pools rest)]
          [(= tag (compiler-parse-tag-ty-c-func))
            (parse-ast-c-function-type dispatch pools rest)]
          [(= tag (compiler-parse-tag-ty-func))
            (match (parse-ast-func-type-parts dispatch pools rest)
              [(Ok args ret) (Ok (ast.ast-ty-func-with-pools pools args ret))]
              [(Err message) (Err message)])]
          [(= tag (compiler-parse-tag-ty-tuple))
            (let
              [elems (try (parse-ast-type-list-result dispatch pools rest))]
              (Ok (ast.ast-ty-tuple elems)))]
          [(= tag (compiler-parse-tag-ty-array))
            (match (reader.sexpr-view rest)
              [(List (slice _))
                (Err
                  "parse: unsized (Array T) was removed; use (Array T N), stdlib.vector, or a borrowed Slice")]
              [(List (slice elem (Int size _ _)))
                (let
                  [elem-ty (try (parse-ast-type dispatch pools elem))]
                  (Ok (ast.ast-ty-array-with-pools pools (& elem-ty) size)))]
              [(List (slice _ _))
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: array size must be integer"))]
              [_
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: malformed array type"))])]
          [(= tag (compiler-parse-tag-ty-dyn-array))
            (match (reader.sexpr-view rest)
              [(List (slice elem))
                (let
                  [elem-ty (try (parse-ast-type dispatch pools elem))]
                  (Ok (ast.ast-ty-dyn-array-with-pools pools elem-ty)))]
              [_
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: __tl_dyn-array expects exactly one type"))])]
          [(= tag (compiler-parse-tag-ty-slice))
            (match (reader.sexpr-view rest)
              [(List (slice elem))
                (let
                  [elem-ty (try (parse-ast-type dispatch pools elem))]
                  (Ok (ast.ast-ty-slice-with-pools pools elem-ty)))]
              [_
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: Slice expects exactly one type"))])]
          [(= tag (compiler-parse-tag-ty-ptr))
            (match (reader.sexpr-view rest)
              [(List (slice elem))
                (let
                  [elem-ty (try (parse-ast-type dispatch pools elem))]
                  (Ok (ast.ast-ty-ptr-with-pools pools elem-ty)))]
              [_
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: Ptr expects exactly one type"))])]
          [(= tag (compiler-parse-tag-ty-mut-ptr))
            (match (reader.sexpr-view rest)
              [(List (slice elem))
                (let
                  [elem-ty (try (parse-ast-type dispatch pools elem))]
                  (Ok (ast.ast-ty-mut-ptr-with-pools pools elem-ty)))]
              [_
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: MutPtr expects exactly one type"))])]
          [(= tag (compiler-parse-tag-ty-box))
            (match (reader.sexpr-view rest)
              [(List (slice elem))
                (let
                  [elem-ty (try (parse-ast-type dispatch pools elem))]
                  (Ok (ast.ast-ty-box-with-pools pools elem-ty)))]
              [_
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: Box expects exactly one type"))])]
          [(= tag (compiler-parse-tag-ty-ref))
            (parse-ast-reference-type dispatch pools rest false)]
          [(= tag (compiler-parse-tag-ty-mut-ref))
            (parse-ast-reference-type dispatch pools rest true)]
          [(= tag (compiler-parse-tag-ty-region))
            (match (reader.sexpr-view rest)
              [(List (slice (Sym region _) inner))
                (let
                  [inner-ty (try (parse-ast-type dispatch pools inner))]
                  (Ok
                    (ast.ast-ty-region-with-pools
                      pools
                      (ci.intern-syntax-id-value region)
                      inner-ty)))]
              [(List (slice _ _))
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: region name must be an identifier"))]
              [_
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: malformed region type"))])]
          [else
            (let
              [lifetimes
                (try
                  (parse-ast-lifetime-list-nonempty
                    dispatch
                    pools
                    rest
                    (compiler-parse-generic-type-policy-message
                      (compiler-parse-dispatch-syntax-id-text dispatch head))))]
              (Ok (ast.ast-ty-var-args head-id lifetimes)))]))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: expected type"))]))

(define (compiler-parse-semantic-type-list-origins!
  [dispatch : sym_i64_env.SymI64Env]
  [items : (& program (Slice reader.SpannedSexpr))]) : unit
  (match items
    [(slice) unit]
    [(slice head & tail)
      (compiler-parse-semantic-type-origins! dispatch head)
      (compiler-parse-semantic-type-list-origins! dispatch tail)]))

(define (compiler-parse-semantic-func-type-item-origins!
  [dispatch : sym_i64_env.SymI64Env]
  [item : reader.SpannedSexpr]) : unit
  (match (reader.spanned-sexpr-view item)
    [(List (slice (Sym key _) & tail) _)
      (if (=
        (ci.intern-syntax-id-value key)
        (cbi.compiler-builtin-ctfe ":consume"))
        (match tail
          [(slice ty-node)
            (compiler-parse-semantic-type-origins! dispatch ty-node)]
          [_ unit])
        (compiler-parse-semantic-type-origins! dispatch item))]
    [_ (compiler-parse-semantic-type-origins! dispatch item)]))

(define (compiler-parse-semantic-func-type-list-origins!
  [dispatch : sym_i64_env.SymI64Env]
  [items : (& program (Slice reader.SpannedSexpr))]) : unit
  (match items
    [(slice) unit]
    [(slice head & tail)
      (compiler-parse-semantic-func-type-item-origins! dispatch head)
      (compiler-parse-semantic-func-type-list-origins! dispatch tail)]))

(define (compiler-parse-semantic-type-second-origin!
  [dispatch : sym_i64_env.SymI64Env]
  [items : (& program (Slice reader.SpannedSexpr))]) : unit
  (match items
    [(slice _ second & _)
      (compiler-parse-semantic-type-origins! dispatch second)]
    [_ unit]))

(define (compiler-parse-semantic-type-first-origin!
  [dispatch : sym_i64_env.SymI64Env]
  [items : (& program (Slice reader.SpannedSexpr))]) : unit
  (match items
    [(slice first & _) (compiler-parse-semantic-type-origins! dispatch first)]
    [_ unit]))

(define (compiler-parse-semantic-reference-type-origin!
  [dispatch : sym_i64_env.SymI64Env]
  [items : (& program (Slice reader.SpannedSexpr))]) : unit
  (match items
    [(slice first) (compiler-parse-semantic-type-origins! dispatch first)]
    [(slice _ second & _)
      (compiler-parse-semantic-type-origins! dispatch second)]
    [_ unit]))

(define (compiler-parse-semantic-type-origins!
  [dispatch : sym_i64_env.SymI64Env]
  [s : reader.SpannedSexpr]) : unit
  (match (reader.spanned-sexpr-view s)
    [(Sym name span)
      (let
        [name-id : i64 (ci.intern-syntax-id-value name)]
        [tag : i64 (compiler-parse-dispatch-tag-id dispatch name-id)]
        (if (or
          (and
            (>= tag (compiler-parse-tag-ty-i64))
            (<= tag (compiler-parse-tag-ty-bytes)))
          (= tag (compiler-parse-tag-unit))
          (= tag (compiler-parse-tag-ty-never))
          (= tag (compiler-parse-tag-ty-expr)))
          unit
          (compiler-parse-semantic-origin-push-components!
            name
            span
            (ModulePath)
            (TypeName))))]
    [(List (slice (Sym head head-span) & rest) _)
      (let
        [head-id : i64 (ci.intern-syntax-id-value head)]
        [tag : i64 (compiler-parse-dispatch-tag-id dispatch head-id)]
        (cond
          [(or
              (=
                head-id
                (cbi.compiler-builtin-ctfe
                  "__typelisp internal resolved struct type"))
              (=
                head-id
                (cbi.compiler-builtin-ctfe
                  "__typelisp internal resolved enum type")))
            unit]
          [(= tag (compiler-parse-tag-ty-func))
            (compiler-parse-semantic-func-type-list-origins! dispatch rest)]
          [(= tag (compiler-parse-tag-ty-tuple))
            (compiler-parse-semantic-type-list-origins! dispatch rest)]
          [(or
              (= tag (compiler-parse-tag-ty-array))
              (= tag (compiler-parse-tag-ty-dyn-array))
              (= tag (compiler-parse-tag-ty-slice))
              (= tag (compiler-parse-tag-ty-ptr))
              (= tag (compiler-parse-tag-ty-mut-ptr))
              (= tag (compiler-parse-tag-ty-box)))
            (compiler-parse-semantic-type-first-origin! dispatch rest)]
          [(or
              (= tag (compiler-parse-tag-ty-ref))
              (= tag (compiler-parse-tag-ty-mut-ref)))
            (compiler-parse-semantic-reference-type-origin! dispatch rest)]
          [(= tag (compiler-parse-tag-ty-c-func))
            (compiler-parse-semantic-type-second-origin! dispatch rest)]
          [(= tag (compiler-parse-tag-ty-region))
            (compiler-parse-semantic-type-second-origin! dispatch rest)]
          [(= head-id (cbi.compiler-builtin-ctfe ":invalidate"))
            (compiler-parse-semantic-type-second-origin! dispatch rest)]
          [else
            (compiler-parse-semantic-origin-push-components!
              head
              head-span
              (ModulePath)
              (TypeName))]))]
    [_ unit]))

(define (parse-ast-type-spanned
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]) : ResultAstType
  (let
    [result : ResultAstType (parse-ast-type dispatch pools s)]
    (match (& result)
      [(Err _)
        (parse-ast-error-span-note! dispatch (reader.spanned-sexpr-span s))
        result]
      [(Ok _)
        (compiler-parse-semantic-type-origins! dispatch s)
        result])))

(define (parse-ast-runtime-param-result
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [name : ci.InternSyntaxId]
  [ty : (& ast.AstType)]
  [end : (& program (Slice reader.SpannedSexpr))]) : ResultAstParam
  (match end
    [(slice)
      (Ok
        (ast.ast-param-id
          (ci.intern-syntax-id-value name)
          (owned_view.compiler-owned-reference-shared-view ty)
          false))]
    [(slice metadata & metadata-rest)
      (match (parse-ast-param-invalidate-metadata metadata)
        [(Lifetime lifetime)
          (match metadata-rest
            [(slice)
              (Ok
                (ast.ast-param-id
                  (ci.intern-syntax-id-value name)
                  (ast.ast-ty-invalidate-with-pools pools lifetime ty)
                  false))]
            [(slice next & _)
              (match (parse-ast-param-invalidate-metadata next)
                [(Other)
                  (Err (parse-ast-param-metadata-error dispatch metadata-rest))]
                [_ (Err "parse: duplicate :invalidate parameter metadata")])])]
        [(Malformed)
          (Err
            (parse-kind-message
              (MalformedForm)
              "parse: malformed :invalidate metadata; expected (:invalidate lifetime)"))]
        [(Other) (Err (parse-ast-param-metadata-error dispatch end))])]))

;; Parameter metadata `(:invalidate r)` (#6670), told apart from any other.
(defenum ParseAstInvalidateMetadata
  (Lifetime i64)
  (Malformed)
  (Other))

(define (parse-ast-param-invalidate-metadata [metadata : reader.SpannedSexpr]) : ParseAstInvalidateMetadata
  (match (reader.sexpr-view metadata)
    [(List (slice (Sym key _) & tail))
      (if (=
        (ci.intern-syntax-id-value key)
        (cbi.compiler-builtin-ctfe ":invalidate"))
        (match tail
          [(slice (Sym lifetime _))
            (Lifetime (ci.intern-syntax-id-value lifetime))]
          [_ Malformed])
        Other)]
    [_ Other]))

(define (parse-ast-param-metadata-error
  [dispatch : sym_i64_env.SymI64Env]
  [end : (& program (Slice reader.SpannedSexpr))])
  (:cold) : String
  (match end
    [(slice metadata-node & _)
      (match (reader.sexpr-view metadata-node)
        [(List (slice (Sym key _) & _))
          (cond
            [(=
                (ci.intern-syntax-id-value key)
                (cbi.compiler-builtin-ctfe ":consume"))
              "parse: :consume has been removed; by-value parameters move non-Copy values"]
            [(=
                (ci.intern-syntax-id-value key)
                (cbi.compiler-builtin-ctfe ":invalidate"))
              "parse: :invalidate requires a runtime parameter"]
            [else
              (let
                [key-text : String
                  (compiler-parse-dispatch-syntax-id-text dispatch key)]
                (if (and
                  (> (string.string-length key-text) 0)
                  (= (string.string-ref key-text 0) ':'))
                  (str_cat.str-cat
                    "parse: unknown parameter metadata "
                    key-text)
                  (parse-kind-message
                    (MalformedForm)
                    "parse: malformed parameter metadata")))])]
        [(List (slice _ & _))
          (parse-kind-message
            (MalformedForm)
            "parse: malformed parameter metadata")]
        [_
          (parse-kind-message
            (MalformedForm)
            "parse: malformed parameter metadata")])]
    [_ (parse-kind-message (MalformedForm) "parse: malformed parameter")]))

(define (parse-ast-param
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]) : ResultAstParam
  (match (reader.sexpr-view s)
    [(List (slice (Sym first-name _) & rest))
      (if (=
        (ci.intern-syntax-id-value first-name)
        cbi.compiler-builtin-id-fix-comptime)
        (match rest
          [(slice (Sym name _) colon ty & end)
            (match end
              [(slice)
                (if (sexpr-colon? colon)
                  (let
                    [parsed-ty (try (parse-ast-type dispatch pools ty))]
                    (Ok
                      (ast.ast-comptime-param-id
                        (ci.intern-syntax-id-value name)
                        parsed-ty)))
                  (Err
                    (parse-kind-message
                      (MalformedForm)
                      "parse: expected ':' in parameter")))]
              [_ (Err (parse-ast-param-metadata-error dispatch end))])]
          [_
            (Err
              (parse-kind-message (MalformedForm) "parse: malformed parameter"))])
        (match rest
          [(slice colon ty & end)
            (if (sexpr-colon? colon)
              (let
                [parsed-ty (try (parse-ast-type dispatch pools ty))]
                (parse-ast-runtime-param-result
                  dispatch
                  pools
                  first-name
                  (& parsed-ty)
                  end))
              (Err
                (parse-kind-message
                  (MalformedForm)
                  "parse: expected ':' in parameter")))]
          [_
            (Err
              (parse-kind-message (MalformedForm) "parse: malformed parameter"))]))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed parameter"))]))

(define (ast-param-list-has-comptime? [params : (& params ast.AstParamList)]) : bool
  (ast-param-list-has-comptime-at? (& params)))

(define (ast-param-list-has-comptime-at? [params : (& params ast.AstParamList)]) : bool
  (for [index (iterator.range 0 (ast.ast-param-list-len params))]
    (match (ast.ast-param-list-get params index (ast.ast-param-fallback))
      [(Param _ _ is-comptime) (when is-comptime (return true))]))
  false)

(define (ast-macro-param-variadic? [param : (& ast.AstMacroParam)]) : bool
  (match param
    [(Param _ _ variadic _) variadic]))

(define (ast-macro-param-shape-delimited-variadic?
  [dispatch : sym_i64_env.SymI64Env]
  [param : (& ast.AstMacroParam)]) : bool
  (let
    [intern-state : ci.InternCompatState
      (compiler-parse-dispatch-intern-state dispatch)]
    (match param
      [(Param _ ty variadic _)
        (and
          variadic
          (match ty
            [(Var name)
              (=
                (ci.intern-compat-state-qualified-base-id intern-state name)
                cbi.compiler-builtin-id-fix-ExprBindingClause)]
            [_ false]))])))

(define (parse-ast-macro-type-kind-known? [name : ci.InternSyntaxId]) : bool
  (let
    [name-id : i64 (ci.intern-syntax-id-value name)]
    (or
      (= name-id (cbi.compiler-builtin-ctfe "i64"))
      (= name-id (cbi.compiler-builtin-ctfe "i32"))
      (= name-id (cbi.compiler-builtin-ctfe "i16"))
      (= name-id (cbi.compiler-builtin-ctfe "i8"))
      (= name-id (cbi.compiler-builtin-ctfe "u64"))
      (= name-id (cbi.compiler-builtin-ctfe "u32"))
      (= name-id (cbi.compiler-builtin-ctfe "u16"))
      (= name-id (cbi.compiler-builtin-ctfe "u8"))
      (= name-id (cbi.compiler-builtin-ctfe "f64"))
      (= name-id (cbi.compiler-builtin-ctfe "f32"))
      (= name-id (cbi.compiler-builtin-ctfe "bool"))
      (= name-id (cbi.compiler-builtin-ctfe "char"))
      (= name-id (cbi.compiler-builtin-ctfe "string"))
      (= name-id (cbi.compiler-builtin-ctfe "unit"))
      (= name-id (cbi.compiler-builtin-ctfe "never"))
      (= name-id (cbi.compiler-builtin-ctfe "array"))
      (= name-id (cbi.compiler-builtin-ctfe "dyn-array"))
      (= name-id (cbi.compiler-builtin-ctfe "function"))
      (= name-id (cbi.compiler-builtin-ctfe "tuple"))
      (= name-id (cbi.compiler-builtin-ctfe "struct"))
      (= name-id (cbi.compiler-builtin-ctfe "enum"))
      (= name-id (cbi.compiler-builtin-ctfe "str"))
      (= name-id (cbi.compiler-builtin-ctfe "ptr"))
      (= name-id (cbi.compiler-builtin-ctfe "mut-ptr"))
      (= name-id (cbi.compiler-builtin-ctfe "ref"))
      (= name-id (cbi.compiler-builtin-ctfe "mut-ref"))
      (= name-id (cbi.compiler-builtin-ctfe "region"))
      (= name-id (cbi.compiler-builtin-ctfe "type-var"))
      (= name-id (cbi.compiler-builtin-ctfe "box"))
      (= name-id (cbi.compiler-builtin-ctfe "slice"))
      (= name-id (cbi.compiler-builtin-ctfe "c-function"))
      (= name-id (cbi.compiler-builtin-ctfe "invalidate")))))

(define (parse-ast-macro-type-kind-error
  [operand-name : String]
  [detail : String]) : String
  (str_cat.str-cat
    "parse: macro type operand "
    operand-name
    " constraint :kind "
    detail))

(define (parse-ast-macro-type-kind-sexpr-contains-id?
  [s : (& program (Slice reader.SpannedSexpr))]
  [kind : ci.InternSyntaxId]) : bool
  (match s
    [(slice (Sym found _) & tail)
      (or
        (ci.intern-syntax-id-eq? found kind)
        (parse-ast-macro-type-kind-sexpr-contains-id? tail kind))]
    [_ false]))

(define (parse-ast-macro-type-kind-list-count
  [dispatch : sym_i64_env.SymI64Env]
  [operand-name : String]
  [s : (& program (Slice reader.SpannedSexpr))]) : ResultAstMacroTypeKindCount
  (match s
    [(slice) (Ok 0)]
    [(slice (Sym kind-name _) & tail)
      (if (parse-ast-macro-type-kind-known? kind-name)
        (let
          [count
            (try
              (parse-ast-macro-type-kind-list-count
                dispatch
                (compiler-parse-place-shared-view operand-name)
                tail))]
          (if (parse-ast-macro-type-kind-sexpr-contains-id? tail kind-name)
            (Err
              (parse-ast-macro-type-kind-error
                operand-name
                (str_cat.str-cat
                  "has duplicate kind "
                  (compiler-parse-dispatch-syntax-id-text dispatch kind-name))))
            (Ok (+ count 1))))
        (Err
          (parse-ast-macro-type-kind-error
            operand-name
            (str_cat.str-cat
              "has unknown kind "
              (compiler-parse-dispatch-syntax-id-text dispatch kind-name)))))]
    [(slice _ & _)
      (Err
        (parse-ast-macro-type-kind-error
          operand-name
          "expects unquoted kind names"))]))

(define (parse-ast-macro-type-kind-list-fill!
  [out : (&mut out ast.AstMacroTypeKindList)]
  [s : (& program (Slice reader.SpannedSexpr))]
  [index : i64]) : unit
  (match s
    [(slice (Sym kind-name _) & tail)
      (ast.ast-macro-type-kind-list-set!
        out
        index
        (ci.intern-syntax-id-value kind-name))
      (parse-ast-macro-type-kind-list-fill! out tail (+ index 1))]
    [_ unit]))

(define (parse-ast-macro-type-kind-list
  [dispatch : sym_i64_env.SymI64Env]
  [operand-name : String]
  [s : (& program (Slice reader.SpannedSexpr))]) : ResultAstMacroTypeKindList
  (let
    [count (try (parse-ast-macro-type-kind-list-count dispatch operand-name s))]
    [out : ast.AstMacroTypeKindList
      (ast.ast-macro-type-kind-list-with-length count)]
    (parse-ast-macro-type-kind-list-fill! (&mut out) s 0)
    (Ok out)))

(define (parse-ast-macro-type-kind-constraint
  [dispatch : sym_i64_env.SymI64Env]
  [operand-name : String]
  [s : reader.SpannedSexpr]) : ResultAstMacroTypeKindList
  (match (reader.sexpr-view s)
    [(List (slice (Sym tag _) & tail))
      (if (=
        (ci.intern-syntax-id-value tag)
        (cbi.compiler-builtin-ctfe ":kind"))
        (match tail
          [(slice)
            (Err
              (parse-ast-macro-type-kind-error
                operand-name
                "requires at least one kind"))]
          [(slice _ & _)
            (parse-ast-macro-type-kind-list dispatch operand-name tail)])
        (Err
          (str_cat.str-cat
            "parse: macro type operand "
            operand-name
            " has unknown constraint form "
            (compiler-parse-dispatch-syntax-id-text dispatch tag))))]
    [_ (Err (parse-ast-macro-type-kind-error operand-name "is malformed"))]))

(define (parse-ast-macro-type-operand? [ty : (& ast.AstType)]) : bool
  (match ty
    [(Var name) (= name cbi.compiler-builtin-id-fix-type)]
    [_ false]))

(define (parse-ast-macro-param-after-type
  [dispatch : sym_i64_env.SymI64Env]
  [name : ci.InternSyntaxId]
  [parsed-ty : (& ast.AstType)]
  [rest : (& program (Slice reader.SpannedSexpr))]) : ResultAstMacroParam
  (let
    [name-id : i64 (ci.intern-syntax-id-value name)]
    [name-text : String (compiler-parse-dispatch-syntax-id-text dispatch name)]
    (match rest
      [(slice) (Ok (ast.ast-macro-param name-id parsed-ty false))]
      [(slice suffix & suffix-rest)
        (match (reader.sexpr-view suffix)
          [(Sym suffix-name)
            (if (=
              (ci.intern-syntax-id-value suffix-name)
              (cbi.compiler-builtin-ctfe "..."))
              (match suffix-rest
                [(slice) (Ok (ast.ast-macro-param name-id parsed-ty true))]
                [_
                  (Err
                    (parse-kind-message
                      (MalformedForm)
                      "parse: malformed macro operand"))])
              (Err
                (parse-kind-message
                  (MalformedForm)
                  "parse: malformed macro operand")))]
          [(List (slice _ & _))
            (if (parse-ast-macro-type-operand? parsed-ty)
              (match suffix-rest
                [(slice)
                  (let
                    [type-kinds
                      (try
                        (parse-ast-macro-type-kind-constraint
                          dispatch
                          name-text
                          suffix))]
                    (Ok
                      (ast.ast-macro-param-with-type-kinds
                        name-id
                        (owned_view.compiler-owned-reference-shared-view
                          parsed-ty)
                        false
                        type-kinds)))]
                [(slice (Sym dots-name _) & after-dots)
                  (if (and
                    (=
                      (ci.intern-syntax-id-value dots-name)
                      (cbi.compiler-builtin-ctfe "..."))
                    (match after-dots
                      [(slice) true]
                      [_ false]))
                    (Err
                      (parse-ast-macro-type-kind-error
                        name-text
                        "is not legal on variadic operands"))
                    (Err
                      (parse-ast-macro-type-kind-error
                        name-text
                        "allows only one constraint form")))]
                [_
                  (Err
                    (parse-ast-macro-type-kind-error
                      name-text
                      "allows only one constraint form"))])
              (Err
                (str_cat.str-cat
                  "parse: macro operand "
                  name-text
                  " constraint :kind is only legal on fixed type operands")))]
          [_
            (Err
              (parse-kind-message
                (MalformedForm)
                "parse: malformed macro operand"))])])))

(define (parse-ast-macro-param
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]) : ResultAstMacroParam
  (match (reader.sexpr-view s)
    [(List (slice (Sym name _) & rest))
      (if (=
        (ci.intern-syntax-id-value name)
        cbi.compiler-builtin-id-fix-comptime)
        (Err "parse: defmacro operands are already compile-time")
        (match rest
          [(slice colon ty & rest3)
            (if (sexpr-colon? colon)
              (let
                [parsed-ty (try (parse-ast-type dispatch pools ty))]
                (parse-ast-macro-param-after-type
                  dispatch
                  name
                  (& parsed-ty)
                  rest3))
              (Err
                (parse-kind-message
                  (MalformedForm)
                  "parse: expected ':' in macro operand")))]
          [_
            (Err
              (parse-kind-message
                (MalformedForm)
                "parse: malformed macro operand"))]))]
    [_
      (Err
        (parse-kind-message (MalformedForm) "parse: malformed macro operand"))]))

(define (parse-ast-macro-param-list
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : (& program (Slice reader.SpannedSexpr))]) : ResultAstMacroParamList
  (let
    [out : ast.AstMacroParamList (ast.ast-macro-param-list-new)]
    [_ (try (parse-ast-macro-param-list-into dispatch pools s (&mut out)))]
    (Ok out)))

(define (parse-ast-macro-param-list-into
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : (& program (Slice reader.SpannedSexpr))]
  [out : (&mut out ast.AstMacroParamList)]) : ResultAstMacroParamListBuild
  (match s
    [(slice) Ok]
    [(slice head & tail)
      (let
        [parsed-head (try (parse-ast-macro-param dispatch pools head))]
        (if (ast-macro-param-variadic? (& parsed-head))
          (match tail
            [(slice)
              (ast.ast-macro-param-list-push out parsed-head)
              Ok]
            [_
              (if (ast-macro-param-shape-delimited-variadic?
                dispatch
                (& parsed-head))
                (begin
                  (ast.ast-macro-param-list-push out parsed-head)
                  (parse-ast-macro-param-list-into dispatch pools tail out))
                (Err
                  "parse: only ExprBindingClause macro operands may be variadic before a later operand"))])
          (begin
            (ast.ast-macro-param-list-push out parsed-head)
            (parse-ast-macro-param-list-into dispatch pools tail out))))]))

(define (parse-ast-param-list
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]) : ResultAstParamList
  (let
    [out : ast.AstParamList (ast.ast-param-list-new)]
    [_ (try (parse-ast-param-list-into dispatch pools s (&mut out)))]
    (Ok out)))

(define (parse-ast-param-list-into
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]
  [out : (&mut out ast.AstParamList)]) : ResultAstParamListBuild
  (match (reader.sexpr-view s)
    [(List items) (parse-ast-param-list-into-items dispatch pools items out)]
    [_
      (Err
        (parse-kind-message (MalformedForm) "parse: malformed parameter list"))]))

(define (parse-ast-param-list-into-items
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : (& program (Slice reader.SpannedSexpr))]
  [out : (&mut out ast.AstParamList)]) : ResultAstParamListBuild
  (match s
    [(slice) Ok]
    [(slice head & tail)
      (let
        [parsed-head (try (parse-ast-param dispatch pools head))]
        (ast.ast-param-list-push out parsed-head)
        (parse-ast-param-list-into-items dispatch pools tail out))]))

(define (compiler-parse-semantic-param-items-origin!
  [dispatch : sym_i64_env.SymI64Env]
  [items : (& program (Slice reader.SpannedSexpr))]) : unit
  (match items
    [(slice head & tail)
      (if (sexpr-colon? head)
        (match tail
          [(slice ty-node & _)
            (compiler-parse-semantic-type-origins! dispatch ty-node)]
          [_ unit])
        (compiler-parse-semantic-param-items-origin! dispatch tail))]
    [_ unit]))

(define (compiler-parse-semantic-param-origin!
  [dispatch : sym_i64_env.SymI64Env]
  [item : reader.SpannedSexpr]) : unit
  (match (reader.spanned-sexpr-view item)
    [(BracketList items _)
      (when
        compiler-parse-semantic-binding-origin-capture-active
        (match items
          [(slice name & rest)
            (if (match (reader.sexpr-view name)
              [(Sym id)
                (=
                  (ci.intern-syntax-id-value id)
                  cbi.compiler-builtin-id-fix-comptime)]
              [_ false])
              (match rest
                [(slice binding & _)
                  (compiler-parse-semantic-token-origin!
                    dispatch
                    binding
                    CompilerParseSemanticOriginKind.BindingDefinition)]
                [_ unit])
              (compiler-parse-semantic-token-origin!
                dispatch
                name
                CompilerParseSemanticOriginKind.BindingDefinition))]
          [_ unit]))
      (compiler-parse-semantic-param-items-origin! dispatch items)]
    [_ unit]))

(define (compiler-parse-semantic-param-list-origins!
  [dispatch : sym_i64_env.SymI64Env]
  [items : reader.SpannedSexpr]) : unit
  (compiler-parse-semantic-param-list-origins!-items
    dispatch
    (reader.spanned-sexpr-items items)))

(define (compiler-parse-semantic-param-list-origins!-items
  [dispatch : sym_i64_env.SymI64Env]
  [items : (& program (Slice reader.SpannedSexpr))]) : unit
  (match items
    [(slice) unit]
    [(slice head & tail)
      (compiler-parse-semantic-param-origin! dispatch head)
      (compiler-parse-semantic-param-list-origins!-items dispatch tail)]))

(define (parse-ast-field-cleanup
  [dispatch : sym_i64_env.SymI64Env]
  [s : reader.SpannedSexpr]) : ResultAstFieldCleanup
  (match (reader.sexpr-view s)
    [(List (slice (Sym key _) & tail))
      (cond
        [(=
            (ci.intern-syntax-id-value key)
            (cbi.compiler-builtin-ctfe ":cleanup"))
          (match tail
            [(slice (Sym cleanup-fn _))
              (Ok (ast.ast-field-cleanup-fn-id cleanup-fn))]
            [_
              (Err
                (parse-kind-message
                  (MalformedForm)
                  "parse: malformed field :cleanup metadata"))])]
        [(=
            (ci.intern-syntax-id-value key)
            (cbi.compiler-builtin-ctfe ":owned"))
          (match tail
            [(slice) (Ok (Owned))]
            [_
              (Err
                (parse-kind-message
                  (MalformedForm)
                  "parse: malformed field :owned metadata"))])]
        [(compiler-parse-metadata-key? dispatch key)
          (Err
            (str_cat.str-cat
              "parse: unknown field metadata "
              (compiler-parse-dispatch-syntax-id-text dispatch key)))]
        [else
          (Err
            (parse-kind-message
              (MalformedForm)
              "parse: malformed field cleanup metadata"))])]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed field cleanup metadata"))]))

(define (parse-ast-variant-payload-cleanup
  [dispatch : sym_i64_env.SymI64Env]
  [s : reader.SpannedSexpr]) : ResultAstVariantPayloadCleanup
  (match (reader.sexpr-view s)
    [(List (slice (Sym key _) & tail))
      (cond
        [(=
            (ci.intern-syntax-id-value key)
            (cbi.compiler-builtin-ctfe ":cleanup"))
          (match tail
            [(slice (Sym cleanup-fn _))
              (Ok (ast.ast-variant-payload-cleanup-fn-id cleanup-fn))]
            [_
              (Err
                (parse-kind-message
                  (MalformedForm)
                  "parse: malformed enum payload :cleanup metadata"))])]
        [(=
            (ci.intern-syntax-id-value key)
            (cbi.compiler-builtin-ctfe ":owned"))
          (match tail
            [(slice) (Ok (Owned))]
            [_
              (Err
                (parse-kind-message
                  (MalformedForm)
                  "parse: malformed enum payload :owned metadata"))])]
        [(compiler-parse-metadata-key? dispatch key)
          (Err
            (str_cat.str-cat
              "parse: unknown enum payload metadata "
              (compiler-parse-dispatch-syntax-id-text dispatch key)))]
        [else
          (Err
            (parse-kind-message
              (MalformedForm)
              "parse: malformed enum payload cleanup metadata"))])]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed enum payload cleanup metadata"))]))

(define (parse-ast-field-def
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]
  [allow-cleanup : bool]
  [allow-align : bool]) : ResultAstFieldParts
  (match (reader.sexpr-view s)
    [(List (slice (Sym name _) ty & rest))
      (let
        [parsed-ty (try (parse-ast-type dispatch pools ty))]
        (parse-ast-field-metadata
          dispatch
          name
          (& parsed-ty)
          rest
          allow-cleanup
          allow-align
          false
          (No)
          false
          0))]
    [_
      (Err
        (parse-kind-message (MalformedForm) "parse: malformed field definition"))]))

;; Each field marker may appear once. Opacity composes with a cleanup marker
;; in a cleanup struct or with declared alignment in a repr-c struct.
(define (parse-ast-field-metadata
  [dispatch : sym_i64_env.SymI64Env]
  [name : ci.InternSyntaxId]
  [ty : (& ast.AstType)]
  [items : (& program (Slice reader.SpannedSexpr))]
  [allow-cleanup : bool]
  [allow-align : bool]
  [opaque? : bool]
  [cleanup : ast.AstFieldCleanup]
  [seen-cleanup : bool]
  [align : i64]) : ResultAstFieldParts
  (match items
    [(slice)
      (Ok
        (ast.ast-field-def-with-opacity-id
          name
          (owned_view.compiler-owned-reference-shared-view ty)
          cleanup
          opaque?)
        align)]
    [(slice meta & rest)
      (cond
        [(parse-ast-field-meta-key? meta (cbi.compiler-builtin-ctfe ":opaque"))
          (match (reader.sexpr-view meta)
            [(List (slice _))
              (if opaque?
                (parse-ast-field-metadata-error
                  dispatch
                  meta
                  "parse: duplicate field :opaque metadata")
                (parse-ast-field-metadata
                  dispatch
                  name
                  ty
                  rest
                  allow-cleanup
                  allow-align
                  true
                  cleanup
                  seen-cleanup
                  align))]
            [_
              (parse-ast-field-metadata-error
                dispatch
                meta
                "parse: field :opaque expects no arguments")])]
        [(parse-ast-align-metadata? meta)
          (cond
            [(not allow-align)
              (parse-ast-field-metadata-error
                dispatch
                meta
                "parse: field :align metadata requires struct (:repr c) metadata")]
            [(> align 0)
              (parse-ast-field-metadata-error
                dispatch
                meta
                "parse: duplicate field :align metadata")]
            [else
              (match (parse-ast-declared-align-form
                meta
                "parse: malformed field :align metadata")
                [(Ok parsed-align)
                  (parse-ast-field-metadata
                    dispatch
                    name
                    ty
                    rest
                    allow-cleanup
                    allow-align
                    opaque?
                    cleanup
                    seen-cleanup
                    parsed-align)]
                [(Err message)
                  (parse-ast-field-metadata-error dispatch meta message)])])]
        [else
          (cond
            [(not allow-cleanup)
              (Err
                "parse: field cleanup metadata requires struct :cleanup metadata")]
            [seen-cleanup (Err "parse: duplicate field cleanup metadata")]
            [else
              (let
                [parsed-cleanup (try (parse-ast-field-cleanup dispatch meta))]
                (parse-ast-field-metadata
                  dispatch
                  name
                  ty
                  rest
                  allow-cleanup
                  allow-align
                  opaque?
                  parsed-cleanup
                  true
                  align))])])]))

;; Locate the diagnostic at the field metadata form.
(define (parse-ast-field-metadata-error
  [dispatch : sym_i64_env.SymI64Env]
  [form : reader.SpannedSexpr]
  [message : String]) : ResultAstFieldParts
  (parse-ast-error-span-note! dispatch (reader.spanned-sexpr-span form))
  (Err message))

;; Whether `meta` is an `(:align ...)` form.
(define (parse-ast-align-metadata? [meta : reader.SpannedSexpr]) : bool
  (parse-ast-field-meta-key? meta (cbi.compiler-builtin-ctfe ":align")))

(define (parse-ast-field-meta-key? [meta : reader.SpannedSexpr] [id : i64]) : bool
  (match (reader.sexpr-view meta)
    [(List (slice (Sym key _) & _)) (= (ci.intern-syntax-id-value key) id)]
    [_ false]))

;; `(:align N)` takes one integer literal, a power of two from 1 through the
;; shared cap. Whether it weakens the natural alignment is a layout question
;; that typecheck answers once every field type is known.
(define (parse-ast-declared-align-form
  [form : reader.SpannedSexpr]
  [malformed : String]) : ResultAstDeclaredAlign
  (match (reader.sexpr-view form)
    [(List (slice _ (Int value _ _)))
      (if (ast.ast-declared-align-valid? value)
        (Ok value)
        (Err "parse: :align value must be a power of two from 1 through 4096"))]
    [_ (Err (parse-kind-message (MalformedForm) malformed))]))

;; The aggregate marker word bit of a zero-argument marker KEY: 1 for
;; :must-use, 2 for :opaque (#6999), else 0.
(define (compiler-parse-aggregate-marker-bit [key : ci.InternSyntaxId]) : i64
  (let
    [value : i64 (ci.intern-syntax-id-value key)]
    (cond
      [(= value (cbi.compiler-builtin-ctfe ":must-use")) 1]
      [(= value (cbi.compiler-builtin-ctfe ":opaque")) 2]
      [else 0])))

(define (compiler-parse-metadata-key?
  [dispatch : sym_i64_env.SymI64Env]
  [name-id : ci.InternSyntaxId]) : bool
  ;; Unknown metadata is a genuinely prefix-bearing diagnostic boundary. All
  ;; recognized fixed keys are classified by ID before reaching this helper.
  (let
    [name : String (compiler-parse-dispatch-syntax-id-text dispatch name-id)]
    (and (> (string.string-length name) 0) (= (string.string-ref name 0) ':'))))

(define (parse-ast-aggregate-lifetimes-tail
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [tail : reader.SpannedSexpr]) : ResultAstLifetimeList
  (parse-ast-lifetime-list-nonempty
    dispatch
    pools
    tail
    "parse: :lifetimes metadata expects at least one lifetime identifier"))

(define (parse-ast-defstruct-repr-tail
  [dispatch : sym_i64_env.SymI64Env]
  [tail : reader.SpannedSexpr]) : ResultAstStructRepr
  (match (reader.sexpr-view tail)
    [(List (slice (Sym name _)))
      (if (= (ci.intern-syntax-id-value name) cbi.compiler-builtin-id-fix-c)
        (Ok (ast.ast-struct-repr-c))
        (if (=
          (ci.intern-syntax-id-value name)
          (cbi.compiler-builtin-ctfe "packed"))
          (Err "parse: packed repr is reserved")
          (Err
            (str_cat.str-cat
              "parse: unknown struct repr "
              (compiler-parse-dispatch-syntax-id-text dispatch name)))))]
    [_
      (Err
        (parse-kind-message (MalformedForm) "parse: malformed :repr metadata"))]))

(define (parse-ast-defstruct-cleanup-tail [tail : reader.SpannedSexpr]) : ResultAstStructCleanup
  (match (reader.sexpr-view tail)
    [(List (slice (Sym cleanup-fn _)))
      (Ok (ast.ast-struct-cleanup-fn-id cleanup-fn))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed defstruct :cleanup metadata"))]))

(define (parse-ast-defenum-cleanup-tail [tail : reader.SpannedSexpr]) : ResultAstEnumCleanup
  (match (reader.sexpr-view tail)
    [(List (slice (Sym cleanup-fn _)))
      (Ok (ast.ast-enum-cleanup-fn-id cleanup-fn))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed defenum :cleanup metadata"))]))

(define (compiler-parse-semantic-field-definition-origins!
  [dispatch : sym_i64_env.SymI64Env]
  [items : reader.SpannedSexpr]) : unit
  (match (reader.spanned-sexpr-view items)
    [(List (slice name-node & tail-items) _)
      (match (reader.spanned-sexpr-view name-node)
        [(Sym name span)
          (compiler-parse-semantic-origin-push-components!
            name
            span
            (ModulePath)
            (StructFieldDefinition))]
        [_ unit])
      (match tail-items
        [(slice ty-node & _)
          (compiler-parse-semantic-type-origins! dispatch ty-node)]
        [_ unit])]
    [_ unit]))

;; A struct-level `(:align N)` error is located at the offending form.
(define (parse-ast-defstruct-align-error
  [dispatch : sym_i64_env.SymI64Env]
  [form : reader.SpannedSexpr]
  [message : String]) : ResultAstStructDefParts
  (parse-ast-error-span-note! dispatch (reader.spanned-sexpr-span form))
  (Err message))

(define (parse-ast-defstruct-field-item
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [head : reader.SpannedSexpr]
  [tail : (& program (Slice reader.SpannedSexpr))]
  [lifetimes : (& ast.AstLifetimeList)]
  [repr : (& ast.AstStructRepr)]
  [cleanup : ast.AstStructCleanup]
  [markers : i64]
  [align : i64]
  [fields : ast.AstFieldDefList]
  [seen-lifetimes : bool]
  [seen-repr : bool]
  [seen-cleanup : bool]) : ResultAstStructDefParts
  (let
    [field-repr
      (try
        (parse-ast-defstruct-resolve-repr
          (owned_view.compiler-owned-reference-shared-view repr)
          align))]
    (match (parse-ast-field-def
      dispatch
      pools
      head
      (ast.ast-struct-cleanup? cleanup)
      (ast.ast-struct-repr-c? (& field-repr)))
      [(Ok parsed-field field-align)
        (let
          [field-index : i64 fields.len]
          [next-fields : ast.AstFieldDefList fields]
          [next-markers : i64
            (ast.ast-struct-markers-with-field markers (& parsed-field))]
          (match (reader.spanned-sexpr-view head)
            [(BracketList _ _)
              (let
                [items (reader.spanned-sexpr-drop head 0)]
                (compiler-parse-semantic-field-definition-origins!
                  dispatch
                  items))]
            [(List (slice _ & _) _)
              (compiler-parse-semantic-field-definition-origins! dispatch head)]
            [_ unit])
          (ast.ast-field-def-list-push (&mut next-fields) parsed-field)
          (reader.sp-node-push
            (reader.spanned-sexpr-empty (reader.spanned-sexpr-span head)))
          (parse-ast-defstruct-items
            dispatch
            pools
            tail
            (owned_view.compiler-owned-reference-shared-view lifetimes)
            (&
              (ast.ast-struct-repr-with-field-align
                field-repr
                field-index
                field-align))
            cleanup
            next-markers
            0
            next-fields
            seen-lifetimes
            seen-repr
            seen-cleanup
            true))]
      [(Err message) (Err message)])))

;; Struct metadata is order-independent, so a struct-level `(:align N)` joins
;; `(:repr c)` only once every metadata form before the fields has been read.
;; A pending alignment of 0 leaves the repr unchanged.
(define (parse-ast-defstruct-align-needs-repr-c) : String
  "parse: defstruct :align metadata requires (:repr c) metadata")

;; Note the span of the first `(:align ...)` item before the fields.
(define (parse-ast-defstruct-note-align-form!
  [dispatch : sym_i64_env.SymI64Env]
  [items : (& program (Slice reader.SpannedSexpr))]) : unit
  (match items
    [(slice head & tail)
      (if (parse-ast-align-metadata? head)
        (parse-ast-error-span-note! dispatch (reader.spanned-sexpr-span head))
        (parse-ast-defstruct-note-align-form! dispatch tail))]
    [_ unit]))

(define (parse-ast-defstruct-resolve-repr
  [repr : ast.AstStructRepr]
  [align : i64]) : ResultAstStructRepr
  (cond
    [(= align 0) (Ok repr)]
    [(ast.ast-struct-repr-c? (& repr))
      (Ok
        (match repr
          [(C _ fields) (C align fields)]
          [(Default) Default]))]
    [else (Err (parse-ast-defstruct-align-needs-repr-c))]))

(define (parse-ast-defstruct-items
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [items : (& program (Slice reader.SpannedSexpr))]
  [lifetimes : ast.AstLifetimeList]
  [repr : (& ast.AstStructRepr)]
  [cleanup : ast.AstStructCleanup]
  [markers : i64]
  [align : i64]
  [fields : ast.AstFieldDefList]
  [seen-lifetimes : bool]
  [seen-repr : bool]
  [seen-cleanup : bool]
  [seen-field : bool]) : ResultAstStructDefParts
  (match items
    [(slice)
      (let
        [final-repr
          (try
            (parse-ast-defstruct-resolve-repr
              (owned_view.compiler-owned-reference-shared-view repr)
              align))]
        (Ok lifetimes final-repr cleanup markers fields))]
    [(slice head & tail)
      (match (reader.sexpr-view head)
        [(List (slice (Sym key _) & _))
          (let
            [after-key (reader.spanned-sexpr-drop head 1)]
            (cond
              [(=
                  (ci.intern-syntax-id-value key)
                  (cbi.compiler-builtin-ctfe ":lifetimes"))
                (if seen-field
                  (Err
                    (parse-kind-message
                      (MalformedForm)
                      "parse: defstruct metadata must appear before fields"))
                  (if seen-lifetimes
                    (Err "parse: duplicate defstruct :lifetimes metadata")
                    (let
                      [next-lifetimes
                        (try
                          (parse-ast-aggregate-lifetimes-tail
                            dispatch
                            pools
                            after-key))]
                      (parse-ast-defstruct-items
                        dispatch
                        pools
                        tail
                        next-lifetimes
                        repr
                        cleanup
                        markers
                        align
                        fields
                        true
                        seen-repr
                        seen-cleanup
                        false))))]
              [(=
                  (ci.intern-syntax-id-value key)
                  (cbi.compiler-builtin-ctfe ":repr"))
                (if seen-field
                  (Err
                    (parse-kind-message
                      (MalformedForm)
                      "parse: defstruct metadata must appear before fields"))
                  (if seen-repr
                    (Err "parse: duplicate defstruct :repr metadata")
                    (let
                      [next-repr
                        (try (parse-ast-defstruct-repr-tail dispatch after-key))]
                      (if (and
                        (ast.ast-struct-repr-c? (& next-repr))
                        (ast.ast-struct-cleanup? cleanup))
                        (Err
                          "parse: defstruct cannot combine :repr c with :cleanup metadata")
                        (parse-ast-defstruct-items
                          dispatch
                          pools
                          tail
                          lifetimes
                          (& next-repr)
                          cleanup
                          markers
                          align
                          fields
                          seen-lifetimes
                          true
                          seen-cleanup
                          false)))))]
              [(=
                  (ci.intern-syntax-id-value key)
                  (cbi.compiler-builtin-ctfe ":cleanup"))
                (if seen-field
                  (Err
                    (parse-kind-message
                      (MalformedForm)
                      "parse: defstruct metadata must appear before fields"))
                  (if seen-cleanup
                    (Err "parse: duplicate defstruct :cleanup metadata")
                    (let
                      [next-cleanup
                        (try (parse-ast-defstruct-cleanup-tail after-key))]
                      (if (ast.ast-struct-repr-c? repr)
                        (Err
                          "parse: defstruct cannot combine :repr c with :cleanup metadata")
                        (parse-ast-defstruct-items
                          dispatch
                          pools
                          tail
                          lifetimes
                          repr
                          next-cleanup
                          markers
                          align
                          fields
                          seen-lifetimes
                          seen-repr
                          true
                          false)))))]
              [(=
                  (ci.intern-syntax-id-value key)
                  (cbi.compiler-builtin-ctfe ":align"))
                (cond
                  [seen-field
                    (parse-ast-defstruct-align-error
                      dispatch
                      head
                      (parse-kind-message
                        (MalformedForm)
                        "parse: defstruct metadata must appear before fields"))]
                  [(> align 0)
                    (parse-ast-defstruct-align-error
                      dispatch
                      head
                      "parse: duplicate defstruct :align metadata")]
                  [else
                    (match (parse-ast-declared-align-form
                      head
                      "parse: malformed defstruct :align metadata")
                      [(Ok next-align)
                        (parse-ast-defstruct-items
                          dispatch
                          pools
                          tail
                          lifetimes
                          repr
                          cleanup
                          markers
                          next-align
                          fields
                          seen-lifetimes
                          seen-repr
                          seen-cleanup
                          false)]
                      [(Err message)
                        (parse-ast-defstruct-align-error dispatch head message)])])]
              [(> (compiler-parse-aggregate-marker-bit key) 0)
                (let
                  [bit : i64 (compiler-parse-aggregate-marker-bit key)]
                  (if seen-field
                    (Err
                      (parse-kind-message
                        (MalformedForm)
                        "parse: defstruct metadata must appear before fields"))
                    (if (not (= (bit-and markers bit) 0))
                      (Err
                        (str_cat.str-cat
                          "parse: duplicate defstruct "
                          (compiler-parse-dispatch-syntax-id-text dispatch key)
                          " metadata"))
                      (match (reader.sexpr-view after-key)
                        [(List (slice))
                          (parse-ast-defstruct-items
                            dispatch
                            pools
                            tail
                            lifetimes
                            repr
                            cleanup
                            (+ markers bit)
                            align
                            fields
                            seen-lifetimes
                            seen-repr
                            seen-cleanup
                            false)]
                        [_
                          (Err
                            (str_cat.str-cat
                              (parse-kind-message (MalformedForm) "parse: ")
                              (compiler-parse-dispatch-syntax-id-text
                                dispatch
                                key)
                              " metadata takes no arguments"))]))))]
              [(compiler-parse-metadata-key? dispatch key)
                (if seen-field
                  (Err
                    (parse-kind-message
                      (MalformedForm)
                      "parse: defstruct metadata must appear before fields"))
                  (if (=
                    (ci.intern-syntax-id-value key)
                    (cbi.compiler-builtin-ctfe ":packed"))
                    (Err "parse: packed repr is reserved")
                    (Err
                      (str_cat.str-cat
                        "parse: unknown defstruct metadata "
                        (compiler-parse-dispatch-syntax-id-text dispatch key)))))]
              [else
                (parse-ast-defstruct-field-item
                  dispatch
                  pools
                  head
                  tail
                  (& lifetimes)
                  repr
                  cleanup
                  markers
                  align
                  fields
                  seen-lifetimes
                  seen-repr
                  seen-cleanup)]))]
        [_
          (parse-ast-defstruct-field-item
            dispatch
            pools
            head
            tail
            (& lifetimes)
            repr
            cleanup
            markers
            align
            fields
            seen-lifetimes
            seen-repr
            seen-cleanup)])]))

(define (compiler-parse-metadata-sexpr?
  [dispatch : sym_i64_env.SymI64Env]
  [s : reader.SpannedSexpr]) : bool
  (match (reader.sexpr-view s)
    [(List (slice (Sym key _) & _)) (compiler-parse-metadata-key? dispatch key)]
    [_ false]))

(define (parse-ast-variant-payload-parts
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]
  [allow-cleanup : bool]) : ResultAstVariantPayloadParts
  (match (reader.sexpr-view s)
    [(List (slice))
      (Ok (ast.ast-type-list-new) (ast.ast-variant-payload-cleanup-list-new))]
    [(List (slice ty-node & _))
      (let
        [rest (reader.spanned-sexpr-drop s 1)]
        [ty-form : reader.SpannedSexpr ty-node]
        [rest-form : reader.SpannedSexpr rest]
        (if (compiler-parse-metadata-sexpr? dispatch ty-form)
          (Err
            "parse: enum payload cleanup metadata must follow a payload type")
          (let
            [parsed-ty (try (parse-ast-type dispatch pools ty-form))]
            (match (reader.sexpr-view rest-form)
              [(List (slice))
                (Ok
                  (ast.ast-type-cons-with-pools
                    pools
                    (& parsed-ty)
                    (& (ast.ast-type-list-new)))
                  (ast.ast-variant-payload-cleanup-cons
                    (No)
                    (& (ast.ast-variant-payload-cleanup-list-new))))]
              [(List (slice cleanup-node & _))
                (let
                  [after-cleanup (reader.spanned-sexpr-drop rest-form 1)]
                  [cleanup-form : reader.SpannedSexpr cleanup-node]
                  (if (compiler-parse-metadata-sexpr? dispatch cleanup-form)
                    (if allow-cleanup
                      (let
                        [parsed-cleanup
                          (try
                            (parse-ast-variant-payload-cleanup
                              dispatch
                              cleanup-form))]
                        (match (parse-ast-variant-payload-parts
                          dispatch
                          pools
                          after-cleanup
                          allow-cleanup)
                          [(Ok parsed-rest cleanup-rest)
                            (Ok
                              (ast.ast-type-cons-with-pools
                                pools
                                (& parsed-ty)
                                (& parsed-rest))
                              (ast.ast-variant-payload-cleanup-cons
                                parsed-cleanup
                                (& cleanup-rest)))]
                          [(Err message) (Err message)]))
                      (Err
                        "parse: enum payload cleanup metadata requires enum :cleanup metadata"))
                    (match (parse-ast-variant-payload-parts
                      dispatch
                      pools
                      rest-form
                      allow-cleanup)
                      [(Ok parsed-rest cleanup-rest)
                        (Ok
                          (ast.ast-type-cons-with-pools
                            pools
                            (& parsed-ty)
                            (& parsed-rest))
                          (ast.ast-variant-payload-cleanup-cons
                            (No)
                            (& cleanup-rest)))]
                      [(Err message) (Err message)])))]
              [_
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: malformed enum payload list"))]))))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed enum payload list"))]))

(define (parse-ast-variant-def
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]
  [allow-cleanup : bool]) : ResultAstVariantDef
  (match (reader.sexpr-view s)
    [(List (slice (Sym name _) & _))
      (let
        [fields (reader.spanned-sexpr-drop s 1)]
        (if (compiler-parse-metadata-key? dispatch name)
          (if (=
            (ci.intern-syntax-id-value name)
            (cbi.compiler-builtin-ctfe ":cleanup"))
            (Err
              (parse-kind-message
                (MalformedForm)
                "parse: defenum metadata must appear before variants"))
            (Err
              (str_cat.str-cat
                "parse: unknown defenum metadata "
                (compiler-parse-dispatch-syntax-id-text dispatch name))))
          (match (parse-ast-variant-payload-parts
            dispatch
            pools
            fields
            allow-cleanup)
            [(Ok parsed-fields parsed-cleanups)
              (Ok
                (ast.ast-variant-def-id
                  (ci.intern-syntax-id-value name)
                  parsed-fields
                  parsed-cleanups))]
            [(Err message) (Err message)])))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed variant definition"))]))

(define (parse-ast-dispatch-isa
  [dispatch : sym_i64_env.SymI64Env]
  [name : ci.InternSyntaxId]) : ResultAstDispatchIsa
  (let
    [name-id : i64 (ci.intern-syntax-id-value name)]
    (cond
      [(= name-id (cbi.compiler-builtin-ctfe "scalar")) (Ok (Scalar))]
      [(= name-id (cbi.compiler-builtin-ctfe "avx2")) (Ok (Avx2))]
      [(= name-id (cbi.compiler-builtin-ctfe "avx512")) (Ok (Avx512))]
      [else
        (Err
          (str_cat.str-cat
            "parse: unknown defdispatch ISA "
            (compiler-parse-dispatch-syntax-id-text dispatch name)))])))

(define (parse-ast-dispatch-variant
  [dispatch : sym_i64_env.SymI64Env]
  [s : reader.SpannedSexpr]) : ResultAstDispatchVariant
  (match (reader.spanned-sexpr-view s)
    [(List (slice (Sym isa-name _) (Sym fn-name fn-span)) _)
      (let
        [isa (try (parse-ast-dispatch-isa dispatch isa-name))]
        (compiler-parse-semantic-origin-push-components!
          fn-name
          fn-span
          (ModulePath)
          (DispatchFunction))
        (Ok (Variant isa (ci.intern-syntax-id-value fn-name))))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed defdispatch variant"))]))

(define (parse-ast-dispatch-variant-list-into
  [dispatch : sym_i64_env.SymI64Env]
  [variants : (& program (Slice reader.SpannedSexpr))]
  [out : (&mut out ast.AstDispatchVariantList)]) : ResultAstDispatchVariantListBuild
  (match variants
    [(slice) (Ok)]
    [(slice head & rest)
      (let
        [parsed (try (parse-ast-dispatch-variant dispatch head))]
        (ast.ast-dispatch-variant-list-push out parsed)
        (parse-ast-dispatch-variant-list-into dispatch rest out))]))

(define (parse-ast-dispatch-variant-list
  [dispatch : sym_i64_env.SymI64Env]
  [variants : (& program (Slice reader.SpannedSexpr))]) : ResultAstDispatchVariantList
  (let
    [out : ast.AstDispatchVariantList (ast.ast-dispatch-variant-list-new)]
    [_
      (try (parse-ast-dispatch-variant-list-into dispatch variants (&mut out)))]
    (Ok out)))

(define (compiler-parse-semantic-variant-payload-origins!
  [dispatch : sym_i64_env.SymI64Env]
  [payloads : (& program (Slice reader.SpannedSexpr))]) : unit
  (match payloads
    [(slice) unit]
    [(slice head & tail)
      (if (compiler-parse-metadata-sexpr? dispatch head)
        unit
        (compiler-parse-semantic-type-origins! dispatch head))
      (compiler-parse-semantic-variant-payload-origins! dispatch tail)]))

(define (parse-ast-defenum-variant-item
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [head : reader.SpannedSexpr]
  [tail : (& program (Slice reader.SpannedSexpr))]
  [lifetimes : (& ast.AstLifetimeList)]
  [cleanup : ast.AstEnumCleanup]
  [markers : i64]
  [seen-lifetimes : bool]
  [seen-cleanup : bool]) : ResultAstEnumDefParts
  (let
    [parsed-variant
      (try
        (parse-ast-variant-def
          dispatch
          pools
          head
          (ast.ast-enum-cleanup? cleanup)))]
    (match (reader.spanned-sexpr-view head)
      [(List (slice name-node & payloads) _)
        (match (reader.spanned-sexpr-view name-node)
          [(Sym name span)
            (compiler-parse-semantic-origin-push-components!
              name
              span
              (ModulePath)
              (EnumVariantDefinition))]
          [_ unit])
        (compiler-parse-semantic-variant-payload-origins! dispatch payloads)]
      [_ unit])
    (reader.sp-node-push
      (reader.spanned-sexpr-empty (reader.spanned-sexpr-span head)))
    (match (parse-ast-defenum-items
      dispatch
      pools
      tail
      (owned_view.compiler-owned-reference-shared-view lifetimes)
      cleanup
      markers
      seen-lifetimes
      seen-cleanup
      true)
      [(Ok parsed-lifetimes parsed-cleanup parsed-markers parsed-rest)
        (Ok
          parsed-lifetimes
          parsed-cleanup
          parsed-markers
          (ast.ast-variant-def-cons (& parsed-variant) (& parsed-rest)))]
      [(Err message) (Err message)])))

(define (parse-ast-defenum-items
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [items : (& program (Slice reader.SpannedSexpr))]
  [lifetimes : ast.AstLifetimeList]
  [cleanup : ast.AstEnumCleanup]
  [markers : i64]
  [seen-lifetimes : bool]
  [seen-cleanup : bool]
  [seen-variant : bool]) : ResultAstEnumDefParts
  (match items
    [(slice) (Ok lifetimes cleanup markers (ast.ast-variant-def-list-new))]
    [(slice head & tail)
      (match (reader.sexpr-view head)
        [(List (slice (Sym key _) & _))
          (let
            [after-key (reader.spanned-sexpr-drop head 1)]
            (cond
              [(not (compiler-parse-metadata-key? dispatch key))
                (parse-ast-defenum-variant-item
                  dispatch
                  pools
                  head
                  tail
                  (& lifetimes)
                  cleanup
                  markers
                  seen-lifetimes
                  seen-cleanup)]
              [seen-variant
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: defenum metadata must appear before variants"))]
              [(=
                  (ci.intern-syntax-id-value key)
                  (cbi.compiler-builtin-ctfe ":lifetimes"))
                (if seen-lifetimes
                  (Err "parse: duplicate defenum :lifetimes metadata")
                  (let
                    [next-lifetimes
                      (try
                        (parse-ast-aggregate-lifetimes-tail
                          dispatch
                          pools
                          after-key))]
                    (parse-ast-defenum-items
                      dispatch
                      pools
                      tail
                      next-lifetimes
                      cleanup
                      markers
                      true
                      seen-cleanup
                      false)))]
              [(=
                  (ci.intern-syntax-id-value key)
                  (cbi.compiler-builtin-ctfe ":cleanup"))
                (if seen-cleanup
                  (Err "parse: duplicate defenum :cleanup metadata")
                  (let
                    [next-cleanup
                      (try (parse-ast-defenum-cleanup-tail after-key))]
                    (parse-ast-defenum-items
                      dispatch
                      pools
                      tail
                      lifetimes
                      next-cleanup
                      markers
                      seen-lifetimes
                      true
                      false)))]
              [(> (compiler-parse-aggregate-marker-bit key) 0)
                (let
                  [bit : i64 (compiler-parse-aggregate-marker-bit key)]
                  (if (not (= (bit-and markers bit) 0))
                    (Err
                      (str_cat.str-cat
                        "parse: duplicate defenum "
                        (compiler-parse-dispatch-syntax-id-text dispatch key)
                        " metadata"))
                    (match (reader.sexpr-view after-key)
                      [(List (slice))
                        (parse-ast-defenum-items
                          dispatch
                          pools
                          tail
                          lifetimes
                          cleanup
                          (+ markers bit)
                          seen-lifetimes
                          seen-cleanup
                          false)]
                      [_
                        (Err
                          (str_cat.str-cat
                            (parse-kind-message (MalformedForm) "parse: ")
                            (compiler-parse-dispatch-syntax-id-text
                              dispatch
                              key)
                            " metadata takes no arguments"))])))]
              [else
                (Err
                  (str_cat.str-cat
                    "parse: unknown defenum metadata "
                    (compiler-parse-dispatch-syntax-id-text dispatch key)))]))]
        [_
          (parse-ast-defenum-variant-item
            dispatch
            pools
            head
            tail
            (& lifetimes)
            cleanup
            markers
            seen-lifetimes
            seen-cleanup)])]))

(define (parse-ast-pattern-list-into
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : (& program (Slice reader.SpannedSexpr))]
  [out : (&mut out ast.AstPatternList)]) : ResultAstPatternListBuild
  (match s
    [(slice) (Ok)]
    [(slice head & tail)
      (let
        [parsed-head (try (parse-ast-pattern dispatch pools head))]
        (ast.ast-pattern-list-push out parsed-head)
        (parse-ast-pattern-list-into dispatch pools tail out))]))

(define (parse-ast-pattern-list
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : (& program (Slice reader.SpannedSexpr))]) : ResultAstPatternList
  (let
    [out : ast.AstPatternList (ast.ast-pattern-list-new)]
    [_ (try (parse-ast-pattern-list-into dispatch pools s (&mut out)))]
    (Ok out)))

;; Whether `pattern` is the `&` marker that separates a slice pattern's element
;; patterns from its rest binding.
(define (parse-ast-slice-rest-marker? [pattern : (& ast.AstPattern)]) : bool
  (match pattern
    [(Binding name) (= name (cbi.compiler-builtin-ctfe "&"))]
    [_ false]))

;; `&rest` reads as one symbol; inside a slice pattern it is a missing space
;; rather than a binder name.
(define (parse-ast-slice-glued-rest?
  [intern-state : (& intern-state ci.InternCompatState)]
  [pattern : (& ast.AstPattern)]) : bool
  (match pattern
    [(Binding name)
      (let
        [text : String
          (ci.intern-compat-state-syntax-name-text-or intern-state name "")]
        (and (> (string.string-length text) 1) (= (string.char-at text 0) '&')))]
    [_ false]))

(define (parse-ast-slice-rest-target? [pattern : (& ast.AstPattern)]) : bool
  (match pattern
    [(Binding name) (not (= name (cbi.compiler-builtin-ctfe "&")))]
    [(Wildcard) true]
    [_ false]))

;; `(slice p1 ... pk)` keeps its items; `(slice p1 ... pk & rest)` drops the
;; `&` marker and keeps `rest` as the last item (AstPattern.Slice's flag).
(define (parse-ast-slice-pattern
  [dispatch : sym_i64_env.SymI64Env]
  [items : (& ast.AstPatternList)]) : ResultAstPattern
  (let
    [intern-state : ci.InternCompatState
      (compiler-parse-dispatch-intern-state dispatch)]
    [count : i64 (ast.ast-pattern-list-len items)]
    [marker : i64 -1]
    (for [index (iterator.range 0 count)]
      (when
        (parse-ast-slice-rest-marker?
          (& (ast.ast-pattern-list-get items index (ast.ast-pattern-fallback))))
        (if (< marker 0)
          (set! marker index)
          (return
            (Err
              (parse-kind-message
                (InvalidPattern)
                "parse: slice pattern takes at most one `&` rest binding")))))
      (when
        (parse-ast-slice-glued-rest?
          (& intern-state)
          (& (ast.ast-pattern-list-get items index (ast.ast-pattern-fallback))))
        (return
          (Err
            (parse-kind-message
              (InvalidPattern)
              "parse: slice pattern rest needs a space after `&`, as in `(slice x & rest)`")))))
    (if (< marker 0)
      (Ok
        (ast.ast-pat-slice
          (owned_view.compiler-owned-reference-shared-view items)
          false))
      (if (and
        (= marker (- count 2))
        (parse-ast-slice-rest-target?
          (&
            (ast.ast-pattern-list-get
              items
              (- count 1)
              (ast.ast-pattern-fallback)))))
        (let
          [out : ast.AstPatternList
            (ast.ast-pattern-list-with-capacity (- count 1))]
          (for [copy (iterator.range 0 count)]
            (unless
              (= copy marker)
              (ast.ast-pattern-list-push
                (&mut out)
                (ast.ast-pattern-list-get items copy (ast.ast-pattern-fallback)))))
          (Ok (ast.ast-pat-slice out true)))
        (Err
          (parse-kind-message
            (InvalidPattern)
            "parse: slice pattern `&` must be followed by exactly one rest binding or `_`"))))))

(define (parse-ast-pattern
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]) : ResultAstPattern
  (match (reader.sexpr-view s)
    [(Int n text) (Ok (Literal (Int n (reader.sp-text-copy (& text)))))]
    [(Float text) (Ok (Literal (Float (reader.sp-text-copy (& text)))))]
    [(Str string-id) (Ok (Literal (String (ci.intern-id-value string-id))))]
    [(Char c) (Ok (Literal (Char c)))]
    [(Sym name)
      (let
        [name-id : i64 (ci.intern-syntax-id-value name)]
        [tag : i64 (compiler-parse-dispatch-tag-id dispatch name-id)]
        (cond
          [(= tag (compiler-parse-tag-pattern-wildcard)) (Ok Wildcard)]
          [(= tag (compiler-parse-tag-lit-true)) (Ok (Literal (Bool true)))]
          [(= tag (compiler-parse-tag-lit-false)) (Ok (Literal (Bool false)))]
          [else
            (compiler-parse-semantic-token-origin!
              dispatch
              s
              CompilerParseSemanticOriginKind.BindingDefinition)
            (Ok (ast.ast-pat-binding-id name-id))]))]
    [(List (slice (Sym name _) & args))
      (let
        [name-id : i64 (ci.intern-syntax-id-value name)]
        (if (compiler-parse-pattern-head?
          dispatch
          name
          (cbi.compiler-builtin-ctfe "fields")
          "fields")
          (parse-ast-fields-pattern dispatch pools args)
          (let
            [parsed-args (try (parse-ast-pattern-list dispatch pools args))]
            [tag : i64 (compiler-parse-dispatch-tag-id dispatch name-id)]
            (cond
              [(= tag (compiler-parse-tag-expr-tuple))
                (Ok (ast.ast-pat-tuple parsed-args))]
              [(= tag (compiler-parse-tag-expr-array))
                (Ok (ast.ast-pat-array parsed-args))]
              [(= name-id (cbi.compiler-builtin-ctfe "slice"))
                (parse-ast-slice-pattern dispatch (& parsed-args))]
              [(compiler-parse-pattern-head?
                  dispatch
                  name
                  (cbi.compiler-builtin-ctfe "or")
                  "or")
                (if (< (ast.ast-pattern-list-len (& parsed-args)) 2)
                  (Err
                    (parse-kind-message
                      (InvalidPattern)
                      "parse: or-pattern needs at least two alternatives"))
                  (Ok (ast.ast-pat-or parsed-args)))]
              [else (Ok (ast.ast-pat-variant-id name-id parsed-args))]))))]
    [_ (Err (parse-kind-message (InvalidPattern) "parse: expected pattern"))]))

;; Whether a pattern list's head symbol is the reserved pattern head `head`
;; (`or` or `fields`, both builtin ctfe ids). An ordinary interned name
;; compares by id; a macro template's structural syntax identity compares by
;; its source spelling. Expressions never ask, so `(or ...)` stays a call there.
(define (compiler-parse-pattern-head?
  [dispatch : sym_i64_env.SymI64Env]
  [name : ci.InternSyntaxId]
  [head-id : i64]
  [head : String]) : bool
  (let
    [name-id : i64 (ci.intern-syntax-id-value name)]
    (if (and (>= name-id 0) (< name-id (ci.intern-capacity)))
      (= name-id head-id)
      (string.eq (compiler-parse-dispatch-syntax-id-text dispatch name) head))))

;; `(fields f [p g] ...)`: a bare field name `f` binds that field to `f`; a
;; bracketed `[p g]` matches field `g` against the pattern `p`. Fields not named
;; are ignored. The typechecker resolves the names against the struct.
(define (parse-ast-fields-pattern
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [entries : (& program (Slice reader.SpannedSexpr))]) : ResultAstPattern
  (let
    [out : ast.AstPatternList (ast.ast-pattern-list-new)]
    (match (parse-ast-fields-pattern-into dispatch pools entries (&mut out))
      [(ResultAstPatternListBuild.Ok)
        (if (ast.ast-pattern-list-empty? (& out))
          (ResultAstPattern.Err
            (parse-kind-message
              (InvalidPattern)
              "parse: (fields ...) pattern needs at least one field"))
          (ResultAstPattern.Ok (ast.ast-pat-fields out)))]
      [(ResultAstPatternListBuild.Err message) (ResultAstPattern.Err message)])))

(define (parse-ast-fields-pattern-into
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : (& program (Slice reader.SpannedSexpr))]
  [out : (&mut out ast.AstPatternList)]) : ResultAstPatternListBuild
  (match s
    [(slice) (ResultAstPatternListBuild.Ok)]
    [(slice head & tail)
      (match (parse-ast-fields-pattern-entry dispatch pools head)
        [(ResultAstPattern.Ok parsed-head)
          (ast.ast-pattern-list-push out parsed-head)
          (parse-ast-fields-pattern-into dispatch pools tail out)]
        [(ResultAstPattern.Err message) (ResultAstPatternListBuild.Err message)])]))

(define (parse-ast-fields-pattern-field-name
  [dispatch : sym_i64_env.SymI64Env]
  [node : reader.SpannedSexpr]) : i64
  (match (reader.spanned-sexpr-view node)
    [(reader.SpannedSexprView.Sym name _)
      (let
        [name-id : i64 (ci.intern-syntax-id-value name)]
        (if (=
          (compiler-parse-dispatch-tag-id dispatch name-id)
          (compiler-parse-tag-pattern-wildcard))
          -1
          name-id))]
    [_ -1]))

(define (parse-ast-fields-pattern-entry
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [entry : reader.SpannedSexpr]) : ResultAstPattern
  (match (reader.spanned-sexpr-view entry)
    [(reader.SpannedSexprView.Sym _ _)
      (let
        [name-id : i64 (parse-ast-fields-pattern-field-name dispatch entry)]
        (if (< name-id 0)
          (ResultAstPattern.Err
            (parse-kind-message
              (InvalidPattern)
              "parse: (fields ...) entry must name a field"))
          (ResultAstPattern.Ok
            (ast.ast-pat-field name-id (ast.ast-pat-binding-id name-id)))))]
    [(reader.SpannedSexprView.BracketList (slice pattern field) _)
      (let
        [name-id : i64 (parse-ast-fields-pattern-field-name dispatch field)]
        (if (< name-id 0)
          (ResultAstPattern.Err
            (parse-kind-message
              (InvalidPattern)
              "parse: (fields ...) entry [pattern field] must end with a field name"))
          (match (parse-ast-pattern dispatch pools pattern)
            [(ResultAstPattern.Ok parsed)
              (ResultAstPattern.Ok (ast.ast-pat-field name-id parsed))]
            [(ResultAstPattern.Err message) (ResultAstPattern.Err message)])))]
    [(reader.SpannedSexprView.BracketList _ _)
      (ResultAstPattern.Err
        (parse-kind-message
          (InvalidPattern)
          "parse: (fields ...) entry [pattern field] takes exactly two items"))]
    [_
      (ResultAstPattern.Err
        (parse-kind-message
          (InvalidPattern)
          "parse: (fields ...) entry must be a field name or [pattern field]"))]))

(define (compiler-parse-semantic-pattern-list-origins!
  [dispatch : sym_i64_env.SymI64Env]
  [patterns : (& program (Slice reader.SpannedSexpr))]) : unit
  (match patterns
    [(slice) unit]
    [(slice head & tail)
      (compiler-parse-semantic-pattern-origins! dispatch head)
      (compiler-parse-semantic-pattern-list-origins! dispatch tail)]))

(define (compiler-parse-semantic-fields-pattern-origins!
  [dispatch : sym_i64_env.SymI64Env]
  [entries : (& program (Slice reader.SpannedSexpr))]) : unit
  (match entries
    [(slice) unit]
    [(slice entry & tail)
      (match (reader.spanned-sexpr-view entry)
        [(reader.SpannedSexprView.BracketList (slice pattern & _) _)
          (compiler-parse-semantic-pattern-origins! dispatch pattern)]
        [(reader.SpannedSexprView.BracketList _ _) unit]
        [_ (compiler-parse-semantic-pattern-origins! dispatch entry)])
      (compiler-parse-semantic-fields-pattern-origins! dispatch tail)]))

(define (compiler-parse-semantic-pattern-origins!
  [dispatch : sym_i64_env.SymI64Env]
  [pattern : reader.SpannedSexpr]) : unit
  (match (reader.spanned-sexpr-view pattern)
    [(BracketList _ _)
      (let
        [items (reader.spanned-sexpr-drop pattern 0)]
        (compiler-parse-semantic-pattern-origins! dispatch items))]
    [(List (slice name-node & args) _)
      (match (reader.spanned-sexpr-view name-node)
        [(Sym name span)
          (let
            [tag : i64
              (compiler-parse-dispatch-tag-id
                dispatch
                (ci.intern-syntax-id-value name))]
            (cond
              ;; A `(fields ...)` entry's field name is not a pattern name;
              ;; only the bare-name shorthand and the `[pattern field]`
              ;; pattern bind.
              [(compiler-parse-pattern-head?
                  dispatch
                  name
                  (cbi.compiler-builtin-ctfe "fields")
                  "fields")
                (compiler-parse-semantic-fields-pattern-origins! dispatch args)]
              [else
                (if (or
                  (= tag (compiler-parse-tag-expr-tuple))
                  (= tag (compiler-parse-tag-expr-array))
                  (=
                    (ci.intern-syntax-id-value name)
                    (cbi.compiler-builtin-ctfe "slice"))
                  (compiler-parse-pattern-head?
                    dispatch
                    name
                    (cbi.compiler-builtin-ctfe "or")
                    "or"))
                  unit
                  (compiler-parse-semantic-origin-push-components!
                    name
                    span
                    (ModulePath)
                    (EnumVariantPattern)))
                (compiler-parse-semantic-pattern-list-origins! dispatch args)]))]
        [_ (compiler-parse-semantic-pattern-list-origins! dispatch args)])]
    [(Sym name span)
      (let
        [tag : i64
          (compiler-parse-dispatch-tag-id
            dispatch
            (ci.intern-syntax-id-value name))]
        (if (or
          (= tag (compiler-parse-tag-pattern-wildcard))
          (= tag (compiler-parse-tag-lit-true))
          (= tag (compiler-parse-tag-lit-false))
          (= (ci.intern-syntax-id-value name) (cbi.compiler-builtin-ctfe "&")))
          unit
          (compiler-parse-semantic-origin-push-components!
            name
            span
            (ModulePath)
            (EnumVariantPattern))))]
    [_ unit]))

(define (parse-ast-cfg-expr-maybe
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstMaybeExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice pred then-expr) _)
      (match (compiler-cfg-eval dispatch pred)
        [(Ok enabled)
          (if enabled
            (match (parse-ast-expr-with-pools dispatch pools then-expr)
              [(Ok parsed) (SomeExpr parsed)]
              [(Err message) (Err message)])
            (NoExpr))]
        [(Err message) (Err message)])]
    [(List (slice pred then-expr else-expr) _)
      (if (compiler-cfg-predicate-union? dispatch pred)
        (match (parse-ast-expr-with-pools dispatch pools then-expr)
          [(Ok parsed-then)
            (match (parse-ast-expr-with-pools dispatch pools else-expr)
              [(Ok parsed-else)
                (let
                  [exprs : ast.AstExprList (ast.ast-expr-list-new)]
                  (ast.ast-expr-list-push (&mut exprs) parsed-then)
                  (ast.ast-expr-list-push (&mut exprs) parsed-else)
                  (SomeExpr
                    (ast.ast-node-pool-context-expr-push pools (Begin exprs))))]
              [(Err message) (Err message)])]
          [(Err message) (Err message)])
        (match (compiler-cfg-eval dispatch pred)
          [(Ok enabled)
            (match (parse-ast-expr-with-pools
              dispatch
              pools
              (if enabled
                then-expr
                else-expr))
              [(Ok parsed) (SomeExpr parsed)]
              [(Err message) (Err message)])]
          [(Err message) (Err message)]))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: cfg expression expects predicate and expression"))]))

(define (parse-ast-cfg-expr
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (parse-ast-cfg-expr-maybe dispatch pools rest)
    [(SomeExpr expr) (Ok expr)]
    [(NoExpr) (Ok (ast.ast-node-pool-context-expr-push pools (Literal Unit)))]
    [(Err message) (Err message)]))

(define (parse-ast-expr-list-item-maybe
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [head : reader.SpannedSexpr]) : ResultAstMaybeExpr
  (match (reader.spanned-sexpr-view head)
    [(List (slice (Sym op _) & _) _)
      (let
        [cfg-rest (reader.spanned-sexpr-drop head 1)]
        (if (= (ci.intern-syntax-id-value op) (cbi.compiler-builtin-ctfe "cfg"))
          (parse-ast-cfg-expr-maybe dispatch pools cfg-rest)
          (match (parse-ast-expr-with-pools dispatch pools head)
            [(Ok parsed) (SomeExpr parsed)]
            [(Err message) (Err message)])))]
    [_
      (match (parse-ast-expr-with-pools dispatch pools head)
        [(Ok parsed) (SomeExpr parsed)]
        [(Err message) (Err message)])]))

(define (parse-ast-expr-list-into
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]
  [out : (&mut out ast.AstExprList)]) : ResultAstExprListBuild
  (match (reader.spanned-sexpr-view s)
    [(List items _) (parse-ast-expr-list-into-items dispatch pools items out)]
    [_
      (Err
        (parse-kind-message (MalformedForm) "parse: malformed expression list"))]))

(define (parse-ast-expr-list-into-items
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : (& program (Slice reader.SpannedSexpr))]
  [out : (&mut out ast.AstExprList)]) : ResultAstExprListBuild
  (match s
    [(slice) (Ok)]
    [(slice head & tail)
      (match (parse-ast-expr-list-item-maybe dispatch pools head)
        [(SomeExpr parsed-head)
          (ast.ast-expr-list-push out parsed-head)
          (parse-ast-expr-list-into-items dispatch pools tail out)]
        [(NoExpr) (parse-ast-expr-list-into-items dispatch pools tail out)]
        [(Err message) (Err message)])]))

(define (parse-ast-expr-list
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]) : ResultAstExprList
  (let
    [out : ast.AstExprList (ast.ast-expr-list-new)]
    [_ (try (parse-ast-expr-list-into dispatch pools s (&mut out)))]
    (Ok out)))

(define (parse-ast-body-single [pools : ast.AstNodePoolContext] [expr : i64]) : i64
  (if (= compiler-parse-quote-depth 0)
    expr
    (match (ast.ast-expr-unspan-with-pools
      pools
      (& (ast.ast-node-pool-context-expr-get pools expr)))
      [(UnquoteSplicing _)
        ;; A lone splice still needs its body-list position. Keep the original
        ;; spanned expression as the element for expansion diagnostics.
        (let
          [body : ast.AstExprList (ast.ast-expr-list-with-capacity 1)]
          (ast.ast-expr-list-push (&mut body) expr)
          (ast.ast-node-pool-context-expr-push pools (Begin body)))]
      [_ expr])))

(define (parse-ast-body-tail
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]
  [missing-message : String]) : ResultAstExpr
  (match (reader.spanned-sexpr-view s)
    [(List (slice) _)
      (Err (parse-kind-message (MalformedForm) missing-message))]
    [_
      (let
        [exprs (try (parse-ast-expr-list dispatch pools s))]
        [n : i64 exprs.len]
        (cond
          [(= n 0) (Err (parse-kind-message (MalformedForm) missing-message))]
          [(= n 1)
            (Ok
              (parse-ast-body-single
                pools
                (ast.ast-expr-list-get (& exprs) 0 0)))]
          [else (Ok (ast.ast-node-pool-context-expr-push pools (Begin exprs)))]))]))

(define (parse-ast-call-bracket-clause
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]
  [items : reader.SpannedSexpr]) : ResultAstExpr
  (let
    [parsed-items (try (parse-ast-expr-list dispatch pools items))]
    (Ok
      (ast.ast-expr-push-with-source-span
        pools
        (BracketClause parsed-items)
        (ast-source-span-from-source-span (reader.spanned-sexpr-span s))))))

(define (parse-ast-call-arg-maybe
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [head : reader.SpannedSexpr]) : ResultAstMaybeExpr
  (match (reader.spanned-sexpr-view head)
    [(BracketList _ _)
      (let
        [items (reader.spanned-sexpr-drop head 0)]
        (match (parse-ast-call-bracket-clause dispatch pools head items)
          [(Ok parsed) (SomeExpr parsed)]
          [(Err message) (Err message)]))]
    [(List (slice (Sym op _) & _) _)
      (let
        [cfg-rest (reader.spanned-sexpr-drop head 1)]
        (if (= (ci.intern-syntax-id-value op) (cbi.compiler-builtin-ctfe "cfg"))
          (parse-ast-cfg-expr-maybe dispatch pools cfg-rest)
          (match (parse-ast-expr-with-pools dispatch pools head)
            [(Ok parsed) (SomeExpr parsed)]
            [(Err message) (Err message)])))]
    [_
      (match (parse-ast-expr-with-pools dispatch pools head)
        [(Ok parsed) (SomeExpr parsed)]
        [(Err message) (Err message)])]))

(define (parse-ast-call-arg-list-into
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]
  [out : (&mut out ast.AstExprList)]) : ResultAstExprListBuild
  (match (reader.spanned-sexpr-view s)
    [(List items _)
      (parse-ast-call-arg-list-into-items dispatch pools items out)]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed call argument list"))]))

(define (parse-ast-call-arg-list-into-items
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : (& program (Slice reader.SpannedSexpr))]
  [out : (&mut out ast.AstExprList)]) : ResultAstExprListBuild
  (match s
    [(slice) (Ok)]
    [(slice head & tail)
      (match (parse-ast-call-arg-maybe dispatch pools head)
        [(SomeExpr parsed-head)
          (ast.ast-expr-list-push out parsed-head)
          (parse-ast-call-arg-list-into-items dispatch pools tail out)]
        [(NoExpr) (parse-ast-call-arg-list-into-items dispatch pools tail out)]
        [(Err message) (Err message)])]))

(define (parse-ast-call-arg-list
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]) : ResultAstExprList
  (let
    [out : ast.AstExprList (ast.ast-expr-list-new)]
    [_ (try (parse-ast-call-arg-list-into dispatch pools s (&mut out)))]
    (Ok out)))

(define (parse-ast-binary
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [op : ast.AstBinOp]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice left right) _)
      (let
        [parsed-left (try (parse-ast-expr-with-pools dispatch pools left))]
        [parsed-right (try (parse-ast-expr-with-pools dispatch pools right))]
        (Ok (ast.ast-expr-binary-with-pools pools op parsed-left parsed-right)))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed binary expression"))]))

(define (parse-ast-binary-left-fold-tail
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [op : ast.AstBinOp]
  [acc : i64]
  [tail : (& program (Slice reader.SpannedSexpr))]) : ResultAstExpr
  (match tail
    [(slice) (Ok acc)]
    [(slice expr & rest)
      (let
        [parsed-expr (try (parse-ast-expr-with-pools dispatch pools expr))]
        (parse-ast-binary-left-fold-tail
          dispatch
          pools
          op
          (ast.ast-expr-binary-with-pools pools op acc parsed-expr)
          rest))]))

(define (parse-ast-binary-left-fold
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [op : ast.AstBinOp]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice left right & tail) _)
      (let
        [parsed-left (try (parse-ast-expr-with-pools dispatch pools left))]
        [parsed-right (try (parse-ast-expr-with-pools dispatch pools right))]
        (parse-ast-binary-left-fold-tail
          dispatch
          pools
          op
          (ast.ast-expr-binary-with-pools pools op parsed-left parsed-right)
          tail))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed binary expression"))]))

(define (parse-ast-unary
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [op : ast.AstUnOp]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr) _)
      (let
        [parsed-expr (try (parse-ast-expr-with-pools dispatch pools expr))]
        (Ok (ast.ast-expr-unary-with-pools pools op parsed-expr)))]
    [_
      (Err
        (parse-kind-message (MalformedForm) "parse: malformed unary expression"))]))

(define (parse-ast-if-missing-else-message) : String
  "parse: if is missing its else branch")

(define (parse-ast-if-arity-message) : String
  "parse: if expects condition, then branch, and else branch")

(define (parse-ast-if-example-note) : String
  "example: (if condition then-expr else-expr)")

(define (parse-ast-if-one-sided-note) : String
  "use (when condition body...) or (unless condition body...) for one-sided conditionals")

(define (parse-ast-if-message? [message : String]) : bool
  (or
    (string.eq message (parse-ast-if-missing-else-message))
    (string.eq message (parse-ast-if-arity-message))))

(define (parse-ast-if-diagnostic-notes [diag : (& cdiag.CompilerDiagnostic)]) : cdiag.CompilerDiagnostic
  (cdiag.compiler-diagnostic-with-note
    (cdiag.compiler-diagnostic-with-note
      (owned_view.compiler-owned-reference-shared-view diag)
      (parse-ast-if-one-sided-note))
    (parse-ast-if-example-note)))

(define (parse-ast-if
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice cond then-branch else-branch) _)
      (let
        [parsed-cond (try (parse-ast-expr-with-pools dispatch pools cond))]
        [parsed-then
          (try (parse-ast-expr-with-pools dispatch pools then-branch))]
        [parsed-else
          (try (parse-ast-expr-with-pools dispatch pools else-branch))]
        (Ok
          (ast.ast-expr-if-with-pools pools parsed-cond parsed-then parsed-else)))]
    [(List (slice _ _ _ & _) _)
      (Err (parse-kind-message (MalformedForm) (parse-ast-if-arity-message)))]
    [(List (slice _ _ & _) _)
      (Err
        (parse-kind-message (MalformedForm) (parse-ast-if-missing-else-message)))]
    [_ (Err (parse-kind-message (MalformedForm) (parse-ast-if-arity-message)))]))

(define (parse-ast-while
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice cond & _) _)
      (let
        [body-tail (reader.spanned-sexpr-drop rest 1)]
        [parsed-cond (try (parse-ast-expr-with-pools dispatch pools cond))]
        [parsed-body (try (parse-ast-expr-list dispatch pools body-tail))]
        (if (= parsed-body.len 0)
          (Err (parse-kind-message (MalformedForm) "parse: malformed while"))
          (Ok
            (ast.ast-node-pool-context-expr-push
              pools
              (While parsed-cond parsed-body)))))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed while"))]))

(define (parse-ast-set
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice target-node value) _)
      (let
        [parsed-value (try (parse-ast-expr-with-pools dispatch pools value))]
        (match (reader.spanned-sexpr-view target-node)
          [(Sym name target-span)
            (compiler-parse-semantic-dotted-field-origins! name target-span)
            (Ok
              (ast.ast-expr-spanned-with-pools
                pools
                (ast.ast-expr-set-id-with-pools
                  pools
                  (ci.intern-syntax-id-value name)
                  parsed-value)
                (ast-source-span-from-source-span
                  (reader.spanned-sexpr-span target-node))))]
          [_
            (let
              [parsed-target
                (try (parse-ast-expr-with-pools dispatch pools target-node))]
              (match (ast.ast-expr-unspan-with-pools
                pools
                (& (ast.ast-node-pool-context-expr-get pools parsed-target)))
                [(StructGet receiver-box field)
                  (Ok
                    (ast.ast-expr-struct-set-id-with-pools
                      pools
                      receiver-box
                      field
                      parsed-value))]
                [(TupleRef receiver-box index)
                  (if (< index 0)
                    (Err
                      "parse: tuple-ref assignment index must be non-negative")
                    (Ok
                      (ast.ast-expr-struct-set-id-with-pools
                        pools
                        receiver-box
                        (ast.ast-tuple-set-field-id-from-index index)
                        parsed-value)))]
                [(ArrayRef receiver-box index-box)
                  (Ok
                    (ast.ast-expr-array-set-with-pools
                      pools
                      receiver-box
                      index-box
                      parsed-value))]
                [(or (BoxGet receiver-box) (BoxTake receiver-box))
                  (Ok
                    (ast.ast-expr-box-set-with-pools
                      pools
                      receiver-box
                      parsed-value))]
                [(Unquote _)
                  (Ok
                    (ast.ast-expr-struct-set-id-with-pools
                      pools
                      parsed-target
                      (ast.ast-expr-unquote-set-target-field-id)
                      parsed-value))]
                [_
                  (Err
                    (parse-kind-message
                      (MalformedForm)
                      "parse: set! target must be a mutable place"))]))]))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed set!"))]))

(define (parse-ast-replace-place?
  [pools : ast.AstNodePoolContext]
  [expr-id : i64]) : bool
  (match (ast.ast-expr-unspan-with-pools
    pools
    (& (ast.ast-node-pool-context-expr-get pools expr-id)))
    [(or (Var _) (StructGet _ _) (ArrayRef _ _) (BoxGet _) (BoxTake _)) true]
    [(TupleRef _ index) (>= index 0)]
    [_ false]))

(define (parse-ast-replace
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice place-node replacement-node) _)
      (let
        [place-id (try (parse-ast-expr-with-pools dispatch pools place-node))]
        (if (parse-ast-replace-place? pools place-id)
          (let
            [replacement-id
              (try (parse-ast-expr-with-pools dispatch pools replacement-node))]
            (Ok (ast.ast-expr-replace-with-pools pools place-id replacement-id)))
          (Err
            (parse-kind-message
              (MalformedForm)
              "parse: replace! target must be a mutable place"))))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: replace! expects exactly two operands"))]))

(define (parse-ast-ann-like
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [is-cast : bool]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr colon ty) _)
      (if (sexpr-colon? colon)
        (let
          [parsed-expr (try (parse-ast-expr-with-pools dispatch pools expr))]
          [parsed-ty (try (parse-ast-type-spanned dispatch pools ty))]
          (if is-cast
            (Ok (ast.ast-expr-cast-with-pools pools parsed-expr (& parsed-ty)))
            (Ok (ast.ast-expr-ann-with-pools pools parsed-expr (& parsed-ty)))))
        (Err
          (parse-kind-message
            (MalformedForm)
            "parse: expected ':' in annotation")))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed annotation"))]))

(define (parse-ast-let-binding
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]) : ResultAstLetBinding
  (let
    [_binding-origin : unit
      (match (reader.spanned-sexpr-view s)
        [(List (slice name & _) _)
          (compiler-parse-semantic-token-origin!
            dispatch
            name
            CompilerParseSemanticOriginKind.BindingDefinition)]
        [_ unit])]
    [result : ResultAstLetBinding
      (match (reader.spanned-sexpr-view s)
        [(BracketList _ _)
          (let
            [items (reader.spanned-sexpr-drop s 0)]
            (parse-ast-let-binding dispatch pools items))]
        [(List (slice (Sym name _) second) _)
          (match (parse-ast-expr-with-pools dispatch pools second)
            [(Ok parsed-value)
              (Ok
                (ast.ast-let-binding-id
                  (ci.intern-syntax-id-value name)
                  No
                  parsed-value))]
            [(Err message) (Err message)])]
        [(List (slice (Sym name _) second ty value) _)
          (if (sexpr-colon? second)
            (match (parse-ast-type-spanned dispatch pools ty)
              [(Ok parsed-ty)
                (match (parse-ast-expr-with-pools dispatch pools value)
                  [(Ok parsed-value)
                    (Ok
                      (ast.ast-let-binding-id
                        (ci.intern-syntax-id-value name)
                        (Some parsed-ty)
                        parsed-value))]
                  [(Err message) (Err message)])]
              [(Err message) (Err message)])
            (Err
              (parse-kind-message
                (MalformedForm)
                "parse: expected ':' in let binding")))]
        [_
          (Err
            (parse-kind-message (MalformedForm) "parse: malformed let binding"))])]
    (parse-ast-error-span-note-let-binding dispatch s result)))

(define (parse-ast-let-flat-tail-into
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]
  [out : (&mut out ast.AstLetBindingList)]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice head & _) _)
      (let
        [tail (reader.spanned-sexpr-drop rest 1)]
        (match (reader.spanned-sexpr-view head)
          [(BracketList _ _)
            (let
              [parsed-head (try (parse-ast-let-binding dispatch pools head))]
              (ast.ast-let-binding-list-push out parsed-head)
              (parse-ast-let-flat-tail-into dispatch pools tail out))]
          [_
            (parse-ast-body-tail dispatch pools rest "parse: let missing body")]))]
    [(List (slice) _)
      (Err (parse-kind-message (MalformedForm) "parse: let missing body"))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed let"))]))

(define (parse-ast-let-flat-tail
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstLetParts
  (let
    [out : ast.AstLetBindingList (ast.ast-let-binding-list-new)]
    [parsed-body
      (try (parse-ast-let-flat-tail-into dispatch pools rest (&mut out)))]
    (Ok out parsed-body)))

(define (parse-ast-let-flat
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice head & _) _)
      (match (reader.spanned-sexpr-view head)
        [(BracketList items _)
          (match items
            [(slice)
              (match (reader.spanned-sexpr-view rest)
                [(List (slice _ & _) _)
                  (let
                    [body-tail (reader.spanned-sexpr-drop rest 1)]
                    (parse-ast-body-tail
                      dispatch
                      pools
                      body-tail
                      "parse: let missing body"))]
                [_
                  (Err
                    (parse-kind-message (MalformedForm) "parse: malformed let"))])]
            [_
              (match (parse-ast-let-flat-tail dispatch pools rest)
                [(Ok parsed-bindings parsed-body)
                  (Ok
                    (ast.ast-expr-let-with-pools
                      pools
                      parsed-bindings
                      parsed-body))]
                [(Err message) (Err message)])])]
        [_
          (Err
            (parse-kind-message
              (MalformedForm)
              "parse: let requires at least one binding"))])]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed let"))]))

(define (parse-ast-let
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice bindings & _) _)
      (match (reader.spanned-sexpr-view bindings)
        [(BracketList _ _) (parse-ast-let-flat dispatch pools rest)]
        [(List (slice) _)
          (parse-ast-error-span-note!
            dispatch
            (reader.spanned-sexpr-span bindings))
          (Err "parse: (let () body...) was removed; write (let [] body...)")]
        [(List (slice _ & _) _)
          (parse-ast-error-span-note!
            dispatch
            (reader.spanned-sexpr-span bindings))
          (Err
            "parse: parenthesized let bindings were removed; write leading [name [: type] init] bindings without parentheses")]
        [_
          (Err
            (parse-kind-message
              (MalformedForm)
              "parse: let requires at least one binding"))])]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed let"))]))

(define (parse-ast-lambda
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice params & _) _)
      (let
        [tail (reader.spanned-sexpr-drop rest 1)]
        [parsed-params (try (parse-ast-param-list dispatch pools params))]
        (compiler-parse-semantic-param-list-origins! dispatch params)
        (if (ast-param-list-has-comptime? parsed-params)
          (Err
            "comptime parameters are only supported on top-level function definitions")
          (match (reader.spanned-sexpr-view tail)
            [(List (slice first & _) _)
              (let
                [rest-tail (reader.spanned-sexpr-drop tail 1)]
                (if (sexpr-colon? first)
                  (match (reader.spanned-sexpr-view rest-tail)
                    [(List (slice ret & _) _)
                      (let
                        [body-tail (reader.spanned-sexpr-drop rest-tail 1)]
                        [parsed-ret
                          (try (parse-ast-type-spanned dispatch pools ret))]
                        [parsed-body
                          (try
                            (parse-ast-body-tail
                              dispatch
                              pools
                              body-tail
                              "parse: malformed lambda"))]
                        (Ok
                          (ast.ast-expr-lambda-with-pools
                            pools
                            parsed-params
                            (Some parsed-ret)
                            parsed-body)))]
                    [_
                      (Err
                        (parse-kind-message
                          (MalformedForm)
                          "parse: malformed lambda"))])
                  (let
                    [parsed-body
                      (try
                        (parse-ast-body-tail
                          dispatch
                          pools
                          tail
                          "parse: malformed lambda"))]
                    (Ok
                      (ast.ast-expr-lambda-with-pools
                        pools
                        parsed-params
                        No
                        parsed-body)))))]
            [_
              (Err
                (parse-kind-message (MalformedForm) "parse: malformed lambda"))])))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed lambda"))]))

(define (parse-ast-tuple-ref
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr (Int index _ _)) _)
      (let
        [parsed-expr (try (parse-ast-expr-with-pools dispatch pools expr))]
        (Ok (ast.ast-expr-tuple-ref-with-pools pools parsed-expr index)))]
    [(List (slice _ _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: tuple-ref index must be integer"))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed tuple-ref"))]))

(define (parse-ast-dyn-array-literal
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (let
    [exprs (try (parse-ast-expr-list dispatch pools rest))]
    (Ok (ast.ast-expr-dyn-array-with-pools pools exprs))))

(define (parse-ast-make-array
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice elem-ty len) _)
      (match (parse-ast-type-spanned dispatch pools elem-ty)
        [(Ok parsed-ty)
          (let
            [parsed-len (try (parse-ast-expr-with-pools dispatch pools len))]
            (Ok
              (ast.ast-expr-make-array-with-pools
                pools
                (& parsed-ty)
                parsed-len)))]
        [(Err _) (parse-ast-dyn-array-literal dispatch pools rest)])]
    [_ (parse-ast-dyn-array-literal dispatch pools rest)]))

(define (parse-ast-fixed-make-array
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice elem-ty len) _)
      (let
        [parsed-ty (try (parse-ast-type-spanned dispatch pools elem-ty))]
        [parsed-len (try (parse-ast-expr-with-pools dispatch pools len))]
        (Ok
          (ast.ast-expr-fixed-make-array-with-pools
            pools
            (& parsed-ty)
            parsed-len)))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: make-array expects exactly one type and one length"))]))

(define (parse-ast-array-ref-like
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [is-string : bool]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr index) _)
      (let
        [parsed-expr (try (parse-ast-expr-with-pools dispatch pools expr))]
        [parsed-index (try (parse-ast-expr-with-pools dispatch pools index))]
        (if is-string
          (Ok
            (ast.ast-expr-string-ref-with-pools pools parsed-expr parsed-index))
          (Ok
            (ast.ast-expr-array-ref-with-pools pools parsed-expr parsed-index))))]
    [_
      (Err
        (parse-kind-message (MalformedForm) "parse: malformed ref expression"))]))

(define (parse-ast-array-set
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr index value) _)
      (let
        [parsed-expr (try (parse-ast-expr-with-pools dispatch pools expr))]
        [parsed-index (try (parse-ast-expr-with-pools dispatch pools index))]
        [parsed-value (try (parse-ast-expr-with-pools dispatch pools value))]
        (Ok
          (ast.ast-expr-array-set-with-pools
            pools
            parsed-expr
            parsed-index
            parsed-value)))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed array-set!"))]))

(define (parse-ast-array-push
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr value) _)
      (let
        [parsed-expr (try (parse-ast-expr-with-pools dispatch pools expr))]
        [parsed-value (try (parse-ast-expr-with-pools dispatch pools value))]
        (Ok (ast.ast-expr-array-push-with-pools pools parsed-expr parsed-value)))]
    [_
      (Err
        (parse-kind-message (MalformedForm) "parse: malformed __tl_array-push!"))]))

(define (parse-ast-private-array-take
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice array live index) _)
      (let
        [parsed-array (try (parse-ast-expr-with-pools dispatch pools array))]
        [parsed-live (try (parse-ast-expr-with-pools dispatch pools live))]
        [parsed-index (try (parse-ast-expr-with-pools dispatch pools index))]
        (Ok
          (ast.ast-expr-array-take-with-pools
            pools
            parsed-array
            parsed-live
            parsed-index)))]
    [_
      (Err
        (parse-kind-message (MalformedForm) "parse: malformed __tl_array-take!"))]))

(define (parse-ast-for-owned-state
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (let
    [args (try (parse-ast-expr-list dispatch pools rest))]
    (if (= args.len 4)
      (Ok
        (ast.ast-expr-for-owned-state-with-pools
          pools
          (ast.ast-expr-list-get (& args) 0 0)
          (ast.ast-expr-list-get (& args) 1 0)
          (ast.ast-expr-list-get (& args) 2 0)
          (ast.ast-expr-list-get (& args) 3 0)))
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: __tl_for-owned-state expects exactly four operands")))))

(define (parse-ast-for-owned-step
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [typed : bool]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (let
    [args (try (parse-ast-expr-list dispatch pools rest))]
    [expected-count : i64
      (if typed
        6
        5)]
    (if (= args.len expected-count)
      (Ok
        (ast.ast-expr-for-owned-step-with-pools
          pools
          (ast.ast-expr-list-get (& args) 0 0)
          (ast.ast-expr-list-get (& args) 1 0)
          (ast.ast-expr-list-get (& args) 2 0)
          (if typed
            (ast.ast-expr-list-get (& args) 3 0)
            -1)
          (ast.ast-expr-list-get
            (& args)
            (if typed
              4
              3)
            0)
          (ast.ast-expr-list-get
            (& args)
            (if typed
              5
              4)
            0)))
      (Err
        (if typed
          (parse-kind-message
            (MalformedForm)
            "parse: __tl_for-owned-step-typed expects exactly six operands")
          (parse-kind-message
            (MalformedForm)
            "parse: __tl_for-owned-step expects exactly five operands"))))))

(define (parse-ast-borrow
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [mutable : bool]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice first) _)
      (let
        [parsed-place (try (parse-ast-expr-with-pools dispatch pools first))]
        (Ok
          (ast.ast-expr-borrow-with-pools pools mutable Inferred parsed-place)))]
    [(List (slice (Sym name _) place) _)
      (let
        [parsed-place (try (parse-ast-expr-with-pools dispatch pools place))]
        (Ok
          (ast.ast-expr-borrow-with-pools
            pools
            mutable
            (Named (ci.intern-syntax-id-value name))
            parsed-place)))]
    [(List (slice _ _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: borrow lifetime must be an identifier"))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: borrow expects a place or lifetime and place"))]))

(define (parse-ast-struct-get
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr field-node) _)
      (match (reader.spanned-sexpr-view field-node)
        [(Sym field _)
          (let
            [parsed-expr (try (parse-ast-expr-with-pools dispatch pools expr))]
            (compiler-parse-semantic-origin-push-components!
              field
              (reader.spanned-sexpr-span field-node)
              (ModulePath)
              (StructFieldUse))
            (Ok
              (ast.ast-expr-struct-get-id-with-pools
                pools
                parsed-expr
                (ci.intern-syntax-id-value field))))]
        [_
          (Err
            (parse-kind-message (MalformedForm) "parse: malformed struct-get"))])]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed struct-get"))]))

;; `(comptime expr)` wraps exactly one inner expression for compile-time
;; evaluation; evaluation itself happens in CTFE, not the parser.
(define (parse-ast-comptime
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr) _)
      (let
        [parsed-expr (try (parse-ast-expr-with-pools dispatch pools expr))]
        (Ok (ast.ast-expr-comptime-with-pools pools parsed-expr)))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: comptime expects exactly one expression"))]))

;; Qualified type literals in `defmacro` bodies (#9633). Bit 1: the
;; `defmacro` body being parsed has a `(type T)` literal naming a type through
;; a dotted alias or module name (composite written types count
;; conservatively); the parser records it as declaration marker 4, because
;; transformer CTFE has no import scope and expansion resolves such a body's
;; literals in the defining module. Bit 2: some parsed `defmacro` carries that
;; marker; until then expansion never reads it.
(define compiler-parse-qualified-type-literal-state : i64
  0)

(define (parse-ast-type-literal
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice ty) _)
      (let
        [parsed-ty (try (parse-ast-type-spanned dispatch pools ty))]
        (when
          (match (& parsed-ty)
            [(or (Var name) (VarArgs name _)) (ci.intern-dotted? name)]
            [(or (CFunc _ _) (Func _ _) (Tuple _) (Array _ _) (DynArray _)
                 (Slice _) (Box _) (Ptr _) (MutPtr _) (Ref _ _) (MutRef _ _)
                 (Region _ _) (Invalidate _ _))
              true]
            [_ false])
          (set!
            compiler-parse-qualified-type-literal-state
            (bit-or compiler-parse-qualified-type-literal-state 1)))
        (Ok
          (ast.ast-node-pool-context-expr-push
            pools
            (TypeLiteral (ast.ast-node-pool-context-type-push pools parsed-ty)))))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: type expects exactly one type"))]))

(define (parse-ast-spmd-reduce-op
  [dispatch : sym_i64_env.SymI64Env]
  [form-name : String]
  [name-id : i64]) : ResultAstReduceOp
  (cond
    [(= name-id (cbi.compiler-builtin-ctfe "sum")) (Ok (Sum))]
    [(= name-id (cbi.compiler-builtin-ctfe "min")) (Ok (Min))]
    [(= name-id (cbi.compiler-builtin-ctfe "max")) (Ok (Max))]
    [(= name-id (cbi.compiler-builtin-ctfe "all")) (Ok (All))]
    [(= name-id (cbi.compiler-builtin-ctfe "any")) (Ok (Any))]
    [else
      (Err
        (str_cat.str-cat
          "parse: unsupported "
          form-name
          " operator `"
          (compiler-parse-dispatch-name-text dispatch name-id)
          "`; expected one of sum, min, max, all, any"))]))

;; Parse only the shared binding grammar and type here. Expression parsing
;; stays in each form-specific caller so start/end/init/value/body retain their
;; established left-to-right error order and original spanned syntax nodes.
(define (parse-ast-spmd-typed-range-binding
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [binding : reader.SpannedSexpr]
  [expected-colon-message : String]
  [malformed-message : String]) : ResultParseAstSpmdTypedRangeBinding
  (match (reader.spanned-sexpr-view binding)
    [(BracketList _ _)
      (let
        [items (reader.spanned-sexpr-drop binding 0)]
        (parse-ast-spmd-typed-range-binding
          dispatch
          pools
          items
          expected-colon-message
          malformed-message))]
    [(List (slice name-node & colon-tail) _)
      (let
        [_origin : unit
          (compiler-parse-semantic-token-origin!
            dispatch
            name-node
            CompilerParseSemanticOriginKind.BindingDefinition)]
        (match (reader.spanned-sexpr-view name-node)
          [(Sym name _)
            (match colon-tail
              [(slice colon ty start end)
                (if (sexpr-colon? colon)
                  (let
                    [parsed-ty (try (parse-ast-type-spanned dispatch pools ty))]
                    (Ok
                      (ParseAstSpmdTypedRangeBinding
                        (ci.intern-syntax-id-value name)
                        parsed-ty
                        start
                        end)))
                  (Err
                    (parse-kind-message (MalformedForm) expected-colon-message)))]
              [_ (Err (parse-kind-message (MalformedForm) malformed-message))])]
          [_ (Err (parse-kind-message (MalformedForm) malformed-message))]))]
    [_ (Err (parse-kind-message (MalformedForm) malformed-message))]))

(define (parse-ast-spmd-state-binding
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [binding : reader.SpannedSexpr]
  [expected-colon-message : String]
  [malformed-message : String]) : ResultParseAstSpmdStateBinding
  (match (reader.spanned-sexpr-view binding)
    [(BracketList _ _)
      (let
        [items (reader.spanned-sexpr-drop binding 0)]
        (parse-ast-spmd-state-binding
          dispatch
          pools
          items
          expected-colon-message
          malformed-message))]
    [(List (slice name-node & colon-tail) _)
      (let
        [_origin : unit
          (compiler-parse-semantic-token-origin!
            dispatch
            name-node
            CompilerParseSemanticOriginKind.BindingDefinition)]
        (match (reader.spanned-sexpr-view name-node)
          [(Sym name _)
            (match colon-tail
              [(slice colon ty init)
                (if (sexpr-colon? colon)
                  (let
                    [parsed-ty (try (parse-ast-type-spanned dispatch pools ty))]
                    (Ok
                      (ParseAstSpmdStateBinding
                        (ci.intern-syntax-id-value name)
                        parsed-ty
                        init)))
                  (Err
                    (parse-kind-message (MalformedForm) expected-colon-message)))]
              [_ (Err (parse-kind-message (MalformedForm) malformed-message))])]
          [_ (Err (parse-kind-message (MalformedForm) malformed-message))]))]
    [_ (Err (parse-kind-message (MalformedForm) malformed-message))]))

;; `[name : T]`, the binding shape with no range or initializer.
(define (parse-ast-spmd-typed-binding
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [binding : reader.SpannedSexpr]
  [expected-colon-message : String]
  [malformed-message : String]) : ResultParseAstSpmdTypedBinding
  (match (reader.spanned-sexpr-view binding)
    [(BracketList _ _)
      (let
        [items (reader.spanned-sexpr-drop binding 0)]
        (parse-ast-spmd-typed-binding
          dispatch
          pools
          items
          expected-colon-message
          malformed-message))]
    [(List (slice name-node & colon-tail) _)
      (let
        [_origin : unit
          (compiler-parse-semantic-token-origin!
            dispatch
            name-node
            CompilerParseSemanticOriginKind.BindingDefinition)]
        (match (reader.spanned-sexpr-view name-node)
          [(Sym name _)
            (match colon-tail
              [(slice colon ty)
                (if (sexpr-colon? colon)
                  (let
                    [parsed-ty (try (parse-ast-type-spanned dispatch pools ty))]
                    (Ok
                      (ParseAstSpmdTypedBinding
                        (ci.intern-syntax-id-value name)
                        parsed-ty)))
                  (Err
                    (parse-kind-message (MalformedForm) expected-colon-message)))]
              [_ (Err (parse-kind-message (MalformedForm) malformed-message))])]
          [_ (Err (parse-kind-message (MalformedForm) malformed-message))]))]
    [_ (Err (parse-kind-message (MalformedForm) malformed-message))]))

(define (parse-ast-spmd-reduce-binding
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [op : ast.AstReduceOp]
  [binding : reader.SpannedSexpr]
  [init : reader.SpannedSexpr]
  [value : reader.SpannedSexpr]) : ResultAstExpr
  (let
    [parsed-binding
      (try
        (parse-ast-spmd-typed-range-binding
          dispatch
          pools
          binding
          "parse: expected ':' in spmd-reduce"
          "parse: malformed spmd-reduce"))]
    [parsed-start
      (try (parse-ast-expr-with-pools dispatch pools parsed-binding.start))]
    [parsed-end
      (try (parse-ast-expr-with-pools dispatch pools parsed-binding.end))]
    [parsed-init (try (parse-ast-expr-with-pools dispatch pools init))]
    [parsed-value (try (parse-ast-expr-with-pools dispatch pools value))]
    (Ok
      (ast.ast-expr-spmd-reduce-id-with-pools
        pools
        op
        parsed-binding.name
        parsed-binding.ty
        parsed-start
        parsed-end
        parsed-init
        parsed-value))))

(define (parse-ast-spmd-reduce
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice (Sym op-name _) binding-list init value) _)
      (match (reader.spanned-sexpr-view binding-list)
        [(List (slice binding) _)
          (let
            [op
              (try
                (parse-ast-spmd-reduce-op
                  dispatch
                  "spmd-reduce"
                  (ci.intern-syntax-id-value op-name)))]
            (parse-ast-spmd-reduce-binding dispatch pools op binding init value))]
        [_
          (Err
            (parse-kind-message (MalformedForm) "parse: malformed spmd-reduce"))])]
    [_
      (Err (parse-kind-message (MalformedForm) "parse: malformed spmd-reduce"))]))

(define (parse-ast-spmd-scan
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice (Sym op-name _) binding-list value body) _)
      (match (reader.spanned-sexpr-view binding-list)
        [(List (slice range-binding prefix-binding) _)
          (let
            [op
              (try
                (parse-ast-spmd-reduce-op
                  dispatch
                  "spmd-scan"
                  (ci.intern-syntax-id-value op-name)))]
            (parse-ast-spmd-scan-bindings
              dispatch
              pools
              op
              range-binding
              prefix-binding
              value
              body))]
        [_
          (Err
            (parse-kind-message (MalformedForm) "parse: malformed spmd-scan"))])]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed spmd-scan"))]))

(define (parse-ast-spmd-scan-bindings
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [op : ast.AstReduceOp]
  [range-binding : reader.SpannedSexpr]
  [prefix-binding : reader.SpannedSexpr]
  [value : reader.SpannedSexpr]
  [body : reader.SpannedSexpr]) : ResultAstExpr
  (let
    [range
      (try
        (parse-ast-spmd-typed-range-binding
          dispatch
          pools
          range-binding
          "parse: expected ':' in spmd-scan range binding"
          "parse: malformed spmd-scan range binding"))]
    [prefix
      (try
        (parse-ast-spmd-state-binding
          dispatch
          pools
          prefix-binding
          "parse: expected ':' in spmd-scan prefix binding"
          "parse: malformed spmd-scan prefix binding"))]
    [parsed-start (try (parse-ast-expr-with-pools dispatch pools range.start))]
    [parsed-end (try (parse-ast-expr-with-pools dispatch pools range.end))]
    [parsed-init (try (parse-ast-expr-with-pools dispatch pools prefix.init))]
    [parsed-value (try (parse-ast-expr-with-pools dispatch pools value))]
    [parsed-body (try (parse-ast-expr-with-pools dispatch pools body))]
    (Ok
      (ast.ast-expr-spmd-scan-id-with-pools
        pools
        op
        range.name
        range.ty
        parsed-start
        parsed-end
        prefix.name
        prefix.ty
        parsed-init
        parsed-value
        parsed-body))))

(define (parse-ast-spmd-compact
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice binding-list keep body) _)
      (match (reader.spanned-sexpr-view binding-list)
        [(List (slice range-binding slot-binding) _)
          (parse-ast-spmd-compact-bindings
            dispatch
            pools
            range-binding
            slot-binding
            keep
            body)]
        [_
          (Err
            (parse-kind-message (MalformedForm) "parse: malformed spmd-compact"))])]
    [_
      (Err (parse-kind-message (MalformedForm) "parse: malformed spmd-compact"))]))

(define (parse-ast-spmd-compact-bindings
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [range-binding : reader.SpannedSexpr]
  [slot-binding : reader.SpannedSexpr]
  [keep : reader.SpannedSexpr]
  [body : reader.SpannedSexpr]) : ResultAstExpr
  (let
    [range
      (try
        (parse-ast-spmd-typed-range-binding
          dispatch
          pools
          range-binding
          "parse: expected ':' in spmd-compact range binding"
          "parse: malformed spmd-compact range binding"))]
    [slot
      (try
        (parse-ast-spmd-state-binding
          dispatch
          pools
          slot-binding
          "parse: expected ':' in spmd-compact slot binding"
          "parse: malformed spmd-compact slot binding"))]
    [parsed-start (try (parse-ast-expr-with-pools dispatch pools range.start))]
    [parsed-end (try (parse-ast-expr-with-pools dispatch pools range.end))]
    [parsed-init (try (parse-ast-expr-with-pools dispatch pools slot.init))]
    [parsed-keep (try (parse-ast-expr-with-pools dispatch pools keep))]
    [parsed-body (try (parse-ast-expr-with-pools dispatch pools body))]
    (Ok
      (ast.ast-expr-spmd-compact-id-with-pools
        pools
        range.name
        range.ty
        parsed-start
        parsed-end
        slot.name
        slot.ty
        parsed-init
        parsed-keep
        parsed-body))))

(define (parse-ast-spmd-broadcast
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice value-node lane-node) _)
      (let
        [value (try (parse-ast-expr-with-pools dispatch pools value-node))]
        [lane (try (parse-ast-expr-with-pools dispatch pools lane-node))]
        (Ok (ast.ast-expr-spmd-broadcast-with-pools pools value lane)))]
    [_
      (Err
        (parse-kind-message (MalformedForm) "parse: malformed spmd-broadcast"))]))

(define (parse-ast-spmd-shuffle
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice value-node lane-node) _)
      (let
        [value (try (parse-ast-expr-with-pools dispatch pools value-node))]
        [lane (try (parse-ast-expr-with-pools dispatch pools lane-node))]
        (Ok (ast.ast-expr-spmd-shuffle-with-pools pools value lane)))]
    [_
      (Err (parse-kind-message (MalformedForm) "parse: malformed spmd-shuffle"))]))

;; `(foreach-active [lane : i64] body...)`. Like a `let` body, several body
;; forms become one `begin`, so the node keeps a single body expression.
(define (parse-ast-foreach-active
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice binding & _) _)
      (let
        [body-tail (reader.spanned-sexpr-drop rest 1)]
        [parsed-binding
          (try
            (parse-ast-spmd-typed-binding
              dispatch
              pools
              binding
              "parse: expected ':' in foreach-active binding"
              "parse: malformed foreach-active binding; expected [lane : i64]"))]
        (match parsed-binding.ty
          [(I64)
            (let
              [body
                (try
                  (parse-ast-body-tail
                    dispatch
                    pools
                    body-tail
                    "parse: foreach-active requires a body"))]
              (Ok
                (ast.ast-expr-foreach-active-with-pools
                  pools
                  parsed-binding.name
                  body)))]
          [_ (Err "parse: foreach-active lane binding must have type i64")]))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed foreach-active; expected (foreach-active [lane : i64] body...)"))]))

(define (parse-ast-lane-value
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice value-node) _)
      (let
        [value (try (parse-ast-expr-with-pools dispatch pools value-node))]
        (Ok (ast.ast-expr-lane-value-with-pools pools value)))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: lane-value takes exactly one expression"))]))

(define (parse-ast-try
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr) _)
      (let
        [parsed-expr (try (parse-ast-expr-with-pools dispatch pools expr))]
        (Ok (ast.ast-expr-try-with-pools pools parsed-expr)))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: try expects exactly one expression"))]))

(define (parse-ast-return
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr) _)
      (let
        [parsed-expr (try (parse-ast-expr-with-pools dispatch pools expr))]
        (Ok (ast.ast-expr-return-with-pools pools parsed-expr)))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: return expects exactly one expression"))]))

(define (parse-ast-box-like
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]
  [is-get : bool]
  [is-take : bool]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr) _)
      (let
        [parsed-expr (try (parse-ast-expr-with-pools dispatch pools expr))]
        (if is-get
          (Ok (ast.ast-expr-box-get-with-pools pools parsed-expr))
          (if is-take
            (Ok (ast.ast-expr-box-take-with-pools pools parsed-expr))
            (Ok (ast.ast-expr-box-with-pools pools parsed-expr)))))]
    [_
      (Err
        (if is-get
          (parse-kind-message
            (MalformedForm)
            "parse: box-get expects exactly one expression")
          (if is-take
            (parse-kind-message
              (MalformedForm)
              "parse: box-take expects exactly one expression")
            (parse-kind-message
              (MalformedForm)
              "parse: box expects exactly one expression"))))]))

(define (parse-ast-deref
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr) _)
      (let
        [parsed-expr (try (parse-ast-expr-with-pools dispatch pools expr))]
        (Ok (ast.ast-expr-box-take-with-pools pools parsed-expr)))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: deref expects exactly one expression"))]))

;; `(ptr-null : T)` - a colon followed by a pointer type, no leading expression.
;; The parser accepts any type here; the typechecker rejects non-pointer `T`.
(define (parse-ast-ptr-null
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice colon ty) _)
      (if (sexpr-colon? colon)
        (let
          [parsed-ty (try (parse-ast-type-spanned dispatch pools ty))]
          (Ok
            (ast.ast-node-pool-context-expr-push
              pools
              (PtrNull (ast.ast-node-pool-context-type-push pools parsed-ty)))))
        (Err
          (parse-kind-message (MalformedForm) "parse: expected ':' in ptr-null")))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: ptr-null expects (ptr-null : T) with a pointer type T"))]))

;; Both removed spellings, `(init)` and `(init : T)`, report one diagnostic
;; naming the replacement. `(init arg ...)` is an ordinary call.
(define (parse-ast-retired-init-error) : ResultAstExpr
  (Err
    "parse: init was removed; use (T ...), (make-array T n), (__tl_make-array), or pass a T in"))

;; `(ptr-null? p)` - a single pointer operand.
(define (parse-ast-ptr-null-check
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr) _)
      (let
        [parsed-expr (try (parse-ast-expr-with-pools dispatch pools expr))]
        (Ok (ast.ast-expr-ptr-null-check-with-pools pools parsed-expr)))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: ptr-null? expects exactly one expression"))]))

(define (parse-ast-ptr-read
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr) _)
      (let
        [parsed-expr (try (parse-ast-expr-with-pools dispatch pools expr))]
        (Ok (ast.ast-expr-ptr-read-with-pools pools parsed-expr)))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: ptr-read expects exactly one expression"))]))

(define (parse-ast-ptr-addr-of
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice place) _)
      (let
        [parsed-place (try (parse-ast-expr-with-pools dispatch pools place))]
        (Ok (ast.ast-expr-ptr-addr-of-id-with-pools pools parsed-place)))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: ptr-addr-of expects exactly one addressable place"))]))

(define (parse-ast-ptr-write
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice ptr value) _)
      (let
        [parsed-ptr (try (parse-ast-expr-with-pools dispatch pools ptr))]
        [parsed-value (try (parse-ast-expr-with-pools dispatch pools value))]
        (Ok (ast.ast-expr-ptr-write-with-pools pools parsed-ptr parsed-value)))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: ptr-write! expects exactly two expressions"))]))

(define (parse-ast-ptr-offset
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice ptr offset) _)
      (let
        [parsed-ptr (try (parse-ast-expr-with-pools dispatch pools ptr))]
        [parsed-offset (try (parse-ast-expr-with-pools dispatch pools offset))]
        (Ok (ast.ast-expr-ptr-offset-with-pools pools parsed-ptr parsed-offset)))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: ptr-offset expects exactly two expressions"))]))

(define (parse-ast-ptr-cast-like
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [is-int-to-ptr : bool]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr colon ty) _)
      (if (sexpr-colon? colon)
        (let
          [parsed-expr (try (parse-ast-expr-with-pools dispatch pools expr))]
          [parsed-ty (try (parse-ast-type-spanned dispatch pools ty))]
          (if is-int-to-ptr
            (Ok
              (ast.ast-expr-int-to-ptr-with-pools
                pools
                parsed-expr
                (& parsed-ty)))
            (Ok
              (ast.ast-expr-ptr-cast-with-pools pools parsed-expr (& parsed-ty)))))
        (Err
          (parse-kind-message
            (MalformedForm)
            "parse: expected ':' in pointer cast")))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: pointer cast expects (form expr : pointer-type)"))]))

(define (parse-ast-ptr-to-int
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr) _)
      (let
        [parsed-expr (try (parse-ast-expr-with-pools dispatch pools expr))]
        (Ok (ast.ast-expr-ptr-to-int-with-pools pools parsed-expr)))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: ptr->int expects exactly one expression"))]))

(define (parse-ast-one-expr
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]
  [name : String]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr) _) (parse-ast-expr-with-pools dispatch pools expr)]
    [_ (Err (str_cat.str-cat "parse: " name " expects exactly one expression"))]))

(define (parse-ast-two-exprs
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]
  [name : String]) : ResultAstExprPair
  (match (reader.spanned-sexpr-view rest)
    [(List (slice first second) _)
      (let
        [parsed-first (try (parse-ast-expr-with-pools dispatch pools first))]
        [parsed-second (try (parse-ast-expr-with-pools dispatch pools second))]
        (Ok (AstExprPair parsed-first parsed-second)))]
    [_
      (Err (str_cat.str-cat "parse: " name " expects exactly two expressions"))]))

(define (parse-ast-string-data
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (let
    [expr (try (parse-ast-one-expr dispatch pools rest "string-data"))]
    (Ok (ast.ast-expr-string-data-with-pools pools expr))))

(define (parse-ast-string-from-bytes
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (let
    [pair (try (parse-ast-two-exprs dispatch pools rest "string-from-bytes"))]
    (Ok
      (ast.ast-expr-string-from-bytes-with-pools pools pair.first pair.second))))

(define (parse-ast-array-data
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (let
    [expr (try (parse-ast-one-expr dispatch pools rest "__tl_array-data"))]
    (Ok (ast.ast-expr-array-data-with-pools pools expr))))

(define (parse-ast-no-arg-low-level
  [rest : reader.SpannedSexpr]
  [name : String]
  [expr : i64]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice) _) (Ok expr)]
    [_ (Err (str_cat.str-cat "parse: " name " expects no arguments"))]))

(define (parse-ast-with-region
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: with-arena requires a region name before its body"))]
    [(List (slice _ & _) _)
      (match (reader.spanned-sexpr-view rest)
        [(List (slice region-node & _) _)
          (let
            [body (reader.spanned-sexpr-drop rest 1)]
            [_origin : unit
              (compiler-parse-semantic-token-origin!
                dispatch
                region-node
                CompilerParseSemanticOriginKind.BindingDefinition)]
            (match (reader.spanned-sexpr-view region-node)
              [(Sym region _)
                (if (string.eq
                  (compiler-parse-dispatch-syntax-id-text dispatch region)
                  "program")
                  (Err
                    "parse: with-arena region cannot be the reserved lifetime 'program'")
                  (match (reader.spanned-sexpr-view body)
                    [(List (slice) _)
                      (Err
                        (str_cat.str-cat
                          (parse-kind-message
                            (MalformedForm)
                            "parse: with-arena '")
                          (compiler-parse-dispatch-syntax-id-text
                            dispatch
                            region)
                          "' requires a non-empty body"))]
                    [_
                      (let
                        [exprs (try (parse-ast-expr-list dispatch pools body))]
                        (Ok
                          (ast.ast-node-pool-context-expr-push
                            pools
                            (WithRegion
                              (ci.intern-syntax-id-value region)
                              exprs))))]))]
              [_
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: with-arena region name must be an identifier"))]))]
        [_
          (Err
            (parse-kind-message (MalformedForm) "parse: malformed with-arena"))])]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed with-arena"))]))

(define (parse-ast-with-escape
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: with-escape requires a scratch arena before its body"))]
    [(List (slice scratch & _) _)
      (let
        [body (reader.spanned-sexpr-drop rest 1)]
        (match (reader.spanned-sexpr-view body)
          [(List (slice) _)
            (Err
              (parse-kind-message
                (MalformedForm)
                "parse: with-escape requires a non-empty body"))]
          [_
            (let
              [parsed-scratch
                (try (parse-ast-expr-with-pools dispatch pools scratch))]
              [exprs (try (parse-ast-expr-list dispatch pools body))]
              (Ok
                (ast.ast-expr-with-escape-with-pools pools parsed-scratch exprs)))]))]
    [_
      (Err (parse-kind-message (MalformedForm) "parse: malformed with-escape"))]))

(define (parse-ast-with-scratch
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: with-scratch requires a non-empty body"))]
    [(List (slice _ & _) _)
      (let
        [exprs (try (parse-ast-expr-list dispatch pools rest))]
        (Ok (ast.ast-expr-with-scratch-with-pools pools exprs)))]
    [_
      (Err (parse-kind-message (MalformedForm) "parse: malformed with-scratch"))]))

(define (parse-ast-in-arena
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: in-arena requires an arena before its body"))]
    [(List (slice arena & _) _)
      (let
        [body (reader.spanned-sexpr-drop rest 1)]
        (match (reader.spanned-sexpr-view body)
          [(List (slice) _)
            (Err
              (parse-kind-message
                (MalformedForm)
                "parse: in-arena requires a non-empty body"))]
          [_
            (let
              [parsed-arena
                (try (parse-ast-expr-with-pools dispatch pools arena))]
              [exprs (try (parse-ast-expr-list dispatch pools body))]
              (Ok (ast.ast-expr-in-arena-with-pools pools parsed-arena exprs)))]))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed in-arena"))]))

(define (parse-ast-resource-binding-items
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [items : (& program (Slice reader.SpannedSexpr))]) : ResultAstResourceBinding
  (match items
    [(slice _ & _)
      (match items
        [(slice name-node & rest)
          (let
            [_origin : unit
              (compiler-parse-semantic-token-origin!
                dispatch
                name-node
                CompilerParseSemanticOriginKind.BindingDefinition)]
            (match (reader.spanned-sexpr-view name-node)
              [(Sym name _)
                (match rest
                  [(slice)
                    (Err
                      (parse-kind-message
                        (MalformedForm)
                        "parse: with binding is missing initializer"))]
                  [(slice _)
                    (Err
                      (parse-kind-message
                        (MalformedForm)
                        "parse: with binding is missing cleanup function"))]
                  [(slice init cleanup)
                    (let
                      [parsed-init
                        (try (parse-ast-expr-with-pools dispatch pools init))]
                      [parsed-cleanup
                        (try (parse-ast-expr-with-pools dispatch pools cleanup))]
                      (Ok
                        (ast.ast-resource-binding-id
                          (ci.intern-syntax-id-value name)
                          parsed-init
                          parsed-cleanup)))]
                  [(slice _ _ & _)
                    (Err
                      (parse-kind-message
                        (MalformedForm)
                        "parse: with binding has too many fields"))])]
              [_
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: with binding name must be an identifier"))]))]
        [_
          (Err
            (parse-kind-message (MalformedForm) "parse: malformed with binding"))])]
    [_
      (Err (parse-kind-message (MalformedForm) "parse: malformed with binding"))]))

(define (parse-ast-resource-binding
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [binding : reader.SpannedSexpr]) : ResultAstResourceBinding
  (match (reader.spanned-sexpr-view binding)
    [(BracketList items _)
      (parse-ast-resource-binding-items dispatch pools items)]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: with binding must use bracket syntax"))]))

(define (parse-ast-resource-binding-list-into
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [bindings : reader.SpannedSexpr]
  [out : (&mut out ast.AstResourceBindingList)]) : ResultAstResourceBindingListBuild
  (match (reader.spanned-sexpr-view bindings)
    [(List items _)
      (parse-ast-resource-binding-list-into-items dispatch pools items out)]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed with binding list"))]))

(define (parse-ast-resource-binding-list-into-items
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [bindings : (& program (Slice reader.SpannedSexpr))]
  [out : (&mut out ast.AstResourceBindingList)]) : ResultAstResourceBindingListBuild
  (match bindings
    [(slice) (Ok)]
    [(slice head & rest)
      (let
        [parsed-head (try (parse-ast-resource-binding dispatch pools head))]
        (ast.ast-resource-binding-list-push out parsed-head)
        (parse-ast-resource-binding-list-into-items dispatch pools rest out))]))

(define (parse-ast-resource-binding-list
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [bindings : reader.SpannedSexpr]) : ResultAstResourceBindingList
  (let
    [out : ast.AstResourceBindingList (ast.ast-resource-binding-list-new)]
    [_
      (try
        (parse-ast-resource-binding-list-into
          dispatch
          pools
          bindings
          (&mut out)))]
    (Ok out)))

(define (parse-ast-with-resource
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: with requires a binding list before its body"))]
    [(List (slice bindings & _) _)
      (let
        [body (reader.spanned-sexpr-drop rest 1)]
        (match (reader.spanned-sexpr-view bindings)
          [(List (slice) _)
            (Err
              (parse-kind-message
                (MalformedForm)
                "parse: with requires a non-empty binding list"))]
          [(List (slice _ & _) _)
            (match (reader.spanned-sexpr-view body)
              [(List (slice) _)
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: with requires a non-empty body"))]
              [_
                (let
                  [parsed-bindings
                    (try
                      (parse-ast-resource-binding-list dispatch pools bindings))]
                  [parsed-body (try (parse-ast-expr-list dispatch pools body))]
                  (Ok
                    (ast.ast-node-pool-context-expr-push
                      pools
                      (WithResource
                        (box
                          (ast.AstWithResource.WithResource
                            parsed-bindings
                            parsed-body))))))])]
          [_
            (Err
              (parse-kind-message
                (MalformedForm)
                "parse: malformed with binding list"))]))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed with"))]))

(define (parse-sexpr-list-last [s : reader.SpannedSexpr]) : reader.SpannedSexpr
  (match (reader.spanned-sexpr-view s)
    [(List (slice head & _) _)
      (let
        [tail (reader.spanned-sexpr-drop s 1)]
        (match (reader.spanned-sexpr-view tail)
          [(List (slice _ & _) _) (parse-sexpr-list-last tail)]
          [_ head]))]
    [_ s]))

;; A match arm body is one or more forms. One form keeps the ordinary
;; expression path, so a lone `(cfg ...)` still defaults to `unit`; several
;; forms are an implicit `begin` through the shared body-tail parser. The
;; sequence gets a span from its first to its last form so the arm body keeps
;; a source span of its own beside the pattern span wrapped around it.
(define (parse-ast-match-arm-body
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [body-tail : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view body-tail)
    [(List (slice body & _) _)
      (let
        [end (reader.spanned-sexpr-drop body-tail 1)]
        (match (reader.spanned-sexpr-view end)
          [(List (slice) _)
            (let
              [parsed-body
                (try (parse-ast-expr-with-pools dispatch pools body))]
              (Ok (parse-ast-body-single pools parsed-body)))]
          [_
            (let
              [parsed-body
                (try
                  (parse-ast-body-tail
                    dispatch
                    pools
                    body-tail
                    "parse: malformed match arm"))]
              (Ok
                (ast.ast-expr-spanned-with-pools
                  pools
                  parsed-body
                  (ast-source-span-from-source-span
                    (token.merge-spans
                      (reader.spanned-sexpr-span body)
                      (reader.spanned-sexpr-span (parse-sexpr-list-last end)))))))]))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed match arm"))]))

(define (parse-ast-match-arm
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]) : ResultAstMatchArm
  (match (reader.spanned-sexpr-view s)
    [(BracketList _ _)
      (let
        [items (reader.spanned-sexpr-drop s 0)]
        (parse-ast-match-arm dispatch pools items))]
    [(List (slice pattern & _) _)
      (let
        [body-tail (reader.spanned-sexpr-drop s 1)]
        (match (reader.spanned-sexpr-view body-tail)
          [(List (slice _ & _) _)
            (let
              [parsed-pattern (try (parse-ast-pattern dispatch pools pattern))]
              (compiler-parse-semantic-pattern-origins! dispatch pattern)
              (let
                [parsed-body
                  (try (parse-ast-match-arm-body dispatch pools body-tail))]
                (Ok
                  (ast.ast-match-arm
                    parsed-pattern
                    (ast.ast-expr-spanned-with-pools
                      pools
                      parsed-body
                      (ast-source-span-from-source-span
                        (reader.spanned-sexpr-span pattern)))))))]
          [_
            (Err
              (parse-kind-message (MalformedForm) "parse: malformed match arm"))]))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed match arm"))]))

(define (parse-ast-match-arm-list-into
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : (& program (Slice reader.SpannedSexpr))]
  [out : (&mut out ast.AstMatchArmList)]) : ResultAstMatchArmListBuild
  (match s
    [(slice) (Ok)]
    [(slice head & tail)
      (let
        [parsed-head (try (parse-ast-match-arm dispatch pools head))]
        (ast.ast-match-arm-list-push out parsed-head)
        (parse-ast-match-arm-list-into dispatch pools tail out))]))

(define (parse-ast-match-arm-list
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : (& program (Slice reader.SpannedSexpr))]) : ResultAstMatchArmList
  (let
    [out : ast.AstMatchArmList (ast.ast-match-arm-list-new)]
    [_ (try (parse-ast-match-arm-list-into dispatch pools s (&mut out)))]
    (Ok out)))

(define (parse-ast-match
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice scrutinee & arms) _)
      (let
        [parsed-scrutinee
          (try (parse-ast-expr-with-pools dispatch pools scrutinee))]
        [parsed-arms (try (parse-ast-match-arm-list dispatch pools arms))]
        (Ok (ast.ast-expr-match-with-pools pools parsed-scrutinee parsed-arms)))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed match"))]))

;; One parsed `[name : type start end]` foreach domain binding.
(defenum ResultForeachDim
  (Ok i64 ast.AstType i64 i64)
  (Err String))

(define (parse-ast-foreach-dim
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [binding : reader.SpannedSexpr]) : ResultForeachDim
  (match (reader.spanned-sexpr-view binding)
    [(BracketList _ _)
      (let
        [items (reader.spanned-sexpr-drop binding 0)]
        (parse-ast-foreach-dim dispatch pools items))]
    [(List (slice index-node & colon-tail) _)
      (let
        [_origin : unit
          (compiler-parse-semantic-token-origin!
            dispatch
            index-node
            CompilerParseSemanticOriginKind.BindingDefinition)]
        (match (reader.spanned-sexpr-view index-node)
          [(Sym index _)
            (match colon-tail
              [(slice colon index-ty start end)
                (if (sexpr-colon? colon)
                  (let
                    [parsed-index-ty
                      (try (parse-ast-type-spanned dispatch pools index-ty))]
                    [parsed-start
                      (try (parse-ast-expr-with-pools dispatch pools start))]
                    [parsed-end
                      (try (parse-ast-expr-with-pools dispatch pools end))]
                    (Ok
                      (ci.intern-syntax-id-value index)
                      parsed-index-ty
                      parsed-start
                      parsed-end))
                  (Err
                    (parse-kind-message
                      (MalformedForm)
                      "parse: expected ':' in foreach")))]
              [_
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: malformed foreach binding"))])]
          [_
            (Err
              (parse-kind-message
                (MalformedForm)
                "parse: malformed foreach binding"))]))]
    [_
      (Err
        (parse-kind-message (MalformedForm) "parse: malformed foreach binding"))]))

;; Parse the single body form of a foreach after its domain bindings.
(define (parse-ast-foreach-body
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [body-tail : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view body-tail)
    [(List (slice body) _) (parse-ast-expr-with-pools dispatch pools body)]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed foreach"))]))

;; `(foreach ([i : T start end]) body)` is a rank-1 domain and
;; `(foreach ([y : T y0 y1] [x : T x0 x1]) body)` a rank-2 one. Bindings,
;; then the body, are parsed in source order.
(define (parse-ast-foreach
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice binding-list & _) _)
      (match (reader.spanned-sexpr-view binding-list)
        [(List (slice) _)
          (Err
            (parse-kind-message
              (MalformedForm)
              "parse: foreach requires one or two domain bindings"))]
        [(List (slice binding) _)
          (let
            [body-tail (reader.spanned-sexpr-drop rest 1)]
            (match (parse-ast-foreach-dim dispatch pools binding)
              [(Ok name index-ty start end)
                (let
                  [body (try (parse-ast-foreach-body dispatch pools body-tail))]
                  (Ok
                    (ast.ast-expr-foreach-id-with-pools
                      pools
                      name
                      index-ty
                      start
                      end
                      body)))]
              [(Err message) (Err message)]))]
        [(List (slice binding inner-binding) _)
          (let
            [body-tail (reader.spanned-sexpr-drop rest 1)]
            (match (parse-ast-foreach-dim dispatch pools binding)
              [(Ok outer outer-ty outer-start outer-end)
                (match (parse-ast-foreach-dim dispatch pools inner-binding)
                  [(Ok inner inner-ty inner-start inner-end)
                    (if (= outer inner)
                      (Err
                        "parse: foreach domain bindings must use distinct names")
                      (let
                        [body
                          (try
                            (parse-ast-foreach-body dispatch pools body-tail))]
                        (Ok
                          (ast.ast-expr-foreach2-id-with-pools
                            pools
                            outer
                            outer-ty
                            outer-start
                            outer-end
                            inner
                            inner-ty
                            inner-start
                            inner-end
                            body))))]
                  [(Err message) (Err message)])]
              [(Err message) (Err message)]))]
        [(List (slice _ _ & _) _)
          (Err "parse: foreach supports at most two domain bindings (rank 2)")]
        [_
          (Err (parse-kind-message (MalformedForm) "parse: malformed foreach"))])]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed foreach"))]))

(define (parse-ast-call
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [head : reader.SpannedSexpr]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (let
    [parsed-head (try (parse-ast-expr-with-pools dispatch pools head))]
    [parsed-args (try (parse-ast-call-arg-list dispatch pools rest))]
    (Ok (ast.ast-expr-call-with-pools pools parsed-head parsed-args))))

(define (parse-ast-begin
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (let
    [exprs (try (parse-ast-expr-list dispatch pools rest))]
    (Ok (ast.ast-node-pool-context-expr-push pools (Begin exprs)))))

;; `(unsafe expr+)` parses like `begin` but requires a non-empty body. It has
;; the same behavior as `begin`; it marks an unsafe context for later raw-pointer
;; ops.
(define (parse-ast-unsafe
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: unsafe requires a non-empty body"))]
    [_
      (let
        [exprs (try (parse-ast-expr-list dispatch pools rest))]
        (Ok (ast.ast-node-pool-context-expr-push pools (Unsafe exprs))))]))

(define (parse-ast-tuple
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (let
    [exprs (try (parse-ast-expr-list dispatch pools rest))]
    (Ok (ast.ast-node-pool-context-expr-push pools (Tuple exprs)))))

(define (parse-ast-array
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (let
    [exprs (try (parse-ast-expr-list dispatch pools rest))]
    (Ok (ast.ast-node-pool-context-expr-push pools (Array exprs)))))

(define (parse-ast-quote-like
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [tag : i64]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view rest)
    [(List (slice expr) _)
      (let
        [saved-depth : i64 compiler-parse-quote-depth]
        [saved-semantic-depth : i64 compiler-parse-semantic-quote-depth]
        [result : ResultAstExpr
          (begin
            (set! compiler-parse-quote-depth (+ saved-depth 1))
            (set!
              compiler-parse-semantic-quote-depth
              (if (or
                (= tag (compiler-parse-tag-expr-unquote))
                (= tag (compiler-parse-tag-expr-unquote-splicing)))
                (if (> saved-semantic-depth 0)
                  (- saved-semantic-depth 1)
                  0)
                (+ saved-semantic-depth 1)))
            (match (parse-ast-expr-with-pools dispatch pools expr)
              [(Ok parsed)
                (cond
                  [(= tag (compiler-parse-tag-expr-quote))
                    (Ok (ast.ast-expr-quote-with-pools pools parsed))]
                  [(= tag (compiler-parse-tag-expr-quasiquote))
                    (Ok (ast.ast-expr-quasiquote-with-pools pools parsed))]
                  [(= tag (compiler-parse-tag-expr-unquote))
                    (Ok (ast.ast-expr-unquote-with-pools pools parsed))]
                  [else
                    (Ok (ast.ast-expr-unquote-splicing-with-pools pools parsed))])]
              [(Err message) (Err message)]))]
        (set! compiler-parse-quote-depth saved-depth)
        (set! compiler-parse-semantic-quote-depth saved-semantic-depth)
        result)]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: quote form expects exactly one expression"))]))

(define (parse-ast-list-expr-tag
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [tag : i64]
  [head : reader.SpannedSexpr]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (cond
    [(= tag (compiler-parse-tag-expr-if)) (parse-ast-if dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-let)) (parse-ast-let dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-lambda))
      (parse-ast-lambda dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-while))
      (parse-ast-while dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-begin))
      (parse-ast-begin dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-unsafe))
      (parse-ast-unsafe dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-set)) (parse-ast-set dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-replace))
      (parse-ast-replace dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-ann))
      (parse-ast-ann-like dispatch pools false rest)]
    [(= tag (compiler-parse-tag-expr-cast))
      (parse-ast-ann-like dispatch pools true rest)]
    [(= tag (compiler-parse-tag-expr-tuple))
      (parse-ast-tuple dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-tuple-ref))
      (parse-ast-tuple-ref dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-array))
      (parse-ast-array dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-make-array))
      (parse-ast-make-array dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-fixed-make-array))
      (parse-ast-fixed-make-array dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-array-ref))
      (parse-ast-array-ref-like dispatch pools false rest)]
    [(= tag (compiler-parse-tag-expr-array-set))
      (parse-ast-array-set dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-array-push))
      (parse-ast-array-push dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-array-take))
      (parse-ast-private-array-take dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-for-owned-state))
      (parse-ast-for-owned-state dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-for-owned-step))
      (parse-ast-for-owned-step dispatch pools false rest)]
    [(= tag (compiler-parse-tag-expr-for-owned-step-typed))
      (parse-ast-for-owned-step dispatch pools true rest)]
    [(= tag (compiler-parse-tag-expr-match))
      (parse-ast-match dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-foreach))
      (parse-ast-foreach dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-spmd-reduce))
      (parse-ast-spmd-reduce dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-spmd-scan))
      (parse-ast-spmd-scan dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-spmd-compact))
      (parse-ast-spmd-compact dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-spmd-broadcast))
      (parse-ast-spmd-broadcast dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-spmd-shuffle))
      (parse-ast-spmd-shuffle dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-foreach-active))
      (parse-ast-foreach-active dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-lane-value))
      (parse-ast-lane-value dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-spmd-program-index))
      (parse-ast-no-arg-low-level
        rest
        "program-index"
        (ast.ast-expr-spmd-program-index-with-pools pools))]
    [(= tag (compiler-parse-tag-expr-spmd-program-count))
      (parse-ast-no-arg-low-level
        rest
        "program-count"
        (ast.ast-expr-spmd-program-count-with-pools pools))]
    [(= tag (compiler-parse-tag-expr-retired-struct-get))
      (if (> compiler-parse-quote-depth 0)
        (parse-ast-struct-get dispatch pools rest)
        (Err
          "parse: struct-get was removed; use dotted field projection value.field"))]
    [(= tag (compiler-parse-tag-expr-retired-array-set))
      (if (> compiler-parse-quote-depth 0)
        (parse-ast-array-set dispatch pools rest)
        (Err
          "parse: array-set! was removed; use (set! (array-ref array index) value)"))]
    [(= tag (compiler-parse-tag-expr-retired-box-get))
      (if (> compiler-parse-quote-depth 0)
        (parse-ast-box-like dispatch pools rest true false)
        (Err "parse: box-get was removed; use (deref box)"))]
    [(= tag (compiler-parse-tag-expr-retired-box-take))
      (if (> compiler-parse-quote-depth 0)
        (parse-ast-box-like dispatch pools rest false true)
        (Err "parse: box-take was removed; use (deref box)"))]
    [(= tag (compiler-parse-tag-expr-retired-struct-set))
      (Err
        "parse: struct-set/struct-set! was removed; use (set! value.field replacement)")]
    [(= tag (compiler-parse-tag-expr-retired-array-push))
      (Err
        "parse: bare array-push! was removed; use a generated vector mutator")]
    [(= tag (compiler-parse-tag-expr-retired-array-data))
      (Err
        "parse: array-data was removed; raw dynamic-buffer storage is compiler-private")]
    [(= tag (compiler-parse-tag-expr-retired-array-take))
      (Err
        "parse: array-take! was removed; use (replace! (array-ref array index) replacement)")]
    [(= tag (compiler-parse-tag-expr-struct-get))
      (parse-ast-struct-get dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-comptime))
      (parse-ast-comptime dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-type-literal))
      (parse-ast-type-literal dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-with-region))
      (parse-ast-with-region dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-with-escape))
      (parse-ast-with-escape dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-with-scratch))
      (parse-ast-with-scratch dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-in-arena))
      (parse-ast-in-arena dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-with-resource))
      (parse-ast-with-resource dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-quote))
      (parse-ast-quote-like dispatch pools tag rest)]
    [(= tag (compiler-parse-tag-expr-quasiquote))
      (parse-ast-quote-like dispatch pools tag rest)]
    [(= tag (compiler-parse-tag-expr-unquote))
      (parse-ast-quote-like dispatch pools tag rest)]
    [(= tag (compiler-parse-tag-expr-unquote-splicing))
      (parse-ast-quote-like dispatch pools tag rest)]
    [(= tag (compiler-parse-tag-expr-try)) (parse-ast-try dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-return))
      (parse-ast-return dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-break))
      (parse-ast-no-arg-low-level
        rest
        "break"
        (ast.ast-expr-break-with-pools pools))]
    [(= tag (compiler-parse-tag-expr-continue))
      (parse-ast-no-arg-low-level
        rest
        "continue"
        (ast.ast-expr-continue-with-pools pools))]
    [(= tag (compiler-parse-tag-expr-box))
      (parse-ast-box-like dispatch pools rest false false)]
    [(= tag (compiler-parse-tag-expr-box-get))
      (parse-ast-box-like dispatch pools rest true false)]
    [(= tag (compiler-parse-tag-expr-box-take))
      (parse-ast-box-like dispatch pools rest false true)]
    [(= tag (compiler-parse-tag-expr-deref))
      (parse-ast-deref dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-string-data))
      (parse-ast-string-data dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-string-from-bytes))
      (parse-ast-string-from-bytes dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-array-data))
      (parse-ast-array-data dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-ptr-null))
      (parse-ast-ptr-null dispatch pools rest)]
    [(= tag (compiler-parse-tag-expr-ptr-null-check))
      (parse-ast-ptr-null-check dispatch pools rest)]
    [else (parse-ast-call dispatch pools head rest)]))

(define (parse-ast-list-expr
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [head : reader.SpannedSexpr]
  [rest : reader.SpannedSexpr]) : ResultAstExpr
  (match (reader.spanned-sexpr-view head)
    [(Sym op _)
      (cond
        [(=
            (ci.intern-syntax-id-value op)
            (cbi.compiler-builtin-ctfe "__typelisp internal binary data"))
          (parse-ast-internal-binary-data dispatch pools rest)]
        [(=
            (compiler-parse-dispatch-tag
              dispatch
              (ci.intern-syntax-id-value op))
            (compiler-parse-tag-expr-retired-init))
          (match (reader.spanned-sexpr-view rest)
            [(List (slice first & _) _)
              (if (sexpr-colon? first)
                (parse-ast-retired-init-error)
                (parse-ast-call dispatch pools head rest))]
            [(List (slice) _) (parse-ast-retired-init-error)]
            [_ (parse-ast-call dispatch pools head rest)])]
        [else
          (let
            [tag : i64
              (compiler-parse-dispatch-tag
                dispatch
                (ci.intern-syntax-id-value op))]
            (cond
              [(= tag (compiler-parse-tag-expr-ptr-addr-of))
                (parse-ast-ptr-addr-of dispatch pools rest)]
              [(= tag (compiler-parse-tag-expr-ptr-read))
                (parse-ast-ptr-read dispatch pools rest)]
              [(= tag (compiler-parse-tag-expr-ptr-write))
                (parse-ast-ptr-write dispatch pools rest)]
              [(= tag (compiler-parse-tag-expr-ptr-offset))
                (parse-ast-ptr-offset dispatch pools rest)]
              [(= tag (compiler-parse-tag-expr-ptr-cast))
                (parse-ast-ptr-cast-like dispatch pools false rest)]
              [(= tag (compiler-parse-tag-expr-ptr-to-int))
                (parse-ast-ptr-to-int dispatch pools rest)]
              [(= tag (compiler-parse-tag-expr-int-to-ptr))
                (parse-ast-ptr-cast-like dispatch pools true rest)]
              [(ast-unop-tag? tag)
                (parse-ast-unary dispatch pools (ast-unop-from-tag tag) rest)]
              [(ast-binop-tag? tag)
                (if (ast-left-fold-binop-tag? tag)
                  (parse-ast-binary-left-fold
                    dispatch
                    pools
                    (ast-binop-from-tag tag)
                    rest)
                  (parse-ast-binary
                    dispatch
                    pools
                    (ast-binop-from-tag tag)
                    rest))]
              [(= tag (compiler-parse-tag-ty-ref))
                (parse-ast-borrow dispatch pools false rest)]
              [(= tag (compiler-parse-tag-ty-mut-ref))
                (parse-ast-borrow dispatch pools true rest)]
              [else
                (if (parse-ast-removed-declaration-name?
                  dispatch
                  (ci.intern-syntax-id-value op))
                  (Err (parse-ast-removed-declaration-message))
                  (parse-ast-list-expr-tag dispatch pools tag head rest))]))])]
    [_ (parse-ast-call dispatch pools head rest)]))

(define (parse-ast-expr-with-pools
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]) : ResultAstExpr
  (let
    [result : ResultAstExpr
      (match (reader.spanned-sexpr-view s)
        [(Int n text span)
          (Ok
            (ast.ast-expr-push-with-source-span
              pools
              (Literal (Int n (reader.sp-text-copy (& text))))
              (ast-source-span-from-source-span span)))]
        [(Float text span)
          (Ok
            (ast.ast-expr-push-with-source-span
              pools
              (Literal (Float (reader.sp-text-copy (& text))))
              (ast-source-span-from-source-span span)))]
        [(Str string-id span)
          (Ok
            (ast.ast-expr-push-with-source-span
              pools
              (Literal (String (ci.intern-id-value string-id)))
              (ast-source-span-from-source-span span)))]
        [(Char c span)
          (Ok
            (ast.ast-expr-push-with-source-span
              pools
              (Literal (Char c))
              (ast-source-span-from-source-span span)))]
        [(Sym name span)
          (let
            [name-id : i64 (ci.intern-syntax-id-value name)]
            [tag : i64 (compiler-parse-dispatch-tag-id dispatch name-id)]
            [node : ast.AstExpr
              (cond
                [(= tag (compiler-parse-tag-lit-true)) (Literal (Bool true))]
                [(= tag (compiler-parse-tag-lit-false)) (Literal (Bool false))]
                [(= tag (compiler-parse-tag-unit)) (Literal Unit)]
                [else
                  (compiler-parse-semantic-dotted-field-origins! name span)
                  (Var name-id)])]
            (Ok
              (ast.ast-expr-push-with-source-span
                pools
                node
                (ast-source-span-from-source-span span))))]
        [(List (slice head & _) span)
          (let
            [rest (reader.spanned-sexpr-drop s 1)]
            [parsed : ResultAstExpr
              (match head
                [(Sym op _)
                  (if (=
                    (ci.intern-syntax-id-value op)
                    (cbi.compiler-builtin-ctfe "cfg"))
                    (parse-ast-cfg-expr dispatch pools rest)
                    (parse-ast-list-expr dispatch pools head rest))]
                [_ (parse-ast-list-expr dispatch pools head rest)])]
            (match parsed
              [(Ok id)
                (Ok
                  (ast.ast-node-pool-context-expr-push
                    pools
                    (Spanned id (ast-source-span-from-source-span span))))]
              [(Err message) (Err message)]))]
        [_
          (Err
            (parse-kind-message (MalformedForm) "parse: malformed expression"))])]
    (parse-ast-error-span-note-expr dispatch s result)))

(define (parse-ast-expr
  [dispatch : sym_i64_env.SymI64Env]
  [s : reader.SpannedSexpr]) : ResultAstExpr
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [result : ResultAstExpr (parse-ast-expr-with-pools dispatch pools s)]
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    (match result
      [(Ok expr) (Ok expr)]
      [(Err message) (Err (cdiag.compiler-diagnostic-untagged-message message))])))

(define (parse-ast-define-value
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [name : i64]
  [rest : reader.SpannedSexpr]) : ResultAstDecl
  (match (reader.spanned-sexpr-view rest)
    [(List (slice first) _)
      (let
        [parsed-value (try (parse-ast-expr-with-pools dispatch pools first))]
        (Ok (ast.ast-decl-def-id name No parsed-value)))]
    [(List (slice first ty value) _)
      (if (sexpr-colon? first)
        (let
          [parsed-ty (try (parse-ast-type-spanned dispatch pools ty))]
          [parsed-value (try (parse-ast-expr-with-pools dispatch pools value))]
          (Ok (ast.ast-decl-def-id name (Some parsed-ty) parsed-value)))
        (Err
          (parse-kind-message
            (MalformedForm)
            "parse: expected ':' in definition")))]
    [_
      (Err
        (parse-kind-message (MalformedForm) "parse: malformed value definition"))]))

(define (parse-ast-spmd-param-classes
  [items : (& program (Slice reader.SpannedSexpr))]
  [out : ast.AstSpmdParamClassList]) : ResultAstSpmdParamClassList
  (match items
    [(slice) (Ok out)]
    [(slice (Sym name _) & rest)
      (let
        [next : ast.AstSpmdParamClassList out]
        (if (=
          (ci.intern-syntax-id-value name)
          (cbi.compiler-builtin-ctfe "uniform"))
          (begin
            (ast.ast-spmd-param-class-list-push (&mut next) Uniform)
            (parse-ast-spmd-param-classes rest next))
          (if (=
            (ci.intern-syntax-id-value name)
            (cbi.compiler-builtin-ctfe "varying"))
            (begin
              (ast.ast-spmd-param-class-list-push (&mut next) Varying)
              (parse-ast-spmd-param-classes rest next))
            (Err "parse: :spmd-callable args expects only uniform or varying"))))]
    [(slice _ & _)
      (Err "parse: :spmd-callable args expects only uniform or varying")]))

(define (parse-ast-spmd-result-class
  [tail : (& program (Slice reader.SpannedSexpr))]) : ResultAstSpmdResultClass
  (match tail
    [(slice (Sym name _))
      (cond
        [(= (ci.intern-syntax-id-value name) (cbi.compiler-builtin-ctfe "unit"))
          (Ok Unit)]
        [(=
            (ci.intern-syntax-id-value name)
            (cbi.compiler-builtin-ctfe "uniform"))
          (Ok Uniform)]
        [(=
            (ci.intern-syntax-id-value name)
            (cbi.compiler-builtin-ctfe "varying"))
          (Ok Varying)]
        [else
          (Err "parse: :spmd-callable result expects unit, uniform, or varying")])]
    [(slice _)
      (Err "parse: :spmd-callable result expects unit, uniform, or varying")]
    [(slice _ & _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: :spmd-callable result expects one value"))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed :spmd-callable result field"))]))

(define (parse-ast-spmd-index-param
  [tail : (& program (Slice reader.SpannedSexpr))]) : ResultAstSpmdIndexParam
  (match tail
    [(slice (Sym name _))
      (if (=
        (ci.intern-syntax-id-value name)
        (cbi.compiler-builtin-ctfe "none"))
        (Ok -1)
        (Err
          "parse: :spmd-callable index-param expects none or a non-negative integer"))]
    [(slice (Int value _ _))
      (if (>= value 0)
        (Ok value)
        (Err
          "parse: :spmd-callable index-param expects none or a non-negative integer"))]
    [(slice _)
      (Err
        "parse: :spmd-callable index-param expects none or a non-negative integer")]
    [(slice _ & _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: :spmd-callable index-param expects one value"))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed :spmd-callable index-param field"))]))

(define (parse-ast-spmd-specialization-fields
  [dispatch : sym_i64_env.SymI64Env]
  [fields : (& program (Slice reader.SpannedSexpr))]
  [state : AstSpmdSpecializationParseState]) : ResultAstSpmdSpecializationParseState
  (match fields
    [(slice) (Ok state)]
    [(slice field-node & rest)
      (match (reader.sexpr-view field-node)
        [(List (slice (Sym key _) & value-tail))
          (cond
            [(=
                (ci.intern-syntax-id-value key)
                (cbi.compiler-builtin-ctfe "lanes"))
              (if state.seen-lanes
                (Err "parse: duplicate :spmd-callable lanes field")
                (match value-tail
                  [(slice (Int lanes _ _))
                    (if (> lanes 1)
                      (parse-ast-spmd-specialization-fields
                        dispatch
                        rest
                        (AstSpmdSpecializationParseState
                          lanes
                          state.args
                          state.result
                          state.index-param
                          true
                          state.seen-args
                          state.seen-result
                          state.seen-index-param))
                      (Err
                        "parse: :spmd-callable lanes must be greater than one"))]
                  [_
                    (Err
                      (parse-kind-message
                        (MalformedForm)
                        "parse: :spmd-callable lanes expects one integer"))]))]
            [(=
                (ci.intern-syntax-id-value key)
                (cbi.compiler-builtin-ctfe "args"))
              (if state.seen-args
                (Err "parse: duplicate :spmd-callable args field")
                (let
                  [args
                    (try
                      (parse-ast-spmd-param-classes
                        value-tail
                        (ast.ast-spmd-param-class-list-new)))]
                  (parse-ast-spmd-specialization-fields
                    dispatch
                    rest
                    (AstSpmdSpecializationParseState
                      state.lanes
                      args
                      state.result
                      state.index-param
                      state.seen-lanes
                      true
                      state.seen-result
                      state.seen-index-param))))]
            [(=
                (ci.intern-syntax-id-value key)
                (cbi.compiler-builtin-ctfe "result"))
              (if state.seen-result
                (Err "parse: duplicate :spmd-callable result field")
                (let
                  [result (try (parse-ast-spmd-result-class value-tail))]
                  (parse-ast-spmd-specialization-fields
                    dispatch
                    rest
                    (AstSpmdSpecializationParseState
                      state.lanes
                      state.args
                      result
                      state.index-param
                      state.seen-lanes
                      state.seen-args
                      true
                      state.seen-index-param))))]
            [(=
                (ci.intern-syntax-id-value key)
                (cbi.compiler-builtin-ctfe "index-param"))
              (if state.seen-index-param
                (Err "parse: duplicate :spmd-callable index-param field")
                (let
                  [index-param (try (parse-ast-spmd-index-param value-tail))]
                  (parse-ast-spmd-specialization-fields
                    dispatch
                    rest
                    (AstSpmdSpecializationParseState
                      state.lanes
                      state.args
                      state.result
                      index-param
                      state.seen-lanes
                      state.seen-args
                      state.seen-result
                      true))))]
            [else
              (Err
                (str_cat.str-cat
                  "parse: unknown :spmd-callable specialization field "
                  (compiler-parse-dispatch-syntax-id-text dispatch key)))])]
        [(List (slice _ & _))
          (Err
            (parse-kind-message
              (MalformedForm)
              "parse: malformed :spmd-callable specialization field"))]
        [_
          (Err
            (parse-kind-message
              (MalformedForm)
              "parse: malformed :spmd-callable specialization field"))])]))

(define (parse-ast-spmd-specialization
  [dispatch : sym_i64_env.SymI64Env]
  [tail : (& program (Slice reader.SpannedSexpr))]
  [param-count : i64]) : ResultAstSpmdSpecialization
  (let
    [state
      (try
        (parse-ast-spmd-specialization-fields
          dispatch
          tail
          (AstSpmdSpecializationParseState
            0
            (ast.ast-spmd-param-class-list-new)
            Unit
            -1
            false
            false
            false
            false)))]
    (cond
      [(not state.seen-lanes)
        (Err
          (parse-kind-message
            (MalformedForm)
            "parse: :spmd-callable specialization is missing lanes"))]
      [(not state.seen-args)
        (Err
          (parse-kind-message
            (MalformedForm)
            "parse: :spmd-callable specialization is missing args"))]
      [(not state.seen-result)
        (Err
          (parse-kind-message
            (MalformedForm)
            "parse: :spmd-callable specialization is missing result"))]
      [(not state.seen-index-param)
        (Err
          (parse-kind-message
            (MalformedForm)
            "parse: :spmd-callable specialization is missing index-param"))]
      [(not (= (ast.ast-spmd-param-class-list-len (& state.args)) param-count))
        (Err
          "parse: :spmd-callable args must contain one class per ordinary parameter")]
      [(>= state.index-param param-count)
        (Err "parse: :spmd-callable index-param is outside the parameter list")]
      [else
        (Ok
          (ast.AstSpmdSpecialization
            state.lanes
            (box state.args)
            state.result
            state.index-param))])))

(define (parse-ast-spmd-param-classes-eq-at?
  [left : (& left ast.AstSpmdParamClassList)]
  [right : (& right ast.AstSpmdParamClassList)]) : bool
  (for [index (iterator.range 0 (ast.ast-spmd-param-class-list-len left))]
    (unless (< index (ast.ast-spmd-param-class-list-len right)) (return false))
    (match (ast.ast-spmd-param-class-list-get left index Uniform)
      [(Uniform)
        (match (ast.ast-spmd-param-class-list-get right index Varying)
          [(Uniform) unit]
          [_ (return false)])]
      [(Varying)
        (match (ast.ast-spmd-param-class-list-get right index Uniform)
          [(Varying) unit]
          [_ (return false)])]))
  (=
    (ast.ast-spmd-param-class-list-len left)
    (ast.ast-spmd-param-class-list-len right)))

(define (parse-ast-spmd-specialization-eq?
  [left : (& ast.AstSpmdSpecialization)]
  [right : (& right ast.AstSpmdSpecialization)]) : bool
  (and
    (= left.lanes right.lanes)
    (= left.result right.result)
    (= left.index-param right.index-param)
    (parse-ast-spmd-param-classes-eq-at?
      (& (__tl-box-place left.args))
      (& (__tl-box-place right.args)))))

(define (parse-ast-spmd-specialization-present-at?
  [items : (& items ast.AstSpmdSpecializationList)]
  [wanted : (& ast.AstSpmdSpecialization)]) : bool
  (for [index (iterator.range 0 (ast.ast-spmd-specialization-list-len items))]
    (when
      (parse-ast-spmd-specialization-eq?
        (&
          (ast.ast-spmd-specialization-list-get
            items
            index
            (owned_view.compiler-owned-reference-shared-view wanted)))
        wanted)
      (return true)))
  false)

(define (parse-ast-spmd-specializations
  [dispatch : sym_i64_env.SymI64Env]
  [items : (& program (Slice reader.SpannedSexpr))]
  [param-count : i64]
  [out : ast.AstSpmdSpecializationList]) : ResultAstSpmdCallable
  (match items
    [(slice)
      (if (= (ast.ast-spmd-specialization-list-len (& out)) 0)
        (Err
          (parse-kind-message
            (MalformedForm)
            "parse: :spmd-callable expects at least one specialization"))
        (Ok (Callable out)))]
    [(slice item-node & rest)
      (match (reader.sexpr-view item-node)
        [(List (slice (Sym name _) & fields))
          (if (=
            (ci.intern-syntax-id-value name)
            (cbi.compiler-builtin-ctfe "specialization"))
            (let
              [specialization
                (try
                  (parse-ast-spmd-specialization dispatch fields param-count))]
              (if (parse-ast-spmd-specialization-present-at?
                (& out)
                (& specialization))
                (Err "parse: duplicate :spmd-callable specialization")
                (let
                  [next : ast.AstSpmdSpecializationList out]
                  (ast.ast-spmd-specialization-list-push
                    (&mut next)
                    specialization)
                  (parse-ast-spmd-specializations
                    dispatch
                    rest
                    param-count
                    next))))
            (Err
              (parse-kind-message
                (MalformedForm)
                "parse: :spmd-callable expects specialization forms")))]
        [(List (slice _ & _))
          (Err
            (parse-kind-message
              (MalformedForm)
              "parse: malformed :spmd-callable specialization"))]
        [_
          (Err
            (parse-kind-message
              (MalformedForm)
              "parse: malformed :spmd-callable specialization"))])]))

(define (parse-ast-define-fn-spmd-callable-tail
  [dispatch : sym_i64_env.SymI64Env]
  [tail : (& program (Slice reader.SpannedSexpr))]
  [param-count : i64]) : ResultAstSpmdCallable
  (parse-ast-spmd-specializations
    dispatch
    tail
    param-count
    (ast.ast-spmd-specialization-list-new)))

(define (parse-ast-define-fn-export-tail
  [dispatch : sym_i64_env.SymI64Env]
  [tail : (& program (Slice reader.SpannedSexpr))]) : ResultAstFnExport
  (match tail
    [(slice (Str value-id _))
      (if (>
        (string.string-length
          (ci.intern-compat-state-id-str
            (& (compiler-parse-dispatch-intern-state dispatch))
            value-id))
        0)
        (Ok (ast.ast-fn-export-id value-id))
        (Err "parse: define :export-symbol must not be empty"))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed define :export-symbol metadata"))]))

(define (parse-ast-metadata-form?
  [dispatch : sym_i64_env.SymI64Env]
  [item : reader.SpannedSexpr]) : bool
  (match (reader.sexpr-view item)
    [(List (slice (Sym key _) & _)) (compiler-parse-metadata-key? dispatch key)]
    [_ false]))

(define (parse-ast-define-fn-finish
  [name : i64]
  [params : (& ast.AstParamList)]
  [ret : ast.AstType]
  [body : i64]
  [export : ast.AstFnExport]
  [spmd-callable : (& ast.AstSpmdCallable)]
  [cold? : bool]) : ResultAstDecl
  (let
    [export?
      (match export
        [(Export _) true]
        [_ false])]
    [callable?
      (match spmd-callable
        [(Callable _) true]
        [_ false])]
    [comptime? (ast-param-list-has-comptime? params)]
    (cond
      [(and export? callable?)
        (Err
          "parse: define :spmd-callable cannot be combined with :export-symbol")]
      [(and comptime? export?)
        (Err
          "parse: define :export-symbol cannot be used on functions with comptime parameters")]
      [(and comptime? callable?)
        (Err
          "parse: define :spmd-callable cannot be used on functions with comptime parameters")]
      [else
        (Ok
          (ast.ast-decl-def-fn-metadata-id
            (ast.ast-decl-meta-runtime-with-aggregate-markers
              (if cold?
                ast.ast-decl-cold-bit
                0))
            name
            (owned_view.compiler-owned-reference-shared-view params)
            ret
            body
            (&
              (ast.ast-fn-metadata-full
                export
                (owned_view.compiler-owned-reference-shared-view spmd-callable)))))])))

(define (parse-ast-define-fn-rest
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [name : i64]
  [params : (& ast.AstParamList)]
  [export : ast.AstFnExport]
  [seen-export : bool]
  [spmd-callable : (& ast.AstSpmdCallable)]
  [seen-spmd-callable : bool]
  [cold? : bool]
  [rest : reader.SpannedSexpr]) : ResultAstDecl
  (match (reader.spanned-sexpr-view rest)
    [(List (slice first & _) _)
      (let
        [tail (reader.spanned-sexpr-drop rest 1)]
        (if (sexpr-colon? first)
          (match (reader.spanned-sexpr-view tail)
            [(List (slice ret & _) _)
              (let
                [body-tail (reader.spanned-sexpr-drop tail 1)]
                [parsed-ret (try (parse-ast-type-spanned dispatch pools ret))]
                [parsed-body
                  (try
                    (parse-ast-body-tail
                      dispatch
                      pools
                      body-tail
                      "parse: malformed function definition"))]
                (parse-ast-define-fn-finish
                  name
                  params
                  parsed-ret
                  parsed-body
                  export
                  spmd-callable
                  cold?))]
            [_
              (Err
                (parse-kind-message
                  (MalformedForm)
                  "parse: malformed function definition"))])
          (if (parse-ast-metadata-form? dispatch first)
            (match (reader.sexpr-view first)
              [(List (slice (Sym key _) & after-key))
                (cond
                  [(=
                      (ci.intern-syntax-id-value key)
                      (cbi.compiler-builtin-ctfe ":export-symbol"))
                    (if seen-export
                      (Err "parse: duplicate define :export-symbol metadata")
                      (let
                        [parsed-export
                          (try
                            (parse-ast-define-fn-export-tail dispatch after-key))]
                        (parse-ast-define-fn-rest
                          dispatch
                          pools
                          name
                          params
                          parsed-export
                          true
                          spmd-callable
                          seen-spmd-callable
                          cold?
                          tail)))]
                  [(=
                      (ci.intern-syntax-id-value key)
                      (cbi.compiler-builtin-ctfe ":spmd-callable"))
                    (if seen-spmd-callable
                      (Err "parse: duplicate define :spmd-callable metadata")
                      (let
                        [parsed-callable
                          (try
                            (parse-ast-define-fn-spmd-callable-tail
                              dispatch
                              after-key
                              (ast.ast-param-list-len params)))]
                        (parse-ast-define-fn-rest
                          dispatch
                          pools
                          name
                          params
                          export
                          seen-export
                          (& parsed-callable)
                          true
                          cold?
                          tail)))]
                  [(string.eq
                      (compiler-parse-dispatch-syntax-id-text dispatch key)
                      ":cold")
                    (cond
                      [cold? (Err "parse: duplicate define :cold metadata")]
                      [(!= (length after-key) 0)
                        (Err "parse: define :cold expects no arguments")]
                      [else
                        (parse-ast-define-fn-rest
                          dispatch
                          pools
                          name
                          params
                          export
                          seen-export
                          spmd-callable
                          seen-spmd-callable
                          true
                          tail)])]
                  [(compiler-parse-metadata-key? dispatch key)
                    (Err
                      (str_cat.str-cat
                        "parse: unknown define metadata "
                        (compiler-parse-dispatch-syntax-id-text dispatch key)))]
                  [else
                    (Err
                      (parse-kind-message
                        (MalformedForm)
                        "parse: malformed function metadata"))])]
              [_
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: malformed function definition"))])
            (let
              [parsed-body
                (try
                  (parse-ast-body-tail
                    dispatch
                    pools
                    rest
                    "parse: malformed function definition"))]
              (parse-ast-define-fn-finish
                name
                params
                (Unit)
                parsed-body
                export
                spmd-callable
                cold?)))))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed function definition"))]))

(define (parse-ast-define-fn
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [name : i64]
  [params : reader.SpannedSexpr]
  [rest : reader.SpannedSexpr]) : ResultAstDecl
  (let
    [parsed-params (try (parse-ast-param-list dispatch pools params))]
    (compiler-parse-semantic-param-list-origins! dispatch params)
    (parse-ast-define-fn-rest
      dispatch
      pools
      name
      (& parsed-params)
      No
      false
      (& (No))
      false
      false
      rest)))

(define (parse-ast-define
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstDecl
  (match (reader.spanned-sexpr-view rest)
    [(List (slice head & _) _)
      (let
        [after-name (reader.spanned-sexpr-drop rest 1)]
        (match (reader.spanned-sexpr-view head)
          [(Sym name _)
            (compiler-parse-semantic-token-origin!
              dispatch
              head
              CompilerParseSemanticOriginKind.ValueName)
            (parse-ast-define-value
              dispatch
              pools
              (ci.intern-syntax-id-value name)
              after-name)]
          [(List (slice name-node & _) _)
            (let
              [params (reader.spanned-sexpr-drop head 1)]
              (match (reader.spanned-sexpr-view name-node)
                [(Sym name _)
                  (compiler-parse-semantic-token-origin!
                    dispatch
                    name-node
                    CompilerParseSemanticOriginKind.ValueName)
                  (parse-ast-define-fn
                    dispatch
                    pools
                    (ci.intern-syntax-id-value name)
                    params
                    after-name)]
                [_
                  (Err
                    (parse-kind-message
                      (MalformedForm)
                      "parse: malformed define"))]))]
          [_
            (Err (parse-kind-message (MalformedForm) "parse: malformed define"))]))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed define"))]))

(define (parse-ast-defmacro
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstDecl
  (match (reader.spanned-sexpr-view rest)
    [(List (slice header colon ret & _) _)
      (match (reader.spanned-sexpr-view header)
        [(List (slice (Sym name _) & params) _)
          (if (sexpr-colon? colon)
            (let
              [parsed-params
                (try (parse-ast-macro-param-list dispatch pools params))]
              (compiler-parse-semantic-param-list-origins!-items
                dispatch
                params)
              (let
                [parsed-ret (try (parse-ast-type-spanned dispatch pools ret))]
                [enclosing : i64
                  (bit-and compiler-parse-qualified-type-literal-state 1)]
                [_
                  (set!
                    compiler-parse-qualified-type-literal-state
                    (bit-and compiler-parse-qualified-type-literal-state 2))]
                [body-result : ResultAstExpr
                  (parse-ast-body-tail
                    dispatch
                    pools
                    (reader.spanned-sexpr-drop rest 3)
                    "parse: malformed defmacro")]
                [qualified : bool
                  (not
                    (=
                      (bit-and compiler-parse-qualified-type-literal-state 1)
                      0))]
                (set!
                  compiler-parse-qualified-type-literal-state
                  (bit-or
                    (bit-and compiler-parse-qualified-type-literal-state 2)
                    (bit-or
                      enclosing
                      (if qualified
                        2
                        0))))
                (Ok
                  (ast.ast-decl-with-aggregate-markers
                    (ast.ast-decl-def-macro-id
                      (ci.intern-syntax-id-value name)
                      parsed-params
                      parsed-ret
                      (try body-result))
                    (if qualified
                      4
                      0)))))
            (Err
              (parse-kind-message
                (MalformedForm)
                "parse: expected ':' in macro definition")))]
        [_
          (Err (parse-kind-message (MalformedForm) "parse: malformed defmacro"))])]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed defmacro"))]))

(define (parse-ast-extern-varargs-typed-name?
  [dispatch : sym_i64_env.SymI64Env]
  [name-id : ci.InternSyntaxId]) : bool
  ;; Unlike the fixed open tail `...`, typed tails encode their type in the
  ;; symbol spelling (`...T`) and therefore require this content boundary.
  (let
    [name : String (compiler-parse-dispatch-syntax-id-text dispatch name-id)]
    (if (> (string.string-length name) 3)
      (string.eq (string.substring name 0 3) "...")
      false)))

(define (parse-ast-extern-varargs-tail-id
  [dispatch : sym_i64_env.SymI64Env]
  [name-id : ci.InternSyntaxId]) : i64
  (let
    [intern-state : ci.InternCompatState
      (compiler-parse-dispatch-intern-state dispatch)]
    [name : String (ci.intern-compat-state-syntax-id-text intern-state name-id)]
    [tail : String (string.substring name 3 (- (string.string-length name) 3))]
    (ci.intern-id-value
      (ci.intern-compat-state-source-slice-id
        (&mut intern-state)
        tail
        0
        (string.string-length tail)))))

(define (parse-ast-extern-varargs-open? [name-id : ci.InternSyntaxId]) : bool
  (= (ci.intern-syntax-id-value name-id) (cbi.compiler-builtin-ctfe "...")))

(define (parse-ast-extern-varargs-tail-type
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [name-id : ci.InternSyntaxId]) : ResultAstType
  (if (parse-ast-extern-varargs-typed-name? dispatch name-id)
    (parse-ast-type
      dispatch
      pools
      (Sym
        (ci.intern-syntax-id-from-raw
          (parse-ast-extern-varargs-tail-id dispatch name-id))
        (token.SourceSpan 0 0 0 0)))
    (Err
      (parse-kind-message
        (MalformedForm)
        "parse: expected typed extern varargs tail"))))

(define (parse-ast-extern-head-fixed-param
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [item : reader.SpannedSexpr]) : ResultAstExternHeadItem
  (let
    [param (try (parse-ast-param dispatch pools item))]
    (compiler-parse-semantic-param-origin! dispatch item)
    (match param
      [(Param _ ty comptime?)
        (if comptime?
          (Err "parse: extern parameters cannot be comptime")
          (Ok (Param ty)))])))

(define (parse-ast-extern-head-bracket-item
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [item : reader.SpannedSexpr]
  [items : (& program (Slice reader.SpannedSexpr))]) : ResultAstExternHeadItem
  (match items
    [(slice _ colon ty-node)
      (if (sexpr-colon? colon)
        (match (reader.spanned-sexpr-view ty-node)
          [(Sym ty-name ty-span)
            (if (parse-ast-extern-varargs-open? ty-name)
              (Err
                (parse-kind-message
                  (MalformedForm)
                  "parse: extern typed varargs tail needs a type"))
              (if (parse-ast-extern-varargs-typed-name? dispatch ty-name)
                (let
                  [tail-ty
                    (try
                      (parse-ast-extern-varargs-tail-type
                        dispatch
                        pools
                        ty-name))]
                  (compiler-parse-semantic-type-origins!
                    dispatch
                    (Sym
                      (ci.intern-syntax-id-from-raw
                        (parse-ast-extern-varargs-tail-id dispatch ty-name))
                      (token.SourceSpan
                        (token.span-start-line ty-span)
                        (+ (token.span-start-col ty-span) 3)
                        (token.span-end-line ty-span)
                        (token.span-end-col ty-span))))
                  (Ok (VarargsTyped tail-ty)))
                (parse-ast-extern-head-fixed-param dispatch pools item)))]
          [_ (parse-ast-extern-head-fixed-param dispatch pools item)])
        (parse-ast-extern-head-fixed-param dispatch pools item))]
    [_ (parse-ast-extern-head-fixed-param dispatch pools item)]))

(define (parse-ast-extern-head-item
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [item : reader.SpannedSexpr]) : ResultAstExternHeadItem
  (match (reader.spanned-sexpr-view item)
    [(Sym name _)
      (if (parse-ast-extern-varargs-open? name)
        (Ok (VarargsOpen))
        (if (parse-ast-extern-varargs-typed-name? dispatch name)
          (Err
            (parse-kind-message
              (MalformedForm)
              "parse: typed extern varargs tail must use bracket syntax"))
          (Err
            (parse-kind-message
              (MalformedForm)
              "parse: malformed extern function head"))))]
    [(BracketList items _)
      (parse-ast-extern-head-bracket-item dispatch pools item items)]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed extern function head"))]))

(define (parse-ast-extern-head-items
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [items : reader.SpannedSexpr]) : ResultAstExternHeader
  (match (reader.spanned-sexpr-view items)
    [(List (slice) _) (Ok -1 (ast.ast-type-list-new) (C))]
    [(List (slice item & _) _)
      (let
        [tail (reader.spanned-sexpr-drop items 1)]
        [item : reader.SpannedSexpr item]
        [tail : reader.SpannedSexpr tail]
        [parsed-item (try (parse-ast-extern-head-item dispatch pools item))]
        (match parsed-item
          [(Param ty)
            (match (parse-ast-extern-head-items dispatch pools tail)
              [(Ok _ parsed-tail parsed-abi)
                (Ok
                  -1
                  (ast.ast-type-cons-with-pools pools (& ty) (& parsed-tail))
                  parsed-abi)]
              [(Err message) (Err message)])]
          [(VarargsOpen)
            (match (reader.spanned-sexpr-view tail)
              [(List (slice) _) (Ok -1 (ast.ast-type-list-new) (CVarargsOpen))]
              [_
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: extern varargs tail must be final"))])]
          [(VarargsTyped tail-ty)
            (match (reader.spanned-sexpr-view tail)
              [(List (slice) _)
                (Ok -1 (ast.ast-type-list-new) (CVarargsTyped tail-ty))]
              [_
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: extern varargs tail must be final"))])]))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed extern function head"))]))

(define (parse-ast-extern-header
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [head : reader.SpannedSexpr]) : ResultAstExternHeader
  (match (reader.spanned-sexpr-view head)
    [(List (slice (Sym name _) & _) _)
      (let
        [params (reader.spanned-sexpr-drop head 1)]
        (match (parse-ast-extern-head-items dispatch pools params)
          [(Ok _ param-types abi)
            (Ok (ci.intern-syntax-id-value name) param-types abi)]
          [(Err message) (Err message)]))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed extern function head"))]))

(define (parse-ast-extern-c-varargs-legacy-message) : String
  "parse: legacy :abi c-varargs metadata is retired; use function-head ... or ...T varargs")

(define (parse-ast-extern-abi-tail
  [dispatch : sym_i64_env.SymI64Env]
  [tail : (& program (Slice reader.SpannedSexpr))]) : ResultAstExternAbi
  (match tail
    [(slice (Sym name _))
      (if (= (ci.intern-syntax-id-value name) cbi.compiler-builtin-id-fix-c)
        (Ok (C))
        (if (=
          (ci.intern-syntax-id-value name)
          (cbi.compiler-builtin-ctfe "c-varargs"))
          (Err (parse-ast-extern-c-varargs-legacy-message))
          (Err
            (str_cat.str-cat
              "parse: unknown extern ABI "
              (compiler-parse-dispatch-syntax-id-text dispatch name)))))]
    [(slice (Sym name _) (Int _ _ _))
      (if (=
        (ci.intern-syntax-id-value name)
        (cbi.compiler-builtin-ctfe "c-varargs"))
        (Err (parse-ast-extern-c-varargs-legacy-message))
        (Err
          (str_cat.str-cat
            "parse: unknown extern ABI "
            (compiler-parse-dispatch-syntax-id-text dispatch name))))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed extern :abi metadata"))]))

(define (parse-ast-extern-string-tail
  [dispatch : sym_i64_env.SymI64Env]
  [key : String]
  [tail : (& program (Slice reader.SpannedSexpr))]) : ResultAstExternSymbol
  (match tail
    [(slice (Str value-id _))
      (let
        [value : String (compiler-parse-dispatch-copy-id-str dispatch value-id)]
        (if (> (string.string-length value) 0)
          (Ok value value-id)
          (Err (str_cat.str-cat "parse: extern " key " must not be empty"))))]
    [_
      (Err
        (str_cat.str-cat
          (parse-kind-message (MalformedForm) "parse: malformed extern ")
          key
          " metadata"))]))

(define (parse-ast-extern-symbol-tail
  [dispatch : sym_i64_env.SymI64Env]
  [tail : (& program (Slice reader.SpannedSexpr))]) : ResultAstExternSymbol
  (parse-ast-extern-string-tail dispatch ":symbol" tail))

(define (parse-ast-extern-abi-combine
  [base : ast.AstExternAbi]
  [parsed : ast.AstExternAbi]) : ResultAstExternAbi
  (if (ast.ast-extern-abi-c-varargs? (& base))
    (match parsed
      [(C) (Ok base)]
      [_ (Err "parse: extern varargs tail cannot be combined with another ABI")])
    (Ok parsed)))

(define (parse-ast-extern-items
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [items : (& program (Slice reader.SpannedSexpr))]
  [abi : ast.AstExternAbi]
  [symbol-id : ci.InternId]
  [link-inputs : (&mut link-inputs ast.AstExternLinkInputList)]
  [seen-abi : bool]
  [seen-symbol : bool]) : ResultAstExternParts
  (match items
    [(slice head & tail)
      (if (sexpr-colon? head)
        (match tail
          [(slice ty)
            (let
              [parsed-ty (try (parse-ast-type-spanned dispatch pools ty))]
              (Ok abi symbol-id seen-abi parsed-ty))]
          [_
            (Err (parse-kind-message (MalformedForm) "parse: malformed extern"))])
        (match (reader.sexpr-view head)
          [(List (slice (Sym key _) & after-key))
            (cond
              [(=
                  (ci.intern-syntax-id-value key)
                  (cbi.compiler-builtin-ctfe ":abi"))
                (if seen-abi
                  (Err "parse: duplicate extern :abi metadata")
                  (let
                    [parsed-abi
                      (try (parse-ast-extern-abi-tail dispatch after-key))]
                    (parse-ast-extern-items
                      dispatch
                      pools
                      tail
                      parsed-abi
                      symbol-id
                      link-inputs
                      true
                      seen-symbol)))]
              [(=
                  (ci.intern-syntax-id-value key)
                  (cbi.compiler-builtin-ctfe ":symbol"))
                (if seen-symbol
                  (Err "parse: duplicate extern :symbol metadata")
                  (match (parse-ast-extern-symbol-tail dispatch after-key)
                    [(Ok _ parsed-symbol-id)
                      (parse-ast-extern-items
                        dispatch
                        pools
                        tail
                        abi
                        parsed-symbol-id
                        link-inputs
                        seen-abi
                        true)]
                    [(Err message) (Err message)]))]
              [(=
                  (ci.intern-syntax-id-value key)
                  (cbi.compiler-builtin-ctfe ":link-lib"))
                (match (parse-ast-extern-string-tail
                  dispatch
                  ":link-lib"
                  after-key)
                  [(Ok value _)
                    (ast.ast-extern-link-input-list-push
                      link-inputs
                      (ast.AstExternLinkInput.Lib value))
                    (parse-ast-extern-items
                      dispatch
                      pools
                      tail
                      abi
                      symbol-id
                      link-inputs
                      seen-abi
                      seen-symbol)]
                  [(Err message) (Err message)])]
              [(=
                  (ci.intern-syntax-id-value key)
                  (cbi.compiler-builtin-ctfe ":link-search"))
                (match (parse-ast-extern-string-tail
                  dispatch
                  ":link-search"
                  after-key)
                  [(Ok value _)
                    (ast.ast-extern-link-input-list-push
                      link-inputs
                      (ast.AstExternLinkInput.Search value))
                    (parse-ast-extern-items
                      dispatch
                      pools
                      tail
                      abi
                      symbol-id
                      link-inputs
                      seen-abi
                      seen-symbol)]
                  [(Err message) (Err message)])]
              [(=
                  (ci.intern-syntax-id-value key)
                  (cbi.compiler-builtin-ctfe ":link-arg"))
                (match (parse-ast-extern-string-tail
                  dispatch
                  ":link-arg"
                  after-key)
                  [(Ok value _)
                    (ast.ast-extern-link-input-list-push
                      link-inputs
                      (ast.AstExternLinkInput.Arg value))
                    (parse-ast-extern-items
                      dispatch
                      pools
                      tail
                      abi
                      symbol-id
                      link-inputs
                      seen-abi
                      seen-symbol)]
                  [(Err message) (Err message)])]
              [(compiler-parse-metadata-key? dispatch key)
                (Err
                  (str_cat.str-cat
                    "parse: unknown extern metadata "
                    (compiler-parse-dispatch-syntax-id-text dispatch key)))]
              [else
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: expected ':' in extern"))])]
          [_
            (Err
              (parse-kind-message
                (MalformedForm)
                "parse: expected ':' in extern"))]))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed extern"))]))

(define (parse-ast-extern-head-finish
  [pools : ast.AstNodePoolContext]
  [abi : ast.AstExternAbi]
  [symbol-id : ci.InternId]
  [seen-abi : bool]
  [param-types : (& ast.AstTypeList)]
  [ret : (& ast.AstType)]) : ResultAstExternParts
  (Ok
    abi
    symbol-id
    seen-abi
    (ast.ast-ty-func-with-pools
      pools
      (owned_view.compiler-owned-reference-shared-view param-types)
      ret)))

(define (parse-ast-extern-head-post-ret
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [items : (& program (Slice reader.SpannedSexpr))]
  [abi : (& ast.AstExternAbi)]
  [symbol-id : ci.InternId]
  [link-inputs : (&mut link-inputs ast.AstExternLinkInputList)]
  [seen-abi : bool]
  [seen-symbol : bool]
  [param-types : (& ast.AstTypeList)]
  [ret : (& ast.AstType)]) : ResultAstExternParts
  (match items
    [(slice)
      (parse-ast-extern-head-finish
        pools
        (owned_view.compiler-owned-reference-shared-view abi)
        symbol-id
        seen-abi
        param-types
        ret)]
    [(slice head & tail)
      (match (reader.sexpr-view head)
        [(List (slice (Sym key _) & after-key))
          (cond
            [(=
                (ci.intern-syntax-id-value key)
                (cbi.compiler-builtin-ctfe ":abi"))
              (if seen-abi
                (Err "parse: duplicate extern :abi metadata")
                (let
                  [parsed-abi
                    (try (parse-ast-extern-abi-tail dispatch after-key))]
                  [combined-abi
                    (try
                      (parse-ast-extern-abi-combine
                        (owned_view.compiler-owned-reference-shared-view abi)
                        parsed-abi))]
                  (parse-ast-extern-head-post-ret
                    dispatch
                    pools
                    tail
                    (& combined-abi)
                    symbol-id
                    link-inputs
                    true
                    seen-symbol
                    param-types
                    ret)))]
            [(=
                (ci.intern-syntax-id-value key)
                (cbi.compiler-builtin-ctfe ":symbol"))
              (if seen-symbol
                (Err "parse: duplicate extern :symbol metadata")
                (match (parse-ast-extern-symbol-tail dispatch after-key)
                  [(Ok _ parsed-symbol-id)
                    (parse-ast-extern-head-post-ret
                      dispatch
                      pools
                      tail
                      abi
                      parsed-symbol-id
                      link-inputs
                      seen-abi
                      true
                      param-types
                      ret)]
                  [(Err message) (Err message)]))]
            [(=
                (ci.intern-syntax-id-value key)
                (cbi.compiler-builtin-ctfe ":link-lib"))
              (match (parse-ast-extern-string-tail
                dispatch
                ":link-lib"
                after-key)
                [(Ok value _)
                  (ast.ast-extern-link-input-list-push
                    link-inputs
                    (ast.AstExternLinkInput.Lib value))
                  (parse-ast-extern-head-post-ret
                    dispatch
                    pools
                    tail
                    abi
                    symbol-id
                    link-inputs
                    seen-abi
                    seen-symbol
                    param-types
                    ret)]
                [(Err message) (Err message)])]
            [(=
                (ci.intern-syntax-id-value key)
                (cbi.compiler-builtin-ctfe ":link-search"))
              (match (parse-ast-extern-string-tail
                dispatch
                ":link-search"
                after-key)
                [(Ok value _)
                  (ast.ast-extern-link-input-list-push
                    link-inputs
                    (ast.AstExternLinkInput.Search value))
                  (parse-ast-extern-head-post-ret
                    dispatch
                    pools
                    tail
                    abi
                    symbol-id
                    link-inputs
                    seen-abi
                    seen-symbol
                    param-types
                    ret)]
                [(Err message) (Err message)])]
            [(=
                (ci.intern-syntax-id-value key)
                (cbi.compiler-builtin-ctfe ":link-arg"))
              (match (parse-ast-extern-string-tail
                dispatch
                ":link-arg"
                after-key)
                [(Ok value _)
                  (ast.ast-extern-link-input-list-push
                    link-inputs
                    (ast.AstExternLinkInput.Arg value))
                  (parse-ast-extern-head-post-ret
                    dispatch
                    pools
                    tail
                    abi
                    symbol-id
                    link-inputs
                    seen-abi
                    seen-symbol
                    param-types
                    ret)]
                [(Err message) (Err message)])]
            [(compiler-parse-metadata-key? dispatch key)
              (Err
                (str_cat.str-cat
                  "parse: unknown extern metadata "
                  (compiler-parse-dispatch-syntax-id-text dispatch key)))]
            [else
              (Err
                (parse-kind-message (MalformedForm) "parse: malformed extern"))])]
        [_ (Err (parse-kind-message (MalformedForm) "parse: malformed extern"))])]))

(define (parse-ast-extern-head-rest
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [items : (& program (Slice reader.SpannedSexpr))]
  [abi : (& ast.AstExternAbi)]
  [symbol-id : ci.InternId]
  [link-inputs : (&mut link-inputs ast.AstExternLinkInputList)]
  [seen-abi : bool]
  [seen-symbol : bool]
  [param-types : (& ast.AstTypeList)]) : ResultAstExternParts
  (match items
    [(slice head & tail)
      (if (sexpr-colon? head)
        (match tail
          [(slice ret & end)
            (match end
              [(slice)
                (let
                  [parsed-ret (try (parse-ast-type-spanned dispatch pools ret))]
                  (parse-ast-extern-head-finish
                    pools
                    (owned_view.compiler-owned-reference-shared-view abi)
                    symbol-id
                    seen-abi
                    param-types
                    (& parsed-ret)))]
              [_
                (let
                  [parsed-ret (try (parse-ast-type-spanned dispatch pools ret))]
                  (parse-ast-extern-head-post-ret
                    dispatch
                    pools
                    end
                    abi
                    symbol-id
                    link-inputs
                    seen-abi
                    seen-symbol
                    param-types
                    (& parsed-ret)))])]
          [_
            (Err (parse-kind-message (MalformedForm) "parse: malformed extern"))])
        (match (reader.sexpr-view head)
          [(List (slice (Sym key _) & after-key))
            (cond
              [(=
                  (ci.intern-syntax-id-value key)
                  (cbi.compiler-builtin-ctfe ":abi"))
                (if seen-abi
                  (Err "parse: duplicate extern :abi metadata")
                  (let
                    [parsed-abi
                      (try (parse-ast-extern-abi-tail dispatch after-key))]
                    [combined-abi
                      (try
                        (parse-ast-extern-abi-combine
                          (owned_view.compiler-owned-reference-shared-view abi)
                          parsed-abi))]
                    (parse-ast-extern-head-rest
                      dispatch
                      pools
                      tail
                      (& combined-abi)
                      symbol-id
                      link-inputs
                      true
                      seen-symbol
                      param-types)))]
              [(=
                  (ci.intern-syntax-id-value key)
                  (cbi.compiler-builtin-ctfe ":symbol"))
                (if seen-symbol
                  (Err "parse: duplicate extern :symbol metadata")
                  (match (parse-ast-extern-symbol-tail dispatch after-key)
                    [(Ok _ parsed-symbol-id)
                      (parse-ast-extern-head-rest
                        dispatch
                        pools
                        tail
                        abi
                        parsed-symbol-id
                        link-inputs
                        seen-abi
                        true
                        param-types)]
                    [(Err message) (Err message)]))]
              [(=
                  (ci.intern-syntax-id-value key)
                  (cbi.compiler-builtin-ctfe ":link-lib"))
                (match (parse-ast-extern-string-tail
                  dispatch
                  ":link-lib"
                  after-key)
                  [(Ok value _)
                    (ast.ast-extern-link-input-list-push
                      link-inputs
                      (ast.AstExternLinkInput.Lib value))
                    (parse-ast-extern-head-rest
                      dispatch
                      pools
                      tail
                      abi
                      symbol-id
                      link-inputs
                      seen-abi
                      seen-symbol
                      param-types)]
                  [(Err message) (Err message)])]
              [(=
                  (ci.intern-syntax-id-value key)
                  (cbi.compiler-builtin-ctfe ":link-search"))
                (match (parse-ast-extern-string-tail
                  dispatch
                  ":link-search"
                  after-key)
                  [(Ok value _)
                    (ast.ast-extern-link-input-list-push
                      link-inputs
                      (ast.AstExternLinkInput.Search value))
                    (parse-ast-extern-head-rest
                      dispatch
                      pools
                      tail
                      abi
                      symbol-id
                      link-inputs
                      seen-abi
                      seen-symbol
                      param-types)]
                  [(Err message) (Err message)])]
              [(=
                  (ci.intern-syntax-id-value key)
                  (cbi.compiler-builtin-ctfe ":link-arg"))
                (match (parse-ast-extern-string-tail
                  dispatch
                  ":link-arg"
                  after-key)
                  [(Ok value _)
                    (ast.ast-extern-link-input-list-push
                      link-inputs
                      (ast.AstExternLinkInput.Arg value))
                    (parse-ast-extern-head-rest
                      dispatch
                      pools
                      tail
                      abi
                      symbol-id
                      link-inputs
                      seen-abi
                      seen-symbol
                      param-types)]
                  [(Err message) (Err message)])]
              [(compiler-parse-metadata-key? dispatch key)
                (Err
                  (str_cat.str-cat
                    "parse: unknown extern metadata "
                    (compiler-parse-dispatch-syntax-id-text dispatch key)))]
              [else
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: expected ':' in extern"))])]
          [_
            (Err
              (parse-kind-message
                (MalformedForm)
                "parse: expected ':' in extern"))]))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed extern"))]))

(define (parse-ast-extern-function-head
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [head : reader.SpannedSexpr]
  [rest : (& program (Slice reader.SpannedSexpr))]) : ResultAstDecl
  (match (parse-ast-extern-header dispatch pools head)
    [(Ok name param-types abi)
      (let
        [link-inputs : ast.AstExternLinkInputList
          (ast.ast-extern-link-input-list-new)]
        [source-symbol : ci.InternId
          (ci.intern-syntax-id-renderable (ci.intern-syntax-id-from-raw name))]
        (match (parse-ast-extern-head-rest
          dispatch
          pools
          rest
          (& abi)
          source-symbol
          (&mut link-inputs)
          false
          false
          (& param-types))
          [(Ok parsed-abi parsed-symbol-id explicit-abi ty)
            (Ok
              (ast.ast-decl-extern-id
                name
                (Function)
                (Metadata
                  parsed-abi
                  parsed-symbol-id
                  link-inputs
                  (ast.ast-extern-metadata-flags
                    explicit-abi
                    (ci.intern-id-eq? parsed-symbol-id source-symbol))
                  No)
                ty))]
          [(Err message) (Err message)]))]
    [(Err message) (Err message)]))

(define (parse-ast-extern
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstDecl
  (match (reader.spanned-sexpr-view rest)
    [(List (slice name-node & after-name) _)
      (match (reader.spanned-sexpr-view name-node)
        [(Sym name _)
          (let
            [name-id : i64 (ci.intern-syntax-id-value name)]
            [source-symbol : ci.InternId (ci.intern-syntax-id-renderable name)]
            [link-inputs : ast.AstExternLinkInputList
              (ast.ast-extern-link-input-list-new)]
            (match (parse-ast-extern-items
              dispatch
              pools
              after-name
              (C)
              source-symbol
              (&mut link-inputs)
              false
              false)
              [(Ok parsed-abi parsed-symbol-id explicit-abi parsed-ty)
                (Ok
                  (ast.ast-decl-extern-id
                    name-id
                    (Value)
                    (Metadata
                      parsed-abi
                      parsed-symbol-id
                      link-inputs
                      (ast.ast-extern-metadata-flags
                        explicit-abi
                        (ci.intern-id-eq? parsed-symbol-id source-symbol))
                      No)
                    parsed-ty))]
              [(Err message) (Err message)]))]
        [_ (parse-ast-extern-function-head dispatch pools name-node after-name)])]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed extern"))]))

(define (parse-ast-defenum
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstDecl
  (match (reader.spanned-sexpr-view rest)
    [(List (slice (Sym name name-span) & variants) _)
      (let
        [name-id : i64 (ci.intern-syntax-id-value name)]
        [member-marker : i64
          (reader.sp-node-push
            (Int 0 (compiler-parse-marker "__tl_member_origin") name-span))]
        (compiler-parse-semantic-origin-push-components!
          name
          name-span
          (ModulePath)
          (TypeDefinition))
        (match (parse-ast-defenum-items
          dispatch
          pools
          variants
          (ast.ast-lifetime-list-new)
          (No)
          0
          false
          false
          false)
          [(Ok lifetimes cleanup markers parsed-variants)
            (reader.sp-node-pool-fill!
              member-marker
              (Int
                (unsafe
                  (cast
                    (ptr->int
                      (ptr-cast
                        (__tl_array-data parsed-variants.slots)
                        : (Ptr u8)))
                    : i64))
                (compiler-parse-marker "__tl_member_origin")
                name-span))
            (if (ast.ast-variant-def-list-empty? (& parsed-variants))
              (Err
                (parse-kind-message
                  (MalformedForm)
                  "parse: defenum needs at least one variant"))
              (if (ast.ast-lifetime-list-empty? (& lifetimes))
                (Ok
                  (ast.ast-decl-with-aggregate-markers
                    (ast.ast-decl-def-enum-id name-id cleanup parsed-variants)
                    markers))
                (Ok
                  (ast.ast-decl-with-aggregate-markers
                    (ast.ast-decl-def-enum-lifetimes-id
                      name-id
                      lifetimes
                      cleanup
                      parsed-variants)
                    markers))))]
          [(Err message) (Err message)]))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed defenum"))]))

(define (parse-ast-defstruct
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstDecl
  (match (reader.spanned-sexpr-view rest)
    [(List (slice (Sym name name-span) & fields) _)
      (let
        [name-id : i64 (ci.intern-syntax-id-value name)]
        [member-marker : i64
          (reader.sp-node-push
            (Int 0 (compiler-parse-marker "__tl_member_origin") name-span))]
        (compiler-parse-semantic-origin-push-components!
          name
          name-span
          (ModulePath)
          (TypeDefinition))
        (match (parse-ast-defstruct-items
          dispatch
          pools
          fields
          (ast.ast-lifetime-list-new)
          (& (Default))
          (No)
          0
          0
          (ast.ast-field-def-list-new)
          false
          false
          false
          false)
          [(Ok lifetimes repr cleanup markers parsed-fields)
            (reader.sp-node-pool-fill!
              member-marker
              (Int
                (unsafe
                  (cast
                    (ptr->int
                      (ptr-cast
                        (__tl_array-data parsed-fields.slots)
                        : (Ptr u8)))
                    : i64))
                (compiler-parse-marker "__tl_member_origin")
                name-span))
            (if (ast.ast-field-def-list-empty? (& parsed-fields))
              (Err
                (parse-kind-message
                  (MalformedForm)
                  "parse: defstruct needs at least one field"))
              (if (ast.ast-lifetime-list-empty? (& lifetimes))
                (Ok
                  (ast.ast-decl-with-aggregate-markers
                    (ast.ast-decl-def-struct-id
                      name-id
                      repr
                      cleanup
                      parsed-fields)
                    markers))
                (Ok
                  (ast.ast-decl-with-aggregate-markers
                    (ast.ast-decl-def-struct-lifetimes-id
                      name-id
                      lifetimes
                      repr
                      cleanup
                      parsed-fields)
                    markers))))]
          [(Err message)
            ;; Only the walk's end knows a struct `(:align N)` lacks
            ;; `(:repr c)`; locate the error at that form.
            (when
              (string.eq message (parse-ast-defstruct-align-needs-repr-c))
              (parse-ast-defstruct-note-align-form! dispatch fields))
            (Err message)]))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed defstruct"))]))

(define (parse-ast-defdispatch
  [dispatch : sym_i64_env.SymI64Env]
  [rest : reader.SpannedSexpr]) : ResultAstDecl
  (match (reader.spanned-sexpr-view rest)
    [(List (slice (Sym name _) & variants) _)
      (let
        [parsed-variants
          (try (parse-ast-dispatch-variant-list dispatch variants))]
        (if (ast.ast-dispatch-variant-list-empty? (& parsed-variants))
          (Err
            (parse-kind-message
              (MalformedForm)
              "parse: defdispatch needs at least one variant"))
          (Ok
            (ast.ast-decl-def-dispatch-id
              (ci.intern-syntax-id-value name)
              parsed-variants))))]
    [_
      (Err (parse-kind-message (MalformedForm) "parse: malformed defdispatch"))]))

(define (parse-ast-module-body-forms-into-vec
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [forms : (& program (Slice reader.SpannedSexpr))]
  [semantic-origins : (MutPtr ParseSemanticOriginVec)]
  [out : (&mut out ParseAstDeclVec)]) : ResultParseAstDeclVec
  (match forms
    [(slice) (Ok)]
    [(slice form & rest)
      (let
        [semantic-start : i64 out.semantic-origins.len]
        (compiler-parse-semantic-origin-capture-select!
          semantic-origins
          out.len)
        (match (parse-ast-decl-maybe-with-pools dispatch pools form)
          [(SomeDecl decl)
            (parse-ast-decl-vec-push-with-span
              out
              decl
              (compiler-parse-decl-origin-syntax-span dispatch form))
            (parse-ast-module-body-forms-into-vec
              dispatch
              pools
              rest
              semantic-origins
              out)]
          [(Decls decls)
            (set! out.semantic-origins.len semantic-start)
            (parse-ast-decl-vec-push-list! out (& decls))
            (parse-ast-module-body-forms-into-vec
              dispatch
              pools
              rest
              semantic-origins
              out)]
          [(NoDecl)
            (set! out.semantic-origins.len semantic-start)
            (parse-ast-module-body-forms-into-vec
              dispatch
              pools
              rest
              semantic-origins
              out)]
          [(Err message)
            (set! out.semantic-origins.len semantic-start)
            (Err message)]))]))

(define (parse-ast-module-body
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [name : i64]
  [body : (& program (Slice reader.SpannedSexpr))]) : ResultAstDecl
  (let
    [invocation : i64
      (compiler-parse-env-marker-value
        dispatch
        compiler-parse-invocation-marker-id)]
    [previous-capture : CompilerParseSemanticOriginCaptureState
      (compiler-parse-semantic-origin-capture-current)]
    [out : ParseAstDeclVec (parse-ast-decl-vec-new dispatch)]
    [result : ResultAstDecl
      (match (parse-ast-module-body-forms-into-vec
        dispatch
        pools
        body
        (unsafe
          (ptr-addr-of out.semantic-origins))
        (&mut out))
        [(Ok)
          (match (if (= invocation 0)
            (ParseModuleLists.Current)
            (unsafe
              (ptr-read
                (int->ptr invocation : (Ptr CompilerParseInvocationFrame))).modules))
            [(Current)
              (Ok
                (ast.ast-decl-module-body-id
                  name
                  (parse-ast-decl-vec-to-list (& out))))]
            [(Pending cell)
              (let
                [body : (Box ast.AstDeclList)
                  (box (ast.ast-decl-list-with-capacity 0))]
                [address : (MutPtr ast.AstDeclList)
                  (unsafe
                    (ptr-read
                      (ptr-cast
                        (ptr-addr-of body)
                        : (Ptr (MutPtr ast.AstDeclList)))))]
                (pending_modules.push-ref!
                  (&mut (array-ref cell 0))
                  (ParsePendingModule out address))
                (Ok (ModuleBody name body)))])]
        [(Err message) (Err message)])]
    (compiler-parse-semantic-origin-capture-restore! previous-capture)
    result))

(define (parse-ast-module
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstDecl
  (match (reader.spanned-sexpr-view rest)
    [(List (slice (Sym name span) & end) _)
      (compiler-parse-semantic-origin-push-components!
        name
        span
        (ModuleDefinition)
        (ModuleDefinition))
      (match end
        [(slice) (Ok (ast.ast-decl-module-id (ci.intern-syntax-id-value name)))]
        [_
          (parse-ast-module-body
            dispatch
            pools
            (ci.intern-syntax-id-value name)
            end)])]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed module"))]))

(define (parse-ast-import-spec
  [kind : ast.AstImportKind]
  [path : String]
  [module-name : ast.AstMaybeModuleName]
  [alias : ast.AstMaybeImportAlias]
  [span : ast.AstSourceSpan]) : ResultAstDecl
  (Ok
    (Import
      (ast.ast-decl-meta-runtime-shared-view)
      (Spec kind (string.copy (& path)) module-name alias (box span)))))

(define (parse-ast-import-alias
  [kind : ast.AstImportKind]
  [path : String]
  [module-name : ast.AstMaybeModuleName]
  [tail : reader.SpannedSexpr]
  [span : ast.AstSourceSpan]) : ResultAstDecl
  (match (reader.spanned-sexpr-view tail)
    [(List (slice (Sym as-name _) (Sym alias alias-span)) _)
      (if (=
        (ci.intern-syntax-id-value as-name)
        (cbi.compiler-builtin-ctfe "as"))
        (begin
          (compiler-parse-semantic-origin-push-components!
            alias
            alias-span
            (ModulePath)
            (ImportAlias))
          (parse-ast-import-spec
            kind
            path
            module-name
            (Some (ci.intern-syntax-id-value alias))
            span))
        (Err (parse-kind-message (MalformedForm) "parse: malformed import")))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed import"))]))

(define (parse-ast-import-macro-tail
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [call-form : reader.SpannedSexpr]
  [tail : reader.SpannedSexpr]
  [span : ast.AstSourceSpan]) : ResultAstDecl
  (let
    [call-expr (try (parse-ast-expr-with-pools dispatch pools call-form))]
    (match (ast.ast-expr-unspan-with-pools
      pools
      (& (ast.ast-node-pool-context-expr-get pools call-expr)))
      [(Call _ _)
        (match (reader.spanned-sexpr-view tail)
          [(List (slice) _)
            (parse-ast-import-spec (Macro call-expr No) "" No No span)]
          [(List (slice (Sym head _) & _) _)
            (if (=
              (ci.intern-syntax-id-value head)
              (cbi.compiler-builtin-ctfe "as"))
              (parse-ast-import-alias (Macro call-expr No) "" No tail span)
              (Err
                (parse-kind-message (MalformedForm) "parse: malformed import")))]
          [_
            (Err (parse-kind-message (MalformedForm) "parse: malformed import"))])]
      [_
        (Err
          (parse-kind-message
            (MalformedForm)
            "parse: import macro operand must be a call"))])))

(define (parse-ast-dotted-import-default-alias-start [name : (& name str)]) : i64
  (let
    [n : i64 (string.string-length name)]
    [start : i64 0]
    (for [i (iterator.range 0 n)]
      (if (string.char-eq (string.string-ref name i) '.')
        (set! start (+ i 1))
        unit))
    start))

(define (parse-ast-dotted-import-default-alias [name : (& str)]) : String
  (let
    [start : i64 (parse-ast-dotted-import-default-alias-start name)]
    (string.substring name start (- (string.string-length name) start))))

(define (parse-ast-dotted-import-default-alias-id-with-state
  [intern-state : (& ci.InternCompatState)]
  [name-id : i64]) : i64
  (ci.intern-compat-state-dotted-final-id intern-state name-id))

(define (parse-ast-dotted-import-wildcard? [name : (& name str)]) : bool
  (let
    [n : i64 (string.string-length name)]
    (and (>= n 2) (string.eq (string.substring name (- n 2) 2) ".*"))))

(define (compiler-parse-semantic-import-path-origins!
  [dispatch : sym_i64_env.SymI64Env]
  [module-name : ci.InternSyntaxId]
  [span : token.SourceSpan]) : unit
  (let
    [intern-state : ci.InternCompatState
      (compiler-parse-dispatch-intern-state dispatch)]
    [text : String
      (ci.intern-compat-state-syntax-id-text intern-state module-name)]
    [wildcard : bool (parse-ast-dotted-import-wildcard? text)]
    (if wildcard
      (compiler-parse-semantic-origin-push-components!
        (ci.intern-syntax-id-from-raw
          (ci.intern-compat-state-dotted-prefix-id
            intern-state
            (ci.intern-syntax-id-value module-name)))
        (token.SourceSpan
          (token.span-start-line span)
          (token.span-start-col span)
          (token.span-end-line span)
          (- (token.span-end-col span) 2))
        (ModulePath)
        (ModulePath))
      (compiler-parse-semantic-origin-push-components!
        module-name
        span
        (ModulePath)
        (ModulePath)))
    unit))

(define (compiler-parse-semantic-default-import-alias-origin!
  [dispatch : sym_i64_env.SymI64Env]
  [module-name : ci.InternSyntaxId]
  [span : token.SourceSpan]) : unit
  (let
    [intern-state : ci.InternCompatState
      (compiler-parse-dispatch-intern-state dispatch)]
    [text : String
      (ci.intern-compat-state-syntax-id-text intern-state module-name)]
    [start-line : i64 (token.span-start-line span)]
    [start-col : i64 (token.span-start-col span)]
    [end-line : i64 (token.span-end-line span)]
    (if (parse-ast-dotted-import-wildcard? text)
      unit
      (let
        [start : i64 (parse-ast-dotted-import-default-alias-start text)]
        [n : i64 (string.string-length text)]
        (compiler-parse-semantic-origin-push!
          (ImportAlias)
          (ci.intern-id-value
            (ci.intern-compat-state-source-slice-id
              (&mut intern-state)
              text
              start
              (- n start)))
          (token.SourceSpan
            start-line
            (+ start-col start)
            end-line
            (+ start-col n)))))))

(define (parse-ast-dotted-import-tail
  [dispatch : sym_i64_env.SymI64Env]
  [module-name-id : i64]
  [tail : reader.SpannedSexpr]
  [span : ast.AstSourceSpan]) : ResultAstDecl
  (let
    [intern-state : ci.InternCompatState
      (compiler-parse-dispatch-intern-state dispatch)]
    [module-name : String
      (compiler-parse-name-text-with-state intern-state module-name-id)]
    (if (not (module_name.compiler-module-name-valid? module-name))
      (Err "parse: invalid dotted import module name")
      (if (parse-ast-dotted-import-wildcard? module-name)
        (match (reader.spanned-sexpr-view tail)
          [(List (slice) _)
            (let
              [target-id : i64
                (ci.intern-compat-state-dotted-prefix-id
                  intern-state
                  module-name-id)]
              (parse-ast-import-spec
                (ModuleAll)
                (ci.intern-compat-state-syntax-name-text-or
                  intern-state
                  target-id
                  "")
                (Some target-id)
                (Some cbi.compiler-builtin-id-fix-empty)
                span))]
          [_
            (Err
              "parse: wildcard import cannot use as; import a selected item instead")])
        (match (reader.spanned-sexpr-view tail)
          [(List (slice) _)
            (parse-ast-import-spec
              (Module)
              module-name
              (Some module-name-id)
              (Some
                (parse-ast-dotted-import-default-alias-id-with-state
                  (& intern-state)
                  module-name-id))
              span)]
          [(List (slice (Sym head _) & _) _)
            (if (=
              (ci.intern-syntax-id-value head)
              (cbi.compiler-builtin-ctfe "as"))
              (parse-ast-import-alias
                (Module)
                module-name
                (Some module-name-id)
                tail
                span)
              (Err
                (parse-kind-message (MalformedForm) "parse: malformed import")))]
          [_
            (Err (parse-kind-message (MalformedForm) "parse: malformed import"))])))))

(define (parse-ast-import
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]
  [span : ast.AstSourceSpan]) : ResultAstDecl
  (match (reader.spanned-sexpr-view rest)
    [(List (slice path-node & _) _)
      (let
        [tail (reader.spanned-sexpr-drop rest 1)]
        (match (reader.spanned-sexpr-view path-node)
          [(Str _ _)
            (Err
              "parse: string-path imports are no longer supported; use a dotted module identity")]
          [(Sym module-name module-span)
            (let
              [module-start-line : i64 module-span.start-line]
              [module-start-col : i64 module-span.start-col]
              [module-end-line : i64 module-span.end-line]
              [module-end-col : i64 module-span.end-col]
              (compiler-parse-semantic-import-path-origins!
                dispatch
                module-name
                (token.SourceSpan
                  module-start-line
                  module-start-col
                  module-end-line
                  module-end-col))
              (let
                [result : ResultAstDecl
                  (parse-ast-dotted-import-tail
                    dispatch
                    (ci.intern-syntax-id-value module-name)
                    tail
                    span)]
                (match (& result)
                  [(Ok _)
                    (match (reader.spanned-sexpr-view tail)
                      [(List (slice) _)
                        (compiler-parse-semantic-default-import-alias-origin!
                          dispatch
                          module-name
                          (token.SourceSpan
                            module-start-line
                            module-start-col
                            module-end-line
                            module-end-col))]
                      [_ unit])
                    result]
                  [(Err _) result])))]
          [(List (slice _ & _) _)
            (parse-ast-import-macro-tail dispatch pools path-node tail span)]
          [_
            (Err (parse-kind-message (MalformedForm) "parse: malformed import"))]))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed import"))]))

(define (parse-ast-include-str
  [dispatch : sym_i64_env.SymI64Env]
  [rest : reader.SpannedSexpr]) : ResultAstDecl
  (match (reader.spanned-sexpr-view rest)
    [(List (slice) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str expects name and string path"))]
    [(List (slice (Sym name _) (Str path-id _)) _)
      (Ok
        (IncludeStr
          (ci.intern-syntax-id-value name)
          (compiler-parse-dispatch-copy-id-str dispatch path-id)))]
    [(List (slice (Sym _ _) (Str _ _) & _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str expects exactly two operands"))]
    [(List (slice (Sym _ _) _ & _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str path must be a string"))]
    [(List (slice (Sym _ _)) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str expects name and string path"))]
    [(List (slice (Sym _ _) & _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str expects exactly two operands"))]
    [(List (slice _ & _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str name must be a symbol"))]
    [_
      (Err (parse-kind-message (MalformedForm) "parse: malformed include-str"))]))

(define (parse-ast-include-str-comptime
  [dispatch : sym_i64_env.SymI64Env]
  [rest : reader.SpannedSexpr]) : ResultAstDecl
  (match (reader.spanned-sexpr-view rest)
    [(List (slice) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str-comptime expects name and string path"))]
    [(List (slice (Sym name _) (Str path-id _)) _)
      (Ok
        (IncludeStrComptime
          (ci.intern-syntax-id-value name)
          (compiler-parse-dispatch-copy-id-str dispatch path-id)))]
    [(List (slice (Sym _ _) (Str _ _) & _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str-comptime expects exactly two operands"))]
    [(List (slice (Sym _ _) _ & _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str-comptime path must be a string"))]
    [(List (slice (Sym _ _)) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str-comptime expects name and string path"))]
    [(List (slice (Sym _ _) & _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str-comptime expects exactly two operands"))]
    [(List (slice _ & _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str-comptime name must be a symbol"))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed include-str-comptime"))]))

(define (parse-ast-include-str-lzss
  [dispatch : sym_i64_env.SymI64Env]
  [rest : reader.SpannedSexpr]) : ResultAstDecl
  (match (reader.spanned-sexpr-view rest)
    [(List (slice) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str-lzss expects name and string path"))]
    [(List (slice (Sym name _) (Str path _)) _)
      (Ok
        (IncludeStrLzss
          (ci.intern-syntax-id-value name)
          (compiler-parse-dispatch-copy-id-str dispatch path)))]
    [(List (slice (Sym _ _) (Str _ _) & _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str-lzss expects exactly two operands"))]
    [(List (slice (Sym _ _) _ & _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str-lzss path must be a string"))]
    [(List (slice (Sym _ _)) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str-lzss expects name and string path"))]
    [(List (slice (Sym _ _) & _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str-lzss expects exactly two operands"))]
    [(List (slice _ & _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-str-lzss name must be a symbol"))]
    [_
      (Err
        (parse-kind-message (MalformedForm) "parse: malformed include-str-lzss"))]))

(define (parse-ast-include-bin
  [dispatch : sym_i64_env.SymI64Env]
  [rest : reader.SpannedSexpr]) : ResultAstDecl
  (match (reader.spanned-sexpr-view rest)
    [(List (slice) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-bin expects name and string path"))]
    [(List (slice (Sym name _) (Str path-id _)) _)
      (Ok
        (IncludeBin
          (ci.intern-syntax-id-value name)
          (compiler-parse-dispatch-copy-id-str dispatch path-id)))]
    [(List (slice (Sym _ _) (Str _ _) & _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-bin expects exactly two operands"))]
    [(List (slice (Sym _ _) _ & _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-bin path must be a string"))]
    [(List (slice (Sym _ _)) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-bin expects name and string path"))]
    [(List (slice (Sym _ _) & _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-bin expects exactly two operands"))]
    [(List (slice _ & _) _)
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: include-bin name must be a symbol"))]
    [_
      (Err (parse-kind-message (MalformedForm) "parse: malformed include-bin"))]))

(define (parse-ast-test-body
  [pools : ast.AstNodePoolContext]
  [exprs : ast.AstExprList]) : i64
  (if (= exprs.len 1)
    (ast.ast-expr-list-get (& exprs) 0 0)
    (ast.ast-node-pool-context-expr-push pools (Begin exprs))))

(define (parse-ast-test-body-metadata-free?
  [dispatch : sym_i64_env.SymI64Env]
  [forms : reader.SpannedSexpr]) : bool
  (match (reader.spanned-sexpr-view forms)
    [(List items _) (parse-ast-test-body-metadata-free?-items dispatch items)]
    [_ false]))

(define (parse-ast-test-body-metadata-free?-items
  [dispatch : sym_i64_env.SymI64Env]
  [forms : (& program (Slice reader.SpannedSexpr))]) : bool
  (match forms
    [(slice) true]
    [(slice item & tail)
      (and
        (not (parse-ast-metadata-form? dispatch item))
        (parse-ast-test-body-metadata-free?-items dispatch tail))]))

;; Timeouts use positive decimal syntax. The ordinary integer token value is
;; reduced to i64 by the reader, so check the original digits before it wraps.
(define (parse-positive-test-timeout-ms [spelling : (& str)])
  (:cold) : i64
  (let
    [milliseconds : i64 0]
    (for [i (iterator.range 0 (string.string-length spelling))]
      (let
        [digit : i64
          (- (cast (string.string-ref spelling i) : i64) (cast '0' : i64))]
        (when
          (or
            (< digit 0)
            (> digit 9)
            (> milliseconds (/ (- 0x7fffffffffffffff digit) 10)))
          (return 0))
        (set! milliseconds (+ (* milliseconds 10) digit))))
    milliseconds))

(define (parse-ast-test-metadata-forms
  [dispatch : sym_i64_env.SymI64Env]
  [forms : reader.SpannedSexpr]
  [ignore-reason : (& ast.AstTestIgnoreReason)]
  [seen-ignore : bool]
  [slow : bool]
  [seen-slow : bool]
  [timeout-ms : i64]
  [should-fail : (& str)]) : ResultAstTestMetadataForms
  (match (reader.spanned-sexpr-view forms)
    [(List (slice) _)
      (Ok
        (ast.ast-test-metadata-new
          (owned_view.compiler-owned-reference-shared-view ignore-reason)
          slow
          timeout-ms
          (string.copy should-fail))
        forms)]
    [(List (slice item & _) _)
      (let
        [tail (reader.spanned-sexpr-drop forms 1)]
        (if (parse-ast-metadata-form? dispatch item)
          (match (reader.sexpr-view item)
            [(List (slice (Sym key _) & after-key))
              (cond
                [(=
                    (ci.intern-syntax-id-value key)
                    (cbi.compiler-builtin-ctfe ":ignore"))
                  (if seen-ignore
                    (Err "parse: duplicate test :ignore metadata")
                    (match after-key
                      [(slice (Str reason-id _))
                        (let
                          [reason : String
                            (compiler-parse-dispatch-copy-id-str
                              dispatch
                              reason-id)]
                          (if (= (string.string-length reason) 0)
                            (Err "parse: test :ignore reason must not be empty")
                            (parse-ast-test-metadata-forms
                              dispatch
                              tail
                              (& (Some reason))
                              true
                              slow
                              seen-slow
                              timeout-ms
                              should-fail)))]
                      [_
                        (Err
                          (parse-kind-message
                            (MalformedForm)
                            "parse: test :ignore metadata expects one string reason"))]))]
                [(=
                    (ci.intern-syntax-id-value key)
                    (cbi.compiler-builtin-ctfe ":slow"))
                  (if seen-slow
                    (Err "parse: duplicate test :slow metadata")
                    (match after-key
                      [(slice)
                        (parse-ast-test-metadata-forms
                          dispatch
                          tail
                          ignore-reason
                          seen-ignore
                          true
                          true
                          timeout-ms
                          should-fail)]
                      [_
                        (Err
                          (parse-kind-message
                            (MalformedForm)
                            "parse: test :slow metadata takes no values"))]))]
                [(=
                    (ci.intern-syntax-id-value key)
                    (cbi.compiler-builtin-ctfe ":should-fail"))
                  (if (> (string.string-length should-fail) 0)
                    (Err "parse: duplicate test :should-fail metadata")
                    (match after-key
                      [(slice (Str reason-id _))
                        (let
                          [reason : String
                            (compiler-parse-dispatch-copy-id-str
                              dispatch
                              reason-id)]
                          (if (= (string.string-length reason) 0)
                            (Err
                              "parse: test :should-fail rationale must not be empty")
                            (parse-ast-test-metadata-forms
                              dispatch
                              tail
                              ignore-reason
                              seen-ignore
                              slow
                              seen-slow
                              timeout-ms
                              (& reason))))]
                      [_
                        (Err
                          (parse-kind-message
                            (MalformedForm)
                            "parse: test :should-fail metadata expects one string rationale"))]))]
                [(=
                    (ci.intern-syntax-id-value key)
                    (cbi.compiler-builtin-ctfe ":timeout-ms"))
                  (if (> timeout-ms 0)
                    (Err "parse: duplicate test :timeout-ms metadata")
                    (match after-key
                      [(slice (Int value spelling-id _))
                        (let
                          [spelling : String (reader.sp-text spelling-id)]
                          [milliseconds : i64
                            (if (string.eq spelling "")
                              value
                              (parse-positive-test-timeout-ms (& spelling)))]
                          (if (> milliseconds 0)
                            (parse-ast-test-metadata-forms
                              dispatch
                              tail
                              ignore-reason
                              seen-ignore
                              slow
                              seen-slow
                              milliseconds
                              should-fail)
                            (Err
                              "parse: test :timeout-ms requires a positive signed 64-bit decimal integer")))]
                      [_
                        (Err
                          "parse: test :timeout-ms expects one positive integer")]))]
                [else
                  (Err
                    (str_cat.str-cat
                      "parse: unknown test metadata "
                      (compiler-parse-dispatch-syntax-id-text dispatch key)))])]
            [_
              (Err
                (parse-kind-message
                  (MalformedForm)
                  "parse: malformed test metadata"))])
          (if (parse-ast-test-body-metadata-free? dispatch forms)
            (Ok
              (ast.ast-test-metadata-new
                (owned_view.compiler-owned-reference-shared-view ignore-reason)
                slow
                timeout-ms
                (string.copy should-fail))
              forms)
            (Err
              (parse-kind-message
                (MalformedForm)
                "parse: test metadata must appear before body expressions")))))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: malformed test metadata or body"))]))

(define (parse-ast-test
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]
  [form-span : ast.AstSourceSpan]) : ResultAstDecl
  (match (reader.spanned-sexpr-view rest)
    [(List (slice (Sym name _) & _) _)
      (let
        [body-forms (reader.spanned-sexpr-drop rest 1)]
        (match (parse-ast-test-metadata-forms
          dispatch
          body-forms
          (& (No))
          false
          false
          false
          0
          "")
          [(Err message) (Err message)]
          [(Ok metadata parsed-body-forms)
            (match (reader.spanned-sexpr-view parsed-body-forms)
              [(List (slice) _)
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: test needs at least one expression"))]
              [_
                (let
                  [exprs
                    (try (parse-ast-expr-list dispatch pools parsed-body-forms))]
                  (Ok
                    (ast.ast-decl-test-metadata-id
                      (ci.intern-syntax-id-value name)
                      (parse-ast-test-body pools exprs)
                      metadata
                      form-span)))])]))]
    [(List (slice name & _) _)
      (parse-ast-error-span-note! dispatch (reader.spanned-sexpr-span name))
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: test name must be a symbol; write `(test my-test ...)`"))]
    [_ (Err (parse-kind-message (MalformedForm) "parse: malformed test"))]))

(define (parse-ast-removed-declaration-message) : String
  "parse: comptime-decl and comptime-decls are removed; use defmacro with Module or Decls return type instead")

(define (parse-ast-removed-declaration-name?
  [dispatch : sym_i64_env.SymI64Env]
  [name : i64]) : bool
  ;; Preserve the shared diagnostic for the retired prefix family
  ;; comptime-decl/comptime-decls without interning more accepted syntax.
  ;; Structural AST identities are intentionally valid unknown call heads, but
  ;; they are not source-pool indexes and cannot match this textual family.
  (if (or (< name 0) (>= name (ci.intern-capacity)))
    false
    (let
      [text : String (compiler-parse-dispatch-name-text dispatch name)]
      [n : i64 (string.string-length text)]
      (and
        (or (= n 13) (= n 14))
        (= (string.string-ref text 0) 'c')
        (= (string.string-ref text 1) 'o')
        (= (string.string-ref text 2) 'm')
        (= (string.string-ref text 3) 'p')
        (= (string.string-ref text 4) 't')
        (= (string.string-ref text 5) 'i')
        (= (string.string-ref text 6) 'm')
        (= (string.string-ref text 7) 'e')
        (= (string.string-ref text 8) '-')
        (= (string.string-ref text 9) 'd')
        (= (string.string-ref text 10) 'e')
        (= (string.string-ref text 11) 'c')
        (= (string.string-ref text 12) 'l')
        (if (= n 14)
          (= (string.string-ref text 13) 's')
          true)))))

(define (parse-ast-unsafe-decl
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [rest : reader.SpannedSexpr]) : ResultAstDecl
  (match (reader.spanned-sexpr-view rest)
    [(List (slice inner) _)
      (let
        [decl (try (parse-ast-decl dispatch pools inner))]
        (match (& decl)
          [(or (DefFn _ _ _ _ _ _) (Extern _ _ _ _ _))
            (Ok (ast.ast-decl-unsafe decl))]
          [_
            (Err
              (parse-kind-message
                (MalformedForm)
                "parse: unsafe declaration accepts only function define or extern"))]))]
    [_
      (Err
        (parse-kind-message
          (MalformedForm)
          "parse: unsafe declaration expects exactly one declaration"))]))

(define (parse-ast-module-macro-call
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [form : reader.SpannedSexpr]) : ResultAstDecl
  (let
    [call-expr (try (parse-ast-expr-with-pools dispatch pools form))]
    (match (ast.ast-expr-unspan-with-pools
      pools
      (& (ast.ast-node-pool-context-expr-get pools call-expr)))
      [(Call _ _)
        (parse-ast-import-spec
          (MacroDecls call-expr No)
          ""
          No
          No
          (ast-source-span-from-source-span (reader.spanned-sexpr-span form)))]
      [_
        (Err (parse-kind-message (MalformedForm) "parse: expected declaration"))])))

(define (parse-ast-decl
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]) : ResultAstDecl
  (let
    [result : ResultAstDecl
      (match (reader.spanned-sexpr-view s)
        [(List (slice (Sym head _) & _) _)
          (let
            [rest (reader.spanned-sexpr-drop s 1)]
            [tag : i64
              (compiler-parse-dispatch-tag
                dispatch
                (ci.intern-syntax-id-value head))]
            (cond
              [(= tag (compiler-parse-tag-decl-define))
                (parse-ast-define dispatch pools rest)]
              [(= tag (compiler-parse-tag-decl-extern))
                (parse-ast-extern dispatch pools rest)]
              [(= tag (compiler-parse-tag-decl-defenum))
                (parse-ast-defenum dispatch pools rest)]
              [(= tag (compiler-parse-tag-decl-defstruct))
                (parse-ast-defstruct dispatch pools rest)]
              [(= tag (compiler-parse-tag-decl-defdispatch))
                (parse-ast-defdispatch dispatch rest)]
              [(= tag (compiler-parse-tag-decl-defmacro))
                (parse-ast-defmacro dispatch pools rest)]
              [(= tag (compiler-parse-tag-decl-import))
                (parse-ast-import
                  dispatch
                  pools
                  rest
                  (ast-source-span-from-source-span
                    (reader.spanned-sexpr-span s)))]
              [(= tag (compiler-parse-tag-decl-include-str))
                (parse-ast-include-str dispatch rest)]
              [(= tag (compiler-parse-tag-decl-include-str-comptime))
                (parse-ast-include-str-comptime dispatch rest)]
              [(= tag (compiler-parse-tag-decl-include-str-lzss))
                (parse-ast-include-str-lzss dispatch rest)]
              [(= tag (compiler-parse-tag-decl-removed-compressed-include))
                (Err (compiler-parse-removed-compressed-include-message))]
              [(= tag (compiler-parse-tag-decl-include-bin))
                (parse-ast-include-bin dispatch rest)]
              [(= tag (compiler-parse-tag-decl-module))
                (parse-ast-module dispatch pools rest)]
              [(parse-ast-removed-declaration-name?
                  dispatch
                  (ci.intern-syntax-id-value head))
                (Err (parse-ast-removed-declaration-message))]
              [(= tag (compiler-parse-tag-expr-unsafe))
                (parse-ast-unsafe-decl dispatch pools rest)]
              [(= tag (compiler-parse-tag-decl-test))
                (parse-ast-test
                  dispatch
                  pools
                  rest
                  (ast-source-span-from-source-span
                    (reader.spanned-sexpr-span s)))]
              [(compiler-parse-policy-form? (ci.intern-syntax-id-value head))
                (Err (compiler-parse-abstraction-policy-message))]
              [else (parse-ast-module-macro-call dispatch pools s)]))]
        [_
          (Err
            (parse-kind-message (MalformedForm) "parse: malformed declaration"))])]
    (parse-ast-error-span-note-decl dispatch s result)))

(define (parse-ast-decl-maybe-with-pools
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [s : reader.SpannedSexpr]) : ResultAstMaybeDecl
  (let
    [result : ResultAstMaybeDecl
      (match (reader.spanned-sexpr-view s)
        [(List (slice (Sym head _) & rest) _)
          (if (=
            (ci.intern-syntax-id-value head)
            (cbi.compiler-builtin-ctfe "cfg"))
            (match rest
              [(slice pred decl-form)
                (match (compiler-cfg-eval dispatch pred)
                  [(Ok enabled)
                    (if enabled
                      (parse-ast-decl-maybe-with-pools dispatch pools decl-form)
                      (NoDecl))]
                  [(Err message) (Err message)])]
              [_
                (Err
                  (parse-kind-message
                    (MalformedForm)
                    "parse: cfg declaration expects predicate and declaration"))])
            (match (parse-ast-decl dispatch pools s)
              [(Ok decl) (SomeDecl decl)]
              [(Err message) (Err message)]))]
        [(List (slice _ & _) _)
          (match (parse-ast-decl dispatch pools s)
            [(Ok decl) (SomeDecl decl)]
            [(Err message) (Err message)])]
        [_
          (Err
            (parse-kind-message (MalformedForm) "parse: malformed declaration"))])]
    (parse-ast-error-span-note-maybe-decl dispatch s result)))

(define (parse-ast-decl-maybe
  [dispatch : sym_i64_env.SymI64Env]
  [s : reader.SpannedSexpr]) : ResultAstMaybeDecl
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [result : ResultAstMaybeDecl
      (parse-ast-decl-maybe-with-pools dispatch pools s)]
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    (match result
      [(NoDecl) NoDecl]
      [(SomeDecl decl) (SomeDecl decl)]
      [(Decls decls) (Decls decls)]
      [(Err message) (Err (cdiag.compiler-diagnostic-untagged-message message))])))

(define (parse-ast-decl-vec-fallback) : ast.AstDecl
  (Module cbi.compiler-builtin-id-fix-lt_parse_ast_decl_vec_fallback_gt))

(define (parse-ast-decl-vec-with-capacity [capacity : i64] [control : i64]) : ParseAstDeclVec
  (let
    [cap : i64
      (if (< capacity 1)
        1
        capacity)]
    (ParseAstDeclVec
      (__tl_make-array ast.AstDecl cap)
      (__tl_make-array ast.AstSourceSpan cap)
      (parse-semantic-origin-vec-with-capacity (* cap 8))
      (compiler-parse-origin-storage control)
      0)))

(define (parse-ast-decl-vec-new [dispatch : sym_i64_env.SymI64Env]) : ParseAstDeclVec
  (parse-ast-decl-vec-with-capacity
    16
    (compiler-parse-control-from-cfg dispatch)))

(define (parse-ast-decl-vec-len [v : (& v ParseAstDeclVec)]) : i64
  v.len)

(define (parse-ast-decl-vec-get
  [v : (& v ParseAstDeclVec)]
  [index : i64]
  [fallback : ast.AstDecl]) : ast.AstDecl
  (if (and (>= index 0) (< index (parse-ast-decl-vec-len v)))
    (owned_view.compiler-owned-element-view (& v.slots) index)
    fallback))

(define (parse-ast-decl-vec-copy-range
  [dst : (&mut dst (__tl_dyn-array ast.AstDecl))]
  [src : (& src (__tl_dyn-array ast.AstDecl))]
  [index : i64]
  [count : i64]) : unit
  (unless
    (>= index count)
    (set!
      (array-ref dst index)
      (owned_view.compiler-owned-element-view src index))
    (parse-ast-decl-vec-copy-range dst src (+ index 1) count)))

(define (parse-ast-decl-vec-span-copy-range
  [dst : (&mut dst (__tl_dyn-array ast.AstSourceSpan))]
  [src : (& src (__tl_dyn-array ast.AstSourceSpan))]
  [index : i64]
  [count : i64]) : unit
  (unless
    (>= index count)
    (set! (array-ref dst index) (array-ref src index))
    (parse-ast-decl-vec-span-copy-range dst src (+ index 1) count)))

(define (parse-ast-decl-vec-grow [v : (&mut v ParseAstDeclVec)]) : unit
  (let
    [n : i64 v.len]
    [old-cap : i64 (array-length v.slots)]
    [new-cap : i64
      (if (< old-cap 1)
        1
        (* old-cap 2))]
    [bigger : (__tl_dyn-array ast.AstDecl)
      (__tl_make-array ast.AstDecl new-cap)]
    [bigger-spans : (__tl_dyn-array ast.AstSourceSpan)
      (__tl_make-array ast.AstSourceSpan new-cap)]
    (parse-ast-decl-vec-copy-range (&mut bigger) (& v.slots) 0 n)
    (parse-ast-decl-vec-span-copy-range (&mut bigger-spans) (& v.spans) 0 n)
    (set! v.slots bigger)
    (set! v.spans bigger-spans)))

(define (parse-ast-decl-vec-push-with-span
  [v : (&mut v ParseAstDeclVec)]
  [value : ast.AstDecl]
  [span : ast.AstSourceSpan]) : unit
  (if (< v.len (array-length v.slots))
    unit
    (parse-ast-decl-vec-grow v))
  (let
    [index : i64 v.len]
    (set! (array-ref v.slots index) value)
    (set! (array-ref v.spans index) span)
    (set! v.len (+ index 1))))

(define (parse-ast-decl-vec-push
  [v : (&mut v ParseAstDeclVec)]
  [value : (& ast.AstDecl)]) : unit
  (parse-ast-decl-vec-push-with-span
    v
    (owned_view.compiler-owned-reference-shared-view value)
    (ast.ast-decl-span-fallback)))

(define (parse-ast-decl-vec-push-list!
  [out : (&mut out ParseAstDeclVec)]
  [decls : (& ast.AstDeclList)]) : unit
  (match (ast.ast-decl-list-step decls)
    [(Nil) unit]
    [(Cons head rest)
      (parse-ast-decl-vec-push out (& head))
      (parse-ast-decl-vec-push-list! out (& rest))]))

(define (parse-ast-decl-vec-copy-to-list
  [items : (& items ParseAstDeclVec)]
  [index : i64]
  [out : (&mut out ast.AstDeclList)]) : unit
  (unless
    (>= index (parse-ast-decl-vec-len items))
    (ast.ast-decl-list-push
      out
      (parse-ast-decl-vec-get items index (parse-ast-decl-vec-fallback)))
    (parse-ast-decl-vec-copy-to-list items (+ index 1) out)))

(define (compiler-parse-decl-origin-needs-record? [decl : (& ast.AstDecl)]) : bool
  (match decl
    [(or (Def _ _ _ _) (DefFn _ _ _ _ _ _) (DefMacro _ _ _ _ _) (Test _ _ _ _))
      false]
    [(Unsafe inner-box)
      (compiler-parse-decl-origin-needs-record? (& (deref inner-box)))]
    [_ true]))

(define (compiler-parse-decl-origin-register-selected!
  [items : (& items ParseAstDeclVec)]
  [out : (& out ast.AstDeclList)]) : unit
  (for [index (iterator.range 0 (parse-ast-decl-vec-len items))]
    (if (compiler-parse-decl-origin-needs-record?
      (& (parse-ast-decl-vec-get items index (parse-ast-decl-vec-fallback))))
      (let
        [span : ast.AstSourceSpan (array-ref items.spans index)]
        (compiler-parse-decl-origin-register-maybe!
          out
          index
          (Some
            (ast.AstSourceSpan
              span.start-line
              span.start-col
              span.end-line
              span.end-col))))
      unit)))

(define (compiler-parse-semantic-origin-register-run!
  [storage : i64]
  [decls : (& decls ast.AstDeclList)]
  [slot : i64]
  [origins : (& origins ParseSemanticOriginVec)]
  [start : i64]
  [count : i64]) : unit
  (when
    (> count 0)
    (when
      (= (compiler-parse-origin-word storage 0) 0)
      (compiler-parse-origin-word-set! storage 0 (arena.tl_arena_make)))
    (let
      [occurrence-start : i64 (compiler-parse-origin-word storage 2)]
      (for [index (iterator.range 0 count)]
        (compiler-parse-origin-append!
          storage
          (& (array-ref origins.items (+ start index)))))
      (compiler-parse-origin-append-reference!
        storage
        (compiler-parse-decl-list-storage-key decls)
        (+ decls.offset slot)
        occurrence-start
        count))))

(define (compiler-parse-semantic-origin-register-selected!
  [items : (& items ParseAstDeclVec)]
  [out : (& out ast.AstDeclList)]) : unit
  (let
    [start : i64 0]
    [total : i64 items.semantic-origins.len]
    (while (< start total)
      (let
        [first : ParseSemanticOriginRecord
          (array-ref items.semantic-origins.items start)]
        [count : i64 1]
        (while (and
          (< (+ start count) total)
          (=
            (array-ref items.semantic-origins.items (+ start count)).decl-slot
            first.decl-slot))
          (+= count 1))
        (compiler-parse-semantic-origin-register-run!
          items.origin-storage
          out
          first.decl-slot
          (& items.semantic-origins)
          start
          count)
        (+= start count)))))

(define (parse-ast-decl-vec-to-list [items : (& items ParseAstDeclVec)]) : ast.AstDeclList
  (let
    [out : ast.AstDeclList
      (ast.ast-decl-list-with-capacity (parse-ast-decl-vec-len items))]
    (parse-ast-decl-vec-copy-to-list items 0 (&mut out))
    (compiler-parse-decl-origin-register-selected! items (& out))
    (compiler-parse-semantic-origin-register-selected! items (& out))
    out))

(define (parse-ast-decl-vec-to-pool-list
  [items : (& items ParseAstDeclVec)]
  [pools : ast.AstNodePoolContext]) : ast.AstDeclList
  (let
    [owner : i64 (ast.ast-node-pool-context-base-arena pools)]
    (if (= owner (arena.tl_arena_current))
      (parse-ast-decl-vec-to-list items)
      (let
        [out : ast.AstDeclList
          (in-arena
            (unsafe
              (arena.from-raw-handle owner))
            (ast.ast-persist-parsed-decls pools (& items.slots) items.len))]
        (compiler-parse-decl-origin-register-selected! items (& out))
        (compiler-parse-semantic-origin-register-selected! items (& out))
        out))))

;; Wrappers are declarations semantically, but declaration-shape errors belong
;; to the declaration inside them. Keep the innermost source form's bounds.
(define (compiler-parse-decl-origin-syntax-span
  [dispatch : sym_i64_env.SymI64Env]
  [form : reader.SpannedSexpr]) : ast.AstSourceSpan
  (let
    [fallback : ast.AstSourceSpan
      (ast-source-span-from-source-span (reader.spanned-sexpr-span form))]
    (match (reader.spanned-sexpr-view form)
      [(List (slice (Sym head _) & rest) _)
        (let
          [tag : i64
            (compiler-parse-dispatch-tag
              dispatch
              (ci.intern-syntax-id-value head))]
          (cond
            [(=
                (ci.intern-syntax-id-value head)
                (cbi.compiler-builtin-ctfe "cfg"))
              (match rest
                [(slice _ decl-form & _)
                  (compiler-parse-decl-origin-syntax-span dispatch decl-form)]
                [_ fallback])]
            [(= tag (compiler-parse-tag-expr-unsafe))
              (match rest
                [(slice inner & _)
                  (compiler-parse-decl-origin-syntax-span dispatch inner)]
                [_ fallback])]
            [else fallback]))]
      [_ fallback])))

(define (parse-ast-program-forms-into-vec
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [toks : (& (__tl_dyn-array token.SpannedToken))]
  [cur : (__tl_dyn-array i64)]
  [semantic-origins : (MutPtr ParseSemanticOriginVec)]
  [out : (&mut out ParseAstDeclVec)]) : ResultParseAstDeclVec
  (if (= (reader.peek-spanned-tag toks cur) (token.tag-end))
    (Ok)
    (let
      ;; The spanned tree for one top-level form is dead once its AstDecl is
      ;; built (the decl carries AST-pool ids + spans by value, no sp ids), so
      ;; truncate the spanned pool back to here before reading the next form.
      ;; Bounds the spanned pool to a single form so it never has to grow.
      [mark : i64 (reader.sp-node-pool-len)]
      [origin-mark : CompilerParseOriginCheckpoint
        (compiler-parse-origin-checkpoint out.origin-storage)]
      (match (reader.form-spanned-result toks (&mut cur))
        [(Ok form)
          (let
            [records-start : i64 (reader.sp-node-pool-len)]
            [semantic-start : i64 out.semantic-origins.len]
            (compiler-parse-semantic-origin-capture-begin!
              (ci.intern-compat-state-semantic-name-view
                (compiler-parse-dispatch-intern-state dispatch))
              semantic-origins
              out.len
              (compiler-parse-binding-origins-enabled dispatch))
            (match (parse-ast-decl-maybe-with-pools dispatch pools form)
              [(SomeDecl decl)
                (parse-ast-decl-vec-push-with-span
                  out
                  decl
                  (compiler-parse-decl-origin-syntax-span dispatch form))
                (compiler-parse-semantic-origin-capture-end!)
                (compiler-parse-member-records-compact!
                  out.origin-storage
                  mark
                  records-start)
                (parse-ast-program-forms-into-vec
                  dispatch
                  pools
                  toks
                  cur
                  semantic-origins
                  out)]
              [(Decls decls)
                (set! out.semantic-origins.len semantic-start)
                (compiler-parse-semantic-origin-capture-end!)
                (compiler-parse-member-records-compact!
                  out.origin-storage
                  mark
                  records-start)
                (parse-ast-decl-vec-push-list! out (& decls))
                (parse-ast-program-forms-into-vec
                  dispatch
                  pools
                  toks
                  cur
                  semantic-origins
                  out)]
              [(NoDecl)
                (compiler-parse-origin-rollback! out.origin-storage origin-mark)
                (set! out.semantic-origins.len semantic-start)
                (compiler-parse-semantic-origin-capture-end!)
                (compiler-parse-member-records-compact!
                  out.origin-storage
                  mark
                  records-start)
                (parse-ast-program-forms-into-vec
                  dispatch
                  pools
                  toks
                  cur
                  semantic-origins
                  out)]
              [(Err message)
                (set! out.semantic-origins.len semantic-start)
                (compiler-parse-semantic-origin-capture-end!)
                (compiler-parse-origin-rollback! out.origin-storage origin-mark)
                (reader.sp-node-pool-truncate! mark)
                (Err message)]))]
        [(Err err)
          (compiler-parse-origin-rollback! out.origin-storage origin-mark)
          (reader.sp-node-pool-truncate! mark)
          (Err (token.source-error-message err))]))))

(define (parse-ast-program-forms
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [toks : (& (__tl_dyn-array token.SpannedToken))]
  [cur : (& (__tl_dyn-array i64))]) : ResultAstDeclList
  (let
    [out : ParseAstDeclVec (parse-ast-decl-vec-new dispatch)]
    [origin-mark : CompilerParseOriginCheckpoint
      (compiler-parse-origin-checkpoint out.origin-storage)]
    [result : ResultParseAstDeclVec
      (parse-ast-program-forms-into-vec
        dispatch
        pools
        toks
        (owned_view.compiler-owned-reference-shared-view cur)
        (unsafe
          (ptr-addr-of out.semantic-origins))
        (&mut out))]
    (match result
      [(Ok) (Ok (parse-ast-decl-vec-to-list (& out)))]
      [(Err error)
        (compiler-parse-origin-rollback! out.origin-storage origin-mark)
        (Err error)])))

(define (parse-ast-program-dispatch-with-cfg [cfgs : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (compiler-parse-dispatch-env-from-cfg cfgs))

(define (parse-ast-program-with-cfg-and-pools
  [toks : (& (__tl_dyn-array token.SpannedToken))]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultAstProgram
  (compiler-parse-semantic-origin-capture-end!)
  (let
    [cur : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [base-dispatch : sym_i64_env.SymI64Env
      (parse-ast-program-dispatch-with-cfg cfgs)]
    [base-control : i64
      (compiler-parse-env-marker-value
        base-dispatch
        compiler-parse-state-marker-id)]
    [invocation : CompilerParseInvocationFrame
      (CompilerParseInvocationFrame 0 0 0 0 0 0 Current)]
    [invocation-address : i64
      (cast
        (unsafe
          (ptr->int (ptr-cast (ptr-addr-of invocation) : (Ptr u8))))
        : i64)]
    [dispatch-with-invocation : sym_i64_env.SymI64Env
      (sym_i64_env.sym-i64-bind-id
        base-dispatch
        compiler-parse-invocation-marker-id
        invocation-address)]
    [dispatch : sym_i64_env.SymI64Env
      (sym_i64_env.sym-i64-bind-id
        dispatch-with-invocation
        compiler-parse-invocation-control-marker-id
        base-control)]
    (set! (array-ref cur 0) 0)
    (compiler-parse-raw-i64-set!
      invocation-address
      compiler-parse-invocation-control-slot
      base-control)
    (match (parse-ast-program-forms dispatch pools toks (& cur))
      [(Ok decls) (Ok (ast.ast-program decls))]
      [(Err message) (Err (cdiag.compiler-diagnostic-untagged-message message))])))

(define (parse-ast-source [src : (& str)]) : ResultAstProgram
  (parse-ast-source-with-cfg src (compiler-cfg-empty)))

(define (parse-ast-source-with-cfg-and-pools
  [src : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultAstProgram
  (compiler-parse-source-builtins-prepare!)
  (match (compiler-parse-spanned-result-with-cfg src cfgs)
    [(Ok toks) (parse-ast-program-with-cfg-and-pools (& toks) cfgs pools)]
    [(Err err) (Err (token.source-error-message err))]))

(define (parse-ast-source-with-cfg
  [src : (& str)]
  [cfgs : sym_i64_env.SymI64Env]) : ResultAstProgram
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [result : ResultAstProgram
      (parse-ast-source-with-cfg-and-pools src cfgs pools)]
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    result))

(define (parse-ast-repl-module-macro-call-decl? [decl : (& ast.AstDecl)]) : bool
  (match decl
    [(Import decl-meta (Spec (MacroDecls _ _) path (No) (No) _))
      (string.eq path "")]
    [_ false]))

(define (parse-ast-repl-error [span : token.SourceSpan] [message : String]) : ResultAstReplItem
  (Err
    (box
      (parse-ast-canonical-diagnostic
        (& (cdiag.compiler-diagnostic-from-span "" span message))))))

(define (parse-ast-repl-source-error [err : (& token.SourceError)]) : ResultAstReplItem
  (Err
    (box
      (parse-ast-canonical-diagnostic
        (&
          (cdiag.compiler-diagnostic-from-source-error
            ""
            (owned_view.compiler-owned-reference-shared-view err)))))))

;; The REPL dispatch carries no invocation frame to record the failing subform,
;; so an expression error is located at the input form.
(define (parse-ast-repl-expr-item
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [form : reader.SpannedSexpr]) : ResultAstReplItem
  (match (parse-ast-expr-with-pools dispatch pools form)
    [(Ok expr) (Ok (AstReplExpr expr))]
    [(Err message)
      (parse-ast-repl-error (reader.spanned-sexpr-span form) message)]))

(define (parse-ast-repl-source-with-pools
  [src : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultAstReplItem
  (cbi.compiler-builtin-initialize-for-parse!)
  (let
    [mark : i64 (reader.sp-node-pool-len)]
    (match (lexer.spanned-result src)
      [(Ok toks)
        (let
          [cur : (__tl_dyn-array i64) (__tl_make-array i64 1)]
          [dispatch : sym_i64_env.SymI64Env
            (parse-ast-program-dispatch-with-cfg cfgs)]
          (set! (array-ref cur 0) 0)
          (if (= (reader.peek-spanned-tag (& toks) (& cur)) (token.tag-end))
            (begin
              (reader.sp-node-pool-truncate! mark)
              (parse-ast-repl-error
                (token.SourceSpan 1 1 1 1)
                "parse: expected REPL input"))
            (match (reader.form-spanned-result (& toks) (&mut cur))
              [(Ok form)
                (let
                  [records-start : i64 (reader.sp-node-pool-len)]
                  (if (= (reader.peek-spanned-tag toks cur) (token.tag-end))
                    (match (parse-ast-decl dispatch pools form)
                      [(Ok decl)
                        (let
                          [result : ResultAstReplItem
                            (if (parse-ast-repl-module-macro-call-decl?
                              (& decl))
                              (parse-ast-repl-expr-item dispatch pools form)
                              (Ok (AstReplDecl decl)))]
                          (compiler-parse-member-records-compact!
                            (compiler-parse-origin-storage
                              (compiler-parse-control-from-cfg dispatch))
                            mark
                            records-start)
                          result)]
                      [(Err _)
                        (reader.sp-node-pool-truncate! records-start)
                        (let
                          [result : ResultAstReplItem
                            (parse-ast-repl-expr-item dispatch pools form)]
                          (reader.sp-node-pool-truncate! mark)
                          result)])
                    (begin
                      (reader.sp-node-pool-truncate! mark)
                      (parse-ast-repl-error
                        (token.spanned-token-span
                          (& (array-ref toks (array-ref cur 0))))
                        "parse: trailing tokens after REPL input"))))]
              [(Err err)
                (reader.sp-node-pool-truncate! mark)
                (parse-ast-repl-source-error (& err))])))]
      [(Err err)
        (reader.sp-node-pool-truncate! mark)
        (parse-ast-repl-source-error (& err))])))

(define (parse-ast-repl-source [src : (& str)] [cfgs : sym_i64_env.SymI64Env]) : ResultAstReplItem
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [result : ResultAstReplItem
      (parse-ast-repl-source-with-pools src cfgs pools)]
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    result))

;; Every parse error becomes a diagnostic through here. A tagged message or a
;; lexer or reader error already gave the diagnostic its kind's code.
(define (parse-ast-canonical-diagnostic [diag : (& cdiag.CompilerDiagnostic)]) : cdiag.CompilerDiagnostic
  (let
    [code : String
      (match (cdiag.compiler-diagnostic-code diag)
        [(CompilerDiagnosticSomeString tagged) tagged]
        [CompilerDiagnosticNoString
          (cdiag.compiler-diagnostic-code-for-parse-kind (UnclassifiedParse))])]
    [canonical : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-category
        (& (cdiag.compiler-diagnostic-with-code diag code))
        "parse")]
    (if (parse-ast-if-message? (cdiag.compiler-diagnostic-message canonical))
      (parse-ast-if-diagnostic-notes (& canonical))
      canonical)))

(define (parse-ast-recovery-prefix-tag? [tag : i64]) : bool
  (or
    (= tag (token.tag-quote))
    (= tag (token.tag-backtick))
    (= tag (token.tag-comma))
    (= tag (token.tag-comma-at))))

;; A declaration-shape error has already consumed one balanced top-level form,
;; so its cursor is a safe boundary. Reader errors are different: unexpected
;; and mismatched delimiters leave the failing token under the cursor. Rescan
;; the failed form from its original token, treating either closing delimiter
;; as ending one nesting level. This deliberately recovers only when the raw
;; token depth returns to zero; an unterminated form consumes the rest of the
;; file. Top-level quote prefixes belong to the following datum and therefore
;; cannot become false one-token boundaries.
(define (parse-ast-recover-top-level-cursor!
  [toks : (& toks (__tl_dyn-array token.SpannedToken))]
  [cur : (&mut cur (__tl_dyn-array i64))]
  [form-start : i64]) : unit
  (let
    [scan : i64 form-start]
    [depth : i64 0]
    [done : bool false]
    (while (not done)
      (let
        [tag : i64
          (token.tag-ref
            (token.spanned-token-token-ref (& (array-ref toks scan))))]
        (cond
          [(= tag (token.tag-end))
            (set! (array-ref cur 0) scan)
            (set! done true)]
          [(or (= tag (token.tag-lparen)) (= tag (token.tag-lbracket)))
            (+= depth 1)
            (+= scan 1)]
          [(or (= tag (token.tag-rparen)) (= tag (token.tag-rbracket)))
            (+= scan 1)
            (if (> depth 0)
              (-= depth 1)
              unit)
            (when (= depth 0) (set! (array-ref cur 0) scan) (set! done true))]
          [(and (= depth 0) (parse-ast-recovery-prefix-tag? tag)) (+= scan 1)]
          [else
            (+= scan 1)
            (when (= depth 0) (set! (array-ref cur 0) scan) (set! done true))])))))

(define (parse-ast-program-forms-recovery-into-vec
  [path : String]
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [toks : (& (__tl_dyn-array token.SpannedToken))]
  [cur : (__tl_dyn-array i64)]
  [limit : i64]
  [semantic-origins : (MutPtr ParseSemanticOriginVec)]
  [out : (&mut out ParseAstDeclVec)]
  [diagnostics : (&mut diagnostics cdiag.CompilerDiagnosticList)]) : bool
  (when
    (= (reader.peek-spanned-tag toks (& cur)) (token.tag-end))
    (return false))
  (if (= diagnostics.len limit)
    true
    (let
      [mark : i64 (reader.sp-node-pool-len)]
      [origin-mark : CompilerParseOriginCheckpoint
        (compiler-parse-origin-checkpoint out.origin-storage)]
      [form-start : i64 (reader.cur-pos (& cur))]
      (match (reader.form-spanned-result toks (&mut cur))
        [(Ok spanned-form)
          (let
            [records-start : i64 (reader.sp-node-pool-len)]
            [semantic-start : i64 out.semantic-origins.len]
            (parse-ast-error-span-clear! dispatch)
            (compiler-parse-semantic-origin-capture-begin!
              (ci.intern-compat-state-semantic-name-view
                (compiler-parse-dispatch-intern-state dispatch))
              semantic-origins
              out.len
              (compiler-parse-binding-origins-enabled dispatch))
            (match (parse-ast-decl-maybe-with-pools dispatch pools spanned-form)
              [(SomeDecl decl)
                (parse-ast-decl-vec-push-with-span
                  out
                  decl
                  (compiler-parse-decl-origin-syntax-span dispatch spanned-form))
                (compiler-parse-semantic-origin-capture-end!)
                (compiler-parse-member-records-compact!
                  out.origin-storage
                  mark
                  records-start)
                (parse-ast-program-forms-recovery-into-vec
                  path
                  dispatch
                  pools
                  toks
                  cur
                  limit
                  semantic-origins
                  out
                  diagnostics)]
              [(Decls decls)
                (set! out.semantic-origins.len semantic-start)
                (compiler-parse-semantic-origin-capture-end!)
                (compiler-parse-member-records-compact!
                  out.origin-storage
                  mark
                  records-start)
                (parse-ast-decl-vec-push-list! out (& decls))
                (parse-ast-program-forms-recovery-into-vec
                  path
                  dispatch
                  pools
                  toks
                  cur
                  limit
                  semantic-origins
                  out
                  diagnostics)]
              [(NoDecl)
                (compiler-parse-origin-rollback! out.origin-storage origin-mark)
                (set! out.semantic-origins.len semantic-start)
                (compiler-parse-semantic-origin-capture-end!)
                (compiler-parse-member-records-compact!
                  out.origin-storage
                  mark
                  records-start)
                (parse-ast-program-forms-recovery-into-vec
                  path
                  dispatch
                  pools
                  toks
                  cur
                  limit
                  semantic-origins
                  out
                  diagnostics)]
              [(Err message)
                (let
                  [diag : cdiag.CompilerDiagnostic
                    (parse-ast-canonical-diagnostic
                      (&
                        (cdiag.compiler-diagnostic-from-span
                          (compiler-parse-place-shared-view path)
                          (parse-ast-error-span-current
                            dispatch
                            (reader.spanned-sexpr-span spanned-form))
                          message)))]
                  (set! out.semantic-origins.len semantic-start)
                  (compiler-parse-semantic-origin-capture-end!)
                  (compiler-parse-origin-rollback!
                    out.origin-storage
                    origin-mark)
                  (reader.sp-node-pool-truncate! mark)
                  (cdiag.compiler-diagnostic-list-push! diagnostics diag)
                  (parse-ast-program-forms-recovery-into-vec
                    path
                    dispatch
                    pools
                    toks
                    cur
                    limit
                    semantic-origins
                    out
                    diagnostics))]))]
        [(Err err)
          (let
            [diag : cdiag.CompilerDiagnostic
              (parse-ast-canonical-diagnostic
                (&
                  (cdiag.compiler-diagnostic-from-source-error
                    (compiler-parse-place-shared-view path)
                    err)))]
            (compiler-parse-origin-rollback! out.origin-storage origin-mark)
            (reader.sp-node-pool-truncate! mark)
            (parse-ast-recover-top-level-cursor! toks (&mut cur) form-start)
            (cdiag.compiler-diagnostic-list-push! diagnostics diag)
            (parse-ast-program-forms-recovery-into-vec
              path
              dispatch
              pools
              toks
              cur
              limit
              semantic-origins
              out
              diagnostics))]))))

(define (parse-ast-program-recovery-diagnostic-with-cfg-and-pools
  [path : String]
  [toks : (& (__tl_dyn-array token.SpannedToken))]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [limit : i64])
  (:cold) : ResultAstProgramRecovery
  (let
    [cur : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [base-dispatch : sym_i64_env.SymI64Env
      (parse-ast-program-dispatch-with-cfg cfgs)]
    [base-control : i64
      (compiler-parse-env-marker-value
        base-dispatch
        compiler-parse-state-marker-id)]
    [invocation : CompilerParseInvocationFrame
      (CompilerParseInvocationFrame 0 0 0 0 0 0 Current)]
    [invocation-address : i64
      (cast
        (unsafe
          (ptr->int (ptr-cast (ptr-addr-of invocation) : (Ptr u8))))
        : i64)]
    [dispatch-with-invocation : sym_i64_env.SymI64Env
      (sym_i64_env.sym-i64-bind-id
        base-dispatch
        compiler-parse-invocation-marker-id
        invocation-address)]
    [dispatch : sym_i64_env.SymI64Env
      (sym_i64_env.sym-i64-bind-id
        dispatch-with-invocation
        compiler-parse-invocation-control-marker-id
        base-control)]
    [out : ParseAstDeclVec (parse-ast-decl-vec-new dispatch)]
    (set! (array-ref cur 0) 0)
    (compiler-parse-raw-i64-set!
      invocation-address
      compiler-parse-invocation-control-slot
      base-control)
    (let
      [diagnostics : cdiag.CompilerDiagnosticList
        (cdiag.compiler-diagnostic-list-empty)]
      [truncated : bool
        (parse-ast-program-forms-recovery-into-vec
          path
          dispatch
          pools
          toks
          cur
          limit
          (unsafe
            (ptr-addr-of out.semantic-origins))
          (&mut out)
          (&mut diagnostics))]
      (when
        (= diagnostics.len limit)
        (when
          truncated
          (cdiag.compiler-diagnostic-list-push!
            (&mut diagnostics)
            (cdiag.compiler-diagnostic-parse-budget-summary limit)))
        (return (Fatal (box diagnostics))))
      (Parsed
        (ast.ast-program (parse-ast-decl-vec-to-list (& out)))
        (box diagnostics)))))

(define (parse-ast-source-recovery-diagnostic-with-cfg-and-pools
  [path : String]
  [src : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [limit : i64]) : ResultAstProgramRecovery
  (compiler-parse-source-builtins-prepare!)
  (match (compiler-parse-spanned-result-with-cfg src cfgs)
    [(Ok toks)
      (parse-ast-program-recovery-diagnostic-with-cfg-and-pools
        path
        (& toks)
        cfgs
        pools
        limit)]
    [(Err err)
      (Fatal
        (box
          (cdiag.compiler-diagnostic-list-single
            (parse-ast-canonical-diagnostic
              (& (cdiag.compiler-diagnostic-from-source-error path err))))))]))

(define (parse-ast-source-recovery-diagnostic
  [path : String]
  [src : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [limit : i64])
  (:cold) : ResultAstProgramRecovery
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [result : ResultAstProgramRecovery
      (parse-ast-source-recovery-diagnostic-with-cfg-and-pools
        path
        src
        cfgs
        pools
        limit)]
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    result))

;; Semantic queries use complete recovery until they have their own budget.
(define parse-recovery-unlimited : i64
  -1)

(define (parse-ast-source-recovery-diagnostic-with-cfg
  [path : String]
  [src : (& str)]
  [cfgs : sym_i64_env.SymI64Env])
  (:cold) : ResultAstProgramRecovery
  (parse-ast-source-recovery-diagnostic path src cfgs parse-recovery-unlimited))

(define (parse-ast-program-forms-diagnostic-into-vec
  [path : String]
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [toks : (& (__tl_dyn-array token.SpannedToken))]
  [cur : (__tl_dyn-array i64)]
  [semantic-origins : (MutPtr ParseSemanticOriginVec)]
  [out : (&mut out ParseAstDeclVec)]) : ResultParseAstDeclVecDiagnostic
  (if (= (reader.peek-spanned-tag toks (& cur)) (token.tag-end))
    (Ok)
    (let
      ;; Bound the spanned pool to a single top-level form (see
      ;; parse-ast-program-forms): the decl carries no sp ids, so truncate back
      ;; before reading the next form.
      [mark : i64 (reader.sp-node-pool-len)]
      [origin-mark : CompilerParseOriginCheckpoint
        (compiler-parse-origin-checkpoint out.origin-storage)]
      (match (reader.form-spanned-result toks (&mut cur))
        [(Ok spanned-form)
          (let
            [records-start : i64 (reader.sp-node-pool-len)]
            [semantic-start : i64 out.semantic-origins.len]
            (parse-ast-error-span-clear! dispatch)
            (compiler-parse-semantic-origin-capture-begin!
              (ci.intern-compat-state-semantic-name-view
                (compiler-parse-dispatch-intern-state dispatch))
              semantic-origins
              out.len
              (compiler-parse-binding-origins-enabled dispatch))
            (match (parse-ast-decl-maybe-with-pools dispatch pools spanned-form)
              [(SomeDecl decl)
                (parse-ast-decl-vec-push-with-span
                  out
                  decl
                  (compiler-parse-decl-origin-syntax-span dispatch spanned-form))
                (compiler-parse-semantic-origin-capture-end!)
                (compiler-parse-member-records-compact!
                  out.origin-storage
                  mark
                  records-start)
                (parse-ast-program-forms-diagnostic-into-vec
                  path
                  dispatch
                  pools
                  toks
                  cur
                  semantic-origins
                  out)]
              [(Decls decls)
                (set! out.semantic-origins.len semantic-start)
                (compiler-parse-semantic-origin-capture-end!)
                (compiler-parse-member-records-compact!
                  out.origin-storage
                  mark
                  records-start)
                (parse-ast-decl-vec-push-list! out (& decls))
                (parse-ast-program-forms-diagnostic-into-vec
                  path
                  dispatch
                  pools
                  toks
                  cur
                  semantic-origins
                  out)]
              [(NoDecl)
                (compiler-parse-origin-rollback! out.origin-storage origin-mark)
                (set! out.semantic-origins.len semantic-start)
                (compiler-parse-semantic-origin-capture-end!)
                (compiler-parse-member-records-compact!
                  out.origin-storage
                  mark
                  records-start)
                (parse-ast-program-forms-diagnostic-into-vec
                  path
                  dispatch
                  pools
                  toks
                  cur
                  semantic-origins
                  out)]
              [(Err message)
                (set! out.semantic-origins.len semantic-start)
                (compiler-parse-semantic-origin-capture-end!)
                (compiler-parse-origin-rollback! out.origin-storage origin-mark)
                (reader.sp-node-pool-truncate! mark)
                (Err
                  (box
                    (parse-ast-canonical-diagnostic
                      (&
                        (cdiag.compiler-diagnostic-from-span
                          path
                          (parse-ast-error-span-current
                            dispatch
                            (reader.spanned-sexpr-span spanned-form))
                          message)))))]))]
        [(Err err)
          (compiler-parse-origin-rollback! out.origin-storage origin-mark)
          (reader.sp-node-pool-truncate! mark)
          (Err
            (box
              (parse-ast-canonical-diagnostic
                (& (cdiag.compiler-diagnostic-from-source-error path err)))))]))))

(define (parse-ast-program-forms-diagnostic
  [path : String]
  [dispatch : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [toks : (& (__tl_dyn-array token.SpannedToken))]
  [cur : (& (__tl_dyn-array i64))]
  [modules : (& modules ParseModuleLists)]) : ResultAstDeclListDiagnostic
  (let
    [out : ParseAstDeclVec (parse-ast-decl-vec-new dispatch)]
    [start : i64 (ast.ast-node-pool-context-expr-len pools)]
    [type-start : i64 (ast.ast-node-pool-context-type-len pools)]
    [origin-mark : CompilerParseOriginCheckpoint
      (compiler-parse-origin-checkpoint out.origin-storage)]
    [previous : i64
      (match modules
        [(Pending _)
          (ast.ast-parsed-type-payload-arena-swap!
            (& pools)
            (arena.tl_arena_current))]
        [(Current) -1])]
    [result : ResultParseAstDeclVecDiagnostic
      (parse-ast-program-forms-diagnostic-into-vec
        path
        dispatch
        pools
        toks
        (owned_view.compiler-owned-reference-shared-view cur)
        (unsafe
          (ptr-addr-of out.semantic-origins))
        (&mut out))]
    (match modules
      [(Pending _)
        (ast.ast-parsed-type-payload-arena-swap! (& pools) previous)
        unit]
      [(Current) unit])
    (match result
      [(Ok)
        (match modules
          [(Pending cell)
            (let
              [pending (& (array-ref cell 0))]
              (for [i (iterator.range 0 pending.len)]
                (let
                  [entry (& (array-ref pending.slots i))]
                  (unsafe
                    (ptr-write!
                      entry.body
                      (parse-ast-decl-vec-to-pool-list (& entry.items) pools)))))
              (in-arena
                (unsafe
                  (arena.from-raw-handle
                    (ast.ast-node-pool-context-base-arena pools)))
                (ast.ast-persist-parsed-type-payloads! pools type-start)
                (ast.ast-persist-parsed-expr-payloads! pools start)))]
          [(Current) unit])
        (Ok (parse-ast-decl-vec-to-pool-list (& out) pools))]
      [(Err error)
        (ast.ast-node-pool-context-reset-to! pools start type-start)
        (compiler-parse-origin-rollback! out.origin-storage origin-mark)
        (Err error)])))

(define (parse-ast-program-diagnostic-with-cfg-and-pools
  [path : String]
  [toks : (& (__tl_dyn-array token.SpannedToken))]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultAstProgramDiagnostic
  (let
    [cur : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [base-dispatch : sym_i64_env.SymI64Env
      (parse-ast-program-dispatch-with-cfg cfgs)]
    [base-control : i64
      (compiler-parse-env-marker-value
        base-dispatch
        compiler-parse-state-marker-id)]
    [modules : ParseModuleLists
      (if (=
        (arena.tl_arena_current)
        (ast.ast-node-pool-context-base-arena pools))
        Current
        (let
          [cell : (__tl_dyn-array pending_modules.Vec)
            (__tl_make-array pending_modules.Vec 1)]
          (set! (array-ref cell 0) (pending_modules.with-capacity 1))
          (Pending cell)))]
    [invocation : CompilerParseInvocationFrame
      (CompilerParseInvocationFrame 0 0 0 0 0 0 modules)]
    [invocation-address : i64
      (cast
        (unsafe
          (ptr->int (ptr-cast (ptr-addr-of invocation) : (Ptr u8))))
        : i64)]
    [dispatch-with-invocation : sym_i64_env.SymI64Env
      (sym_i64_env.sym-i64-bind-id
        base-dispatch
        compiler-parse-invocation-marker-id
        invocation-address)]
    [dispatch : sym_i64_env.SymI64Env
      (sym_i64_env.sym-i64-bind-id
        dispatch-with-invocation
        compiler-parse-invocation-control-marker-id
        base-control)]
    (set! (array-ref cur 0) 0)
    (compiler-parse-raw-i64-set!
      invocation-address
      compiler-parse-invocation-control-slot
      base-control)
    (let
      [decls
        (try
          (parse-ast-program-forms-diagnostic
            path
            dispatch
            pools
            toks
            (& cur)
            (& invocation.modules)))]
      (Ok
        (in-arena
          (unsafe
            (arena.from-raw-handle (ast.ast-node-pool-context-base-arena pools)))
          (ast.ast-program decls))))))

(define (parse-ast-source-diagnostic [path : String] [src : (& str)]) : ResultAstProgramDiagnostic
  (parse-ast-source-diagnostic-with-cfg path src (compiler-cfg-empty)))

(define (parse-ast-source-diagnostic-with-cfg-and-pools
  [path : String]
  [src : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultAstProgramDiagnostic
  (compiler-parse-source-builtins-prepare!)
  (match (compiler-parse-spanned-result-with-cfg src cfgs)
    [(Ok toks)
      (parse-ast-program-diagnostic-with-cfg-and-pools path (& toks) cfgs pools)]
    [(Err err)
      (Err
        (box
          (parse-ast-canonical-diagnostic
            (& (cdiag.compiler-diagnostic-from-source-error path err)))))]))

(define (parse-ast-source-diagnostic-with-cfg
  [path : String]
  [src : (& str)]
  [cfgs : sym_i64_env.SymI64Env]) : ResultAstProgramDiagnostic
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [result : ResultAstProgramDiagnostic
      (parse-ast-source-diagnostic-with-cfg-and-pools path src cfgs pools)]
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    result))

(define (ast-decl-list-count [decls : (& ast.AstDeclList)]) : i64
  (ast.ast-decl-list-len decls))

;; Serial tool compatibility adapter. Production parsing above uses the
;; explicit-state twin; lint ownership is tracked separately by #4699.
(define (parse-ast-dotted-import-default-alias-id [name-id : i64]) : i64
  (ci.intern-dotted-final-id name-id))