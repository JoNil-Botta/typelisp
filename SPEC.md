# TypeLisp Language Specification

> **Version:** 0.1.0-dev  
> **Targets:** x86_64 Linux (System V AMD64 ABI) and x86_64 Windows (Win64 ABI). macOS and ARM are not supported and are not near-term goals.  
> **Constraint:** self-hosted TypeLisp implementation; zero third-party dependencies.

This document is the specification of the TypeLisp language: what compiles,
what types mean, and what compiled programs promise. It describes the
language at its decided end state; section 8 records where the current
implementation still falls short of a rule in this document. The issue
tracker records design decisions and the work in flight.

---

## 1. Overview

TypeLisp is a statically typed Lisp/Scheme dialect that compiles to native
x86_64 assembly. Every expression has a known type at compile time. There is
no runtime type tagging, no garbage collector, and no interpreter.

### Design goals

The language is built around these ten pillars; later sections give the
binding contracts for each. They are decision criteria and measured targets,
not a claim that every current implementation already meets them: section 8
records the implemented subset.

- **C-class control and native layout.** Programs compile straight to x86_64
  machine code for `linux-x86_64` and `windows-x86_64`, and structs and enums
  keep their declared native/C layout. There is no bytecode VM, interpreter,
  or garbage collector, and no hidden representation change such as implicit
  boxing (sections 3.5.3 and 4.7.3). This does not inherit C's undefined
  behavior into safe code.
- **Rust-class safety and usability.** Every expression has a known type at
  compile time; there is no runtime type tagging. Safe code has no undefined
  behavior (see the table below). Ownership, moves, borrows, lifetimes, and
  arena regions are checked statically, in the spirit of Rust but with arenas
  instead of general `free` or garbage collection. Usability means
  diagnostics, workflows, documentation, and ordinary API use meet a
  comparable practical standard without importing Rust's language
  complexity.
- **`clang -O2`-class generated-code performance with fast compilation.**
  Generated code quality is a measured target, approaching `clang -O2` on the
  benchmark corpus and tracked deterministically through paired C baselines
  and instruction-count CI gates. It is not a claim that every current
  program already meets it. Compilation itself stays fast as an independent
  guarded target, and optimization work accounts for both.
- **Lisp simplicity and minimal magic.** The language keeps a small core of
  explicit, inspectable mechanisms. Ordinary data does not acquire hidden
  heap identity, and the compiler does not silently insert pointers, boxes,
  or other representation changes.
- **Zig-style comptime expressed as Lisp macros.** No source-level generics,
  traits, interfaces, or `impl`; compile-time generation and typed expression
  or declaration macros produce concrete declarations (sections 3.7 and
  5.17).
- **ISPC-style SPMD.** One source model with
  `foreach`/`spmd-reduce`/`spmd-scan`/`spmd-compact` uniform/varying semantics
  and scalar-equivalent SIMD lowering for supported subsets (section 5.15).
  Gaps are stated honestly in section 8 rather than silently scalarized.
- **Full self-hosting and zero package dependencies.** Compiler, stdlib,
  tooling, and tests are written in TypeLisp; each published stage0 builds
  its own successor. Host OS interfaces and the documented native
  assembler/linker inputs are distinguished from package dependencies until
  owned object/linker chains remove them.
- **Deterministic, native Linux/Windows tooling.** Identities, diagnostics,
  and artifacts where specified are reproducible, and supported behavior is
  equivalent on both native targets. This does not require byte-identical
  binaries across different ABIs.
- **Zero is initialization.** The all-zero state of every ZII storage type is
  valid, safely overwritable, and safely discardable without hidden
  construction, allocation, or cleanup (section 5.12.1). It does not require
  a compiler-special `(init)` expression, silently choose a domain
  constructor, or make a checked non-null reference readable before explicit
  initialization.
- **Arena-based allocation and reclamation.** There is no garbage collector
  and no general-purpose per-object `free`: allocation is explicit, ordinary
  data does not acquire hidden heap identity, and memory is reclaimed through
  program-lifetime, scoped, first-class, or atomic arenas under the checked
  ownership and lifetime model (section 7).

C3-style module identity remains a binding design rule rather than a pillar:
module identity participates in name resolution and symbol naming (section
4.4).

### Recursive native layout and explicit indirection

Structs and enums use ordinary explicit native layout. The compiler never
silently boxes a field or variant, and it never inserts a hidden pointer to
make a source layout finite.

1. A recursive-by-value cycle is rejected because no finite native layout can
   contain itself inline (section 4.7.3).
2. A recursive edge is an explicit finite-size representation supported by
   the language: a raw pointer field in a C-compatible `(:repr c)` declaration
   (section 3.4), a checked reference `(& r T)` or `(&mut r T)` (section
   3.10), or an owning arena-backed indirection such as `(Box T)` (section
   3.4.1).
3. C-compatible declarations model C recursive structures through explicit
   raw pointer fields, preserving the C ABI shape and the ordinary unsafe
   access rules.
4. Safe ownership, lifetime, nullability, allocation, and reclamation claims
   depend on the chosen indirection type. Native C layout alone does not
   prove any of them, and a raw pointer edge is not documented as safe merely
   because the layout is finite.
5. `(Box T)` remains an available arena-owning value type, but it is not the
   required or defining representation of recursive TypeLisp data.

The same rule covers mutually recursive declarations: every cycle in the
aggregate layout graph must cross one of those explicit edges.

### Safe code: no undefined behavior

Safe TypeLisp programs do not have undefined behavior. A conforming compiler
and runtime must handle every accepted safe-code operation with exactly one of
these outcomes:

- **Static reject:** the program is rejected before lowering/code generation.
- **Deterministic runtime trap:** the program aborts through a documented
  runtime trap path instead of continuing with an invalid value or invalid
  memory access.
- **Defined result:** the operation produces the specified value, including
  specified wrapping behavior where the language says arithmetic wraps.

Safe code is source outside an `(unsafe ...)` context and outside calls or
references to declarations marked unsafe. An unsafe context does not disable
ordinary type checking; it only moves responsibility for raw-pointer,
foreign-ABI, and manual resource-reset invariants to the programmer.
Optimizations may rely on the static type, move, borrow, and region facts
below, but must not reinterpret accepted safe code as having behavior outside
this table.

| Safety area | Safe-code outcome | Binding rule |
|-------------|-------------------|--------------|
| Integer `+`, `-`, `*`, and `neg` overflow | Defined wrap | Wrap modulo 2^N for the result type width; signed results interpret the wrapped bits as two's-complement values. See section 5.4. |
| Integer `/` and `%` invalid operands | Deterministic runtime trap | Divisor zero and signed minimum divided/remaindered by `-1` trap through the integer division/remainder abort path. See section 5.4. |
| Integer shift counts | Deterministic runtime trap | `shl`/`shr` trap when the count is negative or not less than the left operand's bit width. See section 5.4. |
| Scalar numeric casts | Defined result | Integer/integer, integer/`char`, `f64` ↔ `f32`, and integer/`char` ↔ float casts use defined truncation, sign/zero-extension, and round-to-nearest/truncate-toward-zero rules. See section 3.8. |
| Non-numeric casts | Static reject | Casts touching non-numeric types are rejected before lowering. See section 3.8. |
| Array, string, slice, and generated collection bounds | Deterministic runtime trap | Out-of-bounds indexing, invalid slice ranges, invalid buffer lengths, and allocation byte-count overflow trap through the bounds-check abort path. SPMD inactive tail lanes perform no bounds checks or memory accesses. See sections 5.15 and 6.1. |
| Initialized-before-use and no use-after-move | Static reject | Safe code cannot read an uninitialized place or a place whose move-only value has been moved. Move-only aggregate semantics are specified in section 4.7.2. |
| Borrow/reference validity and arena escape | Static reject | References and region-tagged values cannot outlive their lifetime/arena, be returned or stored into a longer-lived slot, or be captured by an escaping closure. Non-lexical last-use shortening applies to straight-line sequences, path-sensitive `if`/`match` joins, and bounded scalar-loop exit/backedge summaries. See sections 3.9, 3.10, 4.7.2, 5.16, and 7.3. |
| Mutation through shared references | Static reject | Safe code cannot write through an immutable/shared reference; mutable-reference writes require exclusive access. Aggregate-handle mutation is governed by the move and aliasing rules in sections 4.7.2 and 7.6. |
| SPMD safe-code data-race freedom | Static reject | Safe `foreach`/SPMD code rejects varying calls, unsupported varying control flow, unsafe shared mutation, and reduction shapes that cannot be proven race-free. See section 5.15. |
| Task-thread data-race freedom | Static reject | Safe task-threading APIs reject captured, sent, returned, or shared values whose arena owner does not prove storage lifetime across the participating threads, or whose structural classification does not prove race-free access. See section 6.5. |
| Invalid enum/struct states | Static reject | Safe code constructs enums and structs only through their checked constructors and pattern forms. Arbitrary bit construction, invalid variants, invalid field layouts, and recursive-by-value aggregate states are rejected. See sections 3.5, 4.7, and 5.13. |
| Raw pointers, syscalls, foreign ABI assumptions, and manual arena reset | Static reject | Safe code may pass, return, compare, and null-test raw pointer values, but dereference, write, offset, pointer/integer casts, volatile access, direct syscall invocation, foreign ABI invariants beyond the declared signature, and invalidating manual arena operations require `(unsafe ...)`. See sections 3.4, 5.20, 7.3, and 7.4. |
| Invalid comptime-to-runtime values | Static reject | Comptime generation and reflection cannot smuggle invalid runtime values, invalid types, or unstable compiler-internal identities into safe runtime code; runtime observation of comptime-only metadata is rejected. See sections 3.7 and 5.17. |
| Valid comptime-generated runtime values | Defined result | Accepted generated declarations and values have ordinary valid runtime representations and follow the same safe-code contract as hand-written declarations. See sections 3.7 and 5.17. |

### Compilation pipeline

```
Source (.tl)
    ↓
Lexer → Tokens
    ↓
Parser → AST
    ↓
Type Checker → Typed AST
    ↓
Lowerer → IR (3-address code, basic blocks, SSA)
    ↓
Optimizer → constant folding, GVN/CSE, copy propagation, DCE, LICM,
            inlining, strength reduction; opt-level 2 adds scalar
            register allocation
    ↓
Backend → x86_64 assembly (.s)
    ↓
Native toolchain → executable (ELF on Linux, PE on Windows)
```

---

## 2. Lexical structure

### 2.1 Tokens

The lexer produces exactly fourteen token kinds (`Token` in `src/token.tl`).
Keywords, booleans, `unit`, and identifiers are **not** distinct tokens: every
one of them is a `Sym`, and the parser decides what a symbol means from its
position. A token table that lists `define`, `if`, `true`, or `unit` as token
kinds does not describe this lexer.

| Token | Lexeme | Notes |
|-------|--------|-------|
| `LParen` | `(` | |
| `RParen` | `)` | |
| `LBracket` | `[` | Binding clauses, parameter lists, `cond` arms |
| `RBracket` | `]` | |
| `Int` | `[-]?([0-9]+ \| 0[xX][0-9a-fA-F]+ \| 0[bB][01]+)` | Integer literal; carries the original text |
| `Float` | `[-]?[0-9]+\.[0-9]+` or `[-]?[0-9]+(\.[0-9]+)?[eE][+-]?[0-9]+` | `f64` literal; carries the exact original text |
| `Str` | `"..."` | String literal, interned |
| `Char` | `'x'`, `'\n'`, `'\''` | Character literal |
| `Sym` | see below | Interned symbol: every keyword, identifier, `true`/`false`, `unit`, operator, and dotted path |
| `Quote` | `'` | Only when not opening a character literal |
| `Backtick` | `` ` `` | Quasiquote |
| `Comma` | `,` | Unquote |
| `CommaAt` | `,@` | Unquote-splicing |
| `End` | | End of input |

#### Symbols

A symbol is a run of alphanumerics and these punctuation characters:

```
- + * / ? ! > < = & : _ . %
```

Punctuation may appear **at the start** of a symbol as well as inside it, so
`&mut`, `->`, `<=`, `%`, `!`, `set!`, and `replace!` are all single `Sym`
tokens. `.` is a
symbol character rather than a token, which is why a dotted member access such as
`string.eq` lexes as one symbol and is split later by name resolution.

`:` is a symbol character with three additional rules:

- a symbol beginning with `:` at the head of a list is a metadata keyword, as in
  `(:symbol "printf")` and `(:lifetimes source)`;
- `:as` is lexed as one whole symbol, for `(import stdlib.string as s)`;
- a trailing `:` is kept attached in a package-qualified prefix such as `pkg:`,
  which is an exception to the ordinary splitting of `:`.

Elsewhere `:` separates a binder from its type, as in `[x : i64]`, where it is a
`Sym` in its own right.

#### Quote versus character literal

`'` is ambiguous and resolved by lookahead: it opens a `Char` when the source
matches a character literal, and is otherwise a `Quote` token. A legacy character
spelling is still accepted for compatibility.

### 2.2 Comments

Semicolon starts a line comment: the lexer skips everything from `;` through
the next newline. Double semicolons are simply two semicolon characters; the
first one starts the comment.

The documentation extractor recognizes public documentation comments before
comments are discarded:

- `;#` starts a module/file documentation line.
- `;:` starts an outer item documentation line attached to the next supported
  top-level item: value `define`, function `define`, `extern`, `defenum`, or
  `defstruct`.
- `;#` and `;:` are the only public documentation comment syntaxes.
- `;` and `;;` are ordinary comments and are not public documentation.
- A documentation line is a line outside any top-level form whose first
  characters after any spaces and tabs are `;#` or `;:`. Lines inside a
  top-level form, including its comments and string literals, belong to that
  form and are never documentation lines. Lines end at LF, CRLF, or a lone CR,
  and the line break is not part of the line. The text after the marker, minus one leading space, is
  that line of documentation. A marker after code on the same line is an
  ordinary trailing comment.
- Successive `;:` lines collect into one pending item doc block, one
  documentation line per `;:` line. A line containing only spaces and tabs
  is skipped: it neither adds text to nor clears the pending block, whether it
  falls between two `;:` lines or between the block and its item. An empty
  `;:` line adds an empty documentation line, such as a paragraph break.
  `typelisp fmt` deletes blank lines inside a comment run before a form, so
  formatting never changes which item a block attaches to or its text.
- An ordinary comment line, a `;#` line, an unsupported top-level form, or
  other source text clears the pending block without attaching it. A pending
  block at EOF is ignored.

Documentation tests are fenced examples inside public documentation comments.
`typelisp doc --test <file.tl>` recognizes Markdown code fences whose info
string starts with `typelisp` or `tl`, extracts them from `;#` module docs and
attached `;:` item docs, and checks each example as a standalone TypeLisp
source file. Results are reported per file for multiple explicit inputs and
for package doctests. An example passes when it parses, resolves imports, and
type-checks. Adding `expect-error` after the language tag inverts the
expectation: the example must fail during loading, parsing, or type checking.
`run` is mutually exclusive with `expect-error`. A runnable fence must include
`;; doctest-exit: <integer>` in the example body and may include
`;; doctest-stdout: -` / `;; doctest-stderr: -` or `literal:<escaped text>`
with `\n`, `\t`, `\r`, and `\\` escapes. Runnable examples execute on targets
that support the build/run path; other targets report an unsupported
runnable-doctest failure. Fences in other languages are ignored; unknown
TypeLisp fence options, empty TypeLisp examples, and unterminated TypeLisp
fences are malformed doctests.

`typelisp doc` generates package documentation. From a package directory, the
bare command discovers the nearest manifest and deterministically writes an
offline HTML site to `<package>/target/doc/`, with `index.html`, local CSS, a
dependency-free search client, and its identity-bound search index. `--open`
passes the generated index as one argument to the platform opener on graphical
Linux and Windows hosts; a headless, unavailable, or failing opener is
non-fatal and the command prints the exact generated index path.
`TYPELISP_DOC_OPEN_PROGRAM` may select a different opener executable without
changing that one-argument, no-shell boundary. The site also documents each
direct dependency from the same resolved graph and exact path or Git pins that
`build` uses for the selected target, in `target/doc/deps/<name>-<version>-<hash>/`, where `<hash>`
is the first 16 hex digits of the SHA-256 of the dependency's exact identity
`<name>@<version> path:<declared path>` or
`<name>@<version> git:<url>#<commit>`. Two dependencies with the same
manifest name therefore never share a site. A documented `import` through a
dependency alias links to that dependency site at the canonical declaration
anchor, or at the module anchor when the declaration has none. `--no-deps` guarantees root-package-only output, without
resolving the graph, and renders such imports as unresolved externals rather
than linking them. When a dependency directory already holds a site for
another identity, or a Git checkout's cache metadata does not verify, the
command fails before publishing anything.

Explicit `-o <out.md>` preserves deterministic single-file Markdown output and
cannot be combined with `--open`. Rendering
`typelisp doc input.tl -o output.md` loads the entry file with the normal
import resolver and emits one deterministic Markdown document for the entry
plus each reachable imported module once, including module navigation and
source/module sections. A generated module instantiated by a concrete macro
import, in loaded source or in a module-doc example, is documented under its
generated module identity, and its synthetic generated-import records list
every distinct concrete import form that contributed declarations to that
module in first-seen order. A vector import and a sort extension that adds
declarations to the same generated vector module therefore both appear, and
two aliases or spellings for one target keep both forms, while an exact
repeated target/form pair appears once. Each form is paired with its expanded
target through the module that wrote the import, so an alias reused in another
module never takes that module's form. Package documentation uses the package
source discovery path selected by `--manifest-path <typelisp.pkg>`, or the
nearest manifest when no explicit input is supplied.

The composed static documentation site emits a deterministic
`typelisp-docs-search-index.js` beside its pages. The index records modules,
documented declarations, declaration signatures and short documentation text,
guide pages, and guide headings in site order. Declaration identities and
anchors are derived from module path, declaration kind, and declaration name;
synthetic generated imports additionally include their generated form. Each
component is encoded injectively: ASCII letters, digits, and `-` are kept, and
every other byte becomes `_` followed by two lowercase hexadecimal digits.
Encoded components are joined with `.`, which no encoded component contains, so
distinct declarations always receive distinct anchors. Source
declarations record a one-based source line, and rendered API entries link to
that exact line at the documented source revision. Every page and the search
index carry matching compiler, source, and package identities. The client-side
search uses no network service or third-party JavaScript, supports `/`, arrow
keys, Escape, and normal link activation, and refuses a stale index whose
identities differ from the page.

### 2.3 String escapes

| Escape | Meaning |
|--------|---------|
| `\n` | Newline (LF, `0x0A`) |
| `\t` | Tab (`0x09`) |
| `\r` | Carriage return (`0x0D`) |
| `\\` | Backslash |
| `\"` | Double quote |

Any other escaped character denotes that character literally: `\0` in a
string is the character `0`, not a NUL byte.

After escape processing, a source string literal must be well-formed UTF-8.
The compiler rejects the first malformed sequence and reports its failure
byte at the corresponding source location, including through escapes. Valid
one- through four-byte scalar encodings retain their exact bytes. This is a
source-literal rule, not an invariant on runtime-created `String` values.

### 2.4 Numeric literals and type inference

Integer literals default to `i32` when unconstrained. In an expected integer
position, an integer literal adopts the expected type (`i8`, `i16`, `i32`,
`i64`, `u8`, `u16`, `u32`, or `u64`) when the literal text's magnitude is
representable by that target type. Range checks are deterministic for decimal,
hex (`0x...`), and binary (`0b...`) spellings, including the full `u64` range
through `18446744073709551615` / `0xffffffffffffffff`; negative integer
literals are not representable by unsigned expected types. Out-of-range
contextual literals are compile-time errors; explicit
`(cast expr : target_type)` keeps the normal cast semantics, including
truncation/wrapping behavior for supported numeric casts.
For binary operators, an integer literal operand may adopt the other integer
operand's type; two unconstrained integer literal operands use the `i32`
default. An `if` branch or `match` arm likewise adopts the type of another
branch or arm when that type does not merge with its own (see §5.6), so an
unconstrained literal branch takes the other branch's integer type when the
literal fits it. Floating-point literals are always `f64` unless a contextual `f32`
expected type is present. Exponent-only forms such as `1e10` are `Float`
tokens, and exponent/fraction spellings retain their source bytes through
formatting. An exponent marker must have an optional sign and at least one
digit; malformed markers are lexical errors. Exponent notation participates in
the same deterministic parsing and range checks as other decimal floats.
Source float constants are finite-only: decimal float literal text that parses
to non-finite `f64`, or that rounds to non-finite `f32` in a contextual `f32`
position, is rejected during typechecking. There is no source syntax for
infinities or NaN: `NaN`, `nan`,
`Infinity`, `inf`, and similar spellings are ordinary identifiers and remain
unbound unless a program declares such names.

---

## 3. Type system

### 3.1 Primitive types

| Type | Size | Notes |
|------|------|-------|
| `i64` | 8 bytes | Signed 64-bit integer |
| `i32` | 4 bytes | Signed 32-bit |
| `i16` | 2 bytes | Signed 16-bit |
| `i8`  | 1 byte  | Signed 8-bit |
| `u64` | 8 bytes | Unsigned 64-bit |
| `u32` | 4 bytes | Unsigned 32-bit |
| `u16` | 2 bytes | Unsigned 16-bit |
| `u8`  | 1 byte  | Unsigned 8-bit |
| `f64` | 8 bytes | IEEE-754 double precision |
| `f32` | 4 bytes | IEEE-754 single precision |
| `bool`| 1 byte  | `true` (1) or `false` (0) |
| `char`| 1 byte  | Single ASCII/byte value |
| `unit`| 0 bytes | Sentinels for "no value" (similar to `void` or `()`) |

### 3.2 Aggregate types

**Tuple:** `(Tuple t1 t2 ... tn)`
- Fixed-size, heterogeneous inline structural values. Layout is sequential
  with natural alignment per element, recursively through nested aggregates.
- Tuple literals and `tuple-ref` use that inline representation. Non-empty
  tuples can cross internal function boundaries as by-value parameters and
  returns; their target-specific transport is specified in section 11.

**Fixed array:** `(Array type size)`
- Size must be a compile-time constant.
- Fixed-array literals are inline structural values with recursive natural
  layout. Non-empty fixed arrays can cross internal function boundaries as
  by-value parameters and returns; their target-specific transport is
  specified in section 11.
- `array-ref` reads and `(set! (array-ref place index) value)` writes on fixed
  arrays are bounds-checked and use the compile-time length. Zero-sized fixed arrays have no internal transport
  representation and are rejected when used as internal parameters or
  returns.
- Public `Array` means this fixed-size form only. Fixed arrays, stdlib
  vectors, and slices are the collection surface of the language; growable or
  runtime-sized collections use the vector and slice surfaces.
- Collection APIs inspect existing storage through immutable borrows and
  mutate through `&mut`. Mutating collection operations update storage in
  place instead of returning copied whole collections.

Unsized public `(Array T)` — written without a size — is rejected. Compiler
and stdlib implementation code names the corresponding private dynamic buffer
`(__tl_dyn-array T)` for vector backing storage, SPMD lane and result
buffers behind the vector/slice surface, FFI/runtime buffers, and
compiler-internal pools. Its storage is an inline 16-byte, 8-byte-aligned
memory-class descriptor `(data_ptr : u64, length : i64)` updated in place by
`__tl_array-push!`; all-zero `{null, 0}` is the valid empty buffer (ZII,
section 5.12.1). The stored length is always non-negative. The typed
`(__tl_make-array T n)` form requires a ZII element type and supplies zeroed
storage (§5.12.1, §6.1). Dynamic-buffer literals supply the actual values.
Public APIs must not expose the type as a growable collection. `__tl_dyn-array` is accepted only as the private transitional spelling;
there is no public unsized `Array` alias.

**Borrowed Slice referent:** `(Slice T)`
- `Slice` is an unsized borrowed referent. A bare `(Slice T)` is rejected in
  runtime by-value positions: parameters, returns, locals, globals, fields,
  enum payloads, tuple elements, array elements, and nested unsized positions.
- The legal runtime forms are an immutable reference
  `(& lifetime (Slice T))` and an exclusive mutable reference
  `(&mut lifetime (Slice T))` (with the lifetime elided in ordinary function
  signatures). A `Slice` element must otherwise be a valid sized runtime type;
  another unsized `Slice` cannot be nested as an element.
- `(slice ...)` patterns match borrowed Slice views by length and bind their
  elements and the remaining view (§5.13).
- A borrowed Slice reference is allocation-free and drop-free. Its runtime
  value is a pair consisting of a data pointer followed by a non-negative
  signed `i64` length, with size 16 bytes and alignment 8. It is a view into
  storage owned elsewhere and does not extend that storage's lifetime.
- Shared Slice references are copyable aliases. Mutable Slice references are
  exclusive, non-copying handles; the ordinary borrow checker enforces their
  ownership, provenance, and non-lexical last-use rules.
- Source and generated declarations preserve `Slice` structurally and
  deterministically. Surface AST/TLCI images, cache and hash identities, and
  textual IR retain the Slice shape and recursively composed element type; a
  Slice is never flattened into an opaque handle or an unrelated C ABI record.
  For example, textual IR renders a borrowed signature as
  `(& lifetime (Slice i64))`.

**Owned string:** `String`
- `String` is an owned, immutable byte-string value represented inline as a
  16-byte, 8-byte-aligned `{data_ptr, length}` descriptor (`Ptr u8` and `i64`).
  The all-zero descriptor `{null, 0}` is the empty string `""`, making `String`
  zero-initializable (§5.12.1).
- String literals have type `String`. Non-empty literal bytes live in static
  read-only data, while `""` carries `{null, 0}` with no static storage; in
  either case the source value is an owned `String`, not a borrowed `str`.
- Source literals are validated as UTF-8 after unescaping (§2.3). Safe byte
  construction remains capable of producing arbitrary-byte strings.
- Runtime-created strings from `str-cat`/the low-level concat primitives,
  `substring`, `read-file`, `arg`, `int->string`, stdin/file reads, and
  stdlib helpers allocate fresh byte storage in the active arena.
- `String` is move-only under the aggregate ownership rules in section 4.7.2.
  Non-consuming string operations borrow the string through
  `(& lifetime str)` views rather than consuming the owned value.

**Borrowed string referent:** `str`
- `str` is an immutable borrowed byte-string referent. It is not a
  first-class value type.
- Bare `str` is rejected in value positions: parameters, returns, locals,
  globals, fields, enum payloads, tuple elements, and array element types.
- The only accepted source form for borrowed text is an immutable reference
  `(& lifetime str)`. Mutable string references `(&mut lifetime str)` are
  rejected; mutable bytes use `ByteBuf` and `bytes`.
- `str` is not NUL-terminated. Its length is carried with the borrowed view.

**Owned mutable byte buffer:** `ByteBuf`
- `ByteBuf` is an owned, move-only mutable byte buffer allocated in the
  active arena. It stores a data pointer, live length, and capacity.
- The live range `[0, len)` is initialized byte storage. The spare capacity
  range `[len, capacity)` is reserved implementation storage and cannot be
  read by safe code.
- `ByteBuf` has no text, encoding, or NUL-termination invariant.
- Safe borrowed byte views validate `0 <= len <= array-length slots` before
  constructing the view. An invalid public length takes the ordinary bounds
  trap. Raw string-copy helpers require explicit unsafe context and a proof
  of their source and destination extents.
- Growing a `ByteBuf` may allocate a new active-arena backing store and copy
  the live bytes. The old backing store is not reclaimed until its arena is
  reset or the process exits.

**Borrowed byte-slice referent:** `bytes`
- `bytes` is a borrowed byte-slice referent, not a by-value type.
- `(& lifetime bytes)` is an immutable borrowed byte view.
- `(&mut lifetime bytes)` is an exclusive mutable byte view over a
  fixed-length range. It may update existing bytes but cannot grow the owner.
- Bare `bytes` is rejected in value positions: parameters, returns, locals,
  globals, fields, enum payloads, tuple elements, and array element types.

### 3.3 Function types

`(-> arg1 arg2 ... ret)`
- Function pointers exist in the type system and ABI.
- Direct calls are resolved at compile time; indirect calls through function
  pointer values use `call *%rax`.
- A named top-level function can be used as a non-capturing function pointer
  value, e.g. `(apply1 inc 41)` where `apply1` takes a `(-> i64 i64)`.
- Non-capturing `lambda` literals are lifted to deterministic synthetic
  top-level functions and materialized as raw function pointer values.
- Capturing `lambda` literals build heap-allocated closure environments and
  evaluate to closure descriptor values. Supported captures are scalars,
  function values, `String` handles, array handles, and tuples of scalars
  (see §5.14).

A function or extern declared with `(unsafe declaration)` has a checker-only
unsafe-call effect even though its ABI remains the ordinary `(-> ...)` shape.
It may be named only as the syntactically immediate target of a call inside an
explicit `(unsafe ...)` expression. It cannot be materialized as a plain
function value -- including through locals or globals, annotations, branches,
arguments, returns, assignment, aggregates, boxes, arrays, or closure capture
-- because the ordinary function type has no place to retain that effect. This
restriction applies even while evaluating an `unsafe` block. A safe wrapper is
an ordinary function or lambda whose own deferred body contains the explicit
unsafe call; merely constructing a lambda inside an outer `unsafe` does not
make its later execution unsafe.

Every non-reference runtime parameter is an ordinary by-value parameter. At a
call boundary, a `Copy` argument is copied and remains usable; a non-`Copy`
argument is moved into an owned callee-local value and its source place becomes
invalid. This rule is identical for named, qualified, generated, lambda, and
function-value calls. Callable identity uses the ordinary parameter type, for
example `(-> String i64)`.

The removed `:consume` parameter metadata and `(:consume T)` callable-type form
are rejected. Borrowed APIs instead declare `(& lifetime T)` or
`(&mut lifetime T)` parameters. Foreign `extern` declarations retain the FFI
boundary rules in §5.5; they do not acquire a TypeLisp ownership effect.

A by-value runtime parameter may declare one destruction effect,
`[owner : T (:invalidate r)]`: the call destroys the arena owner of lifetime
`r`, which `T` must contain. The parameter's type is recorded as
`(:invalidate r T)`, which is also how a function type spells it, for example
`(-> (:invalidate r (arena.Arena r)) unit)`. The effect is part of callable
identity, so a function type with it neither converts to nor from the same type
without it, but it has no ABI effect: the argument is passed exactly as `T`.
Section 5.16 gives the callee obligation and the caller effect. Missing,
malformed, or repeated `:invalidate` metadata and `:invalidate` on a `comptime`
parameter are parse errors. The checker rejects the effect on an `extern`
parameter, on a reference type, on a type that does not contain `r`, and
anywhere but a parameter type; it also rejects a signature that invalidates
one lifetime through two parameters or whose result type contains an
invalidated lifetime.

### 3.4 Raw pointer types

Raw pointers are the explicit unsafe surface for FFI and low-level memory
work. They are intentionally separate from safe references and borrowing: raw
pointers are unsafe values, not checked references.

```lisp test=ignore name=raw-pointer-type-template reason=template
(extern (read-byte [arg0 : (Ptr u8)]) : u8)
(extern (write-byte [arg0 : (MutPtr u8)] [arg1 : u8]) : unit)
```

Type forms:

- `(Ptr T)` is a raw pointer to a value of type `T` that may be read through
  unsafe operations but may not be written through source-level pointer write
  operations.
- `(MutPtr T)` is a raw pointer to mutable storage for a value of type `T`;
  unsafe reads and writes are allowed.
- `Ptr`/`MutPtr` are source-level types, not ownership or lifetime types.
  They carry no borrow, aliasing, provenance, bounds, initialization,
  alignment, or non-null guarantee.
- Raw pointer values are pointer-sized, nullable, freely copyable ABI values.
  Copying a pointer copies only the address.
- There is no implicit conversion between `Ptr` and `MutPtr`; use the
  explicit unsafe `ptr-cast` operation.
- `T` may be any backend ABI value type that can be loaded or stored as a
  value. The tuple and fixed-array by-value ABI limitations apply.

Safe code may mention raw pointer types, bind/copy/pass/return raw pointer
values, call `extern` functions whose signatures contain raw pointers,
construct typed null pointers, and test pointers for null. Safe code may not
dereference, write through, offset, or cast raw pointers.

`(ptr-addr-of place)` is the unsafe source operation for deriving a raw
pointer from compiler-known storage. The v1 `place` grammar is deliberately
narrow: whole local or parameter storage (including a slot whose stored value
is a reference), struct-field paths rooted in owned storage, and fixed-array
element paths rooted in owned storage. The result is a raw pointer value; it
carries no checked borrow, lifetime pin, provenance, aliasing, or move
restriction. The caller is responsible for keeping the owner storage live and
valid for every later raw-pointer use.

#### 3.4.1 Arena-owned `(Box T)` indirection

`(Box T)` is an explicit, safe, arena-owned indirection type. A box value is a
pointer-shaped owning handle to storage that contains one `T`, allocated in
the active arena. It is one supported way to cross a recursive aggregate
layout edge, not hidden boxing: structs and enums keep their declared inline
native layout, a recursive-by-value cycle is rejected, and a raw pointer in a
C-compatible `(:repr c)` declaration or a checked reference are equally
supported finite-size edges (section 1 and section 4.7.3). A box is neither
required nor the defining representation of recursive data.

`(Box T)` is distinct from every other pointer-like surface:

- `(Ptr T)` / `(MutPtr T)` are unsafe, nullable, copyable raw addresses for
  FFI/runtime work. They do not own the pointed-to value.
- `(& r T)` / `(&mut r T)` are non-owning checked references tied to an owner
  lifetime or arena.
- `(Box T)` owns the allocated `T` value. The box handle is move-only, not
  copyable, and its storage is reclaimed only with the arena that owns it.

Box type syntax is a built-in type constructor like `(Array T N)`,
`(Tuple ...)`, and raw pointer types. It is not source-level generics. The
parser must reject malformed box types such as `(Box)`, `(Box A B)`, and
`(Box T extra)` with a source-located type diagnostic.

`(box expr)` allocates storage for the value produced by `expr` in the active
arena and returns `(Box T)`, where `T` is the type of `expr`. In the calling
thread's default arena the result type is `(Box T)`. Inside
`(with-arena r ...)`, allocation targets `r` and the result type is
`(in r (Box T))`; it follows the same region escape rules as other
arena-owned handles.

`(deref value)` projects through safe indirection. For `(Box T)`, `(& r T)`,
and `(&mut r T)` receivers the result is `T` (with the receiver's region or
lifetime provenance retained where applicable). Copyable values are read
without consuming the receiver. Moving a non-Copy value from an owned Box
consumes the Box handle, and moving a non-Copy field or tuple element out of it
leaves it partially moved (section 4.7.2, whole-place and path moves); moving a non-Copy value through either reference kind
is rejected unless a future replacement operation explicitly supports it. The
same rule covers an element read through a fixed-array or `Slice` reference
(section 4.7.2). To copy such a value, pass the reference to an explicit
clone function (section 7.6).

`(set! (deref value) replacement)` writes through an owned Box or mutable
reference storage place. Shared references are read-only. The replacement must
typecheck against `T` and satisfy the same region/reference store checks as
other place mutations. Borrowing `(deref value)` borrows the projected storage
under the ordinary lexical exclusivity rules.

The former `box-get` and `box-take` source forms are removed. The parser emits
focused migration diagnostics directing old source to `deref`; internal AST
nodes may retain implementation-oriented names.

Examples:

```lisp test=ignore name=box-recursive-list reason=illustrative
(defenum ListI64
  (ListNil)
  (ListCons i64 (Box ListI64)))

(define one-two : ListI64
  (ListCons 1 (box (ListCons 2 (box ListNil)))))
```

```lisp test=ignore name=box-recursive-tree reason=illustrative
(defenum Tree
  (Leaf i64)
  (Node (Box Tree) (Box Tree)))

(define small-tree : Tree
  (Node (box (Leaf 1)) (box (Leaf 2))))
```

```lisp test=ignore name=box-deref-copyable-field reason=illustrative
(defstruct Counter
  (label String)
  (count i64))

(define (boxed-count [c : (Box Counter)]) : i64
  (let [counter : Counter (deref c)]
    counter.count))
```

### 3.5 User-defined types

#### 3.5.1 Enums (sum types)

```lisp test=ignore name=enum-template reason=template
(defenum Name
  (Variant1 field1_type field2_type ...)
  (Variant2)
  (Variant3 single_field_type)
  ...)
```

- Each variant has a numeric **tag** (0-based index).
- Layout: `(tag : u64, payload ...)` — tag word + maximum payload size across
  all variants.
- Nullary variants have no payload; they occupy only the tag word.
- Variant constructors and patterns may be written as unqualified names
  (`Red`, `(Some x)`) or as enum-qualified names (`Color.Red`,
  `(Option.Some x)`). Duplicate variant base names are allowed across
  different enums; duplicate variant names within the same enum are rejected.
- An unqualified variant name `V` resolves as follows:
  1. A local binding named `V` (a `let`, parameter or lambda parameter,
     hygiene-scoped) always means that binding.
  2. A pattern resolves `V` against the scrutinee's enum (§5.13). A
     constructor `V` or `(V args...)` in a position with an expected enum type
     that declares `V` means that enum's variant, ahead of other enums'
     variants, imports and module-level values. The expected-type positions
     are annotated bindings and define results, function arguments, and
     constructor and array-literal element positions; the expected enum
     need not be imported by the current module. If a module-level function,
     value or struct constructor named `V` is also visible unqualified there,
     the reference is ambiguous and must be qualified.
  3. Otherwise `V` is looked up among the enums the current module declares
     or imports with `.*` (§4.4.3). Exactly one of them may declare it: two
     make the name ambiguous (`qualify as A.V or B.V`), and the enums of
     other loaded modules are never searched.
- In a variant payload position of a pattern, a bare binder whose name spells
  a variant of the payload's enum is rejected, because it would match every
  payload. Write `(V)` to match that variant, or choose another binder name.

```lisp test=run name=enum-expected-variant exit=42 stdout=""
(defenum Reply (Ok i64) (Err i64))
(defenum Probe (Err i64) (Ok i64))

(define (reply [x : i64]) : Reply
  (if (> x 0) (Ok x) (Err x)))      ; Reply.Ok and Reply.Err

(define (probe) : Probe (Err 0))    ; Probe.Err

(define (main) : i64
  (match (reply 42)
    [(Ok value) (+ value (match (probe) [(Err n) n] [(Ok n) n]))]
    [(Err _) 0]))
```
- Pattern matching via `match` (§5.13) is exhaustive and type-checked.
- Returning an enum value never allocates. It is an ordinary by-value result,
  transported in registers or written into caller-owned result storage
  (sections 7.2 and 11).
- Module-qualified imported variants use the same dotted member form, for
  example `json.Json.Null` through an alias or `pkg.json.Json.Null` through a
  visible full module path. `Color::Red` is not TypeLisp syntax.

#### 3.5.2 Structs (product types)

```lisp test=check name=struct-declaration
(defstruct Point
  (x i64)
  (y i64))
```

- Layout: fields stored sequentially with natural alignment per field. No tag
  word.
- Constructor syntax: `(Point 10 20)` — a call-like expression.
- Field access uses dotted projection: `p.x` generates a GEP+load at the
  field's byte offset, and chains such as `p.inner.x` nest the same access.
  A parenthesized place may carry the same lexically adjacent suffix, so
  `(array-ref items i).value`, `(tuple-ref pair 0).value`, and
  `(deref boxed).value` compose without an internal accessor form.
  A leading local or global value segment selects projection; an existing
  module-qualified value keeps module-name precedence.
- Field mutation uses `(set! place.x value)`, writes one field in place, and
  returns `unit`.
- The former public `struct-get`, `struct-set`/`struct-set!`, and `array-set!`
  forms are removed. The parser reports the corresponding dotted projection or
  `set!` replacement syntax.
- Tuple and array elements use the same assignment form:
  `(set! (tuple-ref place 0) value)` and
  `(set! (array-ref place index) value)`.
- Dotted numeric segments such as `p.0` are not index sugar; use `tuple-ref`
  or `array-ref`.
- Returning a struct never allocates (same rule as enums): the value is
  transported in registers or written into caller-owned result storage.
- Struct globals use ordinary global storage and support the same dotted
  projections as local and parameter roots.

A struct declares at most 1,048,576 (2^20) fields and an enum at most
1,048,576 variants. Up to that width every field and variant resolves through
its own declaration. A declaration past it is rejected with `E0200` at its
first member beyond the limit, with the message `symbols: struct NAME has more
than 1048576 fields; a struct or enum declares at most 1048576 members` (`enum
NAME has more than 1048576 variants` for an enum), and no member of it gets a
handle. Other compile-time capacities, such as the intern pool, can be reached
before this limit.

#### 3.5.3 Default inline aggregate layout and `(:repr c)` compatibility

Ordinary TypeLisp structs use a stable C-compatible inline field layout by
default. Fields are stored in declaration order. Each field starts at the next
offset aligned to that field's natural alignment, and the total struct size is
rounded up to the maximum field alignment. Empty structs have size 0 and
alignment 1.

```lisp test=ignore name=default-struct-layout-syntax reason=illustrative
(defstruct Stat
  (size i64)
  (mtime i64))
```

The metadata form `(:repr c)` may appear immediately after a struct name and
before the first field:

```lisp test=ignore name=repr-c-struct-compat-syntax reason="compatibility metadata"
(defstruct CompatStat
  (:repr c)
  (size i64)
  (mtime i64))
```

For struct layout, `(:repr c)` is a compatibility/ABI-intent marker and does
not change field offsets, size, or alignment; omitting it does not select a
different layout. Only explicit alignment metadata, described below, changes a
`(:repr c)` layout. Metadata forms must appear before all fields; a metadata
form after a field is rejected. Duplicate `:repr` metadata is rejected.
Unknown metadata keys and unknown representation names are rejected. Cleanup
ownership metadata is specified separately in section 4.7.1 and is not a layout
contract. `packed`, `(:repr packed)`, and equivalent packed-layout spellings
are reserved and rejected.

Both `defstruct` and `defenum` may carry the type-level declaration marker
`(:must-use)` before their first field or variant. It takes no arguments and
may appear only once. It is stored as nominal compile-time metadata: it does
not alter value layout, ABI classification, construction, copying, ownership,
or cleanup. The marker may compose with valid `:lifetimes`, `:repr c` (structs),
and `:cleanup` metadata. Existing restrictions between those forms still apply. The canonical order
for new declarations and emitted source is `:lifetimes`, `:repr`, `:align`,
`:cleanup`, then zero-argument markers (`:must-use`, then `:opaque`; see
section 3.5.4). Existing valid metadata orders remain accepted.

The `typelisp lint` correctness rule `unused-must-use-value` warns by default
when a sequence discards a direct value of a marked type. It reports the
outer expression that produced the discarded value. Returning a value,
passing it to another operation, or binding it counts as use. Bind a value
to an underscore-prefixed name such as `_ignored` to acknowledge a deliberate
discard. A reference or container is eligible according to its own direct
type.

```lisp test=ignore name=must-use-aggregate-metadata reason="declaration metadata only"
(defstruct Receipt
  (:must-use)
  (id i64))

(defenum Operation
  (:must-use)
  (Done Receipt)
  (Failed i64))
```

A `(:repr c)` struct may raise its own alignment, and the alignment of any of
its fields, with a literal `(:align N)` form:

```lisp test=ignore name=repr-c-explicit-alignment-syntax reason="layout metadata example"
(defstruct CanFrame
  (:repr c)
  (can-id u32)
  (len u8)
  (pad u8)
  (res0 u8)
  (len8-dlc u8)
  (data (Array u8 8) (:align 8)))

(defstruct TaskstatsPrefix
  (:repr c)
  (:align 8)
  (kind u8)
  (schedule u8 (:align 8)))
```

`N` is one integer literal, a power of two from 1 through 4096. The
struct-level form appears with the other metadata before the first field, in
any order relative to it, at most once. The field-level form follows the field
type, at most once per field; it is independent of field cleanup metadata,
which `(:repr c)` structs cannot carry. Both forms require `(:repr c)`: an
`(:align N)` on a struct without it (including a `:cleanup` struct), on an
enum, or after the first field is rejected, as are duplicate, malformed,
non-literal, zero, negative, non-power-of-two, and out-of-range values.

Field alignment places that field at the next offset that is a multiple of
`max(natural field alignment, N)` and raises the containing struct's
alignment to at least that value. It does not change the field's size, so the
next field follows the field's ordinary extent. Struct alignment sets the
struct's alignment to `max(natural alignment, N)` and rounds its size up to a
multiple of it. Both propagate: a struct or enum that stores an aligned struct
inline, and a fixed array of aligned elements, take its alignment, and an
array's element stride is the aligned element size. These are the C11
`_Alignas` rules (and the GCC, Clang, and MSVC aligned-attribute rules on both
supported targets), so `size-of`, `align-of`, and `offset-of` report what C
reports for the equivalent declaration.

An explicit alignment never weakens a layout: a field's `N` below its type's
natural alignment, a struct's `N` below the largest effective alignment of its
fields, and a struct-level `N` on a struct whose fields occupy no bytes are
rejected rather than ignored. Storage placement guarantees 8-byte alignment
for every owned instance (stack storage, heap allocations, and global data),
so a declared alignment above 8 is currently rejected with a diagnostic. The
compile-time queries `type-declared-align` and `struct-field-declared-align`
(section 5.17) return the literal declared values; the layout queries of
section 5.18 return the effective layout.

TypeLisp enum layout is a tagged union by default. The tag is an 8-byte
integer at offset 0. Variant payload storage starts at offset 8; payloads are
placed in variant declaration order using the same natural-alignment rule as
struct fields. The enum size and alignment are the maximum aligned storage
needed by any variant. Payload offsets are available to compiler layout logic
through the inline layout query path.

Layout queries use these default inline layouts for ordinary structs and
enums. Target C ABI call/return lowering for by-value aggregate externs is
separate: the backend must still validate the target ABI classes it supports
before lowering an extern call or return. A source layout being stable does
not by itself mean every aggregate shape is accepted in every external ABI
position. The Windows x64 C ABI path accepts default-layout enum aggregates
by classifying a synthetic aggregate view consisting of the 8-byte tag
followed by the max-sized payload union. Tag-only enums are scalar register
aggregates; payload enum arguments larger than 8 bytes are passed by hidden
reference and payload enum returns larger than 8 bytes use sret. The Linux
x86_64 System V C ABI path uses the same synthetic enum view and classifies
it with the shared System V aggregate classifier: register-class enum
arguments/returns use the normal integer/SSE register slots, larger enum
arguments are MEMORY-class stack copies, and larger enum returns use sret.
On both targets an aggregate extern call never allocates: a hidden-reference
argument copy, an sret result buffer, and a register-returned result that is
kept in memory all live in the caller's frame.

Supported targets use an x86_64 data model: fixed-width integer and floating
types use their explicit sizes; `bool` and `char` are one byte; raw pointers
are 8 bytes with 8-byte alignment on both Linux x86_64 System V and Windows
x64. If future targets need different pointer sizes or alignments, layout
queries are target-sensitive compile-time results and tests must either pin
the target or assert the target-specific values.

#### 3.5.4 Opaque aggregates

A `defstruct` or `defenum` may carry the zero-argument marker `(:opaque)`
before its first field or variant. Like `(:must-use)` it takes no arguments,
may appear only once and composes with the other aggregate metadata; it does
not change layout or ABI. It keeps the type's representation inside its
**module family**: the defining module and the modules whose identity is that
module's name followed by `.` (its dotted descendants, such as `db.pool` for a
type defined in `db`), whose source has the same **provider** as the type's.
The provider is where a source file lies, never the module it declares: the
stdlib, for the embedded stdlib, a `--stdlib-root`, the working directory's
`stdlib/` once stdlib resolution has read a module from it, and a prebuilt
stdlib `.tli`; else the package of the nearest `typelisp.pkg` at or above the file
(the root package or the dependency that holds it, loaded from source or from
its prebuilt `.tli`); else no package, which every file outside a package
shares. So a dependency that declares `(module db.extra)` is outside `db`'s
family, and so is a file that declares itself a stdlib module. Code from a
compiler-generated source, such as the inline test harness, has no provider and
is in no family. Files without a `(module ...)` declaration share the entry
module, which is one family.

Outside the family the type's name stays visible but is usable only as the
immediate referent of `Ptr`, `MutPtr`, `&` or `&mut`, including inside
function types. Code there that does any of the following is rejected with
E0221, even inside `unsafe`:

- uses a constructor or nullary variant of the type;
- projects, sets or borrows one of its fields;
- matches one of its variants or struct patterns, owned or borrowed;
- writes the type by value: a parameter, result, `let` annotation, struct field,
  enum payload, global, tuple or array element, or `Box` contents;
- binds a value that holds it by value with `let`, even without an annotation;
- names a value or function whose type holds it by value, such as a function of
  the defining module that returns it;
- yields a value that holds it by value without writing the type: `ptr-read`,
  a `deref` read, or reading a `Box`'s contents. `ptr-write!` writes such a
  value and `ptr-offset` scales by its size, so both are rejected too. A
  dereference that stays a place, as in the reborrow `(& (deref c))`, is not a
  read.

Code a macro expands into a module is checked as that module's code, with the
provider of the source the expansion site lies in.

A `(type T)` operand may name the type itself. Compile-time code there may ask
for its `type-kind`, `type-nominal-name`, `type-nominal-module` and `type-key`,
but `size-of`, `align-of`, `offset-of`, `type-declared-align` and the
`struct-field-*` and `enum-variant-*` queries fail with E0221 on the type, and
on a tuple or array holding it by value, whether the operand is written,
named through an import alias or derived from an allowed type, such as the
`reference-element-type` of `(& a T)`. A macro body runs as code of the module
it expands into, under the same rule. `type-info` reports the type as
`Opaque`.

```lisp test=ignore name=opaque-aggregate reason="cross-module example"
(module db)

(defstruct Connection
  (:opaque)
  (fd i64))

(define (connection-fd [c : (& a Connection)]) : i64
  c.fd)
```

Another module may write `(& a db.Connection)` or `(Ptr db.Connection)` and call
`db.connection-fd`, but not `(db.Connection 3)`, `c.fd`, or a parameter of type
`db.Connection`.

A `defstruct` field may also carry `(:opaque)` after its type. The marker takes
no arguments and may appear once per field, in either order with the field's
alignment or cleanup metadata. Field opacity preserves layout, ABI and the
struct's ordinary by-value semantics.

```lisp test=ignore name=opaque-field reason="cross-module example"
(defstruct Reading
  (value i64)
  (scale i64 (:opaque)))

(define (reading [value : i64]) : Reading
  (Reading value 2))
```

Outside the defining module family, callers can obtain a `Reading` from
`reading`, store it, pass it, return it, move or drop it, and query its size
and alignment. They can read, set, borrow and reflect `value` under the usual
rules. Reading, setting, borrowing or reflecting `scale` produces E0221, even
inside `unsafe`. Field indices retain declaration order. Field count is
available, and indexed field queries, `offset-of` and indexing the field list
from `type-info` check access to the selected field. A private field query in
a `make-array` length produces E0221.

A struct with any opaque field reserves its constructor and all positional
and by-name struct patterns to its defining family. This includes using the
constructor as a function value, matching only public fields, and implicit
construction of elements in zero-initialized arrays. These restrictions also
produce E0221 inside `unsafe`. The same family and provider rules apply to
macro expansions. To expose a by-value enum with a private representation,
wrap the enum in a struct with one opaque field.

#### 3.5.5 Sealed handle types

A struct or enum is a **sealed handle type** when one of its fields or variant
payloads names an `unsafe` cleanup hook (§4.3.1), holds a `Ptr` or `MutPtr` to
an `(:opaque)` aggregate, or embeds a sealed handle type other than through an
`(:owned)` field. Such a value owns a resource that safe code must not mint:
outside the type's module family (§3.5.4), a constructor call, a constructor
or nullary variant named as a value, `make-array` storage holding it by value,
and a `set!`, `&mut` borrow or `replace!` of one of its fields or of storage
nested in one, such as a field of a struct it holds or an array or tuple
element, require an `unsafe` context (E0209). Holding, passing, returning and moving a
value, reading its fields, and its implicit cleanup stay safe. There is no
marker: the rule follows from the declarations, so a module seals a handle by
marking its storage `(:opaque)` or its cleanup hook `unsafe`.

### 3.6 Type aliases

There are no explicit type aliases. Identifiers naming enums or structs are
resolved to their nominal types during type checking.

### 3.7 Abstraction policy: comptime generation, not generics/traits

TypeLisp has no Rust-style source-level generics, traits, interfaces, `impl`
blocks, or generic type constructors such as `Option<T>` and `Result<T,E>`.
There are no trait objects, vtables, or runtime type-erased dispatch.
Generic-looking top-level forms are reserved only to produce a diagnostic
that points users at comptime-generated concrete declarations.

Reusable abstractions are built by compile-time code that inspects type
values — compile-time metadata such as `(type T)` and `(type-key (type T))` —
and emits ordinary concrete `defstruct`, `defenum`, `define`, and related
implementation declarations. Declaration generation is expressed as
declaration-emitting `defmacro` declarations (section 3.7.1): `: Module` for
generated module families bound by `import`, and `: Decls` for declarations
spliced into the current module.

A function with a `[comptime name : T]` parameter is a template rather than a
runtime function: each distinct combination of comptime arguments at its calls
produces one concrete instance, and every call with the same arguments uses
that instance. A template belongs to its module. Same-named templates of two
modules are different templates; a bare call resolves the name in the calling
module; and an instance is declared in its template's module in the template's
place, so its body sees that module's private declarations, whichever module
asked for the instance. An imported template can be called through the default
or explicit module alias, including from a package dependency.

#### 3.7.1 Typed expression macros

Macros are compile-time expression transformers. They are declared with
`defmacro`, checked through a function-type-like `macro` type, and expanded
before ordinary runtime typechecking and lowering. A macro is not a runtime
value and cannot be stored in variables, passed to functions, placed in
fields, or called indirectly.

Macro signatures use ordinary produced types, with `Expr` as an explicit
wildcard capture, `ExprClause` as a general bracket-clause capture, and
`ExprBindingClause` as a let-like binding-clause capture. An ordinary operand
slot states the type that the operand expression must produce at the call
site. For example, a macro with type `(macro (bool bool) bool)` takes two
operand expressions that must each typecheck as `bool` and produces an
expression that must typecheck as `bool`. A fixed slot declared `Expr`
accepts any ordinary operand expression without checking its produced type
before expansion; the macro receives the syntax as an `Expr`, and ordinary
typechecking validates the expanded expression afterward. The macro may call
`(expr-type expr)` to query the captured expression's produced type when
ordinary typechecking can determine it; the query does not evaluate the
runtime expression and reports a macro-time diagnostic for syntax that cannot
be typed in the caller context.
`(type-expr reflected-type)` converts that resolved compile-time type value
back into opaque type-literal `Expr` syntax. This inverse bridge preserves the
resolved type identity and is intended for dense generator worklists; it does
not render or reparse `type-key`.

A fixed slot declared `ExprClause` accepts exactly one bracket-list operand
`[first second]`, where `first` and `second` are ordinary expressions
preserved as syntax. Like a `let` body, the clause body may be several
expressions, `[first expr ...]`; they are captured as one implicit
`(begin expr ...)` second element. The bracket form is valid only in macro
call operands; it is not a general expression, and ordinary calls or
non-bracket macro slots reject it with a source-located diagnostic. Empty
clauses, one-element clauses, and binding-clause syntax with `:` after the
first element are rejected.

A fixed slot declared `ExprBindingClause` accepts exactly one binding-clause
operand, either `[name init]` or `[name : Type init]`. The `name` must be a
source identifier and is preserved as the user-facing binding name. The
optional type annotation and initializer are preserved as syntax; the type
annotation is not resolved before macro expansion. These operands are
distinct from `ExprClause`: `[x : i64 1]` is accepted only for
`ExprBindingClause`, while `ExprClause` remains `[expr expr ...]`.

A fixed slot declared `type` accepts a concrete compile-time type operand. It
may carry the validation-only kind constraint described in section 3.7.1.3,
for example `[T : type (:kind struct enum)]`. This is a constraint on a macro
operand, not a source-level type parameter or generic type variable.

A fixed slot declared `Module` is a by-name module strategy operand. The
operand must be an imported module alias visible at the call site or a
visible dotted module identity; unresolved names and legacy slash-qualified
names are diagnostics at the operand span. The macro body receives the
resolved canonical module identity as a compile-time `String`. `Module`
operands are not runtime values, are not first-class macro values, and cannot
be variadic.

A final slot may be variadic, written `T ...`. For ordinary `T`, the macro
body receives the remaining operands as an `ExprList`; for `Expr ...`, they
are captured without per-operand produced-type checks. For `ExprClause ...`,
every remaining operand must be an `ExprClause` bracket clause and the macro
body receives an `ExprClauseList`. For `ExprBindingClause ...`, every
remaining operand must be a binding clause and the macro body receives an
`ExprBindingClauseList`.

As the one user-defined mixed-shape exception, a non-final
`ExprBindingClause ...` slot consumes the maximal consecutive prefix of
binding-clause operands and may be followed by one or more ordinary operand
slots. A non-bracket operand ends the prefix; a bracket operand in the prefix
must be a valid binding clause and otherwise produces the focused
`ExprBindingClause` diagnostic. Other non-final variadic kinds are rejected
at the macro declaration because their split point would be ambiguous.

The implicit-prelude `for` macro uses the ordinary mixed-shape signature
`[bindings : ExprBindingClause ...] [body : Expr ...]`. It validates a
non-empty binding prefix and body in checked-in stdlib source. There is no
macro-name or declaration-identity exception in parser, expansion, or
typechecking; a renamed copy of the declaration has the same semantics.

Macro bodies can build expression literals with `expr-bool`, `expr-int`,
`expr-string`, and `expr-var`. An `expr-var` name resolves at the macro's use
site; `module-value-expr` names a value of the macro's defining module.
`expr-binary-data` builds an opaque
`(__tl_dyn-array u8)` static payload from a compile-time string, without
materializing array-literal syntax. `expr-struct-get` builds a field access whose
field token is computed during macro CTFE, `expr-tuple-ref` builds a tuple
element access whose index is computed during macro CTFE, and
`expr-struct-set` builds the matching field assignment expression.
`expr-lambda1(name, parameter-type, body)` builds a one-parameter lambda with
an inferred result type from an already assembled body. `parameter-type` is an
opaque reflected type value, and passing the same `syntax-name-fresh` result to
`expr-var` and `expr-lambda1` gives the parameter and computed body projections
one hygienic identity. The ordinary checker still validates the generated body
against the exact reflected type, including nominal and lifetime substitutions.
`expr-borrow` and `expr-mut-borrow` build inferred-lifetime shared and mutable
borrow expressions, `expr-array-ref` builds a checked element projection, and
`expr-replace` builds the dedicated `(replace! place replacement)` expression;
`expr-list-empty` and `expr-list-cons` build ordered argument lists; and
`expr-call` builds an ordinary call from a callee expression and that list.
The list argument of `expr-list-cons` and `expr-call` may also be the operand
list of a variadic macro parameter, such as `body` in
`[bindings : ExprBindingClause ...] [body : Expr ...]`; its operands keep their
order and their use-site context.
`expr-mut-call0`, `expr-mut-call1`, and `expr-mut-call2` are compact
fixed-arity builders that take a callee expression, a place, and zero, one, or two
ordinary captured expressions respectively. They build the same ordinary call
with an inferred `(&mut place)` first argument without requiring a temporary
argument-list value.
`expr-list-fold-if(items, when-true, when-false, continue-on-true)` builds one
right-associated `if` chain from a dense `ExprList`: every item is a condition,
and `continue-on-true` selects whether the accumulated suffix belongs in the
true or false branch. `expr-clause-list-fold-if(items, missing-final,
else-not-final)` performs the corresponding `ExprClauseList` fold: a final
`else` supplies the initial result, a missing final `else` yields
`missing-final`, and a non-final `else` yields `else-not-final`. These are
generic macro sequence operations, not macro-name hooks; user-defined macros
may use them to construct iterative syntax without recursively emitting macro
calls. Each consumed input charges the shared deterministic CTFE fuel budget.
The generated program typechecks the resulting borrow and call normally, so a
mutable-borrow receiver is a caller place, or a temporary that the call
borrows under the call-argument temporary rule of section 3.10, and every
supplied argument is evaluated once in source order.
`pattern-wildcard`, `pattern-binding`, `pattern-variant`,
`pattern-list-empty`, `pattern-list-cons`, `pattern-list-bindings`, `match-arm`,
`match-arm-list-empty`, `match-arm-list-cons`, and `expr-match` build
generated match expressions from computed pattern names and payload bindings.
`pattern-binding-typed` adds captured type syntax to a binding pattern.
`expr-resource-scope`, `expr-let-scope`, `expr-shared-let-scope`, and
`expr-set-var` build scopes and assignments whose binding identity is supplied
at macro time. `expr-shared-let-scope` binds a shared reference to a caller
place without moving it; for an rvalue it first evaluates the expression once
into a hidden owner whose lifetime encloses the shared-reference binding.
`expr-begin-unit`, `expr-not`, and `expr-while` provide the remaining generic
statement-loop composition used by source macros. `syntax-name-fresh` gives
computed text a reusable fresh syntax identity: builders that bind or refer to
that returned value preserve the identity even if caller source uses the same
spelling.
`pattern-list-bindings(prefix, count)` builds a dense ascending list of binding
patterns named `prefix0` through `prefix<count - 1>`; a negative count is a
compile-time diagnostic.
Generated matches are still checked by the ordinary typechecker for variant
resolution, payload arity, arm result types, and exhaustiveness after macro
expansion.

Macro bodies can inspect variadic expression captures with `expr-list-length`
and `expr-list-nth`. `expr-list-type-nth` requires a captured type-literal
operand and resolves it as a type value for reflection. Dense capture lists are
indexed from zero; empty lists therefore have length `0` and reject every list
item access. They can
inspect clause captures with `expr-clause-first`, `expr-clause-second`,
`expr-clause-list-length`, and `expr-clause-list-nth`.
`expr-clause-list->expr-list` converts a clause list back into a list of
bracket-clause operand syntax for explicit splicing into recursive macro
calls. They can inspect binding-clause captures with
`expr-binding-clause-name`, `expr-binding-clause-has-type?`,
`expr-binding-clause-type`, `expr-binding-clause-init`,
`expr-binding-clause-list-length`, and `expr-binding-clause-list-nth`.
`expr-binding-clause-list->expr-list` converts a binding-clause list back
into bracket-clause operand syntax for explicit splicing into macro calls.
`(expr-binding-clause-init-callee clause)` returns the canonical identity of
the module-level function that the clause's initializer calls directly, as a
`String` `module/name`: `"stdlib.iterator/range"` for
`[i (iterator.range 0 n)]`. `module` is the canonical path of the module that
declares the function and `name` its declared name, whichever import alias or
full module path the call is spelled with. The compiler resolves the call head
where the macro is called, as it resolves that call when checking it, and does
not evaluate the initializer. The result is `""` when the initializer is not a
call, or when its head is not a `define`d function of a named module or the
compiler cannot be sure which declaration it names. That covers a local
binding of the head's name, which shadows declarations (a parameter, a `let`
binding, or a local whose field a dotted head names), a call through a function
value, a macro, a struct constructor or enum variant, an extern or dispatch
function, a function of the root program module, a hygiene-renamed name from
another macro's expansion, and a slash-qualified spelling. A non-empty result
therefore names the function the call runs; `""` means unknown.
`(expr-call-args expr)` returns the argument expressions of a call
expression as an `ExprList`, looking through source spans and caller-origin
markers, and an empty list for any other expression.
Cons-list helpers such as `expr-list-head` and `expr-list-tail` are not part
of the public macro ABI.

Macro bodies can inspect module strategy operands with `module-name` and
`module-export-macro?`. `module-hook` validates that the strategy module
exports the named hook macro and builds an `Expr` that calls that hook by its
canonical module identity; a missing hook is diagnosed as
`typecheck: strategy module <module> does not export hook <name>`. This is
by-name hook dispatch for generated code, not a macro value that can be
stored or called indirectly.

`Expr`, `ExprList`, `ExprClause`, `ExprClauseList`, `ExprBindingClause`,
`ExprBindingClauseList`, `Pattern`, `PatternList`, `MatchArm`, and
`MatchArmList` are compile-time-only types. They are valid in macro bodies
and explicit `(comptime ...)` helper code, but they have no runtime
representation. The same rule covers `type` values, declaration metadata, and
generated identity keys: none of them has a runtime representation. The
compiler tracks the checked produced type of each `Expr` internally; there is
no source-level `Expr<T>`. Constrained `type` operands remain concrete
macro-time values and do not introduce generic macro types.

Macro bodies build expression values with quote forms. The reader accepts
both prefix shorthand and the equivalent list-headed forms:

```lisp test=ignore name=macro-quote-surface reason=illustrative
'form        ; (quote form)
`form        ; (quasiquote form)
,expr        ; (unquote expr), valid inside quasiquote
,@expr       ; (unquote-splicing expr), valid in quasiquote list positions
```

`quote` produces an `Expr` for the template without evaluating it.
`quasiquote` produces an `Expr` while evaluating `unquote` operands as
compile-time `Expr` values and inserting their checked AST. `unquote-splicing`
evaluates to an `ExprList` and splices that list into the surrounding
template list. A body expression sequence is a list position even when its
only template form is `,@body`, including `let`, `lambda`, and `match` arms.
An empty splice contributes no expressions; the expanded form must still meet
its ordinary body and result-type requirements. Clause lists and binding-clause
lists do not splice
implicitly; use `expr-clause-list->expr-list` or
`expr-binding-clause-list->expr-list` when a macro needs to splice generated
bracket operands. `unquote` and `unquote-splicing` outside quasiquote are
rejected.

An `unquote` in a quasiquoted type position instead accepts a compile-time
`type` value and substitutes that exact resolved type. This includes lambda
parameter and return annotations as well as generated declaration, binding,
cast, and aggregate type positions. Nominal identity and inferred or named
lifetime arguments are preserved; the type is not rendered and reparsed.
Generated lambdas then undergo the ordinary post-expansion capture,
capability, borrow, and escape checks. Consequently a capture-free renderer
may accept an opaque reflected tuple of heterogeneous shared references, while
a generated reference-capturing closure is accepted only when all uses prove
that it remains inside the borrowed values' lexical scope.

Captured string-literal syntax is inspectable through
`(expr-string? expr)` and `(expr-string-value expr)`. The predicate is false
for expressions that merely produce `String`; the extractor rejects those
non-literals with a macro diagnostic. `(comptime.string-slice text start len)`
provides bounded byte-range parsing over compiler-owned comptime strings.

The source surface is:

```lisp test=ignore name=macro-defmacro-surface reason=illustrative
(defmacro (and2 [lhs : bool] [rhs : bool]) : bool
  (expr-if lhs rhs (expr-bool false)))

(defmacro (all [first : bool] [rest : bool ...]) : bool
  ;; `first` is an Expr; `rest` is an ExprList.
  (fold-bool-and first rest))

(defmacro (pick-first [arms : ExprClause ...]) : i64
  (if (= (expr-clause-list-length arms) 0)
    (expr-int 0)
    (let [arm : ExprClause (expr-clause-list-nth arms 0)]
      `(if ,(expr-clause-first arm)
         ,(expr-clause-second arm)
         ,(expr-int 0)))))
```

The canonical binding types for those declarations are `(macro (bool bool)
bool)`, `(macro (bool bool ...) bool)`, and `(macro (ExprClause ...) i64)`.
The `defmacro` operand list names the macro body's compile-time parameters
and their call-site produced types. Fixed ordinary operands bind as `Expr`,
fixed `ExprClause` operands bind as `ExprClause`, fixed `ExprBindingClause`
operands bind as `ExprBindingClause`, fixed `Module` operands bind as
canonical module identity `String` values, variadic ordinary operands bind as
`ExprList`, variadic `ExprClause` operands bind as `ExprClauseList`, and
variadic `ExprBindingClause` operands bind as `ExprBindingClauseList`. The
macro body must typecheck as `Expr`, and the produced fragment must
post-expand typecheck as the declared result type.

Typed expansion has three checks:

1. The macro call site is checked from the macro signature before expansion.
   Ordinary operand type errors are reported at the operand source span;
   `Expr` operands are wildcard syntax captures and skip the produced-type
   check; `ExprClause` operands must use `[expr expr ...]` syntax;
   `ExprBindingClause` operands must use `[name expr]` or
   `[name : Type expr]` syntax.
2. The macro body is checked as compile-time TypeLisp over the macro-only
   syntax types.
3. The expanded expression is checked again by the ordinary typechecker as a
   safety net; failures are compiler or macro diagnostics with expansion
   spans. Safety context is hygienic across macro expansion: an `(unsafe ...)`
   written inside a macro template authorizes only template-originated syntax,
   never operands spliced from the macro's call site (including across nested
   macro expansions, destructured `comptime.Expr` children, and place
   subexpressions). Every caller-spliced operand is checked in the call site's
   ambient safety context (failing closed to safe if unmatched or behind a
   deferred lambda boundary).

Declaration-emitting macros extend `defmacro` with two module-scope result
categories:

- `: Module` means the macro body produces exactly one `(module ...)`
  declaration. It is called only through import syntax:
  `(import (macro args) as alias)`, `(import (macro args).*)`,
  `(import (macro args).item)`, `(import (macro args).item as alias)`, or
  bare `(import (macro args))`. A generated module has no inherent final
  identity segment, so a bare import binds no module alias: it binds the
  generated module flat under the importer, making its top-level items
  visible unqualified. In this section a *flat* generated import means only
  this bare form, not `.*`. The importer's own module-scope declarations
  (types and values) shadow same-named items of a flat generated import
  instead of colliding with them. `as` binds a qualified module alias;
  `.*` imports every item unqualified; `.item` imports exactly one item
  unqualified and may combine with `as` to rename that item. `.*` cannot
  combine with `as`. The `.*`, `.item` and `.item as alias` tails on a macro
  import are specified but not yet implemented: the parser currently accepts
  only the bare form and `as alias` after the macro call (#11233). The macro
  operand is always the nested call form; a flat
  import such as `(import vector i64)` is not a module macro import. The
  generated module participates in ordinary dot-qualified lookup,
  typechecking, lowering, tests, docs, and diagnostics after expansion.
  When generated module or declaration output itself contains a module-macro
  import, operands whose callee parameter is `: type` may name a captured
  outer `: type` macro operand by its generated template name. Expansion
  substitutes the captured concrete type before resolving that nested import;
  this does not introduce source-level type parameters.
- `: Decls` means the macro body produces a declaration list. A call at
  module scope, for example `(point-vec i64)`, is replaced by those
  declarations at that exact location. One returned declaration is inserted
  directly; multiple returned declarations are treated as if wrapped in an
  implicit `(begin ...)`. No import binding is created. This form is for
  one-off helper declarations; module-shaped reusable families should prefer
  `: Module`. Declaration operands such as a `define` or `defmacro` form arrive
  unexpanded: `comptime.expr-*` inspection sees their source syntax, and macro
  calls inside them are expanded after the result is spliced.

Expression macros are the expression-position form above: the declared result
is the produced expression type that the expansion must satisfy after
splicing, while the macro body itself constructs `Expr` syntax. `: Expr` is
the wildcard expression result for macros that intentionally defer all
produced-type checking to the expanded form. `: Module` and `: Decls` are not
runtime types, cannot appear in value positions, and are valid only as macro
result annotations.

The legacy `comptime-decl` and `comptime-decls` source forms are removed.
Parsers reject either spelling in declaration or expression position with a
migration diagnostic directing callers to a `defmacro` whose result is
`Module` or `Decls`.

Module-scope expansion runs before ordinary typechecking:

1. Parse the module, collect source imports, and resolve/load imported
   modules.
2. Build the macro namespace from local and imported `defmacro` declarations.
3. Expand module-scope macro imports and `: Decls` calls. If expansion emits
   new imports, resolve those imports and repeat this step to a fixed point.
4. Recurse into generated modules, then typecheck the fully expanded module.

The macro must be visible in the ordinary macro namespace: a local macro in
the same module regardless of source order, an imported macro referenced
through its provider qualifier, or a qualified macro name such as
`(stdlib.vector.vector i64)`. Bare macro names resolve only to local
declarations or the implicit core macro prelude. In particular, importing
`stdlib.vector` does not make bare `(vector i64)` call `vector.vector`; callers
must write `(vector.vector i64)` (or use the explicitly bound provider alias).
A macro with `: Module` used
outside `import`, a macro with `: Decls` used in expression position or
import syntax, and an expression macro used at module scope are diagnostics.

Two flat generated module imports that bring in the same name are not an
error at the imports. A value use of that name is ambiguous and rejected;
the diagnostic names both generated module identities and suggests an
explicit alias or qualified access. A name the importer declares itself is
not ambiguous, because the importer's declaration shadows both imports. A
type use of a name both flat imports bring in is currently not rejected:
it silently binds the first import's type instead (#11232).

Generated module identity and deduplication are keyed by the canonical macro
module identity, macro name, and evaluated argument-key strings. Each
argument key is a compile-time `String`: type operands key by resolved type
identity through `type-key`; `Module` operands key by the resolved canonical
strategy module identity, so an alias and the corresponding visible full
module path deduplicate to the same generated module; non-type comptime
arguments use stable compiler-owned keys or explicit generator-defined string
keys. `type-key` strings are opaque inputs to the identity and must not be
parsed by user programs, and direct runtime observation of identity metadata
is rejected. Generated identities always use canonical module identities,
never import aliases or source-relative paths.

Each generated declaration has a stable identity: the generating macro's
canonical module identity and name, the argument keys, and the generated item
name — the nominal type name for a `defstruct` or `defenum`, the value or
function name for a `define`. Repeated generation with the same identity is
idempotent only when the new output is structurally the same declaration
after normalizing spans, doc comments, and non-semantic formatting; the
compiler reuses the existing declaration and does not create a second
namespace item. Repeating the same identity with a different declaration
kind, signature, field/variant shape, aggregate markers such as `:must-use`,
body, or namespace effects is an
incompatible-duplicate diagnostic. Different generated identities that bind
the same visible value/type/constructor/variant name are ordinary duplicate
namespace errors, with the generated keys included in the diagnostic.

For `: Decls` output, the module that owns a generated declaration is also
part of its identity: the calling module, or the module selected by an earlier
`(module ...)` declaration in the same output. The same identity therefore
emits once per owner. Each calling module receives its own copy of the
declarations and imports placed in it, while declarations placed in an
explicit module are emitted there once, whichever caller expands first. The
`(module ...)` declarations are part of every replay, even one that adds no
declaration, so a replayed `(module ...)` still sets the owner of the
declarations that follow it, including those after the call. Within one owner,
repeating an identity with an incompatible payload is still the
incompatible-duplicate diagnostic.

Generated declarations enter the same namespaces as hand-written
declarations: `defstruct` binds the nominal type, struct constructor, and
fields according to the ordinary struct rules; `defenum` binds the nominal
type plus variant constructors and patterns according to the ordinary enum
rules; `define` binds the ordinary value/function namespace item. After
insertion, generated declarations participate in symbol collection,
typechecking, lowering, documentation extraction, tests, and diagnostics like
source declarations. Generated functions and constructors lower to stable
symbols derived from the canonical module identity plus declaration identity;
display names are deterministic and collision-free within the TypeLisp
module/declaration identity model, with no further cross-run ABI promise.
Documentation tools show generated declarations when they are part of the
public API and include generated-origin metadata rather than treating them as
compiler internals.

Diagnostics for generated declarations report the most useful source
locations: the macro call or import site, the generated declaration span when
available, and the generated identity key. Type errors inside generated
declarations point at the generated declaration and include an expansion
stack back to the call site. Duplicate diagnostics show both the existing
generated identity and the conflicting request. When specialization rebuilds
source-authored generated metadata, it uses a concrete generated payload span
when available, otherwise a metadata-argument span, retains the owning source
path, and reports generated declaration and identity context as diagnostic
notes.

Collection modules that expose generated-module surfaces must keep their
identity keys stable and must not rely on compiler-private generator names or
marker payloads. Hashmap support is stdlib-owned: declaration-emitting module
macros provide the public `(hashmap K V)` surface. `String` key maps support
borrowed lookup/contains/remove wrappers; `i64` key maps use scalar keys
directly. Other keys, in `(hashmap K V)` and `(set T)` alike, hash and compare
through the `(hash.hash K)` and `(eq.eq K)` adapters on shared borrows, so a
probe never clones a key to compare it. A nominal key, or a nominal member of
a tuple or fixed-array key, uses its canonical owner's `hash-<kebab-name>` and
`eq-<kebab-name>` hooks (section 7.6, `eq.gen`/`hash.gen` or hand-written) and
is never reflected by the collection; tuples and fixed arrays combine their
elements in order. Supported structural leaves are unit, `bool`, `char`,
fixed-width integers, and `String`, and the complete key must be cloneable. A
key type a collection would have to hold by value outside its module family,
such as an `(:opaque)` type, is rejected (E0221); a sealed handle (section
3.5.5) to one keys a collection through its owner's hooks. Unsupported key
shapes must be rejected by the shared stdlib hash/equality policy instead of
using source-level traits, implicit `Hash`/`Eq` bounds, runtime type IDs, or
address hashing. Generated hashmap-style families may also
expose borrowed-value lookup helpers such as `*-get-value-borrowed`. These
helpers are independent from borrowed-key lookup: the key path controls
whether lookup can inspect a borrowed key without copying it, while
borrowed-value lookup returns a lifetime-parameterized result whose found
branch borrows the map-owned value and is invalidated by map mutation,
removal, resizing, or rehashing. Stdlib Option/Result and collection families
reuse this identity and duplicate policy rather than inventing
family-specific generation paths.

#### 3.7.1.1 Comptime purity for macros and generated declarations

`defmacro` bodies and explicit `(comptime ...)` code are safe compile-time
TypeLisp. The checked comptime path is a deterministic transformer over
compiler-owned syntax and metadata, not a way to perform host I/O or call
target FFI during compilation.

The purity rule is direct and transitive through helpers reachable from the
macro body:

- `(unsafe ...)` blocks, unsafe declarations, raw-pointer operations,
  low-level FFI bridge forms, direct syscalls, process entry state, and host
  CPU queries are rejected.
- `extern` declarations and references are rejected, including helper calls
  that reach an extern.
- The host-facing stdlib module families `io`, `fs`, `process`, and `env` are
  off-limits in comptime paths. This covers both explicit qualified module
  references and imported helper bodies that reach their extern/unsafe
  implementation. `random` helpers are not banned as a module family, but any
  system-seeded or host-facing implementation path is rejected by the same
  extern/unsafe rule.
- Allocation through the active compiler arena is allowed. Pure
  CTFE-supported helpers such as string equality/concatenation, byte-range
  string slicing, string length, `int->string`, layout/reflection queries, and the
  `Expr`/`ExprList`/`ExprClause` constructor and inspector surface are
  available.
- CTFE lexical `let` bindings may be updated with `set!` and used by `while`.
  This is compile-time-local mutation only: assignments store only CTFE values,
  cannot address runtime places, and every loop iteration shares the enclosing
  deterministic fuel budget. A non-terminating loop reports the normal
  compile-time evaluation-limit diagnostic.
- Macro and generator code may call `(comptime-error message)` where
  `message` is a compile-time `String`. It returns `never`, aborts the
  current CTFE expansion/evaluation, reports `message` at the call
  expression, is a pure deterministic CTFE helper, and is rejected if it
  reaches runtime lowering.

Declaration-emitting macro output is different from the macro execution path:
after a pure `: Module` or `: Decls` transformer returns syntax, the expanded
declarations are checked as ordinary runtime declarations. Generated output
may therefore contain explicit `(unsafe ...)` runtime blocks and
`(unsafe decl)` wrappers, and those forms are accepted or rejected by the
same unsafe-context rules used for hand-written declarations.

Scalar CTFE supports finite `f64` literals and finite `f32` values produced
by context or explicit precision casts. The ordinary float `+`, `-`, `*`,
`/`, unary negation, and comparison operators are supported when both
operands have the same CTFE float kind; `f32` arithmetic rounds results
through binary32. Float literal text is parsed deterministically from the
source grammar, folded results are serialized through the compiler-owned
shortest round-tripping formatter, and optimizer folding uses the same
parse/format helpers. CTFE rejects float division by zero deterministically
and rejects any non-finite float literal, cast result, arithmetic result, or
unary result. Optimizer constant folding follows the same finite-only
materialization policy: division by zero and non-finite folded results are
not folded, so runtime behavior stays the generated machine-code behavior for
those expressions. Signed zero is finite and may be parsed, folded, and
emitted normally. Lowered IR/backend float constants carry explicit IEEE-754
bit payloads instead of decimal text: `f64` uses the full 64-bit binary64
payload, while `f32` stores the low 32 binary32 bits in the same payload
field. Assembly/object emission writes those bits directly (`.quad` for
`f64`, `.long`/4-byte object records for `f32`) rather than reparsing decimal
strings. There is no portable source syntax for infinities or NaNs, and CTFE
does not materialize non-finite values.

The rule applies to the comptime path, not to every runtime call of the same
function. A helper that is safe along the macro/comptime call graph may
remain runtime-callable elsewhere; a helper reached from a macro is rejected
if that reachable body depends on unsafe, extern, or banned host facilities.
Diagnostics should point at the offending reference and include the reachable
reference path, for example `macro -> helper -> extern-name`.

Expansion runs after parsing/import loading and before runtime typechecking.
The expander resolves a list head in the macro namespace first; if no macro
is found, the form is left for ordinary value-call checking. A module may not
declare a local value/function and a local macro with the same unqualified
name. Macro expansion is hygienic (section 3.7.2); parser-owned
guard/conditional forms such as `when`, `unless`, and `cond` introduce no
user-visible bindings.

Local `defmacro` declarations are visible throughout their module regardless
of source order, matching functions, values, and types. A macro may therefore
be called before its declaration, and one macro may expand to a call of
another macro declared later in the same module. Declarations produced by
`: Decls` or `: Module` macros participate in the module-wide macro table for
subsequent fixed-point expansion and ordinary typechecking, but a macro
emitted by a declaration-emitting macro is not visible while evaluating the
macro that emits it.

#### 3.7.1.2 Stdlib-owned comptime syntax and reflection types

The public macro/comptime syntax and reflection surface is owned by the
stdlib, not by ad hoc compiler-only handles. The declarations live in the
stdlib comptime module and are ordinary `defenum`/`defstruct` declarations,
but the compiler treats them as **well-known types**: their module identity,
type names, variant names, field names, field order, arity, payload types,
and compile-time-only behavior are pinned by this SPEC and verified when the
stdlib is loaded. The marker is the verified `stdlib.comptime` module/type
contract.

The well-known set is:

- Syntax values: `Expr`, `ExprList`, `ExprClause`, `ExprClauseList`,
  `ExprBindingClause`, `ExprBindingClauseList`, `Pattern`, `PatternList`,
  `MatchArm`, and `MatchArmList`.
- Reflection values: `TypeInfo` plus the associated field, variant, payload,
  parameter, and sequence types needed to represent the section 5.17
  reflection data as ordinary TypeLisp values.

`Expr` is the public source-expression AST used by macros. It mirrors source
expression forms, not checked compiler internals: literals,
variable/reference names, calls, blocks, control-flow expressions, aggregate
constructors, pattern forms where needed by macro operands, quote/quasiquote
forms, and other section 5 source expressions may appear as variants. It must
not expose typed AST nodes, IR values, CFG blocks, liveness data, register
allocation state, backend object records, or any representation that
optimizer/backend work needs freedom to change.

`TypeInfo` is the public, stable reflection value form of section 5.17. It
may represent builtin types, arrays, functions, tuples, structs, enums, Slice
shapes, and the reserved/partial shapes that `type-kind` can classify. It
exposes language metadata such as nominal identity, fields, variants, payloads,
parameters, and opaque `type-key` identity. It must not expose runtime type
objects, method tables, optimizer facts, layout internals beyond the explicit
layout-query surface, or compiler symbol-table handles.

The well-known reflection enum includes `TypeInfo.Slice (Box TypeInfo)`. Its
payload is the recursively reflected element type; it does not turn the
unsized referent into a runtime value or owner.

`ExprList`, `ExprClauseList`, `ExprBindingClauseList`, `PatternList`,
`MatchArmList`, and reflection sequences are dense, length-indexed sequence
wrappers over arrays (or an equivalent compiler-verified dense
representation). Their public API is length/index/iteration-oriented;
`pattern-list-bindings` provides dense computed binding construction.
Recursive cons cells are not part of the public contract, and cons-list
bridge names are not part of the public macro ABI.

Syntax and reflection values follow ordinary ownership: like their
declarations, `Expr`, `ExprList` and the other well-known types are
move-only (an `Expr` holds strings and boxed nodes). Using one twice
requires building it again. A by-value `match` on a syntax value moves only
the parts its arm binds, so a fallback arm can still return the whole value.
A `(Box Expr)` payload such as `Expr.If`'s condition binds as the `Expr`
itself, since macro CTFE boxes nodes transparently.

The public enum variant policy follows the dotted qualified variant
direction: stdlib declarations use short variant names such as `Var`, `Call`,
`Struct`, or `Enum`, and source code refers to them through enum-qualified
names such as `Expr.Var` and `TypeInfo.Struct`.

Spans, lexical context, expansion scopes, and provenance are compiler
metadata attached to syntax values, not ordinary public fields on every
`Expr` variant. Conceptually this is a side table keyed by compiler-owned
node identity. The compiler must preserve that metadata through stdlib-typed
manipulation:

- `quote` and `quasiquote` allocate fresh syntax values whose provenance
  points at the template source span and macro definition context.
- `unquote` and `unquote-splicing` insert existing syntax values with their
  existing provenance and lexical context.
- Public constructors allocate fresh syntax values and attach the constructor
  call span as fallback provenance unless a dedicated provenance-preserving
  helper is used.
- Transformations that rebuild syntax from an existing node should preserve
  the original node's user-facing provenance when that is the least
  surprising diagnostic source.

Debug or diagnostics helpers may expose rendered spans or printable
expression forms, but source code cannot forge lexical contexts, expansion
scopes, or raw node identities. Any operation that feeds an `Expr` back into
the expander must carry valid compiler provenance. This rule composes with
the hygiene rules in section 3.7.2: quote/quasiquote template identifiers
carry the macro definition context, and unquoted caller syntax keeps its
use-site context.

The verification rule is fail-closed. A `--stdlib-root` tree or embedded
stdlib whose well-known declarations do not match the pinned contract is
rejected before macro expansion or generated declaration evaluation. The
diagnostic should name the module/type and the first mismatch, for example:

```text
typecheck: stdlib well-known type mismatch for stdlib.comptime.Expr: expected variant Call at index 4
```

Targeted diagnostics cover at least these cases:

- Missing or renamed `Expr` / `TypeInfo` variants.
- Variant payload arity or type mismatch.
- `ExprList` or reflection sequence declarations that expose a cons-list
  shape instead of the dense sequence contract.
- Runtime-usable declarations for comptime-only types.
- A stale stdlib root whose well-known declaration contract does not match
  the compiler.

The compiler may use the verified stdlib declarations as its real macro-time
representation. CTFE interpretation and compiled comptime execution must
observe the same source-level types and produce byte-identical expanded
declarations for the same inputs. A mismatch is a compiler bug or
stdlib-version diagnostic, not a silent fallback to a separate internal
`Expr` ABI.

#### 3.7.1.3 Constraints on macro `type` operands

A fixed `defmacro` operand whose declared type is exactly `type` may carry one
optional kind constraint after its type annotation:

```lisp test=ignore name=macro-type-kind-constraint-surface reason=illustrative-signature-fragment
[T : type (:kind i64 i32 string)]
```

The names following `:kind` are unquoted grammar names corresponding
one-to-one with the stable strings returned by `type-kind` in section 5.17.
The list must be non-empty and contain no duplicate names. A concrete type
satisfies the constraint when its `type-kind` result is one of the listed
names. Shape names such as `array`, `tuple`, `struct`, `enum`, and `slice` use
the same namespace as scalar names; reserved/partial names such as `ptr`, `ref`,
`type-var` may be named explicitly but gain no reflection operations beyond
those specified in section 5.17.

A top-level `(Slice T)` is also a valid compile-time `type` operand and can
satisfy `(:kind slice)`. This compile-time shape does not relax the runtime
bare-Slice by-value rejection in section 3.2.

This initial vocabulary is intentionally shallow. `(:kind struct enum)` says
only that the top-level concrete type is a struct or enum. It does not prove
that every nested field is cloneable, equatable, serializable, or otherwise
supports an operation. There are no built-in `cloneable`, `equatable`, or
`serializable` constraint names, no user-declared constraint/implementation
registry, and no implicit hook lookup. A macro that needs a recursive
property must still inspect the concrete type graph during CTFE and issue a
targeted error for an unsupported nested type. A `Module` strategy operand
may still be checked explicitly with `module-export-macro?` / `module-hook` as
described above; that is separate from the `type` operand's `:kind` filter.

The constraint is legal on a fixed `type` operand of an expression, `: Decls`,
or `: Module` macro. It is not legal on a variadic operand, on `Expr`,
`ExprClause`, `Module`, or ordinary produced-type operands, or on parameters
of `define`, `lambda`, `defstruct`, or `defenum`. Only one `(:kind ...)` form
may appear on an operand. An unconstrained `[T : type]` retains its current
meaning and accepts every concrete type value. These rules keep the surface
macro-only: the operand name cannot appear as an abstract runtime type, and
generated declarations use it only after substitution with the concrete type
argument.

Constraint processing has two distinct times:

1. When a macro declaration is collected, the compiler validates placement,
   arity, and every kind name. An empty list, duplicate or unknown kind,
   additional constraint form, or constraint on an unsupported operand is a
   macro-definition diagnostic at the constraint span. Unsupported future
   spellings must be rejected rather than ignored.
2. At every macro call or generated-module import, the compiler first resolves
   each `type` operand to its concrete type, then validates its `:kind`
   constraint before the transformer body executes, before any nested
   generator CTFE can observe the operand, and before a cached generated
   module is reused. A passing operand is bound as the same concrete
   compile-time `type` value as an unconstrained operand. A failing operand
   does not run the transformer and does not create or reuse generated output.

The normal post-expansion typecheck remains mandatory. Kind constraints move
unsupported top-level shapes to the operand site; they do not by themselves
prove a generated body correct for all nested concrete types. They are also
the fact vocabulary used by the definition-time abstract macro-body checker.
For each constrained `type` operand, the checker validates executable
reflection uses once over the declared kind set. A `type-kind` equality branch
refines that set for its then/else bodies, and direct `let` aliases preserve
the operand's facts; shape-specific reflection is accepted only when every
remaining kind supports it. The checker does not infer unrelated capabilities.
Concrete transformer CTFE and the normal post-expansion typecheck remain the
safeguards for fixed-array lengths, reflection indexes, nested-type
properties, cleanup ownership, and final substitutions. Unconstrained `type`
operands retain the existing concrete-only behavior.

A failed satisfaction diagnostic must point at the concrete type operand and
name the canonical macro, parameter, rendered concrete type, and allowed kind
set. `type-key` may be included as supplementary identity information but is
opaque and must not be the only rendering of the type. For example:

```text
typecheck: macro app.scalar-eq type operand T rejects (Array i64 4): expected one of :kind i64, i32, bool
```

Definition diagnostics must similarly name the macro and operand, for example
`typecheck: macro app.bad type operand T has unknown constraint kind record`.
Nested generated-module imports use the nested call's operand span and macro
name, so an outer generator failure does not obscure which constraint failed.

An equality-like expression macro can state its finite scalar surface without
claiming a general equality trait:

```lisp test=ignore name=macro-type-kind-constraint-equality reason=illustrative-call-site-contract
(defmacro (scalar-eq
  [T : type (:kind i64 i32 i16 i8 u64 u32 u16 u8 f64 f32 bool char)]
  [left : Expr]
  [right : Expr]) : bool
  `(= ,left ,right))

;; Accepted: T resolves to i64 before transformer CTFE.
(scalar-eq i64 left right)

;; Rejected at `(Array i64 4)`, before scalar-eq executes.
(scalar-eq (Array i64 4) left right)
```

A generated serializer family can restrict its first slice to reflected
aggregate shapes while keeping format behavior in an explicit strategy
module:

```lisp test=ignore name=macro-type-kind-constraint-generated-module reason=illustrative-strategy-module-contract
(defmacro (record-codec
  [format : Module]
  [T : type (:kind struct enum)]) : Module
  (let
    [name : Expr
      (expr-var
        (string-append
          (string-append
            (string-append "generated.codec." (module-name format))
            ".")
          (type-key T)))]
    `(begin
      (module ,name)
      (define reflected-kind : String ,(expr-string (type-kind T))))))

(import stdlib.json as json)
(import (record-codec json Person) as person-json)
```

For `: Module` identity and deduplication, a constraint is signature
validation only and does not add an argument-key component. A successful call
continues to key by canonical macro identity plus the concrete `type-key` and
other evaluated argument keys described above. Reordering or narrowing the
allowed `:kind` list therefore changes which calls are accepted, not the
identity of output for a still-valid concrete argument. A rejected call has
no generated identity. The existing structural same-identity check continues
to diagnose a generator that emits different declarations for the same key.

#### 3.7.2 Hygienic expression macros

Macro expansion is fully hygienic, not gensym-only renaming. Gensym is enough
to keep a macro's temporary binder from capturing a caller identifier, but it
does not make free identifiers in a macro template resolve in the macro's
definition environment. TypeLisp guarantees both properties, so macros may
safely introduce bindings.

The compiler represents macro-time syntax internally as scoped syntax
objects: an AST node plus source span and lexical context. The source-level
type remains the single `Expr` / `ExprList` surface; scope sets, definition
contexts, and expansion marks are compiler metadata, not source-level type
parameters.

Rules:

- Each identifier has a printed name and a scope set. Name resolution uses
  the scoped identifier, not only the printed name.
- A macro declaration stores the lexical definition context in its macro
  metadata. For macros imported across modules, the serialized/imported macro
  metadata must carry enough definition-context information for template free
  identifiers to keep resolving as they did at the macro definition site.
- Identifiers that come from a quoted or quasiquoted macro template carry the
  macro definition context.
- Each macro expansion adds a fresh expansion scope to identifiers introduced
  by the template. Binding forms introduced by the template apply that fresh
  scope to their own introduced references, so generated locals can refer to
  each other without colliding with same-name caller locals.
- Syntax supplied by the caller through `unquote` or `unquote-splicing`
  preserves its use-site context. A caller expression inserted under a
  macro-introduced binder therefore still resolves to the caller binding it
  originally named, unless the caller explicitly supplied syntax that refers
  to the macro-introduced identifier through an intentional escape API.
- Nested and recursive macro expansion compose by retaining all existing
  scopes and adding a new expansion scope for each expansion step.

`quote` and `quasiquote` both produce scoped template syntax. `unquote`
evaluates to an `Expr` and inserts that expression with its existing scope
set. `unquote-splicing` evaluates to an `ExprList` and inserts every element
with its existing scope set. `unquote` and `unquote-splicing` outside
quasiquote remain syntax errors. Converting an `Expr` to printable/debug text
may drop scope details, but any operation that feeds syntax back into the
expander must keep or explicitly reconstruct lexical context.

Worked example: a macro-introduced temporary binding must not capture a
same-name user variable inside an unquoted body.

```lisp test=ignore name=macro-hygiene-temp-binder reason=illustrative
(defmacro (with-temp-plus [value : i64] [body : i64]) : i64
  `(let [tmp : i64 ,value]
     (+ tmp ,body)))

(define (main) : i64
  (let [tmp : i64 40]
    (with-temp-plus 1 (+ tmp 1))))
```

The result is `42`: the `tmp` in the macro template's `(+ tmp ...)` resolves
to the macro-introduced binder, while the `tmp` inside the unquoted caller
body keeps the caller scope and resolves to the outer `let`.

Worked example: a free identifier in a macro template resolves in the macro
definition environment even when the use site shadows the same printed name.

```lisp test=ignore name=macro-hygiene-definition-context reason=illustrative
(define (macro-helper [x : bool]) : bool
  (not x))

(defmacro (unless2 [condition : bool] [body : unit]) : unit
  `(if (macro-helper ,condition)
     ,body
     unit))

(define (main) : unit
  (let [macro-helper : bool true]
    (unless2 false (io.print-format "{}" "ok"))))
```

The `macro-helper` referenced by the template is the top-level function
visible where `unless2` was defined. The caller's local boolean named
`macro-helper` does not capture that reference.

Diagnostics should report source spans from the most useful user-facing
syntax: call-site spans for invalid operands and unquoted caller syntax,
template spans for invalid macro-produced forms, and an expansion stack when
an error crosses a macro boundary. Diagnostics should not expose generated
internal names except in deliberate debug output.

### 3.8 Type conversions (casts)

```lisp test=ignore name=cast-placeholder reason=placeholder
(cast expr : target_type)
```

- Narrowing keeps the low N bits, where N is the target width. The resulting
  bits are interpreted using the target type's signedness.
- Widening sign-extends signed integer sources and zero-extends unsigned
  integer sources.
- `char` → integer: zero-extends the byte value.
- Integer → `char`: truncates to the low byte.
- `f64` ↔ `f32`: precision conversions (`f64` → `f32` rounds to binary32,
  `f32` → `f64` widens exactly).
- Integer/`char` → float: produces the nearest representable float. Integer
  sources are interpreted using their source signedness; `char` zero-extends.
- Float → integer/`char`: truncates toward zero, then keeps the low N bits of
  the target width. The runtime result of converting a float outside the target
  range is unspecified but defined (it does not trap or invoke UB).
- Casts are defined across the full scalar numeric matrix (integers, `char`,
  `f32`, `f64`); casts touching non-numeric types are statically rejected.
- No implicit conversions.

### 3.9 Region-tagged types

A value allocated inside a `(with-arena r ...)` scope carries a **region tag**
in its type, written `(in r T)` where `r` is the region name and `T` is the
underlying type. Region tags are a compile-time-only
annotation; they do not change ABI representation, runtime size, or data
layout. The tag exists solely to enable static escape checking.

`(with-arena r ...)` creates the scoped arena, produces `(in r T)` region tags
for allocations inside the body, shadows the calling thread's default arena, and
lowers to `tl_region_mark` / `tl_region_reset` around the body. The region name
cannot be `program`, the reserved lifetime that outlives every region (section
3.10). More generally, it cannot reuse any lifetime or owner name visible at the
form: an arena named like a caller lifetime, a lexical owner or an enclosing
region is rejected at entry and must be renamed (§5.16).

**Region-taggable types** are the heap-allocated aggregate kinds whose storage
can be created inside a region scope:
- `String`
- `ByteBuf` - owned mutable byte buffers
- `(Box T)` - arena-owned boxed storage
- `(__tl_dyn-array T)` - private runtime-sized dynamic buffer storage
- Enum and struct values returned from functions inside the region, unless
  their type has only scalar leaves (see below)
- Tuple values, except a call result whose type has only scalar leaves (see
  below)
- Fixed-size arrays whose element type is region-taggable: the array holds its
  elements inline, so it carries their allocations; a call result whose type
  has only scalar leaves is the exception below
- Function values: a capturing closure's environment is allocated in the active
  region, so a lambda that captures, a function value read out of a tagged
  aggregate, and a function-typed call result inside the region carry its tag

Scalars (`i64`, `bool`, `char`, `f64`, etc.) and fixed-size arrays of scalars
are **not** region-tagged by allocation, because they do not allocate through
`tl_alloc`: a `with-arena` body never tags a scalar, and a scalar field or
element read out of a tagged aggregate is plain. `(in r T)` may still be
written for such a type, in a signature or on a binding, and then means what it
means for any other `T`. A plain scalar name or non-literal expression converts
to `(in r T)` where that type is expected; an integer literal at a call argument
is currently rejected (#8806).

Nor does a struct or enum constructor, or a call result, inside the region tag
a Copy value whose type holds no reference, pointer, function value or owned
value, at any size (#10788). Such a value has only scalar leaves and its storage
is in the caller's frame, so it allocates nothing in the region: it carries the
regions of its operands (constructor fields or call arguments) and any region
its declared type names, but not the active region by allocation.

A region-tagged type `(in r T)` is a **subtype** of the plain type `T` for
operations that do not escape the region: field access, `array-ref`, array
element place assignment, `match` arms, arithmetic and comparison,
`io.print-format`, and function calls whose parameter accepts the tagged value,
which is a borrow parameter or an `(in q T)` parameter tied to `r` under the
confinement rule below. A comparison yields a plain `bool`; arithmetic on a
tagged operand yields `(in r T)`. It is **not** a subtype where the value would
leave the region's scope: as the result of the `with-arena` form, stored into an
outer `let` or global, captured by an escaping closure, or returned from an
enclosing function.

An expression whose static type is `(in r T)` escapes at a return of plain type,
a by-value parameter of plain type (by default: section 5.16 admits a non-Copy
value of only the active region that holds no function value or pointer), a
store into a
plain place, a constructor field, a tuple or array element (other than one of an
aggregate built inside the active region, whose own escape is then checked), and
a closure capture, whether or not `T` is Copy. Copying a value whose type holds
a reference, pointer, function value or owned value does not remove the tag:
section 4.7.2 fixes only its copy or move class. `(cast e : T)` yields its
target type and applies to numeric scalars only (section 5.12).

A whole `(deref p)` or element read (`array-ref`) of a Copy type that holds no
reference, pointer, function value or owned value carries no region tag, even
when `p` or the container is region-tagged out of an arena, just as a scalar
field or element read out of a tagged aggregate is plain (#8585). Such a type
has only scalar leaves, so the copy allocates nothing in the region and keeps
no pointer into it.

**Arena provenance is never dropped** except by the whole reads of plain Copy
types above: a value whose type holds a reference, pointer, function value or
owned value keeps it through every read. A value derived from an arena region
keeps a type naming it. An `if` or `match`, the elements of an array literal,
the fields of a constructor, and an expected or annotated type all join: the
result has the shape of the expected type (or of the other inputs) and every
arena region of its inputs, scalars included. `(clone.deep x)` inside an arena is
allocated there and carries the active region, not `x`'s. Only the explicit
clone-out forms, `with-escape` and `with-scratch`, drop the source's place: the
clone-out result is a fresh allocation in the arena active around the form, so
it names that region, and none when no scoped arena is active. A reference's
lifetime on a view (see below) is not arena provenance: the borrow it records is
checked as a loan, and a Copy value read through it may be joined at its plain
type.

A value from an arena that an explicit end can reclaim (an `arena.make` owner's
brand or phase) may be stored only into storage whose type names that arena:
outliving the target lexically is not enough, since a safe destroy, rewind or
`:invalidate` call can end the arena first. Such a store is rejected with
`E0205` even when the program never ends the arena early.

**Implementation note (non-normative).** The current checker can give a plain
type to a *scalar* of type `(in r T)` when it is an operand of `+` or `-` whose
left operand is plain. This is a checker gap that programs must not rely on.
Tracked in #9768.

**Implementation note (non-normative).** Inside `with-arena`, `io.print-format`
is rejected for every operand (#8475). Outside one, field access, `tuple-ref`
or `array-ref` applied directly to a call returning `(in r T)` is rejected
(#9767). Binding the call's result to a name first is accepted outside an arena.

**Views read through a reference.** Reading a region-taggable field through a
reference, such as `r.items` for `r : (& r S)`, produces a value tagged with the
reference's lifetime. A Copy value is an ordinary copy. A function value read
through a reference is never a view: it carries the referent's arena tags, and
the reference's lifetime only when that lifetime is an arena region (a borrow of
an arena value has the arena as its lifetime). A move-only field value
is a *view*: it shares the referent's storage, so it may be read, matched, lent
with `(& ...)`, passed where the region rules admit it, and kept in a binding
under the field/name rule below. An `array-ref` or `tuple-ref` element read
through a `&` or `&mut` reference does not have this kept-view binding exception:
a by-value binding of a non-Copy element is a move out of the reference and is
rejected with `E0208`, with or without a plain type annotation (sections 3.10
and 4.7).

A view cannot become an owned value of its plain type: using it where ownership
of `T` is required, such as a function result of plain type `T`, an argument or
constructor field of plain type `T`, a store into an owned slot, an element of
an owned array, or an `if` or `match` result of plain type `T`, would move the
non-Copy value out of borrowed storage and is rejected with `E0208` under
section 3.10's move-out rule. A `let` initialized by a direct field-read chain
rooted at a name, or by a name already bound to a view, keeps that view when its
annotation names the view's plain type and all of the view's lifetimes are
visible at the binding. The annotation checks the underlying type; it does not
confer ownership, remove the region tag or loan origin, or change the view's
shared or mutable access permissions. The corresponding unannotated field/name
binding also keeps the view. If the view's lifetimes are not visible at an
annotated binding, the binding requires the owned value and the initializer is
rejected with `E0208`. This kept-view binding rule does not extend to arbitrary
initializer expressions: an `if` or `match` producing plain `T` still consumes
its selected value, including when both alternatives name views. A subsequent
ownership-consuming use of a bound view is rejected at that use; writes and
mutable lends follow the shared-view and mutable-view rules below. To obtain
an owned copy, bind an explicit `(clone.deep ...)` or call an explicit clone
helper; a field/name view binding may instead name its visible region explicitly
as `(in r T)`.

A view keeps the references it was read through. Read
through `&mut` references only, it is a *mutable view*: writing its elements
or fields, `replace!` of its parts and lending it with `(&mut ...)` write the
referent itself, and a view read through it, a copy of it, or a binding of a
`match` on it (a view of the matched part) is mutable too.
A mutable view that is written holds its path exclusively while it is used, as
a `&mut` reborrow does: using the owner, or another view of the same storage,
before the view's last use is rejected ("cannot ... borrowed place"). A view
that is never written stays a shared borrow. Read through any `&`, a view is
shared: writing its elements or fields, or lending it with `(&mut ...)`, writes
through the shared reference and is rejected ("cannot mutably borrow ...
behind a shared reference", or "mutable borrow through a shared reference"
when the write reaches a `&mut` through that `&`). The non-escaping subtype
rule above concerns
arena regions; it does not make a view writable or owned.

**Confinement rule:** A region-tagged value may cross a function boundary only
when the signature explicitly preserves its input-tied lifetime. For example,
a function that accepts `(arena.Arena r)` may return `(in r String)`, and a
constructor for `(State r)` may accept `(in r T)`. Calls substitute `r` in
region wrappers exactly as they do in references and nominal lifetime
arguments. Untied region-tagged arguments and returns remain escape errors;
distinct first-class arena brands cannot be mixed.

Lending arena data to a helper through a borrow parameter does not escape:

```lisp test=check name=region-borrowed-helper
(defstruct Line
  (value i64))

(define (line-value [line : (& Line)]) : i64
  line.value)

(define (main) : i64
  (with-arena
    scratch
    (let
      [line : (Box Line) (box (Line 40))]
      (+ (line-value (& (deref line))) 2))))
```

A callee allocates in its caller's active arena, so a call inside a scoped
arena whose callee may store an allocation into a global or into outer storage
is rejected too (section 5.16, "Callee stores under a scoped arena").

Storing arena data into a longer-lived binding does, and is rejected with
`E0205` (`tests/safety/region_helper_store_reject.tl`):

```lisp test=ignore name=region-store-rejected reason="rejected with E0205; pinned for both targets by the safety corpus"
(import stdlib.string)

(define (keep) : i64
  (let
    [kept : String (string.int->string 1)]
    (begin
      (with-arena scratch (set! kept (string.int->string 2)))
      (string.string-length (& kept)))))
```

### 3.10 Reference types and borrow expressions

Reference types are lifetime-bearing:

```lisp test=ignore name=reference-type-syntax reason=syntax-only
(& arena T)
(&mut arena T)
```

- `(& arena T)` is an immutable reference type to `T` tied to lifetime/arena
  name `arena`.
- `(&mut arena T)` is a mutable reference type to `T` tied to lifetime/arena
  name `arena`.
- The lifetime name is a bare identifier and matches the
  `(with-arena arena ...)` binder shape.
- Immutable references are copyable pointer/provenance values. Copying an
  immutable reference aliases the same immutable referent and does not move or
  copy the referent.
- Mutable references are exclusive, non-copying handles to the same referent.
  A mutable borrow of a place rooted at a global that another module declares
  is rejected; shared borrows of it remain valid (§4.4.2).
- A `&mut` borrow reaches its referent only through owned storage and mutable
  references. `(&mut r)`, or a field, tuple element or array element borrowed
  through a shared reference `r` or through a shared reference stored in a
  field, is rejected (E0207), in a call argument as in a `let`. Storage behind
  a `Box` or a private buffer counts as owned through it: such a borrow reached
  through a shared reference is rejected too. A `&mut` reached through a shared
  reference grants only shared access, so `(&mut (deref (deref r)))` with
  `r : (& (&mut T))` is rejected the same way, and so is a `replace!` of such a
  place (section 5.10.1).
  The checker enforces many immutable borrows or one mutable borrow for
  tracked local, parameter, and global place paths. Tracked aggregate-place
  paths conflict only when they are the same path or one is an ancestor of the
  other, so mutable borrows of disjoint sibling fields may coexist while
  overlapping whole-field, same-field, and field-element borrows are rejected.
  The same exclusivity rules apply to direct mutation of a borrowed global.
  A call that may read a global (directly or through its callees) conflicts
  with a live `&mut` of that global or any part of it; only deriving a raw
  pointer from the global (`ptr-addr-of`, array data) inside `unsafe` is
  exempt.
  Borrows end at their last use under the non-lexical lifetime rule below.
- Array operations accept reference receivers: `array-ref` reads through an
  immutable or mutable array reference, and `(set! (array-ref place index)
  value)` writes through an owned fixed array or a mutable array reference. Private
  `__tl_array-push!` mutates private dynamic buffers. Borrowed `str` source
  semantics are specified in section 3.11.
- A value read through a reference does not own the referent. A Copy value may
  be copied. An ownership-consuming use of a non-Copy value read through either
  a shared or mutable reference is a move out of the reference and is rejected
  as a move violation (`E0208`). Keeping a field/name view in a binding as
  specified in section 3.9 is not such a move. Binding a non-Copy result of
  `deref` on a reference, `array-ref` on an array reference, or `tuple-ref` on a
  tuple reference by value remains a move; pass, bind or return a borrow
  `(& ...)` of the value instead, or an owned clone.

In function signatures, the ordinary spelling elides the lifetime name:

```lisp test=ignore name=reference-signature-elision-syntax reason="signature-only syntax example"
(& T)
(&mut T)
```

These are type forms, not borrow expressions. Expression position continues to
use `(& place)` / `(&mut place)`, so the enclosing grammar context
unambiguously selects the meaning.

Borrow expressions:

```lisp test=ignore name=borrow-expression-syntax reason=syntax-only
(& place)
(& arena place)
(&mut place)
(&mut arena place)
```

- `(& place)` creates an immutable reference and lets the checker infer the
  lifetime/arena name.
- `(& arena place)` creates the same reference but requires the inferred
  lifetime/arena name to be `arena`; otherwise the checker reports a type error.
- `(&mut place)` and `(&mut arena place)` create mutable references with the
  same lifetime inference and explicit-lifetime check.
- Mutable borrows of scalar, register-resident by-value locals are accepted
  only as immediate call arguments. The compiler materializes a temporary and
  writes it back after the call. Binding or storing such a mutable reference is
  rejected.
- Immediate mutable call-argument borrows of fields rooted in register-resident
  struct locals likewise write back after the call. Each writeback updates only
  the borrowed field, preserving disjoint sibling updates from other arguments
  and their evaluation.
- A call is rejected with `typecheck: mutable borrow of by-value place cannot
  outlive the call` when it passes a mutable borrow of a register-resident
  by-value local, or of a part of one, to a `&mut` parameter whose lifetime,
  elided or explicit, appears in the call's result type or in the referent of
  another `&mut` parameter, as for borrowed temporaries (section 3.10): the
  callee could then keep the borrow past the writeback. The check reads the
  signature, not the callee's body.
- Borrow expressions are the explicit spelling. At call sites, a parameter of
  type `(& lifetime T)` may also auto-borrow an argument place under the same
  immutable borrow rules below. There is no general implicit conversion from
  `T` to `(& lifetime T)` outside typed calls, and mutable references always
  require explicit `(&mut ...)`.
- The referent type is the place's value type, except that borrowing a `String`
  place produces `(& lifetime str)`. When the place type is an arena-tagged
  wrapper `(in arena T)`, the reference type is `(& arena T)`, not
  `(& arena (in arena T))`; for `(in arena String)`, the reference type is
  `(& arena str)`.

**Fixed-array Slice unsizing at typed calls.** At an exact typed TypeLisp call
boundary, an explicit fixed-array borrow may unsize to a Slice formal while
preserving mutability: `(& array)` can satisfy `(& lifetime (Slice T))`, and
`(&mut array)` can satisfy `(&mut lifetime (Slice T))`. The conversion is only
for a fixed-array borrow at that boundary; there is no bare-array auto-borrow,
and no cross-mutability strengthening or weakening. The element type must match
the formal's `T` exactly, except that through a shared borrow it may shorten
the lifetimes it stores, as the variance rules in section 3.10.3 allow for a
shared Slice: an `(Array (Item text) N)` borrow satisfies
`(& source (Slice (Item source)))` with `source` the shorter borrow. Through a
mutable borrow the element type is exact, because the referent of `&mut` is
invariant. The array's elements may store shared references, directly or in
lifetime-parameterized records, tuples and nested arrays; the borrow keeps the
array owner and every stored lifetime, so neither the view nor a reference read
through it outlives its owner. An array whose elements store mutable references
cannot be borrowed as a whole.

**Checked Slice subviews.** `slice-view source start len` and
`slice-mut-view source start len` accept a fixed array, a private dynamic
buffer, a suitable reference to either, or an existing borrowed Slice view.
The source, `start`, and `len` expressions are evaluated exactly once from
left to right. The result is a no-copy borrowed Slice view whose lifetime and
provenance remain tied to the originating owner; nested child views therefore
keep the originating borrow live. Shared views remain shared, mutable views
remain exclusive and non-copying, and the ordinary non-lexical last-use release
rules apply. `start` and `len` must be non-negative, `start` must not exceed the
source length, and `len` must fit in the remaining range without signed
overflow; invalid ranges call `tl_oob_abort`. Zero-length views and views of
zero-sized elements are valid, and zero-sized elements have a zero data stride.

**Range-disjoint Slice splitting.** `slice-split-at view mid` accepts a shared
or mutable borrowed `Slice` and returns a two-element tuple of shared Slice
references for `[0, mid)` and `[mid, length)`. `slice-split-at-mut view mid`
requires a mutable borrowed `Slice` and returns the corresponding two mutable
references. Both results retain the input lifetime and originating owner.
`view` and `mid` evaluate exactly once from left to right. `mid` must be
non-negative and at most the input length; zero and the input length are valid,
and an invalid midpoint calls `tl_oob_abort` before pointer arithmetic. The
operation copies no elements and performs no heap or arena allocation; a
zero-sized element type retains the original data pointer for both halves.

Mutable splitting is a compiler-trusted range proof. Its two results are
distinct sibling borrow paths, so both may remain live and be mutated
concurrently. They remain descendants of the input provenance: the input view,
originating array or vector, and operations that may replace its storage remain
blocked while either half is live. Splitting one half again creates another
pair of siblings below that half and composes with the untouched sibling.
Ordinary `slice-mut-view` calls do not manufacture this proof; independently
computed mutable subviews of one source still conflict even when their runtime
ranges appear disjoint. Source declarations or macros that shadow the public
spellings are ordinary calls and cannot create split provenance.

**Borrowable places.** The checker accepts borrows of places whose
owner/provenance is statically known:

- Local bindings and function parameters.
- Global variables, including supported aggregate field and element
  projections rooted in global storage.
- Aggregate field and element projections rooted in a borrowable place. In a
  borrow expression, forms such as dotted field projection `p.field`,
  `(tuple-ref t 0)`, and array element access `(array-ref items i)`
  are treated as projections, not by-value reads.
- Arena-owned aggregate handles: `String`, `ByteBuf`, struct, enum, tuple, and
  dynamic-buffer handles allocated in the active arena. Handles with type
  `(in phase T)` infer lifetime `phase`; untagged heap handles allocated in
  the default program-lifetime arena infer the reserved lifetime name
  `program`.

Any other operand is a temporary, not a place. A borrow of a temporary is
accepted only as a direct call argument, described next; everywhere else bind
the value first if it should have a lexical owner.

**Borrowed call-argument temporaries.** A borrow expression whose operand is a
call, constructor, literal, or other value expression may be passed directly as
an argument of a typed function, function-value, or lambda call:

```lisp test=run name=borrow-call-argument-temporaries exit=12 stdout=""
(defstruct Point (x i64) (y i64))

(define (sum [p : (& Point)]) : i64
  (+ p.x p.y))

(define (bump! [p : (&mut Point)]) : i64
  (begin
    (set! p.x (+ p.x 1))
    (sum p)))

(define (origin) : Point
  (Point 0 0))

(define (main) : i64
  (+ (sum (& (Point 3 4))) (bump! (&mut (origin))) (sum (& (Point 2 2)))))
```

The operand is evaluated by value at its argument position, left to right with
the other arguments, into hidden storage that lives until the call returns, and
the argument is a reference to that storage. The operand is a by-value position
(section 4.7.2): a non-`Copy` place named at its tail moves into the storage.
After the call returns, a cleanup-owning struct or enum is passed to its
declared cleanup function (section 4.7.1); any other value is dropped with the
storage. A temporary whose type holds a cleanup-owning value without itself
declaring a cleanup function is rejected.

The borrow's lifetime ends with the call; every other lifetime outlives it and
no source spelling can name it, so `(& lifetime operand)` is rejected for a
temporary. A call is rejected with `typecheck: temporary dropped while still
borrowed` when the lifetime of the reference parameter that receives a
temporary, elided or explicit, appears in the call's result type or in the
referent of another `&mut` parameter, since the callee could then keep the
borrow after the temporary is dropped. Bind the value to a local before the
call in that case. A borrow of a temporary anywhere else, such as a `let`
initializer, a `match` scrutinee, or the operand of another expression, is
rejected with `typecheck: a borrowed temporary must be a direct function-call
argument`. A projection such as `(& (make).field)` is not a temporary operand;
it remains a borrow of a non-place. Call-site auto-borrowing never applies to a
temporary: the borrow is always written.

**Returned stored-reference reborrows.** A field or tuple element that stores a
reference can be reborrowed through iterator-like state. If that reborrow is
returned from a nested lexical scope, its live borrow remains attached to the
original source projection rather than the state-local field. Mutating,
growing, moving, or mutably borrowing that source projection is rejected until
the returned reference/result's last use; disjoint sibling projections remain
independent.

**Shared collection iterators.** A generated collection iterator may store an
`(& source Collection)` projection and return a result carrying an `(& source
T)` item. The iterator state and every yielded item retain a shared borrow of
the source, so reads may coexist but moving, mutating, growing, or mutably
borrowing the collection is rejected until the relevant state/result's last
use. Repeated exhausted steps return a concrete `Done` result. `String`
elements retain the language's immutable-text rule and use `(& source str)`
items under this convention.

**Lending collection iterators.** A generated mutable collection iterator may
store an `(&mut source Collection)` projection and return a result carrying an
`(&mut source T)` item. This is a lending operation: the iterator state keeps
the source exclusively borrowed, and a previously yielded item/result must be
dead before the next mutable step. The checker does not assume dynamic indexes
are disjoint. Consequently, mutation, growth, or conflicting borrows of the
collection are rejected while the iterator state or a yielded item is live;
they are accepted after the last proven use. Repeated exhausted steps return a
concrete `Done` result. `String` elements remain immutable and use `(& source
str)` items under this convention. Scalar `for` selects this protocol for a
mutable source.

**Consuming collection iterators.** A generated collection module may expose
`into-iterator` with an ordinary by-value collection parameter and `into-next`
over mutable iterator state. Construction moves a non-`Copy` source exactly
once and copies a structurally `Copy` source. Each
`IntoNext.Item` owns its `T` payload; `Done` is explicit and remains stable on
repeated calls. Generated vectors keep an internal live-slot map and extract each
item through checked private `__tl_array-take!`, never through `array-ref`,
`clone`, or a hidden copy. For cleanup-owning element types, backing storage
contains only constructed elements: capacity never creates spare owners.
Their consuming iterator does not contain a safely projectable `Vec`, typed
dynamic buffer, or liveness map. It owns an arena-backed state cell through a
raw pointer; safe source can neither dereference that pointer nor project a
`T` slot from it. The generated `into-next`, cleanup, and logical-remaining
helpers are the audited boundary: they null-check the state, consult the
trusted liveness map, and update the shared cursor before returning. Thus a
slot made dead by extraction cannot be read through a field, generated `slots`
accessor, `view`, alias, or ordinary `array-ref`. Ordinary live `Vec` shared and
mutable views retain their live-prefix behavior. A future generated observer
such as `Debug` must traverse only `[index, len)`, check the internal liveness
entry before borrowing a value, and must not expose the raw state or a borrowed
`Vec`.
`IntoNext` is itself cleanup-owning, so an abandoned `Item` cleans its payload,
while abandoning the `IntoIter` drains exactly the still-live, unvisited slots
and `Done` is a no-op.

**Scalar `for`.** The implicit-prelude macro has the let-like form
`(for [item source] body...)`; an optional item annotation is written
`[item : ItemType source]`. One or more leading clauses are accepted. Every
source expression is evaluated once, in source order, as its iterator state is
constructed once before stepping begins. Source ownership selects the defining
module's protocol names:

- `&T` uses `iterator` and `next`, yielding shared items.
- `&mut T` uses `iterator-mut` and `next-mut`, yielding lending mutable items.
- Owned `T` uses `into-iterator` and `into-next`, yielding owned items.

Each step result is an enum with `Done` and `Item`; a missing protocol function
or variant is a source-located typecheck diagnostic. Multiple clauses use
zip-shortest semantics: later iterators are stepped only after every earlier
iterator yielded `Item`, and the loop ends as soon as any iterator yields
`Done`. Item bindings exist only in `body`, every body expression must produce
`unit`, and the whole form produces `unit`. A type annotation is checked
against the yielded owned/reference type and reports the expected and yielded
types on mismatch. Cleanup-owning iterator state uses its declared resource
cleanup scope, so early `break`, `return`, or normal exhaustion cleans
unvisited consuming items. In a zipped loop, every cleanup-owning item acquired
before a later iterator reports `Done` is cleaned exactly once, in reverse
acquisition order. The same item scopes unwind on `break`, `continue`, and
`return`; moving an item in the body transfers that responsibility and suppresses
its loop cleanup.

Fixed arrays, borrowed native `Slice` and `__tl_dyn-array` values, and
borrowed slots/len structs use built-in scalar planning instead of nominal
protocol lookup:

- An owned `(Array T N)` evaluates into hidden loop state and yields each `T`
  by value. A non-`Copy` source is consumed once; moving an item transfers that
  element to the body. A structurally `Copy` source remains reusable. The
  hidden state owns the elements not yet yielded: every exit from the loop
  (`break`, `return`, `try` propagation, or a zipped source reporting `Done`)
  cleans each of them once, in index order, and a fixed-array element is
  cleaned whole. In a zip, an item of such an array is taken only after every
  clause has yielded, so a later `Done` leaves it with the hidden state.
- A shared reference to `(Array T N)`, `(Slice T)` or `(__tl_dyn-array T)`
  yields `(& source T)`.
- A mutable reference to `(Array T N)`, `(Slice T)` or `(__tl_dyn-array T)`
  yields a lending `(&mut source T)` whose item cannot escape or remain live
  across the next step.
- An owned `Slice` or `__tl_dyn-array` is rejected with a diagnostic asking
  for `(& source)` or `(&mut source)`.
- A shared or mutable reference to a slots/len struct, one whose first field
  is `slots : (__tl_dyn-array T)` and whose second field is `len : i64`, walks
  the first `len` slots, yielding `(& source T)` or a lending
  `(&mut source T)` borrowed in place: items are never cloned, and `len` is
  read once before the first step. A struct with another field between them,
  such as a `start` offset, is not a slots/len struct. This applies only when
  the struct's defining module defines no `iterator` (for a shared source) or
  `iterator-mut` (for a mutable source); otherwise that protocol is used. An
  owned slots/len struct still needs `into-iterator`.

Native sources preserve the same single-evaluation, annotation, empty-loop,
zip-shortest, nested-loop, `break`, and `return` rules. Fixed-array length is a
reflected constant; Slice and `__tl_dyn-array` length is read from the borrowed
view. The same scalar behavior is valid inside the scalar reference lowering of
SPMD `foreach`; this does not turn scalar `for` into an SPMD gang loop.

**Counted ranges.** A single unannotated clause whose source is an owned
`stdlib.iterator.I64Range`, such as a `range` or `range-inclusive` call or a
range-valued local, counts in place: the source is evaluated once, and the
item takes each value from its `start` to its `end`, excluding `end` unless the
range is inclusive. This is exactly the `stdlib.iterator` protocol's sequence,
including an inclusive range that ends at the largest `i64`, but no iterator
state is constructed and no protocol function is called per item. An annotated
clause uses the protocol.

When that source is a direct call of `stdlib.iterator.range` or
`range-inclusive` itself, as `comptime.expr-binding-clause-init-callee` reports
it, the loop counts from the call's two arguments and no range value is built.
The start and then the end are each evaluated once, as `i64`. A call of any
other function, including a local or user function named `range`, takes the
path above.

A single unannotated clause over a counted range or a borrowed array, `Slice`,
`__tl_dyn-array`, or slots/len struct expands to one index-driven `while`
whose body advances the index before the user body, so `continue` moves to the
next item. Other single clauses and every multi-clause loop use the general
zip expansion above; both produce the same observable behavior.

**Searching and updating.** The prelude also defines four helpers built from
ordinary syntax:

- `(any? [item source] predicate)` is `true` when `predicate` holds for some
  item and stops at the first such item; an empty source yields `false`.
  `(all? [item source] predicate)` is `true` when `predicate` holds for every
  item and stops at the first item where it fails; an empty source yields
  `true`. Each takes exactly one unannotated binding clause over any source
  `for` accepts, followed by exactly one predicate expression; they expand to
  a `for` whose body `break`s, so items are borrowed exactly as in `for`.
  Both produce `bool`.
- `(+= place delta)` and `(-= place delta)` add `delta` to, or subtract it
  from, the numeric value in `place` and produce `unit`. A variable or dotted
  field path such as `stats.count` is read and assigned directly. Any other
  assignable place, such as `(array-ref items (next-index))` or
  `(deref cell)`, is borrowed mutably once, so its operands are evaluated
  exactly once. `delta` is evaluated once, after the place.

The scalar expansion is the ordinary checked-in `defmacro` in
`stdlib/core_macros.tl`. Nominal sources use only the public `stdlib.comptime`
syntax and reflection operations described in section 3.7.1. Native fixed
arrays use private compiler-owned state/step construction hooks so ownership
transfer is represented directly rather than encoded as a public nominal
protocol. Borrowed arrays, Slice and `__tl_dyn-array` values, and slots/len
structs expand to ordinary checked element borrows. There is no user-visible native `for` syntax node or protocol name.
Bare and explicitly qualified imports execute the same transformer body, as
does a renamed copy.

**Lifetime name selection.** For `(& place)`, the checker chooses the reference
lifetime from the owner:

- A local or parameter root named `x` gives references rooted in `x` the
  lifetime name `x`. A by-value parameter's storage belongs to the call, like a
  local's, so its name cannot appear as a lifetime in the function's return
  type: such a reference would outlive the call.
- A global root named `x` gives references rooted in `x` the lifetime name
  `x`, unless its arena-tagged type supplies the owner lifetime below.
- A field, tuple element, or array element projection inherits the lifetime
  name of its root place.
- A region-tagged aggregate `(in phase T)` gives references to its owned storage
  the lifetime name `phase`.
- An untagged default-arena aggregate gives references to its owned storage the
  reserved lifetime name `program`.

For `(& name place)`, `name` must match the inferred lifetime. In function
parameter types, lifetime names are signature-local binders for incoming
references. Multiple parameters using the same name require the same caller
lifetime.

**Storage outlives its borrows.** Whatever lifetime a reference's type spells,
a borrow of a local's or a by-value parameter's storage cannot outlive that
storage. A binding's storage ends on every edge that leaves its scope (the end
of its `let` or `with`, of a match arm for its pattern binders, of each loop
iteration for a binding in the loop body, a `break`, `continue`, `return` or
`try` propagation), after the scope's cleanups; a parameter's ends when the
call returns. Global storage never ends, and arena-allocated storage ends
with its arena (section 3.9). A borrow still used after its storage ends, or
stored where the caller can reach it (through a `&mut` parameter at any
depth, or in the function's result, whose lifetimes are live until the call
returns), is rejected (E0205): "`x` does not live long enough", or "cannot
return a reference to local `x`" (or "to parameter `x`", or "to captured
`x`") for a returned one, as Rust's E0597 and E0515. This holds when a local or parameter is spelled
like a caller lifetime: a borrow of a parameter `[a : i64]` stored through
`[b : (&mut a (RefBox a))]` is rejected. The brand `r` of a by-value
`(arena.Arena r)` parameter that the call does not invalidate is a caller
region too, since the caller's arena outlives the call: the same borrow stored
through `[out : (&mut r (RefBox r))]` is rejected.

**Immutable call-site auto-borrowing.** When a typed TypeLisp call, function
value/lambda call, or constructor call has a formal parameter of type
`(& lifetime T)`, the checker may treat the corresponding source argument as
`(& argument)` if the argument is a borrowable place and the inferred referent
type is compatible with `T`. The inferred lifetime participates in ordinary
call lifetime substitution: repeated formal lifetime names infer the shortest
comparable caller lifetime, and fixed lifetime names accept a proven
long-to-short flow under section 3.10.3. The synthesized
borrow ends at its last use under the non-lexical lifetime rule below;
explicit borrow expressions use the same rule. An argument that is already an
`(&mut actual-lifetime T)` place weakens to `(& actual-lifetime T)` through the
same tracked shared-reborrow rewrite; this does not consume the mutable
reference, and a returned or stored shared result keeps the reborrow live until
its last use. There is no inverse `&T` to `&mut T` strengthening. Macros are
checked after expansion. Extern C ABI calls do
not participate because safe reference types are not legal C ABI parameter
values. Arbitrary rvalues and temporaries are not auto-borrowed; borrow one
explicitly as a call argument, `(takes-ref (& (+ n 1)))`, as described above:

**Two-phase mutable call borrows.** For a typed TypeLisp call argument, an
explicit top-level `(&mut place)` passed to a mutable-reference formal reserves
exclusive access while later arguments are checked, then activates at the call
boundary. During the reservation, later arguments may perform non-mutating reads
and shared borrows of the same place when those shared borrows do not escape the
argument expression. This covers collection update idioms such as passing
`(&mut items)` and computing `array-length items` or a scalar helper call from
`(& items)` in a later argument. The reservation still rejects a second mutable
borrow of an overlapping path, moving or mutating the owner, and any shared
borrow that is returned, stored, or otherwise live across activation. The rule
is intentionally scoped to typed call argument evaluation; it is not general
non-lexical lifetime inference or delayed activation outside call arguments.

`replace!` uses the same two-phase reservation around its replacement operand.
The place, including projection/index evaluation and bounds checks, is reserved
first. While computing the replacement, non-mutating reads and non-escaping
shared borrows of the reserved place are accepted, but overlapping moves,
mutations, mutable borrows, and shared borrows that remain live at activation
are rejected. Tracked sibling fields remain independent; runtime indexes from
the same root are conservatively overlapping.

```lisp test=ignore name=auto-borrow-reject-temporary reason="negative example for immutable call-site auto-borrowing"
(define (takes-ref [n : (& value i64)]) : i64
  (read-ref n))

(define (bad-auto-borrow-temporary [n : i64]) : i64
  (takes-ref (+ n 1)))
```

Reference lifetimes may be written directly in structural container types:
fixed arrays such as `(Array (& n i64) 1)`, tuple elements, and nested
structural types. Those lifetimes are preserved through `array-ref` and
`tuple-ref`. Structural return types that expose the reference lifetime
directly, such as `(& n T)`, `(Tuple (& n T))`, and `(Array (& n T) k)`, may be
returned when the lifetime is tied to an input: a lifetime named in a
parameter's type (an incoming reference or a lifetime-parameterized
aggregate), or `program`. A by-value parameter's own name is not such a
lifetime; returning a borrow of the parameter, or of its fields or elements,
is rejected.

#### 3.10.1 Function-signature lifetime elision

Elision applies only to named function declarations, lambdas, and `(-> ...)`
function types, including references nested in tuples, arrays, boxes, pointers,
and nested function signatures that form part of those contracts. It does not
apply to fields, enum payloads, globals, local annotations, or nominal lifetime
argument lists; those positions require an explicit lifetime or `program`.

- Each elided input reference receives a distinct hidden, signature-local
  lifetime. Two `(& T)` inputs therefore do not imply that their callers share
  a lifetime.
- Explicit and elided input references may coexist. Distinct explicit lifetime
  names count separately; repeated explicit names count once.
- An elided output reference is assigned the sole distinct input lifetime when
  exactly one exists. The rule applies recursively to structural output types.
- If there are zero or multiple distinct input lifetimes, any elided output
  reference is rejected with `typecheck: elided reference return is ambiguous;
  write an explicit lifetime`. TypeLisp has no receiver-specific exception.
- Explicit output lifetimes preserve their existing meaning and remain required
  when an API intentionally relates multiple inputs or chooses `program`.

```lisp test=ignore name=reference-signature-elision-examples reason="examples rely on surrounding declarations"
(define (view [item : (&mut Item)]) : (& Item)
  (& item))

;; Each input is distinct, so this has no elided reference result.
(define (same? [left : (& Item)] [right : (& Item)]) : bool
  (= left.id right.id))

;; This is rejected: the result could refer to either input.
(define (choose [left : (& Item)] [right : (& Item)]) : (& Item)
  left)

;; State the relationship explicitly when it matters.
(define (choose-left [left : (& selected Item)] [right : (& other Item)])
  : (& selected Item)
  left)
```

#### 3.10.2 Lifetime-parameterized named aggregates

Named structs and enums may declare lifetime parameters with lifetime metadata
after the nominal name and before all fields or variants, alongside any other
declaration metadata:

```lisp test=ignore name=lifetime-parameterized-aggregate-declaration reason="illustrative declaration; not a standalone program"
(defstruct RefPair
  (:lifetimes a b)
  (left (& a i64))
  (right (& b str)))

(defenum MaybeRef
  (:lifetimes a)
  (NoRef)
  (SomeRef (& a i64)))
```

`(:lifetimes a b)` binds declaration-local lifetime parameters. They are not
fields, runtime values, type values, or source-level generic type parameters.
They may appear only as reference lifetime names or as lifetime arguments to
other nominal aggregate types inside the aggregate declaration. The reserved
lifetime name `program` may also appear in fields or payloads and is not listed
in `(:lifetimes ...)`.

Lifetime metadata has these declaration-site rules:

- The metadata form is plural and requires at least one lifetime name:
  `(:lifetimes a)`, `(:lifetimes a b)`, and so on.
- Lifetime names are ordinary identifiers. Duplicate names in one declaration
  are rejected.
- At most one `(:lifetimes ...)` metadata form may appear on a declaration.
- A field or enum payload reference lifetime must be one of the declaration's
  lifetime parameters or the reserved `program` lifetime. Other names are
  rejected as unknown lifetime parameters.
- `(:lifetimes ...)` is compatible with ordinary default-layout structs and
  enums. It is rejected with `(:repr c)` because safe references are not C ABI
  fields.
- Lifetime metadata is independent of cleanup ownership metadata.
  Cleanup-owning structs and enums may also have lifetime parameters; the
  lifetime and cleanup contracts are validated independently.

Type-use sites supply lifetime arguments with a lifetime-only nominal type form:

```lisp test=ignore name=lifetime-parameterized-aggregate-type-use reason="illustrative type use; not a standalone program"
(define (first-ref [pair : (RefPair a b)]) : (& a i64)
  pair.left)

(define (select-ref [value : (MaybeRef a)]) : i64
  (match value
    [(SomeRef r) 1]
    [NoRef 0]))
```

`(Name a b)` is a nominal type use for the already-declared struct or enum
`Name` with lifetime arguments `a` and `b`. The arguments are lifetime names,
not type expressions. `(Array ...)`, `(Tuple ...)`, `(Box T)`, `(Ptr T)`,
`(& a T)`, and the other built-in type constructors are the only built-in
type constructors. TypeLisp rejects source-level generic type constructors,
generic functions, traits, and type parameters; `(Name T)` is not a
type-parameter application unless `T` is a lifetime name in scope.

Lifetime argument type-use rules:

- A nominal type declared without `(:lifetimes ...)` is used as bare `Name`.
  Supplying arguments to a zero-lifetime nominal type is rejected.
- A nominal type declared with lifetimes must be used as `(Name args...)` with
  exactly the declared arity. Bare `Name`, too few arguments, and too many
  arguments are rejected.
- Each lifetime argument must be a lifetime name in the current lifetime scope:
  a function signature lifetime, a declaration lifetime parameter, a current
  lexical owner name, a current `with-arena` name for local annotations, or the
  reserved `program` lifetime. Unknown names are rejected.
- Nominal type identity remains exact: two lifetime-bearing nominal types are
  equal only when they have the same nominal identity and the same lifetime
  argument list after substitution. The checked lifetime-shortening coercions
  in section 3.10.3 do not change equality.
- Nested uses are allowed wherever ordinary types are allowed, including
  function parameters and returns, `let` annotations, struct fields, enum
  payloads, tuple elements, arrays, boxes, pointers, and references.

`stdlib.arena/Arena` is the one builtin nominal exception to the declaration
arity rules. Bare `arena.Arena` remains the legacy, unbranded one-word handle,
while `(arena.Arena r)` is the same one-word handle carrying the checker-only
brand `r`. Exactly zero or one lifetime argument is accepted; two or more are
rejected. The brand is phantom and does not change layout, calling convention,
field projection, or code generation.

An unannotated, direct zero-argument call to the canonical `arena.make` or
`arena.make-atomic` function produces `(arena.Arena fresh)`, where `fresh` is a
new unnameable lifetime identity for that call expression. Canonical calls
through a module alias have the same behavior. A shadowing local function named
`make` or `make-atomic` is an ordinary call and creates no brand. Rechecking the
same expression recovers the same identity, while two distinct call expressions
always receive different identities. The ordinary/atomic owner class is stored
with the generated brand so it remains available when the handle is moved into
a lifetime-parameterized aggregate.

Branded Arena handles obey the ordinary input-tied function-lifetime and
nominal substitution rules, with these capability restrictions:

- `(arena.Arena r)` is move-only and strictly invariant in `r`. Assignment,
  aggregate construction, closure capture, branch joins, and calls cannot copy,
  shorten, or unify distinct brands.
- A branded handle may erase to bare `arena.Arena` for legacy read-only helpers.
  Erasure is one-way: a bare handle cannot be coerced to `(arena.Arena r)`, and
  erasure discards the ordinary/atomic proof.
- The erasure alone does not qualify an alias, parameter, or aggregate field as
  a direct owner for checked rewind/destroy. Safe invalidation requires the
  separate owner-place rules in section 5.16.
- A source-written symbolic `r` carries no atomic-owner proof merely because it
  appears in `(arena.Arena r)`. Only a fresh brand produced by canonical
  `arena.make-atomic` has that proof.
- The normal return rule still applies. A function cannot invent a return-only
  `(arena.Arena r)` lifetime; `r` must be tied to an input (or be `program`).
  There is no existential Arena return type.

Declaration lifetime parameters are substituted by position. If
`RefPair` declares `(:lifetimes a b)`, then the field type `(& a i64)` becomes
`(& x i64)` in `(RefPair x y)`, and `(& b str)` becomes `(& y str)`.
Substitution applies recursively through nested nominal types, arrays, tuples,
boxes, pointers, and references.

Struct constructor checking uses the substituted field types. A constructor
call for a lifetime-parameterized struct produces the corresponding nominal
lifetime type when every argument's stored lifetime can satisfy the substituted
field type under section 3.10.3:

```lisp test=ignore name=lifetime-parameterized-struct-constructor reason="illustrative constructor example; not a standalone program"
(defstruct RefBox
  (:lifetimes a)
  (value (& a i64)))

(define (box-ref [value : (& a i64)]) : (RefBox a)
  (RefBox value))
```

Dotted projection preserves the same substitution. If `box` has type
`(RefBox a)`, then `box.value` has type `(& a i64)`.

Enum variant constructors and `match` arms use the same substitution. A variant
constructor for a lifetime-parameterized enum produces the enum type with the
lifetime arguments determined from the payloads or from the expected type. A
`match` over `(MaybeRef a)` binds the `SomeRef` payload as `(& a i64)`.

```lisp test=ignore name=lifetime-parameterized-enum-constructor-match reason="illustrative enum example; not a standalone program"
(defenum MaybeRef
  (:lifetimes a)
  (NoRef)
  (SomeRef (& a i64)))

(define (wrap-ref [value : (& a i64)]) : (MaybeRef a)
  (SomeRef value))

(define (unwrap-score [value : (MaybeRef a)]) : i64
  (match value
    [(SomeRef r) 1]
    [NoRef 0]))
```

Function signatures bind lifetime names from reference types and nominal
lifetime type arguments in parameter positions. A return type may mention a
lifetime only when that lifetime is tied to at least one input parameter or is
the reserved `program` lifetime. Returning a named aggregate containing
references is valid only when every stored reference lifetime in the returned
type is tied to such an input lifetime or to `program`. A parameter whose type
is itself a reference with its name as the lifetime, as in `[xs : (& xs T)]`,
or a nominal type with its name among the lifetime arguments, as in
`[s : (RefBox s)]` or the arena handle `[owner : (arena.Arena owner)]`, names
the caller's region it refers into, not its own storage: that region outlives
every parameter and is unrelated to the signature's other lifetimes. The brand
of a by-value `(arena.Arena r)` parameter is likewise a caller region, unless
the signature invalidates `r` (`(:invalidate r)`, section 5.16): an
invalidated brand may end inside the call, so every parameter's storage
outlives it. It may also end before a local of the body does. Its data may
still be held under a local's lifetime: the arena's end is decided by identity
(section 5.16), so such a value is rejected (E0205) only when it is used after
the end. A local of the body, or a parameter of a nested lambda, of the same
name shadows the brand; a parameter of the invalidating signature does not,
since the brand is bound after the parameters. Any other lifetime spelled like a parameter, as `a` in
`[a : i64] [r : (& a i64)]`, names that parameter's storage, which ends when
the call returns.

```lisp test=ignore name=lifetime-parameterized-return-ok reason="illustrative return example; not a standalone program"
(define (keep-ref [value : (& a i64)]) : (RefBox a)
  (RefBox value))
```

`program` outlives every lifetime, so neither form needs a tied input when the
reference is a `program` one. A borrow of a parameter or a local still cannot
stand in for it:

```lisp test=check name=program-lifetime-return-ok
(defstruct Named
  (name (& program str)))

(define (name-of [named : Named]) : (& program str)
  named.name)

(define (make-named) : Named
  (Named "world"))
```

A call never instantiates the reserved `program` lifetime: a `program`
parameter, like a `program` field, takes only a `program` reference, never a
borrow of a local ("source lifetime ... does not outlive required lifetime
`program`"). A parameter named `program` names its own lifetime instead, as any
parameter named like a lifetime does. A `(&mut program T)` is Rust's
`&'static mut T`. A struct field of that type needs no lifetime parameter, and
its holder is read, written through, passed, stored and matched like any owned
value. A reborrow of the field through a reference to the holder lives no
longer than that reference, so it cannot be returned as a `program` one. A
`&mut` reborrowed into a `program` position (a `(&mut program T)` parameter or
field) may be kept for the rest of the program, so it stays borrowed for the
rest of the body: a later use of it, or a second such reborrow, is rejected
("cannot mutably borrow borrowed place").

```lisp test=check name=program-mut-holder-ok
(defstruct Counter
  (n i64))

(defstruct Holder
  (counter (&mut program Counter)))

(define (wrap [c : (&mut program Counter)]) : Holder
  (Holder c))

(define (bump [h : Holder]) : i64
  (begin
    (set! (deref h.counter).n (+ (deref h.counter).n 1))
    (deref h.counter).n))
```

A store through a mutable reference is checked against the destination's own
lifetimes. A place reached through `(&mut m T)` may hold a reference whose
lifetime appears in `T`, because every lifetime in `T` outlives the reference
`m` itself. A local or parameter named like that lifetime shadows it, and a
borrow of it is checked against `m` like any other:

```lisp test=ignore name=lifetime-parameterized-mut-field-store-ok reason="illustrative store example; not a standalone program"
(define (store [b : (&mut (RefBox a))] [v : (& a i64)]) : unit
  (set! b.value v))
```

Lifetime names are compared by spelling. When a local, parameter or other value
binder is named like an enclosing signature lifetime, arena or arena owner, a
value of a different lifetime converts to that name only if it also outlives
each enclosing owner of the name. This covers a type written above the binder,
such as a store target, and a lifetime annotation written under it, which names
the binder. A borrow of the binder itself is unaffected. To annotate at only
the local's lifetime, rename the local. The rule is conservative until
lifetimes carry binding identity (#8890).

The checker rejects returned, stored, or assigned nominal aggregate values when
any stored reference lifetime is local, scoped, unknown, untied to an input, or
otherwise shorter than the destination lifetime:

```lisp test=ignore name=lifetime-parameterized-return-reject-local reason="negative example for the nominal lifetime checker"
(define (bad-local-box) : (RefBox local)
  (let [local-value : i64 1]
    (RefBox (& local-value))))
```

Diagnostics must be source-located and name the relevant aggregate/type where
possible:

- Missing lifetime arguments for a lifetime-parameterized nominal type.
- Wrong lifetime argument arity.
- Duplicate lifetime parameter names in `(:lifetimes ...)`.
- Unknown lifetime names in declarations, type uses, fields, payloads, and
  returns.
- Incompatible stored lifetimes when constructing, assigning, storing, passing,
  matching, or returning a nominal aggregate.
- Attempts to use type parameters, type expressions, or generic type
  constructors where only lifetime names are allowed.

There are no runtime generics or type parameters and no trait-like bounds.
Function-signature reference elision is the only lifetime elision syntax;
stored references and nominal lifetime arguments remain explicit. Safe
lifetime shortening is a checked coercion under the following rules, not a
change to type identity.

#### 3.10.3 Lifetime shortening and structural variance

A lifetime-bearing value may flow from its source type to a required type with
a shorter lifetime only when the existing lexical outlives relation proves that
the source lifetime outlives the required lifetime. Equal lifetimes satisfy the
relation. Reversed, unrelated, unknown, or no-longer-visible lifetimes do not.
This proof never creates a new outlives edge and cannot extend a borrow.

The relation is structural:

- `(& source T)` is covariant in both `source` and `T`.
- `(&mut source T)` is covariant in its outer lifetime `source` and invariant
  in referent type `T`; shortening the exclusive borrow does not permit changing
  what may be written through it. An arena region is also where a growing write
  through the borrow allocates, so a `&mut` coerces into an arena region only
  from that same region, at any depth (inside a `Tuple`, `Array`, or a named
  type's lifetime argument that its declaration uses as a `&mut` region), and
  an `if`/`match` or array literal join never gives a `&mut` another arm's
  arena region.
- `Box`, fixed `Array`, owned dynamic arrays, `Tuple`, struct and enum
  fields/payloads, immutable raw `Ptr`, and native `Slice` are covariant through
  their contents. A dynamic array is a move-only handle whose elements change
  only through its owning place or a `&mut` to it, so shortening one moves the
  handle and leaves no alias typed with the longer lifetime; through `&mut` its
  element type stays invariant. Mutable raw `MutPtr` is invariant through its
  referent.
- Function parameters are contravariant and function results are covariant.
  Entering a parameter position flips the surrounding polarity; entering a
  result preserves it.
- A lifetime parameter of a named struct or enum is inferred covariant when all
  of its field/payload occurrences are positive, contravariant when all are
  negative, and invariant when it occurs in both polarities or below an
  invariant constructor. An unused parameter is bivariant. Nested named types
  compose their inferred variance structurally; recursive occurrences transmit
  the surrounding polarity, while any invariant edge keeps the cycle invariant.
- An internal arena-owner wrapper may change from `source` to `required` only
  when `source` outlives `required`. The wrapper remains checker-only metadata;
  ordinary region escape checks still reject a value that would leave its
  allocation arena.

Lifetime shortening is considered only at checked typed boundaries: annotated
`let` bindings, assignments, function and constructor arguments, function and
lambda returns, `if`/`match` branch joins, array literal element joins, closure
flows, and native `Slice` flows. A successful coercion exposes the required
shorter static type while retaining allocation-owner metadata needed by the
escape checker. It inserts no runtime instruction and does not alter the value
representation.

An array literal without a contextual element type infers its element type from
its elements' own types. Each element is checked once, in source order; a later
element takes numeric literal context from the candidate so far, never a
required lifetime. The candidate steps through the `if`/`match` branch join, so
it is always one element's type, and an element whose type does not join keeps
it. Every element must then coerce to the final candidate, which joins their
arena regions. A common target that no element has is never synthesized: with
caller references of unrelated lifetimes `a` and `b`, `(array ra rb (& z))`
types as `(& z T)`, while `(array ra rb)` rejects even where some local
outlived by both is in scope.

Call lifetime substitution gathers constraints from every structural occurrence
of a formal lifetime. Repeated covariant occurrences choose the shortest actual
lifetime whose ordering is proven, contravariant occurrences choose the longest,
and invariant occurrences must agree exactly. Mixed bounds are accepted only
when the fully substituted argument types satisfy every structural constraint.
Comparable candidates are independent of argument order; unrelated candidates
reject instead of guessing a relationship. This final variance check preserves
`&mut`, `MutPtr`, and mixed-polarity invariance.

Type equality, hashing, mangling, layout, and ABI classification continue to use
the exact lifetime-bearing type identity defined above. In particular, coercible
types remain distinct for equality and cache keys, and lifetime shortening is
byte-for-byte ABI-neutral. A failed lifetime coercion reports the source and
required lifetime names and identifies either the missing outlives proof or the
invariant/contravariant condition that failed.

**Non-lexical lifetime rule.** A borrow lives until the last use of a
reference value that carries the borrow lifetime. This shortening applies
across expression sequences such as `begin`, `unsafe`, and `let`/resource
bodies after their bindings have been established, and across path-sensitive
`if`/`match` joins. Branch-local borrows that do not escape the taken branch
end at their last in-branch reference use; borrows that escape through the
branch result, an outer assignment, or a lifetime-parameterized aggregate
result remain live after the join until the escaping value's last use. Loop
bodies use the same local shortening for borrows created and killed within one
iteration. Scalar loop joins distinguish normal fallthrough and `continue`
backedges from `break`, `return`, and statically known divergent-call exits.
Only facts that reach a backedge constrain the next iteration; break facts join
the post-loop state, function/divergent exits do not, and the zero-trip entry
state always reaches the post-loop join. A `break` or `continue` nested in an
operand (a call argument, an operator operand, a `set!` value, a constructor
element, a `let` binding, an `if` condition, a `match` scrutinee, a `return`
operand, or an inner loop's condition or bounds) takes the same edge with the
borrows live at it. Facts that may be carried by an outer
lifetime-bearing local or aggregate stay live across later iterations and the
loop exit until the carried value's last proven use; when the checker cannot
prove otherwise it keeps the fact live conservatively. A plain auto-borrowed call argument whose
callee does not return or store a reference tied to the argument lifetime ends
after the call expression. If the reference result is bound, stored in a
lifetime-parameterized aggregate, returned, or otherwise remains available as a
reference value, the owner remains borrowed until that value's last proven use.
Assignments inside the argument expression count: a reference assigned or
stored in a sequence, branch, `let`, `match` arm, or loop of the argument keeps
its owner borrowed when it can reach the argument's value, unless a later
assignment that always runs overwrites it first. A store under bindings the
checker does not follow (inside a `lambda`, `foreach`, `for` over a fixed
array, or resource `with` within the argument) is rejected when its destination
could hold one of the result's lifetimes.
A mutable reference moved into a checker-known local closure carries the same
lending fact: the referent remains exclusively borrowed through the closure's
last direct call, then becomes available again.

Lexical scopes are the conservative boundary for flows the checker does not
prove: function/lambda bodies, `with-arena` bodies, resource `with` bodies,
and broader SPMD/control-flow surfaces outside the checked loop-body summaries.
When a borrow crosses one of those boundaries and a later reference use remains
possible, it is kept live for the conservative scope instead of being shortened
through the join.

While an immutable borrow is live, later move-only by-value moves, `set!`
assignment to the borrowed place, and mutable borrows/mutations of the same
place are rejected by the move/borrow checker. Multiple immutable borrows of
the same place are allowed.

While a mutable borrow is live, later immutable or mutable borrows and writes of
the same tracked path, any ancestor path, or any descendant path are rejected.
Ordinary direct reads/accesses of those paths are rejected too; reads through the
mutable reference value itself are accepted. Sibling aggregate projections
are independent when the checker can name both paths, for example
simultaneous mutable borrows of two different struct fields rooted in the same
local. Lexical mutable reborrowing is supported: a nested scope may borrow a
descendant through an existing mutable reference, and the outer mutable
reference becomes usable again after that nested scope ends. Using or mutating
through the outer reference while the inner reborrow is still live is
rejected. Storage-backed mutable borrow conflicts end at their last use under
the same non-lexical lifetime rule as immutable borrows.

**Invalid escapes.** The checker rejects references that would outlive their
owner or arena:

- Returning a reference to a local, parameter stack slot, temporary, or scoped
  arena unless the lifetime-parameter rules of section 3.10.1 prove the return
  is tied to an input or arena that outlives the call.
- Assigning or storing a shorter-lived reference into a longer-lived local,
  global, aggregate field, enum payload, tuple element, or array element.
- Capturing a reference in a closure value whose use is not proven
  non-escaping by section 3.10.4.
- Letting a reference to `(in inner T)` data escape the `with-arena inner`
  body. Outer-arena references may be used inside inner arenas without gaining
  the inner lifetime.

```lisp test=ignore name=borrow-local-param-ok reason="illustrative borrow-expression example; not a standalone program"
(define (takes-i64 [x : (& n i64)]) : i64
  0)

(define (borrow-param [n : i64]) : i64
  (let [r (& n)]
    (takes-i64 r)))
```

```lisp test=ignore name=borrow-field-element-ok reason="illustrative borrow-expression example; not a standalone program"
(defstruct Pair (left i64) (right i64))

(define (takes-two [x : (& p i64)] [y : (& items i64)]) : i64
  0)

(define (borrow-places [p : Pair] [items : (Array i64 4)]) : i64
  (let [left (& p.left)]
    (let [first (& (array-ref items 0))]
      (takes-two left first))))
```

```lisp test=ignore name=borrow-arena-owned-ok reason="illustrative borrow-expression example; not a standalone program"
(define (takes-string [s : (& phase str)]) : i64
  0)

(define (borrow-arena-owned) : i64
  (with-arena phase
    (let [s (int->string 42)]
      (let [rs : (& phase str) (& phase s)]
        (takes-string rs)))))
```

```lisp test=ignore name=borrow-reject-return-local reason="negative example for the immutable borrow checker"
(define (bad-return-local [x : i64]) : (& x i64)
  (& x))
```

```lisp test=ignore name=borrow-reject-temporary reason="negative example for the immutable borrow checker"
(define (bad-temporary) : i64
  (let [r (& (int->string 42))]
    0))
```

```lisp test=ignore name=borrow-reject-arena-escape reason="negative example for the immutable borrow checker"
(define (bad-arena-return) : (& phase str)
  (with-arena phase
    (let [s (int->string 42)]
      (& phase s))))
```

```lisp test=ignore name=borrow-reject-closure-capture reason="negative example for the immutable borrow checker"
(define (takes-captured [x : (& n i64)]) : i64
  0)

(define (bad-capture [n : i64]) : (-> i64)
  (let [r (& n)]
    (lambda () (takes-captured r))))
```

#### 3.10.4 Closure reference captures

A lambda may capture a binding whose type contains an immutable or mutable
reference when the checker proves the closure value does not escape the
reference's lifetime. Closures that would escape reject reference captures.

A closure is **reference-capturing** when any captured binding has a type that
contains `(& lifetime T)` or `(&mut lifetime T)`. An immutable reference is
copied into the closure snapshot. A mutable reference is move-only, so capture
moves that unique reference into the closure environment and the source binding
cannot be used afterward. The referent remains exclusively borrowed through
the closure's last direct use under section 3.10.3. Capturing region-tagged
owner values such as `(in r String)` is governed by section 3.9.

**Lifetimes a function type owns.** A lifetime in a lambda's signature or a
`(-> ...)` type is either fixed or owned by that function type. It is **fixed**
when its name is visible in the lexical scope where the type is written (a
binding, an enclosing signature lifetime, a `with-arena` region or an arena
owner), when it occurs only in the result, or when it is `program`. It is
**owned** when it occurs in a parameter type and its name resolves nowhere;
every elided input lifetime is owned, and is distinct from the elided lifetimes
of an enclosing signature. A call through a function value chooses only the
owned lifetimes: a fixed one keeps its meaning and the argument converts to it
under section 3.10.3. A lambda body is checked for every choice of the lifetimes
it owns, so it cannot store such an argument through a capture or return a
capture under such a lifetime. Binding a function value does not make an owned
lifetime escape. Rename a binding that an owned lifetime would otherwise meet.

A function value converts to another function type (a binding's or field's
type, an argument's parameter type) when the lifetimes it owns can be chosen,
place by place, to make it that type under the variance of section 3.10.3. An
owned lifetime meets the other type's lifetime in the same place, whatever
either is spelled: `(-> (& x i64) i64)`, `(-> (& y i64) i64)` and
`(-> (& i64) i64)` convert to one another, and a function that owns its
lifetime converts to a type fixed to one, such as `(-> (& k i64) i64)` for a
visible `k`. A lifetime the target type owns is chosen by each later call, so a
fixed lifetime does not convert to it, and the lifetimes a function type owns
stay fixed for the function types nested in it. A diagnostic names an elided
lifetime "an elided lifetime". When a call infers its own lifetimes, a lifetime
that a function-typed argument owns constrains none of them, so the inferred
lifetimes do not depend on the order of the arguments. A lifetime of the call
that no argument constrains, such as a struct's declared lifetime used only by a
field given a function that owns its lifetime, is chosen from the type the
call's result must have (an annotation, a parameter or field type, a declared
result) where that type names a lifetime of the call site. An argument that is
itself a call whose lifetime is still unchosen counts as constraining nothing
while another argument or that type names a lifetime of the call site, and it
then takes the lifetime chosen for the enclosing call. With no such type the
lifetime stays unchosen and binding the value is rejected (E0205): annotate the
binding.

The lifetimes that a parameter's function type owns are chosen by the callee,
afresh at each call it makes through the parameter; the caller does not choose
them. In a signature, a lifetime that a parameter or result type names outside
every function type, and a parameter's name, are visible to the function types
written there, and so fixed in them. An argument is rejected (E0206) when its
type cannot stand for every choice of an owned lifetime:

- where the parameter type has an owned lifetime, the argument's type has a
  fixed one. The one exception is `program` where the argument's lifetime only
  has to outlive the owned one, as in a result.
- one lifetime that the argument's type owns stands where the parameter type
  has two different lifetimes, at least one of them owned. The one exception is
  when both places only require the argument's lifetime to be outlived, as the
  lifetime of a reference the function takes does; a lifetime inside a mutable
  referent or in the result requires more.

A function named at module level owns every lifetime of its signature except
`program`; any other function value is read in the scope of the call.

**Borrowing a by-value capture.** Section 3.10's "storage outlives its
borrows" applies to captures. A capture that is not a reference is a snapshot,
read into storage of each invocation, not the enclosing source binding.
Borrowing it, or an owned field or element of it, borrows the snapshot, so the
borrow cannot outlive the lambda invocation, whatever lifetime name the
reference type spells; the same restriction applies to a by-value lambda
parameter. Returning such a borrow (directly or inside an aggregate), or
storing it where the caller or the closure's creator can reach it (through a
captured `&mut` at any depth), is rejected (E0205): "cannot return a reference
to captured `x`", or "captured `x` does not live long enough". An annotation
cannot extend that storage: inside the body, a lifetime spelled like a capture
names the snapshot. A captured reference keeps its referent's lifetime and
provenance, so returning it, or a reborrow through it, is accepted: borrow the
enclosing binding outside the lambda and capture that reference.

```lisp test=run name=closure-captured-reference-return exit=42 stdout=""
(define (main) : i64
  (let
    [x : i64 42]
    [rx : (& x i64) (& x)]
    [f (lambda () : (& x i64) rx)]
    (deref (f))))
```

```lisp test=ignore name=closure-capture-borrow-return-reject reason="negative example for the capture storage rule"
(define (main) : i64
  (let
    [x : i64 42]
    ; Rejected: `(& x)` borrows the lambda's own copy of `x`.
    [f (lambda () : (& x i64) (& x))]
    (deref (f))))
```

The source function type `(-> args ... ret)` does not encode captured
lifetimes, call capability, or the Copy class of a concrete environment.
TypeLisp therefore uses checker-only facts rather than a source-visible
type-level capture marker. The checker attaches capture-lifetime, capability,
and environment Copy facts to lambda expressions and fact-preserving local
closure bindings. If a flow would erase a required fact, the flow is treated as
escaping and is rejected. The runtime closure descriptor ABI is unchanged.

A reference capture is allowed only when every use of the produced closure
value is proven non-escaping relative to every captured reference lifetime:

- Immediate invocation of the lambda literal before the captured reference's
  lexical scope ends.
- Binding the closure to a local whose lexical scope is contained within every
  captured reference lifetime, then calling that local only within the same
  proof scope.
- Nesting reference-capturing closures, provided every enclosing closure in the
  chain is also proven non-escaping.

A closure value flow is escaping unless the checker can prove one of the
non-escaping cases above. The checker rejects these flows for a
reference-capturing closure:

- Returning it from a function or lambda, because `(-> args ... ret)` carries no
  captured-lifetime marker.
- Producing it as the result of `with-arena`, resource `with`, `let`, `match`,
  or another lexical scope when that exits the lifetime of any captured
  reference.
- Assigning it into a binding whose scope is not contained within every
  captured reference lifetime, including assignment into an outer local.
- Storing it in a global/top-level slot.
- Storing it in an aggregate, tuple, fixed array, enum payload, struct field,
  or `Box`.
- Passing it to an ordinary named function, function pointer, extern, or other
  callee whose body/contract is not checker-known to invoke the closure without
  retaining or returning it.
- Capturing it inside another closure that is not itself proven non-escaping.

No public annotation marks a callee as non-escaping; unknown callees are
therefore escaping by default.

For lambda literals and their checker-known local bindings, the checker also
retains a call-capability fact that is not present in `(-> ...)`:

- **Shared/reusable** closures only inspect their captures and may be called
  repeatedly.
- **Mutable/reusable** closures capture a mutable reference and may be called
  repeatedly through their owned direct local place. Each call uses the
  closure environment exclusively.
- **Consuming** closures move a non-Copy capture from their body result or
  another consuming position. A call consumes the closure and a second call or
  later use rejects.

The consuming classification is path-sensitive for `if` and `match`: a move on
any reachable result path makes the concrete closure consuming. Calls in a
repeated loop reject when they could consume a closure captured from outside
the loop. A move-only capture that is only inspected remains shared/reusable;
the captured source is still moved at closure creation.

Concrete environment Copy classification follows section 4.7.2. A closure
whose captures are all Copy may be copied through a local alias, ordinary
by-value call, return, or aggregate slot. When those captures include shared
references, every fact-preserving local copy retains the same lifetime and NLL
lending provenance; copying never lengthens the borrow or makes an escaping
flow legal.

A non-Copy closure may move once into a checker-known local alias or enclosing
local closure, and the source is invalid afterward. Returning, storing, or
passing it through a plain `(-> ...)` value would erase its concrete ownership
fact and therefore fails closed. Mutable/reusable and consuming capability
facts remain stricter: aliasing them would erase exclusive or one-shot call
semantics and is rejected. Lifetime facts survive Copy local aliases and nested
local closures whose complete use remains in the proven scope; all other
fact-erasing flows reject. Macro expansion and control-flow checks apply the
same rules deterministically.

Checker-recognized ownership-transfer operations may consume a direct
non-Copy lambda without widening it to a reusable plain function value. The
safe thread-spawn surface is the current example: it separately validates the
direct lambda and transfers each permitted capture exactly once.

Nested arenas follow the same lifetime containment rule. A closure created in
an inner arena may capture an outer reference when the closure cannot outlive
the outer owner; leaving the inner arena is allowed only if the closure does not
also capture inner references or inner region-tagged owner values and the
remaining outer-scope uses are still proven non-escaping. A closure that captures
`(& inner T)` cannot escape the `with-arena inner` body.

```lisp test=ignore name=closure-reference-local-ok reason="illustrative reference-capturing closure; not a standalone program"
(define (read-ref [x : (& n i64)]) : i64
  0)

(define (closure-local-reference-ok [n : i64]) : i64
  (let [r : (& n i64) (& n)]
    (let [f : (-> i64) (lambda () (read-ref r))]
      (f))))
```

```lisp test=ignore name=closure-reference-return-reject reason="negative example for the reference-capturing closure checker"
(define (read-ref [x : (& n i64)]) : i64
  0)

(define (bad-return-reference-closure [n : i64]) : (-> i64)
  (let [r : (& n i64) (& n)]
    (lambda () (read-ref r))))
```

```lisp test=ignore name=closure-reference-store-reject reason="negative example for the reference-capturing closure checker"
(defstruct SavedCallback
  (run (-> i64)))

(define (read-ref [x : (& n i64)]) : i64
  0)

(define (bad-store-reference-closure [n : i64]) : SavedCallback
  (let [r : (& n i64) (& n)]
    (SavedCallback (lambda () (read-ref r)))))
```

```lisp test=ignore name=closure-reference-pass-unknown-reject reason="negative example for the reference-capturing closure checker"
(define (call-now [f : (-> i64)]) : i64
  (f))

(define (read-ref [x : (& n i64)]) : i64
  0)

(define (bad-pass-reference-closure [n : i64]) : i64
  (let [r : (& n i64) (& n)]
    (call-now (lambda () (read-ref r)))))
```

```lisp test=ignore name=closure-reference-nested-arena-ok reason="illustrative reference-capturing closure; not a standalone program"
(define (closure-nested-arena-outer-ref-ok) : i64
  (with-arena outer
    (let [text : String (int->string 42)]
      (let [view : (& outer str) (& outer text)]
        (with-arena inner
          (let [f : (-> i64) (lambda () (string-length view))]
            (f)))))))
```

```lisp test=ignore name=closure-reference-inner-arena-reject reason="negative example for the reference-capturing closure checker"
(define (bad-inner-arena-reference-closure) : (-> i64)
  (with-arena inner
    (let [text : String (int->string 42)]
      (let [view : (& inner str) (& inner text)]
        (lambda () (string-length view))))))
```

### 3.11 Owned `String`, borrowed `str`, and byte buffers

This section defines the source contract for text and binary data: owned
`String` with borrowed `str` views, and owned `ByteBuf` with borrowed `bytes`
views. Borrowing a `String` place produces a `(& lifetime str)` view, and
stdlib string helpers take borrowed-`str` inputs (for example `string-eq` and
`substring` in `stdlib/string.tl`).

UTF-8 validation is explicit: `stdlib.string_utf8.decode-at` decodes one
Unicode scalar at a checked byte offset, and `validate` checks the complete
input through that same decoder. Both borrow `str`, allocate no storage, and
return structured failures without replacement. The exact error kinds and
byte-offset contract are documented in [stdlib/string_utf8.tl](stdlib/string_utf8.tl).
This does not change the byte-sized `char`, byte indexing, or arbitrary-byte
`String`/`ByteBuf.to-string` contract.

The same module provides `decode-before`, `iterator` with `next`/`next-back`,
`count`, `boundary-at`, `slice-range`, `slice`, and `encode`. Scalars use
`UnicodeScalar.value : u32`; encoding rejects surrogates and values above
U+10FFFF even when the record was constructed directly. Checked iteration
yields an error once and becomes exhausted, without replacement. `count`,
`boundary-at`, and scalar-index slicing validate the complete input; scalar
indices count combining marks and NUL individually. Traversal, counting,
boundary/range computation, and encoding into caller-provided bytes allocate
nothing. `slice` returns a borrowed byte view with the existing two-word
process-lifetime view-header allocation; `slice-range` returns checked byte
bounds without that allocation. Ordinary length, indexing, slicing, search,
comparison, and formatting precision continue to operate on bytes without
implicit UTF-8 validation or replacement.

#### Source model

- `String` is the owned text value type. It is immutable, move-only, and may
  own active-arena storage or refer to static read-only literal bytes.
- `str` is a borrowed referent type, not a by-value type. A source program may
  write `str` only as the referent of an immutable reference:
  `(& lifetime str)`.
- Bare `str` in a parameter, return, local binding, global, field, enum
  payload, tuple element, or array element position is rejected.
- `(&mut lifetime str)` is rejected because strings are immutable. Mutable byte
  buffers use the `ByteBuf` / `bytes` family below rather than mutable `str`.
- String literals have type `String`. There is no static-borrowed string
  literal type and no implicit static lifetime.

Borrowing a `String` place produces a borrowed `str` reference:

```lisp test=ignore name=string-borrow-produces-str reason="illustrative borrowed str example; not a standalone program"
(define (text-len [text : (& input str)]) : i64
  (string-length text))

(define (borrow-owned-string [input : String]) : i64
  (let [view : (& input str) (& input)]
    (text-len view)))
```

The call-site auto-borrowing rule from section 3.10 applies to `String` places
through the same referent mapping, so a `String` argument place may satisfy a
parameter of type `(& lifetime str)`:

```lisp test=ignore name=string-auto-borrow-arg reason="illustrative borrowed str example; not a standalone program"
(define (text-len [text : (& input str)]) : i64
  (string-length text))

(define (auto-borrow-owned-string [input : String]) : i64
  (text-len input))
```

Bare `str` is rejected even when it appears to be used read-only:

```lisp test=ignore name=string-borrow-reject-bare-str reason="negative example for the borrowed str checker"
(define (bad-by-value-str [text : str]) : i64
  0)
```

Returned and stored borrowed string lifetimes use the lifetime-parameter rules
specified in section 3.10.1. Without a declared lifetime relationship,
returning or storing a borrowed `str` is rejected unless the checker can prove
the reference is purely local to the current lexical scope:

```lisp test=ignore name=string-borrow-reject-stored-returned reason="negative example: storing/returning a borrow without a proven lifetime relationship"
(defstruct SavedText
  (text (& input str)))

(define (bad-return-borrow [input : String]) : (& input str)
  (& input))
```

Arena escape checks apply to borrowed string views exactly like other
references. A borrowed view of a scoped-arena `String` cannot escape the scoped
arena:

```lisp test=ignore name=string-borrow-reject-arena-escape reason="negative example for the borrowed str checker"
(define (bad-scoped-text) : (& phase str)
  (with-arena phase
    (let [text : String (int->string 42)]
      (& phase text))))
```

Borrowing a `String` is non-consuming. Moving the owner while a borrowed view is
live is rejected by the move/borrow checker:

```lisp test=ignore name=string-borrow-reject-move-while-borrowed reason="negative example for the move and borrowed str checker"
(define (bad-move-while-borrowed [input : String]) : i64
  (let [view : (& input str) (& input)]
    (let [moved : String input]
      (string-length view))))
```

#### Mutable byte buffers and byte slices

Binary IO, FFI, and builder code share one byte-buffer family:

| Concept | Source spelling | Contract |
|---------|-----------------|----------|
| Owned mutable byte buffer | `ByteBuf` | Move-only aggregate handle owning active-arena byte storage with `len <= capacity`. |
| Immutable byte slice | `(& r bytes)` | Copyable immutable borrowed view over initialized bytes owned by `r`. |
| Mutable byte slice | `(&mut r bytes)` | Exclusive borrowed view over a fixed initialized byte range owned by `r`. |

`ByteBuf` is binary storage, not text. It has no encoding invariant and carries
no NUL terminator guarantee. It owns the initialized live range `[0, len)` and
may reserve additional capacity. Safe code cannot read spare capacity; helpers
that expose spare capacity for host reads or in-place initialization must either
initialize the newly exposed range before increasing `len`, or remain `unsafe`.

Construction, copy-in, growth, reserve, and conversion-to-owned-result helpers
allocate in the active arena. A `ByteBuf` created inside `(with-arena r ...)`
has type `(in r ByteBuf)` and cannot escape the scoped arena. Growing a buffer
may allocate a larger backing store in the same active arena and copy live bytes;
the old store stays allocated until its arena is reset or the process exits.
`ByteBuf` follows the move-only aggregate rules in section 4.7.2.

`bytes` is a borrowed referent like `str`, not a first-class value type. It
appears only behind `&` or `&mut`. An immutable `bytes` view permits reads only.
A mutable `bytes` view is exclusive and fixed-length: it may write existing
indices but cannot append, reserve, or change the owner's length. Direct
indexing, slicing, and mutation helpers for `ByteBuf`/`bytes` use the same
runtime bounds discipline as arrays and strings: negative or out-of-range
indices and invalid `[start, start + len)` slices trap through the ordinary
out-of-bounds path unless an API is explicitly named as checked/try-style.

The stdlib module `stdlib/byte_buf.tl` provides owned-buffer operations
(`byte_buf.push`, `byte_buf.to-string`, ...) and `bytes-*` helper names for
borrowed-slice operations. The semantic operations are:

- create an empty buffer or a buffer with capacity;
- inspect length/capacity and read initialized bytes;
- push, set, clear, and reserve through an owned `ByteBuf` place or a mutable
  reference to that owner;
- borrow the live range as `(& r bytes)` or `(&mut r bytes)`;
- copy from a `String`, `(& r str)`, or `(& r bytes)` into a fresh `ByteBuf`;
- copy a `ByteBuf` or `(& r bytes)` into a fresh active-arena `String`.

Conversions are explicit:

- `String` and `(& r str)` may be viewed as immutable `(& r bytes)` without
  copying because TypeLisp strings are byte strings. They never produce
  `(&mut r bytes)`.
- `String` / `str` to `ByteBuf` copies into new mutable active-arena storage.
- `ByteBuf` to `String` copies the live bytes into a new immutable active-arena
  `String`. There is no borrowed `str` view of mutable buffer storage.
- `ByteBuf` to `(& r bytes)` or `(&mut r bytes)` is a borrow of the live range
  with no copy. While an immutable view is live, mutation/growth through the
  owner is rejected. While a mutable view is live, any aliasing read, write,
  move, or growth of the owner is rejected by the borrow checker.

```lisp test=ignore name=bytebuf-borrow-surface reason="illustrative surface; import omitted"
(define (first-byte [view : (& input bytes)]) : u8
  (bytes-ref view 0))

(define (overwrite-first [view : (&mut input bytes)] [value : u8]) : unit
  (bytes-set! view 0 value))

(define (render-owned [buf : ByteBuf]) : String
  (to-string buf))
```

FFI and IO boundaries are explicit. Borrowed byte views are pointer/length
values in safe code, not raw pointers. Helpers that expose `(Ptr u8)` or
`(MutPtr u8)` from `bytes`/`ByteBuf` are raw-pointer escape hatches and must be
usable only in `unsafe` contexts or through APIs whose safety preconditions are
spelled out. The pointer is valid only for the lifetime of the borrow and only
while the owner is not grown, moved into an invalidating context, or invalidated
by arena reset/destroy.

C APIs that require NUL-terminated strings require an explicit NUL-terminated
copy such as the `ffi.c-string-*`/`ffi.cstr` family; neither `ByteBuf` nor
`bytes` implies trailing NUL, forbids interior NUL, or coerces to a C string
pointer. Binary IO helpers accept `(& r bytes)` for non-consuming writes,
return owned `ByteBuf` for allocated reads, and fill caller-provided
`ByteBuf`/`(&mut r bytes)` storage only under the exclusive mutable-borrow
rules.

`TextBuf` is intentionally separate. It is an append-oriented text builder over
owned or borrowed string chunks whose render operation materializes an immutable
`String`; it is not a random-access mutable byte buffer and must not become the
binary slice contract by accident. Generated vectors expose lifetime-scoped
native `(& owner (Slice T))` and `(&mut owner (Slice T))` collection views.
`bytes` is the
language-wide raw byte-slice referent for binary data and FFI/IO boundaries.

#### API classification

Stdlib and builtin text APIs use borrowed `str` for non-consuming text inputs
and owned `String` results for allocation sites.

| Category | Members | Ownership contract |
|----------|---------|--------------------|
| Non-consuming text inspection | Imported `stdlib/string.tl` helpers `string-length`, `string-ref`/`char-at`, `string-eq`/`string=?`, `string.>int`, and predicates such as `string-contains`, `string-contains-char`, and `is-string-prefix-at` | Accept borrowed `(& r str)` inputs and return scalars. They do not move or allocate text. |
| Text output and diagnostics | `format.args`, `format.format`, `format.write!`/`format.writeln!`, `io.print`/`io.println`, `io.eprint`/`io.eprintln`, `io.print-error`, `io.stdout-write`/`io.stderr-write`, `panic`/`error`, process stdin strings | `format.args` retains a borrow-checked plan without the combined text; `format.format` materializes one active-arena `String`. Writer and stdio format macros stream either the literal plan or retained Arguments without a combined String. Individual scalar conversions and fallback nominal `to-string` hooks may still allocate; direct `format-write` owner hooks need not. Diagnostic text accepts borrowed `(& r str)`, and raw output accepts borrowed `(& r bytes)`. Text-to-binary I/O conversion is explicit. |
| Active-arena owned string results | `arg`, `int->string`, `str-cat`/low-level concat primitives, `substring`/`string-slice`, stdlib trim/replacement helpers when they build text, env/path split/join helpers | Return owned `String` storage allocated in the active arena. Results created inside a scoped arena cannot escape that arena. |
| Borrowed string views | `substring-view`/`string-slice-view`, stdlib trim `*-view` helpers | Return `(& r str)` views tied to the input lifetime. Bounds traps match the owned-copy APIs. They do not copy bytes; a runtime helper may allocate fixed metadata for the view record, but it does not take ownership of or extend the backing bytes. |
| Caller-provided fallback/result values | `stdlib/string.tl` `string-replace` when no match is found, `stdlib/io.tl` `read-file-or` `ByteBuf` fallback paths; companion modules `stdlib/string_caller_result.tl` and `stdlib/io_caller_result.tl` | Preserve the caller-owned value instead of allocating. The I/O companion is an explicit binary-to-text materialization boundary for callers that need a borrowed textual fallback. |
| Mutable or binary byte storage | `ByteBuf`, `(& r bytes)`, `(&mut r bytes)`, `read-file`, `try-read-file`, `file-read-chunk`, `read-stdin-line`, `read-stdin-bytes`, `write-file`, append/write status helpers, `file-write`, `stdout-write`, `stderr-write` | Allocated reads return active-arena `ByteBuf`; non-consuming writes take borrowed `(& r bytes)`. Binary data is not modeled as `str`, and mutable byte views remain exclusive. |

#### ABI and lowering representation

`String` uses an aggregate-handle representation: a pointer-sized source value
points at a 16-byte string record containing `(data_ptr, length)`. The record
may describe static literal bytes or active-arena storage.

`(& lifetime str)` is a pointer-sized reference/provenance value whose referent
is an immutable 16-byte `(data_ptr, length)` string view. Borrowing a `String`
place may point the reference at the owned `String` record itself; borrowing a
substring/slice view may point at a runtime-created view record whose metadata
is stable independently of the active arena. The reference does not own, free,
or extend the lifetime of the bytes. Its lifetime is enforced only by the source
checker, and the runtime representation carries no NUL terminator guarantee.

Lowering may pass `(& lifetime str)` to runtime helpers using the same
pointer-sized reference slot shape as other immutable references. Runtime
helpers that read text must consume the view's pointer and length and must not
retain the view beyond the call unless a later API explicitly models that
stored lifetime.

`ByteBuf` uses an aggregate-handle representation analogous to other owned
runtime aggregates. Its inline storage is a pointer/length/capacity record. The
capacity is a source-level invariant, not permission for safe code to read
uninitialized bytes. `(& lifetime bytes)` and `(&mut lifetime bytes)` have the
borrowed Slice representation (see "Borrowed Slice referent"): an
allocation-free and drop-free 16-byte value, a data pointer followed by a
signed `i64` length, passed and returned as two integer-class words. Taking a
byte view never allocates and never creates a view record. Mutable byte views
carry exclusivity in the source checker; the runtime representation does not
retain aliasing state. The stdlib builds every byte view with the private
`__tl_bytes-view` / `__tl_bytes-mut-view` builtins, the checked subview of
`slice-view`/`slice-mut-view` over a u8 array, a `str` or a `bytes` source
that returns a byte view: an out-of-range request traps before any pointer is
formed, and the result borrows its source like a Slice subview.

---

## 4. Top-level forms

### 4.1 `(define name [: type] init)` — global variable

Declares a global variable with a typed or inferred initializer. Scalar constant
initializers can be emitted directly as static data. A fixed array `(Array T N)`
of a scalar `T` (an integer type, `f32`, `f64`, `bool` or `char`) whose
initializer is an `(array ...)` literal of N constants of `T`'s kind is static
data too: the global refers to writable storage holding the elements' exact
bits, with no startup copy, and element writes, borrowed writes and whole
assignment behave as for any fixed-array global. An element that is not such a
constant (a call, another global, or a cast that converts between integer and
float) keeps the runtime initializer. `String` and aggregate
initializers, including struct, enum, tuple, other fixed-array, and private
dynamic-buffer values, are lowered through generated runtime initializer
functions when static data emission is not sufficient. Those initializer
functions run before the selected `main`, in declaration order within a module
and after the initializers of the modules it imports.

An initializer that names another global, directly or through `ann`, `cast`,
an import alias or a generated module, reads that global's value like any
other by-value use, so only Copy globals qualify (see Global places in §4.7.2).
The value is read by a runtime initializer. A copy therefore does not observe
later mutation of the original, and never holds the original's address. A
function name used as a function value is the exception: it initializes the
global statically with that function's closure descriptor.

Global initializers are typechecked like ordinary expressions but must be
closed over top-level declarations that are safe to evaluate during global
initialization. Unsupported initializer forms are diagnosed rather than treated
as implicit runtime work.

Example:
```lisp test=check name=scalar-globals
(define answer : i64 42)
(define pi : f64 3.14)
(define flag : bool true)
```

### 4.2 `(define (name [param : type] ...) [metadata ...] [: ret_type] body...)` — function

Defines a named function.

- Parameters must be explicitly typed.
- Return type defaults to `unit` when omitted.
- `(:cold)` marks a function as rarely executed. Write it after the parameter
  list, alongside any other function metadata and before the optional return
  type. It takes no arguments and may appear only once. The compiler records
  the hint in IR and package interfaces without changing execution semantics.
- The body is one or more expressions. Multiple body expressions are evaluated
  as an implicit `begin`; the last expression provides the function result.
- The entry point is a function named `main` with return type `i64` or `unit`.
  An executable must define it. Nothing synthesizes a `main`: `build`, `run`
  and executable `compile` reject a program without one, before any code is
  emitted, with a diagnostic at its entry file. Code with no entry point is
  built as a library: a `staticlib` package, or `typelisp compile --no-entry`.
  Library, check, documentation, lint, format and no-entry (`--no-entry`,
  `--pic`) paths accept it and emit no entry symbol, and `typelisp test`
  supplies its own private harness entry.
- Recursion is supported.
- Varargs are **not** supported.

### 4.3 `extern` - external symbol

Declares an external symbol to link against. The function-head form writes fixed
parameters directly on the extern head and uses the return type after `:`; it is
a direct external function declaration. The bare-name form declares an external
data symbol whose value is loaded when the name is used. Native code-pointer
data and native code-pointer results require an explicit `CFunc` type. A plain
`(-> ...)` in either position is rejected with a migration diagnostic, because
ordinary TypeLisp functions and closure descriptors use a different runtime
representation. Direct extern functions still use their function-head syntax;
their code-pointer results must name `CFunc` explicitly.

External data is a writable storage place: `(set! name value)` stores a value
of the declared type, and `(unsafe (ptr-addr-of name))` returns a `(MutPtr T)`
to its storage for declared type `T`. Reads, writes and addresses all refer to
the same external linker symbol, including any `:symbol` override. The native
declaration must provide storage with the declared layout and permit any writes
performed by the program; TypeLisp does not infer C `const` qualification.

An explicit C function-pointer type is `(CFunc mode (-> argument-types... result-type))`.
Modes are `nullable`, `non-null`, `unsafe-nullable`, and `unsafe-non-null`.
These values are one-word C code addresses, distinct from ordinary function
values. Nullable values cannot be called. `(c-fn-check value)` evaluates its
operand once and returns the corresponding non-null type, retaining the exact
signature and unsafe-call effect. A null operand terminates with status 134 and
`tl: null C function pointer`; a non-null operand is returned unchanged. Checking
an already non-null value is permitted. Calling an unsafe mode still requires
an explicit `(unsafe ...)` at the call site.

`ptr-null?` can select a recovery branch before checked conversion; it does not
implicitly refine a variable's type. `c-fn-check` accepts exactly one typed C
function pointer, rejects ordinary functions and integers, and can be shadowed
by a source binding. Numeric `cast`, raw pointer casts and integer-to-pointer
conversion do not establish typed C callability.

The name is a TypeLisp identifier used for source lookup; it defaults to the
target C ABI and uses the local name as the external linker symbol unless
metadata overrides it.

```lisp test=ignore name=extern-function-head-varargs reason="requires native symbols"
(extern (printf [fmt : (Ptr u8)] ...) : i32 (:symbol "printf"))
(extern (sumf [count : i64] [value : ...f64]) : i32 (:symbol "sumf"))
```

In a function-head extern, bare `...` marks an open C varargs tail. A bracketed
parameter whose type is `...T` marks a typed C varargs tail; every variadic call
argument must typecheck as `T`. The marker must be final, and the fixed argument
count is derived from its position. The marker is not included in the declared
fixed function type. Varargs markers are valid only for direct function extern
declarations, not for bare external data values or raw function-pointer data
symbols.

Metadata appears outside the function head after the return type:

- `(:abi c)` selects the C ABI. Unknown ABI names are rejected.
- `(:symbol "exact_name")` supplies the external linker symbol independently of
  the local TypeLisp name.
- `(:link-lib "name")` adds a native library input for source `build`/`run`.
- `(:link-search "dir")` adds a native library search directory for source
  `build`/`run`.
- `(:link-arg "arg")` adds a raw linker argument for source `build`/`run`.

For bare-name external data declarations, metadata appears before the `:`:

```lisp test=ignore name=extern-value-and-function-pointer reason="requires native symbols"
(extern foreign-counter (:symbol "foreign_counter") : i64)
(extern foreign-add-ptr (:symbol "foreign_add_ptr") : (CFunc non-null (-> i64 i64)))
(define (main) : i64 (+ foreign-counter (foreign-add-ptr 35)))
```

Extern link metadata strings must be non-empty. Link metadata may be repeated.
Source `build`/`run` collects extern-owned link inputs from the source and its
imports, then merges explicit CLI `--link-lib`, `--link-search`, and
`--link-arg` inputs after metadata inputs. Exact duplicate values within each
input class are removed while preserving stable first-seen order.

External calls and `extern` declarations use the metadata symbol without the
`_tl_` TypeLisp function prefix. Symbol text is passed through the deterministic
assembler-safe encoder used by the backend, so unsupported symbol characters are
escaped consistently. Ordinary TypeLisp declarations use module-prefixed
`_tl_...` linker symbols.

Extern signatures may use backend-supported scalar values, `unit`, function
pointers, raw pointers, and pointer-sized TypeLisp runtime handles such as
`String`, private dynamic buffers, structs, and enums. Tuple values, fixed
arrays, references (including shared or mutable borrowed Slice references),
regions, and unsupported aggregate forms are rejected for extern parameters and
returns. A C-facing Slice contract must instead use an explicit `(Ptr T)` or
`(MutPtr T)` plus a scalar length; obtaining storage from an owner with
`__tl_array-data` or pointer casts is an `unsafe` operation. There is no raw
storage operation that extracts storage from a borrowed Slice itself.

Raw pointer signatures do not make the pointer safe: nullability, validity,
aliasing, lifetime, mutability, and target ABI correctness remain the caller and
callee's contract.

For function-head varargs declarations, the backend emits the extra platform
call setup needed by the C ABI: SysV x86_64 sets `%al` to the vector-register
argument count, and Windows x64 duplicates variadic floating-point register
arguments into the corresponding integer argument registers.

Example:
```lisp test=check name=extern-declaration
(extern (foreign-add [a : i64] [b : i64]) : i64)
```

```lisp test=ignore name=extern-link-metadata-declaration reason="requires native library fixture"
(extern (native-add [a : i64] [b : i64]) : i64 (:link-search "native/lib") (:link-lib "native_math"))
```

### 4.3.1 `(unsafe declaration)` - unsafe functions and externs

An unsafe declaration is written by wrapping exactly one function `define` or
`extern` declaration:

```lisp test=ignore name=unsafe-declaration-surface reason="demonstrates call-site gating"
(unsafe (define (raw-read [p : (Ptr i64)]) : i64
  (unsafe (ptr-read p))))

(unsafe (extern (foreign-write [arg0 : (MutPtr i64)] [arg1 : i64]) : unit))
```

The wrapper is declaration metadata, not a runtime expression. It is preserved
through module loading, package transformation, imports, aliases, macro
expansion, TLCI-backed generated declarations, and lowering. The declared name
may be used only as the immediate call target inside an explicit `(unsafe ...)`
expression. A safe direct call is rejected and names the callee. Any
first-class reference is also rejected, even inside `unsafe`, because assigning
the ordinary `(-> ...)` value would erase the checker-only unsafe-call effect.
This fail-closed rule covers inferred and annotated locals and globals,
branches, arguments and returns, assignment, aggregates, and captures. A
field or payload `(:cleanup ...)` hook, which the compiler calls implicitly,
cannot name an unsafe declaration either.

An unsafe function body is still checked as ordinary safe code unless the body
itself uses `(unsafe ...)`. The same safe boundary applies to a lambda body:
an outer unsafe context that constructs a lambda does not authorize operations
when the lambda runs later. A wrapper may safely expose an ordinary callable by
placing an explicit unsafe call in its own body. A local or later declaration
that shadows the same name does not inherit the unsafe marker.

```lisp test=ignore name=unsafe-declaration-call-and-value-boundary reason="contains an intentional rejection"
(unsafe (define (danger [x : i64]) : i64 x))

(define (direct [x : i64]) : i64
  (unsafe (danger x))) ; allowed

(define (leak) : (-> i64 i64)
  (unsafe danger)) ; rejected: unsafe effect would be erased
```

### 4.4 `(import module.path)` — modules and imports

Imports a module by its canonical dotted identity. Importing a module loads it
and, by default, binds a qualified module alias; it does not merge the module's
declarations into the local unqualified namespace. Members of an imported
module are reached through dotted qualified names (§4.4.3). The default alias
is the final segment of the imported module identity. If that alias would
collide with an existing module alias, the import is rejected unless the source
supplies an explicit alias: after `(import math.vector as vec)`, importing
`io.vector` requires a spelling such as `(import io.vector as io-vec)`.

The import forms are:

```lisp test=ignore name=module-import-final-syntax reason="import form overview"
(import stdlib.io)             ; binds alias `io`; use `io.write`
(import stdlib.io as io2)      ; binds alias `io2`; use `io2.write`
(import stdlib.io.*)           ; imports all items unqualified
(import stdlib.io.write)       ; imports item `write` unqualified
(import stdlib.io.write as w)  ; imports item `write` as `w`
```

`.*` and `.item` are the only ways to pull a module's items into the
unqualified namespace. `.*` imports every item and cannot combine with `as`.
`.item` imports one item and may combine with `as` to rename the local binding.
The resolver uses the longest dotted prefix that names a loadable module; if
exactly one segment remains, that segment is the selected item. The import is
rejected if more than one segment remains or if the remaining segment is not
declared by the resolved module.

Two unqualified imports, whether through `.*` or `.item`, that bring in the
same name are a namespace collision. The diagnostic names both module
identities and suggests alias-qualified access instead. A bare generated
module import `(import (macro args))` follows section 3.7 instead: its overlap
with another flat generated import is reported only on a value use, and the
importer's own declarations shadow its items. A type use of such an
overlapping name currently binds the first import's type instead of being
rejected (#11232). Prelude bare names and
deliberately retained prelude exceptions come
from the implicit prelude and are not affected by these import rules.

An imported module sees its own declarations, its own imports, the implicit
prelude and builtins. The entry module's declarations and unqualified imports
are not visible to it, so naming one is an unbound-name error. Type reflection
still reaches a cleanup function or hook of an entry-module type through the
type's owner, so a module generated for that type can call it. A reference that
`module-value-expr` or `module-hook` builds from `type-nominal-module` authority
and a plain spelling denotes that declaration, so no caller local or
macro-output binder captures it; `expr-var` of a reflected name stays hygienic
by name (output binder, then caller local, then the entry definition).

An unqualified import that binds a name the importing module declares at
module scope itself (a value, function, type, enum constructor or macro,
including one a module-scope generator emits) is the same kind of namespace
collision, whatever the declaration order and whether either binding is used.
The diagnostic is reported at the import, names the importing module, and
labels the local declaration; rename the import with `as`, rename the
declaration, or import the module and use qualified access:

```lisp test=check name=import-alias-beside-local-name
(import stdlib.byte_le.byte-le-byte as low-byte) ; `byte-le-byte` would collide
(define (byte-le-byte) : i64 40)
(define (main) : i64
  (+ (byte-le-byte) (cast (low-byte 258 0) : i64)))
```

A flat generated-module import such as `(import (vector.vector i64))` is not
such a collision: the importing module's own declarations shadow the names it
brings in, whatever the declaration order. Shadowing is per namespace, so a
local `defenum Vec` hides the generated type `Vec` while the generated
constructor `Vec` stays callable.

Multi-item selected imports are deferred in v1. Spellings such as
`(import stdlib.io :only (read write))` are reserved and rejected until a
follow-up specifies their shadowing and re-export rules.

Each module loads once per program: different import spellings that resolve to
the same module load one instance, and non-macro import cycles terminate
through that load-once rule rather than being rejected. Cycles through macro
tables are rejected; see §4.4.4.

String-path imports from earlier revisions are rejected. Filesystem strings
remain valid for include forms such as `include-str` and `include-bin`.

#### 4.4.1 Module identities

A module has a canonical identity independent of the source-path spelling that
loaded it. The canonical identity is a dotted identifier path such as
`stdlib.string`, `compiler.lower`, or `math.vector`. It is stable across
platform path separators and package-root spellings.

The dotted identity is the canonical module identity for files without an
explicit module declaration. An explicit `(module ident)` declaration overrides
the inferred identity for following declarations until another module boundary
appears.

Identity resolution maps a dotted identity to a source file:

- Identities under `stdlib.` resolve through the configured stdlib roots.
  Explicit `--stdlib-root <dir>` entries are searched first, then the optional
  `TYPELISP_STDLIB_ROOT` environment root, then the compiler's embedded stdlib.
  A module reachable from the importing module's own source tree takes
  precedence over configured stdlib roots and embedded modules. Stdlib roots
  serve only normal relative suffixes under the root; suffixes containing
  components such as `..` are not resolved through stdlib fallback.
- During a package build, an import whose leading segment is a dependency alias
  declared in the current `typelisp.pkg` resolves from that dependency's
  package root, and the resolved module must stay below that root. The
  dependency alias contributes to the loader identity, but an explicit
  `(module ...)` declaration inside the file remains the public source-level
  identity.
- Other identities resolve from the importing module's source tree, with
  identity segments mapping to path components relative to the importing
  file's directory.

The compiler-injected `stdlib.runtime` and `stdlib.core_macros` preludes are
resolved independently of an entry module's source tree. Explicit
`--stdlib-root` entries take precedence, followed by `TYPELISP_STDLIB_ROOT` and
the embedded stdlib payload. The fixed `stdlib/<name>.tl` disk spelling is only
a compatibility fallback when the embedded payload does not contain that
prelude. Regardless of the physical source selected, these preludes retain
their canonical `stdlib.*` module and path identities.

Every other `stdlib.*` module resolved through a stdlib root gets the same
treatment. Its module identity, its symbol names and its emitted source
locations (abort messages, debug line tables) name `stdlib/<suffix>`, exactly
as the embedded payload's copy would, wherever the root lies relative to the
working directory. Compiler diagnostics still name the physical file. Modules
imported by any other identity, including files under package roots and
modules found through a search root such as `--stdlib-root src`, keep
identities derived from their normalized source path. That path is taken
relative to the entry file's directory when the file lies below it, and is
used whole otherwise, so two distinct files never share an identity. If two
different files resolve for the same stdlib suffix in one compile, neither is
renamed, and both keep their path-derived identities.

#### 4.4.2 Default visibility

Every top-level item of a module is visible to any module that imports it.
There is no export declaration and no private/public distinction: all of the
following are reachable through a qualified name from any importing module, and
remain in separate namespaces.

- Values: function `define`s, variable `define`s, and TypeLisp declarations for
  `extern`s.
- Types: enum and struct type names.
- Macros: top-level `defmacro` declarations. Macros live in a separate
  compile-time namespace and are looked up only while expanding expression
  heads, so a macro and a value may share a spelling.
- Enum variant constructors and struct constructors/field accessors.

Cross-module access therefore requires only that the item exist and that the
referencing module import (or be) the defining module. A missing member, or a
namespace mismatch such as using a value-qualified name where a type is
required, is still a source-located error; there is no separate
private/exported check. An `(export ...)` form is not a recognized declaration.

Visibility grants read access, not write authority. The module that declares
a global owns every write to it. In any other module, a write-capable place
operation whose place is rooted at that global is rejected once the root
resolves to its declaration, however the name is spelled (alias-qualified,
full canonical path, selected item with or without `as`, or `.*`), and even
inside `unsafe`. The rule covers `set!` of the global or of any field, tuple
element, array element, or `deref` projection reached from it (§5.10),
`replace!` (§5.10.1), and `&mut` borrows (§3.10), including one passed to a
helper. The diagnostic names the global and its defining module.
Reading the global and taking shared borrows remain allowed, and a local or
parameter that shadows an imported name is an ordinary local place. A module
that intends others to change its state exposes a function that performs the
write. Raw-pointer operations inside `unsafe` keep their own rules.

Macro expansion does not carry write authority: expanded code is checked as
code of the module it expands into. A macro from module A expanded in module B
cannot write A's globals directly, whether the write is part of its template
or syntax the caller passed in, but it may call a function that A defines to
perform the write. The same macro expanded inside A may write them.

```lisp test=ignore name=module-global-write-authority reason="multi-file example"
;; counter.tl
(define count : i64 0)
(define (bump!) : unit (set! count (+ count 1)))

;; main.tl
(import counter)
(define (main) : i64
  (begin
    (counter.bump!)           ; ok: the owner performs the write
    ;; (set! counter.count 5) ; error: only module `counter` may write `count`
    counter.count))           ; ok: reading is allowed
```

```lisp test=ignore name=module-default-visibility reason="module identity example"
;; geometry.tl, imported with `(import geometry)`.
(defstruct Point
  (x i64)
  (y i64))
;; No export form: `Point`, its constructor, and its fields are all reachable as
;; `geometry.Point`, `(geometry.Point x y)`, and `p.x` from any
;; module that imports `geometry`.
```

#### 4.4.3 Qualified lookup

Qualified source names use `.`: `alias.name` for one alias segment and
`module.path.name` for a full canonical module path. Full canonical paths are
accepted only when that module identity has been imported in the current module
or when the use appears inside the same module. Unqualified lookup searches only
local declarations and local bindings. It does not search imported modules,
except the items of `.*` and `.item` imports (§4.4). An unqualified enum variant
name therefore sees the current module's enums and those imported with `.*`;
it reaches any other enum only through an expected enum type (§3.5.1), never by
searching the loaded modules.
Slash-qualified source names such as `alias/name` are rejected; `/` is the
ordinary division operator.

In expression and place contexts, a dotted name whose leading segment is a
local binding takes projection precedence over qualified module lookup. For
example, `data.value` projects `value` when `data` is a local binding, even if
`data` is also an imported module alias. Otherwise an existing fully qualified
value wins; if none exists, a visible ordinary global leading segment also
selects projection. Remaining names follow the qualified lookup rules below.

Qualified lookup applies to:

- Values: `(vec.dot a b)`, `config.default-timeout`.
- Types: `[p : geometry.Point]`.
- Enum variants and patterns: `(json.Some value)` and `[(json.Err e) ...]`.
- Struct constructors: `(geometry.Point 3 4)`.
- Struct fields: `p.x` resolves `x` through the receiver's struct type; fields
  of an imported struct are reachable from any importing module.
- Macros: `(bool.and2 a b)` resolves `and2` in the imported module's macro
  namespace during expansion.
- Generated declarations: generated family keys include the generator module
  identity plus the generated declaration identity.

Missing module aliases, ambiguous aliases, missing qualified members, and using
a value-qualified name where a type is required are source-located errors.

Example with colliding local names:

```lisp test=ignore name=qualified-colliding-modules reason="multi-file example"
;; left.tl
(define same : i64 20)
(define (get) : i64 same)

;; right.tl
(define same : i64 22)
(define (get) : i64 same)

;; main.tl
(import left)
(import right)
(define (main) : i64 (+ (left.get) (right.get)))
```

#### 4.4.4 Macro import and expansion ordering

Macro-bearing modules use the same module identities and resolution rules as
ordinary imports (sections 4.4 and 4.4.1); there is no separate macro search
path.

The compile driver loads `stdlib.core_macros` as an implicit macro prelude.
Bare `when`, `unless`, `and`, `or`, scalar `for`, `any?`, `all?`, `+=`, `-=`,
and bracket-arm `cond` resolve to the prelude macros of `stdlib.core_macros`
unless a local or imported macro with the same name takes precedence. The core `cond` surface is
`(cond [test expr ...] ... [else fallback ...])`; flat
`(cond test expr ... fallback)` calls are rejected. The module can also be
imported explicitly, for example `(import stdlib.core_macros as core)`, and its
macros called through the alias: `core.when`, `core.unless`, `core.and`,
`core.or`, `core.cond`, `core.for`, `core.any?`, `core.all?`, `core.+=`, and
`core.-=`.

Before expanding a module's non-import forms, the loader collects its import
declarations, recursively loads imported modules, and builds the imported macro
namespace from each dependency's macro declarations. Imported macros are then
available for the entire expansion of the importing module through qualified
names such as `bool.and2`; the imported macro's typed signature is used for
call-site checking, and operand expressions are not evaluated before expansion.

Local macros are module-scope declarations. A local `defmacro` is available to
all non-import forms in its module after imports and generated declarations
have been processed, regardless of whether the call appears before or after the
declaration. Local macros may call imported macros and any local macro in the
same module; recursive expansion is bounded by the macro expansion depth limit
and rejected with a source-located diagnostic.

Imported-macro tables are complete after the imported module's own imports and
local macro declarations have been collected. A cycle that requires a macro
from a module whose macro table is still being built is rejected. Non-macro
import cycles keep the load-once behavior described in section 4.4.

Required diagnostics:

- Missing macro: a qualified macro head names an imported module but that
  module declares no macro of that name.
- Duplicate macro: two distinct macro declarations share the same
  `(module, macro-name)` identity.
- Recursive macro expansion: expanding a macro reaches the implementation's
  deterministic depth limit, typically because macros expand to each other in a
  cycle.

Cross-module macro use:

```lisp test=ignore name=module-imported-macro-use reason="multi-file example"
;; bool-macros.tl
(defmacro (and2 [lhs : bool] [rhs : bool]) : bool
  (expr-if lhs rhs (expr-bool false)))

;; main.tl
(import bool-macros as bool)
(define (main) : i64
  (if (bool.and2 true true) 0 1))
```

No export form is involved: every macro is visible to importers (§4.4.2).

Forward local macro use:

```lisp test=ignore name=module-forward-local-macro-use reason="macro ordering example"
(define eager : bool (late true)) ; accepted: local macros are module-scope

(defmacro (late [value : bool]) : bool
  value)
```

#### 4.4.5 TypeLisp linker symbols

The TypeLisp declaration identity used by lowering and backend symbol emission
is `(canonical-module-identity, declaration-identity)`. User TypeLisp linker
symbols are deterministic assembler-safe encodings of both parts, with one
special entry rule: the selected entry declaration named `main` emits the host
entry symbol `main`, while any other declaration named `main` receives a normal
module-prefixed TypeLisp symbol.

Exact external FFI linker names are defined by `extern` metadata, not by this
module model. `extern` declarations keep a TypeLisp declaration identity for
lookup and visibility, while backend calls use the declaration's exact external
symbol. Runtime helper symbols and backend-local labels are likewise outside
module-prefixing and must not be accidentally rewritten as user declarations.

#### 4.4.6 `(include-str name "path")` — embed a text file

Embeds the UTF-8 text contents of `path` as a string-valued global `name`,
equivalent to writing `(define name : String "…")` with the file's exact bytes
as a string literal. This is a module-loader directive, not a runtime
operation: the loader reads the file and expands the directive into an ordinary
string-valued `define` before typechecking, lowering, and codegen, so later
stages only ever see a normal global.

- Text-only: the file is read as UTF-8 source payload. Use `include-bin` for
  arbitrary binary payloads.
- Malformed UTF-8 is rejected with its byte offset and a source location in
  the included file; the diagnostic retains the requested path and importer.
  Valid contents, including NUL, combining marks and supplementary scalars,
  are embedded without normalization or any other byte change.
- `path` is a string file path: relative paths resolve from the including
  file's directory, and `stdlib/...` paths use the stdlib-root and
  embedded-stdlib precedence of §4.4.1, including the rejection of
  parent-escape (`..`) suffixes through stdlib fallback. The included file is
  read as raw text — it is not parsed as a module, runs no imports or tests,
  and does not participate in import deduplication.
- An include failure reports both the including file and the requested path.

#### 4.4.7 `(include-bin name "path")` - embed a binary file

Embeds the exact byte contents of `path` as a global
`name : (__tl_dyn-array u8)`. This is the binary sibling of `include-str`: the
module loader resolves and reads
the file during compilation, then expands the directive into a generated global
definition before typechecking, lowering, and codegen.

- Bytes are embedded exactly as read, including NUL bytes, bytes above 127, and
  trailing newlines. There is no UTF-8 decoding, escaping, or source parsing.
- `path` resolution and failure diagnostics are the same as `include-str`.
- The representation is a process-global byte-buffer header pointing at
  writable static data; no startup copy is required. Because the surface type
  is mutable, writes mutate the global static payload for the process; treat
  included payloads as read-only unless that shared mutation is intended.

The compiler-owned `(include-str-lzss name "path")` form is the compressed
runtime-static sibling of `include-str` and `include-bin`. It uses the same
explicit input and path-resolution rules, deterministically LZ77-compresses
the file's bytes at the loader boundary, and defines an opaque static
`name : (__tl_dyn-array u8)`. The bounded binary-data payload starts with the
compiler-owned `__typelisp_embedded_stdlib_tlss_v3__` marker, the decimal
uncompressed byte length and a newline, followed by one token stream, most
significant bit first and zero-padded to a byte. A token is a symbol of the
literal-context model for the current output position: byte values are
literals, and four further symbols start a match with a new distance or with
repeat distance 0..3, or a repeat-0 match of length one; a match carries a
length symbol and its extra bits, plus a distance bucket and its extra bits for
a new distance. The model is 16 literal contexts (a fixed eight-way class of
the previous output byte times the low bit of the output position), one length
ladder and four distance ladders, each Canonical Huffman code limited to 15
bits. The code lengths are part of the compiler, so a payload carries no
tables, and the trained model only affects the ratio: any input stays
decodable. A compiler built by a previous release carries the earlier v1/v2
envelopes, so the decoder also reads those until that release is superseded;
this compiler only writes v3.

- A `path` that does not end in `.tl` is compressed exactly. Like
  `include-bin`, and unlike `include-str`, the input is never decoded or
  validated as text, so binary payloads round-trip exactly.
- A `path` ending in `.tl` is a TypeLisp source. Before compression, each
  top-level inline test is replaced by the line breaks it contained: every
  `(test ...)` form, and every `(cfg test BODY)` form with exactly one body.
  Each prose comment outside those forms keeps only its first `;`, so every
  line still reads as a comment, a doc comment or code. Doc comments (`;:` and
  `;#`) and `name:` directive comments such as `lint-allow:` are kept whole,
  and so is every comment inside a kept `(cfg test ...)` form. Every other
  byte is kept, so each remaining form keeps its line and column. Strings,
  character literals and comments follow the lexer's rules, and a source the
  lexer would reject, or whose brackets do not balance, is compressed
  unchanged.
- When the including module `m.tl` has a sibling file `m.tlsd`, a `.tl` path is
  compressed after that file's bytes as a preset window: matches may reach
  into the window, and the first byte's literal context is the window's last
  byte. Such a payload writes `+` between its decimal length and the newline,
  and decodes only after that same window. The compiler's embedded stdlib
  sources share one such dictionary, trained over all of them and embedded
  once as its own payload.

This form exists for compiler-owned payload tables: the compiler embeds its
stdlib source table through it. The embedded stdlib therefore carries no
inline tests; those compile only under `--cfg test` from the repository
sources (#8713). It carries no prose comment text either (#8659). The stdlib comptime image is
embedded with `include-bin` instead, as a compiler-owned catalog envelope
(`__typelisp_embedded_stdlib_tlci_v4__`): a header with the total raw length,
index end, frame count, index hash, stream length and group count; one stored
model in the same code-lengths form as the fixed model; a group table of 32-byte
records; an index of 80-byte frame records with names, each ending with the
SHA-256 of its expanded frame so a `.tli` macro handle's image identity is read
without expanding the frame; and one token stream that
expands to every frame's `.tlci` bytes back to back. Frame zero is its own group
and the rest come sixteen at a time, so a reader expands only the group holding
the frame it needs: a plain compile expands the surface frame alone, and a group
is one window, so a match may reach into the frames before it but never across
groups. A reader first expands only the prefix of the group that ends at the
frame it needs, and the whole group once a later frame lies past that prefix.
The decoded group belongs to the compile that asked for it and is
released with it; `inspect embedded:stdlib.tlci` expands every group and
re-aggregates the frames into the canonical `.tlci` image.

#### 4.4.8 `(include-str-comptime name "path")` - compile-time text input

Reads the exact text contents of `path` and defines a zero-argument macro
`name`. Calling `(name)` expands to a string literal containing those bytes.
The text is available to macro CTFE but has no runtime global and is not
embedded in generated code unless a macro explicitly emits it.

Path resolution, raw-text handling, and diagnostics are the same as
`include-str`. A common declaration-macro pattern is to inspect the expanded
literal with `comptime.expr-string-value`, transform its bytes at compile time,
and emit the result with `comptime.expr-binary-data`.

`comptime.expr-binary-data(bytes)` constructs an opaque expression of type
`(__tl_dyn-array u8)` from a compile-time `String`. It lowers directly to static
binary data; the bytes are not represented as source syntax or an array literal.

#### 4.4.9 `(cfg predicate declaration)` - conditional compilation

`cfg` conditionally includes source forms before normal declaration parsing and
import resolution. A top-level declaration may be wrapped as
`(cfg predicate declaration)`: if `predicate` is true, `declaration` is parsed
in place; if it is false, the declaration is skipped.

Predicates are inspired by Rust `cfg`:

- `name` is true when the compiler command enabled `--cfg name`.
- `(all predicate...)` is true when every operand is true; with no operands it
  is true.
- `(any predicate...)` is true when any operand is true; with no operands it is
  false.
- `(not predicate)` negates exactly one predicate.

In addition to explicit `--cfg` names, the compiler enables target OS
predicates from the selected backend target. `linux-x86_64` enables `linux`,
`unix`, `target-linux`, and `os-linux`. `windows-x86_64` enables `windows`,
`target-windows`, and `os-windows`. These names are available to both top-level
and expression-level `cfg` forms, including imports.

Inactive branches must still be lexically valid S-expressions, but they are not
parsed as TypeLisp declarations or expressions. This supports stage and
platform conditionals where one compilation can see declarations that another
must skip.

Expression lists may also contain `(cfg predicate expr)` forms. A false
expression-list cfg is omitted. In required expression position, `(cfg
predicate then-expr)` evaluates to `unit` when the predicate is false; `(cfg
predicate then-expr else-expr)` parses only the selected expression.

### 4.5 `(test name [metadata...] body...)` - inline test item

Declares a source-owned inline test. The name is an identifier. The body must
contain one or more expressions; multiple expressions are sequenced like
`begin`. Metadata forms, when present, must immediately follow the name:

- `(:ignore "reason")` marks a test ignored. The reason must be a non-empty
  string.
- `(:slow)` marks a slow test.
- `(:timeout-ms N)` overrides the process-mode case deadline. `N` is a positive
  signed 64-bit decimal integer.
- `(:should-fail "reason")` requires a non-empty rationale and a completed
  assertion failure. The runner reports the rationale and assertion diagnostics.
  An unexpected pass, timeout, abnormal exit, or output-limit failure still
  fails the test.

Each key may appear at most once. Unknown keys, malformed values, and metadata
after the first body expression are errors. Ignored and slow may be combined;
an ignored test remains ignored until `--include-ignored`, after which its slow
state still requires `--include-slow`.

Production commands (`check`, `compile`, `build`, and `run`) type-check inline
tests owned by the explicitly named source. Package `check` and `build` check
inline tests and doctests in package-owned modules reachable from the package
entry. `typelisp test` and `typelisp test --check` check inline tests in all
discovered package sources, including modules outside the entry's import
closure. Inline-test preflight enables the `test` cfg predicate, so source-local fixture
declarations can be written as `(cfg test ...)`; ordinary production loading
leaves them inactive. `test` items and test-only helper declarations are
dropped before production lowering and codegen, so valid inline tests cannot
change emitted assembly. For a single-file command, imports provide runtime
declarations and inline-test preflight stays scoped to the named source.

`typelisp test <file.tl>` loads the import graph and compiles a reusable
executable containing the source-owned test wrappers. The default
`--isolation process` runs each selected case in an owned child process tree.
The runner reports abnormal exits and timeouts against the selected case and
continues. `--fail-fast` stops after the first unexpected failure. The summary
includes passed, failed, expected-failed, ignored, slow-skipped, timed-out,
not-run, and total counts. `--check` type-checks selected wrappers and metadata
without starting a test process.

`--timeout-ms N` sets the default case deadline (60000 ms). A declaration
override takes precedence. When `--suite-timeout-ms N` is supplied, the
remaining invocation budget also bounds each case. Both options accept
positive signed 64-bit decimal integers. Each child's stdout and stderr
have independent 1 MiB capture limits, and assertion messages have a bounded
private result channel. `--show-output failures|all|none` controls captured
stdout and stderr. Assertion and runner diagnostics have their own reporting
path.

`--jobs <auto|N>` bounds the number of concurrently running test processes
(default 1; `N` is 1 to 64). The runner first compiles and stages every
selected source, then schedules cases. A compile or staging error in any
source stops the invocation before any case runs. Results, summaries, and
exit codes are rendered in selection order and do not depend on the job
count or completion order. `auto` uses the host worker count, capped at 4 on
Linux and 1 on Windows; every job count is further capped by the number of
runnable cases. `--jobs` greater than 1 with `--isolation in-process` is
rejected when more than one case is runnable. Staging is limited to 2048
executables and 2 GiB of staged artifacts on Linux (1 GiB on Windows).
With `--fail-fast` and more than one job, cases launch in waves of the job
count; the wave containing the first unexpected failure finishes and no
further wave starts, so passed and not-run counts can differ from `--jobs 1`.
Package integration programs run through the same scheduler and are subject
to the case deadline, `--suite-timeout-ms`, and the 1 MiB capture limits.
`--verbose` reports the effective job count and staging usage.

Every selected case yields one result with status `pass`, `fail`,
`should-fail`, `ignored`, `slow-skipped`, `crash` (the child ended without a
completion record), `timeout`, `spawn-error` (the runner could not start or
observe the child), or `not-run` (fail-fast, suite budget, or an earlier
failure of the source). The human output, `--message-format json`, and
`--junit` read that same result. With `--message-format json`, stdout carries
the schema-1 test records described in `docs/cli-events.md`; human progress
and the children's streams go to stderr. `--junit <path>` additionally writes
a JUnit XML report: one `testsuite` per source and one `testcase` per
discovered case in selection order, so the report and the event order do not
depend on `--jobs` or completion order. `failure` marks `fail`; `error`
marks `crash`, `timeout`, and `spawn-error`; `skipped` marks `ignored`,
`slow-skipped`, and `not-run`. A `should-fail` case passes. Each case carries
`typelisp.ordinal` and `typelisp.status` properties. Times are decimal
seconds with millisecond precision. Text that XML 1.0 cannot carry exactly
(invalid UTF-8, NUL, other control characters) makes `system-out`,
`system-err`, or the failure body RFC 4648 base64, and a
`typelisp.system-out.encoding`, `typelisp.system-err.encoding`, or
`typelisp.failure.encoding` property is set to `base64`. Attribute values
replace such characters with U+FFFD. `system-out` and `system-err` appear
only for cases whose output the effective `--show-output` policy shows
(failed cases by default), so the report never retains passing cases'
output. The report is written to a sibling temporary file and atomically
renamed over the path. A write or rename failure removes the temporary and
fails the command. The report is published after every other part of the
command, including the event stream, has finished; a command that exits
nonzero without a failed case, including one that fails before any case is
discovered, adds one `error` case named `typelisp test` carrying the exit
status.

`--isolation in-process` runs all selected tests from a source in a single
child. A hard failure ends that source's run. This mode uses the suite
deadline and reports captured streams for the source together. Per-case
deadlines require process isolation. Both modes use an empty argument tail
and inherit the caller's environment, stdin, and working directory. Assertion
helpers abort outside a generated test harness.

`typelisp test --filter <substring>` selects inline-test names containing the
case-sensitive substring. In package mode the same filter selects integration
test paths. `--exact <name>` instead requires equality with the complete test
name, or with the complete normalized integration path in package mode;
`--filter` and `--exact` are mutually exclusive. `typelisp test --list` prints
the selected names, declaration locations, run/ignored/slow-skipped state, and
ignore reasons without compiling or running a harness; it may be combined with
either selector but not `--check`.

Before running or checking package test harnesses, package-mode `typelisp test`
checks the manifest entry's production import closure with the same target and
user cfgs as package `check`/`build`, without the automatic `test` cfg. This
preflight also runs when no tests exist or a selector matches no tests; a
production error fails the command before any harness runs. Discovered
package-owned inline tests are checked by their harnesses. Disconnected
production modules without inline tests remain outside the checked entry
closure, as with package `check`/`build`. `--list` only lists tests and does not
perform the production preflight.

`--backend-mode scalar|sse2|avx2|avx512` selects one code-generation mode for every
harness of the invocation: a source file, each `--batch` entry, package inline
tests, and package integration tests. The default follows the [command defaults table](#command-defaults). A SIMD request
lowers and emits that mode as one selection and never falls back to scalar, so
`(program-count)` and the other lane identity forms observe the requested gang
shape. `--check` and `--list` accept every mode on every host because they
execute nothing. A run in `avx2` or `avx512` first requires the host CPU and
operating system to execute that ISA (`stdlib.cpu` `runs-avx2?` and
`runs-avx512?`, the latter meaning AVX-512 F, BW, and DQ); otherwise the
command prints `test: backend mode <mode> cannot run on this host` and exits
`1` before compiling any harness. An unknown spelling is the separate
diagnostic `test: unknown backend mode <value>`.

Repeatable `--cfg <name>` values compose with the automatic `test` and target
cfg predicates used while loading and type-checking. `--shuffle` applies a
portable xorshift64/Fisher-Yates permutation after inline name filtering and
skip classification. The command prints the unsigned 64-bit decimal seed
before listing or execution. `--seed <u64>` requires `--shuffle` and exactly
replays the order; without `--seed`, system entropy supplies and prints a seed.
Without `--shuffle`, declaration/discovery order remains unchanged. The
portable permutation initializes its 64-bit state as `seed xor
1469598103934665603`, replaces an all-zero xorshift state with
`88172645463325252`, then applies `x ^= x << 13`, `x ^= x >> 7`, and `x ^= x <<
17` with modulo-2^64 arithmetic for each descending Fisher-Yates draw. The draw
index is `x % (i + 1)`. As a golden fixture, seed `42` permutes five declaration
positions `[0, 1, 2, 3, 4]` to `[3, 0, 2, 4, 1]`. Absolute source paths never
enter the state, so replay is independent of host path syntax. Package
integration paths are selected before their vector is shuffled.

Example:
```lisp test=check name=inline-test-declaration
(import stdlib.io)

(define (inc [x : i64]) : i64 (+ x 1))

(test inc-basic
  (if (= (inc 41) 42)
    unit
    (io.panic "inc result")))
```

### 4.6 `typelisp.pkg` — local package manifest

`typelisp.pkg` is an S-expression package manifest for local builds:

```lisp test=ignore name=package-manifest reason="manifest file, not TypeLisp source"
(package
  (name "my-app")
  (version "0.1.0")
  (kind bin)
  (dependencies
    (math "../math")
    (lint (github "JoNil-Botta/typelisp-lint" (rev "0123456789abcdef0123456789abcdef01234567")))))
```

- `name` and `version` are required string fields.
- `kind` is optional: `bin` (native executable) or `staticlib` (static
  archive), as symbols or strings; `lib` is accepted as an alias for
  `staticlib`.
- `entry` is optional and resolved relative to the manifest directory. It
  defaults to `src/main.tl` for `bin` packages and `src/lib.tl` for `staticlib`
  packages; an explicit `entry` string overrides the convention default.
- When both `kind` and `entry` are omitted from a disk-backed manifest, package
  loading inspects the manifest directory: only `src/main.tl` present selects
  `bin`, only `src/lib.tl` present selects `staticlib`, and both or neither
  present is a diagnostic requiring an explicit `kind` or `entry`. A manifest
  parsed without filesystem context defaults to `bin`.
- `dependencies` is optional for `bin` packages. Each entry has an alias
  symbol and either a string root path,
  `(alias "relative/or/absolute/path")`, or a GitHub shorthand source,
  `(alias (github "owner/repo" (rev "0123456789abcdef0123456789abcdef01234567")))`. A `staticlib` package must
  not declare normal TypeLisp package dependencies. Its manifest is rejected
  at the first normal dependency alias, before any path or Git source is
  resolved, fetched, built, or loaded. The diagnostic names the library and
  alias and directs the author to declare the dependency in the consuming
  executable, remove or combine the library dependency, or use `link` for
  native inputs.
- A dependency source may be followed by at most one `(context test)` and at
  most one non-empty `(targets target...)` qualifier, in either order:
  `(kit "../kit" (context test))`,
  `(io "../io" (targets linux-x86_64))`. Omitting both is the canonical
  normal, all-target dependency. `test` is the only context; `(context
  normal)` and a `targets` list naming both `linux-x86_64` and
  `windows-x86_64` spell the default and are rejected as non-canonical, as are
  repeated qualifiers or targets, unknown contexts, targets or qualifiers, and
  an empty target list. An alias still names exactly one source. Targets are
  TypeLisp targets selected by `--target` or the manifest, never the host.
  Test activation is unrelated to `cfg test` and to the `dev` profile, which
  never activates dependencies. Native `link` scopes are separate.
- Commands select their active direct dependencies from the declarations
  before any path, lock, cache, or Git work. A dependency whose target does
  not match the requested target, or a test-only dependency outside test
  material, is never resolved, fetched, built, cataloged, or linked. The
  normal view holds normal dependencies; the test view adds test-only ones.
  Production emission (`build`/`run` objects, archives, public `tli`/`tlci`,
  catalogs, link inputs, and artifact freshness) and plain `doc` use the
  normal view. `test`, `test --check`, and `doc --test` use the test view.
  `check` checks the entry against the normal view and inline tests and
  doctests against the test view. `build` validates the root's inline tests
  and doctests against the test view, so it also builds test-only
  dependencies, but they never enter the root's production artifacts.
  `lint` resolves package imports in the test view. Package workers receive
  the exact active dependencies with their activation and the selected
  context. A `staticlib` may declare test-only dependencies for its own
  validation as a command root; when another package acquires it, those
  declarations are ignored and its test material is not validated there.
- GitHub shorthand also accepts `github.com/owner/repo` addresses. It requires
  exactly one non-empty `rev`, `tag`, or `branch` string pin. A `rev` must be
  a full lowercase hexadecimal object ID (40 digits for SHA-1, or 64 for
  SHA-256); abbreviations and ref names require `tag` or `branch` instead.
  It normalizes to
  a git remote URL with a pin fragment such as
  `https://github.com/owner/repo.git#rev=0123456789abcdef0123456789abcdef01234567`.
- Dependency aliases use the same character rules as package names: ASCII
  letters, digits, `-`, and `_`. Duplicate aliases are rejected.
- Relative dependency paths are resolved relative to the manifest directory;
  absolute dependency paths are used as written. Remote dependencies resolve
  through `typelisp.lock` and the package cache before falling back to `git`;
  resolved commits are recorded as deterministic lock entries. The lock is
  complete: every declared remote dependency has an entry, whether or not the
  command, dependency context, or target activates it. `--locked` compares the
  whole declared contract with the lock before any cache, source, or Git work
  and never rewrites `typelisp.lock`; missing, stale, or extra entries fail,
  including entries of inactive dependencies. `--update-lock` refreshes every
  remote pin and rewrites `typelisp.lock` without reading the existing file.
  Only active remote dependencies are fetched, checked out, or built. An
  inactive dependency keeps its matching entry; a missing or refreshed one
  records its `rev` pin directly or resolves its tag or branch with
  `git ls-remote` alone, never creating a checkout or cache entry.
- Every package consumer (`build`, `run`, `check`, `test`, `doc`, `lint`,
  `config show`, and `fetch`) applies one package policy with three
  independent axes, and passes it unchanged to its dependency and graph
  workers. The lock axis is default, `--locked`, or `--update-lock`. The
  network axis is online or `--offline`: an offline command runs no remote Git
  operation (`clone` or `ls-remote`). It uses only locally provable pins (a
  `rev`, or a matching lock entry; `--offline --update-lock` reads no lock, so
  only `rev` pins) and verified existing cache entries. An unprovable tag or
  branch fails with E0404; a missing (E0409) or corrupt (E0410) entry fails
  without repair, naming the alias, exact commit, and entry path and never the
  remote URL. A lock is written only when every row is provable, so a failure
  publishes nothing. The source axis is mutable or `--frozen`, and `--frozen`
  is `--locked` plus `--offline`: it creates, populates, repairs,
  quarantines, or restores nothing in the package cache and creates no guard
  or lease (it locks the entry's existing guard and lease files). Admission
  verification always runs. Build outputs are still written to their normal
  roots. A repeated flag, `--frozen` with `--locked` or `--offline`, and
  `--update-lock` with `--locked` or `--frozen` are rejected before any
  manifest, lock, cache, or Git I/O.
- `typelisp fetch [--manifest-path <file>] [--target <target>]
  [--dependency-context normal|test]` resolves the root's active remote
  dependencies under that policy, publishes verified exact sources to the
  package cache, and maintains the lock as the policy permits. The context
  defaults to `test`, a superset of `normal`. Nothing is compiled, assembled,
  linked, or run, and no runtime or TLCI artifact is produced. A later
  `--frozen` or `--offline` command for the same target and context then needs
  no remote operation.
- `typelisp.lock` is a deterministic v2 S-expression lockfile for resolved
  remote package pins:

  ```lisp test=ignore name=package-lock reason="lockfile data, not TypeLisp source"
  (typelisp-lock
    (version "v2")
    (dependencies
      (dependency
        (alias "lint")
        (url "https://github.com/JoNil-Botta/typelisp-lint.git")
        (pin (tag "v1.0.0"))
        (context normal)
        (targets all)
        (commit "0123456789abcdef0123456789abcdef01234567"))))
  ```

  Each dependency records the manifest alias, normalized URL, original pin
  kind/value (`rev`, `tag`, or `branch`), activation (`context` `normal` or
  `test`, `targets` `all`, `linux-x86_64`, or `windows-x86_64`; both always
  spelled), and exact resolved commit. An annotated tag records its peeled
  commit. Other versions, including v1, are rejected; `--update-lock`
  regenerates them. A lock
  commit must use the same full lowercase object-ID format; invalid commits
  are rejected before cache lookup or Git execution. Staged checkouts must
  report that exact canonical HEAD before cache metadata or completion is
  published. Tag/branch HEAD output is validated before lock construction. Duplicate
  aliases, duplicate fields, missing required fields, malformed entries,
  non-string values, and unknown versions are rejected; emitters write stable,
  human-readable entries sorted by alias. Package builds load `typelisp.lock`
  from the declaring package root and replay an entry only when its alias, URL,
  pin kind, and pin value match the manifest dependency (a changed activation
  is rewritten); replay converts the
  dependency to the recorded exact commit before fetching. Missing or stale
  entries are resolved from the manifest pin and included in the next emitted
  lockfile; a deterministic lockfile is written whenever the command root
  (`bin` or `staticlib`) declares remote dependencies or a prior lockfile
  exists. The writer retains the
  exact bytes read for resolution and does nothing when the new canonical bytes
  are identical, preserving both contents and modification time. A changed
  lock is written to an exclusively created, process-unique sibling, flushed,
  reparsed, and atomically substituted with `rename(2)` on Linux or
  `MoveFileExW(MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)` on Windows;
  there is no delete-then-rename fallback. Writers serialize through a stable
  crash-released advisory guard under `target/typelisp/locks`, recheck the exact
  destination bytes after acquiring it, reuse an equivalent winner, and reject
  a different winner as a deterministic conflict requiring resolution to be
  rerun. Readers therefore observe one complete old or new generation, and
  `--locked` remains read-only. Staging files are never lock inputs and are
  removed on handled failures; a stage abandoned by process termination is
  ignored. File contents are flushed before replacement, but the containing
  directory is not yet flushed, so this is an atomic-visibility guarantee, not
  a promise that the chosen generation survives sudden power loss. A dependency
  library's own lockfile is never part of resolution: all normal remote pins are
  visible in and owned by the consuming executable root.
- The remote package cache is a deterministic v2 root at
  `target/typelisp/cache/packages/v2` below the package root. The entry name
  under `git/` is the SHA-256 of the normalized remote URL, `#`, and the exact
  commit. Named pins are resolved in a detached stage before key construction.
  Admission verifies
  the URL, commit, completion marker and SHA-256 of the canonical inventory-v1
  bytes. The verified Git commit object binds the inventory's root tree to the
  key. Reconstructed Git trees bind the inventory's exact names and modes to
  that root. Regular file bytes and lengths must match their recorded Git blob
  identities. Linux also checks the owner executable bit. Windows retains
  executable mode intent in the verified Git tree.
  The excluded root entries are `.git`,
  `typelisp-cache-entry.txt`, `.typelisp-cache-complete`,
  `.typelisp-cache-commit`, and `.typelisp-cache-inventory`.
  Additional entries under the root `target/` directory are
  derived output. A fetched manifest entry must use the exact path of a regular
  or executable file in the verified inventory. Source and include files read
  from a fetched checkout, including transitive imports, must also have exact
  inventory paths and match the recorded Git blobs. This applies to tracked
  sources under the root `target/` as well. No other directory has the derived
  output exclusion. Complete entries can be checked without Git
  or a network connection, including during locked replay. Older cache
  layouts are ignored. Partial or corrupt entries are replaced only after a
  new same-filesystem stage has been verified and marked complete. A per-key
  process lock protects validation, quarantine and publication. Package
  artifact freshness and emission share a guard beside each output directory. When a
  replacement cannot be fetched, the dependency is rejected with its
  corruption diagnostic. A fetched dependency retains its provenance after its
  remote declaration is rewritten to a cache path. Before reading its manifest
  and again before compilation or root-package consumption, the compiler treats
  the locked checkout as a physical authority boundary: the manifest, entry,
  and every package-controlled checkout node must remain below that root without
  traversing a symbolic link, Windows junction/reparse point, or other special
  filesystem object. Lexical escapes and unsafe nodes fail with a deterministic
  diagnostic naming the package, field, requested path, and allowed checkout
  root before an outside target is read. Local root and path dependencies retain
  their existing relative, absolute, and symlink behavior. Git pins address
  repository roots. Propagated native search paths and file inputs use the
  same checkout boundary. Raw linker arguments remain opaque policy inputs.
- An executable's normal package graph is exactly one level deep: every edge is
  declared directly in its root manifest. Direct manifests are normalized and
  de-duplicated by manifest path before build execution. Independent dependency
  libraries are scheduled concurrently when async process handles are available,
  with a serial fallback preserving the same ordering and diagnostics. A local
  or fetched dependency manifest that declares a deeper normal edge is invalid
  input and fails before that nested edge is resolved.
- Dependency packages must be dependency-free `staticlib` packages; a `bin`
  dependency is rejected as a package-graph diagnostic. The compiler-owned
  standard library is not a package dependency.
- `typelisp build --manifest-path path/to/typelisp.pkg` builds the entry file
  through the same module loader and compiler pipeline as `compile`.
  `typelisp build` without `--manifest-path` searches for `typelisp.pkg` from
  the current directory upward.
- `typelisp run [--manifest-path path/to/typelisp.pkg]` uses the same package
  discovery and package build pipeline as `build`, then executes the emitted
  `bin` artifact. Package runtime arguments follow `--`. `staticlib` packages
  are not executable.
- Package `typelisp check` typechecks the manifest entry's transitive import
  closure once — the same program closure that package `build` validates — and
  both typecheck doc-comment examples only in that closure. Source files
  outside the closure are intentionally not package check/build inputs;
  validate them through explicit file checks, `typelisp doc --test <file>`, or
  package test coverage.
- Package `typelisp lint` checks every discovered package source. For package
  dead-code lint, `staticlib` packages treat every top-level declaration as an
  external API root. `bin` packages use the declared `main`, top-level test
  bodies, macro-import calls, and generated-declaration metadata as roots;
  top-level declarations unreachable from those roots are lint findings unless
  suppressed with `;; lint-allow: dead-code`.
- Package `build`, `run`, `test`, `check`, `lint`, and `doc` accept
  `--profile dev|release`. `--release` is an alias for `--profile release`.
  Profile selection applies through the dependency graph.

  | Profile | Default optimization | Default debug | Package and dependency artifacts |
  | --- | --- | --- | --- |
  | `dev` (default) | 0 | Off | `target/dev/` |
  | `release` | 2 | Off | `target/release/` |

  Where supported, `--opt-level 0|1|2|s` overrides the profile's optimizer level.
- Package commands accept `--locked`, `--offline`, `--frozen`, and
  `--update-lock` as described above. These flags are rejected for source-file
  builds and non-package commands.
- Build outputs are written under `target/<profile>/` in the package root.
  `bin` packages produce `<package-name>` on Linux and `<package-name>.exe` on
  Windows. `staticlib` packages produce `lib<package-name>.a` on Linux and
  `<package-name>.lib` on Windows. Assembly and object side artifacts use the
  same profile directory. TypeLisp-owned libraries and stdlib sysroots use
  the in-process GNU/System V or Microsoft COFF archive profile. Both profiles
  preserve ordered logical member names and object bytes and normalize archive
  headers. The GNU directory stores big-endian member-header offsets in
  member and export order. COFF includes that directory and a second,
  little-endian linker member sorted by raw symbol bytes with stable ties.
  Long names share a first-use name table. GNU represents zero members by
  the archive signature, while COFF emits both empty linker members. A package
  with no emitted module objects uses one logical placeholder object with an
  empty export inventory. The in-process assemblers supply the resolved
  external definitions, including COFF COMDAT keys. Package runtime freshness
  includes the target, archive profile and route, and a digest of the archive
  bytes. Foreign archives pass through as final-link inputs. Library packages
  (`kind "lib"`) also produce a host comptime image named
  `<package-name>.tlci` in the same profile directory. Executable packages
  (`kind "bin"`) produce only runtime artifacts. Direct dependency
  builds produce each dependency's tlci next to its static archive without
  changing runtime link behavior. Macro-free libraries emit metadata-only
  images with an auxiliary source-set binding in rodata (the code, fixup,
  entry, symbol, and import sections remain empty). Libraries with
  package-owned macro declarations emit deterministic
  code-bearing images and one registration-table record per macro. Supported
  expression/value transformer bodies execute compiled template (nested calls,
  literals, plain symbols, unquoted operands, unquote-splicing), literal,
  computed-if, and fold operations through the host callback ABI; supported
  let-rooted bodies evaluate their computed binding inits (expression
  variables from string append/type-key chains and scalar/string computed
  expressions) through session locals and then emit compiled template,
  bracket-clause, borrow, array, match, and let declarations the same way;
  unsupported bodies retain an explicit registered shell and interpreted
  fallback. Package consumers discover dependency catalogs from the resolved
  direct dependency set, verify the package identity and exact source-set
  binding, apply host admission, retain the result in a job-owned registry, and
  select the owning catalog by physical defining-source provenance.
  Metadata-only catalogs are admitted without native mapping; code-bearing
  catalogs are mapped only for the compiler's build host. Selection retains the registry handle, slot,
  package/image key, registry generation, and mapped-entry generation as one
  lifetime-bound capability; dispatch revalidates all of them immediately
  before entering mapped code. Expression transformers consume the already
  checked direct operand capture without rebinding, while `Module` and `Decls`
  transformers consume the exact bound environment and use the ordinary
  transactional generated-syntax commit path. A first no-result native entry
  becomes a shell for that mapping generation and reuses prepared operands for
  source fallback; known shells, missing entries, metadata-only catalogs, and
  unavailable catalogs never set up native dispatch. The tlci image follows
  the build host in v2: it always
  executes on the host platform that produced it and stays separate from the
  selected runtime target's artifacts; it is not portable code across host
  operating systems.
  Library runtime artifacts and the host image have independent freshness
  decisions.
  The `.tlci` binds the complete deterministic package-owned source set, so
  every source path/byte/add/remove change updates it, including a source edit
  that leaves runtime assembly unchanged. A comptime-only edit may therefore
  rebuild only `.tlci`; a runtime source edit normally rebuilds both sides.
  Target, profile, optimization/debug, native-tool, link-input, and dependency
  archive changes rebuild the affected runtime side without rewriting an
  identical host image. Backend configuration also changes `.tlci` when it
  changes emitted compile-time metadata or code. A no-op reports both sides as
  `Fresh`, preserves bytes and modification times, and invokes no assembler,
  archiver, or linker. Changed sides are staged separately and committed as one
  rollback-capable transaction, so failure retains the preceding complete
  runtime/image pair. The adjacent `<runtime-artifact>.runtime-inputs` sidecar
  binds all material runtime inputs and is removed by `typelisp clean`.
- The optional top-level `(link ...)` section declares native link inputs for
  `bin` package builds, so a package that links system or vendored libraries
  does not need `(:link-lib ...)`/`(:link-search ...)`/`(:link-arg ...)`
  metadata on every `extern`:

  ```lisp test=ignore name=package-link reason="manifest file, not TypeLisp source"
  (package
    (name "tl-platformer")
    (version "0.1.0")
    (link
      (libraries "raylib")
      (search-paths "vendor/raylib/lib")
      (linux-libraries "GL" "m" "pthread" "dl" "rt" "X11")
      (windows-libraries "opengl32" "gdi32" "winmm" "shell32" "user32")))
  ```

  - `libraries`, `search-paths`, and `args` apply to every target. `libraries`
    are native library names (`-l<name>` on Linux, `<name>.lib` on Windows),
    `search-paths` are library search directories (`-L<dir>` / `/LIBPATH:<dir>`),
    and `args` are raw linker arguments passed through verbatim.
  - `linux-libraries`, `linux-search-paths`, `linux-args` and
    `windows-libraries`, `windows-search-paths`, `windows-args` add inputs only
    when building for that target.
  - Each field is a list of one or more non-empty strings. Unknown field names,
    a repeated `link` section, a repeated field, empty strings, and non-string
    values are rejected with manifest diagnostics.
  - Relative `search-paths` (all-target and per-target) are resolved against
    the manifest directory before the linker runs, so builds are independent of
    the caller's working directory. Absolute search paths, library names, and
    raw arguments are used as written.
  - Effective link inputs for a `bin` build are assembled in first-seen order
    with exact duplicates removed within each class (libraries, search paths,
    raw args): all-target manifest inputs, then the selected target's inputs,
    then source `extern` link metadata from the package entry/import graph,
    then each direct dependency's static archive and the inputs its own `link`
    section declares for the target. On Linux, any non-empty link input
    switches the package link from the freestanding `ld` path to the `cc` path
    so the program links against the C runtime and the requested libraries.
  - `link` is native metadata, not a TypeLisp package edge, so a dependency-free
    `staticlib` may declare it without violating the library dependency rule.
    A `staticlib`'s `link` section states what its consumers need: an
    executable that depends on it links with the library's all-target inputs
    and its inputs for the executable's target, without repeating them in its
    own manifest. The library's relative search paths resolve against the
    library's manifest directory. For a fetched library they must name a
    committed directory inside its locked checkout outside root `target/`
    and cache bookkeeping. In a fetched manifest, each structured library name
    begins with an ASCII letter, digit or underscore. Subsequent characters may
    also include hyphens, periods and plus signs. Local packages can also declare absolute paths.
  - Libraries and search paths that several packages request link once, which
    never changes what the linker resolves. Raw arguments are kept per package,
    since one may be half of a positional pair such as `--whole-archive`. On
    Linux the dependency archives, the libraries and the raw arguments form one
    linker group (`--start-group` ... `--end-group`), so an archive may use a
    library named before it and archives and libraries may reference each
    other; `link.exe` resolves across its inputs without a group.
  - When the linker reports a library it cannot find, the build names every
    manifest field that requested it and the quoted search paths. The
    `<runtime-artifact>.runtime-inputs` sidecar records each link input's kind,
    value and declaring package, manifest and field. A change to an active
    input of any package relinks the executable; another target's inputs are
    not runtime inputs. Dynamic/shared library output is out of scope for the
    package layer.
- Dependency modules are imported by dotted identity: an import whose leading
  segment is a dependency alias declared in the manifest resolves from that
  dependency's package root, as specified in §4.4.1.
- Out of scope by design:
  - Registries. The model is explicit local paths plus git/GitHub sources
    fetched by the host `git` CLI and pinned by `typelisp.lock`. A future
    registry must be optional for building checked-in packages, TypeLisp-owned,
    and compatible with the zero third-party dependency policy.
  - Semantic-version solving. Manifests name exact `rev`, `tag`, or `branch`
    pins and lock replay records exact commits; the build does not solve
    version ranges, choose among competing versions, or fetch multiple
    candidates.
  - Workspaces. Package roots have independent manifests, locks, target
    directories, and direct dependency sets. A future workspace model may group
    local packages and share orchestration/lock policy, but every package must
    continue to build without a workspace file.
  - Test/dev-only and target-specific dependency contexts. If added, test
    dependencies for a library must remain isolated from its normal archive,
    tlci, lock contract, and consumer graph. Target selection must validate the
    consuming target: executable and test targets may activate dependencies,
    while a library target's normal closure remains dependency-free.
  - Implicit preludes and dynamic/shared library output. Namespace isolation
    and qualified symbol access are specified by the module model in section
    4.4, not by package resolution itself.

### 4.7 `(defenum ...)` and `(defstruct ...)`

See §3.5.

#### 4.7.1 Cleanup-owning aggregate declarations

Cleanup-required values must be passed to a cleanup function exactly once
before their owner scope exits. Ordinary aggregates do not own such values: a
`defstruct` or `defenum` without cleanup metadata must reject
cleanup-required fields or payloads, cleanup-owning aggregate fields or
payloads, and boxes, fixed arrays or tuples holding them. Ordinary aggregate construction therefore cannot silently hide
cleanup responsibility in a value with no cleanup plan.

A cleanup-owning struct opts in with type-level `(:cleanup cleanup-fn)`
metadata immediately after the struct name and before all fields. The metadata
declares the cleanup function for the struct type and makes values of that
type move-only:

```lisp test=ignore name=cleanup-owning-buffered-file-struct reason="sketch omits concrete external cleanup hooks"
(defstruct FileHandle
  (:cleanup close-file-handle)
  (fd i64 (:cleanup close-fd)))

(defstruct TextBuffer
  (:cleanup close-text-buffer)
  (ptr i64 (:cleanup free-buffer)))

(defstruct BufferedFile
  (:cleanup close-buffered-file)
  (fd FileHandle (:owned))
  (buffer TextBuffer (:owned)))

(define (open-buffered-file [fd : i64] [ptr : i64]) : BufferedFile
  (BufferedFile (FileHandle fd) (TextBuffer ptr)))

(define (use-buffered-file [fd : i64] [ptr : i64]) : i64
  (with ([bf (open-buffered-file fd ptr) close-buffered-file])
    bf.fd.fd))
```

`cleanup-fn` names the type-level cleanup function for the aggregate. The
compiler exposes exactly one such function per cleanup-owning struct and
rejects any other top-level value with the same name. Its type is
`(-> T unit)`, where `T` is the struct type. The generated cleanup function
owns its argument, runs the struct field cleanup plan below, and returns
`unit`. Source-level custom cleanup hooks for the whole value are reserved;
v1 cleanup behavior is fully determined by field metadata and nested
cleanup-owning field types.

Struct field metadata may include exactly one cleanup marker after the field
type:

- `(:cleanup field-cleanup-fn)` marks a direct resource field and names the
  cleanup function for that field. The function must have type `(-> F unit)`,
  where `F` is the field type. It may be an unsafe declaration (§4.3.1) of the
  owning type's own module family (§3.5.4), such as a hook that releases a raw
  pointer or handle: the compiler still calls it implicitly where the owner's
  scope ends, in safe code too, and the owning type is then a sealed handle
  type (§3.5.5), so outside its module family only unsafe code can build a
  value whose cleanup runs the hook. A hook naming another family's unsafe
  declaration is rejected with E0209, since any module could then run it from
  safe code. The same applies to an enum payload's `(:cleanup ...)` metadata.
- `(:owned)` marks a field whose type is itself cleanup-owning. The field uses
  that type's declared cleanup function.

Field-level cleanup metadata is accepted only inside a cleanup-owning struct,
which may also contain ordinary fields with no cleanup marker. Every
cleanup-required field must have `(:cleanup ...)`; every cleanup-owning
aggregate field must have `(:owned)`; a field may not specify both. A field
with no cleanup marker is not cleaned, so it may not hold an obligation
through a box, an array or a tuple either; the same holds for enum payloads.
Field metadata is part of the owning contract, not layout, and is incompatible with
`(:repr c)` in v1: a C ABI struct cannot own cleanup-required resources.

Cleanup for a struct value is deterministic. When the owner scope cleans a
value of cleanup-owning struct type:

1. The value is marked moved, so later reads, copies, stores, or returns of
   the same owner are rejected.
2. Fields with cleanup metadata are cleaned in reverse declaration order.
3. For `(:cleanup f)`, the compiler calls `f` with the field value.
4. For `(:owned)`, the compiler recursively calls the field type's declared
   cleanup function.
5. Fields without cleanup metadata are not cleaned.

Nested cleanup completes before the previous field begins. A field that has
already been moved out is no longer cleaned by the containing struct;
responsibility moved with the field. Moving a field out of a cleanup-owning
struct leaves the whole struct partially moved, so later cleanup of the whole
value is rejected unless the field is definitely reinitialized before the
owner scope exits.

Cleanup-owning structs are move-only. Assigning, passing as an ordinary
by-value argument, returning, storing in another aggregate, or binding to
another name transfers ownership unless the operation is explicitly a borrow
(section 3.10). After such a move, the source value cannot be used. Copying a
cleanup-owning value is never allowed. A cleanup-owning value cannot be stored
in a global, captured by an escaping closure, or returned from a `with` scope
that owns it.

```lisp test=ignore name=cleanup-owning-nested-struct reason="sketch omits concrete external cleanup hooks"
(defstruct FileHandle
  (:cleanup close-file-handle)
  (fd i64 (:cleanup close-fd)))

(defstruct BufferedFile
  (:cleanup close-buffered-file)
  (handle FileHandle (:owned)))

(defstruct LogWriter
  (:cleanup close-log-writer)
  (file BufferedFile (:owned))
  (bytes-written i64))
```

The example above ignores `bytes-written` and cleans `file`; cleaning `file`
recursively cleans `handle`.

```lisp test=ignore name=cleanup-owning-reject-ordinary-storage reason="negative cleanup-required aggregate check"
(defstruct FileHandle
  (:cleanup close-file-handle)
  (fd i64 (:cleanup close-fd)))

(defstruct BadWrapper
  (handle FileHandle))
```

`BadWrapper` is rejected because it stores a cleanup-owning value without
declaring its own cleanup ownership and without marking the field `(:owned)`.

```lisp test=ignore name=cleanup-owning-reject-copy reason="negative move-only cleanup-owning aggregate check"
(defstruct FileHandle
  (:cleanup close-file-handle)
  (fd i64 (:cleanup close-fd)))

(define (open-handle [fd : i64]) : FileHandle
  (FileHandle fd))

(define (bad-copy [fd : i64]) : i64
  (with ([h (open-handle fd) close-file-handle])
    (let [copy h]
      h.fd)))
```

The `let` binding moves `h` into `copy`; the later read from `h` is rejected
as a use-after-move. The compiler also ensures the moved value still has
exactly one owner that will clean it.

```lisp test=ignore name=cleanup-owning-reject-escape reason="negative cleanup-owning aggregate escape check"
(defstruct FileHandle
  (:cleanup close-file-handle)
  (fd i64 (:cleanup close-fd)))

(define (open-handle [fd : i64]) : FileHandle
  (FileHandle fd))

(define (leak-handle [fd : i64]) : FileHandle
  (with ([h (open-handle fd) close-file-handle])
    h))
```

`leak-handle` is rejected because the `with` scope owns `h`; returning it
would escape the cleanup scope.

`with` is the v1 owner scope for cleanup-owning aggregates. If a `with`
binding initializes a cleanup-owning struct, its cleanup position must be the
struct's declared cleanup function; any other cleanup function is rejected. A
resource value moved into a cleanup-owning aggregate is not also cleaned by
the source binding.

An ordinary `let` never runs cleanup. A `let` that binds a value carrying a
cleanup obligation instead owns it under a discharge obligation, which the move
checker enforces. The obligation is structural: a value carries one when its
type is a cleanup-owning struct or enum, or a `(Box T)`, `(Array T N)` or tuple
type with such a type somewhere inside it. On every normal exit of the
binding's scope, the value must already have left the binding through one of
these edges:

- a call to the type's declared cleanup function, which discharges it;
- the initializer of another `let`, which takes over the obligation;
- a by-value argument of a function parameter whose type carries an
  obligation, which the parameter then owns (below);
- the initializer of a `with` binding, which cleans it;
- an argument of a cleanup-owning struct or enum constructor, or an element of
  a `box`, `array` or `tuple` literal, whose value then carries the obligation;
- the source of a `for` over an owned fixed array, whose hidden state cleans
  each element it has not yet yielded on every exit of the loop;
- a push or element store into storage that a cleanup-owning aggregate's own
  cleanup releases, such as a generated vector's slots, which then carries it;
  a raw pointer write elsewhere loses it, and is rejected;
- a `return`;
- the `let`'s own value, which hands the obligation to that value.

A box, array or tuple has no cleanup function of its own. Its binding is also
discharged once every part that carries an obligation has moved out, for
example through a `(box ...)` or `(tuple ...)` pattern; each moved part takes
its own obligation with it. A part with no obligation, such as an `i64` tuple
slot, may stay. A pattern binder that takes such a part out of a box, array or
tuple binding, or out of a matched temporary box, array or tuple, owns it as a
`let` binding does, and a wildcard leaves its part undischarged. A part moved
out by `tuple-ref`, `array-ref` or `deref` leaves only through the edges
above, so moving it anywhere else is rejected as for the whole binding.

A cleanup-owning struct whose fields with cleanup metadata are all `(:owned)`
is treated the same way: its binding is discharged once every such field has
moved out, each moved field taking its own obligation with it. A
`(:cleanup f)` hook must still run, so a struct with one is discharged only
whole, whatever the field's type, unless the hook only forwards: `f` is a
function of one parameter whose body is exactly one call `(cleanup-T p)` or,
for a `(Box T)` field, `(cleanup-T (deref p))`, where `cleanup-T` is the
declared cleanup of `T`, spelled as a bare name that no import of the module
may bind. `f`, the owner type, `T` and `T`'s declared cleanup must all be
declared in one module. Such a hook counts as `(:owned)`, here and for enum
payloads below, so a recursive list whose tail is a hooked box can still be
taken apart. Any other hook, including one whose declaration is not visible,
never counts.

A `match` that takes an owned enum binding (or such a part of a box, array,
tuple or struct binding as above) by value can take its shell over. In an arm
whose variant's cleanup plan is known to do nothing, nothing is owed. In an
arm whose pattern binds every `(:owned)` payload of its variant, whose other
payloads have no cleanup metadata, the binders own those payloads and the
binding is discharged. A `_` arm owes nothing when every variant it receives
(those no earlier arm matches whole) has an empty plan. Any other `(:cleanup f)`
payload hook must still run, so its variant keeps the binding obligated; so
does a `_` that receives a variant with a non-empty plan, or an arm that
leaves an `(:owned)` payload unbound, which leaves the binding only partly
discharged. A `match` or `try` whose scrutinee is a temporary that carries an
obligation, such as a call's result, holds it in a hidden binding that owns it
as a `let` binding does, so each arm must take its shell over, move its parts
out or discharge it; a named or `_` arm cannot drop an owned payload. Nothing
can use that binding after the match, so an arm whose variant has an empty
plan discharges it even when no arm moves a payload out. Each arm of `try`
binds its variant's one payload. A sequence may not discard a value that carries an obligation:
a non-final form of `begin` (or of a body) with such a value is rejected,
because nothing would discharge it.

The normal exits are falling through the body, `return`, recoverable `try`
propagation, and a `break` or `continue` that leaves the loop the binding is in.
The declared cleanup function is identified by its declaration, so a
module-qualified or import-aliased call counts, while a same-named or
same-typed function does not. The following are rejected with a diagnostic
naming the binding: moving the value anywhere else, leaving
it only partly discharged at a normal exit, leaving it on one exit edge, and
discharging it on only some of the paths that meet at an `if`, `match`,
`and`/`or` or loop exit. A path
that ends in a call of a `never` function, such as a panic, needs no discharge.
A by-value function parameter whose type carries an obligation owns it as a
`let` binding does, from the function's entry to each of its normal exits,
under the same edges and diagnostics: a function that neither cleans,
transfers nor returns such a parameter is rejected with E0211 (#6947). The
caller's argument is discharged at the call, since the callee now owns it.
A reference parameter owns nothing. An `(:invalidate r)` parameter carries the
destroy obligation of section 5.16 instead.

A partial move does not discharge the whole binding. As with other
cleanup-owning structs, a moved field may be definitely reinitialized before
the restored whole value is cleaned or transferred. Both the transferred
field and the restored owner retain their respective cleanup responsibilities.

These transfers also recognize transparent value forms (`begin`, `unsafe`,
and nested scopes) and `if`/`match` arms that all yield the same visible owner
on their normal paths. A shadowing binding is a different owner. Selecting
different live owners does not prove that both were discharged.

```lisp test=run name=let-cleanup-obligation exit=42 stdout=""
(define (close-fd [_fd : i64]) : unit
  unit)

(defstruct FileHandle
  (:cleanup cleanup-file-handle)
  (fd i64 (:cleanup close-fd)))

(define (read-fd [h : (& h FileHandle)]) : i64
  h.fd)

(define (first-fd [fd : i64] [failed : bool]) : i64
  (let
    [h : FileHandle (FileHandle fd)]
    (begin
      (if failed
        (begin
          (cleanup-file-handle h) ; discharged before the early return
          (return -1))
        unit)
      (let
        [value : i64 (read-fd (& h))]
        (begin
          (cleanup-file-handle h) ; discharged on the fallthrough path
          value)))))

(define (main) : i64
  (if (= (first-fd 7 true) -1)
    (first-fd 42 false)
    1))
```

A cleanup-owning struct or enum borrowed as a call-argument temporary (section
3.10) is owned by that call's hidden storage, which passes it to the declared
cleanup function right after the call returns.

Cleanup runs when the owner scope exits normally and before recoverable
`(try ...)` propagation leaves the scope. If initialization of a later `with`
binding propagates recoverably, already-initialized earlier cleanup-owning
values are cleaned in the same reverse-binding order as other resources.
Cleanup functions return `unit`; if a cleanup function panics, the program
aborts and the language does not guarantee that remaining field, nested, or
outer cleanups run. A direct `panic`/abort has no unwinding cleanup guarantee.

Cleanup-owning `defenum` declarations use the shape
`(defenum Name (:cleanup cleanup-fn) variant+)`. The metadata is accepted and
validated: payload cleanup functions are typechecked, and ordinary enum
payloads that store cleanup-required or cleanup-owning values without an
owning cleanup contract are rejected. Lowering emits the declared cleanup
function as a match over the active variant. It cleans only that variant's
payload, in reverse payload declaration order, using field-style `(:cleanup
...)` and `(:owned)` payload metadata.

#### 4.7.2 Structural move/copy aggregate semantics

By-value ownership is classified per type. A use of a `Copyable` value
duplicates that value and leaves the source initialized; a use of a `MoveOnly`
value transfers ownership and marks the source place moved. The classifier is
context-aware: named aggregate fields and payloads are resolved in their
declaration-owning module, and lifetime arguments are substituted at the use
site. Invalid or unresolved types are conservatively `MoveOnly`.

**Copyable v1 leaves.** The following types are copyable:

- Scalar primitives: all integer widths, `f64`, backend-accepted `f32`
  positions, `bool`, `char`, and `unit`.
- The compiler-internal `never` type, which has no runtime value to move.
- `Expr` and `ExprList`, which are compile-time-only values.
- Raw pointers `(Ptr T)` and `(MutPtr T)`; copying a pointer copies only the
  address and carries no ownership guarantee.
- Named top-level and non-capturing function values. A plain `AstType.Func`
  shape is Copy only when no checker-known concrete closure fact overrides it.
- Shared references. A shared reference `(& r T)` is copyable regardless of
  the referent's class; the borrow and aliasing rules remain those in section
  3.10. Mutable references `(&mut r T)` are move-only.

**Copyable aggregate forms.** Copyability is recursive and checks every part:

- A fixed array `(Array T N)` is copyable iff `T` is copyable. This includes
  zero-length arrays: `N = 0` does not skip checking `T`.
- A tuple `(Tuple T1 ... Tn)` is copyable iff every slot is copyable. An empty
  tuple is therefore copyable.
- A default-layout or `repr-c` struct is copyable iff every field is copyable.
- An enum is copyable iff every payload in every variant is copyable. Nullary
  variants contribute no payload and are vacuously copyable.

Nested aggregates and lifetime-parameterized `StructArgs`/`EnumArgs` use the
same rules after substituting their lifetime arguments. A cycle encountered
while classifying a nominal aggregate is conservatively `MoveOnly`;
recursive-by-value layouts are still rejected by layout checking. Cleanup
metadata has precedence: a cleanup-owning struct or enum is always `MoveOnly`,
even when
all of its fields or payloads would otherwise be copyable.

**Move-only leaves and poison.** The following are move-only regardless of
their element or referent types: `String`, `ByteBuf`, borrowed `str`/`bytes`
values, private dynamic buffers `(__tl_dyn-array T)`, `Slice`, `(Box T)`, and
mutable references. An aggregate containing any such value is move-only, as
are unresolved/invalid type variables. A concrete capturing closure is Copy
iff every captured value is recursively Copy. Capturing `String`, `ByteBuf`,
`Box`, a private dynamic buffer, a mutable reference, a cleanup owner, or
an aggregate containing any non-Copy part makes the closure non-Copy. Lambda
creation moves each non-Copy capture into its environment and copies each Copy
capture. Nested closure captures consult the captured closure's concrete fact,
not merely its plain `AstType.Func` shape. Capture lifetime, Copy, and call
capability facts remain checker-only as described in section 3.10.4; a flow
that would erase a required non-Copy fact rejects.

Region wrappers `(in r T)` preserve the underlying copy/move class; the region
tag only constrains where the value may escape.
TypeLisp has no explicit source type-alias declarations (section 3.6), but
any internal or name-resolution aliasing is resolved before classification and
therefore preserves the resolved underlying class. The classifier's recursive
result describes source-level ownership, not whether the backend transports a
value in registers or through a pointer-sized handle.

**Global places.** An ordinary `define` may initialize a non-Copy value. The
global remains the permanent owner of that value in a static-lifetime place;
it is not a shared handle and safe code cannot move ownership out of it. A
Copy global, or a Copy projection from any global, may be read by value
normally. Every by-value use of a non-Copy global or non-Copy projection is
rejected, including a `let` initializer, call argument,
constructor operand, match scrutinee, function/lambda result, and a use inside
a task-thread or SPMD body. The rule is based on the resolved declaration, so
qualified, aliased, and macro-generated global names behave identically.

Safe inspection uses an explicit shared or mutable borrow; a reference-typed
call context may insert the same typed auto-borrow used for local places.
Mutation operates on the global place directly or through a checked `&mut`
borrow and retains the ordinary exclusivity and task-thread sharing rules. A
by-value read therefore never manufactures an untracked owning alias of
mutable global storage. `extern` and raw static storage remain governed by
their unsafe C boundary rather than this safe ordinary-global rule.

While a reference derived from an ordinary global remains live, safe code
cannot call a function that may assign, mutate, mutably borrow or take the
address of that global. This includes transitive calls, recursion, later
arguments, borrowed `match` scrutinees, automatic immutable borrows, and
cleanup calls. A borrowed temporary is cleaned up after its call: ended
call-argument loans permit cleanup, while returned references and live borrows
in an enclosing call still exclude a conflicting disposer. E0222 names the
global and a call chain to the writer and
labels the original borrow. Writes only through an explicit `&mut` parameter
retain the ordinary exclusivity rules; by-value Copy reads and calls that
write a different global remain allowed.

Direct callees use their transitive global write effects. A call through a
function value or closure conservatively uses every function and lambda
whose value is taken anywhere in the checked program. A package is checked
against its own source globals. Dependency interfaces expose functions and
types, not global places; a function with an unavailable package body also
conservatively includes consumer callbacks. Raw `extern` calls remain the
unsafe boundary. These rules do not change task-thread sharing (§6.5).

**Move sites.** The checker treats these by-value positions as moves for
move-only values and as copies for copyable values:

- `let` initialization. `(let [b a] body)` moves `a` into `b` when `a` is
  move-only; `a` is unusable afterward.
- A variable or place used as a by-value expression result, including a
  block's final expression.
- Function-call arguments for ordinary non-reference runtime parameters. A
  move-only argument moves through the same whole-place and tracked-path rules
  as every other by-value position; a copyable argument remains a copy and
  creates no moved state. Arguments are evaluated left-to-right, so earlier
  moves are visible while checking later arguments and the remaining
  expression. The rule depends only on the resolved parameter type, never on
  the callee's name, module, qualification, or generated identity. The operand
  of a borrowed call-argument temporary `(& operand)` (section 3.10) is a
  by-value position of the operand's own type at its argument position.
- Function returns. Returning a move-only local or parameter moves it to the
  caller. Returning from a `with` owner scope is still rejected when it would
  bypass required cleanup.
- `set!` right-hand sides. Assigning a move-only value into a definitely moved
  or definitely uninitialized local moves the value into that slot. An
  initialized ordinary non-Copy arena-owned value may also be overwritten;
  its old storage becomes unreachable until arena reclamation. Assignment does
  not implicitly run cleanup or a destructor. Overwriting an initialized
  cleanup-owning slot remains rejected without the required ownership transfer
  or discharge. Whole-place assignment to an ordinary non-cleanup-owning
  global replaces that permanent place's stored value; it does not move the
  previous value out or run cleanup.
  Cleanup-owning global replacement remains rejected without explicit cleanup
  transfer. In every case, the right-hand side is checked independently and
  cannot move a non-Copy value out of another global.
- Tuple, fixed-array, struct, and enum constructors. Every constructor operand
  is a by-value position and follows the same structural copy/move rule.
- Fixed-array element stores. `(set! (array-ref place index) value)` follows
  the current-state matrix below.
- `replace!` initialized places. `(replace! place replacement)` atomically with
  respect to source initialization transfers the old value to the expression
  result and installs the caller-supplied replacement. Copyable old values are
  copied; move-only old values transfer exactly once. The destination remains
  initialized, a replaced tracked projection is reinitialized without erasing
  disjoint sibling move facts, and a moved projection or partially moved whole
  root rejects. This is not an atomic-memory operation and performs no cleanup,
  destructor, deep clone, or implicit allocation. Non-Copy globals and active
  or nested cleanup-owning places reject; Copy globals follow ordinary safe
  whole-place mutation rules.
- `match` scrutinees. A by-value `match` of a place moves only what the
  selected arm's pattern binds by move (Rust's place semantics): a binding of
  a move-only payload moves that payload out of the scrutinee, which is then
  partially moved; a binding of a copyable payload copies it, and a wildcard
  or a variant pattern without move bindings moves nothing, so the scrutinee
  stays whole and usable after the `match`. A scrutinee that is not a place
  (a call result) is a temporary the `match` consumes. Payload bindings own
  the values they moved for that arm. Matching `(& place)` when the borrowed
  referent is an enum is the non-consuming borrowed form described below.
- Tuple patterns. Matching an owned tuple with `(tuple p1 ... pn)` moves the
  move-only slots its subpatterns bind, from left to right, and copies the
  copyable ones; a slot matched by `_` stays in the tuple, so the slots not
  moved remain usable. Matching `(& place)` binds the selected tuple slots by
  the borrowed-pattern binding rule of section 5.13 instead and leaves the
  owner initialized subject to the live borrow.
- Fixed-array patterns. Matching an owned fixed array with
  `(array p1 ... pn)` requires exactly `N` subpatterns for `(Array T N)`.
  The move-only elements its subpatterns bind move out from left to right and
  copyable ones are copied; an element matched by `_` stays in the array.
  Matching `(& place)` binds the selected elements by the borrowed-pattern
  binding rule of section 5.13 and leaves the owner initialized subject to the
  live borrow.
- Closure capture. Capturing a move-only local by value moves it into the
  closure environment at closure creation time; the local cannot be used after
  the lambda literal. Immutable reference captures are governed by section
  3.10.4. Capturing a mutable reference moves the unique reference and keeps
  its referent exclusively borrowed through the closure's last direct use.

**Array element ownership.** Fixed arrays whose element type is not `Copyable`
are accepted. Their elements follow the same uniform by-value rule:

| Operation | Behavior |
| --- | --- |
| Fixed-array literal `(array value ...)` | A `Copyable` initializer is copied. A move-only initializer moves, invalidating its source place. |
| Ordinary `(array-ref items literal-index)` value use | A `Copyable` element is copied. A move-only element moves the exact literal-index path. Reusing that element is rejected, while disjoint literal elements remain usable. A later literal-index store reinitializes that exact path after its receiver, index, and value have been checked. |
| Ordinary `(array-ref items computed-index)` value use | A `Copyable` element is copied. Moving a non-`Copy` element is rejected because the checker cannot identify one exact moved path. Moving a compatibility dynamic-array element is likewise rejected; generated consuming collections use checked private `__tl_array-take!`. |
| `(set! (array-ref items index) value)` | A `Copyable` right-hand side is copied and a move-only right-hand side moves. Literal-index stores update exact-path reinitialization facts. Overwriting a live cleanup-owning element remains rejected without an explicit cleanup transfer. |
| `(array-ref r index)` value use where `r` reaches the array through a `&` or `&mut` reference, including a `Slice` reference such as a `slice-view` result | A `Copyable` element is copied. The reference does not own a non-`Copy` element, so any by-value use of one (binding, argument, constructor or literal element, store, result, or a `match` scrutinee) is a move out of the reference and is rejected with `E0208`, whatever the reference's lifetime. Borrow the element with `(& ...)`, move it out of a `&mut` place with `replace!` (§5.10.1), or `clone` it (§7.6). |

Without a Drop system, overwriting another live move-only element may leave its
old arena-owned storage unreachable until the arena is reclaimed; overwriting a
cleanup owner must not silently lose its cleanup obligation. Fixed-array
destructuring is available through `(array p1 ... pn)`, and
`(replace! (array-ref items index) replacement)` (§5.10.1) moves one element
out by installing a caller-supplied replacement.

**Moves through value forms.** A consuming position (a by-value argument, a
`let` or `with` initializer, an aggregate element, a `return` operand) whose
value comes out of an `if`, `match`, `cond`, `begin`, `unsafe`, `let`, `with`,
`with-arena`, `with-escape`, `with-scratch` or `in-arena` moves the place named
at each of that form's value tails, except a tail naming a binding the form
introduces itself. This applies to every non-`Copy` value, so a value chosen
through one of these forms moves exactly once; an active `with` owner moves
there even when its type is `Copy`. Code that must keep reading the chosen
place borrows it instead, for example `(if c (& x) (& z))`.

**Concrete closure calls.** Lambda literals and their direct local bindings
retain the checker-only shared, mutable, or consuming capability described in
section 3.10.4. Calling a consuming closure is a move site for the closure
value. Calling a mutable closure is allowed only while the checker retains its
exclusive direct-local fact; copying, aliasing, shared/concurrent use, or
widening either capability to a plain function value rejects. These facts do
not change function type identity or ABI.

Scalar `while` and `foreach` bodies use a bounded path-sensitive move summary;
scalar `for` inherits this rule through its generated loop. A move-only owner
or tracked projection visible before the body may be moved only when every
reachable successor after that move leaves the iteration without reaching a
backedge. Normal body fallthrough and `continue` reach the current loop's
iteration edge and therefore reject the move. `break` exits only its nearest
loop, `return` exits the function, and a direct call whose bound result type is
`never` diverges; those paths do not reach the current backedge. An inner
`break` does not escape an enclosing loop and cannot justify moving an outer
loop-carried owner.

The join keeps separate normal/backedge, continue, break, and
return/divergence outcomes. Move facts on `break` paths join the state after
the loop, so a moved place cannot be used there. A `break` or `continue` nested
in an operand (a call argument, an operator operand, a `set!` value, a
constructor element, a `return` operand, or an inner loop's condition or
bounds) takes the same edge with the moves made up to it, including those of
operands evaluated before it. Return/divergence facts have
no successor in the function. The pre-loop state also reaches the post-loop
join because the body may execute zero times; ordinary body fallthrough state
is not propagated as a zero-trip substitute. Owners created inside the body
remain available for moves confined to that iteration. These scalar rules do
not relax the SPMD early-exit restrictions in section 5.15.

Outside loop bodies the same divergence rule applies to `if` and `match`
joins. A branch or arm whose type is `never` (it ends in `return`, `break`,
`continue`, or a call whose result type is `never`) cannot complete normally
and does not reach the code after the join, so its moves, borrows, and
reinitializations do not affect that code:

```lisp test=run name=move-diverging-branch exit=42 stdout=""
(defstruct Token (id i64) (name String))

(define (consume [t : Token]) : i64
  t.id)

(define (pick [failed : bool]) : i64
  (let
    [token : Token (Token 41 "t")]
    (begin
      (if failed
        (return (consume token)) ; does not reach the join
        unit)
      (+ (consume token) 1))))   ; accepted: `token` is still initialized here

(define (main) : i64
  (pick false))
```

When exactly one `if` branch diverges, the state after the `if` is the other
branch's state, including a reinitialization performed there. When both
branches complete normally the join remains the conservative union of the
moved places; when both diverge the code after the `if` is unreachable. A
`match` joins the state before the match with every arm that can complete
normally. A branch of any other type is treated as completing normally, even
when it cannot in fact return (an endless loop, for example). A use after a
move inside the diverging branch itself is still rejected.

An edge that leaves the scope of an owner is checked where it leaves. An active
non-move-aware `with` owner (section 5.19) has its cleanup run on every
`return`, `try`, `break`, and `continue` that leaves its scope, so an owner that
such an edge finds moved is rejected with the same `cleanup owner ... moved
before with scope exit` diagnostic as a move on the fallthrough path. An
ordinary `let` owner of a cleanup-owning value must instead be discharged there
(section 4.7.1). A branch that ends in a call of a `never` function leaves no
scope normally and needs neither.

**Shadowing.** Move facts belong to a binding, not to its printed name. A
`let` or `with` binding that shadows a local starts initialized, and where its
scope ends the shadowed local is visible again with the state it had when the
shadowing binding was introduced, after that binding's initializer ran. A local
moved before a shadowing scope, or by the shadowing initializer, stays moved
after it, and moving the shadowing binding does not move the outer local.

**Borrowing use sites.** A borrowing use may inspect a move-only value without
moving it. These are limited to:

- Immutable and mutable borrow expressions `(& place)` / `(&mut place)` and
  their explicit-lifetime forms.
- Borrowed enum matches over `(& place)` / `(& lifetime place)`. The match
  inspects the active enum variant without moving the enum owner.
- Borrowed tuple and struct matches over `(& place)` / `(& lifetime place)`.
  Tuple slot and struct field subpattern bindings follow the borrowed-pattern
  binding rule of section 5.13: a `Copy` slot or field is copied, and any
  other binds a shared reference carrying the scrutinee lifetime.
- Calls and typed operations whose parameter or receiver is `(& lifetime T)`
  or `(&mut lifetime T)`. The ordinary call rules in section 3.10 insert an
  immutable auto-borrow or reborrow when the formal parameter is an immutable
  reference. This rule is identical for stdlib, compiler-owned, user-defined,
  qualified, indirect, lambda, and generated callees: only the resolved
  signature determines whether the argument is borrowed.
- `(set! (array-ref place index) value)` on an owned fixed array or mutable
  reference receiver, and private `__tl_array-push!` on a private dynamic
  buffer. These operations mutate array storage and do not move the owner;
  immutable-reference receivers are rejected.
- Struct field-place assignment `(set! place.field value)` on an owned struct
  receiver or mutable-reference receiver. This mutates only the selected
  field; immutable-reference receivers are rejected.
- Box/reference-place assignment `(set! (deref place) value)` and mutable
  borrows of `(deref place)` through live storage. These operations mutate
  or borrow the boxed storage and do not move the box handle.

Ordinary user-defined function parameters are by-value unless their type is a
reference type. The callee owns every non-reference parameter: `Copy` arguments
are copied and non-`Copy` arguments move. There is no marker, intrinsic, or
inspection rule selected by a function name.

The internal ABI may transport a memory-class `Struct`, `Enum`, tuple, or fixed
array indirectly, but every by-value parameter still exposes semantically
private callee storage. Ordinary type rules permit callee-local mutation of its
fields or elements, and the caller never observes it: a `Copyable` argument's
storage is neither aliased nor mutated, and a move-only argument's source is
moved by the call, so no later read of it exists. The parameter's value is
also fixed at the call: a write made to the argument's place while the call
runs, through a global or through a `&mut` borrow of the same root passed in
another argument, is not visible through the parameter.
Writes through raw pointers into an argument's storage remain the unsafe code's
own obligation. Declare a mutable-reference parameter and pass an explicit
`&mut` borrow when mutation of the caller's aggregate place is intended.

**Whole-place and path moves.** The v1 checker accepts whole-place moves for
locals, parameters, and whole constructor temporaries. It also tracks
owner-consuming direct and nested paths through struct fields, tuple elements,
and fixed-array literal indexes, so moving one tracked path does not move its
siblings. Moving a tracked path marks the root partially moved; later
whole-root owner moves are rejected until every moved path for that root is
reinitialized. `set!` of an `array-ref` to a
supported fixed-array path with an integer literal index reinitializes only
that exact path after the receiver, index, and value have been checked.
Reinitializing one element does not clear sibling moved paths; if it clears the
final moved path for the root, the partial-root marker is removed. Dynamic-array
elements, non-literal indexes, and unsupported path forms do not clear moved
state. Struct field-place
assignment reinitializes the selected tracked path when the
receiver path is supported; local dotted field sugar follows the same rule.
Tuple-element assignment likewise reinitializes the selected literal-index
path.
Box-place assignment updates boxed storage but does not reinitialize a moved
box handle or a part moved out of it; moving a non-Copy `(deref box)` result
moves the whole Box handle. Projecting a field or tuple element through
`(deref box)`, as in `(deref b).count`, reads the boxed storage in place: a
`Copy` projection is copied without moving the box, so `b` stays usable, while
moving a non-Copy projection out of the box is a tracked path below the box
contents, as for a struct field or tuple element of a local: `b` is partially
moved, its other parts stay usable (a `box` pattern binds them the same way),
and a later use of the whole box is rejected. The box storage itself is
reclaimed with its arena; a part left in it that carries a cleanup obligation
must still be discharged. Contents the checker keeps whole, an enum payload or
a recursive type's contents, are reached through the whole box: moving a
non-Copy part out of them moves the whole Box handle, and moving a part that
carries cleanup out of them is rejected. A `deref` projection reads the same way:
a `Copy` result of `(deref (deref b))` or `(deref (deref b).field)` is read
through the inner Box or reference in place, so `b` stays usable whether it is
an owned `(Box (Box T))` or a reference to a `(Box T)`; a non-Copy result keeps
the moving `deref` of section 3.4.1.
Dotted field projection and `tuple-ref` may copy out only copyable fields or
slots, and may move out move-only fields/slots only where this tracked-path
policy accepts the path. Fixed-array reads follow the matrix above: a non-`Copy`
literal-index read moves a tracked path, while a `Copy` read copies. A by-value
`match` of a place follows the same tracked-path rule: it moves only the
payloads, tuple slots or array elements its patterns bind by move, and the
rest of the scrutinee stays initialized (a partial move). Dotted numeric tuple
projection syntax is not introduced.

**Diagnostics.** Move checking must produce source-located diagnostics for:

- Use after move, naming the moved local or path and the move site when known.
- Moving from an uninitialized or already-moved slot.
- Assigning over an initialized cleanup-owning slot. Ordinary non-Copy
  arena-owned values may be overwritten; their old storage becomes unreachable
  until arena reclamation.
- Moving out of an unsupported path such as a private dynamic-buffer
  element, non-literal fixed-array index, box projection, or unsupported
  aggregate path.
- Storing, capturing, or returning a move-only value where the destination
  would outlive the owner scope.
- Moving a non-Copy value or projection out of an ordinary global, naming the
  global and pointing at the attempted by-value read.

Move-while-borrowed and assignment-while-borrowed diagnostics are produced by
the borrow checker (section 3.10), not by move checking. `str` borrowing and
the owned/borrowed text distinction are specified in section 3.11.

An ordinary move-only local can be replaced without an implicit cleanup:

```lisp test=check name=move-ordinary-local-overwrite
(define (replace-owned-local) : i64
  (let [owner : (Box i64) (box 1)]
    (begin
      (set! owner (box 42))
      (deref owner))))
```

The old box storage is reclaimed with its arena. The compiler's
[`compiler-typecheck-move-tests-ok?` regression fixtures](src/tests/compiler_typecheck_tests.tl)
check ordinary field replacement and rejection of initialized cleanup-owning
replacement. The right-hand-side move checks and live-borrow
restrictions still apply to either kind of assignment.

```lisp test=check name=move-copyable-scalar-reuse
(define (copyable-scalar [x : i64]) : i64
  (let [y x]
    (+ x y)))
```

```lisp test=ignore name=move-reject-aggregate-reuse reason="negative non-copyable aggregate example"
(import stdlib.string)

(define (bad-string-reuse [s : String]) : i64
  (let [taken s]
    (string.string-length s)))
```

The `let` binding moves `s` into `taken`; the later `string.string-length`
inspection is a use-after-move even though the helper itself is
non-consuming.

```lisp test=ignore name=move-reject-by-value-function-arg reason="negative move-only call argument example"
(import stdlib.string)

(define (take-string [s : String]) : i64
  (string.string-length s))

(define (bad-call-reuse [s : String]) : i64
  (begin
    (take-string s)
    (string.string-length s)))
```

The call to `take-string` moves `s` because `String` is non-`Copy` and the
parameter is by value; the later read is rejected.

```lisp test=check name=move-copyable-struct-field-projection
(defstruct Counter
  (label String)
  (count i64))

  (define (counter-count [c : Counter]) : i64
  c.count)
```

Reading the `i64` field is non-consuming because the projected field is
copyable. Moving the `String` field out directly is not allowed:

```lisp test=ignore name=move-reject-struct-field-move reason="negative path-move example"
(defstruct Counter
  (label String)
  (count i64))

(define (bad-counter-label [c : Counter]) : String
  c.label)
```

```lisp test=check name=move-match-payload-consumes-scrutinee
(import stdlib.string)

(defenum MaybeName
  (NoName)
  (SomeName String))

(define (name-score [s : String]) : i64
  (string.string-length s))

(define (score [m : MaybeName]) : i64
  (match m
    [(SomeName s) (name-score s)]
    [NoName 0]))
```

The `match` consumes `m`; the `SomeName` arm owns `s` and can pass it to
`name-score`.

```lisp test=ignore name=move-reject-match-scrutinee-reuse reason="negative match move example"
(import stdlib.string)

(defenum MaybeName
  (NoName)
  (SomeName String))

(define (bad-match-reuse [m : MaybeName]) : i64
  (begin
    (match m
      [(SomeName s) (string.string-length s)]
      [NoName 0])
    (match m
      [(SomeName s) (string.string-length s)]
      [NoName 0])))
```

The first `match` moves `m`, so the second `match` is rejected as a
use-after-move.

```lisp test=check name=borrowed-enum-match-non-consuming
(import stdlib.string)

(defenum MaybeName
  (NoName)
  (SomeName String))

(define (borrowed-name-score [s : (& m str)]) : i64
  (string.string-length s))

(define (borrowed-score [m : MaybeName]) : i64
  (match (& m)
    [(SomeName s) (borrowed-name-score s)]
    [NoName 0]))
```

The borrowed `match` inspects `m` without moving it. Payload bindings follow
the borrowed-pattern binding rule of section 5.13; the `String` payload above
binds `s` as `(& m str)`.

#### 4.7.3 Recursive native layout and explicit indirection

Ordinary TypeLisp structs and enums have a default inline native layout
contract. Recursive-by-value aggregate cycles are therefore infinite source
layouts: the compiler rejects them and never inserts a hidden pointer or box
to make the layout finite. A recursive edge must be an explicit finite-size
representation supported by the language:

- A raw pointer field in a C-compatible `(:repr c)` declaration models C
  recursion with the C ABI shape and the unsafe access rules of section 3.4.
  It carries no ownership, lifetime, or nullability guarantee.
- A checked reference field `(& r T)` or `(&mut r T)`, declared through
  `(:lifetimes ...)`, is a non-owning edge under the borrow and lifetime rules
  of section 3.10.
- An owning arena-backed indirection such as `(Box T)` stores only the owning
  handle, so it may reach the aggregate currently being defined and is
  reclaimed with its arena (section 3.4.1).

The finite-layout rule is structural:

- A field or enum payload may directly contain scalar, pointer, reference,
  function, and other finite-size values according to the ordinary type rules.
- A field or enum payload may contain `(Box T)` even when `T` is the aggregate
  currently being defined, because the field stores only the owning box
  handle.
- A field or enum payload that reaches the same inline aggregate type again
  without crossing a box, raw pointer, or reference edge is an infinite layout
  and must be rejected.
- Mutually recursive inline aggregates are checked the same way: every cycle
  in the aggregate layout graph must cross an explicit finite-size edge.

Every default aggregate declaration is checked against this rule.

```lisp test=ignore name=c-recursive-struct-layout-ok reason="positive C-compatible raw-pointer recursive edge"
(defstruct CNode
  (:repr c)
  (value i64)
  (next (Ptr CNode)))
```

```lisp test=ignore name=box-recursive-list-layout-ok reason="positive recursive aggregate layout example"
(defenum ListI64
  (ListNil)
  (ListCons i64 (Box ListI64)))
```

```lisp test=ignore name=box-recursive-tree-layout-ok reason="positive recursive aggregate layout example"
(defenum Tree
  (Leaf i64)
  (Node (Box Tree) (Box Tree)))
```

```lisp test=ignore name=box-reject-unboxed-recursion reason="negative example for inline aggregate cycle checks"
(defenum BadList
  (BadNil)
  (BadCons i64 BadList))
```

`BadList` is rejected for inline representation because `BadCons` contains a
`BadList` payload by value. The accepted forms cross the edge explicitly, for
example with `(Box BadList)`, a raw pointer, or a checked reference.

```lisp test=ignore name=box-reject-arena-escape reason="negative Box region escape example"
(defenum ListI64
  (ListNil)
  (ListCons i64 (Box ListI64)))

(define (bad-box-escape) : (Box ListI64)
  (with-arena scratch
    (box (ListCons 1 (box ListNil)))))
```

`bad-box-escape` is rejected because the outer `box` is allocated inside
`scratch`, so its type is `(in scratch (Box ListI64))`; returning it would let
arena-owned storage escape the scoped region.

---

## 5. Expressions

### 5.1 Literals

| Literal | Syntax | Type |
|---------|--------|------|
| Integer | `42`, `-7` | `i64` |
| Float | `3.14`, `-0.5` | `f64` |
| Boolean | `true`, `false` | `bool` |
| Character | `'A'`, `'\n'`, `'\t'`, `'\0'`, `'\''`, `'\\'` | `char` |
| String | `"hello"` | `String` |
| Unit | `unit` | `unit` |

### 5.2 Variables and scoping

- Global variables: visible everywhere after their definition.
- Function parameters: visible in the function body.
- `let` bindings: visible in the `let` body only.
- `set!` mutates storage bindings in scope (locals, parameters, and globals).
  A global declared by another module is read-only there; only its defining
  module writes it (§4.4.2).
- Variables are looked up in order: local bindings → function parameters →
  globals.

### 5.3 Function calls

```lisp test=ignore name=call-placeholder reason=placeholder
(func arg1 arg2 ...)
```

- Direct calls: the callee is a known function name.
- Indirect calls: the callee is a variable or parameter of function type,
  including a named top-level function passed as a function value.
- The callee expression is evaluated once, before the arguments, and the
  arguments are evaluated left-to-right. The call uses the callable value the
  callee expression produced, and each argument passes the value it had when it
  was evaluated. An argument that assigns or writes the variable, field or
  element that the callee expression or an earlier argument read changes
  neither the function called nor the earlier argument's value. Writes through
  a borrow, a raw pointer or a function the argument calls count too.
- Arguments are passed per the platform calling convention (§11); arguments
  beyond register capacity are passed on the stack.

### 5.4 Arithmetic and logical operators

All operators are prefix functions (or special forms). Evaluated operands run
left-to-right and retain the values they had when evaluated, as call arguments
do (§5.3). Short-circuiting forms evaluate only their selected operands:

| Operator | Signature | Description |
|----------|-----------|-------------|
| `+` | integer integer [integer ...] → integer | Addition |
| `-` | integer integer → integer | Subtraction |
| `*` | integer integer [integer ...] → integer | Multiplication |
| `neg` | integer, f32, f64 → same type | Unary negation |
| `/` | integer integer → integer | Signed division |
| `%` | integer integer → integer | Remainder |
| `bit-and` | integer integer [integer ...] → integer | Bitwise AND |
| `bit-or` | integer integer [integer ...] → integer | Bitwise OR |
| `bit-xor` | integer integer [integer ...] → integer | Bitwise XOR |
| `shl` | integer integer → integer | Left shift |
| `shr` | integer integer → integer | Right shift (arithmetic for signed, logical for unsigned) |

- Integer arithmetic operators require matching operand types and return that
  type.
- Integer `+` and `*` accept two or more operands and are left-associated.
- Integer `+`, `-`, `*`, and `neg` wrap modulo 2^N, where N is the result type
  width. Signed integer results use two's-complement interpretation of those
  wrapped bits.
- Boolean `and` and `or` are short-circuiting macros provided by the implicit
  core macro prelude; they accept any arity of two or more operands.
- Bitwise and shift operators accept integer operands and return the left-hand
  operand type. `bit-and`, `bit-or`, and `bit-xor` accept two or more operands
  and are left-associated. Shift operators accept exactly two operands.
- `+`, `-`, `*`, `/` also operate on `f64` and `f32`; floating-point `+` and
  `*` accept two or more matching operands and are left-associated. `%` is not
  defined on floating-point values and is rejected.
- `neg` accepts integer, `f32`, and `f64` operands and returns the operand
  type unchanged. Integer `neg` follows the wrapping rule above; floating-point
  negation flips the sign bit. Applying `neg` to a nonnumeric operand is a
  type error.
- Integer `/` and `%` trap at runtime when the divisor is zero, or when a
  signed dividend is the minimum value for its width and the divisor is `-1`
  (since the mathematical result is not representable). Both cases abort the
  process with a diagnostic written to stderr and exit status 135.
- `shl` and `shr` trap at runtime when the shift count is outside the range
  `0 <= count < bit_width(lhs)`. Negative counts and counts equal to or
  greater than the left-hand operand's bit width are rejected. Both cases
  abort the process with a diagnostic written to stderr and exit status 129.

### 5.5 Comparison operators

| Operator | Signature | Description |
|----------|-----------|-------------|
| `=` | T T → bool | Equality for supported operands |
| `!=` | T T → bool | Inequality for supported operands |
| `<` | integer integer → bool | Less than |
| `<=` | integer integer → bool | Less than or equal |
| `>` | integer integer → bool | Greater than |
| `>=` | integer integer → bool | Greater than or equal |

- The six comparison operators also accept two `char` operands. They compare
  the operands' unsigned byte values, from 0 through 255. Each result is the
  same as applying that operator to both operand values cast to `i64` (§3.8).
- Float comparisons use the same operators; type checking disambiguates.
- For `f32` and `f64`, a NaN in either operand makes `=`, `<`, `<=`, `>`,
  and `>=` false, and makes `!=` true. Positive and negative zero compare
  equal; infinities follow their numeric ordering. Each operand is evaluated
  exactly once. Floating exception flags and signaling-NaN payload/quieting
  behavior are outside this comparison contract.
- Both equality operators require matching operand types. For aggregates,
  built-in equality is available only in the following two cases.
- Cleanup-free structs, tuples, fixed arrays and enums with visible
  representation compare by value when their leaves are integers, `bool`,
  `char`, `unit`, `f32` or `f64`. Both operators evaluate the left operand once
  before the right operand and compare the values at those points. Equality
  compares corresponding fields or elements recursively. Enum tags must match,
  and only the active variant's payload participates. Padding is ignored.
  Floating-point leaves follow the rules above. `!=` negates the equality result.
- For a cleanup-owning struct or enum with nonzero storage, `=` and `!=`
  compare storage identity. Each operand must be a named local or parameter,
  or a dereference of a named local or parameter holding a checked reference.
  Two places compare equal exactly when they designate the same live owner.
  Comparison reads no fields and transfers no cleanup obligation. These
  operators grant no additional access to opaque names or representations.
- Other struct, enum, tuple and array types have no built-in value equality.
  This includes composites containing cleanup owners and aggregates with
  unsupported leaves. Use a module's explicit equality operation for content
  comparison, including the owner-side hooks described in §7.6.
- String equality uses `(string-eq s1 s2)` or `(string=? s1 s2)`.
- The operands of `=` and `!=` cannot be bare `str`, `bytes`, or `Slice`
  referents, including through region wrappers or when obtained by dereference.

### 5.6 `(if cond then else)` — conditional

- `cond` must be `bool`.
- Both branches must have the same type.
  - When no expected type applies and the two types do not merge, each branch
    in turn is checked again with the other branch's type as its expected
    type.
  - So `(if c 0 n)` with `n : i64` has type `i64`, and a literal that does not
    fit the other branch's type still fails.
  - `match` arms join the same way.
- Returns the value of the taken branch.

`(cond [test expr] ... [else fallback])` is the conditional macro surface
provided by the implicit core macro prelude. It expands to nested `if`
expressions, so each test must type-check as `bool` and all branch result
types must merge using the normal `if` rules. At least one `[test expr]` arm
and a final `[else fallback]` arm are required, and `else` may appear only in
the final arm. An arm may hold several result expressions,
`[test expr ...]`; like a `match` arm body they are evaluated as an implicit
`begin`, and the last one provides the arm result. Qualified calls such as `core.cond` use the same bracket-arm
shape. The flat `(cond test expr ... fallback)` shape is rejected.

```lisp test=ignore name=cond-expression reason=fragment
(cond
  [(= x 0) 10]
  [(= x 1) 20]
  [else 30])
```

`(when cond body...)` and `(unless cond body...)` are unit-valued guard
macros. `when` evaluates its body only when `cond` is true; `unless` evaluates
its body only when `cond` is false. Each form requires at least one body
expression, each body expression must be unit-valued, and multiple body
expressions are evaluated as an implicit `begin`. The whole form has type
`unit`, which makes these forms suitable for side effects and early-return
guards.

```lisp test=ignore name=when-unless-guards reason=fragment
(when (< x 0) (return 0))
(unless (< x 100) (io.println "large"))
```

### 5.7 `(let [name [: type] init] ... body...)` — local bindings

- Declares zero or more local variables.
- Bindings are the leading bracket forms after `let`; the first non-bracket
  form starts the body expression sequence.
- Variables are in scope for the body and for subsequent bindings in the same
  `let` (sequential, not parallel).
- Type annotation is optional. If omitted, the initializer type is inferred.
- The body is one or more expressions. Multiple body expressions are evaluated
  as an implicit `begin`; the last expression provides the `let` result.
- The empty binding wrapper `(let [] body...)` is a no-op body sequence, but a
  missing body is rejected.

### 5.8 `(begin expr ... last_expr)` — sequence

- Evaluates expressions in order.
- Returns the value of `last_expr`.
- `begin` is the explicit grouping form for positions that do not already
  accept expression sequences. Body positions (`let`, `define`, `lambda`,
  `while`, `when`, `unless`, `unsafe`, the arena and resource forms, `test`,
  `defmacro`, scalar `for`, and `match` and `cond` arms) take several
  expressions directly; the opt-in `redundant-begin` lint reports a `begin`
  written as one of their body forms.

### 5.9 `(while cond body...)` — loop

- Evaluates the body while `cond` is `true`.
- The body is one or more expressions. Multiple body expressions are evaluated
  as an implicit `begin`; each body expression must be unit-valued.
- Returns `unit`.
- `(break)` exits the nearest enclosing scalar `while`; `(continue)` jumps to
  that loop's next condition check. Both forms take no operands, have the
  compiler-internal bottom type, and run active resource cleanups and
  `with-arena` resets for scopes they leave.
- `break` and `continue` do not cross lambda/function boundaries, have no
  labels, and cannot carry values. `while` is always unit-valued.

### 5.10 `(set! place expr)` — mutation

- Mutates an existing local, parameter, global, struct-field, tuple-element,
  array-element, Box, or mutable-reference storage place. Inside `unsafe`, a
  struct field reached through a `(MutPtr T)`, as in
  `(set! (deref p).field value)`, is also a place (section 5.20).
- A function `define` or function `extern` declares a callable name, not a
  storage place. Assigning to it is rejected before checking the replacement,
  including through imports. Function-valued storage remains assignable.
- The place is evaluated first, left-to-right through its receiver and
  projections, retaining each receiver and index value before evaluating
  `expr` once. Rebinding a receiver or changing an index does not retarget the
  store: a reference, slice, or Box receiver keeps the storage it selected. A
  by-value array, dynamic-array, struct or tuple receiver is its variable's own
  storage, so assigning that variable in `expr` writes the same storage the
  store then updates, and the two variables never share storage afterwards.
  An array-element place denotes that logical index in the selected
  array: after `expr`, the store checks the current length and uses the current
  buffer, including when `expr` grows the array. Checks needed to read an
  intermediate projection run when that projection is evaluated. The final
  array bounds check follows the value's effects, including for zero-sized
  elements; an earlier trap prevents the remaining evaluation. Field and tuple
  projections of an element read nothing, so an element followed only by them
  is final: `(set! (array-ref a i).f v)` checks `i` after `v`, as
  `(set! (array-ref a i) v)` does. Indexing an element's inline array, or
  reading a reference or Box stored in it, reads that element.
- The type of `expr` must match `var`'s type. Assignment is subject to the
  same move, borrow, and region/lifetime rules as other writes.
- Returns `unit`.
- A place rooted at a global that another module declares is rejected, even
  inside `unsafe`: only the defining module writes its globals (§4.4.2).
- Field mutation uses dotted `(set! place.field value)`. Tuple, array, and
  safe-indirection writes use `(set! (tuple-ref place index) value)`,
  `(set! (array-ref place index) value)`, and
  `(set! (deref place) value)` respectively. The legacy explicit struct and
  array write forms are removed and produce focused migration diagnostics.
- Aggregate mutation through place forms follows the receiver's ownership
  mode: array-element, tuple-element, and field assignment require an owned
  place or a mutable reference receiver; immutable references are rejected.
- Evaluate the destination place exactly once before the right-hand side,
  including each projection, index expression, and intermediate bounds check.
  Capture its storage identity, evaluate the right-hand side once, then store
  its value there. An initialized inline aggregate local, parameter, or global
  retains its storage home when assigned a new value, so an already selected
  field still names that field of the same binding.
  For a dynamic-array element, capture the descriptor storage address and index,
  then resolve its current backing buffer after the right-hand side. In-place
  growth of that descriptor preserves the selected element; assigning a by-value
  dynamic-array variable updates its inline descriptor storage home just like
  any other inline aggregate. Check the captured index against the
  descriptor's current live extent before storing; a removed element traps,
  even when an intermediate check passed before the right-hand side. Nested
  inline projections, including an element of an inline array field, retain
  that same selected element. A failing intermediate bounds check prevents
  right-hand-side evaluation. Zero-size elements retain these evaluations and
  checks.
- `ByteBuf`/`bytes` mutation follows the same rule: byte writes require an
  owned `ByteBuf` place, a mutable reference to a `ByteBuf`, or an exclusive
  `(&mut r bytes)` view. Immutable `(& r bytes)`, `(& r str)`, and `String`
  views are read-only.

The following example illustrates the existing descriptor-capture and inline
projection rules:

```lisp test=run name=set-inline-array-growth exit=42 stdout=""
(defstruct Row
  (tag i64)
  (cells (Array i64 3)))

(define (main) : i64
  (let
    [a : (__tl_dyn-array Row) (__tl_make-array Row 1)]
    (set! (array-ref a 0) (Row 1 (array 10 20 30)))
    (set!
      (array-ref (array-ref a 0).cells 2)
      (begin
        (__tl_array-push! a (Row 2 (array 40 50 60)))
        70))
    (if (= (array-ref (array-ref a 0).cells 2) 70) 42 1)))
```

#### 5.10.1 `(replace! place replacement)` — move-safe replacement

- `place` must be initialized writable owned storage or storage reached through
  a live mutable reference. Supported places are locals, parameters, ordinary
  Copy globals, composed dotted fields, literal tuple slots, fixed-array or
  borrowed-Slice elements with literal/runtime indexes, and explicit `deref`
  projections through `Box` or `&mut`.
- Shared references, places reached through a shared reference anywhere on
  their path (including a `&mut` stored behind one; E0207 as for a `&mut`
  borrow, section 3.10), temporaries/rvalues, raw pointers, moved fields,
  partially moved whole roots, non-Copy globals, globals that another module
  declares (§4.4.2), extern storage, and cleanup-owning or active
  explicit-cleanup places reject. A selected initialized field may be
  replaced while a disjoint sibling remains moved.
- `replacement` has the place value type after expected-type, region, and
  lifetime coercion. The result has that same type and is the independent old
  value. For move-only values ownership transfers once from the place to the
  result and once from the replacement operand into the place.
- Evaluation is ordered: evaluate and reserve the place exactly once, including
  every projection expression and bounds check; evaluate the replacement once
  under a two-phase mutable reservation; then snapshot the old representation
  independently and commit the replacement. An invalid index traps before the
  replacement runs, and no fallible source operation occurs between snapshot
  and store.
- Non-mutating RHS inspection is permitted under section 3.10's two-phase
  rules. Self/whole-subpath moves, conservatively overlapping runtime indexes,
  a second mutation or mutable borrow, and escaping shared borrows reject.
- CTFE supports mutable local scalar storage with the same returned-old-value
  behavior. Unsupported CTFE storage rejects explicitly. Macro code may build
  the same node with `comptime.expr-replace`; generated and parsed forms receive
  identical checks.
- The form is side-effecting and ownership-transferring. It is rejected in
  `foreach`, masked SPMD control flow, reductions/scans, and other
  purity-restricted contexts.

### 5.11 `(ann expr : type)` — type annotation

- Forces `expr` to have the given type.
- Useful for disambiguating literal types.

### 5.12 `(cast expr : type)` — type conversion

See §3.8. Casts cover the full scalar numeric matrix: integer/`char`
widening, narrowing, and truncation; `f64` ↔ `f32` precision changes; and
integer/`char` ↔ float conversions (float → integer truncates toward zero).
A cast yields exactly its target type, so casting a region-tagged numeric scalar
to a plain type drops the tag (§3.9). Aggregates cannot be cast.

### 5.12.1 Zero value of each type

A type is Zero Is Initialization (ZII) when its all-zero storage represents a
valid value that can be read, overwritten, and discarded. The typed forms
`(make-array T N)` and `(__tl_make-array T n)` require a ZII element type at
every length, including zero. They supply zeroed storage without invoking
constructors or allocating for individual elements. A single compiler
classifier supplies the ZII decision and rejection reason for both forms.

To initialize explicit values, use constructors, fixed-array literals
`(array value ...)`, private dynamic-buffer literals, or a loop that
constructs each element. The former `(init)` and `(init : T)` forms are
E0100. `(init arg ...)` is an ordinary call, so a zero-argument function
named `init` cannot be called.

| Type shape | All-zero value | ZII |
|------------|----------------|-----|
| Signed/unsigned integers | numeric zero of that width | yes |
| `f64`, `f32` | `0.0` | yes |
| `bool` | `false` | yes |
| `char` | NUL byte (`'\0'`) | yes |
| `unit` | `unit` | yes |
| `(Ptr T)`, `(MutPtr T)` | typed null raw pointer | yes |
| `(CFunc nullable ...)`, `(CFunc unsafe-nullable ...)` | null C function pointer | yes |
| `(CFunc non-null ...)`, `(CFunc unsafe-non-null ...)` | none | no: `non-null-cfunc` |
| `(Tuple T0 T1 ...)` | every element zero | when every element type is ZII |
| `(Array T N)` | every element zero | when `T` is ZII |
| Default-layout `defstruct` without cleanup | every field zero | when every field type is ZII |
| `defenum` without cleanup | tag 0, which is the first declared variant, with its payload fields zero; payload bytes past those fields are don't-care | when every payload field type of the first variant is ZII; a fieldless first variant always is |
| `String` | `""` (`{null, 0}`) | yes |
| `(__tl_dyn-array T)` | empty buffer (`{null, 0}`) | yes |
| `(Box T)` | none | no: `box` |
| function and closure values | none | no: `function` |
| references `(& r T)`, `(&mut r T)` | none | no: `reference` |
| `never` | none | no: `never` |
| `Expr`, `ExprList` | none | no: `syntax-value` |
| `(:repr c)` structs | none | no: `repr-c` |
| cleanup-owning structs and enums | none | no: `cleanup-owner` |
| any other shape, including opaque aggregates outside their module family and layouts that fail finite-layout analysis | none | no: `unsupported` |

An aggregate that is not ZII reports the reason of one of its parts. A
non-ZII part with another reason takes precedence over a `box` part. For
example, the diagnostic reads `make-array element type T is not
zero-initializable (reason: function)`.

### 5.13 `(match scrutinee [pattern body...] ...)` — pattern matching

- Each arm is a bracket form holding a pattern and one or more body
  expressions. Multiple body expressions are evaluated in order as an
  implicit `begin`; the last expression provides the arm result, exactly as
  in a `let` body.
- Enum scrutinees support variant patterns such as `Red`, `Color.Red`,
  `(Some value)`, and `(Option.Some value)`. Payload positions accept nested
  patterns recursively: bindings, literals, `_`, and further variant patterns.
- Struct scrutinees support constructor-shaped patterns such as `(Point x y)`
  and `(geometry.Point x y)`. Fields are matched by declaration order,
  mirroring constructor calls. Field subpatterns are field bindings, `_`, and
  nested irrefutable struct patterns; refutable field subpatterns such as
  literals or enum variants are rejected. Matching a shared borrowed struct
  `(& S)` binds its fields by the borrowed-pattern binding rule below and does
  not move the owner.
- Tuple scrutinees support the constructor-shaped `(tuple p1 ... pn)` pattern.
  Its arity must exactly match `(Tuple T1 ... Tn)`. Slot subpatterns are
  irrefutable bindings, `_`, or nested tuple, struct, and box patterns, and
  compose in the same recursive positions inside enum payload, struct field,
  and box patterns. Owned move-only tuples are consumed and their bound slots
  transfer left to right; copyable tuples are copied. Matching a shared
  borrowed tuple binds its slots by the borrowed-pattern binding rule below
  and does not move the owner. Tuple access outside a pattern remains
  `(tuple-ref place literal-index)`; numeric dotted syntax is not supported.
- Fixed-array scrutinees support the constructor-shaped `(array p1 ... pn)`
  pattern. Its arity must exactly match `(Array T N)`. Element subpatterns are
  irrefutable bindings, `_`, or nested array, tuple, struct, and box patterns,
  and compose recursively inside array, enum payload, struct field, tuple, and
  box patterns. Owned move-only arrays are consumed and their elements transfer
  from left to right; copyable arrays are copied. Matching a shared borrowed
  array binds its elements by the borrowed-pattern binding rule below without
  moving the owner. The pattern introduces no run-time branch or allocation.
- Borrowed views `(& (Slice T))` and `(&mut (Slice T))`, and borrowed fixed
  arrays `(& (Array T N))` and `(&mut (Array T N))`, support the variable-length
  `slice` pattern. `(slice)` matches a view of exactly 0 elements,
  `(slice p1 ... pn)` a view of exactly n elements, and
  `(slice p1 ... pk & rest)` a view of at least k elements. `rest` is a
  binding or `_`; it binds the remaining elements as `(& lifetime (Slice T))`,
  or `(&mut lifetime (Slice T))` for a mutable scrutinee, with the scrutinee's
  lifetime. `&` is a separate symbol: `(slice x &rest)` is rejected rather than
  read as a binding named `&rest`. The stdlib vector's `view` returns such a
  Slice. Private dynamic buffers are not slice scrutinees, because their
  storage length need not be a collection's live length; `slice-view` names
  the live range.
  - Element patterns are matched in order and may be refutable: literals,
    enum variants, and nested `slice` patterns over Slice-reference elements.
    An element of a `Copy` type binds by value. Any other element binds as an
    immutable reference with the scrutinee's lifetime, as a payload matched
    through `(& place)` does, and its own payload patterns follow the borrowed
    enum rules below; a `String` element binds as `(& lifetime str)`. Through a
    mutable scrutinee a non-`Copy` element binds as `(&mut lifetime T)`, and
    only to a name or `_`. Sibling element and `rest` bindings are disjoint
    borrows of the scrutinee.
  - The pattern composes inside enum payload patterns whose payload is a
    Slice reference; through a borrowed enum, only a shared Slice payload can
    be matched.
  - A match is exhaustive when its arms cover every length. An arm covers its
    lengths when it is `_`, a binding, or a `slice` pattern whose element
    patterns are all irrefutable, so `(slice)` and `(slice x & rest)` together
    are complete. As for enum payloads, arms with refutable element patterns
    do not combine into coverage. A borrowed fixed array needs only its length
    N, and a `slice` pattern that cannot match N elements is rejected.
  - A `slice` arm is unreachable when earlier covering arms already match
    every length it can match, and any arm after an irrefutable `slice`
    pattern, such as `(slice & rest)`, is unreachable like one after `_`.
  - The pattern performs one length comparison (none for a fixed array) and
    the element loads. `rest` is the advanced data pointer and the remaining
    length; it copies no elements and allocates nothing.

  ```lisp test=check name=slice-pattern-sum
  (define (sum [xs : (& (Slice i64))]) : i64
    (match xs
      [(slice) 0]
      [(slice x & rest) (+ x (sum rest))]))
  ```

- Borrowed enum scrutinees written as `(& place)` or `(& lifetime place)`, or
  any scrutinee of shared reference type, use the same variant, wildcard,
  literal payload, and nested variant pattern forms, but inspect the enum
  without moving the owner.
- Borrowed-pattern binding rule. A name bound by a pattern matched through a
  shared reference, at any nesting depth of enum payloads, struct fields,
  tuple slots, and array elements, binds:
  - a `Copy` part (section 4.7.2) by value, a copy of the part;
  - a `(Box T)` part as `(& lifetime T)`, a shared reference to the boxed
    value with the scrutinee lifetime;
  - any other part as `(& lifetime T)`, a shared reference to the part with the
    scrutinee lifetime, where a `String` part binds as `(& lifetime str)`.

  A by-value binding holds no borrow of the scrutinee. There is no reference
  binding mode for a `Copy` part; borrow the whole scrutinee to keep a
  reference. The example after this list shows the rule.
- Owned `(Box T)` scrutinees and owned enum payloads of type `(Box T)` support
  the explicit `(box inner-pattern)` pattern. The form takes exactly one inner
  pattern, reads the boxed `T`, and checks/binds the inner pattern against
  `T`. Inner patterns are irrefutable: bindings, `_`, and nested array, tuple,
  struct, and `(box ...)` patterns. Borrowed box patterns and refutable inner
  patterns are rejected with focused diagnostics. In enum contexts, `(box
  ...)` resolves as an enum variant pattern when the expected enum has such a
  variant.
- `(fields f [p g] ...)` matches a struct by field name wherever a struct
  pattern may appear: a struct or `(& S)` scrutinee, a struct field, tuple
  slot, array element, enum payload, or `(box ...)` payload. A bare `f` binds
  field `f` to a local named `f`; `[p g]` matches field `g` against the
  pattern `p`, so `[local g]` binds field `g` as `local`. `p` is any pattern a
  struct field accepts: a binding, `_`, or a nested irrefutable tuple, array,
  struct, or `(fields ...)` pattern. Fields the pattern does not name are
  ignored, so it stands for the positional struct pattern with `_` in their
  places. It needs at least one entry; naming a field the struct does not
  declare, or naming a field twice, is rejected. Positional struct patterns
  are unchanged.
- `(or p1 p2 ...)` matches when any of its two or more alternatives does,
  trying them left to right. It may be an arm's whole pattern, an enum
  payload sub-pattern at any depth, such as `(Move dst (or (Small) (Large)))`,
  or a `slice` element pattern. Struct field, `(fields ...)` entry,
  `(box ...)`, tuple slot, and array element sub-patterns must stay
  irrefutable, so an or-pattern there is rejected. Every alternative must
  bind exactly the same names, each at the same type, including a `slice`
  pattern's `rest`; the arm body sees the names bound by whichever
  alternative matched. At the top of an enum arm each alternative is itself a
  top-level pattern, so a bare identifier there names a nullary variant:
  `[(or Red Green) ...]`. An alternative that follows one matching every value
  is rejected as unreachable, as an arm after `_` is. Exhaustiveness and
  reachability treat an or-pattern as the union of its alternatives, as if
  each were an arm of its own: an arm covers a variant when one alternative
  does, `slice` alternatives cover the union of their lengths (so
  `[(or (slice) (slice _)) ...]` and `[(slice _ _ & _) ...]` are complete), and
  a `slice` alternative whose lengths earlier arms and alternatives already
  cover is unreachable. A nested or-pattern is irrefutable when one
  alternative is or when its alternatives cover the payload type the way a
  match's arms would. The arm body runs once, for whichever alternative
  matched. Alternatives that bind every name from the same payload position,
  or bind nothing, enter one compiled copy of it straight from their tag or
  literal tests, so the arm dispatches as the separate arms it replaces
  would, in the same jump table. Alternatives that bind from different
  positions get one copy per position; alternatives with refutable payload
  patterns bind first and then join a shared copy. In a match's final arm
  every alternative but the last is tested, so the last `slice` alternative
  there performs no length comparison. A nested or-pattern is tested as the
  whole-arm alternatives it expands to, so `(V (or a b) c)` tries `(V a c)`
  and then `(V b c)`. A varying `foreach` match does not accept or-patterns.
- `or` and `fields` are reserved pattern heads; in expressions `(or ...)`
  remains the short-circuiting boolean macro.
- Scalar scrutinees support literal patterns plus `_`.
- String literal patterns compare string contents, not pointer identity.
  They accept a scrutinee or payload of type `String` or a shared string
  view `(& str)` / `(& lifetime str)`. A bare `str` place, such as
  `(deref text)`, does not accept them; match the `(& str)` view instead.
  Any other scrutinee type is a literal pattern type mismatch (E0206) that
  names the scrutinee and pattern types.
- Bindings in aggregate patterns introduce variables for payloads, fields,
  slots, or elements.
- A bare identifier at the top level of an enum `match` arm, or of one of its
  or-pattern alternatives, resolves as a nullary variant name. It is not a
  fresh catch-all binding; use `_` for that.
- The `_` wildcard matches any remaining value (used for exhaustiveness).
- All arms must return the same type: the type of each arm's last body
  expression. An arm whose type does not merge with the others is checked again
  with their type as its expected type, as `if` branches are (§5.6).
- A `match` that produces an enum or other aggregate result does not allocate
  it; aggregate results follow the return rule in §3.5.1.

In the borrowed match below, `value` binds as `i64`, and `left` and `right`
as `(& tree Tree)`:

```lisp test=run name=borrowed-pattern-binding-rule exit=10 stdout=""
(defenum Tree
  (Leaf i64)
  (Node (Box Tree) (Box Tree)))

(define (sum [tree : (& Tree)]) : i64
  (match tree
    [(Tree.Leaf value) value]
    [(Tree.Node left right) (+ (sum left) (sum right))]))

(define (main) : i64
  (sum (& (Tree.Node (box (Tree.Leaf 3)) (box (Tree.Leaf 7))))))
```

```lisp test=run name=or-pattern-shared-arm exit=42 stdout=""
(defstruct SelectPayload
  (mask i64)
  (dst i64))

(defenum Instr
  (Load i64 i64)
  (EntryArgc i64)
  (Select (Box SelectPayload))
  (Halt))

(define (instr-dst [instr : Instr]) : i64
  (match instr
    [(or (Load dst _) (EntryArgc dst) (Select (box (fields dst)))) dst]
    [Halt -1]))

(define (main) : i64
  (+ (instr-dst (Load 40 7)) (instr-dst (Select (box (SelectPayload 0 2))))))
```

Every alternative binds `dst`, from a positional payload or by name from the
boxed payload struct, and all of them run the same arm body.

```lisp test=run name=or-slice-pattern-lengths exit=42 stdout=""
(define (pair-sum [xs : (& (Slice i64))]) : i64
  (match xs
    [(or (slice) (slice _)) 0]
    [(slice a b & _) (+ a b)]))

(define (main) : i64
  (let
    [items : (Array i64 3) (array 40 2 7)]
    (+ (pair-sum (& items)) (pair-sum (slice-view items 2 1)))))
```

The first arm covers views of zero and one element and the second every
longer view, so the match is exhaustive without `_`.

### 5.14 `(lambda ([param : type] ...) [: ret_type] body...)` — anonymous function

- A lambda expression evaluates to a function value with the declared
  parameter and return types.
- The body is one or more expressions. Multiple body expressions are evaluated
  as an implicit `begin`; the last expression provides the lambda result.
- Non-capturing lambdas lower to deterministic synthetic top-level functions
  and evaluate to static closure descriptor values.
- Capturing lambdas snapshot their captures by value into heap-allocated
  closure environments. Capturable values are integer widths, `bool`, `char`,
  `f64`, raw pointers, function values, `String`, private dynamic buffers,
  tuples/structs/enums (including ones with nested aggregate fields), and a
  directly-captured fixed `(Array T N)` of scalar elements.
- `String` and private dynamic-buffer captures snapshot their fat
  `{ ptr, len }` value onto the heap so the environment can outlive the frame
  that created the handle without dangling; the underlying buffer (`.rodata`
  for string literals, `tl_alloc` for private dynamic buffers) is shared,
  matching aggregate-handle reference semantics. A tuple/struct/enum capture
  shallow-copies its inline storage onto the heap and then recursively
  re-snapshots any nested aggregate fields/payloads so they cannot dangle. A
  scalar fixed-array capture shallow-copies its inline element storage and
  reconstructs the array view on capture-load.
- A fixed array of aggregate elements, and a fixed array reached through an
  aggregate field, are rejected as captures: array elements live inline
  rather than as pointer-sized handles, so a by-value snapshot would require
  per-element deep copies that the capture model does not perform.
- Lambda literals can return the same value categories as named function
  returns, including `String`, enums, structs, private dynamic buffers,
  tuples, and fixed arrays.
- `set!` to captured names is rejected by design. A lambda may assign its own
  parameters and locals, including a local that shadows an outer name, but it
  may not assign a lexical binding captured from an enclosing scope. Captures
  are by-value snapshots, so implicit rebinding would either mutate a hidden
  environment copy or require capture-by-reference semantics that the
  function type does not expose.
- Captured-name assignment is distinct from mutation through explicit storage
  reached by a captured value: `(set! (array-ref buffer index) value)` on a
  captured private dynamic buffer handle is legal when the receiver is
  otherwise mutable, and `Box` and
  mutable-reference APIs define their own explicit storage mutation rules.
- Reference captures follow §3.10.4: a local, non-escaping closure may capture
  immutable references or move a mutable reference into its environment.
  Shared, mutable, and consuming call capabilities remain checker-only facts;
  escaping or fact-erasing closure flows reject.
- A descriptor for an all-Copy environment may itself be copied; the current
  immutable capture model permits copies to share that immutable environment
  storage. A descriptor with any non-Copy capture is move-only. Copying never
  performs a deep clone, allocates a replacement environment, duplicates
  cleanup ownership, or changes the C-facing function-pointer ABI.

```lisp test=ignore name=lambda-lift-immediate reason="integration tests cover executable lambda lifting"
((lambda ([x : i64]) : i64 (+ x 1)) 41)
```

### 5.15 SPMD `foreach`

SPMD (single program, multiple data) execution is data parallelism inside one
task. `foreach` and the companion forms below describe a gang of logical
program instances; an implementation may execute them one at a time or group
them into SIMD lanes. The scalar reference lowering defines the observable
semantics of every SPMD form, and SIMD backend modes must preserve those
semantics for all safe programs; which shapes each backend mode vectorizes,
scalarizes, or rejects is a support matrix specified in section 8, not here.
SPMD creates no independently scheduled OS threads, transfers no ownership
between thread-local arenas, and is separate from the safe task-threading
APIs specified in section 6.5.

Syntax:

```lisp test=ignore name=spmd-foreach-map reason="illustrative function; integration tests cover executable foreach programs"

(define (add-arrays [a : (& (Slice i64))]
                    [b : (& (Slice i64))]
                    [out : (&mut (Slice i64))]
                    [n : i64]) : unit
  (foreach ([i : i64 0 n])
    (set! (array-ref out i) (+ (array-ref a i) (array-ref b i)))))
```

Semantics:

- `(foreach ([i : i64 start end]) body)` executes one logical program instance
  for each integer `i` in the half-open range `[start, end)`. `start` and
  `end` are uniform `i64` expressions evaluated once before the loop; if
  `end <= start`, the loop has zero logical iterations.
- `body` must have type `unit`; the `foreach` expression has type `unit`.
- `replace!` is rejected in every SPMD expression context; no lane-wise
  replacement or silent scalarization is defined.
- Early exits are not part of the SPMD surface: `(return expr)`, recoverable
  `(try expr)` propagation, `(break)`, and `(continue)` are rejected inside
  `foreach` bodies. Per-lane early exit is expressed with varying `while`
  (below), whose loop-carried mask retires each lane independently.
- Programs that do not evaluate lane identity forms must produce the same
  observable result as an ordinary scalar loop over the same range; they must
  not depend on lane width or on an ordering between distinct logical
  iterations. Programs that evaluate `(program-index)` or `(program-count)`
  explicitly observe the selected backend gang shape (see lane identity).
- Private dynamic-buffer bounds checks apply inside `foreach`: indexing past a
  buffer's length traps through the same bounds-check abort path for both
  `array-ref` reads and array-element place writes.

Rank-2 domains. `(foreach ([y : i64 y-begin y-end] [x : i64 x-begin x-end])
body)` executes one logical program instance for each pair `(y, x)` in the
product of the two half-open ranges. Exactly one or two bindings are
accepted: an empty binding list and three or more bindings are diagnosed, not
flattened, and the two coordinate names must differ.

- Both coordinates have type `i64`. All four bounds are uniform `i64`
  expressions evaluated exactly once, in binding order (`y-begin`, `y-end`,
  `x-begin`, `x-end`), before any body effect. No bound sees either
  coordinate.
- All bounds are compared first. If either dimension is empty (`end <=
  begin`), the domain executes zero iterations, even when the other
  dimension's span would overflow.
- Otherwise each span and the domain product `(y-end - y-begin) * (x-end -
  x-begin)` are computed with checked `i64` arithmetic. Overflow traps through
  the bounds-check abort path before the first body effect.
- The scalar reference executes the domain lexicographically in binding
  order: `(y-begin, x-begin)` first, `x` varying fastest, then the next `y`.
- Both coordinates are varying and read-only: `set!` of either is rejected.
  A coordinate passed to a helper is an ordinary varying value there.
- Inside a rank-2 body, the canonical destination index of a varying write
  into shared storage (see Array access below) is the row-major form
  `base + (y - a) * span + (x - b)` for uniform `base`, `a`, and `b`, where
  `span` is `(- x-end x-begin)` over the header's own inner bounds, or the
  bare `x-end` when `x-begin` is the literal `0`. Additive
  terms may appear in any order and grouping, each coordinate exactly once and
  with positive sign. Uniform offsets must be constant across the whole
  domain: literals, outer variables the body never assigns, or closed scalar
  operations on those values. A memory read or call must be evaluated into an
  outer scalar before the `foreach`; body-local values cannot prove a stable
  offset. This also rejects mutation through `foreach-active`. The span's
  bounds must be integer literals or variables bound outside the `foreach`
  that the body never assigns. Because
  the checked domain product keeps `(y - y-begin) * span + (x - x-begin)` in
  `[0, product)`, such writes are disjoint over the whole domain. Any other
  coordinate-dependent destination, including `out[x]` and `out[y]`, is
  rejected; masked branches apply the same rule to their reads and writes.
  Helper bodies and nested `foreach` bodies see no rank-2 coordinate, so a
  row-major write there is rejected.
- Every backend mode keeps the scalar reference's results. The SIMD modes map
  the domain to row-local gangs (#7191):
  - The rows run in source order, in a scalar loop over `y`, and `y` advances
    only after its row completes. Each row is a rank-1 gang loop over
    consecutive `x` values from `x-begin`, ending in the row's own protected
    tail, so no gang reaches into the next row and nothing flattens the two
    coordinates.
  - `y` is uniform within each gang; for the checker both coordinates stay
    varying, so the row-major write rule above is unchanged.
  - `program-index` is the lane within the current row's gang and restarts at
    0 on every row. `program-count` is the full gang width, in a row's partial
    tail as well.
  - An array accessed at `x + R`, such as a row-major index, is read and
    written through a view whose element 0 is element `R + x-begin`. R must be
    row-stable: literals and enclosing `i64` locals the body never assigns,
    borrows `&mut`, or rebinds, combined by `+`, `-` and `*`. It is computed
    once per row, before the row's first gang. A row whose view would start
    before or after its array, or whose span overflows, runs as the scalar
    reference, so an out-of-range access traps at the same element in every
    mode.
  - A body no gang plan covers, such as one with atomic effects or other
    memory shapes, runs each row as the scalar reference, where
    `program-index` is 0 and `program-count` is 1, rather than being
    diagnosed. A row containing `foreach-active` follows the serialized-lane
    rules in this section.

  Rank-1 `foreach` is unchanged.

```lisp test=check name=spmd-foreach-rank2-row-major

(define (fill-tile [out : (&mut (Slice i64))]
                   [base : i64]
                   [y0 : i64] [y1 : i64]
                   [x0 : i64] [x1 : i64]) : unit
  (foreach ([y : i64 y0 y1]
            [x : i64 x0 x1])
    (set! (array-ref out (+ base (+ (* (- y y0) (- x1 x0)) (- x x0))))
          (+ (* y 100) x))))
```

Array access. The core patterns are contiguous map and zip-style kernels over
runtime-sized buffers, reading through `array-ref` and writing through
`(set! (array-ref destination index) value)`:

- Reads may use any SPMD-safe varying `i64` index expression, including
  gather-only reads through an index array such as `xs[ix[i]]`. Each read
  performs the ordinary bounds check for the logical iteration performing it.
- The canonical destination index of a rank-1 `foreach` is the loop index or
  a simple uniform offset from it, such as `i`, `(+ base i)`, or `(- i base)`.
  Rank-2 domains use the row-major form above and `spmd-compact` the slot form
  below.
- A non-atomic assignment to an array element, to a field or tuple element of
  an array element, or to a field of a struct binding is a varying write when
  its receiver, an index on its place path, or its value is varying.
- Private storage is an inline fixed array, struct, or tuple binding declared
  inside the gang (a `let` in the body, or a helper's local or by-value
  parameter), together with the elements, fields, and tuple elements held
  inline in it. Every logical instance owns its copy, so a varying write there
  needs no destination proof. The binding then becomes varying: reads through
  it yield varying values. Everything else is shared storage, including
  storage reached through a reference, slice, dynamic array, or box, and a
  body-local binding of an enclosing `foreach` seen from a nested one.
- A varying write into shared storage must address an array element at the
  canonical destination index; a field or tuple-element place uses the index
  of the nearest array element under it. A varying field or tuple-element
  write that reaches no array element, such as one to a struct declared
  outside the `foreach`, is rejected like `set!` of that binding. This makes
  ordinary writes race-free by construction: no two
  logical instances write the same location. Scatter writes through arbitrary
  varying indexes are rejected; the only overlap-tolerant varying scatter
  surface is the explicit atomic integer helper API below.
- An unmasked write whose receiver, indexes, and value are all uniform is a
  uniform write: every instance stores the same value, as in the scalar
  reference, so it is accepted at any destination index, including a uniform
  one.
- Masked branches (see Masked varying control flow) require the canonical
  destination index for every array-element access, whatever the class of the
  value and whether the storage is private.
- An ordered `spmd-scan` body, including a helper it calls, runs its
  iterations in scalar order, so it may write a varying value through a
  uniform destination index (see SPMD reductions and scans).
- The scalar lane element types are `i8`, `u8`, `i16`, `u16`, `i32`, `u32`,
  `i64`, `u64`, `f32`, `f64`, and `bool`. Bool array storage stays
  byte-compatible (`0` or `1` per element); lowering converts between byte
  arrays and internal masks privately. Varying integer arithmetic keeps the
  modulo wrapping semantics of scalar integer arithmetic.
- Straight-line contiguous numeric maps vectorize `+` and `-` for every
  numeric lane type; `bit-and`, `bit-or`, and `bit-xor` for every integer lane
  type; and `*` for every numeric lane type. AVX2 and AVX-512 implement
  `i8`/`u8` multiplication by splitting adjacent word lanes into low and high
  bytes, multiplying with `vpmullw`, and stitching the low byte of each product
  back together; signed and unsigned lanes therefore preserve the same scalar
  modulo-2^8 result bits. Direct `shl` and `shr` maps vectorize every integer
  lane type, preserving the section 5.4 invalid-count trap on active lanes
  only, including partial tails.
  Numeric `=`, `!=`, `<`, `<=`, `>`, and `>=` maps produce private masks that
  are stored through `bool` array lanes.

Runtime-sized public SPMD inputs and outputs use native `(& owner (Slice T))`
and `(&mut owner (Slice T))` values
are first-class contiguous SPMD sources and destinations, including checked
subviews of fixed arrays and generated vectors. A Slice's data pointer is the
start of its logical zero-based range, and its length supplies the bounds for
every logical access; a nonzero owner offset is therefore invisible to the
`foreach` body. Empty ranges, sub-gang ranges, full gangs, multiple gangs, and
partial tails preserve the scalar reference behavior.

Fixed arrays `(Array T N)`, global or local, and references to them are SPMD
sources and destinations with the same semantics. In SIMD modes a `foreach`
body reads and writes such an array through a view of its whole storage whose
length is the static `N`, so contiguous maps, index-array gathers and
lane-offset gathers from fixed arrays vectorize like their Slice forms, and
every access keeps its bounds check. This applies when every use of the array's
name in the body is an element read or an element store; any other use there
(borrowing the whole array, passing it to a call or to `array-length`, or
assigning the whole variable) keeps the array itself, and the body is then
subject to the ordinary SIMD shape diagnostic.

Shared Slice references permit reads. Mutable Slice references permit reads
and the same statically lane-disjoint contiguous writes as other SPMD buffers.
The ordinary borrow checker continues to enforce owner provenance, exclusive
mutable access, and non-escape rules at call and view boundaries. SIMD modes
vectorize only the proven contiguous access shapes and the explicitly
supported gather-only read surface above; accepting a Slice does not infer an
arbitrary scatter operation. Unsupported varying control or alias shapes are
rejected with a diagnostic. Ordinary scalar `for` and `while` loops are not
implicitly converted into SPMD or SIMD loops.

Generated vector `slots`/`slots-mut` accessors and generated full-slice `slots`
fields may likewise be borrowed into inferred local bindings before a
`foreach` body. Callers do not name the compiler-private dynamic backing type;
the body uses ordinary `array-ref` reads and array-element place writes over
the borrowed view.

Uniform and varying rules:

- Values are uniform by default. The `foreach` index binding is varying: each
  logical program instance has its own `i`.
- Arithmetic and comparisons involving a varying value produce varying
  values. `array-ref` with a varying index produces a varying element value;
  array-element assignment with a varying index or value performs one write per active
  logical program instance.
- There is no public `(varying T)`, vector, or mask type. Those spellings are
  reserved and rejected; varying information is inferred inside `foreach`,
  and vector/mask values are internal to lowering.
- `let` bindings inside the body may be uniform or varying by inference.
  `set!` to a binding declared outside the `foreach` is rejected, except in a
  `foreach-active` body (see Serialized lanes below); reductions must use
  `spmd-reduce`.
- Direct calls to source-known TypeLisp helpers follow the SPMD helper call
  rules below.
- `if`, `match`, and `while` admit varying conditions and scrutinees under
  the masked control flow rules below; all other control-flow inputs must be
  uniform.

Lane identity forms:

- The public source names are the no-argument forms `(program-index)` and
  `(program-count)`. They are deliberately not general variables or
  first-class functions.
- Both forms are valid only in SPMD scope: inside a `foreach` body or the
  `value` expression of `spmd-reduce`. They are invalid in ordinary
  expressions outside SPMD, in `foreach` and `spmd-reduce` start/end/init
  expressions, and in type positions. If nested SPMD is specified later, they
  refer to the innermost SPMD region.
- `(program-index)` has type `i64` and SPMD class varying: the zero-based
  lane slot within the current gang, not the logical loop index. Use the
  index binding for the logical iteration value. `(program-count)` has type
  `i64` and SPMD class uniform: the current backend gang width.
- Scalar backend modes execute one active program instance at a time:
  `(program-index)` is `0` and `(program-count)` is `1`.
- SIMD backend modes group consecutive logical iterations into gangs of
  `(program-count)` lanes. For a gang with logical base index `g`, active
  lane slot `k` executes logical index `(+ g k)` when `(< (+ g k) end)` and
  observes `(program-index) = k` and the shared `(program-count)`.
- `(program-count)` may differ by backend mode, target, and lane element
  type. Programs that evaluate lane identity forms are intentionally
  backend-mode-observable; the compiler need not preserve scalar-equivalent
  exit status, output, or memory contents for them. Safe SPMD programs that
  do not evaluate these forms retain scalar equivalence.
- Ordinary float bit conversions and square root reached through a `foreach`
  body or its source helpers can use scalar-reference lowering. In SIMD
  modes this route requires a body independent of gang identity, `foreach-active`,
  lane collectives, and imported SPMD specializations. Combining these operations
  with a call that requires this route produces a compile-time diagnostic.
- In `spmd-reduce`, lane identity forms are allowed only in the `value`
  expression. Such a value is pure but backend-mode-observable, so the
  reduced result may differ between scalar and SIMD backend modes.

```lisp test=check name=spmd-program-index-foreach

(define (write-lane-ids [idxs : (&mut (Slice i64))]
                        [counts : (&mut (Slice i64))]
                        [n : i64]) : unit
  (foreach ([i : i64 0 n])
    (begin
      (set! (array-ref idxs i) (program-index))
      (set! (array-ref counts i) (program-count)))))
```

In scalar backend modes, `write-lane-ids` stores `0` in every `idxs` element
and `1` in every `counts` element. In a SIMD backend mode with gang width `W`,
each full gang stores indexes `0` through `W - 1` and count `W`; a
non-divisible tail stores only the active prefix of those lane indexes.

```lisp test=check name=spmd-program-index-empty-range

(define (empty-lane-ids [out : (&mut (Slice i64))]) : unit
  (foreach ([i : i64 0 0])
    (set! (array-ref out i) (+ (program-index) (program-count)))))
```

```lisp test=check name=spmd-program-index-tail

(define (write-tail-lane-ids [out : (&mut (Slice i64))]) : unit
  (foreach ([i : i64 0 13])
    (set! (array-ref out i) (+ (* (program-count) 100) (program-index)))))
```

```lisp test=check name=spmd-program-index-reduce
(define (sum-lane-slots [n : i64]) : i64
  (spmd-reduce sum ([i : i64 0 n]) 0 (program-index)))
```

Tail behavior:

- The range has exactly `max(end - start, 0)` logical iterations; scalar
  lowering executes them one at a time. SIMD lowering must use an internal
  active-lane mask for tails so lengths `0`, less than the lane width,
  exactly one lane width, and not divisible by the lane width all produce
  the same observable result.
- Inactive lanes — tail lanes and lanes disabled by masked control flow —
  execute no source expressions and perform no source-visible effects: no
  bounds checks, loads, stores, atomics, traps, or calls. Their lane identity
  values are not observable.

SPMD helper calls:

- A direct call to a source-known, non-dispatch, non-extern TypeLisp helper
  whose body is available in the same whole-program compile is valid SPMD
  source when its varying arguments and result are scalar lane values and its
  body fits the same SPMD-safe expression surface as the containing `foreach`
  or masked branch. The compiler may inline the helper or compile it out of
  line through a compiler-private masked call ABI; observable behavior
  matches the scalar reference semantics either way. In particular each
  argument is evaluated exactly once per active lane, left to right, before
  the helper body, whether the body reads its parameter once, several times,
  or not at all.
- An ordinary helper that reaches a scalar float bit conversion or square root
  can also run through its ordinary scalar ABI for each active iteration.
  Its parameters and result must be scalar lane values. The compiler checks
  the direct, acyclic call graph for numeric computation, local updates, and
  checked reads of fixed numeric tables. A callee may use its own fixed
  arrays and plain records of scalar fields. References, writes to shared
  storage, extern calls without this proof, indirect calls, and cleanup
  invalidate this proof. The same checked property can accompany an archived
  implementation. The restrictions on combining scalar-reference lowering
  with gang-dependent operations continue to apply.
- The private ABI introduces no public `(varying T)`, vector, or mask source
  types and no user-denotable helper symbols; helpers keep their ordinary
  scalar signature outside SPMD contexts. Hidden helper variants receive the
  current active mask (tail, enclosing region, and masked-branch condition
  masks), and inactive lanes inside a helper obey the inactive-lane rule
  above.
- Uniform arguments use the ordinary scalar value representation; varying
  arguments are scalar lane values. Results may be `unit`, a uniform scalar,
  or a varying scalar lane value; aggregate, string, array, and function
  returns are rejected.
- For same-program helpers, the AVX2 private ABI represents active masks,
  varying arguments, and mask arguments as full 256-bit values in caller-owned
  32-byte stack-block slots. The caller passes the block address in `%r10`;
  varying and mask results use `%ymm0`. Uniform arguments and results retain
  the platform scalar ABI. The caller places the block after the platform's
  outgoing shadow and stack-argument layout, so ordinary uniform arguments and
  callee-owned call storage do not overlap it. The block is private to one call
  and remains valid until that call returns. Imported package helpers remain
  limited to the scalar and AVX-512 private ABIs.
- Function values and indirect calls, ordinary extern calls, `defdispatch`
  logical calls, and recursion through SPMD helpers are deferred by design;
  they are rejected with diagnostics naming the specific boundary rather than
  silently scalarizing.
- Metadata schema v2 in section 5.17.1 can describe compiler-private
  specializations stored in a package runtime archive. A direct imported
  package call may select such a specialization only when the canonical helper
  name and ordinary signature match and the consumer supports its `abi`,
  backend, lane count, positional argument classes, result class, and
  `index-param`. The call uses the record's exact hidden archive symbol.
  Missing metadata, signature mismatches, unsupported ABIs, and absent requested
  specializations are diagnostics rather than scalar fallbacks.

Masked varying control flow:

- An `if` condition inside `foreach` may be varying when it has type `bool`.
  A varying `if` creates two masked regions: the then region is active for
  lanes where the parent active mask and the condition are both true; the
  else region for lanes where the parent mask is true and the condition is
  false. Nested varying `if` composes masks by intersection with the
  enclosing active mask; exiting a branch restores the parent mask.
- Tail masks are part of the parent active mask; inactive lanes obey the
  inactive-lane rule above.
- The scalar reference semantics is normative: execute the range in
  increasing `i`, evaluate the condition for that logical iteration, and
  evaluate exactly the selected branch. SIMD lowering must produce the same
  observable result for every safe program.
- Both branches must have the same type: `unit` or a scalar lane value
  (`i8`, `u8`, `i16`, `u16`, `i32`, `u32`, `i64`, `u64`, `f32`, `f64`, or
  `bool`). Aggregate, string, function, array, and vector/mask results are
  deferred by design.
- Branch bodies may use local `let`, `begin`, nested varying `if`, varying
  `match` over scalar lane values, supported arithmetic/comparison/boolean
  operators, contiguous `array-ref` reads and array-element place writes over lane element types, and
  accepted SPMD helper calls. Array indexes must still be the `foreach` index
  or a simple uniform offset from it. An array-element assignment in a masked branch writes
  only active lanes; `array-ref` reads and checks bounds only for active
  lanes.
- Integer masked value lanes support `bit-and`, `bit-or`, and `bit-xor` for
  every contiguous integer array lane type (`i8`/`u8` through `i64`/`u64`).
  Leading integer literals are contextually typed from the other operand.
  These operators do not accept `f32` or `f64` lanes.
- Masked `shl` and `shr` value lanes support every integer lane type in AVX2
  and AVX-512 modes. Signed `shr` is arithmetic and unsigned `shr` is logical.
  The section 5.4 shift-count rule remains normative: an invalid count traps
  only when its lane is active after intersecting the current branch and tail
  masks.
- Side effects other than supported contiguous array-element place writes and explicit
  `stdlib/atomic.tl` integer element operations are rejected in masked
  branches. This includes `set!` to bindings declared outside the `foreach`,
  formatted output, file/process I/O, `panic`/`error`, allocation whose result
  escapes the branch, nested `foreach`/`spmd-reduce`, and calls outside the
  accepted SPMD helper surface. A `foreach-active` body in a masked branch is
  scalar code and follows the Serialized lanes rules below instead.
- `match` on a varying scalar lane or enum scrutinee supports literal
  patterns, enum tag arms, wildcard arms, and catch-all or enum payload
  bindings whose bound type is a scalar lane value. A varying `match` creates
  one masked arm region per arm; each logical lane evaluates exactly the
  first matching arm, and arm bodies follow the masked branch restrictions.
  Other pattern bindings (aggregate, string, borrowed, function, array) are
  deferred by design.
- A `while` condition inside `foreach` may be varying when it has type
  `bool`. Each loop carries an internal active mask: the first condition
  evaluation uses the parent active mask, and each later evaluation uses only
  lanes whose previous condition was true. The body executes under the
  intersection of the parent, tail, loop-carried, and current-condition
  masks. A lane exits the loop permanently once its condition is false — the
  SPMD form of per-lane early exit — and the whole loop exits once no lane
  remains active.
- Varying `while` bodies follow the masked branch restrictions, including
  nested varying `if`/`match`/`while`. Uniform `while` inside masked
  branches, early exits, gather/scatter through index arrays inside masked
  branches, overlapping ordinary writes, and general atomics are rejected.
- Unsupported constructs in masked branches are rejected at
  type-check/lowering time with diagnostics naming the SPMD
  masked-control-flow restriction. Scalar backend modes do not accept a
  broader masked source surface than SIMD backend modes, and a SIMD backend
  mode that does not implement a masked construct rejects it with a
  diagnostic rather than silently scalarizing (support matrix in section 8).

Explicit SPMD atomic scatter:

- `(import stdlib.atomic)` provides sequentially consistent atomic
  helpers for owned `AtomicI32Buffer` and `AtomicI64Buffer` elements:
  `atomic-i32-load`, `atomic-i32-store!`, `atomic-i32-add!`,
  `atomic-i32-fetch-add!`, and the corresponding `i64` helpers.
- `i32-buffer` and `i64-buffer` allocate zero-initialized owned storage. Atomic
  operations borrow the matching buffer, take an `i64` index, and use the
  element type for add or store values. The private backing storage uses the
  compatibility representation, but no public atomic operation accepts an
  unsized array. There is no public memory-order parameter; all helpers are
  sequentially consistent.
- Inside `foreach`, the helper index and value arguments may be varying. This
  is the only overlap-tolerant varying scatter update in the source surface;
  ordinary array-element assignment with a varying non-contiguous index remains
  rejected.
- Atomic helpers synchronize only the exact element they operate on. They do
  not make surrounding non-atomic data race-free and do not permit
  unsynchronized mutation of other fields or array elements.
- Scalar lowering is the reference order: logical iterations execute
  left-to-right. SIMD backend modes may scalarize atomic scatter bodies.
  Masked branches and tails execute an atomic operation only for active
  logical instances; inactive lanes obey the inactive-lane rule above.
- `spmd-reduce` value expressions remain pure: atomic helper calls are
  rejected there along with other function calls and side effects.

```lisp test=check name=spmd-masked-if-scalar-fallback

(define (clamp-positive [xs : (& (Slice i64))] [out : (&mut (Slice i64))] [n : i64]) : unit
  (foreach ([i : i64 0 n])
    (if (< (array-ref xs i) 0)
        (set! (array-ref out i) 0)
        (set! (array-ref out i) (array-ref xs i)))))
```

```lisp test=check name=spmd-masked-if-tail

(define (copy-even-tail [xs : (& (Slice i64))] [out : (&mut (Slice i64))] [n : i64]) : unit
  (foreach ([i : i64 0 n])
    (if (= (% i 2) 0)
        (set! (array-ref out i) (array-ref xs i))
        (set! (array-ref out i) 0))))
```

```lisp test=check name=spmd-masked-if-nested

(define (classify [xs : (& (Slice i64))] [out : (&mut (Slice i64))] [n : i64]) : unit
  (foreach ([i : i64 0 n])
    (let
      [x : i64 (array-ref xs i)]
      (if (< x 0)
          (set! (array-ref out i) -1)
          (if (= x 0)
              (set! (array-ref out i) 0)
              (set! (array-ref out i) 1))))))
```

SPMD reductions and scans:

Reductions and scans are explicit expression forms.

```lisp test=check name=spmd-reduce-sum-i64

(define (sum-i64 [xs : (& (Slice i64))] [n : i64]) : i64
  (spmd-reduce sum ([i : i64 0 n]) 0 (array-ref xs i)))
```

```lisp test=check name=spmd-reduce-any-bool

(define (contains-zero [xs : (& (Slice i64))] [n : i64]) : bool
  (spmd-reduce any ([i : i64 0 n]) false (= (array-ref xs i) 0)))
```

```lisp test=check name=spmd-reduce-max-seeded

(define (max-i64-seeded [xs : (& (Slice i64))] [n : i64] [seed : i64]) : i64
  (spmd-reduce max ([i : i64 0 n]) seed (array-ref xs i)))
```

```lisp test=check name=spmd-scan-sum-i64

(define (scan-prefix-sum [xs : (& (Slice i64))] [out : (&mut (Slice i64))] [n : i64]) : unit
  (spmd-scan
    sum
    ([i : i64 0 n] [prefix : i64 0])
    (array-ref xs i)
    (set! (array-ref out i) prefix)))
```

```lisp test=check name=spmd-compact-positive-i64

(define (compact-positive
  [xs : (& (Slice i64))]
  [out : (&mut (Slice i64))]
  [n : i64]) : i64
  (spmd-compact
    ([i : i64 0 n] [slot : i64 0])
    (> (array-ref xs i) 0)
    (set! (array-ref out slot) (array-ref xs i))))
```

Syntax:

- `(spmd-reduce op ([i : i64 start end]) init value)` evaluates to one scalar
  result.
- `(spmd-scan op ([i : i64 start end] [prefix : T init]) value body)`
  evaluates a range-wide inclusive scan and has type `unit`. `prefix` is
  visible only in `body`.
- `(spmd-compact ([i : i64 start end] [slot : i64 init]) keep? body)`
  filters a logical input range into contiguous output slots and evaluates to
  the final output cursor. `i` is visible in `keep?` and `body`; `slot` is
  visible only in `body`.
- `(spmd-broadcast value lane)` evaluates `value` for the selected source
  lane in the current SPMD gang and makes that scalar value available to
  every active lane in the gang.
- `(spmd-shuffle value lane)` evaluates `value` in the current SPMD gang and,
  for each active destination lane, returns the value from the selected
  active source lane in that same gang.
- `op` is a fixed operator symbol, not an expression: `sum`, `min`, `max`,
  `all`, or `any`. The range clause has the same half-open `[start, end)`
  meaning as `foreach`.

Evaluation and empty ranges:

- `start`, `end`, and `init` are uniform expressions evaluated once before
  any logical iteration. `init` is the accumulator seed and the empty-range
  result.
- `value` is evaluated once for each logical `i` in increasing index order in
  the scalar semantics. If `end <= start`, `value` is not evaluated.
- For `spmd-reduce`, the semantic result is the same as a scalar left fold:
  - `sum`: `acc = (+ acc value)`.
  - `min`: `acc = (if (< value acc) value acc)`.
  - `max`: `acc = (if (> value acc) value acc)`.
  - `all`: `acc = (and acc value)`.
  - `any`: `acc = (or acc value)`.
- For `spmd-scan`, the same accumulator update happens before `body` on each
  iteration. The `prefix` binding visible in `body` is the inclusive value
  after combining the current iteration's `value`; `value` and `body` are
  skipped for empty ranges.
  Unmasked writes in a scan body, and in a helper the body calls, may store
  any value, uniform or varying, through a uniform destination index; each
  iteration's writes happen in scalar scan order, so the last iteration's
  store remains. A varying destination index still needs the canonical
  destination index, and a `foreach` inside such a helper is a parallel body
  again.
- For `spmd-compact`, `start`, `end`, and `init` are evaluated exactly once in
  that source order. Logical inputs are visited with `i` increasing from
  `start` to `end - 1`. `keep?` is evaluated exactly once per logical input.
  A false predicate skips `body` and leaves the cursor unchanged. A true
  predicate binds `slot` to `init + selected-before`, evaluates `body` once,
  then advances the cursor by one. Empty and all-false ranges therefore return
  `init`; otherwise the result is `init + selected-count`.
- Before evaluating a selected `spmd-compact` body, the implementation checks
  that `slot + 1` is representable as `i64`. `slot == 9223372036854775807`
  traps through the standard bounds-check abort path before any body effect.
  Unselected inputs do not perform this check, so an all-false range may
  validly retain the maximum `i64` cursor.
- Integer `sum` uses the modulo-wrapping integer `+` semantics.
- `f32` and `f64` `sum` use the ordered scalar `+` semantics of an explicit
  loop in scalar backend modes. SIMD backend modes may use deterministic
  horizontal lane grouping for eligible contiguous array folds; strict
  bit-for-bit scalar floating-point accumulation order is reserved for future
  FP policy controls. No fast-math reassociation is enabled. NaN payload/sign
  propagation and rounding therefore follow the documented scalar order or
  the backend mode's fixed horizontal tree.

Type rules:

- `sum` supports `i32`, `i64`, `f32`, and `f64`. `min` and `max` support
  `i32` and `i64`. `all` and `any` support `bool`.
- `init` and `value` must have the same supported type for the chosen `op`,
  and the `spmd-reduce` result type is that same type.
- `spmd-scan` uses the same operators but supports only `i32`/`i64` for
  `sum`/`min`/`max` and `bool` for `all`/`any`. `f32`/`f64` scans are
  rejected with a diagnostic noting that floating-point scan ordering is
  deferred by design. `prefix` has the same type as `init` and `value`.
- Narrow integer widths, unsigned integer widths, `char`, `String`, structs,
  enums, tuples, arrays, function values, and vector/mask values are rejected
  as reduction types. `f32` remains rejected for `min`/`max`, as does `f64`.

Backend coverage: scalar lowering covers every supported operator/type
combination above. SIMD backend modes vectorize eligible contiguous array
folds and checked gather-only folds through either an i64 index array or
`i + offsets[program-index]`, and otherwise keep scalar semantics rather than
changing source behavior. AVX2 and AVX-512 also vectorize a canonical
range-wide `spmd-scan` whose value is `input[i]` and whose body directly stores
`prefix` to `output[i]`: full gangs use an inclusive carry-seeded vector prefix
and an in-order scalar tail resumes from the final gang prefix. Other scan
shapes retain the scalar reference lowering. Per-backend matrices are specified
in section 8. Eligible `spmd-shuffle` expressions over the numeric types above
use native AVX2/AVX-512 permutations in `foreach` maps and reduction value
plans.

Purity and varying rules:

- The `value` expression may use the varying index, `(program-index)`,
  `(program-count)`, private dynamic-buffer reads (including pure
  gather-only reads such as `values[indexes[i]]` and
  `values[i + offsets[program-index]]`),
  arithmetic/comparison/boolean operators over supported types,
  `spmd-broadcast`, `spmd-shuffle`, and local `let` bindings whose values
  satisfy the same rules.
- `value` must not perform writes or other side effects. In particular,
  `set!`, formatted output, file I/O, `panic`/`error`, nested
  `foreach`/`spmd-reduce`/`spmd-scan`, and user-defined calls with varying
  arguments are rejected.
- `spmd-scan` applies the same purity and index restrictions to `value`.
  `body` must have type `unit` and follows the `foreach` effect, call, and
  control-flow restrictions, except that a write through a uniform
  destination index needs no disjoint destination (see Evaluation and empty
  ranges); nested public SPMD constructs are rejected.
- `spmd-compact` requires both declared binders and all three bound/seed
  expressions to have type `i64`; the two binder names must be distinct.
  `keep?` has type `bool`, may be varying, and follows the ordinary safe SPMD
  read and expression rules. `body` has type `unit` and follows the `foreach`
  effect, call, control-flow, and nested-SPMD restrictions.
- The compact `slot` is a read-only varying binding. A varying write into
  shared storage in `body`, including one propagated through an accepted
  direct helper, must use the canonical destination index: exactly `slot`,
  `slot + uniform`, `uniform + slot`, or `slot - uniform`, even when the
  written value alone is varying. The logical input index `i` may be
  used for ordinary SPMD-safe reads and computation but never proves a compact
  destination write disjoint. This makes selected output writes contiguous by
  construction while retaining the normal bounds checks on every write.
- `spmd-compact` uses its ordered scalar reference lowering in scalar, AVX2,
  and AVX-512 backend modes; no native SIMD compact path is selected.
- Reductions by mutating an outer variable inside `foreach` are rejected. Use
  `spmd-reduce` so scalar and SIMD lowering share one explicit accumulator
  contract.

Cross-lane operations:

- `spmd-reduce`, `spmd-scan`, `spmd-broadcast`, and `spmd-shuffle` are the
  public cross-lane source operations.
- `spmd-broadcast` and `spmd-shuffle` are valid only inside a `foreach` body,
  the `value` expression of `spmd-reduce`, or a `spmd-scan` body. They are
  invalid in ordinary expressions, type positions, `foreach` bounds,
  `spmd-reduce` start/end/init expressions, and `spmd-scan`
  start/end/init/value expressions.
- Both support `i32`, `u32`, `i64`, `u64`, `f32`, and `f64` values, and both
  have the value's type as their result type.
- `spmd-broadcast`: `lane` must be a uniform `i64` source-lane slot. If
  `value` is varying, the result is varying; if uniform, it stays uniform.
- `spmd-shuffle`: `lane` has type `i64` and may be uniform or varying. The
  result SPMD class follows `value`; a varying selector does not make a
  uniform `value` varying.
- In scalar backend modes the current gang has one active lane: source lane
  `0` returns `value`, and any other source lane traps through the standard
  out-of-bounds abort path.
- In SIMD backend modes the source lane must be active in the current gang:
  full gangs accept `0 <= lane < gang-width`; tail gangs accept only active
  source lanes. Inactive source lanes trap through the standard out-of-bounds
  abort path. Active destination selectors are validated in increasing logical
  lane order. Inactive tail destination lanes do not evaluate either shuffle
  operand, perform memory effects, or participate in fault selection.
- IR and backend work may add private horizontal-reduction primitives as
  needed to implement `spmd-reduce`; those primitives are not user-denotable
  source operations.

Serialized lanes:

```lisp test=check name=spmd-foreach-active-histogram

(define (histogram [keys : (& (Slice i64))] [counts : (&mut (Slice i64))] [n : i64]) : unit
  (foreach ([i : i64 0 n])
    (foreach-active [lane : i64]
      (let [key : i64 (lane-value (array-ref keys i))]
        (set! (array-ref counts key) (+ (array-ref counts key) 1))))))
```

- `(foreach-active [lane : i64] body...)` runs its body once for each active
  lane of the current gang, one lane at a time, in increasing lane order. It
  has type `unit`; the body forms run as a `begin` whose type must be `unit`.
  The global effect order is the logical index order, gang-major and
  lane-minor, so `histogram` above counts colliding keys exactly as a scalar
  loop would.
- It is valid only directly inside a `foreach` body, including masked `if`,
  `cond` and `match` arms, varying `while` bodies and nested masks, where it
  runs only the lanes those regions leave active; serializing the lanes of a
  masked branch is its main use. It is rejected outside a gang, in
  `spmd-reduce` values and `spmd-scan`/`spmd-compact` bodies, and nested in
  another `foreach-active`.
- `lane` is a read-only uniform `i64`: the running lane's slot in the current
  gang, numbered like `(program-index)` and `spmd-broadcast` source lanes. In
  scalar backend modes it is always `0`.
- Varying values from outside the body are hidden inside it: reading the
  `foreach` index, a varying `let` binding or `(program-index)` directly is
  rejected with a diagnostic naming it, as are capturing one in a lambda and
  `set!` of a varying binding. A value bound inside the gang that is not a
  scalar lane value, such as a function, tuple, struct, array or reference, is
  hidden too, since it can hold a closure over varying values; bind it outside
  the `foreach` or inside the body. `(lane-value v)` gives the running lane's value
  of `v` as a uniform value. `v` must have a scalar lane type (`i8`, `u8`,
  `i16`, `u16`, `i32`, `u32`, `i64`, `u64`, `f32`, `f64` or `bool`) and only
  read gang values: bindings, literals, operators, casts, `if`, `let`, and
  array, field and tuple reads, with no writes or calls. `lane-value` is valid
  only in a `foreach-active` body and does not nest.
- Since one lane runs at a time, the body is scalar code: array-element
  writes at any checked index, including colliding ones, `set!` of bindings
  declared outside the `foreach`, and calls to ordinary helpers and
  `stdlib/atomic.tl` operations with uniform arguments are accepted.
  `return`, `break`, `continue`, `try`, nested `foreach`, `spmd-reduce`,
  `spmd-scan`, `spmd-compact`, `spmd-broadcast` and `spmd-shuffle` are
  rejected. Every ordinary bounds, ownership, alias and extern-call check
  applies; the body is a loop body, so it cannot move an owner declared
  outside it.
- A fault in the body traps at the first faulting logical index, after the
  bodies of every earlier index have run. Inactive lanes, both tail lanes and
  masked-out lanes, run nothing. Cleanup and panics behave as in a scalar loop
  nested in the gang.
- Cost: one scalar iteration of the body per active lane.
- Scalar backend modes run the body once per logical index with `lane` `0`.
  SSE2, AVX2 and AVX-512 run native gangs for an `i64` range whose
  surrounding gang expressions support masked lowering at one element
  width. Those expressions determine the gang width. A body consisting only
  of serialized work uses the backend's `i64` gang width (2, 4 or 8).
  In a rank-2 row, a contiguous array access may add a row-stable signed
  offset to the inner index. Only active elements undergo bounds checks.
  The backend visits set bits from lowest to highest, using constant bits for
  a full range, low bits for a short tail, or the bits of a branch predicate.
  It may evaluate independent, nontrapping gang expressions together. Reads
  that can observe an earlier lane's writes and expressions that can trap
  run in logical index order, including when they precede `foreach-active`.
  A lane's checked reads and scalar calls retain their source order.

Runtime-dispatched SIMD variants:

Runtime dispatch is declared with a top-level `defdispatch` item. The logical
name is the callable API; each variant names an ordinary top-level function
compiled for one backend mode.

```lisp test=ignore name=simd-dispatch-declaration reason="illustrative dispatch declaration; integration tests cover executable dispatch programs"

(define (add-arrays-scalar [a : (& (Slice i64))]
                           [b : (& (Slice i64))]
                           [out : (&mut (Slice i64))]
                           [n : i64]) : unit
  (foreach ([i : i64 0 n])
    (set! (array-ref out i) (+ (array-ref a i) (array-ref b i)))))

(define (add-arrays-avx2 [a : (& (Slice i64))]
                         [b : (& (Slice i64))]
                         [out : (&mut (Slice i64))]
                         [n : i64]) : unit
  (foreach ([i : i64 0 n])
    (set! (array-ref out i) (+ (array-ref a i) (array-ref b i)))))

(define (add-arrays-avx512 [a : (& (Slice i64))]
                           [b : (& (Slice i64))]
                           [out : (&mut (Slice i64))]
                           [n : i64]) : unit
  (foreach ([i : i64 0 n])
    (set! (array-ref out i) (+ (array-ref a i) (array-ref b i)))))

(defdispatch add-arrays
  (scalar add-arrays-scalar)
  (avx2 add-arrays-avx2)
  (avx512 add-arrays-avx512))

(define (main [a : (& (Slice i64))]
              [b : (& (Slice i64))]
              [out : (&mut (Slice i64))]
              [n : i64]) : unit
  (add-arrays a b out n))
```

Rules:

- The first item in each variant pair is an ISA name: `scalar`, `avx2`, or
  `avx512`. `scalar` is required and is the fallback on every target; `avx2`
  and `avx512` are optional; unknown ISA names are rejected. The `avx512`
  dispatch path requires AVX-512 Foundation, AVX-512BW, AVX-512DQ, and the OS
  ZMM/opmask state needed to execute it, because `avx512` variants may emit
  byte-lane BW instructions and DQ `vpmullq` for `i64`/`u64` multiplication.
- Variant item order is not semantic. The resolver always prefers the best
  runnable listed variant in this order: `avx512`, then `avx2`, then
  `scalar`.
- All variants must be top-level functions with identical parameter and
  return types; the logical dispatch name has that same function type.
- The scalar variant is compiled in scalar mode. ISA variants are compiled
  with their declared backend mode; unsupported body shapes produce
  backend-mode diagnostics rather than silently changing semantics.
- A call to the logical name type-checks like a call to the shared signature.
  Lowering may emit a small wrapper, an indirect call through a cached
  function pointer, or equivalent target code, but the selected body must
  produce the same observable result as the scalar body for all safe programs
  that do not evaluate lane identity forms. A variant that evaluates
  `(program-index)` or `(program-count)` exposes the selected backend mode by
  construction; libraries should only put such functions behind a dispatch
  API when that observation is intended.
- Feature detection happens on the first call to each logical dispatch
  function and the selected target is cached for the life of the process. An
  implementation may instead resolve at program startup if that has the same
  observable behavior.
- Selection may use the same CPUID/XGETBV capability checks exposed by
  `stdlib/cpu.tl` (`runs-avx2?`, `runs-avx512?`), but user code does not
  need to import `stdlib/cpu.tl` to use a dispatched function. Variant
  selection runs no user variant body and performs no user-visible I/O; it
  may read CPU/OS capability state and update hidden dispatch-cache storage.
- A dispatch declaration creates a value-namespace binding for the logical
  name and conflicts with an existing value declaration of that name. Variant
  functions remain ordinary declarations; imported modules call the logical
  name through the normal qualified or selected import rules, and the variant
  functions are ordinary values reachable the same way.
- Diagnostics must cover missing scalar fallback, duplicate variants for the
  same ISA, unsupported ISA names, unknown variant function names, mismatched
  signatures, using the logical dispatch name as one of its own variants, and
  using another dispatch declaration as a variant. The last two rules exclude
  recursive dispatch declarations, whose resolver cycles have no specified
  model.

Reserved and deferred surface:

- Public SIMD vector types, public mask types, and `(varying T)` spellings.
- Non-atomic scatter writes and non-contiguous memory operations beyond
  gather-only reads.
- Lane extraction/insertion, floating-point scans, and general atomics beyond
  the explicit integer element helpers.
- Out-of-line SPMD calls to function values/indirect callees, ordinary extern
  callees, `defdispatch` logical names, and recursive helpers.
- `String`, struct, enum, tuple, function, and nested array lane values.
- Nested public SPMD constructs, task parallelism, multicore scheduling, and
  public AVX-specific intrinsics.

Negative examples:

```lisp test=ignore name=spmd-reject-uniform-masked-while reason="uniform while inside masked branches is rejected"

(define (clear-prefix [xs : (& (Slice i64))] [out : (&mut (Slice i64))] [n : i64]) : unit
  (foreach ([i : i64 0 n])
    (if (< (array-ref xs i) 0)
      (while (> n 0)
        (set! (array-ref out i) 0))
      unit)))
```

```lisp test=ignore name=spmd-reject-non-atomic-scatter reason="non-atomic scatter writes are rejected"

(define (permute [xs : (& (Slice i64))]
                 [index : (& (Slice i64))]
                 [out : (&mut (Slice i64))]
                 [n : i64]) : unit
  (foreach ([i : i64 0 n])
    (let
      [j : i64 (array-ref index i)]
      (set! (array-ref out j) (array-ref xs j)))))
```

```lisp test=ignore name=spmd-reject-mutation-reduction reason="covered by tests/safety/spmd_outer_mutation_reject.tl"

(define (sum-array [xs : (& (Slice i64))] [n : i64]) : i64
  (let
    [sum : i64 0]
    (begin
      (foreach ([i : i64 0 n])
        (set! sum (+ sum (array-ref xs i))))
      sum)))
```

```lisp test=ignore name=spmd-reject-f64-min reason="covered by tests/safety/spmd_reduce_f64_min_reject.tl"

(define (min-f64 [xs : (& (Slice f64))] [n : i64] [seed : f64]) : f64
  (spmd-reduce min ([i : i64 0 n]) seed (array-ref xs i)))
```

```lisp test=ignore name=spmd-reject-shuffle reason="rejected by the parser; the spec example harness only asserts positive check/compile/run"

(define (bad-cross-lane [xs : (& (Slice i64))] [n : i64]) : i64
  (spmd-reduce shuffle ([i : i64 0 n]) 0 (array-ref xs i)))
```

```lisp test=ignore name=spmd-reject-indirect-varying-call reason="covered by tests/safety/spmd_varying_call_reject.tl"

(define (inc [x : i64]) : i64 (+ x 1))

(define (map-inc [xs : (& (Slice i64))] [out : (&mut (Slice i64))] [n : i64]) : unit
  (let
    [f : (-> i64 i64) inc]
    (foreach ([i : i64 0 n])
      (set! (array-ref out i) (f (array-ref xs i))))))
```

---

### 5.16 `(with-arena ident body ...)` — scoped region

Introduces a temporary allocation region named `ident` whose lifetime is
the lexical scope of the form's body. The body is a non-empty expression
sequence; the last expression is the result. Subregions are expressed by
nesting `with-arena` forms.

```lisp test=check name=with-arena-basic
(import stdlib.string)

(define (main) : i64
  (with-arena r
    (let
      [s : String (string.int->string 42)]
      (string.string-length s))))
```

**Arena identity:** Each `with-arena` form, each time it runs, is one arena,
distinct from every other: an enclosing or nested `with-arena`, a scratch body (below), and every
first-class arena. The form identifies the arena; `ident` only lets types
written in the body refer to it (`(in ident T)`, `(& ident T)`) and plays no
part in deciding which arena a value belongs to or when that arena ends.

A value allocated in the arena depends on it. So does a reference to that
value or into it, and so does anything that holds one of these: a binding, a
struct field, a tuple, array or `Box` element, an enum payload, a closure
capture, or storage reached through a reference, wherever that storage was
declared. The arena ends when control leaves the form: after the body's last
expression, and at a `return`, `break`, `continue` or `try` propagation that
crosses the form. A use of a value that depends on the arena, after the arena
has ended, is rejected. A value that does not depend on it is unaffected, so
a holder declared outside the form may be written inside it and read after
it, as long as what it then holds was not allocated in the form.

A first-class arena (`arena.make`, `arena.make-atomic`) is likewise one arena
per owner. Its ends are explicit: `arena.destroy-safe!` (called directly, as
a `with` cleanup, or through an `(:invalidate r)` parameter) ends the arena,
and `arena.rewind-safe!` ends the allocations of a phase; the owner's brand carries its identity through types; the paragraphs on phase
tokens, owner moves and invalidation effects below give those rules.

For an arena made in the function body, and for the arena of an
`(:invalidate r T)` parameter, the identity rule above also decides the end by
the arena itself: a value allocated in it with `in-arena` depends on that
arena, whatever brand its type carries, and so does anything that holds such a
value. `arena.destroy-safe!`, a call passing the arena to an `:invalidate`
parameter, and the exit of a `with` scope whose cleanup is
`arena.destroy-safe!` end every arena the ended value may hold. That value is
the `with` binding, or the end's argument; an argument that is not a local
binding (a place such as `state.arena`, or a call result) ends the arenas of
every local it names. A later use of a value that depends on an ended arena is
rejected (E0205, naming the binding and where the arena begins); a use the
brand rules already reject keeps their diagnostic. A rewind ends by brand only
(#9256).

**Static escape checking:** Values allocated inside a region are typed as
`(in r T)` (see §3.9). In addition to the identity rule, the typechecker
rejects a region-tagged value leaving its scope at the point where it leaves,
whether or not it is used afterwards:

- As the result of the `with-arena` form (for example,
  `(with-arena r (string.int->string 42))`).
- Stored into an outer `let`, `set!`, or global binding.
- Captured by a lambda whose closure outlives the region.
- Returned from an enclosing function.
- Passed by value to a parameter of plain type, by default. A borrow parameter
  or an `(in q T)` parameter tied to the region is admitted under §3.9's
  confinement rule. A value whose every region is the active one (this
  `with-arena`'s region, or the brand of an enclosing `in-arena`) is admitted
  as a scratch body's allocation is, under the callee-store rule below: the
  call's result carries that region (#10616). Still rejected: a value of an
  enclosing arena, a Copy value (whose stores that rule does not track), a
  value holding a function value or pointer (a closure's environment may be
  an allocation), and a `spawn` argument. Any other
  exemption in the checker is not a guarantee.

**Ends and types, the division of the checks:** Every arena end except a phase
rewind (`arena.rewind-safe!`, which ends by brand, above) is decided by
identity, by the values a use holds: the exit of a scoped arena, an owner's
`arena.destroy-safe!`, an `:invalidate` call and a `with` cleanup's destroy
(E0205 for a later use, E0212 for an `:invalidate` call's argument or result
that holds the arena). The typechecker keeps the rules about types: a type
that names an arena or brand cannot flow into a place, result or capture typed
with a wider region (the list above, which rejects an escape even when it is
never read), signatures, the callee-store summaries (a callee that stores an
argument under a scoped arena, which a check of one body cannot see), and the
name rule below. Each is kept because the identity rule does not decide it:

- the `with-arena` result carries the arena: a type that names the arena
  leaves the form, though nothing allocated in it may be held;
- an early exit (`return`, `break`, `try`) crossing an arena: leaving a
  function does not end a first-class owner made in it, so a value of the
  function's own atomic owner returned is caught only here;
- stores into an outer place, and constructor fields: an escape that is never
  read, a bare arena parameter (#8173), a scratch body's store into a global;
- lambda captures and lambda results, and by-value plain parameters other than
  the active-region values admitted above: the type of the closure or argument
  outlives the region whatever is later called;
- the clone-out result of a scratch form: a type-level rule on the result;
- the declared-result flow at every exit (#9442): an arena brand activated or
  left untied in the body cannot reach the declared result type;
- callee stores (#8681): the identity rule is decided per body;
- the name rule: types compare arenas by name.

**Nested regions:** Inner and outer regions are distinct arenas. A value
allocated in an inner region may not escape to the outer region, and a value
from an outer region may be used inside an inner region (it does not gain the
inner tag). The inner arena ends first, so nothing allocated in it can be
reached after the inner form, including through a holder that belongs to the
outer region; a holder that holds only outer storage stays usable.

**The region name must be new at the form:** `ident` must not already name a
lifetime or owner visible where the form appears. That includes:

- a function signature or declaration lifetime;
- a lexical owner (a parameter or local binding in scope);
- an enclosing `with-arena` region, or the brand of an arena owner selected by
  `in-arena` or held in scope;
- the reserved `program` lifetime.

Such a form is rejected at entry with a source-located diagnostic asking for the
arena to be renamed. The arena would still be its own arena, and a use of its
values after it ends would still be rejected (arena identity, above). The rule
exists for the types: they are compared by name, so with the name reused a
`(& ident T)` or `(in ident T)` of the arena could not be told from one of the
outer lifetime, and the static escape checks could not tell the two owners
apart. This is an entry restriction
only: inside an admissible arena, locals, parameters, pattern binders, loop
items and SPMD indices may use any name, including one spelled like an
enclosing lifetime, with their ordinary meaning (§5.7, §5.15), subject to the
conversion rule for such a name in §3.10.2.

```lisp test=ignore name=with-arena-name-collision reason=illustrative
(define (store [b : (&mut r (RefBox r))]) : unit
  (with-arena r            ; rejected: `r` is the caller's lifetime; rename it
    (set! b.value (& (deref (box 5))))))
```

**Lowering contract:** Each `with-arena` lowers to a `tl_region_mark` at
entry, the body with all region-allocating operations implicitly targeting the
active region, and a `tl_region_reset` at exit that restores the mark. Because
the body result must be region-free, the reset is safe: no live handle refers
to storage allocated after the mark. A native target must provide the
`tl_region_mark` / `tl_region_reset` runtime helpers before enabling
`with-arena` execution, or document a target-specific limitation.

Arena handles use stable-root identity. The first physical segment is the
arena's root object and remains the value returned by `tl_arena_current` and
stored in the current-arena TLS slot for the arena lifetime. Growth appends a
physical segment and publishes it through the root's internal `root.current`
field (header offset `+56`); it never changes the public root handle. A mark or
partial rewind may move `root.current` back to an older segment while retaining
the same root identity. `tl_arena_set` accepts either a root or a physical
segment and canonicalizes through its `+40` root field. Full reset and destroy
clear/free the complete active and retired chain, invalidating the root and all
allocations.

**First-class arena escape:** `(with-escape arena-expr body ...)` is a
separate scoped form for first-class scratch arenas. `arena-expr` must
typecheck as bare `arena.Arena` or branded `(arena.Arena r)` from
`stdlib.arena`, such as a handle created by `arena.make` or
`arena.make-atomic`; it is not a lexical region binder and does not conflict
with `with-arena`. A raw `i64` does not satisfy this requirement.

The body is a non-empty expression sequence evaluated with that arena as the
active allocation target. On exit the active arena is switched back, the
result is copied out, the scratch arena is rewound to its entry mark, and the
active arena is restored. An atomic arena is not rewound, since other threads
may allocate in it: what the body allocates there stays until the arena is
destroyed or explicitly rewound, so a loop over one `arena.make-atomic` arena
grows it on every pass. Use an `arena.make` arena or `with-scratch` where the
memory must be reclaimed.

**Clone-out:** the result of `with-escape` and `with-scratch` is copied out by
ordinary code. When the body's type is Copy and not a function type, the
body's value is the result. Otherwise the result is `(stdlib.clone.deep r)`
over the body's value `r`, the public type-directed clone: scalars are copied,
`String` uses `string.copy`, tuples, fixed arrays, dynamic arrays and boxes
are cloned element by element, and a named struct or enum calls its owner's
`clone-<kebab-name>`, which `(gen-clone T)` generates or the owner writes. The
clone runs after the switch back to the enclosing arena, so it allocates there,
and before the scratch arena is rewound or destroyed, so it may read the body's
value. The form's type is the type of that result. It must not carry the
form's scratch body region (see below); a result that does is rejected
(E0205). A type the clone does not support, such as a function value, or a
nominal type whose owner has no `clone-<kebab-name>`, is rejected with the
clone's diagnostic, prefixed by the form and the result type.

**One-shot scratch escape:** `(with-scratch body ...)` is the explicit one-shot
variant of `with-escape`. It creates a fresh first-class scratch arena,
evaluates the non-empty body sequence with that arena active, switches back to
the enclosing active arena, copies the result out, destroys the scratch arena
root, restores the enclosing active arena, and returns the copied result. Its
clone-out is `with-escape`'s. `with-arena` continues to reject region-tagged escapes;
clone-out is explicit through `with-escape` for reusable first-class scratch
arenas and `with-scratch` for one-shot scratch work.

**Scratch body region:** the checker assigns the body a fresh anonymous
region scoped to the form, as it does for `with-arena`. This region has its own
arena identity and ends on every exit after clone-out reads the body's value.
The checker rejects subsequent use of a body allocation even when
`with-escape` leaves an atomic arena's storage intact. On exit, `with-escape`
rewinds an ordinary arena and `with-scratch` destroys its fresh arena.
Body allocations carry that region, and the region checks reject (E0205)
a body allocation that would outlive the form: stored into a binding, field or
container declared outside the body or into a global, captured by a lambda,
returned with `return`, or carried by a `try` error exit whose error payload is
heap data. A `try` Ok value keeps its operand's region, as a `match` binding
does. `in-arena` inside the body keeps the body region unless its arena names
an owner region, as inside `with-arena`. The region is never a branded or
owned scratch arena's own region, which outlives the rewind. A body allocation
may be passed by value to an ordinary function, as an allocation of the active
`with-arena` region may; the callee-store rule below covers what that callee
does with it.
The form's result is its clone-out, which allocates in the arena active around
the form, so it names that region, and no region when no scoped arena is
active.

**Callee stores under a scoped arena (#8681, #8692, #8805, #8815):** a function
allocates in whatever arena is active at its call. Inside `with-arena`,
`with-scratch`, `with-escape`, or an `in-arena` whose arena has a region, a call
is rejected (E0205) when its callee may, directly or through the calls it makes:

- store an allocation into a global;
- store an allocation through an argument that reaches writable storage
  outside that arena: a mutable reference to storage not allocated in it, a
  pointer, or a function value, held directly or inside a struct, tuple, enum,
  array or `Box`. A mutable reference to a Copy referent, or to a slice or
  array of one, receives no allocation; growing a container declared outside
  the arena does.

A by-value argument carrying a scratch region other than the active one is
checked the same way at any call. A store of a literal, which is static data,
or of a value whose type carries a region, which lives in that region, is no
allocation of the caller's arena. Inside an `in-arena` whose arena has no
region (a bare handle that is neither a tracked owner nor branded), a fresh
allocation lands in that arena, not the caller's; a value brought in from
outside it still counts. A call through a function value, including a local
binding that shadows a function of the same name, may reach any function or
lambda of the same parameter types whose value is taken, and the function
value itself counts as an argument, so a closure capturing a mutable reference
is checked like one. A function that calls its own function
parameter inside such a form is not checked there: each call that passes it a
function value checks that function as if called under a scoped arena. The
answer comes from a summary of every checked body, so it is reported once the
whole program is checked. A call inside `unsafe` is exempt: the caller states
the store's lifetime obligation itself, and that exemption uses the block.
Calls outside every scoped arena are unaffected, so a helper that grows a
caller's vector stays valid there.

**Bare arena parameters (#8173):** inside a function, a bare `arena.Arena`
parameter is an arena with an elided brand of its own: allocating through it
with `in-arena` tags the result with that brand. Such a value may be used and
passed by value inside the call, but returning it or storing it where it would
outlive the call is rejected (E0205). A helper that returns a value allocated
in a caller's arena takes `(arena.Arena r)` and returns `(in r T)`.

**First-class arena target:** `(in-arena arena-expr body ...)` is the safe
dynamic allocation-target form for first-class arena handles. `arena-expr` must
typecheck as bare `arena.Arena` or branded `(arena.Arena r)` from
`stdlib.arena`. The body is a non-empty
expression sequence evaluated with that arena as the active allocation target;
the previous active arena is restored on normal exit and function-local early
exit. The form does not mark, rewind, destroy, or clone. Its result type is the
body result type unchanged, so owned values allocated in the target arena
remain owned by that arena. When the resolved target type is branded
`(arena.Arena r)`, `r` is the active checker region regardless of whether the
expression is a local, parameter, aggregate field, or another safe value
expression. Results can therefore flow through input-tied `(in r T)` returns
and into matching `(State r)` fields. Distinct brands remain invariant. A bare
legacy `arena.Arena` receives owner provenance only through the existing direct
local `arena.make` / `arena.make-atomic` tracking; other bare expressions do not
gain a fabricated brand.
Ordinary `arena.make` owners do not prove thread-spanning lifetime; only
`arena.make-atomic` owner tags can satisfy the task-thread transfer/share owner
proof in section 6.5.

**Arena phase tokens:** `stdlib.arena` exposes `arena.ArenaPhase`,
`arena.phase`, `arena.rewind-safe!`, and `arena.destroy-safe!` as the safe
non-lexical invalidation surface for first-class arena owners. `arena.phase`
and `arena.rewind-safe!` remain limited to direct local owners initialized by
`arena.make` or `arena.make-atomic`. `arena.phase` records the runtime mark and
advances the checker's generation for later `(in-arena owner ...)` allocations,
whether the owner is bare-annotated or branded. A phase taken while another
phase of the same owner is current is nested in it, since its mark is at or
after that phase's mark.
`arena.rewind-safe!` consumes a direct local phase token and is accepted only
when no live value, reference, borrow, closure capture, or container slot can
reach an allocation from the token's generation or a generation nested in it.
The tokens of the nested phases end with it, and `arena.destroy-safe!` of an
owner ends every phase token of the owner. For atomic owners, the checker
also requires every checker-visible thread user of the owner to have been joined
or otherwise moved through an accepted release point before the rewind.
`arena.destroy-safe!` consumes either such a direct local owner or a branded
local/local-rooted aggregate place of type `(arena.Arena r)`. Branded destroy
uses `r` as the stable invalidation identity: every current-function local,
reference, borrow, closure, or aggregate/container value whose resolved type or
capture provenance contains `r` becomes unusable. A parameter or
parameter-rooted place of brand `r` is accepted only when a parameter of the
enclosing function or lambda declares `(:invalidate r)`; a nested lambda never
inherits its enclosing function's effect. A closure cannot end an owner or
phase token it captures: its callers would still hold the arena's values, so
it takes the arena as an `(:invalidate r)` parameter instead. Atomic brands
require the same joined-user proof. Both calls are rejected while the owner is
active anywhere on the activation stack: inside `(in-arena owner ...)`,
including through a nested `with-arena`, whose region is carved from the
owner's arena. The active allocation target would be invalidated by the
operation. They are also rejected while a live `with` cleanup owner (section
5.19) carries the destroyed brand or the rewound phase generation: that owner
is not merely made unusable, because its cleanup runs when its scope ends.
A call is one of these ends when its callee resolves to the `stdlib.arena`
definition, however it is spelled, including through a module alias, an item
import alias or a macro expansion. `arena.rewind-safe!` and
`arena.destroy-safe!` are not first-class values: their ordinary function type
cannot carry the end, so naming either anywhere but as the direct target of a
call or the cleanup function of a `with` binding is rejected. As a `with`
cleanup, the binder is the token or owner the end consumes, typed and checked
exactly as the argument of a direct call, and every exit of the scope that
stays in the function, after the body or through a `break` or `continue`
leaving it, is that end: every binder outside the scope holding the ended
values becomes unusable on that path, the scope's result cannot hold them, and
an end of the binder inside the scope is rejected. A `with` cleanup cannot end
an atomic arena.

**Owner moves:** a direct local owner tracked from `arena.make` or
`arena.make-atomic` moves when it is stored. That covers:

- copying it into another binding, including through an `if`, `let`, `match`
  or `begin` result;
- using it as an aggregate field or tuple element;
- capturing it in a closure;
- returning it.

This holds for a bare-annotated owner too, whose `arena.Arena` handle is
otherwise Copy: the copy would outlive the owner's destroy or rewind. A later
`arena.destroy-safe!`, `arena.phase`, `arena.rewind-safe!` or `in-arena` on the
original reports "use of moved value".

Two cases do not move the owner:

- Passing it as a call argument to a bare `arena.Arena` parameter, or to a
  parameter that reaches one (a reference to it, or a value that can hold one),
  is a non-consuming borrow. The callee may return a copy of the handle, so a
  result whose type can hold an `arena.Arena` handle (the handle, a function,
  a struct, enum, tuple or container holding one) carries the owner's brand, or
  the bare-annotated owner itself, and ends with the owner. A handle so
  tagged can be passed on to a bare `arena.Arena` parameter, the same borrow,
  and that call's result is tagged again. Any other region-tagged argument,
  such as a struct holding the tagged handle, stays rejected at a parameter
  that does not carry a region (the general region-escape rule). A result type
  that cannot carry the tag rejects the call: a function, and a fixed array
  until arrays carry region tags.
- A closure that captures an atomic owner becomes one of the owner's
  checker-visible users, which its destroy or rewind must see joined or
  released.

A tracked owner keeps its proof only while it holds the arena it was made
with: `set!` accepts only another direct `arena.make` or `arena.make-atomic`
call of the same kind, and a bare-annotated owner cannot be borrowed mutably.

**Invalidation effects:** a helper that destroys a branded owner it receives
declares `(:invalidate r)` on that parameter (section 3.3):

```lisp test=run name=arena-invalidate-effect exit=42 stdout=""
(import stdlib.arena)
(import stdlib.string)

(define (release [owner : (arena.Arena r) (:invalidate r)]) : unit
  (arena.destroy-safe! owner))

(define (main) : i64
  (let
    [owner (arena.make)]
    [kept (arena.make)]
    [text (in-arena owner (string.append "owned" "-text"))]
    [other (in-arena kept (string.append "kept" "-text"))]
    [n : i64 (string.string-length text)]
    (begin
      (release owner)
      (let
        [m : i64 (string.string-length other)]
        (begin
          (arena.destroy-safe! kept)
          (+ n (+ m 23)))))))
```

Inside the helper the parameter owns a must-discharge obligation, checked by
the same path-sensitive engine as a cleanup-owning `let` (section 4.7.1). On
every normal exit (falling through the body, `return`, and recoverable `try`
propagation, whichever `if` or `match` arm or loop exit reaches it) exactly one
of these must have ended brand `r`: a canonical `arena.destroy-safe!` of an
owner place of that brand, or a call that passes a value of that brand to
another `:invalidate` parameter. Returning the parameter, moving it or a nested
owner anywhere else, raw `arena.destroy`, and destroying a different brand do
not discharge it, and every use of a brand-`r` value after the destroy is a use
of a moved value. A path that ends in a call of a `never` function needs no
discharge.

At a call, the checker substitutes `r` from the argument's type and applies the
same checks as a direct `arena.destroy-safe!` of that brand: it must be a local
arena's brand or a lifetime the caller itself invalidates, two arguments cannot
invalidate the same brand, the call cannot run inside that arena through
`in-arena`. What the other arguments and the result hold is decided by
identity (section 5.16), not by their types: an argument whose value depends on
the arena the call ends is rejected (E0212) when it is passed under a formal
lifetime other than `r` and those the signature places over it, since any such
lifetime outlives the call, which ends the arena. The same applies to the
invalidated argument's own positions under such lifetimes (a field `val` of
`[st : (Store r q) (:invalidate r)]` holding a value of the arena). A result
can depend on the arena only through such an argument, because a signature
cannot name `r` in its result, so the call's result needs no check of its own.
After the
arguments move, every caller local, reference, borrow, closure capture, and
aggregate or container value carrying the brand becomes unusable; atomic users
must already be joined or released and no live `with` cleanup owner may carry
it. Values of every other brand stay usable, so a helper can invalidate several
distinct arenas through several parameters. A helper that consumes and returns
`(arena.Arena r)` or `(State r)` is ordinary ownership transfer and has no
effect.

### 5.17 Comptime type reflection

Type reflection is the compile-time-only surface that lets generators inspect
TypeLisp types and emit concrete declarations instead of using source-level
generics or traits. Reflection is a comptime metadata API, not a runtime
type-object API.

The comptime execution model is fixed. The public macro/comptime surface is
the stdlib-owned `Expr` and reflection types. Comptime code is ordinary pure
safe TypeLisp: no `unsafe`, no `extern`, no host I/O, bounded by a
deterministic fuel budget. Source-stdlib CTFE and embedded compiled comptime
code must produce byte-identical expansions for the same input. Every package
emits a `.tlci` compile-time interface (section 5.17.1).

Except for `expr-type`, reflection primitives take `type-expr` operands that
must evaluate at compile time to a type value, usually `(type T)` or a
`[comptime T : type]` parameter. `expr-type` takes an `Expr` captured by a macro
and returns the expression's produced type as the same compile-time type value.
`type-expr` takes that compile-time type value and returns an opaque resolved
type-literal `Expr`. The result may be stored, reordered, or deduplicated in an
`ExprList` and later recovered with `expr-list-type-nth`; its nominal identity,
resolved lifetime substitutions, and indexed reflection are unchanged.
Reflection primitives are valid only in compile-time-required contexts: explicit
`(comptime ...)` folds, comptime parameter evaluation, macro transformer
evaluation, and generated declaration evaluation. Any direct runtime use is
rejected before lowering. A generator that wants a runtime literal derived from
reflection must emit that literal into generated source; the reflection metadata
itself never becomes a runtime value.

Reflection returns CTFE metadata values. `i64` metadata is an integer in the
comptime evaluator. `type` metadata is a type value. `String` metadata is a
compiler-owned comptime string. These strings may be compared and used to build
generated identifiers in comptime code, but they must not be lowered as heap
`String` values. Reflection exposes no list metadata values; the indexed
primitives below are used instead.

The stdlib-owned `TypeInfo` surface in section 3.7.1.2 is the value-level form
of this same reflection contract. The indexed primitives below are the scalar
query API, and the compiled-comptime host ABI exposes the same names as
callbacks. Primitive results and `TypeInfo` values must agree on kind strings,
nominal identity, key generation, and diagnostics.

Primitive names and signatures are fixed as follows:

| Primitive | Result | Notes |
| --- | --- | --- |
| `(expr-type expr)` | `type` | Produced type of a macro-captured `Expr`; does not evaluate the runtime expression. |
| `(type-expr reflected-type)` | `Expr` | Opaque resolved type-literal syntax for a reflected type value; inverse of `expr-list-type-nth`/the type-value direction of `expr-type`. |
| `(type-kind type-expr)` | `String` | One of the fixed kind strings below. |
| `(type-key type-expr)` | `String` | Opaque deterministic key for generated declarations. |
| `(type-cleanup-owning? type-expr)` | `bool` | True exactly for a struct or enum with type-level cleanup metadata. |
| `(type-cleanup-function type-expr)` | `String` | Canonical cleanup-function identity for a cleanup-owning struct or enum; other types reject. |
| `(type-nominal-module type-expr)` | `String` | Canonical module identity for a struct/enum type. |
| `(type-nominal-name type-expr)` | `String` | Unqualified nominal type name for a struct/enum type. |
| `(struct-field-count type-expr)` | `i64` | Requires a struct type. |
| `(struct-field-name type-expr index-expr)` | `String` | Zero-based field name. |
| `(struct-field-type type-expr index-expr)` | `type` | Zero-based field type. |
| `(struct-field-declared-align type-expr index-expr)` | `i64` | Literal `(:align N)` of the zero-based field, or 0 when it declares none. Requires a struct type. Interpreter-answered; no host callback yet. |
| `(type-declared-align type-expr)` | `i64` | Literal struct-level `(:align N)`, or 0 when absent. Every type other than a `(:repr c)` struct with that metadata answers 0. Interpreter-answered; no host callback yet. |
| `(enum-variant-count type-expr)` | `i64` | Requires an enum type. |
| `(enum-variant-name type-expr index-expr)` | `String` | Zero-based variant constructor name. |
| `(enum-variant-payload-count type-expr index-expr)` | `i64` | Number of payload fields for that variant. |
| `(enum-variant-payload-type type-expr variant-index-expr payload-index-expr)` | `type` | Zero-based payload type. |
| `(array-element-type type-expr)` | `type` | Requires a fixed array, private dynamic buffer, or Slice shape; returns its element type. |
| `(box-element-type type-expr)` | `type` | Requires `Box`; returns its element type. |
| `(reference-element-type type-expr)` | `type` | Requires `(& region T)` or `(&mut region T)`; returns `T` with the operand's resolved lifetime substitutions. |
| `(array-length type-expr)` | `i64` | Requires fixed array. Compatibility dynamic arrays reject this. |
| `(array-dynamic? type-expr)` | `bool` | True for private `(__tl_dyn-array T)`, false for `(Array T n)`. |
| `(tuple-element-count type-expr)` | `i64` | Requires tuple type. |
| `(tuple-element-type type-expr index-expr)` | `type` | Zero-based tuple element type. |
| `(function-param-count type-expr)` | `i64` | Requires function type. |
| `(function-param-type type-expr index-expr)` | `type` | Zero-based parameter type. |
| `(function-return-type type-expr)` | `type` | Function return type. |
| `(module-value? module-expr name-expr)` | `bool` | True when the canonically identified module defines the named public value. |
| `(module-value-type module-expr name-expr)` | `type` | Signature type of the named public value; a missing value is a compile-time diagnostic. |
| `(current-module)` | `String` | Canonical identity of the module the current macro call expands into (`""` for the root file). |

`index-expr`, `variant-index-expr`, and `payload-index-expr` must evaluate to
`i64` in the same comptime context. Out-of-range indices, wrong arity,
non-type operands, and kind mismatches are compile-time diagnostics. The
diagnostic names the primitive and the expected kind, for example
`struct-field-type requires struct type`.

`struct-field-type` and `enum-variant-payload-type` resolve the declared type
in the declaring module's scope. A type written through that module's import
alias, such as `svec.Vec` after `(import (vector.vector String) as svec)`,
reflects as the canonical nominal type the alias names, so a macro that splices
it into another module does not need the alias.

`type-kind` returns one of these lowercase stable strings:

- Builtins: `i64`, `i32`, `i16`, `i8`, `u64`, `u32`, `u16`, `u8`, `f64`,
  `f32`, `bool`, `char`, `string`, `unit`, `never`.
- Shapes: `array`, `dyn-array`, `box`, `function`, `c-function`, `tuple`, `struct`, `enum`,
  `slice`.
- Reserved/partial shapes: `str`, `ptr`, `mut-ptr`, `ref`, `mut-ref`,
  `region`, `invalidate`, `type-var`.

`CFunc` reports `c-function`; its `type-key` retains the signature and mode.
The `function-param-count`, `function-param-type`, and `function-return-type`
operations require ordinary TypeLisp function types and reject `CFunc`.
`function-param-type` returns a parameter declared `(:invalidate r T)` as that
wrapper, which `type-kind` reports as `invalidate` and whose `type-key` retains
`r` and `T`.

Reserved/partial shapes are classified by `type-kind` and `type-key`.
`reference-element-type` additionally exposes the referent of shared and mutable
references; it does not expose a runtime reference handle or a separately
inspectable region object. Raw pointer and region detail remains unavailable.
Tuple types can be keyed, classified, and inspected by arity and zero-based
element type; tuple reflection exposes no runtime tuple descriptor.

Module reflection takes compiler-owned comptime `String` values. `module-expr`
is a canonical module identity, such as the result of `module-name` for a
`Module` macro parameter; source import aliases are not module identities.
Lookup observes public value declarations in the current macro environment,
including reachable imported and stdlib modules and declarations emitted by
earlier module/decl macros. Values include functions, globals, externs, and
dispatch declarations. The result is a comptime type value, never a runtime
module or symbol handle. A failed `module-value-type` diagnostic names the
query, module identity, and requested value.

Nominal identity is two-part:

- `type-nominal-module` returns the canonical module identity, not a source
  import spelling.
- `type-nominal-name` returns the declared or generated type name in that
  module's type namespace.

Both primitives reject non-nominal types. Generated nominal declarations use
their generated declaration identity as the nominal name component, so
reflection and generated declaration reuse share the same identity source.

`current-module` reports the module a macro call's result is spliced into, in
the same form as `type-nominal-module`. Expression macros report the calling
declaration's module, and `: Decls` macros report the module receiving the
generated declarations. An owner-hook generator can compare the expansion
module with `type-nominal-module` to require a call from the type's owner.

`type-key` is a compiler-owned ASCII string. It is stable across compiler runs
for the same canonical type graph and is suitable as an input to generated
declaration keys; it is not a display format and programs must not parse it.
The key is built from tagged, length-prefixed components so module names, type
names, and recursive subkeys cannot collide. Conceptually, the rules are:

- Builtins key by their stable lowercase kind string.
- Fixed arrays key as `(array length element-key)`.
- Compatibility dynamic arrays key as `(dyn-array element-key)`.
- Borrowed Slice shapes key as `(slice element-key)`.
- Functions key as `(function param-count param-key... return-key)`.
- Nominal structs/enums key as `(nominal kind module-identity type-name)`.
- Pointer/reference/region keys include mutability and the referenced/pointee
  type key; reference keys also include the canonical region identity.

The implementation must resolve aliases before keying, preserve nominal
struct/enum identity rather than structuralizing it, and use the same key rules
when composing generated declaration identities. Display names derived from
keys may use a readable mangling, but the key itself remains opaque.

Intended generator uses: concrete collection families key their element type
with `type-key` and emit names such as `Vec_I64` or `Map_String_I64`; concrete
`Option*` / `Result*` families key payload and error types with the same rules
as section 9; serializer, equality, hashing, and debug-print helpers iterate
`struct-field-*` / `enum-variant-*` metadata to emit direct field/variant code
for one nominal type; function adapters inspect `function-param-*` /
`function-return-type` to generate arity-specific wrappers without runtime
type objects.

Exclusions:

- Layout size, alignment, and field offset queries belong to the layout-query
  surface in section 5.18 and are not aliases for reflection primitives.
- Raw pointer and region details beyond kind and key are not exposed. Reference
  reflection exposes only the referent type described above.
- Module reflection does not expose runtime module handles, enumerate module
  contents, or provide feature-specific hook queries.
- Runtime type IDs, runtime reflection, trait/interface lookup, method tables,
  and type-erased dispatch are not part of this surface.
- Reflection metadata strings are not runtime `String` allocation hooks.

#### 5.17.1 TypeLisp comptime image (`.tlci`) v2

A TypeLisp comptime image (`tlci`) is the compile-time interface emitted by
library packages (`kind "lib"`). A metadata-only image carries signature/layout
metadata and the auxiliary source-set binding (its code/fixup/entry/symbol/import
sections remain empty). A library that defines macros additionally carries
compiled comptime code. The runtime archive (`lib<name>.a` / `<name>.lib`) is
separate. This section specifies the v2 container and its independently
versioned metadata schemas.

Library producers make freshness decisions for the runtime artifact and host
`.tlci` independently. If the newly emitted bytes and all material inputs for a
side are unchanged, the producer preserves that side byte-for-byte without
changing its modification time; a fresh runtime side does not invoke the
assembler, archiver, or linker. Runtime freshness includes emitted
assembly/object content, target, profile, backend mode, optimization/debug
configuration, compiler and native-tool identity, exact link inputs/arguments,
and dependency archive content. The host image includes package identity,
producer identity, build-host/callback ABI, frontend metadata, package-owned
macro records/code, and the exact deterministic package-owned source set. Every
source path/byte/add/remove change therefore updates its source binding. A
comptime-only edit can change only `.tlci`; a runtime source edit normally
changes both sides; a runtime configuration/tool/link change can change only
the runtime side. A backend change also changes `.tlci` when it changes emitted
compile-time metadata or code.

Changed sides are staged independently, then committed as one rollback-capable
transaction. A build or commit failure must retain the preceding complete
runtime/host-image pair. CLI status reports `Built` for committed sides and
`Fresh` for retained sides.

The container is a custom little-endian binary format shared by Linux and
Windows. It is not ELF or COFF. The first 176 bytes are a fixed header:

| Offset | Size | Field |
| ---: | ---: | --- |
| 0 | 8 | Magic bytes `54 4c 43 49 0d 0a 1a 0a` (`TLCI\r\n\x1a\n`) |
| 8 | 8 | Format version (`2`) |
| 16 | 8 | Host platform enum: `1 = x86_64 legacy/ambiguous`, `2 = x86_64-linux`, `3 = x86_64-windows` |
| 24 | 8 | Callback ABI version (`3`) |
| 32 | 8 | Compiler build hash byte offset |
| 40 | 8 | Compiler build hash byte length |
| 48 | 8 | Content hash |
| 56 | 8 | Metadata section byte offset |
| 64 | 8 | Metadata section byte length |
| 72 | 8 | Rodata section byte offset, or `0` when empty |
| 80 | 8 | Rodata section byte length |
| 88 | 8 | Code section byte offset, or `0` when empty |
| 96 | 8 | Code section byte length |
| 104 | 8 | Load-base fixup table byte offset, or `0` when empty |
| 112 | 8 | Load-base fixup record count |
| 120 | 8 | Entry table byte offset, or `0` when empty |
| 128 | 8 | Entry table record count |
| 136 | 8 | Symbol-name table byte offset, or `0` when empty |
| 144 | 8 | Symbol-name table record count |
| 152 | 8 | Host import section byte offset, or `0` when empty |
| 160 | 8 | Host import record count |
| 168 | 8 | Total file size in bytes |

The compiler build hash payload is the producer-compiler identity. Producers
encode the full 40-byte lowercase Git object name of the checked-in compiler
revision that encoded compiler-internal data. The identity excludes host OS,
build date, checkout path, and temporary build location, so equivalent Linux
and Windows compiler builds carry identical bytes. A consumer may use native
callback catalogs when their host ABI/schema checks succeed, but it must not
hydrate compiler-internal frontend surfaces unless this identity exactly
matches the running compiler. Missing, legacy, malformed, and stale identities
take the source rebuild path.

All integer fields are unsigned logical values encoded in little-endian 64-bit
slots; values that do not fit the `i64` range are rejected. The metadata
section starts on an 8-byte boundary. Rodata and code sections are page-aligned
at 4096-byte offsets so a loader can map them directly. Fixup, entry, and
symbol, and import sections are 8-byte aligned. Empty sections must use offset
`0` and count/length `0`.

The host platform identifies the compiler/build host and its native C calling
convention, never the selected consumer runtime target. New producers stamp
every image, including a metadata-only image, with value `2` or `3`. Value `1`
is retained only so new readers can identify legacy v2 images whose x86_64
calling convention is ambiguous; readers predating this enum extension reject
values `2` and `3` through their unsupported-host-architecture path.

Readers classify a structurally valid image as code-bearing exactly when its
parsed code section is non-empty. Metadata-only images are portable and may be
parsed, inspected, and admitted regardless of their recorded supported host
platform. Before allocating or mapping pages, applying fixups, binding imports,
registering entries, or making any native call, a loader rejects a code-bearing
image tagged with legacy value `1` or a platform different from the loader's
build host. Unknown platforms and malformed or otherwise indeterminate images
fail closed and cannot enter the code loader.

The content hash is a deterministic integrity check over the full file with the
8-byte hash field treated as zero. It is the rolling hash
`hash = (hash * 131 + byte) mod 2147483647` with seed `1`. This is an
integrity/versioning guard, not a cryptographic authenticity mechanism. A
loader must reject hash mismatches before trusting offsets or metadata.

Package images also carry a reproducible source-set provenance identity. This
is an integrity/rebuild identity, not a cryptographic signature or proof of
authenticity. The source binding is independent of producer-compiler identity,
the image content hash, and runtime ABI/target checks. Its transcript schema is
version `1`, and uses the same rolling algorithm above (seed `1`). The canonical
transcript bytes are, in order:

1. u64 little-endian byte length of the ASCII domain
   `typelisp-package-source-set`, followed by those domain bytes;
2. u64 little-endian transcript schema version (`1`);
3. u64 little-endian source count;
4. for every source in deterministic package discovery order, u64 little-endian
   byte length of its normalized package-relative `/` path, the exact path
   bytes, u64 little-endian file byte length, and the exact file bytes.

Paths are derived only after normalizing the manifest directory/root and source
path. A source that is empty, unsafe, outside the normalized root, duplicated,
or out of order is invalid. Source reads use exact bytes; failures are
recoverable diagnostics. The resulting digest is stored as one little-endian
u64 payload in auxiliary kind `8`, schema `1` (section 5.17.1.1). A verifier
must compare the current-source digest first and the image digest second, and
must keep missing/legacy, unsupported-schema, malformed, unreadable, and
mismatch outcomes distinct. No image code is mapped or executed by this
verification.

The load-base fixup table contains `count` records of one little-endian u64
offset each. The table is valid but empty when generated comptime code is fully
RIP-relative. The entry table contains 24-byte records:

| Offset | Size | Field |
| ---: | ---: | --- |
| 0 | 8 | Name byte offset in the symbol-name table payload |
| 8 | 8 | Name byte length |
| 16 | 8 | Code section byte offset for the entry point |

The symbol-name table contains 40-byte records used only for diagnostics and
symbolization, never for linking:

| Offset | Size | Field |
| ---: | ---: | --- |
| 0 | 8 | Name byte offset in the symbol-name table payload |
| 8 | 8 | Name byte length |
| 16 | 8 | Section kind (`1 = rodata`, `2 = code`) |
| 24 | 8 | Section byte offset |
| 32 | 8 | Byte length |

Table bytes are opaque beyond count/size validation until consumed; a loader
must validate referenced name ranges and code offsets before use.

The host import section is the mirror of an export table. A non-empty section
starts with an 8-byte record count equal to the header field, followed by
24-byte records and a packed UTF-8 name blob:

| Record offset | Size | Field |
| ---: | ---: | --- |
| 0 | 8 | Image-base-relative address of one writable 8-byte GOT slot |
| 8 | 8 | Name byte offset relative to the import section |
| 16 | 8 | Name byte length |

Names are non-empty and their ranges must follow the complete record array and
stay inside the import section. Slot addresses must be 8-byte aligned and lie
inside a mapped rodata or code section. Normal-backend images place the slots
in their code-region GOT. The mapping is writable while loading; after
load-base fixups and import binding, the loader seals rodata read-only and code
read/execute, so import slots are not mutable during execution.

Before any image entry or comptime macro can run, the loader resolves every
name in the compiler's static host callback registry and writes the callback's
raw address into the corresponding slot. An unresolved name rejects the image
and the diagnostic includes the package identity and missing import name.
Duplicate or empty registry names and null registry addresses reject the host
table before mapping. No OS dynamic-symbol lookup participates in this step.

##### 5.17.1.1 Auxiliary rodata sections

The rodata section may carry an independently versioned, package-agnostic
auxiliary-section envelope. This is an additive encoding inside rodata, not a
metadata-schema version. Existing package-specific rodata is the base payload.
Auxiliary payloads follow it at 8-byte-aligned offsets, followed by an ordered
directory and a fixed 48-byte trailer.

Each 40-byte directory record contains five little-endian u64 fields: positive
section kind, positive section schema version, payload offset, payload byte
length, and the v1 rolling hash of that payload. Kinds are strictly increasing,
payloads do not overlap the base payload, directory, or each other, and every
payload offset is 8-byte aligned. V1 assigns kinds `1 = package identity`,
`2 = frontend AST`, `3 = frontend types`, `4 = frontend facts`, and `8 = package
source-set binding`. Kind 8 schema `1` is exactly one little-endian u64 source
digest in `[0, 2147483647)` as specified in section 5.17.1. Unknown positive
kinds remain ignorable; an unknown source-binding schema is an explicit
unsupported outcome and its payload must not be interpreted. A missing
trailer or missing kind 8 is
`missing-or-legacy` and fails closed for source admission. A malformed
directory, payload length, or schema-1 digest is malformed.

The trailer contains six little-endian u64 fields: magic `TLCIAUX1`, auxiliary
format version (`1`), base-rodata byte length, directory offset, record count,
and total rodata byte length. A missing trailer means that the image has no
auxiliary sections. A recognized trailer with an unsupported version, invalid
range/order/alignment, length mismatch, or payload-hash mismatch is malformed
and must not be partially consumed. Unknown positive kinds may be ignored.

Frontend surface deployments key their identity section by package name,
canonical module set, source-closure hash, producer compiler build, and target
configuration. Each payload schema is independently versioned. Consumers must
validate the complete key against independently trusted package/source/build
inputs before hydrating any AST, type, intern identity, or checked fact.

Every package image produced by the checked package build carries kinds `1`,
`2`, `4`, and `8` in one ordered auxiliary directory. The identity, expanded
frontend AST, and checked facts are serialized from the same expansion and
typecheck that feeds runtime lowering; package surface emission does not load,
expand, or typecheck the source closure a second time. Native macro code and
its base rodata remain composable with this directory. `typelisp inspect`
reports each surface section's presence, schema version, and byte length, plus
the producer identity and the exact-producer/source-binding trust policy.
Legacy images with no surface kinds remain structurally valid and require the
consumer to use the source fallback.

##### 5.17.1.2 Host ABI handshake

The tlci header field at byte offset 24 is callback ABI version `3`. This is a
hard cutover: a loader rejects a code-bearing image whose callback ABI is not
`3`, and it validates the host callback table as version `3` before mapping
the image. Callback ABI v2 remains readable for inspection and portable
metadata; code-bearing v2 images are rejected before native page allocation.
There is no execution compatibility path. The container
format and metadata schema remain independently versioned. Version 3 gives
Windows native bodies the six-position Internal convention. Named host
callbacks, the image registration entry and registered macro entries retain
their C convention; provided C entries bridge to Internal bodies.

A code-bearing image exports one native entry point named `tlci_image_entry`.
The host calls it with the host platform's ordinary C integer calling
convention. A code-bearing tlci image always executes on the exact host
platform named in the header; code for the consumer program's runtime target
remains separate runtime output:

| Position | Type | Meaning |
| ---: | --- | --- |
| 0 | pointer-sized integer | Address of the read-only host callback table |
| 1 | pointer-sized integer | Address of a writable image registration record |
| return | `i64` status | `0` on successful registration; nonzero values are reserved diagnostics |

The callback table's image-visible prefix remains 64 bytes. ABI v2 retires the
old `invoke` slot and reserves it as zero:

| Offset | Size | Field |
| ---: | ---: | --- |
| 0 | 8 | Magic little-endian u64 for ASCII `TLCIHOST` |
| 8 | 8 | Host callback ABI version (`3`) |
| 16 | 8 | Callback table byte size; must be at least `64` |
| 24 | 8 | Opaque host context pointer, or `0` |
| 32 | 8 | Reserved, must be `0` |
| 40 | 8 | Reserved, must be `0` |
| 48 | 8 | Reserved, must be `0` (the removed v1 numeric `invoke` slot) |
| 56 | 8 | Required `abort` callback function pointer |

The compiler's in-language host object pairs that raw prefix with a loader-only
registry of UTF-8 callback names and raw function addresses. The registry is
not copied into the image-visible prefix. Its rows are unique and non-empty,
its addresses are nonzero, and its name/address storage covers at least its
declared row count.

Generated comptime code declares one extern value per operation and calls the
loader-patched GOT slot directly. A named callback uses the host C ABI:

| Position | Type | Meaning |
| ---: | --- | --- |
| 0 | pointer-sized integer | Opaque host context carried by the macro entry |
| 1 | pointer-sized integer | Opaque expansion/session context |
| 2 | `i64` | Callback-specific argument A |
| 3 | `i64` | Callback-specific argument B |
| 4 | `i64` | Callback-specific argument C |
| return | `i64` | Callback-specific status or scalar data result |

Each named function owns its return contract. Status-returning callbacks latch
the first nonzero session status and later callbacks return it without
mutation. Data-returning probes return their nonnegative scalar answer
directly and use a negative malformed-request sentinel; a nonzero data answer
is not a session failure. There is no separate operation-id argument, central
numeric catalog, or hand-maintained data-operation exception list.

A run of status-returning calls whose arguments are all constants may instead
be one `run-ops` call whose argument A points at the run encoded as data
(printable ASCII framing around caller bytes, which are copied verbatim) and
whose argument B is its byte length. The data names every
operation it uses, so it binds callbacks by name exactly as the image's imports
do; each name carries the producer's row index as a hint that the host trusts
only after confirming its own row of that index has that name. Each record
carries the three arguments the individual call would pass, and caller bytes
travel inside the data as a pointer followed by their length. The host reads
the run in one pass, making the calls in order with those arguments. The first
nonzero status ends the run and is returned; a malformed token (an unbound
name or `run-ops` itself, a bad integer, a pointer without its length, bytes
past the data or after the last record) ends it with the bad-request status.
Either way the expansion commits nothing, as when an individual call fails.

The `abort` callback is for native image failures that cannot be represented
as a normal macro diagnostic. Its fixed host-C-ABI signature is:

| Position | Type | Meaning |
| ---: | --- | --- |
| 0 | pointer-sized integer | Opaque host context from the table |
| 1 | pointer-sized integer | Opaque expansion/session context, or `0` before macro dispatch |
| 2 | `i64` | Abort reason/status code |
| 3 | pointer-sized integer | Optional message byte pointer |
| 4 | `i64` | Message byte length |
| 5 | `i64` | Optional tlci symbol-table id/offset for symbolized native failures, or `0` |
| return | `i64` status | `0` when the host recorded the abort |

Callback status values are fixed:

| Value | Meaning |
| ---: | --- |
| 0 | Success |
| 1 | Macro diagnostic was reported |
| 2 | Macro fuel exhausted |
| 3 | Native macro panic/abort |
| 4 | Bad callback request or malformed arguments |

Macro diagnostics call the named `diagnostic` callback and return status
`1`. `fuel-check` returns status `2` when the expansion has exhausted its
fuel. Native traps and explicit aborts use status `3`. Malformed arguments,
bad handles, and invalid scratch requests return status `4`. Adding an
operation requires a distinct callback function, one unique registry row, and
the same name at its producer emit site; there is no number to allocate or
renumber.

The image fills the writable registration record before returning success. The
v2 registration record keeps the 48-byte header shape and appends the macro
entry table:

| Offset | Size | Field |
| ---: | ---: | --- |
| 0 | 8 | Magic little-endian u64 for ASCII `TLCIIMAG` |
| 8 | 8 | Host callback ABI version used by the image (`3`) |
| 16 | 8 | Registration record byte size; must be at least `64` |
| 24 | 8 | Opaque image context pointer for later dispatch, or `0` |
| 32 | 8 | Reserved, must be `0` |
| 40 | 8 | Reserved, must be `0` |
| 48 | 8 | Macro entry table pointer, or `0` when the image registers no macros |
| 56 | 8 | Macro entry record count; must be `0` when the table pointer is `0` |

Each macro entry record is 32 bytes and is owned by the image for the lifetime
of the mapping:

| Offset | Size | Field |
| ---: | ---: | --- |
| 0 | 8 | Macro name byte pointer |
| 8 | 8 | Macro name byte length |
| 16 | 8 | Macro entry function pointer |
| 24 | 8 | Reserved, must be `0` |

A macro entry function uses the host C ABI. The loader trampoline forwards
these six arguments to the registered Platform entry, whose C export bridge
preserves the platform's nonvolatile registers when calling an Internal body:

| Position | Type | Meaning |
| ---: | --- | --- |
| 0 | pointer-sized integer | Opaque image context from registration |
| 1 | pointer-sized integer | Opaque host context from the callback table |
| 2 | pointer-sized integer | Opaque expansion/session context |
| 3 | pointer-sized integer | Address of an array of operand handles |
| 4 | `i64` | Operand count |
| 5 | pointer-sized integer | Address of one writable result-handle slot |
| return | `i64` status | Same status values as the host callbacks |

Macro operands, generated `Expr` values, reflected metadata, and strings cross
this boundary only as host-owned handles or scalar values. Native macro code
constructs public values through named callbacks and must not mutate compiler
AST/typechecker structures directly. The host creates a fresh session for one
macro invocation. On diagnostic, fuel exhaustion, abort, or any other nonzero
status, it discards that session state; only recorded diagnostics survive.
Successful expansion commits exactly one result handle.

The embedded-stdlib catalog has a checked, source-derived identity inventory.
For every entry it records the canonical identity, declared parameter count and
variadic shape, result kind, a reviewed semantic fixture, expected status and
fuel policy, and comparison policy. The host operand capacity must cover the
largest declared entry (currently a `stdlib.format` expansion helper);
a registration-only entry or an executor-side arity cap does not count as
native coverage. Required Linux and Windows verification executes every
inventory identity in its assigned fixture through both the trusted native
catalog and a content-modified source control. Each native identity and
declared result kind must be observed, catalog fallback counters must remain
zero, the source control must observe every identity with zero native dispatch,
and all fixture assembly must be byte-identical. For `Module` and `Decls`
results that exact assembly comparison includes generated identity/content,
deduplication, and splice order. Malformed request/handle, authored diagnostic,
native abort, and fuel exhaustion controls must leave no partial committed
result; authored diagnostics must match the forced-source route.

Native-comptime helpers carry image context, host context, and session context
through their call graph. A status-returning helper immediately unwinds a
nonzero result without committing its public result slot. This is the
deterministic fuel-check insertion boundary for calls and loop backedges.

ABI v2 accepts larger raw callback and registration records when their magic,
exact ABI version, minimum byte size, required pointers, table/count
consistency, and reserved-zero fields are valid; unknown tails are ignored.
Format, callback-ABI, and registration version mismatches are diagnostics.
Stale v1 images are rejected rather than rebound. The embedded stdlib tier and
package images use this same named-import linker and callback registry.

The metadata section is UTF-8/ASCII S-expression text with stable field order:

```lisp test=ignore name=tlci-metadata-schema reason="tlci metadata S-expression, not TypeLisp source"
(typelisp-tlci-metadata
  (version "v1")
  (package (name "pkg-name") (version "0.1.0")))
```

`version` gates the schema. `package` gives the package identity as it appears
in `typelisp.pkg`. Unknown fields, unsupported versions, malformed
S-expressions, empty required sections, bad magic/version/arch/ABI/hash, and
truncated section ranges are diagnostics.

Metadata schema v2 keeps the container format version and callback ABI version
at `2`. It retains the v1 fields and may append `spmd-callables` after
`package`:

```lisp test=ignore name=tlci-metadata-schema-v2 reason="tlci metadata S-expression, not TypeLisp source"
(typelisp-tlci-metadata
  (version "v2")
  (package (name "pkg-name") (version "0.1.0"))
  (spmd-callables
    (helper
      (name "module.helper")
      (signature "(-> i64 i64)")
      (specialization
        (abi "spmd-call-v1")
        (backend "avx512")
        (lanes 8)
        (args "v")
        (result "v")
        (index-param -1)
        (symbol "__tl_spmd_pkg_module_helper_v8")))))
```

Each helper `name` is its canonical module-qualified source name and
`signature` is its canonical resolved ordinary source signature. A helper has
one or more specialization records. Records are ordered by helper name,
signature, backend, lanes, args, result, index-param, and symbol; duplicate or
out-of-order records are invalid. `abi` independently versions the private
active-mask call convention. Unknown nonempty ABI strings are preserved so
ordinary importers can still read the helper signature; selecting such a
specialization is an unsupported-capability diagnostic.

For `spmd-call-v1`, `backend` is `scalar` or `avx512` (AVX2 has no v1 record),
`lanes` is positive and is `1` for scalar, and `args` is a comma-free positional
string of `u`/`v` classes whose length equals the ordinary parameter count.
`result` is `unit`, `u`, or `v`. `index-param` is `-1` or a zero-based varying
source parameter that supplies the logical `foreach` index and accounts for the
hidden uniform index-base ABI operand. `symbol` is the exact nonempty,
target-independent TypeLisp linker symbol in the package runtime archive.
Windows scalar specializations use the six-position Internal ABI in §11.2,
including the hidden active-mask and index-base operands. They are not C
exports. Runtime archive identity schema `typelisp-package-runtime-inputs-v2`
invalidates archives produced with the preceding four-position convention.
Helper names and signatures are nonempty. Metadata v1 images continue to parse
and emit without this field and remain byte-layout compatible.

Metadata-only tlci files are valid: code, fixups, entries, symbols, and imports
are all empty. Their rodata may carry the auxiliary package identity,
source-set binding, frontend AST, and checked facts described above. Emission
is deterministic: an image's layout and content hash round-trip
byte-identically.

`typelisp inspect <file.tlci>` parses a tlci image with the same validation
path as loaders and prints a stable human-readable header, section table, and
package metadata. Malformed images surface the tlci parse diagnostic.

##### 5.17.1.3 Package consumer admission and dispatch

Package consumers discover dependency images from the executable root's
resolved direct dependency set and own their parsed images, keys, mappings, and
status in one registry per compiler job. Normal source visibility, alias, and
shadowing rules first resolve the macro declaration. Its physical
defining-source provenance then identifies the
owning registry slot; a same-named declaration from another package cannot
select that slot.

Admission validates the container and content hash, package name/version, and
exact current source-set binding before native use. A code-bearing image must
also pass format/callback ABI and build-host platform admission. Its imports are
resolved against the static named host registry before any entry runs. The
producer-compiler identity is retained in the stable package/image key. Exact
producer identity with the running compiler is additionally required before
hydrating compiler-internal frontend surfaces; native callback catalogs are
governed by their callback/schema checks and do not reinterpret compiler AST
memory. These checks establish integrity and exact-source trust, not publisher
authenticity or a security signature for future distributed/prebuilt packages.

A valid metadata-only image is a trusted zero-entry catalog. It is never passed
to the mapping API and contributes no code, fixup, entry, or import bytes. A
valid code-bearing image is writable only during relocation and import binding;
the loader then seals rodata read-only and code read/execute. The job registry
owns that mapping, its registration record, indexed macro entries, and terminal
shell state until it releases the mapping before destroying their arena.

Entry lookup returns a capability containing the registry handle and slot,
complete package/image key, registry generation, and mapped-entry generation.
Every component is revalidated immediately before dispatch. A dependency
`Expr` entry receives the already checked direct operand handles without
rebinding. `Module` and `Decls` entries receive the exact bound environment and
commit through the ordinary generated-module or ordered declaration-splice
transaction. A status-0 call that returns a result commits exactly one
host-owned result handle. A status-0 no-result call commits nothing and follows
the shell path below. On any nonzero status, the invocation session is discarded
and no partial AST, module, or declaration insertion survives. Dependency
dispatch failures are qualified by package name/version, image path, and macro
identity.

The first status-0 native call that returns no result marks that indexed
entry as a terminal shell for the current mapping generation, then reuses its
prepared operands for deterministic source CTFE. Known shells do not dispatch
again in that generation. No catalog, an uncataloged identity, a metadata-only
catalog, or an unavailable catalog takes the explicit source path without
entering mapped code. Unavailable classifications distinguish missing,
stale-source, package mismatch, wrong platform, unsupported format/schema,
malformed content, and mapping failure.

Source binding is rechecked before mapping. If current package source differs
from the image binding, the registry records an unavailable stale-source entry
with zero mapped bytes. Replacing an existing package slot increments the
registry generation and invalidates every capability from its previous key or
mapping. After rebuilding, the new source/image key is admitted as a new trusted
generation and native expansion resumes; repeated admission of that exact key
reuses the current generation. Source fallback and rebuilt native execution
must produce the same consumer output for the supported transformer.

### 5.18 Layout queries

Three comptime-only query forms expose type layout:

```lisp test=ignore name=default-layout-query-syntax reason="illustrative layout query example; not a standalone program"
(defstruct Stat
  (size i64)
  (mtime i64))

(define stat-size : i64 (comptime (size-of (type Stat))))
(define stat-align : i64 (comptime (align-of (type Stat))))
(define stat-mtime-offset : i64 (comptime (offset-of (type Stat) mtime)))
```

- `(size-of type-expr)` returns the byte size as `i64`.
- `(align-of type-expr)` returns the ABI alignment as `i64`.
- `(offset-of type-expr field-name)` returns the byte offset of `field-name`
  inside a struct as `i64`; `field-name` is a bare field identifier, not a
  string and not an evaluated expression.

`type-expr` must evaluate at compile time to a type value, usually from
`(type T)` or a comptime type parameter. `T` may name an imported nominal type
through an import alias or its module name; it denotes the declaration an
ordinary annotation of `T` names at that point, so same-named types of different
modules keep distinct layouts. `offset-of` requires a struct type and
a field that exists on that struct. `size-of` and `align-of` also work for enum
types using the TypeLisp tagged-union layout from section 3.5.3. All three
forms are valid only in compile-time-required contexts such as comptime
parameter evaluation, macro transformer evaluation, generated declaration
evaluation, and explicit `(comptime expr)` folds. During macro transformer
evaluation, the `type-expr` operand may be any expression that evaluates at
compile time to a type value, including a `(type T)` literal, a bound macro
operand declared `[T : type]`, or a type value returned by reflection; no
additional `(comptime ...)` wrapper is required, and the wrapped form gives the
same result. A query in syntax the transformer emits is checked where that
syntax is placed, so emitted runtime code is still rejected unless it folds the
query. To use a query result at runtime, the program must fold it through normal
comptime evaluation and store the resulting `i64`; the compiler must not expose
type or layout metadata as a runtime value.

Queries reject wrong arity, missing or runtime-only type operands, non-type
operands, non-struct `offset-of` operands, invalid field names, and use outside
a compile-time-required context.

---

### 5.19 `(with ([name init cleanup] ...) body ...)` - scoped resource cleanup

The `(with ...)` form provides explicit scoped cleanup of non-memory resources
such as file descriptors, process handles, temporary files, locks, and mapped
files. It is separate from `(with-arena ...)`: `with` calls cleanup functions
for resource values, while `with-arena` resets arena allocation for memory
owned by a lexical region.

Each binding has the form `[name init-expr cleanup-fn]`.

- `init-expr` is evaluated and bound to `name`.
- `cleanup-fn` must name or evaluate to a function of type `(-> T unit)`, where
  `T` is the type of `name`. If it is an expression, it is evaluated after
  `init-expr` succeeds and before the next binding begins.
- `name` is in scope for later bindings and for the body, but not before its
  own initializer.
- The body is a non-empty expression sequence; the last expression is the
  result of the `with` form.

```lisp test=ignore name=with-resource-normal reason="illustrative resource-cleanup example; not a standalone program"
(defstruct Handle (id i64))

(define (open-handle) : Handle
  (Handle 1))

(define (close-handle [h : Handle]) : unit
  unit)

(define (use-handle) : i64
  (with ([h (open-handle) close-handle])
    h.id))
```

Multiple bindings are initialized left-to-right and cleaned up in reverse
order. A binding whose initializer did not complete is not cleaned up. This
makes a multi-binding form equivalent to nested `with` forms for lifetime
purposes:

```lisp test=ignore name=with-resource-lifo reason="illustrative resource-cleanup example; not a standalone program"
(defstruct Handle (id i64))

(define (open-handle [id : i64]) : Handle
  (Handle id))

(define (close-handle [h : Handle]) : unit
  unit)

(define (use-two-handles) : i64
  (with ([outer (open-handle 1) close-handle]
         [inner (open-handle 2) close-handle])
    (+ outer.id inner.id)))
```

In the example above `inner` is closed before `outer`. Nested `with` forms
compose in the same way: the inner scope cleans up before execution continues
in the outer scope.

Cleanup runs when the body exits normally, and before a recoverable early
return (`try` propagation) leaves the scope: a body such as
`(with ([h (open-handle) close-handle]) (try (read-handle h)))` closes `h`
before the propagated failure leaves the `with` scope. Already-initialized
earlier bindings are cleaned up when a later initializer propagates a
recoverable failure. Panic/abort remains terminal and does not guarantee
cleanup unless a future unwinding model explicitly says so.

Cleanup functions return `unit`; any cleanup value is ignored. A cleanup
function that panics aborts the program, and the language does not guarantee
that remaining cleanup functions run after that abort.

A resource-bound value may not escape its `with` scope. It cannot be returned
as the result of the `with` form, stored into an outer binding or global, or
captured by a closure whose lifetime outlives the scope. The resource may be
used to compute a non-resource result before cleanup runs.

```lisp test=ignore name=with-resource-reject-escape reason="negative example for scoped resource cleanup checks"
(defstruct Handle (id i64))

(define (open-handle) : Handle
  (Handle 1))

(define (close-handle [h : Handle]) : unit
  unit)

(define (leak-handle) : Handle
  (with ([h (open-handle) close-handle])
    h))
```

Ordinary `let` never runs cleanup. A binding is cleaned up automatically only
when it is introduced by `with`, with an explicit cleanup function in the
binding. A `let` of a cleanup-owning aggregate must instead discharge the value
explicitly on every normal exit (section 4.7.1).
For cleanup-owning aggregate types (section 4.7.1), the explicit cleanup
function must be the aggregate type's declared cleanup function. The field
cleanup plan is then run by that aggregate cleanup function; `with` itself still
only owns the bound value and invokes one cleanup function per binding.

A `with` binding keeps the arena brands of its initializer, as a `let` binding
does. Because the owner's cleanup reads the owner when the scope ends,
`arena.destroy-safe!` of an arena whose brand the owner carries, and
`arena.rewind-safe!` of a phase that covers the owner's allocation, are rejected
while the owner is live. This holds even when the body never mentions the owner
again, and when a later binding shadows its name. An owner that was already
moved out is judged by the ordinary move rules instead. Invalidating a different
arena, or the same arena after the `with` scope has ended, is unaffected.

---

### 5.20 `(unsafe body ...)` and raw pointer operations

`unsafe` is the source marker for operations whose safety cannot be proven by
the TypeLisp typechecker. The form is an expression block like `begin`: it
evaluates one or more body expressions in order and returns the last value.

```lisp test=ignore name=unsafe-pointer-read-example reason="requires an external pointer provider"
(extern (first-byte) : (Ptr u8))

(define (main) : i64
  (unsafe
    (cast (ptr-read (first-byte)) : i64)))
```

An unsafe context does not disable normal type checking. It only permits forms
that are rejected in safe code because they can violate memory safety, ABI
contracts, aliasing assumptions, or region lifetime rules. Top-level unsafe
function and extern declarations use the `(unsafe declaration)` wrapper
described in section 4.3.1; there is no module-wide unsafe mode.

Entering an unsafe expression authorizes the unsafe operations evaluated in
that expression; it is not a coercion that removes checker-only effects. In
particular, an unsafe declaration can be called directly there but cannot be
returned, stored, captured, or otherwise converted to a plain function value.
Deferred lambda bodies begin in a safe context and must contain their own
explicit unsafe expression when they perform an unsafe call. Similarly, an
`(unsafe ...)` block introduced by a macro template authorizes only syntax
originating from that macro template; operands spliced from the macro call site
are checked in the call site's ambient safety context, so a macro cannot grant
unsafe permission to caller-supplied expressions.

The unsafe operation set:

Operands of raw-pointer, atomic, volatile, and syscall forms are evaluated once
from left to right. Each operand's value is captured before evaluating the next
operand; later mutation of its source binding does not change that value.

| Form | Safe? | Type rule | Notes |
|------|-------|-----------|-------|
| `(ptr-null : (Ptr T))` / `(ptr-null : (MutPtr T))` | Yes | returns the requested raw pointer type | Constructs a typed null pointer. |
| `(ptr-null : (CFunc mode signature))` | Yes | returns the requested `CFunc` type | Requires `nullable` or `unsafe-nullable` mode; the other modes reject null construction even inside `unsafe`. |
| `(c-fn-check f)` | Yes | `CFunc` -> corresponding non-null `CFunc` | Evaluates `f` once; exits with status 134 and a null C function pointer diagnostic if zero. Preserves signature and unsafe-call effect. |
| `(ptr-null? p)` | Yes | raw pointer or `CFunc` -> `bool` | Does not dereference or call `p`; does not refine its type. |
| `(ptr-read p)` | Unsafe | `(Ptr T)` or `(MutPtr T)` -> `T` | Reads `sizeof(T)` bytes at `p`; alignment, validity, initialization, and lifetime are caller obligations. |
| `(ptr-write! p value)` | Unsafe | `(MutPtr T)` and `T` -> `unit` | Writes `sizeof(T)` bytes; writing through `(Ptr T)` is rejected. |
| `(deref p).field` | Unsafe | `(Ptr T)` or `(MutPtr T)` with struct `T` -> the field's type | Reads only that field, at its offset from `p`; the pointee is not copied. Further projections may follow, as in `(deref p).a.b` or `(array-ref (deref p).items i)`. |
| `(set! (deref p).field value)` | Unsafe | `(MutPtr T)` with struct `T`, and the field's type -> `unit` | Stores only that field, at its offset from `p`. The nested places `(deref p).a.b`, `(tuple-ref (deref p).pair 0)` and `(array-ref (deref p).items i)` are assignable the same way; assigning through `(Ptr T)` is rejected. |
| `(ptr-offset p n)` | Unsafe | raw pointer and integer -> same raw pointer type | Adds `n * sizeof(T)` bytes. Negative offsets are allowed but unsafe. |
| `(ptr-cast p : (Ptr T))` / `(ptr-cast p : (MutPtr T))` | Unsafe | raw pointer -> requested raw pointer type | Includes const/mutable pointer casts; there is no implicit `MutPtr` to `Ptr` coercion. |
| `(ptr-addr-of place)` | Unsafe | addressable storage slot/place of type `T` -> `(MutPtr T)` | Produces a raw pointer to compiler-known storage without creating a checked borrow or lifetime pin. A whole reference-value slot is addressable, but projections through its referent are not. |
| `(ptr->int p)` | Unsafe | raw pointer -> `u64` | Exposes the target address representation. |
| `(int->ptr n : (Ptr T))` / `(int->ptr n : (MutPtr T))` | Unsafe | integer -> requested raw pointer type | Address validity is entirely outside the typechecker. |
| `(atomic-load p)`, `(atomic-store! p v)`, `(atomic-add! p d)`, `(atomic-fetch-add! p d)`, `(atomic-cas! p expected new)` | Unsafe | raw pointer atomics for `T` in `i32`, `i64`, `u32`, or `u64`; update forms require `(MutPtr T)` and matching values | Sequentially consistent x86-64 memory operations. Load returns `T`; store/add return `unit`; fetch-add and CAS return the previous value observed at `p`. |
| `(volatile-load p)`, `(volatile-store! p v)` | Unsafe | raw pointer volatile access for `T` in `i32`, `i64`, `u32`, or `u64`; stores require `(MutPtr T)` and matching values | Emits exactly one load or store memory access for each source operation and prevents elision, reordering, common-subexpression elimination, loop-invariant hoisting, and folding of that operation. Volatile does not provide inter-thread memory ordering; use atomics for synchronization. |
| `(syscall number arg0 ... arg5)` | Unsafe | integer operands -> `i64` | Issues a raw Linux x86_64 host syscall. The number plus up to six arguments are passed directly to the kernel ABI; argument validity, pointer lifetimes, platform availability, and side effects are caller obligations. |

`deref` of a raw pointer is a place only as the receiver of a struct-field
projection. A bare `(deref p)` is rejected: the whole pointee is read with
`ptr-read` and written with `ptr-write!`. A raw field place follows the
`ptr-read` / `ptr-write!` contract rather than the borrow and move rules. A read
copies the field's representation without moving it out of the pointee, so a
non-Copy field read this way aliases the stored value. A store overwrites the
old field value without dropping it: no cleanup runs and no ownership check
applies to the old value, and references stored through the pointer are not
lifetime-checked. The pointer operand is evaluated before the stored value.
`replace!` and borrows of a field reached through a raw pointer are rejected.

A byte copy of a dynamic-array descriptor (`(__tl_dyn-array T)`, or a value
containing one), made with `ptr-read` or any other raw copy, is a move of that
array: the caller must not use the source descriptor again. In particular,
`__tl_array-push!` may extend a buffer in place when it ends at the arena's
allocation cursor, so pushing through two copies of one descriptor can make
the second push overwrite the element the first one appended.

`stdlib.ffi` provides caller-owned C string marshalling helpers on top of
this raw-pointer surface. `ffi.c-bytes-required-bytes` computes
`bytes-length + 1`, `ffi.c-bytes-interior-nul?` rejects byte slices that cannot
be passed to ordinary NUL-terminated C APIs, and the unsafe `ffi.c-bytes-copy!`
copies into a caller-provided `(MutPtr u8)` with an explicit capacity before writing the
trailing NUL byte. The helper returns a structured result for success,
interior-NUL input, or too-small buffers; it does not allocate, does not create
implicit `String -> Ptr` or `bytes -> Ptr` coercions, and does not extend the
input slice's lifetime. The `ffi.c-string-*` compatibility wrappers borrow their
`String` input as `(& r bytes)` and delegate to the byte-slice implementation.

`ptr-addr-of` addressable places are:

- A whole local or parameter storage slot, including scalar, aggregate, and
  reference-value locals/parameters. For a reference-valued slot, the pointer
  addresses the slot containing the reference; it does not address the
  reference's referent.
- An ordinary global storage slot. This does not constitute a safe by-value
  read: dereferencing the resulting raw pointer to copy a non-Copy handle is an
  explicit unsafe ownership/aliasing operation whose validity is entirely the
  caller's responsibility.
- An external data storage slot, under the `extern` storage contract above.
- A struct field path rooted in addressable local, parameter, or ordinary
  global storage, written with dotted projection such as `place.field`.
- A fixed-array element path rooted in addressable storage, written as
  `(array-ref place index)`. The root must have fixed-array type
  `(Array T N)` at that projection; private dynamic-buffer element
  sugar is not addressable in v1. The element index is checked with the same
  bounds policy as fixed-array element access before the pointer is returned.

The operation's result type is `(MutPtr T)` for the selected local, parameter,
ordinary global, or external data storage slot of type `T`. V1 does not define
projections through a reference root: if a slot `r` has type `(& r T)` or `(&mut r T)`,
`(ptr-addr-of r)` addresses the reference value and is valid, while
`(ptr-addr-of r.field)` and `(ptr-addr-of (array-ref r i))` are rejected.

The checker only verifies that the form appears in an unsafe context and that
the operand is a storage-backed addressable place. Taking a raw address does
not mark the place borrowed, does not keep it live, and does not prevent later
owner moves, assignment, arena reset/destroy, or aliasing through other unsafe
operations. Escaping, storing, or using the pointer after the owner becomes
invalid is entirely the caller's responsibility.

The lowerer must derive field and element addresses from the original storage
root, not by first loading or copying the aggregate value. The expected shape
is address-of the root storage slot followed by target-layout field offsets or
element-size address derivation.

Outside the raw-pointer surface: address-of globals, temporaries, enum payload
projection, tuple projection, box projection, private dynamic-buffer
element sugar, slice views, provenance tracking, pointer
comparisons beyond `ptr-null?`, pointer-to-function casts, and any
borrow-checked reference surface. Pointer-to-aggregate-field or
pointer-to-array-element support does not imply by-value aggregate extern ABI
support; C ABI aggregate argument and return classification remains a separate
backend concern.

---

## 6. Built-in functions and runtime

### 6.1 Core builtins

The compiler owns a small core builtin surface: element operations over
fixed-size arrays, a small set of string indexing/slicing primitives, and
the CPU instruction intrinsics. Everything else — including printing,
`panic` / `error`, and all richer I/O — is ordinary standard-library code
imported with dotted imports: I/O in `stdlib.io` and `stdlib.fs`, process
arguments and environment in `stdlib.env`, CPU capability checks in
`stdlib.cpu`, string inspection and parsing in `stdlib.string`, and string
building in `stdlib.str_cat` / `stdlib.text_buf`. Unimported uses of stdlib
names are unbound source names. The backend may emit private runtime symbols
used by the stdlib extern wrappers; user code must not call private names
directly.

**Printing and failure.** `print`/`println` and `eprint`/`eprintln` are the
`stdlib.io` value-output macro pairs; `print-format` is a migration alias for
`print`. `format.args` retains a literal format plan and its borrow-checked
arguments without rendering the final text. `format.format` accepts either a
literal template plus values or one retained Arguments package and returns the
formatted text as a `String`; `format.write!`/`format.writeln!` accept the same
two forms, stream into a mutable writer, and return `FormatResult`.
The three newline forms also accept no template at all: `(io.println)`,
`(io.eprintln)` and `(format.writeln! writer)` write exactly one LF byte
(`0x0a`, never CRLF, on every target) through the same sink, error path and
allocation policy as their template-bearing forms. Only the template is
optional; `writeln!` still requires its writer, and `print`, `eprint` and
`write!` still require a template.

```lisp test=run name=format-empty-newline-forms exit=42 stdout="\na\n\n"
(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)
(import stdlib.string)

(define (main) : i64
  (let
    [bytes : byte_buf.ByteBuf (byte_buf.with-capacity 4)]
    [result : format.FormatResult (format.writeln! bytes)]
    [text : String (byte_buf.to-string bytes)]
    (begin
      (io.println)
      (io.println "a")
      (io.println)
      (match result
        [(format.FormatOk)
          (if (string.eq (& text) "\n")
            42
            1)]
        [(format.FormatErr _) 2]))))
```

`stdout-write` and `stderr-write` provide lower-level
borrowed-byte output, while `print-error`, `panic`, and `error` accept borrowed text. These
are ordinary standard-library definitions; unimported uses are unbound source
names. `panic` and `error`
report a failure and terminate the process; `error` is an alias for `panic`,
and both have return type `never` (section 9).

An unbound compatibility name that is known to come from the standard library
has a structured help diagnostic naming its provider and the import to add.
Other unbound names receive a `did you mean NAME?` help diagnostic when a
deterministic best candidate is within the checker's bounded spelling distance
among names visible at that source location.

**CPU intrinsics.** The low-level CPU instruction forms `cpuid-eax`,
`cpuid-ebx`, `cpuid-ecx`, `cpuid-edx`, and `xgetbv` are compiler intrinsics.
Public CPU capability checks use `stdlib.cpu`. The private polymorphic
`__tl_float_sqrt` intrinsic accepts exactly one `f64` or `f32` and lowers to
SSE2 `sqrtsd` or `sqrtss` in scalar code, and to packed `sqrtpd`/`sqrtps`
(SSE2) or `vsqrtpd`/`vsqrtps` (AVX2, AVX-512) inside eligible SIMD `foreach`
gangs (direct and masked). Predicated tails and masked branches suppress
inactive lanes—using EVEX zero-masking (`{%k}{z}`) on AVX-512 and active-mask
sanitization of inactive lanes to `+0.0` before `vsqrt*`/`sqrt*` on AVX2 and
SSE2—so inactive negative or signaling-NaN operands never raise faults while
active lanes follow the active MXCSR rounding mode and IEEE-754 special-value
behavior. The private polymorphic `__tl_float_to_bits` and
`__tl_float_from_bits` intrinsics reinterpret `f64`/`u64` or `f32`/`u32` values
without conversion. They lower to the register bitcast operation (in-place
vector register reinterpretation in eligible SIMD `foreach` gangs, direct and
masked) and never allocate or call a runtime symbol. Public
`stdlib.math.f64-sqrt` and `stdlib.math.f32-sqrt` wrappers expose typed square
root, and `stdlib.math.sqrt` evaluates one `f64` or `f32` expression once while
preserving its type. They emit the matching scalar or packed hardware square
root instruction without allocation, runtime calls, libm, or CRT dependencies.
Under the default MXCSR round-to-nearest, ties-to-even mode, positive finite
normal and subnormal inputs are correctly rounded, signed zeros retain their
sign, positive infinity is unchanged, and negative inputs produce NaN. NaN
results follow the hardware contract; signaling-NaN payload, quieting, and
exception details are not promised. Other public typed wrappers,
classification/sign helpers, exact special values, and `scalbn`-style
power-of-two scaling live in `stdlib.math`.
Float bit reinterpretation preserves every bit, including signed zero and NaN
payloads. The scaling helpers follow IEEE-754 arithmetic under the active
rounding environment; the default environment is round-to-nearest, ties to
even. Private float intrinsics are runtime-only; CTFE continues to reject
non-finite construction and unsupported float operations.

`stdlib.math` also provides freestanding `f64-sin`, `f64-cos`, `f64-tan` and
binary32 counterparts. They share a full-finite-range `pi/2` reducer and use
precision-specific polynomial kernels without allocation, extern calls, x87
transcendentals, or an FMA requirement. In the default round-to-nearest mode,
their maximum error is below 1.5 ULP. Sine and tangent preserve signed zero,
cosine of either zero is exactly one, infinities produce NaN, and NaN inputs
remain NaN. Floating exception flags and signaling-NaN payload behavior are
not part of this initial contract.

`stdlib.math.f64-exp` and `stdlib.math.f32-exp` provide natural exponential
functions through deterministic table reduction and polynomial evaluation.
`stdlib.math.exp` preserves an `f64` or `f32` operand type and evaluates its
expression once. Under the default round-to-nearest, ties-to-even mode, finite
results are within one ULP; overflow returns positive infinity and underflow
is gradual through subnormals. Both signed zeros map to one, negative infinity
maps to zero, positive infinity is unchanged, and NaNs remain NaN. The
implementations allocate no storage and reference no runtime, libc, libm, CRT,
x87 transcendental, or FMA facility.

`stdlib.math.f64-log` and `stdlib.math.f32-log` provide natural logarithms
through deterministic bit decomposition, table reduction, and polynomial
evaluation; binary64 uses the non-FMA compensated reduction. `stdlib.math.log`
preserves an `f64` or `f32` operand type and evaluates its expression once.
Under default round-to-nearest, ties-to-even mode, finite results are within
one ULP. Either signed zero maps to negative infinity, negative finite values
and negative infinity produce NaN, one maps to positive zero, positive infinity
is unchanged, and NaN inputs remain NaN. Floating exception flags and
signaling-NaN payload behavior are outside the initial contract. The
implementations allocate no storage and reference no runtime, libc, libm, CRT,
x87 transcendental, or FMA facility.

`stdlib.math.f64-pow` and `stdlib.math.f32-pow` provide freestanding power
functions through deterministic logarithm/exponential table reduction and
polynomial evaluation; binary32 evaluates its logarithm and exponential cores
in binary64. `stdlib.math.pow` requires both operands to share one `f64` or
`f32` type, preserves that type, and evaluates each operand once. Under
default round-to-nearest, ties-to-even mode, finite results are within one
ULP. The full IEEE-754 decision table is implemented: any base to a zero
exponent is one, one to any exponent is one, negative one to either infinity
is one, and NaN in either operand propagates; signed zeros and infinities
follow the usual sign rules, with negative zero or negative infinity to an
odd integral exponent staying negative; a negative finite base with a
nonintegral exponent produces NaN; overflow returns the signed infinity; and
underflow is gradual through subnormals with the correct signed zero.
Floating exception flags and signaling-NaN payload behavior are outside the
initial contract. The implementations allocate no storage and reference no
runtime, libc, libm, CRT, x87 transcendental, or FMA facility.

`stdlib.math.f64-mul-add` and `stdlib.math.f32-mul-add` are the explicit fused
multiply-add: `(f64-mul-add a b c)` is `a * b + c` evaluated as if with
unbounded precision and rounded once to the result type, to nearest with ties
to even. `stdlib.math.mul-add` requires three operands of one `f64` or `f32`
type, preserves that type, and evaluates each operand once, left to right.
Overflow returns the signed infinity; underflow is gradual through subnormals,
and a nonzero exact value that rounds to zero keeps its sign. When the exact
value is zero, the result is negative zero only if the product is a negative
zero and `c` is negative zero; nonzero terms that cancel exactly give positive
zero. A NaN operand, an infinite factor times a zero factor (whatever `c` is),
and an infinite product plus the opposite infinity produce NaN, whose sign and
payload are outside the contract; an infinite product otherwise decides the
result, and a finite product plus an infinite `c` returns `c`. Every target,
backend mode and optimization level returns the same bits: the operation is
defined by exact integer arithmetic, and an implementation may use a hardware
fused multiply-add instruction only where it produces those bits. The
compiler never contracts ordinary arithmetic such as `(+ (* a b) c)` into
this operation, and never expands this operation into a multiply followed by
an add; the two expressions round differently:

```lisp test=run name=math-mul-add-rounds-once exit=42 stdout=""
(import stdlib.math)

(define (main) : i64
  (let
    [x : f64 (math.f64-from-bits 0x3ff0000000400000)]
    [minus-one : f64 -1.0]
    ;; x = 1 + 2^-30, so x * x = 1 + 2^-29 + 2^-60 exactly. The product alone
    ;; rounds the last term away; the fused form keeps it.
    [two-roundings : f64 (+ (* x x) minus-one)]
    [fused : f64 (math.mul-add x x minus-one)]
    (if (and
      (= (math.f64-to-bits two-roundings) 0x3e20000000000000)
      (= (math.f64-to-bits fused) 0x3e20000000200000))
      42
      1)))
```

`stdlib.math.f64-floor`, `f64-ceil`, `f64-trunc` and `f64-round`, and the
binary32 `f32-floor`, `f32-ceil`, `f32-trunc` and `f32-round`, round to an
integral value of the same type: down, up, toward zero, and to nearest with
halfway cases away from zero (C `round`, not ties to even). A result of zero
keeps the sign of the input, so `(f64-ceil -0.5)`, `(f64-trunc -0.7)` and
`(f64-round -0.4)` are negative zero. NaN inputs are returned with their sign
and payload, infinities are unchanged, and values of magnitude at least 2^52
(binary64) or 2^23 (binary32) are already integral and are returned as they
are. The functions are defined on the IEEE bits by integer arithmetic, so
every target, backend mode and optimization level returns the same bits; they
need only scalar SSE2, never convert through an integer type, and raise no
floating exception.

**Array and borrowed-Slice element operations.** The public `Array` type is the
fixed `(Array T N)` form. Core element operations also accept the immediate
borrowed Slice reference forms described in section 3.2:

| Builtin | Signature | Description |
|---------|-----------|-------------|
| `make-array` | `type comptime-i64 → (Array T N)` | Construct a fixed array whose non-negative compile-time length is `N` as zeroed storage of the ZII element type `T` (§5.12.1, "Zero value of each type"). A non-ZII element type is rejected with the classifier's reason, including at length zero |
| `length` | `(Array T N) → i64` / `(& r (Array T N)) → i64` / `(&mut r (Array T N)) → i64` / `(__tl_dyn-array T) → i64` (private) / `(& r (Slice T)) → i64` / `(&mut r (Slice T)) → i64` / `String → i64` | Evaluate the receiver once; fixed arrays return constant `N`, while private dynamic buffers, borrowed Slices, and strings use their respective length representations |
| `array-length` | `(Array T N) → i64` / `(& r (Array T N)) → i64` / `(&mut r (Array T N)) → i64` / `(__tl_dyn-array T) → i64` (private) / `(& r (Slice T)) → i64` / `(&mut r (Slice T)) → i64` | Array-only alias for `length`; fixed arrays return constant `N` |
| `array-ref` | `(Array T N) i64 → T` / `(& r (Array T N)) i64 → T` / `(&mut r (Array T N)) i64 → T` / `(& r (Slice T)) i64 → T` / `(&mut r (Slice T)) i64 → T` | Bounds-checked read/place projection through an owned fixed array, a supported reference, or a borrowed Slice receiver |
| `(set! (array-ref place index) value)` | `place i64 T → unit` | Bounds-checked write through an owned fixed-array place, mutable fixed-array reference, or mutable Slice receiver; shared receivers are rejected |
| `replace!` | `place T → T` | Evaluate and reserve initialized writable storage once, return its old value by copy/move, and commit a caller-supplied `T` without an uninitialized interval |
| `slice-view` | `source i64 i64 → (& r (Slice T))` | Checked, allocation-free view over a fixed array, private dynamic buffer, suitable reference, or borrowed Slice; source and indices evaluate once left-to-right |
| `slice-mut-view` | `source i64 i64 → (&mut r (Slice T))` | Checked, allocation-free exclusive view over a mutable fixed/dynamic array, suitable mutable reference, or mutable Slice; no shared-to-mutable strengthening |
| `slice-split-at` | `(& r (Slice T)) i64 → (Tuple (& r (Slice T)) (& r (Slice T)))` | Checked, allocation-free shared split into `[0, mid)` and `[mid, len)`; a mutable Slice input may be shared for this operation |
| `slice-split-at-mut` | `(&mut r (Slice T)) i64 → (Tuple (&mut r (Slice T)) (&mut r (Slice T)))` | Checked compiler-trusted disjoint split; both mutable halves may remain live while the parent and originating owner remain borrowed |

An `array-ref` element borrowed from a Slice retains that Slice's lifetime and
provenance. A subview likewise remains tied to the originating owner; creating
one does not allocate or copy elements, and nested views keep the parent borrow
live until their last use.

**Core string primitives.** The following string operations are
compiler-owned:

| Builtin | Signature | Description |
|---------|-----------|-------------|
| `string-copy` | `(& r str) → String` | Fresh active-arena copy of borrowed text |
| `substring` / `string-slice` | `(& r str) i64 i64 → String` | Fresh string of `len` bytes at byte offset `start` (a `[start, start+len)` slice); bounds checked |
| `substring-view` / `string-slice-view` | `(& r str) i64 i64 → (& r str)` | Borrowed view of the same range; bounds checked; copies no bytes |
| `int->string` | `i64 → String` | Format integer as decimal string |

Owned `String` arguments place an auto-borrow at typed call sites. Per the
section 3.11 contract, non-consuming text inputs take `(& lifetime str)`
while allocating operations return owned `String`.

**Bounds checks and traps.** `array-ref` reads/place writes, indexed
`replace!`, the imported
`string-ref`, and `substring` / `string-slice` / `substring-view` perform
runtime bounds checks. An out-of-bounds access calls the `tl_oob_abort`
runtime trap, which writes to stderr and exits with code 134. Slice views also
reject a negative `start` or `len`, `start` greater than the source length, and
`len` greater than the remaining range; the checks are ordered to avoid signed
overflow. Slice splits reject a negative midpoint or one past the input length,
using one unsigned comparison before subtraction or pointer arithmetic.
Zero-length and zero-sized-element views are valid. Every invalid Slice range
takes the same `tl_oob_abort` path.

**String inspection (`stdlib.string`).** Public string inspection and
parsing helpers are stdlib definitions, unbound until the module is
imported:

| Helper | Signature | Description |
|--------|-----------|-------------|
| `string-length` | `String → i64` / `(& r str) → i64` | String byte length |
| `string-ref` / `char-at` | `(& r str) i64 → char` | Read byte from string (bounds checked) |
| `string-eq` / `string=?` | `(& l str) (& r str) → bool` | Byte-wise string comparison |
| `string.>int` | `(& r str) → i64` | Decimal parse; legacy decimal parser rules |

These helpers lower through private compiler-owned intrinsics
(`__tl_string_length`, `__tl_string_ref`, `__tl_string_eq`,
`__tl_string_to_int`). Owned `String` arguments auto-borrow at typed call
sites.

**String building.** Fixed-arity string concatenation is the stdlib macro
`stdlib.str_cat`'s `(str_cat.str-cat ...)`; incremental builders use
`stdlib.text_buf`. `str-cat` uses direct one-allocation `stdlib.string`
helpers for two to five operands and expands longer calls to an internal
`string.concat-all` call over a borrowed native `Slice String` view of one
compiler-private packed buffer, so long calls allocate no chunk intermediates.
The deprecated `string-append` and
`string-concat` names remain staged lint targets for old source, while
`tl_string_concat*` remains a runtime-plan compatibility ABI documented below.
They are bare builtin spellings only: `stdlib.string` does not export them, so a
module-qualified `string.string-append` or `string.string-concat` (through any
alias or the full module path) is rejected as an unbound name, like any other
name a module does not declare.

**Literal formatting and nominal display.** `stdlib.format` owns the literal
`args`, `format`, `write!`, and `writeln!` macros, their template scanner, all
placeholder dispatch, scalar conversion, and the shared `Formatter` /
`FormatResult` writer ABI. `stdlib.io` depends on that module: `io.print` and
`io.eprint` stream the same plan to stdout and stderr, while the `*ln` siblings
append exactly one newline. `io.print-format` is a migration alias for
`io.print`. `stdlib.format` must not import `stdlib.io`.

`format.args literal ...` parses the same immutable plan at macro expansion
and returns a structural Arguments package containing a capture-free renderer
and its anchors. Construction evaluates each supplied or captured expression
once in source order and allocates aggregate package storage, but never the
final combined text. Non-Copy caller values are retained through shared
anchors, so replay does not move them; the package may be replayed repeatedly,
nested as a default-display argument, materialized with `format.format`, or
passed as the sole formatting operand to any writer or stdio macro. Its
inferred structural type preserves every anchor lifetime. Consequently an
Arguments value cannot outlive a referenced local or source arena. A temporary
created for the package remains hidden in the generated lexical scope for no
longer than the Arguments value. No public nominal type erases these lifetimes.

Templates accept implicit `{}`, zero-based indexed `{0}`, and named `{name}`
placeholders plus `{{` / `}}` escapes. Each `{}` selects and advances an
independent implicit positional iterator; indexed and named selections do not
advance it, so `"{1} {} {0} {}"` with arguments `"1"`, `"2"` renders
`"2 1 1 2"`. Decimal indices allow leading zeroes, may be reused, and are
limited to the deterministic signed-`i64` range rather than the host's
`usize` range.

Explicit named values use `(format.named name value)`, must follow every
positional value, and may be reused. A named placeholder with no explicit
value captures the same-spelled lexical variable at the macro call site.
Every supplied positional or named value must be selected, duplicate explicit
names are rejected, and every supplied expression is evaluated exactly once in
source order before the flat final concatenation. Placeholder names use
TypeLisp identifier spelling, including contextual keyword spellings. Rust
`r#name` is written `name` in both the placeholder and TypeLisp binding; bare
`_` is rejected. The byte-oriented string inspection API supports Rust's
trailing-placeholder-whitespace rule for ASCII tab, newline, vertical tab,
form feed, carriage return, and space. Non-ASCII Unicode whitespace is a
diagnosed non-equivalence until compile-time string inspection exposes Unicode
scalar values. Interior whitespace remains unsupported.

A placeholder may append `:` and the stable Rust-style format-spec grammar
`[[fill]align][sign]['#']['0'][width]['.' precision][type]`. Fill is exactly one
TypeLisp byte and alignment is `<`, `^`, or `>`; when alignment is omitted,
nonnumeric values align left and numeric values align right. Width counts bytes
and never truncates. It may be an inline nonnegative signed-`i64` decimal or a
zero-based positional/named count reference written `N$` or `name$`. A dynamic
count must have exact source type `i64` and traps before allocation when
negative. Count references count as argument uses but do not advance the
implicit value iterator.

Precision may be an inline nonnegative signed-`i64` decimal, a positional or
named count reference written `N$` or `name$`, or `*`. Dollar references obey
the width rules and do not advance the implicit iterator. Star takes its count
from the current implicit positional argument and advances that iterator once;
an implicit value therefore follows the count, while an indexed or named value
does not advance the iterator itself. Thus `{:.*}` consumes count then value,
whereas `{2:.*}` and `{name:.*}` consume only the implicit count. Dynamic
precision requires exact source type `i64` and traps with the precision-count
diagnostic before rendering or allocation when negative. An omitted precision
remains distinct from explicit zero in the shared options value. Ordinary
integral Display and radix rendering accepts and ignores precision. `String`,
borrowed `str`, `bool`, `char`, and the `String` returned by an owner Display
hook truncate to `min(precision, rendered-byte-length)` before width/fill/
alignment is applied. This precision counts TypeLisp characters, which are
bytes: it does not decode or validate UTF-8, so a boundary may split a
multi-byte UTF-8 sequence, and embedded NUL and bytes above `0x7f` remain
ordinary output bytes. This is an intentional difference from Rust's
Unicode-scalar count and keeps precision in the same unit as TypeLisp width.
For `f32` and `f64`, a present precision instead selects fixed decimal Display:
finite values have exactly that many digits after the decimal point, precision
zero omits the point, and conversion rounds the exact source-width IEEE-754
value to nearest with ties to even. Signed zero and a negative finite value
that rounds to zero retain their minus sign. Precision does not alter
`inf`/`-inf`/`NaN`, and `#` does not force a point at precision zero. Checked
output-length arithmetic traps before rendering on signed-`i64` overflow.

For the `e` and `E` selectors, precision instead counts digits after the one
leading decimal digit for every fixed-width integer and for `f32`/`f64`.
Omitted precision emits the shortest exact integer spelling or the shortest
round-tripping source-width float spelling, normalized to one leading digit;
insignificant coefficient zeroes are omitted. A present precision emits
exactly that many digits after the point and rounds the exact value to nearest
with ties to even, including carry into the leading digit and exponent.
Positive exponents have no `+` or leading zeroes; negative exponents have one
`-`; `E` changes only the exponent marker. Signed zero is preserved as
`-0e0`/`-0E0`, infinities remain `inf`/`-inf`, and every NaN is the signless
canonical `NaN`. Precision does not alter those special values. `#` is a
documented no-op for exponent formatting, including at precision zero.
Checked exponent output-length arithmetic traps before rendering on
signed-`i64` overflow. Width, fill, alignment, `+`, and sign-aware zero padding
then use the common numeric option path. Other builtin, raw-pointer, checked
reference, and nominal values receive a selector-and-type diagnostic at the
placeholder occurrence.

The `+` sign emits a plus for nonnegative fixed-width integer and float values
except canonical `NaN`, whose spelling is always signless, and is rejected for
nonnumeric values; `-` is accepted as the Rust-compatible no-op.
The `0` flag performs numeric sign-aware zero padding, inserting zeroes after an
existing or requested sign and after a base prefix when a type-specific
renderer supplies one; it overrides fill/alignment for that numeric value. `#`
does not change default Display output. For every fixed-width integer, `b`,
`o`, `x`, and `X` select binary, octal, lowercase hexadecimal, and uppercase
hexadecimal. Zero and positive values use the minimal digit count. A negative
signed value uses the exact two's-complement width of its selected type, so
`-1i8` renders as `11111111`, `377`, `ff`, or `FF`, while `-1i16` hexadecimal
is `ffff`. With `#`, the prefixes are `0b`, `0o`, and `0x`; uppercase hex keeps
the prefix lowercase. A requested plus precedes that prefix, and sign-aware
zero padding follows the sign and prefix while counting both toward width.
Radix precision is accepted and ignored like ordinary integral Display.
Nonnumeric values receive a selector/type diagnostic. The `e` and `E`
selectors use the exponent semantics above. The selectors `?`, `x?`, and `X?`
select ordinary Debug, Debug with lowercase hexadecimal integer leaves, and
Debug with uppercase hexadecimal integer leaves. `#?` is the same ordinary
Debug mode with alternate/pretty intent. `DebugOptions` retains the resolved
`FormatOptions` and a closed `DebugIntegerMode`; later aggregate builders and
owner hooks thread that immutable value rather than reconstructing dynamic
counts. Malformed, duplicated, or out-of-order options are rejected during
macro expansion.

Primitive Debug supports `unit`, `bool`, all eight fixed-width integers,
`f32`/`f64`, `String`, borrowed `str`, `char`, raw pointers, transparent checked
references to supported leaves, and retained Arguments. Decimal integer Debug
matches Display. `x?`/`X?` instead use the same-width two's-complement
hexadecimal rules as `x`/`X`; `#x?`/`#X?` add the lowercase `0x` prefix.
Precision is ignored for integer and pointer leaves. Bool and unit use
`true`/`false` and `()`; precision truncates those bytes before nonnumeric
width/fill/alignment, while sign, zero, alternate, and the integer mode do not
change their content.

General float Debug preserves source width and signless canonical `NaN`.
Without precision, integral fixed-form values retain one fractional digit,
including `0.0` and `-0.0`; finite nonzero magnitudes below `1e-4` or at least
`1e16` use the shared lowercase exponent normalization, while both threshold
endpoints choose the specified side. A present precision selects the same exact
fixed-decimal, half-even implementation as Display and suppresses exponent
selection. `x?` and `X?` do not alter float text. Common numeric sign, width,
fill, alignment, and zero padding apply after float or integer Debug rendering.

String/str Debug uses double
quotes and char output uses single quotes. Printable ASCII `0x20..0x7e` is
literal except for backslash and the active delimiter; the inactive quote is
literal. NUL, tab, LF, CR, backslash, and the active delimiter use `\\0`,
`\\t`, `\\n`, `\\r`, `\\\\`, and a backslash plus that delimiter. Every other
byte uses lowercase fixed-width `\\xNN`. The result is therefore ASCII-only
even for bytes above `0x7f`; this byte-oriented rule is an approved difference
from Rust's Unicode-oriented Debug. A checked count pass completes before one
backing-byte allocation and the write pass, and signed-`i64` length overflow
traps before deriving or writing a destination. Width, precision, fill,
alignment, sign, zero, alternate, and integer mode deliberately do not pad or
truncate these already-quoted leaves.

Raw-pointer Debug uses the same lowercase `0x` address spelling and unsafe
call-site gate as `p`; `x?`/`X?` do not change its case. Alternate pointer Debug
uses the 64-bit full-width spelling. Checked shared and mutable references are
transparent: they forward the same Debug mode and options and never print a
checked-reference address. A raw-pointer referent is converted but never
dereferenced. Retained Arguments replay their stored plan byte-for-byte under
ordinary, alternate, lower-hex, or upper-hex Debug. Outer Debug options never
rewrite or enter that plan, and writer/stdout/stderr replay remains direct
without a final combined String.

A nominal struct or enum can provide Debug in its canonical owner module with
`debug` or `debug-<NominalName>`. The hook has signature
`(-> (& T) (&mut stdlib.format.Formatter) stdlib.format.DebugContext stdlib.format.FormatResult)`.
A matching plain hook and matching qualified hook are ambiguous. A qualified
hook takes precedence over a plain hook intended for another nominal in the
same module, and must itself have the expected shape. A missing or wrong-shaped
hook is diagnosed at the formatting site. Debug is independent from the
`to-string` and `format-write` Display protocols. An unsafe Debug declaration
requires an explicit unsafe context wherever its generated direct call appears.
The check applies even when runtime control flow skips the call. Raw-pointer
leaves retain their own call-site safety check.

An owner hook receives a shared borrow of its value, the exclusive Formatter
borrow for its destination, and the current context. Owned operands are
evaluated once, and borrowed temporaries live through the direct call.
`debug-child!` writes one child through the same dispatch. `debug-list`,
`debug-tuple`, `debug-variant`, `debug-struct`, `debug-map`, and `debug-set`
create lifetime-tied builders. Entry and field operations take a mutable
borrow of the builder. The corresponding `*-finish` consumes it and reports
the Formatter result. The exclusive Formatter loan stays live while the builder
is in use.

Compact builders use comma-space separators. A singleton tuple has a trailing
comma, and a singleton tuple variant does not. Named structs use
`Name { field: value }` and maps use `{key: value}`. Empty named structs and
variants render their name. In pretty mode (`#`), each nonempty aggregate
puts each entry on its own line, indented by four ASCII spaces per aggregate
level and followed by a comma. The closing delimiter aligns with the opening
line. Child integer leaves use the original `?`, `x?`, or `X?` mode.
A write failure preserves the first status and prevents later writes and
Debug hook calls in the same plan. String, stdout, stderr and caller writers
use the same renderer.

Top-level Debug starts with 64 remaining child descents. A builder entry,
checked reference or Box descent spends one unit. At zero, a child writes
ASCII `...` without evaluating the child expression, dereferencing it or
calling its hook. A primitive at the current level still renders. Checked
references and Box are transparent in the output. A conforming hook forwards
the supplied context. Public constructors and the public formatting macro
allow arbitrary hooks to start a separate Debug root, so this protocol does
not bound recursion across deliberately restarted roots.

Structural aggregates without an implemented Debug route receive a focused
unsupported-type diagnostic. In particular arrays, slices and arbitrary
tuples do not implicitly derive Debug.

The `p` selector accepts direct `(Ptr T)` and `(MutPtr T)` values, plus a shared
borrow whose referent has either raw-pointer type. It never dereferences the raw
pointer. Formatting exposes its address through `ptr->int`, so the macro call
must appear inside `(unsafe ...)`; macro expansion deliberately preserves that
operation at the call site instead of granting its own unsafe context. Checked
references (including mutable references), boxes, slices, strings, integers,
functions, and nominal values are rejected with a pointer-selector diagnostic.
Plain `p` uses minimal lowercase hexadecimal with an unconditional `0x` prefix,
including `0x0` for null. On the 64-bit targets, `#p` with omitted width uses 16
zero-padded address digits after the prefix. An explicit width replaces that
default, includes the prefix and any requested sign, and may grow the output;
content itself is never truncated. Alternate pointer formatting uses
prefix-aware zero padding and therefore overrides alignment and fill, matching
Rust 1.98. Ordinary pointer width, alignment, fill, `+`, `0`, and ignored
precision otherwise use the common numeric option path.

Pointer text discloses process address-layout information and must not be sent
to an untrusted observer without considering that leak. It is a diagnostic
snapshot only: it is not stable across runs, builds, hosts, allocations, or
movement; it does not prove identity, uniqueness, liveness, ownership, or
persistence; and it carries no recoverable provenance. Programs must not parse
it and use `int->ptr` as a round-trip or validity mechanism.

The default Display placeholder types are `String`, `i8`, `i16`, `i32`, `i64`,
`u8`, `u16`, `u32`, `u64`, `bool`, `char`, `f64`, and `f32`; raw pointers are
available through `p` and primitive Debug as described above. Signed integers render
their decimal magnitude with a leading minus when negative; unsigned conversion
preserves the complete `u64` range. The four integral radix selectors use one
unsigned conversion path after same-width signed-to-unsigned conversion. Float
Display uses the source IEEE-754 precision. With omitted format precision it
emits the shortest round-tripping decimal without `e`/`E` notation; with
resolved precision it emits the exact fixed-decimal spelling described above.
Both paths preserve signed zero, render infinities as `inf`/`-inf`, and
canonicalize all NaNs to `NaN` without a sign. A selector `e` or `E` switches
only the selected integer or float placeholder to
the normalized exponent spelling described above and never changes default
Display. A struct or enum instead delegates to a function in the type's
canonical owner module. The owner may define either:

- `to-string : (& T) -> String`, normally for the module's primary type; or
- `to-string-<NominalName> : (& T) -> String`, for another nominal type owned
  by the same module.

For allocation-free default Display, the same owner may additionally define
exactly one direct hook:

- `format-write : (& T, &mut stdlib.format.Formatter) -> unit`; or
- `format-write-<NominalName> : (& T, &mut stdlib.format.Formatter) -> unit`.

Every String, retained-Arguments, writer, stdout, and stderr target uses the
direct hook for a default-options placeholder. The hook writes with
`formatter-write-string!` or `formatter-write-raw!`; those operations preserve
the first destination failure and skip later writes. A placeholder with width,
precision, fill, alignment, sign, alternate, zero, or a selector instead uses
the canonical `to-string` hook so the common option engine can inspect and
transform the complete rendered value. This fallback rule is destination-
independent.

Each hook signature must be exact. The `to-string` family takes one shared
borrow and returns an owned `String`; the direct family takes the same shared
borrow plus one mutable `Formatter` and returns `unit`. Formatting a place does
not move it; formatting an
rvalue evaluates the expression once and borrows a generated temporary. A hook
may recursively call `format` for nested values. Hook lookup uses the canonical
owner identity rather than the caller's imports or aliases, so unrelated
modules may use the same nominal name and import order cannot select a hook.
The `to-string` family retains its required-protocol diagnostics: if neither
spelling exists, an existing spelling has the wrong signature, or both
spellings match the same nominal type, expansion fails with a diagnostic naming
the owner and expected contract. The direct family is optional: no spelling
selects the `to-string` fallback, exactly one spelling emits an ordinary typed
call whose argument and result checks enforce the contract, and both spellings
fail as ambiguous. Programs must retain exactly one applicable spelling in
each family they implement.

`format.write! writer template ...` and `format.writeln!` accept a mutable
nominal writer place; `format.writeln! writer` without a template writes one
LF and reports a failing writer exactly as the template-bearing form does. The writer's canonical owner module defines exactly one
of `format-write-raw` or `format-write-raw-<NominalName>` with signature
`(i64, String) -> i64`. Stateful writers additionally define the corresponding
`format-writer-cell` or `format-writer-cell-<NominalName>` helper with signature
`T -> (Array T 1)` and `format-write-capability` or
`format-write-capability-<NominalName>` with signature
`(i64, String) -> i64`. The fixed cell gives the synchronous callback stable
caller-owned storage. Its raw adapter is an `unsafe` declaration whose first
argument is the cell address; it cannot be called by safe code or converted to
an ordinary function value. The formatter registers that address under the
writer's canonical `module/NominalName` key and passes only the resulting
generation-checked scalar token to the ordinary first-class capability
adapter. That adapter must acquire an exact-key lease, call the raw adapter
inside `unsafe`, and release the lease; `format-writer-key T` derives the same
canonical key without hard-coding a source path. Forged, stale, wrong-writer, and
reentrant or concurrent tokens return a deterministic nonzero status without
raw memory access. Unregistration closes a leased entry against new
acquisitions and waits for the in-flight callback before the caller-owned cell
can leave scope; registry acquisition and state transitions are serialized
across threads. Registration and callback validation allocate no storage.

A writer whose existing scalar capability is sufficient may instead define
an `unsafe` `format-writer-register` or `format-writer-register-<NominalName>`
hook with signature `(& T) -> i64`. The formatter borrows the writer, calls the
hook inside `unsafe`, passes the returned value to the callback as its context,
and passes it to `format-writer-unregister` before the call returns, so the hook
must return the token that its own `format-writer-register` call produced under
the writer's canonical key. Its callback must acquire that token by key before
performing a resource operation, and no cell capability adapter is required. The callback's
`String` is a bounded byte value, so an ordinary first-class adapter never
carries an unbounded pointer/count contract. Status zero means success and a
nonzero value is a destination failure.
`FormatResult` is `FormatOk` or `FormatErr status`; the formatter retains the
first failure and skips every later plan piece and newline. `FormatResult` is
`(:must-use)`: a caller that relies on the retained status binds the result to
an underscore-prefixed name. `ByteBuf`, `TextBuf`,
and `FileHandle` provide canonical adapters; `ByteBuf` and `TextBuf` use cells,
while a borrowed `FileHandle` registers its token with the formatter writer
registry for one `format.write!` call and is unregistered before it returns. Internal
retained-Arguments String sinks use the same checked cell capability protocol.
Debug entry points take an exclusive Formatter reference, and child dispatch
evaluates it once before testing status or depth. A retained Arguments tuple
pairs a renderer with its exact anchor tuple type. Replay passes a shared
borrow of that tuple and returns the updated Formatter state to the caller's
exclusive reference. The raw formatter-cell and scalar renderer helpers are
unsafe, as are the raw range helpers behind Debug quoting and padding
(`format-debug-*`, `format-write-fill!`, `format-copy-rendered-range!`).
Stdout and stderr
use the same bounded callback contract without a writer cell. Direct sinks and
retained Arguments construction do not allocate the final combined String,
although Arguments aggregate storage, scalar conversion, option rendering,
TextBuf's
retained chunk copies, and fallback nominal `to-string` hooks may allocate. A
direct owner `format-write` hook need not allocate.

**Byte buffers.** `ByteBuf` and `bytes` are specified in section 3.11 as
stdlib/language surface, not implicit compiler builtins. There is no
implicit conversion from text, arrays, or raw pointers to byte buffers;
binary APIs use explicit borrow/copy helpers.

**Private dynamic buffers.** `__tl_dyn-array`,
`__tl_make-array`, `__tl_array-push!`, and `__tl_array-data` are a private
compiler/runtime surface, not a public growable-collection API. The former bare
`(Array T)`, `make-array`, `array-push!`, and `array-data` aliases are rejected.
Public growable collections route through `stdlib.vector`, take `&` / `&mut`
receivers where possible, and mutate storage in place. Public fixed arrays use
the import-free `(make-array T N)`, `length` / `array-length`, `array-ref`, and
`(set! (array-ref items index) value)` core forms. The private forms keep their
runtime contracts:

- `(__tl_make-array T n)` evaluates the length once and checks it before
  allocating. A negative length or an overflow in `n * sizeof(T)` traps
  through `tl_oob_abort`. A zero length yields a valid empty buffer with
  zero payload bytes. A literal zero length uses the all-zero descriptor
  directly. For a positive length the buffer contains `n` elements of ZII
  type `T` in bulk-zeroed storage.
- `(__tl_make-array value ...)` is the explicit-value form. It evaluates
  each operand once in source order and stores one element per operand using
  the ordinary array literal ownership rules. The two-operand form selects
  typed zeroed allocation when its first operand parses as a type. An empty
  literal `(__tl_make-array)` uses its expected buffer type and allocates
  no element storage.
- `__tl_array-data` returns a raw
  `(MutPtr T)` to element storage, require an enclosing `(unsafe ...)`
  expression, and exist only for runtime, FFI, and internal code
  that must pass raw storage pointers. It operates on private buffer owner
  storage and does not accept a borrowed
  Slice receiver or extract a Slice's pointer/length pair.
- `__tl_array-take!` is the private three-operand compatibility primitive used
  by generated vector internals: `(__tl_array-take! items live index)` returns
  `(Tuple bool T)` and updates the separate dynamic-array liveness bitmap. The
  cleanup-owning consuming-vector specialization keeps both operands behind an
  opaque raw iterator-state pointer, so safe source cannot call `array-ref` on
  a false-liveness `T` slot or forge the bitmap/cursor used by later steps.

### 6.2 Runtime functions (emitted by the backend)

Linked Windows executables embed the linker's default application manifest
(RT_MANIFEST 1, `asInvoker`), which selects the UTF-8 active code page; the
generated assembly carries no resources. Paths, arguments, environment names/values, and child command lines
use UTF-8 strings through the existing narrow `A` APIs; no separate OS-string
representation or implicit wide-string conversion is introduced.

The compiler emits helper routines into the generated assembly when needed.
They are not implemented by a separate C runtime.

Stdlib APIs that are thin wrappers over platform facilities are not backend
runtime helpers: `stdlib.io`, `stdlib.env`, `stdlib.fs`, and `stdlib.cpu`
bind platform symbols directly with `extern` and select target-specific
implementations with `cfg`, and `stdlib.msvc` owns Windows MSVC/link.exe and
SDK discovery through stdlib environment, filesystem, and process helpers.
Low-level language forms expose entry `argc`/`argv`/`envp`, raw string/array
storage, and CPU instructions where ordinary FFI cannot. The backend-owned
core runtime subset is limited to helpers that cannot be expressed as
allocation-free, import-free TypeLisp with equivalent codegen:

| Symbol(s) | Disposition |
|-----------|-------------|
| `tl_alloc`, `tl_alloc_aligned`, `tl_region_mark`, `tl_region_reset`, `tl_arena_make`, `tl_arena_make_atomic`, `tl_arena_current`, `tl_arena_set`, `tl_arena_destroy`, `tl_arena_poison_enable`, `tl_thread_init`, `tl_thread_entry_ptr` | Core allocator/arena/TLS substrate. `tl_alloc_aligned` is a compiler-private explicit-alignment entry, not a public allocator. Current-arena TLS reads/writes can be expressed from TypeLisp with the `tls-current-arena` intrinsics below; page ownership, region reset, arena creation/destruction, thread entry, and public raw helper compatibility remain backend-owned. |
| `tl_memcpy`, `tl_memchr`, `tl_tlci_call_image_entry` | Core primitives: `tl_memcpy` is the overlap-safe bulk-copy primitive used by source code and lowering; `tl_memchr` is the allocation-free borrowed byte search; `tl_tlci_call_image_entry` is the raw C-ABI bridge used by the tlci loader to call a mapped `tlci_image_entry` address with the host callback table and writable image registration record. |
| `__chkstk` | Windows/MSVC ABI helper required for large stack frames. |
| `tl_setup_argv`, `_tl_start` | Windows freestanding entry bootstrap: build argv from `GetCommandLineA`, clear the current-arena TEB slot, reserve a 1 GiB fiber stack with a 64 KiB initial commit and exception-stack guarantee, switch once to its `main` callback, and exit through `ExitProcess`. Fiber conversion/reservation failure and `STATUS_STACK_OVERFLOW` report without allocation and exit 134. |
| `tl_profile_alloc_total`, `tl_profile_alloc_live`, `tl_profile_alloc_peak`, `tl_profile_alloc_reset_peak` | Stdlib profile accessors backed by counters maintained inside the allocator core. |
| `tl_substring`, `tl_str_view`, `tl_string_concat`, `tl_string_concat3`, `tl_string_concat4`, `tl_string_concat5`, `tl_int_to_string` | Runtime-plan compatibility names; implementations are TypeLisp exports. `tl_int_to_string` is safe. The raw-pointer substring/concat entries and the unchecked borrowed-view ABI carrier are unsafe callables; compiler-generated and safe stdlib call paths establish their range, overflow, initialization, lifetime, and fresh-destination obligations. |
| `tl_mem_fill8`, `tl_mem_copy_fwd`, `tl_array_zero` | Unsafe raw-memory compatibility names. Positive fills require aligned live writable qword storage; copy requires complete live initialized source and writable destination byte ranges and deliberately preserves forward-copy overlap behavior. Fill/copy non-positive counts access no memory. `tl_array_zero` requires a non-negative byte count and is only for fresh allocator backing storage because its virgin-arena path may skip physical writes; it is not a general clearing primitive. |
| `tl_atomic_i64_load_ptr`, `tl_atomic_i64_store_ptr`, `tl_atomic_i64_add_ptr`, `tl_atomic_i64_fetch_add_ptr`, `tl_atomic_i64_cas_ptr`, `tl_atomic_i32_load_ptr`, `tl_atomic_i32_store_ptr`, `tl_atomic_i32_add_ptr`, `tl_atomic_i32_fetch_add_ptr`, `tl_atomic_i32_cas_ptr` | Unsafe compatibility names; implementations are TypeLisp exports over the atomic memory-operation intrinsics. Callers must prove live, correctly aligned and initialized storage of the named width, a sufficient lifetime, and permitted concurrent access. The safe owning atomic-buffer API establishes those obligations internally. |
| `tl_oob_abort`, `tl_div_abort`, `tl_shift_abort`, general panic/OOM aborts, file/IO/process/fs helpers, env lookup, random seed, profile time, and CPU feature helpers | Not backend-owned; these are TypeLisp runtime-prelude exports, stdlib implementations, or direct platform bindings. Source-located abort entries that accept a compiler-emitted descriptor pointer are unsafe callables: the backend supplies a live aligned four-word descriptor and initialized path range. |

Allocator/arena page acquisition and release are backend-owned core runtime:
Linux emits `mmap`/`munmap` in `tl_alloc`, `tl_arena_make`,
`tl_arena_make_atomic`, `tl_arena_destroy`, and `tl_region_reset(0)` (plus
the `tl_arena_make` fatal-exit syscall); Windows emits kernel32
`VirtualAlloc`/`VirtualFree` for the same page paths. Nonzero
`tl_region_reset(mark)` restores the bump cursor and retires overflow chunks
on the arena root, so stale scratch pointers cannot observe later unrelated
allocations at reused virtual addresses; retained chunks are released by
full reset or arena destroy. `tl_region_mark`, `tl_arena_current`,
`tl_arena_set`, `tl_arena_poison_enable`, and the thread entry helpers only
read or update backend runtime state. Current-arena state is thread-local:
Linux uses local-exec TLS, with the FS base installed by the freestanding
entry before global initializers run; Windows x64 uses the TEB
arbitrary-user slot (`GS:0x28`). Under the Linux shared-object code model
(`docs/compiler-architecture.md`, #8257), the same accesses are initial-exec:
each loads the variable's GOT offset and the DSO carries `DF_STATIC_TLS`.
There is no entry, and `tl_shared_object_init` runs the global initializers.
Raw thread spawn initializes a fresh current-arena slot before user code
runs, so a worker's first allocation creates an independent default arena
chain. Once a chain exists, the slot contains its stable root; allocator and
mark/reset internals reach the changing physical head through the root's
`root.current` field. Before that, and after a full reset, the slot holds a
static null-arena sentinel rather than zero: its flag word marks it shared, so
inline allocation fast paths take the runtime slow path without a separate
null test, and runtime helpers recognize it by a dedicated null flag.
`tl_arena_current` and `(tls-current-arena)` still report it as zero, and
`tl_arena_set` and `(tls-current-arena-set!)` store it for zero. The Linux slot
is initialized to the sentinel in its TLS image, and the freestanding entry,
raw thread spawn and the Windows entries store it explicitly.

The compiler provides two allocation-free current-arena TLS intrinsics for
runtime-prelude code: `(tls-current-arena)` returns the stable root handle for
the current arena, or zero before the first allocation, as `i64`;
`(tls-current-arena-set! arena)` is a raw direct TLS store that requires an
`unsafe` context and a zero or stable-root value. It does not perform the
physical-segment canonicalization provided by `tl_arena_set`. Both lower
directly to the platform TLS access used by the backend helpers
(`%fs:tl_current_arena@tpoff` on Linux, through `@gottpoff` under the
shared-object code model, and `GS:0x28` on Windows), emit no calls,
and require no imports, so they are valid in `stdlib.runtime` before ordinary
allocation is available. They name only the current-arena slot; arbitrary TLS
slots are out of scope pending a separate
source-level design.

`tl_arena_make` creates an ordinary first-class arena with a single-threaded
bump cursor. `tl_arena_make_atomic` creates a handle with the same
source-level ABI but marks the arena header as an atomic owner so `tl_alloc`
uses the concurrent allocation path when that arena is current. Neither
helper installs the new arena; callers select an allocation target through
`tl_arena_set` or the source wrappers in section 7.3.

For an atomic current arena, the allocation fast path reserves space from
the current chunk with one atomic bump. On chunk exhaustion the slow path is
serialized: one thread links or acquires the next chunk and publishes it as
the arena's current chunk while contending threads retry against the
published state. Ordinary arenas keep the non-atomic bump fast path. The
retained-chunk reset behavior above is a correctness requirement for the
atomic slow path: a reset must not make overflow chunks reusable while stale
arena-owned values can still exist.

The compiler-private `tl_alloc_aligned(size, alignment)` entry uses the target
integer calling convention (System V `%rdi`/`%rsi`, Win64 `%rcx`/`%rdx`) and
returns the pointer in `%rax`. `alignment` must be a power of two from 1 through
4096. The payload is rounded to the allocator's eight-byte quantum; a zero-size
request consumes one such quantum and therefore returns storage distinct from
the next successful allocation. Invalid alignment and every size, alignment,
cursor, end, mapping-length, or commit-length overflow take the fatal allocation
path. The ordinary path aligns the current cursor before recording the exact
payload end. The atomic path claims alignment padding and payload in one CAS.
New mappings include the arena header plus worst-case padding and payload.

Allocation profiling charges an aligned request once: `alloc-total` increases
by the rounded payload, while `alloc-live` and `alloc-peak` include the physical
cursor claim (alignment padding plus payload). Reserved or committed mapping
capacity is not included in these counters. Ordinary `tl_alloc` and its fixed
helpers retain their existing eight-byte alignment and profiling semantics.

Atomic allocation serializes allocation only. It does not protect array
writes, struct/enum mutation, raw pointer access, or user data from data
races; those remain governed by the borrow, mutation, unsafe, and
thread-safety rules.

### 6.3 Builtin operator aliases

Each alias expands to its base name and resolves wherever that name is bound
(core builtin or imported stdlib definition):

| Alias | Expands to |
|-------|------------|
| `string=?` | `string-eq` |
| `string-slice` | `substring` |
| `char-at` | `string-ref` |

### 6.4 Stdlib file I/O handles

This section specifies the v1 source-level file-handle API for `stdlib.io`.
The handle API reuses the existing `IoError` model in `stdlib.io` (§9
catalogs the variants); it does not introduce a new error vocabulary.

**Handle type.** A file handle is a sealed, move-only `FileHandle` capability:
programs obtain it only from `file-open`, lend it as `(& FileHandle)` to
read/write/flush helpers, and give it up to `file-close`. Its single private
field is a token that packs a stdlib-managed table slot with the exact
generation that slot issued for this open; the table stores the host
descriptor, open mode, and open/closed state, none of which is public.
Outside `stdlib.io` no code, safe or unsafe, can construct a `FileHandle`,
read, write or reflect its token, zero-initialize one, or copy it: a copy is
a move (section 4.7.2), so a moved or closed handle cannot be named again.
`FileHandle` is a cleanup owner, so a struct or enum field that holds one
must be `(:owned)` and its type must declare a `:cleanup`. A reused slot
issues a new generation, and an operation whose token generation no longer
matches the slot returns `IoUnsupported` without touching a host
descriptor. A slot whose generation reaches 2^53-1 is retired rather than
reused.

**Open modes.** `file-open` takes a path and an `OpenMode`:

| Mode | Meaning |
|------|---------|
| `OpenRead` | Open an existing file for reading. A missing file yields `IoNotFound`. |
| `OpenWriteTruncate` | Open for writing, creating the file when missing and truncating it to zero length otherwise. |
| `OpenWriteAppend` | Open for writing at end-of-file, creating the file when missing and never truncating existing contents. |
| `OpenWriteCreateNew` | Exclusively create a file for writing. Opening an existing path fails. |

A combined read/write mode is explicitly deferred past v1.

**Open / close.**

| Helper | Signature | Behavior |
|--------|-----------|----------|
| `file-open` | `String OpenMode → ResultIoFile` | `OkIoFile FileHandle` on success; `ErrIoFile IoError` for empty paths (`IoInvalidPath`), missing files in read mode (`IoNotFound`), permission failures (`IoPermissionDenied`), and other host status codes mapped through `error-from-status`. |
| `file-close` | `FileHandle → ResultIoUnit` | Consumes the handle, attempts host close once and releases the slot even on failure. Returns `OkIoUnit` on success or the mapped host error on failure. A handle whose file is no longer open returns `ErrIoUnit (IoUnsupported ...)`. |

`ResultIoFile` is a monomorphic result enum mirroring the existing pattern:
`(OkIoFile FileHandle)` / `(ErrIoFile IoError)`.

**Close / lifetime semantics.** Every `FileHandle` must be discharged on
every path, as for any cleanup owner: pass it to `file-close`, move it into
a cleanup-owning aggregate, bind it in `(with ...)` (section 5.19), or
return it. `file-close` is the only way to observe a host close failure.
The handle's own cleanup, run by a `with` binding or an owning aggregate,
closes a still-open file once and ignores the host result; after
`file-close` it does nothing.

**Streaming reads.** `file-read-chunk` reads up to a requested byte count
from a read-mode handle:

| Helper | Signature | Behavior |
|--------|-----------|----------|
| `file-read-chunk` | `(& FileHandle) i64 → ResultIoRead` | Read up to `count` bytes; `OkIoRead FileRead` carries the bytes read plus a sticky EOF flag. |

`FileRead` mirrors the shape of `StdinRead`: an active-arena `ByteBuf`
payload plus a sticky `eof` flag:

```
(defstruct FileRead
  (bytes ByteBuf)
  (eof bool))
```

- A read returns up to `count` bytes. A chunk shorter than `count` does not
  by itself indicate EOF — a short read may be a partial read. EOF is
  reported only through the `eof` flag, which becomes true once the host
  read reaches end-of-file.
- A zero-length read (`count` = 0) performs no host read and returns an
  empty `ByteBuf` with the current EOF state, deterministically. A read at EOF
  returns an empty `ByteBuf` with `eof` = true.
- A negative `count` returns `ErrIoRead (IoInvalidPath ...)` (an argument
  error) without performing a host read.
- Reading a write-only (`OpenWriteTruncate` / `OpenWriteAppend`) handle, or
  one whose file is no longer open, returns `ErrIoRead (IoUnsupported ...)`.
- Interrupted host reads map through `error-from-status` to `IoInterrupted`;
  other host failures map to their `IoError` variant or `IoSystemCode`.

`ResultIoRead` is a monomorphic result enum: `(OkIoRead FileRead)` /
`(ErrIoRead IoError)`.

**Text vs. binary.** `FileRead`, `StdinRead`, whole-file reads, and recoverable
read results carry `ByteBuf`. Non-consuming whole-file, stream, and handle
writes take `(& r bytes)`. Text consumers cross this boundary explicitly with
`byte_buf.to-string`; text producers borrow their bytes with
`byte_buf.str-as-bytes`. Embedded NULs and bytes that are not valid UTF-8
therefore remain ordinary payload bytes.

**Streaming writes / append.** Streaming writes reuse `ResultIoUnit`:

| Helper | Signature | Behavior |
|--------|-----------|----------|
| `file-write` | `(& FileHandle) (& r bytes) → ResultIoUnit` | Write the complete borrowed byte payload to a write-mode handle. |
| `file-flush` | `(& FileHandle) → ResultIoUnit` | Call `fsync` on Linux or `FlushFileBuffers` on Windows for a write-mode handle. |

- `file-write` on an empty byte view succeeds without issuing a host write.
- The runtime retries host short writes until all bytes are accepted. A host
  error maps through `error-from-status`; a zero-byte host write before all
  bytes are written maps to `IoSystemCode 5` / the common I/O error status.
- Writing to or flushing an `OpenRead` handle, or one whose file is no
  longer open, returns `ErrIoUnit (IoUnsupported ...)`. Host flush failures map
  through `error-from-status`.
- `OpenWriteTruncate` starts from an empty file and writes advance the
  handle's file offset. `OpenWriteAppend` defines append semantics:
  create-if-missing, never truncate, and — where the host supports an append
  open mode (Linux `O_APPEND` or Windows `FILE_APPEND_DATA`) — each write lands
  at the current end of file. The whole-file `try-append-file` helper uses the
  recoverable `append-file-status` runtime primitive instead of
  read-modify-write.

**Platform policy.** Linux and Windows support streaming reads and writes,
including append and exclusive creation. Windows captures the failed host
operation's `GetLastError` before cleanup. Common errors use the stdlib
status mapping, and synchronous reads still treat a broken pipe as EOF.

### 6.5 Task threading and structural thread safety

This section specifies the safe task-threading model for the stdlib surface.
`stdlib.thread` also retains a raw unsafe substrate — `thread.spawn` over a
`(-> i64 i64)` entry with one `i64` context and `thread.join` returning
`i64` — whose callers, if they smuggle addresses through those integers, are
responsible for their own synchronization in unsafe code. The safe surface
is closure-based and checker-visible; it adds no `Send`/`Sync` traits or
source-level trait system.

The core rule is structural: a value may cross a task-thread boundary only
when its type shape is accepted by the transfer/share classifier and every
reachable owned allocation is owned by an arena whose lifetime spans all
participating threads. Arena lifetime proves only that storage remains live
— not mutation race freedom, uniqueness, initialization, pointer provenance,
or foreign ABI invariants.

Task threading is distinct from SPMD `foreach` (section 5.15), a single-task
data-parallel lowering whose race freedom is checked by the SPMD
uniform/varying and reduction rules. The APIs below create independently
scheduled tasks/threads with their own default arenas and explicit ownership
crossing points.

#### Arena-owner crossing rules

The structural classifier consults both the source type and the owner of
every reachable heap allocation:

| Owner class | Safe cross-thread role |
|-------------|------------------------|
| Static data and program-lifetime owner | May be transferred or shared when the type classifier accepts the value, including read-only string literal storage and values allocated in a program-lifetime allocation home. |
| Per-thread default arena | Does not cross thread boundaries. A worker may use its own default-arena values freely but may not return, send, or share them with another thread unless an accepted API first clones or moves them into a spanning owner. |
| Lexical `with-arena` scoped region | Does not cross task-thread boundaries in v1: its reset is tied to the creating lexical scope, and the region checker proves same-thread escape safety only. Safe spawn/channel/mutex APIs reject scoped-region values; a future scoped-task API may add a join-before-reset proof. |
| Ordinary first-class arena from `arena.make` | Not a spanning owner: it proves neither cross-thread lifetime nor concurrent allocation safety. Safe code may use it for single-thread scratch workflows such as `with-escape`. |
| Atomic first-class arena from `arena.make-atomic` | May be a spanning owner when the handle outlives every thread that can hold its values; multiple threads may allocate into it under the section 7.3 allocation-target rules. Reset or destroy still requires proof that all users have joined or otherwise released the values. |
| Raw pointers, raw integer addresses, and foreign handles | Establish no ownership or lifetime. A value does not become transferable/shareable by carrying an address in `i64`, `Ptr`, `MutPtr`, or an opaque host handle; crossing requires an explicitly unsafe API or a safe wrapper with its own synchronization contract. |

The process-lifetime implementation detail of the allocator is not a
permission to transfer thread-default allocations. In the v1 source model
every thread has its own default arena, and only program/static or atomic
spanning owners are accepted for general cross-thread aggregate storage.

#### Structural transferability

Transferability is one-way ownership movement from one thread to another.
After a safe send, spawn capture, or return transfer, the source thread may
not use the moved value except through the ordinary post-move rules.
Copyable scalar values may be copied instead of moved.

A value is transferable when all of the following hold:

- Its source type is structurally transferable.
- Every reachable owned allocation has a spanning owner from the table
  above.
- The operation can prove exclusive ownership of mutable reachable storage,
  or the reachable storage is immutable.
- No reachable value is a guard, reference, raw-pointer ownership claim, or
  other non-transferable synchronization token.

The baseline structural rules are:

- `unit`, `bool`, numeric scalars, `char`, and function symbols with no
  captured state are transferable by copy.
- Tuples, fixed arrays, structs, and enum values are transferable when every
  field, element, or payload is transferable and any reachable allocation
  owner spans the participating threads.
- `String` is transferable when its bytes are static/program-owned or owned
  by a spanning atomic arena; it is immutable, so transfer creates no
  mutation race.
- Compatibility dynamic arrays and `(Box T)` values are transferable only by
  exclusive move, only when their element/referent type is transferable, and
  only when their backing storage owner spans the participating threads.
- Closure values are transferable only when their environment record and
  every captured value are transferable. Captured references, scoped-region
  handles, ordinary-arena values, raw-pointer-derived ownership claims,
  mutable aliases, and guard values are rejected with targeted diagnostics.
- Raw pointers, mutable raw pointers, integer addresses, and foreign handles
  are not transferable in safe code unless a specific safe wrapper gives
  them a synchronization and lifetime contract.

#### Structural shareability

Shareability permits more than one thread to hold access to the same value
at the same time. A value is shareable only when all reachable storage has a
spanning owner and the source type exposes no unsynchronized safe mutation
path, or when all mutation is mediated by an accepted synchronization
primitive.

Immutable data in a spanning owner is shareable: copyable scalars, immutable
strings, and aggregates that recursively contain only shareable immutable
fields. Mutable data is not made shareable by living in an atomic arena:
atomic arena allocation protects allocator metadata only, not array
elements, struct fields, enum payloads, raw pointer targets, or foreign
resources.

Ordinary `(& r T)` and `(&mut r T)` reference values do not cross threads in
v1, even when their referent is program-owned: the lifetime syntax cannot
quantify a reference over a worker's dynamic lifetime, and mutable
references require single-thread exclusive access. Cross-thread read sharing
is expressed by copying or moving an owned immutable handle, not by sending
a borrowed reference. Cross-thread mutation is expressed through mutex
guards, channels, explicit safe atomics, or unsafe code.

#### Safe spawn and typed join

The accepted safe spawn shape is closure based:

- `thread.spawn` accepts a closure whose captured environment is
  structurally transferable; the closure itself is moved into the worker.
  The checker rejects captured stack references, borrowed `str` views,
  `(& r T)` / `(&mut r T)` values, scoped-region values, ordinary
  first-class arena values, raw pointer-derived ownership claims, mutable
  aliases still live in the parent, and lock/channel guard values.
- A captured arena must be an atomic owner the spawning function itself binds
  with `arena.make-atomic` (a branded `(arena.Arena fresh)`, or the
  bare-annotated local). Any other `arena.Arena` handle is rejected, also
  inside a struct, enum, tuple, array or `Box`: one a helper, parameter,
  field, payload or `arena.current` provides may be an ordinary arena. A
  lifetime of an enclosing signature is no such proof, even when a local
  atomic owner has its name.
- A task cannot end an arena it captures: `arena.phase` and
  `arena.destroy-safe!` on a captured owner are rejected, and a phase token
  cannot be captured.
- A worker starts with its own per-thread default arena. It may allocate
  temporary data there, but aggregate results that leave the worker through
  join must already live in a spanning owner or be explicitly cloned/moved
  into one by an accepted API.
- `thread.join` consumes the thread handle, waits for completion, and
  returns a result typed by the closure return type. Double join and
  use-after-join are ordinary use-after-move errors.
- `thread.wait-for` borrows rather than consumes the handle and observes
  completion for a nonnegative bounded millisecond duration. Its result
  distinguishes ready, timed out, and wait failure; zero is a nonblocking
  poll. Every result leaves the handle available for another wait and for
  exactly one later join. Readiness alone does not establish the joined
  lifetime/cleanup proof below.
- Typed task handles (the generated `(thread.handle T)` `Handle`,
  `ThreadString`, `ThreadI64Vec`, and `ThreadBoxI64`) are move-only values
  that carry only a plain registry token for their task. The native handle,
  completion cell, and result cell live only in the task's row of the shared
  concurrency registry. Because safe code can copy or invent a token, every
  wait and join validates it by table lookup (slot, generation, family, and
  task kind) under the registry lock before any native state is used; a
  forged, stale, other-kind, or already-joined token fails with
  `thread: invalid task handle`. A wait leases the row while it observes
  completion. Join leases the row while it waits, then marks it closing so no
  new lease starts, and detaches it once the earlier leases have drained, so
  exactly one join of a task succeeds, no wait observes released state, and
  waits on a copy cannot starve the join.
- Spawn reserves the task's registry row before the native thread starts and
  publishes it only after the thread and result cell exist. When all 1024
  registry resource rows are in use, spawn fails with
  `thread: task registry full` before any task code runs. Dropping a typed
  handle without joining detaches its task: the worker runs to completion,
  and its native state, result cell, and registry row stay reserved for the
  life of the process.
- Joining a worker is also the proof that the worker no longer allocates
  into, mutates through, or holds values from any atomic arena whose
  lifetime depended on that worker. Resetting or destroying such an arena
  before all users have joined remains unsafe or rejected.

Typed join does not launder ownership: returning a `String`, private dynamic
buffer, `Box`, tuple, struct, or enum from a worker is accepted only
when its reachable storage is already in a spanning owner or when the join
API performs an explicit, specified clone/move into a caller-selected
spanning owner. Returning a value allocated in the worker's default arena is
rejected.

`thread.spawn-i64-vec` and `thread.join-i64-vec` provide the concrete owned
growable-integer result path. The spawn task returns a generated
`(vector i64)` value. Before publishing the result, the runtime copies its
live prefix exactly once into a fresh spanning atomic arena; this explicit
copy prevents a task from laundering backing storage owned by a non-spanning
owner. Private runtime cells may use compiler-private dynamic-array storage,
but the public API does not expose `(Array i64)`.

#### Mutexes and guards

Import `(sync.mutex T)` for a concrete payload type. The safe mutex
surface protects shared mutable state through a lexical guard.

- A mutex shared across threads must itself be owned by a spanning owner.
- Locking a mutex yields a guard tied to both the mutex and the lexical
  cleanup scope, normally through
  `(with ([g (mutex.lock (& m)) mutex.unlock]) ...)`.
- The guard grants the only safe mutable access path to the protected value
  for the guard scope. Ordinary mutable-reference exclusivity rules apply
  while the guard is live.
- Guard values are move-only and non-transferable: they cannot be returned,
  stored in longer-lived aggregates, captured by spawned closures, sent
  through channels, or held past the cleanup scope.
- Unlocking releases the guard's exclusive access. It does not change the
  arena owner of the protected value and does not make non-spanning data
  transferable.
- Mutex handles are opaque, move-only resource authorities. `share` issues
  another handle for the same mutex. Dropping a handle revokes that handle's
  authority. Every operation validates the handle before touching the
  protected storage or semaphore, so stale handles fail closed.
- A lock attempt holds a lease from before the wait until its guard is
  cleaned up, so `close` fails while any lock attempt or guard exists. A
  successful `close` revokes every handle of that mutex.
- An opaque guard is valid while it holds the registered grant for its mutex.
  Guard access checks the grant before reading or writing the value and
  aborts if it is invalid. Cleanup unlocks a valid guard exactly once.

#### Channels

Import `(sync.channel T)` for a concrete payload type. The channel owns
its bounded ring in runtime storage. Its opaque handle is move-only and
`share` issues an independent handle to the same ring. Operations borrow
the handle. Dropping it releases that authority. Explicit `close` requires
that no operations hold leases, discards queued values and revokes all
handles to the ring.

`channel.send` takes its message by value. On a precommit failure,
`SendErr` returns the original payload along with an error code. Both
`SendOk` and `SendCommittedPoisoned` transfer ownership to the ring.
`channel.recv` returns the consumed value in `RecvOk` or
`RecvCommittedPoisoned`. A message type is accepted only when it is structurally
transferable and its reachable storage either already has a spanning owner
or is cloned/moved into the channel's spanning storage by a specified API.
Sending references, guard values, raw-pointer ownership claims,
scoped-region values, or ordinary thread-default aggregate values is
rejected.

For payloads with arena-backed storage, the spanning owner stays live
through all queued and received uses. Unsafe snapshot transport also
requires the source authority to remain live through checked import.
The imported authority has its own lifetime and remains subject to
registry validation.

A safe store call (channel `send`, mutex `create`, `create-initial-or`,
`create-initial-ok?` or `replace!`) whose payload has backing storage needs an
owner proof for the value it receives (E0217 without one). A region tag is not
that proof: `(in-arena owner x)` tags `x` and leaves its storage where it was
allocated. The value is one of:

- a string literal;
- a value a checked store handed back: a `recv` result, the payload a `SendErr`
  returns, or the result of `replace!`;
- a fresh allocation in the arena of a local `arena.make-atomic` owner: inside
  `(in-arena owner ...)`, a call to a `stdlib.string` allocator (`append`, the
  `concat` family, `int->string`) or to a function whose body ends in such a
  call, a string literal, or another such function.

The value may pass through `let` and by-value `match` binders that are bound
once and never assigned, replaced or borrowed mutably. Aggregates, projections
and every other expression carry no proof. The proof is part of the checked
function body: a call in a module initializer, in a lambda body, or in a body
the ownership check does not cover is rejected. A publishing call other than
the private `create-initial-ok?` gives the atomic owner thread users, so
`arena.destroy-safe!` and `arena.rewind-safe!` reject on every later path. A
successful `close` does not release the owner.

#### Atomics

Safe atomic operations exist only where the language or stdlib explicitly
accepts an atomic type/helper with a specified width, alignment, ownership,
and memory-ordering contract. Outside those helpers, raw CPU atomics,
volatile raw pointer operations, and FFI atomic intrinsics remain
unsafe-only escape hatches.

The minimal v1 policy is conservative: safe atomics are synchronization
operations for the specific atomic location they operate on, not a blanket
permission to share surrounding non-atomic data. Atomic allocation in an
atomic arena is allocator synchronization only. Programs that need shared
mutable ordinary data must use mutex guards, channel ownership transfer, an
accepted atomic helper for that exact field, or `(unsafe ...)`.

`stdlib.atomic` is the first accepted safe atomic helper surface. It is
limited to one indexed private dynamic-buffer element of type `i32` or
`i64` and exposes only load, store, add, and fetch-add operations with
sequentially consistent ordering; it has no public relaxed/acquire/release
ordering parameter and does not protect unrelated non-atomic locations.

---

### 6.6 Target-independent socket contracts

`stdlib.net` defines move-only cleanup-owning `TcpStream`, `TcpListener` and
`UdpSocket`, checked IPv4/IPv6 socket endpoints, portable domain-tagged errors
and byte-only synchronous I/O. [The socket contract](docs/net.md) specifies the
selected Rust surface, explicit omissions, adapter obligations and complete
operation/result mutation rules. This layer performs no host networking calls.

Owners retain private state identity, generation and adapter identity. Every
operation checks the effective generation and private kind before dispatch;
closed/stale handles cannot reach a native socket. Explicit close poisons the
owner before exactly one close attempt and never retries an ambiguous close.
Scoped `with` cleanup is idempotent after explicit close. A successful duplicate
has a distinct cleanup obligation and shares the underlying socket's queues,
connection/shutdown state, options and pending error. Callers serialize protocol
ordering and shared UDP connect/option mutation across duplicates.

The checked capability boundary passes integer context/generation tokens and
owned `ByteBuf` values handed back in replies, never a pointer, descriptor or
borrowed view. Ordinary safe function values must validate every admitted
argument independently before host dispatch. Each adapter keeps native sockets
permanently nonblocking and implements bounded private readiness waits. No trait
system, automatic cleanup insertion or implicit text conversion is introduced.

Wait-capable operations take an optional nonnegative absolute monotonic-ms
deadline, a cancellation callback and finite work budget. Cancellation precedes
expiry, which precedes work exhaustion before the next host call. Committed
positive progress is returned even when a stop becomes observable afterward.
Wait slices reuse `local_ipc.wait-slice-ms` (100 ms), including without a caller
deadline. Try operations never wait or retry interruption. UDP's live connected
state metadata preflight is separately counted from its one transfer attempt.

All byte ranges/options/endpoints are validated before dispatch. TCP zero-size
read/peek/write completes without a host call; only a zero receive on a positive
view is EOF. Whole-buffer helpers dispatch only the remaining suffix, loop only
after positive counts, and retain completed count on every failure. UDP handles
one datagram per call, including empty datagrams; its maximum is 65507 bytes and
truncation is explicit host metadata. Partial sends are terminal structured
errors. Invalid receive metadata can leave a committed payload prefix, reported
with its count/truncation and no partially decoded peer. Construction and accept
publish complete ownership/metadata together or clean up the unpublished owner.

Native DNS resolution lives in separate modules. See
[resolving and connecting to a host](docs/net.md#resolving-and-connecting-to-a-host)
for address ordering, port application and sequential TCP connection attempts.
TLS, HTTP, async scheduling, public readiness polling, Unix-domain sockets,
named pipes and platform host-call implementations are separate modules.

## 7. Memory model

TypeLisp has no garbage collector, no implicit destructors, and no general
per-object `free`. Heap storage is organized around arenas: a per-thread
default arena that lives for the whole program, lexically scoped regions, and
first-class arena values whose invalidation requires checker-enforced safety
proofs. Reference types (`(& arena T)`, `(&mut arena T)`) and borrow
expressions (`(& place)`, `(& arena place)`) follow the borrowed `str`
contract in section 3.11 and the lifetime-owner model below.
Aggregate handles use the structural Copyable/MoveOnly classification in
section 4.7.2. A copyable aggregate may be used by value without moving its
source; a non-copyable aggregate transfers ownership. The `(with ...)` form
(§5.19) is explicit cleanup for non-memory resources, not a destructor or
heap reclamation mechanism. Raw pointers (section 7.4) are the explicit
low-level exception and carry no safety guarantees.

### 7.1 Stack

- Function parameters and local variables are allocated in RBP-relative stack
  slots.
- Stack grows downward. Frame size is computed at compile time.
- Stack is aligned to 16 bytes at every call site (System V ABI requirement).
- Freestanding Linux entries run user initialization and `main` on a private stack with 1 GiB (1,073,741,824 bytes) of usable capacity and an additional inaccessible 64 KiB (65,536-byte) lower guard. The guard remains reserved for the lifetime of the stack. Only bounded bootstrap work runs on the original process stack before the switch. Failure to reserve or protect the private stack writes a fixed allocation-free diagnostic and terminates the process with status 134 before user initialization.
- Runtime-created Linux task threads have 1 MiB (1,048,576 bytes) of usable stack capacity and an additional inaccessible 64 KiB lower guard. Stack protection is established before the worker runs user code. The stack reservation is independent of user heap arenas and remains live until the worker has terminated and its consuming join releases it.
- Freestanding Windows entries run `main` on a 1 GiB private stack. Windows keeps the PE stack for bounded entry bootstrap work and uses `CreateFiberEx` with a 64 KiB initial commit so the operating system owns guard-page growth for the reserved 1 GiB fiber stack. Windows conversion/reservation failure writes a fixed diagnostic to stderr and exits 134 before any user initializer or `main` code runs. The main fiber reserves an exception-stack guarantee; an entry-installed top-level filter reports `STATUS_STACK_OVERFLOW` to stderr and exits 134.

Linux native code probes a function-entry downward stack allocation larger than 32,768 bytes, and every other downward stack allocation larger than 4,096 bytes, at intervals no greater than 4,096 bytes, including the final partial interval, before accesses using that allocation. Thresholds apply to final physical stack decrements after layout, alignment and save planning. This covers executable and library functions, all saving entries and transient stack allocations. Every possible cumulative untouched descent, including entry allocation, staging, saved registers, alignment, return pushes and red-zone accesses, must remain strictly smaller than the protecting inaccessible lower boundary; separate subthreshold decrements may not accumulate without that bound.

The implementation's cumulative untouched descent is at most 40,960 bytes; its audited bound is 37,015 bytes (32,768 entry allocation + 4,096 transient staging + 128 red zone + 15 alignment + 8 return push). Runtime-owned Linux stacks retain their 65,536-byte lower guards.

Exhaustion that accesses a Linux stack guard is a fatal memory fault. With the default signal disposition it terminates the process through SIGSEGV, including when the fault originates in a worker. No TypeLisp stack-overflow diagnostic or exit status 134 is promised for this case. Process status helpers represent termination by signal as 128 plus its signal number; for SIGSEGV on Linux x86-64 this is 139, rather than a normal exit with status 139.

CRT entry, native library exports and code entered by another native host retain the caller's stack and signal policy. For the same safety guarantee the host must supply an inaccessible lower boundary of at least 40,960 bytes; probing does not create a guard for an unguarded host stack. Native code called through FFI must obey compatible stack-allocation discipline. Host or unsafe changes to protection or signal handling are responsible for preserving fatal handling of stack exhaustion.

The implementation limit for an emitted native function's final checked frame requirement is 1 GiB (1,073,741,824 bytes), including alignment, saved registers, emergency/SIMD storage, outgoing arguments and target-required shadow space. A larger requirement reports stack overflow on function entry and terminates the process with status 134 before body effects or reserving that frame. If inlining produces an oversized containing frame, failure occurs on the containing function's entry before its body effects. This implementation limit also applies to native library exports and does not assert that a foreign host stack is at most 1 GiB.

### 7.2 Heap

- `ByteBuf` backing stores, string bytes produced by allocating string
  operations, dynamic-buffer element storage, `box` payloads, and capturing
  closure environments are heap-allocated by the operation that creates them.
- Tuple, fixed-array, struct, and enum values are inline values. Constructing
  one reserves storage in the current stack frame, and returning one never
  allocates: a register-class result travels in the result registers, and a
  memory-class result is written into caller-owned storage through a hidden
  result pointer that the callee fully initializes before a normal return
  (section 11). A returned aggregate is moved or copied under the ordinary
  `Copyable`/`MoveOnly` rules; transport never clones it.
- Allocation goes through `tl_alloc`, a backend-emitted bump allocator.
  Compiler-generated over-aligned storage may explicitly select the private
  `tl_alloc_aligned` entry described in §6.2; no source-level allocator API is
  implied.
- A tuple, fixed-array, struct, or enum global is stored inline in its own
  static cell (section 7.5); neither its initialization nor a later read or
  assignment allocates. Replacing it copies the new value shallowly into that
  same cell, so a previously captured assignment receiver still names the
  binding's storage (section 5.10). The copy does not clone payloads or extend
  their lifetimes: source-level allocations and borrowed references still obey
  the ordinary ownership and escape checks.
- Fatal page-allocation failures terminate with status 134 without allocating
  while reporting the failure. On Windows, `VirtualAlloc` failures include the
  ordinary/atomic arena kind, reserve/initial-commit/growth-commit operation,
  unsigned-decimal attempted/reserved/committed byte counts, and the
  immediately captured numeric `GetLastError` value. Arithmetic overflow
  guards retain the generic allocation-failure diagnostic because no OS
  allocation was attempted.
- There is **no garbage collector** and no general `free`.
- Each thread has its own default arena. Default-arena allocations remain
  live until the program exits unless an explicit same-thread region reset
  discards them; thread exit does not reclaim that thread's default arena.

### 7.3 Reclamation

The per-thread default arena is program-lifetime: simple, deterministic, and
correct for one-shot programs. It covers every heap allocation kind within
the allocating thread — fresh string storage, dynamic-buffer element storage
and fat values, returned enum and struct storage, `ByteBuf` backing storage,
closures, and data structures built from those primitives.

Per-object `free` is deliberately absent: aggregate handles are
pointer-shaped runtime values and dynamic buffers are shared mutable storage,
so an unchecked `free` would make double-free and use-after-free errors
expressible. A tracing garbage collector is also absent: it would require
object metadata, root discovery or stack maps, a runtime scanning policy, and
coverage of every aggregate allocation shape, and it would sacrifice the
determinism that region reclamation provides.

Reclamation is therefore explicit region invalidation at program-chosen phase
boundaries. The standard workflows are:

- **Temporary scratch only:** use `(with-arena scratch ...)` for phase-local
  allocation and return only scalars or values allocated outside the scoped
  arena. This is the default safe choice.
- **Clone one result out:** allocate a reusable first-class scratch arena
  with `arena.make`, then wrap each transient build in
  `(with-escape scratch ...)`. The result is cloned into the enclosing active
  arena before the scratch arena is rewound.
- **One-shot clone-out:** use `(with-scratch body ...)` when a supported
  result should be cloned out of a fresh scratch arena that is destroyed
  after the clone.
- **Keep results in a first-class arena:** wrap the build in
  `(in-arena arena ...)`; the saved active arena is restored afterward and
  the returned owned value remains in the target arena.
- **Safe ordinary arena invalidation:** for a direct local `arena.make`
  owner, record a phase token with `arena.phase`, allocate phase-local values
  through `(in-arena owner ...)`, then call `arena.rewind-safe!` when the
  checker can prove every value from that phase is dead. `arena.destroy-safe!`
  may consume that direct local or its branded handle after it has moved into a
  local aggregate; all current-function values carrying the brand are then
  invalidated. A helper declared with `(:invalidate r)` performs the same
  destroy for its caller.
- **Safe atomic arena invalidation:** for a direct local `arena.make-atomic`
  owner, use the same phase/destroy surface, but only after every
  checker-visible task, channel, mutex, or other user of that owner has been
  joined or otherwise released. Concurrent allocation safety is not reset
  safety.
- **Manual unsafe arena:** use `arena.set!`, `arena.rewind`, or
  `arena.destroy` only inside `(unsafe ...)` when the caller can prove all
  invalidated heap handles are dead.

Game-style frame/level/global lifetime layouts choose the surface by the
shape of the lifetime. Strictly nested global/level/frame data uses the
default program arena for global state plus nested lexical
`(with-arena level ...)` / `(with-arena frame ...)` scopes that return only
scalars or outer-owned values. Reusable scratch builders use `with-escape`;
one-shot builders use `with-scratch`; both clone one supported result into
the enclosing active arena. First-class level/frame arenas use
`(in-arena owner ...)` when the result should stay owned by that arena; a
direct local ordinary owner can be double-buffered by taking an `arena.phase`
before a frame fill and calling `arena.rewind-safe!` once every value from
the old frame phase is dead. Event-driven unload uses `arena.destroy-safe!` on
a direct local owner or branded local aggregate field; the call invalidates all
same-function owner-tagged values, borrows, closure captures, and container
slots. Atomic users must first be joined or released, and a message still
queued in a channel blocks unload. A runnable cookbook of these lifetime shapes
is `examples/arena_lifetimes.tl`.

#### Scoped regions — `with-arena`

The `(with-arena ident body ...)` form (§5.16) gives programs a lexically
scoped, type-safe region. The checker tracks each form as its own arena and
rejects any use, after the form exits, of a value allocated in it; it also
rejects a region-tagged value leaving the body. The lowering can therefore
insert `tl_region_mark` at entry
and `tl_region_reset` at exit without risk of use-after-free. It is the
preferred surface for deterministic, safe reclamation between phases.

```lisp test=check name=with-arena-example
(import stdlib.string)

(define (process-phase [input : String]) : i64
  (with-arena phase
    (string.string-length (string.int->string 42))))
```

Allocation sites inside a `with-arena` scope target the active region:

- String operations that create fresh storage (`substring`, `str-cat`,
  low-level concat primitives, `read-file`, `int->string`, `arg`), buffer and
  collection constructors (private `__tl_make-array`, `box`), `ByteBuf`
  construction/growth/copy-result helpers, and the owned contents of
  aggregates returned from calls inside the region (a plain Copy aggregate
  owns none; section 3.9).
- The body result must be region-free: scalars, aggregates allocated
  *before* the `with-arena`, or Copy aggregates with only scalar leaves
  constructed or returned by calls inside it whose operands carry no region tag
  (section 3.9).

The arena-model terminology calls the default allocation target the
program-lifetime arena and calls each nested `with-arena` body a scoped
arena. Unless a function explicitly says otherwise, allocation always uses
the active arena: the innermost scoped arena, or the default
program-lifetime arena when no scoped arena is active.

#### Lifetime owners and the outlives model

The checker treats a written lifetime name as the name of a visible owner,
not as an independently quantified region. For an arena the name is only how
types refer to the owner: which arena a value depends on, and when that arena
ends, follow the arena's identity (§5.16), a scoped arena's from its form and
a first-class arena's from its owner: the call that makes it in the body, or
the `:invalidate` parameter that receives it. The owner classes are:

- **Stack/frame owners:** function parameters and lexical bindings in the
  current frame. A reference type such as `(& x T)` names the stack slot or
  aggregate handle bound as `x`.
- **Lexical arena/region owners:** the implicit default program-lifetime
  arena and lexical `with-arena` binders. A scoped arena binder `phase` is
  named in `(& phase T)` reference types and in `(in phase T)` region-tagged
  handles. A `with-arena` binder always introduces a new owner name: one that
  would reuse a visible lifetime or owner is rejected (§5.16). Untagged
  aggregate handles allocated outside any scoped arena are owned by the
  default program-lifetime arena; borrow inference uses the
  reserved lifetime name `program` for that storage, but there is no source
  binder to introduce.
- **Ordinary first-class arena owners:** handles returned by `arena.make`
  name single-thread allocation homes. An unannotated canonical call carries a
  fresh `(arena.Arena r)` brand; source code may propagate `r` through ordinary
  input-tied signatures and lifetime-parameterized aggregates but cannot write
  the generated identity directly. Safe code may use these handles through
  `with-escape` and `in-arena`, but concurrent allocation into one ordinary
  arena is not defined.
- **Atomic first-class arena owners:** handles returned by the
  `arena.make-atomic` wrapper over `tl_arena_make_atomic` name allocation
  homes whose lifetime may span multiple threads. An unannotated canonical
  call's fresh brand retains that atomic-owner proof through nominal aggregate
  storage. A source-written symbolic lifetime does not manufacture the proof,
  and conversion to bare `arena.Arena` erases it. Multiple threads may make the
  same atomic arena current and allocate into it concurrently, subject to the
  selection and lifetime rules below.

The outlives relation is lexical. An owner outlives itself. An owner
introduced by an outer parameter, `let` binding, or `with-arena` outlives
owners introduced in nested scopes. A nested stack slot or scoped arena does
not outlive its enclosing owner, so references and region-tagged handles tied
to the nested owner cannot be returned, stored into longer-lived bindings or
aggregates, or captured by closures that may escape. The outlives relation
orders owners by their names; the end of a scoped arena is not decided by it
but by the arena's identity, so two arenas are never taken for one. The
checker applies
non-lexical lifetime shortening across expression sequences and branches and
uses conservative loop-body summaries.

`with-escape` is not a lexical lifetime binder and does not introduce a
written lifetime name. Its scratch arena is a first-class arena handle, and
the only supported escape from it is the form's clone-out: the result leaves
the form copied into the saved enclosing arena, and it must not carry the
scratch region. Its body, like a `with-scratch` body, is checked under an anonymous region
scoped to the form, so the other exits of a body allocation are rejected.

Atomic arenas are shareable allocation owners, not synchronization primitives
for the values allocated inside them. A value owned by an atomic arena may
cross threads only when the atomic arena owner outlives both the sending and
receiving threads and the structural transfer/share classifier in section 6.5
accepts the value. The arena owner proves storage lifetime only; mutation,
aliasing, raw pointer access, and interior synchronization remain separate
obligations.

#### Standard library and builtin allocation policy

Unless a function's signature attaches explicit lifetime information, the
checker conservatively treats aggregate results from calls inside a scoped
arena as tagged with that arena. This is stricter than necessary for
functions that return caller-owned data, but it prevents active-arena values
from escaping.

| Category | Members | Arena behavior |
|----------|---------|----------------|
| Non-allocating inspection | `length`/`array-length`; `stdlib.string` helpers `string-length`, `string-ref`/`char-at`, `string-eq`/`string=?`, `string.>int`, and string predicates such as `string-contains` | Reads caller-provided handles and returns scalars. |
| Returns active-arena owned data | private `__tl_make-array`, `box`, `arg`, `read-file`, `file-read-chunk`, `read-stdin-line`, `read-stdin-bytes`, `str-cat`/low-level concat primitives, `substring`/`string-slice`, `int->string`, `ByteBuf` construction/growth/copy-result helpers, stdlib trimming/replacement helpers when they build a new string | Fresh storage is allocated in the active arena and cannot escape a scoped arena. |
| Returns caller-provided data | `stdlib.string` `string-replace` when no match is found; `stdlib.io` `read-file-or` when the path is missing | Returns the caller-provided aggregate unchanged. Reference-typed signatures express the caller-owned result; without lifetime information in the signature, the conservative arena-tagging rule above applies inside a scoped arena. |
| Mutates caller-provided storage | `(set! (array-ref place index) value)`, `byte-buf-set!`/`bytes-set!` mutation helpers | Mutates storage named by the caller; it does not allocate unless an owned-buffer growth operation is explicitly requested. Region checks reject storing shorter-lived aggregate handles into longer-lived containers, and borrowed `bytes` mutation requires an exclusive mutable view. |
| Host/runtime IO | `format.write!`/`format.writeln!`, `print`/`println`, `eprint`/`eprintln`, `stdout-write`/`stderr-write`, `panic`/`error`, `flush-stdout`, `write-file`, `file-exists?`, stdlib IO helpers | Performs target IO. Direct format sinks stream plan pieces without a combined result String; conversions and owner `to-string` hooks retain their documented allocation behavior. Binary writes borrow `bytes` directly. |

The owned `String` / borrowed `str` source contract, together with the
`ByteBuf` / borrowed `bytes` binary-storage contract, is specified in section
3.11. Except for the explicit `stdlib.arena` manual-control surface, no
stdlib function resets arenas; safe scoped cleanup is owned by `with-arena`.
Manual arena control goes through the `stdlib.arena` first-class helpers,
with `arena.set!`, `arena.destroy`, and `arena.rewind` gated by
`(unsafe ...)`.

Nested `with-arena` forms create independent subregions: inner-region values
cannot escape to the outer region, while outer-region values can be used
inside the inner region without restriction (they carry the outer tag).

Native targets implement `with-arena` reclamation through `tl_region_mark` /
`tl_region_reset`; repeated scoped allocations restore the saved arena mark.

#### First-class scratch arena escape — `with-escape`

Long-running tools may allocate a first-class scratch arena with
`arena.make`, switch to it for transient work, and keep only a deep-cloned
result. The safe source form for this pattern is:

```lisp test=check name=with-escape-example
(import stdlib.arena)
(import stdlib.string)

(define (build-message) : String
  (let
    [scratch : arena.Arena (arena.make)]
    (with-escape scratch
      (string.int->string 42))))
```

`with-escape` evaluates the arena expression in the current arena, records
the enclosing active arena, switches to the scratch arena, marks it,
evaluates the body, switches back to the enclosing arena, copies the result
out (clone-out, section 5.16), rewinds the scratch arena to the entry mark
unless it is atomic, and restores the enclosing active arena. The form is intended for
first-class scratch arenas; it is not a lexical lifetime binder, and lexical
region cleanup remains the job of `with-arena`.

#### One-shot scratch arena escape — `with-scratch`

Use `(with-scratch body ...)` when the scratch arena is only needed for one
transient build:

```lisp test=check name=with-scratch-example
(import stdlib.string)

(define (build-message) : String
  (with-scratch
    (string.int->string 42)))
```

`with-scratch` creates a fresh first-class scratch arena, evaluates the
non-empty body sequence with that arena active, copies the result out into the
enclosing arena, destroys the scratch arena root, restores the enclosing
active arena, and returns the copied result. Its clone-out rule is
`with-escape`'s, and its diagnostics name `with-scratch`.

#### First-class arena allocation target — `in-arena`

Use `(in-arena arena-expr body ...)` when a result should stay owned by a
first-class arena rather than being cloned back to the caller's active arena:

```lisp test=check name=in-arena-example
(import stdlib.arena)
(import stdlib.string)

(define (build-in-level
  [level : (arena.Arena owner)]) : (in owner String)
  (in-arena level (string.int->string 42)))
```

`in-arena` evaluates `arena-expr` in the current arena, records the enclosing
active arena, switches to the target, evaluates the non-empty body sequence,
and restores the saved arena on normal completion, `(return ...)`, or
recoverable `try` propagation. It does not call `arena.mark`,
`arena.rewind`, or `arena.destroy`, and it does not clone the body result.
The body result type is returned unchanged. Nested lexical `with-arena`
escape rules still apply:
`(in-arena scratch (with-arena inner (int->string 1)))` is rejected because
the inner scoped region would escape.

For a branded target `(arena.Arena r)`, the checker tags region-taggable body
results as `(in r T)` based on the resolved target type. The target may be a
local, parameter, struct field, or another safe value expression. Input-tied
calls and nominal lifetime substitution preserve the same `r`, so a matching
`(State r)` may store both its arena and values allocated through it. A bare
legacy arena keeps the direct-local compatibility rules and never acquires a
brand from an arbitrary expression.

#### Ordinary arena phase tokens

Use `arena.phase` and `arena.rewind-safe!` when a reusable ordinary arena
needs safe non-lexical reclamation:

```lisp test=check name=arena-phase-safe-example
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [scratch : arena.Arena (arena.make)]
    [kept : String (in-arena scratch (string.append "kept" ""))]
    [phase : arena.ArenaPhase (arena.phase scratch)]
    [temp : String (in-arena scratch (string.append "temp" ""))]
    [n : i64 (string.string-length temp)]
    (begin
      (arena.rewind-safe! phase)
      (+ n (string.string-length kept)))))
```

The recognized safe surface is deliberately narrow: the owner argument to
`arena.phase` must be a direct local binding initialized by `arena.make` or
`arena.make-atomic`, and the argument to `arena.rewind-safe!` must be a direct
local `arena.ArenaPhase` returned by `arena.phase`. `arena.destroy-safe!` also
accepts a branded local or local-rooted aggregate place `(arena.Arena r)` and
consumes that exact place. Creating a phase token stores the current runtime
mark and records a checker generation for subsequent `in-arena` allocations
through that owner. Rewinding consumes the token and causes values allocated in
that phase generation to be treated as moved. Using the token again, using a
phase value after rewind, using the owner place after safe destroy, or using any
current-function value carrying the destroyed brand is rejected. A parameter
or parameter-rooted field is destroyed only under its signature's
`(:invalidate r)` effect, which carries the same invalidation to every caller
(section 5.16).

The safe phase-token proof does not make an ordinary arena a spanning
task-thread owner. Atomic arenas remain spanning owners only for values
accepted by the section 6.5 transfer/share classifier; safe reset or destroy
requires all checker-visible users to be joined or released first. Values
moved into synchronization state whose release cannot be proven, such as an
owner-tagged channel message, do not satisfy the proof. `arena.rewind-safe!`
and `arena.destroy-safe!` are also rejected while the same owner is the
active allocation target through `in-arena`; a program must leave the dynamic
allocation extent before invalidating it.

#### Atomic arena allocation target

The source wrapper for `tl_arena_make_atomic` is:

```lisp test=check name=arena_make_atomic_specified
(import stdlib.arena)

(define (main) : i64
  (let
    [shared : arena.Arena (arena.make-atomic)]
    (arena.raw-handle shared)))
```

`arena.make-atomic` returns a typed first-class `arena.Arena` handle and does
not make that arena current. A thread allocates into an atomic arena by
making it the active allocation target for a dynamic extent; the safe
spelling is `in-arena`, with the save/restore semantics given above. The
current arena is thread-local, so selecting an atomic arena in one thread
does not change another thread's default arena. The lower-level `arena.set!`
helper remains an unsafe manual operation for code that cannot express its
dynamic allocation extent with `in-arena`; callers must prove that the
selected arena is valid for the current thread and that later reset/destroy
operations cannot invalidate live handles.

Values allocated while an atomic arena is current are owned by that atomic
arena for thread-safety reasoning, even though the runtime representation is
an ordinary aggregate handle. The checker rejects safe cross-thread transfer
unless the atomic arena's lifetime spans every thread that can hold the value
and the section 6.5 structural classifier accepts the type shape. The
ordinary arena returned by `arena.make` has no spanning-owner property and
must not be used as a concurrent allocation target.

Resetting or destroying an atomic arena while any worker can still allocate
into it or hold a value it owns is rejected in safe code. The required proof
shape is "join all users before reset/destroy": `arena.rewind-safe!` and
`arena.destroy-safe!` accept direct or branded local-place atomic owners only
after every checker-visible thread user carrying that owner has been consumed by join or
an equivalent release point, and no live owner-tagged value or borrow
remains usable after invalidation. `with-escape` is no such reset, as it never
rewinds an atomic arena (section 5.16), so any thread may use it on one under
any name. The lower-level `arena.rewind` and
`arena.destroy` helpers remain unsafe-only manual operations. The runtime
does not make use-after-reset deterministic for unsafe misuse; the no-UB
guarantee is enforced by rejecting the safe program before lowering.

#### Scoped non-memory resources — `with`

The `(with ([name init cleanup] ...) body ...)` form (§5.19) is the source
surface for deterministic cleanup of non-memory resources. It does not select
an allocation arena and does not reset heap storage. Cleanup is explicit in
the binding and must return `unit`; TypeLisp has no implicit destructors or
automatic `drop`.

This keeps resource lifetime policy independent from arena lifetime policy:
files, process handles, locks, mapped files, and temporary paths use `with`;
heap reclamation uses `with-arena` or the explicit arena operations above.
Cleanup-owning aggregates (section 4.7.1) use the same `with` owner scope
plus a declared aggregate cleanup function for the field cleanup plan.

#### Manual arena helpers

Programs that need manual control use the `stdlib.arena` first-class
helpers:

```lisp test=check name=arena-manual-helpers
(import stdlib.arena)

(define (main) : unit
  (let
    [home : arena.Arena (arena.current)]
    [scratch : arena.Arena (arena.make)]
    (unsafe
      (begin
        (arena.set! scratch)
        (arena.rewind (arena.mark))
        (arena.set! home)
        (arena.destroy scratch)))))
```

`arena.Arena`, `arena.ArenaMark`, and `arena.ArenaPhase` are nominal public
wrappers over the raw runtime handles. `arena.make`, `arena.make-atomic`, and
`arena.current` safely create or read an `arena.Arena`; `arena.mark` safely
records an `arena.ArenaMark` for the active arena; `arena.phase`,
`arena.rewind-safe!`, and `arena.destroy-safe!` are safe only under the
owner-place checker proofs above. Raw `i64` values do not satisfy the public
arena helper signatures, and an `arena.Arena` cannot be passed where an
`arena.ArenaMark` or `arena.ArenaPhase` is required. By themselves these
values do not switch the active arena, free arena chains, rewind allocation,
or invalidate live safe handles.

The representation fields of `arena.Arena` and `arena.ArenaMark`, and the
owner and mark fields of `arena.ArenaPhase`, are opaque outside the arena
module family (§3.5.4): safe code there cannot construct a phase or read or
overwrite its fields, which `arena.rewind-safe!` trusts. For low-level interop,
`arena.raw-handle` and `arena.mark-raw-handle` return raw integer identities.
`arena.from-raw-handle` takes an integer and requires `unsafe`. Its caller
must establish that the integer identifies a live arena for every use.
Zero identifies the runtime's default arena. `arena.mark-from-raw-handle`
also requires `unsafe`. Before rewinding to the resulting mark, the caller
must restore the live arena that issued it and ensure the mark is still
valid there.

An `in-arena` target may also be a shared or exclusive reference to a branded
`(arena.Arena storage)`. Allocation provenance is `storage`, independent of the
reference's own loan lifetime, and entering the allocation extent does not move
the owner. Ordinary value wrappers around the reference preserve this rule.
The scratch-cloning `with-escape` operation retains its separate value-target
contract.

Programs may opt into poison-on-reclaim mode with:

```lisp test=check name=arena-poison-enable-extern
(extern (tl_arena_poison_enable) : unit)
```

After `tl_arena_poison_enable` is called, Linux `tl_region_reset` and
`tl_arena_destroy` fill reclaimed or retired arena bytes with `0xA5`
immediately before a rewind, retirement, or unmap. The mode is off unless the
program enables it, and it is a debugging aid rather than a safety boundary.
Windows targets do not implement poison-on-reclaim.

A region reset mark invalidates every heap handle allocated after that mark,
so it is only valid when the caller can prove those values are dead, such as
after a tool iteration has discarded all phase-local results. It is not a
safe arbitrary source-level `free` replacement. Direct calls to these raw
reset helpers require an unsafe context; the safe `with-arena` surface
remains preferred.

### 7.4 Raw pointers and unsafe memory access

Raw pointers are address values. They do not own allocation, keep regions
alive, or prove that pointed-to storage is initialized, aligned, in-bounds,
mutable, or valid for the requested type.

- `(Ptr T)` and `(MutPtr T)` are both 8-byte pointer-sized values on
  supported targets.
- Raw pointers are nullable and copyable. `ptr-null` creates a typed null
  pointer, and `ptr-null?` checks for null without dereferencing.
- Typed C code pointers also support `ptr-null?`. `ptr-null` accepts
  `(CFunc nullable (-> ...))` and `(CFunc unsafe-nullable (-> ...))`, and it
  cannot create `non-null` or `unsafe-non-null` values. Testing a pointer does
  not call it or remove its unsafe-call effect, and a boolean test does not
  implicitly change a nullable variable's type.
- Pointer equality, ordering, provenance, and bounds are otherwise
  unspecified. Only null testing is part of the safe surface.
- `ptr-read`, `ptr-write!`, `ptr-offset`, `ptr-cast`, `ptr->int`,
  `int->ptr`, raw pointer atomics, volatile raw pointer access, and raw field
  places `(deref p).field` require `(unsafe ...)` because the typechecker
  cannot prove their memory or ABI preconditions.
- A raw field place reads or stores one field at its offset from the pointer,
  without copying the pointee; only a `(MutPtr T)` field is assignable. Writes
  through a raw pointer, `ptr-write!` and field assignment alike, overwrite the
  old value without dropping it or checking its ownership. Discharging an
  overwritten value that still owns a resource is the caller's obligation.
- A raw pointer into memory reclaimed by `with-arena`/`tl_region_reset`
  becomes invalid when that region is reset. The typechecker does not track
  this for raw pointers.
- Extern functions may return or accept raw pointers. The ABI contract is
  explicit in the signature but still unsafe: a `(Ptr T)` return may be null,
  dangling, misaligned, or point to fewer than `sizeof(T)` bytes unless the
  foreign API says otherwise.

Raw pointers are for FFI and carefully isolated low-level runtime code. They
are not the safe reference/borrow model, not a replacement for `with-arena`,
and not a general manual memory management feature.

### 7.5 Globals

- Stored in the `.data` or `.rodata` section.
- Mutable globals use `.data` with an initializer.
- A runtime-initialized global reserves zeroed storage (`.bss`/common). A
  memory-class tuple, fixed-array, struct, or enum global reserves the whole
  aggregate, rounded up to whole 8-byte words and aligned to at least 8 bytes:
  its symbol's address is the value's address, also when another object reads
  it as an external TypeLisp data symbol. Its initializer receives that address
  as its hidden result pointer (section 11) and writes the value in place.
- String literal bytes are stored in `.rodata`; a `String` value points to
  inline `{ptr,len}` storage whose `ptr` field points into `.rodata`.

### 7.6 Aggregate handles, moves, and aliasing

- The IR/ABI may represent `String`, dynamic-buffer, tuple, struct, enum, fixed
  array, and closure values as pointer-sized handles. Bit-copying such a handle
  can alias the same backing storage; representation alone is not a
  source-level copy or mutation permission. The source checker first applies
  the structural Copyable/MoveOnly rules in section 4.7.2 (including every
  array element, tuple slot, struct field, and enum payload), then applies the
  ownership rules to non-copyable values. Every by-value parameter is owned by
  the callee, including memory-class structs, enums, tuples, and fixed arrays
  transported indirectly; callee mutation uses private storage rather than a
  mutable alias of the caller's moved place. Shallow handle projections retain
  the ownership behavior of their own types. Explicit reference parameters
  express borrowed access to the caller's aggregate storage.
- Aggregate inspection without ownership transfer is expressed by a
  reference-typed parameter or receiver. Typed place operations such as
  projections carry the same read/borrow distinction in their semantic type.
  Ordinary by-value parameters copy `Copy` arguments and move non-`Copy`
  arguments, while reference-typed parameters provide checked borrowed access
  (sections 3.3 and 3.11).
- `String` values are immutable at the source level. String literals may
  share `.rodata`; `substring`, `string-slice`, `str-cat`, low-level concat
  primitives, `read-file`, `arg`, and `int->string` return fresh
  heap-allocated string storage. There is no source operation that mutates a
  string's bytes.
- Private dynamic buffers are mutable heap storage. Array-element place
  assignment mutates the buffer named by the live owner handle under the
  mutation rules in section 4.7.2.
  Explicit shared mutable aliases require reference/borrow semantics rather
  than copying the buffer handle. `(__tl_dyn-array T)` is a private
  dynamic-buffer representation, not a public collection surface; public
  `Array` is fixed-size `(Array T N)` and unsized `(Array T)` is rejected.
- Struct and enum values are pointer-sized aggregate handles internally.
  Struct field-place assignment mutates selected fields in place through
  owned storage places or mutable references. Enum payloads are consumed by a
  by-value `match`; borrowing a scrutinee for non-consuming pattern
  inspection is governed by the borrow rules.
- Returning an aggregate never allocates and never extends a lifetime. The
  result is transported in registers or moved into caller-owned result storage
  (section 7.2); ownership transfer is governed by the source-level move rules,
  and no returned value may rely on hidden heap placement to outlive its
  lexical owner.
- Deep copying is an explicit owner-generated operation. `(gen-clone Point)`
  can only expand in the nominal type's canonical owner module. This can be a
  named module, a generated module, or the root file for a root-owned type.
  An import alias does not change the owner. The macro emits the ordinary
  public function `clone-point : (& Point) -> Point`. Acronym-bearing names use
  deterministic lowercase/kebab spelling. The function preserves its source
  and reconstructs structs or enums in declaration order. Copy values are read normally;
  strings, boxes, tuples, fixed arrays, and dynamic arrays are recursively
  copied with fresh owned storage where the shape requires it. Allocation uses
  the current checked arena through ordinary allocation operations.
- Each move-only nominal dependency must expose its own generated clone function
  from its canonical owner before a dependent generator is expanded. Generated
  calls and signatures use ordinary module-value reflection and normal
  typechecking; there is no clone-specific borrow, move, lifetime, unsafe, or
  lowering bypass. Missing or ambiguous dependencies, cleanup-owning types,
  cycles, raw pointers, references, and unsupported shapes are rejected with an
  expansion diagnostic.
- After `(import stdlib.clone)`, `(clone.deep value)` uses the operand's
  produced type to deep-copy it in the current arena, evaluating the operand
  once. It uses a nominal type's canonical owner hook when present, including
  from another module. Supported Copy nominals without a hook use an ordinary
  read.
  Pass a place or an rvalue such as a call result; for a conditional or block
  (`if`, `let`, or `match`), call `clone.deep` in each result position.
- Equality and hashing of a nominal type are owner hooks too (#7034, #7049).
  `(eq.gen Point)` emits the ordinary function
  `eq-point : (& Point) (& Point) -> bool` and `(hash.gen Point)` emits
  `hash-point : (& Point) -> i64`, with the same lowercase/kebab naming as
  `clone-point`. Each expands only in the type's exact canonical owner module:
  a non-owner, including a dotted descendant that may inspect an `(:opaque)`
  representation, is rejected with a diagnostic naming the type, its owner and
  the current module, so an opaque type gets generated equality and hashing
  only where its fields are visible (#8103, #8183). Generated equality compares
  fields in declaration order (variant tag, then payloads, for an enum) and
  short-circuits at the first difference; generated hashing combines the same
  members with the scalar encodings of `stdlib.hash`. Both read their operands
  through shared borrows and never move, copy, or unsafely read them.
  `hash.gen` requires the owner's `eq-<kebab-name>` hook to exist first.
  Repeating an identical generator call is idempotent; a same-name value
  already in the owner module is a collision. An owner may instead write
  either hook by hand for a semantic key policy; it must keep the law that
  equal values hash equally, which the compiler cannot prove for
  hand-written code. Nominal dependencies need their hooks before a dependent
  generator expands.
- `(eq.eq T)` and `(hash.hash T)` are the adapter modules collections use. Their
  `eq`, `eq?`, and `hash` take shared borrows of `T` values (`(& str)` for
  `String`; a `unit` operand, which has no reference form, is passed by value).
  For a nominal `T`, or a nominal member of a tuple or fixed array, the adapter
  calls the canonical owner hook found through module-value reflection and
  never reflects the fields, so it works for an `(:opaque)` type outside its
  module family. A missing hook is rejected with the expected generator call
  and exact manual signature; a hook of the wrong arity or result kind is
  rejected with the expected signature, and a parameter of the wrong type fails
  ordinary typechecking at the hook call. Scalars, `String`, tuples, and fixed
  arrays compare and hash structurally; floats compare with `=` but have no
  hash, and references, boxes, raw pointers, functions, and dynamic arrays are
  unsupported members with path-qualified diagnostics. A full-mode
  `(vector T)` uses `(eq.eq T)` for its borrowed `(contains? (& v) (& x))` and
  emits `eq-vec`, the owner equality hook of its generated `Vec`.
- Compiler-special `(clone value)` has been removed (#7073, #8232). `clone` is
  an ordinary identifier with no compiler-special form, alias, or compatibility
  diagnostic; calling `clone` without a binding in scope fails as an ordinary
  unbound name. Use `(clone.gen-clone T)` / `(clone.deep value)`, `string.copy`,
  or explicit helper functions instead. `with-escape` and `with-scratch`
  clone-out continues to expand through `stdlib.clone.deep`.

---

## 8. Implementation status

This specification describes the language at its decided end state. This
section records where the implementation stands relative to that end state.
The issue tracker is the authoritative live view; this section is refreshed
in documentation passes.

### 8.1 Implemented

- The full pipeline on both targets: lexer, parser, type checker, lowerer,
  optimizer (`--opt-level 0|1|2|s`, with scalar register allocation and
  inlining at levels 2 and s), and x86_64 backends for `linux-x86_64` and
  `windows-x86_64`.
- All scalar types (`i8`–`i64`, `u8`–`u64`, `f32`, `f64`, `bool`, `char`,
  `unit`), enums with `match`, structs with in-place field mutation, tuples
  by value, fixed arrays, owned `String` with borrowed `str` views,
  `ByteBuf` with borrowed `bytes` views, `(Box T)`, references, and
  lifetime-parameterized aggregates.
- Borrowed `Slice` references with checked shared/mutable `slice-view` and
  `slice-mut-view` subviews, range-disjoint `slice-split-at` /
  `slice-split-at-mut`, explicit fixed-array whole-view unsizing at typed
  call boundaries, and allocation-free pointer/length handling; reflection
  (`TypeInfo.Slice`, `type-kind`, and `type-key`) plus the internal two-word
  ABI and 16/8 layout are covered. C externs continue to use explicit raw
  pointer-plus-length contracts rather than Slice parameters.
- Structural aggregate Copyable/MoveOnly classification, with use-after-move,
  path-move, and move-while-borrowed diagnostics for non-copyable values;
  immutable/mutable borrow exclusivity;
  two-phase mutable call borrows; conservative non-lexical last-use
  shortening (straight-line sequences, path-sensitive joins, conservative
  loop facts).
- Uniform ordinary by-value runtime parameters: structural `Copy` arguments
  copy, non-`Copy` arguments move, memory-class aggregates receive private
  callee storage, and removed `:consume` syntax is rejected without changing
  the native ABI.
- Arenas: scoped `(with-arena ...)` with ends checked by arena identity and
  static escape checking,
  `with-escape`, `with-scratch`, `in-arena`, typed first-class `Arena`
  handles, and checker-proven phase-token rewind/destroy. `(with ...)`
  scoped resource cleanup, including cleanup-owning structs and enums.
- Closures with heap-snapshot captures of scalars, function values,
  `String`, aggregates, and fixed arrays (recursively deep-copied); local
  non-escaping immutable reference captures; direct, mutual, and supported
  indirect function-value tail calls emitted as jumps.
- FFI: `extern` with exact-symbol binding, C varargs, unsafe declarations,
  raw pointers with unsafe dereference/write/offset/cast, `ptr-addr-of` for
  whole local/parameter/global storage slots (including reference-value slots),
  owned struct-field paths, and owned fixed-array element paths (including
  coherent register-resident aggregate aliases),
  sequentially consistent 32/64-bit raw-pointer atomics, and 32/64-bit
  volatile raw pointer access.
- Safe task threading with structural transfer/share checking, generated
  thread/mutex/channel modules, and atomic arenas.
- SPMD: scalar reference lowering for `foreach`, `spmd-reduce`,
  `spmd-scan`, `spmd-broadcast`, `spmd-shuffle`, lane identity forms,
  masked varying `if`, varying `while`, and varying `match` (enum tags and
  payload bindings), with native borrowed Slice data/length lowering for
  contiguous scalar, AVX2, and AVX-512 sources and destinations.
  AVX2/AVX-512 contiguous `foreach` map/zip subsets over all scalar integer and
  float lane types, including straight-line
  multi-destination maps with one shared lane shape, distinct destinations,
  and no destination read by a fused value; eligible vectorized
  `spmd-reduce` folds; canonical contiguous range-wide AVX2/AVX-512
  `spmd-scan` prefixes over i32/i64 and bool lanes; native AVX2/AVX-512
  `spmd-shuffle` permutations for
  i32/u32/i64/u64/f32/f64 maps and reduction values, including active-count
  preserving tails and ordered bounds traps; AVX2/AVX-512 masked varying `if` subsets including
  nested branch-mask composition, value-producing selects, and guarded native
  `i8`/`u8`/`i16`/`u16`/`i32`/`u32`/`i64`/`u64` direct and masked shifts with
  active-lane-only invalid-count traps;
  AVX2/AVX-512
  scalar-lane varying `match`; AVX2/AVX-512 enum tag/payload varying `match` with
  active-lane-only scalar field loads; AVX2/AVX-512
  standalone bool dynamic-array lanes, including bool copies and numeric
  comparison results stored to bool arrays; AVX2/AVX-512 varying `while` with
  loop-carried active masks and nested masked flow; runtime dispatch via
  `defdispatch` with cached CPUID/XGETBV selection; and native private
  scalar/AVX2/AVX-512 out-of-line varying helper-call ABIs with active masks.
- Comptime: declaration-emitting typed macros, type reflection, CTFE with
  deterministic fuel, and per-package `tlci` comptime interface images.
- Tooling: package builds with application-owned lockfiles and shallow direct
  dependency sets, inline tests,
  doctests, `fmt`, `lint`, `doc` generation, the published docs site, a
  stdio LSP server with diagnostics, definition, completion, semantic signature
  help, inlay hints, formatting, hover, document links, flat top-level
  document-symbol outlines,
  lexical document highlights, lexical folding ranges for multiline forms and
  comment blocks, full-document semantic tokens that merge current-buffer
  lexical spans with exact current semantic records under negotiated UTF-8 or
  UTF-16 positions, a deterministic multi-root workspace source/declaration index
  with open-document overlays and incremental file/root updates, a bounded
  owned semantic cache for unopened workspace sources with canonical
  cross-snapshot occurrence queries and explicit completeness, standard
  project-wide semantic references with declaration filtering, standard
  semantic `prepareRename`/`rename` with deterministic version-aware workspace
  edits and all-or-nothing safety checks, and TypeLisp structural-edit/query
  extensions,
  structured source locations for source-authored semantic diagnostics, plus
  a REPL that evaluates through the real compile/link/run pipeline.

### 8.2 SPMD backend support

Section 5.15 defines one SPMD semantic surface across scalar, AVX2, and AVX-512
modes. A backend asymmetry called out below is an implementation bug tracked by
an open issue, not a permanent language limitation. "Native" means that
eligible full gangs use SIMD instructions while preserving protected tails.
"Scalar reference" is also supported behavior where section 5.15 specifies
ordered or non-canonical execution; it is not an unsupported fallback.

| Surface | Scalar | AVX2 | AVX-512 | Coverage / open gap |
|---------|--------|------|---------|---------------------|
| Contiguous `foreach` map/zip, native `Slice` and fixed-array map | Supported: reference semantics | Supported: native gangs plus protected tail | Supported: native gangs plus protected tail | SPMD differential and shape gates, including packed `i8`/`u8` multiplication and fixed-array operands |
| Gather-only reads from dynamic buffers, Slices and fixed arrays | Supported: reference semantics | Supported: native gather with active-lane checks | Supported: native gather with active-lane checks | Gather integration, fixed-array source and benchmark gates |
| Explicit atomic scatter | Supported: ordered reference | Supported: scalarized atomic lanes | Supported: scalarized atomic lanes | Atomic-scatter fixtures; this is the specified overlap-safe path |
| Masked varying `if`, `while`, and scalar/enum `match` | Supported: reference semantics | Supported: native masked gangs | Supported: native masked gangs | Masked-control differential and shape gates, including packed `i8`/`u8` multiplication |
| `stdlib.math` float bitcasts, classification, `abs`/`copy-sign`, and `sqrt` (direct and masked) | Supported: reference semantics | Supported: packed in-place bitcasts, bitwise/compare classification, and `vsqrtps`/`vsqrtpd` with active-mask lane sanitization before masked/tail `sqrt` | Supported: packed in-place bitcasts, bitwise/compare classification, and `vsqrtps`/`vsqrtpd` (`{%k}{z}` in masked/tail lanes) | SSE2 also packs eligible gangs; `tests/spmd/simd.d/c278-8348.cases`, `c257-spmd-bitcast.cases`, and `c114-sqrt.cases`; cross-width `scalbn` vectorization remains tracked by `#7162`/`#7163` |
| `spmd-reduce` | Supported: reference semantics | Supported: native eligible folds; scalar reference for other supported value shapes | Supported: native eligible folds; scalar reference for other supported value shapes | Reduction-matrix and gather-reduce gates; direct byte-product results receive the specified unsupported sum-result type diagnostic |
| `spmd-scan` | Supported: reference semantics | Supported: native canonical range-wide prefixes; scalar reference for other supported shapes | Supported: native canonical range-wide prefixes; scalar reference for other supported shapes | AVX2 and AVX-512 prefix-shape gates |
| `spmd-compact` | Supported: ordered scalar reference | Supported: ordered scalar reference | Supported: ordered scalar reference | Cross-mode runtime, overflow-order, and destination-proof gates |
| Rank-2 `foreach` domains | Supported: ordered scalar reference | Supported: row-local native gangs over row-origin views; scalar reference rows for other bodies | Supported: row-local native gangs over row-origin views; scalar reference rows for other bodies | `tests/integration/spmd_foreach_2d.tl`, `tests/spmd/foreach_2d_native.tl` and the rest of the SPMD same-exit corpus, the `foreach-2d-*` shape and row-range trap cases, `lane-identity-2d`, and the `spmd_foreach2_*` safety rows; `foreach-active` inside the body follows its own row |
| `spmd-broadcast` | Supported: one-lane reference | Supported: gang-width semantics | Supported: gang-width semantics | `tests/spmd/gang-width.cases` (broadcast cases) |
| `spmd-shuffle` | Supported: one-lane reference | Supported: native numeric permutations | Supported: native numeric permutations | Shuffle differential, trap, and shape gates |
| `foreach-active` / `lane-value` | Supported: one-lane reference | Supported: ordered set-bit iteration | Supported: ordered set-bit iteration | SSE2 also uses native set-bit iteration. See `tests/spmd/simd.d/foreach-active.cases`. |
| `program-index` / `program-count` | Supported: `0` / `1` | Supported: backend gang identity | Supported: backend gang identity | `tests/spmd/gang-width.cases` (lane-identity cases) |
| Same-program private out-of-line varying helpers | Supported: scalar ABI | Supported: native AVX2 private ABI | Supported: native AVX-512 private ABI | Private-helper differential/shape gates; imported package helpers retain the separately specified scalar/AVX-512 `spmd-call-v1` catalog ABI |
| `defdispatch` | Supported: scalar variant | Supported: cached runtime AVX2 selection | Supported: cached runtime AVX-512 selection | Runtime-dispatch gate |

Deliberate language exclusions are separate from backend gaps. Public vector,
mask, and `(varying T)` source value types remain deferred by design. Source
`return`/`break`/`continue` from SPMD regions, ordinary potentially overlapping
scatter, aggregate/string/function lane and call values, nested public SPMD
forms, and indirect/extern/recursive varying helper calls remain rejected as
specified in section 5.15. The matrix does not turn those forms into silently
scalarized extensions.

### 8.3 Not yet implemented, in migration, or deferred

| Feature | Status |
|---------|--------|
| Garbage collection / general `free` | Not planned: arenas are the reclamation model. |
| Arena ends by identity (§5.16) | Scoped arenas (`with-arena`, `with-scratch` and `with-escape` bodies): implemented. An arena made in the body, or an `:invalidate` parameter's, also ends by identity at `arena.destroy-safe!`, at an `:invalidate` call and at a `with` cleanup's destroy, whatever expression names it. Phases (`arena.rewind-safe!`) end by brand only, as §5.16 states for them. A call that passes a value of one local first-class owner to a parameter its signature brands with another owner's arena is rejected as unsupported (E0211), the harmless calls with the unsound ones (#9256); between distinct brand parameters the brands stay invariant (E0206). |
| SIMD early exits | Deferred; varying `while` provides per-lane loop exit, while source `return`/`break`/`continue` from SIMD regions remain unsupported. |
| Public vector/mask/varying source value types | Deferred by design. |
| Fact-erasing closure flows; mutation of captured names | Rejected by design: closure captures are by-value snapshots. All-Copy closures may copy while preserving reference provenance; non-Copy closures may move through checker-known local facts; mutable/consuming capabilities and required lifetime/ownership facts fail closed when erased. |
| Dotted module imports everywhere | Implemented: imports accept dotted module identities only. |
| Fixed-size-only public `Array` | Implemented: unsized `(Array T)` is rejected; private compiler/runtime buffers use `__tl_dyn-array`. |
| Qualified short stdlib names | Migration in progress: module-name-prefixed helpers remain during the rename. |
| Compiled comptime execution from embedded/package `tlci` images | Implemented for trusted local/source-built images on Linux and Windows. Published compilers use trusted embedded-stdlib and dependency-package catalogs; exact embedded or byte-identical source provenance admits stdlib entries, while dependency catalogs require exact package/source and host admission plus physical defining-provenance selection. Generation/key-bound capabilities are revalidated immediately before mapped dispatch. Compiled entries commit `Expr`, `Module`, and `Decls` results transactionally; dependency expressions reuse direct checked operands with zero rebinding, and declaration/module results reuse the exact bound environment. Registration shells and uncataloged, metadata-only, unavailable, or untrusted identities retain counted deterministic CTFE fallback. Required two-host differential, sustained reset/remap stress, bootstrap fixpoint, focused stale-source/rebuild, and package native/source gates require route activity plus byte-identical assembly and equivalent diagnostics. The embedded tier additionally derives an inventory-exact declaration census and requires reviewed native/forced-source fixture evidence for every identity and result kind with byte-identical assembly. The package differential uses three directly declared dependency-free libraries to prove package-qualified catalog selection, one canonical mapping per package, native `Expr`/`Module`/`Decls` results, shell reuse, ordered/repeated generated output, zero-map forced-source parity, and authored/fuel diagnostic attribution. The isolated same-commit mutation gate additionally proves an interpreted producer consumes a changed transformer body, its successor executes that package-qualified identity from the newly embedded image, and later compiler/image/envelope/source-hash/provenance outputs converge. Metadata-only catalogs remain zero-entry/no-map and cross-host portable; stale source stands down before mapping, invalidates old capabilities, and resumes changed native execution only after rebuild. Content and exact-source hashes are deterministic integrity/rebuild identities, not publisher signatures; distributed/prebuilt authenticity remains a separate future trust layer. |
| Package registry, semantic-version solving, workspaces | Deferred by design: deterministic git-pinned dependencies with lockfile replay. |
| Richer LSP/IDE features | Implemented: the immutable workspace source/declaration index, overlay/event plumbing, standard semantic workspace references, safe workspace-wide `prepareRename`/`rename`, full-document semantic tokens, binding-aware read/write document highlights, and negotiated hierarchical document symbols (members, variants, locals, and macro-generated declarations; clients without `hierarchicalDocumentSymbolSupport` receive flat `SymbolInformation`). Range-scoped and incremental semantic-token requests are not implemented; they are optional follow-ups. |

---

## 9. Error handling

TypeLisp separates non-recoverable from recoverable failure: **panic**
terminates the process; recoverable failure uses ordinary concrete enums
together with the `(try expr)` propagation form.

```lisp test=ignore name=panic-expression reason=not-standalone
(panic "message")
```

- `panic` prints the message to stderr through the stdlib platform FFI
  binding, then calls the platform `exit` binding with status `134`.
- Panic is a terminal operation; it never returns normally.
- `error` is an alias for `panic`.

Fatal backtraces are an opt-in artifact property. Passing `--backtrace`,
`--debug`, or `-g` to `compile`, `build`, or `run` emits frame pointers/unwind
records plus a compact read-only function map; builds without one of these
options emit no backtrace map, TLS bounds, accessors, or fatal-path call. Dev
and release package profiles do not implicitly change that policy: either
profile requires an explicit option.

For an enabled artifact, `TYPELISP_BACKTRACE` has runtime precedence. `off`,
`0`, or `disabled` suppresses the trace; `short` captures at most eight frames;
`full` captures at most 64 frames. An unset or unrecognized value selects
`full`. Rendering is deterministic, allocation-free, filters internal
`stdlib/runtime.tl` frames, compresses adjacent identical PCs as
`[repeated N frames]`, bounds each metadata string to 4096 bytes, and therefore
bounds the complete 64-frame rendering below one MiB. Linux
walks frame pointers only while they are aligned, monotonic, and inside the
current main or worker-thread stack. Windows uses
`RtlCaptureStackBackTrace`. Invalid map sizes or out-of-section string ranges
degrade to an address/`<unknown>` frame; out-of-memory exits retain their
minimal no-backtrace fallback. The map is an allocatable section linked from
the same compile as its text ranges, so ordinary symbol stripping preserves
its provenance and operation without consulting an external debugger file.

Optimized inlined functions have no independent machine frame and therefore do
not appear; the containing function does. Tail calls replace their caller's
frame. Extern/system frames render as nonzero addresses when no TypeLisp map row
exists. Bounds, division, shift, panic, region-reset, and ordinary abort paths
print their existing source/value diagnostic before the trace. Reproducible
debug builds may set `TYPELISP_REMAP_PATH_PREFIX=FROM=TO`; the first `=` splits
the mapping and every matching source prefix is rewritten in line tables,
fatal-site strings, and backtrace rows.

A panic raised by a cleanup is rendered like any other panic; its cleanup
function and surviving callers appear when they have machine frames. It keeps
the ordinary cleanup rule above: abort does not unwind or guarantee remaining
outer cleanups.

The stdlib declarations give `panic` and `error` the `never` return type.
`never` satisfies any expected type and merges with concrete `if` branch or
`match` arm result types, so no dummy value is needed after a panicking
branch (an explicit trailing dummy value remains valid but unnecessary).

```lisp test=compile name=panic-never-branch
(import stdlib.io)

(define (parse-or-zero [ok : bool]) : i64
  (if ok
    1
    (io.panic "parse failed")))

(define (main) : i64
  (parse-or-zero true))
```

Function-local early exit uses the Lisp-shaped `(return expr)` form, as in
`(when (< x 0) (return 0))`.

- `(return expr)` is valid inside an enclosing function or lambda.
- `expr` is checked against the enclosing function's declared return type.
- The form has the compiler-internal bottom type, so it can appear in one
  branch of an `if` or `match` whose other branch produces the surrounding
  value.
- Active resource `with` cleanup functions and scoped `with-arena` resets run
  before the early exit leaves their scope.
- `(return expr)` is rejected outside a function and inside `foreach`/SPMD
  bodies.
- `(break)` and `(continue)` are valid only inside scalar `while`. They have
  the same compiler-internal bottom type and cleanup behavior as `return`,
  but target the nearest enclosing scalar `while` exit or condition check and
  are rejected inside `foreach`/SPMD bodies.

Recoverable failures are represented with ordinary concrete enums. TypeLisp
does not expose generic `Option<T>` / `Result<T,E>` type syntax, generic
functions, traits, trait objects, vtables, or runtime type-erased dispatch
for recoverable errors. Reuse comes from module-emitting stdlib macros and
hand-written monomorphic concrete enums. The stdlib macros emit nominal enum
types and helper functions for the requested payload/error type keys.

The generated-family identity is a stable key, not a runtime type object:

- Absence-only family key: `stdlib.option.generated.<payload-type-key>`.
- Recoverable-error family key:
  `stdlib.result.generated.<success-type-key>.<error-type-key>`.
- Module-macro generated option/result keys include the macro identity and
  `type-key` arguments, so repeated imports of `(option T)` or `(result T E)`
  reuse the same concrete module and type.
- Display names are deterministic ASCII identifiers derived from those keys.
  Options expose module-relative names such as `option_i64.Option`,
  `option_i64.some`, `option_i64.none`, `option_i64.is-some?`,
  `option_i64.value-or`, and `option_i64.map`; results expose
  `result_i64_string.Result`, `result_i64_string.ok`, `result_i64_string.err`,
  `result_i64_string.is-ok?`, `result_i64_string.value-or`, and
  `result_i64_string.map`.

Where no stdlib module macro is available, hand-written monomorphic enums are
the source equivalent. Use `Maybe*` or `Option*` names for absence-only APIs
and `Result*` names for APIs that distinguish success from an error value.
Matches must be exhaustive; omitted variants are rejected by the type
checker.

```lisp test=compile name=monomorphic-option-result
(import stdlib.str_cat)
(import stdlib.string)

(defenum MaybeI64
  (NoneI64)
  (SomeI64 i64))

(defenum ResultI64
  (OkI64 i64)
  (ErrI64 String))

(define (find-answer [name : String]) : MaybeI64
  (if (string.eq name "answer")
    (SomeI64 42)
    NoneI64))

(define (read-small [text : String]) : ResultI64
  (if (string.eq text "7")
    (OkI64 7)
    (ErrI64 (str_cat.str-cat "bad: " text))))

(define (maybe-score [m : MaybeI64]) : i64
  (match m
    [(SomeI64 value) value]
    [(NoneI64) 0]))

(define (result-score [r : ResultI64]) : i64
  (match r
    [(OkI64 value) value]
    [(ErrI64 message) (string.string-length message)]))

(define (main) : i64
  (+ (maybe-score (find-answer "answer"))
     (result-score (read-small "no"))))
```

Propagation uses the Lisp-shaped `(try expr)` form. It is analogous to Rust
`?` or Zig `try`, but it operates on concrete option/result families rather
than generic traits or implicit conversions. A convention-compatible concrete
family is a concrete enum with exactly two variants: an `Ok*` variant and an
`Err*` variant with exactly one payload (result-like), or a `Some*` variant
with one payload and a `None*` variant with none (option-like). The `Ok*`
variant of a `try` operand has at most one payload, since that payload is the
value `try` yields.

- For a recoverable-error result, `(try expr)` evaluates `expr` once. On the
  success variant it unwraps and yields the success payload, or `unit` when
  the `Ok*` variant has no payload. On the error variant it returns from the
  enclosing function with that function's `Err*` variant carrying the same
  error payload. Like `return`, the early exit runs the active `with`
  cleanups and `with-arena` resets first.
- For an absence-only option, `(try expr)` unwraps `Some`/`Some*` and returns
  the enclosing compatible `None`/`None*` on absence.
- Two result-like families are compatible when their `Err*` payload types are
  equal; the families themselves may differ. A function returning a
  `ResultBool` with an `ErrBool String` variant can `(try ...)` a
  `ResultI64` with an `ErrI64 String` variant. The enclosing family is only
  built through its `Err*` variant, so its `Ok*` variant may carry any
  payloads or none. Any two option-like families are compatible. The error
  payload is passed on unchanged: there is no trait-like `From` conversion of
  the payload and no implicit option-to-result conversion; those are written
  as explicit helper functions or matches.
- `(try expr)` is valid only inside an enclosing function whose return type
  is a compatible generated family or convention-compatible concrete family.
- `(try expr)` is rejected inside `foreach`/SPMD bodies because its
  error/absence path exits the enclosing function.
- `(try expr)` is rejected when `expr` is not a result/option family, when
  the enclosing function is not result/option-producing, or when the
  error/absence family is incompatible.

```lisp test=ignore name=result-try-success reason="illustrative try-propagation example"
(import stdlib.str_cat)
(import stdlib.string)

(defenum ResultI64
  (OkI64 i64)
  (ErrI64 String))

(define (read-small [text : String]) : ResultI64
  (if (string.eq text "7")
    (OkI64 7)
    (ErrI64 (str_cat.str-cat "bad: " text))))

(define (read-plus-one [text : String]) : ResultI64
  (let [value : i64 (try (read-small text))]
    (OkI64 (+ value 1))))
```

The three families below share the `String` error payload, so each `try`
propagates into `RangeResult`. `CheckResult` has a payload-free `Ok*`
variant, so its `try` yields `unit`.

```lisp test=compile name=result-try-cross-family
(import stdlib.string)

(defenum ParseResult
  (OkParse i64)
  (ErrParse String))

(defenum CheckResult
  (OkCheck)
  (ErrCheck String))

(defenum RangeResult
  (OkRange bool)
  (ErrRange String))

(define (parse [text : String]) : ParseResult
  (if (string.eq text "7")
    (OkParse 7)
    (ErrParse "not a number")))

(define (check-small [n : i64]) : CheckResult
  (if (< n 10)
    OkCheck
    (ErrCheck "too large")))

(define (positive-small [text : String]) : RangeResult
  (let
    [n : i64 (try (parse text))]
    (begin
      (try (check-small n))
      (OkRange (> n 0)))))

(define (main) : i64
  (match (positive-small "7")
    [(OkRange positive)
      (if positive
        1
        0)]
    [(ErrRange message) (string.string-length message)]))
```

Propagation into an incompatible family is rejected: a function returning a
`ResultBool` with an `ErrBool bool` error variant cannot `(try ...)` a
`ResultI64` whose error variant carries a `String`.

Panic remains separate from recoverable results: it aborts instead of
producing an error variant, and — because of its `never` type — a panicking
branch can still inhabit an `if` or `match` whose other branches produce a
result value.

---

## 10. CLI

```
Synopsis:
  typelisp - A typed Lisp/Scheme dialect with x86_64 backend

Usage:
  typelisp <command> [options]
  typelisp <command> --help

Commands:
  typelisp build          Build a source file or package artifact
  typelisp check          Type check a source file or package
  typelisp clean          Remove build artifacts
  typelisp compile        Generate assembly or IR
  typelisp doc            Generate documentation or run doc tests
  typelisp expand         Show the checked expansion of a macro invocation
  typelisp explain        Explain a diagnostic code
  typelisp fetch          Fetch package dependency sources without compiling
  typelisp fmt            Format source files or a package
  typelisp init           Scaffold a package in the current directory
  typelisp inspect        Inspect a TypeLisp comptime image
  typelisp lint           Lint source files or a package
  typelisp lsp            Start stdio LSP diagnostics server
  typelisp new            Scaffold a new package directory
  typelisp repl           Start minimal stdio REPL
  typelisp run            Compile, link, and run a source file or package
  typelisp test           Run or check inline tests

Global Options:
  --help, -h                     Show root or command help
  --version                      Show the compiler build git hash and date

Common Command Options:
  --target <target>              linux-x86_64 or windows-x86_64
  --backend-mode <mode>          scalar, sse2, avx2, or avx512
  --manifest-path <file>         Package manifest path
  --stdlib-root <dir>            Search root for stdlib/... imports
  --max-errors <n>               Errors reported per compiled root before
                                 stopping (1 to 1000000; default 50)
  --opt-level <0|1|2|s>|-Os            Select optimizer level
  --debug, -g                    Emit source line and unwind debug information
  --backtrace                    Alias for --debug (includes fatal-backtrace metadata)
  --cfg <name>                   Enable a compile-time cfg predicate name

Environment:
  TYPELISP_STDLIB_ROOT           Optional fallback root before embedded stdlib
  TYPELISP_BACKTRACE             off, short, or full for backtrace-enabled binaries
  TYPELISP_REMAP_PATH_PREFIX     FROM=TO mapping for debug and fatal-site paths

Selected Command Forms:
  typelisp compile <file.tl> [-o <file>] [--emit-ir] [--pic | --no-entry]
  typelisp compile --batch <input-output-list> [--no-entry]
  typelisp compile --batch <artifact-list> --windows-coff-plan <result-plan> --target windows-x86_64
  typelisp build <file.tl> [-o <exe>] [--cfg <name>...]
  typelisp build [--manifest-path <typelisp.pkg>] [--profile dev|release] [--locked|--offline|--frozen|--update-lock] [--cfg <name>...]
  typelisp run <file.tl> [--cfg <name>...] [-- <args>...]
  typelisp run [--manifest-path <typelisp.pkg>] [--profile dev|release] [--locked|--offline|--frozen|--update-lock] [--cfg <name>...] [-- <args>...]
  typelisp fmt [<file.tl>...] [--check]
  typelisp lint [<file.tl>...] [--check | --baseline <file> | --generate-baseline <file>] [--format <rich|flat>] [--deprecated-string-concat] [--redundant-function-name] [--redundant-begin] [--manual-result-propagation] [--prefer-dotted-field] [--name-case] [--manifest-path <typelisp.pkg>] [--target <target>] [--cfg <name>...]
  typelisp test [<file.tl>] [--check]
  typelisp inspect <file.tlci>
```

`typelisp <command> --help` is the source of truth for command-specific usage
forms. `--version` prints the compiler build git hash and date.

### Command defaults

The host target is `linux-x86_64` for the Linux compiler and
`windows-x86_64` for the Windows compiler. The target selects the aliases
listed in §4.4.9. The table gives the effective settings when no override is
supplied. A dash means that the command does not apply that setting.

| Command | Target | Optimization | Backend | Debug | Active cfgs |
| --- | --- | --- | --- | --- | --- |
| `compile` (assembly or IR, including batch) | Host | 1 | SSE2 | Off | Target aliases |
| `compile --emit-tli` | Host | — | — | — | Target aliases |
| `build`, `run` (source file) | Host | 1 | SSE2 | Off | Target aliases |
| `build`, `run` (package) | Host | 0 (dev profile) | SSE2 | Off | Target aliases |
| `test` (source file or batch) | Host | 1 | SSE2 | Off | Target aliases and `test` while checking or compiling tests |
| `test` (package) | Host | 0 (dev profile) | SSE2 | Off | Target aliases and `test` while checking or compiling tests |
| `check` (source file, package or batch) | Host | — | — | — | Target aliases |
| `lint` (source files or package) | Host | — | — | — | Target aliases |
| `expand` | Host | — | — | — | Target aliases |
| `lsp` | Host | — | — | — | Target aliases |
| `repl` | Host | 1 | Scalar | Off | Target aliases |
| `doc --test` | Host | 1 for runnable examples | Scalar for runnable examples | Off for runnable examples | Target aliases |
| `doc --load`, `doc <input.tl> -o <output.md>` | Host | — | — | — | Target aliases |
| Other documentation rendering, `fmt` | — | — | — | — | — |
| `inspect sysroot` | Host | — | — | — | — |
| `clean`, `explain`, `init`, `inspect <file>`, `new` | — | — | — | — | — |

There are no user-supplied cfg names by default. The `compiler-backtrace`
predicate is enabled by debug selection in commands that emit debug info.
Package commands that select a profile default to dev. The release profile
selects optimization level 2 for package builds, runs, and tests. Package
`check`, `lint`, and `doc --test` use the selected profile for dependency
artifacts. An explicit optimization level overrides the profile's level where
supported. Selecting size optimization (`-Os` or `--opt-level s`) selects
scalar emission unless a backend mode is explicit.

Where supported, `--target` overrides the host and selects the corresponding
target aliases. For example, `typelisp compile main.tl --target linux-x86_64`
emits Linux assembly on either host. LSP overrides are sent as `target` and
`cfg` in `initializationOptions.typelisp` (or directly in
`initializationOptions`).

Shared compile options use the same value validation and diagnostic wording
wherever a command accepts them. `--target`, `--backend-mode`, `--opt-level`
and debug selection are singletons; `--debug`, `-g` and `--backtrace` select
the same option, so combining them is a duplicate. `--cfg` and `--stdlib-root`
are repeatable and require nonempty values. Source `build` and package
`build`/`run` carry cfg names through preflight, dependency workers and compilation.
`fmt` validates target/cfg/root arguments but retains every CST branch and
does not load imports. `lsp` rejects unrecognized command-line arguments.

`compile -o <file>` writes assembly or IR to the given path, `--emit-ir`
emits the lowered and optimized IR instead of assembly, `--pic` emits
runtime-free no-entry PIC assembly plus a `<output>.fixups` file, `--no-entry`
emits ordinary library assembly with no program entry point (the form for a
module without `main`), and `--batch <file>` reads `input|output` pairs and
compiles them in one compiler process; with a batch, `--no-entry` applies to
every entry.

With `--windows-coff-plan <result-plan>` and
`--target windows-x86_64`, batch input rows use
`input|object|assembly[|force-assembly]`. The compiler emits final Windows
assembly once per row. An automatic row with an entry point assembles that
text in-process into the requested COFF object. `force-assembly` and
`--no-entry` select the assembly output path.

After every row succeeds, the compiler writes
`source|kind|path|reason|archive` result rows in input order. `kind` is
`coff-object` or `assembly`. An object uses reason `none`, a forced row
uses `forced-assembly`, and an automatic no-entry row uses
`missing-entry-symbol`. `archive` is `stdlib-archive` when lowering used
the prebuilt stdlib, so the linker must include the sysroot `libstdlib.a`.
Other rows use `none`. Each row is loaded, checked, lowered, and optimized
once. A compile, assembly, or file-write error aborts the batch before it
publishes the result plan.

A compiler built with `--cfg compile-profile` additionally writes
`compile-batch-profile` rows to stderr at stable per-entry boundaries: entry
start, emission complete, owned-pool replacement/release, intern/session
cleanup, lower-arena cleanup, and scratch destruction/steady state. Rows use a
zero-based ordinal rather than a host path and report interval elapsed time,
allocation total, live, and peak-live deltas, followed by absolute live bytes
and drift from entry zero's starting live-byte baseline. The absolute fields
make cross-entry retention visible without reconstructing interval rows.
Normal compiler builds emit no such rows and produce byte-identical assembly.
The measurement harnesses keep the ordinal-to-input mapping separately.

The same build emits `compile-profile-lifetime` rows for `load.complete`,
`load.handoff`, `macro.pre-detach`, and `macro.lower-handoff`. Each row has
`boundary|owner|lifetime|cumulative_alloc_bytes|retained_live_bytes|peak_delta_bytes`.
Load owners distinguish input payload detail, frontend/read/parse transfer,
token scan scratch, reader origin storage, parsed AST pools, loader-session
surface state, and intern storage. Macro owners distinguish the enclosing
session, job-owned registries/caches, the scoped-environment index,
lower-handoff AST pools, live
and retired symbol registries, expansion scratch, and active/retired generation
pools. Owner rows are exclusive except `input-bytes`, whose `payload-detail`
lifetime identifies it as a logical subset of frontend storage. Exclusive
owners plus the signed `remainder|unattributed` row equal the `total` retained
row exactly; the checked fixture requires at least 90% attribution. Rendering
uses scratch storage after taking the boundary snapshot, so telemetry does not
retain itself. Cumulative and peak fields repeat on every owner row to keep
each row independently useful. Peak is the serial process-wide compile
high-water mark; simultaneous per-job peak attribution remains tracked by
#4959.

The same build emits a deterministic `compile-profile|intern.*` storage block
after the existing interning activity rows. It reports source/generated record
live counts and capacities, source/canonical-map occupancy and capacities,
total/maximum probe depth, resize counts, and reserved payload bytes for the
nine record columns and each two-column map. For each logical lookup or insert,
probe depth counts every inspected bucket, including the terminal hit or empty
bucket; reset/rebuild maintenance is excluded. Reserved bytes exclude the fixed
dynamic-array headers. The current fixed tables report zero resizes; the row
names and order remain stable when independently growable storage replaces them.

`compile --profile-allocations` emits `compile-allocation-profile` owner rows
without changing generated output. Batch rows name the saved entry scratch
owner before and after state release, the process entry owner before release,
and the surviving `batch-compat-reset` owner at steady state. Post-emission
compatibility globals are rebuilt in that rotating owner: entry N remains live
through entry N+1 preflight, then is destroyed only after every compatibility
surface has been republished. This bounds reset residency to one entry rather
than retaining every manifest entry in the process arena.

`build --profile dev|release` selects the package build profile (default
`dev`), `--release` aliases `--profile release`, and
`--manifest-path <file>` uses an explicit package manifest (default: the
nearest `typelisp.pkg` upward). `--locked` requires a matching
`typelisp.lock` and does not rewrite it; `--update-lock` refreshes remote
pins and transactionally commits changed canonical lock bytes; `--offline`
runs no remote Git operation; `--frozen` is `--locked` and `--offline` with an
unchanged package cache (section 4.6). The package-policy flags are valid only
for package commands. `--opt-level <0|1|2|s>` selects the
optimizer level. `-Os` selects size optimization and is equivalent to
`--opt-level s`. For package builds an explicit level overrides the profile
default (release `2`, dev `0`).
Source-file `build` and `run` accept `--link-lib <name>` (link a named
native library), `--link-search <dir>` (linker search directory), and
`--link-arg <arg>` (raw linker argument).

`fmt --check` reports files that would change without writing them and
prints each file's unified diff (three context lines) to stderr. The diff
headers name `a/<path>` and `b/<path>`; a path containing a control byte,
DEL, `"`, or `\` is written in Git's C-style quotes, for example
`--- "a/dir\\x.tl"`.
`lint --check` exits non-zero when lint findings are present. Without
explicit files, `fmt` and `lint` default to the nearest `typelisp.pkg`
upward, and package lint discovers sources from that manifest. Dead-code
lint keeps all library top-level declarations as API roots and reports
unreachable binary-package declarations from entry/test/generated roots.
Default lint reports `raw-arena-op` for call expressions that name
`tl_arena_set`, `tl_arena_destroy`, `tl_region_reset`, or their unsafe
`arena.set!`, `arena.destroy`, and `arena.rewind` wrappers outside the
checked-in audited module allowlist. Identifier text in comments and string
literals is not a call and does not trigger the rule. Prefer `in-arena`,
`with-scratch`, `with-arena`, `rewind-safe!`, or `destroy-safe!` in new code.
Opt-in rules: `--deprecated-string-concat` (deprecated concat primitives),
`--redundant-function-name` (redundant module-prefix names),
`--redundant-begin` (a `begin` of two or more forms, none of them a `cfg`
form, written as a body form of a position that already takes a body
sequence, with a machine-applicable fix
that splices its forms into that body; under `when`, `unless` and `while`,
whose body forms must each be `unit`, it reports only when the forms the
splice exposes are syntactically `unit`), and
`--prefer-dotted-field` is a deprecated no-op retained for CLI compatibility
now that dotted field projection is the only public spelling.
Default `warn` rules include `covered-match-arm` (an arm that earlier arms
together already cover, from the checked typecheck's enum facts),
`noncanonical-boolean-expression` (`(not (= a b))`, `(not (!= a b))`,
`(if c true false)` and `(if c false true)` written with the core operators,
with an evaluation-preserving machine-applicable replacement unless the
replaced text holds a comment), and `identical-if-branches` (an `if` whose
branches are structurally identical; no edit, because the condition is still
evaluated), and `redundant-reborrow` (a call argument `(& r)` or `(&mut r)`
where `r` is already a reference of the needed kind and the call, of a
declared function or a function value, reborrows a bare `r`; from the checked
typecheck, outside top-level forms that hold a `cfg` form, when every check
of the call agrees, with a machine-applicable
edit that passes `r`). Each is suppressible with `;; lint-allow: <rule-id>` or a project
`(lint (rule <rule-id> allow))`. `lint --baseline <file>` grandfathers
recorded findings by a portable identity; the repository's own gate keeps its
remaining debt in per-source shards under `scripts/typelisp-source-lint-baseline.d/`.
`--name-case` enables four independently suppressible rules:
`global-name-case` for kebab-case top-level values,
`function-name-case` for kebab-case functions, dispatch functions, and macros,
`local-name-case` for kebab-case parameters and local binders, and
`type-name-case` for UpperCamelCase struct/enum declarations. Terminal `?`/`!`
and `->` conversion spellings are valid kebab syntax, and numeric segments are
accepted after the initial letter. Macro operands declared as `type` use
descriptive kebab-case; one-letter type variables may instead use conventional
uppercase spellings such as `T`. One leading `_` is accepted for intentionally
unused parameters and locals, including type operands. Symbolic names without
ASCII letters are exempt. Externs, imports/aliases, fields, variants, lifetimes,
tests, and labels are outside this staged rule.

The lint registry assigns every rule a default `allow`, `warn`, `deny`, or
`forbid` level and membership in one or more of the initial `correctness`,
`style`, `complexity`, `performance`, `unsafe`, `compatibility`, and
`future-incompatibility` groups. Typed policy inputs resolve in the fixed order
built-in, project, target/profile, CLI, module/item, then local. Within one
layer, group assignments are applied before individual-rule assignments, and
an effective `forbid` cannot be lowered. The staged CLI switches above map to
at-least-`warn` policy floors (`--name-case` maps to all four name-case rules),
while `--check` remains the separate compatibility enforcement switch.

`test` runs inline `(test ...)` declarations. `test --check` type-checks the
generated inline test harnesses without assembling or running them, and
`test --check --batch <inputs.txt>` checks newline-separated input paths in
one process. `test --filter <substring>` selects inline-test names and package
integration paths containing the substring; `test --exact <name>` selects a
complete name or normalized integration path instead. `test --list` lists
selected tests with run/ignored/slow state. `--include-ignored` and
`--include-slow` enable annotated tests, repeatable `--cfg <name>` values add to
the automatic test/target cfg set, and `--shuffle [--seed <u64>]` prints a
replayable selection seed. `test` defaults to the host target unless `--target
<target>` is supplied.

`doc` generates an offline HTML site at `target/doc/index.html` for the nearest
package; `-o <out.md>` selects the compatible single-file Markdown form,
`--open` opens the generated HTML index when supported, and `--no-deps` limits
generation to the root package.
`doc --test` checks TypeLisp fenced examples in documentation files, with
`--batch <inputs.txt>` reading a newline-separated input list; `doc --html`
renders HTML documentation. `clean` removes build artifacts for a source
file or package; `--dry-run` lists artifacts without deleting them. `new`
and `init` scaffold a package, in a new directory and in the current
directory respectively; `--lib` scaffolds a static library package. `check`
type-checks a source file or package. `lsp` starts the stdio LSP
diagnostics server.

For source-file builds, the default executable path is the source path with
the `.tl` extension removed on Linux and with `.exe` on Windows. Source-file
`build` does not run the executable. The package build form writes the
artifact selected by `typelisp.pkg`'s `kind` field and a metadata-only
`<package-name>.tlci` image for macro-free packages, or a code-bearing host
image with compiled supported transformer entries (templates, literals,
computed ifs, folds) and explicit fallback shells for unsupported bodies in
the same profile directory. `inspect` validates and
renders `.tlci` files without executing or loading contained code.

TypeLisp's native build/run assembles ELF objects for Linux and COFF objects
for Windows. Linux links with `ld`. Windows links with a COFF linker,
uses the freestanding `_tl_start` entry, and emits a console `.exe`.

`typelisp repl` supports `.help`, `.type <expr>`, `.load <file>`, and `.exit`.
Top-level declarations are remembered for later commands. `.load` reads a
source file, checks its declarations together with the current session, and
commits them only when the combined session is valid. `.type` parses and
typechecks the expression against the current session and prints the
inferred type without compiling or running native code. Bare expressions are
typechecked against the current session, compiled into a scratch `main`, run
through the source build/run path, and discarded without becoming session
declarations. Scalar results are printed directly. Struct, enum, tuple, and
fixed-array results are evaluated and use the explicit `<value: Type>` fallback
until runtime aggregate reflection is available. A rejected input reports
ordinary diagnostics, each with its code and quoted source line, located in
what was entered: `<repl>:line:col` counted from the input's first line, or the
loaded file's own path, line and column for `.load`.

---

## 11. ABI reference

### 11.1 Calling convention (System V AMD64)

| Argument index | Integer register | Float register |
|----------------|------------------|----------------|
| 1st | `%rdi` | `%xmm0` |
| 2nd | `%rsi` | `%xmm1` |
| 3rd | `%rdx` | `%xmm2` |
| 4th | `%rcx` | `%xmm3` |
| 5th | `%r8` | `%xmm4` |
| 6th | `%r9` | `%xmm5` |
| 7th | Stack (8-byte aligned) | `%xmm6` |
| 8th | Stack (8-byte aligned) | `%xmm7` |
| 9th+ | Stack (8-byte aligned) | Stack |

- Integer and float arguments consume **independent** register sequences.
- Scalar `f64` and `f32` both use the float (`%xmm`) registers: `f64` moves with
  `movsd`, `f32` with single-precision `movss`.
- Return value: `%rax` (integer), `%xmm0` (float, `f64` or `f32`).
- **Internal structural values.** Every non-empty finite Tuple or fixed
  `(Array T N)` has an inline representation laid out recursively with the
  natural alignment of each element. The TypeLisp internal ABI classifies a
  structural value of size at most 16 bytes one eightbyte at a time: an
  eightbyte containing only floating leaves is `SSE`; all other eightbytes are
  `INTEGER`. Nested tuples and arrays contribute their leaves recursively, so
  a value may have one `INTEGER` and one `SSE` eightbyte. Parameters consume
  the independent integer and SSE register banks shown above. If either bank
  cannot allocate every eightbyte required by one aggregate, register
  allocation is rolled back for that aggregate and the complete value falls
  back to the normal stack argument area; an aggregate is never split between
  registers and stack.
  Structural returns use the corresponding result-bank cursors independently:
  INTEGER eightbytes use `%rax` then `%rdx`, while SSE eightbytes use `%xmm0`
  then `%xmm1`; thus a mixed INTEGER/SSE result uses `%rax` and `%xmm0`. A
  value larger than 16 bytes is `MEMORY`: its parameter is passed in the stack
  argument area and its return uses a leading caller-owned sret pointer; the
  callee returns that pointer in `%rax`.
- **Internal hidden results.** One hidden-result convention serves every
  MEMORY-class internal result, nominal or structural: a Tuple or fixed array
  larger than 16 bytes, and an inline struct or enum that is not
  register-resident. The caller reserves the result storage in its own frame
  and passes its address as the first integer argument (`%rdi`), before every
  source argument; a closure body receives it immediately after `__tl_env`.
  The callee writes its result there on every return path, `try` early exits
  included, and returns the same pointer in `%rax` (physical result `u64`).
  Equal-layout struct and tuple results therefore have identical parameter
  order and return transport. Direct calls, closures, indirect calls, dispatch
  thunks, and tail calls use the same position; a tail call forwards the
  caller's own slot. Global initializer functions (`__global_init_*`) are
  invoked only by startup code, which passes a memory-class global's own
  inline cell as the hidden result pointer (section 7.5).
  C `extern` declarations, `CFunc` calls, and C exports use the platform C ABI
  instead.
- Structural values are copied shallowly by representation. Passing or
  returning one never inserts an implicit clone, destructor, or drop.
- Empty tuples and zero-sized fixed arrays are rejected in internal parameter
  and return positions with the stable target-specific, source-located lower
  diagnostic: they have no transport representation. This rule concerns only
  the TypeLisp internal ABI; it does not broaden or change extern C aggregate
  eligibility or contracts.
- Internal TypeLisp borrowed Slice references use two consecutive integer
  argument words, data pointer then signed `i64` length. A first Slice occupies
  `%rdi`/`%rsi`; a Slice return uses `%rax`/`%rdx` in that order. This is an
  internal TypeLisp rule only and does not authorize borrowed Slice parameters
  in C `extern` declarations.
- Callee-saved: `%rbx`, `%rbp`, `%r12-%r15`.
- Stack aligned to 16 bytes before `call`.

### 11.2 Calling convention (Windows x64)

| Argument index | Integer register | Float register |
|----------------|------------------|----------------|
| 1st | `%rcx` | `%xmm0` |
| 2nd | `%rdx` | `%xmm1` |
| 3rd | `%r8` | `%xmm2` |
| 4th | `%r9` | `%xmm3` |
| 5th | `%rsi` | `%xmm4` |
| 6th | `%rdi` | `%xmm5` |
| 7th+ | Stack after 32-byte shadow space | Stack after 32-byte shadow space |

This table describes TypeLisp **Internal** calls. Integer and float arguments
share the six positional register slots. C externs, `CFunc` calls, varargs and
raw C exports retain the Win64 **Platform** convention: four shared register
slots, with the fifth and later arguments on the stack after shadow space.

- Internal caller-saved GP registers are `%rax`, `%rcx`, `%rdx`, `%r8`–`%r11`,
  `%rsi` and `%rdi`. Callee-saved GP registers are `%rbx`, `%rbp`, `%r12`–`%r15`.
  `%xmm6`–`%xmm15` remain callee-saved under both conventions.
- A declared C export has a distinct Platform entry and Internal body. The C
  entry preserves `%rsi`/`%rdi`, forwards stack arguments to their Internal
  positions, and describes its frame and saves in SEH unwind information.
  Entries with at most four lowered physical words may tail-enter a shared
  object-local bridge; their raw leaf changes no stack state, and the shared
  bridge owns the preservation frame and unwind record.
  Direct TypeLisp and package calls use the Internal body. TypeLisp package
  exports retain Internal for both their entry and body. The reserved raw
  atomic/volatile helper leaves may share entry bytes: they use at most three
  common GP argument slots, do not adjust the stack, and leave `%rsi`/`%rdi`
  untouched under both conventions.
- Scalar `f64` and `f32` both use the float (`%xmm`) registers: `f64` moves with
  `movsd`, `f32` with single-precision `movss`.
- Return value: `%rax` (integer), `%xmm0` (float, `f64` or `f32`).
- **Internal structural values.** Non-empty finite Tuple and fixed
  `(Array T N)` values use the same recursive, naturally aligned inline layout
  described above. A structural value of size 1, 2, 4, or 8 bytes is passed by
  value in the integer register/value transport (`%rcx`, `%rdx`, `%r8`, `%r9`,
  `%rsi`, `%rdi`, then the stack area). Every other parameter size
  is passed indirectly through a pointer to a private caller-created
  temporary. A return of 1, 2, 4, or 8 bytes uses `%rax`; every other
  structural return size uses a leading caller-owned sret pointer and returns
  that pointer in `%rax`.
- **Internal hidden results.** The System V rule above applies unchanged: a
  MEMORY-class nominal or structural result takes the caller-owned result
  pointer as the first integer argument (`%rcx`, or the slot after `__tl_env`
  for a closure body) and returns it in `%rax` as `u64`, on every call form
  including tail calls. Only the structural size classes differ by target.
- Structural values are copied shallowly by representation. Passing or
  returning one never inserts an implicit clone, destructor, or drop.
- Empty tuples and zero-sized fixed arrays are rejected in internal parameter
  and return positions with the stable target-specific, source-located lower
  diagnostic: they have no transport representation. This rule concerns only
  the TypeLisp internal ABI; it does not broaden or change extern C aggregate
  eligibility or contracts.
- Internal TypeLisp borrowed Slice references use two consecutive integer
  argument words, data pointer then signed `i64` length. A first Slice occupies
  `%rcx`/`%rdx`; a Slice return uses `%rax`/`%rdx` in that order. This is an
  internal TypeLisp rule only and does not authorize borrowed Slice parameters
  in C `extern` declarations.
- Internal TypeLisp calls reserve no shadow space (home area); their 7th and
  later stack arguments begin at `0(%rsp)` at the call site (`16(%rbp)` in the
  callee). Platform calls (C/Win32 `extern` and C function pointers) retain the
  32-byte Win64 shadow space.
- Windows executables define user `main` and use the compiler-owned freestanding
  `_tl_start` image entry, linked with `/ENTRY:_tl_start` and `/NODEFAULTLIB`.
  The runtime's platform import libraries are `kernel32.lib` and `ntdll.lib`.
  Section 6.2 defines argv construction, the main fiber stack, and termination.

**C export pointer results.** `typelisp header` admits a C export with a raw
pointer result only when the unoptimized lowering proves the pointer outlives
the call: every returned value is an unchanged, cast or offset caller pointer
parameter, image-lifetime static storage, or null. A stack address, a scratch
or runtime allocation, a foreign or indirect call result, an integer-derived
pointer, a pointer loaded from memory or an aggregate, a join of different
origins, or unclassified evidence is rejected at the export's declaration with
one deterministic witness and call chain. The proof establishes only that
TypeLisp did not return entry-local storage; the caller stays responsible for
the pointee's validity, bounds, lifetime and synchronization.

### 11.3 Data layout

Default TypeLisp aggregate layout is stable source metadata. Structs use
declaration-order inline storage with natural alignment. Enums use a TypeLisp
tagged-union layout: an 8-byte tag at offset 0 plus max-aligned payload
storage. Target C ABI call/return lowering is a separate backend contract.

| Type | Size | Alignment |
|------|------|-----------|
| `i8`/`u8`/`bool`/`char` | 1 | 1 |
| `i16`/`u16` | 2 | 2 |
| `i32`/`u32`/`f32` | 4 | 4 |
| `i64`/`u64`/`f64`/func ptr | 8 | 8 |
| `(Ptr T)` / `(MutPtr T)` | 8 | 8 |
| `String`/`DynArray`/`Box`/ordinary references | 8 | 8 |
| Bare `(Slice T)` | unsized (no by-value layout) | — |
| `(& r (Slice T))` / `(&mut r (Slice T))` | 16 | 8 |
| Struct values | declaration-dependent | declaration-dependent |
| Enum values | declaration-dependent | declaration-dependent |

- Structs: sequential layout with natural alignment per field. There is no
  padding minimization; fields are placed in declaration order.
- Enums: tag word (8 bytes) plus max payload storage. Each variant payload is
  laid out from offset 8 using natural alignment for each payload position.
- `String` and private dynamic-buffer source values are handle-sized in
  this layout; their backing storage is larger implementation-owned data.
- Ordinary references remain one pointer word (8/8). A borrowed Slice
  reference is two words, pointer first and signed `i64` length second (16/8),
  while bare `(Slice T)` has no runtime by-value layout.
- An implementation may carry aggregate values through pointer-shaped heap
  handles in positions not covered by layout queries. That carriage is an
  implementation detail and not part of the source layout contract.
- `(:repr c)` is accepted as struct compatibility/ABI-intent metadata and does
  not change default struct field offsets. Explicit `(:align N)` metadata on a
  `(:repr c)` struct or its fields raises offsets, alignment, and size exactly
  as section 3.5.3 specifies. Backend extern lowering validates target C ABI
  aggregate classes separately.

---

## 12. Examples

### Hello world (factorial)

```lisp test=run name=factorial exit=0 stdout="Hello, TypeLisp!\nfactorial(5) = 120\n"
(import stdlib.io)

(define (factorial [n : i64]) : i64
  (if (= n 0)
      1
      (* n (factorial (- n 1)))))

(define (main) : i64
  (let
    [result : i64 (factorial 5)]
    (begin
      (io.print-format "{}" "Hello, TypeLisp!\n")
      (io.print-format "{}" "factorial(5) = ")
      (io.println "{}" result)
      0)))  ; prints the greeting/result and exits successfully
```

### Enum with match

```lisp test=run name=enum-match exit=42 stdout=""
(defenum Color (Red i64) (Green i64) (Blue i64))

(define (color-value [c : Color]) : i64
  (match c
    [(Red v) v]
    [(Green v) (+ v 10)]
    [(Blue v) (+ v 20)]))

(define (main) : i64
  (color-value (Green 32)))  ; returns 42
```

### Struct

```lisp test=run name=struct-access exit=7 stdout=""
(defstruct Point (x i64) (y i64))

(define (main) : i64
  (let
    [p : Point (Point 3 4)]
    (+ p.x p.y)))  ; returns 7
```

### Fixed-size array

```lisp test=run name=fixed-array exit=30 stdout=""
(define (main) : i64
  (let
    [arr : (Array i64 2) (make-array i64 2)]
    (begin
      (set! (array-ref arr 0) 10)
      (set! (array-ref arr 1) 20)
      (if (= (length arr) 2)
        (+ (array-ref arr 0) (array-ref arr 1))
        1))))  ; returns 30
```

`(Array i64 2)` is a fixed array of two elements; `make-array` produces it with
every element initialized per section 5.12.1, `length` lowers to the constant
size, and `array-ref` reads and `set!` element writes are bounds-checked against
the compile-time length.

### String operations

```lisp test=run name=string-length exit=5 stdout=""
(import stdlib.string)

(define (main) : i64
  (let
    [s : String "hello"]
    (string.string-length s)))  ; returns 5
```

```lisp test=run name=formatted-output exit=0 stdout="hello\n"
(import stdlib.io)

(define (main) : i64
  (begin
    (io.println "{}" "hello")
    0))  ; prints hello + newline, returns 0
```

`format.args`, `format.format`, `format.write!`/`format.writeln!`, and the `io.print` /
`io.println` / `io.eprint` / `io.eprintln` family are the public
value-formatting conveniences. Their template argument is the same
Rust-style literal template accepted by `format.format`, including implicit,
indexed, named, and call-site-captured selections plus `{{` / `}}` escapes;
`print`/`eprint` write exactly the formatted text and the `*ln` forms perform
one additional newline write. A retained Arguments package may replace the
template-plus-values sequence for any String, writer, or stdio destination.
`print-format` remains a migration alias for
`print`. `print-error` remains the direct borrowed-text
diagnostic helper, and `stdout-write` / `stderr-write` remain the low-level
borrowed-byte output surface. All placeholder conversion, including the canonical
owner-module nominal display protocol specified in section 6.1, is therefore
identical between String, writer, stdout, and stderr targets.

### Extern call

```lisp test=run name=extern-tl-alloc exit=0 stdout=""
(extern (tl_alloc [arg0 : i64]) : u64)

(define (main) : i64
  (begin
    (tl_alloc 16)
    0))
```

### Raw pointer FFI sketch

```lisp test=ignore name=raw-pointer-ffi-sketch reason="requires an external pointer provider"
(extern (c-buffer) : (MutPtr u8))

(define (main) : i64
  (let
    [p : (MutPtr u8) (c-buffer)]
    (if (ptr-null? p)
      1
      (unsafe
        (begin
          (ptr-write! p 65)
          (cast (ptr-read p) : i64))))))
```

---

## 13. Grammar (informal)

```
program       ::= top-level*

top-level     ::= define-var
                | cfg-decl
                | define-func
                | unsafe-decl
                | dispatch-decl
                | defmacro
                | extern-decl
                | module-decl
                | import-decl
                | include-str-decl
                | include-str-comptime-decl
                | include-str-lzss-decl
                | include-bin-decl
                | defenum
                | defstruct
                | test-decl
                | module-macro-call

cfg-decl      ::= "(" "cfg" cfg-predicate top-level ")"
cfg-predicate ::= ident
                | "(" "all" cfg-predicate* ")"
                | "(" "any" cfg-predicate* ")"
                | "(" "not" cfg-predicate ")"
define-var    ::= "(" "define" ident [":" type] expr ")"
include-str-decl ::= "(" "include-str" ident string ")"
include-str-comptime-decl ::= "(" "include-str-comptime" ident string ")"
include-str-lzss-decl ::= "(" "include-str-lzss" ident string ")"
include-bin-decl ::= "(" "include-bin" ident string ")"
define-func   ::= "(" "define" "(" ident param* ")" [":" type] expr+ ")"
unsafe-decl   ::= "(" "unsafe" unsafe-decl-payload ")"
unsafe-decl-payload ::= define-func | extern-decl
dispatch-decl ::= "(" "defdispatch" ident dispatch-variant+ ")"
dispatch-variant ::= "(" dispatch-isa ident ")"
dispatch-isa  ::= "scalar" | "avx2" | "avx512"
defmacro      ::= "(" "defmacro" "(" ident macro-operand* ")" ":" macro-result-type expr+ ")"
macro-operand ::= "[" ident ":" type "]"
                | "[" ident ":" "type" macro-type-constraint "]"
                | "[" ident ":" type "..." "]"      ; final, or non-final ExprBindingClause
macro-type-constraint ::= "(" ":kind" macro-type-kind+ ")"
macro-type-kind ::= "i64" | "i32" | "i16" | "i8"
                  | "u64" | "u32" | "u16" | "u8"
                  | "f64" | "f32" | "bool" | "char"
                  | "string" | "unit" | "never"
                  | "array" | "dyn-array" | "box" | "function" | "c-function" | "tuple"
                  | "struct" | "enum" | "slice" | "str" | "ptr" | "mut-ptr"
                  | "ref" | "mut-ref" | "region" | "type-var"
macro-result-type ::= type
                    | "module"                      ; declaration-emitting macro
                    | "decls"                       ; declaration-splicing macro
extern-decl   ::= "(" "extern" ident extern-meta* ":" type ")"
                | "(" "extern" extern-head extern-meta* ":" type extern-meta* ")"
extern-head   ::= "(" ident extern-param* extern-varargs? ")"
extern-param  ::= "[" ident ":" type "]"
extern-varargs ::= "..."
                | "[" ident ":" "..." ident "]"
extern-meta   ::= "(" ":abi" "c" ")"
                | "(" ":symbol" string ")"
                | "(" ":link-lib" string ")"
                | "(" ":link-search" string ")"
                | "(" ":link-arg" string ")"
module-decl   ::= "(" "module" module-ident ")"
import-decl   ::= "(" "import" module-ident [item-suffix] [import-alias] ")"
                | "(" "import" macro-call [item-suffix] [import-alias] ")"
item-suffix   ::= ".*" | "." ident
import-alias  ::= "as" ident
defenum       ::= "(" "defenum" ident enum-meta* variant+ ")"
defstruct     ::= "(" "defstruct" ident struct-meta* field+ ")"
struct-meta   ::= "(" ":repr" "c" ")"
                | align-meta                        ; requires (:repr c)
                | aggregate-lifetime-meta
                | aggregate-cleanup-meta
enum-meta     ::= aggregate-lifetime-meta
                | aggregate-cleanup-meta
aggregate-lifetime-meta ::= "(" ":lifetimes" ident+ ")"
aggregate-cleanup-meta ::= "(" ":cleanup" ident ")"
test-decl     ::= "(" "test" ident expr+ ")"
module-macro-call ::= macro-call                    ; must resolve to a `: Decls` macro

param         ::= "[" ident ":" type "]"
field         ::= "(" ident type field-meta* ")"
field-meta    ::= "(" ":cleanup" ident ")"
                | "(" ":owned" ")"
                | align-meta                        ; (:repr c) struct fields only
align-meta    ::= "(" ":align" integer ")"          ; power of two, 1 through 4096
variant       ::= "(" ident variant-payload* ")"
variant-payload ::= type field-meta*               ; no align-meta

expr          ::= literal
                | ident
                | "(" "if" expr expr expr ")"
                | "(" "cond" cond-clause+ cond-else-clause ")"
                | "(" "when" expr expr+ ")"
                | "(" "unless" expr expr+ ")"
                | "(" "let" binding+ expr+ ")"
                | "(" "let" "[]" expr+ ")"
                | "(" "while" expr expr+ ")"
                | "(" "break" ")"
                | "(" "continue" ")"
                | "(" "begin" expr+ ")"
                | "(" "set!" borrow-place expr ")"
                | "(" "replace!" borrow-place expr ")"
                | "(" "ann" expr ":" type ")"
                | "(" "cast" expr ":" type ")"
                | "(" "match" expr match-arm+ ")"
                | "(" "for" for-binding+ expr+ ")"
                | "(" "foreach" foreach-clause expr ")"
                | "(" "cfg" cfg-predicate expr [expr] ")"
                | "(" "spmd-reduce" reduce-op foreach-clause expr expr ")"
                | "(" "spmd-scan" reduce-op scan-clause expr expr ")"
                | "(" "spmd-compact" compact-clause expr expr ")"
                | "(" "spmd-broadcast" expr expr ")"
                | "(" "spmd-shuffle" expr expr ")"
                | "(" "foreach-active" "[" ident ":" "i64" "]" expr+ ")"
                | "(" "lane-value" expr ")"
                | "(" spmd-lane-form ")"
                | "(" "lambda" "(" param* ")" [":" type] expr+ ")"
                | "(" "return" expr ")"
                | "(" "with-arena" ident expr+ ")"
                | "(" "with-escape" expr expr+ ")"
                | "(" "with-scratch" expr+ ")"
                | "(" "in-arena" expr expr+ ")"
                | "(" "with" "(" resource-binding* ")" expr+ ")"
                | borrow-expr
                | "(" "unsafe" expr+ ")"
                | "(" "ptr-null" ":" ptr-type ")"
                | "(" "ptr-null?" expr ")"
                | "(" "ptr-read" expr ")"
                | "(" "ptr-write!" expr expr ")"
                | "(" "ptr-offset" expr expr ")"
                | "(" "ptr-cast" expr ":" ptr-type ")"
                | "(" "ptr-addr-of" addr-of-place ")"
                | "(" "ptr->int" expr ")"
                | "(" "int->ptr" expr ":" ptr-type ")"
                | "(" "comptime" expr ")"
                | "(" "type" type ")"
                | "(" "size-of" expr ")"
                | "(" "align-of" expr ")"
                | "(" "offset-of" expr ident ")"
                | "(" expr call-operand* ")"  ; function or macro call

macro-call    ::= "(" qualified-name call-operand* ")"

call-operand  ::= expr
                | "[" expr expr+ "]"           ; macro-only ExprClause operand
                | "[" ident expr "]"           ; macro-only ExprBindingClause operand
                | "[" ident ":" type expr "]"  ; macro-only ExprBindingClause operand

cond-clause   ::= "[" expr expr+ "]"              ; implicit begin
cond-else-clause ::= "[" "else" expr+ "]"

borrow-expr   ::= "(" "&" borrow-place ")"
                | "(" "&" ident borrow-place ")"
                | "(" "&mut" borrow-place ")"
                | "(" "&mut" ident borrow-place ")"
borrow-place  ::= ident
                | "(" "tuple-ref" borrow-place integer ")"
                | "(" "array-ref" borrow-place expr ")"
                | "(" "deref" borrow-place ")"

;; A dotted field such as `p.x` is an `ident` in this grammar and becomes a
;; borrow-place when its leading segment resolves to local, parameter, or
;; ordinary global storage rather than an existing qualified value.

addr-of-place ::= ident
                | "(" "array-ref" addr-of-place expr ")"

;; `ptr-addr-of` is unsafe and narrower than `borrow-place`: the root `ident`
;; must resolve to a local, parameter, or ordinary global storage slot;
;; `array-ref` projections must be fixed-array elements; and temporaries,
;; tuple/box/enum projections, projections through reference roots, and
;; compatibility dynamic-array elements are rejected. Dotted-field sugar
;; follows the same storage-root rule.

binding       ::= "[" ident [":" type] expr "]"
resource-binding ::= "[" ident expr expr "]"  ; name init cleanup-fn
for-binding   ::= "[" ident [":" type] expr "]"
foreach-clause ::= "(" "[" ident ":" type expr expr "]" ")"
scan-clause   ::= "(" "[" ident ":" type expr expr "]"
                      "[" ident ":" type expr "]" ")"
compact-clause ::= "(" "[" ident ":" type expr expr "]"
                         "[" ident ":" type expr "]" ")"
reduce-op     ::= "sum" | "min" | "max" | "all" | "any"
spmd-lane-form ::= "program-index" | "program-count"
match-arm     ::= "[" pattern expr+ "]"           ; implicit begin
pattern       ::= "_"
                | literal
                | ident
                | "(" ident pattern* ")"

literal       ::= integer | float | bool | char | string | "unit"

type          ::= "i64" | "i32" | "i16" | "i8"
                | "u64" | "u32" | "u16" | "u8"
                | "f64" | "f32" | "bool" | "char" | "unit"
                | "String"
                | "str"                               ; borrowed referent only
                | "Expr" | "ExprList"               ; compile-time-only macro body values
                | "ExprClause" | "ExprClauseList"   ; macro-only bracket operand values
                | "ExprBindingClause" | "ExprBindingClauseList"
                | "(" "Tuple" type+ ")"
                | "(" "Array" type [integer] ")"
                | ptr-type
                | ref-type
                | macro-type
                | "(" "->" type+ ")"
                | "(" "in" ident type ")"              ; region-tagged (v1)
                | nominal-type

nominal-type  ::= ident                                ; zero-lifetime enum/struct
                | "(" ident lifetime-arg+ ")"          ; lifetime-only nominal use
lifetime-arg  ::= ident

ptr-type      ::= "(" "Ptr" type ")"
                | "(" "MutPtr" type ")"

ref-type      ::= "(" "&" ident type ")"
                | "(" "&mut" ident type ")"

macro-type    ::= "(" "macro" "(" macro-type-slot* ")" type ")"
macro-type-slot ::= type
                  | type "..."                         ; final, or non-final ExprBindingClause

module-ident  ::= ident ("." ident)*
qualified-name ::= ident | module-ident "." ident
ident         ::= [a-zA-Z_][a-zA-Z0-9_!?+-=*/<>:]*
integer       ::= [-]?[0-9]+
float         ::= [-]?[0-9]+\.[0-9]+
bool          ::= "true" | "false"
char          ::= "'" char-payload "'"
                | "'\\" char-escape "'"
char-payload  ::= any source character except "'" "\\" newline carriage-return
char-escape   ::= "n" | "t" | "r" | "0" | "\\" | "'"
string        ::= \"...\"
```

Import grammar constraints:

- A bare `module-ident` import binds the final-segment default alias and gives
  qualified access only.
- `.*` imports all visible top-level items unqualified and cannot combine with
  `as`.
- `.item` imports that single visible top-level item unqualified and may
  combine with `as` to rename the bound item.
- A whole-module `macro-call` import without `as alias`, `.*` or `.item`
  binds the generated module flat under the importer (see section 3.7). A
  flat import is this bare form only, not `.*`.
- `item-suffix` after a `macro-call` (`.*`, `.item`, `.item as alias`) is
  specified but not yet implemented; the parser currently accepts only an
  empty tail or `as alias` after a macro call (#11233).
- For named modules, item resolution uses the longest module prefix; a single
  remaining segment is the selected visible item. For macro-call imports, the
  parenthesized macro call is the module expression and an optional suffix
  selects items from its generated declarations.
- Multi-segment item paths and multi-item `:only` selected imports are
  reserved and rejected.
