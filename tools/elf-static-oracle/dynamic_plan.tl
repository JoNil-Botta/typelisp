;; `--dynamic-plan MODE MAP OBJECT... DSO...`: the dynamic binding plan and the
;; loader metadata of objects linked against DSOs, projected onto what GNU
;; readelf shows of GNU ld's output for the same link (scripts/verify-elf-dynamic-plan.sh).
;; The dynamic link driver reads and selects the inputs; `--dynamic-link` runs
;; it whole.
(import linker_elf_dynamic_bind as bind)
(import linker_elf_dynamic_loader as loader)
(import linker_elf_dynamic_link as driver)
(import linker_elf_static as linker)
(import linker_elf_dynamic as dynamic)
(import linker_static_graph as graph)
(import linker_version_map as version_map)
(import native_link_manifest_types as native)
(import native_link_manifest_profiles as profiles)
(import stdlib.vector)
(import (vector.vector bind.Provider core) as provider_vec)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.byte_buf)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)

;; The arguments from `first` up to `--` (`before`) or after it: the link's
;; inputs in order, then the profile files a linker script or DT_NEEDED may
;; name.
(define (arg-paths [first : i64] [before : bool]) : (__tl_dyn-array String)
  (let
    [split : i64 (io.arg-count)]
    (for [i (iterator.range first (io.arg-count))]
      (when
        (and (= split (io.arg-count)) (string.eq (io.arg i) "--"))
        (set! split i)))
    (let
      [start : i64
        (if before
          first
          (if (< split (io.arg-count))
            (+ split 1)
            split))]
      [end : i64
        (if before
          split
          (io.arg-count))]
      [paths : (__tl_dyn-array String) (__tl_make-array String (- end start))]
      (for [i (iterator.range start end)]
        (set! (array-ref paths (- i start)) (io.arg i)))
      paths)))

;; The driver request of a link under the glibc-style profile of `semantic`.
(define (request
  [policy : bind.Policy]
  [relro : bool]
  [first : i64]
  [entry : String]) : driver.Request
  (let
    [semantic : native.NativeLinkSemanticInput
      (semantic (& policy.output) relro)]
    (driver.Request
      policy
      semantic
      (arg-paths first true)
      (__tl_make-array bool 0)
      0
      0
      (arg-paths first false)
      entry
      -1)))

(define (path-ref
  [root : (& str)]
  [relative : (& str)]
  [kind : native.NativeFileKind]) : native.NativePathRef
  (native.NativePathRef
    (string.copy root)
    (string.copy relative)
    kind
    (native.UnspecifiedContent)))

(define (event [ordinal : i64] [payload : native.NativeEventPayload]) : native.NativeLinkEvent
  (native.NativeLinkEvent
    (cast ordinal : u64)
    (cat.str-cat "oracle." (string.int->string ordinal))
    (native.CommandLineOrigin (cast ordinal : u64))
    payload))

;; The glibc-style profile and manifest the GNU links of verify-elf-dynamic-plan.sh
;; spell as ld options.
(define (semantic [output : (& bind.Output)] [relro : bool]) : native.NativeLinkSemanticInput
  (let
    [profile : native.NativeToolchainProfile
      (profiles.freestanding-profile (native.LinuxX86_64))]
    [roots : (__tl_dyn-array native.LogicalRoot)
      (__tl_make-array native.LogicalRoot 2)]
    [files : (__tl_dyn-array native.ProfileFile)
      (__tl_make-array native.ProfileFile 1)]
    [hardening : (__tl_dyn-array native.HardeningRow)
      (__tl_make-array native.HardeningRow 1)]
    [dso? : bool
      (match output
        [(bind.Dso) true]
        [_ false])]
    [events : (__tl_dyn-array native.NativeLinkEvent)
      (__tl_make-array native.NativeLinkEvent 3)]
    (set!
      (array-ref roots 0)
      (native.LogicalRoot "sysroot" (native.UnspecifiedContent)))
    (set!
      (array-ref roots 1)
      (native.LogicalRoot "origin" (native.UnspecifiedContent)))
    (set!
      (array-ref files 0)
      (native.ProfileFile
        "runpath.lib"
        (path-ref "origin" "lib" (native.SharedObjectFile))))
    (set!
      (array-ref hardening 0)
      (native.HardeningRow
        (native.Relro)
        (if relro
          (native.Required)
          (native.Off))
        "typelisp.native-link.hardening.v1"
        ""))
    (set! profile.runtime (native.GlibcRuntime))
    (set!
      profile.interpreter
      (native.ExplicitInterpreter
        (path-ref "sysroot" "lib64/ld-linux-x86-64.so.2" (native.RuntimeFile))))
    (set! profile.roots roots)
    (set! profile.files files)
    (set! profile.hardening hardening)
    (set!
      (array-ref events 0)
      (event
        0
        (native.FileInput
          (path-ref "inputs" "libprov.so" (native.SharedObjectFile)))))
    (set!
      (array-ref events 1)
      (event
        1
        (native.Control
          (if dso?
            (native.SonameControl "libdyn.so.1")
            (native.RunpathControl
              (path-ref "origin" "lib" (native.SharedObjectFile)))))))
    (set!
      (array-ref events 2)
      (event
        2
        (native.Control (native.InterpreterControl (native.ProfileInterpreter)))))
    (when
      dso?
      (set!
        (array-ref events 2)
        (event
          2
          (native.Control (native.ExportsControl (native.ExportAllGlobals))))))
    (native.NativeLinkSemanticInput
      (native.NativeLinkManifest
        (cast 1 : u32)
        (cast 0 : u32)
        (native.LinuxX86_64)
        "x86_64-unknown-linux-gnu"
        (native.SysVAMD64)
        (match output
          [(bind.Dso) (native.ElfSharedObject)]
          [(bind.DynamicExec) (native.DynamicExecutable)]
          [(bind.Pie) (native.PieExecutable)])
        "oracle.dynamic-plan"
        (native.ProfileIdentity
          "oracle.glibc"
          (cast 1 : u32)
          (native.ContentIdentity (cast 1 : u32) (make-array u8 32)))
        (native.HermeticInputs)
        (__tl_make-array native.LogicalRoot 0)
        events)
      profile)))

(define (hex [value : u64]) : String
  (let
    [digits : String "0123456789abcdef"]
    [out : String ""]
    [v : u64 value]
    (when (= v (cast 0 : u64)) (return "0"))
    (while (> v (cast 0 : u64))
      (set!
        out
        (cat.str-cat
          (string.substring
            (& digits)
            (cast (bit-and v (cast 15 : u64)) : i64)
            1)
          out))
      (set! v (shr v 4)))
    out))

(define (segment-name [kind : i64]) : String
  (cond
    [(= kind loader.pt-phdr) "PHDR"]
    [(= kind loader.pt-interp) "INTERP"]
    [(= kind loader.pt-load) "LOAD"]
    [(= kind loader.pt-dynamic) "DYNAMIC"]
    [(= kind loader.pt-gnu-stack) "GNU_STACK"]
    [(= kind loader.pt-gnu-relro) "GNU_RELRO"]
    [else "OTHER"]))

(define (print-loader [p : (& l loader.LoaderPlan)]) : graph.Status
  (let
    [check : dynamic.DynamicCheck
      (dynamic.new-check (& (dynamic.default-limits)))]
    [table : loader.LoaderTable (loader.loader-table p (&mut check))]
    [line : String "P"]
    [previous : i64 -1]
    (unless check.ok (return (Err "loader table failed the dynamic codec")))
    (for [i (iterator.range 0 (array-length table.entries))]
      (let
        [entry : dynamic.DynamicEntry (array-ref table.entries i)]
        (cond
          [(= entry.tag dynamic.dt-soname) (io.print "S {}\n" p.soname)]
          [(= entry.tag dynamic.dt-runpath) (io.print "RP {}\n" p.runpath)]
          [(= entry.tag dynamic.dt-debug) (io.print "DEBUG\n")]
          [(= entry.tag dynamic.dt-flags) (io.print "F {}\n" (hex entry.value))]
          [(= entry.tag dynamic.dt-flags-1)
            (io.print "F1 {}\n" (hex entry.value))]
          [else unit])))
    (when
      (> (string.string-length (& p.interpreter)) 0)
      (io.print "I {}\n" p.interpreter))
    (for [i (iterator.range 0 (array-length p.segments))]
      (let
        [kind : i64 (loader.segment-type (array-ref p.segments i))]
        (unless
          (and (= kind loader.pt-load) (= previous loader.pt-load))
          (set! line (cat.str-cat line " " (segment-name kind))))
        (set! previous kind)))
    (io.print "{}\n" line)
    (Ok)))

(define (print-plan
  [p : (& l bind.Plan)]
  [g : (& l graph.Graph)]
  [providers : (& l provider_vec.Vec)]) : unit
  (for [i (iterator.range 0 p.aliases.len)]
    (let
      [a : (& l bind.CopyAlias) (& (array-ref p.aliases.slots i))]
      [q : (& l bind.Provider) (& (array-ref providers.slots a.provider))]
      (when
        (< a.alias 0)
        (io.print
          "Y {} DEF {} DEFAULT\n"
          (string.copy (& q.name))
          (if q.weak
            "WEAK"
            "GLOBAL")))
      (when a.relocated (io.print "R COPY {}\n" (string.copy (& q.name))))))
  (for [i (iterator.range 0 (array-length p.dynsym))]
    (let
      [symbol : i64 (array-ref p.dynsym i)]
      [s : (& l graph.LinkSymbol) (& (array-ref g.symbols.slots symbol))]
      [class : i64 (bind.class-of p symbol)]
      [defined : bool (bind.exported? p symbol)]
      ;; A copy takes the DSO definition's binding.
      [weak : bool
        (if (bind.copied? p symbol)
          (array-ref providers.slots (bind.provider-of p symbol)).weak
          (or (= class bind.weak-import) (and defined s.weak)))]
      [dynamic : bool
        (and
          (not (bind.copied? p symbol))
          (or
            (= class bind.preemptible)
            (= class bind.import)
            (= class bind.weak-import)))]
      (io.print
        "Y {} {} {} {}\n"
        (string.copy (& s.name))
        (if defined
          "DEF"
          "UND")
        (if weak
          "WEAK"
          "GLOBAL")
        (if (= class bind.protected)
          "PROTECTED"
          "DEFAULT"))
      (when
        (and (bind.copied? p symbol) (bind.copy-names-symbol? p symbol))
        (io.print "R COPY {}\n" (string.copy (& s.name))))
      (when
        (and dynamic (bind.has-form? p symbol bind.form-got))
        (io.print "R GLOB_DAT {}\n" (string.copy (& s.name))))
      (when
        (and
          dynamic
          (bind.has-form? p symbol bind.form-plt)
          (not (bind.has-form? p symbol bind.form-got)))
        (io.print "R JUMP_SLOT {}\n" (string.copy (& s.name))))
      (when
        (bind.has-form? p symbol bind.form-symbolic)
        (io.print "R 64 {}\n" (string.copy (& s.name)))))))

;; The exports of a link: an executable's referenced definitions, a DSO's
;; every default global, or the export allowlist of the VERSION map at
;; `map-path` ("-" for none).
(define (map-exports [map-path : (& str)] [executable : bool]) : bind.ExportsResult
  (if (string.eq map-path "-")
    (bind.ExportsResult.Ok
      (if executable
        (bind.ExportReferenced)
        (bind.ExportAll)))
    (let
      [bytes : (__tl_dyn-array u8)
        (byte_buf.to-array (io.read-file (string.copy map-path)))]
      (bind.exports-from-version-map
        (&
          (version_map.parse
            map-path
            (& bytes)
            (& (version_map.default-limits))))))))

(define (run-plan) : graph.Status
  (let
    [mode : String (string.copy (io.arg 2))]
    [map-path : String (string.copy (io.arg 3))]
    ;; `pie-no-copy` is the PIE link under a profile that forbids copy
    ;; relocations.
    [executable : bool
      (or
        (string.eq (& mode) "pie")
        (string.eq (& mode) "pie-no-copy")
        (string.eq (& mode) "exec"))]
    [output : bind.Output
      (cond
        [(string.eq (& mode) "exec") (bind.DynamicExec)]
        [executable (bind.Pie)]
        [else (bind.Dso)])]
    [exports : bind.Exports
      (match (map-exports (& map-path) executable)
        [(Ok value) value]
        [(Err why) (return (Err why))])]
    (let
      [policy : bind.Policy
        (bind.Policy
          output
          (string.eq (& mode) "dso-symbolic")
          (not (string.eq (& mode) "pie-no-copy"))
          exports
          (bind.cdylib-runtime-exports (& (native.GlibcRuntime))))]
      [link : driver.Request (request policy true 4 "")]
      (match (driver.prepare (& link))
        [(Err why) (return (Err why))]
        [(Ok prepared)
          (match (bind.plan
            (& prepared.graph)
            (& link.policy)
            (slice-view prepared.providers.slots 0 prepared.providers.len)
            false)
            [(Ok p)
              (print-plan (& p) (& prepared.graph) (& prepared.providers))]
            [(Err why) (return (Err why))])]))
    (when
      (or
        (string.eq (& mode) "pie")
        (string.eq (& mode) "exec")
        (string.eq (& mode) "dso"))
      (let
        [input : native.NativeLinkSemanticInput
          (semantic (& output) (not (string.eq (& mode) "exec")))]
        (match (loader.plan-output (& input) (& output))
          [(Ok p) (try (print-loader (& p)))]
          [(Err why) (return (Err why))])))
    (Ok)))

;; `--dynamic-link MODE OUT ENTRY MAP INPUT... [-- PROFILE-FILE...]`: link
;; objects, archives, DSOs and linker scripts, with the profile files those
;; may name, into a PIE (`pie`), a dynamic ET_EXEC of non-PIC code (`exec`) or
;; a shared object (`dso`, ENTRY `-`) with this
;; linker's dynamic image writer, under the glibc-style profile of `semantic`
;; with full RELRO and BIND_NOW, or a PIE without RELRO whose PLT binds lazily
;; (`pie-lazy`) (scripts/verify-elf-dynamic-image.sh). MAP is a VERSION map
;; whose export allowlist the image's .dynsym follows, or `-`.
(define (run-link) : graph.Status
  (let
    [mode : String (string.copy (io.arg 2))]
    [out-path : String (string.copy (io.arg 3))]
    [entry : String
      (if (string.eq (io.arg 4) "-")
        ""
        (string.copy (io.arg 4)))]
    [lazy : bool (string.eq (& mode) "pie-lazy")]
    [exec : bool (string.eq (& mode) "exec")]
    [executable : bool (or lazy exec (string.eq (& mode) "pie"))]
    [output : bind.Output
      (cond [exec (bind.DynamicExec)] [executable (bind.Pie)] [else (bind.Dso)])]
    (unless
      (or executable (string.eq (& mode) "dso"))
      (return (Err "--dynamic-link: MODE is pie, pie-lazy, exec or dso")))
    (let
      [policy : bind.Policy
        (bind.Policy
          output
          false
          ;; Copy relocations are executable-only.
          executable
          (match (map-exports (io.arg 5) executable)
            [(Ok value) value]
            [(Err why) (return (Err why))])
          (bind.cdylib-runtime-exports (& (native.GlibcRuntime))))]
      (match (driver.link (& (request policy (not lazy) 6 entry)))
        [(Ok written)
          (let
            [bytes : byte_buf.ByteBuf (byte_buf.from-array written.bytes)]
            (linker.publish (& out-path) (byte_buf.as-bytes (& bytes))))]
        [(Err why) (Err why)]))))