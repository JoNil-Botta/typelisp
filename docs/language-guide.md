# Language guide

This page contains the language overview and examples from the project README.
For the complete language contract, see [SPEC.md](../SPEC.md).

## Example

```lisp
(defstruct Point (x i64) (y i64))

(defenum Shape
  (Circle i64)        ; radius
  (Rect   i64 i64))   ; width height

(define (area [s : Shape]) : i64
  (match s
    [(Circle r)   (* 3 (* r r))]
    [(Rect w h)   (* w h)]))

(define (main) : i64
  (let [p : Point (Point 3 4)]
    (+ p.x                         ; 3
       (area (Rect 5 6)))))        ; 30  -> main returns 33
```

The entry point is a function named `main` returning `i64` or `unit`. Every
executable defines it; a program without `main` is rejected. A library (a
`staticlib` package) has none.

## Language overview

TypeLisp uses S-expressions with explicit type annotations on parameters,
struct/enum fields, and (optionally) `let` bindings.

```lisp
;; Global variable (scalar and aggregate initializers, including runtime
;; initializers, are supported)
(define answer : i64 42)

;; Function (parameters must be typed; return type defaults to unit)
(define (add [a : i64] [b : i64]) : i64 (+ a b))

;; Local bindings (sequential, let* scoping)
(let [x : i64 10]
  [y     (* x 2)]   ; type inferred
  (+ x y))

;; Control flow
(if (< answer 100) "small" "large")
(while (> answer 0) (set! answer (- answer 1)))
(begin (when (< answer 0) (return 0)) answer)

;; Casts and zeroed arrays
(cast 300 : u8)
(let [n : i64 0]
  [items : (Array i64 4) (make-array i64 4)]
  (+ n (+ (length items) (array-ref items 0))))
```

`cast` supports the full scalar numeric matrix: integer/char widening,
narrowing, and truncation; `f64` <-> `f32` precision changes; and
integer/char <-> float conversions (float -> integer truncates toward zero).
`(make-array T n)` supplies zeroed fixed-array storage for types with a valid
all-zero representation. Use an `(array value ...)` literal for explicit
elements.

### Types

```
i64 i32 i16 i8   u64 u32 u16 u8   f64 f32   bool   char   unit   String
ByteBuf           ; owned mutable byte buffer
(Array t n)       ; fixed-size array
(__tl_dyn-array t); compiler-private runtime-sized buffer
(Slice t)          ; unsized borrowed referent (never a bare runtime value)
(Tuple t1 t2 ...) ; tuple (by-value params/returns supported)
(Box t)           ; explicit arena-owned indirection (one recursive-edge choice)
(& r t)           ; immutable reference tied to lifetime/arena r
(& r str)         ; borrowed string view of an owned String
(& r bytes)       ; immutable borrowed byte slice
(&mut r bytes)    ; exclusive mutable borrowed byte slice
(& r (Slice t))   ; immutable borrowed Slice view
(&mut r (Slice t)) ; exclusive mutable borrowed Slice view
(-> arg... ret)   ; function type
Name              ; a defenum / defstruct nominal type
(Name r...)       ; lifetime-parameterized nominal type use
```

Both `f64` and `f32` support scalar parameters, returns, locals, arithmetic,
comparisons, and casts. Raw pointer types `(Ptr T)` / `(MutPtr T)` and
`(unsafe ...)` are the FFI/runtime escape hatch (see
[SPEC.md](../SPEC.md) sections 3.4, 4.3.1, and 5.20), including sequentially
consistent raw-pointer atomics (`atomic-load`, `atomic-store!`,
`atomic-add!`, `atomic-fetch-add!`, `atomic-cas!`) for 32/64-bit integer
elements. Inside `unsafe`, `(deref p).field` reads one field of a raw
pointer's struct pointee in place, and `(set! (deref p).field v)` stores one
through a `(MutPtr T)`; `ptr-read` and `ptr-write!` copy the whole pointee.
A raw byte copy of a dynamic-array descriptor is a move of that array (SPEC
5.20): the source must not be used again.

Borrowed Slice references are not C `extern` parameter or return types. A C
boundary must spell an explicit `(Ptr T)` or `(MutPtr T)` plus a scalar length;
getting that storage from an owner with `array-data` or pointer casts is
`unsafe`, and a borrowed Slice has no `array-data` extractor.

Function signatures normally elide reference lifetime names: write
`[item : (& Item)]` or `[item : (&mut Item)]`, and an elided reference return
uses the sole input reference lifetime. Use explicit names such as
`(& selected Item)` only when an API intentionally relates multiple reference
inputs; fields, globals, locals, and nominal lifetime arguments remain
explicit. Borrow expressions stay `(& place)` and `(&mut place)`.
At a typed call, an existing `&mut T` argument may be passed to an `&T`
parameter as a tracked shared reborrow; the reverse conversion is never
implicit. A call argument may also borrow a temporary, `(f (& (g x)))` or
`(f (&mut (make-buf)))`: the value lives in hidden storage until the call
returns (a cleanup-owning value is cleaned then), so a call whose result could
keep that borrow is rejected. Matching through a shared reference binds `Copy`
payloads by value and a `(Box T)` payload as `(& T)`.

`Slice` is an unsized borrowed referent, so only `(& r (Slice t))` and
`(&mut r (Slice t))` are runtime forms; a bare `(Slice t)` cannot be a value,
field, or ordinary parameter. At an exact typed call boundary, an explicit
fixed-array borrow unsizes to the same-mutability Slice parameter (`(& items)`
to `& Slice`, or `(&mut items)` to `&mut Slice`); a bare array is never
auto-borrowed for this conversion. The checked `slice-view` and
`slice-mut-view` builtins accept fixed arrays or private dynamic buffers,
suitable references, or existing Slice views and return allocation-free,
provenance-tied subviews.
`length`/`array-length` and `array-ref` operate on these views, with mutable
element writes expressed as `set!` of an `array-ref` place. Ranges and indices
are checked; zero-length views are valid. For example:

```lisp
(define (middle-length [view : (& r (Slice i64))]) : i64
  (length view))

(let [items : (Array i64 4) (array 10 20 30 40)]
  (middle-length (& items))                    ; explicit whole-array unsize
  (middle-length (slice-view items 1 2)))      ; checked borrowed subview
```

`match` takes a borrowed Slice, or a borrowed fixed array, apart by length:
`(slice)` matches an empty view, `(slice a b)` exactly two elements, and
`(slice x & rest)` at least one, binding the remaining elements to `rest` as a
borrowed Slice without copying. Copy elements bind by value and other
elements by reference. Element patterns may be refutable, but only arms whose
element patterns are irrefutable count toward covering every length. An
`(or ...)` of slice patterns covers the union of their lengths, so
`[(or (slice) (slice _)) 0]` handles every view of at most one element:

```lisp
(define (sum [xs : (& (Slice i64))]) : i64
  (match xs
    [(slice) 0]
    [(slice x & rest) (+ x (sum rest))]))
```

### Abstraction: comptime, not generics

TypeLisp does not plan source-level generics, traits, interfaces, `impl`
blocks, generic `Option<T>`/`Result<T,E>` syntax, or trait-based error
conversion. Library abstraction comes from comptime generation: compile-time
code inspects type values and emits concrete structs, enums, functions, and
implementation bundles through declaration-emitting `defmacro` forms.
Comptime-generated declarations, type reflection, and typed expression
macros are implemented; see [SPEC.md](../SPEC.md) sections 3.7 and 5.17.
Comptime code is
pure safe TypeLisp — no `unsafe`, `extern`, or host I/O — bounded by
deterministic fuel. Write hand-authored monomorphic declarations (such as a
domain-specific `Result*` enum) when a generated family has not been
requested; `(try expr)` is the propagation form over compatible concrete
Result-like enums, which may be different families as long as their `Err*`
payload types are equal (SPEC.md section 9).

To see what a macro generated, run `typelisp expand file.tl --at LINE:COL`
on a position inside an expression macro invocation. It checks the file
exactly as `typelisp check` does, then prints the innermost invocation that
covers the position: every enclosing invocation from the outermost inward,
and the checked expansion as source. Expansions that fail to typecheck are
still shown, with their diagnostics. The language server answers
`tl/expandMacro` with the same query.

### Top-level forms

`define` (variable / function), `defenum`, `defstruct`, `extern`, `import`,
`module`, and `defmacro`. Every top-level item is exported by default (there
is no `export` form).

```lisp
(defenum Tree (Leaf i64) (Node (Box Tree) (Box Tree)))
(defstruct Pair (fst i64) (snd i64))
(extern (foreign-add [a : i64] [b : i64]) : i64)
(extern (printf [fmt : (Ptr u8)] ...) : i32 (:symbol "printf"))
(extern foreign-add-ptr (:symbol "foreign_add_ptr") : (CFunc non-null (-> i64 i64)))
(import stdlib.string)
```

Structs and enums have stable inline native layout by default: struct fields
use declaration order with natural alignment; enums use an 8-byte tag plus
max-aligned payload storage. Comptime layout queries (`size-of`, `align-of`,
`offset-of`) use that layout. A recursive-by-value cycle has no finite inline
layout and is rejected; the compiler never inserts a hidden pointer or box.
Recursive data crosses the cycle through an explicit finite-size edge: a
`(Box T)` owning field or payload, a checked reference declared with
`(:lifetimes ...)`, or a raw pointer in a C-compatible `(:repr c)`
declaration. A raw pointer edge models C recursion and keeps the C layout and
unsafe access rules; it carries no ownership, lifetime, or nullability
guarantee.

```lisp
(defstruct CNode
  (:repr c)
  (value i64)
  (next (Ptr CNode)))

(defenum Tree (Leaf i64) (Node (Box Tree) (Box Tree)))
```

`extern` defaults to the target C ABI with the linker symbol equal to the
local name; `(:symbol "...")` binds an exact foreign symbol (without the
`_tl_` prefix used for ordinary TypeLisp declarations). Function-head externs
are direct external functions; bare-name externs are external data symbols,
and a `CFunc` data type holds a raw C function pointer called with the C ABI.
Native pointer data and native function-pointer results require an explicit
`CFunc` type. Nullable pointers must pass `c-fn-check` before invocation;
unsafe pointer modes also require an `unsafe` call context.
C varargs are declared with bare `...` (any C ABI tail) or `[arg : ...T]`
(homogeneous tail).

### Modules and imports

Dotted module imports bind a module alias and keep imported definitions out
of the local unqualified namespace: `(import stdlib.string)` binds `string`,
and `(import stdlib.core_macros as core)` binds `core`. Imported values,
types, constructors, variants, patterns, and macros are referenced with
dotted member access — `(string.eq left right)`, `[p : geometry.Point]`.
Macro imports use the same module identities, with expansion happening
before ordinary typechecking. Legacy string-path imports are rejected; use a
dotted module identity for every source import.

The compile driver prepends the stdlib runtime and the core macro module as
an implicit prelude, so bare `when`, `unless`, `and`, `or`, scalar `for`,
`any?`, `all?`, `+=`, `-=`, and bracket-arm `cond` resolve without imports. Stdlib modules otherwise resolve
local-first, then from `--stdlib-root <dir>` (or the
`TYPELISP_STDLIB_ROOT` fallback), then from the compiler's embedded copy of
the checked-in stdlib. Prefer
`--stdlib-root` for CI and reproducible scripts; see
[../stdlib/README.md](../stdlib/README.md) for the stdlib layout.

Within each module, type names and value names live in separate namespaces:
enum and struct type names share the type namespace, while functions,
variables, externs, struct constructors, and enum variant constructors share
the value namespace. An enum type may share a name with one of its own
variants. Module identity then qualifies both namespaces, so two modules can
define the same local name without colliding.

Enum variants can be written bare (`None`, `(Ok x)`) or enum-qualified
(`Option.None`, `(json.Result.Ok x)`). A pattern resolves a bare variant
against the scrutinee's enum. A constructor resolves it against the expected
enum type wherever one is known: a declared return type (through `if`,
`match`, `let` and `begin` tails), a typed `let`, a typed argument, a struct
field or variant payload, and a `set!` of a typed place. So
`(define (parse) : json.Result (Ok 1))` builds `json.Result.Ok` even when a
local enum also declares `Ok`, and the imported enum's variants never need
importing by name. A local binding of the same name wins; a module function,
value or struct constructor of that name makes the reference ambiguous.
Without an expected type, exactly one enum that the module declares or
imports with `.*` must declare the bare name; otherwise qualify it. In a
payload pattern, a bare name that spells a variant of the payload enum is
rejected: write `(I64)` to match that variant, or pick another binder name.

#### TLS 1.3 key schedule

Import `(import stdlib.tls_schedule as schedule)` from a source stdlib
checkout. When building an application outside that checkout, pass the
absolute path to its `stdlib` directory. The schedule module is available
through this source root and is absent from the standalone compiler's
embedded stdlib.

```sh
typelisp run consumer.tl --stdlib-root /path/to/typelisp/stdlib
```

The schedule supports the SHA-256 no-PSK full-handshake client. Call
`schedule.start-handshake` with a 32-byte shared secret and a
`ThroughServerHello` snapshot from `stdlib.net.tls_transcript`. Check the
peer's received `verify_data` with `schedule.verify-server-finished` at
`BeforeServerFinished`. After `OkVerify true`, advance with the
`ThroughServerFinished` snapshot to obtain an application owner and the
pending client handshake owner. Consume the application owner with
`schedule.into-application-parts` and match `(TlsApplicationParts client
server exporter)` to take the client traffic, server traffic, and exporter
master secret in that order. Pass that pending owner and the
`BeforeClientFinished` snapshot to `schedule.client-finished` to produce the
client's `verify_data`. Keep snapshot pointers within their live transcript
arena and make the schedule calls that accept them inside `unsafe`.

Derive AES-128 keys and static IVs with `schedule.client-handshake-keys`,
`schedule.server-handshake-keys` or `schedule.application-keys`. Move an
application traffic owner into `schedule.update-traffic` to derive its next
generation. Match each result and close every owner you keep but no longer
need using its cleanup function. Rejected transitions return the original
owner so you can retry or close it. The caller manages transcript updates
and installs derived traffic keys in the record layer.

The integration example exercises the public transitions and cleanup.
[TLS schedule consumer](../tests/integration/c105_tls_schedule.tl)

### Conditional compilation

`compile`, `run`, and `build` accept repeated `--cfg <name>` flags. Source
can wrap a top-level declaration as `(cfg predicate declaration)` or use the
expression form `(cfg predicate expr [else-expr])`, where `predicate` is a
flag name, `(all ...)`, `(any ...)`, or `(not ...)`. Inactive branches are
read but not parsed as declarations, so they can hide stage- or
platform-specific code. Target OS predicates are enabled automatically:
`linux`/`unix`/`target-linux`/`os-linux` and
`windows`/`target-windows`/`os-windows`.
CLI and editor cfg options may repeat aliases of the selected target. An alias
owned by the other target is a configuration error, including when the target
defaults to the host. Custom cfg names continue to apply to source and doctests.

`check`, `lint`, and `fmt` accept the same `--target` and repeated `--cfg`
selection (the CST formatter still formats every branch). The LSP uses the
nearest `typelisp.pkg` within an opened workspace root. A document without a
package uses the server host and the built-in defaults. Editors can supply
`target`, `profile`, a boolean `debug`, and a string-array `cfg` in `initializationOptions`, either directly or
nested below `typelisp`. The same keys are accepted in the `settings` object of
`workspace/didChangeConfiguration`. Omitted fields retain their current
editor values. An empty array clears the editor cfg list and keeps the
package cfgs. The server rechecks open documents after a settings change.

For checked-in lint debt, see the [baseline format, CLI flags and exit status](lint-baselines.md).

### Expression forms

`if`, `when`, `unless`, `let`, scalar `for`, `any?`, `all?`, `while` (with
unit `break`/`continue`), `+=`, `-=`,
`begin`, `set!`, `match` (nested/recursive enum patterns, constructor-shaped
and by-name `(fields ...)` struct patterns, `(slice ...)` length patterns over
borrowed Slices, `(or ...)` alternatives, `_`),
`ann`, `cast`, `return`, `try`, `foreach`,
`foreach-active`, `spmd-reduce`, `spmd-scan`, `spmd-compact`; arithmetic (`+ - * / %`), comparison
(`= != < <= > >=`), boolean (`and` `or`), and bitwise/shift (`bit-and`
`bit-or` `bit-xor` `shl` `shr`) operators. Unary operators are prefix forms
too: `(neg x)` negates a numeric operand (negation is not spelled with a unary
`-`), `(not x)` negates a `bool`, and `(bit-not x)` complements an integer.
Dotted syntax `place.field` reads a
struct field, and `(set! place.field value)` writes in place.
Body positions take several expressions evaluated in order as an implicit
`begin`: `let`, `define`, `lambda`, `while`, `when`, `unless`, `unsafe`, the
arena and resource forms, and the arms of `match` and `cond`:

```lisp
(match op
  [(Add n)
    (set! total (+ total n))
    total]
  [(Reset) 0])
``` Tuple slots and
array elements use `tuple-ref` and `array-ref`; every direct write still uses
`set!`.

Named top-level functions and `lambda` literals are pointer-sized closure
descriptor values. Non-capturing lambdas use static descriptors; capturing
lambdas snapshot supported captures (scalars, function values, `String`,
aggregates, fixed arrays — recursively deep-copied) into heap environments
that outlive the creating frame. Local non-escaping closures may capture
immutable references; escaping closures reject reference captures, and
mutation of captured names is rejected by design. A borrow of a by-value
capture borrows the lambda's own copy, so it cannot outlive the call; capture
a reference to the enclosing binding to return or store a borrow of it.
Direct, mutual, and supported indirect function-value tail calls are optimized
to jumps; ABI shapes that cannot be tail-jumped are conservatively emitted as
ordinary calls, as is a tail call whose argument borrows a local of the
calling frame (including an auto-borrowed scalar).

### Builtins and stdlib

Compiler-owned builtins are a small set: fixed-array and borrowed-Slice element
operations (`array-ref`, `array-length`/`length`, with element writes through
`set!`), checked
`slice-view`/`slice-mut-view`, string indexing/slicing primitives
(`substring`/`string-slice`, `int->string`), and the CPU instruction intrinsics.
Array, Slice, and string indexing/ranges are bounds-checked at runtime.
Everything else lives in stdlib modules imported
with dotted imports: printing and `panic`/`error` in `stdlib.io`, string
inspection/parsing in `stdlib.string`, files and processes in `stdlib.io`
and `stdlib.fs`, string building in `stdlib.str_cat`, `stdlib.format`, and `stdlib.text_buf`,
binary buffers in `stdlib.byte_buf`, arenas in `stdlib.arena`, and threading
in `stdlib.thread` / `stdlib.sync`.

## Current source conventions

Some transitional spellings survive while migrations finish. New code should
use the end-state forms:

- Use dotted module imports with aliases and qualified member access:
  `(import stdlib.string)` and `(string.eq left right)`. Legacy string-path
  imports have been removed: replace `(import "stdlib/string.tl")` with
  `(import stdlib.string)`.
- Prefer qualified short stdlib names such as `string.append`; flat
  module-prefixed names such as `string-append` are transitional.
- Use the prelude spellings `when`, `unless`, `and`, `or`, scalar `for`,
  `any?`, `all?`, `+=`, `-=`, and bracket-arm `cond`:
  `(cond [test expr ...] ... [else fallback ...])`.
- Count with `(for [i (iterator.range start end)] ...)` and walk a
  collection with `(for [item (& items)] ...)` rather than a hand-written index
  `while`; a range and a borrowed array, Slice,
  `__tl_dyn-array` or slots/len struct expand to a plain counting loop.
- Write a body sequence directly in a body position, including `match` and
  `cond` arms, rather than wrapping it in `begin`; `typelisp lint
  --redundant-begin` reports and fixes the wrappers.
- Build strings with `str-cat` or `text_buf`; do not add
  `string-append`/`string-concat` chains.
- Use `ByteBuf` and borrowed `bytes` views for mutable binary storage, not
  mutable `str` or compiler-private dynamic buffers.
- Use fixed `(Array T N)` values for fixed storage and vector/slice APIs for
  runtime-sized collections. Public unsized `(Array T)` is rejected.
- Mutate places in place with `set!`, including struct fields and boxed
  storage, instead of copy-on-update helpers.

## Diagnostics and LSP error budget

Each compiled root enforces a per-root error budget (`--max-errors <n>`, integer
`1..1000000`) across source-ordered parse and type errors, appending one `E0900`
summary when later declarations are left unchecked. CLI compiling commands
default to 50 errors; `typelisp lsp` defaults to 100 errors per analyzed root
and publishes `E0900` on the analyzed document URI (`0:0`–`0:0`, severity 3,
source `typelisp`).

In `typelisp lsp`, the limit is configured by `initializationOptions.maxErrors`
or `workspace/didChangeConfiguration` (direct or nested under `typelisp`),
taking precedence over `typelisp lsp --max-errors <n>` and the default 100.
Invalid, non-integer, or out-of-range `maxErrors` settings are ignored with a
`window/logMessage` warning (`type: 2`) while preserving the active limit.
