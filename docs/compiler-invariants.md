# Compiler invariants and CLI

Start with the [architecture entry point](../docs/compiler-architecture.md).
This detailed guide records the implemented stage contracts and command surface.

This page describes the compiler pipeline and command-line surface. Run
`typelisp <command> --help` for the current option details.

## Architecture

Source string literal admission validates the completed unescaped bytes with
`stdlib.string_utf8`, before interning a string token. Compiler and strict
formatter share that boundary; formatter/LSP recovery retains raw spelling
for incomplete or malformed editing buffers. Diagnostic offsets translate
through escapes back to the original byte column. Runtime `include-str`
uses the same validator before constructing its generated literal and reports
the included file's failure byte. Binary, compressed and compiler-owned
comptime includes retain their raw-byte contracts. This does not impose a
UTF-8 invariant on runtime-created `String`, borrowed `str`, or `ByteBuf`.

Ownership (moves, borrows, lifetimes of loans, cleanup obligations) has one
authority, the [ownership IR](ownership-ir.md) (#8449): the type checker
records each body's typed occurrences, the normalizer builds the body's
ownership MIR from them, and the core certifies it; a body the core does not
certify is rejected.

```
Source (.tl)
    ↓  Lexer, reader → spanned s-expressions (lex.tl, read.tl)
    ↓  Parser       → AST
    ↓  Type Checker → Typed AST
    ↓  Lowerer      → IR (3-address code, basic blocks)
    ↓  Optimizer    → constant folding, GVN/CSE, copy propagation, DCE, LICM with loop preheaders, function inlining, strength reduction; opt-levels 2 and s add scalar register allocation
    ↓  Backend      → x86_64 assembly (.s)
    ↓  target tools → native executable
```

Lowering retains source binding types, including arena brands and lifetime
arguments, in its semantic `TcTypeEnv`. It reuses frozen checked let-binding
facts keyed by original declaration, enclosing body, binding ordinal, name and
initializer. The declaration map uses source module/name identity so pruning
cannot change the selected proof; ambiguous names require inference. These
proofs compare exact structural types, including allocation regions. A conflict
invalidates only the affected binding.
Semantic indexing requires complete facts and uses a cold declaration walk.
Lowering retains available facts without disabling trusted surface hydration.
Missing cached-prefix facts, inconsistent facts and generated dispatch bodies
use the shared let-binding rules for annotations and inferred values. The job
owns the retained payload arena through lowering and releases it on both success
and failure.
Closure capture loads retain the inherited semantic bindings and owner markers;
their slot types describe only runtime storage.
Lambda capture classification (the capture policy, the selected capture list
and a `let` initializer's capture class) reads the body as the node pool holds
it at that moment, never a root read earlier: typing rewrites a local dotted
place into its projection in place, and a capture can be named by such a place
alone. A Query classifies after the body's one typing. A Capture check derives
the capture list again after every body check; a changed list reruns the policy
and the body check once and must then hold still, or the lambda is rejected.
Two of those steps type a lambda body a second time: the Capture rerun, and a
Query `let` whose lambda initializer changes capture class under typing. The
second typing repeats nothing a user sees, because a typing of a body leaves
only these behind:

- Its result, a type or one diagnostic. The superseded typing's result is
  dropped with it (`check-retyped-closure-body-*` in
  `tests/cli/public-check.cases` count one diagnostic).
- The rewritten dotted places. The rewrite is idempotent.
- Nothing from macro expansion, which is not part of typing: the expansion pass
  replaces each call with a `MacroExpansion` node before the checked walk, and
  `macro-eval-transformer` is reached only from `macro-expand-call-unframed`,
  which no `tc-*` typing function calls.
- Nothing from compile-time evaluation beyond its result. Each typing that
  reaches a `(comptime ...)` expression (`tc-infer-comptime-type`) or a fixed
  array length (`tc-make-array-type`) evaluates it. Comptime code is pure
  (SPEC 3.7.1.1: no `unsafe`, `extern` or host I/O, and `set!` reaches only
  CTFE-local bindings), so it yields the same value or diagnostic each time.
- Unused-`unsafe` blocks and deferred global-effect queries, both keyed: a block
  by path and span (`tc-unused-unsafe-push`), a query by its call
  (`tc-global-effect-query-pending?`).
- The body's semantic-observer events, sent again. The first typing may stop
  partway through the body, so the second stays observed. The lint recorder
  keeps one fact per identity, as it must for a `let` lambda initializer, which
  `tc-selected-lambda-consuming?` types first, and for a body's SPMD form
  (`lint-retyped-closure-body-findings-once` in `tests/cli/public-lint.cases`).
- Inlay hints, appended one per record, each of which the LSP reports. The
  hints of the superseded typing are dropped before the second
  (`tc-inlay-hint-rewind!`).

The inline test `capture-retype-repeats-no-macro-run-or-inlay-hint`
(`src/compiler_check_tests.tl`) checks, for each second typing, that it
happened, ran no macro transformer and recorded no inlay hint of its own.
Physical IR storage types are derived separately with regions erased.
Semantic queries for operands and nested calls therefore receive the same
brands as the original checked binding. An `in-arena` body also retains its
source allocation region alongside the runtime restore marker.

Scalar integer bitwise folding normalizes both constants at the declared
`BinOp` operand width. A known constant's defining type must not truncate a
wider storage mask or discard the upper fields of a packed aggregate.

Encoded typechecker errors cross the
lowering boundary through the shared decoder, preserving the producer's code,
primary span, help and secondary labels.
The move checker matches expression payloads while retaining their source
views. Conflict primaries name the read, and retained move/invalidation facts
name the origin even under an unspanned synthetic function or lambda body.
The unspanned root of a normalized dotted field read is viewed at that read.
Fixed-array and Slice element reads through a reference are checked as
transfers independently of region escape: matching lifetimes do not give a
borrowed element an owner. The shared
move walker distinguishes value transfers, projection-place reads and explicit
result reads for borrows and canonical clone. Result reads follow conditional
arms, let and match bodies, sequence tails and projection receivers. Conditions,
initializers, scrutinees, sequence prefixes, indexes and stored/call/constructor
values retain ordinary transfers; data-pointer operands are place reads. One
callee classifier also drives clone's non-consuming AST adapter in the
borrow-conflict walk, which forwards the read through the same forms. Receiver classification
uses checked types, including reference-valued calls and projections.

Linux and Windows share one lowerer and one backend. Target choices live in
four places:
- the lowerer's target-aware C ABI shapes;
- the target policy (`compiler-backend-target-policy-new`) and its facts;
- the ABI tables in `compiler_abi.tl`;
- the platform runtime leaf modules (`compiler_backend_runtime_{linux,windows}.tl`).

Shared emission reads those facts and never tests the target itself.
[`scripts/check-codegen-target-dispatch.sh`](../scripts/check-codegen-target-dispatch.sh)
enforces the boundary; [`src/TESTING.md`](../src/TESTING.md) (*Cross-Target
Codegen Parity*) describes its rules.

`CompilerCallConvention` is independent of the target: every register, bank,
clobber, stack-placement, shadow-space and aggregate-classification query
receives `Internal` or `Platform`. Windows Internal calls have six positional
GP/float slots, with RSI/RDI volatile; Platform retains four slots and preserves
RSI/RDI. SysV facts coincide. IR
function bodies, closure descriptors and private SPMD calls use `Internal`; C
externs (including varargs), C function pointers and C store-result calls use
`Platform`. TypeLisp package externs retain `Internal`. Helpers the backend
emits in assembly (the allocator/arena/TLS core, profile shims and bulk memory
helpers, `compiler-builtin-backend-runtime-platform-id?`) and C-entered
trampolines retain their platform contract.

`compiler-reg-call-instr-convention` owns call-form classification. Program
indexing seeds its direct-name facts from extern ABI metadata for logical,
source and link identities, and by builtin id for every backend-emitted helper,
with or without an extern alias; function definitions take precedence over
both. These facts share the existing reset and suppression lifetime with
memory-transport facts. These are independent bits: a private by-value
TypeLisp parameter needs memory transport without selecting the platform ABI.
C exports retain `Platform` for their raw link entry, while their IR function
name uses `Internal`. Package metadata appends `$typelisp` to the validated C
identifier; the backend resolves this identity to a distinct body on Windows
and to the existing C symbol on SysV. Windows emits a C entry that saves RSI/RDI, forwards the actual lowered physical words
(including hidden sret and register groups). Up to four physical words need
no moves: a leaf entry tail-enters one object-local bridge via volatile R11;
that bridge owns the shadow area, RSI/RDI saves and SEH record. Wider entries
own their forwarding frame and unwind record. The emitter and assembler
share the same lowered-word admission and forwarding plan. SysV needs no
bridge or additional symbol because both conventions coincide. Reserved atomic and
volatile helper leaves share their raw C and Internal entry bytes on both
targets: their at-most-three GP slots coincide, their literal templates use
only common volatile registers, and Windows RSI/RDI stay untouched. TypeLisp exports use
`Internal` for both names. Inlined
atomic, volatile and TLS-arena operations read the same convention as their
argument setup. A closure entry adapter is entered with `Internal` and forwards
with its target's convention, so a C extern used as a function value receives
a `Platform` call. The allocator and both backend emission paths carry the
selected convention through argument preferences, marshalling, aggregate
classification and outgoing frame sizing. Incoming parameter and saved-register
facts use the function's `Internal` contract; caller-clobber allocation remains
conservative across the call family. `backend-call-conventions` pins
classification and fact lifetime, `backend-call-convention-facts-parity` checks
SysV parity, `backend-windows-internal-convention` checks register boundaries,
clobbers and mixed argument banks, and
`backend-call-convention-emission-sites` pins each emission site's convention.
Full bootstrap and cross-mode comparisons guard convergence. Windows thread
and macro trampolines preserve RSI/RDI for their C callers. TLCI host callbacks
use explicit C exports rather than Internal closure entries on Windows;
callback/host ABI version 3 rejects preceding images before invocation.
Package runtime input schema v2 invalidates old Windows Internal archives.

The freestanding Linux runtime installs a zeroed TLS mapping before global
initializers and at each native worker entry. FS:0 holds the mapping's thread
pointer; named TPOFF relocations locate the arena pointer, optional backtrace
bounds and one private storage word. `tl_thread_local_word_addr` exposes that
word through an unsafe native declaration. Its address belongs to the calling
thread, survives arena changes and must never escape to another thread.
The stdlib owns this word for the calling thread's private I/O error code.
A host-created thread calling into a Linux DSO uses the loader's zeroed
initial-exec slot. Reading or writing the status requires no TypeLisp thread
initialization. On Windows, the first status write allocates a process-lifetime
kernel32 TLS index and publishes it atomically. Reads before publication
return zero. The per-thread value carries the status directly. Allocation and
access preserve Win32 last-error and terminate the process on failure.

The Linux shared-object code model
([#8257](https://github.com/JoNil-Botta/typelisp/issues/8257)) makes an ELF
emission link with `-shared` into a DSO. It is the code-generation half of the
`cdylib` tracker [#8194](https://github.com/JoNil-Botta/typelisp/issues/8194).
A backend state flag selects it
(`compiler-backend-state-set-shared-object-code-model!`); its target policy
carries `shared-object`. Until a `cdylib` target exists
([#7481](https://github.com/JoNil-Botta/typelisp/issues/7481)), only tests
request it: `typelisp compile` sets the flag when
`TYPELISP_BACKEND_CODE_MODEL=shared-object`. The model differs from the
executable one as follows:

- **TLS is initial-exec.** An `@tpoff` access loads the variable's GOT offset
  (`@gottpoff`) and goes through `%fs:(reg)`, and the DSO carries
  `DF_STATIC_TLS`. A store borrows a scratch register, which
  `compiler-backend-shared-object-tls-scratch` names for each runtime helper
  that stores TLS. Generated code stores TLS only at a call site, where `%rax`
  is clobbered.
- **Nothing is exported.** Every `.globl` symbol is also `.hidden`.
- **Relocated constants move.** A read-only run that holds a relocated word
  moves to `.data.rel.ro`, and the backtrace table becomes writable. Pure
  bytes stay in `.rodata`. A relocated word left in `.text` is an error.
- **Externs go through the GOT.** A `.extern` read through `%rip` uses its GOT
  entry.
- **No entry.** There is no `_tl_start` and no startup template.
  `tl_shared_object_init` runs the global initializers, and absolute switch
  tables are off.
- **ELF serialization.** The final assembler resolves the shared-object dialect,
  including GOTTPOFF relocations and `.data.rel.ro`.
- **Windows refuses.** A Windows target refuses the request.

The rewrite runs on the final assembly, after the template catalog has checked
the runtime bytes it pins, so executable output is unchanged byte for byte.
[`scripts/verify-linux-shared-object-code-model.sh`](../scripts/verify-linux-shared-object-code-model.sh)
checks the raw-thread diagnostic for the pinned spawn cases and links the
remaining Linux integration programs as DSOs with `cc -shared` and `ld -shared`.
With `readelf`, it checks for:
- no text relocation;
- no local-exec TLS;
- `DF_STATIC_TLS` set;
- no defined dynamic symbol.

It then `dlopen`s a DSO and calls one export from two threads.

Limits:
- Whoever loads the DSO calls `tl_shared_object_init` once before any other
  TypeLisp code. The test's hand-written shim does this; #8260 owns the real
  lifecycle.
- Exports come from a hand-written shim until the export policy (#8263) lands.
- Program emission rejects reachable references to `tl_thread_init`, including
  aliases and function values. This initializer installs its own FS base
  ([#8762](https://github.com/JoNil-Botta/typelisp/issues/8762)).

`compiler_module_name.tl` owns the complete dotted import-name contract used by
both the parser and LSP: nonempty components, no path separators or colon, and
no final `.tl` suffix. It preserves the existing byte-level name predicate;
source tokenization still belongs to the lexer. The LSP classifies incomplete
editor prefixes separately and resolves only complete names at token boundaries,
so an unsupported byte cannot turn an invalid operand into a valid prefix.

Safe byte-range construction validates public representation before producing a
borrowed view or using a raw destination. `ByteBuf` views prove its live length
lies within the backing array; appends prove the destination extent after
reservation. Cleanup-owning generated vectors prove the live prefix fits both
slot and liveness arrays before replacement can clean or write an element.
Wire-buffer growth validates the old live view before allocating replacement
storage; its raw append checks the reserved destination even for a zero-byte copy.
The three string raw-copy helpers carry unsafe-call effects; each caller keeps
its source/destination proof at an explicit unsafe call, and a plain function
value cannot erase that effect.

`AstType.CFunc` separates a native code address from an ordinary TypeLisp
function/closure descriptor. Its pooled `Func` operand records only argument and
result shape; its second operand records nullability and the unsafe-call effect.
The AST node keeps the existing 24-byte stride, while the runtime value is one
8-byte code address. Copying or storing that address must preserve the complete
`CFunc` type. A zero initializer is valid only for nullable modes.
Surface AST schema 10 records the pooled signature and all four modes; the
encode/hydrate selftest checks those facts after compaction and intern reset.
The reader records C signature references from pool nodes and inline types, then
validates them against the completed destination pool before publishing hydration.
A signature must reference an in-range `Func`, never a scalar or another `CFunc`.

Backend signature recovery reads `CFunc`'s pooled signature through the explicit
type-segment bases, using the same reader as extern signatures. Losing the
parameter list here can pass a wide aggregate's transport metadata as ordinary
register arguments. The migrated native C ABI fixtures cover register, memory
and hidden-result shapes through both direct and stored code pointers.

`lower-indirect-call` owns typed dispatch to the C ABI lowering path. Every
indirect call site uses that dispatcher; lexical provenance flags cannot choose
a different calling convention for the same type. A callee that lowers to
`Never` returns its exit state before argument evaluation or callable dispatch.
Global
cells and external data symbols must first load their current value; neither the
cell address nor a C code address may enter closure-descriptor dispatch.
Ordinary and tail indirect lowering copy the selected callable (a closure
descriptor sharing its environment, or a C code pointer) before lowering
arguments only when an argument can write the storage it was read from: a local
by the argument operand snapshot rule, a global cell unless every argument only
reads. Function names and values the callee expression computed are not
copied, so their direct-call facts survive.
Global reads, stores and address references, including folds, rematerialized
reads and relocations, use the prepared program's symbol index.
That index resolves extern metadata and ordinary module symbols identically
across these operations, and is replaced at each emission boundary and
unpublished before the backend owner retires.
Checked bindings retain the complete type; their replay record stores only arena
owner and phase transitions. Argument compatibility compares types directly,
without a separate syntax walk to infer a raw pointer provenance.
Environment caches and scoped lookup results likewise carry no raw-pointer flag.
They preserve the complete stored type alongside independent unsafe-declaration
and ownership markers. The cache raw-layout smoke checks the shadow-array
address, flags and parent links against typed field access on full and layered
caches; its explicit byte offsets must change with the cache record.
`tc-source-type-policy-ok` validates every source `CFunc` through the shared C
ABI checker and then visits its signature through the existing source policy.
This covers unused parameters, fields, lambda types, initializers and nested
annotations without a second declaration or expression traversal.
`tc-check-extern-native-signature` checks explicit C pointer signatures and
borrowed-Slice boundaries even on default native declarations. The broader
explicit-C ABI checker remains separate because private runtime declarations
also use native contracts outside the ordinary C signature subset.

Package function externs carry `AstExternAbi.TypeLisp` and use their dependency
bodies' internal convention. Lowering applies the same physical parameter and
result types, including floating register words and hidden result-pointer
positions. These declarations do not enter native C aggregate or borrowed-Slice
checks. Before releasing typecheck caches, the driver seeds the job-owned
representation index from resolved nominal layouts, then merges IR evidence.
Thus a two-word value supplied only by a dependency needs no local `Pack` to
retain its width and register classes. Encoded structural transport types also
contribute their group facts when they occur only in an extern signature.
Conflicting IR evidence stays unknown; no typecheck-owned layout escapes.
The Windows batch/COFF entry point captures the same index before retiring
frontend layouts. Its optimizer and final assembly emitter share the primary
backend's retained index until package scope cleanup. Backend admission
rejects a TypeLisp extern's nominal value signature unless its representation
is known. Layout capture records one-word representations too. The IR builder
protects missing TypeLisp extern facts before ordinary occurrences, native C
externs or referents can infer one word; that fallback is insufficient. Missing or conflicting facts produce a
diagnostic before final assembly emission. Physical structural
transports retain their explicit signature encoding, and referents do not
require by-value layout facts.

Borrowed pattern bindings share one type/lowering contract:
`tc-borrowed-binding-type` copies `Copy` parts, projects boxed storage as a
shared reference, and otherwise retains a reference to the part. Lowering uses
`lower-borrowed-binding-expr` for enum, struct, tuple and array name patterns;
memory-class copies need independent storage, while String references load the
stored handle before forming a `str` view. Scalar enum copies may retain their
payload address only when `lower-deferred-copy-scan` proves every read precedes
any possible memory write. Calls, stores and cleanup boundaries invalidate that
proof; loops, captures, address-taking and unmodeled uses require an eager copy.
Deferred IDs name fresh locals and keep their by-value type. Reading one emits
a load, and borrowing one first copies the loaded value into its own storage.

Borrow checking prunes fresh match-scrutinee loans after binding each pattern,
using the arm environment and the existing lifetime/free-use scan. Copy-only
bindings do not keep the source loan alive; reference-bearing bindings do.
Incoming loans and loans stored by scrutinee evaluation stay protected in both
ordinary and loop arms. The join unions the checked arm states rather than
restoring the unpruned scrutinee state, so a copied payload can outlive a write
to its source while an escaping reference still protects that source. Pattern
scope exit restores captured outer root states for shadowed names; clearing a
pattern local must not erase an incoming or escaping loan of the hidden owner.

Global call effects share the borrow checker's live place facts. Global roots
and callees use the ordinary source-name resolver for aliases and full dotted
module paths, with lexical binders taking precedence. Each loan captures the
global namespace in its path root by complementing the full source-name ID;
local roots remain nonnegative. Missing paths use `No`, so every nonnegative
source ID has a distinct global key. The body's immutable context, symbols and
source-name owner resolve that key without consulting later lexical binders.
Persistent copies, scope restoration, branch/loop joins and fixpoint equality
preserve the captured key. Stored-path operations use that key without
reclassifying it in a later lexical environment. Origins retain their
independent full-width IDs.
Each immutable fact-chain node caches whether its prefix contains any global
key; append computes it from the parent and growth preserves it. Earlier
snapshots retain their own prefix flag, so local-only chains bypass effect
queries. A local binder removes its own root facts while retaining loans on a
hidden global. Place conflicts and loan pruning use the captured path identity,
so a same-named local remains a separate place; ending its loan must not remove
the global loan. Diagnostics decode the source name. Global lifetime lookup
uses the definition-site environment with scoped locals suspended, then
restores local lookup.
The check runs
after argument validation and before call-scoped facts are discarded,
so auto-borrows, earlier returned references and borrowed match arms remain
visible. `compiler_global_effects` computes each queried global's least
fixpoint over reverse call edges. Its witnesses descend through the first
propagation predecessor, so recursive SCCs cannot produce cyclic diagnostic
paths. Indirect edges reach the union of address-taken functions and lambda
bodies. Nominal cleanup nodes use their declared field and payload hooks;
these bodies are synthesized only during lowering. Borrowed temporary cleanup
adds the inferred nominal disposer edge to every containing callable, including
lambdas. A negative call query remains provisional until all function bodies
have supplied these edges, so a later declaration cannot hide a disposer.
Deferred queries retain source spans, paths and rendered labels in the graph
arena; they never retain function-scratch borrow facts. Package metadata nodes
include the consumer callback union; the dependency interface exports no
borrowable global places.

Graph link storage uses pairs of full-width integer words in the existing core
vector family. Adjacency heads remain one-based logical link indices; bounds
checks precede conversion to word offsets. Link epochs count words and change
on every appended edge.

The lazily built graph belongs to `TcJobState` through its existing macro
state directory. Direct queries collect only reachable declarations. Reaching
an indirect node walks every runtime declaration for callable values, then
collects the address-taken functions and lambda bodies. Collection uses a
separate scratch arena; its edges and writer indexes are appended into the
retained arena. Query caches and witnesses allocate there too. Program/symbol
identity, declaration count, expression-pool owner, source/structural owner and
reset generation qualify reuse. Pass/file resets, checked-result completion
and terminal job release retire the cache without affecting another job.

Shared AST traversal handles ordinary children; binder and non-executed syntax
cases are explicit. Match patterns use declared or syntactically known
scrutinee types to distinguish enum variants from local binders. Unknown types
visit both interpretations, preserving possible global writes. Loop bounds use
the incoming scope, and body bindings survive any nested bindings in a bound.
A cached source or embedded-surface prefix containing non-Copy global-place
arguments, explicit global borrows or borrowed temporaries is checked again
against the current program and its callable union. Context-independent
prefixes retain cache hits. Call-scoped reference parameters with a region-free
result can bypass borrow analysis only when argument roots cannot conflict;
a by-value global copy creates no global loan, while explicit and automatic
global references require effect checking.

A direct call argument may explicitly borrow a temporary. Its operand is a
by-value position evaluated in argument order, and its reserved lifetime ends
with the call. Typechecking rejects any result or mutable referent that could
retain that lifetime. The nested-call record is restored on both success and
error. Lowering keeps storage through the call and records owned cleanup in
the existing `LowerArgWriteback` sequence, reloading mutable register-class
storage before cleanup. Cleanup checks use the post-call live borrow facts:
call-scoped loans have ended, but returned references and earlier enclosing
arguments still protect their global places. Such a call cannot become a tail
call. A later argument
that can leave early is rejected when it would bypass an earlier temporary's
cleanup; cleanup-containing aggregates without their own disposer are rejected.

The call instruction reads its operands only after every argument has been
lowered, so an argument read from storage would see later arguments' writes.
That storage is a local's var or a register-resident field var.
`lower-operand-snapshot` copies a scalar, raw-pointer or register-resident
aggregate argument into a fresh var before the later arguments are lowered,
when one of them can write that storage. For a read through a name, that is a
`set!`, `replace!`, field or element store, push, take, mutable borrow or
`ptr-addr-of` rooted at the name. Other local storage, such as a block result,
counts any such form. An address-taken local counts any later argument that
is not a plain read. A global read has no local root, so it is copied whenever
a later argument has any effect: lowering has no call write facts yet to prove
a call leaves it alone (#8680). The typed, untyped, call-aware and C ABI
argument collectors all apply it (#8433). The write scan skips closure bodies.
Once a call's remaining arguments are found free of writes, the collectors
pass that on, so the arguments after them are not scanned again. Memory-class
aggregates pass their storage address and follow the by-value aggregate rules
instead.

Address exposure belongs to `CompilerLowerFunctionState`. Before either an
ordinary or capturing function emits its body, lowering scans that expanded
body through the shared AST child schema, handling binders and function
boundaries explicitly. A scope ID, binding ordinal and hygienic name identify
each source binding; the census environment resolves the nearest binding.
Parameters, captures, `let`/resource bindings and pattern/loop scope entry seed
the existing IR-variable address map when their actual variables are known.
No future IR-variable number is predicted. Raw addresses of projected register
aggregates expose their root slot; projecting through a reference exposes its
referent instead. Borrowing a by-value local stages a fresh frame slot, with
explicit post-call writeback for immediate mutable borrows. Such a borrow does
not expose the local slot; stored mutable by-value borrows remain rejected.

The advance census marks addresses enclosed by loops, including outer loops:
a later acyclic address cannot affect an earlier read. Incremental marks still
cover every emitted address and therefore subsequent reads in straight-line
code. A body without loop exposure needs no binding table. Its exact quick summary
is carried by the already-required loop discovery/set-value traversal. The
address budget is independent of the carrier budget, and nested function,
quote and comptime descendants do not consume it. An incomplete carrier keeps
the result unavailable and uses the canonical standalone pre-check; exhaustion
of the address budget retains that pre-check's conservative `true`. The full
lexical census and actual-variable seeding are unchanged. Otherwise only complete
lexical facts can prove a binding unexposed; missing/synthesized bindings and
incomplete facts remain conservative. Incremental marks still cover generated
addresses. Splicing an SPMD helper invalidates the function's census, including
facts already seeded into branch states. The census and AST IDs never outlive
their function/AST owner. Thus an address created later in source traversal can
already require an earlier snapshot when a loop carries it across iterations.
Unexposed scalar slots may retain their values without a copy despite unrelated
addresses elsewhere; memory-class storage keeps its existing ownership and
raw-address proof, since a private pointer slot does not prove a private referent.

Binary operators use the same snapshot helper and storage-write scan with a
single pending right operand, without allocating an argument list. Their left
global reads are materialized before an effectful right operand. Short-circuit
operators consume their condition before entering the right branch. Array
assignment captures its receiver before index and value effects and its index
before value effects. A descriptor snapshot retains its array type so the
existing memory summary can distinguish element writes from header writes.
The value runs before checking and addressing the logical element in the
selected array's current buffer, so RHS growth does not strand the store in
an old buffer. Direct constructors retain a deferred destination until their
existing argument collector evaluates every field; the same builders then
store those values without an aggregate copy. Box assignment captures its
selected pointer before value effects. Zero-sized array values still run their
effects before the final bounds check.

Every element step of a store place is a `LowerStorePlace` that owes its
bounds check (`LowerPendingBounds`): a fixed array or slice element carries its
index and length, and a dynamic element checks the current length when the
store resolves the live buffer. Inline field and tuple projections
(`lower-store-place-project`) read no element bytes, so they carry the pending
check: `(set! (array-ref a i).f v)` checks `i` after `v`, as
`(set! (array-ref a i) v)` does. `lower-store-place-address` emits it at the
store, after the value and before any address of the element exists. A step
that reads the element first runs it then, through
`lower-store-place-check-now`: an indirection through a reference field, an
element step into an inline array (`set_intermediate_bounds_before_value_trap`)
and a branch arm publishing its place. An element step whose receiver still
owes a check, and a merge of such places, are internal errors rather than
dropped checks. A dynamic place's base is the typed descriptor snapshot, and
its length and buffer reads are the typed descriptor words that
`lower-array-element-addr` uses, so the optimizer keeps distinguishing element
stores from header loads. Dynamic and pending places evaluate the value first;
a direct constructor builds into them through a deferred
`LowerStoreDestination.Place`.

Store lowering follows an operand's flow, not its contextual type: `Never`
from a receiver, index or value ends the store there, before later operands,
bounds checks, writes or packed-local refreshes, and annotations keep that
flow. Call arguments, constructor fields and box, tuple and array literal
elements end at an exiting operand the same way: later operands, snapshots,
the call and its writebacks are never emitted, so an exit never becomes a
store or a result. Let and `with` bindings stop before later initializers and
the body (`LowerResourceBindings.Diverged`), and the exit itself cleans the
earlier `with` resources. Match scrutinees, projections, `deref`, casts,
unary and binary operands, `if` conditions and owned `for` sources return the
exit as `Never` without dispatching on a missing value. Conditional exits
leave the surviving path to commit. `compiler-lower-store-exits`,
`compiler-lower-literal-constructor-exits` and
`compiler-lower-operand-consumer-exits` check that no instruction follows a
terminator in its block.

Vector reduction sources are read-only IR operands. AVX2 four-lane signed
`i64` min/max needs an accumulator, a lane sibling and a comparison-mask
scratch family: its second comparison must not write through the source's XMM
alias. `compiler-reg-vector-reduce-mask-scratch?` owns this shape distinction,
and emission takes the mask from the scavenger as a third XMM scratch that
excludes the source, accumulator and sibling. AVX-512 native min/max and the
other reduction shapes use two scratch registers.

IR type rendering takes the compile's structural-session handle and type-pool
segment bases. `Var` and `VarArgs` names, like lifetime names, may carry either
source intern IDs or hygienic syntax IDs. `compiler-ir-syntax-name-render`
checks both the raw and decoded ID domains through that session before any
intern-pool read; opaque, unresolved, stale and wrong-owner IDs render as `<id:N>`.
Recursive type rendering retains both owners through nested pointer, slice,
function and nominal arguments. The compatibility type-name entry deliberately
uses the installed structural owner through the zero-handle adapter.

Typechecker lifetime diagnostics distinguish source pool IDs from syntax
identities. Their shared renderer validates the installed structural owner and
a macro local's definition identity, with macro spelling enabled explicitly.
The ownerless IR adapter keeps macro identities opaque. Foreign, stale and
malformed identities use the total `<id:N>` fallback before any string-pool
lookup. Coercion details and recursive type rendering share this boundary.

A function's frame is laid out before its body is emitted. Below the slot and
maximum callee-save area it holds, from the top down: the SIMD staging region,
the cycle-temp slots, the emergency slots, and, at the bottom, the outgoing
stack-argument area. A pre-body census (`compiler-backend-simd-scratch-request`
over every instruction) sizes the staging region to the largest request.
- Nothing stages outside it: variable-shift fallbacks, gather reassembly,
  shuffle staging, and AVX2 predicated and tail-mask lanes all address it
  through `compiler-backend-simd-scratch-address`, and no SIMD sequence moves
  `%rsp`. The rsp/FPO rebase, red-zone anchoring, CFI and SEH therefore see one
  frame, and a call from a staged sequence, such as shuffle's selector abort,
  leaves from the ordinary frame state.
- The region's size and frame offset are function frame state
  (`compiler-backend-scratch-i64-simd-scratch-*`), next to the cycle-temp and
  emergency extras.
- A function that stages nothing, including every scalar-mode function, plans
  no region.
- Each staged route claims its bytes. A claim beyond the plan fails at its
  instruction, and the region the body used must equal the plan (#7497).

A function body's blocks are one dense `CompilerIrBlockSeq`:
`CompilerIrBlockList` has only its `Array` arm. Walkers borrow the live blocks
as a slice (`compiler-ir-block-list-view`) and match it with slice patterns.
Passes that rebuild a body push into one `CompilerIrBlockBuilder` sized from
their input. Appending a list copies it, so a walk must not append each block's
rewrite onto an already-built rest.

Every `CompilerIrFunction` also records its parameter protocol as a
`CompilerIrFunctionAbi`: `Ordinary`, or `SpmdPrivate` for a generated
same-program SPMD helper (scalar, AVX2, AVX-512, and package producer helpers
alike). Both variants use `Internal`. The private descriptor,
`CompilerIrSpmdPrivateAbi`, is immutable facts
under its own schema (`spmd-private-v1`, distinct from the imported catalog's
`spmd-call-v1` row): callee, backend, lanes, every physical parameter in
signature order with its ordinal, role (active mask; source parameter with its
source ordinal, value class and source type; appended index base) and physical
type, the index mapping (none, a reused varying source parameter, or the
appended base), and the result class and type. Lowering builds it once per
helper from the helper's emitted signature and argument classification, and
every same-program `SpmdCall` to that helper carries an equal copy through
`CompilerIrSpmdCallOrigin.Private`; imported calls keep #7317's catalog row.
Every pass that rebuilds a function passes the matched ABI through, and arena
escapes deep-clone it with the pool-aware `compiler-ir-clone-function-abi` and
`compiler-ir-clone-spmd-call-origin`. `compiler-backend-validate-program`
admits a program on both the assembly and object paths only after
`compiler-ir-spmd-private-abi-program-error` accepts it: each helper's
descriptor against its own signature, each call's payload against its
descriptor, and each call's descriptor structurally equal to its callee's.
The optimizer's per-call integrity check applies the call-side half. Backend
and register-allocation decisions still read generated helper and parameter
spellings; #7493 moves them onto the descriptor.

Source-known small helpers inside `foreach` preserve call-by-value before
their bodies are substituted. Arguments whose value or effects cannot be
rematerialized are bound to fresh function-owned locals in source order.
Variable reads require that snapshot even when the read itself cannot fault:
a later argument or the helper body can change the variable. Argument
initializers retain caller spans; body operations retain their original spans.
The direct-map planner represents these ordered bindings with
`LowerVectorMapValue.Stage`. Its emitter evaluates the staged value before
the body, and local reads resolve through the existing value cache. Range
proofs, masks, gather checks and scalar tails inspect both parts, including an
unused binding; staging must neither drop an argument's checks nor introduce
effects on inactive lanes.

`compiler_spmd_logical_gang.tl` owns numeric native widths and checked logical
gang geometry. It reuses the numeric policy's closed backend/lane enums; ABI
projection happens in the lowerer, so generic, Linux and Windows modes have
identical geometry. Scalar admits width 1; AVX2/AVX-512 admit logical widths
1, 4, 8, 16, 32 and 64. A plan is a value descriptor with indexed, ordered
pieces, with no mutable collection or ambient state. Checked piece access
covers each logical lane once, even when a view needs several physical vectors
or occupies only a prefix of one. Each piece carries a mask span that maps its
logical lanes to physical lanes starting at zero and clears unoccupied lanes.
The checked `u64` reference projection accepts arbitrary active sets and rejects
bits beyond the logical width without shifting by 64. All descriptor arithmetic
follows width/count validation. Conversion (#7163) and tiled-coordinate (#7192)
consumers use these pieces and spans for their IR mask transport; this geometry
does not itself select instructions or change source admission or fallback.

SIMD `foreach` plans address their array operands as sequence variables: a
dynamic-array descriptor, or a native Slice register group (data pointer, then
length). Fixed arrays reach the same plans through views, not a path of their
own: after same-program helper inlining, `lower-spmd-array-views` gives every
fixed array (global, local, or behind `&`/`&mut`) whose each body occurrence is
an element read or store one Slice view formed in the preheader from its
storage pointer and static length, and rebinds the name to it for the body.
The view aliases the array, so element accesses and bounds checks are
unchanged; any other occurrence keeps the array binding, and a shared reference
never gets a writable view (#8346).

Under debug info (`--debug`), lowering also builds the debug type graph
(#8237): one target-independent description of every type a debug binding can
have, which the DWARF and CodeView emitters lower without reconstructing a
layout or asking the typechecker. Until the binding table (#8236) lands, its
roots are every function's parameter and result types and every `let`
binding's type, interned in lowering order into a job-owned
`CompilerLowerState` cell in the job's own arena. Nodes (`CompilerDebugTypeNode`
in `compiler_ir_types.tl`) are dense and preordered: scalars; structs and
tuples with field offsets and register-resident words; enums with an i64 tag
at offset 0 and variants in declaration (tag) order with payload offsets;
fixed arrays; pointers; inline `{data, len}` descriptors for `String`, dynamic
arrays, and borrowed Slices and bytes; function pointers; and forward nodes.
A forward node prevents cycles when building a recursive nominal type.
The `String` descriptor records a `Ptr u8` at byte 0 and an `i64` at byte 8.
A borrow of `str` points to that descriptor layout.
Every struct and enum layout comes from `tc-inline-aggregate-layout-for-id`,
and tuple offsets follow lowering's own addressing. `--debug --verify-ir`
re-checks each node against independent typechecker queries (type size and
alignment, member offsets looked up by name, tuple offsets from the
typechecker's sizes) and fails the compile on the first disagreement. Without
debug info nothing is recorded.

Borrowing a dynamic-array element or enum payload loads the descriptor handle
from its one-word storage slot through the shared slot-reference helper.
Inline aggregate payloads keep their storage address. Element bounds checks
precede the handle load, so an invalid outer index cannot read a slot.

SPMD lowering retains source facts in `CompilerSourceSpans`, separately from
instruction locations. `CompilerSpmdSiteId` is a typed function symbol and a
function-local source-order ordinal; neither instruction IDs nor rendered
names participate in identity. Each source `foreach`, reduce, scan, compact,
broadcast and shuffle has one site. A parent ordinal relates nested cross-lane
forms to their owning region. Enumeration uses the shared AST child order
before planners consume expressions or emit scalar tails; lambdas enumerate
under their own function identity. Captured syntax reused by a macro receives
a distinct ordinal at each expanded source occurrence. Function scratch keys
encode binding/type/child-node IDs, so payload copies and unspanned API syntax
retain their lookup. Occurrence links advance within the source parent's
subtree, while scalar-tail revisits reuse its entered site. These keys and links
never escape as identity.

A final decision records the selected backend and lane count, route and first
typed reason. Routes distinguish native gangs, compiler-limitation fallback,
language-specified or explicit scalar execution, scalar backend and rejection.
A source site that lowering never visits is `Inactive/NotLowered`, with zero
lanes, including code after a return or after an earlier lowering error.
Scalar loop bodies still emitted for empty ranges retain their selected route.
Plan selection and terminal completion are separate: only finished records
escape, so a later rejection cannot leak an earlier scalar fallback.
`lower-plan-foreach` owns route/failure precedence; emitters consume its plan.
Reduce and scan planners retain their first structural miss. Bounds, masks,
empty ranges and tails do not create additional source sites or decisions.
These records contain facts; warning classification and rendering are consumers.

Provenance enumeration reads raw context nodes before the ordinary lowering
accessor makes macro wrappers transparent. It snapshots canonical path IDs,
primary and actionable spans, and up to eight ordered expansion frames, with
an explicit truncation flag. Traversal borrows one origin; span and macro
wrappers save and restore only the fields they change. Ordinary children share
that origin and sites own copied snapshots. A flat scratch prefix holds at most
eight frames and macro subtrees restore its incoming length; sites copy the
prefix before siblings overwrite it. The result stores flat frame
and decision arrays, with no AST or provenance-composite handles. Path/name IDs
use the compiler job's existing intern/source ownership. Function scratch escape
copies live record prefixes into the enclosing result arena. Rejected facts
are retained in the lower owner's `spmd-rejected-spans` result field and escaped
beside the diagnostic before scratch retirement; entry reset clears them.
Optimizer instruction-span rebuilding and backend register remapping retain the
source decisions unchanged. Functions without SPMD allocate no site collection.
A prepared job scans its owned expression pool once for the six source forms.
The AST owner walks stable segments and reads only live row tags; no row view
survives a pool change or handoff.
If no row contains one, function provenance enumeration can be skipped. The
scan is conservative over quoted, inactive and retained rows; any such site
keeps normal enumeration. Entry reset restores the conservative default, and
standalone function callers also enumerate unless a prepared job proves absence.
Only the six source forms enter decision bookkeeping from the ordinary
expression dispatcher. Each expansion frame pairs its invocation span with the
current origin path, so an imported template's nested call keeps the template
file while a forwarded caller operand keeps the caller file.

`compiler_stack_traffic.tl` defines the #9242 post-regalloc fact boundary for
#7236. Its producer must supply final emitted-operation keys, logical homes,
closed ownership and register-bank facts, and source-owned region membership;
neither a stack offset nor a mnemonic proves them. Region parents precede
children. The existing liveness CFG supplies indexed forward/reverse edges.
The verifier rejects malformed extents, references, duplicate operations and
missing reverse edges. Recurring-access counts describe header SCC membership
only; they do not prove a round trip. An ordered witness names a same-home write
and later read on a path which returns to the reachable full-gang header without
visiting it between those events. In one block, operation/access keys give
execution order. A `ReadWrite` access reads before writing and cannot witness
itself without a nonempty inner cycle. Child control flow participates while
child traffic retains its own region. The proof selects no owner or bank;
allocator/vector/mask warning policy belongs to #7294.
Facts borrow their function/job owner. Emitted and source function identities
are distinct: inlined regions retain the callee's canonical source site. Both
display names are owned snapshots, so rendering never consults another
installed symbol table. Ordinary cold traps carry `NoSite`; full-gang and tail
regions require a typed `Site`. Retention
must escape all arrays and strings into the receiving owner. The v1 JSON schema
uses canonical array order and explicit compiler digest/source identity.
The module is groundwork with #7236 as its named next production consumer;
retire it if that consumer is retired. It adds no default compiler-path hooks.

A rank-2 `foreach` is `AstForeach.Foreach2` (surface schema 16, expression
tag 89): the outer coordinate's name, type and bounds, then the inner one's,
then the body, so binding order and ordinal survive every AST walker. The
SPMD checker binds both coordinates varying and read-only with role
`ForeachCoordinate ordinal begin end body-id`; the inner role carries the
header's inner bounds when each is a literal or a variable the body never
assigns. The body id lets the proof reject uniform offsets that change
between instances, including assignments from `foreach-active`. Offset
expressions use the shared child schema and accept only closed scalar
operations over literals and unassigned outer bindings; memory reads and
calls need a scalar captured before the domain.
While a rank-2 coordinate is local, destination and masked-branch indexes go
through the row-major proof (`tc-spmd-row-major-index?`) instead of the
rank-1 rule; a nested domain marks the coordinates outer and a helper argument
drops the role, so neither can prove a row-major write. `lower-foreach2`
desugars the domain to private bound locals, emptiness tests, checked span and
product traps, and nested `while` loops in every backend mode (#7190); native
row-local gangs are #7191.

Write disjointness uses the merged SPMD class of the receiver, index and
value: a uniform index cannot authorize a parallel varying write. Array
element writes and field or tuple-element writes share one destination
proof, `tc-spmd-foreach-index`, applied to the nearest array element index of
the place. Places rooted in an inline aggregate binding declared inside the
gang are private (`tc-spmd-private-place-root`): a varying write there needs
no proof and marks the owning binding varying, so its projections read back
as varying lanes. Ordered scan bodies push a `ScanBody` sentinel above their
index binding in the existing SPMD environment, and a helper called from the
body receives it too. A uniform-index store of a varying value under that
sentinel keeps scalar scan semantics; varying indexes still use the index
proof. A domain index bound above the sentinel, as in a helper's `foreach`,
ends the scan context. Masked accesses keep their canonical index rule
regardless of the stored value's class.

Borrowed aggregate patterns share `lower-bind-element-access`: a String name
binding loads the stored handle to expose a `str` view, while nested aggregate
patterns retain the address of inline storage. Struct fields follow the same
access rule as tuple slots and array elements, preserving the borrow lifetime.

The lowerer's job state, `CompilerLowerState`, is a one-word handle to a
directory of typed cells, one per field, so an access reads one directory word
and the cell and never copies the wide state. The fields are declared once, as
`[name : Type init]` clauses, by `compiler-state-directory-schema`
(`compiler_state_schema.tl`, #7021). That schema generates the only code that
addresses the cells: a typed reader and writer per field
(`compiler-lower-state-NAME`, `compiler-lower-state-set-NAME!`), the slot
count, the constructor, and the per-field fingerprints the state-isolation
tests compare. A call site cannot pair a slot with the wrong type, and adding
or reordering a field updates every derived item. The safety fixtures
`compiler_state_schema_*` check the generator on a small synthetic schema.

The same job directory owns `CompilerLowerArenaState`'s scratch and escaped-IR
cells. Lazy creation stores the stable arena root immediately; allocation,
profiling and release read that exact owner without install/capture selectors.
Release clears a cell before destruction and is idempotent. Creating or
releasing another job cannot change those cells, even while its arena is
current. Successful raw lower, pointer-proof and driver-lowered results carry
the one-word lower owner through their consumers. A fresh standalone lowering
failure releases its otherwise unreturned arenas after its diagnostic escapes.

### Standalone source context

`CompilerLowerRequest` is borrowed by source lowering and semantic-evidence
consumers. `compiler-lower-request` initializes the mode, disabled proof,
empty stdlib roots/cfg names, and standalone semantic-lowering policy. Callers may set those
fields without another entry-point variant. Cfg names and roots are owned text,
not interned IDs captured before a reset. Target predicates come from the
shared target presets after the correct intern generation is installed.

Standalone requests retain the live-session guard and reset interning,
builtins and serial typecheck state. `in-session` requests append to the
caller's installed AST/name owners. Import-aware requests use private loader,
prefix-cache and typecheck job state. They retire only that job's temporary
storage after IR or diagnostics escape. The borrowed context remains inspectable:
prefix, dotted-path, proof, provenance and surface-summary owners are empty on
both outcomes. Callers must publish explicit pool mutations before
invoking an API that reads the installed pools. A nested success or failure
cannot change the enclosing generation, builtin IDs, load-session selector or
previously published AST prefix.

Imported source uses its caller path and the loader's complete declaration
paths/module column, including selected/wildcard imports and macro-produced
declarations. `compiler-load-executable-prelude` is the shared ordered
runtime/core-macro prefix for the CLI and import-aware executable source jobs.
Backend target helpers set `executable`; semantic-only lowering keeps its core
macro prefix so executable runtime types do not enter its debug/type graph.
A source
that supplies its own inline `stdlib.runtime` keeps that owner. Import-free
programs keep their existing unlocated lowering path, including in-session
library entry naming used by the native macro catalog. Missing
import diagnostics preserve the failing file and add the caller's exact
import span as an `imported here` label.
Imported helper names retain the actual caller owner (`<source>` for the
default source API), rather than the old empty-path owner.

The standalone source helpers feed both target assemblers. Source-import
tests execute the same fixtures through an independent assembler, the
in-process assembler and the ordinary CLI. The allocation fixture exercises
the runtime bodies in all three paths.

Function lowering forks the persistent type-environment store inside its
existing scratch extent. Parameters, return/cleanup markers and local bindings
append there while the immutable module tail stays borrowed. The inherited
chain index detaches before a write. After IR, spans or an error escape,
rewinding retires the store's address-keyed memos and diagnostic snapshot through
the same helper used by function typechecking; no local environment reaches a
later function.

Lower scratch ends after lowering. At levels 2 and s, `OptimizeRequest` carries
optional synchronous retirement authority: the exact lower owner's stable address and a
driver callback. Once the surviving bodies reach the optimizer-input carrier,
the callback retires that owner's original function IR before the inline arena
is released and program summaries and function optimization begin. The optimizer
does not import the lowerer or select an ambient job. Its callback context stays
outside the retired arena; calls without authority retain their source storage.
At opt1 the original IR ends after optimizer copy-out; at opt0 it lasts through
the final IR consumer. Later driver cleanup remains idempotent.

Levels 2 and s also release original IR progressively during the inline walk.
The driver configures lowering to deep-clone function bodies into chunk arenas
and rotates at a byte budget between complete clones. The owner's existing
arena keeps the escaped
sequences' shells and slot arrays, and a chunk owns no other chunk's shells,
metadata or bodies. The request carries the chunks' plain lower-sequence bounds
and a second synchronous callback that releases one exact chunk of the exact
owner. Before any release the inline stage checks the bounds against its
actual input (full coverage, index slot `i` is input position `i`, unchanged
names) and tags slots in its own arena; after a slot's complete caller phase it
consumes the tag, and when a chunk's last original is placed it clears the
callee-cost memo and releases that chunk. A malformed bound releases nothing,
and a duplicate or out-of-range placement is an internal error. Whole
retirement after the walk, error cleanup and later driver cleanup still release
every remaining chunk and the shell arena, idempotently.
Buffered emission retains its job through the write, and lowered link requests
retain their owner until final assembly is emitted.
Emission copies literal string and byte payloads into its destination;
at opt0 those headers and bytes can belong to lower IR until emission finishes.
Immutable String literals use one canonical record plan for assembly. Reverse-byte sorting groups terminated suffixes behind a complete
owner; labels may share suffix bytes, while every distinct String keeps its own
eight-byte-aligned pointer/length header and exact bytes through its final zero.
The plan copies all fragments and labels into the destination arena before the
input owner retires. Mutable binary constants retain separate storage. Sorting
uses the shared stable vector sort and temporary scalar keys into live,
immutable input slots throughout sorting.
No key escapes the planner: every returned fragment and label is owned by its
destination arena before the caller may retire the input. The sort therefore
copies only scalar keys, while String byte copies remain confined to the output
records. Layout tests pin bytes, aligned headers and absolute relocations after input
retirement, and native opt0/1/2 tests pin complete writer output on both hosts.
The assembly sink reuses the backend's byte-exact quoted escaping for compact
`.ascii` fragments and NUL-terminated `.string` records.
Globals, externs and source spans live outside the dedicated function-IR arena.

The lowerer's checked expression dispatcher delegates complete families to
focused helpers. The [expression-family ledger](../docs/compiler-lowering-dispatch.md)
records routing, residual inline bodies and the state/evaluation/provenance
contract for those boundaries.

Raw data-pointer return analysis requests a `CompilerLowerRequest` with a
`PointerProofRequest.Requested` owner. Standalone callers use
`lower-compiler-source-with-request`; driver callers install the request on
their explicit lowering state before checked lowering. The specialized,
typechecked function boundary records a graph of semantic occurrences before
pointer machine normalization. Parameter ordinals, lexical bindings,
assignment, branch alternatives, direct-call argument/result uses and function
results refer to that graph. Pointer casts, pointer/integer conversions, null
construction and offsets remain visible even when they emit no instruction.
Function and call identities come from the existing lowering symbol authority;
source spans use the existing source-location authority. The graph records
resolved `Ptr`, `MutPtr`, integer and other source categories independently of
the scalar machine representation.

`lower-compiler-pointer-proof-result` produces the typed
`ResultCompilerLowerPointerProof` analysis handoff only for complete evidence
coupled to the exact unoptimized program and its source-span table. Ordinary
lowering, a reused job owner, a foreign program, missing function metadata and
an unclassified pointer producer fail closed. Consumers analyze this handoff
before mutating or optimizing its IR; a later IR result cannot substitute for
it. This layer
does not grant nullable ABI permission or admit a return: caller/static origin
classification, joins, recursion and witnesses belong to the return analysis.

The graph owns copied source paths, spans and source categories in a dedicated
arena, with no borrowed AST nodes, pooled types or source-interner strings.
Its caller-owned control cell must remain live throughout analysis. After the
handoff is consumed, `pointer-proof-input-release!` tombstones that cell and
retires its data arena; references from another owner or a retired owner are
rejected. Each job requests a fresh owner; a failed requested source job also
consumes its owner. Disabled jobs allocate no graph and
perform no additional expression traversal.

Compilation is one whole program per executable with import-graph dedup
(each module typechecked once per program). Package dependencies are
codegen'd once into archives; an in-process session cache warms compiler
pools across compiles within one process (batch and LSP paths).

The serial in-memory LSP transport keeps its arena handle, input snapshot,
cursor, EOF flag and captured output in one `LspFrameMemoryState`
(`src/lsp_frame_core.tl`). Install and reset replace the whole value; only the
cursor, EOF flag and output fields change in place. The transcript runner copies
captured output into its caller's arena, saves the transport handle, resets the
state, then destroys the session and transport arenas, so no transport field
stays globally reachable after its owner is gone. The LSP frame smoke covers
reset and reinstall after the input was consumed and both outputs written.

Parsed LSP messages pass envelope admission before any stateful dispatch.
Requests require the exact JSON-RPC version, a string method and a valid ID
type when present; invalid envelopes emit `-32600` without entering document
or analysis handlers. Valid client responses are ignored, while a valid
notification still reaches its handler without receiving a response. Field
inspection borrows the parsed JSON owner; it neither clones request payloads
nor retains references beyond dispatch. Method parameter validation remains
separate from this envelope boundary.

Required document, position, name and edit-operand parameter types are checked
before document lookup or stateful dispatch. Malformed parameters produce
`-32602` with the request ID, or no response for a notification, and preserve
the server owner and semantic cache. Position coordinates use LSP's unsigned
31-bit integer range. Structural selectors retain their path/name/position
precedence; valid lookup misses and source-validation failures keep their
existing contextual handler errors and `error.data`.
The direct `tl/check` URI and structural paths retain precedence when present;
a malformed primary selector is rejected instead of falling back to another.

Each function body typechecks against a function-local fork of the module
environment (#8375): `tc-type-env-fork-function-store` creates a store in the
function's rewound scratch with the parent's head and capabilities, and the
fork's binding and cache segments grow there. Environment heads are raw node
addresses, so the fork's records link to the parent's immutable nodes without
copying them, and the parent store never receives a function-local record. The
parent's explicit-layer chain index stays shared read-only until the fork's
first layer registration, when `tc-chain-state-ensure!` copies it into the
scratch. Only the parent environment reaches lowering. Retiring the scratch advances `tc-type-env-store-epoch`, so memos keyed
by a store handle or node address cannot match a later fork reallocated at the
same address, and clears the unbound-name suggestion snapshot that names the
fork.

Checked semantic consumers use `compiler_semantic_lint_facts.CompilerSemanticCheckRequest`
for a source, file, or package entry. The request carries the existing job,
cfgs and roots, a caller-owned facts arena, and a borrowed consumer callback.
`checked-generated-source` is the caller's assertion that the physical input is
a checked-in generated file; generated declarations and expression expansions
remain synthetic. The collector supplies `compiler_check_core.CompilerObservedCheckRequest`, which
runs the canonical checked-program pipeline once and invokes publication before
checker pools retire. The ordinary CLI does not import the collector module.
The observer belongs to the shared context, separately from the hot body-analysis
descriptor. Context rebuilds carry it explicitly, including a suppressed probe.
It is installed only in the final checked context, and is removed before checker
state or facts storage can be retired. Macro probes and discarded
speculative checks cannot publish observations. A disabled observer allocates no
snapshot, walks no additional AST, and does not extend body-fact lifetimes.
A balanced count of observed jobs lets disabled hooks skip observer state reads.
Nested jobs preserve that count; their own context still selects the observer. Binding
token capture samples its parse-control option at the existing capture boundary
and saves/restores it with that scope, so disabled token hooks inspect no dispatch
views or source tokens.

`compiler_semantic_lint_facts.CompilerSemanticFacts` is a read-only capability.
Count and lookup operations return owned records in the consumer's active arena;
the capability itself is valid only until its request's facts arena is destroyed.
Consumers finish the callback, destroy that arena before the next entry, and use
the host driver's normal file-job cleanup for checker, pool and interner owners.
The owned driver scope is exercised by the batch lifetime test. The check result
contains diagnostics and advisories, never a facts or checker capability.

Expression IDs, function indexes, declaration ordinals and lexical scope IDs are
local to one snapshot. Persistent consumers derive anchors from owned module,
name, path and declaring-token spans rather than retaining those ordinals or a
`TcTypeEnv`. Shared resolver hooks publish the selected lookup key or member
handle, including definition-site macro hygiene. Scoped bindings retain their
per-job stack epoch, slot and generation together, so temporary SPMD imports cannot overwrite
an active slot version and recycled slots cannot identify an older local. Declaring
spans come from opt-in parser tokens and the checked initializer's source span;
checker markers and imported captured bindings do not create declarations.
Let scopes use their body IDs, which survive by-value SPMD rechecks. Rechecking a
source body for SPMD reuses its source-function identity. `try` compatibility
uses `tc-try-query`; foreach and SPMD bodies forbid early exit, while a nested
lambda establishes a new return owner. Observed SPMD classification calls keep
that policy scope around by-value operand rechecks, including let initializers;
the scope is tied to its function owner and closes on both success and error.

Source and exact macro-argument provenance can authorize edits only when the
expression also has a reliable result and a complete source span. Unknown,
synthetic, unresolved, poisoned and dependent facts fail closed. A failed check
after observing poison is dependent rather than a new unresolved primary error. An imported
generated nominal may have an owned declaration identity without an editable
defining-token span. The snapshot retains no pooled types, intern spellings,
parser sidecars or mutable checker environments. Lint policy and command/LSP
adoption are separate consumers of this interface.

File, package, check, test and semantic-index entry points pass their actual cfg
environment through the lowerer/typecheck interfaces; a cache-scope String is
only an identity key and cannot replace those semantic inputs.
Declaration-producing macro expansion threads that environment through scratch
generations and reparses both `Decls` and `Module` output with that same
environment. Generated predicates use the canonical parser evaluator;
constructing an empty dispatch would silently drop enabled declarations. Syntax
head classification does not evaluate predicates and reads the cfg-free
keyword index directly, refreshing its cached base for the current intern
table/generation without appending invocation bindings. The lowerer's closed
core-macro Clone handoff supplies its explicit
empty source-language cfg set. The `generated_cfg` native fixture and interleaved
cfg driver-state smoke guard this boundary.

`Decls` splice admission is keyed by the owning module, output segment and
expansion identity in the job-owned structural intern session. A compatible
repeat deduplicates rows in that scope. While the original splice is an
ancestor of the current call, the memo retains pending `Decls` calls in the
walk so recursive expansions reach the depth limit. Another module still
receives its imports and local declarations. Explicit module switches split
the output into segments, each admitted under its actual owner and its marker
count. All marker rows and the original declaration interleaving are preserved.
A consuming module that is also an explicit target keeps its local segment apart
from the target segment. Incompatible output under one owner/segment/identity
still diagnoses. `decls_module_scopes` and `serialize_module_scopes` exercise
independent generated modules and shared enum payload serializers, and
`decls_self_target_scopes` self-targeting consumers; the memo scope and re-arm
tests cover owner and segment isolation, collision probing and invalidation.

The expansion walk splices each macro's output into a segmented program view
and continues over it. Each generated segment inherits its caller's expansion
depth plus one. The suspended suffix retains its depth, and separately loaded
source starts at depth zero. A `Decls` call beyond the expression-macro depth
limit reports E0504 at the invocation span. A splice costs work in its delta
and the module it expands in, never a rescan of the whole program (#8120).
Segment nodes and the emitted prefix index their module-marker and import
rows, so a module's local environment and the import-alias index read those rows
plus the target module's own rows. Each cached top-env layer records the resolution generation
at which it last re-resolved its unresolved signatures. Only a new walk, a
splice with a nominal type, import or module row, an import marker, or a lazy
import stub advances the generation, so function-only splices skip the pass. A
splice that keeps the context's flat program keeps its module declaration
index. The `macro-segmented-program-events` test and the generated-declaration
typecheck cases cover the event index and the re-resolution boundary; the
`expansions` compiler-scaling row measures expansions within one module.

The segmented module-alias index can survive a committed fresh, undotted
function-only splice replacing an unaliased `Decls` placeholder in a non-root
module. Its macro-state owner, source-name identity, segmented view and splice
generation, resolution generation and lazy-stub count must agree. Retention
advances the count and splice stamp without changing completeness or event
order. Negative and lazy-derived answers therefore describe the same relation.
Root shadows, other declaration forms and incompatible views rebuild; other
import-derived caches still invalidate independently. Selected-item replay
remains independent of module-alias indexing.
View and lazy-stub mutations invalidate query readiness at their boundary.
A splice keeps its old payload unpublished until the commit validates its
proof and restores readiness; qualified lookups need no repeated proof scan.

A cached segmented module view may continue across a splice containing only
fresh, undotted function declarations in that non-root module. The first carry
clones the old local overlay into the persistent store owner over the new top
environment. Later carries copy only the top-environment delta above that
owned view, then apply the new rows through the canonical local binder. A
qualified delta key already present among local names retains the rebuild:
the local binding must shadow that new top-level key. Unsafe markers follow
the complete delta spine. The continued name map records root shadows and every previously
decided local name, including always-bound unsafe functions. A collision,
unqualified-import overlay, unresolved overlay type or pending alias, changed
store, detached base, root/flat view, or other declaration form retains the
canonical rebuild. Pending-name resolution-generation checks remain active.
Publication runs only in the environment store's owner, after the
generational expansion returns. Replayed overlay types are cloned there;
new cache payloads and name-map growth also belong to that owner. The cache
records whether its view still borrows generation-owned type boxes or has
completed that first copy; only the latter can accept delta-only carries.
A changed type-resolution generation also retains the rebuild. A different
ambient arena retains the rebuild, without changing generation bookkeeping.
The old view is unpublished before a delta can fail. Only the expansion
module is retained; other module cache entries remain invalidated.

Unqualified import-cache invalidation resolves its existing key-array descriptor
once, then clears every module-key slot unconditionally. The descriptor stays
stable throughout the clear. Name/value slots remain unreadable until their
module key is populated again. Fresh-allocation zeroing cannot clear this live
storage: a virgin arena may contain overwritten keys. Valid source-name
table/generation pairs retain the cache; each job owns its own key array and
invalidation controls.

Macro and CTFE diagnostic raises supply a `CompilerMacroKind` to
`ctfe-diagnostic-at-expr`. The shared code transport preserves an existing
parse/typecheck/load code, while a `comptime-error` String always receives the
author-error cause. Generated declaration parsing consumes the tagged parser
result before the legacy text-only adapter strips its code. Typechecker
canonicalization derives the category from the retained code and leaves
spans, labels, notes, help and fixes intact. Native CTFE callbacks encode the
same codes in their existing diagnostic String slot; the dispatch boundary
classifies fuel by its status value and keeps a code ahead of dependency
attribution text. No diagnostic schema or successful expansion path changes.
The code/owner inventory is in [diagnostic-codes.md](diagnostic-codes.md).

Declaration diagnostics look up a recorded origin only when their own span is
absent. The parser's origin index keeps direct slot records and alias ranges
separate; insertion order decides which record wins. Long alias chains use
disjoint segments for each origin domain, with repeat aliases excluded from
semantic occurrence lookup. Rebuilding a key reuses a geometrically grown
reservation. Reader resets invalidate all index generations while retaining
capacity. The parse smoke covers precedence, domain differences, interleaved
rebuilds and reset isolation. During one declaration walk, the poisoned-name
list only appends; cached module environments bind its new suffix only when
both source environments retain their store, head and scoped-state capability.
The `tc-poison-module-env-cache-identity-and-suffix` test guards that identity.

Semantic occurrence runs belong to `CompilerParseState`, paired with its
interner, and survive file scratch teardown and cached loader reuse. Its lazy
arena stores fixed 1024-entry segments: separate i64 written-name and packed
span columns, a u8 kind column, and a run directory. The shared AST span encoder
retains signed i32 start lines, u12 columns and line deltas through 254;
exceptional spans use exact i32 overflow records. Conversion from reader i64
coordinates happens before packing, with the same casts as the run accessor.
Names, declaration keys, slots and alias ranges retain their full i64 width.
Run directory entries retain a reader boundary for precedence against unchanged
reader aliases and a serial for stale-handle checks. Compaction updates those
boundaries. During file loading the parser builds forms in file scratch and
appends expression and type rows to the receiving pool. During the diagnostic
parse its type cursor selects file scratch for row payloads. Pool segments and
the dedup index keep their usual owners. On success the parser finalizes nested
module lists before their parents and copies the appended rows’ out-of-line
data into the pool owner without changing child IDs.
Span slots and nested declaration list keys stay valid. Intern-backed
AST text has owned bytes. Declaration collectors and semantic-origin vectors die
with file scratch. Lexer buffers and reader rows retain their scan owners.
On failure the parser truncates its AST tail. The loader copies the diagnostic
to the caller and rolls back reader and origin rows before releasing scratch. Origin
serials do not rewind. Reset invalidates handles before destroying the payload
arena. Driver file cleanup retains the owner while session caches remain live.
Production registration and lookup carry the parser capability through cfgs,
`TypecheckRequest` and `TcJobState`; returned runs retain that capability and
generation. Named standalone adapters use the existing default parser state.
The load lifetime ledger's `reader-origin-storage` includes both the reader and
semantic owner; allocation-profile snapshots expose them individually, including
segment directories, overflow storage and retained slack.

Lexer tokens are scan scratch. Their geometric growth replaces dedicated
storage after moving the live prefix, then retires the superseded owner and
restores the caller's active arena. Token storage is not published until
scanning returns. Token literal payloads remain in their source/interner
owners, so growth preserves records and indices without retaining all previous
capacities. The spanned reader pool is the only s-expression tree; plain data
reads (lockfiles, TLCI metadata) use its `data-result` mode. It also owns
declaration/member origins. Rows live in fixed 1024-row segments that never
move or get freed while the pool is live, so a borrowed view of a list's
children stays valid while the parser and the macro expander keep pushing rows.
A list never straddles a segment (the rows it skips hold an inert filler), and
a list longer than a segment gets one dedicated array. Truncated long-list
storage reuses a sufficiently large array found in its covered directory slots,
restoring fragmented mappings. Long arrays grow geometrically, keeping both
repeated and increasing forms' storage bounded. The load handoff copies
the live prefix into an exclusive owner, in whole segments, without changing
row ids; a handoff is the only point where rows move. Subsequent growth appends
segments to that owner. Reset revokes exclusive ownership before another load
session can share the reader arena; pre-handoff growth must preserve that
shared arena. The final handoff compacts the prefix again after lowering. The
compile-profile verifier checks retained arena bytes before that compaction,
and `src/tests/scan_storage_growth.tl` covers retained growth in place, the
handoff's owner retirement, failed reads and shared-session reuse. Whole-load scan release empties the
token scratch, while reusable sessions retain their current capacity.

Reader rows are Copy. `Sym`, `Str`, `Int` and `Float` rows carry intern ids,
so a row's text lives as long as the active intern table, not as a String the
row owns. Origin records are written and scanned by marker id (reset-aware
builtin ids). The views render Int and Float text as a shared view of the
interned spelling. A consumer that keeps a spelling past an intern reset copies
it out, as the parser's literal AST nodes do (`reader.sp-text-copy`).

Canonical and ReSpan records expose their full logical node IDs and four i32
coordinates. Physical slots use 16 bytes: both complete i32 IDs occupy one
word; the other holds the signed start line, two u12 columns and line deltas
0–254. Other coordinates use tag 255 and an exact logical record in the table's
owning arena. Accessors decode by value; packed and overflow pointers never
escape. Logical setters own their input while synchronous private byte writers
consume it. Shared table headers retain the arena owner and recycle overflow
slots across wide-to-compact rewrites. Segment-zero growth copies physical
slots without duplicating overflow ownership; snapshots keep the same table
address.

Macro generation copy-out persists expression payloads in place: all expression
ids, wrapper targets, and wrapper spans remain unchanged. It shares the row-write
and protected-node journal operation with ordinary rewrites, but retains the
existing provenance slots and span records. Registering those wrappers again
would duplicate per-use re-span records. Semantic rewrites still use the
span-updating setter, and whole-program compaction rebuilds provenance for its
new ids. Only final macro compaction may consume source span slots as forwarding
IDs. The consuming entry clears the aligned, fixed span-slot segments once,
including their writable unused tails, with an unconditional fill. Zero then
marks an unvisited expression; destination ids are stored plus one. Source
provenance becomes unavailable before traversal: the exhaustive child/declaration
walk reads raw rows and reconstructs canonical and ReSpan records from wrappers;
subsequent path copies and cache clearing read no source spans. Other compaction
callers preserve source provenance. Test builds poison the consumed source's
shared span-base table so reads through any context view fail.

The IR source-span table (`CompilerSourceSpans`) keeps two dense lists of flat
inline records: function entries (symbol, path id, span; 32 bytes) and
instruction entries (value, store or bounds key, path id, span; 48 bytes). The
records carry no variant tag, so a slot costs exactly its fields. An append with
spare capacity writes the shared slot and growth copies the live prefix;
escaping a table copies only that prefix into the current arena, which leaves
no pointer into the arena that built it.

A copied bounds check derives its unique ok-label from the original check.
Recognized clone suffixes let span lookup recover the source location without
crossing function ownership. The unsigned-bound entry check uses the same
copy-0 suffix as unrolling and single-block versioning; its exit check retains
the original label, so both abort sites remain distinct and located.

When the unsigned-bound header is also its latch, phi incoming edges are mapped
and the first post-phi check is removed before the latch tail is replaced.
Body calls retain their order, and the entry copy checks before the first
call. The exit re-test and trap retain the backedge operands, including negative
indices; both new exit predecessors replace the old latch in exit phis.

The ordinary, PIC and owned package driver paths share checked-pool ownership through
`compiler-driver-state-begin-checked-lower!` and
`compiler-driver-state-finish-checked-lower!`. The handoff records its original
allocation arena, source-pool owner and destination pools in the driver's
retained surface arena. Generation or macro compaction may retire the source
arena before lowering returns, so bookkeeping must not live there. Finishing
copies failure diagnostics to retained storage, adopts committed pools or
destroys unused destinations, restores a live allocation arena and clears the
lowerer's handoff. Callers consume the returned result and pool context;
they must not duplicate these release and adoption decisions.

Package inline-test preflight owns AST/type pools and scratch storage per
source file. Its cfg-name snapshot owns copied strings across per-file intern
retirement. Pool-backed caches and derived dependency surfaces are cleared
before the pools are destroyed; replacement session carriers live in the
enclosing arena. The scalar scan for inline tests also releases its file text.

Package doctest discovery uses a separate frontend lifetime through
`compiler-driver-load-package-paths-with-runtime`. Earlier frontend consumers
must be finished: discovery resets reader origins and analysis caches, while
the caller retains manifest/root/dependency strings and its admitted catalog.
The temporary load session
borrows the enclosing package's admitted dependency catalog and owns its parsed
AST/type pools, interner, caches, and hydrated dependency surfaces. It copies
ordered path strings or a diagnostic into the caller's arena before restoring
the enclosing session, interner and builtin state and releasing those temporary
owners. The serial parser advances the active interner's scalar cursor, so this
load session uses the serial adapter that captures that live cursor. Binding an
explicit pre-parse interner snapshot here can silently omit imported modules.
Returned paths use absent owner/provenance IDs (`-1`): the builtin for the empty
spelling is itself an intern ID and cannot cross this
boundary. Releasing the borrowed catalog would invalidate the enclosing
package's native mappings and is forbidden.

After discovery, package doctest file reading and fence extraction use another
scratch lifetime. Only live example/error rows, including runnable output
expectations, are copied into the checker arena. Source bytes, line buffers,
and fence-scanner temporaries are released before typechecking. Both source
and file callers share the same extracted-example checker, preserving order,
counts, diagnostics, and the existing adjacent-path deduplication rule.

Every example is its own program.
- **Runnable examples** compile after a full driver file-state reset.
- **Check-only examples** reset the interner to the session floor first (`compiler-check-reset-interns!`, as lint does per file). So nothing an earlier example or file interned or generated reaches them. The session's program cache survives, so examples still share loaded dependencies.

A batched run therefore gives each file the result it gets alone (#8580). `scripts/verify-doc-tests.sh` fails a batched run that fails while every file passes alone; its per-file probe only locates failures.

A session's program cache hands every later check the same parsed AST
([#8757](https://github.com/JoNil-Botta/typelisp/issues/8757)). Typecheck rewrites
a few parsed nodes in place:
- a dotted local field becomes a projection;
- macro hygiene renames;
- an expected bare variant is retargeted.

Hygiene commits a uniquely owned produced span wrapper directly into its
original node after rewriting its children. Registering provenance on a
temporary wrapper and then rolling that wrapper back can invalidate the
committed node's source owner. Captured and shared wrappers remain copied;
the produced-node ownership check guards every direct commit.

The rewritten nodes' new children lie above the session's AST floor, which the
next reset discards. So the AST pools journal every in-place write to a node
below the floor (`ast-node-protected-note!`). A cached session's pool reset
restores those nodes, newest first, before it truncates to the floor
(`ast-node-protected-restore!`). Each check therefore sees its cached programs
exactly as parsed, so none of these can inherit an earlier check's rewrites:
- an LSP edit;
- a later `typelisp test` file;
- a later doc example.

Raw expression-pool capture publishes all eleven state words, including the
span sidecar, record-table addresses, record counts and rollback-order flag.
The table words retain their existing pool owner; capture must not create
replacement storage in the caller's temporary arena. Installed contexts
and fresh snapshots therefore observe the same published span generation.

The lifetime tests in
[`compiler_package_discovery_lifetime_tests.tl`](../src/tests/compiler_package_discovery_lifetime_tests.tl)
exercise arena reuse, path and diagnostic ownership, session restoration,
subsequent checking, target changes, cfg snapshots, admitted native mappings,
and runnable/failure metadata. Ordinary
`clone` is not a valid way to escape flat-node compiler ASTs: their pool-backed
payloads require the loader's pool-aware compaction or an explicitly owned
pool lifetime.

Every source file a load session consumes is read through the session's source
provider (`compiler-load-session-state-read-source-text`), which normally reads
the file. An overlay check (`compiler-check-file-with-overlay`,
`compiler-check-package-entry-file-with-overlay`) installs one admitted
[`compiler_source_overlay`](../src/compiler_source_overlay.tl) generation on the
serial session for the duration of the check. Imports and packages resolve
exactly as before; only an admitted resolved path is then answered from the
overlay's bytes. Overlays replace `.tl` sources outside every stdlib root, never
manifests, so they cannot change which file an import names. While a provider is
active the program caches are bypassed, and every consumed source (disk,
embedded stdlib or overlay) is recorded once, in first-read order, in a ledger
allocated in the caller's arena, together with the other disk inputs that decide
what the check sees (manifests, a dependency's TLCI image). A source read twice
with different bytes or a ledger over its limit rejects the check, and so does
an admitted source a passing check never read. Re-reading the ledger's disk entries (`compiler-source-ledger-stale-paths`)
lets a caller that later writes files detect inputs that changed in between.

Package runtime emission uses `CompilerDriverPackageRuntimeScope`: its carrier
lives in an outer job arena, while source pools, parser allocations, interner,
analysis state and derived dependency surfaces have explicit temporary owners.
The child loader borrows the parent's admitted catalog. After every load result,
including failed imports, the driver captures the live pool/interner/builtin
state before cleanup can inspect it. It captures again after path/export
preparation, before generation installs that explicit interner. Published
dependency facts are copied into the retained runtime state before source
retirement, preserving composite-prefix status and clone observations. Cfg snapshots re-intern copied names;
`sym-i64-copy` detaches the import environment's backing chain while its symbol
IDs remain valid. Linker strings are deep-copied into the caller's arena.

Composite dependency facts cover the declarations copied from admitted fragments,
not every declaration before the last fragment. The reusable span can also contain
context-only module/import markers and stdlib source with embedded provenance.
It ends before the first entry-owned semantic declaration, and for the macro walk
before the first source expression that still needs macro expansion, using the
same structural and call gates as the ordinary expander. That declaration and
all later ones take the ordinary walks. Typechecking, and any later macro plan
in the same use, reuses no more than the first macro plan hydrated and stops at
the module marker governing that plan's cut, identified by its ordinal among
all module markers. Generated-declaration normalization and template
specialization run
between the walks and may drop or replace declarations, but they keep module
markers in order, so no declaration the expander changed reaches the
typecheck prefix. An empty span clears the composite facts before either walk
can skip them.

Runtime lowering shares the ordinary/PIC checked-pool handoff. Both ordinary
functions and generated package SPMD specializations escape through
`lower-function-seq-escape-to-ir-arena` before checked frontend retirement.
The generated specialization path must retain complete parameter, block and
instruction storage, even when no ordinary function contains an SPMD call.
Final assembly, diagnostics, export source and encoded checked surfaces
belong to the enclosing arena before scope release. Release restores parent
selectors in that arena, then destroys child-owned storage, including the
backend's private lazy and representation arenas. It is idempotent so early
loader errors and the final artifact path share one cleanup owner. The
backend's terminal release API forbids later emission through that state and
leaves its borrowed emission and carrier arenas with their owners.
Native export compilation starts only after runtime cleanup. A failed checked
lower releases a still-live source/checked pool before replacement; a rollover
abort must not revisit its already destroyed original context.

Dependency verification records `runtime-finished` from the runtime child's
load session immediately before its first release. Surface hydration and skip
counters belong to that child and cannot be read from the restored parent.
The later `finished` record describes the parent's admitted catalog before
mapping release. Verification must retain both boundaries without extending
frontend storage lifetimes or treating cleared parent counters as runtime work.
The package surface capture's fixed state cell survives those lifetimes too.
Its expanded AST payload is consumed before frontend retirement; encoded bytes
and copied error text belong to the result arena selected when capture starts.
Taking a result detaches its value before clearing the cell, so both success
and failure can leave an inactive state after the former result arena retires.

The standalone prelude producer is invoked by the surface command in
`tools/embedded-stdlib-tlci/build.tl`. Its cold loader, typechecking,
result carriers and payload encoder must not be duplicated in the root compiler
package. `compiler_prelude_surface_producer.tl` shares only deterministic
module-set construction with the package producer: deduplicate paths and sort
by surface identity order. Exact package-root lint detects uncalled producer
declarations, while embedded-stdlib and package-surface parity gates exercise
the real producer entries.

The embedded TLCI deployment uses independently compressed ordinary images:
one prelude surface and one native image per macro identity, with one shared
canonical Huffman model. Its authenticated index fixes all names, bounds,
lengths and model bytes before lookup or allocation; sorted unique identities
permit binary search. A requested body is decoded under the total output bound
and admitted by the ordinary TLCI integrity, platform, ABI and host-import
checks. Each native image must contain the requested identity. A decoded
surface is not an executable catalog.

The immutable index and decode tables have a dedicated process-lifetime arena.
Multi-entry `compile --batch` retains only the decoded prelude surface in the
batch driver surface arena, before the first entry allocation baseline. Nested
surfaces borrow that owner, and both successful and failed batches unpublish
it before retirement. Native frames map independently within each expansion
pass; cached handles retain their loader generation across intervening frame
lookups. Pass close releases every mapping, revokes those handles and clears
terminal-shell and failure state. Fresh source provenance remains mandatory
for every use. No AST or macro result enters either byte/model cache.

Inspection reconstructs the canonical ordinary catalog by joining independent
code regions and rebasing their pointer fixups and host-import slots. The
builder emits that same ordinary catalog separately. Exact reconstruction,
source mutation, producer provenance, the complete identity census and the
payload compression bound remain required gates; indexing does not retire any
of those checks.

The runtime lifetime tests cover repeated checked errors, macro errors, failed
imports after a successful import, parent restoration, and emission at all optimization levels for both targets. The copied environment test destroys the
source arena and checks duplicate bindings, zero values and snapshot isolation.
These focused contracts complement complete package build and platform gates.

Test batches and package tests isolate each file in a `TlTestEntry`. The frame
installs its own AST/type pools, load session and serial typecheck job while
borrowing paths and package metadata from its caller. Lowering and one-shot
emission retain explicit state until their output has been consumed, then
release private indexes and operand/representation tables. Complete backend
results remain in their outer emission arena. The entry finish operation clears
aliases before freeing pools, retires all job-owned cache payloads, restores
parent selectors and destroys the entry arena on both success and diagnostic
returns. This lifetime applies to every ordered entry; it does not split or
restart the batch compiler.

Inline-test harness construction prunes runtime declarations before typechecking.
An unresolved dotted name may be an imported member or a projection from global
storage, so reachability retains both the final member and the first source
component. The normal fixed point then retains a referenced global's initializer
dependencies. Hygiene and module qualification are normalized against the captured
intern session; dotted projections must not consult another installed pool.
Unrelated globals remain pruned. The global-field inline fixture and harness
retention test guard this boundary.

A global's IR initializer takes one of three forms:
- **A constant value**, emitted as static data.
- **`RuntimeGlobal`**, naming the hidden `__global_init_*` function that the
  entry code calls before `main`.
- **`StaticArray`**, the exact little-endian element bytes of a fixed array of
  constant scalars (#8369).
  - It appears only as a global initializer. The optimizer copies only `I64`
    initializers into instructions, and the backend's operand load rejects a
    `StaticArray`.
  - The backend emits one writable copy per global behind the cell and never
    deduplicates them, so the cell keeps the pointer representation of every
    `(Array T N)` value.
  - Reachability removes an unused `StaticArray` even at opt0. At that level
    every emitted function body and retained global initializer is a root;
    all other globals and all functions remain unchanged. A program without
    `main` conservatively retains all data for its unknown external callers.

Migrated mutable typecheck caches, indexes and traversal state belong to the
compiler job's `TcJobState`, so resetting or destroying one job cannot disturb
another's migrated state. Persistent lifetime-outlives answers use lazy fixed
storage in the job's existing type-resolution cache. Entries retain scalar
store/head and lifetime identities only; store retirement epochs, structural
session owner/reset generation, installed intern owner/generation and the job's
reset epoch
reject stale or reused identities. Allocation always selects the job owner
arena, including when a function scratch arena is current.

Call lifetime substitutions retain invariant-binding facts in the existing
append-only substitution store. Their negative metadata keys cannot alias a
source lifetime id; a sibling retry sees only its own tail. An invariant
occurrence may fix a compatible earlier covariant bound, and the substituted
call is checked again against every argument before acceptance.

The module declaration/import index has a lazy typed header in that job's
state directory and an independently retained payload arena containing only
integer module keys, shape codes and declaration positions. Its stamp uses the
owning source-name table identity/reset generation, never the installed
interner. Splice invalidation revalidates an unchanged module/import shape;
file-result cleanup and terminal retirement clear all header views before
destroying the payload. A different job or scratch arena may be current during
allocation or cleanup without becoming the owner.

The SPMD helper recursion stack tracks active bodies, not completed calls.
Push materializes an immutable parent snapshot before publishing the child;
success and error paths restore that parent. Dense stack nodes belong to the
compiler job arena and remain valid across function scratch rewinds.

A value that is a pure function of intern ids is not cached at all: a stdlib comptime syntax type is recognised by decomposing
the structural module key of its canonical id, and comptime helper prefixes are
compared with the builtin ids directly. Generation-stamped mirrors of such
values only add state that must then be reset and isolated. The families that
still await migration are tracked in #4960.

Dotted enum-alias fallback reads spelling metadata only for source-name IDs.
An unresolved structural symbol key is already a semantic identity; it cannot
be reinterpreted as an index into source spelling tables. Both alias-key and
variant-handle fallbacks reject IDs outside that table's domain before reading
leading segments or dotted tails.

Each compile and each `compile --batch` entry resets the interner. Those resets
cost what the compile used, not the tables' capacity (#8520).
- **Hash maps.** The source and generated maps log every slot an insert fills.
  The log travels with the map arrays: a state owns it, and it is installed and
  captured with them. So `intern-compat-state-reset!`, `reset-to!` and the
  installed-global resets empty only the logged slots.
- **Fallback.** Past an eighth of a map's capacity the log saturates, and that
  reset clears the whole map.
- **Why a log.** An id range cannot stand in for it, because the state path and
  the installed globals keep separate source cursors.
- **Structural table.** Its reset clears by record in the same way.

The move checker stores an ordinary cleanup-owning `let`'s obligation in its
lexical locals entry and its discharge in the existing place-path facts.
Private owner-count and loop-depth entries use reserved negative map keys;
source and structural name identities are nonnegative, so these snapshots
neither alias bindings nor depend on an installed intern pool.
Owner metadata preserves exact loop depth across the expression pool's range,
so an inner loop exit cannot require discharge of an outer loop's owner.
Shadowing snapshots and restores the outer binding's facts. Normal exit edges
check every owner they leave before diverging arms are removed from joins;
normally completing paths must agree on obligated roots. Transfer through a
value form proves that every normal result names the same visible owner,
using that job's original expression IDs and recorded divergence facts.
`never` paths have no normal cleanup edge.
Lambda bodies start from their capture locals so their exits cannot discharge
or require the enclosing function's obligations or inherit its loop depth.

`AstType.Invalidate` retains a parameter's lifetime destruction effect through
callable identity, substitution, reflection and surface serialization (schema
12, type tag 39). Parameter binding exposes the inner type while a lexical
marker records the enclosing callable's effects. Its obligations reuse the
existing per-exit engine, but only canonical safe destruction or forwarding to
another effectful parameter discharges them; ordinary ownership transfer does
not. Calls substitute all effect lifetimes before applying the existing arena
move, borrow, active-target and atomic-user checks. Lowering erases the wrapper
from physical parameters without changing their ABI.

The comptime evaluator has no import scope. Before a source `(comptime ...)`
fold or a fixed `make-array` length is evaluated, typechecking and lowering
resolve each type literal of the expression in the current module
(`tc-ctfe-env-for-comptime`) and pass the resolutions with that one evaluation's
environment. Layout and reflection queries therefore see the declaration an
annotation would name, not the spelling: `(type other.Point)` through an import
alias reaches the layout of its defining module's `Point` (#8112).


Both typed array forms require a ZII element from `tc-type-zii-class` in
`src/compiler_typecheck_core.tl`. The classifier supplies the reason when
the all-zero representation is invalid. Inline strings and dynamic-buffer
headers are ZII, as are enums whose tag-zero variant has all-ZII fields
(see SPEC §5.12.1).

Fixed `make-array` clears its reserved frame slots. Large fills use
`tl_mem_fill8`, which always writes the slots. Private `__tl_make-array`
checks the runtime length before allocation. Literal zero lengths use the
all-zero descriptor directly. The runtime path uses `tl_array_zero` on the
allocated backing bytes, and the fill may elide writes to virgin pages.
The explicit dynamic-array literal has its own element evaluation and
store path.

A field store into a packed (register-resident) struct local writes through
the local's frame address and then reloads the packed value
(`lower-refresh-register-resident-root-after-store`). RHS field writes and
mutable-reference calls therefore reach the same selected value, and no stale
sibling field is restored afterward. A by-value array, struct or tuple receiver is its variable's own storage
(SPEC 5.10). While the value of a store into a captured place is lowered, the
receiver's root binding (`lower-store-receiver-home-var`) is pinned to that home
(`lower-state-home-pinned?`): a whole-variable `set!` in the value copies into
the home instead of repointing the binding at the value's fresh storage, and the
store then lands in the variable. Field, tuple-element and array-element places
share this path (`lower-store-expr-into-receiver-place-result`), so the rule needs
no runtime flag or guard. `replace!`, which returns the old value, retains its
separate place lowering.

Zero-sized struct-field reads produce the canonical unit value after evaluating
the receiver exactly once. They emit no field address, memory load or packed-word
extraction, including trailing fields beyond a register group's final word and
projections through checked/raw references. Named lookup still validates the
field. A pattern binding materializes a non-variable result only when the local
environment requires a variable. Unit equality evaluates both operands in order
and chooses its boolean result without a machine comparison; an operand's exit
still stops subsequent evaluation. This does not change structural tuple/array
call-transport admission.
Borrowed patterns bind zero-sized Copy fields to that same canonical value;
non-Copy fields retain the reference-valued place and ownership path.

Memory-class aggregate expressions carry addresses into inline storage. An
initialized inline aggregate global keeps one static home: whole-global
assignment copies the value's bytes into it (`lower-global-storage-assignment`),
as an assignment to a local or parameter does. A place captured before the
replacement therefore still names that binding, and the store allocates
nothing, so a temporary arena cannot own any part of a global. The private
`tl_alloc_global` runtime entry and its atomic arena remain available to the
runtime-leaf mask, which emits them only when referenced; no compiler-generated
global store references them. Global initialization and ordinary heap
allocation use `tl_alloc`. Internal mutable diagnostic state keeps its latest
unbound-name snapshot in one fixed array slot, avoiding a new retained global
container for every lookup and reset.

`lower-local-assignment-value` gives a loop-carried memory-class local its own
inline storage before rebinding it. The source can arrive through a field,
enum payload, fixed-array projection, conditional merge, or nested loop; the
copy must not depend on incomplete address-provenance tracking. Otherwise a
later call can overwrite a retained result slot even at opt0. Raw pointers
copy only their address. The native `loop_carried_enum_payload_snapshot` and
`loop_carried_raw_read_snapshot` fixtures guard this boundary on both targets
at every optimization level. Address generation uses `lower-emit-gep`, also
shared by byte-offset projections through `lower-gep-byte`.

A field or tuple store into an array element (#8932) retains the selected
array descriptor, index and inline field offset until the replacement value
has been evaluated (`lower-capture-array-store-place`). The snapshot rules of
`lower-store-index` and the descriptor capture prevent later receiver/index
writes from retargeting the store. `lower-store-place-address` then checks the
current length and uses the descriptor's current buffer. A projection through
a box or reference reads that indirection before the value runs, so its
intermediate bounds checks remain eager. An inline fixed-array field of a
dynamic-array element, as in `(set! (array-ref (array-ref a i).cells j) v)`,
keeps `a`'s descriptor as its root: indexing `cells` checks `i` before `v`,
and the store checks `i` against the live length again and addresses the
buffer current after `v`, so growth of `a` in `v` does not strand the store in
the old buffer (#9057). Borrow and `replace!` address selection continues to
use `lower-mutable-place-address`.

A by-value memory-class `Struct` or `Enum` parameter arrives as the address of
the caller's storage, yet SPEC 4.7.2 makes it private callee storage (#7901).
Only a Copy aggregate's caller can still read its argument after the call: a
move-only argument's source is moved, so writes to that storage during or
after the call are unobservable to safe code. `tc-param-storage-resolved?`
(memory-class and Copy, memoized per nominal name) therefore gates everything
below. Two copies keep the rule true without copying every parameter:
- **Callee side.** The move checker seeds each such parameter as the origin of
  its own storage. `tc-param-storage-note-write` notes the parameter when a
  field, element or `replace!` write, or a `&mut` borrow, reaches its storage,
  including through a local that aliases part of it. Each checked body (named
  function or lambda) records the mask of written parameter positions
  (`tc-body-param-write-fact`). `lower-bind-source-params` copies exactly those
  parameters into frame storage on entry; a body with no recorded fact (a
  synthesized clone helper) copies every one if it writes anything in place
  (`lower-expr-writes?`). The copy's fresh var lies outside the source
  parameter range, so tail calls stop forwarding that parameter; read-only
  callees keep reading, and forwarding, the caller's storage.
- **Caller side.** An argument is copied before the call when its storage
  could change while the callee reads it (`lower-call-arg-copy?`, as each
  argument is lowered): its place is a global value's storage, or
  `lower-call-args-snapshot-mask` finds that another argument of the same
  call borrows its local root `&mut` or passes it as a mutable reference. The
  move check records the local roots each body borrows `&mut`
  (`tc-body-mut-borrow-scope`), so only those are candidates, and a body that
  borrows none skips the scan.
`ptr-addr-of` is not a write here: the compiler's shared-view idiom reads
through it. Raw-pointer writes into an argument stay the unsafe code's
obligation.

Tail-call selection proves that each effective argument's storage survives
release of the current frame. Direct and indirect calls use the callee's
formal types and `tc-call-effective-arg-expr`, including implicit borrows;
a scalar field's source type does not reveal that its address is passed.
References, slices, strings-as-views and inline aggregates require a proof:
an unchanged parameter, a reference-parameter reborrow, caller-owned
memory-class parameter storage, a typed global binding without a local IR
binding, or a supported heap projection. A shared
borrow of a dynamic-array or String variable is safe because it lends the
variable's heap handle. A shared borrow of a scalar or register-resident
variable is not: lowering copies the value into a frame slot of the borrowing
function, never into the current arena, which a `with-arena` or `in-arena`
around the borrow may rewind or destroy while the reference still borrows the
live variable (#9297). The frame slot is sound because the borrow never
outlives the borrowed binder's storage, which ends no later than the frame:
for a lambda's capture the ownership graph retires the capture at every
return of the lambda, as it does a by-value parameter, so a borrow of the
capture cannot be returned or stored past the call. Such a call stays an
ordinary call, like a borrow of a local aggregate. Local reference/view aliases, unknown call results and
Copy aggregates materialized from heap elements do not acquire a proof.
Slice-pattern rest views inherit a proven external scrutinee's storage;
their IR IDs are retained in a persistent set so lowering-state forks do not
share new facts. Reassignment of a proven frame-sensitive binding invalidates
both that set and the parameter forwarding range. Unknown provenance retains
an ordinary call and return; borrowed
match arms use the same tail-call selection.
`lower-match-borrowed-enum` shares scrutinee evaluation and payload binding
between value and tail continuations. A register-resident scrutinee's spill
remains frame storage; it grants no external-storage proof.

Address-exposed register groups own contiguous stack pairs indexed by final
variable ID. In a function that exposes any group address, all group second
words use that canonical pair region; mixing a one-word-stride map with
exposed pairs aliases distinct live values. Ordinary first words remain in
the scalar slots. A zero-storage addressable-group bitmap proves that a
function can retain the compact second-word map, preserving ordinary-only
code generation. The existing two-words-per-variable frame reservation covers
both modes. The backend's exhaustive mixed-exposure test checks operand
disjointness, and `mixed_group_stack_homes.tl` checks writes across real calls
at opt0/1/2 on both native targets.

CFG rows and ordered optimizer integer collections share the existing dense
`OptLabelSet` storage. Its name reflects the original label-set users;
`opt-label-cons` preserves duplicates, while `opt-label-add` applies membership
semantics. Backing slot zero records the high-water length, so extending a
retained prefix or tail copies before writing and preserves sibling views.
Storage grows by element count, including for sparse IDs and negative values.
Logical traversal stays newest-first; CSR emission reads physical slots in
oldest-first order directly, without constructing reversed intermediate lists.
The integer-sequence and CSR tests cover growth, branches, duplicates and offsets.

Copy environments use a dense `OptCopyEntry` array, a snapshot length and
an arena-allocated lineage top cell. Slots beneath every retained snapshot
remain immutable. Push appends at the current top with spare capacity; extending
an older snapshot copies its live prefix. Growth shallow-copies compiler arena
values using their inline layout size. Zeroed empty snapshots skip their null
top until allocating storage. Truncate clamps its mark and declares every
longer snapshot dead; only consumed block-local clears use it. Invalidation
first checks for a retired destination/source, returns unchanged snapshots when
none exists, and otherwise copies retained facts in order. Lookups stay newest
first and preserve local IDs, negative global keys and pack-word keys. The copy
environment smoke covers growth, wide entries, forks, zeroed storage, clears,
source invalidation and retained snapshots.

Program-wide global facts record direct stores and address-taking independently.
The constant-substitution disqualification walk records every `GlobalAddr`
operand through the shared IR operand visitor, including call arguments and
aggregate words. A direct store can also disqualify a constant, but cannot
remove an address fact. Both global-cell summaries and aggregate live-in
analysis consume this same address set. Any address-taken global prevents the
per-global no-write table from being built: a pointer-writing call may reach
that cell even when it has no direct `Store` instruction naming the global.

Load-CSE may replace a global argument's parameter-root filter with named
cell/storage filtering only when the callee has an installed mod/ref row and
both write sets are known. A runtime helper's no-reentry fallback excludes
implicit private-global writes; it does not account for a global passed as an
explicit writable destination. Without a row, that argument keeps the ordinary
root filter, including its conservative unknown-root invalidation.

GEP use splitting may re-evaluate only stable literals, addresses and
single-definition variables. `Global` and `RuntimeGlobal` are implicit mutable
reads, so a GEP containing either operand retains its original capture point
across intervening writes and calls.

LICM also proves that loop writes cannot change the loaded word. Same-root
stores can be separated by non-overlapping constant byte ranges, using the
shared load-CSE range predicate. Copies and constant-offset geps retain a root
coordinate; unknown offsets, casts and bitcasts discard that range proof.
An `AddrOf` keeps the coordinate only for an original frame allocation. The
home of a scalar heap-result variable is separate from the returned object.
Coordinate insertion is restricted to parameters and supported SSA definitions.
Other destinations stay unknown across both scans; entry verification rejects
duplicate definitions.
Distinct checked-reference parameter roots still do not imply disjointness.

LICM moves a load only with evidence that its word is readable at the
preheader. The strongest is that the loop reads it on every entry anyway: in
the header, or a block the header's chain of unconditional jumps enters, before
any instruction that may abort or not return. Otherwise an element read needs
`i <u len` proven there, and any other read must be a fixed word of a trusted
root, inside the root's extent. Roots are parameters, globals, call results,
checked loads and string literals of checked pointer types, frame objects
(their `alloc` run), and var homes (their value's representation, so a register
group's pair). Copies and phis pass roots through; phis are joined by an
optimistic fixpoint. Raw pointers, integers, casts, pointer arithmetic and
joins with a literal arm are never evidence. An enum pointer spans only its tag
word, because a nullary variant is an 8-byte tag global. Global extents and
value representations are captured at program entry, before inlining, so the
priced and final pipelines see the same roots. A block holding an
always-failing literal bounds check hoists nothing.

A direct call inherits an argument's provenance only when every return names
that same parameter and the callee has no tail call. This summary is built
before scalar SSA: the selected parameter must have no instruction defining
it and no `addr_of` exposing its home. Rebinding another parameter or local,
or writing through the returned pointer, does not change the selected
argument's identity. A missing proof leaves the call result unknown.

A checked pointer loaded from a root is a root in turn, because safe code writes
every word outside an enum's payload only with its declared type. A payload
word holds a pointer only under the tag the source tested, so a speculated
checked-pointer load also needs every word it reads to be type-stable in the
root's object (#8124). Lowering records one stable-word mask per nominal type
on the representation index, from the typecheck layouts, before the driver
releases them. An enum has only its tag word stable unless it has one variant,
and a type with no recorded mask is all unstable. Parameters and globals take
the mask of what they point at, homes and elements that of the value they hold,
and a frame object that of its typed base copy. Global masks are captured with
the global extents. The `licm-deref` and `licm-payload` optimizer tests,
`tests/integration/licm_raw_deref.tl` and
`tests/integration/licm_payload_speculation.tl` guard these rules.

The multi-block bounds-check versioner clones a loop behind one entry guard
and drops the checks the guard proves. Its derivations read a counter's value
range `[seed, bound)`. A top-tested loop's counter may be a monotone cursor:
its latch value merges `j` and `j + 1`, as in a scanner that stops instead of
stepping. The cursor still lies in that range on every trip the test lets
through, so it is recovered as an inexact counter. Rules that count latch
crossings (derived inductions, phis that share the seed) stay off for it. A
cursor loop versions only when the clone keeps no check and some check reads
the cursor. Otherwise the loop is offered to the counter-free shape as before;
a hash probe's `walked` cursor is that case. The
`bce-version-mb-monotone-cursor` optimizer test and
`tests/integration/bce_monotone_cursor.tl` cover it.

A binary search can instead supply a bounded midpoint: two header phis
hold an inclusive interval, the body computes `(lo + hi) / 2` (or an
arithmetic shift by one), and each end remains unchanged or becomes
`mid + 1` / `mid - 1`. The entry guard proves nonnegative initial ends,
ordered entry and a nonwrapping midpoint sum. Both top-tested and rotated
loops use the existing versioned clone and descriptor-stability checks.
The midpoint carries only a value range; it cannot authorize unrolling,
trip-count-based inductions, or hoisted comparisons about a counter limit.
Guard failure preserves the original checks and diagnostics. The
`bce-version-binary-interval` test covers proof refusals, and
`tests/integration/bce_binary_interval.tl` compares searches against a linear
reference and pins invalid-range and overflow traps at every optimization level.

Dense IR sequences expose `compiler-ir-*-seq-borrow` for read-only consumers.
It returns a reference into existing slots and checks the physical array bound;
callers also maintain `0 <= index < seq.len` because shared storage can exceed the
logical prefix. Phi inputs include their stored start offset. A borrow must end
before any alias mutates the same slot or retires its storage. The existing
by-value `-seq-ref` accessors retain their shallow-copy contract while owned-value
consumers migrate; checked readers do not create an ownership view.

Call-memory root scanning, summary accumulation and write predicates read the
live prefix of dense block sequences directly through the block sequence accessor.
These internal shallow reads require valid storage and an index below logical len.
The instruction helpers remain authoritative for effects and provenance. Root
updates retain forward order and both existing passes; unresolved candidates and
successful predicates stop before reading later blocks. No scanner mutates block
storage or consumes spare capacity. The `call-memory-dense-scan` test covers
delayed definitions, unstable bindings and early exits.

Affine folding keeps one mutable fact table per function: local vreg IDs index
compact binding slots, and only live bindings are scanned for key/base
invalidation. Every block starts with empty facts; the cumulative 512-binding
budget also clears facts without freeing or replacing their backing storage.
Invalidation does not refund that budget. No caller retains an older environment
snapshot, and the table dies before the function's optimizer arena is rewound.
The affine storage reference/growth tests and optimizer smoke driver protect
these rules. Reuse the existing generated core vectors for compact payloads;
do not allocate wide records for every possible local ID or rebuild cons chains.

Block-local CSE (`opt-cse-instr`) and the Slice-word CSE in the load/copy walk
reuse one table pair per function pass (`OptExprTable`), clearing each table
before its block walk. The block walkers borrow the pair mutably. An empty
carrier allocates storage only on its first insertion, and that walk stores the
state back into the pass's pair, so every later block clears and reuses it with
its capacity. Keys keep stable positions;
parallel integer storage records results, live entries and collision links.
Power-of-two bucket heads index expression hashes, and lookup checks structural
equality within the chain.
The index grows at half occupancy by relinking live positions. Lookup treats
zero or one live entry directly; hashing starts with the second
live key, so this constant-size path never scans a growing table. Once started,
the index remains active until clear. Invalidation unlinks indexed dead entries
and compacts only live positions. Calls, stores, shuffles
and control-flow boundaries clear lengths and advance the bucket generation,
retaining capacity without scanning it; generation rollover resets all stamps.
Entries are added only after a lookup miss, so live keys are unique. No caller
retains an older table or a view across vector growth.

Aggregate scalar replacement tracks each eight-byte word as either one scalar
or disjoint, naturally aligned integer/bool lanes. Every access to a lane must
agree on its type. Whole-word accesses and copies covering a lane word refuse
the candidate, because padding bytes have no scalar representation. Refused
candidates never index the fixed-size word table. The aggregate-split tests
cover lane folding, overlapping accesses and copies across lane words.

Register-group splitting also accepts a single-definition phi when every input
is a variable and every use extracts a word. It emits scalar definitions in
the predecessor blocks and lets SSA repair join them. An input pack may supply
its operands directly only when those operands are literals or have one
definition; otherwise the edge extracts the original group value. Escaping
group joins retain their aggregate representation.

The multiblock inliner admits known one-word nominal results and register groups
within the group splitter's word limit, using the installed program
representation index. Unknown representations stay out of line. CFG cleanup
may merge a split loop test or a straight scalar loop chain while preserving
phi predecessor keys; those loop-shape merges stay disabled in the inliner's
priced pipeline. The range-loop integration and assembly cases check the
resulting code and preserve located bounds failures.

The level-2 inline stage rewrites each caller inside one phase of a scratch
arena and keeps only the caller's final body, cloned through the job's explicit
pools, and the span rows its rewrite added; the phase is rewound before the
next caller. Tables a rewrite leaves for later callers grow in the IR label
arena, have fixed capacity, or hold scalars, and the per-walk caller views are
unpublished before each rewind, so nothing that outlives a caller points into
its phase.

That final-body clone writes into one of the optimize call's optimizer-input
chunks (`OptOptimizerInput`), chosen by the body's index slot, not the stage
arena, and records the body's symbol id, identity (its block storage address)
and chunk. Every slot is placed, rewritten or not. The input the per-function
loop reads is the pruned survivors, taken from those chunks. A survivor with no
matching placement is copied into the call's carrier arena. So the inline arena
is released before the loop with no body the loop reads, and no second
whole-program copy overlaps it. The loop reads each survivor once, in order, and
nothing reads a body after its position, so a chunk is released when no survivor
is in it (before the loop) or once the loop passes its last survivor. Level 1
has no input arena and reads the tiny-leaf stage's arena in place.

The checked inliner's literal-argument scan borrows dense block storage directly.
It visits blocks and instructions in forward order without building
copies. Its result includes every matching definition and the last integer
or string literal, even after a duplicate makes specialization ineligible. String
literal flags select parallel text lanes; adopting a site copies its text, and
unpublishing a caller clears those lanes before its scratch phase is rewound.
Keep traversal
separate from that admission decision; stopping the scan early changes its
recorded result. This read-only path does not change block ownership.

Level 2 can rematerialize a single-definition, unescaped global capture within
its block while the global still has the captured value. A direct store,
possibly writing call, indirect store or unknown effect ends forwarding;
later uses retain the saved value. Only single-use captures or captures used
entirely for address projections qualify. Before inlining, forwarding waits
until a preserved call or store boundary. The final live pipeline can forward
immediately, but only when every projection use is replaceable in the same
block before a write barrier; otherwise the saved descriptor remains the one
base for its loads. A forward scan uses the shared IR operand walker and the
same write barriers to prove completeness. The frozen priced pipeline omits
this live normalization, preserving the checked inliner's calibrated stages.
Normalization builds private function slots and removes only dead capture
moves before global-cell promotion counts reads. A live substitution also
restores the existing integer cell-operand ordering, including its immediate
read-modify-write exception; floating-point operand order stays intact.
Unrelated definitions remain intact before the inline census; pruning
those definitions would make inline admission depend on whether the function
also captured a global. Borrowed input slots must never acquire replacement
bodies from a shorter-lived arena.

Constant-length summary construction uses a private normalized view inside its
existing scratch arena. That analysis may forward immediately to distinguish a
descriptor projection from an escape. Only the resulting length maps are
cloned out; optimizer-input bodies and the checked inline price remain intact.
The constant-length rewrite follows a direct capture of a proven immutable
global descriptor using the same definition and address-taken guards as literal
captures. The walker excludes global captures in initializers, because a global
may not yet have its final descriptor.

The constant-load rewrite also recognizes literal String descriptors. Their
read-only length word contains the byte length, including for empty and UTF-8
text, and their data word names the same read-only bytes throughout the program.
Length-slot loads fold only at i64 type. Integer data loads fold at their exact
1/2/4/8-byte width and signedness when the entire access is within the literal.
The existing definition index traces descriptor copies, data-slot pointer loads,
word-preserving casts and constant GEP offsets. Every traced variable has one
definition, counting parameters, and no address-taking alias. The proof walk is
bounded; cycles, unknown/negative/overflowed offsets, out-of-bounds accesses and
unsupported load types retain memory operations. Facts and checked block
borrows live only for the current fold; block storage keeps its input IR owner.
Literal facts do not depend on global initialization or infer constancy for
writable runtime strings.

Register analyses share one ownership budget: the conservative number of
32-bit-set words per instruction is compared against 32,768 words (256 KiB),
using division to avoid multiplication overflow. Small analyses allocate in the
existing function/planning arena. Larger scalar register plans own temporary
liveness and greedy-allocation storage in a separate arena. Its escape boundary
copies retained assignments,
intervals, eligibility bits and split records into the caller's arena, including
rematerialized String/Bytes values through the canonical IR value copier. The
original type view retains its job-owned representation index and profiling
metrics; the trace journal is copied before the planning arena is destroyed.
Typed scalar reconstruction of split records makes an added owned payload or
variant require an explicit update to that boundary.

Coalesced register classes gather member live segments into fresh root storage.
Singletons only retag their interval; already ordered lists bypass sorting.
Other lists sort once by start/end/variable before compacting the union in place. Overlapping
segments and shared endpoints merge; even a one-position gap remains a hole.
The root's coarse bounds remain the minimum start and maximum end of its
members. Gathering and compaction leave the member indexes and parent map
unchanged, including when same-value coalescing admits overlapping members.

A parameter's incoming-register pin is revalidated against the coalesced
class's exclusions as well as its live ranges. A blocked outgoing argument
cannot inherit a parameter pin through a phi or copy. A memory-rule argument
stays out of its source's coalesce class, so its phi or copy stores the source
into the argument's own frame slot before the call is marshalled, and the
source parameter may keep its pin. Tail calls have no
live-after survival constraint, but their argument marshalling must still read
each source before an argument-register write can destroy it.
A one-instruction all-GP tail forwarder shares ordinary calls' bounded
overflow eligibility: it has no other locals to displace from register homes.
The fallback marshals into outgoing stack slots; a true tail jump marshals into
incoming slots before restoring callee-saved homes. Both store register-sourced
stack arguments before the parallel register move. Indirect calls, mixed-class
arguments and register groups retain their existing restrictions.

Move harvesting mutably borrows one `CompilerRegMoveBuilder` through casts,
destructive ties, copies and phi inputs, preserving their existing add order.
Lists of at most 32 moves use a bounded newest-first scan. The next unique move
promotes the entire prefix once: its integer map indexes pair hashes into
chains of move slots, and each subsequent insertion updates that index.
Lookups compare both full-width endpoints. Each collision link points to an
older slot or -1, so lookup terminates while preserving newest-first order.
Undirected lookup selects the newer of both orientations; a strict duplicate
upgrades that same newest undirected slot even when admission was directed.
Self moves never enter the sequence or index. The fixed prefix bound and one
promotion preserve expected linear total construction cost. The builder lives
in the function scratch arena; coalescing receives only its dense sequence.
Retained sequence views do not own or consult the mutable builder index.

Eligibility calculation, rematerialization interval selection, stack coloring
and final scavenger interval selection use that same budget to reclaim large
analysis temporaries after copying their small result. The budget selects only
allocation lifetime; it never reduces analysis precision or optimizer work.
Avoid unconditional arenas for small analyses: an arena per analysis
multiplies arena creation and regresses ordinary compile time.
Stack coloring keeps physical frame slots separate from the final logical
variable extent. Wide homes can move IDs above the original plan count, while
register-only IDs can remain above the compacted frame. Final liveness, type and
home tables, use facts and scavenger contexts cover the maximum of both domains;
frame layout continues to use only the physical slot count.
Private AVX2 parameter entry stores participate in the full-width stack-home
census even when optimization removes every body use and liveness interval.
An empty body still needs disjoint YMM homes inside its accepted frame.
Debug SIMD callers and private helpers use this same census and coloring path;
their instruction-span keys are remapped with the IR. Spanned values retain
private homes so distinct instruction locations cannot acquire one key.
A program-owned instruction-span link index selects each function's entries
in original insertion order before pinning, remapping and emission; duplicate
keys retain newest-entry precedence without rescanning other functions' spans.
Non-debug emission keeps its existing span path, and scalar debug keeps its
original variable identities.
Post-emission block layout treats debug/backtrace end labels and `.cfi_endproc`
as function boundaries, using the same closing-line classifier as abort-stub
placement. Outlined blocks remain inside the function's debug and unwind range.
The Linux opt0 assembler places parameter locations only after entry spills.
It resolves their rbp-relative homes against the same CFA row used for
unwinding, and excludes the instructions after each frame teardown. Source
type graph IDs survive ABI lowering alongside physical parameter order.
Struct DIEs take member offsets from that graph. Their locations use the
same stack slots as the prologue, including two-piece groups and pointer
slots that still address a by-value source binding. The CU declaration files and line rows use the same path index, including remapping.
Final scavenger intervals still describe the
final emitted IR at instruction precision. Call-hole retry context retains its
edge-precise liveness while candidate rewrites still consume it. These lifetimes
bound overlapping analyses within a large function; the existing function and
assembly-stream arenas continue to bound accumulation across functions.

Global-cell and global-storage write summaries treat arbitrary extern calls as
possibly writing every global: an extern can invoke a callback or an exported
function without receiving a global address. Direct queries and call-graph
closure use the same rule, including tail calls and recursive components.
Only compiler-owned runtime helpers (the backend runtime, stdlib runtime and
fault-helper builtin sets, and the byte copies) exclude this re-entry; atomic
helpers do not, because they order other threads' writes. Their pointer writes
still obey the analyses' address and escape preconditions: an extern's storage
row keeps every escaped global. Lowered runtime copies carry the source builtin
identity that supplies this proof.

A call names an extern by its language identity; the optimizer maps it to the
declared link identity (`opt-effect-callee`) before classifying it. The re-entry
proof reads the link. A runtime effect class (memory read, memory write,
non-returning) applies only when the call's identity is the helper itself, so a
declaration spelled like a helper but linked elsewhere keeps the unknown effect
in load reuse, transitive call summaries, trap detection and builtin seeds.
Declarations that disagree on the link classify as unknown. Exported entries
retain their function bodies' summaries. These private-global masks do not
describe arbitrary memory writes.

Each natural-loop collection owns one lazily sized traversal workspace for its
id walks. A walk resets its stack and discovery counts and reads only the
initialized prefixes. Returned loops own independent membership marks, labels
and ordered block storage; no returned loop borrows the workspace. Empty,
acyclic and duplicate-label fallback collections allocate no CFG-sized traversal
arrays.

Post-SSA rotation's round homes own block, instruction and phi-input containers.
Their type leaves retain the input function's owner. Phi analysis must borrow
that existing type rather than create a compound-type container in round
scratch: the round copier shares those leaves while retiring its old home.
The compound-phi rotation tests overwrite all retired homes before reading
every returned type and verifying the carried function/context.

Empty work records initially read one immutable zero-length array descriptor;
each record replaces both handles before its first element write. The work
record itself is private, never a shallow view of shared mutable storage. The
builder borrows its CFG index and moves its independent membership marks into
the result after their last query.

Optimizer substitutions must prove their per-variable definition requirements;
late IR may still contain mutable locals when SSA construction declines a
function. `opt-def-counts-*` counts entry parameters and all destinations through
the verifier's canonical instruction classifier.

The SSA verifier traces marked sret operands to inline aggregate `Alloc`
storage, or to a global's address, through address-preserving aliases. An
`Inline size align` global must be a `RuntimeGlobal` whose initializer declares
exactly that return storage (`opt-verify-inline-global-storage`); only startup
code and module init wrappers pass a global's cell as an sret operand. The
optimizer looks up the physical parameter at the function’s declared
`ReturnStorage.index` before recognizing its caller-owned `$__sret` slot.
Ordinary parameters can carry the same display text. A global initializer’s
declared slot carries `$__sret_cell` because `Global g` also reaches the cell. Every phi/select input must prove
storage, and an address-taken pointer variable cannot supply that proof. The
definition index reads the current body even when a pass reuses CFG topology.
Memoized provenance stays in the verification call's scratch lifetime. This
storage-origin check does not establish the callee's return convention or the
output extent; [#7738](https://github.com/JoNil-Botta/typelisp/issues/7738) owns
those proofs and their enforcement before stack coloring, including mutable IR.

Return-storage provenance ignores full-width `%v = mov %v : u64` definitions
of the incoming hidden pointer in mutable final IR: that parameter has an
initial value at every use and the copy preserves all address bits. Other
variables retain their definition checks. This does not allow a narrowing
write or relax the required root, extent, output type or callee contract;
ordinary-function facts used for storage coloring are unchanged.

Inline-storage coloring tracks addresses through its known alias forms. A
`Pack` can retain such an address in a register group after the original pointer
dies; its operands therefore participate in the shared escape visitor. Without
a complete lifetime proof for the packed result, the backing range stays private.
Packing only values without tracked storage roots does not invalidate a range.

A forwarded `AddrOf` is materialized at its use; suppressing its definition
does not initialize its nominal register or spill home. Ordinary copies,
same-type casts and phi copies must therefore materialize it even when source
and destination have the same allocator home. Parallel-copy scheduling treats
it as reading no home, and cycle saves must not replace it with the nominal
home's contents. Address formation still uses the backing local's storage.
The recipe applies to the whole emitted function and requires one use. An
immediately preceding definition in the same block certifies which address
reaches that use, even when other definitions or a parameter share its id.
This local certificate excludes phi edge inputs and `AddrOf` storage operands.
Remaining candidates require one definition in the emitted function, counting
parameters too; only functions with unproven candidates need that count.
Stack-slot coloring can reuse an id for a dead address and a later pointer, so
a single use alone does not prove that the use still denotes the address.

A local whose address is taken (`addr_of v` anywhere in the function) is
memory, not a value: a store or call through the exposed address redefines it
without naming it. No pass that forwards values by definition records a copy or
constant fact naming such a var, as destination or source.
- Global copy/CSE and affine folding read the marks of `opt-addr-taken-vars`.
- `bounds_dom` (and its late `bounds_dom_le` slot) reads the same marks through
  `opt-bounds-dom-sources`, which counts an address-taken var as
  multiply-defined. So no copy, comparison fact or checked index/length pair
  holds it (#8672).
- LICM and the block-local `fold` pipeline read the installed per-function set
  `opt-function-addr-taken`. Each installs it before rewriting a function:
  LICM once it has found a loop, and `optimize-block-list-for-function-pass`
  before its block walk. `fold` keeps it out of its constant environments and
  its copy environment (#7973).
- Code motion treats an operand naming such a var as a load of its storage
  (`opt-addr-taken-operand?`) and a def of one as a store
  (`opt-addr-taken-write?`). Successor sinking and store address sinking move
  such a read only past instructions a load may cross: no store, call or def
  of an address-taken var. Successor sinking never rematerializes a read or a
  def of one in the target, guard sinking and gep splitting never move or
  re-evaluate such a read, and load sinking stops a moving load at such a def.
  The passes install the function's set or, for gep splitting, collect local
  marks over the whole function before filtering candidates (#8913). Standalone
  collectors borrow instructions and keep functions without `addr_of`
  allocation-free; integrated pass walks collect the same marks in place (#9436).
- BCE versioning and its clone-free hoist and bound tightening, bounds_narrow,
  unrolling, fill/copy-call recognition and LFTR refuse, at their entry, a
  loop that reads or writes a TAINTED value: an address-taken local, or a
  value whose definition reads a tainted one, transitively and through phis.
  An `addr_of` result carries no taint, but a load through a tainted pointer
  does. Every fact these transforms use concerns a value the loop reads or one
  it was computed from, so with nothing tainted no fact names mutable storage,
  whichever rule derives it. Branch facts are the one source outside the loop:
  a rule reads a condition's definition. In a function that branches or
  switches on a tainted value, every loop is refused, so a definition read for
  a branch fact is the value that branch tested. Each transform installs the
  set for its own function before its first gate (#9420).
- Div/rem safety, global multiply-to-shift and pure-call deduplication gate
  individual rewrites and the value facts they consume. Operands, destinations,
  copy roots and available call results must be outside the same taint closure.
  A pre-inline call site's arguments and result are checked again before its
  Mov/Phi seeds availability. Direct address-taken writes invalidate the call
  cache. The tainted-branch rule still refuses all rewrite regions of such a
  function. Gep offset splitting and induction refuse tainted natural loops,
  with gep preheader synthesis gated too. Gep also rejects a candidate if any
  affected Gep base is tainted, including uses outside the loop whose bases
  would otherwise be read early in the preheader. Each pass installs its own
  function's set before its first fact or rewrite gate (#9420).
- One scan builds both, and allocates nothing for a function without an
  `addr_of`. The loop call cache keeps a separate scan.
- Stack-only and scalar register plans both use
  `compiler-reg-ineligible-memory`: an `AddrOf` source keeps a private frame
  slot despite its direct-use interval ending. Inline `Alloc` ranges retain
  the separate storage-lifetime proof used by inline-storage coloring.

#8190 tracks making this one pass-wide rule with an adversarial matrix:
`tests/addr-taken-matrix/` holds the programs and the
`stage2-addr-taken-matrix` gate runs each at opt0, opt1 and opt2.

The compiler also has a pure, versioned incremental-query identity layer. It
canonicalizes typed source, logical-name, dependency, package/stdlib,
configuration, macro/comptime, target, and ordered-child inputs into a bounded
binary transcript and exact SHA-256 fingerprint. The layer is relocatable and
independent of cache storage: callers supply authority-checked package-relative
paths and nominal compiler/child identities, while event capture, invalidation,
result serialization, and reuse policy remain separate compiler services.

[`compiler_incremental_graph.tl`](../src/compiler_incremental_graph.tl) holds a
previous run's successful queries as one immutable graph (#7322).
- **Nodes.** A node joins:
  - a query identity;
  - the semantic output identity its parents observed;
  - the opaque key of its stored result, which is never compared with an output;
  - its complete committed trace.

  Child-result edges resolve by exact query transcript and must match the
  child's published output.
- **Roots** are typed purpose/name pairs.
- **One parser.** Finalize encodes the sorted candidate and decodes it with the
  same strict parser that admits persisted bytes. So a published graph has
  passed framing, budgets, canonical order, referential integrity, reachability
  from a root and acyclicity, and a failure publishes nothing.
- **Validation memory.** The transient identity and trace decodes run in one
  scratch arena per decode.
- **Exposed.** The graph exposes deterministic lookup, dependency and dependent
  rows, a dependencies-first order that releases the smallest canonical index
  first, the canonical bytes, and their SHA-256 fingerprint.
- **Out of scope.** Payloads, the result store and replanning stay with their
  owners (#7187, #7023, #7188).

[`compiler_incremental_plan.tl`](../src/compiler_incremental_plan.tl) supplies
the serial, resumable planner (#7188). Its named integration consumer is the
open #7025; it does not yet enable a CLI cache. Execution, payload admission,
current-input production and result-before-graph publication belong to that
coordinator and its producer prerequisites.

The planner consumes prior graph bytes or a bounded cold reason (1 missing,
2 incompatible, 3 rejected), typed roots, and one owned current-input table.
It decodes prior bytes through the graph codec; rejected bytes become an
explicit cold event. Facts are scoped by full query transcript and typed
logical key. Equal duplicate answers collapse; conflicting answers reject the
table before actions. Taking ownership freezes the answers, including negative
observations, `Missing`, and stable resolver failures.

Canonical root names and child keys determine traversal. Full-byte AVL indexes
share queries across roots and parents and index direct facts and execution
ledgers. Each stack frame has a cursor; no transition scans a waiting set.
Prior validation reads the canonical trace adjacency, whose semantic ordinals
and observed outputs are absent from the graph's deduplicated CSR rows. The
shared graph child-key decoder and query lookup preserve the graph's exact
identity rules. Direct mismatch stops validation before obsolete children run.
Otherwise children resolve first, and only their semantic outputs decide
parent reuse. A child's new result key alone cannot invalidate a parent.

Only one executor leaf is active. `next-action!` returns `Reuse` or `Recompute`
with a monotonic planner-local ticket. `admit!` acknowledges exact prior
query/output/key metadata after successful payload admission; `unavailable!`
instead schedules one recomputation. Recomputations call `register-input!` for
each consumed direct key and `request-children!` for each semantic child batch.
The parent suspends while the canonical batch resolves, then `Resume` returns
the same ticket. `child-results!` copies only that batch's requested rows, avoiding
an accumulated ledger copy on every resume. Tickets must be routed to their
own planner instance by the coordinator.

`success!` checks query, output/key schemas, the complete trace and exact
ledger equality. Every requested child must occur with its resolved output;
every direct record must equal its registered frozen fact. Unregistered,
omitted, unresolved or changed observations fail. Cancellation, uncacheable
work, query failure, cycles, stale feedback and exhausted budgets expose no
complete graph. `finalize!` walks successful current reachability and uses the
shared graph builder/finalizer, omitting obsolete prior nodes even if validation
resolved them earlier. Reuse retains the old record; recomputation retains the
new record even when output is stable.

Limits bound nodes, trace/graph bytes, roots, requests, depth, events, cumulative
metadata allocation charges and byte-comparison work. AVL recursion is bounded
by tree height; query traversal uses an explicit bounded stack. The shared
graph merge sort orders integer indexes without cloning keys per comparison.
Retained planner metadata is proportional to reachable queries, encoded edges,
frozen facts, request ledgers and suspension depth; no hydrated payload is
retained. Decision events contain only schema codes and local scalar positions.
The last event slot is reserved for a virtual terminal failure record, so even
allocation/work exhaustion can report an error without allocating. The
[planner tests](../src/TESTING.md#incremental-query-planner) exercise these
invariants against clean recomputation and resource bounds.

Aggregate declaration markers live in `AstDeclMeta` in
[`compiler_ast_types.tl`](../src/compiler_ast_types.tl), separate from runtime
layout. Parsing and surface hydration share its runtime metadata constructor;
unmarked runtime declarations reuse the singleton, and unchanged marker updates
do not allocate. Generated-declaration reuse in `compiler_specialize.tl` compares
these semantic flags even when the aggregates have identical ABI. The existing
AST wrapper, surface roundtrip, and specialization selftests guard these rules;
serialized metadata changes also require a surface-AST schema version change.

Bit 1 of the marker word is `(:opaque)` (#6999, surface AST schema 18). The
typechecker enforces it with E0221 at a few choke points in
`compiler_typecheck_core.tl`:
- the source type policy, where only a pointer or reference referent may name a
  foreign opaque aggregate;
- name references, which covers constructors, nullary variants and functions
  whose signatures hold the type by value;
- `make-array` element checks, field access and field borrows;
- inferred `let` bindings;
- the owned and borrowed struct and variant pattern binders.

`tc-opaque-foreign-index?` decides membership from the symbol's owner module
against the checking context's module, using dotted-descendant identity.
`tc-opaque-decls-declare?` sets a per-job flag when the program declares any
opaque aggregate, so programs without one pay only that flag test.

`AstExpr.While` keeps its direct body forms in an `AstExprList` (surface AST
schema 17). Typechecking requires each form to be unit-valued and locates a
mismatch at that form. An explicit `Begin` remains one body form and may discard
its non-final values. Shared child traversal, quasiquote, hygiene and declaration
serialization preserve the ordered list; lowering and ownership analyses reuse
the existing sequence handling. The public comptime `expr-while` builder keeps
its one expression as a singleton list. Native quasiquote uses the same host
callback with its body-list flag so it agrees with interpreted expansion.

Quoted body sequences represented by a single expression retain a singleton
`Begin` around a lone `UnquoteSplicing`. Collapsing that list before quasiquote
would lose its splice position. The shared body parser and single-form match arms
apply the same rule, retaining the original spanned splice inside the list;
ordinary single-form bodies, including match-arm cfg handling, stay unchanged.
`tests/integration/macro_body_splice.tl` covers expansion through native code
and the inline-test harness, with invalid positions and operands in the safety
corpus.

Caller-origin macro markers have a negative macro-name ID and preserve the
captured operand's source path without adding a user-visible expansion frame.
For ordinary unobserved operands, capture replaces
`Spanned(MacroExpansion(Spanned(operand, span), caller, -1), span)` with the
compact `Spanned(MacroExpansion(operand, caller, -2), span)`. Below a compact
marker (macro name -2), typechecking and diagnostic framing reconstruct the
inner source view as a temporary `AstExpr` value, so the operand keeps its
whole-expression diagnostic span without another pooled row. Every other
caller-origin marker keeps -1 and is checked as before, including the markers
the CTFE route builds over a binding clause's initializer, which also sit over
a bare node. When that initializer is a compact marker's `Spanned` view (a
captured operand spliced into another macro's binding clause), the initializer
marker wraps the view rather than the compact marker under it, so the operand
is still checked through its view. Capture retains the inner `Spanned` row, under a -1 marker, above
calls, nested source views and expansion markers, where its immediate position
identifies a call frame or distinct source span. Jobs with a semantic observer
(only the semantic lint facts collector, `compiler_semantic_lint_facts.tl`,
installs one) also retain that row: their expression facts are keyed by
visited node IDs. String operands keep their existing literal copy during
capture.

`Module` and `Decls` macro output share `macro-wrap-generated-decls` in
`compiler_typecheck_core.tl`. Ordinary generated imports carry namespace effects
without a visible declaration name; retain their generated metadata so the
fixed-point walk resolves them through the canonical loader before typechecking.
Materialization uses the loader's existing module/item classifier. Complete
in-memory programs retain their provided module identity without becoming file
requests. Generated import spans and declaration paths both refer to the macro
call site; materialization failures preserve the dependency diagnostic and add
that call site as a structured related location.

Before that, the output is spelled back as syntax for the declaration parser.
A quasiquote template's expression positions hold parsed AST nodes, so
`macro-expr-to-spanned-sexpr` converts each node to the form the parser reads.
That includes the scoped arena, scratch, escape and `with` forms, loop
control, `comptime`, lambdas, `foreach` and the SPMD forms. Its match has no
fallback arm, so a new `AstExpr` variant does not compile until it is given a
spelling. The `macro-output-expression-forms-round-trip` test checks that every
form converts to exactly the syntax it was written as and re-parses to the same
kind of node. `tests/integration/decls_macro_scoped_forms.tl` runs the CTFE
route. `scripts/verify-package-native-tlci.sh` runs the native dependency route,
which splices a consumer's `in-arena` body into a Decls macro's output.
Native transformers cannot yet build these forms from their own templates and
fall back to CTFE for them (#8547).

Write authority over globals (SPEC §4.4.2) is enforced in the move checker's
write arms, so other nodes pay nothing. Each write-capable arm of
`tc-move-check-expr` (plain and dotted `set!`, field/tuple/element/`deref`
writes, `replace!`, the private dynamic-array push/take, and
mutable `Borrow`) calls `tc-move-foreign-global-place-check` or
`tc-move-foreign-global-set-check` before its own rules. The check resolves the
projection root through the same symbol-handle path as the global-move rule and
compares the declaration's owner module with the module being checked. Expanded
macro code sits in the caller's body, so it is checked as the caller's module.
A new write-capable place form needs the same call in its arm. Alias-qualified
`set!` targets never bind in the value environment and are diagnosed while
typing (`tc-set-foreign-qualified-global-message`). The
`tests/safety/foreign_global_*` fixtures pin every route and import spelling.

Function declarations are not storage places. The ordinary `set!` typing path
uses the existing source-name and symbol-handle resolvers to reject function
`define` and function `extern` targets before typing the replacement. Scoped
and persistent lexical bindings retain precedence, including function-valued
locals that shadow imported declarations; hygienic definition-site references
retain the declaration's identity. `tests/safety/function_set_*_reject.tl` and
`function_storage_assignment.tl` cover these distinctions.

Macro surface searches borrow declaration records while inspecting their module,
name and kind. A rejected candidate must not clone signature or parameter-list
payloads. `compiler-load-surface-decl-list-borrow-at` ties the view to its source
list; the owning accessor remains available for retained payloads. A selected
macro call result copies its parameter and return-type payloads before leaving
the borrowed view. Summary reset must not invalidate that retained signature.
The surface-macro smoke test checks first/last/missing names, interner identity,
and retained selection across summary destruction.

The loader's path-aware namespace validators serve source imports and the
completed macro expansion. They run at the expansion boundary, after generated
imports have become canonical markers. Dotted-alias keys combine the importer
module and explicit alias; values are canonical expected module identities.
Repeated same-module bindings are idempotent. Empty generated aliases are
unqualified markers, not dotted names. Selected/wildcard imports share the
loader's unqualified-name collision rule. At the completed expansion boundary,
that traversal also requires selected items to exist; loading alone cannot
assume declaration generators have finished. The load-time walkers follow the
same rule from the other side: a selected item that is missing from a module
whose parsed declarations still contain a module-scope generator
(`compiler-load-module-has-pending-generator?`) is deferred rather than
rejected, and each macro-expansion pass skips binding such a selection until a
later pass has produced it. A module without generators has its final
declarations at load time, so its missing items keep failing immediately. When
an already-seen module reaches alias binding without a complete load-time
check, a failed top-environment build reuses this path-aware validator to
recover the selected import's canonical diagnostic. Macro setup permits pending
generator exports; final typechecking requires complete exports. Recovery runs
only on failure and adds no namespace scan to successful environment builds.
An append that introduces a `defmacro` replays the existing alias pass over
the segmented module/import event index before publishing its next context.
Selected macro aliases then bind in the ordinary symbol map even when their import
preceded the generator. Their explicit binding replaces a tentative bare macro
alias from another module; actual import/local collisions still fail namespace
validation. Ordinary value/function splices do not replay this
pass; no pending alias registry or full declaration rescan is needed.
Errors use the marker's physical
path and span. Each scan uses temporary maps that are not cached; composite-key
interning is published to the job's intern owner before handoff. The generated
import runtime fixtures and interleaved loader-state smoke guard these contracts.

Handwritten runtime and startup x86-64 code is covered by the
closed [compiler-owned executable template registry](../docs/compiler-x64-executable-templates.md).
It records mutation-sensitive source identities and typed control/frame events
for later native-code certification.

Typed machine instructions (`compiler_machine_x64.tl`, #7055) are the shared
post-register-allocation form used by the backend. A
`MachineInstr` states its form, operand width, physical registers (by
`compiler_abi` register id, which for the general-purpose registers is the
hardware encoding number) and immediate. `compiler-machine-x64-asm-line` spells
it and `compiler-machine-x64-encode!` encodes it. Neither chooses a register, a
width or a form. Construction goes through `compiler-machine-x64-checked`, which
turns an operand the form cannot encode into a diagnostic.

The pilot family is integer register-to-register `mov` and imm32 `mov`.
- **Assembly route.** `compiler-backend-emit-load-i64-immediate-into`,
  `-emit-load-register-to-reg` and the register homes of `-emit-load-var-into`
  build records.
- **Encoding.** The final assembler encodes the rendered instruction. Its
  golden fixtures cover immediate-width and register variants.
- **Extension rules.** They head the module. A family enters with every operand
  explicit and with assembler-derived goldens. It never enters as preformatted
  text or preencoded bytes.

The final emitter assigns conditional jumps and phi copies to control-flow
edges. Compare reuse requires matching operand widths and live producer flags.
The final assembler relaxes local jumps after layout and preserves unresolved
symbol relocations for the linker. TLCI applies those same resolved placements
when mapping an image. Conditions, forward/backward branch displacements,
invalid instructions and unresolved symbols have dedicated object tests.

One cursor per type backing store owns the live length, segment growth and
canonical index. Installed and explicit writers over that storage share the
cursor, even when their context cells differ. At half occupancy the index
rehashes the immutable prefix in the pool's base arena. Every writer sees the
replacement, and the pending push can still return an existing ID. Growth
preserves IDs and revisions. Truncation clears the shared index, starts a
new revision and refreshes installed wrappers that share the truncated
cursor. Retirement is terminal, including for a reset to an empty pool.
An independently allocated pool has its own cursor and index.
At the maximum index capacity, pushes retain the raw-append fallback.

Unscoped pool installation requires an unsafe call. The installing caller
keeps the wrapper cells and backing arenas live until it replaces the pool.
Macro expansion, typechecking and interface extraction save their enclosing
selection and restore it on success, partial results and failure. Generated
nodes are committed to the request's pools before restoring the caller's
cells. A helper publishing expression metadata can update an alias of the
selected backing store. Selecting another store belongs to the enclosing phase.
The resolution memo checks the live revision before reusing type IDs after a
rollback, including when a retained environment performs the lookup.


Expression node IDs belong to an AST pool. Literal analysis in
`compiler_typecheck_core.tl` snapshots the context's expression owner for its
read-only walk and shares the AST unspanner with other structural consumers. The
scalar owner accessor borrows the context field directly; it must not copy the
complete pool aggregate merely to read its segment-base token.
An unrelated installed pool must not change literal classification, contextual
numeric types, or retained source provenance. The explicit compatibility route follows
its selected pool; macro-capable walks must resolve their owner again after a
possible pool install. The `tc-literal-expression-pool-isolation` inline test
covers colliding IDs, nested source views, expansion wrappers, and contextual
overflow rejection.
The call-argument type memo follows the same rule: `tc-call-arg-fact-key` peels
expansion wrappers through the caller context's expression owner, because the
key indexes that context's body-fact table and a colliding view in another pool
is a valid but different key. The key stays the immediate source-view payload,
and an unwrapped view is keyed without reading any pool. The
`tc-call-arg-fact-key-pool-isolation` inline test covers it.

### SSA renaming

SSA construction keeps the current definition and presence bit in a compact
slot for each candidate variable. A dominator child checkpoints the scalar
undo log; leaving that child restores the previous values before its sibling
runs. Fresh variable numbering and the dominator child order remain stable.

Block exits capture only versions requested by inserted or pre-existing phi
inputs. Predecessor-indexed rows retain scalar versions and presence bits,
so later stack rollback cannot change an earlier edge. Constants and
non-candidate inputs are preserved; an unavailable candidate version becomes
the existing typed undef value. No block retains a full rename environment.

Phi sites keep their newest-first logical order over physical append storage.
A label-head index and links visit exactly that label's sites in the original
order. The renamed-block index likewise translates physical positions back to
logical positions, preserving materialization and value numbering. The
definition-block table owns its membership arrays and updates a consumed entry
in place; it must not clone the whole membership array for each definition.

These tables own their storage and label keys rather than retaining a borrowed
CFG index. The existing 4,096-block admission limit and conservative refusals
remain unchanged. `ssa-indexed-label-links-preserve-newest-first` and the
optimizer smoke's `dense-storage` test cover indexed ordering, duplicates,
growth, missing edges, unbound variables and sibling rollback.

### Package assembly routing

Package route preflight reads live declarations once, before lowering.
`build-package-emit-preflighted-runtime` then consumes the chosen route and one
`ResultCompilerDriverLowered`. Both target assemblers and Windows COFF batch
emission share this boundary. The chosen route consumes the lowered program
once. The driver provides lowered-result emitters, with no second
package-specific load/lower wrapper chain.

Before runtime lowering, `build-package-tlci-capture-exports` records callable
metadata as canonical TLCI text, sorted macro identities as owned strings, and
the complete generated transformer source. `TlciNativeMacroCaptures` contains
AST body and parameter references, so it stays inside that capture operation.
`TlciNativeSourceContext` supplies the expression/type pools and interner that
own those references. All source-generation helpers borrow that context;
rendering reads neither installed pool nor installed intern spellings. The
context caches its source owner's result-kind and unquote sentinel IDs through
read-only lookup. A missing sentinel is not a valid negative-ID match. These
are source syntax identities, independent of the later backend's builtin table.
Package capture passes the runtime child's driver owners. The standalone image
builder and serial fixtures freeze their parsed owners at named boundaries.
They must finish rendering before those owners reset or retire. The producer's
existing serial rendering scratch and later backend compilation remain serial
boundaries; this source-owner handoff does not remove the driver bridges still
tracked by #5754 and #5756.
Capture runs in a disposable scratch arena: collectors, temporary rendering and
AST-backed macro captures do not survive it. Only the final metadata text, each
catalog name, transformer source or diagnostic is copied into the caller owner.
This prevents capture intermediates from remaining live through opt2 inlining.
Transformer source is appended in catalog order to a geometric byte builder;
rendering an entry must not copy the already completed catalog prefix.
Later TLCI finishing reads only the captured text/catalog and checked surface;
it must not revisit source declarations or dereference source intern IDs.
The native producer's capture-based adapter and
`embedded-native-emit-package-source` share one native compilation and image
emission implementation. Runtime diagnostics and checked-surface failures still
precede deferred export metadata errors. The export lifetime tests destroy and
reuse the original parser/interner storage before emitting both target images.

Source builds and package binaries assemble the final backend text with the
target's in-process assembler. Package binaries stage that same text as their
`.s` artifact. The runtime fingerprint includes target and toolchain identity,
assembly, object and linked output. Partitioned libraries assemble each module
in manifest order before creating the deterministic archive. Windows COFF
batch rows keep assembly and object encoding in the row's allocation scope.
Forced assembly and no-entry rows publish assembly. The plan records which
rows used the prebuilt stdlib archive.

The common `ar` byte-container boundary lives in `src/linker_archive_core.tl`
(#7392). `scan` accepts immutable arbitrary-byte `str`, caller-assigned input
and content/revision tokens, an explicit profile, and explicit limits. The
profile selects each numeric field's decimal/octal grammar, blank policy and
maximum, raw-name ASCII policy, exact sixteen-byte special-name patterns, and
whether an odd final payload may omit its pad. Size is always nonblank decimal.
No path, extension, host locale, decoded name or object symbol selects policy.
The fixed signature/header/padding layout follows the [PE/COFF archive format](https://learn.microsoft.com/en-us/windows/win32/debug/pe-format#archive-library-file-format).

The scanner validates the complete input before allocating an exact-size
physical directory. A second bounded header pass fills descriptors containing
raw names, classification and payload spans; neither pass reads or copies
payload bytes. Subtraction-based range checks precede offset additions, and
numeric maxima are checked before multiply/add. `ArchiveMemberId` combines
input/content identity, physical ordinal and header offset, so duplicate names
remain distinct. The caller must not reuse a content token for changed bytes or
a profile tag for changed policy, and must retain the scanned directory
unchanged. Public record constructors are not a capability-security boundary.

A separate `ArchiveSession` owns claim bits and operation budgets. `open!`
validates all ID components before indexing: the first request returns the ID
and exact borrowed payload, subsequent requests return `AlreadyOpened` with
that ID. Payload lifetimes follow the input, so they survive later session
operations. `map-index!` is the dialect hook: a bounded binary search maps an
adapter-decoded offset only to an existing header and can reject special
members. Failed index requests consume their attempt/work budget. This layer
never caches parsed objects or chooses symbols; those decisions belong to
#7099. The GNU/BSD and Microsoft adapters (#7038, #7244) own name/index decoding,
special-payload validation and dispatch. Thin archives, nested interpretation,
filesystem lookup and mutation are not provided here.

Limits bound input/output bytes, member count, retained descriptor/name/claim
storage, special members, index attempts, diagnostic rows and work. Retained
storage charges `sizeof(ArchiveMember) + sizeof(bool) + 16` per member, with
names inline and input bytes borrowed. The extra sixteen bytes reserve the
current runtime payload-view record; header comparisons create no views. A scan returns at most one fixed-size error
carrying kind, input/content identity, ordinal and byte offset; at least one
diagnostic row must be available. Ordinal -1 identifies archive/profile errors.
Work is a conservative byte-visit/comparison budget rather than CPU time:
13 base units plus 17 per profile pattern, then 137 plus 32 per pattern for each
member's validation/fill passes. Session initialization charges one unit per
claim slot; opens charge one and index attempts charge one plus each search
comparison. Consumers use one session per archive input for load-once behavior;
creating another session deliberately starts an independent consumer budget.
All checks precede variable-size allocations, and no allocation scales with
payload size during scanning or opening.

`src/linker_ar_dialect_reader.tl` supplies the ordinary archive compatibility
layer for #7038 and #8302. `read` takes the bytes, input/content identity,
an explicit GNU/System V or little-/big-endian BSD dialect, and `ArchiveLimits`.
The dialect is input policy, never inferred from the host or a path. GNU
32-/64-bit index words are big-endian; BSD ranlib words follow the selected
input byte order, including `__.SYMDEF_64`. Names resolve from short fields,
GNU `/N` entries at `/LF` boundaries, or BSD `#1/N` prefixes with trailing NUL
alignment bytes. The format layouts follow LLVM's
[archive reader](https://llvm.org/doxygen/Archive_8cpp_source.html) and
[writer](https://llvm.org/doxygen/ArchiveWriter_8cpp_source.html).

The result keeps one resolved span record per physical container member and
the original IDs. It marks resolved special members before calling the shared
index mapper, and rejects duplicate or late special members. A symbol index,
when present, is first; the GNU long-name table precedes ordinary members.
Symbol hints retain index order and duplicates. Sorted BSD indexes are checked
with lexicographic byte comparisons, without sorting the result. Every target must be an ordinary
member's exact header offset. A hint is not a parsed symbol: #7038/#7099 must
verify the target's actual symbols before committing it. The returned session
retains the shared load-once state and remaining work budget; core `open!`
returns the raw payload, while each resolved member's content span excludes a
BSD name prefix. Names and content can be viewed directly in `directory.bytes`.

The adapter adds `sizeof(ArMember)` per physical member and
`sizeof(ArSymbolHint)` per hint to the container's retained-storage charge;
it never copies input names or payloads. It charges 192 work units per raw-name
classification, every visited name/index byte, and index-map comparisons.
Bounds and division checks precede table multiplication and allocation.
The single fixed error records input identity, physical member, index-entry
ordinal, absolute field offset and the full offending unsigned value. Thin
archives, object parsing, filesystem access and canonical-writer admission
remain outside this reader. The fixture/oracle contract is documented in
[`tests/fixtures/ar-dialects/README.md`](../tests/fixtures/ar-dialects/README.md).

`src/linker_archive_output.tl` borrows a native Slice of encoder plans whose
payload strings remain owned by the caller. It preflights the whole layout,
field widths, limits and work before allocating output, then writes canonical
left-justified numeric fields, the terminator, opaque payloads and newline pads.
Metadata -1 requests an allowed blank; all other metadata is nonnegative.
Writers supply names, metadata, special members and physical/index order; the
container never synthesizes dialect indexes. Its byte buffer copies payloads
directly into output, with no intermediate payload String copy. Encoding
charges 120 units plus 16 per pattern per member, and three per output byte
for initialization, writes and final String conversion. `dump` shares session
work and diagnostic limits, emits a 42-byte identity row plus one 103-byte
physical-member row, and charges three units per byte. Fixed-width hexadecimal
IDs, spans and raw names make dumps independent of locale and path spelling.
`linker_archive_core_tests.tl` covers byte goldens, every truncation boundary,
limits, forged/stale IDs, borrowed addresses and a fixed mutation corpus; its
same assertion body runs on both hosts in the native integration manifest and
in inline tests.

AMD64 import-library member encoding lives separately in
`src/linker_coff_import_member_writer.tl`. Its caller supplies a validated DLL
basename/stem pair and ordered, explicit import plans. The encoder validates
the four documented name modes, symbol uniqueness, and configurable work and
output bounds before allocating the result vector. It returns three fixed COFF
support objects followed by one short import object per plan; each member owns
its payload and ordered archive-index symbols. The archive/index layer consumes
these records without deriving names from payload bytes or changing their order.
The encoder does not select exports from package declarations or publish an
archive. Its inline oracle test compares all seven payloads in a maintained
LLVM AMD64 fixture, including the empty-export support objects.

### COFF short import input

`src/linker_coff_import_reader.tl` reads one immutable member payload and a
caller-supplied `ArchiveMemberId`. It does not traverse archives, select or
coalesce members, choose symbol winners, search DLLs, or assign PE addresses.
#7102 consumes its checked records for resolution; #7175 consumes live imports
for PE import tables and thunks; #7127 can reuse the parser for round trips.

Short imports require version 0, AMD64, known code/data/const type, zero
reserved bits, and one of ordinal/exact/no-prefix/undecorate. `EXPORTAS` fails
explicitly. The declared string extent must equal the entire remaining input
and contain exactly two nonempty NUL-terminated strings, with no trailing data.
Portable names use printable ASCII without path separators. DLL basenames also
reject Windows path/wildcard characters and leading/trailing dots. Non-ASCII,
including otherwise valid UTF-8, is outside this profile; no host code page or
Unicode case conversion participates in identity.

The reader reuses the encoder's name policy and transformation. No-prefix
drops exactly one leading `?`, `@` or `_`; undecorate then stops at the first
`@`. Empty transformed names fail. Literal public spellings are preserved,
including an existing `__imp_` prefix; the IAT spelling always prepends another
literal `__imp_`. DLL identity folds only ASCII case and retains the written
basename separately. Ordinal mode requires 1..65535 and produces no hint/name;
named mode preserves any 16-bit hint and produces no ordinal. Timestamp and
hint are provenance rather than identity/order inputs. Code/data/const stay
distinct; conflicting public/IAT identities are left for the resolver.

The shared short-import/bigobj signature is classified from version, complete
header, AMD64 machine, bigobj UUID and checked section/symbol/string-table
extents. Other-object results are header classifications; full ordinary COFF
and bigobj section/symbol semantics belong to their object reader. Unused
bigobj words do not acquire import-header meanings.

Caller limits bound input bytes, every name including the derived IAT symbol,
owned output-string content, and work. Output reserves `6 + 3*public + 2*dll`
bytes before allocating names; fixed record storage and bounded temporary
buffers are separate. Work reserves `64 + 16*input` before field access and
string scans. There are exactly two strings and at most one result/diagnostic.
Division and subtraction checks precede table-count multiplication, and
`SizeOfData` is compared with the remaining span without adding an untrusted
size to an offset. Errors retain the physical member, static field and
member-relative byte. Returned names are owned snapshots of validated input.

Embedded link policy is read by `src/linker_coff_directive_reader.tl`. The
object reader passes a section header summary (object identity, section
number, name, characteristics, relocation and line-number counts) and the
bounds of the section data in the object bytes. The reader admits only a
`.drectve` section with `IMAGE_SCN_LNK_INFO` and no relocations or line numbers.
It tokenizes whitespace-separated options whose payloads may contain quoted
segments. Quote bytes are dropped. A backslash before a quote, adjacent quotes,
quotes in an option name, and NUL are rejected, as is non-ASCII text without a
UTF-8 BOM, because a host ANSI code page is never consulted. With a BOM, every
token must be strict UTF-8. The only admitted options are `/DEFAULTLIB`,
`/NODEFAULTLIB`, `/INCLUDE`, `/EXPORT`, `/ALTERNATENAME`, `/FAILIFMISMATCH`,
`/DELAYLOAD` (file name only), `/DELAY:UNLOAD` and `/DELAY:NOBIND`, matched
ASCII case-insensitively. Each becomes an ordered typed record carrying its
exact byte range and written spelling. Any other option, including response
files and output, search-path, section-layout and security directives, fails
closed with the object, section, byte range and admitted alternatives. Byte,
option and token counts are bounded by caller limits. Reading is pure: default
library order and suppression, forced roots, aliases and mismatch keys belong
to #7102, exports to #7125, delay loads to #7094, and the external-link
preflight to #7423. Directive text is never forwarded to another tool.

Linux profiles ship some `lib*.so` link inputs as tiny GNU ld scripts; glibc's
`libc.so` is `OUTPUT_FORMAT` plus a `GROUP` with a nested `AS_NEEDED`.
`src/linker_script_subset.tl` reads only that implicit subset: `OUTPUT_FORMAT`
(one or three names), `INPUT`, `GROUP`, `AS_NEEDED` nested to a depth limit,
`SEARCH_DIR`, `/* */` comments, quoted names and `-lNAME`. It produces the
commands in order with line and column, and every `INPUT`/`GROUP` file in one
ordered list that the commands index. Anything else is refused by name rather
than partly executed: `SECTIONS`, `INCLUDE`, `INSERT`, `MEMORY`, `PHDRS`,
`PROVIDE` and other GNU commands, assignments, expressions, unknown words,
unbalanced parentheses, unterminated comments or quotes, NUL, control bytes,
and non-ASCII outside quotes. Byte, token, token-length and nesting counts are
bounded by caller limits. Reading is pure; resolving the names against profile
roots and recording them in the link manifest belongs to #8304. The fixtures
under `tests/fixtures/linker-scripts/` are real installed scripts with their
provenance.

`src/linker_version_map.tl` reuses that scanner for the bounded VERSION-map
grammar: named nodes, inheritance from an earlier node, an anonymous sole node,
ordered exact global/local names, and `local: *`. Colon is a separator only in
this grammar, so implicit-script paths retain their spelling. Duplicate bound
names, other globs, expressions and extern-language blocks fail with source,
line and column. Byte/token limits bound scanning; node/symbol and work limits
also bound retained output and name comparisons. #8263's C-export script and
#8293's provider resolver consume this pure parser.

`src/linker_elf_version_codec.tl` encodes and decodes the little-endian Versym,
Verdef/Verdaux and Verneed/Vernaux sections for #8293 and #7042's DSO row.
Callers supply dynstr and metadata counts explicitly. The codec validates
ranges, disjoint record ownership, relative chains, counts, ELF name hashes,
the combined version-index namespace, and the required DSO BASE definition.
Its models retain physical offsets and padding outside records, preserving
both GNU ld's interleaved and lld's grouped Verneed layout. Counts, sizes, name
lengths and work have caller bounds; no component performs I/O or owns linker
state. The public ELF name hash is reusable by #8296's dynamic-section codec.

The fresh-artifact pipeline prepares the runtime once for checked-surface
capture, then passes that same result to artifact finishing. Finishers accept
bytes and text, not AST/IR inputs; they cannot lower again or regenerate side
assembly. The package COFF request always asks for side assembly, and a missing
side artifact is an internal error. The freshness gate rejects mutations that
restore preparation or frontend inputs at this boundary.

Fallbacks retain assembly, without retaining the object image. Future archive
export summaries must be derived at
the successful-image boundary before compiler arenas retire, then returned as
bounded owned data alongside bytes. This preserves the route contract while
the backend migrates to shared machine records; it does not broaden object
eligibility or introduce public strict-mode options (#7452, #7395, #7032).

### ELF relocatable object input

`src/linker_elf_object_reader.tl` is the pure ELF64/LSB/x86-64 `ET_REL`
reader for #8206. `read-object` takes one immutable borrowed byte array and an
`ElfReadRequest` containing caller-assigned input/content tokens and limits.
It returns either an owned syntax directory retaining that single input borrow
or one fixed-size `ElfError` with kind, input/content identity, physical section
and entry ordinals, and exact offending field/byte offset. Header errors have
section/entry -1. At least one diagnostic slot is required. Unsupported class,
encoding, version, OSABI, object type, machine, program headers, `SHT_REL` and
compressed structural metadata have distinct rejection kinds.

Header/section/symbol/rela IDs combine the caller's identity, physical index
and source byte offset. A caller must not reuse a content token for changed
bytes or mutate a returned directory while consumers retain its records. Public
constructors are provenance records, not capability-security boundaries. Names
are bounded raw byte spans, including non-UTF8 bytes; no name or payload is
copied, interned, decompressed or interpreted as instructions. `SHT_NOBITS`
retains its unsigned offset/size but has no file bytes. Inactive `SHT_NULL`
headers also have no file range. All other nonempty ranges must be disjoint
from each other, the ELF header and the section table.

Extended section/name-table counts and parallel `SHT_SYMTAB_SHNDX` words are
validated before index conversion. A symbol retains its local/global boundary,
binding/type, raw `st_other`, low-two-bit SYSV/GNU visibility, special/defined
section index and exact source of an extended index. Common `st_value` is an
alignment, not an address. Relocations retain target/symbol identities, unsigned
field offset, typed number, signed addend and ABI width. Width zero is a known
marker/no fixed field; width -1 is an explicit unknown type. Width checks use a
compressed target's declared uncompressed size; no relocation equation runs.

Groups retain flags/signature/member IDs and require each `SHF_GROUP` section
to occur in exactly one group. Link-order/info links, merge/string entry sizes,
TLS flags, pointer-array suffix priorities, GNU-stack flags and bounded note
owner/descriptor spans remain syntax. `Elf64_Chdr` retains type, uncompressed
size/alignment and compressed bytes. Compressed symbol/string/rela/group/note/
SHNDX tables fail with `UnsupportedCompressedMetadata`: validating their
structural relationships requires a separately owned decompression stage.
Other compressed sections remain opaque, including unknown compression kinds.
Unknown nonallocatable/allocatable section types have distinct class markers;
unknown live sections/relocations must be rejected by the later #7101 admission
layer. This API supplies no winners, symbol resolution, liveness, image layout,
archive/DSO/script access, or EH/DWARF/SFrame/note/TLS semantics. Its next
consumers remain #7038, #7101, #7388, #7471, #7599 and #8185.

Limits cover input/section/symbol/rela/group/note/string counts, retained bytes,
diagnostics and work. Subtraction-based range/count checks precede every
hostile offset addition, cast and variable allocation. A preflight counts
records and checks the entire retained metadata budget before creating arrays;
the bound includes record `sizeof` values, group owners, two sorting ranges per
section and fixed overhead. No retained allocation scales with payload size.
Work conservatively charges byte visits, string/priority scans, note passes,
record visits and sort comparisons/moves before the corresponding operation;
it is not a time limit. A fixed mutation corpus, every structured-file prefix,
all limits at/under their bounds, real high extended indexes, compressed target
bounds and allocation-counter controls exercise this contract. Test-only dumps
use physical order, decimal scalars and hex byte names (empty names use `-`), never addresses or
ambient worker state. Native opt0/1/2 and inline tests share `self-test` bodies;
normal tests embed the recorded bytes and LLVM projections. The separate
`stage2-elf-object-reader-oracle` Linux gate rechecks all producer records with
GNU readelf and LLVM JSON where available. See the [fixture provenance](../tests/fixtures/elf-object/README.md).

## Performance gates

Generated code is compared with `clang -O2` using paired cases under
[`../benchmarks/`](../benchmarks). Compiler and generated-code performance is
tracked with deterministic executed-instruction baselines under
[`../perf/`](../perf), avoiding wall-clock noise in required CI gates.

Required verification is one gate table,
[`scripts/ci-gates.d/`](../scripts/ci-gates.d), run by `scripts/ci-verify.sh`.
The [scripts README](../scripts/README.md#core-development-loop) describes the
table and the gates; read it before changing CI structure.

## CLI

`typelisp --help` lists the commands and the global and common options;
`typelisp <command> --help` and `typelisp help <command>` show its options.
The [command reference](command-reference.md) is generated by
`typelisp reference markdown`. Run `typelisp reference man > typelisp.1` for
a local manual page. Use `typelisp help borrowing`, `typelisp help modules`,
or `typelisp help E0207` to look up language topics and diagnostic explanations.

Run `typelisp completions <shell>` to write a completion script to stdout.
Source the generated script in Bash, in Zsh after `compinit`, or in Fish.
In PowerShell, save it as a `.ps1` file and dot-source it in your profile.
Each adapter asks the installed compiler for candidates at the cursor.
Manifest path candidates include the current package and directly nested
packages with simple directory names. Completion reads directory metadata
without opening manifests, resolving dependencies, or running project code.

See [Machine-readable CLI events](cli-events.md) for the build, check and lint NDJSON stream.

`cli_option_core.tl` owns common compile-option parsing, singleton presence,
repeatable root/cfg ordering and diagnostics. Commands start from the shared
option record and apply their parsed settings. Backend conversion uses the
parsed enum values directly. Package workers serialize the same options, including cfg names.
Names cross the package-discovery scratch/interner boundary as strings and are
interned only after installing the child session; environments containing
parent-session IDs cannot cross that boundary.

`typelisp expand` and LSP `tl/expandMacro` share the query in
`compiler_expand_query.tl`. It checks the source through the production
pipeline, then walks checked `MacroExpansion` nodes to select the innermost
invocation at the requested position and report its enclosing frames. Rendering
uses the existing macro-expression converter and formatter, with an explicit
byte bound. Frame identities and AST nodes belong to that check's pool and
intern session; consumers render their response before the session retires.
Inspection does not evaluate transformers a second time or run generated code.
LSP positions use the negotiated encoding and must identify an exact position
in the document; invalid coordinates are rejected before checking the source.

The [SPEC command defaults](../SPEC.md#command-defaults) apply on both
hosts. `compile`, `build`, `run`, and `test` use the host target, opt level 1,
SSE2, and debug off for source compilation. Package `build`, `run`, and
`test` select dev (opt level 0) by default. `--profile release` selects level 2.
`check`, `lint`, `expand`, and the language server select the same host cfg
aliases as `build`. `repl` and runnable doctests use host compilation at opt
level 1 with the scalar backend.

Use `--target linux-x86_64` or `--target windows-x86_64` on commands that accept
a target when you need cross-compilation or cross-target analysis. For
example, `typelisp compile main.tl --target windows-x86_64` emits Windows
assembly on Linux. Pass the editor's target and extra cfg names through LSP
initialization options. Formatting preserves all cfg branches.

Level 0 skips IR optimization. Level 1 uses the cheap stack-only pipeline.
Levels 2 and s use full register allocation and the full scalar optimization
pipeline, including SSA, GVN, SCCP, LICM, DCE, memory forwarding and
dominance-based bounds-check elimination. Level s skips loop versioning,
unrolling, rotation, unswitching and jump threading. It inlines eligible
single-site callees and tiny single-block callees whose estimated body cost is
below the call overhead. Small arena allocations use shared runtime helpers.
Optimization levels preserve program semantics.

The REPL remembers top-level declarations and evaluates bare expressions by
compiling a scratch program through the real build/run pipeline — there is no
interpreter. `.load <file>` adds a source file's declarations to the current
session after checking the combined session. Scalar results are printed
directly; structs, enums, tuples, and fixed arrays use the stable fallback
`<value: Type>` because TypeLisp does not currently provide runtime reflection
for their contents.

Human-facing `check`, `compile`, `build`, `run`, and test-preflight failures
render error codes, source locations and snippets, carets, secondary labels,
and available help/notes. LSP and other machine consumers keep their structured
or stable flat diagnostic representations. Diagnostic codes are append-only:
published numbers are never renumbered or reused. Run `typelisp explain <code>`
for a description, minimal failing example, suggested fix, and related
references. Code lookup is ASCII case-insensitive. `typelisp explain --list`
prints the registry and `typelisp explain --search <term>` searches its titles
and prose. The code list, with owners and construction sites, is in
[diagnostic-codes.md](../docs/diagnostic-codes.md).

Loader-owned failures enter `compiler-diagnostic-load` with a typed cause when
source context is attached. Resolver helpers keep plain internal messages;
forwarded parser/typechecker diagnostics retain their own codes and provenance.
The `E03..` inventory lists every loader conversion, including package imports.
Ordinary and package loads validate nested module bodies at the shared module
identity boundary. A repeated body, including bodies under different parents,
reports E0307 at the source-file start before either walker transforms it.
An unresolved local dotted import retains its candidate path so normal source
loading reports E0301; dependency declarations control alias routing, while
an unknown explicit `pkg:` include alias remains an E0303 resolution failure.

## Windows argument transport

Both synchronous process paths use one bounded Microsoft C argv encoder.
Validation rejects a quote in the program pathname and an encoded command
exceeding 32767 bytes including its NUL before allocating native resources or
creating a child. Argument escaping doubles backslashes only before quotes
and the closing delimiter; program-name quoting leaves them literal.

Windows startup compacts the command-line copy in place with
the write cursor never ahead of the read cursor. Spaces and tabs delimit
only outside quotes; odd/even backslash runs and doubled quotes inside a
quoted argument follow the same rules as the encoder. The first token uses
the distinct program-name rule. The OS limit of 32767 UTF-16 code units bounds
both the UTF-8 byte copy and 32768 pointers inside the existing 512 KiB boot
pool. Public process builders retain their separate 4096-argument limit.
`process_argv.tl` exercises exact count/bytes through both native spawn modes.

## Async process ownership

Async process start reserves a generation-tagged, boxed registry authority before
preparing descriptors or spawning. Reserved entries own no native resources;
cleanup releases their slots without issuing a wait or close. Successful exec
moves the reservation authority to the returned child and publishes its PID and
capture descriptors while holding the registry lock. The lock is never held
across native process operations. Cloned or fabricated boxes cannot claim either
reserved or live entries because their identities do not match. The Linux process
fault gate covers full capacity before spawn, failure cleanup, concurrent
reservation reuse, cloned reservations, reverse waits and stale live tokens.
A separate mode of the same fixture runs concurrent native starts, failed execs
and waits without the single-threaded fault hooks; both modes check descriptor
and child cleanup.

### ELF shared-object metadata

linker_elf_dso_reader.tl supplies pure ELF64/LSB/x86-64 ET_DYN syntax for
#8300. read-dso borrows immutable input and takes caller-assigned input/content
identity plus DsoLimits. The result retains that borrow, physical program and
dynamic-entry indices/offsets, dynstr/name spans, typed symbols, both hash
directories, soname/needed names, loader flags, and GNU version records.
Identity records are provenance, not capabilities; consumers retain their
owner and must not mutate the input or directory while using its records.
Sectionful symbol IDs refer to their physical section; sectionless IDs use
table index -1 and the dynamic symbol table's file offset.

The checked ELF identity/machine prefix, unsigned range proofs and symbol
decoders are shared with the ET_REL reader. PT_DYNAMIC is unique and its file
offset must agree with translation through PT_LOAD. Load extents cannot wrap,
overlap or map a requested virtual range ambiguously. File size, rather than
memory size, bounds every address translation and open-ended hash/version
walk. Zero-sized load extents are empty. Optional section headers corroborate
dynamic table/symbol/string/hash/version addresses, sizes and entry widths;
a discrepancy is an error, and absent headers never trigger a fallback.
The ancillary section directory is internal; it is not a complete ET_REL model.

DT_HASH nchain or checked GNU bucket/terminated-chain walks establish the
symbol count; both agree when GNU chains encode a count. An empty GNU hash can have
symoffset=1 despite a longer undefined-symbol prefix. A checked SysV count or
the unique dynamic-symbol section supplies that total; its virtual address
still maps through PT_LOAD. Without either, UnsupportedMetadata reports
GNU-empty-symbol-count rather than assuming dynstr adjacency. chain-count
retains the empty/nonempty distinction while symbol-count is complete for
every accepted model. Validation checks reachability,
chain ownership, bucket/name hashes and GNU bloom bits. The shared
linker_elf_dynamic.tl owns dynamic tag classification and the GNU byte hash;
the existing GNU-version codec remains the single SysV name-hash owner.
GNU version extents are preflighted, then decoded by that existing codec,
preserving hidden/default bits, definition/need indices, inheritance,
physical offsets and required BASE. An unresolved version index is rejected.

lookup takes borrowed name/version bytes, hash selection and a work limit.
Empty version selects a non-hidden default; an explicit version can select a
non-default definition. Local, undefined and hidden/internal visibility rows
are absent; weak, protected, TLS and IFUNC definitions retain their syntax.
An explicitly requested unavailable hash is an error. No lookup executes code
or chooses a provider across DSOs. Unknown dynamic tags/loader bits remain raw
syntax for later admission policy. #8293 and #7101 consume these records;
#8300 does not search files, parse linker scripts, resolve imports, relocate
images or add a public linker command. Non-ELF input has a distinct NotElf
result so the caller can dispatch to the script parser.

Limits cover input, segments, sections, dynamic entries, symbols, total version
headers/auxiliaries, string bytes, conservative retained storage, and work.
Every variable allocation has a prior bound. Name/payload bytes remain
borrowed except the bounded version slices required by the existing codec.
Its ownership maps, geometric vector storage, padding and fixed index map are
reserved before decoding. The final section cross-check is charged before
the remaining work budget is handed to that codec. Work is a conservative
operation budget, not a time or OS-memory metric. Errors contain a fixed
field name, physical source offset and original identity; hostile text is
never copied into diagnostics.

The retained reservation includes fixed result/empty-vector storage as well
as variable records. Version name references are checked in the extent pass,
so malformed name diagnostics identify their source word rather than the
untrusted target index.

Only a string table selected by dynsym's section link or an allocated table at
the dynamic string address is corroborating dynstr metadata. In particular,
unallocated strtab/shstrtab addresses of zero do not identify a dynstr whose
valid mapped virtual address is zero. Unrelated allocated string tables
remain unrelated; the section-work reservation checks its product by division
before multiplication.
