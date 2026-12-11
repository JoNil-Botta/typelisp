;; DLL export policy (#7125) and PE export directory (#7126) conformance,
;; discovered by inline-test CI. Hermetic: directories are placed in a
;; synthetic PE32+ image here, and the end-to-end link with its checked-in
;; llvm-readobj view is tests/integration/linker_pe/export_cases.tl.
(import linker_coff_directive_reader as drectve)
(import linker_gc_core as gc)
(import linker_pe_def_reader as def)
(import linker_pe_export_policy as policy)
(import linker_pe_exports as ex)
(import linker_pe_exports_test_dump as dump)
(import linker_pe_layout as layout)
(import linker_pe_verify as verify)
(import linker_pe_input as input)
(import linker_static_graph as graph)
(import stdlib.byte_buf as buf)
(import stdlib.byte_le as le)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.test)
(import stdlib.vector)
(import (vector.vector policy.PackageExport core) as packages)
(import (vector.vector drectve.CoffDirectiveRecord core) as records)

(define (def-file [text : (& str)]) : def.DefFile
  (let
    [data (buf.to-array (buf.from-string (string.copy text)))]
    (match (def.read "x.def" (& data) (& (def.default-limits)))
      [(Ok file) file]
      [(Err e)
        (test.assert-true false (string.copy (& e.message)))
        (def.empty "")])))

(define (directive [payload : (& str)] [start : i64]) : drectve.CoffDirectiveRecord
  (drectve.CoffDirectiveRecord
    "a.obj"
    4
    start
    (+ start 8 (string.string-length payload))
    (cat.str-cat "/EXPORT:" (string.copy payload))
    (drectve.CoffDirective.Export (string.copy payload))))

(define (with-def [dll : (& str)] [text : (& str)]) : policy.ExportSources
  (let
    [s (policy.sources (string.copy dll))]
    (set! s.has-def true)
    (set! s.def (def-file text))
    s))

(define (add-directive! [s : (&mut policy.ExportSources)] [payload : (& str)]) : unit
  (records.push-ref!
    (&mut s.directives)
    (directive payload (* s.directives.len 100))))

(define (normalized [s : (& policy.ExportSources)] [origins? : bool]) : String
  (match (policy.normalize s (& (policy.default-limits)))
    [(Ok table) (dump.dump (& table) origins?)]
    [(Err diags) (cat.str-cat "error: " (ex.messages (& diags)))]))

(define (table-of [s : (& policy.ExportSources)]) : ex.ExportTable
  (match (policy.normalize s (& (policy.default-limits)))
    [(Ok table) table]
    [(Err diags)
      (test.assert-true false (ex.messages (& diags)))
      (ex.empty)]))

(define (expect [s : policy.ExportSources] [text : (& str)] [what : String]) : unit
  (test.assert-string-eq (& (normalized (& s) false)) text what))

(define (expect-error
  [s : policy.ExportSources]
  [text : (& str)]
  [what : String]) : unit
  (test.assert-string-eq
    (& (normalized (& s) false))
    (& (cat.str-cat "error: " (string.copy text)))
    what))

(define (merge-tests) : unit
  ;; A .def file and the equivalent /EXPORT directives give the same table.
  (let
    [from-def
      (with-def
        "eq"
        "EXPORTS\n  f\n  g = f @5\n  h @7 NONAME\n  d @3 DATA\n  fw = other.thing\n  fo = other.#9\n")]
    [from-directives (policy.sources "eq")]
    (add-directive! (&mut from-directives) "f")
    (add-directive! (&mut from-directives) "g=f,@5")
    (add-directive! (&mut from-directives) "h,@7,NONAME")
    (add-directive! (&mut from-directives) "d,@3,DATA")
    (add-directive! (&mut from-directives) "fw=other.thing")
    (add-directive! (&mut from-directives) "fo=other.#9")
    (test.assert-string-eq
      (& (normalized (& from-def) false))
      "dll eq.dll\n@1 f unspecified local `f`\n@2 fo code forward `other.#9`\n@3 d data local `d`\n@4 fw code forward `other.thing`\n@5 g unspecified local `f`\n@7 h NONAME unspecified local `h`\n"
      ".def table")
    (test.assert-string-eq
      (& (normalized (& from-directives) false))
      (& (normalized (& from-def) false))
      ".def and /EXPORT normalize to one table"))
  ;; Compatible partial declarations coalesce and keep every origin.
  (let
    [s (with-def "lib.dll" "EXPORTS\n  foo = _tl_foo @3\n")]
    (packages.push-ref!
      (&mut s.package)
      (policy.PackageExport "foo" "_tl_foo" ex.code-kind "pkg/ffi.tl" 7 2))
    (add-directive! (&mut s) "foo=_tl_foo")
    (test.assert-string-eq
      (& (normalized (& s) true))
      "dll lib.dll\n@3 foo code local `_tl_foo`\n  from pkg/ffi.tl:7:2 (package C ABI)\n  from x.def:2:3\n  from a.obj: section 4 .drectve bytes 0..19\n"
      "coalesced origins in canonical order"))
  ;; Each conflicting field is one diagnostic naming every origin and value.
  (let
    [s (with-def "lib" "EXPORTS\n  foo @1\n")]
    (add-directive! (&mut s) "foo,@2")
    (expect-error
      s
      "export \"foo\": conflicting ordinal: @1 (x.def:2:3) @2 (a.obj: section 4 .drectve bytes 0..14)"
      "ordinal conflict"))
  (let
    [s (with-def "lib" "EXPORTS\n  foo = a\n")]
    (add-directive! (&mut s) "foo=b")
    (expect-error
      s
      "export \"foo\": conflicting target: (x.def:2:3) (a.obj: section 4 .drectve bytes 0..13)"
      "target conflict"))
  ;; An unwritten NONAME or PRIVATE is no constraint: a dllexport /EXPORT
  ;; coalesces with a NONAME .def entry.
  (let
    [s (with-def "lib" "EXPORTS\n  foo @3 NONAME\n")]
    (add-directive! (&mut s) "foo")
    (add-directive! (&mut s) "foo,@3")
    (expect
      s
      "dll lib.dll\n@3 foo NONAME unspecified local `foo`\n"
      "NONAME coalesces with an unmarked /EXPORT"))
  (let
    [s (with-def "lib" "EXPORTS\n  foo PRIVATE\n")]
    (add-directive! (&mut s) "foo")
    (expect
      s
      "dll lib.dll\n@1 foo PRIVATE unspecified local `foo`\n"
      "PRIVATE coalesces with an unmarked /EXPORT"))
  (let
    [s (with-def "lib" "EXPORTS\n  foo @1 NONAME\n")]
    (add-directive! (&mut s) "foo,@2")
    (expect-error
      s
      "export \"foo\": conflicting ordinal: @1 (x.def:2:3) @2 (a.obj: section 4 .drectve bytes 0..14)"
      "NONAME does not hide an ordinal conflict"))
  (let
    [s (with-def "lib" "EXPORTS\n  foo DATA\n")]
    (packages.push-ref!
      (&mut s.package)
      (policy.PackageExport "foo" "foo" ex.code-kind "pkg/ffi.tl" 1 1))
    (expect-error
      s
      "export \"foo\": conflicting kind: code (pkg/ffi.tl:1:1 (package C ABI)) data (x.def:2:3)"
      "kind conflict"))
  (let
    [s (with-def "lib" "EXPORTS\n  foo DATA\n")]
    (packages.push-ref!
      (&mut s.package)
      (policy.PackageExport "foo" "foo" ex.const-kind "pkg/ffi.tl" 1 1))
    (expect
      s
      "dll lib.dll\n@1 foo const local `foo`\n"
      "DATA accepts package const data"))
  ;; Diagnostics aggregate in public-name order, independent of input order.
  (let
    [s (with-def "lib" "EXPORTS\n  zed @1\n  abc = x\n")]
    (add-directive! (&mut s) "zed,@2")
    (add-directive! (&mut s) "abc=y")
    (expect-error
      s
      "export \"abc\": conflicting target: (x.def:3:3) (a.obj: section 4 .drectve bytes 100..113)\nexport \"zed\": conflicting ordinal: @1 (x.def:2:3) @2 (a.obj: section 4 .drectve bytes 0..14)"
      "aggregated diagnostics"))
  ;; :export-symbol and other link-visible globals are not sources: only the
  ;; declared names appear.
  (expect
    (with-def "lib" "EXPORTS\n  only\n")
    "dll lib.dll\n@1 only unspecified local `only`\n"
    "explicit sources only")
  ;; Only a written right-hand side can forward: a dotted public name alone is
  ;; a local symbol of that name.
  (expect
    (with-def "lib" "EXPORTS\n  ns.f\n")
    "dll lib.dll\n@1 ns.f unspecified local `ns.f`\n"
    "dotted .def name stays local")
  (let
    [s (policy.sources "lib")]
    (add-directive! (&mut s) "ns.f,DATA")
    (expect
      s
      "dll lib.dll\n@1 ns.f data local `ns.f`\n"
      "dotted /EXPORT name stays local")))

(define (ordinal-tests) : unit
  (let
    [one
      (with-def
        "o"
        "EXPORTS\n  zeta\n  alpha @2\n  beta\n  gamma @1\n  delta\n  Zulu\n")]
    [two
      (with-def
        "o"
        "EXPORTS\n  delta\n  gamma @1\n  Zulu\n  beta\n  zeta\n  alpha @2\n")]
    [text
      "dll o.dll\n@1 gamma unspecified local `gamma`\n@2 alpha unspecified local `alpha`\n@3 Zulu unspecified local `Zulu`\n@4 beta unspecified local `beta`\n@5 delta unspecified local `delta`\n@6 zeta unspecified local `zeta`\n"]
    (expect
      one
      text
      "explicit first, then bytewise names take the lowest free ordinals")
    (expect two text "assignment is independent of declaration order"))
  (expect
    (with-def "o" "EXPORTS\n  b @1\n  a @3\n  c\n")
    "dll o.dll\n@1 b unspecified local `b`\n@2 c unspecified local `c`\n@3 a unspecified local `a`\n"
    "gaps are filled")
  (expect-error
    (with-def "o" "EXPORTS\n  a @4\n  b @4\n")
    "ordinal 4 is declared by `a` (x.def:2:3) and `b` (x.def:3:3)"
    "duplicate ordinal")
  (expect-error
    (with-def "o" "EXPORTS\n  a @0\n")
    "export `a`: ordinal 0 is outside 1..65535"
    "ordinal 0")
  (expect-error
    (with-def "o" "EXPORTS\n  a @65536\n")
    "export `a`: ordinal 65536 is outside 1..65535"
    "ordinal 65536")
  (expect
    (with-def "o" "EXPORTS\n  top @65535\n  low\n")
    "dll o.dll\n@1 low unspecified local `low`\n@65535 top unspecified local `top`\n"
    "maximum ordinal")
  (let
    [s (policy.sources "o")]
    (add-directive! (&mut s) "a,@1,NONAME")
    (expect
      s
      "dll o.dll\n@1 a NONAME unspecified local `a`\n"
      "NONAME keeps its public name")))

(define (forwarder-tests) : unit
  (expect
    (with-def
      "f"
      "EXPORTS\n  a = NTDLL.RtlAllocateHeap\n  b = api-ms-win-core-heap-l1-1-0.HeapAlloc\n  c = k.#65535\n  d = k.x.y DATA\n")
    "dll f.dll\n@1 a code forward `NTDLL.RtlAllocateHeap`\n@2 b code forward `api-ms-win-core-heap-l1-1-0.HeapAlloc`\n@3 c code forward `k.#65535`\n@4 d data forward `k.x.y`\n"
    "forwarders by name and by ordinal")
  (let
    [cases : (Array String 10)
      (array
        "a = .x\n"
        "a = x.\n"
        "a = \"..\\\\evil\"\n"
        "a = dir/k.f\n"
        "a = \"c:k.f\"\n"
        "a = k.#0\n"
        "a = k.#65536\n"
        "a = k.#01\n"
        "a = k.#x\n"
        "a = \"k.with space\"\n")]
    [messages : (Array String 10)
      (array
        "export `a`: forwarder (x.def:2:3) needs a nonempty DLL and export name around its first `.`"
        "export `a`: forwarder (x.def:2:3) needs a nonempty DLL and export name around its first `.`"
        "export `a`: forwarder (x.def:2:3) needs a nonempty DLL and export name around its first `.`"
        "export `a`: forwarder (x.def:2:3) names a path, not a DLL basename"
        "export `a`: forwarder (x.def:2:3) names a path, not a DLL basename"
        "export `a`: forwarder (x.def:2:3) has a `#ordinal` that is not a decimal 1..65535 without leading zeros"
        "export `a`: forwarder (x.def:2:3) has a `#ordinal` that is not a decimal 1..65535 without leading zeros"
        "export `a`: forwarder (x.def:2:3) has a `#ordinal` that is not a decimal 1..65535 without leading zeros"
        "export `a`: forwarder (x.def:2:3) has a `#ordinal` that is not a decimal 1..65535 without leading zeros"
        "export `a`: forwarder (x.def:2:3) is not printable ASCII")]
    (for [i (iterator.range 0 10)]
      (let
        [text (cat.str-cat "EXPORTS\n  " (string.copy (& (array-ref cases i))))]
        [result (normalized (& (with-def "f" (& text))) false)]
        (test.assert-true
          (string.contains (& result) (& (array-ref messages i)))
          (cat.str-cat "forwarder rejection: " result)))))
  ;; A package target is always a local identity, even with a dot.
  (let
    [s (policy.sources "f")]
    (packages.push-ref!
      (&mut s.package)
      (policy.PackageExport "p" "_tl_mod.p" ex.code-kind "pkg/ffi.tl" 1 1))
    (expect
      s
      "dll f.dll\n@1 p code local `_tl_mod.p`\n"
      "package targets stay local")))

(define (dll-tests) : unit
  (let
    [s (with-def "Sample" "LIBRARY sample.DLL\nEXPORTS\n  a\n")]
    (expect
      s
      "dll Sample.dll\n@1 a unspecified local `a`\n"
      "manifest and LIBRARY agree ignoring case"))
  (expect
    (with-def "" "LIBRARY lib\nEXPORTS\n  a\n")
    "dll lib.dll\n@1 a unspecified local `a`\n"
    "LIBRARY alone")
  (expect-error
    (with-def "a.dll" "LIBRARY b.dll\nEXPORTS\n  x\n")
    "DLL name `a.dll` (manifest) differs from LIBRARY `b.dll` (x.def:1:9)"
    "DLL mismatch")
  (expect-error
    (with-def "" "EXPORTS\n  x\n")
    "a DLL link needs a basename from the manifest or a LIBRARY statement"
    "no DLL name")
  (expect-error
    (with-def "dir/a.dll" "EXPORTS\n  x\n")
    "DLL name `dir/a.dll` must be a basename, not a path"
    "path DLL name")
  (expect-error
    (with-def ".dll" "EXPORTS\n  x\n")
    "DLL name `.dll` needs a stem and extension"
    "empty stem"))

(define (directive-tests) : unit
  (let
    [bad : (Array String 7)
      (array
        "foo,@1,DATA,NONAME"
        "foo,PRIVATE"
        "foo="
        "=x"
        "foo,NONAME"
        "foo,DATA,@1"
        "foo,@x")]
    [why : (Array String 7)
      (array
        "DATA must be the last field"
        "unsupported /EXPORT field `PRIVATE`; admitted are @ordinal, NONAME and DATA"
        "`=` must be followed by an internal name or forwarder"
        "missing export name"
        "NONAME must directly follow @ordinal"
        "DATA must be the last field"
        "malformed ordinal digits")]
    (for [i (iterator.range 0 7)]
      (let
        [s (policy.sources "d")]
        (add-directive! (&mut s) (& (array-ref bad i)))
        (expect-error
          s
          (&
            (cat.str-cat
              "a.obj: section 4 .drectve bytes 0.."
              (string.int->string
                (+ 8 (string.string-length (& (array-ref bad i)))))
              ": /EXPORT:"
              (string.copy (& (array-ref bad i)))
              ": "
              (string.copy (& (array-ref why i)))))
          (cat.str-cat "directive " (string.copy (& (array-ref bad i)))))))))

(define (limit-tests) : unit
  (let
    [s (with-def "l" "EXPORTS\n  a\n  b\n  c\n")]
    (match (policy.normalize (& s) (& (policy.ExportLimits 2 10 10 10 100 10)))
      [(Ok _) (test.assert-true false "source budget")]
      [(Err d)
        (test.assert-string-eq
          (& (ex.messages (& d)))
          "more than 2 export declarations"
          "source budget")])
    (match (policy.normalize (& s) (& (policy.ExportLimits 10 2 10 10 100 10)))
      [(Ok _) (test.assert-true false "export budget")]
      [(Err d)
        (test.assert-string-eq
          (& (ex.messages (& d)))
          "more than 2 exports"
          "export budget")])
    (match (policy.normalize (& s) (& (policy.ExportLimits 10 10 10 10 2 10)))
      [(Ok _) (test.assert-true false "string budget")]
      [(Err d)
        (test.assert-string-eq
          (& (ex.messages (& d)))
          "export names exceed 2 bytes"
          "string budget")])
    (match (policy.normalize (& s) (& (policy.ExportLimits 0 10 10 10 100 10)))
      [(Ok _) (test.assert-true false "limits")]
      [(Err d)
        (test.assert-string-eq
          (& (ex.messages (& d)))
          "invalid export limits"
          "limits")]))
  (let
    [s (with-def "l" "EXPORTS\n  a\n")]
    (add-directive! (&mut s) "a")
    (add-directive! (&mut s) "a")
    (match (policy.normalize (& s) (& (policy.ExportLimits 10 10 2 10 100 10)))
      [(Ok _) (test.assert-true false "origin budget")]
      [(Err d)
        (test.assert-string-eq
          (& (ex.messages (& d)))
          "export `a` has more than 2 declarations"
          "origin budget")]))
  (match (policy.normalize
    (& (with-def "l" "EXPORTS\n  abcdefghijk\n"))
    (& (policy.ExportLimits 10 10 10 10 100 10)))
    [(Ok _) (test.assert-true false "name budget")]
    [(Err d)
      (test.assert-string-eq
        (& (ex.messages (& d)))
        "export name (x.def:2:3) exceeds 10 bytes"
        "name budget")])
  ;; A forwarder's DLL basename and export name each fit the name budget.
  (let
    [fits (policy.sources "l")]
    [long-name (policy.sources "l")]
    [long-dll (policy.sources "l")]
    (add-directive! (&mut fits) "f=abcdefghij.abcdefghij")
    (add-directive! (&mut long-name) "f=k.abcdefghijk")
    (add-directive! (&mut long-dll) "f=abcdefghijk.x")
    (match (policy.normalize
      (& fits)
      (& (policy.ExportLimits 10 10 10 10 100 10)))
      [(Ok _) unit]
      [(Err d) (test.assert-true false (ex.messages (& d)))])
    (match (policy.normalize
      (& long-name)
      (& (policy.ExportLimits 10 10 10 10 100 10)))
      [(Ok _) (test.assert-true false "forwarder name budget")]
      [(Err d)
        (test.assert-string-eq
          (& (ex.messages (& d)))
          "export `f`: forwarder (a.obj: section 4 .drectve bytes 0..23) exceeds 10 bytes in its DLL basename or export name"
          "forwarder name one byte over the budget")])
    (match (policy.normalize
      (& long-dll)
      (& (policy.ExportLimits 10 10 10 10 100 10)))
      [(Ok _) (test.assert-true false "forwarder DLL budget")]
      [(Err d)
        (test.assert-string-eq
          (& (ex.messages (& d)))
          "export `f`: forwarder (a.obj: section 4 .drectve bytes 0..23) exceeds 10 bytes in its DLL basename or export name"
          "forwarder DLL one byte over the budget")]))
  ;; A local target obeys the same budget as a public name.
  (let
    [s (policy.sources "l")]
    (add-directive! (&mut s) "f=abcdefghijk")
    (match (policy.normalize (& s) (& (policy.ExportLimits 10 10 10 10 100 10)))
      [(Ok _) (test.assert-true false "local target budget")]
      [(Err d)
        (test.assert-string-eq
          (& (ex.messages (& d)))
          "export `f`: target (a.obj: section 4 .drectve bytes 0..21) exceeds 10 bytes"
          "local target one byte over the budget")]))
  ;; The forwarder error names the declaration that wrote the right-hand
  ;; side, not the first declaration of the name.
  (let
    [s (with-def "l" "EXPORTS\n  f\n")]
    (add-directive! (&mut s) "f=.bad")
    (expect-error
      s
      "export `f`: forwarder (a.obj: section 4 .drectve bytes 0..14) needs a nonempty DLL and export name around its first `.`"
      "forwarder error names the writing origin"))
  ;; Raw input in a diagnostic is cut at 64 bytes.
  (let
    [s (policy.sources "l")]
    [field (x-name 100)]
    (add-directive! (&mut s) (& (cat.str-cat "f," (string.copy (& field)))))
    (expect-error
      s
      (&
        (cat.str-cat
          "a.obj: section 4 .drectve bytes 0..110: /EXPORT:f,"
          (x-name 62)
          "…(+38 bytes): unsupported /EXPORT field `"
          (x-name 64)
          "…(+36 bytes)`; admitted are @ordinal, NONAME and DATA"))
      "long input is truncated in diagnostics"))
  (let
    [s
      (with-def
        "l"
        "EXPORTS\n  a @1\n  a2 @1\n  b @2\n  b2 @2\n  c @3\n  c2 @3\n")]
    (match (policy.normalize (& s) (& (policy.ExportLimits 10 10 10 10 100 2)))
      [(Ok _) (test.assert-true false "diagnostic cap")]
      [(Err d) (test.assert-i64-eq d.len 2 "diagnostics are capped")]))
  (match (policy.normalize
    (& (with-def "l" "EXPORTS\n  \"café\"\n"))
    (& (policy.default-limits)))
    [(Ok _) (test.assert-true false "non-ASCII name")]
    [(Err d)
      (test.assert-string-eq
        (& (ex.messages (& d)))
        "export name `café` (x.def:2:3) is not printable ASCII"
        "non-ASCII name")]))

;; A graph with code `f`, data `d`, read-only `c`, a dead `gone`, an absolute
;; `abs`, and the section-0 placeholder.
(define (section! [g : (&mut graph.Graph)] [class : i64] [live? : bool]) : i64
  (let
    [id g.sections.len]
    [s (graph.LinkSection "s" class 4 4 (__tl_make-array u8 4) -1 -1 0)]
    (if live?
      (graph.add-synthetic-section! g s (gc.Retain))
      (graph.add-section! g s))
    id))

(define (symbol! [g : (&mut graph.Graph)] [name : (& str)] [section : i64]) : unit
  (match (graph.add-symbol!
    g
    (graph.LinkSymbol (string.copy name) section 0 true false false false 0 0 0))
    [(Ok) unit]
    [(Err why) (test.assert-true false why)]))

(define (bind-graph) : graph.Graph
  (let
    [g (graph.new)]
    (section! (&mut g) 0 false)
    (let
      [code (section! (&mut g) input.code true)]
      [data (section! (&mut g) input.data true)]
      [rodata (section! (&mut g) input.rodata true)]
      [dead (section! (&mut g) input.code false)]
      (symbol! (&mut g) "f" code)
      (symbol! (&mut g) "d" data)
      (symbol! (&mut g) "c" rodata)
      (symbol! (&mut g) "gone" dead)
      (symbol! (&mut g) "abs" graph.absolute))
    g))

(define (bound [s : policy.ExportSources]) : String
  (let
    [g (bind-graph)]
    [table (table-of (& s))]
    (match (ex.bind! (&mut g) (&mut table))
      [(Ok) (dump.dump (& table) false)]
      [(Err why) (cat.str-cat "error: " why)])))

(define (bind-tests) : unit
  (let
    [s (with-def "b" "EXPORTS\n  f\n  d\n  dd = d DATA\n  c\n  fw = k.x\n")]
    (packages.push-ref!
      (&mut s.package)
      (policy.PackageExport "cc" "c" ex.const-kind "pkg/ffi.tl" 1 1))
    (test.assert-string-eq
      (& (bound s))
      "dll b.dll\n@1 c data local `c`\n@2 cc const local `c`\n@3 d data local `d`\n@4 dd data local `d`\n@5 f code local `f`\n@6 fw code forward `k.x`\n"
      "kinds resolve from targets")
    (test.assert-string-eq
      (&
        (bound
          (with-def
            "b"
            "EXPORTS\n  f DATA\n  x = d\n  y = gone\n  z = abs\n  w = nowhere\n")))
      "error: export `f` (x.def:2:3): data export target `f` is code\nexport `w` (x.def:6:3): target `nowhere` is not defined in a selected section\nexport `y` (x.def:4:3): target `gone` is not defined in a selected section\nexport `z` (x.def:5:3): target `abs` is an absolute symbol"
      "missing, dead, absolute and wrong-kind targets")
    (let
      [p (policy.sources "b")]
      (packages.push-ref!
        (&mut p.package)
        (policy.PackageExport "pf" "d" ex.code-kind "pkg/ffi.tl" 2 1))
      (packages.push-ref!
        (&mut p.package)
        (policy.PackageExport "pc" "d" ex.const-kind "pkg/ffi.tl" 3 1))
      (test.assert-string-eq
        (& (bound p))
        "error: export `pc` (pkg/ffi.tl:3:1 (package C ABI)): const export target `d` is not read-only data\nexport `pf` (pkg/ffi.tl:2:1 (package C ABI)): code export target `d` is data"
        "package kinds are checked against targets"))))

;; ---------------------------------------------------------------------------
;; Directories in a synthetic image: .text at 0x1000, .data at 0x2000 and
;; .rdata at 0x3000 holding `c` and then the directory at 0x3100.
(define dir-rva : i64
  0x3100)

(define (rva-of [name : (& str)]) : i64
  (cond
    [(string.eq name "f") 0x1000]
    [(string.eq name "g") 0x1010]
    [(string.eq name "d") 0x2000]
    [(string.eq name "c") 0x3000]
    [else 0x1020]))

(define (kind-of [name : (& str)]) : i64
  (cond
    [(string.eq name "d") ex.data-kind]
    [(string.eq name "c") ex.const-kind]
    [else ex.code-kind]))

(define (align [n : i64] [a : i64]) : i64
  (* (/ (+ n (- a 1)) a) a))

(define (section-header!
  [out : (&mut (__tl_dyn-array u8))]
  [index : i64]
  [name : (& str)]
  [rva : i64]
  [size : i64]
  [file : i64]
  [raw : i64]
  [flags : i64]) : unit
  (let
    [at (+ 328 (* 40 index))]
    (for [i (iterator.range 0 (string.string-length name))]
      (set!
        (array-ref (deref out) (+ at i))
        (cast (string.string-ref name i) : u8)))
    (le.set-u32! out (+ at 8) size)
    (le.set-u32! out (+ at 12) rva)
    (le.set-u32! out (+ at 16) raw)
    (le.set-u32! out (+ at 20) file)
    (le.set-u32! out (+ at 36) flags)))

;; The image holding `d` relocated at `dir-rva`, its data directory claiming
;; `claim` bytes.
(define (image-of [d : (& d ex.Directory)] [claim : i64]) : (__tl_dyn-array u8)
  (let
    [size (array-length d.bytes)]
    [rdata (+ 0x100 size)]
    [raw (align rdata 0x200)]
    [out (__tl_make-array u8 (+ 0x800 raw))]
    [bytes (__tl_make-array u8 size)]
    (for [i (iterator.range 0 size)]
      (set! (array-ref bytes i) (array-ref d.bytes i)))
    (for [f (& d.fixups)]
      (le.set-u32!
        (&mut bytes)
        f.offset
        (+
          (le.read-u32 (& bytes) f.offset)
          (if (= (string.string-length (& f.symbol)) 0)
            dir-rva
            (rva-of (& f.symbol))))))
    (le.set-u16! (&mut out) 0 0x5a4d)
    (le.set-u32! (&mut out) 60 64)
    (le.set-u32! (&mut out) 64 0x4550)
    (le.set-u16! (&mut out) 68 0x8664)
    (le.set-u16! (&mut out) 70 3)
    (le.set-u16! (&mut out) 84 240)
    (le.set-u16! (&mut out) 86 0x2022)
    (le.set-u16! (&mut out) 88 0x20b)
    (le.set-u32! (&mut out) 196 16)
    (when
      (> size 0)
      (le.set-u32! (&mut out) 200 dir-rva)
      (le.set-u32! (&mut out) 204 claim))
    (section-header! (&mut out) 0 ".text" 0x1000 0x100 0x400 0x200 0x60000020)
    (section-header! (&mut out) 1 ".data" 0x2000 0x100 0x600 0x200 0xc0000040)
    (section-header! (&mut out) 2 ".rdata" 0x3000 rdata 0x800 raw 0x40000040)
    (for [i (iterator.range 0 size)]
      (set! (array-ref out (+ 0x900 i)) (array-ref bytes i)))
    out))

(define (directory-of [table : (& ex.ExportTable)]) : ex.Directory
  (match (ex.serialize table)
    [(Ok d) d]
    [(Err why)
      (test.assert-true false why)
      (ex.no-directory)]))

(define (expected-of [table : (& t ex.ExportTable)] [size : i64]) : ex.ImageExports
  (let
    [rows (__tl_make-array ex.Expected table.exports.len)]
    (for [i (iterator.range 0 table.exports.len)]
      (let
        [e : (& t ex.Export) (& (array-ref table.exports.slots i))]
        (set!
          (array-ref rows i)
          (match (& e.target)
            [(Local name)
              (ex.Expected
                e.row.ordinal
                (string.copy (& e.row.emitted-name))
                ""
                (rva-of name)
                (kind-of name))]
            [(Forward dll name ordinal)
              (ex.Expected
                e.row.ordinal
                (string.copy (& e.row.emitted-name))
                (ex.forward-text dll name ordinal)
                0
                ex.code-kind)]))))
    (ex.expected-image true (string.copy (& table.dll)) dir-rva size rows)))

(define (view-dump [image : (& (__tl_dyn-array u8))]) : String
  (match (dump.read-view image)
    [(Ok view) (dump.readobj-dump (& view))]
    [(Err why) (cat.str-cat "error: " why)]))

;; The synthetic image's three section headers as the verifier's class spans.
(define (spans-of [image : (& (__tl_dyn-array u8))]) : (Array layout.Span 12)
  (let
    [ss (layout.spans)]
    [classes : (Array i64 3) (array input.code input.data input.rodata)]
    (for [i (iterator.range 0 3)]
      (let
        [at (+ 328 (* 40 i))]
        (set!
          (array-ref ss (array-ref classes i))
          (layout.Span
            (le.read-u32 image (+ at 8))
            (le.read-u32 image (+ at 12))
            (le.read-u32 image (+ at 20))
            (le.read-u32 image (+ at 16))
            (+ i 1)
            16))))
    ss))

(define (verified?
  [image : (& (__tl_dyn-array u8))]
  [expected : (& ex.ImageExports)]) : bool
  (match (verify.export-table image (& (spans-of image)) expected)
    [(Ok) true]
    [(Err _) false]))

(define (directory-case [def-text : (& str)] [golden : (& str)] [what : String]) : unit
  (let
    [table (table-of (& (with-def "case" def-text)))]
    [d (directory-of (& table))]
    [image (image-of (& d) (array-length d.bytes))]
    (test.assert-string-eq
      (& (view-dump (& image)))
      golden
      (string.copy (& what)))
    (test.assert-true
      (verified? (& image) (& (expected-of (& table) (array-length d.bytes))))
      (cat.str-cat what ": verifies"))))

(define (x-name [n : i64]) : String
  (let
    [out (__tl_make-array u8 n)]
    (for [i (iterator.range 0 n)]
      (set! (array-ref out i) (cast 120 : u8)))
    (buf.to-string (buf.from-array out))))

(define (header) : String
  "Format: COFF-x86-64\nArch: x86_64\nAddressSize: 64bit\n")

(define (directory-tests) : unit
  (let
    [none (directory-of (& (ex.empty)))]
    [image (image-of (& none) 0)]
    (test.assert-i64-eq
      (array-length none.bytes)
      0
      "zero exports emit no directory")
    (test.assert-string-eq
      (& (view-dump (& image)))
      (& (header))
      "zero exports")
    (test.assert-true (verified? (& image) (& (ex.none))) "zero exports verify"))
  (directory-case
    "EXPORTS\n  g\n  f\n"
    (&
      (cat.str-cat
        (header)
        "Export {\n  Ordinal: 1\n  Name: f\n  RVA: 0x1000\n}\nExport {\n  Ordinal: 2\n  Name: g\n  RVA: 0x1010\n}\n"))
    "name-only")
  (directory-case
    "EXPORTS\n  f @1 NONAME\n  g @2 NONAME\n"
    (&
      (cat.str-cat
        (header)
        "Export {\n  Ordinal: 1\n  Name: \n  RVA: 0x1000\n}\nExport {\n  Ordinal: 2\n  Name: \n  RVA: 0x1010\n}\n"))
    "ordinal-only")
  (directory-case
    "EXPORTS\n  f @3\n  alias = f\n  d DATA\n  c @7\n  fwd = k.Name\n  ord = k.#4\n"
    (&
      (cat.str-cat
        (header)
        "Export {\n  Ordinal: 1\n  Name: alias\n  RVA: 0x1000\n}\nExport {\n  Ordinal: 2\n  Name: d\n  RVA: 0x2000\n}\nExport {\n  Ordinal: 3\n  Name: f\n  RVA: 0x1000\n}\nExport {\n  Ordinal: 4\n  Name: fwd\n  ForwardedTo: k.Name\n}\nExport {\n  Ordinal: 5\n  Name: ord\n  ForwardedTo: k.#4\n}\nExport {\n  Ordinal: 6\n  Name: \n  RVA: 0x0\n}\nExport {\n  Ordinal: 7\n  Name: c\n  RVA: 0x3000\n}\n"))
    "aliases, code, data, const, forwarders and a sparse slot")
  (directory-case
    "EXPORTS\n  f @65535\n"
    (&
      (cat.str-cat
        (header)
        "Export {\n  Ordinal: 65535\n  Name: f\n  RVA: 0x1000\n}\n"))
    "maximum ordinal with a non-1 base")
  ;; Sparse 1..65535: the address table covers the whole range.
  (let
    [table (table-of (& (with-def "s" "EXPORTS\n  f @1\n  g @65535\n")))]
    [d (directory-of (& table))]
    [image (image-of (& d) (array-length d.bytes))]
    (test.assert-i64-eq d.slots 65535 "sparse address table")
    (test.assert-i64-eq d.base 1 "sparse base")
    (test.assert-true
      (verified? (& image) (& (expected-of (& table) (array-length d.bytes))))
      "sparse verifies"))
  ;; A boundary-length name and byte order: `B` < `_` < `a`.
  (let
    [long (x-name 4096)]
    [table
      (table-of
        (&
          (with-def
            "n"
            (&
              (cat.str-cat
                "EXPORTS\n  a\n  _\n  B\n  "
                (string.copy (& long))
                "\n")))))]
    [d (directory-of (& table))]
    [image (image-of (& d) (array-length d.bytes))]
    (test.assert-true
      (verified? (& image) (& (expected-of (& table) (array-length d.bytes))))
      "long names verify")
    (test.assert-string-eq
      (& (view-dump (& image)))
      (&
        (cat.str-cat
          (header)
          "Export {\n  Ordinal: 1\n  Name: B\n  RVA: 0x1020\n}\nExport {\n  Ordinal: 2\n  Name: _\n  RVA: 0x1020\n}\nExport {\n  Ordinal: 3\n  Name: a\n  RVA: 0x1020\n}\nExport {\n  Ordinal: 4\n  Name: "
          long
          "\n  RVA: 0x1020\n}\n"))
      "bytewise name order"))
  ;; Identical tables give identical bytes, whatever the declaration order.
  (let
    [one
      (directory-of
        (& (table-of (& (with-def "p" "EXPORTS\n  b\n  a @9\n  c = k.x\n")))))]
    [two
      (directory-of
        (& (table-of (& (with-def "p" "EXPORTS\n  c = k.x\n  a @9\n  b\n")))))]
    (test.assert-true
      (string.eq
        (& (buf.to-string (buf.from-array one.bytes)))
        (& (buf.to-string (buf.from-array two.bytes))))
      "deterministic directory bytes"))
  ;; Duplicates are impossible at this boundary and are rejected, not repaired.
  (let
    [table (table-of (& (with-def "p" "EXPORTS\n  a @1\n  b @2\n")))]
    (set! (array-ref table.exports.slots 1).row.ordinal 1)
    (match (ex.serialize (& table))
      [(Ok _) (test.assert-true false "duplicate ordinal serialized")]
      [(Err why)
        (test.assert-string-eq
          (& why)
          "export directory: ordinals must ascend within 1..65535"
          "duplicate ordinal")])
    (set! (array-ref table.exports.slots 1).row.ordinal 2)
    (set! (array-ref table.exports.slots 1).row.emitted-name "a")
    (match (ex.serialize (& table))
      [(Ok _) (test.assert-true false "duplicate name serialized")]
      [(Err why)
        (test.assert-string-eq
          (& why)
          "export directory: duplicate public name"
          "duplicate name")])))

;; Rewrite one directory field (`width` 2 or 4 bytes at `at` past 0x900).
(define (corrupt
  [image : (& (__tl_dyn-array u8))]
  [at : i64]
  [width : i64]
  [value : i64]) : (__tl_dyn-array u8)
  (let
    [out (__tl_make-array u8 (array-length image))]
    (for [i (iterator.range 0 (array-length image))]
      (set! (array-ref out i) (array-ref image i)))
    (if (= width 2)
      (le.set-u16! (&mut out) (+ 0x900 at) value)
      (le.set-u32! (&mut out) (+ 0x900 at) value))
    out))

(define (corruption-tests) : unit
  (let
    [table
      (table-of
        (&
          (with-def "z" "EXPORTS\n  f @2\n  g @3\n  d @4 DATA\n  fw = k.x @5\n")))]
    [d (directory-of (& table))]
    [used (- (array-length d.bytes) 0)]
    [image (image-of (& d) (array-length d.bytes))]
    [expected (expected-of (& table) (array-length d.bytes))]
    [npt (+ 40 (* 4 d.slots))]
    [ords (+ npt (* 4 d.names))]
    (test.assert-true
      (verified? (& image) (& expected))
      "pristine image verifies")
    ;; Each corruption class fails.
    (let
      [cases : (Array (Array i64 3) 17)
        (array
          (array 0 4 1)
          (array 4 4 1)
          (array 8 4 1)
          (array 12 4 0x10)
          (array 16 4 0)
          (array 16 4 65535)
          (array 20 4 70000)
          (array 24 4 9)
          (array 28 4 0x3100)
          (array 28 4 0xffffff00)
          (array 32 4 0x3100)
          (array 36 4 0xffffff00)
          (array 40 4 0x9000)
          (array 48 4 0x1020)
          (array npt 4 (+ dir-rva 40))
          (array ords 2 9)
          (array (+ ords 2) 2 1))]
      (for [i (iterator.range 0 17)]
        (let
          [c (array-ref cases i)]
          (test.assert-false
            (verified?
              (&
                (corrupt
                  (& image)
                  (array-ref c 0)
                  (array-ref c 1)
                  (array-ref c 2)))
              (& expected))
            (cat.str-cat
              "corruption class "
              (string.int->string i)
              " is rejected")))))
    ;; Swapped names break the sorted order.
    (let
      [first (le.read-u32 (& image) (+ 0x900 npt))]
      [second (le.read-u32 (& image) (+ 0x900 npt 4))]
      [swapped (corrupt (& (corrupt (& image) npt 4 second)) (+ npt 4) 4 first)]
      (test.assert-false
        (verified? (& swapped) (& expected))
        "unsorted name table"))
    ;; Every directory claim shorter than the used bytes cuts a table or a
    ;; string's terminator off.
    (let
      [last-nul (- used 1)]
      (while (= (array-ref d.bytes last-nul) (cast 0 : u8))
        (-= last-nul 1))
      (for [claim (iterator.range 0 (+ last-nul 2))]
        (test.assert-false
          (verified?
            (& (image-of (& d) claim))
            (& (expected-of (& table) claim)))
          (cat.str-cat
            "directory truncated to "
            (string.int->string claim)
            " bytes"))))
    ;; A target in a section of the wrong kind, or the wrong RVA.
    (let
      [wrong (expected-of (& table) (array-length d.bytes))]
      (set! (array-ref wrong.expected 2).kind ex.code-kind)
      (test.assert-false
        (verified? (& image) (& wrong))
        "data export expected as code"))
    (let
      [wrong (expected-of (& table) (array-length d.bytes))]
      (set! (array-ref wrong.expected 0).rva 0x1010)
      (test.assert-false (verified? (& image) (& wrong)) "wrong local RVA"))
    (let
      [renamed (expected-of (& table) (array-length d.bytes))]
      (set! renamed.name "other.dll")
      (test.assert-false (verified? (& image) (& renamed)) "wrong DLL name"))
    (let
      [all (expected-of (& table) (array-length d.bytes))]
      [rows (__tl_make-array ex.Expected 3)]
      [_
        (for [i (iterator.range 0 3)]
          (set!
            (array-ref rows i)
            (ex.Expected
              (array-ref all.expected i).ordinal
              (string.copy (& (array-ref all.expected i).name))
              (string.copy (& (array-ref all.expected i).forward))
              (array-ref all.expected i).rva
              (array-ref all.expected i).kind)))]
      [fewer
        (ex.expected-image
          true
          (string.copy (& all.name))
          dir-rva
          all.size
          rows)]
      (test.assert-false
        (verified? (& image) (& fewer))
        "an export outside the table"))))

;; tools/coff-import-lib's path: a `.def` file alone, normalized with no
;; linked graph, gives import-library rows in declaration order with policy
;; ordinals and DEF kinds.
(define (def-rows [text : (& str)]) : String
  (let
    [data (buf.to-array (buf.from-string (string.copy text)))]
    (match (policy.def-table "x.def" (& data))
      [(Err why) (cat.str-cat "error: " why)]
      [(Ok table)
        (let
          [out (cat.str-cat "dll " (string.copy (& table.dll)) "\n")]
          [rows (policy.rows (& table))]
          (for [r (& rows)]
            (set!
              out
              (cat.str-cat
                out
                "@"
                (string.int->string r.ordinal)
                " "
                (string.copy (& r.public-name))
                " `"
                (string.copy (& r.emitted-name))
                "` kind "
                (string.int->string r.kind)
                (if r.private
                  " PRIVATE\n"
                  "\n"))))
          out)])))

(define (def-table-tests) : unit
  (test.assert-string-eq
    (&
      (def-rows
        "LIBRARY x\nEXPORTS\n  e @1\n  d DATA\n  b @3 NONAME\n  c PRIVATE\n  a = e\n"))
    "dll x.dll\n@1 e `e` kind 0\n@5 d `d` kind 1\n@3 b `` kind 0\n@4 c `c` kind 0 PRIVATE\n@2 a `a` kind 0\n"
    "rows in declaration order; exports without an ordinal take the lowest unused ones in name order")
  (test.assert-string-eq
    (& (def-rows "LIBRARY x\nEXPORTS\n  c CONSTANT\n"))
    "error: x.def:3:5: CONST and CONSTANT are not admitted export attributes; mark data exports DATA, and constness comes from the resolved target's typed symbol kind"
    "CONSTANT is the reader's diagnostic")
  (test.assert-string-eq
    (& (def-rows "EXPORTS\n  f\n"))
    "error: a DLL link needs a basename from the manifest or a LIBRARY statement"
    "LIBRARY names the DLL"))

(test pe-exports-merge (merge-tests))

(test pe-exports-ordinals (ordinal-tests))

(test pe-exports-forwarders (forwarder-tests))

(test pe-exports-dll-name (dll-tests))

(test pe-exports-def-table (def-table-tests))

(test pe-exports-directives (directive-tests))

(test pe-exports-limits (limit-tests))

(test pe-exports-bind (bind-tests))

(test pe-exports-directory (directory-tests))

(test pe-exports-corruption (corruption-tests))