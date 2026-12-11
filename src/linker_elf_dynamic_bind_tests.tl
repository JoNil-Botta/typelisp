;; The dynamic binding plan (#8292): a table over output kind x visibility x
;; definition site x access form, and the typed refusals. The table's
;; expectations come from a separate model of GNU ld's x86-64 rules; the GNU
;; oracle (scripts/verify-elf-dynamic-plan.sh) checks real links.
(import linker_elf_dynamic_bind as bind)
(import linker_static_graph as graph)
(import linker_elf_static_input as input)
(import linker_version_map as version_map)
(import linker_gc_core as gc)
(import linker_elf_dso_select as select)
(import linker_elf_dso_reader as dso)
(import linker_elf_object_reader as elf)
(import native_link_manifest_types as native)
(import stdlib.vector)
(import (vector.vector bind.Provider core) as provider_vec)
(import (vector.vector bind.CopyAlias core) as alias_vec)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)
(import stdlib.str_cat_runtime as cat)

(define r-64 : i64
  1)
(define r-pc32 : i64
  2)
(define r-plt32 : i64
  4)
(define r-gotpcrel : i64
  9)
(define r-32 : i64
  10)
(define r-tpoff32 : i64
  23)
(define r-rex-gotpcrelx : i64
  42)

(define (section! [g : (&mut graph.Graph)] [name : (& str)] [class : i64]) : i64
  (let
    [index : i64 g.sections.len]
    (graph.add-section!
      g
      (graph.LinkSection
        (string.copy name)
        class
        8
        64
        (__tl_make-array u8 64)
        -1
        -1
        0))
    index))

;; A global symbol; `kind` is its st_type (1 object, 2 function).
(define (symbol!
  [g : (&mut graph.Graph)]
  [name : (& str)]
  [section : i64]
  [weak : bool]
  [kind : i64]
  [other : i64]) : i64
  (let
    [index : i64 g.symbols.len]
    [binding : i64
      (if weak
        2
        1)]
    (match (graph.add-symbol!
      g
      (graph.LinkSymbol
        (string.copy name)
        section
        0
        true
        weak
        false
        false
        (bit-or (shl binding 4) kind)
        other
        8))
      [(Ok) unit]
      [(Err why) (test.assert-owned-string-eq why "" "add symbol")])
    index))

(define (ref!
  [g : (&mut graph.Graph)]
  [section : i64]
  [symbol : i64]
  [kind : i64]) : unit
  (graph.add-edge! g section (graph.LinkEdge symbol 0 kind 0 -1)))

(define (provider [name : (& str)] [kind : i64] [size : i64] [protected : bool]) : bind.Provider
  (bind.Provider (string.copy name) 0 true kind size false protected 0 1 0 ""))

;; A row for a global of DSO 0's .dynsym: defined in `section` at `value`, or
;; referenced when `section` is 0.
(define (dso-symbol
  [name : (& str)]
  [symbol : i64]
  [section : i64]
  [value : i64]
  [weak : bool]) : bind.Provider
  (bind.Provider
    (string.copy name)
    0
    false
    bind.provider-object
    4
    weak
    false
    symbol
    section
    value
    ""))

(define (output-of [o : i64]) : bind.Output
  (match o
    [0 (bind.Pie)]
    [1 (bind.DynamicExec)]
    [_ (bind.Dso)]))

(define (policy [o : i64]) : bind.Policy
  (bind.Policy
    (output-of o)
    false
    true
    (if (= o 2)
      (bind.ExportAll)
      (bind.ExportReferenced))
    (__tl_make-array String 0)))

(define (plan-of
  [g : (& l graph.Graph)]
  [p : (& l bind.Policy)]
  [providers : (& l (__tl_dyn-array bind.Provider))]) : bind.PlanResult
  (bind.plan g p (slice-view providers 0 (array-length providers)) false))

(define (assert-rejected
  [result : bind.PlanResult]
  [needle : (& str)]
  [label : String]) : unit
  (match result
    [(Ok _) (test.assert-owned-string-eq "accepted" (string.copy needle) label)]
    [(Err why)
      (unless
        (string.contains (& why) needle)
        (test.assert-owned-string-eq why (string.copy needle) label))]))

;; Columns: output (0 PIE, 1 dynamic ET_EXEC, 2 DSO), st_other visibility,
;; site (0 this object, 1 a DSO, 2 undefined weak, 3 undefined strong),
;; access (0 PC32 to data, 1 REX_GOTPCRELX, 2 R_X86_64_64 data word, 3 PLT32
;; call, 4 PC32 function address), then class, .dynsym and edge form, with
;; form -1 for a rejection.
(define (matrix-cell [row : (& r (Array i64 7))]) : unit
  (let
    [o : i64 (array-ref row 0)]
    [v : i64 (array-ref row 1)]
    [s : i64 (array-ref row 2)]
    [a : i64 (array-ref row 3)]
    [form : i64 (array-ref row 6)]
    [func : bool (>= a 3)]
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code)]
    [data : i64 (section! (&mut g) ".data" input.data)]
    [site : i64 (cond [(!= s 0) graph.undefined] [func text] [else data])]
    [symbol : i64
      (symbol!
        (&mut g)
        "x"
        site
        (= s 2)
        (if func
          2
          1)
        v)]
    [providers : (__tl_dyn-array bind.Provider)
      (__tl_make-array
        bind.Provider
        (if (= s 1)
          1
          0))]
    [label : String
      (cat.str-cat
        "cell output="
        (string.int->string o)
        " visibility="
        (string.int->string v)
        " site="
        (string.int->string s)
        " access="
        (string.int->string a))]
    (when
      (= s 1)
      (set!
        (array-ref providers 0)
        (provider
          "x"
          (if func
            bind.provider-function
            bind.provider-object)
          8
          false)))
    (ref!
      (&mut g)
      (if (= a 2)
        data
        text)
      symbol
      (match a
        [1 r-rex-gotpcrelx]
        [2 r-64]
        [3 r-plt32]
        [_ r-pc32]))
    (graph.resolve-winners! (&mut g))
    (let
      [pol : bind.Policy (policy o)]
      (match (plan-of (& g) (& pol) (& providers))
        [(Ok p)
          (test.assert-true
            (!= form -1)
            (cat.str-cat (string.copy (& label)) ": accepted"))
          (test.assert-i64-eq
            (bind.class-of (& p) symbol)
            (array-ref row 4)
            (cat.str-cat (string.copy (& label)) ": class"))
          (test.assert-bool-eq
            (bind.dynsym? (& p) symbol)
            (= (array-ref row 5) 1)
            (cat.str-cat (string.copy (& label)) ": dynsym"))
          (test.assert-i64-eq
            (bind.edge-form (& p) 0)
            form
            (cat.str-cat (string.copy (& label)) ": form"))]
        [(Err why) (test.assert-i64-eq form -1 (cat.str-cat label ": " why))]))))

(test
  dynamic-binding-matrix
  (let
    [rows : (Array (Array i64 7) 240)
      (array
        (array 0 0 0 0 0 0 1)
        (array 0 0 0 1 0 0 1)
        (array 0 0 0 2 0 0 5)
        (array 0 0 0 3 0 0 1)
        (array 0 0 0 4 0 0 1)
        (array 0 0 1 0 4 1 4)
        (array 0 0 1 1 4 1 2)
        (array 0 0 1 2 4 1 6)
        (array 0 0 1 3 4 1 3)
        (array 0 0 1 4 4 1 3)
        (array 0 0 2 0 0 0 -1)
        (array 0 0 2 1 5 1 2)
        (array 0 0 2 2 5 1 6)
        (array 0 0 2 3 5 1 3)
        (array 0 0 2 4 0 0 -1)
        (array 0 0 3 0 0 0 -1)
        (array 0 0 3 1 0 0 -1)
        (array 0 0 3 2 0 0 -1)
        (array 0 0 3 3 0 0 -1)
        (array 0 0 3 4 0 0 -1)
        (array 0 1 0 0 3 0 1)
        (array 0 1 0 1 3 0 1)
        (array 0 1 0 2 3 0 5)
        (array 0 1 0 3 3 0 1)
        (array 0 1 0 4 3 0 1)
        (array 0 1 1 0 0 0 -1)
        (array 0 1 1 1 0 0 -1)
        (array 0 1 1 2 0 0 -1)
        (array 0 1 1 3 0 0 -1)
        (array 0 1 1 4 0 0 -1)
        (array 0 1 2 0 0 0 -1)
        (array 0 1 2 1 6 0 2)
        (array 0 1 2 2 6 0 1)
        (array 0 1 2 3 6 0 1)
        (array 0 1 2 4 0 0 -1)
        (array 0 1 3 0 0 0 -1)
        (array 0 1 3 1 0 0 -1)
        (array 0 1 3 2 0 0 -1)
        (array 0 1 3 3 0 0 -1)
        (array 0 1 3 4 0 0 -1)
        (array 0 2 0 0 3 0 1)
        (array 0 2 0 1 3 0 1)
        (array 0 2 0 2 3 0 5)
        (array 0 2 0 3 3 0 1)
        (array 0 2 0 4 3 0 1)
        (array 0 2 1 0 0 0 -1)
        (array 0 2 1 1 0 0 -1)
        (array 0 2 1 2 0 0 -1)
        (array 0 2 1 3 0 0 -1)
        (array 0 2 1 4 0 0 -1)
        (array 0 2 2 0 0 0 -1)
        (array 0 2 2 1 6 0 2)
        (array 0 2 2 2 6 0 1)
        (array 0 2 2 3 6 0 1)
        (array 0 2 2 4 0 0 -1)
        (array 0 2 3 0 0 0 -1)
        (array 0 2 3 1 0 0 -1)
        (array 0 2 3 2 0 0 -1)
        (array 0 2 3 3 0 0 -1)
        (array 0 2 3 4 0 0 -1)
        (array 0 3 0 0 0 0 1)
        (array 0 3 0 1 0 0 1)
        (array 0 3 0 2 0 0 5)
        (array 0 3 0 3 0 0 1)
        (array 0 3 0 4 0 0 1)
        (array 0 3 1 0 0 0 -1)
        (array 0 3 1 1 0 0 -1)
        (array 0 3 1 2 0 0 -1)
        (array 0 3 1 3 0 0 -1)
        (array 0 3 1 4 0 0 -1)
        (array 0 3 2 0 0 0 -1)
        (array 0 3 2 1 6 0 2)
        (array 0 3 2 2 6 0 1)
        (array 0 3 2 3 6 0 1)
        (array 0 3 2 4 0 0 -1)
        (array 0 3 3 0 0 0 -1)
        (array 0 3 3 1 0 0 -1)
        (array 0 3 3 2 0 0 -1)
        (array 0 3 3 3 0 0 -1)
        (array 0 3 3 4 0 0 -1)
        (array 1 0 0 0 0 0 1)
        (array 1 0 0 1 0 0 1)
        (array 1 0 0 2 0 0 1)
        (array 1 0 0 3 0 0 1)
        (array 1 0 0 4 0 0 1)
        (array 1 0 1 0 4 1 4)
        (array 1 0 1 1 4 1 2)
        (array 1 0 1 2 4 1 6)
        (array 1 0 1 3 4 1 3)
        (array 1 0 1 4 4 1 3)
        (array 1 0 2 0 6 0 1)
        (array 1 0 2 1 5 1 2)
        (array 1 0 2 2 6 0 1)
        (array 1 0 2 3 6 0 1)
        (array 1 0 2 4 6 0 1)
        (array 1 0 3 0 0 0 -1)
        (array 1 0 3 1 0 0 -1)
        (array 1 0 3 2 0 0 -1)
        (array 1 0 3 3 0 0 -1)
        (array 1 0 3 4 0 0 -1)
        (array 1 1 0 0 3 0 1)
        (array 1 1 0 1 3 0 1)
        (array 1 1 0 2 3 0 1)
        (array 1 1 0 3 3 0 1)
        (array 1 1 0 4 3 0 1)
        (array 1 1 1 0 0 0 -1)
        (array 1 1 1 1 0 0 -1)
        (array 1 1 1 2 0 0 -1)
        (array 1 1 1 3 0 0 -1)
        (array 1 1 1 4 0 0 -1)
        (array 1 1 2 0 6 0 1)
        (array 1 1 2 1 6 0 2)
        (array 1 1 2 2 6 0 1)
        (array 1 1 2 3 6 0 1)
        (array 1 1 2 4 6 0 1)
        (array 1 1 3 0 0 0 -1)
        (array 1 1 3 1 0 0 -1)
        (array 1 1 3 2 0 0 -1)
        (array 1 1 3 3 0 0 -1)
        (array 1 1 3 4 0 0 -1)
        (array 1 2 0 0 3 0 1)
        (array 1 2 0 1 3 0 1)
        (array 1 2 0 2 3 0 1)
        (array 1 2 0 3 3 0 1)
        (array 1 2 0 4 3 0 1)
        (array 1 2 1 0 0 0 -1)
        (array 1 2 1 1 0 0 -1)
        (array 1 2 1 2 0 0 -1)
        (array 1 2 1 3 0 0 -1)
        (array 1 2 1 4 0 0 -1)
        (array 1 2 2 0 6 0 1)
        (array 1 2 2 1 6 0 2)
        (array 1 2 2 2 6 0 1)
        (array 1 2 2 3 6 0 1)
        (array 1 2 2 4 6 0 1)
        (array 1 2 3 0 0 0 -1)
        (array 1 2 3 1 0 0 -1)
        (array 1 2 3 2 0 0 -1)
        (array 1 2 3 3 0 0 -1)
        (array 1 2 3 4 0 0 -1)
        (array 1 3 0 0 0 0 1)
        (array 1 3 0 1 0 0 1)
        (array 1 3 0 2 0 0 1)
        (array 1 3 0 3 0 0 1)
        (array 1 3 0 4 0 0 1)
        (array 1 3 1 0 0 0 -1)
        (array 1 3 1 1 0 0 -1)
        (array 1 3 1 2 0 0 -1)
        (array 1 3 1 3 0 0 -1)
        (array 1 3 1 4 0 0 -1)
        (array 1 3 2 0 6 0 1)
        (array 1 3 2 1 6 0 2)
        (array 1 3 2 2 6 0 1)
        (array 1 3 2 3 6 0 1)
        (array 1 3 2 4 6 0 1)
        (array 1 3 3 0 0 0 -1)
        (array 1 3 3 1 0 0 -1)
        (array 1 3 3 2 0 0 -1)
        (array 1 3 3 3 0 0 -1)
        (array 1 3 3 4 0 0 -1)
        (array 2 0 0 0 0 0 -1)
        (array 2 0 0 1 1 1 2)
        (array 2 0 0 2 1 1 6)
        (array 2 0 0 3 1 1 3)
        (array 2 0 0 4 0 0 -1)
        (array 2 0 1 0 0 0 -1)
        (array 2 0 1 1 4 1 2)
        (array 2 0 1 2 4 1 6)
        (array 2 0 1 3 4 1 3)
        (array 2 0 1 4 0 0 -1)
        (array 2 0 2 0 0 0 -1)
        (array 2 0 2 1 5 1 2)
        (array 2 0 2 2 5 1 6)
        (array 2 0 2 3 5 1 3)
        (array 2 0 2 4 0 0 -1)
        (array 2 0 3 0 0 0 -1)
        (array 2 0 3 1 4 1 2)
        (array 2 0 3 2 4 1 6)
        (array 2 0 3 3 4 1 3)
        (array 2 0 3 4 0 0 -1)
        (array 2 1 0 0 3 0 1)
        (array 2 1 0 1 3 0 1)
        (array 2 1 0 2 3 0 5)
        (array 2 1 0 3 3 0 1)
        (array 2 1 0 4 3 0 1)
        (array 2 1 1 0 0 0 -1)
        (array 2 1 1 1 0 0 -1)
        (array 2 1 1 2 0 0 -1)
        (array 2 1 1 3 0 0 -1)
        (array 2 1 1 4 0 0 -1)
        (array 2 1 2 0 0 0 -1)
        (array 2 1 2 1 6 0 2)
        (array 2 1 2 2 6 0 1)
        (array 2 1 2 3 6 0 1)
        (array 2 1 2 4 0 0 -1)
        (array 2 1 3 0 0 0 -1)
        (array 2 1 3 1 0 0 -1)
        (array 2 1 3 2 0 0 -1)
        (array 2 1 3 3 0 0 -1)
        (array 2 1 3 4 0 0 -1)
        (array 2 2 0 0 3 0 1)
        (array 2 2 0 1 3 0 1)
        (array 2 2 0 2 3 0 5)
        (array 2 2 0 3 3 0 1)
        (array 2 2 0 4 3 0 1)
        (array 2 2 1 0 0 0 -1)
        (array 2 2 1 1 0 0 -1)
        (array 2 2 1 2 0 0 -1)
        (array 2 2 1 3 0 0 -1)
        (array 2 2 1 4 0 0 -1)
        (array 2 2 2 0 0 0 -1)
        (array 2 2 2 1 6 0 2)
        (array 2 2 2 2 6 0 1)
        (array 2 2 2 3 6 0 1)
        (array 2 2 2 4 0 0 -1)
        (array 2 2 3 0 0 0 -1)
        (array 2 2 3 1 0 0 -1)
        (array 2 2 3 2 0 0 -1)
        (array 2 2 3 3 0 0 -1)
        (array 2 2 3 4 0 0 -1)
        (array 2 3 0 0 2 1 1)
        (array 2 3 0 1 2 1 1)
        (array 2 3 0 2 2 1 5)
        (array 2 3 0 3 2 1 1)
        (array 2 3 0 4 2 1 1)
        (array 2 3 1 0 0 0 -1)
        (array 2 3 1 1 0 0 -1)
        (array 2 3 1 2 0 0 -1)
        (array 2 3 1 3 0 0 -1)
        (array 2 3 1 4 0 0 -1)
        (array 2 3 2 0 0 0 -1)
        (array 2 3 2 1 6 0 2)
        (array 2 3 2 2 6 0 1)
        (array 2 3 2 3 6 0 1)
        (array 2 3 2 4 0 0 -1)
        (array 2 3 3 0 0 0 -1)
        (array 2 3 3 1 0 0 -1)
        (array 2 3 3 2 0 0 -1)
        (array 2 3 3 3 0 0 -1)
        (array 2 3 3 4 0 0 -1))]
    (for [i (iterator.range 0 240)]
      (matrix-cell (& (array-ref rows i))))))

;; One executable data reference to `x` from .text by PC32, against a DSO
;; provider row.
(define (copy-case [p : bind.Provider] [pol : bind.Policy]) : bind.PlanResult
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code)]
    [x : i64 (symbol! (&mut g) "x" graph.undefined false 1 0)]
    [providers : (__tl_dyn-array bind.Provider)
      (__tl_make-array bind.Provider 1)]
    (set! (array-ref providers 0) p)
    (ref! (&mut g) text x r-pc32)
    (graph.resolve-winners! (&mut g))
    (plan-of (& g) (& pol) (& providers))))

(test
  dynamic-binding-copy-relocation-eligibility
  (match (copy-case (provider "x" bind.provider-object 16 false) (policy 0))
    [(Ok p)
      (test.assert-true (bind.copied? (& p) 0) "copied")
      (test.assert-true (bind.exported? (& p) 0) "copy is a definition")
      (test.assert-i64-eq (bind.edge-form (& p) 0) bind.form-copy "copy form")]
    [(Err why) (test.assert-owned-string-eq why "" "eligible copy")])
  (assert-rejected
    (copy-case (provider "x" bind.provider-object 16 true) (policy 0))
    "copy relocation against a protected DSO symbol"
    "protected")
  (assert-rejected
    (copy-case (provider "x" bind.provider-object 0 false) (policy 1))
    "DSO data object of known size"
    "unsized")
  (assert-rejected
    (copy-case
      (provider "x" bind.provider-object 16 false)
      (bind.Policy
        (bind.Pie)
        false
        false
        (bind.ExportReferenced)
        (__tl_make-array String 0)))
    "copy relocations are forbidden by the profile"
    "forbidden")
  (assert-rejected
    (copy-case (provider "x" bind.provider-object 16 false) (policy 2))
    "recompile with -fPIC"
    "shared object")
  (assert-rejected
    (copy-case (provider "x" bind.provider-tls 16 false) (policy 0))
    "dynamic TLS access"
    "TLS data"))

;; A forbidden copy falls back to the GOT when the input already uses one.
(test
  dynamic-binding-forbidden-copy-uses-got
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code)]
    [x : i64 (symbol! (&mut g) "x" graph.undefined false 1 0)]
    [providers : (__tl_dyn-array bind.Provider)
      (__tl_make-array bind.Provider 1)]
    [pol : bind.Policy
      (bind.Policy
        (bind.Pie)
        false
        false
        (bind.ExportReferenced)
        (__tl_make-array String 0))]
    (set! (array-ref providers 0) (provider "x" bind.provider-object 16 false))
    (ref! (&mut g) text x r-rex-gotpcrelx)
    (graph.resolve-winners! (&mut g))
    (match (plan-of (& g) (& pol) (& providers))
      [(Ok p)
        (test.assert-false (bind.copied? (& p) x) "no copy")
        (test.assert-i64-eq (bind.edge-form (& p) 0) bind.form-got "GOT")]
      [(Err why) (test.assert-owned-string-eq why "" "GOT access")])))

;; -Bsymbolic keeps default definitions exported but binds them locally; a
;; plain GOTPCREL keeps its GOT slot, GOTPCRELX relaxes.
(test
  dynamic-binding-symbolic-dso
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code)]
    [data : i64 (section! (&mut g) ".data" input.data)]
    [f : i64 (symbol! (&mut g) "f" text false 2 0)]
    [x : i64 (symbol! (&mut g) "x" data false 1 0)]
    [providers : (__tl_dyn-array bind.Provider)
      (__tl_make-array bind.Provider 0)]
    [pol : bind.Policy
      (bind.Policy
        (bind.Dso)
        true
        true
        (bind.ExportAll)
        (__tl_make-array String 0))]
    (ref! (&mut g) text f r-plt32)
    (ref! (&mut g) text x r-rex-gotpcrelx)
    (ref! (&mut g) text x r-gotpcrel)
    (ref! (&mut g) data x r-64)
    (graph.resolve-winners! (&mut g))
    (match (plan-of (& g) (& pol) (& providers))
      [(Ok p)
        (test.assert-i64-eq
          (bind.class-of (& p) f)
          bind.local-final
          "symbolic class")
        (test.assert-true (bind.exported? (& p) f) "still exported")
        (test.assert-i64-eq
          (bind.edge-form (& p) 0)
          bind.form-direct
          "PLT32 direct")
        (test.assert-i64-eq
          (bind.edge-form (& p) 1)
          bind.form-direct
          "GOTPCRELX relaxed")
        (test.assert-i64-eq
          (bind.edge-form (& p) 2)
          bind.form-got
          "GOTPCREL kept")
        (test.assert-i64-eq
          (bind.edge-form (& p) 3)
          bind.form-relative
          "RELATIVE word")]
      [(Err why) (test.assert-owned-string-eq why "" "symbolic")])))

(define (export-case [exports : bind.Exports]) : bind.PlanResult
  (runtime-export-case exports (__tl_make-array String 0)))

(define (runtime-export-case
  [exports : bind.Exports]
  [runtime : (__tl_dyn-array String)]) : bind.PlanResult
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code)]
    [x : i64 (symbol! (&mut g) "x" text false 2 0)]
    [y : i64 (symbol! (&mut g) "y" text false 2 0)]
    [h : i64 (symbol! (&mut g) "h" text false 2 2)]
    [providers : (__tl_dyn-array bind.Provider)
      (__tl_make-array bind.Provider 0)]
    [pol : bind.Policy (bind.Policy (bind.Dso) false true exports runtime)]
    (ref! (&mut g) text x r-plt32)
    (ref! (&mut g) text y r-plt32)
    (ref! (&mut g) text h r-plt32)
    (graph.resolve-winners! (&mut g))
    (plan-of (& g) (& pol) (& providers))))

(define (names-of [a : (& str)] [b : (& str)]) : (__tl_dyn-array String)
  (let
    [out : (__tl_dyn-array String)
      (__tl_make-array
        String
        (if (= (string.string-length b) 0)
          1
          2))]
    (set! (array-ref out 0) (string.copy a))
    (when
      (> (string.string-length b) 0)
      (set! (array-ref out 1) (string.copy b)))
    out))

;; The DSO's exported definitions are exactly its export records.
(test
  dynamic-binding-export-records
  (match (export-case (bind.ExportNames (names-of "x" "")))
    [(Ok p)
      (test.assert-i64-eq (array-length p.dynsym) 1 "one export")
      (test.assert-i64-eq
        (bind.class-of (& p) 0)
        bind.preemptible
        "x preemptible")
      (test.assert-i64-eq (bind.class-of (& p) 1) bind.local-final "y demoted")
      (test.assert-i64-eq (bind.edge-form (& p) 1) bind.form-direct "y direct")
      (test.assert-i64-eq (bind.class-of (& p) 2) bind.hidden "h hidden")
      (test.assert-false (bind.dynsym? (& p) 2) "h never in .dynsym")
      (let
        [g : graph.Graph (graph.new)]
        [text : i64 (section! (&mut g) ".text" input.code)]
        [_x : i64 (symbol! (&mut g) "x" text false 2 0)]
        [_y : i64 (symbol! (&mut g) "y" text false 2 0)]
        [rows : (__tl_dyn-array i64) (__tl_make-array i64 2)]
        [dynsym : (__tl_dyn-array i64) (__tl_make-array i64 2)]
        [records : (__tl_dyn-array String) (names-of "x" "")]
        (set! (array-ref rows 0) (array-ref p.rows 0))
        (set! (array-ref rows 1) (array-ref p.rows 0))
        (set! (array-ref dynsym 0) 0)
        (set! (array-ref dynsym 1) 1)
        (let
          [injected : bind.Plan
            (bind.Plan
              (bind.Dso)
              rows
              (__tl_make-array u8 0)
              dynsym
              (alias_vec.new))]
          (match (bind.check-exports
            (& injected)
            (& g)
            (& records)
            (& (bind.cdylib-runtime-exports (& (native.GlibcRuntime)))))
            [(Ok) (test.assert-true false "injected export accepted")]
            [(Err why)
              (test.assert-true
                (string.contains (& why) "absent from the export records")
                why)])
          ;; #11106: a runtime export the profile names is accepted beside
          ;; the records; one with no exported definition, an injected
          ;; one and a repeated record each fail.
          (match (bind.check-exports
            (& injected)
            (& g)
            (& records)
            (& (names-of "y" "")))
            [(Ok) unit]
            [(Err why) (test.assert-owned-string-eq why "" "runtime export")])
          (match (bind.check-exports
            (& injected)
            (& g)
            (& records)
            (& (names-of "y" "rt_missing")))
            [(Ok) (test.assert-true false "missing runtime export accepted")]
            [(Err why)
              (test.assert-true
                (string.contains
                  (& why)
                  "rt_missing: runtime export has no exported definition")
                why)])
          (match (bind.check-exports
            (& injected)
            (& g)
            (& (names-of "y" ""))
            (& (names-of "x" "")))
            [(Ok) unit]
            [(Err why) (test.assert-owned-string-eq why "" "swapped lists")])
          (match (bind.check-exports
            (& injected)
            (& g)
            (& (names-of "x" ""))
            (& (names-of "x" "y")))
            [(Ok) (test.assert-true false "repeated export accepted")]
            [(Err why)
              (test.assert-true (string.contains (& why) "named twice") why)])
          (test.assert-i64-eq
            (array-length
              (bind.cdylib-runtime-exports (& (native.CompilerFreestanding))))
            0
            "no runtime exports")))]
    [(Err why) (test.assert-owned-string-eq why "" "export records")])
  (assert-rejected
    (export-case (bind.ExportNames (names-of "x" "h")))
    "cannot be exported"
    "hidden export")
  (assert-rejected
    (export-case (bind.ExportNames (names-of "x" "missing")))
    "export record has no exported definition"
    "missing export")
  ;; #11106 through the plan: a runtime export is exported beside the
  ;; records, and one the image does not define fails.
  (match (runtime-export-case
    (bind.ExportNames (names-of "x" ""))
    (names-of "y" ""))
    [(Ok p)
      (test.assert-i64-eq (array-length p.dynsym) 2 "record and runtime export")
      (test.assert-true (bind.exported? (& p) 1) "y exported")]
    [(Err why) (test.assert-owned-string-eq why "" "runtime export plan")])
  (assert-rejected
    (runtime-export-case
      (bind.ExportNames (names-of "x" ""))
      (names-of "y" "rt_missing"))
    "rt_missing: runtime export has no exported definition"
    "missing runtime export"))

(test
  dynamic-binding-version-map-exports
  (let
    [text : String "{ global: x; local: *; };"]
    [bytes : (__tl_dyn-array u8)
      (__tl_make-array u8 (string.string-length (& text)))]
    (for [i (iterator.range 0 (array-length bytes))]
      (set! (array-ref bytes i) (cast (string.char-at (& text) i) : u8)))
    (let
      [parsed : version_map.VersionMapResult
        (version_map.parse "map" (& bytes) (& (version_map.default-limits)))]
      (match (bind.exports-from-version-map (& parsed))
        [(Ok (ExportNames names))
          (test.assert-i64-eq (array-length names) 1 "one global")
          (test.assert-string-eq (& (array-ref names 0)) "x" "global name")
          (match (export-case (bind.ExportNames names))
            [(Ok p)
              (test.assert-i64-eq (array-length p.dynsym) 1 "map exports")]
            [(Err why) (test.assert-owned-string-eq why "" "map plan")])]
        [_ (test.assert-true false "version map exports")]))))

;; A position-independent output never plans a text relocation or a 32-bit
;; absolute address, and a TLS relocation needs an STT_TLS target.
(test
  dynamic-binding-unsupported-accesses
  (let
    [check : (-> i64 i64 i64 bool bind.PlanResult)
      (lambda ([o : i64] [class : i64] [kind : i64] [import? : bool]) : bind.PlanResult
        (let
          [g : graph.Graph (graph.new)]
          [from : i64 (section! (&mut g) ".from" class)]
          [data : i64 (section! (&mut g) ".data" input.data)]
          [x : i64
            (symbol!
              (&mut g)
              "x"
              (if import?
                graph.undefined
                data)
              false
              1
              0)]
          [providers : (__tl_dyn-array bind.Provider)
            (__tl_make-array
              bind.Provider
              (if import?
                1
                0))]
          [pol : bind.Policy (policy o)]
          (when
            import?
            (set!
              (array-ref providers 0)
              (provider "x" bind.provider-object 8 false)))
          (ref! (&mut g) from x kind)
          (graph.resolve-winners! (&mut g))
          (plan-of (& g) (& pol) (& providers))))]
    (assert-rejected
      (check 0 input.rodata r-64 false)
      "text relocation"
      "rodata word")
    (assert-rejected
      (check 2 input.code r-64 true)
      "text relocation"
      "text word")
    (assert-rejected
      (check 0 input.code r-32 false)
      "32-bit absolute"
      "abs32 PIE")
    (assert-rejected
      (check 2 input.code r-tpoff32 true)
      "TLS relocation type mismatch"
      "TLS relocation against a data import")
    (match (check 1 input.code r-32 false)
      [(Ok p)
        (test.assert-i64-eq
          (bind.edge-form (& p) 0)
          bind.form-direct
          "abs32 exec")]
      [(Err why) (test.assert-owned-string-eq why "" "abs32 exec")])
    (match (check 1 input.rodata r-64 false)
      [(Ok p)
        (test.assert-i64-eq
          (bind.edge-form (& p) 0)
          bind.form-direct
          "exec rodata word")]
      [(Err why) (test.assert-owned-string-eq why "" "exec rodata word")])))

;; Imports precede definitions in .dynsym; an executable exports exactly the
;; definitions a DSO references; unreferenced imports stay out; the same
;; inputs give the same plan.
(test
  dynamic-binding-dynsym-order-and-determinism
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code)]
    [cb : i64 (symbol! (&mut g) "cb" text false 2 0)]
    [other : i64 (symbol! (&mut g) "other" text false 2 0)]
    [f : i64 (symbol! (&mut g) "f" graph.undefined false 2 0)]
    [unused : i64 (symbol! (&mut g) "unused" graph.undefined false 2 0)]
    [providers : (__tl_dyn-array bind.Provider)
      (__tl_make-array bind.Provider 3)]
    [pol : bind.Policy (policy 0)]
    (set! (array-ref providers 0) (provider "f" bind.provider-function 0 false))
    (set!
      (array-ref providers 1)
      (provider "unused" bind.provider-function 0 false))
    (set! (array-ref providers 2) (dso-symbol "cb" 1 0 0 false))
    (ref! (&mut g) text f r-plt32)
    (ref! (&mut g) text other r-plt32)
    (graph.resolve-winners! (&mut g))
    (match (plan-of (& g) (& pol) (& providers))
      [(Ok first)
        (test.assert-i64-eq
          (array-length first.dynsym)
          2
          "import plus DSO-referenced definition")
        (test.assert-i64-eq (array-ref first.dynsym 0) f "import first")
        (test.assert-i64-eq (array-ref first.dynsym 1) cb "definition second")
        (test.assert-true (bind.exported? (& first) cb) "cb exported")
        (test.assert-false (bind.dynsym? (& first) other) "other stays local")
        (test.assert-false
          (bind.dynsym? (& first) unused)
          "unused import dropped")
        (test.assert-i64-eq (bind.provider-of (& first) f) 0 "provider row")
        (test.assert-i64-eq
          (bind.edge-form (& first) 0)
          bind.form-plt
          "PLT call")
        (match (plan-of (& g) (& pol) (& providers))
          [(Ok second)
            (for [i (iterator.range 0 (array-length first.rows))]
              (test.assert-i64-eq
                (array-ref second.rows i)
                (array-ref first.rows i)
                "deterministic rows"))]
          [(Err why) (test.assert-owned-string-eq why "" "second plan")])]
      [(Err why) (test.assert-owned-string-eq why "" "dynsym plan")])))

;; A definition in a discarded section never reaches .dynsym, and its row says
;; so.
(test
  dynamic-binding-discarded-definition
  (let
    [g : graph.Graph (graph.new)]
    [kept : i64 (section! (&mut g) ".text.kept" input.code)]
    [dropped : i64 (section! (&mut g) ".text.dropped" input.code)]
    [x : i64 (symbol! (&mut g) "x" kept false 2 0)]
    [y : i64 (symbol! (&mut g) "y" dropped false 2 0)]
    [providers : (__tl_dyn-array bind.Provider)
      (__tl_make-array bind.Provider 0)]
    [pol : bind.Policy (policy 2)]
    (graph.discard! (&mut g) dropped (gc.ComdatLoser))
    (graph.resolve-winners! (&mut g))
    (match (plan-of (& g) (& pol) (& providers))
      [(Ok p)
        (test.assert-i64-eq (array-length p.dynsym) 1 "one export")
        (test.assert-i64-eq (array-ref p.dynsym 0) x "kept definition")
        (test.assert-false (bind.dynsym? (& p) y) "dropped row")
        (test.assert-false (bind.exported? (& p) y) "dropped not exported")]
      [(Err why) (test.assert-owned-string-eq why "" "discarded plan")])))

;; Two objects reference `foo`, default and hidden in either order, and a
;; third defines it or a DSO provides it.
(define (merged-case [first : i64] [second : i64] [defined : bool]) : bind.PlanResult
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code)]
    [a : i64 (symbol! (&mut g) "foo" graph.undefined false 2 first)]
    [b : i64 (symbol! (&mut g) "foo" graph.undefined false 2 second)]
    [providers : (__tl_dyn-array bind.Provider)
      (__tl_make-array bind.Provider 1)]
    [pol : bind.Policy (policy 2)]
    (set!
      (array-ref providers 0)
      (provider "foo" bind.provider-function 0 false))
    (when
      defined
      (let
        [_def : i64 (symbol! (&mut g) "foo" text false 2 0)]
        unit))
    (ref! (&mut g) text a r-plt32)
    (ref! (&mut g) text b r-plt32)
    (graph.resolve-winners! (&mut g))
    (plan-of (& g) (& pol) (& providers))))

;; gABI: the most constraining visibility of the definition and every
;; reference applies, whichever object comes first.
(test
  dynamic-binding-merged-visibility
  (for [order (iterator.range 0 2)]
    (let
      [first : i64
        (if (= order 0)
          0
          2)]
      [second : i64 (- 2 first)]
      (match (merged-case first second true)
        [(Ok p)
          (test.assert-i64-eq (bind.class-of (& p) 0) bind.hidden "hidden wins")
          (test.assert-i64-eq
            (bind.class-of (& p) 2)
            bind.hidden
            "definition row")
          (test.assert-false (bind.dynsym? (& p) 2) "not exported")
          (test.assert-i64-eq (array-length p.dynsym) 0 "empty .dynsym")
          (test.assert-i64-eq
            (bind.edge-form (& p) 0)
            bind.form-direct
            "direct call")
          (test.assert-i64-eq
            (bind.edge-form (& p) 1)
            bind.form-direct
            "direct call")]
        [(Err why) (test.assert-owned-string-eq why "" "merged definition")])
      (assert-rejected
        (merged-case first second false)
        "non-default visibility needs a definition"
        "hidden reference to a DSO symbol"))))

(include-bin gcc-sysv "../tests/fixtures/elf-dso/gcc-sysv.in")

;; #8293's selection binds an object's references to the fixture DSO; the
;; adapter turns them into definition rows named as written, with the DSO's
;; st_type, size and visibility, and the DSO's own globals into rows that make
;; an executable definition dynamic.
(test
  dynamic-binding-provider-adapter
  (let
    [request : select.SelectRequest (select.new-request)]
    [object : select.ObjectView (select.new-object)]
    [data : (__tl_dyn-array u8) (__tl_make-array u8 (array-length gcc-sysv))]
    [read : dso.DsoReadRequest
      (dso.DsoReadRequest
        (elf.ElfIdentity (cast 41 : u64) (cast 7 : u64))
        (dso.default-limits))]
    (for [i (iterator.range 0 (array-length data))]
      (set! (array-ref data i) (array-ref gcc-sysv i)))
    (select.add-symbol!
      (&mut object)
      (select.ObjectSymbol "protected_api" false false false))
    (select.add-symbol!
      (&mut object)
      (select.ObjectSymbol "tls_slot" false false false))
    ;; Two versions of one name keep their own sizes.
    (select.add-symbol!
      (&mut object)
      (select.ObjectSymbol "api@TL_1" false false false))
    (select.add-symbol!
      (&mut object)
      (select.ObjectSymbol "api" false false false))
    (match (dso.read-dso (& data) (& read))
      [(ReadDso dynamic)
        (match (select.dso-view (& dynamic))
          [(ViewReady view)
            (let
              [o : i64
                (select.add-file!
                  (&mut request)
                  "main.o"
                  (select.ObjectInput object))]
              [d : i64
                (select.add-file!
                  (&mut request)
                  "libapi.so"
                  (select.DsoInput view))]
              ;; The fixture's own DT_NEEDED is a profile-declared file.
              (select.declare!
                (&mut request)
                "sys"
                "libc.so.6"
                "/sys/libc.so.6"
                d)
              (select.add-event! (&mut request) (select.SearchRoot "sys"))
              (select.add-event! (&mut request) (select.UseFile o))
              (select.add-event! (&mut request) (select.UseFile d))
              (let
                [selection : select.DsoSelection (select.select (& request))]
                [rows : provider_vec.Vec (provider_vec.new)]
                (test.assert-i64-eq
                  selection.diagnostics.len
                  0
                  "selection usable")
                (test.assert-i64-eq selection.needed.len 1 "one needed DSO")
                (bind.add-selected-providers!
                  (&mut rows)
                  (& selection)
                  0
                  (& dynamic))
                (let
                  [api : (& rows bind.Provider) (& (array-ref rows.slots 0))]
                  [tls : (& rows bind.Provider) (& (array-ref rows.slots 1))]
                  [puts : bool false]
                  (test.assert-string-eq
                    (& api.name)
                    "protected_api"
                    "first binding")
                  (test.assert-true api.defined "definition row")
                  (test.assert-true api.protected "protected")
                  (test.assert-i64-eq
                    api.kind
                    bind.provider-function
                    "function")
                  (test.assert-i64-eq api.size 6 "size")
                  (test.assert-string-eq
                    (& tls.name)
                    "tls_slot"
                    "second binding")
                  (test.assert-i64-eq tls.kind bind.provider-tls "TLS")
                  (test.assert-string-eq
                    (& (array-ref rows.slots 2).name)
                    "api@TL_1"
                    "versioned reference")
                  (test.assert-i64-eq
                    (array-ref rows.slots 2).size
                    4
                    "TL_1 size")
                  (test.assert-string-eq
                    (& (array-ref rows.slots 3).name)
                    "api"
                    "default reference")
                  (test.assert-i64-eq
                    (array-ref rows.slots 3).size
                    19
                    "TL_2 size")
                  (for [i (iterator.range 4 rows.len)]
                    (let
                      [row : (& rows bind.Provider)
                        (& (array-ref rows.slots i))]
                      (test.assert-false row.defined "reference rows follow")
                      (when (string.eq (& row.name) "puts") (set! puts true))))
                  (test.assert-true puts "the DSO's reference to puts"))))]
          [(ViewFailed _) (test.assert-true false "fixture view")])]
      [(ReadFailed _) (test.assert-true false "fixture DSO")])))

;; Without `local: *` a VERSION map exports every default global but its
;; exact-name locals, as GNU ld does.
(test
  dynamic-binding-version-map-without-local-all
  (let
    [text : String "V1 { global: x; local: y; };"]
    [bytes : (__tl_dyn-array u8)
      (__tl_make-array u8 (string.string-length (& text)))]
    (for [i (iterator.range 0 (array-length bytes))]
      (set! (array-ref bytes i) (cast (string.char-at (& text) i) : u8)))
    (let
      [parsed : version_map.VersionMapResult
        (version_map.parse "map" (& bytes) (& (version_map.default-limits)))]
      (match (bind.exports-from-version-map (& parsed))
        [(Ok (ExportExcept names))
          (test.assert-i64-eq (array-length names) 1 "one local")
          (test.assert-string-eq (& (array-ref names 0)) "y" "local name")
          (match (export-case (bind.ExportExcept names))
            [(Ok p)
              (test.assert-true (bind.exported? (& p) 0) "x exported")
              (test.assert-false (bind.dynsym? (& p) 1) "y local")
              (test.assert-false (bind.dynsym? (& p) 2) "h hidden")]
            [(Err why) (test.assert-owned-string-eq why "" "open map plan")])]
        [_ (test.assert-true false "open version map exports")]))))

;; An executable definition a DSO defines too interposes it and is exported;
;; one no DSO names stays local.
(test
  dynamic-binding-interposing-definition
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code)]
    [hook : i64 (symbol! (&mut g) "hook" text false 2 0)]
    [other : i64 (symbol! (&mut g) "other" text false 2 0)]
    [providers : (__tl_dyn-array bind.Provider)
      (__tl_make-array bind.Provider 1)]
    [pol : bind.Policy (policy 0)]
    (set! (array-ref providers 0) (dso-symbol "hook" 3 7 4096 false))
    (graph.resolve-winners! (&mut g))
    (match (plan-of (& g) (& pol) (& providers))
      [(Ok p)
        (test.assert-true (bind.exported? (& p) hook) "hook exported")
        (test.assert-i64-eq (bind.class-of (& p) hook) bind.local-final "local")
        (test.assert-false (bind.dynsym? (& p) other) "other local")]
      [(Err why) (test.assert-owned-string-eq why "" "interposition")])))

;; A copied weak definition exports its strong alias at the copy address, and
;; the copy relocation names the strong alias.
(test
  dynamic-binding-copy-aliases
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code)]
    [pb : i64 (symbol! (&mut g) "pb" graph.undefined false 1 0)]
    [providers : (__tl_dyn-array bind.Provider)
      (__tl_make-array bind.Provider 4)]
    [pol : bind.Policy (policy 0)]
    (set!
      (array-ref providers 0)
      (bind.Provider
        "pb"
        0
        true
        bind.provider-object
        4
        true
        false
        2
        12
        16384
        ""))
    (set! (array-ref providers 1) (dso-symbol "pb" 2 12 16384 true))
    (set! (array-ref providers 2) (dso-symbol "pa" 3 12 16384 false))
    (set! (array-ref providers 3) (dso-symbol "pc" 4 12 16388 false))
    (ref! (&mut g) text pb r-pc32)
    (graph.resolve-winners! (&mut g))
    (match (plan-of (& g) (& pol) (& providers))
      [(Ok p)
        (test.assert-true (bind.copied? (& p) pb) "pb copied")
        (test.assert-i64-eq p.aliases.len 1 "one alias")
        (let
          [a : (& p bind.CopyAlias) (& (array-ref p.aliases.slots 0))]
          (test.assert-i64-eq a.provider 2 "pa row")
          (test.assert-i64-eq a.symbol pb "at pb's copy")
          (test.assert-i64-eq a.alias -1 "named only by the DSO")
          (test.assert-true a.relocated "COPY names pa"))
        (test.assert-false (bind.copy-names-symbol? (& p) pb) "not pb")]
      [(Err why) (test.assert-owned-string-eq why "" "copy aliases")])))

;; Two aliases of one DSO object, referenced by PC32 or through the GOT,
;; share one copy: one R_X86_64_COPY naming the strong alias, both exported.
(test
  dynamic-binding-copy-shared-by-aliases
  (for [kind (iterator.range 0 2)]
    (let
      [g : graph.Graph (graph.new)]
      [text : i64 (section! (&mut g) ".text" input.code)]
      [pb : i64 (symbol! (&mut g) "pb" graph.undefined false 1 0)]
      [pa : i64 (symbol! (&mut g) "pa" graph.undefined false 1 0)]
      [providers : (__tl_dyn-array bind.Provider)
        (__tl_make-array bind.Provider 4)]
      [pol : bind.Policy (policy 0)]
      (set!
        (array-ref providers 0)
        (bind.Provider
          "pb"
          0
          true
          bind.provider-object
          4
          true
          false
          2
          12
          16384
          ""))
      (set!
        (array-ref providers 1)
        (bind.Provider
          "pa"
          0
          true
          bind.provider-object
          4
          false
          false
          3
          12
          16384
          ""))
      (set! (array-ref providers 2) (dso-symbol "pb" 2 12 16384 true))
      (set! (array-ref providers 3) (dso-symbol "pa" 3 12 16384 false))
      (ref! (&mut g) text pb r-pc32)
      (ref!
        (&mut g)
        text
        pa
        (if (= kind 0)
          r-pc32
          r-rex-gotpcrelx))
      (graph.resolve-winners! (&mut g))
      (match (plan-of (& g) (& pol) (& providers))
        [(Ok p)
          (test.assert-true (bind.copied? (& p) pb) "pb copied")
          (test.assert-true (bind.copied? (& p) pa) "pa at the copy")
          (test.assert-true (bind.exported? (& p) pa) "pa exported")
          (test.assert-i64-eq p.aliases.len 1 "one alias record")
          (let
            [a : (& p bind.CopyAlias) (& (array-ref p.aliases.slots 0))]
            (test.assert-i64-eq a.symbol pb "one copy, at pb")
            (test.assert-i64-eq a.alias pa "shared by pa")
            (test.assert-true a.relocated "COPY names pa"))
          (test.assert-false (bind.copy-names-symbol? (& p) pb) "not pb")
          (test.assert-false (bind.copy-names-symbol? (& p) pa) "only once")
          (test.assert-i64-eq (bind.edge-form (& p) 1) bind.form-copy "pa form")]
        [(Err why) (test.assert-owned-string-eq why "" "shared copy")]))))

;; A hidden definition a DSO references strongly is an error; a weak DSO
;; reference leaves it hidden.
(test
  dynamic-binding-hidden-definition-referenced-by-dso
  (for [weak (iterator.range 0 2)]
    (let
      [g : graph.Graph (graph.new)]
      [text : i64 (section! (&mut g) ".text" input.code)]
      [cb : i64 (symbol! (&mut g) "cb" text false 2 2)]
      [providers : (__tl_dyn-array bind.Provider)
        (__tl_make-array bind.Provider 1)]
      [pol : bind.Policy (policy 0)]
      (set! (array-ref providers 0) (dso-symbol "cb" 1 0 0 (= weak 1)))
      (graph.resolve-winners! (&mut g))
      (if (= weak 0)
        (assert-rejected
          (plan-of (& g) (& pol) (& providers))
          "hidden or internal symbol is referenced by DSO"
          "strong DSO reference")
        (match (plan-of (& g) (& pol) (& providers))
          [(Ok p)
            (test.assert-i64-eq (bind.class-of (& p) cb) bind.hidden "hidden")
            (test.assert-false (bind.dynsym? (& p) cb) "not exported")]
          [(Err why) (test.assert-owned-string-eq why "" "weak DSO reference")])))))

;; An absolute symbol: a word or narrow absolute access is direct, a GOT access
;; keeps its slot, and a PC-relative or PLT access is refused in
;; position-independent output but direct in ET_EXEC.
(test
  dynamic-binding-absolute-symbol
  (let
    [check : (-> i64 i64 bind.PlanResult)
      (lambda ([o : i64] [kind : i64]) : bind.PlanResult
        (let
          [g : graph.Graph (graph.new)]
          [data : i64 (section! (&mut g) ".data" input.data)]
          [x : i64 (symbol! (&mut g) "x" graph.absolute false 0 0)]
          [providers : (__tl_dyn-array bind.Provider)
            (__tl_make-array bind.Provider 0)]
          [pol : bind.Policy (policy o)]
          (ref! (&mut g) data x kind)
          (graph.resolve-winners! (&mut g))
          (plan-of (& g) (& pol) (& providers))))]
    [form : (-> i64 i64 i64)
      (lambda ([o : i64] [kind : i64]) : i64
        (match (check o kind)
          [(Ok p) (bind.edge-form (& p) 0)]
          [(Err _) -1]))]
    (for [o (iterator.range 0 3)]
      (test.assert-i64-eq (form o r-64) bind.form-direct "word")
      (test.assert-i64-eq (form o r-32) bind.form-direct "abs32")
      (test.assert-i64-eq (form o r-gotpcrel) bind.form-got "GOTPCREL")
      (test.assert-i64-eq (form o r-rex-gotpcrelx) bind.form-got "no lea"))
    (for [o (iterator.range 0 3)]
      (when
        (!= o 1)
        (assert-rejected
          (check o r-pc32)
          "against an absolute symbol is disallowed"
          "PC32")
        (assert-rejected
          (check o r-plt32)
          "against an absolute symbol is disallowed"
          "PLT32")))
    (test.assert-i64-eq (form 1 r-pc32) bind.form-direct "exec PC32")
    (test.assert-i64-eq (form 1 r-plt32) bind.form-direct "exec PLT32")))

;; Linker boundary symbols are definitions of this link: a PIE reaches them
;; directly and never imports or exports them.
(test
  dynamic-binding-linker-boundaries
  (for [o (iterator.range 0 3)]
    (let
      [g : graph.Graph (graph.new)]
      [text : i64 (section! (&mut g) ".text" input.code)]
      [start : i64
        (symbol! (&mut g) "__init_array_start" (input.array-first 1) false 0 0)]
      [rows : i64 (symbol! (&mut g) "__start_rows" input.first-row false 0 2)]
      [providers : (__tl_dyn-array bind.Provider)
        (__tl_make-array bind.Provider 0)]
      [pol : bind.Policy (policy o)]
      (ref! (&mut g) text start r-pc32)
      (ref! (&mut g) text rows r-pc32)
      (graph.resolve-winners! (&mut g))
      (match (plan-of (& g) (& pol) (& providers))
        [(Ok p)
          (test.assert-i64-eq
            (bind.class-of (& p) start)
            bind.local-final
            "boundary local")
          (test.assert-false (bind.dynsym? (& p) start) "not exported")
          (test.assert-false (bind.dynsym? (& p) rows) "rows not exported")
          (test.assert-i64-eq
            (bind.edge-form (& p) 0)
            bind.form-direct
            "direct")]
        [(Err why) (test.assert-owned-string-eq why "" "boundary plan")]))))

;; A thread-local (STT_TLS) symbol.
(define (tls!
  [g : (&mut graph.Graph)]
  [name : (& str)]
  [section : i64]
  [global : bool]) : i64
  (let
    [index : i64 g.symbols.len]
    (match (graph.add-symbol!
      g
      (graph.LinkSymbol
        (string.copy name)
        section
        4
        global
        false
        true
        false
        (bit-or
          (if global
            16
            0)
          6)
        0
        4))
      [(Ok) unit]
      [(Err why) (test.assert-owned-string-eq why "" "add TLS symbol")])
    index))

(define (edge-at!
  [g : (&mut graph.Graph)]
  [section : i64]
  [offset : i64]
  [symbol : i64]
  [kind : i64]) : unit
  (graph.add-edge! g section (graph.LinkEdge symbol offset kind -4 -1)))

;; TLS models (#11280), edges in this order: TLSGD `tv` (0) with its
;; `__tls_get_addr` call 8 bytes on (1), GOTTPOFF `tv` (2), TLSLD `tl` (3) with
;; its call 5 bytes on (4), DTPOFF32 `tl` (5), TLSGD of the DSO-provided `ti`
;; with its call (6, 7) and GOTTPOFF `ti` (8).
(define (tls-plan [o : i64] [extra : i64]) : bind.PlanResult
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code)]
    [tdata : i64 (section! (&mut g) ".tdata" input.tdata)]
    [tv : i64 (tls! (&mut g) "tv" tdata true)]
    [tl : i64 (tls! (&mut g) "tl" tdata false)]
    [ti : i64 (tls! (&mut g) "ti" graph.undefined true)]
    [get : i64 (symbol! (&mut g) "__tls_get_addr" graph.undefined false 2 0)]
    [providers : (__tl_dyn-array bind.Provider)
      (__tl_make-array
        (provider "ti" bind.provider-tls 4 false)
        (provider "__tls_get_addr" bind.provider-function 0 false))]
    [pol : bind.Policy (policy o)]
    (edge-at! (&mut g) text 4 tv 19)
    (edge-at! (&mut g) text 12 get r-plt32)
    (edge-at! (&mut g) text 19 tv 22)
    (edge-at! (&mut g) text 27 tl 20)
    (edge-at! (&mut g) text 32 get r-plt32)
    (edge-at! (&mut g) text 40 tl 21)
    (edge-at! (&mut g) text 50 ti 19)
    (edge-at! (&mut g) text 58 get r-plt32)
    (edge-at! (&mut g) text 66 ti 22)
    (when (> extra 0) (edge-at! (&mut g) text 44 tl extra))
    (graph.resolve-winners! (&mut g))
    (plan-of (& g) (& pol) (& providers))))

(define (assert-forms
  [p : (& bind.Plan)]
  [forms : (& (Slice i64))]
  [label : (& str)]) : unit
  (for [e (iterator.range 0 (length forms))]
    (test.assert-owned-string-eq
      (bind.form-name (bind.edge-form p e))
      (bind.form-name (array-ref forms e))
      (cat.str-cat (string.copy label) " edge " (string.int->string e)))))

;; A PIE relaxes toward local-exec: its own variables' sequences to tls-le,
;; with the `__tls_get_addr` calls gone, and an imported variable's to
;; initial-exec. A DSO keeps general- and local-dynamic access, where
;; local-exec and TLS descriptors are refused.
(test
  dynamic-binding-tls-models
  (match (tls-plan 0 0)
    [(Ok p)
      (assert-forms
        (& p)
        (&
          (array
            bind.form-tls-le
            bind.form-none
            bind.form-tls-le
            bind.form-tls-le
            bind.form-none
            bind.form-tls-le
            bind.form-tls-ie
            bind.form-none
            bind.form-tls-ie))
        "PIE")
      ;; Symbol 3: the relaxed calls leave `__tls_get_addr` unreferenced.
      (test.assert-false (bind.dynsym? (& p) 3) "no __tls_get_addr import")
      (test.assert-true (bind.dynsym? (& p) 2) "imported `ti` in .dynsym")]
    [(Err why) (test.assert-owned-string-eq why "" "PIE TLS plan")])
  (match (tls-plan 2 0)
    [(Ok p)
      (assert-forms
        (& p)
        (&
          (array
            bind.form-tls-gd
            bind.form-plt
            bind.form-tls-ie
            bind.form-tls-ld
            bind.form-plt
            bind.form-tls-dtpoff
            bind.form-tls-gd
            bind.form-plt
            bind.form-tls-ie))
        "DSO")]
    [(Err why) (test.assert-owned-string-eq why "" "DSO TLS plan")])
  (assert-rejected
    (tls-plan 2 r-tpoff32)
    "local-exec TLS access in a shared object; recompile with -fPIC"
    "TPOFF32 in a DSO")
  (assert-rejected
    (tls-plan 2 36)
    "TLS descriptors (-mtls-dialect=gnu2) are not supported"
    "TLSDESC in a DSO"))

;; Review of #11280: a TLSGD sequence whose call names another function is
;; not the general-dynamic sequence, so an executable refuses to relax it
;; rather than rewrite bytes that call would then patch.
(test
  dynamic-binding-tls-sequence-needs-its-call
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code)]
    [tdata : i64 (section! (&mut g) ".tdata" input.tdata)]
    [tv : i64 (tls! (&mut g) "tv" tdata true)]
    [other : i64 (symbol! (&mut g) "other" text false 2 0)]
    [providers : (__tl_dyn-array bind.Provider)
      (__tl_make-array bind.Provider 0)]
    [pol : bind.Policy (policy 0)]
    (edge-at! (&mut g) text 4 tv 19)
    (edge-at! (&mut g) text 12 other r-plt32)
    (graph.resolve-winners! (&mut g))
    (assert-rejected
      (plan-of (& g) (& pol) (& providers))
      "TLS sequence without its __tls_get_addr call cannot be relaxed"
      "TLSGD followed by another call")))