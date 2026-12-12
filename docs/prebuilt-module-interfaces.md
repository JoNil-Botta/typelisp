# Prebuilt module interfaces

This record locks the artifacts that let a compiled program consume a
dependency without reading its source: the `.tli` binary module interface, the
`.tlci` macro CTFE companion, and the Stage 2 precompiled archive.
[Compiler architecture](compiler-architecture.md) places them in the pipeline;
[compiler invariants](compiler-invariants.md) own the surrounding contracts.

## Purpose and artifact split

| Artifact | Holds | Never holds |
| --- | --- | --- |
| `.tli` | Semantic exports: types with layout/cleanup/lifetimes, functions with ABI and effect summaries, values, macro handles, dispatch tables, import edges, interface digests, and portable package comptime templates. | Ordinary runtime function bodies, source text, process-local intern IDs, or pointers. |
| `.tlci` | The existing native macro CTFE image: macro entry points, their compiled transformers, the sorted macro identity catalog. | Types, layouts, effect summaries, import edges. |
| `.a` / `.lib` | Stage 2 precompiled code: one `.o` member per module, one section group per function (`--gc-sections` / `/OPT:REF`), plus module data and global-init symbols. | Any interface fact; those stay in `.tli`. |

For ordinary runtime dependencies, the consumer uses the exports and digests
that the producer wrote from checked declarations. The top-level environment
binds a hydrated module's projected declarations. If they consist entirely
of externs, types, macros and non-wildcard imports, the typecheck walk skips
that module. It checks a module containing any other declaration in full.

For a package function with comptime parameters, the consumer hydrates the
portable template, specializes it with the caller's compile-time arguments,
and checks the resulting instance.

A macro handle carries a deterministic `tlci_entry_index` and the companion's
`tlci_catalog_sha256`; the `.tlci` stays the executable image and the handle is
its only reference, so a missing or mismatched companion fails closed instead
of re-expanding source.

Stage 2 archives hold code only. Per-function `.text.<sym>` / `.rodata.<sym>`
sections (Win64: COMDAT) let `--gc-sections`, `/OPT:REF` and the internal
linker's section GC ([#8185](https://github.com/JoNil-Botta/typelisp/issues/8185))
drop unreferenced prebuilt functions, so a prebuilt stdlib does not bloat a
linked binary. Until that GC exists an archive consumer keeps whole module
members; the wire format above is unchanged.

Distribution keeps the artifacts apart: a compact `.tli` bundle (one file per
interface, or one stdlib bundle) beside an external sysroot archive
`<sysroot>/lib/<target>/libstdlib.a` and its `.tlci` companion. Neither archive
members nor `.tli` bytes are embedded in the stage0 image, so
`scripts/check-stage0-size.sh` keeps its ledger — the 10,000,000-byte target
rows and the 15,000,000-byte limit from
[#9440](https://github.com/JoNil-Botta/typelisp/issues/9440) — untouched.

## Core invariants and resource bounds

- **No dependencies, one integer encoding.** The reader imports nothing
  beyond `stdlib.byte_le`, `stdlib.byte_reader` and `stdlib.crypto_sha256`;
  every integer is little-endian, unsigned and fixed-width, and floats appear
  only as `f64` bit patterns.
- **Bounded reading.** All reads go through the checked cursor of
  [compiler_incremental_binary.tl](../src/compiler_incremental_binary.tl):
  work, owned bytes, string bytes, counts and recursion are capped before any
  allocation, and offsets/lengths pairs are subtraction-checked before use.
- **Cryptographic integrity.** `content_sha256`, `module_sha256`,
  `import_tli_sha256`, `source_sha256`, `cfg_fingerprint_sha256` and
  `tlci_catalog_sha256` are SHA-256 from `stdlib.crypto_sha256`. This replaces
  the `.tlci` image's non-cryptographic polynomial digest
  (`h = h * 131 + b mod 2^31 - 1`), which stays `.tlci`-internal.
- **Zero process-local identities.** Every name, path, symbol and lifetime is
  an index into one dense deduplicated UTF-8 string pool; index `0` is `""`
  and means "absent". Intern ids, pool ids and pointer keys never appear, so a
  fresh job decodes what the writer encoded.
- **Canonical order.** Modules are sorted by module name; inside a module the
  imports, types, functions, values, macros, dispatches and global-write rows
  are sorted deterministically (byte order for strings, then kind, then
  symbol). `global_inits` is the one order-significant table: it preserves
  startup order. A fixed writer is bit-identical on every host; a decoder
  verifies order instead of sorting.
- **Fail-closed decoding.** Magic, `schema_version`, flag bits, section
  offsets/lengths, string-pool references, UTF-8 validity, counts, list
  lengths, `TliType` tags, cleanup/repr/ABI tags, recursion depth `<= 64` and
  every digest mismatch return a structured `TliDecodeError` (`Magic`,
  `SchemaVersion`, `Flags`, `Truncated`, `OffsetOutOfRange`, `Overlap`,
  `Utf8`, `Limit`, `StringIdOutOfRange`, `UnknownTag`, `DigestMismatch`,
  `CfgFingerprintMismatch`, `CompilerBuildMismatch`, `TargetMismatch`,
  `TrailingBytes`). Nothing is left partially decoded into a useable state.
  `schema_version` is `11` and there is no compatibility reader, so a newer
  reader rejects an older version instead of guessing.
- **Lazy, job-scoped decoding.** The Module Directory alone answers
  `inspect`-style summaries. A record decodes on first use into the current
  job's scratch arena. Its semantic names, types, and package templates
  project into the consumer's active compiler pools. The wire bytes, string
  pool and decoded records stay in the job arena, so
  `scripts/verify-compile-profile.sh` keeps its `<= 1 MiB` post-emission pool
  release and `<= 4 MiB` batch-live drift bounds.

## `.tli` v11 wire format

Bytes are packed in this order with no padding and no gaps: header, string
pool, module directory, module records, compact IR. Offsets and lengths are
absolute from byte `0`.

### File header (144 bytes)

| Bytes | Field | Meaning |
| --- | --- | --- |
| `[0..4]` | `magic` | `"TLI\0"` (`0x00494C54`, little-endian) |
| `[4..8]` | `schema_version: u32` | `11` |
| `[8..12]` | `flags: u32` | bit0 `IS_STDLIB_BUNDLE`, bit1 `HAS_COMPACT_IR`, bit2 `HAS_TLCI_COMPANION`; other bits `0` |
| `[12..16]` | `module_count: u32` | directory entries |
| `[16..24]` | `total_byte_len: u64` | must equal the file length |
| `[24..32]`, `[32..40]` | `string_pool_offset`, `string_pool_len: u64` | must not overlap another section |
| `[40..48]`, `[48..56]` | `module_dir_offset`, `module_dir_len: u64` | must not overlap another section |
| `[56..64]`, `[64..72]` | `compact_ir_offset`, `compact_ir_len: u64` | both `0` when absent |
| `[72..76]` | `compiler_build_str_id: u32` | writer's build identity |
| `[76..80]` | `target_triple_str_id: u32` | writer's target |
| `[80..112]` | `content_sha256: [u8; 32]` | SHA-256 over `[0..80] || [112..total_byte_len]` |
| `[112..144]` | `index_sha256: [u8; 32]` | SHA-256 over `[0..80] || [144..module_dir_offset + module_dir_len]` |

The build and target ids gate layout and ABI: a mismatch fails closed.
An open names its trust tier (`TliTrust` in
[compiler_tli_codec.tl](../src/compiler_tli_codec.tl)). A full open
(`inspect`, round trips, extra and package `.tli`) verifies both
`index_sha256` and `content_sha256`. A lazy compile open (`--sysroot`, a
sysroot from the environment) skips `index_sha256` and `content_sha256` to
avoid hashing the string pool and directory on every compile; it validates
header fields, section bounds, every read string-pool entry's UTF-8, every
decoded module record's `module_sha256`, and every decoded compact body's
`inline_ir_sha256`. The sysroot discovered beside the running compiler, whose
header names that compiler's build, is part of the installation: its open
checks the same structure and identity but no digest. Embedded `.tlci` frames
in the compiler's `.rodata` likewise skip the image content hash; the
build-time envelope verifier still checks their index hash and SHA-256.

### String pool

`u32 count`, then `u32 offsets[count + 1]`, then the text: entry `i` is the
UTF-8 bytes `[offsets[i]..offsets[i + 1])` of the text that follows the table.
`offsets[0]` and `offsets[1]` are `0` (index `0` is `""`) and
`offsets[count]` ends the section. The writer deduplicates and sorts by UTF-8
byte order, so the pool is canonical. A lazy open reads only the count and
the table's end points; an entry's two offsets, its bounds and its UTF-8 are
checked when a record first uses it, and a full open checks every entry and
the strict order.

### Module directory

`module_count` × 56-byte entries, sorted by module name:

```
u32 module_name_str_id
u32 module_flags        ; bit0 HAS_GLOBAL_INIT, bit1 HAS_MACROS, bit2 HAS_OPAQUE_TYPES,
                        ; bit3 HAS_EXTERN_LINKS, bit4 IS_PRELUDE, bit5 HAS_TEMPLATES
u64 record_offset
u64 record_len
u8  module_sha256[32]   ; SHA-256 over record bytes only
```

`record_offset`/`record_len` stay inside `total_byte_len` and overlap no other
section or record. The 56-byte entry is scanned eagerly; records decode lazily.

### Per-module record (`TliModuleRecord`)

```
u32 module_name_str_id
u32 source_path_str_id
u8  source_sha256[32]
u8  cfg_fingerprint_sha256[32]
u32 module_flags
list<import> list<s:global_init> list<type> list<fn>
list<value> list<macro> list<dispatch>
list<t:Func> arena_call_types list<list<u32>> arena_call_sets
list<list<(s:global_symbol, u8 write_flags)>> global_write_sets
[blob<surface_identity> blob<surface_ast>] ; when HAS_TEMPLATES
```

`list<T>` is `u32 count` plus `count` items. `s:x` is a string-pool id; `t` is a
nested `TliType`; `s:nominal` is the canonical nominal type name string id
matching `AstType.(Struct id)` / `AstType.(Enum id)` (portable across files
without cross-file table indices).

The two length-prefixed blobs use the versioned surface identity and AST
codecs. They carry the package module's expanded comptime-parameter function
declarations, including their bodies and definition-site identities. The
module record digest covers both blobs, and its source and cfg digests bind
them to the same build inputs as the module's runtime exports. Inline pattern
and declaration nesting is limited to depth 64, with roots at depth zero.
The producer rejects templates above either bound, and the reader reports
`Limit` when a payload exceeds one.

a) `imports`: `import = s:module u8:kind s:alias s:item sha256:import_tli_sha256`, where
   `kind` is the `AstImportKind` tag (0 `Module`, 1 `ModuleAll`,
   2 `ModuleItem`, 3 `Macro`, 4 `MacroDecls`). The digest pins the dependency
   interface; a change invalidates every fact cached across it. The binding
   alias preserves the defining module's scope for native macro hygiene.
   `item` is present only for `ModuleItem`. A module generated by an import
   macro has its own record with the originating source path and digest. The
   checked import pins its generated module record alongside any dependency
   on the macro provider.
b) `global_inits`: ordered `s:symbol` startup entries. A module with runtime
   global initializers records its single `() -> unit` archive wrapper,
   `__tl_mod_init_<module-name>`. The wrapper runs the module's initializers
   and stores their results. Hydration orders dependencies before importers.
c) `types` (`TliTypeDecl`): `u8 kind` (0 `Struct`, 1 `Enum`), `s:name`,
   `s:module`, `u32 flags` (bit0 `MUST_USE`, bit1 `OPAQUE`, bit2 `COMPTIME_ONLY`,
   bit3 `IS_UNSAFE`, bit4 `HAS_CLEANUP`), `u64 layout_size`, `u64 layout_align`
   (the checked `TcLayoutInfo`), `u8 repr_kind` (0 `Default`, 1 `C`),
   `u64 repr_align`, `cleanup_tag cleanup`, optional `s:cleanup_link_symbol`
   when bit 4 is set, `list<s:lifetime>`, then Struct
   `list<field>` or Enum `list<variant>`, where
   `field = s:name t:type cleanup_tag cleanup u64 byte_offset u64 explicit_align u8 opaque`
   and `variant = s:name list<payload>` with
   `payload = t:type cleanup_tag cleanup`. `cleanup_tag` is `AstFieldCleanup`
   verbatim: 0 `No`, 1 `Fn` + `s:cleanup_fn`, 2 `Owned` (tag 2 is valid only on
   struct fields and enum payloads; type-level `AstStructCleanup` /
   `AstEnumCleanup` allow only 0 and 1). Package interfaces retain the generated
   cleanup's archive symbol alongside its semantic name. Archive symbols escape
   the producer-owned path and qualified declaration name before native mangling.
   `explicit_align` is `0` for a field that declares none, matching `AstFieldAligns`. The field's `opaque` tag is 0 for a public field
   or 1 for a field declared `(:opaque)`. The interface retains the full representation
   for ABI and family access, while callers obey the opaque construction
   and field-access gates of
   [#8733](https://github.com/JoNil-Botta/typelisp/issues/8733) and
   [#8735](https://github.com/JoNil-Botta/typelisp/issues/8735).
d) `functions` (`TliFnDecl`): `s:name`, `s:module`, `s:link_symbol`, `u8 abi`
   (0 `TypeLisp`, 1 `C`, 2 `CVarargsOpen`, 3 `CVarargsTyped`), `u8 fn_meta_kind`
   (0 `No`, 1 `Export`, 2 `SpmdCallable`), `s:export_symbol`, `u8 is_extern`,
   `u64 extern_flags`, `list<(u8 kind, s:name)> extern_link_inputs`,
   `list<(s:name, t:type, u8 is_mut)> params`, `t:return_type`, then
   `TliFnSummary`: `u32 effect_flags` (bit0 `UNSAFE`, bit1 `COMPTIME`,
   bit2 `PURE` for a checked comptime declaration or a runtime function that
   returns, writes no global, makes no indirect call and reaches no unsafe,
   extern or comptime-purity-rejected declaration; hydrated references in
   macro and comptime bodies require it, bit3 `NEVER_RETURNS`, bit4 `STORES_AMBIENT_ARENA_GLOBAL`,
   bit5 `HAS_INDIRECT_EFFECTS`, bit6 `HAS_INLINE_IR`, bit7 `MUST_USE`,
   bit8 `STORES_AMBIENT_ARENA_ARG` for writes of ambient-arena values through
   an argument, bit9 `SPMD_INLINEABLE` when the compact body carries a checked
   SPMD inline expression tree, bit10 `NO_MODULE_INITS` when the function's
   whole-library call/global graph cannot reach any runtime module initializer,
   bit11 `COLD`, bit12 `SPMD_SCALAR` for the ordinary active-lane call
   described in SPEC 5.15, bit13 `SPMD_LANE_SAFE` for an ordinary runtime
   TypeLisp definition with scalar lane parameters and result, a lane-safe
   call graph and an empty global write list, bit14 `ARENA_CALLS_ANY` when
   the arena-store graph reaches the whole callable union, bit15
   `ARENA_CALLBACK` when the function's value escapes in its module, so a
   consumer makes it a callback of its parameter types' arena-store bucket
   as a source reference does, bit16 `SPAWN_CALLS_ANY` when the function's
   safe code reaches a call through a function value whose signature
   `spawn_call_set` cannot name, so a spawned-task check routes it to every
   callback, bit17 `SPAWN_CALLBACK` when the function's value escapes in its
   module's safe code, derived from the spawn graph where `unsafe` is exempt,
   so a consumer's spawned-task check makes it a callback of its signature
   bucket). A source check adds every runtime lambda
   body to its parameter types' bucket and to the plain indirect union,
   whether or not the lambda escapes, so each bucket and return type that a
   module's lambdas join gets one synthetic row `<lambda <module> <k>>`, a
   name no source identifier spells, with the never-defined link symbol
   `__tl_lambda_callback_<module>_<k>`: a never-called `(-> params ret)`
   function, where `ret` is the lambdas' declared return type, which a
   spawned-task check files the row under as it files a source lambda, or
   the type variable `<lambda return>` for lambdas without one, which it
   files as a wild candidate that every signature reaches
   ([#11201](https://github.com/JoNil-Botta/typelisp/issues/11201)), with
   `ARENA_CALLBACK` and the bucket's arena-store effects,
   call set and global writes (`ARENA_CALLS_ANY` and the whole indirect
   union's writes when the bucket is past the producer's effect tables), and
   the spawn writes and reads of the lambdas' spawn bucket. A consumer seeds it like an escaping function, so a prebuilt
   lambda reaches what its source body reaches
   ([#11068](https://github.com/JoNil-Botta/typelisp/issues/11068)). The
   producer checks the same
   transitive body property as a source consumer. A caller can use a
   lane-safe callee as part of its own proof. `SPMD_SCALAR` additionally
   requires `SPMD_LANE_SAFE` and records that a reachable intrinsic needs
   the ordinary active-lane call route.
   The remaining summary fields are
   `u64 arena_arg_store_mask` (params 0..63),
   `list<u32> arena_arg_store_extra` (params >= 64),
   `u32 arena_call_set` (`0` when the function reaches no arena-store call
   bucket by type, always under `ARENA_CALLS_ANY`; `k > 0` names row
   `k - 1` of the record's `arena_call_sets`),
   `u32 global_write_set` (`0` when the function writes no global; `k > 0`
   names row `k - 1` of the record's `global_write_sets`, the globals the
   function reaches in `TcGlobalCallEffects.graph`, where a call through a
   function value reaches the arena-store bucket of its signature, as a
   source check routes it, rather than every callback of the library; a
   declaration with no body here keeps the whole indirect union
   ([#11168](https://github.com/JoNil-Botta/typelisp/issues/11168))),
   `u32 spawn_write_set` and `u32 spawn_read_set` (the same encoding: the
   globals the function writes and reads in the graph a source spawned-task
   check builds, `tc-spawn-global-collector`, where `unsafe` code is exempt
   and a call through a function value reaches the callbacks of its
   parameter and return types; a consumer's spawned-task check seeds them
   instead of the global writes
   ([#11179](https://github.com/JoNil-Botta/typelisp/issues/11179))),
   `u32 spawn_call_set` (`0` when the function's safe code reaches no call
   through a function value, always under `SPAWN_CALLS_ANY`; `k > 0` names
   row `k - 1` of `arena_call_sets`, whose `(-> params ret)` signatures are
   every call through a function value that code reaches in the same graph,
   transitively through the library's rows and callbacks, including a
   callback it stores in a struct field or captures in a returned closure; a
   spawned-task check routes the function to its own buckets of those
   signatures, so a consumer callback reaches it as from source
   ([#11168](https://github.com/JoNil-Botta/typelisp/issues/11168))),
   `i64 call_memory` (`-1` when absent, otherwise packed optimizer call-memory
   bits), `u8 call_clean` (bits 0..3: memory/global/unconditional-global/header
   cleanliness; bits 4..7 reserved `0`), `i64 return_alias` (`0` = none,
   `k > 0` = returns parameter `k - 1` unchanged),
   `u64 inline_ir_offset` (relative to `compact_ir_offset`, `0` when absent),
   `u32 inline_ir_len` (`0` when absent), `u8 inline_ir_sha256[32]` (SHA-256 of
   the body slice `[compact_ir_offset + inline_ir_offset, +inline_ir_len)`,
   all-zero when absent).
   The ABI byte is wire identity, not `AstExternAbi`'s declaration order: `0`
   is the `TypeLisp` convention of
   [#8485](https://github.com/JoNil-Botta/typelisp/issues/8485), and
   `arena_arg_store_*` records which of the function's own parameters it calls
   inside an arena scope, as described in
   [#8681](https://github.com/JoNil-Botta/typelisp/issues/8681).
   A call through a function value of known parameter types reaches only the
   arena-store bucket of those types, the callbacks of that signature. The
   consumer recomputes each `arena_call_types` bucket from its own resolution
   of the types, so a prebuilt summary reaches what a source check reaches
   ([#10956](https://github.com/JoNil-Botta/typelisp/issues/10956)).
   The record lists each distinct `(-> params unit)` call signature of a
   bucket that one of its summaries reaches, and each distinct spawn call
   signature, once, in `arena_call_types`, and
   each distinct set of those signatures once, as a row of `arena_call_types`
   indices in `arena_call_sets`; summaries that reach the same buckets share
   a row. A summary or row naming a missing row or type fails decoding.
   Likewise each distinct non-empty list of global writes, spawn writes or
   spawn reads is one row of `global_write_sets`, sorted by symbol, and
   summaries with the same list share it; an empty row or a summary naming a missing row fails
   decoding.
e) `values` (`TliValueDecl`): `s:name`, `s:module`, `s:link_symbol`,
   `t:value_type`, `u32 flags` (bit0 `COMPTIME`, bit1 `IS_UNSAFE`, bit2
   `HAS_GLOBAL_INIT`, bit3 `HAS_CONST_VALUE`), `u8 is_extern`,
   `list<(u8 kind, s:name)> extern_link_inputs`, then `u8 const_kind` and payload:
   0 `None` —, 1 `I64` `u64`, 2 `U64` `u64`, 3 `F64Bits` `u64`, 4 `Bool` `u8`,
   5 `String` `u32 len + utf8`, 6 `Bytes` `u32 len + bytes`. Only extern
   values may carry link inputs. The link-input tags are 0 `Lib`, 1
   `Search`, and 2 `Arg`, as for functions.
f) `macros` (`TliMacroHandle`): `s:name`, `s:module`, `s:macro_identity`,
   `u32 flags` (bit0 `HAS_NATIVE_TLCI`, bit1 `IS_SHELL_TLCI`, bit2
   `COMPTIME_ONLY`, bit3 `EMITS_DECLS`, bit4 `USES_EXPR_TYPE`), `u8 result_kind` (0 expression,
   1 `Decls`, 2 `Module`), `list<macro_param> params`,
   `i64 tlci_entry_index` (`-1` when absent), `tlci_catalog_sha256[32]`.
   `macro_param` matches `AstMacroParam.Param` verbatim:
   `(s:param_name, t:param_type, u8 is_by_ref, list<u8> type_kinds)`.
   `tlci_entry_index` is the zero-based registration table index returned by
   the native loader for this identity. `tlci_catalog_sha256` hashes the
   exact, decoded TLCI image that owns that registration table. An embedded
   macro resolves in its independently loadable native image. Shell records
   keep the image digest and carry entry index `-1`. An absent companion
   uses a zero digest and entry index `-1`.
g) `dispatches` (`TliDispatchDecl`): `s:name`, `s:module`, `s:link_symbol`,
   `u32 flags` (bit0 `UNSAFE`), `TliType signature`, then a `TliFnSummary`
   with the same encoding as a function's. A dispatch call runs one of its
   variants, so the summary is their join: `PURE` and `NEVER` only when every
   variant has them, every other effect, arena-argument store and global
   write when any variant has it. `ARENA_CALLBACK` is the dispatch's own: set
   when the dispatch's value escapes, never joined from a variant. A dispatch summary never carries a compact
   body: `HAS_INLINE_IR`, `SPMD_INLINEABLE`, `SPMD_SCALAR` and `SPMD_LANE_SAFE` are rejected,
   `call_memory` is `-1`, and the inline-IR slice and digest are zero. O2
   external summaries cover a dispatch's archive symbol like a function's.

### `TliType` tags

`TliType` is `u8 tag` plus its operands, covering every `AstType` variant with
the same meanings: a child `AstType` id becomes a nested `TliType`, a
`Box AstTypeList` a counted list, a `Box AstLifetimeList` a
`list<s:lifetime>`, and a nominal id an `s:nominal`.

| Tag | Variant | Operands |
| --- | --- | --- |
| 0–16 | `I64`(0), `I32`(1), `I16`(2), `I8`(3), `U64`(4), `U32`(5), `U16`(6), `U8`(7), `F64`(8), `F32`(9), `Bool`(10), `Char`(11), `String`(12), `Str`(13), `Bytes`(14), `Unit`(15), `Never`(16) | — |
| 17 | `Expr` | — |
| 18 | `ExprList` | — |
| 19 | `Func` | `list<t> params, t ret` |
| 20 | `Tuple` | `list<t> items` |
| 21 | `Array` | `t elem, u64 len` |
| 22 | `DynArray` | `t elem` |
| 23 | `Box` | `t elem` |
| 24 | `Region` | `s:lifetime, t inner` |
| 25 | `Ref` | `s:lifetime, t inner` |
| 26 | `MutRef` | `s:lifetime, t inner` |
| 27 | `Enum` | `s:nominal` |
| 28 | `EnumArgs` | `s:nominal, list<s:lifetime>` |
| 29 | `Struct` | `s:nominal` |
| 30 | `StructArgs` | `s:nominal, list<s:lifetime>` |
| 31 | `Var` | `s:type_var` |
| 32 | `VarArgs` | `s:type_var, list<s:lifetime>` |
| 33 | `Ptr` | `t elem` |
| 34 | `MutPtr` | `t elem` |
| 35 | `Slice` | `t elem` |
| 36 | `CFunc` | `t signature, u8 mode` (0 `Nullable`, 1 `NonNull`, 2 `UnsafeNullable`, 3 `UnsafeNonNull`) |
| 37 | `Invalidate` | `s:lifetime, t inner` |

Tag values are frozen: a new `AstType` variant appends tag 38 and bumps
`schema_version`. `Expr` and `ExprList` appear only under a `COMPTIME_ONLY`
declaration or macro parameter type; nesting depth is the checked recursion
bound (`<= 64`), so no hostile file can exhaust the stack.

### Compact IR section (optional, v3)

When `HAS_COMPACT_IR` (header flag bit 1) is set, `compact_ir_offset` sits
immediately after the last module record and `compact_ir_offset +
compact_ir_len == total_len`. When `HAS_COMPACT_IR` is clear, both fields are
`0` and no function summary may set `HAS_INLINE_IR` or `SPMD_INLINEABLE`.

The section layout is:

1. `u32 section_flags` (reserved, `0` in v3), `u32 compact_global_count`,
   followed by `compact_global_count` canonicalized `TliCompactGlobal` records
   sorted by symbol: `(s:symbol, t:type, u8 flags [bit0 NEVER_WRITTEN],
   TliCompactValue literal_init)`. Non-literal initializers are rejected.
2. `u32 compact_body_count`, followed by `compact_body_count` canonicalized
   `TliCompactBody` records sorted by `(module_name, fn_name, link_symbol)`.
   Each body is addressed directly by `TliFnSummary.{inline_ir_offset,
   inline_ir_len, inline_ir_sha256}` (offset relative to `compact_ir_offset`,
   SHA-256 verified before decode):
   - `u8 kind` bitmask: bit 0 `HAS_IR`, bit 1 `HAS_SPMD_EXPR` (valid values
     `1`, `2`, `3`; must agree with `HAS_INLINE_IR` and `SPMD_INLINEABLE`).
   - When `HAS_IR` is set: `u8 ir_flags` (bit 0 `CALL_FREE`), `u32 instr_count`
     (enabling O(1) header peeks), `list<(s:name, t:type,
     u32 var_id)> params`, `t:ret_type`, `u32 next_var`, optional
     `TliCompactReturnStorage`, `list<TliCompactBlock>` (30 instruction tags over
     dense block labels and archive link symbols), and
     `list<TliCompactExternRef>` for every referenced non-builtin function or
     global so transitive callees hydrate with no stdlib-only symbol
     assumptions.
   - When `HAS_SPMD_EXPR` is set: a checked scalar `TliSpmdExpr` tree (nesting
     depth `<= 64`, module-local unqualified references pre-qualified) hydrated
     on demand into `AstImportedSpmdMetadata.Inline` during `foreach` typecheck
     and lowering at all optimization levels.

Direct compiler guards have dedicated instruction tags and no arguments.
Tag 27 encodes `GuardCall(u32 dst, u8 shift)` and tag 28 encodes
`GuardTailCall(u8 shift)`, both returning `never`. Tag 29 encodes
`UnitBoundsGuard(u32 dst)` for the total-enum switch trap. The reader
accepts only 0 for bounds and 1 for shift and resolves the private callee
in the consumer's active builtin table. Explicit calls retain their ordinary
symbol even when the spelling and signature match a guard. Schema 10 lost
that distinction when writing a guard as a named call.

Consumers hydrate `compact_ir` lazily into available-externally IR definitions
(`body_available = true` on `CompilerIrExtern`) right before retiring the TLI
arena: `--opt-level 0` and `--opt-level 1` skip hydrating `HAS_IR` bodies (while
`HAS_SPMD_EXPR` still hydrates on demand during `foreach` at all opt levels);
`--opt-level 2` decodes the transitive closure of called `HAS_IR` bodies,
injects referenced `NEVER_WRITTEN` `compact_globals`, and seeds optimizer
external summaries from packed `TliFnSummary` facts (`call_memory`,
`call_clean`, `return_alias`, `global_writes`, `PURE`, `NEVER_RETURNS`).
`opt-strip-available-externally!` drops all available-externally bodies and
extern-declared globals before backend emission so out-of-line calls link
against `libstdlib.a`.

A job may attach several bundles (the sysroot `stdlib.tli` plus each package
dependency's `.tli`). Hydration walks every attached bundle in one startup
order: each hydrated function and dispatch summary records its owning module,
so compact bodies decode from that bundle's own section, and external
summaries, startup inits and imports span all bundles. Only the stdlib
bundle carries `compact_ir`; package bundles leave `HAS_COMPACT_IR` clear and
skip the decode. Startup-init pruning applies to stdlib inits only: a package
module's inits, and the inits it imports, always run.

### Projecting ordinary stdlib functions

The executable driver can defer ordinary function declarations for a file
containing only ordinary runtime functions and one named import from the
compiler's own stdlib bundle. The loader checks the declarations after applying
any implicit module identity. Functions with `:export-symbol` require all
externs for backend collision checks, even those the program never calls.
SPMD callables, comptime functions, templates, declaration generators and
other top-level forms also keep the full declaration path.

The imported closure must have no templates, selected imports, wildcard
imports or pending source modules. Packages and explicit external interfaces
always use full projection. Both paths admit records and retain every callee
summary, archive identity and startup dependency before expansion.

The deferred entries record catalog coordinates and declaration positions.
Macro expansion builds the full callable surface in its own symbol table and
type environment so reflection and hygiene can see every provider. Before
lowering, the driver restores all providers of names in expanded expressions
and implicit cleanup hooks, in their original module order. SPMD expressions
in the expanded pool require the full surface because typechecking and
lowering can load compact bodies that call additional functions. This also
covers macro-generated loops. Remaining comptime or resource expressions
and names without recoverable spellings require the full surface too.
Diagnostics consider every visible name, breaking equal-distance ties by
member spelling before adding the caller's module qualifier.

## Sysroot discovery

`typelisp inspect sysroot` discovers the stdlib interface for the selected
`--target` (the host target by default). `--sysroot <dir>` takes precedence
over `TYPELISP_SYSROOT`. Both select `<dir>/lib/<target-triple>/stdlib.tli`.
With neither set, discovery checks the running executable's directory and
then its parent for `lib/<target-triple>/stdlib.tli`. The executable path
comes from the operating system. `--no-prebuilt-stdlib` disables discovery,
and `TYPELISP_SYSROOT=none` disables it when no explicit path is supplied.
`typelisp build` accepts the same selection options and checks the selected
bundle's envelope before source compilation. Inspect validates the selected
bundle's compiler build and target and prints
the directory with no record decoding. Hydration validates the configuration
fingerprint and module and import digests as each closure is loaded.

A compile job keeps the source stdlib, with no prebuilt interface, only when a
stdlib root explicitly overrides the embedded stdlib (or when disabled via
`--no-prebuilt-stdlib` / `TYPELISP_SYSROOT=none`). Both `--opt-level 2` and
SPMD `foreach` (in entry and non-entry modules) compile directly against
prebuilt `stdlib.tli` + `libstdlib.a` via the `compact_ir` section.

## Staged delivery and retirement conditions

1. **Stage 1 — format and codec.** This document, a standalone `.tli`
   writer/reader (bounded, digest-checked, `TliDecodeError`-returning),
   `typelisp inspect` support, and a stdlib emit/read round-trip whose
   re-emitted bytes are bit-identical; no consumer changes semantics yet.
2. **Stage 2 — prebuilt stdlib.** Per-function section GC and
   `<sysroot>/lib/<target>/libstdlib.a`, a `stdlib.tli` loader that typechecks
   and lowers against the interface, and the opt2 compact-IR path; stdlib
   consumers stop loading source.
3. **Stage 3 — packages and incrementality.** `kind "lib"` packages publish a
   `.tli`, and the incremental identity of
   [#7023](https://github.com/JoNil-Botta/typelisp/issues/7023) keys on these
   module digests. This retires whole-body `SurfaceAstHydration`
   ([compiler_surface_ast.tl](../src/compiler_surface_ast.tl)) carried as
   `.tlci` aux kind 2 (`tlci-aux-kind-frontend-ast`).

Every stage lands its reader and writer together: no read-old-write-new window.
