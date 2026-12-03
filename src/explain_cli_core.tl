;; explain_cli_core.tl - Long-form diagnostic code explanations.
;; Published codes and meanings are append-only.
(import stdlib.iterator)
(import stdlib.io)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import compiler_diagnostic as cdiag)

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
    `deref`:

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
    Close every form with the delimiter that opened it:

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
    `\\t` for a tab, or `\\\\` for a backslash:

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
    use `when` or `unless` for a one-sided conditional:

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
    Separate the rest marker from its binding:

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
    Type checking rejected the program, but the diagnostic has not yet been
    assigned a more specific stable code. The message remains authoritative.

Minimal failing example:
    There is intentionally no stable source example: once a reproducible error
    kind is known, it must receive a specific code instead of E0200.

Fix:
    Follow the diagnostic message. If no specific E0201-E0212 code describes
    it, report the source and full diagnostic so the taxonomy can be extended.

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
    that provides it. For example:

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

See also:
    SPEC.md, \"Types\" and \"Type checking\".
")

(define (diagnostic-explain-e0207)
  (:cold) : String
  "E0207: borrow violation

Description:
    A borrow targets a temporary or conflicts with a live borrow. A borrowed
    place also cannot be assigned or moved until that borrow ends.

Minimal failing example:
    (define (take [value : (& n i64)]) : i64 0)
    (define (main [n : i64]) : i64
      (take (& (+ n 1))))

Fix:
    Bind temporary values before borrowing, shorten the conflicting borrow's
    live range, or avoid mutating or moving the borrowed place.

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
    (import stdlib.string)
    (define (main [cell : (Box String)]) : i64
      (let [value : String (deref cell)]
        (+ (string-length value)
           (string-length (__tl-box-place cell)))))

Fix:
    Use the value only before it is consumed, transfer it once, or explicitly
    clone data whose type supports an independent owned copy. For a value
    read through a reference, borrow it with `(& ...)` instead.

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
    Prefer a safe wrapper. When necessary, put the smallest expression in
    `unsafe` and document the invariant that makes the operation safe.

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
    (define (phase-of [owner : arena.Arena]) : arena.ArenaPhase
      (arena.phase owner))

Fix:
    Perform phase, rewind, and destroy operations where the direct owner is in
    scope. Do not pass or capture ordinary handles across owner boundaries.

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
    (define (main [items : (__tl_dyn-array i64)] [count : i64]) : i64
      (let [sum : i64 0]
        (begin
          (foreach ([index : i64 0 count])
            (set! sum (+ sum (array-ref items index))))
          sum)))

Fix:
    Keep writes lane-local and contiguous, use supported scalar lane types, and
    move uniform control flow or side effects outside the SPMD region.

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
      (__tl-project-set-field (Pair 1 2) x 3))

Fix:
    Bind the value to a mutable local or use a valid field/element projection
    rooted in owned storage before applying the place operation.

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
    (define (main) : i64
      (unsafe
        (let [pointer : (Ptr i64)
              (int->ptr (cast 0 : u64) : (Ptr i64))]
          (match (thread_i64.spawn
            (lambda () : i64 (cast (ptr->int pointer) : i64)))
            [(thread_i64.I64SpawnErr _) 0]
            [(thread_i64.I64SpawnOk worker)
              (match (thread_i64.join worker)
                [(thread_i64.I64JoinErr _) 0]
                [(thread_i64.I64JoinOk value) value])]))))

Fix:
    Transfer an owned thread-safe value, use an atomic arena where supported,
    and join before destroying shared ownership. Raw pointers need a reviewed
    unsafe synchronization design rather than safe capture.

See also:
    docs/concurrency-and-simd.md; tests/safety/thread_spawn_i64_raw_pointer_capture_reject.tl.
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

Minimal failing example:
    ;; counter.tl
    (define count : i64 0)
    ;; main.tl
    (import counter.count)
    (define (main) : i64
      (begin
        (set! count 5)
        count))

Fix:
    Call a function that the owning module defines to perform the write, such
    as (define (set-count! [value : i64]) : unit (set! count value)) in
    counter.tl. Reads and shared borrows of the global remain allowed.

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

Minimal failing example:
    ;; db.tl
    (module db)
    (defstruct Connection
      (:opaque)
      (fd i64))
    ;; main.tl
    (import db.Connection)
    (define (main) : i64
      (let
        [c : Connection (Connection 3)]
        c.fd))

Fix:
    Call functions that the defining module provides, and hold the value
    behind a pointer or reference, for example
    (define (open) : (MutPtr Connection) ...) in db.tl.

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

See also:
    SPEC.md, \"Global places\"; E0207 (borrow violation).
")

(define (diagnostic-explain-e0301)
  (:cold) : String
  "E0301: cannot read source module

Description:
    Loading an entry or imported module could not find its source file or an
    embedded standard-library source. The primary path is the resolved file.

Minimal failing example:
    ; main.tl, with no missing_module.tl beside it or in the source roots:
    (import missing_module)
    (define (main) : i64 0)

Fix:
    Create the module, correct its dotted name, or supply its source root with
    `--stdlib-root`. Check the resolved path, including its case. An error inside
    an existing imported file instead keeps that file's parse/typecheck code.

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

Minimal failing example:
    ; main.tl, with no missing.txt beside it:
    (include-str contents \"missing.txt\")
    (define (main) : i64 0)

Fix:
    Supply the file or correct the path relative to the including source.
    A file with zero bytes is valid; an absent file is not an empty include.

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

Minimal failing example:
    ; helper.tl defines answer, but answer.extra is not a supported selection:
    (import helper.answer.extra)
    (define (main) : i64 0)

    ; In a package with no dependency alias named missing:
    (include-str contents \"pkg:missing/data.txt\")
    (define (main) : i64 0)

Fix:
    Import a module or one item from a loadable module, using its dotted name.
    Declare package aliases and prepare dependency sources before using them.
    For a package-qualified include, use a declared dependency alias and a
    path within that dependency; relative includes use the including file.
    Ordinary import cycles are valid and terminate through load-once handling.

See also:
    SPEC.md, section 4.4 (modules, imports and includes); E0304 (selected item).
")

(define (diagnostic-explain-e0304)
  (:cold) : String
  "E0304: missing selected import item

Description:
    A module loaded successfully but does not declare the selected item. A
    pending module generator is completed before absence is diagnosed.

Minimal failing example:
    ; helper.tl defines answer, but not absent:
    (import helper.absent)
    (define (main) : i64 0)

Fix:
    Correct the selected item's name or define it in the imported module.
    The primary span is the selecting import, rather than the loaded file.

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

See also:
    SPEC.md, section 4.4 (modules and load-once imports); E0303 (resolution).
")

(define (diagnostic-explain-ascii-fold-char [c : char])
  (:cold) : char
  (if (and (>= c 'A') (<= c 'Z'))
    (cast (+ (cast c : i64) 32) : char)
    c))

(define (diagnostic-explain-e0601)
  (:cold) : String
  "E0601: invalid tool options

Description:
    The arguments, options, target or execution mode cannot be used with this
    command.

Minimal failing example:
    Run `typelisp fmt` with the option `--unknown`.

Fix:
    Run the command with `--help` and correct the offending option or
    combination.

See also:
    typelisp fmt `--help`; typelisp lint `--help`; typelisp doc `--help`; typelisp
    test `--help`.
")

(define (diagnostic-explain-e0602)
  (:cold) : String
  "E0602: tool source discovery failed

Description:
    The command could not find or read the package manifest, enumerate source
    files, or prepare the package dependencies it needs.

Minimal failing example:
    Run `typelisp fmt` with `--manifest-path missing.pkg`.

Fix:
    Point `--manifest-path` at a readable typelisp.pkg, or run from its package.
    Check any dependency or source path named in the message.

See also:
    docs/diagnostic-codes.md; typelisp build `--help`.
")

(define (diagnostic-explain-e0603)
  (:cold) : String
  "E0603: tool input read failed

Description:
    The command could not read a source, manifest fragment or batch list it
    uses as input. Compiler loader diagnostics such as E0301 can also appear
    when the tool loads a source graph.

Minimal failing example:
    typelisp fmt missing.tl

Fix:
    Check that the path exists, is a readable file and resolves from the
    current directory.

See also:
    E0301; typelisp doc `--help`; typelisp test `--help`.
")

(define (diagnostic-explain-e0604)
  (:cold) : String
  "E0604: tool output write failed

Description:
    A tool could not write its report to stdout, rewrite a source file, or
    create its documentation output.

Minimal failing example:
    typelisp doc source.tl missing-dir/output.md

Fix:
    Check that stdout is writable and its reader is open. For file output,
    check the parent directory, write permissions and available space.

See also:
    typelisp fmt `--help`; typelisp doc `--help`.
")

(define (diagnostic-explain-e0605)
  (:cold) : String
  "E0605: formatter could not read source syntax

Description:
    The formatter could not tokenize the input or build its concrete syntax
    tree. The location points at the token or delimiter that stopped
    formatting.

Minimal failing example:
    Put a single ( in bad.tl and run typelisp fmt bad.tl.

Fix:
    Correct the source syntax before formatting the file.

See also:
    E0101; E0102; typelisp fmt `--help`.
")

(define (diagnostic-explain-e0606)
  (:cold) : String
  "E0606: source requires formatting

Description:
    The source differs from the formatter output. Check mode reports the
    difference and exits unsuccessfully.

Minimal failing example:
    Put (define x : i64  1) in unformatted.tl and run `typelisp fmt` with
    `--check unformatted.tl`.

Fix:
    Run typelisp fmt on that file and review the resulting diff.

See also:
    typelisp fmt `--help`.
")

(define (diagnostic-explain-e0607)
  (:cold) : String
  "E0607: lint analysis failed

Description:
    Lint could not resolve an import during package analysis, or a required
    semantic analysis failed. A nested source diagnostic identifies compiler
    errors when available.

Minimal failing example:
    Save the following as main.tl and run typelisp lint main.tl:

    (import no.such.module)
    (define (main) : i64 (unsafe (module.missing)))

Fix:
    Fix the import or the source problem identified in the accompanying
    message and rerun lint.

See also:
    E0303; typelisp lint `--help`.
")

(define (diagnostic-explain-e0608)
  (:cold) : String
  "E0608: documentation example failed

Description:
    A documentation fence is invalid, an example did not match its declared
    result, or a runnable example could not be built or run. Nested source
    diagnostics keep their compiler codes.

Minimal failing example:
    Put (define (bad) : i64 true) in an ordinary typelisp doc fence and run
    `typelisp doc` with `--test` on the file.

Fix:
    Correct the fence or example. For intentionally rejected or runnable
    examples, use the fence options that describe the expected result.

See also:
    typelisp doc `--help`; docs/testing-and-bootstrap.md.
")

(define (diagnostic-explain-e0609)
  (:cold) : String
  "E0609: test harness failed

Description:
    The driver could not prepare, compile, link or run the test harness, or a
    package integration test source has no main function.

Minimal failing example:
    Put (define value : i64 1) in tests/no_main.tl in a package and run
    typelisp test.

Fix:
    Correct the source or harness setup described by the message. For a child
    process failure, inspect its output and exit status.

See also:
    typelisp test `--help`; docs/testing-and-bootstrap.md.
")

(define (diagnostic-explain-e0610)
  (:cold) : String
  "E0610: inline test failed

Description:
    A generated inline test executable finished with one or more failed tests.

Minimal failing example:
    Save the following as fail.tl and run typelisp test fail.tl:

    `(import stdlib.test)`
    `(test fails (test.assert-i64-eq 1 2 \"different numbers\"))`

Fix:
    Use the test name and its reported assertion to correct the tested
    behavior or expected result.

See also:
    E0609; typelisp test `--help`.
")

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

(define (diagnostic-explain-e0401)
  (:cold) : String
  "E0401: cannot read package manifest

  Description:
    TypeLisp could not open or read the package manifest.

  Minimal failing example:
    Run `typelisp build` with `--manifest-path missing.pkg`.

  Fix:
    Point `--manifest-path` at a readable `(package ...)` file. Without that
    option, run the command below a directory containing typelisp.pkg.

  See also:
    A missing dependency manifest identifies the dependency source or the
    dependency's typelisp.pkg. The application manifest declares its root.
")

(define (diagnostic-explain-e0402)
  (:cold) : String
  "E0402: malformed package manifest

  Description:
    The lexer or reader could not read the manifest, or its outer form was
    not a package declaration.

  Minimal failing example:
    (package (name \"app\") (version \"1\")

  Fix:
    Close the package form with `)`. Use one `(package ...)` form with
    fields such as `(name \"app\")` and `(version \"1\")`.

  See also:
    The primary location is in the manifest itself. A source import may
    be shown as a secondary location when it caused the manifest to load.
")

(define (diagnostic-explain-e0403)
  (:cold) : String
  "E0403: invalid package manifest

  Description:
    The package form was readable but contained a bad or duplicate field, or
    the loader could not infer an omitted setting.

  Minimal failing example:
    (package (name \"app\") (version \"1\") (name \"again\"))

  Fix:
    Keep one `name` field. Use the field-specific help to correct unknown
    fields, invalid values, or an ambiguous default entry.

  See also:
    The marked field belongs to the package being read, which may be a
    dependency with its own typelisp.pkg.
")

(define (diagnostic-explain-e0404)
  (:cold) : String
  "E0404: package dependency violates policy

  Description:
    A dependency declaration broke a package policy. Static libraries
    cannot declare normal dependencies. A Git `rev` must be a full,
    lowercase hexadecimal object ID of 40 or 64 digits.

  Minimal failing example:
    (package (name \"layer\") (version \"1\") (kind \"staticlib\")
      (dependencies (core \"../core\")))

  Fix:
    Declare `core` directly in the consuming application or merge the two
    libraries. For Git, use a full object ID or a `tag` or `branch` pin.

  See also:
    For a library, the source span points to its kind. The consuming
    application's dependency declaration is in a different manifest.
")

(define (diagnostic-explain-e0405)
  (:cold) : String
  "E0405: invalid package dependency graph

  Description:
    A resolved dependency could not enter the package graph, for example
    because an application uses a binary package as a normal dependency.

  Minimal failing example:
    (dependencies (helper \"../helper\"))
    ;; ../helper/typelisp.pkg declares (kind \"bin\").

  Fix:
    Point `helper` at a dependency-free `staticlib` package.

  See also:
    The diagnostic identifies the rejected dependency's manifest. Follow
    the alias back to the `dependencies` field in the application.
")

(define (diagnostic-explain-e0406)
  (:cold) : String
  "E0406: invalid package lockfile

  Description:
    The lockfile could not be parsed or it contained invalid fields or pins.

  Minimal failing example:
    (typelisp-lock (version \"v1\") (dependencies
      (dependency (alias \"remote\") (url \"https://github.com/acme/lib.git\")
        (pin (tag \"v1\")) (commit \"abc\"))))

  Fix:
    Restore a valid lockfile from version control or move the malformed
    file aside and run `typelisp build` with `--update-lock`.

  See also:
    The lockfile is separate from typelisp.pkg. `--update-lock` resolves
    valid inputs and still reports a malformed existing lockfile.
")

(define (diagnostic-explain-e0407)
  (:cold) : String
  "E0407: package lock does not match manifest

  Description:
    The existing lockfile did not describe the requested graph under
    `--locked`, or a required lock entry was missing.

  Minimal failing example:
    ;; typelisp.pkg changes (tag \"v1\") to (tag \"v2\").
    Run `typelisp build` with `--locked`.

  Fix:
    Run `typelisp build` with `--update-lock` and the desired manifest. Review
    and commit the resulting typelisp.lock.

  See also:
    Compare the alias, URL and pin in typelisp.pkg and typelisp.lock.
    `--locked` does not rewrite typelisp.lock.
")

(define (diagnostic-explain-e0408)
  (:cold) : String
  "E0408: package lock transaction failed

  Description:
    Reading or publishing typelisp.lock failed. Publication can fail if
    the destination is unwritable or another writer changes the lock.

  Minimal failing example:
    Run `typelisp build` with `--update-lock`.
    ;; typelisp.lock is in a directory that cannot be written.

  Fix:
    Check the destination path and permissions. When another build is
    updating the lock, let it finish and retry against the new file.

  See also:
    The transaction identifies its lockfile path. Check the live lockfile
    alongside the manifest after any failed update.
")

(define (diagnostic-explain-e0409)
  (:cold) : String
  "E0409: cannot admit package cache entry

  Description:
    A required package cache entry or artifact could not be read, built, or
    installed. Prebuilt dependency archives and interfaces are required
    on routes that consume those artifacts.

  Minimal failing example:
    (dependencies (helper \"../helper\"))
    Run `typelisp test` with `--list` and `--manifest-path typelisp.pkg`.
    ;; The package is already configured for tests.
    ;; ../helper/target/dev/helper.tli does not exist.

  Fix:
    Build the dependency for the same target and package profile. For a
    fetched cache entry, check its directory and write permissions.

  See also:
    The path may refer to an archive, interface, or cache directory outside
    the consuming package.
")

(define (diagnostic-explain-e0410)
  (:cold) : String
  "E0410: package cache integrity failure

  Description:
    A checkout or prebuilt package artifact failed an integrity check. An
    interface or companion may be malformed, belong to another compiler
    or target, or fail to match current sources. A fetched checkout can
    also contain an out-of-root path.

  Minimal failing example:
    (dependencies (helper \"../helper\"))
    Run `typelisp test` with `--list` and `--manifest-path typelisp.pkg`.
    ;; ../helper/target/dev/helper.tli contains truncated data.

  Fix:
    Rebuild dependency artifacts from the current sources and compiler.
    For a fetched package, use a valid locked checkout whose files remain
    inside the checkout root.

  See also:
    The failing artifact or checkout belongs to the dependency. Check its
    manifest, source root and applicable lock entry together.
")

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
    Return the module declaration before its contents:
    (defmacro (gen) : Module
      `(begin (module generated.answer) (define (answer) : i64 42)))
    Follow invocation labels and generated-identity notes to the provider
    that creates the output, including generators reached by imports.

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
    Bound the work and advance toward termination, for example:
    (defmacro (spin) : Expr
      (let [i : i64 0]
        (while (< i 4) (set! i (+ i 1)))
        (expr-int i)))
    For imported macros, inspect the helper named in the expansion frames.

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
    Use (answer 1). For a parameter declared as type, pass a type value such as
    (type i64).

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
    Make an ordinary local copy before changing it:
    (define (bad [comptime n : i64]) : i64 (let [x : i64 n] (set! x 1) x))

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

Minimal failing example:
    typelisp check tests/safety/decls_explicit_target_incompatible.tl
    In this fixture (emit 3) and (emit (+ 1 2)) both declare answer in the same
    target module, but their bodies return 1 and 2.

Fix:
    Change the second expansion to (emit 3). Both occurrences then supply the
    same declaration payload. Use distinct modules or item names when both
    definitions are needed.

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
    Pass the callable by value:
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

Minimal failing example:
    Compile `tests/spmd/masked_cast_i32_f32_reject.tl` with `--backend-mode avx2`.
    The active lanes of a masked branch cast i32 to f32 before storing the result.

Fix:
    Compile `tests/spmd/masked_cast_i32_f32_reject.tl` with `--backend-mode scalar`.
    The scalar backend can perform the conversion in each active iteration.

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

Minimal failing example:
    Compile this as a standalone source:
    (define (helper [x : i64])
      (:spmd-callable (specialization (lanes 8) (args varying)
                       (result varying) (index-param 0)))
      : i64 (+ x 1))
    (define (main) : i64 (helper 41))

Fix:
    For an ordinary function, use (define (helper [x : i64]) : i64 (+ x 1)).
    To publish the specialization, put the annotated helper in a package and
    build its static library for a supported backend, such as avx512.

See also:
    SPEC.md, :spmd-callable. Linux and Windows use the same private ABI.
")

(define (diagnostic-explain-e0713)
  (:cold) : String
  "E0713: unsupported C aggregate ABI

Description:
    The selected target cannot pass this aggregate by value across a C call.
    Classification depends on the layout of its fields, including nested fields.

Minimal failing example:
    Compile for windows-x86_64:
    (defstruct Inner (value (Box u8)))
    (defstruct Outer (inner Inner))
    (extern (consume [value : Outer]) : i64)
    (define (main) : i64 (consume (Outer (Inner (box (cast 0 : u8))))))

Fix:
    Use a layout supported by the target C ABI. For example, if the foreign
    function takes a byte, declare its parameter as u8 and pass (cast 0 : u8).
    Keep the declaration and the foreign function's signature in agreement.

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

Minimal failing example:
    (define (a) (:export-symbol \"same\") : i64 1)
    (define (b) (:export-symbol \"same\") : i64 2)
    (define (main) : i64 (+ (a) (b)))

Fix:
    Change b to (define (b) (:export-symbol \"second\") : i64 2). Remove
    :export-symbol from main so the backend can emit the target entry.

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

Minimal failing example:
    Compile `tests/spmd/private_helper_uniform_stack_f64_wide.tl` with
    `--backend-mode avx512`.
    The helper needs nine independent varying f64 inputs.

Fix:
    Compile `tests/spmd/private_helper_uniform_stack_f64.tl` with `--backend-mode
    avx512`.
    This version fits the varying arguments into the available registers. The
    wide version also compiles in scalar mode.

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

Minimal failing example:
    (define (main) : i64 (unsafe (syscall 39)))
    Compile this Linux process-ID query with `--target windows-x86_64`.

Fix:
    Select the operating-system API at compile time. For Windows, declare (extern
    (pid) : u32 (:abi c) (:symbol \"GetCurrentProcessId\")) and use (cast (pid) :
    i64). Compile the raw syscall for linux-x86_64.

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

Minimal failing example:
    TYPELISP_BACKEND_CODE_MODEL=shared-object typelisp compile tests/shared-object/thread-init-tail.tl
    The entry calls an extern bound to tl_thread_init.

Fix:
    Have the host create the thread and call an exported worker function such as
    (define (work) (:export-symbol \"work\") : i64 42).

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

Minimal failing example:
    Save (define value : i64 7) in library.tl and run typelisp compile library.tl.

Fix:
    Add (define (main) : i64 value), or run compile library.tl with `--no-entry`
    to emit library assembly.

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

Minimal failing example:
    (extern (foreign-call [n : i64]) : i64 (:abi c) (:symbol \"foreign_exact\"))
    (define (main) : i64 (foreign-call 1))
    Compile with `--pic`.

Fix:
    Use an internal definition, for example (define (foreign-call [n : i64]) :
    i64 n), or compile without `--pic` and link the provider.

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

Minimal failing example:
    Put .text followed by an unknown instruction such as frobnicate in bad.s. Run
    `typelisp assemble bad.s -o bad.o` with `--target linux-x86_64`.

Fix:
    Use .text followed by ret. Run `typelisp assemble good.s -o good.o` with
    `--target linux-x86_64`, or use `--target windows-x86_64` for COFF.

See also:
    The assemble command’s `--help`. Use the same target for compile and
    assemble. Linux emits ELF and Windows emits COFF.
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
      (DiagnosticExplainDetailed (diagnostic-explain-e0401))]
    [(diagnostic-explain-ascii-case-eq code "E0402")
      (DiagnosticExplainDetailed (diagnostic-explain-e0402))]
    [(diagnostic-explain-ascii-case-eq code "E0403")
      (DiagnosticExplainDetailed (diagnostic-explain-e0403))]
    [(diagnostic-explain-ascii-case-eq code "E0404")
      (DiagnosticExplainDetailed (diagnostic-explain-e0404))]
    [(diagnostic-explain-ascii-case-eq code "E0405")
      (DiagnosticExplainDetailed (diagnostic-explain-e0405))]
    [(diagnostic-explain-ascii-case-eq code "E0406")
      (DiagnosticExplainDetailed (diagnostic-explain-e0406))]
    [(diagnostic-explain-ascii-case-eq code "E0407")
      (DiagnosticExplainDetailed (diagnostic-explain-e0407))]
    [(diagnostic-explain-ascii-case-eq code "E0408")
      (DiagnosticExplainDetailed (diagnostic-explain-e0408))]
    [(diagnostic-explain-ascii-case-eq code "E0409")
      (DiagnosticExplainDetailed (diagnostic-explain-e0409))]
    [(diagnostic-explain-ascii-case-eq code "E0410")
      (DiagnosticExplainDetailed (diagnostic-explain-e0410))]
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
      (DiagnosticExplainDetailed (diagnostic-explain-e0601))]
    [(diagnostic-explain-ascii-case-eq code "E0602")
      (DiagnosticExplainDetailed (diagnostic-explain-e0602))]
    [(diagnostic-explain-ascii-case-eq code "E0603")
      (DiagnosticExplainDetailed (diagnostic-explain-e0603))]
    [(diagnostic-explain-ascii-case-eq code "E0604")
      (DiagnosticExplainDetailed (diagnostic-explain-e0604))]
    [(diagnostic-explain-ascii-case-eq code "E0605")
      (DiagnosticExplainDetailed (diagnostic-explain-e0605))]
    [(diagnostic-explain-ascii-case-eq code "E0606")
      (DiagnosticExplainDetailed (diagnostic-explain-e0606))]
    [(diagnostic-explain-ascii-case-eq code "E0607")
      (DiagnosticExplainDetailed (diagnostic-explain-e0607))]
    [(diagnostic-explain-ascii-case-eq code "E0608")
      (DiagnosticExplainDetailed (diagnostic-explain-e0608))]
    [(diagnostic-explain-ascii-case-eq code "E0609")
      (DiagnosticExplainDetailed (diagnostic-explain-e0609))]
    [(diagnostic-explain-ascii-case-eq code "E0610")
      (DiagnosticExplainDetailed (diagnostic-explain-e0610))]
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
      (DiagnosticExplainDetailed
        "E0900: error limit reached

Description:
    Parsing stopped after reporting 50 errors in this compilation root.

Minimal failing example:
    A file containing 51 separate top-level forms of the shape `(define)`
    reaches the limit before the parser reads the last form.

Fix:
    Correct the reported errors and check the file again.

See also:
    E0103 (malformed form).
")]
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