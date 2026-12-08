;# x86-64 glibc and musl C-runtime plans (#7548) over the common GNU/Linux
;# adapter in `external_link_plan`. C linking is selected only by the
;# explicit runtime family of the one sealed profile a request carries, never
;# by library, search or raw-argument events. Startup, end, default and runtime
;# inputs come from the manifest's validated profile events in their insertion
;# slots; nothing is added by default (-nostdlib), so a compiler driver
;# contributes no startup files, libraries or search roots of its own.
(import native_link_manifest_types as n)
(import external_link_plan as plan)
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
    [(n.MicrosoftImportLibrary) 8]))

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
          [(plan.GnuLd) (when (not (string.eq (& base) "ld")) (return false))]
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

;: Render one C-runtime link or archive. The request's single profile must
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
    (when archive (return (plan.render-archive request)))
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
        [(n.ElfSharedObject) (svec.push-ref! (&mut prefix) "-shared")]
        [_
          (return
            (rejected
              (plan.UnsupportedOutput)
              "C-runtime plans link static, static-PIE, PIE and shared ELF outputs"))])
      (when
        (unwind? profile)
        (svec.push-ref!
          (&mut prefix)
          (if driver
            "-Wl,--eh-frame-hdr"
            "--eh-frame-hdr")))
      (plan.render-link-with request (plan.CRuntimeLink) (& prefix)))))