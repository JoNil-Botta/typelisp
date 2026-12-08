;; Link explanations over real ELF and COFF inputs: archive members loaded
;; and skipped, weak overrides, group and COMDAT losers, duplicates,
;; unresolved references, and section liveness. Each link runs twice and must
;; render the same bytes; a plain link records counters but no rows.
(import compiler_archive as archive)
(import compiler_assemble_linux_x64 as elf_asm)
(import compiler_assemble_windows_x64 as coff_asm)
(import compiler_backend_state as target)
(import compiler_object_archive as summary)
(import linker_elf_static_input as elf_input)
(import linker_explain as explain)
(import linker_explain_render as render)
(import linker_gc_core as gc)
(import linker_pe_imports as imports)
(import linker_pe_input as pe_input)
(import linker_pe_resolve as pe)
(import linker_static_graph as graph)
(import stdlib.byte_buf as buf)
(import stdlib.hashmap)
(import stdlib.io)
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
    (render.render (& g) rows)))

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
      (test.assert-true
        (string.contains
          (& plain)
          "archive members: considered 0, loaded 0, skipped 0\nsymbol decisions: 0\nsections:")
        "a plain link records no decisions")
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
      "duplicate explained")))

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
    (render.render (& g) render.default-max-rows)))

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
    (test.assert-string-eq (& text) (& (pe-link)) "COFF explanation is stable")))

(define (main) : i64
  (assert-elf)
  (assert-elf-duplicate)
  (assert-pe)
  42)