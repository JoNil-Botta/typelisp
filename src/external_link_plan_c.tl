;# x86-64 glibc and musl C-runtime plans (#7548), static archives and
;# assembly over the common GNU/Linux adapter in `external_link_plan`. C linking is selected only by the
;# explicit runtime family of the one sealed profile a request carries, never
;# by library, search or raw-argument events. Startup, end, default and runtime
;# inputs come from the manifest's validated profile events in their insertion
;# slots; nothing is added by default (-nostdlib), so a compiler driver
;# contributes no startup files, libraries or search roots of its own.
(import native_link_manifest_types as n)
(import external_link_plan as plan)
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.vector)
(import (vector.vector String) as svec)

(define (rejected [reason : plan.ExternalRejectReason] [detail : String]) : plan.ExternalPlanResult
  (plan.ExternalRejected (plan.ExternalRejection reason -1 detail)))

(define (same-output?
  [a : (& a n.NativeOutputKind)]
  [b : (& b n.NativeOutputKind)]) : bool
  (= (core-output-index a) (core-output-index b)))

(define (core-output-index [output : (& output n.NativeOutputKind)]) : i64
  (match output
    [(n.Relocatable) 0]
    [(n.FreestandingStaticExecutable) 1]
    [(n.StaticExecutable) 2]
    [(n.StaticPieExecutable) 3]
    [(n.PieExecutable) 4]
    [(n.StaticArchive) 5]
    [(n.ElfSharedObject) 6]
    [(n.PeDll) 7]
    [(n.MicrosoftImportLibrary) 8]
    [(n.DynamicExecutable) 9]))

;: The profile admits unwinding, which needs the eh-frame lookup table.
(define (unwind? [profile : (& p n.NativeToolchainProfile)]) : bool
  (for [i (iterator.range 0 (array-length (& profile.capabilities)))]
    (let
      [row : (& p n.CapabilityRow) (& (array-ref profile.capabilities i))]
      (match row.kind
        [(n.Unwind)
          (return
            (match row.support
              [(n.Supported _) true]
              [_ false]))]
        [_ unit])))
  false)

;: Index of the last '/' in `path`, or -1.
(define (last-slash [path : (& path str)]) : i64
  (let
    [i : i64 (- (string.string-length path) 1)]
    (while (>= i 0)
      (when (= (string.string-ref path i) '/') (return i))
      (set! i (- i 1)))
    -1))

;; A driver finds its linker only through the bound helper: GCC through a -B
;; prefix naming the helper's directory, Clang through --ld-path.
(define (driver-prefix!
  [prefix : (&mut prefix svec.Vec)]
  [tool : (& tool plan.ExternalToolBinding)]
  [helper : (& helper plan.ExternalToolBinding)]) : bool
  (let
    [path : (& helper str) (& helper.host-path)]
    [slash : i64 (last-slash path)]
    [base : String
      (string.substring
        path
        (+ slash 1)
        (- (string.string-length path) (+ slash 1)))]
    (match tool.flavor
      [(plan.GccDriver)
        (when (< slash 0) (return false))
        (match helper.flavor
          [(plan.GnuLd)
            ;; A profile names the real file; GCC finds `ld.bfd` by -fuse-ld.
            (cond
              [(string.eq (& base) "ld") unit]
              [(string.eq (& base) "ld.bfd")
                (svec.push-ref! prefix "-fuse-ld=bfd")]
              [else (return false)])]
          [_
            (when (not (string.eq (& base) "ld.lld")) (return false))
            (svec.push-ref! prefix "-fuse-ld=lld")])
        (svec.push-ref!
          prefix
          (str_cat.str-cat "-B" (string.substring path 0 (+ slash 1))))]
      [_
        (svec.push-ref!
          prefix
          (str_cat.str-cat "--ld-path=" (string.copy path)))])
    true))

(define (planned [step : plan.ExternalStep] [checked : plan.ExternalCheck]) : plan.ExternalPlanResult
  (match checked
    [(plan.ExternalReject why) (plan.ExternalRejected why)]
    [(plan.ExternalFine) (plan.ExternalPlanned step)]))

;: Archive object members; the request has been checked for an archiver.
(define (render-archive [request : (& q plan.ExternalLinkRequest)]) : plan.ExternalPlanResult
  (let
    [manifest : (& q n.NativeLinkManifest) (& request.input.manifest)]
    [step : plan.ExternalStep
      (plan.new-step
        (plan.ArchiverTool)
        (& request.tool)
        (& request.helpers)
        (& request.env)
        (& request.roots)
        (array-length (& manifest.events))
        (& request.output))]
    (match (plan.profile-tools! (&mut step) (& request.input.profile))
      [(plan.ExternalReject why) (return (plan.ExternalRejected why))]
      [_ unit])
    ;; GNU ar and llvm-ar: replace, create, index, deterministic headers.
    (plan.arg! (&mut step) "rcsD")
    (plan.arg! (&mut step) (& request.output))
    (for [i (iterator.range 0 (array-length (& manifest.events)))]
      (let
        [event : (& q n.NativeLinkEvent) (& (array-ref manifest.events i))]
        [ordinal : i64 (cast event.ordinal : i64)]
        [checked : plan.ExternalCheck
          (match (& event.payload)
            [(n.FileInput path)
              (match path.kind
                [(n.ObjectFile)
                  (plan.file! (&mut step) (& request.roots) path ordinal)]
                [_
                  (plan.reject
                    (plan.UnsupportedEvent)
                    ordinal
                    "archive members must be objects")])]
            ;; Members keep their bytes; link-time controls apply when a
            ;; consumer links them, so only member-changing controls reject.
            [(n.Control control)
              (match control
                [(n.EntryControl (n.NoEntry)) (plan.ExternalFine)]
                [(n.StartupControl (n.NoStartup)) (plan.ExternalFine)]
                [(or (n.UnresolvedControl _)
                     (n.ExportsControl (n.ExplicitExports))
                     (n.SectionGcControl (n.KeepAllSections)) (n.DebugControl _)
                     (n.InterpreterControl (n.NoInterpreter))
                     (n.HardeningControl _))
                  (plan.ExternalFine)]
                [_
                  (plan.reject
                    (plan.UnsupportedEvent)
                    ordinal
                    "control cannot apply to an archive")])]
            [_
              (plan.reject
                (plan.UnsupportedEvent)
                ordinal
                "archive jobs take only object members; link requirements belong to consumers")])]
        (match checked
          [(plan.ExternalReject why) (return (plan.ExternalRejected why))]
          [_ unit])))
    (plan.ExternalPlanned step)))

;: Assemble one compiler-generated source beneath a bound root.
(define (render-assemble
  [tool : (& tool plan.ExternalToolBinding)]
  [roots : (& roots (__tl_dyn-array n.NativeRootBinding))]
  [source : (& source n.NativePathRef)]
  [env : (& env (__tl_dyn-array plan.ExternalEnvRow))]
  [output : (& output str)]) : plan.ExternalPlanResult
  (let
    [helpers : (__tl_dyn-array plan.ExternalToolBinding)
      (__tl_make-array plan.ExternalToolBinding 0)]
    [checks : (Array plan.ExternalCheck 3)
      (array
        (plan.check-tool tool (plan.AssemblerTool))
        (plan.check-env env)
        (plan.check-roots roots))]
    (for [i (iterator.range 0 3)]
      (match (& (array-ref checks i))
        [(plan.ExternalReject why)
          (return (plan.ExternalRejected (clone.deep (deref why))))]
        [_ unit]))
    (when
      (not (plan.safe-path? output))
      (return
        (plan.ExternalRejected
          (plan.ExternalRejection
            (plan.InvalidOutputPath)
            -1
            "output path is unsafe"))))
    (let
      [step : plan.ExternalStep
        (plan.new-step (plan.AssemblerTool) tool (& helpers) env roots 1 output)]
      (match tool.flavor
        [(plan.GnuAs) (plan.arg! (&mut step) "--64")]
        [_
          (plan.arg! (&mut step) "-triple=x86_64-unknown-linux-gnu")
          (plan.arg! (&mut step) "-filetype=obj")])
      (plan.arg! (&mut step) "-o")
      (plan.arg! (&mut step) output)
      (let
        [checked : plan.ExternalCheck (plan.file! (&mut step) roots source -1)]
        (planned step checked)))))

;: Render one C-runtime link or archive, or a freestanding GNU/Linux archive. The request's single profile must
;: name exactly the manifest's output mode: startup objects differ per mode
;: (crt1/Scrt1/rcrt1, crtbeginT/crtbeginS), so profiles are never merged.
(define (render [request : (& q plan.ExternalLinkRequest)]) : plan.ExternalPlanResult
  (let
    [profile : (& q n.NativeToolchainProfile) (& request.input.profile)]
    [output : (& q n.NativeOutputKind) (& request.input.manifest.output)]
    [archive : bool
      (match output
        [(n.StaticArchive) true]
        [_ false])]
    (match (plan.check-request
      request
      (if archive
        (plan.ArchiverTool)
        (plan.LinkerTool)))
      [(plan.ExternalReject why) (return (plan.ExternalRejected why))]
      [_ unit])
    (when
      (and
        archive
        (match profile.runtime
          [(n.CompilerFreestanding) true]
          [_ false])
        (match profile.target
          [(n.LinuxX86_64) true]
          [_ false]))
      (return (render-archive request)))
    (match profile.runtime
      [(or (n.GlibcRuntime) (n.MuslRuntime)) unit]
      [_
        (return
          (rejected
            (plan.UnsupportedProfile)
            "only glibc and musl profiles render C-runtime plans"))])
    (when
      (or
        (!= (array-length (& profile.outputs)) 1)
        (not (same-output? (& (array-ref profile.outputs 0)) output)))
      (return
        (rejected
          (plan.UnsupportedProfile)
          "a C-runtime profile must describe exactly the requested output mode")))
    (when archive (return (render-archive request)))
    (let
      [prefix : svec.Vec (svec.new)]
      [driver : bool (plan.driver? (& request.tool.flavor))]
      (if driver
        (begin
          (when
            (!= (array-length (& request.helpers)) 1)
            (return
              (rejected
                (plan.ToolMismatch)
                "a driver needs exactly one bound linker")))
          (when
            (not
              (driver-prefix!
                (&mut prefix)
                (& request.tool)
                (& (array-ref request.helpers 0))))
            (return
              (rejected
                (plan.ToolMismatch)
                "the bound linker's file name cannot be selected by this driver")))
          (svec.push-ref! (&mut prefix) "-nostdlib"))
        (begin
          (svec.push-ref! (&mut prefix) "-m")
          (svec.push-ref! (&mut prefix) "elf_x86_64")
          (svec.push-ref! (&mut prefix) "-nostdlib")))
      (match output
        [(n.StaticExecutable)
          (match request.tool.flavor
            [(plan.GccDriver) (svec.push-ref! (&mut prefix) "-no-pie")]
            [_ unit])
          (svec.push-ref! (&mut prefix) "-static")]
        [(n.StaticPieExecutable)
          (if driver
            (svec.push-ref! (&mut prefix) "-static-pie")
            (begin
              (svec.push-ref! (&mut prefix) "-static")
              (svec.push-ref! (&mut prefix) "-pie")
              (svec.push-ref! (&mut prefix) "-z")
              (svec.push-ref! (&mut prefix) "text")))]
        [(n.PieExecutable) (svec.push-ref! (&mut prefix) "-pie")]
        [(n.DynamicExecutable)
          (when driver (svec.push-ref! (&mut prefix) "-no-pie"))]
        [(n.ElfSharedObject) (svec.push-ref! (&mut prefix) "-shared")]
        [_
          (return
            (rejected
              (plan.UnsupportedOutput)
              "C-runtime plans link static, static-PIE, PIE, non-PIE dynamic and shared ELF outputs"))])
      (when
        (unwind? profile)
        (svec.push-ref!
          (&mut prefix)
          (if driver
            "-Wl,--eh-frame-hdr"
            "--eh-frame-hdr")))
      (plan.render-link-with request (plan.CRuntimeLink) (& prefix)))))