;; Link explanations over real ELF and COFF inputs: archive members loaded
;; and skipped, weak overrides, group and COMDAT losers, duplicates,
;; unresolved references, and section liveness. Each link runs twice and must
;; render the same bytes; a plain link records counters but no rows. Each
;; decision class also appears in the `link-trace-v1` machine trace, which is
;; byte-stable across links and reports what its limits omitted.
(import compiler_archive as archive)
(import compiler_assemble_linux_x64 as elf_asm)
(import compiler_assemble_windows_x64 as coff_asm)
(import compiler_backend_state as target)
(import compiler_object_archive as summary)
(import linker_ar_dialect_reader as ar)
(import linker_elf_object_reader as elf)
(import linker_elf_static_input as elf_input)
(import linker_explain as explain)
(import linker_explain_render as render)
(import linker_explain_trace as trace)
(import linker_gc_core as gc)
(import linker_pe_imports as imports)
(import linker_pe_input as pe_input)
(import linker_pe_resolve as pe)
(import linker_static_graph as graph)
(import stdlib.byte_buf as buf)
(import stdlib.fs)
(import stdlib.hashmap)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)
(import stdlib.vector)
(import (hashmap.hashmap String i64) as names)
(import (vector.vector pe.Library core) as libraries)

(define (assemble [format : target.CompilerBackendTarget] [text : (& str)]) : summary.Object
  (match format
    [(Windows)
      (match (coff_asm.assemble-windows-x64-object text true)
        [(Ok obj) obj]
        [(Err why) (io.panic (string.copy (& why)))])]
    [_
      (match (elf_asm.assemble-linux-x64-object text true)
        [(Ok obj) obj]
        [(Err why) (io.panic (string.copy (& why)))])]))

(define (fixture-member
  [format : target.CompilerBackendTarget]
  [name : String]
  [text : (& str)]) : summary.Member
  (summary.Member name format (assemble format text)))

(define (encode-archive
  [rows : (__tl_dyn-array summary.Member)]
  [format : target.CompilerBackendTarget]) : String
  (match (archive.encode rows format (archive.default-limits))
    [(Ok bytes) (buf.to-string bytes)]
    [(Err _) (io.panic "encode fixture archive")]))

(define (object-bytes [o : summary.Object]) : (__tl_dyn-array u8)
  (buf.to-array (buf.from-string o.bytes)))

(define (status-text [status : graph.Status]) : String
  (match status
    [(Ok) "ok"]
    [(Err why) why]))

(define elf-primary : String
  ".text
.globl main
main: call helper
call shared
call w
call missing_fn
ret
.weak w
w: ret
.section .text.shared,\"axG\",@progbits,shared,comdat
.globl shared
shared: ret
.section .text.dead,\"ax\",@progbits
dead: ret
")

(define (elf-archive) : String
  (let
    [format (target.CompilerBackendTarget.Linux)]
    (encode-archive
      (__tl_make-array
        (fixture-member
          format
          "a.o"
          ".text
.globl helper
helper: call shared
ret
.globl w
w: ret
.section .text.shared,\"axG\",@progbits,shared,comdat
.globl shared
shared: ret
")
        (fixture-member format "b.o" ".text\n.globl helper\nhelper: ret\n")
        (fixture-member format "c.o" ".text\n.globl unused\nunused: ret\n"))
      format)))

;; Resolve, mark from `main`, and check references, as the static link does.
(define (elf-link [explaining : bool] [rows : i64]) : String
  (let
    [g (elf-graph explaining)]
    (render.render (& g) rows)))

(define (elf-graph [explaining : bool]) : graph.Graph
  (let
    [g (graph.new)]
    [signatures (names.with-capacity 8)]
    [data (elf-archive)]
    (explain.set-enabled! (&mut g.explain) explaining)
    (test.assert-string-eq
      (&
        (status-text
          (elf_input.add-object!
            (&mut g)
            (&mut signatures)
            (&
              (object-bytes
                (assemble (target.CompilerBackendTarget.Linux) (& elf-primary))))
            true)))
      "ok"
      "ELF primary object admitted")
    (test.assert-string-eq
      (&
        (status-text
          (elf_input.extract! (&mut g) (&mut signatures) "demo.a" (& data) true)))
      "ok"
      "ELF archive searched")
    (graph.root!
      (&mut g)
      (array-ref g.symbols.slots (graph.global (& g) "main")).section
      (gc.Entry))
    (test.assert-string-eq
      (& (status-text (graph.mark! (&mut g))))
      "ok"
      "ELF sections marked")
    (test.assert-string-eq
      (& (status-text (graph.check-defined! (&mut g))))
      "undefined reference to missing_fn\nnote: referenced from section .text in primary object"
      "undefined reference names its input")
    (unless
      explaining
      (test.assert-i64-eq
        g.explain.records.len
        0
        "no rows while not explaining")
      (test.assert-i64-eq g.explain.names.len 0 "no names while not explaining"))
    g))

(define (trace-text [g : (& graph.Graph)] [limits : trace.Limits]) : String
  (let
    [t (trace.encode g "elf-x86_64" false limits)]
    t.text))

(define (assert-has [text : (& str)] [line : (& str)] [what : (& str)]) : unit
  (unless
    (string.contains text line)
    (io.eprint "{}\n" (string.copy text))
    (test.assert-true false (string.copy what))))

(define elf-expected : String
  "link explanation v1
archive members: considered 2, loaded 1, skipped 1
  demo.a(a.o) for `helper`: loaded
  demo.a member 2 for `helper`: skipped: symbol already defined
symbol decisions: 3
  `shared`: section group keeps the first definition and discards the copy in demo.a(a.o)
  `w`: definition in demo.a(a.o) overrides a weak or common definition in primary object
  `missing_fn`: unresolved, referenced from .text in primary object
sections: live 3, retained 0, unreached 7, discarded 1, folded 0, not allocated 14
  live .text in primary object: root: entry point
  unreached .data in primary object
  unreached .rodata in primary object
  unreached .bss in primary object
  live .text.shared in primary object: relocation from .text in primary object <- root: entry point
  unreached .text.dead in primary object
  live .text in demo.a(a.o): relocation from .text in primary object <- root: entry point
  unreached .data in demo.a(a.o)
  unreached .rodata in demo.a(a.o)
  unreached .bss in demo.a(a.o)
  discarded .text.shared in demo.a(a.o): section group loser
")

(define (assert-elf) : unit
  (let
    [text (elf-link true render.default-max-rows)]
    (test.assert-string-eq (& text) (& elf-expected) "ELF explanation")
    (test.assert-string-eq
      (& text)
      (& (elf-link true render.default-max-rows))
      "ELF explanation is stable")
    (let
      [plain (elf-link false render.default-max-rows)]
      [capped (elf-link true 1)]
      ;; Totals come from the counters, which a plain link keeps too.
      (test.assert-true
        (string.contains
          (& plain)
          "archive members: considered 2, loaded 1, skipped 1\n  ... 2 more omitted\nsymbol decisions: 3\n  ... 3 more omitted\nsections:")
        "a plain link counts decisions without rows")
      (test.assert-true
        (string.contains
          (& capped)
          "skipped 1\n  demo.a(a.o) for `helper`: loaded\n  ... 1 more omitted\nsymbol")
        "capped members report omissions")
      (test.assert-true
        (string.contains
          (& capped)
          "root: entry point\n  ... 10 more omitted\n")
        "capped sections report omissions"))))

;; A member that defines a demanded symbol and a strong duplicate of the
;; primary object's definition.
(define (assert-elf-duplicate) : unit
  (let
    [format (target.CompilerBackendTarget.Linux)]
    [g (graph.new)]
    [signatures (names.with-capacity 8)]
    [data
      (encode-archive
        (__tl_make-array
          (fixture-member
            format
            "d.o"
            ".text\n.globl need\nneed: ret\n.globl dup\ndup: ret\n"))
        format)]
    (explain.set-enabled! (&mut g.explain) true)
    (test.assert-string-eq
      (&
        (status-text
          (elf_input.add-object!
            (&mut g)
            (&mut signatures)
            (&
              (object-bytes
                (assemble
                  format
                  ".text\n.globl main\nmain: call need\nret\n.globl dup\ndup: ret\n")))
            true)))
      "ok"
      "duplicate primary admitted")
    (let
      [why
        (status-text
          (elf_input.extract! (&mut g) (&mut signatures) "dup.a" (& data) true))]
      (test.assert-true
        (match g.failure
          [(DuplicateSymbol) true]
          [_ false])
        "duplicate classified")
      (test.assert-true
        (string.contains
          (& why)
          "duplicate symbol: dup\nnote: first defined in primary object, again in dup.a(d.o)")
        "duplicate names both inputs"))
    (test.assert-true
      (string.contains
        (& (render.render (& g) render.default-max-rows))
        "  `dup`: duplicate strong definition in dup.a(d.o); first defined in primary object\n")
      "duplicate explained")
    (assert-has
      (& (trace-text (& g) (trace.default-limits)))
      "\"reason\":\"symbol/duplicate\",\"symbol\":\"dup\",\"first\":1,\"again\":11}\n"
      "duplicate traced with both definitions")
    (assert-has
      (& (trace-text (& g) (trace.default-limits)))
      "\"status\":\"failed\",\"failure\":\"duplicate-symbol\"}\n"
      "duplicate failure classified in the trace")))

(define pe-primary : String
  ".text
.globl _tl_start
_tl_start: call missing_fn
call shared
call helper
ret
.section .text$s,\"xr\",discard,shared
.globl shared
shared: ret
.section .text$d,\"xr\",discard,dead_fn
.globl dead_fn
dead_fn: ret
")

(define (pe-link) : String
  (let
    [g (pe-graph)]
    (render.render (& g) render.default-max-rows)))

(define (pe-graph) : graph.Graph
  (let
    [format (target.CompilerBackendTarget.Windows)]
    [g (graph.new)]
    [libs (pe.new)]
    [state (imports.new)]
    [inspect (pe.inspection false)]
    [path "demo.lib"]
    [data
      (encode-archive
        (__tl_make-array
          (fixture-member
            format
            "x.obj"
            ".text
.globl helper
helper: ret
.section .text$s,\"xr\",discard,shared
.globl shared
shared: ret
")
          (fixture-member format "y.obj" ".text\n.globl other\nother: ret\n"))
        format)]
    (explain.set-enabled! (&mut g.explain) true)
    (graph.add-section!
      (&mut g)
      (graph.LinkSection "" 0 1 0 (__tl_make-array u8 0) -1 -1 0))
    (test.assert-string-eq
      (&
        (status-text
          (pe.admit!
            (&mut g)
            (&mut libs.keys)
            (& libs.paths)
            (&mut inspect)
            (pe_input.primary)
            (object-bytes (assemble format (& pe-primary))))))
      "ok"
      "COFF primary admitted")
    (test.assert-string-eq
      (& (status-text (pe.index! (&mut libs) (& path) (& data))))
      "ok"
      "COFF archive indexed")
    (libraries.push-ref!
      (&mut libs.files)
      (pe.Library path (string.copy (& data))))
    (test.assert-string-eq
      (&
        (status-text
          (pe.select! (&mut g) (&mut libs) (&mut state) (&mut inspect))))
      "unresolved external: missing_fn"
      "unresolved COFF reference stops resolution")
    g))

;; A reference the freestanding import profile resolves.
(define (pe-builtin-graph) : graph.Graph
  (let
    [format (target.CompilerBackendTarget.Windows)]
    [g (graph.new)]
    [libs (pe.new)]
    [state (imports.new)]
    [inspect (pe.inspection false)]
    (explain.set-enabled! (&mut g.explain) true)
    (graph.add-section!
      (&mut g)
      (graph.LinkSection "" 0 1 0 (__tl_make-array u8 0) -1 -1 0))
    (test.assert-string-eq
      (&
        (status-text
          (pe.admit!
            (&mut g)
            (&mut libs.keys)
            (& libs.paths)
            (&mut inspect)
            (pe_input.primary)
            (object-bytes
              (assemble
                format
                ".text\n.globl _tl_start\n_tl_start: call CloseHandle\nret\n")))))
      "ok"
      "builtin primary admitted")
    (test.assert-string-eq
      (&
        (status-text
          (pe.select! (&mut g) (&mut libs) (&mut state) (&mut inspect))))
      "ok"
      "builtin import resolves")
    g))

(define pe-expected : String
  "link explanation v1
archive members: considered 1, loaded 1, skipped 0
  demo.lib member 2 for `helper`: loaded
symbol decisions: 2
  `shared`: COMDAT selection keeps .text$s in primary object and discards .text$s in demo.lib member 2
  `missing_fn`: unresolved, referenced from .text in primary object
sections: live 7, retained 0, unreached 2, discarded 1, folded 0, not allocated 0
  unreached (unnamed) in linker-generated input
  live .text in primary object: root: entry point
  live .data in primary object: root: forced
  live .bss in primary object: root: forced
  live .text$s in primary object: relocation from .text in primary object <- root: entry point
  unreached .text$d in primary object
  live .text in demo.lib member 2: root: forced
  live .data in demo.lib member 2: root: forced
  live .bss in demo.lib member 2: root: forced
  discarded .text$s in demo.lib member 2: COMDAT selection loser
")

(define (assert-pe) : unit
  (let
    [text (pe-link)]
    (test.assert-string-eq (& text) (& pe-expected) "COFF explanation")
    (test.assert-string-eq (& text) (& (pe-link)) "COFF explanation is stable")
    (let
      [g (pe-graph)]
      [again (pe-graph)]
      [machine (trace.encode (& g) "pe-x86_64" false (trace.default-limits))]
      [repeat (trace.encode (& again) "pe-x86_64" false (trace.default-limits))]
      (test.assert-string-eq
        (& machine.text)
        (& repeat.text)
        "COFF trace is byte-stable")
      (assert-has
        (& machine.text)
        "{\"seq\":2,\"kind\":\"input\",\"input\":1,\"label\":\"demo.lib member 2\",\"first_section\":6,\"past_section\":10}\n{\"seq\":3,\"kind\":\"decision\",\"reason\":\"symbol/comdat-loser\",\"symbol\":\"shared\",\"winner\":4,\"loser\":9}\n{\"seq\":4,\"kind\":\"decision\",\"reason\":\"archive/loaded\",\"symbol\":\"helper\",\"archive\":\"demo.lib\",\"member\":2,\"input\":1}\n{\"seq\":5,\"kind\":\"decision\",\"reason\":\"symbol/unresolved\",\"symbol\":\"missing_fn\",\"referenced_from\":1}\n"
        "COFF decisions traced")
      (assert-has
        (& machine.text)
        "\"outcome\":\"live\",\"reason\":\"gc/root/forced\"}\n"
        "COFF forced root traced")
      (assert-has
        (& machine.text)
        "\"outcome\":\"discarded\",\"reason\":\"gc/discard/comdat-loser\"}\n"
        "COFF COMDAT loser section traced")
      ;; The unresolved import records its kind, as an ELF undefined
      ;; reference does.
      (assert-has
        (& machine.text)
        "{\"seq\":17,\"kind\":\"status\",\"status\":\"failed\",\"failure\":\"undefined-symbol\"}\n"
        "COFF failure traced"))
    (let
      [g (pe-builtin-graph)]
      [machine (trace.encode (& g) "pe-x86_64" true (trace.default-limits))]
      (assert-has
        (& machine.text)
        "{\"seq\":2,\"kind\":\"decision\",\"reason\":\"symbol/builtin\",\"symbol\":\"CloseHandle\",\"referenced_from\":1}\n"
        "built-in import traced")
      (assert-has
        (& machine.text)
        "{\"seq\":8,\"kind\":\"status\",\"status\":\"success\"}\n"
        "successful link traced")
      (assert-has
        (& (render.render (& g) render.default-max-rows))
        "symbol decisions: 1\n  `CloseHandle`: resolved by a built-in import for .text in primary object\n"
        "built-in import explained"))))

;; The ELF fixture's trace: byte-stable, one record per decision and section,
;; and counters equal to a plain link's.
(define (assert-elf-trace) : unit
  (let
    [g (elf-graph true)]
    [plain (elf-graph false)]
    [text (trace-text (& g) (trace.default-limits))]
    (assert-has
      (& text)
      "{\"seq\":0,\"kind\":\"header\",\"schema\":\"link-trace-v1\",\"target\":\"elf-x86_64\",\"max_events\":1048576,\"max_bytes\":268435456}\n{\"seq\":1,\"kind\":\"input\",\"input\":0,\"label\":\"primary object\",\"first_section\":0,\"past_section\":13}\n{\"seq\":2,\"kind\":\"input\",\"input\":1,\"label\":\"demo.a(a.o)\",\"first_section\":13,\"past_section\":25}\n"
      "trace header and inputs")
    (assert-has
      (& text)
      "{\"seq\":3,\"kind\":\"decision\",\"reason\":\"symbol/group-loser\",\"symbol\":\"shared\",\"loser\":13}\n{\"seq\":4,\"kind\":\"decision\",\"reason\":\"symbol/overrides\",\"symbol\":\"w\",\"winner\":15,\"loser\":2}\n{\"seq\":5,\"kind\":\"decision\",\"reason\":\"archive/loaded\",\"symbol\":\"helper\",\"archive\":\"demo.a\",\"member\":1,\"input\":1}\n{\"seq\":6,\"kind\":\"decision\",\"reason\":\"archive/already-satisfied\",\"symbol\":\"helper\",\"archive\":\"demo.a\",\"member\":2}\n{\"seq\":7,\"kind\":\"decision\",\"reason\":\"symbol/unresolved\",\"symbol\":\"missing_fn\",\"referenced_from\":2}\n"
      "decisions traced in commit order")
    (assert-has
      (& text)
      "{\"seq\":10,\"kind\":\"section\",\"section\":2,\"name\":\".text\",\"input\":0,\"outcome\":\"live\",\"reason\":\"gc/root/entry\"}\n{\"seq\":11,\"kind\":\"section\",\"section\":3,\"name\":\".data\",\"input\":0,\"outcome\":\"unreached\",\"reason\":\"gc/none\"}\n"
      "root and unreached sections traced")
    (assert-has
      (& text)
      "{\"seq\":23,\"kind\":\"section\",\"section\":15,\"name\":\".text\",\"input\":1,\"outcome\":\"live\",\"reason\":\"gc/edge/relocation\",\"witness_section\":2}\n"
      "live section names its witness")
    (assert-has
      (& text)
      "{\"seq\":27,\"kind\":\"section\",\"section\":19,\"name\":\".text.shared\",\"input\":1,\"outcome\":\"discarded\",\"reason\":\"gc/discard/group-loser\"}\n"
      "group loser section traced")
    (assert-has
      (& text)
      "\"trace/records\":33,\"trace/bytes\":3836,\"trace/omitted\":0}\n{\"seq\":34,\"kind\":\"status\",\"status\":\"failed\",\"failure\":\"undefined-symbol\"}\n"
      "trace ends with counters and status")
    ;; Limits keep a prefix and say what they left out; the footer stays. The
    ;; header and both inputs are exactly 300 bytes.
    (let
      [events
        (trace.encode (& g) "elf-x86_64" false (trace.Limits 4 268435456))]
      [bytes (trace.encode (& g) "elf-x86_64" false (trace.Limits 1048576 300))]
      (test.assert-i64-eq events.omitted 29 "event limit omits the rest")
      (assert-has
        (& events.text)
        "\"symbol/group-loser\",\"symbol\":\"shared\",\"loser\":13}\n{\"seq\":4,\"kind\":\"truncated\",\"observed\":32,\"omitted\":29}\n{\"seq\":5,\"kind\":\"counters\","
        "event limit reported")
      (assert-has
        (& events.text)
        "\"trace/records\":5,\"trace/bytes\":"
        "truncated counters")
      (assert-has
        (& events.text)
        "\"trace/omitted\":29}\n{\"seq\":6,\"kind\":\"status\""
        "truncated trace still ends with its status")
      (test.assert-i64-eq bytes.omitted 30 "byte limit omits the rest")
      (assert-has
        (& bytes.text)
        "\"past_section\":25}\n{\"seq\":3,\"kind\":\"truncated\",\"observed\":32,\"omitted\":30}\n"
        "byte limit reported; a record that exactly fits is kept"))
    (test.assert-string-eq
      (& text)
      (& (trace-text (& (elf-graph true)) (trace.default-limits)))
      "ELF trace is byte-stable")
    (for [code (iterator.range 0 explain.code-count)]
      (test.assert-i64-eq
        (explain.count (& plain.explain) code)
        (explain.count (& g.explain) code)
        "a plain link counts the same decisions"))))

;; Already loaded, kept over a later weak definition, merged commons, a
;; member probed for a common it only declares, and a link limit.
(define (elf-classes-graph [explaining : bool] [collect : bool]) : graph.Graph
  (let
    [format (target.CompilerBackendTarget.Linux)]
    [g (graph.new)]
    [signatures (names.with-capacity 8)]
    [data
      (encode-archive
        (__tl_make-array
          (fixture-member
            format
            "m1.o"
            ".text
.globl twin_a
twin_a: ret
.globl twin_b
twin_b: ret
.weak strong
strong: ret
.comm pool,16,8
")
          (fixture-member
            format
            "m2.o"
            ".text\n.globl other\nother: ret\n.comm lonely,8,8\n"))
        format)]
    (explain.set-enabled! (&mut g.explain) explaining)
    (test.assert-string-eq
      (&
        (status-text
          (elf_input.add-object!
            (&mut g)
            (&mut signatures)
            (&
              (object-bytes
                (assemble
                  format
                  ".text
.globl main
main: call strong
call twin_a
call twin_b
ret
.globl strong
strong: ret
.comm pool,8,8
.comm lonely,8,8
")))
            true)))
      "ok"
      "classes primary admitted")
    (test.assert-string-eq
      (&
        (status-text
          (elf_input.extract! (&mut g) (&mut signatures) "cls.a" (& data) true)))
      "ok"
      "classes archive searched")
    (gc.set-enabled! (&mut g.gc) collect)
    (graph.root!
      (&mut g)
      (array-ref g.symbols.slots (graph.global (& g) "main")).section
      (gc.Entry))
    (test.assert-string-eq
      (& (status-text (graph.mark! (&mut g))))
      "ok"
      "classes sections marked")
    (graph.capacity! (&mut g) "fixture limit")
    g))

(define (assert-elf-classes) : unit
  (let
    [g (elf-classes-graph true true)]
    [plain (elf-classes-graph false true)]
    [text (trace-text (& g) (trace.default-limits))]
    [human (render.render (& g) render.default-max-rows)]
    (assert-has
      (& text)
      "{\"seq\":3,\"kind\":\"decision\",\"reason\":\"symbol/kept\",\"symbol\":\"strong\",\"winner\":1,\"loser\":13}\n{\"seq\":4,\"kind\":\"decision\",\"reason\":\"symbol/common-merged\",\"symbol\":\"pool\",\"winner\":10,\"loser\":21}\n{\"seq\":5,\"kind\":\"decision\",\"reason\":\"archive/loaded\",\"symbol\":\"twin_a\",\"archive\":\"cls.a\",\"member\":1,\"input\":1}\n{\"seq\":6,\"kind\":\"decision\",\"reason\":\"archive/already-loaded\",\"symbol\":\"twin_b\",\"archive\":\"cls.a\",\"member\":1,\"input\":1}\n"
      "kept, merged, loaded and already-loaded traced")
    (assert-has
      (& text)
      "{\"seq\":8,\"kind\":\"decision\",\"reason\":\"archive/not-defined\",\"symbol\":\"lonely\",\"archive\":\"cls.a\",\"member\":2}\n{\"seq\":9,\"kind\":\"decision\",\"reason\":\"limit/capacity\",\"message\":\"fixture limit\"}\n"
      "not-defined member and limit traced")
    (assert-has
      (& text)
      "\"limit/capacity\":1,\"inputs\":2,\"sections/live\":2,"
      "counters close the trace")
    (assert-has
      (& text)
      "{\"seq\":33,\"kind\":\"status\",\"status\":\"failed\",\"failure\":\"limit\"}\n"
      "a limit fails the traced link")
    (assert-has
      (& human)
      "  cls.a(m1.o) for `twin_b`: skipped: already loaded\n  cls.a(m1.o) for `pool`: skipped: already loaded\n  cls.a member 2 for `lonely`: skipped: member does not define the common symbol\n"
      "member skips explained")
    (assert-has
      (& human)
      "limits reached: 1\n  fixture limit\nsections:"
      "limit explained")
    (for [code (iterator.range 0 explain.code-count)]
      (test.assert-i64-eq
        (explain.count (& plain.explain) code)
        (explain.count (& g.explain) code)
        "a plain link counts the same decisions"))
    ;; With section GC off every allocated section is live through the
    ;; GC-disabled root, and the decisions are unchanged.
    (let
      [kept (elf-classes-graph true false)]
      [all (trace-text (& kept) (trace.default-limits))]
      (assert-has
        (& all)
        "\"name\":\".text\",\"input\":1,\"outcome\":\"live\",\"reason\":\"gc/root/gc-disabled\"}\n"
        "GC-disabled sections are live with a reason")
      (assert-has
        (& all)
        "\"symbol/kept\":1,\"symbol/common-merged\":1,\"symbol/duplicate\":0,\"symbol/comdat-loser\":0,\"symbol/group-loser\":0,\"symbol/builtin\":0,\"symbol/unresolved\":0,\"limit/capacity\":1,\"inputs\":2,\"sections/live\":11,\"sections/retained\":0,\"sections/unreached\":0,"
        "GC-disabled counters"))))

;; Limits met while reading an archive keep only the reason and the archive
;; in the ledger, so neither view names the path as given; the returned
;; error still does.
(define (assert-limit-paths) : unit
  (let
    [g (graph.new)]
    [member-path "/tmp-root/build/deep.a"]
    [whole-path "/tmp-root/build/whole.a"]
    [error
      (elf.ElfError
        (elf.ElfErrorKind.SectionLimit)
        (elf.ElfIdentity (cast 1 : u64) (cast 0 : u64))
        -1
        -1
        12)]
    (explain.set-enabled! (&mut g.explain) true)
    (test.assert-string-eq
      (&
        (status-text
          (elf_input.read-error (&mut g) (& error) member-path 3 100)))
      "/tmp-root/build/deep.a member 3 at byte 112: ELF object exceeds reader capacity"
      "the member limit error keeps the path as given")
    (graph.archive-capacity!
      (&mut g)
      whole-path
      -1
      "archive exceeds input limit"
      (ar.diagnostic whole-path -1 -1 0 "archive exceeds input limit"))
    (let
      [human (render.render (& g) render.default-max-rows)]
      [machine (trace-text (& g) (trace.default-limits))]
      (assert-has
        (& human)
        "limits reached: 2\n  deep.a member 3: ELF object exceeds reader capacity\n  whole.a: archive exceeds input limit\n"
        "limits explained by archive basename")
      (assert-has
        (& machine)
        "\"reason\":\"limit/capacity\",\"message\":\"ELF object exceeds reader capacity\",\"archive\":\"deep.a\",\"member\":3}\n"
        "member limit traced by archive basename")
      (assert-has
        (& machine)
        "\"reason\":\"limit/capacity\",\"message\":\"archive exceeds input limit\",\"archive\":\"whole.a\"}\n"
        "archive limit traced by archive basename")
      (test.assert-true
        (and
          (not (string.contains (& human) "tmp-root"))
          (not (string.contains (& human) "build/"))
          (not (string.contains (& machine) "tmp-root"))
          (not (string.contains (& machine) "build/")))
        "no directory component in either view"))))

;; A trace limit fails an otherwise successful link. Counting the limit adds
;; no record, so the message and the trace report the same omitted count.
(define (assert-trace-limit-fails) : unit
  (let
    [g (elf-graph true)]
    [limits (trace.Limits 4 268435456)]
    [failed (trace.finish! (&mut g) "elf-x86_64" false limits)]
    [complete (trace.finish! (&mut g) "elf-x86_64" true (trace.default-limits))]
    [limited (trace.finish! (&mut g) "elf-x86_64" true limits)]
    (test.assert-string-eq
      (& failed.failure)
      ""
      "an already failed link keeps its own failure")
    (test.assert-string-eq
      (& complete.failure)
      ""
      "a complete trace does not fail the link")
    (test.assert-string-eq
      (& limited.failure)
      "link trace limit: 29 records omitted"
      "a truncated trace fails the link")
    (test.assert-i64-eq limited.trace.omitted 29 "re-encoding omits as many")
    (assert-has
      (& limited.trace.text)
      "{\"seq\":4,\"kind\":\"truncated\",\"observed\":32,\"omitted\":29}\n"
      "the truncation record reports the message's count")
    (assert-has
      (& limited.trace.text)
      "\"limit/capacity\":1,"
      "the trace limit is counted")
    (assert-has
      (& limited.trace.text)
      "\"trace/omitted\":29}\n{\"seq\":6,\"kind\":\"status\",\"status\":\"failed\",\"failure\":\"limit\"}\n"
      "the re-encoded trace ends failed by the limit")))

;; Names that are not valid UTF-8 still give valid JSON: each stray byte is
;; written as `\u00XX`; valid UTF-8, quotes and controls are escaped as JSON.
(define (assert-trace-utf8) : unit
  (let
    [g (graph.new)]
    [raw : (__tl_dyn-array u8) (__tl_make-array u8 6)]
    (set! (array-ref raw 0) (cast 97 : u8))
    (set! (array-ref raw 1) (cast 255 : u8))
    (set! (array-ref raw 2) (cast 195 : u8))
    (set! (array-ref raw 3) (cast 169 : u8))
    (set! (array-ref raw 4) (cast 34 : u8))
    (set! (array-ref raw 5) (cast 195 : u8))
    (explain.set-enabled! (&mut g.explain) true)
    (explain.note!
      (&mut g.explain)
      explain.link-limit
      (& (buf.to-string (buf.from-array raw)))
      -1
      -1)
    (assert-has
      (& (trace-text (& g) (trace.default-limits)))
      "\"message\":\"a\\u00ffé\\\"\\u00c3\"}\n"
      "invalid UTF-8 bytes are escaped")))

;; Links that share an explanation or trace path stage it under their own
;; pid, so neither moves the other's half-written file into place. The
;; staging sibling is moved over the path and does not remain.
(define (assert-staged-write) : unit
  (test.assert-string-eq
    (& (trace.staging-path "out/link.trace" 41))
    "out/link.trace.41.partial"
    "staging name carries the pid")
  (test.assert-true
    (not
      (string.eq (& (trace.staging-path "x" 1)) (& (trace.staging-path "x" 2))))
    "two processes stage one path apart")
  (match (fs.try-create-temp-dir "linker-explain")
    [(ErrIoString error) (io.panic (io.error-message error))]
    [(OkIoString root)
      (let
        [path (fs.path-join (& root) "link.trace")]
        [staged (trace.staging-path (& path) (fs.process-id))]
        (test.assert-string-eq
          (& (status-text (trace.write-whole (& path) "whole\n")))
          "ok"
          "trace written whole")
        (match (io.try-read-file (& path))
          [(OkIoBytes bytes)
            (test.assert-string-eq
              (& (buf.to-string bytes))
              "whole\n"
              "published trace bytes")]
          [(ErrIoBytes error) (io.panic (io.error-message error))])
        (test.assert-true
          (not (io.file-exists? staged))
          "staging file moved into place")
        (match (fs.try-remove-file (& path))
          [(OkIoUnit) unit]
          [(ErrIoUnit error) (io.panic (io.error-message error))])
        ;; A path that cannot be replaced (a directory) fails the write and
        ;; leaves no staging file.
        (let
          [blocked (fs.path-join (& root) "blocked.trace")]
          (match (fs.try-mkdir (& blocked))
            [(OkIoUnit) unit]
            [(ErrIoUnit error) (io.panic (io.error-message error))])
          (test.assert-true
            (not
              (string.eq
                (& (status-text (trace.write-whole (& blocked) "whole\n")))
                "ok"))
            "a directory is not replaced by a trace")
          (test.assert-true
            (not
              (io.file-exists? (trace.staging-path (& blocked) (fs.process-id))))
            "a failed write leaves no staging file")
          (match (fs.try-remove-dir (& blocked))
            [(OkIoUnit) unit]
            [(ErrIoUnit error) (io.panic (io.error-message error))]))
        (match (fs.try-remove-dir (& root))
          [(OkIoUnit) unit]
          [(ErrIoUnit error) (io.panic (io.error-message error))]))]))

(define (main) : i64
  (assert-limit-paths)
  (assert-trace-limit-fails)
  (assert-trace-utf8)
  (assert-elf)
  (assert-elf-trace)
  (assert-elf-classes)
  (assert-elf-duplicate)
  (assert-pe)
  (assert-staged-write)
  42)