;; The dynamic binding plan for a PIE, dynamic ET_EXEC or DSO output (#8292).
;; For every symbol of the selected graph it fixes the final binding class,
;; .dynsym membership and export, and for every relocation edge the access
;; form. GOT/PLT planners, the dynamic relocation emitter and the table
;; builders consume this plan; none of them re-derives binding.
;;
;; Rows are packed integers: one i64 per graph symbol and one u8 form per graph
;; edge, so consumers index them directly. No text relocation is ever planned;
;; an access the output cannot express fails with the symbol, the input
;; section and the reason.
(import linker_static_graph as graph)
(import linker_elf_static_input as input)
(import linker_elf_static_layout as layout)
(import linker_elf_object_reader as elf)
(import linker_gc_core as gc)
(import linker_version_map as version_map)
(import linker_elf_dso_reader as dso)
(import linker_elf_dso_select as select)
(import native_link_manifest_types as native)
(import stdlib.vector)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)

(defenum Output
  (Pie)
  (DynamicExec)
  (Dso))

;; `ExportNames` are the canonical export records (#7396/#8263): exactly these
;; definitions reach a DSO's .dynsym. `ExportAll` exports every default or
;; protected global definition, as an executable's --export-dynamic does.
(defenum Exports
  (ExportReferenced)
  (ExportAll)
  (ExportNames (__tl_dyn-array String))
  ;; Every default or protected global definition except these names: a
  ;; VERSION map without `local: *`.
  (ExportExcept (__tl_dyn-array String)))

(defstruct Policy
  (output Output)
  ;; -Bsymbolic: exported default definitions of a DSO bind locally.
  (symbolic bool)
  ;; Whether an executable may take copy relocations for DSO data.
  (copy-relocs bool)
  (exports Exports)
  ;; With `ExportNames`, the runtime symbols exported beside the records:
  ;; `cdylib-runtime-exports` of the profile's runtime family (#11106).
  (runtime-exports (__tl_dyn-array String)))

;; Provider kinds, from the providing DSO's st_type.
(define provider-function : i64
  0)
(define provider-object : i64
  1)
(define provider-tls : i64
  2)
(define provider-other : i64
  3)

;; What one linked DSO says about a name. A `defined` row is the definition
;; #8293's provider selection bound a reference to, named as the reference is
;; written (`name` or `name@V`); the first defined row of a name wins. Every
;; other row is a default or protected global of the DSO's .dynsym, defined
;; (`section` > 0) or referenced (`section` 0): either makes an executable
;; definition of that name dynamic, and a definition at a copied symbol's
;; address is exported with the copy. `symbol` is the DSO's .dynsym index,
;; `section` its st_shndx, `value` its st_value. `version`, set only on a
;; row at the address of a bound object definition (a possible copy alias),
;; names the version defining it; it is "" otherwise, or when unversioned or
;; the base version.
(defstruct Provider
  (name String)
  (dso i64)
  (defined bool)
  (kind i64)
  (size i64)
  (weak bool)
  (protected bool)
  (symbol i64)
  (section i64)
  (value i64)
  (version String))

;; A DSO definition at the address of copied `symbol` other than the copied
;; one (a weak alias such as `environ` of `__environ`): exported at the copy.
;; `alias` is the graph symbol that shares the copy under this name, or -1
;; when only the DSO names it. `relocated` marks the alias the R_X86_64_COPY
;; names, the first strong one when the copied definition is weak, as GNU ld
;; does.
(defstruct CopyAlias
  (provider i64)
  (symbol i64)
  (alias i64)
  (relocated bool))

(import (vector.vector CopyAlias core) as alias_vec)

;; Binding classes.
(define local-final : i64
  0)
(define preemptible : i64
  1)
(define protected : i64
  2)
(define hidden : i64
  3)
(define import : i64
  4)
(define weak-import : i64
  5)
(define weak-zero : i64
  6)

;; Access forms. `relative` and `symbolic` are the two dynamic relocation
;; forms: R_X86_64_RELATIVE for a locally bound address, a symbol-relative
;; R_X86_64_64 against a .dynsym entry otherwise.
(define form-none : i64
  0)
(define form-direct : i64
  1)
(define form-got : i64
  2)
(define form-plt : i64
  3)
(define form-copy : i64
  4)
(define form-relative : i64
  5)
(define form-symbolic : i64
  6)

;; TLS access forms (x86-64 psABI TLS models). `tls-le` writes the
;; thread-pointer offset in place; an executable relaxes every
;; general-dynamic, local-dynamic and initial-exec sequence of a locally bound
;; symbol to it. `tls-ie` reads that offset from a GOT slot
;; (R_X86_64_TPOFF64); an executable relaxes general-dynamic access to an
;; imported symbol to it. `tls-gd` is a GOT pair (DTPMOD64, DTPOFF64) for
;; `__tls_get_addr`, `tls-ld` the module's one shared pair, and `tls-dtpoff`
;; an offset in the module's TLS block.
(define form-tls-le : i64
  7)
(define form-tls-ie : i64
  8)
(define form-tls-gd : i64
  9)
(define form-tls-ld : i64
  10)
(define form-tls-dtpoff : i64
  11)

;; Row bits: class (0-3), .dynsym (4), exported definition (5), copy
;; relocation (6), canonical PLT address (7), referenced (8), a copy shared
;; with another symbol at the same DSO address (9), the union of edge forms
;; as 1 << (16 + form), and the provider index + 1 from bit 24.
(define bit-dynsym : i64
  16)
(define bit-exported : i64
  32)
(define bit-copy : i64
  64)
(define bit-canonical-plt : i64
  128)
(define bit-referenced : i64
  256)
(define bit-copy-shared : i64
  512)
(define provider-shift : i64
  24)

(defstruct Plan
  (output Output)
  (rows (__tl_dyn-array i64))
  ;; Per graph edge; edges of unselected sections stay `form-none`.
  (forms (__tl_dyn-array u8))
  ;; Graph symbol indices: undefined entries in symbol order, then definitions.
  (dynsym (__tl_dyn-array i64))
  ;; Exported definitions with no graph symbol, after `dynsym`.
  (aliases alias_vec.Vec))

(defenum PlanResult
  (Ok Plan)
  (Err String))

(define (class-of [p : (& Plan)] [symbol : i64]) : i64
  (bit-and (array-ref p.rows symbol) 15))

(define (dynsym? [p : (& Plan)] [symbol : i64]) : bool
  (!= (bit-and (array-ref p.rows symbol) bit-dynsym) 0))

(define (exported? [p : (& Plan)] [symbol : i64]) : bool
  (!= (bit-and (array-ref p.rows symbol) bit-exported) 0))

(define (copied? [p : (& Plan)] [symbol : i64]) : bool
  (!= (bit-and (array-ref p.rows symbol) bit-copy) 0))

(define (canonical-plt? [p : (& Plan)] [symbol : i64]) : bool
  (!= (bit-and (array-ref p.rows symbol) bit-canonical-plt) 0))

(define (has-form? [p : (& Plan)] [symbol : i64] [form : i64]) : bool
  (!= (bit-and (shr (array-ref p.rows symbol) 16) (shl 1 form)) 0))

;; The provider row index, or -1.
(define (provider-of [p : (& Plan)] [symbol : i64]) : i64
  (row-provider (array-ref p.rows symbol)))

(define (edge-form [p : (& Plan)] [edge : i64]) : i64
  (cast (array-ref p.forms edge) : i64))

(define (class-name [class : i64]) : String
  (match class
    [0 "local"]
    [1 "preemptible"]
    [2 "protected"]
    [3 "hidden"]
    [4 "import"]
    [5 "weak-import"]
    [_ "weak-zero"]))

(define (form-name [form : i64]) : String
  (match form
    [0 "none"]
    [1 "direct"]
    [2 "got"]
    [3 "plt"]
    [4 "copy"]
    [5 "relative"]
    [6 "symbolic"]
    [7 "tls-le"]
    [8 "tls-ie"]
    [9 "tls-gd"]
    [10 "tls-ld"]
    [_ "tls-dtpoff"]))

;; A provider's st_type as a provider kind; GNU IFUNCs bind like functions.
(define (symbol-provider-kind [kind : (& elf.ElfSymbolType)]) : i64
  (match kind
    [(or (elf.FunctionSymbol) (elf.GnuIfunc)) provider-function]
    [(elf.ObjectSymbol) provider-object]
    [(elf.TlsSymbol) provider-tls]
    [_ provider-other]))

(import (vector.vector Provider core) as provider_vec)

;; Adapter from #8293's selection: the provider rows of `needed` row `row`,
;; whose shared object the caller read as `object`. Every reference the
;; selection bound to that row becomes a definition row; every default or
;; protected global of its .dynsym a row that makes an executable definition
;; of its name dynamic.
;; The version defining .dynsym row `symbol` of `object`: "" when it is
;; unversioned or the base version.
(define (definition-version
  [object : (& o (dso.DsoObject input))]
  [symbol : i64]) : String
  (let
    [check : dso.DsoCheck
      (dso.new-check
        (&
          (dso.DsoReadRequest
            (elf.clone-elf-identity (& object.identity))
            (dso.default-limits))))]
    [span : elf.ElfSpan (dso.version-name! object symbol (&mut check))]
    (if check.ok
      (input.span-name object.bytes (& span))
      "")))

;; The provider row of the DSO's .dynsym entry `symbol`; `version` is its
;; definition's version when the row may alias a copy, else "".
(define (provider-row
  [name : String]
  [row : i64]
  [defined : bool]
  [object : (& o (dso.DsoObject input))]
  [symbol : i64]
  [version : String]) : Provider
  (let
    [s : (& o elf.ElfSymbol) (& (array-ref object.symbols symbol))]
    (Provider
      name
      row
      defined
      (symbol-provider-kind (& s.symbol-type))
      (cast s.size : i64)
      (match s.binding
        [(elf.Weak) true]
        [_ false])
      (match s.visibility
        [(elf.Protected) true]
        [_ false])
      symbol
      s.raw-section
      (cast s.value : i64)
      version)))

;; Whether `q` shares the address of a bound object row in [start, end).
(define (at-bound-object?
  [rows : (& r provider_vec.Vec)]
  [start : i64]
  [end : i64]
  [q : (& Provider)]) : bool
  (for [k (iterator.range start end)]
    (let
      [p : (& r Provider) (& (array-ref rows.slots k))]
      (when (and (= p.kind provider-object) (same-address? p q)) (return true))))
  false)

;; Only a row at the address of a bound object definition can alias a copy
;; (`copy-aliases`), so only such a row looks up its definition's version.
(define (add-selected-providers!
  [out : (&mut provider_vec.Vec)]
  [selection : (& sel select.DsoSelection)]
  [row : i64]
  [object : (& o (dso.DsoObject input))]) : unit
  (let
    [bound-start : i64 out.len]
    (add-bound-providers! out selection row object)
    (let
      [bound-end : i64 out.len]
      (for [i (iterator.range 1 (array-length object.symbols))]
        (let
          [s : (& o elf.ElfSymbol) (& (array-ref object.symbols i))]
          (when
            (and
              (match s.binding
                [(or (elf.Global) (elf.Weak)) true]
                [_ false])
              (match s.visibility
                [(or (elf.DefaultVisibility) (elf.Protected)) true]
                [_ false]))
            (let
              [q : Provider
                (provider-row
                  (input.span-name object.bytes (& s.name))
                  row
                  false
                  object
                  i
                  "")]
              (when
                (at-bound-object? out bound-start bound-end (& q))
                (set! q.version (definition-version object i)))
              (provider_vec.push-ref! out q))))))))

(define (add-bound-providers!
  [out : (&mut provider_vec.Vec)]
  [selection : (& sel select.DsoSelection)]
  [row : i64]
  [object : (& o (dso.DsoObject input))]) : unit
  (for [i (iterator.range 0 selection.bindings.len)]
    (let
      [binding : (& sel select.Binding)
        (& (array-ref selection.bindings.slots i))]
      (match binding.target
        [(select.BoundDso needed symbol _version)
          (when
            (and
              (= needed row)
              (> symbol 0)
              (< symbol (array-length object.symbols)))
            (provider_vec.push-ref!
              out
              (provider-row
                (string.copy (& binding.reference))
                row
                true
                object
                symbol
                "")))]
        [_ unit]))))

;; A parsed VERSION map as exports: with `local: *` in any node its exact-name
;; global scope is the export records; without, every default global but the
;; exact-name local scope is exported, as GNU ld does.
(defenum ExportsResult
  (Ok Exports)
  (Err String))

(define (exports-from-version-map [parsed : (& p version_map.VersionMapResult)]) : ExportsResult
  (match parsed
    [(Err error) (Err (string.copy (& error.message)))]
    [(Ok nodes)
      (let
        [count : i64 0]
        [local-all : bool false]
        (for [i (iterator.range 0 nodes.len)]
          (when (array-ref nodes.slots i).local-all (set! local-all true)))
        (for [i (iterator.range 0 nodes.len)]
          (let
            [node : (& p version_map.VersionNode) (& (array-ref nodes.slots i))]
            (for [j (iterator.range 0 node.symbols.len)]
              (when
                (= (array-ref node.symbols.slots j).global local-all)
                (+= count 1)))))
        (let
          [out : (__tl_dyn-array String) (__tl_make-array String count)]
          [at : i64 0]
          (for [i (iterator.range 0 nodes.len)]
            (let
              [node : (& p version_map.VersionNode)
                (& (array-ref nodes.slots i))]
              (for [j (iterator.range 0 node.symbols.len)]
                (let
                  [s : (& p version_map.VersionSymbol)
                    (& (array-ref node.symbols.slots j))]
                  (when
                    (= s.global local-all)
                    (set! (array-ref out at) (string.copy (& s.name)))
                    (+= at 1))))))
          (Ok
            (if local-all
              (ExportNames out)
              (ExportExcept out)))))]))

(define (executable? [output : (& Output)]) : bool
  (match output
    [(Dso) false]
    [_ true]))

(define (position-independent? [output : (& Output)]) : bool
  (match output
    [(DynamicExec) false]
    [_ true]))

(define (selected-class? [class : i64]) : bool
  (or (and (> class 0) (<= class input.unwind-index)) (= class input.tdata)))

(define (writable-class? [class : i64]) : bool
  (or
    (= class input.data)
    (= class input.bss)
    (= class input.tbss)
    (= class input.tdata)))

(defstruct Builder
  (:lifetimes g)
  (g (& g graph.Graph))
  (policy (& g Policy))
  (providers (& g (Slice Provider)))
  ;; Defined provider per name, names a DSO defines or references, and names
  ;; a DSO references with a strong undefined symbol.
  (defined names.Map)
  (referenced names.Map)
  (strong-refs names.Map)
  (exports names.Map)
  ;; Unresolved globals: the first graph symbol of each name.
  (unresolved names.Map)
  (marked bool)
  (rows (__tl_dyn-array i64))
  (forms (__tl_dyn-array u8))
  ;; Per canonical symbol: the most constraining st_other visibility of the
  ;; definition and every reference to its name.
  (visibility (__tl_dyn-array u8))
  ;; Per edge, in an executable: `tls-relaxed-call` for the `__tls_get_addr`
  ;; call a relaxed TLS sequence overwrites.
  (tls-calls (__tl_dyn-array u8)))

;; The graph symbol whose row stands for `index`: its winner, or for an
;; unresolved global the first symbol of that name.
(define (canonical-in
  [g : (& graph.Graph)]
  [unresolved : (& names.Map)]
  [index : i64]) : i64
  (let
    [winner : i64 (graph.resolved g index)]
    (if (>= winner 0)
      winner
      (names.lookup-value-or
        (names.get-borrowed
          unresolved
          (& (array-ref g.symbols.slots index).name))
        index))))

(define (canonical [b : (& (Builder g))] [index : i64]) : i64
  (canonical-in b.g (& b.unresolved) index))

;; Unresolved globals: the first graph symbol of each name.
(define (unresolved-names [g : (& l graph.Graph)]) : names.Map
  (let
    [out : names.Map (names.with-capacity 64)]
    (for [i (iterator.range 0 g.symbols.len)]
      (let
        [s : (& l graph.LinkSymbol) (& (array-ref g.symbols.slots i))]
        (when
          (and
            s.global
            (< (graph.resolved g i) 0)
            (not (names.contains-borrowed? (& out) (& s.name))))
          (names.insert-ref! (&mut out) (string.copy (& s.name)) i))))
    out))

;; Per graph symbol, the symbol whose plan row stands for it, for consumers
;; that walk the graph's edges after planning.
(define (canonical-symbols [g : (& graph.Graph)]) : (__tl_dyn-array i64)
  (let
    [unresolved : names.Map (unresolved-names g)]
    [out : (__tl_dyn-array i64) (__tl_make-array i64 g.symbols.len)]
    (for [i (iterator.range 0 g.symbols.len)]
      (set! (array-ref out i) (canonical-in g (& unresolved) i)))
    out))

(define (lookup [map : (& names.Map)] [name : (& str)]) : i64
  (names.lookup-value-or (names.get-borrowed map name) -1))

(define (fail-at
  [b : (& (Builder g))]
  [symbol : i64]
  [section : i64]
  [reason : (& str)]) : String
  (cat.str-cat
    "dynamic binding: "
    (string.copy (& (array-ref b.g.symbols.slots symbol).name))
    " in section "
    (string.copy (& (array-ref b.g.sections.slots section).name))
    " (#"
    (string.int->string section)
    "): "
    (string.copy reason)))

(define (selected? [b : (& (Builder g))] [section : i64]) : bool
  (let
    [s : (& g graph.LinkSection) (& (array-ref b.g.sections.slots section))]
    [outcome : i64 (gc.outcome (& b.g.gc) s.node)]
    (and
      (selected-class? s.class)
      (if b.marked
        (graph.section-live? b.g s)
        (and (!= outcome gc.discarded) (!= outcome gc.folded))))))

;; STV_DEFAULT 0, STV_PROTECTED 3, STV_HIDDEN 2, STV_INTERNAL 1 by constraint.
(define (visibility-rank [visibility : i64]) : i64
  (match visibility
    [0 0]
    [3 1]
    [2 2]
    [_ 3]))

;; A linker boundary symbol such as `__init_array_start`: defined by this
;; link, never exported.
(define (boundary-symbol? [s : (& graph.LinkSymbol)]) : bool
  (> (layout.boundary-class s.section) 0))

(define (defined-symbol? [s : (& graph.LinkSymbol)]) : bool
  (or (>= s.section 0) (= s.section graph.absolute) (boundary-symbol? s)))

(define (symbol-kind [s : (& graph.LinkSymbol)]) : i64
  (match (bit-and s.info 15)
    [1 provider-object]
    [2 provider-function]
    [6 provider-tls]
    [_ provider-other]))

;; The binding row of a canonical symbol before any edge is seen.
(define (bind-symbol [b : (&mut (Builder g))] [index : i64]) : graph.Status
  (let
    [s : (& g graph.LinkSymbol) (& (array-ref b.g.symbols.slots index))]
    [output : (& g Output) (& b.policy.output)]
    [visibility : i64 (cast (array-ref b.visibility index) : i64)]
    [listed : bool (>= (lookup (& b.exports) (& s.name)) 0)]
    [named : bool
      (and
        listed
        (match (& b.policy.exports)
          [(ExportNames _) true]
          [_ false]))]
    [dso-ref : bool (>= (lookup (& b.referenced) (& s.name)) 0)]
    [row : i64 local-final]
    (cond
      [(or (not s.global) (boundary-symbol? s)) unit]
      [(defined-symbol? s)
        (cond
          [(or (= visibility 1) (= visibility 2))
            (when
              named
              (return
                (Err
                  (cat.str-cat
                    "dynamic binding: "
                    (string.copy (& s.name))
                    ": a hidden or internal definition cannot be exported"))))
            (when
              (>= (lookup (& b.strong-refs) (& s.name)) 0)
              (return
                (Err
                  (cat.str-cat
                    "dynamic binding: "
                    (string.copy (& s.name))
                    ": hidden or internal symbol is referenced by DSO"))))
            (set! row hidden)]
          [else
            (let
              [exported : bool
                (match (& b.policy.exports)
                  [(ExportAll) true]
                  [(ExportNames _) listed]
                  [(ExportExcept _) (not listed)]
                  [(ExportReferenced) false])]
              [dynamic-export : bool
                (or exported (and (executable? output) dso-ref))]
              (set!
                row
                (cond
                  [(not dynamic-export) local-final]
                  [(executable? output) local-final]
                  [(= visibility 3) protected]
                  [b.policy.symbolic local-final]
                  [else preemptible]))
              (when
                dynamic-export
                (set! row (bit-or row (bit-or bit-dynsym bit-exported)))))])]
      [else
        (let
          [provider : i64 (lookup (& b.defined) (& s.name))]
          [weak : bool (= (graph.global b.g (& s.name)) graph.weak-undefined)]
          (when
            named
            (return
              (Err
                (cat.str-cat
                  "dynamic binding: "
                  (string.copy (& s.name))
                  ": export record names a symbol no input defines"))))
          ;; A non-default visibility reference binds within this output: a
          ;; weak one to zero, a strong one only to a definition here.
          (when
            (!= visibility 0)
            (unless
              weak
              (return
                (Err
                  (cat.str-cat
                    "dynamic binding: "
                    (string.copy (& s.name))
                    ": a reference with non-default visibility needs a definition in this output"))))
            (set! (array-ref b.rows index) weak-zero)
            (return (Ok)))
          (set!
            row
            (cond
              [(not weak) import]
              [(>= provider 0) weak-import]
              [(match output
                  [(DynamicExec) true]
                  [_ false])
                weak-zero]
              [else weak-import]))
          (set! row (bit-or row (shl (+ provider 1) provider-shift)))
          (when (!= row weak-zero) (set! row (bit-or row bit-dynsym))))])
    (set! (array-ref b.rows index) row)
    (Ok)))

(define (row-class [row : i64]) : i64
  (bit-and row 15))

;; Bound at run time through .dynsym rather than to this output.
(define (dynamic-class? [row : i64]) : bool
  (and
    (= (bit-and row bit-copy) 0)
    (let
      [class : i64 (row-class row)]
      (or (= class preemptible) (= class import) (= class weak-import)))))

(define (row-provider [row : i64]) : i64
  (- (shr row provider-shift) 1))

;; A PC-relative or 32-bit absolute address of a dynamically bound symbol in
;; an executable: a canonical PLT entry for a function, a copy relocation for
;; DSO data. Everything else cannot be expressed.
(define (address-of-dynamic!
  [b : (&mut (Builder g))]
  [symbol : i64]
  [section : i64]
  [target : i64]) : graph.Status
  (let
    [row : i64 (array-ref b.rows target)]
    [provider : i64 (row-provider row)]
    (unless
      (executable? (& b.policy.output))
      (return
        (Err
          (fail-at
            b
            symbol
            section
            "PC-relative or 32-bit address of a preemptible symbol in a shared object; recompile with -fPIC"))))
    (when
      (< provider 0)
      (return
        (Err
          (fail-at
            b
            symbol
            section
            "address of an unresolved weak symbol needs a GOT access in a position-independent executable"))))
    (let
      [p : (& g Provider) (& (array-ref b.providers provider))]
      (cond
        [(= p.kind provider-function)
          (set! (array-ref b.rows target) (bit-or row bit-canonical-plt))
          (Ok)]
        [(= p.kind provider-tls)
          (Err (fail-at b symbol section "dynamic TLS access is not planned"))]
        [p.protected
          (Err
            (fail-at
              b
              symbol
              section
              "copy relocation against a protected DSO symbol"))]
        [(not b.policy.copy-relocs)
          (Err
            (fail-at
              b
              symbol
              section
              "copy relocations are forbidden by the profile and the input allows only a PC-relative access"))]
        [(or (!= p.kind provider-object) (<= p.size 0))
          (Err
            (fail-at
              b
              symbol
              section
              "copy relocation needs a DSO data object of known size"))]
        [else
          (set!
            (array-ref b.rows target)
            (bit-or row (bit-or bit-copy (bit-or bit-dynsym bit-exported))))
          (Ok)]))))

(define (pc-relative? [kind : (& elf.ElfRelocationKind)]) : bool
  (match kind
    [(or (elf.Pc32) (elf.Pc64) (elf.Pc16) (elf.Pc8)) true]
    [_ false]))

(define (narrow-absolute? [kind : (& elf.ElfRelocationKind)]) : bool
  (match kind
    [(or (elf.Abs32) (elf.Abs32Signed) (elf.Abs16) (elf.Abs8)) true]
    [_ false]))

;; Pass A: copy relocations, canonical PLT entries and references.
(define (scan-edge!
  [b : (&mut (Builder g))]
  [section : i64]
  [edge : (& graph.LinkEdge)]) : graph.Status
  (let
    [target : i64 (canonical b edge.symbol)]
    [row : i64 (array-ref b.rows target)]
    [kind : elf.ElfRelocationKind (elf.relocation-kind edge.kind)]
    (set! (array-ref b.rows target) (bit-or row bit-referenced))
    (when
      (and
        (= (row-class row) import)
        (< (row-provider row) 0)
        (executable? (& b.policy.output)))
      (return
        (Err
          (fail-at
            b
            edge.symbol
            section
            "undefined symbol with no DSO provider"))))
    ;; Pass B decides every access to an absolute symbol.
    (when
      (and
        (dynamic-class? row)
        (!= (array-ref b.g.symbols.slots target).section graph.absolute)
        (or
          (pc-relative? (& kind))
          (and
            (narrow-absolute? (& kind))
            (not (position-independent? (& b.policy.output))))))
      (try (address-of-dynamic! b edge.symbol section target)))
    (Ok)))

(define (got-kind? [kind : (& elf.ElfRelocationKind)]) : bool
  (match kind
    [(or (elf.GotPcRel) (elf.GotPcRelX) (elf.RexGotPcRelX) (elf.Code4GotPcRelX)
         (elf.Code5GotPcRelX) (elf.Code6GotPcRelX))
      true]
    [_ false]))

(define (relaxable? [kind : (& elf.ElfRelocationKind)]) : bool
  (match kind
    [(elf.GotPcRel) false]
    [_ true]))

(define (tls-kind? [kind : (& elf.ElfRelocationKind)]) : bool
  (match kind
    [(or (elf.DtpMod64) (elf.DtpOff64) (elf.TpOff64) (elf.TlsGd) (elf.TlsLd)
         (elf.DtpOff32) (elf.GotTpOff) (elf.TpOff32) (elf.GotPc32TlsDesc)
         (elf.TlsDescCall) (elf.TlsDesc) (elf.Code4GotTpOff)
         (elf.Code4GotPc32TlsDesc) (elf.Code5GotTpOff) (elf.Code5GotPc32TlsDesc)
         (elf.Code6GotTpOff) (elf.Code6GotPc32TlsDesc))
      true]
    [_ false]))

(defenum FormResult
  (Ok i64)
  (Err String))

;; A thread-local target: an STT_TLS symbol, or a section symbol of a TLS
;; template section.
(define (tls-symbol? [g : (& graph.Graph)] [s : (& graph.LinkSymbol)]) : bool
  (or
    s.tls
    (and
      (>= s.section 0)
      (let
        [class : i64 (array-ref g.sections.slots s.section).class]
        (or (= class input.tbss) (= class input.tdata))))))

;; `tls-calls` marks.
(define tls-relaxed-call : u8
  (cast 1 : u8))

;; The canonical symbol `__tls_get_addr` names, or -1.
(define (tls-get-addr [b : (& (Builder g))]) : i64
  (let
    [global : i64 (graph.global b.g "__tls_get_addr")]
    (if (>= global 0)
      (canonical b global)
      (lookup (& b.unresolved) "__tls_get_addr"))))

;; An executable relaxes every general- and local-dynamic sequence, which
;; overwrites its `__tls_get_addr` call: in the same section, 8 bytes after a
;; TLSGD field (`call` or `call *GOT`), or 5 (`call`) or 6 (`call *GOT`) after
;; a TLSLD field. Each such call is marked; a sequence without one, or whose
;; call names another symbol, is refused rather than relaxed. The image checks
;; the instruction bytes before it rewrites them.
(define (pair-tls-calls! [b : (&mut (Builder g))]) : graph.Status
  (let
    [get : i64 (tls-get-addr b)]
    (for [i (iterator.range 0 b.g.sections.len)]
      (when
        (selected? b i)
        (let
          [count : i64 0]
          [first : i64 (array-ref b.g.sections.slots i).first-edge]
          [e : i64 first]
          (while (>= e 0)
            (let
              [edge : (& g graph.LinkEdge) (& (array-ref b.g.edges.slots e))]
              (when (or (= edge.kind 19) (= edge.kind 20)) (+= count 1))
              (set! e edge.next)))
          (when
            (> count 0)
            (let
              [sequences : (__tl_dyn-array i64) (__tl_make-array i64 count)]
              [paired : (__tl_dyn-array bool) (__tl_make-array bool count)]
              [at : i64 0]
              (set! e first)
              (while (>= e 0)
                (let
                  [edge : (& g graph.LinkEdge)
                    (& (array-ref b.g.edges.slots e))]
                  (when
                    (or (= edge.kind 19) (= edge.kind 20))
                    (set! (array-ref sequences at) e)
                    (+= at 1))
                  (set! e edge.next)))
              (set! e first)
              (while (>= e 0)
                (let
                  [edge : (& g graph.LinkEdge)
                    (& (array-ref b.g.edges.slots e))]
                  (when
                    (and
                      (>= get 0)
                      (or
                        (= edge.kind 4)
                        (= edge.kind 9)
                        (= edge.kind 41)
                        (= edge.kind 42))
                      (= (canonical b edge.symbol) get))
                    (for [k (iterator.range 0 count)]
                      (let
                        [tls : (& g graph.LinkEdge)
                          (&
                            (array-ref b.g.edges.slots (array-ref sequences k)))]
                        [gap : i64 (- edge.offset tls.offset)]
                        (when
                          (or
                            (and (= tls.kind 19) (= gap 8))
                            (and (= tls.kind 20) (or (= gap 5) (= gap 6))))
                          (set! (array-ref b.tls-calls e) tls-relaxed-call)
                          (set! (array-ref paired k) true)))))
                  (set! e edge.next)))
              (for [k (iterator.range 0 count)]
                (unless
                  (array-ref paired k)
                  (return
                    (Err
                      (fail-at
                        b
                        (array-ref b.g.edges.slots (array-ref sequences k)).symbol
                        i
                        "TLS sequence without its __tls_get_addr call cannot be relaxed"))))))))))
    (Ok)))

;; The TLS model of one access. An executable relaxes toward local-exec; a
;; shared object keeps the dynamic models and needs PIC code.
(define (tls-form-of
  [b : (& (Builder g))]
  [section : i64]
  [edge : (& graph.LinkEdge)]
  [row : i64]
  [s : (& g graph.LinkSymbol)]) : FormResult
  (let
    [executable : bool (executable? (& b.policy.output))]
    [local : bool (and (not (dynamic-class? row)) (defined-symbol? s))]
    [kind : i64 edge.kind]
    (when
      (and (not local) (not (dynamic-class? row)))
      (return
        (Err
          (fail-at
            b
            edge.symbol
            section
            "TLS access to an undefined weak or unresolved symbol"))))
    (cond
      ;; TPOFF32, TPOFF64: local-exec.
      [(or (= kind 23) (= kind 18))
        (if (and executable local)
          (Ok form-tls-le)
          (Err
            (fail-at
              b
              edge.symbol
              section
              (if executable
                "local-exec TLS access to a symbol defined in a shared object"
                "local-exec TLS access in a shared object; recompile with -fPIC"))))]
      ;; GOTTPOFF: initial-exec.
      [(= kind 22)
        (Ok
          (if (and executable local)
            form-tls-le
            form-tls-ie))]
      ;; TLSGD: general-dynamic.
      [(= kind 19)
        (Ok
          (cond
            [(and executable local) form-tls-le]
            [executable form-tls-ie]
            [else form-tls-gd]))]
      ;; TLSLD, DTPOFF32, DTPOFF64: local-dynamic, own module only.
      [(or (= kind 20) (= kind 21) (= kind 17))
        (cond
          [(not local)
            (Err
              (fail-at
                b
                edge.symbol
                section
                "local-dynamic TLS access to a preemptible or imported symbol"))]
          [(and executable (!= kind 17)) (Ok form-tls-le)]
          [(= kind 20) (Ok form-tls-ld)]
          [else (Ok form-tls-dtpoff)])]
      [(or (= kind 34) (= kind 35) (= kind 36))
        (Err
          (fail-at
            b
            edge.symbol
            section
            "TLS descriptors (-mtls-dialect=gnu2) are not supported"))]
      [else
        (Err
          (fail-at
            b
            edge.symbol
            section
            "TLS relocation kind not planned for dynamic output"))])))

;; Pass B: the access form of one edge, with copy and canonical PLT decided.
(define (edge-form-of
  [b : (& (Builder g))]
  [section : i64]
  [edge : (& graph.LinkEdge)]) : FormResult
  (let
    [target : i64 (canonical b edge.symbol)]
    [row : i64 (array-ref b.rows target)]
    [s : (& g graph.LinkSymbol) (& (array-ref b.g.symbols.slots target))]
    [kind : elf.ElfRelocationKind (elf.relocation-kind edge.kind)]
    [output : (& g Output) (& b.policy.output)]
    [dynamic : bool (dynamic-class? row)]
    [copied : bool (!= (bit-and row bit-copy) 0)]
    [local : i64
      (if copied
        form-copy
        form-direct)]
    [defined : bool (or copied (defined-symbol? s))]
    (cond
      [(match kind
          [(elf.NoneRelocation) true]
          [_ false])
        (Ok form-none)]
      ;; An absolute symbol's value needs no relocation; a PC-relative
      ;; access to it in position-independent output cannot be expressed,
      ;; and its GOT slot holds the value, so no GOTPCRELX relaxes to `lea`.
      [(and
          (= s.section graph.absolute)
          (or
            (match kind
              [(elf.Abs64) true]
              [_ false])
            (narrow-absolute? (& kind))))
        (Ok form-direct)]
      [(and (= s.section graph.absolute) (got-kind? (& kind))) (Ok form-got)]
      [(and
          (= s.section graph.absolute)
          (position-independent? output)
          (or
            (pc-relative? (& kind))
            (match kind
              [(elf.Plt32) true]
              [_ false])))
        (Err
          (fail-at
            b
            edge.symbol
            section
            "PC-relative relocation against an absolute symbol is disallowed in position-independent output"))]
      [(!= (tls-kind? (& kind)) (tls-symbol? b.g s))
        (Err (fail-at b edge.symbol section "TLS relocation type mismatch"))]
      [(tls-kind? (& kind)) (tls-form-of b section edge row s)]
      [(match kind
          [(elf.Plt32) true]
          [_ false])
        (Ok
          (if dynamic
            form-plt
            local))]
      [(got-kind? (& kind))
        (Ok
          (if (and (not dynamic) defined (relaxable? (& kind)))
            local
            form-got))]
      [(or (pc-relative? (& kind)) (narrow-absolute? (& kind)))
        (cond
          [(and (narrow-absolute? (& kind)) (position-independent? output))
            (Err
              (fail-at
                b
                edge.symbol
                section
                "32-bit absolute relocation in position-independent output; recompile with -fPIC"))]
          [(and (= (row-class row) weak-zero) (position-independent? output))
            (Err
              (fail-at
                b
                edge.symbol
                section
                "PC-relative address of an undefined weak symbol in position-independent output"))]
          [(not dynamic) (Ok local)]
          [(!= (bit-and row bit-canonical-plt) 0) (Ok form-plt)]
          [else
            (Err (fail-at b edge.symbol section "dynamic address not planned"))])]
      [(match kind
          [(elf.Abs64) true]
          [_ false])
        (let
          [writable : bool
            (writable-class? (array-ref b.g.sections.slots section).class)]
          [form : i64
            (cond
              [(and copied (position-independent? output)) form-symbolic]
              [dynamic form-symbolic]
              ;; An undefined weak symbol resolved to zero stays zero.
              [(= (row-class row) weak-zero) form-direct]
              [(position-independent? output) form-relative]
              [else local])]
          (if (or writable (= form local))
            (Ok form)
            (Err
              (fail-at
                b
                edge.symbol
                section
                "absolute address in a read-only section would need a text relocation"))))]
      [(match kind
          [(elf.GotPc32) true]
          [_ false])
        (Ok form-direct)]
      ;; S + A - GOT holds only for an address fixed relative to the image.
      [(match kind
          [(elf.GotOff64) true]
          [_ false])
        (if (and (not dynamic) defined (!= s.section graph.absolute))
          (Ok local)
          (Err
            (fail-at
              b
              edge.symbol
              section
              "GOT-relative offset of a symbol not bound within the output")))]
      [else
        (Err
          (fail-at
            b
            edge.symbol
            section
            "relocation kind not planned for dynamic output"))])))

;; An ET_EXEC binds an unprovided weak reference to zero, except one an
;; input reaches through the GOT (crti's `__gmon_start__`, crtbegin's
;; `_ITM_*` registration): GNU ld and ld.lld keep that symbol in .dynsym
;; with a GLOB_DAT slot, so a DSO loaded later may still provide it.
(define (keep-got-weak-dynamic! [b : (&mut (Builder g))]) : unit
  (for [i (iterator.range 0 b.g.sections.len)]
    (when
      (selected? b i)
      (let
        [edge : i64 (array-ref b.g.sections.slots i).first-edge]
        (while (>= edge 0)
          (let
            [e : (& g graph.LinkEdge) (& (array-ref b.g.edges.slots edge))]
            [target : i64 (canonical b e.symbol)]
            (when
              (and
                (= (array-ref b.rows target) weak-zero)
                (= (array-ref b.visibility target) (cast 0 : u8))
                (got-kind? (& (elf.relocation-kind e.kind))))
              (set! (array-ref b.rows target) (bit-or weak-import bit-dynsym)))
            (set! edge e.next)))))))

(define (walk-edges! [b : (&mut (Builder g))] [assign : bool]) : graph.Status
  (for [i (iterator.range 0 b.g.sections.len)]
    (when
      (selected? b i)
      (let
        [edge : i64 (array-ref b.g.sections.slots i).first-edge]
        (while (>= edge 0)
          (let
            [e : (& g graph.LinkEdge) (& (array-ref b.g.edges.slots edge))]
            (cond
              ;; A relaxed sequence overwrites its `__tls_get_addr` call.
              [(= (array-ref b.tls-calls edge) tls-relaxed-call)
                (set! (array-ref b.forms edge) (cast form-none : u8))]
              [assign
                (match (edge-form-of b i e)
                  [(Ok form)
                    (let
                      [target : i64 (canonical b e.symbol)]
                      (set! (array-ref b.forms edge) (cast form : u8))
                      (set!
                        (array-ref b.rows target)
                        (bit-or (array-ref b.rows target) (shl 1 (+ 16 form)))))]
                  [(Err why)
                    (return
                      (Err
                        (cat.str-cat
                          why
                          " (offset "
                          (string.int->string e.offset)
                          ")")))])]
              [else (try (scan-edge! b i e))])
            (set! edge e.next))))))
  (Ok))

(define (definition-selected? [b : (& (Builder g))] [s : (& graph.LinkSymbol)]) : bool
  (or
    (= s.section graph.absolute)
    (and (>= s.section 0) (selected? b s.section))))

;; Total over the graph's symbols and the selected sections' edges. `marked`
;; says whether section GC has run; before it every undiscarded section counts.
;; The caller resolves the graph's winners first.
(define (plan
  [g : (& l graph.Graph)]
  [policy : (& l Policy)]
  [providers : (& l (Slice Provider))]
  [marked : bool]) : PlanResult
  (unless
    g.winners-current
    (return (Err "dynamic binding: symbol winners are not resolved")))
  (let
    [n : i64 g.symbols.len]
    [b : (Builder l)
      (Builder
        g
        policy
        providers
        (names.with-capacity 64)
        (names.with-capacity 64)
        (names.with-capacity 64)
        (names.with-capacity 64)
        (unresolved-names g)
        marked
        (__tl_make-array i64 n)
        (__tl_make-array u8 g.edges.len)
        (__tl_make-array u8 n)
        (__tl_make-array u8 g.edges.len))]
    (for [i (iterator.range 0 (array-length providers))]
      (let
        [p : (& l Provider) (& (array-ref providers i))]
        (if p.defined
          (unless
            (names.contains-borrowed? (& b.defined) (& p.name))
            (names.insert-ref! (&mut b.defined) (string.copy (& p.name)) i))
          (begin
            (names.insert-ref! (&mut b.referenced) (string.copy (& p.name)) i)
            (when
              (and (= p.section 0) (not p.weak))
              (names.insert-ref!
                (&mut b.strong-refs)
                (string.copy (& p.name))
                i))))))
    (match (& policy.exports)
      [(or (ExportNames list) (ExportExcept list))
        (for [i (iterator.range 0 (array-length list))]
          (names.insert-ref!
            (&mut b.exports)
            (string.copy (& (array-ref list i)))
            i))]
      [_ unit])
    (match (& policy.exports)
      [(ExportNames _)
        (for [i (iterator.range 0 (array-length policy.runtime-exports))]
          (names.insert-ref!
            (&mut b.exports)
            (string.copy (& (array-ref policy.runtime-exports i)))
            i))]
      [_ unit])
    ;; gABI: internal over hidden over protected over default.
    (for [i (iterator.range 0 n)]
      (let
        [c : i64 (canonical (& b) i)]
        [v : i64 (bit-and (array-ref g.symbols.slots i).other 3)]
        (when
          (>
            (visibility-rank v)
            (visibility-rank (cast (array-ref b.visibility c) : i64)))
          (set! (array-ref b.visibility c) (cast v : u8)))))
    (for [i (iterator.range 0 n)]
      (when
        (= (canonical (& b) i) i)
        (match (bind-symbol (&mut b) i)
          [(Ok) unit]
          [(Err why) (return (Err why))])))
    (unless
      (position-independent? (& policy.output))
      (keep-got-weak-dynamic! (&mut b)))
    (when
      (executable? (& policy.output))
      (match (pair-tls-calls! (&mut b))
        [(Ok) unit]
        [(Err why) (return (Err why))]))
    (match (walk-edges! (&mut b) false)
      [(Ok) unit]
      [(Err why) (return (Err why))])
    (share-copies! (&mut b))
    (match (walk-edges! (&mut b) true)
      [(Ok) unit]
      [(Err why) (return (Err why))])
    ;; Imports reach .dynsym only when a selected edge references them, and
    ;; definitions only from selected sections; the row bits follow.
    (let
      [count : i64 0]
      (for [i (iterator.range 0 n)]
        (let
          [row : i64 (array-ref b.rows i)]
          [s : (& l graph.LinkSymbol) (& (array-ref g.symbols.slots i))]
          [copied : bool (!= (bit-and row bit-copy) 0)]
          (when
            (and (= (canonical (& b) i) i) (!= (bit-and row bit-dynsym) 0))
            (if (if (or (defined-symbol? s) copied)
              (or copied (definition-selected? (& b) s))
              (!= (bit-and row bit-referenced) 0))
              (+= count 1)
              (set!
                (array-ref b.rows i)
                (bit-and row (bit-not (bit-or bit-dynsym bit-exported))))))))
      (let
        [dynsym : (__tl_dyn-array i64) (__tl_make-array i64 count)]
        [at : i64 0]
        (for [pass (iterator.range 0 2)]
          (for [i (iterator.range 0 n)]
            (let
              [row : i64 (array-ref b.rows i)]
              [s : (& l graph.LinkSymbol) (& (array-ref g.symbols.slots i))]
              ;; A canonical PLT entry defines its import's address, so it
              ;; is hashed with the definitions for the loader to find.
              [definition : bool
                (or
                  (defined-symbol? s)
                  (!= (bit-and row bit-copy) 0)
                  (!= (bit-and row bit-canonical-plt) 0))]
              (when
                (and
                  (= (canonical (& b) i) i)
                  (!= (bit-and row bit-dynsym) 0)
                  (= definition (= pass 1)))
                (set! (array-ref dynsym at) i)
                (+= at 1)))))
        ;; Every other symbol shares its canonical row.
        (for [i (iterator.range 0 n)]
          (let
            [c : i64 (canonical (& b) i)]
            (when (!= c i) (set! (array-ref b.rows i) (array-ref b.rows c)))))
        (let
          [aliases : alias_vec.Vec (copy-aliases (& b))]
          [result : Plan
            (Plan
              (match (& policy.output)
                [(Pie) (Pie)]
                [(DynamicExec) (DynamicExec)]
                [(Dso) (Dso)])
              b.rows
              b.forms
              dynsym
              aliases)]
          (match (& policy.exports)
            [(ExportNames list)
              (match (check-exports
                (& result)
                g
                list
                (& policy.runtime-exports))
                [(Ok) (Ok result)]
                [(Err why) (Err why)])]
            [_ (Ok result)]))))))

;; Whether DSO rows `p` and `q` define the same address.
(define (same-address? [p : (& Provider)] [q : (& Provider)]) : bool
  (and
    (= q.dso p.dso)
    (> q.section 0)
    (= q.section p.section)
    (= q.value p.value)))

;; One copy per DSO address: every other copied or dynamically bound symbol
;; whose provider defines the address of an earlier copy shares that copy.
(define (share-copies! [b : (&mut (Builder g))]) : unit
  (for [i (iterator.range 0 (array-length b.rows))]
    (let
      [row : i64 (array-ref b.rows i)]
      (when
        (and
          (= (canonical b i) i)
          (!= (bit-and row bit-copy) 0)
          (= (bit-and row bit-copy-shared) 0))
        (let
          [p : (& g Provider) (& (array-ref b.providers (row-provider row)))]
          (for [j (iterator.range 0 (array-length b.rows))]
            (let
              [other : i64 (array-ref b.rows j)]
              [k : i64 (row-provider other)]
              (when
                (and
                  (!= j i)
                  (= (canonical b j) j)
                  (>= k 0)
                  (or (!= (bit-and other bit-copy) 0) (dynamic-class? other))
                  (same-address? p (& (array-ref b.providers k))))
                (set!
                  (array-ref b.rows j)
                  (bit-or
                    other
                    (bit-or
                      (bit-or bit-copy bit-copy-shared)
                      (bit-or bit-dynsym bit-exported))))))))))))

;; The graph symbol sharing the copy under DSO .dynsym entry `q`, -1 when
;; the executable does not name it, or -2 when the executable defines or
;; binds that name otherwise.
(define (alias-symbol [b : (& (Builder g))] [q : (& Provider)]) : i64
  (for [j (iterator.range 0 (array-length b.rows))]
    (let
      [row : i64 (array-ref b.rows j)]
      (when
        (and
          (= (canonical b j) j)
          (!= (bit-and row bit-copy-shared) 0)
          (let
            [r : (& g Provider) (& (array-ref b.providers (row-provider row)))]
            (and (= r.dso q.dso) (= r.symbol q.symbol))))
        (return j))))
  (if (= (graph.global b.g (& q.name)) graph.absent)
    -1
    -2))

;; The exported aliases of every copy, in symbol then provider order.
(define (copy-aliases [b : (& (Builder g))]) : alias_vec.Vec
  (let
    [out : alias_vec.Vec (alias_vec.new)]
    (for [i (iterator.range 0 (array-length b.rows))]
      (let
        [row : i64 (array-ref b.rows i)]
        (when
          (and
            (= (canonical b i) i)
            (!= (bit-and row bit-copy) 0)
            (= (bit-and row bit-copy-shared) 0))
          (let
            [p : (& g Provider) (& (array-ref b.providers (row-provider row)))]
            [relocate : bool p.weak]
            (for [j (iterator.range 0 (array-length b.providers))]
              (let
                [q : (& g Provider) (& (array-ref b.providers j))]
                (when
                  (and
                    (not q.defined)
                    (!= q.symbol p.symbol)
                    (same-address? p q))
                  (let
                    [alias : i64 (alias-symbol b q)]
                    (when
                      (>= alias -1)
                      (alias_vec.push-ref!
                        (&mut out)
                        (CopyAlias j i alias (and relocate (not q.weak))))
                      (when (not q.weak) (set! relocate false)))))))))))
    out))

;; Whether the R_X86_64_COPY of copied `symbol` names the symbol itself
;; rather than one of its aliases; a shared copy is named only through its
;; alias record.
(define (copy-names-symbol? [p : (& l Plan)] [symbol : i64]) : bool
  (when
    (!= (bit-and (array-ref p.rows symbol) bit-copy-shared) 0)
    (return false))
  (for [i (iterator.range 0 p.aliases.len)]
    (let
      [a : (& l CopyAlias) (& (array-ref p.aliases.slots i))]
      (when (and (= a.symbol symbol) a.relocated) (return false))))
  true)

;; The runtime symbols a TypeLisp cdylib exports beyond its C export records
;; (#11106), by the profile's runtime family. The list is empty for every
;; family: the TypeLisp runtime is linked into the DSO with hidden
;; visibility, ld.so and the host call nothing in it by name (no init hook,
;; no personality routine, no TLS descriptor resolver), and a C runtime
;; exports its own symbols from its own DSO, never from the cdylib.
(define (cdylib-runtime-exports [runtime : (& native.RuntimeFamily)]) : (__tl_dyn-array
    String)
  (match runtime
    [(or (native.CompilerFreestanding) (native.GlibcRuntime)
         (native.MuslRuntime) (native.MsvcRuntime) (native.UcrtRuntime))
      (__tl_make-array String 0)]))

;; A DSO's exported definitions are exactly its export records plus the
;; profile's runtime exports (`cdylib-runtime-exports`): an injected export
;; and a missing one each fail, and a runtime export may not repeat a record.
;; Copy relocations are definitions only in an executable.
(define (check-exports
  [p : (& Plan)]
  [g : (& l graph.Graph)]
  [records : (& (__tl_dyn-array String))]
  [runtime : (& (__tl_dyn-array String))]) : graph.Status
  (let
    [count : i64 (+ (array-length records) (array-length runtime))]
    [wanted : names.Map (names.with-capacity 64)]
    [all : (__tl_dyn-array String) (__tl_make-array String count)]
    [seen : (__tl_dyn-array bool) (__tl_make-array bool count)]
    (for [i (iterator.range 0 (array-length records))]
      (set! (array-ref all i) (string.copy (& (array-ref records i)))))
    (for [i (iterator.range 0 (array-length runtime))]
      (set!
        (array-ref all (+ (array-length records) i))
        (string.copy (& (array-ref runtime i)))))
    (for [i (iterator.range 0 count)]
      (when
        (>= (lookup (& wanted) (& (array-ref all i))) 0)
        (return
          (Err
            (cat.str-cat
              "dynamic binding: "
              (string.copy (& (array-ref all i)))
              ": export named twice by the records and runtime exports"))))
      (names.insert-ref! (&mut wanted) (string.copy (& (array-ref all i))) i))
    (for [i (iterator.range 0 (array-length p.dynsym))]
      (let
        [symbol : i64 (array-ref p.dynsym i)]
        [s : (& l graph.LinkSymbol) (& (array-ref g.symbols.slots symbol))]
        (when
          (and (exported? p symbol) (not (copied? p symbol)))
          (let
            [at : i64 (lookup (& wanted) (& s.name))]
            (when
              (< at 0)
              (return
                (Err
                  (cat.str-cat
                    "dynamic binding: "
                    (string.copy (& s.name))
                    ": exported but absent from the export records and runtime exports"))))
            (set! (array-ref seen at) true)))))
    (for [i (iterator.range 0 count)]
      (unless
        (array-ref seen i)
        (return
          (Err
            (cat.str-cat
              "dynamic binding: "
              (string.copy (& (array-ref all i)))
              (if (< i (array-length records))
                ": export record has no exported definition"
                ": runtime export has no exported definition"))))))
    (Ok)))