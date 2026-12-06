;; Lease-checked selected occurrences -> owned primitive ownership CFG (#8449).
;; This module never queries source ASTs or re-runs inference. Primitive type
;; codes remain distinct in the core table even though their ownership class is
;; uniformly Copy. Unsupported representations never produce a certificate.
(import compiler_ast_types as ast)
(import compiler_intern as ci)
(import compiler_typed_occurrence as typed)
(import compiler_ownership_core as own)
(cfg ownership-mir-dump (import compiler_ownership_dump as ownership_dump))
(cfg ownership-mir-dump (import stdlib.io))
(cfg arena-lender-dump (import stdlib.io))
(import stdlib.string)
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as normalize_transfer_map)

(defstruct OwnershipNormalizeLimits
  (records i64)
  (depth i64)
  (work i64)
  (source-bytes i64)
  (core own.OwnershipLimits))

(define (ownership-normalize-default-limits) : OwnershipNormalizeLimits
  (OwnershipNormalizeLimits
    1048576
    ;; Nesting depth of the walk's recursion: a `cond` or generated table of N
    ;; arms nests N `if`s. The compiler runs on the runtime's 1 GiB main stack
    ;; (it spawns no worker threads), so 4096 levels leave a wide margin.
    4096
    33554432
    ;; Every node and place carries its own copy of its source path and
    ;; expansion, so provenance bytes grow with the body's records times its
    ;; path length (4 MiB stopped 500-branch bodies). A lowered program's
    ;; bodies also share one 64 MiB retained-bytes budget
    ;; (`tc-selected-prepare-named-in-scratch`).
    67108864
    (own.ownership-default-limits)))

(defenum NormalizeCoreLimit
  (Resource)
  (Unsupported)
  (No))

(define (normalize-core-limit [failure : (& failure own.OwnershipFailure)]) : NormalizeCoreLimit
  (match (& failure.kind)
    [(own.OwnershipFailureKind.Resource) NormalizeCoreLimit.Resource]
    [(own.OwnershipFailureKind.Unsupported) NormalizeCoreLimit.Unsupported]
    [_ NormalizeCoreLimit.No]))

;; A core rejection explained in source terms: the binder whose value was
;; read after a move, and the move that left it empty. The explanation never
;; changes the verdict; the core failure stays authoritative.
(defstruct OwnershipMoveDiagnostic
  (name i64)
  ;; Field name ids from the binder to the failing place (see the product names).
  (fields (__tl_dyn-array i64))
  (loop-carried? bool)
  (move own.OwnershipSource)
  ;; Field name ids from the binder to the place the move took: a part of the
  ;; used place when only that part moved (`p.inner.handle` for `p.inner`).
  (moved-fields (__tl_dyn-array i64)))

;; A non-Copy value taken out of a part the checker cannot name or does not
;; own: a dynamic-array element (kind 0) or a place behind a shared (kind 1)
;; or mutable (kind 2) reference. Only `replace!` may move such a part out; a
;; borrow or a Copy part reads it in place.
(defstruct OwnershipMoveOutDiagnostic
  (name i64)
  (fields (__tl_dyn-array i64))
  (kind i64)
  (source own.OwnershipSource)
  ;; The moved value's type, and what consumes it (`move-context`: 1 a `let`
  ;; initializer, 2 a call argument, 3 a constructor argument, 4 a returned
  ;; value, 0 another use), and whether it was reached through a view, for
  ;; the diagnostic's wording.
  (type NormalizeMaybeType)
  (context i64)
  (through-view bool))

(defenum NormalizeMaybeType
  (Some typed.TypedTypeId)
  (No))

;; A broken cleanup or `:invalidate` obligation (SPEC 4.7.1, 5.19, 5.16), in
;; source terms: the owner
;; binder; what was found (0 not discharged, 1 discharged on only some paths,
;; 2 lost to a move that does not discharge it, 3 only partly discharged, 4 a
;; `with` owner moved out, 5-7 discharged on only some paths that first part
;; at an `if` (or `and`, `or`), a `match` or a loop's exit); the exit (0 the
;; end of its `let` scope, 1 a return, 2 a break, 3 a continue, 4 a `try`
;; propagation, -1 none) and the exit's or the losing move's source, or for
;; status 5-7 the source of the path still holding the owner
;; (`normalize-obligation-join`). A `with` owner moved out (4) also carries
;; the move that emptied it and the owner's binding.
(defstruct OwnershipObligationDiagnostic
  (name i64)
  (status i64)
  (exit i64)
  (source own.OwnershipSource)
  ;; An `:invalidate` parameter's lifetime (its brand obligation, exit 5 the
  ;; end of its function), or -1 for a cleanup obligation.
  (lifetime i64)
  ;; At an atomic arena's release (exit 6: the owner, `name`, has thread
  ;; users; exit 7: thread handle `name` is live) or a `with` owner's unheld
  ;; check (exits 9-11), the arena owner's name; -1 otherwise.
  (arena i64)
  (move NormalizeMoveDiagnosticResult)
  (bound own.OwnershipSource))

;; An access that conflicts with a live loan, in source terms: the binder, the
;; kind of access (0 assign, 1 move, 2 mutable borrow, 3 shared borrow of a
;; mutably borrowed place, 4 read) and the conflicting loan's borrow site.
(defstruct OwnershipBorrowDiagnostic
  (name i64)
  (fields (__tl_dyn-array i64))
  ;; 0 assign, 1 move, 2 mutable borrow, 3 shared borrow, 4 read, 5 mutable
  ;; borrow through a shared reference, 6 a call that may assign the global
  ;; (`callee` and `global` name the effect-graph nodes, else -1), 8 an end
  ;; of the arena `name` holds while a value allocated in it is used later
  ;; (`borrow` is where that arena's lender was made), 9 an `:invalidate`
  ;; call's argument that holds the arena the call ends under a lifetime the
  ;; callee takes to outlive it (`borrow` as for 8).
  (access i64)
  (borrow own.OwnershipSource)
  (callee i64)
  (global i64))

;; A borrow still live where the storage it borrows ends (#8890; Rust E0597,
;; E0515): the binder (-1 for a temporary) and whether it is a parameter, how
;; the borrow outlives it (0 a later use, 1 a returned reference, 2 a returned
;; value holding the reference, 3 storage the caller keeps, such as a
;; referent reached through a parameter), the borrow, and the use or store
;; that needs it after the storage ends.
(defstruct OwnershipEscapeDiagnostic
  (name i64)
  (parameter? bool)
  ;; A lambda's capture (`normalize-parameters!`): its own copy, not the
  ;; enclosing binding of the same name.
  (capture? bool)
  (kind i64)
  (borrow own.OwnershipSource)
  (use own.OwnershipSource))

(defenum OwnershipNormalizeFailure
  (Typed typed.TypedError)
  (Structural String)
  (Unsupported String)
  (Resource)
  (Core own.OwnershipFailure)
  (Moved own.OwnershipFailure OwnershipMoveDiagnostic)
  (Borrowed own.OwnershipFailure OwnershipBorrowDiagnostic)
  (MoveOut OwnershipMoveOutDiagnostic)
  (Obligation OwnershipObligationDiagnostic)
  (Escaped OwnershipEscapeDiagnostic))

(defenum OwnershipNormalizeResult
  (Ok OwnershipNormalizedBody)
  (Err OwnershipNormalizeFailure))

(defenum NormalizeBodyResult
  (Ok OwnershipNormalizedBody)
  (Err (Box OwnershipNormalizeFailure)))

;; Failures built in one place, one helper per result type and failure kind:
;; a result enum built at a return site is built in a temporary and then
;; copied out whole (some 150 bytes of code a site), while a call to one of
;; these builds it in the caller's result.
(define (normalize-body-unsupported [message : String]) : NormalizeBodyResult
  (NormalizeBodyResult.Err
    (box (OwnershipNormalizeFailure.Unsupported message))))

(define (normalize-body-typed [error : typed.TypedError]) : NormalizeBodyResult
  (NormalizeBodyResult.Err (box (OwnershipNormalizeFailure.Typed error))))

(define (normalize-body-resource) : NormalizeBodyResult
  (NormalizeBodyResult.Err (box OwnershipNormalizeFailure.Resource)))

(defenum NormalizeUnit
  (Ok unit)
  (Err (Box OwnershipNormalizeFailure)))

;; `NormalizeUnit` failures (see `normalize-body-unsupported`).
(define (normalize-unit-structural [message : String]) : NormalizeUnit
  (NormalizeUnit.Err (box (OwnershipNormalizeFailure.Structural message))))

(define (normalize-unit-unsupported [message : String]) : NormalizeUnit
  (NormalizeUnit.Err (box (OwnershipNormalizeFailure.Unsupported message))))

(define (normalize-unit-typed [error : typed.TypedError]) : NormalizeUnit
  (NormalizeUnit.Err (box (OwnershipNormalizeFailure.Typed error))))

(define (normalize-unit-resource) : NormalizeUnit
  (NormalizeUnit.Err (box OwnershipNormalizeFailure.Resource)))

(defenum NormalizeInt
  (Ok i64)
  (Err (Box OwnershipNormalizeFailure)))

;; `NormalizeInt` failures (see `normalize-body-unsupported`).
(define (normalize-int-structural [message : String]) : NormalizeInt
  (NormalizeInt.Err (box (OwnershipNormalizeFailure.Structural message))))

(define (normalize-int-unsupported [message : String]) : NormalizeInt
  (NormalizeInt.Err (box (OwnershipNormalizeFailure.Unsupported message))))

(define (normalize-int-typed [error : typed.TypedError]) : NormalizeInt
  (NormalizeInt.Err (box (OwnershipNormalizeFailure.Typed error))))

(define (normalize-int-resource) : NormalizeInt
  (NormalizeInt.Err (box OwnershipNormalizeFailure.Resource)))

(defenum NormalizeWords
  (Ok (__tl_dyn-array i64))
  (Err (Box OwnershipNormalizeFailure)))

(defenum NormalizeSource
  (Ok own.OwnershipSource)
  (Err (Box OwnershipNormalizeFailure)))

;; Unit, Bool, I8/I16/I32/I64, U8/U16/U32/U64, F32/F64, Char, Never.
;; Never (13) denotes an exit and never receives a storage place.
(define (normalize-type-code [ty : (& ty ast.AstType)]) : NormalizeInt
  (match ty
    [(ast.AstType.Unit) (NormalizeInt.Ok 0)]
    [(ast.AstType.Bool) (NormalizeInt.Ok 1)]
    [(ast.AstType.I8) (NormalizeInt.Ok 2)]
    [(ast.AstType.I16) (NormalizeInt.Ok 3)]
    [(ast.AstType.I32) (NormalizeInt.Ok 4)]
    [(ast.AstType.I64) (NormalizeInt.Ok 5)]
    [(ast.AstType.U8) (NormalizeInt.Ok 6)]
    [(ast.AstType.U16) (NormalizeInt.Ok 7)]
    [(ast.AstType.U32) (NormalizeInt.Ok 8)]
    [(ast.AstType.U64) (NormalizeInt.Ok 9)]
    [(ast.AstType.F32) (NormalizeInt.Ok 10)]
    [(ast.AstType.F64) (NormalizeInt.Ok 11)]
    [(ast.AstType.Char) (NormalizeInt.Ok 12)]
    [(ast.AstType.Never) (NormalizeInt.Ok 13)]
    ;; A region tag on a primitive (read through a reference) is dropped, as
    ;; the graph drops one on any Copy value (`tc-selected-canonical-type`).
    [(ast.AstType.Region _ inner)
      (normalize-type-code (& (ast.ty-node-get inner)))]
    [_
      (NormalizeInt.Err
        (box
          (OwnershipNormalizeFailure.Unsupported
            "ownership normalization: nonprimitive canonical type")))]))

;; The typechecker's ownership class for one typed type record, indexed by the
;; record's handle index. Records whose canonical types are equal share `key`.
;; A negative key keeps the type outside the normalized subset: references,
;; regions, cleanup owners, arena authorities and unresolved types retain
;; their dedicated checks until the core models them.
(defstruct OwnershipNormalizeTypeClass
  (key i64)
  (copy? bool)
  ;; 0 for a value, 1 for a shared reference, 2 for a mutable reference. A
  ;; reference's referent carries no further reference or special owner.
  (reference i64)
  ;; The referent's typed type index for a reference or a view, or the
  ;; contents of an owned box (reference 0); otherwise -1.
  (referent i64)
  ;; A value owning a cleanup obligation somewhere in it (SPEC 4.7.1):
  ;; overwriting it while initialized would lose that cleanup.
  (cleanup? bool))

;; The shape of a struct or tuple class, indexed by class key: each field's
;; typed type index in ordinal order and its source name id (a tuple
;; element's is -1 - ordinal). Classes without a shape have no fields.
(defstruct OwnershipNormalizeProduct
  (fields (__tl_dyn-array i64))
  (names (__tl_dyn-array i64))
  ;; A struct whose cleanup obligation is discharged only whole, by its
  ;; declared cleanup or a whole move (SPEC 4.7.1): a `(:cleanup f)` hook that
  ;; does not only forward must still run, so its parts cannot discharge it.
  (whole? bool))

;; The declared variance of struct and enum lifetime parameters, from typing
;; (`tc-nominal-lifetime-variance-at`): nominal `names[i]`'s parameter `k` is
;; covariant when `covariant[starts[i] + k]` holds, for `k` below
;; `counts[i]`. Region nodes relate a nominal type's lifetime arguments by
;; that variance, as Rust's do; a nominal or parameter missing here relates
;; invariantly.
(defstruct OwnershipNormalizeVariances
  (names (__tl_dyn-array i64))
  (starts (__tl_dyn-array i64))
  (counts (__tl_dyn-array i64))
  (covariant (__tl_dyn-array bool))
  ;; The arena lender inputs of a body with a lender site.
  (lenders OwnershipNormalizeLenderInput)
  ;; A type nested past the depth bound left the table incomplete: the body
  ;; fails closed (`normalize-compute-shapes!`).
  (incomplete? bool))

;; The deepest type-edge descent the shape, referent and variance walks take
;; (`normalize-shape-depth-limit`).
(define (ownership-normalize-depth-limit) : i64
  256)

(define (ownership-normalize-variances-empty) : OwnershipNormalizeVariances
  (OwnershipNormalizeVariances
    (normalize-no-i64s)
    (normalize-no-i64s)
    (normalize-no-i64s)
    (normalize-no-bools)
    OwnershipNormalizeLenderInput.Clear
    false))

;; Arena lender inputs (#9256 G1), from typing's original, unerased records:
;; per typed record a flag (1 arena-tagged, 2 an arena `Region` head, 4 an
;; arena owner) and its head's region (-1), and per `covariant` entry whether
;; that nominal lifetime is bivariant. The lender lane omits bivariant
;; positions; ordinary shapes keep them.
(defstruct OwnershipNormalizeArena
  (records (__tl_dyn-array i64))
  (heads (__tl_dyn-array i64))
  (bivariant (__tl_dyn-array bool))
  ;; Per variance slot: the arena nominal's own brand. The lane takes it as
  ;; covariant: a value never enters an owner through a call that only shares
  ;; or moves it, and under `&mut`, where the owner can be replaced whole, the
  ;; context is invariant already (#9256).
  (owner-brand (__tl_dyn-array bool)))

;; Clear for a body without a committed lender site
;; (`TypedStore.lender-sites` = 0): it does no lender work at all.
(defenum OwnershipNormalizeLenderInput
  (Clear)
  (Gated (__tl_dyn-array OwnershipNormalizeArena)))

;; The globals the body's calls may assign (#7904), from typing's global
;; effect graph: typed call record `calls[i]` may assign the module value
;; whose typed binder record is `binders[i]`, reached from callee node
;; `callees[i]` (global node `globals[i]`). The call assigns that global's
;; place after its operands, so a loan of it still live there conflicts.
;; Likewise the declared cleanup of the type with class key `cleanup-keys[j]`
;; may assign the global of binder `cleanup-binders[j]`: a temporary of that
;; type borrowed for a call is disposed of when the call returns. An entry
;; whose effect is still unknown (`pending?`: no path yet, while bodies typed
;; later may still add inferred cleanup edges) is probed instead of assigned:
;; the body reports whether a loan of that global is live there
;; (`OwnershipNormalizeDeferred`), and typing asks the graph again at the end.
(defstruct OwnershipNormalizeGlobalWrites
  (calls (__tl_dyn-array i64))
  (binders (__tl_dyn-array i64))
  (callees (__tl_dyn-array i64))
  (globals (__tl_dyn-array i64))
  (pending? (__tl_dyn-array bool))
  (cleanup-keys (__tl_dyn-array i64))
  (cleanup-binders (__tl_dyn-array i64))
  (cleanup-callees (__tl_dyn-array i64))
  (cleanup-globals (__tl_dyn-array i64))
  (cleanup-pending? (__tl_dyn-array bool))
  ;; The cleanup of `with` owner binder record `owners[k]` runs at each exit
  ;; of its scope and may assign the global of binder `owner-binders[k]`.
  (owners (__tl_dyn-array i64))
  (owner-binders (__tl_dyn-array i64))
  (owner-callees (__tl_dyn-array i64))
  (owner-globals (__tl_dyn-array i64))
  (owner-pending? (__tl_dyn-array bool)))

(define (ownership-normalize-global-writes-empty) : OwnershipNormalizeGlobalWrites
  (OwnershipNormalizeGlobalWrites
    (normalize-no-i64s)
    (normalize-no-i64s)
    (normalize-no-i64s)
    (normalize-no-i64s)
    (normalize-no-bools)
    (normalize-no-i64s)
    (normalize-no-i64s)
    (normalize-no-i64s)
    (normalize-no-i64s)
    (normalize-no-bools)
    (normalize-no-i64s)
    (normalize-no-i64s)
    (normalize-no-i64s)
    (normalize-no-i64s)
    (normalize-no-bools)))

;; The probed calls (`OwnershipNormalizeGlobalWrites`) at which a loan of the
;; global is live: callee and global nodes, the global binder's name, the
;; call's source and the live loan's.
(defstruct OwnershipNormalizeDeferred
  (callees (__tl_dyn-array i64))
  (globals (__tl_dyn-array i64))
  (names (__tl_dyn-array i64))
  (calls (__tl_dyn-array own.OwnershipSource))
  (borrows (__tl_dyn-array own.OwnershipSource)))

;; Whether nominal `name`'s lifetime parameter `index` is declared covariant.
(define (normalize-nominal-covariant?
  [variances : (& variances OwnershipNormalizeVariances)]
  [name : i64]
  [index : i64]) : bool
  (let
    [at : i64 0]
    (while (< at (array-length variances.names))
      (when
        (= (array-ref variances.names at) name)
        (return
          (and
            (>= index 0)
            (< index (array-ref variances.counts at))
            (array-ref
              variances.covariant
              (+ (array-ref variances.starts at) index)))))
      (set! at (+ at 1)))
    false))

;; Body type indices: 0-12 are the primitive codes, 13 is reserved for Never
;; (an exit, never storage), and classified value types follow.
(define normalize-first-value-type : i64
  14)

(define (normalize-storage-type?
  [state : (& state NormalizeState)]
  [type : i64]) : bool
  (and (>= type 0) (!= type 13) (< type state.type-count)))

;; Any value type outside the primitive codes is a whole value: Copy values
;; copy and move-only values transfer and leave their source empty. A struct or
;; tuple class this body projects is a product of its field types, so a field
;; can move out on its own (a partial move) and its places are checked apart.
(define (normalize-value-type!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [index : i64]) : NormalizeInt
  ;; A class already given its body type answers at once.
  (let
    [known : i64
      (cond
        [(< index 0) -1]
        [(>= index (array-length state.classes)) -1]
        [(< (array-ref state.classes index).key 0) -1]
        [(>=
            (array-ref state.classes index).key
            (array-length state.class-types))
          -1]
        [else (array-ref state.class-types (array-ref state.classes index).key)])]
    (when (>= known 0) (return (NormalizeInt.Ok known))))
  (unless
    (and
      (>= index 0)
      (< index (array-length state.classes))
      (>= (array-ref state.classes index).key 0))
    (return
      (normalize-int-unsupported
        "ownership normalization: nonprimitive canonical type")))
  (let
    [key : i64 (array-ref state.classes index).key]
    [copy? : bool (array-ref state.classes index).copy?]
    [missing : i64 (- (+ key 1) (array-length state.class-types))]
    ;; One unit per class slot added (charged at once: work only grows, so
    ;; the sum runs out exactly when one unit of it would).
    (when
      (> missing 0)
      (try (normalize-charge! state missing missing 0))
      (normalize-extend! state.class-types (+ key 1) -1 i64))
    (when
      (< (array-ref state.class-types key) 0)
      (let
        [contents : i64
          (if (and
            (< key (array-length state.box-contents))
            (>= (array-ref state.box-contents key) 0)
            (not
              (normalize-box-recursive?
                (& state)
                key
                (array-ref state.box-contents key))))
            (array-ref state.box-contents key)
            -1)]
        [product? : bool
          (or
            (>= contents 0)
            (and
              (< key (array-length state.projected))
              (array-ref state.projected key)
              (< key (array-length state.products))
              (> (array-length (array-ref state.products key).fields) 0)))]
        [fields : (__tl_dyn-array own.OwnershipTypeId)
          (__tl_make-array
            own.OwnershipTypeId
            (cond
              [(>= contents 0) 1]
              [product? (array-length (array-ref state.products key).fields)]
              [else 0]))]
        [ordinal : i64 0]
        (while (< ordinal (array-length fields))
          (let
            [field : typed.TypedTypeId
              (match (typed.typed-type-at!
                store
                lease
                (if (>= contents 0)
                  contents
                  (array-ref (array-ref state.products key).fields ordinal)))
                [(typed.TypedTypeIdResult.Ok id) id]
                [(typed.TypedTypeIdResult.Err error)
                  (return (normalize-int-typed error))])]
            [type : i64 (try (normalize-type! state store lease field))]
            (try (normalize-charge! state 1 1 0))
            (set!
              (array-ref fields ordinal)
              (own.OwnershipTypeId (normalize-body-copy state.body.id) type))
            (set! ordinal (+ ordinal 1))))
        (try (normalize-charge! state 1 1 0))
        ;; The type columns grow together (`normalize-trim!` cuts them); a
        ;; field's type may have been added just above.
        (let
          [type-count : i64 state.type-count]
          (normalize-reserve! state.body.types type-count own.OwnershipType)
          (normalize-reserve-i64! state.type-keys type-count)
          (normalize-reserve-i64! state.type-references type-count)
          (normalize-reserve-bool! state.type-cleanups type-count)
          (set! (array-ref state.class-types key) type-count)
          (set!
            (array-ref state.body.types type-count)
            (own.OwnershipType
              (if product?
                (own.OwnershipTypeKind.Product (own.OwnershipTypeIds fields))
                own.OwnershipTypeKind.Scalar)
              copy?))
          (set! (array-ref state.type-keys type-count) key)
          (set!
            (array-ref state.type-references type-count)
            (array-ref state.classes index).reference)
          (set!
            (array-ref state.type-cleanups type-count)
            (array-ref state.classes index).cleanup?)
          (set! state.type-count (+ type-count 1)))))
    (NormalizeInt.Ok (array-ref state.class-types key))))

(define (normalize-type!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedTypeId]) : NormalizeInt
  ;; The store does not change while a body normalizes, so a record of this
  ;; body fetched before gives the same body type (a class keeps the body type
  ;; it is first given); reading the store charges it nothing.
  (if (normalize-type-known? (& state) (& id))
    (NormalizeInt.Ok
      (- (array-ref state.type-results.cells (* 2 id.handle.index)) 1))
    (match (normalize-type-fetch! state store lease id)
      [(NormalizeInt.Ok code) (normalize-type-remember! state (& id) code)]
      [(NormalizeInt.Err failure) (NormalizeInt.Err failure)])))

(define (normalize-type-fetch!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedTypeId]) : NormalizeInt
  (match (typed.typed-type-get! store lease id)
    [(typed.TypedTypeResult.Ok ty)
      (match (normalize-type-code ty)
        [(NormalizeInt.Ok code) (NormalizeInt.Ok code)]
        [(NormalizeInt.Err _)
          (normalize-value-type! state store lease id.handle.index)])]
    [(typed.TypedTypeResult.Err error) (normalize-int-typed error)]))

;; Whether record `id` of this body was given a body type before.
(define (normalize-type-known?
  [state : (& state NormalizeState)]
  [id : (& id typed.TypedTypeId)]) : bool
  (and
    (>= id.handle.index 0)
    (< (+ (* 2 id.handle.index) 1) (array-length state.type-results.cells))
    (> (array-ref state.type-results.cells (* 2 id.handle.index)) 0)
    (=
      (array-ref state.type-results.cells (+ (* 2 id.handle.index) 1))
      (cast id.handle.serial : i64))
    (= id.handle.body.owner state.body.id.owner)
    (= id.handle.body.generation state.body.id.generation)
    (= id.handle.body.revision state.body.id.revision)))

;; Remember that record `id` of this body has body type `code`.
(define (normalize-type-remember!
  [state : (&mut state NormalizeState)]
  [id : (& id typed.TypedTypeId)]
  [code : i64]) : NormalizeInt
  (when
    (and
      (>= id.handle.index 0)
      (= id.handle.body.owner state.body.id.owner)
      (= id.handle.body.generation state.body.id.generation)
      (= id.handle.body.revision state.body.id.revision))
    (normalize-table-set!
      (&mut state.type-results)
      (+ (* 2 id.handle.index) 1)
      (cast id.handle.serial : i64))
    (set! (array-ref state.type-results.cells (* 2 id.handle.index)) (+ code 1)))
  (NormalizeInt.Ok code))

;; A growable table of i64 cells. It grows by storing a new array into its
;; field, never through a `&mut` of the array itself: the published stage0
;; drops that store (main's whole-array store through a reference), and the
;; bootstrap's first stage is compiled by it. A push copies the whole array,
;; so growing by pushes is quadratic.
(defstruct NormalizeTable
  (cells (__tl_dyn-array i64)))

;; Cell `index` of a growable table, 0 past its end.
(define (normalize-table-ref [table : (& table NormalizeTable)] [index : i64]) : i64
  (if (and (>= index 0) (< index (array-length table.cells)))
    (array-ref table.cells index)
    0))

;; Set cell `index` (not negative) of a growable table; new cells are 0.
(define (normalize-table-set!
  [table : (&mut table NormalizeTable)]
  [index : i64]
  [value : i64]) : unit
  (when
    (>= index (array-length table.cells))
    (let
      [grown : (__tl_dyn-array i64) (__tl_make-array i64 (+ 8 (* 2 index)))]
      [at : i64 0]
      (while (< at (array-length table.cells))
        (set! (array-ref grown at) (array-ref table.cells at))
        (set! at (+ at 1)))
      (set! table.cells grown)))
  (set! (array-ref table.cells index) value))

;; The field types of a product body type (empty for any other kind).
(define (normalize-product-fields
  [state : (& state NormalizeState)]
  [type : i64]) : (__tl_dyn-array i64)
  (match (& (array-ref state.body.types type).kind)
    [(own.OwnershipTypeKind.Product items)
      (let
        [fields : (__tl_dyn-array i64)
          (__tl_make-array i64 (array-length items.items))]
        [index : i64 0]
        (while (< index (array-length fields))
          (set! (array-ref fields index) (array-ref items.items index).index)
          (set! index (+ index 1)))
        fields)]
    [_ (normalize-no-i64s)]))

;; A product place is expanded lazily: its field places (one per field, in
;; ordinal order, each named by its source field) are created together the
;; first time a field of it is projected. An unexpanded product place is a leaf
;; for the core; most fields of large aggregates are never named.
;; Private dynamic buffers copy their whole backing on every push, so a body
;; with n places would allocate O(n^2) bytes. The normalizer's growing arrays
;; keep spare capacity instead: a count field holds the live prefix and the
;; backing doubles when full. Relocation moves the live elements bitwise; the
;; old backing is never read again. `normalize-trim!` cuts each array to its
;; live length when the walk ends (`normalize-trim-instructions!` the blocks'
;; instructions once their loan uses are in).
(defmacro (normalize-reserve!
  [cells : Expr]
  [count : Expr]
  ;; Spliced into the backing's element type.
  ;; lint-allow: unused-variable
  [item-ty : Expr]) : Expr
  `(when
    (>= ,count (array-length ,cells))
    (let
      [grown : (__tl_dyn-array ,item-ty)
        (__tl_make-array ,item-ty (+ 8 (* 2 ,count)))]
      (when
        (> ,count 0)
        (ci.intern-structural-copy-array!
          ,cells
          grown
          (* ,count (comptime (size-of (type ,item-ty))))))
      (set! ,cells grown))))

;; `normalize-reserve!` of an i64 or bool backing: the room test stays at the
;; call, while the relocation, run once per doubling, is out of line. (The
;; grown backing is returned and stored at the call: the published seed does
;; not store a whole array through a `&mut` to it.)
(defmacro (normalize-reserve-i64! [cells : Expr] [count : Expr]) : Expr
  `(when
    (>= ,count (array-length ,cells))
    (set! ,cells (normalize-grown-i64s (& ,cells) ,count 0))))

(defmacro (normalize-reserve-bool! [cells : Expr] [count : Expr]) : Expr
  `(when
    (>= ,count (array-length ,cells))
    (set! ,cells (normalize-grown-bools (& ,cells) ,count))))

;; The first `count` cells of `cells` in a fresh backing of at least `room`
;; cells (and twice `count`, plus 8); the new cells are 0.
(define (normalize-grown-i64s
  [cells : (& cells (__tl_dyn-array i64))]
  [count : i64]
  [room : i64]) : (__tl_dyn-array i64)
  (let
    [grown : (__tl_dyn-array i64)
      (__tl_make-array
        i64
        (if (> room (+ 8 (* 2 count)))
          room
          (+ 8 (* 2 count))))]
    [at : i64 0]
    (while (< at count)
      (set! (array-ref grown at) (array-ref cells at))
      (set! at (+ at 1)))
    grown))

(define (normalize-grown-bools
  [cells : (& cells (__tl_dyn-array bool))]
  [count : i64]) : (__tl_dyn-array bool)
  (let
    [grown : (__tl_dyn-array bool) (__tl_make-array bool (+ 8 (* 2 count)))]
    [at : i64 0]
    (while (< at count)
      (set! (array-ref grown at) (array-ref cells at))
      (set! at (+ at 1)))
    grown))

;; `normalize-reserve!` growing to at least `room` cells.
(defmacro (normalize-reserve-room!
  [cells : Expr]
  [count : Expr]
  [room : Expr]
  ;; Spliced into the backing's element type.
  ;; lint-allow: unused-variable
  [item-ty : Expr]) : Expr
  `(when
    (>= ,count (array-length ,cells))
    (let
      [size : i64 (+ 8 (* 2 ,count))]
      [grown : (__tl_dyn-array ,item-ty)
        (__tl_make-array
          ,item-ty
          (if (> ,room size)
            ,room
            size))]
      (when
        (> ,count 0)
        (ci.intern-structural-copy-array!
          ,cells
          grown
          (* ,count (comptime (size-of (type ,item-ty))))))
      (set! ,cells grown))))

;; `cells` and then `value`, in a fresh array of exactly that length (as
;; `__tl_array-push!` makes it): one call serves the many pushes too rare to
;; keep spare capacity for.
(define (normalize-pushed
  [cells : (& cells (__tl_dyn-array i64))]
  [value : i64]) : (__tl_dyn-array i64)
  (let
    [out : (__tl_dyn-array i64)
      (__tl_make-array i64 (+ (array-length cells) 1))]
    [at : i64 0]
    (while (< at (array-length cells))
      (set! (array-ref out at) (array-ref cells at))
      (set! at (+ at 1)))
    (set! (array-ref out at) value)
    out))

;; Push `value` onto the i64 array `cells`, a local or a record's field (the
;; new array is stored there, never through a `&mut` of the array itself),
;; through `normalize-pushed`; the value is evaluated before `cells` is
;; borrowed.
(defmacro (normalize-push! [cells : Expr] [value : Expr]) : Expr
  `(let
    [normalize-push-value : i64 ,value]
    [normalize-push-cells : (__tl_dyn-array i64)
      (normalize-pushed (& ,cells) normalize-push-value)]
    (set! ,cells normalize-push-cells)))

;; `typed.typed-body-copy` and `typed.typed-handle-copy` of a place, built in
;; line: those copies are calls (two for a handle) on the hottest paths.
(defmacro (normalize-body-copy [body : Expr]) : Expr
  `(own.OwnershipBodyId
    ,(comptime.expr-struct-get body "owner")
    ,(comptime.expr-struct-get body "generation")
    ,(comptime.expr-struct-get body "revision")))

(defmacro (normalize-handle-copy [handle : Expr]) : Expr
  `(typed.TypedHandle
    (normalize-body-copy ,(comptime.expr-struct-get handle "body"))
    ,(comptime.expr-struct-get handle "index")
    ,(comptime.expr-struct-get handle "serial")))

;; A growable column: `items` holds `len` cells and grows geometrically
;; (`__tl_array-push!` copies the whole array on every push).
(defstruct NormalizeI64s
  (items (__tl_dyn-array i64))
  (len i64))

(defstruct NormalizeBools
  (items (__tl_dyn-array bool))
  (len i64))

;; `count` cells of `value`.
(define (normalize-filled-i64s [count : i64] [value : i64]) : (__tl_dyn-array
    i64)
  (let
    [cells : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [index : i64 0]
    (while (< index count)
      (set! (array-ref cells index) value)
      (set! index (+ index 1)))
    cells))

;; Fresh empty arrays (one call each keeps the body state's long constructor
;; small).
(define (normalize-no-i64s) : (__tl_dyn-array i64)
  (__tl_make-array i64 0))

(define (normalize-no-bools) : (__tl_dyn-array bool)
  (__tl_make-array bool 0))

(define (normalize-no-sources) : (__tl_dyn-array own.OwnershipSource)
  (__tl_make-array own.OwnershipSource 0))

(define (normalize-no-instructions) : (__tl_dyn-array own.OwnershipInstruction)
  (__tl_make-array own.OwnershipInstruction 0))

(define (normalize-no-place-ids) : (__tl_dyn-array own.OwnershipPlaceId)
  (__tl_make-array own.OwnershipPlaceId 0))

(define (normalize-no-deferred-receivers) : (__tl_dyn-array
    NormalizeDeferredReceiver)
  (__tl_make-array NormalizeDeferredReceiver 0))

;; Pushes too rare to keep spare capacity for, one copy loop per element
;; type (`__tl_array-push!` expands to an allocation and a copy loop).
(define (normalize-push-i64!
  [items : (&mut items (__tl_dyn-array i64))]
  [item : i64]) : unit
  (__tl_array-push! items item))

(define (normalize-push-bool!
  [items : (&mut items (__tl_dyn-array bool))]
  [item : bool]) : unit
  (__tl_array-push! items item))

(define (normalize-push-source!
  [items : (&mut items (__tl_dyn-array own.OwnershipSource))]
  [item : own.OwnershipSource]) : unit
  (__tl_array-push! items item))

(define (normalize-push-place-id!
  [items : (&mut items (__tl_dyn-array own.OwnershipPlaceId))]
  [item : own.OwnershipPlaceId]) : unit
  (__tl_array-push! items item))

(define (normalize-i64s) : NormalizeI64s
  (NormalizeI64s (__tl_make-array i64 0) 0))

(define (normalize-bools) : NormalizeBools
  (NormalizeBools (__tl_make-array bool 0) 0))

(define (normalize-i64s-grow!
  [cells : (&mut cells NormalizeI64s)]
  [value : i64])
  (:cold) : unit
  (normalize-reserve-i64! cells.items cells.len)
  (set! (array-ref cells.items cells.len) value)
  (set! cells.len (+ cells.len 1)))

(define (normalize-i64s-push!
  [cells : (&mut cells NormalizeI64s)]
  [value : i64]) : unit
  (let
    [n : i64 cells.len]
    (if (< n (array-length cells.items))
      (begin
        (unsafe
          (ptr-write!
            (ptr-offset
              (ptr-cast (__tl_array-data cells.items) : (MutPtr i64))
              n)
            value))
        (set! cells.len (+ n 1)))
      (normalize-i64s-grow! cells value))))

(define (normalize-bools-grow!
  [cells : (&mut cells NormalizeBools)]
  [value : bool])
  (:cold) : unit
  (normalize-reserve-bool! cells.items cells.len)
  (set! (array-ref cells.items cells.len) value)
  (set! cells.len (+ cells.len 1)))

(define (normalize-bools-push!
  [cells : (&mut cells NormalizeBools)]
  [value : bool]) : unit
  (let
    [n : i64 cells.len]
    (if (< n (array-length cells.items))
      (begin
        (unsafe
          (ptr-write!
            (ptr-offset
              (ptr-cast (__tl_array-data cells.items) : (MutPtr bool))
              n)
            value))
        (set! cells.len (+ n 1)))
      (normalize-bools-grow! cells value))))

;; Room for cell `index` in an occurrence-indexed table (new cells are 0).
(defmacro (normalize-handle-reserve! [cells : Expr] [index : Expr]) : Expr
  `(when
    (>= ,index (array-length ,cells))
    (set!
      ,cells
      (normalize-grown-i64s (& ,cells) (array-length ,cells) (+ 8 (* 2 ,index))))))

;; `cells` lengthened to `size` cells (when shorter) in one allocation, the new
;; cells `fill`.
(defmacro (normalize-extend!
  [cells : Expr]
  [size : Expr]
  [fill : Expr]
  ;; Spliced into the backing's element type.
  ;; lint-allow: unused-variable
  [item-ty : Expr]) : Expr
  `(when
    (< (array-length ,cells) ,size)
    (let
      [grown : (__tl_dyn-array ,item-ty) (__tl_make-array ,item-ty ,size)]
      [at : i64 0]
      (while (< at ,size)
        (set!
          (array-ref grown at)
          (if (< at (array-length ,cells))
            (array-ref ,cells at)
            ,fill))
        (set! at (+ at 1)))
      (set! ,cells grown))))

;; The live prefix of a growing array, at its exact length.
(defmacro (normalize-trimmed
  [cells : Expr]
  [count : Expr]
  ;; Spliced into the result's element type.
  ;; lint-allow: unused-variable
  [item-ty : Expr]) : Expr
  `(let
    [exact : (__tl_dyn-array ,item-ty) (__tl_make-array ,item-ty ,count)]
    (when
      (> ,count 0)
      (ci.intern-structural-copy-array!
        ,cells
        exact
        (* ,count (comptime (size-of (type ,item-ty))))))
    exact))

;; Room for a body's places or locals: a few more than its occurrences.
(define (normalize-place-room [state : (& state NormalizeState)]) : i64
  (+ state.occurrences (/ state.occurrences 8) 4))

;; Cold growth helper for all five parallel place-indexed arrays so the common
;; append checks a single capacity guard.
(define (normalize-place-grow! [state : (&mut state NormalizeState)])
  (:cold) : unit
  (let
    [room : i64 (normalize-place-room (& state))]
    [count : i64 state.place-count]
    (normalize-reserve-room! state.body.places count room own.OwnershipPlace)
    (when
      (>= count (array-length state.field-names))
      (set!
        state.field-names
        (normalize-grown-i64s (& state.field-names) count room)))
    (when
      (>= count (array-length state.place-typed))
      (set!
        state.place-typed
        (normalize-grown-i64s (& state.place-typed) count room)))
    (when
      (>= count (array-length state.place-deref))
      (set!
        state.place-deref
        (normalize-grown-i64s (& state.place-deref) count room)))
    (when
      (>= count (array-length state.region-roots))
      (set!
        state.region-roots
        (normalize-grown-i64s (& state.region-roots) count room)))))

(define (normalize-place-append!
  [state : (&mut state NormalizeState)]
  [place : own.OwnershipPlace]
  [name : i64]) : unit
  (let
    [idx : i64 state.place-count]
    (when
      (or
        (>= idx (array-length state.body.places))
        (>= idx (array-length state.field-names))
        (>= idx (array-length state.place-typed))
        (>= idx (array-length state.place-deref))
        (>= idx (array-length state.region-roots)))
      (normalize-place-grow! state))
    (set! (array-ref state.body.places idx) place)
    (set! (array-ref state.field-names idx) name)
    (set! (array-ref state.place-typed idx) -1)
    (set! (array-ref state.place-deref idx) -1)
    (set! (array-ref state.region-roots idx) -1)
    (set! state.place-count (+ idx 1))))

;; Record a call for region instantiation: its callee signature's typed type
;; record, operand places (the callee first when indirect) and result place.
(define (normalize-note-call!
  [state : (&mut state NormalizeState)]
  [signature : i64]
  [operands : (& operands (__tl_dyn-array i64))]
  [result : i64]
  [indirect? : bool]) : unit
  (let
    [index : i64 0]
    (normalize-i64s-push! (&mut state.call-sigs) signature)
    (normalize-i64s-push! (&mut state.call-starts) state.call-operands.len)
    (normalize-i64s-push! (&mut state.call-counts) (array-length operands))
    (while (< index (array-length operands))
      (normalize-i64s-push!
        (&mut state.call-operands)
        (array-ref operands index))
      (set! index (+ index 1)))
    (normalize-i64s-push! (&mut state.call-results) result)
    (normalize-bools-push! (&mut state.call-indirect) indirect?)))

;; A synthetic place standing for the referent of reference place `through`:
;; its type is that reference's referent type, and it uses the region nodes of
;; the place the reference belongs to.
(define (normalize-note-deref!
  [state : (&mut state NormalizeState)]
  [place : i64]
  [through : i64]) : unit
  (when
    (and (>= place 0) (< place state.place-count) (>= through 0))
    (set! (array-ref state.place-deref place) through)
    (set!
      (array-ref state.region-roots place)
      (normalize-region-root (& state) through))))

;; The root place whose region nodes `place` uses: its own root, or for a
;; synthetic referent the region root of the reference it stands behind.
(define (normalize-region-root [state : (& state NormalizeState)] [place : i64]) : i64
  (let
    [root : i64 (normalize-place-root state place)]
    (if (and
      (< root (array-length state.region-roots))
      (>= (array-ref state.region-roots root) 0))
      (array-ref state.region-roots root)
      root)))

;; Record the typed type record of `place`'s value unless one is known.
(define (normalize-note-typed!
  [state : (&mut state NormalizeState)]
  [place : i64]
  [record : i64]) : unit
  (when
    (and
      (>= place 0)
      (< place state.place-count)
      (>= record 0)
      (< (array-ref state.place-typed place) 0))
    (set! (array-ref state.place-typed place) record)))

(define (normalize-instruction-append!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [instruction : own.OwnershipInstruction]) : unit
  (let
    [count : i64 (array-ref state.instruction-counts block)]
    ;; Most blocks hold at most two instructions: those are pushed, so the
    ;; block's array stays exact and initializes no spare cells.
    (if (< count 2)
      (__tl_array-push!
        (array-ref state.body.blocks block).instructions
        instruction)
      (begin
        (normalize-reserve!
          (array-ref state.body.blocks block).instructions
          count
          own.OwnershipInstruction)
        (set!
          (array-ref (array-ref state.body.blocks block).instructions count)
          instruction)))
    (set! (array-ref state.instruction-counts block) (+ count 1))))

(define (normalize-loan-append!
  [state : (&mut state NormalizeState)]
  [loan : own.OwnershipLoan]) : unit
  (normalize-reserve! state.body.loans state.loan-count own.OwnershipLoan)
  (set! (array-ref state.body.loans state.loan-count) loan)
  (set! state.loan-count (+ state.loan-count 1)))

;; Cuts a growing array to its live length (unless it has just that).
(defmacro (normalize-cut!
  [cells : Expr]
  [count : Expr]
  ;; Spliced into the backing's element type.
  ;; lint-allow: unused-variable
  [item-ty : Expr]) : Expr
  `(when
    (< ,count (array-length ,cells))
    (set! ,cells (normalize-trimmed ,cells ,count ,item-ty))))

;; `normalize-trimmed` of an i64 or bool array, shared out of line across
;; the many columns `normalize-trim!` cuts (each is taken out with `replace!`
;; and its trimmed copy stored back).
(define (normalize-trimmed-i64s [cells : (__tl_dyn-array i64)] [count : i64]) : (__tl_dyn-array
    i64)
  (normalize-trimmed cells count i64))

(define (normalize-trimmed-bools [cells : (__tl_dyn-array bool)] [count : i64]) : (__tl_dyn-array
    bool)
  (normalize-trimmed cells count bool))

;; Cuts every growing array but the blocks' instructions to its live length.
(define (normalize-trim! [state : (&mut state NormalizeState)]) : unit
  (normalize-cut! state.body.types state.type-count own.OwnershipType)
  (normalize-cut! state.body.places state.place-count own.OwnershipPlace)
  (when
    (< state.place-count (array-length state.field-names))
    (set!
      state.field-names
      (normalize-trimmed-i64s
        (replace! state.field-names (normalize-no-i64s))
        state.place-count)))
  (normalize-cut! state.body.locals state.local-count own.OwnershipLocal)
  (normalize-cut! state.body.blocks state.block-count own.OwnershipBlock)
  (normalize-cut! state.body.loans state.loan-count own.OwnershipLoan)
  (normalize-cut! state.nodes state.node-count NormalizeNode)
  (normalize-cut! state.binders state.binder-count NormalizeBinder)
  (when
    (< state.use-count (array-length state.use-blocks))
    (set!
      state.use-blocks
      (normalize-trimmed-i64s
        (replace! state.use-blocks (normalize-no-i64s))
        state.use-count)))
  (when
    (< state.use-count (array-length state.use-indices))
    (set!
      state.use-indices
      (normalize-trimmed-i64s
        (replace! state.use-indices (normalize-no-i64s))
        state.use-count)))
  (when
    (< state.use-count (array-length state.use-places))
    (set!
      state.use-places
      (normalize-trimmed-i64s
        (replace! state.use-places (normalize-no-i64s))
        state.use-count)))
  (when
    (< state.flow-count (array-length state.flow-from))
    (set!
      state.flow-from
      (normalize-trimmed-i64s
        (replace! state.flow-from (normalize-no-i64s))
        state.flow-count)))
  (when
    (< state.flow-count (array-length state.flow-to))
    (set!
      state.flow-to
      (normalize-trimmed-i64s
        (replace! state.flow-to (normalize-no-i64s))
        state.flow-count)))
  (when
    (< state.flow-count (array-length state.flow-outlives))
    (set!
      state.flow-outlives
      (normalize-trimmed-bools
        (replace! state.flow-outlives (normalize-no-bools))
        state.flow-count)))
  (when
    (< state.flow-count (array-length state.flow-contents))
    (set!
      state.flow-contents
      (normalize-trimmed-bools
        (replace! state.flow-contents (normalize-no-bools))
        state.flow-count)))
  (when
    (< state.origin-count (array-length state.origin-places))
    (set!
      state.origin-places
      (normalize-trimmed-i64s
        (replace! state.origin-places (normalize-no-i64s))
        state.origin-count)))
  (when
    (< state.origin-count (array-length state.origin-loans))
    (set!
      state.origin-loans
      (normalize-trimmed-i64s
        (replace! state.origin-loans (normalize-no-i64s))
        state.origin-count))))

;; Cuts every block's instructions to their live length, once
;; `normalize-insert-loan-uses!` has rebuilt the blocks it adds uses to.
(define (normalize-trim-instructions! [state : (&mut state NormalizeState)]) : unit
  (let
    [block : i64 0]
    (while (< block state.block-count)
      (normalize-cut!
        (array-ref state.body.blocks block).instructions
        (array-ref state.instruction-counts block)
        own.OwnershipInstruction)
      (set! block (+ block 1)))))

(define (normalize-field-places!
  [state : (&mut state NormalizeState)]
  [parent : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [type : i64 (array-ref state.body.places parent).type.index]
    [local : i64 (array-ref state.body.places parent).local.index]
    [key : i64 (array-ref state.type-keys type)]
    [fields : (__tl_dyn-array i64) (normalize-product-fields (& state) type)]
    [ordinal : i64 0]
    (while (< ordinal (array-length fields))
      (let
        [place-source : own.OwnershipSource
          (try (normalize-source-copy! state source))]
        [name : i64
          (cond
            [(and
                (>= key 0)
                (< key (array-length state.box-contents))
                (>= (array-ref state.box-contents key) 0))
              normalize-box-contents-name]
            [(and
                (>= key 0)
                (< key (array-length state.products))
                (< ordinal (array-length (array-ref state.products key).names)))
              (array-ref (array-ref state.products key).names ordinal)]
            [else (- -1 ordinal)])]
        (try (normalize-charge! state 1 1 0))
        (normalize-place-append!
          state
          (own.OwnershipPlace
            (own.OwnershipLocalId
              (typed.typed-body-copy (& state.body.id))
              local)
            (own.OwnershipTypeId
              (typed.typed-body-copy (& state.body.id))
              (array-ref fields ordinal))
            (own.OwnershipProjection.Field
              (normalize-place-id (& state) parent)
              ordinal)
            place-source)
          name)
        (set! ordinal (+ ordinal 1))))
    (NormalizeUnit.Ok unit)))

;; The place of field `ordinal` of `parent`, expanding `parent` one level on its
;; first projection.
(define (normalize-field-place!
  [state : (&mut state NormalizeState)]
  [parent : i64]
  [ordinal : i64]) : NormalizeInt
  (let
    [found : i64 (normalize-field-place (& state) parent ordinal)]
    (if (or (>= found 0) (< parent 0) (normalize-expanded? (& state) parent))
      (NormalizeInt.Ok found)
      (let
        [parent-source : own.OwnershipSource
          (try (normalize-place-source-copy! state parent))]
        (try (normalize-field-places! state parent (& parent-source)))
        (NormalizeInt.Ok (normalize-field-place (& state) parent ordinal))))))

;; Whether some field place of `parent` exists (expansion is all-or-nothing).
(define (normalize-expanded? [state : (& state NormalizeState)] [parent : i64]) : bool
  (let
    [index : i64 (+ parent 1)]
    [found : bool false]
    (while (and (not found) (< index state.place-count))
      (match (& (array-ref state.body.places index).projection)
        [(own.OwnershipProjection.Field owner _)
          (when (= owner.index parent) (set! found true))]
        [_ unit])
      (set! index (+ index 1)))
    found))

(define (normalize-cleanup-type?
  [state : (& state NormalizeState)]
  [type : i64]) : bool
  (and
    (>= type 0)
    (< type (array-length state.type-cleanups))
    (array-ref state.type-cleanups type)))

(define (normalize-whole-cleanup-type?
  [state : (& state NormalizeState)]
  [type : i64]) : bool
  (let
    [key : i64
      (if (and (>= type 0) (< type (array-length state.type-keys)))
        (array-ref state.type-keys type)
        -1)]
    (and
      (>= key 0)
      (< key (array-length state.products))
      (array-ref state.products key).whole?)))

(define (normalize-copy-type? [state : (& state NormalizeState)] [type : i64]) : bool
  (array-ref state.body.types type).copy?)

(define (normalize-reference-kind
  [state : (& state NormalizeState)]
  [place : i64]) : i64
  (let
    [type : i64 (array-ref state.body.places place).type.index]
    (if (< type (array-length state.type-references))
      (array-ref state.type-references type)
      0)))

(define (normalize-note-use!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [index : i64]
  [place : i64]) : NormalizeUnit
  (if (= (normalize-reference-kind (& state) place) 0)
    (NormalizeUnit.Ok unit)
    ;; An aggregate's parts share its loans (field-insensitive origins).
    (normalize-record-use!
      state
      block
      index
      (normalize-place-root (& state) place))))

;; A use of root `used` before instruction `index` of `block`; `-2 - place`
;; records the retirement of binder `place`'s storage (`normalize-retire!`).
(define (normalize-record-use!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [index : i64]
  [used : i64]) : NormalizeUnit
  (try (normalize-charge! state 1 1 0))
  (normalize-reserve-i64! state.use-blocks state.use-count)
  (normalize-reserve-i64! state.use-indices state.use-count)
  (normalize-reserve-i64! state.use-places state.use-count)
  (set! (array-ref state.use-blocks state.use-count) block)
  (set! (array-ref state.use-indices state.use-count) index)
  (set! (array-ref state.use-places state.use-count) used)
  (set! state.use-count (+ state.use-count 1))
  (NormalizeUnit.Ok unit))

(define (normalize-note-flow!
  [state : (&mut state NormalizeState)]
  [from : i64]
  [to : i64]) : NormalizeUnit
  (normalize-note-edge! state from to false false))

;; The loans borrowed place `from` holds also flow into the reference `to`
;; made to it: they stay live with it, but are its referent's contents.
(define (normalize-note-contents!
  [state : (&mut state NormalizeState)]
  [from : i64]
  [to : i64]) : NormalizeUnit
  (normalize-note-edge! state from to false true))

;; A read of `from` (a place of a split binding) redirected to the binding's
;; definition value `root`: the read keeps its own place, whose type spells the
;; binding's lifetime names, and takes its regions from `root`, whose type is
;; the binding's (`normalize-region-edges` relates regions by name).
(define (normalize-note-redirect!
  [state : (&mut state NormalizeState)]
  [from : i64]
  [root : i64]
  [to : i64]) : NormalizeUnit
  (let
    [count : i64 state.flow-count]
    (when
      (!= (normalize-reference-kind (& state) root) 0)
      (try (normalize-note-edge! state from to false false))
      (when
        (> state.flow-count count)
        (set!
          (array-ref state.flow-from count)
          (normalize-place-root (& state) root))))
    (NormalizeUnit.Ok unit)))

;; `to` (a reborrow made through the reference `from`) must not outlive the
;; loans `from` holds: they stay live while `to` is.
(define (normalize-note-outlives!
  [state : (&mut state NormalizeState)]
  [from : i64]
  [to : i64]) : NormalizeUnit
  (normalize-note-edge! state from to true false))

(define (normalize-note-edge!
  [state : (&mut state NormalizeState)]
  [from : i64]
  [to : i64]
  [outlives? : bool]
  [contents? : bool]) : NormalizeUnit
  (if (= (normalize-reference-kind (& state) from) 0)
    (NormalizeUnit.Ok unit)
    (begin
      (try (normalize-charge! state 1 1 0))
      (normalize-reserve-i64! state.flow-from state.flow-count)
      (normalize-reserve-i64! state.flow-to state.flow-count)
      (normalize-reserve-bool! state.flow-outlives state.flow-count)
      (set! (array-ref state.flow-outlives state.flow-count) outlives?)
      (normalize-reserve-bool! state.flow-contents state.flow-count)
      (set! (array-ref state.flow-contents state.flow-count) contents?)
      (normalize-reserve-i64! state.flow-from-place state.flow-count)
      (normalize-reserve-i64! state.flow-to-place state.flow-count)
      (set! (array-ref state.flow-from-place state.flow-count) from)
      (set! (array-ref state.flow-to-place state.flow-count) to)
      (set!
        (array-ref state.flow-from state.flow-count)
        (normalize-place-root (& state) from))
      (set!
        (array-ref state.flow-to state.flow-count)
        (normalize-place-root (& state) to))
      (set! state.flow-count (+ state.flow-count 1))
      (NormalizeUnit.Ok unit))))

(define (normalize-note-origin!
  [state : (&mut state NormalizeState)]
  [place : i64]
  [loan : i64]) : NormalizeUnit
  (try (normalize-charge! state 1 1 0))
  (normalize-reserve-i64! state.origin-places state.origin-count)
  (normalize-reserve-i64! state.origin-loans state.origin-count)
  (set!
    (array-ref state.origin-places state.origin-count)
    (normalize-place-root (& state) place))
  (set! (array-ref state.origin-loans state.origin-count) loan)
  (set! state.origin-count (+ state.origin-count 1))
  (NormalizeUnit.Ok unit))

;; A pattern node as the normalizer sees it: variant and literal tests are
;; opaque reads of their position.
(defenum NormalizePattern
  ;; True when the arm takes its enum owner's shell over, as for `Test`.
  (Wildcard bool)
  (Bind typed.TypedBinderId)
  ;; True when the arm takes its enum owner's shell over
  ;; (`typed.TypedPattern.Variant`).
  (Test bool)
  (Tuple)
  ;; An arm's binding or-pattern: its children are the candidate patterns.
  (Alternatives)
  ;; A slice pattern through a reference: a length test whose sub-patterns
  ;; have no positions; their binders derive from that reference.
  (Slice))

(defstruct NormalizeBinderPair
  (checked typed.TypedBinderId)
  (owner typed.TypedBinderId))

(defstruct NormalizeBinderPairKind
  (checked typed.TypedBinderId)
  (arena typed.TypedBinderId)
  (kind i64))

(defenum NormalizeOperation
  ;; Own the selected runtime payload before the inference lease is retired.
  ;; Neither lowering nor a certificate reader may recover it from source IDs.
  (Literal ast.AstLiteral)
  (Read typed.TypedBinderId)
  (Initialize typed.TypedBinderId)
  (Assign typed.TypedBinderId)
  (Unary ast.AstUnOp)
  (Binary ast.AstBinOp)
  (Sequence)
  (ArenaScope)
  (If)
  (While)
  (Break)
  (Continue)
  ;; Whether the return propagates a `try` failure (a generated return).
  (Return bool)
  ;; A call through its checked signature; the key is the declared callee's
  ;; canonical name key, or -1 for a callee value. Arguments are its children.
  ;; The first flag marks a call that takes over the cleanup obligation of an
  ;; owner passed by value: a constructor, the declared cleanup function of
  ;; its argument's type, or a function whose parameter then owns it (any
  ;; declared or indirect call, not a foreign one). The second marks a
  ;; call through a function value, its child 0. Last, the typed type record
  ;; of the callee's signature (-1 when not yet read): the call relates its
  ;; operands and result through it (`normalize-region-edges`). Then the
  ;; typed call record's index (-1 when not yet read), which names the globals
  ;; the call may assign (`OwnershipNormalizeGlobalWrites`).
  (Call i64 i64 bool bool i64 i64)
  (Primitive typed.TypedPrimitive)
  ;; A formed place: it evaluates nothing itself. Only whole binders are
  ;; represented; projections stay outside the normalized subset.
  (FormPlace typed.TypedPlaceId)
  ;; `CopyPlace`/`MovePlace`: child 0 forms the place whose value is taken.
  (TakePlace)
  ;; Child 0 forms the place; child 1 is the value moved into it.
  (AssignPlace)
  ;; Child 0 forms the place; child 1 replaces its value; the result is the
  ;; old value.
  (ReplacePlace)
  (Borrow bool)
  (Match bool)
  (Arm)
  (Pattern NormalizePattern)
  ;; An arena destroy or rewind ends the binder's value.
  (Invalidate typed.TypedBinderId)
  ;; The `:invalidate` parameter's brand ends (its obligation is discharged).
  (EndBrand typed.TypedBinderId)
  ;; The arenas the binder holds end: their lenders' loans end (#9256). True
  ;; when the end is the cleanup of that `with` owner.
  (ArenaEnd typed.TypedBinderId bool)
  ;; The atomic arena owner gains thread users (its marker is set).
  (ThreadUsers typed.TypedBinderId)
  ;; The first binder is released before the atomic arena owner (the second)
  ;; is: the owner's thread-users marker, or a thread handle, is empty.
  (RequireReleased (Box NormalizeBinderPair))
  ;; The `with` owner (first) no longer holds values of the arena the second
  ;; binder names before its end (0 destroy, 1 rewind, 2 `:invalidate` call).
  (RequireUnheld (Box NormalizeBinderPairKind)))

(defenum NormalizeOperationResult
  (Ok NormalizeOperation)
  (Err (Box OwnershipNormalizeFailure)))

;; `NormalizeOperationResult` failures (see `normalize-body-unsupported`).
(define (normalize-operation-unsupported [message : String]) : NormalizeOperationResult
  (NormalizeOperationResult.Err
    (box (OwnershipNormalizeFailure.Unsupported message))))

(define (normalize-unary-copy [op : (& op ast.AstUnOp)]) : ast.AstUnOp
  (match op
    [(ast.AstUnOp.Neg) ast.AstUnOp.Neg]
    [(ast.AstUnOp.Not) ast.AstUnOp.Not]
    [(ast.AstUnOp.BitNot) ast.AstUnOp.BitNot]))

(define (normalize-primitive-copy
  [primitive : (& primitive typed.TypedPrimitive)]) : typed.TypedPrimitive
  (match primitive
    [(typed.TypedPrimitive.Cast) typed.TypedPrimitive.Cast]
    [(typed.TypedPrimitive.PtrNull) typed.TypedPrimitive.PtrNull]
    [(typed.TypedPrimitive.PtrNullCheck) typed.TypedPrimitive.PtrNullCheck]
    [(typed.TypedPrimitive.PtrAddrOf) typed.TypedPrimitive.PtrAddrOf]
    [(typed.TypedPrimitive.PtrRead) typed.TypedPrimitive.PtrRead]
    [(typed.TypedPrimitive.PtrWrite) typed.TypedPrimitive.PtrWrite]
    [(typed.TypedPrimitive.PtrOffset) typed.TypedPrimitive.PtrOffset]
    [(typed.TypedPrimitive.PtrCast) typed.TypedPrimitive.PtrCast]
    [(typed.TypedPrimitive.PtrToInt) typed.TypedPrimitive.PtrToInt]
    [(typed.TypedPrimitive.IntToPtr) typed.TypedPrimitive.IntToPtr]
    [(typed.TypedPrimitive.RawRead arity) (typed.TypedPrimitive.RawRead arity)]
    [(typed.TypedPrimitive.RawWrite arity)
      (typed.TypedPrimitive.RawWrite arity)]
    [(typed.TypedPrimitive.Builtin code arity)
      (typed.TypedPrimitive.Builtin code arity)]))

(define (normalize-binary-copy [op : (& op ast.AstBinOp)]) : ast.AstBinOp
  (match op
    [(ast.AstBinOp.Add) ast.AstBinOp.Add]
    [(ast.AstBinOp.Sub) ast.AstBinOp.Sub]
    [(ast.AstBinOp.Mul) ast.AstBinOp.Mul]
    [(ast.AstBinOp.Div) ast.AstBinOp.Div]
    [(ast.AstBinOp.Mod) ast.AstBinOp.Mod]
    [(ast.AstBinOp.Eq) ast.AstBinOp.Eq]
    [(ast.AstBinOp.Ne) ast.AstBinOp.Ne]
    [(ast.AstBinOp.Lt) ast.AstBinOp.Lt]
    [(ast.AstBinOp.Le) ast.AstBinOp.Le]
    [(ast.AstBinOp.Gt) ast.AstBinOp.Gt]
    [(ast.AstBinOp.Ge) ast.AstBinOp.Ge]
    [(ast.AstBinOp.And) ast.AstBinOp.And]
    [(ast.AstBinOp.Or) ast.AstBinOp.Or]
    [(ast.AstBinOp.BitAnd) ast.AstBinOp.BitAnd]
    [(ast.AstBinOp.BitOr) ast.AstBinOp.BitOr]
    [(ast.AstBinOp.BitXor) ast.AstBinOp.BitXor]
    [(ast.AstBinOp.Shl) ast.AstBinOp.Shl]
    [(ast.AstBinOp.Shr) ast.AstBinOp.Shr]))

(define (normalize-operation
  [state : (&mut state NormalizeState)]
  [op : (& op typed.TypedOperation)]) : NormalizeOperationResult
  (match op
    [(typed.TypedOperation.Literal literal)
      (match literal
        [(ast.AstLiteral.Int value text)
          (try
            (normalize-charge!
              state
              0
              (string.string-length text)
              (string.string-length text)))
          (NormalizeOperationResult.Ok
            (NormalizeOperation.Literal
              (ast.AstLiteral.Int value (string.copy text))))]
        [(ast.AstLiteral.Float text)
          (try
            (normalize-charge!
              state
              0
              (string.string-length text)
              (string.string-length text)))
          (NormalizeOperationResult.Ok
            (NormalizeOperation.Literal
              (ast.AstLiteral.Float (string.copy text))))]
        [(ast.AstLiteral.Bool value)
          (NormalizeOperationResult.Ok
            (NormalizeOperation.Literal (ast.AstLiteral.Bool value)))]
        [(ast.AstLiteral.Char value)
          (NormalizeOperationResult.Ok
            (NormalizeOperation.Literal (ast.AstLiteral.Char value)))]
        [(ast.AstLiteral.Unit)
          (NormalizeOperationResult.Ok
            (NormalizeOperation.Literal ast.AstLiteral.Unit))]
        ;; A string literal produces a fresh owned String; the interned text is
        ;; static data, not a place any binding can alias.
        [(ast.AstLiteral.String id)
          (NormalizeOperationResult.Ok
            (NormalizeOperation.Literal (ast.AstLiteral.String id)))])]
    [(typed.TypedOperation.Read id)
      (NormalizeOperationResult.Ok
        (NormalizeOperation.Read
          (typed.TypedBinderId (normalize-handle-copy id.handle))))]
    [(typed.TypedOperation.Initialize id)
      (NormalizeOperationResult.Ok
        (NormalizeOperation.Initialize
          (typed.TypedBinderId (normalize-handle-copy id.handle))))]
    [(typed.TypedOperation.Invalidate id)
      (NormalizeOperationResult.Ok
        (NormalizeOperation.Invalidate
          (typed.TypedBinderId (normalize-handle-copy id.handle))))]
    [(typed.TypedOperation.EndBrand id)
      (NormalizeOperationResult.Ok
        (NormalizeOperation.EndBrand
          (typed.TypedBinderId (normalize-handle-copy id.handle))))]
    [(typed.TypedOperation.ArenaEnd id cleanup?)
      (NormalizeOperationResult.Ok
        (NormalizeOperation.ArenaEnd
          (typed.TypedBinderId (normalize-handle-copy id.handle))
          cleanup?))]
    [(typed.TypedOperation.ThreadUsers id)
      (NormalizeOperationResult.Ok
        (NormalizeOperation.ThreadUsers
          (typed.TypedBinderId (normalize-handle-copy id.handle))))]
    [(typed.TypedOperation.RequireReleased checked owner)
      (NormalizeOperationResult.Ok
        (NormalizeOperation.RequireReleased
          (box
            (NormalizeBinderPair
              (typed.TypedBinderId (normalize-handle-copy checked.handle))
              (typed.TypedBinderId (normalize-handle-copy owner.handle))))))]
    [(typed.TypedOperation.RequireUnheld checked arena kind)
      (NormalizeOperationResult.Ok
        (NormalizeOperation.RequireUnheld
          (box
            (NormalizeBinderPairKind
              (typed.TypedBinderId (normalize-handle-copy checked.handle))
              (typed.TypedBinderId (normalize-handle-copy arena.handle))
              kind))))]
    [(typed.TypedOperation.Assign id)
      (NormalizeOperationResult.Ok
        (NormalizeOperation.Assign
          (typed.TypedBinderId (normalize-handle-copy id.handle))))]
    [(typed.TypedOperation.Unary unary)
      (NormalizeOperationResult.Ok
        (NormalizeOperation.Unary (normalize-unary-copy unary)))]
    [(typed.TypedOperation.Binary binary)
      (NormalizeOperationResult.Ok
        (NormalizeOperation.Binary (normalize-binary-copy binary)))]
    [(typed.TypedOperation.Sequence)
      (NormalizeOperationResult.Ok NormalizeOperation.Sequence)]
    [(typed.TypedOperation.If)
      (NormalizeOperationResult.Ok NormalizeOperation.If)]
    [(typed.TypedOperation.While)
      (NormalizeOperationResult.Ok NormalizeOperation.While)]
    [(typed.TypedOperation.Break)
      (NormalizeOperationResult.Ok NormalizeOperation.Break)]
    [(typed.TypedOperation.Continue)
      (NormalizeOperationResult.Ok NormalizeOperation.Continue)]
    [(typed.TypedOperation.Return)
      (NormalizeOperationResult.Ok (NormalizeOperation.Return false))]
    ;; The record is read after the occurrence view ends (`normalize-header!`).
    [(typed.TypedOperation.Call _)
      (NormalizeOperationResult.Ok
        (NormalizeOperation.Call -1 -1 false false -1 -1))]
    [(typed.TypedOperation.Primitive primitive)
      (NormalizeOperationResult.Ok
        (NormalizeOperation.Primitive (normalize-primitive-copy primitive)))]
    [(typed.TypedOperation.FormPlace place)
      (NormalizeOperationResult.Ok
        (NormalizeOperation.FormPlace
          (typed.TypedPlaceId (normalize-handle-copy place.handle))))]
    [(typed.TypedOperation.Borrow mutable?)
      (NormalizeOperationResult.Ok (NormalizeOperation.Borrow mutable?))]
    [(typed.TypedOperation.CopyPlace _)
      (NormalizeOperationResult.Ok NormalizeOperation.TakePlace)]
    [(typed.TypedOperation.Match borrowed?)
      (NormalizeOperationResult.Ok (NormalizeOperation.Match borrowed?))]
    [(typed.TypedOperation.Arm)
      (NormalizeOperationResult.Ok NormalizeOperation.Arm)]
    [(typed.TypedOperation.Pattern pattern)
      (NormalizeOperationResult.Ok
        (NormalizeOperation.Pattern
          (match pattern
            [(typed.TypedPattern.Bind id)
              (NormalizePattern.Bind
                (typed.TypedBinderId (normalize-handle-copy id.handle)))]
            [(typed.TypedPattern.Wildcard shell?)
              (NormalizePattern.Wildcard shell?)]
            [(typed.TypedPattern.Tuple) NormalizePattern.Tuple]
            [(typed.TypedPattern.Alternatives) NormalizePattern.Alternatives]
            [(typed.TypedPattern.Slice) NormalizePattern.Slice]
            [(typed.TypedPattern.Variant _ shell?)
              (NormalizePattern.Test shell?)]
            [_ (NormalizePattern.Test false)])))]
    [(typed.TypedOperation.MovePlace _)
      (NormalizeOperationResult.Ok NormalizeOperation.TakePlace)]
    [(typed.TypedOperation.AssignPlace _)
      (NormalizeOperationResult.Ok NormalizeOperation.AssignPlace)]
    [(typed.TypedOperation.ReplacePlace _)
      (NormalizeOperationResult.Ok NormalizeOperation.ReplacePlace)]
    ;; A scoped arena's body: the lender pass finds the wrapper again by its
    ;; retained node (`normalize-lender-scopes!`).
    [(typed.TypedOperation.ArenaScope _)
      (NormalizeOperationResult.Ok NormalizeOperation.ArenaScope)]
    [_
      (normalize-operation-unsupported
        "ownership normalization: projection requires representation semantics")]))

(defstruct NormalizeHeader
  (type typed.TypedTypeId)
  (origin typed.TypedOriginId)
  (operation NormalizeOperation)
  (children i64)
  ;; The occurrence's source expression, -1 for a generated one.
  (expression i64))

(defenum NormalizeHeaderResult
  (Ok NormalizeHeader)
  (Err (Box OwnershipNormalizeFailure)))

;; `NormalizeHeaderResult` failures (see `normalize-body-unsupported`).
(define (normalize-header-unsupported [message : String]) : NormalizeHeaderResult
  (NormalizeHeaderResult.Err
    (box (OwnershipNormalizeFailure.Unsupported message))))

(define (normalize-header-typed [error : typed.TypedError]) : NormalizeHeaderResult
  (NormalizeHeaderResult.Err (box (OwnershipNormalizeFailure.Typed error))))

(defstruct NormalizeNode
  (handle typed.TypedHandle)
  (type i64)
  (source own.OwnershipSource)
  (operation NormalizeOperation)
  (children (__tl_dyn-array typed.TypedOccurrenceId))
  (result-place i64)
  (operands (__tl_dyn-array i64))
  ;; The occurrence's typed type record (its lifetime names).
  (typed i64)
  ;; Its source expression, -1 for a generated one.
  (expression i64))

(defenum NormalizeNodeResult
  (Ok NormalizeNode)
  (Err (Box OwnershipNormalizeFailure)))

;; `NormalizeNodeResult` failures (see `normalize-body-unsupported`).
(define (normalize-node-structural [message : String]) : NormalizeNodeResult
  (NormalizeNodeResult.Err (box (OwnershipNormalizeFailure.Structural message))))

(define (normalize-node-typed [error : typed.TypedError]) : NormalizeNodeResult
  (NormalizeNodeResult.Err (box (OwnershipNormalizeFailure.Typed error))))

(define (normalize-node-resource) : NormalizeNodeResult
  (NormalizeNodeResult.Err (box OwnershipNormalizeFailure.Resource)))

(defstruct NormalizeBinder
  (handle typed.TypedHandle)
  (type i64)
  (place i64)
  (parameter? bool)
  (initialized-definition? bool)
  (name i64)
  ;; 1 a `let` cleanup owner, 2 a `with` owner, 3 an affine handle (an arena
  ;; owner or phase token held as a Copy value), 6 a move-aware `with` owner,
  ;; 7 a temporary, 8 a lambda's capture, 10 a `let` owner of a box, array or
  ;; tuple holding owners (no cleanup function of its own), 0 none of these.
  (owner i64)
  ;; An `:invalidate` parameter's lifetime, or -1.
  (lifetime i64))

;; This is the owned result of the one selected-occurrence walk. The effect
;; body has passed the canonical checker; the accompanying selected values
;; preserve exactly the same tree for executable lowering. Handles remain
;; identities only and never authorize a later dereference into the old store.
(defstruct OwnershipNormalizedBody
  (body own.OwnershipBody)
  (nodes (__tl_dyn-array NormalizeNode))
  (binders (__tl_dyn-array NormalizeBinder))
  (root typed.TypedOccurrenceId)
  (return-type i64)
  (charged-records i64)
  (charged-work i64)
  (charged-bytes i64)
  (deferred OwnershipNormalizeDeferred)
  ;; The typed records of the global binders some loan borrows: only such a
  ;; global can conflict with a call's effect on it
  ;; (`OwnershipNormalizeGlobalWrites`).
  (borrowed-globals (__tl_dyn-array i64))
  ;; The source expressions reading or copying a view a write went through
  ;; (its loan is exclusive): such a view shares the viewed storage, so
  ;; lowering binds it there instead of copying it.
  (mutable-views (__tl_dyn-array i64))
  ;; The `Invalidate`s that end a binder's storage (`normalize-retire!`), as
  ;; `block * 4294967296 + instruction`, unlike an invalidation the body makes.
  (storage-ends (__tl_dyn-array i64))
  ;; The arena lender lane (`normalize-lenders!`), Clear without a site.
  (lenders OwnershipNormalizedLenders))

(defstruct NormalizeState
  (body own.OwnershipBody)
  (classes (__tl_dyn-array OwnershipNormalizeTypeClass))
  (class-types (__tl_dyn-array i64))
  ;; Per body type: 0 value, 1 shared reference, 2 mutable reference.
  (type-references (__tl_dyn-array i64))
  ;; Per body type: its class owns a cleanup obligation.
  (type-cleanups (__tl_dyn-array bool))
  ;; Reference transport, solved after the walk: a direct loan a reference
  ;; place may hold, a flow of one reference place into another, and a use of a
  ;; reference place at an instruction position (the block's instruction
  ;; count is its terminator).
  (origin-places (__tl_dyn-array i64))
  (origin-loans (__tl_dyn-array i64))
  (flow-from (__tl_dyn-array i64))
  (flow-to (__tl_dyn-array i64))
  (use-blocks (__tl_dyn-array i64))
  (use-indices (__tl_dyn-array i64))
  (use-places (__tl_dyn-array i64))
  ;; Reborrow loans whose parent is the single solved origin of `place`.
  (reborrow-loans (__tl_dyn-array i64))
  (reborrow-places (__tl_dyn-array i64))
  ;; A reference parameter's referent is outside the body: it is a synthetic
  ;; initialized place borrowed once at entry, so reborrows through the
  ;; parameter are checked like any other loan.
  (parameter-loans (__tl_dyn-array i64))
  ;; The binder name of each parameter referent, for diagnostics, and the
  ;; reference binder's place (a `Deref` of it is the referent).
  (referent-places (__tl_dyn-array i64))
  (referent-names (__tl_dyn-array i64))
  (referent-binders (__tl_dyn-array i64))
  ;; A local reference binder initialized directly from one borrow, and that
  ;; loan: a `Deref` of the binder is the loan's place, reached through the
  ;; loan. Each dereference is rechecked once origins are solved: the binder's
  ;; origin must be exactly that loan (a reassigned, joined or copied-into
  ;; reference is outside the subset).
  (local-referents (__tl_dyn-array i64))
  (local-referent-loans (__tl_dyn-array i64))
  (deref-places (__tl_dyn-array i64))
  (deref-loans (__tl_dyn-array i64))
  ;; Shared reservation loans of two-phase mutable borrows: a conflict at the
  ;; reservation is reported as the mutable borrow it reserves.
  (reservation-loans (__tl_dyn-array i64))
  ;; Product shapes by class key; keys this body projects take their shape.
  (products (__tl_dyn-array OwnershipNormalizeProduct))
  (variances OwnershipNormalizeVariances)
  (global-writes OwnershipNormalizeGlobalWrites)
  ;; The places of the global binders the write table names, by typed binder
  ;; record, resolved before the walk (`normalize-global-places!`).
  (global-binders (__tl_dyn-array i64))
  (global-places (__tl_dyn-array i64))
  ;; Each global assignment a call made: the global's place, the call's
  ;; source position, and its effect-graph callee and global.
  (effect-places (__tl_dyn-array i64))
  (effect-sources (__tl_dyn-array own.OwnershipSource))
  (effect-callees (__tl_dyn-array i64))
  (effect-globals (__tl_dyn-array i64))
  ;; Each probe of a still unknown effect: its marker place (a fresh scalar
  ;; read at the call), the global's place, the nodes and the call's source.
  (probe-places (__tl_dyn-array i64))
  (probe-targets (__tl_dyn-array i64))
  (probe-callees (__tl_dyn-array i64))
  (probe-globals (__tl_dyn-array i64))
  (probe-sources (__tl_dyn-array own.OwnershipSource))
  (projected (__tl_dyn-array bool))
  ;; The class key of each body type (-1 for primitives) and the field name id
  ;; of each place (-1 for a root).
  (type-keys (__tl_dyn-array i64))
  (field-names (__tl_dyn-array i64))
  ;; The route of the last formed place: the parameter entry loan its accesses
  ;; go through and the reference binder they use, or -1 for an owned place.
  (formed-loan i64)
  (formed-binder i64)
  ;; A view-alias binder the last formed place was reached through where its
  ;; binding may still reach (`normalize-view-own!`), or -1.
  (formed-view i64)
  ;; Whether the last formed place is a part the checker cannot name, and
  ;; the owned box whose contents it lies in (-1 for none): moving it out
  ;; consumes that box.
  (formed-indexed bool)
  (formed-box i64)
  ;; Whether the last formed place went through a fixed-array element, and the
  ;; flag the place walk sets while forming it.
  (formed-fixed bool)
  (walk-fixed bool)
  ;; The outermost owned box the place walk entered the contents of, for
  ;; `formed-box`.
  (walk-box i64)
  ;; By class key, the contents' typed type of an owned box this body
  ;; dereferences (else -1): its contents are its one field, so their parts
  ;; have places of their own as a tuple's do (`normalize-box-contents!`).
  (box-contents (__tl_dyn-array i64))
  ;; The position of the arm pattern being walked when it takes its enum
  ;; owner's shell over (`normalize-shell-taken!`), or -1.
  (arm-shell i64)
  ;; Bindings recorded by match patterns awaiting their arm's block, and
  ;; for each position in owned box contents that box (else -1).
  (pattern-binders (__tl_dyn-array typed.TypedBinderId))
  (pattern-positions (__tl_dyn-array i64))
  (pattern-boxes (__tl_dyn-array i64))
  ;; For a binder without a position, the reference place it derives from:
  ;; the scrutinee of a borrowed match, or a slice pattern's reference.
  (pattern-sources (__tl_dyn-array i64))
  ;; What consumes the value being walked, for a move-out diagnostic's wording
  ;; (`OwnershipMoveOutDiagnostic.context`).
  (move-context i64)
  ;; Two-phase mutable call borrows awaiting activation at their call: the
  ;; reservation loan, the borrowed place, the reference temporary and the
  ;; borrow's provenance. A call activates the entries it pushed.
  (reserved-loans (__tl_dyn-array i64))
  (reserved-places (__tl_dyn-array i64))
  (reserved-results (__tl_dyn-array i64))
  (reserved-sources (__tl_dyn-array own.OwnershipSource))
  ;; The child loan of an implicit reborrow of a mutable-reference binder (its
  ;; reservation is a shared loan of the binder itself, so the binder cannot
  ;; be reassigned before the call), or -1 for an explicit `(&mut place)`.
  (reserved-children (__tl_dyn-array i64))
  ;; The entry loan a reservation of a place behind a parameter reborrows, or -1.
  (reserved-parents (__tl_dyn-array i64))
  (reserved-count i64)
  ;; Occurrence-indexed tables, one cell per typed occurrence handle index (0
  ;; when absent): whether the occurrence was loaded, and 1 + the index of its
  ;; retained node. A node is found by its handle; a scan over every earlier
  ;; node per node made normalization quadratic in the body's size.
  (seen (__tl_dyn-array i64))
  (retained-at (__tl_dyn-array i64))
  (nodes (__tl_dyn-array NormalizeNode))
  (binders (__tl_dyn-array NormalizeBinder))
  (limits OwnershipNormalizeLimits)
  (records i64)
  (work i64)
  (bytes i64)
  (return-type i64)
  (break-target i64)
  (continue-target i64)
  ;; Live lengths of the growing arrays (see `normalize-reserve!`): places
  ;; with their field names, locals, blocks with their instruction counts,
  ;; loans, nodes, seen occurrences, and the use, flow and origin notes.
  (place-count i64)
  (local-count i64)
  ;; The locals of module values referenced by the body.
  (global-locals (__tl_dyn-array i64))
  (block-count i64)
  (instruction-counts (__tl_dyn-array i64))
  (loan-count i64)
  (node-count i64)
  (seen-count i64)
  (use-count i64)
  (flow-count i64)
  (origin-count i64)
  ;; The block a place is being formed in (-1 outside a formation), and each
  ;; reference place dereferenced outside the parameter and local referent
  ;; subsets with the synthetic place standing for its referent.
  (form-block i64)
  (opaque-binders (__tl_dyn-array i64))
  (opaque-places (__tl_dyn-array i64))
  ;; Parallel: the kind of the reference each stands behind (1 shared, 2
  ;; mutable), which an unnamed element's place does not tell.
  (opaque-kinds (__tl_dyn-array i64))
  ;; Parallel: the loan the reference each stands behind was read through
  ;; when its place was last formed by a writable path, -1 when that
  ;; reference is owned, or -2 when it was reached through a view
  ;; (`opaque-route-loans`), which keeps its own path. An exclusive access of the referent writes that reference first
  ;; (`normalize-write-prefix!`).
  (opaque-prefix-loans (__tl_dyn-array i64))
  ;; The instant loans `normalize-write-prefix!` issued, with the loan of the
  ;; access each stands before: a store's reports as that assignment.
  (prefix-loans (__tl_dyn-array i64))
  (prefix-triggers (__tl_dyn-array i64))
  ;; The loans `normalize-access-referents!` issued for an opaque referent:
  ;; each spans only its own issue.
  (referent-access-loans (__tl_dyn-array i64))
  ;; Opaque-referent loans not yet issued: each is issued just before its
  ;; first access or reborrow, so it spans only that access.
  (deferred-loans (__tl_dyn-array i64))
  ;; Type-based regions (`normalize-solve-origins!`). Per place: the typed type
  ;; record its value has (-1 unknown), the reference place whose referent a
  ;; synthetic place stands for (-1 none), and the place whose region nodes it
  ;; uses (-1: its own root's).
  (place-typed (__tl_dyn-array i64))
  (place-deref (__tl_dyn-array i64))
  (region-roots (__tl_dyn-array i64))
  ;; Each call: its callee signature's typed type record, its operand places
  ;; (callee first when indirect), result place and whether it is indirect.
  (call-sigs NormalizeI64s)
  (call-starts NormalizeI64s)
  (call-counts NormalizeI64s)
  (call-operands NormalizeI64s)
  (call-results NormalizeI64s)
  (call-indirect NormalizeBools)
  ;; Places holding a returned value, and the place whose use at every return
  ;; demands the signature's (universal) regions.
  (return-places NormalizeI64s)
  (exit-holder i64)
  ;; Per flow edge, its two places before rooting (their types line the
  ;; regions up, `normalize-region-edges`).
  (flow-from-place (__tl_dyn-array i64))
  (flow-to-place (__tl_dyn-array i64))
  ;; Per flow edge: an outlives edge (a reborrow keeps the loans of the
  ;; reference it went through live) rather than a flow of the reference
  ;; itself. Outlives edges extend liveness only; the loans a reference points
  ;; into (reborrow parents, dereference checks) follow plain flows.
  (flow-outlives (__tl_dyn-array bool))
  ;; Per flow edge: the flow of a borrowed place's own loans into the
  ;; reference to it (a reference to a place holding references keeps those
  ;; loans too). Such loans are the referent's contents, not where the
  ;; reference points, so the dereference identity check ignores them.
  (flow-contents (__tl_dyn-array bool))
  ;; Indexed by flow, allocated only through the last pattern view binding.
  (pattern-view-flows (__tl_dyn-array bool))
  ;; Loans lending an array to an element store `(set! (array-ref a i) v)`: a
  ;; conflict there is reported as the assignment it is.
  (store-loans (__tl_dyn-array i64))
  ;; Cleanup owners and stored binders in scope, innermost last
  ;; (`owner-count` live entries): the binder place, its kind (1 a `let`
  ;; owner, 2 a `with` owner, 5 an `:invalidate` brand, 6 a move-aware `with`
  ;; owner, 8 a binder's storage, whose scope ends with Rust's
  ;; `StorageDead`), the loop depth it was bound at and, for a `let`
  ;; owner, its whole-discharge marker: a scalar set when the owner moves out
  ;; whole (moving its fields one by one does not discharge it). A binder's
  ;; storage entry comes before its owner entry. `loop-depth` counts the loop
  ;; bodies around the walk.
  (owner-places (__tl_dyn-array i64))
  (owner-kinds (__tl_dyn-array i64))
  (owner-depths (__tl_dyn-array i64))
  (owner-markers (__tl_dyn-array i64))
  (owner-count i64)
  (loop-depth i64)
  ;; Exit checks: the block and the checked place (origin solving later
  ;; inserts uses, so instruction indices move; one exit per block checks a
  ;; place once), the owner place, the check (0 the owner is empty, 1 its
  ;; marker is clear, 2 a `with` owner is present) and the exit kind (see
  ;; `OwnershipObligationDiagnostic`).
  (exit-blocks (__tl_dyn-array i64))
  (exit-places (__tl_dyn-array i64))
  (exit-owners (__tl_dyn-array i64))
  (exit-checks (__tl_dyn-array i64))
  (exit-kinds (__tl_dyn-array i64))
  ;; Places holding a value moved whole out of a `let` owner (-1 once
  ;; consumed): the obligation travels with the value to its consumer. The
  ;; owner's name and the move's source accompany it.
  (obligation-values (__tl_dyn-array i64))
  (obligation-names (__tl_dyn-array i64))
  (obligation-sources (__tl_dyn-array own.OwnershipSource))
  ;; Parallel to `store-loans`: the literal element index a store writes
  ;; (`(set! (array-ref a 0) v)`), or -1; diagnostics name the element.
  (store-elements (__tl_dyn-array i64))
  ;; Parallel to `exit-blocks`: the atomic arena owner place a release check
  ;; guards (exits 6 and 7), or -1.
  (exit-arenas (__tl_dyn-array i64))
  ;; Atomic arena owner places with a thread-users marker: a scalar local,
  ;; empty at entry, set when a value of the owner's region crosses threads.
  (thread-owners (__tl_dyn-array i64))
  (thread-markers (__tl_dyn-array i64))
  ;; Places of structs discharged only whole that a part moved out of, each
  ;; with a scalar local, empty at entry, set by such a part move and cleared
  ;; when the struct (or a place holding it) moves out whole: moving every
  ;; part out leaves the struct as empty as a whole move, but its hook never
  ;; ran (`normalize-whole-parts!`).
  (whole-places (__tl_dyn-array i64))
  (whole-markers (__tl_dyn-array i64))
  ;; The places the tails of the control-flow store receiver being walked
  ;; selected (form 150), formed but not yet borrowed (see
  ;; `normalize-receiver-store!`), and how many such receivers are open.
  (receiver-targets (__tl_dyn-array NormalizeDeferredReceiver))
  (receiver-depth i64)
  ;; The loans of views (shared borrows a by-value read through a reference
  ;; makes, `normalize-borrow!`): each stays shared unless a write goes through
  ;; it (`normalize-exclusive-ok`).
  (view-loans (__tl_dyn-array i64))
  ;; The expressions that read a view or copy one, with the view's loan: one
  ;; whose loan ends exclusive is a mutable view (`mutable-views`).
  (view-site-loans (__tl_dyn-array i64))
  (view-site-exprs (__tl_dyn-array i64))
  ;; Opaque-referent loans of a `&mut` reached through a shared loan: shared,
  ;; and a write through one writes through that shared reference.
  (downgraded-loans (__tl_dyn-array i64))
  ;; Opaque-referent loans of a `&mut` reached through a view's loan, with that
  ;; loan: a write through the referent writes through the view. A key
  ;; `-2 - place` names a binder of a borrowed match on a fresh view, with that
  ;; view's loan: the binding is a view of its part, reached through that loan.
  (opaque-route-loans (__tl_dyn-array i64))
  (opaque-route-parents (__tl_dyn-array i64))
  ;; Places other than binders holding a `&mut` moved out of a routed binder
  ;; (`normalize-carry-route!`), -1 once it has moved on.
  (route-temps (__tl_dyn-array i64))
  ;; 1 + the index of the binder of each typed binder handle index, and of
  ;; each place (0 when absent): a binder is found without a scan.
  (binder-slots NormalizeTable)
  (binder-places NormalizeTable)
  ;; Per typed type record index `i`: cell `2i` holds 1 + the body type
  ;; `normalize-type!` gave it (0 when not yet given), and cell `2i + 1` the
  ;; record's serial then.
  (type-results NormalizeTable)
  ;; The live length of `body.types` and its columns `type-keys`,
  ;; `type-references` and `type-cleanups`, which keep spare capacity.
  (type-count i64)
  ;; The live length of `binders`, which keeps spare capacity.
  (binder-count i64)
  ;; The live length of the `pattern-` columns, which keep spare capacity.
  (pattern-count i64)
  ;; The body's occurrence count: the node, place and local arrays first grow
  ;; to room for about one each (`normalize-reserve-room!`).
  (occurrences i64)
  ;; Per typed place, as `normalize-projected!` fetched it: its handle and
  ;; step (`normalize-place-step-of!`).
  (place-memo-ids (__tl_dyn-array typed.TypedHandle))
  (place-memo-steps (__tl_dyn-array NormalizePlaceStep))
  ;; The parameters and temporaries, whose storage ends with the call (#8890;
  ;; a temporary in a block's result position is still read after the block,
  ;; by the form it is lent to), how many retirements of a binder's storage
  ;; are recorded among the uses, and where each of a borrowed binder landed
  ;; (`normalize-insert-loan-uses!`).
  (function-places (__tl_dyn-array i64))
  (retire-count i64)
  (retired-blocks NormalizeI64s)
  (retired-indices NormalizeI64s)
  ;; Non-view-alias region-tagged binders that own frame storage (#9288):
  ;; retiring one also retires any synthetic opaque referent projected from it.
  (frame-view-places (__tl_dyn-array i64))
  ;; View-alias binders whose declaring scope is tracked for retirement only if
  ;; a later reassignment moves them into `frame-view-places`.
  (view-alias-places (__tl_dyn-array i64))
  ;; Where each of `view-alias-places` was bound: its block and instruction.
  (view-alias-blocks (__tl_dyn-array i64))
  (view-alias-indices (__tl_dyn-array i64))
  ;; Reassignments of view-alias binders, as positions (`normalize-view-paths!`,
  ;; #10400): the binder, its block and instruction, and whether the binder's
  ;; value from there on is surely its own frame's (1: a walked `set!`) or
  ;; only may be (0: the condition block of a loop whose body reassigns it,
  ;; standing for the back edge not formed yet).
  (view-reassign-places (__tl_dyn-array i64))
  (view-reassign-blocks (__tl_dyn-array i64))
  (view-reassign-indices (__tl_dyn-array i64))
  (view-reassign-kills (__tl_dyn-array i64))
  ;; View-alias binders stored into or mutably borrowed through where they
  ;; may still view their referent (`formed-view`): if a binder is reassigned
  ;; anywhere in its scope, what is stored there may land in the viewed
  ;; memory (#10693).
  (view-written-binders (__tl_dyn-array i64))
  ;; Separate non-retired arena referent place for each arena-tagged `Box`
  ;; binder dereferenced directly (`normalize-arena-box-referent!`).
  (arena-box-binders (__tl_dyn-array i64))
  (arena-box-places (__tl_dyn-array i64))
  ;; Lender authority loans, each plus 1 (`normalize-authority!`): a scoped
  ;; arena's and an owner creation's at twice its committed occurrence, an
  ;; `:invalidate` parameter's at twice its binder plus 1.
  (arena-loans NormalizeTable)
  ;; Per `ArenaEnd` sentinel place, the ended binder's place plus 1; per
  ;; `with` owner place whose cleanup is an `ArenaEnd`, -1.
  (arena-ends NormalizeTable))

(define (normalize-charge!
  [state : (&mut state NormalizeState)]
  [records : i64]
  [work : i64]
  [bytes : i64]) : NormalizeUnit
  (if (and
    (>= records 0)
    (>= work 0)
    (>= bytes 0)
    (<= records (- state.limits.records state.records))
    (<= work (- state.limits.work state.work))
    (<= bytes (- state.limits.source-bytes state.bytes)))
    (begin
      (set! state.records (+ state.records records))
      (set! state.work (+ state.work work))
      (set! state.bytes (+ state.bytes bytes))
      (NormalizeUnit.Ok unit))
    (normalize-unit-resource)))

(define (normalize-source-copy!
  [state : (&mut state NormalizeState)]
  [source : (& source own.OwnershipSource)]) : NormalizeSource
  ;; `normalize-source-charge!`
  (let
    [bytes : i64
      (+ source.path.bytes (own.ownership-expansion-bytes source.expansion))]
    (try (normalize-charge! state 1 bytes bytes))
    (normalize-source-clone source)))

;; Validate the source once before copying. For valid provenance, account for
;; each copy and the following records in one charge. For invalid provenance,
;; the first copy's charge can still report exhaustion before the error.
(define (normalize-source-copies-charge!
  [state : (&mut state NormalizeState)]
  [source : (& source own.OwnershipSource)]
  [copies : i64]
  [records : i64]
  [work : i64]) : NormalizeUnit
  (let
    [bytes : i64
      (+ source.path.bytes (own.ownership-expansion-bytes source.expansion))]
    (if (own.ownership-source-valid? source)
      (normalize-charge!
        state
        (+ copies records)
        (+ (* copies bytes) work)
        (* copies bytes))
      (begin
        (try (normalize-charge! state 1 bytes bytes))
        (normalize-unit-structural
          "ownership normalization: invalid provenance")))))

;; One record and the path's and expansion's bytes, as one charge: work only
;; grows, so the sum runs out exactly when either part would.
(define (normalize-source-charge!
  [state : (&mut state NormalizeState)]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [bytes : i64
      (+ source.path.bytes (own.ownership-expansion-bytes source.expansion))]
    (normalize-charge! state 1 bytes bytes)))

(define (normalize-source-clone [source : (& source own.OwnershipSource)]) : NormalizeSource
  (if (own.ownership-source-valid? source)
    (NormalizeSource.Ok (own.ownership-source-copy source))
    (NormalizeSource.Err
      (box
        (OwnershipNormalizeFailure.Structural
          "ownership normalization: invalid provenance")))))

;; Copies of provenance the state itself holds: the charge mutates the state,
;; so the source is measured and copied through separate borrows.
(define (normalize-place-source-copy!
  [state : (&mut state NormalizeState)]
  [place : i64]) : NormalizeSource
  (let
    [measured : own.OwnershipSource
      (try
        (normalize-source-clone (& (array-ref state.body.places place).source)))]
    (try (normalize-source-charge! state (& measured)))
    (NormalizeSource.Ok measured)))

(define (normalize-loan-source-copy!
  [state : (&mut state NormalizeState)]
  [loan : i64]) : NormalizeSource
  (let
    [measured : own.OwnershipSource
      (try
        (normalize-source-clone (& (array-ref state.body.loans loan).source)))]
    (try (normalize-source-charge! state (& measured)))
    (NormalizeSource.Ok measured)))

(define (normalize-node-source-copy!
  [state : (&mut state NormalizeState)]
  [node : i64]) : NormalizeSource
  (let
    [measured : own.OwnershipSource
      (try (normalize-source-clone (& (array-ref state.nodes node).source)))]
    (try (normalize-source-charge! state (& measured)))
    (NormalizeSource.Ok measured)))

(define (normalize-header!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]) : NormalizeHeaderResult
  (let
    [record-index : i64 -1]
    [record-serial : u64 (cast 0 : u64)]
    [header : NormalizeHeader
      (match (typed.typed-occurrence-get! store lease id)
        [(typed.TypedNodeResult.Ok node)
          (let
            [_category : unit
              (match (& node.category)
                [(typed.TypedOccurrenceCategory.Value) unit]
                [_
                  (match (& node.operation)
                    [(typed.TypedOperation.FormPlace _) unit]
                    ;; ArenaScope (as Sequence) takes this arm.
                    [_
                      (return
                        (normalize-header-unsupported
                          "ownership normalization: place formation requires representation semantics"))])])]
            [operation : NormalizeOperation
              (let
                [operation : NormalizeOperation
                  (try (normalize-operation state (& node.operation)))]
                (match (& operation)
                  ;; A generated return is a `try` propagating its failure.
                  [(NormalizeOperation.Return _)
                    (NormalizeOperation.Return
                      (match (& node.syntax)
                        [(typed.TypedSyntax.Generated) true]
                        [_ false]))]
                  [_ operation]))]
            [expression : i64
              (match (& node.syntax)
                [(typed.TypedSyntax.Source expression) expression]
                [(typed.TypedSyntax.Generated) -1])]
            ;; Only a call's record is read once the view ends.
            (match (& node.operation)
              [(typed.TypedOperation.Call record)
                (set! record-index record.handle.index)
                (set! record-serial record.handle.serial)]
              ;; ArenaScope (as Sequence) takes this arm.
              [_ unit])
            (when
              (< record-index 0)
              (return
                (NormalizeHeaderResult.Ok
                  (NormalizeHeader
                    (typed.TypedTypeId (normalize-handle-copy node.type.handle))
                    (typed.TypedOriginId
                      (normalize-handle-copy node.origin.handle))
                    operation
                    node.child-count
                    expression))))
            (NormalizeHeader
              (typed.TypedTypeId (normalize-handle-copy node.type.handle))
              (typed.TypedOriginId (normalize-handle-copy node.origin.handle))
              operation
              node.child-count
              expression))]
        [(typed.TypedNodeResult.Err error)
          (return (normalize-header-typed error))])]
    (NormalizeHeaderResult.Ok
      (NormalizeHeader
        header.type
        header.origin
        (try
          (normalize-call-operation!
            store
            lease
            (typed.TypedCallId
              (typed.TypedHandle
                (normalize-body-copy lease.body)
                record-index
                record-serial))))
        header.children
        header.expression))))

(define (normalize-call-operation!
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [record : typed.TypedCallId]) : NormalizeOperationResult
  ;; The call's occurrence, fetched again here once, gives the same record
  ;; (the store does not change while a body normalizes).
  (match (typed.typed-call-get! store lease record)
    [(typed.TypedCallView.Ok call)
      (let
        [key : i64
          (match (& call.kind)
            [(or (typed.TypedCallKind.Declared key)
                 (typed.TypedCallKind.Foreign key)
                 (typed.TypedCallKind.Discharge key)
                 (typed.TypedCallKind.ArenaOwner key))
              key]
            [_ -1])]
        ;; A call through a function value has the callee as child 0.
        [indirect? : bool
          (match (& call.kind)
            [(typed.TypedCallKind.Indirect _) true]
            [_ false])]
        ;; A constructor takes owners over into its value, as the declared
        ;; cleanup function discharges them; any other function takes an
        ;; owner passed by value over into its parameter, which owns its
        ;; obligation (SPEC 4.7.1). A foreign function only borrows.
        [discharge? : bool
          (match (& call.kind)
            [(or (typed.TypedCallKind.Declared _)
                 (typed.TypedCallKind.Indirect _)
                 (typed.TypedCallKind.Discharge _)
                 (typed.TypedCallKind.Construct))
              true]
            [_ false])]
        ;; The call's children: its arguments, after the callee if any.
        [count : i64
          (if indirect?
            (+ call.argument-count 1)
            call.argument-count)]
        [signature-index : i64 call.signature.handle.index]
        (NormalizeOperationResult.Ok
          (NormalizeOperation.Call
            key
            count
            discharge?
            indirect?
            signature-index
            record.handle.index)))]
    [(typed.TypedCallView.Err error)
      (NormalizeOperationResult.Err
        (box (OwnershipNormalizeFailure.Typed error)))]))

(define (normalize-node!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]) : NormalizeNodeResult
  (let
    [header : NormalizeHeader (try (normalize-header! state store lease id))]
    (unless
      (and
        (>= header.children 0)
        (<= header.children (- state.limits.records 2)))
      (return (normalize-node-resource)))
    (when
      (< id.handle.index 0)
      (return
        (normalize-node-structural
          "ownership normalization: invalid occurrence handle")))
    (normalize-handle-reserve! state.seen id.handle.index)
    (when
      (!= (array-ref state.seen id.handle.index) 0)
      (return
        (normalize-node-structural
          "ownership normalization: executable occurrence has multiple parents")))
    (try
      (normalize-charge! state (+ 2 header.children) (+ 1 header.children) 0))
    (set! (array-ref state.seen id.handle.index) 1)
    (set! state.seen-count (+ state.seen-count 1))
    (let
      [type : i64 (try (normalize-type! state store lease header.type))]
      [source : own.OwnershipSource
        (match (typed.typed-origin-get! store lease header.origin)
          [(typed.TypedOriginView.Ok source)
            (try (normalize-source-copy! state source))]
          [(typed.TypedOriginView.Err error)
            (return (normalize-node-typed error))])]
      [children : (__tl_dyn-array typed.TypedOccurrenceId)
        (__tl_make-array typed.TypedOccurrenceId header.children)]
      (when
        (> header.children 0)
        (match (typed.typed-children-copy-into!
          store
          lease
          (& id)
          (&mut children)
          header.children)
          [(typed.TypedResult.Ok _) unit]
          [(typed.TypedResult.Err error) (return (normalize-node-typed error))]))
      (NormalizeNodeResult.Ok
        (NormalizeNode
          (normalize-handle-copy id.handle)
          type
          source
          header.operation
          children
          -1
          (normalize-no-i64s)
          header.type.handle.index
          header.expression)))))

(define (normalize-place-id [state : (& state NormalizeState)] [index : i64]) : own.OwnershipPlaceId
  (own.OwnershipPlaceId (normalize-body-copy state.body.id) index))

(define (normalize-block-id [state : (& state NormalizeState)] [index : i64]) : own.OwnershipBlockId
  (own.OwnershipBlockId (normalize-body-copy state.body.id) index))

(define (normalize-loan-id [state : (& state NormalizeState)] [index : i64]) : own.OwnershipLoanId
  (own.OwnershipLoanId (normalize-body-copy state.body.id) index))

(define (normalize-local!
  [state : (&mut state NormalizeState)]
  [type : i64]
  [parameter? : bool]
  [source : (& source own.OwnershipSource)]) : NormalizeInt
  (let
    [index : i64 state.place-count]
    [local : i64 state.local-count]
    ;; Two copies of the source, then two records.
    [_source-charge : unit
      (try (normalize-source-copies-charge! state source 2 2 2))]
    (unless
      (normalize-storage-type? (& state) type)
      (return
        (normalize-int-structural
          "ownership normalization: exit cannot have storage")))
    (normalize-reserve-room!
      state.body.locals
      local
      (normalize-place-room (& state))
      own.OwnershipLocal)
    (let
      [_loc-slot : (&mut state own.OwnershipLocal)
        (&mut (array-ref state.body.locals local))]
      (set! _loc-slot.type.body.owner state.body.id.owner)
      (set! _loc-slot.type.body.generation state.body.id.generation)
      (set! _loc-slot.type.body.revision state.body.id.revision)
      (set! _loc-slot.type.index type)
      (set! _loc-slot.parameter? parameter?)
      (set! _loc-slot.source.path.id source.path.id)
      (set! _loc-slot.source.path.bytes source.path.bytes)
      (set! _loc-slot.source.line source.line)
      (set! _loc-slot.source.column source.column)
      (set! _loc-slot.source.expansion source.expansion))
    (set! state.local-count (+ local 1))
    (when
      (or
        (>= index (array-length state.body.places))
        (>= index (array-length state.field-names))
        (>= index (array-length state.place-typed))
        (>= index (array-length state.place-deref))
        (>= index (array-length state.region-roots)))
      (normalize-place-grow! state))
    (let
      [_place-slot : (&mut state own.OwnershipPlace)
        (&mut (array-ref state.body.places index))]
      (set! _place-slot.local.body.owner state.body.id.owner)
      (set! _place-slot.local.body.generation state.body.id.generation)
      (set! _place-slot.local.body.revision state.body.id.revision)
      (set! _place-slot.local.index local)
      (set! _place-slot.type.body.owner state.body.id.owner)
      (set! _place-slot.type.body.generation state.body.id.generation)
      (set! _place-slot.type.body.revision state.body.id.revision)
      (set! _place-slot.type.index type)
      (set! _place-slot.projection own.OwnershipProjection.Root)
      (set! _place-slot.source.path.id source.path.id)
      (set! _place-slot.source.path.bytes source.path.bytes)
      (set! _place-slot.source.line source.line)
      (set! _place-slot.source.column source.column)
      (set! _place-slot.source.expansion source.expansion))
    (set! (array-ref state.field-names index) -1)
    (set! (array-ref state.place-typed index) -1)
    (set! (array-ref state.place-deref index) -1)
    (set! (array-ref state.region-roots index) -1)
    (set! state.place-count (+ index 1))
    (NormalizeInt.Ok index)))

(define (normalize-block!
  [state : (&mut state NormalizeState)]
  [source : (& source own.OwnershipSource)]) : NormalizeInt
  (let
    [index : i64 state.block-count]
    ;; The copy, then two records.
    [_source-charge : unit
      (try (normalize-source-copies-charge! state source 1 2 2))]
    [copy : own.OwnershipSource (own.ownership-source-copy source)]
    ;; About one block per four occurrences.
    (normalize-reserve-room!
      state.body.blocks
      index
      (+ (/ state.occurrences 4) 4)
      own.OwnershipBlock)
    (normalize-reserve-i64! state.instruction-counts index)
    (set!
      (array-ref state.body.blocks index)
      (own.OwnershipBlock
        (normalize-no-instructions)
        own.OwnershipTerminator.Abort
        copy))
    (set! (array-ref state.instruction-counts index) 0)
    (set! state.block-count (+ index 1))
    (NormalizeInt.Ok index)))

;; An exclusive access of an opaque referent (a borrow or reborrow of an
;; exclusive loan of it, or a write through one) needs unique access to the
;; path it is reached by, as Rust's E0502, E0499 and E0506 do: the reference
;; holding it is borrowed exclusively for that instant, as a reborrow of the
;; loan it was read through when the place was formed, or directly when it is
;; owned or an opaque referent itself (whose own path is then reached the
;; same way). A live loan of the path then conflicts here, at the access
;; (#10326). A path through a shared or view loan keeps its own rules. A
;; deferred loan's issue only precedes the access, and the instant loans
;; `normalize-access-referents!` issues stand for a deeper access already
;; (they are listed before they are emitted).
(define (normalize-write-prefix!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [operation : (& operation own.OwnershipOperation)]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [loan : i64
      (match operation
        [(or (own.OwnershipOperation.Borrow id)
             (own.OwnershipOperation.Reborrow id))
          id.index]
        [(own.OwnershipOperation.AccessThrough id _ access)
          (match access
            [(own.OwnershipAccess.Write) id.index]
            [(own.OwnershipAccess.Read) -1])]
        [_ -1])]
    [index : i64 0]
    [found : i64 -1]
    (when
      (or
        (< loan 0)
        (not
          (own.ownership-loan-exclusive? (& (array-ref state.body.loans loan))))
        (normalize-i64-member? (& state.deferred-loans) loan)
        (normalize-i64-member? (& state.referent-access-loans) loan)
        ;; Only an access reached through the reference itself: a direct
        ;; loan of the referent or a reborrow of one. A reborrow of a
        ;; reborrow goes through the reference binder that holds the first.
        (let
          [parent : i64
            (own.ownership-loan-parent (& (array-ref state.body.loans loan)))]
          (and
            (>= parent 0)
            (>=
              (own.ownership-loan-parent
                (& (array-ref state.body.loans parent)))
              0))))
      (return (NormalizeUnit.Ok unit)))
    ;; The referent itself or a part of it.
    (while (and (< found 0) (< index (array-length state.opaque-places)))
      (when
        (=
          (array-ref state.opaque-places index)
          (normalize-place-root
            (& state)
            (array-ref state.body.loans loan).place.index))
        (set! found index))
      (set! index (+ index 1)))
    (when (< found 0) (return (NormalizeUnit.Ok unit)))
    (let
      [prefix : i64 (array-ref state.opaque-prefix-loans found)]
      [holder : i64 (array-ref state.opaque-binders found)]
      [instant : i64 state.loan-count]
      ;; A holder in a reassigned view binder's own place (a field of it,
      ;; not the binder, whose referent is its view's) was reached by its own
      ;; route (`normalize-view-own!`): it is that binder's storage.
      [direct? : bool
        (or
          (= prefix -1)
          (and
            (>= prefix 0)
            (normalize-i64-member?
              (& state.opaque-places)
              (array-ref state.body.loans prefix).place.index))
          (and
            (= prefix -2)
            (!= (normalize-place-root (& state) holder) holder)
            (normalize-i64-member?
              (& state.view-reassign-places)
              (normalize-place-root (& state) holder))))]
      (when
        (not
          (or
            direct?
            (and
              (>= prefix 0)
              (own.ownership-loan-exclusive?
                (& (array-ref state.body.loans prefix))))))
        (return (NormalizeUnit.Ok unit)))
      (try (normalize-charge! state 1 1 0))
      (normalize-loan-append!
        state
        (own.OwnershipLoan
          (normalize-place-id (& state) holder)
          own.OwnershipLoanKind.Exclusive
          (if direct?
            own.OwnershipLoanOrigin.Direct
            (own.OwnershipLoanOrigin.Parent
              (normalize-loan-id (& state) prefix)))
          (own.ownership-source-copy source)))
      (normalize-push! state.prefix-loans instant)
      (normalize-push! state.prefix-triggers loan)
      ;; Emitted before it is an instant loan, so an opaque holder's own
      ;; path is reached.
      (try
        (normalize-emit!
          state
          block
          (if direct?
            (own.OwnershipOperation.Borrow
              (normalize-loan-id (& state) instant))
            (own.OwnershipOperation.Reborrow
              (normalize-loan-id (& state) instant)))
          source))
      (normalize-push! state.referent-access-loans instant)
      (NormalizeUnit.Ok unit))))

(define (normalize-emit!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [operation : own.OwnershipOperation]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [_deferred : unit
      (match (& operation)
        [(own.OwnershipOperation.AccessThrough loan _ access)
          (try
            (normalize-issue-deferred!
              state
              block
              loan.index
              (match access
                [(own.OwnershipAccess.Write) true]
                [(own.OwnershipAccess.Read) false])))]
        [_ unit])]
    [_prefix : unit
      (try (normalize-write-prefix! state block (& operation) source))]
    ;; The copy, then the instruction's record.
    [_source-charge : unit
      (try (normalize-source-copies-charge! state source 1 1 1))]
    [copy : own.OwnershipSource (own.ownership-source-copy source)]
    [index : i64 (array-ref state.instruction-counts block)]
    ;; A reference read here is a use of every loan its origin may hold; a
    ;; reference copied or moved also flows that origin into its destination.
    [used : i64
      (match (& operation)
        [(own.OwnershipOperation.Read place) place.index]
        [(or (own.OwnershipOperation.Copy source _)
             (own.OwnershipOperation.Move source _))
          source.index]
        [(own.OwnershipOperation.Consume place) place.index]
        [_ -1])]
    ;; A move out leaves the structs discharged only whole that held it
    ;; partly moved (`normalize-whole-parts!`).
    [moved : i64
      (match (& operation)
        [(or (own.OwnershipOperation.Move source _)
             (own.OwnershipOperation.Consume source))
          source.index]
        [_ -1])]
    [flowed : i64
      (match (& operation)
        [(or (own.OwnershipOperation.Copy _ dest)
             (own.OwnershipOperation.Move _ dest))
          dest.index]
        [_ -1])]
    (when
      (>= used 0)
      (try (normalize-note-use! state block index used))
      (when (>= flowed 0) (try (normalize-note-flow! state used flowed))))
    ;; `normalize-instruction-append!`, inline: the instruction is built in
    ;; its cell rather than passed on.
    (if (< index 2)
      (__tl_array-push!
        (array-ref state.body.blocks block).instructions
        (own.OwnershipInstruction operation copy))
      (begin
        (normalize-reserve!
          (array-ref state.body.blocks block).instructions
          index
          own.OwnershipInstruction)
        (set!
          (array-ref (array-ref state.body.blocks block).instructions index)
          (own.OwnershipInstruction operation copy))))
    (set! (array-ref state.instruction-counts block) (+ index 1))
    (if (>= moved 0)
      (normalize-whole-parts! state block moved source)
      (NormalizeUnit.Ok unit))))

;; `normalize-emit!` of a one-place operation, failing out of the caller.
(defmacro (normalize-emit-read!
  [state : Expr]
  [block : Expr]
  [place : Expr]
  [source : Expr]) : Expr
  `(try
    (normalize-emit!
      ,state
      ,block
      (own.OwnershipOperation.Read (normalize-place-id (& ,state) ,place))
      ,source)))

(defmacro (normalize-emit-assign!
  [state : Expr]
  [block : Expr]
  [place : Expr]
  [source : Expr]) : Expr
  `(try
    (normalize-emit!
      ,state
      ,block
      (own.OwnershipOperation.Assign (normalize-place-id (& ,state) ,place))
      ,source)))

(defmacro (normalize-emit-consume!
  [state : Expr]
  [block : Expr]
  [place : Expr]
  [source : Expr]) : Expr
  `(try
    (normalize-emit!
      ,state
      ,block
      (own.OwnershipOperation.Consume (normalize-place-id (& ,state) ,place))
      ,source)))

(defmacro (normalize-emit-invalidate!
  [state : Expr]
  [block : Expr]
  [place : Expr]
  [source : Expr]) : Expr
  `(try
    (normalize-emit!
      ,state
      ,block
      (own.OwnershipOperation.Invalidate (normalize-place-id (& ,state) ,place))
      ,source)))

;; The initialization check of a Copy destination about to be overwritten. The
;; overwrite reads nothing, so it demands none of the loans the old value
;; holds (as in Rust, where assigning to a reference variable does not use it);
;; the write itself still conflicts with every loan of the destination.
(define (normalize-emit-init-check!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [place : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [copy : own.OwnershipSource (try (normalize-source-copy! state source))]
    (try (normalize-charge! state 1 1 0))
    (normalize-instruction-append!
      state
      block
      (own.OwnershipInstruction
        (own.OwnershipOperation.Read (normalize-place-id (& state) place))
        copy))
    (NormalizeUnit.Ok unit)))

(define (normalize-terminate!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [term : own.OwnershipTerminator]) : NormalizeUnit
  (let
    [at : i64 (array-ref state.instruction-counts block)]
    [index : i64 0]
    (try (normalize-charge! state 1 1 0))
    ;; A returned reference is used at the exit edge.
    (match (& term)
      [(or (own.OwnershipTerminator.Return operands)
           (own.OwnershipTerminator.ReturnOwned operands))
        (while (< index (array-length operands.items))
          (try
            (normalize-note-use!
              state
              block
              at
              (array-ref operands.items index).index))
          (set! index (+ index 1)))]
      [_ unit])
    (set! (array-ref state.body.blocks block).terminator term)
    (NormalizeUnit.Ok unit)))

;; A negative block is an exit. Later syntactic children still normalize into
;; disconnected blocks so malformed or unsupported dead forms cannot certify.
(defstruct NormalizeValue
  (type i64)
  (place i64)
  (block i64))

(defenum NormalizeValueResult
  (Ok NormalizeValue)
  (Err (Box OwnershipNormalizeFailure)))

;; `NormalizeValueResult` failures (see `normalize-body-unsupported`).
(define (normalize-value-structural [message : String]) : NormalizeValueResult
  (NormalizeValueResult.Err
    (box (OwnershipNormalizeFailure.Structural message))))

(define (normalize-value-unsupported [message : String]) : NormalizeValueResult
  (NormalizeValueResult.Err
    (box (OwnershipNormalizeFailure.Unsupported message))))

(define (normalize-value-typed [error : typed.TypedError]) : NormalizeValueResult
  (NormalizeValueResult.Err (box (OwnershipNormalizeFailure.Typed error))))

(define (normalize-value-resource) : NormalizeValueResult
  (NormalizeValueResult.Err (box OwnershipNormalizeFailure.Resource)))

(define (normalize-value-move-out [diagnostic : OwnershipMoveOutDiagnostic]) : NormalizeValueResult
  (NormalizeValueResult.Err
    (box (OwnershipNormalizeFailure.MoveOut diagnostic))))

;; A value returned before a walk's end, built in place.
(define (normalize-value-ok [value : (& value NormalizeValue)]) : NormalizeValueResult
  (NormalizeValueResult.Ok (NormalizeValue value.type value.place value.block)))

;; An exit: the walk's value never exists.
(define (normalize-value-exit) : NormalizeValueResult
  (NormalizeValueResult.Ok (NormalizeValue 13 -1 -1)))

(defstruct NormalizeBinderHeader
  (type typed.TypedTypeId)
  (origin typed.TypedOriginId)
  (parameter? bool)
  ;; A module value: a permanent static place, initialized at entry and never
  ;; moved out of.
  (global? bool)
  (name i64)
  ;; As `NormalizeBinder.owner`.
  (owner i64)
  ;; An `:invalidate` parameter's lifetime, or -1.
  (lifetime i64))

(defenum NormalizeBinderHeaderResult
  (Ok NormalizeBinderHeader)
  (Err (Box OwnershipNormalizeFailure)))

(define (normalize-binder-header!
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedBinderId]) : NormalizeBinderHeaderResult
  (match (typed.typed-binder-get! store lease id)
    [(typed.TypedBinderView.Ok binder)
      (let
        [parameter? : bool
          (match (& binder.kind)
            [(typed.TypedBinderKind.Parameter) true]
            [(or (typed.TypedBinderKind.Local) (typed.TypedBinderKind.Owner _)
                 (typed.TypedBinderKind.WithOwner _)
                 (typed.TypedBinderKind.MoveAwareOwner _)
                 (typed.TypedBinderKind.Affine))
              false]
            [(or (typed.TypedBinderKind.InvalidateParameter _)
                 (typed.TypedBinderKind.OwnerParameter _))
              true]
            ;; Initialized by the first child of the place formed on it.
            [(or (typed.TypedBinderKind.Temporary)
                 (typed.TypedBinderKind.Global _))
              false]
            ;; A lambda body's captured value is in its environment at entry.
            [(typed.TypedBinderKind.Capture) true])]
        [global? : bool
          (match (& binder.kind)
            [(typed.TypedBinderKind.Global _) true]
            [_ false])]
        (NormalizeBinderHeaderResult.Ok
          (NormalizeBinderHeader
            (typed.TypedTypeId (normalize-handle-copy binder.type.handle))
            (typed.TypedOriginId (normalize-handle-copy binder.origin.handle))
            parameter?
            global?
            binder.name
            (match (& binder.kind)
              [(or (typed.TypedBinderKind.Owner declared?)
                   (typed.TypedBinderKind.OwnerParameter declared?))
                (if declared?
                  1
                  10)]
              [(typed.TypedBinderKind.WithOwner _) 2]
              [(typed.TypedBinderKind.Affine) 3]
              ;; Cleanup effects only (`normalize-owner-cleanup-writes!`).
              [(typed.TypedBinderKind.MoveAwareOwner _) 6]
              ;; Its storage ends with the function (`normalize-scope-bind!`).
              [(typed.TypedBinderKind.Temporary) 7]
              ;; Its storage ends with each call (`normalize-parameters!`).
              [(typed.TypedBinderKind.Capture) 8]
              [_ 0])
            (match (& binder.kind)
              [(typed.TypedBinderKind.InvalidateParameter lifetime) lifetime]
              [_ -1]))))]
    [(typed.TypedBinderView.Err error)
      (NormalizeBinderHeaderResult.Err
        (box (OwnershipNormalizeFailure.Typed error)))]))

(define (normalize-binder!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedBinderId]) : NormalizeInt
  ;; A binder met before has the same type, already given a body type (the
  ;; store does not change while a body normalizes).
  (let
    [known : i64 (normalize-table-ref (& state.binder-slots) id.handle.index)]
    (when
      (and
        (> known 0)
        (typed.typed-handle-equal?
          (& (array-ref state.binders (- known 1)).handle)
          (& id.handle)))
      (try (normalize-charge! state 0 known 0))
      (return (NormalizeInt.Ok (array-ref state.binders (- known 1)).place))))
  (let
    [header : NormalizeBinderHeader
      (try (normalize-binder-header! store lease id))]
    [type : i64 (try (normalize-type! state store lease header.type))]
    ;; The binders are searched in order, one work unit per binder compared:
    ;; the first match costs its position, a miss every binder. The units are
    ;; charged at once (work only grows, so the sum runs out exactly when one
    ;; unit of it would).
    [slot : i64 (normalize-table-ref (& state.binder-slots) id.handle.index)]
    (when
      (> state.binder-count 0)
      (try
        (normalize-charge!
          state
          0
          (if (> slot 0)
            slot
            state.binder-count)
          0)))
    (when
      (> slot 0)
      (return (NormalizeInt.Ok (array-ref state.binders (- slot 1)).place)))
    (let
      [source : own.OwnershipSource
        (match (typed.typed-origin-get! store lease header.origin)
          [(typed.TypedOriginView.Ok source)
            (try (normalize-source-copy! state source))]
          [(typed.TypedOriginView.Err error)
            (return (normalize-int-typed error))])]
      ;; Parameters and module values are initialized at entry.
      [place : i64
        (try
          (normalize-local!
            state
            type
            (if header.parameter?
              true
              header.global?)
            (& source)))]
      (try (normalize-charge! state 1 1 0))
      (normalize-note-typed! state place header.type.handle.index)
      (when
        header.global?
        (normalize-push!
          state.global-locals
          (array-ref state.body.places place).local.index))
      (normalize-reserve! state.binders state.binder-count NormalizeBinder)
      (set!
        (array-ref state.binders state.binder-count)
        (NormalizeBinder
          (typed.typed-handle-copy (& id.handle))
          type
          place
          header.parameter?
          false
          header.name
          header.owner
          header.lifetime))
      (set! state.binder-count (+ state.binder-count 1))
      (when
        (and
          (>= id.handle.index 0)
          (= (normalize-table-ref (& state.binder-slots) id.handle.index) 0))
        (normalize-table-set!
          (&mut state.binder-slots)
          id.handle.index
          state.binder-count))
      (when
        (and (>= place 0) (= (normalize-binder-of (& state) place) 0))
        (normalize-table-set!
          (&mut state.binder-places)
          place
          state.binder-count))
      (NormalizeInt.Ok place))))

;; Initialize is the single static declaration event, not a generic write.
;; A future loop may execute that occurrence repeatedly. Distinct source
;; declarations, including shadows, must have distinct resolved binder IDs.
(define (normalize-initializer!
  [state : (&mut state NormalizeState)]
  [place : i64]) : NormalizeUnit
  (let
    ;; The binder search charges as in `normalize-binder!`.
    [slot : i64 (normalize-binder-of (& state) place)]
    (when
      (> state.binder-count 0)
      (try
        (normalize-charge!
          state
          0
          (if (> slot 0)
            slot
            state.binder-count)
          0)))
    (when
      (= slot 0)
      (return
        (normalize-unit-structural
          "ownership normalization: missing initializer binder")))
    (let
      [index : i64 (- slot 1)]
      (when
        (or
          (array-ref state.binders index).parameter?
          (array-ref state.binders index).initialized-definition?)
        (return
          (normalize-unit-structural
            "ownership normalization: binder has multiple declaration initializers")))
      (set! (array-ref state.binders index).initialized-definition? true)
      (NormalizeUnit.Ok unit))))

;; 1 + the index of the first binder of `place`, or 0.
(define (normalize-binder-of [state : (& state NormalizeState)] [place : i64]) : i64
  (normalize-table-ref (& state.binder-places) place))

;; Parameters are bound in canonical declaration order before body inference.
;; Visit all published binders through leased accessors so unused aggregate,
;; region, or cleanup-bearing parameters cannot silently certify as scalars.
;; A lambda's capture is storage of the call too: each call reads it out of
;; the closure into storage of its own, which ends at every return, as a
;; by-value parameter's does. It gets no entry loan: a captured reference is a
;; copy, whose referent stays the enclosing storage it borrows (#9297).
(define (normalize-parameters!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]) : NormalizeUnit
  (let
    [count : i64
      (match (typed.typed-binder-count! store lease)
        [(typed.TypedCountResult.Ok value) value]
        [(typed.TypedCountResult.Err error)
          (return (normalize-unit-typed error))])]
    [index : i64 0]
    (try (normalize-charge! state 0 count 0))
    (while (< index count)
      (let
        [id : typed.TypedBinderId
          (match (typed.typed-binder-at! store lease index)
            [(typed.TypedBinderResult.Ok value) value]
            [(typed.TypedBinderResult.Err error)
              (return (normalize-unit-typed error))])]
        ;; 1 a parameter, 2 a lambda's capture, 0 neither.
        [class : i64
          (match (typed.typed-binder-get! store lease id)
            [(typed.TypedBinderView.Ok binder)
              (match (& binder.kind)
                [(or (typed.TypedBinderKind.Parameter)
                     (typed.TypedBinderKind.InvalidateParameter _)
                     (typed.TypedBinderKind.OwnerParameter _))
                  1]
                [(typed.TypedBinderKind.Capture) 2]
                [_ 0])]
            [(typed.TypedBinderView.Err error)
              (return (normalize-unit-typed error))])]
        (when
          (= class 2)
          (normalize-push!
            state.function-places
            (try (normalize-binder! state store lease id))))
        (when
          (= class 1)
          (let
            [place : i64 (try (normalize-binder! state store lease id))]
            [kind : i64 (normalize-reference-kind (& state) place)]
            [place-typed : i64 (array-ref state.place-typed place)]
            [frame-view-param? : bool
              (and
                (try (normalize-view-binder! (& state) store lease place))
                (=
                  (try (normalize-box-view! (& state) store lease place-typed))
                  0))]
            ;; Its storage belongs to the call: it ends at every return.
            [_storage : unit (normalize-push! state.function-places place)]
            [_frame-view : unit
              (when
                frame-view-param?
                (normalize-push! state.frame-view-places place))]
            [_owner : unit
              (cond
                [(>= (normalize-binder-lifetime (& state) place) 0)
                  (try (normalize-parameter-owner! state place 5))]
                [(normalize-let-owner? (normalize-binder-owner (& state) place))
                  (try
                    (normalize-parameter-owner!
                      state
                      place
                      (normalize-binder-owner (& state) place)))]
                [else unit])]
            (when
              (> kind 0)
              (let
                [source : own.OwnershipSource
                  (try (normalize-place-source-copy! state place))]
                [referent : i64
                  (try
                    (normalize-local!
                      state
                      (if frame-view-param?
                        0
                        (try
                          (normalize-referent-type!
                            state
                            store
                            lease
                            (typed.TypedBinderId
                              (typed.typed-handle-copy (& id.handle))))))
                      true
                      (& source)))]
                [loan : i64 state.loan-count]
                (try (normalize-charge! state 1 1 0))
                (normalize-loan-append!
                  state
                  (own.OwnershipLoan
                    (normalize-place-id (& state) referent)
                    (if (= kind 2)
                      own.OwnershipLoanKind.Exclusive
                      own.OwnershipLoanKind.Shared)
                    own.OwnershipLoanOrigin.Direct
                    source))
                (normalize-push! state.parameter-loans loan)
                (normalize-push! state.referent-places referent)
                (normalize-push! state.referent-binders place)
                (normalize-note-deref! state referent place)
                (normalize-push!
                  state.referent-names
                  (normalize-binder-name (& state) place))
                (try (normalize-note-origin! state place loan))))))
        (set! index (+ index 1))))
    (NormalizeUnit.Ok unit)))

;; The body type of a reference parameter's referent when its class names a
;; representable one; otherwise an opaque unit placeholder that no projection
;; can reach (the referent then only anchors the entry loan).
(define (normalize-referent-type!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedBinderId]) : NormalizeInt
  (let
    [header : NormalizeBinderHeader
      (try (normalize-binder-header! store lease id))]
    [index : i64 header.type.handle.index]
    [referent : i64
      (if (< index (array-length state.classes))
        (array-ref state.classes index).referent
        -1)]
    (if (< referent 0)
      (NormalizeInt.Ok 0)
      (match (typed.typed-type-at! store lease referent)
        [(typed.TypedTypeIdResult.Ok target)
          (match (normalize-type! state store lease target)
            [(NormalizeInt.Ok type) (NormalizeInt.Ok type)]
            [(NormalizeInt.Err _) (NormalizeInt.Ok 0)])]
        [(typed.TypedTypeIdResult.Err error) (normalize-int-typed error)]))))

;; A route at a view binder's own place: a shared reference kind whose type
;; (the typed `container`) names a referent.
(define (normalize-view-route?
  [state : (& state NormalizeState)]
  [route : (& route NormalizePlaceRoute)]
  [container : i64]) : bool
  (and
    (< route.loan 0)
    (not route.indexed)
    (>= route.place 0)
    (> (normalize-reference-kind state route.place) 0)
    (>= container 0)
    (< container (array-length state.classes))
    (>= (array-ref state.classes container).referent 0)))

;; The referent of type `referent-type` of the view at `route` (a view
;; binder's own place), reached through the view's loan as a dereference is.
;; The view's loan may hold a larger place (a parameter's whole referent): its
;; part is then reached opaquely.
(define (normalize-view-referent!
  [state : (&mut state NormalizeState)]
  [route : (& route NormalizePlaceRoute)]
  [referent-type : i64]) : NormalizeRouteResult
  (let
    [found : NormalizePlaceRoute (normalize-deref-route state route)]
    (if (and
      (>= found.place 0)
      (= (array-ref state.body.places found.place).type.index referent-type))
      (NormalizeRouteResult.Ok found)
      (normalize-opaque-referent! state route referent-type false))))

;; The normalized referent type of the typed type `container` (a reference or
;; a view), or -1.
(define (normalize-class-referent-type!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [container : i64]) : NormalizeInt
  (let
    [referent : i64
      (if (and (>= container 0) (< container (array-length state.classes)))
        (array-ref state.classes container).referent
        -1)]
    (if (< referent 0)
      (NormalizeInt.Ok -1)
      (match (typed.typed-type-at! store lease referent)
        [(typed.TypedTypeIdResult.Ok target)
          (match (normalize-type! state store lease target)
            [(NormalizeInt.Ok type) (NormalizeInt.Ok type)]
            [(NormalizeInt.Err _) (NormalizeInt.Ok -1)])]
        [(typed.TypedTypeIdResult.Err error) (normalize-int-typed error)]))))

(define (normalize-integer? [type : i64]) : bool
  (and (>= type 2) (<= type 9)))

(define (normalize-number? [type : i64]) : bool
  (and (>= type 2) (<= type 11)))

(define (normalize-literal-type?
  [literal : (& literal ast.AstLiteral)]
  [type : i64]) : bool
  (match literal
    [(ast.AstLiteral.Int _ _) (normalize-integer? type)]
    [(ast.AstLiteral.Float _) (or (= type 10) (= type 11))]
    [(ast.AstLiteral.Bool _) (= type 1)]
    [(ast.AstLiteral.Char _) (= type 12)]
    [(ast.AstLiteral.Unit) (= type 0)]
    [(ast.AstLiteral.String _) (not (normalize-primitive-type? type))]))

(define (normalize-unary-type?
  [op : (& op ast.AstUnOp)]
  [input : i64]
  [output : i64]) : bool
  (and
    (= input output)
    (match op
      [(ast.AstUnOp.Not) (= input 1)]
      [(ast.AstUnOp.Neg) (normalize-number? input)]
      [(ast.AstUnOp.BitNot) (normalize-integer? input)])))

(define (normalize-binary-type?
  [op : (& op ast.AstBinOp)]
  [left : i64]
  [right : i64]
  [output : i64]) : bool
  (match op
    [(or (ast.AstBinOp.And) (ast.AstBinOp.Or))
      (and (= left 1) (= right 1) (= output 1))]
    [(or (ast.AstBinOp.Eq) (ast.AstBinOp.Ne))
      (and (= left right) (= output 1) (< left 13))]
    [(or (ast.AstBinOp.Lt) (ast.AstBinOp.Le) (ast.AstBinOp.Gt)
         (ast.AstBinOp.Ge))
      (and
        (= left right)
        (= output 1)
        (or (normalize-number? left) (= left 12)))]
    [(or (ast.AstBinOp.Shl) (ast.AstBinOp.Shr))
      (and (normalize-integer? left) (normalize-integer? right) (= left output))]
    [(or (ast.AstBinOp.Mod) (ast.AstBinOp.BitAnd) (ast.AstBinOp.BitOr)
         (ast.AstBinOp.BitXor))
      (and (= left right) (= left output) (normalize-integer? left))]
    [_ (and (= left right) (= left output) (normalize-number? left))]))

;; Builtin forms whose operands move in instead of taking two-phase mutable
;; borrows: a tuple literal (form 129), a closure's captures (form 135) and a
;; spawned thread's task (form 136).
(define (normalize-builtin-moves-operands? [code : i64]) : bool
  (or (= code 129) (= code 135) (= code 136)))

(define (normalize-value!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [type : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeValueResult
  (let
    [place : i64 (try (normalize-local! state type false source))]
    (normalize-emit-assign! state block place source)
    (NormalizeValueResult.Ok (NormalizeValue type place block))))

(define (normalize-type-error) : OwnershipNormalizeFailure
  (OwnershipNormalizeFailure.Structural
    "ownership normalization: selected operation/type mismatch"))

;; `normalize-type-error` as a walk's result (see `normalize-body-unsupported`).
(define (normalize-value-type-error) : NormalizeValueResult
  (NormalizeValueResult.Err (box (normalize-type-error))))

(define (normalize-copy!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [source-place : i64]
  [dest : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (normalize-emit!
    state
    block
    (own.OwnershipOperation.Copy
      (normalize-place-id (& state) source-place)
      (normalize-place-id (& state) dest))
    source))

(define (normalize-primitive-type? [type : i64]) : bool
  (and (>= type 0) (< type normalize-first-value-type)))

;; Whether `place` holds a view read out of a writable view's loan (a binder
;; of a match through `&mut`, `normalize-note-view-binder!`, or a value moved
;; on from one, `normalize-carry-route!`): its reference kind is shared until
;; it is written, but it is the way to its referent as a `&mut` is, so moving
;; it takes that referent as moving a `&mut` does (#10488).
(define (normalize-writable-view-binder?
  [state : (& state NormalizeState)]
  [place : i64]) : bool
  (let
    [view : i64 (normalize-route-parent state (- -2 place))]
    (and (>= view 0) (normalize-writable-loan? state view))))

;; Moving `place`, or borrowing it exclusively, takes every mutable reference
;; it holds, and a mutable reference is the only way to its referent, so
;; either is a write (`write?`) of each referent behind it (Rust's deep access
;; of a path, E0505 and E0499): it conflicts with a live reborrow of any of
;; them (#10291). Borrowing it shared makes each of them readable through the
;; new reference, so that is a read of each (E0502): it conflicts with a live
;; mutable reborrow of any of them (#10300). A referent reached through a
;; known loan (`normalize-deref-route`) is accessed through that loan. An
;; opaque one is borrowed exclusively (shared for a read) for that instant, as
;; an access through its reference borrows it. The references a referent
;; holds are reached with it.
(define (normalize-access-referents!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [place : i64]
  [write? : bool]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [moved : (__tl_dyn-array i64) (normalize-no-i64s)]
    [cursor : i64 0]
    (when
      (= (normalize-reference-kind (& state) place) 0)
      (return (NormalizeUnit.Ok unit)))
    (normalize-push-i64! (&mut moved) place)
    (while (< cursor (array-length moved))
      (let
        [holder : i64 (array-ref moved cursor)]
        [route : NormalizePlaceRoute
          (NormalizePlaceRoute holder -1 -1 false false)]
        [referent : NormalizePlaceRoute
          (if (= (normalize-reference-kind (& state) holder) 2)
            (normalize-deref-route state (& route))
            (NormalizePlaceRoute -1 -1 -1 false false))]
        [index : i64 0]
        (try (normalize-charge! state 0 (array-length state.opaque-binders) 0))
        (when
          (>= referent.place 0)
          (try
            (normalize-emit!
              state
              block
              (own.OwnershipOperation.AccessThrough
                (normalize-loan-id (& state) referent.loan)
                (normalize-place-id (& state) referent.place)
                (if write?
                  own.OwnershipAccess.Write
                  own.OwnershipAccess.Read))
              source))
          (normalize-push-i64! (&mut moved) referent.place))
        (while (< index (array-length state.opaque-binders))
          (let
            [opaque : i64 (array-ref state.opaque-places index)]
            [loan : i64 state.loan-count]
            (when
              (and
                (or
                  (= (array-ref state.opaque-kinds index) 2)
                  (normalize-writable-view-binder?
                    (& state)
                    (array-ref state.opaque-binders index)))
                (own.ownership-descendant?
                  (& state.body)
                  (array-ref state.opaque-binders index)
                  holder)
                (not (normalize-i64-member? (& moved) opaque)))
              (try (normalize-charge! state 1 1 0))
              (normalize-loan-append!
                state
                (own.OwnershipLoan
                  (normalize-place-id (& state) opaque)
                  (if write?
                    own.OwnershipLoanKind.Exclusive
                    own.OwnershipLoanKind.Shared)
                  own.OwnershipLoanOrigin.Direct
                  (own.ownership-source-copy source)))
              (normalize-push! state.referent-access-loans loan)
              (try
                (normalize-emit!
                  state
                  block
                  (own.OwnershipOperation.Borrow
                    (normalize-loan-id (& state) loan))
                  source))
              (normalize-push-i64! (&mut moved) opaque)))
          (set! index (+ index 1))))
      (set! cursor (+ cursor 1)))
    (NormalizeUnit.Ok unit)))

;; Moving part `place` of owned box contents kept whole (reached as the whole
;; box, #9292) out consumes box `box`. The move
;; takes the references the part holds, as `normalize-transfer!` does, so it
;; writes the referents behind them first (#10433); a sibling part left in the
;; box is dropped with it, not moved, so a reborrow through a reference it
;; holds stays (#10486).
(define (normalize-consume-box!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [place : i64]
  [box : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (try (normalize-access-referents! state block place true source))
  (normalize-emit!
    state
    block
    (own.OwnershipOperation.Consume (normalize-place-id (& state) box))
    source))

;; A Copy value is copied. A move-only value is transferred and leaves its
;; source empty, so a later read of the source is rejected.
(define (normalize-transfer!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [source-place : i64]
  [dest : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  ;; A value carrying an owner's obligation carries it on.
  (let
    [tagged : i64 (normalize-obligation-index (& state) source-place)]
    (when (>= tagged 0) (set! (array-ref state.obligation-values tagged) dest)))
  (if (normalize-copy-type?
    (& state)
    (array-ref state.body.places source-place).type.index)
    (normalize-copy! state block source-place dest source)
    (begin
      ;; A module value is never moved out of (SPEC global places).
      (when
        (normalize-global-local?
          (& state)
          (array-ref state.body.places source-place).local.index)
        (return
          (NormalizeUnit.Err
            (box (try (normalize-global-move-out state source-place source))))))
      (try (normalize-access-referents! state block source-place true source))
      (normalize-carry-route! state source-place dest)
      (normalize-emit!
        state
        block
        (own.OwnershipOperation.Move
          (normalize-place-id (& state) source-place)
          (normalize-place-id (& state) dest))
        source))))

;; Moving `place`'s value out of a module value (SPEC global places): the
;; diagnostic names the global (kind 3).
(defenum NormalizeFailureResult
  (Ok OwnershipNormalizeFailure)
  (Err (Box OwnershipNormalizeFailure)))

(define (normalize-global-move-out
  [state : (&mut state NormalizeState)]
  [place : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeFailureResult
  (NormalizeFailureResult.Ok
    (OwnershipNormalizeFailure.MoveOut
      (OwnershipMoveOutDiagnostic
        (normalize-binder-name (& state) (normalize-place-root (& state) place))
        (normalize-no-i64s)
        3
        (try (normalize-source-copy! state source))
        NormalizeMaybeType.No
        state.move-context
        false))))

;; `normalize-global-move-out` as a walk's result.
(define (normalize-value-global-move-out
  [state : (&mut state NormalizeState)]
  [place : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeValueResult
  (NormalizeValueResult.Err
    (box (try (normalize-global-move-out state place source)))))

(define (normalize-global-local?
  [state : (& state NormalizeState)]
  [local : i64]) : bool
  (let
    [index : i64 0]
    [found : bool false]
    (while (and (not found) (< index (array-length state.global-locals)))
      (when (= (array-ref state.global-locals index) local) (set! found true))
      (set! index (+ index 1)))
    found))

(define (normalize-child-id [node : (& node NormalizeNode)] [index : i64]) : typed.TypedOccurrenceId
  (let
    [_checked : (& node typed.TypedOccurrenceId)
      (& (array-ref node.children index))]
    (unsafe
      (ptr-read (ptr-offset (__tl_array-data node.children) index)))))

;; `normalize-walk!` of child `index` of `node`.
(defmacro (normalize-walk-child!
  [state : Expr]
  [store : Expr]
  [lease : Expr]
  [node : Expr]
  [index : Expr]
  [block : Expr]
  [depth : Expr]) : Expr
  `(normalize-walk!
    ,state
    ,store
    ,lease
    (normalize-child-id ,node ,index)
    ,block
    ,depth))

(define (normalize-retain-node!
  [state : (&mut state NormalizeState)]
  [node : NormalizeNode]
  [result-place : i64]) : NormalizeUnit
  (normalize-note-typed! state result-place node.typed)
  (try
    (normalize-charge!
      state
      (+ 1 (array-length node.children))
      (+ 1 (array-length node.children))
      0))
  ;; One operand per child, after any the node already has (a leaf keeps
  ;; its operands).
  (when
    (> (array-length node.children) 0)
    (let
      [child : i64 0]
      [held : i64 (array-length node.operands)]
      [operands : (__tl_dyn-array i64)
        (__tl_make-array i64 (+ held (array-length node.children)))]
      (while (< child held)
        (set! (array-ref operands child) (array-ref node.operands child))
        (set! child (+ child 1)))
      (set! child 0)
      (while (< child (array-length node.children))
        (let
          [slot : i64 (array-ref node.children child).handle.index]
          [index : i64
            (if (and (>= slot 0) (< slot (array-length state.retained-at)))
              (- (array-ref state.retained-at slot) 1)
              -1)]
          (unless
            (if (< index 0)
              false
              (typed.typed-handle-equal?
                (& (array-ref state.nodes index).handle)
                (& (array-ref node.children child).handle)))
            (return
              (normalize-unit-structural
                "ownership normalization: missing selected operand")))
          (set!
            (array-ref operands (+ held child))
            (array-ref state.nodes index).result-place)
          (set! child (+ child 1))))
      (set! node.operands operands)))
  (set! node.result-place result-place)
  ;; The first node retained for an occurrence is the one its parent uses.
  (let
    [slot : i64 node.handle.index]
    (when
      (>= slot 0)
      (normalize-handle-reserve! state.retained-at slot)
      (when
        (= (array-ref state.retained-at slot) 0)
        (set! (array-ref state.retained-at slot) (+ state.node-count 1)))))
  (normalize-reserve-room!
    state.nodes
    state.node-count
    state.occurrences
    NormalizeNode)
  (set! (array-ref state.nodes state.node-count) node)
  (set! state.node-count (+ state.node-count 1))
  (NormalizeUnit.Ok unit))

(define (normalize-walk!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (unless
    (and (>= depth 0) (< depth state.limits.depth))
    (return (normalize-value-resource)))
  (try (normalize-charge! state 1 1 0))
  (let
    [node : NormalizeNode (try (normalize-node! state store lease id))]
    [active : i64
      (if (< block 0)
        (try (normalize-block! state (& node.source)))
        block)]
    [value : NormalizeValue
      (try (normalize-execute! state store lease (& node) active (+ depth 1)))]
    (normalize-note-typed! state value.place node.typed)
    (try (normalize-retain-node! state node value.place))
    (NormalizeValueResult.Ok value)))

(define (normalize-unary!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [op : (& op ast.AstUnOp)]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (let
    [input : NormalizeValue
      (try (normalize-walk-child! state store lease node 0 block depth))]
    ;; A diverging operand is an exit.
    (when (= input.type 13) (return (normalize-value-ok (& input))))
    (if (or
      (not (normalize-primitive-type? input.type))
      (not (normalize-primitive-type? node.type)))
      (normalize-value-unsupported
        "ownership normalization: unary operand outside primitive values")
      (if (normalize-unary-type? op input.type node.type)
        (begin
          (normalize-emit-read! state input.block input.place (& node.source))
          (normalize-value! state input.block node.type (& node.source)))
        (normalize-value-type-error)))))

(define (normalize-short-circuit!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [left : NormalizeValue]
  [and? : bool]
  [depth : i64]) : NormalizeValueResult
  (let
    [right-block : i64 (try (normalize-block! state (& node.source)))]
    [merge : i64 (try (normalize-block! state (& node.source)))]
    [result : i64 (try (normalize-local! state 1 false (& node.source)))]
    (unless
      (and (= left.type 1) (= node.type 1))
      (return (normalize-value-type-error)))
    (try (normalize-copy! state left.block left.place result (& node.source)))
    (try
      (normalize-terminate!
        state
        left.block
        (own.OwnershipTerminator.Branch
          (normalize-place-id (& state) left.place)
          (normalize-block-id
            (& state)
            (if and?
              right-block
              merge))
          (normalize-block-id
            (& state)
            (if and?
              merge
              right-block)))))
    (let
      [right : NormalizeValue
        (try (normalize-walk-child! state store lease node 1 right-block depth))]
      (unless
        (or (= right.type 1) (= right.type 13))
        (return (normalize-value-type-error)))
      (when
        (>= right.block 0)
        (try
          (normalize-copy! state right.block right.place result (& node.source)))
        (try
          (normalize-terminate!
            state
            right.block
            (own.OwnershipTerminator.Goto (normalize-block-id (& state) merge)))))
      (NormalizeValueResult.Ok (NormalizeValue 1 result merge)))))

(define (normalize-binary!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [op : (& op ast.AstBinOp)]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (let
    [left : NormalizeValue
      (try (normalize-walk-child! state store lease node 0 block depth))]
    (cond
      [(and
          (= left.type 1)
          (match op
            [(or (ast.AstBinOp.And) (ast.AstBinOp.Or)) true]
            [_ false]))
        (normalize-short-circuit!
          state
          store
          lease
          node
          left
          (match op
            [(ast.AstBinOp.And) true]
            [_ false])
          depth)]
      ;; A diverging operand makes the operation unreachable: a right operand
      ;; after a diverging left one is walked in a block nothing reaches.
      [(= left.type 13)
        (let
          [dead : i64 (try (normalize-block! state (& node.source)))]
          (try (normalize-walk-child! state store lease node 1 dead depth))
          (normalize-value-exit))]
      [else
        (let
          [right : NormalizeValue
            (try
              (normalize-walk-child! state store lease node 1 left.block depth))]
          (cond
            [(= right.type 13) (normalize-value-exit)]
            [(or
                (not (normalize-binary-operand? (& state) left.type))
                (not (normalize-binary-operand? (& state) right.type))
                (not (normalize-binary-operand? (& state) node.type)))
              (normalize-value-unsupported
                "ownership normalization: binary operand outside primitive values")]
            [(or
              ;; Copy operands that are not primitive (raw pointers, Copy
              ;; aggregates) are read like scalars.
              (not
                (and
                  (normalize-primitive-type? left.type)
                  (normalize-primitive-type? right.type)
                  (normalize-primitive-type? node.type)))
              (normalize-binary-type? op left.type right.type node.type))
              (normalize-emit-read!
                state
                right.block
                left.place
                (& node.source))
              (normalize-emit-read!
                state
                right.block
                right.place
                (& node.source))
              (normalize-value! state right.block node.type (& node.source))]
            [else (normalize-value-type-error)]))])))

;; A binary operand or result: a primitive, or a Copy value holding no loans.
(define (normalize-binary-operand?
  [state : (& state NormalizeState)]
  [type : i64]) : bool
  (or
    (normalize-primitive-type? type)
    (and
      (normalize-storage-type? state type)
      (normalize-copy-type? state type)
      (or
        (>= type (array-length state.type-references))
        (= (array-ref state.type-references type) 0)))))

(define (normalize-if!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (let
    [condition : NormalizeValue
      (try (normalize-walk-child! state store lease node 0 block depth))]
    [left-block : i64 (try (normalize-block! state (& node.source)))]
    [right-block : i64 (try (normalize-block! state (& node.source)))]
    [merge : i64 (try (normalize-block! state (& node.source)))]
    (unless
      (or (= condition.type 1) (= condition.type 13))
      (return (normalize-value-type-error)))
    (when
      (>= condition.block 0)
      (try
        (normalize-terminate!
          state
          condition.block
          (own.OwnershipTerminator.Branch
            (normalize-place-id (& state) condition.place)
            (normalize-block-id (& state) left-block)
            (normalize-block-id (& state) right-block)))))
    (let
      [left : NormalizeValue
        (try
          (normalize-walk-in-context!
            state
            store
            lease
            (normalize-child-id node 1)
            left-block
            depth
            0))]
      [right : NormalizeValue
        (try
          (normalize-walk-in-context!
            state
            store
            lease
            (normalize-child-id node 2)
            right-block
            depth
            0))]
      [joined : i64
        (if (= left.type 13)
          right.type
          left.type)]
      (unless
        (and
          (or (= left.type right.type) (= left.type 13) (= right.type 13))
          (=
            node.type
            (if (= condition.type 13)
              13
              joined)))
        (return (normalize-value-type-error)))
      (if (= node.type 13)
        (normalize-value-exit)
        (let
          [result : i64
            (try (normalize-local! state node.type false (& node.source)))]
          (when
            (>= left.block 0)
            (try
              (normalize-transfer!
                state
                left.block
                left.place
                result
                (& node.source)))
            (try
              (normalize-terminate!
                state
                left.block
                (own.OwnershipTerminator.Goto
                  (normalize-block-id (& state) merge)))))
          (when
            (>= right.block 0)
            (try
              (normalize-transfer!
                state
                right.block
                right.place
                result
                (& node.source)))
            (try
              (normalize-terminate!
                state
                right.block
                (own.OwnershipTerminator.Goto
                  (normalize-block-id (& state) merge)))))
          (NormalizeValueResult.Ok (NormalizeValue node.type result merge)))))))

;; --- Cleanup obligations (SPEC 4.7.1, 5.19) --------------------------------
;;
;; A `let` owner of a cleanup-owning aggregate must be discharged on every exit
;; of its scope: by its declared cleanup function, by moving it whole into
;; another owner, a cleanup-owning aggregate or the function result. A `with`
;; owner's cleanup runs on every exit, so no exit may find it moved. Each exit
;; is checked where it leaves the owner's scope; the checks are recorded so a
;; core failure there is reported as the obligation it breaks.
;; The owner kind of a binder place: 1 a `let` owner, 2 a `with` owner, 0 none.
;; The `:invalidate` lifetime of the parameter at `place`, or -1.
(define (normalize-binder-lifetime
  [state : (& state NormalizeState)]
  [place : i64]) : i64
  (let
    [slot : i64 (normalize-binder-of state place)]
    (if (> slot 0)
      (array-ref state.binders (- slot 1)).lifetime
      -1)))

(define (normalize-cleanup-owner? [kind : i64]) : bool
  (or (normalize-let-owner? kind) (= kind 2)))

;; A `let` owner: one with a cleanup function of its own (1) or a box, array
;; or tuple holding owners (10).
(define (normalize-let-owner? [kind : i64]) : bool
  (or (= kind 1) (= kind 10)))

(define (normalize-binder-owner
  [state : (& state NormalizeState)]
  [place : i64]) : i64
  (let
    [slot : i64 (normalize-binder-of state place)]
    (if (> slot 0)
      (array-ref state.binders (- slot 1)).owner
      0)))

;; An owner bound at `block`. A `let` owner's marker is set there, since a
;; loop rebinds the owner on every iteration: only moving the owner out whole
;; clears it, so fields moved one by one leave it set.
(define (normalize-owner-bind!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [place : i64]
  [kind : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [marker : i64
      (if (normalize-let-owner? kind)
        (try (normalize-local! state 1 false source))
        -1)]
    (when (>= marker 0) (normalize-emit-assign! state block marker source))
    (try (normalize-charge! state 0 4 0))
    (if (< state.owner-count (array-length state.owner-places))
      (begin
        (set! (array-ref state.owner-places state.owner-count) place)
        (set! (array-ref state.owner-kinds state.owner-count) kind)
        (set! (array-ref state.owner-depths state.owner-count) state.loop-depth)
        (set! (array-ref state.owner-markers state.owner-count) marker))
      (begin
        (normalize-push! state.owner-places place)
        (normalize-push! state.owner-kinds kind)
        (normalize-push! state.owner-depths state.loop-depth)
        (normalize-push! state.owner-markers marker)))
    (set! state.owner-count (+ state.owner-count 1))
    (NormalizeUnit.Ok unit)))

(define (normalize-authority!
  [state : (&mut state NormalizeState)]
  [key : i64]
  [marker : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeInt
  (let
    [loan : i64 state.loan-count]
    [origin : own.OwnershipSource (try (normalize-source-copy! state source))]
    (try (normalize-charge! state 1 1 0))
    (normalize-loan-append!
      state
      (own.OwnershipLoan
        (normalize-place-id (& state) marker)
        own.OwnershipLoanKind.Shared
        own.OwnershipLoanOrigin.Direct
        origin))
    (normalize-table-set! (&mut state.arena-loans) key (+ loan 1))
    (NormalizeInt.Ok loan)))

;; Whether this body's lender lane runs (`normalize-lenders!`).
(define (normalize-lenders-gated? [state : (& state NormalizeState)]) : bool
  (match (& state.variances.lenders)
    [(OwnershipNormalizeLenderInput.Gated _) true]
    [_ false]))

;; An owner creation's authority (#9256): a marker and a shared loan of it,
;; which every value allocated in that owner demands
;; (`normalize-authority-uses!`). The marker is set at `block`, before the
;; call makes the owner: an end leaves it empty (`Invalidate`), and a loop
;; makes the owner again on each iteration, when no value of the earlier
;; owner is demanded any more.
(define (normalize-owner-authority!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [block : i64]) : NormalizeUnit
  (unless
    (and (>= block 0) (normalize-lenders-gated? (& state)))
    (return (NormalizeUnit.Ok unit)))
  (let
    [owner? : bool
      (match (typed.typed-occurrence-get!
        store
        lease
        (typed.TypedOccurrenceId (typed.typed-handle-copy (& node.handle))))
        [(typed.TypedNodeResult.Ok view)
          (match (& view.operation)
            [(typed.TypedOperation.Call record)
              (match (typed.typed-call-get!
                store
                lease
                (typed.TypedCallId (normalize-handle-copy record.handle)))
                [(typed.TypedCallView.Ok call)
                  (match (& call.kind)
                    [(typed.TypedCallKind.ArenaOwner _) true]
                    [_ false])]
                [(typed.TypedCallView.Err error)
                  (return
                    (NormalizeUnit.Err
                      (box (OwnershipNormalizeFailure.Typed error))))])]
            [_ false])]
        [(typed.TypedNodeResult.Err error)
          (return
            (NormalizeUnit.Err (box (OwnershipNormalizeFailure.Typed error))))])]
    (if (not owner?)
      (NormalizeUnit.Ok unit)
      (let
        [marker : i64 (try (normalize-local! state 1 false (& node.source)))]
        [loan : i64
          (try
            (normalize-authority!
              state
              (* 2 node.handle.index)
              marker
              (& node.source)))]
        (normalize-emit-assign! state block marker (& node.source))
        (normalize-emit!
          state
          block
          (own.OwnershipOperation.Borrow (normalize-loan-id (& state) loan))
          (& node.source))))))

;; Each `:invalidate` parameter's authority (#9256), borrowed at the entry
;; block (`entry`, or a new one when the parameters made none): a value
;; allocated in the parameter's arena demands it. Returns the entry block.
(define (normalize-brand-authorities!
  [state : (&mut state NormalizeState)]
  [entry : i64]) : NormalizeInt
  (let
    [index : i64 0]
    [block : i64 entry]
    (while (and
      (normalize-lenders-gated? (& state))
      (< index (array-length state.binders)))
      (when
        (and
          (array-ref state.binders index).parameter?
          (>= (array-ref state.binders index).lifetime 0))
        (let
          [source : own.OwnershipSource
            (try
              (normalize-place-source-copy!
                state
                (array-ref state.binders index).place))]
          [marker : i64 (try (normalize-local! state 1 true (& source)))]
          [loan : i64
            (try
              (normalize-authority!
                state
                (+ (* 2 (array-ref state.binders index).handle.index) 1)
                marker
                (& source)))]
          (when
            (< block 0)
            (set! block (try (normalize-block! state (& source)))))
          (try
            (normalize-emit!
              state
              block
              (own.OwnershipOperation.Borrow (normalize-loan-id (& state) loan))
              (& source)))))
      (set! index (+ index 1)))
    (NormalizeInt.Ok block)))

;; `ArenaEnd` of the arenas the binder at `place` holds: a sentinel marks the
;; point, and `normalize-authority-uses!` ends there the loan of every lender
;; a use of that place demands (the end's own read of it is one). An end
;; that is a `with` owner's cleanup (`cleanup?`) is only recorded: the
;; cleanup runs at each exit of the owner's scope, after the bindings bound
;; after it are cleaned up, and the sentinel follows it there
;; (`normalize-exit-owners!`).
(define (normalize-arena-end!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [place : i64]
  [cleanup? : bool]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (cond
    [(not (normalize-lenders-gated? (& state))) (NormalizeUnit.Ok unit)]
    [cleanup?
      (normalize-table-set! (&mut state.arena-ends) place -1)
      (NormalizeUnit.Ok unit)]
    [else
      (let
        [sentinel : i64 (try (normalize-local! state 1 false source))]
        (normalize-table-set! (&mut state.arena-ends) sentinel (+ place 1))
        (normalize-emit!
          state
          block
          (own.OwnershipOperation.Assign
            (normalize-place-id (& state) sentinel))
          source))]))

;; A parameter's obligation, owned for the whole function: an `:invalidate`
;; parameter's brand (owner kind 5), a marker ended by `EndBrand`, or a
;; cleanup-owning by-value parameter's (`normalize-let-owner?`), discharged as
;; a `let` owner's is. Its marker local is set at entry (as a parameter is) and
;; required empty at every exit of the function.
(define (normalize-parameter-owner!
  [state : (&mut state NormalizeState)]
  [place : i64]
  [kind : i64]) : NormalizeUnit
  (let
    [source : own.OwnershipSource
      (try (normalize-place-source-copy! state place))]
    [marker : i64 (try (normalize-local! state 1 true (& source)))]
    (try (normalize-charge! state 0 4 0))
    (normalize-push! state.owner-places place)
    (normalize-push! state.owner-kinds kind)
    (normalize-push! state.owner-depths 0)
    (normalize-push! state.owner-markers marker)
    (set! state.owner-count (+ state.owner-count 1))
    (NormalizeUnit.Ok unit)))

;; `EndBrand` of the `:invalidate` parameter at `place`: its marker empties.
(define (normalize-end-brand!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [place : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [index : i64 0]
    [marker : i64 -1]
    (while (and (< marker 0) (< index state.owner-count))
      (when
        (and
          (= (array-ref state.owner-kinds index) 5)
          (= (array-ref state.owner-places index) place))
        (set! marker (array-ref state.owner-markers index)))
      (set! index (+ index 1)))
    (if (< marker 0)
      (normalize-unit-structural
        "ownership normalization: brand end without an :invalidate parameter")
      (normalize-emit!
        state
        block
        (own.OwnershipOperation.Invalidate
          (normalize-place-id (& state) marker))
        source))))

;; A `let` owner moved out whole into `dest` at `block`: its marker is
;; cleared, and its obligation travels with the value.
(define (normalize-owner-moved!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [place : i64]
  [dest : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [marker : i64 (normalize-owner-marker (& state) place)]
    (if (< marker 0)
      (NormalizeUnit.Ok unit)
      (begin
        (normalize-emit-invalidate! state block marker source)
        (normalize-obligation-carried! state place dest source)))))

;; The marker of the innermost live owner entry for `place`, or -1.
(define (normalize-owner-marker
  [state : (& state NormalizeState)]
  [place : i64]) : i64
  (let
    [index : i64 (- state.owner-count 1)]
    [marker : i64 -1]
    (while (and (< marker 0) (>= index 0))
      (when
        (= (array-ref state.owner-places index) place)
        (set! marker (array-ref state.owner-markers index)))
      (set! index (- index 1)))
    marker))

;; A part of a box, array or tuple owner moved from `place` into `dest`: when
;; its type carries a cleanup obligation, it takes its share of the owner's
;; obligation along.
(define (normalize-part-moved!
  [state : (&mut state NormalizeState)]
  [place : i64]
  [type : i64]
  [dest : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [root : i64 (normalize-place-root (& state) place)]
    (if (and
      (= (normalize-binder-owner (& state) root) 10)
      (normalize-cleanup-type? (& state) type))
      (normalize-obligation-carried! state root dest source)
      (NormalizeUnit.Ok unit))))

;; The value moved out of owner `place` into `dest` carries the owner's
;; obligation on to its consumer (`normalize-obligation-consume!`).
(define (normalize-obligation-carried!
  [state : (&mut state NormalizeState)]
  [place : i64]
  [dest : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (try (normalize-charge! state 0 3 0))
  (let
    [name : i64 (normalize-binder-name (& state) place)]
    [moved : own.OwnershipSource (try (normalize-source-copy! state source))]
    (normalize-push! state.obligation-values dest)
    (normalize-push! state.obligation-names name)
    (normalize-push-source! (&mut state.obligation-sources) moved))
  (NormalizeUnit.Ok unit))

(define (normalize-obligation-index
  [state : (& state NormalizeState)]
  [place : i64]) : i64
  (let
    [index : i64 0]
    [found : i64 -1]
    (while (and (< found 0) (< index (array-length state.obligation-values)))
      (when
        (= (array-ref state.obligation-values index) place)
        (set! found index))
      (set! index (+ index 1)))
    found))

;; `place` is consumed here: a value carrying a `let` owner's obligation is
;; discharged by a discharging consumer and lost by any other.
(define (normalize-obligation-consume!
  [state : (&mut state NormalizeState)]
  [place : i64]
  [discharge? : bool]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [index : i64 (normalize-obligation-index (& state) place)]
    (cond
      [(< index 0) (NormalizeUnit.Ok unit)]
      [discharge?
        (set! (array-ref state.obligation-values index) -1)
        (NormalizeUnit.Ok unit)]
      [else
        (NormalizeUnit.Err
          (box
            (OwnershipNormalizeFailure.Obligation
              (OwnershipObligationDiagnostic
                (array-ref state.obligation-names index)
                2
                -1
                (try (normalize-source-copy! state source))
                -1
                -1
                NormalizeMoveDiagnosticResult.No
                (own.ownership-source-copy source)))))])))

;; Before storing into owned place `place` of a cleanup-owning type: it must
;; be empty, or the store loses the old value's cleanup (exit kind 8, reported
;; as an overwrite).
(define (normalize-overwrite-check!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [place : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (try
    (normalize-exit-check!
      state
      block
      place
      place
      0
      8
      (own.OwnershipOperation.RequireEmpty (normalize-place-id (& state) place))
      source))
  ;; Nor may it hold a struct discharged only whole that its parts left.
  (let
    [index : i64 0]
    (while (< index (array-length state.whole-places))
      (when
        (normalize-place-within?
          (& state)
          (array-ref state.whole-places index)
          place)
        (try
          (normalize-whole-check!
            state
            block
            place
            (array-ref state.whole-places index)
            8
            source)))
      (set! index (+ index 1)))
    (NormalizeUnit.Ok unit)))

(define (normalize-exit-check!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [owner : i64]
  [checked : i64]
  [check : i64]
  [exit : i64]
  [operation : own.OwnershipOperation]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (try (normalize-charge! state 0 5 0))
  (try (normalize-emit! state block operation source))
  (normalize-push! state.exit-blocks block)
  (normalize-push! state.exit-places checked)
  (normalize-push! state.exit-owners owner)
  (normalize-push! state.exit-checks check)
  (normalize-push! state.exit-kinds exit)
  (normalize-push! state.exit-arenas -1)
  (NormalizeUnit.Ok unit))

;; The thread-users marker of atomic arena owner `owner`, made on first use (a
;; local is empty at entry, so a later-made marker is no weaker).
(define (normalize-thread-marker!
  [state : (&mut state NormalizeState)]
  [owner : i64]) : NormalizeInt
  (let
    [index : i64 0]
    [found : i64 -1]
    (while (and (< found 0) (< index (array-length state.thread-owners)))
      (when
        (= (array-ref state.thread-owners index) owner)
        (set! found (array-ref state.thread-markers index)))
      (set! index (+ index 1)))
    (if (>= found 0)
      (NormalizeInt.Ok found)
      (let
        [source : own.OwnershipSource
          (try (normalize-place-source-copy! state owner))]
        [marker : i64 (try (normalize-local! state 1 false (& source)))]
        (try (normalize-charge! state 0 2 0))
        (normalize-push! state.thread-owners owner)
        (normalize-push! state.thread-markers marker)
        (NormalizeInt.Ok marker)))))

;; Before atomic arena owner `owner` is destroyed or rewound: `user` is the
;; owner itself (its thread-users marker must be clear, exit 6) or a thread
;; handle holding its region (it must have been joined, exit 7).
(define (normalize-release-check!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [user : i64]
  [owner : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [hidden? : bool (= user owner)]
    [checked : i64
      (if hidden?
        (try (normalize-thread-marker! state owner))
        user)]
    (try
      (normalize-exit-check!
        state
        block
        user
        checked
        0
        (if hidden?
          6
          7)
        (own.OwnershipOperation.RequireEmpty
          (normalize-place-id (& state) checked))
        source))
    (set!
      (array-ref state.exit-arenas (- (array-length state.exit-arenas) 1))
      owner)
    (NormalizeUnit.Ok unit)))

;; The `ArenaEnd` that the cleanup of `with` owner `place` is, after that
;; cleanup at `block` (`normalize-arena-end!`).
(define (normalize-cleanup-arena-end!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [place : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (if (< (normalize-table-ref (& state.arena-ends) place) 0)
    (normalize-arena-end! state block place false source)
    (NormalizeUnit.Ok unit)))

;; Check the owners from `first` up, innermost first, at an exit of kind `exit`
;; that leaves their scopes. A `with` owner's cleanup consumes it here. A
;; binder's storage ends after its owner's check (Rust's drops, then
;; `StorageDead`): a loan of it still live there is a borrow that outlives it
;; (Rust E0597, E0515).
(define (normalize-exit-owners!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [first : i64]
  [exit : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [index : i64 (- state.owner-count 1)]
    (while (>= index first)
      (let
        [place : i64 (array-ref state.owner-places index)]
        [marker : i64 (array-ref state.owner-markers index)]
        (cond
          [(= (array-ref state.owner-kinds index) 9)
            ;; Exclusive access to the scope's authority conflicts with a
            ;; live lender loan. The marker remains initialized on re-entry.
            (normalize-emit-assign! state block place source)]
          [(= (array-ref state.owner-kinds index) 8)
            (try (normalize-retire! state block place))]
          ;; The cleanup runs with the owner still held, so its effects come
          ;; before the owner is consumed.
          [(= (array-ref state.owner-kinds index) 2)
            (try (normalize-owner-cleanup-writes! state block place source))
            (try
              (normalize-exit-check!
                state
                block
                place
                place
                2
                exit
                (own.OwnershipOperation.Consume
                  (normalize-place-id (& state) place))
                source))
            (try (normalize-cleanup-arena-end! state block place source))]
          ;; A move-aware `with` owner's cleanup runs at an exit while it
          ;; still owns its value: its effects apply there, and the loans it
          ;; holds stay live to there whether or not it was moved out (Rust's
          ;; drop-liveness, without the init test).
          [(= (array-ref state.owner-kinds index) 6)
            (try (normalize-owner-cleanup-writes! state block place source))
            (try
              (normalize-note-use!
                state
                block
                (array-ref state.instruction-counts block)
                place))
            (try (normalize-cleanup-arena-end! state block place source))]
          ;; A box, array or tuple owner has no cleanup function of its own:
          ;; each part that moved out took its share, so it is discharged
          ;; once its owning parts are empty, whether it moved whole or part
          ;; by part.
          [(= (array-ref state.owner-kinds index) 10)
            (try
              (normalize-exit-owning-parts! state block place place exit source))]
          ;; An `:invalidate` brand must have ended.
          [(= (array-ref state.owner-kinds index) 5)
            (try
              (normalize-exit-check!
                state
                block
                place
                marker
                0
                exit
                (own.OwnershipOperation.RequireEmpty
                  (normalize-place-id (& state) marker))
                source))]
          [else
            (try
              (normalize-exit-check!
                state
                block
                place
                place
                0
                exit
                (own.OwnershipOperation.RequireEmpty
                  (normalize-place-id (& state) place))
                source))
            (try
              (normalize-exit-check!
                state
                block
                place
                marker
                1
                exit
                (own.OwnershipOperation.RequireEmpty
                  (normalize-place-id (& state) marker))
                source))])
        (set! index (- index 1))))
    (NormalizeUnit.Ok unit)))

;; Whether `place` is `outer` or a part of it.
(define (normalize-place-within?
  [state : (& state NormalizeState)]
  [place : i64]
  [outer : i64]) : bool
  (let
    [current : i64 place]
    (while (and (>= current 0) (!= current outer))
      (set!
        current
        (own.ownership-parent (& (array-ref state.body.places current)))))
    (= current outer)))

;; The partly-moved marker of struct place `place` (`whole-places`), or -1.
(define (normalize-whole-marker
  [state : (& state NormalizeState)]
  [place : i64]) : i64
  (let
    [index : i64 0]
    [found : i64 -1]
    (while (and (< found 0) (< index (array-length state.whole-places)))
      (when
        (= (array-ref state.whole-places index) place)
        (set! found (array-ref state.whole-markers index)))
      (set! index (+ index 1)))
    found))

;; `place` moved out at `block`. Each struct discharged only whole that holds
;; it as a part is left partly moved: its marker is set, made on first use (a
;; local is empty at entry, so a later-made marker is no weaker). The marker
;; of every such struct within `place` clears, since it moved out whole.
(define (normalize-whole-parts!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [place : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [index : i64 0]
    [outer : i64 (own.ownership-parent (& (array-ref state.body.places place)))]
    (while (< index (array-length state.whole-places))
      (when
        (normalize-place-within?
          (& state)
          (array-ref state.whole-places index)
          place)
        (normalize-emit-invalidate!
          state
          block
          (array-ref state.whole-markers index)
          source))
      (set! index (+ index 1)))
    (while (>= outer 0)
      (when
        (normalize-whole-cleanup-type?
          (& state)
          (array-ref state.body.places outer).type.index)
        (let
          [marker : i64 (normalize-whole-marker (& state) outer)]
          (when
            (< marker 0)
            (set! marker (try (normalize-local! state 1 false source)))
            (try (normalize-charge! state 0 2 0))
            (normalize-push! state.whole-places outer)
            (normalize-push! state.whole-markers marker))
          (normalize-emit-assign! state block marker source)))
      (set!
        outer
        (own.ownership-parent (& (array-ref state.body.places outer)))))
    (NormalizeUnit.Ok unit)))

;; At an exit of kind `exit` leaving box, array or tuple owner `owner`, the
;; parts of `place` (within it) that carry a cleanup obligation must have
;; moved out; a part without one, such as a Copy tuple slot, may stay. A
;; struct discharged only whole must have moved out whole: a part moved out
;; of it leaves it only partly discharged, as for a `let` owner of it.
(define (normalize-exit-owning-parts!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [owner : i64]
  [place : i64]
  [exit : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (if (and
    (normalize-expanded? (& state) place)
    (not
      (normalize-whole-cleanup-type?
        (& state)
        (array-ref state.body.places place).type.index)))
    (let
      [count : i64
        (match (&
          (array-ref
            state.body.types
            (array-ref state.body.places place).type.index).kind)
          [(own.OwnershipTypeKind.Product items) (array-length items.items)]
          [_ 0])]
      [ordinal : i64 0]
      (while (< ordinal count)
        (let
          [field : i64 (normalize-field-place (& state) place ordinal)]
          (when
            (and
              (>= field 0)
              (normalize-cleanup-type?
                (& state)
                (array-ref state.body.places field).type.index))
            (try
              (normalize-exit-owning-parts! state block owner field exit source))))
        (set! ordinal (+ ordinal 1)))
      (NormalizeUnit.Ok unit))
    (begin
      (try
        (normalize-exit-check!
          state
          block
          owner
          place
          0
          exit
          (own.OwnershipOperation.RequireEmpty
            (normalize-place-id (& state) place))
          source))
      (normalize-whole-check! state block owner place exit source))))

;; A struct discharged only whole at `place` must not be left partly moved
;; (its marker set, `normalize-whole-parts!`) at an exit of kind `exit` of
;; `owner`: emptied part by part, it never ran its hook.
(define (normalize-whole-check!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [owner : i64]
  [place : i64]
  [exit : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [marker : i64 (normalize-whole-marker (& state) place)]
    (if (< marker 0)
      (NormalizeUnit.Ok unit)
      (normalize-exit-check!
        state
        block
        owner
        marker
        1
        exit
        (own.OwnershipOperation.RequireEmpty
          (normalize-place-id (& state) marker))
        source))))

;; Where an edge leaves the scope of binder `place`, its storage ends. The
;; retirement is recorded among the loan uses (`normalize-record-use!`) and
;; kept only for a borrowed binder (`normalize-insert-loan-uses!`).
(define (normalize-retire!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [place : i64]) : NormalizeUnit
  (set! state.retire-count (+ state.retire-count 1))
  (normalize-record-use!
    state
    block
    (array-ref state.instruction-counts block)
    (- -2 place)))

;; At a function exit, after every scope is left, the storage of the
;; parameters and temporaries ends.
(define (normalize-retire-function!
  [state : (&mut state NormalizeState)]
  [block : i64]) : NormalizeUnit
  (let
    [index : i64 (- (array-length state.function-places) 1)]
    (while (>= index 0)
      (try
        (normalize-retire! state block (array-ref state.function-places index)))
      (set! index (- index 1)))
    (NormalizeUnit.Ok unit)))

;; The storage of the binder at `place` comes into scope here (Rust's
;; `StorageLive`); a temporary's lasts until the function returns. Region-tagged
;; handles (`String`, dynamic arrays) borrow into their backing bytes rather
;; than the binder's frame slot. A move-only region-tagged binder initialized
;; from a reference-read view loan (`view-alias?`) aliases its referent's
;; storage unless later reassigned, so its declaring scope is tracked in
;; `view-alias-places` and enforced only if reassignment promotes it to
;; `frame-view-places`. Every other region-tagged binder (including arena
;; `Box` slots, call-returned views, `in-arena` aggregates, and copyable
;; values) owns frame storage and retires when its scope ends (#9288).
(define (normalize-scope-bind!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [block : i64]
  [place : i64]
  [view-alias? : bool]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [typed : i64 (array-ref state.place-typed place)]
    [view-type? : bool
      (try (normalize-view-binder! (& state) store lease place))]
    (cond
      [(and view-alias? view-type? (normalize-view-class? (& state) typed))
        (normalize-push! state.view-alias-places place)
        (normalize-push! state.view-alias-blocks block)
        (normalize-push!
          state.view-alias-indices
          (array-ref state.instruction-counts block))
        (if (= (normalize-binder-owner (& state) place) 7)
          (begin
            (normalize-push! state.function-places place)
            (NormalizeUnit.Ok unit))
          (normalize-owner-bind! state block place 8 source))]
      [(= (normalize-binder-owner (& state) place) 7)
        (when view-type? (normalize-push! state.frame-view-places place))
        (normalize-push! state.function-places place)
        (NormalizeUnit.Ok unit)]
      [else
        (when view-type? (normalize-push! state.frame-view-places place))
        (normalize-owner-bind! state block place 8 source)])))

;; The first owner a loop exit leaves: those bound in the innermost loop body.
(define (normalize-loop-owners [state : (& state NormalizeState)]) : i64
  (let
    [index : i64 0]
    (while (and
      (< index state.owner-count)
      (< (array-ref state.owner-depths index) state.loop-depth))
      (set! index (+ index 1)))
    index))

;; --- Where an obligation's paths part (diagnostics only) --------------------
;;
;; An exit check finding its owner may still hold a value is explained at the
;; join where the paths first disagree: the owner discharged on one incoming
;; edge and held on another, as the legacy cleanup checker named it. The join
;; is searched only for a rejected body, by replaying the core's own
;; initialization transfer (`own.ownership-initialization-effects!`) to a
;; fixed point and walking back from the failed check; the core's failure
;; stays the verdict.
;;
;; The construct the paths part at (1 an `if`, `and` or `or`, 2 a `match`, 3
;; a loop's exit) and the source of the path on which the owner is still held.
(defstruct NormalizeJoin
  (kind i64)
  (source own.OwnershipSource))

(defenum NormalizeJoinResult
  (Some NormalizeJoin)
  (No))

;; The state of `place` at the end of each block (1 empty, 2 held, 3 either, 0
;; a block the entry never reaches) under the core's initialization transfer
;; from the core's entry state, joined to a fixed point; an empty array when
;; the replay exhausts `limit`. A block is reached once its input row holds
;; states (a reached place's state is never 0).
(define (normalize-exit-states
  [body : (& body own.OwnershipBody)]
  [place : i64]
  [limit : i64]) : (__tl_dyn-array i64)
  (let
    [blocks : i64 (array-length body.blocks)]
    [words : i64 (own.ownership-state-words (array-length body.places))]
    [index : own.OwnershipPlaceIndex (own.ownership-place-index body)]
    [inputs : (__tl_dyn-array i64) (__tl_make-array i64 (* blocks words))]
    [exits : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
    [row : (__tl_dyn-array i64) (__tl_make-array i64 words)]
    [work : i64 0]
    [changed? : bool true]
    [block : i64 0]
    [cell : i64 0]
    (while (< cell (array-length body.places))
      (own.ownership-state-put!
        (&mut inputs)
        (* body.entry.index words)
        cell
        (if (array-ref body.locals (array-ref body.places cell).local.index).parameter?
          2
          1))
      (set! cell (+ cell 1)))
    (while changed?
      (set! changed? false)
      (set! block 0)
      (while (< block blocks)
        (when
          (!= (array-ref inputs (* block words)) 0)
          (set! cell 0)
          (while (< cell words)
            (set!
              (array-ref row cell)
              (array-ref inputs (+ (* block words) cell)))
            (set! cell (+ cell 1)))
          (set! cell 0)
          (while (<
            cell
            (array-length (array-ref body.blocks block).instructions))
            (match (own.ownership-initialization-effects!
              body
              (& index)
              (&mut row)
              (& (array-ref (array-ref body.blocks block).instructions cell))
              block
              cell
              (&mut work)
              limit)
              [(own.OwnershipResult.Ok) unit]
              [(own.OwnershipResult.Err _) (return (normalize-no-i64s))])
            (set! cell (+ cell 1)))
          (set!
            (array-ref exits block)
            (own.ownership-state-get (& row) 0 place))
          ;; Join the row into both successors' inputs, a word at a time.
          (set! cell 0)
          (while (< cell (* 2 words))
            (let
              [next : i64
                (own.ownership-successor
                  (& (array-ref body.blocks block).terminator)
                  (/ cell words))]
              [slot : i64 (+ (* next words) (% cell words))]
              (when
                (and
                  (>= next 0)
                  (!=
                    (bit-or
                      (array-ref inputs slot)
                      (array-ref row (% cell words)))
                    (array-ref inputs slot)))
                (set!
                  (array-ref inputs slot)
                  (bit-or
                    (array-ref inputs slot)
                    (array-ref row (% cell words))))
                (set! changed? true)))
            (set! cell (+ cell 1))))
        (set! block (+ block 1))))
    exits))

;; Whether block `from` may continue to block `to`.
(define (normalize-edge?
  [body : (& body own.OwnershipBody)]
  [from : i64]
  [to : i64]) : bool
  (let
    [term : (& body own.OwnershipTerminator)
      (& (array-ref body.blocks from).terminator)]
    (or
      (= (own.ownership-successor term 0) to)
      (= (own.ownership-successor term 1) to))))

;; The block where the paths into `block` first part: walking back through a
;; predecessor that may hold the place (`exits`) while there is one, the first
;; block whose predecessors end with the place empty on some and held on
;; others. -1 when the walk finds no such block.
(define (normalize-parting-block
  [body : (& body own.OwnershipBody)]
  [exits : (& exits (__tl_dyn-array i64))]
  [block : i64]) : i64
  (let
    [blocks : i64 (array-length body.blocks)]
    [visited : (__tl_dyn-array bool) (__tl_make-array bool blocks)]
    [current : i64 block]
    [found : i64 -1]
    (while (and
      (= (array-length exits) blocks)
      (< found 0)
      (>= current 0)
      (< current blocks)
      (not (array-ref visited current)))
      (let
        [from : i64 0]
        [empty? : bool false]
        [held? : bool false]
        [maybe : i64 -1]
        (set! (array-ref visited current) true)
        (while (< from blocks)
          (let
            [code : i64 (array-ref exits from)]
            (when
              (and (> code 0) (normalize-edge? body from current))
              (cond
                [(= code 1) (set! empty? true)]
                [(= code 2) (set! held? true)]
                [(< maybe 0) (set! maybe from)]
                [else unit])))
          (set! from (+ from 1)))
        (cond
          [(>= maybe 0) (set! current maybe)]
          [(and empty? held?) (set! found current)]
          [else (set! current -1)])))
    found))

;; The node retained for occurrence `id`, or -1.
(define (normalize-retained-node
  [state : (& state NormalizeState)]
  [id : (& id typed.TypedOccurrenceId)]) : i64
  (let
    [slot : i64 id.handle.index]
    [index : i64
      (if (and (>= slot 0) (< slot (array-length state.retained-at)))
        (- (array-ref state.retained-at slot) 1)
        -1)]
    (if (and
      (>= index 0)
      (< index (array-length state.nodes))
      (typed.typed-handle-equal?
        (& (array-ref state.nodes index).handle)
        (& id.handle)))
      index
      -1)))

;; The retained node of child `child` of retained node `node`, or -1.
(define (normalize-retained-child
  [state : (& state NormalizeState)]
  [node : i64]
  [child : i64]) : i64
  (if (or
    (< node 0)
    (< child 0)
    (>= child (array-length (array-ref state.nodes node).children)))
    -1
    (normalize-retained-node
      state
      (& (array-ref (array-ref state.nodes node).children child)))))

;; Among children `first`.. of retained node `node`, the retained node whose
;; value is place `value`: the child, or for arms (`arms?`) an arm's body (an
;; arm and its pattern carry the `match`'s own source). -1 when none is.
(define (normalize-child-with-value
  [state : (& state NormalizeState)]
  [node : i64]
  [first : i64]
  [value : i64]
  [arms? : bool]) : i64
  (let
    [count : i64 (array-length (array-ref state.nodes node).children)]
    [child : i64 first]
    [found : i64 -1]
    (while (and (< found 0) (< child count))
      (let
        [retained : i64 (normalize-retained-child state node child)]
        [valued : i64
          (if arms?
            (normalize-retained-child state retained 1)
            retained)]
        (when
          (and
            (>= valued 0)
            (= (array-ref state.nodes valued).result-place value))
          (set! found valued)))
      (set! child (+ child 1)))
    found))

;; Whether block `block` assigns place `place`.
(define (normalize-assigns?
  [body : (& body own.OwnershipBody)]
  [block : i64]
  [place : i64]) : bool
  (let
    [instructions : (& body (__tl_dyn-array own.OwnershipInstruction))
      (& (array-ref body.blocks block).instructions)]
    [at : i64 0]
    (while (< at (array-length instructions))
      (match (& (array-ref instructions at).operation)
        [(own.OwnershipOperation.Assign target)
          (when (= target.index place) (return true))]
        [_ unit])
      (set! at (+ at 1)))
    false))

;; The construct whose join block `block` is, and the source of the path its
;; predecessor `held` ends: a loop's exit block assigns its `while`'s value
;; (the path is the loop's); an `if`, `and`, `or` or `match` path ends by
;; moving its value into the construct's result, so the last transfer on it
;; names the arm. The construct's own source is the join's.
(define (normalize-join-at
  [state : (& state NormalizeState)]
  [block : i64]
  [held : i64]) : NormalizeJoinResult
  (let
    [body : (& state own.OwnershipBody) (& state.body)]
    [line : i64 (array-ref body.blocks block).source.line]
    [column : i64 (array-ref body.blocks block).source.column]
    [instructions : (& state (__tl_dyn-array own.OwnershipInstruction))
      (& (array-ref body.blocks held).instructions)]
    [at : i64 (array-length instructions)]
    [value : i64 -1]
    [result : i64 -1]
    [node : i64 0]
    [kind : i64 0]
    [path : i64 -1]
    (while (and (< result 0) (> at 0))
      (set! at (- at 1))
      (match (& (array-ref instructions at).operation)
        [(or (own.OwnershipOperation.Copy from to)
             (own.OwnershipOperation.Move from to))
          (set! value from.index)
          (set! result to.index)]
        [_ unit]))
    (while (and (= kind 0) (< node (array-length state.nodes)))
      (let
        [candidate : (& state NormalizeNode) (& (array-ref state.nodes node))]
        (when
          (and
            (= candidate.source.line line)
            (= candidate.source.column column)
            (>= candidate.result-place 0))
          (match (& candidate.operation)
            [(NormalizeOperation.While)
              (when
                (normalize-assigns? body block candidate.result-place)
                (set! kind 3)
                (set! path node))]
            [(NormalizeOperation.If)
              (when
                (= candidate.result-place result)
                (set! kind 1)
                (set!
                  path
                  (normalize-child-with-value state node 1 value false)))]
            [(NormalizeOperation.Binary op)
              (when
                (and
                  (= candidate.result-place result)
                  (match op
                    [(or (ast.AstBinOp.And) (ast.AstBinOp.Or)) true]
                    [_ false]))
                (set! kind 1)
                (set!
                  path
                  (normalize-child-with-value state node 0 value false)))]
            [(NormalizeOperation.Match _)
              (when
                (= candidate.result-place result)
                (set! kind 2)
                (set! path (normalize-child-with-value state node 1 value true)))]
            [_ unit])))
      (set! node (+ node 1)))
    (if (< path 0)
      NormalizeJoinResult.No
      (NormalizeJoinResult.Some
        (NormalizeJoin
          kind
          (normalize-user-source (& (array-ref state.nodes path).source)))))))

;; `source`, or for a node a macro's template generated (its expansion's
;; innermost frame is not a caller's token, `-1`), the outermost invocation
;; it came from: the last frame's call position, without the frames (they
;; would place the template's own position in the macro's definition).
(define (normalize-user-source [source : (& source own.OwnershipSource)]) : own.OwnershipSource
  (if (= source.expansion 0)
    (own.ownership-source-copy source)
    (let
      [first : ci.InternExpansionFrame
        (own.ownership-expansion-at source.expansion)]
      (if (= first.invocation-path-id -1)
        (own.ownership-source-copy source)
        (let
          [last : ci.InternExpansionFrame first]
          [cursor : i64 first.previous]
          (while (!= cursor 0)
            (set! last (own.ownership-expansion-at cursor))
            (set! cursor last.previous))
          (own.OwnershipSource
            (own.ownership-path-copy (& source.path))
            last.start-line
            last.start-column
            (own.ownership-expansion-none)))))))

;; The join where the paths into a failed check of `place` in `block` first
;; part, and the path still holding it there.
(define (normalize-obligation-join
  [state : (& state NormalizeState)]
  [place : i64]
  [block : i64]) : NormalizeJoinResult
  (if (or
    (> (array-length state.body.cleanups) 0)
    (> (array-length state.body.obligations) 0))
    NormalizeJoinResult.No
    (let
      [exits : (__tl_dyn-array i64)
        (normalize-exit-states (& state.body) place state.limits.core.max-work)]
      [join : i64 (normalize-parting-block (& state.body) (& exits) block)]
      [held : i64 -1]
      [from : i64 0]
      (while (and (>= join 0) (< held 0) (< from (array-length exits)))
        (when
          (and
            (= (array-ref exits from) 2)
            (normalize-edge? (& state.body) from join))
          (set! held from))
        (set! from (+ from 1)))
      (if (< held 0)
        NormalizeJoinResult.No
        (normalize-join-at state join held)))))

;; A failure at a recorded exit check, as the obligation it breaks.
(define (normalize-obligation-diagnostic
  [state : (& state NormalizeState)]
  [failure : (& failure own.OwnershipFailure)])
  (:cold) : NormalizeObligationDiagnosticResult
  (let
    [checked : i64
      (if (and
        (>= failure.block 0)
        (< failure.block (array-length state.body.blocks))
        (>= failure.instruction 0)
        (<
          failure.instruction
          (array-length
            (array-ref state.body.blocks failure.block).instructions)))
        (match (&
          (array-ref
            (array-ref state.body.blocks failure.block).instructions
            failure.instruction).operation)
          [(or (own.OwnershipOperation.RequireEmpty place)
               (own.OwnershipOperation.Consume place))
            place.index]
          [_ -1])
        -1)]
    ;; A `with` owner's scope-exit cleanup (check 2) is a Consume; every other
    ;; check is a RequireEmpty. A block may hold both for one place (a
    ;; `RequireUnheld` before the scope ends), so the kind tells them apart.
    [consume? : bool
      (and
        (>= checked 0)
        (match (&
          (array-ref
            (array-ref state.body.blocks failure.block).instructions
            failure.instruction).operation)
          [(own.OwnershipOperation.Consume _) true]
          [_ false]))]
    [index : i64 0]
    [found : i64 -1]
    (while (and
      (>= checked 0)
      (< found 0)
      (< index (array-length state.exit-blocks)))
      (when
        (and
          (= (array-ref state.exit-blocks index) failure.block)
          (= (array-ref state.exit-places index) checked)
          (= (= (array-ref state.exit-checks index) 2) consume?))
        (set! found index))
      (set! index (+ index 1)))
    (if (< found 0)
      NormalizeObligationDiagnosticResult.No
      (let
        [check : i64 (array-ref state.exit-checks found)]
        [maybe? : bool
          (string.eq
            failure.message
            "place that must be empty may hold a value")]
        [status : i64
          (cond
            [(= check 2) 4]
            [maybe? 1]
            [(= check 1) 3]
            [(string.eq
                failure.message
                "place that must be empty partly holds a value")
              3]
            [else 0])]
        ;; A cleanup or `:invalidate` obligation (exits 0-5) only: arena
        ;; release, overwrite and unheld checks keep their own wording.
        [join : NormalizeJoinResult
          (if (and (= status 1) (<= (array-ref state.exit-kinds found) 5))
            (normalize-obligation-join state checked failure.block)
            NormalizeJoinResult.No)]
        (NormalizeObligationDiagnosticResult.Some
          (OwnershipObligationDiagnostic
            (normalize-binder-name state (array-ref state.exit-owners found))
            (match (& join)
              [(NormalizeJoinResult.Some parted) (+ 4 parted.kind)]
              [(NormalizeJoinResult.No) status])
            (array-ref state.exit-kinds found)
            (match (& join)
              [(NormalizeJoinResult.Some parted)
                (own.ownership-source-copy (& parted.source))]
              [(NormalizeJoinResult.No)
                (own.ownership-source-copy (& failure.source))])
            (normalize-binder-lifetime
              state
              (array-ref state.exit-owners found))
            (if (< (array-ref state.exit-arenas found) 0)
              -1
              (normalize-binder-name state (array-ref state.exit-arenas found)))
            (if (= status 4)
              (normalize-move-search
                state
                checked
                failure.block
                failure.instruction
                false)
              NormalizeMoveDiagnosticResult.No)
            (own.ownership-source-copy
              (&
                (array-ref
                  state.body.places
                  (array-ref state.exit-owners found)).source))))))))

(defenum NormalizeObligationDiagnosticResult
  (Some OwnershipObligationDiagnostic)
  (No))

(define (normalize-sequence!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (let
    [index : i64 0]
    [active : i64 block]
    [last-type : i64 0]
    [last-place : i64 -1]
    [exited? : bool false]
    ;; Owners and stored binders this sequence's `let` initializers bind end
    ;; with it.
    [owners : i64 state.owner-count]
    (match (& node.operation)
      [(NormalizeOperation.ArenaScope)
        (let
          [marker : i64 (try (normalize-local! state 1 true (& node.source)))]
          [loan : i64
            (try
              (normalize-authority!
                state
                (* 2 node.handle.index)
                marker
                (& node.source)))]
          (try
            (normalize-emit!
              state
              block
              (own.OwnershipOperation.Borrow (normalize-loan-id (& state) loan))
              (& node.source)))
          (try (normalize-owner-bind! state block marker 9 (& node.source))))]
      [_ unit])
    (while (< index (array-length node.children))
      (let
        ;; Only the last form's value flows on; the others are discarded.
        [value : NormalizeValue
          (try
            (if (< (+ index 1) (array-length node.children))
              (normalize-walk-in-context!
                state
                store
                lease
                (normalize-child-id node index)
                active
                depth
                0)
              (normalize-walk-child! state store lease node index active depth)))]
        (set! exited? (or exited? (= value.type 13)))
        (set!
          active
          (if exited?
            -1
            value.block))
        (set! last-type value.type)
        (set! last-place value.place)
        (set! index (+ index 1))))
    (unless
      (=
        node.type
        (if exited?
          13
          last-type))
      (return (normalize-value-type-error)))
    (when
      (and (not exited?) (> state.owner-count owners))
      (try
        (normalize-exit-owners!
          state
          (if (< last-place 0)
            block
            active)
          owners
          0
          (& node.source))))
    (set! state.owner-count owners)
    (cond
      [exited? (normalize-value-exit)]
      [(< last-place 0) (normalize-value! state block 0 (& node.source))]
      [else
        (NormalizeValueResult.Ok (NormalizeValue last-type last-place active))])))

;; Whether the view-alias binder at `place` (`view-alias-places`) views a
;; value, which a reassignment replaces with one of its own frame (#9288),
;; so a borrow or a dereference of it reaches that value on a path the
;; reassignment reaches (`normalize-view-paths!`). A view of a reference
;; holds a reference again once reassigned: a dereference of it still goes
;; through that reference, not to the binder (#10506).
(define (normalize-reassigned-view!
  [state : (& state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [place : i64]) : NormalizeBool
  (if (normalize-i64-member? (& state.view-alias-places) place)
    (match (typed.typed-type-value-at!
      store
      lease
      (array-ref state.place-typed place))
      [(typed.TypedTypeValueResult.Ok value)
        (NormalizeBool.Ok
          (match value
            [(ast.AstType.Region _ inner)
              (match (ast.ty-node-get inner)
                [(or (ast.AstType.Ref _ _) (ast.AstType.MutRef _ _)) false]
                [_ true])]
            [_ false]))]
      [(typed.TypedTypeValueResult.Err error) (normalize-bool-typed error)])
    (NormalizeBool.Ok false)))

;; Record, at instruction 0 of loop condition block `block`, each view-alias
;; binder (`view-alias-places`, bound before the loop) whose whole value an
;; `Assign` in the occurrence tree at `id` replaces: the loop's back edge,
;; not formed yet, may bring that binder's own frame value to the condition
;; (`normalize-view-paths!`).
(define (normalize-loop-reassigned-views!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]
  [block : i64]
  [depth : i64]) : NormalizeUnit
  (unless
    (and (>= depth 0) (< depth state.limits.depth))
    (return (normalize-unit-resource)))
  (try (normalize-charge! state 0 1 0))
  (let
    [count : i64 0]
    [assigned : i64 -1]
    (match (typed.typed-occurrence-get!
      store
      lease
      (typed.TypedOccurrenceId (normalize-handle-copy id.handle)))
      [(typed.TypedNodeResult.Ok node)
        (set! count node.child-count)
        (match (& node.operation)
          [(typed.TypedOperation.Assign binder)
            (let
              [known : i64
                (normalize-table-ref (& state.binder-slots) binder.handle.index)]
              (when
                (and
                  (> known 0)
                  (typed.typed-handle-equal?
                    (& (array-ref state.binders (- known 1)).handle)
                    (& binder.handle)))
                (set! assigned (array-ref state.binders (- known 1)).place)))]
          [_ unit])]
      [(typed.TypedNodeResult.Err error) (return (normalize-unit-typed error))])
    (when
      (and
        (>= assigned 0)
        (try (normalize-reassigned-view! (& state) store lease assigned)))
      (normalize-push! state.view-reassign-places assigned)
      (normalize-push! state.view-reassign-blocks block)
      (normalize-push! state.view-reassign-indices 0)
      (normalize-push! state.view-reassign-kills 0))
    (when
      (> count 0)
      (let
        [children : (__tl_dyn-array typed.TypedOccurrenceId)
          (__tl_make-array typed.TypedOccurrenceId count)]
        [child : i64 0]
        (match (typed.typed-children-copy-into!
          store
          lease
          (& id)
          (&mut children)
          count)
          [(typed.TypedResult.Ok _) unit]
          [(typed.TypedResult.Err error) (return (normalize-unit-typed error))])
        (while (< child count)
          (try
            (normalize-loop-reassigned-views!
              state
              store
              lease
              (typed.TypedOccurrenceId
                (normalize-handle-copy (array-ref children child).handle))
              block
              (+ depth 1)))
          (set! child (+ child 1)))))
    (NormalizeUnit.Ok unit)))

;; How view-alias binder `place` may hold its value at instruction `index` of
;; block `block`, over the paths of the blocks formed so far (#10400): bit 1
;; when a path from its binding gets there with no reassignment on it (it may
;; still view its referent), bit 2 when a path from a reassignment does (it
;; may hold its own frame's value). A join merges its predecessors' paths, so
;; either holds if it holds on any of them. A loop's back edge, not formed
;; yet, is its condition block's record (`normalize-loop-reassigned-views!`).
;; A binder never reassigned views (1) and is not searched; a search is linear
;; in the blocks, their edges and the reassignments, and is charged as work.
(define (normalize-view-paths!
  [state : (&mut state NormalizeState)]
  [place : i64]
  [block : i64]
  [index : i64]) : NormalizeInt
  (let
    [blocks : i64 (array-length state.body.blocks)]
    [records : i64 (array-length state.view-reassign-places)]
    [bound : i64 -1]
    [at : i64 0]
    (while (< at (array-length state.view-alias-places))
      (when (= (array-ref state.view-alias-places at) place) (set! bound at))
      (set! at (+ at 1)))
    (when
      (or
        (< bound 0)
        (< block 0)
        (>= block blocks)
        (not (normalize-i64-member? (& state.view-reassign-places) place)))
      (return (NormalizeInt.Ok 1)))
    (try (normalize-charge! state 0 (+ (* 3 blocks) records) 0))
    (let
      [preds : NormalizePredecessors (normalize-block-predecessors (& state))]
      ;; Per block, searched from its end: the last binding (1) or walked
      ;; reassignment (2) of `place` in it and its instruction (-1 for none),
      ;; and the last loop record's instruction (-1 for none). The start
      ;; block is searched from `index` first, and from its end if a loop
      ;; returns to it.
      [stop-at : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
      [stop-kind : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
      [may-at : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
      [seen : (__tl_dyn-array bool) (__tl_make-array bool blocks)]
      ;; Each block is pushed once, and the start once more.
      [pending : (__tl_dyn-array i64) (__tl_make-array i64 (+ blocks 1))]
      [top : i64 1]
      [found : i64 0]
      ;; The start block from `index` back: its stop and loop record.
      [first-stop : i64 -1]
      [first-kind : i64 0]
      [first-may : i64 -1]
      (set! at 0)
      (while (< at blocks)
        (set! (array-ref stop-at at) -1)
        (set! (array-ref may-at at) -1)
        (set! at (+ at 1)))
      (set! at -1)
      (while (< at records)
        (let
          [rb : i64
            (if (< at 0)
              (array-ref state.view-alias-blocks bound)
              (array-ref state.view-reassign-blocks at))]
          [ri : i64
            (if (< at 0)
              (array-ref state.view-alias-indices bound)
              (array-ref state.view-reassign-indices at))]
          [kind : i64
            (cond
              [(< at 0) 1]
              [(!= (array-ref state.view-reassign-places at) place) 0]
              [(= (array-ref state.view-reassign-kills at) 1) 2]
              [else 3])]
          (when
            (and (> kind 0) (>= rb 0) (< rb blocks))
            (if (= kind 3)
              (when
                (> ri (array-ref may-at rb))
                (set! (array-ref may-at rb) ri))
              (when
                (>= ri (array-ref stop-at rb))
                (set! (array-ref stop-at rb) ri)
                (set! (array-ref stop-kind rb) kind)))
            (when
              (and (= rb block) (<= ri index))
              (if (= kind 3)
                (when (> ri first-may) (set! first-may ri))
                (when
                  (>= ri first-stop)
                  (set! first-stop ri)
                  (set! first-kind kind))))))
        (set! at (+ at 1)))
      (set! (array-ref pending 0) block)
      (while (and (> top 0) (!= found 3))
        (set! top (- top 1))
        (let
          [b : i64 (array-ref pending top)]
          [first? : bool (and (= b block) (not (array-ref seen b)))]
          [stop : i64
            (if first?
              first-stop
              (array-ref stop-at b))]
          [may : i64
            (if first?
              first-may
              (array-ref may-at b))]
          (when (and (>= may 0) (>= may stop)) (set! found (bit-or found 2)))
          (if (>= stop 0)
            (set!
              found
              (bit-or
                found
                (if first?
                  first-kind
                  (array-ref stop-kind b))))
            (let
              [p : i64 (array-ref preds.start b)]
              (while (< p (array-ref preds.start (+ b 1)))
                (let
                  [from : i64 (array-ref preds.list p)]
                  (unless
                    (array-ref seen from)
                    (set! (array-ref seen from) true)
                    (set! (array-ref pending top) from)
                    (set! top (+ top 1))))
                (set! p (+ p 1)))))))
      (NormalizeInt.Ok found))))

;; A selected condition and body each expand once. Repetition exists only in
;; the canonical CFG, so condition effects run again after continue/backedges.
;; The scalar source language has no labelled exits: the bounded recursive
;; traversal saves/restores the nearest lexical body's two exact targets.
(define (normalize-while!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (let
    [condition-block : i64 (try (normalize-block! state (& node.source)))]
    [body-block : i64 (try (normalize-block! state (& node.source)))]
    [exit-block : i64 (try (normalize-block! state (& node.source)))]
    ;; A diverging condition is an exit: the loop is entered once and never
    ;; completes, and its body is walked in a block nothing reaches.
    [diverged? : bool false]
    (when
      (> (array-length state.view-alias-places) 0)
      (try
        (normalize-loop-reassigned-views!
          state
          store
          lease
          (normalize-child-id node 0)
          condition-block
          depth))
      (try
        (normalize-loop-reassigned-views!
          state
          store
          lease
          (normalize-child-id node 1)
          condition-block
          depth)))
    (try
      (normalize-terminate!
        state
        block
        (own.OwnershipTerminator.Goto
          (normalize-block-id (& state) condition-block))))
    (let
      [condition : NormalizeValue
        (try
          (normalize-walk-child! state store lease node 0 condition-block depth))]
      (set! diverged? (= condition.type 13))
      (unless
        (and
          (or diverged? (= condition.type 1))
          (=
            node.type
            (if diverged?
              13
              0)))
        (return (normalize-value-type-error)))
      (unless
        diverged?
        (try
          (normalize-terminate!
            state
            condition.block
            (own.OwnershipTerminator.Branch
              (normalize-place-id (& state) condition.place)
              (normalize-block-id (& state) body-block)
              (normalize-block-id (& state) exit-block))))))
    (let
      [saved-break : i64 state.break-target]
      [saved-continue : i64 state.continue-target]
      (set! state.break-target exit-block)
      (set! state.continue-target condition-block)
      (set! state.loop-depth (+ state.loop-depth 1))
      (let
        [result : NormalizeValueResult
          (normalize-walk-child! state store lease node 1 body-block depth)]
        ;; Restore even when a child fails; no surrounding scope receives
        ;; the abandoned loop's targets during diagnostic unwinding.
        (set! state.break-target saved-break)
        (set! state.continue-target saved-continue)
        (set! state.loop-depth (- state.loop-depth 1))
        (let
          [body : NormalizeValue (try result)]
          (unless
            (or (= body.type 0) (= body.type 13))
            (return (normalize-value-type-error)))
          (when
            (>= body.block 0)
            (try
              (normalize-terminate!
                state
                body.block
                (own.OwnershipTerminator.Goto
                  (normalize-block-id (& state) condition-block))))))))
    (if diverged?
      (normalize-value-exit)
      (normalize-value! state exit-block 0 (& node.source)))))

(define (normalize-loop-control!
  [state : (&mut state NormalizeState)]
  [node : (& node NormalizeNode)]
  [block : i64]
  [target : i64]
  ;; 2 a break, 3 a continue (see `OwnershipObligationDiagnostic`).
  [exit : i64]) : NormalizeValueResult
  (unless (= node.type 13) (return (normalize-value-type-error)))
  (when
    (< target 0)
    (return
      (normalize-value-structural
        "ownership normalization: loop control outside scalar while body")))
  (try
    (normalize-exit-owners!
      state
      block
      (normalize-loop-owners (& state))
      exit
      (& node.source)))
  (try
    (normalize-terminate!
      state
      block
      (own.OwnershipTerminator.Goto (normalize-block-id (& state) target))))
  (normalize-value-exit))

;; Walks a child whose value `context` consumes (`move-context`), restoring the
;; enclosing context after it.
(define (normalize-walk-in-context!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]
  [block : i64]
  [depth : i64]
  [context : i64]) : NormalizeValueResult
  (let
    [saved : i64 state.move-context]
    (set! state.move-context context)
    (match (normalize-walk! state store lease id block depth)
      [(NormalizeValueResult.Ok value)
        (set! state.move-context saved)
        (NormalizeValueResult.Ok value)]
      [(NormalizeValueResult.Err failure) (NormalizeValueResult.Err failure)])))

(define (normalize-return!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [block : i64]
  [depth : i64]
  ;; A generated return propagating a `try` failure.
  [propagates? : bool]) : NormalizeValueResult
  (let
    [operands : (__tl_dyn-array own.OwnershipPlaceId) (normalize-no-place-ids)]
    [active : i64 block]
    (unless (= node.type 13) (return (normalize-value-type-error)))
    (try (normalize-charge! state 2 2 0))
    (if (= (array-length node.children) 0)
      (unless (= state.return-type 0) (return (normalize-value-type-error)))
      (let
        [value : NormalizeValue
          (try
            (normalize-walk-in-context!
              state
              store
              lease
              (normalize-child-id node 0)
              block
              depth
              4))]
        (unless
          (or (= value.type 13) (= value.type state.return-type))
          (return (normalize-value-type-error)))
        (set! active value.block)
        (when
          (>= active 0)
          ;; Returning a value moved out of an owner discharges it.
          (try
            (normalize-obligation-consume!
              state
              value.place
              true
              (& node.source)))
          (normalize-i64s-push! (&mut state.return-places) value.place)
          (normalize-push-place-id!
            (&mut operands)
            (normalize-place-id (& state) value.place)))))
    (when
      (>= active 0)
      (try
        (normalize-exit-owners!
          state
          active
          0
          (if propagates?
            4
            1)
          (& node.source)))
      (try (normalize-retire-function! state active)))
    (when
      (>= active 0)
      (try
        (normalize-terminate!
          state
          active
          (own.OwnershipTerminator.Return (own.OwnershipPlaceIds operands)))))
    (normalize-value-exit)))

(define (normalize-bind-write!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [binder : typed.TypedBinderId]
  [assign? : bool]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (let
    [dest : i64 (try (normalize-binder! state store lease binder))]
    [type : i64 (array-ref state.body.places dest).type.index]
    [_definition : unit
      (if assign?
        unit
        (try (normalize-initializer! state dest)))]
    [value : NormalizeValue
      (try
        (normalize-walk-in-context!
          state
          store
          lease
          (normalize-child-id node 0)
          block
          depth
          (if assign?
            0
            1)))]
    (unless
      (and
        (=
          node.type
          (if (= value.type 13)
            13
            0))
        (or (= value.type 13) (= value.type type)))
      (return (normalize-value-type-error)))
    (if (= value.type 13)
      (normalize-value-exit)
      (begin
        (unless
          assign?
          (normalize-emit-assign! state value.block dest (& node.source)))
        ;; A Copy destination is always initialized. A move-only one may be
        ;; empty after a move; assignment reinitializes it.
        (when
          (and assign? (normalize-copy-type? (& state) type))
          (try
            (normalize-emit-init-check! state value.block dest (& node.source))))
        (let
          [view-alias? : bool
            (if (and
              (not assign?)
              (!= (normalize-reference-kind (& state) dest) 0))
              (let
                [direct : i64 (normalize-direct-origin (& state) value.place)]
                [loan : i64
                  (if (>= direct 0)
                    direct
                    (normalize-local-referent-loan (& state) value.place))]
                (if (>= loan 0)
                  (begin
                    (normalize-push! state.local-referents dest)
                    (normalize-push! state.local-referent-loans loan)
                    (normalize-view-loan? (& state) loan))
                  false))
              false)]
          ;; A reassigned binder may be dereferenced through the loan it
          ;; entered with, not through what it now holds: a view's `&mut`
          ;; assigned to it writes through that view here (#10309).
          (when
            assign?
            (let
              [view : i64 (normalize-route-parent (& state) (- -2 value.place))]
              (when
                (>= view 0)
                (try
                  (normalize-exclusive-ok
                    state
                    view
                    value.place
                    (& node.source))))))
          ;; A reassigned reference no longer points at the loan it was
          ;; initialized from: later dereferences reach its referent through
          ;; whatever it holds (`normalize-opaque-referent!`), as any other
          ;; reference's; earlier ones keep their checked route.
          (when
            (and assign? (!= (normalize-reference-kind (& state) dest) 0))
            (let
              [index : i64 0]
              (while (< index (array-length state.local-referents))
                (when
                  (= (array-ref state.local-referents index) dest)
                  (set! (array-ref state.local-referents index) -1))
                (set! index (+ index 1)))))
          ;; Reassigning a view-typed binder may replace a view-alias with a
          ;; call-returned frame copy, so promote it to `frame-view-places` and
          ;; retire its frame storage and opaque referents at its declaring scope.
          ;; An owned `(in r (&mut r T))` handle is no view: reassigned, it is
          ;; still dereferenced as a plain `(&mut r T)` is (a parameter through
          ;; its entry loan).
          (let
            [view-binder? : bool
              (and
                assign?
                (try (normalize-view-binder! (& state) store lease dest)))]
            [index : i64 0]
            ;; Reassigned, a view binder overwrites the parts of it that
            ;; opaque places stand for (a field of an unshaped view,
            ;; `normalize-place-route`): a live loan of one conflicts here
            ;; (Rust E0506, #10400). A reassigned reference leaves its old
            ;; referent alone.
            (when
              view-binder?
              (while (< index (array-length state.opaque-binders))
                (when
                  (= (array-ref state.opaque-binders index) dest)
                  (normalize-emit-assign!
                    state
                    value.block
                    (array-ref state.opaque-places index)
                    (& node.source)))
                (set! index (+ index 1))))
            ;; From here on the binder holds its own frame's value on this
            ;; path (`normalize-view-paths`).
            (when
              (and
                view-binder?
                (try (normalize-reassigned-view! (& state) store lease dest)))
              (normalize-push! state.view-reassign-places dest)
              (normalize-push! state.view-reassign-blocks value.block)
              (normalize-push!
                state.view-reassign-indices
                (array-ref state.instruction-counts value.block))
              (normalize-push! state.view-reassign-kills 1))
            (when
              (and
                view-binder?
                (not (normalize-i64-member? (& state.frame-view-places) dest)))
              (normalize-push! state.frame-view-places dest)))
          ;; Reassigning an initialized cleanup owner would lose its cleanup.
          (when
            (and assign? (normalize-cleanup-type? (& state) type))
            (try
              (normalize-overwrite-check!
                state
                value.block
                dest
                (& node.source))))
          ;; Moving an owner's value into another owner, or into a move-aware
          ;; owner whose exits clean what it still holds, transfers its
          ;; obligation; into any other binder loses it.
          (try
            (normalize-obligation-consume!
              state
              value.place
              (or
                (normalize-cleanup-owner?
                  (normalize-binder-owner (& state) dest))
                (= (normalize-binder-owner (& state) dest) 6))
              (& node.source)))
          (try
            (normalize-transfer!
              state
              value.block
              value.place
              dest
              (& node.source)))
          (try
            (normalize-kill-referents! state value.block dest (& node.source)))
          (unless
            assign?
            (try
              (normalize-scope-bind!
                state
                store
                lease
                value.block
                dest
                view-alias?
                (& node.source))))
          (when
            (and
              (not assign?)
              (or
                (normalize-cleanup-owner?
                  (normalize-binder-owner (& state) dest))
                (= (normalize-binder-owner (& state) dest) 6)))
            (try
              (normalize-owner-bind!
                state
                value.block
                dest
                (normalize-binder-owner (& state) dest)
                (& node.source))))
          (normalize-value! state value.block 0 (& node.source)))))))

;; `normalize-argument!` for an argument `context` consumes (`move-context`).
(define (normalize-argument-in-context!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]
  [block : i64]
  [depth : i64]
  [call? : bool]
  [context : i64]) : NormalizeValueResult
  (let
    [saved : i64 state.move-context]
    (set! state.move-context context)
    (match (normalize-argument! state store lease id block depth call?)
      [(NormalizeValueResult.Ok value)
        (set! state.move-context saved)
        (NormalizeValueResult.Ok value)]
      [(NormalizeValueResult.Err failure) (NormalizeValueResult.Err failure)])))

;; A call argument that reads a mutable-reference binder reborrows it: the call
;; receives a fresh exclusive child loan of the binder's loan, and the binder
;; stays usable afterwards (implicit mutable reborrow, #8179). Any other
;; argument is an ordinary value operand.
(define (normalize-argument!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]
  [block : i64]
  [depth : i64]
  [call? : bool]) : NormalizeValueResult
  (let
    [reserve? : bool false]
    [binder : NormalizeBinderLookup
      (if call?
        (match (typed.typed-occurrence-get! store lease id)
          [(typed.TypedNodeResult.Ok view)
            (match (& view.operation)
              [(typed.TypedOperation.Read read)
                (NormalizeBinderLookup.Some
                  (typed.TypedBinderId
                    (typed.typed-handle-copy (& read.handle))))]
              [(typed.TypedOperation.Borrow true)
                (set! reserve? true)
                NormalizeBinderLookup.No]
              ;; ArenaScope (as Sequence) takes this arm.
              [_ NormalizeBinderLookup.No])]
          [(typed.TypedNodeResult.Err error)
            (return (normalize-value-typed error))])
        NormalizeBinderLookup.No)]
    (if reserve?
      (normalize-reserve-borrow! state store lease id block depth)
      (match binder
        [(NormalizeBinderLookup.No)
          (normalize-walk! state store lease id block depth)]
        [(NormalizeBinderLookup.Some found)
          (let
            [place : i64 (try (normalize-binder! state store lease found))]
            (cond
              [(!= (normalize-reference-kind (& state) place) 2)
                (normalize-walk! state store lease id block depth)]
              [(normalize-direct-referent? (& state) place)
                (normalize-reborrow! state store lease id place block)]
              [else
                (normalize-referent-reborrow!
                  state
                  store
                  lease
                  id
                  found
                  place
                  block)]))]))))

;; A reference parameter or a local reference initialized from one borrow:
;; its reborrows are children of that known loan.
(define (normalize-direct-referent?
  [state : (& state NormalizeState)]
  [place : i64]) : bool
  (let
    [index : i64 0]
    [found : bool false]
    (while (< index (array-length state.referent-binders))
      (when
        (= (array-ref state.referent-binders index) place)
        (set! found true))
      (set! index (+ index 1)))
    (set! index 0)
    (while (< index (array-length state.local-referents))
      (when (= (array-ref state.local-referents index) place) (set! found true))
      (set! index (+ index 1)))
    found))

;; The referent of reference binder `place`, implicitly reborrowed
;; (`normalize-reborrow-emit!`): a reference parameter's or a local reference's
;; initialized from one borrow (`normalize-direct-referent?`).
(define (normalize-direct-referent-place
  [state : (& state NormalizeState)]
  [place : i64]) : i64
  (let
    [index : i64 0]
    [loan : i64 (normalize-local-referent-loan state place)]
    (while (< index (array-length state.referent-binders))
      (when
        (= (array-ref state.referent-binders index) place)
        (return (array-ref state.referent-places index)))
      (set! index (+ index 1)))
    (if (>= loan 0)
      (array-ref state.body.loans loan).place.index
      place)))

;; An implicit reborrow of any other mutable-reference binder (one bound by a
;; pattern, returned by a call or read from a field): a two-phase mutable
;; borrow of its referent, an opaque place reached through the reference, so
;; the reborrow keeps the reference's loans live without a known parent.
(define (normalize-referent-reborrow!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]
  [binder : typed.TypedBinderId]
  [place : i64]
  [block : i64]) : NormalizeValueResult
  (try (normalize-charge! state 1 1 0))
  (let
    [node : NormalizeNode (try (normalize-node! state store lease id))]
    [active : i64
      (if (< block 0)
        (try (normalize-block! state (& node.source)))
        block)]
    [referent-type : i64
      (try (normalize-referent-type! state store lease binder))]
    [route : NormalizePlaceRoute (NormalizePlaceRoute place -1 -1 false false)]
    [_form : unit (set! state.form-block active)]
    [referent : NormalizePlaceRoute
      (if (> referent-type 0)
        (try (normalize-opaque-referent! state (& route) referent-type false))
        (NormalizePlaceRoute -1 -1 -1 false false))]
    [_formed : unit (set! state.form-block -1)]
    (unless
      (and (= (array-length node.children) 0) (>= referent.place 0))
      (return
        (normalize-value-unsupported
          "ownership normalization: reborrow of an opaque reference")))
    (let
      [value : NormalizeValue
        (try
          (normalize-reserve-place!
            state
            (& node)
            (NormalizeValue referent-type referent.place active)
            referent.loan
            referent.binder))]
      (try (normalize-retain-node! state node value.place))
      (NormalizeValueResult.Ok value))))

;; A two-phase `(&mut place)` call argument: a shared reservation loan holds
;; the place from the argument's position, so later arguments may read it or
;; borrow it shared for their own evaluation, but cannot move, write or
;; mutably borrow it. The call activates the exclusive loan
;; (`normalize-activate-reservations!`).
(define (normalize-reserve-borrow!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (try (normalize-charge! state 1 1 0))
  (let
    [node : NormalizeNode (try (normalize-node! state store lease id))]
    [active : i64
      (if (< block 0)
        (try (normalize-block! state (& node.source)))
        block)]
    [value : NormalizeValue
      (try (normalize-reserve-emit! state store lease (& node) active depth))]
    (try (normalize-retain-node! state node value.place))
    (NormalizeValueResult.Ok value)))

(define (normalize-reserve-emit!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (let
    [borrowed : NormalizeValue
      (try (normalize-walk-child! state store lease node 0 block depth))]
    (unless
      (= (array-length node.children) 1)
      (return (normalize-value-type-error)))
    (normalize-note-view-write! state borrowed.place)
    (normalize-reserve-place!
      state
      node
      borrowed
      state.formed-loan
      state.formed-binder)))

;; Reserve a two-phase mutable borrow of the formed place `borrowed`, reached
;; through `parent` (an entry, local or opaque referent loan, or -1) and the
;; reference binder `via` (or -1).
(define (normalize-reserve-place!
  [state : (&mut state NormalizeState)]
  [node : (& node NormalizeNode)]
  [borrowed : NormalizeValue]
  [parent : i64]
  [via : i64]) : NormalizeValueResult
  (let
    [result : i64
      (try (normalize-local! state node.type false (& node.source)))]
    [loan-source : own.OwnershipSource
      (try (normalize-source-copy! state (& node.source)))]
    [kept-source : own.OwnershipSource
      (try (normalize-source-copy! state (& node.source)))]
    (unless
      (and
        (< node.type (array-length state.type-references))
        (= (array-ref state.type-references node.type) 2))
      (return (normalize-value-type-error)))
    (try (normalize-exclusive-ok state parent borrowed.place (& node.source)))
    (let
      ;; Behind an opaque referent the reference is read here (its own loans
      ;; are used) and the referent is reserved and activated like an owned
      ;; place, so reads through the same reference before the activation
      ;; do not conflict. The formed referent loan is issued unused.
      [opaque? : bool (normalize-deferred-loan? (& state) parent)]
      [reserve-parent : i64
        (if opaque?
          (begin
            (try (normalize-issue-deferred! state borrowed.block parent false))
            (normalize-emit-read! state borrowed.block via (& node.source))
            -1)
          parent)]
      [loan : i64 state.loan-count]
      (try (normalize-charge! state 1 1 0))
      (normalize-push! state.reservation-loans loan)
      (normalize-loan-append!
        state
        (own.OwnershipLoan
          (normalize-place-id (& state) borrowed.place)
          own.OwnershipLoanKind.Shared
          (normalize-loan-origin (& state) reserve-parent)
          loan-source))
      (try
        (normalize-borrow-emit!
          state
          borrowed.block
          loan
          reserve-parent
          via
          (& node.source)))
      ;; The activated reborrow keeps the reference's own loans live too.
      (when (>= via 0) (try (normalize-note-outlives! state via result)))
      (normalize-reserve-push!
        state
        loan
        borrowed.place
        result
        kept-source
        -1
        reserve-parent))
    (NormalizeValueResult.Ok (NormalizeValue node.type result borrowed.block))))

;; Record a pending activation for the enclosing call.
(define (normalize-reserve-push!
  [state : (&mut state NormalizeState)]
  [loan : i64]
  [place : i64]
  [result : i64]
  [source : own.OwnershipSource]
  [child : i64]
  [parent : i64]) : unit
  (if (< state.reserved-count (array-length state.reserved-loans))
    (begin
      (set! (array-ref state.reserved-loans state.reserved-count) loan)
      (set! (array-ref state.reserved-places state.reserved-count) place)
      (set! (array-ref state.reserved-results state.reserved-count) result)
      (set! (array-ref state.reserved-sources state.reserved-count) source)
      (set! (array-ref state.reserved-children state.reserved-count) child)
      (set! (array-ref state.reserved-parents state.reserved-count) parent))
    (begin
      (normalize-push! state.reserved-loans loan)
      (normalize-push! state.reserved-places place)
      (normalize-push! state.reserved-results result)
      (normalize-push-source! (&mut state.reserved-sources) source)
      (normalize-push! state.reserved-children child)
      (normalize-push! state.reserved-parents parent)))
  (set! state.reserved-count (+ state.reserved-count 1)))

;; Whether `place` is the storage of a `&mut` that a view binder stands for,
;; its opaque referent: a view is the value in the storage it views, so its
;; referent has the binder's own type, which no reference's has.
(define (normalize-view-reference?
  [state : (& state NormalizeState)]
  [place : i64]) : bool
  (let
    [index : i64 0]
    [found : bool false]
    (while (< index (array-length state.opaque-places))
      (when
        (and
          (= (normalize-reference-kind state place) 2)
          (= (array-ref state.opaque-places index) place)
          (=
            (array-ref state.body.places (array-ref state.opaque-binders index)).type.index
            (array-ref state.body.places place).type.index))
        (set! found true))
      (set! index (+ index 1)))
    found))

;; Activation: each reservation is used once more, then its exclusive loan is
;; issued after every argument was evaluated; the reference temporary holds it.
;; The loan reaches what the references in its place reach
;; (`normalize-access-referents!`), unless it is a store's receiver (a
;; reservation loan from `store-first` to `store-end`): a store writes its
;; place and reaches nothing through it. A store through a view of a `&mut`
;; does: its receiver is the storage holding that reference, and the store
;; writes the referent behind it (#10309).
(define (normalize-activate-reservations!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [mark : i64]
  [store-first : i64]
  [store-end : i64]) : NormalizeUnit
  (let
    [index : i64 mark]
    (while (< index state.reserved-count)
      (let
        [reservation : i64 (array-ref state.reserved-loans index)]
        [receiver? : bool
          (and (>= reservation store-first) (< reservation store-end))]
        [place : i64 (array-ref state.reserved-places index)]
        [result : i64 (array-ref state.reserved-results index)]
        [source : own.OwnershipSource
          (own.ownership-source-copy
            (& (array-ref state.reserved-sources index)))]
        [loan : i64 state.loan-count]
        [loan-source : own.OwnershipSource
          (own.ownership-source-copy (& source))]
        [child : i64 (array-ref state.reserved-children index)]
        (if (>= child 0)
          ;; An implicit reborrow takes its child loan at the boundary; the
          ;; binder is read there and its loan is the solved parent.
          (begin
            (try
              (normalize-emit!
                state
                block
                (own.OwnershipOperation.UseLoan
                  (normalize-loan-id (& state) reservation))
                (& source)))
            (normalize-emit-read! state block place (& source))
            (try
              (normalize-emit!
                state
                block
                (own.OwnershipOperation.Reborrow
                  (normalize-loan-id (& state) child))
                (& source)))
            (unless
              receiver?
              (try
                (normalize-access-referents!
                  state
                  block
                  (normalize-direct-referent-place (& state) place)
                  true
                  (& source))))
            (normalize-emit-assign! state block result (& source))
            (try (normalize-note-origin! state result child))
            (set! index (+ index 1)))
          (begin
            (try
              (normalize-emit!
                state
                block
                (own.OwnershipOperation.UseLoan
                  (normalize-loan-id (& state) reservation))
                (& source)))
            ;; An opaque referent's exclusive loan is issued at activation.
            (try
              (normalize-issue-deferred!
                state
                block
                (array-ref state.reserved-parents index)
                true))
            (try (normalize-charge! state 1 1 0))
            (normalize-loan-append!
              state
              (own.OwnershipLoan
                (normalize-place-id (& state) place)
                own.OwnershipLoanKind.Exclusive
                (normalize-loan-origin
                  (& state)
                  (array-ref state.reserved-parents index))
                loan-source))
            (try
              (normalize-emit!
                state
                block
                (if (< (array-ref state.reserved-parents index) 0)
                  (own.OwnershipOperation.Borrow
                    (normalize-loan-id (& state) loan))
                  (own.OwnershipOperation.Reborrow
                    (normalize-loan-id (& state) loan)))
                (& source)))
            (unless
              (and receiver? (not (normalize-view-reference? (& state) place)))
              (try
                (normalize-access-referents! state block place true (& source))))
            (normalize-emit-assign! state block result (& source))
            (try (normalize-note-origin! state result loan))
            (try (normalize-note-contents! state place result))
            ;; The borrowed place keeps holding the loans of its contents,
            ;; which the reference reaches through it: they are used through
            ;; that place here, so their demands continue through it until
            ;; it is overwritten (`ownership-loan-liveness`).
            (try
              (normalize-note-use!
                state
                block
                (array-ref state.instruction-counts block)
                place))
            (set! index (+ index 1))))))
    (set! state.reserved-count mark)
    (NormalizeUnit.Ok unit)))

(defenum NormalizeBinderLookup
  (Some typed.TypedBinderId)
  (No))

(define (normalize-reborrow!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]
  [place : i64]
  [block : i64]) : NormalizeValueResult
  (try (normalize-charge! state 1 1 0))
  (let
    [node : NormalizeNode (try (normalize-node! state store lease id))]
    [active : i64
      (if (< block 0)
        (try (normalize-block! state (& node.source)))
        block)]
    [value : NormalizeValue
      (try (normalize-reborrow-emit! state (& node) place active))]
    (try (normalize-retain-node! state node value.place))
    (NormalizeValueResult.Ok value)))

(define (normalize-reborrow-emit!
  [state : (&mut state NormalizeState)]
  [node : (& node NormalizeNode)]
  [place : i64]
  [active : i64]) : NormalizeValueResult
  (let
    [loan : i64 state.loan-count]
    [loan-source : own.OwnershipSource
      (try (normalize-source-copy! state (& node.source)))]
    [kept-source : own.OwnershipSource
      (try (normalize-source-copy! state (& node.source)))]
    [result : i64
      (try (normalize-local! state node.type false (& node.source)))]
    (unless
      (and
        (= (array-length node.children) 0)
        (= (array-ref state.body.places place).type.index node.type))
      (return (normalize-value-type-error)))
    ;; The child loan's place and parent are patched to the binder's single
    ;; solved origin; it is issued when the call activates its arguments.
    (try (normalize-charge! state 1 1 0))
    (normalize-loan-append!
      state
      (own.OwnershipLoan
        (normalize-place-id (& state) place)
        own.OwnershipLoanKind.Exclusive
        (own.OwnershipLoanOrigin.Parent (normalize-loan-id (& state) loan))
        loan-source))
    (normalize-push! state.reborrow-loans loan)
    (normalize-push! state.reborrow-places place)
    (let
      [reservation : i64 state.loan-count]
      [reservation-source : own.OwnershipSource
        (try (normalize-source-copy! state (& node.source)))]
      (try (normalize-charge! state 1 1 0))
      (normalize-push! state.reservation-loans reservation)
      (normalize-loan-append!
        state
        (own.OwnershipLoan
          (normalize-place-id (& state) place)
          own.OwnershipLoanKind.Shared
          own.OwnershipLoanOrigin.Direct
          reservation-source))
      (try
        (normalize-emit!
          state
          active
          (own.OwnershipOperation.Borrow
            (normalize-loan-id (& state) reservation))
          (& node.source)))
      ;; The implicit reborrow keeps the binder's own loans live too.
      (try (normalize-note-outlives! state place result))
      (normalize-reserve-push!
        state
        reservation
        place
        result
        kept-source
        loan
        -1))
    (NormalizeValueResult.Ok (NormalizeValue node.type result active))))

;; A whole binder place evaluates nothing; its value is the binder's own place.
;; Index or projection paths are not represented yet.
;; --- Places -----------------------------------------------------------------
;; One step of a typed place, copied out of the store's view.
(defenum NormalizePlaceStep
  (Root typed.TypedBinderId)
  (Projection typed.TypedPlaceId typed.TypedProjectionId))

(defenum NormalizePlaceStepResult
  (Ok NormalizePlaceStep)
  (Err (Box OwnershipNormalizeFailure)))

;; A projection as the normalizer models it: a field ordinal, -1 for the
;; referent of a reference, -3 for an array element, or -2 for a kind outside
;; the subset.
(defstruct NormalizeProjectionStep
  (ordinal i64)
  (result typed.TypedTypeId)
  (container i64))

(defenum NormalizeProjectionStepResult
  (Ok NormalizeProjectionStep)
  (Err (Box OwnershipNormalizeFailure)))

;; A formed place and how it is reached: through the entry loan of the
;; reference parameter `binder` (its referent's places), or owned (-1). An
;; indexed route stands for a part the checker cannot name: every access of
;; it is an access of the whole place `place` (an array's elements, or an owned
;; box's contents, with their own fields inside). A boxed route reaches only
;; box contents and fields, so moving out of it consumes the box.
(defstruct NormalizePlaceRoute
  (place i64)
  (loan i64)
  (binder i64)
  (indexed bool)
  (boxed bool))

(defenum NormalizeRouteResult
  (Ok NormalizePlaceRoute)
  (Err (Box OwnershipNormalizeFailure)))

;; `NormalizeRouteResult` failures (see `normalize-body-unsupported`).
(define (normalize-route-resource) : NormalizeRouteResult
  (NormalizeRouteResult.Err (box OwnershipNormalizeFailure.Resource)))

(define (normalize-place-step!
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedPlaceId]) : NormalizePlaceStepResult
  (match (typed.typed-place-get! store lease id)
    [(typed.TypedPlaceView.Ok row)
      (NormalizePlaceStepResult.Ok
        (match (& row.kind)
          [(typed.TypedPlaceKind.Root binder)
            (NormalizePlaceStep.Root
              (typed.TypedBinderId (normalize-handle-copy binder.handle)))]
          [(typed.TypedPlaceKind.Projection parent step)
            (NormalizePlaceStep.Projection
              (typed.TypedPlaceId (normalize-handle-copy parent.handle))
              (typed.TypedProjectionId (normalize-handle-copy step.handle)))]))]
    [(typed.TypedPlaceView.Err error)
      (NormalizePlaceStepResult.Err
        (box (OwnershipNormalizeFailure.Typed error)))]))

(define (normalize-projection-step!
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedProjectionId]) : NormalizeProjectionStepResult
  (match (typed.typed-projection-get! store lease id)
    [(typed.TypedProjectionView.Ok row)
      (NormalizeProjectionStepResult.Ok
        (NormalizeProjectionStep
          (match (& row.kind)
            [(or (typed.TypedProjectionKind.StructField _ ordinal)
                 (typed.TypedProjectionKind.TupleElement ordinal)
                 (typed.TypedProjectionKind.Payload _ ordinal))
              ordinal]
            [(typed.TypedProjectionKind.Deref) -1]
            [(typed.TypedProjectionKind.ArrayElement) -3]
            ;; A pattern's literal-index element is its own place.
            [(typed.TypedProjectionKind.FixedArrayElement ordinal) ordinal]
            [_ -2])
          (typed.TypedTypeId (normalize-handle-copy row.result-type.handle))
          row.container-type.handle.index))]
    [(typed.TypedProjectionView.Err error)
      (NormalizeProjectionStepResult.Err
        (box (OwnershipNormalizeFailure.Typed error)))]))

;; Marks the classes this body takes fields of: only they get a product shape.
(define (normalize-projected!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]) : NormalizeUnit
  (let
    [count : i64
      (match (typed.typed-place-count! store lease)
        [(typed.TypedCountResult.Ok value) value]
        [(typed.TypedCountResult.Err error)
          (return (normalize-unit-typed error))])]
    [index : i64 0]
    (set! state.place-memo-ids (__tl_make-array typed.TypedHandle count))
    (set! state.place-memo-steps (__tl_make-array NormalizePlaceStep count))
    (while (< index count)
      (let
        [id : typed.TypedPlaceId
          (match (typed.typed-place-at! store lease index)
            [(typed.TypedPlaceResult.Ok value) value]
            [(typed.TypedPlaceResult.Err error)
              (return (normalize-unit-typed error))])]
        (try (normalize-charge! state 0 1 0))
        (let
          [place-step : NormalizePlaceStep
            (try (normalize-place-step! store lease id))]
          (set!
            (array-ref state.place-memo-ids index)
            (typed.typed-handle-copy (& id.handle)))
          (set!
            (array-ref state.place-memo-steps index)
            (normalize-place-step-copy (& place-step)))
          (match place-step
            [(NormalizePlaceStep.Projection _ projection)
              (let
                [step : NormalizeProjectionStep
                  (try (normalize-projection-step! store lease projection))]
                (when
                  (and
                    (= step.ordinal -1)
                    (not
                      (try
                        (normalize-arena-box-type!
                          (& state)
                          store
                          lease
                          step.container)))
                    (try
                      (normalize-owned-box!
                        (& state)
                        store
                        lease
                        step.container)))
                  (normalize-box-contents!
                    state
                    step.container
                    step.result.handle.index))
                (when
                  (and
                    (>= step.ordinal 0)
                    (< step.container (array-length state.classes))
                    (>= (array-ref state.classes step.container).key 0))
                  (let
                    [key : i64 (array-ref state.classes step.container).key]
                    ;; A view's fields are its referent's (reached through
                    ;; its loan): that struct is projected too.
                    [referent : i64
                      (array-ref state.classes step.container).referent]
                    [referent-key : i64
                      (if (and
                        (> (array-ref state.classes step.container).reference 0)
                        (>= referent 0)
                        (< referent (array-length state.classes)))
                        (array-ref state.classes referent).key
                        -1)]
                    (normalize-extend! state.projected (+ key 1) false bool)
                    (set! (array-ref state.projected key) true)
                    (when
                      (>= referent-key 0)
                      (normalize-extend!
                        state.projected
                        (+ referent-key 1)
                        false
                        bool)
                      (set! (array-ref state.projected referent-key) true)))))]
            [_ unit]))
        (set! index (+ index 1))))
    (NormalizeUnit.Ok unit)))

(define (normalize-place-step-copy [step : (& step NormalizePlaceStep)]) : NormalizePlaceStep
  (match step
    [(NormalizePlaceStep.Root binder)
      (NormalizePlaceStep.Root
        (typed.TypedBinderId (normalize-handle-copy binder.handle)))]
    [(NormalizePlaceStep.Projection parent projection)
      (NormalizePlaceStep.Projection
        (typed.TypedPlaceId (normalize-handle-copy parent.handle))
        (typed.TypedProjectionId (normalize-handle-copy projection.handle)))]))

;; `normalize-place-step!` for a place `normalize-projected!` fetched: it has
;; the same step (the store does not change while a body normalizes).
(define (normalize-place-step-of!
  [state : (& state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedPlaceId]) : NormalizePlaceStepResult
  (if (and
    (>= id.handle.index 0)
    (< id.handle.index (array-length state.place-memo-ids))
    (typed.typed-handle-equal?
      (& (array-ref state.place-memo-ids id.handle.index))
      (& id.handle)))
    (NormalizePlaceStepResult.Ok
      (normalize-place-step-copy
        (& (array-ref state.place-memo-steps id.handle.index))))
    (normalize-place-step! store lease id)))

;; The place of field `ordinal` of a product place, or -1.
(define (normalize-field-place
  [state : (& state NormalizeState)]
  [parent : i64]
  [ordinal : i64]) : i64
  (let
    [index : i64 (+ parent 1)]
    [found : i64 -1]
    (while (and (< found 0) (< index state.place-count))
      (match (& (array-ref state.body.places index).projection)
        [(own.OwnershipProjection.Field owner number)
          (when
            (= owner.index parent)
            ;; `normalize-field-places!` appends a parent's fields together
            ;; in ordinal order, so its first field locates the rest.
            (let
              [target : i64 (+ index (- ordinal number))]
              (if (= number ordinal)
                (set! found index)
                (when
                  (and
                    (> target index)
                    (< target state.place-count)
                    (normalize-field-place-at? state target parent ordinal))
                  (set! found target)))))]
        [_ unit])
      (set! index (+ index 1)))
    found))

(define (normalize-field-place-at?
  [state : (& state NormalizeState)]
  [index : i64]
  [parent : i64]
  [ordinal : i64]) : bool
  (match (& (array-ref state.body.places index).projection)
    [(own.OwnershipProjection.Field owner number)
      (and (= owner.index parent) (= number ordinal))]
    [_ false]))

;; Owned box contents the body dereferences are the box's one field (a box
;; holding references is classed as a holder of their loans, without contents
;; in its class): their parts have places of their own, as a tuple's do, so
;; a part borrowed or moved out is told apart from its siblings (#10486).
(define (normalize-box-contents!
  [state : (&mut state NormalizeState)]
  [container : i64]
  [contents : i64]) : unit
  (when
    (and
      (>= container 0)
      (< container (array-length state.classes))
      (>= (array-ref state.classes container).key 0))
    (let
      [key : i64 (array-ref state.classes container).key]
      (normalize-extend! state.box-contents (+ key 1) -1 i64)
      (set! (array-ref state.box-contents key) contents))))

;; Whether the contents (typed type `contents`) of the owned box with class key
;; `key` reach that box's type again through the shapes this body gives (a
;; recursive type): that box keeps its contents whole, the cycle cut there.
(define (normalize-box-recursive?
  [state : (& state NormalizeState)]
  [key : i64]
  [contents : i64]) : bool
  (let
    [pending : (__tl_dyn-array i64) (normalize-no-i64s)]
    [seen : (__tl_dyn-array bool)
      (__tl_make-array bool (array-length state.classes))]
    [cursor : i64 0]
    [found : bool false]
    (normalize-push-i64! (&mut pending) contents)
    (while (and (not found) (< cursor (array-length pending)))
      (let
        [type : i64 (array-ref pending cursor)]
        [class : i64
          (if (and
            (>= type 0)
            (< type (array-length state.classes))
            (not (array-ref seen type)))
            (array-ref state.classes type).key
            -1)]
        (when
          (>= class 0)
          (set! (array-ref seen type) true)
          (cond
            [(= class key) (set! found true)]
            [(and
                (< class (array-length state.box-contents))
                (>= (array-ref state.box-contents class) 0))
              (normalize-push-i64!
                (&mut pending)
                (array-ref state.box-contents class))]
            [(and
                (< class (array-length state.projected))
                (array-ref state.projected class)
                (< class (array-length state.products)))
              (let
                [ordinal : i64 0]
                (while (<
                  ordinal
                  (array-length (array-ref state.products class).fields))
                  (normalize-push-i64!
                    (&mut pending)
                    (array-ref (array-ref state.products class).fields ordinal))
                  (set! ordinal (+ ordinal 1))))]
            [else unit])))
      (set! cursor (+ cursor 1)))
    found))

;; Whether a dereference of typed type `container` reaches owned box contents:
;; an owned box, not a view of one (a box read through a reference, #8927).
(define (normalize-owned-box!
  [state : (& state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [container : i64]) : NormalizeBool
  (NormalizeBool.Ok
    (or
      (normalize-box-class? state container)
      (and
        (= (try (normalize-box-type! store lease container)) 1)
        (= (try (normalize-box-view! state store lease container)) 0)))))

;; Whether typed type `container` is an owned box (its class has contents).
(define (normalize-box-class?
  [state : (& state NormalizeState)]
  [container : i64]) : bool
  (and
    (>= container 0)
    (< container (array-length state.classes))
    (= (array-ref state.classes container).reference 0)
    (>= (array-ref state.classes container).referent 0)))

;; Whether a dereference of the place at `route` to type `type` names that
;; place itself: the place is no reference, has type `type`, and its typed
;; type `container` is a represented value class with no referent (no view,
;; no box contents).
(define (normalize-owned-deref?
  [state : (& state NormalizeState)]
  [route : (& route NormalizePlaceRoute)]
  [container : i64]
  [type : i64]) : bool
  (and
    (>= route.place 0)
    (>= container 0)
    (< container (array-length state.classes))
    (>= (array-ref state.classes container).key 0)
    (= (array-ref state.classes container).reference 0)
    (< (array-ref state.classes container).referent 0)
    (= (normalize-reference-kind state route.place) 0)
    (= (array-ref state.body.places route.place).type.index type)))

;; The referent of a reference parameter, reached through its entry loan, or
;; of a local reference binder holding exactly one loan (`local-referents`),
;; reached through that loan. Any other reference's referent is outside the
;; place subset (place -1).
(define (normalize-deref-route
  [state : (&mut state NormalizeState)]
  [route : (& route NormalizePlaceRoute)]) : NormalizePlaceRoute
  (let
    [index : i64 0]
    [found : NormalizePlaceRoute (NormalizePlaceRoute -1 -1 -1 false false)]
    (when
      (< route.loan 0)
      (while (< index (array-length state.referent-binders))
        (when
          (and
            (= (array-ref state.referent-binders index) route.place)
            (not
              (normalize-i64-member? (& state.frame-view-places) route.place)))
          (set!
            found
            (NormalizePlaceRoute
              (array-ref state.referent-places index)
              (array-ref state.parameter-loans index)
              route.place
              false
              false)))
        (set! index (+ index 1)))
      (when
        (< found.place 0)
        (let
          [loan : i64 (normalize-local-referent-loan (& state) route.place)]
          (when
            (>= loan 0)
            (normalize-push! state.deref-places route.place)
            (normalize-push! state.deref-loans loan)
            (set!
              found
              (NormalizePlaceRoute
                (array-ref state.body.loans loan).place.index
                loan
                route.place
                false
                false))))))
    found))

;; The referent of any other reference place, reached while a place is
;; formed: one synthetic initialized place per reference, borrowed (shared or
;; exclusive like the reference) where the place is formed. The access also
;; reads the reference, which uses every loan it may hold; this loan only
;; orders accesses through the reference, and nothing moves out of it.
;; With PART the place is one part of type `type` of a view's referent
;; (`normalize-place-route`'s field of an unshaped view).
(define (normalize-opaque-referent!
  [state : (&mut state NormalizeState)]
  [route : (& route NormalizePlaceRoute)]
  [type : i64]
  [part : bool]) : NormalizeRouteResult
  (normalize-opaque-referent-of!
    state
    route
    type
    (if (and (>= route.place 0) (not route.indexed))
      (normalize-reference-kind (& state) route.place)
      0)
    part))

;; The referent of a reference of kind `kind` (1 shared, 2 mutable) held at
;; `route`: a reference place, or an unnamed element of the array `route`
;; reaches (all its elements' referents share one synthetic place, and the
;; access reads the whole array, using every loan it holds). A mutable
;; reference reached through a shared loan grants shared access only (Rust
;; E0596/E0594 through `& &mut T`): its referent's loan is shared. A binder
;; of a match on a view is reached through that view's loan. A view's
;; referent parts (PART) are one synthetic place per type, so reading one part
;; leaves another of a different type reachable (#10373).
(define (normalize-opaque-referent-of!
  [state : (&mut state NormalizeState)]
  [route : (& route NormalizePlaceRoute)]
  [type : i64]
  [reference-kind : i64]
  [part : bool]) : NormalizeRouteResult
  (let
    [none : NormalizePlaceRoute (NormalizePlaceRoute -1 -1 -1 false false)]
    ;; A `&` held in a part of a view binder is no view, as a binder of one
    ;; is not (`normalize-note-view-binder!`): its referent is outside the
    ;; viewed place, so only a `&mut` takes its holder's route.
    [via : i64
      (cond
        [(>= route.loan 0) route.loan]
        [(= reference-kind 1)
          (normalize-route-parent (& state) (- -2 route.place))]
        [else (normalize-place-route (& state) route.place)])]
    [kind : i64
      (if (and
        (= reference-kind 2)
        (>= via 0)
        (not (normalize-writable-loan? (& state) via)))
        1
        reference-kind)]
    (if (or (< state.form-block 0) (= kind 0) (< type 0))
      (NormalizeRouteResult.Ok none)
      (let
        [index : i64 0]
        [place : i64 -1]
        [slot : i64 -1]
        ;; The path this formation reaches the referent by
        ;; (`opaque-prefix-loans`).
        [prefix : i64
          (cond [(>= route.loan 0) route.loan] [(< via 0) -1] [else -2])]
        ;; The referent of `type` when one was formed, else (unless PART) the
        ;; last one formed, whatever its type: a view binder's whole referent
        ;; and its parts (`normalize-place!`) are all formed from it.
        [any : i64 -1]
        (while (< index (array-length state.opaque-binders))
          (when
            (= (array-ref state.opaque-binders index) route.place)
            (set! any index)
            (when
              (=
                (array-ref
                  state.body.places
                  (array-ref state.opaque-places index)).type.index
                type)
              (set! place (array-ref state.opaque-places index))
              (set! slot index)))
          (set! index (+ index 1)))
        (when
          (and (< slot 0) (not part) (>= any 0))
          (set! place (array-ref state.opaque-places any))
          (set! slot any))
        ;; A later formation through a writable path is the one an exclusive
        ;; access goes by; one through a shared reference (`s.slot` for
        ;; `s = (& (deref x))`) cannot be.
        (when
          (and
            (>= slot 0)
            (or
              (< prefix 0)
              (own.ownership-loan-exclusive?
                (& (array-ref state.body.loans prefix)))))
          (set! (array-ref state.opaque-prefix-loans slot) prefix))
        (let
          [source : own.OwnershipSource
            (try (normalize-place-source-copy! state route.place))]
          [referent : i64
            (if (>= place 0)
              place
              (let
                [fresh : i64
                  (try (normalize-local! state type true (& source)))]
                (normalize-push! state.opaque-binders route.place)
                (normalize-push! state.opaque-places fresh)
                (normalize-push! state.opaque-kinds reference-kind)
                (normalize-push! state.opaque-prefix-loans prefix)
                (normalize-note-deref! state fresh route.place)
                fresh))]
          [loan : i64 state.loan-count]
          (unless
            (= (array-ref state.body.places referent).type.index type)
            (return (NormalizeRouteResult.Ok none)))
          (try (normalize-charge! state 1 1 0))
          (normalize-loan-append!
            state
            (own.OwnershipLoan
              (normalize-place-id (& state) referent)
              (if (= kind 2)
                own.OwnershipLoanKind.Exclusive
                own.OwnershipLoanKind.Shared)
              own.OwnershipLoanOrigin.Direct
              source))
          (normalize-push! state.deferred-loans loan)
          (cond
            [(and (= reference-kind 2) (= kind 1))
              (normalize-push! state.downgraded-loans loan)]
            [(and
              (>= via 0)
              (or
                (< route.loan 0)
                (and
                  (= kind 2)
                  (not
                    (own.ownership-loan-exclusive?
                      (& (array-ref state.body.loans via)))))))
              (normalize-push! state.opaque-route-loans loan)
              (normalize-push! state.opaque-route-parents via)]
            [else unit])
          ;; A reference behind another reference is read through that
          ;; reference's loan here (its own loans are used at this read);
          ;; accesses then use the outer reference binder.
          (if (< route.loan 0)
            (NormalizeRouteResult.Ok
              (NormalizePlaceRoute referent loan route.place false false))
            (let
              [read-source : own.OwnershipSource
                (try (normalize-loan-source-copy! state loan))]
              (try
                (normalize-emit!
                  state
                  state.form-block
                  (own.OwnershipOperation.AccessThrough
                    (normalize-loan-id (& state) route.loan)
                    (normalize-place-id (& state) route.place)
                    own.OwnershipAccess.Read)
                  (& read-source)))
              (try
                (normalize-note-use!
                  state
                  state.form-block
                  (- (array-ref state.instruction-counts state.form-block) 1)
                  route.place))
              (NormalizeRouteResult.Ok
                (NormalizePlaceRoute referent loan route.binder false false)))))))))

;; A whole overwrite of `place` (a binder, a field, or a struct holding
;; references) stores new references in it and in the places under it: each
;; opaque referent formed through one of them stands for what the new
;; reference points at from here on, so the loans it had leave the conflict
;; set, still held by whatever holds them (`own.OwnershipOperation.KillLoans`;
;; Rust NLL kills the loans of `*P` at an assignment to `P` or a prefix of
;; it). A referent first formed textually after this point is not killed here
;; (a loop path back to it keeps its loans: conservative), and neither is one
;; reached through an element, a view's part or another reference.
(define (normalize-kill-referents!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [place : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [count : i64 (array-length state.opaque-binders)]
    [index : i64 0]
    (try (normalize-charge! state 0 count 0))
    (while (< index count)
      (let
        [binder : i64 (array-ref state.opaque-binders index)]
        ;; Each entry is a distinct referent place.
        [referent : i64 (array-ref state.opaque-places index)]
        (when
          (and
            (>= binder 0)
            (!= (array-ref state.opaque-kinds index) 0)
            (!= (normalize-reference-kind (& state) binder) 0)
            (not (normalize-i64-member? (& state.frame-view-places) binder))
            (own.ownership-descendant? (& state.body) binder place))
          (try
            (normalize-emit!
              state
              block
              (own.OwnershipOperation.KillLoans
                (normalize-place-id (& state) referent))
              source))))
      (set! index (+ index 1)))
    (NormalizeUnit.Ok unit)))

;; The loan a local reference binder was initialized from, or -1.
(define (normalize-local-referent-loan
  [state : (& state NormalizeState)]
  [place : i64]) : i64
  (let
    [index : i64 (- (array-length state.local-referents) 1)]
    [found : i64 -1]
    (while (and (< found 0) (>= index 0))
      (when
        (= (array-ref state.local-referents index) place)
        (set! found (array-ref state.local-referent-loans index)))
      (set! index (- index 1)))
    found))

;; A copy `dest` of the reference or view `source` (copied by `expression`)
;; refers to its referent through the same loan (`local-referents`), so a
;; copied mutable view stays one.
(define (normalize-note-copied-referent!
  [state : (&mut state NormalizeState)]
  [source : i64]
  [dest : i64]
  [type : i64]
  [expression : i64]) : unit
  (let
    [referent : i64 (normalize-local-referent-loan (& state) source)]
    (when
      (and (>= referent 0) (normalize-copy-type? (& state) type))
      (normalize-push! state.local-referents dest)
      (normalize-push! state.local-referent-loans referent)
      (when
        (normalize-view-loan? (& state) referent)
        (normalize-view-site! state referent expression)))))

(define (normalize-view-site!
  [state : (&mut state NormalizeState)]
  [loan : i64]
  [expression : i64]) : unit
  (when
    (>= expression 0)
    (normalize-push! state.view-site-loans loan)
    (normalize-push! state.view-site-exprs expression)))

;; The expressions of the view sites whose loan a write made exclusive.
(define (normalize-mutable-views [state : (& state NormalizeState)]) : (__tl_dyn-array
    i64)
  (let
    [views : (__tl_dyn-array i64) (normalize-no-i64s)]
    [index : i64 0]
    (while (< index (array-length state.view-site-loans))
      (when
        (own.ownership-loan-exclusive?
          (&
            (array-ref state.body.loans (array-ref state.view-site-loans index))))
        (normalize-push! views (array-ref state.view-site-exprs index)))
      (set! index (+ index 1)))
    views))

;; The single loan noted directly on a reference value's place, or -1.
(define (normalize-direct-origin
  [state : (& state NormalizeState)]
  [place : i64]) : i64
  (let
    [index : i64 0]
    [found : i64 -1]
    [count : i64 0]
    (while (< index state.origin-count)
      (when
        (= (array-ref state.origin-places index) place)
        (set! found (array-ref state.origin-loans index))
        (set! count (+ count 1)))
      (set! index (+ index 1)))
    (if (= count 1)
      found
      -1)))

;; A fixed array, through region tags.
;; 1 when typed type `container` is a box, whatever the loans its contents
;; hold, else 0.
(define (normalize-box-type!
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [container : i64]) : NormalizeInt
  (if (< container 0)
    (NormalizeInt.Ok 0)
    (match (typed.typed-type-value-at! store lease container)
      [(typed.TypedTypeValueResult.Ok value)
        (NormalizeInt.Ok
          (if (normalize-box-ast-type? (& value))
            1
            0))]
      [(typed.TypedTypeValueResult.Err error) (normalize-int-typed error)])))

;; 1 when typed type `container`, a box, is a view of one (a region-tagged
;; box read through a reference): its class names the box it views as its
;; referent.
(define (normalize-box-view!
  [state : (& state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [container : i64]) : NormalizeInt
  (if (and
    (< container (array-length state.classes))
    (> (array-ref state.classes container).reference 0)
    (>= (array-ref state.classes container).referent 0))
    (match (typed.typed-type-value-at!
      store
      lease
      (array-ref state.classes container).referent)
      [(typed.TypedTypeValueResult.Ok value)
        (NormalizeInt.Ok
          (if (normalize-box-ast-type? (& value))
            1
            0))]
      [(typed.TypedTypeValueResult.Err error) (normalize-int-typed error)])
    (NormalizeInt.Ok 0)))

(define (normalize-box-ast-type? [ty : (& ty ast.AstType)]) : bool
  (match ty
    [(ast.AstType.Box _) true]
    [(ast.AstType.Region _ inner)
      (let
        [inner-ty : ast.AstType (ast.ty-node-get inner)]
        (normalize-box-ast-type? (& inner-ty)))]
    [_ false]))

;; Whether typed type `container` is an arena-tagged `Box` (region-tagged box
;; whose arena region was erased in `state.classes`, not a reference view of a
;; box).
(define (normalize-arena-box-type!
  [state : (& state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [container : i64]) : NormalizeBool
  (NormalizeBool.Ok
    (and
      (try (normalize-view-type! store lease container))
      (= (try (normalize-box-type! store lease container)) 1)
      (= (try (normalize-box-view! state store lease container)) 0))))

;; The arena-allocated referent place of an arena-tagged `Box` binder: separate
;; from the binder's own stack slot so the slot retires when its scope ends
;; while borrows through `(deref b)` live with the arena. Reading `route.place`
;; here preserves move and exclusivity checks on the binder itself.
(define (normalize-arena-box-referent!
  [state : (&mut state NormalizeState)]
  [route : (& route NormalizePlaceRoute)]
  [type : i64]
  [use-source : (& use-source own.OwnershipSource)]) : NormalizeRouteResult
  (if (< type 0)
    (NormalizeRouteResult.Ok (NormalizePlaceRoute -1 -1 -1 false false))
    (let
      [index : i64 0]
      [found : i64 -1]
      (while (< index (array-length state.arena-box-binders))
        (when
          (= (array-ref state.arena-box-binders index) route.place)
          (set! found (array-ref state.arena-box-places index)))
        (set! index (+ index 1)))
      (let
        [referent : i64
          (if (>= found 0)
            found
            (let
              [place-source : own.OwnershipSource
                (try (normalize-place-source-copy! state route.place))]
              [fresh : i64
                (try (normalize-local! state type true (& place-source)))]
              (normalize-push! state.arena-box-binders route.place)
              (normalize-push! state.arena-box-places fresh)
              (normalize-note-deref! state fresh route.place)
              fresh))]
        (unless
          (= (array-ref state.body.places referent).type.index type)
          (return
            (NormalizeRouteResult.Ok (NormalizePlaceRoute -1 -1 -1 false false))))
        (when
          (>= state.form-block 0)
          (normalize-emit-read! state state.form-block route.place use-source)
          (try
            (normalize-note-use!
              state
              state.form-block
              (- (array-ref state.instruction-counts state.form-block) 1)
              route.place)))
        (NormalizeRouteResult.Ok
          (NormalizePlaceRoute referent -1 -1 false false))))))

(define (normalize-arena-box-binder
  [state : (& state NormalizeState)]
  [place : i64]) : i64
  (let
    [root : i64 (normalize-place-root state place)]
    [index : i64 0]
    [found : i64 -1]
    (while (and (< found 0) (< index (array-length state.arena-box-places)))
      (when
        (= (array-ref state.arena-box-places index) root)
        (set! found (array-ref state.arena-box-binders index)))
      (set! index (+ index 1)))
    found))

(define (normalize-fixed-array-type? [ty : (& ty ast.AstType)]) : bool
  (match ty
    [(ast.AstType.Array _ _) true]
    [(ast.AstType.Region _ inner)
      (let
        [inner-ty : ast.AstType (ast.ty-node-get inner)]
        (normalize-fixed-array-type? (& inner-ty)))]
    [_ false]))

;; Read the place `route` names through the loan it was formed with, where
;; it is being formed.
(define (normalize-read-through!
  [state : (&mut state NormalizeState)]
  [route : (& route NormalizePlaceRoute)]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (normalize-emit!
    state
    state.form-block
    (own.OwnershipOperation.AccessThrough
      (normalize-loan-id (& state) route.loan)
      (normalize-place-id (& state) route.place)
      own.OwnershipAccess.Read)
    source))

(define (normalize-place!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedPlaceId]
  [use-source : (& use-source own.OwnershipSource)]
  [depth : i64]) : NormalizeRouteResult
  (when (> depth state.limits.depth) (return (normalize-route-resource)))
  (try (normalize-charge! state 0 1 0))
  (match (try (normalize-place-step-of! (& state) store lease id))
    [(NormalizePlaceStep.Root binder)
      (NormalizeRouteResult.Ok
        (NormalizePlaceRoute
          (try (normalize-binder! state store lease binder))
          -1
          -1
          false
          false))]
    [(NormalizePlaceStep.Projection parent projection)
      (let
        [route : NormalizePlaceRoute
          (try
            (normalize-place! state store lease parent use-source (+ depth 1)))]
        [step : NormalizeProjectionStep
          (try (normalize-projection-step! store lease projection))]
        [_fixed : unit
          (when
            (= step.ordinal -3)
            (match (typed.typed-type-value-at! store lease step.container)
              [(typed.TypedTypeValueResult.Ok container)
                (when
                  (normalize-fixed-array-type? (& container))
                  (set! state.walk-fixed true))]
              [(typed.TypedTypeValueResult.Err _) unit]))]
        [type : i64 (try (normalize-type! state store lease step.result))]
        ;; A box holding references is classed as a holder of their loans,
        ;; yet its contents are still the box's own: they are reached through
        ;; the whole box and hold its loans, as a reference's referent does
        ;; not. A view of a box (one read through a reference, #8927) is not
        ;; the box: its contents are the referent's, reached through its loan.
        [arena-box-step? : bool
          (and
            (= step.ordinal -1)
            (try
              (normalize-arena-box-type! (& state) store lease step.container)))]
        [box-step? : bool
          (and
            (= step.ordinal -1)
            (try (normalize-owned-box! (& state) store lease step.container)))]
        [target : NormalizePlaceRoute
          (cond
            ;; Below an unnamed part only referents are out of reach; an
            ;; element below it is no longer box contents alone.
            ;; A reference held in an unnamed element is dereferenced
            ;; opaquely, through the whole array.
            [(and route.indexed (= step.ordinal -1) (not box-step?))
              (let
                [kind : i64
                  (if (and
                    (>= step.container 0)
                    (< step.container (array-length state.classes)))
                    (array-ref state.classes step.container).reference
                    0)]
                (try
                  (normalize-opaque-referent-of!
                    state
                    (& route)
                    type
                    kind
                    false)))]
            [route.indexed
              (if (= step.ordinal -2)
                (NormalizePlaceRoute -1 -1 -1 false false)
                (NormalizePlaceRoute
                  route.place
                  route.loan
                  route.binder
                  true
                  (and route.boxed (!= step.ordinal -3))))]
            [(and arena-box-step? (< route.loan 0))
              (try
                (normalize-arena-box-referent! state (& route) type use-source))]
            ;; Owned box contents are the box's one field when the body
            ;; dereferences it (`normalize-box-contents!`), else a part
            ;; reached as the whole box. Moving a part reached so out
            ;; consumes the outermost box entered (`walk-box`).
            [box-step?
              (let
                [contents : i64
                  (if (=
                    (array-length
                      (normalize-product-fields
                        (& state)
                        (array-ref state.body.places route.place).type.index))
                    1)
                    (try (normalize-field-place! state route.place 0))
                    -1)]
                (unless route.boxed (set! state.walk-box route.place))
                (if (>= contents 0)
                  (NormalizePlaceRoute
                    contents
                    route.loan
                    route.binder
                    false
                    true)
                  (NormalizePlaceRoute
                    route.place
                    route.loan
                    route.binder
                    true
                    true)))]
            [(>= step.ordinal 0)
              (let
                [own : i64
                  (try (normalize-field-place! state route.place step.ordinal))]
                ;; A reassigned view binder that may hold its own frame's
                ;; value here: its field is its own (`normalize-view-own!`).
                [own-frame : i64
                  (if (< own 0)
                    -2
                    (try
                      (normalize-view-own!
                        state
                        (& route)
                        (array-ref state.body.places route.place).type.index)))]
                (cond
                  [(>= own-frame 0)
                    (NormalizePlaceRoute own -1 route.binder false false)]
                  ;; A part of box contents without a place of its own (a
                  ;; payload) is reached as the whole box, as before the
                  ;; contents had places.
                  [(and route.boxed (< own 0))
                    (NormalizePlaceRoute
                      state.walk-box
                      route.loan
                      route.binder
                      true
                      true)]
                  ;; A view without fields of its own (typing gives a view of
                  ;; a struct holding a `&mut` no shape, as a binder of a
                  ;; payload matched through `&` is, #10332): its field is a
                  ;; part of its referent, reached through the view's loan.
                  ;; It is that referent's field when the referent has field
                  ;; places, so a loan of the whole referent (a borrow of the
                  ;; binder, `normalize-view-binder-referent!`) covers it.
                  ;; Else it is one opaque part per type (#10373), and the
                  ;; access reads the whole referent first, so a live `&mut`
                  ;; of the binder conflicts with it (#10400). A view binder
                  ;; with fields of its own (shaped because the body projects
                  ;; its type elsewhere) still stands for its referent: its
                  ;; field is the one a borrow of the field reaches through a
                  ;; dereference, so a read of it while that `&mut` lives
                  ;; conflicts with it (E0503, #10446).
                  [(or
                      (< own 0)
                      (and
                        (normalize-view-route?
                          (& state)
                          (& route)
                          step.container)
                        (try
                          (normalize-view-binder-route?
                            (& state)
                            store
                            lease
                            (& route)))))
                    (if (normalize-view-route?
                      (& state)
                      (& route)
                      step.container)
                      (let
                        [named : i64
                          (try
                            (normalize-class-referent-type!
                              state
                              store
                              lease
                              step.container))]
                        [derefed : NormalizePlaceRoute
                          (try
                            (normalize-view-referent!
                              state
                              (& route)
                              (if (> named 0)
                                named
                                (array-ref state.body.places route.place).type.index)))]
                        [field : i64
                          (if (< derefed.place 0)
                            -1
                            (try
                              (normalize-field-place!
                                state
                                derefed.place
                                step.ordinal)))]
                        (cond
                          [(>= field 0)
                            (try
                              (normalize-narrow-view-loan!
                                state
                                store
                                lease
                                (& derefed)
                                field))
                            (NormalizePlaceRoute
                              field
                              derefed.loan
                              derefed.binder
                              false
                              false)]
                          [(< derefed.loan 0)
                            (try
                              (normalize-opaque-referent!
                                state
                                (& route)
                                type
                                true))]
                          [else
                            (try
                              (normalize-read-through!
                                state
                                (& derefed)
                                use-source))
                            (try
                              (normalize-opaque-referent!
                                state
                                (& route)
                                type
                                true))]))
                      (NormalizePlaceRoute -1 -1 -1 false false))]
                  [(and
                      (!= (array-ref state.body.places own).type.index type)
                      (normalize-view-route? (& state) (& route) step.container))
                    ;; The field of a view (a struct read through a reference)
                    ;; whose own part is a view of it: the referent's field,
                    ;; reached through the view's loan as a dereference is.
                    (let
                      [derefed : NormalizePlaceRoute
                        (try
                          (normalize-view-referent!
                            state
                            (& route)
                            (try
                              (normalize-class-referent-type!
                                state
                                store
                                lease
                                step.container))))]
                      (if (< derefed.place 0)
                        (NormalizePlaceRoute -1 -1 -1 false false)
                        (NormalizePlaceRoute
                          (try
                            (normalize-field-place!
                              state
                              derefed.place
                              step.ordinal))
                          derefed.loan
                          derefed.binder
                          false
                          false)))]
                  [else
                    (try
                      (normalize-narrow-view-loan!
                        state
                        store
                        lease
                        (& route)
                        own))
                    (NormalizePlaceRoute
                      own
                      route.loan
                      route.binder
                      false
                      route.boxed)]))]
            ;; A dereference typing records on an owned value (a field read
            ;; through an arena-tagged parameter, #10491): a value holding no
            ;; reference, view or box contents is its own referent.
            [(and
                (= step.ordinal -1)
                (not arena-box-step?)
                (normalize-owned-deref? (& state) (& route) step.container type))
              route]
            ;; A reference whose loan holds a larger place (box contents, an
            ;; element) reaches a part of it.
            [(= step.ordinal -1)
              (let
                [found : NormalizePlaceRoute
                  (normalize-deref-route state (& route))]
                ;; A dereference of anything but a view binder's own place
                ;; leaves the memory that binder views or holds.
                [_left : unit
                  (unless
                    (= route.place state.formed-view)
                    (set! state.formed-view -1))]
                ;; A reassigned view binder that may hold its own frame's
                ;; value here is its own referent (`normalize-view-own!`).
                [own : i64
                  (if (< found.place 0)
                    (try (normalize-view-own! state (& route) type))
                    -1)]
                [derefed : NormalizePlaceRoute
                  (cond
                    [(>= own 0)
                      (NormalizePlaceRoute own -1 route.binder false false)]
                    [(< found.place 0)
                      (try
                        (normalize-opaque-referent! state (& route) type false))]
                    [else found])]
                (if (and
                  (>= derefed.place 0)
                  (>= derefed.loan 0)
                  (!=
                    (array-ref state.body.places derefed.place).type.index
                    type))
                  (NormalizePlaceRoute
                    derefed.place
                    derefed.loan
                    derefed.binder
                    true
                    false)
                  derefed))]
            [(= step.ordinal -3)
              (NormalizePlaceRoute
                route.place
                route.loan
                route.binder
                true
                false)]
            [else (NormalizePlaceRoute -1 -1 -1 false false)])]
        (if (or
          (< target.place 0)
          (and
            (not target.indexed)
            (!= (array-ref state.body.places target.place).type.index type)))
          (NormalizeRouteResult.Err
            (box
              (OwnershipNormalizeFailure.Unsupported
                "ownership normalization: projection outside the place subset")))
          (begin
            (unless
              target.indexed
              (normalize-note-typed!
                state
                target.place
                step.result.handle.index))
            (NormalizeRouteResult.Ok target))))]))

;; Forming a place evaluates its index children in root-to-leaf order (each a
;; value); the route is left for the consumer, which accesses the place after
;; them.
(define (normalize-form-place!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [place : typed.TypedPlaceId]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (let
    [active : i64 block]
    [index : i64 0]
    (while (< index (array-length node.children))
      (let
        [value : NormalizeValue
          (try
            (normalize-walk-child! state store lease node index active depth))]
        (when
          (< value.block 0)
          (return
            (normalize-value-structural
              "ownership normalization: diverging place index")))
        (set! active value.block)
        (set! index (+ index 1))))
    (let
      [_form : unit (set! state.form-block active)]
      [_fixed : unit
        (begin
          (set! state.walk-fixed false)
          (set! state.walk-box -1))]
      [_view : unit (set! state.formed-view -1)]
      [route : NormalizePlaceRoute
        (try (normalize-place! state store lease place (& node.source) 0))]
      (set! state.form-block -1)
      (unless
        (or
          route.indexed
          (= (array-ref state.body.places route.place).type.index node.type))
        (return (normalize-value-type-error)))
      (set! state.formed-loan route.loan)
      (set! state.formed-binder route.binder)
      (set! state.formed-indexed route.indexed)
      (set!
        state.formed-box
        (if route.boxed
          state.walk-box
          -1))
      (set! state.formed-fixed state.walk-fixed)
      (NormalizeValueResult.Ok (NormalizeValue node.type route.place active)))))

;; Taking a place's value: an owned place copies or moves (a field moves out
;; alone); a place behind a reference parameter is only copied, as a read
;; through its entry loan by a use of the reference.
;; Whether the place an occurrence forms is a part of owned box contents (a
;; field, element or payload below the `deref`) rather than the contents
;; themselves: its last projection is not the `deref`.
(define (normalize-box-part-place?
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]) : bool
  (let
    [place : NormalizeMaybePlace
      (match (typed.typed-occurrence-get! store lease id)
        [(typed.TypedNodeResult.Ok occurrence)
          (match (& occurrence.operation)
            [(typed.TypedOperation.FormPlace place)
              (NormalizeMaybePlace.Some
                (typed.TypedPlaceId (typed.typed-handle-copy (& place.handle))))]
            ;; ArenaScope (as Sequence) takes this arm.
            [_ NormalizeMaybePlace.No])]
        [(typed.TypedNodeResult.Err _) NormalizeMaybePlace.No])]
    [step : NormalizeMaybeProjection
      (match place
        [(NormalizeMaybePlace.No) NormalizeMaybeProjection.No]
        [(NormalizeMaybePlace.Some place-id)
          (match (typed.typed-place-get! store lease place-id)
            [(typed.TypedPlaceView.Ok row)
              (match (& row.kind)
                [(typed.TypedPlaceKind.Projection _ step)
                  (NormalizeMaybeProjection.Some
                    (typed.TypedProjectionId
                      (typed.typed-handle-copy (& step.handle))))]
                [_ NormalizeMaybeProjection.No])]
            [(typed.TypedPlaceView.Err _) NormalizeMaybeProjection.No])])]
    (match step
      [(NormalizeMaybeProjection.No) false]
      [(NormalizeMaybeProjection.Some step-id)
        (match (typed.typed-projection-get! store lease step-id)
          [(typed.TypedProjectionView.Ok row)
            (match (& row.kind)
              [(typed.TypedProjectionKind.Deref) false]
              [_ true])]
          [(typed.TypedProjectionView.Err _) false])])))

(defenum NormalizeMaybePlace
  (Some typed.TypedPlaceId)
  (No))

(defenum NormalizeMaybeProjection
  (Some typed.TypedProjectionId)
  (No))

(define (normalize-take-place!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (let
    [formed : NormalizeValue
      (try (normalize-walk-child! state store lease node 0 block depth))]
    ;; A move-only field of a view binder that typing gave field places of
    ;; its own (a match on a place in it does) is still part of the viewed
    ;; place: it is taken through the view's loan, as a field of an unshaped
    ;; view is (#10373).
    [loan : i64
      (if (and
        (< state.formed-loan 0)
        (not state.formed-indexed)
        (not (normalize-copy-type? (& state) node.type))
        (!= (normalize-place-root (& state) formed.place) formed.place))
        (normalize-place-route (& state) formed.place)
        state.formed-loan)]
    [binder : i64 state.formed-binder]
    [indexed : bool state.formed-indexed]
    [box : i64 state.formed-box]
    [fixed : bool state.formed-fixed]
    (unless (= formed.type node.type) (return (normalize-value-type-error)))
    ;; A part of owned box contents with a place of its own moves out as a
    ;; tuple's part does, leaving the box partly moved: its siblings stay
    ;; usable and only a use of the whole box is rejected (#9292). Contents
    ;; kept whole (a payload, or a recursive type's) are reached as the whole
    ;; box, so moving out of them consumes it.
    (when
      (and
        (>= box 0)
        (< loan 0)
        indexed
        (not (normalize-copy-type? (& state) node.type)))
      ;; An owner-consuming part (one carrying a cleanup obligation) moves
      ;; out of the contents only by destructuring the whole box (a
      ;; pattern); projected out alone it would leave the box partly moved.
      (when
        (and
          (normalize-cleanup-type? (& state) node.type)
          (normalize-box-part-place? store lease (normalize-child-id node 0)))
        (return
          (normalize-value-move-out
            (OwnershipMoveOutDiagnostic
              (normalize-binder-name
                (& state)
                (normalize-place-root (& state) formed.place))
              (normalize-place-fields (& state) box)
              4
              (try (normalize-source-copy! state (& node.source)))
              NormalizeMaybeType.No
              state.move-context
              false))))
      (try
        (normalize-consume-box!
          state
          formed.block
          formed.place
          box
          (& node.source)))
      ;; The moved part takes the box's loans with it (a `&mut` or a
      ;; reference holder taken out of a box holding references).
      (let
        [moved : NormalizeValue
          (try (normalize-value! state formed.block node.type (& node.source)))]
        (try (normalize-note-flow! state formed.place moved.place))
        (try
          (normalize-part-moved!
            state
            formed.place
            node.type
            moved.place
            (& node.source)))
        (return (normalize-value-ok (& moved)))))
    (if (and (< loan 0) (not indexed))
      (let
        [arena-box-binder : i64
          (if (normalize-copy-type? (& state) node.type)
            -1
            (normalize-arena-box-binder (& state) formed.place))]
        [_arena-box-move : unit
          (when
            (>= arena-box-binder 0)
            (when
              (and
                (normalize-cleanup-type? (& state) node.type)
                (normalize-box-part-place?
                  store
                  lease
                  (normalize-child-id node 0)))
              (return
                (normalize-value-move-out
                  (OwnershipMoveOutDiagnostic
                    (normalize-binder-name
                      (& state)
                      (normalize-place-root (& state) arena-box-binder))
                    (normalize-place-fields (& state) formed.place)
                    4
                    (try (normalize-source-copy! state (& node.source)))
                    NormalizeMaybeType.No
                    state.move-context
                    false))))
            (normalize-emit-consume!
              state
              formed.block
              arena-box-binder
              (& node.source)))]
        [dest : i64
          (try (normalize-local! state node.type false (& node.source)))]
        (try
          (normalize-transfer!
            state
            formed.block
            formed.place
            dest
            (& node.source)))
        (normalize-note-copied-referent!
          state
          formed.place
          dest
          node.type
          node.expression)
        (cond
          [(and
              (normalize-let-owner?
                (normalize-binder-owner (& state) formed.place))
              (not (normalize-copy-type? (& state) node.type)))
            (try
              (normalize-owner-moved!
                state
                formed.block
                formed.place
                dest
                (& node.source)))]
          [else
            (try
              (normalize-part-moved!
                state
                formed.place
                node.type
                dest
                (& node.source)))])
        (NormalizeValueResult.Ok (NormalizeValue node.type dest formed.block)))
      ;; Behind a reference or at an unnamed element, a Copy value is read
      ;; from the place that holds it; nothing moves out. A move-only value
      ;; cannot leave such a place (SPEC: array element ownership).
      (begin
        (unless
          (normalize-copy-type? (& state) node.type)
          (return
            (normalize-value-move-out
              (OwnershipMoveOutDiagnostic
                (normalize-binder-name
                  (& state)
                  (normalize-place-root (& state) formed.place))
                (normalize-place-fields (& state) formed.place)
                ;; A place reached through a reference is borrowed content
                ;; whatever holds it (E0208, Rust E0507); only an owned
                ;; container's element is an element move.
                (cond
                  [(>= loan 0)
                    (if (try
                      (normalize-move-out-mutable? (& state) store lease loan))
                      2
                      1)]
                  ;; A fixed array's element at a runtime index (a literal
                  ;; index in range is an exact path, moved on its own).
                  [(and indexed fixed) 4]
                  [indexed 0]
                  [else 1])
                (try (normalize-source-copy! state (& node.source)))
                (match (typed.typed-occurrence-get!
                  store
                  lease
                  (typed.TypedOccurrenceId
                    (typed.typed-handle-copy (& node.handle))))
                  [(typed.TypedNodeResult.Ok occurrence)
                    (NormalizeMaybeType.Some
                      (typed.TypedTypeId
                        (typed.typed-handle-copy (& occurrence.type.handle))))]
                  [(typed.TypedNodeResult.Err _) NormalizeMaybeType.No])
                state.move-context
                (and (>= loan 0) (normalize-view-loan? (& state) loan))))))
        (if (< loan 0)
          (normalize-emit-read! state formed.block formed.place (& node.source))
          (begin
            (normalize-emit-read! state formed.block binder (& node.source))
            (try
              (normalize-emit!
                state
                formed.block
                (own.OwnershipOperation.AccessThrough
                  (normalize-loan-id (& state) loan)
                  (normalize-place-id (& state) formed.place)
                  own.OwnershipAccess.Read)
                (& node.source)))))
        (let
          [value : NormalizeValue
            (try
              (normalize-value! state formed.block node.type (& node.source)))]
          ;; A reference read out of a view keeps the view's loans.
          (try (normalize-note-flow! state formed.place value.place))
          (NormalizeValueResult.Ok value))))))

;; Storing into a formed place after evaluating the value: an owned place is
;; overwritten (a move-only one may have been moved out; the store
;; reinitializes it), a place behind a mutable reference is written through
;; its loan and the value moves into the referent. An unnamed part (an
;; element, box contents) is stored through its own forms.
(define (normalize-assign-place!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (let
    [formed : NormalizeValue
      (try (normalize-walk-child! state store lease node 0 block depth))]
    [loan : i64 state.formed-loan]
    [binder : i64 state.formed-binder]
    ;; A part of owned box contents is stored as an unnamed part is: the
    ;; box must still hold it (a move out consumes the whole box).
    [indexed : bool (or state.formed-indexed (>= state.formed-box 0))]
    [_written : unit (normalize-note-view-write! state formed.place)]
    [value : NormalizeValue
      (try (normalize-walk-child! state store lease node 1 formed.block depth))]
    (when
      (< formed.block 0)
      (return
        (normalize-value-structural
          "ownership normalization: diverging place formation")))
    (when (= value.type 13) (return (normalize-value-ok (& value))))
    (unless
      (and (= value.type formed.type) (= node.type 0))
      (return (normalize-value-type-error)))
    ;; A store into an unnamed part of an owned place (an element, or box
    ;; contents) writes the whole place: it must be initialized (no element
    ;; ever moves out), every loan of it conflicts, and the value moves in.
    ;; Behind a reference the write goes through the loan as below.
    ;; Overwriting an initialized cleanup owner would lose its cleanup: the
    ;; owned destination must be empty (moved out) first. An element is
    ;; reached only as its whole (initialized) array, and a referent is always
    ;; initialized, so an element store or a store through a reference of a
    ;; cleanup owner is always rejected.
    (when
      (normalize-cleanup-type? (& state) value.type)
      (try
        (normalize-overwrite-check!
          state
          value.block
          formed.place
          (& node.source))))
    (when
      (and indexed (< loan 0))
      (normalize-emit-read! state value.block formed.place (& node.source))
      (normalize-emit-assign! state value.block formed.place (& node.source))
      ;; The stored value's loans are now held by the whole place.
      (try (normalize-note-flow! state value.place formed.place))
      (normalize-emit-consume! state value.block value.place (& node.source))
      (return (normalize-value! state value.block 0 (& node.source))))
    (if (< loan 0)
      (begin
        ;; A Copy destination is always initialized; a move-only one is
        ;; reinitialized by the store. A store into part of a root uses the
        ;; root, whose other parts stay (Rust's liveness counts it as a use of
        ;; the local); overwriting a whole root reads nothing.
        (when
          (normalize-copy-type? (& state) formed.type)
          (if (<
            (own.ownership-parent
              (& (array-ref state.body.places formed.place)))
            0)
            (try
              (normalize-emit-init-check!
                state
                value.block
                formed.place
                (& node.source)))
            (normalize-emit-read!
              state
              value.block
              formed.place
              (& node.source))))
        (try
          (normalize-transfer!
            state
            value.block
            value.place
            formed.place
            (& node.source)))
        (try
          (normalize-kill-referents!
            state
            value.block
            formed.place
            (& node.source))))
      (begin
        ;; Typing checks only the innermost reference: a `&mut` reached
        ;; through a `&` writes through a shared loan.
        (try (normalize-exclusive-ok state loan formed.place (& node.source)))
        (normalize-emit-read! state value.block binder (& node.source))
        (try
          (normalize-emit!
            state
            value.block
            (own.OwnershipOperation.AccessThrough
              (normalize-loan-id (& state) loan)
              (normalize-place-id (& state) formed.place)
              own.OwnershipAccess.Write)
            (& node.source)))
        (normalize-emit-consume! state value.block value.place (& node.source))
        ;; The referent now holds the value's loans: they stay live while it
        ;; is used, and a parameter's referent is used at every return
        ;; (`normalize-note-exit-referent-uses!`).
        (try (normalize-note-flow! state value.place formed.place))))
    (normalize-value! state value.block 0 (& node.source))))

;; `(replace! place replacement)` (SPEC 5.10.1): the formed place is reserved
;; by a shared loan while the replacement runs, so the replacement may read it
;; but not move, write or mutably borrow it; then the old value moves out to
;; the result and the replacement moves in. An element of an owned array is a
;; write of the whole array; behind a reference the write goes through its
;; loan (a shared one rejects it), and the old value is fresh.
;; Behind an opaque referent (a reference reached through another reference)
;; the referent is reserved and activated directly, as a two-phase borrow of
;; it is (`normalize-reserve-place!`), so the replacement may read it through
;; the same reference; the write then issues the referent's own loan, which is
;; exclusive only when every reference on the path is mutable
;; (`normalize-opaque-referent-of!`): a `&mut` behind a `&` is not writable.
(define (normalize-replace-place!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (let
    [formed : NormalizeValue
      (try (normalize-walk-child! state store lease node 0 block depth))]
    [loan : i64 state.formed-loan]
    [binder : i64 state.formed-binder]
    ;; A part of owned box contents is stored as an unnamed part is: the
    ;; box must still hold it (a move out consumes the whole box).
    [indexed : bool (or state.formed-indexed (>= state.formed-box 0))]
    [_written : unit (normalize-note-view-write! state formed.place)]
    [_diverging : unit
      (when
        (< formed.block 0)
        (return
          (normalize-value-structural
            "ownership normalization: diverging place formation")))]
    [reserve-parent : i64
      (if (normalize-deferred-loan? (& state) loan)
        -1
        loan)]
    [_global : unit
      (when
        (and
          (normalize-global-local?
            (& state)
            (array-ref state.body.places formed.place).local.index)
          (not (normalize-copy-type? (& state) formed.type)))
        (return
          (normalize-value-global-move-out state formed.place (& node.source))))]
    [reservation : i64 state.loan-count]
    [reservation-source : own.OwnershipSource
      (try (normalize-source-copy! state (& node.source)))]
    [activation-source : own.OwnershipSource
      (try (normalize-source-copy! state (& node.source)))]
    [_reserved : unit
      (begin
        (try (normalize-charge! state 1 1 0))
        (normalize-push! state.reservation-loans reservation)
        (normalize-loan-append!
          state
          (own.OwnershipLoan
            (normalize-place-id (& state) formed.place)
            own.OwnershipLoanKind.Shared
            (normalize-loan-origin (& state) reserve-parent)
            reservation-source))
        (try
          (normalize-borrow-emit!
            state
            formed.block
            reservation
            reserve-parent
            binder
            (& node.source))))]
    [value : NormalizeValue
      (try (normalize-walk-child! state store lease node 1 formed.block depth))]
    (when (= value.type 13) (return (normalize-value-ok (& value))))
    (unless
      (and (= value.type formed.type) (= node.type formed.type))
      (return (normalize-value-type-error)))
    ;; The reservation is used at the commit: it is live through the
    ;; replacement. The commit activates an exclusive borrow of the place,
    ;; which any other live loan conflicts with.
    (try
      (normalize-emit!
        state
        value.block
        (own.OwnershipOperation.UseLoan
          (normalize-loan-id (& state) reservation))
        (& node.source)))
    ;; The old value moves out with every mutable reference it holds.
    (try
      (normalize-access-referents!
        state
        value.block
        formed.place
        true
        (& node.source)))
    (let
      [activation : i64 state.loan-count]
      (try (normalize-charge! state 1 1 0))
      (normalize-loan-append!
        state
        (own.OwnershipLoan
          (normalize-place-id (& state) formed.place)
          own.OwnershipLoanKind.Exclusive
          (normalize-loan-origin (& state) reserve-parent)
          activation-source))
      (try
        (normalize-borrow-emit!
          state
          value.block
          activation
          reserve-parent
          binder
          (& node.source))))
    (cond
      [(and indexed (< loan 0))
        (normalize-emit-read! state value.block formed.place (& node.source))
        (normalize-emit-assign! state value.block formed.place (& node.source))
        ;; The new value's loans are held by the whole place, and the old
        ;; value taken out may carry any loan the place held.
        (try (normalize-note-flow! state value.place formed.place))
        (normalize-emit-consume! state value.block value.place (& node.source))
        (let
          [old : NormalizeValue
            (try (normalize-value! state value.block node.type (& node.source)))]
          (try (normalize-note-flow! state formed.place old.place))
          (NormalizeValueResult.Ok old))]
      [(< loan 0)
        (let
          [result : i64
            (try (normalize-local! state node.type false (& node.source)))]
          (try
            (normalize-transfer!
              state
              value.block
              formed.place
              result
              (& node.source)))
          (try
            (normalize-transfer!
              state
              value.block
              value.place
              formed.place
              (& node.source)))
          (NormalizeValueResult.Ok
            (NormalizeValue node.type result value.block)))]
      [else
        (try (normalize-exclusive-ok state loan formed.place (& node.source)))
        (when
          (>= binder 0)
          (normalize-emit-read! state value.block binder (& node.source)))
        (try
          (normalize-emit!
            state
            value.block
            (own.OwnershipOperation.AccessThrough
              (normalize-loan-id (& state) loan)
              (normalize-place-id (& state) formed.place)
              own.OwnershipAccess.Write)
            (& node.source)))
        (normalize-emit-consume! state value.block value.place (& node.source))
        ;; The old value leaves with the referent's loans; the replacement's
        ;; flow into the referent (see `normalize-assign-place!`).
        (let
          [old : NormalizeValue
            (try (normalize-value! state value.block node.type (& node.source)))]
          (try (normalize-note-flow! state formed.place old.place))
          (try (normalize-note-flow! state value.place formed.place))
          (NormalizeValueResult.Ok old))])))

;; `(& place)` or `(&mut place)` issues a loan on the formed place. The
;; reference is a fresh value whose origin holds exactly that loan; every later
;; use of the reference keeps the loan alive (`MayUseLoan`).
;; A direct loan, or a reborrow of the entry loan `parent` of a reference
;; parameter whose referent holds the borrowed place.
(define (normalize-loan-origin
  [state : (& state NormalizeState)]
  [parent : i64]) : own.OwnershipLoanOrigin
  (if (< parent 0)
    own.OwnershipLoanOrigin.Direct
    (own.OwnershipLoanOrigin.Parent (normalize-loan-id (& state) parent))))

;; Issues `loan`: a reborrow also uses the reference parameter `via`.
;; Whether `loan` is an opaque-referent loan not yet issued.
(define (normalize-deferred-loan?
  [state : (& state NormalizeState)]
  [loan : i64]) : bool
  (let
    [index : i64 0]
    [found : bool false]
    (while (and (>= loan 0) (< index (array-length state.deferred-loans)))
      (when (= (array-ref state.deferred-loans index) loan) (set! found true))
      (set! index (+ index 1)))
    found))

;; Whether an opaque-referent loan was formed but never accessed.
(define (normalize-deferred-pending? [state : (& state NormalizeState)]) : bool
  (let
    [index : i64 0]
    [pending : bool false]
    (while (< index (array-length state.deferred-loans))
      (when (>= (array-ref state.deferred-loans index) 0) (set! pending true))
      (set! index (+ index 1)))
    pending))

;; Issue a deferred opaque-referent loan here, before the access that uses it.
(define (normalize-issue-deferred!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [loan : i64]
  ;; The access decides the loan's kind: a write or mutable reborrow takes
  ;; it exclusively, a read shares it. An access never widens it: a loan
  ;; through a shared path (`normalize-opaque-referent-of!`) stays shared, and
  ;; the core rejects the write through it.
  [access-exclusive? : bool]) : NormalizeUnit
  (let
    [exclusive? : bool
      (and
        access-exclusive?
        (>= loan 0)
        (< loan (array-length state.body.loans))
        (own.ownership-loan-exclusive? (& (array-ref state.body.loans loan))))]
    [index : i64 0]
    [found : i64 -1]
    (while (< index (array-length state.deferred-loans))
      (when (= (array-ref state.deferred-loans index) loan) (set! found index))
      (set! index (+ index 1)))
    (if (or (< loan 0) (< found 0))
      (NormalizeUnit.Ok unit)
      (let
        [source : own.OwnershipSource
          (try (normalize-loan-source-copy! state loan))]
        (set!
          (array-ref state.body.loans loan)
          (own.OwnershipLoan
            (normalize-place-id
              (& state)
              (array-ref state.body.loans loan).place.index)
            (if exclusive?
              own.OwnershipLoanKind.Exclusive
              own.OwnershipLoanKind.Shared)
            own.OwnershipLoanOrigin.Direct
            (own.ownership-source-copy (& source))))
        ;; Still deferred while its issue is emitted: the issue precedes the
        ;; access and is not one (`normalize-write-prefix!`).
        (try
          (normalize-emit!
            state
            block
            (own.OwnershipOperation.Borrow (normalize-loan-id (& state) loan))
            (& source)))
        (set! (array-ref state.deferred-loans found) -1)
        (NormalizeUnit.Ok unit)))))

(define (normalize-borrow-emit!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [loan : i64]
  [parent : i64]
  [via : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (if (begin
    (try
      (normalize-issue-deferred!
        state
        block
        parent
        (own.ownership-loan-exclusive? (& (array-ref state.body.loans loan)))))
    (< parent 0))
    (normalize-emit!
      state
      block
      (own.OwnershipOperation.Borrow (normalize-loan-id (& state) loan))
      source)
    (begin
      (normalize-emit-read! state block via source)
      (normalize-emit!
        state
        block
        (own.OwnershipOperation.Reborrow (normalize-loan-id (& state) loan))
        source))))

;; Whether typed type record `type` is a view: a region-tagged value read
;; through a reference (an arena's tag is erased before a borrow is typed).
(define (normalize-view-type!
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [type : i64]) : NormalizeBool
  (if (< type 0)
    (NormalizeBool.Ok false)
    (match (typed.typed-type-value-at! store lease type)
      [(typed.TypedTypeValueResult.Ok value)
        (NormalizeBool.Ok
          (match value
            [(ast.AstType.Region _ _) true]
            [_ false]))]
      [(typed.TypedTypeValueResult.Err error) (normalize-bool-typed error)])))

;; Whether `place` is a binder that owns an arena-branded handle: it owns its
;; value (`typed.typed-binder-owns?`: a parameter, or a local typing noted) and
;; is typed `(in r (&mut r T))` of an arena region `r`. This is the shape
;; typing reads as the exclusive reference itself
;; (`tc-selected-owned-handle-binder?` in compiler_typecheck_core.tl), so it is
;; no view, where it is bound or when reassigned. A class erases only an
;; arena's tag, so a region-tagged record of exclusive-reference class has an
;; arena region.
(define (normalize-owned-handle-binder!
  [state : (& state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [place : i64]) : NormalizeBool
  (let
    [slot : i64 (normalize-binder-of state place)]
    [type : i64 (array-ref state.place-typed place)]
    (if (or
      (<= slot 0)
      (< type 0)
      (!= (normalize-reference-kind state place) 2))
      (NormalizeBool.Ok false)
      (let
        [owns? : bool
          (match (typed.typed-binder-get!
            store
            lease
            (typed.TypedBinderId
              (typed.typed-handle-copy
                (& (array-ref state.binders (- slot 1)).handle))))
            [(typed.TypedBinderView.Ok binder)
              (typed.typed-binder-owns? binder)]
            [(typed.TypedBinderView.Err error)
              (return (normalize-bool-typed error))])]
        (match (typed.typed-type-value-at! store lease type)
          [(typed.TypedTypeValueResult.Ok value)
            (NormalizeBool.Ok
              (and
                owns?
                (match value
                  [(ast.AstType.Region region inner)
                    (match (ast.ty-node-get inner)
                      [(ast.AstType.MutRef lifetime _) (= lifetime region)]
                      [_ false])]
                  [_ false])))]
          [(typed.TypedTypeValueResult.Err error) (normalize-bool-typed error)])))))

;; Whether the binder at `place` has a view's type (`normalize-view-type!`)
;; and is not an owned handle, which only shares that type.
(define (normalize-view-binder!
  [state : (& state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [place : i64]) : NormalizeBool
  (NormalizeBool.Ok
    (and
      (try
        (normalize-view-type! store lease (array-ref state.place-typed place)))
      (not (try (normalize-owned-handle-binder! state store lease place))))))

;; Whether the region-tagged typed type record `type` keeps no storage of its
;; binder's own: a move-only value (an arena allocation), or a view, whose
;; class reads a move-only referent through a loan. A copyable value read
;; through a reference is a copy (`tc-selected-canonical-type` drops the tag),
;; whose class is the plain type's: a value, or one holding references whose
;; referent is not the target (`tc-selected-referent`).
(define (normalize-view-class? [state : (& state NormalizeState)] [type : i64]) : bool
  (or
    (< type 0)
    (>= type (array-length state.classes))
    (not (array-ref state.classes type).copy?)
    (let
      [referent : i64 (array-ref state.classes type).referent]
      (and
        (> (array-ref state.classes type).reference 0)
        (>= referent 0)
        (< referent (array-length state.classes))
        (not (array-ref state.classes referent).copy?)))))

;; Whether `loan` is a view's loan (`normalize-borrow!`).
(define (normalize-view-loan? [state : (& state NormalizeState)] [loan : i64]) : bool
  (normalize-i64-member? (& state.view-loans) loan))

;; The place `loan` borrows, or the opaque referent a direct loan of one of
;; its fields borrows (`normalize-narrow-view-loan!`).
(define (normalize-opaque-loan-place
  [state : (& state NormalizeState)]
  [loan : i64]) : i64
  (let
    [place : i64 (array-ref state.body.loans loan).place.index]
    [root : i64 (normalize-place-root state place)]
    (if (and
      (< (own.ownership-loan-parent (& (array-ref state.body.loans loan))) 0)
      (normalize-i64-member? (& state.opaque-places) root))
      root
      place)))

;; Whether the binder of the opaque referent `loan` holds a view, not a
;; reference bound by value (its class is the same; only the typed type tells
;; them apart).
(define (normalize-opaque-view-binder?
  [state : (& state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [loan : i64]) : NormalizeBool
  (let
    [place : i64 (normalize-opaque-loan-place state loan)]
    [index : i64 0]
    [binder : i64 -1]
    (while (< index (array-length state.opaque-places))
      (when
        (= (array-ref state.opaque-places index) place)
        (set! binder (array-ref state.opaque-binders index)))
      (set! index (+ index 1)))
    (if (< binder 0)
      (NormalizeBool.Ok false)
      (normalize-view-binder! state store lease binder))))

;; Whether a move out through `loan` leaves a mutable reference: `loan` is
;; exclusive, or is reached through one as a view (issued shared until
;; written) or a view binder routed through its view is. The root of such a
;; path may be a `&mut`'s opaque referent, which a view's read issued shared
;; (`normalize-borrow!` marks only an exclusive one a view loan).
(define (normalize-move-out-mutable?
  [state : (& state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [loan : i64]) : NormalizeBool
  (if (own.ownership-loan-exclusive? (& (array-ref state.body.loans loan)))
    (NormalizeBool.Ok true)
    (let
      [view? : bool (normalize-view-loan? state loan)]
      [parent : i64 (normalize-write-parent state loan)]
      (cond
        [(< parent 0)
          (NormalizeBool.Ok
            (and
              view?
              (normalize-i64-member?
                (& state.opaque-places)
                (normalize-opaque-loan-place state loan))))]
        [(or view? (try (normalize-opaque-view-binder? state store lease loan)))
          (normalize-move-out-mutable? state store lease parent)]
        [else (NormalizeBool.Ok false)]))))

;; The loan a write through `loan` would also go through: a view's parent
;; (the reference it was read through), or the view an opaque referent's
;; `&mut` was read out of; -1 when there is none.
(define (normalize-write-parent [state : (& state NormalizeState)] [loan : i64]) : i64
  (if (normalize-view-loan? state loan)
    (match (& (array-ref state.body.loans loan).origin)
      [(own.OwnershipLoanOrigin.Parent parent) parent.index]
      [(own.OwnershipLoanOrigin.Direct) -1])
    (normalize-route-parent state loan)))

;; The index of `key` in `opaque-route-loans`, or -1.
(define (normalize-route-index [state : (& state NormalizeState)] [key : i64]) : i64
  (let
    [index : i64 0]
    (while (and
      (< index (array-length state.opaque-route-loans))
      (!= (array-ref state.opaque-route-loans index) key))
      (set! index (+ index 1)))
    (if (< index (array-length state.opaque-route-loans))
      index
      -1)))

;; The loan recorded for `key` in `opaque-route-loans`, or -1.
(define (normalize-route-parent [state : (& state NormalizeState)] [key : i64]) : i64
  (let
    [index : i64 (normalize-route-index state key)]
    (if (< index 0)
      -1
      (array-ref state.opaque-route-parents index))))

;; The view loan `place` is reached through when it or a place holding it is
;; routed (`normalize-note-view-binder!`, `normalize-carry-route!`), or -1: a
;; field is reached through the place holding it, and an arena box's contents
;; through the box binder (`normalize-arena-box-referent!`), so a `&mut` in a
;; field or behind a `Box` of a payload matched through `&` stays reached
;; through that `&` (#10331).
(define (normalize-place-route [state : (& state NormalizeState)] [place : i64]) : i64
  (let
    [current : i64 place]
    [found : i64 -1]
    (while (>= current 0)
      (set! found (normalize-route-parent state (- -2 current)))
      (set!
        current
        (cond
          [(>= found 0) -1]
          [(>=
              (own.ownership-parent (& (array-ref state.body.places current)))
              0)
            (own.ownership-parent (& (array-ref state.body.places current)))]
          [else (normalize-arena-box-binder state current)])))
    found))

;; A `&mut` moved out of a view binder (`normalize-note-view-binder!`) still
;; writes through that view wherever it goes (#10309): `dest` takes
;; `source-place`'s route, so its referent is reached through the view's loan
;; too (`normalize-opaque-referent-of!`). A place two views reach (a join, a
;; reassignment) keeps one route, an unwritable view's when there is one, so a
;; write through it is still rejected; the view it drops is written at once.
;; A routed value outside a binder (a temporary, a stored part) is noted in
;; `route-temps` until it moves on.
(define (normalize-carry-route!
  [state : (&mut state NormalizeState)]
  [source-place : i64]
  [dest : i64]) : unit
  (let
    [view : i64 (normalize-place-route (& state) source-place)]
    [slot : i64 (normalize-route-index (& state) (- -2 dest))]
    [index : i64 0]
    (when
      (>= view 0)
      (while (< index (array-length state.route-temps))
        (when
          (= (array-ref state.route-temps index) source-place)
          (set! (array-ref state.route-temps index) -1))
        (set! index (+ index 1)))
      (if (< slot 0)
        (begin
          (normalize-push! state.opaque-route-loans (- -2 dest))
          (normalize-push! state.opaque-route-parents view)
          (when
            (<= (normalize-binder-of (& state) dest) 0)
            (normalize-push! state.route-temps dest)))
        (let
          [held : i64 (array-ref state.opaque-route-parents slot)]
          [replace? : bool
            (and
              (normalize-writable-loan? (& state) held)
              (not (normalize-writable-loan? (& state) view)))]
          [dropped : i64
            (if replace?
              held
              view)]
          (when
            (!= held view)
            (when
              replace?
              (set! (array-ref state.opaque-route-parents slot) view))
            (when
              (normalize-writable-loan? (& state) dropped)
              (normalize-view-loan-exclusive! state dropped))))))))

;; A routed `&mut` still in a temporary when the walk ends
;; (`normalize-carry-route!`) was returned, passed, stored or built into a
;; value, where nothing tracks it: it writes through its view there.
(define (normalize-route-temps-ok [state : (&mut state NormalizeState)]) : NormalizeUnit
  (let
    [index : i64 0]
    (while (< index (array-length state.route-temps))
      (let
        [place : i64 (array-ref state.route-temps index)]
        (when
          (>= place 0)
          (let
            [source : own.OwnershipSource
              (try (normalize-place-source-copy! state place))]
            (try
              (normalize-exclusive-ok
                state
                (normalize-route-parent (& state) (- -2 place))
                place
                (& source))))))
      (set! index (+ index 1)))
    (NormalizeUnit.Ok unit)))

;; The first loan on the path of a write through `loan` that cannot be
;; written, or -1 (-1 itself names an owned place). A place is writable only
;; when every reference on its path is mutable (Rust's supporting prefixes),
;; and a view keeps the path it was read through: an exclusive loan is
;; writable when what it was reached through is, a view's shared loan (or a
;; view binder's, routed through its view) when its parent is (it is a mutable
;; view), and any other shared loan is not.
(define (normalize-unwritable-loan
  [state : (& state NormalizeState)]
  [loan : i64]) : i64
  (if (< loan 0)
    -1
    (let
      [parent : i64 (normalize-write-parent state loan)]
      (if (or
        (>= parent 0)
        (own.ownership-loan-exclusive? (& (array-ref state.body.loans loan)))
        (normalize-view-loan? state loan))
        (normalize-unwritable-loan state parent)
        loan))))

(define (normalize-writable-loan?
  [state : (& state NormalizeState)]
  [loan : i64]) : bool
  (< (normalize-unwritable-loan state loan) 0))

;; A write through the writable loan `loan` makes it and every view loan it
;; was reached through exclusive for their whole lives, as Rust's `&mut`
;; reborrow of the viewed path is: a use of that path, or of another view of
;; it, while the view is still used then conflicts with it.
(define (normalize-view-loan-exclusive!
  [state : (&mut state NormalizeState)]
  [loan : i64]) : unit
  (when
    (>= loan 0)
    (let
      [next : i64 (normalize-write-parent (& state) loan)]
      (set!
        (array-ref state.body.loans loan).kind
        own.OwnershipLoanKind.Exclusive)
      (normalize-view-loan-exclusive! state next))))

(define (normalize-downgraded-loan?
  [state : (& state NormalizeState)]
  [loan : i64]) : bool
  (normalize-i64-member? (& state.downgraded-loans) loan))

;; A mutable borrow or write of a place behind a shared reference would grant
;; exclusive authority that reference does not have (Rust E0596/E0594). Access
;; kind 5 names a shared reference's referent, the shared reference the
;; labelled origin; kind 7 a `&mut` reached through a shared reference, which
;; is that same `&mut` borrow rule (E0207). A mutable view's loan becomes
;; exclusive here.
(define (normalize-exclusive-ok
  [state : (&mut state NormalizeState)]
  [parent : i64]
  [place : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [blocked : i64 (normalize-unwritable-loan (& state) parent)]
    (if (< blocked 0)
      (begin
        (normalize-view-loan-exclusive! state parent)
        (NormalizeUnit.Ok unit))
      (let
        ;; A routed place holds a `&mut` read out of the blocked view.
        [through-mut? : bool
          (or
            (normalize-downgraded-loan? (& state) blocked)
            (>= (normalize-place-route (& state) place) 0))]
        (NormalizeUnit.Err
          (box
            (OwnershipNormalizeFailure.Borrowed
              (own.OwnershipFailure
                own.OwnershipFailureKind.Loan
                -1
                -1
                place
                -1
                parent
                (own.ownership-source-copy source)
                "mutable borrow through a shared reference")
              (OwnershipBorrowDiagnostic
                (normalize-binder-name state (normalize-place-root state place))
                (normalize-place-fields state place)
                (if through-mut?
                  7
                  5)
                (own.ownership-source-copy
                  (&
                    (array-ref
                      state.body.loans
                      (if through-mut?
                        blocked
                        parent)).source))
                -1
                -1))))))))

(define (normalize-borrow!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [mutable? : bool]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (let
    [borrowed : NormalizeValue
      (try (normalize-walk-child! state store lease node 0 block depth))]
    ;; A view binder stands for the place it views (Rust's binding mode makes
    ;; it a reference): borrowing it whole borrows that referent through the
    ;; view's loan, as a dereference does, so a write through the view while
    ;; the borrow lives conflicts with it (E0506, #10400).
    [view : NormalizePlaceRoute
      (try (normalize-view-binder-referent! state store lease borrowed))]
    [place : i64
      (if (< view.place 0)
        borrowed.place
        view.place)]
    ;; A place behind a reference parameter is reborrowed from its entry loan.
    [parent : i64
      (if (< view.place 0)
        state.formed-loan
        view.loan)]
    [via : i64
      (if (< view.place 0)
        state.formed-binder
        view.binder)]
    [kind : i64
      (if (< (array-length state.type-references) (+ node.type 1))
        0
        (array-ref state.type-references node.type))]
    (unless
      (=
        kind
        (if mutable?
          2
          1))
      (return (normalize-value-type-error)))
    (when
      mutable?
      (try (normalize-exclusive-ok state parent place (& node.source)))
      (normalize-note-view-write! state place))
    (let
      [loan : i64 state.loan-count]
      ;; The loan is attributed to the borrowed place (the formed child).
      [loan-source : own.OwnershipSource
        (try (normalize-node-source-copy! state (- state.node-count 1)))]
      [result : i64
        (try (normalize-local! state node.type false (& node.source)))]
      (try (normalize-charge! state 1 1 0))
      (normalize-loan-append!
        state
        (own.OwnershipLoan
          (normalize-place-id (& state) place)
          (if mutable?
            own.OwnershipLoanKind.Exclusive
            own.OwnershipLoanKind.Shared)
          (normalize-loan-origin (& state) parent)
          loan-source))
      ;; A view (a shared borrow typed as a region-tagged value read through a
      ;; reference) may be written later (`normalize-exclusive-ok`). So may
      ;; the opaque referent it reads when the path to it is all `&mut`: that
      ;; loan is issued shared here, for the view's read.
      (when
        (and (not mutable?) (try (normalize-view-type! store lease node.typed)))
        (when
          (and
            (normalize-deferred-loan? (& state) parent)
            (own.ownership-loan-exclusive?
              (& (array-ref state.body.loans parent))))
          (normalize-push! state.view-loans parent))
        (normalize-push! state.view-loans loan)
        (normalize-view-site! state loan node.expression))
      (try
        (normalize-borrow-emit!
          state
          borrowed.block
          loan
          parent
          via
          (& node.source)))
      (try
        (normalize-access-referents!
          state
          borrowed.block
          place
          mutable?
          (& node.source)))
      (normalize-emit-assign! state borrowed.block result (& node.source))
      (try (normalize-note-origin! state result loan))
      ;; A reference to a place holding references keeps those loans too,
      ;; and they stay in that place: they are used through it here. A view
      ;; binder holds its referent's: they are used through the binder, whose
      ;; storage ends with it (its referent's opaque place never does).
      (try (normalize-note-contents! state borrowed.place result))
      (try
        (normalize-note-use!
          state
          borrowed.block
          (array-ref state.instruction-counts borrowed.block)
          borrowed.place))
      ;; A borrow through a reference keeps that reference's own loans live
      ;; (Rust's `'r: 'c`): the original owner stays borrowed while the
      ;; reborrow is live, even after the reference's last use.
      (when (>= via 0) (try (normalize-note-outlives! state via result)))
      (NormalizeValueResult.Ok (NormalizeValue node.type result borrowed.block)))))

;; Whether `route` is a view binder's own place (`normalize-view-binder!`),
;; not reached through a loan or an element, which stands for the place it
;; views. A region-tagged binder holding a value of its own frame (a call's
;; result, a reassigned view) views nothing (#9288); a reassigned view-alias
;; binder may, by the path (`normalize-view-own!`).
(define (normalize-view-binder-route?
  [state : (& state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [route : (& route NormalizePlaceRoute)]) : NormalizeBool
  (if (and
    (< route.loan 0)
    (not route.indexed)
    (>= route.place 0)
    (= (normalize-place-root state route.place) route.place)
    (> (normalize-reference-kind state route.place) 0)
    (or
      (normalize-i64-member? (& state.view-reassign-places) route.place)
      (not (normalize-i64-member? (& state.frame-view-places) route.place))))
    (normalize-view-binder! state store lease route.place)
    (NormalizeBool.Ok false)))

;; Narrows the loan of `route`, a view binder's referent formed for this
;; access (`normalize-opaque-referent!`, not yet issued), to its field
;; `field`: a borrow or access of one field of what the binder views takes
;; only that field, as Rust's reborrow `&mut (*p).n` does, so a live borrow of
;; `p.n` conflicts with a read of `p.n` but not of a sibling field (#10446).
(define (normalize-narrow-view-loan!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [route : (& route NormalizePlaceRoute)]
  [field : i64]) : NormalizeUnit
  (let
    [binder : NormalizePlaceRoute
      (NormalizePlaceRoute route.binder -1 -1 false false)]
    (if (and
      (>= field 0)
      (>= route.binder 0)
      (normalize-deferred-loan? (& state) route.loan)
      (= (array-ref state.body.loans route.loan).place.index route.place)
      (try (normalize-view-binder-route? (& state) store lease (& binder))))
      (let
        [source : own.OwnershipSource
          (try (normalize-loan-source-copy! state route.loan))]
        (set!
          (array-ref state.body.loans route.loan)
          (own.OwnershipLoan
            (normalize-place-id (& state) field)
            (if (own.ownership-loan-exclusive?
              (& (array-ref state.body.loans route.loan)))
              own.OwnershipLoanKind.Exclusive
              own.OwnershipLoanKind.Shared)
            own.OwnershipLoanOrigin.Direct
            source))
        (NormalizeUnit.Ok unit))
      (NormalizeUnit.Ok unit))))

;; Note the view-alias binder `place` was just formed through (`formed-view`),
;; to be stored into or mutably borrowed, where the binder may still view its
;; referent: through its view, or its own place where its binding reaches
;; too. If the binder is reassigned anywhere in its scope, a value stored there
;; may land in the viewed memory (#10693), whether the reassignment comes
;; before, after or on another path; the reassignments are known only once
;; the body is walked, so the binder is noted either way.
(define (normalize-note-view-write!
  [state : (&mut state NormalizeState)]
  [place : i64]) : unit
  (when
    (and
      (>= state.formed-view 0)
      (>= place 0)
      (not
        (normalize-primitive-type?
          (array-ref state.body.places place).type.index))
      (not
        (normalize-i64-member? (& state.view-written-binders) state.formed-view)))
    (normalize-push! state.view-written-binders state.formed-view)))

;; The binder at `route`, a reassigned view-alias binder whose own type is
;; `type`, as its own place where a place is formed through it now, or -1 for
;; its view route (-2 for any other binder). Where a reassignment may reach
;; (`normalize-view-paths!`), the binder may hold its own frame's value
;; (#9288): a borrow of it, a dereference of it (a `(&mut p)` of a binder
;; typed as its value, whether or not that value has field places, #10506)
;; and its fields are its own places, on every path alike (#10400). Where its binding reaches too, it may still view its
;; referent, so that referent is also accessed here through the view: a live
;; loan of it, taken where the binder only viewed it, conflicts, and so does a
;; loan of what the view borrows.
(define (normalize-view-own!
  [state : (&mut state NormalizeState)]
  [route : (& route NormalizePlaceRoute)]
  [type : i64]) : NormalizeInt
  (if (or
    (< state.form-block 0)
    (>= route.loan 0)
    route.indexed
    (< route.place 0)
    (!= (array-ref state.body.places route.place).type.index type)
    (not (normalize-i64-member? (& state.view-reassign-places) route.place)))
    (begin
      ;; A view-alias binder not reassigned on a path walked so far may be
      ;; reassigned later in its scope: the access goes through its view, so
      ;; a store here is noted for that case (`normalize-note-view-write!`).
      (when
        (and
          (>= state.form-block 0)
          (< route.loan 0)
          (not route.indexed)
          (>= route.place 0)
          (normalize-i64-member? (& state.view-alias-places) route.place))
        (set! state.formed-view route.place))
      (NormalizeInt.Ok -2))
    (let
      [paths : i64
        (try
          (normalize-view-paths!
            state
            route.place
            state.form-block
            (array-ref state.instruction-counts state.form-block)))]
      (if (= (bit-and paths 2) 0)
        (begin
          ;; Only its binding reaches: the access goes through the view, so
          ;; what is stored there lands in the viewed memory (#10693).
          (set! state.formed-view route.place)
          (NormalizeInt.Ok -1))
        (begin
          ;; The access is the binder's own. Its referent is also written
          ;; through the view, as an access through the view is (its kind is
          ;; not known here), or read where the view cannot be written; the
          ;; binder's loans are used there.
          (when
            (!= (bit-and paths 1) 0)
            (set! state.formed-view route.place)
            (let
              [viewed : NormalizePlaceRoute
                (try (normalize-opaque-referent! state route type false))]
              [write? : bool
                (and
                  (>= viewed.loan 0)
                  (< (normalize-unwritable-loan (& state) viewed.loan) 0))]
              [source : own.OwnershipSource
                (try (normalize-place-source-copy! state route.place))]
              (when write? (normalize-view-loan-exclusive! state viewed.loan))
              (try
                (normalize-issue-deferred!
                  state
                  state.form-block
                  viewed.loan
                  write?))
              (when
                (and (>= viewed.place 0) (>= viewed.loan 0))
                (try
                  (normalize-emit!
                    state
                    state.form-block
                    (own.OwnershipOperation.AccessThrough
                      (normalize-loan-id (& state) viewed.loan)
                      (normalize-place-id (& state) viewed.place)
                      (if write?
                        own.OwnershipAccess.Write
                        own.OwnershipAccess.Read))
                    (& source)))
                (try
                  (normalize-note-use!
                    state
                    state.form-block
                    (- (array-ref state.instruction-counts state.form-block) 1)
                    route.place)))))
          (NormalizeInt.Ok route.place))))))

;; The referent route of `formed`, the place a borrow just formed, when it is
;; a view binder's own place (`normalize-view-binder!`): the place it views,
;; reached as a dereference of the binder (`normalize-place!`) is, of the
;; referent type the class of its typed type names (a field of the binder
;; reaches the same place), or else of the binder's own type (a payload typed
;; as its value; a class holding references names `Unit`); else no route.
(define (normalize-view-binder-referent!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [formed : (& formed NormalizeValue)]) : NormalizeRouteResult
  (let
    [route : NormalizePlaceRoute
      (NormalizePlaceRoute formed.place -1 -1 false false)]
    [container : i64 (array-ref state.body.places formed.place).type.index]
    (if (and
      (< state.formed-loan 0)
      (not state.formed-indexed)
      (try (normalize-view-binder-route? (& state) store lease (& route))))
      (let
        ;; Classes are per typed type (`normalize-place!`'s step container),
        ;; not per normalized one.
        [named : i64
          (try
            (normalize-class-referent-type!
              state
              store
              lease
              (array-ref state.place-typed formed.place)))]
        [referent : i64
          (if (> named 0)
            named
            container)]
        [_form : unit (set! state.form-block formed.block)]
        [own : NormalizeInt (normalize-view-own! state (& route) referent)]
        ;; A region-tagged binder holding a value of its own frame (a call's
        ;; result, a reassigned view) views nothing (#9288); a reassigned
        ;; view-alias binder may, by the path (`normalize-view-own!`).
        [found : NormalizeRouteResult
          (match own
            [(NormalizeInt.Ok at)
              (if (or
                (>= at 0)
                (and
                  (= at -2)
                  (normalize-i64-member?
                    (& state.frame-view-places)
                    formed.place)))
                (NormalizeRouteResult.Ok
                  (NormalizePlaceRoute -1 -1 -1 false false))
                (normalize-view-referent! state (& route) referent))]
            [(NormalizeInt.Err failure) (NormalizeRouteResult.Err failure)])]
        (set! state.form-block -1)
        found)
      (NormalizeRouteResult.Ok (NormalizePlaceRoute -1 -1 -1 false false)))))

;; Arguments evaluate left to right into fresh temporaries, so a later
;; argument cannot observe a write to an earlier argument's source. The call
;; then consumes every temporary: a move-only argument is transferred to the
;; callee. A call whose result is Never does not return; no cleanup runs after
;; it, matching the language's no-unwind abort policy. A primitive consumes its
;; value operands the same way; its result is a fresh value.
(define (normalize-operands!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (cond
    [(normalize-builtin-code? node 150)
      (normalize-receiver-tail! state store lease node block depth)]
    [(normalize-builtin-code? node 152)
      (normalize-owned-element! state store lease node block depth)]
    [(normalize-builtin-code? node 154)
      (normalize-literal-select! state store lease node block depth)]
    ;; A control-flow receiver is only a store's first operand.
    [(normalize-builtin-code? node 151)
      (normalize-value-structural
        "ownership normalization: store receiver outside its store")]
    [else (normalize-call! state store lease node block depth)]))

;; A box, fixed-array, dynamic-array or tuple literal whose value carries a
;; cleanup obligation (SPEC 4.7.1): it owns its operands' obligations.
;; The place a store's receiver loan `loan` names: through an implicit
;; reborrow of a reference binder (a slice store through
;; `(&mut r (Slice T))`), the binder's referent.
(define (normalize-store-target [state : (& state NormalizeState)] [loan : i64]) : i64
  (if (or
    (normalize-i64-member? (& state.reborrow-loans) loan)
    (and
      (normalize-i64-member? (& state.reservation-loans) loan)
      (normalize-i64-member? (& state.reborrow-loans) (- loan 1))))
    (normalize-direct-referent-place
      state
      (array-ref state.body.loans loan).place.index)
    (array-ref state.body.loans loan).place.index))

;; Whether a push or element store (forms 104, 105) moves its value into
;; storage that a cleanup-owning aggregate's own cleanup releases: its
;; receiver (borrowed by loans `first` up to `end`) lies inside a value of
;; such a type, as a generated container's slots do (SPEC 4.7.1). A raw
;; `ptr-write!` does too when its pointer is formed from such storage's
;; element data (form 101), as a generated container refills a slot it took
;; empty. The store takes the value's obligation over; into any other
;; storage, a raw pointer write included, it is lost.
(define (normalize-container-store?
  [state : (& state NormalizeState)]
  [node : (& node NormalizeNode)]
  [first : i64]
  [end : i64]
  [slot-write? : bool]) : bool
  (let
    [loan : i64 first]
    [found : bool false]
    (when
      (or
        slot-write?
        (normalize-builtin-code? node 104)
        (normalize-builtin-code? node 105))
      (while (and (not found) (< loan end))
        (let
          [place : i64
            (own.ownership-parent
              (&
                (array-ref
                  state.body.places
                  (normalize-store-target state loan))))]
          (while (and (not found) (>= place 0))
            (if (normalize-cleanup-type?
              state
              (array-ref state.body.places place).type.index)
              (set! found true)
              (set!
                place
                (own.ownership-parent (& (array-ref state.body.places place))))))
          (set! loan (+ loan 1)))))
    found))

;; Whether `node` is a raw `ptr-write!` whose pointer operand is spelled
;; `(ptr-offset (__tl_array-data array) index)`: a write into an element of an
;; array's own storage (see `normalize-container-store?`).
(define (normalize-slot-write?
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]) : NormalizeBool
  (match (& node.operation)
    [(NormalizeOperation.Primitive (typed.TypedPrimitive.PtrWrite))
      (let
        [offset : typed.TypedOccurrenceId (normalize-child-id node 0)]
        (if (try (normalize-primitive-occurrence? store lease offset 193))
          (match (typed.typed-child-get! store lease offset 0)
            [(typed.TypedChildResult.Ok data)
              (normalize-primitive-occurrence? store lease data 101)]
            [(typed.TypedChildResult.Err error) (normalize-bool-typed error)])
          (NormalizeBool.Ok false)))]
    [_ (NormalizeBool.Ok false)]))

;; Whether occurrence `id` is `ptr-offset` (193) or builtin form `code`.
(define (normalize-primitive-occurrence?
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]
  [code : i64]) : NormalizeBool
  (match (typed.typed-occurrence-get! store lease id)
    [(typed.TypedNodeResult.Ok view)
      (NormalizeBool.Ok
        (match (& view.operation)
          [(typed.TypedOperation.Primitive (typed.TypedPrimitive.PtrOffset))
            (= code 193)]
          [(typed.TypedOperation.Primitive
              (typed.TypedPrimitive.Builtin found _))
            (= found code)]
          [_ false]))]
    [(typed.TypedNodeResult.Err error) (normalize-bool-typed error)]))

(define (normalize-owning-literal?
  [state : (& state NormalizeState)]
  [node : (& node NormalizeNode)]) : bool
  (and
    (or
      (normalize-builtin-code? node 109)
      (normalize-builtin-code? node 114)
      (normalize-builtin-code? node 115)
      (normalize-builtin-code? node 129))
    (normalize-cleanup-type? state node.type)))

(define (normalize-builtin-code? [node : (& node NormalizeNode)] [code : i64]) : bool
  (match (& node.operation)
    [(NormalizeOperation.Primitive (typed.TypedPrimitive.Builtin found _))
      (= found code)]
    [_ false]))

;; Both scratch forms consume their operands while the source arena lives.
;; Their checked clone step constructs the result in the enclosing arena.
(define (normalize-clone-out-code? [code : i64]) : bool
  (or (= code 127) (= code 128)))

;; A tail of a control-flow store receiver (form 150, over the mutable borrow
;; of the place it selects, SPEC 5.10): the place is formed here and recorded
;; for its store, which borrows it after the stored value
;; (`normalize-receiver-store!`). A temporary contributes its value to the
;; receiver join so the store can borrow it there. An outer place stays in
;; its original storage and contributes only a placeholder to the join.
(define (normalize-receiver-tail!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (unless
    (and (> state.receiver-depth 0) (= (array-length node.children) 1))
    (return
      (normalize-value-structural
        "ownership normalization: receiver tail outside a store")))
  (let
    [receiver : NormalizeDeferredReceiver
      (try
        (normalize-form-store-receiver!
          state
          store
          lease
          (normalize-child-id node 0)
          block
          depth))]
    [formed : i64 receiver.borrowed.block]
    [place : i64 receiver.borrowed.place]
    [retained : NormalizeNode (normalize-borrow-node-copy (& receiver.node))]
    (try (normalize-retain-node! state retained place))
    (let
      [temporary? : bool
        (and (>= place 0) (= (normalize-binder-owner (& state) place) 7))]
      ;; A deferred temporary names the joined value at the store.
      (when temporary? (set! receiver.borrowed.place -1))
      (__tl_array-push! state.receiver-targets receiver)
      (cond
        [(< formed 0) (normalize-value-exit)]
        [temporary?
          (NormalizeValueResult.Ok (NormalizeValue node.type place formed))]
        [else (normalize-value! state formed node.type (& node.source))]))))

;; An element moved out of a `for` loop's private array (form 152): the
;; macro's index visits each element once and no other code names the array,
;; so the array place (child 0) is only read, and the element is a fresh value
;; the item binding owns. An element of an array of references (or of values
;; holding them) holds the array's loans.
(define (normalize-owned-element!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (unless
    (= (array-length node.children) 1)
    (return (normalize-value-type-error)))
  (let
    [formed : NormalizeValue
      (try (normalize-walk-child! state store lease node 0 block depth))]
    (normalize-emit-read! state formed.block formed.place (& node.source))
    (let
      [element : NormalizeValue
        (try (normalize-value! state formed.block node.type (& node.source)))]
      (try (normalize-note-flow! state formed.place element.place))
      (NormalizeValueResult.Ok element))))

;; A literal index into an array literal (form 154: the elements, then the
;; literal index): every element is evaluated in order, the selected one moves
;; into the result and the others are dropped, so the result holds only the
;; selected element's loans.
(define (normalize-literal-select!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (let
    [count : i64 (array-length node.children)]
    [selected : i64
      (if (< count 2)
        -1
        (try
          (normalize-literal-index!
            state
            store
            lease
            (normalize-child-id node (- count 1)))))]
    [values : (__tl_dyn-array i64) (normalize-no-i64s)]
    [active : i64 block]
    [index : i64 0]
    [exited? : bool false]
    (unless
      (and (>= selected 0) (< selected (- count 1)))
      (return (normalize-value-type-error)))
    (while (< index count)
      (let
        [value : NormalizeValue
          (try
            (normalize-walk-child! state store lease node index active depth))]
        ;; A diverging element is an exit: the later ones never run (each is
        ;; walked in a block nothing reaches) and nothing is selected.
        (if (or exited? (= value.type 13))
          (begin
            (set! exited? true)
            (set! active (try (normalize-block! state (& node.source)))))
          (begin
            (normalize-push! values value.place)
            (set! active value.block)))
        (set! index (+ index 1))))
    (when exited? (return (normalize-value-exit)))
    (let
      [result : i64
        (try (normalize-local! state node.type false (& node.source)))]
      (try
        (normalize-transfer!
          state
          active
          (array-ref values selected)
          result
          (& node.source)))
      (set! index 0)
      (while (< index (- count 1))
        (when
          (!= index selected)
          (normalize-emit-consume!
            state
            active
            (array-ref values index)
            (& node.source)))
        (set! index (+ index 1)))
      (NormalizeValueResult.Ok (NormalizeValue node.type result active)))))

;; A copy of a receiver tail's borrow node: retained (with the place it
;; forms) while the original waits for its reservation at the store.
(define (normalize-borrow-node-copy [node : (& node NormalizeNode)]) : NormalizeNode
  (let
    [children : (__tl_dyn-array typed.TypedOccurrenceId)
      (__tl_make-array typed.TypedOccurrenceId 0)]
    [index : i64 0]
    (while (< index (array-length node.children))
      (__tl_array-push!
        children
        (typed.TypedOccurrenceId
          (typed.typed-handle-copy (& (array-ref node.children index).handle))))
      (set! index (+ index 1)))
    (NormalizeNode
      (typed.typed-handle-copy (& node.handle))
      node.type
      (own.ownership-source-copy (& node.source))
      (match (& node.operation)
        [(NormalizeOperation.Borrow mutable?)
          (NormalizeOperation.Borrow mutable?)]
        [_ NormalizeOperation.Sequence])
      children
      -1
      (normalize-no-i64s)
      node.typed
      node.expression)))

;; The store through a control-flow receiver: its tails formed the places in
;; `targets` (in its operand order), and after every other operand ran one of
;; them is borrowed for the store, as a single receiver is. Which tail ran is
;; not tracked, so each target is reserved and activated on its own path out
;; of an opaque choice, and its reference joins the store's receiver
;; temporary (`type`). `cleanup?`: the stored value owns a cleanup, so each
;; target must be empty (`normalize-overwrite-check!`).
(define (normalize-receiver-store!
  [state : (&mut state NormalizeState)]
  [targets : (__tl_dyn-array NormalizeDeferredReceiver)]
  [selected : i64]
  [type : i64]
  [cleanup? : bool]
  [block : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeValueResult
  (let
    [count : i64 (array-length targets)]
    [joined : i64 (try (normalize-local! state type false source))]
    [merge : i64 (try (normalize-block! state source))]
    [current : i64 block]
    [index : i64 0]
    (when (< count 1) (return (normalize-value-type-error)))
    (while (< index count)
      (let
        [arm : i64
          (if (< index (- count 1))
            (let
              [choice : NormalizeValue
                (try (normalize-value! state current 1 source))]
              [taken : i64 (try (normalize-block! state source))]
              [rest : i64 (try (normalize-block! state source))]
              (try
                (normalize-terminate!
                  state
                  current
                  (own.OwnershipTerminator.Branch
                    (normalize-place-id (& state) choice.place)
                    (normalize-block-id (& state) taken)
                    (normalize-block-id (& state) rest))))
              (set! current rest)
              taken)
            current)]
        [target : (& targets NormalizeDeferredReceiver)
          (& (array-ref targets index))]
        [place : i64
          (if (< target.borrowed.place 0)
            selected
            target.borrowed.place)]
        [_overwrite : unit
          (when
            cleanup?
            (try (normalize-overwrite-check! state arm place source)))]
        [mark : i64 state.reserved-count]
        [first-loan : i64 state.loan-count]
        [reserved : NormalizeValue
          (try
            (normalize-reserve-place!
              state
              (& target.node)
              (NormalizeValue target.borrowed.type place arm)
              target.parent
              target.via))]
        (try
          (normalize-activate-reservations!
            state
            reserved.block
            mark
            first-loan
            state.loan-count))
        (try
          (normalize-transfer!
            state
            reserved.block
            reserved.place
            joined
            source))
        (try
          (normalize-terminate!
            state
            reserved.block
            (own.OwnershipTerminator.Goto (normalize-block-id (& state) merge))))
        (set! index (+ index 1))))
    (NormalizeValueResult.Ok (NormalizeValue type joined merge))))

;; The loans the array operand of an element store took (from `first` to
;; `end`), and the activated loans on the same places.
(define (normalize-mark-store-loans!
  [state : (&mut state NormalizeState)]
  [first : i64]
  [end : i64]
  [element : i64]) : unit
  (let
    [loan : i64 first]
    (while (and (>= end 0) (< loan state.loan-count))
      (when
        (or
          (< loan end)
          (normalize-loan-place-among?
            (& state)
            (array-ref state.body.loans loan).place.index
            first
            end)
          (normalize-store-prefix? (& state) loan))
        (normalize-push! state.store-loans loan)
        (normalize-push! state.store-elements element))
      (set! loan (+ loan 1)))
    unit))

;; An element store's literal index (child 1 of form 105, 125 or 126), or -1.
(define (normalize-literal-element!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]) : NormalizeInt
  (if (not
    (and
      (= (array-length node.children) 3)
      (match (& node.operation)
        [(NormalizeOperation.Primitive (typed.TypedPrimitive.Builtin code _))
          (or (= code 105) (= code 125) (= code 126))]
        [_ false])))
    (NormalizeInt.Ok -1)
    (normalize-literal-index! state store lease (normalize-child-id node 1))))

;; A nonnegative integer literal occurrence's value, or -1.
(define (normalize-literal-index!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]) : NormalizeInt
  (let
    [header : NormalizeHeader (try (normalize-header! state store lease id))]
    (match (& header.operation)
      [(NormalizeOperation.Literal (ast.AstLiteral.Int value _))
        (NormalizeInt.Ok
          (if (>= value 0)
            value
            -1))]
      [_ (NormalizeInt.Ok -1)])))

;; A field code naming array element `element` in a diagnostic path (see
;; `OwnershipMoveDiagnostic.fields`).
(define (normalize-element-field [element : i64]) : i64
  (- -1000000 element))

;; The literal element a store loan writes, or -1.
(define (normalize-store-element
  [state : (& state NormalizeState)]
  [loan : i64]) : i64
  (let
    [index : i64 0]
    [element : i64 -1]
    (while (< index (array-length state.store-loans))
      (when
        (and
          (= (array-ref state.store-loans index) loan)
          (< index (array-length state.store-elements)))
        (set! element (array-ref state.store-elements index)))
      (set! index (+ index 1)))
    element))

(define (normalize-loan-place-among?
  [state : (& state NormalizeState)]
  [place : i64]
  [first : i64]
  [end : i64]) : bool
  (let
    [loan : i64 first]
    [found : bool false]
    (while (and (not found) (< loan end))
      (when
        (= (array-ref state.body.loans loan).place.index place)
        (set! found true))
      (set! loan (+ loan 1)))
    found))

;; Whether `loan` is an instant loan `normalize-write-prefix!` issued before
;; a store loan's access.
(define (normalize-store-prefix?
  [state : (& state NormalizeState)]
  [loan : i64]) : bool
  (let
    [index : i64 0]
    [found : bool false]
    (while (and (not found) (< index (array-length state.prefix-loans)))
      (when
        (= (array-ref state.prefix-loans index) loan)
        (set!
          found
          (normalize-store-loan? state (array-ref state.prefix-triggers index))))
      (set! index (+ index 1)))
    found))

(define (normalize-store-loan? [state : (& state NormalizeState)] [loan : i64]) : bool
  (let
    [index : i64 0]
    [found : bool false]
    (while (< index (array-length state.store-loans))
      (when (= (array-ref state.store-loans index) loan) (set! found true))
      (set! index (+ index 1)))
    found))

;; A store receiver formed but not yet reserved: the mutable-borrow node, its
;; formed place, and the loan and reference binder it was reached through.
(defstruct NormalizeDeferredReceiver
  (node NormalizeNode)
  (borrowed NormalizeValue)
  (parent i64)
  (via i64))

(defenum NormalizeMaybeDeferred
  (Some NormalizeDeferredReceiver)
  (No))

;; A control-flow store receiver's formed targets and reference type.
(defenum NormalizeMaybeSelection
  (Some (__tl_dyn-array NormalizeDeferredReceiver) i64)
  (No))

(defenum NormalizeDeferredResult
  (Ok NormalizeDeferredReceiver)
  (Err (Box OwnershipNormalizeFailure)))

(defenum NormalizeBool
  (Ok bool)
  (Err (Box OwnershipNormalizeFailure)))

;; `NormalizeBool` failures (see `normalize-body-unsupported`).
(define (normalize-bool-typed [error : typed.TypedError]) : NormalizeBool
  (NormalizeBool.Err (box (OwnershipNormalizeFailure.Typed error))))

;; Whether occurrence `id` is a control-flow store receiver (form 151).
(define (normalize-receiver-occurrence?
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]) : NormalizeBool
  (match (typed.typed-occurrence-get! store lease id)
    [(typed.TypedNodeResult.Ok view)
      (NormalizeBool.Ok
        (match (& view.operation)
          [(typed.TypedOperation.Primitive
              (typed.TypedPrimitive.Builtin code _))
            (= code 151)]
          ;; ArenaScope (as Sequence) takes this arm.
          [_ false]))]
    [(typed.TypedNodeResult.Err error) (normalize-bool-typed error)]))

(define (normalize-mutable-borrow-occurrence?
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]) : NormalizeBool
  (match (typed.typed-occurrence-get! store lease id)
    [(typed.TypedNodeResult.Ok view)
      (NormalizeBool.Ok
        (match (& view.operation)
          [(typed.TypedOperation.Borrow true) true]
          ;; ArenaScope (as Sequence) takes this arm.
          [_ false]))]
    [(typed.TypedNodeResult.Err error) (normalize-bool-typed error)]))

;; Form the place a store's mutable-borrow receiver names, as
;; `normalize-reserve-emit!` does, leaving its reservation to the store.
(define (normalize-form-store-receiver!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]
  [block : i64]
  [depth : i64]) : NormalizeDeferredResult
  (try (normalize-charge! state 1 1 0))
  (let
    [node : NormalizeNode (try (normalize-node! state store lease id))]
    [active : i64
      (if (< block 0)
        (try (normalize-block! state (& node.source)))
        block)]
    [borrowed : NormalizeValue
      (try (normalize-walk-child! state store lease (& node) 0 active depth))]
    (unless
      (= (array-length node.children) 1)
      (return (NormalizeDeferredResult.Err (box (normalize-type-error)))))
    (normalize-note-view-write! state borrowed.place)
    (NormalizeDeferredResult.Ok
      (NormalizeDeferredReceiver
        node
        borrowed
        state.formed-loan
        state.formed-binder))))

(define (normalize-call!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (let
    [active : i64 block]
    ;; One operand per child: every one is evaluated unless one diverges
    ;; (and then they are not used).
    [operands : (__tl_dyn-array i64)
      (__tl_make-array i64 (array-length node.children))]
    [index : i64 0]
    [mark : i64 state.reserved-count]
    ;; A store's written operand: an array element (forms 105 and 126, `set!` of
    ;; `array-ref`; form 125 through a slice reference) or box contents (form
    ;; 111, `set!` of `deref`).
    [store? : bool
      (match (& node.operation)
        [(NormalizeOperation.Primitive (typed.TypedPrimitive.Builtin code _))
          (or (= code 105) (= code 111) (= code 125) (= code 126))]
        [_ false])]
    ;; A store or a push (form 104) writes its receiver's place.
    [writes? : bool
      (or
        store?
        (match (& node.operation)
          [(NormalizeOperation.Primitive (typed.TypedPrimitive.Builtin code _))
            (= code 104)]
          [_ false]))]
    [first-loan : i64 state.loan-count]
    [store-end : i64 -1]
    [slot-write? : bool (try (normalize-slot-write? store lease node))]
    ;; A store's receiver place is formed in order (its index operands run
    ;; first) but reserved only at the store, after the stored value (SPEC
    ;; 5.10: the destination is resolved again after the right-hand side, which
    ;; may grow or reassign its container but not leave it moved).
    [deferred : NormalizeMaybeDeferred NormalizeMaybeDeferred.No]
    ;; A receiver selecting its place through control flow (form 151) forms a
    ;; place in each tail; one of them is borrowed at the store the same way.
    [selection : NormalizeMaybeSelection NormalizeMaybeSelection.No]
    ;; An operand diverged: the call is never made.
    [exited? : bool false]
    (while (< index (array-length node.children))
      (let
        [value : NormalizeValue
          (cond
            [(and
                store?
                (= index 0)
                (try
                  (normalize-receiver-occurrence?
                    store
                    lease
                    (normalize-child-id node 0))))
              (let
                [select : NormalizeNode
                  (try
                    (normalize-node!
                      state
                      store
                      lease
                      (normalize-child-id node 0)))]
                [type : i64 select.type]
                [saved : (__tl_dyn-array NormalizeDeferredReceiver)
                  (replace!
                    state.receiver-targets
                    (normalize-no-deferred-receivers))]
                [_open : unit
                  (set! state.receiver-depth (+ state.receiver-depth 1))]
                [selected : NormalizeValue
                  (try
                    (normalize-walk-child!
                      state
                      store
                      lease
                      (& select)
                      0
                      active
                      depth))]
                [_close : unit
                  (set! state.receiver-depth (- state.receiver-depth 1))]
                [targets : (__tl_dyn-array NormalizeDeferredReceiver)
                  (replace! state.receiver-targets saved)]
                (unless
                  (= (array-length select.children) 1)
                  (return (normalize-value-type-error)))
                (try (normalize-retain-node! state select selected.place))
                (set! selection (NormalizeMaybeSelection.Some targets type))
                (NormalizeValue
                  (if (= selected.type 13)
                    13
                    type)
                  selected.place
                  selected.block))]
            [(and
                store?
                (= index 0)
                (try
                  (normalize-mutable-borrow-occurrence?
                    store
                    lease
                    (normalize-child-id node 0))))
              (let
                [receiver : NormalizeDeferredReceiver
                  (try
                    (normalize-form-store-receiver!
                      state
                      store
                      lease
                      (normalize-child-id node 0)
                      active
                      depth))]
                [formed : NormalizeValue
                  (NormalizeValue
                    receiver.borrowed.type
                    -1
                    receiver.borrowed.block)]
                (set! deferred (NormalizeMaybeDeferred.Some receiver))
                formed)]
            [else
              (try
                (normalize-argument-in-context!
                  state
                  store
                  lease
                  (normalize-child-id node index)
                  active
                  depth
                  ;; Calls and builtin forms take two-phase mutable operands;
                  ;; a tuple literal (form 129) and a closure's captures
                  ;; (form 135) move their values in.
                  (match (& node.operation)
                    [(NormalizeOperation.Call _ _ _ _ _ _) true]
                    [(NormalizeOperation.Primitive
                        (typed.TypedPrimitive.Builtin code _))
                      (not (normalize-builtin-moves-operands? code))]
                    [_ false])
                  ;; A constructor's arguments are stored (3); a call's are passed (2).
                  (match (& node.operation)
                    [(NormalizeOperation.Call key _ discharge? indirect? _ _)
                      (if (and discharge? (< key 0) (not indirect?))
                        3
                        2)]
                    [_ 0])))])]
        (if (or exited? (= value.type 13))
          ;; A diverging operand is an exit: the operands after it never run,
          ;; each walked in a block nothing reaches (as a binary's right
          ;; operand after a diverging left one), and the call is never made.
          (begin
            (set! exited? true)
            (set! active (try (normalize-block! state (& node.source)))))
          (begin
            (try (normalize-charge! state 1 1 0))
            (set! (array-ref operands index) value.place)
            (when (= index 0) (set! store-end state.loan-count))
            (set! active value.block)))
        (set! index (+ index 1))))
    ;; Reservations the evaluated operands made are never activated, and a
    ;; store's receiver formed before the exit is never reserved. An implicit
    ;; reborrow's child loan exists from its reservation, so it is issued
    ;; where the call would activate it, in the block nothing reaches: every
    ;; loan keeps its one static definition.
    (when
      exited?
      (let
        [dropped : i64 mark]
        (while (< dropped state.reserved-count)
          (when
            (>= (array-ref state.reserved-children dropped) 0)
            (try
              (normalize-emit!
                state
                active
                (own.OwnershipOperation.Reborrow
                  (normalize-loan-id
                    (& state)
                    (array-ref state.reserved-children dropped)))
                (& node.source))))
          (set! dropped (+ dropped 1))))
      (set! state.reserved-count mark)
      (match deferred
        [(NormalizeMaybeDeferred.Some receiver)
          (try (normalize-retain-node! state receiver.node -1))]
        [(NormalizeMaybeDeferred.No) unit])
      (return (normalize-value-exit)))
    (match selection
      [(NormalizeMaybeSelection.Some targets type)
        (let
          [cleanup? : bool
            (and
              (> (array-length operands) 1)
              (normalize-cleanup-type?
                (& state)
                (array-ref
                  state.body.places
                  (array-ref operands (- (array-length operands) 1))).type.index))]
          [_first : unit (set! first-loan state.loan-count)]
          [joined : NormalizeValue
            (try
              (normalize-receiver-store!
                state
                targets
                (array-ref operands 0)
                type
                cleanup?
                active
                (& node.source)))]
          (set! (array-ref operands 0) joined.place)
          (set! store-end state.loan-count)
          (set! active joined.block))]
      [(NormalizeMaybeSelection.No) unit])
    (match deferred
      [(NormalizeMaybeDeferred.Some receiver)
        (let
          ;; Storing a cleanup owner into an element would lose the cleanup of
          ;; the element it overwrites: the element is reached only as its
          ;; whole array, which must not hold it (as `normalize-assign-place!`).
          [_overwrite : unit
            (when
              (and
                (> (array-length operands) 1)
                (normalize-cleanup-type?
                  (& state)
                  (array-ref
                    state.body.places
                    (array-ref operands (- (array-length operands) 1))).type.index))
              (try
                (normalize-overwrite-check!
                  state
                  active
                  receiver.borrowed.place
                  (& node.source))))]
          [_first : unit (set! first-loan state.loan-count)]
          [reserved : NormalizeValue
            (try
              (normalize-reserve-place!
                state
                (& receiver.node)
                (NormalizeValue
                  receiver.borrowed.type
                  receiver.borrowed.place
                  active)
                receiver.parent
                receiver.via))]
          (try (normalize-retain-node! state receiver.node reserved.place))
          (set! (array-ref operands 0) reserved.place)
          (set! store-end state.loan-count)
          (set! active reserved.block))]
      [(NormalizeMaybeDeferred.No) unit])
    (try
      (normalize-activate-reservations!
        state
        active
        mark
        first-loan
        (if writes?
          store-end
          -1)))
    ;; A conflict at a store's or a push's receiver borrow reports as an
    ;; assignment to the written place.
    (when
      writes?
      (normalize-mark-store-loans!
        state
        first-loan
        store-end
        (try (normalize-literal-element! state store lease node))))
    ;; A stored value (the last operand of a store, or a push, form 104)
    ;; goes into the place the first operand borrows, which now holds the
    ;; value's loans (an array of references). A parameter's referent keeps
    ;; them live until the body returns (`normalize-note-exit-referent-uses!`).
    ;; Through an implicit reborrow of a reference binder (a slice store
    ;; through `(&mut r (Slice T))`), the loan names the binder until it is
    ;; patched to its parent: the value goes into the binder's referent.
    (when
      (and
        (or
          store?
          (match (& node.operation)
            [(NormalizeOperation.Primitive
                (typed.TypedPrimitive.Builtin code _))
              (= code 104)]
            [_ false]))
        (>= store-end 0)
        (> (array-length operands) 1))
      (let
        [stored : i64 (array-ref operands (- (array-length operands) 1))]
        [loan : i64 first-loan]
        (when
          (!= (normalize-reference-kind (& state) stored) 0)
          (while (< loan store-end)
            (let
              [target : i64 (normalize-store-target (& state) loan)]
              (try (normalize-note-flow! state stored target))
              (set! loan (+ loan 1)))))))
    ;; A call that may assign a module value writes it here, after its
    ;; operands (#7904); a safe spawn (form 136) is keyed by its occurrence.
    (match (& node.operation)
      [(NormalizeOperation.Call _ _ _ _ _ record)
        (try (normalize-global-writes! state active record (& node.source)))]
      [_
        (when
          (normalize-builtin-code? node 136)
          (try
            (normalize-global-writes!
              state
              active
              (- -2 node.handle.index)
              (& node.source))))])
    ;; A slice element (form 125) is always initialized: storing a cleanup
    ;; owner over it would lose its cleanup. The activated slice reference is
    ;; what is checked, so such a store is always rejected.
    (when
      (and
        (normalize-builtin-code? node 125)
        (> (array-length operands) 2)
        (normalize-cleanup-type?
          (& state)
          (array-ref
            state.body.places
            (array-ref operands (- (array-length operands) 1))).type.index))
      (try
        (normalize-overwrite-check!
          state
          active
          (array-ref operands 0)
          (& node.source))))
    (set! index 0)
    (while (< index (array-length operands))
      ;; An owner's value passed on is discharged by a call that takes it
      ;; over (its declared cleanup function, a cleanup-owning aggregate's
      ;; constructor, or a function whose parameter then owns it), an
      ;; aggregate literal whose value then carries its cleanup, or a store
      ;; into a container's own storage.
      (try
        (normalize-obligation-consume!
          state
          (array-ref operands index)
          (match (& node.operation)
            [(NormalizeOperation.Call _ _ discharge? _ _ _) discharge?]
            [_
              (or
                (normalize-owning-literal? (& state) node)
                (and
                  (= index (- (array-length operands) 1))
                  (normalize-container-store?
                    (& state)
                    node
                    first-loan
                    store-end
                    slot-write?)))])
          (& node.source)))
      (normalize-emit-consume!
        state
        active
        (array-ref operands index)
        (& node.source))
      (set! index (+ index 1)))
    (if (= node.type 13)
      (begin
        (try (normalize-terminate! state active own.OwnershipTerminator.Abort))
        (normalize-value-exit))
      (let
        [result : NormalizeValue
          (try (normalize-value! state active node.type (& node.source)))]
        ;; A call relates its operands and result through its callee's
        ;; signature, instantiated afresh for this call
        ;; (`normalize-region-edges`). An operation without one (a
        ;; primitive) may put any operand's loans in its result.
        (let
          [signature : i64
            (match (& node.operation)
              [(NormalizeOperation.Call _ _ _ _ signature _) signature]
              [_ -1])]
          (if (>= signature 0)
            (normalize-note-call!
              state
              signature
              (& operands)
              result.place
              (match (& node.operation)
                [(NormalizeOperation.Call _ _ _ indirect? _ _) indirect?]
                [_ false]))
            (unless
              (match (& node.operation)
                [(NormalizeOperation.Primitive
                    (typed.TypedPrimitive.Builtin code _))
                  (normalize-clone-out-code? code)]
                [_ false])
              (set! index 0)
              (while (< index (array-length operands))
                (try
                  (normalize-note-flow!
                    state
                    (array-ref operands index)
                    result.place))
                (set! index (+ index 1))))))
        (match (& node.operation)
          [(NormalizeOperation.Call _ _ _ _ _ _)
            (try
              (normalize-temporary-disposals!
                state
                result.block
                (& operands)
                (& node.source)))]
          [_ unit])
        (NormalizeValueResult.Ok result)))))

;; The place of every global binder the write table names, made before the
;; walk: a module value is initialized at entry wherever it is first named.
(define (normalize-global-places!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]) : NormalizeUnit
  (let
    [records : (__tl_dyn-array i64) (normalize-no-i64s)]
    [index : i64 0]
    (normalize-append-unique! (&mut records) (& state.global-writes.binders))
    (normalize-append-unique!
      (&mut records)
      (& state.global-writes.cleanup-binders))
    (normalize-append-unique!
      (&mut records)
      (& state.global-writes.owner-binders))
    (try (normalize-charge! state 0 (array-length records) 0))
    (while (< index (array-length records))
      (let
        [id : typed.TypedBinderId
          (match (typed.typed-binder-at! store lease (array-ref records index))
            [(typed.TypedBinderResult.Ok id) id]
            [(typed.TypedBinderResult.Err error)
              (return (normalize-unit-typed error))])]
        [place : i64 (try (normalize-binder! state store lease id))]
        (normalize-push! state.global-binders (array-ref records index))
        (normalize-push! state.global-places place))
      (set! index (+ index 1)))
    (NormalizeUnit.Ok unit)))

(define (normalize-global-place
  [state : (& state NormalizeState)]
  [binder : i64]) : i64
  (let
    [index : i64 0]
    (while (< index (array-length state.global-binders))
      (when
        (= (array-ref state.global-binders index) binder)
        (return (array-ref state.global-places index)))
      (set! index (+ index 1)))
    -1))

;; The first index of sorted `calls` at or after `record`.
(define (normalize-entries-lower-bound
  [calls : (& calls (__tl_dyn-array i64))]
  [record : i64]) : i64
  (let
    [low : i64 0]
    [high : i64 (array-length calls)]
    (while (< low high)
      (let
        [middle : i64 (/ (+ low high) 2)]
        (if (< (array-ref calls middle) record)
          (set! low (+ middle 1))
          (set! high middle))))
    low))

;; A `with` owner's cleanup runs at this exit of its scope (a move-aware
;; owner's may): it assigns each module value it may assign (#7904).
(define (normalize-owner-cleanup-writes!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [owner : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [count : i64 (array-length state.global-writes.owners)]
    [record : i64 -1]
    [index : i64 0]
    (when (= count 0) (return (NormalizeUnit.Ok unit)))
    (try (normalize-charge! state 0 (+ count state.binder-count) 0))
    (while (< index state.binder-count)
      (when
        (= (array-ref state.binders index).place owner)
        (set! record (array-ref state.binders index).handle.index))
      (set! index (+ index 1)))
    (set! index 0)
    (while (< index count)
      (when
        (and
          (>= record 0)
          (= (array-ref state.global-writes.owners index) record))
        (try
          (normalize-global-write!
            state
            block
            (array-ref state.global-writes.owner-binders index)
            (array-ref state.global-writes.owner-callees index)
            (array-ref state.global-writes.owner-globals index)
            (array-ref state.global-writes.owner-pending? index)
            source)))
      (set! index (+ index 1)))
    (NormalizeUnit.Ok unit)))

;; Typed call record `record` assigns each module value it may assign
;; (`OwnershipNormalizeGlobalWrites`, sorted by call record), as the callee
;; would: any loan of that global still live at the call conflicts, whatever
;; reference holds it (#7904).
(define (normalize-global-writes!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [record : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [count : i64 (array-length state.global-writes.calls)]
    [index : i64
      (normalize-entries-lower-bound (& state.global-writes.calls) record)]
    (try (normalize-charge! state 0 64 0))
    (while (and
      (!= record -1)
      (< index count)
      (= (array-ref state.global-writes.calls index) record))
      (try
        (normalize-global-write!
          state
          block
          (array-ref state.global-writes.binders index)
          (array-ref state.global-writes.callees index)
          (array-ref state.global-writes.globals index)
          (array-ref state.global-writes.pending? index)
          source))
      (set! index (+ index 1)))
    (NormalizeUnit.Ok unit)))

;; A temporary of a type with a declared cleanup, borrowed for a call, is
;; disposed of when the call returns: its cleanup assigns each module value
;; it may assign there (#7904), after the call's own loans ended but while a
;; reference the call returned, or an enclosing call's operand, may still
;; hold a loan of that global.
(define (normalize-temporary-disposals!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [operands : (& operands (__tl_dyn-array i64))]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [count : i64 (array-length state.global-writes.cleanup-keys)]
    [index : i64 0]
    (when (= count 0) (return (NormalizeUnit.Ok unit)))
    (try
      (normalize-charge!
        state
        0
        (* (array-length operands) (+ count state.origin-count))
        0))
    (while (< index (array-length operands))
      (let
        [root : i64 (normalize-place-root (& state) (array-ref operands index))]
        [at : i64 0]
        (while (< at state.origin-count)
          (when
            (= (array-ref state.origin-places at) root)
            (let
              [held : i64
                (normalize-place-root
                  (& state)
                  (array-ref state.body.loans (array-ref state.origin-loans at)).place.index)]
              [type : i64 (array-ref state.body.places held).type.index]
              [key : i64
                (if (and (>= type 0) (< type (array-length state.type-keys)))
                  (array-ref state.type-keys type)
                  -1)]
              [entry : i64 0]
              ;; A temporary: a value with no binder name of its own, and not
              ;; the synthetic referent of a reference (a call's result, say),
              ;; which nothing disposes of.
              (when
                (and
                  (>= key 0)
                  (< (normalize-binder-name (& state) held) 0)
                  (= (normalize-region-root (& state) held) held))
                (while (< entry count)
                  (when
                    (= (array-ref state.global-writes.cleanup-keys entry) key)
                    (try
                      (normalize-global-write!
                        state
                        block
                        (array-ref state.global-writes.cleanup-binders entry)
                        (array-ref state.global-writes.cleanup-callees entry)
                        (array-ref state.global-writes.cleanup-globals entry)
                        (array-ref state.global-writes.cleanup-pending? entry)
                        source)))
                  (set! entry (+ entry 1))))))
          (set! at (+ at 1))))
      (set! index (+ index 1)))
    (NormalizeUnit.Ok unit)))

;; Assign the module value of typed binder record `binder` at `block`, as
;; effect-graph node `callee` may (global node `global`); kept, with the
;; whole source of the call, for the diagnostic. A `pending?` effect is
;; probed instead: a fresh scalar is read there, and once the body is
;; certified the point is checked for a live loan of the global
;; (`normalize-deferred-effects`).
(define (normalize-global-write!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [binder : i64]
  [callee : i64]
  [global : i64]
  [pending? : bool]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [place : i64 (normalize-global-place (& state) binder)]
    [copy : own.OwnershipSource (try (normalize-source-copy! state source))]
    (when
      (< place 0)
      (return
        (normalize-unit-structural
          "ownership normalization: unresolved global binder")))
    (if pending?
      (let
        [marker : i64 (try (normalize-local! state 0 true source))]
        (normalize-emit-read! state block marker source)
        (normalize-push! state.probe-places marker)
        (normalize-push! state.probe-targets place)
        (normalize-push! state.probe-callees callee)
        (normalize-push! state.probe-globals global)
        (normalize-push-source! (&mut state.probe-sources) copy))
      (begin
        (normalize-emit-assign! state block place source)
        (normalize-push! state.effect-places place)
        (normalize-push-source! (&mut state.effect-sources) copy)
        (normalize-push! state.effect-callees callee)
        (normalize-push! state.effect-globals global)))
    (NormalizeUnit.Ok unit)))

;; The records of the global binders some loan borrows (a module value or a
;; part of one): only such a global can conflict with a call's effect on it.
(define (normalize-borrowed-globals [state : (& state NormalizeState)]) : (__tl_dyn-array
    i64)
  (let
    [out : (__tl_dyn-array i64) (normalize-no-i64s)]
    [index : i64 0]
    (while (< index state.binder-count)
      (let
        [place : i64 (array-ref state.binders index).place]
        [loan : i64 0]
        [found : bool false]
        (when
          (normalize-global-local?
            state
            (array-ref state.body.places place).local.index)
          (while (and (not found) (< loan (array-length state.body.loans)))
            (when
              (=
                (normalize-place-root
                  state
                  (array-ref state.body.loans loan).place.index)
                place)
              (set! found true))
            (set! loan (+ loan 1)))
          (when
            found
            (normalize-push! out (array-ref state.binders index).handle.index))))
      (set! index (+ index 1)))
    out))

;; The work `normalize-deferred-effects` does: one pass over the
;; instructions and the edges, and per probe the loans and one backward walk
;; of the blocks and edges.
(define (normalize-deferred-work [state : (& state NormalizeState)]) : i64
  (let
    [instructions : i64 0]
    [edges : i64 0]
    [block : i64 0]
    (while (< block (array-length state.body.blocks))
      (set!
        instructions
        (+
          instructions
          1
          (array-length (array-ref state.body.blocks block).instructions)))
      (set! edges (+ edges (normalize-block-successor-count state block)))
      (set! block (+ block 1)))
    (+
      instructions
      (* 2 edges)
      (array-length state.body.places)
      (*
        (array-length state.probe-places)
        (+
          (array-length state.body.loans)
          (array-length state.body.blocks)
          edges
          1)))))

;; The probes at which a loan of the probed global may be in force, by the
;; certified body: the loan is live there (some later use may read it) and
;; its borrow reaches the probe, so it may have been issued. Those calls
;; conflict if the effect graph later finds that the callee may assign the
;; global; this is the check the core applies to a known effect's write.
(defenum NormalizeDeferredEffectsResult
  (Ok OwnershipNormalizeDeferred)
  (Err (Box OwnershipNormalizeFailure)))

(define (normalize-deferred-effects
  [state : (& state NormalizeState)]
  [limits : own.OwnershipLimits]) : NormalizeDeferredEffectsResult
  (let
    [out : OwnershipNormalizeDeferred
      (OwnershipNormalizeDeferred
        (normalize-no-i64s)
        (normalize-no-i64s)
        (normalize-no-i64s)
        (normalize-no-sources)
        (normalize-no-sources))]
    ;; Without loans no global is borrowed (the liveness table is then empty).
    (when
      (or
        (= (array-length state.probe-places) 0)
        (= (array-length state.body.loans) 0))
      (return (NormalizeDeferredEffectsResult.Ok out)))
    (match (own.ownership-loan-liveness (& state.body) limits)
      [(own.OwnershipLoanLivenessResult.Err _)
        (NormalizeDeferredEffectsResult.Err
          (box OwnershipNormalizeFailure.Resource))]
      [(own.OwnershipLoanLivenessResult.Ok liveness)
        (let
          [places : i64 (array-length state.body.places)]
          [loans : i64 (array-length state.body.loans)]
          [blocks : i64 (array-length state.body.blocks)]
          ;; Per place, the probe whose marker it is; per probe, its block and
          ;; point; per loan, the block and instruction of its borrow.
          [probe-of : (__tl_dyn-array i64) (__tl_make-array i64 places)]
          [probe-blocks : (__tl_dyn-array i64)
            (__tl_make-array i64 (array-length state.probe-places))]
          [probe-indices : (__tl_dyn-array i64)
            (__tl_make-array i64 (array-length state.probe-places))]
          [loan-blocks : (__tl_dyn-array i64) (__tl_make-array i64 loans)]
          [loan-indices : (__tl_dyn-array i64) (__tl_make-array i64 loans)]
          ;; Per block, the last probe it has a path of edges to.
          [predecessors : NormalizePredecessors
            (normalize-block-predecessors state)]
          [marks : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
          [work : (__tl_dyn-array i64) (__tl_make-array i64 (+ blocks 1))]
          [index : i64 0]
          [block : i64 0]
          (while (< index places)
            (set! (array-ref probe-of index) -1)
            (set! index (+ index 1)))
          (set! index 0)
          (while (< index blocks)
            (set! (array-ref marks index) -1)
            (set! index (+ index 1)))
          (set! index 0)
          (while (< index (array-length state.probe-places))
            (set!
              (array-ref probe-of (array-ref state.probe-places index))
              index)
            (set! (array-ref probe-blocks index) -1)
            (set! (array-ref probe-indices index) -1)
            (set! index (+ index 1)))
          (set! index 0)
          (while (< index loans)
            (set! (array-ref loan-blocks index) -1)
            (set! (array-ref loan-indices index) -1)
            (set! index (+ index 1)))
          (while (< block blocks)
            (let
              [instructions : (&
                state
                (__tl_dyn-array own.OwnershipInstruction))
                (& (array-ref state.body.blocks block).instructions)]
              [at : i64 0]
              (while (< at (array-length instructions))
                (let
                  [op : (& state own.OwnershipOperation)
                    (& (array-ref instructions at).operation)]
                  [defined : i64 (own.ownership-loan-definition op)]
                  (when
                    (and (>= defined 0) (< defined loans))
                    (set! (array-ref loan-blocks defined) block)
                    (set! (array-ref loan-indices defined) at))
                  (match op
                    [(own.OwnershipOperation.Read place)
                      (when
                        (and
                          (>= place.index 0)
                          (< place.index places)
                          (>= (array-ref probe-of place.index) 0))
                        (set!
                          (array-ref
                            probe-blocks
                            (array-ref probe-of place.index))
                          block)
                        (set!
                          (array-ref
                            probe-indices
                            (array-ref probe-of place.index))
                          at))]
                    [_ unit]))
                (set! at (+ at 1))))
            (set! block (+ block 1)))
          (set! index 0)
          (while (< index (array-length state.probe-places))
            (let
              [probe-block : i64 (array-ref probe-blocks index)]
              [loan : i64 0]
              [found : i64 -1]
              [marked? : bool false]
              (when
                (and
                  (>= probe-block 0)
                  (< probe-block (array-length liveness.offsets)))
                (let
                  [point : i64
                    (+
                      (array-ref liveness.offsets probe-block)
                      (array-ref probe-indices index))]
                  (while (and (< found 0) (< loan loans))
                    (when
                      (and
                        (=
                          (normalize-place-root
                            state
                            (array-ref state.body.loans loan).place.index)
                          (array-ref state.probe-targets index))
                        (own.ownership-loan-live? (& liveness) point loan))
                      ;; The borrow reaches the probe: earlier in its block,
                      ;; or in a block with a path of edges to it.
                      (unless
                        marked?
                        (set! marked? true)
                        (normalize-mark-reaching!
                          (& predecessors)
                          probe-block
                          index
                          (&mut marks)
                          (&mut work)))
                      (let
                        [from : i64 (array-ref loan-blocks loan)]
                        (when
                          (or
                            (and
                              (= from probe-block)
                              (<
                                (array-ref loan-indices loan)
                                (array-ref probe-indices index)))
                            (and (>= from 0) (= (array-ref marks from) index)))
                          (set! found loan))))
                    (set! loan (+ loan 1))))
                (when
                  (>= found 0)
                  (normalize-push!
                    out.callees
                    (array-ref state.probe-callees index))
                  (normalize-push!
                    out.globals
                    (array-ref state.probe-globals index))
                  (normalize-push!
                    out.names
                    (normalize-binder-name
                      state
                      (array-ref state.probe-targets index)))
                  (normalize-push-source!
                    (&mut out.calls)
                    (own.ownership-source-copy
                      (& (array-ref state.probe-sources index))))
                  (normalize-push-source!
                    (&mut out.borrows)
                    (own.ownership-source-copy
                      (& (array-ref state.body.loans found).source))))))
            (set! index (+ index 1)))
          (NormalizeDeferredEffectsResult.Ok out))])))

;; Mark with `stamp` every block that has a path of at least one edge to
;; `target`: one backward walk, each block entering `work` at most once.
(define (normalize-mark-reaching!
  [predecessors : (& predecessors NormalizePredecessors)]
  [target : i64]
  [stamp : i64]
  [marks : (&mut marks (__tl_dyn-array i64))]
  [work : (&mut work (__tl_dyn-array i64))]) : unit
  (let
    [head : i64 0]
    [tail : i64 1]
    (set! (array-ref work 0) target)
    (while (< head tail)
      (let
        [block : i64 (array-ref work head)]
        [at : i64 (array-ref predecessors.start block)]
        (set! head (+ head 1))
        (while (< at (array-ref predecessors.start (+ block 1)))
          (let
            [from : i64 (array-ref predecessors.list at)]
            (when
              (!= (array-ref marks from) stamp)
              (set! (array-ref marks from) stamp)
              (set! (array-ref work tail) from)
              (set! tail (+ tail 1))))
          (set! at (+ at 1)))))))

;; The global assignment a call made with exactly `source` to the root of
;; `place` (`normalize-global-write!`), or -1.
(define (normalize-global-effect-at
  [state : (& state NormalizeState)]
  [place : i64]
  [source : (& source own.OwnershipSource)]) : i64
  (let
    [root : i64 (normalize-place-root state place)]
    [index : i64 0]
    (while (< index (array-length state.effect-places))
      (let
        [effect : (& state own.OwnershipSource)
          (& (array-ref state.effect-sources index))]
        (when
          (and
            (= (array-ref state.effect-places index) root)
            (= effect.line source.line)
            (= effect.column source.column)
            (= effect.path.id source.path.id)
            (own.ownership-expansion-equal? effect.expansion source.expansion))
          (return index)))
      (set! index (+ index 1)))
    -1))

(define (normalize-execute!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (let
    [count : i64 (array-length node.children)]
    [valid? : bool
      (match (& node.operation)
        [(or (NormalizeOperation.Literal _) (NormalizeOperation.Read _)
             (NormalizeOperation.Invalidate _) (NormalizeOperation.EndBrand _)
             (NormalizeOperation.ArenaEnd _ _)
             (NormalizeOperation.ThreadUsers _)
             (NormalizeOperation.RequireReleased _)
             (NormalizeOperation.RequireUnheld _))
          (= count 0)]
        [(or (NormalizeOperation.Initialize _) (NormalizeOperation.Assign _)
             (NormalizeOperation.Unary _))
          (= count 1)]
        [(NormalizeOperation.Binary _) (= count 2)]
        [(NormalizeOperation.If) (= count 3)]
        [(NormalizeOperation.While) (= count 2)]
        [(or (NormalizeOperation.Break) (NormalizeOperation.Continue))
          (= count 0)]
        [(NormalizeOperation.Return _) (<= count 1)]
        [(NormalizeOperation.Sequence) true]
        [(NormalizeOperation.ArenaScope) (= count 1)]
        [(NormalizeOperation.Call _ arguments _ _ _ _) (= count arguments)]
        [(NormalizeOperation.Primitive primitive)
          (= count (typed.typed-primitive-arity primitive))]
        [(NormalizeOperation.FormPlace _) true]
        [(NormalizeOperation.TakePlace) (= count 1)]
        [(or (NormalizeOperation.AssignPlace) (NormalizeOperation.ReplacePlace))
          (= count 2)]
        [(NormalizeOperation.Borrow _) (= count 1)]
        [(NormalizeOperation.Match _) (>= count 2)]
        ;; Arms and patterns are walked by their match only.
        [(or (NormalizeOperation.Arm) (NormalizeOperation.Pattern _)) false])]
    (unless
      valid?
      (return
        (normalize-value-structural
          "ownership normalization: selected child arity")))
    (match (& node.operation)
      [(NormalizeOperation.Literal literal)
        (if (normalize-literal-type? literal node.type)
          (normalize-value! state block node.type (& node.source))
          (normalize-value-type-error))]
      [(NormalizeOperation.Read binder)
        (let
          [source : i64
            (try
              (normalize-binder!
                state
                store
                lease
                (typed.TypedBinderId
                  (typed.typed-handle-copy (& binder.handle)))))]
          [type : i64 (array-ref state.body.places source).type.index]
          (unless (= type node.type) (return (normalize-value-type-error)))
          (let
            [dest : i64
              (try (normalize-local! state type false (& node.source)))]
            (try (normalize-transfer! state block source dest (& node.source)))
            (normalize-note-copied-referent!
              state
              source
              dest
              type
              node.expression)
            (when
              (and
                (normalize-let-owner? (normalize-binder-owner (& state) source))
                (not (normalize-copy-type? (& state) type)))
              (try
                (normalize-owner-moved! state block source dest (& node.source))))
            ;; Reading an affine handle whole moves it: the copy leaves
            ;; the binder empty.
            (when
              (and
                (= (normalize-binder-owner (& state) source) 3)
                (normalize-copy-type? (& state) type))
              (normalize-emit-invalidate! state block source (& node.source)))
            (NormalizeValueResult.Ok (NormalizeValue type dest block))))]
      [(NormalizeOperation.EndBrand binder)
        (let
          [target : i64
            (try
              (normalize-binder!
                state
                store
                lease
                (typed.TypedBinderId
                  (typed.typed-handle-copy (& binder.handle)))))]
          (try (normalize-end-brand! state block target (& node.source)))
          (normalize-value! state block node.type (& node.source)))]
      [(NormalizeOperation.ArenaEnd binder cleanup?)
        (let
          [target : i64
            (try
              (normalize-binder!
                state
                store
                lease
                (typed.TypedBinderId
                  (typed.typed-handle-copy (& binder.handle)))))]
          (try
            (normalize-arena-end! state block target cleanup? (& node.source)))
          (normalize-value! state block node.type (& node.source)))]
      [(NormalizeOperation.ThreadUsers binder)
        (let
          [owner : i64
            (try
              (normalize-binder!
                state
                store
                lease
                (typed.TypedBinderId
                  (typed.typed-handle-copy (& binder.handle)))))]
          [marker : i64 (try (normalize-thread-marker! state owner))]
          (normalize-emit-assign! state block marker (& node.source))
          (normalize-value! state block node.type (& node.source)))]
      ;; Exit 9 (destroy), 10 (rewind) or 11 (an `:invalidate` call): the
      ;; owner must be empty here.
      [(NormalizeOperation.RequireUnheld pair-box)
        (let
          [pair : (& pair-box NormalizeBinderPairKind) (& (deref pair-box))]
          [owner : i64
            (try
              (normalize-binder!
                state
                store
                lease
                (typed.TypedBinderId
                  (typed.typed-handle-copy (& pair.checked.handle)))))]
          [arena : i64
            (try
              (normalize-binder!
                state
                store
                lease
                (typed.TypedBinderId
                  (typed.typed-handle-copy (& pair.arena.handle)))))]
          (try
            (normalize-exit-check!
              state
              block
              owner
              owner
              0
              (+ 9 pair.kind)
              (own.OwnershipOperation.RequireEmpty
                (normalize-place-id (& state) owner))
              (& node.source)))
          (set!
            (array-ref state.exit-arenas (- (array-length state.exit-arenas) 1))
            arena)
          (normalize-value! state block node.type (& node.source)))]
      [(NormalizeOperation.RequireReleased pair-box)
        (let
          [pair : (& pair-box NormalizeBinderPair) (& (deref pair-box))]
          [user : i64
            (try
              (normalize-binder!
                state
                store
                lease
                (typed.TypedBinderId
                  (typed.typed-handle-copy (& pair.checked.handle)))))]
          [owner : i64
            (try
              (normalize-binder!
                state
                store
                lease
                (typed.TypedBinderId
                  (typed.typed-handle-copy (& pair.owner.handle)))))]
          (try
            (normalize-release-check! state block user owner (& node.source)))
          (normalize-value! state block node.type (& node.source)))]
      [(NormalizeOperation.Invalidate binder)
        (let
          [target : i64
            (try
              (normalize-binder!
                state
                store
                lease
                (typed.TypedBinderId
                  (typed.typed-handle-copy (& binder.handle)))))]
          (normalize-emit-invalidate! state block target (& node.source))
          (normalize-value! state block node.type (& node.source)))]
      [(NormalizeOperation.Initialize binder)
        (normalize-bind-write!
          state
          store
          lease
          node
          (typed.TypedBinderId (typed.typed-handle-copy (& binder.handle)))
          false
          block
          depth)]
      [(NormalizeOperation.Assign binder)
        (normalize-bind-write!
          state
          store
          lease
          node
          (typed.TypedBinderId (typed.typed-handle-copy (& binder.handle)))
          true
          block
          depth)]
      [(NormalizeOperation.Unary op)
        (normalize-unary! state store lease node op block depth)]
      [(NormalizeOperation.Binary op)
        (normalize-binary! state store lease node op block depth)]
      [(NormalizeOperation.If)
        (normalize-if! state store lease node block depth)]
      [(NormalizeOperation.While)
        (normalize-while! state store lease node block depth)]
      [(NormalizeOperation.Break)
        (normalize-loop-control! state node block state.break-target 2)]
      [(NormalizeOperation.Continue)
        (normalize-loop-control! state node block state.continue-target 3)]
      [(or (NormalizeOperation.Sequence) (NormalizeOperation.ArenaScope))
        (normalize-sequence! state store lease node block depth)]
      [(NormalizeOperation.Return propagates?)
        (normalize-return! state store lease node block depth propagates?)]
      [(NormalizeOperation.Call _ _ _ _ _ _)
        (try (normalize-owner-authority! state store lease node block))
        (normalize-call! state store lease node block depth)]
      [(NormalizeOperation.Primitive _)
        (normalize-operands! state store lease node block depth)]
      [(NormalizeOperation.FormPlace place)
        (normalize-form-place!
          state
          store
          lease
          node
          (typed.TypedPlaceId (typed.typed-handle-copy (& place.handle)))
          block
          depth)]
      [(NormalizeOperation.TakePlace)
        (normalize-take-place! state store lease node block depth)]
      [(NormalizeOperation.AssignPlace)
        (normalize-assign-place! state store lease node block depth)]
      [(NormalizeOperation.ReplacePlace)
        (normalize-replace-place! state store lease node block depth)]
      [(NormalizeOperation.Match borrowed?)
        (normalize-match! state store lease node borrowed? block depth)]
      [(or (NormalizeOperation.Arm) (NormalizeOperation.Pattern _))
        (normalize-value-type-error)]
      [(NormalizeOperation.Borrow mutable?)
        (normalize-borrow! state store lease node mutable? block depth)])))

;; --- Match ------------------------------------------------------------------
;; One arm's pattern is scanned once in the testing block: every refutable
;; node (a variant or literal test) reads its position, and each binder is
;; recorded with the position it takes (-1 in a borrowed match). The arm
;; branches on an opaque test result; its block then performs the bindings.
(define (normalize-pattern!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]
  [borrowed? : bool]
  [scrutinee : i64]
  [block : i64]
  [depth : i64]) : NormalizeInt
  (unless (< depth state.limits.depth) (return (normalize-int-resource)))
  (normalize-pattern-node!
    state
    store
    lease
    (try (normalize-node! state store lease id))
    borrowed?
    scrutinee
    block
    depth))

;; A pattern node already read (`normalize-node!` reads each node once).
(define (normalize-pattern-node!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : NormalizeNode]
  [borrowed? : bool]
  [scrutinee : i64]
  [block : i64]
  [depth : i64]) : NormalizeInt
  (let
    [position : i64 -1]
    [box : i64 -1]
    [refutable : i64 0]
    [index : i64
      (if borrowed?
        0
        1)]
    (unless
      borrowed?
      (let
        [formed : NormalizeValue
          (begin
            (when
              (= (array-length node.children) 0)
              (return
                (normalize-int-structural
                  "ownership normalization: pattern without a position")))
            (try
              (normalize-walk-child! state store lease (& node) 0 block depth)))]
        ;; Owned box contents kept whole are reached through the whole box
        ;; (a boxed route): a binding there reads the box for a Copy value
        ;; and consumes it for a move-only one. A part with a place of its
        ;; own is bound as a tuple's part is (#9292).
        (when
          (or
            (>= state.formed-loan 0)
            (and state.formed-indexed (< state.formed-box 0)))
          (return
            (normalize-int-unsupported
              "ownership normalization: match on a place behind a reference or at an array element")))
        (when state.formed-indexed (set! box state.formed-box))
        (set! position formed.place)))
    (match (& node.operation)
      [(NormalizeOperation.Pattern kind)
        (match kind
          [(NormalizePattern.Test shell?)
            (set! refutable 1)
            (try (normalize-note-shell! state shell? borrowed? position))
            (normalize-emit-read!
              state
              block
              (if borrowed?
                scrutinee
                position)
              (& node.source))]
          [(NormalizePattern.Bind binder)
            (try (normalize-charge! state 1 1 0))
            (let
              [at : i64 state.pattern-count]
              (normalize-reserve! state.pattern-binders at typed.TypedBinderId)
              (normalize-reserve-i64! state.pattern-positions at)
              (normalize-reserve-i64! state.pattern-boxes at)
              (normalize-reserve-i64! state.pattern-sources at)
              (set!
                (array-ref state.pattern-binders at)
                (typed.TypedBinderId
                  (typed.typed-handle-copy (& binder.handle))))
              (set! (array-ref state.pattern-positions at) position)
              (set! (array-ref state.pattern-boxes at) box)
              (set!
                (array-ref state.pattern-sources at)
                (if borrowed?
                  scrutinee
                  -1))
              (set! state.pattern-count (+ at 1)))]
          ;; The length test reads the reference.
          [(NormalizePattern.Slice)
            (set! refutable 1)
            (normalize-emit-read!
              state
              block
              (if borrowed?
                scrutinee
                position)
              (& node.source))]
          [(NormalizePattern.Alternatives)
            (return
              (normalize-int-structural
                "ownership normalization: binding or-pattern below an arm's top"))]
          [(NormalizePattern.Wildcard shell?)
            (try (normalize-note-shell! state shell? borrowed? position))]
          [_ unit])]
      [_
        (return
          (normalize-int-structural
            "ownership normalization: arm pattern is not a pattern"))])
    (let
      ;; A slice pattern's elements are reached through its reference:
      ;; they have no positions and derive from that reference.
      [slice? : bool
        (match (& node.operation)
          [(NormalizeOperation.Pattern (NormalizePattern.Slice)) true]
          [_ false])]
      (while (< index (array-length node.children))
        (when
          (=
            (try
              (normalize-pattern!
                state
                store
                lease
                (normalize-child-id (& node) index)
                (or borrowed? slice?)
                (if (and slice? (not borrowed?))
                  position
                  scrutinee)
                block
                (+ depth 1)))
            1)
          (set! refutable 1))
        (set! index (+ index 1))))
    (try (normalize-retain-node! state node -1))
    (NormalizeInt.Ok refutable)))

(define (normalize-arm? [node : (& node NormalizeNode)]) : bool
  (and
    (match (& node.operation)
      [(NormalizeOperation.Arm) true]
      [_ false])
    (= (array-length node.children) 2)))

;; Whether pattern binder `index` (counted from `first`) takes a move-only
;; part of the contents of owned box `box`.
(define (normalize-boxed-move?
  [state : (& state NormalizeState)]
  [places : (& places (__tl_dyn-array i64))]
  [first : i64]
  [index : i64]
  [box : i64]) : bool
  (and
    (= (array-ref state.pattern-boxes index) box)
    (not
      (normalize-copy-type?
        state
        (array-ref state.body.places (array-ref places (- index first))).type.index))))

;; Whether a pattern binder from `first` on takes a move-only part of the
;; contents of owned box `box`.
(define (normalize-boxed-moves?
  [state : (& state NormalizeState)]
  [places : (& places (__tl_dyn-array i64))]
  [first : i64]
  [box : i64]) : bool
  (let
    [index : i64 first]
    [found : bool false]
    (while (and (not found) (< index state.pattern-count))
      (when
        (normalize-boxed-move? state places first index box)
        (set! found true))
      (set! index (+ index 1)))
    found))

;; Whether `index` is the first pattern binder from `first` on in the contents
;; of owned box `box`.
(define (normalize-boxed-first?
  [state : (& state NormalizeState)]
  [first : i64]
  [index : i64]
  [box : i64]) : bool
  (let
    [cursor : i64 first]
    [found : i64 -1]
    (while (and (< found 0) (< cursor index))
      (when (= (array-ref state.pattern-boxes cursor) box) (set! found cursor))
      (set! cursor (+ cursor 1)))
    (< found 0)))

;; The pattern moves the move-only parts its binders take out of the contents
;; of owned box `box`, consuming the box once: each part's referents are
;; written as its move takes them (`normalize-consume-box!`).
(define (normalize-consume-box-parts!
  [state : (&mut state NormalizeState)]
  [places : (& places (__tl_dyn-array i64))]
  [first : i64]
  [box : i64]
  [block : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [index : i64 first]
    [last : i64 -1]
    (while (< index state.pattern-count)
      (when
        (normalize-boxed-move? (& state) places first index box)
        (unless
          (< last 0)
          (try
            (normalize-access-referents!
              state
              block
              (array-ref state.pattern-positions last)
              true
              source)))
        (set! last index))
      (set! index (+ index 1)))
    (normalize-consume-box!
      state
      block
      (array-ref state.pattern-positions last)
      box
      source)))

(define (normalize-shared-reference-ast-type? [ty : (& ty ast.AstType)]) : bool
  (match ty
    [(ast.AstType.Ref _ _) true]
    [(ast.AstType.Region _ inner)
      (let
        [inner-ty : ast.AstType (ast.ty-node-get inner)]
        (normalize-shared-reference-ast-type? (& inner-ty)))]
    [_ false]))

;; Whether typed type record `type` is a `&`, under any region tags.
(define (normalize-shared-reference-type!
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [type : i64]) : NormalizeBool
  (if (< type 0)
    (NormalizeBool.Ok false)
    (match (typed.typed-type-value-at! store lease type)
      [(typed.TypedTypeValueResult.Ok value)
        (NormalizeBool.Ok (normalize-shared-reference-ast-type? (& value)))]
      [(typed.TypedTypeValueResult.Err error) (normalize-bool-typed error)])))

;; A binder of a borrowed match whose scrutinee is a fresh view
;; (`normalize-borrow!`) views a part of it, reached through that view's loan
;; (`normalize-opaque-referent-of!`). A `&` bound by value from that part is
;; not a view, even under a region tag: its referent is outside the viewed
;; place, so a write through it stops at that reference, however mutable the
;; path to it was. A `&mut` keeps the route, since its own authority depends on
;; the path it was read through.
(define (normalize-note-view-binder!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [scrutinee : i64]
  [binder : i64]) : NormalizeUnit
  (let
    [view : i64 (normalize-direct-origin (& state) scrutinee)]
    (when
      (and
        (normalize-view-loan? (& state) view)
        (or
          (not (= (normalize-reference-kind (& state) binder) 1))
          (not
            (try
              (normalize-shared-reference-type!
                store
                lease
                (array-ref state.place-typed binder))))))
      (normalize-push! state.opaque-route-loans (- -2 binder))
      (normalize-push! state.opaque-route-parents view))
    (NormalizeUnit.Ok unit)))

;; The arm's bindings, in pattern order from `first`: a by-value binder takes
;; its position (a copy, or a move that leaves the position empty); a borrowed
;; binder is a reference derived from the scrutinee reference.
(define (normalize-pattern-bindings!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [first : i64]
  [block : i64]
  ;; False for a binding or-pattern's later candidates: the first declared
  ;; the binders, and each candidate initializes them on its own path.
  [declare? : bool]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [index : i64 first]
    ;; Every binder's place, registered before any is bound.
    [places : (__tl_dyn-array i64)
      (let
        [out : (__tl_dyn-array i64)
          (__tl_make-array i64 (- state.pattern-count first))]
        [cursor : i64 first]
        (while (< cursor state.pattern-count)
          (set!
            (array-ref out (- cursor first))
            (try
              (normalize-binder!
                state
                store
                lease
                (typed.TypedBinderId
                  (typed.typed-handle-copy
                    (& (array-ref state.pattern-binders cursor).handle))))))
          (set! cursor (+ cursor 1)))
        out)]
    (while (< index state.pattern-count)
      (let
        [position : i64 (array-ref state.pattern-positions index)]
        [place : i64 (array-ref places (- index first))]
        [source-place : i64 (array-ref state.pattern-sources index)]
        ;; The owner kind of a `let` owner this binder takes whole, else -1.
        [whole : i64
          (let
            [kind : i64
              (if (>= position 0)
                (normalize-binder-owner (& state) position)
                0)]
            (if (and
              (normalize-let-owner? kind)
              (< (array-ref state.pattern-boxes index) 0)
              (not
                (normalize-copy-type?
                  (& state)
                  (array-ref state.body.places place).type.index)))
              kind
              -1))]
        [view-alias? : bool
          (and
            (< position 0)
            (>= source-place 0)
            (let
              [direct : i64 (normalize-direct-origin (& state) source-place)]
              [loan : i64
                (if (>= direct 0)
                  direct
                  (normalize-local-referent-loan (& state) source-place))]
              (and (>= loan 0) (normalize-view-loan? (& state) loan))))]
        ;; A binder that takes a `let` owner whole owns its value from here,
        ;; as a `let` binding of it does.
        (when
          (>= whole 0)
          (set!
            (array-ref
              state.binders
              (- (normalize-binder-of (& state) place) 1)).owner
            whole))
        (when
          declare?
          (try (normalize-initializer! state place))
          (try
            (normalize-scope-bind!
              state
              store
              lease
              block
              place
              view-alias?
              source)))
        ;; At owned box contents: when a binder takes a move-only part,
        ;; the pattern moves the parts out of the box, consuming it once
        ;; and handing each binder its part; otherwise each binder reads
        ;; its Copy part. Then initialize.
        (if (and (>= position 0) (>= (array-ref state.pattern-boxes index) 0))
          (let
            [box : i64 (array-ref state.pattern-boxes index)]
            (cond
              [(not (normalize-boxed-moves? (& state) (& places) first box))
                (normalize-emit-read! state block position source)]
              [(normalize-boxed-first? (& state) first index box)
                (try
                  (normalize-consume-box-parts!
                    state
                    (& places)
                    first
                    box
                    block
                    source))]
              [else unit])
            (normalize-emit-assign! state block place source)
            ;; The binder takes the loans the box contents hold, as a part
            ;; moved out of the box does.
            (try (normalize-note-flow! state position place)))
          (if (< position 0)
            (begin
              (normalize-emit-assign! state block place source)
              (try
                (normalize-note-view-binder!
                  state
                  store
                  lease
                  source-place
                  place))
              (let
                [edge : i64 state.flow-count]
                (try (normalize-note-flow! state source-place place))
                (when
                  (and view-alias? (> state.flow-count edge))
                  (when
                    (>= edge (array-length state.pattern-view-flows))
                    (normalize-extend!
                      state.pattern-view-flows
                      (+ 8 (* 2 edge))
                      false
                      bool))
                  (set! (array-ref state.pattern-view-flows edge) true))))
            (begin
              (try (normalize-transfer! state block position place source))
              ;; It moves the owner out, as a `let` initializer naming it
              ;; does.
              (when
                (>= whole 0)
                (try (normalize-owner-moved! state block position place source))))))
        ;; A binder that takes a value carrying a cleanup obligation owns it
        ;; in the arm, as a `let` owner does (SPEC 4.7.1); a later candidate
        ;; of a binding or-pattern sets the first's marker on its own path.
        (when
          (normalize-let-owner? (normalize-binder-owner (& state) place))
          (if declare?
            (try
              (normalize-owner-bind!
                state
                block
                place
                (normalize-binder-owner (& state) place)
                source))
            (let
              [marker : i64 (normalize-owner-marker (& state) place)]
              (when
                (>= marker 0)
                (normalize-emit-assign! state block marker source)))))
        (set! index (+ index 1))))
    (NormalizeUnit.Ok unit)))

;; Where an arm's body starts and where the next arm tests.
(defstruct NormalizeArmEntry
  (block i64)
  ;; -1 after an irrefutable arm.
  (next i64))

(defenum NormalizeArmEntryResult
  (Ok NormalizeArmEntry)
  (Err (Box OwnershipNormalizeFailure)))

;; `NormalizeArmEntryResult` failures (see `normalize-body-unsupported`).
(define (normalize-arm-entry-structural [message : String]) : NormalizeArmEntryResult
  (NormalizeArmEntryResult.Err
    (box (OwnershipNormalizeFailure.Structural message))))

;; An arm's pattern test and bindings, from `active`. A binding or-pattern
;; tests its candidates in turn: each binds the arm's binders from its own
;; positions in a block of its own, and all of them join where the body
;; starts.
(define (normalize-arm-entry!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]
  [borrowed? : bool]
  [scrutinee : i64]
  [active : i64]
  [first : i64]
  [depth : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeArmEntryResult
  (set! state.arm-shell -1)
  (let
    [node : NormalizeNode (try (normalize-node! state store lease id))]
    [alternatives? : bool
      (match (& node.operation)
        [(NormalizeOperation.Pattern (NormalizePattern.Alternatives)) true]
        [_ false])]
    (if alternatives?
      (let
        [body : i64 (try (normalize-block! state source))]
        [test-block : i64 active]
        ;; By value, child 0 forms the arm's position, which each candidate
        ;; forms again for itself.
        [candidate : i64
          (if borrowed?
            0
            (begin
              (try
                (normalize-walk-child!
                  state
                  store
                  lease
                  (& node)
                  0
                  active
                  depth))
              1))]
        (while (< candidate (array-length node.children))
          (let
            [mark : i64 state.pattern-count]
            [step : NormalizeArmEntry
              (try
                (normalize-arm-candidate!
                  state
                  store
                  lease
                  (normalize-child-id (& node) candidate)
                  borrowed?
                  scrutinee
                  test-block
                  mark
                  (=
                    candidate
                    (if borrowed?
                      0
                      1))
                  depth
                  source))]
            ;; A later candidate after one that matches everything is
            ;; unreachable (typing rejects it).
            (when
              (and
                (< step.next 0)
                (< (+ candidate 1) (array-length node.children)))
              (return
                (normalize-arm-entry-structural
                  "ownership normalization: unreachable or-pattern candidate")))
            (try
              (normalize-terminate!
                state
                step.block
                (own.OwnershipTerminator.Goto
                  (normalize-block-id (& state) body))))
            (set! test-block step.next)
            (set! candidate (+ candidate 1))))
        (try (normalize-retain-node! state node -1))
        (NormalizeArmEntryResult.Ok (NormalizeArmEntry body test-block)))
      (match (normalize-arm-test!
        state
        (try
          (normalize-pattern-node!
            state
            store
            lease
            node
            borrowed?
            scrutinee
            active
            depth))
        active
        source)
        [(NormalizeArmEntryResult.Err failure)
          (NormalizeArmEntryResult.Err failure)]
        [(NormalizeArmEntryResult.Ok entry)
          (try
            (normalize-pattern-bindings!
              state
              store
              lease
              first
              entry.block
              true
              source))
          (try (normalize-shell-taken! state entry.block source))
          (NormalizeArmEntryResult.Ok entry)]))))

;; The arm's top pattern at `position` takes its owner's shell over: the
;; first noted, the top one, is the arm's.
(define (normalize-note-shell!
  [state : (&mut state NormalizeState)]
  [shell? : bool]
  [borrowed? : bool]
  [position : i64]) : NormalizeUnit
  (when
    (and shell? (not borrowed?) (< state.arm-shell 0))
    (set! state.arm-shell position))
  (NormalizeUnit.Ok unit))

;; An arm that takes its enum owner's shell over (`typed.TypedPattern.Variant`)
;; leaves the owner empty once its binders hold the payloads that carried
;; cleanup, so no exit finds it undischarged: a whole `let` owner's place and
;; marker, or a part of an owner discharged part by part.
(define (normalize-shell-taken!
  [state : (&mut state NormalizeState)]
  [block : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeUnit
  (let
    [place : i64 state.arm-shell]
    [whole? : bool
      (and (>= place 0) (= (normalize-binder-owner (& state) place) 1))]
    [marker : i64
      (if whole?
        (normalize-owner-marker (& state) place)
        -1)]
    (set! state.arm-shell -1)
    (cond
      [(and whole? (< marker 0)) (NormalizeUnit.Ok unit)]
      [(or
        whole?
        (and
          (>= place 0)
          (=
            (normalize-binder-owner
              (& state)
              (normalize-place-root (& state) place))
            10)))
        (when
          (>= marker 0)
          (normalize-emit-invalidate! state block marker source))
        (normalize-emit!
          state
          block
          (own.OwnershipOperation.Invalidate
            (normalize-place-id (& state) place))
          source)]
      [else (NormalizeUnit.Ok unit)])))

;; One candidate of a binding or-pattern: its test from `active`, then its
;; bindings in the block it matches into.
(define (normalize-arm-candidate!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]
  [borrowed? : bool]
  [scrutinee : i64]
  [active : i64]
  [first : i64]
  [declare? : bool]
  [depth : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeArmEntryResult
  (match (normalize-arm-test!
    state
    (try
      (normalize-pattern!
        state
        store
        lease
        id
        borrowed?
        scrutinee
        active
        (+ depth 1)))
    active
    source)
    [(NormalizeArmEntryResult.Err failure)
      (NormalizeArmEntryResult.Err failure)]
    [(NormalizeArmEntryResult.Ok entry)
      (try
        (normalize-pattern-bindings!
          state
          store
          lease
          first
          entry.block
          declare?
          source))
      (try (normalize-shell-taken! state entry.block source))
      (NormalizeArmEntryResult.Ok entry)]))

;; A refutable pattern (1) branches from `active` on its test into a block of
;; its own, else into the next test's; an irrefutable one stays in `active`.
(define (normalize-arm-test!
  [state : (&mut state NormalizeState)]
  [refutable : i64]
  [active : i64]
  [source : (& source own.OwnershipSource)]) : NormalizeArmEntryResult
  (if (= refutable 1)
    (let
      [matched : i64 (try (normalize-block! state source))]
      [next : i64 (try (normalize-block! state source))]
      [test : NormalizeValue (try (normalize-value! state active 1 source))]
      (try
        (normalize-terminate!
          state
          active
          (own.OwnershipTerminator.Branch
            (normalize-place-id (& state) test.place)
            (normalize-block-id (& state) matched)
            (normalize-block-id (& state) next))))
      (NormalizeArmEntryResult.Ok (NormalizeArmEntry matched next)))
    (NormalizeArmEntryResult.Ok (NormalizeArmEntry active -1))))

;; --- Reassigned reference bindings (location-sensitive origins, #8449) -----
;;
;; Origins are solved per place, so a reference binding assigned twice holds
;; both values' loans everywhere. A read of the binding (a copy or move out of
;; it, or a recorded use) holds only the loans of the definitions reaching it:
;; each read's flow edge, and each use, is redirected to the value places of
;; its reaching definitions (copies or moves into the whole binding), found by
;; a reaching-definitions pass over the blocks. A binding with an origin noted
;; on it directly, with any incoming flow edge besides the one each such
;; definition records (a store through a reference to it, a field write), or
;; borrowed anywhere (a call may store through the borrow, which relates only
;; regions), keeps its per-place origin (conservative); so does any read not
;; matched to an instruction. A redirected read keeps its own place, so a
;; field read still relates the field's lifetimes (`normalize-note-redirect!`).
;; The number of successors of block `block`.
(define (normalize-block-successor-count
  [state : (& state NormalizeState)]
  [block : i64]) : i64
  (match (& (array-ref state.body.blocks block).terminator)
    [(own.OwnershipTerminator.Goto _) 1]
    [(own.OwnershipTerminator.Branch _ _ _) 2]
    [_ 0]))

;; Successor `at` of block `block`.
(define (normalize-block-successor
  [state : (& state NormalizeState)]
  [block : i64]
  [at : i64]) : i64
  (match (& (array-ref state.body.blocks block).terminator)
    [(own.OwnershipTerminator.Goto target) target.index]
    [(own.OwnershipTerminator.Branch _ yes no)
      (if (= at 0)
        yes.index
        no.index)]
    [_ -1]))

;; The root place an operation copies or moves into as a whole (the
;; destination is a root), or -1; `source` receives the source's root.
(define (normalize-whole-transfer-target
  [state : (& state NormalizeState)]
  [operation : (& operation own.OwnershipOperation)]
  [source : (&mut source i64)]) : i64
  (match operation
    [(or (own.OwnershipOperation.Copy from to)
         (own.OwnershipOperation.Move from to))
      (if (<
        (own.ownership-parent (& (array-ref state.body.places to.index)))
        0)
        (begin
          (set! (deref source) (normalize-place-root state from.index))
          to.index)
        -1)]
    [_ -1]))

;; The root place an operation reads by copy or move, or -1; `target`
;; receives the destination's root.
(define (normalize-transfer-source
  [body : (& body own.OwnershipBody)]
  [operation : (& operation own.OwnershipOperation)]
  [target : (&mut target i64)]) : i64
  (match operation
    [(or (own.OwnershipOperation.Copy from to)
         (own.OwnershipOperation.Move from to))
      (set! (deref target) (own.ownership-place-root body to.index))
      (own.ownership-place-root body from.index)]
    [_ -1]))

;; Copy/move coordinates, grouped by (source root, target root). Heads and
;; links are one-based; reverse construction preserves block/instruction order.
;; The solver bounds places to 2^24, so the pair identity fits in i64.
;; Splitting changes flow edges, never instructions or place parents.
(defstruct NormalizeTransfers
  (heads normalize_transfer_map.Map)
  (blocks (__tl_dyn-array i64))
  (indices (__tl_dyn-array i64))
  (next (__tl_dyn-array i64)))

;; Bijective 64-bit finalizer: odd multiplies and logical xor-shifts preserve
;; full pair equality while spreading source bits into the map's low buckets.
(define (normalize-transfer-key [source : i64] [target : i64] [places : i64]) : i64
  (let
    [key : u64 (cast (+ (* source places) target) : u64)]
    (set!
      key
      (*
        (bit-xor key (shr key (cast 30 : u64)))
        (cast 0xbf58476d1ce4e5b9 : u64)))
    (set!
      key
      (*
        (bit-xor key (shr key (cast 27 : u64)))
        (cast 0x94d049bb133111eb : u64)))
    (cast (bit-xor key (shr key (cast 31 : u64))) : i64)))

(define (normalize-transfer-index
  [body : (& body own.OwnershipBody)]
  [instruction-counts : (& instruction-counts (__tl_dyn-array i64))]) : NormalizeTransfers
  (let
    [blocks : i64 (array-length body.blocks)]
    [places : i64 (array-length body.places)]
    [total : i64 0]
    [block : i64 0]
    (while (< block blocks)
      (set! total (+ total (array-ref instruction-counts block)))
      (set! block (+ block 1)))
    (let
      [out : NormalizeTransfers
        (NormalizeTransfers
          (normalize_transfer_map.new)
          (__tl_make-array i64 total)
          (__tl_make-array i64 total)
          (__tl_make-array i64 total))]
      [row : i64 0]
      (while (> block 0)
        (set! block (- block 1))
        (let
          [index : i64 (array-ref instruction-counts block)]
          (while (> index 0)
            (set! index (- index 1))
            (let
              [target : i64 -1]
              [source : i64
                (normalize-transfer-source
                  body
                  (&
                    (array-ref (array-ref body.blocks block).instructions index).operation)
                  (&mut target))]
              (when
                (>= source 0)
                (let
                  [key : i64 (normalize-transfer-key source target places)]
                  (set! (array-ref out.blocks row) block)
                  (set! (array-ref out.indices row) index)
                  (set!
                    (array-ref out.next row)
                    (normalize_transfer_map.get-value-or (& out.heads) key 0))
                  (normalize_transfer_map.insert-ref!
                    (&mut out.heads)
                    key
                    (+ row 1))
                  (set! row (+ row 1))))))))
      out)))

;; `keep` names the places to split (the lender lane's); empty splits all.
(define (normalize-split-reassigned!
  [state : (&mut state NormalizeState)]
  [keep : (& keep (__tl_dyn-array bool))]
  [alt-start : (&mut alt-start (__tl_dyn-array i64))]
  [alt-count : (&mut alt-count (__tl_dyn-array i64))]
  [alt-places : (&mut alt-places (__tl_dyn-array i64))]) : NormalizeUnit
  (let
    [blocks : i64 (array-length state.body.blocks)]
    [places : i64 (array-length state.body.places)]
    ;; Definitions: (place, block, index, value) in block order.
    [def-place : (__tl_dyn-array i64) (normalize-no-i64s)]
    [def-block : (__tl_dyn-array i64) (normalize-no-i64s)]
    [def-index : (__tl_dyn-array i64) (normalize-no-i64s)]
    [def-value : (__tl_dyn-array i64) (normalize-no-i64s)]
    [def-total : (__tl_dyn-array i64) (__tl_make-array i64 places)]
    [flow-total : (__tl_dyn-array i64) (__tl_make-array i64 places)]
    [opaque : (__tl_dyn-array bool) (__tl_make-array bool places)]
    [block : i64 0]
    (try (normalize-charge! state 0 (* 3 places) 0))
    (let
      [at : i64 0]
      (while (< at places)
        (set! (array-ref def-total at) 0)
        (set! (array-ref flow-total at) 0)
        (set! (array-ref opaque at) false)
        (set! at (+ at 1))))
    ;; Every flow edge into a place; a whole definition accounts for one. A
    ;; borrowed place may also be written through the borrow (a call storing
    ;; through its `&mut` argument relates only regions, no flow), so it is
    ;; never split.
    (let
      [at : i64 0]
      (try (normalize-charge! state 0 (array-length state.flow-to) 0))
      (while (< at (array-length state.flow-to))
        (let
          [to : i64 (array-ref state.flow-to at)]
          [from : i64 (array-ref state.flow-from at)]
          (when
            (and (>= to 0) (< to places))
            (set! (array-ref flow-total to) (+ (array-ref flow-total to) 1)))
          (when
            (and (array-ref state.flow-contents at) (>= from 0) (< from places))
            (set! (array-ref opaque from) true)))
        (set! at (+ at 1))))
    ;; Origins noted on a place directly are not definitions it can split.
    (let
      [at : i64 0]
      (while (< at (array-length state.origin-places))
        (set! (array-ref opaque (array-ref state.origin-places at)) true)
        (set! at (+ at 1))))
    (while (< block blocks)
      (let
        [instructions : i64 (array-ref state.instruction-counts block)]
        [index : i64 0]
        (try (normalize-charge! state 0 instructions 0))
        (while (< index instructions)
          (let
            [operation : (& state own.OwnershipOperation)
              (&
                (array-ref
                  (array-ref state.body.blocks block).instructions
                  index).operation)]
            [value : i64 -1]
            [target : i64
              (normalize-whole-transfer-target (& state) operation (&mut value))]
            (when
              (and
                (>= target 0)
                (!= (normalize-reference-kind (& state) target) 0))
              (__tl_array-push! def-place target)
              (__tl_array-push! def-block block)
              (__tl_array-push! def-index index)
              (__tl_array-push! def-value value)
              (set!
                (array-ref def-total target)
                (+ (array-ref def-total target) 1))))
          (set! index (+ index 1))))
      (set! block (+ block 1)))
    (let
      [place : i64 0]
      ;; Avoid an index (and predecessors) when no place has two definitions.
      (while (and (< place places) (< (array-ref def-total place) 2))
        (set! place (+ place 1)))
      (when (= place places) (return (NormalizeUnit.Ok unit)))
      (let
        [transfers : NormalizeTransfers
          (normalize-transfer-index (& state.body) (& state.instruction-counts))]
        (while (< place places)
          (when
            (and
              (>= (array-ref def-total place) 2)
              (or (= (array-length keep) 0) (array-ref keep place))
              (not (array-ref opaque place))
              ;; Some other operation writes it too.
              (= (array-ref flow-total place) (array-ref def-total place)))
            (try
              (normalize-split-place!
                state
                place
                (& transfers)
                (& def-place)
                (& def-block)
                (& def-index)
                (& def-value)
                alt-start
                alt-count
                alt-places)))
          (set! place (+ place 1)))))
    (NormalizeUnit.Ok unit)))

;; Predecessors of every block, flat: block `b`'s are `list` entries
;; `start[b]` up to `start[b + 1]`. No array holds arrays, so building it
;; allocates nothing per block.
(defstruct NormalizePredecessors
  (start (__tl_dyn-array i64))
  (list (__tl_dyn-array i64)))

(define (normalize-block-predecessors [state : (& state NormalizeState)]) : NormalizePredecessors
  (let
    [blocks : i64 (array-length state.body.blocks)]
    [start : (__tl_dyn-array i64) (__tl_make-array i64 (+ blocks 1))]
    [filled : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
    [block : i64 0]
    ;; Count block `next`'s predecessors in `start[next + 1]`, then sum.
    (while (< block blocks)
      (let
        [at : i64 0]
        (while (< at (normalize-block-successor-count state block))
          (let
            [next : i64 (normalize-block-successor state block at)]
            (when
              (and (>= next 0) (< next blocks))
              (set!
                (array-ref start (+ next 1))
                (+ (array-ref start (+ next 1)) 1))))
          (set! at (+ at 1))))
      (set! block (+ block 1)))
    (set! block 0)
    (while (< block blocks)
      (set!
        (array-ref start (+ block 1))
        (+ (array-ref start (+ block 1)) (array-ref start block)))
      (set! block (+ block 1)))
    (let
      [list : (__tl_dyn-array i64)
        (__tl_make-array i64 (array-ref start blocks))]
      (set! block 0)
      (while (< block blocks)
        (let
          [at : i64 0]
          (while (< at (normalize-block-successor-count state block))
            (let
              [next : i64 (normalize-block-successor state block at)]
              (when
                (and (>= next 0) (< next blocks))
                (set!
                  (array-ref
                    list
                    (+ (array-ref start next) (array-ref filled next)))
                  block)
                (set! (array-ref filled next) (+ (array-ref filled next) 1))))
            (set! at (+ at 1))))
        (set! block (+ block 1)))
      (NormalizePredecessors start list))))

;; Redirect the reads and uses of reassigned binding `place` to its reaching
;; definitions' values.
(define (normalize-split-place!
  [state : (&mut state NormalizeState)]
  [place : i64]
  [transfers : (& transfers NormalizeTransfers)]
  [def-place : (& def-place (__tl_dyn-array i64))]
  [def-block : (& def-block (__tl_dyn-array i64))]
  [def-index : (& def-index (__tl_dyn-array i64))]
  [def-value : (& def-value (__tl_dyn-array i64))]
  [alt-start : (&mut alt-start (__tl_dyn-array i64))]
  [alt-count : (&mut alt-count (__tl_dyn-array i64))]
  [alt-places : (&mut alt-places (__tl_dyn-array i64))]) : NormalizeUnit
  (let
    [blocks : i64 (array-length state.body.blocks)]
    ;; This place's definitions, as indices into the def arrays.
    [defs : (__tl_dyn-array i64) (normalize-no-i64s)]
    [at : i64 0]
    (while (< at (array-length def-place))
      (when (= (array-ref def-place at) place) (normalize-push! defs at))
      (set! at (+ at 1)))
    (let
      [count : i64 (array-length defs)]
      [entry : (__tl_dyn-array bool) (__tl_make-array bool (* blocks count))]
      [last : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
      [block : i64 0]
      (try (normalize-charge! state 0 (* 2 blocks count) 0))
      ;; The last definition in each block (gen), or -1.
      (while (< block blocks)
        (set! (array-ref last block) -1)
        (set! block (+ block 1)))
      (set! at 0)
      (while (< at count)
        (set! (array-ref last (array-ref def-block (array-ref defs at))) at)
        (set! at (+ at 1)))
      (try
        (normalize-reaching-entries!
          (& state.body)
          (& last)
          count
          (&mut entry)
          (&mut state.work)
          state.limits.work))
      ;; Reads: a copy or move out of the place.
      (let
        [edge : i64 0]
        [edges : i64 (array-length state.flow-from)]
        (while (< edge edges)
          (when
            (and
              (= (array-ref state.flow-from edge) place)
              (not (array-ref state.flow-outlives edge))
              (not (array-ref state.flow-contents edge)))
            (let
              [to : i64 (array-ref state.flow-to edge)]
              [matched : bool false]
              ;; A read no definition reaches (a value bound without one)
              ;; keeps the binding's own origin.
              [unreached : bool false]
              ;; Redirects can append edges rooted in a later split place.
              ;; Query the current pair, including those appended edges; the
              ;; indexed instruction coordinates remain unchanged throughout.
              [read : i64
                (normalize_transfer_map.get-value-or
                  (& transfers.heads)
                  (normalize-transfer-key
                    place
                    to
                    (array-length state.body.places))
                  0)]
              (while (> read 0)
                (let
                  [b : i64 (array-ref transfers.blocks (- read 1))]
                  [i : i64 (array-ref transfers.indices (- read 1))]
                  [reaching : (__tl_dyn-array i64)
                    (normalize-reaching-at
                      (& entry)
                      count
                      (& defs)
                      def-block
                      def-index
                      b
                      i)]
                  [r : i64 0]
                  (set! matched true)
                  (when (= (array-length reaching) 0) (set! unreached true))
                  (while (< r (array-length reaching))
                    (try
                      (normalize-note-redirect!
                        state
                        (array-ref state.flow-from-place edge)
                        (array-ref
                          def-value
                          (array-ref defs (array-ref reaching r)))
                        (array-ref state.flow-to-place edge)))
                    (set! r (+ r 1))))
                (set! read (array-ref transfers.next (- read 1))))
              (when
                (and matched (not unreached))
                (set! (array-ref state.flow-from edge) -1))))
          (set! edge (+ edge 1))))
      ;; Uses: the loans of the definitions reaching each.
      (let
        [use : i64 0]
        (while (< use (array-length state.use-places))
          (when
            (= (array-ref state.use-places use) place)
            (let
              [reaching : (__tl_dyn-array i64)
                (normalize-reaching-at
                  (& entry)
                  count
                  (& defs)
                  def-block
                  def-index
                  (array-ref state.use-blocks use)
                  (array-ref state.use-indices use))]
              [r : i64 0]
              (when
                (> (array-length reaching) 0)
                (set! (array-ref alt-start use) (array-length alt-places))
                (set! (array-ref alt-count use) (array-length reaching))
                (while (< r (array-length reaching))
                  (normalize-push-i64!
                    (&mut alt-places)
                    (array-ref
                      def-value
                      (array-ref defs (array-ref reaching r))))
                  (set! r (+ r 1))))))
          (set! use (+ use 1))))
      (NormalizeUnit.Ok unit))))

;; A block's last definition generates its own exit even when disconnected
;; from the body entry. Propagate that definition until a block kills it,
;; recording the killed definition at that block's entry too. Each entry bit
;; is also a visited bit: a (block, definition) pair is queued at most once.
;; Thus reverse block order and cycles need no repeated whole-CFG scans.
(define (normalize-reaching-entries!
  [body : (& body own.OwnershipBody)]
  [last : (& last (__tl_dyn-array i64))]
  [count : i64]
  [entry : (&mut entry (__tl_dyn-array bool))]
  [work : (&mut work i64)]
  [limit : i64]) : NormalizeUnit
  (let
    [blocks : i64 (array-length body.blocks)]
    [pending : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
    [generator : i64 0]
    (while (< generator blocks)
      (let
        [definition : i64 (array-ref last generator)]
        (when
          (>= definition 0)
          (let
            [size : i64 1]
            (set! (array-ref pending 0) generator)
            (while (> size 0)
              (when
                (>= (deref work) limit)
                (return
                  (NormalizeUnit.Err (box OwnershipNormalizeFailure.Resource))))
              (set! (deref work) (+ (deref work) 1))
              (set! size (- size 1))
              (let
                [block : i64 (array-ref pending size)]
                [edge : i64 0]
                (while (< edge 2)
                  (let
                    [next : i64
                      (own.ownership-successor
                        (& (array-ref body.blocks block).terminator)
                        edge)]
                    (when
                      (and (>= next 0) (< next blocks))
                      (let
                        [cell : i64 (+ (* next count) definition)]
                        (unless
                          (array-ref entry cell)
                          (set! (array-ref entry cell) true)
                          (when
                            (< (array-ref last next) 0)
                            (set! (array-ref pending size) next)
                            (set! size (+ size 1))))))
                    (set! edge (+ edge 1)))))))))
      (set! generator (+ generator 1)))
    (NormalizeUnit.Ok unit)))

;; The definitions (indices into `defs`) reaching position `index` of `block`:
;; the last one before it in the block, else those reaching the block entry.
(define (normalize-reaching-at
  [entry : (& entry (__tl_dyn-array bool))]
  [count : i64]
  [defs : (& defs (__tl_dyn-array i64))]
  [def-block : (& def-block (__tl_dyn-array i64))]
  [def-index : (& def-index (__tl_dyn-array i64))]
  [block : i64]
  [index : i64]) : (__tl_dyn-array i64)
  (let
    [out : (__tl_dyn-array i64) (normalize-no-i64s)]
    [local : i64 -1]
    [d : i64 0]
    (while (< d count)
      (when
        (and
          (= (array-ref def-block (array-ref defs d)) block)
          (< (array-ref def-index (array-ref defs d)) index))
        (set! local d))
      (set! d (+ d 1)))
    (if (>= local 0)
      (normalize-push! out local)
      (begin
        (set! d 0)
        (while (< d count)
          (when (array-ref entry (+ (* block count) d)) (normalize-push! out d))
          (set! d (+ d 1)))))
    out))

(define (normalize-match!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [node : (& node NormalizeNode)]
  [borrowed? : bool]
  [block : i64]
  [depth : i64]) : NormalizeValueResult
  (let
    [scrutinee : NormalizeValue
      (try (normalize-walk-child! state store lease node 0 block depth))]
    [merge : i64 (try (normalize-block! state (& node.source)))]
    [result : i64
      (if (= node.type 13)
        -1
        (try (normalize-local! state node.type false (& node.source))))]
    [active : i64 scrutinee.block]
    [arm : i64 1]
    [reached? : bool false]
    ;; A diverging scrutinee is an exit: no arm is entered.
    (when
      (= scrutinee.type 13)
      (unless (= node.type 13) (return (normalize-value-type-error)))
      (return (normalize-value-ok (& scrutinee))))
    ;; Matching a move-only module value by value would consume its
    ;; permanent place (SPEC global places).
    (when
      (and
        (>= scrutinee.block 0)
        (not borrowed?)
        (not (normalize-copy-type? (& state) scrutinee.type))
        (normalize-global-local?
          (& state)
          (array-ref state.body.places scrutinee.place).local.index))
      (return
        (normalize-value-global-move-out state scrutinee.place (& node.source))))
    (when
      (or
        (< scrutinee.block 0)
        ;; An unnamed element scrutinee (its place is the whole array).
        (!=
          (array-ref state.body.places scrutinee.place).type.index
          scrutinee.type)
        (and
          borrowed?
          (= (normalize-reference-kind (& state) scrutinee.place) 0)))
      (return
        (normalize-value-unsupported
          "ownership normalization: match scrutinee outside the subset")))
    (while (< arm (array-length node.children))
      (let
        [arm-node : NormalizeNode
          (try
            (normalize-node! state store lease (normalize-child-id node arm)))]
        [first : i64 state.pattern-count]
        ;; The arm's pattern binders are in scope in its body.
        [owners : i64 state.owner-count]
        (unless
          (and (normalize-arm? (& arm-node)) (>= active 0))
          (return
            (normalize-value-structural
              "ownership normalization: match arm shape")))
        (let
          [entry : NormalizeArmEntry
            (try
              (normalize-arm-entry!
                state
                store
                lease
                (normalize-child-id (& arm-node) 0)
                borrowed?
                scrutinee.place
                active
                first
                (+ depth 1)
                (& arm-node.source)))]
          [arm-block : i64 entry.block]
          [next : i64 entry.next]
          (let
            [body : NormalizeValue
              (try
                (normalize-walk-in-context!
                  state
                  store
                  lease
                  (normalize-child-id (& arm-node) 1)
                  arm-block
                  (+ depth 1)
                  0))]
            (unless
              (or (= body.type 13) (= body.type node.type))
              (return (normalize-value-type-error)))
            (when
              (>= body.block 0)
              (when
                (>= result 0)
                (try
                  (normalize-transfer!
                    state
                    body.block
                    body.place
                    result
                    (& node.source))))
              (try
                (normalize-exit-owners!
                  state
                  body.block
                  owners
                  0
                  (& arm-node.source)))
              (try
                (normalize-terminate!
                  state
                  body.block
                  (own.OwnershipTerminator.Goto
                    (normalize-block-id (& state) merge))))
              (set! reached? true)))
          (set! state.owner-count owners)
          (try (normalize-retain-node! state arm-node -1))
          (set! active next)
          (set! arm (+ arm 1)))))
    ;; A refutable last arm leaves a test failure the typechecker proved
    ;; unreachable (exhaustiveness); its block keeps the Abort terminator.
    ;; When every arm diverges the match does too, whatever type the
    ;; context gave it.
    (cond
      [(not reached?) (normalize-value-exit)]
      [(= node.type 13) (normalize-value-type-error)]
      [else (NormalizeValueResult.Ok (NormalizeValue node.type result merge))])))

;; The entry block issues every parameter loan before the body runs. Without
;; reference parameters the walk creates its own entry block.
(define (normalize-parameter-entry! [state : (&mut state NormalizeState)]) : NormalizeInt
  (if (= (array-length state.parameter-loans) 0)
    (NormalizeInt.Ok -1)
    (let
      [first : i64 (array-ref state.parameter-loans 0)]
      [source : own.OwnershipSource
        (try (normalize-loan-source-copy! state first))]
      [block : i64 (try (normalize-block! state (& source)))]
      [index : i64 0]
      (while (< index (array-length state.parameter-loans))
        (let
          [loan : i64 (array-ref state.parameter-loans index)]
          [loan-source : own.OwnershipSource
            (try (normalize-loan-source-copy! state loan))]
          (try
            (normalize-emit!
              state
              block
              (own.OwnershipOperation.Borrow (normalize-loan-id (& state) loan))
              (& loan-source)))
          (set! index (+ index 1))))
      (NormalizeInt.Ok block))))

;; --- Type-based regions (#8449) ---------------------------------------------
;;
;; Loans are attached to regions named in types, never to the place a
;; reference points to (Rust's NLL/Polonius method; docs/ownership-ir.md). A
;; region node is a lifetime name occurring in a root place's type:
;; `(root, name)`; a parameter's signature lifetime is one universal node
;; shared by every parameter and the return; each call adds one node per
;; formal lifetime of its callee. Every recorded value transfer relates the
;; nodes of its two types position by position with variance (`&mut T` makes
;; `T` invariant; a nominal argument has its declaration's variance, from
;; typing, and is invariant unless covariant), a reborrow relates by name to
;; its root's nodes, and each region outlives the references it lies
;; under, so a reference stored through any chain of `&mut` lands in the
;; region the target's own type names. A use of a root demands the loans of
;; all its nodes; every return demands the universal nodes'. Where a
;; reference points (a reborrow's parent, a dereference check) is read off a
;; second graph without shared universal nodes or outlives edges.
;; A set or map of i64 keys whose every probe is counted, so its users charge
;; exactly the work they do (#9584): open addressing with linear probing at
;; most half full, the start slot from the top bits of the key times the
;; 64-bit golden ratio. An empty table holds no cells.
(defstruct NormalizeProbeTable
  (keys (__tl_dyn-array i64))
  (vals (__tl_dyn-array i64))
  (used (__tl_dyn-array bool))
  (len i64)
  ;; Capacity is 2^bits (0 cells while bits is 0).
  (bits i64)
  ;; The probes the last operation took, and whether it stopped at its
  ;; allowance (its user charges them either way, then fails closed).
  (probes i64)
  (stopped bool))

(define (normalize-probe-table-new) : NormalizeProbeTable
  (NormalizeProbeTable
    (normalize-no-i64s)
    (normalize-no-i64s)
    (normalize-no-bools)
    0
    0
    0
    false))

(define (normalize-probe-table-start [key : i64] [bits : i64]) : i64
  (bit-and (shr (* key -7046029254386353131) (- 64 bits)) (- (shl 1 bits) 1)))

;; The slot holding `key`, or the empty slot where it would go; -1 for an
;; empty table, -2 when more than `allowance` probes would be needed (then
;; `stopped`, with the probes it took).
(define (normalize-probe-table-locate!
  [table : (&mut table NormalizeProbeTable)]
  [key : i64]
  [allowance : i64]) : i64
  (let
    [cap : i64 (array-length table.keys)]
    [at : i64 0]
    [probes : i64 1]
    (set! table.probes 0)
    (set! table.stopped false)
    (when (= cap 0) (return -1))
    (when (< allowance 1) (set! table.stopped true) (return -2))
    (set! at (normalize-probe-table-start key table.bits))
    (while (and (array-ref table.used at) (!= (array-ref table.keys at) key))
      (when
        (>= probes allowance)
        (set! table.probes probes)
        (set! table.stopped true)
        (return -2))
      (set! at (bit-and (+ at 1) (- cap 1)))
      (set! probes (+ probes 1)))
    (set! table.probes probes)
    at))

;; The value of `key`, or `fallback`.
(define (normalize-probe-table-get!
  [table : (&mut table NormalizeProbeTable)]
  [key : i64]
  [fallback : i64]
  [allowance : i64]) : i64
  (let
    [at : i64 (normalize-probe-table-locate! table key allowance)]
    (if (and (>= at 0) (array-ref table.used at))
      (array-ref table.vals at)
      fallback)))

;; The capacity the table needs before one more insert, or 0 when it has
;; room (it stays at most half full).
(define (normalize-probe-table-growth [table : (& table NormalizeProbeTable)]) : i64
  (let
    [cap : i64 (array-length table.keys)]
    (if (> (* (+ table.len 1) 2) cap)
      (if (< cap 8)
        8
        (* cap 2))
      0)))

;; The backing cells a grow to `cap` allocates (keys, values, flags).
(define (normalize-probe-table-cells [cap : i64]) : i64
  (* 3 cap))

;; Grow to capacity `cap` (from `normalize-table-growth`), reinserting every
;; entry; `probes` is the reinsertion probes, and `stopped` when they would
;; pass `allowance` (the table is then unusable and its user fails closed).
(define (normalize-probe-table-grow!
  [table : (&mut table NormalizeProbeTable)]
  [cap : i64]
  [allowance : i64]) : unit
  (let
    [old-keys : (__tl_dyn-array i64)
      (replace! table.keys (__tl_make-array i64 cap))]
    [old-vals : (__tl_dyn-array i64)
      (replace! table.vals (__tl_make-array i64 cap))]
    [old-used : (__tl_dyn-array bool)
      (replace! table.used (__tl_make-array bool cap))]
    [index : i64 0]
    [total : i64 0]
    (set! table.bits 0)
    (while (< (shl 1 table.bits) cap)
      (set! table.bits (+ table.bits 1)))
    (while (< index (array-length old-keys))
      (when
        (array-ref old-used index)
        (let
          [at : i64
            (normalize-probe-table-locate!
              table
              (array-ref old-keys index)
              (- allowance total))]
          (when
            (< at 0)
            (set! table.probes (+ total table.probes))
            (set! table.stopped true)
            (return unit))
          (set! total (+ total table.probes))
          (set! (array-ref table.keys at) (array-ref old-keys index))
          (set! (array-ref table.vals at) (array-ref old-vals index))
          (set! (array-ref table.used at) true)))
      (set! index (+ index 1)))
    (set! table.probes total)))

;; Set `key` to `value`; the table has room (`normalize-table-growth` is 0).
(define (normalize-probe-table-put!
  [table : (&mut table NormalizeProbeTable)]
  [key : i64]
  [value : i64]
  [allowance : i64]) : unit
  (let
    [at : i64 (normalize-probe-table-locate! table key allowance)]
    (when
      (>= at 0)
      (unless
        (array-ref table.used at)
        (set! (array-ref table.used at) true)
        (set! (array-ref table.keys at) key)
        (set! table.len (+ table.len 1)))
      (set! (array-ref table.vals at) value))))

;; The segments nodes are being built from, a stack: a node's segments sit
;; above its parent's until it is finished, then are popped.
(defstruct NormalizeShapeSegs
  (child NormalizeI64s)
  (name NormalizeI64s)
  (inv NormalizeBools)
  (outer NormalizeI64s))

;; A type's lifetime positions in pre-order, each with whether the position is
;; invariant and the reference it lies under. Two types of the same shape
;; (equal up to names) line up index by index.
;;
;; The positions are never laid out one by one: a nested tuple of `n` levels
;; spells 2^n of them. A shape is a node of a DAG interned per type node (and
;; inherited invariance) within one body's lane: a node is a run of segments,
;; each one position (a leaf: name, invariance, the reference it lies under)
;; or a whole child node. Each node keeps its position count, its first name,
;; and, in first-occurrence order, its distinct names, its distinct names
;; after the first position, its distinct (name, invariance) rows and its
;; distinct outlives items: every reader below relates regions by name
;; (`normalize-node-of`), so these and a zip of two DAGs
;; (`normalize-shape-zip!`) reproduce the first occurrence of each edge a
;; position-by-position walk adds (#9584).
(defstruct NormalizeShapes
  ;; Per node: its position count, the deepest type-edge descent below it,
  ;; its first name (when it has a position), its segments, and its distinct
  ;; names, names after the first position and rows (`name-pool` and
  ;; `row-pool` runs).
  (node-len NormalizeI64s)
  (node-height NormalizeI64s)
  (node-first NormalizeI64s)
  (node-seg-first NormalizeI64s)
  (node-seg-count NormalizeI64s)
  (node-names-first NormalizeI64s)
  (node-names-count NormalizeI64s)
  (node-tail-first NormalizeI64s)
  (node-tail-count NormalizeI64s)
  (node-rows-first NormalizeI64s)
  (node-rows-count NormalizeI64s)
  ;; Per node: its distinct outlives items in first-occurrence order
  ;; (`out-names`/`out-outers` runs): a position's name and the name of the
  ;; reference it lies under within the node, or `normalize-out-inherited`
  ;; when that is the reference the node itself lies under.
  (node-out-first NormalizeI64s)
  (node-out-count NormalizeI64s)
  ;; Per node: a node with the same position sequence (names and
  ;; invariance), itself unless all its positions lie in one child node:
  ;; zips compare these, so a type wrapped in position-free layers meets
  ;; itself without descending them.
  (node-canon NormalizeI64s)
  ;; The segment stack of the nodes being built (`normalize-shape-build!`).
  (segs NormalizeShapeSegs)
  ;; Per height: the shared node without positions plus one (0: none yet).
  ;; Every reader sees only a position-free node's height.
  (empty-nodes NormalizeI64s)
  ;; Per segment: its child node, or -1 for a leaf with `seg-name` and
  ;; `seg-inv`; and the reference the segment lies under
  ;; (`normalize-outer-none`, `-inherit` or `-head`).
  (seg-child NormalizeI64s)
  (seg-name NormalizeI64s)
  (seg-inv NormalizeBools)
  (seg-outer NormalizeI64s)
  (name-pool NormalizeI64s)
  ;; A row is a name and its invariance (`row-invs`), never packed into one
  ;; word: lifetime ids span the whole i64 range (arena brands).
  (row-pool NormalizeI64s)
  (row-invs NormalizeBools)
  (out-names NormalizeI64s)
  (out-outers NormalizeI64s)
  ;; (type node id, invariance) to node plus one, valid for `generation`
  ;; (`ast.ty-node-pool-generation-value`).
  (interned NormalizeProbeTable)
  (generation i64)
  ;; Per shape: its root node (-1 when flat or empty), its first flat position
  ;; (-1 when a DAG or empty), its position count, and its runs of distinct
  ;; names and distinct names after the first position in `name-pool`.
  (roots NormalizeI64s)
  (flat-first NormalizeI64s)
  (lens NormalizeI64s)
  (shape-names-first NormalizeI64s)
  (shape-names-count NormalizeI64s)
  (shape-tail-first NormalizeI64s)
  (shape-tail-count NormalizeI64s)
  ;; Flat positions: name, invariance and the position (within its shape) of
  ;; the reference it lies under, or -1; and the visits of the current flat
  ;; walk.
  (flat-names NormalizeI64s)
  (flat-invs NormalizeBools)
  (flat-outers NormalizeI64s)
  (flat-visited i64)
  ;; Per shape: whether its first name is a view's region tag (a value read
  ;; through a reference, which reaches the viewed memory), and whether it is
  ;; a reference's own outer region.
  (views NormalizeBools)
  (references NormalizeBools)
  ;; Per place: its shape, or -1 when its type is unknown.
  (place-shapes (__tl_dyn-array i64))
  ;; Per call operand (aligned with `call-operands`): the formal parameter's
  ;; shape, -1 for an indirect call's callee.
  (call-shapes NormalizeI64s)
  (call-ret-shapes NormalizeI64s)
  ;; Lender lane, per call: its result place carries a caller-added
  ;; allocation tag, one position the signature's result does not have.
  (call-result-tags NormalizeBools)
  ;; Lender lane, per call operand: its formal is an `(:invalidate r T)`
  ;; type, whose head position an operand typed `T` does not have.
  (call-ends NormalizeBools)
  (return-shape i64)
  ;; The signature's lifetime names: universal regions.
  (universal (__tl_dyn-array i64))
  ;; Cache per typed type record: its shape id plus one (zero when not yet
  ;; computed), and that of its referent.
  (cache-plain (__tl_dyn-array i64))
  (cache-deref (__tl_dyn-array i64))
  ;; The shared shape without names (`normalize-empty-shape!`), or -1.
  (empty i64)
  ;; The arena lender lane's shapes: bivariant lifetimes take no position.
  (lender? bool)
  ;; The body's record and work budget left when the shapes began, and what
  ;; building them used (charged to the body by `normalize-shapes-charge!`).
  (records-left i64)
  (work-left i64)
  (records-used i64)
  (work-used i64))

(defenum NormalizeShapesResult
  (Ok NormalizeShapes)
  (Err (Box OwnershipNormalizeFailure)))

;; `NormalizeShapesResult` failures (see `normalize-body-unsupported`).
(define (normalize-shapes-typed [error : typed.TypedError]) : NormalizeShapesResult
  (NormalizeShapesResult.Err (box (OwnershipNormalizeFailure.Typed error))))

;; The deepest type-edge descent a shape or referent walk takes: the root is
;; at depth 0 and a walk that would descend to 257 fails closed (#9584).
(define normalize-shape-depth-limit : i64
  (ownership-normalize-depth-limit))

;; Where a segment's positions lie: under no reference (a function type's own
;; lifetimes), under the reference the enclosing node lies under, or under
;; the node's own first position (the reference whose referent it is).
(define normalize-outer-none : i64
  0)
(define normalize-outer-inherit : i64
  1)
(define normalize-outer-head : i64
  2)

;; Charge `records` retained cells and `work` steps to the shapes' budget,
;; before the allocation or traversal they pay for. Records count every
;; backing cell allocated, including a column's spare cells and the buffers
;; it outgrew (the bump arena keeps them).
(define (normalize-shape-charge!
  [shapes : (&mut shapes NormalizeShapes)]
  [records : i64]
  [work : i64]) : NormalizeUnit
  (if (and
    (>= records 0)
    (>= work 0)
    (<= records (- shapes.records-left shapes.records-used))
    (<= work (- shapes.work-left shapes.work-used)))
    (begin
      (set! shapes.records-used (+ shapes.records-used records))
      (set! shapes.work-used (+ shapes.work-used work))
      (NormalizeUnit.Ok unit))
    (normalize-unit-resource)))

;; The work the shapes' budget has left.
(define (normalize-shape-work-left [shapes : (& shapes NormalizeShapes)]) : i64
  (- shapes.work-left shapes.work-used))

;; `key`'s interned node plus one, or 0; its probes are charged.
(define (normalize-shape-intern-get!
  [shapes : (&mut shapes NormalizeShapes)]
  [key : i64]) : NormalizeInt
  (let
    [allowance : i64 (normalize-shape-work-left shapes)]
    [hit : i64
      (normalize-probe-table-get! (&mut shapes.interned) key 0 allowance)]
    (try (normalize-shape-charge! shapes 0 shapes.interned.probes))
    (if shapes.interned.stopped
      (normalize-int-resource)
      (NormalizeInt.Ok hit))))

;; Intern `key` as `value`: its growth (cells before allocating, then the
;; reinsertion probes) and its probes are charged.
(define (normalize-shape-intern-put!
  [shapes : (&mut shapes NormalizeShapes)]
  [key : i64]
  [value : i64]) : NormalizeUnit
  (let
    [growth : i64 (normalize-probe-table-growth (& shapes.interned))]
    (when
      (> growth 0)
      (try
        (normalize-shape-charge!
          shapes
          (normalize-probe-table-cells growth)
          growth))
      (normalize-probe-table-grow!
        (&mut shapes.interned)
        growth
        (normalize-shape-work-left shapes))
      (try (normalize-shape-charge! shapes 0 shapes.interned.probes))
      (when shapes.interned.stopped (return (normalize-unit-resource))))
    (normalize-probe-table-put!
      (&mut shapes.interned)
      key
      value
      (normalize-shape-work-left shapes))
    (try (normalize-shape-charge! shapes 0 shapes.interned.probes))
    (if shapes.interned.stopped
      (normalize-unit-resource)
      (NormalizeUnit.Ok unit))))

;; The backing cells `count` pushes allocate on a column of `len` cells and
;; capacity `cap` (`normalize-reserve-i64!`: a full column grows to twice its
;; length plus 8), or -1 past any budget.
(define (normalize-pushes-cells [len : i64] [cap : i64] [count : i64]) : i64
  (let
    [cells : i64 0]
    [at : i64 len]
    [room : i64 cap]
    [left : i64 count]
    (while (> left 0)
      (when
        (>= at room)
        (set! room (+ 8 (* 2 at)))
        (set! cells (+ cells room))
        (when (> cells 4611686018427387904) (return -1)))
      (let
        [step : i64
          (if (< left (- room at))
            left
            (- room at))]
        (set! at (+ at step))
        (set! left (- left step))))
    cells))

;; Charge `count` pushes on a column of `len` cells and capacity `cap`: the
;; cells it allocates, and the steps that fill and copy them.
(define (normalize-shape-column!
  [shapes : (&mut shapes NormalizeShapes)]
  [len : i64]
  [cap : i64]
  [count : i64]) : NormalizeUnit
  (let
    [cells : i64 (normalize-pushes-cells len cap count)]
    (if (< cells 0)
      (normalize-unit-resource)
      (normalize-shape-charge! shapes cells (+ count cells)))))

;; Room in the name or row pool for one more item.
(define (normalize-shape-pool-room!
  [shapes : (&mut shapes NormalizeShapes)]
  [rows? : bool]) : NormalizeUnit
  (if rows?
    (let
      [len : i64 shapes.row-pool.len]
      [cells : i64
        (+
          (normalize-pushes-cells len (array-length shapes.row-pool.items) 1)
          (normalize-pushes-cells len (array-length shapes.row-invs.items) 1))]
      (normalize-shape-charge! shapes cells (+ 2 cells)))
    (normalize-shape-column!
      shapes
      shapes.name-pool.len
      (array-length shapes.name-pool.items)
      1)))

;; Room for one more node (its fourteen columns) and its `count` segments
;; (four columns).
(define (normalize-shape-node-room!
  [shapes : (&mut shapes NormalizeShapes)]
  [count : i64]) : NormalizeUnit
  ;; The node columns grow in lockstep, as do the segment columns: one length
  ;; and capacity stands for each group.
  (let
    [node-cells : i64
      (normalize-pushes-cells
        shapes.node-len.len
        (array-length shapes.node-len.items)
        1)]
    [seg-cells : i64
      (normalize-pushes-cells
        shapes.seg-child.len
        (array-length shapes.seg-child.items)
        count)]
    (if (or (< node-cells 0) (< seg-cells 0))
      (normalize-unit-resource)
      (normalize-shape-charge!
        shapes
        (+ (* 14 node-cells) (* 4 seg-cells))
        (+ 14 (* 4 count) (* 14 node-cells) (* 4 seg-cells))))))

;; Room for one more call operand (`ret?`: call result) shape.
(define (normalize-shape-call-room!
  [shapes : (&mut shapes NormalizeShapes)]
  [ret? : bool]) : NormalizeUnit
  (let
    [len : i64
      (if ret?
        shapes.call-ret-shapes.len
        shapes.call-shapes.len)]
    [cap : i64
      (if ret?
        (array-length shapes.call-ret-shapes.items)
        (array-length shapes.call-shapes.items))]
    (when
      (and ret? shapes.lender?)
      (try
        (normalize-shape-column!
          shapes
          shapes.call-result-tags.len
          (array-length shapes.call-result-tags.items)
          1)))
    (when
      (and (not ret?) shapes.lender?)
      (try
        (normalize-shape-column!
          shapes
          shapes.call-ends.len
          (array-length shapes.call-ends.items)
          1)))
    (normalize-shape-column! shapes len cap 1)))

;; Add shape `shape`'s names the universal names lack, in first-occurrence
;; order: each membership scan is charged before it runs, and each new name
;; its copy-per-push growth before it is appended.
(define (normalize-shape-universal-add!
  [shapes : (&mut shapes NormalizeShapes)]
  [shape : i64]) : NormalizeUnit
  (let
    [count : i64 (normalize-shape-name-count shapes shape false)]
    [index : i64 0]
    (while (< index count)
      (let
        [name : i64 (normalize-shape-name-at shapes shape false index)]
        [have : i64 (array-length shapes.universal)]
        (try (normalize-shape-charge! shapes 0 (+ have 1)))
        (unless
          (normalize-i64-member? (& shapes.universal) name)
          (try (normalize-shape-charge! shapes (+ have 1) (+ have 1)))
          (normalize-push-i64! (&mut shapes.universal) name)))
      (set! index (+ index 1)))
    (NormalizeUnit.Ok unit)))

;; Room for one more shape record (its four columns).
(define (normalize-shape-record-room! [shapes : (&mut shapes NormalizeShapes)]) : NormalizeUnit
  ;; Its nine columns grow in lockstep.
  (let
    [cells : i64
      (*
        9
        (normalize-pushes-cells
          shapes.roots.len
          (array-length shapes.roots.items)
          1))]
    (normalize-shape-charge! shapes cells (+ 9 cells))))

;; `a + b` for counts, or -1 when it overflows.
(define (normalize-count-add [a : i64] [b : i64]) : i64
  (if (> a (- 9223372036854775807 b))
    -1
    (+ a b)))

;; Append to the name run that starts at `first` the names from `at`
;; (`count` of them) it does not hold yet, keeping first occurrences.
(define (normalize-shape-run-merge!
  [shapes : (&mut shapes NormalizeShapes)]
  [first : i64]
  [at : i64]
  [count : i64]) : NormalizeUnit
  (let
    [index : i64 0]
    (while (< index count)
      (try
        (normalize-shape-run-add!
          shapes
          first
          (array-ref shapes.name-pool.items (+ at index))))
      (set! index (+ index 1)))
    (NormalizeUnit.Ok unit)))

;; Append name `item` to the name run from `first` (the pool's end) unless it
;; holds it already.
(define (normalize-shape-run-add!
  [shapes : (&mut shapes NormalizeShapes)]
  [first : i64]
  [item : i64]) : NormalizeUnit
  (let
    [end : i64 shapes.name-pool.len]
    [index : i64 first]
    (try (normalize-shape-charge! shapes 0 (+ (- end first) 1)))
    (while (< index end)
      (when
        (= (array-ref shapes.name-pool.items index) item)
        (return (NormalizeUnit.Ok unit)))
      (set! index (+ index 1)))
    (try (normalize-shape-pool-room! shapes false))
    (normalize-i64s-push! (&mut shapes.name-pool) item)
    (NormalizeUnit.Ok unit)))

;; Append row (`name`, `inv?`) to the row run from `first` (the rows' end)
;; unless it holds it already.
(define (normalize-shape-row-add!
  [shapes : (&mut shapes NormalizeShapes)]
  [first : i64]
  [name : i64]
  [inv? : bool]) : NormalizeUnit
  (let
    [end : i64 shapes.row-pool.len]
    [index : i64 first]
    (try (normalize-shape-charge! shapes 0 (+ (- end first) 1)))
    (while (< index end)
      (when
        (and
          (= (array-ref shapes.row-pool.items index) name)
          (= (array-ref shapes.row-invs.items index) inv?))
        (return (NormalizeUnit.Ok unit)))
      (set! index (+ index 1)))
    (try (normalize-shape-pool-room! shapes true))
    (normalize-i64s-push! (&mut shapes.row-pool) name)
    (normalize-bools-push! (&mut shapes.row-invs) inv?)
    (NormalizeUnit.Ok unit)))

;; Merge the `count` rows from `at` into the row run from `first`.
(define (normalize-shape-row-merge!
  [shapes : (&mut shapes NormalizeShapes)]
  [first : i64]
  [at : i64]
  [count : i64]) : NormalizeUnit
  (let
    [index : i64 0]
    (while (< index count)
      (try
        (normalize-shape-row-add!
          shapes
          first
          (array-ref shapes.row-pool.items (+ at index))
          (array-ref shapes.row-invs.items (+ at index))))
      (set! index (+ index 1)))
    (NormalizeUnit.Ok unit)))

;; An outlives item whose reference is the one its node lies under.
(define normalize-out-inherited : i64
  -9223372036854775807)

;; Append outlives item (`name`, `outer`) to the run from `first` (the pools'
;; end) unless it holds it already.
(define (normalize-shape-out-add!
  [shapes : (&mut shapes NormalizeShapes)]
  [first : i64]
  [name : i64]
  [outer : i64]) : NormalizeUnit
  (let
    [end : i64 shapes.out-names.len]
    [index : i64 first]
    (try (normalize-shape-charge! shapes 0 (+ (- end first) 1)))
    (while (< index end)
      (when
        (and
          (= (array-ref shapes.out-names.items index) name)
          (= (array-ref shapes.out-outers.items index) outer))
        (return (NormalizeUnit.Ok unit)))
      (set! index (+ index 1)))
    (let
      [cells : i64
        (+
          (normalize-pushes-cells end (array-length shapes.out-names.items) 1)
          (normalize-pushes-cells end (array-length shapes.out-outers.items) 1))]
      (try (normalize-shape-charge! shapes cells (+ 2 cells))))
    (normalize-i64s-push! (&mut shapes.out-names) name)
    (normalize-i64s-push! (&mut shapes.out-outers) outer)
    (NormalizeUnit.Ok unit)))

(define (normalize-shape-seg!
  [shapes : (&mut shapes NormalizeShapes)]
  [child : i64]
  [name : i64]
  [inv? : bool]
  [outer : i64]) : NormalizeUnit
  (let
    [cells : i64
      (*
        4
        (normalize-pushes-cells
          shapes.segs.child.len
          (array-length shapes.segs.child.items)
          1))]
    (try (normalize-shape-charge! shapes cells (+ 4 cells)))
    (normalize-i64s-push! (&mut shapes.segs.child) child)
    (normalize-i64s-push! (&mut shapes.segs.name) name)
    (normalize-bools-push! (&mut shapes.segs.inv) inv?)
    (normalize-i64s-push! (&mut shapes.segs.outer) outer)
    (NormalizeUnit.Ok unit)))

;; The node of type node `id` under inherited invariance `inv?`, at type-edge
;; depth `depth`: interned, so a type spelled again is one node. A reused
;; node still fails where a fresh walk from `depth` would.
(define (normalize-shape-node!
  [shapes : (&mut shapes NormalizeShapes)]
  [variances : (& variances OwnershipNormalizeVariances)]
  [id : i64]
  [inv? : bool]
  [depth : i64]) : NormalizeInt
  (when
    (or
      (> depth normalize-shape-depth-limit)
      (< id 0)
      (> id 4611686018427387903))
    (return (normalize-int-resource)))
  (try (normalize-shape-charge! shapes 0 1))
  (when
    (!= shapes.generation (ast.ty-node-pool-generation-value))
    (set! shapes.interned (normalize-probe-table-new))
    (set! shapes.generation (ast.ty-node-pool-generation-value)))
  (let
    [key : i64
      (+
        (* id 2)
        (if inv?
          1
          0))]
    [hit : i64 (try (normalize-shape-intern-get! shapes key))]
    (if (> hit 0)
      (if (>
        (+ depth (array-ref shapes.node-height.items (- hit 1)))
        normalize-shape-depth-limit)
        (normalize-int-resource)
        (NormalizeInt.Ok (- hit 1)))
      (let
        [node : i64
          (try
            (normalize-shape-build!
              shapes
              variances
              (ast.ty-node-get id)
              inv?
              depth))]
        (try (normalize-shape-intern-put! shapes key (+ node 1)))
        (NormalizeInt.Ok node)))))

;; A nominal type's lifetime arguments: each is invariant unless declared
;; covariant (`name` -1 declares none) and in a covariant context. The lender
;; lane gives a bivariant one no position.
(define (normalize-shape-lifetimes
  [shapes : (&mut shapes NormalizeShapes)]
  [variances : (& variances OwnershipNormalizeVariances)]
  [name : i64]
  [lifetimes : (& lifetimes ast.AstLifetimeList)]
  [inv? : bool]) : NormalizeUnit
  (let
    [lender? : bool shapes.lender?]
    [index : i64 0]
    (while (< index (ast.ast-lifetime-list-len lifetimes))
      (if lender?
        (let
          [variance : i64 (normalize-lender-variance variances name index)]
          (when
            (< variance 2)
            (try
              (normalize-shape-seg!
                shapes
                -1
                (ast.ast-lifetime-list-get lifetimes index -1)
                (or inv? (= variance 0))
                normalize-outer-inherit))))
        (try
          (normalize-shape-seg!
            shapes
            -1
            (ast.ast-lifetime-list-get lifetimes index -1)
            (or inv? (not (normalize-nominal-covariant? variances name index)))
            normalize-outer-inherit)))
      (set! index (+ index 1)))
    (NormalizeUnit.Ok unit)))

;; One child segment per element of `types`.
(define (normalize-shape-children!
  [shapes : (&mut shapes NormalizeShapes)]
  [variances : (& variances OwnershipNormalizeVariances)]
  [types : (& types ast.AstTypeList)]
  [inv? : bool]
  [outer : i64]
  [depth : i64]) : NormalizeUnit
  (let
    [index : i64 0]
    (while (< index (ast.ast-type-list-len types))
      (let
        [child : i64
          (try
            (normalize-shape-node!
              shapes
              variances
              (ast.ast-type-list-get types index (ast.ast-type-id-fallback))
              inv?
              depth))]
        (try (normalize-shape-seg! shapes child -1 false outer)))
      (set! index (+ index 1)))
    (NormalizeUnit.Ok unit)))

;; Build a fresh node for `ty` (see `normalize-shape-node!`).
(define (normalize-shape-build!
  [shapes : (&mut shapes NormalizeShapes)]
  [variances : (& variances OwnershipNormalizeVariances)]
  [ty : ast.AstType]
  [inv? : bool]
  [depth : i64]) : NormalizeInt
  (when (> depth normalize-shape-depth-limit) (return (normalize-int-resource)))
  (let
    [base : i64 shapes.segs.child.len]
    [below : i64 (+ depth 1)]
    (match ty
      [(ast.AstType.Ref lifetime inner)
        (try
          (normalize-shape-seg! shapes -1 lifetime inv? normalize-outer-inherit))
        (let
          [child : i64
            (try (normalize-shape-node! shapes variances inner inv? below))]
          (try
            (normalize-shape-seg! shapes child -1 false normalize-outer-head)))]
      [(ast.AstType.MutRef lifetime inner)
        (try
          (normalize-shape-seg! shapes -1 lifetime inv? normalize-outer-inherit))
        (let
          [child : i64
            (try (normalize-shape-node! shapes variances inner true below))]
          (try
            (normalize-shape-seg! shapes child -1 false normalize-outer-head)))]
      [(ast.AstType.Region lifetime inner)
        (try
          (normalize-shape-seg! shapes -1 lifetime inv? normalize-outer-inherit))
        (let
          [child : i64
            (try (normalize-shape-node! shapes variances inner inv? below))]
          (try
            (normalize-shape-seg! shapes child -1 false normalize-outer-head)))]
      [(ast.AstType.Invalidate lifetime inner)
        (try
          (normalize-shape-seg! shapes -1 lifetime true normalize-outer-inherit))
        (let
          [child : i64
            (try (normalize-shape-node! shapes variances inner true below))]
          (try
            (normalize-shape-seg! shapes child -1 false normalize-outer-head)))]
      [(or (ast.AstType.EnumArgs name lifetimes)
           (ast.AstType.StructArgs name lifetimes))
        (try
          (normalize-shape-lifetimes
            shapes
            variances
            name
            (& (deref lifetimes))
            inv?))]
      [(ast.AstType.VarArgs _ lifetimes)
        (try
          (normalize-shape-lifetimes
            shapes
            variances
            -1
            (& (deref lifetimes))
            true))]
      [(ast.AstType.Tuple elems)
        (try
          (normalize-shape-children!
            shapes
            variances
            (& (deref elems))
            inv?
            normalize-outer-inherit
            below))]
      ;; A function type's lifetimes are its own: nothing outlives through it.
      [(ast.AstType.Func args ret)
        (try
          (normalize-shape-children!
            shapes
            variances
            (& (deref args))
            true
            normalize-outer-none
            below))
        (let
          [child : i64
            (try (normalize-shape-node! shapes variances ret true below))]
          (try
            (normalize-shape-seg! shapes child -1 false normalize-outer-none)))]
      [(or (ast.AstType.Array elem _) (ast.AstType.DynArray elem)
           (ast.AstType.Box elem) (ast.AstType.Slice elem))
        (let
          [child : i64
            (try (normalize-shape-node! shapes variances elem inv? below))]
          (try
            (normalize-shape-seg! shapes child -1 false normalize-outer-inherit)))]
      [_ unit])
    (normalize-shape-finish! shapes base)))

;; Record a node from its segments, with its summaries.
(define (normalize-shape-finish!
  [shapes : (&mut shapes NormalizeShapes)]
  [base : i64]) : NormalizeInt
  (let
    [count : i64 (- shapes.segs.child.len base)]
    [node : i64 shapes.node-len.len]
    [len : i64 0]
    [height : i64 0]
    [first : i64 -1]
    [lead : i64 -1]
    [index : i64 0]
    [names-first : i64 shapes.name-pool.len]
    [tail-first : i64 0]
    [rows-first : i64 shapes.row-pool.len]
    (try (normalize-shape-node-room! shapes count))
    (while (< index count)
      (let
        [child : i64 (array-ref shapes.segs.child.items (+ base index))]
        [size : i64
          (if (< child 0)
            1
            (array-ref shapes.node-len.items child))]
        (when
          (and (< lead 0) (> size 0))
          (set! lead index)
          (set!
            first
            (if (< child 0)
              (array-ref shapes.segs.name.items (+ base index))
              (array-ref shapes.node-first.items child))))
        (when
          (>= child 0)
          (let
            [deep : i64 (+ (array-ref shapes.node-height.items child) 1)]
            (when (> deep height) (set! height deep))))
        (set! len (normalize-count-add len size))
        (when (< len 0) (return (normalize-int-resource))))
      (set! index (+ index 1)))
    ;; A node without positions is the shared one of its height.
    (when
      (and (= len 0) (< height shapes.empty-nodes.len))
      (let
        [known : i64 (array-ref shapes.empty-nodes.items height)]
        (when
          (> known 0)
          (set! shapes.segs.child.len base)
          (set! shapes.segs.name.len base)
          (set! shapes.segs.inv.len base)
          (set! shapes.segs.outer.len base)
          (return (NormalizeInt.Ok (- known 1))))))
    ;; Distinct names, then distinct names after the first position.
    (set! index 0)
    (while (< index count)
      (try (normalize-shape-seg-names! shapes (+ base index) names-first))
      (set! index (+ index 1)))
    (set! tail-first shapes.name-pool.len)
    (when
      (>= lead 0)
      (let
        [child : i64 (array-ref shapes.segs.child.items (+ base lead))]
        (when
          (>= child 0)
          (try
            (normalize-shape-run-merge!
              shapes
              tail-first
              (array-ref shapes.node-tail-first.items child)
              (array-ref shapes.node-tail-count.items child)))))
      (set! index (+ lead 1))
      (while (< index count)
        (try (normalize-shape-seg-names! shapes (+ base index) tail-first))
        (set! index (+ index 1))))
    (let
      [tail-count : i64 (- shapes.name-pool.len tail-first)]
      (set! rows-first shapes.row-pool.len)
      (set! index 0)
      (while (< index count)
        (let
          [child : i64 (array-ref shapes.segs.child.items (+ base index))]
          (if (< child 0)
            (try
              (normalize-shape-row-add!
                shapes
                rows-first
                (array-ref shapes.segs.name.items (+ base index))
                (array-ref shapes.segs.inv.items (+ base index))))
            (try
              (normalize-shape-row-merge!
                shapes
                rows-first
                (array-ref shapes.node-rows-first.items child)
                (array-ref shapes.node-rows-count.items child)))))
        (set! index (+ index 1)))
      ;; Outlives items: a leaf lying under this node's head reference (its
      ;; first position) resolves to that name; one lying under the
      ;; reference this node lies under stays inherited; a function type's
      ;; own lifetimes lie under none.
      (let
        [out-first : i64 shapes.out-names.len]
        (set! index 0)
        (while (< index count)
          (let
            [child : i64 (array-ref shapes.segs.child.items (+ base index))]
            [code : i64 (array-ref shapes.segs.outer.items (+ base index))]
            (if (< child 0)
              (cond
                [(= code normalize-outer-inherit)
                  (try
                    (normalize-shape-out-add!
                      shapes
                      out-first
                      (array-ref shapes.segs.name.items (+ base index))
                      normalize-out-inherited))]
                [(= code normalize-outer-head)
                  (try
                    (normalize-shape-out-add!
                      shapes
                      out-first
                      (array-ref shapes.segs.name.items (+ base index))
                      first))]
                [else unit])
              (let
                [at : i64 (array-ref shapes.node-out-first.items child)]
                [end : i64
                  (+
                    (array-ref shapes.node-out-first.items child)
                    (array-ref shapes.node-out-count.items child))]
                (while (< at end)
                  (let
                    [name : i64 (array-ref shapes.out-names.items at)]
                    [outer : i64 (array-ref shapes.out-outers.items at)]
                    (cond
                      [(!= outer normalize-out-inherited)
                        (try
                          (normalize-shape-out-add! shapes out-first name outer))]
                      [(= code normalize-outer-inherit)
                        (try
                          (normalize-shape-out-add!
                            shapes
                            out-first
                            name
                            normalize-out-inherited))]
                      [(= code normalize-outer-head)
                        (try
                          (normalize-shape-out-add! shapes out-first name first))]
                      [else unit]))
                  (set! at (+ at 1))))))
          (set! index (+ index 1)))
        ;; The canonical node: the one child holding every position.
        (let
          [only : i64 -1]
          [spread : bool false]
          (set! index 0)
          (while (< index count)
            (let
              [child : i64 (array-ref shapes.segs.child.items (+ base index))]
              (cond
                [(< child 0) (set! spread true)]
                [(= (array-ref shapes.node-len.items child) 0) unit]
                [(>= only 0) (set! spread true)]
                [else (set! only child)]))
            (set! index (+ index 1)))
          (normalize-i64s-push!
            (&mut shapes.node-canon)
            (if (and (>= only 0) (not spread))
              (array-ref shapes.node-canon.items only)
              node)))
        (normalize-i64s-push! (&mut shapes.node-out-first) out-first)
        (normalize-i64s-push!
          (&mut shapes.node-out-count)
          (- shapes.out-names.len out-first)))
      (normalize-i64s-push! (&mut shapes.node-len) len)
      (normalize-i64s-push! (&mut shapes.node-height) height)
      (normalize-i64s-push! (&mut shapes.node-first) first)
      (normalize-i64s-push! (&mut shapes.node-seg-first) shapes.seg-child.len)
      (normalize-i64s-push! (&mut shapes.node-seg-count) count)
      (normalize-i64s-push! (&mut shapes.node-names-first) names-first)
      (normalize-i64s-push!
        (&mut shapes.node-names-count)
        (- tail-first names-first))
      (normalize-i64s-push! (&mut shapes.node-tail-first) tail-first)
      (normalize-i64s-push! (&mut shapes.node-tail-count) tail-count)
      (normalize-i64s-push! (&mut shapes.node-rows-first) rows-first)
      (normalize-i64s-push!
        (&mut shapes.node-rows-count)
        (- shapes.row-pool.len rows-first))
      (set! index 0)
      (while (< index count)
        (normalize-i64s-push!
          (&mut shapes.seg-child)
          (array-ref shapes.segs.child.items (+ base index)))
        (normalize-i64s-push!
          (&mut shapes.seg-name)
          (array-ref shapes.segs.name.items (+ base index)))
        (normalize-bools-push!
          (&mut shapes.seg-inv)
          (array-ref shapes.segs.inv.items (+ base index)))
        (normalize-i64s-push!
          (&mut shapes.seg-outer)
          (array-ref shapes.segs.outer.items (+ base index)))
        (set! index (+ index 1)))
      (set! shapes.segs.child.len base)
      (set! shapes.segs.name.len base)
      (set! shapes.segs.inv.len base)
      (set! shapes.segs.outer.len base)
      (when
        (= len 0)
        (let
          [missing : i64 (- (+ height 1) shapes.empty-nodes.len)]
          (when
            (> missing 0)
            (try
              (normalize-shape-column!
                shapes
                shapes.empty-nodes.len
                (array-length shapes.empty-nodes.items)
                missing))
            (while (<= shapes.empty-nodes.len height)
              (normalize-i64s-push! (&mut shapes.empty-nodes) 0)))
          (set! (array-ref shapes.empty-nodes.items height) (+ node 1))))
      (NormalizeInt.Ok node))))

;; Merge segment `index`'s names into the name-pool run from `first`.
(define (normalize-shape-seg-names!
  [shapes : (&mut shapes NormalizeShapes)]
  [at : i64]
  [first : i64]) : NormalizeUnit
  (let
    [child : i64 (array-ref shapes.segs.child.items at)]
    (if (< child 0)
      (normalize-shape-run-add!
        shapes
        first
        (array-ref shapes.segs.name.items at))
      (normalize-shape-run-merge!
        shapes
        first
        (array-ref shapes.node-names-first.items child)
        (array-ref shapes.node-names-count.items child)))))

;; The referent type of a reference type, reached through containers of
;; references (an element of an array of references): the type a synthetic
;; referent place stands for. Unit when `ty` holds no reference; a walk past
;; the type-edge depth bound fails closed rather than claiming none.
(defenum NormalizeReferent
  (Ok ast.AstType)
  (Err (Box OwnershipNormalizeFailure)))

(define (normalize-referent-ast [ty : ast.AstType] [depth : i64]) : NormalizeReferent
  (if (> depth normalize-shape-depth-limit)
    (NormalizeReferent.Err (box OwnershipNormalizeFailure.Resource))
    (match ty
      [(or (ast.AstType.Ref _ inner) (ast.AstType.MutRef _ inner))
        (NormalizeReferent.Ok (ast.ty-node-get inner))]
      [(ast.AstType.Region _ inner)
        (normalize-referent-ast (ast.ty-node-get inner) (+ depth 1))]
      [(or (ast.AstType.Array elem _) (ast.AstType.DynArray elem)
           (ast.AstType.Box elem) (ast.AstType.Slice elem))
        (normalize-referent-ast (ast.ty-node-get elem) (+ depth 1))]
      [_ (NormalizeReferent.Ok ast.AstType.Unit)])))

;; Shapes of at most `normalize-flat-limit` positions are kept flat, as
;; positions in order (name, invariance, and the position, within the shape,
;; of the reference each lies under or -1), found by the positional walk while
;; it stays within `normalize-flat-visits` type-node visits; longer shapes are
;; DAG nodes. Both limits are fixed (#9584): a shape's length alone decides
;; its form, so two shapes related position by position are both flat or both
;; DAGs, except across a borrow's skipped first position.
(define normalize-flat-limit : i64
  16)
(define normalize-flat-visits : i64
  64)

;; Room for one more flat position (three lockstep columns).
(define (normalize-flat-room! [shapes : (&mut shapes NormalizeShapes)]) : NormalizeUnit
  (let
    [cells : i64
      (*
        3
        (normalize-pushes-cells
          shapes.flat-names.len
          (array-length shapes.flat-names.items)
          1))]
    (normalize-shape-charge! shapes cells (+ 3 cells))))

;; Append flat position (`name`, `inv?`, `outer`), unless the shape from
;; `start` already holds `normalize-flat-limit` of them: then 0 (too long).
(define (normalize-flat-push!
  [shapes : (&mut shapes NormalizeShapes)]
  [start : i64]
  [name : i64]
  [inv? : bool]
  [outer : i64]) : NormalizeInt
  (if (>= (- shapes.flat-names.len start) normalize-flat-limit)
    (NormalizeInt.Ok 0)
    (begin
      (try (normalize-flat-room! shapes))
      (normalize-i64s-push! (&mut shapes.flat-names) name)
      (normalize-bools-push! (&mut shapes.flat-invs) inv?)
      (normalize-i64s-push! (&mut shapes.flat-outers) outer)
      (NormalizeInt.Ok 1))))

;; A nominal type's lifetime arguments as flat positions (see
;; `normalize-shape-lifetimes`).
(define (normalize-flat-lifetimes
  [shapes : (&mut shapes NormalizeShapes)]
  [variances : (& variances OwnershipNormalizeVariances)]
  [start : i64]
  [name : i64]
  [lifetimes : (& lifetimes ast.AstLifetimeList)]
  [inv? : bool]
  [outer : i64]) : NormalizeInt
  (let
    [lender? : bool shapes.lender?]
    [index : i64 0]
    (while (< index (ast.ast-lifetime-list-len lifetimes))
      (if lender?
        (let
          [variance : i64 (normalize-lender-variance variances name index)]
          (when
            (and
              (< variance 2)
              (=
                (try
                  (normalize-flat-push!
                    shapes
                    start
                    (ast.ast-lifetime-list-get lifetimes index -1)
                    (or inv? (= variance 0))
                    outer))
                0))
            (return (NormalizeInt.Ok 0))))
        (when
          (=
            (try
              (normalize-flat-push!
                shapes
                start
                (ast.ast-lifetime-list-get lifetimes index -1)
                (or
                  inv?
                  (not (normalize-nominal-covariant? variances name index)))
                outer))
            0)
          (return (NormalizeInt.Ok 0))))
      (set! index (+ index 1)))
    (NormalizeInt.Ok 1)))

;; The positional walk of `ty` into flat positions from `start`: 1 when it
;; completes, 0 when the shape is too long or the walk passes its visits
;; (the caller builds a DAG instead); a walk past the type-edge depth bound
;; fails closed.
(define (normalize-flat-walk!
  [shapes : (&mut shapes NormalizeShapes)]
  [variances : (& variances OwnershipNormalizeVariances)]
  [start : i64]
  [ty : ast.AstType]
  [inv? : bool]
  [outer : i64]
  [depth : i64]) : NormalizeInt
  (normalize-flat-walk-at! shapes variances start (& ty) inv? outer depth))

;; The flat walk of a borrowed type, so the root is walked without a copy.
(define (normalize-flat-walk-at!
  [shapes : (&mut shapes NormalizeShapes)]
  [variances : (& variances OwnershipNormalizeVariances)]
  [start : i64]
  [ty : (& ty ast.AstType)]
  [inv? : bool]
  [outer : i64]
  [depth : i64]) : NormalizeInt
  (when (> depth normalize-shape-depth-limit) (return (normalize-int-resource)))
  (when
    (>= shapes.flat-visited normalize-flat-visits)
    (return (NormalizeInt.Ok 0)))
  (set! shapes.flat-visited (+ shapes.flat-visited 1))
  (try (normalize-shape-charge! shapes 0 1))
  (let
    [here : i64 (- shapes.flat-names.len start)]
    [below : i64 (+ depth 1)]
    (match ty
      [(ast.AstType.Ref lifetime inner)
        (if (= (try (normalize-flat-push! shapes start lifetime inv? outer)) 0)
          (NormalizeInt.Ok 0)
          (normalize-flat-walk!
            shapes
            variances
            start
            (ast.ty-node-get inner)
            inv?
            here
            below))]
      [(ast.AstType.MutRef lifetime inner)
        (if (= (try (normalize-flat-push! shapes start lifetime inv? outer)) 0)
          (NormalizeInt.Ok 0)
          (normalize-flat-walk!
            shapes
            variances
            start
            (ast.ty-node-get inner)
            true
            here
            below))]
      [(ast.AstType.Region lifetime inner)
        (if (= (try (normalize-flat-push! shapes start lifetime inv? outer)) 0)
          (NormalizeInt.Ok 0)
          (normalize-flat-walk!
            shapes
            variances
            start
            (ast.ty-node-get inner)
            inv?
            here
            below))]
      [(ast.AstType.Invalidate lifetime inner)
        (if (= (try (normalize-flat-push! shapes start lifetime true outer)) 0)
          (NormalizeInt.Ok 0)
          (normalize-flat-walk!
            shapes
            variances
            start
            (ast.ty-node-get inner)
            true
            here
            below))]
      [(or (ast.AstType.EnumArgs name lifetimes)
           (ast.AstType.StructArgs name lifetimes))
        (normalize-flat-lifetimes
          shapes
          variances
          start
          name
          (& (deref lifetimes))
          inv?
          outer)]
      [(ast.AstType.VarArgs _ lifetimes)
        (normalize-flat-lifetimes
          shapes
          variances
          start
          -1
          (& (deref lifetimes))
          true
          outer)]
      [(ast.AstType.Tuple elems)
        (normalize-flat-list!
          shapes
          variances
          start
          (& (deref elems))
          inv?
          outer
          below)]
      ;; A function type's lifetimes are its own: nothing outlives through it.
      [(ast.AstType.Func args ret)
        (if (=
          (try
            (normalize-flat-list!
              shapes
              variances
              start
              (& (deref args))
              true
              -1
              below))
          0)
          (NormalizeInt.Ok 0)
          (normalize-flat-walk!
            shapes
            variances
            start
            (ast.ty-node-get ret)
            true
            -1
            below))]
      [(or (ast.AstType.Array elem _) (ast.AstType.DynArray elem)
           (ast.AstType.Box elem) (ast.AstType.Slice elem))
        (normalize-flat-walk!
          shapes
          variances
          start
          (ast.ty-node-get elem)
          inv?
          outer
          below)]
      [_ (NormalizeInt.Ok 1)])))

(define (normalize-flat-list!
  [shapes : (&mut shapes NormalizeShapes)]
  [variances : (& variances OwnershipNormalizeVariances)]
  [start : i64]
  [types : (& types ast.AstTypeList)]
  [inv? : bool]
  [outer : i64]
  [depth : i64]) : NormalizeInt
  (let
    [index : i64 0]
    (while (< index (ast.ast-type-list-len types))
      (when
        (=
          (try
            (normalize-flat-walk!
              shapes
              variances
              start
              (ast.ty-node-get
                (ast.ast-type-list-get types index (ast.ast-type-id-fallback)))
              inv?
              outer
              depth))
          0)
        (return (NormalizeInt.Ok 0)))
      (set! index (+ index 1)))
    (NormalizeInt.Ok 1)))

;; Node `node`'s positions as flat positions from `start`, a reference this
;; node lies under at position `outer` (-1: none). Its head reference, its
;; first position, is where the positions under `normalize-outer-head` lie.
(define (normalize-flat-from-node!
  [shapes : (&mut shapes NormalizeShapes)]
  [start : i64]
  [node : i64]
  [outer : i64]) : NormalizeUnit
  (let
    [head : i64 (- shapes.flat-names.len start)]
    [first : i64 (array-ref shapes.node-seg-first.items node)]
    [count : i64 (array-ref shapes.node-seg-count.items node)]
    [index : i64 0]
    (try (normalize-shape-charge! shapes 0 (+ count 1)))
    (while (< index count)
      (let
        [seg : i64 (+ first index)]
        [code : i64 (array-ref shapes.seg-outer.items seg)]
        [under : i64
          (cond
            [(= code normalize-outer-inherit) outer]
            [(= code normalize-outer-head) head]
            [else -1])]
        [child : i64 (array-ref shapes.seg-child.items seg)]
        (cond
          [(< child 0)
            (try (normalize-flat-room! shapes))
            (normalize-i64s-push!
              (&mut shapes.flat-names)
              (array-ref shapes.seg-name.items seg))
            (normalize-bools-push!
              (&mut shapes.flat-invs)
              (array-ref shapes.seg-inv.items seg))
            (normalize-i64s-push! (&mut shapes.flat-outers) under)]
          [(= (array-ref shapes.node-len.items child) 0) unit]
          [else (try (normalize-flat-from-node! shapes start child under))]))
      (set! index (+ index 1)))
    (NormalizeUnit.Ok unit)))

;; Drop the flat positions from `start` (a walk that gave up).
(define (normalize-flat-truncate!
  [shapes : (&mut shapes NormalizeShapes)]
  [start : i64]) : unit
  (set! shapes.flat-names.len start)
  (set! shapes.flat-invs.len start)
  (set! shapes.flat-outers.len start))

;; Record flat shape `len` positions from `start`, with its distinct names and
;; distinct names after the first position.
(define (normalize-shape-record-flat!
  [shapes : (&mut shapes NormalizeShapes)]
  [start : i64]
  [len : i64]
  [view? : bool]
  [reference? : bool]) : NormalizeInt
  (let
    [names-first : i64 shapes.name-pool.len]
    [tail-first : i64 0]
    [index : i64 0]
    (while (< index len)
      (try
        (normalize-shape-run-add!
          shapes
          names-first
          (array-ref shapes.flat-names.items (+ start index))))
      (set! index (+ index 1)))
    (set! tail-first shapes.name-pool.len)
    (set! index 1)
    (while (< index len)
      (try
        (normalize-shape-run-add!
          shapes
          tail-first
          (array-ref shapes.flat-names.items (+ start index))))
      (set! index (+ index 1)))
    (normalize-shape-record!
      shapes
      -1
      start
      len
      names-first
      (- tail-first names-first)
      tail-first
      (- shapes.name-pool.len tail-first)
      view?
      reference?)))

;; Whether shape `shape` is flat (`flat-first` its first position).
(define (normalize-shape-flat?
  [shapes : (& shapes NormalizeShapes)]
  [shape : i64]) : bool
  (and (>= shape 0) (>= (array-ref shapes.flat-first.items shape) 0)))

;; The positions of DAG node `root` past its first `skip` (at most a few:
;; a borrow relating a flat shape with a DAG one) into the graph's scratch.
;; Copying the scratch's two backing arrays: their cells plus 4 header cells
;; each (an over-count for the flags, never an under-count).
(define (normalize-scratch-copy-cells [edges : (& edges NormalizeRegionEdges)]) : i64
  (+
    8
    (array-length edges.scratch-names.items)
    (array-length edges.scratch-invs.items)))

(define (normalize-flat-scratch!
  [edges : (&mut edges NormalizeRegionEdges)]
  [shapes : (& shapes NormalizeShapes)]
  [root : i64]
  [skip : i64]) : unit
  (let
    [stack : NormalizeI64s (normalize-i64s)]
    [skipped : i64 0]
    (set! edges.scratch-names.len 0)
    (set! edges.scratch-invs.len 0)
    (when
      (normalize-edges-column! edges 0 0 1)
      (normalize-i64s-push! (&mut stack) root))
    (while (and (> stack.len 0) (normalize-edges-work! edges 1))
      (let
        [top : i64 (array-ref stack.items (- stack.len 1))]
        (cond
          [(< top 0)
            (set! stack.len (- stack.len 1))
            (if (< skipped skip)
              (set! skipped (+ skipped 1))
              (let
                [seg : i64 (- -2 top)]
                (when
                  (and
                    (normalize-edges-column!
                      edges
                      edges.scratch-names.len
                      (array-length edges.scratch-names.items)
                      1)
                    (normalize-edges-column!
                      edges
                      edges.scratch-invs.len
                      (array-length edges.scratch-invs.items)
                      1))
                  (normalize-i64s-push!
                    (&mut edges.scratch-names)
                    (array-ref shapes.seg-name.items seg))
                  (normalize-bools-push!
                    (&mut edges.scratch-invs)
                    (array-ref shapes.seg-inv.items seg)))))]
          [(= (array-ref shapes.node-len.items top) 0)
            (set! stack.len (- stack.len 1))]
          [else (normalize-zip-expand! shapes edges (&mut stack))])))))

;; The flat relation of `count` aligned positions (the positional loop the
;; DAG zip reproduces): names and invariance from `from-names`/`from-invs`
;; at `fs` and `to-names`/`to-invs` at `ts`.
(define (normalize-relate-flat!
  [edges : (&mut edges NormalizeRegionEdges)]
  [nodes : (& nodes NormalizeNodes)]
  [shapes : (& shapes NormalizeShapes)]
  [from-key : i64]
  [from-shape : i64]
  [to-key : i64]
  [to-shape : i64]
  [from-names : (& from-names (__tl_dyn-array i64))]
  [from-invs : (& from-invs (__tl_dyn-array bool))]
  [fs : i64]
  [to-names : (& to-names (__tl_dyn-array i64))]
  [to-invs : (& to-invs (__tl_dyn-array bool))]
  [ts : i64]
  [count : i64]
  [both? : bool]) : unit
  (let
    [index : i64 0]
    [mismatch : bool false]
    (when
      (normalize-edges-work! edges (* 2 count))
      (while (and (not both?) (< index count))
        (when
          (!=
            (array-ref from-invs (+ fs index))
            (array-ref to-invs (+ ts index)))
          (set! mismatch true))
        (set! index (+ index 1)))
      (if mismatch
        (normalize-relate-all!
          edges
          nodes
          shapes
          from-key
          from-shape
          to-key
          to-shape)
        (begin
          (set! index 0)
          (while (and (< index count) (not edges.exhausted))
            (normalize-relate-triple!
              edges
              nodes
              shapes
              from-key
              from-shape
              to-key
              to-shape
              (array-ref from-names (+ fs index))
              (array-ref to-names (+ ts index))
              (or both? (array-ref from-invs (+ fs index))))
            (set! index (+ index 1))))))))

;; Record a shape: its root node or first flat position (-1: neither), its
;; `len` positions and its name runs.
(define (normalize-shape-record!
  [shapes : (&mut shapes NormalizeShapes)]
  [root : i64]
  [flat : i64]
  [len : i64]
  [names-first : i64]
  [names-count : i64]
  [tail-first : i64]
  [tail-count : i64]
  [view? : bool]
  [reference? : bool]) : NormalizeInt
  (try (normalize-shape-record-room! shapes))
  (let
    [id : i64 shapes.roots.len]
    (normalize-i64s-push! (&mut shapes.roots) root)
    (normalize-i64s-push! (&mut shapes.flat-first) flat)
    (normalize-i64s-push! (&mut shapes.lens) len)
    (normalize-i64s-push! (&mut shapes.shape-names-first) names-first)
    (normalize-i64s-push! (&mut shapes.shape-names-count) names-count)
    (normalize-i64s-push! (&mut shapes.shape-tail-first) tail-first)
    (normalize-i64s-push! (&mut shapes.shape-tail-count) tail-count)
    (normalize-bools-push! (&mut shapes.views) view?)
    (normalize-bools-push! (&mut shapes.references) reference?)
    (NormalizeInt.Ok id)))

;; The shape without names that is neither a view's nor a reference's, made
;; once and shared: shapes are read only through their contents.
(define (normalize-empty-shape! [shapes : (&mut shapes NormalizeShapes)]) : NormalizeInt
  (when
    (< shapes.empty 0)
    (set!
      shapes.empty
      (try (normalize-shape-record! shapes -1 -1 0 0 0 0 0 false false))))
  (NormalizeInt.Ok shapes.empty))

;; Append the shape of `ty`; returns its id. A type nested past the walk's
;; depth bound has no complete shape, and the body fails closed.
(define (normalize-shape-add!
  [shapes : (&mut shapes NormalizeShapes)]
  [variances : (& variances OwnershipNormalizeVariances)]
  [ty : ast.AstType]) : NormalizeInt
  ;; A type the walk does not enter has a shape without names.
  (when
    (match (& ty)
      [(or (ast.AstType.Ref _ _) (ast.AstType.MutRef _ _)
           (ast.AstType.Region _ _) (ast.AstType.Invalidate _ _)
           (ast.AstType.EnumArgs _ _) (ast.AstType.StructArgs _ _)
           (ast.AstType.VarArgs _ _) (ast.AstType.Tuple _)
           (ast.AstType.Func _ _) (ast.AstType.Array _ _)
           (ast.AstType.DynArray _) (ast.AstType.Box _) (ast.AstType.Slice _))
        false]
      [_ true])
    (return (normalize-empty-shape! shapes)))
  (let
    [view? : bool
      (match (& ty)
        [(ast.AstType.Region _ _) true]
        [_ false])]
    [reference? : bool
      (match (& ty)
        [(or (ast.AstType.Ref _ _) (ast.AstType.MutRef _ _)) true]
        [_ false])]
    [start : i64 shapes.flat-names.len]
    [_visits : unit (set! shapes.flat-visited 0)]
    [walked : i64
      (try (normalize-flat-walk-at! shapes variances start (& ty) false -1 0))]
    (if (= walked 1)
      (let
        [len : i64 (- shapes.flat-names.len start)]
        (if (and (= len 0) (not view?) (not reference?))
          (normalize-empty-shape! shapes)
          (normalize-shape-record-flat! shapes start len view? reference?)))
      ;; Too long, or past the walk's visits: a DAG, kept flat when short.
      (let
        [_drop : unit (normalize-flat-truncate! shapes start)]
        [root : i64 (try (normalize-shape-build! shapes variances ty false 0))]
        [len : i64 (array-ref shapes.node-len.items root)]
        (cond
          [(and (= len 0) (not view?) (not reference?))
            (normalize-empty-shape! shapes)]
          [(<= len normalize-flat-limit)
            (try (normalize-flat-from-node! shapes start root -1))
            (normalize-shape-record-flat! shapes start len view? reference?)]
          [else
            (normalize-shape-record!
              shapes
              root
              -1
              len
              (array-ref shapes.node-names-first.items root)
              (array-ref shapes.node-names-count.items root)
              (array-ref shapes.node-tail-first.items root)
              (array-ref shapes.node-tail-count.items root)
              view?
              reference?)])))))

;; The shape of typed type record `typed` (cached per record).
(define (normalize-typed-shape!
  [shapes : (&mut shapes NormalizeShapes)]
  [variances : (& variances OwnershipNormalizeVariances)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [record : i64]
  [deref? : bool]) : NormalizeInt
  (let
    [cached? : bool
      (and (>= record 0) (< record (array-length shapes.cache-plain)))]
    (when
      cached?
      (let
        [hit : i64
          (if deref?
            (array-ref shapes.cache-deref record)
            (array-ref shapes.cache-plain record))]
        (when (> hit 0) (return (NormalizeInt.Ok (- hit 1))))))
    (match (typed.typed-type-value-at! store lease record)
      [(typed.TypedTypeValueResult.Ok value)
        (let
          [added : NormalizeInt
            (if deref?
              (match (normalize-referent-ast value 0)
                [(NormalizeReferent.Ok referent)
                  (normalize-shape-add! shapes variances referent)]
                [(NormalizeReferent.Err failure) (NormalizeInt.Err failure)])
              (normalize-shape-add! shapes variances value))]
          (match added
            [(NormalizeInt.Ok id)
              (when
                cached?
                (if deref?
                  (set! (array-ref shapes.cache-deref record) (+ id 1))
                  (set! (array-ref shapes.cache-plain record) (+ id 1))))
              (NormalizeInt.Ok id)]
            [(NormalizeInt.Err failure) (NormalizeInt.Err failure)]))]
      [(typed.TypedTypeValueResult.Err error) (normalize-int-typed error)])))

;; Shape `shape`'s root node, -1 when it has no positions.
(define (normalize-shape-root
  [shapes : (& shapes NormalizeShapes)]
  [shape : i64]) : i64
  (if (or (< shape 0) (= (array-ref shapes.lens.items shape) 0))
    -1
    (array-ref shapes.roots.items shape)))

;; The name at shape `shape`'s first position (it has one).
(define (normalize-shape-first
  [shapes : (& shapes NormalizeShapes)]
  [shape : i64]) : i64
  (let
    [flat : i64 (array-ref shapes.flat-first.items shape)]
    (if (>= flat 0)
      (array-ref shapes.flat-names.items flat)
      (array-ref shapes.node-first.items (array-ref shapes.roots.items shape)))))

;; How many distinct names shape `shape` (or with `tail?` its positions after
;; the first) spells, and the `index`th in first-occurrence order.
(define (normalize-shape-name-count
  [shapes : (& shapes NormalizeShapes)]
  [shape : i64]
  [tail? : bool]) : i64
  (cond
    [(< shape 0) 0]
    [tail? (array-ref shapes.shape-tail-count.items shape)]
    [else (array-ref shapes.shape-names-count.items shape)]))

(define (normalize-shape-name-at
  [shapes : (& shapes NormalizeShapes)]
  [shape : i64]
  [tail? : bool]
  [index : i64]) : i64
  (array-ref
    shapes.name-pool.items
    (+
      index
      (if tail?
        (array-ref shapes.shape-tail-first.items shape)
        (array-ref shapes.shape-names-first.items shape)))))

(define (normalize-append-unique!
  [out : (&mut out (__tl_dyn-array i64))]
  [items : (& items (__tl_dyn-array i64))]) : unit
  (let
    [index : i64 0]
    (while (< index (array-length items))
      (unless
        (normalize-i64-member? out (array-ref items index))
        (normalize-push-i64! (&mut out) (array-ref items index)))
      (set! index (+ index 1)))))

;; The reserved `program` lifetime (`tc-program-lifetime-id?`) and the spelling
;; of typechecking's unconstrained lifetime (`tc-unconstrained-lifetime-name`,
;; #8998), which outlive every region.
(define (normalize-program-lifetime? [name : i64]) : bool
  (and
    (>= name 0)
    (ci.intern-renderable-id? name)
    (let
      [text : String (ci.intern-str name)]
      (or
        (string.eq text "program")
        (string.eq text "\n__typelisp_unconstrained_lifetime")))))

;; A lifetime the call of a callee whose static type is a closure's chooses
;; for itself, as typechecking spells it in the published signature
;; (`tc-call-owned-lifetime-name`).
(define (normalize-call-owned-lifetime? [name : i64]) : bool
  (and
    (>= name 0)
    (ci.intern-renderable-id? name)
    (string.is-string-prefix-at
      (& (ci.intern-str name))
      "\n__typelisp_call_owned_lifetime_"
      0)))

(define (normalize-i64-member?
  [items : (& items (__tl_dyn-array i64))]
  [value : i64]) : bool
  (let
    [index : i64 0]
    (while (< index (array-length items))
      (when (= (array-ref items index) value) (return true))
      (set! index (+ index 1)))
    false))

;; The shape caches cover the typed type records below the body's type count
;; once it has a value type, and none before.
(define (normalize-shape-cache-size [state : (& state NormalizeState)]) : i64
  (if (> state.type-count normalize-first-value-type)
    state.type-count
    0))

;; Charge the record and work building `shapes` used to the body's budget.
(define (normalize-shapes-charge!
  [state : (&mut state NormalizeState)]
  [shapes : (& shapes NormalizeShapes)]) : NormalizeUnit
  (normalize-charge! state shapes.records-used shapes.work-used 0))

;; Empty shapes for `place-count` places and `cache-size` typed records, with
;; `records` and `work` of budget, of which their own cells are used (the
;; caller checks they fit before allocating them).
(define (normalize-shapes-new
  [place-count : i64]
  [cache-size : i64]
  [lender? : bool]
  [records : i64]
  [work : i64]) : NormalizeShapes
  (NormalizeShapes
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (NormalizeShapeSegs
      (normalize-i64s)
      (normalize-i64s)
      (normalize-bools)
      (normalize-i64s))
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-bools)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-bools)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-probe-table-new)
    (ast.ty-node-pool-generation-value)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-bools)
    (normalize-i64s)
    0
    (normalize-bools)
    (normalize-bools)
    (__tl_make-array i64 place-count)
    (normalize-i64s)
    (normalize-i64s)
    (normalize-bools)
    (normalize-bools)
    -1
    (normalize-no-i64s)
    (__tl_make-array i64 cache-size)
    (__tl_make-array i64 cache-size)
    -1
    lender?
    records
    work
    (normalize-shapes-base-cells place-count cache-size)
    0))

;; The cells empty shapes hold: a shape per place and two cache cells per
;; typed record. They count against the budget before anything else.
(define (normalize-shapes-base-cells [place-count : i64] [cache-size : i64]) : i64
  (+ place-count (* 2 cache-size)))

;; Shapes for every place, call and the return type, and the universal names
;; (every lifetime a parameter's or the return type names).
(define (normalize-compute-shapes!
  [state : (& state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [return-type : i64]
  [lender? : bool]) : NormalizeShapesResult
  (when
    (>
      (normalize-shapes-base-cells
        state.place-count
        (normalize-shape-cache-size state))
      (- state.limits.records state.records))
    (return
      (NormalizeShapesResult.Err (box OwnershipNormalizeFailure.Resource))))
  (let
    [shapes : NormalizeShapes
      (normalize-shapes-new
        state.place-count
        (normalize-shape-cache-size state)
        lender?
        (- state.limits.records state.records)
        (- state.limits.work state.work))]
    [place : i64 0]
    [index : i64 0]
    (when
      state.variances.incomplete?
      (return
        (NormalizeShapesResult.Err (box OwnershipNormalizeFailure.Resource))))
    (while (< place state.place-count)
      (let
        [record : i64 (array-ref state.place-typed place)]
        [through : i64 (array-ref state.place-deref place)]
        (set!
          (array-ref shapes.place-shapes place)
          (cond
            [(>= record 0)
              (try
                (normalize-typed-shape!
                  (&mut shapes)
                  (& state.variances)
                  store
                  lease
                  record
                  false))]
            [(and (>= through 0) (>= (array-ref state.place-typed through) 0))
              (try
                (normalize-typed-shape!
                  (&mut shapes)
                  (& state.variances)
                  store
                  lease
                  (array-ref state.place-typed through)
                  true))]
            [else -1])))
      (set! place (+ place 1)))
    ;; Calls: the callee signature's formal parameter and result shapes.
    (while (< index state.call-sigs.len)
      (match (typed.typed-type-value-at!
        store
        lease
        (array-ref state.call-sigs.items index))
        [(typed.TypedTypeValueResult.Ok signature)
          (match signature
            [(ast.AstType.Func params-box ret)
              (let
                [params (& (deref params-box))]
                [count : i64 (array-ref state.call-counts.items index)]
                [first : i64
                  (if (array-ref state.call-indirect.items index)
                    1
                    0)]
                [operand : i64 0]
                (while (< operand count)
                  (let
                    [shape : i64
                      (if (and
                        (>= operand first)
                        (< (- operand first) (ast.ast-type-list-len params)))
                        (try
                          (normalize-shape-add!
                            (&mut shapes)
                            (& state.variances)
                            (ast.ty-node-get
                              (ast.ast-type-list-get
                                params
                                (- operand first)
                                (ast.ast-type-id-fallback)))))
                        -1)]
                    (try (normalize-shape-call-room! (&mut shapes) false))
                    (normalize-i64s-push! (&mut shapes.call-shapes) shape)
                    (when
                      lender?
                      (normalize-bools-push!
                        (&mut shapes.call-ends)
                        (and
                          (>= shape 0)
                          (match (ast.ty-node-get
                            (ast.ast-type-list-get
                              params
                              (- operand first)
                              (ast.ast-type-id-fallback)))
                            [(ast.AstType.Invalidate _ _) true]
                            [_ false])))))
                  (set! operand (+ operand 1)))
                (let
                  [shape : i64
                    (try
                      (normalize-shape-add!
                        (&mut shapes)
                        (& state.variances)
                        (ast.ty-node-get ret)))]
                  (try (normalize-shape-call-room! (&mut shapes) true))
                  (normalize-i64s-push! (&mut shapes.call-ret-shapes) shape)
                  (when
                    lender?
                    (let
                      [result : i64 (array-ref state.call-results.items index)]
                      [actual : i64
                        (if (>= result 0)
                          (array-ref shapes.place-shapes result)
                          -1)]
                      ;; The result place is an arena `Region` head with exactly
                      ;; one position more than the signature's result: the tag
                      ;; of the arena the caller allocates the result in. The
                      ;; callee never names it; its lender is seeded at the site.
                      (normalize-bools-push!
                        (&mut shapes.call-result-tags)
                        (and
                          (>= actual 0)
                          (=
                            (array-ref shapes.lens.items actual)
                            (+ (array-ref shapes.lens.items shape) 1))
                          (match (& state.variances.lenders)
                            [(OwnershipNormalizeLenderInput.Gated inputs)
                              (>
                                (bit-and
                                  (normalize-lender-flag
                                    state
                                    (& (array-ref inputs 0))
                                    result)
                                  2)
                                0)]
                            [_ false])))))))]
            [_
              (let
                [operand : i64 0]
                (while (< operand (array-ref state.call-counts.items index))
                  (try (normalize-shape-call-room! (&mut shapes) false))
                  (normalize-i64s-push! (&mut shapes.call-shapes) -1)
                  (when
                    lender?
                    (normalize-bools-push! (&mut shapes.call-ends) false))
                  (set! operand (+ operand 1)))
                (try (normalize-shape-call-room! (&mut shapes) true))
                (normalize-i64s-push! (&mut shapes.call-ret-shapes) -1)
                (when
                  lender?
                  (normalize-bools-push! (&mut shapes.call-result-tags) false)))])]
        [(typed.TypedTypeValueResult.Err error)
          (return (normalize-shapes-typed error))])
      (set! index (+ index 1)))
    ;; The universal names: those of every parameter binder's type and the
    ;; declared return type.
    (set! index 0)
    (while (< index state.binder-count)
      (when
        (array-ref state.binders index).parameter?
        (let
          [record : i64
            (array-ref state.place-typed (array-ref state.binders index).place)]
          (when
            (>= record 0)
            (let
              [id : i64
                (try
                  (normalize-typed-shape!
                    (&mut shapes)
                    (& state.variances)
                    store
                    lease
                    record
                    false))]
              (try (normalize-shape-universal-add! (&mut shapes) id))))))
      (set! index (+ index 1)))
    (when
      (>= return-type 0)
      (let
        [id : i64
          (try
            (normalize-typed-shape!
              (&mut shapes)
              (& state.variances)
              store
              lease
              return-type
              false))]
        (set! shapes.return-shape id)
        (try (normalize-shape-universal-add! (&mut shapes) id))))
    (NormalizeShapesResult.Ok shapes)))

;; Region nodes: one per universal name (key -1), per name of a region root's
;; type (key: the root place), and per formal name of a call (key -2 - call).
;; A root whose type is unknown gets one wildcard node (name -1) standing for
;; all of its regions.
(defstruct NormalizeNodes
  (keys NormalizeI64s)
  (names NormalizeI64s)
  ;; Per place: the first node of the root's own nodes and their count.
  (place-first (__tl_dyn-array i64))
  (place-count (__tl_dyn-array i64))
  (call-first (__tl_dyn-array i64))
  (call-count (__tl_dyn-array i64))
  (universal-first i64)
  (universal-count i64)
  ;; The universal node a call's `program` region flows into, in the
  ;; liveness graph only; -1 in the other.
  (program i64)
  ;; Per place: whether it is a parameter binder. Only a parameter's (and the
  ;; return's) signature lifetimes are the universal regions; any other root
  ;; whose type spells one has regions of its own, related to them only by
  ;; the transfers that reach them, as a Rust temporary gets a fresh region.
  (parameter? (__tl_dyn-array bool))
  ;; Per place: the node of its own outer region (`normalize-outer-node`), or
  ;; -1.
  (outer (__tl_dyn-array i64)))

(define (normalize-node-add!
  [nodes : (&mut nodes NormalizeNodes)]
  [key : i64]
  [name : i64]) : unit
  (normalize-i64s-push! (&mut nodes.keys) key)
  (normalize-i64s-push! (&mut nodes.names) name))

;; The node for lifetime `name` of key `key`, or -1.
(define (normalize-node-of
  [nodes : (& nodes NormalizeNodes)]
  [shapes : (& shapes NormalizeShapes)]
  [key : i64]
  [name : i64]) : i64
  (let
    [first : i64 -1]
    [count : i64 0]
    [index : i64 0]
    (when
      (and
        (or (= key -1) (and (>= key 0) (array-ref nodes.parameter? key)))
        (normalize-i64-member? shapes.universal name))
      (while (< index nodes.universal-count)
        (when
          (= (array-ref nodes.names.items (+ nodes.universal-first index)) name)
          (return (+ nodes.universal-first index)))
        (set! index (+ index 1)))
      (return -1))
    (cond
      [(>= key 0)
        (set! first (array-ref nodes.place-first key))
        (set! count (array-ref nodes.place-count key))]
      [(<= key -2)
        (set! first (array-ref nodes.call-first (- -2 key)))
        (set! count (array-ref nodes.call-count (- -2 key)))]
      [else unit])
    (set! index 0)
    (while (< index count)
      (let
        [name-at : i64 (array-ref nodes.names.items (+ first index))]
        (when (or (= name-at name) (= name-at -1)) (return (+ first index))))
      (set! index (+ index 1)))
    -1))

;; With `share?` a parameter's signature lifetimes are the universal nodes
;; every parameter and the return share; without it each parameter has nodes
;; of its own and only the return's are universal.
(define (normalize-build-nodes
  [state : (& state NormalizeState)]
  [shapes : (& shapes NormalizeShapes)]
  [share? : bool]) : NormalizeNodes
  (let
    [nodes : NormalizeNodes
      (NormalizeNodes
        (normalize-i64s)
        (normalize-i64s)
        (__tl_make-array i64 state.place-count)
        (__tl_make-array i64 state.place-count)
        (__tl_make-array i64 state.call-sigs.len)
        (__tl_make-array i64 state.call-sigs.len)
        0
        0
        -1
        (__tl_make-array bool state.place-count)
        (normalize-filled-i64s state.place-count -1))]
    [index : i64 0]
    (while (< index state.binder-count)
      (when
        (and share? (array-ref state.binders index).parameter?)
        (set!
          (array-ref nodes.parameter? (array-ref state.binders index).place)
          true))
      (set! index (+ index 1)))
    ;; `program` outlives every region (Rust's `'static`): in the liveness
    ;; graph one more universal node, of no name a type spells, stands for it
    ;; (`normalize-region-edges`).
    (when
      share?
      (set! nodes.program 0)
      (normalize-node-add! (&mut nodes) -1 -2))
    (set! index 0)
    (while (< index (array-length shapes.universal))
      (normalize-node-add! (&mut nodes) -1 (array-ref shapes.universal index))
      (set! index (+ index 1)))
    (set! nodes.universal-count nodes.keys.len)
    (set! index 0)
    (while (< index state.place-count)
      (set! (array-ref nodes.place-first index) nodes.keys.len)
      (when
        (and
          (< (own.ownership-parent (& (array-ref state.body.places index))) 0)
          (< (array-ref state.region-roots index) 0))
        (let
          [shape : i64 (array-ref shapes.place-shapes index)]
          (if (< shape 0)
            (when
              (!= (normalize-reference-kind state index) 0)
              (normalize-node-add! (&mut nodes) index -1))
            ;; A shape without names adds none.
            (when
              (> (array-ref shapes.lens.items shape) 0)
              (let
                [count : i64 (normalize-shape-name-count shapes shape false)]
                [at : i64 0]
                (while (< at count)
                  (let
                    [name : i64 (normalize-shape-name-at shapes shape false at)]
                    (unless
                      (and
                        (array-ref nodes.parameter? index)
                        (normalize-i64-member? shapes.universal name))
                      (normalize-node-add! (&mut nodes) index name)))
                  (set! at (+ at 1)))
                (when
                  (normalize-outer-node? state shapes index shape)
                  (set! (array-ref nodes.outer index) nodes.keys.len)
                  (normalize-node-add!
                    (&mut nodes)
                    index
                    normalize-outer-node-name)))))))
      (set!
        (array-ref nodes.place-count index)
        (- nodes.keys.len (array-ref nodes.place-first index)))
      (set! index (+ index 1)))
    (set! index 0)
    (while (< index state.call-sigs.len)
      ;; One node per distinct name of the call's formal and result shapes,
      ;; in first-occurrence order.
      (let
        [operand : i64 0]
        (set! (array-ref nodes.call-first index) nodes.keys.len)
        (while (<= operand (array-ref state.call-counts.items index))
          (normalize-call-nodes-add!
            (&mut nodes)
            shapes
            index
            (if (< operand (array-ref state.call-counts.items index))
              (array-ref
                shapes.call-shapes.items
                (+ (array-ref state.call-starts.items index) operand))
              (array-ref shapes.call-ret-shapes.items index)))
          (set! operand (+ operand 1)))
        (set!
          (array-ref nodes.call-count index)
          (- nodes.keys.len (array-ref nodes.call-first index))))
      (set! index (+ index 1)))
    nodes))

;; The outer region of a reference the body forms itself (#10447). Typing names
;; a borrow's region after the reference or view it goes through:
;; `(&mut (deref q))` of `q : (&mut r (Pay r))` is typed `(&mut r (Pay r))`,
;; and so is a binder or temporary holding it. A root's regions are one node
;; per name, so the borrow's own loan, issued into its outer region, would sit
;; in the node of the invariant `Pay r` too, related both ways with `q`'s
;; `r`: every later use of `q` would keep it live. In Rust the borrow's region
;; is a fresh `'a` bounded by `'r` (`&'a mut Pay<'r>`), as every local's type
;; regions are inference variables. Such a root (`normalize-outer-node?`)
;; gets one more node for its outer position, of a name no type spells: its
;; loans are issued there (`normalize-outer-nodes`); it is related at that
;; position only (`normalize-relate-heads!`, a reborrow's and borrow's outer
;; position), every relation of all its root's nodes includes it
;; (`normalize-key-nodes-into!`), and the regions under it outlive it
;; (`normalize-shape-outlives!`). Its loans reach `r` where it flows into a
;; position named `r` again (a return at `r`, a parameter `(&mut s (Pay s))`,
;; a store into an `r` field), as `'a` = `'r` does. The arena lender lane
;; keeps one node per name.
(define normalize-outer-node-name : i64
  -3)

;; Whether root `place` of shape `shape` gets an outer node: a reference, or
;; a view (a value read through a reference, typed with that reference's
;; region tag), whose outer name is a named region other than `program` and
;; recurs in its type, outside the lender lane, and not a parameter or a
;; lambda's capture, whose regions the signature or the enclosing body fixes.
;; A match's view of `om.slot` through `om : (&mut r (Outer r))` is typed
;; `Slot r` under the tag `r`: without its own outer node its loan would sit in
;; the node of the invariant `r` and stay live while `om` is (#10496).
(define (normalize-outer-node?
  [state : (& state NormalizeState)]
  [shapes : (& shapes NormalizeShapes)]
  [place : i64]
  [shape : i64]) : bool
  (let
    [slot : i64 (normalize-binder-of state place)]
    [index : i64 0]
    [recurs? : bool false]
    (when
      (or
        shapes.lender?
        (< shape 0)
        (not
          (or
            (array-ref shapes.references.items shape)
            (array-ref shapes.views.items shape)))
        (< (array-ref shapes.lens.items shape) 2)
        (and
          (> slot 0)
          (or
            (array-ref state.binders (- slot 1)).parameter?
            (= (array-ref state.binders (- slot 1)).owner 8))))
      (return false))
    (let
      [first : i64 (normalize-shape-first shapes shape)]
      (when (or (< first 0) (normalize-program-lifetime? first)) (return false))
      (while (< index (normalize-shape-name-count shapes shape true))
        (when
          (= (normalize-shape-name-at shapes shape true index) first)
          (set! recurs? true))
        (set! index (+ index 1)))
      recurs?)))

;; The outer node of `place` (`normalize-outer-node?`) when it is that root
;; itself, not a part or a referent reached through it, or -1.
(define (normalize-outer-node
  [state : (& state NormalizeState)]
  [nodes : (& nodes NormalizeNodes)]
  [place : i64]) : i64
  (if (and
    (>= place 0)
    (< place (array-length nodes.outer))
    (< (own.ownership-parent (& (array-ref state.body.places place))) 0)
    (< (array-ref state.region-roots place) 0))
    (array-ref nodes.outer place)
    -1))

;; Add call `call`'s nodes for the names of shape `shape` it lacks.
(define (normalize-call-nodes-add!
  [nodes : (&mut nodes NormalizeNodes)]
  [shapes : (& shapes NormalizeShapes)]
  [call : i64]
  [shape : i64]) : unit
  (let
    [count : i64 (normalize-shape-name-count shapes shape false)]
    [first : i64 (array-ref nodes.call-first call)]
    [at : i64 0]
    (while (< at count)
      (let
        [name : i64 (normalize-shape-name-at shapes shape false at)]
        [seen : bool false]
        [scan : i64 first]
        (while (and (not seen) (< scan nodes.keys.len))
          (when (= (array-ref nodes.names.items scan) name) (set! seen true))
          (set! scan (+ scan 1)))
        (unless seen (normalize-node-add! nodes (- -2 call) name)))
      (set! at (+ at 1)))))

;; Region edges: `from -> to` means the loans of `from` flow into `to`.
(defstruct NormalizeRegionEdges
  (from NormalizeI64s)
  (to NormalizeI64s)
  ;; At most `limit` edges are built (the work budget left); past it the
  ;; graph is `exhausted` and the body fails closed.
  (limit i64)
  (exhausted bool)
  ;; An outlives edge (a reborrow's from the reference it went through, a
  ;; well-formedness one): it keeps those loans live, but they are not where
  ;; the target points.
  (outlives NormalizeBools)
  ;; `work` is the other work the graph took (comparing shapes, probing and
  ;; copying), counted against `limit` with the edges; `records` is the
  ;; backing cells it allocated, at most `records-limit` (#9584).
  (work i64)
  (records i64)
  (records-limit i64)
  ;; A DAG shape's few positions, relating it with a flat one.
  (scratch-names NormalizeI64s)
  (scratch-invs NormalizeBools))

;; No edges yet, with `limit` work and `records-limit` cells left.
(define (normalize-region-edges-empty [limit : i64] [records-limit : i64]) : NormalizeRegionEdges
  (NormalizeRegionEdges
    (normalize-i64s)
    (normalize-i64s)
    limit
    (< records-limit 0)
    (normalize-bools)
    0
    0
    records-limit
    (normalize-i64s)
    (normalize-bools)))

;; Spend `records` cells and `work` steps of the graph's budget, before the
;; allocation or traversal they pay for; false (and the graph exhausted) when
;; they do not fit or it is exhausted already.
(define (normalize-edges-charge!
  [edges : (&mut edges NormalizeRegionEdges)]
  [records : i64]
  [work : i64]) : bool
  (if (and
    (>= records 0)
    (>= work 0)
    (not edges.exhausted)
    (<= work (- edges.limit (+ edges.from.len edges.work)))
    (<= records (- edges.records-limit edges.records)))
    (begin
      (set! edges.work (+ edges.work work))
      (set! edges.records (+ edges.records records))
      true)
    (begin
      (set! edges.exhausted true)
      false)))

;; Charge `count` pushes on a column of `len` cells and capacity `cap`.
(define (normalize-edges-column!
  [edges : (&mut edges NormalizeRegionEdges)]
  [len : i64]
  [cap : i64]
  [count : i64]) : bool
  (let
    [cells : i64 (normalize-pushes-cells len cap count)]
    (and (>= cells 0) (normalize-edges-charge! edges cells cells))))

;; The work the graph has left.
(define (normalize-edges-work-left [edges : (& edges NormalizeRegionEdges)]) : i64
  (- edges.limit (+ edges.from.len edges.work)))

;; `key`'s value in `table` (or `fallback`), its probes charged to the graph.
(define (normalize-edges-table-get!
  [edges : (&mut edges NormalizeRegionEdges)]
  [table : (&mut table NormalizeProbeTable)]
  [key : i64]
  [fallback : i64]) : i64
  (if edges.exhausted
    fallback
    (let
      [value : i64
        (normalize-probe-table-get!
          table
          key
          fallback
          (normalize-edges-work-left edges))]
      ;; The probes taken are spent even when the lookup stopped short.
      (if (and
        (normalize-edges-charge! edges 0 table.probes)
        (not table.stopped))
        value
        (begin
          (set! edges.exhausted true)
          fallback)))))

;; Set `key` to `value` in `table`: its growth (cells before allocating, then
;; the reinsertion probes) and its probes are charged; false (and the graph
;; exhausted) when they do not fit.
(define (normalize-edges-table-put!
  [edges : (&mut edges NormalizeRegionEdges)]
  [table : (&mut table NormalizeProbeTable)]
  [key : i64]
  [value : i64]) : bool
  (let
    [growth : i64 (normalize-probe-table-growth table)]
    (when
      (> growth 0)
      (unless
        (normalize-edges-charge!
          edges
          (normalize-probe-table-cells growth)
          growth)
        (return false))
      (normalize-probe-table-grow!
        table
        growth
        (normalize-edges-work-left edges))
      (unless
        (and (normalize-edges-charge! edges 0 table.probes) (not table.stopped))
        (set! edges.exhausted true)
        (return false)))
    (normalize-probe-table-put!
      table
      key
      value
      (normalize-edges-work-left edges))
    (if (and (normalize-edges-charge! edges 0 table.probes) (not table.stopped))
      true
      (begin
        (set! edges.exhausted true)
        false))))

(define (normalize-region-edge!
  [edges : (&mut edges NormalizeRegionEdges)]
  [from : i64]
  [to : i64]) : unit
  (normalize-region-edge-kind! edges from to false))

(define (normalize-region-edge-kind!
  [edges : (&mut edges NormalizeRegionEdges)]
  [from : i64]
  [to : i64]
  [outlives? : bool]) : unit
  (when
    (and (>= from 0) (>= to 0) (!= from to) (not edges.exhausted))
    ;; The edge itself counts against `limit` (`from.len`); its three
    ;; lockstep columns' growth is charged first. An edge that is not
    ;; pushed exhausts the graph: it is never dropped silently.
    (let
      [cells : i64
        (*
          3
          (normalize-pushes-cells
            edges.from.len
            (array-length edges.from.items)
            1))]
      (if (and
        (>= cells 0)
        (normalize-edges-charge! edges cells cells)
        (< (+ edges.from.len edges.work) edges.limit))
        (begin
          (normalize-i64s-push! (&mut edges.from) from)
          (normalize-i64s-push! (&mut edges.to) to)
          (normalize-bools-push! (&mut edges.outlives) outlives?))
        (set! edges.exhausted true)))))

;; Spend `work` steps of the edge budget; past it the graph is exhausted.
(define (normalize-edges-work!
  [edges : (&mut edges NormalizeRegionEdges)]
  [work : i64]) : bool
  (normalize-edges-charge! edges 0 work))

;; Every node of key `key` (a root's own, a call's, or for -1 the universal
;; nodes), into `out`.
(define (normalize-key-nodes-into!
  [nodes : (& nodes NormalizeNodes)]
  [shapes : (& shapes NormalizeShapes)]
  [key : i64]
  [shape : i64]
  [out : (&mut out (__tl_dyn-array i64))]) : unit
  (let
    [index : i64 0]
    (cond
      [(>= key 0)
        (while (< index (array-ref nodes.place-count key))
          (normalize-push-i64!
            (&mut out)
            (+ (array-ref nodes.place-first key) index))
          (set! index (+ index 1)))]
      [(<= key -2)
        (while (< index (array-ref nodes.call-count (- -2 key)))
          (normalize-push-i64!
            (&mut out)
            (+ (array-ref nodes.call-first (- -2 key)) index))
          (set! index (+ index 1)))]
      [else unit])
    ;; The universal names this shape mentions, for the return (key -1) and a
    ;; parameter's own regions.
    (when
      (and
        (>= shape 0)
        (or (= key -1) (and (>= key 0) (array-ref nodes.parameter? key))))
      (set! index 0)
      (while (< index (normalize-shape-name-count shapes shape false))
        (let
          [node : i64
            (normalize-node-of
              nodes
              shapes
              -1
              (normalize-shape-name-at shapes shape false index))]
          (when
            (and (>= node 0) (not (normalize-i64-member? out node)))
            (normalize-push-i64! (&mut out) node)))
        (set! index (+ index 1))))))

;; An indirect call's callee value (root `root`, shape `shape`): its regions,
;; a closure's captures, relate both ways with every region of the call's
;; signature instance `key` that the call does not choose for itself
;; (`normalize-call-owned-lifetime?`). A chosen one is bound by the callee's
;; own parameter types, so its checked body can neither keep an argument of
;; that lifetime in a capture nor hand a capture out under it. When the
;; operand is a borrow of the closure, its own outer region (the borrow's
;; loan) is left out: its outer node `head` (`normalize-outer-node`) and the
;; node of its outer name.
(define (normalize-relate-callee!
  [edges : (&mut edges NormalizeRegionEdges)]
  [nodes : (& nodes NormalizeNodes)]
  [shapes : (& shapes NormalizeShapes)]
  [root : i64]
  [shape : i64]
  [head : i64]
  [key : i64]) : unit
  (let
    [callee : (__tl_dyn-array i64) (normalize-no-i64s)]
    [call : (__tl_dyn-array i64) (normalize-no-i64s)]
    [outer : i64
      (if (and
        (>= shape 0)
        (array-ref shapes.references.items shape)
        (> (array-ref shapes.lens.items shape) 0))
        (normalize-node-of
          nodes
          shapes
          root
          (normalize-shape-first shapes shape))
        -1)]
    [i : i64 0]
    (normalize-key-nodes-into! nodes shapes root shape (&mut callee))
    (normalize-key-nodes-into! nodes shapes key -1 (&mut call))
    (while (and (< i (array-length callee)) (not edges.exhausted))
      (unless
        (or (= (array-ref callee i) outer) (= (array-ref callee i) head))
        (let
          [j : i64 0]
          (while (< j (array-length call))
            (unless
              (normalize-call-owned-lifetime?
                (array-ref nodes.names.items (array-ref call j)))
              (normalize-region-edge!
                edges
                (array-ref callee i)
                (array-ref call j))
              (normalize-region-edge!
                edges
                (array-ref call j)
                (array-ref callee i)))
            (set! j (+ j 1)))))
      (set! i (+ i 1)))))

;; Relate every node of one side with every node of the other, both ways: a
;; transfer whose shapes do not line up.
(define (normalize-relate-all!
  [edges : (&mut edges NormalizeRegionEdges)]
  [nodes : (& nodes NormalizeNodes)]
  [shapes : (& shapes NormalizeShapes)]
  [from-key : i64]
  [from-shape : i64]
  [to-key : i64]
  [to-shape : i64]) : unit
  (let
    [left : (__tl_dyn-array i64) (normalize-no-i64s)]
    [right : (__tl_dyn-array i64) (normalize-no-i64s)]
    [i : i64 0]
    (normalize-key-nodes-into! nodes shapes from-key from-shape (&mut left))
    (normalize-key-nodes-into! nodes shapes to-key to-shape (&mut right))
    (while (and (< i (array-length left)) (not edges.exhausted))
      (let
        [j : i64 0]
        (while (< j (array-length right))
          (normalize-region-edge! edges (array-ref left i) (array-ref right j))
          (normalize-region-edge! edges (array-ref right j) (array-ref left i))
          (set! j (+ j 1))))
      (set! i (+ i 1)))))

;; The distinct (from name, to name, from invariance) triples of two aligned
;; shapes, in first-occurrence order, and whether any aligned positions
;; differ in invariance. Stacks hold nodes (ids) and leaves (`-2 - segment`).
(defstruct NormalizeZip
  (from NormalizeI64s)
  (to NormalizeI64s)
  (inv NormalizeBools)
  (mismatch bool)
  ;; (from name, to name) to a bit per invariance seen.
  (seen NormalizeProbeTable)
  ;; Node pairs already zipped from aligned starts.
  (pairs NormalizeProbeTable))

;; Replace stack `stack`'s top node with its canonical node.
(define (normalize-zip-canon!
  [shapes : (& shapes NormalizeShapes)]
  [stack : (&mut stack NormalizeI64s)]) : unit
  (let
    [top : i64 (array-ref stack.items (- stack.len 1))]
    (when
      (>= top 0)
      (set!
        (array-ref stack.items (- stack.len 1))
        (array-ref shapes.node-canon.items top)))))

(define (normalize-zip-item-len
  [shapes : (& shapes NormalizeShapes)]
  [item : i64]) : i64
  (if (< item 0)
    1
    (array-ref shapes.node-len.items item)))

;; Replace the top node of `stack` with its segments, once their charge fits.
(define (normalize-zip-expand!
  [shapes : (& shapes NormalizeShapes)]
  [edges : (&mut edges NormalizeRegionEdges)]
  [stack : (&mut stack NormalizeI64s)]) : unit
  (let
    [node : i64 (array-ref stack.items (- stack.len 1))]
    [first : i64 (array-ref shapes.node-seg-first.items node)]
    [index : i64 (array-ref shapes.node-seg-count.items node)]
    (when
      (and
        (normalize-edges-work! edges index)
        (normalize-edges-column!
          edges
          (- stack.len 1)
          (array-length stack.items)
          index))
      (set! stack.len (- stack.len 1))
      (while (> index 0)
        (set! index (- index 1))
        (let
          [child : i64 (array-ref shapes.seg-child.items (+ first index))]
          (normalize-i64s-push!
            stack
            (if (< child 0)
              (- -2 (+ first index))
              child)))))))

;; Drop the first position of the run `stack` holds.
(define (normalize-zip-drop!
  [shapes : (& shapes NormalizeShapes)]
  [edges : (&mut edges NormalizeRegionEdges)]
  [stack : (&mut stack NormalizeI64s)]) : unit
  (while (and (> stack.len 0) (normalize-edges-work! edges 1))
    (let
      [top : i64 (array-ref stack.items (- stack.len 1))]
      (cond
        [(< top 0)
          (set! stack.len (- stack.len 1))
          (return unit)]
        [(= (array-ref shapes.node-len.items top) 0)
          (set! stack.len (- stack.len 1))]
        [else (normalize-zip-expand! shapes edges stack)]))))

;; Record triple (from, to, inv?) unless seen, once its charge fits.
(define (normalize-zip-add!
  [edges : (&mut edges NormalizeRegionEdges)]
  [zip : (&mut zip NormalizeZip)]
  [from : i64]
  [to : i64]
  [inv? : bool]) : unit
  (let
    [bit : i64
      (if inv?
        2
        1)]
    [key : i64
      (if (and (>= from -1) (>= to -1) (< from 1073741823) (< to 1073741823))
        (+ (* (+ from 1) 1073741824) (+ to 1))
        -1)]
    [seen : i64
      (if (< key 0)
        0
        (normalize-edges-table-get! edges (&mut zip.seen) key 0))]
    [count : i64 zip.from.len]
    (when
      (and
        (normalize-edges-work! edges 1)
        (or (< key 0) (= (bit-and seen bit) 0))
        (normalize-edges-column! edges count (array-length zip.from.items) 1)
        (normalize-edges-column! edges count (array-length zip.to.items) 1)
        (normalize-edges-column! edges count (array-length zip.inv.items) 1)
        (or
          (< key 0)
          (normalize-edges-table-put!
            edges
            (&mut zip.seen)
            key
            (bit-or seen bit))))
      (normalize-i64s-push! (&mut zip.from) from)
      (normalize-i64s-push! (&mut zip.to) to)
      (normalize-bools-push! (&mut zip.inv) inv?))))

;; Zip shapes rooted at `from-root` and `to-root` (-1: none), past their first
;; `from-skip` and `to-skip` positions; their remaining lengths are equal. Two
;; aligned starts of one node give its rows; two aligned nodes of equal length
;; are zipped once. Every step, probe and allocation is charged to the edge
;; budget first; once it is exhausted the zip stops (and the body fails
;; closed).
(define (normalize-shape-zip!
  [edges : (&mut edges NormalizeRegionEdges)]
  [shapes : (& shapes NormalizeShapes)]
  [from-root : i64]
  [from-skip : i64]
  [to-root : i64]
  [to-skip : i64]) : NormalizeZip
  (let
    [zip : NormalizeZip
      (NormalizeZip
        (normalize-i64s)
        (normalize-i64s)
        (normalize-bools)
        false
        (normalize-probe-table-new)
        (normalize-probe-table-new))]
    [a : NormalizeI64s (normalize-i64s)]
    [b : NormalizeI64s (normalize-i64s)]
    (when
      (and
        (normalize-edges-charge! edges 0 2)
        (normalize-edges-column! edges 0 0 1)
        (normalize-edges-column! edges 0 0 1))
      (when (>= from-root 0) (normalize-i64s-push! (&mut a) from-root))
      (when (>= to-root 0) (normalize-i64s-push! (&mut b) to-root))
      (when (> from-skip 0) (normalize-zip-drop! shapes edges (&mut a)))
      (when (> to-skip 0) (normalize-zip-drop! shapes edges (&mut b))))
    (while (and (> a.len 0) (> b.len 0) (normalize-edges-work! edges 1))
      (normalize-zip-canon! shapes (&mut a))
      (normalize-zip-canon! shapes (&mut b))
      (let
        [ta : i64 (array-ref a.items (- a.len 1))]
        [tb : i64 (array-ref b.items (- b.len 1))]
        [la : i64 (normalize-zip-item-len shapes ta)]
        [lb : i64 (normalize-zip-item-len shapes tb)]
        (cond
          [(= la 0) (set! a.len (- a.len 1))]
          [(= lb 0) (set! b.len (- b.len 1))]
          [(and (< ta 0) (< tb 0))
            (set! a.len (- a.len 1))
            (set! b.len (- b.len 1))
            (let
              [fs : i64 (- -2 ta)]
              [ts : i64 (- -2 tb)]
              (when
                (!=
                  (array-ref shapes.seg-inv.items fs)
                  (array-ref shapes.seg-inv.items ts))
                (set! zip.mismatch true))
              (normalize-zip-add!
                edges
                (&mut zip)
                (array-ref shapes.seg-name.items fs)
                (array-ref shapes.seg-name.items ts)
                (array-ref shapes.seg-inv.items fs)))]
          [(and (>= ta 0) (= ta tb))
            (set! a.len (- a.len 1))
            (set! b.len (- b.len 1))
            (let
              [first : i64 (array-ref shapes.node-rows-first.items ta)]
              [count : i64 (array-ref shapes.node-rows-count.items ta)]
              [index : i64 0]
              (while (and (< index count) (not edges.exhausted))
                (let
                  [name : i64 (array-ref shapes.row-pool.items (+ first index))]
                  (normalize-zip-add!
                    edges
                    (&mut zip)
                    name
                    name
                    (array-ref shapes.row-invs.items (+ first index))))
                (set! index (+ index 1))))]
          [(and (>= ta 0) (>= tb 0) (= la lb))
            (let
              [key : i64 (+ (* ta 2147483648) tb)]
              (if (>
                (normalize-edges-table-get! edges (&mut zip.pairs) key 0)
                0)
                (begin
                  (set! a.len (- a.len 1))
                  (set! b.len (- b.len 1)))
                (when
                  (and
                    (not edges.exhausted)
                    (normalize-edges-table-put! edges (&mut zip.pairs) key 1))
                  (normalize-zip-expand! shapes edges (&mut a))
                  (normalize-zip-expand! shapes edges (&mut b)))))]
          [(or (< ta 0) (and (>= tb 0) (> lb la)))
            (normalize-zip-expand! shapes edges (&mut b))]
          [else (normalize-zip-expand! shapes edges (&mut a))])))
    zip))

;; The name at position `at` (0 or 1) of shape `shape`, or -2 when it is not
;; laid out flat past the first.
(define (normalize-shape-name-at-position
  [shapes : (& shapes NormalizeShapes)]
  [shape : i64]
  [at : i64]) : i64
  (cond
    [(or (< shape 0) (<= (array-ref shapes.lens.items shape) at)) -2]
    [(= at 0) (normalize-shape-first shapes shape)]
    [(normalize-shape-flat? shapes shape)
      (array-ref
        shapes.flat-names.items
        (+ (array-ref shapes.flat-first.items shape) at))]
    [else -2]))

;; Into `out`: the node of key `key` at position `skip` of shape `shape` that
;; `normalize-relate!` pairs with the other side's first position, that is,
;; `head` (an outer node, `normalize-outer-node`) when `skip` is 0, else the
;; node of the name there; when that name is not known, every node of the key
;; but its outer one (relating them all is what a transfer that does not line
;; up does).
(define (normalize-head-nodes-into!
  [nodes : (& nodes NormalizeNodes)]
  [shapes : (& shapes NormalizeShapes)]
  [key : i64]
  [shape : i64]
  [skip : i64]
  [head : i64]
  [out : (&mut out (__tl_dyn-array i64))]) : unit
  (if (and (>= head 0) (= skip 0))
    (normalize-push-i64! out head)
    (let
      [name : i64 (normalize-shape-name-at-position shapes shape skip)]
      [node : i64
        (if (= name -2)
          -1
          (normalize-node-of nodes shapes key name))]
      (if (>= node 0)
        (normalize-push-i64! out node)
        (let
          [all : (__tl_dyn-array i64) (normalize-no-i64s)]
          [index : i64 0]
          (normalize-key-nodes-into! nodes shapes key shape (&mut all))
          (while (< index (array-length all))
            (unless
              (= (array-ref all index) head)
              (normalize-push-i64! out (array-ref all index)))
            (set! index (+ index 1))))))))

;; `normalize-relate!`, where a side may have an outer node at its first
;; related position (`from-head`, `to-head`; -1 for none,
;; `normalize-outer-node?`): that node, not the node of the position's name,
;; is the position. It is covariant, the outer region of a reference: its
;; edges flow from -> to (both ways when `both?`), and the positions after it
;; relate as before. Where the DAG zip cannot skip that far (it skips one
;; position) the first positions also relate by name, as without the outer
;; node: more edges, never fewer. Shapes that do not line up relate every
;; node, the outer ones included (`normalize-relate-all!`).
(define (normalize-relate-heads!
  [edges : (&mut edges NormalizeRegionEdges)]
  [nodes : (& nodes NormalizeNodes)]
  [shapes : (& shapes NormalizeShapes)]
  [from-key : i64]
  [from-shape : i64]
  [from-skip : i64]
  [from-head : i64]
  [to-key : i64]
  [to-shape : i64]
  [to-skip : i64]
  [to-head : i64]
  [both? : bool]) : unit
  (if (and
    (or
      (and (>= from-head 0) (= from-skip 0))
      (and (>= to-head 0) (= to-skip 0)))
    (>= from-shape 0)
    (>= to-shape 0)
    (> (- (array-ref shapes.lens.items from-shape) from-skip) 0)
    (=
      (- (array-ref shapes.lens.items from-shape) from-skip)
      (- (array-ref shapes.lens.items to-shape) to-skip)))
    (let
      [left : (__tl_dyn-array i64) (normalize-no-i64s)]
      [right : (__tl_dyn-array i64) (normalize-no-i64s)]
      [i : i64 0]
      (normalize-head-nodes-into!
        nodes
        shapes
        from-key
        from-shape
        from-skip
        from-head
        (&mut left))
      (normalize-head-nodes-into!
        nodes
        shapes
        to-key
        to-shape
        to-skip
        to-head
        (&mut right))
      (while (and (< i (array-length left)) (not edges.exhausted))
        (let
          [j : i64 0]
          (while (< j (array-length right))
            (normalize-region-edge!
              edges
              (array-ref left i)
              (array-ref right j))
            (when
              both?
              (normalize-region-edge!
                edges
                (array-ref right j)
                (array-ref left i)))
            (set! j (+ j 1))))
        (set! i (+ i 1)))
      (if (and
        (or (= from-skip 0) (normalize-shape-flat? shapes from-shape))
        (or (= to-skip 0) (normalize-shape-flat? shapes to-shape)))
        (normalize-relate!
          edges
          nodes
          shapes
          from-key
          from-shape
          (+ from-skip 1)
          to-key
          to-shape
          (+ to-skip 1)
          both?)
        (normalize-relate!
          edges
          nodes
          shapes
          from-key
          from-shape
          from-skip
          to-key
          to-shape
          to-skip
          both?)))
    (normalize-relate!
      edges
      nodes
      shapes
      from-key
      from-shape
      from-skip
      to-key
      to-shape
      to-skip
      both?)))

;; Relate shape `from-shape` (positions from `from-skip` on) of key `from-key`
;; with `to-shape` (from `to-skip`) of `to-key`, position by position: a
;; covariant position flows from -> to, an invariant one both ways
;; (`both?` forces both ways: an identity). Shapes that do not line up
;; relate everything both ways.
(define (normalize-relate!
  [edges : (&mut edges NormalizeRegionEdges)]
  [nodes : (& nodes NormalizeNodes)]
  [shapes : (& shapes NormalizeShapes)]
  [from-key : i64]
  [from-shape : i64]
  [from-skip : i64]
  [to-key : i64]
  [to-shape : i64]
  [to-skip : i64]
  [both? : bool]) : unit
  (if (or
    (< from-shape 0)
    (< to-shape 0)
    (!=
      (- (array-ref shapes.lens.items from-shape) from-skip)
      (- (array-ref shapes.lens.items to-shape) to-skip)))
    (normalize-relate-all!
      edges
      nodes
      shapes
      from-key
      from-shape
      to-key
      to-shape)
    ;; An identity relates each position both ways whatever its variance (a
    ;; borrow's referent is invariant under `&mut` where the borrowed place
    ;; may be covariant); a directed transfer whose variances differ is two
    ;; different types. Each position's edges depend only on its names and
    ;; invariance, so the distinct triples add every distinct edge, in the
    ;; order of their first positions. No position adds nothing; one node on
    ;; both sides gives its rows, and a single position each its triple,
    ;; without a zip.
    (let
      [count : i64 (- (array-ref shapes.lens.items from-shape) from-skip)]
      (when (<= count 0) (return unit))
      (when
        (or edges.exhausted (not (normalize-edges-work! edges 1)))
        (return unit))
      (let
        [from-root : i64 (normalize-shape-root shapes from-shape)]
        [to-root : i64 (normalize-shape-root shapes to-shape)]
        [from-flat? : bool (normalize-shape-flat? shapes from-shape)]
        [to-flat? : bool (normalize-shape-flat? shapes to-shape)]
        (cond
          [(and from-flat? to-flat?)
            (normalize-relate-flat!
              edges
              nodes
              shapes
              from-key
              from-shape
              to-key
              to-shape
              (& shapes.flat-names.items)
              (& shapes.flat-invs.items)
              (+ (array-ref shapes.flat-first.items from-shape) from-skip)
              (& shapes.flat-names.items)
              (& shapes.flat-invs.items)
              (+ (array-ref shapes.flat-first.items to-shape) to-skip)
              count
              both?)]
          ;; A borrow's skipped position can pair a flat shape with a DAG one
          ;; one position longer: lay the DAG's few positions out.
          [from-flat?
            (normalize-flat-scratch! edges shapes to-root to-skip)
            ;; The scratch is copied out of `edges`: charge both copies
            ;; first, and stop if laying it out or the charge exhausted.
            (when
              (or
                edges.exhausted
                (not
                  (normalize-edges-charge!
                    edges
                    (normalize-scratch-copy-cells edges)
                    (normalize-scratch-copy-cells edges))))
              (return unit))
            (let
              [names : (__tl_dyn-array i64)
                (normalize-clone-i64-array (& edges.scratch-names.items))]
              [invs : (__tl_dyn-array bool)
                (normalize-clone-bool-array (& edges.scratch-invs.items))]
              (normalize-relate-flat!
                edges
                nodes
                shapes
                from-key
                from-shape
                to-key
                to-shape
                (& shapes.flat-names.items)
                (& shapes.flat-invs.items)
                (+ (array-ref shapes.flat-first.items from-shape) from-skip)
                (& names)
                (& invs)
                0
                count
                both?))]
          [to-flat?
            (normalize-flat-scratch! edges shapes from-root from-skip)
            ;; The scratch is copied out of `edges`: charge both copies
            ;; first, and stop if laying it out or the charge exhausted.
            (when
              (or
                edges.exhausted
                (not
                  (normalize-edges-charge!
                    edges
                    (normalize-scratch-copy-cells edges)
                    (normalize-scratch-copy-cells edges))))
              (return unit))
            (let
              [names : (__tl_dyn-array i64)
                (normalize-clone-i64-array (& edges.scratch-names.items))]
              [invs : (__tl_dyn-array bool)
                (normalize-clone-bool-array (& edges.scratch-invs.items))]
              (normalize-relate-flat!
                edges
                nodes
                shapes
                from-key
                from-shape
                to-key
                to-shape
                (& names)
                (& invs)
                0
                (& shapes.flat-names.items)
                (& shapes.flat-invs.items)
                (+ (array-ref shapes.flat-first.items to-shape) to-skip)
                count
                both?))]
          [(and
              (= from-skip 0)
              (= to-skip 0)
              (=
                (array-ref shapes.node-canon.items from-root)
                (array-ref shapes.node-canon.items to-root)))
            (let
              [canon : i64 (array-ref shapes.node-canon.items from-root)]
              [first : i64 (array-ref shapes.node-rows-first.items canon)]
              [rows : i64 (array-ref shapes.node-rows-count.items canon)]
              [index : i64 0]
              (while (and (< index rows) (normalize-edges-work! edges 1))
                (let
                  [name : i64 (array-ref shapes.row-pool.items (+ first index))]
                  (normalize-relate-triple!
                    edges
                    nodes
                    shapes
                    from-key
                    from-shape
                    to-key
                    to-shape
                    name
                    name
                    (or both? (array-ref shapes.row-invs.items (+ first index)))))
                (set! index (+ index 1))))]
          [(and (= count 1) (= from-skip 0) (= to-skip 0))
            ;; One position each: its row is its node's only row.
            (let
              [from-row : i64
                (array-ref shapes.node-rows-first.items from-root)]
              [to-row : i64 (array-ref shapes.node-rows-first.items to-root)]
              [from-name : i64 (array-ref shapes.row-pool.items from-row)]
              [to-name : i64 (array-ref shapes.row-pool.items to-row)]
              [from-inv? : bool (array-ref shapes.row-invs.items from-row)]
              [to-inv? : bool (array-ref shapes.row-invs.items to-row)]
              (if (and (not both?) (!= from-inv? to-inv?))
                (normalize-relate-all!
                  edges
                  nodes
                  shapes
                  from-key
                  from-shape
                  to-key
                  to-shape)
                (normalize-relate-triple!
                  edges
                  nodes
                  shapes
                  from-key
                  from-shape
                  to-key
                  to-shape
                  from-name
                  to-name
                  (or both? from-inv?))))]
          [else
            (let
              [zip : NormalizeZip
                (normalize-shape-zip!
                  edges
                  shapes
                  from-root
                  from-skip
                  to-root
                  to-skip)]
              [index : i64 0]
              (cond
                [edges.exhausted unit]
                [(and (not both?) zip.mismatch)
                  (normalize-relate-all!
                    edges
                    nodes
                    shapes
                    from-key
                    from-shape
                    to-key
                    to-shape)]
                [else
                  (while (< index zip.from.len)
                    (normalize-relate-triple!
                      edges
                      nodes
                      shapes
                      from-key
                      from-shape
                      to-key
                      to-shape
                      (array-ref zip.from.items index)
                      (array-ref zip.to.items index)
                      (or both? (array-ref zip.inv.items index)))
                    (set! index (+ index 1)))]))])))))

;; The edges of one position of names `from-name` and `to-name`: from -> to,
;; and back when `both-ways?`; a name without a node relates everything.
(define (normalize-relate-triple!
  [edges : (&mut edges NormalizeRegionEdges)]
  [nodes : (& nodes NormalizeNodes)]
  [shapes : (& shapes NormalizeShapes)]
  [from-key : i64]
  [from-shape : i64]
  [to-key : i64]
  [to-shape : i64]
  [from-name : i64]
  [to-name : i64]
  [both-ways? : bool]) : unit
  (let
    [from : i64 (normalize-node-of nodes shapes from-key from-name)]
    [to : i64 (normalize-node-of nodes shapes to-key to-name)]
    (if (or (< from 0) (< to 0))
      (normalize-relate-all!
        edges
        nodes
        shapes
        from-key
        from-shape
        to-key
        to-shape)
      (begin
        (normalize-region-edge! edges from to)
        (when both-ways? (normalize-region-edge! edges to from))))))

;; A borrow `to-key` of a place of root `from-key` and shape `from-shape`: its
;; referent positions are the place's own regions. When the reference's type
;; does not spell all of them (a closure's captures), every one of the place's
;; regions is related both ways with the reference's inner regions and
;; outlives its outer one; the outer region, which holds the borrow's own
;; loan, is never identified with the borrowed place's. Outer nodes
;; (`normalize-outer-node?`; `from-head`, `to-head`, or -1): the borrowed
;; place's is its first position, and the reference's is its outer region.
(define (normalize-relate-borrow!
  [edges : (&mut edges NormalizeRegionEdges)]
  [nodes : (& nodes NormalizeNodes)]
  [shapes : (& shapes NormalizeShapes)]
  [from-key : i64]
  [from-shape : i64]
  [from-head : i64]
  [to-key : i64]
  [to-shape : i64]
  [to-head : i64]) : unit
  (if (and
    (>= from-shape 0)
    (>= to-shape 0)
    (=
      (array-ref shapes.lens.items from-shape)
      (- (array-ref shapes.lens.items to-shape) 1)))
    (normalize-relate-heads!
      edges
      nodes
      shapes
      from-key
      from-shape
      0
      from-head
      to-key
      to-shape
      1
      to-head
      true)
    (let
      [place : (__tl_dyn-array i64) (normalize-no-i64s)]
      [reference : (__tl_dyn-array i64) (normalize-no-i64s)]
      [outer : i64
        (cond
          [(>= to-head 0) to-head]
          [(and (>= to-shape 0) (> (array-ref shapes.lens.items to-shape) 0))
            (normalize-node-of
              nodes
              shapes
              to-key
              (normalize-shape-first shapes to-shape))]
          [else -1])]
      [i : i64 0]
      (normalize-key-nodes-into! nodes shapes from-key from-shape (&mut place))
      (normalize-key-nodes-into! nodes shapes to-key to-shape (&mut reference))
      (while (< i (array-length place))
        (let
          [j : i64 0]
          (while (< j (array-length reference))
            (if (= (array-ref reference j) outer)
              (normalize-region-edge-kind! edges (array-ref place i) outer true)
              (begin
                (normalize-region-edge!
                  edges
                  (array-ref place i)
                  (array-ref reference j))
                (normalize-region-edge!
                  edges
                  (array-ref reference j)
                  (array-ref place i))))
            (set! j (+ j 1))))
        (set! i (+ i 1))))))

;; A reborrow `to-key` made through a place of root `from-key`. Its type is a
;; projection of that root's type, so each of its lifetime names is the
;; root's region of that name (the typechecker instantiates projections with
;; the root's names): its outer region is bounded by the root's region of the
;; same name (an outlives edge; the typing picked the reference that bounds
;; it), and every inner name is that very region. A name the root's type does
;; not spell relates both ways with all of its nodes; a reborrow of unknown
;; type relates everything. Outer nodes (`normalize-outer-node?`): the
;; reborrow's own (`to-head`, or -1) is its outer position, and the root's,
;; which holds the loans of the reference the root is, bounds it too.
(define (normalize-relate-reborrow!
  [edges : (&mut edges NormalizeRegionEdges)]
  [nodes : (& nodes NormalizeNodes)]
  [shapes : (& shapes NormalizeShapes)]
  [from-key : i64]
  [from-shape : i64]
  [to-key : i64]
  [to-shape : i64]
  [to-head : i64]) : unit
  (if (< to-shape 0)
    (normalize-relate-all!
      edges
      nodes
      shapes
      from-key
      from-shape
      to-key
      to-shape)
    ;; A position's edges depend only on its name and whether it is the
    ;; first: the first position, then the distinct names after it (a name
    ;; there may repeat the first one's) add every distinct edge in order.
    (let
      [index : i64 0]
      [count : i64 (normalize-shape-name-count shapes to-shape true)]
      [others : (__tl_dyn-array i64) (normalize-no-i64s)]
      (normalize-key-nodes-into!
        nodes
        shapes
        from-key
        (if (>= from-key 0)
          (array-ref shapes.place-shapes from-key)
          from-shape)
        (&mut others))
      (when
        (> (array-ref shapes.lens.items to-shape) 0)
        (normalize-reborrow-position!
          edges
          nodes
          shapes
          from-key
          from-shape
          to-key
          to-shape
          (& others)
          (normalize-shape-first shapes to-shape)
          to-head
          true))
      (while (< index count)
        (normalize-reborrow-position!
          edges
          nodes
          shapes
          from-key
          from-shape
          to-key
          to-shape
          (& others)
          (normalize-shape-name-at shapes to-shape true index)
          -1
          false)
        (set! index (+ index 1))))))

;; The edges of a reborrow position of lifetime `name` (`first?`: its outer
;; one, whose node is `head` when that is not -1), see
;; `normalize-relate-reborrow!`.
(define (normalize-reborrow-position!
  [edges : (&mut edges NormalizeRegionEdges)]
  [nodes : (& nodes NormalizeNodes)]
  [shapes : (& shapes NormalizeShapes)]
  [from-key : i64]
  [from-shape : i64]
  [to-key : i64]
  [to-shape : i64]
  [others : (& others (__tl_dyn-array i64))]
  [name : i64]
  [head : i64]
  [first? : bool]) : unit
  (let
    [to : i64
      (if (>= head 0)
        head
        (normalize-node-of nodes shapes to-key name))]
    [from : i64 (normalize-node-of nodes shapes from-key name)]
    [from-head : i64
      (if (>= from-key 0)
        (array-ref nodes.outer from-key)
        -1)]
    (cond
      [(< to 0)
        (normalize-relate-all!
          edges
          nodes
          shapes
          from-key
          from-shape
          to-key
          to-shape)]
      [(and (>= from 0) first?)
        (normalize-region-edge-kind! edges from to true)
        (when
          (>= from-head 0)
          (normalize-region-edge-kind! edges from-head to true))]
      [(>= from 0)
        (normalize-region-edge! edges from to)
        (normalize-region-edge! edges to from)]
      [else
        (let
          [at : i64 0]
          (while (< at (array-length others))
            (normalize-region-edge-kind! edges (array-ref others at) to first?)
            (unless
              first?
              (normalize-region-edge! edges to (array-ref others at)))
            (set! at (+ at 1))))])))

;; The region edges of every recorded flow, borrow, reborrow, call and return.
(define (normalize-region-edges
  [state : (& state NormalizeState)]
  [shapes : (& shapes NormalizeShapes)]
  [nodes : (& nodes NormalizeNodes)]
  [limit : i64]
  [records-limit : i64]) : NormalizeRegionEdges
  (let
    [edges : NormalizeRegionEdges
      (normalize-region-edges-empty limit records-limit)]
    [index : i64 0]
    (while (and (< index state.flow-count) (not edges.exhausted))
      (when
        (>= (array-ref state.flow-from index) 0)
        (let
          [from : i64 (array-ref state.flow-from-place index)]
          [to : i64 (array-ref state.flow-to-place index)]
          [from-shape : i64 (array-ref shapes.place-shapes from)]
          [to-shape : i64 (array-ref shapes.place-shapes to)]
          [contents? : bool (array-ref state.flow-contents index)]
          [reassigned? : bool
            (normalize-i64-member? (& state.view-reassign-places) to)]
          (cond
            ;; A borrow `to` of a view `from` reborrows the viewed memory.
            [(and
                contents?
                (>= from-shape 0)
                (array-ref shapes.views.items from-shape))
              (normalize-relate-reborrow!
                (&mut edges)
                nodes
                shapes
                (normalize-region-root state (array-ref state.flow-from index))
                from-shape
                (normalize-region-root state to)
                to-shape
                (normalize-outer-node state nodes to))]
            [contents?
              (normalize-relate-borrow!
                (&mut edges)
                nodes
                shapes
                (normalize-region-root state (array-ref state.flow-from index))
                from-shape
                (normalize-outer-node state nodes from)
                (normalize-region-root state to)
                to-shape
                (normalize-outer-node state nodes to))]
            ;; A reborrow `to` through reference `from`.
            [(array-ref state.flow-outlives index)
              (normalize-relate-reborrow!
                (&mut edges)
                nodes
                shapes
                (normalize-region-root state (array-ref state.flow-from index))
                from-shape
                (normalize-region-root state to)
                to-shape
                (normalize-outer-node state nodes to))]
            [(and
                (>= from-shape 0)
                (>= to-shape 0)
                (= (array-ref shapes.lens.items from-shape) 0)
                (= (array-ref shapes.lens.items to-shape) 0))
              unit]
            ;; Typing retains the view tag on a copied pattern field. Its
            ;; canonical Copy value carries no loan when the tag is its only
            ;; region and its class holds no references. Equating that tag
            ;; with the whole payload would keep the match borrowed (#10688).
            [(and
                (not shapes.lender?)
                (< index (array-length state.pattern-view-flows))
                (array-ref state.pattern-view-flows index)
                (>= from-shape 0)
                (array-ref shapes.views.items from-shape)
                (>= to-shape 0)
                (array-ref shapes.views.items to-shape)
                (= (array-ref shapes.lens.items to-shape) 1)
                (= (normalize-reference-kind state to) 0)
                (normalize-copy-type?
                  state
                  (array-ref state.body.places to).type.index))
              unit]
            [else
              (normalize-relate-heads!
                (&mut edges)
                nodes
                shapes
                (normalize-region-root state (array-ref state.flow-from index))
                from-shape
                0
                (normalize-outer-node state nodes from)
                (normalize-region-root state to)
                to-shape
                0
                (normalize-outer-node state nodes to)
                false)
              ;; A view passed on to a view (a match binder of its
              ;; scrutinee's view) aliases the same viewed memory: only its
              ;; tag, the view's own loan, is covariant; the regions after it
              ;; are the memory's own, the same both ways, as under `&mut`.
              ;; A borrow stored into one of them through the binder then
              ;; reaches the viewed reference's region, which the view's
              ;; outer node would otherwise cut it off from (#10496). A
              ;; reassigned binder's regions are also those of the value it
              ;; may hold of its own (#9288), which are not the memory's:
              ;; there the view's own loan stays in its first region, as
              ;; without an outer node, and the regions after it are the
              ;; memory's only where something is stored or mutably borrowed
              ;; through the binder while it may still view the memory: what
              ;; is stored there may land in it (#10693).
              (when
                (and
                  (>= from-shape 0)
                  (>= to-shape 0)
                  (array-ref shapes.views.items from-shape)
                  (array-ref shapes.views.items to-shape))
                (when
                  reassigned?
                  (normalize-region-edge!
                    (&mut edges)
                    (normalize-outer-node state nodes from)
                    (normalize-node-of
                      nodes
                      shapes
                      (normalize-region-root
                        state
                        (array-ref state.flow-from index))
                      (normalize-shape-first shapes from-shape))))
                (when
                  (or
                    (not reassigned?)
                    (normalize-i64-member? (& state.view-written-binders) to))
                  (let
                    [skip : i64
                      (if (and
                        (normalize-shape-flat? shapes from-shape)
                        (normalize-shape-flat? shapes to-shape))
                        1
                        0)]
                    (normalize-relate!
                      (&mut edges)
                      nodes
                      shapes
                      (normalize-region-root
                        state
                        (array-ref state.flow-from index))
                      from-shape
                      skip
                      (normalize-region-root state to)
                      to-shape
                      skip
                      true))))])))
      (set! index (+ index 1)))
    ;; Calls: operands into the callee's formals, its formal result into the
    ;; result place. An indirect callee's own regions also reach the formals
    ;; they name (a closure's captures).
    (set! index 0)
    (while (and (< index state.call-sigs.len) (not edges.exhausted))
      (let
        [operand : i64 0]
        [key : i64 (- -2 index)]
        (while (and
          (< operand (array-ref state.call-counts.items index))
          (not edges.exhausted))
          (let
            [slot : i64 (+ (array-ref state.call-starts.items index) operand)]
            [place : i64 (array-ref state.call-operands.items slot)]
            [formal : i64 (array-ref shapes.call-shapes.items slot)]
            (when
              (>= place 0)
              (let
                [pshape : i64 (array-ref shapes.place-shapes place)]
                (if (< formal 0)
                  (normalize-relate-callee!
                    (&mut edges)
                    nodes
                    shapes
                    (normalize-region-root state place)
                    pshape
                    (normalize-outer-node state nodes place)
                    key)
                  (unless
                    (and
                      (>= pshape 0)
                      (= (array-ref shapes.lens.items pshape) 0)
                      (= (array-ref shapes.lens.items formal) 0))
                    (let
                      ;; An `:invalidate` formal has a head position that an
                      ;; operand which is not itself such a parameter lacks,
                      ;; and makes the rest invariant. The lane relates the
                      ;; rest as an identity: a transfer whose shapes do not
                      ;; line up would put the ended owner's lenders under
                      ;; every lifetime of the call
                      ;; (`normalize-lender-passed!`).
                      [ended? : bool
                        (and
                          shapes.lender?
                          (array-ref shapes.call-ends.items slot)
                          (>= pshape 0)
                          (> (array-ref shapes.lens.items pshape) 0)
                          (=
                            (+ (array-ref shapes.lens.items pshape) 1)
                            (array-ref shapes.lens.items formal)))]
                      (normalize-relate-heads!
                        (&mut edges)
                        nodes
                        shapes
                        (normalize-region-root state place)
                        pshape
                        0
                        (normalize-outer-node state nodes place)
                        key
                        formal
                        (if ended?
                          1
                          0)
                        -1
                        ended?)))))))
          (set! operand (+ operand 1)))
        (let
          [res-place : i64 (array-ref state.call-results.items index)]
          (when
            (>= res-place 0)
            (let
              [ret-shape : i64 (array-ref shapes.call-ret-shapes.items index)]
              [res-shape : i64 (array-ref shapes.place-shapes res-place)]
              [to-skip : i64
                (if (and
                  shapes.lender?
                  (array-ref shapes.call-result-tags.items index))
                  1
                  0)]
              (unless
                (and
                  (= to-skip 0)
                  (>= ret-shape 0)
                  (>= res-shape 0)
                  (= (array-ref shapes.lens.items ret-shape) 0)
                  (= (array-ref shapes.lens.items res-shape) 0))
                (normalize-relate-heads!
                  (&mut edges)
                  nodes
                  shapes
                  key
                  ret-shape
                  0
                  -1
                  (normalize-region-root state res-place)
                  res-shape
                  to-skip
                  (normalize-outer-node state nodes res-place)
                  false))))))
      (set! index (+ index 1)))
    ;; Returned values into the declared return type's universal regions.
    (set! index 0)
    (let
      [ret-zero? : bool
        (and
          (>= shapes.return-shape 0)
          (= (array-ref shapes.lens.items shapes.return-shape) 0))]
      (while (and (< index state.return-places.len) (not edges.exhausted))
        (let
          [place : i64 (array-ref state.return-places.items index)]
          (when
            (>= place 0)
            (let
              [pshape : i64 (array-ref shapes.place-shapes place)]
              (unless
                (and
                  ret-zero?
                  (>= pshape 0)
                  (= (array-ref shapes.lens.items pshape) 0))
                (normalize-relate-heads!
                  (&mut edges)
                  nodes
                  shapes
                  (normalize-region-root state place)
                  pshape
                  0
                  (normalize-outer-node state nodes place)
                  -1
                  shapes.return-shape
                  0
                  -1
                  false)))))
        (set! index (+ index 1))))
    ;; Well-formedness of every root's, formal's and the return's type.
    (set! index 0)
    (while (and (< index state.place-count) (not edges.exhausted))
      (when
        (and
          (< (own.ownership-parent (& (array-ref state.body.places index))) 0)
          (< (array-ref state.region-roots index) 0)
          (>= (array-ref shapes.place-shapes index) 0)
          (>
            (array-ref shapes.lens.items (array-ref shapes.place-shapes index))
            0))
        (normalize-shape-outlives!
          (&mut edges)
          nodes
          shapes
          index
          (array-ref shapes.place-shapes index)))
      (set! index (+ index 1)))
    (set! index 0)
    (while (and (< index state.call-sigs.len) (not edges.exhausted))
      (let
        [operand : i64 0]
        [key : i64 (- -2 index)]
        (while (and
          (< operand (array-ref state.call-counts.items index))
          (not edges.exhausted))
          (let
            [cshape : i64
              (array-ref
                shapes.call-shapes.items
                (+ (array-ref state.call-starts.items index) operand))]
            (when
              (and (>= cshape 0) (> (array-ref shapes.lens.items cshape) 0))
              (normalize-shape-outlives! (&mut edges) nodes shapes key cshape)))
          (set! operand (+ operand 1)))
        (let
          [rshape : i64 (array-ref shapes.call-ret-shapes.items index)]
          (when
            (and (>= rshape 0) (> (array-ref shapes.lens.items rshape) 0))
            (normalize-shape-outlives! (&mut edges) nodes shapes key rshape))))
      (set! index (+ index 1)))
    (when
      (and
        (>= shapes.return-shape 0)
        (> (array-ref shapes.lens.items shapes.return-shape) 0))
      (normalize-shape-outlives!
        (&mut edges)
        nodes
        shapes
        -1
        shapes.return-shape))
    ;; `program` outlives every region, as Rust's `'static`: a call's
    ;; `program` region flows into the universal one, live to the exit, so a
    ;; `&mut` stored or reborrowed for `program` stays borrowed for the rest of
    ;; the body (a second one would alias it).
    (when
      (>= nodes.program 0)
      (set! index 0)
      (while (and (< index nodes.keys.len) (not edges.exhausted))
        (when
          (and
            (<= (array-ref nodes.keys.items index) -2)
            (normalize-program-lifetime? (array-ref nodes.names.items index)))
          (normalize-region-edge! (&mut edges) index nodes.program))
        (set! index (+ index 1))))
    edges))

;; Well-formedness: in key `key`'s shape, each region outlives the reference
;; it lies under (`(&mut r (T s))` has `s` outliving `r`), so that reference
;; keeps the loans of the regions behind it, as a call result typed with `r`
;; does. These are outlives edges: they do not change where a reference
;; points. A root's outer node (`normalize-outer-node?`) is its outer
;; reference's region.
(define (normalize-shape-outlives!
  [edges : (&mut edges NormalizeRegionEdges)]
  [nodes : (& nodes NormalizeNodes)]
  [shapes : (& shapes NormalizeShapes)]
  [key : i64]
  [shape : i64]) : unit
  (let
    [head : i64
      (if (>= key 0)
        (array-ref nodes.outer key)
        -1)]
    (when
      (normalize-shape-flat? shapes shape)
      (let
        [first : i64 (array-ref shapes.flat-first.items shape)]
        [len : i64 (array-ref shapes.lens.items shape)]
        [index : i64 0]
        (while (and (< index len) (normalize-edges-work! edges 1))
          (let
            [outer : i64 (array-ref shapes.flat-outers.items (+ first index))]
            (when
              (>= outer 0)
              (normalize-region-edge-kind!
                edges
                (normalize-node-of
                  nodes
                  shapes
                  key
                  (array-ref shapes.flat-names.items (+ first index)))
                (if (and (= outer 0) (>= head 0))
                  head
                  (normalize-node-of
                    nodes
                    shapes
                    key
                    (array-ref shapes.flat-names.items (+ first outer))))
                true)))
          (set! index (+ index 1)))
        (return unit)))
    (let
      [root : i64 (normalize-shape-root shapes shape)]
      (when
        (>= root 0)
        (let
          [at : i64 (array-ref shapes.node-out-first.items root)]
          [end : i64
            (+
              (array-ref shapes.node-out-first.items root)
              (array-ref shapes.node-out-count.items root))]
          ;; At the root an inherited item lies under no reference.
          (while (and (< at end) (normalize-edges-work! edges 1))
            (let
              [outer : i64 (array-ref shapes.out-outers.items at)]
              (when
                (!= outer normalize-out-inherited)
                (normalize-region-edge-kind!
                  edges
                  (normalize-node-of
                    nodes
                    shapes
                    key
                    (array-ref shapes.out-names.items at))
                  (normalize-node-of nodes shapes key outer)
                  true)
                ;; Without positions, an item under the outer name may lie
                ;; under the outer reference itself.
                (when
                  (and
                    (>= head 0)
                    (= outer (normalize-shape-first shapes shape)))
                  (normalize-region-edge-kind!
                    edges
                    (normalize-node-of
                      nodes
                      shapes
                      key
                      (array-ref shapes.out-names.items at))
                    head
                    true))))
            (set! at (+ at 1))))))))

;; Close node loan sets (rows of `words` 64-bit words) over the region edges,
;; leaving out the outlives edges unless `outlives?`: a worklist over the
;; edges by source node, revisiting a node only when its set grew.
(define (normalize-close-regions!
  [state : (&mut state NormalizeState)]
  [bits : (&mut bits (__tl_dyn-array i64))]
  [edges : (& edges NormalizeRegionEdges)]
  [count : i64]
  [words : i64]
  [outlives? : bool]) : NormalizeUnit
  (let
    [starts : (__tl_dyn-array i64) (__tl_make-array i64 (+ count 1))]
    [fill : (__tl_dyn-array i64) (__tl_make-array i64 (+ count 1))]
    [targets : (__tl_dyn-array i64) (__tl_make-array i64 edges.from.len)]
    [queue : (__tl_dyn-array i64) (__tl_make-array i64 (+ count 1))]
    [queued : (__tl_dyn-array bool) (__tl_make-array bool (+ count 1))]
    [head : i64 0]
    [pending : i64 count]
    [index : i64 0]
    (try (normalize-charge! state 0 (+ count edges.from.len) 0))
    (while (< index edges.from.len)
      (when
        (or outlives? (not (array-ref edges.outlives.items index)))
        (set!
          (array-ref starts (+ (array-ref edges.from.items index) 1))
          (+ (array-ref starts (+ (array-ref edges.from.items index) 1)) 1)))
      (set! index (+ index 1)))
    (set! index 0)
    (while (< index count)
      (set!
        (array-ref starts (+ index 1))
        (+ (array-ref starts (+ index 1)) (array-ref starts index)))
      (set! (array-ref fill index) (array-ref starts index))
      (set! (array-ref queue index) index)
      (set! (array-ref queued index) true)
      (set! index (+ index 1)))
    (set! index 0)
    (while (< index edges.from.len)
      (when
        (or outlives? (not (array-ref edges.outlives.items index)))
        (let
          [from : i64 (array-ref edges.from.items index)]
          (set!
            (array-ref targets (array-ref fill from))
            (array-ref edges.to.items index))
          (set! (array-ref fill from) (+ (array-ref fill from) 1))))
      (set! index (+ index 1)))
    (while (> pending 0)
      (let
        [node : i64 (array-ref queue head)]
        [edge : i64 0]
        (set!
          head
          (if (= (+ head 1) (+ count 1))
            0
            (+ head 1)))
        (set! pending (- pending 1))
        (set! (array-ref queued node) false)
        (set! edge (array-ref starts node))
        (while (< edge (array-ref starts (+ node 1)))
          (let
            [target : i64 (array-ref targets edge)]
            [from : i64 (* node words)]
            [to : i64 (* target words)]
            [word : i64 0]
            [grew : bool false]
            (try (normalize-charge! state 0 words 0))
            (while (< word words)
              (let
                [old : i64 (array-ref bits (+ to word))]
                [new : i64 (bit-or old (array-ref bits (+ from word)))]
                (when
                  (!= new old)
                  (set! (array-ref bits (+ to word)) new)
                  (set! grew true)))
              (set! word (+ word 1)))
            (when
              (and grew (not (array-ref queued target)))
              (set! (array-ref queued target) true)
              (set!
                (array-ref
                  queue
                  (if (>= (+ head pending) (+ count 1))
                    (- (+ head pending) (+ count 1))
                    (+ head pending)))
                target)
              (set! pending (+ pending 1))))
          (set! edge (+ edge 1)))))
    (NormalizeUnit.Ok unit)))

;; --- Reference origins -----------------------------------------------------
;;
;; Each loan sits in the region nodes its borrow's type names, closed over the
;; region edges of every value transfer (`normalize-region-edges`). Each
;; recorded use of a root then becomes one MayUseLoan per loan of any of its
;; nodes, inserted before the using instruction. A reborrow's parent is the
;; single loan of its binder's outer region.
(define (normalize-solve-origins!
  [state : (&mut state NormalizeState)]
  [shapes : (& shapes NormalizeShapes)]) : NormalizeUnit
  (let
    [places : i64 (array-length state.body.places)]
    [loans : i64 (array-length state.body.loans)]
    [width : i64
      (if (> loans 0)
        loans
        1)]
    [index : i64 0]
    (when
      (or
        (= loans 0)
        (and
          (= (array-length state.use-places) state.retire-count)
          (= (array-length state.reborrow-loans) 0)
          (= (array-length state.deref-places) 0)))
      (return (NormalizeUnit.Ok unit)))
    (unless (<= places (/ 16777216 width)) (return (normalize-unit-resource)))
    (let
      ;; Per use, the value places a reassigned binding's use reads instead
      ;; (`normalize-split-reassigned!`).
      [alt-start : (__tl_dyn-array i64)
        (__tl_make-array i64 (array-length state.use-places))]
      [alt-count : (__tl_dyn-array i64)
        (__tl_make-array i64 (array-length state.use-places))]
      [alt-places : (__tl_dyn-array i64) (normalize-no-i64s)]
      (try
        (normalize-split-reassigned!
          state
          (& (normalize-no-bools))
          (&mut alt-start)
          (&mut alt-count)
          (&mut alt-places)))
      (let
        ;; Liveness: a use demands its root's regions, and signature regions
        ;; are universal, live to the exit. Where a reference points: each
        ;; parameter's regions are its own, since a value returned into a
        ;; signature region does not make a parameter of that region point at
        ;; it, and reborrows add no loans (`NormalizeRegionEdges`).
        [nodes : NormalizeNodes (normalize-build-nodes (& state) shapes true)]
        [edges : NormalizeRegionEdges
          (normalize-region-edges
            (& state)
            shapes
            (& nodes)
            (- state.limits.work state.work)
            (- state.limits.records state.records))]
        ;; An exhausted first graph fails the body before the second is built.
        [_first : unit
          (when edges.exhausted (return (normalize-unit-resource)))]
        [aim-nodes : NormalizeNodes
          (normalize-build-nodes (& state) shapes false)]
        ;; One allowance: the second graph gets what the first left.
        [aim-edges : NormalizeRegionEdges
          (normalize-region-edges
            (& state)
            shapes
            (& aim-nodes)
            (- state.limits.work (+ state.work edges.from.len edges.work))
            (- state.limits.records (+ state.records edges.records)))]
        [count : i64 (+ nodes.keys.len aim-nodes.keys.len)]
        [words : i64 (/ (+ width 63) 64)]
        (unless
          (and
            (not edges.exhausted)
            (not aim-edges.exhausted)
            (<= (+ count 2) (/ 16777216 words)))
          (return (normalize-unit-resource)))
        (try
          (normalize-charge!
            state
            (+ edges.records aim-edges.records)
            (+
              (* (+ count 2) words)
              (* 2 places width)
              edges.from.len
              edges.work
              aim-edges.from.len
              aim-edges.work)
            0))
        (let
          [node-bits : (__tl_dyn-array i64)
            (try
              (normalize-region-loans!
                state
                shapes
                (& nodes)
                (& edges)
                words
                true))]
          [aimed : (__tl_dyn-array i64)
            (try
              (normalize-region-loans!
                state
                shapes
                (& aim-nodes)
                (& aim-edges)
                words
                false))]
          ;; Per place: the loans of all its root's regions (a use), and of
          ;; the region its outer reference names (where it points), as
          ;; packed rows of `words` words.
          [live : (__tl_dyn-array i64) (__tl_make-array i64 (* places words))]
          [pointed : (__tl_dyn-array i64)
            (__tl_make-array i64 (* places words))]
          [lenders : (__tl_dyn-array i64) (normalize-lenders (& state))]
          ;; Only the rows read below are filled.
          [needed : (__tl_dyn-array bool)
            (normalize-needed-rows
              (& state)
              (& lenders)
              (& alt-start)
              (& alt-count)
              (& alt-places))]
          (while (< index places)
            (when
              (array-ref needed index)
              (normalize-place-rows-or!
                (& state)
                shapes
                (& nodes)
                (& node-bits)
                (& aim-nodes)
                (& aimed)
                index
                words
                (&mut live)
                (&mut pointed)))
            (set! index (+ index 1)))
          (try (normalize-patch-reborrows! state (& pointed) words))
          (try (normalize-check-derefs! state (& pointed) width words))
          (normalize-insert-loan-uses!
            state
            (& live)
            words
            (& lenders)
            (& alt-start)
            (& alt-count)
            (& alt-places)))))))

;; The places whose `normalize-place-rows-or!` rows are read: each use's place
;; and the root it borrowed from, or the value places a reassigned binding's
;; use reads instead (`normalize-insert-loan-uses!`), and each reborrow's and
;; dereference's place (`normalize-patch-reborrows!`,
;; `normalize-check-derefs!`).
(define (normalize-needed-rows
  [state : (& state NormalizeState)]
  [lenders : (& lenders (__tl_dyn-array i64))]
  [alt-start : (& alt-start (__tl_dyn-array i64))]
  [alt-count : (& alt-count (__tl_dyn-array i64))]
  [alt-places : (& alt-places (__tl_dyn-array i64))]) : (__tl_dyn-array bool)
  (let
    [places : i64 (array-length state.body.places)]
    [needed : (__tl_dyn-array bool) (__tl_make-array bool places)]
    [index : i64 0]
    (while (< index (array-length state.use-places))
      (let
        [used : i64 (array-ref state.use-places index)]
        [at : i64 (array-ref alt-start index)]
        (if (> (array-ref alt-count index) 0)
          (while (<
            at
            (+ (array-ref alt-start index) (array-ref alt-count index)))
            (normalize-mark! (&mut needed) (array-ref alt-places at))
            (set! at (+ at 1)))
          (begin
            (normalize-mark! (&mut needed) used)
            (when
              (and (>= used 0) (< used places))
              (normalize-mark! (&mut needed) (array-ref lenders used))))))
      (set! index (+ index 1)))
    (set! index 0)
    (while (< index (array-length state.reborrow-places))
      (normalize-mark! (&mut needed) (array-ref state.reborrow-places index))
      (set! index (+ index 1)))
    (set! index 0)
    (while (< index (array-length state.deref-places))
      (normalize-mark! (&mut needed) (array-ref state.deref-places index))
      (set! index (+ index 1)))
    needed))

(define (normalize-mark!
  [cells : (&mut cells (__tl_dyn-array bool))]
  [at : i64]) : unit
  (when
    (and (>= at 0) (< at (array-length cells)))
    (set! (array-ref cells at) true)))

;; Per region node, its loans as a row of `words` 64-bit words: each loan
;; sits in the outer region of the reference it is issued into, closed over
;; `edges` (with or without the reborrow and well-formedness outlives edges).
(define (normalize-region-loans!
  [state : (&mut state NormalizeState)]
  [shapes : (& shapes NormalizeShapes)]
  [nodes : (& nodes NormalizeNodes)]
  [edges : (& edges NormalizeRegionEdges)]
  [words : i64]
  [outlives? : bool]) : NormalizeWords
  (let
    [count : i64 nodes.keys.len]
    [bits : (__tl_dyn-array i64) (__tl_make-array i64 (* (+ count 1) words))]
    [index : i64 0]
    (while (< index (array-length state.origin-places))
      (let
        [targets : (__tl_dyn-array i64)
          (normalize-outer-nodes
            (& state)
            shapes
            nodes
            (array-ref state.origin-places index))]
        [loan : i64 (array-ref state.origin-loans index)]
        [at : i64 0]
        (while (< at (array-length targets))
          (let
            [slot : i64 (+ (* (array-ref targets at) words) (shr loan 6))]
            (set!
              (array-ref bits slot)
              (bit-or (array-ref bits slot) (shl 1 (bit-and loan 63)))))
          (set! at (+ at 1))))
      (set! index (+ index 1)))
    (match (normalize-close-regions!
      state
      (&mut bits)
      edges
      count
      words
      outlives?)
      [(NormalizeUnit.Ok _) (NormalizeWords.Ok bits)]
      [(NormalizeUnit.Err failure) (NormalizeWords.Err failure)])))

;; The lowest set bit of `word` at or above bit `from` (0..63), or 64.
(define (normalize-low-bit [word : i64] [from : i64]) : i64
  (let
    [rest : i64
      (if (> from 0)
        (bit-and word (shl -1 from))
        word)]
    [bit : i64 0]
    (if (= rest 0)
      64
      (begin
        (while (= (bit-and rest 255) 0)
          (set! rest (bit-and (shr rest 8) 72057594037927935))
          (set! bit (+ bit 8)))
        (while (= (bit-and rest 1) 0)
          (set! rest (bit-and (shr rest 1) 9223372036854775807))
          (set! bit (+ bit 1)))
        bit))))

;; The first loan at or after `from` in the packed row of `words` words at
;; `base`, or -1.
(define (normalize-next-loan
  [bits : (& bits (__tl_dyn-array i64))]
  [base : i64]
  [words : i64]
  [from : i64]) : i64
  (let
    [w : i64 (/ from 64)]
    [bit : i64
      (if (< w words)
        (normalize-low-bit (array-ref bits (+ base w)) (bit-and from 63))
        64)]
    (while (and (= bit 64) (< (+ w 1) words))
      (set! w (+ w 1))
      (set! bit (normalize-low-bit (array-ref bits (+ base w)) 0)))
    (if (= bit 64)
      -1
      (+ (* w 64) bit))))

;; The region nodes a use of `place` demands: every node of its region root
;; and the universal nodes its type names; for the exit holder, every
;; universal node. Place `place`'s row of `live` gets the loans of those nodes
;; (rows of `bits`), and its row of `pointed` the loans of the nodes
;; `normalize-outer-nodes` names (rows of `aimed`, over `aim-nodes`). Each
;; node's row is ORed in directly; OR needs no node list.
(define (normalize-place-rows-or!
  [state : (& state NormalizeState)]
  [shapes : (& shapes NormalizeShapes)]
  [nodes : (& nodes NormalizeNodes)]
  [bits : (& bits (__tl_dyn-array i64))]
  [aim-nodes : (& aim-nodes NormalizeNodes)]
  [aimed : (& aimed (__tl_dyn-array i64))]
  [place : i64]
  [words : i64]
  [live : (&mut live (__tl_dyn-array i64))]
  [pointed : (&mut pointed (__tl_dyn-array i64))]) : unit
  (let
    [row : i64 (* place words)]
    [root : i64 (normalize-region-root state place)]
    [shape : i64 (array-ref shapes.place-shapes place)]
    [index : i64 0]
    (if (= place state.exit-holder)
      (while (< index nodes.universal-count)
        (normalize-row-or! bits (+ nodes.universal-first index) words live row)
        (set! index (+ index 1)))
      (begin
        (normalize-key-rows-or!
          nodes
          shapes
          root
          (array-ref shapes.place-shapes root)
          bits
          words
          live
          row)
        (normalize-key-rows-or! nodes shapes root shape bits words live row)))
    (cond
      ;; A reference of the body's own points by its outer node.
      [(>= (normalize-outer-node state aim-nodes place) 0)
        (normalize-row-or!
          aimed
          (normalize-outer-node state aim-nodes place)
          words
          pointed
          row)]
      [(or (< shape 0) (= (array-ref shapes.lens.items shape) 0))
        (normalize-key-rows-or!
          aim-nodes
          shapes
          root
          shape
          aimed
          words
          pointed
          row)]
      [else
        (let
          [node : i64
            (normalize-node-of
              aim-nodes
              shapes
              root
              (normalize-shape-first shapes shape))]
          (if (>= node 0)
            (normalize-row-or! aimed node words pointed row)
            (normalize-key-rows-or!
              aim-nodes
              shapes
              root
              shape
              aimed
              words
              pointed
              row)))])))

;; OR node `node`'s loan row (of `words` words) into the row at `row` of `out`.
(define (normalize-row-or!
  [bits : (& bits (__tl_dyn-array i64))]
  [node : i64]
  [words : i64]
  [out : (&mut out (__tl_dyn-array i64))]
  [row : i64]) : unit
  (let
    [base : i64 (* node words)]
    [word : i64 0]
    (while (< word words)
      (set!
        (array-ref out (+ row word))
        (bit-or (array-ref out (+ row word)) (array-ref bits (+ base word))))
      (set! word (+ word 1)))))

;; OR the loan rows of every node `normalize-key-nodes-into!` names into the
;; row at `row` of `out`.
(define (normalize-key-rows-or!
  [nodes : (& nodes NormalizeNodes)]
  [shapes : (& shapes NormalizeShapes)]
  [key : i64]
  [shape : i64]
  [bits : (& bits (__tl_dyn-array i64))]
  [words : i64]
  [out : (&mut out (__tl_dyn-array i64))]
  [row : i64]) : unit
  (let
    [index : i64 0]
    [first : i64 0]
    [count : i64 0]
    (cond
      [(>= key 0)
        (set! first (array-ref nodes.place-first key))
        (set! count (array-ref nodes.place-count key))]
      [(<= key -2)
        (set! first (array-ref nodes.call-first (- -2 key)))
        (set! count (array-ref nodes.call-count (- -2 key)))]
      [else unit])
    (while (< index count)
      (normalize-row-or! bits (+ first index) words out row)
      (set! index (+ index 1)))
    (when
      (and
        (>= shape 0)
        (or (= key -1) (and (>= key 0) (array-ref nodes.parameter? key))))
      (set! index 0)
      (while (< index (normalize-shape-name-count shapes shape false))
        (let
          [node : i64
            (normalize-node-of
              nodes
              shapes
              -1
              (normalize-shape-name-at shapes shape false index))]
          (when (>= node 0) (normalize-row-or! bits node words out row)))
        (set! index (+ index 1))))))

;; The region node(s) a reference place's outer lifetime names: where it
;; points. A place of unknown type stands for all its root's nodes.
(define (normalize-outer-nodes
  [state : (& state NormalizeState)]
  [shapes : (& shapes NormalizeShapes)]
  [nodes : (& nodes NormalizeNodes)]
  [place : i64]) : (__tl_dyn-array i64)
  (let
    [out : (__tl_dyn-array i64) (normalize-no-i64s)]
    [root : i64 (normalize-region-root state place)]
    [shape : i64 (array-ref shapes.place-shapes place)]
    [head : i64 (normalize-outer-node state nodes place)]
    (cond
      ;; A reference of the body's own points by its outer node.
      [(>= head 0) (normalize-push-i64! (&mut out) head)]
      [(or (< shape 0) (= (array-ref shapes.lens.items shape) 0))
        (normalize-key-nodes-into! nodes shapes root shape (&mut out))]
      [else
        (let
          [node : i64
            (normalize-node-of
              nodes
              shapes
              root
              (normalize-shape-first shapes shape))]
          (if (>= node 0)
            (normalize-push-i64! (&mut out) node)
            (normalize-key-nodes-into! nodes shapes root shape (&mut out))))])
    out))

;; Each dereference of a local reference binder went through the loan it was
;; initialized from; its solved origin must be exactly that loan.
(define (normalize-check-derefs!
  [state : (&mut state NormalizeState)]
  [bits : (& bits (__tl_dyn-array i64))]
  [width : i64]
  [words : i64]) : NormalizeUnit
  (let
    [index : i64 0]
    (while (< index (array-length state.deref-places))
      (let
        [row : i64 (* (array-ref state.deref-places index) words)]
        [expected : i64 (array-ref state.deref-loans index)]
        [word : i64 0]
        (try (normalize-charge! state 0 width 0))
        ;; The packed row (loans below `width` only) must be exactly the
        ;; expected loan.
        (while (< word words)
          (unless
            (=
              (array-ref bits (+ row word))
              (if (and
                (>= expected 0)
                (< expected width)
                (= (/ expected 64) word))
                (shl 1 (bit-and expected 63))
                0))
            (return
              (normalize-unit-unsupported
                "ownership normalization: dereference of a joined or reassigned reference")))
          (set! word (+ word 1)))
        (set! index (+ index 1))))
    (NormalizeUnit.Ok unit)))

;; Per root, whether the body may make it hold another value: a write of the
;; whole root, or an exclusive loan of it that is not one of the reborrows
;; through it being patched.
(define (normalize-rebound-roots [state : (& state NormalizeState)]) : (__tl_dyn-array
    bool)
  (let
    [places : i64 (array-length state.body.places)]
    [out : (__tl_dyn-array bool) (__tl_make-array bool places)]
    [block : i64 0]
    [loan : i64 0]
    (while (< block state.block-count)
      (let
        [instructions : (& state (__tl_dyn-array own.OwnershipInstruction))
          (& (array-ref state.body.blocks block).instructions)]
        [at : i64 0]
        (while (< at (array-ref state.instruction-counts block))
          (let
            [written : i64
              (match (& (array-ref instructions at).operation)
                [(or (own.OwnershipOperation.Assign place)
                     (own.OwnershipOperation.Initialize place))
                  place.index]
                [(or (own.OwnershipOperation.Copy _ dest)
                     (own.OwnershipOperation.Move _ dest))
                  dest.index]
                [_ -1])]
            (when
              (>= written 0)
              (set! (array-ref out (normalize-place-root state written)) true)))
          (set! at (+ at 1))))
      (set! block (+ block 1)))
    (while (< loan (array-length state.body.loans))
      (when
        (and
          (own.ownership-loan-exclusive? (& (array-ref state.body.loans loan)))
          (not (normalize-i64-member? (& state.reborrow-loans) loan)))
        (set!
          (array-ref
            out
            (normalize-place-root
              state
              (array-ref state.body.loans loan).place.index))
          true))
      (set! loan (+ loan 1)))
    out))

;; The entry loan of reference parameter `place` when the body never makes it
;; hold another value (`rebound`): it points at that loan's referent
;; throughout, whatever its referent's lifetimes, so a reborrow through it is
;; that loan's child. -1 otherwise.
(define (normalize-fixed-parameter-loan
  [state : (& state NormalizeState)]
  [rebound : (& rebound (__tl_dyn-array bool))]
  [place : i64]) : i64
  (let
    [index : i64 0]
    (when (array-ref rebound place) (return -1))
    (while (< index (array-length state.referent-binders))
      (when
        (= (array-ref state.referent-binders index) place)
        (return (array-ref state.parameter-loans index)))
      (set! index (+ index 1)))
    -1))

(define (normalize-patch-reborrows!
  [state : (&mut state NormalizeState)]
  [bits : (& bits (__tl_dyn-array i64))]
  [words : i64]) : NormalizeUnit
  (let
    [index : i64 0]
    [rebound : (__tl_dyn-array bool)
      (if (> (array-length state.reborrow-loans) 0)
        (normalize-rebound-roots (& state))
        (normalize-no-bools))]
    (while (< index (array-length state.reborrow-loans))
      (let
        [child : i64 (array-ref state.reborrow-loans index)]
        [row : i64 (* (array-ref state.reborrow-places index) words)]
        ;; A parameter's referent loan, else the one loan its binder's
        ;; outer region holds by value. A referent of its own lifetime
        ;; (`(&mut a (Holder a))`) shares that region with what it holds,
        ;; which then joins the row.
        [fixed : i64
          (normalize-fixed-parameter-loan
            (& state)
            (& rebound)
            (array-ref state.reborrow-places index))]
        [parent : i64 fixed]
        [count : i64
          (if (>= fixed 0)
            1
            0)]
        [loan : i64
          (if (>= fixed 0)
            -1
            (normalize-next-loan bits row words 0))]
        (while (>= loan 0)
          (set! parent loan)
          (set! count (+ count 1))
          (set! loan (normalize-next-loan bits row words (+ loan 1))))
        ;; Several possible parents need a reborrow of a joined origin,
        ;; which is not represented; a later parent cannot precede it.
        (unless
          (and (= count 1) (< parent child))
          (return
            (normalize-unit-unsupported
              "ownership normalization: reborrow of a joined or later origin")))
        (set!
          (array-ref state.body.loans child).place
          (own.ownership-place-id-copy
            (& (array-ref state.body.loans parent).place)))
        (set!
          (array-ref state.body.loans child).origin
          (own.OwnershipLoanOrigin.Parent (normalize-loan-id (& state) parent)))
        (set! index (+ index 1))))
    (NormalizeUnit.Ok unit)))

;; Per root: the root a reference made there by a borrow reaches its referent
;; through (`normalize-note-contents!`), or -1, also when borrows of several
;; roots meet there or the borrowed root is a synthetic referent (which has
;; the regions of the reference it stands behind, not its own).
(define (normalize-lenders [state : (& state NormalizeState)]) : (__tl_dyn-array
    i64)
  (let
    [places : i64 (array-length state.body.places)]
    [out : (__tl_dyn-array i64) (__tl_make-array i64 places)]
    [mixed : (__tl_dyn-array bool) (__tl_make-array bool places)]
    [index : i64 0]
    (while (< index places)
      (set! (array-ref out index) -1)
      (set! (array-ref mixed index) false)
      (set! index (+ index 1)))
    (set! index 0)
    (while (< index state.flow-count)
      (let
        [from : i64 (array-ref state.flow-from index)]
        [to : i64 (array-ref state.flow-to index)]
        (when
          (and
            (array-ref state.flow-contents index)
            (>= from 0)
            (< from places)
            (>= to 0)
            (< to places)
            (!= from to)
            (not (array-ref mixed to)))
          (if (!= (normalize-region-root state from) from)
            (begin
              (set! (array-ref mixed to) true)
              (set! (array-ref out to) -1))
            (cond
              [(< (array-ref out to) 0) (set! (array-ref out to) from)]
              [(!= (array-ref out to) from)
                (set! (array-ref mixed to) true)
                (set! (array-ref out to) -1)]
              [else unit]))))
      (set! index (+ index 1)))
    out))

;; The loans use `use` demands, as a packed row in `out`: its place's row, or
;; for a reassigned binding the rows of the value places it reads instead.
(define (normalize-use-loans!
  [state : (& state NormalizeState)]
  [bits : (& bits (__tl_dyn-array i64))]
  [words : i64]
  [alt-start : (& alt-start (__tl_dyn-array i64))]
  [alt-count : (& alt-count (__tl_dyn-array i64))]
  [alt-places : (& alt-places (__tl_dyn-array i64))]
  [use : i64]
  [out : (&mut out (__tl_dyn-array i64))]) : unit
  (let
    [used : i64 (array-ref state.use-places use)]
    [word : i64 0]
    (while (< word words)
      (let
        [value : i64
          (if (> (array-ref alt-count use) 0)
            0
            (array-ref bits (+ (* used words) word)))]
        [at : i64 (array-ref alt-start use)]
        (while (< at (+ (array-ref alt-start use) (array-ref alt-count use)))
          (set!
            value
            (bit-or
              value
              (array-ref bits (+ (* (array-ref alt-places at) words) word))))
          (set! at (+ at 1)))
        (set! (array-ref out word) value))
      (set! word (+ word 1)))))

;; Per place, whether some loan borrows that root or a part of it: only such a
;; binder's retirement can meet a live loan.
(define (normalize-borrowed-roots [state : (& state NormalizeState)]) : (__tl_dyn-array
    bool)
  (let
    [out : (__tl_dyn-array bool)
      (__tl_make-array bool (array-length state.body.places))]
    [loan : i64 0]
    (while (< loan (array-length state.body.loans))
      (set!
        (array-ref
          out
          (normalize-place-root
            state
            (array-ref state.body.loans loan).place.index))
        true)
      (set! loan (+ loan 1)))
    out))

;; Rebuild each block once, inserting a use's MayUseLoan operations before the
;; instruction it was recorded at (or before the terminator), and in its turn
;; the retirement of a borrowed binder's storage (`normalize-retire!`). Uses of
;; one block were recorded in nondecreasing instruction order. A use names the
;; root whose value holds each loan: a reference made by a borrow holds its own
;; loan, while the loans of its referent are held by the borrowed root (the
;; regions are one), so they end where that root is overwritten whole before
;; the borrow, as in Rust, where a borrow is a use of the borrowed variable.
(define (normalize-insert-loan-uses!
  [state : (&mut state NormalizeState)]
  [bits : (& bits (__tl_dyn-array i64))]
  [words : i64]
  ;; Per root, the root it borrowed from (`normalize-lenders`).
  [lenders : (& lenders (__tl_dyn-array i64))]
  [alt-start : (& alt-start (__tl_dyn-array i64))]
  [alt-count : (& alt-count (__tl_dyn-array i64))]
  [alt-places : (& alt-places (__tl_dyn-array i64))]) : NormalizeUnit
  (let
    ;; The loans one use demands, as a packed row.
    [demanded : (__tl_dyn-array i64) (__tl_make-array i64 words)]
    [blocks : i64 (array-length state.body.blocks)]
    [counts : (__tl_dyn-array i64) (__tl_make-array i64 (+ blocks 1))]
    [order : (__tl_dyn-array i64)
      (__tl_make-array i64 (array-length state.use-places))]
    [fill : (__tl_dyn-array i64) (__tl_make-array i64 (+ blocks 1))]
    [borrowed : (__tl_dyn-array bool) (normalize-borrowed-roots (& state))]
    [index : i64 0]
    [block : i64 0]
    (try
      (normalize-charge!
        state
        0
        (+
          blocks
          (array-length state.use-places)
          (array-length state.body.places)
          (array-length state.body.loans)
          state.flow-count)
        0))
    ;; Stable bucket sort of the recorded uses by block.
    (while (< index (array-length state.use-blocks))
      (set!
        (array-ref counts (+ (array-ref state.use-blocks index) 1))
        (+ (array-ref counts (+ (array-ref state.use-blocks index) 1)) 1))
      (set! index (+ index 1)))
    (set! block 0)
    (while (< block blocks)
      (set!
        (array-ref counts (+ block 1))
        (+ (array-ref counts (+ block 1)) (array-ref counts block)))
      (set! (array-ref fill block) (array-ref counts block))
      (set! block (+ block 1)))
    (set! index 0)
    (while (< index (array-length state.use-blocks))
      (let
        [owner : i64 (array-ref state.use-blocks index)]
        (set! (array-ref order (array-ref fill owner)) index)
        (set! (array-ref fill owner) (+ (array-ref fill owner) 1))
        (set! index (+ index 1))))
    (set! block 0)
    (while (< block blocks)
      (let
        [first : i64 (array-ref counts block)]
        [last : i64 (array-ref counts (+ block 1))]
        (when
          (< first last)
          (let
            [old : (__tl_dyn-array own.OwnershipInstruction)
              (replace!
                (array-ref state.body.blocks block).instructions
                (normalize-no-instructions))]
            ;; The live instructions (`old` keeps spare capacity).
            [held : i64 (array-ref state.instruction-counts block)]
            [cursor : i64 first]
            [position : i64 0]
            [filled : i64 0]
            [total : i64 held]
            [ordered? : bool true]
            [prev-pos : i64 0]
            ;; The rebuilt block is allocated once at its full length: the
            ;; old instructions, the retirements and one MayUseLoan per
            ;; demanded loan of each use, then written in order.
            (while (< cursor last)
              (let
                [use : i64 (array-ref order cursor)]
                [uindex : i64 (array-ref state.use-indices use)]
                [used : i64 (array-ref state.use-places use)]
                (when
                  (or (< uindex prev-pos) (> uindex held))
                  (set! ordered? false))
                (set! prev-pos uindex)
                (if (< used 0)
                  (let
                    [place : i64 (- -2 used)]
                    (unless
                      (and
                        (normalize-i64-member?
                          (& state.view-alias-places)
                          place)
                        (not
                          (normalize-i64-member?
                            (& state.frame-view-places)
                            place)))
                      (when (array-ref borrowed place) (set! total (+ total 1)))
                      (when
                        (normalize-i64-member?
                          (& state.frame-view-places)
                          place)
                        (let
                          [oi : i64 0]
                          (while (< oi (array-length state.opaque-binders))
                            (when
                              (and
                                (= (array-ref state.opaque-binders oi) place)
                                (array-ref
                                  borrowed
                                  (array-ref state.opaque-places oi)))
                              (set! total (+ total 1)))
                            (set! oi (+ oi 1)))))))
                  (when
                    (> words 0)
                    (normalize-use-loans!
                      (& state)
                      bits
                      words
                      alt-start
                      alt-count
                      alt-places
                      use
                      (&mut demanded))
                    (let
                      [dptr : (Ptr i64)
                        (unsafe
                          (ptr-cast (__tl_array-data demanded) : (Ptr i64)))]
                      [w : i64 0]
                      (while (< w words)
                        (let
                          [v : i64
                            (unsafe
                              (ptr-read (ptr-offset dptr w)))]
                          (while (!= v 0)
                            (set! total (+ total 1))
                            (set! v (bit-and v (- v 1)))))
                        (set! w (+ w 1)))))))
              (set! cursor (+ cursor 1)))
            (if (and (= total held) ordered?)
              (begin
                (set! (array-ref state.instruction-counts block) held)
                (if (= (array-length old) held)
                  (set! (array-ref state.body.blocks block).instructions old)
                  (let
                    [trimmed : (__tl_dyn-array own.OwnershipInstruction)
                      (__tl_make-array own.OwnershipInstruction held)]
                    (when
                      (> held 0)
                      (unsafe
                        (string.string-runtime-copy-bytes!
                          (ptr-cast (__tl_array-data trimmed) : (MutPtr u8))
                          (ptr-cast (__tl_array-data old) : (Ptr u8))
                          (*
                            held
                            (comptime (size-of (type own.OwnershipInstruction)))))))
                    (set!
                      (array-ref state.body.blocks block).instructions
                      trimmed))))
              (begin
                (set! cursor first)
                (let
                  [rebuilt : (__tl_dyn-array own.OwnershipInstruction)
                    (__tl_make-array own.OwnershipInstruction total)]
                  (while (<= position held)
                    (while (and
                      (< cursor last)
                      (=
                        (array-ref state.use-indices (array-ref order cursor))
                        position))
                      (let
                        [use : i64 (array-ref order cursor)]
                        [used : i64 (array-ref state.use-places use)]
                        (cond
                          ;; The binder's storage ends (Rust's `StorageDead`): a
                          ;; loan of it still live here conflicts.
                          [(< used 0)
                            (let
                              [place : i64 (- -2 used)]
                              (unless
                                (and
                                  (normalize-i64-member?
                                    (& state.view-alias-places)
                                    place)
                                  (not
                                    (normalize-i64-member?
                                      (& state.frame-view-places)
                                      place)))
                                (when
                                  (array-ref borrowed place)
                                  (try (normalize-charge! state 1 1 0))
                                  (set!
                                    (array-ref rebuilt filled)
                                    (own.OwnershipInstruction
                                      (own.OwnershipOperation.Invalidate
                                        (normalize-place-id (& state) place))
                                      (own.ownership-source-copy
                                        (&
                                          (array-ref state.body.places place).source))))
                                  (normalize-i64s-push!
                                    (&mut state.retired-blocks)
                                    block)
                                  (normalize-i64s-push!
                                    (&mut state.retired-indices)
                                    filled)
                                  (set! filled (+ filled 1)))
                                (when
                                  (normalize-i64-member?
                                    (& state.frame-view-places)
                                    place)
                                  (let
                                    [oi : i64 0]
                                    (while (<
                                      oi
                                      (array-length state.opaque-binders))
                                      (let
                                        [opaque : i64
                                          (array-ref state.opaque-places oi)]
                                        (when
                                          (and
                                            (=
                                              (array-ref
                                                state.opaque-binders
                                                oi)
                                              place)
                                            (array-ref borrowed opaque))
                                          (try (normalize-charge! state 1 1 0))
                                          (set!
                                            (array-ref rebuilt filled)
                                            (own.OwnershipInstruction
                                              (own.OwnershipOperation.Invalidate
                                                (normalize-place-id
                                                  (& state)
                                                  opaque))
                                              (own.ownership-source-copy
                                                (&
                                                  (array-ref
                                                    state.body.places
                                                    opaque).source))))
                                          (normalize-i64s-push!
                                            (&mut state.retired-blocks)
                                            block)
                                          (normalize-i64s-push!
                                            (&mut state.retired-indices)
                                            filled)
                                          (set! filled (+ filled 1))))
                                      (set! oi (+ oi 1)))))))]
                          [else
                            (let
                              [through : i64 (array-ref lenders used)]
                              [loan : i64 -1]
                              ;; The use's loans: its place's row, or for a
                              ;; reassigned binding the rows of the value places
                              ;; it reads instead.
                              (normalize-use-loans!
                                (& state)
                                bits
                                words
                                alt-start
                                alt-count
                                alt-places
                                use
                                (&mut demanded))
                              (set!
                                loan
                                (normalize-next-loan (& demanded) 0 words 0))
                              (while (>= loan 0)
                                (let
                                  ;; The root whose value holds the loan.
                                  [holder : i64
                                    (if (and
                                      (>= through 0)
                                      (= (array-ref alt-count use) 0)
                                      (!=
                                        (bit-and
                                          (array-ref
                                            bits
                                            (+ (* through words) (/ loan 64)))
                                          (shl 1 (bit-and loan 63)))
                                        0))
                                      through
                                      used)]
                                  (try (normalize-charge! state 1 1 0))
                                  (set!
                                    (array-ref rebuilt filled)
                                    (own.OwnershipInstruction
                                      (own.OwnershipOperation.MayUseLoan
                                        (normalize-loan-id (& state) loan)
                                        (normalize-place-id (& state) holder))
                                      (if (< position held)
                                        (own.ownership-source-copy
                                          (& (array-ref old position).source))
                                        (own.ownership-source-copy
                                          (&
                                            (array-ref state.body.blocks block).source)))))
                                  (set! filled (+ filled 1)))
                                (set!
                                  loan
                                  (normalize-next-loan
                                    (& demanded)
                                    0
                                    words
                                    (+ loan 1)))))])
                        (set! cursor (+ cursor 1))))
                    ;; The old instruction moves to its new position, bitwise
                    ;; (`old` is never read again).
                    (when
                      (< position held)
                      (set!
                        (array-ref rebuilt filled)
                        (unsafe
                          (ptr-read (ptr-offset (__tl_array-data old) position))))
                      (set! filled (+ filled 1)))
                    (set! position (+ position 1)))
                  (set! (array-ref state.instruction-counts block) filled)
                  (set!
                    (array-ref state.body.blocks block).instructions
                    rebuilt))
                ;; Every use was placed (filling the block exactly) or this fails.
                (unless
                  (= cursor last)
                  (return
                    (normalize-unit-structural
                      "ownership normalization: unordered reference use")))))))
        (set! block (+ block 1))))
    (NormalizeUnit.Ok unit)))

;; The field name of owned box contents (`normalize-box-contents!`): no source
;; name, so a diagnostic names a place inside them by their box.
(define normalize-box-contents-name : i64
  -4611686018427387904)

;; The field name ids from a place's root to the place itself; a place inside
;; owned box contents is named by its box.
(define (normalize-place-fields
  [state : (& state NormalizeState)]
  [place : i64]) : (__tl_dyn-array i64)
  (let
    [reversed : (__tl_dyn-array i64) (normalize-no-i64s)]
    [fields : (__tl_dyn-array i64) (normalize-no-i64s)]
    [current : i64 place]
    (while (>=
      (own.ownership-parent (& (array-ref state.body.places current)))
      0)
      (if (= (array-ref state.field-names current) normalize-box-contents-name)
        (set! reversed (normalize-no-i64s))
        (normalize-push! reversed (array-ref state.field-names current)))
      (set!
        current
        (own.ownership-parent (& (array-ref state.body.places current)))))
    (set! current (- (array-length reversed) 1))
    (while (>= current 0)
      (normalize-push! fields (array-ref reversed current))
      (set! current (- current 1)))
    fields))

;; The root place of a field place (the place itself for a root).
(define (normalize-place-root [state : (& state NormalizeState)] [place : i64]) : i64
  (let
    [current : i64 place]
    (while (>=
      (own.ownership-parent (& (array-ref state.body.places current)))
      0)
      (set!
        current
        (own.ownership-parent (& (array-ref state.body.places current)))))
    current))

(define (normalize-binder-name [state : (& state NormalizeState)] [place : i64]) : i64
  (let
    [name : i64 -1]
    [index : i64 0]
    (while (< index state.binder-count)
      (when
        (= (array-ref state.binders index).place place)
        (set! name (array-ref state.binders index).name))
      (set! index (+ index 1)))
    (set! index 0)
    (while (< index (array-length state.referent-places))
      (when
        (= (array-ref state.referent-places index) place)
        (set! name (array-ref state.referent-names index)))
      (set! index (+ index 1)))
    ;; A local reference's opaque referent is named by the reference, one held
    ;; in a part (a field, an element) by the binder holding that part.
    (set! index 0)
    (while (and (< name 0) (< index (array-length state.opaque-places)))
      (when
        (= (array-ref state.opaque-places index) place)
        (set!
          name
          (normalize-binder-name
            state
            (normalize-place-root state (array-ref state.opaque-binders index)))))
      (set! index (+ index 1)))
    (set! index 0)
    (while (and (< name 0) (< index (array-length state.arena-box-places)))
      (when
        (= (array-ref state.arena-box-places index) place)
        (set!
          name
          (normalize-binder-name
            state
            (normalize-place-root
              state
              (array-ref state.arena-box-binders index)))))
      (set! index (+ index 1)))
    name))

;; --- Move diagnostics ------------------------------------------------------
;;
;; The core reports the first read of an empty place. When that place is a
;; source binder, the report names it and a move that left it empty: one that
;; reaches the failing read without passing a reinitialization. A failing move
;; that reaches itself through a back edge is a loop-carried owner. A failure
;; that fits neither keeps the core's own message.
;; A move of the place, a field of it, or a place containing it.
(define (normalize-moves-place?
  [body : (& body own.OwnershipBody)]
  [op : (& op own.OwnershipOperation)]
  [place : i64]) : bool
  (match op
    [(own.OwnershipOperation.Move source _)
      (own.ownership-overlap? body source.index place)]
    ;; An arena destroy or rewind ends the values it invalidates.
    [(or (own.OwnershipOperation.Consume target)
         (own.OwnershipOperation.Invalidate target))
      (own.ownership-overlap? body target.index place)]
    [_ false]))

;; A write of the place or of a place containing it reinitializes it.
(define (normalize-writes-place?
  [body : (& body own.OwnershipBody)]
  [op : (& op own.OwnershipOperation)]
  [place : i64]) : bool
  (match op
    [(or (own.OwnershipOperation.Initialize target)
         (own.OwnershipOperation.Assign target))
      (own.ownership-descendant? body place target.index)]
    [(or (own.OwnershipOperation.Copy _ dest)
         (own.OwnershipOperation.Move _ dest))
      (own.ownership-descendant? body place dest.index)]
    [_ false]))

;; Scan one block from `start`: 1 when the target position is reached, 2 when
;; a write to the place blocks this path first, 0 to continue at successors.
;; Position `(array-length instructions)` is the block's terminator.
(define (normalize-scan-block
  [body : (& body own.OwnershipBody)]
  [place : i64]
  [block : i64]
  [start : i64]
  [to-block : i64]
  [to-instruction : i64]) : i64
  (let
    [count : i64 (array-length (array-ref body.blocks block).instructions)]
    [index : i64 start]
    [result : i64 0]
    (while (and (= result 0) (<= index count))
      (cond
        [(and (= block to-block) (= index to-instruction)) (set! result 1)]
        [(and
            (< index count)
            (normalize-writes-place?
              body
              (&
                (array-ref (array-ref body.blocks block).instructions index).operation)
              place))
          (set! result 2)]
        [else unit])
      (set! index (+ index 1)))
    result))

;; Whether control from just after the move at (from-block, from-instruction)
;; reaches the target position with the place still empty.
(define (normalize-move-reaches?
  [body : (& body own.OwnershipBody)]
  [place : i64]
  [from-block : i64]
  [from-instruction : i64]
  [to-block : i64]
  [to-instruction : i64]) : bool
  (let
    [blocks : i64 (array-length body.blocks)]
    [entered : (__tl_dyn-array bool) (__tl_make-array bool blocks)]
    [pending : (__tl_dyn-array i64) (normalize-no-i64s)]
    [found : bool false]
    [head : i64 0]
    [first : i64
      (normalize-scan-block
        body
        place
        from-block
        (+ from-instruction 1)
        to-block
        to-instruction)]
    (cond
      [(= first 1) (set! found true)]
      [(= first 0) (normalize-push! pending from-block)]
      [else unit])
    (while (and (not found) (< head (array-length pending)))
      (let
        [block : i64 (array-ref pending head)]
        [edge : i64 0]
        (set! head (+ head 1))
        (while (< edge 2)
          (let
            [next : i64
              (own.ownership-successor
                (& (array-ref body.blocks block).terminator)
                edge)]
            (when
              (and
                (not found)
                (>= next 0)
                (< next blocks)
                (not (array-ref entered next)))
              (set! (array-ref entered next) true)
              (match (normalize-scan-block
                body
                place
                next
                0
                to-block
                to-instruction)
                [1 (set! found true)]
                [0 (normalize-push! pending next)]
                [_ unit]))
            (set! edge (+ edge 1))))))
    found))

;; Whether `loan` is the shared reservation of a two-phase mutable borrow.
(define (normalize-reservation? [state : (& state NormalizeState)] [loan : i64]) : bool
  (let
    [index : i64 0]
    [found : bool false]
    (while (and (not found) (< index (array-length state.reservation-loans)))
      (when
        (= (array-ref state.reservation-loans index) loan)
        (set! found true))
      (set! index (+ index 1)))
    found))

;; The access kind of the operation a loan failure was reported at, or -1.
;; `place` is the failing place: a transfer into it writes it.
(define (normalize-access-kind
  [state : (& state NormalizeState)]
  [op : (& op own.OwnershipOperation)]
  [place : i64]) : i64
  (match op
    [(or (own.OwnershipOperation.Assign _) (own.OwnershipOperation.Initialize _)
         (own.OwnershipOperation.Invalidate _))
      0]
    [(own.OwnershipOperation.Move _ dest)
      (if (= dest.index place)
        0
        1)]
    [(own.OwnershipOperation.Copy _ dest)
      (if (= dest.index place)
        0
        4)]
    [(own.OwnershipOperation.Consume _) 1]
    [(own.OwnershipOperation.Borrow loan)
      (cond
        [(normalize-store-loan? state loan.index) 0]
        [(or
            (own.ownership-loan-exclusive?
              (& (array-ref state.body.loans loan.index)))
            (normalize-reservation? state loan.index))
          2]
        [else 3])]
    ;; A store through a `&mut` reference reborrows its referent; the
    ;; reborrow is that store's assignment.
    [(own.OwnershipOperation.Reborrow loan)
      (if (normalize-store-loan? state loan.index)
        0
        2)]
    [(own.OwnershipOperation.Read _) 4]
    [(own.OwnershipOperation.AccessThrough _ _ access)
      (match access
        [(own.OwnershipAccess.Read) 4]
        [(own.OwnershipAccess.Write) 0])]
    [_ -1]))

;; Whether `op` stores a value into `place` itself.
(define (normalize-stores-place?
  [op : (& op own.OwnershipOperation)]
  [place : i64]) : bool
  (match op
    [(own.OwnershipOperation.Assign target) (= target.index place)]
    [(or (own.OwnershipOperation.Copy _ dest)
         (own.OwnershipOperation.Move _ dest))
      (= dest.index place)]
    [_ false]))

;; The element a loan failure on `place` names, for the access `op` at
;; `source`: a store's literal element (its borrow or reborrow), else the
;; literal element the access selects (`normalize-literal-element-at`).
(define (normalize-failure-element
  [state : (& state NormalizeState)]
  [place : i64]
  [op : (& op own.OwnershipOperation)]
  [source : (& source own.OwnershipSource)]) : i64
  (let
    [loan : i64 (own.ownership-loan-definition op)]
    [stored : i64
      (if (< loan 0)
        -1
        (normalize-store-element state loan))]
    (if (>= stored 0)
      stored
      (normalize-literal-element-at state place source))))

;; The literal index an access at `source` selects in array place `place`,
;; read off the occurrence formed there: a formed place (or the place a
;; taken value or a borrow forms) that indexes `place` itself (not an exact
;; element path) by a nonnegative integer literal. -1 otherwise. Searched
;; only for a diagnostic.
(define (normalize-literal-element-at
  [state : (& state NormalizeState)]
  [place : i64]
  [source : (& source own.OwnershipSource)]) : i64
  (let
    [node : i64 0]
    [element : i64 -1]
    (while (and (< element 0) (< node (array-length state.nodes)))
      (let
        [candidate : (& state NormalizeNode) (& (array-ref state.nodes node))]
        [formed : i64
          (if (and
            (= candidate.source.line source.line)
            (= candidate.source.column source.column))
            (match (& candidate.operation)
              [(NormalizeOperation.FormPlace _) node]
              [(or (NormalizeOperation.TakePlace) (NormalizeOperation.Borrow _))
                (normalize-retained-child state node 0)]
              [_ -1])
            -1)]
        [literal : i64
          (if (and
            (>= formed 0)
            (match (& (array-ref state.nodes formed).operation)
              [(NormalizeOperation.FormPlace _) true]
              [_ false])
            (= (array-ref state.nodes formed).result-place place)
            (= (array-length (array-ref state.nodes formed).children) 1)
            (!=
              (array-ref state.body.places place).type.index
              (array-ref state.nodes formed).type))
            (normalize-retained-child state formed 0)
            -1)]
        (when
          (>= literal 0)
          (match (& (array-ref state.nodes literal).operation)
            [(NormalizeOperation.Literal (ast.AstLiteral.Int value _))
              (when (>= value 0) (set! element value))]
            [_ unit])))
      (set! node (+ node 1)))
    element))

;; The instruction of `failure`'s block the conflicting access is: the
;; failing one, unless that issues a direct loan of an opaque referent, issued
;; just before the one access it spans (`normalize-issue-deferred!`): then
;; that access, a read or write through the loan, a reborrow of it, or a
;; store's borrow of its place.
(define (normalize-failure-access
  [state : (& state NormalizeState)]
  [failure : (& failure own.OwnershipFailure)]) : i64
  (let
    [body : (& state own.OwnershipBody) (& state.body)]
    [instructions : (& state (__tl_dyn-array own.OwnershipInstruction))
      (& (array-ref body.blocks failure.block).instructions)]
    [issued : i64
      (own.ownership-loan-definition
        (& (array-ref instructions failure.instruction).operation))]
    [place : i64
      (if (< issued 0)
        -1
        (array-ref body.loans issued).place.index)]
    [at : i64 (+ failure.instruction 1)]
    (when
      (or
        (< place 0)
        (>= (own.ownership-loan-parent (& (array-ref body.loans issued))) 0)
        (not
          (normalize-i64-member?
            (& state.opaque-places)
            (normalize-opaque-loan-place state issued)))
        (normalize-i64-member? (& state.referent-access-loans) issued))
      (return failure.instruction))
    (while (< at (array-length instructions))
      (let
        [op : (& state own.OwnershipOperation)
          (& (array-ref instructions at).operation)]
        [defined : i64 (own.ownership-loan-definition op)]
        (when
          (or
            (and
              (= (own.ownership-loan-used op) issued)
              (match op
                [(own.OwnershipOperation.AccessThrough _ _ _) true]
                [_ false]))
            (and
              (>= defined 0)
              (or
                (=
                  (own.ownership-loan-parent (& (array-ref body.loans defined)))
                  issued)
                (= (array-ref body.loans defined).place.index place))))
          (return at)))
      (set! at (+ at 1)))
    failure.instruction))

;; The move whose referent write (`normalize-access-referents!`) the
;; instruction at `at` is, or -1: only such writes and loan uses stand between
;; it and the move, which has its source. A move out of box contents is the
;; box's `Consume`, of a box `place` (the failing access's) stands behind; a
;; `Consume` of an operand after its access is no such move.
(define (normalize-referent-write-move
  [state : (& state NormalizeState)]
  [instructions : (& instructions (__tl_dyn-array own.OwnershipInstruction))]
  [at : i64]
  [place : i64]) : i64
  (let
    [source : (& instructions own.OwnershipSource)
      (& (array-ref instructions at).source)]
    [next : i64 at]
    [access? : bool true]
    (while (and access? (< next (array-length instructions)))
      (set!
        access?
        (match (& (array-ref instructions next).operation)
          [(own.OwnershipOperation.AccessThrough _ _ access)
            (match access
              [(own.OwnershipAccess.Read) false]
              [(own.OwnershipAccess.Write) true])]
          [(own.OwnershipOperation.Borrow _) true]
          [(own.OwnershipOperation.MayUseLoan _ _) (> next at)]
          [_ false]))
      (when access? (set! next (+ next 1))))
    (if (and
      (> next at)
      (< next (array-length instructions))
      (= (array-ref instructions next).source.line source.line)
      (= (array-ref instructions next).source.column source.column)
      (= (array-ref instructions next).source.expansion source.expansion)
      (match (& (array-ref instructions next).operation)
        [(own.OwnershipOperation.Move _ _) true]
        [(own.OwnershipOperation.Consume consumed)
          (normalize-behind? state place consumed.index)]
        [_ false]))
      next
      -1)))

;; Whether synthetic referent `place` (or a part of it) stands behind a
;; reference held in `holder` or a part of it, directly or through further
;; referents (`normalize-note-deref!`).
(define (normalize-behind?
  [state : (& state NormalizeState)]
  [place : i64]
  [holder : i64]) : bool
  (let
    [cursor : i64 place]
    [steps : i64 0]
    (while (and (>= cursor 0) (< steps state.place-count))
      (let
        [through : i64
          (array-ref state.place-deref (normalize-place-root state cursor))]
        (when
          (and
            (>= through 0)
            (own.ownership-descendant? (& state.body) through holder))
          (return true))
        (set! cursor through)
        (set! steps (+ steps 1))))
    false))

;; The place a `Move` or `Consume` takes the value of, or -1.
(define (normalize-moved-place [op : (& op own.OwnershipOperation)]) : i64
  (match op
    [(own.OwnershipOperation.Move source _) source.index]
    [(own.OwnershipOperation.Consume place) place.index]
    [_ -1]))

;; The diagnostic, and the source of the access it names (the failure is
;; reported there).
(defenum NormalizeBorrowDiagnosticResult
  (Some OwnershipBorrowDiagnostic own.OwnershipSource)
  (No))

;; The binder place whose `ArenaEnd` made the failing instruction, an
;; Invalidate of a lender's marker after the end's sentinel, or -1.
(define (normalize-ended-arena
  [state : (& state NormalizeState)]
  [failure : (& failure own.OwnershipFailure)])
  (:cold) : i64
  (let
    [instructions : (& state (__tl_dyn-array own.OwnershipInstruction))
      (& (array-ref state.body.blocks failure.block).instructions)]
    [at : i64 failure.instruction]
    [ended : i64 -1]
    (while (and (< ended 0) (>= at 0))
      (match (& (array-ref instructions at).operation)
        [(own.OwnershipOperation.Invalidate _) (set! at (- at 1))]
        [(own.OwnershipOperation.Assign place)
          (when
            (< at failure.instruction)
            (set!
              ended
              (- (normalize-table-ref (& state.arena-ends) place.index) 1)))
          (set! at -1)]
        [_ (set! at -1)]))
    ended))

(define (normalize-borrow-diagnostic
  [state : (& state NormalizeState)]
  [failure : (& failure own.OwnershipFailure)])
  (:cold) : NormalizeBorrowDiagnosticResult
  (let
    [body : (& state own.OwnershipBody) (& state.body)]
    [name : i64 -1]
    (unless
      (and
        (match (& failure.kind)
          [(own.OwnershipFailureKind.Loan) true]
          [_ false])
        (>= failure.place 0)
        (>= failure.conflicting-loan 0)
        (< failure.conflicting-loan (array-length body.loans))
        (>= failure.block 0)
        (< failure.block (array-length body.blocks))
        (>= failure.instruction 0)
        (<
          failure.instruction
          (array-length (array-ref body.blocks failure.block).instructions)))
      (return NormalizeBorrowDiagnosticResult.No))
    ;; An arena end's conflict (`normalize-authority-uses!`): the ended binder
    ;; and where the arena's lender was made.
    (let
      [ended : i64 (normalize-ended-arena state failure)]
      (when
        (>= ended 0)
        (return
          (NormalizeBorrowDiagnosticResult.Some
            (OwnershipBorrowDiagnostic
              (normalize-binder-name state ended)
              (normalize-no-i64s)
              8
              (own.ownership-source-copy
                (& (array-ref body.loans failure.conflicting-loan).source))
              -1
              -1)
            (own.ownership-source-copy (& failure.source))))))
    (set!
      name
      (normalize-binder-name state (normalize-place-root state failure.place)))
    (let
      [instructions : (& state (__tl_dyn-array own.OwnershipInstruction))
        (& (array-ref body.blocks failure.block).instructions)]
      ;; A move's write of a referent behind the moved place reports as that
      ;; move, of the place it moves.
      [move : i64
        (normalize-referent-write-move
          state
          instructions
          failure.instruction
          failure.place)]
      [move? : bool (>= move 0)]
      [_moved : unit
        (when
          move?
          (set!
            name
            (normalize-binder-name
              state
              (normalize-place-root
                state
                (normalize-moved-place
                  (& (array-ref instructions move).operation))))))]
      ;; The conflicting access, which an opaque-referent loan's issue only
      ;; precedes (`normalize-failure-access`).
      [at : i64
        (if move?
          failure.instruction
          (normalize-failure-access state failure))]
      [op : (& state own.OwnershipOperation)
        (& (array-ref instructions at).operation)]
      [source : (& state own.OwnershipSource)
        (& (array-ref instructions at).source)]
      [read : i64 (normalize-access-kind state op failure.place)]
      ;; The initialization read before a Copy destination's store reports
      ;; as the assignment it belongs to.
      [access : i64
        (cond
          [move? 1]
          [(and
              (= read 4)
              (< (+ at 1) (array-length instructions))
              (normalize-stores-place?
                (& (array-ref instructions (+ at 1)).operation)
                failure.place))
            0]
          [else read])]
      ;; An assignment a call made for a global it may assign (#7904).
      [effect : i64
        (match op
          [(own.OwnershipOperation.Assign _)
            (normalize-global-effect-at state failure.place source)]
          [_ -1])]
      (if (or (< name 0) (< access 0))
        NormalizeBorrowDiagnosticResult.No
        (NormalizeBorrowDiagnosticResult.Some
          (OwnershipBorrowDiagnostic
            name
            (let
              [fields : (__tl_dyn-array i64)
                (normalize-place-fields state failure.place)]
              [element : i64
                (normalize-failure-element state failure.place op source)]
              (when
                (>= element 0)
                (normalize-push! fields (normalize-element-field element)))
              fields)
            (if (>= effect 0)
              6
              access)
            (own.ownership-source-copy
              (& (array-ref body.loans failure.conflicting-loan).source))
            (if (>= effect 0)
              (array-ref state.effect-callees effect)
              -1)
            (if (>= effect 0)
              (array-ref state.effect-globals effect)
              -1))
          (own.ownership-source-copy source))))))

(defenum NormalizeMoveDiagnosticResult
  (Some OwnershipMoveDiagnostic)
  (No))

;; --- Borrows that outlive their storage (#8890) ----------------------------
;;
;; A loan conflict at a retirement (`normalize-retire!`) is a borrow still live
;; where the storage it borrows ends. It is reported at the borrow, with the
;; use that needs it: the first instruction past the retirement demanding the
;; loan. Such a use at a return is the returned value; the exit holder's use
;; means the loan sits in a signature region, storage the caller keeps, and
;; the store that put it there is the last use before the retirement.
(defenum NormalizeEscapeResult
  (Some OwnershipEscapeDiagnostic)
  (No))

;; The loan instruction `op` demands (a `MayUseLoan` or `UseLoan` of it), or
;; -1; `holder` receives the `MayUseLoan`'s holder (-1 otherwise).
(define (normalize-demanded-loan
  [op : (& op own.OwnershipOperation)]
  [holder : (&mut holder i64)]) : i64
  (match op
    [(own.OwnershipOperation.MayUseLoan loan held)
      (set! (deref holder) held.index)
      loan.index]
    [(own.OwnershipOperation.UseLoan loan)
      (set! (deref holder) -1)
      loan.index]
    [_ -1]))

;; Whether the instructions of `block` from `index` on are all loan uses and
;; the block returns: a use there is a use at the return.
(define (normalize-return-use?
  [body : (& body own.OwnershipBody)]
  [block : i64]
  [index : i64]) : bool
  (let
    [instructions : (& body (__tl_dyn-array own.OwnershipInstruction))
      (& (array-ref body.blocks block).instructions)]
    [at : i64 index]
    [holder : i64 -1]
    (while (< at (array-length instructions))
      (when
        (<
          (normalize-demanded-loan
            (& (array-ref instructions at).operation)
            (&mut holder))
          0)
        (return false))
      (set! at (+ at 1)))
    (match (& (array-ref body.blocks block).terminator)
      [(own.OwnershipTerminator.Return _) true]
      [_ false])))

;; The first use of `loan` after position `index` of `block`, along the edges
;; (`forward?`), or the last one before it against them, by breadth: its block
;; and instruction, packed as `block * 2^32 + instruction`, and its holder in
;; `holder`; -1 when there is none. Going backward, the exit holder's uses
;; (`skip`) are passed over.
(define (normalize-loan-use-near
  [state : (& state NormalizeState)]
  [preds : (& preds NormalizePredecessors)]
  [block : i64]
  [index : i64]
  [loan : i64]
  [forward? : bool]
  [skip : i64]
  [holder : (&mut holder i64)]) : i64
  (let
    [body : (& state own.OwnershipBody) (& state.body)]
    [blocks : i64 (array-length body.blocks)]
    [visited : (__tl_dyn-array bool) (__tl_make-array bool blocks)]
    [queue : (__tl_dyn-array i64) (__tl_make-array i64 (+ blocks 1))]
    [head : i64 0]
    [tail : i64 1]
    [first? : bool true]
    (set! (array-ref queue 0) block)
    (while (< head tail)
      (let
        [current : i64 (array-ref queue head)]
        [count : i64
          (array-length (array-ref body.blocks current).instructions)]
        [at : i64
          (cond
            [(and first? forward?) (+ index 1)]
            [first? (- index 1)]
            [forward? 0]
            [else (- count 1)])]
        (set! head (+ head 1))
        (set! first? false)
        (while (and (>= at 0) (< at count))
          (when
            (and
              (=
                (normalize-demanded-loan
                  (&
                    (array-ref (array-ref body.blocks current).instructions at).operation)
                  holder)
                loan)
              (or forward? (!= (deref holder) skip)))
            (return (+ (* current 4294967296) at)))
          (set!
            at
            (if forward?
              (+ at 1)
              (- at 1))))
        ;; The next blocks: successors forward, predecessors backward.
        (let
          [edge : i64
            (if forward?
              0
              (array-ref preds.start current))]
          [end : i64
            (if forward?
              2
              (array-ref preds.start (+ current 1)))]
          (while (< edge end)
            (let
              [next : i64
                (if forward?
                  (own.ownership-successor
                    (& (array-ref body.blocks current).terminator)
                    edge)
                  (array-ref preds.list edge))]
              (when
                (and (>= next 0) (< next blocks) (not (array-ref visited next)))
                (set! (array-ref visited next) true)
                (set! (array-ref queue tail) next)
                (set! tail (+ tail 1))))
            (set! edge (+ edge 1))))))
    -1))

;; The diagnostic of a loan conflict at a retirement, or No.
(define (normalize-escape-diagnostic
  [state : (& state NormalizeState)]
  [failure : (& failure own.OwnershipFailure)])
  (:cold) : NormalizeEscapeResult
  (let
    [body : (& state own.OwnershipBody) (& state.body)]
    [retired : i64 0]
    [found? : bool false]
    (unless
      (and
        (match (& failure.kind)
          [(own.OwnershipFailureKind.Loan) true]
          [_ false])
        (>= failure.conflicting-loan 0)
        (< failure.conflicting-loan (array-length body.loans))
        (>= failure.block 0)
        (< failure.block (array-length body.blocks)))
      (return NormalizeEscapeResult.No))
    (while (and (not found?) (< retired state.retired-blocks.len))
      (when
        (and
          (= (array-ref state.retired-blocks.items retired) failure.block)
          (=
            (array-ref state.retired-indices.items retired)
            failure.instruction))
        (set! found? true))
      (set! retired (+ retired 1)))
    (unless found? (return NormalizeEscapeResult.No))
    (let
      [place : i64
        (match (&
          (array-ref
            (array-ref body.blocks failure.block).instructions
            failure.instruction).operation)
          [(own.OwnershipOperation.Invalidate retired-place)
            retired-place.index]
          [_ -1])]
      [loan : i64 failure.conflicting-loan]
      [preds : NormalizePredecessors (normalize-block-predecessors state)]
      [holder : i64 -1]
      [later : i64
        (normalize-loan-use-near
          state
          (& preds)
          failure.block
          failure.instruction
          loan
          true
          -1
          (&mut holder))]
      [later-block : i64 (/ later 4294967296)]
      [later-index : i64 (% later 4294967296)]
      [kind : i64
        (cond
          [(< later 0) 3]
          [(= holder state.exit-holder) 3]
          [(and
              (>= holder 0)
              (normalize-return-use? body later-block (+ later-index 1)))
            (if (> (normalize-reference-kind state holder) 0)
              1
              2)]
          [else 0])]
      [store-holder : i64 -1]
      [store : i64
        (if (= kind 3)
          (normalize-loan-use-near
            state
            (& preds)
            failure.block
            failure.instruction
            loan
            false
            state.exit-holder
            (&mut store-holder))
          -1)]
      (when (< place 0) (return NormalizeEscapeResult.No))
      (NormalizeEscapeResult.Some
        (OwnershipEscapeDiagnostic
          ;; A temporary's binder name is the expansion's own.
          (if (= (normalize-binder-owner state place) 7)
            -1
            (normalize-binder-name state place))
          (normalize-i64-member? (& state.function-places) place)
          (= (normalize-binder-owner state place) 8)
          kind
          (own.ownership-source-copy (& (array-ref body.loans loan).source))
          (cond
            [(and (= kind 3) (>= store 0))
              (own.ownership-source-copy
                (&
                  (array-ref
                    (array-ref body.blocks (/ store 4294967296)).instructions
                    (% store 4294967296)).source))]
            [(= kind 3)
              (own.ownership-source-copy (& (array-ref body.loans loan).source))]
            [(> kind 0)
              (own.ownership-source-copy
                (& (array-ref body.places holder).source))]
            [else
              (own.ownership-source-copy
                (&
                  (array-ref
                    (array-ref body.blocks later-block).instructions
                    later-index).source))]))))))

(define (normalize-move-diagnostic
  [state : (& state NormalizeState)]
  [failure : (& failure own.OwnershipFailure)])
  (:cold) : NormalizeMoveDiagnosticResult
  (let
    [body : (& state own.OwnershipBody) (& state.body)]
    [place : i64 failure.place]
    [block : i64 failure.block]
    [instruction : i64 failure.instruction]
    [name : i64 -1]
    (unless
      (and
        (match (& failure.kind)
          [(own.OwnershipFailureKind.Uninitialized) true]
          [_ false])
        (>= place 0)
        (< place (array-length body.places))
        (>= block 0)
        (< block (array-length body.blocks))
        (>= instruction 0)
        (<=
          instruction
          (array-length (array-ref body.blocks block).instructions)))
      (return NormalizeMoveDiagnosticResult.No))
    (set! name (normalize-binder-name state (normalize-place-root state place)))
    (when (< name 0) (return NormalizeMoveDiagnosticResult.No))
    (when
      (and
        (<
          instruction
          (array-length (array-ref body.blocks block).instructions))
        (or
          (normalize-moves-place?
            body
            (&
              (array-ref (array-ref body.blocks block).instructions instruction).operation)
            place)
          (normalize-affine-move-at? body block instruction place))
        (normalize-move-reaches? body place block instruction block instruction))
      (return
        (NormalizeMoveDiagnosticResult.Some
          (OwnershipMoveDiagnostic
            name
            (normalize-place-fields state place)
            true
            (own.ownership-source-copy (& failure.source))
            (normalize-place-fields state place)))))
    ;; An arena destroy or rewind that ended the value (or a value holding
    ;; it) is named first, as the invalidated binder; then a move.
    (match (normalize-move-search state place block instruction true)
      [(NormalizeMoveDiagnosticResult.Some diagnostic)
        (NormalizeMoveDiagnosticResult.Some diagnostic)]
      [(NormalizeMoveDiagnosticResult.No)
        (normalize-move-search state place block instruction false)])))

;; The first move (`invalidations?`: Invalidate) of `place` or of a place
;; overlapping it that reaches the failing position. An Invalidate of a place
;; containing `place` names that place.
;; An affine handle's move: a copy out of the place, then its Invalidate.
(define (normalize-affine-move-at?
  [body : (& body own.OwnershipBody)]
  [block : i64]
  [instruction : i64]
  [place : i64]) : bool
  (let
    [instructions : (& body (__tl_dyn-array own.OwnershipInstruction))
      (& (array-ref body.blocks block).instructions)]
    (and
      (< (+ instruction 1) (array-length instructions))
      (match (& (array-ref instructions instruction).operation)
        [(own.OwnershipOperation.Copy source _) (= source.index place)]
        [_ false])
      (match (& (array-ref instructions (+ instruction 1)).operation)
        [(own.OwnershipOperation.Invalidate target) (= target.index place)]
        [_ false]))))

(define (normalize-move-search
  [state : (& state NormalizeState)]
  [place : i64]
  [block : i64]
  [instruction : i64]
  [invalidations? : bool]) : NormalizeMoveDiagnosticResult
  (let
    [body : (& state own.OwnershipBody) (& state.body)]
    [move-block : i64 0]
    (while (< move-block (array-length body.blocks))
      (let
        [move-index : i64 0]
        (while (<
          move-index
          (array-length (array-ref body.blocks move-block).instructions))
          (let
            [op : (& body own.OwnershipOperation)
              (&
                (array-ref
                  (array-ref body.blocks move-block).instructions
                  move-index).operation)]
            [target : i64
              (match op
                [(own.OwnershipOperation.Invalidate ended) ended.index]
                [_ -1])]
            (when
              (and
                (if invalidations?
                  (and (>= target 0) (own.ownership-overlap? body target place))
                  (normalize-moves-place? body op place))
                (normalize-move-reaches?
                  body
                  place
                  move-block
                  move-index
                  block
                  instruction))
              (let
                ;; A use of a part of a moved or ended value names that
                ;; value (Rust: "use of moved value: `h`" for `h.fd`).
                [moved : i64
                  (match op
                    [(own.OwnershipOperation.Invalidate ended) ended.index]
                    [(own.OwnershipOperation.Move source _) source.index]
                    [(own.OwnershipOperation.Consume consumed) consumed.index]
                    [_ -1])]
                [named : i64
                  (if (and
                    (>= moved 0)
                    (own.ownership-descendant? body place moved))
                    moved
                    place)]
                (return
                  (NormalizeMoveDiagnosticResult.Some
                    (OwnershipMoveDiagnostic
                      (normalize-binder-name
                        state
                        (normalize-place-root state named))
                      (normalize-place-fields state named)
                      false
                      (own.ownership-source-copy
                        (&
                          (array-ref
                            (array-ref body.blocks move-block).instructions
                            move-index).source))
                      (normalize-place-fields
                        state
                        (if (>= moved 0)
                          moved
                          place)))))))
            (set! move-index (+ move-index 1))))
        (set! move-block (+ move-block 1))))
    NormalizeMoveDiagnosticResult.No))

(define (ownership-normalize!
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [root : typed.TypedOccurrenceId]
  [return-type : typed.TypedTypeId]
  [classes : (__tl_dyn-array OwnershipNormalizeTypeClass)]
  [limits : OwnershipNormalizeLimits]) : OwnershipNormalizeResult
  (ownership-normalize-with-products!
    store
    lease
    root
    return-type
    classes
    (__tl_make-array OwnershipNormalizeProduct 0)
    (ownership-normalize-variances-empty)
    (ownership-normalize-global-writes-empty)
    limits))

;; A signature lifetime is the caller's region: whatever a body stores into a
;; place whose type names one outlives the call (Rust's `'a: 'body`). Every
;; return uses a dedicated holder whose regions are all the universal ones
;; (`normalize-solve-origins!`), so such loans stay live until the body
;; leaves. The holder is never assigned, so no overwrite ends that demand.
(define (normalize-note-exit-referent-uses!
  [state : (&mut state NormalizeState)]) : NormalizeUnit
  (when
    (< state.exit-holder 0)
    (let
      [source : own.OwnershipSource
        (own.ownership-source-copy (& (array-ref state.body.blocks 0).source))]
      (set! state.exit-holder (try (normalize-local! state 0 true (& source))))))
  (let
    [block : i64 0]
    (while (< block state.block-count)
      (when
        (normalize-block-returns? (& state) block)
        (try
          (normalize-record-use!
            state
            block
            (array-ref state.instruction-counts block)
            state.exit-holder)))
      (set! block (+ block 1)))
    (NormalizeUnit.Ok unit)))

(define (normalize-block-returns?
  [state : (& state NormalizeState)]
  [block : i64]) : bool
  (match (& (array-ref state.body.blocks block).terminator)
    [(or (own.OwnershipTerminator.Return _)
         (own.OwnershipTerminator.ReturnOwned _))
      true]
    [_ false]))

;; --- Parameter storage facts for lowering (#7901, #8449) -------------------
;;
;; A by-value aggregate parameter arrives as the address of its caller's
;; storage; lowering gives a parameter private callee storage only when the
;; body may write that storage in place (`tc-body-param-write-fact`). The
;; certified body answers it: a write is a `set!` or `replace!` of a place, or
;; a `(&mut place)` borrow (every store form and two-phase mutable argument
;; borrows its receiver so), whose root local shares storage with the
;; parameter. Lowering may elide the copy that initializes or assigns a local
;; from another binder's non-primitive place, so such locals join the source's
;; storage class; a pattern binder may be a view of its scrutinee, so it joins
;; every parameter's class; a raw address (`ptr-addr-of`) escapes the graph, so
;; it makes every parameter written. The answer over-approximates: a spurious
;; write only costs a copy.
;; The names of the parameters whose storage `body` may write, or the single
;; entry -1 for every parameter.
(define (ownership-normalized-written-parameters
  [output : (& output OwnershipNormalizedBody)]) : (__tl_dyn-array i64)
  (let
    [locals : i64 (array-length output.body.locals)]
    [classes : (__tl_dyn-array i64) (__tl_make-array i64 locals)]
    [written : (__tl_dyn-array bool) (__tl_make-array bool locals)]
    [by-handle : (__tl_dyn-array i64)
      (normalize-node-handle-table (& output.nodes))]
    [by-binder : (__tl_dyn-array i64)
      (normalize-binder-handle-table (& output.binders))]
    [all : bool false]
    [index : i64 0]
    [names : (__tl_dyn-array i64) (normalize-no-i64s)]
    (while (< index locals)
      (set! (array-ref classes index) index)
      (set! index (+ index 1)))
    (set! index 0)
    (while (< index (array-length output.nodes))
      (let
        [node : (& output NormalizeNode) (& (array-ref output.nodes index))]
        (match (& node.operation)
          [(NormalizeOperation.Primitive (typed.TypedPrimitive.PtrAddrOf))
            (set! all true)]
          [(or (NormalizeOperation.AssignPlace)
               (NormalizeOperation.ReplacePlace)
               (NormalizeOperation.Borrow true))
            (let
              [target : i64 (normalize-operand-local (& output.body) node 0)]
              (when
                (>= target 0)
                (set! (array-ref written target) true)
                (normalize-storage-alias!
                  output
                  (& by-handle)
                  (& by-binder)
                  node
                  1
                  target
                  (&mut classes))))]
          [(NormalizeOperation.Initialize binder)
            (let
              [target : i64
                (normalize-binder-local output (& by-binder) (& binder.handle))]
              (when
                (>= target 0)
                (normalize-storage-alias!
                  output
                  (& by-handle)
                  (& by-binder)
                  node
                  0
                  target
                  (&mut classes))))]
          [(NormalizeOperation.Pattern (NormalizePattern.Bind binder))
            (let
              [target : i64
                (normalize-binder-local output (& by-binder) (& binder.handle))]
              [at : i64 0]
              (when
                (>= target 0)
                (while (< at (array-length output.binders))
                  (when
                    (array-ref output.binders at).parameter?
                    (let
                      [parameter : i64
                        (normalize-place-local
                          (& output.body)
                          (array-ref output.binders at).place)]
                      (when
                        (>= parameter 0)
                        (normalize-class-union! (&mut classes) target parameter))))
                  (set! at (+ at 1)))))]
          [_ unit]))
      (set! index (+ index 1)))
    (if all
      (normalize-push! names -1)
      (let
        [class-written : (__tl_dyn-array bool) (__tl_make-array bool locals)]
        [at : i64 0]
        (while (< at locals)
          (when
            (array-ref written at)
            (set!
              (array-ref class-written (normalize-class-find (&mut classes) at))
              true))
          (set! at (+ at 1)))
        (set! at 0)
        (while (< at (array-length output.binders))
          (let
            [binder : (& output NormalizeBinder)
              (& (array-ref output.binders at))]
            (when
              binder.parameter?
              (let
                [local : i64
                  (normalize-place-local (& output.body) binder.place)]
                (when
                  (and
                    (>= local 0)
                    (array-ref
                      class-written
                      (normalize-class-find (&mut classes) local)))
                  (normalize-push! names binder.name)))))
          (set! at (+ at 1)))))
    names))

;; `node`'s value operand `slot`, when it reads another binder's
;; non-primitive place (a place read or a whole binder read), joins `target`'s
;; storage class: lowering may let the destination alias it.
(define (normalize-storage-alias!
  [output : (& output OwnershipNormalizedBody)]
  [by-handle : (& by-handle (__tl_dyn-array i64))]
  [by-binder : (& by-binder (__tl_dyn-array i64))]
  [node : (& node NormalizeNode)]
  [slot : i64]
  [target : i64]
  [classes : (&mut classes (__tl_dyn-array i64))]) : unit
  (when
    (< slot (array-length node.children))
    (let
      [handle : i64 (array-ref node.children slot).handle.index]
      [value : i64
        (if (and (>= handle 0) (< handle (array-length by-handle)))
          (array-ref by-handle handle)
          -1)]
      (when
        (and
          (>= value 0)
          (>= (array-ref output.nodes value).type normalize-first-value-type))
        (let
          [source : i64
            (match (& (array-ref output.nodes value).operation)
              [(NormalizeOperation.TakePlace)
                (normalize-operand-local
                  (& output.body)
                  (& (array-ref output.nodes value))
                  0)]
              [(NormalizeOperation.Read binder)
                (normalize-binder-local output by-binder (& binder.handle))]
              [_ -1])]
          (when (>= source 0) (normalize-class-union! classes target source)))))))

;; Node index by occurrence handle index (-1 where no node is retained).
(define (normalize-node-handle-table
  [nodes : (& nodes (__tl_dyn-array NormalizeNode))]) : (__tl_dyn-array i64)
  (let
    [limit : i64 0]
    [index : i64 0]
    (while (< index (array-length nodes))
      (when
        (>= (array-ref nodes index).handle.index limit)
        (set! limit (+ (array-ref nodes index).handle.index 1)))
      (set! index (+ index 1)))
    (let
      [table : (__tl_dyn-array i64) (__tl_make-array i64 limit)]
      (set! index 0)
      (while (< index limit)
        (set! (array-ref table index) -1)
        (set! index (+ index 1)))
      (set! index 0)
      (while (< index (array-length nodes))
        (when
          (>= (array-ref nodes index).handle.index 0)
          (set! (array-ref table (array-ref nodes index).handle.index) index))
        (set! index (+ index 1)))
      table)))

;; First binder index by binder handle index (-1 where none).
(define (normalize-binder-handle-table
  [binders : (& binders (__tl_dyn-array NormalizeBinder))]) : (__tl_dyn-array
    i64)
  (let
    [limit : i64 0]
    [index : i64 0]
    (while (< index (array-length binders))
      (when
        (>= (array-ref binders index).handle.index limit)
        (set! limit (+ (array-ref binders index).handle.index 1)))
      (set! index (+ index 1)))
    (let
      [table : (__tl_dyn-array i64) (__tl_make-array i64 limit)]
      (set! index 0)
      (while (< index limit)
        (set! (array-ref table index) -1)
        (set! index (+ index 1)))
      ;; Backwards, so the first binder of an index is the one kept.
      (set! index (array-length binders))
      (while (> index 0)
        (set! index (- index 1))
        (when
          (>= (array-ref binders index).handle.index 0)
          (set! (array-ref table (array-ref binders index).handle.index) index)))
      table)))

;; The root local of `node`'s operand `slot`, or -1.
(define (normalize-operand-local
  [body : (& body own.OwnershipBody)]
  [node : (& node NormalizeNode)]
  [slot : i64]) : i64
  (if (< slot (array-length node.operands))
    (normalize-place-local body (array-ref node.operands slot))
    -1))

(define (normalize-place-local
  [body : (& body own.OwnershipBody)]
  [place : i64]) : i64
  (if (and (>= place 0) (< place (array-length body.places)))
    (array-ref body.places place).local.index
    -1))

;; The root local of the binder with this handle, or -1.
(define (normalize-binder-local
  [output : (& output OwnershipNormalizedBody)]
  [by-binder : (& by-binder (__tl_dyn-array i64))]
  [handle : (& handle typed.TypedHandle)]) : i64
  (let
    [slot : i64
      (if (and (>= handle.index 0) (< handle.index (array-length by-binder)))
        (array-ref by-binder handle.index)
        -1)]
    [index : i64 0]
    [found : i64 -1]
    ;; Equal handles share an index, so only a binder at this one can match;
    ;; the first such binder answers when it matches with a local.
    (when (< slot 0) (return -1))
    (when
      (typed.typed-handle-equal?
        (& (array-ref output.binders slot).handle)
        handle)
      (set!
        found
        (normalize-place-local
          (& output.body)
          (array-ref output.binders slot).place)))
    (while (and (< found 0) (< index (array-length output.binders)))
      (when
        (typed.typed-handle-equal?
          (& (array-ref output.binders index).handle)
          handle)
        (set!
          found
          (normalize-place-local
            (& output.body)
            (array-ref output.binders index).place)))
      (set! index (+ index 1)))
    found))

(define (normalize-class-find
  [classes : (&mut classes (__tl_dyn-array i64))]
  [local : i64]) : i64
  (let
    [at : i64 local]
    (while (!= (array-ref classes at) at)
      (set! (array-ref classes at) (array-ref classes (array-ref classes at)))
      (set! at (array-ref classes at)))
    at))

(define (normalize-class-union!
  [classes : (&mut classes (__tl_dyn-array i64))]
  [left : i64]
  [right : i64]) : unit
  (let
    [a : i64 (normalize-class-find classes left)]
    [b : i64 (normalize-class-find classes right)]
    (when (!= a b) (set! (array-ref classes a) b))))

;; The arena lender lane (#9256 G1): the lenders of a body with a committed
;; lender site, the places that may hold each, and the lenders each use
;; demands. Nothing in the core body, ordinary origins, points-to or
;; MayUseLoan emission consumes it in G1; G2 connects it to arena ends.
;; Lender `i` is its committed typed site, never a region name; its loan bit
;; is `i` in the lane's own rows.
(defstruct OwnershipArenaLender
  (site typed.TypedHandle)
  ;; The place it is minted on (a scope's or brand's is -1).
  (anchor i64)
  ;; 0 an owner creation, 1 a scoped arena, 2 an invalidated brand.
  (kind i64)
  (region i64))

(defstruct OwnershipNormalizedArena
  (lenders (__tl_dyn-array OwnershipArenaLender))
  (words i64)
  ;; Per place, the lenders its value may hold (`words` words each).
  (rows (__tl_dyn-array i64))
  ;; Per use of the lane, at its coordinates before ordinary demand
  ;; insertion: the used root (`-2 - place` a retirement, demanding none)
  ;; and the lenders it demands.
  (use-blocks (__tl_dyn-array i64))
  (use-indices (__tl_dyn-array i64))
  (use-places (__tl_dyn-array i64))
  (use-rows (__tl_dyn-array i64))
  ;; An `:invalidate` call's operand that holds a lender the call ends under
  ;; a lifetime its callee takes to outlive the call, and that lender
  ;; (`normalize-lender-passed!`); -1 each for none.
  (passed i64)
  (passed-lender i64))

(defenum OwnershipNormalizedLenders
  (Clear)
  ;; The lane ran out of its budget: its lenders are unknown, never absent.
  (Exhausted)
  (Gated (__tl_dyn-array OwnershipNormalizedArena)))

(define (normalize-clone-i64-array [src : (& (__tl_dyn-array i64))]) : (__tl_dyn-array
    i64)
  (let
    [count : i64 (array-length src)]
    [dst : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [index : i64 0]
    (while (< index count)
      (set! (array-ref dst index) (array-ref src index))
      (set! index (+ index 1)))
    dst))

(define (normalize-clone-bool-array [src : (& (__tl_dyn-array bool))]) : (__tl_dyn-array
    bool)
  (let
    [count : i64 (array-length src)]
    [dst : (__tl_dyn-array bool) (__tl_make-array bool count)]
    [index : i64 0]
    (while (< index count)
      (set! (array-ref dst index) (array-ref src index))
      (set! index (+ index 1)))
    dst))

;; The ordinary notes, kept while the lane extends and splits them in place.
(defstruct NormalizeLenderSaved
  (from (__tl_dyn-array i64))
  (to (__tl_dyn-array i64))
  (from-place (__tl_dyn-array i64))
  (to-place (__tl_dyn-array i64))
  (outlives (__tl_dyn-array bool))
  (contents (__tl_dyn-array bool))
  (blocks (__tl_dyn-array i64))
  (indices (__tl_dyn-array i64))
  (places (__tl_dyn-array i64))
  (origins (__tl_dyn-array i64))
  (loans (__tl_dyn-array i64))
  (kinds (__tl_dyn-array i64)))

;; The lender lane's variance of nominal `name`'s lifetime `index`: 2
;; bivariant (no position), 1 covariant, 0 invariant (also when undeclared).
(define (normalize-lender-variance
  [variances : (& variances OwnershipNormalizeVariances)]
  [name : i64]
  [index : i64]) : i64
  (match (& variances.lenders)
    [(OwnershipNormalizeLenderInput.Gated inputs)
      (let
        [at : i64 0]
        (while (< at (array-length variances.names))
          (when
            (and
              (= (array-ref variances.names at) name)
              (< index (array-ref variances.counts at)))
            (let
              [slot : i64 (+ (array-ref variances.starts at) index)]
              (return
                (cond
                  [(array-ref (array-ref inputs 0).bivariant slot) 2]
                  [(array-ref variances.covariant slot) 1]
                  [(and
                      (< slot (array-length (array-ref inputs 0).owner-brand))
                      (array-ref (array-ref inputs 0).owner-brand slot))
                    1]
                  [else 0]))))
          (set! at (+ at 1)))
        0)]
    [_ 0]))

(define (normalize-lender-flag
  [state : (& state NormalizeState)]
  [input : (& input OwnershipNormalizeArena)]
  [place : i64]) : i64
  (let
    [record : i64
      (if (>= place 0)
        (array-ref state.place-typed place)
        -1)]
    (if (and (>= record 0) (< record (array-length input.records)))
      (array-ref input.records record)
      0)))

;; An arena-provenance place: its region root, or the reference it stands
;; behind, has an arena record (per original record, never per class).
(define (normalize-lender-arena?
  [state : (& state NormalizeState)]
  [input : (& input OwnershipNormalizeArena)]
  [place : i64]) : bool
  (let
    [root : i64 (normalize-region-root state place)]
    (or
      (> (normalize-lender-flag state input root) 0)
      (>
        (normalize-lender-flag state input (array-ref state.place-deref root))
        0))))

;; A transport of a place the ordinary notes drop (reference kind 0) that the
;; lane keeps: a non-primitive value or an arena-provenance place.
(define (normalize-lender-admits?
  [state : (& state NormalizeState)]
  [input : (& input OwnershipNormalizeArena)]
  [place : i64]) : bool
  (and
    (>= place 0)
    (= (normalize-reference-kind state place) 0)
    (or
      (>=
        (array-ref state.body.places (normalize-region-root state place)).type.index
        normalize-first-value-type)
      (normalize-lender-arena? state input place))))

(define (normalize-lender-use!
  [state : (&mut state NormalizeState)]
  [input : (& input OwnershipNormalizeArena)]
  [block : i64]
  [index : i64]
  [place : i64]) : unit
  (when
    (normalize-lender-admits? (& state) input place)
    ;; Amortized growth (`normalize-record-use!`), not a copy per push.
    (normalize-reserve-i64! state.use-blocks state.use-count)
    (normalize-reserve-i64! state.use-indices state.use-count)
    (normalize-reserve-i64! state.use-places state.use-count)
    (set! (array-ref state.use-blocks state.use-count) block)
    (set! (array-ref state.use-indices state.use-count) index)
    (set!
      (array-ref state.use-places state.use-count)
      (normalize-place-root (& state) place))
    (set! state.use-count (+ state.use-count 1))))

(define (normalize-lender-flow!
  [state : (&mut state NormalizeState)]
  [input : (& input OwnershipNormalizeArena)]
  [from : i64]
  [to : i64]
  [contents? : bool]) : unit
  (when
    (and (>= to 0) (normalize-lender-admits? (& state) input from))
    (__tl_array-push! state.flow-from (normalize-place-root (& state) from))
    (__tl_array-push! state.flow-to (normalize-place-root (& state) to))
    ;; These two keep spare capacity past the count (`normalize-trim!`).
    (normalize-reserve-i64! state.flow-from-place state.flow-count)
    (normalize-reserve-i64! state.flow-to-place state.flow-count)
    (set! (array-ref state.flow-from-place state.flow-count) from)
    (set! (array-ref state.flow-to-place state.flow-count) to)
    (__tl_array-push! state.flow-outlives false)
    (__tl_array-push! state.flow-contents contents?)
    (set! state.flow-count (+ state.flow-count 1))))

;; Retained node `node`'s child `child`: its node index, or the node count.
(define (normalize-lender-child
  [state : (& state NormalizeState)]
  [node : i64]
  [child : i64]) : i64
  (let
    [children : (& state (__tl_dyn-array typed.TypedOccurrenceId))
      (& (array-ref state.nodes node).children)]
    [slot : i64
      (if (and (>= child 0) (< child (array-length children)))
        (array-ref children child).handle.index
        -1)]
    (if (and (>= slot 0) (< slot (array-length state.retained-at)))
      (- (array-ref state.retained-at slot) 1)
      state.node-count)))

(define (normalize-lender-place
  [state : (& state NormalizeState)]
  [node : i64]
  [child : i64]) : i64
  (let
    [at : i64 (normalize-lender-child state node child)]
    (if (and (>= at 0) (< at state.node-count))
      (array-ref state.nodes at).result-place
      -1)))

;; The transport the ordinary notes drop, derived after the walk from the
;; ownership CFG itself, as `normalize-emit!`, `normalize-terminate!`,
;; `normalize-borrow!` and the reservation activations note it for reference
;; places. A Read right before a Copy or Move into its place is that
;; destination's initialization check, which reads nothing. A part read or
;; consumed straight into the next Assign (a boxed pattern binder, a moved
;; part) flows into it; a borrow flows its place's contents into the
;; reference the next Assign makes and uses that place after it. A reference
;; parameter's entry loan pairs with no Assign: the parameter already holds
;; its reference, and the next Assign is the body's first, unrelated, value.
;; Every operation kind is matched explicitly.
(define (normalize-lender-cfg-notes!
  [state : (&mut state NormalizeState)]
  [input : (& input OwnershipNormalizeArena)]) : unit
  (let
    [block : i64 0]
    (while (< block state.block-count)
      (let
        [count : i64 (array-ref state.instruction-counts block)]
        [index : i64 0]
        ;; The last Read awaiting its init-check test, the last read or
        ;; consumed place and the last loan borrowed, each -1 when none.
        [pending : i64 -1]
        [read : i64 -1]
        [loan : i64 -1]
        (while (<= index count)
          (let
            ;; 1 Read, 2 Consume, 3 Copy/Move, 4 Assign, 5 Borrow, else 0.
            [kind : i64 0]
            [first : i64 -1]
            [second : i64 -1]
            (when
              (< index count)
              (match (&
                (array-ref
                  (array-ref state.body.blocks block).instructions
                  index).operation)
                [(own.OwnershipOperation.Read place)
                  (set! kind 1)
                  (set! first place.index)]
                [(own.OwnershipOperation.Assign place)
                  (set! kind 4)
                  (set! first place.index)]
                [(own.OwnershipOperation.Consume place)
                  (set! kind 2)
                  (set! first place.index)]
                [(or (own.OwnershipOperation.Copy from to)
                     (own.OwnershipOperation.Move from to))
                  (set! kind 3)
                  (set! first from.index)
                  (set! second to.index)]
                [(or (own.OwnershipOperation.Borrow id)
                     (own.OwnershipOperation.Reborrow id))
                  (set! kind 5)
                  (set! first id.index)]
                ;; No transport (listed so a new kind must be decided here).
                [(or (own.OwnershipOperation.Initialize _)
                     (own.OwnershipOperation.RequireEmpty _)
                     (own.OwnershipOperation.BindFresh _)
                     (own.OwnershipOperation.BeginConstruction _)
                     (own.OwnershipOperation.BindComplete _)
                     (own.OwnershipOperation.BindMove _ _)
                     (own.OwnershipOperation.Leave _)
                     (own.OwnershipOperation.Cleanup _ _)
                     (own.OwnershipOperation.CleanupPlace _ _)
                     (own.OwnershipOperation.CleanupFailure _)
                     (own.OwnershipOperation.Invalidate _)
                     (own.OwnershipOperation.UseLoan _)
                     (own.OwnershipOperation.MayUseLoan _ _)
                     (own.OwnershipOperation.AccessThrough _ _ _)
                     (own.OwnershipOperation.EndLoan _)
                     (own.OwnershipOperation.KillLoans _)
                     (own.OwnershipOperation.Unsupported _))
                  unit]))
            (when
              (and (>= pending 0) (not (and (= kind 3) (= second pending))))
              (normalize-lender-use! state input block (- index 1) pending))
            (when
              (and
                (= kind 4)
                (>= read 0)
                (>=
                  (own.ownership-parent (& (array-ref state.body.places read)))
                  0))
              (normalize-lender-flow! state input read first false))
            (when
              (and (= kind 4) (>= loan 0))
              (let
                [borrowed : i64 (array-ref state.body.loans loan).place.index]
                (normalize-lender-flow! state input borrowed first true)
                (normalize-lender-use! state input block (+ index 1) borrowed)))
            (when
              (or (= kind 2) (= kind 3))
              (normalize-lender-use! state input block index first))
            ;; In a body with an `ArenaEnd`, a borrow also uses its place
            ;; before it: borrowing a value the end invalidated is then
            ;; reported as that use, ahead of the loan the end conflicts
            ;; with (`ownership-prefer-deferred`).
            (when
              (and
                (= kind 5)
                (> (array-length state.arena-ends.cells) 0)
                (not (normalize-lender-parameter-loan? (& state) first)))
              (normalize-lender-use!
                state
                input
                block
                index
                (array-ref state.body.loans first).place.index))
            (when
              (= kind 3)
              (normalize-lender-flow! state input first second false))
            (set!
              pending
              (if (= kind 1)
                first
                -1))
            (set!
              read
              (if (or (= kind 1) (= kind 2))
                first
                -1))
            (set!
              loan
              (if (and
                (= kind 5)
                (not (normalize-lender-parameter-loan? (& state) first)))
                first
                -1)))
          (set! index (+ index 1)))
        ;; A returned value is used at the exit edge.
        (let
          [at : i64 0]
          (while (>= (normalize-lender-returned (& state) block at) 0)
            (normalize-lender-use!
              state
              input
              block
              count
              (normalize-lender-returned (& state) block at))
            (set! at (+ at 1)))))
      (set! block (+ block 1)))))

;; Whether `loan` is a reference parameter's entry loan
;; (`normalize-parameter-entry!`).
(define (normalize-lender-parameter-loan?
  [state : (& state NormalizeState)]
  [loan : i64]) : bool
  (let
    [index : i64 0]
    (while (< index (array-length state.parameter-loans))
      (when (= (array-ref state.parameter-loans index) loan) (return true))
      (set! index (+ index 1)))
    false))

;; Block `block`'s returned operand `at`, -1 past the last (or no return).
(define (normalize-lender-returned
  [state : (& state NormalizeState)]
  [block : i64]
  [at : i64]) : i64
  (match (& (array-ref state.body.blocks block).terminator)
    [(or (own.OwnershipTerminator.Return operands)
         (own.OwnershipTerminator.ReturnOwned operands))
      (if (< at (array-length operands.items))
        (array-ref operands.items at).index
        -1)]
    [(or (own.OwnershipTerminator.Goto _) (own.OwnershipTerminator.Branch _ _ _)
         (own.OwnershipTerminator.Abort)
         (own.OwnershipTerminator.Unsupported _))
      -1]))

;; The lane's lenders and seeds, its in-arena transport and the transport
;; `normalize-call!` and the place forms note between a node's operands and
;; result, from the retained nodes (each retained after its children): an
;; operation without a signature may put any operand in its result, a stored
;; value goes into each place its store's receiver borrows, and a place form
;; moves values in or out. A value whose original record is allocated in a
;; region is seeded with the innermost enclosing scope of that region, or,
;; inside an `in-arena` (form 116) whose matching scope is outside it, takes
;; the form's owner operand's lenders (K9: a call result tagged by its caller
;; is seeded the same way).
(define (normalize-lender-sites!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [input : (& input OwnershipNormalizeArena)]
  [lenders : (&mut lenders (__tl_dyn-array OwnershipArenaLender))]
  [seeds : (&mut seeds (__tl_dyn-array i64))]
  [loans : (&mut loans (__tl_dyn-array i64))]
  [allocations : (&mut allocations NormalizeI64s)]) : NormalizeUnit
  (let
    [count : i64 state.node-count]
    ;; Per node: its retained parent and its scope's lender (-1 each).
    [parents : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [scopes : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [index : i64 0]
    (while (< index (array-length state.binders))
      (when
        (and
          (array-ref state.binders index).parameter?
          (>= (array-ref state.binders index).lifetime 0))
        (__tl_array-push! seeds (array-ref state.binders index).place)
        (__tl_array-push!
          loans
          (normalize-lender-mint!
            lenders
            (& (array-ref state.binders index).handle)
            -1
            2
            (array-ref state.binders index).lifetime)))
      (set! index (+ index 1)))
    (set! index 0)
    (while (< index count)
      (set! (array-ref parents index) -1)
      (let
        [child : i64 0]
        [result : i64 (array-ref state.nodes index).result-place]
        [site : typed.TypedHandle
          (typed.typed-handle-copy (& (array-ref state.nodes index).handle))]
        (while (< child (array-length (array-ref state.nodes index).children))
          (let
            [at : i64 (normalize-lender-child (& state) index child)]
            (when
              (and (>= at 0) (< at index))
              (set! (array-ref parents at) index)))
          (set! child (+ child 1)))
        (set! (array-ref scopes index) -1)
        (match (typed.typed-occurrence-get!
          store
          lease
          (typed.TypedOccurrenceId (typed.typed-handle-copy (& site))))
          [(typed.TypedNodeResult.Ok view)
            (match (& view.operation)
              [(typed.TypedOperation.ArenaScope region)
                (set!
                  (array-ref scopes index)
                  (normalize-lender-mint! lenders (& site) -1 1 region))]
              [(typed.TypedOperation.Call record)
                (match (typed.typed-call-get!
                  store
                  lease
                  (typed.TypedCallId (normalize-handle-copy record.handle)))
                  [(typed.TypedCallView.Ok call)
                    (when
                      (and
                        (>= result 0)
                        (match (& call.kind)
                          [(typed.TypedCallKind.ArenaOwner _) true]
                          [_ false]))
                      (__tl_array-push! seeds result)
                      (__tl_array-push!
                        loans
                        (normalize-lender-mint! lenders (& site) result 0 -1)))]
                  [(typed.TypedCallView.Err error)
                    (return
                      (NormalizeUnit.Err
                        (box (OwnershipNormalizeFailure.Typed error))))])]
              [_ unit])]
          [(typed.TypedNodeResult.Err error)
            (return
              (NormalizeUnit.Err (box (OwnershipNormalizeFailure.Typed error))))]))
      (set! index (+ index 1)))
    (set! index 0)
    (while (< index count)
      (let
        [result : i64 (array-ref state.nodes index).result-place]
        [children : i64 (array-length (array-ref state.nodes index).children)]
        ;; Bits: 1 operands into the result, 2 a store, 4 seeded by its
        ;; region, 8 take, 16 assign, 48 replace.
        [kind : i64
          (match (& (array-ref state.nodes index).operation)
            [(NormalizeOperation.Call _ _ _ _ signature _)
              (if (< signature 0)
                5
                4)]
            [(NormalizeOperation.Literal _) 4]
            [(NormalizeOperation.Primitive
                (typed.TypedPrimitive.Builtin code _))
              (bit-or
                (if (or
                  (normalize-clone-out-code? code)
                  (= code 150)
                  (= code 151))
                  0
                  1)
                (bit-or
                  (if (or
                    (= code 104)
                    (= code 105)
                    (= code 111)
                    (= code 125)
                    (= code 126))
                    2
                    0)
                  (if (or (= code 116) (= code 123))
                    0
                    4)))]
            [(NormalizeOperation.Primitive _) 5]
            [(NormalizeOperation.TakePlace) 8]
            [(NormalizeOperation.AssignPlace) 16]
            [(NormalizeOperation.ReplacePlace) 48]
            [_ 0])]
        [name : i64
          (if (and
            (> (bit-and kind 4) 0)
            (>= result 0)
            (>= (array-ref state.nodes index).typed 0)
            (< (array-ref state.nodes index).typed (array-length input.heads)))
            (array-ref input.heads (array-ref state.nodes index).typed)
            -1)]
        [first : i64 (normalize-lender-place (& state) index 0)]
        [second : i64 (normalize-lender-place (& state) index 1)]
        [child : i64
          (if (normalize-builtin-code? (& (array-ref state.nodes index)) 116)
            1
            0)]
        (when
          (and (> (bit-and kind 1) 0) (>= result 0))
          (while (< child children)
            (normalize-lender-flow!
              state
              input
              (normalize-lender-place (& state) index child)
              result
              false)
            (set! child (+ child 1))))
        (when
          (and (> (bit-and kind 2) 0) (> children 1))
          (normalize-lender-store!
            state
            input
            first
            (normalize-lender-place (& state) index (- children 1))))
        (when
          (> (bit-and kind 16) 0)
          (normalize-lender-flow! state input second first false))
        (when
          (> (bit-and kind 40) 0)
          (normalize-lender-flow! state input first result false))
        (when
          (>= name 0)
          ;; Up the enclosing nodes: the innermost scope of the region and
          ;; in-arena form whose owner operand is not this node's ancestor.
          (let
            [scope : i64 -1]
            [form : i64 -1]
            [from : i64 index]
            [at : i64 (array-ref parents index)]
            (while (>= at 0)
              (when
                (and
                  (< scope 0)
                  (>= (array-ref scopes at) 0)
                  (= (array-ref lenders (array-ref scopes at)).region name))
                (set! scope at))
              (when
                (and
                  (< form 0)
                  (normalize-builtin-code? (& (array-ref state.nodes at)) 116)
                  (!= from (normalize-lender-child (& state) at 0)))
                (set! form at))
              (set! from at)
              (set! at (array-ref parents at)))
            (if (and (>= form 0) (or (< scope 0) (> scope form)))
              (let
                [owner : i64 (normalize-lender-place (& state) form 0)]
                (when
                  (>= owner 0)
                  (normalize-i64s-push! allocations owner)
                  (normalize-i64s-push! allocations result)))
              (when
                (>= scope 0)
                (__tl_array-push! seeds result)
                (__tl_array-push! loans (array-ref scopes scope)))))))
      (set! index (+ index 1)))
    (NormalizeUnit.Ok unit)))

(define (normalize-lender-mint!
  [lenders : (&mut lenders (__tl_dyn-array OwnershipArenaLender))]
  [site : (& site typed.TypedHandle)]
  [anchor : i64]
  [kind : i64]
  [region : i64]) : i64
  (__tl_array-push!
    lenders
    (OwnershipArenaLender (typed.typed-handle-copy site) anchor kind region))
  (- (array-length lenders) 1))

;; A stored value goes into the place each loan of its store's receiver
;; borrows (through an implicit reborrow, the binder's referent).
(define (normalize-lender-store!
  [state : (&mut state NormalizeState)]
  [input : (& input OwnershipNormalizeArena)]
  [receiver : i64]
  [stored : i64]) : unit
  (let
    [root : i64
      (if (>= receiver 0)
        (normalize-place-root (& state) receiver)
        -1)]
    [at : i64 0]
    (while (< at (array-length state.origin-places))
      (let
        [loan : i64 (array-ref state.origin-loans at)]
        [place : i64 (array-ref state.body.loans loan).place.index]
        (when
          (= (array-ref state.origin-places at) root)
          (normalize-lender-flow!
            state
            input
            stored
            (if (or
              (normalize-i64-member? (& state.reborrow-loans) loan)
              (and
                (normalize-i64-member? (& state.reservation-loans) loan)
                (normalize-i64-member? (& state.reborrow-loans) (- loan 1))))
              (normalize-direct-referent-place (& state) place)
              place)
            false)))
      (set! at (+ at 1)))))

;; The lender lane of a body with a lender site, between the walk and the
;; ordinary solve. It extends the state's own notes, solves them with the
;; shared reassignment split, region graph and closure, then restores the
;; ordinary notes before turning lexical lender demand into core uses.
;; With `shared?` the lane spends the body's one record and work budget, and
;; running out of it fails the body closed; otherwise (the test-build gate
;; check) its spending is undone and a failure leaves its lenders unknown.
(define (normalize-lenders!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [inputs : (__tl_dyn-array OwnershipNormalizeArena)]
  [return-type : i64]
  [shared? : bool]) : NormalizeLenderLane
  (let
    [records : i64 state.records]
    [work : i64 state.work]
    [bytes : i64 state.bytes]
    [flows : i64 state.flow-count]
    [uses : i64 state.use-count]
    [saved : NormalizeLenderSaved
      (NormalizeLenderSaved
        (normalize-clone-i64-array (& state.flow-from))
        (normalize-clone-i64-array (& state.flow-to))
        (normalize-clone-i64-array (& state.flow-from-place))
        (normalize-clone-i64-array (& state.flow-to-place))
        (normalize-clone-bool-array (& state.flow-outlives))
        (normalize-clone-bool-array (& state.flow-contents))
        (normalize-clone-i64-array (& state.use-blocks))
        (normalize-clone-i64-array (& state.use-indices))
        (normalize-clone-i64-array (& state.use-places))
        (normalize-clone-i64-array (& state.origin-places))
        (normalize-clone-i64-array (& state.origin-loans))
        (normalize-clone-i64-array (& state.type-references)))]
    [_inputs : unit
      (set!
        state.variances.lenders
        (OwnershipNormalizeLenderInput.Gated inputs))]
    [solved : NormalizeLendersResult
      (normalize-lenders-solve! state store lease return-type)]
    (set! state.variances.lenders OwnershipNormalizeLenderInput.Clear)
    (set! state.flow-from saved.from)
    (set! state.flow-to saved.to)
    (set! state.flow-from-place saved.from-place)
    (set! state.flow-to-place saved.to-place)
    (set! state.flow-outlives saved.outlives)
    (set! state.flow-contents saved.contents)
    (set! state.use-blocks saved.blocks)
    (set! state.use-indices saved.indices)
    (set! state.use-places saved.places)
    (set! state.origin-places saved.origins)
    (set! state.origin-loans saved.loans)
    (set! state.type-references saved.kinds)
    (set! state.flow-count flows)
    (set! state.use-count uses)
    (unless shared? (set! state.records records) (set! state.work work))
    (set! state.bytes bytes)
    (match solved
      [(NormalizeLendersResult.Ok arena)
        (NormalizeLenderLane.Ok
          (OwnershipNormalizedLenders.Gated (__tl_make-array arena)))]
      [(NormalizeLendersResult.Err failure)
        (match (& (deref failure))
          [(OwnershipNormalizeFailure.Resource)
            (if shared?
              (NormalizeLenderLane.Err failure)
              (NormalizeLenderLane.Ok OwnershipNormalizedLenders.Exhausted))]
          [_
            (if (and shared? (> (array-length state.arena-loans.cells) 0))
              (NormalizeLenderLane.Err failure)
              (NormalizeLenderLane.Ok OwnershipNormalizedLenders.Exhausted))])])))

(defenum NormalizeLenderLane
  (Ok OwnershipNormalizedLenders)
  (Err (Box OwnershipNormalizeFailure)))

(defenum NormalizeLendersResult
  (Ok OwnershipNormalizedArena)
  (Err (Box OwnershipNormalizeFailure)))

;; The lane's solve: sites and transport, the reassignment split (every
;; definition and redirect admitted), lender shapes and nodes (R2 bivariant
;; positions omitted, C3 arena allocations not views, C4 bare owners'
;; nameless nodes), lender edges with R4/C4, the seeded liveness closure,
;; per-place rows with the exit brand cleared, and per-use demand.
(define (normalize-lenders-solve!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [return-type : i64]) : NormalizeLendersResult
  (let
    [input : OwnershipNormalizeArena
      (match (& state.variances.lenders)
        [(OwnershipNormalizeLenderInput.Gated inputs)
          (OwnershipNormalizeArena
            (normalize-clone-i64-array (& (array-ref inputs 0).records))
            (normalize-clone-i64-array (& (array-ref inputs 0).heads))
            (normalize-no-bools)
            (normalize-no-bools))]
        [_
          (return
            (NormalizeLendersResult.Err
              (box OwnershipNormalizeFailure.Resource)))])]
    [lenders : (__tl_dyn-array OwnershipArenaLender)
      (__tl_make-array OwnershipArenaLender 0)]
    [seeds : (__tl_dyn-array i64) (normalize-no-i64s)]
    [seeded : (__tl_dyn-array i64) (normalize-no-i64s)]
    [allocations : NormalizeI64s (normalize-i64s)]
    [_sites : unit
      (try
        (normalize-lender-sites!
          state
          store
          lease
          (& input)
          (&mut lenders)
          (&mut seeds)
          (&mut seeded)
          (&mut allocations)))]
    [loans : i64 (array-length lenders)]
    [words : i64 (shr (+ loans 63) 6)]
    [_notes : unit (normalize-lender-cfg-notes! state (& input))]
    [uses : i64 state.use-count]
    ;; Exact use columns, as `normalize-trim!` leaves them for the split.
    [_trim : unit
      (begin
        (set!
          state.use-blocks
          (normalize-trimmed-i64s
            (replace! state.use-blocks (normalize-no-i64s))
            uses))
        (set!
          state.use-indices
          (normalize-trimmed-i64s
            (replace! state.use-indices (normalize-no-i64s))
            uses))
        (set!
          state.use-places
          (normalize-trimmed-i64s
            (replace! state.use-places (normalize-no-i64s))
            uses)))]
    [alt-start : (__tl_dyn-array i64) (__tl_make-array i64 uses)]
    [alt-count : (__tl_dyn-array i64) (__tl_make-array i64 uses)]
    [alt-places : (__tl_dyn-array i64) (normalize-no-i64s)]
    [index : i64 0]
    (when
      (= loans 0)
      (return
        (NormalizeLendersResult.Ok
          (OwnershipNormalizedArena
            lenders
            0
            (normalize-no-i64s)
            (normalize-no-i64s)
            (normalize-no-i64s)
            (normalize-no-i64s)
            (normalize-no-i64s)
            -1
            -1))))
    (let
      [rows : (__tl_dyn-array i64)
        (__tl_make-array i64 (* state.place-count words))]
      [pointed : (__tl_dyn-array i64)
        (__tl_make-array i64 (* state.place-count words))]
      [passed : i64 -1]
      [passed-lender : i64 -1]
      [demand : (__tl_dyn-array i64) (__tl_make-array i64 (* uses words))]
      [one : (__tl_dyn-array i64) (__tl_make-array i64 words)]
      [keep : (__tl_dyn-array bool) (__tl_make-array bool state.place-count)]
      [split? : bool false]
      (try
        (normalize-lender-rows!
          state
          store
          lease
          (& input)
          (& seeds)
          (& seeded)
          (& allocations)
          return-type
          uses
          words
          (&mut rows)
          (&mut pointed)
          (&mut passed)
          (&mut passed-lender)))
      ;; Splitting a reassigned place redirects its reads and uses to its
      ;; definitions' values. Where the unsplit lane gives neither the place
      ;; nor any value it is defined from a lender, that changes no row, so
      ;; only the other places are split, and the lane is solved again.
      (while (< index state.place-count)
        (set!
          (array-ref keep index)
          (normalize-lender-row? (& rows) (& pointed) index words))
        (set! split? (or split? (array-ref keep index)))
        (set! index (+ index 1)))
      (set! index 0)
      (while (< index (array-length state.body.blocks))
        (let
          [at : i64 0]
          (while (< at (array-ref state.instruction-counts index))
            (let
              [value : i64 -1]
              [target : i64
                (normalize-whole-transfer-target
                  (& state)
                  (&
                    (array-ref
                      (array-ref state.body.blocks index).instructions
                      at).operation)
                  (&mut value))]
              (when
                (and
                  (>= target 0)
                  (>= value 0)
                  (normalize-lender-row? (& rows) (& pointed) value words))
                (set! (array-ref keep target) true)
                (set! split? true)))
            (set! at (+ at 1))))
        (set! index (+ index 1)))
      (when
        split?
        (let
          [kinds : (__tl_dyn-array i64)
            (replace!
              state.type-references
              (__tl_make-array i64 (array-length state.type-references)))]
          (set! index 0)
          (while (< index (array-length kinds))
            (set! (array-ref state.type-references index) 1)
            (set! index (+ index 1)))
          (try
            (normalize-split-reassigned!
              state
              (& keep)
              (&mut alt-start)
              (&mut alt-count)
              (&mut alt-places)))
          (set! state.type-references kinds))
        (try
          (normalize-lender-rows!
            state
            store
            lease
            (& input)
            (& seeds)
            (& seeded)
            (& allocations)
            return-type
            uses
            words
            (&mut rows)
            (&mut pointed)
            (&mut passed)
            (&mut passed-lender))))
      ;; An invalidated parameter's brand is discharged at its exit.
      (set! index 0)
      (while (and (>= state.exit-holder 0) (< index loans))
        (when
          (= (array-ref lenders index).kind 2)
          (let
            [slot : i64 (+ (* state.exit-holder words) (shr index 6))]
            (set!
              (array-ref rows slot)
              (bit-and
                (array-ref rows slot)
                (bit-not (shl 1 (bit-and index 63)))))))
        (set! index (+ index 1)))
      (set! index 0)
      (while (< index uses)
        (when
          (>= (array-ref state.use-places index) 0)
          (normalize-use-loans!
            (& state)
            (& rows)
            words
            (& alt-start)
            (& alt-count)
            (& alt-places)
            index
            (&mut one))
          (let
            [word : i64 0]
            (while (< word words)
              (set!
                (array-ref demand (+ (* index words) word))
                (array-ref one word))
              (set! word (+ word 1)))))
        (set! index (+ index 1)))
      (NormalizeLendersResult.Ok
        (OwnershipNormalizedArena
          lenders
          words
          rows
          (normalize-clone-i64-array (& state.use-blocks))
          (normalize-clone-i64-array (& state.use-indices))
          (normalize-clone-i64-array (& state.use-places))
          demand
          passed
          passed-lender)))))

;; Whether place `place` may hold a lender (`normalize-lender-rows!`).
(define (normalize-lender-row?
  [rows : (& rows (__tl_dyn-array i64))]
  [pointed : (& pointed (__tl_dyn-array i64))]
  [place : i64]
  [words : i64]) : bool
  (let
    [word : i64 (* place words)]
    (while (< word (* (+ place 1) words))
      (when
        (!= (bit-or (array-ref rows word) (array-ref pointed word)) 0)
        (return true))
      (set! word (+ word 1)))
    false))

;; The first lender both the row at `a` of `left` and the row at `b` of
;; `right` hold (rows of `words` words), or -1.
(define (normalize-rows-meet
  [left : (& left (__tl_dyn-array i64))]
  [a : i64]
  [right : (& right (__tl_dyn-array i64))]
  [b : i64]
  [words : i64]) : i64
  (let
    [word : i64 0]
    (while (< word words)
      (let
        [both : i64
          (bit-and (array-ref left (+ a word)) (array-ref right (+ b word)))]
        (when (!= both 0) (return (+ (* word 64) (normalize-low-bit both 0)))))
      (set! word (+ word 1)))
    -1))

;; An `:invalidate` call's operand that its callee would read after the arena
;; ends (#9256). A callee takes every lifetime of its signature to outlive the
;; arena an `:invalidate` parameter ends, except that parameter's own lifetime
;; and those its types place over it (`normalize-lender-under!`): its checked
;; body reads no value of those after the end. So no other operand may hold a
;; lender the invalidated operand holds under any other lifetime, whatever its
;; type says. Returns the first operand that does and sets `lender`, or -1.
(define (normalize-lender-passed!
  [state : (&mut state NormalizeState)]
  [shapes : (& shapes NormalizeShapes)]
  [nodes : (& nodes NormalizeNodes)]
  [edges : (& edges NormalizeRegionEdges)]
  [bits : (& bits (__tl_dyn-array i64))]
  [own-bits : (& own-bits (__tl_dyn-array i64))]
  [rows : (& rows (__tl_dyn-array i64))]
  [words : i64]
  [lender : (&mut lender i64)]) : NormalizeInt
  (let
    [call : i64 0]
    (while (< call state.call-sigs.len)
      (let
        [start : i64 (array-ref state.call-starts.items call)]
        [operand : i64 0]
        (try
          (normalize-charge! state 0 (array-ref state.call-counts.items call) 0))
        (while (< operand (array-ref state.call-counts.items call))
          (when
            (array-ref shapes.call-ends.items (+ start operand))
            (let
              [passed : i64
                (try
                  (normalize-lender-outlived!
                    state
                    shapes
                    nodes
                    edges
                    bits
                    own-bits
                    rows
                    words
                    call
                    operand
                    (normalize-shape-first
                      shapes
                      (array-ref shapes.call-shapes.items (+ start operand)))
                    lender))]
              (when (>= passed 0) (return (NormalizeInt.Ok passed)))))
          (set! operand (+ operand 1))))
      (set! call (+ call 1)))
    (NormalizeInt.Ok -1)))

;; For call `call`, whose operand `operand` an `:invalidate` parameter of
;; lifetime `lifetime` takes: the first operand that holds one of that
;; operand's lenders under a lifetime the callee takes to outlive the call,
;; with that lender in `lender`, or -1. Another operand counts by
;; `normalize-lender-outlives?`; the operand itself by
;; `normalize-lender-self-held`, which compares its positions with one
;; another (#10324).
(define (normalize-lender-outlived!
  [state : (&mut state NormalizeState)]
  [shapes : (& shapes NormalizeShapes)]
  [nodes : (& nodes NormalizeNodes)]
  [edges : (& edges NormalizeRegionEdges)]
  [bits : (& bits (__tl_dyn-array i64))]
  [own-bits : (& own-bits (__tl_dyn-array i64))]
  [rows : (& rows (__tl_dyn-array i64))]
  [words : i64]
  [call : i64]
  [operand : i64]
  [lifetime : i64]
  [lender : (&mut lender i64)]) : NormalizeInt
  (let
    [start : i64 (array-ref state.call-starts.items call)]
    [operands : i64 (array-ref state.call-counts.items call)]
    [ended : i64 (array-ref state.call-operands.items (+ start operand))]
    [under : (__tl_dyn-array i64) (normalize-no-i64s)]
    [solved? : bool false]
    [other : i64 0]
    (when (< ended 0) (return (NormalizeInt.Ok -1)))
    (try (normalize-charge! state 0 (* operands words) 0))
    (while (< other operands)
      (let
        [place : i64 (array-ref state.call-operands.items (+ start other))]
        [held : i64
          (if (< place 0)
            -1
            (normalize-rows-meet
              rows
              (* place words)
              rows
              (* ended words)
              words))]
        (when
          (>= held 0)
          (unless
            solved?
            (set! solved? true)
            (set!
              under
              (try
                (normalize-lender-under! state shapes nodes edges call lifetime))))
          (when
            (= other operand)
            (try
              (normalize-charge!
                state
                0
                (*
                  2
                  words
                  (+
                    (normalize-shape-len
                      shapes
                      (array-ref shapes.place-shapes place))
                    1))
                0))
            (let
              [formal : i64
                (array-ref shapes.call-shapes.items (+ start other))]
              [len : i64
                (normalize-shape-len
                  shapes
                  (array-ref shapes.place-shapes place))]
              [skip : i64 (- (normalize-shape-len shapes formal) len)]
              [lines-up? : bool (and (> len 0) (or (= skip 0) (= skip 1)))]
              [mine : (__tl_dyn-array i64)
                (if lines-up?
                  (try
                    (normalize-shape-names-past!
                      state
                      shapes
                      (array-ref shapes.place-shapes place)
                      0))
                  (normalize-no-i64s))]
              [theirs : (__tl_dyn-array i64)
                (if lines-up?
                  (try (normalize-shape-names-past! state shapes formal skip))
                  (normalize-no-i64s))]
              [own : i64
                (normalize-lender-self-held
                  (& state)
                  shapes
                  nodes
                  own-bits
                  rows
                  words
                  call
                  (& under)
                  place
                  formal
                  (& mine)
                  (& theirs))]
              (when
                (>= own 0)
                (set! (deref lender) own)
                (return (NormalizeInt.Ok place)))))
          (when
            (and
              (!= other operand)
              (normalize-lender-outlives?
                (& state)
                shapes
                nodes
                bits
                rows
                words
                call
                (& under)
                place
                (array-ref shapes.call-shapes.items (+ start other))
                (* ended words)))
            (set! (deref lender) held)
            (return (NormalizeInt.Ok place)))))
      (set! other (+ other 1)))
    (NormalizeInt.Ok -1)))

;; The position count of shape `shape`, 0 for none.
(define (normalize-shape-len
  [shapes : (& shapes NormalizeShapes)]
  [shape : i64]) : i64
  (if (< shape 0)
    0
    (array-ref shapes.lens.items shape)))

;; Whether node `node` of call `call`'s instance is in `under`.
(define (normalize-lender-under?
  [nodes : (& nodes NormalizeNodes)]
  [call : i64]
  [under : (& under (__tl_dyn-array i64))]
  [node : i64]) : bool
  (let
    [at : i64 (- node (array-ref nodes.call-first call))]
    (and
      (>= node 0)
      (>= at 0)
      (< at (array-length under))
      (= (array-ref under at) 1))))

;; At most this many positions of an `:invalidate` operand are compared one
;; by one (`normalize-lender-self-held`), and a DAG shape's layout takes at
;; most `normalize-self-walk` steps; past either the operand counts whole.
(define normalize-self-limit : i64
  256)
(define normalize-self-walk : i64
  8192)

;; Shape `shape`'s position names past its first `skip`: a flat shape's own,
;; a DAG's laid out as a borrow pairing it with a flat shape lays them out
;; (`normalize-flat-scratch!`). None when there are none or more than
;; `normalize-self-limit`, or when the layout does not fit its walk.
(define (normalize-shape-names-past!
  [state : (&mut state NormalizeState)]
  [shapes : (& shapes NormalizeShapes)]
  [shape : i64]
  [skip : i64]) : NormalizeWords
  (let
    [count : i64 (- (normalize-shape-len shapes shape) skip)]
    [out : (__tl_dyn-array i64) (normalize-no-i64s)]
    [index : i64 0]
    (when
      (or (<= count 0) (> count normalize-self-limit))
      (return (NormalizeWords.Ok out)))
    (try (normalize-charge! state count count 0))
    (if (normalize-shape-flat? shapes shape)
      (begin
        (set! out (__tl_make-array i64 count))
        (while (< index count)
          (set!
            (array-ref out index)
            (array-ref
              shapes.flat-names.items
              (+ (array-ref shapes.flat-first.items shape) skip index)))
          (set! index (+ index 1))))
      (let
        [edges : NormalizeRegionEdges
          (normalize-region-edges-empty
            (if (< (- state.limits.work state.work) normalize-self-walk)
              (- state.limits.work state.work)
              normalize-self-walk)
            (if (<
              (- state.limits.records state.records)
              (* 4 normalize-self-walk))
              (- state.limits.records state.records)
              (* 4 normalize-self-walk)))]
        (normalize-flat-scratch!
          (&mut edges)
          shapes
          (normalize-shape-root shapes shape)
          skip)
        (try (normalize-charge! state edges.records edges.work 0))
        (when
          (and (not edges.exhausted) (= edges.scratch-names.len count))
          (set! out (__tl_make-array i64 count))
          (while (< index count)
            (set!
              (array-ref out index)
              (array-ref edges.scratch-names.items index))
            (set! index (+ index 1))))))
    (NormalizeWords.Ok out)))

;; The invalidated operand `place` of call `call` against its `:invalidate`
;; formal of shape `formal` (#10324): the first lender that the operand
;; holds at a position whose formal lifetime is outside `under` and also at
;; one inside it, or -1. The callee ends the arena of the positions inside
;; `under` (the parameter's lifetime and those its types place over it) and
;; may read every other position after that end: `st.val` of
;; `[st : (Store r q) (:invalidate r)]`, a reference into the arena `st`
;; owns. `mine` are the operand's position names and `theirs` the formal's
;; past its head (`NormalizeShapes.call-ends`), or past none when the
;; operand is such a parameter itself (`normalize-shape-names-past!`). A
;; position with no node of its own counts as holding every lender of the
;; operand. Without names that line up the operand counts whole unless every
;; lifetime the formal names is in `under`.
(define (normalize-lender-self-held
  [state : (& state NormalizeState)]
  [shapes : (& shapes NormalizeShapes)]
  [nodes : (& nodes NormalizeNodes)]
  [bits : (& bits (__tl_dyn-array i64))]
  [rows : (& rows (__tl_dyn-array i64))]
  [words : i64]
  [call : i64]
  [under : (& under (__tl_dyn-array i64))]
  [place : i64]
  [formal : i64]
  [mine : (& mine (__tl_dyn-array i64))]
  [theirs : (& theirs (__tl_dyn-array i64))]) : i64
  (let
    [root : i64 (normalize-region-root state place)]
    [len : i64 (array-length mine)]
    [row : i64 (* place words)]
    [ended : (__tl_dyn-array i64) (__tl_make-array i64 words)]
    [index : i64 0]
    (unless
      (and (> len 0) (= len (array-length theirs)))
      (while (< index (normalize-shape-name-count shapes formal false))
        (unless
          (normalize-lender-under?
            nodes
            call
            under
            (normalize-node-of
              nodes
              shapes
              (- -2 call)
              (normalize-shape-name-at shapes formal false index)))
          (return (normalize-rows-meet rows row rows row words)))
        (set! index (+ index 1)))
      (return -1))
    ;; The lenders the call ends: those held inside `under`.
    (while (< index len)
      (let
        [held : i64
          (normalize-node-of nodes shapes root (array-ref mine index))]
        (when
          (and
            (>= held 0)
            (normalize-lender-under?
              nodes
              call
              under
              (normalize-node-of
                nodes
                shapes
                (- -2 call)
                (array-ref theirs index))))
          (let
            [word : i64 0]
            (while (< word words)
              (set!
                (array-ref ended word)
                (bit-or
                  (array-ref ended word)
                  (array-ref bits (+ (* held words) word))))
              (set! word (+ word 1))))))
      (set! index (+ index 1)))
    (set! index 0)
    (while (< index len)
      (let
        [held : i64
          (normalize-node-of nodes shapes root (array-ref mine index))]
        (unless
          (normalize-lender-under?
            nodes
            call
            under
            (normalize-node-of
              nodes
              shapes
              (- -2 call)
              (array-ref theirs index)))
          (let
            [lender : i64
              (if (< held 0)
                (normalize-rows-meet rows row ended 0 words)
                (normalize-rows-meet bits (* held words) ended 0 words))]
            (when (>= lender 0) (return lender)))))
      (set! index (+ index 1)))
    -1))

;; Per node of call `call`'s instance: whether it is lifetime `lifetime`'s or
;; one that lifetime's loans flow into within the instance, the outlives edges
;; of the signature's own types (`y` in `(& y (RefBox r))` for `r`).
(define (normalize-lender-under!
  [state : (&mut state NormalizeState)]
  [shapes : (& shapes NormalizeShapes)]
  [nodes : (& nodes NormalizeNodes)]
  [edges : (& edges NormalizeRegionEdges)]
  [call : i64]
  [lifetime : i64]) : NormalizeWords
  (let
    [first : i64 (array-ref nodes.call-first call)]
    [count : i64 (array-ref nodes.call-count call)]
    [ended : i64 (normalize-node-of nodes shapes (- -2 call) lifetime)]
    [under : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [changed? : bool (>= ended 0)]
    (when changed? (set! (array-ref under (- ended first)) 1))
    (while changed?
      (let
        [edge : i64 0]
        (set! changed? false)
        (try (normalize-charge! state 0 edges.from.len 0))
        (while (< edge edges.from.len)
          (let
            [from : i64 (- (array-ref edges.from.items edge) first)]
            [to : i64 (- (array-ref edges.to.items edge) first)]
            (when
              (and
                (>= from 0)
                (< from count)
                (>= to 0)
                (< to count)
                (= (array-ref under from) 1)
                (= (array-ref under to) 0))
              (set! (array-ref under to) 1)
              (set! changed? true)))
          (set! edge (+ edge 1)))))
    (NormalizeWords.Ok under)))

;; Whether operand `place` of call `call`, passed to the formal of shape
;; `formal` (-1 the callee value of an indirect call), holds a lender of the
;; row at `ended` under a lifetime outside `under`. Shapes that line up are compared position
;; by position, by the operand's own node at each; otherwise the whole operand
;; counts unless every lifetime the formal names is in `under`. A callee value
;; counts when no lifetime in `under` relates it with the call's operands.
(define (normalize-lender-outlives?
  [state : (& state NormalizeState)]
  [shapes : (& shapes NormalizeShapes)]
  [nodes : (& nodes NormalizeNodes)]
  [bits : (& bits (__tl_dyn-array i64))]
  [rows : (& rows (__tl_dyn-array i64))]
  [words : i64]
  [call : i64]
  [under : (& under (__tl_dyn-array i64))]
  [place : i64]
  [formal : i64]
  [ended : i64]) : bool
  (let
    [first : i64 (array-ref nodes.call-first call)]
    [shape : i64 (array-ref shapes.place-shapes place)]
    [root : i64 (normalize-region-root state place)]
    [names : i64 (normalize-shape-name-count shapes formal false)]
    [index : i64 0]
    (if (and
      (normalize-shape-flat? shapes formal)
      (normalize-shape-flat? shapes shape)
      (> (array-ref shapes.lens.items shape) 0)
      (=
        (array-ref shapes.lens.items shape)
        (array-ref shapes.lens.items formal)))
      (begin
        (while (< index (array-ref shapes.lens.items shape))
          (let
            [node : i64
              (-
                (normalize-node-of
                  nodes
                  shapes
                  (- -2 call)
                  (array-ref
                    shapes.flat-names.items
                    (+ (array-ref shapes.flat-first.items formal) index)))
                first)]
            [held : i64
              (normalize-node-of
                nodes
                shapes
                root
                (array-ref
                  shapes.flat-names.items
                  (+ (array-ref shapes.flat-first.items shape) index)))]
            (when
              (and
                (not
                  (and
                    (>= node 0)
                    (< node (array-length under))
                    (= (array-ref under node) 1)))
                (or
                  (< held 0)
                  (>=
                    (normalize-rows-meet bits (* held words) rows ended words)
                    0)))
              (return true)))
          (set! index (+ index 1)))
        false)
      (begin
        (while (< index names)
          (let
            [node : i64
              (-
                (normalize-node-of
                  nodes
                  shapes
                  (- -2 call)
                  (normalize-shape-name-at shapes formal false index))
                first)]
            (unless
              (and
                (>= node 0)
                (< node (array-length under))
                (= (array-ref under node) 1))
              (return true)))
          (set! index (+ index 1)))
        (when (>= formal 0) (return (= names 0)))
        ;; An indirect call's callee value relates both ways with every
        ;; region of the instance that the call does not choose
        ;; (`normalize-relate-callee!`): where the ended lifetime's is one, the
        ;; callee holds the operand's lenders through this very call, and
        ;; what it captured cannot be told apart.
        (set! index 0)
        (while (< index (array-length under))
          (when
            (and
              (= (array-ref under index) 1)
              (not
                (normalize-call-owned-lifetime?
                  (array-ref nodes.names.items (+ first index)))))
            (return false))
          (set! index (+ index 1)))
        true))))

;; Whether call `call` passes an operand to an `:invalidate` parameter.
(define (normalize-lender-ends?
  [state : (& state NormalizeState)]
  [shapes : (& shapes NormalizeShapes)]
  [call : i64]) : bool
  (let
    [start : i64 (array-ref state.call-starts.items call)]
    [operand : i64 0]
    (while (< operand (array-ref state.call-counts.items call))
      (when
        (and
          (array-ref shapes.call-ends.items (+ start operand))
          (>= (array-ref state.call-operands.items (+ start operand)) 0))
        (return true))
      (set! operand (+ operand 1)))
    false))

;; The lane's node loans for comparing an `:invalidate` operand's positions
;; with one another (`normalize-lender-self-held`), or none when no call
;; ends an arena. The solve leaves out each such call's well-formedness
;; edges within its instance: there every lifetime of the formal outlives
;; the parameter's own (`q` the head `r` in `(:invalidate r (Store r q))`),
;; so the operand's `q` lenders would come back at its `r` positions through
;; the formal, as lenders the call ends. Each such edge is made a self loop
;; for the solve and restored after it.
(define (normalize-lender-own-bits!
  [state : (&mut state NormalizeState)]
  [shapes : (& shapes NormalizeShapes)]
  [nodes : (& nodes NormalizeNodes)]
  [edges : (&mut edges NormalizeRegionEdges)]
  [words : i64]) : NormalizeWords
  (let
    ;; Per node, 1 + the ending call whose instance it is in, or 0.
    [owner : (__tl_dyn-array i64) (normalize-no-i64s)]
    [saved : (__tl_dyn-array i64) (normalize-no-i64s)]
    [index : i64 0]
    (try (normalize-charge! state 0 state.call-sigs.len 0))
    (while (< index state.call-sigs.len)
      (when
        (normalize-lender-ends? (& state) shapes index)
        (when
          (= (array-length owner) 0)
          (try
            (normalize-charge!
              state
              nodes.keys.len
              (+ nodes.keys.len edges.from.len)
              0))
          (set! owner (__tl_make-array i64 nodes.keys.len)))
        (let
          [node : i64 (array-ref nodes.call-first index)]
          (while (<
            node
            (+
              (array-ref nodes.call-first index)
              (array-ref nodes.call-count index)))
            (set! (array-ref owner node) (+ index 1))
            (set! node (+ node 1)))))
      (set! index (+ index 1)))
    (when
      (= (array-length owner) 0)
      (return (NormalizeWords.Ok (normalize-no-i64s))))
    (set! index 0)
    (while (< index edges.from.len)
      (let
        [from : i64 (array-ref edges.from.items index)]
        [to : i64 (array-ref edges.to.items index)]
        (when
          (and
            (array-ref edges.outlives.items index)
            (>= from 0)
            (>= to 0)
            (< from (array-length owner))
            (< to (array-length owner))
            (> (array-ref owner from) 0)
            (= (array-ref owner from) (array-ref owner to)))
          (normalize-push-i64! (&mut saved) index)
          (normalize-push-i64! (&mut saved) to)
          (set! (array-ref edges.to.items index) from)))
      (set! index (+ index 1)))
    (let
      [solved : NormalizeWords
        (normalize-region-loans! state shapes nodes (& edges) words true)]
      (set! index 0)
      (while (< index (array-length saved))
        (set!
          (array-ref edges.to.items (array-ref saved index))
          (array-ref saved (+ index 1)))
        (set! index (+ index 2)))
      solved)))

;; The lane's per-place rows (`rows`, and `pointed` for referents) over the
;; current notes, solved with the lane's seeds as the origins; the notes'
;; own origins are kept.
(define (normalize-lender-rows!
  [state : (&mut state NormalizeState)]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [input : (& input OwnershipNormalizeArena)]
  [seeds : (& seeds (__tl_dyn-array i64))]
  [seeded : (& seeded (__tl_dyn-array i64))]
  [allocations : (& allocations NormalizeI64s)]
  [return-type : i64]
  [uses : i64]
  [words : i64]
  [rows : (&mut rows (__tl_dyn-array i64))]
  [pointed : (&mut pointed (__tl_dyn-array i64))]
  [passed : (&mut passed i64)]
  [passed-lender : (&mut passed-lender i64)]) : NormalizeUnit
  (let
    [index : i64 0]
    [shapes : NormalizeShapes
      (try (normalize-compute-shapes! (& state) store lease return-type true))]
    [_charged : unit (try (normalize-shapes-charge! state (& shapes)))]
    [nodes : NormalizeNodes (normalize-build-nodes (& state) (& shapes) true)]
    ;; C3: an arena allocation's Region head is no view in the lane. C4: a
    ;; bare arena owner (no lifetime position) has a nameless node.
    [_c3c4 : unit
      (while (< index state.place-count)
        (let
          [shape : i64 (array-ref shapes.place-shapes index)]
          [record : i64 (array-ref state.place-typed index)]
          (when
            (and
              (>= shape 0)
              (>= record 0)
              (< record (array-length input.heads))
              (>= (array-ref input.heads record) 0))
            (set! (array-ref shapes.views.items shape) false))
          (when
            (and
              (<
                (own.ownership-parent (& (array-ref state.body.places index)))
                0)
              (< (array-ref state.region-roots index) 0)
              (= (array-ref nodes.place-count index) 0)
              (> (bit-and (normalize-lender-flag (& state) input index) 4) 0))
            (set! (array-ref nodes.place-first index) nodes.keys.len)
            (set! (array-ref nodes.place-count index) 1)
            (normalize-node-add! (&mut nodes) index -1)))
        (set! index (+ index 1)))]
    [edges : NormalizeRegionEdges
      (normalize-region-edges
        (& state)
        (& shapes)
        (& nodes)
        (- state.limits.work state.work)
        (- state.limits.records state.records))]
    [_extra : unit
      (normalize-lender-edges!
        (& state)
        input
        (& shapes)
        (& nodes)
        (&mut edges))]
    ;; Selecting an arena lends its storage to the allocation. The
    ;; allocation never lends its contents back to the selecting handle.
    [_allocated : unit
      (begin
        (set! index 0)
        (while (and (< index allocations.len) (not edges.exhausted))
          (let
            [owner : (__tl_dyn-array i64)
              (normalize-outer-nodes
                (& state)
                (& shapes)
                (& nodes)
                (array-ref allocations.items index))]
            [result : (__tl_dyn-array i64)
              (normalize-outer-nodes
                (& state)
                (& shapes)
                (& nodes)
                (array-ref allocations.items (+ index 1)))]
            [from : i64 0]
            (while (and (< from (array-length owner)) (not edges.exhausted))
              (let
                [to : i64 0]
                (while (and (< to (array-length result)) (not edges.exhausted))
                  (normalize-region-edge-kind!
                    (&mut edges)
                    (array-ref owner from)
                    (array-ref result to)
                    true)
                  (set! to (+ to 1))))
              (set! from (+ from 1))))
          (set! index (+ index 2))))]
    [_bound : unit
      (unless
        (and
          (not edges.exhausted)
          (<= (+ nodes.keys.len state.place-count uses 1) (/ 16777216 words)))
        (return (normalize-unit-resource)))]
    [_charge : unit
      (try
        (normalize-charge!
          state
          edges.records
          (+
            edges.from.len
            edges.work
            (* (+ nodes.keys.len state.place-count uses 1) words))
          0))]
    [places : (__tl_dyn-array i64)
      (replace! state.origin-places (normalize-clone-i64-array seeds))]
    [loans : (__tl_dyn-array i64)
      (replace! state.origin-loans (normalize-clone-i64-array seeded))]
    [bits : NormalizeWords
      (normalize-region-loans! state (& shapes) (& nodes) (& edges) words true)]
    [own-bits : NormalizeWords
      (normalize-lender-own-bits! state (& shapes) (& nodes) (&mut edges) words)]
    (set! state.origin-places places)
    (set! state.origin-loans loans)
    (match bits
      [(NormalizeWords.Ok bits)
        (let
          [own-bits : (__tl_dyn-array i64)
            (match own-bits
              [(NormalizeWords.Ok own-bits) own-bits]
              [(NormalizeWords.Err failure)
                (return (NormalizeUnit.Err failure))])]
          (set! index 0)
          (while (< index (array-length rows))
            (set! (array-ref rows index) 0)
            (set! (array-ref pointed index) 0)
            (set! index (+ index 1)))
          (set! index 0)
          (while (< index state.place-count)
            (normalize-place-rows-or!
              (& state)
              (& shapes)
              (& nodes)
              (& bits)
              (& nodes)
              (& bits)
              index
              words
              rows
              pointed)
            (set! index (+ index 1)))
          (set!
            (deref passed)
            (try
              (normalize-lender-passed!
                state
                (& shapes)
                (& nodes)
                (& edges)
                (& bits)
                (& own-bits)
                rows
                words
                passed-lender)))
          (NormalizeUnit.Ok unit))]
      [(NormalizeWords.Err failure) (NormalizeUnit.Err failure)])))

;; Lender-only edges: R4, a borrow of an arena root's interior (a scalar
;; read through an allocation) keeps the root's lenders while the reference
;; lives; C4, a copy between bare owners relates their nameless nodes both
;; ways, as `Arena r`'s invariant brand does.
(define (normalize-lender-edges!
  [state : (& state NormalizeState)]
  [input : (& input OwnershipNormalizeArena)]
  [shapes : (& shapes NormalizeShapes)]
  [nodes : (& nodes NormalizeNodes)]
  [edges : (&mut edges NormalizeRegionEdges)]) : unit
  (let
    [index : i64 0]
    (while (and (< index state.flow-count) (not edges.exhausted))
      (let
        [from : i64 (array-ref state.flow-from index)]
        [to : i64
          (normalize-region-root state (array-ref state.flow-to-place index))]
        [shape : i64
          (array-ref shapes.place-shapes (array-ref state.flow-to-place index))]
        [roots : (__tl_dyn-array i64) (normalize-no-i64s)]
        [at : i64 0]
        (when
          (>= from 0)
          (set! from (normalize-region-root state from))
          (cond
            [(and
                (array-ref state.flow-contents index)
                (normalize-lender-arena? state input from)
                (>= shape 0)
                (> (array-ref shapes.lens.items shape) 0))
              (let
                [outer : i64
                  (normalize-node-of
                    nodes
                    shapes
                    to
                    (normalize-shape-first shapes shape))]
                (normalize-key-nodes-into!
                  nodes
                  shapes
                  from
                  (array-ref shapes.place-shapes from)
                  (&mut roots))
                (while (and (>= outer 0) (< at (array-length roots)))
                  (normalize-region-edge-kind!
                    edges
                    (array-ref roots at)
                    outer
                    true)
                  (set! at (+ at 1))))]
            [(and
              (not (array-ref state.flow-contents index))
              (= (array-ref nodes.place-count from) 1)
              (= (array-ref nodes.place-count to) 1)
              (=
                (array-ref nodes.names.items (array-ref nodes.place-first from))
                -1)
              (=
                (array-ref nodes.names.items (array-ref nodes.place-first to))
                -1))
              (normalize-region-edge-kind!
                edges
                (array-ref nodes.place-first from)
                (array-ref nodes.place-first to)
                false)
              (normalize-region-edge-kind!
                edges
                (array-ref nodes.place-first to)
                (array-ref nodes.place-first from)
                false)]
            [else unit])))
      (set! index (+ index 1)))))

(defstruct NormalizeAuthorityUse
  (loan i64)
  (holder i64)
  (next i64))

;; Per loan of the body: whether an `ArenaEnd` ends it, that is, whether a
;; use of an ended binder (`NormalizeState.arena-ends`) demands its lender.
(define (normalize-ended-loans
  [state : (& state NormalizeState)]
  [arena : (& arena OwnershipNormalizedArena)]) : (__tl_dyn-array bool)
  (let
    [out : (__tl_dyn-array bool) (__tl_make-array bool state.loan-count)]
    [ended : (__tl_dyn-array bool)
      (__tl_make-array
        bool
        (if (= (array-length state.arena-ends.cells) 0)
          0
          state.place-count))]
    [index : i64 0]
    [any? : bool false]
    (while (< index (array-length state.arena-ends.cells))
      (when
        (> (array-ref state.arena-ends.cells index) 0)
        (set!
          (array-ref
            ended
            (normalize-region-root
              state
              (- (array-ref state.arena-ends.cells index) 1)))
          true)
        (set! any? true))
      (set! index (+ index 1)))
    (set! index 0)
    (while (and any? (< index (array-length arena.use-places)))
      (let
        [holder : i64 (array-ref arena.use-places index)]
        (when
          (and
            (>= holder 0)
            (array-ref ended (normalize-region-root state holder)))
          (let
            [row : i64 (* index arena.words)]
            [id : i64
              (normalize-next-loan (& arena.use-rows) row arena.words 0)]
            (while (>= id 0)
              (let
                [loan : i64 (normalize-lender-loan state arena id)]
                (when (>= loan 0) (set! (array-ref out loan) true)))
              (set!
                id
                (normalize-next-loan
                  (& arena.use-rows)
                  row
                  arena.words
                  (+ id 1)))))))
      (set! index (+ index 1)))
    out))

;; The loans the uses of `holder` demand, each once (the first `count` of
;; `demands`).
(define (normalize-holder-loans
  [demands : (& demands (__tl_dyn-array NormalizeAuthorityUse))]
  [count : i64]
  [holder : i64]) : (__tl_dyn-array i64)
  (let
    [out : (__tl_dyn-array i64) (normalize-no-i64s)]
    [at : i64 0]
    (while (< at count)
      (when
        (= (array-ref demands at).holder holder)
        (let
          [loan : i64 (array-ref demands at).loan]
          [seen : i64 0]
          [found? : bool false]
          (while (and (not found?) (< seen (array-length out)))
            (when (= (array-ref out seen) loan) (set! found? true))
            (set! seen (+ seen 1)))
          (unless found? (normalize-push! out loan))))
      (set! at (+ at 1)))
    out))

;; Lender `id`'s authority loan, or -1 (`NormalizeState.arena-loans`).
(define (normalize-lender-loan
  [state : (& state NormalizeState)]
  [arena : (& arena OwnershipNormalizedArena)]
  [id : i64]) : i64
  (-
    (normalize-table-ref
      (& state.arena-loans)
      (+
        (* 2 (array-ref arena.lenders id).site.index)
        (if (= (array-ref arena.lenders id).kind 2)
          1
          0)))
    1))

;; The failure of an `:invalidate` call whose operand `arena.passed` holds
;; the arena the call ends (`normalize-lender-passed!`), reported at that
;; operand with where the arena's lender was made.
(define (normalize-passed-failure
  [state : (& state NormalizeState)]
  [arena : (& arena OwnershipNormalizedArena)])
  (:cold) : NormalizeUnit
  (let
    [loan : i64 (normalize-lender-loan state arena arena.passed-lender)]
    [source : (& state own.OwnershipSource)
      (& (array-ref state.body.places arena.passed).source)]
    (NormalizeUnit.Err
      (box
        (OwnershipNormalizeFailure.Borrowed
          (own.OwnershipFailure
            own.OwnershipFailureKind.Loan
            -1
            -1
            arena.passed
            -1
            loan
            (own.ownership-source-copy source)
            "an :invalidate call passes a value of the arena it ends")
          (OwnershipBorrowDiagnostic
            (normalize-binder-name
              state
              (normalize-place-root state arena.passed))
            (normalize-no-i64s)
            9
            (own.ownership-source-copy
              (if (>= loan 0)
                (& (array-ref state.body.loans loan).source)
                source))
            -1
            -1))))))

;; G1 use rows refer to points before the ordinary liveness pass inserts
;; instructions. Bucket them at those exact points, emit holder-keyed demands,
;; and relocate the ordinary notes to the same original instructions.
(define (normalize-authority-uses!
  [state : (&mut state NormalizeState)]
  [arena : (& arena OwnershipNormalizedArena)]) : NormalizeUnit
  (when (>= arena.passed 0) (return (normalize-passed-failure (& state) arena)))
  (when
    (= (array-length state.arena-loans.cells) 0)
    (return (NormalizeUnit.Ok unit)))
  (let
    [blocks : i64 state.block-count]
    [offsets : (__tl_dyn-array i64) (__tl_make-array i64 (+ blocks 1))]
    [block : i64 0]
    (while (< block blocks)
      (set!
        (array-ref offsets (+ block 1))
        (+
          (array-ref offsets block)
          (array-ref state.instruction-counts block)
          1))
      (set! block (+ block 1)))
    (let
      [points : i64 (array-ref offsets blocks)]
      [_budget : unit
        (try
          (normalize-charge! state 0 (+ points (array-length arena.use-rows)) 0))]
      [heads : (__tl_dyn-array i64) (__tl_make-array i64 points)]
      [mapped : (__tl_dyn-array i64) (__tl_make-array i64 points)]
      [demands : (__tl_dyn-array NormalizeAuthorityUse)
        (__tl_make-array NormalizeAuthorityUse 0)]
      ;; Per loan: an owner's or brand's loan that an `ArenaEnd` of this
      ;; body ends. No other such loan can conflict, so nothing demands it.
      [ending : (__tl_dyn-array bool) (normalize-ended-loans (& state) arena)]
      [count : i64 0]
      [use : i64 0]
      (while (< use (array-length arena.use-places))
        (let
          [holder : i64 (array-ref arena.use-places use)]
          [row : i64 (* use arena.words)]
          [point : i64
            (+
              (array-ref offsets (array-ref arena.use-blocks use))
              (array-ref arena.use-indices use))]
          [id : i64 (normalize-next-loan (& arena.use-rows) row arena.words 0)]
          (while (>= id 0)
            (let
              [loan : i64 (normalize-lender-loan (& state) arena id)]
              (when
                (and (< loan 0) (= (array-ref arena.lenders id).kind 1))
                (return
                  (normalize-unit-structural
                    "ownership normalization: missing lexical authority")))
              (when
                (and
                  (>= loan 0)
                  (or
                    (= (array-ref arena.lenders id).kind 1)
                    (array-ref ending loan)))
                (try (normalize-charge! state 1 1 0))
                (normalize-reserve! demands count NormalizeAuthorityUse)
                (set!
                  (array-ref demands count)
                  ;; A synthetic referent takes its regions from the
                  ;; handle through which it is accessed. That handle is
                  ;; defined again on each iteration of a lexical scope.
                  (NormalizeAuthorityUse
                    loan
                    (normalize-region-root (& state) holder)
                    (array-ref heads point)))
                (set! count (+ count 1))
                (set! (array-ref heads point) count)))
            (set!
              id
              (normalize-next-loan (& arena.use-rows) row arena.words (+ id 1)))))
        (set! use (+ use 1)))
      (when (= count 0) (return (NormalizeUnit.Ok unit)))
      (set! block 0)
      (while (< block blocks)
        (let
          [held : i64 (array-ref state.instruction-counts block)]
          [old : (__tl_dyn-array own.OwnershipInstruction)
            (replace!
              (array-ref state.body.blocks block).instructions
              (normalize-no-instructions))]
          [index : i64 0]
          (set! (array-ref state.instruction-counts block) 0)
          (while (<= index held)
            (let
              [point : i64 (+ (array-ref offsets block) index)]
              [link : i64 (array-ref heads point)]
              (while (> link 0)
                (let
                  [use : (& demands NormalizeAuthorityUse)
                    (& (array-ref demands (- link 1)))]
                  (normalize-instruction-append!
                    state
                    block
                    (own.OwnershipInstruction
                      (own.OwnershipOperation.MayUseLoan
                        (normalize-loan-id (& state) use.loan)
                        (normalize-place-id (& state) use.holder))
                      (if (< index held)
                        (try
                          (normalize-source-copy!
                            state
                            (& (array-ref old index).source)))
                        (let
                          [source : own.OwnershipSource
                            (own.ownership-source-copy
                              (& (array-ref state.body.blocks block).source))]
                          (try (normalize-source-charge! state (& source)))
                          source))))
                  (set! link use.next)))
              (set!
                (array-ref mapped point)
                (array-ref state.instruction-counts block))
              (when
                (< index held)
                (let
                  ;; An `ArenaEnd` sentinel's ended place (`normalize-arena-end!`).
                  [ended : i64
                    (match (& (array-ref old index).operation)
                      [(own.OwnershipOperation.Assign place)
                        (-
                          (normalize-table-ref (& state.arena-ends) place.index)
                          1)]
                      [_ -1])]
                  (if (< ended 0)
                    (normalize-instruction-append!
                      state
                      block
                      (unsafe
                        (ptr-read (ptr-offset (__tl_array-data old) index))))
                    (let
                      [source : own.OwnershipSource
                        (own.ownership-source-copy
                          (& (array-ref old index).source))]
                      (normalize-instruction-append!
                        state
                        block
                        (unsafe
                          (ptr-read (ptr-offset (__tl_array-data old) index))))
                      ;; Each loan a use of the ended value demands ends
                      ;; here. Invalidating the lender's marker conflicts
                      ;; with a value that holds the loan and is used later;
                      ;; the core defers that conflict to a use of a value
                      ;; the end also invalidated (`ownership-defer-loan!`).
                      (let
                        [ending : (__tl_dyn-array i64)
                          (normalize-holder-loans
                            (& demands)
                            count
                            (normalize-region-root (& state) ended))]
                        [at : i64 0]
                        (while (< at (array-length ending))
                          (try (normalize-source-charge! state (& source)))
                          (normalize-instruction-append!
                            state
                            block
                            (own.OwnershipInstruction
                              (own.OwnershipOperation.Invalidate
                                (normalize-place-id
                                  (& state)
                                  (array-ref
                                    state.body.loans
                                    (array-ref ending at)).place.index))
                              (own.ownership-source-copy (& source))))
                          (set! at (+ at 1)))))))))
            (set! index (+ index 1))))
        (set! block (+ block 1)))
      (set! use 0)
      (while (< use state.use-count)
        (set!
          (array-ref state.use-indices use)
          (array-ref
            mapped
            (+
              (array-ref offsets (array-ref state.use-blocks use))
              (array-ref state.use-indices use))))
        (set! use (+ use 1)))
      (NormalizeUnit.Ok unit))))

;; Test builds check the gate: a body whose typed store counts no lender site
;; mints no lender (`TypedStore.lender-sites`).
(cfg
  test
  (define (normalize-lender-gate-check!
    [state : (&mut state NormalizeState)]
    [store : (&mut store typed.TypedStore)]
    [lease : (& lease (typed.TypedBodyLease intern))]
    [return-type : i64]) : NormalizeUnit
    (match (normalize-lenders!
      state
      store
      lease
      (__tl_make-array
        (OwnershipNormalizeArena
          (normalize-no-i64s)
          (normalize-no-i64s)
          (__tl_make-array bool (array-length state.variances.covariant))
          (normalize-no-bools)))
      return-type
      false)
      [(NormalizeLenderLane.Ok (OwnershipNormalizedLenders.Gated arenas))
        (if (and
          (> (array-length (array-ref arenas 0).lenders) 0)
          (<= store.lender-sites 0))
          (NormalizeUnit.Err
            (box
              (OwnershipNormalizeFailure.Structural
                "ownership normalization: an arena lender without a lender site")))
          (NormalizeUnit.Ok unit))]
      [_ (NormalizeUnit.Ok unit)])))

;; Test builds log each lane's lender kinds and, per use, its source line,
;; the lenders it demands, its coordinates and its place, for the arena lender
;; tests: a body is `-1 count kind...`, a use `line mask block index root consumed`
;; (lender `i` is mask bit `i`; the use of place root `root` comes before
;; instruction `index` of `block`; `consumed` marks its Consume operand),
;; and an Invalidate `line -2-mask block
;; index root 0` with the lenders its place holds.
;; Entry 0 is the logged length; a full log drops later lanes.
(cfg
  test
  (define normalize-lender-test-log : (__tl_dyn-array i64)
    (__tl_make-array i64 65536)))

(cfg
  test
  (define (normalize-lender-test-push! [value : i64]) : unit
    (let
      [at : i64 (+ (array-ref normalize-lender-test-log 0) 1)]
      (when
        (< at (array-length normalize-lender-test-log))
        (set! (array-ref normalize-lender-test-log at) value)
        (set! (array-ref normalize-lender-test-log 0) at)))))

(cfg
  test
  (define (normalize-lender-test-record!
    [state : (& state NormalizeState)]
    [arena : (& arena OwnershipNormalizedArena)]) : unit
    (let
      [index : i64 0]
      (normalize-lender-test-push! -1)
      (normalize-lender-test-push! (array-length arena.lenders))
      (while (< index (array-length arena.lenders))
        (normalize-lender-test-push! (array-ref arena.lenders index).kind)
        (set! index (+ index 1)))
      (set! index 0)
      (while (< index (array-length arena.use-places))
        (let
          [block : i64 (array-ref arena.use-blocks index)]
          [at : i64 (array-ref arena.use-indices index)]
          (when
            (>= (array-ref arena.use-places index) 0)
            (normalize-lender-test-push!
              (if (< at (array-ref state.instruction-counts block))
                (array-ref (array-ref state.body.blocks block).instructions at).source.line
                (array-ref state.body.blocks block).source.line))
            (normalize-lender-test-push!
              (array-ref arena.use-rows (* index arena.words)))
            (normalize-lender-test-push! block)
            (normalize-lender-test-push! at)
            (normalize-lender-test-push! (array-ref arena.use-places index))
            (normalize-lender-test-push!
              (if (and
                (< at (array-ref state.instruction-counts block))
                (match (&
                  (array-ref
                    (array-ref state.body.blocks block).instructions
                    at).operation)
                  [(own.OwnershipOperation.Consume place)
                    (=
                      (normalize-place-root state place.index)
                      (array-ref arena.use-places index))]
                  [_ false]))
                1
                0))))
        (set! index (+ index 1)))
      (let
        [block : i64 0]
        (while (< block state.block-count)
          (set! index 0)
          (while (< index (array-ref state.instruction-counts block))
            (match (&
              (array-ref (array-ref state.body.blocks block).instructions index).operation)
              [(own.OwnershipOperation.Invalidate place)
                (normalize-lender-test-push!
                  (array-ref
                    (array-ref state.body.blocks block).instructions
                    index).source.line)
                (normalize-lender-test-push!
                  (-
                    -2
                    (array-ref
                      arena.rows
                      (* (normalize-place-root state place.index) arena.words))))
                (normalize-lender-test-push! block)
                (normalize-lender-test-push! index)
                (normalize-lender-test-push!
                  (normalize-place-root state place.index))
                (normalize-lender-test-push! 0)]
              [_ unit])
            (set! index (+ index 1)))
          (set! block (+ block 1)))))))

;; The log so far, which is then emptied.
(cfg
  test
  (define (normalize-lender-test-take!) : (__tl_dyn-array i64)
    (let
      [count : i64 (array-ref normalize-lender-test-log 0)]
      [out : (__tl_dyn-array i64) (__tl_make-array i64 count)]
      [index : i64 0]
      (while (< index count)
        (set!
          (array-ref out index)
          (array-ref normalize-lender-test-log (+ index 1)))
        (set! index (+ index 1)))
      (set! (array-ref normalize-lender-test-log 0) 0)
      out)))

;; A compiler built with `--cfg arena-lender-dump` prints each lender lane
;; with a lender to stderr (lenders by kind and typed site, per-place rows
;; and per-use demand): a test aid that compares lanes across builds.
(cfg
  arena-lender-dump
  (define (normalize-lender-dump
    [body : (& body own.OwnershipBody)]
    [arena : (& arena OwnershipNormalizedArena)]) : unit
    (cfg
      arena-lender-dump
      (when
        (> (array-length arena.lenders) 0)
        (io.print-error "lenders ")
        (io.print-error (string.int->string (cast body.id.owner : i64)))
        (io.print-error " ")
        (io.print-error (string.int->string (cast body.id.generation : i64)))
        (io.print-error " ")
        (io.print-error (string.int->string (array-length body.places)))
        (io.print-error " ")
        ;; The path's byte count: the body's path text is not at hand here.
        (io.print-error "path-bytes=")
        (io.print-error
          (string.int->string (array-ref body.blocks 0).source.path.bytes))
        (io.print-error ":")
        (io.print-error
          (string.int->string (array-ref body.blocks 0).source.line))
        (io.print-error "\n")
        (let
          [index : i64 0]
          (while (< index (array-length arena.lenders))
            (io.print-error "L")
            (normalize-lender-dump-one arena index)
            (io.print-error " ")
            (io.print-error
              (string.int->string (array-ref arena.lenders index).region))
            (io.print-error "\n")
            (set! index (+ index 1)))
          (set! index 0)
          (while (< (* index arena.words) (array-length arena.rows))
            (io.print-error "R ")
            (io.print-error (string.int->string index))
            (normalize-lender-dump-row
              arena
              (& arena.rows)
              (* index arena.words))
            (set! index (+ index 1)))
          (set! index 0)
          (while (< index (array-length arena.use-places))
            (when
              (>= (array-ref arena.use-places index) 0)
              (io.print-error "U ")
              (io.print-error
                (string.int->string (array-ref arena.use-blocks index)))
              (io.print-error " ")
              (io.print-error
                (string.int->string (array-ref arena.use-indices index)))
              (io.print-error " ")
              (io.print-error
                (string.int->string (array-ref arena.use-places index)))
              (normalize-lender-dump-row
                arena
                (& arena.use-rows)
                (* index arena.words)))
            (set! index (+ index 1))))))
    unit))

(cfg
  arena-lender-dump
  (define (normalize-lender-dump-one
    [arena : (& arena OwnershipNormalizedArena)]
    [loan : i64]) : unit
    (cfg
      arena-lender-dump
      (begin
        (io.print-error " ")
        (io.print-error
          (string.int->string (array-ref arena.lenders loan).kind))
        (io.print-error ":")
        (io.print-error
          (string.int->string (array-ref arena.lenders loan).site.index))))
    unit))

(cfg
  arena-lender-dump
  (define (normalize-lender-dump-row
    [arena : (& arena OwnershipNormalizedArena)]
    [rows : (& rows (__tl_dyn-array i64))]
    [row : i64]) : unit
    (cfg
      arena-lender-dump
      (let
        [loan : i64 0]
        (while (< loan (array-length arena.lenders))
          (when
            (!=
              (bit-and
                (array-ref rows (+ row (/ loan 64)))
                (shl 1 (bit-and loan 63)))
              0)
            (normalize-lender-dump-one arena loan))
          (set! loan (+ loan 1)))
        (io.print-error "\n")))
    unit))

;; A compiler built with `--cfg ownership-mir-dump` prints every normalized
;; body's ownership graph to stderr before the core checks it (a debugging
;; aid; other builds print nothing).
(define (normalize-mir-dump [body : (& body own.OwnershipBody)]) : unit
  (cfg
    ownership-mir-dump
    (match (ownership_dump.ownership-dump
      body
      (own.ownership-default-limits)
      "<body>")
      [(ownership_dump.OwnershipDumpResult.Ok text) (io.print-error text)]
      [(ownership_dump.OwnershipDumpResult.Err _)
        (io.print-error "ownership-mir-dump: the graph does not validate\n")]))
  unit)

;; `products` gives the struct and tuple shapes by class key (see
;; `OwnershipNormalizeProduct`); a body without projections needs none.
(define (ownership-normalize-with-products!
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [root : typed.TypedOccurrenceId]
  [return-type : typed.TypedTypeId]
  [classes : (__tl_dyn-array OwnershipNormalizeTypeClass)]
  [products : (__tl_dyn-array OwnershipNormalizeProduct)]
  [variances : OwnershipNormalizeVariances]
  [writes : OwnershipNormalizeGlobalWrites]
  [limits : OwnershipNormalizeLimits]) : OwnershipNormalizeResult
  (match (ownership-normalize-with-products-boxed!
    store
    lease
    root
    return-type
    classes
    products
    variances
    writes
    limits)
    [(NormalizeBodyResult.Ok body) (OwnershipNormalizeResult.Ok body)]
    [(NormalizeBodyResult.Err err) (OwnershipNormalizeResult.Err (deref err))]))

(define (ownership-normalize-with-products-boxed!
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [root : typed.TypedOccurrenceId]
  [return-type : typed.TypedTypeId]
  [classes : (__tl_dyn-array OwnershipNormalizeTypeClass)]
  [products : (__tl_dyn-array OwnershipNormalizeProduct)]
  [variances : OwnershipNormalizeVariances]
  [writes : OwnershipNormalizeGlobalWrites]
  [limits : OwnershipNormalizeLimits]) : NormalizeBodyResult
  ;; A hard depth ceiling bounds compiler stack use even for caller-supplied
  ;; limits (the compiler runs on the runtime's 1 GiB main stack). All
  ;; arithmetic below is subtraction-checked before allocation.
  (unless
    (and
      (>= limits.records 32)
      (<= limits.records 1048576)
      (>= limits.depth 1)
      (<= limits.depth 4096)
      (>= limits.work 32)
      (>= limits.source-bytes 1))
    (return (normalize-body-resource)))
  (let
    [types : (__tl_dyn-array own.OwnershipType)
      (__tl_make-array own.OwnershipType normalize-first-value-type)]
    [keys : (__tl_dyn-array i64)
      (__tl_make-array i64 normalize-first-value-type)]
    [type : i64 0]
    ;; The root is the last occurrence minted.
    [occurrences : i64
      (if (and (>= root.handle.index 0) (< root.handle.index limits.records))
        (+ root.handle.index 1)
        0)]
    ;; Primitive codes 0-12, then the Never slot 13, which never receives
    ;; storage (`normalize-storage-type?`). None has a class key.
    (while (< type normalize-first-value-type)
      (set!
        (array-ref types type)
        (own.OwnershipType
          (if (= type 1)
            own.OwnershipTypeKind.Boolean
            own.OwnershipTypeKind.Scalar)
          true))
      (set! (array-ref keys type) -1)
      (set! type (+ type 1)))
    (let
      [state : NormalizeState
        (NormalizeState
          (own.OwnershipBody
            (typed.typed-body-copy (& lease.body))
            types
            (__tl_make-array own.OwnershipLocal 0)
            (__tl_make-array own.OwnershipPlace 0)
            (__tl_make-array own.OwnershipLoan 0)
            (__tl_make-array own.OwnershipCleanup 0)
            (__tl_make-array own.OwnershipObligation 0)
            (__tl_make-array own.OwnershipBlock 0)
            (own.OwnershipBlockId (typed.typed-body-copy (& lease.body)) 0))
          classes
          (normalize-no-i64s)
          (__tl_make-array i64 normalize-first-value-type)
          (__tl_make-array bool normalize-first-value-type)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          products
          variances
          writes
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-sources)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-sources)
          (normalize-no-bools)
          keys
          (normalize-no-i64s)
          -1
          -1
          -1
          false
          -1
          false
          false
          -1
          (normalize-no-i64s)
          -1
          (__tl_make-array typed.TypedBinderId 0)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          0
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-sources)
          (normalize-no-i64s)
          (normalize-no-i64s)
          0
          (__tl_make-array i64 occurrences)
          (__tl_make-array i64 occurrences)
          (__tl_make-array NormalizeNode 0)
          (__tl_make-array NormalizeBinder 0)
          limits
          24
          24
          0
          -1
          -1
          -1
          0
          0
          (normalize-no-i64s)
          0
          (normalize-no-i64s)
          0
          0
          0
          0
          0
          0
          -1
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-i64s)
          (normalize-i64s)
          (normalize-i64s)
          (normalize-i64s)
          (normalize-i64s)
          (normalize-bools)
          (normalize-i64s)
          -1
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-bools)
          (normalize-no-bools)
          (normalize-no-bools)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          0
          0
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-sources)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-deferred-receivers)
          0
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (NormalizeTable (normalize-no-i64s))
          (NormalizeTable (normalize-no-i64s))
          (NormalizeTable (normalize-no-i64s))
          normalize-first-value-type
          0
          0
          occurrences
          (__tl_make-array typed.TypedHandle 0)
          (__tl_make-array NormalizePlaceStep 0)
          (normalize-no-i64s)
          0
          (normalize-i64s)
          (normalize-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (normalize-no-i64s)
          (NormalizeTable (normalize-no-i64s))
          (NormalizeTable (normalize-no-i64s)))]
      [_projected : unit (try (normalize-projected! (&mut state) store lease))]
      [result-type : i64
        (try (normalize-type! (&mut state) store lease return-type))]
      [_result : unit (set! state.return-type result-type)]
      [_parameters : unit
        (try (normalize-parameters! (&mut state) store lease))]
      [loans-entry : i64 (try (normalize-parameter-entry! (&mut state)))]
      [entry : i64
        (try (normalize-brand-authorities! (&mut state) loans-entry))]
      [_globals : unit
        (try (normalize-global-places! (&mut state) store lease))]
      [value
        : NormalizeValue
        ;; The body's value is what it returns.
        (try
          (normalize-walk-in-context! (&mut state) store lease root entry 0 4))]
      [_issued : unit
        (when
          (normalize-deferred-pending? (& state))
          (return
            (normalize-body-unsupported
              "ownership normalization: unissued referent loan")))]
      (unless
        (or (= value.type 13) (= value.type result-type))
        (return (NormalizeBodyResult.Err (box (normalize-type-error)))))
      (when
        (>= value.block 0)
        (let
          [operands : (__tl_dyn-array own.OwnershipPlaceId)
            (normalize-no-place-ids)]
          ;; The function's own obligations (`:invalidate` brands)
          ;; end with its body, and so does the storage of its parameters
          ;; and temporaries.
          (when
            (> state.owner-count 0)
            (let
              [header : NormalizeHeader
                (try (normalize-header! (&mut state) store lease root))]
              [source : own.OwnershipSource
                (match (typed.typed-origin-get! store lease header.origin)
                  [(typed.TypedOriginView.Ok source)
                    (try (normalize-source-copy! (&mut state) source))]
                  [(typed.TypedOriginView.Err error)
                    (return (normalize-body-typed error))])]
              (try
                (normalize-exit-owners! (&mut state) value.block 0 5 (& source)))))
          (try (normalize-retire-function! (&mut state) value.block))
          (try (normalize-charge! (&mut state) 2 2 0))
          (normalize-i64s-push! (&mut state.return-places) value.place)
          (normalize-push-place-id!
            (&mut operands)
            (normalize-place-id (& state) value.place))
          (try
            (normalize-terminate!
              (&mut state)
              value.block
              (own.OwnershipTerminator.Return (own.OwnershipPlaceIds operands))))))
      (try (normalize-route-temps-ok (&mut state)))
      (try (normalize-note-exit-referent-uses! (&mut state)))
      (normalize-trim! (&mut state))
      (let
        [lenders : OwnershipNormalizedLenders
          (match (replace!
            state.variances.lenders
            OwnershipNormalizeLenderInput.Clear)
            [(OwnershipNormalizeLenderInput.Clear)
              (cfg
                test
                (try
                  (normalize-lender-gate-check!
                    (&mut state)
                    store
                    lease
                    return-type.handle.index)))
              OwnershipNormalizedLenders.Clear]
            [(OwnershipNormalizeLenderInput.Gated inputs)
              (match (normalize-lenders!
                (&mut state)
                store
                lease
                inputs
                return-type.handle.index
                true)
                [(NormalizeLenderLane.Ok lenders) lenders]
                [(NormalizeLenderLane.Err failure)
                  (return (NormalizeBodyResult.Err failure))])])]
        (cfg
          arena-lender-dump
          (match (& lenders)
            [(OwnershipNormalizedLenders.Gated arenas)
              (normalize-lender-dump (& state.body) (& (array-ref arenas 0)))]
            [_ unit]))
        (cfg
          test
          (match (& lenders)
            [(OwnershipNormalizedLenders.Gated arenas)
              (normalize-lender-test-record! (& state) (& (array-ref arenas 0)))]
            [_ unit]))
        (match (& lenders)
          [(OwnershipNormalizedLenders.Gated arenas)
            (try
              (normalize-authority-uses! (&mut state) (& (array-ref arenas 0))))]
          [_ unit])
        (let
          [shapes : NormalizeShapes
            (match (normalize-compute-shapes!
              (& state)
              store
              lease
              return-type.handle.index
              false)
              [(NormalizeShapesResult.Ok shapes) shapes]
              [(NormalizeShapesResult.Err failure)
                (return (NormalizeBodyResult.Err failure))])]
          (try (normalize-shapes-charge! (&mut state) (& shapes)))
          (try (normalize-solve-origins! (&mut state) (& shapes))))
        (normalize-trim-instructions! (&mut state))
        (normalize-mir-dump (& state.body))
        (match (own.ownership-check (& state.body) state.limits.core)
          [(own.OwnershipResult.Ok)
            (let
              [_charged : unit
                (try
                  (normalize-charge!
                    (&mut state)
                    0
                    (+
                      (normalize-deferred-work (& state))
                      (* state.binder-count (array-length state.body.loans)))
                    0))]
              [deferred : OwnershipNormalizeDeferred
                (match (normalize-deferred-effects (& state) state.limits.core)
                  [(NormalizeDeferredEffectsResult.Ok value) value]
                  [(NormalizeDeferredEffectsResult.Err failure)
                    (return (NormalizeBodyResult.Err failure))])]
              [borrowed-globals : (__tl_dyn-array i64)
                (normalize-borrowed-globals (& state))]
              [mutable-views : (__tl_dyn-array i64)
                (normalize-mutable-views (& state))]
              [storage-ends : (__tl_dyn-array i64)
                (__tl_make-array i64 state.retired-blocks.len)]
              [ended : i64 0]
              (while (< ended state.retired-blocks.len)
                (set!
                  (array-ref storage-ends ended)
                  (+
                    (* (array-ref state.retired-blocks.items ended) 4294967296)
                    (array-ref state.retired-indices.items ended)))
                (set! ended (+ ended 1)))
              (NormalizeBodyResult.Ok
                (OwnershipNormalizedBody
                  state.body
                  state.nodes
                  state.binders
                  root
                  result-type
                  state.records
                  state.work
                  state.bytes
                  deferred
                  borrowed-globals
                  mutable-views
                  storage-ends
                  lenders)))]
          ;; The core's own bounds and unsupported shapes are this route's
          ;; limits, not the program's: such a body is unsupported here.
          [(own.OwnershipResult.Err failure)
            (NormalizeBodyResult.Err
              (box
                (match (normalize-core-limit (& failure))
                  [(NormalizeCoreLimit.Resource)
                    (return (normalize-body-resource))]
                  [(NormalizeCoreLimit.Unsupported)
                    (return
                      (normalize-body-unsupported
                        "ownership normalization: core unsupported shape"))]
                  [(NormalizeCoreLimit.No)
                    (match (normalize-escape-diagnostic (& state) (& failure))
                      [(NormalizeEscapeResult.Some diagnostic)
                        (return
                          (NormalizeBodyResult.Err
                            (box (OwnershipNormalizeFailure.Escaped diagnostic))))]
                      [(NormalizeEscapeResult.No) unit])
                    (match (normalize-obligation-diagnostic
                      (& state)
                      (& failure))
                      [(NormalizeObligationDiagnosticResult.Some diagnostic)
                        (return
                          (NormalizeBodyResult.Err
                            (box
                              (OwnershipNormalizeFailure.Obligation diagnostic))))]
                      [(NormalizeObligationDiagnosticResult.No) unit])
                    (match (normalize-move-diagnostic (& state) (& failure))
                      [(NormalizeMoveDiagnosticResult.Some diagnostic)
                        (OwnershipNormalizeFailure.Moved failure diagnostic)]
                      [(NormalizeMoveDiagnosticResult.No)
                        (match (normalize-borrow-diagnostic
                          (& state)
                          (& failure))
                          [(NormalizeBorrowDiagnosticResult.Some
                              diagnostic
                              source)
                            (let
                              [located : own.OwnershipFailure failure]
                              (set! located.source source)
                              (OwnershipNormalizeFailure.Borrowed
                                located
                                diagnostic))]
                          [(NormalizeBorrowDiagnosticResult.No)
                            (OwnershipNormalizeFailure.Core failure)])])])))])))))