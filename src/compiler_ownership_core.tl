;; Typed, storage-independent ownership graph (#8449).
;; This is the initialization/move/loan/cleanup core, not a replacement for source checking
;; yet. The caller owns every array/string for the duration of validation and
;; solving. Provenance expansion frames are the one shared table: a source
;; carries their id and renders text only for diagnostics.
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import compiler_intern as ci)

;; Numeric indices have meaning only within one immutable body revision. No
;; arithmetic packs a source name, field ordinal, or pool id into an identity.
(defstruct OwnershipBodyId
  (owner u64)
  (generation u64)
  (revision u64))

(defstruct OwnershipLocalId
  (body OwnershipBodyId)
  (index i64))

(defstruct OwnershipTypeId
  (body OwnershipBodyId)
  (index i64))

(defstruct OwnershipPlaceId
  (body OwnershipBodyId)
  (index i64))

(defstruct OwnershipBlockId
  (body OwnershipBodyId)
  (index i64))

(defstruct OwnershipLoanId
  (body OwnershipBodyId)
  (index i64))

(defstruct OwnershipCleanupId
  (body OwnershipBodyId)
  (index i64))

(defstruct OwnershipObligationId
  (body OwnershipBodyId)
  (index i64))

(define (ownership-body-id-copy [id : (& id OwnershipBodyId)]) : OwnershipBodyId
  (OwnershipBodyId id.owner id.generation id.revision))

;; Body-relative handle copy helpers and (when a body table is named)
;; membership predicates generated from one table.
(defmacro (def-ownership-id-helpers [entries : Expr ...]) : Decls
  (let
    [i : i64 (- (expr-list-length entries) 1)]
    [out : ExprList (expr-list-empty)]
    (while (>= i 0)
      (match (expr-list-nth entries i)
        [(Expr.Call name args)
          (let
            [copy-fn : Expr (expr-list-nth args 0)]
            (when
              (>= (expr-list-length args) 3)
              (let
                [pred-fn : Expr (expr-list-nth args 1)]
                [field : String
                  (match (expr-list-nth args 2)
                    [(Expr.Var f) f]
                    [_
                      (comptime-error
                        "def-ownership-id-helpers: field must be bare")])]
                (set!
                  out
                  (expr-list-cons
                    `(define (,pred-fn
                      [body : (& body OwnershipBody)]
                      [id : (& id ,name)]) : bool
                      (and
                        (= body.id.owner id.body.owner)
                        (= body.id.generation id.body.generation)
                        (= body.id.revision id.body.revision)
                        (>= id.index 0)
                        (<
                          id.index
                          (array-length ,(expr-struct-get `body field)))))
                    out))))
            (set!
              out
              (expr-list-cons
                `(define (,copy-fn [id : (& id ,name)]) : ,name
                  (,name (ownership-body-id-copy (& id.body)) id.index))
                out)))]
        [_
          (comptime-error
            "def-ownership-id-helpers: expected (Type copy-fn [pred-fn field])")])
      (set! i (- i 1)))
    `(begin
      ,@out)))

(def-ownership-id-helpers
  (OwnershipLocalId ownership-local-id-copy)
  (OwnershipTypeId ownership-type-id-copy ownership-type-id? types)
  (OwnershipPlaceId ownership-place-id-copy ownership-place-id? places)
  (OwnershipBlockId ownership-block-id-copy ownership-block-id? blocks)
  (OwnershipLoanId ownership-loan-id-copy ownership-loan-id? loans)
  (OwnershipCleanupId ownership-cleanup-id-copy ownership-cleanup-id? cleanups)
  (OwnershipObligationId
    ownership-obligation-id-copy
    ownership-obligation-id?
    obligations))

;; A source path by its id in the body's path table (`ownership-path-text`):
;; none, the body's own path, or a placeholder the checker names. Its byte
;; length travels with it: charges and validity read no text, and copying a
;; source copies no path.
(defstruct OwnershipPath
  (id i64)
  (bytes i64))

(define ownership-path-body-id : i64
  1)
(define ownership-path-body-placeholder-id : i64
  2)
(define ownership-path-cleanup-placeholder-id : i64
  3)

;; An owned copy of a path read through a reference.
(define (ownership-path-copy [path : (& path OwnershipPath)]) : OwnershipPath
  (OwnershipPath path.id path.bytes))

;; The empty path.
(define (ownership-path-none) : OwnershipPath
  (OwnershipPath 0 0))

;; The body's own path, `text` (none when empty).
(define (ownership-body-path [text : (& text str)]) : OwnershipPath
  (if (= (string.string-length text) 0)
    (ownership-path-none)
    (OwnershipPath ownership-path-body-id (string.string-length text))))

;; A placeholder path for provenance the body does not supply.
(define (ownership-placeholder-path [id : i64]) : OwnershipPath
  (OwnershipPath id (string.string-length (ownership-placeholder-text id))))

(define (ownership-placeholder-text [id : i64]) : String
  (if (= id ownership-path-cleanup-placeholder-id)
    "<ownership-cleanup>"
    "<ownership-body>"))

;; The text of `path` in the table of a body whose own path is `body-path`.
(define (ownership-path-text
  [path : (& path OwnershipPath)]
  [body-path : (& body-path str)]) : String
  (cond
    [(= path.id 0) ""]
    [(= path.id ownership-path-body-id) (string.copy body-path)]
    [else (ownership-placeholder-text path.id)]))

(defstruct OwnershipSource
  (path OwnershipPath)
  (line i64)
  (column i64)
  ;; The innermost frame of the expansion trace, or 0; the frame table owns
  ;; the frames, so copying a source copies one integer.
  (expansion i64))

(define (ownership-expansion-none) : i64
  (ci.intern-expansion-none))

(define (ownership-expansion-frame
  [previous : i64]
  [invocation-path-id : i64]
  [start-line : i64]
  [start-column : i64]
  [end-line : i64]
  [end-column : i64]
  [origin-path-id : i64]
  [macro-name-id : i64]) : i64
  (ci.intern-expansion-push
    previous
    invocation-path-id
    start-line
    start-column
    end-line
    end-column
    origin-path-id
    macro-name-id))

(define (ownership-expansion-text [expansion : i64]) : String
  (let
    [out : String ""]
    [cursor : i64 expansion]
    (while (ci.intern-expansion-live? cursor)
      (let
        [frame : ci.InternExpansionFrame (ci.intern-expansion-at cursor)]
        (set!
          out
          (str_cat.str-cat
            out
            (string.int->string frame.invocation-path-id)
            "|"
            (string.int->string frame.start-line)
            "|"
            (string.int->string frame.start-column)
            "|"
            (string.int->string frame.end-line)
            "|"
            (string.int->string frame.end-column)
            "|"
            (string.int->string frame.origin-path-id)
            "|"
            (string.int->string frame.macro-name-id)
            ";"))
        (set! cursor frame.previous)))
    out))

(define (ownership-expansion-bytes [expansion : i64]) : i64
  (ci.intern-expansion-bytes expansion))

(define (ownership-expansion-equal? [left : i64] [right : i64]) : bool
  (ci.intern-expansion-equal? left right))

(define (ownership-expansion-at [expansion : i64]) : ci.InternExpansionFrame
  (ci.intern-expansion-at expansion))

;; Array payloads sit in single-field structs. The published seed compiler
;; binds a borrowed enum payload to its slot's address rather than the array
;; descriptor stored there; a field borrow (`fields.items`) reads the
;; descriptor under every compiler that may build this module.
(defstruct OwnershipTypeIds
  (items (__tl_dyn-array OwnershipTypeId)))

(defenum OwnershipTypeKind
  (Scalar)
  (Boolean)
  (Product OwnershipTypeIds))

(defstruct OwnershipType
  (kind OwnershipTypeKind)
  (copy? bool))

(defstruct OwnershipLocal
  (type OwnershipTypeId)
  (parameter? bool)
  (source OwnershipSource))

(defenum OwnershipProjection
  (Root)
  (Field OwnershipPlaceId i64))

(defstruct OwnershipPlace
  (local OwnershipLocalId)
  (type OwnershipTypeId)
  (projection OwnershipProjection)
  (source OwnershipSource))

(defenum OwnershipLoanKind
  (Shared)
  (Exclusive))

(defenum OwnershipLoanOrigin
  (Direct)
  (Parent OwnershipLoanId))

;; Loan identities name static definitions. Backward analysis kills the old
;; instance unless a live descendant still retains it, or (for a definition on
;; a control-flow cycle) a holder may still carry it; forward transfer then
;; joins a shared reissue to a previous generation that remains active and
;; rejects an exclusive one.
(defstruct OwnershipLoan
  (place OwnershipPlaceId)
  (kind OwnershipLoanKind)
  (origin OwnershipLoanOrigin)
  (source OwnershipSource))

(defenum OwnershipAccess
  (Read)
  (Write))

(defstruct OwnershipCleanupField
  (ordinal i64)
  (cleanup OwnershipCleanupId))

;; These are explicit intrinsic contracts of the standalone ownership graph.
;; A source callee name or a same-typed function is not such a contract. Source
;; call admission remains unsupported until selected declaration evidence exists.
(defstruct OwnershipCleanupFields
  (items (__tl_dyn-array OwnershipCleanupField)))

(defenum OwnershipCleanupKind
  (Intrinsic)
  (Product OwnershipCleanupFields))

(defstruct OwnershipCleanup
  (type OwnershipTypeId)
  ;; Declared type ownership is separate from an explicit context-only hook.
  (type-owned? bool)
  (kind OwnershipCleanupKind)
  (source OwnershipSource))

(defenum OwnershipObligationMode
  (AutomaticRequired)
  (Discharge))

(defenum OwnershipObligationParent
  (Root)
  (Parent OwnershipObligationId))

;; Retained referents are real reads. Through reads additionally retain the
;; granting capability through the owner-consuming cleanup operation.
(defenum OwnershipCleanupUse
  (Read OwnershipPlaceId)
  (Through OwnershipLoanId OwnershipPlaceId))

(defstruct OwnershipObligation
  (parent OwnershipObligationParent)
  (place OwnershipPlaceId)
  (mode OwnershipObligationMode)
  (cleanup OwnershipCleanupId)
  (retained (__tl_dyn-array OwnershipCleanupUse))
  (source OwnershipSource))

;; Product places are complete: every field occurs exactly once. Distinct
;; fields of the same product are disjoint; an ancestor overlaps a descendant.
;; Reference, index, variant, and range projections must acquire their own
;; semantics before being admitted. They cannot be smuggled in as fields.
(defenum OwnershipOperation
  (Read OwnershipPlaceId)
  ;; Fresh initialization requires every destination leaf to be empty.
  (Initialize OwnershipPlaceId)
  ;; Ordinary assignment may overwrite non-cleanup storage.
  (Assign OwnershipPlaceId)
  (RequireEmpty OwnershipPlaceId)
  ;; Binding activation and value acquisition are one checked operation.
  (BindFresh OwnershipObligationId)
  ;; Construction acquires resources before a lexical binding becomes active.
  (BeginConstruction OwnershipObligationId)
  (BindComplete OwnershipObligationId)
  (BindMove OwnershipPlaceId OwnershipObligationId)
  (Leave OwnershipObligationId)
  (Cleanup OwnershipObligationId OwnershipCleanupId)
  (CleanupPlace OwnershipPlaceId OwnershipCleanupId)
  ;; A checked elaboration can retain an executable scope failure at its
  ;; original point, so it never masks an earlier value or loan failure.
  (CleanupFailure i64)
  (Consume OwnershipPlaceId)
  (Copy OwnershipPlaceId OwnershipPlaceId)
  (Move OwnershipPlaceId OwnershipPlaceId)
  ;; Storage/invalidation does not require an initialized value.
  (Invalidate OwnershipPlaceId)
  (Borrow OwnershipLoanId)
  (Reborrow OwnershipLoanId)
  ;; Capability retention only; this operation never accesses the referent.
  (UseLoan OwnershipLoanId)
  ;; A reference that may carry this loan is used here (its origin set
  ;; contains the loan). The loan is demanded if possibly active; unlike
  ;; UseLoan it need not be definitely active, since the reference may hold
  ;; another loan of its origin on this path. The place is the root place
  ;; whose value is read (the holder): the demand ends, going backward, where
  ;; a Copy or Move overwrites that whole root (`ownership-loan-liveness`).
  (MayUseLoan OwnershipLoanId OwnershipPlaceId)
  (AccessThrough OwnershipLoanId OwnershipPlaceId OwnershipAccess)
  ;; A checked consuming use, not a trusted promise that future uses vanish.
  (EndLoan OwnershipLoanId)
  ;; The reference whose referent is this place was overwritten (Rust NLL's
  ;; kill at an assignment): the place now names the new referent. Its active
  ;; loans stay active for their holders but leave the conflict set, except
  ;; for an access through a loan they descend from (`ownership-loan-conflict`).
  (KillLoans OwnershipPlaceId)
  (Unsupported String))

(defstruct OwnershipInstruction
  (operation OwnershipOperation)
  (source OwnershipSource))

(defstruct OwnershipPlaceIds
  (items (__tl_dyn-array OwnershipPlaceId)))

(defenum OwnershipTerminator
  (Goto OwnershipBlockId)
  (Branch OwnershipPlaceId OwnershipBlockId OwnershipBlockId)
  ;; Retained operands include returned values and implicit exit uses. They
  ;; are checked on this edge, never merged into another edge's fallthrough.
  (Return OwnershipPlaceIds)
  ;; Explicit by-value return. Discharge owners may transfer; With owners may
  ;; not escape. Ordinary Return above only carries retained reads.
  (ReturnOwned OwnershipPlaceIds)
  (Abort)
  (Unsupported String))

(defstruct OwnershipBlock
  (instructions (__tl_dyn-array OwnershipInstruction))
  (terminator OwnershipTerminator)
  (source OwnershipSource))

(defstruct OwnershipBody
  (id OwnershipBodyId)
  (types (__tl_dyn-array OwnershipType))
  (locals (__tl_dyn-array OwnershipLocal))
  (places (__tl_dyn-array OwnershipPlace))
  (loans (__tl_dyn-array OwnershipLoan))
  (cleanups (__tl_dyn-array OwnershipCleanup))
  (obligations (__tl_dyn-array OwnershipObligation))
  (blocks (__tl_dyn-array OwnershipBlock))
  (entry OwnershipBlockId))

(defenum OwnershipFailureKind
  (Structural)
  (Unsupported)
  (Uninitialized)
  (Loan)
  (Cleanup)
  (Resource))

(defstruct OwnershipFailure
  (kind OwnershipFailureKind)
  (block i64)
  (instruction i64)
  (place i64)
  (loan i64)
  (conflicting-loan i64)
  (source OwnershipSource)
  (message String))

(defenum OwnershipResult
  (Ok)
  (Err (Box OwnershipFailure)))

(defstruct OwnershipLimits
  (max-nodes i64)
  (max-state-cells i64)
  (max-work i64))

(define (ownership-default-limits) : OwnershipLimits
  (OwnershipLimits 1048576 16777216 67108864))

(define (ownership-body-id-equal?
  [a : (& a OwnershipBodyId)]
  [b : (& b OwnershipBodyId)]) : bool
  (and
    (= a.owner b.owner)
    (= a.generation b.generation)
    (= a.revision b.revision)))

(define (ownership-source-valid? [source : (& source OwnershipSource)]) : bool
  (and (> source.path.bytes 0) (> source.line 0) (> source.column 0)))

(define (ownership-charge! [work : (&mut work i64)] [limit : i64] [units : i64]) : bool
  (if (or (< units 0) (> units (- limit (deref work))))
    false
    (begin
      (set! (deref work) (+ (deref work) units))
      true)))

;; Diagnostic strings are owned output too. Charge every rendered occurrence,
;; including shared strings, so a small graph cannot amplify huge provenance
;; into an unbounded dump under a small work budget. One unit and both texts'
;; bytes are one charge: work only grows, so the sum runs out exactly when one
;; of its parts would.
(define (ownership-source-charge!
  [work : (&mut work i64)]
  [limit : i64]
  [source : (& source OwnershipSource)]) : bool
  (let
    [units : i64
      (+ 1 (+ source.path.bytes (ownership-expansion-bytes source.expansion)))]
    (if (> units (- limit (deref work)))
      false
      (begin
        (set! (deref work) (+ (deref work) units))
        true))))

(defmacro (ownership-fail
  [kind : Expr]
  [block : Expr]
  [instruction : Expr]
  [place : Expr]
  [source : Expr]
  [message : Expr]) : Expr
  `(ownership-failure ,kind ,block ,instruction ,place (& ,source) ,message))

;; `ownership-fail` of a resource (`exhausted`) or structural (`malformed`)
;; failure at a place of the whole body, or at an instruction.
(defmacro (ownership-exhausted [place : Expr] [source : Expr] [message : Expr]) : Expr
  `(ownership-fail OwnershipFailureKind.Resource -1 -1 ,place ,source ,message))

(defmacro (ownership-malformed [place : Expr] [source : Expr] [message : Expr]) : Expr
  `(ownership-fail
    OwnershipFailureKind.Structural
    -1
    -1
    ,place
    ,source
    ,message))

(defmacro (ownership-step-exhausted
  [block : Expr]
  [instruction : Expr]
  [source : Expr]
  [message : Expr]) : Expr
  `(ownership-fail
    OwnershipFailureKind.Resource
    ,block
    ,instruction
    -1
    ,source
    ,message))

(defmacro (ownership-step-malformed
  [block : Expr]
  [instruction : Expr]
  [source : Expr]
  [message : Expr]) : Expr
  `(ownership-fail
    OwnershipFailureKind.Structural
    ,block
    ,instruction
    -1
    ,source
    ,message))

(define (ownership-failure
  [kind : OwnershipFailureKind]
  [block : i64]
  [instruction : i64]
  [place : i64]
  [source : (& source OwnershipSource)]
  [message : String])
  (:cold) : OwnershipResult
  (OwnershipResult.Err
    (box
      (OwnershipFailure
        kind
        block
        instruction
        place
        -1
        -1
        (OwnershipSource
          (ownership-path-copy (& source.path))
          source.line
          source.column
          source.expansion)
        message))))

(define (ownership-loan-failure
  [block : i64]
  [instruction : i64]
  [place : i64]
  [loan : i64]
  [conflicting : i64]
  [source : (& source OwnershipSource)]
  [message : String])
  (:cold) : OwnershipResult
  (OwnershipResult.Err
    (box
      (OwnershipFailure
        OwnershipFailureKind.Loan
        block
        instruction
        place
        loan
        conflicting
        (OwnershipSource
          (ownership-path-copy (& source.path))
          source.line
          source.column
          source.expansion)
        message))))

(define (ownership-index? [index : i64] [length : i64]) : bool
  (and (>= index 0) (< index length)))

(define (ownership-obligation-parent [owner : (& owner OwnershipObligation)]) : i64
  (match (& owner.parent)
    [(OwnershipObligationParent.Root) -1]
    [(OwnershipObligationParent.Parent parent) parent.index]))

(define (ownership-loan-parent [loan : (& loan OwnershipLoan)]) : i64
  (match (& loan.origin)
    [(OwnershipLoanOrigin.Direct) -1]
    [(OwnershipLoanOrigin.Parent parent) parent.index]))

(define (ownership-loan-exclusive? [loan : (& loan OwnershipLoan)]) : bool
  (match (& loan.kind)
    [(OwnershipLoanKind.Shared) false]
    [(OwnershipLoanKind.Exclusive) true]))

(define (ownership-loan-permits-access?
  [loan : (& loan OwnershipLoan)]
  [access : (& access OwnershipAccess)]) : bool
  (match access
    [(OwnershipAccess.Read) true]
    [(OwnershipAccess.Write) (ownership-loan-exclusive? loan)]))

(define (ownership-root? [place : (& place OwnershipPlace)]) : bool
  (match (& place.projection)
    [(OwnershipProjection.Root) true]
    [_ false]))

(define (ownership-parent [place : (& place OwnershipPlace)]) : i64
  (match (& place.projection)
    [(OwnershipProjection.Root) -1]
    [(OwnershipProjection.Field parent _) parent.index]))

;; Call only after structural validation. Parent indices strictly decrease.
(define (ownership-descendant?
  [body : (& body OwnershipBody)]
  [child : i64]
  [ancestor : i64]) : bool
  (let
    [cursor : i64 child]
    (while (> cursor ancestor)
      (set! cursor (ownership-parent (& (array-ref body.places cursor)))))
    (= cursor ancestor)))

(define (ownership-overlap? [body : (& body OwnershipBody)] [a : i64] [b : i64]) : bool
  (or (ownership-descendant? body a b) (ownership-descendant? body b a)))

;; The parent steps from `place` to its root, or 0 for an index outside the
;; body. Call after the places are validated (parents strictly decrease).
(define (ownership-place-depth [body : (& body OwnershipBody)] [place : i64]) : i64
  (if (or (< place 0) (>= place (array-length body.places)))
    0
    (let
      [cursor : i64 place]
      [depth : i64 0]
      (while (>= cursor 0)
        (set! cursor (ownership-parent (& (array-ref body.places cursor))))
        (set! depth (+ depth 1)))
      depth)))

;; Combined work charge and operand validation for one instruction operation.
;; Returns 0 = ok, 1 = resource exhausted, 2 = unsupported, 3 = structural.
(define (ownership-operation-validate!
  [work : (&mut work i64)]
  [limit : i64]
  [body : (& body OwnershipBody)]
  [op : (& op OwnershipOperation)]) : i64
  (unless (ownership-charge! work limit 1) (return 1))
  (match op
    [(or (OwnershipOperation.Read place) (OwnershipOperation.Initialize place)
         (OwnershipOperation.Assign place)
         (OwnershipOperation.RequireEmpty place)
         (OwnershipOperation.Consume place)
         (OwnershipOperation.Invalidate place)
         (OwnershipOperation.KillLoans place))
      (if (ownership-place-id? body (& place))
        0
        3)]
    [(or (OwnershipOperation.BindFresh owner)
         (OwnershipOperation.BeginConstruction owner)
         (OwnershipOperation.BindComplete owner)
         (OwnershipOperation.Leave owner))
      (if (ownership-obligation-id? body (& owner))
        0
        3)]
    [(OwnershipOperation.CleanupFailure code)
      (if (>= code 0)
        0
        3)]
    [(OwnershipOperation.CleanupPlace place cleanup)
      (if (and
        (ownership-place-id? body (& place))
        (ownership-cleanup-id? body (& cleanup))
        (=
          (array-ref body.places place.index).type.index
          (array-ref body.cleanups cleanup.index).type.index))
        0
        3)]
    [(OwnershipOperation.BindMove source owner)
      (if (and
        (ownership-place-id? body (& source))
        (ownership-obligation-id? body (& owner))
        (=
          (array-ref body.places source.index).type.index
          (array-ref
            body.places
            (array-ref body.obligations owner.index).place.index).type.index)
        (!= source.index (array-ref body.obligations owner.index).place.index))
        0
        3)]
    [(OwnershipOperation.Cleanup owner cleanup)
      (if (and
        (ownership-obligation-id? body (& owner))
        (ownership-cleanup-id? body (& cleanup))
        (= (array-ref body.obligations owner.index).cleanup.index cleanup.index))
        0
        3)]
    [(OwnershipOperation.Copy source dest)
      (if (and
        (ownership-place-id? body (& source))
        (ownership-place-id? body (& dest))
        (=
          (array-ref body.places source.index).type.index
          (array-ref body.places dest.index).type.index)
        (array-ref body.types (array-ref body.places source.index).type.index).copy?)
        0
        3)]
    [(OwnershipOperation.Move source dest)
      (unless
        (and
          (ownership-charge!
            work
            limit
            (ownership-place-depth body source.index))
          (ownership-charge! work limit (ownership-place-depth body dest.index)))
        (return 1))
      (if (and
        (ownership-place-id? body (& source))
        (ownership-place-id? body (& dest))
        (=
          (array-ref body.places source.index).type.index
          (array-ref body.places dest.index).type.index)
        (not (ownership-overlap? body source.index dest.index)))
        0
        3)]
    [(OwnershipOperation.Borrow loan)
      (if (and
        (ownership-loan-id? body (& loan))
        (< (ownership-loan-parent (& (array-ref body.loans loan.index))) 0))
        0
        3)]
    [(OwnershipOperation.Reborrow loan)
      (if (and
        (ownership-loan-id? body (& loan))
        (>= (ownership-loan-parent (& (array-ref body.loans loan.index))) 0))
        0
        3)]
    [(or (OwnershipOperation.UseLoan loan) (OwnershipOperation.EndLoan loan))
      (if (ownership-loan-id? body (& loan))
        0
        3)]
    [(OwnershipOperation.MayUseLoan loan holder)
      (if (and
        (ownership-loan-id? body (& loan))
        (ownership-place-id? body (& holder))
        (ownership-root-place? body holder.index))
        0
        3)]
    [(OwnershipOperation.AccessThrough loan place access)
      (unless
        (ownership-charge! work limit (ownership-place-depth body place.index))
        (return 1))
      (if (and
        (ownership-loan-id? body (& loan))
        (ownership-place-id? body (& place))
        (ownership-loan-permits-access?
          (& (array-ref body.loans loan.index))
          access)
        (ownership-descendant?
          body
          place.index
          (array-ref body.loans loan.index).place.index))
        0
        3)]
    [(OwnershipOperation.Unsupported reason)
      (if (ownership-charge! work limit (string.string-length reason))
        2
        1)]))

(define (ownership-terminator-charge!
  [work : (&mut work i64)]
  [limit : i64]
  [term : (& term OwnershipTerminator)]) : bool
  (and
    (ownership-charge! work limit 1)
    (match term
      [(or (OwnershipTerminator.Return operands)
           (OwnershipTerminator.ReturnOwned operands))
        (ownership-charge! work limit (array-length operands.items))]
      [(OwnershipTerminator.Unsupported reason)
        (ownership-charge! work limit (string.string-length reason))]
      [(or (OwnershipTerminator.Goto _) (OwnershipTerminator.Branch _ _ _)
           (OwnershipTerminator.Abort))
        true])))

(define (ownership-terminator-valid?
  [body : (& body OwnershipBody)]
  [term : (& term OwnershipTerminator)]) : bool
  (match term
    [(OwnershipTerminator.Goto target) (ownership-block-id? body (& target))]
    [(OwnershipTerminator.Branch condition yes no)
      (and
        (ownership-place-id? body (& condition))
        (ownership-block-id? body (& yes))
        (ownership-block-id? body (& no))
        (match (&
          (array-ref
            body.types
            (array-ref body.places condition.index).type.index).kind)
          [(OwnershipTypeKind.Boolean) true]
          [_ false]))]
    [(or (OwnershipTerminator.Return operands)
         (OwnershipTerminator.ReturnOwned operands))
      (let
        [i : i64 0]
        [valid? : bool true]
        (while (and valid? (< i (array-length operands.items)))
          (set!
            valid?
            (ownership-place-id? body (& (array-ref operands.items i))))
          (set! i (+ i 1)))
        valid?)]
    [(OwnershipTerminator.Abort) true]
    [(OwnershipTerminator.Unsupported _) false]))

(define (ownership-product-charge!
  [work : (&mut work i64)]
  [limit : i64]
  [a : i64]
  [b : i64]) : bool
  (and
    (>= a 0)
    (>= b 0)
    (or (= b 0) (<= a (/ (- limit (deref work)) b)))
    (ownership-charge! work limit (* a b))))

(define ownership-ctz-debruijn-table : (Array i64 64)
  (array
    0
    1
    48
    2
    57
    49
    28
    3
    61
    58
    50
    42
    38
    29
    17
    4
    62
    55
    59
    36
    53
    51
    43
    22
    45
    39
    33
    30
    24
    18
    12
    5
    63
    47
    56
    27
    60
    41
    37
    16
    54
    35
    52
    21
    44
    32
    23
    11
    46
    26
    40
    15
    34
    20
    31
    10
    25
    14
    19
    9
    13
    8
    7
    6))

(defmacro (ownership-ctz64 [x : Expr]) : i64
  `(let
    [v : i64 ,x]
    [low : u64 (cast (bit-and v (- 0 v)) : u64)]
    [idx : i64 (cast (shr (* low (cast 285870213051386505 : u64)) 58) : i64)]
    (unsafe
      (ptr-read
        (ptr-offset
          (ptr-cast (__tl_array-data ownership-ctz-debruijn-table) : (Ptr i64))
          idx)))))

(define (ownership-loan-definition [op : (& op OwnershipOperation)]) : i64
  (match op
    [(or (OwnershipOperation.Borrow loan) (OwnershipOperation.Reborrow loan))
      loan.index]
    [_ -1]))

;; The loan solver's point and state dimensions, reserved before any loan
;; table is allocated: O(blocks), it reads no instruction. Both the full
;; `ownership-validate` and the `ownership-validate-limits` guard charge it.
(define (ownership-validate-loan-budget!
  [body : (& body OwnershipBody)]
  [limits : OwnershipLimits]
  [work : (&mut work i64)]) : OwnershipResult
  (let
    [loans : i64 (array-length body.loans)]
    [blocks : i64 (array-length body.blocks)]
    [points : i64 blocks]
    [cells : i64 0]
    [i : i64 0]
    [fallback : OwnershipSource
      (OwnershipSource
        (ownership-placeholder-path ownership-path-body-placeholder-id)
        1
        1
        (ownership-expansion-none))]
    (when (= loans 0) (return OwnershipResult.Ok))
    (while (< i blocks)
      (unless
        (and
          (ownership-charge! work limits.max-work 1)
          (ownership-charge!
            (&mut points)
            limits.max-nodes
            (array-length (array-ref body.blocks i).instructions)))
        (return
          (ownership-step-exhausted
            i
            -1
            fallback
            "ownership loan point budget exhausted")))
      (set! i (+ i 1)))
    (unless
      (and
        (ownership-product-charge!
          (&mut cells)
          limits.max-state-cells
          blocks
          (ownership-state-words (array-length body.places)))
        (ownership-product-charge!
          (&mut cells)
          limits.max-state-cells
          (array-length body.places)
          3)
        (ownership-product-charge!
          (&mut cells)
          limits.max-state-cells
          points
          loans)
        (ownership-product-charge!
          (&mut cells)
          limits.max-state-cells
          blocks
          loans)
        (ownership-product-charge! (&mut cells) limits.max-state-cells loans 3)
        (ownership-charge! (&mut cells) limits.max-state-cells blocks)
        (ownership-charge! (&mut cells) limits.max-state-cells 1)
        (ownership-charge! work limits.max-work cells))
      (return
        (ownership-exhausted
          -1
          fallback
          "ownership loan state budget exhausted")))
    OwnershipResult.Ok))

;; Called after the place forest is validated. Full definition identities are
;; checked before the single indexed census; a foreign ID never counts as a
;; definition of a local loan. All dimensions are reserved before allocation.
(define (ownership-validate-loans
  [body : (& body OwnershipBody)]
  [limits : OwnershipLimits]
  [work : (&mut work i64)]) : OwnershipResult
  (let
    [loans : i64 (array-length body.loans)]
    [blocks : i64 (array-length body.blocks)]
    [i : i64 0]
    [fallback : OwnershipSource
      (OwnershipSource
        (ownership-placeholder-path ownership-path-body-placeholder-id)
        1
        1
        (ownership-expansion-none))]
    (when (= loans 0) (return OwnershipResult.Ok))
    (match (ownership-validate-loan-budget! body limits work)
      [(OwnershipResult.Err error) (return (OwnershipResult.Err error))]
      [(OwnershipResult.Ok) unit])
    (set! i 0)
    (while (< i loans)
      (let
        [loan : (& body OwnershipLoan) (& (array-ref body.loans i))]
        (unless
          (ownership-source-charge! work limits.max-work (& loan.source))
          (return
            (ownership-exhausted
              i
              fallback
              "ownership loan validation work exhausted")))
        (unless
          (and
            (ownership-source-valid? (& loan.source))
            (ownership-place-id? body (& loan.place)))
          (return
            (ownership-malformed
              i
              loan.source
              "invalid loan place or provenance")))
        (match (& loan.origin)
          [(OwnershipLoanOrigin.Direct) unit]
          [(OwnershipLoanOrigin.Parent parent)
            (unless
              (and (ownership-loan-id? body (& parent)) (< parent.index i))
              (return
                (ownership-malformed
                  i
                  loan.source
                  "invalid reborrow parent or place")))
            (let
              [inside : i64
                (ownership-descendant-charged
                  body
                  loan.place.index
                  (array-ref body.loans parent.index).place.index
                  work
                  limits.max-work)]
              (when
                (< inside 0)
                (return
                  (ownership-exhausted
                    i
                    loan.source
                    "ownership loan validation work exhausted")))
              (unless
                (= inside 1)
                (return
                  (ownership-malformed
                    i
                    loan.source
                    "invalid reborrow parent or place"))))
            (when
              (and
                (ownership-loan-exclusive? loan)
                (not
                  (ownership-loan-exclusive?
                    (& (array-ref body.loans parent.index)))))
              (return
                (ownership-malformed
                  i
                  loan.source
                  "shared loan cannot grant exclusive authority")))])
        (set! i (+ i 1))))
    (let
      [definitions : (__tl_dyn-array bool) (__tl_make-array bool loans)]
      [b : i64 0]
      (while (< b blocks)
        (let
          [j : i64 0]
          (unless
            (ownership-charge! work limits.max-work 1)
            (return
              (ownership-step-exhausted
                b
                -1
                fallback
                "ownership loan definition work exhausted")))
          (while (< j (array-length (array-ref body.blocks b).instructions))
            (let
              [instr : (& body OwnershipInstruction)
                (& (array-ref (array-ref body.blocks b).instructions j))]
              [definition : i64 (ownership-loan-definition (& instr.operation))]
              (unless
                (ownership-charge! work limits.max-work 1)
                (return
                  (ownership-step-exhausted
                    b
                    j
                    instr.source
                    "ownership loan definition work exhausted")))
              (let
                [loan-def-status : i64
                  (match (& instr.operation)
                    [(OwnershipOperation.Borrow loan)
                      (if (and
                        (ownership-loan-id? body (& loan))
                        (<
                          (ownership-loan-parent
                            (& (array-ref body.loans loan.index)))
                          0))
                        1
                        2)]
                    [(OwnershipOperation.Reborrow loan)
                      (if (and
                        (ownership-loan-id? body (& loan))
                        (>=
                          (ownership-loan-parent
                            (& (array-ref body.loans loan.index)))
                          0))
                        1
                        2)]
                    [_ 0])]
                (when
                  (= loan-def-status 2)
                  (return
                    (ownership-step-malformed
                      b
                      j
                      instr.source
                      "invalid loan definition identity")))
                (when
                  (= loan-def-status 1)
                  (when
                    (array-ref definitions definition)
                    (return
                      (ownership-fail
                        OwnershipFailureKind.Structural
                        b
                        j
                        definition
                        instr.source
                        "loan has multiple static definitions")))
                  (set! (array-ref definitions definition) true)))
              (set! j (+ j 1))))
          (set! b (+ b 1))))
      (set! i 0)
      (while (< i loans)
        (unless
          (ownership-charge! work limits.max-work 1)
          (return
            (ownership-exhausted
              i
              fallback
              "ownership loan definition work exhausted")))
        (unless
          (array-ref definitions i)
          (return
            (ownership-fail
              OwnershipFailureKind.Structural
              -1
              -1
              i
              (array-ref body.loans i).source
              "loan needs one static definition")))
        (set! i (+ i 1))))
    OwnershipResult.Ok))

(define (ownership-header-failure
  [kind : OwnershipFailureKind]
  [message : String])
  (:cold) : OwnershipResult
  (let
    [fallback : OwnershipSource
      (OwnershipSource
        (ownership-placeholder-path ownership-path-body-placeholder-id)
        1
        1
        (ownership-expansion-none))]
    (ownership-failure kind -1 -1 -1 (& fallback) message)))

(define (ownership-validate-header-step!
  [body : (& body OwnershipBody)]
  [limits : OwnershipLimits]
  [work : (&mut work i64)]
  [state-cells : (&mut state-cells i64)]) : OwnershipResult
  (let
    [types : i64 (array-length body.types)]
    [locals : i64 (array-length body.locals)]
    [places : i64 (array-length body.places)]
    [loans : i64 (array-length body.loans)]
    [blocks : i64 (array-length body.blocks)]
    (when
      (or
        (<= limits.max-nodes 0)
        (<= limits.max-state-cells 0)
        (<= limits.max-work 0)
        (> types limits.max-nodes)
        (> locals limits.max-nodes)
        (> places limits.max-nodes)
        (> loans limits.max-nodes)
        (> blocks limits.max-nodes)
        (>
          (ownership-state-words places)
          (/
            limits.max-state-cells
            (if (> blocks 0)
              blocks
              1))))
      (return
        (ownership-header-failure
          OwnershipFailureKind.Resource
          "ownership graph exceeds limits")))
    (when
      (not
        (and
          (ownership-product-charge!
            state-cells
            limits.max-state-cells
            blocks
            (ownership-state-words places))
          (ownership-product-charge!
            state-cells
            limits.max-state-cells
            places
            3)))
      (return
        (ownership-header-failure
          OwnershipFailureKind.Resource
          "ownership place index exceeds limits")))
    (when
      (not
        (and
          (ownership-charge! work limits.max-work types)
          (ownership-charge! work limits.max-work locals)
          (ownership-charge! work limits.max-work places)
          (ownership-charge! work limits.max-work blocks)
          (ownership-charge!
            work
            limits.max-work
            (* blocks (ownership-state-words places)))))
      (return
        (ownership-header-failure
          OwnershipFailureKind.Resource
          "ownership graph initialization work exhausted")))
    (when
      (or
        (= body.id.owner (cast 0 : u64))
        (= body.id.generation (cast 0 : u64))
        (= body.id.revision (cast 0 : u64))
        (not (ownership-block-id? body (& body.entry))))
      (return
        (ownership-header-failure
          OwnershipFailureKind.Structural
          "invalid body or entry identity")))
    OwnershipResult.Ok))

;; The budget and identity guard that replaces full structural
;; `ownership-validate` for normalizer-built bodies unless `--verify-ir` is on:
;; every dimension the check walk and the loan solver allocate from is reserved
;; (O(1), plus O(blocks) when the body has loans), but no index is re-checked.
;; A body with cleanup metadata never reaches it (`ownership-check-validated`).
(define (ownership-validate-limits
  [body : (& body OwnershipBody)]
  [limits : OwnershipLimits]) : OwnershipResult
  (let
    [work : i64 0]
    [state-cells : i64 0]
    (match (ownership-validate-header-step!
      body
      limits
      (&mut work)
      (&mut state-cells))
      [(OwnershipResult.Err error) (return (OwnershipResult.Err error))]
      [(OwnershipResult.Ok) unit])
    (ownership-validate-loan-budget! body limits (&mut work))))

(define (ownership-validate
  [body : (& body OwnershipBody)]
  [limits : OwnershipLimits]) : OwnershipResult
  (let
    [fallback : OwnershipSource
      (OwnershipSource
        (ownership-placeholder-path ownership-path-body-placeholder-id)
        1
        1
        (ownership-expansion-none))]
    [types : i64 (array-length body.types)]
    [locals : i64 (array-length body.locals)]
    [places : i64 (array-length body.places)]
    [blocks : i64 (array-length body.blocks)]
    [work : i64 0]
    [state-cells : i64 0]
    [i : i64 0]
    (match (ownership-validate-header-step!
      body
      limits
      (&mut work)
      (&mut state-cells))
      [(OwnershipResult.Err error) (return (OwnershipResult.Err error))]
      [(OwnershipResult.Ok) unit])
    ;; Field types precede their product type, making recursion finite without
    ;; relying on the machine stack or trusting an AST pool's numeric ids.
    (while (< i types)
      (match (& (array-ref body.types i).kind)
        [(OwnershipTypeKind.Product fields)
          (let
            [j : i64 0]
            (when
              (> (array-length fields.items) limits.max-nodes)
              (return (ownership-exhausted -1 fallback "too many type fields")))
            (while (< j (array-length fields.items))
              (let
                [field : OwnershipTypeId (array-ref fields.items j)]
                (when
                  (not (ownership-charge! (&mut work) limits.max-work 1))
                  (return
                    (ownership-exhausted
                      -1
                      fallback
                      "ownership validation work exhausted")))
                (when
                  (or
                    (not (ownership-type-id? body (& field)))
                    (>= field.index i)
                    (and
                      (array-ref body.types i).copy?
                      (not (array-ref body.types field.index).copy?)))
                  (return
                    (ownership-malformed
                      -1
                      fallback
                      "invalid product type or Copy classification")))
                (set! j (+ j 1)))))]
        [(OwnershipTypeKind.Scalar) unit]
        [(OwnershipTypeKind.Boolean)
          (when
            (not (array-ref body.types i).copy?)
            (return (ownership-malformed -1 fallback "boolean must be Copy")))])
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i locals)
      (when
        (not
          (ownership-source-charge!
            (&mut work)
            limits.max-work
            (& (array-ref body.locals i).source)))
        (return
          (ownership-exhausted
            -1
            fallback
            "ownership provenance work exhausted")))
      (when
        (or
          (not (ownership-type-id? body (& (array-ref body.locals i).type)))
          (not (ownership-source-valid? (& (array-ref body.locals i).source))))
        (return
          (ownership-malformed -1 fallback "invalid local type or source")))
      (set! i (+ i 1)))
    (let
      [roots : (__tl_dyn-array i64) (__tl_make-array i64 locals)]
      [has-field? : bool false]
      (set! i 0)
      (while (< i places)
        (let
          [place : (& body OwnershipPlace) (& (array-ref body.places i))]
          (when
            (not
              (ownership-source-charge!
                (&mut work)
                limits.max-work
                (& place.source)))
            (return
              (ownership-exhausted
                i
                fallback
                "ownership provenance work exhausted")))
          (when
            (or
              (not (ownership-body-id-equal? (& body.id) (& place.local.body)))
              (not (ownership-index? place.local.index locals))
              (not (ownership-type-id? body (& place.type)))
              (not (ownership-source-valid? (& place.source))))
            (return
              (ownership-malformed
                i
                fallback
                "invalid place identity, type, or source")))
          (match (& place.projection)
            [(OwnershipProjection.Root)
              (when
                (not
                  (=
                    place.type.index
                    (array-ref body.locals place.local.index).type.index))
                (return
                  (ownership-malformed
                    i
                    place.source
                    "root type differs from local type")))
              (set!
                (array-ref roots place.local.index)
                (+ (array-ref roots place.local.index) 1))]
            [(OwnershipProjection.Field parent ordinal)
              (set! has-field? true)
              (when
                (or
                  (not (ownership-place-id? body (& parent)))
                  (>= parent.index i)
                  (not
                    (=
                      place.local.index
                      (array-ref body.places parent.index).local.index)))
                (return
                  (ownership-malformed
                    i
                    place.source
                    "invalid projection parent")))
              (match (&
                (array-ref
                  body.types
                  (array-ref body.places parent.index).type.index).kind)
                [(OwnershipTypeKind.Product fields)
                  (when
                    (or
                      (not
                        (ownership-index? ordinal (array-length fields.items)))
                      (not
                        (=
                          place.type.index
                          (array-ref fields.items ordinal).index)))
                    (return
                      (ownership-malformed
                        i
                        place.source
                        "invalid field ordinal or type")))]
                [_
                  (return
                    (ownership-malformed
                      i
                      place.source
                      "field projection of non-product"))])])
          (set! i (+ i 1))))
      ;; Cardinality plus valid, unique projections proves the place forest is
      ;; complete. Missing fields must not let a partial value appear initialized.
      (set! i 0)
      (while (< i locals)
        ;; Two roots of one local are an alias disguised as a place.
        (when
          (> (array-ref roots i) 1)
          (return
            (ownership-fail
              OwnershipFailureKind.Structural
              -1
              -1
              -1
              (array-ref body.locals i).source
              "duplicate place")))
        (when
          (not (= (array-ref roots i) 1))
          (return
            (ownership-fail
              OwnershipFailureKind.Structural
              -1
              -1
              -1
              (array-ref body.locals i).source
              "missing local root")))
        (set! i (+ i 1)))
      (if (and (not has-field?) (<= places (- limits.max-work work)))
        (set! work (+ work places))
        (let
          [children : (__tl_dyn-array i64) (__tl_make-array i64 places)]
          (set! i 0)
          (while (< i places)
            (match (& (array-ref body.places i).projection)
              [(OwnershipProjection.Root) unit]
              [(OwnershipProjection.Field parent _)
                (set!
                  (array-ref children parent.index)
                  (+ (array-ref children parent.index) 1))])
            (set! i (+ i 1)))
          (set! i 0)
          (while (< i places)
            (match (&
              (array-ref body.types (array-ref body.places i).type.index).kind)
              [(OwnershipTypeKind.Product fields)
                (when
                  (and
                    (!= (array-ref children i) 0)
                    (!= (array-ref children i) (array-length fields.items)))
                  (return
                    (ownership-fail
                      OwnershipFailureKind.Structural
                      -1
                      -1
                      i
                      (array-ref body.places i).source
                      "incomplete product place")))]
              [_ unit])
            (set! i (+ i 1)))
          (let
            [offsets : (__tl_dyn-array i64) (__tl_make-array i64 places)]
            [total : i64 0]
            (set! i 0)
            (while (< i places)
              (set! (array-ref offsets i) total)
              (set! total (+ total (array-ref children i)))
              (set! i (+ i 1)))
            (let
              [taken : (__tl_dyn-array bool) (__tl_make-array bool total)]
              (set! i 0)
              (while (< i places)
                (when
                  (not (ownership-charge! (&mut work) limits.max-work 1))
                  (return
                    (ownership-fail
                      OwnershipFailureKind.Resource
                      -1
                      -1
                      i
                      (array-ref body.places i).source
                      "ownership validation work exhausted")))
                (match (& (array-ref body.places i).projection)
                  [(OwnershipProjection.Field parent ordinal)
                    (let
                      [slot : i64 (+ (array-ref offsets parent.index) ordinal)]
                      (when
                        (array-ref taken slot)
                        (return
                          (ownership-fail
                            OwnershipFailureKind.Structural
                            -1
                            -1
                            i
                            (array-ref body.places i).source
                            "duplicate place")))
                      (set! (array-ref taken slot) true))]
                  [(OwnershipProjection.Root) unit])
                (set! i (+ i 1))))))))
    (match (ownership-validate-loans body limits (&mut work))
      [(OwnershipResult.Err error) (return (OwnershipResult.Err error))]
      [(OwnershipResult.Ok) unit])
    (match (ownership-cleanup-metadata
      body
      limits
      (&mut work)
      (&mut state-cells))
      [(OwnershipResult.Err error) (return (OwnershipResult.Err error))]
      [(OwnershipResult.Ok) unit])
    (set! i 0)
    (while (< i blocks)
      (let
        [block : (& body OwnershipBlock) (& (array-ref body.blocks i))]
        [j : i64 0]
        (when
          (not
            (ownership-source-charge!
              (&mut work)
              limits.max-work
              (& block.source)))
          (return
            (ownership-step-exhausted
              i
              -1
              fallback
              "ownership provenance work exhausted")))
        (when
          (> (array-length block.instructions) limits.max-nodes)
          (return
            (ownership-step-exhausted
              i
              -1
              block.source
              "too many block instructions")))
        (when
          (not (ownership-source-valid? (& block.source)))
          (return
            (ownership-step-malformed i -1 block.source "invalid block source")))
        (while (< j (array-length block.instructions))
          (let
            [instr : (& body OwnershipInstruction)
              (& (array-ref block.instructions j))]
            [path : i64 instr.source.path.bytes]
            ;; `ownership-source-charge!`
            [units : i64
              (+ 1 (+ path (ownership-expansion-bytes instr.source.expansion)))]
            (when
              (> units (- limits.max-work work))
              (return
                (ownership-step-exhausted
                  i
                  j
                  fallback
                  "ownership provenance work exhausted")))
            (set! work (+ work units))
            (let
              [op-status : i64
                (ownership-operation-validate!
                  (&mut work)
                  limits.max-work
                  body
                  (& instr.operation))]
              (when
                (!= op-status 0)
                (cond
                  [(= op-status 1)
                    (return
                      (ownership-step-exhausted
                        i
                        j
                        instr.source
                        "ownership validation work exhausted"))]
                  [(= op-status 2)
                    (match (& instr.operation)
                      [(OwnershipOperation.Unsupported reason)
                        (return
                          (ownership-fail
                            OwnershipFailureKind.Unsupported
                            i
                            j
                            -1
                            instr.source
                            (string.copy reason)))]
                      [_ unit])]
                  [else
                    (return
                      (ownership-step-malformed
                        i
                        j
                        instr.source
                        "invalid operation operands"))])))
            (when
              (or
                (<= path 0)
                (<= instr.source.line 0)
                (<= instr.source.column 0))
              (return
                (ownership-step-malformed
                  i
                  j
                  instr.source
                  "invalid operation operands")))
            (set! j (+ j 1))))
        (when
          (not
            (ownership-terminator-charge!
              (&mut work)
              limits.max-work
              (& block.terminator)))
          (return
            (ownership-step-exhausted
              i
              j
              block.source
              "ownership terminator work exhausted")))
        (match (& block.terminator)
          [(OwnershipTerminator.Unsupported reason)
            (return
              (ownership-fail
                OwnershipFailureKind.Unsupported
                i
                j
                -1
                block.source
                (string.copy reason)))]
          [(OwnershipTerminator.Return operands)
            (when
              (> (array-length operands.items) limits.max-nodes)
              (return
                (ownership-step-exhausted
                  i
                  j
                  block.source
                  "too many return operands")))]
          [_ unit])
        (when
          (not (ownership-terminator-valid? body (& block.terminator)))
          (return
            (ownership-step-malformed
              i
              j
              block.source
              "invalid terminator operands")))
        (set! i (+ i 1))))
    OwnershipResult.Ok))

;; Each place carries the union of possible leaf states: 1 = uninitialized,
;; 2 = initialized, 3 = either. Reachability is separate; 0 is never a reachable
;; cell. Parent states are the union of immediate child states. Joins are OR.
(define (ownership-state-join [a : i64] [b : i64]) : i64
  (bit-or a b))

(define (ownership-loan-state-join [a : i64] [b : i64]) : i64
  (bit-or a b))

;; Place states are packed four bits each, sixteen to an i64 word: a state row
;; is `ownership-state-words` words, and a block's input row starts at
;; `block * words`. Rows are copied and joined (OR) a word at a time, so a
;; block visit costs its words, not its places.
(define (ownership-state-words [places : i64]) : i64
  (/ (+ places 15) 16))

(define (ownership-state-get
  [cells : (& cells (__tl_dyn-array i64))]
  [base : i64]
  [place : i64]) : i64
  (bit-and
    (shr (array-ref cells (+ base (/ place 16))) (* 4 (bit-and place 15)))
    15))

(define (ownership-state-put!
  [cells : (&mut cells (__tl_dyn-array i64))]
  [base : i64]
  [place : i64]
  [value : i64]) : unit
  (let
    [cell : i64 (+ base (/ place 16))]
    [shift : i64 (* 4 (bit-and place 15))]
    (set!
      (array-ref cells cell)
      (bit-or
        (bit-and (array-ref cells cell) (bit-not (shl 15 shift)))
        (shl (bit-and value 15) shift)))))

;; A packed row of `places` states, each `value`.
(define (ownership-state-row [places : i64] [value : i64]) : (__tl_dyn-array
    i64)
  (let
    [row : (__tl_dyn-array i64)
      (__tl_make-array i64 (ownership-state-words places))]
    [i : i64 0]
    (while (< i (array-length row))
      (set! (array-ref row i) 0)
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i places)
      (ownership-state-put! (&mut row) 0 i value)
      (set! i (+ i 1)))
    row))

(define (ownership-state-readable? [state : i64]) : bool
  (= state 2))

(defstruct OwnershipLoanLiveness
  (offsets (__tl_dyn-array i64))
  ;; Words per row: one bit per loan, 64 loans to a word.
  (stride i64)
  ;; One row before each instruction and one before each terminator.
  (live (__tl_dyn-array i64))
  ;; Per local, its row of `local-loans`, the loans whose place lies in it, or
  ;; -1 for none. Places overlap only within one local (validation keeps each
  ;; field in its parent's local), so an access is checked against its own
  ;; local's loans only (`ownership-loan-conflict`). Without the table, every
  ;; loan is a candidate.
  (local-rows (__tl_dyn-array i64))
  (local-loans (__tl_dyn-array i64)))

;; Loan sets are bit rows, 64 loans to an i64 word, so a liveness row is
;; joined and copied a word at a time.
;; Loan state planes: four joined state planes and the exclusive plane.
(define ownership-loan-plane-count : i64
  5)

(define (ownership-loan-words [loans : i64]) : i64
  (/ (+ loans 63) 64))

(define (ownership-loan-bit?
  [cells : (& cells (__tl_dyn-array i64))]
  [base : i64]
  [loan : i64]) : bool
  (!=
    (bit-and (shr (array-ref cells (+ base (/ loan 64))) (bit-and loan 63)) 1)
    0))

(define (ownership-loan-bit-set!
  [cells : (&mut cells (__tl_dyn-array i64))]
  [base : i64]
  [loan : i64]
  [on? : bool]) : unit
  (let
    [cell : i64 (+ base (/ loan 64))]
    [mask : i64 (shl 1 (bit-and loan 63))]
    (set!
      (array-ref cells cell)
      (if on?
        (bit-or (array-ref cells cell) mask)
        (bit-and (array-ref cells cell) (bit-not mask))))))

;; The forward walk keeps loan states as bit planes of W =
;; `ownership-loan-words` words each: plane 0 holds state bit 1 (not issued on
;; some path) of every loan, plane 1 bit 2 (active), plane 2 bit 4 (ended),
;; plane 3 bit 8 (active but killed, `KillLoans`), and plane 4 marks the
;; exclusive loans. A block's input row is planes 0-3, so a join, copy or
;; expiry costs words, not loans.
(define (ownership-loan-code
  [state : (& state (__tl_dyn-array i64))]
  [loan : i64]) : i64
  (let
    [words : i64 (/ (array-length state) ownership-loan-plane-count)]
    [cell : i64 (/ loan 64)]
    [shift : i64 (bit-and loan 63)]
    (bit-or
      (bit-or
        (bit-and (shr (array-ref state cell) shift) 1)
        (shl (bit-and (shr (array-ref state (+ words cell)) shift) 1) 1))
      (bit-or
        (shl (bit-and (shr (array-ref state (+ (* 2 words) cell)) shift) 1) 2)
        (shl (bit-and (shr (array-ref state (+ (* 3 words) cell)) shift) 1) 3)))))

(define (ownership-loan-code-set!
  [state : (&mut state (__tl_dyn-array i64))]
  [loan : i64]
  [code : i64]) : unit
  (let
    [words : i64 (/ (array-length state) ownership-loan-plane-count)]
    [plane : i64 0]
    (while (< plane 4)
      (ownership-loan-bit-set!
        state
        (* plane words)
        loan
        (!= (bit-and code (shl 1 plane)) 0))
      (set! plane (+ plane 1)))))

;; Planes for one state code per loan (1..15), with the exclusive loans of
;; `body` marked; `ownership-loan-codes!` reads them back.
(define (ownership-loan-planes
  [body : (& body OwnershipBody)]
  [codes : (& codes (__tl_dyn-array i64))]) : (__tl_dyn-array i64)
  (let
    [count : i64 (array-length codes)]
    [words : i64 (ownership-loan-words count)]
    [planes : (__tl_dyn-array i64)
      (__tl_make-array i64 (* ownership-loan-plane-count words))]
    [i : i64 0]
    (ownership-i64-fill! (&mut planes) 0)
    (while (< i count)
      (ownership-loan-code-set! (&mut planes) i (array-ref codes i))
      (when
        (and
          (< i (array-length body.loans))
          (ownership-loan-exclusive? (& (array-ref body.loans i))))
        (ownership-loan-bit-set! (&mut planes) (* 4 words) i true))
      (set! i (+ i 1)))
    planes))

(define (ownership-loan-codes!
  [planes : (& planes (__tl_dyn-array i64))]
  [codes : (&mut codes (__tl_dyn-array i64))]) : unit
  (let
    [i : i64 0]
    (while (< i (array-length codes))
      (set! (array-ref codes i) (ownership-loan-code planes i))
      (set! i (+ i 1)))))

;; Whether `loan` is demanded at liveness row `point`.
(define (ownership-loan-live?
  [liveness : (& liveness OwnershipLoanLiveness)]
  [point : i64]
  [loan : i64]) : bool
  (ownership-loan-bit? (& liveness.live) (* point liveness.stride) loan))

;; A one-row liveness demanding the loans whose `demands` entry is true (row 0),
;; for applying a transfer or an expiry directly.
(define (ownership-loan-liveness-row [demands : (__tl_dyn-array bool)]) : OwnershipLoanLiveness
  (let
    [stride : i64 (ownership-loan-words (array-length demands))]
    [row : (__tl_dyn-array i64) (__tl_make-array i64 stride)]
    [i : i64 0]
    (while (< i stride)
      (set! (array-ref row i) 0)
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i (array-length demands))
      (when (array-ref demands i) (ownership-loan-bit-set! (&mut row) 0 i true))
      (set! i (+ i 1)))
    (OwnershipLoanLiveness
      (__tl_make-array i64 0)
      stride
      row
      (__tl_make-array i64 0)
      (__tl_make-array i64 0))))

(defenum OwnershipLoanLivenessResult
  (Ok OwnershipLoanLiveness)
  (Err OwnershipFailure))

(define (ownership-loan-used [op : (& op OwnershipOperation)]) : i64
  (match op
    [(or (OwnershipOperation.UseLoan loan)
         (OwnershipOperation.MayUseLoan loan _)
         (OwnershipOperation.EndLoan loan)
         (OwnershipOperation.AccessThrough loan _ _))
      loan.index]
    [_ -1]))

(define (ownership-live-use!
  [body : (& body OwnershipBody)]
  [state : (&mut state (__tl_dyn-array i64))]
  [loan : i64]) : unit
  (let
    [cursor : i64 loan]
    (while (>= cursor 0)
      (begin
        (ownership-loan-bit-set! state 0 cursor true)
        (set! cursor (ownership-loan-parent (& (array-ref body.loans cursor))))))))

(define (ownership-live-join-row!
  [cells : (&mut cells (__tl_dyn-array i64))]
  [state : (& state (__tl_dyn-array i64))]
  [row : i64]) : bool
  (let
    [n : i64 (array-length state)]
    [changed : bool false]
    (when
      (and (> n 0) (>= row 0) (<= (+ row n) (array-length cells)))
      (let
        [cptr : (MutPtr i64)
          (unsafe
            (ptr-offset
              (ptr-cast (__tl_array-data (deref cells)) : (MutPtr i64))
              row))]
        [sptr : (Ptr i64)
          (unsafe
            (ptr-cast (__tl_array-data (deref state)) : (Ptr i64)))]
        [i : i64 0]
        (while (< i n)
          (let
            [prior : i64
              (unsafe
                (ptr-read (ptr-offset cptr i)))]
            [joined : i64
              (bit-or
                prior
                (unsafe
                  (ptr-read (ptr-offset sptr i))))]
            (when
              (!= joined prior)
              (unsafe
                (ptr-write! (ptr-offset cptr i) joined))
              (set! changed true)))
          (set! i (+ i 1)))))
    changed))

(define (ownership-successor [term : (& term OwnershipTerminator)] [edge : i64]) : i64
  (match term
    [(OwnershipTerminator.Goto target)
      (if (= edge 0)
        target.index
        -1)]
    [(OwnershipTerminator.Branch _ yes no)
      (if (= edge 0)
        yes.index
        no.index)]
    [(or (OwnershipTerminator.Return _) (OwnershipTerminator.ReturnOwned _)
         (OwnershipTerminator.Abort) (OwnershipTerminator.Unsupported _))
      -1]))

;; Whether place `index` is a root place: a local's whole storage.
(define (ownership-root-place? [body : (& body OwnershipBody)] [index : i64]) : bool
  (and
    (ownership-index? index (array-length body.places))
    (match (& (array-ref body.places index).projection)
      [(OwnershipProjection.Root) true]
      [(OwnershipProjection.Field _ _) false])))

;; The root of place `index`: the place of its local's whole storage.
(define (ownership-place-root [body : (& body OwnershipBody)] [index : i64]) : i64
  (let
    [current : i64 index]
    [walking : bool true]
    (while walking
      (match (& (array-ref body.places current).projection)
        [(OwnershipProjection.Root) (set! walking false)]
        [(OwnershipProjection.Field parent _) (set! current parent.index)]))
    current))

;; Bottom-up SCCs via iterative Tarjan's algorithm (empty when `has-backedge?`
;; is false, since blocks `blocks-1 .. 0` are already reverse-topological).
(defstruct OwnershipScc
  (cyclic (__tl_dyn-array bool))
  (order (__tl_dyn-array i64))
  (span (__tl_dyn-array i64))
  (ok? bool))

(define (ownership-scc
  [blocks : i64]
  [successors : (& successors (__tl_dyn-array i64))]
  [has-backedge? : bool]
  [work : (&mut work i64)]
  [limit : i64]) : OwnershipScc
  (let
    [ok? : bool
      (ownership-charge!
        work
        limit
        (if has-backedge?
          (* 8 blocks)
          blocks))]
    (when
      (or (not has-backedge?) (not ok?))
      (return
        (OwnershipScc
          (__tl_make-array bool 0)
          (__tl_make-array i64 0)
          (__tl_make-array i64 0)
          ok?))))
  (let
    [cyclic : (__tl_dyn-array bool) (__tl_make-array bool blocks)]
    [scc-order : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
    [scc-span : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
    [on-stack : (__tl_dyn-array bool) (__tl_make-array bool blocks)]
    ;; 1-based discovery order (0 = unvisited).
    [order : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
    [low : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
    [stack : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
    [frames : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
    [edges : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
    [top : i64 0]
    [depth : i64 0]
    [counter : i64 1]
    [scc-pos : i64 0]
    [root : i64 0]
    (while (< root blocks)
      (when
        (= (array-ref order root) 0)
        (set! (array-ref frames 0) root)
        (set! (array-ref edges 0) -1)
        (set! depth 1)
        (while (> depth 0)
          (let
            [v : i64 (array-ref frames (- depth 1))]
            [edge : i64 (array-ref edges (- depth 1))]
            (cond
              [(< edge 0)
                (set! (array-ref order v) counter)
                (set! (array-ref low v) counter)
                (set! counter (+ counter 1))
                (set! (array-ref stack top) v)
                (set! top (+ top 1))
                (set! (array-ref on-stack v) true)
                (set! (array-ref edges (- depth 1)) 0)]
              [(< edge 2)
                (let
                  [w : i64 (array-ref successors (+ (* 2 v) edge))]
                  (set! (array-ref edges (- depth 1)) (+ edge 1))
                  (when (= w v) (set! (array-ref cyclic v) true))
                  (when
                    (>= w 0)
                    (if (= (array-ref order w) 0)
                      (begin
                        (set! (array-ref frames depth) w)
                        (set! (array-ref edges depth) -1)
                        (set! depth (+ depth 1)))
                      (when
                        (and
                          (array-ref on-stack w)
                          (< (array-ref order w) (array-ref low v)))
                        (set! (array-ref low v) (array-ref order w))))))]
              [else
                (set! depth (- depth 1))
                (when
                  (and
                    (> depth 0)
                    (<
                      (array-ref low v)
                      (array-ref low (array-ref frames (- depth 1)))))
                  (set!
                    (array-ref low (array-ref frames (- depth 1)))
                    (array-ref low v)))
                (when
                  (= (array-ref low v) (array-ref order v))
                  (let
                    [base : i64 (- top 1)]
                    (while (!= (array-ref stack base) v)
                      (set! base (- base 1)))
                    (let
                      [count : i64 (- top base)]
                      [many? : bool (> count 1)]
                      (set! (array-ref scc-span scc-pos) count)
                      (while (> top base)
                        (set! top (- top 1))
                        (let
                          [u : i64 (array-ref stack top)]
                          (set! (array-ref on-stack u) false)
                          (when many? (set! (array-ref cyclic u) true))
                          (set! (array-ref scc-order scc-pos) u)
                          (set! scc-pos (+ scc-pos 1)))))))]))))
      (set! root (+ root 1)))
    (OwnershipScc cyclic scc-order scc-span true)))

;; Holder-keyed demands of a body's MayUseLoan operations, for
;; `ownership-loan-liveness`. A pair is a (holder, loan) demand; a MayUseLoan
;; of any other holder stays a plain demand of its loan, which ends at the
;; loan's definition. A holder gets pairs when a Copy or Move overwrites it
;; whole somewhere, or it is a reborrow temporary, since that can end one. For a loan issued again on a
;; cycle (`reissued`) every holder gets pairs: a reference may still hold the
;; earlier issue there, so the definition ends none of them, and each ends
;; only where its holder is overwritten whole.
;; Link and point-index tables store 1-based indices (0 = none), so zeroed
;; allocation needs no fill; `point-source` and `point-run` are valid only
;; where `point-kill > 0` and use -1 for none.
(defstruct OwnershipLoanDemands
  (pairs i64)
  (pair-holder (__tl_dyn-array i64))
  (pair-loan (__tl_dyn-array i64))
  (pair-parent (__tl_dyn-array i64))
  (point-pair (__tl_dyn-array i64))
  (point-kill (__tl_dyn-array i64))
  (point-source (__tl_dyn-array i64))
  (point-run (__tl_dyn-array i64))
  (holder-first (__tl_dyn-array i64))
  (holder-next (__tl_dyn-array i64))
  (loan-first (__tl_dyn-array i64))
  (loan-next (__tl_dyn-array i64))
  (reissued (__tl_dyn-array bool))
  ;; Per-block flags: bit 0=MayUseLoan, 1=lending Assign, 2=loan op, 3=active kill, 4=write.
  (block-flags (__tl_dyn-array i64))
  (active-mask i64)
  (has-reborrow? bool))

(defenum OwnershipLoanDemandsResult
  (Ok OwnershipLoanDemands)
  (Err OwnershipFailure))

(define (ownership-liveness-exhausted
  [body : (& body OwnershipBody)]
  [block : i64]
  [instruction : i64])
  (:cold) : OwnershipFailure
  (let
    [source : OwnershipSource
      (if (ownership-index? block (array-length body.blocks))
        (ownership-source-copy (& (array-ref body.blocks block).source))
        (OwnershipSource (ownership-path-none) 0 0 (ownership-expansion-none)))]
    (OwnershipFailure
      OwnershipFailureKind.Resource
      block
      instruction
      -1
      -1
      -1
      source
      "ownership loan liveness work exhausted")))

(define (ownership-i64-fill!
  [cells : (&mut cells (__tl_dyn-array i64))]
  [value : i64]) : unit
  (let
    [n : i64 (array-length cells)]
    (when
      (> n 0)
      (unsafe
        (let
          [p : (MutPtr i64)
            (ptr-cast (__tl_array-data (deref cells)) : (MutPtr i64))]
          [i : i64 0]
          (while (< i n)
            (ptr-write! (ptr-offset p i) value)
            (set! i (+ i 1))))))))

;; The lender run of a reborrow temporary's Assign at `at` (of root
;; `temporary`): the first instruction of the MayUseLoan run that reads the
;; reference the temporary is made through, or -1, or -2 when work runs out.
;; The normalizer emits a reborrow `&mut (deref r)` as r's MayUseLoan run (one
;; per loan r's current value may hold, as before a transfer), a Read of r, the
;; issues of the reborrow (Borrow, Reborrow, UseLoan, at least one issue), then
;; the Assign of its result. Any other shape has no lender run.
(define (ownership-reborrow-run
  [body : (& body OwnershipBody)]
  [instructions : (& body (__tl_dyn-array OwnershipInstruction))]
  [at : i64]
  [temporary : i64]
  [work : (&mut work i64)]
  [limit : i64]) : i64
  (let
    [k : i64 at]
    [issues : i64 0]
    [scanning : bool true]
    (while (and scanning (> k 0))
      (unless (ownership-charge! work limit 1) (return -2))
      (match (& (array-ref instructions (- k 1)).operation)
        [(or (OwnershipOperation.Borrow _) (OwnershipOperation.Reborrow _))
          (set! issues (+ issues 1))
          (set! k (- k 1))]
        [(OwnershipOperation.UseLoan _) (set! k (- k 1))]
        [_ (set! scanning false)]))
    (when (or (= issues 0) (= k 0)) (return -1))
    (match (& (array-ref instructions (- k 1)).operation)
      [(OwnershipOperation.Read read)
        (let
          [lender : i64 (ownership-place-root body read.index)]
          [first : i64 (- k 1)]
          [reads-lender? : bool false]
          (unless
            (ownership-charge!
              work
              limit
              (+ 1 (ownership-place-depth body read.index)))
            (return -2))
          (when (= lender temporary) (return -1))
          (while (and
            (> first 0)
            (match (& (array-ref instructions (- first 1)).operation)
              [(OwnershipOperation.MayUseLoan _ _) true]
              [_ false]))
            (unless (ownership-charge! work limit 1) (return -2))
            (set! first (- first 1))
            (match (& (array-ref instructions first).operation)
              [(OwnershipOperation.MayUseLoan _ via)
                (when (= via.index lender) (set! reads-lender? true))]
              [_ unit]))
          (if reads-lender?
            first
            -1))]
      [_ -1])))

;; Whether the issues between the lender's Read and the Assign at `at` are the
;; reborrow's own, given the pairs: each Reborrow there is held by the
;; temporary, and each UseLoan there names a loan issued there before it.
;; Another expression's reborrow interleaved with this one (a store's
;; destination evaluated between its source's Read and the source's issues)
;; fails this, and the temporary keeps plain demands. 1, 0, or -2 when work
;; runs out.
(define (ownership-reborrow-window
  [body : (& body OwnershipBody)]
  [instructions : (& body (__tl_dyn-array OwnershipInstruction))]
  [run : i64]
  [at : i64]
  [temporary : i64]
  [pair-holder : (& pair-holder (__tl_dyn-array i64))]
  [loan-first : (& loan-first (__tl_dyn-array i64))]
  [loan-next : (& loan-next (__tl_dyn-array i64))]
  [work : (&mut work i64)]
  [limit : i64]) : i64
  (let
    [read : i64 run]
    (while (match (& (array-ref instructions read).operation)
      [(OwnershipOperation.MayUseLoan _ _) true]
      [_ false])
      (unless (ownership-charge! work limit 1) (return -2))
      (set! read (+ read 1)))
    (let
      [k : i64 (+ read 1)]
      (while (< k at)
        (unless (ownership-charge! work limit 1) (return -2))
        (match (& (array-ref instructions k).operation)
          [(OwnershipOperation.Reborrow issue)
            (let
              [p1 : i64 (array-ref (deref loan-first) issue.index)]
              [held? : bool false]
              (while (and (not held?) (> p1 0))
                (unless (ownership-charge! work limit 1) (return -2))
                (when
                  (= (array-ref (deref pair-holder) (- p1 1)) temporary)
                  (set! held? true))
                (set! p1 (array-ref (deref loan-next) (- p1 1))))
              (unless held? (return 0)))]
          [(OwnershipOperation.UseLoan used)
            (let
              [i : i64 (+ read 1)]
              [issued? : bool false]
              (while (and (not issued?) (< i k))
                (unless (ownership-charge! work limit 1) (return -2))
                (match (& (array-ref instructions i).operation)
                  [(or (OwnershipOperation.Borrow issue)
                       (OwnershipOperation.Reborrow issue))
                    (when (= issue.index used.index) (set! issued? true))]
                  [_ unit])
                (set! i (+ i 1)))
              (unless issued? (return 0)))]
          [_ unit])
        (set! k (+ k 1))))
    1))

;; A reborrow temporary whose window is not its own keeps plain demands: its
;; ancestor pairs then end at its Assign like the rest. Only blocks with bit 1
;; set in `block-flags` hold a lender run. -1, or the block where work ran out
;; (with its instruction in `at`).
(define (ownership-reborrow-windows!
  [body : (& body OwnershipBody)]
  [offsets : (& offsets (__tl_dyn-array i64))]
  [block-flags : (& block-flags (__tl_dyn-array i64))]
  [point-kill : (& point-kill (__tl_dyn-array i64))]
  [point-source : (& point-source (__tl_dyn-array i64))]
  [point-run : (&mut point-run (__tl_dyn-array i64))]
  [pair-holder : (& pair-holder (__tl_dyn-array i64))]
  [loan-first : (& loan-first (__tl_dyn-array i64))]
  [loan-next : (& loan-next (__tl_dyn-array i64))]
  [at : (&mut at i64)]
  [work : (&mut work i64)]
  [limit : i64]) : i64
  (let
    [b : i64 0]
    (while (< b (array-length body.blocks))
      (when
        (!= (bit-and (array-ref block-flags b) 2) 0)
        (let
          [instructions : (& body (__tl_dyn-array OwnershipInstruction))
            (& (array-ref body.blocks b).instructions)]
          [j : i64 0]
          (while (< j (array-length instructions))
            (let
              [point : i64 (+ (array-ref offsets b) j)]
              [kill1 : i64 (array-ref point-kill point)]
              (when
                (> kill1 0)
                (let
                  [run : i64 (array-ref point-run point)]
                  (when
                    (and (>= run 0) (< (array-ref point-source point) 0))
                    (let
                      [verdict : i64
                        (ownership-reborrow-window
                          body
                          instructions
                          run
                          j
                          (- kill1 1)
                          pair-holder
                          loan-first
                          loan-next
                          work
                          limit)]
                      (when (= verdict -2) (set! (deref at) j) (return b))
                      (when (= verdict 0) (set! (array-ref point-run point) -1)))))))
            (set! j (+ j 1)))))
      (set! b (+ b 1)))
    -1))

(define (ownership-demands-err
  [body : (& body OwnershipBody)]
  [block : i64]
  [instruction : i64])
  (:cold) : OwnershipLoanDemandsResult
  (OwnershipLoanDemandsResult.Err
    (ownership-liveness-exhausted body block instruction)))

(define (ownership-pick [ok? : bool] [a : i64] [b : i64]) : i64
  (if ok?
    a
    b))

(define (ownership-loan-demands
  [body : (& body OwnershipBody)]
  [offsets : (& offsets (__tl_dyn-array i64))]
  [cyclic : (& cyclic (__tl_dyn-array bool))]
  [points : i64]
  [work : (&mut work i64)]
  [limit : i64]) : OwnershipLoanDemandsResult
  (let
    [places : i64 (array-length body.places)]
    [loans : i64 (array-length body.loans)]
    [blocks : i64 (array-length body.blocks)]
    [has-cyclic? : bool (> (array-length cyclic) 0)]
    [has-reborrow? : bool
      (let
        [k : i64 0]
        [r : bool false]
        (while (and (not r) (< k loans))
          (when
            (>= (ownership-loan-parent (& (array-ref body.loans k))) 0)
            (set! r true))
          (set! k (+ k 1)))
        r)]
    [holder-local : (__tl_dyn-array bool)
      (__tl_make-array bool (array-length body.locals))]
    [ancestors : (__tl_dyn-array i64)
      (__tl_make-array i64 (ownership-pick has-reborrow? places 0))]
    [reissued : (__tl_dyn-array bool) (__tl_make-array bool loans)]
    [block-flags : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
    [candidates : i64 0]
    [any-reissued? : bool false]
    [b : i64 0]
    [j : i64 0]
    (unless
      (ownership-charge!
        work
        limit
        (+ (* 3 places) (* 2 loans) (* 2 points) blocks))
      (return (ownership-demands-err body 0 0)))
    ;; Pass 1: discover MayUseLoan holders, loan ops, reissued defs, and write blocks.
    (while (< b blocks)
      (let
        [instructions : (& body (__tl_dyn-array OwnershipInstruction))
          (& (array-ref body.blocks b).instructions)]
        [n : i64 (array-length instructions)]
        [bflags : i64 0]
        [cyclic-b? : bool (and has-cyclic? (array-ref cyclic b))]
        (unless
          (ownership-charge! work limit n)
          (return (ownership-demands-err body b 0)))
        (set! j 0)
        (while (< j n)
          (match (& (array-ref instructions j).operation)
            [(OwnershipOperation.MayUseLoan loan holder)
              (set! bflags (bit-or bflags 5))
              (set! candidates (+ candidates 1))
              (set!
                (array-ref
                  holder-local
                  (array-ref body.places holder.index).local.index)
                true)
              (let
                [cursor : i64
                  (if has-reborrow?
                    (ownership-loan-parent
                      (& (array-ref body.loans loan.index)))
                    -1)]
                (while (>= cursor 0)
                  (unless
                    (ownership-charge! work limit 1)
                    (return (ownership-demands-err body b j)))
                  (set!
                    (array-ref ancestors holder.index)
                    (+ (array-ref ancestors holder.index) 1))
                  (set!
                    cursor
                    (ownership-loan-parent (& (array-ref body.loans cursor))))))]
            [(or (OwnershipOperation.Borrow issue)
                 (OwnershipOperation.Reborrow issue))
              (set! bflags (bit-or bflags 4))
              (when
                cyclic-b?
                (set! (array-ref reissued issue.index) true)
                (set! any-reissued? true))]
            [(or (OwnershipOperation.UseLoan _) (OwnershipOperation.EndLoan _)
                 (OwnershipOperation.AccessThrough _ _ (OwnershipAccess.Read)))
              (set! bflags (bit-or bflags 4))]
            [(OwnershipOperation.AccessThrough _ _ (OwnershipAccess.Write))
              (set! bflags (bit-or bflags 20))]
            [(or (OwnershipOperation.Copy _ _) (OwnershipOperation.Move _ _)
                 (OwnershipOperation.Assign _)
                 (OwnershipOperation.Initialize _))
              (set! bflags (bit-or bflags 16))]
            [_ unit])
          (set! j (+ j 1)))
        (set! (array-ref block-flags b) bflags)
        (set! b (+ b 1))))
    (let
      [has-cands? : bool (> candidates 0)]
      [d-places : i64 (ownership-pick has-cands? places 0)]
      [d-points : i64 (ownership-pick has-cands? points 0)]
      [killable : (__tl_dyn-array bool) (__tl_make-array bool d-places)]
      [lent : (__tl_dyn-array bool) (__tl_make-array bool d-places)]
      [assigns : (__tl_dyn-array i64) (__tl_make-array i64 d-places)]
      [assign-point : (__tl_dyn-array i64) (__tl_make-array i64 d-places)]
      [assign-run : (__tl_dyn-array i64) (__tl_make-array i64 d-places)]
      [kill-block : (__tl_dyn-array i64) (__tl_make-array i64 d-places)]
      [tainted : (__tl_dyn-array bool) (__tl_make-array bool d-places)]
      [point-kill : (__tl_dyn-array i64) (__tl_make-array i64 d-points)]
      [point-source : (__tl_dyn-array i64) (__tl_make-array i64 d-points)]
      [point-run : (__tl_dyn-array i64) (__tl_make-array i64 d-points)]
      [pairs : i64 0]
      [any-lending? : bool false]
      [any-killable? : bool false]
      [multi-kill-holder? : bool false]
      (when
        has-cands?
        (unless
          (ownership-charge! work limit (+ (* 3 places) (* 2 points)))
          (return (ownership-demands-err body 0 0)))
        (set! j 0)
        (while (< j loans)
          (let
            [p : i64 (array-ref body.loans j).place.index]
            (when
              (and
                (ownership-loan-exclusive? (& (array-ref body.loans j)))
                (array-ref holder-local (array-ref body.places p).local.index))
              (unless
                (ownership-charge! work limit (ownership-place-depth body p))
                (return (ownership-demands-err body 0 0)))
              (set! (array-ref tainted (ownership-place-root body p)) true)))
          (set! j (+ j 1)))
        (set! j 0)
        (while (< j (array-length body.obligations))
          (let
            [p : i64 (array-ref body.obligations j).place.index]
            (when
              (array-ref holder-local (array-ref body.places p).local.index)
              (unless
                (ownership-charge! work limit (ownership-place-depth body p))
                (return (ownership-demands-err body 0 0)))
              (set! (array-ref tainted (ownership-place-root body p)) true)))
          (set! j (+ j 1)))
        ;; Pass 2: record overwrites, runs, and taints only for MayUseLoan holder locals.
        (set! b 0)
        (while (< b blocks)
          (when
            (!= (bit-and (array-ref block-flags b) 16) 0)
            (let
              [instructions : (& body (__tl_dyn-array OwnershipInstruction))
                (& (array-ref body.blocks b).instructions)]
              [n : i64 (array-length instructions)]
              [base : i64 (array-ref offsets b)]
              (set! j 0)
              (while (< j n)
                (let
                  [op : (& body OwnershipOperation)
                    (& (array-ref instructions j).operation)]
                  [written : i64
                    (match op
                      [(or (OwnershipOperation.Copy _ p)
                           (OwnershipOperation.Move _ p)
                           (OwnershipOperation.Assign p)
                           (OwnershipOperation.Initialize p)
                           (OwnershipOperation.AccessThrough
                             _
                             p
                             (OwnershipAccess.Write)))
                        p.index]
                      [_ -1])]
                  (when
                    (and
                      (>= written 0)
                      (array-ref
                        holder-local
                        (array-ref body.places written).local.index))
                    (let
                      [taint? : bool (not (ownership-root-place? body written))]
                      (unless
                        taint?
                        (match op
                          [(or (OwnershipOperation.Copy source _)
                               (OwnershipOperation.Move source _))
                            (let
                              [point : i64 (+ base j)]
                              [src-root : i64
                                (ownership-place-root body source.index)]
                              [first : i64 j]
                              [reads-source? : bool false]
                              [kb : i64 (array-ref kill-block written)]
                              (unless
                                (ownership-charge!
                                  work
                                  limit
                                  (+
                                    1
                                    (ownership-place-depth body source.index)))
                                (return (ownership-demands-err body b j)))
                              (set!
                                (array-ref kill-block written)
                                (if (and
                                  (array-ref killable written)
                                  (!= kb (+ b 1)))
                                  -1
                                  (+ b 1)))
                              (set! (array-ref killable written) true)
                              (set! any-killable? true)
                              (set! (array-ref point-kill point) (+ written 1))
                              (set! (array-ref point-source point) src-root)
                              (while (and
                                (> first 0)
                                (match (&
                                  (array-ref instructions (- first 1)).operation)
                                  [(OwnershipOperation.RequireEmpty _) true]
                                  [_ false]))
                                (unless
                                  (ownership-charge! work limit 1)
                                  (return (ownership-demands-err body b j)))
                                (set! first (- first 1)))
                              (let
                                [scanning : bool true]
                                (while (and scanning (> first 0))
                                  (match (&
                                    (array-ref instructions (- first 1)).operation)
                                    [(OwnershipOperation.MayUseLoan _ via)
                                      (unless
                                        (ownership-charge! work limit 1)
                                        (return
                                          (ownership-demands-err body b j)))
                                      (set! first (- first 1))
                                      (when
                                        (= via.index src-root)
                                        (set! reads-source? true))]
                                    [_ (set! scanning false)])))
                              (set!
                                (array-ref point-run point)
                                (ownership-pick reads-source? first -1)))]
                          [(OwnershipOperation.Assign _)
                            (let
                              [prev-assigns : i64 (array-ref assigns written)]
                              (set!
                                (array-ref assigns written)
                                (+ prev-assigns 1))
                              (when
                                (and
                                  (= prev-assigns 0)
                                  (not (array-ref tainted written))
                                  (not (array-ref killable written)))
                                (unless
                                  (ownership-charge! work limit 1)
                                  (return (ownership-demands-err body b j)))
                                (let
                                  [run : i64
                                    (ownership-reborrow-run
                                      body
                                      instructions
                                      j
                                      written
                                      work
                                      limit)]
                                  (when
                                    (= run -2)
                                    (return (ownership-demands-err body b j)))
                                  (set! (array-ref kill-block written) (+ b 1))
                                  (set!
                                    (array-ref assign-point written)
                                    (+ base j))
                                  (set! (array-ref assign-run written) run)
                                  (when
                                    (>= run 0)
                                    (set!
                                      (array-ref block-flags b)
                                      (bit-or (array-ref block-flags b) 2))
                                    (set! any-lending? true)))))]
                          [_ (set! taint? true)]))
                      (when
                        taint?
                        (unless
                          (ownership-charge!
                            work
                            limit
                            (ownership-place-depth body written))
                          (return (ownership-demands-err body b j)))
                        (set!
                          (array-ref
                            tainted
                            (ownership-place-root body written))
                          true)))))
                (set! j (+ j 1)))))
          (set! b (+ b 1)))
        ;; Commit single-Assign overwrites and count ancestor pair candidates.
        (set! j 0)
        (while (< j places)
          (when
            (array-ref holder-local (array-ref body.places j).local.index)
            (if (and
              (= (array-ref assigns j) 1)
              (not (array-ref tainted j))
              (not (array-ref killable j)))
              (let
                [pt : i64 (array-ref assign-point j)]
                [run : i64 (array-ref assign-run j)]
                (set! (array-ref point-kill pt) (+ j 1))
                (set! (array-ref point-source pt) -1)
                (set! (array-ref point-run pt) run)
                (when
                  (>= run 0)
                  (set! (array-ref lent j) true)
                  (set! any-killable? true)))
              (when
                (not (array-ref killable j))
                (set! (array-ref kill-block j) 0)))
            (when
              (and has-reborrow? (or (array-ref killable j) (array-ref lent j)))
              (set! candidates (+ candidates (array-ref ancestors j)))))
          (set! j (+ j 1))))
      (let
        [need-pairs? : bool (and has-cands? (or any-killable? any-reissued?))]
        [cap : i64 (ownership-pick need-pairs? candidates 0)]
        [point-pair : (__tl_dyn-array i64)
          (__tl_make-array i64 (ownership-pick need-pairs? points 0))]
        [holder-first : (__tl_dyn-array i64)
          (__tl_make-array i64 (ownership-pick need-pairs? places 0))]
        [loan-first : (__tl_dyn-array i64)
          (__tl_make-array i64 (ownership-pick need-pairs? loans 0))]
        [pair-holder : (__tl_dyn-array i64) (__tl_make-array i64 cap)]
        [pair-loan : (__tl_dyn-array i64) (__tl_make-array i64 cap)]
        [pair-parent : (__tl_dyn-array i64) (__tl_make-array i64 cap)]
        [holder-next : (__tl_dyn-array i64) (__tl_make-array i64 cap)]
        [loan-next : (__tl_dyn-array i64) (__tl_make-array i64 cap)]
        (unless
          (ownership-charge!
            work
            limit
            (ownership-pick need-pairs? (+ points places loans (* 5 cap)) 0))
          (return (ownership-demands-err body 0 0)))
        ;; Pass 3: one pair per distinct (holder, loan), visiting only MayUseLoan blocks.
        (set! b 0)
        (while (and need-pairs? (< b blocks))
          (let
            [instructions : (& body (__tl_dyn-array OwnershipInstruction))
              (& (array-ref body.blocks b).instructions)]
            [n : i64
              (ownership-pick
                (!= (bit-and (array-ref block-flags b) 1) 0)
                (array-length instructions)
                0)]
            [base : i64 (array-ref offsets b)]
            (set! j 0)
            (while (< j n)
              (match (& (array-ref instructions j).operation)
                [(OwnershipOperation.MayUseLoan loan holder)
                  (when
                    (or
                      (array-ref killable holder.index)
                      (array-ref lent holder.index)
                      (array-ref reissued loan.index))
                    (let
                      [cursor : i64 loan.index]
                      [child : i64 -1]
                      [found : i64 -1]
                      [p1 : i64 0]
                      (while (>= cursor 0)
                        (set! found -1)
                        (set! p1 (array-ref loan-first cursor))
                        (while (and (< found 0) (> p1 0))
                          (unless
                            (ownership-charge! work limit 1)
                            (return (ownership-demands-err body b j)))
                          (when
                            (= (array-ref pair-holder (- p1 1)) holder.index)
                            (set! found (- p1 1)))
                          (set! p1 (array-ref loan-next (- p1 1))))
                        (when
                          (< found 0)
                          (let
                            [kb : i64 (array-ref kill-block holder.index)]
                            (if (> kb 0)
                              (set!
                                (array-ref block-flags (- kb 1))
                                (bit-or (array-ref block-flags (- kb 1)) 8))
                              (when (< kb 0) (set! multi-kill-holder? true))))
                          (set! found pairs)
                          (set! (array-ref pair-holder found) holder.index)
                          (set! (array-ref pair-loan found) cursor)
                          (set!
                            (array-ref holder-next found)
                            (array-ref holder-first holder.index))
                          (set!
                            (array-ref holder-first holder.index)
                            (+ found 1))
                          (set!
                            (array-ref loan-next found)
                            (array-ref loan-first cursor))
                          (set! (array-ref loan-first cursor) (+ found 1))
                          (set! pairs (+ pairs 1)))
                        (if (< child 0)
                          (set! (array-ref point-pair (+ base j)) (+ found 1))
                          (set! (array-ref pair-parent child) (+ found 1)))
                        (set! child found)
                        (set!
                          cursor
                          (if (or
                            (array-ref killable holder.index)
                            (array-ref lent holder.index))
                            (ownership-loan-parent
                              (& (array-ref body.loans cursor)))
                            -1)))))]
                [_ unit])
              (set! j (+ j 1))))
          (set! b (+ b 1)))
        (when
          (and (> pairs 0) any-lending?)
          (set!
            b
            (ownership-reborrow-windows!
              body
              offsets
              (& block-flags)
              (& point-kill)
              (& point-source)
              (&mut point-run)
              (& pair-holder)
              (& loan-first)
              (& loan-next)
              (&mut j)
              work
              limit))
          (when (>= b 0) (return (ownership-demands-err body b j))))
        (OwnershipLoanDemandsResult.Ok
          (OwnershipLoanDemands
            pairs
            pair-holder
            pair-loan
            pair-parent
            point-pair
            point-kill
            point-source
            point-run
            holder-first
            holder-next
            loan-first
            loan-next
            reissued
            block-flags
            (ownership-pick
              need-pairs?
              (ownership-pick multi-kill-holder? 28 12)
              4)
            has-reborrow?))))))

;; The reborrows of each loan in increasing index order: `children` holds the
;; first child of each loan, then each loan's next sibling (-1 for none).
(define (ownership-loan-children [body : (& body OwnershipBody)]) : (__tl_dyn-array
    i64)
  (let
    [loans : i64 (array-length body.loans)]
    [children : (__tl_dyn-array i64) (__tl_make-array i64 (* 2 loans))]
    [child : i64 loans]
    (ownership-i64-fill! (&mut children) -1)
    (while (> child 0)
      (set! child (- child 1))
      (let
        [parent : i64 (ownership-loan-parent (& (array-ref body.loans child)))]
        (when
          (>= parent 0)
          (set!
            (array-ref children (+ loans child))
            (array-ref children parent))
          (set! (array-ref children parent) child))))
    children))

(define (ownership-live-kill-definition!
  [body : (& body OwnershipBody)]
  [demands : (& demands OwnershipLoanDemands)]
  [children : (& children (__tl_dyn-array i64))]
  [state : (&mut state (__tl_dyn-array i64))]
  [definition : i64]
  [work : (&mut work i64)]
  [limit : i64]) : bool
  (let
    [loans : i64 (array-length body.loans)]
    [child : i64
      (if (> (array-length children) 0)
        (array-ref children definition)
        -1)]
    [scanned : i64 definition]
    [units : i64 0]
    [retained? : bool false]
    (while (and (not retained?) (>= child 0))
      (set! units (+ units (- child scanned)))
      (set! scanned child)
      (when (ownership-loan-bit? state 0 child) (set! retained? true))
      (when
        (and (not retained?) (> demands.pairs 0))
        (let
          [p1 : i64 (array-ref demands.loan-first child)]
          (while (and (not retained?) (> p1 0))
            (set! units (+ units 1))
            (when
              (ownership-loan-bit? state 0 (+ loans (- p1 1)))
              (set! retained? true))
            (set! p1 (array-ref demands.loan-next (- p1 1))))))
      (set! child (array-ref children (+ loans child))))
    (unless retained? (set! units (+ units (- (- loans 1) scanned))))
    (unless (ownership-charge! work limit units) (return false))
    (unless
      retained?
      (ownership-loan-bit-set! state 0 definition false)
      (when
        (and (> demands.pairs 0) (not (array-ref demands.reissued definition)))
        (let
          [p1 : i64 (array-ref demands.loan-first definition)]
          (while (> p1 0)
            (unless (ownership-charge! work limit 1) (return false))
            (ownership-loan-bit-set! state 0 (+ loans (- p1 1)) false)
            (set! p1 (array-ref demands.loan-next (- p1 1)))))))
    true))

;; A use through pair `pair`. Its loan's ancestors stay live with it: through
;; the same holder when it can be overwritten (`pair-parent`), else plainly.
(define (ownership-live-pair-use!
  [body : (& body OwnershipBody)]
  [demands : (& demands OwnershipLoanDemands)]
  [state : (&mut state (__tl_dyn-array i64))]
  [pair : i64]) : unit
  (let
    [loans : i64 (array-length body.loans)]
    [p : i64 pair]
    (ownership-loan-bit-set! state 0 (+ loans p) true)
    (while (> (array-ref demands.pair-parent p) 0)
      (set! p (- (array-ref demands.pair-parent p) 1))
      (ownership-loan-bit-set! state 0 (+ loans p) true))
    (let
      [parent : i64
        (ownership-loan-parent
          (& (array-ref body.loans (array-ref demands.pair-loan p))))]
      (when (>= parent 0) (ownership-live-use! body state parent)))))

;; The pair of `loan` through `holder`, or -1.
(define (ownership-demand-pair
  [demands : (& demands OwnershipLoanDemands)]
  [holder : i64]
  [loan : i64]
  [work : (&mut work i64)]
  [limit : i64]) : i64
  (let
    [p1 : i64 (array-ref demands.loan-first loan)]
    (while (> p1 0)
      (unless (ownership-charge! work limit 1) (return -2))
      (when
        (= (array-ref demands.pair-holder (- p1 1)) holder)
        (return (- p1 1)))
      (set! p1 (array-ref demands.loan-next (- p1 1))))
    -1))

(define (ownership-live-kill-holder!
  [body : (& body OwnershipBody)]
  [demands : (& demands OwnershipLoanDemands)]
  [state : (&mut state (__tl_dyn-array i64))]
  [block : i64]
  [instruction : i64]
  [offset : i64]
  [work : (&mut work i64)]
  [limit : i64]) : bool
  (let
    [loans : i64 (array-length body.loans)]
    [point : i64 (+ offset instruction)]
    [source : i64 (array-ref demands.point-source point)]
    [run : i64 (array-ref demands.point-run point)]
    [instructions : (& body (__tl_dyn-array OwnershipInstruction))
      (& (array-ref body.blocks block).instructions)]
    [p : i64
      (-
        (array-ref
          demands.holder-first
          (- (array-ref demands.point-kill point) 1))
        1)]
    (while (>= p 0)
      (unless (ownership-charge! work limit 1) (return false))
      (when
        (ownership-loan-bit? state 0 (+ loans p))
        (ownership-loan-bit-set! state 0 (+ loans p) false)
        (let
          [loan : i64 (array-ref demands.pair-loan p)]
          (cond
            [(>= run 0)
              (let
                [k : i64 run]
                [found : i64 -1]
                [issued? : bool false]
                (while (and (not issued?) (< k instruction))
                  (unless (ownership-charge! work limit 1) (return false))
                  (match (& (array-ref instructions k).operation)
                    [(OwnershipOperation.MayUseLoan used _)
                      (when
                        (and (< found 0) (= used.index loan))
                        (set! found k))]
                    [(or (OwnershipOperation.Borrow issue)
                         (OwnershipOperation.Reborrow issue))
                      (when (= issue.index loan) (set! issued? true))]
                    [_ unit])
                  (set! k (+ k 1)))
                (cond
                  [issued? (ownership-live-use! body state loan)]
                  [(>= found 0)
                    (let
                      [bridge : i64
                        (- (array-ref demands.point-pair (+ offset found)) 1)]
                      (if (>= bridge 0)
                        (ownership-live-pair-use! body demands state bridge)
                        (ownership-live-use! body state loan)))]
                  [else unit]))]
            [(>= source 0)
              (let
                [bridge : i64
                  (ownership-demand-pair demands source loan work limit)]
                (when (= bridge -2) (return false))
                (if (>= bridge 0)
                  (ownership-live-pair-use! body demands state bridge)
                  (ownership-live-use! body state loan)))]
            [else (ownership-live-use! body state loan)])))
      (set! p (- (array-ref demands.holder-next p) 1)))
    true))

;; Project `state` (`wide` words) directly into `live[live-base .. live-base + stride - 1]`.
(define (ownership-live-project-row!
  [demands : (& demands OwnershipLoanDemands)]
  [state : (& state (__tl_dyn-array i64))]
  [live : (&mut live (__tl_dyn-array i64))]
  [live-base : i64]
  [loans : i64]) : unit
  (unsafe
    (let
      [wide : i64 (array-length state)]
      [stride : i64 (ownership-loan-words loans)]
      [tail : i64 (bit-and loans 63)]
      [tail-mask : i64 (ownership-pick (!= tail 0) (- (shl 1 tail) 1) -1)]
      [sptr : (Ptr i64) (ptr-cast (__tl_array-data (deref state)) : (Ptr i64))]
      [lptr : (MutPtr i64)
        (ptr-offset
          (ptr-cast (__tl_array-data (deref live)) : (MutPtr i64))
          live-base)]
      [w : i64 0]
      (while (< w stride)
        (let
          [word : i64 (ptr-read (ptr-offset sptr w))]
          (ptr-write!
            (ptr-offset lptr w)
            (ownership-pick (= w (- stride 1)) (bit-and word tail-mask) word)))
        (set! w (+ w 1)))
      (when
        (> demands.pairs 0)
        (let
          [pair-first-mask : i64 (ownership-pick (!= tail 0) (shl -1 tail) -1)]
          [loan-word-start : i64 (shr loans 6)]
          [pair-loan-ptr : (Ptr i64)
            (ptr-cast (__tl_array-data demands.pair-loan) : (Ptr i64))]
          (set! w loan-word-start)
          (while (< w wide)
            (let
              [raw : i64 (ptr-read (ptr-offset sptr w))]
              [rest : i64
                (ownership-pick
                  (= w loan-word-start)
                  (bit-and raw pair-first-mask)
                  raw)]
              [base-p : i64 (- (shl w 6) loans)]
              (while (!= rest 0)
                (let
                  [loan : i64
                    (ptr-read
                      (ptr-offset
                        pair-loan-ptr
                        (+ base-p (ownership-ctz64 rest))))]
                  [lw : i64 (shr loan 6)]
                  (ptr-write!
                    (ptr-offset lptr lw)
                    (bit-or
                      (ptr-read (ptr-offset lptr lw))
                      (shl 1 (bit-and loan 63))))
                  (set! rest (bit-and rest (- rest 1))))))
            (set! w (+ w 1))))))))

;; Backward pass over block `b`: join successors into `state`, step
;; instructions, and when `materialize?` write projected loan bits into `live`.
(define (ownership-live-run-block!
  [body : (& body OwnershipBody)]
  [demands : (& demands OwnershipLoanDemands)]
  [children : (& children (__tl_dyn-array i64))]
  [offsets : (& offsets (__tl_dyn-array i64))]
  [successors : (& successors (__tl_dyn-array i64))]
  [block-in : (& block-in (__tl_dyn-array i64))]
  [state : (&mut state (__tl_dyn-array i64))]
  [live : (&mut live (__tl_dyn-array i64))]
  [b : i64]
  [materialize? : bool]
  [work : (&mut work i64)]
  [limit : i64]) : i64
  (let
    [wide : i64 (array-length state)]
    [loans : i64 (array-length body.loans)]
    [stride : i64 (ownership-loan-words loans)]
    [block : (& body OwnershipBlock) (& (array-ref body.blocks b))]
    [n : i64 (array-length block.instructions)]
    [block-offset : i64 (array-ref offsets b)]
    [i : i64 0]
    [edge : i64 0]
    [state-ptr : (MutPtr i64)
      (unsafe
        (ptr-cast (__tl_array-data (deref state)) : (MutPtr i64)))]
    [in-ptr : (Ptr i64)
      (unsafe
        (ptr-cast (__tl_array-data (deref block-in)) : (Ptr i64)))]
    [lptr : (MutPtr i64)
      (unsafe
        (ptr-cast (__tl_array-data (deref live)) : (MutPtr i64)))]
    (unless (ownership-charge! work limit (+ 1 (* 4 wide))) (return n))
    (unsafe
      (while (< i wide)
        (ptr-write! (ptr-offset state-ptr i) 0)
        (set! i (+ i 1))))
    (while (< edge 2)
      (let
        [target : i64 (array-ref successors (+ (* 2 b) edge))]
        (when
          (>= target 0)
          (set! i 0)
          (while (< i wide)
            (let
              [cell : i64 (+ (* target wide) i)]
              (unsafe
                (ptr-write!
                  (ptr-offset state-ptr i)
                  (bit-or
                    (ptr-read (ptr-offset state-ptr i))
                    (ptr-read (ptr-offset in-ptr cell))))))
            (set! i (+ i 1))))
        (set! edge (+ edge 1))))
    (when
      (= (bit-and (array-ref demands.block-flags b) demands.active-mask) 0)
      (when
        materialize?
        (unless
          (ownership-charge! work limit (+ 1 (* (+ n 1) stride)))
          (return n))
        (unsafe
          (set! i 0)
          (while (and (< i wide) (= (ptr-read (ptr-offset state-ptr i)) 0))
            (set! i (+ i 1)))
          (when
            (< i wide)
            (let
              [first-base : i64 (* block-offset stride)]
              [dst : i64 (+ first-base stride)]
              [end : i64 (* (+ block-offset n 1) stride)]
              (ownership-live-project-row! demands state live first-base loans)
              (while (< dst end)
                (ptr-write!
                  (ptr-offset lptr dst)
                  (ptr-read (ptr-offset lptr (- dst stride))))
                (set! dst (+ dst 1)))))))
      (return -1))
    (let
      [j : i64 n]
      [step : i64 (+ 1 (* 2 wide))]
      [bulk-charged? : bool (ownership-charge! work limit (* n step))]
      [one-loan-word? : bool (= stride 1)]
      [no-reborrow? : bool (not demands.has-reborrow?)]
      [has-pairs? : bool (> demands.pairs 0)]
      [tail : i64 (bit-and loans 63)]
      [tail-mask : i64 (ownership-pick (!= tail 0) (- (shl 1 tail) 1) -1)]
      [proj0 : i64 0]
      (when
        materialize?
        (ownership-live-project-row!
          demands
          state
          live
          (* (+ block-offset j) stride)
          loans)
        (when
          one-loan-word?
          (set!
            proj0
            (unsafe
              (ptr-read (ptr-offset lptr (+ block-offset j)))))))
      (while (> j 0)
        (set! j (- j 1))
        (unless
          (or bulk-charged? (ownership-charge! work limit step))
          (return j))
        (let
          [point : i64 (+ block-offset j)]
          ;; 0 = unchanged (+ optional add-loan), 1 = OR state[0..stride], 2 = reproject.
          [update-mode : i64 0]
          [add-loan : i64 -1]
          (match (& (array-ref block.instructions j).operation)
            [(or (OwnershipOperation.Borrow issue)
                 (OwnershipOperation.Reborrow issue))
              (unless
                (ownership-live-kill-definition!
                  body
                  demands
                  children
                  state
                  issue.index
                  work
                  limit)
                (return j))
              (let
                [parent : i64
                  (ownership-loan-parent (& (array-ref body.loans issue.index)))]
                (when (>= parent 0) (ownership-live-use! body state parent)))
              (set! update-mode 2)]
            [(or (OwnershipOperation.MayUseLoan loan _)
                 (OwnershipOperation.UseLoan loan)
                 (OwnershipOperation.EndLoan loan)
                 (OwnershipOperation.AccessThrough loan _ _))
              (let
                [pair1 : i64
                  (if has-pairs?
                    (array-ref demands.point-pair point)
                    0)]
                (cond
                  [no-reborrow?
                    (let
                      [bit : i64
                        (ownership-pick
                          (> pair1 0)
                          (+ loans (- pair1 1))
                          loan.index)]
                      [cw : i64 (shr bit 6)]
                      (unsafe
                        (ptr-write!
                          (ptr-offset state-ptr cw)
                          (bit-or
                            (ptr-read (ptr-offset state-ptr cw))
                            (shl 1 (bit-and bit 63)))))
                      (if one-loan-word?
                        (set! proj0 (bit-or proj0 (shl 1 loan.index)))
                        (set! add-loan loan.index)))]
                  [(> pair1 0)
                    (ownership-live-pair-use! body demands state (- pair1 1))
                    (set! update-mode 2)]
                  [else
                    (ownership-live-use! body state loan.index)
                    (set! update-mode 1)]))]
            [(or (OwnershipOperation.Copy _ _) (OwnershipOperation.Move _ _)
                 (OwnershipOperation.Assign _))
              (when
                has-pairs?
                (let
                  [kill1 : i64 (array-ref demands.point-kill point)]
                  (when
                    (and
                      (> kill1 0)
                      (> (array-ref demands.holder-first (- kill1 1)) 0))
                    (unless
                      (ownership-live-kill-holder!
                        body
                        demands
                        state
                        b
                        j
                        block-offset
                        work
                        limit)
                      (return j))
                    (set! update-mode 2))))]
            [_ unit])
          (when
            materialize?
            (if one-loan-word?
              (if (and (= update-mode 2) has-pairs?)
                (begin
                  (ownership-live-project-row! demands state live point loans)
                  (set!
                    proj0
                    (unsafe
                      (ptr-read (ptr-offset lptr point)))))
                (unsafe
                  (when
                    (= update-mode 1)
                    (set!
                      proj0
                      (bit-or proj0 (bit-and (ptr-read state-ptr) tail-mask))))
                  (when (= update-mode 2) (set! proj0 (ptr-read state-ptr)))
                  (when (!= proj0 0) (ptr-write! (ptr-offset lptr point) proj0))))
              (if (= update-mode 0)
                (unsafe
                  (let
                    [dst : i64 (* point stride)]
                    [w : i64 0]
                    (while (< w stride)
                      (ptr-write!
                        (ptr-offset lptr (+ dst w))
                        (ptr-read (ptr-offset lptr (+ dst stride w))))
                      (set! w (+ w 1)))
                    (when
                      (>= add-loan 0)
                      (let
                        [lw : i64 (+ dst (shr add-loan 6))]
                        (ptr-write!
                          (ptr-offset lptr lw)
                          (bit-or
                            (ptr-read (ptr-offset lptr lw))
                            (shl 1 (bit-and add-loan 63))))))))
                (ownership-live-project-row!
                  demands
                  state
                  live
                  (* point stride)
                  loans)))))))
    -1))

;; The liveness rows `live`, with each local's row of the loans whose place lies
;; in it (`OwnershipLoanLiveness`): a row only for a local some loan is in.
(define (ownership-loan-liveness-by-local
  [body : (& body OwnershipBody)]
  [offsets : (__tl_dyn-array i64)]
  [stride : i64]
  [live : (__tl_dyn-array i64)]) : OwnershipLoanLiveness
  (let
    [rows : (__tl_dyn-array i64)
      (__tl_make-array i64 (array-length body.locals))]
    [count : i64 0]
    [i : i64 0]
    (ownership-i64-fill! (&mut rows) -1)
    (while (< i (array-length body.loans))
      (let
        [local : i64
          (array-ref body.places (array-ref body.loans i).place.index).local.index]
        (when
          (< (array-ref rows local) 0)
          (set! (array-ref rows local) count)
          (set! count (+ count 1))))
      (set! i (+ i 1)))
    (let
      [table : (__tl_dyn-array i64) (__tl_make-array i64 (* count stride))]
      (set! i 0)
      (while (< i (array-length body.loans))
        (ownership-loan-bit-set!
          (&mut table)
          (*
            (array-ref
              rows
              (array-ref body.places (array-ref body.loans i).place.index).local.index)
            stride)
          i
          true)
        (set! i (+ i 1)))
      (OwnershipLoanLiveness offsets stride live rows table))))

(define (ownership-loan-liveness
  [body : (& body OwnershipBody)]
  [limits : OwnershipLimits]) : OwnershipLoanLivenessResult
  (let
    [loans : i64 (array-length body.loans)]
    [blocks : i64 (array-length body.blocks)]
    (when
      (= loans 0)
      (return
        (OwnershipLoanLivenessResult.Ok
          (OwnershipLoanLiveness
            (__tl_make-array i64 0)
            0
            (__tl_make-array i64 0)
            (__tl_make-array i64 0)
            (__tl_make-array i64 0)))))
    (let
      [offsets : (__tl_dyn-array i64) (__tl_make-array i64 (+ blocks 1))]
      [successors : (__tl_dyn-array i64) (__tl_make-array i64 (* 2 blocks))]
      [stride : i64 (ownership-loan-words loans)]
      [points : i64 0]
      [has-backedge? : bool false]
      [b : i64 0]
      [work : i64 0]
      (while (< b blocks)
        (let
          [block : (& body OwnershipBlock) (& (array-ref body.blocks b))]
          [s0 : i64 (ownership-successor (& block.terminator) 0)]
          [s1 : i64 (ownership-successor (& block.terminator) 1)]
          (set! (array-ref offsets b) points)
          (set! points (+ points 1 (array-length block.instructions)))
          (set! (array-ref successors (* 2 b)) s0)
          (set! (array-ref successors (+ (* 2 b) 1)) s1)
          (when
            (or (and (>= s0 0) (<= s0 b)) (and (>= s1 0) (<= s1 b)))
            (set! has-backedge? true)))
        (set! b (+ b 1)))
      (set! (array-ref offsets blocks) points)
      (let
        [scc : OwnershipScc
          (ownership-scc
            blocks
            (& successors)
            has-backedge?
            (&mut work)
            limits.max-work)]
        [demands : OwnershipLoanDemands
          (if (not scc.ok?)
            (return
              (OwnershipLoanLivenessResult.Err
                (ownership-liveness-exhausted body 0 0)))
            (match (ownership-loan-demands
              body
              (& offsets)
              (& scc.cyclic)
              points
              (&mut work)
              limits.max-work)
              [(OwnershipLoanDemandsResult.Err error)
                (return (OwnershipLoanLivenessResult.Err error))]
              [(OwnershipLoanDemandsResult.Ok value) value]))]
        [wide : i64 (ownership-loan-words (+ loans demands.pairs))]
        [block-in : (__tl_dyn-array i64) (__tl_make-array i64 (* blocks wide))]
        [live : (__tl_dyn-array i64) (__tl_make-array i64 (* points stride))]
        [state : (__tl_dyn-array i64) (__tl_make-array i64 wide)]
        [children : (__tl_dyn-array i64)
          (if demands.has-reborrow?
            (ownership-loan-children body)
            (__tl_make-array i64 0))]
        [stop : i64 0]
        [idx : i64 0]
        [scc-len : i64 (array-length scc.order)]
        ;; The materializing pass projects each point once: `stride` words plus
        ;; at most one step per pair bit.
        (unless
          (or
            (= demands.pairs 0)
            (ownership-product-charge!
              (&mut work)
              limits.max-work
              points
              (+ stride demands.pairs)))
          (return
            (OwnershipLoanLivenessResult.Err
              (ownership-liveness-exhausted body 0 0))))
        ;; Bottom-up SCC order: acyclic blocks run once; cyclic SCCs converge `block-in` first.
        (while (< idx blocks)
          (let
            [span : i64
              (if (= scc-len 0)
                1
                (array-ref scc.span idx))]
            [first-b : i64
              (if (= scc-len 0)
                (- (- blocks 1) idx)
                (array-ref scc.order idx))]
            [cyclic-scc? : bool
              (and (> scc-len 0) (or (> span 1) (array-ref scc.cyclic first-b)))]
            [pass : i64 (ownership-pick (not cyclic-scc?) 1 0)]
            (while (<= pass 1)
              (let
                [changed : bool false]
                [k : i64 0]
                [mat? : bool (= pass 1)]
                (while (< k span)
                  (let
                    [cb : i64
                      (if (= k 0)
                        first-b
                        (array-ref scc.order (+ idx k)))]
                    (set!
                      stop
                      (ownership-live-run-block!
                        body
                        (& demands)
                        (& children)
                        (& offsets)
                        (& successors)
                        (& block-in)
                        (&mut state)
                        (&mut live)
                        cb
                        mat?
                        (&mut work)
                        limits.max-work))
                    (when
                      (>= stop 0)
                      (return
                        (OwnershipLoanLivenessResult.Err
                          (ownership-liveness-exhausted body cb stop))))
                    (when
                      (and
                        (or (not cyclic-scc?) (not mat?))
                        (ownership-live-join-row!
                          (&mut block-in)
                          (& state)
                          (* cb wide)))
                      (set! changed true)))
                  (set! k (+ k 1)))
                (when (or mat? (not changed)) (set! pass (+ pass 1)))))
            (set! idx (+ idx span))))
        (OwnershipLoanLivenessResult.Ok
          (ownership-loan-liveness-by-local body offsets stride live))))))

;; An active loan the graph no longer demands at `point` ends: its state bit 2
;; becomes bit 4, a word of loans at a time (`ownership-loan-code`).
(define (ownership-loan-expire-row!
  [state : (&mut state (__tl_dyn-array i64))]
  [liveness : (& liveness OwnershipLoanLiveness)]
  [point : i64]) : unit
  (let
    [words : i64 (/ (array-length state) ownership-loan-plane-count)]
    [base : i64 (* point liveness.stride)]
    [w : i64 0]
    (while (< w words)
      (let
        [gone : i64
          (bit-and
            (array-ref state (+ words w))
            (bit-not (array-ref liveness.live (+ base w))))]
        ;; A killed loan ends like an active one.
        [killed : i64
          (bit-and
            (array-ref state (+ (* 3 words) w))
            (bit-not (array-ref liveness.live (+ base w))))]
        (when
          (!= (bit-or gone killed) 0)
          (set!
            (array-ref state (+ words w))
            (bit-xor (array-ref state (+ words w)) gone))
          (set!
            (array-ref state (+ (* 3 words) w))
            (bit-xor (array-ref state (+ (* 3 words) w)) killed))
          (set!
            (array-ref state (+ (* 2 words) w))
            (bit-or (array-ref state (+ (* 2 words) w)) (bit-or gone killed)))))
      (set! w (+ w 1)))))

;; The expiry on one state code per loan.
(define (ownership-loan-expire!
  [state : (&mut state (__tl_dyn-array i64))]
  [liveness : (& liveness OwnershipLoanLiveness)]
  [point : i64]) : unit
  (let
    [planes : (__tl_dyn-array i64)
      (__tl_make-array
        i64
        (*
          ownership-loan-plane-count
          (ownership-loan-words (array-length state))))]
    [i : i64 0]
    (ownership-i64-fill! (&mut planes) 0)
    (while (< i (array-length state))
      (ownership-loan-code-set! (&mut planes) i (array-ref state i))
      (set! i (+ i 1)))
    (ownership-loan-expire-row! (&mut planes) liveness point)
    (ownership-loan-codes! (& planes) state)))

;; Charged relations return -1 on exhaustion, never a guessed false answer.
(define (ownership-descendant-charged
  [body : (& body OwnershipBody)]
  [child : i64]
  [ancestor : i64]
  [work : (&mut work i64)]
  [limit : i64]) : i64
  (let
    [cursor : i64 child]
    (while (> cursor ancestor)
      (unless (ownership-charge! work limit 1) (return -1))
      (set! cursor (ownership-parent (& (array-ref body.places cursor)))))
    (unless (ownership-charge! work limit 1) (return -1))
    (if (= cursor ancestor)
      1
      0)))

(define (ownership-loan-ancestor-charged
  [body : (& body OwnershipBody)]
  [ancestor : i64]
  [loan : i64]
  [work : (&mut work i64)]
  [limit : i64]) : i64
  (let
    [cursor : i64 loan]
    (when (< ancestor 0) (return 0))
    (while (> cursor ancestor)
      (unless (ownership-charge! work limit 1) (return -1))
      (set! cursor (ownership-loan-parent (& (array-ref body.loans cursor)))))
    (unless (ownership-charge! work limit 1) (return -1))
    (if (= cursor ancestor)
      1
      0)))

;; Only the granting chain is exempt. Every visited loan and parent link is
;; charged, so shallow/disjoint graphs pay for actual work rather than L*P.
;; -2 is resource exhaustion; -1 means no conflict.
;; The scan visits loans in index order up to the answer. Only an active loan
;; this access can conflict with (any for a write, an exclusive one for a
;; read) is examined, taken from the state's planes a word at a time; every
;; loan scanned counts one unit. Parent links and terminal comparisons add
;; to that prefix charge, which is applied once when the answer is known.
;; A killed loan (`KillLoans`) is examined by an access through a loan it
;; descends from (GRANT >= 0) and by a plain place access (GRANT -1), never
;; by a direct loan's issue (GRANT -2), which reaches the new referent.
(define (ownership-loan-conflict
  [body : (& body OwnershipBody)]
  [live : (& live OwnershipLoanLiveness)]
  [state : (& state (__tl_dyn-array i64))]
  [place : i64]
  [grant : i64]
  [write? : bool]
  [work : (&mut work i64)]
  [limit : i64]) : i64
  (let
    [words : i64 (/ (array-length state) ownership-loan-plane-count)]
    [sptr : (Ptr i64)
      (unsafe
        (ptr-cast (__tl_array-data (deref state)) : (Ptr i64)))]
    [local : i64 (array-ref body.places place).local.index]
    ;; The row of the loans in the accessed local, -1 for none, or -2 for any.
    [row : i64
      (if (< local (array-length live.local-rows))
        (array-ref live.local-rows local)
        -2)]
    [w : i64 0]
    [relation-work : i64 0]
    (while (and (< w words) (!= row -1))
      (let
        [in-scope : i64
          (unsafe
            (ptr-read (ptr-offset sptr (+ words w))))]
        [killed : i64
          (if (= grant -2)
            0
            (bit-and
              (unsafe
                (ptr-read (ptr-offset sptr (+ (* 3 words) w))))
              (bit-not in-scope)))]
        [active : i64 (bit-or in-scope killed)]
        [rest : i64
          (bit-and
            (if write?
              active
              (bit-and
                active
                (unsafe
                  (ptr-read (ptr-offset sptr (+ (* 4 words) w))))))
            (if (= row -2)
              -1
              (array-ref live.local-loans (+ (* row words) w))))]
        [base-i : i64 (shl w 6)]
        (while (!= rest 0)
          (let
            [bit : i64 (ownership-ctz64 rest)]
            [i : i64 (+ base-i bit)]
            [exempt? : bool
              (if (!= (bit-and (shr killed bit) 1) 0)
                ;; A killed loan outside the granting loan's subtree is
                ;; out of this access's conflict set.
                (or
                  (and (>= grant 0) (<= i grant))
                  (and
                    (>= grant 0)
                    (!=
                      1
                      (ownership-loan-ancestor-charged
                        body
                        grant
                        i
                        (&mut relation-work)
                        9223372036854775807))))
                (if (< grant i)
                  ;; The granting loan is already below this candidate.
                  (begin
                    (set! relation-work (+ relation-work 1))
                    false)
                  (=
                    1
                    (ownership-loan-ancestor-charged
                      body
                      i
                      grant
                      (&mut relation-work)
                      9223372036854775807))))]
            (unless
              exempt?
              (let
                [other : i64 (array-ref body.loans i).place.index]
                [target : i64 other]
                [probe : i64 place]
                ;; Validation orders parents before children. Only the
                ;; larger ID can reach the smaller. Always charge the
                ;; first comparison, which fails immediately if place
                ;; is smaller and forces the reverse comparison.
                (set! relation-work (+ relation-work 1))
                (when
                  (< place other)
                  (set! relation-work (+ relation-work 1))
                  (set! target place)
                  (set! probe other))
                (while (> probe target)
                  (set! relation-work (+ relation-work 1))
                  (set!
                    probe
                    (ownership-parent (& (array-ref body.places probe)))))
                (when
                  (= probe target)
                  (return
                    (if (ownership-charge! work limit (+ relation-work i 1))
                      i
                      -2)))
                ;; A failed forward walk also reaches the reverse test.
                (when (> place other) (set! relation-work (+ relation-work 1)))))
            (set! rest (bit-and rest (- rest 1))))))
      (set! w (+ w 1)))
    (if (ownership-charge!
      work
      limit
      (+ relation-work (array-length body.loans)))
      -1
      -2)))

(define (ownership-loan-access
  [body : (& body OwnershipBody)]
  [live : (& live OwnershipLoanLiveness)]
  [state : (& state (__tl_dyn-array i64))]
  [place : i64]
  [grant : i64]
  [write? : bool]
  [block : i64]
  [instruction : i64]
  [source : (& source OwnershipSource)]
  [work : (&mut work i64)]
  [limit : i64]) : OwnershipResult
  (when (= (array-length body.loans) 0) (return OwnershipResult.Ok))
  (let
    [conflict : i64
      (ownership-loan-conflict body live state place grant write? work limit)]
    (cond
      [(= conflict -2)
        (ownership-failure
          OwnershipFailureKind.Resource
          block
          instruction
          place
          source
          "ownership loan access work exhausted")]
      [(>= conflict 0)
        (ownership-loan-failure
          block
          instruction
          place
          grant
          conflict
          source
          "access conflicts with a live loan")]
      [else OwnershipResult.Ok])))

(define (ownership-loan-active
  [body : (& body OwnershipBody)]
  [state : (& state (__tl_dyn-array i64))]
  [loan : i64]
  [block : i64]
  [instruction : i64]
  [source : (& source OwnershipSource)]) : OwnershipResult
  ;; Active, killed or not (`KillLoans` keeps a loan for its holders).
  (if (let
    [code : i64 (ownership-loan-code state loan)]
    (and (!= code 0) (= (bit-and code 5) 0)))
    OwnershipResult.Ok
    (ownership-loan-failure
      block
      instruction
      (array-ref body.loans loan).place.index
      loan
      -1
      source
      "loan is not definitely active")))

(define (ownership-loan-check
  [body : (& body OwnershipBody)]
  [state : (&mut state (__tl_dyn-array i64))]
  [live : (& live OwnershipLoanLiveness)]
  [after : i64]
  [instr : (& instr OwnershipInstruction)]
  [block : i64]
  [index : i64]
  [work : (&mut work i64)]
  [limit : i64]) : OwnershipResult
  (let
    [definition : i64 (ownership-loan-definition (& instr.operation))]
    [used : i64 (ownership-loan-used (& instr.operation))]
    (when
      (>= definition 0)
      (let
        [loan : (& body OwnershipLoan) (& (array-ref body.loans definition))]
        [parent : i64 (ownership-loan-parent loan)]
        ;; A direct issue is never checked against killed loans: its place
        ;; names the referent the killing overwrite stored
        ;; (`ownership-loan-conflict-slow`).
        [grant : i64
          (if (< parent 0)
            -2
            parent)]
        ;; A loan issued again on a cycle may still be held from its earlier
        ;; issue. A shared issue joins it, since both permit the same
        ;; accesses; an exclusive one would alias it.
        (when
          (and
            (!= (bit-and (ownership-loan-code state definition) 2) 0)
            (ownership-loan-exclusive? loan))
          (return
            (ownership-loan-failure
              block
              index
              loan.place.index
              definition
              definition
              (& instr.source)
              "loan definition is already active")))
        (when
          (>= parent 0)
          (match (ownership-loan-active
            body
            state
            parent
            block
            index
            (& instr.source))
            [(OwnershipResult.Err error) (return (OwnershipResult.Err error))]
            [(OwnershipResult.Ok) unit])
          (when
            (and
              (ownership-loan-exclusive? loan)
              (not
                (ownership-loan-exclusive? (& (array-ref body.loans parent)))))
            (return
              (ownership-loan-failure
                block
                index
                loan.place.index
                definition
                parent
                (& instr.source)
                "shared loan cannot grant exclusive authority"))))
        (match (ownership-loan-access
          body
          live
          state
          loan.place.index
          grant
          (ownership-loan-exclusive? loan)
          block
          index
          (& instr.source)
          work
          limit)
          [(OwnershipResult.Err error-box)
            (let
              [error : OwnershipFailure (deref error-box)]
              (match (& error.kind)
                [(OwnershipFailureKind.Loan) (set! error.loan definition)]
                [_ unit])
              (return (OwnershipResult.Err (box error))))]
          [(OwnershipResult.Ok) unit])
        (return OwnershipResult.Ok)))
    (when
      (and
        (>= used 0)
        (match (& instr.operation)
          [(OwnershipOperation.MayUseLoan _ _) false]
          [_ true]))
      (match (ownership-loan-active
        body
        state
        used
        block
        index
        (& instr.source))
        [(OwnershipResult.Err error) (return (OwnershipResult.Err error))]
        [(OwnershipResult.Ok) unit]))
    (match (& instr.operation)
      [(OwnershipOperation.Read place)
        (ownership-loan-access
          body
          live
          state
          place.index
          -1
          false
          block
          index
          (& instr.source)
          work
          limit)]
      [(OwnershipOperation.Assign place)
        (ownership-loan-access
          body
          live
          state
          place.index
          -1
          true
          block
          index
          (& instr.source)
          work
          limit)]
      [(or (OwnershipOperation.RequireEmpty _) (OwnershipOperation.BindFresh _)
           (OwnershipOperation.BeginConstruction _)
           (OwnershipOperation.BindComplete _)
           (OwnershipOperation.CleanupPlace _ _)
           (OwnershipOperation.CleanupFailure _)
           (OwnershipOperation.BindMove _ _) (OwnershipOperation.Leave _)
           (OwnershipOperation.Cleanup _ _))
        OwnershipResult.Ok]
      [(or (OwnershipOperation.Initialize place)
           (OwnershipOperation.Invalidate place))
        (ownership-loan-access
          body
          live
          state
          place.index
          -1
          true
          block
          index
          (& instr.source)
          work
          limit)]
      [(OwnershipOperation.Consume place)
        (ownership-loan-access
          body
          live
          state
          place.index
          -1
          (not
            (array-ref
              body.types
              (array-ref body.places place.index).type.index).copy?)
          block
          index
          (& instr.source)
          work
          limit)]
      [(OwnershipOperation.Copy source dest)
        (match (ownership-loan-access
          body
          live
          state
          source.index
          -1
          false
          block
          index
          (& instr.source)
          work
          limit)
          [(OwnershipResult.Err error) (OwnershipResult.Err error)]
          [(OwnershipResult.Ok)
            (ownership-loan-access
              body
              live
              state
              dest.index
              -1
              true
              block
              index
              (& instr.source)
              work
              limit)])]
      [(OwnershipOperation.Move source dest)
        (match (ownership-loan-access
          body
          live
          state
          source.index
          -1
          (not
            (array-ref
              body.types
              (array-ref body.places source.index).type.index).copy?)
          block
          index
          (& instr.source)
          work
          limit)
          [(OwnershipResult.Err error) (OwnershipResult.Err error)]
          [(OwnershipResult.Ok)
            (ownership-loan-access
              body
              live
              state
              dest.index
              -1
              true
              block
              index
              (& instr.source)
              work
              limit)])]
      [(OwnershipOperation.EndLoan loan)
        (if (ownership-loan-live? live after loan.index)
          (ownership-loan-failure
            block
            index
            (array-ref body.loans loan.index).place.index
            loan.index
            -1
            (& instr.source)
            "ending loan is still demanded by the graph")
          OwnershipResult.Ok)]
      [(OwnershipOperation.AccessThrough loan place access)
        (let
          [write? : bool
            (match access
              [(OwnershipAccess.Read) false]
              [(OwnershipAccess.Write) true])]
          (if (not
            (ownership-loan-permits-access?
              (& (array-ref body.loans loan.index))
              access))
            (ownership-loan-failure
              block
              index
              place.index
              loan.index
              -1
              (& instr.source)
              "shared loan cannot write")
            (ownership-loan-access
              body
              live
              state
              place.index
              loan.index
              write?
              block
              index
              (& instr.source)
              work
              limit)))]
      [(or (OwnershipOperation.UseLoan _) (OwnershipOperation.MayUseLoan _ _)
           (OwnershipOperation.Borrow _) (OwnershipOperation.Reborrow _)
           (OwnershipOperation.KillLoans _) (OwnershipOperation.Unsupported _))
        OwnershipResult.Ok])))

;; `KillLoans`: every active loan of `place` or a place under it leaves the
;; conflict set (state bit 2 becomes bit 8) and stays active for its holders.
(define (ownership-loan-kill!
  [body : (& body OwnershipBody)]
  [state : (&mut state (__tl_dyn-array i64))]
  [place : i64]
  [work : (&mut work i64)]
  [limit : i64]) : bool
  (let
    [words : i64 (/ (array-length state) ownership-loan-plane-count)]
    [w : i64 0]
    (while (< w words)
      (let
        [rest : i64 (array-ref state (+ words w))]
        [moved : i64 0]
        (while (!= rest 0)
          (let
            [bit : i64 (ownership-ctz64 rest)]
            [i : i64 (+ (shl w 6) bit)]
            [under : i64
              (ownership-descendant-charged
                body
                (array-ref body.loans i).place.index
                place
                work
                limit)]
            (when (< under 0) (return false))
            (when (= under 1) (set! moved (bit-or moved (shl 1 bit))))
            (set! rest (bit-and rest (- rest 1)))))
        (when
          (!= moved 0)
          (set!
            (array-ref state (+ words w))
            (bit-xor (array-ref state (+ words w)) moved))
          (set!
            (array-ref state (+ (* 3 words) w))
            (bit-or (array-ref state (+ (* 3 words) w)) moved))))
      (set! w (+ w 1)))
    true))

;; This is the single loan effect implementation used by admission and
;; diagnostic fixed-point inspection. The result remains an error even though
;; inspection may use the syntactic successor state of an invalid prefix.
;; PRECONDITION: immutable validated body/instruction, one nonempty mask (1..7)
;; per loan in the planes of `ownership-loan-code`, and a bounded liveness
;; table/row produced for that same body.
(define (ownership-loan-step!
  [body : (& body OwnershipBody)]
  [state : (&mut state (__tl_dyn-array i64))]
  [live : (& live OwnershipLoanLiveness)]
  [after : i64]
  [instr : (& instr OwnershipInstruction)]
  [block : i64]
  [index : i64]
  [work : (&mut work i64)]
  [limit : i64]) : OwnershipResult
  (let
    [checked : OwnershipResult
      (ownership-loan-check body state live after instr block index work limit)]
    [definition : i64 (ownership-loan-definition (& instr.operation))]
    ;; A loan issued through a killed loan is killed too; an earlier killed
    ;; issue still held stays (`KillLoans`).
    [killed : i64
      (if (< definition 0)
        0
        (let
          [parent : i64
            (ownership-loan-parent (& (array-ref body.loans definition)))]
          (bit-or
            (bit-and (ownership-loan-code state definition) 8)
            (if (and (>= parent 0) (= (ownership-loan-code state parent) 8))
              16
              0))))]
    (when (>= definition 0) (ownership-loan-code-set! state definition 2))
    (when
      (!= killed 0)
      (ownership-loan-code-set!
        state
        definition
        (if (>= killed 16)
          8
          10)))
    (match (& instr.operation)
      [(OwnershipOperation.EndLoan loan)
        (ownership-loan-code-set! state loan.index 4)]
      [(OwnershipOperation.KillLoans place)
        (unless
          (ownership-loan-kill! body state place.index work limit)
          (return
            (ownership-failure
              OwnershipFailureKind.Resource
              block
              index
              place.index
              (& instr.source)
              "ownership loan kill work exhausted")))]
      [_ unit])
    (if (ownership-result-ok? (& checked))
      OwnershipResult.Ok
      checked)))

;; The same transfer on one state code per loan.
(define (ownership-loan-transfer!
  [body : (& body OwnershipBody)]
  [state : (&mut state (__tl_dyn-array i64))]
  [live : (& live OwnershipLoanLiveness)]
  [after : i64]
  [instr : (& instr OwnershipInstruction)]
  [block : i64]
  [index : i64]
  [work : (&mut work i64)]
  [limit : i64]) : OwnershipResult
  (let
    [planes : (__tl_dyn-array i64) (ownership-loan-planes body state)]
    [checked : OwnershipResult
      (ownership-loan-step!
        body
        (&mut planes)
        live
        after
        instr
        block
        index
        work
        limit)]
    (ownership-loan-codes! (& planes) state)
    checked))

;; Ephemeral adjacency built only after structural validation. Each node has
;; one parent and one sibling link; traversal never scans unrelated places.
(defstruct OwnershipPlaceIndex
  (parent (__tl_dyn-array i64))
  (first-child (__tl_dyn-array i64))
  (next-sibling (__tl_dyn-array i64)))

(define (ownership-place-index [body : (& body OwnershipBody)]) : OwnershipPlaceIndex
  (let
    [count : i64 (array-length body.places)]
    [parent : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [first : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [next : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [i : i64 0]
    (while (< i count)
      (set!
        (array-ref parent i)
        (ownership-parent (& (array-ref body.places i))))
      (set! (array-ref first i) -1)
      (set! (array-ref next i) -1)
      (set! i (+ i 1)))
    (while (> i 0)
      (set! i (- i 1))
      (let
        [owner : i64 (array-ref parent i)]
        (when
          (>= owner 0)
          (set! (array-ref next i) (array-ref first owner))
          (set! (array-ref first owner) i))))
    (OwnershipPlaceIndex parent first next)))

(define (ownership-state-set!
  [places : (& places OwnershipPlaceIndex)]
  [state : (&mut state (__tl_dyn-array i64))]
  [place : i64]
  [value : i64]
  [work : (&mut work i64)]
  [limit : i64]) : bool
  (let
    [cursor : i64 place]
    [parent : i64 (array-ref places.parent place)]
    ;; A whole local without fields is one charged cell.
    (when
      (and (< parent 0) (< (array-ref places.first-child place) 0))
      (unless (ownership-charge! work limit 1) (return false))
      (let
        [cell : i64 (/ place 16)]
        [shift : i64 (* 4 (bit-and place 15))]
        (set!
          (array-ref state cell)
          (bit-or
            (bit-and (array-ref state cell) (bit-not (shl 15 shift)))
            (shl (bit-and value 15) shift))))
      (return true))
    ;; Stackless subtree traversal. Every descent and ascent is bounded by
    ;; the validated tree and charged before touching the corresponding row.
    (while (>= cursor 0)
      (unless (ownership-charge! work limit 1) (return false))
      (ownership-state-put! state 0 cursor value)
      (if (>= (array-ref places.first-child cursor) 0)
        (set! cursor (array-ref places.first-child cursor))
        (begin
          (while (and
            (!= cursor place)
            (< (array-ref places.next-sibling cursor) 0))
            (unless (ownership-charge! work limit 1) (return false))
            (set! cursor (array-ref places.parent cursor)))
          (set!
            cursor
            (if (= cursor place)
              -1
              (array-ref places.next-sibling cursor))))))
    (while (>= parent 0)
      (let
        [child : i64 (array-ref places.first-child parent)]
        [joined : i64 0]
        (unless (ownership-charge! work limit 1) (return false))
        (while (>= child 0)
          (unless (ownership-charge! work limit 1) (return false))
          (set!
            joined
            (ownership-state-join joined (ownership-state-get state 0 child)))
          (set! child (array-ref places.next-sibling child)))
        (ownership-state-put! state 0 parent joined)
        (set! parent (array-ref places.parent parent))))
    true))

(define (ownership-set-result!
  [places : (& places OwnershipPlaceIndex)]
  [state : (&mut state (__tl_dyn-array i64))]
  [place : i64]
  [value : i64]
  [work : (&mut work i64)]
  [limit : i64]
  [block : i64]
  [instruction : i64]
  [source : (& source OwnershipSource)]) : OwnershipResult
  (if (ownership-state-set! places state place value work limit)
    OwnershipResult.Ok
    (ownership-fail
      OwnershipFailureKind.Resource
      block
      instruction
      place
      source
      "ownership place traversal work exhausted")))

(define (ownership-read
  [state : (& state (__tl_dyn-array i64))]
  [place : (& place OwnershipPlaceId)]
  [block : i64]
  [instruction : i64]
  [source : (& source OwnershipSource)]) : OwnershipResult
  (if (ownership-state-readable? (ownership-state-get state 0 place.index))
    OwnershipResult.Ok
    (ownership-fail
      OwnershipFailureKind.Uninitialized
      block
      instruction
      place.index
      source
      "value may be moved or uninitialized")))

(define (ownership-empty
  [state : (& state (__tl_dyn-array i64))]
  [place : (& place OwnershipPlaceId)]
  [block : i64]
  [instruction : i64]
  [source : (& source OwnershipSource)]) : OwnershipResult
  (if (= (ownership-state-get state 0 place.index) 1)
    OwnershipResult.Ok
    (ownership-failure
      OwnershipFailureKind.Cleanup
      block
      instruction
      place.index
      source
      "destination may already contain an initialized value")))

;; Whether place `inner` is `root` or one of its fields, transitively.
(define (ownership-place-under?
  [body : (& body OwnershipBody)]
  [inner : i64]
  [root : i64]) : bool
  (let
    [cursor : i64 inner]
    [found : bool (= inner root)]
    (while (and (not found) (>= cursor 0))
      (set!
        cursor
        (match (& (array-ref body.places cursor).projection)
          [(OwnershipProjection.Field parent _) parent.index]
          [_ -1]))
      (when (= cursor root) (set! found true)))
    found))

;; What the leaves of a place that should be empty still hold: 0 a value in
;; every leaf, 1 values in some leaves (the rest moved out), 2 a value on some
;; paths. Computed only for a failed check.
(define (ownership-held-summary
  [body : (& body OwnershipBody)]
  [state : (& state (__tl_dyn-array i64))]
  [root : i64])
  (:cold) : i64
  (let
    [count : i64 (array-length body.places)]
    [parent? : (__tl_dyn-array bool) (__tl_make-array bool count)]
    [index : i64 0]
    [held : bool false]
    [empty : bool false]
    [maybe : bool false]
    (while (< index count)
      (match (& (array-ref body.places index).projection)
        [(OwnershipProjection.Field parent _)
          (set! (array-ref parent? parent.index) true)]
        [_ unit])
      (set! index (+ index 1)))
    (set! index 0)
    (while (< index count)
      (when
        (and
          (not (array-ref parent? index))
          (< (/ index 16) (array-length state))
          (ownership-place-under? body index root))
        (let
          [leaf : i64 (ownership-state-get state 0 index)]
          (cond
            [(= leaf 3) (set! maybe true)]
            [(= leaf 2) (set! held true)]
            [(= leaf 1) (set! empty true)]
            [else unit])))
      (set! index (+ index 1)))
    (cond [maybe 2] [(and held empty) 1] [else 0])))

;; A `RequireEmpty` failure says what the place still holds.
(define (ownership-require-empty
  [body : (& body OwnershipBody)]
  [state : (& state (__tl_dyn-array i64))]
  [place : (& place OwnershipPlaceId)]
  [block : i64]
  [instruction : i64]
  [source : (& source OwnershipSource)]) : OwnershipResult
  (if (= (ownership-state-get state 0 place.index) 1)
    OwnershipResult.Ok
    (ownership-failure
      OwnershipFailureKind.Cleanup
      block
      instruction
      place.index
      source
      (let
        [summary : i64 (ownership-held-summary body state place.index)]
        (cond
          [(= summary 2) "place that must be empty may hold a value"]
          [(= summary 1) "place that must be empty partly holds a value"]
          [else "place that must be empty holds a value"])))))

(define (ownership-unelaborated
  [block : i64]
  [instruction : i64]
  [source : (& source OwnershipSource)]) : OwnershipResult
  (ownership-failure
    OwnershipFailureKind.Structural
    block
    instruction
    -1
    source
    "cleanup operation requires checked scope elaboration"))

;; Checks and effects are separate so diagnostic inspection can continue a
;; rejected graph conservatively without inventing a second transfer model.
(define (ownership-initialization-check
  [body : (& body OwnershipBody)]
  [state : (& state (__tl_dyn-array i64))]
  [instr : (& instr OwnershipInstruction)]
  [block : i64]
  [index : i64]) : OwnershipResult
  (match (& instr.operation)
    [(OwnershipOperation.Read place)
      (ownership-read state (& place) block index (& instr.source))]
    [(OwnershipOperation.Initialize place)
      (ownership-empty state (& place) block index (& instr.source))]
    [(OwnershipOperation.RequireEmpty place)
      (ownership-require-empty
        body
        state
        (& place)
        block
        index
        (& instr.source))]
    [(OwnershipOperation.Consume place)
      (ownership-read state (& place) block index (& instr.source))]
    [(or (OwnershipOperation.Copy source _) (OwnershipOperation.Move source _))
      (ownership-read state (& source) block index (& instr.source))]
    [(or (OwnershipOperation.Borrow loan) (OwnershipOperation.Reborrow loan))
      (ownership-read
        state
        (& (array-ref body.loans loan.index).place)
        block
        index
        (& instr.source))]
    [(OwnershipOperation.AccessThrough _ place access)
      (match access
        [(OwnershipAccess.Read)
          (ownership-read state (& place) block index (& instr.source))]
        [(OwnershipAccess.Write) OwnershipResult.Ok])]
    [(or (OwnershipOperation.BindFresh _)
         (OwnershipOperation.BeginConstruction _)
         (OwnershipOperation.BindComplete _)
         (OwnershipOperation.CleanupPlace _ _))
      (ownership-unelaborated block index (& instr.source))]
    [(OwnershipOperation.CleanupFailure _)
      (ownership-fail
        OwnershipFailureKind.Cleanup
        block
        index
        -1
        instr.source
        "invalid cleanup scope or resource transfer")]
    [(or (OwnershipOperation.BindMove _ _) (OwnershipOperation.Leave _)
         (OwnershipOperation.Cleanup _ _))
      (ownership-unelaborated block index (& instr.source))]
    [(or (OwnershipOperation.Assign _) (OwnershipOperation.Invalidate _)
         (OwnershipOperation.UseLoan _) (OwnershipOperation.MayUseLoan _ _)
         (OwnershipOperation.EndLoan _) (OwnershipOperation.KillLoans _))
      OwnershipResult.Ok]
    [(OwnershipOperation.Unsupported reason)
      (ownership-fail
        OwnershipFailureKind.Unsupported
        block
        index
        -1
        instr.source
        (string.copy reason))]))

(define (ownership-initialization-effects!
  [body : (& body OwnershipBody)]
  [places : (& places OwnershipPlaceIndex)]
  [state : (&mut state (__tl_dyn-array i64))]
  [instr : (& instr OwnershipInstruction)]
  [block : i64]
  [index : i64]
  [work : (&mut work i64)]
  [limit : i64]) : OwnershipResult
  (match (& instr.operation)
    [(or (OwnershipOperation.Initialize place)
         (OwnershipOperation.Assign place))
      (ownership-set-result!
        places
        state
        place.index
        2
        work
        limit
        block
        index
        (& instr.source))]
    [(OwnershipOperation.Invalidate place)
      (ownership-set-result!
        places
        state
        place.index
        1
        work
        limit
        block
        index
        (& instr.source))]
    [(OwnershipOperation.Consume place)
      (if (array-ref body.types (array-ref body.places place.index).type.index).copy?
        OwnershipResult.Ok
        (ownership-set-result!
          places
          state
          place.index
          1
          work
          limit
          block
          index
          (& instr.source)))]
    [(OwnershipOperation.Copy _ dest)
      (ownership-set-result!
        places
        state
        dest.index
        2
        work
        limit
        block
        index
        (& instr.source))]
    [(OwnershipOperation.Move source dest)
      (unless
        (array-ref body.types (array-ref body.places source.index).type.index).copy?
        (match (ownership-set-result!
          places
          state
          source.index
          1
          work
          limit
          block
          index
          (& instr.source))
          [(OwnershipResult.Err error) (return (OwnershipResult.Err error))]
          [(OwnershipResult.Ok) unit]))
      (ownership-set-result!
        places
        state
        dest.index
        2
        work
        limit
        block
        index
        (& instr.source))]
    [(OwnershipOperation.AccessThrough _ place access)
      (match access
        [(OwnershipAccess.Read) OwnershipResult.Ok]
        [(OwnershipAccess.Write)
          (ownership-set-result!
            places
            state
            place.index
            2
            work
            limit
            block
            index
            (& instr.source))])]
    [(or (OwnershipOperation.Read _) (OwnershipOperation.RequireEmpty _)
         (OwnershipOperation.Borrow _) (OwnershipOperation.Reborrow _)
         (OwnershipOperation.UseLoan _) (OwnershipOperation.MayUseLoan _ _)
         (OwnershipOperation.EndLoan _) (OwnershipOperation.KillLoans _)
         (OwnershipOperation.BindFresh _)
         (OwnershipOperation.BeginConstruction _)
         (OwnershipOperation.BindComplete _)
         (OwnershipOperation.CleanupPlace _ _)
         (OwnershipOperation.CleanupFailure _) (OwnershipOperation.BindMove _ _)
         (OwnershipOperation.Leave _) (OwnershipOperation.Cleanup _ _)
         (OwnershipOperation.Unsupported _))
      OwnershipResult.Ok]))

(define (ownership-transfer-indexed!
  [body : (& body OwnershipBody)]
  [places : (& places OwnershipPlaceIndex)]
  [state : (&mut state (__tl_dyn-array i64))]
  [instr : (& instr OwnershipInstruction)]
  [block : i64]
  [index : i64]
  [work : (&mut work i64)]
  [limit : i64]) : OwnershipResult
  (let
    [checked : OwnershipResult
      (ownership-initialization-check body state instr block index)]
    (if (ownership-result-ok? (& checked))
      (ownership-initialization-effects!
        body
        places
        state
        instr
        block
        index
        work
        limit)
      (match (ownership-initialization-effects!
        body
        places
        state
        instr
        block
        index
        work
        limit)
        [(OwnershipResult.Err error) (OwnershipResult.Err error)]
        [(OwnershipResult.Ok) checked]))))

;; This low-level transfer helper requires an already validated body, as before.
;; It creates the same adjacency used by the combined checker; it is not a
;; source admission API and does not independently discharge loan permissions.
(define (ownership-transfer!
  [body : (& body OwnershipBody)]
  [state : (&mut state (__tl_dyn-array i64))]
  [instr : (& instr OwnershipInstruction)]
  [block : i64]
  [index : i64]) : OwnershipResult
  (let
    [work : i64 0]
    [limits : OwnershipLimits (ownership-default-limits)]
    (unless
      (ownership-product-charge!
        (&mut work)
        limits.max-work
        (array-length body.places)
        6)
      (return
        (ownership-step-exhausted
          block
          index
          instr.source
          "ownership place index work exhausted")))
    ;; The caller's state holds one value per place; the transfer works on
    ;; a packed row (`ownership-state-get`), copied in and back out.
    (let
      [places : OwnershipPlaceIndex (ownership-place-index body)]
      [count : i64 (array-length body.places)]
      [packed : (__tl_dyn-array i64)
        (__tl_make-array i64 (ownership-state-words count))]
      [i : i64 0]
      (while (< i (array-length packed))
        (set! (array-ref packed i) 0)
        (set! i (+ i 1)))
      (set! i 0)
      (while (and (< i count) (< i (array-length state)))
        (ownership-state-put! (&mut packed) 0 i (array-ref state i))
        (set! i (+ i 1)))
      (let
        [result : OwnershipResult
          (ownership-transfer-indexed!
            body
            (& places)
            (&mut packed)
            instr
            block
            index
            (&mut work)
            limits.max-work)]
        (set! i 0)
        (while (and (< i count) (< i (array-length state)))
          (set! (array-ref state i) (ownership-state-get (& packed) 0 i))
          (set! i (+ i 1)))
        result))))

;; The blocks reachable from the entry in reverse postorder: every block comes
;; before its successors except along a backedge. A branch's yes successor is
;; explored last, so its blocks come first (source order).
(define (ownership-reverse-postorder [body : (& body OwnershipBody)]) : (__tl_dyn-array
    i64)
  (let
    [blocks : i64 (array-length body.blocks)]
    [visited : (__tl_dyn-array bool) (__tl_make-array bool blocks)]
    [stack : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
    [edges : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
    [post : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
    [depth : i64 0]
    [count : i64 0]
    [i : i64 0]
    (while (< i blocks)
      (set! (array-ref visited i) false)
      (set! i (+ i 1)))
    (when
      (> blocks 0)
      (set! (array-ref stack 0) body.entry.index)
      (set! (array-ref edges 0) 0)
      (set! (array-ref visited body.entry.index) true)
      (set! depth 1))
    (while (> depth 0)
      (let
        [top : i64 (array-ref stack (- depth 1))]
        [edge : i64 (array-ref edges (- depth 1))]
        (if (< edge 2)
          (let
            [target : i64
              (ownership-successor
                (& (array-ref body.blocks top).terminator)
                (- 1 edge))]
            (set! (array-ref edges (- depth 1)) (+ edge 1))
            (when
              (and (>= target 0) (not (array-ref visited target)))
              (set! (array-ref visited target) true)
              (set! (array-ref stack depth) target)
              (set! (array-ref edges depth) 0)
              (set! depth (+ depth 1))))
          (begin
            (set! (array-ref post count) top)
            (set! count (+ count 1))
            (set! depth (- depth 1))))))
    (let
      [order : (__tl_dyn-array i64) (__tl_make-array i64 count)]
      (set! i 0)
      (while (< i count)
        (set! (array-ref order i) (array-ref post (- (- count 1) i)))
        (set! i (+ i 1)))
      order)))

(define (ownership-loan-step-charge!
  [work : (&mut work i64)]
  [limit : i64]
  [_places : i64]
  [loans : i64]) : bool
  (ownership-charge! work limit loans))

;; Diagnostic observations are not an admission certificate. If complete? is
;; false, rows are only a prefix. Complete rejected graphs contain conservative
;; syntactic continuations after errors; every failure remains sticky.
(defstruct OwnershipObservation
  (enabled? bool)
  (complete? bool)
  (offsets (__tl_dyn-array i64))
  (before-expiry (__tl_dyn-array i64))
  (before (__tl_dyn-array i64))
  (after (__tl_dyn-array i64))
  ;; One bitset per point: 1 uninitialized, 2 loan, 4 cleanup semantic failure.
  (failure-kinds (__tl_dyn-array i64))
  (live (__tl_dyn-array bool)))

(defstruct OwnershipInspection
  (result OwnershipResult)
  (observation OwnershipObservation))

(define (ownership-observation-new [enabled? : bool]) : OwnershipObservation
  (OwnershipObservation
    enabled?
    false
    (__tl_make-array i64 0)
    (__tl_make-array i64 0)
    (__tl_make-array i64 0)
    (__tl_make-array i64 0)
    (__tl_make-array i64 0)
    (__tl_make-array bool 0)))

(define (ownership-observation-prepare!
  [body : (& body OwnershipBody)]
  [live : (& live OwnershipLoanLiveness)]
  [observation : (&mut observation OwnershipObservation)]
  [limits : OwnershipLimits]
  [work : (&mut work i64)]) : bool
  (if (not observation.enabled?)
    true
    (let
      [blocks : i64 (array-length body.blocks)]
      [loans : i64 (array-length body.loans)]
      [places : i64 (array-length body.places)]
      [points : i64 blocks]
      [cells : i64 0]
      [b : i64 0]
      (while (< b blocks)
        (unless
          (and
            (ownership-charge! work limits.max-work 1)
            (ownership-charge!
              (&mut points)
              limits.max-nodes
              (array-length (array-ref body.blocks b).instructions)))
          (return false))
        (set! b (+ b 1)))
      (unless
        (and
          (ownership-product-charge!
            (&mut cells)
            limits.max-state-cells
            blocks
            places)
          (ownership-product-charge!
            (&mut cells)
            limits.max-state-cells
            places
            3)
          (ownership-product-charge!
            (&mut cells)
            limits.max-state-cells
            points
            loans)
          (ownership-product-charge!
            (&mut cells)
            limits.max-state-cells
            blocks
            loans)
          (ownership-product-charge!
            (&mut cells)
            limits.max-state-cells
            loans
            3)
          (ownership-charge! (&mut cells) limits.max-state-cells blocks)
          (ownership-charge! (&mut cells) limits.max-state-cells 1)
          ;; Three forward rows and the backward live row, plus owned offsets.
          (ownership-product-charge!
            (&mut cells)
            limits.max-state-cells
            points
            loans)
          (ownership-product-charge!
            (&mut cells)
            limits.max-state-cells
            points
            loans)
          (ownership-product-charge!
            (&mut cells)
            limits.max-state-cells
            points
            loans)
          (ownership-product-charge!
            (&mut cells)
            limits.max-state-cells
            points
            loans)
          (ownership-charge! (&mut cells) limits.max-state-cells blocks)
          (ownership-charge! (&mut cells) limits.max-state-cells 1)
          (ownership-charge! (&mut cells) limits.max-state-cells points)
          (ownership-charge! work limits.max-work cells))
        (return false))
      (set! observation.offsets (__tl_make-array i64 (+ blocks 1)))
      (set! observation.before-expiry (__tl_make-array i64 (* points loans)))
      (set! observation.before (__tl_make-array i64 (* points loans)))
      (set! observation.after (__tl_make-array i64 (* points loans)))
      (set! observation.live (__tl_make-array bool (* points loans)))
      (set! observation.failure-kinds (__tl_make-array i64 points))
      (set! points 0)
      (set! b 0)
      (while (< b blocks)
        (set! (array-ref observation.offsets b) points)
        (set!
          points
          (+ points 1 (array-length (array-ref body.blocks b).instructions)))
        (set! b (+ b 1)))
      (set! (array-ref observation.offsets blocks) points)
      (set! b 0)
      (while (< b (* points loans))
        (set!
          (array-ref observation.live b)
          (ownership-loan-live? live (/ b loans) (% b loans)))
        (set! b (+ b 1)))
      true)))

;; Rows keep one state code per loan, read from the walk's planes.
(define (ownership-observe-row!
  [observation : (&mut observation OwnershipObservation)]
  [state : (& state (__tl_dyn-array i64))]
  [loans : i64]
  [block : i64]
  [instruction : i64]
  [phase : i64]
  [work : (&mut work i64)]
  [limit : i64]) : bool
  (if (not observation.enabled?)
    true
    (let
      [row : i64
        (* (+ (array-ref observation.offsets block) instruction) loans)]
      [i : i64 0]
      (unless (ownership-charge! work limit loans) (return false))
      (while (< i loans)
        (let
          [code : i64 (ownership-loan-code state i)]
          (cond
            [(= phase 0)
              (set!
                (array-ref observation.before-expiry (+ row i))
                (ownership-loan-state-join
                  (array-ref observation.before-expiry (+ row i))
                  code))]
            [(= phase 1)
              (set!
                (array-ref observation.before (+ row i))
                (ownership-loan-state-join
                  (array-ref observation.before (+ row i))
                  code))]
            [else
              (set!
                (array-ref observation.after (+ row i))
                (ownership-loan-state-join
                  (array-ref observation.after (+ row i))
                  code))])
          (set! i (+ i 1))))
      true)))

(define (ownership-result-ok? [result : (& result OwnershipResult)]) : bool
  (match result
    [(OwnershipResult.Ok) true]
    [(OwnershipResult.Err _) false]))

;; Continue only semantic failures in diagnostic mode. The checked result is
;; never discarded: the first failure is returned after fixed-point completion.
;; Diagnostic allocations are charged too; at most one just-created error can
;; cross the budget boundary before inspection stops.
(define (ownership-record-result!
  [result : OwnershipResult]
  [observation : (&mut observation OwnershipObservation)]
  [first : (&mut first OwnershipResult)]
  [work : (&mut work i64)]
  [limit : i64]) : OwnershipResult
  (match result
    [(OwnershipResult.Ok) OwnershipResult.Ok]
    [(OwnershipResult.Err error-box)
      ;; A semantic failure is recorded and the walk continues with the
      ;; conservative continuation, so the final states (and the `RequireEmpty`
      ;; sweep) are complete; only an inspection keeps per-point tables.
      (let
        [error : (& error-box OwnershipFailure) (& (deref error-box))]
        (if (match (& error.kind)
          [(or (OwnershipFailureKind.Loan) (OwnershipFailureKind.Uninitialized)
               (OwnershipFailureKind.Cleanup))
            true]
          [_ false])
          (begin
            (when
              observation.enabled?
              (unless
                (and
                  (ownership-source-charge! work limit (& error.source))
                  (ownership-charge!
                    work
                    limit
                    (string.string-length (& error.message))))
                (let
                  [updated : OwnershipFailure (deref error-box)]
                  (set! updated.kind OwnershipFailureKind.Resource)
                  (set!
                    updated.message
                    "ownership observation diagnostics budget exhausted")
                  (return (OwnershipResult.Err (box updated)))))
              (unless
                (and
                  (ownership-index?
                    error.block
                    (- (array-length observation.offsets) 1))
                  (>= error.instruction 0)
                  (<
                    error.instruction
                    (-
                      (array-ref observation.offsets (+ error.block 1))
                      (array-ref observation.offsets error.block))))
                (let
                  [updated : OwnershipFailure (deref error-box)]
                  (set! updated.kind OwnershipFailureKind.Structural)
                  (set! updated.message "invalid diagnostic observation point")
                  (return (OwnershipResult.Err (box updated)))))
              (let
                [point : i64
                  (+
                    (array-ref observation.offsets error.block)
                    error.instruction)]
                [kind : i64
                  (match (& error.kind)
                    [(OwnershipFailureKind.Uninitialized) 1]
                    [(OwnershipFailureKind.Loan) 2]
                    [(OwnershipFailureKind.Cleanup) 4]
                    [_ 0])]
                (set!
                  (array-ref observation.failure-kinds point)
                  (bit-or (array-ref observation.failure-kinds point) kind))))
            (let
              [empty? : bool (ownership-result-ok? (& (deref first)))]
              (when empty? (set! (deref first) (OwnershipResult.Err error-box))))
            OwnershipResult.Ok)
          (OwnershipResult.Err error-box)))]))

;; Whether `error` comes before the recorded failure in `first` (block, then
;; instruction), or nothing is recorded.
(define (ownership-failure-earlier?
  [error : (& error OwnershipFailure)]
  [first : (& first OwnershipResult)]) : bool
  (match first
    [(OwnershipResult.Ok) true]
    [(OwnershipResult.Err prior-box)
      (let
        [prior : (& prior-box OwnershipFailure) (& (deref prior-box))]
        (or
          (< error.block prior.block)
          (and
            (= error.block prior.block)
            (< error.instruction prior.instruction))))]))

;; A `RequireEmpty` failure found by the sweep is reported in place of the
;; walk's first failure when it comes earlier.
(define (ownership-record-earlier!
  [found : OwnershipResult]
  [first : (&mut first OwnershipResult)]) : unit
  (match found
    [(OwnershipResult.Ok) unit]
    [(OwnershipResult.Err error)
      (when
        (ownership-failure-earlier? (& (deref error)) first)
        (set! (deref first) (OwnershipResult.Err error)))]))

(define (ownership-check-recording
  [body : (& body OwnershipBody)]
  [limits : OwnershipLimits]
  [observation : (&mut observation OwnershipObservation)]
  [validate? : bool]) : OwnershipResult
  (let
    [first-failure : OwnershipResult OwnershipResult.Ok]
    ;; The first loan conflict an Invalidate raises (`ownership-defer-loan!`).
    [deferred : OwnershipResult OwnershipResult.Ok]
    [walked : OwnershipResult
      (ownership-check-walk
        body
        limits
        observation
        (&mut first-failure)
        (&mut deferred)
        validate?)]
    (match first-failure
      [(OwnershipResult.Err error)
        (ownership-prefer-deferred body error (& deferred))]
      [(OwnershipResult.Ok)
        (match walked
          [(OwnershipResult.Err error) (OwnershipResult.Err error)]
          [(OwnershipResult.Ok) deferred])])))

(define (ownership-check-walk
  [body : (& body OwnershipBody)]
  [limits : OwnershipLimits]
  [observation : (&mut observation OwnershipObservation)]
  [first-failure : (&mut first-failure OwnershipResult)]
  [deferred : (&mut deferred OwnershipResult)]
  [validate? : bool]) : OwnershipResult
  (match (if validate?
    (ownership-validate body limits)
    (ownership-validate-limits body limits))
    [(OwnershipResult.Err error) (OwnershipResult.Err error)]
    [(OwnershipResult.Ok)
      (let
        [blocks : i64 (array-length body.blocks)]
        [places : i64 (array-length body.places)]
        [words : i64 (ownership-state-words (array-length body.places))]
        [loans : i64 (array-length body.loans)]
        [work : i64 0]
        [place-index : OwnershipPlaceIndex
          (begin
            (unless
              (ownership-product-charge! (&mut work) limits.max-work places 6)
              (return
                (ownership-fail
                  OwnershipFailureKind.Resource
                  -1
                  -1
                  -1
                  (array-ref body.blocks body.entry.index).source
                  "ownership place index work exhausted")))
            (ownership-place-index body))]
        [liveness : OwnershipLoanLiveness
          (match (ownership-loan-liveness body limits)
            [(OwnershipLoanLivenessResult.Err error)
              (return (ownership-prefer-deferred body (box error) deferred))]
            [(OwnershipLoanLivenessResult.Ok value) value])]
        [_prepared : unit
          (unless
            (ownership-observation-prepare!
              body
              (& liveness)
              observation
              limits
              (&mut work))
            (return
              (ownership-fail
                OwnershipFailureKind.Resource
                -1
                -1
                -1
                (array-ref body.blocks body.entry.index).source
                "ownership observation budget exhausted")))]
        [inputs : (__tl_dyn-array i64) (__tl_make-array i64 (* blocks words))]
        ;; Loan states are planes (`ownership-loan-code`): a block's input
        ;; row holds planes 0-3, and the walk's state adds the exclusive plane.
        [loan-words : i64 (ownership-loan-words loans)]
        [loan-row : i64 (* 4 (ownership-loan-words loans))]
        [loan-inputs : (__tl_dyn-array i64)
          (__tl_make-array i64 (* blocks (* 4 (ownership-loan-words loans))))]
        [loan-state : (__tl_dyn-array i64)
          (__tl_make-array
            i64
            (* ownership-loan-plane-count (ownership-loan-words loans)))]
        [reached : (__tl_dyn-array bool) (__tl_make-array bool blocks)]
        [queued : (__tl_dyn-array bool) (__tl_make-array bool blocks)]
        [order : (__tl_dyn-array i64)
          (begin
            (unless
              (ownership-product-charge! (&mut work) limits.max-work blocks 4)
              (return
                (ownership-fail
                  OwnershipFailureKind.Resource
                  -1
                  -1
                  -1
                  (array-ref body.blocks body.entry.index).source
                  "ownership solver work exhausted")))
            (ownership-reverse-postorder body))]
        [state : (__tl_dyn-array i64) (__tl_make-array i64 words)]
        [inputs-ptr : (Ptr i64)
          (unsafe
            (ptr-cast (__tl_array-data inputs) : (Ptr i64)))]
        [state-ptr : (MutPtr i64)
          (unsafe
            (ptr-cast (__tl_array-data state) : (MutPtr i64)))]
        [loan-inputs-ptr : (Ptr i64)
          (unsafe
            (ptr-cast (__tl_array-data loan-inputs) : (Ptr i64)))]
        [loan-state-ptr : (MutPtr i64)
          (unsafe
            (ptr-cast (__tl_array-data loan-state) : (MutPtr i64)))]
        [live-ptr : (Ptr i64)
          (unsafe
            (ptr-cast (__tl_array-data liveness.live) : (Ptr i64)))]
        [one-word? : bool (= words 1)]
        [one-loan-word? : bool (= loan-words 1)]
        [pending : i64 1]
        [i : i64 0]
        ;; `__tl_make-array` zero-initializes `inputs`, `reached`, and `queued`.
        (while (< i places)
          (ownership-state-put!
            (&mut inputs)
            (* body.entry.index words)
            i
            (if (array-ref body.locals (array-ref body.places i).local.index).parameter?
              2
              1))
          (set! i (+ i 1)))
        (set! (array-ref reached body.entry.index) true)
        (set! i 0)
        (while (< i loans)
          (ownership-loan-bit-set!
            (&mut loan-inputs)
            (* body.entry.index loan-row)
            i
            true)
          (when
            (ownership-loan-exclusive? (& (array-ref body.loans i)))
            (ownership-loan-bit-set! (&mut loan-state) (* 4 loan-words) i true))
          (set! i (+ i 1)))
        (set! (array-ref queued body.entry.index) true)
        ;; Blocks are visited in reverse postorder, sweep after sweep, each
        ;; when its input changed (`queued`): an acyclic body is solved in
        ;; one sweep (every predecessor first), a loop in a few. A FIFO
        ;; worklist revisited nested joins once per inner arm.
        (while (> pending 0)
          (let
            [step : i64 0]
            (while (< step (array-length order))
              (let
                [block-id : i64 (array-ref order step)]
                (set! step (+ step 1))
                (when
                  (array-ref queued block-id)
                  (let
                    [block : (& body OwnershipBlock)
                      (& (array-ref body.blocks block-id))]
                    [j : i64 0]
                    [successors : (Array i64 2) (array -1 -1)]
                    (set! pending (- pending 1))
                    (set! (array-ref queued block-id) false)
                    ;; Reserve the state copy and two possible successor joins
                    ;; before any block work, including empty cyclic blocks.
                    (when
                      (not
                        (and
                          (ownership-charge!
                            (&mut work)
                            limits.max-work
                            (+ 1 (* 3 words) (* 4 loans)))
                          (ownership-terminator-charge!
                            (&mut work)
                            limits.max-work
                            (& block.terminator))))
                      (return
                        (ownership-step-exhausted
                          block-id
                          -1
                          block.source
                          "ownership solver work exhausted")))
                    (if one-word?
                      (unsafe
                        (ptr-write!
                          state-ptr
                          (ptr-read (ptr-offset inputs-ptr block-id))))
                      (let
                        [in-row : (Ptr i64)
                          (unsafe
                            (ptr-offset inputs-ptr (* block-id words)))]
                        (set! i 0)
                        (while (< i words)
                          (unsafe
                            (ptr-write!
                              (ptr-offset state-ptr i)
                              (ptr-read (ptr-offset in-row i))))
                          (set! i (+ i 1)))))
                    (when
                      (> loan-row 0)
                      (let
                        [lin-row : (Ptr i64)
                          (unsafe
                            (ptr-offset loan-inputs-ptr (* block-id loan-row)))]
                        (if one-loan-word?
                          (unsafe
                            (ptr-write! loan-state-ptr (ptr-read lin-row))
                            (ptr-write!
                              (ptr-offset loan-state-ptr 1)
                              (ptr-read (ptr-offset lin-row 1)))
                            (ptr-write!
                              (ptr-offset loan-state-ptr 2)
                              (ptr-read (ptr-offset lin-row 2)))
                            (ptr-write!
                              (ptr-offset loan-state-ptr 3)
                              (ptr-read (ptr-offset lin-row 3))))
                          (begin
                            (set! i 0)
                            (while (< i loan-row)
                              (unsafe
                                (ptr-write!
                                  (ptr-offset loan-state-ptr i)
                                  (ptr-read (ptr-offset lin-row i))))
                              (set! i (+ i 1)))))))
                    (let
                      [instr-count : i64 (array-length block.instructions)]
                      [block-offset : i64
                        (if (> loans 0)
                          (array-ref liveness.offsets block-id)
                          0)]
                      [obs? : bool observation.enabled?]
                      (while (< j instr-count)
                        (let
                          [instr : (& body OwnershipInstruction)
                            (& (array-ref block.instructions j))]
                          [op-kind : i64
                            (match (& instr.operation)
                              [(or (OwnershipOperation.MayUseLoan _ _)
                                   (OwnershipOperation.RequireEmpty _))
                                0]
                              [(or (OwnershipOperation.Read _)
                                   (OwnershipOperation.Assign _)
                                   (OwnershipOperation.Initialize _)
                                   (OwnershipOperation.Invalidate _)
                                   (OwnershipOperation.Consume _)
                                   (OwnershipOperation.Copy _ _)
                                   (OwnershipOperation.Move _ _))
                                2]
                              [(or (OwnershipOperation.Borrow _)
                                   (OwnershipOperation.Reborrow _)
                                   (OwnershipOperation.AccessThrough _ _ _))
                                3]
                              [(or (OwnershipOperation.UseLoan _)
                                   (OwnershipOperation.EndLoan _)
                                   (OwnershipOperation.KillLoans _))
                                4]
                              [_ 1])]
                          (unless
                            (ownership-charge! (&mut work) limits.max-work 1)
                            (return
                              (ownership-step-exhausted
                                block-id
                                j
                                instr.source
                                "ownership solver work exhausted")))
                          (when
                            obs?
                            (unless
                              (ownership-observe-row!
                                observation
                                (& loan-state)
                                loans
                                block-id
                                j
                                0
                                (&mut work)
                                limits.max-work)
                              (return
                                (ownership-step-exhausted
                                  block-id
                                  j
                                  block.source
                                  "ownership observation work exhausted"))))
                          (when
                            (> loans 0)
                            ;; `ownership-loan-step-charge!`
                            (unless
                              (ownership-charge!
                                (&mut work)
                                limits.max-work
                                loans)
                              (return
                                (ownership-step-exhausted
                                  block-id
                                  j
                                  instr.source
                                  "ownership loan solver work exhausted")))
                            (if one-loan-word?
                              (let
                                [active : i64
                                  (unsafe
                                    (ptr-read (ptr-offset loan-state-ptr 1)))]
                                [killed : i64
                                  (unsafe
                                    (ptr-read (ptr-offset loan-state-ptr 3)))]
                                (when
                                  (!= (bit-or active killed) 0)
                                  (let
                                    [dead : i64
                                      (bit-not
                                        (unsafe
                                          (ptr-read
                                            (ptr-offset
                                              live-ptr
                                              (+ block-offset j)))))]
                                    [gone : i64 (bit-and active dead)]
                                    [gone-killed : i64 (bit-and killed dead)]
                                    (when
                                      (!= (bit-or gone gone-killed) 0)
                                      (unsafe
                                        (ptr-write!
                                          (ptr-offset loan-state-ptr 1)
                                          (bit-xor active gone))
                                        (ptr-write!
                                          (ptr-offset loan-state-ptr 3)
                                          (bit-xor killed gone-killed))
                                        (ptr-write!
                                          (ptr-offset loan-state-ptr 2)
                                          (bit-or
                                            (ptr-read
                                              (ptr-offset loan-state-ptr 2))
                                            (bit-or gone gone-killed))))))))
                              (ownership-loan-expire-row!
                                (&mut loan-state)
                                (& liveness)
                                (+ block-offset j)))
                            (when
                              obs?
                              (unless
                                (ownership-observe-row!
                                  observation
                                  (& loan-state)
                                  loans
                                  block-id
                                  j
                                  1
                                  (&mut work)
                                  limits.max-work)
                                (return
                                  (ownership-step-exhausted
                                    block-id
                                    j
                                    block.source
                                    "ownership observation work exhausted"))))
                            ;; Skip loan step on loan-noop ops, and on plain place
                            ;; accesses when no loan is active or killed.
                            (when
                              (or
                                (>= op-kind 3)
                                (and
                                  (= op-kind 2)
                                  (or
                                    (not one-loan-word?)
                                    (unsafe
                                      (!=
                                        (bit-or
                                          (ptr-read
                                            (ptr-offset loan-state-ptr 1))
                                          (ptr-read
                                            (ptr-offset loan-state-ptr 3)))
                                        0)))))
                              (let
                                [loan-res : OwnershipResult
                                  (ownership-loan-step!
                                    body
                                    (&mut loan-state)
                                    (& liveness)
                                    (+ block-offset j 1)
                                    instr
                                    block-id
                                    j
                                    (&mut work)
                                    limits.max-work)]
                                (unless
                                  (ownership-result-ok? (& loan-res))
                                  (match (ownership-record-result!
                                    ;; An Invalidate's conflict is deferred before
                                    ;; it could be recorded (`ownership-defer-loan!`).
                                    (ownership-defer-loan!
                                      loan-res
                                      deferred
                                      first-failure
                                      (ownership-invalidate? instr))
                                    observation
                                    first-failure
                                    (&mut work)
                                    limits.max-work)
                                    [(OwnershipResult.Err error)
                                      (return
                                        (ownership-prefer-deferred
                                          body
                                          error
                                          deferred))]
                                    [(OwnershipResult.Ok) unit])))))
                          ;; Skip place transfer on RequireEmpty, MayUseLoan,
                          ;; UseLoan, EndLoan, and KillLoans (all no-ops on places).
                          (when
                            (and (> op-kind 0) (< op-kind 4))
                            (let
                              [step-res : OwnershipResult
                                (ownership-transfer-indexed!
                                  body
                                  (& place-index)
                                  (&mut state)
                                  instr
                                  block-id
                                  j
                                  (&mut work)
                                  limits.max-work)]
                              (unless
                                (ownership-result-ok? (& step-res))
                                (match (ownership-record-result!
                                  step-res
                                  observation
                                  first-failure
                                  (&mut work)
                                  limits.max-work)
                                  [(OwnershipResult.Err error)
                                    (return
                                      (ownership-prefer-deferred
                                        body
                                        error
                                        deferred))]
                                  [(OwnershipResult.Ok) unit]))))
                          (when
                            obs?
                            (unless
                              (ownership-observe-row!
                                observation
                                (& loan-state)
                                loans
                                block-id
                                j
                                2
                                (&mut work)
                                limits.max-work)
                              (return
                                (ownership-step-exhausted
                                  block-id
                                  j
                                  block.source
                                  "ownership observation work exhausted")))))
                        (set! j (+ j 1))))
                    (unless
                      (or
                        (not observation.enabled?)
                        (ownership-observe-row!
                          observation
                          (& loan-state)
                          loans
                          block-id
                          j
                          0
                          (&mut work)
                          limits.max-work))
                      (return
                        (ownership-step-exhausted
                          block-id
                          j
                          block.source
                          "ownership observation work exhausted")))
                    (when
                      (> loans 0)
                      (ownership-loan-expire-row!
                        (&mut loan-state)
                        (& liveness)
                        (+ (array-ref liveness.offsets block-id) j)))
                    (unless
                      (or
                        (not observation.enabled?)
                        (ownership-observe-row!
                          observation
                          (& loan-state)
                          loans
                          block-id
                          j
                          1
                          (&mut work)
                          limits.max-work))
                      (return
                        (ownership-step-exhausted
                          block-id
                          j
                          block.source
                          "ownership observation work exhausted")))
                    (match (& block.terminator)
                      [(OwnershipTerminator.Goto target)
                        (set! (array-ref successors 0) target.index)]
                      [(OwnershipTerminator.Branch condition yes no)
                        (when
                          (and
                            (> loans 0)
                            (not
                              (ownership-loan-step-charge!
                                (&mut work)
                                limits.max-work
                                places
                                loans)))
                          (return
                            (ownership-step-exhausted
                              block-id
                              j
                              block.source
                              "ownership loan terminator work exhausted")))
                        (match (ownership-record-result!
                          (ownership-loan-access
                            body
                            (& liveness)
                            (& loan-state)
                            condition.index
                            -1
                            false
                            block-id
                            j
                            (& block.source)
                            (&mut work)
                            limits.max-work)
                          observation
                          first-failure
                          (&mut work)
                          limits.max-work)
                          [(OwnershipResult.Err error)
                            (return
                              (ownership-prefer-deferred body error deferred))]
                          [(OwnershipResult.Ok) unit])
                        (unless
                          (ownership-state-readable?
                            (ownership-state-get (& state) 0 condition.index))
                          (match (ownership-record-result!
                            (ownership-read
                              (& state)
                              (& condition)
                              block-id
                              j
                              (& block.source))
                            observation
                            first-failure
                            (&mut work)
                            limits.max-work)
                            [(OwnershipResult.Err error)
                              (return
                                (ownership-prefer-deferred body error deferred))]
                            [(OwnershipResult.Ok) unit]))
                        (set! (array-ref successors 0) yes.index)
                        (set! (array-ref successors 1) no.index)]
                      [(OwnershipTerminator.Return operands)
                        (let
                          [k : i64 0]
                          (while (< k (array-length operands.items))
                            (begin
                              (when
                                (and
                                  (> loans 0)
                                  (not
                                    (ownership-loan-step-charge!
                                      (&mut work)
                                      limits.max-work
                                      places
                                      loans)))
                                (return
                                  (ownership-step-exhausted
                                    block-id
                                    j
                                    block.source
                                    "ownership loan terminator work exhausted")))
                              (match (ownership-record-result!
                                (ownership-loan-access
                                  body
                                  (& liveness)
                                  (& loan-state)
                                  (array-ref operands.items k).index
                                  -1
                                  false
                                  block-id
                                  j
                                  (& block.source)
                                  (&mut work)
                                  limits.max-work)
                                observation
                                first-failure
                                (&mut work)
                                limits.max-work)
                                [(OwnershipResult.Err error)
                                  (return
                                    (ownership-prefer-deferred
                                      body
                                      error
                                      deferred))]
                                [(OwnershipResult.Ok) unit])
                              (match (ownership-record-result!
                                (ownership-read
                                  (& state)
                                  (& (array-ref operands.items k))
                                  block-id
                                  j
                                  (& block.source))
                                observation
                                first-failure
                                (&mut work)
                                limits.max-work)
                                [(OwnershipResult.Err error)
                                  (return
                                    (ownership-prefer-deferred
                                      body
                                      error
                                      deferred))]
                                [(OwnershipResult.Ok) unit])
                              (set! k (+ k 1)))))]
                      [(OwnershipTerminator.ReturnOwned _)
                        (return
                          (ownership-unelaborated block-id j (& block.source)))]
                      [(OwnershipTerminator.Abort) unit]
                      [(OwnershipTerminator.Unsupported reason)
                        (return
                          (ownership-fail
                            OwnershipFailureKind.Unsupported
                            block-id
                            j
                            -1
                            block.source
                            (string.copy reason)))])
                    (unless
                      (or
                        (not observation.enabled?)
                        (ownership-observe-row!
                          observation
                          (& loan-state)
                          loans
                          block-id
                          j
                          2
                          (&mut work)
                          limits.max-work))
                      (return
                        (ownership-step-exhausted
                          block-id
                          j
                          block.source
                          "ownership observation work exhausted")))
                    (set! j 0)
                    (while (< j 2)
                      (let
                        [target : i64 (array-ref successors j)]
                        (when
                          (>= target 0)
                          (let
                            [changed? : bool (not (array-ref reached target))]
                            [dst-row : (MutPtr i64)
                              (unsafe
                                (ptr-offset
                                  (__tl_array-data inputs)
                                  (* target words)))]
                            (set! i 0)
                            (while (< i words)
                              (let
                                [prior : i64
                                  (unsafe
                                    (ptr-read (ptr-offset dst-row i)))]
                                [joined : i64
                                  (ownership-state-join
                                    prior
                                    (unsafe
                                      (ptr-read (ptr-offset state-ptr i))))]
                                (when
                                  (!= joined prior)
                                  (unsafe
                                    (ptr-write! (ptr-offset dst-row i) joined))
                                  (set! changed? true))
                                (set! i (+ i 1))))
                            (set! i 0)
                            (while (< i loan-row)
                              (let
                                [cell : i64 (+ (* target loan-row) i)]
                                [prior : i64 (array-ref loan-inputs cell)]
                                [joined : i64
                                  (ownership-loan-state-join
                                    prior
                                    (array-ref loan-state i))]
                                (when
                                  (!= prior joined)
                                  (set! (array-ref loan-inputs cell) joined)
                                  (set! changed? true))
                                (set! i (+ i 1))))
                            (set! (array-ref reached target) true)
                            (when
                              (and changed? (not (array-ref queued target)))
                              (set! pending (+ pending 1))
                              (set! (array-ref queued target) true))))
                        (set! j (+ j 1))))))))))
        (match (ownership-require-empty-sweep!
          body
          (& place-index)
          (& inputs)
          (& reached)
          (&mut state)
          observation
          first-failure
          (&mut work)
          limits.max-work)
          [(OwnershipResult.Err error)
            (return (ownership-prefer-deferred body error deferred))]
          [(OwnershipResult.Ok) unit])
        (set! observation.complete? true)
        OwnershipResult.Ok)]))

;; A loan conflict an Invalidate raises waits for the walk to finish: an
;; uninitialized use anywhere in the body is reported first. Invalidating an arena's values also ends the references into them,
;; so a later use of such a reference is the use of a moved value, as the
;; legacy move checker (which ran before the borrow checker) reported it.
(define (ownership-defer-loan!
  [result : OwnershipResult]
  [deferred : (&mut deferred OwnershipResult)]
  [first : (& first OwnershipResult)]
  [invalidate? : bool]) : OwnershipResult
  (match result
    [(OwnershipResult.Err error-box)
      (let
        [error : (& error-box OwnershipFailure) (& (deref error-box))]
        (match (& error.kind)
          [(OwnershipFailureKind.Loan)
            (if (not invalidate?)
              (OwnershipResult.Err error-box)
              (begin
                ;; Only a conflict before the walk's first failure is deferred:
                ;; the walk continues past a failure only to finish the states.
                (when
                  (and
                    (ownership-result-ok? (& (deref deferred)))
                    (ownership-result-ok? first))
                  (set! (deref deferred) (OwnershipResult.Err error-box)))
                OwnershipResult.Ok))]
          [_ (OwnershipResult.Err error-box)]))]
    [(OwnershipResult.Ok) OwnershipResult.Ok]))

;; An uninitialized use of a reference holding the deferred conflict's loan
;; supersedes it (the use is preceded by its MayUseLoan of that loan), and so
;; does a `RequireEmpty` failure earlier in the conflict's own block; any
;; other failure is reported after the earlier conflict.
(define (ownership-prefer-deferred
  [body : (& body OwnershipBody)]
  [error-box : (Box OwnershipFailure)]
  [deferred : (& deferred OwnershipResult)]) : OwnershipResult
  (match deferred
    [(OwnershipResult.Err first-box)
      (let
        [error : (& error-box OwnershipFailure) (& (deref error-box))]
        [first : (& first-box OwnershipFailure) (& (deref first-box))]
        (if (or
          (and
            (match (& error.kind)
              [(OwnershipFailureKind.Uninitialized) true]
              [_ false])
            (ownership-demands-loan-before?
              body
              error.block
              error.instruction
              first.loan
              first.conflicting-loan))
          ;; A check made once the states are final (`RequireEmpty`) that
          ;; comes before the conflict in its block is the earlier failure.
          (and
            (match (& error.kind)
              [(OwnershipFailureKind.Cleanup) true]
              [_ false])
            (= error.block first.block)
            (>= error.instruction 0)
            (< error.instruction first.instruction)))
          (OwnershipResult.Err error-box)
          (OwnershipResult.Err
            (box
              ;; Only loan conflicts are deferred.
              (OwnershipFailure
                OwnershipFailureKind.Loan
                first.block
                first.instruction
                first.place
                first.loan
                first.conflicting-loan
                (ownership-source-copy (& first.source))
                (string.copy (& first.message)))))))]
    [(OwnershipResult.Ok) (OwnershipResult.Err error-box)]))

;; Whether the loan uses immediately before (block, instruction) include
;; `loan` or `other`.
(define (ownership-demands-loan-before?
  [body : (& body OwnershipBody)]
  [block : i64]
  [instruction : i64]
  [loan : i64]
  [other : i64]) : bool
  (if (not (ownership-index? block (array-length body.blocks)))
    false
    (let
      [instructions : (& body (__tl_dyn-array OwnershipInstruction))
        (& (array-ref body.blocks block).instructions)]
      [index : i64
        (if (> instruction (array-length instructions))
          (array-length instructions)
          instruction)]
      [found : bool false]
      [scanning : bool true]
      (while (and scanning (not found) (> index 0))
        (set! index (- index 1))
        (match (& (array-ref instructions index).operation)
          [(or (OwnershipOperation.MayUseLoan used _)
               (OwnershipOperation.UseLoan used))
            (when
              (or (= used.index loan) (= used.index other))
              (set! found true))]
          [_ (set! scanning false)]))
      found)))

(define (ownership-invalidate? [instr : (& instr OwnershipInstruction)]) : bool
  (match (& instr.operation)
    [(OwnershipOperation.Invalidate _) true]
    [_ false]))

(define (ownership-require-empty? [instr : (& instr OwnershipInstruction)]) : bool
  (match (& instr.operation)
    [(OwnershipOperation.RequireEmpty _) true]
    [_ false]))

;; Check every `RequireEmpty` against the solved states: each reached block is
;; replayed from its final entry state.
;; Whether a block holds a `RequireEmpty` check.
(define (ownership-block-requires-empty? [block : (& block OwnershipBlock)]) : bool
  (let
    [j : i64 0]
    [found : bool false]
    (while (and (not found) (< j (array-length block.instructions)))
      (when
        (ownership-require-empty? (& (array-ref block.instructions j)))
        (set! found true))
      (set! j (+ j 1)))
    found))

(define (ownership-require-empty-sweep!
  [body : (& body OwnershipBody)]
  [places : (& places OwnershipPlaceIndex)]
  [inputs : (& inputs (__tl_dyn-array i64))]
  [reached : (& reached (__tl_dyn-array bool))]
  [state : (&mut state (__tl_dyn-array i64))]
  [observation : (&mut observation OwnershipObservation)]
  [first : (&mut first OwnershipResult)]
  [work : (&mut work i64)]
  [limit : i64]) : OwnershipResult
  (let
    [count : i64 (ownership-state-words (array-length body.places))]
    [block-id : i64 0]
    (while (< block-id (array-length body.blocks))
      ;; Only a block with a `RequireEmpty` has a check to replay: every
      ;; block starts again from its final input row.
      (when
        (and
          (array-ref reached block-id)
          (ownership-block-requires-empty? (& (array-ref body.blocks block-id))))
        (let
          [block : (& body OwnershipBlock) (& (array-ref body.blocks block-id))]
          [i : i64 0]
          [j : i64 0]
          (unless
            (ownership-charge! work limit count)
            (return
              (ownership-step-exhausted
                block-id
                -1
                block.source
                "ownership solver work exhausted")))
          (while (< i count)
            (set!
              (array-ref state i)
              (array-ref inputs (+ (* block-id count) i)))
            (set! i (+ i 1)))
          (while (< j (array-length block.instructions))
            (let
              [instr : (& body OwnershipInstruction)
                (& (array-ref block.instructions j))]
              (unless
                (ownership-charge! work limit 1)
                (return
                  (ownership-step-exhausted
                    block-id
                    j
                    instr.source
                    "ownership solver work exhausted")))
              (match (if (ownership-require-empty? instr)
                (let
                  [found : OwnershipResult OwnershipResult.Ok]
                  (match (ownership-record-result!
                    (ownership-initialization-check body state instr block-id j)
                    observation
                    (&mut found)
                    work
                    limit)
                    [(OwnershipResult.Err error) (OwnershipResult.Err error)]
                    [(OwnershipResult.Ok)
                      (ownership-record-earlier! found first)
                      OwnershipResult.Ok]))
                (ownership-initialization-effects!
                  body
                  places
                  state
                  instr
                  block-id
                  j
                  work
                  limit))
                [(OwnershipResult.Err error)
                  (return (OwnershipResult.Err error))]
                [(OwnershipResult.Ok) unit])
              (set! j (+ j 1))))))
      (set! block-id (+ block-id 1)))
    OwnershipResult.Ok))

;; Full structural `ownership-validate` runs when `validate?`; otherwise only
;; the `ownership-validate-limits` budget guard, which suffices for a body the
;; normalizer built (`--verify-ir` restores full validation there): its ids all
;; come from the normalizer's own appenders, it never builds an `Unsupported`
;; operation or terminator, and it has no cleanup metadata. A body with cleanup
;; metadata is always fully validated by `ownership-cleanup-expand`.
(define (ownership-check-validated
  [body : (& body OwnershipBody)]
  [limits : OwnershipLimits]
  [validate? : bool]) : OwnershipResult
  (if (and
    (= (array-length body.cleanups) 0)
    (= (array-length body.obligations) 0))
    (let
      [observation : OwnershipObservation (ownership-observation-new false)]
      (ownership-check-recording body limits (&mut observation) validate?))
    (match (ownership-cleanup-expand body limits)
      [(OwnershipCleanupExpansionResult.Err error) (OwnershipResult.Err error)]
      [(OwnershipCleanupExpansionResult.Ok expanded)
        (let
          [observation : OwnershipObservation (ownership-observation-new false)]
          (ownership-cleanup-remap-result
            body
            (& expanded.origins)
            (ownership-check-recording
              (& expanded.body)
              expanded.remaining
              (&mut observation)
              true)))])))

;; Hand-built IR is always fully validated.
(define (ownership-check
  [body : (& body OwnershipBody)]
  [limits : OwnershipLimits]) : OwnershipResult
  (ownership-check-validated body limits true))

(define (ownership-inspect
  [body : (& body OwnershipBody)]
  [limits : OwnershipLimits]) : OwnershipInspection
  (if (and
    (= (array-length body.cleanups) 0)
    (= (array-length body.obligations) 0))
    (let
      [observation : OwnershipObservation (ownership-observation-new true)]
      [result : OwnershipResult
        (ownership-check-recording body limits (&mut observation) true)]
      (OwnershipInspection result observation))
    (let
      [checked : OwnershipCleanupChecked
        (ownership-cleanup-checked body limits)]
      checked.inspection)))

;; Cleanup elaboration preserves the canonical place/loan graph and lowers only
;; checked scope operations. Sources on generated instructions retain their
;; original point; actions are a static schedule, never a worklist-visit log.
(defstruct OwnershipCleanupAction
  (block i64)
  (instruction i64)
  (place OwnershipPlaceId)
  (cleanup OwnershipCleanupId))

(defstruct OwnershipCleanupInspection
  (result OwnershipResult)
  (complete? bool)
  (actions (__tl_dyn-array OwnershipCleanupAction))
  (offsets (__tl_dyn-array i64))
  (failure-kinds (__tl_dyn-array i64)))

(defstruct OwnershipScopePlan
  (offsets (__tl_dyn-array i64))
  (tops (__tl_dyn-array i64))
  (errors (__tl_dyn-array i64))
  ;; 0 absent, 1 under construction, 2 lexically bound.
  (phases (__tl_dyn-array i64)))

(defenum OwnershipScopePlanResult
  (Ok OwnershipScopePlan)
  (Err (Box OwnershipFailure)))

(define (ownership-cleanup-metadata
  [body : (& body OwnershipBody)]
  [limits : OwnershipLimits]
  [work : (&mut work i64)]
  [cells : (&mut cells i64)]) : OwnershipResult
  (let
    [count : i64 (array-length body.cleanups)]
    [owners : i64 (array-length body.obligations)]
    [fallback : OwnershipSource
      (OwnershipSource
        (ownership-placeholder-path ownership-path-cleanup-placeholder-id)
        1
        1
        (ownership-expansion-none))]
    [i : i64 0]
    [canonical : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    [present : (__tl_dyn-array bool) (__tl_make-array bool 0)]
    (when (and (= count 0) (= owners 0)) (return OwnershipResult.Ok))
    (unless
      (and
        (ownership-charge!
          cells
          limits.max-state-cells
          (array-length body.types))
        (ownership-charge!
          cells
          limits.max-state-cells
          (array-length body.places))
        (ownership-charge! cells limits.max-state-cells owners)
        (ownership-charge! work limits.max-work (array-length body.types))
        (ownership-charge! work limits.max-work (array-length body.places)))
      (return
        (ownership-exhausted
          -1
          fallback
          "ownership cleanup metadata state budget exhausted")))
    (set! canonical (__tl_make-array i64 (array-length body.types)))
    (set! present (__tl_make-array bool (array-length body.places)))
    (while (< i (array-length canonical))
      (set! (array-ref canonical i) -1)
      (set! i (+ i 1)))
    (set! i 0)
    (when
      (or (> count limits.max-nodes) (> owners limits.max-nodes))
      (return
        (ownership-exhausted
          -1
          fallback
          "ownership cleanup metadata exceeds limits")))
    ;; Validate every identity before following any contract reference.
    (while (< i count)
      (let
        [cleanup : (& body OwnershipCleanup) (& (array-ref body.cleanups i))]
        (unless
          (ownership-source-charge! work limits.max-work (& cleanup.source))
          (return
            (ownership-exhausted
              -1
              fallback
              "ownership cleanup validation work exhausted")))
        (unless
          (and
            (ownership-type-id? body (& cleanup.type))
            (ownership-source-valid? (& cleanup.source)))
          (return
            (ownership-malformed
              -1
              cleanup.source
              "invalid cleanup type or source")))
        (when
          cleanup.type-owned?
          (when
            (or
              (array-ref body.types cleanup.type.index).copy?
              (>= (array-ref canonical cleanup.type.index) 0))
            (return
              (ownership-malformed
                -1
                cleanup.source
                "type-owned cleanup requires one canonical MoveOnly contract")))
          (set! (array-ref canonical cleanup.type.index) i))
        (set! i (+ i 1))))
    (set! i 0)
    (while (< i (array-length body.types))
      (match (& (array-ref body.types i).kind)
        [(OwnershipTypeKind.Product fields)
          (let
            [j : i64 0]
            (while (< j (array-length fields.items))
              (unless
                (ownership-charge! work limits.max-work 1)
                (return
                  (ownership-exhausted
                    -1
                    fallback
                    "ownership aggregate contract work exhausted")))
              (when
                (and
                  (>= (array-ref canonical (array-ref fields.items j).index) 0)
                  (< (array-ref canonical i) 0))
                (return
                  (ownership-malformed
                    -1
                    fallback
                    "ordinary aggregate cannot contain a type-owned field")))
              (set! j (+ j 1))))]
        [_ unit])
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i count)
      (let
        [cleanup : (& body OwnershipCleanup) (& (array-ref body.cleanups i))]
        (match (& cleanup.kind)
          [(OwnershipCleanupKind.Intrinsic)
            (match (& (array-ref body.types cleanup.type.index).kind)
              [(OwnershipTypeKind.Product _)
                (return
                  (ownership-fail
                    OwnershipFailureKind.Unsupported
                    -1
                    -1
                    -1
                    cleanup.source
                    "intrinsic cleanup currently supports scalar resources only"))]
              [_ unit])]
          [(OwnershipCleanupKind.Product fields)
            (match (& (array-ref body.types cleanup.type.index).kind)
              [(OwnershipTypeKind.Product types)
                (let
                  [j : i64 0]
                  [last : i64 -1]
                  (when
                    (> (array-length fields.items) limits.max-nodes)
                    (return
                      (ownership-exhausted
                        -1
                        cleanup.source
                        "ownership cleanup field budget exhausted")))
                  (while (< j (array-length fields.items))
                    (let
                      [field : (& fields OwnershipCleanupField)
                        (& (array-ref fields.items j))]
                      (unless
                        (ownership-charge! work limits.max-work 1)
                        (return
                          (ownership-exhausted
                            -1
                            cleanup.source
                            "ownership cleanup validation work exhausted")))
                      (unless
                        (and
                          (> field.ordinal last)
                          (ownership-index?
                            field.ordinal
                            (array-length types.items))
                          (ownership-cleanup-id? body (& field.cleanup))
                          (=
                            (array-ref body.cleanups field.cleanup.index).type.index
                            (array-ref types.items field.ordinal).index))
                        (return
                          (ownership-malformed
                            -1
                            cleanup.source
                            "invalid cleanup field contract or declaration order")))
                      (set! last field.ordinal)
                      (set! j (+ j 1))))
                  (set! j 0)
                  (let
                    [k : i64 0]
                    (while (< j (array-length types.items))
                      (unless
                        (ownership-charge! work limits.max-work 1)
                        (return
                          (ownership-exhausted
                            -1
                            cleanup.source
                            "ownership cleanup completeness work exhausted")))
                      (let
                        [required : i64
                          (array-ref canonical (array-ref types.items j).index)]
                        [actual : i64
                          (if (and
                            (< k (array-length fields.items))
                            (= (array-ref fields.items k).ordinal j))
                            (array-ref fields.items k).cleanup.index
                            -1)]
                        (when
                          (and (>= required 0) (!= actual required))
                          (return
                            (ownership-malformed
                              -1
                              cleanup.source
                              "product omits or substitutes an owned field cleanup")))
                        (when (>= actual 0) (set! k (+ k 1))))
                      (set! j (+ j 1)))))]
              [_
                (return
                  (ownership-malformed
                    -1
                    cleanup.source
                    "product cleanup requires a product type"))])])
        (set! i (+ i 1))))
    (set! i 0)
    (while (< i owners)
      (let
        [owner : (& body OwnershipObligation)
          (& (array-ref body.obligations i))]
        (unless
          (ownership-source-charge! work limits.max-work (& owner.source))
          (return
            (ownership-exhausted
              -1
              fallback
              "ownership obligation validation work exhausted")))
        (unless
          (and
            (ownership-place-id? body (& owner.place))
            (ownership-cleanup-id? body (& owner.cleanup))
            (ownership-source-valid? (& owner.source))
            (ownership-root? (& (array-ref body.places owner.place.index)))
            (not
              (array-ref
                body.locals
                (array-ref body.places owner.place.index).local.index).parameter?)
            (=
              (array-ref body.cleanups owner.cleanup.index).type.index
              (array-ref body.places owner.place.index).type.index)
            (match (& owner.parent)
              [(OwnershipObligationParent.Root) true]
              [(OwnershipObligationParent.Parent parent)
                (and
                  (ownership-obligation-id? body (& parent))
                  (!= parent.index i))]))
          (return
            (ownership-malformed
              i
              owner.source
              "invalid obligation identity, root, or contract")))
        (when
          (and
            (>=
              (array-ref
                canonical
                (array-ref body.places owner.place.index).type.index)
              0)
            (!=
              (array-ref
                canonical
                (array-ref body.places owner.place.index).type.index)
              owner.cleanup.index))
          (return
            (ownership-malformed
              owner.place.index
              owner.source
              "obligation substitutes the type's declared cleanup contract")))
        (set! (array-ref present owner.place.index) true)
        ;; Copy values may have explicit With cleanup. This standalone
        ;; type-owned slice has not yet represented that separate contract.
        (when
          (array-ref
            body.types
            (array-ref body.places owner.place.index).type.index).copy?
          (return
            (ownership-fail
              OwnershipFailureKind.Unsupported
              -1
              -1
              owner.place.index
              owner.source
              "explicit cleanup on Copy bindings requires a separate contract")))
        (when
          (> (array-length owner.retained) limits.max-nodes)
          (return
            (ownership-exhausted
              i
              owner.source
              "ownership retained operand budget exhausted")))
        (let
          [j : i64 0]
          (while (< j (array-length owner.retained))
            (unless
              (ownership-charge! work limits.max-work 1)
              (return
                (ownership-exhausted
                  i
                  owner.source
                  "ownership retained operand work exhausted")))
            (unless
              (match (& (array-ref owner.retained j))
                [(OwnershipCleanupUse.Read place)
                  (ownership-place-id? body (& place))]
                [(OwnershipCleanupUse.Through loan place)
                  (and
                    (ownership-loan-id? body (& loan))
                    (ownership-place-id? body (& place))
                    (let
                      [contained : i64
                        (ownership-descendant-charged
                          body
                          place.index
                          (array-ref body.loans loan.index).place.index
                          work
                          limits.max-work)]
                      (when
                        (< contained 0)
                        (return
                          (ownership-exhausted
                            i
                            owner.source
                            "ownership retained operand ancestry work exhausted")))
                      (= contained 1)))])
              (return
                (ownership-malformed
                  i
                  owner.source
                  "invalid retained cleanup operand")))
            (set! j (+ j 1))))
        (set! i (+ i 1))))
    (set! i 0)
    (while (< i (array-length body.places))
      (unless
        (ownership-charge! work limits.max-work 1)
        (return
          (ownership-exhausted
            i
            fallback
            "ownership root contract work exhausted")))
      (when
        (and
          (ownership-root? (& (array-ref body.places i)))
          (>= (array-ref canonical (array-ref body.places i).type.index) 0))
        (when
          (array-ref body.locals (array-ref body.places i).local.index).parameter?
          (return
            (ownership-fail
              OwnershipFailureKind.Unsupported
              -1
              -1
              i
              (array-ref body.places i).source
              "type-owned parameter obligations are not represented")))
        (unless
          (array-ref present i)
          (return
            (ownership-fail
              OwnershipFailureKind.Structural
              -1
              -1
              i
              (array-ref body.places i).source
              "type-owned root has no declared cleanup obligation"))))
      (set! i (+ i 1)))
    ;; Parent identities are arbitrary table indices. Cycle detection uses a
    ;; bounded color walk rather than assigning lexical meaning to ID order.
    (unless
      (and
        (ownership-charge! work limits.max-work owners)
        (<= owners limits.max-state-cells))
      (return
        (ownership-exhausted
          -1
          fallback
          "ownership scope parent budget exhausted")))
    (let
      [colors : (__tl_dyn-array i64) (__tl_make-array i64 owners)]
      (set! i 0)
      (while (< i owners)
        (let
          [cursor : i64 i]
          (while (and (>= cursor 0) (= (array-ref colors cursor) 0))
            (unless
              (ownership-charge! work limits.max-work 1)
              (return
                (ownership-exhausted
                  i
                  fallback
                  "ownership scope parent work exhausted")))
            (set! (array-ref colors cursor) 1)
            (set!
              cursor
              (ownership-obligation-parent
                (& (array-ref body.obligations cursor)))))
          (when
            (and (>= cursor 0) (= (array-ref colors cursor) 1))
            (return
              (ownership-fail
                OwnershipFailureKind.Structural
                -1
                -1
                i
                (array-ref body.obligations i).source
                "cyclic obligation parents")))
          (set! cursor i)
          (while (and (>= cursor 0) (= (array-ref colors cursor) 1))
            (unless
              (ownership-charge! work limits.max-work 1)
              (return
                (ownership-exhausted
                  i
                  fallback
                  "ownership scope parent work exhausted")))
            (set! (array-ref colors cursor) 2)
            (set!
              cursor
              (ownership-obligation-parent
                (& (array-ref body.obligations cursor)))))
          (set! i (+ i 1)))))
    OwnershipResult.Ok))

(define (ownership-source-copy [source : (& source OwnershipSource)]) : OwnershipSource
  (OwnershipSource
    (ownership-path-copy (& source.path))
    source.line
    source.column
    source.expansion))

(defmacro (ownership-scope-fail
  [kind : Expr]
  [block : Expr]
  [instruction : Expr]
  [source : Expr]
  [message : Expr]) : Expr
  `(OwnershipScopePlanResult.Err
    (box
      (OwnershipFailure
        ,kind
        ,block
        ,instruction
        -1
        -1
        -1
        (ownership-source-copy (& ,source))
        ,message))))

;; Structural scope flow has an exact state. A join cannot merge two different
;; lexical stacks and later invent a conditional destructor. Each block is
;; visited once; a subsequent incoming edge must match its complete input.
(define (ownership-scope-plan
  [body : (& body OwnershipBody)]
  [limits : OwnershipLimits]
  [work : (&mut work i64)]
  [cells : (&mut cells i64)]) : OwnershipScopePlanResult
  (let
    [blocks : i64 (array-length body.blocks)]
    [owners : i64 (array-length body.obligations)]
    [points : i64 0]
    [b : i64 0]
    (while (< b blocks)
      (unless
        (and
          (ownership-charge! work limits.max-work 1)
          (ownership-charge!
            (&mut points)
            limits.max-nodes
            (+ (array-length (array-ref body.blocks b).instructions) 1)))
        (return
          (ownership-scope-fail
            OwnershipFailureKind.Resource
            b
            -1
            (array-ref body.blocks b).source
            "ownership scope point budget exhausted")))
      (set! b (+ b 1)))
    (unless
      (and
        (ownership-product-charge! cells limits.max-state-cells points owners)
        (ownership-product-charge! cells limits.max-state-cells blocks owners)
        (ownership-product-charge! cells limits.max-state-cells blocks 5)
        (ownership-charge!
          cells
          limits.max-state-cells
          (+ (* points 2) owners 1))
        (ownership-product-charge! work limits.max-work points owners)
        (ownership-product-charge! work limits.max-work blocks owners)
        (ownership-charge!
          work
          limits.max-work
          (+ (* blocks 5) (* points 2) owners 1)))
      (return
        (ownership-scope-fail
          OwnershipFailureKind.Resource
          -1
          -1
          (array-ref body.blocks body.entry.index).source
          "ownership scope state budget exhausted")))
    (let
      [offsets : (__tl_dyn-array i64) (__tl_make-array i64 (+ blocks 1))]
      [tops : (__tl_dyn-array i64) (__tl_make-array i64 points)]
      [errors : (__tl_dyn-array i64) (__tl_make-array i64 points)]
      [phases : (__tl_dyn-array i64) (__tl_make-array i64 (* points owners))]
      [inputs : (__tl_dyn-array i64) (__tl_make-array i64 (* blocks owners))]
      [input-tops : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
      [reached : (__tl_dyn-array bool) (__tl_make-array bool blocks)]
      [queue : (__tl_dyn-array i64) (__tl_make-array i64 blocks)]
      [state : (__tl_dyn-array i64) (__tl_make-array i64 owners)]
      [head : i64 0]
      [tail : i64 1]
      [top : i64 -1]
      [position : i64 0]
      (set! b 0)
      (while (< b blocks)
        (set! (array-ref offsets b) position)
        (set!
          position
          (+ position (array-length (array-ref body.blocks b).instructions) 1))
        (set! (array-ref input-tops b) -1)
        (set! b (+ b 1)))
      (set! (array-ref offsets blocks) position)
      (set! position 0)
      (while (< position points)
        (set! (array-ref tops position) -2)
        (set! position (+ position 1)))
      (set! (array-ref queue 0) body.entry.index)
      (set! (array-ref reached body.entry.index) true)
      (while (< head tail)
        (let
          [block : i64 (array-ref queue head)]
          [instructions : (& body (__tl_dyn-array OwnershipInstruction))
            (& (array-ref body.blocks block).instructions)]
          [i : i64 0]
          [j : i64 0]
          (set! head (+ head 1))
          (set! top (array-ref input-tops block))
          (unless
            (ownership-charge! work limits.max-work owners)
            (return
              (ownership-scope-fail
                OwnershipFailureKind.Resource
                block
                -1
                (array-ref body.blocks block).source
                "ownership scope traversal work exhausted")))
          (while (< i owners)
            (set! (array-ref state i) (array-ref inputs (+ (* block owners) i)))
            (set! i (+ i 1)))
          (while (<= j (array-length instructions))
            (unless
              (ownership-charge! work limits.max-work (+ owners 1))
              (return
                (ownership-scope-fail
                  OwnershipFailureKind.Resource
                  block
                  j
                  (array-ref body.blocks block).source
                  "ownership scope traversal work exhausted")))
            (set! position (+ (array-ref offsets block) j))
            (set! (array-ref tops position) top)
            (set! i 0)
            (while (< i owners)
              (set!
                (array-ref phases (+ (* position owners) i))
                (array-ref state i))
              (set! i (+ i 1)))
            (when
              (< j (array-length instructions))
              (let
                [instr : (& instructions OwnershipInstruction)
                  (& (array-ref instructions j))]
                [owner : i64 -1]
                [action : i64 0]
                (match (& instr.operation)
                  [(OwnershipOperation.BeginConstruction id)
                    (set! owner id.index)
                    (set! action 1)]
                  [(or (OwnershipOperation.BindFresh id)
                       (OwnershipOperation.BindMove _ id))
                    (set! owner id.index)
                    (set! action 2)]
                  [(OwnershipOperation.BindComplete id)
                    (set! owner id.index)
                    (set! action 3)]
                  [(OwnershipOperation.Leave id)
                    (set! owner id.index)
                    (set! action 4)]
                  [(OwnershipOperation.Cleanup id _)
                    (set! owner id.index)
                    (set! action 5)]
                  [_ unit])
                (when
                  (> action 0)
                  (let
                    [problem : i64
                      (cond
                        [(<= action 2)
                          (cond
                            [(!= (array-ref state owner) 0) 1]
                            [(!=
                                (ownership-obligation-parent
                                  (& (array-ref body.obligations owner)))
                                top)
                              2]
                            [else 0])]
                        [(= action 3)
                          (if (and (= top owner) (= (array-ref state owner) 1))
                            0
                            3)]
                        [(= action 4)
                          (if (= top owner)
                            0
                            4)]
                        [else
                          (if (> (array-ref state owner) 0)
                            0
                            5)])]
                    (when
                      (and (<= action 2) (= problem 0))
                      (let
                        [active : i64 top]
                        (while (>= active 0)
                          (unless
                            (ownership-charge! work limits.max-work 1)
                            (return
                              (ownership-scope-fail
                                OwnershipFailureKind.Resource
                                block
                                j
                                instr.source
                                "ownership active root work exhausted")))
                          (when
                            (=
                              (array-ref body.obligations active).place.index
                              (array-ref body.obligations owner).place.index)
                            (set! problem 6))
                          (set!
                            active
                            (ownership-obligation-parent
                              (& (array-ref body.obligations active)))))))
                    (if (> problem 0)
                      (set! (array-ref errors position) problem)
                      (cond
                        [(<= action 2)
                          (set! (array-ref state owner) action)
                          (set! top owner)]
                        [(= action 3) (set! (array-ref state owner) 2)]
                        [(= action 4)
                          (set! (array-ref state owner) 0)
                          (set!
                            top
                            (ownership-obligation-parent
                              (& (array-ref body.obligations owner))))]
                        [else unit]))))))
            (set! j (+ j 1)))
          (set! j 0)
          (while (< j 2)
            (let
              [target : i64
                (ownership-successor
                  (& (array-ref body.blocks block).terminator)
                  j)]
              (when
                (>= target 0)
                (unless
                  (ownership-charge! work limits.max-work (+ owners 1))
                  (return
                    (ownership-scope-fail
                      OwnershipFailureKind.Resource
                      block
                      -1
                      (array-ref body.blocks block).source
                      "ownership scope edge work exhausted")))
                (if (array-ref reached target)
                  (begin
                    (unless
                      (= (array-ref input-tops target) top)
                      (return
                        (ownership-scope-fail
                          OwnershipFailureKind.Structural
                          block
                          (array-length instructions)
                          (array-ref body.blocks block).source
                          "control-flow predecessors disagree on the scope stack")))
                    (set! i 0)
                    (while (< i owners)
                      (unless
                        (=
                          (array-ref inputs (+ (* target owners) i))
                          (array-ref state i))
                        (return
                          (ownership-scope-fail
                            OwnershipFailureKind.Structural
                            block
                            (array-length instructions)
                            (array-ref body.blocks block).source
                            "control-flow predecessors disagree on binding activation")))
                      (set! i (+ i 1))))
                  (begin
                    (set! (array-ref reached target) true)
                    (set! (array-ref input-tops target) top)
                    (set! i 0)
                    (while (< i owners)
                      (set!
                        (array-ref inputs (+ (* target owners) i))
                        (array-ref state i))
                      (set! i (+ i 1)))
                    (set! (array-ref queue tail) target)
                    (set! tail (+ tail 1)))))
              (set! j (+ j 1))))))
      (OwnershipScopePlanResult.Ok
        (OwnershipScopePlan offsets tops errors phases)))))

;; Payload copies retain body-relative IDs while owning every generated array
;; and diagnostic string. No borrowed input descriptor becomes an output owner.
(define (ownership-operation-copy [op : (& op OwnershipOperation)]) : OwnershipOperation
  (match op
    [(OwnershipOperation.Read p)
      (OwnershipOperation.Read (ownership-place-id-copy p))]
    [(OwnershipOperation.Initialize p)
      (OwnershipOperation.Initialize (ownership-place-id-copy p))]
    [(OwnershipOperation.Assign p)
      (OwnershipOperation.Assign (ownership-place-id-copy p))]
    [(OwnershipOperation.RequireEmpty p)
      (OwnershipOperation.RequireEmpty (ownership-place-id-copy p))]
    [(OwnershipOperation.BindFresh o)
      (OwnershipOperation.BindFresh (ownership-obligation-id-copy o))]
    [(OwnershipOperation.BeginConstruction o)
      (OwnershipOperation.BeginConstruction (ownership-obligation-id-copy o))]
    [(OwnershipOperation.BindComplete o)
      (OwnershipOperation.BindComplete (ownership-obligation-id-copy o))]
    [(OwnershipOperation.BindMove p o)
      (OwnershipOperation.BindMove
        (ownership-place-id-copy p)
        (ownership-obligation-id-copy o))]
    [(OwnershipOperation.Leave o)
      (OwnershipOperation.Leave (ownership-obligation-id-copy o))]
    [(OwnershipOperation.Cleanup o c)
      (OwnershipOperation.Cleanup
        (ownership-obligation-id-copy o)
        (ownership-cleanup-id-copy c))]
    [(OwnershipOperation.CleanupPlace p c)
      (OwnershipOperation.CleanupPlace
        (ownership-place-id-copy p)
        (ownership-cleanup-id-copy c))]
    [(OwnershipOperation.CleanupFailure code)
      (OwnershipOperation.CleanupFailure code)]
    [(OwnershipOperation.Consume p)
      (OwnershipOperation.Consume (ownership-place-id-copy p))]
    [(OwnershipOperation.Copy a b)
      (OwnershipOperation.Copy
        (ownership-place-id-copy a)
        (ownership-place-id-copy b))]
    [(OwnershipOperation.Move a b)
      (OwnershipOperation.Move
        (ownership-place-id-copy a)
        (ownership-place-id-copy b))]
    [(OwnershipOperation.Invalidate p)
      (OwnershipOperation.Invalidate (ownership-place-id-copy p))]
    [(OwnershipOperation.Borrow l)
      (OwnershipOperation.Borrow (ownership-loan-id-copy l))]
    [(OwnershipOperation.Reborrow l)
      (OwnershipOperation.Reborrow (ownership-loan-id-copy l))]
    [(OwnershipOperation.UseLoan l)
      (OwnershipOperation.UseLoan (ownership-loan-id-copy l))]
    [(OwnershipOperation.MayUseLoan l holder)
      (OwnershipOperation.MayUseLoan
        (ownership-loan-id-copy l)
        (ownership-place-id-copy holder))]
    [(OwnershipOperation.AccessThrough l p a)
      (OwnershipOperation.AccessThrough
        (ownership-loan-id-copy l)
        (ownership-place-id-copy p)
        (match a
          [(OwnershipAccess.Read) OwnershipAccess.Read]
          [(OwnershipAccess.Write) OwnershipAccess.Write]))]
    [(OwnershipOperation.EndLoan l)
      (OwnershipOperation.EndLoan (ownership-loan-id-copy l))]
    [(OwnershipOperation.KillLoans p)
      (OwnershipOperation.KillLoans (ownership-place-id-copy p))]
    [(OwnershipOperation.Unsupported reason)
      (OwnershipOperation.Unsupported (string.copy reason))]))

(defstruct OwnershipCleanupEmission
  (instructions (__tl_dyn-array OwnershipInstruction))
  (origins (__tl_dyn-array i64))
  (actions (__tl_dyn-array OwnershipCleanupAction))
  (instruction-count i64)
  (action-count i64)
  (writing? bool))

(define (ownership-cleanup-emit!
  [output : (&mut output OwnershipCleanupEmission)]
  [operation : OwnershipOperation]
  [source : (& source OwnershipSource)]
  [origin : i64]
  [work : (&mut work i64)]
  [limits : OwnershipLimits]) : bool
  (if (or
    (not (ownership-charge! work limits.max-work 1))
    (>= output.instruction-count limits.max-nodes))
    false
    (begin
      (when
        output.writing?
        (unless
          (and
            (< output.instruction-count (array-length output.instructions))
            (ownership-source-charge! work limits.max-work source))
          (return false))
        (set!
          (array-ref output.instructions output.instruction-count)
          (OwnershipInstruction operation (ownership-source-copy source)))
        (set! (array-ref output.origins output.instruction-count) origin))
      (set! output.instruction-count (+ output.instruction-count 1))
      true)))

(define (ownership-cleanup-action!
  [output : (&mut output OwnershipCleanupEmission)]
  [block : i64]
  [instruction : i64]
  [place : OwnershipPlaceId]
  [cleanup : OwnershipCleanupId]
  [work : (&mut work i64)]
  [limits : OwnershipLimits]) : bool
  (if (or
    (not (ownership-charge! work limits.max-work 1))
    (>= output.action-count limits.max-nodes))
    false
    (begin
      (when
        output.writing?
        (unless
          (< output.action-count (array-length output.actions))
          (return false))
        (set!
          (array-ref output.actions output.action-count)
          (OwnershipCleanupAction block instruction place cleanup)))
      (set! output.action-count (+ output.action-count 1))
      true)))

(define (ownership-cleanup-phase
  [body : (& body OwnershipBody)]
  [plan : (& plan OwnershipScopePlan)]
  [point : i64]
  [owner : i64]) : i64
  (array-ref plan.phases (+ (* point (array-length body.obligations)) owner)))

;; -1 means ordinary storage, -2 inactive declared owner, -3 exhausted.
(define (ownership-cleanup-place-owner
  [body : (& body OwnershipBody)]
  [plan : (& plan OwnershipScopePlan)]
  [point : i64]
  [place : i64]
  [work : (&mut work i64)]
  [limit : i64]) : i64
  (let
    [i : i64 0]
    [inactive : bool false]
    (while (< i (array-length body.obligations))
      (unless (ownership-charge! work limit 1) (return -3))
      ;; Obligation places are roots; a local identity decides containment.
      (when
        (=
          (array-ref body.places place).local.index
          (array-ref body.places (array-ref body.obligations i).place.index).local.index)
        (if (> (ownership-cleanup-phase body plan point i) 0)
          (return i)
          (set! inactive true)))
      (set! i (+ i 1)))
    (if inactive
      -2
      -1)))

;; Resolve a descendant's exact declared cleanup, never merely a same-typed
;; hook. A product's ordinary fields return -1. Contracts decrease type index
;; at each descent, so this walk cannot cycle.
(define (ownership-cleanup-place-contract
  [body : (& body OwnershipBody)]
  [places : (& places OwnershipPlaceIndex)]
  [owner : i64]
  [place : i64]
  [work : (&mut work i64)]
  [limit : i64]) : i64
  (let
    [cursor : i64 (array-ref body.obligations owner).place.index]
    [contract : i64 (array-ref body.obligations owner).cleanup.index]
    (while (!= cursor place)
      (unless (ownership-charge! work limit 1) (return -2))
      (match (& (array-ref body.cleanups contract).kind)
        [(OwnershipCleanupKind.Intrinsic) (return -1)]
        [(OwnershipCleanupKind.Product fields)
          (let
            [child : i64 place]
            [ordinal : i64 -1]
            [found : i64 -1]
            [i : i64 0]
            (while (!= (array-ref places.parent child) cursor)
              (unless (ownership-charge! work limit 1) (return -2))
              (set! child (array-ref places.parent child)))
            (match (& (array-ref body.places child).projection)
              [(OwnershipProjection.Field _ number) (set! ordinal number)]
              [_ unit])
            (while (< i (array-length fields.items))
              (unless (ownership-charge! work limit 1) (return -2))
              (when
                (= (array-ref fields.items i).ordinal ordinal)
                (set! found (array-ref fields.items i).cleanup.index))
              (set! i (+ i 1)))
            (when (< found 0) (return -1))
            (set! cursor child)
            (set! contract found))]))
    contract))

(define (ownership-cleanup-inspect
  [body : (& body OwnershipBody)]
  [limits : OwnershipLimits]) : OwnershipCleanupInspection
  (let
    [checked : OwnershipCleanupChecked (ownership-cleanup-checked body limits)]
    (OwnershipCleanupInspection
      checked.inspection.result
      checked.inspection.observation.complete?
      checked.actions
      checked.inspection.observation.offsets
      checked.inspection.observation.failure-kinds)))

(defenum OwnershipCleanupBodyResult
  (Ok OwnershipBody)
  (Err (Box OwnershipFailure)))

(define (ownership-cleanup-budget-failure [source : (& source OwnershipSource)])
  (:cold) : (Box OwnershipFailure)
  (box
    (OwnershipFailure
      OwnershipFailureKind.Resource
      -1
      -1
      -1
      -1
      -1
      (ownership-source-copy source)
      "ownership cleanup expansion budget exhausted")))

(define (ownership-cleanup-body
  [body : (& body OwnershipBody)]
  [blocks : (__tl_dyn-array OwnershipBlock)]
  [work : (&mut work i64)]
  [cells : (&mut cells i64)]
  [limits : OwnershipLimits]) : OwnershipCleanupBodyResult
  (let
    [owners : i64 (array-length body.obligations)]
    [type-count : i64 (array-length body.types)]
    [local-count : i64 (array-length body.locals)]
    [place-count : i64 (array-length body.places)]
    [loan-count : i64 (array-length body.loans)]
    [source : (& body OwnershipSource)
      (& (array-ref body.blocks body.entry.index).source)]
    [units : i64
      (+ type-count 1 local-count owners place-count owners loan-count)]
    (unless
      (and
        (< type-count limits.max-nodes)
        (<= owners (- limits.max-nodes local-count))
        (<= owners (- limits.max-nodes place-count))
        (ownership-charge! cells limits.max-state-cells units)
        (ownership-charge! work limits.max-work units))
      (return (Err (ownership-cleanup-budget-failure (& source)))))
    (let
      [types : (__tl_dyn-array OwnershipType)
        (__tl_make-array OwnershipType (+ type-count 1))]
      [locals : (__tl_dyn-array OwnershipLocal)
        (__tl_make-array OwnershipLocal (+ local-count owners))]
      [places : (__tl_dyn-array OwnershipPlace)
        (__tl_make-array OwnershipPlace (+ place-count owners))]
      [loans : (__tl_dyn-array OwnershipLoan)
        (__tl_make-array OwnershipLoan loan-count)]
      [i : i64 0]
      (while (< i type-count)
        (let
          [kind : OwnershipTypeKind
            (match (& (array-ref body.types i).kind)
              [(OwnershipTypeKind.Scalar) OwnershipTypeKind.Scalar]
              [(OwnershipTypeKind.Boolean) OwnershipTypeKind.Boolean]
              [(OwnershipTypeKind.Product fields)
                (unless
                  (and
                    (ownership-charge!
                      cells
                      limits.max-state-cells
                      (array-length fields.items))
                    (ownership-charge!
                      work
                      limits.max-work
                      (array-length fields.items)))
                  (return (Err (ownership-cleanup-budget-failure (& source)))))
                (let
                  [copy : (__tl_dyn-array OwnershipTypeId)
                    (__tl_make-array
                      OwnershipTypeId
                      (array-length fields.items))]
                  [j : i64 0]
                  (while (< j (array-length fields.items))
                    (set!
                      (array-ref copy j)
                      (ownership-type-id-copy (& (array-ref fields.items j))))
                    (set! j (+ j 1)))
                  (OwnershipTypeKind.Product (OwnershipTypeIds copy)))])]
          (set!
            (array-ref types i)
            (OwnershipType kind (array-ref body.types i).copy?))
          (set! i (+ i 1))))
      (set!
        (array-ref types type-count)
        (OwnershipType OwnershipTypeKind.Boolean true))
      (set! i 0)
      (while (< i local-count)
        (let
          [local : (& body OwnershipLocal) (& (array-ref body.locals i))]
          (unless
            (ownership-source-charge! work limits.max-work (& local.source))
            (return (Err (ownership-cleanup-budget-failure (& source)))))
          (set!
            (array-ref locals i)
            (OwnershipLocal
              (ownership-type-id-copy (& local.type))
              local.parameter?
              (ownership-source-copy (& local.source))))
          (set! i (+ i 1))))
      (set! i 0)
      (while (< i place-count)
        (let
          [place : (& body OwnershipPlace) (& (array-ref body.places i))]
          (unless
            (ownership-source-charge! work limits.max-work (& place.source))
            (return (Err (ownership-cleanup-budget-failure (& source)))))
          (set!
            (array-ref places i)
            (OwnershipPlace
              (ownership-local-id-copy (& place.local))
              (ownership-type-id-copy (& place.type))
              (match (& place.projection)
                [(OwnershipProjection.Root) OwnershipProjection.Root]
                [(OwnershipProjection.Field parent ordinal)
                  (OwnershipProjection.Field
                    (ownership-place-id-copy parent)
                    ordinal)])
              (ownership-source-copy (& place.source))))
          (set! i (+ i 1))))
      (set! i 0)
      (while (< i loan-count)
        (let
          [loan : (& body OwnershipLoan) (& (array-ref body.loans i))]
          (unless
            (ownership-source-charge! work limits.max-work (& loan.source))
            (return (Err (ownership-cleanup-budget-failure (& source)))))
          (set!
            (array-ref loans i)
            (OwnershipLoan
              (ownership-place-id-copy (& loan.place))
              (match (& loan.kind)
                [(OwnershipLoanKind.Shared) OwnershipLoanKind.Shared]
                [(OwnershipLoanKind.Exclusive) OwnershipLoanKind.Exclusive])
              (match (& loan.origin)
                [(OwnershipLoanOrigin.Direct) OwnershipLoanOrigin.Direct]
                [(OwnershipLoanOrigin.Parent parent)
                  (OwnershipLoanOrigin.Parent (ownership-loan-id-copy parent))])
              (ownership-source-copy (& loan.source))))
          (set! i (+ i 1))))
      (set! i 0)
      (while (< i owners)
        (let
          [owner : (& body OwnershipObligation)
            (& (array-ref body.obligations i))]
          (unless
            (and
              (ownership-source-charge! work limits.max-work (& owner.source))
              (ownership-source-charge! work limits.max-work (& owner.source)))
            (return (Err (ownership-cleanup-budget-failure (& source)))))
          (set!
            (array-ref locals (+ local-count i))
            (OwnershipLocal
              (OwnershipTypeId (ownership-body-id-copy (& body.id)) type-count)
              false
              (ownership-source-copy (& owner.source))))
          (set!
            (array-ref places (+ place-count i))
            (OwnershipPlace
              (OwnershipLocalId
                (ownership-body-id-copy (& body.id))
                (+ local-count i))
              (OwnershipTypeId (ownership-body-id-copy (& body.id)) type-count)
              OwnershipProjection.Root
              (ownership-source-copy (& owner.source))))
          (set! i (+ i 1))))
      (OwnershipCleanupBodyResult.Ok
        (OwnershipBody
          (ownership-body-id-copy (& body.id))
          types
          locals
          places
          loans
          (__tl_make-array OwnershipCleanup 0)
          (__tl_make-array OwnershipObligation 0)
          blocks
          (ownership-block-id-copy (& body.entry)))))))

(defstruct OwnershipCleanupWorkspace
  (places OwnershipPlaceIndex)
  (stack-places (__tl_dyn-array i64))
  (stack-contracts (__tl_dyn-array i64)))

(define (ownership-cleanup-actions!
  [body : (& body OwnershipBody)]
  [workspace : (&mut workspace OwnershipCleanupWorkspace)]
  [output : (&mut output OwnershipCleanupEmission)]
  [place : i64]
  [contract : i64]
  [block : i64]
  [instruction : i64]
  [work : (&mut work i64)]
  [limits : OwnershipLimits]) : bool
  (let
    [depth : i64 1]
    (set! (array-ref workspace.stack-places 0) place)
    (set! (array-ref workspace.stack-contracts 0) contract)
    (while (> depth 0)
      (unless (ownership-charge! work limits.max-work 1) (return false))
      (set! depth (- depth 1))
      (let
        [parent : i64 (array-ref workspace.stack-places depth)]
        [current : i64 (array-ref workspace.stack-contracts depth)]
        (match (& (array-ref body.cleanups current).kind)
          [(OwnershipCleanupKind.Intrinsic)
            (unless
              (ownership-cleanup-action!
                output
                block
                instruction
                (OwnershipPlaceId (ownership-body-id-copy (& body.id)) parent)
                (OwnershipCleanupId
                  (ownership-body-id-copy (& body.id))
                  current)
                work
                limits)
              (return false))]
          [(OwnershipCleanupKind.Product fields)
            (let
              [i : i64 0]
              ;; Ascending push gives reverse declaration order on pop;
              ;; a nested product finishes before its previous sibling.
              (while (< i (array-length fields.items))
                (let
                  [child : i64 (array-ref workspace.places.first-child parent)]
                  [found : i64 -1]
                  (while (>= child 0)
                    (unless
                      (ownership-charge! work limits.max-work 1)
                      (return false))
                    (match (& (array-ref body.places child).projection)
                      [(OwnershipProjection.Field _ ordinal)
                        (when
                          (= ordinal (array-ref fields.items i).ordinal)
                          (set! found child))]
                      [_ unit])
                    (set! child (array-ref workspace.places.next-sibling child)))
                  (unless
                    (and
                      (>= found 0)
                      (< depth (array-length workspace.stack-places)))
                    (return false))
                  (set! (array-ref workspace.stack-places depth) found)
                  (set!
                    (array-ref workspace.stack-contracts depth)
                    (array-ref fields.items i).cleanup.index)
                  (set! depth (+ depth 1))
                  (set! i (+ i 1)))))])))
    true))

(define (ownership-cleanup-marker [body : (& body OwnershipBody)] [owner : i64]) : OwnershipPlaceId
  (OwnershipPlaceId
    (ownership-body-id-copy (& body.id))
    (+ (array-length body.places) owner)))

(define (ownership-cleanup-retained!
  [body : (& body OwnershipBody)]
  [output : (&mut output OwnershipCleanupEmission)]
  [owner : i64]
  [source : (& source OwnershipSource)]
  [origin : i64]
  [work : (&mut work i64)]
  [limits : OwnershipLimits]) : bool
  (let
    [i : i64 0]
    (while (< i (array-length (array-ref body.obligations owner).retained))
      (unless (ownership-charge! work limits.max-work 1) (return false))
      (unless
        (ownership-cleanup-emit!
          output
          (match (& (array-ref (array-ref body.obligations owner).retained i))
            [(OwnershipCleanupUse.Read place)
              (OwnershipOperation.Read (ownership-place-id-copy place))]
            [(OwnershipCleanupUse.Through loan place)
              (OwnershipOperation.AccessThrough
                (ownership-loan-id-copy loan)
                (ownership-place-id-copy place)
                OwnershipAccess.Read)])
          source
          origin
          work
          limits)
        (return false))
      (set! i (+ i 1)))
    true))

(define (ownership-cleanup-whole!
  [body : (& body OwnershipBody)]
  [workspace : (&mut workspace OwnershipCleanupWorkspace)]
  [output : (&mut output OwnershipCleanupEmission)]
  [owner : i64]
  [place : i64]
  [contract : i64]
  [block : i64]
  [instruction : i64]
  [source : (& source OwnershipSource)]
  [work : (&mut work i64)]
  [limits : OwnershipLimits]) : bool
  (and
    (ownership-cleanup-emit!
      output
      (OwnershipOperation.Read
        (OwnershipPlaceId (ownership-body-id-copy (& body.id)) place))
      source
      instruction
      work
      limits)
    (or
      (< owner 0)
      (ownership-cleanup-retained!
        body
        output
        owner
        source
        instruction
        work
        limits))
    (ownership-cleanup-emit!
      output
      (OwnershipOperation.Invalidate
        (OwnershipPlaceId (ownership-body-id-copy (& body.id)) place))
      source
      instruction
      work
      limits)
    (ownership-cleanup-actions!
      body
      workspace
      output
      place
      contract
      block
      instruction
      work
      limits)))

(define (ownership-cleanup-discharge? [owner : (& owner OwnershipObligation)]) : bool
  (match (& owner.mode)
    [(OwnershipObligationMode.AutomaticRequired) false]
    [(OwnershipObligationMode.Discharge) true]))

(define (ownership-cleanup-partial!
  [body : (& body OwnershipBody)]
  [plan : (& plan OwnershipScopePlan)]
  [output : (&mut output OwnershipCleanupEmission)]
  [point : i64]
  [owner : i64]
  [place : i64]
  [source : (& source OwnershipSource)]
  [instruction : i64]
  [work : (&mut work i64)]
  [limits : OwnershipLimits]) : bool
  (or
    (< owner 0)
    (!= (ownership-cleanup-phase body plan point owner) 2)
    (not (ownership-cleanup-discharge? (& (array-ref body.obligations owner))))
    (ownership-cleanup-emit!
      output
      (if (= (array-ref body.obligations owner).place.index place)
        (OwnershipOperation.Assign (ownership-cleanup-marker body owner))
        (OwnershipOperation.Invalidate (ownership-cleanup-marker body owner)))
      source
      instruction
      work
      limits)))

(define (ownership-cleanup-leave!
  [body : (& body OwnershipBody)]
  [plan : (& plan OwnershipScopePlan)]
  [workspace : (&mut workspace OwnershipCleanupWorkspace)]
  [output : (&mut output OwnershipCleanupEmission)]
  [point : i64]
  [owner : i64]
  [block : i64]
  [instruction : i64]
  [source : (& source OwnershipSource)]
  [work : (&mut work i64)]
  [limits : OwnershipLimits]) : bool
  (let
    [binding : (& body OwnershipObligation)
      (& (array-ref body.obligations owner))]
    (if (or
      (= (ownership-cleanup-phase body plan point owner) 1)
      (ownership-cleanup-discharge? binding))
      (and
        (ownership-cleanup-emit!
          output
          (OwnershipOperation.RequireEmpty
            (ownership-place-id-copy (& binding.place)))
          source
          instruction
          work
          limits)
        (or
          (= (ownership-cleanup-phase body plan point owner) 1)
          (ownership-cleanup-emit!
            output
            (OwnershipOperation.Read (ownership-cleanup-marker body owner))
            source
            instruction
            work
            limits)))
      (ownership-cleanup-whole!
        body
        workspace
        output
        owner
        binding.place.index
        binding.cleanup.index
        block
        instruction
        source
        work
        limits))))

(define (ownership-cleanup-reject!
  [output : (&mut output OwnershipCleanupEmission)]
  [source : (& source OwnershipSource)]
  [instruction : i64]
  [work : (&mut work i64)]
  [limits : OwnershipLimits])
  (:cold) : bool
  (ownership-cleanup-emit!
    output
    (OwnershipOperation.CleanupFailure 0)
    source
    instruction
    work
    limits))

(define (ownership-cleanup-move!
  [body : (& body OwnershipBody)]
  [plan : (& plan OwnershipScopePlan)]
  [workspace : (&mut workspace OwnershipCleanupWorkspace)]
  [output : (&mut output OwnershipCleanupEmission)]
  [point : i64]
  [source-place : i64]
  [destination : i64]
  [destination-owner : i64]
  [source : (& source OwnershipSource)]
  [instruction : i64]
  [work : (&mut work i64)]
  [limits : OwnershipLimits]) : bool
  (let
    [from : i64
      (ownership-cleanup-place-owner
        body
        plan
        point
        source-place
        work
        limits.max-work)]
    [into : i64
      (if (>= destination-owner 0)
        destination-owner
        (ownership-cleanup-place-owner
          body
          plan
          point
          destination
          work
          limits.max-work))]
    [copy? : bool
      (array-ref body.types (array-ref body.places source-place).type.index).copy?]
    (when (or (= from -3) (= into -3)) (return false))
    (when
      (or (= from -2) (= into -2))
      (return (ownership-cleanup-reject! output source instruction work limits)))
    (let
      [source-contract : i64
        (if (>= from 0)
          (ownership-cleanup-place-contract
            body
            (& workspace.places)
            from
            source-place
            work
            limits.max-work)
          -1)]
      [destination-contract : i64
        (if (>= into 0)
          (ownership-cleanup-place-contract
            body
            (& workspace.places)
            into
            destination
            work
            limits.max-work)
          -1)]
      (when
        (or (= source-contract -2) (= destination-contract -2))
        (return false))
      (when
        (and
          (not copy?)
          (>= source-contract 0)
          (!= source-contract destination-contract))
        (return
          (ownership-cleanup-reject! output source instruction work limits)))
      (unless
        copy?
        (let
          [dependencies : i64
            (ownership-cleanup-dependencies body from into work limits.max-work)]
          (when (< dependencies 0) (return false))
          (when
            (= dependencies 0)
            (return
              (ownership-cleanup-reject! output source instruction work limits)))))
      (and
        (or
          (< destination-contract 0)
          (ownership-cleanup-emit!
            output
            (OwnershipOperation.RequireEmpty
              (OwnershipPlaceId
                (ownership-body-id-copy (& body.id))
                destination))
            source
            instruction
            work
            limits))
        (ownership-cleanup-emit!
          output
          (OwnershipOperation.Move
            (OwnershipPlaceId (ownership-body-id-copy (& body.id)) source-place)
            (OwnershipPlaceId (ownership-body-id-copy (& body.id)) destination))
          source
          instruction
          work
          limits)
        (or
          copy?
          (ownership-cleanup-partial!
            body
            plan
            output
            point
            from
            source-place
            source
            instruction
            work
            limits))))))

(define (ownership-cleanup-instruction!
  [body : (& body OwnershipBody)]
  [plan : (& plan OwnershipScopePlan)]
  [workspace : (&mut workspace OwnershipCleanupWorkspace)]
  [output : (&mut output OwnershipCleanupEmission)]
  [block : i64]
  [index : i64]
  [work : (&mut work i64)]
  [limits : OwnershipLimits]) : bool
  (let
    [instr : (& body OwnershipInstruction)
      (& (array-ref (array-ref body.blocks block).instructions index))]
    [point : i64 (+ (array-ref plan.offsets block) index)]
    (when
      (> (array-ref plan.errors point) 0)
      (return
        (ownership-cleanup-reject! output (& instr.source) index work limits)))
    ;; Dead blocks retain loan definitions and ordinary operations for full
    ;; structural validation, but cannot manufacture an active lexical owner.
    (when
      (= (array-ref plan.tops point) -2)
      (return
        (ownership-cleanup-emit!
          output
          (match (& instr.operation)
            [(or (OwnershipOperation.BindFresh _)
                 (OwnershipOperation.BindMove _ _)
                 (OwnershipOperation.BeginConstruction _)
                 (OwnershipOperation.BindComplete _)
                 (OwnershipOperation.Leave _) (OwnershipOperation.Cleanup _ _)
                 (OwnershipOperation.CleanupPlace _ _))
              (OwnershipOperation.CleanupFailure 0)]
            [_ (ownership-operation-copy (& instr.operation))])
          (& instr.source)
          index
          work
          limits)))
    (match (& instr.operation)
      [(OwnershipOperation.BindFresh owner)
        (and
          (ownership-cleanup-emit!
            output
            (OwnershipOperation.Initialize
              (ownership-place-id-copy
                (& (array-ref body.obligations owner.index).place)))
            (& instr.source)
            index
            work
            limits)
          (ownership-cleanup-emit!
            output
            (OwnershipOperation.Assign
              (ownership-cleanup-marker body owner.index))
            (& instr.source)
            index
            work
            limits))]
      [(OwnershipOperation.BeginConstruction owner)
        (and
          (ownership-cleanup-emit!
            output
            (OwnershipOperation.RequireEmpty
              (ownership-place-id-copy
                (& (array-ref body.obligations owner.index).place)))
            (& instr.source)
            index
            work
            limits)
          (ownership-cleanup-emit!
            output
            (OwnershipOperation.Assign
              (ownership-cleanup-marker body owner.index))
            (& instr.source)
            index
            work
            limits))]
      [(OwnershipOperation.BindComplete owner)
        (and
          (ownership-cleanup-emit!
            output
            (OwnershipOperation.Read
              (ownership-place-id-copy
                (& (array-ref body.obligations owner.index).place)))
            (& instr.source)
            index
            work
            limits)
          (ownership-cleanup-emit!
            output
            (OwnershipOperation.Assign
              (ownership-cleanup-marker body owner.index))
            (& instr.source)
            index
            work
            limits))]
      [(OwnershipOperation.BindMove source owner)
        (and
          (ownership-cleanup-move!
            body
            plan
            workspace
            output
            point
            source.index
            (array-ref body.obligations owner.index).place.index
            owner.index
            (& instr.source)
            index
            work
            limits)
          (ownership-cleanup-emit!
            output
            (OwnershipOperation.Assign
              (ownership-cleanup-marker body owner.index))
            (& instr.source)
            index
            work
            limits))]
      [(OwnershipOperation.Move source dest)
        (ownership-cleanup-move!
          body
          plan
          workspace
          output
          point
          source.index
          dest.index
          -1
          (& instr.source)
          index
          work
          limits)]
      [(OwnershipOperation.Leave owner)
        (ownership-cleanup-leave!
          body
          plan
          workspace
          output
          point
          owner.index
          block
          index
          (& instr.source)
          work
          limits)]
      [(OwnershipOperation.Cleanup owner contract)
        (and
          (ownership-cleanup-whole!
            body
            workspace
            output
            owner.index
            (array-ref body.obligations owner.index).place.index
            contract.index
            block
            index
            (& instr.source)
            work
            limits)
          (ownership-cleanup-partial!
            body
            plan
            output
            point
            owner.index
            (array-ref body.obligations owner.index).place.index
            (& instr.source)
            index
            work
            limits))]
      [(OwnershipOperation.CleanupPlace place contract)
        (let
          [owner : i64
            (ownership-cleanup-place-owner
              body
              plan
              point
              place.index
              work
              limits.max-work)]
          (cond
            [(= owner -3) false]
            [(< owner 0)
              (ownership-cleanup-reject!
                output
                (& instr.source)
                index
                work
                limits)]
            [else
              (let
                [actual : i64
                  (ownership-cleanup-place-contract
                    body
                    (& workspace.places)
                    owner
                    place.index
                    work
                    limits.max-work)]
                (cond
                  [(= actual -2) false]
                  [(!= actual contract.index)
                    (ownership-cleanup-reject!
                      output
                      (& instr.source)
                      index
                      work
                      limits)]
                  [else
                    (and
                      (ownership-cleanup-whole!
                        body
                        workspace
                        output
                        owner
                        place.index
                        contract.index
                        block
                        index
                        (& instr.source)
                        work
                        limits)
                      (ownership-cleanup-partial!
                        body
                        plan
                        output
                        point
                        owner
                        place.index
                        (& instr.source)
                        index
                        work
                        limits))]))]))]
      [_
        (let
          [write : i64
            (match (& instr.operation)
              [(or (OwnershipOperation.Initialize place)
                   (OwnershipOperation.Assign place)
                   (OwnershipOperation.Copy _ place))
                place.index]
              [(OwnershipOperation.AccessThrough _ place access)
                (match access
                  [(OwnershipAccess.Write) place.index]
                  [(OwnershipAccess.Read) -1])]
              [_ -1])]
          [remove : i64
            (match (& instr.operation)
              [(OwnershipOperation.Invalidate place) place.index]
              [(OwnershipOperation.Consume place)
                (if (array-ref
                  body.types
                  (array-ref body.places place.index).type.index).copy?
                  -1
                  place.index)]
              [_ -1])]
          [owner : i64 -1]
          (when
            (>= write 0)
            (set!
              owner
              (ownership-cleanup-place-owner
                body
                plan
                point
                write
                work
                limits.max-work))
            (when (= owner -3) (return false))
            (when
              (= owner -2)
              (return
                (ownership-cleanup-reject!
                  output
                  (& instr.source)
                  index
                  work
                  limits)))
            (when
              (>= owner 0)
              (let
                [contract : i64
                  (ownership-cleanup-place-contract
                    body
                    (& workspace.places)
                    owner
                    write
                    work
                    limits.max-work)]
                (when (= contract -2) (return false))
                (when
                  (>= contract 0)
                  (unless
                    (ownership-cleanup-emit!
                      output
                      (OwnershipOperation.RequireEmpty
                        (OwnershipPlaceId
                          (ownership-body-id-copy (& body.id))
                          write))
                      (& instr.source)
                      index
                      work
                      limits)
                    (return false))))))
          (when
            (>= remove 0)
            (set!
              owner
              (ownership-cleanup-place-owner
                body
                plan
                point
                remove
                work
                limits.max-work))
            (when (= owner -3) (return false))
            (when
              (= owner -2)
              (return
                (ownership-cleanup-reject!
                  output
                  (& instr.source)
                  index
                  work
                  limits)))
            (when
              (>= owner 0)
              (let
                [contract : i64
                  (ownership-cleanup-place-contract
                    body
                    (& workspace.places)
                    owner
                    remove
                    work
                    limits.max-work)]
                (when (= contract -2) (return false))
                (when
                  (>= contract 0)
                  (return
                    (ownership-cleanup-reject!
                      output
                      (& instr.source)
                      index
                      work
                      limits))))))
          (and
            (ownership-cleanup-emit!
              output
              (ownership-operation-copy (& instr.operation))
              (& instr.source)
              index
              work
              limits)
            (or
              (< remove 0)
              (ownership-cleanup-partial!
                body
                plan
                output
                point
                owner
                remove
                (& instr.source)
                index
                work
                limits))))])))

(define (ownership-cleanup-return-owned!
  [body : (& body OwnershipBody)]
  [plan : (& plan OwnershipScopePlan)]
  [output : (&mut output OwnershipCleanupEmission)]
  [point : i64]
  [place : i64]
  [source : (& source OwnershipSource)]
  [instruction : i64]
  [work : (&mut work i64)]
  [limits : OwnershipLimits]) : bool
  (let
    [owner : i64
      (ownership-cleanup-place-owner body plan point place work limits.max-work)]
    [copy? : bool
      (array-ref body.types (array-ref body.places place).type.index).copy?]
    (when (= owner -3) (return false))
    (when
      (or
        (= owner -2)
        (and
          (not copy?)
          (>= owner 0)
          (or
            (!= (array-ref body.obligations owner).place.index place)
            (> (array-length (array-ref body.obligations owner).retained) 0)
            (and
              (= (ownership-cleanup-phase body plan point owner) 2)
              (not
                (ownership-cleanup-discharge?
                  (& (array-ref body.obligations owner))))))))
      (return (ownership-cleanup-reject! output source instruction work limits)))
    (and
      (ownership-cleanup-emit!
        output
        (OwnershipOperation.Consume
          (OwnershipPlaceId (ownership-body-id-copy (& body.id)) place))
        source
        instruction
        work
        limits)
      (or
        copy?
        (ownership-cleanup-partial!
          body
          plan
          output
          point
          owner
          place
          source
          instruction
          work
          limits)))))

(define (ownership-cleanup-terminator!
  [body : (& body OwnershipBody)]
  [plan : (& plan OwnershipScopePlan)]
  [workspace : (&mut workspace OwnershipCleanupWorkspace)]
  [output : (&mut output OwnershipCleanupEmission)]
  [block : i64]
  [work : (&mut work i64)]
  [limits : OwnershipLimits]) : bool
  (let
    [original : (& body OwnershipBlock) (& (array-ref body.blocks block))]
    [instruction : i64 (array-length original.instructions)]
    [point : i64 (+ (array-ref plan.offsets block) instruction)]
    [normal? : bool false]
    (match (& original.terminator)
      [(OwnershipTerminator.Return operands)
        (let
          [i : i64 0]
          (while (< i (array-length operands.items))
            (unless
              (ownership-cleanup-emit!
                output
                (OwnershipOperation.Read
                  (ownership-place-id-copy (& (array-ref operands.items i))))
                (& original.source)
                instruction
                work
                limits)
              (return false))
            (set! i (+ i 1)))
          (set! normal? true))]
      [(OwnershipTerminator.ReturnOwned operands)
        (let
          [i : i64 0]
          (while (< i (array-length operands.items))
            (unless
              (ownership-cleanup-return-owned!
                body
                plan
                output
                point
                (array-ref operands.items i).index
                (& original.source)
                instruction
                work
                limits)
              (return false))
            (set! i (+ i 1)))
          (set! normal? true))]
      [_ unit])
    (when
      normal?
      (let
        [owner : i64 (array-ref plan.tops point)]
        (while (>= owner 0)
          (unless
            (and
              (ownership-charge! work limits.max-work 1)
              (ownership-cleanup-leave!
                body
                plan
                workspace
                output
                point
                owner
                block
                instruction
                (& original.source)
                work
                limits))
            (return false))
          (set!
            owner
            (ownership-obligation-parent (& (array-ref body.obligations owner)))))))
    true))

(define (ownership-cleanup-final-terminator
  [term : (& term OwnershipTerminator)]) : OwnershipTerminator
  (match term
    [(OwnershipTerminator.Goto target)
      (OwnershipTerminator.Goto (ownership-block-id-copy target))]
    [(OwnershipTerminator.Branch place yes no)
      (OwnershipTerminator.Branch
        (ownership-place-id-copy place)
        (ownership-block-id-copy yes)
        (ownership-block-id-copy no))]
    [(or (OwnershipTerminator.Return _) (OwnershipTerminator.ReturnOwned _))
      (OwnershipTerminator.Return
        (OwnershipPlaceIds (__tl_make-array OwnershipPlaceId 0)))]
    [(OwnershipTerminator.Abort) OwnershipTerminator.Abort]
    [(OwnershipTerminator.Unsupported reason)
      (OwnershipTerminator.Unsupported (string.copy reason))]))

(define (ownership-cleanup-emit-block!
  [body : (& body OwnershipBody)]
  [plan : (& plan OwnershipScopePlan)]
  [workspace : (&mut workspace OwnershipCleanupWorkspace)]
  [output : (&mut output OwnershipCleanupEmission)]
  [block : i64]
  [work : (&mut work i64)]
  [limits : OwnershipLimits]) : bool
  (let
    [i : i64 0]
    (while (< i (array-length (array-ref body.blocks block).instructions))
      (unless
        (ownership-cleanup-instruction!
          body
          plan
          workspace
          output
          block
          i
          work
          limits)
        (return false))
      (set! i (+ i 1)))
    (ownership-cleanup-terminator! body plan workspace output block work limits)))

(define (ownership-cleanup-use-equal?
  [a : (& a OwnershipCleanupUse)]
  [b : (& b OwnershipCleanupUse)]) : bool
  (match a
    [(OwnershipCleanupUse.Read p)
      (match b
        [(OwnershipCleanupUse.Read q) (= p.index q.index)]
        [_ false])]
    [(OwnershipCleanupUse.Through loan place)
      (match b
        [(OwnershipCleanupUse.Through other target)
          (and (= loan.index other.index) (= place.index target.index))]
        [_ false])]))

;; Dependencies are not erased by a same-typed destination or a same cleanup
;; function. Until projection-specific origins exist, a field transfer retains
;; its whole source dependency set conservatively.
;; 1 preserved, 0 missing, -1 resource exhaustion.
(define (ownership-cleanup-dependencies
  [body : (& body OwnershipBody)]
  [source : i64]
  [destination : i64]
  [work : (&mut work i64)]
  [limit : i64]) : i64
  (if (< source 0)
    1
    (let
      [i : i64 0]
      (while (< i (array-length (array-ref body.obligations source).retained))
        (let
          [j : i64 0]
          [found : bool false]
          (unless (ownership-charge! work limit 1) (return -1))
          (when (< destination 0) (return 0))
          (while (<
            j
            (array-length (array-ref body.obligations destination).retained))
            (unless (ownership-charge! work limit 1) (return -1))
            (when
              (ownership-cleanup-use-equal?
                (& (array-ref (array-ref body.obligations source).retained i))
                (&
                  (array-ref
                    (array-ref body.obligations destination).retained
                    j)))
              (set! found true))
            (set! j (+ j 1)))
          (unless found (return 0))
          (set! i (+ i 1))))
      1)))

(defstruct OwnershipCleanupExpansion
  (body OwnershipBody)
  (origins (__tl_dyn-array (__tl_dyn-array i64)))
  (offsets (__tl_dyn-array i64))
  (actions (__tl_dyn-array OwnershipCleanupAction))
  (remaining OwnershipLimits))

(defenum OwnershipCleanupExpansionResult
  (Ok OwnershipCleanupExpansion)
  (Err (Box OwnershipFailure)))

(define (ownership-cleanup-expand
  [body : (& body OwnershipBody)]
  [limits : OwnershipLimits]) : OwnershipCleanupExpansionResult
  (match (ownership-validate body limits)
    [(OwnershipResult.Err error)
      (return (OwnershipCleanupExpansionResult.Err error))]
    [(OwnershipResult.Ok) unit])
  (let
    [work : i64 0]
    [cells : i64 0]
    [block-count : i64 (array-length body.blocks)]
    [place-count : i64 (array-length body.places)]
    [source : (& body OwnershipSource)
      (& (array-ref body.blocks body.entry.index).source)]
    ;; Account for retained validation scratch in addition to all output and
    ;; expansion scratch. These reservations are independent of solver state.
    [_reserved : unit
      (unless
        (and
          (ownership-charge!
            (&mut cells)
            limits.max-state-cells
            (array-length body.types))
          (ownership-product-charge!
            (&mut cells)
            limits.max-state-cells
            place-count
            2)
          (ownership-charge!
            (&mut cells)
            limits.max-state-cells
            (array-length body.obligations))
          (ownership-charge!
            (&mut cells)
            limits.max-state-cells
            (array-length body.locals))
          (ownership-charge!
            (&mut cells)
            limits.max-state-cells
            (array-length body.loans)))
        (return (Err (ownership-cleanup-budget-failure (& source)))))]
    [plan : OwnershipScopePlan
      (match (ownership-scope-plan body limits (&mut work) (&mut cells))
        [(OwnershipScopePlanResult.Err error)
          (return (OwnershipCleanupExpansionResult.Err error))]
        [(OwnershipScopePlanResult.Ok value) value])]
    [_workspace-reserved : unit
      (unless
        (and
          (ownership-product-charge!
            (&mut cells)
            limits.max-state-cells
            place-count
            8)
          (ownership-product-charge! (&mut work) limits.max-work place-count 8)
          (ownership-product-charge!
            (&mut cells)
            limits.max-state-cells
            block-count
            4)
          (ownership-product-charge! (&mut work) limits.max-work block-count 4))
        (return (Err (ownership-cleanup-budget-failure (& source)))))]
    [workspace : OwnershipCleanupWorkspace
      (OwnershipCleanupWorkspace
        (ownership-place-index body)
        (__tl_make-array i64 place-count)
        (__tl_make-array i64 place-count))]
    [instruction-counts : (__tl_dyn-array i64)
      (__tl_make-array i64 block-count)]
    [action-counts : (__tl_dyn-array i64) (__tl_make-array i64 block-count)]
    [total-points : i64 block-count]
    [total-actions : i64 0]
    [b : i64 0]
    ;; Count and generate through the same routine. No fixed worst-case
    ;; product allocation or source-shape estimate authorizes the output.
    (while (< b block-count)
      (let
        [dry : OwnershipCleanupEmission
          (OwnershipCleanupEmission
            (__tl_make-array OwnershipInstruction 0)
            (__tl_make-array i64 0)
            (__tl_make-array OwnershipCleanupAction 0)
            0
            0
            false)]
        (unless
          (and
            (ownership-cleanup-emit-block!
              body
              (& plan)
              (&mut workspace)
              (&mut dry)
              b
              (&mut work)
              limits)
            (ownership-charge!
              (&mut total-points)
              limits.max-nodes
              dry.instruction-count)
            (ownership-charge!
              (&mut total-actions)
              limits.max-nodes
              dry.action-count))
          (return (Err (ownership-cleanup-budget-failure (& source)))))
        (set! (array-ref instruction-counts b) dry.instruction-count)
        (set! (array-ref action-counts b) dry.action-count)
        (set! b (+ b 1))))
    (unless
      (and
        (ownership-product-charge!
          (&mut cells)
          limits.max-state-cells
          (- total-points block-count)
          2)
        (ownership-product-charge!
          (&mut cells)
          limits.max-state-cells
          total-actions
          2)
        (ownership-product-charge!
          (&mut work)
          limits.max-work
          (- total-points block-count)
          2)
        (ownership-product-charge! (&mut work) limits.max-work total-actions 2))
      (return (Err (ownership-cleanup-budget-failure (& source)))))
    (let
      [blocks : (__tl_dyn-array OwnershipBlock)
        (__tl_make-array OwnershipBlock block-count)]
      [origins : (__tl_dyn-array (__tl_dyn-array i64))
        (__tl_make-array (__tl_dyn-array i64) block-count)]
      [actions : (__tl_dyn-array OwnershipCleanupAction)
        (__tl_make-array OwnershipCleanupAction total-actions)]
      [action-position : i64 0]
      (set! b 0)
      (while (< b block-count)
        (let
          [output : OwnershipCleanupEmission
            (OwnershipCleanupEmission
              (__tl_make-array
                OwnershipInstruction
                (array-ref instruction-counts b))
              (__tl_make-array i64 (array-ref instruction-counts b))
              (__tl_make-array
                OwnershipCleanupAction
                (array-ref action-counts b))
              0
              0
              true)]
          (unless
            (and
              (ownership-cleanup-emit-block!
                body
                (& plan)
                (&mut workspace)
                (&mut output)
                b
                (&mut work)
                limits)
              (= output.instruction-count (array-ref instruction-counts b))
              (= output.action-count (array-ref action-counts b))
              (ownership-source-charge!
                (&mut work)
                limits.max-work
                (& (array-ref body.blocks b).source)))
            (return (Err (ownership-cleanup-budget-failure (& source)))))
          (let
            [i : i64 0]
            (while (< i output.action-count)
              (let
                [action : (& output OwnershipCleanupAction)
                  (& (array-ref output.actions i))]
                (unless
                  (ownership-charge! (&mut work) limits.max-work 1)
                  (return (Err (ownership-cleanup-budget-failure (& source)))))
                (set!
                  (array-ref actions action-position)
                  (OwnershipCleanupAction
                    action.block
                    action.instruction
                    (ownership-place-id-copy (& action.place))
                    (ownership-cleanup-id-copy (& action.cleanup))))
                (set! action-position (+ action-position 1))
                (set! i (+ i 1)))))
          (set!
            (array-ref blocks b)
            (OwnershipBlock
              output.instructions
              (ownership-cleanup-final-terminator
                (& (array-ref body.blocks b).terminator))
              (ownership-source-copy (& (array-ref body.blocks b).source))))
          (set! (array-ref origins b) output.origins)
          (set! b (+ b 1))))
      (let
        [expanded : OwnershipBody
          (match (ownership-cleanup-body
            body
            blocks
            (&mut work)
            (&mut cells)
            limits)
            [(OwnershipCleanupBodyResult.Err error)
              (return (OwnershipCleanupExpansionResult.Err error))]
            [(OwnershipCleanupBodyResult.Ok value) value])]
        (when
          (or (>= work limits.max-work) (>= cells limits.max-state-cells))
          (return (Err (ownership-cleanup-budget-failure (& source)))))
        (OwnershipCleanupExpansionResult.Ok
          (OwnershipCleanupExpansion
            expanded
            origins
            plan.offsets
            actions
            (OwnershipLimits
              limits.max-nodes
              (- limits.max-state-cells cells)
              (- limits.max-work work))))))))

(define (ownership-cleanup-remap-result
  [original : (& original OwnershipBody)]
  [origins : (& origins (__tl_dyn-array (__tl_dyn-array i64)))]
  [result : OwnershipResult]) : OwnershipResult
  (match result
    [(OwnershipResult.Ok) OwnershipResult.Ok]
    [(OwnershipResult.Err error-box)
      (let
        [error : OwnershipFailure (deref error-box)]
        (when
          (and
            (>= error.block 0)
            (< error.block (array-length origins))
            (>= error.instruction 0))
          (set!
            error.instruction
            (if (<
              error.instruction
              (array-length (array-ref origins error.block)))
              (array-ref (array-ref origins error.block) error.instruction)
              (array-length
                (array-ref original.blocks error.block).instructions))))
        (when
          (>= error.place (array-length original.places))
          (let
            [owner : i64 (- error.place (array-length original.places))]
            (when
              (< owner (array-length original.obligations))
              (set!
                error.place
                (array-ref original.obligations owner).place.index)
              (let
                [partial? : bool
                  (match (& error.kind)
                    [(OwnershipFailureKind.Uninitialized) true]
                    [_ false])]
                (when
                  partial?
                  (set! error.kind OwnershipFailureKind.Cleanup)
                  (set!
                    error.message
                    "cleanup obligation has an unresolved partial transfer"))))))
        (OwnershipResult.Err (box error)))]))

(defstruct OwnershipCleanupChecked
  (inspection OwnershipInspection)
  (actions (__tl_dyn-array OwnershipCleanupAction)))

(define (ownership-cleanup-observation-failure
  [source : (& source OwnershipSource)]) : OwnershipCleanupChecked
  (OwnershipCleanupChecked
    (OwnershipInspection
      (ownership-exhausted
        -1
        source
        "ownership cleanup observation budget exhausted")
      (ownership-observation-new true))
    (__tl_make-array OwnershipCleanupAction 0)))

(define (ownership-cleanup-checked
  [body : (& body OwnershipBody)]
  [limits : OwnershipLimits]) : OwnershipCleanupChecked
  (match (ownership-cleanup-expand body limits)
    [(OwnershipCleanupExpansionResult.Err error)
      (OwnershipCleanupChecked
        (OwnershipInspection
          (OwnershipResult.Err error)
          (ownership-observation-new true))
        (__tl_make-array OwnershipCleanupAction 0))]
    [(OwnershipCleanupExpansionResult.Ok expanded)
      (let
        [blocks : i64 (array-length body.blocks)]
        [points : i64 (array-ref expanded.offsets blocks)]
        [loans : i64 (array-length body.loans)]
        [cells : i64 0]
        [work : i64 0]
        [source : (& body OwnershipSource)
          (& (array-ref body.blocks body.entry.index).source)]
        [_reserved : unit
          (unless
            (and
              (ownership-product-charge!
                (&mut cells)
                expanded.remaining.max-state-cells
                points
                loans)
              (ownership-product-charge!
                (&mut cells)
                expanded.remaining.max-state-cells
                points
                loans)
              (ownership-product-charge!
                (&mut cells)
                expanded.remaining.max-state-cells
                points
                loans)
              (ownership-product-charge!
                (&mut cells)
                expanded.remaining.max-state-cells
                points
                loans)
              (ownership-charge!
                (&mut cells)
                expanded.remaining.max-state-cells
                points)
              (ownership-charge!
                (&mut cells)
                expanded.remaining.max-state-cells
                (+ blocks 1))
              (ownership-charge! (&mut work) expanded.remaining.max-work cells))
            (return (ownership-cleanup-observation-failure source)))]
        [_mapping-work : unit
          (let
            [b : i64 0]
            (while (< b blocks)
              (unless
                (ownership-charge!
                  (&mut work)
                  expanded.remaining.max-work
                  (+ (array-length (array-ref expanded.origins b)) 1))
                (return (ownership-cleanup-observation-failure source)))
              (set! b (+ b 1))))]
        [inner-limits : OwnershipLimits
          (OwnershipLimits
            expanded.remaining.max-nodes
            (- expanded.remaining.max-state-cells cells)
            (- expanded.remaining.max-work work))]
        [inner : OwnershipObservation (ownership-observation-new true)]
        [result : OwnershipResult
          (ownership-check-recording
            (& expanded.body)
            inner-limits
            (&mut inner)
            true)]
        [output : OwnershipObservation
          (OwnershipObservation
            true
            inner.complete?
            expanded.offsets
            (__tl_make-array i64 (* points loans))
            (__tl_make-array i64 (* points loans))
            (__tl_make-array i64 (* points loans))
            (__tl_make-array i64 points)
            (__tl_make-array bool (* points loans)))]
        [b : i64 0]
        ;; Resource/structural failure may stop before rows are allocated. Such
        ;; a prefix is explicitly incomplete and never a state certificate.
        (when
          (= (array-length inner.offsets) (+ blocks 1))
          (while (< b blocks)
            (let
              [original-count : i64
                (array-length (array-ref body.blocks b).instructions)]
              [generated-count : i64
                (array-length (array-ref expanded.origins b))]
              [cursor : i64 0]
              [i : i64 0]
              (while (<= i original-count)
                (let
                  [first : i64 cursor]
                  [last : i64 cursor]
                  [bits : i64 0]
                  (while (and
                    (< cursor generated-count)
                    (= (array-ref (array-ref expanded.origins b) cursor) i))
                    (let
                      [failures : i64
                        (array-ref
                          inner.failure-kinds
                          (+ (array-ref inner.offsets b) cursor))]
                      (match (&
                        (array-ref
                          (array-ref expanded.body.blocks b).instructions
                          cursor).operation)
                        [(OwnershipOperation.Read place)
                          (when
                            (and
                              (>= place.index (array-length body.places))
                              (!= (bit-and failures 1) 0))
                            (set! failures (bit-or (bit-and failures 6) 4)))]
                        [_ unit])
                      (set! bits (bit-or bits failures))
                      (set! last cursor)
                      (set! cursor (+ cursor 1))))
                  (when
                    (= i original-count)
                    (set! last generated-count)
                    (set!
                      bits
                      (bit-or
                        bits
                        (array-ref
                          inner.failure-kinds
                          (+ (array-ref inner.offsets b) generated-count)))))
                  (set!
                    (array-ref
                      output.failure-kinds
                      (+ (array-ref output.offsets b) i))
                    bits)
                  (let
                    [from-first : i64
                      (* (+ (array-ref inner.offsets b) first) loans)]
                    [from-last : i64
                      (* (+ (array-ref inner.offsets b) last) loans)]
                    [into : i64 (* (+ (array-ref output.offsets b) i) loans)]
                    [loan : i64 0]
                    (while (< loan loans)
                      (set!
                        (array-ref output.before-expiry (+ into loan))
                        (array-ref inner.before-expiry (+ from-first loan)))
                      (set!
                        (array-ref output.before (+ into loan))
                        (array-ref inner.before (+ from-first loan)))
                      (set!
                        (array-ref output.after (+ into loan))
                        (array-ref inner.after (+ from-last loan)))
                      (set!
                        (array-ref output.live (+ into loan))
                        (array-ref inner.live (+ from-first loan)))
                      (set! loan (+ loan 1))))
                  (set! i (+ i 1))))
              (set! b (+ b 1)))))
        (OwnershipCleanupChecked
          (OwnershipInspection
            (ownership-cleanup-remap-result body (& expanded.origins) result)
            output)
          expanded.actions))]))