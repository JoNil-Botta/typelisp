;; Real-tool conformance for external GNU/Linux link plans (#7422, #7548).
;; Each argument selects one suite; the linked programs must run and exit 42.
;;   gnu   GNU as/ar/ld and the cc driver (glibc static, static-PIE, PIE, DSO)
;;   llvm  llvm-mc/llvm-ar/ld.lld and the Clang driver
;;   musl  a static musl executable through GNU ld
;; A suite's tools are fixed fixture bindings: a missing tool fails the run, it
;; is never skipped. A suite is in CI only through a manifest row that passes
;; it, next to the host-tools row that guarantees its tools. The fixture asks
;; the host cc once for its startup-file directories; that probe is setup, not
;; part of a plan.
(import native_link_manifest_types as n)
(import external_link_plan as plan)
(import external_link_plan_c as cplan)
(import external_link_plan_exec as exec)
(import external_link_plan_test_support as support)
(import toolchain_profile_revalidate as rv)
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.vector)
(import (vector.vector String) as svec)

(define failures : i64
  0)

(define (check! [ok : bool] [message : String]) : unit
  (unless ok (io.eprintln "{}" message) (set! failures (+ failures 1))))

(define note-gnu-stack : String
  "\n.section .note.GNU-stack,\"\",@progbits\n")

(define (write-text! [path : (& p str)] [text : String]) : unit
  (let
    [bytes : byte_buf.ByteBuf (byte_buf.from-string text)]
    (io.write-file path (byte_buf.as-bytes (& bytes)))))

;: Change a file in place while keeping its ELF header.
(define (append-byte! [path : (& p str)]) : unit
  (match (io.try-read-file path)
    [(OkIoBytes contents)
      (let
        [changed : byte_buf.ByteBuf (byte_buf.push contents (cast 0 : u8))]
        (io.write-file path (byte_buf.as-bytes (& changed))))]
    [(ErrIoBytes _) (check! false "cannot read the object to mutate")]))

(define (sources) : (Array String 5)
  (array "start.s" "main.s" "ping.s" "ping_base.s" "pong.s"))

;; ping() = pong() + 2, pong() = ping_base() + 30, ping_base() = 10. ping.o and
;; ping_base.o share libping.a, so pong.o's call back into libping.a only
;; resolves inside a link group.
(define (source-text [i : i64]) : String
  (str_cat.str-cat
    (match i
      [0
        ".text\n.globl _tl_start\n_tl_start:\n call ping\n mov %eax, %edi\n mov $60, %eax\n syscall\n"]
      [1
        ".text\n.globl main\nmain:\n sub $8, %rsp\n call ping\n add $8, %rsp\n ret\n"]
      [2
        ".text\n.globl ping\nping:\n sub $8, %rsp\n call pong\n add $8, %rsp\n add $2, %eax\n ret\n"]
      [3 ".text\n.globl ping_base\nping_base:\n mov $10, %eax\n ret\n"]
      [_
        ".text\n.globl pong\npong:\n sub $8, %rsp\n call ping_base\n add $8, %rsp\n add $30, %eax\n ret\n"])
    (string.copy (& note-gnu-stack))))

(define (object-name [i : i64]) : String
  (match i
    [0 "main.o"]
    [1 "cmain.o"]
    [2 "ping.o"]
    [3 "ping_base.o"]
    [_ "pong.o"]))

;: First existing candidate, or "" so the caller fails naming the tool.
(define (tool-path [candidates : (& c (Array String 2))]) : String
  (for [i (iterator.range 0 2)]
    (when
      (and
        (> (string.string-length (& (array-ref candidates i))) 0)
        (io.file-exists? (string.copy (& (array-ref candidates i)))))
      (return (string.copy (& (array-ref candidates i))))))
  "")

(define (sealed
  [flavor : plan.ExternalToolFlavor]
  [candidates : (Array String 2)]) : plan.ExternalToolBinding
  (let
    [path : String (tool-path (& candidates))]
    (match (exec.admit-tool flavor (& path))
      [(exec.ExternalAdmitted binding) binding]
      [(exec.ExternalAdmitFailed why)
        (check!
          false
          (str_cat.str-cat
            "required fixture tool is unavailable: "
            (string.copy (& (array-ref candidates 0)))
            ": "
            why))
        (plan.ExternalToolBinding flavor path (n.UnspecifiedContent))])))

(define (step-or-fail [result : plan.ExternalPlanResult] [what : (& w str)]) : plan.ExternalStep
  (match result
    [(plan.ExternalPlanned step) step]
    [(plan.ExternalRejected why)
      (check!
        false
        (str_cat.str-cat (string.copy what) ": " (plan.rejection-text (& why))))
      (stdlib.string.tl_oob_abort)]))

;: Run a plan step and require status 0.
(define (run-ok [step : (& s plan.ExternalStep)] [what : (& w str)]) : unit
  (match (support.run step)
    [(support.ExternalRan output)
      (check!
        (process.success? (& output))
        (str_cat.str-cat
          (string.copy what)
          " failed: "
          (process.output-stderr (& output))))]
    [(support.ExternalNotRun why)
      (check! false (str_cat.str-cat (string.copy what) ": " why))]
    [(support.ExternalSpawnFailed why)
      (check! false (str_cat.str-cat (string.copy what) ": " why))]))

(define (run-program [path : (& p str)]) : i64
  (match (process.output
    (process.command-with-exact-env-list
      (process.command (string.copy path) (process.args-empty))
      (process.env-empty)))
    [(OkProcessOutput output) (process.output-status (& output))]
    [_ -1]))

(defstruct GnuTools
  (as plan.ExternalToolBinding)
  (ar plan.ExternalToolBinding)
  (ld plan.ExternalToolBinding)
  (cc plan.ExternalToolBinding))

(define (gnu-tools) : GnuTools
  (GnuTools
    (sealed (plan.GnuAs) (array "/usr/bin/as" ""))
    (sealed (plan.GnuAr) (array "/usr/bin/ar" ""))
    (sealed (plan.GnuLd) (array "/usr/bin/ld" ""))
    (sealed (plan.GccDriver) (array "/usr/bin/cc" ""))))

(define (assemble-all
  [dir : (& d str)]
  [assembler : (& a plan.ExternalToolBinding)]) : unit
  (let
    [names : (Array String 5) (sources)]
    (for [i (iterator.range 0 5)]
      (let
        [source : String
          (str_cat.str-cat
            (string.copy dir)
            "/"
            (string.copy (& (array-ref names i))))]
        [text : String (source-text i)]
        (write-text! (& source) text)
        (run-ok
          (&
            (step-or-fail
              (cplan.render-assemble
                assembler
                (& (support.work-binding dir))
                (&
                  (n.NativePathRef
                    "work"
                    (string.copy (& (array-ref names i)))
                    (n.RuntimeFile)
                    (n.UnspecifiedContent)))
                (& (support.no-env))
                (& (str_cat.str-cat (string.copy dir) "/" (object-name i))))
              "assemble"))
          "assembler")))))

(define (archive-members [first : (& f str)] [second : (& s str)]) : n.NativeLinkSemanticInput
  (let
    [input : n.NativeLinkSemanticInput
      (support.archive-input
        (if (= (string.string-length second) 0)
          1
          2))]
    (for [i (iterator.range 0 (array-length (& input.manifest.events)))]
      (match (& (array-ref input.manifest.events i).payload)
        [(n.FileInput path)
          (set!
            (array-ref input.manifest.events i).payload
            (n.FileInput
              (n.NativePathRef
                "work"
                (if (string.eq (& path.relative) "answer.o")
                  (string.copy first)
                  (string.copy second))
                (n.ObjectFile)
                (n.UnspecifiedContent))))]
        [_ unit]))
    input))

(define (archive!
  [dir : (& d str)]
  [archiver : (& a plan.ExternalToolBinding)]
  [output : (& o str)]
  [first : (& f str)]
  [second : (& s str)]) : unit
  (let
    [path : String (str_cat.str-cat (string.copy dir) "/" (string.copy output))]
    (fs.try-remove-file-if-exists (& path))
    (run-ok
      (&
        (step-or-fail
          (cplan.render
            (&
              (support.request
                (archive-members first second)
                (support.work-binding dir)
                (plan.copy-tool archiver)
                (support.no-tools)
                (support.no-env)
                (& path))))
          "archive"))
      "archiver")))

;: The freestanding fixture names main.o, dep.a and util.a.
(define (build-libraries
  [dir : (& d str)]
  [archiver : (& a plan.ExternalToolBinding)]) : unit
  (archive! dir archiver "dep.a" "ping.o" "ping_base.o")
  (archive! dir archiver "util.a" "pong.o" "")
  (archive! dir archiver "libping.a" "ping.o" "ping_base.o")
  (archive! dir archiver "libpong.a" "pong.o" ""))

(define (freestanding-link
  [dir : (& d str)]
  [linker : (& l plan.ExternalToolBinding)]
  [grouped : bool]) : plan.ExternalStep
  (let
    [input : n.NativeLinkSemanticInput
      (support.freestanding-input
        (& (support.fake-seals (n.UnspecifiedContent))))]
    (when
      (not grouped)
      ;; The group scope and the repeated dep.a removed: pong.o's call back
      ;; into dep.a then has nothing left to resolve it.
      (set!
        (array-ref input.manifest.events 1).payload
        (n.ForcedUndefined "ping"))
      (set!
        (array-ref input.manifest.events 4).payload
        (n.ForcedUndefined "ping"))
      (set!
        (array-ref input.manifest.events 5).payload
        (n.ForcedUndefined "ping")))
    (step-or-fail
      (plan.render
        (&
          (support.request
            input
            (support.work-binding dir)
            (plan.copy-tool linker)
            (support.no-tools)
            (support.no-env)
            (& (str_cat.str-cat (string.copy dir) "/app")))))
      "freestanding link")))

;: Host directory of a startup file, asked of the fixture's cc.
(define (gcc-dir [name : (& n str)]) : String
  (match (process.output
    (process.command
      "/usr/bin/cc"
      (process.args-single
        (str_cat.str-cat "-print-file-name=" (string.copy name)))))
    [(OkProcessOutput output)
      (let
        [text : String (string.trim (& (process.output-stdout (& output))))]
        (fs.dirname (& text)))]
    [_ ""]))

;: Seal every C profile file the fixture uses by its observed bytes.
(define (host-seals [crt : (& c str)] [gcc : (& g str)]) : support.Seals
  (let
    [names : (Array String 11)
      (array
        "crt1.o"
        "rcrt1.o"
        "Scrt1.o"
        "crti.o"
        "crtn.o"
        "crtbeginT.o"
        "crtbeginS.o"
        "crtbegin.o"
        "crtend.o"
        "crtendS.o"
        "")]
    [rows : (__tl_dyn-array support.Seal) (__tl_make-array support.Seal 10)]
    (for [i (iterator.range 0 10)]
      (let
        [name : (& names str) (& (array-ref names i))]
        [root : String
          (if (< i 5)
            "crt"
            "gcc")]
        [host : String
          (str_cat.str-cat
            (if (< i 5)
              (string.copy crt)
              (string.copy gcc))
            "/"
            (string.copy name))]
        [content : n.ExpectedContent
          (match (exec.admit-tool (plan.GnuLd) (& host))
            [(exec.ExternalAdmitted binding) binding.content]
            [(exec.ExternalAdmitFailed _) (n.UnspecifiedContent)])]
        (set! (array-ref rows i) (support.Seal root (string.copy name) content))))
    (support.Seals rows (n.UnspecifiedContent))))

;; The non-PIE dynamic profile names its linker as a tool row: the real file
;; beneath the `tools` root (/usr/bin), with the size and digest it was
;; sealed with.
(define (linker-row [tool : (& t plan.ExternalToolBinding)]) : (__tl_dyn-array
    n.ProfileTool)
  (let
    [relative : String
      (string.substring
        (& tool.host-path)
        9
        (- (string.string-length (& tool.host-path)) 9))]
    [size : i64
      (match (io.try-read-file (& tool.host-path))
        [(OkIoBytes bytes) (byte_buf.len (& bytes))]
        [_ -1])]
    (match (& tool.content)
      [(n.ExactContent identity)
        (__tl_make-array
          (n.ProfileTool
            "ld"
            (n.LinkerRole)
            "tools"
            relative
            (cast size : u64)
            (clone.deep identity)))]
      [_ (support.no-profile-tools)])))

;; The real file /usr/bin/ld resolves to, sealed; None outside /usr/bin.
(define (real-ld) : (Tuple bool plan.ExternalToolBinding)
  (match (process.output
    (process.command
      "/usr/bin/readlink"
      (process.args-cons "-f" (process.args-single "/usr/bin/ld"))))
    [(OkProcessOutput output)
      (let
        [text : String (string.copy (& (process.output-stdout (& output))))]
        [path : String
          (string.substring (& text) 0 (- (string.string-length (& text)) 1))]
        (if (string.is-string-prefix-at (& path) "/usr/bin/" 0)
          (tuple true (sealed (plan.GnuLd) (array path "")))
          (tuple false (sealed (plan.GnuLd) (array "/usr/bin/ld" "")))))]
    [_ (tuple false (sealed (plan.GnuLd) (array "/usr/bin/ld" "")))]))

(define (c-link
  [musl : bool]
  [dir : (& d str)]
  [crt : (& c str)]
  [gcc : (& g str)]
  [output : n.NativeOutputKind]
  [tool : (& t plan.ExternalToolBinding)]
  [helper : (& h plan.ExternalToolBinding)]
  [name : (& o str)]) : plan.ExternalStep
  (let
    [seals : support.Seals (host-seals crt gcc)]
    [helpers : (__tl_dyn-array plan.ExternalToolBinding)
      (if (plan.driver? (& tool.flavor))
        (support.one-tool (plan.copy-tool helper))
        (support.no-tools))]
    [input : n.NativeLinkSemanticInput
      (support.c-input
        musl
        (clone.deep output)
        (& seals)
        (match output
          [(n.DynamicExecutable) (linker-row tool)]
          [_ (support.no-profile-tools)])
        true)]
    ;; The C entry is `main` in cmain.o.
    (for [i (iterator.range 0 (array-length (& input.manifest.events)))]
      (match (& (array-ref input.manifest.events i).payload)
        [(n.FileInput path)
          (when
            (string.eq (& path.relative) "main.o")
            (set!
              (array-ref input.manifest.events i).payload
              (n.FileInput
                (n.NativePathRef
                  "work"
                  "cmain.o"
                  (n.ObjectFile)
                  (n.UnspecifiedContent)))))]
        [_ unit]))
    (step-or-fail
      (cplan.render
        (&
          (support.request
            input
            (support.c-bindings dir crt gcc "/lib64")
            (plan.copy-tool tool)
            helpers
            (support.no-env)
            (& (str_cat.str-cat (string.copy dir) "/" (string.copy name))))))
      name)))

(define (expect-42 [dir : (& d str)] [name : (& n str)] [what : (& w str)]) : unit
  (let
    [status : i64
      (run-program
        (& (str_cat.str-cat (string.copy dir) "/" (string.copy name))))]
    (check!
      (= status 42)
      (str_cat.str-cat
        (string.copy what)
        " exited "
        (string.int->string status)))))

(define (gnu-suite [dir : (& d str)]) : unit
  (let
    [tools : GnuTools (gnu-tools)]
    [crt : String (gcc-dir "crt1.o")]
    [gcc : String (gcc-dir "crtbeginT.o")]
    ;; GNU binutils: as, ar rcsD, ld with the dependency group.
    (assemble-all dir (& tools.as))
    (build-libraries dir (& tools.ar))
    (run-ok (& (freestanding-link dir (& tools.ld) true)) "freestanding GNU ld")
    (expect-42 dir "app" "freestanding GNU executable")
    ;; The build's freestanding route: host paths lowered to one root each.
    (let
      [archives : process.ProcessStringList
        (process.args-cons
          (str_cat.str-cat (string.copy dir) "/dep.a")
          (process.args-single (str_cat.str-cat (string.copy dir) "/util.a")))]
      (match (exec.freestanding-command
        (& tools.ld.host-path)
        (& (process.env-empty))
        (& (str_cat.str-cat (string.copy dir) "/main.o"))
        (& archives)
        (& (str_cat.str-cat (string.copy dir) "/build-app")))
        [(exec.ExternalHostReady command)
          (match (process.output command)
            [(OkProcessOutput output)
              (check! (process.success? (& output)) "build route link")]
            [_ (check! false "build route link must spawn")])]
        [(exec.ExternalHostRejected why) (check! false why)])
      ;; The transcript rendering reads nothing: a missing linker still renders.
      (match (exec.freestanding-transcript-command
        "/nonexistent/ld"
        (& (process.env-empty))
        (& (str_cat.str-cat (string.copy dir) "/main.o"))
        (& archives)
        (& (str_cat.str-cat (string.copy dir) "/build-app")))
        [(exec.ExternalHostReady _) unit]
        [(exec.ExternalHostRejected why) (check! false why)]))
    (expect-42 dir "build-app" "build route freestanding executable")
    ;; Removing the group must break the link: order is never re-sorted.
    (match (support.run (& (freestanding-link dir (& tools.ld) false)))
      [(support.ExternalRan output)
        (check!
          (not (process.success? (& output)))
          "mutually referencing archives need the rendered group")]
      [_ (check! false "ungrouped link should spawn and fail")])
    ;; glibc through direct ld and the cc driver.
    (run-ok
      (&
        (c-link
          false
          dir
          (& crt)
          (& gcc)
          (n.StaticExecutable)
          (& tools.ld)
          (& tools.ld)
          "static-ld"))
      "glibc static executable (ld)")
    (expect-42 dir "static-ld" "glibc static executable (ld)")
    (run-ok
      (&
        (c-link
          false
          dir
          (& crt)
          (& gcc)
          (n.StaticExecutable)
          (& tools.cc)
          (& tools.ld)
          "static-cc"))
      "glibc static executable (cc)")
    (expect-42 dir "static-cc" "glibc static executable (cc)")
    (run-ok
      (&
        (c-link
          false
          dir
          (& crt)
          (& gcc)
          (n.StaticPieExecutable)
          (& tools.ld)
          (& tools.ld)
          "static-pie-ld"))
      "glibc static-PIE executable (ld)")
    (expect-42 dir "static-pie-ld" "glibc static-PIE executable (ld)")
    (run-ok
      (&
        (c-link
          false
          dir
          (& crt)
          (& gcc)
          (n.PieExecutable)
          (& tools.ld)
          (& tools.ld)
          "pie-ld"))
      "glibc PIE executable (ld)")
    (expect-42 dir "pie-ld" "glibc PIE executable (ld)")
    (run-ok
      (&
        (c-link
          false
          dir
          (& crt)
          (& gcc)
          (n.PieExecutable)
          (& tools.cc)
          (& tools.ld)
          "pie-cc"))
      "glibc PIE executable (cc)")
    (expect-42 dir "pie-cc" "glibc PIE executable (cc)")
    ;; Non-PIE dynamic: the linker is bound through its profile tool row and
    ;; revalidated beneath /usr/bin before the spawn.
    (let
      [ld : (Tuple bool plan.ExternalToolBinding) (real-ld)]
      (if (tuple-ref ld 0)
        (begin
          (run-ok
            (&
              (c-link
                false
                dir
                (& crt)
                (& gcc)
                (n.DynamicExecutable)
                (& (tuple-ref ld 1))
                (& (tuple-ref ld 1))
                "dyn-ld"))
            "glibc non-PIE dynamic executable (ld)")
          (expect-42 dir "dyn-ld" "glibc non-PIE dynamic executable (ld)"))
        (io.eprintln
          "{}"
          "note: /usr/bin/ld resolves outside /usr/bin; dyn-nonpie skipped")))
    (run-ok
      (&
        (c-link
          false
          dir
          (& crt)
          (& gcc)
          (n.ElfSharedObject)
          (& tools.ld)
          (& tools.ld)
          "libping.so"))
      "glibc shared object (ld)")
    (check!
      (io.file-exists? (str_cat.str-cat (string.copy dir) "/libping.so"))
      "shared object is written to its private path")
    (environment-case dir)
    (stale-cases dir (& tools.ld))))

;; LLVM tools from fixed locations: the unversioned names or the Debian/Ubuntu
;; llvm-18 prefix.
(define (llvm-suite [dir : (& d str)]) : unit
  (let
    [mc : plan.ExternalToolBinding
      (sealed
        (plan.LlvmMc)
        (array "/usr/bin/llvm-mc" "/usr/lib/llvm-18/bin/llvm-mc"))]
    [lar : plan.ExternalToolBinding
      (sealed
        (plan.LlvmAr)
        (array "/usr/bin/llvm-ar" "/usr/lib/llvm-18/bin/llvm-ar"))]
    [lld : plan.ExternalToolBinding
      (sealed
        (plan.LldElf)
        (array "/usr/bin/ld.lld" "/usr/lib/llvm-18/bin/ld.lld"))]
    [clang : plan.ExternalToolBinding
      (sealed
        (plan.ClangDriver)
        (array "/usr/bin/clang" "/usr/lib/llvm-18/bin/clang"))]
    [crt : String (gcc-dir "crt1.o")]
    [gcc : String (gcc-dir "crtbeginT.o")]
    (assemble-all dir (& mc))
    (build-libraries dir (& lar))
    (run-ok (& (freestanding-link dir (& lld) true)) "freestanding lld")
    (expect-42 dir "app" "freestanding lld executable")
    (run-ok
      (&
        (c-link
          false
          dir
          (& crt)
          (& gcc)
          (n.StaticExecutable)
          (& clang)
          (& lld)
          "static-clang"))
      "glibc static executable (clang + lld)")
    (expect-42 dir "static-clang" "glibc static executable (clang + lld)")
    (run-ok
      (&
        (c-link
          false
          dir
          (& crt)
          (& gcc)
          (n.PieExecutable)
          (& lld)
          (& lld)
          "pie-lld"))
      "glibc PIE executable (lld)")
    (expect-42 dir "pie-lld" "glibc PIE executable (lld)")
    (run-ok
      (&
        (c-link
          false
          dir
          (& crt)
          (& gcc)
          (n.StaticPieExecutable)
          (& lld)
          (& lld)
          "static-pie-lld"))
      "glibc static-PIE executable (lld)")
    (expect-42 dir "static-pie-lld" "glibc static-PIE executable (lld)")))

;; musl from its multiarch or musl-tools prefix, linked by GNU ld with the
;; host compiler's crtbegin/crtend and libgcc.
(define (musl-suite [dir : (& d str)]) : unit
  (let
    [tools : GnuTools (gnu-tools)]
    [crt : String
      (fs.dirname
        (&
          (tool-path
            (&
              (array
                "/usr/lib/x86_64-linux-musl/crt1.o"
                "/usr/lib/musl/lib/crt1.o")))))]
    [gcc : String (gcc-dir "crtbeginT.o")]
    (check!
      (io.file-exists? (str_cat.str-cat (string.copy (& crt)) "/crt1.o"))
      "musl crt1.o is required")
    (assemble-all dir (& tools.as))
    (build-libraries dir (& tools.ar))
    (run-ok
      (&
        (c-link
          true
          dir
          (& crt)
          (& gcc)
          (n.StaticExecutable)
          (& tools.ld)
          (& tools.ld)
          "static-musl"))
      "musl static executable (ld)")
    (expect-42 dir "static-musl" "musl static executable (ld)")))

;; A stale input or tool stops the plan before any spawn: the output never
;; appears.
(define (stale-cases [dir : (& d str)] [ld : (& l plan.ExternalToolBinding)]) : unit
  (let
    [output : String (str_cat.str-cat (string.copy dir) "/app")]
    [main : String (str_cat.str-cat (string.copy dir) "/main.o")]
    [sealed : n.ExpectedContent
      (match (exec.admit-tool (plan.GnuLd) (& main))
        [(exec.ExternalAdmitted binding) binding.content]
        [_ (n.UnspecifiedContent)])]
    [seals : support.Seals (support.fake-seals (n.UnspecifiedContent))]
    (set! seals.rows (__tl_make-array support.Seal 1))
    (set! (array-ref seals.rows 0) (support.Seal "work" "main.o" sealed))
    (let
      [step : plan.ExternalStep
        (step-or-fail
          (plan.render
            (&
              (support.request
                (support.freestanding-input (& seals))
                (support.work-binding dir)
                (plan.copy-tool ld)
                (support.no-tools)
                (support.no-env)
                (& output))))
          "sealed freestanding link")]
      [renamed : plan.ExternalStep
        (step-or-fail
          (plan.render
            (&
              (support.request
                (support.freestanding-input
                  (& (support.fake-seals (n.UnspecifiedContent))))
                (support.work-binding dir)
                (plan.copy-tool ld)
                (support.no-tools)
                (support.no-env)
                (& output))))
          "link")]
      [wrong-tool : plan.ExternalStep
        (step-or-fail
          (plan.render
            (&
              (support.request
                (support.freestanding-input
                  (& (support.fake-seals (n.UnspecifiedContent))))
                (support.work-binding dir)
                (support.sealed-tool (plan.GnuLd) "/usr/bin/ld" 1)
                (support.no-tools)
                (support.no-env)
                (& output))))
          "link")]
      (fs.try-remove-file-if-exists (& output))
      ;; In-place mutation after hashing.
      (append-byte! (& main))
      (check!
        (match (support.run (& step))
          [(support.ExternalNotRun _) true]
          [_ false])
        "a mutated input is stale before spawn")
      ;; Name replacement: another file renamed over the hashed name.
      (let
        [other : String (str_cat.str-cat (string.copy dir) "/other.o")]
        (write-text! (& other) "!<arch>\nnot an object")
        (fs.try-rename (& other) (& main)))
      (check!
        (match (support.run (& renamed))
          [(support.ExternalNotRun _) true]
          [_ false])
        "a replaced input name is rejected beneath its root")
      (check!
        (match (support.run (& wrong-tool))
          [(support.ExternalNotRun _) true]
          [_ false])
        "a tool whose bytes differ from its sealed identity never runs")
      (check! (not (io.file-exists? (string.copy (& output)))) "nothing ran"))))

;; The child sees exactly the plan's environment and argv, with no shell.
(define (environment-case [dir : (& d str)]) : unit
  (let
    [env-tool : plan.ExternalToolBinding
      (sealed (plan.GnuLd) (array "/usr/bin/env" ""))]
    [env : (__tl_dyn-array plan.ExternalEnvRow)
      (__tl_make-array plan.ExternalEnvRow 1)]
    [argv : svec.Vec (svec.new)]
    (set! (array-ref env 0) (plan.ExternalEnvRow "TZ" "UTC"))
    (let
      [step : plan.ExternalStep
        (plan.ExternalStep
          (plan.LinkerTool)
          env-tool
          (support.no-tools)
          argv
          env
          (__tl_make-array n.NativeRootBinding 0)
          (__tl_make-array rv.ToolchainFileSeal 0)
          0
          (str_cat.str-cat (string.copy dir) "/unused")
          false)]
      (match (support.run (& step))
        [(support.ExternalRan output)
          (check!
            (string.eq (& (process.output-stdout (& output))) "TZ=UTC\n")
            (str_cat.str-cat
              "parent environment leaked: "
              (process.output-stdout (& output))))]
        [_ (check! false "env fixture must run")]))))

;: Every file the cases write, then the directory itself.
(define (cleanup! [dir : (& d str)]) : unit
  (let
    [names : (Array String 28)
      (array
        "start.s"
        "main.s"
        "ping.s"
        "ping_base.s"
        "pong.s"
        "main.o"
        "cmain.o"
        "ping.o"
        "ping_base.o"
        "pong.o"
        "other.o"
        "dep.a"
        "util.a"
        "libping.a"
        "libpong.a"
        "app"
        "build-app"
        "static-ld"
        "static-cc"
        "static-pie-ld"
        "pie-ld"
        "pie-cc"
        "dyn-ld"
        "libping.so"
        "static-clang"
        "pie-lld"
        "static-pie-lld"
        "static-musl")]
    (for [i (iterator.range 0 (array-length (& names)))]
      (fs.try-remove-file-if-exists
        (&
          (str_cat.str-cat
            (string.copy dir)
            "/"
            (string.copy (& (array-ref names i)))))))
    (check!
      (match (fs.try-remove-dir dir)
        [(OkIoUnit) true]
        [_ false])
      "the fixture leaves no files behind")))

(define (main) : i64
  (when
    (< (io.arg-count) 2)
    (io.eprintln "{}" "usage: external_link_plan_conformance gnu|llvm|musl ...")
    (return 2))
  (match (fs.try-create-temp-dir "typelisp-external-plan")
    [(OkIoString dir)
      (for [i (iterator.range 1 (io.arg-count))]
        (let
          [suite : String (io.arg i)]
          (cond
            [(string.eq (& suite) "gnu") (gnu-suite (& dir))]
            [(string.eq (& suite) "llvm") (llvm-suite (& dir))]
            [(string.eq (& suite) "musl") (musl-suite (& dir))]
            [else (check! false (str_cat.str-cat "unknown suite " suite))])))
      (cleanup! (& dir))]
    [(ErrIoString _) (check! false "temporary directory")])
  (if (= failures 0)
    42
    1))