;; `--dynamic-plan MODE MAP OBJECT... DSO...`: the dynamic binding plan and the
;; loader metadata of objects linked against DSOs, projected onto what GNU
;; readelf shows of GNU ld's output for the same link (scripts/verify-elf-dynamic-plan.sh). The
;; provider table comes from #8293's DSO selection through the plan's adapter.
(import linker_elf_dynamic_bind as bind)
(import linker_elf_dynamic_loader as loader)
(import linker_elf_dynamic_image as image)
(import linker_elf_static as linker)
(import linker_elf_dynamic as dynamic)
(import linker_elf_dso_reader as dso)
(import linker_elf_dso_select as select)
(import linker_elf_object_reader as elf)
(import linker_elf_static_input as input)
(import linker_elf_static_layout as layout)
(import linker_static_graph as graph)
(import linker_version_map as version_map)
(import native_link_manifest_types as native)
(import native_link_manifest_profiles as profiles)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)
(import stdlib.vector)
(import (vector.vector bind.Provider core) as provider_vec)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.byte_buf)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)

(define (read-bytes [path : (& str)]) : (__tl_dyn-array u8)
  (byte_buf.to-array (io.read-file (string.copy path))))

(defenum BodyResult
  (Ok select.InputBody)
  (Err String))

(define (dso-request) : dso.DsoReadRequest
  (dso.DsoReadRequest
    (elf.ElfIdentity (cast 41 : u64) (cast 7 : u64))
    (dso.default-limits)))

(define (dso-body [path : (& str)] [data : (& b (__tl_dyn-array u8))]) : BodyResult
  (match (dso.read-dso data (& (dso-request)))
    [(ReadDso object)
      (match (select.dso-view (& object))
        [(ViewReady view) (Ok (select.DsoInput view))]
        [(ViewFailed _)
          (Err (cat.str-cat "unreadable DSO: " (string.copy path)))])]
    [(ReadFailed _) (Err (cat.str-cat "unreadable DSO: " (string.copy path)))]))

(define (object-body [path : (& str)] [data : (& b (__tl_dyn-array u8))]) : BodyResult
  (match (elf.read-object
    data
    (&
      (elf.ElfReadRequest
        (elf.ElfIdentity (cast 1 : u64) (cast 0 : u64))
        (elf.default-limits))))
    [(ReadObject object)
      (Ok (select.ObjectInput (select.object-view (& object))))]
    [(ReadFailed _)
      (Err (cat.str-cat "unreadable object: " (string.copy path)))]))

;; #8293's selection over the link's inputs in order, then the binding
;; plan's provider rows through the adapter, one retained DSO at a time.
(defenum SelectionResult
  (Ok select.DsoSelection)
  (Err String))

(define (select-providers!
  [out : (&mut provider_vec.Vec)]
  [paths : (& p (__tl_dyn-array String))]
  [boundaries : (& (__tl_dyn-array String))]) : SelectionResult
  (let
    [request : select.SelectRequest (select.new-request)]
    ;; GNU ld defines these for every dynamic output, and the image writer
    ;; the linker boundaries it may provide.
    (select.define-output! (&mut request) "_GLOBAL_OFFSET_TABLE_")
    (select.define-output! (&mut request) "_DYNAMIC")
    (for [i (iterator.range 0 (array-length boundaries))]
      (select.define-output!
        (&mut request)
        (string.copy (& (array-ref boundaries i)))))
    (for [i (iterator.range 0 (array-length paths))]
      (let
        [path : (& p str) (& (array-ref paths i))]
        [data : (__tl_dyn-array u8) (read-bytes path)]
        [body : select.InputBody
          (match (if (shared-object? path)
            (dso-body path (& data))
            (object-body path (& data)))
            [(Ok value) value]
            [(Err why) (return (Err why))])]
        [file : i64 (select.add-file! (&mut request) (string.copy path) body)]
        (select.add-event! (&mut request) (select.UseFile file))))
    (let
      [selection : select.DsoSelection (select.select (& request))]
      (when
        (> selection.diagnostics.len 0)
        (return
          (Err
            (select.diagnostic-message
              (& (array-ref selection.diagnostics.slots 0))))))
      (for [row (iterator.range 0 selection.needed.len)]
        (let
          [file : i64 (array-ref selection.needed.slots row).file]
          [data : (__tl_dyn-array u8) (read-bytes (& (array-ref paths file)))]
          (match (dso.read-dso (& data) (& (dso-request)))
            [(ReadDso object)
              (bind.add-selected-providers! out (& selection) row (& object))]
            [(ReadFailed _) (return (Err "unreadable DSO"))])))
      (Ok selection))))

;; `*.so` or a versioned `*.so.N` such as libc.so.6.
(define (shared-object? [path : (& str)]) : bool
  (let
    [n : i64 (string.string-length path)]
    (or
      (and (> n 3) (string.is-string-prefix-at path ".so" (- n 3)))
      (string.contains path ".so."))))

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
        (if dso?
          (native.ElfSharedObject)
          (native.PieExecutable))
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
      (if executable
        (bind.ExportReferenced)
        (bind.ExportAll))]
    [g : graph.Graph (graph.new)]
    [groups : names.Map (names.with-capacity 8)]
    [providers : provider_vec.Vec (provider_vec.new)]
    (unless
      (string.eq (& map-path) "-")
      (let
        [bytes : (__tl_dyn-array u8) (read-bytes (& map-path))]
        [parsed : version_map.VersionMapResult
          (version_map.parse
            (& map-path)
            (& bytes)
            (& (version_map.default-limits)))]
        (match (bind.exports-from-version-map (& parsed))
          [(Ok value) (set! exports value)]
          [(Err why) (return (Err why))])))
    ;; Objects then DSOs (`*.so`), in link order.
    (let
      [paths : (__tl_dyn-array String)
        (__tl_make-array String (- (io.arg-count) 4))]
      (for [i (iterator.range 4 (io.arg-count))]
        (let
          [path : String (io.arg i)]
          (unless
            (shared-object? (& path))
            (let
              [data : (__tl_dyn-array u8) (read-bytes (& path))]
              (try (input.add-object! (&mut g) (&mut groups) (& data) true))))
          (set! (array-ref paths (- i 4)) path)))
      (match (select-providers!
        (&mut providers)
        (& paths)
        (& (__tl_make-array String 0)))
        [(Ok _) unit]
        [(Err why) (return (Err why))]))
    (graph.resolve-winners! (&mut g))
    (let
      [policy : bind.Policy
        (bind.Policy
          output
          (string.eq (& mode) "dso-symbolic")
          (not (string.eq (& mode) "pie-no-copy"))
          exports
          (bind.cdylib-runtime-exports (& (native.GlibcRuntime))))]
      (match (bind.plan
        (& g)
        (& policy)
        (slice-view providers.slots 0 providers.len)
        false)
        [(Ok p) (print-plan (& p) (& g) (& providers))]
        [(Err why) (return (Err why))]))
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

;; `--dynamic-link MODE OUT ENTRY OBJECT... DSO...`: link objects against DSOs
;; into a PIE (`pie`) or a shared object (`dso`, ENTRY `-`) with this
;; linker's dynamic image writer, under the glibc-style profile of `semantic`
;; with full RELRO and BIND_NOW, or a PIE without RELRO whose PLT binds lazily
;; (`pie-lazy`) (scripts/verify-elf-dynamic-image.sh).
(define (run-link) : graph.Status
  (let
    [mode : String (string.copy (io.arg 2))]
    [out-path : String (string.copy (io.arg 3))]
    [entry : String
      (if (string.eq (io.arg 4) "-")
        ""
        (string.copy (io.arg 4)))]
    [lazy : bool (string.eq (& mode) "pie-lazy")]
    [executable : bool (or lazy (string.eq (& mode) "pie"))]
    [output : bind.Output
      (if executable
        (bind.Pie)
        (bind.Dso))]
    [g : graph.Graph (graph.new)]
    [groups : names.Map (names.with-capacity 8)]
    [providers : provider_vec.Vec (provider_vec.new)]
    [paths : (__tl_dyn-array String)
      (__tl_make-array String (- (io.arg-count) 5))]
    (unless
      (or executable (string.eq (& mode) "dso"))
      (return (Err "--dynamic-link: MODE is pie, pie-lazy or dso")))
    (for [i (iterator.range 5 (io.arg-count))]
      (let
        [path : String (io.arg i)]
        (unless
          (shared-object? (& path))
          (let
            [data : (__tl_dyn-array u8) (read-bytes (& path))]
            (try (input.add-object! (&mut g) (&mut groups) (& data) true))))
        (set! (array-ref paths (- i 5)) path)))
    (let
      [selection : select.DsoSelection
        (match (select-providers!
          (&mut providers)
          (& paths)
          (& (layout.boundary-names (& g))))
          [(Ok value) value]
          [(Err why) (return (Err why))])]
      [policy : bind.Policy
        (bind.Policy
          output
          false
          ;; Copy relocations are executable-only.
          executable
          (if executable
            (bind.ExportReferenced)
            (bind.ExportAll))
          (bind.cdylib-runtime-exports (& (native.GlibcRuntime))))]
      [semantic-input : native.NativeLinkSemanticInput
        (semantic (& output) (not lazy))]
      [plan : loader.LoaderPlan
        (match (loader.plan-output (& semantic-input) (& output))
          [(Ok p) p]
          [(Err why) (return (Err why))])]
      (graph.resolve-winners! (&mut g))
      (match (image.link!
        (&mut g)
        (& policy)
        (slice-view providers.slots 0 providers.len)
        (& selection)
        (& plan)
        (& entry))
        [(Ok written)
          (let
            [bytes : byte_buf.ByteBuf (byte_buf.from-array written.bytes)]
            (linker.publish (& out-path) (byte_buf.as-bytes (& bytes))))]
        [(Err why) (Err why)]))))