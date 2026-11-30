;# Public compile-time syntax and reflection surface.
;#
;# This module owns the stdlib-side declarations for the well-known comptime
;# types described by SPEC 3.7.1.2. The compiler stores macro
;# syntax internally as `AstType.Expr` / `CompilerCtfeValue.Expr`; it verifies these declarations
;# and treats the syntax types as aliases for that internal representation.
;#
;# CTFE still intercepts constructors, reflection helpers, and sequence
;# operations that must rebuild provenance-carrying syntax, because it cannot yet
;# interpret arbitrary stdlib function calls and several constructors attach
;# compiler provenance. Simple `Expr`/`ExprClause` inspectors and dense sequence
;# accessors below are ordinary source bodies so macro code can migrate toward
;# public field and array access without growing the bridge surface.
;: Syntax value passed to and returned from expression macros.
(defenum Expr
  (Bool bool)
  (Int i64)
  (Var String)
  (Splice (Box Expr))
  (If (Box Expr) (Box Expr) (Box Expr))
  (Call (Box Expr) ExprList)
  (Begin ExprList)
  (Quote (Box Expr))
  (Quasiquote (Box Expr))
  (Unquote (Box Expr))
  (UnquoteSplicing (Box Expr)))

;: Dense ordered sequence of syntax expressions.
(defstruct ExprList
  (items (__tl_dyn-array Expr))
  (len i64))

;: Pair of expressions used by clause-oriented macro forms. A clause written
;: with several body forms, `[first form ...]`, holds them as one implicit
;: `begin` in `second`.
(defstruct ExprClause
  (first Expr)
  (second Expr))

;: Dense ordered sequence of expression clauses.
(defstruct ExprClauseList
  (items (__tl_dyn-array ExprClause))
  (len i64))

;: Let-like binding clause used by binding-introducing macro forms.
(defstruct ExprBindingClause
  (name String)
  (has-type bool)
  (ty Expr)
  (init Expr))

;: Dense ordered sequence of binding clauses.
(defstruct ExprBindingClauseList
  (items (__tl_dyn-array ExprBindingClause))
  (len i64))

;: Match pattern syntax value built during macro CTFE.
(defenum Pattern
  (Wildcard)
  (Binding String)
  (Variant String PatternList))

;: Dense ordered sequence of match pattern syntax values.
(defstruct PatternList
  (items (__tl_dyn-array Pattern))
  (len i64))

;: Generated match arm made from a pattern and result expression.
(defstruct MatchArm
  (pattern Pattern)
  (body Expr))

;: Dense ordered sequence of generated match arms.
(defstruct MatchArmList
  (items (__tl_dyn-array MatchArm))
  (len i64))

;: Dense ordered sequence of reflected type descriptors.
(defstruct TypeInfoList
  (items (__tl_dyn-array TypeInfo))
  (len i64))

;: Reflected struct field name and type.
(defstruct TypeField
  (name String)
  (ty TypeInfo))

;: Dense ordered sequence of reflected struct fields.
(defstruct TypeFieldList
  (items (__tl_dyn-array TypeField))
  (len i64))

;: Reflected enum variant payload type.
(defstruct TypeVariantPayload
  (ty TypeInfo))

;: Dense ordered sequence of reflected enum variant payloads.
(defstruct TypeVariantPayloadList
  (items (__tl_dyn-array TypeVariantPayload))
  (len i64))

;: Reflected enum variant name and payload list.
(defstruct TypeVariant
  (name String)
  (payloads TypeVariantPayloadList))

;: Dense ordered sequence of reflected enum variants.
(defstruct TypeVariantList
  (items (__tl_dyn-array TypeVariant))
  (len i64))

;: Reflected nominal type parameter name and resolved type.
(defstruct TypeParam
  (name String)
  (ty TypeInfo))

;: Dense ordered sequence of reflected nominal type parameters.
(defstruct TypeParamList
  (items (__tl_dyn-array TypeParam))
  (len i64))

;: Compile-time reflection descriptor for a TypeLisp type.
(defenum TypeInfo
  (Builtin String)
  (Array (Box TypeInfo) i64)
  (DynArray (Box TypeInfo))
  (Function TypeInfoList (Box TypeInfo))
  (Tuple TypeInfoList)
  (Struct String TypeFieldList)
  (Enum String TypeVariantList)
  (Opaque String)
  (Slice (Box TypeInfo)))

;: Build a bool literal expression during macro CTFE.
(define (expr-bool [value : bool]) : Expr
  (expr-bool value))

;: Build an integer literal expression during macro CTFE.
(define (expr-int [value : i64]) : Expr
  (expr-int value))

;: Build a string literal expression during macro CTFE.
(define (expr-string [value : String]) : Expr
  (expr-string value))

;: Build an opaque binary-data expression from compile-time bytes.
;:
;: The expanded expression has private type `(__tl_dyn-array u8)` and lowers directly to static
;: binary data, without constructing or parsing an array literal.
(define (expr-binary-data [value : String]) : Expr
  (expr-binary-data value))

;: Return true when a captured expression is a string literal.
;:
;: This compile-time-only syntax inspector distinguishes caller literals from
;: expressions that merely produce `String`, without exposing compiler AST
;: internals.
(define (expr-string? [_value : Expr]) : bool
  false)

;: Extract a captured string literal's bytes during macro CTFE.
;:
;: Calling this for a non-literal expression reports a source-located
;: compile-time diagnostic. The fallback body keeps bootstrap source valid;
;: the compiler preserves captured-literal provenance.
(define (expr-string-value [_value : Expr]) : String
  "")

;: Build a variable-reference expression during macro CTFE.
(define (expr-var [name : String]) : Expr
  (expr-var name))

;: Build a struct field access expression during macro CTFE.
(define (expr-struct-get [target : Expr] [field : String]) : Expr
  (expr-struct-get target field))

;: Build a tuple element access expression during macro CTFE.
(define (expr-tuple-ref [target : Expr] [index : i64]) : Expr
  (expr-tuple-ref target index))

;: Build a one-parameter lambda from a hygienic name, reflected parameter
;: type, and an already assembled body expression.
;:
;: The lambda's result type is inferred from `body`. Passing the same value
;: returned by `syntax-name-fresh` to `expr-var` and this builder gives the
;: parameter and every computed projection in `body` one syntax identity.
(define (expr-lambda1
  [_parameter-name : String]
  [_parameter-type : Expr]
  [body : Expr]) : Expr
  body)

;: Build a struct field assignment expression during macro CTFE.
(define (expr-struct-set [target : Expr] [field : String] [value : Expr]) : Expr
  (expr-struct-set target field value))

;: Build an explicit inferred-lifetime shared borrow expression during macro CTFE.
;: The expanded program validates that `place` is a borrowable place.
(define (expr-borrow [place : Expr]) : Expr
  (expr-borrow place))

;: Build an explicit inferred-lifetime mutable borrow expression during macro CTFE.
;: The expanded program validates that `place` is a mutable borrowable place.
(define (expr-mut-borrow [place : Expr]) : Expr
  (expr-mut-borrow place))

;: Build an array-reference expression during macro CTFE.
;: The expanded program validates the target and index types and bounds checks.
(define (expr-array-ref [target : Expr] [index : Expr]) : Expr
  (expr-array-ref target index))

;: Build a move-safe replacement expression during macro CTFE.
;: The expanded program validates that `place` is initialized writable storage.
(define (expr-replace [place : Expr] [replacement : Expr]) : Expr
  (expr-replace place replacement))

;: Build an ordered empty expression argument list during macro CTFE.
(define (expr-list-empty) : ExprList
  (expr-list-empty))

;: Prepend `head` to an ordered expression argument list during macro CTFE.
(define (expr-list-cons [_head : Expr] [_tail : ExprList]) : ExprList
  (comptime-error
    "expr-list-cons CTFE intrinsic reached without compiler interception"))

;: Build an ordinary call expression from a callee expression and ordered arguments.
(define (expr-call [callee : Expr] [args : ExprList]) : Expr
  (expr-call callee args))

;: Build a one-argument shared-borrow call during macro CTFE.
;:
;: Borrowable places are passed directly. A temporary is evaluated once into a
;: fresh inferred local before the call, so the expanded call can lend it for
;: the duration of the invocation.
(define (expr-shared-call1 [callee : Expr] [value : Expr]) : Expr
  (expr-shared-call1 callee value))

;: Build a call with an inferred mutable borrow of `place` and no other arguments.
(define (expr-mut-call0 [callee : Expr] [place : Expr]) : Expr
  (expr-mut-call0 callee place))

;: Build a call with an inferred mutable borrow of `place` and one argument.
(define (expr-mut-call1 [callee : Expr] [place : Expr] [arg : Expr]) : Expr
  (expr-mut-call1 callee place arg))

;: Build a call with an inferred mutable borrow of `place` and two arguments.
(define (expr-mut-call2
  [callee : Expr]
  [place : Expr]
  [first : Expr]
  [second : Expr]) : Expr
  (expr-mut-call2 callee place first second))

;: Concatenate two strings during macro CTFE.
;; lint-allow: deprecated-string-concat
(define (string-concat [left : String] [_right : String]) : String
  left)

;: Alias for `string-concat` during macro CTFE.
;; lint-allow: deprecated-string-concat
(define (string-append [left : String] [_right : String]) : String
  left)

;: Extract a byte range from a comptime string during macro CTFE.
;:
;: Bounds use the `[start, start + len)` contract of `string.substring`.
(define (string-slice [text : String] [_start : i64] [_len : i64]) : String
  text)

;: Render an integer as a string during macro CTFE.
(define (int->string [_value : i64]) : String
  "")

;: Compiler-recognized compatibility entry for macro CTFE diagnostics.
;; lint-allow: redundant-function-name
(define (comptime-error [message : String]) : never
  (comptime-error message))

;: Abort macro CTFE with a source-located diagnostic.
(define (error [message : String]) : never
  (comptime-error message))

;: Mark an expression for unquote-splicing during macro CTFE.
(define (expr-splice [value : Expr]) : Expr
  (expr-splice value))

;: Build an if expression during macro CTFE.
(define (expr-if [cond : Expr] [then-expr : Expr] [else-expr : Expr]) : Expr
  (expr-if cond then-expr else-expr))

;: Build a right-associated conditional chain from an expression sequence.
;:
;: Each sequence item becomes an `if` condition. `when-true` and `when-false`
;: are the terminal branches; `continue-on-true` selects whether the accumulated
;: suffix is placed in the true branch (`true`) or false branch (`false`). This
;: lets user macros construct iterative short-circuit syntax without recursively
;: emitting more macro calls.
(define (expr-list-fold-if
  [items : ExprList]
  [when-true : Expr]
  [when-false : Expr]
  [continue-on-true : bool]) : Expr
  (expr-list-fold-if items when-true when-false continue-on-true))

;: Build a right-associated conditional chain from expression clauses.
;:
;: The final `[else result]` supplies the initial result. A non-`else` final
;: clause yields `missing-final`; an `else` before the final clause yields
;: `else-not-final`. Other clauses become `(if test result suffix)`. This is a
;: sequence primitive, so user macros can construct conditional chains without
;: recursively emitting macro calls.
(define (expr-clause-list-fold-if
  [_items : ExprClauseList]
  [_missing-final : Expr]
  [_else-not-final : Expr]) : Expr
  (comptime-error
    "expr-clause-list-fold-if CTFE intrinsic reached without compiler interception"))

;: Build a wildcard match pattern during macro CTFE.
(define (pattern-wildcard) : Pattern
  (pattern-wildcard))

;: Build a match pattern that binds the scrutinee or payload to `name`.
(define (pattern-binding [name : String]) : Pattern
  (pattern-binding name))

;: Build a typed match binding pattern during macro CTFE.
;:
;: `ty` must be captured type syntax. The generated program performs the
;: ordinary annotation compatibility check when it typechecks the match.
(define (pattern-binding-typed [name : String] [_ty : Expr]) : Pattern
  (pattern-binding name))

;: Build an enum variant pattern by name and payload patterns.
(define (pattern-variant [name : String] [payloads : PatternList]) : Pattern
  (pattern-variant name payloads))

;: Build an empty pattern list.
(define (pattern-list-empty) : PatternList
  (pattern-list-empty))

;: Prepend a pattern to a pattern list.
(define (pattern-list-cons [_head : Pattern] [_tail : PatternList]) : PatternList
  (comptime-error
    "pattern-list-cons CTFE intrinsic reached without compiler interception"))

;: Build `count` binding patterns named `prefix0` through `prefix<count - 1>`.
(define (pattern-list-bindings [prefix : String] [count : i64]) : PatternList
  (pattern-list-bindings prefix count))

;: Build a match arm from a generated pattern and result expression.
(define (match-arm [pattern : Pattern] [body : Expr]) : MatchArm
  (match-arm pattern body))

;: Build an empty match arm list.
(define (match-arm-list-empty) : MatchArmList
  (match-arm-list-empty))

;: Prepend a match arm to a match arm list.
(define (match-arm-list-cons [_head : MatchArm] [_tail : MatchArmList]) : MatchArmList
  (comptime-error
    "match-arm-list-cons CTFE intrinsic reached without compiler interception"))

;: Build a match expression from a scrutinee expression and generated arms.
(define (expr-match [scrutinee : Expr] [arms : MatchArmList]) : Expr
  (expr-match scrutinee arms))

;: Build a single-resource cleanup scope during macro CTFE.
;:
;: When `move-aware` is true, moving the bound resource transfers cleanup
;: responsibility and disarms this scope. This is useful for generated
;: ownership-transfer constructs; false has ordinary `with` semantics.
(define (expr-resource-scope
  [_name : String]
  [_init : Expr]
  [_cleanup : Expr]
  [body : Expr]
  [_move-aware : bool]) : Expr
  body)

;: Build a single-binding inferred-type `let` scope during macro CTFE.
(define (expr-let-scope [_name : String] [_init : Expr] [body : Expr]) : Expr
  body)

;: Build a shared-borrow binding scope during macro CTFE.
;:
;: A borrowable caller place is lent directly. An rvalue is first evaluated
;: once into a hidden owner, then the named binding borrows that owner for the
;: duration of `body`. This preserves caller ownership while giving generated
;: code a reusable stable reference.
(define (expr-shared-let-scope [_name : String] [_init : Expr] [body : Expr]) : Expr
  body)

;; Internal scalar-for planner builders. These remain ordinary bootstrap
;; stubs; macro CTFE replaces them with opaque compiler nodes.
;: Build the ownership state scope for scalar iteration over an owned source.
(define (expr-for-owned-state
  [_source-name : Expr]
  [_index-name : Expr]
  [_source : Expr]
  [body : Expr]) : Expr
  body)

;: Build one inferred-binding step for scalar iteration over an owned source.
(define (expr-for-owned-step
  [_source-name : Expr]
  [_index-name : Expr]
  [_binding-name : Expr]
  [_done-name : Expr]
  [body : Expr]) : Expr
  body)

;: Build one typed-binding step for scalar iteration over an owned source.
(define (expr-for-owned-step-typed
  [_source-name : Expr]
  [_index-name : Expr]
  [_binding-name : Expr]
  [_expected-type : Expr]
  [_done-name : Expr]
  [body : Expr]) : Expr
  body)

;: Build assignment to a variable named by a compile-time string.
(define (expr-set-var [_name : String] [value : Expr]) : Expr
  value)

;: Build a `begin` from an expression list and append a final `unit` value.
;: The final value makes generated statement bodies uniformly unit-typed.
(define (expr-begin-unit [items : ExprList]) : Expr
  (expr-begin-unit items))

;: Build boolean negation during macro CTFE.
(define (expr-not [value : Expr]) : Expr
  value)

;: Build a while loop during macro CTFE.
(define (expr-while [_condition : Expr] [body : Expr]) : Expr
  body)

;: Give identifier text a fresh syntax identity for hygienic generated bindings.
;: Reusing the returned value in builders refers to that same binding.
(define (syntax-name-fresh [text : String]) : String
  text)

;: Return the produced type of a captured expression during macro CTFE.
(define (expr-type [value : Expr]) : Expr
  value)

;: Build an opaque resolved type-literal expression from a reflected type value.
;: The compiler preserves nominal identity and resolved lifetime substitutions.
(define (type-expr [ty : Expr]) : Expr
  ty)

;: Return the public value-level reflection descriptor for a type operand.
(define (type-info [ty : Expr]) : TypeInfo
  (type-info ty))

;: Return the element type of a boxed type during macro CTFE.
;: The compiler replaces this bootstrap body with reflected type syntax.
(define (box-element-type [ty : Expr]) : Expr
  ty)

;: Return the referent type of a shared or mutable reference during macro CTFE.
;: The compiler replaces this bootstrap body with reflected type syntax.
(define (reference-element-type [ty : Expr]) : Expr
  ty)

;: Return the canonical identity string for a module strategy operand.
(define (module-name [module : String]) : String
  module)

;: Return the canonical identity of the module the current macro call expands
;: into, in `type-nominal-module`'s form (`""` for the root file).
(define (current-module) : String
  (comptime-error "current-module is compile-time only"))

;: Return true when a module defines a public value named `name`.
(define (module-value? [_module : String] [_name : String]) : bool
  false)

;: Classify an owner hook on a shared borrow of a nominal receiver followed by
;: the parameters and result of `tail`. The plain `base` spelling and
;: `base-NominalName` are both checked in the canonical owner module.
;: The first expression is an integer status: absent (0), safe (1), unsafe (2),
;: wrong-shaped (3), or ambiguous (4). Status 1 or 2 carries the declaration
;: expression in the second slot, for use in direct call position.
(define (borrowed-owner-hook [_receiver : Expr] [_base : String] [_tail : Expr]) : ExprList
  (comptime-error "borrowed-owner-hook is compile-time only"))

;: Return the signature type of a public module value during macro CTFE.
;: Missing values produce a compile-time diagnostic.
(define (module-value-type [_module : String] [_name : String]) : Expr
  (comptime-error "module-value-type is compile-time only"))

;: Build an expression that refers to an indexed public module value.
;: Missing values produce a compile-time diagnostic.
(define (module-value-expr [_module : String] [_name : String]) : Expr
  (comptime-error "module-value-expr is compile-time only"))

;: Return true when `signature` is exactly `(& T) -> String` for `value-type`.
(define (function-shared-borrow-returns-string?
  [_signature : Expr]
  [_value-type : Expr]) : bool
  false)

;: Return true when a module strategy exports a macro hook with `name`.
(define (module-export-macro? [_module : String] [_name : String]) : bool
  false)

;; `stdlib.comptime` cannot import the runtime `str_cat` macro because that
;; macro depends on these CTFE declarations.
;: Build an expression that calls a macro hook exported by a module strategy.
(define (module-hook [module : String] [name : String]) : Expr
  (expr-var
    (stdlib.comptime.string-concat
      (stdlib.comptime.string-concat module ".")
      name)))

;: Return true when an expression is a bool literal.
(define (expr-bool? [value : Expr]) : bool
  (match value
    [(Bool _) true]
    [_ false]))

;: Extract the bool literal payload from an expression.
(define (expr-bool-value [value : Expr]) : bool
  (match value
    [(Bool found) found]
    [_ false]))

;: Return true when an expression is an if expression.
(define (expr-if? [value : Expr]) : bool
  (match value
    [(If _ _ _) true]
    [_ false]))

;: Extract an if expression's condition.
(define (expr-if-cond [value : Expr]) : Expr
  (match value
    [(If cond _ _) cond]
    [_ value]))

;: Extract an if expression's then branch.
(define (expr-if-then [value : Expr]) : Expr
  (match value
    [(If _ then-expr _) then-expr]
    [_ value]))

;: Extract an if expression's else branch.
(define (expr-if-else [value : Expr]) : Expr
  (match value
    [(If _ _ else-expr) else-expr]
    [_ value]))

;; This module defines the AST constructors used by the implicit dotted-place
;; macros. Keep its own projections on the private parser bridge so compiling
;; stdlib.comptime cannot recursively depend on those macros.
;: Return the number of items in an expression list.
(define (expr-list-length [items : ExprList]) : i64
  (__tl_struct-get items len))

;: Return an expression list item by index.
(define (expr-list-nth [items : ExprList] [index : i64]) : Expr
  ;; A bootstrap stub: macro CTFE evaluates this accessor natively, index
  ;; check included. An element of the owned list cannot be moved out of
  ;; its array here.
  (expr-list-nth items index))

;: Resolve a captured type-literal expression list item as a type operand.
(define (expr-list-type-nth [items : ExprList] [index : i64]) : Expr
  (expr-list-nth items index))

;: Return the first expression from a clause.
(define (expr-clause-first [clause : ExprClause]) : Expr
  (match clause
    [(ExprClause first _) first]))

;: Return the second expression from a clause.
(define (expr-clause-second [clause : ExprClause]) : Expr
  (match clause
    [(ExprClause _ second) second]))

;: Return the number of clauses in a clause list.
(define (expr-clause-list-length [items : ExprClauseList]) : i64
  (__tl_struct-get items len))

;: Return a clause list item by index.
(define (expr-clause-list-nth [items : ExprClauseList] [index : i64]) : ExprClause
  ;; A bootstrap stub: macro CTFE evaluates this accessor natively, index
  ;; check included. An element of the owned list cannot be moved out of
  ;; its array here.
  (expr-clause-list-nth items index))

;: Convert clause first expressions into an expression list.
;: This remains intrinsic because conversion rebuilds bracket-clause syntax
;: expressions with compiler-owned provenance.
(define (expr-clause-list->expr-list [_items : ExprClauseList]) : ExprList
  (comptime-error
    "expr-clause-list->expr-list CTFE intrinsic reached without compiler interception"))

;: Return the user-facing binding name from a binding clause.
(define (expr-binding-clause-name [clause : ExprBindingClause]) : String
  (__tl_struct-get clause name))

;: Return true when a binding clause includes an explicit type annotation.
(define (expr-binding-clause-has-type? [clause : ExprBindingClause]) : bool
  (__tl_struct-get clause has-type))

;: Return the explicit type annotation syntax from a typed binding clause.
(define (expr-binding-clause-type [clause : ExprBindingClause]) : Expr
  (__tl_struct-get clause ty))

;: Return the initializer expression from a binding clause.
(define (expr-binding-clause-init [clause : ExprBindingClause]) : Expr
  (__tl_struct-get clause init))

;: Return the canonical `module/name` identity of the module-level function a
;: binding clause's initializer calls directly, such as `"stdlib.iterator/range"`
;: for `(iterator.range 0 n)`, as the compiler resolved the call where the
;: macro was called. Return `""` when the initializer is not such a call or
;: the compiler cannot be sure which function it calls.
(define (expr-binding-clause-init-callee [_clause : ExprBindingClause]) : String
  "")

;: Return the argument expressions of a call expression, or an empty list for
;: any other expression. Source spans and caller-origin markers around the
;: expression are looked through.
(define (expr-call-args [value : Expr]) : ExprList
  (match value
    [(Call _ args) args]
    [_ (expr-list-empty)]))

;: Return the number of binding clauses in a binding-clause list.
(define (expr-binding-clause-list-length [items : ExprBindingClauseList]) : i64
  (__tl_struct-get items len))

;: Return a binding-clause list item by index.
(define (expr-binding-clause-list-nth
  [items : ExprBindingClauseList]
  [index : i64]) : ExprBindingClause
  ;; A bootstrap stub: macro CTFE evaluates this accessor natively, index
  ;; check included. An element of the owned list cannot be moved out of
  ;; its array here.
  (expr-binding-clause-list-nth items index))

;: Convert binding clauses back into bracket-clause operand syntax.
;: This remains intrinsic because conversion rebuilds bracket-clause syntax
;: expressions with compiler-owned provenance.
(define (expr-binding-clause-list->expr-list [items : ExprBindingClauseList]) : ExprList
  (expr-binding-clause-list->expr-list items))