;; explain_cli_core.tl - Long-form diagnostic code explanations.
;; Published codes and meanings are append-only.
(import stdlib.iterator)
(import stdlib.io)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import compiler_diagnostic as cdiag)
(import diagnostic_explain_workflows as workflows)

(defenum DiagnosticExplainLookup
  (DiagnosticExplainUnknown)
  (DiagnosticExplainDetailed String))

(define (diagnostic-explain-help-text)
  (:cold) : String
  "Usage:
    typelisp explain <code>
    typelisp explain --list
    typelisp explain --search <term>

Summary:
    Explain, list, or search TypeLisp diagnostic codes. Code lookup is
    ASCII case-insensitive.
")

(define (diagnostic-explain-e0100)
  (:cold) : String
  "E0100: parse error

Description:
    The parser rejected a form for a reason that has no more specific parse
    code yet: an unknown or duplicate metadata key, removed or deferred
    syntax, or a constraint between metadata. Unbalanced delimiters (E0101),
    malformed tokens (E0102), malformed forms (E0103) and invalid pattern
    syntax (E0104) have their own codes. The message and highlighted span
    identify the construct.

Minimal failing example:
    (define (main) : i64
      (box-get (box 42)))

Fix:
    Follow the message. Here `box-get` was removed; read the box with
    `deref`.

Corrected example:
    (define (main) : i64
      (deref (box 42)))

See also:
    SPEC.md, \"Grammar (informal)\"; docs/diagnostic-codes.md.
")

(define (diagnostic-explain-e0101)
  (:cold) : String
  "E0101: unbalanced delimiter

Description:
    A `(` or `[` is never closed, a `)` or `]` closes nothing, a closing
    delimiter does not match the one that opened its form, or the input ends
    inside a form. The span points at the delimiter that has no partner.

Minimal failing example:
    (define (main) : i64
      (+ 1 2)

Fix:
    Close every form with the delimiter that opened it.

Corrected example:
    (define (main) : i64
      (+ 1 2))

See also:
    SPEC.md, \"Lexical structure\"; SPEC.md, \"Grammar (informal)\".
")

(define (diagnostic-explain-e0102)
  (:cold) : String
  "E0102: malformed token

Description:
    The source holds text that is not a TypeLisp token: an unexpected
    character, a malformed integer literal, an unterminated string or
    character literal, an unknown escape, or a dotted field access with an
    empty or numeric field name.

Minimal failing example:
    (define (main) : i64
      (cast '\\q' : i64))

Fix:
    Write the token in its lexical form. Here `\\q` is not an escape; use
    `\\t` for a tab, or `\\\\` for a backslash.

Corrected example:
    (define (main) : i64
      (cast '\\t' : i64))

See also:
    SPEC.md, \"Lexical structure\".
")

(define (diagnostic-explain-e0103)
  (:cold) : String
  "E0103: malformed form

Description:
    A special form or declaration does not have the shape it requires: an
    operand is missing, extra or misplaced, or has the wrong syntactic kind
    (a symbol, string, integer, binding or type where the form needs another).
    The message names the form and what it expects.

Minimal failing example:
    (define (main) : i64
      (if true 1))

Fix:
    Write the form with every part it requires. `if` needs both branches;
    use `when` or `unless` for a one-sided conditional.

Corrected example:
    (define (main) : i64
      (if true 1 0))

See also:
    SPEC.md, \"Grammar (informal)\".
")

(define (diagnostic-explain-e0104)
  (:cold) : String
  "E0104: invalid pattern syntax

Description:
    A match pattern is not written in a pattern form: a list whose head is
    not a pattern constructor, or a slice pattern whose `&` rest marker is
    repeated, glued to its binding, or not followed by exactly one binding or
    `_`. A pattern that parses but does not fit its scrutinee is E0213.

Minimal failing example:
    (define (first-or-zero [items : (& (Slice i64))]) : i64
      (match items
        [(slice first &rest) first]
        [_ 0]))

Fix:
    Separate the rest marker from its binding.

Corrected example:
    (define (first-or-zero [items : (& (Slice i64))]) : i64
      (match items
        [(slice first & rest) first]
        [_ 0]))

See also:
    SPEC.md, \"pattern matching\"; E0213.
")

(define (diagnostic-explain-e0200)
  (:cold) : String
  "E0200: unclassified typecheck error

Description:
    E0200 is the internal fallback that tc-canonical-diagnostic assigns when
    a typecheck diagnostic arrives without a code. One public path still
    reaches it today. A qualified call can refer to a module outside the
    caller's imports.

Minimal failing example:
    (define (main) : i64
      (string.string-length \"hello\"))

Fix:
    Import the module that defines the qualified name. In macro-generated
    code, check imports at the template definition. For other E0200 errors,
    report the source and diagnostic so the producer can be classified.

Corrected example:
    (import stdlib.string)
    (define (main) : i64
      (string.string-length \"hello\"))

See also:
    CONTRIBUTING.md; docs/compiler-architecture.md, \"Diagnostics\".
")

(define (diagnostic-explain-e0201)
  (:cold) : String
  "E0201: unbound name

Description:
    A value or type name was used where no visible definition, parameter, or
    import provides it.

Minimal failing example:
    (define (main) : i64
      missing-value)

Fix:
    Define the name before using it, correct its spelling, or import the module
    that provides it.

Corrected example:
    (define missing-value : i64 42)
    (define (main) : i64
      missing-value)

See also:
    SPEC.md, \"Names and bindings\"; README.md, \"Modules\".
")

(define (diagnostic-explain-e0202)
  (:cold) : String
  "E0202: arity mismatch

Description:
    A function, constructor, builtin, or pattern received the wrong number of
    arguments.

Minimal failing example:
    (define (add [left : i64] [right : i64]) : i64
      (+ left right))
    (define (main) : i64
      (add 1))

Fix:
    Supply exactly the parameters required by the declaration. Here, call
    `(add 1 2)`.

Corrected example:
    (define (add [left : i64] [right : i64]) : i64
      (+ left right))
    (define (main) : i64
      (add 1 2))

See also:
    SPEC.md, \"Functions\" and \"Pattern matching\".
")

(define (diagnostic-explain-e0203)
  (:cold) : String
  "E0203: non-exhaustive match

Description:
    A match expression does not cover every possible value of its scrutinee.

Minimal failing example:
    (defenum Choice (Yes) (No))
    (define (score [choice : Choice]) : i64
      (match choice
        [(Yes) 1]))

Fix:
    Add an arm for every missing variant, or use a wildcard arm when one
    fallback behavior is correct. Here, add `[(No) 0]`.

Corrected example:
    (defenum Choice (Yes) (No))
    (define (score [choice : Choice]) : i64
      (match choice
        [(Yes) 1]
        [(No) 0]))

See also:
    SPEC.md, \"Pattern matching\"; tests/safety/generated_match_pattern_non_exhaustive_reject.tl.
")

(define (diagnostic-explain-e0204)
  (:cold) : String
  "E0204: unknown struct field

Description:
    A field access or update names a field that the struct does not declare.

Minimal failing example:
    (defstruct Point (x i64) (y i64))
    (define (main) : i64
      (let [point : Point (Point 1 2)] point.z))

Fix:
    Use one of the fields listed by the diagnostic, or add the intended field
    to the struct definition. Here, use `point.x` or `point.y`.

Corrected example:
    (defstruct Point (x i64) (y i64))
    (define (main) : i64
      (let [point : Point (Point 1 2)] point.x))

See also:
    SPEC.md, \"Structs\"; src/tests/compiler_check_smoke.tl.
")

(define (diagnostic-explain-e0205)
  (:cold) : String
  "E0205: region escape

Description:
    A value tied to an arena or lexical region would outlive its storage.
    Macro diagnostics identify expansion and invocation locations when known.

Minimal failing example:
    (import stdlib.string)
    (define (main) : String
      (with-arena phase (string.int->string 41)))

Fix:
    Consume the value before leaving its scope, or use `with-escape` for a
    supported owned clone. Returning a length computed inside is also safe.

Corrected example:
    (import stdlib.string)
    (define (main) : i64
      (with-arena phase (string.string-length (string.int->string 41))))

See also:
    SPEC.md, \"Arena regions\"; tests/safety/region_escape_reject.tl.
")

(define (diagnostic-explain-e0206)
  (:cold) : String
  "E0206: type mismatch

Description:
    An expression's inferred type does not match the type required there.

Minimal failing example:
    (define (main) : i64
      true)

Fix:
    Produce the required type, or change the declaration when that is the
    intended contract. Here, return an `i64` such as `0`.

Corrected example:
    (define (main) : i64
      0)

See also:
    SPEC.md, \"Types\" and \"Type checking\".
")

(define (diagnostic-explain-e0207)
  (:cold) : String
  "E0207: borrow violation

Description:
    A borrow conflicts with another live borrow, or a place is mutated or
    moved while it is still borrowed.

Minimal failing example:
    (define (main) : i64
      (let [n : i64 1]
        [r : (& n i64) (& n)]
        (set! n 2)
        (deref r)))

Fix:
    Finish the write before borrowing n. The shared borrow then covers
    only the read.

Corrected example:
    (define (main) : i64
      (let [n : i64 1]
        (set! n 2)
        (let [r : (& n i64) (& n)]
          (deref r))))

See also:
    SPEC.md, \"Borrowing\"; tests/safety/mutable_reference_reject.tl.
")

(define (diagnostic-explain-e0208)
  (:cold) : String
  "E0208: move violation

Description:
    An owning value or projection was consumed and then used again, or a move
    was attempted through a global/shared place that cannot transfer ownership.
    A non-Copy value read through a `(& T)` or `(&mut T)` reference is not
    owned by the reader: passing, binding, constructing with or returning it
    by value would move it out of the reference.

Minimal failing example:
    (defstruct Item (name String) (id i64))
    (define (item-id [item : Item]) : i64 item.id)
    (define (read-id [item : (& Item)]) : i64
      (item-id (deref item)))

Fix:
    Use the value only before it is consumed, transfer it once, or explicitly
    clone data whose type supports an independent owned copy. For a value
    read through a reference, borrow it with `(& ...)` instead.

Corrected example:
    (defstruct Item (name String) (id i64))
    (define (item-id [item : (& Item)]) : i64 item.id)
    (define (read-id [item : (& Item)]) : i64
      (item-id item))

See also:
    SPEC.md, \"Move semantics\"; tests/safety/box_take_use_after_move_reject.tl;
    tests/safety/move_out_of_reference_call_arg_reject.tl.
")

(define (diagnostic-explain-e0209)
  (:cold) : String
  "E0209: unsafe context required

Description:
    A raw pointer, syscall, arena-control, or other unchecked operation was
    requested outside an `unsafe` form.

Minimal failing example:
    (define (read [pointer : (Ptr i64)]) : i64
      (ptr-read pointer))

Fix:
    Accept a checked reference when the caller can borrow a live integer.

Corrected example:
    (define (read [value : (& i64)]) : i64
      (deref value))

See also:
    SPEC.md, \"Unsafe operations\"; tests/safety/safe_raw_pointer_read_reject.tl.
")

(define (diagnostic-explain-e0210)
  (:cold) : String
  "E0210: lifetime mismatch

Description:
    A reference lifetime is missing, ambiguous, or too short for where the
    reference would be stored, passed, or returned.

Minimal failing example:
    (define (bad [value : (& source i64)]) : (& source i64)
      (let [local : i64 1]
        (& source local)))

Fix:
    Tie returned references to input lifetimes, preserve the source lifetime
    in annotations, or keep the reference inside the shorter scope.

Corrected example:
    (define (identity [value : (& source i64)]) : (& source i64)
      value)

See also:
    SPEC.md, \"Reference lifetimes\"; tests/safety/signature_lifetime_alias_local_return_reject.tl.
")

(define (diagnostic-explain-e0211)
  (:cold) : String
  "E0211: resource ownership violation

Description:
    A cleanup-owning resource would be leaked, overwritten, moved out of its
    cleanup scope, or stored where cleanup cannot be guaranteed.

Minimal failing example:
    (import stdlib.sync)
    (import (sync.mutex i64) as mutex_i64)
    (define (bad [mutex : (& mutex mutex_i64.Mutex)]) : i64
      (let [guard : mutex_i64.Guard (mutex_i64.lock mutex)]
        (mutex_i64.get guard)))

Fix:
    Acquire cleanup-required resources with `with`, retain their owner through
    cleanup, and move or clean up an initialized owner before overwrite.

Corrected example:
    (import stdlib.sync)
    (import (sync.mutex i64) as mutex_i64)
    (define (bad [mutex : (& mutex mutex_i64.Mutex)]) : i64
      (with ([guard (mutex_i64.lock mutex) mutex_i64.unlock])
        (mutex_i64.get guard)))

See also:
    SPEC.md, \"Cleanup ownership\"; tests/safety/sync_mutex_guard_let_reject.tl.
")

(define (diagnostic-explain-e0212)
  (:cold) : String
  "E0212: arena ownership violation

Description:
    An arena control operation requires the live direct owner, but received an
    alias, shadowed value, ordinary handle, or missing owner proof.

Minimal failing example:
    (import stdlib.arena)
    (define (main) : i64
      (let [owner : arena.Arena (arena.current)]
        [phase : arena.ArenaPhase (arena.phase owner)]
        (arena.rewind-safe! phase)
        0))

Fix:
    Perform phase, rewind, and destroy operations where the direct owner is in
    scope. Do not pass or capture ordinary handles across owner boundaries.

Corrected example:
    (import stdlib.arena)
    (define (main) : i64
      (let [owner : arena.Arena (arena.make)]
        [phase : arena.ArenaPhase (arena.phase owner)]
        (arena.rewind-safe! phase)
        (arena.destroy-safe! owner)
        0))

See also:
    SPEC.md, \"Arena ownership\"; tests/safety/arena_phase_non_direct_owner_reject.tl.
")

(define (diagnostic-explain-e0213)
  (:cold) : String
  "E0213: invalid pattern

Description:
    A match, tuple, struct, or box pattern has the wrong shape, contains a
    refutable subpattern where only binding is allowed, or is unreachable.

Minimal failing example:
    (defstruct Point (x i64) (y i64))
    (define (main [point : Point]) : i64
      (match point
        [(Point x y) (+ x y)]
        [_ 0]))

Fix:
    Use the pattern forms allowed for the scrutinee and context. Move value
    tests into nested matches, and remove arms hidden by an earlier wildcard.

Corrected example:
    (defstruct Point (x i64) (y i64))
    (define (main [point : Point]) : i64
      (match point
        [(Point x y) (+ x y)]))

See also:
    SPEC.md, \"Pattern matching\"; tests/safety/struct_match_pattern_unreachable_reject.tl.
")

(define (diagnostic-explain-e0214)
  (:cold) : String
  "E0214: SPMD restriction

Description:
    An operation is not uniform, lane-safe, or supported in the current SPMD
    `foreach`, reduce, scan, broadcast, shuffle, or masked execution context.

Minimal failing example:
    (define (main) : i64
      (let [items : (Array i64 3) (array 1 2 3)] [sum : i64 0]
        (foreach ([i : i64 0 3])
          (set! sum (+ sum (array-ref items i))))
        sum))

Fix:
    Use a sum reduction to combine the lane values.

Corrected example:
    (define (main) : i64
      (let [items : (Array i64 3) (array 1 2 3)]
        (spmd-reduce sum ([i : i64 0 3]) 0 (array-ref items i))))

See also:
    SPEC.md, section 5.15; tests/safety/spmd_outer_mutation_reject.tl.
")

(define (diagnostic-explain-e0215)
  (:cold) : String
  "E0215: invalid storage place

Description:
    An operation that mutates, borrows, replaces, or takes storage received a
    temporary, invalid projection, or place without the required ownership.

Minimal failing example:
    (defstruct Pair (x i64) (y i64))
    (define (main) : unit
      (set! (Pair 1 2).x 3))

Fix:
    Bind the value to a mutable local or use a valid field/element projection
    rooted in owned storage before applying the place operation.

Corrected example:
    (defstruct Pair (x i64) (y i64))
    (define (main) : unit
      (let [pair (Pair 1 2)]
        (set! pair.x 3)))

See also:
    SPEC.md, \"Places and assignment\"; tests/safety/struct_field_set_temporary_reject.tl.
")

(define (diagnostic-explain-e0216)
  (:cold) : String
  "E0216: control-flow misuse

Description:
    `break` or `continue` appears without an enclosing scalar loop that it can
    target, or crosses a function/lambda boundary.

Minimal failing example:
    (define (main) : unit
      (break))

Fix:
    Put the operation directly inside the intended `while`, or return from a
    helper/lambda and let the enclosing loop decide whether to stop.

Corrected example:
    (define (main) : unit
      (while true (break)))

See also:
    SPEC.md, \"Loops\"; tests/safety/while_break_outside_reject.tl.
")

(define (diagnostic-explain-e0217)
  (:cold) : String
  "E0217: thread-safety violation

Description:
    A spawned task or channel would carry a raw pointer, scoped arena value,
    reference, or other value whose ownership cannot safely cross the thread boundary.

Minimal failing example:
    (import stdlib.thread)
    (import (thread.handle i64) as thread_i64)
    (import stdlib.string)
    (define (main) : i64
      (let [text : String \"hello\"]
        (match (thread_i64.spawn (lambda () : i64 (string.string-length text)))
          [(thread_i64.I64SpawnErr _) 1]
          [(thread_i64.I64SpawnOk worker)
            (match (thread_i64.join worker)
              [(thread_i64.I64JoinErr _) 2]
              [(thread_i64.I64JoinOk value) value])])))

Fix:
    Compute the length on the owning thread. The worker captures a copy
    of the integer.

Corrected example:
    (import stdlib.thread)
    (import (thread.handle i64) as thread_i64)
    (import stdlib.string)
    (define (main) : i64
      (let [text : String \"hello\"]
        [size : i64 (string.string-length text)]
        (match (thread_i64.spawn (lambda () : i64 size))
          [(thread_i64.I64SpawnErr _) 1]
          [(thread_i64.I64SpawnOk worker)
            (match (thread_i64.join worker)
              [(thread_i64.I64JoinErr _) 2]
              [(thread_i64.I64JoinOk value) value])])))

See also:
    docs/concurrency-and-simd.md; tests/safety/thread_spawn_i64_string_capture_reject.tl.
")

(define (diagnostic-explain-e0218)
  (:cold) : String
  "E0218: compile-time constraint

Description:
    A form requires a compile-time type, count, or local capability, but the
    supplied value is runtime-only, negative, or otherwise unavailable then.

Minimal failing example:
    (define (make-items [count : i64]) : (Array i64 3)
      (make-array i64 count))

Fix:
    Supply the requested constant/type through a compile-time form, or use the
    dynamic runtime operation when the value is intentionally computed at runtime.

Corrected example:
    (define (make-items) : (Array i64 3)
      (make-array i64 3))

See also:
    SPEC.md, \"Compile-time evaluation\"; tests/safety/fixed_make_array_runtime_count_reject.tl.
")

(define (diagnostic-explain-e0219)
  (:cold) : String
  "E0219: unsafe callable effect erasure

Description:
    A function or extern declared unsafe was used as a plain function value.
    The ordinary function-pointer type cannot retain its required unsafe-call
    effect, so storing, passing, returning, branching over, or capturing the
    value would allow a later safe call.

Minimal failing example:
    (unsafe (define (danger [value : i64]) : i64 value))
    (define (main) : i64
      (let [leaked : (-> i64 i64) (unsafe danger)]
        (leaked 42)))

Fix:
    Call the unsafe declaration directly inside the smallest explicit unsafe
    expression. To expose a safe callable, write a wrapper whose own body
    performs that explicit unsafe call and documents the required invariant.

Corrected example:
    (unsafe (define (danger [value : i64]) : i64 value))
    (define (main) : i64 (unsafe (danger 42)))

See also:
    SPEC.md, \"(unsafe declaration)\"; tests/safety/unsafe_callable_value_launder_reject.tl.
")

(define (diagnostic-explain-e0220)
  (:cold) : String
  "E0220: global written outside its module

Description:
    Every module can read another module's globals, but only the module that
    declares a global may write it. Assigning to the global or to a field,
    tuple element, array element or deref projection reached from it, using
    replace! on it, or taking &mut of it from another module is rejected
    under every import spelling, even inside unsafe. Code that a
    macro expands into a module is checked as that module's code.

Setup in an empty directory (shell):
    printf '%s\\n' '(define count : i64 0)' > counter.tl

Minimal failing example:
    printf '%s\\n' '(import counter.count)
    (define (main) : i64 (set! count 5) count)' > main.tl
    typelisp check main.tl

Fix:
    Give the counter module a setter and call it from main.

Corrected example:
    printf '%s\\n' '(define count : i64 0)
    (define (set-count! [n : i64]) : unit (set! count n))' > counter.tl
    printf '%s\\n' '(import counter)
    (define (main) : i64 (counter.set-count! 5) counter.count)' > main.tl
    typelisp check main.tl

See also:
    SPEC.md, \"Default visibility\"; tests/safety/foreign_global_selected_set_reject.tl.
")

(define (diagnostic-explain-e0221)
  (:cold) : String
  "E0221: opaque representation used outside its module family

Description:
    A struct or enum declared with (:opaque) keeps its representation inside
    its module family: the defining module and its dotted descendant modules
    from the same package or source root. Elsewhere the type's name stays
    usable only behind Ptr, MutPtr, & and &mut. Constructing it, initializing
    it, projecting, setting or borrowing its fields, matching its variants or
    fields, holding it by value in a parameter, return, let, field,
    payload, global, tuple, array or Box, and reading or writing it by value
    through ptr-read, ptr-write!, ptr-offset, deref or a Box are rejected,
    even inside unsafe. A
    (module ...) declaration does not join a family from another package, and
    code a macro expands into a module is checked as that module's code.

Setup in an empty directory (shell):
    printf '%s\\n' '(module db)
    (defstruct Connection (:opaque) (fd i64))' > db.tl

Minimal failing example:
    printf '%s\\n' '(import db.Connection)
    (define (main) : i64 (let [c (Connection 3)] c.fd))' > main.tl
    typelisp check main.tl

Fix:
    Move construction and field access into the defining module.

Corrected example:
    printf '%s\\n' '(module db)
    (defstruct Connection (:opaque) (fd i64))
    (define (descriptor) : i64 (let [c (Connection 3)] c.fd))' > db.tl
    printf '%s\\n' '(import db.descriptor)
    (define (main) : i64 (descriptor))' > main.tl
    typelisp check main.tl

See also:
    SPEC.md, \"Opaque aggregates\"; tests/safety/opaque_foreign_construct_reject.tl.
")

(define (diagnostic-explain-e0222)
  (:cold) : String
  "E0222: call may write a borrowed global

Description:
    A call can assign, mutably borrow or take the address of a global while
    an explicit or automatic borrow of that global is live. The write may
    occur in a transitive callee. The diagnostic names the global and a call
    chain to the writer; its secondary label identifies the live borrow.
    Earlier arguments and borrowed match scrutinees also keep loans live.
    Indirect calls conservatively include functions and lambdas whose values
    are taken anywhere in the program. Package interfaces expose no global
    places; calls with unavailable bodies conservatively include consumer
    callbacks. Package source checks include its own globals normally.

Minimal failing example:
    (defstruct Cell (value i64))
    (define g : Cell (Cell 1))
    (define (reset!) : unit (set! g (Cell 9)))
    (define (observe [c : (& c Cell)]) : i64
      (reset!)
      c.value)
    (define (main) : i64 (observe (& g)))

Fix:
    Finish reading through the borrow before calling the writer. For a Copy
    value, pass a by-value copy instead. Alternatively, make the mutation
    explicit through an &mut parameter so ordinary exclusivity checks apply.

Corrected example:
    (defstruct Cell (value i64))
    (define g : Cell (Cell 1))
    (define (reset!) : unit (set! g (Cell 9)))
    (define (observe [snapshot : i64]) : i64
      (reset!)
      snapshot)
    (define (main) : i64 (observe g.value))

See also:
    SPEC.md, \"Global places\"; E0207 (borrow violation).
")

(define (diagnostic-explain-e0301)
  (:cold) : String
  "E0301: cannot read source module

Description:
    Loading an entry or imported module could not find its source file or an
    embedded standard-library source. The primary path is the resolved file.

Setup in an empty directory (shell):
    printf '%s\\n' '(import helper)
    (define (main) : i64 (helper.answer))' > main.tl

Minimal failing example:
    typelisp check main.tl

Fix:
    Create the module, correct its dotted name, or supply its source root with
    `--stdlib-root`. Check the resolved path, including its case. An error inside
    an existing imported file instead keeps that file's parse/typecheck code.

Corrected example:
    printf '%s\\n' '(define (answer) : i64 42)' > helper.tl
    typelisp check main.tl

See also:
    SPEC.md, section 4.4 (modules and imports); E0303 (import resolution).
")

(define (diagnostic-explain-e0302)
  (:cold) : String
  "E0302: cannot read included file

Description:
    An include-str, include-str-comptime, include-str-lzss or include-bin form
    could not find the file whose bytes it must embed. The diagnostic names
    both the importing file and the resolved include path.

Setup in an empty directory (shell):
    printf '%s\\n' '(include-str contents \"message.txt\")
    (define (main) : i64 0)' > main.tl

Minimal failing example:
    typelisp check main.tl

Fix:
    Supply the file or correct the path relative to the including source.
    A file with zero bytes is valid; an absent file is not an empty include.

Corrected example:
    printf '%s\\n' 'hello' > message.txt
    typelisp check main.tl

See also:
    SPEC.md, sections 4.4.6 and 4.4.7 (include forms); E0301 (source modules).
")

(define (diagnostic-explain-e0303)
  (:cold) : String
  "E0303: cannot resolve import or include

Description:
    The loader cannot resolve a module, selected-import shape or include path
    under the current source roots and package dependency declarations. This
    includes an unknown pkg: alias in an include-str, include-str-comptime,
    include-str-lzss or include-bin path. The primary span is the import or
    include form; the message states the resolution constraint.

Setup in an empty directory (shell):
    printf '%s\\n' '(define (answer) : i64 42)' > helper.tl

Minimal failing example:
    printf '%s\\n' '(import helper.answer.extra)
    (define (main) : i64 0)' > main.tl
    typelisp check main.tl

Fix:
    Import a module or one item from a loadable module, using its dotted name.
    Declare package aliases and prepare dependency sources before using them.
    For a package-qualified include such as `pkg:missing/data.txt`, declare
    the alias `missing` in the manifest or use the correct existing alias.
    Relative includes resolve from the including file.
    Ordinary import cycles are valid and terminate through load-once handling.

Corrected example:
    printf '%s\\n' '(import helper.answer)
    (define (main) : i64 (answer))' > main.tl
    typelisp check main.tl

See also:
    SPEC.md, section 4.4 (modules, imports and includes); E0304 (selected item).
")

(define (diagnostic-explain-e0304)
  (:cold) : String
  "E0304: missing selected import item

Description:
    A module loaded successfully but does not declare the selected item. A
    pending module generator is completed before absence is diagnosed.

Setup in an empty directory (shell):
    printf '%s\\n' '(define (answer) : i64 42)' > helper.tl

Minimal failing example:
    printf '%s\\n' '(import helper.absent)
    (define (main) : i64 0)' > main.tl
    typelisp check main.tl

Fix:
    Correct the selected item's name or define it in the imported module.
    The primary span is the selecting import, rather than the loaded file.

Corrected example:
    printf '%s\\n' '(import helper.answer)
    (define (main) : i64 (answer))' > main.tl
    typelisp check main.tl

See also:
    SPEC.md, section 4.4 (selected imports); E0303 (import resolution).
")

(define (diagnostic-explain-e0305)
  (:cold) : String
  "E0305: ambiguous import binding

Description:
    Distinct imports bind the same name, or an unqualified import collides with
    a local declaration. The primary span is the import; a recorded local
    declaration also receives a secondary label, with its own source path.

Minimal failing example:
    (import stdlib.byte_le.byte-le-byte)
    (define (byte-le-byte) : i64 0)
    (define (main) : i64 0)

Fix:
    Give the import a distinct name with as, rename the local declaration, or
    import the module and use qualified access. This rule applies even when
    the conflicting name is unused and regardless of declaration order.

Corrected example:
    (import stdlib.byte_le.byte-le-byte as read-byte)
    (define (byte-le-byte) : i64 0)
    (define (main) : i64 0)

See also:
    SPEC.md, section 4.4 (import namespaces); E0304 (selected imports).
")

(define (diagnostic-explain-e0307)
  (:cold) : String
  "E0307: duplicate module declaration

Description:
    A source has multiple module headers or repeats a nested module body with
    the same identity. Loading one module through several imports is valid and
    does not create a second declaration.

Minimal failing example:
    (module first)
    (module second)
    (define (main) : i64 0)

Fix:
    Keep one file-level module header. Give separate nested module bodies
    distinct identities, or combine their declarations in one body.

Corrected example:
    (module first)
    (define (main) : i64 0)

See also:
    SPEC.md, section 4.4 (modules and load-once imports); E0303 (resolution).
")

(define (diagnostic-explain-ascii-fold-char [c : char])
  (:cold) : char
  (if (and (>= c 'A') (<= c 'Z'))
    (cast (+ (cast c : i64) 32) : char)
    c))

(define (diagnostic-explain-ascii-case-eq
  [left : (& left str)]
  [right : (& right str)])
  (:cold) : bool
  (let
    [left-n : i64 (string.string-length left)]
    [right-n : i64 (string.string-length right)]
    [index : i64 0]
    [same : bool (= left-n right-n)]
    (while (and same (< index left-n))
      (if (=
        (diagnostic-explain-ascii-fold-char (string.string-ref left index))
        (diagnostic-explain-ascii-fold-char (string.string-ref right index)))
        unit
        (set! same false))
      (+= index 1))
    same))

(define (diagnostic-explain-ascii-case-contains
  [haystack : (& haystack str)]
  [needle : (& needle str)])
  (:cold) : bool
  (let
    [haystack-n : i64 (string.string-length haystack)]
    [needle-n : i64 (string.string-length needle)]
    [start : i64 0]
    [found : bool (= needle-n 0)]
    (while (and (not found) (<= (+ start needle-n) haystack-n))
      (let
        [offset : i64 0]
        [same : bool true]
        (while (and same (< offset needle-n))
          (if (=
            (diagnostic-explain-ascii-fold-char
              (string.string-ref haystack (+ start offset)))
            (diagnostic-explain-ascii-fold-char
              (string.string-ref needle offset)))
            unit
            (set! same false))
          (+= offset 1))
        (if same
          (set! found true)
          unit))
      (+= start 1))
    found))

(define (diagnostic-explain-e0501)
  (:cold) : String
  "E0501: macro namespace error

Description:
    A macro lookup cannot resolve its declaration, or two macros share a
    module/name identity. Imported macros require provider qualification.
    A generator cannot use a macro from an unfinished imported table.

Minimal failing example:
    (defmacro (answer) : Expr (expr-int 1))
    (defmacro (answer) : Expr (expr-int 2))
    (define (main) : i64 (answer))

Fix:
    Keep one declaration per identity, or rename the second. For an imported
    macro, check the provider and alias at the invocation. Break macro-table
    cycles by moving shared macros into a separate provider. Ordinary import
    cycles remain valid under load-once semantics.

Corrected example:
    (defmacro (answer) : Expr (expr-int 1))
    (define (main) : i64 (answer))

See also:
    SPEC.md, \"Modules\" and \"Macros\"; E0304 (selected import item).
")

(define (diagnostic-explain-e0502)
  (:cold) : String
  "E0502: invalid macro use

Description:
    An operand has the wrong syntax or strategy, or a macro is used in a
    position that cannot accept its result. Existing arity and type errors
    keep their E02xx codes.

Minimal failing example:
    (defmacro (take [arm : ExprClause]) : i64 (expr-int 0))
    (define (main) : i64 (take 42))

Fix:
    Pass bracket syntax, for example `(take [1 2])`. Use Module macros in
    imports, Decls macros at module scope and expression macros in expressions.
    For imported macros, inspect the signature in the provider named by the
    expansion frame; the operands belong to the caller.

Corrected example:
    (defmacro (take [arm : ExprClause]) : i64 (expr-int 0))
    (define (main) : i64 (take [1 2]))

See also:
    SPEC.md, \"Macros\"; E0202 (arity mismatch); E0218 (compile-time constraint).
")

(define (diagnostic-explain-e0503)
  (:cold) : String
  "E0503: invalid macro output

Description:
    A transformer did not produce the expression or declarations promised by
    its signature. Module output must begin with exactly one module declaration
    and agree with any existing generated identity. Syntax and type errors
    inside valid output retain their E01xx/E02xx codes.

Minimal failing example:
    (defmacro (gen) : Module `(define (answer) : i64 42))
    (import (gen))
    (define (main) : i64 0)

Fix:
    Return the module declaration before its contents.
    Follow invocation labels and generated-identity notes to the provider
    that creates the output, including generators reached by imports.

Corrected example:
    (defmacro (gen) : Module `(begin (module generated.answer) (define (answer) : i64 42)))
    (import (gen))
    (define (main) : i64 0)

See also:
    SPEC.md, \"Macros\"; E0103 (malformed form); E0502 (invalid macro use).
")

(define (diagnostic-explain-e0504)
  (:cold) : String
  "E0504: macro expansion depth exceeded

Description:
    Expanding produced syntax exceeded the deterministic nesting limit.
    Commonly a macro directly or indirectly emits itself. Evaluation fuel
    is a separate limit, reported as E0507.

Minimal failing example:
    (defmacro (again) : Expr `(again))
    (define (main) : i64 (again))

Fix:
    Make expansion terminate, for example by returning `(expr-int 42)` instead
    of another call to `again`. Recursive transformers must reduce their input
    toward a base case. Follow nested invocation labels across imported
    providers to find indirect recursion.

Corrected example:
    (defmacro (again) : Expr (expr-int 42))
    (define (main) : i64 (again))

See also:
    SPEC.md, \"Macros\"; E0507 (compile-time evaluation limit exceeded).
")

(define (diagnostic-explain-e0505)
  (:cold) : String
  "E0505: explicit compile-time error

Description:
    A taken branch called comptime-error with an author-provided String. The
    text is data and cannot select a different code. Untaken error branches
    do not report errors. Source and native execution use the same code.

Minimal failing example:
    (defmacro (reject) : Expr (comptime-error \"reject this input\"))
    (define (main) : i64 (reject))

Fix:
    Satisfy the macro's input contract or correct its rejection condition.
    Here returning `(expr-int 42)` makes the transformer succeed. Read an
    imported macro's message with its invocation labels and defining-provider
    attribution to locate the rejected call.

Corrected example:
    (defmacro (reject) : Expr (expr-int 42))
    (define (main) : i64 (reject))

See also:
    SPEC.md, \"Compile-time evaluation\"; E0506 (compile-time evaluation failed).
")

(define (diagnostic-explain-e0506)
  (:cold) : String
  "E0506: compile-time evaluation failed

Description:
    Evaluation encountered an invalid operation, out-of-bounds access,
    unsupported form or call, or native execution failure. Existing typed
    constraints keep E0218; nested type errors keep their own codes.

Minimal failing example:
    (defmacro (bad) : Expr (expr-int (/ 1 0)))
    (define (main) : i64 (bad))

Fix:
    Supply a nonzero divisor, for example `(expr-int (/ 42 1))`. Check bounds
    before indexing and use operations supported during compile-time
    evaluation. Follow expression spans and expansion labels to the failing
    helper, which may be defined in another source file.

Corrected example:
    (defmacro (bad) : Expr (expr-int (/ 1 1)))
    (define (main) : i64 (bad))

See also:
    SPEC.md, \"Compile-time evaluation\"; E0218 (compile-time constraint).
")

(define (diagnostic-explain-e0507)
  (:cold) : String
  "E0507: compile-time evaluation limit exceeded

Description:
    Evaluation exhausted its deterministic work budget. Loops, recursion and
    nested helpers consume the budget on source and native execution routes.

Minimal failing example:
    (defmacro (spin) : Expr (begin (while true unit) (expr-int 0)))
    (define (main) : i64 (spin))

Fix:
    Bound the work and advance toward termination.
    For imported macros, inspect the helper named in the expansion frames.

Corrected example:
    (defmacro (spin) : Expr
      (let [i : i64 0]
        (while (< i 4) (set! i (+ i 1)))
        (expr-int i)))
    (define (main) : i64 (spin))

See also:
    SPEC.md, \"Compile-time evaluation\"; E0504 (macro expansion depth exceeded).
")

(define (diagnostic-explain-e0701)
  (:cold) : String
  "E0701: invalid specialization argument

Description:
    The specializer evaluates each comptime argument before lowering. Its value
    must have the declared type and the call must supply every parameter.

Minimal failing example:
    (define (answer [comptime n : i64]) : i64 n)
    (define (main) : i64 (answer true))

Fix:
    Pass an integer to the i64 parameter.

Corrected example:
    (define (answer [comptime n : i64]) : i64 n)
    (define (main) : i64 (answer 1))

See also:
    SPEC.md, compile-time function parameters. The rule applies on both targets.
")

(define (diagnostic-explain-e0702)
  (:cold) : String
  "E0702: compile-time value used as runtime storage

Description:
    Specialization substitutes a value into the function body. A compile-time
    parameter has no mutable slot or runtime address. Type values and syntax
    values have no runtime representation.

Minimal failing example:
    (define (bad [comptime n : i64]) : i64 (set! n 1) n)
    (define (main) : i64 (bad 3))

Fix:
    Copy the compile-time value into a local variable before assigning to it.

Corrected example:
    (define (bad [comptime n : i64]) : i64 (let [x : i64 n] (set! x 1) x))
    (define (main) : i64 (bad 3))

See also:
    SPEC.md, compile-time function parameters. Both targets specialize before
    lowering.
")

(define (diagnostic-explain-e0703)
  (:cold) : String
  "E0703: invalid generated declaration identity

Description:
    A generated item must agree with its declared identity. Multiple expansions
    of one key must yield compatible declarations in the destination module. The
    diagnostic notes identify the generator and key when available.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (import stdlib.comptime)

    (defmacro (emit [value : comptime.Expr]) : Decls
      (match value
        [(comptime.Expr.Int _) `(module generated.target (define answer : i64 1))]
        [_ `(module generated.target (define answer : i64 2))]))

    (defmacro (make-one) : Module
      `(begin (module generated.one) (emit 3)))
    (defmacro (make-two) : Module
      `(begin (module generated.two) (emit (+ 1 2))))
    (import (make-one) as one)
    (import (make-two) as two)
    (define (main) : i64 42)
    EOF

Minimal failing example:
    typelisp check main.tl

Fix:
    Use the same expansion for both declarations of generated.target.answer.

Corrected example:
    sed 's/(emit (+ 1 2))/(emit 3)/' main.tl > fixed.tl
    typelisp check fixed.tl

See also:
    SPEC.md, generated declarations. Identity is shared across importing files on
    Linux and Windows.
")

(define (diagnostic-explain-e0710)
  (:cold) : String
  "E0710: unsupported reference representation

Description:
    Lowering cannot represent this reference in the selected signature or storage
    place. For example, a mutable reference to a callable parameter needs an
    unsupported representation.

Minimal failing example:
    (define (answer) : i64 42)
    (define (read [slot : (&mut slot (-> i64))]) : i64 42)
    (define (main) : i64 (let [f : (-> i64) answer] (read (&mut f))))

Fix:
    Pass the callable by value and call it directly.

Corrected example:
    (define (answer) : i64 42)
    (define (read [f : (-> i64)]) : i64 (f))
    (define (main) : i64 (read answer))

See also:
    docs/language-guide.md, expression forms and callable values. Both x86-64
    targets use this lowering.
")

(define (diagnostic-explain-e0711)
  (:cold) : String
  "E0711: unsupported SIMD lowering

Description:
    The selected vector backend cannot lower this foreach body, operation or
    imported helper shape. The message names the unsupported operation or
    required specialization.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (define (fill [xs : (& r (__tl_dyn-array i32))]
                  [ys : (&mut r (__tl_dyn-array f32))] [n : i64]) : unit
      (foreach ([i : i64 0 n])
        (if (> (array-ref xs i) (cast 0 : i32))
          (set! (array-ref ys i) (cast (array-ref xs i) : f32))
          unit)))
    (define (main) : i64
      (let [xs : (__tl_dyn-array i32) (__tl_make-array i32 8)]
           [ys : (__tl_dyn-array f32) (__tl_make-array f32 8)]
        (fill (& xs) (&mut ys) 8)
        0))
    EOF

Minimal failing example:
    typelisp compile main.tl -o main.s --backend-mode avx2

Fix:
    Select the scalar backend for this masked conversion.

Corrected example:
    typelisp compile main.tl -o main.s --backend-mode scalar

See also:
    SPEC.md, SPMD foreach. The selected lane type, mask context and backend mode
    matter on both targets.
")

(define (diagnostic-explain-e0712)
  (:cold) : String
  "E0712: invalid package SIMD specialization

Description:
    :spmd-callable exports a helper specialization from a package. Its
    parameter classes, lane width, index and result must match both the
    function and the selected private ABI.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (define (helper [x : i64])
      (:spmd-callable (specialization (lanes 8) (args varying)
                       (result varying) (index-param 0)))
      : i64 (+ x 1))
    (define (main) : i64 (helper 41))
    EOF

Minimal failing example:
    typelisp compile main.tl -o main.s

Fix:
    Remove the package specialization annotation from the standalone helper.

Corrected example:
    cat > main.tl <<'EOF'
    (define (helper [x : i64]) : i64 (+ x 1))
    (define (main) : i64 (helper 41))
    EOF
    typelisp compile main.tl -o main.s

See also:
    SPEC.md, :spmd-callable. Linux and Windows use the same private ABI.
")

(define (diagnostic-explain-e0713)
  (:cold) : String
  "E0713: unsupported C aggregate ABI

Description:
    The selected target cannot pass this aggregate by value across a C call.
    Classification depends on the layout of its fields, including nested fields.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (defstruct Inner (value (Box u8)))
    (defstruct Outer (inner Inner))
    (extern (consume [value : Outer]) : i64)
    (define (main) : i64 (consume (Outer (Inner (box (cast 0 : u8))))))
    EOF

Minimal failing example:
    typelisp compile main.tl -o main.s --target windows-x86_64

Fix:
    If the foreign function takes a byte, declare the parameter as u8 and pass
    a byte. Keep the extern declaration and foreign signature in agreement.

Corrected example:
    cat > main.tl <<'EOF'
    (extern (consume [value : u8]) : i64)
    (define (main) : i64 (consume (cast 0 : u8)))
    EOF
    typelisp compile main.tl -o main.s --target windows-x86_64

See also:
    SPEC.md, C ABI and extern declarations.
")

(define (diagnostic-explain-e0720)
  (:cold) : String
  "E0720: invalid native symbol

Description:
    Native definitions share a symbol namespace with imports, runtime helpers and
    the entry point. An explicit export needs a valid and unique assembler
    symbol.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (define (a) (:export-symbol \"same\") : i64 1)
    (define (b) (:export-symbol \"same\") : i64 2)
    (define (main) : i64 (+ (a) (b)))
    EOF

Minimal failing example:
    typelisp compile main.tl -o main.s

Fix:
    Give b a distinct export name.

Corrected example:
    cat > main.tl <<'EOF'
    (define (a) (:export-symbol \"same\") : i64 1)
    (define (b) (:export-symbol \"second\") : i64 2)
    (define (main) : i64 (+ (a) (b)))
    EOF
    typelisp compile main.tl -o main.s

See also:
    SPEC.md, extern declarations and :export-symbol. ELF and COFF both check
    native names before assembly.
")

(define (diagnostic-explain-e0721)
  (:cold) : String
  "E0721: private SIMD calling convention limit

Description:
    An AVX-512 helper call passes at most eight varying value arguments and five
    varying bool arguments. A separate mask register carries the active lanes.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (define (sum9 [a : f64] [b : f64] [c : f64] [d : f64] [e : f64]
                  [f : f64] [g : f64] [h : f64] [i : f64]) : f64
      (+ (+ (+ a b) (+ c d)) (+ (+ e f) (+ g (+ h i)))))
    (define (fill [xs : (&mut r (__tl_dyn-array f64))] [n : i64]) : unit
      (foreach ([k : i64 0 n])
        (let [x : f64 (array-ref xs k)]
          (set! (array-ref xs k)
            (sum9 x (+ x 1.0) (+ x 2.0) (+ x 3.0) (+ x 4.0)
                    (+ x 5.0) (+ x 6.0) (+ x 7.0) (+ x 8.0))))))
    (define (main) : i64
      (let [xs : (__tl_dyn-array f64) (__tl_make-array f64 8)]
        (fill (&mut xs) 8)
        (cast (array-ref xs 0) : i64)))
    EOF

Minimal failing example:
    typelisp compile main.tl -o main.s --backend-mode avx512

Fix:
    Use the scalar backend for this nine-argument helper, or refactor the call
    to fit the AVX-512 register limit.

Corrected example:
    typelisp compile main.tl -o main.s --backend-mode scalar

See also:
    SPEC.md, SPMD helpers. The private AVX-512 register limits apply on Linux and
    Windows.
")

(define (diagnostic-explain-e0722)
  (:cold) : String
  "E0722: raw syscall requires Linux

Description:
    A raw syscall uses the Linux x86-64 kernel calling convention. Windows target
    assembly cannot use that interface.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (define (main) : i64 (unsafe (syscall 39)))
    EOF

Minimal failing example:
    typelisp compile main.tl -o main.s --target windows-x86_64

Fix:
    Call the Windows process-ID API when targeting Windows.

Corrected example:
    cat > main.tl <<'EOF'
    (extern (pid) : u32 (:abi c) (:symbol \"GetCurrentProcessId\"))
    (define (main) : i64 (cast (pid) : i64))
    EOF
    typelisp compile main.tl -o main.s --target windows-x86_64

See also:
    SPEC.md, syscall and extern. The selected compilation target controls this
    diagnostic, including cross-compilation.
")

(define (diagnostic-explain-e0723)
  (:cold) : String
  "E0723: raw thread creation in a shared object

Description:
    The Linux shared-object runtime relies on host-created threads. A reachable
    reference to the raw tl_thread_init entry would create a thread with
    incompatible runtime state.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (extern (initialize) : unit (:symbol \"tl_thread_init\"))

    (define (start) : unit
      (initialize))

    (define (main) : i64
      (start)
      0)
    EOF

Minimal failing example:
    TYPELISP_BACKEND_CODE_MODEL=shared-object typelisp compile main.tl -o main.s --target linux-x86_64

Fix:
    Compile the internal worker with --no-entry. Link it into the shared object
    with a default-visibility shim that calls work. A host-created thread can
    call the shim through the shared object's public entry point.

Corrected example:
    cat > main.tl <<'EOF'
    (define (work) (:export-symbol \"work\") : i64 42)
    EOF
    TYPELISP_BACKEND_CODE_MODEL=shared-object typelisp compile main.tl -o main.s --target linux-x86_64 --no-entry

See also:
    docs/compiler-architecture.md, Linux shared objects. This restriction belongs
    to the Linux shared-object code model.
")

(define (diagnostic-explain-e0724)
  (:cold) : String
  "E0724: executable requires main

Description:
    An executable needs an entry function. A file containing only declarations or
    library functions can produce library code.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (define value : i64 7)
    EOF

Minimal failing example:
    typelisp compile main.tl -o main.s

Fix:
    Emit library assembly with --no-entry, or define main for an executable.

Corrected example:
    typelisp compile main.tl -o main.s --no-entry

See also:
    docs/language-guide.md, programs and declarations. The executable entry is
    required on Linux and Windows.
")

(define (diagnostic-explain-e0725)
  (:cold) : String
  "E0725: external symbol in relocatable PIC output

Description:
    The `--pic` fixup table describes references within a single image. It cannot
    resolve a call to a separately linked external function.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (extern (foreign-call [n : i64]) : i64 (:abi c) (:symbol \"foreign_exact\"))
    (define (main) : i64 (foreign-call 1))
    EOF

Minimal failing example:
    typelisp compile main.tl -o main.s --pic

Fix:
    Define the function within the image, or compile without --pic and link
    the external provider.

Corrected example:
    cat > main.tl <<'EOF'
    (define (foreign-call [n : i64]) : i64 n)
    (define (main) : i64 (foreign-call 1))
    EOF
    typelisp compile main.tl -o main.s --pic

See also:
    The `--pic` option in compile help. Both ELF and COFF use the internal fixup
    planner.
")

(define (diagnostic-explain-e0730)
  (:cold) : String
  "E0730: assembly rejected by object encoder

Description:
    The target encoder could not turn the input assembly into an object. Its
    detailed reason accompanies the diagnostic. A failure on assembly emitted
    unmodified by the compiler should be reported with the source and target.

Setup in an empty directory (shell):
    cat > main.s <<'EOF'
    .text
        frobnicate
    EOF

Minimal failing example:
    typelisp assemble main.s -o main.o

Fix:
    Replace the unknown instruction with a valid return instruction.

Corrected example:
    cat > main.s <<'EOF'
    .text
        ret
    EOF
    typelisp assemble main.s -o main.o

See also:
    The assemble command’s `--help`. Use the same target for compile and
    assemble. Linux emits ELF and Windows emits COFF.
")

(define (diagnostic-explain-e0900)
  (:cold) : String
  "E0900: error limit reached

Description:
    Parsing stopped after reporting 50 errors in this compilation root.

Setup in an empty directory (shell):
    awk 'BEGIN { for (i = 1; i <= 51; i++) print \"(define)\" }' > main.tl

Minimal failing example:
    typelisp check main.tl

Fix:
    Give each definition a name, type and value, then check the file again.

Corrected example:
    awk 'BEGIN { for (i = 1; i <= 50; i++) print \"(define x\" i \" : i64 0)\" }' > main.tl
    echo '(define (main) : i64 0)' >> main.tl
    typelisp check main.tl

See also:
    E0103 (malformed form).
")

(define (diagnostic-explain-lookup [code : String])
  (:cold) : DiagnosticExplainLookup
  (cond
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-parse))
      (DiagnosticExplainDetailed (diagnostic-explain-e0100))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck))
      (DiagnosticExplainDetailed (diagnostic-explain-e0200))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-unbound-name))
      (DiagnosticExplainDetailed (diagnostic-explain-e0201))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-arity-mismatch))
      (DiagnosticExplainDetailed (diagnostic-explain-e0202))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-non-exhaustive-match))
      (DiagnosticExplainDetailed (diagnostic-explain-e0203))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-unknown-struct-field))
      (DiagnosticExplainDetailed (diagnostic-explain-e0204))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-region-escape))
      (DiagnosticExplainDetailed (diagnostic-explain-e0205))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-type-mismatch))
      (DiagnosticExplainDetailed (diagnostic-explain-e0206))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-borrow-violation))
      (DiagnosticExplainDetailed (diagnostic-explain-e0207))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-move-violation))
      (DiagnosticExplainDetailed (diagnostic-explain-e0208))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-unsafe-context))
      (DiagnosticExplainDetailed (diagnostic-explain-e0209))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-lifetime-mismatch))
      (DiagnosticExplainDetailed (diagnostic-explain-e0210))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-resource-ownership))
      (DiagnosticExplainDetailed (diagnostic-explain-e0211))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-arena-ownership))
      (DiagnosticExplainDetailed (diagnostic-explain-e0212))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-pattern))
      (DiagnosticExplainDetailed (diagnostic-explain-e0213))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-spmd))
      (DiagnosticExplainDetailed (diagnostic-explain-e0214))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-place))
      (DiagnosticExplainDetailed (diagnostic-explain-e0215))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-control-flow))
      (DiagnosticExplainDetailed (diagnostic-explain-e0216))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-thread-safety))
      (DiagnosticExplainDetailed (diagnostic-explain-e0217))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-comptime-constraint))
      (DiagnosticExplainDetailed (diagnostic-explain-e0218))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-unsafe-callable-effect))
      (DiagnosticExplainDetailed (diagnostic-explain-e0219))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-foreign-global-write))
      (DiagnosticExplainDetailed (diagnostic-explain-e0220))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-opaque-representation))
      (DiagnosticExplainDetailed (diagnostic-explain-e0221))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-typecheck-global-borrow-call))
      (DiagnosticExplainDetailed (diagnostic-explain-e0222))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-parse-unbalanced-delimiter))
      (DiagnosticExplainDetailed (diagnostic-explain-e0101))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-parse-malformed-token))
      (DiagnosticExplainDetailed (diagnostic-explain-e0102))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-parse-malformed-form))
      (DiagnosticExplainDetailed (diagnostic-explain-e0103))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-parse-invalid-pattern))
      (DiagnosticExplainDetailed (diagnostic-explain-e0104))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-load-source-read))
      (DiagnosticExplainDetailed (diagnostic-explain-e0301))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-load-include-read))
      (DiagnosticExplainDetailed (diagnostic-explain-e0302))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-load-import-resolution))
      (DiagnosticExplainDetailed (diagnostic-explain-e0303))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-load-selected-item))
      (DiagnosticExplainDetailed (diagnostic-explain-e0304))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-load-ambiguous-import))
      (DiagnosticExplainDetailed (diagnostic-explain-e0305))]
    [(diagnostic-explain-ascii-case-eq
        code
        (cdiag.compiler-diagnostic-code-load-duplicate-module))
      (DiagnosticExplainDetailed (diagnostic-explain-e0307))]
    [(diagnostic-explain-ascii-case-eq code "E0401")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0401))]
    [(diagnostic-explain-ascii-case-eq code "E0402")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0402))]
    [(diagnostic-explain-ascii-case-eq code "E0403")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0403))]
    [(diagnostic-explain-ascii-case-eq code "E0404")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0404))]
    [(diagnostic-explain-ascii-case-eq code "E0405")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0405))]
    [(diagnostic-explain-ascii-case-eq code "E0406")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0406))]
    [(diagnostic-explain-ascii-case-eq code "E0407")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0407))]
    [(diagnostic-explain-ascii-case-eq code "E0408")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0408))]
    [(diagnostic-explain-ascii-case-eq code "E0409")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0409))]
    [(diagnostic-explain-ascii-case-eq code "E0410")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0410))]
    [(diagnostic-explain-ascii-case-eq code "E0501")
      (DiagnosticExplainDetailed (diagnostic-explain-e0501))]
    [(diagnostic-explain-ascii-case-eq code "E0502")
      (DiagnosticExplainDetailed (diagnostic-explain-e0502))]
    [(diagnostic-explain-ascii-case-eq code "E0503")
      (DiagnosticExplainDetailed (diagnostic-explain-e0503))]
    [(diagnostic-explain-ascii-case-eq code "E0504")
      (DiagnosticExplainDetailed (diagnostic-explain-e0504))]
    [(diagnostic-explain-ascii-case-eq code "E0505")
      (DiagnosticExplainDetailed (diagnostic-explain-e0505))]
    [(diagnostic-explain-ascii-case-eq code "E0506")
      (DiagnosticExplainDetailed (diagnostic-explain-e0506))]
    [(diagnostic-explain-ascii-case-eq code "E0507")
      (DiagnosticExplainDetailed (diagnostic-explain-e0507))]
    [(diagnostic-explain-ascii-case-eq code "E0601")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0601))]
    [(diagnostic-explain-ascii-case-eq code "E0602")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0602))]
    [(diagnostic-explain-ascii-case-eq code "E0603")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0603))]
    [(diagnostic-explain-ascii-case-eq code "E0604")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0604))]
    [(diagnostic-explain-ascii-case-eq code "E0605")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0605))]
    [(diagnostic-explain-ascii-case-eq code "E0606")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0606))]
    [(diagnostic-explain-ascii-case-eq code "E0607")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0607))]
    [(diagnostic-explain-ascii-case-eq code "E0608")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0608))]
    [(diagnostic-explain-ascii-case-eq code "E0609")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0609))]
    [(diagnostic-explain-ascii-case-eq code "E0610")
      (DiagnosticExplainDetailed (workflows.diagnostic-explain-e0610))]
    [(diagnostic-explain-ascii-case-eq code "E0701")
      (DiagnosticExplainDetailed (diagnostic-explain-e0701))]
    [(diagnostic-explain-ascii-case-eq code "E0702")
      (DiagnosticExplainDetailed (diagnostic-explain-e0702))]
    [(diagnostic-explain-ascii-case-eq code "E0703")
      (DiagnosticExplainDetailed (diagnostic-explain-e0703))]
    [(diagnostic-explain-ascii-case-eq code "E0710")
      (DiagnosticExplainDetailed (diagnostic-explain-e0710))]
    [(diagnostic-explain-ascii-case-eq code "E0711")
      (DiagnosticExplainDetailed (diagnostic-explain-e0711))]
    [(diagnostic-explain-ascii-case-eq code "E0712")
      (DiagnosticExplainDetailed (diagnostic-explain-e0712))]
    [(diagnostic-explain-ascii-case-eq code "E0713")
      (DiagnosticExplainDetailed (diagnostic-explain-e0713))]
    [(diagnostic-explain-ascii-case-eq code "E0720")
      (DiagnosticExplainDetailed (diagnostic-explain-e0720))]
    [(diagnostic-explain-ascii-case-eq code "E0721")
      (DiagnosticExplainDetailed (diagnostic-explain-e0721))]
    [(diagnostic-explain-ascii-case-eq code "E0722")
      (DiagnosticExplainDetailed (diagnostic-explain-e0722))]
    [(diagnostic-explain-ascii-case-eq code "E0723")
      (DiagnosticExplainDetailed (diagnostic-explain-e0723))]
    [(diagnostic-explain-ascii-case-eq code "E0724")
      (DiagnosticExplainDetailed (diagnostic-explain-e0724))]
    [(diagnostic-explain-ascii-case-eq code "E0725")
      (DiagnosticExplainDetailed (diagnostic-explain-e0725))]
    [(diagnostic-explain-ascii-case-eq code "E0730")
      (DiagnosticExplainDetailed (diagnostic-explain-e0730))]
    [(diagnostic-explain-ascii-case-eq code "E0900")
      (DiagnosticExplainDetailed (diagnostic-explain-e0900))]
    [else DiagnosticExplainUnknown]))

(define (diagnostic-explain-print-registry-row [index : i64])
  (:cold) : unit
  (io.print-format
    "{}: {}\n"
    (cdiag.compiler-diagnostic-code-registry-code index)
    (cdiag.compiler-diagnostic-code-registry-title index)))

(define (diagnostic-explain-list)
  (:cold) : i64
  (let
    [count : i64 (cdiag.compiler-diagnostic-code-registry-count)]
    (for [index (iterator.range 0 count)]
      (diagnostic-explain-print-registry-row index))
    0))

(define (diagnostic-explain-search [term : String])
  (:cold) : i64
  (let
    [count : i64 (cdiag.compiler-diagnostic-code-registry-count)]
    [matches : i64 0]
    (for [index (iterator.range 0 count)]
      (let
        [code : String (cdiag.compiler-diagnostic-code-registry-code index)]
        [title : String (cdiag.compiler-diagnostic-code-registry-title index)]
        (match (diagnostic-explain-lookup (string.copy (& code)))
          [(DiagnosticExplainDetailed text)
            (when
              (or
                (diagnostic-explain-ascii-case-contains code term)
                (diagnostic-explain-ascii-case-contains title term)
                (diagnostic-explain-ascii-case-contains text term))
              (diagnostic-explain-print-registry-row index)
              (+= matches 1))]
          [DiagnosticExplainUnknown unit])))
    (if (> matches 0)
      0
      (begin
        (io.print-error
          (str_cat.str-cat "explain: no diagnostic codes match `" term "`\n"))
        1))))

(define (diagnostic-explain-one [code : String])
  (:cold) : i64
  (match (diagnostic-explain-lookup (string.copy (& code)))
    [(DiagnosticExplainDetailed text)
      (io.print-format "{}" text)
      0]
    [DiagnosticExplainUnknown
      (io.print-error
        (str_cat.str-cat "explain: unknown diagnostic code `" code "`\n"))
      1]))

(define (diagnostic-explain-run-from [idx : i64] [count : i64])
  (:cold) : i64
  (cond
    [(= count (+ idx 1))
      (let
        [arg : String (io.arg idx)]
        (if (diagnostic-explain-ascii-case-eq arg "--list")
          (diagnostic-explain-list)
          (diagnostic-explain-one arg)))]
    [(= count (+ idx 2))
      (let
        [arg : String (io.arg idx)]
        [term : String (io.arg (+ idx 1))]
        (if (diagnostic-explain-ascii-case-eq arg "--search")
          (diagnostic-explain-search term)
          (begin
            (io.print-error (diagnostic-explain-help-text))
            1)))]
    [else
      (io.print-error (diagnostic-explain-help-text))
      1]))